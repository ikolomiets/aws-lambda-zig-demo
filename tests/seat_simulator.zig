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
        .operation_ids = .{ .random = .init(&uuid_bytes, UuidBytes.fill) },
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
            .operation_ids = .{ .random = random.random() },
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
        .operation_ids = .{ .random = random.random() },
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

/// Entry point for the subprocess suite built by `test-runtime`.
pub const main = Live.main;

const Live = struct {
    const cli = @import("seat_simulator_cli");
    const paseto = @import("paseto");
    const Io = std.Io;
    const Allocator = std.mem.Allocator;
    const event_uuid = "00000000-0000-0000-0000-000000000001";
    const owner = "local-fixture-owner";
    const expiry_text = "2099-01-01T00:00:00Z";
    const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };

    const Case = enum {
        visit,
        redirect,
        unauthorized,
        untrusted,
        expired_after_prepare,
        expired_after_preflight,
        preparation,
        idle,
        stalled_post,
        active_drain,
        blocked_refresh,

        fn interrupted(case: Case) bool {
            return switch (case) {
                .preparation, .idle, .stalled_post, .active_drain, .blocked_refresh => true,
                else => false,
            };
        }

        fn exit_code(case: Case) u8 {
            if (case.interrupted()) return 130;
            return if (case == .visit) 0 else 2;
        }
    };

    pub fn main(init: std.process.Init) !u8 {
        var args = std.process.Args.Iterator.init(init.minimal.args);
        _ = args.next().?;
        if (args.next()) |name| {
            const case = std.meta.stringToEnum(Case, name).?;
            return run_client(init, case, args.next().?, args.next().?);
        }

        const io = init.io;
        const allocator = init.arena.allocator();
        const executable = try std.process.executablePathAlloc(io, allocator);
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const path = try std.fmt.allocPrint(allocator, "/tmp/seat-live-{x}", .{&nonce});
        const cwd = Io.Dir.cwd();
        try cwd.createDir(io, path, .fromMode(0o700));
        defer cwd.deleteTree(io, path) catch {};
        const dir = try cwd.openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        try generate_certificate(io, dir);
        const token = try create_token(allocator);
        var env: std.process.Environ.Map = .init(allocator);
        try env.put("PASETO_TOKEN", token);

        const first = try verify_with_timeout(init, executable, path, dir, &env, token, .visit);
        for (std.enums.values(Case)) |case| {
            const first_uuid = try verify_with_timeout(init, executable, path, dir, &env, token, case);
            if (case == .visit) try testing.expect(first != first_uuid);
        }
        return 0;
    }

    fn generate_certificate(io: Io, dir: Io.Dir) !void {
        var generate = try std.process.spawn(io, .{
            .cwd = .{ .dir = dir },
            .argv = &.{
                "openssl", "req",          "-x509",   "-newkey",                     "rsa:2048", "-nodes",
                "-keyout", "key.pem",      "-out",    "cert.pem",                    "-days",    "1",
                "-subj",   "/CN=api.test", "-addext", "subjectAltName=DNS:api.test",
            },
            .stderr = .ignore,
        });
        defer generate.kill(io);
        try testing.expectEqualDeep(std.process.Child.Term{ .exited = 0 }, try generate.wait(io));
    }

    fn create_token(allocator: Allocator) ![]const u8 {
        const keys = try paseto.Ed25519.KeyPair.generateDeterministic(@splat(7));
        var claims: paseto.PreparedClaims = undefined;
        const expiry = try paseto.parse_expiration(expiry_text);
        try claims.init(owner, &expiry, .null);
        var random: std.Random.DefaultPrng = .init(7);
        return claims.sign(allocator, random.random(), &keys.secret_key);
    }

    const LiveFixture = struct {
        io: Io,
        allocator: Allocator,
        executable: []const u8,
        path: []const u8,
        dir: Io.Dir,
        env: *const std.process.Environ.Map,
        token: []const u8,
        case: Case,

        fn spawn_client(fixture: *const LiveFixture, port: u16) !std.process.Child {
            var buffer: [64]u8 = undefined;
            const origin = try std.fmt.bufPrint(&buffer, "https://api.test:{d}/", .{port});
            return std.process.spawn(fixture.io, .{
                .argv = &.{ fixture.executable, @tagName(fixture.case), origin, fixture.path },
                .cwd = .{ .dir = fixture.dir },
                .environ_map = fixture.env,
                .stdout = .pipe,
                .stderr = .pipe,
            });
        }
    };

    fn verify_with_timeout(
        init: std.process.Init,
        exe: []const u8,
        path: []const u8,
        dir: Io.Dir,
        env: *const std.process.Environ.Map,
        token: []const u8,
        case: Case,
    ) !u128 {
        const output_dir = try std.fmt.allocPrint(init.gpa, "{s}/{s}-{d}", .{
            path, @tagName(case), Io.Clock.awake.now(init.io).nanoseconds,
        });
        defer init.gpa.free(output_dir);
        const fixture: LiveFixture = .{
            .io = init.io,
            .allocator = init.gpa,
            .executable = exe,
            .path = output_dir,
            .dir = dir,
            .env = env,
            .token = token,
            .case = case,
        };
        const Result = union(enum) { ran: anyerror!u128, timeout: Io.Cancelable!void };
        var results: [2]Result = undefined;
        var select: Io.Select(Result) = .init(init.io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.ran, verify_case, .{&fixture});
        const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(15) } };
        try select.concurrent(.timeout, Io.Timeout.sleep, .{ timeout, init.io });
        return switch (try select.await()) {
            .ran => |result| result catch |err| {
                std.log.err("live case {s}: {s}", .{ @tagName(case), @errorName(err) });
                return err;
            },
            .timeout => {
                std.log.err("live case {s} timed out", .{@tagName(case)});
                return error.ProcessTimeout;
            },
        };
    }

    fn verify_case(fixture: *const LiveFixture) !u128 {
        const io = fixture.io;
        if (fixture.case == .preparation) {
            var listener = try loopback.listen(io, .{});
            defer listener.deinit(io);
            var child = try fixture.spawn_client(listener.socket.address.getPort());
            defer child.kill(io);
            // The probe closes before the TLS connection. Leave that handshake stalled.
            const probe = try listener.accept(io);
            probe.close(io);
            const handshake = try listener.accept(io);
            defer handshake.close(io);
            var bytes: [1]u8 = undefined;
            var vectors = [_][]u8{&bytes};
            try testing.expectEqual(@as(usize, 1), try handshake.read(io, &vectors));
            try testing.expectEqual(@as(u8, 22), bytes[0]); // TLS handshake record.
            const signaled_at = try interrupt(&child, io);
            try verify_exit(fixture, &child, "", signaled_at);
            return 0;
        }

        const port = try free_port(io);
        var server = try start_server(io, fixture.dir, port);
        defer server.kill(io);
        try wait_for_server(io, port);
        var child = try fixture.spawn_client(port);
        defer child.kill(io);
        var input: [8192]u8 = undefined;
        var stream = server.stdout.?.readerStreaming(io, &input);

        if (fixture.case == .untrusted or fixture.case == .expired_after_prepare) {
            try verify_exit(fixture, &child, "", null);
            try expect_no_input(server.stdout.?.handle);
            return 0;
        }

        // Copy selected progress lines out of the pipe before wait consumes process state.
        var lines: [4096]u8 = undefined;
        var progress = child.stdout.?.readerStreaming(io, &lines);
        var peer = try HttpsPeer.init(fixture, port);
        defer peer.deinit();
        const signaled_at = try peer.exercise(&stream.interface, server.stdin.?, &child, &progress.interface);
        const output = try progress.interface.allocRemaining(fixture.allocator, .limited(64 * 1024));
        defer fixture.allocator.free(output);
        try verify_exit(fixture, &child, output, signaled_at);
        try testing.expectEqual(@as(usize, 0), stream.interface.buffered().len);
        try expect_no_input(server.stdout.?.handle);
        try peer.verify_files();
        return peer.first_uuid;
    }

    fn free_port(io: Io) !u16 {
        var listener = try loopback.listen(io, .{});
        defer listener.deinit(io);
        return listener.socket.address.getPort();
    }

    fn start_server(io: Io, dir: Io.Dir, port: u16) !std.process.Child {
        var buffer: [32]u8 = undefined;
        const address = try std.fmt.bufPrint(&buffer, "127.0.0.1:{d}", .{port});
        return std.process.spawn(io, .{
            .cwd = .{ .dir = dir },
            .argv = &.{
                "openssl", "s_server", "-accept", address,   "-quiet", "-ign_eof",
                "-cert",   "cert.pem", "-key",    "key.pem",
            },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
    }

    fn wait_for_server(io: Io, port: u16) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        for (0..100) |_| {
            const connection = address.connect(io, .{ .mode = .stream }) catch |err| switch (err) {
                error.ConnectionRefused => {
                    try io.sleep(.fromMilliseconds(10), .awake);
                    continue;
                },
                else => return err,
            };
            connection.close(io);
            return;
        }
        return error.NoLoopbackServer;
    }

    fn interrupt(child: *const std.process.Child, io: Io) !i96 {
        const now = Io.Clock.awake.now(io).nanoseconds;
        try std.posix.kill(child.id.?, .INT);
        return now;
    }

    fn expect_no_input(fd: std.posix.fd_t) !void {
        var poll: [1]std.posix.pollfd = .{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        try testing.expectEqual(@as(c_int, 0), std.c.poll(&poll, poll.len, 20));
    }

    fn verify_exit(fixture: *const LiveFixture, child: *std.process.Child, output: []const u8, signaled_at: ?i96) !void {
        const io = fixture.io;
        var buffer: [1024]u8 = undefined;
        var reader = child.stderr.?.readerStreaming(io, &buffer);
        const diagnostics = try reader.interface.allocRemaining(fixture.allocator, .limited(8192));
        defer fixture.allocator.free(diagnostics);
        const term = try child.wait(io);
        const expected: std.process.Child.Term = .{ .exited = fixture.case.exit_code() };
        if (!std.meta.eql(expected, term)) std.log.err("live diagnostic: {s}", .{diagnostics});
        try testing.expectEqualDeep(expected, term);
        switch (fixture.case) {
            .visit => {
                try contains(output, "confirmed=1");
                try contains(output, "posts=7 gets=7");
                try contains(output, "attempts=14");
                try contains(output, "stop_reason=attempt_limit");
            },
            .untrusted => try contains(diagnostics, "TlsInitializationFailed"),
            .redirect => try contains(diagnostics, "unexpected_status"),
            .unauthorized => {
                try contains(diagnostics, "AuthenticationFailed");
                try contains(output, "posts=5 gets=5");
            },
            .expired_after_prepare, .expired_after_preflight => {
                try contains(diagnostics, "InsufficientTokenLifetime");
            },
            .idle => try contains(output, "fixture refresh joined"),
            .stalled_post => try contains(output, "posts=5 gets=4"),
            .active_drain => try contains(output, "posts=5 gets=6"),
            .blocked_refresh => try contains(diagnostics, "cleanup deadline exceeded"),
            else => {},
        }
        if (signaled_at) |at| {
            const elapsed = Io.Clock.awake.now(io).nanoseconds - at;
            if (fixture.case == .blocked_refresh) {
                try testing.expect(elapsed >= 5 * ns_per_s);
                try testing.expect(elapsed < 6 * ns_per_s);
            } else {
                try testing.expect(elapsed < 2 * ns_per_s);
            }
        }
        for ([_][]const u8{ output, diagnostics }) |bytes| {
            try testing.expect(std.mem.indexOf(u8, bytes, fixture.token) == null);
        }
    }

    fn contains(haystack: []const u8, needle: []const u8) !void {
        if (std.mem.indexOf(u8, haystack, needle) == null) {
            std.log.err("expected {s} in {s}", .{ needle, haystack });
            return error.ExpectedText;
        }
    }

    const HttpsPeer = struct {
        fixture: *const LiveFixture,
        arena: std.heap.ArenaAllocator,
        backend: simulator.VirtualOperations,
        authority: []const u8,
        first_uuid: u128 = 0,
        reserve_uuid: u128 = 0,
        latest_uuid: u128 = 0,
        request_body: [1024]u8 = undefined,
        request_length: usize = 0,
        response_body: [4096]u8 = undefined,
        now: http.Time = 0,

        fn init(fixture: *const LiveFixture, port: u16) !HttpsPeer {
            var arena: std.heap.ArenaAllocator = .init(fixture.allocator);
            errdefer arena.deinit();
            const allocator = arena.allocator();
            const now_unix = Io.Clock.real.now(fixture.io).toSeconds();
            const events = try allocator.dupe(seat.Event, &.{.{
                .tenant = owner,
                .event_id = 1,
                .ledger = 1,
                .timeout_seconds = 30,
                .description = "Local fixture",
                .created_at = now_unix - 60,
                .sale_window = .{ .starts_at = now_unix - 30, .ends_at = now_unix + 60 },
                .capacity_account_id = 1,
                .allocation_account_id = 2,
                .classes = &.{.{ .tag = try seat.Tag.init("general"), .total = 5, .tb_account_id = 3 }},
                .state = .ready,
            }});
            return .{
                .arena = arena,
                .fixture = fixture,
                .authority = try std.fmt.allocPrint(allocator, "api.test:{d}", .{port}),
                .backend = try simulator.VirtualOperations.init(fixture.allocator, &.{
                    .submission_url = "/operations",
                    .tenant = owner,
                    .events = events,
                    .epoch_seconds = now_unix,
                    .operation_count_max = 12,
                    .terminal_delay_ns = 1,
                }),
            };
        }

        fn deinit(peer: *HttpsPeer) void {
            peer.backend.deinit();
            peer.arena.deinit();
        }

        fn exercise(peer: *HttpsPeer, reader: *Io.Reader, writer: Io.File, child: *std.process.Child, progress: *Io.Reader) !?i96 {
            const fixture = peer.fixture;
            const case = fixture.case;
            const io = fixture.io;
            try peer.read_post(reader, .get_event);
            if (case == .redirect) {
                var redirect_target = try loopback.listen(io, .{});
                defer redirect_target.deinit(io);
                var location: [128]u8 = undefined;
                const header = try std.fmt.bufPrint(&location, "Location: http://127.0.0.1:{d}/trap\r\n", .{
                    redirect_target.socket.address.getPort(),
                });
                try peer.reply(writer, "307 Temporary Redirect", header, "");
                // The caller must finish immediately even though the redirect target never replies.
                try read_until(progress, "final ");
                try expect_no_input(redirect_target.socket.handle);
                return null;
            }
            try peer.respond(writer, .POST, "/operations", peer.request_body[0..peer.request_length], false);
            try peer.poll(reader, writer, true);
            try peer.command(reader, writer, .check_seats);
            if (case == .expired_after_preflight) return null;
            if (case == .idle or case == .blocked_refresh) {
                try wait_for_refresh(progress);
                return try interrupt(child, io);
            }

            try peer.command(reader, writer, .get_event);
            try peer.command(reader, writer, .check_seats);
            try peer.read_post(reader, .reserve_seats);
            if (case == .stalled_post) return try interrupt(child, io);
            if (case == .visit) {
                try peer.recover_reserve(reader, writer);
                try peer.command(reader, writer, .confirm_seats);
                try testing.expectEqual(@as(u32, 4), peer.backend.inventory(peer.now)[0][0]);
                return null;
            }
            try peer.respond(writer, .POST, "/operations", peer.request_body[0..peer.request_length], false);
            if (case == .unauthorized) {
                try peer.read_poll(reader);
                try peer.reply(writer, "401 Unauthorized", "", "");
                return null;
            }
            if (case == .active_drain) {
                try peer.read_poll(reader);
                _ = try interrupt(child, io);
                try peer.send_poll(writer, false);
                try read_until(progress, "drain phase=drain");
                try peer.read_poll(reader);
                return try interrupt(child, io);
            }

            unreachable;
        }

        fn recover_reserve(peer: *HttpsPeer, reader: *Io.Reader, writer: Io.File) !void {
            // Apply the original Reserve before reporting an ambiguous reply.
            const original = peer.request_body[0..peer.request_length];
            const original_reply = try peer.operation_reply(.POST, "/operations", original, false);
            try testing.expectEqual(@as(u16, 200), original_reply.outcome.status);
            try peer.reply(writer, "503 Service Unavailable", "", "");
            for (0..2) |_| {
                try peer.read_poll(reader);
                try peer.reply(writer, "404 Not Found", "", "");
            }
            try testing.expectEqualStrings("POST /operations HTTP/1.1", try read_line(reader));
            const length = try peer.headers(reader, true);
            try testing.expectEqual(original.len, length);
            var replay: [1024]u8 = undefined;
            try reader.readSliceAll(replay[0..length]);
            try testing.expectEqualStrings(original, replay[0..length]);
            try peer.respond(writer, .POST, "/operations", replay[0..length], false);
        }

        fn command(peer: *HttpsPeer, reader: *Io.Reader, writer: Io.File, expected: std.meta.Tag(seat.Command)) !void {
            try peer.read_post(reader, expected);
            try peer.respond(writer, .POST, "/operations", peer.request_body[0..peer.request_length], false);
            try peer.poll(reader, writer, true);
        }

        fn read_post(peer: *HttpsPeer, reader: *Io.Reader, expected: std.meta.Tag(seat.Command)) !void {
            try testing.expectEqualStrings("POST /operations HTTP/1.1", try read_line(reader));
            peer.request_length = try peer.headers(reader, true);
            try reader.readSliceAll(peer.request_body[0..peer.request_length]);
            var scratch: std.heap.ArenaAllocator = .init(peer.fixture.allocator);
            defer scratch.deinit();
            const input = try operation.parseInputJSON(scratch.allocator(), peer.request_body[0..peer.request_length], .{
                .tenant = owner,
                .now = 0,
            });
            try testing.expectEqualStrings("SeatReservation", input.name);
            const command_body = try seat.command_from_value(scratch.allocator(), &input.body.?);
            try testing.expectEqual(expected, std.meta.activeTag(command_body));
            try testing.expectEqual(@as(u4, 4), @as(u4, @truncate(input.id >> 76)));
            try testing.expectEqual(@as(u2, 2), @as(u2, @truncate(input.id >> 62)));
            try testing.expect(input.id != peer.latest_uuid);
            if (peer.first_uuid == 0) peer.first_uuid = input.id;
            peer.latest_uuid = input.id;
            switch (command_body) {
                .get_event, .check_seats => |id| try testing.expectEqual(@as(u128, 1), id),
                .reserve_seats => |reserve| {
                    try testing.expectEqual(@as(u128, 1), reserve.event_id);
                    try testing.expectEqualStrings("general", reserve.class.slice());
                    try testing.expectEqual(@as(u32, 1), reserve.quantity);
                    peer.reserve_uuid = input.id;
                },
                .confirm_seats => |confirm| {
                    try testing.expectEqual(@as(u128, 1), confirm.event_id);
                    try testing.expectEqual(peer.reserve_uuid, confirm.reservation_id);
                },
                else => unreachable,
            }
        }

        fn poll(peer: *HttpsPeer, reader: *Io.Reader, writer: Io.File, terminal: bool) !void {
            try peer.read_poll(reader);
            try peer.send_poll(writer, terminal);
        }

        fn read_poll(peer: *HttpsPeer, reader: *Io.Reader) !void {
            var uuid: [operation.uuid_string_size]u8 = undefined;
            var line: [64]u8 = undefined;
            const expected = try std.fmt.bufPrint(&line, "GET /operations/{s} HTTP/1.1", .{
                operation.uuidToString(peer.latest_uuid, &uuid),
            });
            try testing.expectEqualStrings(expected, try read_line(reader));
            try testing.expectEqual(@as(usize, 0), try peer.headers(reader, false));
        }

        fn send_poll(peer: *HttpsPeer, writer: Io.File, terminal: bool) !void {
            var uuid: [operation.uuid_string_size]u8 = undefined;
            var path: [64]u8 = undefined;
            const query_path = try std.fmt.bufPrint(&path, "/operations/{s}", .{
                operation.uuidToString(peer.latest_uuid, &uuid),
            });
            try peer.respond(writer, .GET, query_path, "", terminal);
        }

        fn headers(peer: *const HttpsPeer, reader: *Io.Reader, posting: bool) !usize {
            var authorized = false;
            var pinned = false;
            var json_body = false;
            var length: ?usize = null;
            for (0..20) |_| {
                const line = try read_line(reader);
                if (line.len == 0) {
                    try testing.expect(authorized);
                    try testing.expect(pinned);
                    try testing.expect(json_body);
                    try testing.expectEqual(posting, length != null);
                    return length orelse 0;
                }
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadHeader;
                const name = line[0..colon];
                const value = std.mem.trimStart(u8, line[colon + 1 ..], " ");
                if (std.ascii.eqlIgnoreCase(name, "authorization")) {
                    try testing.expect(!authorized);
                    try testing.expect(std.mem.startsWith(u8, value, "Bearer "));
                    try testing.expectEqualStrings(peer.fixture.token, value["Bearer ".len..]);
                    authorized = true;
                }
                if (std.ascii.eqlIgnoreCase(name, "host")) {
                    try testing.expect(!pinned);
                    try testing.expectEqualStrings(peer.authority, value);
                    pinned = true;
                }
                if (std.ascii.eqlIgnoreCase(name, "content-type")) {
                    try testing.expect(!json_body);
                    try testing.expectEqualStrings("application/json", value);
                    json_body = true;
                }
                if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                    try testing.expect(length == null);
                    length = try std.fmt.parseInt(usize, value, 10);
                    try testing.expect(length.? > 0 and length.? <= peer.request_body.len);
                }
            }
            return error.TooManyHeaders;
        }

        fn operation_reply(peer: *HttpsPeer, method: @FieldType(http.Attempt, "method"), path: []const u8, body: []const u8, terminal: bool) !http.ProvidedReply {
            peer.now += @intFromBool(terminal or method == .POST);
            const provider = peer.backend.reply_provider();
            return provider.provide(provider.context, &.{
                .attempt = .{ .method = method, .url = path, .body = body },
                .response = &peer.response_body,
            }, peer.now);
        }

        fn respond(peer: *HttpsPeer, writer: Io.File, method: @FieldType(http.Attempt, "method"), path: []const u8, body: []const u8, terminal: bool) !void {
            const reply_body = try peer.operation_reply(method, path, body, terminal);
            try testing.expectEqual(@as(u16, 200), reply_body.outcome.status);
            try peer.reply(writer, "200 OK", "Content-Type: application/json\r\n", peer.response_body[0..reply_body.length]);
        }

        fn reply(peer: *const HttpsPeer, writer: Io.File, status: []const u8, headers_text: []const u8, body: []const u8) !void {
            var buffer: [4608]u8 = undefined;
            const message = try std.fmt.bufPrint(&buffer, "HTTP/1.1 {s}\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{
                status, headers_text, body.len, body,
            });
            try writer.writeStreamingAll(peer.fixture.io, message);
        }

        fn verify_files(peer: *HttpsPeer) !void {
            const fixture = peer.fixture;
            const io = fixture.io;
            const allocator = peer.arena.allocator();
            const parent = try Io.Dir.cwd().openDir(io, fixture.path, .{ .iterate = true });
            defer parent.close(io);
            var entries = parent.iterate();
            const entry = (try entries.next(io)) orelse return error.MissingRunDirectory;
            const dir = try parent.openDir(io, entry.name, .{});
            defer dir.close(io);
            try testing.expect(try entries.next(io) == null);
            const settings = try dir.readFileAlloc(io, "settings.json", allocator, .limited(64 * 1024));
            const recovery = try dir.readFileAlloc(io, "recovery.jsonl", allocator, .limited(16 * 1024));
            const log = try dir.readFileAlloc(io, "run.log", allocator, .limited(64 * 1024));
            try testing.expect(std.mem.indexOf(u8, log, "preparation status=started") != null);
            const final_count: usize = if (fixture.case == .blocked_refresh) 0 else 1;
            try testing.expectEqual(final_count, std.mem.count(u8, log, "final status="));
            for ([_][]const u8{ settings, recovery, log }) |bytes| {
                try testing.expect(std.mem.indexOf(u8, bytes, fixture.token) == null);
                try testing.expect(std.mem.indexOf(u8, bytes, peer.authority) == null);
            }
            const effective = try parse_json(allocator, settings);
            try testing.expectEqualStrings("live", effective.object.get("mode").?.string);
            const inventory = effective.object.get("starting_inventory").?.array.items;
            if (fixture.case == .redirect) {
                try testing.expectEqual(@as(usize, 0), inventory.len);
            } else {
                try testing.expectEqual(@as(usize, 1), inventory.len);
                const observed = inventory[0].object.get("observed_at_unix").?.integer;
                try testing.expect(@abs(observed - Io.Clock.real.now(io).toSeconds()) < 30);
            }

            switch (fixture.case) {
                .unauthorized, .stalled_post, .active_drain, .redirect => {
                    var lines = std.mem.splitScalar(u8, recovery, '\n');
                    const record = try parse_json(allocator, lines.next().?);
                    try testing.expectEqualStrings("", lines.next().?);
                    try testing.expect(lines.next() == null);
                    const encoded = record.object.get("original_input_base64").?.string;
                    const decoder = std.base64.standard.Decoder;
                    const bytes = try allocator.alloc(u8, try decoder.calcSizeForSlice(encoded));
                    try decoder.decode(bytes, encoded);
                    try testing.expectEqualStrings(peer.request_body[0..peer.request_length], bytes);
                    try testing.expectEqualStrings(owner, record.object.get("tenant").?.string);
                    try testing.expectEqualStrings("live-owner", record.object.get("credential_ref").?.string);
                    if (fixture.case == .unauthorized) {
                        try testing.expectEqualStrings("authentication_failed", record.object.get("reason").?.string);
                    }
                },
                else => try testing.expectEqualStrings("", recovery),
            }
        }
    };

    fn parse_json(allocator: Allocator, bytes: []const u8) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always });
    }

    fn read_line(reader: *Io.Reader) ![]const u8 {
        const line = try reader.takeDelimiter('\n') orelse return error.MissingRequest;
        if (!std.mem.endsWith(u8, line, "\r")) return error.BadHttpLine;
        return line[0 .. line.len - 1];
    }

    fn read_until(reader: *Io.Reader, marker: []const u8) !void {
        for (0..100) |_| {
            const line = try reader.takeDelimiter('\n') orelse return error.MissingProgress;
            if (std.mem.startsWith(u8, line, marker)) return;
        }
        return error.MissingProgress;
    }

    fn wait_for_refresh(reader: *Io.Reader) !void {
        var active = false;
        var refreshing = false;
        for (0..100) |_| {
            const line = try reader.takeDelimiter('\n') orelse return error.MissingProgress;
            active = active or std.mem.startsWith(u8, line, "phase phase=active");
            refreshing = refreshing or std.mem.eql(u8, line, "fixture refresh waiting");
            if (active and refreshing) return;
        }
        return error.MissingProgress;
    }

    fn run_client(init: std.process.Init, case: Case, authority: []const u8, path: []const u8) !u8 {
        const signal = try cli.SignalHandler.install();
        defer signal.restore();
        var runtime: Io.Threaded = .init(init.gpa, .{});
        defer runtime.deinit();
        var out_buffer: [1024]u8 = undefined;
        var err_buffer: [256]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(init.io, &out_buffer);
        var stderr = Io.File.stderr().writerStreaming(init.io, &err_buffer);
        FixtureNetwork.case = case;
        const phase = switch (case) {
            .idle, .blocked_refresh => "30s,0,10,20,50,100",
            .visit => "3s,1,10,20,50,100",
            else => "30s,1,10,20,50,100",
        };
        FixtureClock.io = init.io;
        FixtureClock.expires_on_read = switch (case) {
            .expired_after_prepare => 3,
            .expired_after_preflight => 4,
            else => null,
        };
        var vtable = init.io.vtable.*;
        vtable.now = FixtureClock.now;
        const cli_io: Io = .{ .userdata = init.io.userdata, .vtable = &vtable };
        return cli.exit_status(cli.run_with_options(cli_io, init.gpa, &.{
            "live",               "--api-url",                                                                    authority,         "--event-id",                                                     event_uuid,          "--output-dir",        path,
            "--warm-connections", if (case == .visit or case == .preparation or case == .untrusted) "1" else "0", "--dns-refresh",   if (case == .blocked_refresh or case == .idle) "200ms" else "0s", "--connect-timeout", "30s",                 "--attempt-timeout",
            "30s",                "--entry-weights",                                                              "0,1",             "--browse-delay",                                                 "0ns",               "--available-weights", "1,0,0",
            "--reserved-weights", "1,0,0",                                                                        "--confirm-delay", "0ns",                                                            "--idle-delay",      "30s",                 "--poll-interval",
            "100ms",              "--phase",                                                                      phase,             "--drain",                                                        "500ms",             "--backoff-initial",   "20ms",
            "--warmup-phase",     "100ms,0,10,20,50,100",                                                         "--max-attempts",  if (case == .visit) "14" else "1000",                             "--recovery-grace",  "20ms",
        }, .{ .stdout = &stdout.interface, .stderr = &stderr.interface }, .{
            .environ = init.minimal.environ,
            .live_runtime = &runtime,
            .configure_live_backend = FixtureNetwork.configure,
            .interrupt = cli.SignalHandler.level,
            .on_drain_budget = cli.SignalHandler.set_drain_budget,
        }), &stderr.interface);
    }

    const FixtureClock = struct {
        var io: Io = undefined;
        var expires_on_read: ?u32 = null;
        var utc_reads: u32 = 0;

        fn now(_: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            if (clock == .real) {
                // The first two reads validate inputs and timestamp settings.
                // Move only the CLI clock. TLS still verifies at real UTC.
                utc_reads += 1;
                if (utc_reads == expires_on_read) {
                    return (paseto.parse_expiration(expiry_text) catch unreachable).deadline;
                }
            }
            return clock.now(io);
        }
    };

    const FixtureNetwork = struct {
        var case: Case = undefined;
        var original: *const Io.VTable = undefined;
        var vtable: Io.VTable = undefined;
        var lookups: std.atomic.Value(u32) = .init(0);

        fn configure(backend: *http.Backend) !void {
            const client = &backend.live.?.client;
            if (case != .untrusted) try client.ca_bundle.addCertsFromFilePath(
                client.allocator,
                client.io,
                client.now.?,
                Io.Dir.cwd(),
                "cert.pem",
            );
            original = client.io.vtable;
            vtable = original.*;
            vtable.netLookup = lookup;
            client.io.vtable = &vtable;
        }

        fn lookup(
            userdata: ?*anyopaque,
            host: Io.net.HostName,
            queue: *Io.Queue(Io.net.HostName.LookupResult),
            options: Io.net.HostName.LookupOptions,
        ) Io.net.HostName.LookupError!void {
            const io: Io = .{ .userdata = userdata, .vtable = original };
            defer queue.close(io);
            const fixture_host = std.mem.eql(u8, host.bytes, "api.test");
            if (!fixture_host and !std.mem.eql(u8, host.bytes, "127.0.0.1")) {
                return error.NameServerFailure;
            }
            if (fixture_host and (case == .blocked_refresh or case == .idle) and
                lookups.fetchAdd(1, .monotonic) != 0)
            {
                const stdout = Io.File.stdout();
                stdout.writeStreamingAll(io, "fixture refresh waiting\n") catch unreachable;
                if (case == .idle) {
                    defer {
                        const protection = io.swapCancelProtection(.blocked);
                        defer _ = io.swapCancelProtection(protection);
                        stdout.writeStreamingAll(io, "fixture refresh joined\n") catch unreachable;
                    }
                    try io.sleep(.fromSeconds(30), .awake);
                    return error.NameServerFailure;
                }
                // Model a system resolver call that the Threaded runtime cannot cancel.
                var duration: std.posix.timespec = .{ .sec = 30, .nsec = 0 };
                for (0..16) |_| {
                    var remaining: std.posix.timespec = undefined;
                    if (std.c.nanosleep(&duration, &remaining) == 0) break;
                    duration = remaining;
                }
                return error.NameServerFailure;
            }
            queue.putOne(io, .{ .address = .{ .ip4 = .loopback(options.port) } }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Closed => unreachable,
            };
        }
    };
};
