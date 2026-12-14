# Agent discovery for the Electrit Seat Reservation API

Research date 2026-12-08. This note records the evidence for publishing a short
index and a workflow guide alongside the OpenAPI schema.
[Operations API contract](../API_GATEWAY.md#public-http-contract) ·
[Deployment guide](../DEPLOY_AWS_LAMBDA_WITH_SAM.md#publish-the-operations-api-schema)

## Discovery and contracts

- The `llms.txt` v2.1 proposal defines a Markdown index with an H1, a short
  summary, and groups of descriptive links. It also proposes standard Web links
  to improve discovery. A conventional URL alone cannot guarantee discovery by
  a particular agent, so the developer docs link to the URL.
  [llms.txt proposal](https://llmstxt.org/#format) ·
  [Vercel Academy](https://vercel.com/academy/agent-friendly-apis/add-llms-txt)
- Resend’s public index gives clients concise guidance and links to its agent
  setup guide and OpenAPI formats. Electrit follows the pattern with one guide
  for the Seat Reservation workflow and one OpenAPI document that defines HTTP
  operations, credentials, requests, and responses.
  [Resend index](https://resend.com/llms.txt) ·
  [OpenAPI 3.1.1](https://spec.openapis.org/oas/v3.1.1.html)
- The IETF API catalog standard provides a well-known URI for discovery by
  software. Electrit’s public catalog returned HTTP `200` on `GET` and `HEAD`,
  with `application/linkset+json` and the RFC 9727 profile. Its `service-desc`
  link for `/operations` resolved to `/openapi.yaml`. OpenAPI `1.0.0` matched
  the repository render after JSON normalization. The public `/llms.txt`
  returned `404` at the last pre-implementation check.
  [RFC 9727](https://www.rfc-editor.org/rfc/rfc9727.html) ·
  [Live catalog](https://api.electrit.com/.well-known/api-catalog) ·
  [Live OpenAPI](https://api.electrit.com/openapi.yaml)

## Workflow guidance

- An asynchronous API benefits from a clear polling route, terminal state, and
  explicit success criteria. Electrit returns HTTP `200` with the current
  Operation view and reports business outcomes in the Result on `COMPLETED`.
  The guide explains bounded polling and carries `reservation_id` into the
  confirmation request.
  [Azure asynchronous request-reply pattern](https://learn.microsoft.com/en-us/azure/architecture/patterns/asynchronous-request-reply) ·
  [Electrit public HTTP contract](../API_GATEWAY.md#public-http-contract)
- HTTP semantics discourage automatic retry of non-idempotent requests without
  an application-specific way to recover. For Electrit, query the original UUID
  after uncertainty and preserve the original request if a retry is needed. A
  matching retry can republish a pending Operation. While that Operation is
  retained, Reserve reuses its pending transfer ID and preserves the hold's
  quantity and expiry. Stop automatic retries at the
  [24-hour retention limit](../SEAT_RESERVATION.md#guarantees-and-limits).
  After deletion, the same UUID can lead to another hold.
  Availability is an observation, and the hold can expire before the
  client observes a successful Result.
  [HTTP Semantics](https://www.rfc-editor.org/rfc/rfc9110.html#section-9.2.2) ·
  [Electrit retry behavior](../API_GATEWAY.md#error-responses-and-retry-behavior) ·
  [Reservation contract](../SEAT_RESERVATION.md#reservation-workflow)
- GitHub’s device flow lets a person authorize in a browser while a client
  polls for the outcome. The guide specifies the service’s polling interval,
  private code handling, and Bearer credential. Event-scoped Processor Grants
  support lookup of a known Event, availability, and placing a hold. Event
  listing, creation, and confirmation require a token without Processor Grants.
  [GitHub device flow](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/authorizing-oauth-apps#device-flow) ·
  [Electrit headless sign-in](../API_GATEWAY.md#headless-github-sign-in) ·
  [Seat Reservation grant contract](../SEAT_RESERVATION.md#rejection-workflow)
