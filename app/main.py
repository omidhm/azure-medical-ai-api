import hashlib
import io
import json
import math
import os
import re
import secrets
import sqlite3
import tempfile
import time
from collections import deque
from contextlib import asynccontextmanager
from datetime import date, datetime, timezone
from pathlib import Path
from threading import Lock
from urllib.parse import urlparse

import torch
import torch.nn as nn
import numpy as np
from azure.core import MatchConditions
from azure.core.exceptions import (
    AzureError,
    ResourceExistsError,
    ResourceModifiedError,
    ResourceNotFoundError,
)
from azure.identity import ManagedIdentityCredential
from azure.storage.blob import BlobClient
from PIL import Image, UnidentifiedImageError
from fastapi import Depends, FastAPI, File, Header, HTTPException, UploadFile
from fastapi.responses import HTMLResponse
from torchvision import models
from torchvision.transforms import functional as TF


MAX_IMAGE_BYTES = 5 * 1024 * 1024
MAX_IMAGE_PIXELS = 16_000_000
PREDICTION_RATE_LIMIT_PER_MINUTE = 5
PREDICTION_RATE_LIMIT_PER_DAY = 50
RATE_LIMIT_CAS_ATTEMPTS = 128


class DemoModel(nn.Module):
    def forward(self, x):
        score = x.mean(dim=(1, 2, 3))
        logits = torch.stack([
            1.0 - score,
            0.8 - 0.4 * score,
            0.6 - 0.1 * score,
            0.4 + 0.1 * score,
            0.2 + 0.8 * score,
        ], dim=1)
        return logits


def parse_labels():
    raw = os.getenv("MODEL_LABELS", '["1","2","3","4","5"]')
    try:
        labels = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise RuntimeError("MODEL_LABELS must be a valid JSON array") from exc
    if not isinstance(labels, list) or not labels or not all(isinstance(x, str) and x for x in labels):
        raise RuntimeError("MODEL_LABELS must contain at least one non-empty string")
    if len(set(labels)) != len(labels):
        raise RuntimeError("MODEL_LABELS must not contain duplicate class names")
    return labels


def load_trained_model(path, labels):
    model_path = Path(path)
    if not model_path.is_file():
        raise RuntimeError(f"Trained model file not found: {model_path}")
    try:
        if model_path.suffix.lower() in {".pt", ".jit"}:
            model = torch.jit.load(str(model_path), map_location="cpu")
        else:
            model = models.resnet18(weights=None)
            model.fc = nn.Linear(model.fc.in_features, len(labels))
            state = torch.load(str(model_path), map_location="cpu", weights_only=True)
            if isinstance(state, dict) and "state_dict" in state:
                state = state["state_dict"]
            model.load_state_dict(state, strict=True)
    except Exception as exc:
        raise RuntimeError(f"Failed to load trained model {model_path.name}: {exc}") from exc
    model.eval()
    return model


def load_trained_model_from_blob(blob_url, labels, expected_sha256):
    parsed_url = urlparse(blob_url)
    hostname = parsed_url.hostname or ""
    blob_path = [part for part in parsed_url.path.split("/") if part]
    if (
        parsed_url.scheme != "https"
        or not hostname.endswith(".blob.core.windows.net")
        or parsed_url.username is not None
        or parsed_url.password is not None
        or parsed_url.query
        or parsed_url.fragment
        or len(blob_path) < 2
    ):
        raise RuntimeError("MODEL_BLOB_URL must be an HTTPS Azure Blob URL without SAS credentials")
    if not re.fullmatch(r"[a-fA-F0-9]{64}", expected_sha256):
        raise RuntimeError("MODEL_BLOB_SHA256 must be a 64-character hexadecimal SHA-256 digest")

    client_id = os.getenv("AZURE_CLIENT_ID", "").strip() or None
    credential = ManagedIdentityCredential(client_id=client_id)
    try:
        blob_client = BlobClient.from_blob_url(blob_url, credential=credential)
        suffix = Path(parsed_url.path).suffix.lower()
        with tempfile.NamedTemporaryFile(suffix=suffix or ".pt") as model_file:
            blob_client.download_blob().readinto(model_file)
            model_file.flush()
            digest = hashlib.sha256()
            with open(model_file.name, "rb") as downloaded:
                for chunk in iter(lambda: downloaded.read(1024 * 1024), b""):
                    digest.update(chunk)
            if not secrets.compare_digest(digest.hexdigest(), expected_sha256.lower()):
                raise RuntimeError("Downloaded Azure Blob model failed SHA-256 verification")
            return load_trained_model(model_file.name, labels)
    except AzureError as exc:
        raise RuntimeError("Unable to download trained model from the configured Azure Blob") from exc
    finally:
        credential.close()


