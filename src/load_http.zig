//! Single simulation owner. Keep the backend at a stable address until deinit.
//! All times are monotonic nanoseconds in this backend's clock domain.
const std = @import("std");
const Io = std.Io;
const assert = std.debug.assert;
const Origin = @import("load_origin.zig");

pub const Time = i96;
pub const Handle = u64;
pub const Attempt = struct {
    method: enum { GET, POST },
    url: []const u8,
    body: []const u8 = "",
    headers: []const std.http.Header = &.{},

    fn matches(a: *const Attempt, b: *const Attempt) bool {
        if (a.method != b.method or !std.mem.eql(u8, a.url, b.url)) return false;
        if (!std.mem.eql(u8, a.body, b.body) or a.headers.len != b.headers.len) return false;
        for (a.headers, b.headers) |x, y| {
            if (!std.ascii.eqlIgnoreCase(x.name, y.name)) return false;
            if (!std.mem.eql(u8, x.value, y.value)) return false;
        }
        return true;
    }
};

pub const Request = struct { attempt: Attempt, response: []u8 };
pub const Admission = union(enum) { busy, accepted: Handle };
pub const Outcome = union(enum) { status: u16, failure: anyerror };
pub const Reply = struct {
    expected: Attempt,
    delay_ns: u64,
    outcome: Outcome,
    body: []const u8 = "",
    retry_after: ?[]const u8 = null,
};

pub const ProvidedReply = struct {
    delay_ns: u64,
    outcome: Outcome,
    length: usize = 0,
    /// Borrow these bytes until dispatch returns.
    retry_after: ?[]const u8 = null,
};

pub const ReplyProvider = struct {
    context: *anyopaque,
    /// Write the reply into request.response and return its metadata. The request
    /// is borrowed for this call only. An error rejects dispatch without effects.
    /// Use a failure outcome when effects may already have occurred.
    provide: *const fn (*anyopaque, *const Request, Time) anyerror!ProvidedReply,
};

pub const Completion = struct {
    handle: Handle,
    dispatched: Time,
    http_started: ?Time = null,
    finished: Time,
    outcome: Outcome,
    length: usize = 0,
    retry: [64]u8 = @splat(0),
    retry_len: ?u8 = null,

    /// From the first send operation through receipt of the complete response.
    /// Failed exchanges have no latency sample, even if transmission started.
    pub fn application_latency_ns(c: *const Completion) ?Time {
        if (c.outcome == .failure) return null;
        const started = c.http_started.?;
        assert(started >= c.dispatched);
        assert(started <= c.finished);
        return c.finished - started;
    }

    pub fn retry_after(c: *const Completion) ?[]const u8 {
        return if (c.retry_len) |len| c.retry[0..len] else null;
    }

    fn set_retry(c: *Completion, value: []const u8) !void {
        if (value.len > c.retry.len) return error.RetryAfterTooLong;
        @memcpy(c.retry[0..value.len], value);
        c.retry_len = @intCast(value.len);
    }

    fn fail(c: *Completion, err: anyerror) void {
        c.outcome = .{ .failure = err };
        c.length = 0;
    }
};

const Slot = struct {
    state: enum { free, running, ready } = .free,
    request: Request = undefined,
    deadline: Time = undefined,
    result: Completion = undefined,
    reply: ?*const Reply = null,
    stop: Io.Event = .unset,

    fn set_scripted_result(slot: *Slot, reply: ProvidedReply) void {
        slot.result.outcome = reply.outcome;
        if (reply.retry_after) |value| slot.result.set_retry(value) catch |err| {
            slot.result.fail(err);
            return;
        };
        if (reply.length > slot.request.response.len) {
            slot.result.fail(error.ResponseTooLarge);
        } else if (reply.outcome == .status) {
            slot.result.length = reply.length;
        }
    }
};

const Live = struct {
    client: std.http.Client,
    origin: Origin = .{},
    tasks: Io.Group = .init,
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
};

pub const Interrupt = enum { none, drain, cancel };
/// The source advances monotonically for the duration of a run.
pub const InterruptSource = *const fn () Interrupt;

