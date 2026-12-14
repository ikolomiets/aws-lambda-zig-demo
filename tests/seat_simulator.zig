const std = @import("std");
const http = @import("load_http");
const operation = @import("operation");
const seat = @import("seat_reservation");
const simulator = @import("seat_simulator");
const Visit = simulator.Visit;
const Peer = simulator.VirtualOperations;
const testing = std.testing;
const ns_per_s = std.time.ns_per_s;
const reserve_and_confirm: simulator.VisitPolicy = .{
    .available_weights = .{ 1, 0, 0 },
    .reserved_weights = .{ 1, 0, 0 },
    .browse_delay = .fixed(0),
    .confirm_delay = .fixed(0),
};

const url = "https://example.test/operations";
const headers: []const std.http.Header = &.{
    .{ .name = "Authorization", .value = "Bearer test" },
    .{ .name = "Content-Type", .value = "application/json" },
};
const event_id = "20000000-0000-4000-8000-000000000001";
const allowed_events = [_]simulator.Preferences.EventWeight{.{
    .event_id = seat.canonical_uuid(event_id) catch unreachable,
}};
const direct: simulator.Preferences = .{
    .events = &allowed_events,
    .entry_weights = .{ 0, 1 },
    .parties = &.{.{ .quantity = 2, .weight = 1 }},
    .class_switches_max = 0,
};
const reservation_id = "30000000-0000-4000-8000-000000000001";
const confirmation_id = "40000000-0000-4000-8000-000000000001";
const event_field = "\"event_id\":\"" ++ event_id ++ "\"";
const foreign_event_id = "20000000-0000-4000-8000-000000000002";
const unready_event_id = "20000000-0000-4000-8000-000000000003";
const closed_event_id = "20000000-0000-4000-8000-000000000004";
const disabled_event_id = "20000000-0000-4000-8000-000000000005";

const get_events: Exchange = .{
    .id = "01010101-0101-4101-8101-010101010101",
    .body = "{\"command\":\"get_events\"}",
    .hash = "d28da9bd69a691c3ed00363129c4cb3e71e87c10c4a3c42a7de3c6dce5c29803",
};
const get_event: Exchange = .{
    .id = "01010101-0101-4101-8101-010101010101",
    .body = "{\"command\":\"get_event\"," ++ event_field ++ "}",
    .hash = "e42767c23c5866fc6b7c5990d831b014e133702be5282c66c7bb94317cbb643f",
};
const check_seats: Exchange = .{
    .id = "02020202-0202-4202-8202-020202020202",
    .body = "{\"command\":\"check_seats\"," ++ event_field ++ "}",
    .hash = "3083926ae9f4f2788109a2a0a7c0b0c83e4178aacaff5fca12d84e9582aa927d",
};
const reserve_seats: Exchange = .{
    .id = "03030303-0303-4303-8303-030303030303",
    .body = "{\"command\":\"reserve_seats\"," ++ event_field ++
        ",\"class\":\"general\",\"quantity\":2}",
    .hash = "e57c223aea35d34ca12807aa72b1f7b98e9329b6c460c49f1cf7cf4b79bf61c7",
};
const confirm_seats: Exchange = .{
    .id = "04040404-0404-4404-8404-040404040404",
    .body = "{\"command\":\"confirm_seats\"," ++ event_field ++
        ",\"reservation_id\":\"" ++ reservation_id ++ "\"}",
    .hash = "c55c06c6078bcd12a46d459a331448b91795de4f971c615f2196574e8c070edc",
};
const reserve_premium: Exchange = .{
    .id = "04040404-0404-4404-8404-040404040404",
    .body = "{\"command\":\"reserve_seats\"," ++ event_field ++
        ",\"class\":\"premium\",\"quantity\":2}",
    .hash = "3f19a21b32d00625b73d3cda845a93cbbcecaced7ef40d3c657504fdeb7a7eac",
};

const details = "{" ++ event_field ++ ",\"state\":\"ready\",\"timeout_seconds\":30," ++
    "\"description\":\"A show\",\"created_at\":1700000000,\"sale_starts_at\":1700000000," ++
    "\"sale_ends_at\":1700001000,\"classes\":{\"general\":8,\"premium\":3}}";
const short_sale = "{" ++ event_field ++ ",\"state\":\"ready\",\"timeout_seconds\":30," ++
    "\"description\":\"A show\",\"created_at\":1700000000,\"sale_starts_at\":1700000000," ++
    "\"sale_ends_at\":1700000031,\"classes\":{\"general\":8,\"premium\":3}}";
const availability = "{" ++ event_field ++ ",\"classes\":" ++
    "{\"premium\":{\"total\":3,\"available\":0},\"general\":{\"total\":8,\"available\":2}}}";
const both_available = "{" ++ event_field ++ ",\"classes\":" ++
    "{\"premium\":{\"total\":3,\"available\":3},\"general\":{\"total\":8,\"available\":2}}}";
const premium_available = "{" ++ event_field ++ ",\"classes\":" ++
    "{\"premium\":{\"total\":3,\"available\":2},\"general\":{\"total\":8,\"available\":1}}}";
const reserved = "{" ++ event_field ++ ",\"class\":\"general\",\"quantity\":2," ++
    "\"reservation_id\":\"" ++ reservation_id ++ "\"}";
const premium_reserved = "{" ++ event_field ++ ",\"class\":\"premium\",\"quantity\":2," ++
    "\"reservation_id\":\"" ++ reservation_id ++ "\"}";
const confirmed = "{" ++ event_field ++ ",\"confirmation_id\":\"" ++ confirmation_id ++ "\"}";
const submitted = "\"state\":\"SUBMITTED\"";
const immediate = [_]http.Reply{
    get_event.success(.POST, details),
    check_seats.success(.POST, availability),
    reserve_seats.success(.POST, reserved),
    confirm_seats.success(.POST, confirmed),
};
const lost_reserve: http.Reply = .{
    .expected = reserve_seats.attempt(.POST),
    .outcome = .{ .status = 503 },
    .delay_ns = 1,
};

const Exchange = struct {
    id: []const u8,
    body: []const u8,
    hash: []const u8,

    fn at(comptime self: Exchange, comptime id: []const u8) Exchange {
        return .{ .id = id, .body = self.body, .hash = self.hash };
    }

    fn attempt(comptime self: Exchange, comptime method: std.http.Method) http.Attempt {
        return switch (method) {
            .POST => .{
                .method = .POST,
                .url = url,
                .headers = headers,
                .body = "{\"id\":\"" ++ self.id ++ "\",\"name\":\"SeatReservation\",\"body\":" ++
                    self.body ++ "}",
            },
            .GET => .{ .method = .GET, .url = url ++ "/" ++ self.id, .headers = headers },
            else => unreachable,
        };
    }

    fn reply(
        comptime self: Exchange,
        comptime method: std.http.Method,
        comptime state_and_result: []const u8,
    ) http.Reply {
        return .{
            .expected = self.attempt(method),
            .delay_ns = 1,
            .outcome = .{ .status = 200 },
            .body = "{\"id\":\"" ++ self.id ++ "\",\"tenant\":\"tenant-a\"," ++
                "\"name\":\"SeatReservation\",\"hash\":\"" ++ self.hash ++ "\"," ++
                "\"last_updated\":1700000000,\"expires_at\":1700086400," ++
                state_and_result ++ "}",
        };
    }

    fn success(
        comptime self: Exchange,
        comptime method: std.http.Method,
        comptime payload: []const u8,
    ) http.Reply {
        return self.reply(method, "\"state\":\"COMPLETED\"," ++
            "\"result\":{\"type\":\"SUCCESS\",\"payload\":" ++ payload ++ "}");
    }

    fn failure(comptime self: Exchange, comptime code: []const u8) http.Reply {
        return self.reply(.POST, "\"state\":\"COMPLETED\"," ++
            "\"result\":{\"type\":\"FAILURE\",\"payload\":{\"code\":\"" ++ code ++ "\"}}");
    }
};

const UuidBytes = struct {
    next: u8 = 1,

    fn fill(self: *UuidBytes, bytes: []u8) void {
        @memset(bytes, self.next);
        self.next += 1;
    }
};

const Observation = struct {
    outcome: Visit.Outcome,
    reservation: ?u128,
    operations: u32,
    unresolved_count: usize,
    late_reserve_success: bool,
    contentions: u32,
    switches: u32,
    dispatch_times: [12]http.Time,
    poll_waits: u32,
    shutdowns: u32,
    starts: [2]http.Time,
    ends: [2]http.Time,
    outcomes: [2]?Visit.Outcome,
    action_next: u64,
    think_next: u64,
    jitter_next: u64,
    jitter_draws: usize,
};

const Driver = struct {
    visit: *Visit,
    scheduler: *const http.Scheduler,
    dispatch_times: [12]http.Time = @splat(0),
    attempts: usize = 0,
    poll_waits: u32 = 0,
    shutdowns: u32 = 0,
    arrivals: usize = 0,
    dispositions: usize = 0,
    starts: [2]http.Time = @splat(0),
    ends: [2]http.Time = @splat(0),
    outcomes: [2]?Visit.Outcome = @splat(null),
    extra_jitter: bool = false,
    jitter_draws: usize = 0,

    pub fn step(self: *Driver, event: *const http.Scheduler.Event) !http.Scheduler.Action {
        // The only HTTP slot is available both on collection and at the poll timer.
        try testing.expectEqual(0, self.scheduler.stats.in_flight);
        if (event.kind == .completion) {
            try testing.expect(self.attempts < self.dispatch_times.len);
            self.dispatch_times[self.attempts] = event.kind.completion.result.dispatched;
            self.attempts += 1;
        }
        if (event.kind == .shutdown) self.shutdowns += 1;

        if (self.extra_jitter) {
            _ = self.visit.streams.jitter.random().int(u64);
            self.jitter_draws += 1;
        }
        const action = try self.visit.step(event);
        if (event.kind == .arrival) {
            try testing.expect(self.arrivals < self.starts.len);
            self.starts[self.arrivals] = event.now;
            self.arrivals += 1;
            try testing.expectEqual(self.arrivals, self.visit.number);
            try testing.expectEqual(0, self.visit.operations_finished);
            try testing.expectEqual(0, self.visit.refreshes);
            try testing.expectEqual(null, self.visit.outcome);
            try testing.expectEqual(null, self.visit.selected_class());
            try testing.expectEqual(null, self.visit.quantity);
            try testing.expectEqual(null, self.visit.timing);
            try testing.expect(self.visit.command != .confirm_seats);
        }
        if (self.visit.outcome) |outcome| {
            const index = self.arrivals - 1;
            if (self.outcomes[index]) |prior| {
                try testing.expectEqual(prior, outcome);
            } else {
                self.outcomes[index] = outcome;
                self.ends[index] = event.now;
                self.dispositions += 1;
            }
        }
        if (action == .wake_at and self.visit.pending != null) {
            try testing.expect(action.wake_at > event.now);
            self.poll_waits += 1;
        }
        return action;
    }
};

