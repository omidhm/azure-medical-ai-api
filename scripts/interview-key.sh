#!/usr/bin/env bash
set -euo pipefail

SUBSCRIPTION_NAME="Azure for Students"
RESOURCE_GROUP="medical-ai"
ENVIRONMENT="medical-env"
APP_NAME="medical-ai-api"
STORAGE_ACCOUNT="${STORAGE_ACCOUNT:-medicalaisosf1}"
FILE_SHARE="interviewusage"
STORAGE_NAME="interviewusage"
KEY_FILE="${INTERVIEW_KEY_FILE:-$HOME/.config/medical-ai/interview-api-key}"
ACTION="${1:-status}"

for command_name in az openssl python3; do
  command -v "$command_name" >/dev/null || {
    printf 'Required command is missing: %s\n' "$command_name" >&2
    exit 1
  }
done

az account set --subscription "$SUBSCRIPTION_NAME"
subscription_name="$(az account show --query name -o tsv)"
subscription_state="$(az account show --query state -o tsv)"
[[ "$subscription_name" == "$SUBSCRIPTION_NAME" && "$subscription_state" == "Enabled" ]] || {
  echo "Azure for Students is not the active enabled subscription." >&2
  exit 1
}

generate_key() {
  mkdir -p "$(dirname "$KEY_FILE")"
  chmod 700 "$(dirname "$KEY_FILE")"
  umask 077
  openssl rand -hex 32 >"$KEY_FILE"
  chmod 600 "$KEY_FILE"
}

read_key() {
  [[ -s "$KEY_FILE" ]] || generate_key
  interview_key="$(<"$KEY_FILE")"
  [[ "$interview_key" =~ ^[a-fA-F0-9]{64}$ ]] || {
    echo "Interview key file must contain 64 hexadecimal characters." >&2
    exit 1
  }
  printf '%s' "${interview_key,,}"
  unset interview_key
}

provision_usage_storage() {
  az storage account show \
    --name "$STORAGE_ACCOUNT" \
    --resource-group "$RESOURCE_GROUP" \
    --output none

  az storage share-rm create \
    --resource-group "$RESOURCE_GROUP" \
    --storage-account "$STORAGE_ACCOUNT" \
    --name "$FILE_SHARE" \
    --quota 1 \
    --output none

  account_key="$(az storage account keys list \
    --resource-group "$RESOURCE_GROUP" \
    --account-name "$STORAGE_ACCOUNT" \
    --query '[0].value' \
    --output tsv)"
  [[ -n "$account_key" && "$account_key" != "None" ]] || {
    echo "Unable to retrieve the existing storage account key." >&2
    exit 1
  }

  az containerapp env storage set \
    --name "$ENVIRONMENT" \
    --resource-group "$RESOURCE_GROUP" \
    --storage-name "$STORAGE_NAME" \
    --access-mode ReadWrite \
    --azure-file-account-name "$STORAGE_ACCOUNT" \
    --azure-file-account-key "$account_key" \
    --azure-file-share-name "$FILE_SHARE" \
    --output none
  unset account_key

  subscription_id="$(az account show --query id -o tsv)"
  resource_url="https://management.azure.com/subscriptions/${subscription_id}/resourceGroups/${RESOURCE_GROUP}/providers/Microsoft.App/containerApps/${APP_NAME}?api-version=2025-07-01"
  app_json="$(az rest --method get --url "$resource_url")"
  patch_json="$(APP_JSON="$app_json" python3 - <<'PY'
import json
import os

app = json.loads(os.environ["APP_JSON"])
props = app["properties"]
template = props["template"]
volumes = template.setdefault("volumes", [])
if not any(volume.get("name") == "interviewusage" for volume in volumes):
    volumes.append({
        "name": "interviewusage",
        "storageType": "AzureFile",
        "storageName": "interviewusage",
    })
containers = template.get("containers", [])
if not containers:
    raise SystemExit("Container App has no container.")
mounts = containers[0].setdefault("volumeMounts", [])
if not any(mount.get("volumeName") == "interviewusage" for mount in mounts):
    mounts.append({
        "volumeName": "interviewusage",
        "mountPath": "/data",
    })
print(json.dumps({
    "properties": {
        "template": template,
    },
}))
PY
)"
az rest --method patch --url "$resource_url" --body "$patch_json" --output none
unset patch_json app_json

az containerapp update \
  --name "$APP_NAME" \
  --resource-group "$RESOURCE_GROUP" \
  --set-env-vars INTERVIEW_USAGE_DB=/data/interview_usage.sqlite3 \
  --output none
}

activate_key() {
  provision_usage_storage
  interview_key="$(read_key)"
  umask 077
  expiry="$(python3 - <<'PY'
import time
print(int(time.time()) + 7 * 86400)
PY
)"
  az containerapp secret set \
    --name "$APP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --secrets "interview-api-key=$interview_key" \
    --only-show-errors \
    --output none
  az containerapp update \
    --name "$APP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --set-env-vars \
      INTERVIEW_API_KEY=secretref:interview-api-key \
      "INTERVIEW_KEY_EXPIRY=$expiry" \
    --only-show-errors \
    --output none
  unset interview_key expiry
  echo "Interview key activated for seven days with a limit of 20 predictions per UTC day."
}

renew_key() {
  provision_usage_storage
  interview_key="$(read_key)"
  expiry="$(python3 - <<'PY'
import time
print(int(time.time()) + 7 * 86400)
PY
)"
  az containerapp secret set \
    --name "$APP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --secrets "interview-api-key=$interview_key" \
    --only-show-errors \
    --output none
  az containerapp update \
    --name "$APP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --set-env-vars \
      INTERVIEW_API_KEY=secretref:interview-api-key \
      "INTERVIEW_KEY_EXPIRY=$expiry" \
    --only-show-errors \
    --output none
  unset interview_key expiry
  echo "Interview key renewed for seven days."
}

rotate_key() {
  generate_key
  renew_key
  echo "Interview key rotated; the previous key is no longer valid."
}

revoke_key() {
  az containerapp update \
    --name "$APP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --remove-env-vars INTERVIEW_API_KEY INTERVIEW_KEY_EXPIRY \
    --only-show-errors \
    --output none
  az containerapp secret remove \
    --name "$APP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --secret-names interview-api-key \
    --only-show-errors \
    --output none
  rm -f -- "$KEY_FILE"
  echo "Interview key revoked."
}

case "$ACTION" in
  activate) activate_key ;;
  renew) renew_key ;;
  rotate) rotate_key ;;
  revoke) revoke_key ;;
  status)
    [[ -s "$KEY_FILE" ]] && echo "Private interview key file exists; Azure activation status requires live verification." || echo "No local private interview key file exists."
    ;;
  *)
    echo "Usage: $0 {activate|renew|rotate|revoke|status}" >&2
    exit 2
    ;;
esac
