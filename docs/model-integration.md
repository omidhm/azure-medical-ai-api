# Model Integration

This project supports public demo mode and private PyTorch/TorchScript trained mode.

## TorchScript

Export a CPU-compatible module with output shape `[1, number_of_classes]`:

```bash
python scripts/export-model.py /private/checkpoint.pth /private/model.pt \
  --labels '["class-a","class-b"]'
```

Run it privately:

```bash
export MODEL_MODE=trained
export MODEL_PATH=/private/model.pt
export MODEL_LABELS='["class-a","class-b"]'
export API_KEY="$(openssl rand -hex 32)"
uvicorn app.main:app --host 127.0.0.1 --port 8000
```

For a raw `.pth` state dictionary, the loader constructs torchvision ResNet-18 and replaces `fc` with the configured class count. Verify that the architecture, state-dict keys, class order, dimensions, channel count, resize/crop, and normalization exactly match the original experiment.

Do not place private weights in the public repository or public Docker image. Use private Azure storage/managed identity for authorized cloud deployment and validate numerical consistency with synthetic inputs before deployment.
