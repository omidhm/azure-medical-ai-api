#!/usr/bin/env bash
set -euo pipefail

az account set --subscription "Azure for Students"
revision="$(az containerapp show --name medical-ai-api --resource-group medical-ai --query properties.latestRevisionName -o tsv)"
[[ -n "$revision" && "$revision" != "None" ]] || { echo "No revision found." >&2; exit 1; }
az containerapp revision activate \
  --name medical-ai-api \
  --resource-group medical-ai \
  --revision "$revision"
printf 'Activated revision %s. Replicas remain configured to scale from zero to one.\n' "$revision"