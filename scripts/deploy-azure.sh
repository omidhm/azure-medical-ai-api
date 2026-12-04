#!/usr/bin/env bash
set -euo pipefail

RESOURCE_GROUP="medical-ai"
ENVIRONMENT="medical-env"
APP_NAME="medical-ai-api"
SUBSCRIPTION_NAME="Azure for Students"
IMAGE="${IMAGE:?Set IMAGE to the public GHCR image tagged with its 40-character commit SHA.}"
MODEL_BLOB_URL="${MODEL_BLOB_URL:?Set MODEL_BLOB_URL to the private HTTPS Blob URL.}"
MODEL_BLOB_SHA256="${MODEL_BLOB_SHA256:?Set MODEL_BLOB_SHA256 to the validated model digest.}"
USER_ASSIGNED_IDENTITY_ID="${USER_ASSIGNED_IDENTITY_ID:?Set USER_ASSIGNED_IDENTITY_ID to the dedicated user-assigned identity resource ID.}"
PACKAGE="ghcr.io/omidhm/azure-medical-ai-api"
QUOTA_CONTAINER="prediction-quota"
QUOTA_BLOB="synthetic-daily.json"

for command_name in az python3; do
  command -v "$command_name" >/dev/null || {
    printf 'Required command is missing: %s\n' "$command_name" >&2
    exit 1
  }
