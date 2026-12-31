# Seat Reservation specification

## Purpose and scope

This document is the maintained specification for the exact Operation name
`SeatReservation`. Authenticated callers use the existing asynchronous intake
and query interface to create tenant-owned Seat Events, read and list Event details,
reserve quantities, confirm holds, and inspect availability. TigerBeetle supplies
balance enforcement and pending-transfer expiry.

Creation configures 1–31 Seat Classes together. Reservation holds a positive
quantity in exactly one class; confirmation posts that hold's full quantity.
An availability check reports every configured class. The verified PASETO
subject determines Operation Tenant and Event ownership. There is no finer
customer or reservation ownership boundary within an authorized Event/class.

The specification excludes assigned seats, payments, pricing, customer UI,
cancellation/refunds, capacity edits, partial confirmation, and requests spanning
multiple classes for reservation or confirmation. It also excludes restricting
raw TigerBeetle access or isolating its cluster. The
[native processor boundary](TIGER_BEETLE_PROCESSOR.md#framework-boundary) has no
tenant-scoped native resource authorization; the seat path's ownership and
configured-capacity guarantees assume other native writers do not alter its
accounts or supply.

The [glossary](../GLOSSARY.md#seat-reservation-language) owns vocabulary, and the
[processor contract](TIGER_BEETLE_PROCESSOR.md) owns shared native execution and
Processor Message behavior. Existing [ADRs](adr/) retain architectural rationale,
including [Event identities](adr/0004-seat-event-identities.md),
[selected counters](adr/0006-selectable-ledger-counters.md), and
[completion consistency](adr/0007-seat-completion-consistency.md). The
[deployment guide](DEPLOY_AWS_LAMBDA_WITH_SAM.md) owns resource configuration,
permissions, builds/packages, utilities, deployment modes, setup, cleanup, and
execution procedures. Current seat requirements are maintained here without
depending on local planning tickets.

## Guarantees and limits

- [Reservations](#reservation-workflow) succeed or fail for the whole requested
  quantity. Native bounds arbitrate concurrent requests, and classes retain
  independent supply. An [availability observation](#availability-workflow)
  promises no later reservation outcome.
- [Admission](#rejection-workflow) authorizes the Event before revealing readiness
  or class existence. Missing and foreign Events are indistinguishable. Complete
  schema and size admission precedes allocation, Event writes, and native work.
- [Creation](#event-creation-workflow) saves the winning identities before
  dispatch and finalizes Event readiness/failure with its Operation Result in
  one DynamoDB transaction. Account creation and funding remain separate native
  phases. Uncertain initialization stays `creating`; failed Events stay failed.
- The first valid persisted terminal Result is immutable across competing
  attempts. A terminal Result does not establish exactly-once native effects.
  Reservation and confirmation retries reuse their transfer ID. Native replay
  retains the original hold timeout, and delayed success can identify an expired hold.
- Intake writes before queue publication, and recovery from a write/send gap
  depends on a matching caller retry. Recovery is bounded by Operation retention
  and deletion; the existing 24-hour TTL remains. No durable per-Operation plan,
  reservation ownership store, outbox, background reconciliation, durable
  quarantine, automatic diagnostic replay, or retry-exhaustion DLQ is provided.
- Event and counter identities outlive disposable Operations. Counter gaps are
  permitted; uncertain allocations cannot be inferred from later reads.
  [Allocation](#global-ledger-allocator) excludes reset, recycling, automatic
  repair, loss/rollback recovery, restore reconciliation, and exhaustion
  migration. Broader resilience and monitoring/repair systems are outside this
  contract.

## Implementation boundaries

The [Seat Reservation JSON Schema](../schemas/seat-reservation.schema.json)
defines the public `Body` and `Result` referenced by the
[Operations OpenAPI source](../schemas/operations.openapi.json).
The root `x-schema-version` field identifies the document release.
[Schema release policy](API_GATEWAY.md#public-http-contract)

The [Processor Message codec](../src/processor_message.zig) validates the SQS
envelope, enforces serialized byte limits, and rejects duplicate decoded keys.
Seat processors read the Operation's Internal ULID as `message.internal_ulid` (`u128`).
An omitted JSON key decodes to zero, and outgoing messages omit the key for zero.
Seat submission forwards the value to native execution and to direct completion,
including on rejection. Seat account, reservation, and transfer identities follow
their command-specific rules.
The Seat Reservation processors validate delivery-specific Body and Context
shapes and relationships such as sale-window ordering, grant scope, and
whether completion evidence matches Context.

The pure [seat domain module](../src/seat_reservation.zig) defines typed commands,
Context, public Results, native input serialization, and pre-effect size admission.
It performs no AWS transport, queue publication, or native calls. The
[shared persistence module](../src/seat_reservation_persistence.zig) owns
authoritative Event reads and listing, absent-only insertion and saved-winner resolution,
atomic creation finalization, and coherent pair readback. Shared
[Operation persistence](../src/operation_persistence.zig) constructs guarded
Operation updates; seat completion orchestrates Operation-only writes and winner
readback. The host `events` utility uses the domain and Event persistence modules.
The independent [ledger counter](../src/ledger_counter.zig) and host
`ledger-counter` utility initialize and inspect selected Ledger Counters and
allocate ledger values from them.
The [submission](../src/seat_reservation_processor.zig) and
[completion](../src/seat_reservation_completion_processor.zig) handlers implement
local Event reads and rejections, native Event creation, reservations, confirmations,
and availability observations through authenticated intake and query. Native client
access and its callback thread remain in TigerBeetle Processor. These boundaries use the existing
small effect adapters and shared SQS sender without a generic workflow framework.

## Structured outcome logs

Intake, Seat Reservation submission/completion and TigerBeetle execution/completion
emit synchronous JSON records through [the shared emitter](../src/outcome_log.zig).
Each record has `schema_version: 1`, `level`, `component`, `stage`, `outcome`,
`lambda_request_id`, `operation_id`, `sqs_message_id`, recognized `command`,
`reason`, `failure_code` and `result_type`. Unavailable metadata is null. Intake
also records final `http_status`. The buffer is fixed at 8 KiB; serialization or
observer failure drops the record without changing processing or acknowledgement.
Invocation metadata is passed through adapters rather than kept in mutable global
context. New records contain metadata only: no Body, Context, tenant, tokens,
queue URLs or account projections. Seat ERROR records can include a raw preview for
decoded messages with null Processor Grants.

Each SQS processor logs `SentTimestamp` as `sqs_sent_ms` and
`ApproximateFirstReceiveTimestamp` as `sqs_first_received_ms` alongside
`sqs_message_id` and `lambda_request_id`. Both timestamps are Unix milliseconds
for the current queue. Missing or nonpositive values appear as null. Messages in
one batch share a Lambda request ID and carry their own queue timestamps.

There is one final summary per request or SQS message. Submission emits
`dispatched` after native publication or successful Event details publication and
`rejected` after local-failure publication. Event details publication uses stage
`local_success_publish` and Result type `SUCCESS`.
For local publication, Submission waits for a confirmed entry before reporting
either outcome. A failed entry in a valid response gets `retry` with `EntryFailed`.
An uncertain response gives each submitted source `retry` with `UncertainPublication`.
A deadline stop uses `batch_deadline` and `BatchDeadline`. The record summary retains
the original SQS and Operation IDs even when a later record triggers the send.
An already terminal creation Event uses `dispatched` at stage `event_terminal`
with reason `EventAlreadyTerminal`, without sending more native work. Otherwise,
`retry` identifies the failed stage and safe internal error name. Local rejection
records retain the public `failure_code` separately from that internal `reason`.
Unusable or inconsistent messages emit `acknowledged_invalid` at ERROR. Completion
emits `finalized` after a successful write or `winner_observed` after authoritative
readback. Its Result type and failure code describe the durable winner, even when
the incoming proposal differs. Operating failures are ERROR, admission rejections
are WARN, and successful processing and expected conditional conflicts are INFO.

AWS detail records capture safe service code, HTTP status and request ID before
SDK diagnostic release; transport errors have a separate `transport_error` field.
Service messages and response bodies are omitted. Expected DynamoDB conditional
failures are INFO; other AWS failures are ERROR.

Seat Submission identifies the SDK call in `service_operation` and its purpose in `stage`.

| Stage | Service operation | When the call runs |
| --- | --- | --- |
| `event_read` | `DynamoDB.GetItem` | Initial creation lookup, authoritative insert readback or admission lookup on a cache miss |
| `event_insert` | `DynamoDB.PutItem` | Conditional insertion of a `creating` Event |
| `events_query` | `DynamoDB.Query` | Each page of a `get_events` listing |
| `native_publish` | `SQS.SendMessage` | Dispatch of admitted native work |

The shared SQS sender labels individual publishes with `SQS.SendMessage` and reports
`SQS.SendMessageBatch` once per [batch call](TIGER_BEETLE_PROCESSOR.md#shared-sqs-batch-transport).
The batch record summarizes the call across Operations. It omits individual message
IDs, message bodies and the queue URL.

Seat Completion labels its Event and winner reads with `DynamoDB.GetItem`, conditional writes with
`DynamoDB.UpdateItem`, and creation writes and readbacks with
`DynamoDB.TransactWriteItems` and `DynamoDB.TransactGetItems`.

These calls emit one ERROR detail per failed transport attempt. It records the
mapped SDK error in `transport_error`, the underlying error in `transport_cause`,
the failing `transport_phase` (`connect`, `send`, `receive_headers` or
`receive_body`), the one-based `transport_attempt`, and the monotonic
`transport_elapsed_ms` for that attempt. `transport_connection_reused` is
true for a pooled connection, false for a fresh one and null when unknown.
`transport_connection_idle_ms` measures observed pool time before reuse.
The SDK needs observations on both release and checkout. A reused connection
can have a null idle age after an unobserved ledger counter call.
On a failed send, `transport_connection_marked_closing` reports whether the
SDK marked the socket for closure before cleanup. Either field can be null
when unavailable. `transport_effective_max_attempts` includes the initial
attempt. Seat Submission and Completion configure one attempt per SDK call.
Both set `max_connection_idle_ms = 60_000`. Before each direct request the SDK
retires connections idle for at least 60 seconds. A peer can still close a
younger connection, so a failed call can still require SQS redelivery.
Parsed headers supply `service_http_status` and `service_request_id` when available.

After any transport failure the SDK emits one `transport_outcome` detail with
the same `sdk_invocation_id` as the failed attempts. `transport_attempts` counts
all attempts, including retries triggered by HTTP responses. `transport_failures`
counts failed transport attempts. `transport_result` records the final HTTP
result before service decoding (`success`, `service_error` or `transport_error`).
Calls with only HTTP responses omit transport diagnostics. Details share the
Operation, Lambda request and SQS message IDs of the final summary.

For `create_event`, a failed initial read stops processing before allocation.
A lost insert response leaves the write uncertain. Submission reads the Event
again with a separate SDK invocation ID and dispatches only from the saved
configuration if it is still `creating`. A clean readback emits no transport
detail. A transport failure on either read or on publication yields `retry`
and returns the source message ID in `batchItemFailures`. An incomplete response
can leave delivery uncertain even with HTTP 200.

See the deployment guide for
[rollout and manual acceptance](DEPLOY_AWS_LAMBDA_WITH_SAM.md#outcome-log-rollout-and-manual-acceptance)
and [investigation queries](DEPLOY_AWS_LAMBDA_WITH_SAM.md#investigate-structured-outcomes).

## Processing metrics

The Seat Reservation section of the Operations dashboard compares first queue
publishes, new durable Results, and reserve and confirm rejection reasons. Intake
counts each successful seat publish, including a matching retry that sends
another message. Seat Completion counts a Result when it observes a successful
new write. It also sums the quantity in newly finalized successful
`reserve_seats` Results as `SeatsInFinalizedReservations`. The sum measures
seats in successful reserve Results during the selected period. Confirmations
are counted as Results. Replays and authoritative winner readbacks are reported
as `winner_observed` in the shared processing metrics.

Seat Submission formats a positive SQS `SentTimestamp` from the runtime's `sent_ms`
as decimal text in the `seat_origin_sent_ms` String attribute on local completions
and native work. Missing, zero and negative values omit the attribute.
Each local entry carries its own timestamp. Count outbound batch requests with
`sqs_batch.requests` and confirmed messages with `sqs_batch.accepted`. A mixed
response can confirm several messages in one call. An uncertain response confirms
zero. TigerBeetle Execution reports its own inbound record count as `SqsBatchMessages`.
TigerBeetle Execution relays valid timing text on native completions.
When Seat Completion observes a successful new write, it measures milliseconds
from that delivery's first enqueue. Each new Result with a valid origin supplies one
`QueueToResultMs` observation, even if several entries shared a publication call.
Missing, malformed or future custom origin values increment the missing-timing count. Only String attributes, including
custom String types, supply timing. Processing and acknowledgment proceed
independently of metric delivery. See the [dashboard and triage guide](DEPLOY_AWS_LAMBDA_WITH_SAM.md#monitor-operations).

## Rejection workflow

When configured with `SeatReservationQueue`, intake routes the exact name
`SeatReservation` through its existing name-based mechanism. It persists a
`SUBMITTED` Operation with the verified PASETO subject as tenant, then publishes
the original Body, null Context, and verified Processor Grants or null. SAM configures this seat route alongside
the existing native route.

Submission rejects incoming Result Queue overrides and non-null incoming Context.
A null `processor_grants`
value uses standard seat admission. A non-null value must contain exactly the
case-sensitive `SeatReservation` key. Its value must contain exactly `commands`
and `event_id`. The Event ID is a canonical UUID string. The array contains one
to three entries, each exactly `get_event`, `check_seats`, or `reserve_seats`.
Order is irrelevant, and repeated entries count toward the limit.

```json
{
  "processor_grants": {
    "SeatReservation": {
      "commands": ["get_event", "check_seats", "reserve_seats"],
      "event_id": "00000000-0000-0000-0000-000000000002"
    }
  }
}
```

Submission validates the entire grant after parsing the Body and before looking
up the Event. The Body command must appear in `commands`, and the Body Event ID
must match `event_id`. Seat admission uses the verified tenant for Event
ownership and checks readiness and seat class where the command requires them.
Native dispatch and local completion messages carry null Processor Grants.

Whole-request schema and size admission precedes any allocation, Event write or
native dispatch. Invalid requests produce `invalid_request`, including requests
with a malformed grant or a command or Event ID outside the grant. Missing and
foreign Events both produce `event_unavailable`. Only owned Events disclose
`event_not_ready`, `event_failed` or, when ready, `outside_sale_window` and
`unknown_class`. Transient reads remain retryable.

A local failure goes only to the configured `SeatReservationCompletionQueue`:

```json
{
  "operation_id": "00000000-0000-0000-0000-000000000001",
  "tenant": "theatre",
  "processor_grants": null,
  "body": { "code": "event_not_ready" },
  "context": {
    "command": "reserve_seats",
    "event_id": "00000000-0000-0000-0000-000000000002",
    "class": "general",
    "quantity": 2
  }
}
```

The original input becomes arbitrary Context, including invalid scalar or null
input. It must fit the shared 4 KiB Context bound. An internal message whose input
cannot be carried within that bound is diagnosed as unusable. No local rejection
allocates a ledger, writes an Event or dispatches native work. Admitted creation,
availability checks, reservations and confirmations dispatch native work as described below.

Completion rejects Result Queue overrides. Local completion accepts an unambiguous
admission-failure Body containing exactly `code`. Native three-list and mixed
Bodies do not become local failures. Local completion preserves the admission code without
decoding Context as a command or reading the Event again. Thus a delayed
`event_not_ready` remains that failure even after the Event becomes ready.

Operation-only finalization guards UUID, tenant, exact name `SeatReservation`,
`SUBMITTED` state and absent Result, with normal timestamps and 24-hour TTL and
without comparing the input hash. A conflict or uncertain write requires a
strongly consistent readback. Only a matching identity with a valid terminal seat
Result proves a winner. Validation accepts the exact Result shapes listed under
[Context, native inputs and Results](#context-native-inputs-and-results).
Invalid shapes follow inconsistent-message handling without rewriting the
stored Operation. A valid Result remains unchanged even when it differs from
the incoming rejection. Submitted readback and transient write/readback failures
remain retryable. Identity or stored-state inconsistencies are diagnosed.

### SQS delivery and retry

Each seat processor handles up to [ten SQS records](DEPLOY_AWS_LAMBDA_WITH_SAM.md#sqs-queue-settings-and-retention)
per delivery in the order received.
The Lambda runtime parses the entire delivery before effects. Invalid JSON,
a wrong event source or a malformed or overflowing system `SentTimestamp` fails
the invocation, even for a deferred record. The shared adapter asserts a nonempty
batch and nonempty message IDs throughout the delivery. Violations terminate the
process in Debug and ReleaseSafe. The limit applies before body decoding, so
rejected records still occupy a place and the tail is deferred. Within the limit, the processor handles records
in delivery order and continues after individual failures. Each started record has
its own scratch space, diagnostics, metrics and origin timestamp. The invocation
reuses AWS clients and the warm ready-Event cache. With one second or less remaining
before the Lambda deadline, the processor stops starting records to leave time for its response.

Submission groups local `get_event` and `get_events` successes and business rejections
for Seat Completion. Each entry keeps the original command as Context. Rejections
carry only the failure code in the Body. Submission flushes at ten entries, before
exceeding the byte budget and at delivery end, even for one remaining entry.
It also flushes before the first Query of a paginated listing and before admitted
native dispatch, including the initial creation read. Native work uses individual
`SendMessage` calls to Execution or Lookup.

Submission checks the one-second margin before every flush and before resuming work.
It acknowledges exactly the confirmed successes in a valid response. Failed entries,
including sender faults, retry. A missing, malformed or lost response leaves every
entry in that request eligible for redelivery. While time permits, Submission continues
with independent work after either kind of failure. When the margin expires, pending
entries and unstarted records retry alongside ordinary failures. Earlier confirmed
entries retain their acknowledgements. The next delivery can repeat a send whose
response was lost.

Completion acknowledges after durable finalization or validated winner readback.
A lost write response can resolve through readback. Authenticated query exposes
the code-only `FAILURE` Result only to the owning tenant. An earlier query can
still observe `SUBMITTED`.

Diagnosed unrecoverable inputs acknowledge without Event or Operation mutation.
Structured ERROR output includes stage, reason, SQS ID, available UUID/tenant,
original body length, `preview`, and `truncated` within 8 KiB. Grant-bearing messages
and decode failures use null `preview` and false `truncated`. Non-ASCII and control
bytes in available previews use visible byte escapes. Diagnostic
delivery does not determine acknowledgement and creates no public Result.

The response lists SQS message IDs for ordinary retries, unstarted records within
the limit, and deferred records in `batchItemFailures`, in delivery order.
An empty list acknowledges the whole batch. An invocation error, timeout or
response-encoding failure leaves the whole batch eligible for redelivery.
Conditional and transactional writes preserve the first valid terminal Result on replay.

SQS moves messages that exhaust three receives to the shared dead-letter queue.
They expire there at one day of age measured from the original enqueue. Exhaustion
does not reconcile Operations or native effects. An Operation can remain
`SUBMITTED` and committed native effects remain intact. See the
[queue settings and retention](DEPLOY_AWS_LAMBDA_WITH_SAM.md#sqs-queue-settings-and-retention).

The deployment guide owns [runtime configuration and permissions](DEPLOY_AWS_LAMBDA_WITH_SAM.md#4-understand-what-the-template-creates),
[host processor compilation](DEPLOY_AWS_LAMBDA_WITH_SAM.md#local-seat-processor-compilation),
and [native/deployed execution procedures](DEPLOY_AWS_LAMBDA_WITH_SAM.md#seat-workflow-evidence-and-deployed-scenarios).
The [consistency ADR](adr/0007-seat-completion-consistency.md) records the recovery decision.

## Event creation workflow

`create_event` uses its Operation UUID as Event ID and the verified tenant as owner.
After whole-command admission, submission first reads that Event. A missing Event
requires one allocation from the trusted configured physical counter table/ID
binding and fresh Capacity, Allocation and Availability account IDs. Native cluster
identity does not select the counter. Submission inserts all identities, ledger,
class totals, timeout, description, creation time, sale window and `creating`
state before sending native work. The processor assigns the creation timestamp
when preparing the first insertion. Concurrent insertions and lost insert
responses resolve to the saved winner. A losing candidate
never supplies dispatch identities. Allocation and insertion uncertainty may leave
gaps. Unresolved writes do not authorize dispatch.

The submission processor generates [TigerBeetle time-based IDs](https://docs.tigerbeetle.com/coding/data-modeling/#tigerbeetle-time-based-identifiers-recommended)
for new accounts. The high 48 bits hold Unix milliseconds and the low 80 bits
start with secure randomness. Each warm runtime increments its last ID until
the clock advances past that ID's timestamp, then draws fresh randomness.

Retries reconstruct the saved complete chains and exact fields. Account creation
orders Capacity (code 3, `credits_must_not_exceed_debits`), Allocation (code 2,
`debits_must_not_exceed_credits`), then Availability accounts (code 1,
`debits_must_not_exceed_credits`) in unsigned class-tag byte order. Aliases are
`capacity`, `allocation`, then the class tags. A separate linked funding chain
debits Capacity and credits each Availability account with its configured total,
code 1, no transfer flags, and alias `available-${tag}` in the same class order.
Each funding transfer reuses its Availability ID in the separate transfer namespace.
The native processor supplies linked flags within each complete family. Initialization
contains `N+2` accounts, `N` transfers and no lookups: `2N+2`, at most 64 commands.
Account creation and funding execute in separate native phases.

Submission sends to `TigerBeetleQueue` with `SeatReservationCompletionQueue` as
Result Queue. Context contains exactly the flat original creation request; the
native adapter preserves UUID, trusted tenant and Context and sends its three-list
Body to that completion queue. Completion validates Context against the saved Event,
then checks every family, count, position, alias and per-entry field. A successful
chain is all `created`, or first `exists` followed entirely by `linked_event_failed`
(including singleton `exists`). Account success requires complete funding evidence.
Rejected accounts require the complete deliberately skipped funding list. Generated
account conflicts and invalid server configuration are internal failures; they leave
both records unchanged. Funding `id_already_failed` with failed-link entries at all
other positions establishes permanent `operation_rejected`. Unknown, mixed,
late-exists, truncated, skipped-success or diagnostic evidence never establishes readiness.

Valid evidence finalizes both records through one `TransactWriteItems`: the Event
changes from `creating` to `ready` with a `SUCCESS` Result containing only `event_id`,
or to `failed` with a `FAILURE` Result containing only `code: operation_rejected`.
The Event condition covers its tenant/Event key and every saved configuration field,
including account IDs and the entire classes Map. The Operation condition covers
UUID, tenant, exact name `SeatReservation`, `SUBMITTED` and absent Result, without
checking its hash. Normal timestamps and 24-hour Operation TTL apply. No readiness
write occurs separately from the Result write.

After conflicts or lost transaction responses, one `TransactGetItems` reads the
coherent pair. Matching ready/success or failed/failure identifies the immutable
winner, even when incoming valid evidence proposes a different outcome. A matching
creating/submitted pair stays retryable with the same evidence. Missing records,
configuration or identity mismatches, and contradictory states are diagnosed without
mutation. Transient errors retain retry eligibility. Failed Events never restart
initialization; creating Events retain uncertainty until valid evidence completes
them. A failed Event requires a new creation Operation/Event. There is no repair
transition, separate-write fallback, outbox, or automatic recovery after Operation deletion.

## Reservation workflow

`reserve_seats` accepts exactly `command`, canonical `event_id`, scalar `class`
and positive u32 `quantity`. Submission authorizes the owning tenant and ready
Event before checking the sale window and disclosing class existence. Admission
requires `sale_starts_at <= now < sale_ends_at - timeout_seconds`, using the
submission processor's UTC clock. A window at most as long as the timeout admits
no reservations. An out-of-window request produces `outside_sale_window` before
publishing native work. The actual serializers admit the entire native Body,
flat Context, Result and envelope with maximum-width identifiers. Submission uses
the Operation's nonzero Internal ULID as the pending transfer ID. When `message.internal_ulid`
is zero, it derives the ID by taking the first 16 bytes of BLAKE3 over
`seat-reservation:legacy-transfer-id` followed by the 16 big-endian Operation UUID bytes.
The pending transfer debits the class's Availability Account and credits the
Event's Allocation Account for the full quantity, with code 2,
the saved ledger and timeout, and alias `reserve-${tag}`. The flat Context
carries that same ID as a UUID in `reservation_id`. The native processor need not echo it.

Completion requires the authorized ready Event, valid reserve Context, exactly
one transfer outcome with the expected alias and only `error_code`/`alias`, and
empty account-creation and lookup lists. `created` or matching `exists` proves
success. `exceeds_credits` produces `insufficient_seats`; `id_already_failed`
produces `operation_rejected`. Other statuses contradict the generated pending
command or configured accounts, or provide unknown/inconclusive evidence. Missing
or closed accounts, generated-ID conflicts, singleton `linked_event_failed`,
extra/truncated outcomes and malformed Context are diagnosed and acknowledged
without finalizing the Operation. Context alone proves no native effect.

Valid evidence finalizes only the matching Operation under the identity, state
and absent-Result guards, with authoritative winner readback after conflicts or
uncertainty. Success contains only `event_id`, `class`, integer `quantity` and
UUID `reservation_id`. Failure contains only `code`. Authenticated
query reveals the Result only to the owner. Later completions preserve the first
valid Result and its timestamps. Reservations never change Event state.

Admitted submission retries and native message replays reuse the same pending transfer ID.
A hold's timeout starts at native creation and follows native time.
The reservation cutoff leaves one configured timeout for confirmation before
the sale ends. Queue and completion delays can consume part or all of that time.
Cleanup may lag expiry. A delayed success can therefore name an already-expired
hold; it promises no remaining lifetime and contains no synthetic expiry timestamp.

## Confirmation workflow

An owned ready Event admits `confirm_seats` with its Event ID and the reservation
UUID in `reservation_id`. Admission requires `sale_starts_at <= now < sale_ends_at`, using
the submission processor's UTC clock. The final timeout interval is open for
confirmation. An out-of-window request produces `outside_sale_window` before
publishing native work. Submission sends exactly one `post_pending_transfer`
whose ID comes from the Operation as in the [reservation workflow](#reservation-workflow).
The processor decodes `reservation_id` to the original native transfer ID for `pending_id` and sets
alias `confirm`, amount 2^128−1, zero debit account ID, explicit nonzero Allocation
credit ID, the Event ledger, and code 2. TigerBeetle inherits the Availability
debit account from the pending transfer. There is no timeout. The maximum-u128
amount posts the entire held quantity, for any Seat Class of the authorized Event.
Context carries the command, Event ID, and reservation UUID along with the
posting transfer UUID in `confirmation_id`. Both commands return `invalid_request`
when the transfer ID is reserved by TigerBeetle. Confirmation also returns
`invalid_request` when its posting ID equals the pending transfer ID.

An admitted confirmation can finish after the sale ends. Completion rereads
the tenant-scoped ready Event and requires exactly one transfer
outcome with the matching alias and no account creations or lookups. `created`,
matching `exists` replay, and `pending_transfer_already_posted` establish the same
effective success. Explicit credit, ledger and code fields bind even an
already-posted reference to the authorized Event. A separate confirmation
Operation can use its own posting ID without posting the hold twice.

Success contains exactly `event_id` and `confirmation_id`. The confirmation UUID
identifies the posting transfer submitted by this attempt. Native evidence of an
already-posted hold reports the status alone, so that success carries this
attempt's submitted ID even though the earlier posting took effect. Native
`pending_transfer_expired` becomes code-only `reservation_expired`. Missing,
non-pending, or credit/ledger/code-mismatched references all become code-only
`invalid_reservation`, without disclosing which association failed. Already-voided
references and `id_already_failed` become `operation_rejected`; the original reason
for a consumed posting ID is not reconstructed.

Missing or closed configured accounts, generated-ID conflicts, invalid server
configuration, singleton `linked_event_failed`, malformed/truncated outcomes,
root diagnostics and unknown statuses are inconsistencies. They are diagnosed and
acknowledged without finalizing the Operation. This classification takes precedence
over the definite-rejection fallback.

Dispatch, native execution and publication uncertainty retain source retry
eligibility. Replaying constructed native work preserves every field, and
an admitted submission retry reuses the posting ID. Guarded Operation-only completion
preserves the first valid terminal Result, even if another valid completion
proposes a different success or failure. Confirmation never changes Event metadata.

## Availability workflow

`check_seats` accepts exactly `command` and `event_id`. A non-null grant must
include `check_seats` in `commands` and specify the requested `event_id`.
Submission reads the tenant-owned Event and authorizes readiness before native dispatch. Missing and
foreign Events both return `event_unavailable`; creating and failed Events return
`event_not_ready` and `event_failed` only to their owner. Callers cannot select a
subset. Submission looks up every configured Availability Account in unsigned
class-tag byte order, with each class tag as its alias. Submission sends the
three-list Body with only `lookup_accounts` populated to `TigerBeetleAccountLookupQueue`.
That mapping invokes the shared TigerBeetle processor with a zero-second batching
window and up to ten records per invocation. The Processor Message preserves the
original command as Context and uses `SeatReservationCompletionQueue` as its Result Queue.

Completion requires empty creation lists and exactly one found lookup per class,
in the same order. It checks every alias and all native account fields: the saved
account ID and ledger, code 1, `debits_must_not_exceed_credits`, zero user data,
reserved and pending credits, and a positive native creation timestamp. The
persisted `linked` flag is required on every class except the last, matching the
complete initialization chain; no other flags are permitted. Canonical
decimal strings preserve the native u128/u64 fields. Posted credits must equal
the configured total. Total is `credits_posted`; available is
`credits_posted - debits_posted - debits_pending`, using checked subtraction.
Missing, wrong or closed accounts, impossible balances, null placeholders,
diagnostics, incomplete evidence and extra entries are unrecoverable
inconsistencies. They acknowledge with a bounded diagnostic and leave both the
Event and Operation unchanged; no zero balances or partial Result are invented.

Valid evidence finalizes only the matching Operation, using the same guarded
identity/state/absent-Result update and authoritative valid-winner readback as
local rejection. Its `SUCCESS` payload contains exactly `event_id` and `classes`,
mapping every tag to integer `total` and `available` in class order. A delayed or
duplicate completion cannot replace the first valid saved observation. Checks
allocate no ledger or native identity and never change Event state.

Availability is an observation, not a hold or a reservation guarantee. Concurrent
reservations can change supply after a lookup. Native expiry cleanup can lag the
hold's deadline; a lookup may still subtract expired pending debits until cleanup
reclaims them. Completion and query can deliver an older observation later.

## Event details workflow

Submit a `SeatReservation` Operation with `command` set to `get_event` and the
canonical `event_id`. Poll `GET /operations/{id}` with the submitted Operation ID.
The verified Operation tenant supplies the tenant half of the lookup key.
Missing and foreign Events both return `event_unavailable`, including when the
grant matches the requested Event ID. A non-null grant must include `get_event`
in `commands` and specify the requested `event_id`.

The owning tenant can read `creating`, `ready`, and `failed` Events. A success
reports the Event ID, state, reservation timeout in seconds, description,
creation time, sale window, and configured capacity for every class. For example,
the Operation Result can be

```json
{
  "type": "SUCCESS",
  "payload": {
    "event_id": "00000000-0000-0000-0000-000000000001",
    "state": "ready",
    "timeout_seconds": 300,
    "description": "Matinée",
    "created_at": 1785542400,
    "sale_starts_at": 1788220800,
    "sale_ends_at": 1796083200,
    "classes": { "general": 100, "premium": 25 }
  }
}
```

Submission uses the tenant-scoped ready cache or a strongly consistent Event
read. It sends the bounded `SUCCESS` Result as the Body of a message to the
Seat Reservation completion queue, with the original command as Context. The
lookup performs no Event writes, ledger allocation, or native dispatch.
Use [`check_seats`](#availability-workflow) for live seat availability.

Completion validates the exact Result fields and the Event ID against Context,
then uses the guarded Operation-only update. Winner readback also accepts stored
Event details from before sale metadata was added. The first valid saved Result
preserves the observed state even if the Event changes before query or a
subsequent retry. A new Operation can observe a later state.

## Event listing workflow

Submit a `SeatReservation` Operation with `{"command":"get_events"}` and poll
`GET /operations/{id}`. The verified Operation tenant selects the Events.
The command requires an unscoped token with absent or null Processor Grants.

A successful Result has `type` set to `SUCCESS` and a `payload` with one `events`
array. Each entry contains the [public Event details](#event-details-workflow)
for a `creating`, `ready`, or `failed` Event. Events sort by numeric `ledger`
descending, with descending Event UUID for ties. The list contains the first
100 entries in that order, or the largest whole prefix that fits the 96 KiB
complete Result limit. A tenant with no Events receives an empty array. The
response has no continuation token.

Submission queries the tenant partition with strongly consistent reads. It
follows DynamoDB page keys internally because the table's sort key is the Event
UUID. Read cost grows with tenant history. A failed query, invalid returned data,
or insufficient time to fetch another page triggers retry without publishing a
partial list. The listing bypasses the ready-Event cache and performs no Event
writes or native work. Completion validates the list and saves the first valid
Result through the guarded Operation-only update.

## Commands

Every public Body is exactly one object with these required fields. There are no
optional fields, tenant overrides, routes, flags, ledger or native account IDs.

| `command` | Other required fields |
| --- | --- |
| `create_event` | `classes` (tag-to-capacity object), `timeout_seconds` (positive u32), `description` (1–512 UTF-8 bytes), `sale_starts_at` and `sale_ends_at` (Unix seconds) |
| `reserve_seats` | `event_id`: canonical UUID; `class`: one tag; `quantity`: positive u32 |
| `confirm_seats` | `event_id`: canonical UUID; `reservation_id`: canonical reservation UUID |
| `check_seats` | `event_id`: canonical UUID |
| `get_event` | `event_id`: canonical UUID |
| `get_events` | None |

Unknown or missing fields, wrong types, nulls and decoded duplicate keys are
errors. Reserve accepts one scalar class, never arrays or class Maps. Confirm
accepts no class. Create accepts 1–31 classes; check serializes every configured class.
Event timestamps are integer UTC Unix seconds in `0..9007199254740991`.
The sale start precedes the exclusive sale end.

Tags contain 1–54 decoded UTF-8 bytes. U+0000–U+001F and U+007F–U+009F, invalid
UTF-8, and the exact decoded names `capacity` and `allocation` are rejected.
Case, spaces, punctuation, combining marks and format characters are preserved.
Equality and ordering use unsigned decoded bytes without normalization. Equivalent
JSON escapes are the same key; composed and decomposed Unicode tags are distinct.

Capacities, quantities and timeout are integers in 1–4,294,967,295. Integral
spellings normalized to these values are accepted; remaining fractions, zero,
negative zero, strings, negatives and overflow are rejected. Supply is summed
with checked u64 arithmetic, at most 133,143,986,145.

UUIDs are lowercase, hyphenated strings and allow any version and variant bits.
Reservation and confirmation UUIDs encode the full 128-bit pending and posting
transfer IDs in hexadecimal, respectively. Both exclude the all-zero and all-f
values. Event UUIDs accept both values.
Native IDs use canonical ASCII decimal strings from 1 through 2^128−2, with no
leading zeros, signs, whitespace, exponent notation or numeric JSON form.

## Context, native inputs and Results

Context is the flat command object. Reserve adds `reservation_id` with the UUID
of that attempt's pending transfer. Confirm carries `reservation_id` from its
request and adds `confirmation_id` with the UUID of that attempt's posting transfer.
Completion accepts a stored decimal reservation ID in Reserve Context. For
Confirm Context that includes the posting UUID, the decoder also accepts the
former `pending_id` field for the reservation reference.
Creation uses its enclosing Operation UUID as the Event identity. These codecs
reject unknown and decoded duplicate keys.

The native input serializer emits all three family lists. Creation orders
Capacity, Allocation and Availability Accounts by tag bytes, then funds those
classes in the same order, without lookups. Funding reuses each Availability
Account ID as the transfer ID. Reserve serializes one pending transfer with the
Event's ledger/timeout and class quantity. Confirm serializes one full posting
with amount 2^128−1, zero debit for inheritance, explicit Allocation credit, ledger
and code 2, and no timeout. Linked flags belong to the native processor's list framing.
Check serializes all Availability lookups in class order. These are pure serializers;
they perform no native calls or ledger allocation.

Public Results contain the existing `type`/`payload` wrapper:

| Success | Exact payload fields |
| --- | --- |
| Create | `event_id` |
| Reserve | `event_id`, `class`, `quantity`, `reservation_id` |
| Confirm | `event_id`, `confirmation_id` (submitted posting transfer UUID) |
| Check | `event_id`, `classes` mapping every tag to `total` and `available` integers |
| Get Event | `event_id`, `state`, `timeout_seconds`, `description`, `created_at`, `sale_starts_at`, `sale_ends_at`, `classes` mapping every tag to its configured capacity |
| Get Events | `events` array of public Event details |

Completion accepts legacy reservation IDs in stored Results, including
confirmation Results that used the `reservation_id` field, when reading an
authoritative winner. Stored Event details may contain only `event_id`, `state`,
`timeout_seconds`, and `classes`, including within an Event list. Query returns
the saved Result as written.

Failure payloads contain only `code`: `invalid_request`, `event_unavailable`,
`unknown_class`, `event_not_ready`, `event_failed`, `outside_sale_window`, `insufficient_seats`,
`reservation_expired`, `invalid_reservation`, or `operation_rejected`.
Serializing a Result does not interpret or certify native execution evidence.

Native admission validates the complete command and measures its actual public Body,
Context, native input, compact shared envelope, complete public success Result,
and logical Event before external effects. Creation uses maximum-width synthetic
IDs and ledger for this proof, then discards them. Other commands need matching
tenant/Event identity; authorization precedes readiness and class disclosure.
Creating and failed Events reject these requests; only ready Events reach class
lookup. Persistence independently proves typed-item admission before insertion.

## Persistent Event contract

An Event has exactly these logical fields:

- `tenant`: the owning tenant, 1–64 UTF-8 bytes.
- `event_id`: canonical UUID, separate from the tenant key.
- `ledger`, `timeout_seconds`: positive u32 values.
- `description`: 1–512 UTF-8 bytes.
- `created_at`, `sale_starts_at`, `sale_ends_at`: integer UTC Unix seconds.
- `capacity_account_id`, `allocation_account_id`: native ID Strings.
- `state`: `creating`, `ready`, or `failed`.
- `classes`: 1–31 tags, each mapping exactly `total` and `tb_account_id`.

Account IDs are distinct within an Event. Classes retain sorted tag bytes and
positive u32 totals. DynamoDB uses separate String partition/sort keys `tenant`
and `event_id`. Ledger, timeout, class totals, and timestamps are Numbers.
Native IDs and description are Strings, and classes are nested Maps. There is
no Event TTL or history field.

Reads use strongly consistent tenant/Event keys and validate the complete stored
item, including returned identity. Missing and foreign Events return the same
`EventUnavailable` error. Unknown, missing, duplicate or wrongly typed attributes,
malformed IDs, invalid states, duplicate accounts, and invalid class Maps return
`InvalidItem`. Decoded Events own tenant, description and class storage in the
caller's arena.

Each warm seat submission and completion process owns a separate tenant/Event LRU
for validated `ready` metadata. The cache accounts for its object and its entire
single backing allocation within 1 MiB, including keys, values, alignment padding,
unused slot capacity, and list bookkeeping. Fixed slots reserve space for a
64-byte tenant, a 512-byte description and all 31 classes. Lookups compare the
complete tenant bytes and u128 Event ID. Hits promote the entry, and insertion into a full cache evicts the
least recently used entry. A slot that exceeds the available budget bypasses
caching. Allocation failure during process initialization is an operating error;
hits, insertion and eviction allocate no additional cache storage.

Cached tenant, description and class bytes belong to the process. They remain
until eviction or process teardown. This
relies on the immutable configuration of terminal ready Events. Authorization
still precedes readiness and class disclosure on hits. Absence, `creating`, and
`failed` states are never cached, so later admission observes initialization
transitions. Balances and availability observations are never cached: every check
still submits native account lookups. Creation and atomic finalization/readback
use authoritative reads independently of the cache.

Creation accepts only validated `creating` metadata and uses
`attribute_not_exists(#tenant) AND attribute_not_exists(#event_id)`. It never
replaces an existing item. A conflict or lost put response triggers a strongly
consistent read. Matching classes, timeout, description and sale window return
the saved winner, preserving its ledger, IDs, creation time and state.
Different configuration produces `EventConflict`. Missing readback
produces `InsertionUncertain`; failed or malformed readback produces an error.
No unresolved insertion returns a dispatchable candidate. Request Strings and
nested Maps remain owned by the request arena through the SDK call; service
error diagnostics remain internal and are released before returning.

## Global ledger allocator

A DynamoDB LedgerCounter table supports independent records, each with exactly
String partition key `counter_id` and Number `high_water`, an integer u32 from
1000 through 4,294,967,295. The physical table and selected ID define the binding.
IDs contain 1–128 ASCII bytes: the first is a letter or digit, and subsequent
bytes are letters, digits, `.`, `_`, or `-`. Equality is case-sensitive without
trimming or normalization. Invalid or explicitly empty IDs fail before effects;
only omitted selection defaults to `"global"`.

Tenants and deployments requiring one sequence use the same binding, including
those using different native clusters. Different IDs in one table and different
tables define independent sequences that may allocate equal numeric values.
`cluster_id` appears in neither counter storage, API nor allocation configuration.
Existing `"global"` records retain their high-water values. The partition-key
schema is unchanged; selection needs no table replacement or data conversion.

Explicit first-time `initialize` inserts 1000 absent-only. A conditional conflict
reads and validates the selected record without replacing it. `read` uses the
selected key with strong consistency. Every returned record must match the
requested ID. Setup and failures for one ID leave other IDs untouched. Neither
read nor allocation initializes a missing record. Missing or corrupt established
state requires operator investigation;
there is no automatic repair, reset, decrement, recycling or restore reconciliation.

`allocate` first validates the complete record, then conditionally increments its
number atomically with an exact-value, Number-type and range guard, requesting
`ALL_NEW`. The read protects against incrementing fractional or malformed storage;
it never supplies an allocated value. Only a validated returned update equal to
the guarded value plus one supplies a ledger. First allocation is 1001, and the
maximum u32 value is the final allocation. Up to four attempts retry only definite
conditional rejections from concurrent updates; exhaustion, persistent contention,
service rejection and response uncertainty are explicit errors.

The SDK uses one HTTP attempt per call and caps response bodies at 8 KiB.
Transport errors, server errors, missing/malformed update output and mismatched
updated values make allocation uncertain. No failed update triggers readback or
retry to infer its value. A later read reports only current state. Retrying a
fresh allocation may consume another value. Lost responses, manual allocations
and losing Event-creation races may leave permanent gaps.

The shared `initialize_selected`, `read_selected` and `allocate_selected` APIs
accept a `Binding` containing `table_name` and `id`; omitted `id` uses `"global"`.
Existing `initialize`, `read` and `allocate` calls retain that default.
`Counter.init` selects `LEDGER_COUNTER_ID` or `"global"`; `init_with_id` gives an
explicit ID precedence over environment configuration. Its `setup_selected`,
`read_selected` and `allocate_selected` methods override the retained ID for
one call. Invalid selected IDs fail before persistence effects.

`Counter` owns copies of both table and ID text; the AWS configuration outlives
its client. Request arrays, table/ID text and numeric expression values belong
to the caller's arena through serialization and the SDK call. Returned high-water
values are owned integers without borrowed response storage. The table can be
owned by a deployment or explicitly referenced; tooling performs no table
lifecycle actions. Counter data has no TTL, and only the owning deployment may
clean up its table. Deleting an owned table deletes every counter in it;
referenced tables and their counters remain the owner's responsibility.
Selecting another ID establishes another binding, rather than repairing or
resetting the existing sequence. The [deployment configuration contract](DEPLOY_AWS_LAMBDA_WITH_SAM.md#4-understand-what-the-template-creates)
defines trusted seat-runtime table/ID selection and SAM wiring.

## Size bounds and deterministic evidence

| Boundary | Bytes |
| --- | ---: |
| Public Body / compact Context | 4,096 each |
| Processor Body / complete Result | 98,304 each |
| Decoded Result Queue | 2,048 |
| Compact shared envelope | 115,328 |
| Logical Event JSON | 16,384 |
| Typed DynamoDB item JSON | 32,768 |

Compact sizing uses the same domain serializers as output. Typed-item sizing uses
the pinned SDK's actual uppercase `S`/`N`/`M` serializer. Oversized inputs are
rejected whole, without truncation or prefix admission. Raw command, Context and
metadata readers check their bounds before parsing, including whitespace.

Tests cover 31 escaped 54-byte tags, maximum u32 numbers, distinct 39-digit native
IDs, maximum UUIDs, 64-byte escaped tenants and 2,048-byte escaped routes. The
description and timestamps count toward the existing Body and Context limits.
Accepted metadata and public Results remain below the larger caps; those caps do not
require reducing the class ceiling. Constructible exact/one-byte-over fixtures
cover raw Body/Context/Event input and compact generic Body/Context, complete
Results and typed-item serialization. Artificial item-size fixtures isolate the
size gate and do not make extra Event attributes valid. Shared envelope tests
also cover raw exact/over bounds and separate SDK SQS and Lambda event escaping;
the existing native serializer tests prove the generic complete-Result bound.

## Verification requirements

Verification exercises real codecs, domain logic, persistence request builders,
and the composed authenticated intake → seat submission → native processing
adapter → seat completion → authenticated query workflow. Only external effects
are replaced in deterministic composition; stateful fakes retain external state
across simulated invocation restarts. Assertions cover emitted requests, durable
state, public Results, and source acknowledgements together. Focused boundary
tests cover malformed input, serializer limits, and memory ownership.

The separate `test-runtime` target runs both private seat handlers through the
real Lambda event loop against a loopback Runtime API. It verifies warm ready-Event
cache reuse, refreshed invocation metadata and request IDs in outcome logs,
publication and persistence retries, and malformed-SQS error reporting and recovery.
External effects remain mocked, and test-owned observations survive invocation arena
resets. The existing domain and composed tests remain socket-free.

| Area | Required scenarios |
| --- | --- |
| Admission and messages | All six schemas, decoded duplicates, normalized numbers, UTF-8/tag/ID limits, exact/over byte bounds and transport escaping; invalid input has no allocation, Event write or native dispatch; trusted tenant and explicit Context survive normal and diagnostic hops. |
| Ownership and cache | Missing/foreign equivalence; authorization before readiness/class disclosure, including cache hits; ready-only entries, full 1 MiB accounting, LRU eviction, oversized-entry bypass and request-arena independence; balances remain uncached. |
| Event details | Owner lookup in all states, exact public projection at maximum class count, no native effects, command and Event-scoped grant enforcement, malformed completion rejection, and immutable Result across retries and Event state changes. |
| Event listing | Tenant isolation and unscoped grants, empty Results, ledger and UUID order across DynamoDB pages, count and serialized byte bounds, retry without partial publication, and immutable completion. |
| Allocation and Event insertion | Independent and shared bindings, default/explicit selection, bounds/exhaustion, wrong returned IDs and backing-storage ownership; absent-only setup at 1000, first allocation 1001, explicit uncertainty and no guessed allocation; races resolve to saved Event identities and reconstruct intact initialization chains. |
| Accounting and observations | Initial funding and account bounds; concurrent all-or-nothing reservations and class independence; full confirmation from every class with inherited debit and effective already-posted success; tenant/Event/credit/ledger/code mismatches before and after posting; expiry without renewal, delayed success and conservative availability after expiry. |
| Completion and persistence | Exact native families/counts/positions/aliases/fields; invalid evidence creates no public Result; identity/state/absent-Result guards without hash comparison; immutable winners, delayed admission failures, atomic ready/success or failed/failure, coherent readback and contradictory pairs. |
| Uncertain effects and delivery | Cover failures before an effect and lost replies after a committed effect at intake write/send, allocation, insertion, dispatch, result publication and finalization. Exercise restarts, competing completions, readback errors and response-encoding failure. Both producers acknowledge confirmed successes and retry failed entries or every entry in a request with an uncertain reply. TigerBeetle Execution and Lookup stop publication across destinations after either kind of failure and retry unpublished work. Seat Submission continues independent work while the one-second response margin permits. Acknowledgements reflect publication, persistence or diagnosed unrecoverable input, independently of diagnostic delivery. |
| Utilities and deployment | Shared validation, bounded I/O, JSON stdout/sanitized stderr, credential-free help and selection precedence; guarded preservation of table/ID bindings, explicit setup and owner-scoped cleanup; deployment procedures follow the guide. |

These are verification obligations, not a record of executed passes. Injected
effects establish deterministic contracts; they do not certify service behavior.
Service-backed transaction evidence uses the pinned SDK and shared update/readback
builders against an isolated loopback DynamoDB service with dummy credentials and
no cloud fallback: commit, cancellation by either failed condition with neither
record changed, decoded diagnostics, coherent readback, immutable replay and the
failed-Event variant. Simulations and local execution do not establish AWS
transaction contention behavior.

Native evidence requires the authorized local TigerBeetle replica at
`127.0.0.1:3000`; fakes cannot establish its accounting, matching, replay or expiry
guarantees. Deployed evidence separately exercises real IAM, mappings, routing,
connectivity and service behavior on an explicitly authorized stack. Evidence
records identify the executed revision, service versions, covered scenarios and
limits; missing prerequisites and unexecuted layers remain gaps.

The [local-check guide](agents/local-checks.md#select-checks-by-affected-behavior)
owns focused and offline check commands. The deployment guide owns
[host utility procedures](DEPLOY_AWS_LAMBDA_WITH_SAM.md#seat-event-metadata-utility),
[counter procedures](DEPLOY_AWS_LAMBDA_WITH_SAM.md#global-ledger-counter-utility),
and [native/deployed execution procedures](DEPLOY_AWS_LAMBDA_WITH_SAM.md#seat-workflow-evidence-and-deployed-scenarios).
