#!/usr/bin/env bash
set -euo pipefail

az account set --subscription "Azure for Students"
resource_id="$(az containerapp show --name medical-ai-api --resource-group medical-ai --query id -o tsv)"
az resource invoke-action --action stop --ids "$resource_id" --output none
printf 'Container App stopped. Run scripts/start-azure.sh to restore the allowlisted HTTPS endpoint.\n'