done
[[ "$IMAGE" =~ ^${PACKAGE//./\\.}:[0-9a-f]{40}$ ]] || {
  echo "IMAGE must use the public GHCR package and an immutable 40-character commit tag." >&2
  exit 1
}

blob_parts_output="$(python3 - "$MODEL_BLOB_URL" "$MODEL_BLOB_SHA256" <<'PY'
import re
import sys
from urllib.parse import urlparse

url, digest = sys.argv[1:]
parsed = urlparse(url)
host = parsed.hostname or ""
parts = [part for part in parsed.path.split("/") if part]
if (
    parsed.scheme != "https"
    or not host.endswith(".blob.core.windows.net")
    or parsed.username is not None
    or parsed.password is not None
    or parsed.query
    or parsed.fragment
    or len(parts) < 2
    or not re.fullmatch(r"[a-fA-F0-9]{64}", digest)
):
    raise SystemExit("MODEL_BLOB_URL or MODEL_BLOB_SHA256 is invalid; SAS URLs are not accepted.")
account = host.removesuffix(".blob.core.windows.net")
if not re.fullmatch(r"[a-z0-9]{3,24}", account):
    raise SystemExit("MODEL_BLOB_URL does not contain a valid Azure Storage account name.")
print(account)
print(parts[0])
PY
)"
readarray -t blob_parts <<<"$blob_parts_output"
STORAGE_ACCOUNT="${blob_parts[0]}"
MODEL_CONTAINER="${blob_parts[1]}"
[[ "$MODEL_CONTAINER" != "$QUOTA_CONTAINER" ]] || {
  echo "The quota counter must be in a separate container from private model weights." >&2
  exit 1
}
PUBLIC_RATE_LIMIT_BLOB_URL="https://${STORAGE_ACCOUNT}.blob.core.windows.net/${QUOTA_CONTAINER}/${QUOTA_BLOB}"

az account set --subscription "$SUBSCRIPTION_NAME"
subscription_name="$(az account show --query name -o tsv)"
subscription_state="$(az account show --query state -o tsv)"
[[ "$subscription_name" == "$SUBSCRIPTION_NAME" && "$subscription_state" == "Enabled" ]] || {
  echo "Refusing deployment outside the enabled Azure for Students subscription." >&2
  exit 1
}

image_tag="${IMAGE##*:}"
python3 - "$image_tag" <<'PY'
import json
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

image = "omidhm/azure-medical-ai-api"
tag = sys.argv[1]
token_url = "https://ghcr.io/token?" + urllib.parse.urlencode({
    "service": "ghcr.io",
    "scope": f"repository:{image}:pull",
})
try:
    with urllib.request.urlopen(token_url, timeout=20) as response:
        token = json.load(response).get("token")
except urllib.error.HTTPError as error:
    raise SystemExit(f"Could not request an anonymous GHCR pull token (HTTP {error.code}).")
if not token:
    raise SystemExit("GHCR did not issue an anonymous pull token for the public image.")

request = urllib.request.Request(
    f"https://ghcr.io/v2/{image}/manifests/{tag}",
    headers={
        "Accept": ", ".join((
            "application/vnd.oci.image.index.v1+json",
            "application/vnd.docker.distribution.manifest.list.v2+json",
            "application/vnd.oci.image.manifest.v1+json",
            "application/vnd.docker.distribution.manifest.v2+json",
        )),
        "Authorization": f"Bearer {token}",
    },
)
try:
    with urllib.request.urlopen(request, timeout=30) as response:
        digest = response.headers.get("Docker-Content-Digest", "")
        if response.status != 200 or not re.fullmatch(r"sha256:[a-f0-9]{64}", digest):
            raise SystemExit("GHCR returned an invalid image manifest response.")
except urllib.error.HTTPError as error:
    raise SystemExit(f"Immutable GHCR image tag could not be pulled anonymously (HTTP {error.code}).")
print(f"Verified public GHCR image manifest: {digest}")
PY

az group show --name "$RESOURCE_GROUP" --output none
az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --output none

budget_json="$(az consumption budget list --resource-group "$RESOURCE_GROUP" --output json)"
BUDGET_JSON="$budget_json" python3 - <<'PY'
import json
import os

budgets = json.loads(os.environ["BUDGET_JSON"])
budget = next((item for item in budgets if item.get("name") == "MedicalAI"), None)
if budget is None or float(budget.get("amount", 0)) > 10 or budget.get("timeGrain", "").lower() != "monthly":
    raise SystemExit("Required MedicalAI monthly budget (<= $10) is missing or exceeds $10.")
if not any(
    alert.get("enabled")
    and float(alert.get("threshold", 101)) <= 100
    and alert.get("contactEmails")
    for alert in budget.get("notifications", {}).values()
):
    raise SystemExit("MedicalAI budget has no enabled email alert at or below 100%.")
PY

environment="$(az containerapp env show --name "$ENVIRONMENT" --resource-group "$RESOURCE_GROUP" --output json)"
ENVIRONMENT_JSON="$environment" python3 - <<'PY'
import json
import os

env = json.loads(os.environ["ENVIRONMENT_JSON"])
props = env.get("properties", {})
logs = props.get("appLogsConfiguration", {}) or {}
region = "".join(char for char in env.get("location", "").lower() if char.isalnum())
if region != "northcentralus":
    raise SystemExit("Existing Container Apps environment is not in North Central US.")
if logs.get("destination") not in (None, "none") or logs.get("logAnalyticsConfiguration") or logs.get("azureMonitorConfiguration"):
    raise SystemExit("Existing environment logging is enabled; refusing to alter it.")
profiles = props.get("workloadProfiles", []) or []
if any(item.get("workloadProfileType") != "Consumption" for item in profiles):
    raise SystemExit("Existing environment has a non-Consumption workload profile.")
PY

storage_account="$(az storage account show \
  --name "$STORAGE_ACCOUNT" \
  --resource-group "$RESOURCE_GROUP" \
  --output json)"
STORAGE_ACCOUNT_JSON="$storage_account" python3 - <<'PY'
import json
import os

account = json.loads(os.environ["STORAGE_ACCOUNT_JSON"])
checks = {
    "North Central US": account.get("location", "").lower() == "northcentralus",
    "Standard LRS": account.get("sku", {}).get("name") == "Standard_LRS",
    "Hot tier": account.get("accessTier") == "Hot",
    "HTTPS-only": account.get("enableHttpsTrafficOnly") is True,
    "TLS 1.2": account.get("minimumTlsVersion") == "TLS1_2",
    "anonymous access disabled": account.get("allowBlobPublicAccess") is False,
    "internet-routable endpoint": account.get("publicNetworkAccess") == "Enabled",
    "StorageV2": account.get("kind") == "StorageV2",
}
failed = [name for name, passed in checks.items() if not passed]
if failed:
    raise SystemExit("Blob account does not match the approved private-storage design: " + ", ".join(failed))
PY

container_config="$(az storage container-rm show \
  --storage-account "$STORAGE_ACCOUNT" \
  --resource-group "$RESOURCE_GROUP" \
  --name "$MODEL_CONTAINER" \
  --output json)"
CONTAINER_JSON="$container_config" python3 - <<'PY'
import json
import os

container = json.loads(os.environ["CONTAINER_JSON"])
access = (container.get("properties", {}).get("publicAccess") or "None").lower()
if access not in {"none", "off"}:
    raise SystemExit("Model Blob container allows anonymous access; refusing deployment.")
PY

quota_container_config="$(az storage container-rm show \
  --storage-account "$STORAGE_ACCOUNT" \
  --resource-group "$RESOURCE_GROUP" \
  --name "$QUOTA_CONTAINER" \
  --output json)"
QUOTA_CONTAINER_JSON="$quota_container_config" python3 - <<'PY'
import json
import os

container = json.loads(os.environ["QUOTA_CONTAINER_JSON"])
access = (container.get("properties", {}).get("publicAccess") or "None").lower()
if access not in {"none", "off"}:
    raise SystemExit("Rate-limit Blob container allows anonymous access; refusing to deploy.")
PY

identity_config="$(az identity show --ids "$USER_ASSIGNED_IDENTITY_ID" --output json)"
subscription_id="$(az account show --query id -o tsv)"
identity_parts_output="$(IDENTITY_JSON="$identity_config" SUBSCRIPTION_ID="$subscription_id" python3 - "$USER_ASSIGNED_IDENTITY_ID" <<'PY'
import json
import os
import sys
import uuid

identity = json.loads(os.environ["IDENTITY_JSON"])
expected_id = sys.argv[1]
subscription_id = os.environ["SUBSCRIPTION_ID"]
resource_id = identity.get("id", "")
prefix = (
    f"/subscriptions/{subscription_id}/resourceGroups/medical-ai/"
    "providers/Microsoft.ManagedIdentity/userAssignedIdentities/"
)
if resource_id.lower() != expected_id.lower() or not resource_id.lower().startswith(prefix.lower()):
    raise SystemExit("User-assigned identity must be in the Azure for Students subscription and medical-ai resource group.")
if "".join(char for char in identity.get("location", "").lower() if char.isalnum()) != "northcentralus":
    raise SystemExit("User-assigned identity must be in North Central US.")
client_id = identity.get("clientId", "")
principal_id = identity.get("principalId", "")
try:
    uuid.UUID(client_id)
    uuid.UUID(principal_id)
except (ValueError, AttributeError):
    raise SystemExit("User-assigned identity is missing valid client or principal IDs.")
print(client_id)
print(principal_id)
PY
)"
readarray -t identity_parts <<<"$identity_parts_output"
USER_ASSIGNED_CLIENT_ID="${identity_parts[0]}"
USER_ASSIGNED_PRINCIPAL_ID="${identity_parts[1]}"

