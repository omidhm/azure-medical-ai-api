# Azure Medical AI API

A portfolio demonstration of PyTorch image inference with FastAPI, Docker, GitHub Actions, GitHub Container Registry (GHCR), and Azure Container Apps. The included deterministic model classifies synthetic images as `bright` or `dark`. **It is not a trained or clinically validated medical classifier, is not a medical device, and must not be used for diagnosis or patient care.**

## Architecture

```text
GitHub push
  -> GitHub Actions: tests + Docker build + publish image to GHCR
  -> Azure Container Apps Consumption environment (North Central US; scale 0-1)
     -> HTTPS ingress, allowlisted IPv4 /32, API-key-protected inference
     -> image validation (5 MiB limit) -> CPU PyTorch demo inference -> JSON
```

The source repository is public. The GHCR image is public so Azure can pull it without an Azure Container Registry or registry credentials; the deployed API is restricted by both an IP allowlist and an API key. No patient images or private model weights are part of this deployment.

## Local development and tests

Python 3.11 is used in CI. On macOS/Linux:

```bash
python3.11 -m venv .venv
source .venv/bin/activate
python -m pip install torch==2.7.0 --index-url https://download.pytorch.org/whl/cpu
python -m pip install -r requirements-dev.txt
python -m pytest -q
```

Run the API locally with a throwaway key (do not reuse the Azure key):

```bash
export API_KEY="$(openssl rand -hex 32)"
uvicorn app.main:app --port 8000
```

Create a synthetic image and call the authenticated endpoint from another terminal:

```bash
python -c "from PIL import Image; Image.new('RGB',(64,64),'white').save('/tmp/synthetic.png')"
curl -H "X-API-Key: $API_KEY" -F file=@/tmp/synthetic.png http://localhost:8000/predict
```

Expected output identifies `bright`; confidence is an uncalibrated softmax score. `/health` is a liveness endpoint and does not return model predictions.

## Azure deployment

Prerequisites: Azure CLI with the `containerapp` extension, GitHub CLI authenticated with repository write access, Python 3.11, and OpenSSL. The scripts target the existing `Azure for Students` subscription and resource group `medical-ai` (located in East US); Container Apps resources use North Central US because the subscription's region policy blocks East US. They do not create a resource group or a budget.

1. Authenticate and explicitly select the student subscription:

   ```bash
   az login
   az account set --subscription "Azure for Students"
   az account show --query "{name:name,id:id,state:state}" --output table
   ```

2. Confirm the `MedicalAI` resource-group monthly budget is present and no more than $10. It alerts at 50%, 80%, and 100% actual cost and 100% forecasted cost. A budget is an alert, **not a spending cap**. Do not upgrade the subscription to pay-as-you-go.
3. On a push to `main`, GitHub Actions runs tests and publishes `ghcr.io/omidhm/azure-medical-ai-api:main`. To run it manually: `gh workflow run CI --ref main`; wait for the run to succeed before deployment.
4. Review the projected cost and approve provisioning before running:

   ```bash
   ./scripts/deploy-azure.sh
   ```

The deployment script verifies the subscription, existing resource group and budget, reuses `medical-env` if it is in North Central US and Consumption-only, and creates it with `--logs-destination none` if absent. It does not create a Log Analytics workspace. For a new environment, the Consumption plan is the default (no dedicated workload profiles). It creates/reuses `medical-ai-api` with 0.5 vCPU, 1 GiB RAM, minimum 0 and maximum 1 replica. Ingress is internal while the allow rule for the deployment client's IPv4 `/32` is installed, and only then switched to external HTTPS with insecure HTTP disabled.

The random 256-bit API key is created locally at `~/.config/medical-ai/api-key` with owner-only permissions and uploaded only as the Container Apps secret `api-key`. The script never prints the key. To use it locally in a shell without displaying it:

```bash
export API_KEY="$(<"$HOME/.config/medical-ai/api-key")"
curl -H "X-API-Key: $API_KEY" -F file=@/tmp/synthetic.png "https://YOUR-APP-FQDN/predict"
unset API_KEY
```

The allowlist covers one IPv4 address. If your ISP changes it, run the deployment script again from the new network. To verify an outside network is denied, dispatch the **Verify network restriction** GitHub Actions workflow and supply the HTTPS endpoint; GitHub-hosted runners should receive HTTP 403.

Do not publish the API key, add it to GitHub, or include it in shell command history.

### Current deployment (verified)

- HTTPS endpoint: `https://medical-ai-api.wonderfulrock-f7997bdf.northcentralus.azurecontainerapps.io` (inference is not open to the public internet).
- Resource group: `medical-ai` (East US); Container Apps environment: `medical-env` (North Central US, Consumption-only); app: `medical-ai-api`.
- App resources: 0.5 vCPU, 1 GiB RAM, minimum 0 / maximum 1 replica. HTTPS external ingress requires the deployment client's single IPv4 `/32`; the address is intentionally not published. Insecure HTTP is disabled.
- Logging: environment log destination is unset/disabled, with no Log Analytics workspace or log analytics configuration.
- Verification: live synthetic image inference returned `bright`; missing API key returned HTTP 401; five requests returned HTTP 200 and the sixth in the minute returned HTTP 429; a GitHub-hosted runner outside the allowlist received HTTP 403. The local suite also tests the 50/day limiter and >5 MiB rejection. The model remains a demonstration, not a medical classifier.

### Cost and spending protection

