# TigerBeetle processor design

This is the maintained design reference for the Body-driven `TigerBeetle` processor in
[src/tiger_beetle_processor.zig](../src/tiger_beetle_processor.zig). It specifies caller obligations,
validation, execution, Results and recovery. An Operation requests account creations, transfers,
account lookups, or any combination. Whole-Operation preflight prevents invalid input from causing
native effects; independent native creation chains and conditional Completion persistence support
redelivery under the operating assumptions below.

This document owns processor behavior and its rationale. [GLOSSARY.md](../GLOSSARY.md) owns domain
vocabulary; the [hash ADR](adr/0001-operation-json-hash-contract.md) and
[lifecycle ADR](adr/0002-two-state-operation-state.md) own cross-cutting decisions. The
[native wrapper reference](ZIG_WRAPPER_FOR_TIGERBEETLE.md) owns the C ABI, packaging and client
mechanics; the [deployment guide](DEPLOY_AWS_LAMBDA_WITH_SAM.md) owns AWS configuration and
operations. Maintain those boundaries when changing the processor.

The rules below are the accepted contract. The implementation lives in
[`tiger_beetle_processor.zig`](../src/tiger_beetle_processor.zig),
[`tiger_beetle_completion_processor.zig`](../src/tiger_beetle_completion_processor.zig), and the
shared [`processor_message.zig`](../src/processor_message.zig) codec. See
[repository validation commands](../AGENTS.md#build-and-validation) for local checks.

## Framework boundary

- Operations transition from `SUBMITTED` to `COMPLETED`, with immutable `SUCCESS` or `FAILURE`
  completion payloads. The globally scoped Operation UUID correlates Operations and Completions only.
- Operation Tenant is server-owned. Intake authentication and tenant-authorized query reads apply.
  The processor has no tenant-scoped native resource ownership or access policy.
- Intake and persistence use BLAKE3-256 over the compact normalized fixed-order tenant/name/Body
  envelope. Processor Messages carry trusted tenant, Context, and Processor Grants. The internal
  queue-producer boundary supplies this metadata. Intake and persistence own the hash, name,
  state, and timestamps.
- Public intake Bodies are capped at 4,096 bytes. Internal Processor Message Bodies are
  capped at 98,304 compact JSON bytes (96 KiB), independently of intake admission. Persisted
  Results have a 96 KiB complete-envelope limit. Compact Context permits 4,096 bytes, compact
  Processor Grants permit 512 bytes, and the complete compact envelope permits 115,328 bytes.
  The codec accepts up to 32 nested containers in each Body, Context, and Processor Grants value.
  Deeper values return the corresponding field size error. Raw input has the same envelope cap
  before JSON parsing. SQS request and Lambda event escaping are separate layers.
- Intake routes Operation name `TigerBeetle` through `TigerBeetleQueue`. Seat Submission sends
  admitted `check_seats` requests to `TigerBeetleAccountLookupQueue` and native work for
  `create_event`, `reserve_seats`, and `confirm_seats` to `TigerBeetleQueue`.
  [ADR 0011](adr/0011-dedicated-seat-availability-queue.md) records the routing decision.
- Both queues invoke the same processor with a shared `SQS_BATCH_SIZE` of 50 records.
  The execution mapping delivers up to 50 records with a one-second window.
  The processor executes up to that limit in delivery order. The lookup mapping delivers at most
  ten records with a zero-second batching window. Each execution mapping allows two concurrent
  invocations. See [SQS queue settings and retention](DEPLOY_AWS_LAMBDA_WITH_SAM.md#sqs-queue-settings-and-retention).
- Every internal SQS
  record contains `{operation_id, tenant, body, context, processor_grants}` and may include `result_queue`.
  The Zig field `message.internal_ulid` is a `u128`. On input the codec decodes a canonical
  26-character uppercase ULID string and uses zero if the JSON key is absent. On output the
  codec encodes nonzero values as strings and omits the JSON key for zero.
  UUIDs are canonical
  lowercase hyphenated strings. Tenant contains 1–64 decoded UTF-8 bytes, preserving its spelling
  without trimming or normalization. `body`, `context`, and `processor_grants` accept any JSON
  value. Context and Processor Grants use explicit null for absence. Unknown fields and duplicate decoded keys
  are rejected. A supplied route must be a nonempty UTF-8 string, at most 2,048 bytes, without
  control characters; omission, rather than null, selects default behavior.
- Intake derives tenant from the verified PASETO subject, forwards the signed grant value, and
  supplies null Context. The native processor preserves tenant and Context on outputs, including
  diagnostics, and emits null Processor Grants. Native resource admission uses the Body contract.
  Public Results contain only the final interpretation of Body.
- Incoming `result_queue` selects the destination of this processor's output, falling back to
  `COMPLETION_QUEUE_URL`. The processor independently chooses its outgoing route; TigerBeetle
  omits it. Public intake accepts no routing field. There is no chain orchestration here.

## Body schema

The Body is an object containing only `create_accounts`, `create_transfers` and `lookup_accounts`.
Each supplied value is an array of command objects. Omitted/empty lists are allowed, but the combined
command set must be nonempty. Preserve array order. Names are case-sensitive after JSON decoding;
reject unknown names, duplicate decoded names, explicit nulls and shorthand command forms.

Every command requires `id` and optionally accepts `alias`. Concrete IDs are canonical unsigned
ASCII decimal strings in the range 1 through 2^128−2. Account and transfer IDs occupy independent
cluster-wide namespaces. Reject a duplicate command ID within each individual list; allow repeated
references, equal numeric IDs across kinds, account creation plus lookup, and IDs shared across
Operations subject to the immutable creation-chain obligation.

Aliases are 1–64 decoded UTF-8 bytes, preserved without normalization or trimming. Repetition is
allowed within and across lists and Operations. Aliases never resolve references or define identity.

| Command | Required fields beyond id | Optional fields beyond alias | Native construction |
| --- | --- | --- | --- |
| Account creation | ledger, code, flags | None | Nonzero ledger/code; flags `[]`, either bound name, `history`, or `history` with one bound. |
| Immediate transfer | debit_account_id, credit_account_id, amount, ledger, code, flags | None | Flags `[]`; concrete account references; nonzero ledger/code; reject pending_id and timeout even zero. |
| Pending transfer | debit_account_id, credit_account_id, amount, ledger, code, flags, timeout | None | Flags `["pending"]`; concrete references; nonzero ledger/code; positive timeout; reject pending_id even zero. |
| Post-pending transfer | pending_id, amount, flags | debit_account_id, credit_account_id, ledger, code | Flags `["post_pending_transfer"]`; concrete pending ID; omitted optional fields default to native zero inheritance; reject timeout even zero. |
| Void-pending transfer | pending_id, amount, flags | debit_account_id, credit_account_id, ledger, code | Flags `["void_pending_transfer"]`; concrete pending ID; omitted optional fields default to native zero inheritance; reject timeout even zero. |
| Account lookup | None | None | Submit the concrete account ID. |

- ID/reference/amount strings use `0|[1-9][0-9]*`, with checked conversion and no floats, coercion,
  whitespace, signs, leading zeros, exponents or alternative radices. Amount admits the full u128
  range including zero and maximum. Post and void account references additionally admit zero inheritance.
- Ledger and timeout use unsigned JSON integers within u32; code uses u16. Flags are required arrays
  of canonical, case-sensitive names. Apply mode constraints from the table. Validate the normalized
  Zig JSON Body: numeric `1.0`/`1e0`
  may already be `1`; reject remaining fractions, negative zero, negatives and overflow. Add no
  raw-token parser, arbitrary-precision intake contract or u64 input field.
- Require explicit flags and amount. Pending timeout must be 1 through u32 maximum seconds.
  Resubmit its original interval on retry. Native creation time starts expiry; cleanup is best
  effort and need not occur at the exact expiry instant.
- Post amount zero posts zero; partial amount posts that amount and releases the remainder;
  maximum requests the full pending amount. Void always cancels the entire pending amount:
  zero is its native full-amount sentinel, while a nonzero amount is an expectation checked for
  exact equality by TigerBeetle. The maximum has no special void meaning. Omitted or
  explicit-zero post/void account/ledger/code
  fields inherit; supplied nonzero fields must match native state. Preserve these sentinels.
- Reject equal immediate/pending debit and credit IDs, resolution ID equal to pending ID, and equal
  nonzero post/void debit and credit IDs. Either or both resolution account references may be zero.
- Account input names are `debits_must_not_exceed_credits`, `credits_must_not_exceed_debits` and
  `history`; allow history with either bound but reject both bounds together. Transfer input names are
  `pending`, `post_pending_transfer` and `void_pending_transfer`; allow at most one mode. `[]` maps to
  native zero. Reject integer flags, unknown or duplicate names, caller `linked`, combined transfer
  modes, balancing, closing, imported, user-data input, timestamps, reserved fields and balance
  counters, including supplied zeros. Derive linked bits; zero processor-owned native fields.
  Post zero user data may inherit metadata from the pending transfer.
- Leave existence, ledger compatibility, balances, pending lifecycle, inheritance matching and
  other state-dependent checks to TigerBeetle. Add no local resource simulation, sibling dependency
  inference, prelookup or requirement that referenced resources appear in this Body.

## Validation precedence and admission

First apply bounded Processor Message decoding. Invalid envelopes, malformed or duplicate JSON,
invalid UUIDs/routes and oversized Bodies are acknowledged without native work or output. Do not
salvage an ID from a malformed envelope. Allocation failures retry.

For a valid envelope, invalid Body or admission produces diagnostic output without native work.
TigerBeetleCompletionProcessor interprets that diagnostic as FAILURE. Successful publication is
required before acknowledging its source record. Operating errors remain retryable.

Choose the first diagnostic in this order:

1. Body object type, then unknown root members in normalized member order.
2. Families in account-creation, transfer-creation, lookup order: array type then each element.
3. Element object type, then unknown members in normalized member order. Known vocabulary is the
   union of fields accepted by that family across modes.
4. Creation flags first; then id, alias, pending_id, debit_account_id, credit_account_id, amount,
   ledger, code, timeout. Lookup checks id then alias. At each applicable field check mode
   prohibition, required presence, type, grammar/UTF-8, then range/length.
5. Duplicate ID, then own/pending-ID equality, then forbidden debit/credit equality.
6. After full wire validation, empty command set, then command-count admission. A later wire error
   wins over exceeding the command cap; do not stop validation at command 65.

For a command diagnostic, emit preceding null placeholders in that family's list, one diagnostic at
its original position, and no suffix. The other lists are empty. Independently project a valid
optional alias; do not echo invalid values. All command diagnostics omit id and use their array
position for request correlation. Diagnostic fields are error_code
(null), optional alias, message, then optional field or member_index. Known field names identify
invalid/missing/forbidden fields; unknown members use their zero-based u32 member index. Field and
member_index are mutually exclusive. Non-object elements need neither.

Body-level errors have three empty lists and a body-level error containing message and optional
field/member_index, without code. Wrong Body type, empty command set and admission have message only;
wrong family type names the family; unknown root members use member_index. Emit exactly one error.
Messages are processor-owned, nonempty valid UTF-8 of at most 160 decoded bytes. Their wording is
human-readable, not an enum; do not interpolate arbitrary caller values or add processor_error,
JSON Pointer, command indexes or a second machine-readable error taxonomy.

Use one size-policy parameter: Result multiplier 24 times the 4,096-byte Body bound. Derive raw command
capacity as floor((98,304−93)/1,435)=68 and round down to a power of two: 64 total commands across all
families. Use checked arithmetic and compile-time assertions. The complete execution Result proof is
94 base bytes + 64 × 1,434 maximum entry bytes + 63 separators = 91,933 bytes. The found-account
flag array fits below the maximum entry bound. The proof includes maximum integer widths and
six-byte escaping for alias/message control bytes. The conservative preflight
prefix bound is 50,706 bytes; validate both proofs against the actual writer. Never use outcome-weighted
admission or truncate after effects. Overflow after proven admission is a programmer invariant failure.

## Execution phases and linked-chain replay

- Execute the entire invocation's account phase, then eligible transfer phase, then lookup phase.
  Within each family traverse admitted Operations in received order. This supplies no general
  cross-Operation ordering guarantee; clients must wait for dependent prerequisites themselves.
- Each nonempty creation list is one complete ordered Linked Chain, independent of the other
  family. Set linked on every member except the last; clear it for singleton chains. There is
  no cross-family or whole-Operation atomicity.
- Pack complete same-family lists into Native Requests of at most 8,189 events. Flush before
  adding a complete list that would overflow. Never split/join chains, submit empty packets,
  deduplicate cross-Operation lookup IDs, or carry packets across invocations.
- Before mutating any Operation from a reply, validate its entire count/layout/correlation.
  Creation count must equal submitted count; each chain must be all-created or have exactly
  one decisive non-created/non-linked-failed status and linked_event_failed everywhere else.
  Invalid layout anywhere invalidates the whole request, preserving only earlier request facts.
- All-created succeeds. Matching exists at the first member with linked_event_failed suffix
  establishes accepted replay, including singleton exists. Late-member exists, different-field
  conflicts and other decisive rejections do not establish replay success. Preserve raw statuses.
- Replay proof relies on a client obligation across all writers: every creation Resource ID belongs
  to the same complete ordered chain with identical original native inputs on every creation
  attempt. No member may move, disappear, be replaced or be retried alone. Resource IDs are stable,
  unique and deterministic independently of Operation UUID. Aliases can change in a new Operation;
  the same Operation preserves its Body/hash. References to existing resources are not creations.
- Add no global chain registry or violation detector. First-member existence does not itself encode
  chain history; incompatible caller histories can produce false success and are outside contract.
- Account rejection skips only that Operation's transfers; requested lookups still run. Transfer
  rejection also permits requested lookups. Ordinary business rejection does not stop neighbors.
- Any native request error or malformed reply stops all further native calls in that invocation.
  It supplies no new trustworthy outcomes. Preserve earlier facts; publish fully determined
  Operations and retry unfinished ones. Add no intra-invocation retries, salvage, compensation,
  replacement IDs or submission-provenance classification.

Lookup replies may be sparse and unordered. For an ID submitted n times across Operations, accept
zero returned copies (missing) or exactly n copies with identical Account fields (found). Unrequested
IDs, partial/excess multiplicity and field disagreement invalidate the whole reply before routing.
Sort bounded scratch submitted-position indexes and the completed reply by ID, then validate groups
and populate original positions in separate passes. Preserve input/native submission order and each
alias; compare fields rather than padding. Use bounded nonrecursive O(n log n) sorting, no hash table
or extra request. A request error never establishes account absence.

## Shared SQS batch transport

The [SQS sender](../src/sqs_queue.zig) accepts staged Processor Messages. Each
entry carries one complete escaped envelope. The producer supplies its delivery
position, resolved queue URL, destination message limit and optional original
send time. The producer owns eligibility, deadlines and the decision to continue.

`Batch.reserve` checks the URL, count, destination and timing cost before
offering a writable slice of the unused body buffer. The batch owns the exact
URL bytes and formats a positive timestamp in its own slot.
A positive timestamp adds the UTF-8 byte count of the configured
`ORIGIN_TIMESTAMP_ATTRIBUTE` name (19 for `seat_origin_sent_ms`), six bytes for
`String` and the decimal digit count. The default name applies to Seat Submission.
The executor relays the configured name. Missing or invalid timestamps cost zero.
The entire UTF-8 envelope counts, including JSON escapes. Both the entry and
the request allow exactly 1,048,576 bytes. A lower destination limit applies
to each entry. Each reservation also respects the 115,328-byte envelope bound.

Keep the batch at a stable address. Finish its one outstanding reservation
before reserving again, sending, resetting or releasing the batch. Write compact
JSON through `processor_message.frame` or structured values through
`processor_message.encode_into` directly into `reservation.buffer`.

- On success, `reservation.commit(written_len)` counts the actual bytes.
  `added` allows another entry. `full` calls for a flush at ten entries or 1 MiB.
- On `WriteFailed`, `reservation.overflow()` discards the partial write.
  It returns `flush_first` when earlier entries restrict space and
  `MessageTooLarge` when the candidate exhausts its standalone allowance.
  Call `reservation.cancel()` for other encoding failures. Both paths preserve
  the committed prefix.
- A URL change, entry ceiling or insufficient room can also yield `flush_first`
  at reservation time. The producer checks its deadline and continuation policy,
  flushes the prefix if permitted and frames the same source again only if it
  can continue. A candidate that exceeds its standalone allowance fails once.

Each finishing operation ends writable access, including on error. The SDK
borrows the committed bytes at the producer's original address through the
synchronous call. Producer scratch can be reused after commit. Keep the source
inputs available until the producer resolves any flush and retry.

At end of input, flush any pending prefix. `Sender.send_batch` skips empty
input and issues one synchronous `AmazonSQS.SendMessageBatch` POST for one to ten
entries, using the warm SDK HTTP pool and configured retry options. SDK retries
can duplicate delivery after a lost reply. The sender consumes the prefix and
returns the source positions in submission order. An uncertain call accepts
zero entries for acknowledgement purposes. The sender performs no replay.

The pinned SDK defaults an absent `SenderFault` to false. The sender uses
the SDK batch input, JSON encoder, signing and HTTP transport and validates the
raw success response before releasing it. Omitted arrays are empty. Each ID
must occur exactly once across both arrays, in any order. Success requires a
nonempty message ID and a 32-digit hexadecimal `MD5OfMessageBody`. The sender
checks the digest format. A malformed digest invalidates the whole reply,
including any other successes. Failure requires a code and a boolean sender fault.
A valid HTTP 200 can thus acknowledge any subset, including zero. Service,
transport, allocation and protocol errors leave every submitted source uncertain.

### Storage and diagnostics

Before effects the producer reserves the smaller of 1 MiB and 115,328 bytes
times the processed record count capped at ten. The staging buffer lives off
the stack and is reused across synchronous calls. Ten fixed slots and one
2,048-byte URL buffer hold routing and entry data. The batch owns up to 256 bytes
for the configured timestamp key. The SDK wrapper reserves twice the Body bytes,
six times the URL bytes, 256 bytes per entry and 32 fixed bytes. For each entry
allow six additional bytes per key byte beyond the default length. The default
reservation allows 2,112,032 bytes at maximum sizes. Signing, HTTP and response decoding
use additional storage. For batch calls the sender limits the response body to 64 KiB or the
client's configured limit, whichever is smaller. An oversized reply produces
a protocol error before JSON decoding. The sender copies source positions,
fault flags and bounded codes before releasing call storage.

Each nonempty call emits one `SQS.SendMessageBatch` record at the publication
stage. Its `sqs_batch` fields report elapsed milliseconds, payload bytes, request
count, submitted and accepted entries, and up to ten failures by request index.
`requests` counts one logical call when the sender enters HTTP transport,
including a call that times out. Serialization, endpoint, credential or signing
failures emit a diagnostic with zero requests. SDK retries share one count.
Failures carry the sender fault flag and a code of up to 128 ASCII letters,
digits or underscores when safe. The outcome distinguishes acceptance, entry
failure and uncertainty. The reason identifies protocol, service, transport or
allocation errors. Logs omit envelopes, grants, queue URLs and service text.

## Result and Completion publication

The execution processor emits native result details directly as the outgoing `body`, without
`type` or `payload`. Its fields are `create_accounts`, `create_transfers`, `lookup_accounts`, and
`error` only for a Body-level diagnostic. The Operation UUID appears only as `operation_id` in
its enclosing Processor Message. Each output occupies its own SQS message.

TigerBeetleCompletionProcessor derives SUCCESS or FAILURE from these details and creates the
`{type,payload}` Result at the persistence boundary. A valid envelope with an invalid
TigerBeetle result body becomes a deterministic failure diagnostic. If wrapping a body would exceed
the persisted Result limit, it persists `ResultTooLarge` as the failure diagnostic. Admitted executor
outputs reserve sufficient room for the stored wrapper, so their details are preserved in full.

Complete execution lists contain one entry per original command, in original order; absent families
are empty. All command entries omit top-level id and correlate with requests by array position,
including creation results, skipped transfers, missing-account results, and validation diagnostics.
Serialize entry fields as error_code, optional alias, then message or account:

| Entry | error_code | Remaining content |
| --- | --- | --- |
| Submitted creation | Canonical native status name (JSON string) | Optional alias only; omit native creation timestamp/reserved. |
| Transfer deliberately skipped after account rejection | null | Required explanatory message. |
| Found account lookup | null | Full account object, no message. |
| Missing account lookup | null | Required explanatory message, no account. |

Serialize canonical lowercase status names from the pinned native boundary, including "created",
"exists" (account status 21 or transfer status 46), and "linked_event_failed". The `error_code`
field is a string or null; null means no per-command native status, not failure by itself.
Do not rewrite replay suffixes. If a native status has no name in the pinned definitions, serialize
"unknown" and log its family and numeric value. Name translation does not change native outcome
classification or introduce retries.

The account object includes the returned native id. Command results omit top-level requested IDs;
consumers read account.id for found accounts and use positional correlation for creation results and
errors. Serialize all native fields in this order: id, debits_pending, debits_posted, credits_pending,
credits_posted, user_data_128,
user_data_64, user_data_32, reserved, ledger, code, flags, timestamp. Encode u128/u64 as canonical
unsigned decimal strings and u32/u16 metadata as JSON integers. Serialize flags as a named array in
native bit order: `linked`, `debits_must_not_exceed_credits`, `credits_must_not_exceed_debits`,
`history`, `imported`, `closed`; emit `[]` for zero. Preserve creation-forbidden known flags and zero
metadata. An unknown native account bit emits the body-level `UnsupportedTigerBeetleAccountFlags`
failure Result and Completion; acknowledge the source only after publication succeeds. Timestamp is
native creation time, not read time.

SUCCESS requires every requested creation chain to succeed under the replay rule and every requested
lookup to be found. Any definite creation rejection or missing account gives FAILURE once all requested
work is determined. Retain found data and surviving earlier effects. Failure does not imply rollback,
unused transfer IDs or absence of earlier effects. Unfinished work has no terminal Result.

Execution and Lookup publish fully determined outputs, including diagnostics, in delivery
order. They skip unfinished work. Each input selects its own `result_queue` or the configured
Completion queue. Only consecutive eligible outputs with the same resolved URL share an
`SQS.SendMessageBatch` request. A, B, A therefore needs three requests. Each entry has its
own Operation UUID, Internal ULID, tenant, Body and Context, null Processor Grants and no
outgoing route. The sender owns the validated origin timestamp through the call.

A valid mixed response acknowledges every success by original delivery position. If entries
3 and 8 fail in the first ten, the executor acknowledges 9 and 10. Both failed entries and
all later unpublished sources retry. An uncertain response retries the entire request.
Only complete success allows another request, even for a different destination. A
framing error leaves a committed prefix eligible for a final flush. Its actual outcomes
determine the prefix retries. The failed source and unpublished suffix retry. The executor
makes no immediate retry. SDK retries still apply.

The [completion mapping](DEPLOY_AWS_LAMBDA_WITH_SAM.md#sqs-queue-settings-and-retention)
delivers one record per invocation. The processor finalizes it with a conditional completion
write. A transient failure retries that message.

The Lambda runtime parses the entire SQS delivery before native work, publication or
persistence. A parse error, including a malformed or overflowing system timestamp,
fails the invocation. The shared adapter asserts that the batch and every message ID
are nonempty, including IDs needed for deferred retries. Violations abort the process
in Debug and ReleaseSafe. Each handler takes up to the first `SQS_BATCH_SIZE` records
in delivery order, then decodes their bodies. Rejected Processor Messages still occupy a
place in that portion. Records beyond the limit are deferred before body decoding. The
partial response lists ordinary retries and deferred records by original SQS message ID in
delivery order.

## Structured outcome logs

The executor and completion processor use the shared, synchronous 8 KiB JSON
emitter described in the [seat reference](SEAT_RESERVATION.md#structured-outcome-logs).
Their component names are `tigerbeetle_executor` and `tigerbeetle_completion`.
Every record carries schema version, level, failed or completed stage, Lambda
request ID, available Operation UUID, SQS message ID, recognized seat command,
reason, failure code and Result type; unavailable metadata is null. The executor
logs metadata instead of the full incoming Body. Logging failure never changes
execution, persistence or acknowledgements.

Before entering native execution, every admitted source emits a correlated INFO
`started` record. A timeout can leave this record without a final summary. Bounded
`native_status_counts` details record family, numeric status and count independently
of publication. Native chain rejections are WARN. Admission diagnostics use safe
`diagnostic_code` values without logging caller fields, aliases or resource IDs.
The executor does not interpret terminal Results for logging.

Each processed source has one final summary with null `result_type`. A confirmed
entry logs `published`. A valid failed entry logs `EntryFailed`, an uncertain request logs
`UncertainPublication` for every submitted source, and later blocked outputs log
`BlockedByEarlierPublication`. A deadline stop logs `PublicationDeadline` for the pending
request. Envelope failures log the encoding error at `publication_encode`. Unfinished work
retains its native retry reason. Count requests and accepted messages from the shared
`sqs_batch` diagnostics independently of these summaries.
Invalid envelopes log `acknowledged_invalid` at ERROR without native execution or
a Result; allocation failures retry.

Completion logs INFO `finalized` with `SUCCESS` or `FAILURE` only after persistence
succeeds. A malformed native Body in a valid envelope follows the same failure
persistence path and records the interpretation reason. `OperationConflict` logs
INFO `acknowledged_conflict` with null Result type: no readback is performed and
no saved winner is claimed. Other persistence failures log ERROR `retry`.
Malformed envelopes acknowledge as ERROR `acknowledged_invalid` without a Result.
Invocation failures without identifiable records log ERROR with the failed stage.
AWS detail records capture safe code, status and request ID before diagnostic
release and distinguish transport errors and expected conditional conflicts.

Operational [rollout and acceptance](DEPLOY_AWS_LAMBDA_WITH_SAM.md#outcome-log-rollout-and-manual-acceptance)
and [correlation queries](DEPLOY_AWS_LAMBDA_WITH_SAM.md#investigate-structured-outcomes)
remain manual.

## Batch metrics

The executor emits two CloudWatch metrics in the `AwsLambdaZigDemo/Operations`
namespace with unit `Count` and the dimensions `StackName` and
`Component=tigerbeetle_executor`.

- `SqsBatchMessages` counts all delivered SQS records after parsing and
  before decoding Processor Messages. It includes deferred records, invalid Processor
  Messages, and redeliveries.
- `NativeBatchEvents` counts the input events in each attempted Native Request.
  It emits immediately before submission, including attempts that fail.
  `CommandFamily` is `create_accounts`, `create_transfers`, or
  `lookup_accounts`. Skipped commands and empty families add no samples.

Outbound request counts and accepted messages come from the sender's `sqs_batch`
summaries. Seat Completion measures `QueueToResultMs` per confirmed Operation
write using that message's `seat_origin_sent_ms` attribute. A conditional winner
read does not emit another finalization sample.

The metrics use the existing Embedded Metric Format log emitter. Emission
failures leave execution, publication, and acknowledgements unaffected.
See [Monitor Operations](DEPLOY_AWS_LAMBDA_WITH_SAM.md#monitor-operations)
for dashboard usage.

## Recovery and operating assumptions

Retain trustworthy outcomes only within the live invocation. Redelivery repeats validation and normal
execution from the original Body, with intact chains and unchanged IDs, amounts, inheritance sentinels
and pending timeout intervals. Native rejection reasons may change, including id_already_failed;
linked-failed members are not necessarily individually consumed. Never fabricate original reasons.

Requested lookups are fresh observations from the attempt whose valid Completion first persists.
Results may differ in statuses, values, presence or outcome across attempts and after ambiguous sends.
No earliest/latest observation, write-time snapshot or whole-Operation snapshot is promised. The first
successful SUBMITTED-to-COMPLETED persistence transition wins; duplicate message replay
cannot overwrite completed Results. Retry exhaustion never manufactures a terminal business failure.

The contract requires the framework to guarantee unique Operation identity and adequate retention
for pending expiry/retries, and to own exhaustion disposition and reporting. TTL is not processor
admission or cancellation.
Participating accounts must not be closed by any writer. Pending and cumulative posted totals,
including intermediate execution, remain small under the accepted operating assumption; unrestricted
u128-boundary recovery and special overflow-code deferral are not requirements. No numeric
admission cap is implied by the small-total operating assumption.
Expired pending creation may replay successfully without renewing a reservation; a first post or
void after expiry may reject, while replay can establish an already committed resolution.

## Interfaces and memory ownership

The processor owns validation, admission, packing, invocation sequencing,
reply classification/correlation, direct Result encoding and source dispositions. Use focused pure
helpers and explicit execution/publisher adapters; add no layer or package.

The native wrapper retains its private C boundary, record aliases and client/packet/callback lifetime.
Expose needed named flags/statuses from pinned definitions. Its three batch methods borrow caller-owned
output buffers with capacity for every input and return populated counts through ordinary Zig errors.
Creation returns exact counts; lookup returns at most input count. Allocate/shrink no result storage
on the request path. Callers free original allocations, not populated prefixes.

The batch interfaces are `Client.createAccounts(accounts, output)`,
`Client.createTransfers(transfers, output)` and `Client.lookupAccounts(ids, output)`, each returning
`Error!usize`. The execution adapter carries corresponding context-first callbacks. Creation output
contains native creation-result records; lookup output contains Accounts. The wrapper may return
zero for an empty input, but the processor never submits one.

One pointer-stable process-lived client serves one synchronous request at a time. Keep the processor
multithread-capable for the native callback. The callback copies ephemeral native bytes, signals
completion and never allocates or accesses Operation state. A method returns only after borrowed
memory is no longer native-owned, including immediate-submit-error paths. No overlapping call/deinit,
finite client wait timeout or cancellation mechanism is introduced.

Invocation-owned Completion fields, aliases, commands, outcomes and source dispositions remain alive
through Result publication and handler response construction. Allocate native input/output and
correlation storage before effects, bounded by admitted commands and packet capability. Reuse off-stack
storage for one 96 KiB Result and the shared batch. Frame directly in the reserved slice.
Commit the written length before reusing the Result. On writer overflow, release the
reservation and flush a constraining prefix. Keep the Result intact for one retry after
a successful flush with time remaining. Cancel other framing errors. A standalone size
failure stops framing. Copy validated native outcomes before reusing buffered replies.
Keep native request and response storage stable until the native call returns. The
synchronous publisher holds all committed bytes through response validation. Source
dispositions survive response construction. A response allocation failure after
effects can cause whole-invocation redelivery.

The shared `processor_message` codec scans already encoded Results for nesting depth, then copies
the Body bytes directly into the envelope with a bounded writer. Consumers parse structured values
and accommodate the full bound, JSON escaping, and outer framing. Review buffer sizes and stack
placement whenever the bound changes.

The executor sizes record observations and plan storage for the configured prefix,
and retry flags and failure response storage for the full delivery. At 50 records, 64 commands
per Operation permit 3,200 commands. Each family fits in one 8,189-event Native Request.
The mixed maximum makes three requests for 50 accounts, 50 transfers and 3,100 lookups.
Fifty small outputs to one queue take five requests. Fifty synthetic 115,328-byte
envelopes with 19-digit timing take six requests of 9, 9, 9, 9, 9 and 5. Fifty alternating
queues require 50 requests. The executor checks for more than one second remaining before
each flush, including a queue change, a size boundary and a final prefix. A request already
in flight can outlive the handler.

The executor decodes and validates one Processor Message at a time. A reusable arena
backed by the runtime allocator holds each JSON tree through admission. The invocation
arena retains typed plans, command or diagnostic aliases, tenant, result route and Context
through batch publication. Even a rejected Body can contain thousands of objects.
The decoder releases its storage before native execution starts.

The invocation arena holds plans, outcomes and native buffers. At 3,200 commands the three
arrays of 128-byte accounts, transfers and returned accounts occupy 1,228,800 bytes in total.
IDs add 51,200 bytes, plus statuses, positions, lookup targets and up to 50 chain ranges.
The executor allocates 98,304 Result bytes and a reusable off-stack envelope buffer of
`min(1,048,576, min(processed, 10) × 115,328)` bytes. One record reserves 115,328 bytes.
Duplicate validation reuses stack space for 9,830 ID and index pairs across records.

Host fixtures measure backing allocations for both arenas, including spare capacity and
50 retained envelopes. All three deliveries use five synchronous requests.

| 50-record fixture | Allocated bytes | Allocations | Test budget |
| --- | ---: | ---: | ---: |
| Mixed execution | 5,612,858 | 12 | 16 MiB |
| Full-width lookup | 15,736,998 | 13 | 24 MiB |
| 6,800 distinct lookups per rejected Body | 19,457,212 | 21 | 32 MiB |

These local measurements depend on the host allocator and exclude fixture
construction, the live SDK, native client and Lambda runtime. See the
[Execution rollout](DEPLOY_AWS_LAMBDA_WITH_SAM.md#execution-batch-rollout) for load checks.

Use assertions for programmer invariants, capacities, chain/range coverage, phase/callback lifetime and
serializer proofs. Handle malformed external replies, allocation/native/publication failures as errors.
Retain the repository's scoped dynamic invocation-allocation allowance and follow Tiger Style
without unrelated refactors.

## Test navigation

Deterministic test cases and handler-specific fakes are embedded beside the
implementation in `src/`. Both TigerBeetle handlers use the shared
`sqs_batch_event` builder in [runtime test support](../src/runtime_test_support.zig)
for socket-free and runtime tests, preserving source order and message IDs for
partial-batch assertions. The composed
test `authenticated pipeline retains Results through diagnostics duplicates and failed sends`
in [the processor source](../src/tiger_beetle_processor.zig) exercises authenticated
intake → native execution adapter → Completion → authenticated query. `FakeExecution`
supplies native replies and `FakePublisher` captures requests and individual envelopes.
The runtime suite uses the production sender against a loopback peer that reads
the full batch before dropping the reply. Redelivery exercises conditional writes and
authenticated queries. Seat tests replay the same native IDs and verify conditional
winner reads and one timing sample per confirmed write.

The pipeline’s `test_pipeline_submit`, `test_pipeline_query`, and `test_pipeline_redelivery`
helpers call `test_support.submit` in [intake](../src/intake_lambda.zig),
`test_support.invoke` in [Completion](../src/tiger_beetle_completion_processor.zig),
and `test_support.query` in [query](../src/query_lambda.zig).
`test_support.Store` in [persistence](../src/operation_persistence.zig) uses the
real item/request encoders for deterministic storage behavior. In
[build.zig](../build.zig), `tiger_beetle_processor_test_mod` wires those host
imports, including `lambda_test_mod`, `query_test_mod`,
`tiger_beetle_completion_processor_test_mod`, and `host_operation_persistence`.
The existing `zig build test-tigerbeetle-processor` target selects these tests;
`zig build test` also includes them.

`zig build test-runtime --system zig-pkg` separately exercises the real Lambda
event loop and private handlers against a fake Runtime API on loopback. Its
executor cases verify whole-invocation error reporting and recovery, and partial
acknowledgements after publication failure. Its Completion case verifies retry
after a transient persistence failure and acknowledgement after a successful
write. The same target covers intake and warm query invocations, including
runtime metadata refresh. These four handlers use `runtime_test_support.Fixture`
to own the fake Runtime API and test observation arena, clean up resources, and
check invocation metadata after the event loop runs. Native execution,
publication, and persistence fakes remain beside the tests for their respective
interfaces. External effects are mocked and cloud resource
initialization is bypassed. These socket-based tests require loopback permission
and are excluded from `zig build test`; see the
[runtime check guide](agents/local-checks.md#runtime-integration-checks).

Locate the test, helper callers, and host wiring by symbols before reading their
surrounding declarations:

```sh
rg -n 'authenticated pipeline|test_pipeline_|test_support\.(submit|invoke|query)|test_support.Store' src/tiger_beetle_processor.zig
rg -n 'pub const test_support' src/intake_lambda.zig src/query_lambda.zig src/tiger_beetle_completion_processor.zig src/operation_persistence.zig
rg -n 'tiger_beetle_processor_test_mod|test-tigerbeetle-processor' build.zig
```

Separate harnesses in `tests/` cover live integration
([tigerbeetle_integration.zig](../tests/tigerbeetle_integration.zig)), native ABI
([tigerbeetle_c_abi.zig](../tests/tigerbeetle_c_abi.zig)), and shell behavior
([deployment lifecycle](../tests/deploy_cleanup_lifecycle_test.sh),
[processor interface](../tests/processor_interface_test.sh), and
[isolated replica](../tests/tigerbeetle_isolated_test.sh)). Deployment/interface
shell tests mock external commands; the isolated-replica harness starts a local
TigerBeetle process. Live and ABI checks are separate from the aggregate local
suite. The [repository validation table](../AGENTS.md#build-and-validation)
owns target selection and prerequisites.

## Rationale and precise boundaries

Native IDs are cluster-wide within each resource kind, not tenant- or ledger-scoped. References
select their kind through the field name. Aliases are labels, so neither aliases nor native field
matching can establish client intent, ownership, or accidental ID reuse. The processor generates
no IDs, hashes no aliases, and maintains no allocation counter or registry.

Hash identity describes the original normalized requested work. Omitted arrays versus empty arrays,
and omitted post defaults versus explicit zeros, produce different hashes even when the native
commands coincide. Equivalent JSON escapes normalize before validation; numeric strings are never
trimmed or rewritten. Small-number normalization can lose original spelling or precision before
the processor sees the Body; this design adds no arbitrary-precision intake guarantee.

Mandatory positive pending timeout gives abandoned pending transfers an automatic expiry if callers
do not post or void them. A zero-amount transfer still requests a recorded native event.
Posting or voiding resolves a pending transfer once. Zero posting releases its reservation while
posting zero; zero voiding releases the reservation without posting. Partial posting releases the
unused remainder. State-dependent timeout overflow uses the
server-assigned timestamp and remains a native check.

The first-member replay proof is conditional: matching exists establishes that the first record
exists; the immutable-chain obligation means only the same complete chain could have created it;
linked atomicity then establishes that all members committed together. Native exists alone contains
no historical chain association. For example, creating A alone and then requesting [A, B] when B
is absent violates the obligation and can produce false application success. Referencing A is
allowed; enrolling it into an incompatible creation chain is not. Corrective work uses a new valid
chain with fresh creation IDs, while existing resources may be referenced normally.

Account rejection skips all transfers in that Operation even if they reference only pre-existing
accounts. Empty lists mean unrequested work, not skips. Native linked_event_failed can describe
rolled-back or unexecuted members of a submitted chain; it is distinct from a deliberate transfer
skip. Direct submission avoids a prelookup that could become stale and could not establish later
balance or pending-state validity. It accepts native failure consequences, including consumed IDs.
The invocation-wide native stop avoids continuing with a suspect client or unusable reply; ordinary
business rejection does not make that client suspect. A stalled uncancelable call can prevent even
ready Completions from publishing.

The full Account projection preserves returned fields that input deliberately forbids. Creation
result timestamp/reserved are intentionally omitted because those entries report statuses, while
lookup timestamp is account creation time in nanoseconds since Unix epoch, not observation time.
The history flag retains native balance history for an account; this processor does not expose a
history query.

Preflight null placeholders mean no execution result. They do not mean success; omitted suffixes and
empty neighboring lists in that diagnostic do not mean the corresponding commands were unrequested.
The public null-code/message shape alone need not prove that an Operation attempted no writes.

The live `zig build test-tigerbeetle` suite includes account flag, void balance, and linked replay
checks against an already running local cluster 0 replica at `127.0.0.1:3000`. It logs native calls,
uses fresh random nonreserved IDs on every run, and leaves created records in the replica. A call may
wait if the replica is unavailable. The optional isolated runner retains its separate ownership check.

The capacity proof reserves worst-case widths and escaping so admission is independent of native
outcomes. Maximum compact sizes are 467 bytes for a submitted creation entry, 1,036 for a found lookup,
1,434 for a skip/miss, 1,462 for a command diagnostic, and 564 for the full nested Account.
The preflight proof permits at most 9,830 preceding minimal ten-byte commands under the internal
96 KiB bound, each becoming `null,`: 94 + 9,830 × 5 + 1,462 = 50,706 bytes including the stored
wrapper. These conservative structural bounds remain below 96 KiB. Executable plans still admit
at most 64 commands; larger valid lists produce bounded admission diagnostics. The complete Result
bound applies both to sent bytes and compact parser-normalized bytes; outer Completion UUID/framing
counts separately. Native records are 128 bytes, lookup IDs
16 bytes, creation results 16 bytes and lookup results 128 bytes. A full native record buffer is
approximately 1 MiB, independently of the current much smaller invocation workspace.

## Body examples

These are separate illustrative Bodies, not a sequence to execute with reused IDs. Each is locally
admissible; native existence, balances and lifecycle still determine execution. Real callers must
allocate conforming Resource IDs independently of the enclosing Operation UUID.

Lookup only, with repeated labels at distinct positions:

```json
{"lookup_accounts":[{"id":"101","alias":"seat"},{"id":"102","alias":"seat"}]}
```

All families, with an immediate transfer between unrestricted accounts:

```json
{"create_accounts":[{"id":"101","ledger":1,"code":1,"flags":[]},{"id":"102","ledger":1,"code":1,"flags":[]}],"create_transfers":[{"id":"201","debit_account_id":"101","credit_account_id":"102","amount":"3","ledger":1,"code":1,"flags":[]}],"lookup_accounts":[{"id":"101","alias":"seat"},{"id":"102","alias":"seat"}]}
```

A debit-bound account and lookup:

```json
{"create_accounts":[{"id":"103","ledger":1,"code":1,"flags":["debits_must_not_exceed_credits"]}],"lookup_accounts":[{"id":"103"}]}
```

Expiring pending transfer referencing existing accounts:

```json
{"create_transfers":[{"id":"301","debit_account_id":"101","credit_account_id":"102","amount":"3","ledger":1,"code":1,"flags":["pending"],"timeout":60}]}
```

Full post using omitted inheritance fields (the maximum is a decimal string, not `"AMOUNT_MAX"`):

```json
{"create_transfers":[{"id":"302","pending_id":"301","amount":"340282366920938463463374607431768211455","flags":["post_pending_transfer"]}]}
```

Zero post with explicit inheritance sentinels:

```json
{"create_transfers":[{"id":"303","pending_id":"301","debit_account_id":"0","credit_account_id":"0","amount":"0","ledger":0,"code":0,"flags":["post_pending_transfer"]}]}
```

Full void using the zero amount sentinel and omitted inheritance fields (as an alternative to
posting pending transfer 301):

```json
{"create_transfers":[{"id":"304","pending_id":"301","amount":"0","flags":["void_pending_transfer"]}]}
```

History with a credit bound:

```json
{"create_accounts":[{"id":"104","ledger":1,"code":1,"flags":["credits_must_not_exceed_debits","history"]}]}
```

Rejected Body examples, each with a valid Processor Message envelope:

| Body | First diagnostic |
| --- | --- |
| `{}` | Payload error: no commands. |
| `{"lookup_accounts":{}}` | Payload error, field `lookup_accounts`. |
| `{"lookup_accounts":["101"]}` | Command 0: expected object; no ID or field/member. |
| `{"lookup_accounts":[{"id":"101"},{"id":"101"}]}` | Command 1, field `id`; one preceding null. |
| `{"lookup_accounts":[{"id":"01","alias":"main","unexpected":true}]}` | Command 0, member_index 2; no ID and retained alias. |
| `{"create_transfers":[{"id":"301","debit_account_id":"101","credit_account_id":"102","amount":"3","ledger":1,"code":1,"flags":["pending"]}]}` | Command 0, field `timeout`. |

Duplicate decoded JSON keys instead prevent generic envelope acceptance and produce no Completion.

## Result examples

Examples are compact processor output bodies unless explicitly labelled Completion. Values and timestamps
are illustrative observations, not live output or promised balances.

Accepted replay of an already committed immutable account chain and singleton transfer, for a
Body requesting no lookups; raw linked-failed suffixes remain visible:

```json
{"create_accounts":[{"error_code":"exists","alias":"pair"},{"error_code":"linked_event_failed","alias":"pair"}],"create_transfers":[{"error_code":"exists"}],"lookup_accounts":[]}
```

A missing lookup fails the Operation while preserving a found account and its full native fields:

```json
{"create_accounts":[],"create_transfers":[],"lookup_accounts":[{"error_code":null,"alias":"pair","message":"Account was not found."},{"error_code":null,"alias":"pair","account":{"id":"101","debits_pending":"0","debits_posted":"7","credits_pending":"0","credits_posted":"9","user_data_128":"123","user_data_64":"456","user_data_32":789,"reserved":0,"ledger":1,"code":1,"flags":["history"],"timestamp":"1790000000000000001"}}]}
```

For the unknown-member Body above, unknown-field precedence and independent projection give:

```json
{"create_accounts":[],"create_transfers":[],"lookup_accounts":[{"error_code":null,"alias":"main","message":"Unknown field.","member_index":2}]}
```

For the duplicate-ID Body above, no command executes and only the diagnostic prefix appears:

```json
{"create_accounts":[],"create_transfers":[],"lookup_accounts":[null,{"error_code":null,"message":"This ID repeats an earlier command's ID in the same list.","field":"id"}]}
```

For a non-array lookup family:

```json
{"create_accounts":[],"create_transfers":[],"lookup_accounts":[],"error":{"message":"Expected an array of commands.","field":"lookup_accounts"}}
```

The Processor Message carries the Operation UUID, tenant, Context, and Processor Grants
alongside the Body. The codec emits a nonzero `u128` Internal ULID as a JSON string.

```json
{"operation_id":"00112233-4455-6677-8899-aabbccddeeff","tenant":"demo-tenant","internal_ulid":"01ARZ3NDEKTSV4RRFFQ69G5FAV","context":null,"processor_grants":null,"body":{"create_accounts":[{"error_code":"created"}],"create_transfers":[],"lookup_accounts":[]}}
```

## Scope exclusions

The processor adds no resource-tenant authorization, ID-generation algorithm, durable recovery
journal, checkpoint, lease, saved observation, chain registry, dependency scheduler, proof lookup,
compensation, member salvage, third-party dependency or asynchronous timeout mechanism. Framework
identity allocation, retention, cancellation policy and exhaustion disposition remain external.

Unsupported creation features include balancing, closing, historical import, history queries,
caller-controlled linking, user-data input and non-expiring pending transfers. Closure by any participating
writer, incompatible/partially overlapping creation histories, and unrestricted numeric-boundary
account totals are excluded from the recovery guarantee. Such counterexamples do not imply
production detection or special overflow deferral behavior.

Deployment, AWS validation, topology/IAM/CORS/runtime/timeout/memory
changes and package refresh belong to separately authorized deployment work. Seat-reservation
business rules, UI and unrelated APIs are outside this processor reference.
