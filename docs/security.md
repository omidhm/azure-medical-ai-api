# Security and Research Privacy

## Data boundaries

Do not commit or publish patient images, datasets, original checkpoints, exported private weights, confidential results, API keys, Azure credentials, or personal research paths.

The public repository and container image are reusable infrastructure only. Private model artifacts belong outside the repository and must not be copied into the Docker build context.

## Authentication

Uploaded-image inference at `POST /predict` requires an API key of at least 32 characters. The public website and `POST /predict/synthetic` do not require a key; the synthetic endpoint sends a generated image through the configured inference model. The UI prompts for the key only for uploaded-image inference and does not embed or persist it.

## Rate limits and public access

Synthetic and authenticated inference share a global quota of five requests per minute and at most 50 inference requests per UTC day. In trained Azure mode, `PUBLIC_RATE_LIMIT_BLOB_URL` must identify a counter Blob in a private container separate from the model weights. Updates use ETag conditional writes so concurrent requests cannot exceed the quota. The app returns HTTP 503 without running inference if Blob Storage is unavailable or the counter state is invalid.

Use the existing user-assigned managed identity with `Storage Blob Data Reader` scoped to the model container and `Storage Blob Data Contributor` scoped only to the quota container. Do not grant write access to the model container or make either container public.

The verified deployment exposes the website and synthetic prediction endpoint publicly over HTTPS. This is safe only for the documented synthetic route: uploaded-image inference remains API-key protected and the app has no other sensitive application routes. The ETag-backed Blob quota persists across restarts and scale-to-zero, but a public caller can still exhaust the request quota. The request quota limits inference calls; it does not cap all Azure charges. Blob transactions use the existing storage account and may incur small transaction charges. Azure budget alerts are notifications, not hard spending limits.

## Upload controls

Only PNG, JPG, and JPEG are accepted. Each upload is limited to 5 MiB and 16 megapixels. Images are decoded in memory and are not written to disk or logged.

## Cloud authorization

Before transferring a trained model to Azure, confirm institutional authorization and applicable research/data policies. Use private Azure storage and managed identity or another approved private mechanism. Do not deploy real patient data until the cloud environment has separately approved that transfer and use.

For Blob-backed models, disable anonymous access and SAS URLs, require HTTPS/TLS, and grant a dedicated Container App user-assigned identity only `Storage Blob Data Reader` on the model container. Configure its client ID through `AZURE_CLIENT_ID`; this identifier is not a credential. The configured Blob URL is not a credential and is not reported by `/model-info`; the application verifies a configured SHA-256 digest before loading. A public network endpoint is still reachable over the internet, so use a VNet/private endpoint if policy requires network-level isolation.
