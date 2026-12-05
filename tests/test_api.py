from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
import os
import sqlite3
import time
from datetime import datetime, timezone
from threading import Lock
from types import SimpleNamespace
from unittest.mock import patch
import time

import pytest
import torch
import torch.nn as nn
from azure.core import MatchConditions
from azure.core.exceptions import (
    AzureError,
    ResourceExistsError,
    ResourceModifiedError,
    ResourceNotFoundError,
)
from fastapi import HTTPException
from fastapi.testclient import TestClient
from PIL import Image

from app.main import DemoModel, app, load_trained_model_from_blob, reserve_prediction_slot

os.environ["API_KEY"] = "test-only-key-not-for-production-123456"
os.environ["MODEL_MODE"] = "demo"
os.environ.pop("MODEL_PATH", None)
os.environ.pop("MODEL_BLOB_URL", None)
os.environ.pop("MODEL_BLOB_SHA256", None)


def image_bytes(color="white"):
    buffer = io.BytesIO()
    Image.new("RGB", (32, 32), color).save(buffer, format="PNG")
    return buffer.getvalue()


headers = {"X-API-Key": os.environ["API_KEY"]}


class FakeBlobBackend:
    def __init__(self):
        self.payload = None
        self.etag = 0
        self.lock = Lock()


class FakeBlobClient:
    def __init__(self, backend):
        self.backend = backend

    def get_blob_properties(self):
        with self.backend.lock:
            if self.backend.payload is None:
                raise ResourceNotFoundError(message="missing blob")
            return SimpleNamespace(etag=f'"{self.backend.etag}"')

    def download_blob(self, etag, match_condition):
        with self.backend.lock:
            if self.backend.payload is None:
                raise ResourceNotFoundError(message="missing blob")
            if match_condition == MatchConditions.IfNotModified and etag != f'"{self.backend.etag}"':
                raise ResourceModifiedError(message="stale etag")
            payload = self.backend.payload
        return SimpleNamespace(readall=lambda: payload)

    def upload_blob(self, data, overwrite, etag=None, match_condition=None):
        with self.backend.lock:
            if match_condition == MatchConditions.IfMissing:
                if self.backend.payload is not None:
                    raise ResourceExistsError(message="blob already exists")
            elif match_condition == MatchConditions.IfNotModified:
                if self.backend.payload is None or etag != f'"{self.backend.etag}"':
                    raise ResourceModifiedError(message="stale etag")
            elif self.backend.payload is not None and not overwrite:
                raise ResourceExistsError(message="blob already exists")
            self.backend.payload = data.encode() if isinstance(data, str) else data
            self.backend.etag += 1


class UnavailableBlobClient:
    def get_blob_properties(self):
        raise AzureError("storage unavailable")


class DummyCredential:
    def close(self):
        pass


def test_health_and_root():
    with TestClient(app) as client:
        assert client.get("/health").json()["demo"] is True
        assert client.get("/").status_code == 200
        assert "SOS Research" in client.get("/").text


def test_research_ui_removes_internal_fold_label_and_documents_limitations():
    with TestClient(app) as client:
        html = client.get("/").text
        assert "fold_1" not in html
        assert "SOS research model" in html
        assert "Research use only" in html
        assert "not calibrated clinical confidence" in html
        assert "unsupported or unrelated" in html.lower()
        assert "CVPR 2025 Workshop" in html
        assert "10.1111/ocr.70018" in html
        assert "10.23919/eusipco63237.2025.11226660" in html


def test_model_info():
    with TestClient(app) as client:
        result = client.get("/model-info").json()
        assert result["class_labels"] == ["1", "2", "3", "4", "5"]
        assert result["input"] == {"width": 224, "height": 224, "channels": 3}