pub const Backend = struct {
    allocator: std.mem.Allocator,
    slots: []Slot,
    last: Handle = 0,
    closed: ?Time = null,
    virtual: Time = 0,
    script: []const Reply = &.{},
    provider: ?ReplyProvider = null,
    live: ?Live = null,

    const Submission = union(enum) {
        busy,
        accepted: struct { handle: Handle, dispatched: Time },
    };

    const AttemptDeadline = union(enum) { absolute: Time, from_dispatch_ns: u64 };
    const AdmissionGuard = struct {
        cutoff: Time,
        interrupt: ?InterruptSource,
        observed: Interrupt,
    };

    fn init(allocator: std.mem.Allocator, capacity: usize) !Backend {
        if (capacity == 0) return error.EmptyPool;
        const slots = try allocator.alloc(Slot, capacity);
        @memset(slots, .{});
        return .{ .allocator = allocator, .slots = slots };
    }

    /// The caller lends the script and all referenced bytes until deinit.
    pub fn scripted(allocator: std.mem.Allocator, capacity: usize, script: []const Reply) !Backend {
        var backend = try init(allocator, capacity);
        backend.script = script;
        return backend;
    }

    /// Borrow the provider's context until deinit. Calls run on the simulation owner.
    pub fn scripted_provider(
        allocator: std.mem.Allocator,
        capacity: usize,
        provider: ReplyProvider,
    ) !Backend {
        var backend = try init(allocator, capacity);
        backend.provider = provider;
        return backend;
    }

    /// Use a thread-safe allocator. Each active attempt uses at most one supervisor
    /// and one HTTP task on the caller's long-lived Threaded runtime.
    pub fn network(allocator: std.mem.Allocator, capacity: usize, runtime: *Io.Threaded) !Backend {
        var backend = try init(allocator, capacity);
        errdefer allocator.free(backend.slots);
        backend.live = .{ .client = .{
            .allocator = allocator,
            .io = runtime.io(),
            .connection_pool = .{ .free_size = capacity },
        } };
        // Zig 0.17's lazy trust scan can race another worker's TLS handshake.
        // Publish the client only after both the roots and verification time are set.
        const client = &backend.live.?.client;
        errdefer client.deinit();
        const verification_time = Io.Clock.real.now(client.io);
        try client.ca_bundle.rescan(allocator, client.io, verification_time);
        client.now = verification_time;
        return backend;
    }

    pub const PrepareOptions = Origin.Options;

    /// Bind a fresh network backend to one origin before the profile clock starts.
    pub fn prepare(b: *Backend, url: []const u8, options: PrepareOptions) !void {
        if (b.closed != null) return error.Closed;
        const live = if (b.live) |*l| l else return error.NotNetworkBackend;
        if (b.last != 0 or live.origin.prepared()) return error.BackendBusy;
        live.origin = try Origin.init(url, options);
        errdefer live.origin = .{};
        try live.origin.prepare(&live.client, &live.tasks);
    }

    pub fn deinit(b: *Backend) void {
        assert(b.closed != null);
        for (b.slots) |slot| assert(slot.state == .free);
        if (b.live) |*live| {
            live.tasks.cancel(live.client.io);
            live.client.deinit();
        }
        b.allocator.free(b.slots);
        b.* = undefined;
    }

    pub fn now(b: *const Backend) Time {
        const live = if (b.live) |*l| l else return b.virtual;
        return Origin.deadline_clock.now(live.client.io).nanoseconds;
    }

    /// On acceptance lend immutable attempt data and exclusive response storage
    /// through collection. Busy and errors leave all ownership with the caller.
    pub fn trySubmit(b: *Backend, request: Request, deadline: Time) !Admission {
        return switch ((try b.submit(request, .{ .absolute = deadline }, null)).?) {
            .busy => .busy,
            .accepted => |accepted| .{ .accepted = accepted.handle },
        };
    }

    // The scheduler must recheck eligibility after taking the live mutex.
    // A missed cutoff leaves the attempt queued without consuming a handle.
    fn submit(
        b: *Backend,
        request: Request,
        timing: AttemptDeadline,
        guard: ?AdmissionGuard,
    ) !?Submission {
        if (b.closed != null) return error.Closed;
        if (b.live) |*l| l.mutex.lockUncancelable(l.client.io);
        defer if (b.live) |*l| l.mutex.unlock(l.client.io);
        const slot = for (b.slots) |*s| {
            if (s.state == .free) break s;
        } else return .busy;
        if (request.attempt.method == .GET and request.attempt.body.len != 0)
            return error.UnexpectedBody;
        if (b.live) |*l| try l.origin.check(request.attempt.url);
        const handle = try std.math.add(u64, b.last, 1);
        const start = b.now();
        if (guard) |g| {
            if (start >= g.cutoff) return null;
            if (g.interrupt) |read| {
                if (read() != g.observed) return null;
            }
        }
        const deadline = switch (timing) {
            .absolute => |time| time,
            .from_dispatch_ns => |timeout_ns| start +| timeout_ns,
        };
        slot.* = .{
            .state = .running,
            .request = request,
            .deadline = deadline,
            .result = .{
                .handle = handle,
                .dispatched = start,
                .finished = start,
                .outcome = .{ .failure = error.Timeout },
            },
        };
        errdefer slot.state = .free;
        if (b.live) |*l| {
            try l.tasks.concurrent(l.client.io, supervise, .{ b, slot });
        } else {
            try b.dispatch_scripted(slot, start);
        }
        b.last = handle;
        return .{ .accepted = .{ .handle = handle, .dispatched = start } };
    }

    fn dispatch_scripted(b: *Backend, slot: *Slot, start: Time) !void {
        const deadline = slot.deadline;
        if (start < deadline) slot.result.http_started = start;
        if (b.provider) |provider| {
            if (start >= deadline) return;
            const reply = try provider.provide(provider.context, &slot.request, start);
            slot.result.finished = @min(deadline, start +| reply.delay_ns);
            if (slot.result.finished < deadline) slot.set_scripted_result(reply);
            return;
        }

        if (b.script.len == 0 or !b.script[0].expected.matches(&slot.request.attempt))
            return error.UnexpectedRequest;
        slot.reply = &b.script[0];
        slot.result.finished = @max(start, @min(deadline, start +| b.script[0].delay_ns));
        b.script = b.script[1..];
    }

    pub fn close(b: *Backend) void {
        if (b.closed != null) return;
        if (b.live) |*l| l.mutex.lockUncancelable(l.client.io);
        defer if (b.live) |*l| l.mutex.unlock(l.client.io);
        b.closed = b.now();
        for (b.slots) |*s| {
            if (s.state != .running) continue;
            if (b.live) |*l| {
                s.stop.set(l.client.io);
            } else if (s.result.finished > b.virtual) {
                s.result.finished = b.virtual;
                s.result.fail(error.Canceled);
                s.result.retry_len = null;
                s.state = .ready;
            }
        }
    }

    pub fn next(b: *Backend, wake_at: Time) !?Completion {
        const live = if (b.live) |*l| l else return b.advance(wake_at);
        const io = live.client.io;
        try live.mutex.lock(io);
        defer live.mutex.unlock(io);
        while (true) {
            if (b.earliest(true)) |s| return collect(s);
            if (wake_at <= b.now()) return null;
            if (b.closed != null and b.earliest(false) == null) return null;
            live.ready.waitTimeout(io, &live.mutex, until(wake_at)) catch |err| switch (err) {
                error.Timeout => return null,
                error.Canceled => return err,
            };
        }
    }

    fn earliest(b: *Backend, ready_only: bool) ?*Slot {
        var best: ?*Slot = null;
        for (b.slots) |*s| {
            if (s.state == .free or (ready_only and s.state != .ready)) continue;
            if (best) |prev| {
                if (s.result.finished > prev.result.finished) continue;
                if (s.result.finished == prev.result.finished and
                    s.result.handle > prev.result.handle) continue;
            }
            best = s;
        }
        return best;
    }

    fn collect(s: *Slot) Completion {
        assert(s.state == .ready);
        assert(s.result.finished >= s.result.dispatched);
        s.state = .free;
        return s.result;
    }

    fn advance(b: *Backend, wake_at: Time) ?Completion {
        const pending = b.earliest(false);
        const wake = @max(wake_at, b.virtual);
        if (pending == null or pending.?.result.finished > wake) {
            if (b.closed == null) b.virtual = wake;
            return null;
        }
        const s = pending.?;
        b.virtual = s.result.finished;
        if (s.state == .ready) return collect(s);
        s.state = .ready;
        if (b.virtual >= s.deadline) return collect(s);
        if (s.reply) |reply| {
            s.set_scripted_result(.{
                .delay_ns = reply.delay_ns,
                .outcome = reply.outcome,
                .length = reply.body.len,
                .retry_after = reply.retry_after,
            });
            if (s.result.outcome == .status) {
                @memcpy(s.request.response[0..s.result.length], reply.body);
            }
        }
        return collect(s);
    }

    fn until(time: Time) Io.Timeout {
        return .{ .deadline = .{ .clock = Origin.deadline_clock, .raw = .{ .nanoseconds = time } } };
    }

    fn supervise(b: *Backend, s: *Slot) void {
        const l = &b.live.?;
        const io = l.client.io;
        var result = s.result;
        run(b, s, &result) catch |err| {
            // No worker started, so the supervisor owns the failure timestamp.
            result.finished = b.now();
            result.fail(err);
        };
        l.mutex.lockUncancelable(io);
        defer l.mutex.unlock(io);
        assert(s.state == .running);
        const cutoff = b.closed orelse std.math.maxInt(Time);
        if (result.finished >= @min(cutoff, s.deadline)) {
            result.fail(if (cutoff < s.deadline) error.Canceled else error.Timeout);
        }
        s.result = result;
        s.state = .ready;
        l.ready.signal(io);
    }

    fn run(b: *Backend, s: *Slot, result: *Completion) !void {
        const io = b.live.?.client.io;
        _ = try b.check_active(s);
        var worker = try io.concurrent(exchange, .{ b, s, result });
        s.stop.waitTimeout(io, until(s.deadline)) catch {};
        // Even cancellation must join before publishing the response buffer.
        worker.cancel(io) catch |err| result.fail(err);
    }

    fn check_active(b: *const Backend, s: *const Slot) !Time {
        if (s.stop.isSet()) return error.Canceled;
        const now_ns = b.now();
        if (now_ns >= s.deadline) return error.Timeout;
        return now_ns;
    }
};

