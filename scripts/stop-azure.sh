#!/usr/bin/env bash
set -euo pipefail

az account set --subscription "Azure for Students"
revision="$(az containerapp show --name medical-ai-api --resource-group medical-ai --query properties.latestRevisionName -o tsv)"
[[ -n "$revision" && "$revision" != "None" ]] || { echo "No revision found." >&2; exit 1; }
az containerapp revision deactivate \
  --name medical-ai-api \
  --resource-group medical-ai \
  --revision "$revision"
printf 'Deactivated revision %s. The app will not serve requests until restarted.\n' "$revision"