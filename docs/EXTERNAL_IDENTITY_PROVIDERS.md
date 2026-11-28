# External identity providers for the Operations API

An Operations API deployment can let callers obtain a tenant-bearing PASETO
by proving control of an account with a supported external identity provider.
Callers begin at the same HTTPS origin they use to submit and query Operations.

## Provider contract

Each provider has a source module that verifies the external identity and
resolves it to an Operation Tenant. The authentication Lambda uses a shared
issuer to sign a PASETO v4.public with the resolved tenant as its `sub` claim.
[Architecture decision](adr/0009-external-identity-providers.md)

Intake and Query verify the PASETO with the deployment's Ed25519 public key and
use its subject as the Operation Tenant under the existing Operation identity
and hash contract. Query returns the same `404` for missing and foreign
Operations, including when the Operation is cached.
[API authorization](API_GATEWAY.md#authentication-and-tenant-authorization) ·
[Operation identity](adr/0001-operation-json-hash-contract.md)

## GitHub

GitHub is the first supported provider. Callers can present an existing GitHub
user access token, approve a device sign-in, or sign in through a browser app.

### Tenant Resolution and credential lifetime

All three flows check the GitHub access token against the deployment's OAuth
App. The GitHub provider requires the expected `app.client_id` and a positive
integral `user.id`. It preserves the numeric ID exactly and uses its decimal
form as the Operation Tenant `github:<id>`. A login rename or a change to the
OAuth grant preserves the tenant. Each GitHub account has its own tenant,
including accounts in the same organization.

Direct exchange, approved device polling, and browser redemption each return
`200` with `Cache-Control: no-store` and this JSON response:

```json
{"access_token":"<PASETO>","token_type":"Bearer","expires_in":28800}
```

The signed expiration is eight hours from issuance.

GitHub manages its OAuth credentials, grants, and browser sessions. The
authentication Lambda discards the GitHub access token after resolving the
tenant. An issued PASETO remains usable until its signed expiration, including
after the caller revokes their GitHub grant. Revocation prevents new exchanges
with the revoked token. Obtaining another PASETO requires a fresh sign-in or an
independently verified exchange with a currently valid GitHub user token.
[Credential lifecycle and provider boundary](adr/0009-external-identity-providers.md#credential-exchange-and-lifetime)

### Sign-in routes

| Request | Client input and outcome |
| --- | --- |
| `POST /auth/github/exchange` | Send one GitHub OAuth App user access token as a Bearer credential with an empty body. Operations checks the token with GitHub on each request. |
| `POST /auth/github/device/start` | Send an empty body. Operations returns a private `device_code`, a public `user_code` and `verification_uri`, and the polling `interval` and `expires_in` in seconds. |
| `POST /auth/github/device/poll` | Send the private `device_code` in JSON. An approved grant yields a PASETO once. |
| `GET /auth/github/authorize` | Navigate to Operations with the registered app `redirect_uri`, app `state`, `code_challenge`, and `code_challenge_method=S256`. Operations binds the attempt to the initiating browser and redirects to GitHub. |
| `GET /auth/github/callback` | GitHub returns its authorization code or denial with the upstream state. Operations validates the state and browser binding before redirecting to the app with an Operations code or denial and the original app state. |
| `POST /auth/github/redeem` | Send the Operations `code`, original `redirect_uri`, and app `code_verifier` in JSON. A valid grant yields a PASETO once. |

#### Direct exchange

Direct exchange accepts an eligible user access token issued to the configured
OAuth App. Missing, ambiguous, or rejected credentials return `401` with a
Bearer challenge. An authenticated request with a body returns `400`. The
handler returns `503` for temporary upstream failures or unusable GitHub
identity data and `500` for invalid server configuration.
[Direct exchange HTTP contract](API_GATEWAY.md#direct-github-exchange)

#### Device sign-in and terminal login

Operations requests zero scopes from GitHub. The client shows the
verification URI and user code so a person can approve the request on GitHub,
then polls the same Operations origin. It waits at least the initial `interval`,
uses the interval from a `202 authorization_pending` response, and honors
`Retry-After` on a `429 slow_down` response. Denial (`403`) and expiry or prior
consumption (`410`) end the attempt. Keep the private device code in the poll
body and exclude it from URLs and diagnostics.

The host command `paseto login github` uses this flow with the HTTPS origin in
`OPERATIONS_API_URL`. It sends approval instructions to stderr and writes only
the issued PASETO followed by a newline to stdout. A failed sign-in exits
nonzero with empty stdout.
[Headless HTTP contract](API_GATEWAY.md#headless-github-sign-in) ·
[Terminal example](API_GATEWAY.md#sign-in-from-a-terminal)

#### Browser sign-in

The app generates its own state and S256 PKCE verifier. Operations validates
the exact registered HTTPS app callback and starts a separate zero-scope GitHub
authorization using its own state and S256 verifier. A Secure, HttpOnly,
SameSite=Lax cookie on the Operations host binds the GitHub callback to the
initiating browser. Operations validates that binding before redeeming the
GitHub code and checking the resulting token.

The app verifies its returned state, removes the sign-in fields from the URL,
and redeems the Operations code using its original verifier. Invalid redemption
input or an app binding mismatch returns `400`. Expired or consumed codes
return `410`. Credentials arrive in the HTTPS response body. The app stores
only temporary state and PKCE data in tab-scoped storage and clears them on
completion or denial. It holds the PASETO in memory. Local sign-out or a page
reload discards that copy, and any other copy remains usable until expiration.
[Browser HTTP contract](API_GATEWAY.md#browser-github-sign-in) ·
[Browser flow walkthrough](browser-sign-in-flow.md)

### Pending Sign-ins

Device and browser flows store Pending Sign-ins in DynamoDB so separate Lambda
invocations can complete them. The device flow uses the GitHub grant deadline.
The browser flow allows up to ten minutes from authorization, and an approved
Operations code lasts up to 60 seconds within that original deadline. The
server checks deadlines on access even while expired rows await cleanup.
Conditional writes let at most one request consume an approved grant and issue
credentials. A browser callback claimed for GitHub exchange stays spent if the
exchange fails. Keep credentials, private codes, state, verifiers, cookies, and
credential-bearing URLs out of diagnostics.

### Deployment and enrollment

`EnableGitHubExchange` is off by default. Enabling it adds all six routes, the
authentication Lambda, and its Pending Sign-in table. The OAuth App needs
device flow enabled for headless sign-in. Browser sign-in needs the Operations
callback registered with GitHub and the app's exact HTTPS return URL registered
with Operations. For a separately hosted app, configure its HTTPS origin in
`OperationsBrowserOrigins` so the browser can read cross-origin API responses.
Origin permission and callback registration apply independently.

Among the stack's Lambdas, only the authentication Lambda can retrieve the
configured GitHub client secret and PASETO signing key from Secrets Manager.
The signing key must match the public key used by Intake and Query. Disabling
GitHub removes the routes and ends pending sign-ins. API Gateway returns `404`
for the disabled routes. Issued PASETOs retain their signed expiration.

Enabling GitHub lets any GitHub account that authorizes the OAuth App submit
configured Operations. Before enabling, resolve unrelated uses of the reserved
`github:<numeric-id>` subjects in existing credentials, Operations, and
tenant-owned resources. Operation Tenant controls access to Operation records.
Generic TigerBeetle commands can act on known cluster-wide Resource IDs under
the processor's admission checks and ledger rules.
[Deployment setup and disablement](DEPLOY_AWS_LAMBDA_WITH_SAM.md#direct-github-token-exchange) ·
[Browser setup and CORS](DEPLOY_AWS_LAMBDA_WITH_SAM.md#browser-sign-in-and-cors) ·
[Processor boundary](TIGER_BEETLE_PROCESSOR.md#framework-boundary)

### Verification

| Boundary | Repository checks |
| --- | --- |
| HTTP and tenant ownership | `zig build test-http` covers OAuth App binding, tenant derivation, signed expiration, sanitized failures, and replay and expiry across managed sign-in invocations. Intake and Query tests exercise subject-derived ownership, idempotency, and foreign-tenant reads. |
| Terminal login | `zig build test-paseto-cli` exercises approval prompts, polling cadence, stdout and stderr, and failure handling with simulated Operations responses. |
| Deployment | `bash tests/operations_api_test.sh` checks enabled and disabled routes, invocation grants, Pending Sign-in storage, and CORS using mocked AWS commands. |

Local checks use simulated services. Deployed acceptance uses the configured
API origin, a real GitHub approval, and the stack's effective permissions.
[Local check guide](agents/local-checks.md#select-checks-by-affected-behavior) ·
[Deployed browser verification](DEPLOY_AWS_LAMBDA_WITH_SAM.md#verify-browser-access)
