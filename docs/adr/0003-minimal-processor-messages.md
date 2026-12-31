# Separate processor messages from persisted Operations

Processors exchange one `{operation_id, tenant, body, context, processor_grants, result_queue?}`
envelope per SQS message. The Operation UUID correlates the work and trusted tenant identifies the
authenticated requester. Context is an opaque JSON value owned by participating domain processors.
`internal_ulid` is a `u128` in both the Operation and the Processor Message. Intake copies the
value returned by persistence so matching retries carry the same Internal ULID. Processors forward
it on every outgoing message. The JSON uses a canonical uppercase ULID string for nonzero values
and omits the key for zero. An omitted key decodes to zero.
Processor Grants carry issuer-signed JSON from Intake to the selected processor. Context and grants are
required and use explicit null for absence. Native outputs preserve tenant and Context, including
on diagnostics. Seat submission and native execution emit null Processor Grants. Name, lifecycle,
timestamps and original-input hash remain at intake and persistence,
so execution is independent of an Operation snapshot and supports another processor's output.

Intake derives tenant from the verified PASETO subject, forwards the signed `processor_grants`
claim as typed JSON, and emits null Context. Tenant retains its 1–64-byte UTF-8 contract. Unknown
fields, duplicate decoded keys and invalid metadata are rejected. Intake owns the envelope metadata.
Operation identity and public Result schemas are independent of the grant.
Grant interpretation belongs to the selected processor. Seat submission applies
[command- and Event-scoped grants](../SEAT_RESERVATION.md#rejection-workflow) during admission.

Incoming `result_queue` overrides the processor's default result destination. Each processor
chooses its outgoing route independently; TigerBeetle currently omits it. Public intake exposes
no routing metadata. Queue producers and IAM remain the trusted internal boundary; the absence of
hash verification in a processor is deliberate, not an authentication mechanism being removed.

Native execution emits its result details directly as `body`. TigerBeetleCompletionProcessor
interprets those details and creates the existing tagged persisted Result. The executor retains
native chain classification needed for execution control, including transfer eligibility, but
no longer emits a terminal success/failure discriminator.

Intake Body remains limited to 4,096 bytes. Internal Bodies permit 98,304 compact JSON bytes so
results can become inputs. Context permits 4,096 compact JSON bytes and Processor Grants permit
512 compact JSON bytes. Decoded routes permit 2,048
bytes. The compact shared envelope is bounded at 115,328 bytes, with the same pre-parse raw-input
cap. Serializer checks include escaping; SQS request and Lambda event wrapping have separate
transport costs. TigerBeetle admits at most 64 commands. The complete persisted Result keeps its
98,304-byte bound; executor admission reserves room for the wrapper the final processor adds.

All four processors delegate SQS parsing and partial response encoding to the Lambda runtime.
The adapter asserts a nonempty delivery and nonempty message IDs before effects, including
IDs needed for deferred retries. A transport parse error fails the invocation. An assertion
failure terminates the process in Debug and ReleaseSafe builds.
Each processor decides which messages to acknowledge based on native batching,
publication, deadlines and persistence readback. The processing limit counts
delivered records in order before body decoding. Records beyond the limit are deferred.
The partial response combines ordinary retries and deferred records by original SQS
message ID in delivery order.

Each Operation output occupies one SQS message. TigerBeetle Execution and Lookup
publish determined outputs in source order, skipping unfinished work. Consecutive outputs
for one destination can share a synchronous request. The stopping point is the request
boundary across all destinations. Another request starts only after every entry succeeds.
A valid reply acknowledges each confirmed success, including successes after a failed
entry. An uncertain reply leaves the entire request retryable. Unpublished work retries
with the failed or uncertain entries. TigerBeetle Completion handles up to its configured
batch size and retries transient write failures by SQS message ID.

Seat Submission processes records in delivery order. Local Event reads and business
rejections share synchronous `SendMessageBatch` calls to Seat Completion. Submission
flushes pending messages before a paginated listing, before admitted native dispatch
(including Event creation), and at delivery end. Native dispatch uses individual
`SendMessage` calls to Execution or Lookup. Submission acknowledges confirmed entries,
retries each failed entry or the whole uncertain request by original SQS message ID,
and continues independent work while the response margin permits.

Seat Completion finalizes each Operation independently, using a transaction for Event
creation. The first valid terminal Result remains immutable under redelivery. These
delivery rules preserve retry eligibility without a durable execution journal or
publication outbox.

The codec accepts only the current envelope. The deployment guide describes
[SQS batch sizes and retention](../DEPLOY_AWS_LAMBDA_WITH_SAM.md#sqs-queue-settings-and-retention).