def parse_private_blob_url(blob_url, setting_name):
    parsed_url = urlparse(blob_url)
    hostname = (parsed_url.hostname or "").lower()
    blob_path = [part for part in parsed_url.path.split("/") if part]
    if (
        parsed_url.scheme != "https"
        or not hostname.endswith(".blob.core.windows.net")
        or parsed_url.username is not None
        or parsed_url.password is not None
        or parsed_url.query
        or parsed_url.fragment
        or len(blob_path) < 2
    ):
        raise RuntimeError(f"{setting_name} must be an HTTPS Azure Blob URL without SAS credentials")
    return hostname, blob_path[0], "/".join(blob_path[1:])


def build_rate_limit_blob_client(blob_url, client_id):
    credential = ManagedIdentityCredential(client_id=client_id or None)
    return BlobClient.from_blob_url(blob_url, credential=credential), credential


def reserve_prediction_slot(blob_client, minute_limited=True, now=None):
    timestamp = time.time() if now is None else now
    today = datetime.fromtimestamp(timestamp, timezone.utc).date().isoformat()
    new_state = {
        "date": today,
        "count": 1,
        "recent_requests": [timestamp] if minute_limited else [],
    }

    for attempt in range(RATE_LIMIT_CAS_ATTEMPTS):
        try:
            properties = blob_client.get_blob_properties()
        except ResourceNotFoundError:
            try:
                blob_client.upload_blob(
                    json.dumps(new_state, separators=(",", ":")),
                    overwrite=False,
                    match_condition=MatchConditions.IfMissing,
                )
                return 1
            except (ResourceExistsError, ResourceModifiedError):
                continue

        if not properties.etag:
            raise HTTPException(503, "Rate-limit storage did not provide an entity tag")
        try:
            payload = blob_client.download_blob(
                etag=properties.etag,
                match_condition=MatchConditions.IfNotModified,
            ).readall()
        except (ResourceNotFoundError, ResourceModifiedError):
            continue

        try:
            state = json.loads(payload)
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise HTTPException(503, "Rate-limit storage state is invalid") from exc
        stored_date = state.get("date") if isinstance(state, dict) else None
        count = state.get("count") if isinstance(state, dict) else None
        recent_requests = state.get("recent_requests") if isinstance(state, dict) else None
        try:
            stored_day = date.fromisoformat(stored_date)
        except (TypeError, ValueError) as exc:
            raise HTTPException(503, "Rate-limit storage state is invalid") from exc
        if (
            stored_day.isoformat() != stored_date
            or isinstance(count, bool)
            or not isinstance(count, int)
            or count < 0
            or count > PREDICTION_RATE_LIMIT_PER_DAY
            or not isinstance(recent_requests, list)
            or any(
                isinstance(request_time, bool)
                or not isinstance(request_time, (int, float))
                or not math.isfinite(request_time)
                for request_time in recent_requests
            )
        ):
            raise HTTPException(503, "Rate-limit storage state is invalid")
        if stored_day.isoformat() > today:
            raise HTTPException(503, "Rate-limit storage date is ahead of UTC")
        if stored_day.isoformat() < today:
            count = 0
            recent_requests = []

        recent_requests = [
            request_time
            for request_time in recent_requests
            if 0 <= timestamp - request_time < 60
        ]
        if count >= PREDICTION_RATE_LIMIT_PER_DAY:
            raise HTTPException(429, "Daily request limit reached")
        if minute_limited and len(recent_requests) >= PREDICTION_RATE_LIMIT_PER_MINUTE:
            raise HTTPException(429, "Minute request limit reached")

        updated_state = {
            "date": today,
            "count": count + 1,
            "recent_requests": recent_requests + ([timestamp] if minute_limited else []),
        }
        try:
            blob_client.upload_blob(
                json.dumps(updated_state, separators=(",", ":")),
                overwrite=True,
                etag=properties.etag,
                match_condition=MatchConditions.IfNotModified,
            )
            return count + 1
        except ResourceModifiedError:
            time.sleep(min(0.001 * (attempt + 1), 0.01))

    raise HTTPException(503, "Rate-limit storage is busy; retry the request")


