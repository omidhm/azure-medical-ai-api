#!/usr/bin/env bash
set -euo pipefail

RESOURCE_GROUP="medical-ai"
APP_NAME="medical-ai-api"
KEY_FILE="${API_KEY_FILE:-$HOME/.config/medical-ai/api-key}"

az account set --subscription "Azure for Students"
fqdn="$(az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" --query properties.configuration.ingress.fqdn -o tsv)"
[[ -n "$fqdn" && "$fqdn" != "None" ]] || { echo "App has no external HTTPS hostname." >&2; exit 1; }
[[ -s "$KEY_FILE" ]] || { echo "API key file is missing: $KEY_FILE" >&2; exit 1; }
API_URL="https://$fqdn" API_KEY_FILE="$KEY_FILE" python3 - <<'PY'
import binascii
import json
import os
import struct
import urllib.error
import urllib.request
import zlib


def chunk(name, data):
    return (
        struct.pack(">I", len(data))
        + name
        + data
        + struct.pack(">I", binascii.crc32(name + data) & 0xFFFFFFFF)
    )


pixels = b"\x00" + b"\xff\xff\xff" * 32
image = (
    b"\x89PNG\r\n\x1a\n"
    + chunk(b"IHDR", struct.pack(">2I5B", 32, 1, 8, 2, 0, 0, 0))
    + chunk(b"IDAT", zlib.compress(pixels))
    + chunk(b"IEND", b"")
)
boundary = "----azure-medical-ai-demo"
body = (
    f"--{boundary}\r\n"
    'Content-Disposition: form-data; name="file"; filename="synthetic.png"\r\n'
    "Content-Type: image/png\r\n\r\n"
).encode() + image + f"\r\n--{boundary}--\r\n".encode()


def post(api_key=None):
    headers = {"Content-Type": f"multipart/form-data; boundary={boundary}"}
    if api_key is not None:
        headers["X-API-Key"] = api_key
    request = urllib.request.Request(
        f'{os.environ["API_URL"]}/predict', data=body, headers=headers, method="POST"
    )
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            return response.status, json.load(response)
    except urllib.error.HTTPError as error:
        return error.code, None


status, _ = post()
if status != 401:
    raise SystemExit(f"Expected unauthorized inference to return 401; received {status}.")
print("Unauthenticated inference: HTTP 401.")

api_key = open(os.environ["API_KEY_FILE"], encoding="ascii").read().strip()
for _ in range(5):
    status, result = post(api_key)
    if status != 200 or result.get("class") != "bright" or result.get("demo") is not True:
        raise SystemExit(f"Authorized synthetic inference failed or returned unexpected data (HTTP {status}).")
status, _ = post(api_key)
if status != 429:
    raise SystemExit(f"Expected the sixth request in a minute to return 429; received {status}.")
print("Five authorized synthetic inferences returned HTTP 200; the sixth was rate-limited with HTTP 429.")
PY

printf 'HTTPS endpoint: https://%s\n' "$fqdn"