fn run(script: []const http.Reply, duration_ns: u64) !Observation {
    return run_with_preferences(script, duration_ns, direct);
}

fn run_with_alternate(script: []const http.Reply) !Observation {
    var weights: std.StringHashMapUnmanaged(u64) = .empty;
    defer weights.deinit(testing.allocator);
    try weights.put(testing.allocator, "general", std.math.maxInt(u64) - 1);
    try weights.put(testing.allocator, "premium", 1);
    return run_with_preferences(script, 100, .{
        .events = &allowed_events,
        .entry_weights = .{ 0, 1 },
        .parties = &.{.{ .quantity = 2, .weight = 1 }},
        .classes = weights,
    });
}

fn run_with_preferences(
    script: []const http.Reply,
    duration_ns: u64,
    preferences: simulator.Preferences,
) !Observation {
    return run_fixture(script, duration_ns, &.{ .preferences = preferences });
}

const Fixture = struct {
    preferences: simulator.Preferences = direct,
    visit_policy: simulator.VisitPolicy = reserve_and_confirm,
    visits: usize = 1,
    extra_jitter: bool = false,
    post_rate: u32 = std.time.ns_per_s,
    clock: @FieldType(Visit.Options, "clock") = .{
        .unix_ns = 1_700_000_000 * ns_per_s,
        .monotonic = 0,
    },
    expected_recovery: ?struct {
        uuid: []const u8,
        request: []const u8,
        dispatch_index: usize,
        reason: Visit.RecoveryRecord.Reason,
    } = null,
    policy: @FieldType(Visit.Options, "policy") = .{
        .routes = .{ .post = 0, .get = 1 },
        .admission_timeout_ns = 20,
        .observation_timeout_ns = 40,
        .attempt_timeout_ns = 10,
        .poll_interval_ns = 5,
        .backoff_initial_ns = 2,
        .backoff_max_ns = 2,
        .post_count_max = 3,
        .get_count_max = 3,
    },
};

fn run_fixture(script: []const http.Reply, duration_ns: u64, fixture: *const Fixture) !Observation {
    const allocator = testing.allocator;
    var uuid_bytes: UuidBytes = .{};
    var visit = try Visit.init(allocator, &.{
        .seed = 42,
        .clock = fixture.clock,
        .uuid_random = .init(&uuid_bytes, UuidBytes.fill),
        .submission_url = url,
        .headers = headers,
        .tenant = "tenant-a",
        .credential_ref = "scripted-owner",
        .preferences = fixture.preferences,
        .visit_policy = fixture.visit_policy,
        .repeat_visits = fixture.visits > 1,
        .policy = fixture.policy,
    });
    defer visit.deinit();
    var backend = try http.Backend.scripted(allocator, 1, script);
    defer {
        backend.close();
        backend.deinit();
    }
    const budget: http.Scheduler.Budget = .{ .rate = .{ .start = std.time.ns_per_s }, .burst = 1 };
    var scheduler = try http.Scheduler.init(allocator, &backend, &.{
        .capacity = 1,
        .response_bytes = 4096,
        .model = .closed,
        .phases = &.{.{
            .duration_ns = duration_ns,
            .demand = .{ .start = 1 },
            .routes = &.{ .{ .rate = .{ .start = fixture.post_rate }, .burst = 1 }, budget },
        }},
    });
    defer scheduler.deinit();
    var driver: Driver = .{ .visit = &visit, .scheduler = &scheduler, .extra_jitter = fixture.extra_jitter };
    try scheduler.run(&driver);
    try testing.expectEqual(0, backend.script.len);
    try testing.expectEqual(script.len, driver.attempts);
    try testing.expectEqual(fixture.visits, scheduler.stats.arrivals);
    try testing.expectEqual(1, scheduler.stats.peak_active);
    try testing.expectEqual(1, scheduler.stats.peak_in_flight);
    try testing.expectEqual(fixture.visits, driver.dispositions);
    try testing.expect(visit.pending == null);
    if (fixture.visits == 1) try testing.expectEqual(visit.operations_finished, uuid_bytes.next - 1);
    if (fixture.expected_recovery) |expected| {
        try testing.expectEqual(1, visit.unresolved.items.len);
        const record = &visit.unresolved.items[0];
        try testing.expectEqual(try seat.canonical_uuid(expected.uuid), record.uuid);
        try testing.expectEqualStrings("scripted-owner", record.credential_ref);
        try testing.expectEqualStrings("tenant-a", record.tenant);
        try testing.expectEqualStrings(expected.request, record.request);
        try testing.expectEqual(driver.dispatch_times[expected.dispatch_index], record.first_post_at);
        try testing.expectEqual(expected.reason, record.reason);
        try testing.expectEqual(1, record.visit_number);
    }
    return .{
        .outcome = visit.outcome.?,
        .reservation = if (visit.command == .confirm_seats)
            visit.command.confirm_seats.reservation_id
        else
            null,
        .operations = visit.operations_finished,
        .unresolved_count = visit.unresolved.items.len,
        .late_reserve_success = visit.late_reserve_success,
        .contentions = visit.contentions,
        .switches = visit.class_switches,
        .dispatch_times = driver.dispatch_times,
        .poll_waits = driver.poll_waits,
        .shutdowns = driver.shutdowns,
        .starts = driver.starts,
        .ends = driver.ends,
        .outcomes = driver.outcomes,
        .action_next = visit.streams.action.random().int(u64),
        .think_next = visit.streams.think.random().int(u64),
        .jitter_next = visit.streams.jitter.random().int(u64),
        .jitter_draws = driver.jitter_draws,
    };
}

test "one visit confirms a full hold from immediate Results" {
    const observed = try run(&immediate, 100);
    try testing.expectEqual(
        Visit.Outcome{ .confirmed = try seat.canonical_uuid(confirmation_id) },
        observed.outcome,
    );
    try testing.expectEqual(try seat.canonical_uuid(reservation_id), observed.reservation.?);
    try testing.expectEqual(4, observed.operations);
    try testing.expectEqual(0, observed.poll_waits);
    try testing.expectEqualSlices(http.Time, &.{ 0, 1, 2, 3 }, observed.dispatch_times[0..4]);
}

test "one visit polls the same UUID after each SUBMITTED view and confirms the copied hold" {
    const script = [_]http.Reply{
        get_event.reply(.POST, submitted),
        get_event.reply(.GET, submitted),
        get_event.success(.GET, details),
        immediate[1],
        reserve_seats.reply(.POST, submitted),
        reserve_seats.success(.GET, reserved),
        immediate[3],
    };
    const observed = try run(&script, 100);
    try testing.expectEqual(try seat.canonical_uuid(confirmation_id), observed.outcome.confirmed);
    try testing.expectEqual(4, observed.operations);
    try testing.expectEqual(3, observed.poll_waits);
    try testing.expectEqualSlices(
        http.Time,
        &.{ 0, 6, 12, 13, 14, 20, 21 },
        observed.dispatch_times[0..script.len],
    );
}

test "browse and refresh use slot-free timers and every refresh starts a fresh Check" {
    var visit_policy = reserve_and_confirm;
    visit_policy.available_weights = .{ 0, 1, 0 };
    visit_policy.browse_delay = .fixed(4);
    visit_policy.refresh_delay = .fixed(7);
    const script = comptime [_]http.Reply{
        immediate[0],
        immediate[1],
        check_seats.at(reserve_seats.id).success(.POST, availability),
        check_seats.at(confirm_seats.id).success(.POST, availability),
    };
    const observed = try run_fixture(&script, 100, &.{ .visit_policy = visit_policy });
    try testing.expectEqual(.left, observed.outcome);
    try testing.expectEqual(4, observed.operations);
    try testing.expectEqualSlices(http.Time, &.{ 0, 5, 13, 21 }, observed.dispatch_times[0..4]);
}

test "zero available or reserved weights leave and abandonment sends no cancellation" {
    var visit_policy = reserve_and_confirm;
    visit_policy.available_weights = @splat(0);
    const no_reserve = try run_fixture(immediate[0..2], 100, &.{ .visit_policy = visit_policy });
    try testing.expectEqual(.left, no_reserve.outcome);
    try testing.expectEqual(null, no_reserve.reservation);

    visit_policy.available_weights = reserve_and_confirm.available_weights;
    visit_policy.reserved_weights = @splat(0);
    const no_confirm = try run_fixture(immediate[0..3], 100, &.{ .visit_policy = visit_policy });
    try testing.expectEqual(.left, no_confirm.outcome);

    visit_policy.reserved_weights = .{ 0, 1, 0 };
    const abandoned = try run_fixture(immediate[0..3], 100, &.{ .visit_policy = visit_policy });
    try testing.expectEqual(.abandoned, abandoned.outcome);
    try testing.expectEqual(try seat.canonical_uuid(reservation_id), abandoned.reservation.?);
}

