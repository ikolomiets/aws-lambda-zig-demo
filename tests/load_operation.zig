const std = @import("std");
const http = @import("load_http");
const Pending = @import("load_operation").PendingOperation;
const testing = std.testing;
const second = std.time.ns_per_s;
const uuid = "00112233-4455-6677-8899-aabbccddeeff";
const url = "https://example.test/operations";
const headers: []const std.http.Header = &.{.{ .name = "Authorization", .value = "Bearer test" }};
const original =
    "{\"id\":\"00112233-4455-6677-8899-AABBCCDDEEFF\",\"name\":\"echo\"," ++
    " \"body\":{\"message\": \"hello\", \"count\":2}}";
const post: http.Attempt = .{ .method = .POST, .url = url, .headers = headers, .body = original };
const get: http.Attempt = .{ .method = .GET, .url = url ++ "/" ++ uuid, .headers = headers };
const identity = "{\"id\":\"" ++ uuid ++ "\",\"tenant\":\"tenant-a\",\"name\":\"echo\"," ++
    "\"hash\":\"d271e3bd560113d2b82e42dfc46be33fb90b43d7f4b12114f3da4888eae445d4\"," ++
    "\"last_updated\":1700000000,\"expires_at\":1700086400,";
const submitted = identity ++ "\"state\":\"SUBMITTED\"}";
const success = identity ++
    "\"state\":\"COMPLETED\",\"result\":{\"type\":\"SUCCESS\",\"payload\":7}}";
const failure = identity ++
    "\"state\":\"COMPLETED\",\"result\":{\"type\":\"FAILURE\",\"payload\":7}}";
const routes = .{ .post = 0, .get = 1 };
const full: http.Scheduler.Budget = .{ .rate = .{ .start = second }, .burst = 1 };
const off: http.Scheduler.Budget = .{ .rate = .{ .start = 0 }, .burst = 1 };

const defaults: Pending.Options = .{
    .submission_url = url,
    .headers = headers,
    .tenant = "tenant-a",
    .request = original,
    .started_at = 0,
    .policy = .{
        .routes = .{ .post = routes.post, .get = routes.get },
        .admission_timeout_ns = 50,
        .observation_timeout_ns = 80,
        .attempt_timeout_ns = 10,
        .poll_interval_ns = 2,
        .backoff_initial_ns = 2,
        .backoff_max_ns = 8,
        .post_count_max = 4,
        .get_count_max = 8,
    },
};

const Driver = struct {
    pending: Pending,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    streams: http.Streams = .init(42, 0),
    terminal: ?Terminal = null,
    terminal_time: http.Time = undefined,
    trace: [16]http.Time = undefined,
    trace_len: usize = 0,
    post_stats: http.Scheduler.RouteStats = undefined,
    drain_index: ?usize = null,

    const Terminal = union(enum) {
        success: i64,
        failure: i64,
        stopped: Pending.Stop,
    };

    fn init(options: *const Pending.Options) !Driver {
        return .{ .pending = try Pending.init(testing.allocator, options) };
    }

    fn deinit(self: *Driver) void {
        self.pending.deinit();
        self.arena.deinit();
    }

    pub fn step(self: *Driver, event: *const http.Scheduler.Event) !http.Scheduler.Action {
        if (event.kind == .shutdown and self.terminal != null) return .stop;
        try testing.expect(self.terminal == null);
        if (event.kind == .completion) {
            self.trace[self.trace_len] = event.kind.completion.result.dispatched;
            self.trace_len += 1;
        }
        defer _ = self.arena.reset(.free_all);
        const decision = try self.pending.advance(
            self.arena.allocator(),
            event,
            self.streams.jitter.random(),
        );
        switch (decision) {
            .action => |action| return action,
            .result => |result| self.terminal = switch (result) {
                .success => |payload| .{ .success = payload.integer },
                .failure => |payload| .{ .failure = payload.integer },
            },
            .stopped => |stopped| self.terminal = .{ .stopped = stopped },
        }
        self.terminal_time = event.now;
        return .stop;
    }

    fn run(
        self: *Driver,
        script: []const http.Reply,
        phases: []const http.Scheduler.Phase,
    ) !void {
        var backend = try http.Backend.scripted(testing.allocator, 1, script);
        defer backend.deinit();
        var scheduler = try http.Scheduler.init(testing.allocator, &backend, &.{
            .capacity = 1,
            .response_bytes = 1024,
            .model = .closed,
            .phases = phases,
            .drain_index = self.drain_index,
        });
        defer scheduler.deinit();
        try scheduler.run(self);
        self.post_stats = scheduler.routes[routes.post].stats;
        try testing.expect(self.terminal != null);
        try testing.expectEqual(script.len, self.trace_len);
        try testing.expectEqual(self.trace_len, self.pending.post_count + self.pending.get_count);
    }
};

