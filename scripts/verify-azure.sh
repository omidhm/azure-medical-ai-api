#!/usr/bin/env bash
set -euo pipefail

RESOURCE_GROUP="medical-ai"
APP_NAME="medical-ai-api"
SUBSCRIPTION_NAME="Azure for Students"
KEY_FILE="${API_KEY_FILE:?Set API_KEY_FILE to the existing private API key file; the script never generates or rotates credentials.}"

command -v az >/dev/null || { echo "Azure CLI is required." >&2; exit 1; }
command -v python3 >/dev/null || { echo "Python 3 is required." >&2; exit 1; }
[[ -s "$KEY_FILE" ]] || {
  echo "Existing API key file is missing: $KEY_FILE. Refusing to generate or rotate credentials." >&2
  exit 1
}
key_mode="$(stat -c '%a' "$KEY_FILE")"
(( (8#$key_mode & 077) == 0 )) || {
  echo "API key file permissions must not allow group or other access." >&2
  exit 1
}

az account set --subscription "$SUBSCRIPTION_NAME"
fqdn="$(az containerapp show \
  --name "$APP_NAME" \
  --resource-group "$RESOURCE_GROUP" \
  --query properties.configuration.ingress.fqdn \
  -o tsv)"
[[ -n "$fqdn" && "$fqdn" != "None" ]] || {
  echo "Existing Container App has no HTTPS hostname." >&2
  exit 1
}

API_URL="https://$fqdn" API_KEY_FILE="$KEY_FILE" python3 - <<'PY'
import binascii
import json
import math
import os
import struct
import urllib.error
import urllib.request
import zlib

api_url = os.environ["API_URL"]


def get_json(path):
    with urllib.request.urlopen(f"{api_url}{path}", timeout=30) as response:
        return json.load(response)


def png_chunk(name, data):
    return (
        struct.pack(">I", len(data))
        + name
        + data
        + struct.pack(">I", binascii.crc32(name + data) & 0xFFFFFFFF)
    )


def synthetic_png():
    width = height = 32
    row = b"\x00" + b"\x80\x80\x80" * width
    pixels = row * height
    return (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", struct.pack(">2I5B", width, height, 8, 2, 0, 0, 0))
        + png_chunk(b"IDAT", zlib.compress(pixels))
        + png_chunk(b"IEND", b"")
    )


def post_prediction(api_key):
    boundary = "----synthetic-model-verification"
    image = synthetic_png()
    body = (
        f"--{boundary}\r\n"
        'Content-Disposition: form-data; name="file"; filename="synthetic.png"\r\n'
        "Content-Type: image/png\r\n\r\n"
    ).encode() + image + f"\r\n--{boundary}--\r\n".encode()
    headers = {"Content-Type": f"multipart/form-data; boundary={boundary}"}
    if api_key is not None:
        headers["X-API-Key"] = api_key
    request = urllib.request.Request(
        f"{api_url}/predict", data=body, headers=headers, method="POST"
    )
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            return response.status, json.load(response)
    except urllib.error.HTTPError as error:
        return error.code, None


health = get_json("/health")
info = get_json("/model-info")
if health.get("status") != "ok" or health.get("model_ready") is not True or health.get("demo") is not False:
    raise SystemExit("Health check did not confirm a ready trained model.")
labels = info.get("class_labels")
if info.get("demo") is not False or labels != ["1", "2", "3", "4", "5"]:
    raise SystemExit("Model metadata does not match the authorized ResNet-18 Fold 1 configuration.")

status, _ = post_prediction(None)
if status != 401:
    raise SystemExit(f"Unauthenticated prediction should return HTTP 401; received HTTP {status}.")

with open(os.environ["API_KEY_FILE"], encoding="ascii") as key_file:
    api_key = key_file.read().strip()
if len(api_key) < 32:
    raise SystemExit("Existing API key is invalid; refusing to alter credentials.")

status, result = post_prediction(api_key)
if status != 200 or not isinstance(result, dict):
    raise SystemExit(
        f"Authenticated synthetic prediction failed with HTTP {status}; existing API key was not changed."
    )
probabilities = result.get("probabilities")
if (
    result.get("demo") is not False
    or result.get("predicted_class") not in labels
    or not isinstance(probabilities, dict)
    or set(probabilities) != set(labels)
):
    raise SystemExit("Prediction output does not match the trained-model response contract.")
values = [probabilities[label] for label in labels]
if any(not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0 for value in values):
    raise SystemExit("Prediction contains invalid probabilities.")
if abs(sum(values) - 1.0) > 1e-4:
    raise SystemExit("Prediction probabilities do not sum to one.")
if abs(float(result.get("confidence", -1)) - probabilities[result["predicted_class"]]) > 1e-6:
    raise SystemExit("Predicted-class probability does not match confidence.")
if not isinstance(result.get("inference_time_ms"), (int, float)) or result["inference_time_ms"] < 0:
    raise SystemExit("Inference time is missing or invalid.")

print("Health and model metadata: trained Fold 1 ready; demo=false.")
print("Authentication: unauthorized request rejected; existing API key accepted.")
print("Synthetic prediction: HTTP 200; probabilities and response shape verified.")
PY

printf 'Verified HTTPS endpoint: https://%s\n' "$fqdn"
