#!/usr/bin/env bash
set -euo pipefail

az account set --subscription "Azure for Students"
resource_id="$(az containerapp show --name medical-ai-api --resource-group medical-ai --query id -o tsv)"
az resource invoke-action --action start --ids "$resource_id" --output none
printf 'Container App started. Replicas remain configured to scale from zero to one.\n'