- The environment and app use Container Apps **Consumption** only, with scale to zero. Azure's published Consumption grant includes 180,000 vCPU-seconds, 360,000 GiB-seconds, and 2 million requests per subscription per month. No compute usage charge applies while replicas are at zero. Actual charges depend on the subscription's remaining shared grant, active inference time, current East US prices, and any network egress.
- Current North Central US retail rates are $0.000024 per active vCPU-second and $0.000003 per active GiB-second; requests are $0.40 per million after the 2-million monthly grant. At 0.5 vCPU and 1 GiB:

  | Scenario (30-day month) | CPU | Memory | Requests | Estimated total |
  | --- | ---: | ---: | ---: | ---: |
  | No replicas / idle | $0 | $0 | $0 | $0 |
  | 50 requests/day, each keeping the app fully active for a conservative 5 minutes, with subscription free grants already consumed elsewhere | $5.40 | $1.35 | <$0.01 | about $6.75 |
  | Continuously active 24/7, after monthly free grants | $26.78 | $6.70 | $0 within grant | about $33.48 |

  These are estimates, not quotes. The first usage scenario assumes 1,500 requests/month and 300 billable active seconds per request; actual time may be lower. The continuous-use case exceeds $20. The 50/day in-memory limiter resets on scale-to-zero/restarts and therefore is not a reliable billing cap. Scale to zero, IP restrictions, and API-key authentication reduce exposure but **cannot guarantee** a $20 maximum. Keep the app deactivated except during demonstrations and monitor subscription costs.
- No ACR, VM, Kubernetes, database, GPU, paid Azure ML endpoint, dedicated Container Apps profile, or Log Analytics storage is provisioned. GHCR is used for the container image. Azure resource creation, image egress, and other subscription activity may still consume credits.
- The $10 monthly budget sends alerts only; it does not prevent charges or automatically stop services. Azure for Students spending protection is enabled as a subscription-level credit limit and can suspend service after credits are exhausted. Never switch to pay-as-you-go.
- Check **Cost Management + Billing → Cost analysis** for the `Azure for Students` subscription, select the current month, and group by resource. Usage and budget alerts can be delayed. Compare reported actual and forecast spend regularly; do not rely on alerts as a hard limit.

### Stop, restart, and delete

```bash
./scripts/stop-azure.sh       # deactivate the app revision
./scripts/start-azure.sh      # reactivate the latest revision (still scales 0-1)
./scripts/cleanup-azure.sh    # delete this app; delete medical-env only if this project created it
```

The cleanup script deliberately keeps the existing `medical-ai` resource group and any pre-existing/shared environment. Confirm removal in the Azure portal and check Cost Analysis afterward. The local API-key file is not deleted automatically; remove it yourself when no longer needed.

## API and security

| Route | Authentication | Behavior |
| --- | --- | --- |
| `GET /health` | None | Liveness only; returns status and whether the model is the demo |
| `POST /predict` | `X-API-Key` header | Accepts multipart image; returns class, uncalibrated confidence, and `demo` flag |

Inference compares the key in constant time. Uploads over 5 MiB or images over 16 megapixels are rejected. The in-memory limiter allows five inferences per rolling minute and fifty per rolling day **per Python process**. It is not a distributed quota: counters reset on restart/scale-to-zero and would not coordinate across replicas. The configured maximum of one replica and one Uvicorn worker make it useful as a demo safeguard, not production-grade abuse prevention. A production system should enforce quotas at a shared gateway (for example, API Management) or shared store and add durable monitoring.

Ingress permits only the deployment client's IPv4 `/32`; all other inbound addresses are denied. HTTPS is enabled and insecure HTTP is disabled. IP filtering is network-level defense in depth, not a substitute for API-key rotation or application authentication. The GHCR image and public source do not contain the deployment key.

Use synthetic images only. Do not send patient data, PHI, confidential model files, or other sensitive material to this demo.

## Replace the demonstration model

Train and validate your own authorized model outside this repository. Export a TorchScript module with input shape `[1, 3, 224, 224]` and logits shape `[1, number_of_labels]`; store weights privately and never commit them. Set `MODEL_PATH` to the mounted model file and `MODEL_LABELS` to a JSON array in training order. Update preprocessing in `app/main.py` to exactly match training (color channels, resize/interpolation, scaling, and normalization), run tests on held-out data, and document dataset provenance, limitations, and evaluation results. A model that emits clinical predictions requires appropriate independent validation, governance, and regulatory review before any clinical use.

## Interview questions

1. **Why Azure Container Apps?** Managed container hosting provides HTTPS ingress and event-driven autoscaling without managing virtual machines or Kubernetes; the Consumption plan can scale replicas to zero.
2. **Why Docker?** It packages the Python runtime and pinned dependencies into a reproducible image, separating build-time from runtime concerns.
3. **How is the REST API protected?** Inference requires a constant-time-checked API key over HTTPS, and Azure ingress allows only a configured client IP. The health endpoint exposes no inference.
4. **How does CI/CD work?** GitHub Actions runs tests and builds on pushes and pull requests; successful `main` runs publish an immutable SHA-tagged and moving `main` image to GHCR. Deployment is a deliberate, separately approved Azure CLI step.
5. **How does autoscaling work, and what are its limits?** Minimum zero and maximum one replica allow idle scale-to-zero and bounded concurrency. Cold starts are possible; in-process rate-limit counters reset with process lifecycle and are not a production quota system.
