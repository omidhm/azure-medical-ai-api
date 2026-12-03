import os
import secrets
import time
from collections import deque
from threading import Lock
import io
import json
from pathlib import Path
from contextlib import asynccontextmanager
import numpy as np
import torch
from PIL import Image, UnidentifiedImageError
from fastapi import FastAPI, UploadFile, File, HTTPException, Header, Depends

class DemoModel(torch.nn.Module):
    def forward(self, x):
        score = x.mean(dim=(1, 2, 3))
        return torch.stack((1-score, score), dim=1) * 5

@asynccontextmanager
async def lifespan(app):
    app.state.api_key = os.environ.get('API_KEY', '')
    if len(app.state.api_key) < 32:
        raise RuntimeError('API_KEY must contain at least 32 characters')
    app.state.requests = deque()
    app.state.lock = Lock()
    path = os.getenv("MODEL_PATH")
    app.state.model = torch.jit.load(path, map_location="cpu").eval() if path else DemoModel().eval()
    app.state.labels = json.loads(os.environ["MODEL_LABELS"]) if path else ["dark", "bright"]
    app.state.demo = not bool(path)
    yield

app = FastAPI(title="Image inference API", lifespan=lifespan)

@app.get("/health")
def health():
    return {"status": "ok", "demo": app.state.demo}

def authorize(x_api_key: str = Header(default="")):
    if not secrets.compare_digest(x_api_key.encode(), app.state.api_key.encode()):
        raise HTTPException(401, "Unauthorized")
    now = time.monotonic()
    with app.state.lock:
        q = app.state.requests
        while q and now - q[0] >= 86400:
            q.popleft()
        if len(q) >= 50 or sum(now - t < 60 for t in q) >= 5:
            raise HTTPException(429, "Request limit reached")
        q.append(now)

@app.post("/predict", dependencies=[Depends(authorize)])
def predict(file: UploadFile = File(...)):
    raw = file.file.read(5 * 1024 * 1024 + 1)
    if len(raw) > 5 * 1024 * 1024:
        raise HTTPException(413, "Image exceeds 5 MiB")
    try:
        with Image.open(io.BytesIO(raw)) as image:
            if image.width * image.height > 16000000:
                raise HTTPException(413, "Image dimensions too large")
            image = image.convert("RGB").resize((224, 224))
            x = torch.from_numpy(np.array(image, dtype=np.float32)/255).permute(2,0,1).unsqueeze(0)
    except (UnidentifiedImageError, OSError, Image.DecompressionBombError):
        raise HTTPException(400, "Invalid image")
    with torch.inference_mode():
        logits = app.state.model(x)
        if logits.shape != (1, len(app.state.labels)):
            raise HTTPException(500, "Model output does not match labels")
        p = logits.softmax(dim=1)[0]
        index = int(p.argmax())
    return {"class": app.state.labels[index], "confidence": float(p[index]), "demo": app.state.demo}