fn phase(duration_ns: u64, budgets: []const http.Scheduler.Budget) http.Scheduler.Phase {
    return .{ .duration_ns = duration_ns, .demand = .{ .start = 1 }, .routes = budgets };
}

fn reply(attempt: http.Attempt, status: u16, body: []const u8) http.Reply {
    return .{ .expected = attempt, .delay_ns = 1, .outcome = .{ .status = status }, .body = body };
}

test "a POST admitted just before the cutoff uses its own timeout and observation budget" {
    for ([_]u64{ 80, 2 }) |budget| {
        var options = defaults;
        options.policy.admission_timeout_ns = 10;
        options.policy.attempt_timeout_ns = 50;
        options.policy.observation_timeout_ns = budget;
        var driver = try Driver.init(&options);
        defer driver.deinit();
        var response = reply(post, 200, success);
        response.delay_ns = 2;
        try driver.run(&.{response}, &.{
            phase(9, &.{ off, full }),
            phase(100, &.{ full, full }),
        });
        try testing.expectEqual(9, driver.pending.first_post_at.?);
        try testing.expectEqual(11, driver.terminal_time);
        if (budget == 2) {
            try testing.expectEqual(.observation_deadline, driver.terminal.?.stopped.reason);
            try testing.expect(driver.terminal.?.stopped.unresolved);
        } else {
            try testing.expectEqual(7, driver.terminal.?.success);
        }
    }
}

test "admission delay spans every expiration of the same unsent POST" {
    var driver = try Driver.init(&defaults);
    defer driver.deinit();
    try driver.run(&.{reply(post, 200, success)}, &.{
        phase(25, &.{ off, full }),
        phase(100, &.{ full, full }),
    });
    try testing.expectEqual(25, driver.pending.first_post_at.?);
    try testing.expectEqual(2, driver.post_stats.expired);
    try testing.expectEqual(25, driver.post_stats.total_delay_ns);
    try testing.expectEqual(25, driver.post_stats.max_delay_ns);
}

test "a terminal POST returns either Result exactly once with no polling" {
    const results = [_]Driver.Terminal{ .{ .success = 7 }, .{ .failure = 7 } };
    for ([_][]const u8{ success, failure }, results) |body, expected| {
        var driver = try Driver.init(&defaults);
        defer driver.deinit();
        try driver.run(&.{reply(post, 200, body)}, &.{phase(100, &.{ full, full })});
        try testing.expectEqual(expected, driver.terminal.?);
        const later = try driver.pending.advance(driver.arena.allocator(), &.{
            .id = 0,
            .now = driver.terminal_time,
            .due = driver.terminal_time,
            .phase_index = 0,
            .kind = .shutdown,
        }, driver.streams.jitter.random());
        try testing.expectEqual(.stop, later.action);
    }
}

test "acknowledged SUBMITTED polls on schedule even when recovery is enabled" {
    var options = defaults;
    options.policy.recovery = .{ .grace_ns = 1 };
    var driver = try Driver.init(&options);
    defer driver.deinit();
    try driver.run(&.{
        reply(post, 200, submitted), reply(get, 200, submitted),
        reply(get, 200, submitted),  reply(get, 200, success),
    }, &.{phase(100, &.{ full, full })});
    try testing.expectEqualSlices(http.Time, &.{ 0, 3, 6, 9 }, driver.trace[0..driver.trace_len]);
    try testing.expectEqual(7, driver.terminal.?.success);
    try testing.expect(driver.pending.acceptance_observed);
    try testing.expect(!driver.pending.recovery_post_sent);
}

test "POST timeout queries first and only one recovery POST reuses the original bytes" {
    var input: [original.len]u8 = original.*;
    var options = defaults;
    options.request = &input;
    options.policy.recovery = .{ .grace_ns = 15, .domain_window_ns = 60 };
    var driver = try Driver.init(&options);
    defer driver.deinit();
    @memset(&input, 'x');
    var slow = reply(post, 200, submitted);
    slow.delay_ns = 50;
    try driver.run(&.{
        slow,                       reply(get, 404, "missing"),
        reply(get, 200, submitted), reply(post, 503, "uncertain"),
        reply(get, 200, submitted), reply(get, 200, submitted),
        reply(get, 200, success),
    }, &.{phase(100, &.{ full, full })});
    try testing.expectEqual(2, driver.pending.post_count);
    try testing.expectEqual(5, driver.pending.get_count);
    try testing.expect(driver.trace[3] >= 15);
    try testing.expect(driver.pending.recovery_post_sent);
    try testing.expectEqual(7, driver.terminal.?.success);
}

