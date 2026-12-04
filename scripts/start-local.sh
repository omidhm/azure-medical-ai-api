#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export API_KEY="${API_KEY:-$(openssl rand -hex 32)}"
export MODEL_MODE="${MODEL_MODE:-demo}"
unset MODEL_PATH
.venv/bin/uvicorn app.main:app --host 127.0.0.1 --port "${PORT:-8000}"