@asynccontextmanager
async def lifespan(app):
    app.state.api_key = os.environ.get("API_KEY", "")
    if len(app.state.api_key) < 32:
        raise RuntimeError("API_KEY must contain at least 32 characters")
    app.state.interview_key = os.environ.get("INTERVIEW_API_KEY", "")
    expiry_text = os.environ.get("INTERVIEW_KEY_EXPIRY", "").strip()
    app.state.interview_expiry = int(expiry_text) if expiry_text.isdigit() else 0
    app.state.interview_usage_db = os.environ.get(
        "INTERVIEW_USAGE_DB", "/tmp/interview_usage.sqlite3"
    )
    app.state.interview_usage_lock = Lock()
    app.state.public_quota_blob = None
    app.state.public_quota_credential = None
    app.state.prediction_usage_lock = Lock()
    mode = os.getenv("MODEL_MODE", "demo").strip().lower()
    if mode not in {"demo", "trained"}:
        raise RuntimeError("MODEL_MODE must be 'demo' or 'trained'")
    db_directory = os.path.dirname(app.state.interview_usage_db)
    if db_directory:
        os.makedirs(db_directory, exist_ok=True)
    with sqlite3.connect(app.state.interview_usage_db) as db:
        db.execute(
            "CREATE TABLE IF NOT EXISTS interview_usage "
            "(key_hash TEXT NOT NULL, day TEXT NOT NULL, count INTEGER NOT NULL, "
            "PRIMARY KEY (key_hash, day))"
        )
    app.state.labels = parse_labels()
    model_path = os.getenv("MODEL_PATH", "").strip()
    model_blob_url = os.getenv("MODEL_BLOB_URL", "").strip()
    model_blob_sha256 = os.getenv("MODEL_BLOB_SHA256", "").strip()
    rate_limit_blob_url = os.getenv("PUBLIC_RATE_LIMIT_BLOB_URL", "").strip()
    if mode == "trained" and not rate_limit_blob_url:
        raise RuntimeError(
            "PUBLIC_RATE_LIMIT_BLOB_URL is required when MODEL_MODE=trained"
        )
    if rate_limit_blob_url:
        quota_host, quota_container, _ = parse_private_blob_url(
            rate_limit_blob_url, "PUBLIC_RATE_LIMIT_BLOB_URL"
        )
        if model_blob_url:
            model_host, model_container, _ = parse_private_blob_url(
                model_blob_url, "MODEL_BLOB_URL"
            )
            if quota_host != model_host or quota_container == model_container:
                raise RuntimeError(
                    "Rate-limit Blob must use the model storage account in a separate container"
                )
    if mode == "trained":
        if bool(model_path) == bool(model_blob_url):
            raise RuntimeError("MODEL_MODE=trained requires exactly one of MODEL_PATH or MODEL_BLOB_URL")
        if model_blob_url:
            if not model_blob_sha256:
                raise RuntimeError("MODEL_BLOB_URL requires MODEL_BLOB_SHA256")
            app.state.model = load_trained_model_from_blob(
                model_blob_url, app.state.labels, model_blob_sha256
            )
        else:
            if model_blob_sha256:
                raise RuntimeError("MODEL_BLOB_SHA256 requires MODEL_BLOB_URL")
            app.state.model = load_trained_model(model_path, app.state.labels)
        app.state.demo = False
    else:
        if model_path or model_blob_url or model_blob_sha256:
            raise RuntimeError("MODEL_MODE=demo cannot use trained-model configuration")
        app.state.model = DemoModel().eval()
        app.state.demo = True
    app.state.model_name = os.getenv("MODEL_NAME", "ResNet-18")
    app.state.model_version = os.getenv("MODEL_VERSION", "demonstration" if app.state.demo else "fold_1")
    if rate_limit_blob_url:
        client_id = os.getenv("AZURE_CLIENT_ID", "").strip()
        app.state.public_quota_blob, app.state.public_quota_credential = (
            build_rate_limit_blob_client(rate_limit_blob_url, client_id)
        )
    app.state.requests = deque()
    app.state.lock = Lock()
    try:
        yield
    finally:
        if app.state.public_quota_credential is not None:
            app.state.public_quota_credential.close()


