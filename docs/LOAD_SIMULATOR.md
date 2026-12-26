# HTTP load simulator

The host-side Zig modules run HTTP workloads against a virtual clock or a
live origin. A participant waiting to poll or deciding what to do next
needs a record and a timer. It releases its HTTP slot between attempts, so
thousands of participants can share a small connection pool.

## Implementation status

The [HTTP module](../src/load_http.zig) and
[`PendingOperation`](../src/load_operation.zig) drive
[concurrent Seat Reservation Visits](#seat-reservation-scenario)
against shared virtual inventory or a prepared HTTPS origin. The
[host CLI](#run-settings-and-shutdown) runs configurable open and closed
workloads in either mode and offers [a redacted live plan](#live-plan).

### What is implemented today

| Component | Available behavior |
|---|---|
| [HTTP backend](#asynchronous-interface) | Run bounded GET and POST attempts with deadlines and cancellation using [scripted virtual time](#scripted-http) or [live HTTP](#live-http) with connection pooling and TLS verification. |
| [Random streams](#deterministic-random-behavior) | Reproduce participant choices, think times and jitter independently from a seed. |
| [Scheduler](#running-a-profile) | Drive open or closed workloads with timers, per-route rates and bursts, and [timed load profiles](#dynamic-load). |
| [Operations API lifecycle](#operations-api-lifecycle) | Submit, validate and poll an Operation at a fixed interval with optional jitter. Back off on transient failures and support bounded recovery after an uncertain POST. |
| [Seat Reservation Visit](../src/seat_simulator.zig) | Choose an allowlisted Seat Event, Party Size and Seat Class, then decide whether to refresh Seat Availability, reserve seats, confirm a Seat Reservation or leave. Use exact-request scripts or shared virtual inventory, with [query-first Reserve recovery](#reservation-specific-recovery-deadline). |
| [Seat simulator CLI](#run-settings-and-shutdown) | Run [phased open or closed workloads](#workload-profile) with preflight, warm-up, workload limits, GET-only drain, [progress](#progress-output) and [private run files](#private-run-files). Plan either mode offline. Scripted mode supports shared virtual inventory and [deterministic faults](#reproduce-a-lost-reserve-reply). |
| [Timings and counters](#built-in-timings-and-counters) | Track admission delay, HTTP latency, queue depth, slot use, completions and failures. |
| [Tests](#validation) | Exercise scripted Operation lifecycles and loopback HTTP and HTTPS. A virtual-time test drives 10,000 participants through seven slots with one GET each. |

### Remaining work

| Order | Component | Work remaining |
|---|---|---|
| 1 | [Statistical reporting](#proposed-experiment-report) | Produce per-Eventgoer summaries, histograms, percentiles, confirmation rates and business outcomes by command and Visit. |
| 2 | [Progressive polling](#compare-two-policies) | Vary the delay after healthy pending responses and compare query traffic, observation latency and confirmation rates against fixed polling. |
| 3 | [Integration and benchmarking](#proposed-experiments) | Exercise complete Visits at scale, calibrate against local HTTPS and measure live capacity for a stated host, request mix and rate. |

[Adaptive load control](#applying-the-profile) remains an optional experiment.

## Layered design

A Seat Reservation visit spans four layers. The eventgoer decides what to
do, a pending Operation tracks the Result, the scheduler decides when work
can run, and the HTTP backend executes one attempt at a time per slot.

```text
┌───────────────────────────────────────────────────────────┐
│                 Seat Reservation scenario                 │
│      Visits · Seat choices · Confirmation decisions       │
└─────────────────────────────┬─────────────────────────────┘
                              │
┌─────────────────────────────┴─────────────────────────────┐
│                 Operations API lifecycle                  │
│         Submission · Polling · Retries · Recovery         │
└─────────────────────────────┬─────────────────────────────┘
                              │
┌─────────────────────────────┴─────────────────────────────┐
│                  Generic load scheduler                   │
│     Participants · Timers · Load profiles · Dispatch      │
└─────────────────────────────┬─────────────────────────────┘
                              │
                      load_http.Backend
                              │
              ┌───────────────┴───────────────┐
┌─────────────┴─────────────┐   ┌─────────────┴─────────────┐
│     Scripted backend      │   │       Live backend        │
│       Virtual clock       │   │      std.Io.Threaded      │
│     Expected requests     │   │      std.http.Client      │
│    Simulated responses    │   │      Verified HTTPS       │
│   Deterministic delays    │   │     Connection reuse      │
└───────────────────────────┘   └─────────────┬─────────────┘
                                              │
                                              ▼
                                       Operations API
```

| Layer | Decision | State it owns |
|---|---|---|
| [Seat Reservation scenario](#seat-reservation-scenario) | Should the Eventgoer reserve, refresh, confirm or leave? | Visit phase, selected Event and Seat Class, quantity, typed command and any reservation ID. |
| [Pending Operation](#operations-api-lifecycle) | Should the client submit, poll, retry or stop? | Operation UUID, original submission, expected identity, deadlines and attempt counts. |
| [Scheduler](#scheduler) | Which participant can act now? | Participant IDs, timers, route queues, rate budgets and the mapping from HTTP handles to participants. |
| [HTTP backend](#asynchronous-interface) | How does this GET or POST finish? | Attempt slots, handles, transport timing and one completion per accepted handle. |

The scenario advances both the eventgoer and the pending Operation state
machines on the scheduler thread. It can exercise the same decisions with
[scripted replies](#scripted-http) or a
[live origin](#live-http). A different Operations API scenario can reuse
`PendingOperation` with its own commands and recovery policy. A direct HTTP
workload can use the scheduler and backend alone.

### Following a reservation through the layers

1. An eventgoer chooses `reserve_seats`. The scenario saves the typed command
   and creates a `PendingOperation` with the serialized submission.
2. `PendingOperation.advance()` requests a POST. The scenario returns that
   action to the scheduler, which waits for a route token and a free HTTP
   slot. The backend accepts the request and returns a handle.
3. The scheduler collects the HTTP completion and calls `scenario.step()`
   for the matching participant. The scenario passes the event to
   `PendingOperation`. A valid `SUBMITTED` view leads to a timer for the
   next GET. Other participants can use the slot during that wait.
4. When a GET returns `COMPLETED`, `PendingOperation` validates the Operation
   and returns its Result. On success, the scenario checks the Event, class
   and quantity, copies the `reservation_id` before the callback ends and
   lets the eventgoer decide whether to confirm.

## Participants, Operations and HTTP attempts

| Identifier | Identifies | Lifetime |
|---|---|---|
| Participant ID | The participant in the scheduler, an Eventgoer in the Seat Reservation scenario | Across decisions and Visits |
| Operation UUID | One logical API Operation | Across submission, retries and polling |
| HTTP handle | One HTTP attempt | Until its completion is collected |

For example, one reservation Operation might require one POST and three GETs.

```text
Eventgoer 42 (participant ID)
  │
  └── Reserve Operation UUID A
        │
        ├── HTTP handle 101    POST
        ├── HTTP handle 247    GET
        ├── HTTP handle 398    GET
        └── HTTP handle 512    GET
```

All four HTTP attempts concern the same Operation. The eventual
`reservation_id` is another identifier returned by the successful reservation
Result. The Eventgoer can spend 15 seconds deciding whether to confirm while
other participants use the slots. Confirmation starts a new Operation with
a fresh Operation UUID and the saved `reservation_id`.

## Asynchronous interface

The [`Backend`](../src/load_http.zig#L120) exposes these operations to its caller.

| Method | Purpose |
|---|---|
| [`prepare(url, options)`](../src/load_http.zig#L185) | Resolve and probe a live origin and optionally warm the connection pool. |
| `now()` | Obtain the current monotonic time in nanoseconds. |
| `trySubmit(request, deadline)` | Attempt to start one HTTP exchange. |
| `next(wake_at)` | Collect a completion or wait until the next scheduled event. |
| `close()` | Stop accepting requests and initiate cancellation. |

One simulation owner drives the backend and keeps it at a stable address.
Both `deadline` and `wake_at` are absolute times on the backend's clock.
On shutdown, call `close()`, drain every outstanding completion, then call
`deinit()`.

### Submitting a request

These excerpts illustrate direct use of the backend. The caller supplies a
thread-safe allocator, a long-lived `std.Io.Threaded` runtime, the URL and
headers, and manages the lifetime of the backend and buffers. Prepare a
hostname once, before the first submission or `Scheduler.run()`. A URL for
any route at the target origin works.

```zig
var backend = try http.Backend.network(
    allocator,
    32,
    &threaded,
);

try backend.prepare(operation_url, .{
    .warm_connections = 32,
    .connect_timeout_ns = 2 * std.time.ns_per_s,
    .refresh_ns = 60 * std.time.ns_per_s,
});

var response: [8192]u8 = undefined;

const admission = try backend.trySubmit(.{
    .attempt = .{
        .method = .GET,
        .url = operation_url,
        .headers = headers,
    },
    .response = &response,
}, backend.now() + 5 * std.time.ns_per_s);
```

The backend has capacity for 32 outstanding HTTP attempts. Preparation opens
32 idle connections without submitting an Operation. Prepare before computing
the first attempt deadline. On setup failure, the caller can retry preparation
or close and deinitialize the backend. A successful `trySubmit()`
call returns one of two admission outcomes.

```zig
switch (admission) {
    .accepted => |handle| {
        // Associate this handle with the simulated user and response buffer.
    },
    .busy => {
        // Keep this request ready for later admission.
    },
}
```

The caller can immediately continue processing other users. A busy result
leaves the request with the caller. Only an accepted request produces a
completion.

### Receiving a completion

A direct caller uses `next()` to wait for a completion or a timer.

```zig
if (try backend.next(next_wake)) |completion| {
    const handle = completion.handle;

    switch (completion.outcome) {
        .status => |status| {
            // Process the HTTP response for this handle.
        },
        .failure => |err| {
            // Process the transport failure for this handle.
        },
    }
} else {
    // Process scheduled timers.
}
```

A [`Completion`](../src/load_http.zig#L54) contains the unique request handle,
HTTP status or transport error, response body length, optional `Retry-After`
header and monotonic timestamps. It owns up to 64 bytes of raw `Retry-After`.
Longer values fail the attempt with `error.RetryAfterTooLong`.
Use `completion.application_latency_ns()` for a completed response.
It returns `null` for a transport failure.

The response bytes reside in the buffer supplied by the caller. For a
successful exchange, the caller reads `response[0..completion.length]`.
An HTTP completion tells the caller that one exchange ended. The Operation
itself may still be pending.

## Live HTTP

### Slot and buffer ownership

A [slot](../src/load_http.zig#L90) holds one request, its deadline, a
cancellation event and the eventual completion.

```text
free  ──admit──▶  running  ──finish or cancel and join──▶  ready  ──collect──▶  free
```

A finished attempt still occupies its slot. With two workers running and two
uncollected completions in a four-slot pool, `trySubmit()` returns `busy`.
This bounds the combined number of active requests and outstanding replies.

Keep the URL, headers and POST body immutable and the response buffer exclusive
until collection. The supervisor joins the worker even on cancellation, so a
timed-out reader cannot write into the next user's buffer. Cancellation and
teardown can take longer than the attempt budget.

### Workers and supervisors

The live backend uses a shared [Zig HTTP client][http] on `std.Io.Threaded`.
It sets the idle connection limit (`connection_pool.free_size`) to the slot
count. Slots bound active attempts separately.

1. [`supervise()`](../src/load_http.zig#L364) calls
   [`run()`](../src/load_http.zig#L385) to start an HTTP worker and wait for
   completion, deadline or cancellation.
2. [`exchange()`](../src/load_http.zig#L402) acquires a connection and
   rechecks cancellation and the deadline before sending. It calls
   [`read_response()`](../src/load_http.zig#L447) and timestamps the outcome
   before connection teardown.
3. After joining the worker, the supervisor compares the finish time with
   the earlier of shutdown and the attempt deadline. A reply must finish
   strictly before that cutoff. A slow join leaves an on-time response
   intact. The supervisor publishes the completion under a mutex and wakes
   the scheduler.

Budget up to one HTTP task and one supervisor per active slot. For example,
32 busy slots can require 64 concurrent tasks on native threads. Leave room
in `concurrent_limit` for background refresh and its temporary lookup or
probe task. Treat concurrency exhaustion as a generator failure.

### HTTP connection management

The live backend uses one long-lived `std.http.Client` and one
[prepared origin](../src/load_origin.zig). An origin consists of the scheme,
hostname and effective port. The path and query can vary between attempts.
An unprepared hostname returns `error.OriginNotPrepared`. A different origin
after preparation returns `error.OriginMismatch`. Both errors occur before
admission. Direct IPv4 URLs also work without preparation. Scripted runs
require no setup.

#### Before measurement

1. `Backend.network()` loads system trust roots. `prepare()` resolves the
   hostname and takes up to 16 distinct IPv4 or unscoped IPv6 addresses in
   resolver order.
2. It opens and closes a TCP stream to each candidate in turn. An unreachable
   address costs at most one probe timeout plus cancellation and cleanup.
   No probe sends HTTP bytes. If no address passes, setup fails with
   `error.NoReachableAddress`. DNS failures propagate to the caller.
3. Optional warm-up opens the requested number of connections, including
   verified TLS sessions for HTTPS. It holds them until the pool is ready,
   then releases them for reuse. A failed warm-up closes partial results.
   This warms the transport only. The first application request can still
   encounter a Lambda cold start.
4. `Scheduler.run()` starts the profile clock. Setup creates no request
   handles, consumes no route tokens and contributes no HTTP samples.

| Preparation option | Default | Effect |
|---|---:|---|
| `warm_connections` | 0 | Number of connections to establish up front, up to the backend capacity. |
| `connect_timeout_ns` | 2 seconds | Positive budget for each TCP probe and each warm connection. |
| `refresh_ns` | 60 seconds | Wait between discovery rounds. Zero disables periodic refresh. |

The setup timeout applies separately to each connection. System DNS can
block independently, especially on macOS. Cancellation joins outstanding
work before releasing its storage. The Seat Simulator's
[SIGINT deadline](#interrupting-a-run) also covers blocked setup.

#### During measurement

The client reuses idle connections first. On a pool miss it chooses a
reachable address in round-robin order. Only the numeric destination reaches
Zig's connection routine. This avoids the bundled library's
[multi-address scheduling stall](ZIG_0_16_HOSTNAME_CONNECT_STALL.md#source-level-mechanism)
even when there are no spare async workers. The original hostname remains
the pool key, HTTP authority, TLS server name and certificate identity.
New TLS connections refresh the verification time under a lock shared by
concurrent handshakes.

On a refused or unreachable connection, the backend temporarily excludes
that address for five seconds or until a successful refresh. It can try
each remaining eligible address once within the original attempt deadline.
A stalled connection can exhaust that deadline. Once HTTP transmission
starts, the transport never replays the request. A certificate failure
also ends the attempt.

Background refresh repeats DNS and TCP probes outside the request path.
It replaces the address list only when at least one probe succeeds. Existing
keep-alive connections remain reusable. During a DNS outage new dials can
continue using the last healthy list. Refresh probes consume sockets and
can appear in server connection counts. They send no HTTP requests.
Backend teardown cancels and joins the refresh task.

#### Response handling

The backend supports GET and POST, returns redirects to the caller, requests identity
encoding and rejects compressed bodies. It bounds body size by the supplied
buffer, detects truncated fixed-length responses and handles bodyless
`204` and `304` responses without waiting for bytes.

The backend skips interim responses within the attempt deadline and reports
the final status, body, and any `Retry-After` header. A `101 Switching Protocols`
response fails the exchange with `HttpProtocolUpgradeUnsupported` and closes
the connection.

### Why use bounded workers?

Explicit participant state lets the scheduler advance users serially and
test timers under virtual time. One threaded task per sleeping user would
tie native thread demand to the population. Cooperative fibers can simplify
sequential scripts, but the HTTP path still needs stack space and reliable
cancellation.

The 2026-12-10 source review of [SmoothTeam/zigroutines at `5ad858e`][runtime]
against [Zig 0.17.1](../.github/workflows/checks.yml) covers three constraints.
It supplies no compatibility or throughput measurements.

- **Stack space.** The [fiber stack][stack] is 2 KiB. Zig 0.17.1's
  [TLS handshake][tls] declares two [16 KiB buffers][size]. Keep TLS, HTTP
  parsing and JSON work on ordinary stacks.
- **Progress during stalls.** The [I/O adapter][adapter] replaces selected
  `std.Io.Threaded` hooks. Socket calls can still occupy a worker and the
  cancellation check does nothing. A stalled exchange can delay other users.
- **Host support.** The [manifest][manifest] specifies a Zig 0.17 development
  minimum. [Upstream CI][ci] targets Zig master on Linux and Windows.
  Verify each intended host, including macOS, with the pinned compiler and
  review the LGPL-3.0-or-later terms before distributing a linked build.

Consider an evented transport if benchmarks show thread count, stacks or
context switches limiting throughput. Verify DNS, TLS and cancellation on
each host. If overlapping workflows justify fibers, compare them using the
same HTTPS workers and fixture, including stack guards and timer progress
during stalls. Shard the scheduler only if dispatch falls behind with spare
slots and route tokens.

## Scripted HTTP

The [scripted backend](../src/load_http.zig#L145) operates without sockets and
uses virtual time. The caller supplies expected requests and corresponding
responses. Keep the script and all referenced bytes alive through `deinit()`.

```zig
const script = [_]http.Reply{
    .{
        .expected = reserve_post,
        .delay_ns = 100 * std.time.ns_per_ms,
        .outcome = .{ .status = 200 },
        .body = submitted_json,
    },
    .{
        .expected = operation_get,
        .delay_ns = 50 * std.time.ns_per_ms,
        .outcome = .{ .status = 200 },
        .body = completed_json,
    },
};

var backend = try http.Backend.scripted(
    allocator,
    8,
    &script,
);
```

The backend checks that the submitted requests match the script in submission
order, including method, URL, body and ordered headers. A mismatch or an
exhausted script returns `error.UnexpectedRequest`. The backend simulates
each completion independently according to its delay and deadline.

`Backend.scripted_provider` calls an optional reply provider synchronously when
an eligible request gets a slot. It passes the virtual dispatch time and the
request's exclusive response buffer. The provider writes the body into that
buffer and returns the outcome, length and response delay. The backend still
collects completions by scheduled time and handle. A deadline or cancellation
can discard delivery after the provider has applied an effect.

### Virtual time example

Imagine two users submitting requests simultaneously.

| Virtual time | Event |
|---:|---|
| 0 ms | User A submits a POST with a 500 ms response delay. |
| 0 ms | User B submits a GET with a 50 ms response delay. |
| 50 ms | User B receives its response. |
| 200 ms | User C finishes thinking. |
| 500 ms | User A receives its response. |

The simulator advances directly between these timestamps. It can simulate
500 milliseconds without waiting that long in real time.

[`advance()`](../src/load_http.zig#L334) chooses the earliest scheduled
response, request deadline or scheduler wake time. Equal-time completions
follow submission order. This makes failures reproducible and allows tests
to cover long scenarios quickly.

### Deterministic random behavior

The module also provides [`Streams`](../src/load_http.zig#L490).

```zig
var streams = http.Streams.init(run_seed, user_id);
```

Each user receives three independent Xoshiro256 random number generators.

| Stream | Purpose |
|---|---|
| `action` | Choose whether to reserve, refresh, confirm or leave. |
| `think` | Determine how long to wait between actions. |
| `jitter` | Randomize polling and retry delays. |

Suppose one polling policy requires five GETs and another requires two.
Additional jitter draws should leave the eventgoer's decision about whether to
confirm unchanged. Otherwise, changing the polling policy could accidentally
alter eventgoer behavior and invalidate the comparison.

The same seed, inputs and response script reproduce a scenario. Live network
ordering and contention can vary. Generate fresh Operation UUIDs for live runs
independently of these reproducible random streams.

## Scheduler

The [scheduler](../src/load_http.zig#L508) runs one profile on an idle backend.
It delivers one event at a time to the scenario, which owns the mutable state
for each participant. HTTP workers never modify those records.

| Data structure | Purpose |
|---|---|
| Indexed minimum heap | Find the next wake time by participant ID. |
| Ready queue per route | Preserve the due time and dispatch deadline of each waiting attempt. |
| Handle-to-participant mapping | Find the participant ID and response buffer for a completion. |
| Response buffer pool | Bound response storage by the number of HTTP slots. |
| [Load profile](#dynamic-load) | Set population or arrival targets and route rates over time. |
| Token bucket per route | Control sustained rate and burst allowance. |
| Statistics accumulators | Measure scheduling delay, slot use and HTTP outcomes. |

### Running a profile

This Zig excerpt assumes a caller-owned backend, allocator and scenario.
It uses the [Operation codec](../src/operation.zig) to size the response pool.
The scenario assigns route 0 to POST and route 1 to GET. Route indices are
independent of HTTP methods, so different endpoints can have separate budgets.

```zig
var scheduler = try http.Scheduler.init(allocator, &backend, &.{
    .model = .closed,
    .capacity = 1000,
    .response_bytes = operation.output_size_max,
    .phases = &.{.{
        .duration_ns = 60 * std.time.ns_per_s,
        .demand = .{ .start = 100, .end = 1000 },
        .routes = &.{
            .{ .rate = .{ .start = 2, .end = 10 }, .burst = 20 },
            .{ .rate = .{ .start = 10, .end = 50 }, .burst = 100 },
        },
    }},
});
defer scheduler.deinit();
try scheduler.run(&scenario);
```

Keep phase and route slices alive through the run. Each phase has a positive
duration and the same nonzero number of routes. Bursts are positive. Omit
`end` for a constant value. Buckets start full and retain credit across
phases up to the new burst. A disabled route keeps its queued attempts
until they expire, the rate rises or the run ends.

Implement `pub fn step(self: *@This(), event: *const http.Scheduler.Event)
!http.Scheduler.Action` on the scenario. Use `event.id` to index its records
from zero to `capacity - 1`. Each event includes the absolute time `now`,
the original `due` time and a zero-based `phase_index`.

| Event kind | Meaning |
|---|---|
| `arrival` | Start a visit. |
| `timer` | The requested wake time has arrived. |
| `expired` | The route index identifies a queued attempt that missed its deadline without being sent. |
| `completion` | Read `route`, `result` and `body` during the callback. Copy any data needed later. |
| `shutdown` | Record unresolved work for an ID still active at the end of the profile. |

Return `.{ .wake_at = absolute_time }`, or return
`.{ .request = .{ .route = index, .attempt = attempt, .deadline = absolute_time } }`.
Keep request data immutable through the next event for that ID. A timer
or arrival preserves its due time when it leads to a queued request.
Return `.finish` to release the ID for another visit or `.stop` to retire it.
Include any wait between closed-model visits before returning `.finish`.
A scenario that repeatedly reschedules at the same instant can fail with
`error.NoProgress`.

Set `Scheduler.Config.phase_observer` to observe transitions before the new
phase dispatches requests or delivers events. Its callback receives the caller's
context and a read-only scheduler pointer. Cumulative counters at that point
include the elapsed phase. Keep the context alive through scheduler teardown.

### The main event loop

1. Collect a bounded batch of completions. Update the profile before each
   delivery so a newly freed ID cannot hide an earlier missed arrival.
2. Admit participants and process due timers and queue expirations. The
   indexed heap keeps one alarm per waiting ID, including requests behind
   the head of a queue.
3. Dispatch in FIFO order within each route. Rotate among eligible routes
   after each acceptance. Recheck deadlines and phase boundaries at dispatch.
   A busy backend leaves the request queued and consumes no token.
4. Wait for a completion, phase boundary, arrival, alarm or usable token.
   A full slot pool or an empty token bucket leaves other timers live.
   When all participant records are occupied, the open model counts missed
   arrivals together at the next scheduler wake. An arrival due at that instant
   can use a record released by a completion on the same turn.

The queue cutoff is exclusive and also serves as the default exchange
deadline. Use `timeout_from_dispatch_ns` for a separate exchange timeout.
An `expired` event means the request was never sent. When requeueing it, set
`request.due` to the original due time so the scheduler measures the entire
wait. A timeout after dispatch can leave work running on the server.

Set `Config.drain_index` to the index of a final zero-demand phase to opt in
to GET-only drain, or to `phases.len` for immediate shutdown. By default
all phases run normally. During drain, `Event.draining` is true. The scheduler
wakes timers early and returns queued writes as `expired` events, counting
them in `unsent_at_shutdown`. Queued GETs retain their place. The scenario
can stop, restore an observation timer or request a GET. Drain ends early
when the last participant stops.

At the final boundary the scheduler closes the backend, delivers remaining
completions and then sends shutdown events. A completion delivered during
shutdown uses an event time at or after the attempt's finish time, even when
the scheduler wakes after the final boundary. The scheduler ignores actions
returned during shutdown. If the scenario or transport returns an error, the
scheduler drains accepted handles before propagating it. The caller remains
responsible for `backend.deinit()`.

Read `scheduler.stats` for arrivals, misses and peak occupancy and
`scheduler.routes[i].stats` for queue depth, dispatch delay,
expirations, completions, transport failures and application latency.

### Dynamic load

A profile defines demand and per-route budgets over elapsed time on
`backend.now()`. The same phases work with either backend. The number of
HTTP slots stays fixed. For a fixed-rate baseline, use one constant phase.

#### Choosing what to control

Choose one model for admitting participants. In the Seat Reservation example,
an arrival starts a visit and the route limits apply independently to POST
and GET.

| Control | How it works | What it measures |
|---|---|---|
| Active eventgoers (closed model) | Maintain a target population. Each eventgoer finishes a visit and waits before starting another. | How a population behaves as slower responses reduce its pace. |
| New visits per second (open model) | Schedule starts independently of earlier visits finishing. Count missed starts at the eventgoer cap. | Whether the system keeps up with incoming demand. |
| HTTP attempts per second | Give POST and GET separate token buckets with configurable rates and burst allowances. Count retries and polls against their routes. | How submission and query budgets affect queueing and time to observe a Result. |

Closed demand is the target population rounded down, bounded by `capacity`.
Open demand is starts per second, up to one per nanosecond. The first
start is due when demand becomes positive. Subsequent starts follow the
integrated arrival rate. At capacity, the scheduler counts overdue starts as
missed before processing completions that may release participant IDs. A
start due at the current scheduler time can use an ID released by a
completion on that turn.

A closed population slows down as service time increases. Use open arrivals
to measure whether the system keeps up with a fixed incoming rate. Measure
from the planned start and report missed starts separately. In both models,
each poll and retry consumes a token on its own route.

#### Example concert sale profile

This closed workload uses elapsed seconds from the start of the run. An
arrow denotes a linear ramp within a phase. A new value at a phase boundary
applies immediately. The spike and sustained phases deliberately exceed the
[default gateway rates](API_GATEWAY.md#route-throttles). These are illustrative
stress-test settings for a test environment.

| Elapsed time | Phase | Target eventgoers | POST/s | GET/s |
|---|---|---:|---:|---:|
| 0–60 s | Warm-up | 100 | 2 | 10 |
| 60–120 s | Ramp-up | 100 → 1,000 | 2 → 10 | 10 → 50 |
| 120–150 s | Sale opening | 10,000 | 100 | 500 |
| 150–300 s | Sustained demand | 5,000 | 50 | 250 |
| 300–600 s | Declining demand | 5,000 → 500 | 50 → 5 | 250 → 25 |
| 600–660 s | Drain | No new visits | 0 | 50 |

At 90 seconds, halfway through the ramp, the targets are 550 eventgoers,
6 POST/s and 30 GET/s. At 120 seconds, the population target jumps to
10,000. The route budgets still govern how quickly ready requests can leave
the queues. When the target falls, let excess eventgoers finish their visits
without starting another.

#### Applying the profile

The scheduler integrates each linear rate over the elapsed part of a phase,
splitting intervals at phase boundaries. It caps the credit at the burst
limit and charges a token at the backend's recorded dispatch time. A zero
rate disables dispatch even with leftover credit.

In the example drain, zero demand stops arrivals and zero POST rate prevents
new submissions. The scenario must also stop choosing new commands and
recovery POSTs. Pending Operations can continue polling until their deadlines
or the end of the profile. At 660 seconds the scheduler closes the backend
and drains accepted handles. Record each unresolved Operation once, even
when a completion and shutdown reach the same participant.

Keep any future adaptive control experiment separate. Automatically reducing
arrivals when the oldest due GET falls behind would change the offered load
and could conceal saturation.

### A concrete simulation timeline

Suppose we have three eventgoers and only two HTTP slots.

```text
Time       Eventgoer A      Eventgoer B      Eventgoer C
─────────────────────────────────────────────────────────
0 ms       POST Reserve     POST Check       Ready
50 ms      Waiting          SUBMITTED        POST Details
100 ms     SUBMITTED        Poll scheduled   Waiting
150 ms     Poll scheduled   Poll scheduled   COMPLETED
200 ms     Waiting          Waiting          Thinking
1050 ms    Waiting          GET Result       Thinking
1100 ms    GET Result       COMPLETED        Thinking
1200 ms    COMPLETED        Thinking         Thinking
1300 ms    Thinking         Thinking         Thinking
```

At 1,300 milliseconds, all three eventgoers are active in the simulation and
both HTTP slots are available.

## Operations API lifecycle

[`PendingOperation`](../src/load_operation.zig) implements the asynchronous
[Operations API protocol](API_GATEWAY.md#public-http-contract). It owns the
Operation UUID, preserves the original request across retries and decides when
to submit, poll, recover or stop. Any scenario using this protocol can reuse
it. For example, an eventgoer submits a reservation to `POST /operations`.

```json
{
  "id": "10000000-0000-4000-8000-000000000004",
  "name": "SeatReservation",
  "body": {
    "command": "reserve_seats",
    "event_id": "20000000-0000-4000-8000-000000000001",
    "class": "general",
    "quantity": 2
  }
}
```

An HTTP `200` response can contain an Operation whose state is still
`SUBMITTED`. The eventgoer must wait for the terminal Result.

### Integrating a pending Operation

Use the same lifecycle for every [seat command](SEAT_RESERVATION.md#commands),
including listing Events and checking availability. Each request for a fresh
observation needs a fresh Operation UUID. A completed UUID always returns
its immutable Result.

1. Create one `PendingOperation` with the serialized input, `started_at`,
   expected tenant, submission URL ending in `/operations`, headers and
   [policy](../src/load_operation.zig#L44). It copies the input, computes
   the expected hash and derives the query URL from the UUID. Keep the
   borrowed URL and headers immutable until `deinit()`.
2. Call `advance()` with the callback's arena, the scheduler event and the
   participant's jitter stream. Return its `.action` to the scheduler. At
   most one attempt for this Operation can be outstanding.
3. For a `200`, the [Operation codec](../src/operation.zig) and pending record
   validate the UUID, tenant, name, hash, state and Result envelope. A view
   can omit the Body. An echoed Body must also hash to the expected value.
4. On `.result`, validate the command-specific payload in the scenario.
   Copy anything needed beyond the callback before releasing the arena.
   On `.stopped`, record both `reason` and `unresolved`. Dispose of the record
   after the scheduler releases its attempt bytes.

### Failure and recovery behavior

| Observation | Pending Operation action |
|---|---|
| `200`, `COMPLETED` | Deliver `SUCCESS` or `FAILURE` once. A terminal POST needs zero GETs. |
| `200`, `SUBMITTED` | Record acceptance, reset backoff and schedule a GET. After an uncertain POST, check recovery eligibility on each pending GET. |
| `429` | Back off and retry the initial POST or GET within budget. A throttled recovery POST consumes the one recovery dispatch and returns to GET. |
| Timeout, lost response, `408` or `5xx` | Back off and query the original UUID. A POST leaves publication uncertain, including a `503` after persistence. A failed GET only retries GET. |
| GET `404` before observed acceptance | Allow time for the submission to arrive. Missing Operations and those owned by another tenant both return `404`. Check recovery eligibility. |
| GET `404` after observed acceptance | Stop unresolved. Check path, tenant and retention. |
| `400`, `403`, `405` or POST `404` | Stop with the rejection status. |
| `401` or `409` | Stop for authentication failure or identity conflict, respectively. |
| Invalid view, oversized response, `Retry-After` longer than 64 bytes, unsupported upgrade or encoding, unexpected status | Stop with a protocol error. A POST with this outcome leaves submission uncertain. |
| Budget exhausted or shutdown | Stop locally. Server work may still complete. |

A stopped Operation is unresolved if acceptance was observed or publication
remains uncertain. A rejection cannot settle an earlier ambiguous attempt.
Keep unsent, rejected and unresolved outcomes separate. Never issue a new
UUID to resolve an uncertain submission.

### Deadlines and retries

- **Admission** starts at `started_at`. The first POST must dispatch before
  `admission_timeout_ns` elapses. An unsent expiration preserves the original
  due time and consumes no attempt budget.
- **Observation** starts at first POST dispatch. The first exchange gets
  the smaller of `attempt_timeout_ns` and `observation_timeout_ns` from
  dispatch. Later attempts share the original observation deadline, and
  their attempt budgets include time in the queue. A response must finish
  before the deadline, even if the scheduler collects it later.
- **Attempt counts** include dispatched retries and polls. Set
  `post_count_max` and `get_count_max` independently. A retry never resets
  the observation clock. For an earlier uncertain submission with unknown
  dispatch time, use `.start = .observe`. This starts observation at
  `started_at` and permits only GETs.

Healthy polls wait `poll_interval_ns` plus uniform jitter from zero through
`poll_jitter_ns` after response receipt. Transient failures use a separate
delay. The backoff starts at `backoff_initial_ns` and doubles on consecutive
failures up to `backoff_max_ns`. Each retry waits between half and all of that
interval. A pending observation resets backoff. Missed poll times never
produce overlapping GETs or a burst of catch-up requests.

`Retry-After` provides a floor. Delay-seconds are relative to receipt. GMT
dates in IMF-fixdate format require a `ClockAnchor` pairing Unix and
monotonic time at one instant. If the floor exceeds the randomized backoff,
the client adds positive jitter based on the backoff interval, even with
healthy polling jitter disabled. If the wait exceeds the budget, let the
deadline end observation.

### Query first after an uncertain POST

A [matching POST](API_GATEWAY.md#idempotency-completion-and-caching) can
republish a persisted `SUBMITTED` Operation with the current request's
Processor Grants. Preserve the original UUID, tenant, name, serialized
Body including object key order, and grants. A slow acknowledged POST
needs only polling.

By default the client queries without republishing. With `policy.recovery`
enabled, one recovery POST is possible when all of the following hold.

- Publication is still uncertain and the POST budget has room.
- At least two consecutive GETs qualify. A `SUBMITTED` view qualifies.
  A `404` qualifies only before the first observed acceptance. A transient
  failure resets this count.
- The latest qualifying GET finishes at least `grace_ns` after the ambiguous
  POST dispatch, and recovery can still dispatch before its cutoff.

The cutoff is the earliest of the observation deadline, first dispatch plus
[24 hours](seat-reservations.md#recover-an-uncertain-submission), and any
scenario limits. Recovery must finish within that cutoff. An unsent recovery
that reaches it switches back to GET within the remaining observation budget.
The [Reserve example](#reservation-specific-recovery-deadline) shows how a
scenario can set tighter limits.

## Seat Reservation scenario

An eventgoer decides **what to do next**. `PendingOperation` decides **how
to learn the Result**. The scheduler decides **when each can advance**.
An eventgoer enters through `get_events` or opens an allowlisted Event directly.
Discovery selects only from the single bounded list of returned, ready,
allowlisted Events whose reservation windows are open. Both paths read current
details with `get_event` before choosing a party size and a class that can fit it.
`check_seats` validates availability against every observed class total.
On insufficient availability or a definitive `insufficient_seats` Reserve Result,
the eventgoer can switch to an untried eligible class with enough observed stock
and check it again. The party size stays fixed. Invalid Results and unresolved
Operations end the visit immediately.

Each command gets a fresh Operation UUID. A pending Operation polls its existing
UUID after releasing the virtual HTTP slot. A confirmation uses the full hold
from a validated Reserve Result. See the [scripted visit tests](../tests/seat_simulator.zig)
and the [Seat Reservation command shapes](SEAT_RESERVATION.md#commands).

### Virtual inventory

The [virtual Operations peer](../src/seat_simulator.zig) serves discovery,
details, availability, Reserve and Confirm for one Operation Tenant. Its listing
uses the [public ordering and Result limits](SEAT_RESERVATION.md#event-listing-workflow). Requests
sharing a dispatch time execute in acceptance order. The peer observes Seat
Availability at dispatch. Reserve deducts the full quantity from its Seat Class
or records `insufficient_seats`. Before serving the next request, the peer
releases any unconfirmed hold that has reached Reservation Expiry. Confirmed
seats remain allocated. An attempt to confirm an expired reservation during
the Seat Sale Window returns `reservation_expired`.

The peer uses the supplied epoch for the Seat Sale Window and the virtual clock
for hold expiry and Result visibility. The reply delay and the terminal
visibility delay are independent. Each reply shows the Operation state at its
dispatch time, so an in-flight `SUBMITTED` reply can arrive after the Result
becomes visible. Matching submissions and queries keep the original identity
and terminal Result. A conflicting submission receives HTTP `409`.
The scripted peer can drop the reply to its first successful Reserve after
saving the hold. A terminal visibility delay lets GET observe `SUBMITTED`
through the recovery grace period. A matching POST returns the saved view
without deducting seats again or extending the hold.

The peer keeps one compact record per accepted Operation up to its configured
limit. Availability records store one count per Seat Class. HTTP response
buffers are allocated per slot. The fixture retains Operation records for the
run, including initial availability observations and expired holds.

### Identity and setup

An [Eventgoer](../GLOSSARY.md#eventgoer-visits) can make multiple Visits.
Multiple Eventgoers can act under the same Operation Tenant and compete for the
same Seat Event. The live CLI reads one pre-issued, unscoped Operations PASETO
for the Event owner from `PASETO_TOKEN`. Keep sign-in outside the measurement,
verify credential lifetime through drain and keep tokens out of URLs, arguments,
traces and reports. See [live plan](#live-plan) for the local checks.

Allowlist test Events. Prepare them separately through `create_event` and
observe readiness, or use prearranged fixtures. The simulator uses fresh
`get_event` and `check_seats` Operations for [preflight](#plan-and-preflight).
[Listing](SEAT_RESERVATION.md#event-listing-workflow)
returns a bounded prefix with no continuation token. Record starting
inventory, Reservation Time Limit and Seat Sale Window. Use UTC for sale
eligibility and monotonic time for elapsed durations. New Seat Reservations
close one Reservation Time Limit before the sale ends. Confirmation closes at
the end of the Seat Sale Window.

### Eventgoer decisions

The simulator keeps one participant record per Eventgoer. It retains
Eventgoer state across Visits and resets Visit state before the next Visit.

| Name | State it owns |
| --- | --- |
| Eventgoer | Participant ID, credential reference, preferences, Visit Policy, random streams, Visit counter and wait before the next Visit. |
| Visit | One numbered Visit's phase, selected Seat Event and Seat Class, Party Size, observed Seat Availability, any Seat Reservation, pending Operation and outcome. |

The simulator initializes random streams once per Eventgoer. Use distinct
Eventgoer IDs across processes and keep the Visit number for replay. Each
Eventgoer has at most one pending Operation. Thinking and idle delays use
scheduler timers.

Draw once per decision from the relative weights of eligible choices. When their
sum is zero, leave. The table shows the scripted defaults.

| When | Eligible next decisions |
| --- | --- |
| Enter | 40% list with `get_events` and select an eligible test Event, 60% open a known Event. Read details with `get_event`. |
| Ready Event | Choose a Party Size and a Seat Class that fits, browse for 1–5 s, then `check_seats`. |
| Seats appear available | 65% `reserve_seats` after the configured delay, 20% think and refresh Seat Availability, 15% leave. Limit refreshes to two. Seat Availability can change before Reserve executes. |
| Insufficient seats | Try a different eligible class once or leave. Record contention. |
| Reserved | Keep the Seat Event and `reservation_id`. 75% think 2–15 s then confirm the entire Seat Reservation. 15% end the Visit with the hold unconfirmed. 10% wait the full Reservation Time Limit plus 1 s from observing Reserve, then try to confirm. |
| Confirmed, expired, or other terminal outcome | Record the outcome once. After an idle delay of 1 s, begin the next numbered Visit with fresh selections and the same random streams. |
| Unresolved or invalid response | End the Visit. A later Visit starts with its own commands and Operation UUIDs. |

On a successful Reserve, the simulator checks Event, class and quantity against
the original command and validates `reservation_id` using the
[seat contract](../src/seat_reservation.zig). A
[Reservation Confirmation](SEAT_RESERVATION.md#confirmation-workflow) covers the
full hold. Its Result must match the Event and supply a valid `confirmation_id`
distinct from the hold ID. Abandoned seats remain held until Reservation Expiry.
Each Availability Refresh submits a fresh Check. Reserve and Confirm must enter
the HTTP slot before their respective sale cutoffs. A Confirm Result of
`reservation_expired` establishes that the attempted hold had expired. By
default the Visit Policy allows up to 16 Operations and stops new decisions
after 120 s. The Visit limits allow the current Operation to finish observation
within the run.

Vary Party Size, Seat Class preferences and Event popularity. Compare one
contested Event with traffic spread over many. Use fresh, equivalent inventory
for repeat runs because Reservation Confirmations consume seats and abandoned
holds temporarily reduce Seat Availability.

### Reservation-specific recovery deadline

The Visit allows one recovery POST for an uncertain `reserve_seats` submission
when recovery is enabled. The scripted CLI uses a three-second grace period.
Acknowledged submissions and ambiguous delivery of other commands use GET only.
The Visit retains an in-memory recovery record for unresolved delivery and
invalid command Results before releasing the Operation. Records carry the UUID,
exact serialized input, tenant, non-secret credential reference, first dispatch
time, Visit number and reason. Unsent and definitively rejected submissions
produce no recovery record.

Read the timeout and sale end from
[Event details](SEAT_RESERVATION.md#event-details-workflow). Set
`Recovery.domain_window_ns` to the timeout in nanoseconds. Set
`Recovery.domain_deadline` to the exclusive sale end minus that timeout. The
Visit converts UTC to backend time with a paired wall-clock and monotonic
sample. The client computes the final cutoff once. The duration and retention
windows begin at the actual first POST dispatch, after any admission delay.

```text
recovery_post_deadline = min(
    observation_deadline,
    first_post_at + 24 hours,
    first_post_at + reservation_timeout,
    sale_ends_at - reservation_timeout
)
```

- **Retention.** Operations expire 24 hours after their last update. First
  dispatch gives a conservative bound. After deletion, even the same UUID
  can create a new Operation and another hold.
- **Hold duration.** While the Operation is retained,
  [admitted Reserve retries](SEAT_RESERVATION.md#reservation-workflow)
  reuse the pending transfer ID. TigerBeetle starts the timeout at native
  creation and replay cannot renew it. The first-dispatch bound also limits
  how late a retry can create a hold if the first attempt never did.
- **Seat Sale Window.** The submission processor checks the boundary when
  it processes the command. Queueing can still push a retry past it.

For example, suppose the timeout is 30 seconds, the observation budget is
60 seconds and the sale and retention cutoffs are later. At 30 seconds after
first dispatch, drop any queued recovery POST. Continue bounded GET polling
until 60 seconds. If a successful Result arrives at 45 seconds, the Visit
records a late Reserve success. The CLI reports `late_reserve_success=true` for
that Visit. A Confirm submitted within the Seat Sale Window supplies the Result
that establishes whether confirmation succeeded. An Eventgoer who elects to
stop after a late success records `left` because the hold may have expired.

The [reservation Result](seat-reservations.md#check-availability-and-reserve)
contains no expiry timestamp. Count extra POSTs as traffic and the
[immutable Result](adr/0007-seat-completion-consistency.md) once. Never infer
remaining hold time from when success became visible.

## Planning a Seat Reservation experiment

**How much sooner do users see a Result when they poll more often, and
does that improve confirmation rates?** For a synthetic hold created at 1 s
and expiring at 11 s, a user who needs six seconds to decide can submit
confirmation at 9 s if success becomes visible at 3 s. If it becomes
visible at 7 s, confirmation starts at 13 s, after expiry. In live runs,
record the actual confirmation outcome.

The following calculations use example inputs to illustrate how to plan a
run. Live benchmarks are still needed.

### Size the workload first

The [gateway defaults](API_GATEWAY.md#route-throttles) target 200 POST/s
(burst 40) and 600 GET/s (burst 120), shared across callers. Check the intended
test deployment's configuration and allow for other traffic. Split the
remaining budgets explicitly across processes, including burst allowances.

Let λ be new Operations/s, a the mean POST attempts per Operation and k the
mean GET attempts per Operation, including recoveries and Operations that time
out. At steady state, plan for the following loads.

| Quantity | Estimate | Example |
| --- | --- | --- |
| POST/s | λ × a | 10 × 1 = 10 |
| GET/s | λ × k | 10 × 3 = 30 |
| Mean occupied HTTP slots | POST/s × mean POST seconds + GET/s × mean GET seconds | 10 × 0.20 + 30 × 0.10 = 5 |
| Mean users with serial Operations | λ × mean seconds per Operation including thinking and waits | 10 × 30 = 300 |

Choose slots above the mean and verify queue delay under tail latency and cold
connections. The mean alone gives no tail guarantee. A five-command visit
at 10 POST/s permits at most two such visits/s before retries. At 10,000
continuously active users, sustaining only 10 new Operations/s implies about
1,000 seconds per user between submissions on average. Decide whether that
pace represents the people being simulated.

A separate worst case is 10,000 already pending Operations. One GET each
takes roughly 200 seconds at 50/s ignoring burst credit. A 60-second observation
budget cannot even cover one sweep. A one-second delay after each 100 ms GET
would instead demand about 9,091 GET/s while all remain pending. Adding sockets
cannot fix a route limit. For a paced run, warn before starting if the given
mix cannot fit. The CLI checks the pending population against a full GET burst
plus the phase's highest rate over one observation window. It also accounts for
the remaining HTTP ceiling after minimum setup. The warning allows the workload
to proceed. For a deliberate overload experiment, set explicit higher offered
rates and a finite request budget.

Limit pending Operations separately from slots and route rates. At the
pending limit defer new Operations so recovery and polling can continue.
Stop admitting new work at a cumulative unresolved limit. Otherwise local
timeouts can hide an increasing server backlog. Configure these controls in the
[workload profile](#workload-profile).

Budget participant records, retained inputs and per-slot buffers separately.
For 10,000 users, 512 bytes of control state each would take about 4.9 MiB.
Retaining 4 KiB of Body per pending Operation would add up to 39.1 MiB before
envelope overhead. Allocating a 96 KiB Result buffer per user would add
about 938 MiB. The scheduler allocates response buffers per slot. At
`operation.output_size_max` (102 KiB), 32 slots use about 3.2 MiB for those
buffers. Include TLS, parsing arenas and native stacks in memory measurements.

### Compare two policies

1. **Fixed interval.** Set `poll_interval_ns` to one second and
   `poll_jitter_ns` to zero. This matches the healthy cadence of the
   [browser demo](../demo-web/events.js). Its 60-second poll timer starts
   after submission. The load client starts its observation budget at
   first POST dispatch.
2. **Progressive polling (proposed).** Draw a first delay uniformly from
   0.4–0.8 s. After pending GET number `n`, draw from 80% to 100% of
   `min(5 s, 1.5 s × 2^(n−1))`. This needs a variable healthy poll interval.
   The current policy supports a fixed interval with optional additive jitter.

For both, stagger starts unless modeling a synchronized sale opening. Hold
[transient retry settings](#deadlines-and-retries) constant. Example limits
are 10 s for initial admission, 5 s per attempt, 60 s for observation, up to
60 GETs and a backoff starting at 2 s and capped at 10 s. Set the POST
budget to allow the intended retries. Keep eventgoer choices and think times
independent of jitter.

[Query](../src/query_lambda.zig) caches views for one second per process.
A fast repeat can see stale pending data, and successive requests can hit
different instances. Vary cache affinity separately from polling policy.

The trade-off changes with the distribution of Completion times. Consider
a scripted server that samples state when each GET starts. Each GET takes
100 ms. Times below start at the pending POST reply. Use the midpoint of each
progressive delay range for this example, with no queueing or stale reads.

| Result visible at | Fixed 1 s, GET count and observation time | Progressive, GET count and observation time |
| --- | --- | --- |
| 0.20 s | 1 at 1.10 s | 1 at 0.70 s |
| 1.40 s | 2 by 2.20 s | 2 by 2.15 s |
| 6.00 s | 6 by 6.60 s | 4 by 9.55 s |

For the slow case, saving two reads costs almost three seconds of potential
confirmation time. If that matters for short holds, test a smaller maximum
delay specifically for Reserve. Keep policy selection explicit in the report.

### Run settings and shutdown

Build and run the host CLI from the repository root with the pinned packages
provisioned in `zig-pkg`.

```sh
zig build build-seat-simulator --system zig-pkg
zig-out/bin/seat-simulator
```

Omitting the mode is equivalent to `scripted`. The default workload has one
closed Eventgoer, one virtual HTTP slot and a 60-second active phase. The
default fixture has one ready Seat Event, and the default party size is one.
This mode needs no credentials or network connection.
`--seed` and `--user-id-offset` default to `1` and `0`. A scripted Visit
derives each Operation UUID from the run seed, synthetic user ID, Visit number
and command position. The Operation keeps that UUID across polling and retries.

Use `--help` for the available options. Before starting a run, the CLI rejects
unknown options, duplicate occurrences of non-repeatable options, conflicting
settings and values outside the documented bounds.

This fixture reserves and confirms seats at a custom Seat Event with a two-seat
class, a 30-second hold, and a delay before terminal Results become visible.

```sh
EVENT_ID=00000000-0000-0000-0000-00000000000a
zig-out/bin/seat-simulator scripted \
  --seed 42 --user-id-offset 10 \
  --event-id "$EVENT_ID" \
  --inventory "$EVENT_ID" 'Balcony, row A' 2 \
  --entry-weights 1,0 --party-weight 2 1 \
  --available-weights 1,0,0 --reserved-weights 1,0,0 \
  --browse-delay 0ns --confirm-delay 0ns --idle-delay 60s \
  --class-weight 'Balcony, row A' 1 \
  --hold-seconds "$EVENT_ID" 30 \
  --sale-window "$EVENT_ID" 1700000000 1700000600 \
  --start-unix 1700000010 --http-delay 20ms --completion-delay 250ms
```

Declare Events with repeatable `--event-id` options. Without
an explicit Event, the CLI declares `00000000-0000-0000-0000-000000000001`.
Fixture options refer to one of those IDs and can appear before its
declaration. Each Event starts with 100 seats in `general` unless it has
explicit `--inventory` entries. Each entry provides the class tag as a single
argument and a positive 32-bit seat count. Holds use positive 32-bit seconds and
default to 30 seconds. The default sale window spans Unix seconds 0 through
`9007199254740991`, with an exclusive end. The virtual clock starts at
`1700000000` by default. The two delays default to zero and take whole numbers
with an `ns`, `us`, `ms` or `s` suffix.

| Option | Selection rule |
| --- | --- |
| `--entry-weights LIST,DIRECT` | Set the relative weights for listing and direct entry. The default is `40,60`. |
| `--event-weight UUID WEIGHT` | Override a declared Event's weight on either path. Each declared Event defaults to weight `1`. |
| `--class-weight TAG WEIGHT` | Set a weight for the full, case-sensitive class tag. With explicit class weights only the supplied tags are candidates. Otherwise all observed classes start with equal weights. |
| `--party-weight QUANTITY WEIGHT` | Supply a weighted choice for a positive 32-bit Party Size. With no entries the only choice is one seat. |
| `--max-class-switches N` | Allow up to `N` alternate class choices after insufficient stock. The default is `1`, with `0` disabling switches and `30` as the maximum. |
| `--available-weights RESERVE,REFRESH,LEAVE` | Choose what to do when seats appear available. Defaults to `65,20,15`. |
| `--reserved-weights CONFIRM,ABANDON,LATE` | Choose what to do after obtaining a hold. Defaults to `75,15,10`. |
| `--max-refreshes N` | Allow up to `N` Availability Refreshes per Visit. Defaults to `2`. Zero disables refresh. |
| `--max-steps N` | Cap new Operations per visit at a positive `N`. Defaults to `16`. Polls and retries of the same Operation share its step. |
| `--visit-timeout DURATION` | Limit new decisions by a positive elapsed duration from visit entry. Defaults to `120s`. |
| `--browse-delay DELAY` | Wait after reading Event details before the first Check. Defaults to `1s..5s`. |
| `--reserve-delay DELAY` | Wait after a Check Result before submitting a chosen Reserve. Defaults to `0ns`. The simulator rechecks the Visit and sale cutoffs before sending the Reserve. |
| `--refresh-delay DELAY` | Wait before the next Check after choosing refresh. Defaults to `1s..5s`. |
| `--confirm-delay DELAY` | Wait before prompt Confirm. Defaults to `2s..15s`. |
| `--idle-delay DELAY` | Wait before the next closed-model Visit. Defaults to `1s` and requires a positive minimum. |
| `--expiry-delay DELAY` | Add this wait to the full hold duration when choosing late Confirm. Defaults to `1s`. |

Event, class and party weights are repeatable with distinct keys. Weights are
unsigned 64-bit integers. Zero excludes a choice, and each configured group's
sum must fit in 64 bits. The available and reserved decision weights may all
be zero to leave at that step. A delay takes one duration or an inclusive
`MIN..MAX` range, such as `200ms..1s`. Use a unit on each endpoint.

#### Interrupting a run

The first Ctrl-C or SIGINT stops new Visits and POST dispatch, including POSTs
queued for retry. During live preparation, it cancels connection setup. During
preflight or the workload, the simulator uses the full
configured `--drain` interval and its GET budget to observe Operations already
submitted. A drain in progress keeps its original deadline. The drain can finish
early when the simulator has nothing left to observe.

A second SIGINT cancels outstanding attempts and skips the remaining drain.
The simulator collects accepted attempts, finalizes interrupted Visits and
flushes [recovery records](#private-run-files) before reporting
`stop_reason=interrupted` and exiting 130. Cleanup failures still produce a
diagnostic when output is available.

An independent watchdog starts before setup and uses monotonic elapsed time.
The first SIGINT allows the remaining drain time plus five seconds for cleanup.
The five seconds start sooner when the drain finishes early, when no Operation
can be observed, or when a second SIGINT cancels the drain. Further signals
cannot extend the deadline. At expiry the watchdog forces exit 130 even if a
system call or output write is blocked. Forced termination can omit recovery
records or leave the console or saved run log with a partial or missing final
report. Normal runs run without a watchdog deadline.

#### Private run files

Every run creates a fresh owner-only directory in the current working directory
before preflight sends its first request. Use `--output-dir PATH` to set the
parent. A recognized option where a value is expected causes `MissingOptionValue`
before the run starts. Use `--literal=VALUE` to supply the exact value after `=`,
as in `--output-dir --literal=--plan`. For a relative path, `--output-dir ./--plan`
also works. The startup line on stdout contains the absolute `run_directory`
path as a JSON string. Run directories have mode `0700` and files have mode
`0600`. `--help` and `--plan` create no run files.

- `settings.json` records schema version 3, the effective workload and
  Operation controls, progress interval, seed, participant offset and Zig version.
  Scripted runs record fixture settings. Live runs record transport settings and
  the Event allowlist with the origin redacted.
  The `started_at_unix_ms` field records the wall-clock run start in Unix
  milliseconds. The CLI replaces the snapshot after preflight with the observed
  Reservation Time Limits, Seat Sale Windows and Seat Availability. If Event
  details succeed and availability is unverified, the availability fields
  are `null`. The snapshot also records counters at the end of warm-up when
  that boundary is reached. Scripted runs include a virtual inventory snapshot.
- `run.log` records startup, preflight, inventory, progress, Visit outcomes,
  phase totals, the final status and counters, and the simulator's warnings
  and diagnostics. The console continues to use stdout for results and stderr
  for warnings and diagnostics. The simulator writes the log as the run
  proceeds and synchronizes it at exit. A log write failure stops the run
  and triggers recovery cleanup.
- `recovery.jsonl` contains at most one record per Operation UUID. Each line
  includes the non-secret credential reference, participant ID and Visit
  number when applicable, and the start, first POST and recording timestamps
  in nanoseconds on the backend clock. Decode
  `original_input_base64` to recover the exact original submission bytes.
  `delivery_unresolved` means the lifecycle ended without a usable terminal
  observation of publication or completion. `invalid_result` means the CLI
  verified the terminal Operation's identity and could not use its Result.
  Queued Operations that never reached dispatch have no recovery entry.

The simulator synchronizes a recovery line before releasing its original
submission. A directory, write or synchronization failure returns a failure
status and stops further dispatch. A failed append can leave a partial final
line. The files exclude authentication headers, credential values, raw
environment values and response bodies. The CLI never reads recovery files
to resubmit an Operation.

#### Plan and preflight

Add `--plan` to validate settings and print the normalized workload without
preparing a backend, sending requests or creating run files.

```sh
zig-out/bin/seat-simulator scripted --plan --model open --capacity 100 \
  --phase 60s,20,10,20,50,100 --max-attempts 2000
```

The plan shows fixture capacity as `planned_capacity`, marks inventory as
`unobserved`, and prints phase times relative to the end of setup. It includes
route rates and bursts, the joint HTTP ceiling and the minimum setup attempts.
Each allowlisted Event needs two POSTs. The plan also budgets at least two GETs
per Event in live mode and in scripted mode with a terminal Result delay. Zero
dispatch rates throughout the profile for a required route, a ceiling below
the setup minimum, and contradictory options fail validation. A pending sweep
warning is advisory.

Live and scripted preflight submit and resolve `get_event` and then `check_seats`
for every allowlisted Event in declaration order. Scripted preflight hashes the
run seed, Seat Event UUID and command. Scripted preflight and Visits both use
BLAKE3-derived UUIDv8 IDs with a reserved payload bit for the role, so their
namespaces are disjoint. Setup uses one pending place and the workload's
Operation policy.
Each setup route uses the first positive rate and corresponding burst configured
in the profile, including the drain GET budget if all earlier GET rates are paused.
A ramp that opens at zero supplies its positive endpoint. Unused route credit
carries into the first workload phase, clamped to that phase's burst. Fault
selectors count setup dispatches too.

Preflight validates the returned Event identity, ready state, Reservation Time
Limit and Seat Sale Window. It checks the exact Seat Class totals across both
Results and reports `initial_inventory` with observed availability and total
capacity. A future sale can pass preflight. Visits start their profile clock
after setup, read fresh Event details and apply UTC sale cutoffs when acting.
Failed, unresolved and unauthorized setup ends the invocation before warm-up.
The CLI reports the failed command and reason. When the Result is
unusable or delivery is unresolved, it saves the Operation identity and
original input in [the run's recovery file](#private-run-files).

#### Live plan

With `PASETO_TOKEN` already in the environment, validate the intended workload
using an HTTPS Operations API origin and one or more canonical Event UUIDs.

```sh
zig-out/bin/seat-simulator live --plan \
  --api-url "$OPERATIONS_API_URL" --event-id "$EVENT_ID" --slots 4 \
  --connect-timeout 2s --warm-connections 2 --dns-refresh 60s
```

Supply a hostname or IPv4 address, with an optional port and trailing slash.
The CLI rejects credentials in the URL, other paths, queries and fragments.
Event preferences and workload options also apply in live mode. Virtual clock,
fixture inventory, simulated delays and fault options belong to scripted mode.

Use a pre-issued Operations PASETO for the tenant that owns the Events. Local
planning reads the unverified `sub` as the expected Operation Tenant, requires
absent or null `processor_grants`, and checks that `exp` is after the end of the
configured warm-up, active phases and drain. The Operations API authenticates
the token and enforces Event ownership on actual requests. Planning requires no
public key, sign-in or AWS configuration.

| Transport option | Default | Validation |
| --- | --- | --- |
| `--connect-timeout DURATION` | `2s` | Positive timeout for each TCP probe and warm connection. |
| `--warm-connections N` | `0` | Nonnegative count bounded by `--slots`. |
| `--dns-refresh DURATION` | `60s` | Refresh interval. Zero disables periodic DNS discovery. |

The plan reports the allowlist, transport settings and workload with the origin
and credential details redacted. Planning uses no sockets, requests or run files.

#### Live execution

Use a dedicated test origin and Events with inventory for the workload.
Confirmations consume seats on those Events.

```sh
zig-out/bin/seat-simulator live \
  --api-url "$OPERATIONS_API_URL" --event-id "$EVENT_ID" --slots 4 \
  --connect-timeout 2s --warm-connections 2 --dns-refresh 60s
```

The client prepares the selected origin with system certificate roots and
verifies TLS against the original hostname. It sends the PASETO bearer header
on submissions and polls at that origin. Redirect responses end the affected
Operation and the client never follows them.

The client checks remaining token lifetime after connection preparation and
again after preflight. Live Visits convert UTC sale cutoffs to the same
suspend-inclusive monotonic clock used for HTTP and recovery deadlines. The seed
controls Eventgoer decisions, while fresh random Operation UUIDs cover preflight
and every Visit. The API authenticates each request. A `401` stops the run and
the simulator saves any Operations that still need recovery.

#### Workload profile

`--model closed` treats demand as the target Eventgoer population. A falling
target lets excess Eventgoers finish their Visits. The closed idle delay counts
toward the population. `--model open` treats demand as Visit starts per second.
An open Visit releases its participant record as soon as it ends. The scheduler
counts missed starts while all records are occupied. Both models reuse each
participant's random streams when starting its next Visit.

`--capacity` sets the number of participant records from 1 through 10,000.
`--slots` independently sets the number of simultaneous HTTP attempts from 1
through 1,024. Both default to 1. Response buffers are allocated per slot.
Synthetic user IDs run from `--user-id-offset` through that offset plus capacity
minus one and must fit in an unsigned 64-bit integer.

| Option | Limit |
| --- | --- |
| `--max-pending N` | Hold at most `N` pending logical Operations, including Operations waiting to send their first POST. Defaults to participant capacity. An Operation holds one place through polling, retries and recovery, and releases it at disposition. |
| `--max-unresolved N` | Enter GET-only drain after `N` cumulative unresolved dispositions. Defaults to 10. Subsequent unresolved dispositions still count. |
| `--max-attempts N` | Allow at most `N` HTTP attempts across setup, warm-up, the active phases and drain. Defaults to 1,000. Every backend admission counts, including throttled attempts, retries, recovery and polls. Expired or dropped requests that never reach backend admission cost zero attempts. |

Each limit takes a positive integer. When pending capacity is full, new commands
wait in arrival order, with at most one waiting command per participant. They
keep the chosen command, Visit deadline and any sale cutoff. Polls and
eligible recovery continue using their existing pending capacity.

Repeat `--phase DURATION,DEMAND,POST_RATE,POST_BURST,GET_RATE,GET_BURST` to
run successive active phases. `--warmup-phase` uses the same format and runs
before every active phase, with each group in argument order. A run supports
up to 128 phases, including warm-up. Without an explicit active phase, the CLI
uses `60s,1,10,20,50,100`.

After the last active phase, `--drain` allows up to `60s` by default to
observe existing Operations. Use `--drain 0s` to close immediately.
`--drain-get-rate` defaults to 50 GETs per second and accepts zero to pause
dispatch. `--drain-get-burst` defaults to 100 and must be positive. The
scheduler caps carried GET credit at this burst. The drain duration counts
toward the total time limit and uses no warm-up or active phase slot.

At the boundary, arrivals and Eventgoer decisions stop. The scheduler removes
queued POSTs and collects accepted responses. A never-sent Operation ends
as unsent. A dispatched Operation can use its remaining GET budget until its
original deadline or the drain cutoff. This includes a throttled POST retry
after its backoff and a queued Reserve recovery. A Reserve that succeeds
during drain starts no Confirm. At cutoff the scheduler cancels outstanding
attempts and collects their completions before releasing request storage.

Reaching `--max-unresolved` during warm-up or an active phase starts the same
drain immediately. Reaching `--max-attempts` stops dispatch, including GETs.
Already accepted attempts can finish within the configured drain interval, or
within the time left if drain has already started. Operations still awaiting a
definitive response at shutdown are reported as unresolved.

Durations are positive and take `ns`, `us`, `ms` or `s`. The total duration must
fit in unsigned 64-bit nanoseconds and keep the profile within the virtual
timestamp range. Demand and POST and GET rates are whole numbers or linear
`START..END` ramps. Closed demand is capped at participant capacity. Open demand
is capped at one arrival per nanosecond. A zero route rate pauses dispatch.
Bursts are positive. The scripted Operation store is bounded by the smaller of
`--max-attempts` and the sum of the setup commands, initial POST burst and
integrated POST rates. That
bound must fit in an unsigned 32-bit count.

Run a closed ramp followed by a constant population with separate POST and GET
budgets.

```sh
zig-out/bin/seat-simulator scripted --seed 42 \
  --model closed --capacity 100 --slots 16 \
  --phase 60s,10..100,2..10,20,10..50,100 \
  --phase 120s,100,10,20,50,100
```

Start with two open arrivals per second, then increase the arrival rate while
keeping capacity and the route budgets fixed.

```sh
zig-out/bin/seat-simulator scripted --model open --capacity 8 --slots 2 \
  --warmup-phase 10s,2,10,20,50,100 \
  --phase 20s,2..10,10,20,50,100
```

Warm-up uses the same inventory, unfinished Visits and rate credit as the active
phases. The CLI prints warm-up totals at the transition. Scripted runs also show
the available and configured seat counts per class. The active totals count arrivals and HTTP
dispatches after warm-up, including drain GETs, and outcomes observed through
shutdown. A Visit that straddles the transition contributes to each period
as its events occur. The final line also reports peak occupied participants and
HTTP slots, peak pending Operations, total admitted attempts and cumulative
unresolved Operations across the full run. `stop_reason` reports
`profile_complete` for a scheduled drain, `unresolved_limit` for early drain, or
`attempt_limit` when the HTTP ceiling stops dispatch.

#### Operation policy

Every Visit uses the same [deadlines and retry policy](#deadlines-and-retries).
Each new Operation starts with its own POST and GET allowances. Durations use
the same unit suffixes as the fixture delays.

| Option | Default | Effect |
| --- | --- | --- |
| `--admission-timeout` | `10s` | Time from Operation start to first POST dispatch. |
| `--observation-timeout` | `60s` | Time from first POST dispatch to observe the Result, including all retries. |
| `--attempt-timeout` | `5s` | Time for one HTTP attempt within its Operation deadline. |
| `--poll-interval` | `1s` | Delay after a healthy pending observation. |
| `--poll-jitter` | `0ns` | Maximum extra delay after a healthy pending observation. |
| `--backoff-initial` and `--backoff-max` | `2s` and `10s` | Bounds for exponential retry backoff. `Retry-After` can extend the wait. |
| `--max-posts` and `--max-gets` | `3` and `60` | Dispatched attempts per route, including retries and recovery. |
| `--reserve-recovery on\|off` | `on` | Allow one recovery POST after an uncertain Reserve. GET polling continues within its own limits with recovery disabled or the POST allowance spent. |
| `--recovery-grace` | `3s` | Minimum age of an ambiguous Reserve dispatch before a recovery POST is eligible. |

Timeouts, poll interval, backoff durations, recovery grace and attempt allowances
must be positive. The maximum backoff must be at least the initial backoff.
Recovery also requires qualifying observations and respects the
[Reserve cutoff](#reservation-specific-recovery-deadline).

#### Reproduce a lost Reserve reply

Use repeatable `--fault KIND:N` with scripted execution. Supply up to 1,024
distinct selectors. `N` is a positive 32-bit occurrence number. Each kind has
its own counter across the run. Selector argument order does not affect dispatch.

- `throttle-post:N` and `throttle-get:N` count dispatches on their respective
  routes, including retries and recovery. The selected attempt returns `429`
  with `Retry-After: 2` before applying the request.
- `lose-reserve:N` counts newly placed holds. The peer saves the hold and its
  Operation before dropping the original reply. Replays and failed Reserves
  do not advance this counter.

The following run loses the first Reserve reply and delays terminal Results
long enough for a recovery POST. The Visit confirms with `operations=4 posts=5`.

```sh
zig-out/bin/seat-simulator scripted --fault lose-reserve:1 --completion-delay 6s \
  --entry-weights 0,1 --available-weights 1,0,0 --reserved-weights 1,0,0 \
  --browse-delay 0ns --confirm-delay 0ns --idle-delay 60s
```

Use `--completion-delay 0ns` to see the Result on the first GET after the
lost reply. With `6s` of delay, add `--fault throttle-post:6` to throttle the
recovery POST and continue polling. Repeating a run with the same settings
and seed reproduces its output. Faults and retry jitter leave the Eventgoer's
random streams for decisions and think times independent.

#### Progress output

The CLI flushes the run directory at startup, preflight status, each workload
phase transition, drain entry and one final outcome to stdout. Live runs also
announce connection preparation. Phase indexes
start at 1 and include warm-up. Preflight uses index 0. `elapsed_ns` measures
time from the start of preflight on the backend clock, which is virtual in scripted mode.
Warnings and failure diagnostics go to stderr.

`--progress-interval` accepts an explicit duration, defaults to `1s` and
has a `100ms` minimum. Progress continues while Eventgoers wait, routes are
disabled or HTTP slots are occupied. A late wake produces one update and
starts a new interval. The interval is stored as `progress_interval_ns` in
`settings.json` and leaves scripted decisions and dispatch timing unchanged.

```text
progress phase=active phase_index=2 elapsed_ns=7000000000 active_eventgoers=8 visits_ended=3 visits_interrupted=0 pending_operations=2 posts=16 gets=8 reservations=3 confirmed=2 abandonments=1 failures=0 missed=4 unresolved=0 stop_reason=profile_complete
```

Active Eventgoers include participants waiting between Visits. Ended Visits
include interrupted Visits. POST and GET dispatch totals include preflight,
warm-up, active phases and drain, and sum to the final `attempts` count.
`unresolved` counts Operations whose delivery or Result remains uncertain.
The final count matches the records saved to `recovery.jsonl`.

`reservations` counts observed successful Reserve Results, including late
Results. `confirmed` counts observed successful Confirm Results.
`abandonments` counts a Visit once when it ends with an active unconfirmed
hold, including when a Visit reaches a limit. The simulator uses the first
Reserve POST and the Reservation Time Limit to bound the observed hold.
An uncertain Confirm remains unresolved.
`failures` counts operational failures such as invalid Results or exhausted
observation budgets. Leaving, contention and a definitive Reservation Expiry
are Visit outcomes. An output error stops the run and triggers recovery cleanup.
If writing `run.log` fails during the workload, the CLI writes the failed final
summary to stdout when it is still available.

#### Visit output

The CLI writes one plain-text outcome line per numbered Visit with the entry
path, any chosen Seat Event, Seat Class and Party Size, Operation and HTTP attempt
counts, and the number of insufficient-stock observations or definitive Reserve
rejections. The `outcome` field records how the Visit ended. The `period` field
indicates when the outcome was observed.
The `dispositions` field lists one entry per Operation in command order.
`success` and `failure` denote validated terminal Results. `unsent` means
the first POST never dispatched. `unresolved` marks an accepted or uncertain
Operation without a usable Result. Other local stops use `stopped`.
Retries and polls add attempts to the same Operation.

A completed simulation exits zero, including Visits that end by leaving or
with a business failure. Invalid invocations and failed preflight write a
diagnostic to stderr and exit nonzero.

#### Summarizing a recorded run

Pass the `run.log` from the directory printed at startup to the offline summary
script. The same directory holds the effective settings and recovery records.

```sh
scripts/analyze_seat_simulator_log.sh 'run-<id>/run.log'
```

The report includes the stop reason, starting inventory and hold duration,
request and concurrency totals, operational failures, unresolved Operations,
and Visit outcomes with failure reasons. The preceding progress sample gives
an approximate time for the first insufficient-seat outcome. Use `-` to read
the log from stdin. A complete final summary ends with a newline and includes
the status, stop reason, phase, and all counters. The script exits with status 1
for an incomplete final summary or multiple runs. For a complete log, read the
reported run status and health counters to assess the run itself.

## Measurements

### Built-in timings and counters

Use the following intervals to separate application response time from
generator delay and connection costs. All timestamps use the backend clock.

| Interval | What it measures |
|---|---|
| `dispatched - due` | Waiting for admission, including rate limits and busy slots. |
| `http_started - dispatched` | Worker scheduling and connection acquisition, including any TCP and TLS setup. |
| `finished - http_started` | Application latency from the start of HTTP transmission to response receipt. |
| `finished - dispatched` | Dispatch through response receipt or failure, excluding subsequent cleanup. |

For example, a GET waits 8 ms for a slot, takes 37 ms to establish a
connection and receives the response 12 ms after starting the send.
The application sample is **12 ms**. The accepted attempt takes 49 ms
and 57 ms elapse from the original due time. The deadline still covers
connection acquisition. A timeout before sending leaves `http_started` null.

Use `application_latency_ns()` to collect samples for percentiles in the
scenario callback. Every complete HTTP response counts, including `429`
and `5xx`. Transport failures and canceled or expired attempts contribute
no latency samples. Report their counts alongside latency. Scripted responses
start at dispatch, so their configured delays model application latency.

For a route with at least one response, divide `total_application_ns` by
`completed - failures` to obtain the mean. `max_application_ns` records
the longest sample. `total_delay_ns` and `max_delay_ns` measure admission
delay separately.

After a successful run, reconcile each route's counters as in the
[scheduler tests](../tests/load_http.zig#L219-L234).

```text
dispatched = completed
scheduled  = completed + expired + unsent_at_shutdown
```

`scheduled` counts queue entries, including requeues. `completed` includes
transport failures. A completed HTTP attempt can still describe a pending
Operation. For example, a `200` response carrying `insufficient_seats` counts
as a complete HTTP response and a failed reservation. The workload's `attempts`
counter equals the sum of dispatched POSTs and GETs across warm-up and active
totals. The `unresolved` counter counts logical Operations at disposition.

### Proposed experiment report

Report intended load, admitted load and achieved throughput for each phase.
Group Visit and Operation outcomes by start phase. Count actual dispatches
and responses in their respective time intervals, with pending work at each
boundary. Record one compact row per Eventgoer with Visit outcomes, command
and retry counts, Seat Reservations, confirmed seat quantities, Reservation
Abandonments and time spent thinking or waiting. Collect shared distributions
as transitions occur.

| Level | Measures |
| --- | --- |
| Generator | Scheduled, dispatched and finished attempts/s by route, due-to-send lag, rate and slot waits, oldest overdue poll, queue depth, active users by phase, slots busy, cancellation lag, memory and descriptor peaks |
| HTTP attempt | Dispatch to full response or transport error, separately for POST and GET, by status or bounded error class. Track connection reuse and handshakes where observable. |
| Logical Operation | Intent to first send, first send to first accepted view, first send to first observed terminal Result, intent to terminal observation, GET count including zero, retries, last pending age, unresolved age and reason, all by command |
| Visit | End-to-end duration including thinking, time from Reserve observation to Confirm dispatch, confirmation rates, Confirm Results reporting Reservation Expiry, abandoned Seat Reservations and their quantities, attempts per confirmed Visit |

Count business failures such as `insufficient_seats` separately from HTTP errors,
authentication failures, protocol violations and generator failures. Report
confirmation rates per started Visit and per observed successful Reserve.
Include counts so a change in browsing mix is visible. Report GETs per started
Operation and per observed terminal Result, including recovery traffic in the
numerator.

Count Reservation Abandonment once when a Visit leaves an active Seat
Reservation unconfirmed and confirmation is no longer being pursued. A Visit
that reaches a limit with an unconfirmed hold counts under the same rule as a
Visit that ends by choice. Keep the disposition unresolved while an outstanding
Confirm Result leaves the hold's outcome unknown.

### Percentiles and interpretation

For each duration use fixed, mergeable logarithmic histograms with common
units, bounds and version. For example, record integer microseconds, a zero
bucket, exact values below 64, then 64 equal subdivisions per power of two
up to the configured maximum, plus explicit overflow. Bucket width is at most
about 1.6% of the lower edge. Track count, sum and exact maximum separately.
Report p50, p90, p95, p99 and p99.9 as upper bounds of the first bucket reaching
rank `ceil(p × count)`, with p expressed as a fraction. Show overflow as
out of range and empty distributions as unavailable. Use exact small count
buckets for polls. Merge counts before computing percentiles across workers,
intervals or processes. Never average percentiles. Keep user and Operation
IDs out of histogram dimensions. Sample redacted traces by user and retain a
bounded failure sample separately.

Observed Completion latency includes queue processing, poll spacing, stale
reads, local queuing and network delay. The Operation view's `last_updated`
is in Unix seconds. It cannot supply precise server execution latency.
Correlate sampled UUIDs with separately available server telemetry when
needed. With a fake server, measure detection delay against its known
Completion instant directly.

Publish terminal latency percentiles alongside unresolved fractions and
ages. A run where 8% time out cannot establish a population p99 from the
remaining 92%. Also report the fraction of started Operations observed
terminal within fixed thresholds, counting only cohorts with enough follow-up
and disclosing early stops. Keep successes, business failures, rejected sends,
and unresolved work distinguishable.

## Validation

Use the [local prerequisites](agents/local-checks.md#host-and-package-prerequisites)
and run these [build targets](../build.zig) from the repository
root with the pinned packages provisioned in `zig-pkg`.

| Command | Evidence |
|---|---|
| `zig build test-load-operation --system zig-pkg` | [Scripted lifecycle tests](../tests/load_operation.zig) cover identity checks, admission, polling, throttling and recovery limits. |
| `zig build build-seat-simulator --system zig-pkg` | Install the host executable at `zig-out/bin/seat-simulator`. |
| `zig build test-seat-simulator --system zig-pkg` | [Exact-request and virtual peer tests](../tests/seat_simulator.zig) cover discovery, fresh refreshes, class switches, timed decisions, repeat visits, limits, Result validation, Reserve recovery and shutdown, plus listing limits, concurrent visits, contention, expiry and replay after a lost Reserve reply. [CLI tests](../tests/seat_simulator_cli.zig) cover deterministic runs, fixture configuration, Visit Policy, open and closed admission, slot and route limits, and warm-up counters and inventory. |
| `zig build test --system zig-pkg` | The aggregate offline suite includes the scripted suites and the [backend and scheduler tests](../tests/load_http.zig), including rate ramps, missed arrivals, deadlines and shutdown. |
| `zig build test-runtime --system zig-pkg` | The [runtime suite](agents/local-checks.md#runtime-integration-checks) exercises [loopback HTTP and HTTPS](../tests/load_http_runtime.zig), [live Visits and live interruption](../tests/seat_simulator.zig#L1795), and [SIGINT subprocess shutdown](../tests/seat_simulator_interrupt.zig). It needs loopback socket access and OpenSSL 3 or 4. |

The [10,000-participant case](../tests/load_http.zig#L471-L510) issues one
synthetic GET per participant through seven slots. It checks each delivery,
the peak in-flight count and total completions. Complete visits at this scale
and live throughput require separate evidence.

### Proposed experiments

1. **Deterministic tests.** Drive one user and then 10,000 with virtual time
   and scripted responses. Cover immediate Completion, many pending reads,
   stale cache, 429 with Retry-After, ambiguous publication, 404, conflicting
   identity, expired holds, timeout races, shutdown and late replies. Assert
   one outcome per Operation, no overlapping attempts, no stale mutation,
   bounded queues, fair progress, stable recovery bytes, and histogram merges
   against known ranks. Model a lost Reserve response after the hold was placed.
   Keep the Operation pending through the grace period, then accept the recovery
   POST. Check that two POSTs use the same UUID and input, the fixture deducts
   the quantity once, the hold expires at its original deadline, and the report
   records one logical outcome. Reconcile started counts with all final dispositions.
2. **Local HTTPS calibration.** Simulate known Completion times, cache lag,
   throttles, dropped replies and stalls. Sweep slot counts such as 16, 32,
   64 and 128 at fixed demand. Include a synchronized burst and a long soak.
   Count TLS handshakes, reused connections, open sockets, CPU and peak
   memory. Inject DNS, connect, TLS, header and body stalls, certificate
   failures and disconnects. Check cancellation lag and resource recovery.
   Claim 10,000-user support only for a stated host, request mix and rate.
   Require stable memory after warm-up, no lost outcomes, no growing backlog
   at sustainable rates, and a predeclared dispatch-lag target, for example
   p99 below 5% of the shortest normal poll delay when tokens are available.
3. **Policy comparison.** Replay identical synthetic completion traces with
   both policies and multiple seeds. Compare GETs per Operation, observed
   p95/p99, detection delay, fraction resolved by deadline and confirmation
   rate. Vary fast versus long-tailed Completion and cache affinity. Choose
   the least query traffic that meets the observation and confirmation goals.
4. **Hosted validation, separately authorized.** Use isolated fixtures, a
   small initial rate and explicit stop limits for throttling, unresolved
   work, duration and total attempts. Scale in steps only with known headroom.
   Keep contention and capacity-depletion runs separate from latency runs.

[runtime]: https://github.com/SmoothTeam/zigroutines/blob/5ad858e2907a5f53684e8455bcf23a5a91d1dab4/README.md
[manifest]: https://github.com/SmoothTeam/zigroutines/blob/5ad858e2907a5f53684e8455bcf23a5a91d1dab4/build.zig.zon
[ci]: https://github.com/SmoothTeam/zigroutines/blob/5ad858e2907a5f53684e8455bcf23a5a91d1dab4/.github/workflows/ci-zig.yml
[stack]: https://github.com/SmoothTeam/zigroutines/blob/5ad858e2907a5f53684e8455bcf23a5a91d1dab4/src/stack/stack.zig
[adapter]: https://github.com/SmoothTeam/zigroutines/blob/5ad858e2907a5f53684e8455bcf23a5a91d1dab4/src/io/std_io_adapter.zig
[tls]: https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/crypto/tls/Client.zig
[size]: https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/crypto/tls.zig
[http]: https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/http/Client.zig