fn exchange(b: *Backend, s: *Slot, result: *Completion) !void {
    const client = &b.live.?.client;
    var request: ?std.http.Client.Request = null;
    defer if (request) |*req| req.deinit();
    // Measure receipt before connection release and supervisor scheduling delays.
    defer {
        result.finished = b.now();
        s.stop.set(client.io);
    }
    _ = try b.check_active(s);
    const attempt = &s.request.attempt;
    const uri = try std.Uri.parse(attempt.url);
    const connection = try b.live.?.origin.acquire(client, &uri, s.deadline);
    request = client.request(switch (attempt.method) {
        .GET => .GET,
        .POST => .POST,
    }, uri, .{
        .connection = connection,
        .extra_headers = attempt.headers,
        .redirect_behavior = .unhandled,
        .handle_continue = false, // Apply the attempt deadline to every response head.
        .keep_alive = true,
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
    }) catch |err| {
        client.connection_pool.release(connection, client.io);
        return err;
    };
    const req = &request.?;
    errdefer if (req.connection) |conn| {
        conn.closing = true;
    };
    // Keep connection setup in the attempt budget but out of application latency.
    result.http_started = try b.check_active(s);
    if (attempt.method == .POST) {
        req.transfer_encoding = .{ .content_length = attempt.body.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(attempt.body);
        try body.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }
    try read_response(b, s, req, result);
}

fn read_response(
    b: *const Backend,
    s: *const Slot,
    req: *std.http.Client.Request,
    result: *Completion,
) !void {
    var response = while (true) {
        _ = try b.check_active(s);
        const received = try req.receiveHead(&.{});
        if (received.head.status.class() != .informational) break received;
        if (received.head.status == .switching_protocols) return error.HttpProtocolUpgradeUnsupported;
        // Interim responses end at the header terminator, so read the next head directly.
    };
    const buffer = s.request.response;
    result.outcome = .{ .status = @backingInt(response.head.status) };
    var headers = response.head.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "retry-after"))
            try result.set_retry(header.value);
    }
    if (response.head.status == .no_content or response.head.status == .not_modified) {
        // A 304 can describe the selected representation's length. Complete the
        // reader with zero bytes so Request.deinit cannot drain the next response.
        _ = req.reader.bodyReader(&.{}, .none, 0);
        return;
    }
    if (response.head.content_encoding != .identity) return error.HttpContentEncodingUnsupported;
    const length = switch (response.head.transfer_encoding) {
        .none => response.head.content_length,
        .chunked => null,
    };
    if ((length orelse 0) > buffer.len) return error.ResponseTooLarge;
    var transfer: [4096]u8 = undefined;
    const reader = response.reader(&transfer);
    result.length = try reader.readSliceShort(buffer);
    if (length) |expected| {
        if (result.length != expected) return error.TruncatedResponse;
    } else if (result.length == buffer.len) {
        var extra: [1]u8 = undefined;
        if (try reader.readSliceShort(&extra) != 0) return error.ResponseTooLarge;
    }
}

pub const Streams = struct {
    action: std.Random.Xoshiro256,
    think: std.Random.Xoshiro256,
    jitter: std.Random.Xoshiro256,

    pub fn init(seed: u64, user_id: u64) Streams {
        var mix = std.Random.SplitMix64.init(user_id);
        var purposes = std.Random.SplitMix64.init(seed ^ mix.next());
        return .{
            .action = .init(purposes.next()),
            .think = .init(purposes.next()),
            .jitter = .init(purposes.next()),
        };
    }
};

