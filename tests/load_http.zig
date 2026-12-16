const std = @import("std");
const http = @import("load_http");
const t = std.testing;
const get: http.Attempt = .{ .method = .GET, .url = "http://example.test/read" };
const post: http.Attempt = .{ .method = .POST, .url = "http://example.test/write", .body = "{}" };

fn reply(attempt: http.Attempt, delay: u64) http.Reply {
    return .{
        .expected = attempt,
        .delay_ns = delay,
        .outcome = .{ .status = 200 },
        .body = "ok",
        .retry_after = "10",
    };
}

test "admission, timer wake, oversize, deadline, close and buffer ownership" {
    var b = try http.Backend.scripted(t.allocator, 2, &.{
        reply(get, 30), reply(post, 5), reply(get, 20), reply(post, 50),
    });
    defer b.deinit();
    var a: [2]u8 = undefined;
    var z: [2]u8 = undefined;
    const read: http.Request = .{ .attempt = get, .response = &a };
    const write: http.Request = .{ .attempt = post, .response = &z };
    try t.expectError(error.UnexpectedRequest, b.trySubmit(write, 50));
    try t.expectEqual(1, (try b.trySubmit(read, 12)).accepted);
    try t.expectEqual(2, (try b.trySubmit(write, 50)).accepted);
    try t.expect(try b.trySubmit(read, 50) == .busy);
    try t.expect(try b.next(4) == null);
    try t.expectEqual(4, b.now());
    const fast = (try b.next(10)).?;
    try t.expectEqual(2, fast.handle);
    try t.expectEqual(5, fast.finished);
    try t.expectEqual(5, fast.application_latency_ns().?);
    try t.expectEqualStrings("ok", z[0..fast.length]);
    try t.expectEqualStrings("10", fast.retry_after().?);
    try t.expectEqual(3, (try b.trySubmit(.{ .attempt = get, .response = z[0..1] }, 50)).accepted);
    const expired = (try b.next(50)).?;
    try t.expectEqual(1, expired.handle);
    try t.expectEqual(12, expired.finished);
    try t.expectEqual(error.Timeout, expired.outcome.failure);
    try t.expectEqual(null, expired.application_latency_ns());
    try t.expectEqual(4, (try b.trySubmit(.{ .attempt = post, .response = &a }, 80)).accepted);
    const large = (try b.next(50)).?;
    try t.expectEqual(3, large.handle);
    try t.expectEqual(error.ResponseTooLarge, large.outcome.failure);
    b.close();
    try t.expectError(error.Closed, b.trySubmit(write, 100));
    const canceled = (try b.next(50)).?;
    try t.expectEqual(4, canceled.handle);
    try t.expectEqual(error.Canceled, canceled.outcome.failure);
    try t.expect(try b.next(100) == null);
}

const Trace = struct {
    attempts: [3]http.Attempt = undefined,
    results: [3]http.Completion = undefined,
    wakes: [3]http.Time = undefined,
};

fn scenario(seed: u64, script: []const http.Reply) !Trace {
    var b = try http.Backend.scripted(t.allocator, 2, script);
    defer b.deinit();
    var trace: Trace = .{};
    var buffers: [3][2]u8 = undefined;
    var streams = http.Streams.init(seed, 11);
    for (0..3) |i| {
        const choice = if (streams.action.next() % 2 == 0) get else post;
        trace.attempts[i] = choice;
        _ = (try b.trySubmit(.{ .attempt = choice, .response = &buffers[i] }, 100)).accepted;
        trace.wakes[i] = b.now() + 1 + streams.jitter.next() % 2;
        try t.expect(try b.next(trace.wakes[i]) == null);
        if (i == 1) trace.results[0] = (try b.next(100)).?;
    }
    for (1..3) |i| trace.results[i] = (try b.next(100)).?;
    b.close();
    return trace;
}

test "seeded trace replays and ties follow handles across slot reuse" {
    var script = [_]http.Reply{ reply(get, 10), reply(post, 21), reply(post, 12) };
    script[2].outcome = .{ .failure = error.ConnectionResetByPeer };
    const first = try scenario(42, &script);
    try t.expectEqualDeep(first, try scenario(42, &script));
    try t.expectEqualDeep([3]http.Time{ 1, 3, 12 }, first.wakes);
    for (first.results, 1..) |result, handle| try t.expectEqual(handle, result.handle);
    try t.expectEqual(22, first.results[1].finished);
    try t.expectEqual(22, first.results[2].finished);
    try t.expectEqual(error.ConnectionResetByPeer, first.results[2].outcome.failure);
}