@pytest.mark.parametrize("client_id", [None, "01234567-89ab-cdef-0123-456789abcdef"])
def test_blob_model_loader_uses_managed_identity_and_checks_digest(client_id, monkeypatch):
    if client_id is None:
        monkeypatch.delenv("AZURE_CLIENT_ID", raising=False)
    else:
        monkeypatch.setenv("AZURE_CLIENT_ID", client_id)
    url = "https://example.blob.core.windows.net/models/model.pt"
    module = nn.Sequential(nn.AdaptiveAvgPool2d((1, 1)), nn.Flatten(), nn.Linear(3, 5)).eval()
    scripted = torch.jit.trace(module, torch.zeros(1, 3, 224, 224))
    buffer = io.BytesIO()
    torch.jit.save(scripted, buffer)
    payload = buffer.getvalue()

    class Downloader:
        def readinto(self, destination):
            return destination.write(payload)

    class Client:
        def download_blob(self):
            return Downloader()

    with patch("app.main.ManagedIdentityCredential") as credential_factory:
        with patch("app.main.BlobClient.from_blob_url", return_value=Client()) as blob_factory:
            model = load_trained_model_from_blob(
                url, ["1", "2", "3", "4", "5"], hashlib.sha256(payload).hexdigest()
            )

    credential_factory.assert_called_once_with(client_id=client_id)
    credential_factory.return_value.close.assert_called_once_with()
    blob_factory.assert_called_once_with(url, credential=credential_factory.return_value)
    assert model.training is False
    assert model(torch.zeros(1, 3, 224, 224)).shape == (1, 5)


def test_blob_model_loader_rejects_digest_mismatch():
    class Downloader:
        def readinto(self, destination):
            return destination.write(b"synthetic model bytes")

    class Client:
        def download_blob(self):
            return Downloader()

    with patch("app.main.ManagedIdentityCredential"):
        with patch("app.main.BlobClient.from_blob_url", return_value=Client()):
            with pytest.raises(RuntimeError, match="SHA-256 verification"):
                load_trained_model_from_blob(
                    "https://example.blob.core.windows.net/models/model.pt",
                    ["1", "2", "3", "4", "5"],
                    "0" * 64,
                )


def test_blob_model_loader_rejects_sas_urls():
    with pytest.raises(RuntimeError, match="without SAS credentials"):
        load_trained_model_from_blob(
            "https://example.blob.core.windows.net/models/model.pt?sv=synthetic",
            ["1", "2", "3", "4", "5"],
            "0" * 64,
        )


def test_trained_blob_startup_sets_demo_false(monkeypatch):
    monkeypatch.setenv("API_KEY", "test-only-key-not-for-production-123456")
    monkeypatch.setenv("MODEL_MODE", "trained")
    monkeypatch.setenv("MODEL_BLOB_URL", "https://example.blob.core.windows.net/models/model.pt")
    monkeypatch.setenv("MODEL_BLOB_SHA256", "0" * 64)
    monkeypatch.setenv(
        "PUBLIC_RATE_LIMIT_BLOB_URL",
        "https://example.blob.core.windows.net/prediction-quota/synthetic-daily.json",
    )
    monkeypatch.delenv("MODEL_PATH", raising=False)
    monkeypatch.setattr("app.main.load_trained_model_from_blob", lambda *_: DemoModel().eval())
    backend = FakeBlobBackend()
    monkeypatch.setattr(
        "app.main.build_rate_limit_blob_client",
        lambda *_: (FakeBlobClient(backend), DummyCredential()),
    )
    with TestClient(app) as client:
        assert client.get("/health").json()["demo"] is False
        response = client.post("/predict/synthetic")
        assert response.status_code == 200
        assert response.json()["demo"] is False
        assert response.json()["model_version"] == "fold_1"