before_app="$(az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --output json)"
APP_JSON="$before_app" USER_ASSIGNED_IDENTITY_ID="$USER_ASSIGNED_IDENTITY_ID" python3 - <<'PY'
import json
import os

app = json.loads(os.environ["APP_JSON"])
expected_identity_id = os.environ["USER_ASSIGNED_IDENTITY_ID"].lower()
props = app.get("properties", {})
ingress = props.get("configuration", {}).get("ingress", {})
template = props.get("template", {})
containers = template.get("containers", [])
rules = ingress.get("ipSecurityRestrictions", []) or []
allows = [rule for rule in rules if rule.get("action", "").lower() == "allow"]
if ingress.get("external") is not True or ingress.get("targetPort") != 8000 or ingress.get("allowInsecure") is not False:
    raise SystemExit("Existing HTTPS ingress is not in the expected state; refusing to alter it.")
if not allows or any(not rule.get("ipAddressRange", "").endswith("/32") for rule in allows):
    raise SystemExit("Existing ingress does not have the expected narrow IPv4 allowlist; refusing to alter it.")
if template.get("scale", {}).get("minReplicas") != 0 or template.get("scale", {}).get("maxReplicas") != 1:
    raise SystemExit("Existing scale limits are not 0-1; refusing to alter them.")