test "stream vectors and isolation" {
    var a = http.Streams.init(42, 11);
    var other = http.Streams.init(42, 12);
    var same = a;
    var control = other;
    for (0..50) |_| _ = a.jitter.next();
    try t.expectEqual(same.action.next(), a.action.next());
    try t.expectEqual(same.think.next(), a.think.next());
    try t.expectEqual(control.action.next(), other.action.next());
    try t.expectEqual(control.think.next(), other.think.next());
    try t.expectEqual(control.jitter.next(), other.jitter.next());
    var v = http.Streams.init(42, 11);
    try t.expectEqualDeep(
        [3]u64{ 3345259882476569552, 1804727931232827993, 18111195783561526234 },
        [3]u64{ v.action.next(), v.think.next(), v.jitter.next() },
    );
}

test "ready work holds capacity and survives close" {
    var b = try http.Backend.scripted(t.allocator, 1, &.{reply(get, 0)});
    defer b.deinit();
    var buf: [2]u8 = undefined;
    const request: http.Request = .{ .attempt = get, .response = &buf };
    const id = (try b.trySubmit(request, 1)).accepted;
    try t.expect(try b.trySubmit(request, 1) == .busy);
    b.close();
    const done = (try b.next(0)).?;
    try t.expectEqual(id, done.handle);
    try t.expectEqual(200, done.outcome.status);
    try t.expect(try b.next(0) == null);
}

test "10000 users share seven slots with no lost or duplicate completions" {
    const count = 10000;
    const pool = 7;
    const script = try t.allocator.alloc(http.Reply, count);
    defer t.allocator.free(script);
    for (script, 0..) |*r, id| {
        var user = http.Streams.init(123, id);
        r.* = reply(get, user.think.next() % 100);
    }
    var b = try http.Backend.scripted(t.allocator, pool, script);
    defer b.deinit();
    var buffers: [pool][2]u8 = undefined;
    var owners: [pool]u64 = @splat(0);
    var submitted: usize = 0;
    for (0..count) |completed| {
        for (&owners, &buffers) |*owner, *buf| {
            if (submitted == count or owner.* != 0) continue;
            owner.* = (try b.trySubmit(.{ .attempt = get, .response = buf }, 1000000)).accepted;
            submitted += 1;
            try t.expectEqual(submitted, owner.*);
        }
        try t.expectEqual(pool, b.slots.len);
        try t.expectEqual(@min(pool, count - completed), submitted - completed);
        const done = (try b.next(1000000)).?;
        const index = std.mem.findScalar(u64, &owners, done.handle) orelse return error.UnknownHandle;
        owners[index] = 0;
        try t.expectEqualStrings("ok", buffers[index][0..done.length]);
    }
    b.close();
    try t.expectEqual(count, submitted);
    try t.expect(try b.next(1000000) == null);
}

const Scheduler = http.Scheduler;
const second = std.time.ns_per_s;

fn limit(rate: u32, burst: u32) Scheduler.Budget {
    return .{ .rate = .{ .start = rate }, .burst = burst };
}

fn phase(duration: u64, demand: u32, routes: []const Scheduler.Budget) Scheduler.Phase {
    return .{ .duration_ns = duration, .demand = .{ .start = demand }, .routes = routes };
}

fn send_attempt(route: usize, attempt: http.Attempt, deadline: http.Time) Scheduler.Action {
    return .{ .request = .{ .route = route, .attempt = attempt, .deadline = deadline } };
}

const Step = struct {
    id: usize,
    at: http.Time,
    kind: std.meta.Tag(Scheduler.Event.Kind),
    action: Scheduler.Action = .stop,
    due: ?http.Time = null,
    dispatched: ?http.Time = null,
    route: ?usize = null,
    failure: ?anyerror = null,
    phase_index: usize = 0,
    late_wake_at: ?http.Time = null,
};