test "late confirmation waits from the observed Reserve Result and trusts the Confirm Result" {
    var visit_policy = reserve_and_confirm;
    visit_policy.reserved_weights = .{ 0, 0, 1 };
    visit_policy.expiry_delay = .fixed(7);
    var script = [_]http.Reply{
        immediate[0],
        immediate[1],
        reserve_seats.reply(.POST, submitted),
        reserve_seats.success(.GET, reserved),
        confirm_seats.failure("reservation_expired"),
    };
    const hold_ns = 30 * std.time.ns_per_s;
    const expired = try run_fixture(&script, hold_ns + 100, &.{ .visit_policy = visit_policy });
    try testing.expectEqual(.reservation_expired, expired.outcome.operation_failed);
    try testing.expectEqualSlices(
        http.Time,
        &.{ 0, 1, 2, 8, hold_ns + 16 },
        expired.dispatch_times[0..script.len],
    );

    script[4] = immediate[3];
    const confirmed_late = try run_fixture(&script, hold_ns + 100, &.{
        .visit_policy = visit_policy,
    });
    try testing.expectEqual(try seat.canonical_uuid(confirmation_id), confirmed_late.outcome.confirmed);
    try testing.expectEqual(expired.dispatch_times, confirmed_late.dispatch_times);
}

test "Confirm rechecks the sale end after a think timer" {
    var visit_policy = reserve_and_confirm;
    visit_policy.confirm_delay = .fixed(31 * std.time.ns_per_s - 3);
    const observed = try run_fixture(&.{
        get_event.success(.POST, short_sale), immediate[1], immediate[2],
    }, 32 * std.time.ns_per_s, &.{ .visit_policy = visit_policy });
    try testing.expectEqual(.outside_sale_window, observed.outcome);
    try testing.expectEqual(31 * std.time.ns_per_s, observed.ends[0]);
    try testing.expectEqual(3, observed.operations);
}

test "queued Reserve expires at the sale cutoff before the next POST token" {
    var fixture: Fixture = .{ .post_rate = 2 };
    fixture.policy.admission_timeout_ns = std.time.ns_per_s;
    fixture.policy.observation_timeout_ns = std.time.ns_per_s;
    fixture.policy.attempt_timeout_ns = std.time.ns_per_s;
    const observed = try run_fixture(&.{
        get_event.success(.POST, short_sale), immediate[1],
    }, 2 * std.time.ns_per_s, &fixture);
    try testing.expectEqual(.outside_sale_window, observed.outcome);
    try testing.expectEqual(0, observed.unresolved_count);
    try testing.expectEqual(std.time.ns_per_s, observed.ends[0]);
    try testing.expectEqualSlices(http.Time, &.{ 0, std.time.ns_per_s / 2 }, observed.dispatch_times[0..2]);
}

test "a throttled Reserve cannot retry its POST past the sale cutoff" {
    const cutoff = std.time.ns_per_s;
    var visit_policy = reserve_and_confirm;
    visit_policy.browse_delay = .fixed(cutoff - 4);
    const throttled: http.Reply = .{
        .expected = reserve_seats.attempt(.POST),
        .delay_ns = 1,
        .outcome = .{ .status = 429 },
    };
    const observed = try run_fixture(&.{
        get_event.success(.POST, short_sale), immediate[1], throttled,
    }, 2 * std.time.ns_per_s, &.{ .visit_policy = visit_policy });
    try testing.expectEqual(.outside_sale_window, observed.outcome);
    try testing.expect(observed.ends[0] >= cutoff);
    try testing.expectEqualSlices(http.Time, &.{ 0, cutoff - 3, cutoff - 2 }, observed.dispatch_times[0..3]);
}

test "the step and visit-time limits stop new commands while a pending Confirm still polls" {
    var visit_policy = reserve_and_confirm;
    visit_policy.steps_max = 2;
    const steps = try run_fixture(immediate[0..2], 100, &.{ .visit_policy = visit_policy });
    try testing.expectEqual(.step_limit, steps.outcome);
    try testing.expectEqual(2, steps.operations);

    visit_policy = reserve_and_confirm;
    visit_policy.visit_timeout_ns = 5;
    visit_policy.confirm_delay = .fixed(20);
    const timed_out = try run_fixture(immediate[0..3], 100, &.{ .visit_policy = visit_policy });
    try testing.expectEqual(.visit_timeout, timed_out.outcome);
    try testing.expectEqual(5, timed_out.ends[0]);
    try testing.expectEqual(3, timed_out.operations);

    visit_policy.confirm_delay = .fixed(0);
    const pending = try run_fixture(&.{
        immediate[0],                          immediate[1],                           immediate[2],
        confirm_seats.reply(.POST, submitted), confirm_seats.success(.GET, confirmed),
    }, 100, &.{ .visit_policy = visit_policy });
    try testing.expectEqual(try seat.canonical_uuid(confirmation_id), pending.outcome.confirmed);
    try testing.expectEqual(9, pending.dispatch_times[4]);
    try testing.expectEqual(4, pending.operations);
}

test "successive closed visits clear the hold and keep independent random streams" {
    var classes: std.StringHashMapUnmanaged(u64) = .empty;
    defer classes.deinit(testing.allocator);
    try classes.put(testing.allocator, "general", 1);
    var fixture: Fixture = .{ .visits = 2 };
    fixture.preferences.classes = classes;
    fixture.visit_policy.browse_delay = .{ .min_ns = 2, .max_ns = 3 };
    fixture.visit_policy.confirm_delay = .{ .min_ns = 4, .max_ns = 5 };
    fixture.visit_policy.idle_delay = .{ .min_ns = 20, .max_ns = 22 };
    fixture.visit_policy.reserved_weights = .{ std.math.maxInt(u64) - 1, 1, 0 };
    const script = comptime immediate ++ .{
        get_event.at("05050505-0505-4505-8505-050505050505").success(.POST, details),
        check_seats.at("06060606-0606-4606-8606-060606060606").success(.POST, premium_available),
    };
    var streams: http.Streams = .init(42, 0);
    const think = streams.think.random();
    const first_check = 1 + think.intRangeAtMost(u64, 2, 3);
    const confirm_at = first_check + 2 + think.intRangeAtMost(u64, 4, 5);
    const second_start = confirm_at + 1 + think.intRangeAtMost(u64, 20, 22);
    const second_check = second_start + 1 + think.intRangeAtMost(u64, 2, 3);
    _ = think.intRangeAtMost(u64, 20, 22);

    const baseline = try run_fixture(&script, second_check + 2, &fixture);
    try testing.expectEqual(.confirmed, std.meta.activeTag(baseline.outcomes[0].?));
    try testing.expectEqual(.insufficient_seats, baseline.outcomes[1].?);
    try testing.expectEqual(null, baseline.reservation);
    try testing.expectEqualSlices(http.Time, &.{ 0, second_start }, &baseline.starts);
    try testing.expectEqualSlices(http.Time, &.{
        0, first_check, first_check + 1, confirm_at, second_start, second_check,
    }, baseline.dispatch_times[0..script.len]);
    try testing.expectEqual(think.int(u64), baseline.think_next);
    const action = streams.action.random();
    for ([_]u64{ 1, 1, 1, 1, 1, std.math.maxInt(u64), 1, 1, 1, 1 }) |total| {
        _ = action.uintLessThan(u64, total);
    }
    try testing.expectEqual(action.int(u64), baseline.action_next);

    fixture.extra_jitter = true;
    const perturbed = try run_fixture(&script, second_check + 2, &fixture);
    try testing.expectEqual(baseline.outcomes, perturbed.outcomes);
    try testing.expectEqual(baseline.dispatch_times, perturbed.dispatch_times);
    try testing.expectEqual(baseline.action_next, perturbed.action_next);
    try testing.expectEqual(baseline.think_next, perturbed.think_next);
    try testing.expect(baseline.jitter_next != perturbed.jitter_next);
    const jitter = streams.jitter.random();
    for (0..perturbed.jitter_draws) |_| _ = jitter.int(u64);
    try testing.expectEqual(jitter.int(u64), perturbed.jitter_next);

    const throttled_script = comptime [_]http.Reply{.{
        .expected = get_event.attempt(.POST),
        .outcome = .{ .status = 429 },
        .delay_ns = 1,
    }} ++ script;
    fixture.extra_jitter = false;
    const throttled = try run_fixture(&throttled_script, second_check + 5, &fixture);
    const retry_at = throttled.dispatch_times[1];
    try testing.expect(retry_at >= 2 and retry_at <= 3);
    for (baseline.dispatch_times[0..script.len], throttled.dispatch_times[1..throttled_script.len]) |before, after| {
        try testing.expectEqual(before, after - retry_at);
    }
    try testing.expectEqual(baseline.outcomes, throttled.outcomes);
    try testing.expectEqual(baseline.action_next, throttled.action_next);
    try testing.expectEqual(baseline.think_next, throttled.think_next);
}

test "an availability observation below the party size ends the visit before Reserve" {
    const observed = try run(&.{
        immediate[0],
        check_seats.success(.POST, "{" ++ event_field ++
            ",\"classes\":{\"general\":{\"total\":8,\"available\":1}," ++
            "\"premium\":{\"total\":3,\"available\":3}}}"),
    }, 100);
    try testing.expectEqual(.insufficient_seats, observed.outcome);
    try testing.expectEqual(null, observed.reservation);
    try testing.expectEqual(2, observed.operations);
    try testing.expectEqual(1, observed.contentions);
    try testing.expectEqual(0, observed.switches);
}

test "Check contention chooses an alternate class and checks it with a fresh Operation" {
    const observed = try run_with_alternate(&.{
        immediate[0],
        check_seats.success(.POST, premium_available),
        (comptime check_seats.at(reserve_seats.id)).success(.POST, premium_available),
        reserve_premium.success(.POST, premium_reserved),
        (comptime confirm_seats.at("05050505-0505-4505-8505-050505050505")).success(.POST, confirmed),
    });
    try testing.expectEqual(.confirmed, std.meta.activeTag(observed.outcome));
    try testing.expectEqual(1, observed.contentions);
    try testing.expectEqual(1, observed.switches);
    try testing.expectEqual(5, observed.operations);
}

