#!/usr/bin/env bash
set -euo pipefail

RESOURCE_GROUP="medical-ai"
APP_NAME="medical-ai-api"
ENVIRONMENT="medical-env"

az account set --subscription "Azure for Students"
if az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --output none 2>/dev/null; then
  az containerapp delete --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --yes
fi

environment="$(az containerapp env show --name "$ENVIRONMENT" --resource-group "$RESOURCE_GROUP" --output json 2>/dev/null || true)"
if [[ -n "$environment" ]]; then
  managed_by="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("tags",{}).get("project",""))' <<<"$environment")"
  if [[ "$managed_by" == "azure-medical-ai-api" ]]; then
    az containerapp env delete --name "$ENVIRONMENT" --resource-group "$RESOURCE_GROUP" --yes
  else
    printf 'Kept existing shared environment %s; it was not created by this project.\n' "$ENVIRONMENT"
  fi
fi
printf 'Deployment resources removed. Resource group %s was retained.\n' "$RESOURCE_GROUP"