def test_demo_prediction_and_probabilities():
    with TestClient(app) as client:
        result = client.post("/predict", headers=headers, files={"file": ("test.png", image_bytes(), "image/png")})
        assert result.status_code == 200
        body = result.json()
        assert body["demo"] is True
        assert set(body["probabilities"]) == {"1", "2", "3", "4", "5"}
        assert abs(sum(body["probabilities"].values()) - 1.0) < 1e-6
        assert body["confidence"] == body["probabilities"][body["predicted_class"]]
        assert body["inference_time_ms"] >= 0


def test_invalid_and_unauthorized():
    with TestClient(app) as client:
        assert client.post("/predict", headers=headers, files={"file": ("bad.png", b"bad", "image/png")}).status_code == 400
        assert client.post("/predict", files={"file": ("test.png", image_bytes(), "image/png")}).status_code == 401
        assert client.post("/predict", headers=headers, files={"file": ("test.txt", b"hello", "text/plain")}).status_code == 415


def test_synthetic_public_demo_needs_no_api_key():
    with TestClient(app) as client:
        result = client.post("/predict/synthetic")
        assert result.status_code == 200
        body = result.json()
        assert set(body["probabilities"]) == {"1", "2", "3", "4", "5"}
        assert body["predicted_class"] in body["probabilities"]
        assert body["inference_time_ms"] >= 0


def test_blob_daily_quota_persists_across_client_instances():
    backend = FakeBlobBackend()
    now = datetime.now(timezone.utc).timestamp()
    for _ in range(50):
        reserve_prediction_slot(FakeBlobClient(backend), minute_limited=False, now=now)

    with pytest.raises(HTTPException) as error:
        reserve_prediction_slot(FakeBlobClient(backend), minute_limited=False, now=now)
    assert error.value.status_code == 429


def test_blob_daily_quota_is_atomic_under_concurrency():
    backend = FakeBlobBackend()
    now = datetime.now(timezone.utc).timestamp()

    def reserve():
        return reserve_prediction_slot(
            FakeBlobClient(backend),
            minute_limited=False,
            now=now,
        )

    successes = 0
    throttled = 0
    with ThreadPoolExecutor(max_workers=32) as executor:
        for future in [executor.submit(reserve) for _ in range(100)]:
            try:
                future.result()
                successes += 1
            except HTTPException as error:
                assert error.status_code == 429
                throttled += 1
    assert successes == 50
    assert throttled == 50


def test_blob_quota_enforces_minute_limit():
    backend = FakeBlobBackend()
    now = datetime.now(timezone.utc).timestamp()
    for _ in range(5):
        reserve_prediction_slot(FakeBlobClient(backend), now=now)

    with pytest.raises(HTTPException) as error:
        reserve_prediction_slot(FakeBlobClient(backend), now=now)
    assert error.value.status_code == 429


def test_trained_mode_requires_blob_quota_configuration(monkeypatch):
    monkeypatch.setenv("MODEL_MODE", "trained")
    monkeypatch.delenv("PUBLIC_RATE_LIMIT_BLOB_URL", raising=False)
    with pytest.raises(RuntimeError, match="PUBLIC_RATE_LIMIT_BLOB_URL"):
        with TestClient(app):
            pass


def test_blob_storage_failure_fails_closed(monkeypatch):
    monkeypatch.setenv("MODEL_MODE", "trained")
    monkeypatch.setenv("MODEL_BLOB_URL", "https://example.blob.core.windows.net/models/model.pt")
    monkeypatch.setenv("MODEL_BLOB_SHA256", "0" * 64)
    monkeypatch.setenv(
        "PUBLIC_RATE_LIMIT_BLOB_URL",
        "https://example.blob.core.windows.net/prediction-quota/synthetic-daily.json",
    )
    monkeypatch.delenv("MODEL_PATH", raising=False)
    monkeypatch.setattr("app.main.load_trained_model_from_blob", lambda *_: DemoModel().eval())
    monkeypatch.setattr(
        "app.main.build_rate_limit_blob_client",
        lambda *_: (UnavailableBlobClient(), DummyCredential()),
    )
    with TestClient(app) as client:
        response = client.post("/predict/synthetic")
        assert response.status_code == 503
        assert "storage is unavailable" in response.json()["detail"]