test "definitive Reserve contention uses the same party size in an alternate class" {
    const observed = try run_with_alternate(&.{
        immediate[0],
        check_seats.success(.POST, both_available),
        reserve_seats.failure("insufficient_seats"),
        (comptime check_seats.at(confirm_seats.id)).success(.POST, premium_available),
        (comptime reserve_premium.at("05050505-0505-4505-8505-050505050505")).success(.POST, premium_reserved),
        (comptime confirm_seats.at("06060606-0606-4606-8606-060606060606")).success(.POST, confirmed),
    });
    try testing.expectEqual(.confirmed, std.meta.activeTag(observed.outcome));
    try testing.expectEqual(1, observed.contentions);
    try testing.expectEqual(1, observed.switches);
    try testing.expectEqual(6, observed.operations);
}

test "oversized party leaves before checking seats" {
    const observed = try run_with_preferences(immediate[0..1], 100, .{
        .events = &allowed_events,
        .entry_weights = .{ 0, 1 },
        .parties = &.{.{ .quantity = 9, .weight = 1 }},
    });
    try testing.expectEqual(.class_unavailable, observed.outcome);
    try testing.expectEqual(0, observed.contentions);
    try testing.expectEqual(1, observed.operations);
}

test "listing intersects the allowlist with ready Events in the reservation window" {
    const unready = comptime listed_event(unready_event_id, "creating", 1700000000, 1700001000);
    const closed = comptime listed_event(closed_event_id, "ready", 1700000000, 1700000030);
    const disabled = comptime listed_event(disabled_event_id, "ready", 1700000000, 1700001000);
    const foreign = comptime listed_event(foreign_event_id, "ready", 1700000000, 1700001000);
    const other_entries = unready ++ "," ++ closed ++ "," ++ disabled ++ "," ++ foreign;
    const preferences: simulator.Preferences = .{
        .entry_weights = .{ 1, 0 },
        .events = &.{
            allowed_events[0],
            .{ .event_id = try seat.canonical_uuid(unready_event_id), .weight = 50 },
            .{ .event_id = try seat.canonical_uuid(closed_event_id), .weight = 50 },
            .{ .event_id = try seat.canonical_uuid(disabled_event_id), .weight = 0 },
        },
    };
    const left = try run_with_preferences(&.{
        get_events.success(.POST, "{\"events\":[" ++ other_entries ++ "," ++ details ++ "]}"),
        (comptime get_event.at(check_seats.id)).success(.POST, listed_event(event_id, "failed", 1700000000, 1700001000)),
    }, 100, preferences);
    try testing.expectEqual(.event_not_ready, left.outcome);
    try testing.expectEqual(2, left.operations);

    const omitted = try run_with_preferences(&.{
        get_events.success(.POST, "{\"events\":[" ++ other_entries ++ "]}"),
    }, 100, preferences);
    try testing.expectEqual(.event_unavailable, omitted.outcome);
    try testing.expectEqual(1, omitted.operations);

    const empty = try run_with_preferences(&.{get_events.success(.POST, "{\"events\":[]}")}, 100, preferences);
    try testing.expectEqual(.event_unavailable, empty.outcome);
    try testing.expectEqual(1, empty.operations);
}

test "listing rejects missing sale metadata and unexpected continuation fields" {
    const invalid = [_]http.Reply{
        get_events.success(.POST, "{\"events\":[{" ++ event_field ++
            ",\"state\":\"ready\",\"timeout_seconds\":30,\"classes\":{\"general\":8}}]}"),
        get_events.success(.POST, "{\"events\":[" ++ details ++ "],\"next\":\"cursor\"}"),
    };
    for (invalid) |reply| {
        const observed = try run_with_preferences(&.{reply}, 100, .{
            .entry_weights = .{ 1, 0 },
            .events = &allowed_events,
        });
        try testing.expectEqual(Visit.Outcome{ .invalid_result = error.InvalidFields }, observed.outcome);
        try testing.expectEqual(1, observed.operations);
        try testing.expectEqual(0, observed.contentions);
    }
}

test "an invalid Reserve Result ends the visit without attempting an eligible alternate" {
    const observed = try run_with_alternate(&.{
        immediate[0],
        check_seats.success(.POST, both_available),
        reserve_seats.success(.POST, premium_reserved),
    });
    try testing.expectEqual(Visit.Outcome{ .invalid_result = error.MismatchedClass }, observed.outcome);
    try testing.expectEqual(3, observed.operations);
    try testing.expectEqual(0, observed.contentions);
    try testing.expectEqual(0, observed.switches);
}

fn listed_event(comptime id: []const u8, comptime state: []const u8, comptime starts: u64, comptime ends: u64) []const u8 {
    return std.fmt.comptimePrint(
        "{{\"event_id\":\"{s}\",\"state\":\"{s}\",\"timeout_seconds\":30," ++
            "\"description\":\"A show\",\"created_at\":1700000000,\"sale_starts_at\":{d}," ++
            "\"sale_ends_at\":{d},\"classes\":{{\"general\":8}}}}",
        .{ id, state, starts, ends },
    );
}

test "Get Event must return current details for the selected ready Event" {
    const legacy = "{" ++ event_field ++ ",\"state\":\"ready\",\"timeout_seconds\":30," ++
        "\"classes\":{\"general\":8}}";
    const invalid = try run(&.{get_event.success(.POST, legacy)}, 100);
    try testing.expectEqual(
        Visit.Outcome{ .invalid_result = error.InvalidFields },
        invalid.outcome,
    );
    try testing.expectEqual(1, invalid.operations);
    try testing.expectEqual(null, invalid.reservation);

    const creating = "{" ++ event_field ++ ",\"state\":\"creating\",\"timeout_seconds\":30," ++
        "\"description\":\"A show\",\"created_at\":1700000000,\"sale_starts_at\":1700000000," ++
        "\"sale_ends_at\":1700001000,\"classes\":{\"general\":8}}";
    const not_ready = try run(&.{get_event.success(.POST, creating)}, 100);
    try testing.expectEqual(.event_not_ready, not_ready.outcome);
    try testing.expectEqual(1, not_ready.operations);
    try testing.expectEqual(null, not_ready.reservation);
}

test "Check must match the Event and every configured class total" {
    const checks = [_]struct { reply: http.Reply, err: anyerror }{
        .{
            .reply = check_seats.success(.POST, "{\"event_id\":\"" ++ reservation_id ++
                "\",\"classes\":{\"general\":{\"total\":8,\"available\":8}," ++
                "\"premium\":{\"total\":3,\"available\":3}}}"),
            .err = error.MismatchedEvent,
        },
        .{
            .reply = check_seats.success(.POST, "{" ++ event_field ++
                ",\"classes\":{\"general\":{\"total\":8,\"available\":8}," ++
                "\"premium\":{\"total\":4,\"available\":3}}}"),
            .err = error.MismatchedClasses,
        },
        .{
            .reply = check_seats.success(.POST, "{" ++ event_field ++
                ",\"classes\":{\"general\":{\"total\":8,\"available\":9}," ++
                "\"premium\":{\"total\":3,\"available\":3}}}"),
            .err = error.InvalidSeatResult,
        },
    };
    for (checks) |case| {
        const observed = try run(&.{ immediate[0], case.reply }, 100);
        try testing.expectEqual(Visit.Outcome{ .invalid_result = case.err }, observed.outcome);
        try testing.expectEqual(null, observed.reservation);
        try testing.expectEqual(2, observed.operations);
    }
}

test "Reserve must match the class and quantity and return a current native UUID" {
    const invalid_reservations = [_]struct { reply: http.Reply, err: anyerror }{
        .{
            .reply = reserve_seats.success(.POST, "{" ++ event_field ++ ",\"class\":\"premium\"," ++
                "\"quantity\":2,\"reservation_id\":\"" ++ reservation_id ++ "\"}"),
            .err = error.MismatchedClass,
        },
        .{
            .reply = reserve_seats.success(.POST, "{" ++ event_field ++ ",\"class\":\"general\"," ++
                "\"quantity\":1,\"reservation_id\":\"" ++ reservation_id ++ "\"}"),
            .err = error.MismatchedQuantity,
        },
        .{
            .reply = reserve_seats.success(.POST, "{" ++ event_field ++ ",\"class\":\"general\"," ++
                "\"quantity\":2,\"reservation_id\":\"00000000-0000-0000-0000-000000000000\"}"),
            .err = error.InvalidNativeID,
        },
        .{
            .reply = reserve_seats.success(.POST, "{" ++ event_field ++ ",\"class\":\"general\"," ++
                "\"quantity\":2,\"reservation_id\":\"123\"}"),
            .err = error.InvalidUUID,
        },
    };
    for (invalid_reservations) |case| {
        const observed = try run(&.{ immediate[0], immediate[1], case.reply }, 100);
        try testing.expectEqual(Visit.Outcome{ .invalid_result = case.err }, observed.outcome);
        try testing.expectEqual(null, observed.reservation);
        try testing.expectEqual(3, observed.operations);
    }
}

test "Confirm must identify a valid posting transfer distinct from the hold" {
    const invalid_confirmations = [_]struct { reply: http.Reply, err: anyerror }{
        .{
            .reply = confirm_seats.success(.POST, "{" ++ event_field ++
                ",\"reservation_id\":\"" ++ confirmation_id ++ "\"}"),
            .err = error.InvalidFields,
        },
        .{
            .reply = confirm_seats.success(.POST, "{" ++ event_field ++
                ",\"confirmation_id\":\"" ++ reservation_id ++ "\"}"),
            .err = error.InvalidNativeID,
        },
        .{
            .reply = confirm_seats.success(.POST, "{" ++ event_field ++
                ",\"confirmation_id\":\"ffffffff-ffff-ffff-ffff-ffffffffffff\"}"),
            .err = error.InvalidNativeID,
        },
    };
    for (invalid_confirmations) |case| {
        const observed = try run(&.{ immediate[0], immediate[1], immediate[2], case.reply }, 100);
        try testing.expectEqual(Visit.Outcome{ .invalid_result = case.err }, observed.outcome);
        try testing.expectEqual(try seat.canonical_uuid(reservation_id), observed.reservation.?);
        try testing.expectEqual(4, observed.operations);
    }
}

