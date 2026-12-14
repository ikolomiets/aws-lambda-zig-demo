const std = @import("std");
const http = @import("load_http");
const seat = @import("seat_reservation");
const simulator = @import("seat_simulator");
const Visit = simulator.Visit;
const testing = std.testing;

const url = "https://example.test/operations";
const headers: []const std.http.Header = &.{
    .{ .name = "Authorization", .value = "Bearer test" },
    .{ .name = "Content-Type", .value = "application/json" },
};
const event_id = "20000000-0000-4000-8000-000000000001";
const allowed_events = [_]simulator.Preferences.EventWeight{.{
    .event_id = seat.canonical_uuid(event_id) catch unreachable,
}};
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
    contentions: u32,
    switches: u32,
    dispatch_times: [8]http.Time,
    poll_waits: u32,
    shutdowns: u32,
};

const Driver = struct {
    visit: *Visit,
    scheduler: *const http.Scheduler,
    dispatch_times: [8]http.Time = @splat(0),
    attempts: usize = 0,
    poll_waits: u32 = 0,
    shutdowns: u32 = 0,
    dispositions: u32 = 0,

    pub fn step(self: *Driver, event: *const http.Scheduler.Event) !http.Scheduler.Action {
        // The only HTTP slot is available both on collection and at the poll timer.
        try testing.expectEqual(0, self.scheduler.stats.in_flight);
        if (event.kind == .completion) {
            try testing.expect(self.attempts < self.dispatch_times.len);
            self.dispatch_times[self.attempts] = event.kind.completion.result.dispatched;
            self.attempts += 1;
        }
        if (event.kind == .shutdown) self.shutdowns += 1;

        const prior = self.visit.outcome;
        const action = try self.visit.step(event);
        if (prior) |outcome| {
            try testing.expectEqual(@as(?Visit.Outcome, outcome), self.visit.outcome);
        } else if (self.visit.outcome != null) {
            self.dispositions += 1;
        }
        if (action == .wake_at and self.visit.pending != null) {
            try testing.expect(action.wake_at > event.now);
            self.poll_waits += 1;
        }
        return action;
    }
};

fn run(script: []const http.Reply, duration_ns: u64) !Observation {
    return run_with_preferences(script, duration_ns, .{
        .events = &allowed_events,
        .entry_weights = .{ 0, 1 },
        .parties = &.{.{ .quantity = 2, .weight = 1 }},
        .class_switches_max = 0,
    });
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
    const allocator = testing.allocator;
    var uuid_bytes: UuidBytes = .{};
    var visit = try Visit.init(allocator, &.{
        .seed = 42,
        .epoch_seconds = 1_700_000_000,
        .uuid_random = .init(&uuid_bytes, UuidBytes.fill),
        .submission_url = url,
        .headers = headers,
        .tenant = "tenant-a",
        .preferences = preferences,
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
            .routes = &.{ budget, budget },
        }},
    });
    defer scheduler.deinit();
    var driver: Driver = .{ .visit = &visit, .scheduler = &scheduler };
    try scheduler.run(&driver);
    try testing.expectEqual(0, backend.script.len);
    try testing.expectEqual(script.len, driver.attempts);
    try testing.expectEqual(1, scheduler.stats.arrivals);
    try testing.expectEqual(1, scheduler.stats.peak_in_flight);
    try testing.expectEqual(1, driver.dispositions);
    try testing.expect(visit.pending == null);
    try testing.expectEqual(visit.operations_finished, uuid_bytes.next - 1);
    return .{
        .outcome = visit.outcome.?,
        .reservation = if (visit.command == .confirm_seats)
            visit.command.confirm_seats.reservation_id
        else
            null,
        .operations = visit.operations_finished,
        .contentions = visit.contentions,
        .switches = visit.class_switches,
        .dispatch_times = driver.dispatch_times,
        .poll_waits = driver.poll_waits,
        .shutdowns = driver.shutdowns,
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

test "a final completion at shutdown records one confirmation" {
    const observed = try run(&immediate, 4);
    try testing.expectEqual(try seat.canonical_uuid(confirmation_id), observed.outcome.confirmed);
    try testing.expectEqual(4, observed.operations);
    try testing.expectEqual(1, observed.shutdowns);
}

test "a completion at shutdown starts no further purchase" {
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