const Scenario = struct {
    backend: *http.Backend,
    steps: []const Step,

    pub fn step(self: *Scenario, event: *const Scheduler.Event) !Scheduler.Action {
        if (self.steps.len == 0) return error.UnexpectedEvent;
        const expected = self.steps[0];
        self.steps = self.steps[1..];
        try t.expectEqual(expected.id, event.id);
        try t.expectEqual(expected.at, event.now);
        try t.expectEqual(expected.phase_index, event.phase_index);
        try t.expectEqual(expected.kind, std.meta.activeTag(event.kind));
        if (expected.due) |due| try t.expectEqual(due, event.due);
        switch (event.kind) {
            .expired => |route| try t.expectEqual(expected.route.?, route),
            .completion => |done| {
                try t.expectEqual(expected.route.?, done.route);
                try t.expectEqual(expected.dispatched.?, done.result.dispatched);
                if (expected.failure) |failure| {
                    try t.expectEqual(failure, done.result.outcome.failure);
                    try t.expectEqual(0, done.body.len);
                } else {
                    try t.expectEqual(200, done.result.outcome.status);
                    try t.expectEqualStrings("ok", done.body);
                    try t.expectEqualStrings("10", done.result.retry_after().?);
                }
            },
            else => {},
        }
        if (expected.late_wake_at) |time| self.backend.virtual = time;
        return expected.action;
    }

    fn check(s: *Scheduler, steps: []const Step) !void {
        var driver: Scenario = .{ .backend = s.backend, .steps = steps };
        try s.run(&driver);
        try t.expectEqual(0, driver.steps.len);
        try t.expectEqual(0, s.backend.script.len);
        try t.expectEqual(0, s.stats.active);
        try t.expectEqual(0, s.stats.in_flight);
        for (s.routes) |route| {
            const stats = route.stats;
            try t.expectEqual(0, stats.queued);
            try t.expectEqual(stats.dispatched, stats.completed);
            try t.expectEqual(stats.scheduled, stats.completed + stats.expired +
                stats.unsent_at_shutdown);
        }
    }
};

test "scheduler alternates routes, expires behind the head and keeps timers live at capacity" {
    var b = try http.Backend.scripted(t.allocator, 1, &.{
        reply(post, 10), reply(get, 5), reply(post, 5), reply(get, 1),
    });
    defer b.deinit();
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 5,
        .response_bytes = 2,
        .model = .closed,
        .phases = &.{phase(100, 5, &.{ limit(1, 2), limit(1, 2) })},
    });
    defer s.deinit();
    try Scenario.check(&s, &.{
        .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, post, 80) },
        .{ .id = 1, .at = 0, .kind = .arrival, .action = send_attempt(0, post, 17) },
        .{ .id = 2, .at = 0, .kind = .arrival, .action = send_attempt(0, post, 10) },
        .{ .id = 3, .at = 0, .kind = .arrival, .action = send_attempt(1, get, 90) },
        .{ .id = 4, .at = 0, .kind = .arrival, .action = .{ .wake_at = 3 } },
        .{ .id = 4, .at = 3, .kind = .timer, .action = send_attempt(1, get, 60) },
        .{ .id = 0, .at = 10, .kind = .completion, .route = 0, .dispatched = 0 },
        .{ .id = 2, .at = 10, .kind = .expired, .route = 0, .due = 0 },
        .{ .id = 3, .at = 15, .kind = .completion, .route = 1, .dispatched = 10, .due = 0 },
        .{
            .id = 1,
            .at = 17,
            .kind = .completion,
            .route = 0,
            .dispatched = 15,
            .failure = error.Timeout,
        },
        .{ .id = 4, .at = 18, .kind = .completion, .route = 1, .dispatched = 17, .due = 3 },
    });
    try t.expectEqual(1, s.routes[0].stats.expired);
    try t.expectEqual(1, s.routes[0].stats.failures);
    try t.expectEqual(10, s.routes[0].stats.total_application_ns);
    try t.expectEqual(6, s.routes[1].stats.total_application_ns);
    try t.expectEqual(5, s.routes[1].stats.max_application_ns);
    try t.expectEqual(24, s.routes[1].stats.total_delay_ns);
    try t.expectEqual(14, s.routes[1].stats.max_delay_ns);
    try t.expectEqual(100, b.now());
}

test "host suspension expires a queued live POST before dispatch" {
    const resume_at = 3 * second;
    const Suspend = struct {
        resumed: bool = false,
        deadline: ?std.Io.Clock.Timestamp = null,

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            return .fromNanoseconds(if (clock == .boot and self.resumed) resume_at else 0);
        }

        fn wait(
            userdata: ?*anyopaque,
            _: *const u32,
            _: u32,
            timeout: std.Io.Timeout,
        ) std.Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            // Bound the test even when the wait uses the clock that stayed frozen.
            if (self.resumed) return error.Canceled;
            self.deadline = timeout.deadline;
            self.resumed = true;
        }
    };
    var host_clock: Suspend = .{};
    var vtable = std.Io.failing.vtable.*;
    vtable.now = Suspend.now;
    vtable.futexWait = Suspend.wait;
    var b = try http.Backend.scripted(t.allocator, 1, &.{});
    b.live = .{ .client = .{
        .allocator = t.allocator,
        .io = .{ .userdata = &host_clock, .vtable = &vtable },
    } };
    defer b.deinit();
    defer b.close();
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 1,
        .response_bytes = 0,
        .model = .closed,
        .phases = &.{phase(5 * second, 1, &.{limit(1, 1)})},
        .initial_route_credit = &.{0},
        .keep_backend_open_on_retirement = true,
    });
    defer s.deinit();
    try Scenario.check(&s, &.{
        .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, post, 2 * second) },
        .{ .id = 0, .at = resume_at, .kind = .expired, .route = 0 },
    });
    try t.expectEqual(.boot, host_clock.deadline.?.clock);
    try t.expectEqual(second, host_clock.deadline.?.raw.nanoseconds);
    try t.expectEqual(0, s.routes[0].stats.dispatched);
}