test "a Reserve failure Result ends the visit without a hold" {
    const observed = try run(&.{
        immediate[0],
        check_seats.success(.POST, both_available),
        reserve_seats.failure("insufficient_seats"),
    }, 100);
    try testing.expectEqual(
        Visit.Outcome.insufficient_seats,
        observed.outcome,
    );
    try testing.expectEqual(1, observed.contentions);
    try testing.expectEqual(null, observed.reservation);
    try testing.expectEqual(3, observed.operations);
}

test "an uncertain Reserve queries its original UUID and stops unresolved at the GET budget" {
    const lost: http.Reply = .{
        .expected = reserve_seats.attempt(.POST),
        .outcome = .{ .status = 503 },
        .delay_ns = 1,
    };
    const missing: http.Reply = .{
        .expected = reserve_seats.attempt(.GET),
        .outcome = .{ .status = 404 },
        .delay_ns = 1,
    };
    const script = [_]http.Reply{
        immediate[0], check_seats.success(.POST, both_available), lost, missing, missing, missing,
    };
    const observed = try run_with_alternate(&script);
    try testing.expectEqual(
        Visit.Outcome{ .operation_stopped = .{ .unresolved = true, .reason = .get_budget } },
        observed.outcome,
    );
    try testing.expectEqual(null, observed.reservation);
    try testing.expectEqual(3, observed.operations);
    try testing.expectEqual(0, observed.contentions);
    try testing.expectEqual(0, observed.switches);
}

test "a missing Reserve before acceptance can recover the original submission" {
    const missing: http.Reply = .{
        .expected = reserve_seats.attempt(.GET),
        .outcome = .{ .status = 404 },
        .delay_ns = 1,
    };
    var fixture: Fixture = .{};
    fixture.policy.recovery = .{ .grace_ns = 2 };
    const observed = try run_fixture(&.{
        immediate[0], immediate[1], lost_reserve, missing, missing, immediate[2], immediate[3],
    }, 100, &fixture);
    try testing.expectEqual(try seat.canonical_uuid(confirmation_id), observed.outcome.confirmed);
    try testing.expectEqual(4, observed.operations);
}

test "a queued recovery drops at the exclusive sale cutoff from the paired clock" {
    const cutoff = ns_per_s / 2;
    var fixture: Fixture = .{
        .post_rate = 6,
        .clock = .{
            .unix_ns = 1_700_000_000 * ns_per_s + 3 * ns_per_s / 4,
            .monotonic = ns_per_s / 4,
        },
    };
    fixture.visit_policy.reserved_weights = .{ 0, 1, 0 };
    fixture.policy.admission_timeout_ns = ns_per_s;
    fixture.policy.observation_timeout_ns = ns_per_s;
    fixture.policy.attempt_timeout_ns = ns_per_s;
    fixture.policy.recovery = .{ .grace_ns = 2 };
    const pending = reserve_seats.reply(.GET, submitted);
    const observed = try run_fixture(&.{
        get_event.success(.POST, short_sale),  immediate[1], lost_reserve, pending, pending,
        reserve_seats.success(.GET, reserved),
    }, 2 * ns_per_s, &fixture);
    try testing.expect(observed.dispatch_times[4] < cutoff);
    try testing.expectEqual(cutoff, observed.dispatch_times[5]);
    try testing.expectEqual(.abandoned, observed.outcome);
    try testing.expectEqual(3, observed.operations);
}

test "an acknowledged Reserve and a lost Confirm stay query-only" {
    const lost: http.Reply = .{
        .expected = confirm_seats.attempt(.POST),
        .outcome = .{ .status = 503 },
        .delay_ns = 1,
    };
    var fixture: Fixture = .{};
    fixture.policy.recovery = .{ .grace_ns = 2 };
    const observed = try run_fixture(&.{
        immediate[0],                           immediate[1],                         reserve_seats.reply(.POST, submitted),
        reserve_seats.reply(.GET, submitted),   reserve_seats.reply(.GET, submitted), reserve_seats.success(.GET, reserved),
        lost,                                   confirm_seats.reply(.GET, submitted), confirm_seats.reply(.GET, submitted),
        confirm_seats.success(.GET, confirmed),
    }, 100, &fixture);
    try testing.expectEqual(try seat.canonical_uuid(confirmation_id), observed.outcome.confirmed);
    try testing.expectEqual(4, observed.operations);
    try testing.expectEqual(0, observed.unresolved_count);
}

test "a Reserve success observed after the hold window leaves usability to Confirm" {
    var fixture: Fixture = .{};
    fixture.policy.observation_timeout_ns = 60 * ns_per_s;
    fixture.policy.poll_interval_ns = 15 * ns_per_s;
    fixture.policy.get_count_max = 4;
    fixture.policy.recovery = .{ .grace_ns = 30 * ns_per_s };
    const pending = reserve_seats.reply(.GET, submitted);
    const reserve_script = [_]http.Reply{
        immediate[0],                          immediate[1], lost_reserve, pending, pending, pending,
        reserve_seats.success(.GET, reserved),
    };
    for ([_]http.Reply{ immediate[3], confirm_seats.failure("reservation_expired") }) |confirm| {
        const script = reserve_script ++ [_]http.Reply{confirm};
        const observed = try run_fixture(&script, 61 * ns_per_s, &fixture);
        try testing.expect(observed.late_reserve_success);
        try testing.expectEqual(4, observed.operations);
        try testing.expectEqual(0, observed.unresolved_count);
        if (std.mem.eql(u8, confirm.body, immediate[3].body)) {
            try testing.expectEqual(try seat.canonical_uuid(confirmation_id), observed.outcome.confirmed);
        } else {
            try testing.expectEqual(.reservation_expired, observed.outcome.operation_failed);
        }
    }
    fixture.visit_policy.reserved_weights = .{ 0, 1, 0 };
    const observed = try run_fixture(&reserve_script, 61 * ns_per_s, &fixture);
    try testing.expect(observed.late_reserve_success);
    try testing.expectEqual(.left, observed.outcome);
}

test "Visit retains the original submission for unresolved delivery and invalid Results" {
    const rejected: http.Reply = .{
        .expected = reserve_seats.attempt(.POST),
        .outcome = .{ .status = 400 },
        .delay_ns = 1,
    };
    const pending = reserve_seats.reply(.GET, submitted);
    const invalid = reserve_seats.success(.POST, premium_reserved);
    const cases = [_]struct { tail: []const http.Reply, reason: Visit.RecoveryRecord.Reason }{
        .{ .tail = &.{ lost_reserve, pending }, .reason = .{ .delivery = .get_budget } },
        .{ .tail = &.{invalid}, .reason = .{ .invalid_result = error.MismatchedClass } },
        .{ .tail = &.{rejected}, .reason = .{ .delivery = .{ .rejected = 400 } } },
    };
    for (cases, 0..) |case, index| {
        var script: [4]http.Reply = undefined;
        @memcpy(script[0..2], immediate[0..2]);
        @memcpy(script[2..][0..case.tail.len], case.tail);
        var fixture: Fixture = .{ .post_rate = 2 };
        fixture.policy.admission_timeout_ns = ns_per_s;
        fixture.policy.get_count_max = 1;
        if (index < 2) fixture.expected_recovery = .{
            .uuid = reserve_seats.id,
            .request = reserve_seats.attempt(.POST).body,
            .dispatch_index = 2,
            .reason = case.reason,
        };
        const observed = try run_fixture(script[0 .. 2 + case.tail.len], 2 * ns_per_s, &fixture);
        try testing.expectEqual(ns_per_s, observed.dispatch_times[2]);
        if (index == 2) {
            try testing.expectEqual(0, observed.unresolved_count);
            try testing.expect(!observed.outcome.operation_stopped.unresolved);
            try testing.expectEqual(case.reason.delivery, observed.outcome.operation_stopped.reason);
        }
    }
}

test "a final completion at shutdown records one confirmation" {
    const observed = try run(&immediate, 4);
    try testing.expectEqual(try seat.canonical_uuid(confirmation_id), observed.outcome.confirmed);
    try testing.expectEqual(4, observed.operations);
    try testing.expectEqual(1, observed.shutdowns);
}

test "a Reserve completion at shutdown starts no Confirm" {
    const observed = try run(immediate[0..3], 3);
    try testing.expectEqual(.shutdown, observed.outcome);
    try testing.expectEqual(try seat.canonical_uuid(reservation_id), observed.reservation.?);
    try testing.expectEqual(3, observed.operations);
    try testing.expectEqual(1, observed.shutdowns);
}

test "shutdown releases an Operation waiting to poll" {
    const observed = try run(&.{get_event.reply(.POST, submitted)}, 4);
    try testing.expectEqual(
        Visit.Outcome{ .operation_stopped = .{ .unresolved = true, .reason = .shutdown } },
        observed.outcome,
    );
    try testing.expectEqual(null, observed.reservation);
    try testing.expectEqual(1, observed.operations);
    try testing.expectEqual(1, observed.poll_waits);
    try testing.expectEqual(1, observed.shutdowns);
}

const peer_url = "https://example.test/operations";
const tenant = "tenant-a";
const epoch = 1_700_000_000;
const peer_event_id = 100;
const general = seat.Tag.init("general") catch unreachable;
const premium = seat.Tag.init("premium") catch unreachable;
const peer_event = seat.Event{
    .tenant = tenant,
    .event_id = peer_event_id,
    .ledger = 1,
    .timeout_seconds = 3,
    .description = "Evening show",
    .created_at = epoch - 10,
    .sale_window = .{ .starts_at = epoch, .ends_at = epoch + 100 },
    .capacity_account_id = 1,
    .allocation_account_id = 2,
    .classes = &.{
        .{ .tag = general, .total = 1, .tb_account_id = 3 },
        .{ .tag = premium, .total = 4, .tb_account_id = 4 },
    },
    .state = .ready,
};

