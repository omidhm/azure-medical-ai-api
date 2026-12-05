#!/usr/bin/env bash
set -euo pipefail

RESOURCE_GROUP="medical-ai"
APP_NAME="medical-ai-api"
EXPECTED_REGION="northcentralus"
PACKAGE="ghcr.io/omidhm/azure-medical-ai-api"
SUBSCRIPTION_ID=""
IMAGE=""
MODEL_BLOB_URL=""
MODEL_BLOB_SHA256=""
ROLLBACK_MODEL_BLOB_URL=""
ROLLBACK_MODEL_BLOB_SHA256=""

usage() {
  cat <<'EOF'
Usage:
  AZURE_SUBSCRIPTION_ID=<id> scripts/release-existing-app.sh --image <immutable-image>
  AZURE_SUBSCRIPTION_ID=<id> scripts/release-existing-app.sh \
    --image <immutable-image> \
    --model-blob-url <private-blob-url> \
    --model-sha256 <sha256> \
    --rollback-model-blob-url <previous-private-blob-url> \
    --rollback-model-sha256 <previous-sha256>

The first form is for UI/code image releases. The second also changes the private
model artifact. This script never creates resources, changes roles, changes secrets,
or changes ingress, scaling, CPU, or memory.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --image) IMAGE="${2:?Missing value for --image}"; shift 2 ;;
    --model-blob-url) MODEL_BLOB_URL="${2:?Missing value for --model-blob-url}"; shift 2 ;;
    --model-sha256) MODEL_BLOB_SHA256="${2:?Missing value for --model-sha256}"; shift 2 ;;
    --rollback-model-blob-url) ROLLBACK_MODEL_BLOB_URL="${2:?Missing value for --rollback-model-blob-url}"; shift 2 ;;
    --rollback-model-sha256) ROLLBACK_MODEL_BLOB_SHA256="${2:?Missing value for --rollback-model-sha256}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ -n "$IMAGE" ]] || { usage >&2; exit 2; }
