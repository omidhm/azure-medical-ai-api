import io
import os

os.environ["API_KEY"] = "test-only-key-not-for-production-123456"
os.environ["MODEL_MODE"] = "demo"
os.environ.pop("MODEL_PATH", None)

from PIL import Image
from fastapi.testclient import TestClient

from app.main import app


def image_bytes(color="white"):
    buffer = io.BytesIO()
    Image.new("RGB", (32, 32), color).save(buffer, format="PNG")
    return buffer.getvalue()


headers = {"X-API-Key": os.environ["API_KEY"]}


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


def test_upload_too_large():
    with TestClient(app) as client:
        oversized = b"x" * (5 * 1024 * 1024 + 1)
        response = client.post("/predict", headers=headers, files={"file": ("large.png", oversized, "image/png")})
        assert response.status_code == 413
