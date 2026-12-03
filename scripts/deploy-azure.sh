#!/usr/bin/env bash
set -euo pipefail

RESOURCE_GROUP="medical-ai"
LOCATION="northcentralus"
ENVIRONMENT="medical-env"
APP_NAME="medical-ai-api"
SUBSCRIPTION_NAME="Azure for Students"
IMAGE="ghcr.io/omidhm/azure-medical-ai-api:main"
KEY_FILE="${API_KEY_FILE:-$HOME/.config/medical-ai/api-key}"

command -v az >/dev/null || { echo "Azure CLI is required." >&2; exit 1; }
command -v gh >/dev/null || { echo "GitHub CLI is required to verify the public GHCR image." >&2; exit 1; }
command -v openssl >/dev/null || { echo "OpenSSL is required." >&2; exit 1; }
az account set --subscription "$SUBSCRIPTION_NAME"
subscription_name="$(az account show --query name -o tsv)"
[[ "$subscription_name" == "$SUBSCRIPTION_NAME" ]] || {
  echo "Refusing to deploy to subscription '$subscription_name'." >&2
  exit 1
}

package_visibility="$(gh api users/omidhm/packages/container/azure-medical-ai-api --jq .visibility 2>/dev/null || true)"
[[ "$package_visibility" == "public" ]] || {
  echo "The GHCR image package must exist and be public before Azure provisioning." >&2
  exit 1
}
package_tags="$(gh api --paginate users/omidhm/packages/container/azure-medical-ai-api/versions --jq '.[].metadata.container.tags[]?' 2>/dev/null || true)"
grep -Fxq "main" <<<"$package_tags" || {
  echo "The public GHCR package does not have the main image tag; publish it from GitHub Actions first." >&2
  exit 1
}

az group show --name "$RESOURCE_GROUP" --output none
budgets="$(az consumption budget list --resource-group "$RESOURCE_GROUP" --output json)"
python3 -c '
import json, sys
budgets = json.load(sys.stdin)
budget = next((b for b in budgets if b.get("name") == "MedicalAI"), None)
if budget is None or float(budget.get("amount", 0)) > 10 or budget.get("timeGrain", "").lower() != "monthly":
    raise SystemExit("Required MedicalAI budget (<= $10/month) is missing or exceeds $10.")
if not any(
    alert.get("enabled")
    and float(alert.get("threshold", 101)) <= 100
    and alert.get("contactEmails")
    for alert in budget.get("notifications", {}).values()
):
    raise SystemExit("MedicalAI budget has no enabled email alert at or below 100%.")
' <<<"$budgets"

environment="$(az containerapp env show --name "$ENVIRONMENT" --resource-group "$RESOURCE_GROUP" --output json 2>/dev/null || true)"
if [[ -z "$environment" ]]; then
  az containerapp env create \
    --name "$ENVIRONMENT" \
    --resource-group "$RESOURCE_GROUP" \
    --location "$LOCATION" \
    --logs-destination none \
    --tags project=azure-medical-ai-api
else
  environment_location="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("location",""))' <<<"$environment")"
  environment_location="$(printf '%s' "$environment_location" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  [[ "$environment_location" == "$LOCATION" ]] || {
    echo "Existing environment is in '$environment_location', not '$LOCATION'; refusing to modify it." >&2
    exit 1
  }
  logging_disabled="$(python3 -c '
import json,sys
config=json.load(sys.stdin).get("properties",{}).get("appLogsConfiguration",{}) or {}
print(config.get("destination") in (None,"none") and not config.get("logAnalyticsConfiguration") and not config.get("azureMonitorConfiguration"))
' <<<"$environment")"
  [[ "$logging_disabled" == "True" ]] || {
    echo "Existing environment has a log storage destination; refusing to alter a shared environment." >&2
    exit 1
  }
  non_consumption_profiles="$(python3 -c '
import json,sys
profiles=json.load(sys.stdin).get("properties",{}).get("workloadProfiles",[]) or []
print(",".join(p.get("workloadProfileType","") for p in profiles if p.get("workloadProfileType") != "Consumption"))
' <<<"$environment")"
  [[ -z "$non_consumption_profiles" ]] || {
    echo "Existing environment has non-Consumption workload profiles; refusing to deploy." >&2
    exit 1
  }
fi

if [[ ! -s "$KEY_FILE" ]]; then
  mkdir -p "$(dirname "$KEY_FILE")"
  chmod 700 "$(dirname "$KEY_FILE")"
  umask 077
  openssl rand -hex 32 >"$KEY_FILE"
fi
chmod 600 "$KEY_FILE"
api_key="$(<"$KEY_FILE")"
[[ "$api_key" =~ ^[a-f0-9]{64}$ ]] || {
  echo "API key file must contain a 64-character hexadecimal key." >&2
  exit 1
}

