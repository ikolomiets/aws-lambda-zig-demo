# Operation Execution

This context receives named operations and tracks their execution through completion.

## Language

**Operation**:
A globally identified unit of asynchronous work with a tenant, name, body, lifecycle state,
result, and stable hash. Operations are disposable and retained briefly after completion.
_Avoid_: Job, task

**Operation UUID**:
The system-guaranteed unique identifier that names an Operation and correlates its Completion,
independently of the Resource IDs in its Body.
_Avoid_: Resource ID, transfer ID

**Internal ULID**:
The server-assigned 128-bit unsigned identifier shared by all processors handling one Operation.
It stays stable across matching submission retries and has value zero when unassigned.
_Avoid_: Operation UUID, Resource ID

**Operation Tenant**:
Required server-owned UTF-8 metadata identifying the subject that requested and may read an
Operation; Lambda derives it only from the verified PASETO `sub` claim, while the host CLI accepts
it only as create-command metadata. It is part of idempotency identity and authorizes query reads
after the globally keyed DynamoDB lookup, but does not scope the partition key.
_Avoid_: Customer ID, partition key

**Tenant Resolution**:
The provider-specific rule by which the Operations framework determines the Operation Tenant
from verified claims about an external identity.
_Avoid_: Tenant selection

**Pending Sign-in**:
A client's attempt to authenticate through Operations, lasting until it completes,
is denied, or expires.

**Operation Body**:
The caller-supplied JSON value that contains an operation's input.
_Avoid_: Payload, parameters

**Operation Admission**:
The pre-effect decision that a valid Operation Body fits the fixed execution and complete-Result
bounds. A rejected Operation produces a terminal failure without submitting native work.
_Avoid_: Runtime truncation, partial admission

**Operation Result**:
The JSON value produced when an operation succeeds or fails.
A failure Result may accompany lasting effects of earlier work, and included lookup observations
describe resource state when read.
_Avoid_: Response, output body

**Operation State**:
The operation's current lifecycle position: submitted or completed.
_Avoid_: Status

**Lookup Observation**:
The presence or absence of a requested account and, when present, its values when read.
It describes observed account state, not state at an earlier creation or transfer.
_Avoid_: Write-time snapshot, reservation guarantee

**Terminal State**:
The completed state, after which an Operation has an immutable success or failure result.
_Avoid_: Success state, failure state

**Operation Hash**:
A stable fingerprint of an operation's tenant, name, and body used to identify the requested work.
_Avoid_: Body hash, checksum

**Resource ID**:
A native TigerBeetle account or transfer identifier whose stable, globally unique, deterministic
value the client supplies independently of the Operation UUID. Account and transfer IDs occupy
separate namespaces.
_Avoid_: Operation ID, Ledger ID

**Resource Alias**:
An optional caller-supplied label accompanying a Resource ID to help interpret command results.
It may be repeated within an Operation and reused or changed across Operations without determining
resource identity.
_Avoid_: Resource ID

**Linked Chain**:
One Operation's complete ordered group of account creations or transfer creations, whose new
records and balance effects succeed or fail together. Clients keep each creation Resource ID
bound to its original group, order, and creation fields across all creation attempts.
_Avoid_: Operation, batch

**Native Request**:
One TigerBeetle submission for a single command family. It may pack complete Linked Chains from
multiple Operations, but contains at most 8,189 native events and never splits or joins chains.
_Avoid_: SQS batch, Completion message

**Command-Family List**:
One Operation's ordered `create_accounts`, `create_transfers`, or `lookup_accounts` list. The two
creation lists are independent Linked Chains and all three lists execute in separate native phases.
_Avoid_: Execution group, cross-family batch

**Processor Message**:
A message that carries work between processors and correlates its Body, Context, Processor
Grants, and optional Result Queue with the Operation UUID and trusted Operation Tenant.
It includes the Internal ULID when available and omits Operation lifecycle metadata.
_Avoid_: Operation snapshot, Completion batch

**Processor Body**:
The JSON value a processor consumes or produces. One processor's output may be another's input.
_Avoid_: Operation Result, wrapped payload

**Processor Context**:
Information accompanying a Processor Body whose meaning belongs to the participating domain
processors. An intermediate processor may carry it forward without interpreting it.
_Avoid_: Operation Body, Operation Result, execution plan

**Processor Grants**:
Issuer-signed JSON metadata accompanying a submission to its selected processor.
_Avoid_: Processor Context, Operation Tenant

**Result Queue**:
An internal instruction identifying where the receiving processor should send its result. When absent,
the processor's default behavior applies. Each processor independently chooses the Result Queue for
its outgoing message; external Operation callers do not control it.
_Avoid_: Current message destination, public callback