test "a queued recovery expires at the dispatch-based domain cutoff and polling continues" {
    var options = defaults;
    options.policy.attempt_timeout_ns = 30;
    options.policy.recovery = .{ .grace_ns = 2, .domain_window_ns = 12 };
    var driver = try Driver.init(&options);
    defer driver.deinit();
    try driver.run(&.{
        reply(post, 503, "uncertain"), reply(get, 404, "missing"),
        reply(get, 404, "missing"),    reply(get, 200, success),
    }, &.{
        phase(10, &.{ off, full }),
        phase(100, &.{ .{ .rate = .{ .start = 1 }, .burst = 1 }, full }),
    });
    try testing.expectEqual(10, driver.pending.first_post_at.?);
    try testing.expectEqual(22, driver.pending.recovery_post_deadline.?);
    try testing.expectEqual(90, driver.pending.observation_deadline.?);
    try testing.expectEqual(22, driver.trace[3]);
    try testing.expectEqual(7, driver.terminal.?.success);
    try testing.expect(!driver.pending.recovery_post_sent);
}

test "recovery uses the earliest observation retention or scenario deadline" {
    const policies: []const struct {
        budget: u64,
        recovery: Pending.Recovery,
        cutoff: http.Time,
    } = &.{
        .{ .budget = 80, .recovery = .{ .grace_ns = 1 }, .cutoff = 80 },
        .{ .budget = 100_000 * second, .recovery = .{ .grace_ns = 1 }, .cutoff = 86_400 * second },
        .{ .budget = 80, .recovery = .{ .grace_ns = 1, .domain_deadline = 7 }, .cutoff = 7 },
    };
    for (policies) |case| {
        var options = defaults;
        options.policy.observation_timeout_ns = case.budget;
        options.policy.recovery = case.recovery;
        var driver = try Driver.init(&options);
        defer driver.deinit();
        try driver.run(&.{reply(post, 200, success)}, &.{phase(100, &.{ full, full })});
        try testing.expectEqual(case.cutoff, driver.pending.recovery_post_deadline.?);
    }
}

test "a qualifying GET finishing at each recovery cutoff cannot republish" {
    const first_post_at = 10 * second;
    for ([_]enum { observation, retention, hold, sale }{
        .observation, .retention, .hold, .sale,
    }) |limit| {
        const window: u64 = if (limit == .retention) 86_400 * second else 8 * second;
        const cutoff = first_post_at + window;
        var options = defaults;
        options.policy.admission_timeout_ns = 2 * first_post_at;
        options.policy.observation_timeout_ns = if (limit == .observation) window else 3 * window;
        options.policy.attempt_timeout_ns = 2 * second;
        options.policy.backoff_initial_ns = 1;
        options.policy.poll_interval_ns = window - 3 * second - 1;
        options.policy.recovery = .{
            .grace_ns = second,
            .domain_window_ns = if (limit == .hold) window else null,
            .domain_deadline = if (limit == .sale) cutoff else null,
        };
        var driver = try Driver.init(&options);
        defer driver.deinit();
        var script = [_]http.Reply{
            reply(post, 503, "uncertain"), reply(get, 404, "missing"),
            reply(get, 200, submitted),    reply(get, 200, success),
        };
        for (&script) |*entry| entry.delay_ns = second;
        const observation = limit == .observation;
        try driver.run(script[0..if (observation) 3 else 4], &.{
            phase(first_post_at, &.{ off, full }),
            phase(3 * window, &.{ full, full }),
        });
        try testing.expectEqual(first_post_at, driver.pending.first_post_at.?);
        try testing.expectEqual(cutoff, driver.pending.recovery_post_deadline.?);
        try testing.expectEqual(cutoff - second, driver.trace[2]);
        try testing.expectEqual(1, driver.pending.post_count);
        try testing.expect(!driver.pending.recovery_post_sent);
        if (observation) {
            try testing.expectEqual(cutoff, driver.terminal_time);
            try testing.expectEqual(.observation_deadline, driver.terminal.?.stopped.reason);
        } else {
            try testing.expectEqual(cutoff + options.policy.poll_interval_ns, driver.trace[3]);
            try testing.expectEqual(7, driver.terminal.?.success);
        }
    }
}

