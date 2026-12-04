import hashlib
import io
import os
import sqlite3
import time
from unittest.mock import patch
import time

import pytest
import torch
import torch.nn as nn
from fastapi.testclient import TestClient
from PIL import Image

from app.main import DemoModel, app, load_trained_model_from_blob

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


@pytest.fixture(autouse=True)
def public_usage_db(monkeypatch, tmp_path):
    monkeypatch.setenv("PUBLIC_USAGE_DB", str(tmp_path / "prediction_usage.sqlite3"))


def test_health_and_root():
    with TestClient(app) as client:
        assert client.get("/health").json()["demo"] is True
        assert client.get("/").status_code == 200
        assert "Medical AI" in client.get("/").text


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
    monkeypatch.delenv("MODEL_PATH", raising=False)
    monkeypatch.setattr("app.main.load_trained_model_from_blob", lambda *_: DemoModel().eval())
    with TestClient(app) as client:
        assert client.get("/health").json()["demo"] is False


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


def test_synthetic_rate_limit_persists_across_app_restarts(monkeypatch, tmp_path):
    usage_db = tmp_path / "persistent-usage.sqlite3"
    monkeypatch.setenv("PUBLIC_USAGE_DB", str(usage_db))
    with TestClient(app) as client:
        for _ in range(5):
            assert client.post("/predict/synthetic").status_code == 200

    with TestClient(app) as client:
        response = client.post("/predict/synthetic")
        assert response.status_code == 429
        assert "limit" in response.json()["detail"].lower()


def test_synthetic_rate_limit_enforces_persistent_daily_cap(monkeypatch, tmp_path):
    usage_db = tmp_path / "daily-usage.sqlite3"
    monkeypatch.setenv("PUBLIC_USAGE_DB", str(usage_db))
    with TestClient(app) as client:
        now = time.time()
        with sqlite3.connect(usage_db) as db:
            db.executemany(
                "INSERT INTO prediction_usage(requested_at, scope) VALUES (?, ?)",
                [(now - index * 61, "standard") for index in range(50)],
            )
        response = client.post("/predict/synthetic")
        assert response.status_code == 429
        assert "daily" in response.json()["detail"].lower()


def test_trained_mode_requires_persistent_usage_database(monkeypatch):
    monkeypatch.setenv("MODEL_MODE", "trained")
    monkeypatch.delenv("PUBLIC_USAGE_DB", raising=False)
    with pytest.raises(RuntimeError, match="PUBLIC_USAGE_DB"):
        with TestClient(app):
            pass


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