/// A single owner runs a finite profile against an idle backend. The scenario
/// owns participant state and lends immutable attempt bytes until its next event.
pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    backend: *Backend,
    config: Config,
    participants: []Participant,
    idle: Queue = .{},
    pending_waiters: Queue = .{},
    heap: []usize,
    timers: usize = 0,
    flights: []Flight,
    buffers: []u8,
    routes: []Route,
    cursor: usize = 0,
    phase_index: usize = 0,
    phase_start: Time = undefined,
    updated: Time = undefined,
    arrival_credit: u128 = token,
    phase_starts: u64 = 0,
    stats: Stats = .{},
    stop_reason: StopReason = .profile_complete,
    observer_error: ?anyerror = null,
    interrupt_observed: Interrupt = .none,
    interrupt_drain_active: bool = false,

    pub const Config = struct {
        capacity: u32,
        response_bytes: usize,
        model: enum { open, closed },
        phases: []const Phase,
        observer: ?*Observer = null,
        /// Optional final GET-only phase. Use phases.len for immediate shutdown.
        drain_index: ?usize = null,
        /// Borrowed counters shared across consecutive successful runs, including setup.
        workload: ?*Workload = null,
        /// Carry unused tokens (in billionths) from a preceding run without a new burst.
        initial_route_credit: ?[]const u128 = null,
        /// Return with the backend open if every participant retires before shutdown.
        keep_backend_open_on_retirement: bool = false,
        interrupt: ?InterruptSource = null,
        /// Override the early drain for setup, which has its own scheduled settle phase.
        interrupt_drain: ?Phase = null,
    };

    pub const StopReason = enum { profile_complete, unresolved_limit, attempt_limit, interrupted };
    const interrupt_poll_ns = 20 * std.time.ns_per_ms;

    /// The time available for GET-only observation if the host is interrupted now.
    pub const DrainBudget = union(enum) {
        none,
        available: u64,
        remaining: u64,

        pub const Observer = *const fn (DrainBudget) void;
    };

    pub const Workload = struct {
        pending_max: u32,
        unresolved_max: u64,
        attempts_max: u64,
        pending: u32 = 0,
        peak_pending: u32 = 0,
        unresolved: u64 = 0,
        attempts: u64 = 0,
        on_drain_budget: ?DrainBudget.Observer = null,
        observing: u32 = 0,
        drain_budget: DrainBudget = .none,

        pub fn start_operation(workload: *Workload) void {
            assert(workload.pending < workload.pending_max);
            workload.pending += 1;
            workload.peak_pending = @max(workload.peak_pending, workload.pending);
        }

        pub fn finish_operation(workload: *Workload, unresolved: bool) void {
            assert(workload.pending > 0);
            workload.pending -= 1;
            assert(workload.observing <= workload.pending);
            workload.unresolved += @intFromBool(unresolved);
        }

        fn start_observation(workload: *Workload) void {
            if (workload.on_drain_budget == null) return;
            assert(workload.observing < workload.pending);
            workload.observing += 1;
            if (workload.observing == 1) workload.publish_drain_budget();
        }

        pub fn finish_observation(workload: *Workload) void {
            if (workload.on_drain_budget == null) return;
            assert(workload.observing > 0);
            workload.observing -= 1;
            if (workload.observing == 0) workload.publish_drain_budget();
        }

        fn set_drain_budget(workload: *Workload, budget: DrainBudget) void {
            if (std.meta.eql(workload.drain_budget, budget)) return;
            workload.drain_budget = budget;
            if (workload.observing > 0) workload.publish_drain_budget();
        }

        fn publish_drain_budget(workload: *const Workload) void {
            const report = workload.on_drain_budget orelse return;
            report(if (workload.observing == 0) .none else workload.drain_budget);
        }
    };

    pub const Observer = struct {
        context: *anyopaque,
        interval_ns: u64,
        next_at: Time,
        on_event: *const fn (*anyopaque, *const Scheduler, Observation) anyerror!void,
    };

    pub const Observation = union(enum) { phase, progress: Time };

    pub const Phase = struct {
        duration_ns: u64,
        /// Active population (closed) or starts per second (open).
        demand: Ramp,
        routes: []const Budget,
    };

    pub const Budget = struct { rate: Ramp, burst: u32 };

    pub const Ramp = struct {
        start: u32,
        end: ?u32 = null,

        fn finish(r: Ramp) u32 {
            return r.end orelse r.start;
        }

        fn enabled(r: Ramp, elapsed: u64) bool {
            return r.start > 0 or (elapsed > 0 and r.finish() > 0);
        }

        fn population(r: Ramp, elapsed: u64, duration: u64) u32 {
            assert(elapsed <= duration);
            const sum = @as(u128, r.start) * (duration - elapsed) + @as(u128, r.finish()) * elapsed;
            return @intCast(sum / duration);
        }

        // Integrate from phase start in billionths of a token. Differencing
        // cumulative areas makes rounding independent of intervening wakes.
        fn area(r: Ramp, elapsed: u64, duration: u64) u128 {
            assert(elapsed <= duration);
            const base = @as(u128, r.start) * elapsed;
            if (r.start == r.finish()) return base;
            const delta = @as(i192, r.finish()) - r.start;
            const change = @divFloor(delta * elapsed * elapsed, 2 * @as(i192, duration));
            return @intCast(base + change);
        }

        // Find the first whole nanosecond with enough integrated credit.
        fn at_area(r: Ramp, duration: u64, needed: u128) u64 {
            if (r.start == 0 and r.finish() == 0) return duration;
            if (needed == 0) return @intFromBool(r.start == 0);
            if (r.start == r.finish()) return @intCast(@min(duration, div_ceil(needed, r.start)));
            var low: u64 = 1;
            var high = duration;
            while (low < high) {
                const mid = low + (high - low) / 2;
                if (r.area(mid, duration) >= needed) {
                    high = mid;
                } else {
                    low = mid + 1;
                }
            }
            return low;
        }
    };

    pub const Action = union(enum) {
        wake_at: Time,
        /// Retry admission in FIFO order, or recheck the decision at this deadline.
        wait_pending: Time,
        request: struct {
            route: usize,
            attempt: Attempt,
            /// Queue cutoff and default in-flight deadline.
            deadline: Time,
            /// Give the accepted exchange a separate timeout measured from dispatch.
            timeout_from_dispatch_ns: ?u64 = null,
            /// An accepted first POST makes this Operation eligible for drain observation.
            starts_observation: bool = false,
            /// Override the due time used to measure admission delay.
            due: ?Time = null,
        },
        /// End a visit and make the ID available for a later arrival.
        finish,
        /// Retire this ID for the remainder of the run.
        stop,
    };

    pub const Event = struct {
        id: usize,
        now: Time,
        due: Time,
        phase_index: usize,
        draining: bool = false,
        workload: ?*Workload = null,
        wait_for_pending: bool = false,
        kind: Kind,

        pub const Kind = union(enum) {
            arrival,
            timer,
            pending_ready,
            expired: usize,
            completion: struct {
                route: usize,
                result: *const Completion,
                body: []const u8,
            },
            shutdown,
        };
    };

    pub const Stats = struct {
        arrivals: u64 = 0,
        missed: u64 = 0,
        active: usize = 0,
        peak_active: usize = 0,
        in_flight: usize = 0,
        peak_in_flight: usize = 0,
    };

    pub const RouteStats = struct {
        scheduled: u64 = 0,
        dispatched: u64 = 0,
        completed: u64 = 0,
        failures: u64 = 0,
        expired: u64 = 0,
        unsent_at_shutdown: u64 = 0,
        queued: usize = 0,
        peak_queued: usize = 0,
        total_delay_ns: u128 = 0,
        max_delay_ns: Time = 0,
        total_application_ns: u128 = 0,
        max_application_ns: Time = 0,
    };

    const token = std.time.ns_per_s;
    const batch = 64;
    const Flight = struct { handle: Handle = 0, id: usize = undefined };
    const Route = struct {
        ready: Queue = .{},
        credit: u128 = 0,
        stats: RouteStats = .{},
    };
    const Participant = struct {
        state: enum { idle, timer, pending_wait, ready, running, stopped } = .idle,
        prev: ?usize = null,
        next: ?usize = null,
        due: Time = undefined,
        alarm: Time = undefined,
        index: usize = undefined,
        route: usize = undefined,
        attempt: Attempt = undefined,
        timeout_from_dispatch_ns: ?u64 = null,
        starts_observation: bool = false,
        post_in_flight_at: ?Time = null,
    };

    // Both idle IDs and ready requests use the participant's own links.
    // An expiry can unlink any queue entry without disturbing FIFO order.
    const Queue = struct {
        first: ?usize = null,
        last: ?usize = null,

        fn push(q: *Queue, people: []Participant, id: usize) void {
            const p = &people[id];
            assert(p.prev == null and p.next == null);
            p.prev = q.last;
            if (q.last) |last| people[last].next = id else q.first = id;
            q.last = id;
        }

        fn remove(q: *Queue, people: []Participant, id: usize) void {
            const p = &people[id];
            if (p.prev) |prev| people[prev].next = p.next else q.first = p.next;
            if (p.next) |next| people[next].prev = p.prev else q.last = p.prev;
            p.prev = null;
            p.next = null;
        }
    };

    fn div_ceil(numerator: u128, denominator: u32) u128 {
        assert(denominator > 0);
        return (numerator + denominator - 1) / denominator;
    }

    /// The backend, profile slices and observer context must outlive the scheduler.
    pub fn init(allocator: std.mem.Allocator, backend: *Backend, config: *const Config) !Scheduler {
        if (config.capacity == 0 or config.phases.len == 0) return error.InvalidProfile;
        if (config.workload) |workload| {
            if (config.drain_index == null) return error.InvalidProfile;
            if (workload.pending_max == 0 or workload.unresolved_max == 0 or
                workload.attempts_max == 0) return error.InvalidWorkloadLimits;
            assert(workload.pending == 0);
            assert(workload.attempts <= workload.attempts_max);
        }
        if (config.drain_index) |index| {
            if (index == 0 or index > config.phases.len) return error.InvalidProfile;
            if (index < config.phases.len) {
                if (index != config.phases.len - 1) return error.InvalidProfile;
                const demand = config.phases[index].demand;
                if (demand.start != 0 or demand.finish() != 0) return error.InvalidProfile;
            }
        }
        const count = config.phases[0].routes.len;
        if (count == 0) return error.InvalidProfile;
        if (config.interrupt != null and config.drain_index == null) return error.InvalidProfile;
        if (config.interrupt_drain) |phase| {
            if (config.interrupt == null or config.drain_index.? == config.phases.len or
                phase.demand.start != 0 or phase.demand.finish() != 0 or phase.routes.len != count)
                return error.InvalidProfile;
            for (phase.routes) |budget| {
                if (budget.burst == 0) return error.InvalidProfile;
            }
        }
        if (config.initial_route_credit) |credit| {
            if (credit.len != count) return error.InvalidProfile;
        }
        var duration: u64 = 0;
        for (config.phases) |phase| {
            if (phase.duration_ns == 0 or phase.routes.len != count) return error.InvalidProfile;
            duration = try std.math.add(u64, duration, phase.duration_ns);
            if (config.model == .open and @max(phase.demand.start, phase.demand.finish()) > token)
                return error.InvalidProfile;
            if (config.model == .closed and
                @max(phase.demand.start, phase.demand.finish()) > config.capacity)
                return error.InvalidProfile;
            for (phase.routes) |budget| {
                if (budget.burst == 0) return error.InvalidProfile;
            }
        }
        const participants = try allocator.alloc(Participant, config.capacity);
        errdefer allocator.free(participants);
        const heap = try allocator.alloc(usize, config.capacity);
        errdefer allocator.free(heap);
        const routes = try allocator.alloc(Route, count);
        errdefer allocator.free(routes);
        const flights = try allocator.alloc(Flight, backend.slots.len);
        errdefer allocator.free(flights);
        const size = try std.math.mul(usize, flights.len, config.response_bytes);
        const buffers = try allocator.alloc(u8, size);
        @memset(participants, .{});
        @memset(flights, .{});
        for (routes, config.phases[0].routes, 0..) |*route, budget, index| {
            const burst = @as(u128, budget.burst) * token;
            const credit = if (config.initial_route_credit) |initial| initial[index] else burst;
            route.* = .{ .credit = @min(burst, credit) };
        }
        var s: Scheduler = .{
            .allocator = allocator,
            .backend = backend,
            .config = config.*,
            .participants = participants,
            .heap = heap,
            .routes = routes,
            .flights = flights,
            .buffers = buffers,
        };
        for (0..participants.len) |id| s.idle.push(participants, id);
        return s;
    }

    pub fn deinit(s: *Scheduler) void {
        assert(s.stats.in_flight == 0);
        s.allocator.free(s.buffers);
        s.allocator.free(s.flights);
        s.allocator.free(s.routes);
        s.allocator.free(s.heap);
        s.allocator.free(s.participants);
        s.* = undefined;
    }

    fn before(s: *const Scheduler, a: usize, b: usize) bool {
        const x = s.participants[a].alarm;
        const y = s.participants[b].alarm;
        return if (x == y) a < b else x < y;
    }

    fn place(s: *Scheduler, index: usize, id: usize) void {
        assert(index < s.timers);
        s.heap[index] = id;
        s.participants[id].index = index;
    }

    fn sift_up(s: *Scheduler, start: usize, id: usize) void {
        var index = start;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (!s.before(id, s.heap[parent])) break;
            s.place(index, s.heap[parent]);
            index = parent;
        }
        s.place(index, id);
    }

    fn arm(s: *Scheduler, id: usize, alarm: Time) void {
        assert(s.timers < s.heap.len);
        s.participants[id].alarm = alarm;
        s.timers += 1;
        s.sift_up(s.timers - 1, id);
    }

    fn disarm(s: *Scheduler, id: usize) void {
        var index = s.participants[id].index;
        assert(index < s.timers);
        assert(s.heap[index] == id);
        s.timers -= 1;
        if (index == s.timers) return;
        const last = s.heap[s.timers];
        if (s.before(last, id)) return s.sift_up(index, last);
        while (index < s.timers / 2) {
            var child = index * 2 + 1;
            if (child + 1 < s.timers and s.before(s.heap[child + 1], s.heap[child])) {
                child += 1;
            }
            if (!s.before(s.heap[child], last)) break;
            s.place(index, s.heap[child]);
            index = child;
        }
        s.place(index, last);
    }

    fn current_phase(s: *const Scheduler) *const Phase {
        if (s.interrupt_drain_active) {
            assert(s.phase_index == s.config.drain_index.?);
            return &s.config.interrupt_drain.?;
        }
        return &s.config.phases[s.phase_index];
    }

    fn phase_elapsed(s: *const Scheduler) u64 {
        return @intCast(s.updated - s.phase_start);
    }

    fn planned(s: *const Scheduler, offset: u64) u64 {
        const current = s.current_phase();
        assert(offset < current.duration_ns);
        if (!current.demand.enabled(offset)) return 0;
        const area = current.demand.area(offset, current.duration_ns);
        return @intCast((s.arrival_credit + area) / token);
    }

    // Split even a late live wake across all intervening profile boundaries.
    // A start exactly on the boundary belongs to the new phase.
    fn update(s: *Scheduler, now: Time) bool {
        assert(now >= s.updated);
        while (s.phase_index < s.config.phases.len) {
            const current = s.current_phase();
            const duration = current.duration_ns;
            const from = s.phase_elapsed();
            s.updated = @min(now, s.phase_start + duration);
            const to = s.phase_elapsed();
            for (s.routes, current.routes) |*route, budget| {
                const added = budget.rate.area(to, duration) - budget.rate.area(from, duration);
                route.credit = @min(route.credit + added, @as(u128, budget.burst) * token);
            }
            if (to < duration) {
                s.report_drain_budget(now);
                if (s.config.model == .open and s.idle.first == null and to > 0) {
                    // Count overdue starts while the pool is still full. A start due
                    // now can use an ID released by a completion on this turn.
                    const starts = @max(s.phase_starts, s.planned(to - 1));
                    s.stats.missed += starts - s.phase_starts;
                    s.phase_starts = starts;
                }
                return true;
            }
            if (s.config.model == .open) {
                const starts = s.planned(duration - 1);
                s.stats.missed += starts - s.phase_starts;
                s.arrival_credit += current.demand.area(duration, duration);
                s.arrival_credit -|= @as(u128, starts) * token;
                s.phase_starts = 0;
            }
            s.phase_start = s.updated;
            s.phase_index += 1;
            s.interrupt_drain_active = false;
            s.report_drain_budget(now);
            if (s.phase_index == s.config.phases.len) {
                if (s.phase_index == s.config.drain_index) s.observe_phase();
                break;
            }
            s.observe_phase();
        }
        return false;
    }

    fn next_arrival(s: *const Scheduler) Time {
        const current = s.current_phase();
        const duration = current.duration_ns;
        // With no free ID, update() accounts for missed starts at the next wake.
        if (s.idle.first == null) return s.phase_start + duration;
        const demand = current.demand;
        if (s.config.model == .open) {
            const required = (@as(u128, s.phase_starts) + 1) * token -| s.arrival_credit;
            return s.phase_start + demand.at_area(duration, required);
        }
        const active = s.stats.active;
        if (active >= @max(demand.start, demand.finish())) {
            return s.phase_start + duration;
        }
        if (active < demand.population(s.phase_elapsed(), duration)) return s.updated;
        if (demand.finish() <= demand.start) return s.phase_start + duration;
        const delta = @as(u128, active + 1 - demand.start) * duration;
        const offset: u64 = @intCast(div_ceil(delta, demand.finish() - demand.start));
        return s.phase_start + offset;
    }

    fn admit(s: *Scheduler, scenario: anytype) !void {
        const open = s.config.model == .open;
        const current = s.current_phase();
        const target = if (open)
            s.planned(s.phase_elapsed())
        else
            current.demand.population(s.phase_elapsed(), current.duration_ns);
        const count = target -| (if (open) s.phase_starts else s.stats.active);
        for (0..@min(count, batch)) |_| {
            if (s.interrupt_pending()) break;
            const id = s.idle.first orelse {
                if (open) {
                    s.stats.missed += target - s.phase_starts;
                    s.phase_starts = target;
                }
                break;
            };
            const p = &s.participants[id];
            assert(p.state == .idle);
            p.due = s.next_arrival();
            assert(p.due <= s.updated);
            s.idle.remove(s.participants, id);
            if (open) s.phase_starts += 1;
            s.stats.arrivals += 1;
            s.stats.active += 1;
            s.stats.peak_active = @max(s.stats.peak_active, s.stats.active);
            try s.deliver(id, .arrival, scenario);
            if (s.draining()) break;
        }
    }

    fn draining(s: *const Scheduler) bool {
        return s.phase_index >= (s.config.drain_index orelse return false);
    }

    fn report_drain_budget(s: *const Scheduler, now: Time) void {
        const workload = s.config.workload orelse return;
        if (workload.on_drain_budget == null) return;
        const drain_index = s.config.drain_index orelse return;
        if (s.phase_index == s.config.phases.len or
            (s.attempt_limit_reached() and s.stats.in_flight == 0))
        {
            return workload.set_drain_budget(.none);
        }
        if (s.draining()) {
            const end = s.phase_start + s.current_phase().duration_ns;
            return workload.set_drain_budget(if (now >= end) .none else .{
                .remaining = @intCast(end - now),
            });
        }
        const duration_ns = if (s.config.interrupt_drain) |phase|
            phase.duration_ns
        else if (drain_index < s.config.phases.len)
            s.config.phases[drain_index].duration_ns
        else
            0;
        workload.set_drain_budget(.{ .available = duration_ns });
    }

    fn clear_drain_budget(s: *const Scheduler) void {
        if (s.config.workload) |workload| workload.set_drain_budget(.none);
    }

    fn check_workload(s: *Scheduler) void {
        const workload = s.config.workload orelse return;
        if (s.interrupt_observed != .none) return;
        if (workload.attempts == workload.attempts_max) {
            s.stop_reason = .attempt_limit;
        } else if (!s.draining() and workload.unresolved >= workload.unresolved_max) {
            s.stop_reason = .unresolved_limit;
        }
        if (s.stop_reason == .profile_complete or s.draining()) return;

        // Spend only the configured drain interval, starting at the early cutoff.
        s.phase_index = s.config.drain_index.?;
        s.phase_start = s.updated;
        s.phase_starts = 0;
        s.report_drain_budget(s.updated);
        s.observe_phase();
    }

    fn interrupt_level(s: *const Scheduler) Interrupt {
        const read = s.config.interrupt orelse return .none;
        return read();
    }

    fn interrupt_pending(s: *const Scheduler) bool {
        return s.interrupt_level() != s.interrupt_observed;
    }

    fn update_interrupt(s: *Scheduler) bool {
        const running = s.update(s.backend.now());
        const level = s.interrupt_level();
        if (level == s.interrupt_observed) return running;
        assert(@backingInt(level) > @backingInt(s.interrupt_observed));
        s.stop_reason = .interrupted;
        if (!s.draining()) {
            assert(s.interrupt_observed == .none);
            s.phase_index = s.config.drain_index.?;
            s.phase_start = s.updated;
            s.phase_starts = 0;
            s.interrupt_drain_active = s.config.interrupt_drain != null;
            s.report_drain_budget(s.updated);
            if (level == .drain) s.observe_phase();
        }
        // The owner may receive another interrupt during the drain announcement.
        s.interrupt_observed = s.interrupt_level();
        return running and s.interrupt_observed != .cancel and
            s.phase_index < s.config.phases.len and s.current_phase().duration_ns > 0;
    }

    fn attempt_limit_reached(s: *const Scheduler) bool {
        const workload = s.config.workload orelse return false;
        return workload.attempts == workload.attempts_max;
    }

    fn observe_phase(s: *Scheduler) void {
        const observer = s.config.observer orelse return;
        if (s.observer_error != null) return;
        // A completion already collected by the caller must be delivered before returning.
        observer.on_event(observer.context, s, .phase) catch |err| {
            s.observer_error = err;
        };
    }

    fn observe_progress(s: *const Scheduler, now: Time) !void {
        const observer = s.config.observer orelse return;
        if (now < observer.next_at) return;
        assert(observer.interval_ns > 0);
        observer.next_at = now +| observer.interval_ns;
        try observer.on_event(observer.context, s, .{ .progress = now });
    }

    fn receive(s: *Scheduler, wake_at: Time) !?Completion {
        const observer = s.config.observer;
        const poll_interrupt = s.config.interrupt != null and s.backend.live != null;
        while (true) {
            if (s.interrupt_pending()) return null;
            var wait_until = @min(wake_at, if (observer) |o| o.next_at else wake_at);
            if (poll_interrupt) wait_until = @min(wait_until, s.backend.now() +| interrupt_poll_ns);
            const done = try s.backend.next(wait_until);
            if (done != null) return done;
            const now = s.backend.now();
            if (now >= wake_at or s.interrupt_pending() or s.backend.closed != null) {
                return null;
            }
            // A progress-only wake leaves rate credit, timers and dispatch ordering untouched.
            try s.observe_progress(now);
        }
    }

    pub fn missed_at(s: *const Scheduler, now: Time) u64 {
        if (s.config.model != .open or s.idle.first != null) return s.stats.missed;
        if (s.phase_index == s.config.phases.len) return s.stats.missed;
        assert(now >= s.phase_start);
        const current = s.current_phase();
        const elapsed: u64 = @intCast(@min(now - s.phase_start, current.duration_ns));
        if (elapsed == 0) return s.stats.missed;
        return s.stats.missed + (s.planned(elapsed - 1) -| s.phase_starts);
    }

    // Return queued writes before their owners replan. Wake timers early so a
    // sleeping participant can retire or restore its existing observation alarm.
    fn begin_drain(s: *Scheduler, scenario: anytype) !void {
        assert(s.draining());
        for (s.participants, 0..) |*p, id| {
            if (s.interrupt_level() == .cancel) break;
            switch (p.state) {
                .ready => {
                    if (p.attempt.method == .GET) continue;
                    s.dequeue(id);
                    s.routes[p.route].stats.unsent_at_shutdown += 1;
                    try s.deliver(id, .{ .expired = p.route }, scenario);
                },
                .timer => {
                    s.disarm(id);
                    try s.deliver(id, .timer, scenario);
                },
                .pending_wait => {
                    s.dequeue_waiter(id);
                    try s.deliver(id, .timer, scenario);
                },
                .idle, .running, .stopped => {},
            }
        }
    }

    fn deliver(s: *Scheduler, id: usize, kind: Event.Kind, scenario: anytype) !void {
        const p = &s.participants[id];
        const wait_for_pending = if (s.config.workload) |workload|
            workload.pending == workload.pending_max or
                (kind != .pending_ready and s.pending_waiters.first != null)
        else
            false;
        const event: Event = .{
            .id = id,
            .now = s.updated,
            .due = p.due,
            .phase_index = @min(s.phase_index, s.config.phases.len - 1),
            .draining = s.draining(),
            .workload = s.config.workload,
            .wait_for_pending = wait_for_pending,
            .kind = kind,
        };
        const action: Action = try scenario.step(&event);
        if (s.backend.closed != null) return;
        s.check_workload();
        switch (action) {
            .stop, .finish => {
                s.stats.active -= 1;
                p.state = if (action == .stop) .stopped else .idle;
                if (p.state == .idle) s.idle.push(s.participants, id);
            },
            .wake_at => |time| {
                p.state = .timer;
                p.due = time;
                s.arm(id, time);
            },
            .wait_pending => |deadline| {
                assert(wait_for_pending);
                assert(!event.draining);
                assert(deadline > s.updated);
                p.state = .pending_wait;
                s.pending_waiters.push(s.participants, id);
                s.arm(id, deadline);
            },
            .request => |request| {
                if (event.draining and request.attempt.method != .GET)
                    return error.InvalidDrainRequest;
                if (request.route >= s.routes.len) return error.InvalidRoute;
                p.state = .ready;
                p.route = request.route;
                p.attempt = request.attempt;
                p.timeout_from_dispatch_ns = request.timeout_from_dispatch_ns;
                p.starts_observation = request.starts_observation;
                if (request.due) |due| {
                    assert(due <= event.now);
                    p.due = due;
                } else if (kind == .completion or kind == .expired) {
                    p.due = event.now;
                }
                const route = &s.routes[p.route];
                route.ready.push(s.participants, id);
                route.stats.scheduled += 1;
                route.stats.queued += 1;
                route.stats.peak_queued = @max(route.stats.peak_queued, route.stats.queued);
                s.arm(id, request.deadline);
            },
        }
    }

    fn dequeue(s: *Scheduler, id: usize) void {
        const p = &s.participants[id];
        assert(p.state == .ready);
        const route = &s.routes[p.route];
        route.ready.remove(s.participants, id);
        route.stats.queued -= 1;
        s.disarm(id);
    }

    fn dequeue_waiter(s: *Scheduler, id: usize) void {
        assert(s.participants[id].state == .pending_wait);
        s.pending_waiters.remove(s.participants, id);
        s.disarm(id);
    }

    fn wake(s: *Scheduler, scenario: anytype) !void {
        for (0..batch) |_| {
            if (s.interrupt_pending()) break;
            if (s.timers == 0) break;
            const id = s.heap[0];
            const p = &s.participants[id];
            if (p.alarm > s.updated) break;
            switch (p.state) {
                .ready => {
                    s.dequeue(id);
                    s.routes[p.route].stats.expired += 1;
                    try s.deliver(id, .{ .expired = p.route }, scenario);
                },
                .timer => {
                    s.disarm(id);
                    try s.deliver(id, .timer, scenario);
                },
                .pending_wait => {
                    s.dequeue_waiter(id);
                    try s.deliver(id, .timer, scenario);
                },
                else => unreachable,
            }
        }
    }

    fn wake_pending(s: *Scheduler, scenario: anytype) !void {
        const workload = s.config.workload orelse return;
        for (0..batch) |_| {
            if (s.interrupt_pending()) break;
            if (workload.pending == workload.pending_max) break;
            const id = s.pending_waiters.first orelse break;
            // The timer batch can leave expired waiters for the next turn.
            if (s.participants[id].alarm <= s.updated) break;
            s.dequeue_waiter(id);
            try s.deliver(id, .pending_ready, scenario);
            if (s.draining()) break;
        }
    }

    fn buffer(s: *Scheduler, index: usize) []u8 {
        const size = s.config.response_bytes;
        return s.buffers[index * size ..][0..size];
    }

    fn eligible(s: *const Scheduler) ?usize {
        for (0..s.routes.len) |offset| {
            const index = (s.cursor + offset) % s.routes.len;
            const route = &s.routes[index];
            const id = route.ready.first orelse continue;
            if (s.participants[id].alarm <= s.updated) continue;
            if (route.credit < token) continue;
            if (s.current_phase().routes[index].rate.enabled(s.phase_elapsed())) return id;
        }
        return null;
    }

    fn dispatch(s: *Scheduler) !void {
        assert(!s.attempt_limit_reached());
        var submitted: usize = 0;
        for (s.flights, 0..) |*flight, index| {
            if (submitted == batch) break;
            if (s.interrupt_pending()) break;
            if (flight.handle != 0) continue;
            const now = s.backend.now();
            const boundary = s.phase_start + s.current_phase().duration_ns;
            if (now >= boundary) break;
            const running = s.update(now);
            assert(running);
            const id = s.eligible() orelse break;
            const p = &s.participants[id];
            assert(p.alarm > now);
            assert(!s.draining() or p.attempt.method == .GET);
            const timing: Backend.AttemptDeadline = if (p.timeout_from_dispatch_ns) |timeout_ns|
                .{ .from_dispatch_ns = timeout_ns }
            else
                .{ .absolute = p.alarm };
            const admission = try s.backend.submit(.{
                .attempt = p.attempt,
                .response = s.buffer(index),
            }, timing, .{
                .cutoff = @min(boundary, p.alarm),
                .interrupt = s.config.interrupt,
                .observed = s.interrupt_observed,
            }) orelse break;
            if (admission == .busy) break;
            const accepted = admission.accepted;
            assert(accepted.dispatched >= now);
            assert(accepted.dispatched < boundary);
            assert(accepted.dispatched < p.alarm);
            // Refill up to the burst limit before charging at the backend's dispatch time.
            if (accepted.dispatched > now) {
                const running_at_dispatch = s.update(accepted.dispatched);
                assert(running_at_dispatch);
            }
            flight.* = .{ .handle = accepted.handle, .id = id };
            s.dequeue(id);
            p.state = .running;
            if (p.attempt.method == .POST) p.post_in_flight_at = accepted.dispatched;
            const route = &s.routes[p.route];
            route.credit -= token;
            route.stats.dispatched += 1;
            s.cursor = (p.route + 1) % s.routes.len;
            s.stats.in_flight += 1;
            s.stats.peak_in_flight = @max(s.stats.peak_in_flight, s.stats.in_flight);
            submitted += 1;
            if (s.config.workload) |workload| {
                // Only a successful admission spends the shared budget.
                if (p.starts_observation) {
                    assert(p.attempt.method == .POST);
                    workload.start_observation();
                }
                assert(workload.attempts < workload.attempts_max);
                workload.attempts += 1;
                if (workload.attempts == workload.attempts_max) {
                    s.check_workload();
                    break;
                }
            }
        }
    }

    fn next_wake(s: *const Scheduler) Time {
        const current = s.current_phase();
        const duration = current.duration_ns;
        var next = s.next_arrival();
        if (s.pending_waiters.first != null) {
            const workload = s.config.workload.?;
            if (workload.pending < workload.pending_max) return s.updated;
        }
        if (s.timers > 0) next = @min(next, s.participants[s.heap[0]].alarm);
        if (s.stats.in_flight == s.flights.len) return next;
        for (s.routes, current.routes) |route, budget| {
            if (route.ready.first == null) continue;
            const area = budget.rate.area(s.phase_elapsed(), duration);
            const needed = area + (token -| route.credit);
            const offset = budget.rate.at_area(duration, needed);
            next = @min(next, s.phase_start + offset);
        }
        return next;
    }

    fn complete(s: *Scheduler, result: *const Completion, scenario: anytype) !void {
        for (s.flights, 0..) |*flight, index| {
            if (flight.handle != result.handle) continue;
            const id = flight.id;
            const p = &s.participants[id];
            assert(p.state == .running);
            assert(p.due <= result.dispatched);
            flight.handle = 0;
            p.post_in_flight_at = null;
            s.stats.in_flight -= 1;
            if (s.stats.in_flight == 0 and s.attempt_limit_reached()) s.clear_drain_budget();
            const stats = &s.routes[p.route].stats;
            stats.completed += 1;
            if (result.application_latency_ns()) |latency| {
                stats.total_application_ns += @intCast(latency);
                stats.max_application_ns = @max(stats.max_application_ns, latency);
            } else {
                stats.failures += 1;
            }
            const delay = result.dispatched - p.due;
            stats.total_delay_ns += @intCast(delay);
            stats.max_delay_ns = @max(stats.max_delay_ns, delay);
            try s.deliver(id, .{ .completion = .{
                .route = p.route,
                .result = result,
                .body = s.buffer(index)[0..result.length],
            } }, scenario);
            return;
        }
        unreachable; // The scheduler exclusively owns the backend during a run.
    }

    fn shutdown(s: *Scheduler, scenario: anytype) !void {
        s.clear_drain_budget();
        s.backend.close();
        while (s.stats.in_flight > 0) {
            const done = try s.backend.next(s.backend.now() +| std.time.ns_per_s) orelse continue;
            s.updated = s.backend.now();
            try s.complete(&done, scenario);
        }
        for (s.participants, 0..) |*p, id| {
            switch (p.state) {
                .idle, .stopped => continue,
                .ready => {
                    s.dequeue(id);
                    s.routes[p.route].stats.unsent_at_shutdown += 1;
                },
                .timer => s.disarm(id),
                .pending_wait => s.dequeue_waiter(id),
                .running => {},
            }
            try s.deliver(id, .shutdown, scenario);
            p.state = .stopped;
            s.stats.active -= 1;
        }
        assert(s.stats.active == 0);
        assert(s.timers == 0);
        assert(s.pending_waiters.first == null);
        if (s.config.workload) |workload| assert(workload.pending == 0);
    }

    // Even after a scenario or I/O error, join workers before returning
    // borrowed request data and freeing the response pool.
    fn abort(s: *Scheduler) void {
        s.clear_drain_budget();
        s.backend.close();
        const io = if (s.backend.live) |*live| live.client.io else null;
        const protection = if (io) |runtime| runtime.swapCancelProtection(.blocked) else null;
        defer if (io) |runtime| {
            _ = runtime.swapCancelProtection(protection.?);
        };
        while (s.stats.in_flight > 0) {
            const done = s.backend.next(s.backend.now() +| std.time.ns_per_s) catch unreachable;
            if (done != null) s.stats.in_flight -= 1;
        }
    }

    pub fn route_credit(s: *const Scheduler, index: usize) u128 {
        return s.routes[index].credit;
    }

    /// After an error, identify a POST whose completion was discarded during abort.
    pub fn interrupted_post_at(s: *const Scheduler, id: usize) ?Time {
        return s.participants[id].post_in_flight_at;
    }

    /// Drives scenario.step(*const Event) !Action serially. The backend is drained
    /// and closed unless configured to return after all participants retire.
    pub fn run(s: *Scheduler, scenario: anytype) !void {
        if (s.backend.closed != null) return error.Closed;
        {
            if (s.backend.live) |*live| live.mutex.lockUncancelable(live.client.io);
            defer if (s.backend.live) |*live| live.mutex.unlock(live.client.io);
            for (s.backend.slots) |*slot| {
                if (slot.state != .free) return error.BackendBusy;
            }
        }
        errdefer s.abort();
        defer s.clear_drain_budget();
        s.phase_start = s.backend.now();
        s.updated = s.phase_start;
        s.report_drain_budget(s.updated);
        s.observe_phase();
        s.check_workload();
        if (s.observer_error) |err| return err;
        var stalled_turns: usize = 0;
        var wake_at = s.updated;
        var drain_started = false;
        while (true) {
            const previous = s.updated;
            var completed_request = false;
            for (0..batch) |_| {
                const done = try s.receive(wake_at) orelse break;
                if (!s.update_interrupt()) {
                    s.clear_drain_budget();
                    s.backend.close();
                    // The profile clock stops at the cutoff, but this completion may be newer.
                    s.updated = s.backend.now();
                }
                try s.complete(&done, scenario);
                completed_request = true;
                if (s.observer_error) |err| return err;
                if (s.backend.closed != null) return s.shutdown(scenario);
                wake_at = s.updated;
            }
            if (!s.interrupt_pending() and s.retired()) return;
            const running = s.update_interrupt();
            if (s.observer_error) |err| return err;
            if (!running) return s.shutdown(scenario);
            try s.observe_progress(s.updated);
            if (s.attempt_limit_reached()) {
                // Allow accepted attempts to complete without extending the drain cutoff.
                if (s.stats.in_flight == 0) return s.shutdown(scenario);
                wake_at = s.phase_start + s.current_phase().duration_ns;
                continue;
            }
            if (s.draining()) {
                if (!drain_started) try s.begin_drain(scenario);
                drain_started = true;
            } else {
                try s.admit(scenario);
            }
            try s.wake(scenario);
            if (!s.draining()) try s.wake_pending(scenario);
            if (s.interrupt_pending()) {
                wake_at = s.updated;
                continue;
            }
            if (s.retired()) return;
            if (s.draining() and !drain_started) {
                wake_at = s.updated;
                continue;
            }
            if (drain_started and s.stats.active == 0) return s.shutdown(scenario);
            try s.dispatch();
            if (s.observer_error) |err| return err;
            wake_at = if (s.attempt_limit_reached()) s.updated else s.next_wake();

            // Bound same-time callback loops while allowing zero-delay HTTP work to finish.
            stalled_turns = if (completed_request or s.updated != previous) 0 else stalled_turns + 1;
            if (stalled_turns > batch * s.participants.len) return error.NoProgress;
        }
    }

    fn retired(s: *const Scheduler) bool {
        if (s.interrupt_observed != .none) return false;
        if (!s.config.keep_backend_open_on_retirement or s.idle.first != null or s.stats.active > 0)
            return false;
        assert(s.stats.in_flight == 0);
        if (s.config.workload) |workload| assert(workload.pending == 0);
        return true;
    }
};
