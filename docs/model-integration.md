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

## Existing Container App deployment

The Azure scripts are deliberately scoped to the existing `medical-ai-api` app and `medical-env` environment. After the immutable public GHCR image has passed CI:

1. Authenticate with Azure CLI. The deploy script verifies the public immutable GHCR tag anonymously and requires no additional GitHub OAuth scope. Set `STORAGE_ACCOUNT` to an available 3-24 character lowercase alphanumeric name if the documented default is unavailable.
2. Set `MODEL_FILE` to the validated private TorchScript `.pt` artifact and run `scripts/provision-model-storage.sh`. It transfers only that `.pt` artifact (never the raw `.pth` checkpoint), stores its SHA-256 as Blob metadata, and removes any temporary container-scoped upload role after transfer.
3. Create a dedicated user-assigned identity in `medical-ai` and North Central US, then set `USER_ASSIGNED_IDENTITY_ID` to its full Azure resource ID. For example: `az identity create --name medical-ai-api-model-reader --resource-group medical-ai --location northcentralus --query id -o tsv`.
4. Use the script's `MODEL_BLOB_URL` and `MODEL_BLOB_SHA256` output with `IMAGE=ghcr.io/omidhm/azure-medical-ai-api:<40-character-commit-sha>` and `USER_ASSIGNED_IDENTITY_ID` when running `scripts/deploy-azure.sh`.
5. Set `API_KEY_FILE` to the existing private API-key file and run `scripts/verify-azure.sh` for health, trained-mode metadata, API-key behavior, and one synthetic-image inference.

Deployment refuses mutable image tags, public containers, invalid model digests, missing budget alerts, and unexpected existing infrastructure. It assigns the supplied user-assigned identity `Storage Blob Data Reader` only on the model container. It does not read or rotate the existing API-key secret, alter the URL or IP allowlist, change HTTPS, scaling, CPU, memory, or logging, or deploy patient images. The verification script reads the existing private API key file without printing it; if that key does not match the deployed secret, verification stops without changing credentials.

The approved Hot LRS storage estimate for the 44,850,999-byte model is about `$0.00093/month` for stored bytes, plus operations and data-transfer charges. The `$10` budget is an alert, not a hard cap. No Private Endpoint or VNet integration is included.