test "missing after acceptance is unresolved and resuming stays query-only" {
    var options = defaults;
    options.policy.recovery = .{ .grace_ns = 1 };
    {
        var driver = try Driver.init(&options);
        defer driver.deinit();
        try driver.run(&.{ reply(post, 200, submitted), reply(get, 404, "missing") }, &.{
            phase(100, &.{ full, full }),
        });
        try testing.expect(driver.terminal.?.stopped.unresolved);
        try testing.expectEqual(.missing_after_acceptance, driver.terminal.?.stopped.reason);
    }
    options.start = .observe;
    options.policy.post_count_max = 0;
    options.policy.get_count_max = 3;
    var driver = try Driver.init(&options);
    defer driver.deinit();
    try driver.run(&.{
        reply(get, 404, "missing"), reply(get, 404, "missing"), reply(get, 200, submitted),
    }, &.{phase(100, &.{ full, full })});
    try testing.expectEqual(.get_budget, driver.terminal.?.stopped.reason);
    try testing.expect(driver.terminal.?.stopped.unresolved);
    try testing.expectEqual(null, driver.pending.first_post_at);
    try testing.expectEqual(null, driver.pending.recovery_post_deadline);
}

test "429 backs off the throttled route and honors delay-seconds and HTTP-date floors" {
    var options = defaults;
    options.policy.observation_timeout_ns = 30 * second;
    options.policy.clock = .{ .unix_ns = 784_111_770 * second, .monotonic = 0 };
    options.policy.backoff_initial_ns = 16;
    options.policy.backoff_max_ns = 32;
    var throttled_post = reply(post, 429, "");
    throttled_post.retry_after = " 2 ";
    var throttled_get = reply(get, 429, "");
    throttled_get.retry_after = "Sun, 06 Nov 1994 08:49:37 GMT";
    var earliest_retry: http.Time = std.math.maxInt(http.Time);
    var latest_retry: http.Time = 0;
    for (0..5) |participant| {
        var driver = try Driver.init(&options);
        defer driver.deinit();
        driver.streams = .init(42, participant);
        try driver.run(&.{
            throttled_post, reply(post, 200, submitted), throttled_get, reply(get, 200, success),
        }, &.{phase(40 * second, &.{ full, full })});
        try testing.expect(driver.trace[1] > 2 * second + 1);
        try testing.expect(driver.trace[1] <= 2 * second + 1 + 8);
        try testing.expect(driver.trace[3] > 7 * second);
        try testing.expect(driver.trace[3] <= 7 * second + 8);
        try testing.expectEqual(7, driver.terminal.?.success);
        earliest_retry = @min(earliest_retry, driver.trace[1]);
        latest_retry = @max(latest_retry, driver.trace[1]);
    }
    try testing.expect(earliest_retry < latest_retry);
}

test "an initial 429 with Retry-After beyond the budget ends without submission uncertainty" {
    var driver = try Driver.init(&defaults);
    defer driver.deinit();
    var throttled = reply(post, 429, "");
    throttled.retry_after = "99999999999999999999999999";
    try driver.run(&.{throttled}, &.{phase(100, &.{ full, full })});
    try testing.expectEqual(80, driver.terminal_time);
    try testing.expectEqual(.observation_deadline, driver.terminal.?.stopped.reason);
    try testing.expect(!driver.terminal.?.stopped.unresolved);
}

test "unsupported HTTP protocol features stop POST recovery and GET retries" {
    const failures = [_]anyerror{
        error.HttpProtocolUpgradeUnsupported,
        error.HttpContentEncodingUnsupported,
    };
    for (failures) |err| {
        var options = defaults;
        options.policy.recovery = .{ .grace_ns = 1 };
        for ([_]bool{ false, true }) |accepted| {
            var driver = try Driver.init(&options);
            defer driver.deinit();
            const invalid: http.Reply = .{
                .expected = if (accepted) get else post,
                .delay_ns = 1,
                .outcome = .{ .failure = err },
            };
            const script: []const http.Reply = if (accepted)
                &.{ reply(post, 200, submitted), invalid }
            else
                &.{invalid};
            try driver.run(script, &.{phase(100, &.{ full, full })});
            try testing.expectEqual(err, driver.terminal.?.stopped.reason.invalid_view);
            try testing.expect(driver.terminal.?.stopped.unresolved);
            try testing.expectEqual(accepted, driver.pending.acceptance_observed);
            try testing.expectEqual(!accepted, driver.pending.publication_uncertain);
        }
    }
}