resources = containers[0].get("resources", {}) if containers else {}
if float(resources.get("cpu", 0)) != 0.5 or resources.get("memory") not in {"1Gi", "1.0Gi"}:
    raise SystemExit("Existing app resources are not 0.5 vCPU / 1 GiB; refusing to alter them.")
env = containers[0].get("env", []) if containers else []
api_key_env = next((item for item in env if item.get("name") == "API_KEY"), None)
secret_names = {item.get("name") for item in props.get("configuration", {}).get("secrets", [])}
if not api_key_env or not api_key_env.get("secretRef") or api_key_env["secretRef"] not in secret_names:
    raise SystemExit("Existing API_KEY secret reference is missing; refusing to change authentication.")
if any(item.get("name") == "MODEL_PATH" for item in env):
    raise SystemExit("Existing MODEL_PATH is set; refusing to replace model configuration implicitly.")
identity = app.get("identity") or {}
identity_type = identity.get("type", "").lower()
identity_ids = {item.lower() for item in (identity.get("userAssignedIdentities") or {})}
if "systemassigned" in identity_type:
    raise SystemExit("Existing system-assigned identity requires a separate review.")
if identity_ids - {expected_identity_id}:
    raise SystemExit("Existing app has a different user-assigned identity; refusing to replace it.")
PY

app_contract() {
  APP_JSON="$1" python3 - <<'PY'
import json
import os

app = json.loads(os.environ["APP_JSON"])
props = app.get("properties", {})
ingress = props.get("configuration", {}).get("ingress", {})
template = props.get("template", {})
containers = template.get("containers", [])
env = containers[0].get("env", []) if containers else []
api_key_env = next((item for item in env if item.get("name") == "API_KEY"), {})
contract = {
    "ingress": {
        "external": ingress.get("external"),
        "targetPort": ingress.get("targetPort"),
        "allowInsecure": ingress.get("allowInsecure"),
        "ipSecurityRestrictions": sorted(
            ingress.get("ipSecurityRestrictions", []) or [],
            key=lambda rule: rule.get("name", ""),
        ),
    },
    "scale": {
        "minReplicas": template.get("scale", {}).get("minReplicas"),
        "maxReplicas": template.get("scale", {}).get("maxReplicas"),
    },
    "resources": containers[0].get("resources", {}) if containers else {},
    "apiKeySecretRef": api_key_env.get("secretRef"),
}
print(json.dumps(contract, sort_keys=True, separators=(",", ":")))
PY
}
before_contract="$(app_contract "$before_app")"

app_identity="$(az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --output json)"
if ! APP_JSON="$app_identity" USER_ASSIGNED_IDENTITY_ID="$USER_ASSIGNED_IDENTITY_ID" python3 - <<'PY'
import json
import os

app = json.loads(os.environ["APP_JSON"])
identity = app.get("identity") or {}
assigned = {item.lower() for item in (identity.get("userAssignedIdentities") or {})}
if os.environ["USER_ASSIGNED_IDENTITY_ID"].lower() not in assigned:
    raise SystemExit(1)
PY
then
  az containerapp identity assign \
    --name "$APP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --user-assigned "$USER_ASSIGNED_IDENTITY_ID" \
    --output none
fi

storage_id="$(az storage account show --name "$STORAGE_ACCOUNT" --resource-group "$RESOURCE_GROUP" --query id -o tsv)"
container_scope="${storage_id}/blobServices/default/containers/${MODEL_CONTAINER}"
reader_assignment="$(az role assignment list \
  --assignee-object-id "$USER_ASSIGNED_PRINCIPAL_ID" \
  --scope "$container_scope" \
  --query "[?roleDefinitionName=='Storage Blob Data Reader'].id | [0]" \
  --output tsv)"
if [[ -z "$reader_assignment" || "$reader_assignment" == "None" ]]; then
  az role assignment create \
    --assignee-object-id "$USER_ASSIGNED_PRINCIPAL_ID" \
    --assignee-principal-type ServicePrincipal \
    --role "Storage Blob Data Reader" \
    --scope "$container_scope" \
    --output none
  sleep 30
fi

