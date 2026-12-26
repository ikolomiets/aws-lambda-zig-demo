//! Drives one Operations API lifecycle on the scheduler thread.
//! All deadlines use the HTTP backend's monotonic clock.
const std = @import("std");
const http = @import("load_http");
const operation = @import("operation");
const assert = std.debug.assert;
const ns_per_s = std.time.ns_per_s;
const Time = http.Time;
const Event = http.Scheduler.Event;

pub const PendingOperation = struct {
    allocator: std.mem.Allocator,
    policy: Policy,
    submission_url: []const u8,
    query_url: []const u8,
    headers: []const std.http.Header,
    original_request: []const u8,
    uuid: u128,
    tenant: []const u8,
    name: []const u8,
    expected_hash: [32]u8,

    started_at: Time,
    first_post_at: ?Time = null,
    observation_deadline: ?Time = null,
    recovery_post_deadline: ?Time = null,
    post_count: u32 = 0,
    get_count: u32 = 0,
    acceptance_observed: bool = false,
    publication_uncertain: bool = false,
    recovery_post_sent: bool = false,
    draining: bool = false,

    phase: Phase,
    next_attempt_at: Time,
    recovery_not_before: ?Time = null,
    recovery_observations: u8 = 0,
    backoff_ns: u64 = 0,

    const Phase = union(enum) { ready: AttemptKind, queued: AttemptKind, finished };
    const AttemptKind = enum { submit, query, recover };
    const recovery_observations_min = 2;
    const retention_ns = operation.ttl_seconds * ns_per_s;

    pub const Policy = struct {
        routes: struct { post: usize, get: usize },
        admission_timeout_ns: u64,
        observation_timeout_ns: u64,
        attempt_timeout_ns: u64,
        poll_interval_ns: u64,
        poll_jitter_ns: u64 = 0,
        backoff_initial_ns: u64,
        backoff_max_ns: u64,
        post_count_max: u32,
        get_count_max: u32,
        recovery: ?Recovery = null,
        clock: ?ClockAnchor = null,

        pub fn validate(policy: *const Policy, start: Options.Start) error{InvalidPolicy}!void {
            if (policy.admission_timeout_ns == 0 or policy.observation_timeout_ns == 0 or
                policy.attempt_timeout_ns == 0 or policy.poll_interval_ns == 0 or
                policy.backoff_initial_ns == 0 or policy.backoff_initial_ns > policy.backoff_max_ns or
                policy.get_count_max == 0 or (start == .submit and policy.post_count_max == 0))
            {
                return error.InvalidPolicy;
            }
            if (policy.recovery) |recovery| {
                if (recovery.grace_ns == 0) return error.InvalidPolicy;
            }
        }
    };

    pub const Recovery = struct {
        grace_ns: u64,
        /// A scenario can supply a fixed boundary, a window from first dispatch, or both.
        domain_deadline: ?Time = null,
        domain_window_ns: ?u64 = null,
    };

    /// A wall-clock and monotonic sample from the same instant.
    pub const ClockAnchor = struct {
        unix_ns: i96,
        monotonic: Time,

        pub fn monotonic_at(anchor: ClockAnchor, unix_ns: i96) Time {
            return anchor.monotonic +| (unix_ns -| anchor.unix_ns);
        }

        pub fn unix_at(anchor: ClockAnchor, monotonic: Time) i96 {
            return anchor.unix_ns +| (monotonic -| anchor.monotonic);
        }
    };

    pub const Options = struct {
        /// Borrow the URL and headers, including their bytes, until deinit.
        submission_url: []const u8,
        headers: []const std.http.Header = &.{},
        tenant: []const u8,
        /// The Operation input JSON. Init owns a byte-for-byte copy.
        request: []const u8,
        started_at: Time,
        policy: Policy,
        /// Observe an earlier uncertain submission whose original dispatch time is unknown.
        start: Start = .submit,

        pub const Start = enum { submit, observe };
    };

    pub const Decision = union(enum) {
        action: http.Scheduler.Action,
        result: operation.Completion,
        stopped: Stop,
    };

    pub const Stop = struct {
        /// Server work may still be pending or its Result unavailable.
        unresolved: bool,
        reason: Reason,

        pub const Reason = union(enum) {
            admission_deadline,
            observation_deadline,
            post_budget,
            get_budget,
            missing_after_acceptance,
            rejected: u16,
            authentication_failed,
            identity_conflict,
            invalid_view: anyerror,
            invalid_result: anyerror,
            unexpected_status: u16,
            unsent,
            shutdown,
        };
    };

    pub fn init(allocator: std.mem.Allocator, options: *const Options) !PendingOperation {
        const policy = &options.policy;
        try policy.validate(options.start);
        const uri = std.Uri.parse(options.submission_url) catch return error.InvalidSubmissionUrl;
        if (uri.host == null or uri.user != null or uri.password != null or
            uri.query != null or uri.fragment != null or uri.path.isEmpty() or
            !std.mem.endsWith(u8, options.submission_url, "/operations") or
            !(std.mem.eql(u8, uri.scheme, "https") or std.mem.eql(u8, uri.scheme, "http")))
        {
            return error.InvalidSubmissionUrl;
        }

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const input = try operation.parseInputJSON(scratch.allocator(), options.request, .{
            .tenant = options.tenant,
            .now = 0, // Only the identity from the parsed input is used.
        });
        var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
        const uuid = operation.uuidToString(input.id, &uuid_buffer);
        const query_url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{
            options.submission_url, uuid,
        });
        errdefer allocator.free(query_url);
        const request = try allocator.dupe(u8, options.request);
        errdefer allocator.free(request);
        const tenant = try allocator.dupe(u8, input.tenant);
        errdefer allocator.free(tenant);
        const name = try allocator.dupe(u8, input.name);

        const query_only = options.start == .observe;
        return .{
            .allocator = allocator,
            .policy = policy.*,
            .submission_url = options.submission_url,
            .query_url = query_url,
            .headers = options.headers,
            .original_request = request,
            .uuid = input.id,
            .tenant = tenant,
            .name = name,
            .expected_hash = input.hash.?,
            .started_at = options.started_at,
            .observation_deadline = if (query_only)
                options.started_at +| policy.observation_timeout_ns
            else
                null,
            .publication_uncertain = query_only,
            .phase = .{ .ready = if (query_only) .query else .submit },
            .next_attempt_at = options.started_at,
        };
    }

    /// Call after the scheduler has released the Operation's attempt bytes.
    pub fn deinit(self: *PendingOperation) void {
        self.allocator.free(self.name);
        self.allocator.free(self.tenant);
        self.allocator.free(self.original_request);
        self.allocator.free(self.query_url);
        self.* = undefined;
    }

    /// Pass the participant's jitter stream and a callback-scoped arena.
    /// The terminal Result is arena-owned. Copy anything needed after the callback.
    pub fn advance(
        self: *PendingOperation,
        arena: std.mem.Allocator,
        event: *const Event,
        jitter: std.Random,
    ) error{OutOfMemory}!Decision {
        if (self.phase == .finished) return .{ .action = .stop };
        assert(event.now >= self.started_at);
        if (event.draining) {
            self.draining = true;
            // Only a completion can account for an accepted first POST.
            if (event.kind != .completion and self.observation_deadline == null)
                return self.stop(.unsent);
        }
        switch (event.kind) {
            .arrival, .timer, .pending_ready => return self.plan(self.phase.ready, event.now),
            .expired => |route_index| {
                const kind = self.phase.queued;
                assert(route_index == self.route(kind));
                return self.plan(kind, event.now);
            },
            .completion => |done| {
                const kind = self.phase.queued;
                assert(done.route == self.route(kind));
                assert(done.body.len == done.result.length);
                assert(event.now >= done.result.finished);
                return self.complete(arena, event.now, done.result, done.body, jitter);
            },
            .shutdown => return self.stop(.shutdown),
        }
    }

    fn plan(self: *PendingOperation, requested: AttemptKind, now: Time) Decision {
        const admission_deadline = self.started_at +| self.policy.admission_timeout_ns;
        const deadline = self.observation_deadline orelse admission_deadline;
        const awaiting_first_post = self.observation_deadline == null;
        if (now >= deadline) {
            return self.stop(if (awaiting_first_post)
                .admission_deadline
            else
                .observation_deadline);
        }
        var kind: AttemptKind = if (self.draining) .query else requested;
        if (kind == .recover and now >= self.recovery_post_deadline.?) {
            kind = .query;
            self.next_attempt_at = now;
        }
        if (kind == .query and self.get_count == self.policy.get_count_max) {
            return self.stop(.get_budget);
        }
        if (kind != .query and self.post_count == self.policy.post_count_max) {
            return self.stop(.post_budget);
        }
        if (self.next_attempt_at > now) {
            self.phase = .{ .ready = kind };
            return .{ .action = .{ .wake_at = @min(self.next_attempt_at, deadline) } };
        }

        const cutoff = if (kind == .recover) self.recovery_post_deadline.? else deadline;
        const timeout_ns = @min(self.policy.attempt_timeout_ns, self.policy.observation_timeout_ns);
        const queue_deadline = @min(cutoff, now +| timeout_ns);
        assert(queue_deadline > now);
        self.phase = .{ .queued = kind };
        return .{
            .action = .{
                .request = .{
                    .route = self.route(kind),
                    .deadline = queue_deadline,
                    // The observation clock for the first POST starts at dispatch.
                    .timeout_from_dispatch_ns = if (awaiting_first_post) timeout_ns else null,
                    .starts_observation = awaiting_first_post,
                    .due = self.next_attempt_at,
                    .attempt = .{
                        .method = if (kind == .query) .GET else .POST,
                        .url = if (kind == .query) self.query_url else self.submission_url,
                        .headers = self.headers,
                        .body = if (kind == .query) "" else self.original_request,
                    },
                },
            },
        };
    }

    fn complete(
        self: *PendingOperation,
        arena: std.mem.Allocator,
        now: Time,
        response: *const http.Completion,
        body: []const u8,
        jitter: std.Random,
    ) error{OutOfMemory}!Decision {
        const kind = self.phase.queued;
        const deadline = self.observation_deadline orelse
            response.dispatched +| self.policy.observation_timeout_ns;
        if (response.finished < deadline and response.outcome == .status) {
            if (response.outcome.status == 200) {
                return self.observe(arena, kind, now, response, body, jitter);
            }
        }
        self.record_dispatch(kind, response.dispatched);
        if (response.finished >= deadline) {
            if (kind != .query) self.publication_uncertain = true;
            return self.stop(.observation_deadline);
        }
        const status = switch (response.outcome) {
            .status => |status| status,
            .failure => |err| {
                self.note_uncertain(kind, response.dispatched);
                switch (err) {
                    error.ResponseTooLarge,
                    error.RetryAfterTooLong,
                    error.HttpProtocolUpgradeUnsupported,
                    error.HttpContentEncodingUnsupported,
                    => {
                        return self.stop(.{ .invalid_view = err });
                    },
                    else => return self.retry(.query, now, response, jitter),
                }
            },
        };
        switch (status) {
            200 => unreachable,
            401 => return self.stop(.authentication_failed),
            409 => return self.stop(.identity_conflict),
            404 => {
                if (kind != .query) return self.stop(.{ .rejected = status });
                if (self.acceptance_observed) return self.stop(.missing_after_acceptance);
                return self.pending(kind, now, response.finished, jitter);
            },
            429 => {
                const next: AttemptKind = if (kind == .submit) .submit else .query;
                return self.retry(next, now, response, jitter);
            },
            408, 500...599 => {
                self.note_uncertain(kind, response.dispatched);
                return self.retry(.query, now, response, jitter);
            },
            400, 403, 405 => return self.stop(.{ .rejected = status }),
            else => {
                if (kind != .query) self.publication_uncertain = true;
                return self.stop(.{ .unexpected_status = status });
            },
        }
    }

    fn note_uncertain(self: *PendingOperation, kind: AttemptKind, dispatched: Time) void {
        if (kind == .query) return;
        self.publication_uncertain = true;
        if (kind == .submit) {
            if (self.policy.recovery) |recovery| {
                self.recovery_not_before = dispatched +| recovery.grace_ns;
            }
        }
    }

    fn record_dispatch(self: *PendingOperation, kind: AttemptKind, dispatched: Time) void {
        if (kind == .query) {
            assert(self.observation_deadline != null);
            assert(self.get_count < self.policy.get_count_max);
            self.get_count += 1;
            return;
        }
        assert(self.post_count < self.policy.post_count_max);
        self.post_count += 1;
        if (kind == .recover) {
            assert(self.publication_uncertain);
            assert(!self.recovery_post_sent);
            assert(dispatched < self.recovery_post_deadline.?);
            self.recovery_post_sent = true;
        }
        if (self.first_post_at == null) {
            assert(kind == .submit);
            assert(self.observation_deadline == null);
            assert(dispatched < self.started_at +| self.policy.admission_timeout_ns);
            self.first_post_at = dispatched;
            self.observation_deadline = dispatched +| self.policy.observation_timeout_ns;
            if (self.policy.recovery) |recovery| {
                self.recovery_post_deadline = @min(
                    self.observation_deadline.?,
                    dispatched +| retention_ns,
                    recovery.domain_deadline orelse std.math.maxInt(Time),
                    if (recovery.domain_window_ns) |ns| dispatched +| ns else std.math.maxInt(Time),
                );
            }
        }
    }

    fn observe(
        self: *PendingOperation,
        arena: std.mem.Allocator,
        kind: AttemptKind,
        now: Time,
        response: *const http.Completion,
        body: []const u8,
        jitter: std.Random,
    ) error{OutOfMemory}!Decision {
        self.record_dispatch(kind, response.dispatched);
        if (kind != .query) self.publication_uncertain = true;
        const observed = operation.parseOutputObservation(arena, body) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.stop(.{ .invalid_view = err });
        };
        const view = &observed.view;
        if (view.id != self.uuid or
            !std.mem.eql(u8, view.tenant, self.tenant) or
            !std.mem.eql(u8, view.name, self.name) or
            !operation.verifyHash(view, &self.expected_hash))
        {
            return self.stop(.{ .invalid_view = error.OperationIdentityMismatch });
        }
        if (view.body) |*echoed| {
            const hash = operation.operationHash(view.tenant, view.name, echoed) catch |err| {
                return self.stop(.{ .invalid_view = err });
            };
            if (!operation.verifyHash(view, &hash)) {
                return self.stop(.{ .invalid_view = error.OperationIdentityMismatch });
            }
        }
        self.acceptance_observed = true;
        if (observed.invalid_result) |err| {
            self.publication_uncertain = false;
            return self.stop(.{ .invalid_result = err });
        }
        if (kind != .query or view.state == .completed) self.publication_uncertain = false;
        switch (view.state) {
            .completed => |result| {
                self.phase = .finished;
                return .{ .result = result };
            },
            .submitted => return self.pending(kind, now, response.finished, jitter),
        }
    }

    fn pending(
        self: *PendingOperation,
        kind: AttemptKind,
        now: Time,
        finished: Time,
        jitter: std.Random,
    ) Decision {
        self.backoff_ns = 0;
        if (kind == .query and self.recovery_eligible(now, finished)) {
            self.next_attempt_at = now;
            return self.plan(.recover, now);
        }
        const delay = self.policy.poll_interval_ns +| jitter_ns(jitter, self.policy.poll_jitter_ns);
        self.next_attempt_at = finished +| delay;
        return self.plan(.query, now);
    }

    fn recovery_eligible(self: *PendingOperation, now: Time, finished: Time) bool {
        if (self.draining) return false;
        const not_before = self.recovery_not_before orelse return false;
        const cutoff = self.recovery_post_deadline orelse return false;
        if (!self.publication_uncertain or self.recovery_post_sent) return false;
        if (now >= cutoff or self.post_count == self.policy.post_count_max) return false;
        if (self.recovery_observations < recovery_observations_min) {
            self.recovery_observations += 1;
        }
        return self.recovery_observations == recovery_observations_min and
            finished >= not_before;
    }

    fn retry(
        self: *PendingOperation,
        kind: AttemptKind,
        now: Time,
        response: *const http.Completion,
        jitter: std.Random,
    ) Decision {
        self.recovery_observations = 0;
        self.backoff_ns = if (self.backoff_ns == 0)
            self.policy.backoff_initial_ns
        else
            @min(self.backoff_ns *| 2, self.policy.backoff_max_ns);
        const half_ns = self.backoff_ns / 2;
        const delay = self.backoff_ns - jitter_ns(jitter, half_ns);
        self.next_attempt_at = response.finished +| delay;
        if (response.retry_after()) |value| {
            if (retry_after_deadline(value, response.finished, self.policy.clock)) |floor| {
                if (floor > self.next_attempt_at) {
                    // Keep at least two possible offsets even for a nanosecond backoff.
                    const spread_ns = @max(2, half_ns);
                    self.next_attempt_at = floor +| (1 + jitter.uintLessThan(u64, spread_ns));
                }
            }
        }
        return self.plan(kind, now);
    }

    fn route(self: *const PendingOperation, kind: AttemptKind) usize {
        return if (kind == .query) self.policy.routes.get else self.policy.routes.post;
    }

    fn stop(self: *PendingOperation, reason: Stop.Reason) Decision {
        self.phase = .finished;
        return .{ .stopped = .{
            .reason = reason,
            .unresolved = self.acceptance_observed or self.publication_uncertain,
        } };
    }
};