test "a completion still leaves a same-time timer loop bounded" {
    const TimerLoop = struct {
        wakes: usize = 0,

        pub fn step(self: *@This(), event: *const Scheduler.Event) !Scheduler.Action {
            try t.expectEqual(0, event.now);
            switch (event.kind) {
                .arrival => return send_attempt(0, get, 50),
                .completion => {},
                .timer => {
                    self.wakes += 1;
                    if (self.wakes > 8192) return error.TimerLoopDidNotStop;
                },
                else => return error.UnexpectedEvent,
            }
            return .{ .wake_at = event.now };
        }
    };
    var b = try http.Backend.scripted(t.allocator, 1, &.{reply(get, 0)});
    defer b.deinit();
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 1,
        .response_bytes = 2,
        .model = .closed,
        .phases = &.{phase(100, 1, &.{limit(1, 1)})},
    });
    defer s.deinit();
    var timer_loop: TimerLoop = .{};
    try t.expectError(error.NoProgress, s.run(&timer_loop));
    try t.expectEqual(1, s.routes[0].stats.completed);
    try t.expect(timer_loop.wakes > 0);
}

test "route ramps integrate between wakes and carry credit across a disabled phase" {
    var b = try http.Backend.scripted(t.allocator, 2, &.{
        reply(get, 1), reply(get, 1), reply(post, 1), reply(get, 1),
    });
    defer b.deinit();
    const ramp: Scheduler.Budget = .{ .rate = .{ .start = 1, .end = 4 }, .burst = 1 };
    const split = 3 * second / 4;
    const resume_at = split + second;
    const last = resume_at + second / 8;
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 4,
        .response_bytes = 2,
        .model = .closed,
        .phases = &.{
            phase(split, 4, &.{ ramp, limit(0, 1) }),
            phase(second, 0, &.{ limit(0, 1), limit(0, 1) }),
            phase(second, 0, &.{ limit(1, 3), limit(1, 1) }),
        },
    });
    defer s.deinit();
    // Integral t + 2t² reaches 1 at 500 ms and 1.875 at 750 ms.
    try Scenario.check(&s, &.{
        .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, get, last + 2) },
        .{ .id = 1, .at = 0, .kind = .arrival, .action = send_attempt(0, get, last + 2) },
        .{ .id = 2, .at = 0, .kind = .arrival, .action = send_attempt(0, get, last + 2) },
        .{ .id = 3, .at = 0, .kind = .arrival, .action = send_attempt(1, post, last + 2) },
        .{ .id = 0, .at = 1, .kind = .completion, .route = 0, .dispatched = 0 },
        .{
            .id = 1,
            .at = second / 2 + 1,
            .kind = .completion,
            .route = 0,
            .dispatched = second / 2,
        },
        .{
            .id = 3,
            .at = resume_at + 1,
            .kind = .completion,
            .route = 1,
            .phase_index = 2,
            .dispatched = resume_at,
        },
        .{
            .id = 2,
            .at = last + 1,
            .kind = .completion,
            .route = 0,
            .phase_index = 2,
            .dispatched = last,
            .due = 0,
        },
    });
}

test "open arrivals miss at capacity, reuse IDs and stop during drain" {
    var b = try http.Backend.scripted(t.allocator, 1, &.{});
    defer b.deinit();
    const budgets = &[_]Scheduler.Budget{limit(0, 1)};
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 1,
        .response_bytes = 0,
        .model = .open,
        .phases = &.{
            phase(second, 4, budgets),
            phase(second, 1, budgets),
            phase(second, 0, budgets),
        },
    });
    defer s.deinit();
    try Scenario.check(&s, &.{
        .{ .id = 0, .at = 0, .kind = .arrival, .action = .{ .wake_at = second / 3 } },
        .{ .id = 0, .at = second / 3, .kind = .timer, .action = .finish },
        .{ .id = 0, .at = second / 2, .kind = .arrival, .action = .finish },
        .{ .id = 0, .at = 3 * second / 4, .kind = .arrival, .action = .finish },
        .{ .id = 0, .at = second, .kind = .arrival, .action = .finish, .phase_index = 1 },
    });
    try t.expectEqual(4, s.stats.arrivals);
    try t.expectEqual(1, s.stats.missed);
    try t.expectEqual(3 * second, b.now());
}