test "two visits see the last seat and only one can reserve and confirm it" {
    const allocator = testing.allocator;
    var peer = try Peer.init(allocator, &.{
        .submission_url = peer_url,
        .tenant = tenant,
        .events = &.{peer_event},
        .epoch_seconds = epoch,
        .operation_count_max = 8,
        .reply_delay_ns = 1,
        .terminal_delay_ns = 2,
    });
    defer peer.deinit();
    var backend = try http.Backend.scripted_provider(allocator, 2, peer.reply_provider());
    defer {
        backend.close();
        backend.deinit();
    }
    var random = std.Random.DefaultPrng.init(42);
    var visits: [2]Visit = undefined;
    var weights: std.StringHashMapUnmanaged(u64) = .empty;
    defer weights.deinit(allocator);
    try weights.put(allocator, "general", 1);
    var initialized: usize = 0;
    defer for (visits[0..initialized]) |*visit| visit.deinit();
    for (&visits, 0..) |*visit, id| {
        visit.* = try Visit.init(allocator, &.{
            .id = id,
            .seed = 42,
            .clock = .{ .unix_ns = epoch * ns_per_s, .monotonic = 0 },
            .uuid_random = random.random(),
            .submission_url = peer_url,
            .tenant = tenant,
            .credential_ref = "scripted-owner",
            .preferences = .{
                .events = &.{.{ .event_id = peer_event_id }},
                .classes = weights,
                .entry_weights = .{ 0, 1 },
            },
            .visit_policy = .{
                .available_weights = .{ 1, 0, 0 },
                .reserved_weights = .{ 1, 0, 0 },
                .browse_delay = .fixed(0),
                .confirm_delay = .fixed(0),
            },
            .policy = .{
                .routes = .{ .post = 0, .get = 1 },
                .admission_timeout_ns = 20,
                .observation_timeout_ns = 40,
                .attempt_timeout_ns = 10,
                .poll_interval_ns = 5,
                .backoff_initial_ns = 2,
                .backoff_max_ns = 2,
                .post_count_max = 3,
                .get_count_max = 3,
            },
        });
        initialized += 1;
    }
    const budget: http.Scheduler.Budget = .{ .rate = .{ .start = ns_per_s }, .burst = 2 };
    var scheduler = try http.Scheduler.init(allocator, &backend, &.{
        .capacity = visits.len,
        .response_bytes = 1024,
        .model = .closed,
        .phases = &.{.{
            .duration_ns = 100,
            .demand = .{ .start = visits.len },
            .routes = &.{ budget, budget },
        }},
    });
    defer scheduler.deinit();
    const ConcurrentVisitDriver = struct {
        visits: *[2]Visit,

        pub fn step(self: *@This(), signal: *const http.Scheduler.Event) !http.Scheduler.Action {
            return self.visits[signal.id].step(signal);
        }
    };
    var driver: ConcurrentVisitDriver = .{ .visits = &visits };
    try scheduler.run(&driver);

    try testing.expectEqual(Visit.Outcome.confirmed, std.meta.activeTag(visits[0].outcome.?));
    try testing.expectEqual(.insufficient_seats, visits[1].outcome.?);
    try testing.expectEqual(1, visits[1].contentions);
    try testing.expectEqual(4, visits[0].operations_finished);
    try testing.expectEqual(3, visits[1].operations_finished);
    try testing.expectEqual(2, scheduler.stats.peak_in_flight);
}

test "Get Events preserves ledger and UUID order within both listing bounds and replays" {
    try expect_listing(false);
    try expect_listing(true);
}

fn expect_listing(large: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const events = try allocator.alloc(seat.Event, seat.events_count_max + 1);
    const escaped_description: [seat.description_size_max]u8 = @splat('\\');
    for (events, 1..) |*fixture, id| {
        fixture.* = peer_event;
        fixture.event_id = id;
        if (large) fixture.description = &escaped_description;
    }
    events[0].ledger = 3;
    events[0].state = .creating;
    events[1].ledger = 2;
    events[1].state = .failed;

    var peer = try Peer.init(testing.allocator, &.{
        .submission_url = peer_url,
        .tenant = tenant,
        .events = events,
        .epoch_seconds = epoch,
        .operation_count_max = 1,
    });
    defer peer.deinit();
    var backend = try http.Backend.scripted_provider(testing.allocator, 1, peer.reply_provider());
    defer {
        backend.close();
        backend.deinit();
    }

    const id = "01010101-0101-4101-8101-010101010101";
    const request = "{\"id\":\"" ++ id ++ "\",\"name\":\"SeatReservation\",\"body\":{\"command\":\"get_events\"}}";
    const response = try allocator.alloc(u8, operation.output_size_max);
    const deadline = 10 * ns_per_s;
    const admission = try backend.trySubmit(.{
        .attempt = .{ .method = .POST, .url = peer_url, .body = request },
        .response = response,
    }, deadline);
    const completion = (try backend.next(deadline)).?;
    try testing.expectEqual(admission.accepted, completion.handle);
    try testing.expectEqual(200, completion.outcome.status);
    const original = try allocator.dupe(u8, response[0..completion.length]);
    const view = try operation.parseOutputJSON(allocator, original);
    const payload = &view.state.completed.success;
    try seat.validate_get_events_payload(payload);
    const entries = payload.object.get("events").?.array.items;
    if (large) {
        try testing.expect(entries.len > 2 and entries.len < seat.events_count_max);
    } else {
        try testing.expectEqual(seat.events_count_max, entries.len);
    }
    try testing.expectEqualStrings("creating", entries[0].object.get("state").?.string);
    try testing.expectEqualStrings("failed", entries[1].object.get("state").?.string);
    for (entries, 0..) |*entry, index| {
        const expected_id: u128 = if (index < 2) index + 1 else events.len + 2 - index;
        try testing.expectEqual(expected_id, try seat.validate_get_event_payload(entry));
        try testing.expectEqual(epoch, entry.object.get("sale_starts_at").?.integer);
        try testing.expectEqual(epoch + 100, entry.object.get("sale_ends_at").?.integer);
    }

    const replay = try backend.trySubmit(.{
        .attempt = .{ .method = .GET, .url = peer_url ++ "/" ++ id },
        .response = response,
    }, deadline);
    const replayed = (try backend.next(deadline)).?;
    try testing.expectEqual(replay.accepted, replayed.handle);
    try testing.expectEqual(200, replayed.outcome.status);
    try testing.expectEqualStrings(original, response[0..replayed.length]);
}

const Response = struct {
    bytes: [2048]u8 = undefined,
    completion: http.Completion = undefined,

    fn exchange(
        self: *Response,
        backend: *http.Backend,
        attempt: *const http.Attempt,
    ) !void {
        const deadline = backend.now() + 10 * ns_per_s;
        const admission = try backend.trySubmit(.{ .attempt = attempt.*, .response = &self.bytes }, deadline);
        self.completion = (try backend.next(deadline)).?;
        try testing.expectEqual(admission.accepted, self.completion.handle);
    }

    fn body(self: *const Response) []const u8 {
        return self.bytes[0..self.completion.length];
    }

    fn view(self: *const Response, arena: std.mem.Allocator) !operation.Operation {
        try testing.expectEqual(200, self.completion.outcome.status);
        return operation.parseOutputJSON(arena, self.body());
    }
};

fn post(backend: *http.Backend, id: u128, command: seat.Command) !Response {
    var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
    var body_buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&body_buffer);
    try std.json.Stringify.value(.{
        .id = operation.uuidToString(id, &uuid_buffer),
        .name = "SeatReservation",
        .body = command,
    }, .{}, &writer);
    var response: Response = .{};
    try response.exchange(backend, &.{ .method = .POST, .url = peer_url, .body = writer.buffered() });
    return response;
}

fn get(backend: *http.Backend, id: u128) !Response {
    var path: [peer_url.len + 1 + operation.uuid_string_size]u8 = undefined;
    @memcpy(path[0 .. peer_url.len + 1], peer_url ++ "/");
    _ = operation.uuidToString(id, path[peer_url.len + 1 ..]);
    var response: Response = .{};
    try response.exchange(backend, &.{ .method = .GET, .url = &path });
    return response;
}

fn expect_availability(
    arena: std.mem.Allocator,
    response: *const Response,
    general_available: u32,
    premium_available_count: u32,
) !void {
    const view = try response.view(arena);
    const payload = &view.state.completed.success;
    const balances = payload.object.get("classes").?.object;
    const general_balance = balances.get("general").?.object;
    const premium_balance = balances.get("premium").?.object;
    try testing.expectEqual(1, general_balance.get("total").?.integer);
    try testing.expectEqual(4, premium_balance.get("total").?.integer);
    try testing.expectEqual(general_available, general_balance.get("available").?.integer);
    try testing.expectEqual(premium_available_count, premium_balance.get("available").?.integer);
}

fn expect_failure(arena: std.mem.Allocator, response: *const Response, code: seat.FailureCode) !void {
    const view = try response.view(arena);
    const payload = view.state.completed.failure.object;
    try testing.expectEqual(1, payload.count());
    try testing.expectEqualStrings(@tagName(code), payload.get("code").?.string);
}

