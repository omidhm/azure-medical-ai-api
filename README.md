# Azure Medical AI API

## [**Click here to open the live ResNet-18 demo**](https://medical-ai-api.wonderfulrock-f7997bdf.northcentralus.azurecontainerapps.io/)

The public Azure website automatically runs a synthetic image through the **trained ResNet-18 Fold 1** model and displays the predicted class, all five probabilities, and inference time. No API key is required for this synthetic demonstration. Uploaded-image inference remains API-key protected.

> The live demo is for authorized research/interview use only. Do not upload patient images or confidential data.

An end-to-end medical image classification deployment framework built with PyTorch, FastAPI, Docker, GitHub Actions, and Azure Container Apps. It separates a reusable public demonstration from optional private trained-model inference.

**Research use only.** This project does not provide clinically validated predictions and must not be used for diagnosis or patient care.

## Start here

| What you want | Open |
|---|---|
| Use this project with a coding agent | [**MASTER_PROMPT.md**](./MASTER_PROMPT.md) |
| Run the trained ResNet-18 app locally | [**Run the working local demo**](#run-the-working-local-demo) |
| Review model and Azure deployment documentation | [Model integration](./docs/model-integration.md) |
| Check security and privacy requirements | [Security documentation](./docs/security.md) |

## Run the working local demo

Use a synthetic image and a local API key. Do not upload patient images or research data.

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt -r requirements-dev.txt
openssl rand -hex 32 | sed 's/^/API_KEY=/' > .env
printf 'MODEL_MODE=demo\n' >> .env
chmod 600 .env
set -a
source .env
set +a
./scripts/start-local.sh
```

Open [http://127.0.0.1:8000](http://127.0.0.1:8000), enter the local key from `.env`, select a synthetic PNG/JPG, and click **Run Prediction**.

Open [http://127.0.0.1:8000/docs](http://127.0.0.1:8000/docs) for Swagger and [http://127.0.0.1:8000/model-info](http://127.0.0.1:8000/model-info) for model metadata.

For the private ResNet-18 Fold 1 model, keep its weights outside Git and configure `MODEL_MODE=trained` plus one approved private model source. The local and cloud endpoints must report `demo=false` before the trained model is presented as running.

## Architecture

```mermaid
flowchart LR
  C[Recruiter or authorized uploader] -->|HTTPS; public synthetic or API-key-protected upload| I[Azure Container Apps]
  I -->|224x224 RGB tensor| M{ResNet-18 inference}
  M -->|five class probabilities| I
  I -->|JSON| C
  G[GitHub Actions] -->|tests and image| R[GHCR]
  R -->|public reusable image| I
```

The public Docker image contains no model weights. Private checkpoints and exported private models are mounted or deployed only through an explicitly approved secure configuration.

## Verified Azure deployment

Verified on 2026-12-04:

- Website: [Open the live ResNet-18 demo](https://medical-ai-api.wonderfulrock-f7997bdf.northcentralus.azurecontainerapps.io/)
- Existing resources: `medical-ai-api` in `medical-ai` and `medical-env`, North Central US.
- Deployed image: `ghcr.io/omidhm/azure-medical-ai-api:d8af7e583c2c48929d9071d6664f3bc53eaea79d`.
- Model: private trained ResNet-18 Fold 1; `/health`, `/model-info`, and inference return `demo=false`.
- Public website and `POST /predict/synthetic`: no API key; live browser inference returned HTTP 200 with five class probabilities.
- Uploaded-image `POST /predict`: API-key protected; an unauthenticated upload returned HTTP 401, including from the external browser.
- Quota: five requests per minute and 50 per UTC day, persisted in the existing private quota Blob using managed identity and ETag conditional updates. The 50th request succeeded, the 51st returned HTTP 429, and the 429 persisted after an Azure Portal Stop/Start.
- Azure Container Apps Consumption, 0.5 vCPU, 1 GiB memory, minimum replicas 0, maximum 1, HTTPS enabled. The public ingress IP restriction was removed only after inference, quota persistence, and upload authentication checks.

The quota limits inference calls, not all Azure charges. Budget alerts are notifications, not a hard spending limit.

## Models

- Demo mode: lightweight deterministic synthetic inference; no medical model.
- Private trained mode: torchvision ResNet-18 with a 5-output fully connected head.
- Private SOS Fold 1 checkpoint: 5 class labels (`1`, `2`, `3`, `4`, `5`).
- Exact evaluation preprocessing recovered from the training/evaluation implementation: PIL RGB conversion, resize to `224x224`, `ToTensor()` (`[0,1]`), with no normalization.

```bash
# Public demo
export API_KEY="$(openssl rand -hex 32)"
export MODEL_MODE=demo
uvicorn app.main:app --host 127.0.0.1 --port 8000

# Private trained model
export API_KEY="$(openssl rand -hex 32)"
export MODEL_MODE=trained
export MODEL_PATH=/private/path/model.pt
export MODEL_LABELS='["1","2","3","4","5"]'
uvicorn app.main:app --host 127.0.0.1 --port 8000
```

## Local setup

```bash
./scripts/setup-local.sh
./scripts/start-local.sh
./scripts/test-local.sh
```

VS Code: open **Ports**, add port `8000`, and set the forwarded address to **Private**. Do not expose this application publicly without approved network controls.

Synthetic upload:

```bash
python -c "from PIL import Image; Image.new('RGB',(64,64),'gray').save('/tmp/synthetic.png')"
curl -H "X-API-Key: $API_KEY" -F file=@/tmp/synthetic.png http://127.0.0.1:8000/predict
```

## API

| Route | Auth | Purpose |
|---|---|---|
| `GET /` | No | Interactive website |
| `GET /health` | No | Model readiness and demo/trained status |
| `GET /model-info` | No | Non-sensitive model metadata |
| `POST /predict/synthetic` | No | Synthetic image inference through the configured model |
| `POST /predict` | API key | Authenticated image inference |
| `GET /docs` | No | Swagger UI |

Example response:

```json
{
  "predicted_class": "4",
  "confidence": 0.4055432677268982,
  "probabilities": {"1":0.1240591,"2":0.1057284,"3":0.2149398,"4":0.4055433,"5":0.1497295},
  "inference_time_ms": 64.84,
  "model_name": "ResNet-18",
  "model_version": "fold_1",
  "demo": false
}
```

The returned values are model probabilities, not clinically validated confidence.

## Security and privacy

- Constant-time API-key comparison for uploaded-image inference.
- Public synthetic and authenticated inference share a global quota: five requests per minute and at most 50 inference requests per UTC day.
- In trained Azure mode, `PUBLIC_RATE_LIMIT_BLOB_URL` must point to a private counter Blob in a container separate from the model weights. Updates use ETag conditional writes; the app fails closed if the quota Blob cannot be read or updated.
- The existing managed identity has `Storage Blob Data Reader` only on the model container and `Storage Blob Data Contributor` only on the separate quota container. No new storage account or paid service is used.
- HTTPS is required. The verified recruiter website and synthetic endpoint are publicly reachable; uploaded-image inference still requires the existing API key. Health and model metadata endpoints expose status/configuration only, not credentials or model weights.
- Upload limit: 5 MiB and 16 megapixels.
- Uploaded images are held only in memory and are not stored or logged.
- Private checkpoints, exported weights, private configuration, datasets, and confidential results are excluded from Git and Docker build contexts.
- Never commit secrets or patient images.
- The request quota limits model inference but is not a hard Azure spending cap; budget alerts are notifications, not spending limits.

## Recruiter interview access

The verified Azure website accepts HTTPS clients worldwide. The site and synthetic endpoint do not require a key; uploaded-image inference continues to require the API key. The deployed Blob-backed limiter is shared across replicas and persists through restarts and scale-to-zero.

The optional interview-key helper is not part of the deployed demo. It configures an Azure Files share and handles a storage account key; the current Container App has no persistent Azure Files mount. Do not run these helpers or retrieve the deployed API key for recruiter access. The public synthetic route is keyless, and uploaded-image inference stays protected.

## Docker

```bash
docker build -t azure-medical-ai-api:local .
docker run --rm -p 8000:8000 -e API_KEY="$API_KEY" -e MODEL_MODE=demo azure-medical-ai-api:local
```

The public image intentionally starts in demo mode. A trained Azure deployment must set `PUBLIC_RATE_LIMIT_BLOB_URL` to the private daily counter Blob in the existing storage account.

## CI/CD and Azure

GitHub Actions runs tests and builds/publishes the public GHCR image under both `:main` and the full commit SHA. It has no Azure deployment job; even documentation-only pushes can build an image, but do not change the running app. For documentation-only commits where no checks are required, `[skip ci]` avoids an unnecessary image build; never use it for code changes or required checks. Azure changes are separate, explicitly approved operations. The existing app uses 0.5 vCPU, 1 GiB RAM, min 0, max 1, North Central US. The detailed operator runbook is maintained in the private `omidhm/reusable-ai-deployment` repository (authenticated access required); see [Model Integration](./docs/model-integration.md) for the public project's verified configuration. Do not rerun deployment or provisioning scripts merely to inspect the working app.

Private trained weights are never committed to this repository or baked into the public Docker image. Authorized Azure transfer is documented separately.
See [Model Integration](docs/model-integration.md) for private Blob storage and managed-identity configuration.
The helper scripts are not the procedure used to verify the current live deployment. In particular, `scripts/provision-model-storage.sh` can create a storage account/container and temporarily grant the signed-in user Blob data access, while `scripts/deploy-azure.sh` requires an existing narrow IPv4 ingress allowlist and refuses the current public, unrestricted-ingress state. Do not run these scripts against the live app. For a future deployment, review their exact effects and obtain approval first; see [Model Integration](docs/model-integration.md) for the current configuration and constraints.

## Adapting the framework

See [Model Integration](docs/model-integration.md) for a configurable preprocessing/model interface.

The page opens with the embedded educational Stage 1 image and saved model probabilities reported by the project owner for that image (Stages 1–5: 16.00%, 31.28%, 21.97%, 14.41%, 16.34%). The highest-scoring model stage is Stage 2, which differs from the supplied Stage 1 teaching label. These results were not independently reproduced and are not clinical confidence. No inference request is made for this example. Extra information shows the same scores. Replacing the image clears these results; authorized Run Prediction uses the protected API. Reset restores the example and clears the key. The introduction appears on every refresh.
