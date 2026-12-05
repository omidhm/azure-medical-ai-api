# Model Integration

This project supports public demo mode and private PyTorch/TorchScript trained mode.

## TorchScript

Export a CPU-compatible module with output shape `[1, number_of_classes]`:

```bash
python scripts/export-model.py /private/checkpoint.pth /private/model.pt \
  --labels '["class-a","class-b"]'
```

Run it privately:

```bash
export MODEL_MODE=trained
export MODEL_PATH=/private/model.pt
export MODEL_LABELS='["class-a","class-b"]'
export API_KEY="$(openssl rand -hex 32)"
uvicorn app.main:app --host 127.0.0.1 --port 8000
```

For a raw `.pth` state dictionary, the loader constructs torchvision ResNet-18 and replaces `fc` with the configured class count. Verify that the architecture, state-dict keys, class order, dimensions, channel count, resize/crop, and normalization exactly match the original experiment.

Do not place private weights in the public repository or public Docker image. Use private Azure storage/managed identity for authorized cloud deployment and validate numerical consistency with synthetic inputs before deployment.

## Azure Blob with managed identity

For an authorized Azure deployment, set `MODEL_MODE=trained`, `MODEL_BLOB_URL` to one HTTPS Azure Blob URL, and `MODEL_BLOB_SHA256` to the expected 64-character SHA-256 digest. Do not use a SAS query string. `MODEL_PATH` and `MODEL_BLOB_URL` are mutually exclusive.

Disable anonymous blob access and require HTTPS/TLS. Assign a dedicated user-assigned managed identity to the Container App and grant it `Storage Blob Data Reader` only at the model container scope. Set `AZURE_CLIENT_ID` to that identity's client ID so the SDK selects it explicitly. The client ID is an identifier, not a credential. The app downloads the blob to a temporary file at startup, verifies its digest, loads it, and removes the temporary file. Startup fails if identity access, download, digest verification, or model loading fails; it never falls back to demo mode.

The storage endpoint may be internet-routable while the blob remains private through disabled anonymous access and identity-based authorization. If institutional policy requires a private network endpoint, integrate the Container Apps environment with a VNet and estimate that networking separately before provisioning.

## Existing verified Azure deployment

The existing deployment is already running; do not recreate or provision its resources to verify it. Its approved configuration is:

- Subscription: Azure for Students; resource group `medical-ai`; North Central US.
- Container App `medical-ai-api`; environment `medical-env`; Consumption, 0.5 vCPU, 1 GiB, minimum 0 / maximum 1 replica.
- Immutable GHCR image `ghcr.io/omidhm/azure-medical-ai-api:d8af7e583c2c48929d9071d6664f3bc53eaea79d`, published by GitHub Actions.
- Private model Blob in the existing `medicalaisosf1` account and `models` container, read by `medical-ai-api-model-reader` with container-scoped `Storage Blob Data Reader`.
- Private quota Blob in the separate `prediction-quota` container; the same identity has `Storage Blob Data Contributor` scoped only to that container. ETag conditional updates persist the 5/minute and 50/day quota.
- The existing API key remains a Container Apps secret reference. Public `/` and `/predict/synthetic` work without it; `/predict` requires it.
- The image, real ResNet-18 Fold 1 inference, upload 401, quota 429 before/after Portal Stop/Start, and external public demo were verified on 2026-12-04.

Local Azure CLI and device-code authentication returned `AADSTS53003`. Use Azure Portal Cloud Shell when institutionally permitted; select and verify the Azure for Students subscription every time the Cloud Shell session restarts. Do not retry blocked local authentication or bypass Conditional Access.

For future updates to this existing deployment, use the repository's [Azure release workflow](./azure-release.md) for the preflight, immutable image update, model-artifact update, health checks, and rollback. The detailed operator runbook is maintained in the private `omidhm/reusable-ai-deployment` repository (authenticated access required). Do not run `scripts/provision-model-storage.sh`, create another storage account/identity, grant your personal account Blob data access, use storage account keys, or change ingress before all checks pass. The runbook covers immutable GHCR tags, production/test quota Blobs, scoped permissions, the Cloud Shell sequence, and Express-environment Portal Stop/Start.

## New project provisioning

For a different project, first inventory and reuse approved resources. The provisioning scripts are not evidence that a resource is approved or free. Request approval and estimate costs before creating storage, identities, Container Apps environments, network integration, or logging. Never use private model weights in Git, GHCR, or a public Docker build context.
