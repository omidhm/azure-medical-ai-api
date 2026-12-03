# Azure Medical AI API

Portfolio demonstration of PyTorch image inference using FastAPI, Docker and Azure Container Apps. The deterministic demo classifies synthetic images as bright or dark. It is not a trained medical classifier or clinical device.

## Local setup (Python 3.11)
```bash
python -m venv .venv
source .venv/bin/activate
pip install torch==2.7.0 --index-url https://download.pytorch.org/whl/cpu
pip install -r requirements-dev.txt
python -m pytest -q
uvicorn app.main:app --port 8000
```
Open http://localhost:8000/docs.
```bash
python -c "from PIL import Image; Image.new('RGB',(64,64),'white').save('sample.png')"
curl -F file=@sample.png http://localhost:8000/predict
```
Expected class: bright. Confidence is an uncalibrated softmax score.

## Docker
```bash
docker build -t image-api .
docker run --rm -p 8000:8000 image-api
```

## Azure deployment
Requires Azure CLI and an active subscription. Charges may apply.
```bash
az login
az extension add --name containerapp --upgrade
az group create --name image-api-demo --location eastus
az containerapp up --name image-api-demo --resource-group image-api-demo --location eastus --source . --ingress external --target-port 8000
az containerapp show -n image-api-demo -g image-api-demo --query properties.configuration.ingress.fqdn -o tsv
```
Append /docs or /health to the HTTPS endpoint. This unauthenticated demo is for synthetic images only. Delete the dedicated resource group when finished to avoid ongoing charges:
```bash
az group delete --name image-api-demo --yes
```

## Architecture
Image upload → validation → RGB resize and tensor conversion → PyTorch inference → JSON response.

## Bring your own model
Export an authorized model to TorchScript with input [1,3,224,224] and output logits [1,num_classes]. Set MODEL_PATH to its path and MODEL_LABELS to a JSON array of labels in training order. Match preprocessing exactly to training, including normalization and interpolation. Validate on held-out data. Checkpoints are excluded from Git and Docker builds; arrange private delivery separately. Never upload patient data or restricted weights.

## Interview topics
- FastAPI: typed HTTP interface and OpenAPI documentation.
- Docker: reproducible runtime.
- Inference mode: avoids gradient tracking.
- Model loaded once: reduces request latency.
- CI: tests and container build on pushes.
- Production gaps: authentication, rate limits, monitoring, privacy and model governance.

Azure deployment is manual; no cloud resources are provisioned automatically.
