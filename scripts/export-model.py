#!/usr/bin/env python3
import argparse
import json
from pathlib import Path

import torch
import torch.nn as nn
from torchvision import models


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("checkpoint")
    parser.add_argument("output")
    parser.add_argument("--labels", default='["1","2","3","4","5"]')
    args = parser.parse_args()
    labels = json.loads(args.labels)
    checkpoint = Path(args.checkpoint)
    output = Path(args.output)
    if not checkpoint.is_file():
        raise SystemExit(f"Checkpoint not found: {checkpoint}")
    model = models.resnet18(weights=None)
    model.fc = nn.Linear(model.fc.in_features, len(labels))
    state = torch.load(str(checkpoint), map_location="cpu", weights_only=True)
    if isinstance(state, dict) and "state_dict" in state:
        state = state["state_dict"]
    model.load_state_dict(state, strict=True)
    model.eval()
    output.parent.mkdir(parents=True, exist_ok=True)
    scripted = torch.jit.script(model)
    torch.jit.save(scripted, str(output))

    original = model
    exported = torch.jit.load(str(output), map_location="cpu").eval()
    with torch.inference_mode():
        synthetic = torch.rand(8, 3, 224, 224)
        original_output = torch.softmax(original(synthetic), dim=1)
        exported_output = torch.softmax(exported(synthetic), dim=1)
    max_error = float((original_output - exported_output).abs().max())
    prediction_agreement = bool((original_output.argmax(1) == exported_output.argmax(1)).all())
    print(json.dumps({
        "checkpoint": str(checkpoint),
        "exported": str(output),
        "checkpoint_size_bytes": checkpoint.stat().st_size,
        "exported_size_bytes": output.stat().st_size,
        "max_probability_error": max_error,
        "prediction_agreement": prediction_agreement,
        "labels": labels,
    }, indent=2))


if __name__ == "__main__":
    main()