test "saturated open arrivals are counted without waking the scheduler" {
    const report_at = second / 4;
    const release_at = second / 2;
    const Progress = struct {
        seen: bool = false,

        fn observe(
            context: *anyopaque,
            scheduler: *const Scheduler,
            event: Scheduler.Observation,
        ) !void {
            if (event == .phase) return;
            const self: *@This() = @ptrCast(@alignCast(context));
            try t.expect(!self.seen);
            try t.expectEqual(report_at, event.progress);
            try t.expectEqual(0, scheduler.updated);
            try t.expectEqual(249_999, scheduler.missed_at(event.progress));
            self.seen = true;
        }
    };
    var progress: Progress = .{};
    var observer: Scheduler.Observer = .{
        .context = &progress,
        .interval_ns = second,
        .next_at = report_at,
        .on_event = Progress.observe,
    };
    var b = try http.Backend.scripted(t.allocator, 1, &.{reply(get, release_at)});
    defer b.deinit();
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 1,
        .response_bytes = 2,
        .model = .open,
        .phases = &.{phase(second, 1_000_000, &.{limit(1, 1)})},
        .observer = &observer,
    });
    defer s.deinit();
    try Scenario.check(&s, &.{
        .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, get, second) },
        .{
            .id = 0,
            .at = release_at,
            .kind = .completion,
            .route = 0,
            .dispatched = 0,
            .action = .finish,
        },
        .{
            .id = 0,
            .at = release_at,
            .kind = .arrival,
            .due = release_at,
            .action = .{ .wake_at = 2 * second },
        },
        .{ .id = 0, .at = second, .kind = .shutdown },
    });
    try t.expect(progress.seen);
    try t.expectEqual(2, s.stats.arrivals);
    try t.expectEqual(999_998, s.stats.missed);
}

test "late completion misses saturated arrivals and admits a simultaneous arrival" {
    const release_at = 3 * second;
    const Progress = struct {
        times: [2]http.Time = undefined,
        count: usize = 0,

        fn observe(context: *anyopaque, _: *const Scheduler, event: Scheduler.Observation) !void {
            if (event == .phase) return;
            const self: *@This() = @ptrCast(@alignCast(context));
            try t.expect(self.count < self.times.len);
            self.times[self.count] = event.progress;
            self.count += 1;
        }
    };
    var progress: Progress = .{};
    var observer: Scheduler.Observer = .{
        .context = &progress,
        .interval_ns = second,
        .next_at = second,
        .on_event = Progress.observe,
    };
    var b = try http.Backend.scripted(t.allocator, 1, &.{reply(get, release_at)});
    defer b.deinit();
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 2,
        .response_bytes = 2,
        .model = .open,
        .phases = &.{phase(4 * second, 1, &.{limit(1, 1)})},
        .observer = &observer,
    });
    defer s.deinit();
    try Scenario.check(&s, &.{
        .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, get, 5 * second) },
        .{ .id = 1, .at = second, .kind = .arrival, .action = .{ .wake_at = 3 * second / 2 } },
        .{
            .id = 1,
            .at = 3 * second / 2,
            .kind = .timer,
            .action = .{ .wake_at = 5 * second },
            // Skip the 2s scheduler wake while both IDs are occupied.
            .late_wake_at = release_at,
        },
        .{
            .id = 0,
            .at = release_at,
            .kind = .completion,
            .route = 0,
            .dispatched = 0,
            .action = .finish,
        },
        .{ .id = 0, .at = release_at, .kind = .arrival, .due = release_at, .action = .finish },
        .{ .id = 1, .at = 4 * second, .kind = .shutdown },
    });
    try t.expectEqual(3, s.stats.arrivals);
    try t.expectEqual(1, s.stats.missed);
    try t.expectEqualSlices(http.Time, &.{ second, release_at }, progress.times[0..progress.count]);
}

