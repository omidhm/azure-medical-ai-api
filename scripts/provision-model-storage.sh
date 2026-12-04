#!/usr/bin/env bash
set -euo pipefail

RESOURCE_GROUP="medical-ai"
LOCATION="northcentralus"
SUBSCRIPTION_NAME="Azure for Students"
STORAGE_ACCOUNT="${STORAGE_ACCOUNT:-medicalaisosf1}"
MODEL_CONTAINER="${MODEL_CONTAINER:-models}"
MODEL_BLOB_NAME="${MODEL_BLOB_NAME:-model.pt}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
WORKSPACE_DIR="$(dirname "$PROJECT_DIR")"
MODEL_FILE="${MODEL_FILE:-$WORKSPACE_DIR/private_models/model.pt}"

for command_name in az python3 realpath sha256sum stat; do
  command -v "$command_name" >/dev/null || {
    printf 'Required command is missing: %s\n' "$command_name" >&2
    exit 1
  }
done

[[ "$STORAGE_ACCOUNT" =~ ^[a-z0-9]{3,24}$ ]] || {
  echo "STORAGE_ACCOUNT must be 3-24 lowercase letters or numbers." >&2
  exit 1
}
[[ "$MODEL_CONTAINER" =~ ^[a-z0-9]([a-z0-9-]{1,61}[a-z0-9])?$ ]] || {
  echo "MODEL_CONTAINER is not a valid Azure Blob container name." >&2
  exit 1
}
[[ "$MODEL_BLOB_NAME" != */* && "$MODEL_BLOB_NAME" == *.pt ]] || {
  echo "MODEL_BLOB_NAME must be a single .pt blob name." >&2
  exit 1
}

model_file="$(realpath -e -- "$MODEL_FILE")"
case "$model_file" in
  "$PROJECT_DIR"/*)
    echo "Refusing to upload a model file from inside the public Git repository." >&2
    exit 1
    ;;
esac
[[ -f "$model_file" && -s "$model_file" ]] || {
  echo "Model artifact is missing or empty: $model_file" >&2
  exit 1
}
[[ "$model_file" == *.pt ]] || {
  echo "Only the validated TorchScript .pt artifact may be transferred." >&2
  exit 1
}
model_size="$(stat -c '%s' "$model_file")"
(( model_size <= 268435456 )) || {
  echo "Model artifact exceeds the 256 MiB transfer limit." >&2
  exit 1
}
model_sha256="$(sha256sum "$model_file" | cut -d ' ' -f 1)"

az account set --subscription "$SUBSCRIPTION_NAME"
subscription_name="$(az account show --query name -o tsv)"
subscription_state="$(az account show --query state -o tsv)"
[[ "$subscription_name" == "$SUBSCRIPTION_NAME" && "$subscription_state" == "Enabled" ]] || {
  echo "Refusing to provision storage outside the enabled Azure for Students subscription." >&2
  exit 1
}
az group show --name "$RESOURCE_GROUP" --output none

provider_state="$(az provider show --namespace Microsoft.Storage --query registrationState -o tsv)"
if [[ "$provider_state" != "Registered" ]]; then
  az provider register --namespace Microsoft.Storage --wait --output none
  provider_state="$(az provider show --namespace Microsoft.Storage --query registrationState -o tsv)"
  [[ "$provider_state" == "Registered" ]] || {
    echo "Microsoft.Storage provider registration did not complete." >&2
    exit 1
  }
fi

account_list="$(az storage account list --resource-group "$RESOURCE_GROUP" --output json)"
account_id="$(STORAGE_ACCOUNT_JSON="$account_list" python3 - "$STORAGE_ACCOUNT" <<'PY'
import json
import os
import sys

name = sys.argv[1]
accounts = json.loads(os.environ["STORAGE_ACCOUNT_JSON"])
matches = [account for account in accounts if account.get("name") == name]
if len(matches) > 1:
    raise SystemExit("More than one Storage account matched the requested name.")
print(matches[0].get("id", "") if matches else "")
PY
)"

if [[ -z "$account_id" ]]; then
  az storage account create \
    --name "$STORAGE_ACCOUNT" \
    --resource-group "$RESOURCE_GROUP" \
    --location "$LOCATION" \
    --sku Standard_LRS \
    --kind StorageV2 \
    --access-tier Hot \
    --https-only true \
    --min-tls-version TLS1_2 \
    --allow-blob-public-access false \
    --public-network-access Enabled \
    --tags project=azure-medical-ai-api data-classification=private-model \
    --output none
fi

account_config="$(az storage account show --name "$STORAGE_ACCOUNT" --resource-group "$RESOURCE_GROUP" --output json)"
ACCOUNT_CONFIG="$account_config" python3 - "$LOCATION" <<'PY'
import json
import os
import sys

account = json.loads(os.environ["ACCOUNT_CONFIG"])
expected_location = sys.argv[1]
checks = {
    "location": account.get("location", "").lower() == expected_location,
    "Standard_LRS": account.get("sku", {}).get("name") == "Standard_LRS",
    "Hot": account.get("accessTier") == "Hot",
    "HTTPS only": account.get("enableHttpsTrafficOnly") is True,
    "TLS 1.2": account.get("minimumTlsVersion") == "TLS1_2",
    "anonymous blob access disabled": account.get("allowBlobPublicAccess") is False,
    "internet-routable endpoint": account.get("publicNetworkAccess") == "Enabled",
}
failed = [name for name, passed in checks.items() if not passed]
if failed:
    raise SystemExit("Storage account does not meet the approved configuration: " + ", ".join(failed))
if account.get("kind") != "StorageV2":
    raise SystemExit("Storage account must use the StorageV2 kind.")
PY

containers="$(az storage container-rm list --storage-account "$STORAGE_ACCOUNT" --resource-group "$RESOURCE_GROUP" --output json)"
container_exists="$(CONTAINERS_JSON="$containers" python3 - "$MODEL_CONTAINER" <<'PY'
import json
import os
import sys

name = sys.argv[1]
matches = [item for item in json.loads(os.environ["CONTAINERS_JSON"]) if item.get("name") == name]
if len(matches) > 1:
    raise SystemExit("More than one model container matched.")
if matches:
    access = (matches[0].get("properties", {}).get("publicAccess") or "None").lower()
    if access not in {"none", "off"}:
        raise SystemExit("Existing model container permits public access; refusing to continue.")
    print("true")
else:
    print("false")
PY
)"
if [[ "$container_exists" == "false" ]]; then
  az storage container-rm create \
    --name "$MODEL_CONTAINER" \
    --storage-account "$STORAGE_ACCOUNT" \
    --resource-group "$RESOURCE_GROUP" \
    --public-access off \
    --fail-on-exist \
    --output none
fi

account_id="$(az storage account show --name "$STORAGE_ACCOUNT" --resource-group "$RESOURCE_GROUP" --query id -o tsv)"
container_scope="${account_id}/blobServices/default/containers/${MODEL_CONTAINER}"
user_object_id="$(az ad signed-in-user show --query id -o tsv)"
[[ "$user_object_id" =~ ^[0-9a-fA-F-]{36}$ ]] || {
  echo "Could not determine the signed-in Azure user object ID; refusing key-based upload." >&2
  exit 1
}

assignments="$(az role assignment list \
  --assignee-object-id "$user_object_id" \
  --scope "$container_scope" \
  --fill-role-definition-name true \
  --output json)"
has_upload_role="$(ASSIGNMENTS_JSON="$assignments" python3 - "$container_scope" <<'PY'
import json
import os
import sys

scope = sys.argv[1].lower()
allowed = {"storage blob data contributor", "storage blob data owner"}
print("true" if any(
    item.get("roleDefinitionName", "").lower() in allowed
    and (item.get("scope", "").lower() == scope or scope.startswith(item.get("scope", "").lower().rstrip("/") + "/"))
    for item in json.loads(os.environ["ASSIGNMENTS_JSON"])
) else "false")
PY
)"
temporary_role_id=""
verification_file=""
cleanup_upload_role() {
  status=$?
  trap - EXIT HUP INT TERM
  if [[ -n "$verification_file" && -e "$verification_file" ]]; then
    if ! rm -f -- "$verification_file"; then
      echo "Could not remove the temporary Blob verification file." >&2
      status=1
    fi
  fi
  if [[ -n "$temporary_role_id" ]]; then
    if ! az role assignment delete --ids "$temporary_role_id" --output none; then
      printf 'Upload finished, but temporary Blob upload role removal failed; remove assignment %s.\n' \
        "$temporary_role_id" >&2
      status=1
    fi
  fi
  exit "$status"
}
trap cleanup_upload_role EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ "$has_upload_role" == "false" ]]; then
  temporary_role_id="$(az role assignment create \
    --assignee-object-id "$user_object_id" \
    --assignee-principal-type User \
    --role "Storage Blob Data Contributor" \
    --scope "$container_scope" \
    --query id \
    --output tsv)"
  [[ -n "$temporary_role_id" ]] || {
    echo "Could not grant temporary container-scoped upload permission." >&2
    exit 1
  }
  sleep 30
fi

blob_exists="$(az storage blob exists \
  --account-name "$STORAGE_ACCOUNT" \
  --container-name "$MODEL_CONTAINER" \
  --name "$MODEL_BLOB_NAME" \
  --auth-mode login \
  --output json)"
if [[ "$(python3 -c 'import json,sys; print(str(json.load(sys.stdin).get("exists", False)).lower())' <<<"$blob_exists")" == "true" ]]; then
  existing_blob="$(az storage blob show \
    --account-name "$STORAGE_ACCOUNT" \
    --container-name "$MODEL_CONTAINER" \
    --name "$MODEL_BLOB_NAME" \
    --auth-mode login \
    --output json)"
  BLOB_JSON="$existing_blob" python3 - "$model_sha256" "$model_size" <<'PY'
import json
import os
import sys

blob = json.loads(os.environ["BLOB_JSON"])
expected_hash, expected_size = sys.argv[1], int(sys.argv[2])
metadata = {key.lower(): value for key, value in (blob.get("metadata") or {}).items()}
if metadata.get("sha256", "").lower() != expected_hash or blob.get("properties", {}).get("contentLength") != expected_size:
    raise SystemExit("A blob already exists at the target name but does not match this validated model; refusing overwrite.")
PY
else
  az storage blob upload \
    --account-name "$STORAGE_ACCOUNT" \
    --container-name "$MODEL_CONTAINER" \
    --name "$MODEL_BLOB_NAME" \
    --file "$model_file" \
    --auth-mode login \
    --overwrite false \
    --metadata "sha256=$model_sha256" \
    --only-show-errors \
    --output none
fi

verified_blob="$(az storage blob show \
  --account-name "$STORAGE_ACCOUNT" \
  --container-name "$MODEL_CONTAINER" \
  --name "$MODEL_BLOB_NAME" \
  --auth-mode login \
  --output json)"
BLOB_JSON="$verified_blob" python3 - "$model_sha256" "$model_size" <<'PY'
import json
import os
import sys

blob = json.loads(os.environ["BLOB_JSON"])
expected_hash, expected_size = sys.argv[1], int(sys.argv[2])
metadata = {key.lower(): value for key, value in (blob.get("metadata") or {}).items()}
if metadata.get("sha256", "").lower() != expected_hash:
    raise SystemExit("Uploaded Blob SHA-256 metadata verification failed.")
if blob.get("properties", {}).get("contentLength") != expected_size:
    raise SystemExit("Uploaded Blob size verification failed.")
PY

verification_file="$(mktemp)"
az storage blob download \
  --account-name "$STORAGE_ACCOUNT" \
  --container-name "$MODEL_CONTAINER" \
  --name "$MODEL_BLOB_NAME" \
  --file "$verification_file" \
  --auth-mode login \
  --overwrite true \
  --only-show-errors \
  --output none
downloaded_sha256="$(sha256sum "$verification_file" | cut -d ' ' -f 1)"
downloaded_size="$(stat -c '%s' "$verification_file")"
[[ "$downloaded_sha256" == "$model_sha256" && "$downloaded_size" == "$model_size" ]] || {
  echo "Downloaded Blob content did not match the source model's size and SHA-256." >&2
  exit 1
}

printf 'Private model transfer verified.\n'
printf 'Storage account: %s\nContainer: %s\nBlob: %s\n' "$STORAGE_ACCOUNT" "$MODEL_CONTAINER" "$MODEL_BLOB_NAME"
printf 'MODEL_BLOB_URL=https://%s.blob.core.windows.net/%s/%s\n' "$STORAGE_ACCOUNT" "$MODEL_CONTAINER" "$MODEL_BLOB_NAME"
printf 'MODEL_BLOB_SHA256=%s\n' "$model_sha256"
