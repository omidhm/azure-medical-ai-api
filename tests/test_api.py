import io
from PIL import Image
from fastapi.testclient import TestClient
from app.main import app

def image_bytes(color):
    b = io.BytesIO()
    Image.new("RGB", (32,32), color).save(b, format="PNG")
    return b.getvalue()

def test_health():
    with TestClient(app) as client:
        assert client.get("/health").json() == {"status":"ok","demo":True}

def test_predictions():
    with TestClient(app) as client:
        for color, label in [("white","bright"),("black","dark")]:
            r = client.post("/predict", files={"file":("test.png",image_bytes(color),"image/png")})
            assert r.status_code == 200
            assert r.json()["class"] == label

def test_invalid():
    with TestClient(app) as client:
        assert client.post("/predict",files={"file":("bad.png",b"bad","image/png")}).status_code == 400