test "hold expiry restores the full quantity and preserves committed and observed Results" {
    const allocator = testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var peer = try Peer.init(allocator, &.{
        .submission_url = peer_url,
        .tenant = tenant,
        .events = &.{peer_event},
        .epoch_seconds = epoch,
        .operation_count_max = 16,
    });
    defer peer.deinit();
    var backend = try http.Backend.scripted_provider(allocator, 2, peer.reply_provider());
    defer {
        backend.close();
        backend.deinit();
    }

    const check: seat.Command = .{ .check_seats = peer_event_id };
    const initial = try post(&backend, 1, check);
    try expect_availability(arena, &initial, 1, 4);

    const reserve_premium_command: seat.Command = .{
        .reserve_seats = .{ .event_id = peer_event_id, .class = premium, .quantity = 3 },
    };
    const held = try post(&backend, 2, reserve_premium_command);
    const held_view = try held.view(arena);
    const held_payload = held_view.state.completed.success.object;
    try testing.expectEqual(3, held_payload.get("quantity").?.integer);
    const held_reservation_id = try seat.canonical_uuid(held_payload.get("reservation_id").?.string);
    const blocked = try post(&backend, 3, reserve_premium_command);
    try expect_failure(arena, &blocked, .insufficient_seats);

    const held_general = try post(&backend, 4, .{ .reserve_seats = .{
        .event_id = peer_event_id,
        .class = general,
        .quantity = 1,
    } });
    const general_view = try held_general.view(arena);
    const general_reservation = general_view.state.completed.success.object.get("reservation_id").?;
    const confirm_general: seat.Command = .{ .confirm_seats = .{
        .event_id = peer_event_id,
        .reservation_id = try seat.canonical_uuid(general_reservation.string),
    } };

    try testing.expect(try backend.next(ns_per_s) == null);
    const replay = try post(&backend, 2, reserve_premium_command);
    try testing.expectEqualStrings(held.body(), replay.body());
    const conflict = try post(&backend, 2, .{ .reserve_seats = .{
        .event_id = peer_event_id,
        .class = premium,
        .quantity = 1,
    } });
    try testing.expectEqual(409, conflict.completion.outcome.status);

    const deadline = peer_event.timeout_seconds * ns_per_s;
    try testing.expect(try backend.next(deadline - 1) == null);
    const before = try post(&backend, 5, check);
    try expect_availability(arena, &before, 0, 1);
    const posted = try post(&backend, 6, confirm_general);
    const posted_view = try posted.view(arena);
    try testing.expect(posted_view.state.completed == .success);

    try testing.expect(try backend.next(deadline) == null);
    const at_expiry = try post(&backend, 7, check);
    try expect_availability(arena, &at_expiry, 0, 4);
    const expired = try post(&backend, 8, .{ .confirm_seats = .{
        .event_id = peer_event_id,
        .reservation_id = held_reservation_id,
    } });
    try expect_failure(arena, &expired, .reservation_expired);

    try testing.expect(try backend.next(deadline + 1) == null);
    const after = try post(&backend, 9, check);
    try expect_availability(arena, &after, 0, 4);
    const repeated_confirm = try post(&backend, 10, confirm_general);
    const repeat_view = try repeated_confirm.view(arena);
    try testing.expect(repeat_view.state.completed == .success);
    const read_initial = try get(&backend, 1);
    const read_held = try get(&backend, 2);
    const retry_blocked = try post(&backend, 3, reserve_premium_command);
    const read_expired = try get(&backend, 8);
    try testing.expectEqualStrings(initial.body(), read_initial.body());
    try testing.expectEqualStrings(held.body(), read_held.body());
    try testing.expectEqualStrings(blocked.body(), retry_blocked.body());
    try testing.expectEqualStrings(expired.body(), read_expired.body());
}

test "Operation views keep the submitted hash and use dispatch time for visibility" {
    const allocator = testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var peer = try Peer.init(allocator, &.{
        .submission_url = peer_url,
        .tenant = tenant,
        .events = &.{peer_event},
        .epoch_seconds = epoch,
        .operation_count_max = 1,
        .reply_delay_ns = 2,
        .terminal_delay_ns = ns_per_s,
    });
    defer peer.deinit();
    var backend = try http.Backend.scripted_provider(allocator, 2, peer.reply_provider());
    defer {
        backend.close();
        backend.deinit();
    }

    const unknown = try get(&backend, 1);
    try testing.expectEqual(404, unknown.completion.outcome.status);
    const first = try post(&backend, 1, .{ .get_event = peer_event_id });
    try testing.expectEqual(2, first.completion.dispatched);
    try testing.expectEqual(4, first.completion.finished);
    const submitted_view = try first.view(arena);
    const body = try seat.parse_value(
        arena,
        "{\"command\":\"get_event\",\"event_id\":\"00000000-0000-0000-0000-000000000064\"}",
        operation.body_size_max,
    );
    try testing.expectEqual(try operation.operationHash(tenant, "SeatReservation", &body), submitted_view.hash.?);
    try testing.expectEqual(.submitted, operation.stateTag(&submitted_view.state));
    try testing.expectEqual(epoch, submitted_view.last_updated.?);
    try testing.expectEqual(epoch + operation.ttl_seconds, submitted_view.expires_at.?);
    try testing.expect(submitted_view.body == null);

    // This response arrives after the visibility boundary. Its view was selected at dispatch.
    try testing.expect(try backend.next(ns_per_s + 1) == null);
    const early_poll = try get(&backend, 1);
    try testing.expectEqual(ns_per_s + 3, early_poll.completion.finished);
    try testing.expectEqualStrings(first.body(), early_poll.body());

    const last = try get(&backend, 1);
    const completed = try last.view(arena);
    try testing.expectEqual(.completed, operation.stateTag(&completed.state));
    try testing.expectEqual(epoch + 1, completed.last_updated.?);
    try testing.expectEqual(epoch + 1 + operation.ttl_seconds, completed.expires_at.?);
    try testing.expectEqual(submitted_view.hash, completed.hash);
    try testing.expectEqual(peer_event_id, try seat.validate_get_event_payload(&completed.state.completed.success));

    const replay = try post(&backend, 1, .{ .get_event = peer_event_id });
    try testing.expectEqualStrings(last.body(), replay.body());
}

test "accepted Reserve survives a lost response and replay at the Operation limit" {
    const allocator = testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var peer = try Peer.init(allocator, &.{
        .submission_url = peer_url,
        .tenant = tenant,
        .events = &.{peer_event},
        .epoch_seconds = epoch,
        .operation_count_max = 2,
        .reply_delay_ns = 5,
    });
    defer peer.deinit();
    var backend = try http.Backend.scripted_provider(allocator, 2, peer.reply_provider());
    defer {
        backend.close();
        backend.deinit();
    }
    const attempt: http.Attempt = .{
        .method = .POST,
        .url = peer_url,
        .body = "{\"id\":\"00000000-0000-0000-0000-000000000001\",\"name\":\"SeatReservation\"," ++
            "\"body\":{\"quantity\":2,\"class\":\"premium\",\"command\":\"reserve_seats\"," ++
            "\"event_id\":\"00000000-0000-0000-0000-000000000064\"}}",
    };
    var buffer: [1024]u8 = undefined;
    const request: http.Request = .{ .attempt = attempt, .response = &buffer };
    const handle = (try backend.trySubmit(request, 5)).accepted;
    const timeout = (try backend.next(5)).?;
    try testing.expectEqual(handle, timeout.handle);
    try testing.expectEqual(error.Timeout, timeout.outcome.failure);
    try testing.expectEqual(0, timeout.length);

    const balance = try post(&backend, 2, .{ .check_seats = peer_event_id });
    try expect_availability(arena, &balance, 1, 2);
    try testing.expectError(error.VirtualOperationLimit, post(&backend, 3, .{ .get_event = peer_event_id }));
    const queried = try get(&backend, 1);
    const view = try queried.view(arena);
    try testing.expectEqual(2, view.state.completed.success.object.get("quantity").?.integer);
    // The shared Operation hash preserves the order of the Body's JSON keys.
    const reordered = try post(&backend, 1, .{ .reserve_seats = .{
        .event_id = peer_event_id,
        .class = premium,
        .quantity = 2,
    } });
    try testing.expectEqual(409, reordered.completion.outcome.status);
    var replayed: Response = .{};
    try replayed.exchange(&backend, &attempt);
    try testing.expectEqualStrings(queried.body(), replayed.body());

    const canceled = (try backend.trySubmit(request, backend.now() + 10)).accepted;
    backend.close();
    const completion = (try backend.next(backend.now())).?;
    try testing.expectEqual(canceled, completion.handle);
    try testing.expectEqual(error.Canceled, completion.outcome.failure);
    try testing.expectEqual(0, completion.length);
    try testing.expect(try backend.next(backend.now()) == null);
}

test "fault ordinals count dispatches per route and only newly placed holds" {
    const allocator = testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    var peer = try Peer.init(allocator, &.{
        .submission_url = peer_url,
        .tenant = tenant,
        .events = &.{peer_event},
        .epoch_seconds = epoch,
        .operation_count_max = 3,
        .faults = &.{
            .{ .kind = .lose_reserve, .occurrence = 2 },
            .{ .kind = .throttle_get, .occurrence = 3 },
            .{ .kind = .throttle_post, .occurrence = 1 },
            .{ .kind = .lose_reserve, .occurrence = 1 },
            .{ .kind = .throttle_get, .occurrence = 1 },
        },
    });
    defer peer.deinit();
    var backend = try http.Backend.scripted_provider(allocator, 1, peer.reply_provider());
    defer {
        backend.close();
        backend.deinit();
    }
    const reserve: seat.Command = .{ .reserve_seats = .{
        .event_id = peer_event_id,
        .class = premium,
        .quantity = 2,
    } };
    try expect_throttle(&(try post(&backend, 1, reserve)));
    try testing.expectEqual(4, peer.available[0][1]);
    try testing.expectEqual(0, peer.operations.count());
    try expect_throttle(&(try get(&backend, 1)));
    try testing.expectEqual(404, (try get(&backend, 1)).completion.outcome.status);

    const first_lost = try post(&backend, 1, reserve);
    try testing.expectEqual(error.ConnectionResetByPeer, first_lost.completion.outcome.failure);
    try testing.expectEqual(2, peer.available[0][1]);
    const replay = try post(&backend, 1, reserve);
    try testing.expectEqual(200, replay.completion.outcome.status);
    try expect_throttle(&(try get(&backend, 1)));
    const read = try get(&backend, 1);
    try testing.expectEqualStrings(replay.body(), read.body());

    var oversized = reserve;
    oversized.reserve_seats.quantity = 3;
    try expect_failure(scratch.allocator(), &(try post(&backend, 2, oversized)), .insufficient_seats);
    try testing.expectEqual(2, peer.available[0][1]);
    const second_lost = try post(&backend, 3, reserve);
    try testing.expectEqual(error.ConnectionResetByPeer, second_lost.completion.outcome.failure);
    try testing.expectEqual(0, peer.available[0][1]);
    try testing.expectEqual(3, peer.operations.count());
    const second_read = try get(&backend, 3);
    const second_replay = try post(&backend, 3, reserve);
    try testing.expectEqual(200, second_read.completion.outcome.status);
    try testing.expectEqual(200, second_replay.completion.outcome.status);
    try testing.expectEqualStrings(second_read.body(), second_replay.body());
    try testing.expectEqual(0, peer.available[0][1]);
}

