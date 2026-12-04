# Security and Research Privacy

## Data boundaries

Do not commit or publish patient images, datasets, original checkpoints, exported private weights, confidential results, API keys, Azure credentials, or personal research paths.

The public repository and container image are reusable infrastructure only. Private model artifacts belong outside the repository and must not be copied into the Docker build context.

## Authentication

The API requires an API key of at least 32 characters. Azure ingress should additionally use an approved IP allowlist and external HTTPS. The UI prompts for the key at use time and does not embed or persist it.

## Upload controls

Only PNG, JPG, and JPEG are accepted. Each upload is limited to 5 MiB and 16 megapixels. Images are decoded in memory and are not written to disk or logged.

## Cloud authorization

Before transferring a trained model to Azure, confirm institutional authorization and applicable research/data policies. Use private Azure storage and managed identity or another approved private mechanism. Do not deploy real patient data until the cloud environment has separately approved that transfer and use.
