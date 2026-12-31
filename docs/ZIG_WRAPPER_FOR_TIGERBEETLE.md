# Zig Wrapper for TigerBeetle

The maintained [processor design](TIGER_BEETLE_PROCESSOR.md) owns Body validation, execution,
replay and public Results. This reference owns native ABI, client packaging and lifetime mechanics.

## Purpose

`src/tigerbeetle.zig` is the synchronous Zig boundary around the official TigerBeetle C client.
It exposes only the account and transfer operations needed by this application and keeps the C
client, batches, callbacks, and temporary result pointers private.

```text
application
    |
    | synchronous Zig calls
    v
src/tigerbeetle.zig
    |
    | translated C declarations
    v
tb_client.h + matching libtb_client.a
```

The wrapper is deliberately single-caller. For one `*Client`, only one request method may execute
at a time, and `destroy` may not overlap a request. It contains no client lock, active-request
counter, or concurrent-shutdown machinery.

## Build boundary

`build.zig.zon` pins TigerBeetle's official 0.18.2 Rust package as `tigerbeetle_client`. Zig
translates the C header and links the static archive for the target. The build uses the prebuilt C
assets directly and requires only the repository's Zig toolchain for this dependency. Application
code imports the Zig wrapper as `tigerbeetle`.
[TigerBeetle 0.18.2 release](https://github.com/tigerbeetle/tigerbeetle/releases/tag/0.18.2)

Zig strips the crate's outer directory when fetching it. These paths are relative to the fetched
package root.

```text
assets/tb_client.h
assets/lib/aarch64-macos/libtb_client.a
assets/lib/aarch64-linux-gnu.2.27/libtb_client.a
```

The macOS archive uses kqueue. The Linux archive uses epoll and targets glibc 2.27 or later.
Lambda links that archive into the ARM64 processor bootstrap and uses the Amazon Linux 2023
glibc 2.34 runtime. An ARM64 glibc Linux development host uses the same Linux archive.

`zig build --fetch` verifies and provisions the package using the content hash in
[`build.zig.zon`](../build.zig.zon). The published crate has SHA-256
`237ffcdd311c2a2f57272f974feb6d1d8619a04d7c241b310962799771db8db8`.
[Crate release checksum](https://index.crates.io/ti/ge/tigerbeetle)

## Public API

```zig
pub const Account = c.tb_account_t;
pub const Transfer = c.tb_transfer_t;
pub const CreateAccountResult = c.tb_create_account_result_t;
pub const CreateTransferResult = c.tb_create_transfer_result_t;

pub const Client = struct {
    pub fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        cluster_id: u128,
        addresses: []const u8,
    ) Error!*Client;

    pub fn destroy(client: *Client) void;

    pub fn createAccounts(
        client: *Client,
        accounts: []const Account,
        output: []CreateAccountResult,
    ) Error!usize;

    pub fn createTransfers(
        client: *Client,
        transfers: []const Transfer,
        output: []CreateTransferResult,
    ) Error!usize;

    pub fn lookupAccounts(
        client: *Client,
        ids: []const u128,
        output: []Account,
    ) Error!usize;
};
```

The allocator's backing state and the `std.Io` implementation must outlive the client.
Each call borrows input and output until return, including error returns. Output capacity must be
at least the input count (an asserted caller precondition). Creation returns exactly the input
count; lookup returns at most that count. No request allocates or shrinks result storage.
Callers free the original allocation, never the populated prefix:

```zig
const output = try allocator.alloc(tigerbeetle.Account, ids.len);
defer allocator.free(output);
const count = try client.lookupAccounts(ids, output);
const found = output[0..count];
```

`lookupAccounts` omits missing IDs. Match `Account.id` values rather than assuming positional
correspondence. Output outside the returned prefix is unspecified; capacity beyond the input count
is untouched. On error, ignore all output. Empty input returns zero without native submission.

Named account flags `linked`, `debits_must_not_exceed_credits`,
`credits_must_not_exceed_debits`, `history`, `imported`, and `closed`, and transfer flags `linked`,
`pending`, `post_pending_transfer`, and `void_pending_transfer` derive from the private pinned C
header and carry `account_` or `transfer_` prefixes. Each family's `created`, `exists`, and
`linked_event_failed` statuses are also exported with those prefixes. Raw status values are u32.
Singleton success helpers do not classify a linked chain.

## Error set

```zig
pub const Error = error{
    OutOfMemory,
    Unexpected,
    AddressInvalid,
    AddressLimitExceeded,
    SystemResources,
    NetworkSubsystem,
    ClientInvalid,
    ClientClosed,
    TooMuchData,
    ClientEvicted,
    ClientReleaseTooLow,
    ClientReleaseTooHigh,
    InvalidOperation,
    InvalidDataSize,
    MalformedResult,
};
```

The error layers remain distinct:

- `tb_client_init` statuses become initialization errors.
- `tb_client_submit` maps a closed handle to `ClientClosed` and an uninitialized handle
  to `ClientInvalid`.
- Batch statuses become client/session/transport errors.
- `MalformedResult` means the callback violated the wrapper's pointer, byte-size, or result-count
  bounds.
- `CreateAccountResult.status` and `CreateTransferResult.status` remain operation results; the
  wrapper does not translate them into Zig errors.

## Pinned client lifetime

TigerBeetle requires the address of `tb_client_t` to remain stable. `Client.create` therefore
heap-allocates the wrapper and returns `*Client`. It records both the wrapper and embedded C-client
addresses and asserts them before initialization returns, before submission, and during
deinitialization.

The wrapper encodes the cluster ID as 16 little-endian bytes before calling `tb_client_init`.
It checks the address length and batch byte length before conversion to the C API's `u32` fields.

## Pinned request lifetime

Each public operation borrows its caller's typed result buffer and creates one stack-local `Request`:

```zig
const Request = struct {
    io: std.Io,
    event: std.Io.Event = .unset,
    callback_finished: std.atomic.Value(bool) = .init(false),
    client_address: usize,
    result_buffer: []u8,
    result_alignment: usize,
    result_element_size: usize,
    result_size: usize = 0,
    callback_error: ?Error = null,
    batch: c.tb_batch_t,
    pinned_request_address: usize,
    pinned_batch_address: usize,
};
```

The wrapper submits the batch once the request reaches its final stack address. The request
stores its own address and the address of its batch. The native callback asserts both.
The request remains in scope until callback completion, so neither object moves while native code
can refer to it.

Empty inputs return zero before constructing or submitting a batch.

## Callback and `std.Io.Event`

TigerBeetle invokes the completion callback from its native client thread. The callback result
pointer is temporary and valid only until the callback returns, so the callback must finish the
copy before waking the caller.

The request uses a one-shot `std.Io.Event` and a final atomic release/acquire handshake.
The callback validates byte length, source alignment, nullable pointer and destination capacity,
then copies ephemeral bytes and sets the event. It does not allocate or access Operation state.
An event set before waiting remains set, so early completion cannot lose a wakeup.

`Event.set` can still be executing `futexWake` after the waiter observes the event. Therefore its
return is followed by a final release-store to `callback_finished`, the callback's last access to
request memory. The caller waits uncancelably for the event, then observes that final store with
an acquire-load before returning or reusing any memory. The short handshake spin has no timeout;
like native completion itself, it requires the callback thread to make progress.

No callback code touches the request after that store. The pinned native client relinquishes the
batch before invoking the callback and does not touch it afterward. Client destruction joins the
native thread. Calls and destruction remain serialized by the application owner.

An immediate `TB_CLIENT_CLOSED` or `TB_CLIENT_NOT_INITIALIZED` status leaves ownership of the
batch with the caller. The wrapper returns the error without waiting for a callback. Offline tests
exercise a closed native handle and verify output reuse after an injected submit error.

## Result validation and ownership

After completion ownership ends, the caller maps the batch status, returns any callback
validation error, and validates the populated count. Creation replies must contain exactly one
result per input; lookup counts may be zero through input count. Extra output capacity never
permits an oversized native reply. The returned count does not change allocation ownership.

The current native full batch is 8,189 events. The wrapper checks the ABI u32 byte bound and lets
the native client report its stricter `TB_BATCH_TOO_MUCH_DATA` status. Typed outputs preserve
alignment; malformed native byte lengths, nonzero-length null pointers and misaligned source
addresses return `MalformedResult` without unsafe typed pointer conversion.

## Single-caller and shutdown contract

A client should normally be long-lived, but calls on that client must be serialized by the owning
application:

```text
Client.create
    |
    v
request -> wait for callback -> consume/reuse output
    |
    v
next request -> wait for callback -> consume/reuse output
    |
    v
Client.destroy
```

The wrapper does not attempt to detect or coordinate concurrent callers. Violating the contract can
race borrowed storage and invalidates the documented lifetime guarantees. If a future
application needs concurrency, it must add an application-level owner or a separately designed
asynchronous facade rather than weakening this wrapper's contract.

TigerBeetle requests themselves have no client-side timeout: the native client retries until it
receives a reply or the client is shut down. `std.Io.Event.waitUncancelable` intentionally mirrors
that request lifetime.

## Lambda integration rule

The TigerBeetle processor owns one process-lived, pointer-stable client and retains
`.single_threaded = false` for native callbacks. The other Lambda threading settings are unchanged.
The execution adapter and its fake expose the same three borrowed batch methods.
Intake and persistence own the Operation Hash. The executor decodes each Processor Message
and validates its complete Body before admission. Typed plans reserve commands and outcomes.
The executor copies aliases into the invocation arena before reusing the decoder for the
next record.

Execution finishes the invocation's account phase before eligible transfers, then runs requested
lookups. Each nonempty creation list is an intact independent chain. The executor packs whole lists
to 8,189 events, validating the complete reply before copying any represented Operation's statuses.
All-created and first-member matching exists with linked-failed suffixes (including singleton exists)
are accepted; late-member exists and differing fields remain rejection. Account rejection skips only
that Operation's transfers. Raw native codes are always preserved.

Lookup input retains order and repeated IDs across Operations. Nonrecursive heapsort orders scratch
positions and completed replies by ID; each requested ID needs zero or exactly its requested count
of field-identical Accounts. Validation precedes routing into original positions and aliases. No
prelookup, deduplication, extra native request or bytewise padding comparison is used.

All typed workspace allocations finish before native effects, and batches reuse the same borrowed
buffers after results are copied. A request error or malformed reply stops subsequent native calls;
earlier facts survive and fully determined Operations remain publishable. An invocation
of up to 50 records admits at most 3,200 commands. Even if one family occupies all
50 × 64 slots, it fits in a single 8,189-event request. The executor needs at most
three native calls. The account, transfer and lookup reply buffers scale with admitted
commands. The processor allocates 96 KiB for one Result and up to 1 MiB for staged
Completion envelopes before native effects. It commits each framed message before
reusing Result scratch and reuses staging after each synchronous SQS batch call.

After execution finishes or stops, publication skips unfinished Operations and sends terminal
Results in received order. Fifty small messages for one destination take five requests.
Alternating destinations take 50. Each confirmed success clears its own source's retry.
A failed entry or uncertain request stops further requests across all queues. The retry
list includes failed entries, every source in an uncertain request and all unpublished work.
Redelivery rebuilds from the unchanged Body, with original chains, IDs, timeout intervals and
inheritance sentinels. It retains no observation or native progress journal. Fresh observations
and rejection reasons may differ; the first conditional Completion persistence wins. Unresolved
work never becomes an exhaustion FAILURE. Local host tests do not prove deployed acknowledgement,
DynamoDB atomicity, Lambda ARM64 runtime/timeout/memory, networking or framework retention.

## Offline tests

`src/tigerbeetle.zig` keeps its tests in the module so they can inspect private status-mapping
helpers and private `tigerbeetle_c` constants without exposing either in the public API. The suite
covers:

- zero and non-symmetric little-endian cluster IDs;
- every documented init, client, and batch status plus unknown-status fallbacks;
- empty inputs for all public operations;
- byte-for-byte result comparison and full-size batch handling using the submission fixture;
- completion before waiting;
- null, oversized, and element-misaligned callback results;
- exact creation counts, allocation failure, allocation-free reuse and original-allocation cleanup;
- delayed completion, immediate-submit-error ownership and source alignment; and
- stable client and embedded C-client addresses through native deinitialization.

Commands:

```sh
zig build test-tigerbeetle-wrapper
zig build test-tigerbeetle-c-abi
zig build test-tigerbeetle-c-abi-linux
zig build test-tigerbeetle-wrapper-linux
zig build test
```

`test-tigerbeetle-wrapper-linux` and `test-tigerbeetle-c-abi-linux` compile the tests for ARM64
glibc Linux using the Lambda archive. `zig build test` runs the wrapper suite and native C ABI
lifecycle test on the host without a live TigerBeetle cluster.

## Live integration tests

Run [`./start_tigerbeetle.sh`](../start_tigerbeetle.sh) in a separate terminal to start
`./tigerbeetle/tigerbeetle` in development mode with the existing `tigerbeetle/0_0.tigerbeetle`
database. The replica listens on all IPv4 interfaces (`0.0.0.0:3000`).
The script prints server output to the console and appends it to
`tigerbeetle/tigerbeetle.log`. Press Ctrl+C to stop the replica.

`tests/tigerbeetle_integration.zig` exercises the public wrapper against the existing development
cluster ID `0` at `127.0.0.1:3000`. Each test uses a fresh random ID namespace, so repeated runs
leave their records in the cluster without colliding with earlier test runs. The suite logs before
native calls; a call can wait if the replica is unavailable. Run it with:

```sh
zig build test-tigerbeetle
```

An optional isolated runner formats a unique temporary data file, starts its own replica, verifies
that its child owns the listener, and waits for all clients before stopping that replica and
deleting only its temporary directory. Its nondefault loopback port requires the runner's fixture
ownership marker; never set that marker for an arbitrary existing service:

```sh
bash tests/tigerbeetle_isolated_test.sh /absolute/path/to/verified/tigerbeetle <verified-server-sha256>
```

Verify the platform ZIP against the official release digest, then extract it and compute the
server binary's SHA-256 for the runner. The runner checks the binary checksum and requires version
`0.18.2+45b27ba`. It starts a development replica on loopback port 33171. Zig resolves the same
pinned client used by the main build.
[TigerBeetle 0.18.2 server downloads](https://github.com/tigerbeetle/tigerbeetle/releases/tag/0.18.2)

The suite uses fresh random ID namespaces with stable offsets within each test, ledger 7101 and its
own account pairs. No operator account is used. Baseline creation, singleton replay, sparse lookup, a posted
transfer, and missing-debit rejection verify exact statuses and balances. The execution-accounting
scenario creates its own credit account, posts 100 units and replays unchanged singleton requests.
Native requests have no client-side timeout. The live step is separate from `zig build test`.

The linked-account scenarios cover all three chain outcomes:

- A two-account chain sets `linked` only on the first event, returns `created` for both events, and
  stores both accounts.
- A valid linked account followed by a terminal account with ledger zero returns
  `linked_event_failed` and `ledger_must_not_be_zero` in request order. Neither account is stored.
- A final account with `linked` returns `linked_event_chain_open` and is not stored.

The linked-transfer scenarios use a dedicated debit and credit account so their balance assertions
are isolated from the baseline transfer:

- A two-transfer chain sets `linked` only on the first event, returns `created` for both events, and
  posts the sum of both amounts to the account pair.
- A valid linked transfer followed by a terminal transfer with a unique missing debit account
  returns `linked_event_failed` and `debit_account_not_found` in request order. A balance snapshot
  proves that all pending and posted counters remain unchanged.
- A final transfer with `linked` returns `linked_event_chain_open`. A second balance snapshot proves
  that it also leaves every balance counter unchanged.

Create results are dense for the release-package client and are matched to input events in request order.
Lookup responses still omit missing IDs, so every account lookup is matched by `Account.id`, never
by result position.

All creation histories keep their original IDs, fields and chain membership. Successful records
are immutable; regular development runs leave them in place, while the isolated runner disposes of
only its own temporary cluster rather than attempting record deletion.

## Sources of truth

- Generated C API in `assets/tb_client.h` from the pinned `tigerbeetle_client` package
- Client archive version and content hash in [`build.zig.zon`](../build.zig.zon)
- TigerBeetle request behavior: `docs/coding/requests.md` in the pinned TigerBeetle documentation
- Linked-event behavior: `docs/coding/linked-events.md` in the pinned TigerBeetle documentation
- Account creation: `docs/reference/requests/create_accounts.md` in the pinned documentation
- Transfer creation: `docs/reference/requests/create_transfers.md` in the pinned documentation
- Account lookup: `docs/reference/requests/lookup_accounts.md` in the pinned documentation
- Zig event memory ordering: `std.Io.Event` in the Zig 0.17 standard library
