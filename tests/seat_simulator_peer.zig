const std = @import("std");
const http = @import("load_http");
const operation = @import("operation");
const seat = @import("seat_reservation");
const simulator = @import("seat_simulator");
const Visit = simulator.Visit;
const Peer = simulator.VirtualOperations;
const testing = std.testing;
const ns_per_s = std.time.ns_per_s;

const url = "https://example.test/operations";
const tenant = "tenant-a";
const epoch = 1_700_000_000;
const event_id = 100;
const general = seat.Tag.init("general") catch unreachable;
const premium = seat.Tag.init("premium") catch unreachable;
const event = seat.Event{
    .tenant = tenant,
    .event_id = event_id,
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
        .submission_url = url,
        .tenant = tenant,
        .events = &.{event},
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
            .submission_url = url,
            .tenant = tenant,
            .credential_ref = "scripted-owner",
            .preferences = .{
                .events = &.{.{ .event_id = event_id }},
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
    const Driver = struct {
        visits: *[2]Visit,

        pub fn step(self: *@This(), signal: *const http.Scheduler.Event) !http.Scheduler.Action {
            return self.visits[signal.id].step(signal);
        }
    };
    var driver: Driver = .{ .visits = &visits };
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
        fixture.* = event;
        fixture.event_id = id;
        if (large) fixture.description = &escaped_description;
    }
    events[0].ledger = 3;
    events[0].state = .creating;
    events[1].ledger = 2;
    events[1].state = .failed;

    var peer = try Peer.init(testing.allocator, &.{
        .submission_url = url,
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
        .attempt = .{ .method = .POST, .url = url, .body = request },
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
        .attempt = .{ .method = .GET, .url = url ++ "/" ++ id },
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
    try response.exchange(backend, &.{ .method = .POST, .url = url, .body = writer.buffered() });
    return response;
}

fn get(backend: *http.Backend, id: u128) !Response {
    var path: [url.len + 1 + operation.uuid_string_size]u8 = undefined;
    @memcpy(path[0 .. url.len + 1], url ++ "/");
    _ = operation.uuidToString(id, path[url.len + 1 ..]);
    var response: Response = .{};
    try response.exchange(backend, &.{ .method = .GET, .url = &path });
    return response;
}

fn expect_availability(
    arena: std.mem.Allocator,
    response: *const Response,
    general_available: u32,
    premium_available: u32,
) !void {
    const view = try response.view(arena);
    const payload = &view.state.completed.success;
    const balances = payload.object.get("classes").?.object;
    const general_balance = balances.get("general").?.object;
    const premium_balance = balances.get("premium").?.object;
    try testing.expectEqual(1, general_balance.get("total").?.integer);
    try testing.expectEqual(4, premium_balance.get("total").?.integer);
    try testing.expectEqual(general_available, general_balance.get("available").?.integer);
    try testing.expectEqual(premium_available, premium_balance.get("available").?.integer);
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
        .submission_url = url,
        .tenant = tenant,
        .events = &.{event},
        .epoch_seconds = epoch,
        .operation_count_max = 16,
    });
    defer peer.deinit();
    var backend = try http.Backend.scripted_provider(allocator, 2, peer.reply_provider());
    defer {
        backend.close();
        backend.deinit();
    }

    const check: seat.Command = .{ .check_seats = event_id };
    const initial = try post(&backend, 1, check);
    try expect_availability(arena, &initial, 1, 4);

    const reserve_premium: seat.Command = .{
        .reserve_seats = .{ .event_id = event_id, .class = premium, .quantity = 3 },
    };
    const held = try post(&backend, 2, reserve_premium);
    const held_view = try held.view(arena);
    const held_payload = held_view.state.completed.success.object;
    try testing.expectEqual(3, held_payload.get("quantity").?.integer);
    const reservation_id = try seat.canonical_uuid(held_payload.get("reservation_id").?.string);
    const blocked = try post(&backend, 3, reserve_premium);
    try expect_failure(arena, &blocked, .insufficient_seats);

    const held_general = try post(&backend, 4, .{ .reserve_seats = .{
        .event_id = event_id,
        .class = general,
        .quantity = 1,
    } });
    const general_view = try held_general.view(arena);
    const general_reservation = general_view.state.completed.success.object.get("reservation_id").?;
    const confirm_general: seat.Command = .{ .confirm_seats = .{
        .event_id = event_id,
        .reservation_id = try seat.canonical_uuid(general_reservation.string),
    } };

    try testing.expect(try backend.next(ns_per_s) == null);
    const replay = try post(&backend, 2, reserve_premium);
    try testing.expectEqualStrings(held.body(), replay.body());
    const conflict = try post(&backend, 2, .{ .reserve_seats = .{
        .event_id = event_id,
        .class = premium,
        .quantity = 1,
    } });
    try testing.expectEqual(409, conflict.completion.outcome.status);

    const deadline = event.timeout_seconds * ns_per_s;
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
        .event_id = event_id,
        .reservation_id = reservation_id,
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
    const retry_blocked = try post(&backend, 3, reserve_premium);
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
        .submission_url = url,
        .tenant = tenant,
        .events = &.{event},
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
    const first = try post(&backend, 1, .{ .get_event = event_id });
    try testing.expectEqual(2, first.completion.dispatched);
    try testing.expectEqual(4, first.completion.finished);
    const submitted = try first.view(arena);
    const body = try seat.parse_value(
        arena,
        "{\"command\":\"get_event\",\"event_id\":\"00000000-0000-0000-0000-000000000064\"}",
        operation.body_size_max,
    );
    try testing.expectEqual(try operation.operationHash(tenant, "SeatReservation", &body), submitted.hash.?);
    try testing.expectEqual(.submitted, operation.stateTag(&submitted.state));
    try testing.expectEqual(epoch, submitted.last_updated.?);
    try testing.expectEqual(epoch + operation.ttl_seconds, submitted.expires_at.?);
    try testing.expect(submitted.body == null);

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
    try testing.expectEqual(submitted.hash, completed.hash);
    try testing.expectEqual(event_id, try seat.validate_get_event_payload(&completed.state.completed.success));

    const replay = try post(&backend, 1, .{ .get_event = event_id });
    try testing.expectEqualStrings(last.body(), replay.body());
}