quota_scope="${storage_id}/blobServices/default/containers/${QUOTA_CONTAINER}"
quota_assignment="$(az role assignment list \
  --assignee-object-id "$USER_ASSIGNED_PRINCIPAL_ID" \
  --scope "$quota_scope" \
  --query "[?roleDefinitionName=='Storage Blob Data Contributor'].id | [0]" \
  --output tsv)"
if [[ -z "$quota_assignment" || "$quota_assignment" == "None" ]]; then
  az role assignment create \
    --assignee-object-id "$USER_ASSIGNED_PRINCIPAL_ID" \
    --assignee-principal-type ServicePrincipal \
    --role "Storage Blob Data Contributor" \
    --scope "$quota_scope" \
    --output none
  sleep 30
fi

az containerapp update \
  --name "$APP_NAME" \
  --resource-group "$RESOURCE_GROUP" \
  --image "$IMAGE" \
  --set-env-vars \
    MODEL_MODE=trained \
    "MODEL_BLOB_URL=$MODEL_BLOB_URL" \
    "MODEL_BLOB_SHA256=$MODEL_BLOB_SHA256" \
    "AZURE_CLIENT_ID=$USER_ASSIGNED_CLIENT_ID" \
    "PUBLIC_RATE_LIMIT_BLOB_URL=$PUBLIC_RATE_LIMIT_BLOB_URL" \
    'MODEL_LABELS=["1","2","3","4","5"]' \
    MODEL_NAME=ResNet-18 \
    MODEL_VERSION=fold_1 \
  --output none

after_app="$(az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --output json)"
after_contract="$(app_contract "$after_app")"
[[ "$before_contract" == "$after_contract" ]] || {
  echo "Post-deployment verification found an ingress, API-key, scale, or resource change; investigate immediately." >&2
  exit 1
}
APP_JSON="$after_app" python3 - "$IMAGE" "$MODEL_BLOB_URL" "$MODEL_BLOB_SHA256" "$USER_ASSIGNED_IDENTITY_ID" "$USER_ASSIGNED_CLIENT_ID" "$PUBLIC_RATE_LIMIT_BLOB_URL" <<'PY'
import json
import os
import sys

app = json.loads(os.environ["APP_JSON"])
expected_image, expected_url, expected_hash, expected_identity_id, expected_client_id, expected_quota_url = sys.argv[1:]
props = app.get("properties", {})
containers = props.get("template", {}).get("containers", [])
container = containers[0] if containers else {}
env = {item.get("name"): item for item in container.get("env", [])}
if container.get("image") != expected_image:
    raise SystemExit("Deployed immutable image tag did not match the requested tag.")
if env.get("MODEL_MODE", {}).get("value") != "trained":
    raise SystemExit("MODEL_MODE was not set to trained.")
if env.get("MODEL_BLOB_URL", {}).get("value") != expected_url:
    raise SystemExit("MODEL_BLOB_URL does not match the requested model source.")
if env.get("MODEL_BLOB_SHA256", {}).get("value") != expected_hash:
    raise SystemExit("MODEL_BLOB_SHA256 does not match the verified artifact.")
if env.get("AZURE_CLIENT_ID", {}).get("value") != expected_client_id:
    raise SystemExit("AZURE_CLIENT_ID does not match the user-assigned identity.")
if env.get("PUBLIC_RATE_LIMIT_BLOB_URL", {}).get("value") != expected_quota_url:
    raise SystemExit("PUBLIC_RATE_LIMIT_BLOB_URL does not match the existing private quota container.")
if env.get("API_KEY", {}).get("secretRef") is None:
    raise SystemExit("API_KEY secret reference is missing after deployment.")
identity = app.get("identity") or {}
assigned = {item.lower() for item in (identity.get("userAssignedIdentities") or {})}
if "SystemAssigned" in identity.get("type", "") or expected_identity_id.lower() not in assigned:
    raise SystemExit("Expected user-assigned identity is missing after deployment.")
PY

fqdn="$(az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" \
  --query properties.configuration.ingress.fqdn -o tsv)"
printf 'Trained-model deployment configured with immutable image %s.\n' "$IMAGE"
printf 'Existing HTTPS endpoint and ingress allowlist were preserved: https://%s\n' "$fqdn"
printf 'API_KEY secret value was not read, changed, or rotated.\n'