**Completion Message**:
A Processor Message delivered to the final processor, which interprets its Body and determines the
Operation's terminal Result.
_Avoid_: Native Request, Operation Result, Completion batch

## Seat reservation language

**Seat Event**:
A tenant-owned offering with a configured number of seats in each Seat Class and a Reservation
Time Limit. It has a description, a creation time, and a Seat Sale Window. Only its owning
tenant may reserve, confirm, or check its seats.
_Avoid_: Operation, native event

**Seat Sale Window**:
The period when a ready Seat Event accepts confirmations, from the sale start up to the sale
end. New Seat Reservations close one Reservation Time Limit before the sale end.

**Reservation Time Limit**:
The duration a Seat Event sets for an unconfirmed Seat Reservation, measured from the creation
of the hold.

**Seat Class**:
A tagged category of interchangeable seats with positive configured capacity within one Seat Event,
such as general or premium.
_Avoid_: Assigned seat

**Seat Event State**:
The Seat Event's initialization condition: creating while initialization is incomplete or uncertain,
ready after all accounts and initial funding succeed, or failed after definitive initialization
failure. Failed events remain failed; only ready events admit reservations, confirmations,
and seat checks.
_Avoid_: Operation State, funding observation

**Seat Availability**:
The available seat count and configured capacity observed for each Seat Class when a Seat Event
is checked. A later request to reserve seats depends on the availability and sale conditions then
in force.
_Avoid_: Seat Reservation, reservation guarantee

**Capacity Account**:
The Seat Event's single source account for distributing its configured seat quantities to
Availability Accounts.
_Avoid_: Availability Account

**Availability Account**:
The account representing one Seat Class's configured supply and the seats reserved or confirmed
against that supply.
_Avoid_: Remaining-seat count

**Allocation Account**:
The Seat Event's single destination account for reserved and confirmed seat quantities across
its Seat Classes.
_Avoid_: Customer account

**Seat Reservation**:
A temporary hold on a positive quantity of seats in one Seat Class of one Seat Event. Reservation
Confirmation applies to the entire held quantity.
_Avoid_: Operation, individual pending transfer

**Reservation Confirmation**:
The final allocation of the full quantity held by a Seat Reservation in its original Seat Class.
Confirmed seats remain allocated beyond the Reservation Time Limit.

**Reservation Expiry**:
The end of an unconfirmed Seat Reservation when its Reservation Time Limit elapses. An expired
hold is ineligible for Reservation Confirmation, and its seats become available once the hold
is released.

**Ledger Counter**:
An independent bounded monotonic sequence of ledger values. Allocations may leave
gaps, and different Ledger Counters may contain equal numeric values.
_Avoid_: Globally unique ledger number

**Global Ledger Allocator**:
The Ledger Counter shared by participating tenants and deployments that require
one ledger sequence, independently of native cluster identity.
_Avoid_: Cluster counter, tenant ledger range

### Eventgoer visits

**Eventgoer**:
The participant role that explores Seat Events, checks Seat Availability, and decides whether to
reserve seats, confirm a Seat Reservation, or leave. An Eventgoer can make multiple Visits, and
multiple Eventgoers can act under the same Operation Tenant.
_Avoid_: Shopper, Operation Tenant

**Visit**:
A bounded period of activity for one Eventgoer, beginning with Event discovery or opening a known
Seat Event. It ends when the Eventgoer leaves, observes a Reservation Confirmation, or reaches an
outcome or limit that stops further decisions.
_Avoid_: Operation, session

**Visit Policy**:
The rules for choosing among eligible actions during a Visit, including limits on new decisions
and delays within and between Visits.

**Party Size**:
The number of seats an Eventgoer seeks together in one Visit. It stays the same when the Eventgoer
considers a different Seat Class.

**Availability Refresh**:
A new check of the selected Seat Event during the same Visit for an updated observation of
Seat Availability.
_Avoid_: Polling an existing Operation

**Reservation Abandonment**:
The outcome of a Visit that ends with an active Seat Reservation whose confirmation is no longer
being pursued. The unconfirmed hold remains subject to Reservation Expiry.
_Avoid_: Cancellation

**Shopper** and **Purchase** are prohibited in Seat Reservation language, including all grammatical
forms and derivatives such as *shop*, *shoppers*, *shopping*, *purchases*, *purchaser*, *purchased*,
and *purchasing*. Use **Eventgoer** for the actor and **Visit** for the period of activity. For the
action, use **browse Seat Events**, **check Seat Availability**, **refresh Seat Availability**,
**reserve seats**, or **confirm a Seat Reservation**, according to what occurs.