fn expect_throttle(response: *const Response) !void {
    try testing.expectEqual(429, response.completion.outcome.status);
    try testing.expectEqualStrings("2", response.completion.retry_after().?);
    try testing.expectEqual(0, response.completion.length);
}

const ReserveRecoveryTrace = struct {
    peer: *Peer,
    visit: *const Visit,
    first_dispatch: http.Time = undefined,
    input: [1024]u8 = undefined,
    input_len: usize = 0,
    uuid: u128 = undefined,
    posts: u32 = 0,
    pending_gets: u32 = 0,
    terminal_gets: u32 = 0,
    dispatches: [6]http.Time = undefined,
    dispatches_len: usize = 0,

    fn provide(context: *anyopaque, request: *const http.Request, now: http.Time) !http.ProvidedReply {
        const self: *ReserveRecoveryTrace = @ptrCast(@alignCast(context));
        const provider = self.peer.reply_provider();
        const reply = try provider.provide(provider.context, request, now);
        if (self.visit.command != .reserve_seats) return reply;

        try testing.expect(self.dispatches_len < self.dispatches.len);
        self.dispatches[self.dispatches_len] = now;
        self.dispatches_len += 1;
        const pending = &self.visit.pending.?;
        try testing.expectEqualStrings(tenant, pending.tenant);
        try testing.expectEqualStrings("scripted-owner", self.visit.options.credential_ref);
        try testing.expectEqualStrings("Bearer fixture", request.attempt.headers[0].value);
        try testing.expectEqual(2, self.peer.available[0][1]);
        if (request.attempt.method == .POST) {
            self.posts += 1;
            if (self.posts == 1) {
                try testing.expectEqual(error.ConnectionResetByPeer, reply.outcome.failure);
                self.first_dispatch = now;
                self.uuid = pending.uuid;
                self.input_len = request.attempt.body.len;
                @memcpy(self.input[0..self.input_len], request.attempt.body);
            } else {
                try testing.expectEqual(2, self.posts);
                try testing.expectEqual(3, self.pending_gets);
                try testing.expectEqual(self.uuid, pending.uuid);
                try testing.expectEqual(self.first_dispatch, pending.first_post_at.?);
                try testing.expect(now >= self.first_dispatch + 12);
                try testing.expectEqualStrings(self.input[0..self.input_len], request.attempt.body);
                try testing.expectEqual(200, reply.outcome.status);
                try testing.expect(std.mem.find(u8, request.response[0..reply.length], "SUBMITTED") != null);
            }
        } else {
            try testing.expectEqual(200, reply.outcome.status);
            if (std.mem.find(u8, request.response[0..reply.length], "SUBMITTED") != null) {
                self.pending_gets += 1;
            } else {
                try testing.expectEqual(2, self.posts);
                self.terminal_gets += 1;
            }
        }
        return reply;
    }
};

test "Visit recovers a lost Reserve with one deduction, original expiry and one Result" {
    const first = try run_reserve_recovery();
    const second = try run_reserve_recovery();
    try testing.expectEqual(first, second);
}

fn run_reserve_recovery() ![6]http.Time {
    const allocator = testing.allocator;
    var peer = try Peer.init(allocator, &.{
        .submission_url = peer_url,
        .tenant = tenant,
        .events = &.{peer_event},
        .epoch_seconds = epoch,
        .operation_count_max = 3,
        .reply_delay_ns = 1,
        .terminal_delay_ns = 20,
        .faults = &.{.{ .kind = .lose_reserve, .occurrence = 1 }},
    });
    defer peer.deinit();
    var random = std.Random.DefaultPrng.init(42);
    var visit = try Visit.init(allocator, &.{
        .seed = 42,
        .clock = .{ .unix_ns = epoch * ns_per_s, .monotonic = 0 },
        .uuid_random = random.random(),
        .submission_url = peer_url,
        .headers = &.{.{ .name = "Authorization", .value = "Bearer fixture" }},
        .tenant = tenant,
        .credential_ref = "scripted-owner",
        .preferences = .{
            .events = &.{.{ .event_id = peer_event_id }},
            .entry_weights = .{ 0, 1 },
            .parties = &.{.{ .quantity = 2, .weight = 1 }},
        },
        .visit_policy = .{
            .available_weights = .{ 1, 0, 0 },
            .reserved_weights = .{ 0, 1, 0 },
            .browse_delay = .fixed(0),
        },
        .policy = .{
            .routes = .{ .post = 0, .get = 1 },
            .admission_timeout_ns = 20,
            .observation_timeout_ns = 40,
            .attempt_timeout_ns = 10,
            .poll_interval_ns = 5,
            .backoff_initial_ns = 2,
            .backoff_max_ns = 2,
            .post_count_max = 3,
            .get_count_max = 10,
            .recovery = .{ .grace_ns = 12 },
        },
    });
    defer visit.deinit();
    var trace: ReserveRecoveryTrace = .{ .peer = &peer, .visit = &visit };
    var backend = try http.Backend.scripted_provider(allocator, 1, .{
        .context = &trace,
        .provide = ReserveRecoveryTrace.provide,
    });
    defer backend.deinit();
    const budget: http.Scheduler.Budget = .{ .rate = .{ .start = ns_per_s }, .burst = 1 };
    var scheduler = try http.Scheduler.init(allocator, &backend, &.{
        .capacity = 1,
        .response_bytes = 1024,
        .model = .closed,
        .phases = &.{.{
            .duration_ns = 100,
            .demand = .{ .start = 1 },
            .routes = &.{ budget, budget },
        }},
    });
    defer scheduler.deinit();
    try scheduler.run(&visit);

    try testing.expectEqual(.abandoned, visit.outcome.?);
    try testing.expectEqual(3, visit.operations_finished);
    try testing.expectEqual(3, peer.operations.count());
    try testing.expectEqual(2, trace.posts);
    try testing.expectEqual(1, trace.terminal_gets);
    try testing.expectEqual(trace.uuid, visit.command.confirm_seats.reservation_id);
    try testing.expectEqual(0, visit.unresolved.items.len);
    try expect_original_expiry(&peer, &trace);
    try testing.expectEqual(trace.dispatches.len, trace.dispatches_len);
    return trace.dispatches;
}

fn expect_original_expiry(peer: *Peer, trace: *const ReserveRecoveryTrace) !void {
    const provider = peer.reply_provider();
    var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
    var url_buffer: [peer_url.len + 1 + operation.uuid_string_size]u8 = undefined;
    const query_url = try std.fmt.bufPrint(&url_buffer, "{s}/{s}", .{
        peer_url, operation.uuidToString(trace.uuid, &uuid_buffer),
    });
    var before: [1024]u8 = undefined;
    var after: [1024]u8 = undefined;
    const attempt: http.Attempt = .{ .method = .GET, .url = query_url };
    const expiry = trace.first_dispatch + peer_event.timeout_seconds * ns_per_s;
    const held = try provider.provide(provider.context, &.{
        .attempt = attempt,
        .response = &before,
    }, expiry - 1);
    try testing.expectEqual(200, held.outcome.status);
    try testing.expectEqual(2, peer.available[0][1]);
    const expired = try provider.provide(provider.context, &.{
        .attempt = attempt,
        .response = &after,
    }, expiry);
    try testing.expectEqual(200, expired.outcome.status);
    try testing.expectEqual(4, peer.available[0][1]);
    try testing.expectEqualStrings(before[0..held.length], after[0..expired.length]);
}

test "dispatch provider owns distinct response writes and preserves slot and deadline behavior" {
    const Provider = struct {
        calls: u8 = 0,

        fn reply(context: *anyopaque, request: *const http.Request, now: http.Time) !http.ProvidedReply {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, request.attempt.url, "reject")) return error.Rejected;
            try testing.expectEqual(1, request.response.len);
            self.calls += 1;
            request.response[0] = self.calls;
            return .{
                .delay_ns = if (now == 5) 5 else 10,
                .outcome = .{ .status = 200 },
                .length = 1,
                .retry_after = "1",
            };
        }
    };
    var provider: Provider = .{};
    var backend = try http.Backend.scripted_provider(testing.allocator, 2, .{
        .context = &provider,
        .provide = Provider.reply,
    });
    defer {
        backend.close();
        backend.deinit();
    }
    var a: [1]u8 = undefined;
    var b: [1]u8 = undefined;
    const first: http.Request = .{ .attempt = .{ .method = .GET, .url = peer_url }, .response = &a };
    const second: http.Request = .{ .attempt = .{ .method = .GET, .url = peer_url }, .response = &b };
    try testing.expectEqual(1, (try backend.trySubmit(first, 20)).accepted);
    try testing.expect(try backend.next(5) == null);
    try testing.expectEqual(2, (try backend.trySubmit(second, 20)).accepted);
    try testing.expect(try backend.trySubmit(first, 20) == .busy);
    try testing.expectEqual(2, provider.calls);

    for ([_]*const [1]u8{ &a, &b }, 1..) |buffer, order| {
        const completion = (try backend.next(10)).?;
        try testing.expectEqual(order, completion.handle);
        try testing.expectEqual(10, completion.finished);
        try testing.expectEqual(200, completion.outcome.status);
        try testing.expectEqual(1, completion.length);
        try testing.expectEqual(order, buffer[0]);
        try testing.expectEqualStrings("1", completion.retry_after().?);
    }

    try testing.expectError(error.Rejected, backend.trySubmit(.{
        .attempt = .{ .method = .GET, .url = "reject" },
        .response = &a,
    }, 20));
    try testing.expectEqual(3, (try backend.trySubmit(first, 10)).accepted);
    const expired = (try backend.next(10)).?;
    try testing.expectEqual(error.Timeout, expired.outcome.failure);
    try testing.expect(expired.http_started == null);
    try testing.expectEqual(2, provider.calls);

    try testing.expectEqual(4, (try backend.trySubmit(first, 20)).accepted);
    try testing.expectEqual(5, (try backend.trySubmit(second, 21)).accepted);
    const timed_out = (try backend.next(20)).?;
    try testing.expectEqual(error.Timeout, timed_out.outcome.failure);
    const delivered = (try backend.next(20)).?;
    try testing.expectEqual(200, delivered.outcome.status);
    try testing.expectEqual(4, b[0]);
}