test "accepted Reserve survives a lost response and replay at the Operation limit" {
    const allocator = testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var peer = try Peer.init(allocator, &.{
        .submission_url = url,
        .tenant = tenant,
        .events = &.{event},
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
        .url = url,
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

    const balance = try post(&backend, 2, .{ .check_seats = event_id });
    try expect_availability(arena, &balance, 1, 2);
    try testing.expectError(error.VirtualOperationLimit, post(&backend, 3, .{ .get_event = event_id }));
    const queried = try get(&backend, 1);
    const view = try queried.view(arena);
    try testing.expectEqual(2, view.state.completed.success.object.get("quantity").?.integer);
    // The shared Operation hash preserves the order of the Body's JSON keys.
    const reordered = try post(&backend, 1, .{ .reserve_seats = .{
        .event_id = event_id,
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
        .submission_url = url,
        .tenant = tenant,
        .events = &.{event},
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
        .event_id = event_id,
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
        .submission_url = url,
        .tenant = tenant,
        .events = &.{event},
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
        .submission_url = url,
        .headers = &.{.{ .name = "Authorization", .value = "Bearer fixture" }},
        .tenant = tenant,
        .credential_ref = "scripted-owner",
        .preferences = .{
            .events = &.{.{ .event_id = event_id }},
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
    var url_buffer: [url.len + 1 + operation.uuid_string_size]u8 = undefined;
    const query_url = try std.fmt.bufPrint(&url_buffer, "{s}/{s}", .{
        url, operation.uuidToString(trace.uuid, &uuid_buffer),
    });
    var before: [1024]u8 = undefined;
    var after: [1024]u8 = undefined;
    const attempt: http.Attempt = .{ .method = .GET, .url = query_url };
    const expiry = trace.first_dispatch + event.timeout_seconds * ns_per_s;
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
    const first: http.Request = .{ .attempt = .{ .method = .GET, .url = url }, .response = &a };
    const second: http.Request = .{ .attempt = .{ .method = .GET, .url = url }, .response = &b };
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
