# Existing Azure release workflow

This repository has one approved release path for the existing Container App. It is intentionally separate from provisioning and from the legacy full deployment script.

## What changes are automatic

After a change is merged to `main`, GitHub Actions runs tests, shell validation, private-file checks, Docker build, and publishes two public GHCR tags:

- `ghcr.io/omidhm/azure-medical-ai-api:main` (convenience tag)
- `ghcr.io/omidhm/azure-medical-ai-api:<40-character-merge-commit-sha>` (deployment tag)

Always deploy the 40-character SHA tag, never `main` or a feature-branch tag. The SHA tag is immutable and identifies exactly what was tested and published.

## UI or application-code release

1. Merge the reviewed pull request into `main` and wait for the `CI` workflow to pass.
2. Confirm the workflow's `Publish image to GitHub Container Registry` step passed.
3. In an institutionally authorized Azure Portal Cloud Shell session, select the approved subscription. Cloud Shell may be ephemeral; repeat this after every restart:

   ```bash
   az account set --subscription <verified-Azure-for-Students-subscription-id>
   az account show --query '{name:name,id:id,state:state}' --output json
   ```

   Stop unless the result is the expected enabled subscription.
4. Run the release tool with the merged commit SHA:

   ```bash
   export AZURE_SUBSCRIPTION_ID=<verified-Azure-for-Students-subscription-id>
   ./scripts/release-existing-app.sh \
     --image ghcr.io/omidhm/azure-medical-ai-api:<merged-main-commit-sha>
   ```

   The tool verifies the public image manifest, target app, North Central US location, existing user-assigned identity, API-key secret reference, HTTPS ingress, Consumption profile, 0–1 scaling, 0.5 CPU, and 1 GiB memory. It then updates only the image, compares the protected configuration before and after, waits for a healthy active revision, and checks `/health` and the public page.
5. Treat a nonzero exit as a failed release. Do not add flags or rerun the full deployment script. Inspect the error and use the rollback procedure below if the app is unhealthy.

The tool never reads or prints secret values, never creates resources, and never changes IAM, storage permissions, ingress, scaling, CPU, or memory.

## Private model-artifact release

A model release still uses a tested application image, but also requires an approved private Blob artifact and its SHA-256 digest. The Blob URL must be HTTPS, contain no SAS query string, and use a private model container separate from `prediction-quota`.

Provide both the new and previous model artifact values so an automated rollback is possible. These values are artifact identifiers and digests; do not use credentials or SAS URLs:

```bash
export AZURE_SUBSCRIPTION_ID=<verified-Azure-for-Students-subscription-id>
./scripts/release-existing-app.sh \
  --image ghcr.io/omidhm/azure-medical-ai-api:<merged-main-commit-sha> \
  --model-blob-url https://<account>.blob.core.windows.net/<model-container>/<new-model-blob> \
  --model-sha256 <64-lowercase-hex-digest> \
  --rollback-model-blob-url https://<account>.blob.core.windows.net/<model-container>/<previous-model-blob> \
  --rollback-model-sha256 <previous-64-lowercase-hex-digest>
```

The model path changes only `MODEL_BLOB_URL` and `MODEL_BLOB_SHA256`; it does not assign identities, grant roles, create storage, change secrets, or change the model labels/configuration. The application downloads and verifies the model at startup. If the revision, `/health`, or public page check fails, the tool restores the previous image and model identifiers.

Do not pass a local path, a SAS URL, a patient dataset, a checkpoint, a storage key, or an API key. Private weights remain outside Git and GHCR.

## Rollback

The release tool prints the previous image after a successful release. To perform a manual image-only rollback, use that exact previous immutable tag:

```bash
az containerapp update \
  --name medical-ai-api \
  --resource-group medical-ai \
  --image ghcr.io/omidhm/azure-medical-ai-api:<previous-immutable-sha> \
  --only-show-errors
```

Then verify the active revision and public health endpoint:

```bash
az containerapp revision list \
  --name medical-ai-api \
  --resource-group medical-ai \
  --all \
  --query '[].{name:name,active:properties.active,health:properties.healthState,provisioningState:properties.provisioningState,image:properties.template.containers[0].image}' \
  --output table

curl --fail-with-body --silent --show-error --max-time 30 \
  https://medical-ai-api.wonderfulrock-f7997bdf.northcentralus.azurecontainerapps.io/health
```

For a model release, use the previous model URL and digest with the same image-only command plus `--set-env-vars MODEL_BLOB_URL=... MODEL_BLOB_SHA256=...`, or rerun the release tool with the previous values. Never restore a model without restoring its matching verified digest.

## Why the legacy script is not used

[`scripts/deploy-azure.sh`](../scripts/deploy-azure.sh) is a provisioning-oriented operator script. It validates and may assign identities and Blob roles, and it sets production environment variables. It is not the routine update path for this existing app. Do not run it for a UI, code, or model release.