test "closed ramp grows on the clock and lets excess visits finish" {
    var b = try http.Backend.scripted(t.allocator, 1, &.{});
    defer b.deinit();
    const budgets = &[_]Scheduler.Budget{limit(1, 1)};
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 3,
        .response_bytes = 0,
        .model = .closed,
        .phases = &.{
            .{ .duration_ns = 90, .demand = .{ .start = 0, .end = 3 }, .routes = budgets },
            phase(20, 3, budgets),
            phase(40, 1, budgets),
        },
    });
    defer s.deinit();
    try Scenario.check(&s, &.{
        .{ .id = 0, .at = 30, .kind = .arrival, .action = .{ .wake_at = 120 } },
        .{ .id = 1, .at = 60, .kind = .arrival, .action = .{ .wake_at = 130 } },
        .{ .id = 2, .at = 90, .kind = .arrival, .phase_index = 1, .action = .{ .wake_at = 140 } },
        .{ .id = 0, .at = 120, .kind = .timer, .phase_index = 2, .action = .finish },
        .{ .id = 1, .at = 130, .kind = .timer, .phase_index = 2, .action = .finish },
        .{ .id = 2, .at = 140, .kind = .timer, .phase_index = 2, .action = .finish },
        .{ .id = 0, .at = 140, .kind = .arrival, .phase_index = 2, .action = .{ .wake_at = 180 } },
        .{ .id = 0, .at = 150, .kind = .shutdown, .phase_index = 2 },
    });
    try t.expectEqual(3, s.stats.peak_active);
}

test "drain allows GETs and shutdown collects accepted requests before notifying participants" {
    var b = try http.Backend.scripted(t.allocator, 2, &.{ reply(post, 100), reply(get, 1) });
    defer b.deinit();
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 3,
        .response_bytes = 2,
        .model = .closed,
        .phases = &.{
            phase(10, 3, &.{ limit(1, 2), limit(1, 1) }),
            phase(10, 0, &.{ limit(0, 2), limit(1, 1) }),
        },
    });
    defer s.deinit();
    try Scenario.check(&s, &.{
        .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, post, 200) },
        .{ .id = 1, .at = 0, .kind = .arrival, .action = .{ .wake_at = 10 } },
        .{ .id = 2, .at = 0, .kind = .arrival, .action = .{ .wake_at = 10 } },
        .{
            .id = 1,
            .at = 10,
            .kind = .timer,
            .action = send_attempt(0, post, 200),
            .phase_index = 1,
        },
        .{
            .id = 2,
            .at = 10,
            .kind = .timer,
            .action = send_attempt(1, get, 200),
            .phase_index = 1,
        },
        .{ .id = 2, .at = 11, .kind = .completion, .route = 1, .dispatched = 10, .phase_index = 1 },
        .{
            .id = 0,
            .at = 20,
            .kind = .completion,
            .route = 0,
            .dispatched = 0,
            .failure = error.Canceled,
            .phase_index = 1,
        },
        .{ .id = 0, .at = 20, .kind = .shutdown, .phase_index = 1 },
        .{ .id = 1, .at = 20, .kind = .shutdown, .phase_index = 1 },
    });
    try t.expectEqual(1, s.routes[0].stats.unsent_at_shutdown);
}

test "scheduler drives 10000 participants across seven slots with out-of-order responses" {
    const count = 10000;
    const replies = try t.allocator.alloc(http.Reply, count);
    defer t.allocator.free(replies);
    for (replies, 0..) |*r, id| {
        r.* = reply(get, (count - id) % 17);
        r.body = if (id % 2 == 0) "a" else "bb";
    }
    var b = try http.Backend.scripted(t.allocator, 7, replies);
    defer b.deinit();
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = count,
        .response_bytes = 2,
        .model = .closed,
        .phases = &.{phase(second, count, &.{limit(1, count)})},
    });
    defer s.deinit();
    var driver = struct {
        seen: [count]bool = @splat(false),

        pub fn step(self: *@This(), event: *const Scheduler.Event) !Scheduler.Action {
            switch (event.kind) {
                .arrival => return send_attempt(0, get, second),
                .completion => |done| {
                    try t.expectEqual(event.id + 1, done.result.handle);
                    try t.expectEqualStrings(if (event.id % 2 == 0) "a" else "bb", done.body);
                    try t.expect(!self.seen[event.id]);
                    self.seen[event.id] = true;
                    return .stop;
                },
                else => return error.UnexpectedEvent,
            }
        }
    }{};
    try s.run(&driver);
    for (driver.seen) |seen| try t.expect(seen);
    try t.expectEqual(7, s.stats.peak_in_flight);
    try t.expectEqual(count, s.routes[0].stats.completed);
    try t.expectEqual(0, b.script.len);
}