def test_upload_too_large():
    with TestClient(app) as client:
        oversized = b"x" * (5 * 1024 * 1024 + 1)
        response = client.post("/predict", headers=headers, files={"file": ("large.png", oversized, "image/png")})
        assert response.status_code == 413


def test_interview_key_has_twenty_predictions_per_day(monkeypatch, tmp_path):
    monkeypatch.setenv("INTERVIEW_API_KEY", "interview-test-key-not-for-production-123456")
    monkeypatch.setenv("INTERVIEW_KEY_EXPIRY", str(int(time.time()) + 86400))
    monkeypatch.setenv("INTERVIEW_USAGE_DB", str(tmp_path / "interview.sqlite3"))
    interview_headers = {"X-API-Key": "interview-test-key-not-for-production-123456"}
    with TestClient(app) as client:
        for _ in range(20):
            result = client.post(
                "/predict",
                headers=interview_headers,
                files={"file": ("test.png", image_bytes(), "image/png")},
            )
            assert result.status_code == 200
        exhausted = client.post(
            "/predict",
            headers=interview_headers,
            files={"file": ("test.png", image_bytes(), "image/png")},
        )
        assert exhausted.status_code == 429
        assert "exhausted" in exhausted.json()["detail"].lower()


def test_interview_key_expired(monkeypatch, tmp_path):
    monkeypatch.setenv("INTERVIEW_API_KEY", "interview-test-key-not-for-production-123456")
    monkeypatch.setenv("INTERVIEW_KEY_EXPIRY", str(int(time.time()) - 1))
    monkeypatch.setenv("INTERVIEW_USAGE_DB", str(tmp_path / "interview-expired.sqlite3"))
    interview_headers = {"X-API-Key": "interview-test-key-not-for-production-123456"}
    with TestClient(app) as client:
        result = client.post(
            "/predict",
            headers=interview_headers,
            files={"file": ("test.png", image_bytes(), "image/png")},
        )
        assert result.status_code == 403
        assert "expired" in result.json()["detail"].lower()


def test_interview_key_has_twenty_day_limit(monkeypatch, tmp_path):
    monkeypatch.setenv("INTERVIEW_API_KEY", "interview-test-key-not-for-production-123456")
    monkeypatch.setenv("INTERVIEW_KEY_EXPIRY", str(int(time.time()) + 86400))
    monkeypatch.setenv("INTERVIEW_USAGE_DB", str(tmp_path / "interview.sqlite3"))
    interview_headers = {"X-API-Key": "interview-test-key-not-for-production-123456"}
    with TestClient(app) as client:
        for _ in range(20):
            result = client.post(
                "/predict",
                headers=interview_headers,
                files={"file": ("test.png", image_bytes(), "image/png")},
            )
            assert result.status_code == 200
        exhausted = client.post(
            "/predict",
            headers=interview_headers,
            files={"file": ("test.png", image_bytes(), "image/png")},
        )
        assert exhausted.status_code == 429
        assert "exhausted" in exhausted.json()["detail"].lower()


def test_interview_key_expired(monkeypatch, tmp_path):
    monkeypatch.setenv("INTERVIEW_API_KEY", "interview-test-key-not-for-production-123456")
    monkeypatch.setenv("INTERVIEW_KEY_EXPIRY", str(int(time.time()) - 1))
    monkeypatch.setenv("INTERVIEW_USAGE_DB", str(tmp_path / "interview-expired.sqlite3"))
    interview_headers = {"X-API-Key": "interview-test-key-not-for-production-123456"}
    with TestClient(app) as client:
        result = client.post(
            "/predict",
            headers=interview_headers,
            files={"file": ("test.png", image_bytes(), "image/png")},
        )
        assert result.status_code == 403
        assert "expired" in result.json()["detail"].lower()
