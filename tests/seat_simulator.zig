const std = @import("std");
const http = @import("load_http");
const seat = @import("seat_reservation");
const simulator = @import("seat_simulator");
const Visit = simulator.Visit;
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