test "scheduler rejects invalid profiles and drains other handles on submission failure" {
    var b = try http.Backend.scripted(t.allocator, 2, &.{reply(get, 100)});
    defer b.deinit();
    try t.expectError(error.InvalidProfile, Scheduler.init(t.allocator, &b, &.{
        .capacity = 1,
        .response_bytes = 2,
        .model = .closed,
        .phases = &.{phase(10, 2, &.{limit(1, 1)})},
    }));
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 2,
        .response_bytes = 2,
        .model = .closed,
        .phases = &.{phase(10, 2, &.{limit(1, 2)})},
    });
    defer s.deinit();
    var driver: Scenario = .{ .backend = &b, .steps = &.{
        .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, get, 200) },
        .{ .id = 1, .at = 0, .kind = .arrival, .action = send_attempt(0, get, 200) },
    } };
    try t.expectError(error.UnexpectedRequest, s.run(&driver));
    try t.expectEqual(1, s.routes[0].stats.dispatched);
    try t.expectEqual(0, s.stats.in_flight);
    try t.expect(try b.next(b.now()) == null);
}

test "falling open ramp carries fractional starts into the next phase" {
    var b = try http.Backend.scripted(t.allocator, 1, &.{});
    defer b.deinit();
    const budgets = &[_]Scheduler.Budget{limit(1, 1)};
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 1,
        .response_bytes = 0,
        .model = .open,
        .phases = &.{
            .{
                .duration_ns = 3 * second / 4,
                .demand = .{ .start = 3, .end = 0 },
                .routes = budgets,
            },
            phase(second, 1, budgets),
        },
    });
    defer s.deinit();
    // The first phase integrates to 1.125 starts after the initial arrival.
    try Scenario.check(&s, &.{
        .{ .id = 0, .at = 0, .kind = .arrival, .action = .finish },
        .{ .id = 0, .at = second / 2, .kind = .arrival, .action = .finish },
        .{ .id = 0, .at = 13 * second / 8, .kind = .arrival, .phase_index = 1 },
    });
    try t.expectEqual(0, s.stats.missed);
}

test "expiry at token refill leaves the token for the next queued attempt" {
    var b = try http.Backend.scripted(t.allocator, 2, &.{ reply(get, 1), reply(get, 1) });
    defer b.deinit();
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 3,
        .response_bytes = 2,
        .model = .closed,
        .phases = &.{phase(second, 3, &.{limit(2, 1)})},
    });
    defer s.deinit();
    try Scenario.check(&s, &.{
        .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, get, second) },
        .{ .id = 1, .at = 0, .kind = .arrival, .action = send_attempt(0, get, second / 2) },
        .{ .id = 2, .at = 0, .kind = .arrival, .action = send_attempt(0, get, second) },
        .{ .id = 0, .at = 1, .kind = .completion, .route = 0, .dispatched = 0 },
        .{ .id = 1, .at = second / 2, .kind = .expired, .route = 0, .due = 0 },
        .{
            .id = 2,
            .at = second / 2 + 1,
            .kind = .completion,
            .route = 0,
            .dispatched = second / 2,
            .due = 0,
        },
    });
}

test "opt-in drain rechecks dispatch after a late wake and retires sleepers immediately" {
    var b = try http.Backend.scripted(t.allocator, 1, &.{});
    defer b.deinit();
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 2,
        .response_bytes = 2,
        .model = .closed,
        .drain_index = 1,
        .phases = &.{
            phase(10, 2, &.{limit(1, 1)}),
            phase(100, 0, &.{limit(1, 1)}),
        },
    });
    defer s.deinit();
    try Scenario.check(&s, &.{
        .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, post, 50) },
        .{ .id = 1, .at = 0, .kind = .arrival, .action = .{ .wake_at = 80 }, .late_wake_at = 10 },
        .{ .id = 0, .at = 10, .kind = .expired, .route = 0, .phase_index = 1 },
        .{ .id = 1, .at = 10, .kind = .timer, .phase_index = 1 },
    });
    try t.expectEqual(10, b.closed.?);
    try t.expectEqual(1, s.routes[0].stats.unsent_at_shutdown);
    try t.expectEqual(0, s.routes[0].stats.expired);
    try t.expectEqual(second, s.routes[0].credit);
}

test "empty drain closes at the scheduled boundary" {
    var b = try http.Backend.scripted(t.allocator, 1, &.{});
    defer b.deinit();
    var s = try Scheduler.init(t.allocator, &b, &.{
        .capacity = 1,
        .response_bytes = 2,
        .model = .open,
        .drain_index = 1,
        .phases = &.{
            phase(10, 0, &.{limit(1, 1)}),
            phase(100, 0, &.{limit(1, 1)}),
        },
    });
    defer s.deinit();
    try Scenario.check(&s, &.{});
    try t.expectEqual(10, b.closed.?);
}