fn jitter_ns(jitter: std.Random, max_ns: u64) u64 {
    return if (max_ns == 0) 0 else jitter.uintAtMost(u64, max_ns);
}

fn retry_after_deadline(
    value: []const u8,
    finished: Time,
    clock: ?PendingOperation.ClockAnchor,
) ?Time {
    const text = std.mem.trim(u8, value, " \t");
    if (decimal(text)) |seconds| return finished +| (@as(Time, seconds) * ns_per_s);
    const anchor = clock orelse return null;
    const unix_seconds = http_date_seconds(text) orelse return null;
    return anchor.monotonic_at(@as(Time, unix_seconds) * ns_per_s);
}

fn decimal(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    var value: u64 = 0;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
        value = value *| 10 +| (byte - '0');
    }
    return value;
}

fn http_date_seconds(text: []const u8) ?i64 {
    // HTTP senders use IMF-fixdate, with the date expressed in GMT.
    if (text.len != 29) return null;
    if (!std.mem.eql(u8, text[3..5], ", ") or !std.mem.eql(u8, text[25..], " GMT") or
        text[7] != ' ' or text[11] != ' ' or text[16] != ' ' or text[19] != ':' or text[22] != ':')
    {
        return null;
    }
    _ = std.meta.stringToEnum(enum { Mon, Tue, Wed, Thu, Fri, Sat, Sun }, text[0..3]) orelse
        return null;
    var month_text: [3]u8 = undefined;
    const month = std.meta.stringToEnum(std.time.epoch.Month, std.ascii.lowerString(
        &month_text,
        text[8..11],
    )) orelse return null;
    const year: u16 = @intCast(decimal(text[12..16]) orelse return null);
    const day = decimal(text[5..7]) orelse return null;
    const hour = decimal(text[17..19]) orelse return null;
    const minute = decimal(text[20..22]) orelse return null;
    const second = decimal(text[23..25]) orelse return null;
    if (day == 0 or day > std.time.epoch.getDaysInMonth(year, month) or
        hour >= 24 or minute >= 60 or second >= 60) return null;

    // Count Gregorian days in [year 0, year), then shift to the Unix epoch.
    const years: i64 = year;
    var days = years * 365 + @divTrunc(years + 3, 4) - @divTrunc(years + 99, 100) +
        @divTrunc(years + 399, 400) - 719_528 + @as(i64, @intCast(day)) - 1;
    for (1..month.numeric()) |month_number| {
        const earlier: std.time.epoch.Month = @fromBackingInt(@as(u4, @intCast(month_number)));
        days += std.time.epoch.getDaysInMonth(year, earlier);
    }
    return days * std.time.s_per_day + @as(i64, @intCast(hour)) * std.time.s_per_hour +
        @as(i64, @intCast(minute)) * std.time.s_per_min + @as(i64, @intCast(second));
}