test "invalid Operation identity and Result envelopes stop without delivering a Result" {
    const changes = [_][2][]const u8{
        .{ uuid, "10112233-4455-6677-8899-aabbccddeeff" },
        .{ "tenant-a", "tenant-b" },
        .{ "echo", "other" },
        .{ "d271e3", "a871e3" },
        .{ "\"state\":\"COMPLETED\"", "\"state\":\"SUBMITTED\"" },
        .{ "\"payload\":7", "\"payload\":null" },
        .{ "\"payload\":7", "\"payload\":7,\"extra\":0" },
        .{ "\"state\":", "\"body\":{\"count\":2,\"message\":\"hello\"},\"state\":" },
    };
    for (changes, 0..) |change, index| {
        const body = try std.mem.replaceOwned(u8, testing.allocator, success, change[0], change[1]);
        defer testing.allocator.free(body);
        var driver = try Driver.init(&defaults);
        defer driver.deinit();
        try driver.run(&.{reply(post, 200, body)}, &.{phase(100, &.{ full, full })});
        const terminal = driver.terminal.?.stopped;
        if (index == 5 or index == 6) {
            try testing.expect(terminal.reason == .invalid_result);
            try testing.expect(driver.pending.acceptance_observed);
            try testing.expect(!driver.pending.publication_uncertain);
        } else {
            try testing.expect(terminal.reason == .invalid_view);
        }
        try testing.expect(driver.terminal.?.stopped.unresolved);
    }
}

test "rejections stop and preserve any earlier submission uncertainty" {
    for ([_]u16{ 400, 401, 409 }) |status| {
        var driver = try Driver.init(&defaults);
        defer driver.deinit();
        try driver.run(&.{reply(post, status, "")}, &.{phase(100, &.{ full, full })});
        try testing.expect(!driver.terminal.?.stopped.unresolved);
        const reason = driver.terminal.?.stopped.reason;
        switch (status) {
            401 => try testing.expectEqual(.authentication_failed, reason),
            409 => try testing.expectEqual(.identity_conflict, reason),
            else => try testing.expectEqual(status, reason.rejected),
        }
    }
    var options = defaults;
    options.policy.recovery = .{ .grace_ns = 1 };
    var driver = try Driver.init(&options);
    defer driver.deinit();
    try driver.run(&.{
        reply(post, 503, ""), reply(get, 404, ""), reply(get, 404, ""), reply(post, 409, ""),
    }, &.{phase(100, &.{ full, full })});
    try testing.expectEqual(.identity_conflict, driver.terminal.?.stopped.reason);
    try testing.expect(driver.terminal.?.stopped.unresolved);
}

test "a throttled recovery consumes its dispatch and a GET timeout only retries the query" {
    var options = defaults;
    options.policy.recovery = .{ .grace_ns = 1 };
    var driver = try Driver.init(&options);
    defer driver.deinit();
    var slow = reply(get, 200, success);
    slow.delay_ns = 50;
    try driver.run(&.{
        reply(post, 503, ""),       reply(get, 404, ""),      reply(get, 404, ""),
        reply(post, 429, ""),       slow,                     reply(get, 200, submitted),
        reply(get, 200, submitted), reply(get, 200, success),
    }, &.{phase(100, &.{ full, full })});
    try testing.expect(driver.pending.recovery_post_sent);
    try testing.expectEqual(2, driver.pending.post_count);
    try testing.expectEqual(7, driver.terminal.?.success);
}

test "POST budget preserves polling after uncertainty and bounds repeated initial throttling" {
    var options = defaults;
    options.policy.post_count_max = 1;
    options.policy.recovery = .{ .grace_ns = 1 };
    {
        var driver = try Driver.init(&options);
        defer driver.deinit();
        try driver.run(&.{reply(post, 429, "")}, &.{phase(100, &.{ full, full })});
        try testing.expectEqual(.post_budget, driver.terminal.?.stopped.reason);
        try testing.expect(!driver.terminal.?.stopped.unresolved);
    }
    var driver = try Driver.init(&options);
    defer driver.deinit();
    try driver.run(&.{
        reply(post, 503, ""),       reply(get, 200, submitted),
        reply(get, 200, submitted), reply(get, 200, success),
    }, &.{phase(100, &.{ full, full })});
    try testing.expectEqual(7, driver.terminal.?.success);
    try testing.expect(!driver.pending.recovery_post_sent);
}