test "open workload drains at the cutoff after an attempt limit or interrupt" {
    const InterruptAfterDispatch = struct {
        var scheduler: *const Scheduler = undefined;

        fn level() http.Interrupt {
            return if (scheduler.routes[0].stats.dispatched > 0) .drain else .none;
        }
    };
    for ([_]Scheduler.StopReason{ .attempt_limit, .interrupted }) |reason| {
        var b = try http.Backend.scripted(t.allocator, 1, &.{reply(get, 100)});
        defer b.deinit();
        var workload: Scheduler.Workload = .{
            .pending_max = 1,
            .unresolved_max = 1,
            .attempts_max = 1,
        };
        var s = try Scheduler.init(t.allocator, &b, &.{
            .capacity = 1,
            .response_bytes = 2,
            .model = .open,
            .drain_index = 1,
            .phases = &.{ phase(second, 1, &.{limit(1, 1)}), phase(10, 0, &.{limit(1, 1)}) },
            .workload = if (reason == .attempt_limit) &workload else null,
            .interrupt = if (reason == .interrupted) InterruptAfterDispatch.level else null,
        });
        defer s.deinit();
        InterruptAfterDispatch.scheduler = &s;
        try Scenario.check(&s, &.{
            .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, get, 200) },
            .{
                .id = 0,
                .at = 10,
                .kind = .completion,
                .route = 0,
                .dispatched = 0,
                .failure = error.Canceled,
                .phase_index = 1,
            },
            .{ .id = 0, .at = 10, .kind = .shutdown, .phase_index = 1 },
        });
        try t.expectEqual(reason, s.stop_reason);
        try t.expectEqual(10, b.closed.?);
        try t.expectEqual(1, s.stats.arrivals);
        try t.expectEqual(0, s.stats.missed);
    }
}

test "attempt budget carries across runs and excludes expired and dropped requests" {
    var workload: Scheduler.Workload = .{ .pending_max = 4, .unresolved_max = 1, .attempts_max = 2 };
    var config: Scheduler.Config = .{
        .capacity = 1,
        .response_bytes = 2,
        .model = .closed,
        .drain_index = 1,
        .phases = &.{ phase(10, 1, &.{limit(1, 4)}), phase(100, 0, &.{limit(1, 4)}) },
        .workload = &workload,
    };
    {
        var b = try http.Backend.scripted(t.allocator, 8, &.{reply(get, 2)});
        defer b.deinit();
        var s = try Scheduler.init(t.allocator, &b, &config);
        defer s.deinit();
        try Scenario.check(&s, &.{
            .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, get, 50) },
            .{ .id = 0, .at = 2, .kind = .completion, .route = 0, .dispatched = 0 },
        });
        try t.expectEqual(1, workload.attempts);
        try t.expectEqual(.profile_complete, s.stop_reason);
    }
    config.capacity = 4;
    config.phases = &.{ phase(10, 4, &.{limit(1, 4)}), phase(100, 0, &.{limit(1, 4)}) };
    {
        var b = try http.Backend.scripted(t.allocator, 8, &.{reply(get, 7)});
        defer b.deinit();
        var s = try Scheduler.init(t.allocator, &b, &config);
        defer s.deinit();
        try Scenario.check(&s, &.{
            .{ .id = 0, .at = 0, .kind = .arrival, .action = send_attempt(0, get, 0) },
            .{ .id = 1, .at = 0, .kind = .arrival, .action = send_attempt(0, get, 50) },
            .{ .id = 2, .at = 0, .kind = .arrival, .action = send_attempt(0, get, 50) },
            .{ .id = 3, .at = 0, .kind = .arrival, .action = send_attempt(0, post, 50) },
            .{ .id = 0, .at = 0, .kind = .expired, .route = 0 },
            .{ .id = 1, .at = 7, .kind = .completion, .route = 0, .dispatched = 0, .phase_index = 1 },
            .{ .id = 2, .at = 7, .kind = .shutdown, .phase_index = 1 },
            .{ .id = 3, .at = 7, .kind = .shutdown, .phase_index = 1 },
        });
        try t.expectEqual(2, workload.attempts);
        try t.expectEqual(1, s.routes[0].stats.dispatched);
        try t.expectEqual(1, s.routes[0].stats.expired);
        try t.expectEqual(2, s.routes[0].stats.unsent_at_shutdown);
        try t.expectEqual(.attempt_limit, s.stop_reason);
    }
    {
        var b = try http.Backend.scripted(t.allocator, 8, &.{});
        defer b.deinit();
        var s = try Scheduler.init(t.allocator, &b, &config);
        defer s.deinit();
        try Scenario.check(&s, &.{});
        try t.expectEqual(2, workload.attempts);
        try t.expectEqual(.attempt_limit, s.stop_reason);
    }
}