SUBSCRIPTION_ID="${AZURE_SUBSCRIPTION_ID:?Set AZURE_SUBSCRIPTION_ID to the verified Azure for Students subscription ID.}"
[[ "$IMAGE" =~ ^${PACKAGE//./\\.}:[0-9a-f]{40}$ ]] || {
  echo "--image must use the public package and a 40-character lowercase commit SHA tag." >&2
  exit 2
}
model_update=false
if [[ -n "$MODEL_BLOB_URL$MODEL_BLOB_SHA256$ROLLBACK_MODEL_BLOB_URL$ROLLBACK_MODEL_BLOB_SHA256" ]]; then
  model_update=true
  [[ -n "$MODEL_BLOB_URL" && -n "$MODEL_BLOB_SHA256" && -n "$ROLLBACK_MODEL_BLOB_URL" && -n "$ROLLBACK_MODEL_BLOB_SHA256" ]] || {
    echo "Model updates require current and rollback Blob URL/SHA-256 pairs." >&2
    exit 2
  }
fi

for command_name in az curl python3; do
  command -v "$command_name" >/dev/null || { printf 'Required command is missing: %s\n' "$command_name" >&2; exit 1; }
done

actual_subscription="$(az account show --query id --output tsv)"
actual_state="$(az account show --query state --output tsv)"
[[ "$actual_subscription" == "$SUBSCRIPTION_ID" && "$actual_state" == "Enabled" ]] || {
  echo "Refusing to run outside the verified enabled subscription." >&2
  exit 1
}

verify_blob_url() {
  python3 - "$1" "$2" <<'PY'
import re
import sys
from urllib.parse import urlparse

url, digest = sys.argv[1:]
parsed = urlparse(url)
parts = [part for part in parsed.path.split('/') if part]
if (
    parsed.scheme != 'https'
    or not (parsed.hostname or '').endswith('.blob.core.windows.net')
    or parsed.query or parsed.fragment or len(parts) < 2
    or not re.fullmatch(r'[a-f0-9]{64}', digest)
):
    raise SystemExit('Model URL must be an HTTPS private Blob URL without a query string and SHA-256 must be 64 lowercase hex characters.')
if parts[0] == 'prediction-quota':
    raise SystemExit('Model Blob must not use the prediction-quota container.')
PY
}

if "$model_update"; then
  verify_blob_url "$MODEL_BLOB_URL" "$MODEL_BLOB_SHA256"
  verify_blob_url "$ROLLBACK_MODEL_BLOB_URL" "$ROLLBACK_MODEL_BLOB_SHA256"
fi

verify_image() {
  python3 - "$1" <<'PY'
import json
import re
import sys
import urllib.parse
import urllib.request

image, tag = 'omidhm/azure-medical-ai-api', sys.argv[1].rsplit(':', 1)[1]
token_url = 'https://ghcr.io/token?' + urllib.parse.urlencode({'service': 'ghcr.io', 'scope': f'repository:{image}:pull'})
token = json.load(urllib.request.urlopen(token_url, timeout=20)).get('token')
request = urllib.request.Request(
    f'https://ghcr.io/v2/{image}/manifests/{tag}',
    headers={'Accept': 'application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json', 'Authorization': f'Bearer {token}'},
)
with urllib.request.urlopen(request, timeout=30) as response:
    digest = response.headers.get('Docker-Content-Digest', '')
if not re.fullmatch(r'sha256:[a-f0-9]{64}', digest):
    raise SystemExit('GHCR returned no valid immutable manifest digest.')
PY
}
verify_image "$IMAGE"

app_json="$(az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --output json)"
old_image="$(APP_JSON="$app_json" python3 -c 'import json,os; print(json.loads(os.environ["APP_JSON"])["properties"]["template"]["containers"][0]["image"])')"
fqdn="$(APP_JSON="$app_json" python3 -c 'import json,os; print(json.loads(os.environ["APP_JSON"])["properties"]["configuration"]["ingress"]["fqdn"])')"

contract() {
  APP_JSON="$1" python3 - <<'PY'
import json
import os

app = json.loads(os.environ['APP_JSON'])
props = app.get('properties', {})
configuration = props.get('configuration', {})
ingress = configuration.get('ingress', {}) or {}
template = props.get('template', {})
container = (template.get('containers') or [{}])[0]
contract = {
    'location': ''.join(c for c in app.get('location', '').lower() if c.isalnum()),
    'identity': app.get('identity', {}),
    'secrets': sorted(item.get('name') for item in configuration.get('secrets', []) or []),
    'envNames': sorted((item.get('name'), item.get('secretRef')) for item in container.get('env', []) or []),
    'ingress': ingress,
    'scale': template.get('scale', {}),
    'resources': container.get('resources', {}),
    'workloadProfileName': props.get('workloadProfileName'),
}
print(json.dumps(contract, sort_keys=True, separators=(',', ':')))
PY
}

before_contract="$(contract "$app_json")"
APP_JSON="$app_json" EXPECTED_REGION="$EXPECTED_REGION" python3 - <<'PY'
import json
import os

app = json.loads(os.environ['APP_JSON'])
props = app.get('properties', {})
if ''.join(c for c in app.get('location', '').lower() if c.isalnum()) != os.environ['EXPECTED_REGION']:
    raise SystemExit('Refusing: app is not in North Central US.')
if props.get('provisioningState') != 'Succeeded':
    raise SystemExit('Refusing: app is not provisioned successfully.')
if props.get('configuration', {}).get('activeRevisionsMode') != 'Single':
    raise SystemExit('Refusing: app is not in the approved Single revision mode.')
ingress = props.get('configuration', {}).get('ingress', {}) or {}
if ingress.get('external') is not True or ingress.get('allowInsecure') is not False or ingress.get('targetPort') != 8000:
    raise SystemExit('Refusing: app ingress does not match the approved HTTPS configuration.')
template = props.get('template', {})
scale = template.get('scale', {})
container = (template.get('containers') or [{}])[0]
resources = container.get('resources', {})
if scale.get('minReplicas') != 0 or scale.get('maxReplicas') != 1:
    raise SystemExit('Refusing: app scaling does not match the approved 0-1 configuration.')
if float(resources.get('cpu', 0)) != 0.5 or resources.get('memory') not in {'1Gi', '1.0Gi'}:
    raise SystemExit('Refusing: app resources do not match the approved 0.5 CPU / 1 GiB configuration.')
if (app.get('identity') or {}).get('type', '').lower() != 'userassigned':
    raise SystemExit('Refusing: app identity is not the approved user-assigned identity type.')
api_key = next((item for item in container.get('env', []) or [] if item.get('name') == 'API_KEY'), None)
secret_names = {item.get('name') for item in props.get('configuration', {}).get('secrets', []) or []}
if not api_key or not api_key.get('secretRef') or api_key['secretRef'] not in secret_names:
    raise SystemExit('Refusing: API_KEY secret reference is missing.')
PY

rollback() {
  echo 'Deployment verification failed; restoring the prior image/configuration.' >&2
  if "$model_update"; then
    az containerapp update --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --image "$old_image" --set-env-vars "MODEL_BLOB_URL=$ROLLBACK_MODEL_BLOB_URL" "MODEL_BLOB_SHA256=$ROLLBACK_MODEL_BLOB_SHA256" --only-show-errors --output none || true
  else
    az containerapp update --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --image "$old_image" --only-show-errors --output none || true
  fi
}

update_args=(--name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --image "$IMAGE" --only-show-errors --output none)
if "$model_update"; then
  update_args+=(--set-env-vars "MODEL_BLOB_URL=$MODEL_BLOB_URL" "MODEL_BLOB_SHA256=$MODEL_BLOB_SHA256")
fi
if ! az containerapp update "${update_args[@]}"; then
  rollback
  exit 1
fi

if ! after_json="$(az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --output json)"; then
  rollback
  exit 1
fi
if [[ "$(contract "$after_json")" != "$before_contract" ]]; then
  rollback
  exit 1
fi
if "$model_update"; then
  APP_JSON="$after_json" EXPECTED_MODEL_URL="$MODEL_BLOB_URL" EXPECTED_MODEL_SHA256="$MODEL_BLOB_SHA256" python3 - <<'PY'
import json
import os

app = json.loads(os.environ['APP_JSON'])
env = {
    item.get('name'): item
    for item in (app.get('properties', {}).get('template', {}).get('containers') or [{}])[0].get('env', []) or []
}
if env.get('MODEL_BLOB_URL', {}).get('value') != os.environ['EXPECTED_MODEL_URL']:
    raise SystemExit('Updated model Blob URL was not applied.')
if env.get('MODEL_BLOB_SHA256', {}).get('value') != os.environ['EXPECTED_MODEL_SHA256']:
    raise SystemExit('Updated model digest was not applied.')
PY
fi

healthy=false
for _ in {1..30}; do
  if ! revision_json="$(az containerapp revision list --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --all --output json)"; then
    rollback
    exit 1
  fi
  if REVISION_JSON="$revision_json" IMAGE="$IMAGE" python3 - <<'PY'
import json
import os
revisions = json.loads(os.environ['REVISION_JSON'])
expected = os.environ['IMAGE']
active = [item for item in revisions if item.get('properties', {}).get('active')]
healthy = any(
    item.get('properties', {}).get('healthState') == 'Healthy'
    and item.get('properties', {}).get('provisioningState') == 'Provisioned'
    and (item.get('properties', {}).get('template', {}).get('containers') or [{}])[0].get('image') == expected
    for item in active
)
raise SystemExit(0 if healthy else 1)
PY
  then healthy=true; break; fi
  sleep 10
done
if [[ "$healthy" != true ]]; then rollback; exit 1; fi

if ! health="$(curl --fail-with-body --silent --show-error --max-time 30 "https://$fqdn/health")"; then
  rollback
  exit 1
fi
grep -q '"status":"ok"' <<<"$health" || { rollback; exit 1; }
grep -q '"model_ready":true' <<<"$health" || { rollback; exit 1; }

grep_markers='SOS Research|SOS maturation staging|Research use only|Explore a model prediction'
if ! page="$(curl --fail-with-body --silent --show-error --max-time 30 "https://$fqdn/")"; then
  rollback
  exit 1
fi
grep -Eq "$grep_markers" <<<"$page" || { rollback; exit 1; }

printf 'Release verified: %s\n' "$IMAGE"
printf 'Healthy revision and public /health and / checks passed at https://%s\n' "$fqdn"
printf 'Rollback image: %s\n' "$old_image"