app = FastAPI(title="Medical AI - Skeletal Maturation Classification", lifespan=lifespan)


@app.get("/", response_class=HTMLResponse)
def index():
    html_path = os.path.join(os.path.dirname(__file__), "index.html")
    with open(html_path, "r", encoding="utf-8") as handle:
        return HTMLResponse(handle.read())


@app.get("/health")
def health():
    return {"status": "ok", "model_ready": hasattr(app.state, "model"), "demo": app.state.demo}


@app.get("/model-info")
def model_info():
    return {
        "model_name": app.state.model_name,
        "model_version": app.state.model_version,
        "task": "Spheno-occipital synchondrosis (SOS) skeletal maturation classification",
        "class_labels": app.state.labels,
        "input": {"width": 224, "height": 224, "channels": 3},
        "preprocessing": "RGB; resize to 224x224; convert to tensor [0,1]; no normalization",
        "demo": app.state.demo,
        "research_use_only": True,
    }


def authorize(x_api_key: str = Header(default="")):
    if app.state.interview_key and secrets.compare_digest(
        x_api_key, app.state.interview_key
    ):
        if app.state.interview_expiry and int(time.time()) >= app.state.interview_expiry:
            raise HTTPException(403, "Interview API key expired")
        enforce_prediction_rate_limit(minute_limited=False)
        key_hash = hashlib.sha256(x_api_key.encode()).hexdigest()
        day = datetime.now(timezone.utc).strftime("%Y-%m-%d")
        with app.state.interview_usage_lock:
            with sqlite3.connect(app.state.interview_usage_db) as db:
                row = db.execute(
                    "SELECT count FROM interview_usage WHERE key_hash=? AND day=?",
                    (key_hash, day),
                ).fetchone()
                count = row[0] if row else 0
                if count >= 20:
                    raise HTTPException(429, "Interview API key exhausted for today")
                db.execute(
                    "INSERT INTO interview_usage(key_hash, day, count) VALUES (?, ?, 1) "
                    "ON CONFLICT(key_hash, day) DO UPDATE SET count=count+1",
                    (key_hash, day),
                )
        return
    if not secrets.compare_digest(x_api_key, app.state.api_key):
        raise HTTPException(401, "Invalid API key")
    enforce_prediction_rate_limit()


