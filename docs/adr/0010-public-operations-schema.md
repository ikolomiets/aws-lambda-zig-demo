---
status: accepted
---

# Publish a self-contained Operations API schema

The Seat Reservation schema describes the public Operation Body and Result
shapes. The OpenAPI source references those definitions, and publication embeds
them so a client can validate or generate code from a single download. The Zig
codec and processors define and validate the internal Processor Message contract.

The Operations HTTP API proxies schema reads to a CloudFront distribution
that signs requests to a private S3 bucket. This preserves the Operations
origin used by clients and gives schema releases a lifecycle independent of
Lambda deployments. A same-account, same-Region stack export binds the API
routes to their schema host. The API also proxies the discovery catalog to
that distribution. Root-relative catalog links let one static document direct
clients to the current schema on whichever Operations API hostname they used.

Publishing creates a versioned snapshot conditionally and accepts
byte-identical retries. An explicit version override can replace a snapshot
with an ETag-guarded write and refresh its CloudFront path. Each publication
refreshes the current schema and catalog together. The current URL is a
separately cached copy that can be restored from any prior snapshot. The
[deployment guide](../DEPLOY_AWS_LAMBDA_WITH_SAM.md#publish-the-operations-api-schema)
owns publication and restoration.
