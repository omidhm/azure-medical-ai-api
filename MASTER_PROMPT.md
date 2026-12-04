# Agent Instructions for the Existing Medical AI API

Read `README.md`, `docs/security.md`, `docs/model-integration.md`, and the verified Azure runbook before making changes.

## Verified current state

- Public website: `https://medical-ai-api.wonderfulrock-f7997bdf.northcentralus.azurecontainerapps.io/`
- Existing resources: subscription Azure for Students, resource group `medical-ai`, region North Central US, app `medical-ai-api`, environment `medical-env`.
- Deployed image: `ghcr.io/omidhm/azure-medical-ai-api:d8af7e583c2c48929d9071d6664f3bc53eaea79d`.
- Model: actual private ResNet-18 Fold 1 weights, five classes, original preprocessing (RGB, resize 224x224, tensor [0,1], no normalization); trained responses report `demo=false`.
- Public `GET /`, `GET /health`, `GET /model-info`, and `POST /predict/synthetic`; synthetic route is keyless.
- `POST /predict` for uploaded images requires the existing `api-key` secret reference. Never retrieve, print, rotate, or generate that key.
- Persistent global inference limits: five requests/minute and 50/day, private Blob counter with ETag concurrency, managed identity, fail-closed storage behavior.
- Consumption, 0.5 vCPU, 1 GiB, minimum 0 / maximum 1 replica, HTTPS. Public access has been enabled after live verification.

## Scope and guardrails

- This repository is already working. Do not redeploy, rebuild, retrain, modify Azure, change ingress/authentication, or alter the deployed image unless the user explicitly asks.
- When source work is requested, keep changes surgical and preserve the ResNet-18 architecture, private weights, labels, preprocessing, inference contract, API-key protection, and persistent quota.
- Use synthetic images only; never upload patient data, research data, model weights, secrets, or credentials to GitHub or external tools.
- Do not create paid resources, storage accounts, identities, or Azure Files mounts.
- Do not use storage account keys or grant the operator personal Blob data access.
- Do not claim authorized upload success unless tested through a securely available key without exposing it.

## Azure access

Local Azure CLI and device-code authentication previously failed with UIC Conditional Access (`AADSTS53003`). Do not retry local login or bypass policy. If Azure work is explicitly requested and institutionally permitted, use Azure Portal Cloud Shell, then run `az account set --subscription "Azure for Students"` and verify with `az account show` after every session restart.

For this Express Container Apps environment, `az containerapp revision restart` is unsupported and `az containerapp stop` was unrecognized. Portal Overview Stop/Start was the verified restart process. The detailed operator runbook is in the private `omidhm/reusable-ai-deployment` repository (authenticated access required).