client_ip="${CLIENT_IPV4:-$(curl -fsS --max-time 10 https://api.ipify.org)}"
python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$client_ip"
client_cidr="${client_ip}/32"

app_exists=false
if az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --output none 2>/dev/null; then
  app_exists=true
fi

if [[ "$app_exists" == false ]]; then
  az containerapp create \
    --name "$APP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --environment "$ENVIRONMENT" \
    --image "$IMAGE" \
    --cpu 0.5 \
    --memory 1.0Gi \
    --min-replicas 0 \
    --max-replicas 1 \
    --secrets "api-key=$api_key" \
    --env-vars API_KEY=secretref:api-key \
    --tags project=azure-medical-ai-api
else
  az containerapp ingress enable \
    --name "$APP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --type internal \
    --target-port 8000 \
    --allow-insecure false
  existing_rules="$(az containerapp ingress access-restriction list --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --output json)"
  deny_rules="$(python3 -c 'import json,sys; print("\n".join(r["name"] for r in json.load(sys.stdin) if r.get("action","").lower()=="deny"))' <<<"$existing_rules")"
  while IFS= read -r rule_name; do
    [[ -n "$rule_name" ]] || continue
    az containerapp ingress access-restriction remove \
      --name "$APP_NAME" \
      --resource-group "$RESOURCE_GROUP" \
      --rule-name "$rule_name"
  done <<<"$deny_rules"
  az containerapp secret set \
    --name "$APP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --secrets "api-key=$api_key"
  az containerapp update \
    --name "$APP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --image "$IMAGE" \
    --cpu 0.5 \
    --memory 1.0Gi \
    --min-replicas 0 \
    --max-replicas 1 \
    --set-env-vars API_KEY=secretref:api-key
fi
unset api_key

az containerapp ingress enable \
  --name "$APP_NAME" \
  --resource-group "$RESOURCE_GROUP" \
  --type internal \
  --target-port 8000 \
  --allow-insecure false
az containerapp ingress access-restriction set \
  --name "$APP_NAME" \
  --resource-group "$RESOURCE_GROUP" \
  --rule-name current-client \
  --ip-address "$client_cidr" \
  --action Allow \
  --description "Deployment client IPv4 allowlist"
az containerapp ingress enable \
  --name "$APP_NAME" \
  --resource-group "$RESOURCE_GROUP" \
  --type external \
  --target-port 8000 \
  --allow-insecure false

environment="$(az containerapp env show --name "$ENVIRONMENT" --resource-group "$RESOURCE_GROUP" --output json)"
python3 -c '
import json,sys
env=json.load(sys.stdin)
props=env.get("properties",{})
logs=props.get("appLogsConfiguration",{}) or {}
if logs.get("destination") not in (None,"none") or logs.get("logAnalyticsConfiguration") or logs.get("azureMonitorConfiguration"):
    raise SystemExit("Verification failed: environment logging is not disabled.")
profiles=props.get("workloadProfiles",[]) or []
if any(p.get("workloadProfileType") != "Consumption" for p in profiles):
    raise SystemExit("Verification failed: environment has a non-Consumption workload profile.")
' <<<"$environment"

app_config="$(az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --output json)"
python3 - "$client_cidr" "$app_config" <<'PY'
import json,sys
app=json.loads(sys.argv[2])
expected_ip=sys.argv[1]
props=app.get("properties",{})
ingress=props.get("configuration",{}).get("ingress",{})
if ingress.get("external") is not True or ingress.get("targetPort") != 8000 or ingress.get("allowInsecure") is True:
    raise SystemExit("Verification failed: HTTPS external ingress is misconfigured.")
rules=ingress.get("ipSecurityRestrictions",[]) or []
if not any(r.get("action","").lower()=="allow" and r.get("ipAddressRange")==expected_ip for r in rules):
    raise SystemExit("Verification failed: deployment client IP allow rule is missing.")
scale=props.get("template",{}).get("scale",{})
if scale.get("minReplicas") != 0 or scale.get("maxReplicas") != 1:
    raise SystemExit("Verification failed: replica limits are not 0-1.")
containers=props.get("template",{}).get("containers",[])
resources=containers[0].get("resources",{}) if containers else {}
if float(resources.get("cpu",0)) != 0.5 or resources.get("memory") not in ("1Gi","1.0Gi"):
    raise SystemExit("Verification failed: container resources are not 0.5 vCPU / 1 GiB.")
PY

fqdn="$(az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --query properties.configuration.ingress.fqdn -o tsv)"
printf 'Deployment configured: https://%s\n' "$fqdn"
printf 'Allowed client IPv4: %s\nAPI key stored locally at: %s\n' "$client_cidr" "$KEY_FILE"