# Security and Research Privacy

## Data boundaries

Do not commit or publish patient images, datasets, original checkpoints, exported private weights, confidential results, API keys, Azure credentials, or personal research paths.

The public repository and container image are reusable infrastructure only. Private model artifacts belong outside the repository and must not be copied into the Docker build context.

## Authentication

Uploaded-image inference at `POST /predict` requires an API key of at least 32 characters. The public website and `POST /predict/synthetic` do not require a key; the synthetic endpoint sends a generated image through the configured inference model. The UI prompts for the key only for uploaded-image inference and does not embed or persist it.

## Rate limits and public access

Synthetic and authenticated inference share a persistent rolling quota of five requests per minute and 50 total inference requests per 24 hours. Counts are stored in SQLite at `PUBLIC_USAGE_DB`. In trained Azure mode this setting is required; point it to the existing persistent Azure Files mount, not the container's temporary filesystem. The Azure deployment helper refuses to update the app if that mount is missing and configures `/data/public_usage.sqlite3`.

The per-process in-memory limiter is not a spending control and resets during scale-to-zero. Do not remove the Azure IP restriction until the new image is running with the persistent database, the synthetic route reports the trained model, and unauthenticated uploaded-image requests return 401. The request quota limits inference calls, but it does not cap all Azure charges or prevent quota exhaustion by a public caller. Azure budget alerts are notifications, not hard spending limits.

## Upload controls

Only PNG, JPG, and JPEG are accepted. Each upload is limited to 5 MiB and 16 megapixels. Images are decoded in memory and are not written to disk or logged.

## Cloud authorization

Before transferring a trained model to Azure, confirm institutional authorization and applicable research/data policies. Use private Azure storage and managed identity or another approved private mechanism. Do not deploy real patient data until the cloud environment has separately approved that transfer and use.

For Blob-backed models, disable anonymous access and SAS URLs, require HTTPS/TLS, and grant a dedicated Container App user-assigned identity only `Storage Blob Data Reader` on the model container. Configure its client ID through `AZURE_CLIENT_ID`; this identifier is not a credential. The configured Blob URL is not a credential and is not reported by `/model-info`; the application verifies a configured SHA-256 digest before loading. A public network endpoint is still reachable over the internet, so use a VNet/private endpoint if policy requires network-level isolation.