test "unsent expiration and shutdown leave the first dispatch unset" {
    for ([_]u64{ 20, 100 }) |duration| {
        var driver = try Driver.init(&defaults);
        defer driver.deinit();
        try driver.run(&.{}, &.{phase(duration, &.{ off, full })});
        try testing.expectEqual(null, driver.pending.first_post_at);
        try testing.expect(!driver.terminal.?.stopped.unresolved);
        const reason = driver.terminal.?.stopped.reason;
        const expected: std.meta.Tag(@TypeOf(reason)) =
            if (duration == 20) .shutdown else .admission_deadline;
        try testing.expectEqual(expected, std.meta.activeTag(reason));
    }
}

test "shutdown delivers a collected Result with a clock at or after receipt" {
    const cutoff_ns = 5;
    const receipt_ns = cutoff_ns + 1;
    const Progress = struct {
        fn observe(
            _: *anyopaque,
            scheduler: *const http.Scheduler,
            event: http.Scheduler.Observation,
        ) !void {
            if (event == .phase) return;
            // A live progress write can keep the owner busy past the cutoff.
            try testing.expectEqual(cutoff_ns - 1, event.progress);
            scheduler.backend.virtual = receipt_ns;
        }
    };
    var response = reply(get, 200, success);
    response.delay_ns = 3;
    var backend = try http.Backend.scripted(testing.allocator, 1, &.{
        reply(post, 200, submitted), response,
    });
    defer backend.deinit();
    var driver = try Driver.init(&defaults);
    defer driver.deinit();
    var observer: http.Scheduler.Observer = .{
        .context = &driver,
        .interval_ns = 10,
        .next_at = cutoff_ns - 1,
        .on_event = Progress.observe,
    };
    var scheduler = try http.Scheduler.init(testing.allocator, &backend, &.{
        .capacity = 1,
        .response_bytes = 1024,
        .model = .closed,
        .phases = &.{phase(cutoff_ns, &.{ full, full })},
        .drain_index = 1,
        .observer = &observer,
    });
    defer scheduler.deinit();
    try scheduler.run(&driver);
    try testing.expectEqual(7, driver.terminal.?.success);
    try testing.expectEqual(receipt_ns, driver.terminal_time);
    try testing.expectEqualSlices(http.Time, &.{ 0, 3 }, driver.trace[0..driver.trace_len]);
}

test "drain withdraws a queued recovery and observes with the remaining GET budget" {
    var options = defaults;
    options.policy.recovery = .{ .grace_ns = 1 };
    options.policy.get_count_max = 3;
    var driver = try Driver.init(&options);
    driver.drain_index = 1;
    defer driver.deinit();
    try driver.run(&.{
        reply(post, 503, ""), reply(get, 404, ""), reply(get, 404, ""), reply(get, 200, submitted),
    }, &.{
        phase(9, &.{ .{ .rate = .{ .start = 1 }, .burst = 1 }, full }),
        .{ .duration_ns = 100, .demand = .{ .start = 0 }, .routes = &.{ off, full } },
    });
    try testing.expectEqual(9, driver.trace[3]);
    try testing.expectEqual(80, driver.pending.observation_deadline.?);
    try testing.expectEqual(.get_budget, driver.terminal.?.stopped.reason);
    try testing.expect(driver.terminal.?.stopped.unresolved);
    try testing.expect(!driver.pending.recovery_post_sent);
    try testing.expectEqual(2, driver.post_stats.scheduled);
    try testing.expectEqual(1, driver.post_stats.unsent_at_shutdown);
    try testing.expectEqual(0, driver.post_stats.expired);
    try testing.expectEqual(1, driver.post_stats.dispatched);
    try testing.expectEqual(1, driver.post_stats.completed);
}

test "drain keeps the 429 backoff but changes the retry to a GET" {
    for ([_]u64{ 1, 2 }) |boundary| {
        var driver = try Driver.init(&defaults);
        defer driver.deinit();
        driver.drain_index = 1;
        try driver.run(&.{ reply(post, 429, ""), reply(get, 200, success) }, &.{
            phase(boundary, &.{ full, full }),
            .{ .duration_ns = 100, .demand = .{ .start = 0 }, .routes = &.{ off, full } },
        });
        try testing.expect(driver.trace[1] >= 2);
        try testing.expectEqual(1, driver.pending.post_count);
        try testing.expectEqual(1, driver.pending.get_count);
        try testing.expectEqual(7, driver.terminal.?.success);
    }
}
