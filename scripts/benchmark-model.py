#!/usr/bin/env python3
import argparse
import json
import resource
import time

import numpy as np
import torch
import torch.nn as nn
from torchvision import models


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("model_path")
    parser.add_argument("--checkpoint", action="store_true")
    parser.add_argument("--iterations", type=int, default=100)
    args = parser.parse_args()
    labels = ["1", "2", "3", "4", "5"]
    started = time.perf_counter()
    if args.checkpoint:
        model = models.resnet18(weights=None)
        model.fc = nn.Linear(model.fc.in_features, len(labels))
        state = torch.load(args.model_path, map_location="cpu", weights_only=True)
        model.load_state_dict(state, strict=True)
    else:
        model = torch.jit.load(args.model_path, map_location="cpu")
    model.eval()
    startup_ms = (time.perf_counter() - started) * 1000
    times = []
    synthetic = torch.rand(1, 3, 224, 224)
    with torch.inference_mode():
        for _ in range(10):
            model(synthetic)
        for _ in range(args.iterations):
            tick = time.perf_counter()
            model(synthetic)
            times.append((time.perf_counter() - tick) * 1000)
    print(json.dumps({
        "startup_ms": startup_ms,
        "average_latency_ms": float(np.mean(times)),
        "median_latency_ms": float(np.median(times)),
        "p95_latency_ms": float(np.percentile(times, 95)),
        "cpu_memory_kb": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
    }, indent=2))


if __name__ == "__main__":
    main()