def enforce_prediction_rate_limit(minute_limited: bool = True):
    if app.state.public_quota_blob is not None:
        with app.state.prediction_usage_lock:
            try:
                reserve_prediction_slot(
                    app.state.public_quota_blob,
                    minute_limited=minute_limited,
                )
            except AzureError as exc:
                raise HTTPException(
                    503, "Rate-limit storage is unavailable; prediction was not run"
                ) from exc
        return

    if not app.state.demo:
        raise HTTPException(
            503, "Rate-limit storage is unavailable; prediction was not run"
        )
    now = time.monotonic()
    with app.state.prediction_usage_lock:
        minute_requests = [timestamp for timestamp in app.state.requests if now - timestamp < 60]
        day_requests = [timestamp for timestamp in app.state.requests if now - timestamp < 86400]
        if minute_limited and len(minute_requests) >= PREDICTION_RATE_LIMIT_PER_MINUTE:
            raise HTTPException(429, "Minute request limit reached")
        if len(day_requests) >= PREDICTION_RATE_LIMIT_PER_DAY:
            raise HTTPException(429, "Daily request limit reached")
        app.state.requests = deque(day_requests)
        if minute_limited:
            app.state.requests.append(now)


@app.post("/predict", dependencies=[Depends(authorize)])
def predict(file: UploadFile = File(...)):
    if file.content_type not in {"image/png", "image/jpeg", "image/jpg"}:
        raise HTTPException(415, "Only PNG, JPG, and JPEG images are supported")
    raw = file.file.read(MAX_IMAGE_BYTES + 1)
    if len(raw) > MAX_IMAGE_BYTES:
        raise HTTPException(413, "Image exceeds 5 MiB")
    try:
        with Image.open(io.BytesIO(raw)) as image:
            image.verify()
        with Image.open(io.BytesIO(raw)) as image:
            if image.width * image.height > MAX_IMAGE_PIXELS:
                raise HTTPException(413, "Image dimensions too large")
            image = image.convert("RGB").resize((224, 224), Image.Resampling.BILINEAR)
            tensor = TF.to_tensor(image).unsqueeze(0)
    except (UnidentifiedImageError, OSError, Image.DecompressionBombError):
        raise HTTPException(400, "Invalid image")
    return run_inference(tensor)


@app.post("/predict/synthetic")
def predict_synthetic():
    enforce_prediction_rate_limit()
    image = Image.fromarray(
        np.zeros((224, 224, 3), dtype=np.uint8),
        mode="RGB",
    )
    for y in range(224):
        shade = int(55 + (200 * y / 223))
        for x in range(224):
            distance = ((x - 112) ** 2 + (y - 112) ** 2) ** 0.5
            image.putpixel((x, y), (shade, shade, max(0, min(255, shade - int(distance)))))
    tensor = TF.to_tensor(image).unsqueeze(0)
    return run_inference(tensor)


def run_inference(tensor):
    started = time.perf_counter()
    with torch.inference_mode():
        logits = app.state.model(tensor)
        if not isinstance(logits, torch.Tensor):
            raise HTTPException(500, "Model did not return a tensor")
        if logits.ndim != 2 or tuple(logits.shape) != (1, len(app.state.labels)):
            raise HTTPException(500, "Model output shape does not match class labels")
        probabilities = torch.softmax(logits, dim=1)[0].detach().cpu()
    elapsed_ms = (time.perf_counter() - started) * 1000
    if not torch.isfinite(probabilities).all():
        raise HTTPException(500, "Model returned non-finite probabilities")
    probabilities = probabilities.tolist()
    if abs(sum(probabilities) - 1.0) > 1e-4:
        raise HTTPException(500, "Model probabilities do not sum to one")
    index = max(range(len(probabilities)), key=probabilities.__getitem__)
    return {
        "predicted_class": app.state.labels[index],
        "confidence": float(probabilities[index]),
        "probabilities": {label: float(probability) for label, probability in zip(app.state.labels, probabilities)},
        "inference_time_ms": float(elapsed_ms),
        "model_name": app.state.model_name,
        "model_version": app.state.model_version,
        "demo": app.state.demo,
    }
