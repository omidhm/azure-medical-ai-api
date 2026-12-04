# Master Prompt for Medical AI Project

Read `AGENTS.md` if present, `README.md`, and the relevant documentation in this repository.

## Project context

- **Project:** Azure Medical AI API
- **Model:** Trained ResNet-18, Fold 1
- **Task:** Spheno-occipital synchondrosis (SOS) five-class skeletal maturation classification
- **Labels:** `1`, `2`, `3`, `4`, `5`
- **Preprocessing:** PIL RGB conversion, resize to `224x224`, convert to tensor `[0,1]`, no normalization
- **Research status:** Research use only; not clinically validated

## Operating requirements

- Preserve the existing Azure Medical AI project and Git history.
- Use the existing FastAPI, PyTorch, Docker, GitHub Actions, and Azure Container Apps implementation.
- Keep private model weights outside Git and Docker build contexts.
- Use the actual trained ResNet-18 model in trained mode and verify `demo=false`.
- Do not confuse demo inference with trained-model inference.
- Test with synthetic images or institution-approved samples only.
- Require and preserve API-key authentication.
- Preserve 5 MiB upload limits and network controls.
- Keep Azure replicas at minimum zero and maximum one.
- Reuse existing Azure resources wherever possible.
- Do not create paid resources or change external network access without explicit approval.
- Keep UIC Conditional Access and Azure authentication blockers clearly identified.

## Trained model inputs

**Private model location:**
[MODEL_PATH]

**Existing preprocessing and inference code:**
[CODE_PATH]

**Model artifact SHA-256:**
[MODEL_SHA256]

**Azure private Blob URL:**
[PRIVATE_BLOB_URL]

**Azure managed identity resource ID:**
[USER_ASSIGNED_IDENTITY_ID]

## Requested work

[DESCRIBE_APPLICATION_OR_CHANGE]

Perform preflight checks, use existing verified implementation paths, test locally with synthetic data, update documentation, and verify GitHub Actions.

Do not retrain the model, upload patient images or confidential datasets, expose API keys or private paths, or claim successful Azure inference without live verification.
