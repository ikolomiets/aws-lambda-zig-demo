# Zig AWS Lambda Operations Framework

A 100% Zig implementation of AWS Lambda functions and runtime, integrated with
DynamoDB and SQS to create an asynchronous operation-processing framework backed
by TigerBeetle over a WireGuard VPN.

The project builds custom `provided.al2023` intake, query, TigerBeetle processor, Completion processor, seat submission, and seat completion
bootstraps and a host-native PASETO v4.public utility named `paseto`. The
stack-aware `persistence.sh` and `queue.sh` commands manage Operations in
DynamoDB and SQS, while `lambda_logs.sh` downloads any function's CloudWatch
logs. The HTTP handlers use `src/bearer_auth.zig` to authenticate a PASETO v4.public
bearer token through the `aws-lambda-zig` runtime package. The query Lambda
accepts only `GET /operations/{id}`, strongly reads the Operation from DynamoDB, and
returns it only when its tenant matches the verified token subject. The intake
Lambda accepts `POST /operations`, validates and hashes an
Operation JSON document, derives required tenant metadata from the verified
token subject, resolves the exact `<name>Queue` environment mapping, persists
the Operation idempotently in DynamoDB, submits new work to that SQS queue, and
returns the current stored output view without the body.

The maintained [Operations API Gateway specification](docs/API_GATEWAY.md) defines
the public routes, authentication, retry behavior, AWS adapter, throttles, and
access logs, with usage and validation guidance.
Agents can start with [Electrit’s `llms.txt`](https://api.electrit.com/llms.txt).
The [Seat Reservation API guide](docs/seat-reservations.md) covers authentication,
availability checks, holds, and confirmation.

The [static browser demo](demo-web/README.md) signs in with GitHub, lists and
creates Seat Events, displays their details, and looks up TigerBeetle accounts
through the Operations API.

The TigerBeetle processor consumes minimal Processor Messages and validates their complete
Bodies before executing requested account creations, transfers and account lookups. Each creation
list is an independent linked chain. Replay safety requires callers to preserve each chain's
Resource IDs, order and original native inputs across all writers and attempts. The processor
publishes fully determined native result bodies as individual Processor Messages. TigerBeetleCompletionProcessor
consumes one message at a time and owns the conditional DynamoDB transition from `SUBMITTED` to `COMPLETED`:

```text
intake -> TigerBeetleQueue -> tiger-beetle-processor -> TigerBeetleCompletionQueue -> tiger-beetle-completion-processor -> DynamoDB
```

A definite creation rejection or missing account produces FAILURE once all requested work is
determined, including lookups after write rejection. Account rejection skips that Operation's
transfers; successful earlier writes survive later failure. Native request uncertainty stops further
native calls and retries unfinished Operations. A mixed Completion reply retries failed entries
and later unpublished work. An uncertain reply retries the whole request and unpublished work.
A transient DynamoDB error retries the single Completion queue message.

The maintained [TigerBeetle processor design](docs/TIGER_BEETLE_PROCESSOR.md) defines the
Body schema, replay obligations, complete Results and retry behavior; use it for the current
processor contract.

The [Seat Reservation contracts](docs/SEAT_RESERVATION.md) provide pure command
and metadata validation. The host `events` binary inserts validated creating
Event metadata and reads tenant-scoped records. The `events.sh` wrapper uses
`PASETO_TOKEN` to submit public creation Operations with explicit `--class TAG=COUNT`
arguments. Use `get_event --event-id UUID` for public Event details, `get_events`
to list the tenant's Events, or `check_seats --event-id UUID` for current
availability. `reserve_seat --event-id UUID --class TAG --quantity COUNT` creates
a timed reservation. `confirm_seats --event-id UUID --reservation-id UUID`
confirms its full held quantity using the returned `reservation_id` UUID. A
successful confirmation reports the posting transfer UUID as `confirmation_id`.
Checks, reservations and confirmations each submit a fresh Operation and poll
every second until completion, printing the Result.
`./events.sh read --tenant TENANT --event-id UUID` returns persisted Event metadata
directly from DynamoDB. See the
[Event utility guide](docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md#seat-event-metadata-utility).
The host `ledger-counter` binary and `ledger-counter.sh` wrapper provide explicit
first-time initialization, inspection and allocation through explicitly selected
Ledger Counters. SAM exposes the actual counter table and selected ID, defaulting
to `global`; consumers requiring one sequence share both binding components. See the [counter utility guide](docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md#global-ledger-counter-utility).

## Requirements for Zig on AWS Lambda

- Zig 0.17.x (minimum 0.17.0), plus a compatible patched standard library at
  `../zig/lib` for the TigerBeetle processor executable. Other targets use the bundled library.
- AWS CLI v2 and AWS SAM CLI for the SAM deployment flow and stack queries.
- `jq` for the Lambda log helper, deployed scenario runner, and shell regression tests.
- Git for offline validation tooling; AWS privacy checks use Git, Bash, and `jq`.
- Bash 3.2 or newer and curl for the deployed scenario runner.
- An AWS profile with permission to create Lambda, IAM, and CloudFormation
  resources.

The AWS SDK is pinned to
[`ikolomiets/aws-sdk-zig` revision `83e5cbbb`](https://github.com/ikolomiets/aws-sdk-zig/commit/83e5cbbb6651c4c11580b9a3a45e03c47dbcd7b1)
on `agent/http-transport-failure-diagnostics`. The SDK supports Zig 0.17.0,
modeled AWS JSON error parsing, and diagnostics for buffered HTTP transport failures.

The Lambda runtime is pinned to upstream
[`by-nir/aws-lambda-zig` 0.9.0, revision `1c7183bc`](https://github.com/by-nir/aws-lambda-zig/commit/1c7183bcf3f0a7c3f366f909840197b53a082869).
All four SQS processors use the runtime to parse deliveries and encode partial
batch responses. The [SQS adapter](src/sqs_queue.zig) asserts a nonempty batch
and a nonempty ID for every record, including deferred records. Parse errors
such as an overflowing `SentTimestamp` fail the invocation before processing.
Each processor decides which messages to retry.
Local runtime overrides need Zig 0.17.x compatibility and the 0.9.0 SQS API.
Host tests also use `lambda.testing.Tester`.

The standalone
[hostname scheduling reproducer](docs/ZIG_0_16_HOSTNAME_CONNECT_STALL.md#standalone-deterministic-reproducer)
checks the low-worker scheduling defect addressed by the processor's library
override; see its current results and workaround prerequisites.

The PASETO package is pinned to
[`ikolomiets/zig-paseto` revision `0e2bd6a0`](https://github.com/ikolomiets/zig-paseto/commit/0e2bd6a07ded13c4d13c2b3c3a8a93ab3d761684)
on `main` (version 1.2.8, minimum Zig 0.17.0). Its manifest pins revisions and
content hashes for `zig-rsa` and `zpem`. This project needs those transitive
dependencies solely for Zig package resolution. This project tests v4.public
integration and v4.local compatibility with Zig 0.17.1. Both paths use Zig's
standard-library cryptography, including Ed25519 for v4.public.

The deployment docs use:

- AWS profile: `dev`
- Region: `ca-central-1`
- Intake function name: `intake-lambda`
- Query function name: `query-lambda`
- TigerBeetle processor name: `tiger-beetle-processor`
- Completion processor name: `tiger-beetle-completion-processor`

Adjust those values for your AWS account as needed.

## Build the Lambda Stack

Build the stripped Linux ARM64 executables in `safe` mode:

```sh
zig build --release -Darch=arm
```

This also installs the host-native `zig-out/bin/paseto` utility and the local
implementations invoked by `persistence.sh`, `queue.sh`, `events.sh`, and
`ledger-counter.sh`. Build the Events utility with `zig build build-events` or
the counter utility with `zig build build-ledger-counter`. The intake and query
bootstraps and the PASETO utility use the shared PASETO implementation in
`src/paseto.zig`; the persistence and queue commands use the shared model in
`src/operation.zig`. The Lambda and local commands reach AWS through
`src/operation_persistence.zig` and `src/sqs_queue.zig`.

Verify the ARM64 Linux executables:

```sh
file zig-out/bin/intake/bootstrap \
  zig-out/bin/query/bootstrap \
  zig-out/bin/authentication/bootstrap \
  zig-out/bin/tiger_beetle_processor/bootstrap \
  zig-out/bin/tiger_beetle_completion_processor/bootstrap \
  zig-out/bin/seat_reservation_processor/bootstrap \
  zig-out/bin/seat_reservation_completion_processor/bootstrap
```

Intake, query, native completion and both seat processors are statically linked and single-threaded.
The statically linked authentication bootstrap uses cancellable I/O tasks to bound sign-in requests.
TigerBeetle processor is
multithread-capable for the TigerBeetle callback thread and is a dynamically
linked glibc executable. All seven are stripped.

```text
intake/query/authentication and completion/seat processors: ELF 64-bit LSB executable, ARM aarch64, statically linked, stripped
tiger-beetle-processor:           ELF 64-bit LSB executable, ARM aarch64, dynamically linked, stripped
```

Build and package all seven Lambdas explicitly when preparing deployment artifacts
(`deploy.sh` runs this target automatically):

```sh
zig build package --release -Darch=arm
```

This target installs the existing executables and creates:

```text
zig-out/packages/intake-lambda.zip
zig-out/packages/query-lambda.zip
zig-out/packages/authentication-lambda.zip
zig-out/packages/tiger-beetle-processor.zip
zig-out/packages/tiger-beetle-completion-processor.zip
zig-out/packages/seat-reservation-processor.zip
zig-out/packages/seat-reservation-completion-processor.zip
```

Each archive contains only its handler's executable root-level `bootstrap`.
Ordinary builds and the offline test suite do not create or refresh ZIPs.
Git ignores all seven archives as generated deployment artifacts.

## PASETO Authentication

Generate an Ed25519 signing key pair with OS cryptographic randomness:

```sh
zig-out/bin/paseto keygen
```

The command prints padded standard-Base64 values for
`PASETO_PRIVATE_KEY` and `PASETO_PUBLIC_KEY`, plus the public key's standard
PASERK `k4.pid` identifier. Copy the private value into the signing
environment and the public value into the verification environment:

```sh
export PASETO_PRIVATE_KEY='<private-key-from-keygen>'
token="$(
  zig-out/bin/paseto issue \
    --subject 'example-user' \
    --ttl-seconds 300
)"

unset PASETO_PRIVATE_KEY
export PASETO_PUBLIC_KEY='<public-key-from-keygen>'
printf '%s\n' "$token" | zig-out/bin/paseto verify
```

`issue` signs `sub`, an RFC 3339 `exp` string in UTC such as
`"2030-01-01T00:00:00Z"`, and an optional inline `processor_grants` JSON value.
With `PASETO_PRIVATE_KEY` configured, issue a token with Processor Grants:

```sh
zig-out/bin/paseto issue --subject 'example-user' --ttl-seconds 300 \
  --processor-grants '["campaign-42",true,7]'
```

The complete signed JSON payload is limited to 512 bytes. Intake forwards the
claim's JSON value as Processor Grants. Seat Reservation uses its existing
tenant and Event admission rules.

`verify` prints the verified claims, preserving the signed `exp` string and
including `processor_grants` when present. It requires the explicit public key,
authenticates the PASERK identifier in the footer, and accepts one token of at
most 16 KiB from standard input. The expiration must be an
[RFC 3339 string](https://www.rfc-editor.org/rfc/rfc3339.html#section-5.6) with
a Gregorian date, uppercase `T`, and either uppercase `Z` or a numeric
`±HH:MM` offset. Fractional seconds are allowed within the payload limit.
Leap seconds are rejected. The verifier samples the wall clock after reading
standard input and rejects the token at the first clock tick at or after
expiration, with zero clock-skew allowance.

Treat `PASETO_PRIVATE_KEY` as a secret. Do not put it in the Lambda environment
or logs, source it from untrusted shell output, commit it, or pass it on a
command line. The demo handler redacts the exact `PASETO_PRIVATE_KEY` variable
if one is present, but that safeguard is not a secret-management system and
does not cover differently named variables. Verification needs only
`PASETO_PUBLIC_KEY`; it never falls back to the private key.

## DynamoDB Operations

`persistence.sh` creates, reads, updates, and deletes Operations in the SAM
stack's DynamoDB table. It defaults to profile `dev`, region
`ca-central-1`, and stack `aws-lambda-zig-demo`. It exports temporary profile
credentials and resolves the stack's `OperationsTable` physical resource. Override
the defaults with `PROFILE`, `REGION`, or `STACK_NAME`.
For example, `./persistence.sh read --id <uuid>` performs a stack-aware read.

The destructive `delete-all` command can run without first building the local
Zig command implementation:

```sh
./persistence.sh delete-all
```

It scans and counts the table's Operations, requires typing `delete`, deletes
every item, and verifies that the table is empty. It requires `jq` plus
`cloudformation:DescribeStackResource`, `dynamodb:Scan`, and `dynamodb:DeleteItem`
permissions for the selected local AWS identity.

If a persistence command reports `dynamodb: missing or invalid configuration`,
it has not processed the Operation JSON yet. Check `PROFILE` and `REGION`, and
use `aws sso login --profile "${PROFILE:-dev}"` when the profile uses IAM
Identity Center. Credential or service failures encountered after configuration
loading are reported separately as `dynamodb: AWS request failed`.

Create an Operation by supplying required tenant metadata separately and
sending the unchanged input JSON view on standard input. A tenant must be valid
UTF-8 between 1 and 64 bytes. This schema-neutral persistence example stores an `echo` Operation;
it does not enqueue work or demonstrate the TigerBeetle Body contract:

```sh
operation_json='{"id":"00112233-4455-6677-8899-aabbccddeeff",'\
'"name":"echo","body":{"message":"hello","count":2}}'
printf '%s\n' "$operation_json" \
  | ./persistence.sh create --tenant 'tenant-a'
```

The Operation hash is the BLAKE3-256 digest of a JSON envelope containing only
`tenant`, `name`, and `body`, in that fixed order. The body is parsed once into an arena-owned
`std.json.Value` and serialized directly into the hash stream, so
insignificant whitespace and equivalent string escapes do not change the hash,
while object member order remains significant. The `id`, `state`,
`last_updated`, `expires_at`, and `result` fields are not included.
For reference,
`{"tenant":"tenant-a","name":"echo","body":{"message":"hello","count":2}}`
hashes to
`d271e3bd560113d2b82e42dfc46be33fb90b43d7f4b12114f3da4888eae445d4`.

Tenant is server-owned Operation metadata rather than an input JSON field. The
`create` command accepts it only through `--tenant`, and Lambda derives it
exclusively from the verified PASETO `sub` claim. Supplying `tenant` inside the
JSON document is rejected to prevent spoofing.

Each persistence command and Lambda POST owns its Operation tenant, strings,
body, and result through one short-lived arena. Optional absence means a field
is omitted from that Operation view; an explicit JSON `null` remains a
distinct `std.json.Value`. A completed result must be present and contain
exactly uppercase `type` and non-null `payload` fields. A submitted Operation
has no result.

A create is safe to retry with the original UUID, tenant, name, and body. If that UUID
already identifies an Operation with the same Operation hash, the retry
succeeds and returns the current stored Operation, including its state,
`last_updated`, `expires_at`, and completed result when present. Reusing the UUID
for different content returns `dynamodb: operation conflict` with exit code
`1`. UUIDs are globally scoped, so reusing an ID under another tenant also
changes the hash and returns a conflict.

Read it with a strongly consistent DynamoDB read:

```sh
./persistence.sh read \
  --id 00112233-4455-6677-8899-aabbccddeeff
```

The lifecycle is `SUBMITTED -> COMPLETED`. Submitted Operations may be
refreshed as submitted or completed once. Completed Operations are immutable:
they cannot be reopened, changed, or refreshed with the same outcome. A
`SUBMITTED` update requires empty standard input. A `COMPLETED` update requires
the complete tagged result envelope on standard input; both its input and
compact serialization must fit the 98,304-byte (96 KiB) full-envelope limit:

```sh
./persistence.sh update \
  --id 00112233-4455-6677-8899-aabbccddeeff \
  --state SUBMITTED \
  </dev/null

printf '%s\n' \
  '{"type":"SUCCESS","payload":{"message":"hello","count":2}}' \
  | ./persistence.sh update \
      --id 00112233-4455-6677-8899-aabbccddeeff \
      --state COMPLETED
```

A newly created item and every successful update set `expires_at` to exactly
86,400 seconds after `last_updated`, extending the Operation's DynamoDB lifetime
by 24 hours.

Every successful command emits the canonical Operation output JSON. Exit code
`1` identifies an expected missing or Operation-conflict outcome; exit code
`2` identifies invalid invocation or input, missing configuration, an AWS
failure, or an internal failure. Create and update conflicts both emit
`dynamodb: operation conflict`.

The persistent item contains exactly `id`, `tenant`, `name`, `state`,
`last_updated`, `expires_at`, `hash`, and an optional completed `result`; it never
contains `body`. Tenant is a required DynamoDB `S` attribute. Creates use
`attribute_not_exists(id)` and request the existing item on
a failed condition so matching retries need no separate read. Updates first
perform a strongly consistent read and then condition on the complete snapshot,
including `expires_at`, so a concurrent change is reported instead of
overwritten. Updates preserve `id`, `tenant`, `name`, and `hash`. DynamoDB keeps
`result` as an `S` attribute containing the complete compact tagged envelope.
Reads reject malformed, oversized, duplicate-key, explicit-null,
noncanonical, or incorrectly tagged stored result strings.

The SAM table enables native DynamoDB TTL on `expires_at`. Expiration is
best-effort: an Operation becomes eligible for deletion after 24 hours but may
remain readable until DynamoDB removes it asynchronously.

## SQS Workflows

`queue.sh` sends canonical Processor Messages, destructively consumes queued messages,
and checks a named SQS queue in the SAM stack. Its first argument must be the
queue's SAM logical resource ID, such as `TigerBeetleQueue` or
`TigerBeetleCompletionQueue`. It uses `PROFILE`, `REGION`, and `STACK_NAME`, defaulting to
`dev`, `ca-central-1`, and `aws-lambda-zig-demo`. It exports temporary profile
credentials, resolves the selected physical queue URL, and exports that URL
under the logical resource ID expected by the CLI. Send a lookup-only `TigerBeetle` Processor Message
with a concrete account Resource ID like this:

```sh
message_json='{"operation_id":"11223344-5566-7788-99aa-bbccddeeff00",'\
'"tenant":"demo-tenant","context":null,"processor_grants":null,"body":{"lookup_accounts":[{"id":"101"}]}}'
printf '%s\n' "$message_json" | ./queue.sh TigerBeetleQueue send
```

`send` validates a minimal Processor Message with `src/processor_message.zig`, including its
98,304-byte compact Body bound, required 1–64-byte UTF-8 tenant, required Context (null or up to
4,096 compact JSON bytes), required `processor_grants` (null or up to 512 compact JSON bytes),
optional internal `result_queue` (up to 2,048 decoded bytes), and
115,328-byte envelope bound. It sends compact JSON and prints the same
bytes followed by a newline after success. It neither accepts `--tenant` nor reads or updates
DynamoDB. The matching Operation must already exist as `SUBMITTED` for final completion to persist.
Use authenticated intake for the complete persistence-and-enqueue flow.
`TigerBeetleCompletionQueue` accepts the same envelope with a TigerBeetle
native result body.
The illustrative lookup ID `101` is independent of the Operation UUID; a missing account produces
a terminal FAILURE after a trustworthy lookup reply.

Inspect all queue attributes, including attributes added by future AWS API
versions:

```sh
./queue.sh TigerBeetleQueue check
```

Consume messages until interrupted:

```sh
./queue.sh TigerBeetleQueue receive
```

`receive` is a destructive long-running consumer. It requests one message at a
time with 20-second SQS long polling and silently polls again after an empty
response. For each message, it writes the body byte-for-byte, appends exactly
one newline, flushes standard output, and then deletes the message using its
receipt handle. Bodies may be noncanonical, non-JSON, or contain newlines.

The consumer runs until SIGINT. It keeps the default signal action, so Ctrl-C
terminates promptly and the shell reports status `130`. Interruption can occur
after output is flushed but before deletion completes; an already-printed
message may therefore become visible and be printed again. A missing body or
receipt handle is an invalid AWS response and is not deleted. AWS, malformed
response, output, deletion, and internal failures stop the loop with exit code
`2` and a sanitized diagnostic. Invocation, validation, and configuration
failures also exit with code `2`.

The AWS identity running `queue.sh` needs `sqs:SendMessage` for
`send`, `sqs:ReceiveMessage` and `sqs:DeleteMessage` for `receive`, and
`sqs:GetQueueAttributes` for `check`. The command additionally calls
`cloudformation:DescribeStackResource`. These are caller permissions: the Lambda
roles remain separate. The intake role is limited to table-scoped
`dynamodb:PutItem` and TigerBeetle queue-scoped `sqs:SendMessage`; the query role has no SQS
permissions. The TigerBeetle processor role can poll `TigerBeetleQueue` and
`TigerBeetleAccountLookupQueue` and send results to `TigerBeetleCompletionQueue`
and `SeatReservationCompletionQueue`. The Completion
processor role can poll `TigerBeetleCompletionQueue` and has table-scoped
`dynamodb:UpdateItem`. TigerBeetle processor has no DynamoDB permission.
Once an event source mapping is enabled, `queue.sh <queue-name> receive`
competes with that queue's Lambda consumer. Both execution queues feed TigerBeetle processor.
`TigerBeetleCompletionQueue` feeds the Completion processor.

Both Operation API routes require the token in an HTTP authorization header:

```text
Authorization: Bearer <token>
```

Header names and the `Bearer` scheme are case-insensitive. Missing, malformed,
expired, or unverifiable credentials receive `401 Unauthorized` with
`WWW-Authenticate: Bearer`. Missing or invalid public-key configuration and
internal failures receive a sanitized `500 Internal Server Error`.
Invalid POST Operation documents receive `400 Bad Request`. The public API exposes
only `POST /operations` and `GET /operations/{id}`; unmatched paths and methods
receive native gateway `404` responses without invoking Lambda. Gateway errors
retain their own body formats. Direct handler invocations retain `405 Method Not
Allowed` with `Allow: POST` or `Allow: GET` for unsupported methods, and `400` for
Query paths that are not exactly `/operations/{uuid}`. Missing
Operations and Operations owned by another tenant both receive the same static
`404 Not Found` response. A POST that
reuses an Operation ID with a different server-computed hash receives a
sanitized `409 Conflict`. The exact operation name `Completion` is reserved and
receives `400 Bad Request` before route lookup, DynamoDB, or SQS. For other
names, intake appends `Queue` without case conversion; a missing, empty, or
oversized resulting environment mapping receives `400 Bad Request` before
DynamoDB or SQS is called. Query DynamoDB request or service failures and
intake SQS submission failures receive a static `503 Service Unavailable`
response.
Malformed stored items and other unexpected failures receive the static
`500 Internal Server Error` response.

Intake and Query expose `handle_http` through the application-owned
[`HttpRequest` and `HttpResponse`](src/http.zig) types. Requests carry method,
path, headers, and deferred body access; authentication accepts headers,
environment, allocator, and clock time. Authentication and method checks precede
body access, and Query never reads the body. Callers release responses with
`deinit` after consuming or encoding them. Existing persistence/publication
adapters and the process-owned Query cache remain the effect and lifetime seams.

The [`AWS adapter`](src/aws_http.zig) accepts HTTP API and Function URL payload
2.0 events, including named gateway routes. It scans the envelope without copying
the body string, materializes it only after authentication and method checks,
and decodes standard base64 when indicated. Malformed base64 returns `400` after
those checks; Query never decodes its body. Decoding preserves original JSON bytes,
Content-Type remains optional, and the 4,096-byte bound applies to the serialized
Operation Body, including escaping and internal whitespace, rather than the full
envelope. Function URL event support does not expose public Function URLs.

Lambda entry points retain the pinned runtime contract, invocation arenas, and
response bodies through encoding, including the sanitized encoding-failure fallback.
`zig build test-http --system zig-pkg` exercises the generic interface,
authentication, and both AWS event shapes; the separate
[runtime suite](docs/agents/local-checks.md#runtime-integration-checks) exercises
the real pinned Lambda event loop with external effects mocked.

Tenant is server-owned metadata, part of idempotency identity, and the query
authorization boundary. The DynamoDB `id` partition key remains globally
scoped; query authorization is enforced after `GetItem` by comparing the stored
tenant with the verified token subject.

`OPERATIONS_TABLE_NAME` is mandatory at intake Lambda initialization. The
bootstrap validates the table name and initializes Operation persistence plus
one reusable SQS sender around a shared AWS SDK configuration and HTTP pool.
Those resources are reused across warm invocations. For each valid POST, intake
rejects the exact reserved operation name `Completion`, then forms the bounded,
case-sensitive key `<operation.name>Queue`; for example,
`"name":"TigerBeetle"` selects `TigerBeetleQueue`. It resolves and validates a
non-empty, at-most-2,048-byte URL under that key before persistence. A reserved
name or absent or invalid mapping returns HTTP 400 without writing or sending.
Resource existence and IAM authorization are checked when POST calls the
services, so a DynamoDB failure returns a sanitized HTTP 500. An SQS send
failure after a successful write returns HTTP 503 and leaves the stored
`SUBMITTED` Operation available for a matching POST to retry.

`OPERATIONS_TABLE_NAME` is also mandatory at query Lambda initialization. The
query bootstrap initializes one AWS SDK configuration and one Operation
persistence client and reuses them across warm invocations. It does not receive
queue mappings or initialize an SQS client. Query DynamoDB request or
service failures return sanitized HTTP 503; malformed items and unexpected
failures return sanitized HTTP 500.

The TigerBeetle processor has no authentication configuration or Function URL. It
receives `COMPLETION_QUEUE_URL`, `TIGERBEETLE_CLUSTER_ID`,
`TIGERBEETLE_ADDRESSES`, and `SQS_BATCH_SIZE` and reuses its SQS resources and one
TigerBeetle client across warm invocations. Lambda polls `TigerBeetleQueue` with a
batch size of 50 and a one-second window. Seat Submission sends
admitted `check_seats` requests to `TigerBeetleAccountLookupQueue`, which delivers up
to 10 records with a zero-second batching window. Both mappings share one
execution limit of 50 records per invocation and each allows two concurrent
invocations. See [SQS queue settings and retention](docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md#sqs-queue-settings-and-retention).

For every record, the handler decodes
`{operation_id, tenant, body, context, processor_grants, result_queue?}` from SQS JSON.
The SQS JSON carries a nonzero `internal_ulid` as a canonical uppercase ULID string.
The decoded `message.internal_ulid` is a `u128` and defaults to zero when the key is omitted.
Tenant is trusted metadata derived by intake from the verified PASETO subject. Context is an opaque
JSON value, and Processor Grants carry an opaque JSON value from the verified claim. Both require
explicit null when absent. Its Body contains
`create_accounts`, `create_transfers`, and `lookup_accounts` command lists, with at most 64
commands combined. Public intake accepts at most 4,096 bytes; internal Bodies permit 98,304 compact
JSON bytes. Context permits 4,096 compact JSON bytes, Processor Grants permit 512 compact JSON bytes,
tenant permits 1–64 decoded UTF-8 bytes,
routes permit 2,048 decoded bytes, and compact envelopes and pre-parse raw messages permit
115,328 bytes. SQS request and Lambda event escaping are separate layers.
See the maintained [Body schema](docs/TIGER_BEETLE_PROCESSOR.md#body-schema) and
[output contract](docs/TIGER_BEETLE_PROCESSOR.md#result-and-completion-publication).

Output places native details directly in `body`, without `type` or `payload`:

```json
{"operation_id":"00112233-4455-6677-8899-aabbccddeeff","tenant":"demo-tenant","context":null,"processor_grants":null,"body":{"create_accounts":[{"error_code":"exists"},{"error_code":"linked_event_failed"}],"create_transfers":[],"lookup_accounts":[]}}
```

Native outputs and diagnostics preserve tenant and Context and emit null Processor Grants.
Public Results contain only the final interpretation of Body. Incoming `result_queue` overrides the
default `COMPLETION_QUEUE_URL`. TigerBeetle omits the outgoing route; another processor may choose
its own. The template grants sends to `TigerBeetleCompletionQueue` and
`SeatReservationCompletionQueue`. Additional destinations require an explicit IAM grant.

The processor executes all admitted account chains, then eligible transfer chains, then requested
lookups. Each creation list remains one immutable chain, packed in received order with intact
neighbors; account rejection skips only that Operation's transfers. First-member matching `exists`
with a linked-failed suffix is accepted replay under the caller's immutable-chain obligation
across all writers, with every actual native code retained. Lookups run after known rejection and retain positions/aliases, including IDs requested by other Operations.

A native error or malformed reply stops subsequent native calls. Earlier trustworthy facts survive;
fully determined Operations publish while unfinished Operations retry without a synthetic FAILURE.
Invalid envelopes acknowledge without Completion. The executor skips unfinished records
and packs consecutive terminal Results for the same queue into synchronous
`SendMessageBatch` requests. Each message carries one Operation. A valid reply acknowledges
every successful entry, including successes after a failure. Publication continues only
after an entirely successful request, even across queue changes.
A full delivery admits up to 3,200 commands and needs at most three native calls.
Fifty small outputs for one queue take five requests. Alternating queues take 50.
The executor reuses 96 KiB of Result scratch and up to 1 MiB of Completion storage.
It reserves the last second before the Lambda deadline for reporting retries.
Use 20 for the baseline and rollback. See the
[Execution rollout](docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md#execution-batch-rollout).

Redelivery revalidates the original Body and repeats its complete immutable chains, including IDs,
order, pending timeout intervals and post inheritance sentinels. There is no recovery journal or
native retry loop. A later lookup may observe different values or presence, and rejection reasons
may change. The first valid Completion persisted wins even when another valid attempt differs.
Expiry replay does not renew a pending reservation. Unresolved retries never fabricate FAILURE;
the framework owns exhaustion and retention. The fixed 24-hour TTL does not prove every pending
expiry/retry combination. See [local validation commands](AGENTS.md#build-and-validation). Deployed SQS, DynamoDB and Lambda
runtime validation remains separate from the mocked and native local checks.

TigerBeetleCompletionProcessor has no authentication configuration or Function URL. It is not
VPC-attached and receives only `OPERATIONS_TABLE_NAME`. One SQS message arrives per invocation.
It interprets creation-chain statuses, lookup observations and diagnostics to derive SUCCESS or
FAILURE, then persists the `{type,payload}` Result. The stored Result has a 96 KiB
complete-envelope bound; invalid or unrepresentable native bodies produce failure diagnostics.

Each conditional update selects only the Operation UUID and requires stored `SUBMITTED` state.
It writes `COMPLETED`, the Result, the actual write time and a TTL exactly 86,400 seconds later.
A missing or already completed item is an acknowledged conflict. Malformed envelopes never select
an item; allocation or transient DynamoDB failures retry only that message. Duplicate delivery
cannot overwrite the first terminal Result.

## Lambda Observability

`lambda_logs.sh` downloads one Lambda's CloudWatch events into a root-level
file named after the deployed function. The stack name is fixed as
`aws-lambda-zig-demo`. Pass the selector for the Lambda you want to inspect.

```sh
./lambda_logs.sh intake
./lambda_logs.sh query
./lambda_logs.sh authentication
./lambda_logs.sh tiger-beetle-processor
./lambda_logs.sh tiger-beetle-completion-processor
./lambda_logs.sh seat-reservation-processor
./lambda_logs.sh seat-reservation-completion-processor
```

The helper uses `AWS_PROFILE` and `AWS_REGION`, defaulting to `dev` and
`ca-central-1`. Override them with the standard AWS CLI environment variables:

```sh
AWS_PROFILE=dev AWS_REGION=ca-central-1 ./lambda_logs.sh intake
```

Lambda creates its default log group on first invocation. If the group is
missing, the helper reports it and exits successfully.

When the log file is absent or empty, the helper downloads all events retained
in `/aws/lambda/<function-name>`. On later runs, it reads the final event's UTC
timestamp and requests events beginning with the following millisecond. Event
headers use millisecond precision:

```text
2026-08-09T19:21:14.335 message
```

Embedded message newlines remain as unprefixed continuation lines. The local
AWS identity needs `cloudformation:DescribeStacks` and `logs:FilterLogEvents`.
For an expired IAM Identity Center session, run
`aws sso login --profile "${AWS_PROFILE:-dev}"` and retry. Root-level `.log`
files are ignored by Git because Lambda output can contain private operational
details; treat custom copies the same way. Logs created by earlier versions of
the helper with `[event-id=...]` headers are unsupported; remove or rename the
existing log before running the updated helper.

## Deploy to AWS

The supported deployment path is AWS SAM. Set the GitHub OAuth App client ID
and both secret ARNs before running the commands below.
[GitHub deployment configuration](docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md#direct-github-token-exchange)

```sh
sam validate --template-file template.yaml --region ca-central-1
sam validate --lint --template-file template.yaml --region ca-central-1
export PASETO_PUBLIC_KEY='<public-key-from-keygen>'
sam deploy --guided \
  --template-file template.yaml \
  --profile dev \
  --region ca-central-1 \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides \
    IntakeFunctionName=intake-lambda \
    QueryFunctionName=query-lambda \
    TigerBeetleProcessorName=tiger-beetle-processor \
    TigerBeetleCompletionProcessorName=tiger-beetle-completion-processor \
    LambdaPrincipal='*' \
    GitHubClientId="$GITHUB_CLIENT_ID" \
    GitHubClientSecretArn="$GITHUB_CLIENT_SECRET_ARN" \
    PasetoSigningKeySecretArn="$PASETO_SIGNING_KEY_SECRET_ARN" \
    PasetoPublicKey="$PASETO_PUBLIC_KEY"
```

`LambdaPrincipal` sets the Lambda runtime environment variable
`LAMBDA_PRINCIPAL`. The default `'*'` preserves the public demo behavior; pass a
different value when the function should see a narrower principal string.
`PasetoPublicKey` is required and sets the `PASETO_PUBLIC_KEY` verification
configuration. It is public key material; keep the corresponding private key
only in the signing environment.

`deploy.sh` builds and packages all seven bootstraps, preserves any existing WireGuard state,
and defaults the TigerBeetle processor and Completion processor names to `tiger-beetle-processor` and `tiger-beetle-completion-processor`.
Override them with `TIGER_BEETLE_PROCESSOR_NAME`, `TIGER_BEETLE_COMPLETION_PROCESSOR_NAME`, or the matching
`--tiger-beetle-processor-name` and `--tiger-beetle-completion-processor-name` options. Both deployment helpers accept these options.

Use [`./deploy.sh --sam`](docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md#sam-template-updates)
to apply template changes, including Lambda configuration and edited parameter defaults,
using the deployed Lambda packages.

The template outputs
`IntakeFunctionName`, `QueryFunctionName`, `TigerBeetleProcessorName`, and
`TigerBeetleCompletionProcessorName`, plus `IntakeFunctionArn`, `QueryFunctionArn`,
`TigerBeetleProcessorArn`, and `TigerBeetleCompletionProcessorArn`, plus the common
HTTPS origin `OperationsApiUrl`. Resolve deployed values instead of recording them
in documentation:

```sh
aws cloudformation describe-stacks \
  --stack-name aws-lambda-zig-demo \
  --query 'Stacks[0].Outputs' \
  --profile dev \
  --region ca-central-1
```

GitHub is the first external identity provider supported by the Operations API.
Deployments can enable GitHub token exchange and managed sign-in on the same
API origin. New stacks leave them disabled.
[External identity provider specification](docs/EXTERNAL_IDENTITY_PROVIDERS.md) ·
[GitHub OAuth and deployment setup](docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md#direct-github-token-exchange)

### Connect to External TigerBeetle with an EC2 WireGuard Gateway

`wireguard-gateway-setup.sh` enables, reconfigures, or disables the optional EC2
WireGuard gateway and VPC-attaches only the TigerBeetle processor so it can reach TigerBeetle on
a development workstation. `deploy.sh` preserves the current gateway state during ordinary
application deployments. The feature is disabled on a new stack and incurs EC2 and public
IPv4/Elastic IP costs when enabled. The Completion processor stays outside the VPC.

The operator supplies an existing VPC, a public gateway subnet, a distinct private TigerBeetle processor
subnet, and the TigerBeetle processor subnet's effective route table. The VPC must have an active IPv6
CIDR association, the TigerBeetle processor subnet must have one active IPv6 `/64` contained by that VPC
allocation, and VPC DNS support and DNS hostnames must be enabled. The gateway subnet still
needs an IPv4 internet-gateway default route for WireGuard, and the TigerBeetle processor subnet's network
ACL must permit outbound IPv6 TCP/443 and the corresponding inbound ephemeral traffic. These
VPC, subnet, route-table, IPv6-association, DNS, and network-ACL resources remain externally
managed. Preflight rejects clearly incompatible ACLs, warns when an ordered ACL policy needs
operator review, and never provisions or changes these external resources.

SAM owns the VPC's one egress-only internet gateway for this deployment, the TigerBeetle processor route
table's `::/0` route to it, the TigerBeetle processor security group, and the Lambda dual-stack setting.
The security group permits IPv4 TCP/3000 only toward the workstation TigerBeetle address and
IPv6 TCP/443 to `::/0`. The AWS SDK selects the regional public SQS dual-stack endpoint, so
Completion publishing uses outbound-only public IPv6 HTTPS. This avoids a paid SQS interface
endpoint, but the network boundary is any public IPv6 HTTPS destination; the TigerBeetle processor role's
queue-scoped `sqs:SendMessage` permission remains the service authorization boundary.

Before first enablement, preflight rejects an existing unmanaged EIGW or `::/0` route. During
reconfiguration and teardown it verifies that the attached EIGW and route are the current
stack-owned resources. Disablement first detaches TigerBeetle processor while retaining the EIGW, IPv6
route, TigerBeetle processor security group, VPC parameters, and Lambda ENI-management IAM. It removes
them only after every TigerBeetle processor version is detached and Lambda-created ENIs have drained;
a timeout leaves those resources retained so `wireguard-gateway-setup.sh --disable` can safely
resume. External IPv6 associations, routes other than the stack-owned routes, and WireGuard
key parameters are never deleted.

Gateway values resolve from CLI options, environment variables, a previously enabled stack,
then SSM and network discovery. The external SSM private/public key pair remains
operator-owned, and the private key is never placed in a stack parameter or output. See the
[WireGuard gateway guide](docs/EC2-WireGuard-Gateway.md) for prerequisites, options, key
handling, enable/reconfigure/disable procedures, peer configuration, and failure recovery.
See the [SAM deployment guide](docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md) for the complete build,
parameter, validation, and deployment workflow.

The SAM-managed DynamoDB table and both SQS queues are mandatory. Intake receives the table
name and TigerBeetle queue URL with table-scoped `PutItem` and queue-scoped `SendMessage`.
Query receives only the table name and table-scoped `GetItem`. TigerBeetle processor receives the
Completion queue URL and TigerBeetle configuration, polls only the TigerBeetle queue, and can
send only to the Completion queue; it has no DynamoDB access. Completion receives only the
table name, polls only the Completion queue, and has table-scoped `UpdateItem`. Both SQS
mappings report partial-batch failures. Deploy the complete stack from `template.yaml` with
AWS SAM.

The TigerBeetle queue has the fixed physical name `TigerBeetleQueue`, so only one
stack using this template can exist in an AWS account and region. Replacing the
former queue resource deletes its queued messages under the template's
`DeletionPolicy: Delete` and `UpdateReplacePolicy: Delete` settings.

See [docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md](docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md)
for the full SAM workflow.

## Test the Authenticated APIs

After a full stack deployment, call the matching routes at `OperationsApiUrl`:

```sh
curl -i -L -X POST <OperationsApiUrl>/operations
curl -i -L <OperationsApiUrl>/operations/00112233-4455-6677-8899-aabbccddeeff
```

An unauthenticated request receives:

```text
HTTP/2 401
WWW-Authenticate: Bearer
```

Issue a token with the matching private key:

```sh
token="$(
  PASETO_PRIVATE_KEY='<private-key-from-keygen>' \
    zig-out/bin/paseto issue --subject 'example-user' --ttl-seconds 300
)"
```

POST a lookup-only Operation with the same bearer token. Replace the illustrative account ID
`101` with an account to observe; it is independent of the Operation UUID. If it is missing,
a trustworthy lookup produces a FAILURE Result. Use a new Operation UUID for different work,
and preserve the original Body when retrying the same Operation:

```sh
curl -L \
  -H "Authorization: Bearer $token" \
  -H "Content-Type: application/json" \
  --data \
    '{"id":"00112233-4455-6677-8899-aabbccddeeff",'\
'"name":"TigerBeetle","body":{"lookup_accounts":[{"id":"101"}]}}' \
  <OperationsApiUrl>/operations
```

For a new ID, the response has `SUBMITTED` state, the invocation timestamp, its
24-hour expiry, verified subject as tenant, and the stable BLAKE3-256 operation
hash. The example below uses illustrative timestamps and the hash for the exact Body above
with tenant `example-user`. The input body is intentionally omitted:

```json
{
  "id": "00112233-4455-6677-8899-aabbccddeeff",
  "tenant": "example-user",
  "name": "TigerBeetle",
  "state": "SUBMITTED",
  "last_updated": 1700000000,
  "expires_at": 1700086400,
  "hash": "bbcd394c710db838cd69c3dbc7cfa53fc5017e2af707fc5c614d1dcc38f8f614"
}
```

Read the Operation with the same token subject and UUID:

```sh
curl -L \
  -H "Authorization: Bearer $token" \
  <OperationsApiUrl>/operations/00112233-4455-6677-8899-aabbccddeeff
```

The query response is the same compact bodyless Operation output JSON shown
above. `COMPLETED` Operations additionally include `result`; `SUBMITTED` Operations
do not. The ID comes only from the exact `/operations/{id}` application path: query
strings, GET bodies, and gateway path parameters neither provide nor alter it.
A different token subject receives the
same `404 Not Found` response as a missing Operation.

For `SUBMITTED`, Intake sends a compact Processor Message to SQS and returns the bodyless
Operation view. It supplies the verified PASETO subject as tenant,
null Context, and the verified grant or null. A matching retry while the item is `SUBMITTED`
publishes with the current token's grant. A matching `COMPLETED` retry returns the stored view
directly. Intake assigns a nonzero `u128` Internal ULID to each new Operation. It publishes the
stored value as a canonical uppercase ULID string and omits the JSON key when the value is zero.

If `SendMessage` fails, DynamoDB remains `SUBMITTED` and the handler returns the
static `503 Service Unavailable` response so the caller can retry. Intake
performs no read or update after the send.

Delivery is at least once. The standard queue, acknowledgement loss, and
concurrent `SUBMITTED` retries can produce duplicate messages, so consumers must
use stable native Resource IDs for replay and the Operation UUID for correlation. Reusing the ID for different
work or from a different verified subject still returns `409 Conflict`. The TigerBeetle processor
replays complete creation chains under the caller obligations described above and obtains fresh
requested lookups. A native request error stops later native calls and retries every
unfinished Operation, including those sharing the failed request.

TigerBeetle Execution and Lookup can publish several outputs to one destination in a
single SQS request. If a valid reply reports partial success, the executor acknowledges
every confirmed success and retries only the source records for failed entries in that
request. If the reply is lost or invalid, it retries every source record in the request.
In either case, the executor stops publishing to all destinations for the rest of the
invocation. All later unpublished records retry, and earlier acknowledgements stand.

TigerBeetleCompletionProcessor conditionally updates only a stored `SUBMITTED` item.
Duplicate or stale entries cannot overwrite its first persisted Result. DynamoDB
uncertainty replays the single Completion message.

The template exposes one public HTTP API with an AWS-generated hostname, a
prefix-free `$default` stage. API Gateway invokes Intake and Query through
named routes. The Authentication Lambda handles GitHub exchange, managed
sign-in, and Processor Grants exchange. CORS allows explicitly configured
browser origins.
Processors remain SQS-driven. Use a full stack update to change routes and
public invocation permissions. Stack deletion removes the API and its grants.
Submission and query have configurable shared, best-effort throttle targets.
Submission defaults to 200 requests/second with burst 40, and querying to 600
with burst 120. Intake reserves 50 Lambda executions and Query reserves 150.
Account/Region constraints also apply; these are not tenant quotas, a hard cost
limit, or downstream capacity guarantees. Use a full deployment to change them;
see [throttle parameters and overrides](docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md#route-throttle-configuration).
Callers back off with increasing delay and jitter after native gateway `429`
responses, whose bodies need not match handler errors. After an uncertain
submission, reuse the same Operation UUID, tenant, name, and original Body when
retrying. Matching retries may republish work; delivery remains at least once.
The API writes structured JSON access logs to a stack-owned CloudWatch log group
with seven-day retention; deleting the stack deletes the group. Records contain
request identifiers, route templates, statuses, and timings. Credentials, request
and response bodies, query strings, and client IP addresses are excluded. See
[API access-log discovery and correlation](docs/DEPLOY_AWS_LAMBDA_WITH_SAM.md#inspect-api-access-logs).

## Project Structure

- `src/intake_lambda.zig`: authenticated POST intake entrypoint, named-queue routing, and handler.
- `src/query_lambda.zig`: authenticated tenant-scoped Operation GET entrypoint and handler.
- `src/authentication_lambda.zig`: GitHub direct exchange, headless sign-in, and PASETO issuance.
- `src/pending_sign_in.zig`: DynamoDB Pending Sign-in mapping and conditional transitions.
- `src/tiger_beetle_processor.zig`: SQS-driven TigerBeetle processor entrypoint and handler.
- `src/tiger_beetle_completion_processor.zig`: SQS-driven conditional completion entrypoint and handler.
- `src/processor_message.zig`: bounded individual Processor Message contract and codec.
- `src/bearer_auth.zig`: shared bearer-token parsing and PASETO verification.
- `src/operation.zig`: Operation JSON model, validation, and hash contract.
- `src/operation_persistence.zig`: DynamoDB Operation mapping and conditional writes.
- `src/sqs_queue.zig`: reusable SQS sender plus fixed-queue configuration and transport contract.
- `src/persistence_cli.zig`: persistence command implementation and tests.
- `src/queue_cli.zig`: queue command implementation and tests.
- `src/paseto.zig`: shared PASETO v4.public issuance and verification.
- `src/paseto_cli.zig`: host PASETO v4.public CLI and its tests.
- `persistence.sh`: stack-aware persistence command and credential setup.
- `queue.sh`: stack-aware queue command and credential setup.
- `lambda_logs.sh`: CloudWatch log download helper for all seven Lambdas.
- `build.zig`: Zig build graph for the seven bootstraps, local commands, and tests.
- `build.zig.zon`: package metadata and pinned dependencies.
- `template.yaml` defines the Operations API, seven Lambdas, five source queues and mappings, and the optional EC2 WireGuard gateway.
- `docs/EC2-WireGuard-Gateway.md`: implemented gateway architecture, lifecycle, security, and ownership reference.
- `docs/`: the SAM deployment guide, ADRs, and the Zig style reference.
- `AGENTS.md`: repository guidance for coding agents.

## Seat Reservation simulator

The host-native `seat-simulator` CLI runs phased open and closed Seat Reservation
workloads against virtual inventory or a prepared HTTPS test origin.
Build it with `zig build build-seat-simulator --system zig-pkg` and
run `zig-out/bin/seat-simulator`. The [simulator guide](docs/LOAD_SIMULATOR.md#run-settings-and-shutdown)
shows how to configure warm-up, participant capacity, HTTP slots, route budgets,
Eventgoer decisions, fixture inventory and Operation timing. Each run writes
[private settings, recovery records, and a run log](docs/LOAD_SIMULATOR.md#private-run-files)
that includes the final summary and diagnostics.
Use [`live --plan`](docs/LOAD_SIMULATOR.md#live-plan) to validate an HTTPS origin,
Event allowlist and owner PASETO locally. Use explicit `live` execution to send
Operations to the selected test origin.

## Development and Validation

Run checks directly during development. See [local checks](docs/agents/local-checks.md)
for the complete offline sequence, supported hosts, prerequisites, and pinned-package
provisioning.

After provisioning packages, run the complete gate with `./check.sh`, including
the loopback runtime tests. Use `./check.sh --offline` for offline checks only.
CI runs `./check.sh` on ARM64 Linux. The local-check guide also covers
the optional staged-content commit hook and required GitHub merge-check setup.

Review documentation links, anchors, command names, and prerequisites using the
[documentation review guide](docs/agents/documentation-checks.md).

Run the complete formatting check for build files, Zig sources, and tests before
committing Zig changes:

```sh
zig build fmt-check
```

When changing existing shell scripts, run the applicable regression scripts
directly using the [shell regression table](docs/agents/local-checks.md#shell-regression-checks).
These checks mock external commands and require no AWS credentials or network
access. Shell regression suites run only when selected; `check.sh` and CI check
shell syntax without executing them.

Run the aggregate offline Zig test suite with:

```sh
zig build test
```

Run the offline Zig suite and all Lambda runtime integration cases together:

```sh
zig build check --summary all
```

`check` requires loopback socket access and OpenSSL 3 or 4 on `PATH` for
the [local HTTPS fixture](tests/load_http_runtime.zig).
External effects are mocked; no AWS credentials or live TigerBeetle replica are
required. Run only the runtime cases with `zig build test-runtime --summary all`.
Formatting remains separate from the Zig `check` target; `./check.sh` includes it.
Run the gate separately before deployment. Both deployment modes, including dry
runs, build and validate packages; full deployment also validates the SAM template.

When developing against a compatible sibling checkout of `aws-lambda-zig`, keep
`build.zig.zon` pinned and override the dependency at build time:

```sh
zig build --fork=../aws-lambda-zig --release -Darch=arm
```

With the PASETO public key and GitHub deployment settings exported, use the
same local checkout in the deployment helper:

```sh
./deploy.sh --dry-run --use-local-libs
```

### Dependency Source Discovery

When inspecting SDK or client internals, discover the direct package sources
selected by the active build graph:

```sh
zig build dependency-paths
```

The step prints one tab-separated package name and existing source root per direct
dependency. It uses the names declared in `build.zig.zon` and follows Zig's cache
and fork resolution. Pins remain in the manifest. It compiles no application
artifacts and makes no cloud calls; Zig may compile its build runner and write
build-cache metadata.

Pass the same cache and fork options as the build being investigated. For example,
with alternate build caches or the existing sibling runtime checkout:

```sh
ZIG_GLOBAL_CACHE_DIR=.zig-global-cache-dev \
  zig build dependency-paths --cache-dir .zig-cache-dev
zig build dependency-paths --fork=../aws-lambda-zig
```

The Zig toolchain, `printf`, and resolved package sources must be available.
Provision unavailable packages separately: `zig build --fetch` fetches the
manifest's pinned dependencies and requires network access. Normal Zig resolution
can fetch missing packages before the step runs. To disable fetching, append
`--system zig-pkg` to the discovery command, pointing `--system` at an already
provisioned package directory.

Build-cache selection need not change package roots when Zig reuses available
sources. Use the printed roots for focused file and symbol searches; pins remain
owned by the manifest, and absolute cache paths belong only in local evidence.

Zig code in this repository should follow
[docs/TIGER_STYLE.md](docs/TIGER_STYLE.md).
