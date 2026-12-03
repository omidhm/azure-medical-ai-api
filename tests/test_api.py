import io
import os
import time
os.environ['API_KEY'] = 'test-only-key-not-for-production-123456'
from PIL import Image
import pytest
from fastapi.testclient import TestClient
from fastapi import HTTPException
from app.main import app, authorize

def image_bytes(color):
    b = io.BytesIO()
    Image.new("RGB", (32,32), color).save(b, format="PNG")
    return b.getvalue()

def test_health():
    with TestClient(app, headers={'X-API-Key': os.environ['API_KEY']}) as client:
        assert client.get("/health").json() == {"status":"ok","demo":True}

def test_predictions():
    with TestClient(app, headers={'X-API-Key': os.environ['API_KEY']}) as client:
        for color, label in [("white","bright"),("black","dark")]:
            r = client.post("/predict", files={"file":("test.png",image_bytes(color),"image/png")})
            assert r.status_code == 200
            assert r.json()["class"] == label

def test_invalid():
    with TestClient(app, headers={'X-API-Key': os.environ['API_KEY']}) as client:
        assert client.post("/predict",files={"file":("bad.png",b"bad","image/png")}).status_code == 400

def test_unauthorized():
    with TestClient(app) as client:
        assert client.post("/predict", files={"file":("test.png",image_bytes("white"),"image/png")}).status_code == 401


def test_rate_limit():
    with TestClient(app, headers={'X-API-Key': os.environ['API_KEY']}) as client:
        for _ in range(5):
            assert client.post("/predict", files={"file":("test.png",image_bytes("white"),"image/png")}).status_code == 200
        assert client.post("/predict", files={"file":("test.png",image_bytes("white"),"image/png")}).status_code == 429

def test_daily_rate_limit(monkeypatch):
    clock = 0

    def advance_clock():
        nonlocal clock
        current = clock
        clock += 61
        return current

    with TestClient(app):
        monkeypatch.setattr(time, "monotonic", advance_clock)
        for _ in range(50):
            authorize(os.environ['API_KEY'])
        with pytest.raises(HTTPException) as error:
            authorize(os.environ['API_KEY'])
        assert error.value.status_code == 429

def test_upload_too_large():
    with TestClient(app, headers={'X-API-Key': os.environ['API_KEY']}) as client:
        oversized = b"x" * (5 * 1024 * 1024 + 1)
        response = client.post(
            "/predict",
            files={"file": ("large.png", oversized, "image/png")},
        )
        assert response.status_code == 413
