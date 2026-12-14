//! One eventgoer's scripted Seat Reservation visit.
const std = @import("std");
const http = @import("load_http");
const PendingOperation = @import("load_operation").PendingOperation;
const operation = @import("operation");
const seat = @import("seat_reservation");
const assert = std.debug.assert;
const Scheduler = http.Scheduler;

pub const VirtualOperations = @import("seat_simulator_peer.zig").VirtualOperations;

pub const Preferences = struct {
    events: []const EventWeight,
    classes: std.StringHashMapUnmanaged(u64) = .empty,
    parties: []const PartyWeight = &.{.{ .quantity = 1, .weight = 1 }},
    entry_weights: [2]u64 = .{ 40, 60 },
    class_switches_max: u32 = 1,

    pub const party_count_max = 100;
    pub const class_count_max = seat.events_count_max * seat.class_count_max;
    pub const EventWeight = struct { event_id: u128, weight: u64 = 1 };
    pub const PartyWeight = struct { quantity: u32, weight: u64 };

    fn validate(preferences: *const Preferences) !void {
        if (preferences.events.len > seat.events_count_max) return error.TooManyEvents;
        if (preferences.classes.count() > class_count_max) return error.TooManyClassWeights;
        if (preferences.parties.len > party_count_max) return error.TooManyPartyWeights;
        if (preferences.class_switches_max >= seat.class_count_max) return error.InvalidClassSwitches;
        if (try weight_add(preferences.entry_weights[0], preferences.entry_weights[1]) == 0) {
            return error.ZeroWeightSum;
        }

        var event_total: u64 = 0;
        for (preferences.events, 0..) |*event, index| {
            for (preferences.events[0..index]) |*previous| {
                if (event.event_id == previous.event_id) return error.DuplicateEvent;
            }
            event_total = try weight_add(event_total, event.weight);
        }
        var class_total: u64 = 0;
        var classes = preferences.classes.iterator();
        while (classes.next()) |class| {
            _ = try seat.Tag.init(class.key_ptr.*);
            class_total = try weight_add(class_total, class.value_ptr.*);
        }
        var party_total: u64 = 0;
        for (preferences.parties, 0..) |party, index| {
            if (party.quantity == 0) return error.InvalidPartySize;
            for (preferences.parties[0..index]) |previous| {
                if (party.quantity == previous.quantity) return error.DuplicatePartyWeight;
            }
            party_total = try weight_add(party_total, party.weight);
        }
        if (event_total == 0 or party_total == 0) return error.ZeroWeightSum;
        if (preferences.classes.count() > 0 and class_total == 0) return error.ZeroWeightSum;
    }
};

fn weight_add(total: u64, weight: u64) !u64 {
    return std.math.add(u64, total, weight) catch error.WeightSumOverflow;
}

pub const Visit = struct {
    options: Options,
    arena: std.heap.ArenaAllocator,
    streams: http.Streams,
    phase: enum { ready, awaiting_result, finished } = .ready,
    entry: enum { list, direct },
    command: seat.Command,
    pending: ?PendingOperation = null,
    event_id: ?u128 = null,
    quantity: ?u32 = null,
    classes: [seat.class_count_max]ObservedClass = undefined,
    class_count: usize = 0,
    class_index: ?usize = null,
    class_switches: u32 = 0,
    contentions: u32 = 0,
    operations_finished: u32 = 0,
    outcome: ?Outcome = null,

    const ObservedClass = struct {
        tag: seat.Tag,
        total: u32,
        available: u32 = 0,
        tried: bool = false,
    };

    pub const Options = struct {
        id: usize = 0,
        number: u32 = 1,
        seed: u64,
        user_id_offset: u64 = 0,
        /// Unix time at the scheduler's time zero.
        epoch_seconds: operation.UnixSeconds,
        /// Borrow the UUID generator's backing state for the visit.
        uuid_random: std.Random,
        /// Borrow the URL, headers and tenant, including their bytes, for the visit.
        submission_url: []const u8,
        headers: []const std.http.Header = &.{},
        tenant: []const u8,
        /// Borrow the preference slices and class map for the visit.
        preferences: Preferences,
        policy: PendingOperation.Policy,
    };

    pub const Outcome = union(enum) {
        confirmed: u128,
        event_unavailable,
        event_not_ready,
        outside_sale_window,
        class_unavailable,
        insufficient_seats,
        invalid_result: anyerror,
        operation_failed: seat.FailureCode,
        operation_stopped: PendingOperation.Stop,
        shutdown,
    };

    pub fn init(allocator: std.mem.Allocator, options: *const Options) !Visit {
        assert(options.number > 0);
        if (options.policy.recovery != null) return error.InvalidVisitPolicy;
        if (options.epoch_seconds < 0 or options.epoch_seconds > seat.timestamp_max) {
            return error.InvalidVirtualEpoch;
        }
        try options.preferences.validate();
        const user_id = try std.math.add(u64, options.user_id_offset, @intCast(options.id));
        var visit: Visit = .{
            .options = options.*,
            .arena = .init(allocator),
            .streams = .init(options.seed, user_id),
            .entry = .list,
            .command = .get_events,
        };
        if (visit.choose(&options.preferences.entry_weights).? == 1) {
            visit.entry = .direct;
            const event_id = visit.choose_event(null, 0).?;
            visit.open_event(event_id);
        }
        return visit;
    }

    pub fn operation_count_max(class_switches_max: u32) u32 {
        assert(class_switches_max < seat.class_count_max);
        return 5 + 2 * class_switches_max;
    }

    pub fn selected_class(self: *const Visit) ?[]const u8 {
        const index = self.class_index orelse return null;
        assert(index < self.class_count);
        return self.classes[index].tag.slice();
    }

    /// If the run aborts, the scheduler drains any borrowed request bytes before returning.
    pub fn deinit(self: *Visit) void {
        if (self.pending) |*pending| pending.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn step(self: *Visit, event: *const Scheduler.Event) !Scheduler.Action {
        assert(event.id == self.options.id);
        defer _ = self.arena.reset(.free_all);
        switch (self.phase) {
            .finished => {
                assert(self.outcome != null);
                assert(event.kind == .shutdown);
                return .stop;
            },
            .ready => {
                assert(self.pending == null);
                if (event.kind == .shutdown) return self.finish(.shutdown);
                assert(event.kind == .arrival or event.kind == .timer);
                self.pending = try self.start_operation(event.now);
                self.phase = .awaiting_result;
            },
            .awaiting_result => assert(self.pending != null),
        }
        const decision = try self.pending.?.advance(
            self.arena.allocator(),
            event,
            self.streams.jitter.random(),
        );
        if (decision == .action) return decision.action;

        // Completion, queue expiry and shutdown return the attempt bytes before this callback.
        self.pending.?.deinit();
        self.pending = null;
        self.operations_finished += 1;
        const operations_max = operation_count_max(self.options.preferences.class_switches_max);
        assert(self.operations_finished <= operations_max);
        switch (decision) {
            .action => unreachable,
            .stopped => |stopped| return self.finish(.{ .operation_stopped = stopped }),
            .result => |*result| {
                const outcome = self.accept_result(result, event.now) catch |err|
                    return self.finish(.{ .invalid_result = err });
                if (outcome) |terminal| return self.finish(terminal);
            },
        }

        // Start the next Operation on a timer so a completion at shutdown cannot start a purchase.
        self.phase = .ready;
        return .{ .wake_at = event.now };
    }

    fn start_operation(self: *Visit, now: http.Time) !PendingOperation {
        assert(self.pending == null);
        var bytes: [16]u8 = undefined;
        self.options.uuid_random.bytes(&bytes);
        bytes[6] = (bytes[6] & 0x0f) | 0x40;
        bytes[8] = (bytes[8] & 0x3f) | 0x80;
        var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
        const uuid = operation.uuidToString(std.mem.readInt(u128, &bytes, .big), &uuid_buffer);
        const request = try std.json.Stringify.valueAlloc(self.arena.allocator(), .{
            .id = uuid,
            .name = "SeatReservation",
            .body = self.command,
        }, .{});
        return PendingOperation.init(self.arena.child_allocator, &.{
            .submission_url = self.options.submission_url,
            .headers = self.options.headers,
            .tenant = self.options.tenant,
            .request = request,
            .started_at = now,
            .policy = self.options.policy,
        });
    }

    fn accept_result(self: *Visit, result: *const operation.Completion, now: http.Time) !?Outcome {
        if (result.* == .failure) {
            try seat.validate_completion(result);
            const code = result.failure.object.get("code").?.string;
            const failure = std.meta.stringToEnum(seat.FailureCode, code).?;
            if (self.command == .reserve_seats and failure == .insufficient_seats) {
                return self.switch_class(self.command.reserve_seats.event_id);
            }
            return .{ .operation_failed = failure };
        }
        assert(now >= 0);
        const now_seconds = self.options.epoch_seconds + @divFloor(now, std.time.ns_per_s);
        const payload = &result.success;
        switch (self.command) {
            .get_events => {
                try seat.validate_get_events_payload(payload);
                const entries = payload.object.get("events").?.array.items;
                const event_id = self.choose_event(entries, now_seconds) orelse
                    return .event_unavailable;
                self.open_event(event_id);
            },
            .get_event => |event_id| return self.accept_event_details(payload, event_id, now_seconds),
            .check_seats => |event_id| {
                try self.observe_availability(result, event_id);
                const class = &self.classes[self.class_index.?];
                if (class.available < self.quantity.?) return self.switch_class(event_id);
                self.command = .{ .reserve_seats = .{
                    .event_id = event_id,
                    .class = class.tag,
                    .quantity = self.quantity.?,
                } };
            },
            .reserve_seats => |*reserve| {
                try seat.exact_fields(payload, &.{
                    "event_id", "class", "quantity", "reservation_id",
                });
                if (try uuid_field(payload, "event_id") != reserve.event_id) {
                    return error.MismatchedEvent;
                }
                const class = try seat.string_value(payload.object.get("class").?);
                if (!std.mem.eql(u8, class, reserve.class.slice())) return error.MismatchedClass;
                const quantity = try seat.positive_u32(payload.object.get("quantity").?);
                if (quantity != reserve.quantity) return error.MismatchedQuantity;
                const reservation_id = try uuid_field(payload, "reservation_id");
                try seat.validate_native_id(reservation_id);
                // The numeric UUID survives reuse of the callback arena and response buffer.
                self.command = .{ .confirm_seats = .{
                    .event_id = reserve.event_id,
                    .reservation_id = reservation_id,
                } };
            },
            .confirm_seats => |confirm| {
                try seat.exact_fields(payload, &.{ "event_id", "confirmation_id" });
                if (try uuid_field(payload, "event_id") != confirm.event_id) {
                    return error.MismatchedEvent;
                }
                const confirmation_id = try uuid_field(payload, "confirmation_id");
                try seat.validate_attempt_id(&self.command, confirmation_id);
                return .{ .confirmed = confirmation_id };
            },
            .create_event => unreachable,
        }
        return null;
    }

    fn accept_event_details(
        self: *Visit,
        payload: *const std.json.Value,
        event_id: u128,
        now_seconds: http.Time,
    ) !?Outcome {
        if (try seat.validate_get_event_payload(payload) != event_id) return error.MismatchedEvent;
        if (!event_ready(payload)) return .event_not_ready;
        if (!reservations_open(payload, now_seconds)) return .outside_sale_window;

        const parties = self.options.preferences.parties;
        var weights: [Preferences.party_count_max]u64 = undefined;
        for (parties, weights[0..parties.len]) |party, *weight| weight.* = party.weight;
        self.quantity = parties[self.choose(weights[0..parties.len]).?].quantity;

        const classes = payload.object.get("classes").?.object;
        self.class_count = classes.count();
        for (classes.keys(), classes.values(), self.classes[0..self.class_count]) |tag, total, *saved| {
            saved.* = .{ .tag = try seat.Tag.init(tag), .total = try seat.positive_u32(total) };
        }
        self.class_index = self.choose_class(false) orelse return .class_unavailable;
        self.command = .{ .check_seats = event_id };
        return null;
    }

    fn observe_availability(
        self: *Visit,
        result: *const operation.Completion,
        event_id: u128,
    ) !void {
        const payload = &result.success;
        try seat.exact_fields(payload, &.{ "event_id", "classes" });
        try seat.validate_completion(result);
        if (try uuid_field(payload, "event_id") != event_id) return error.MismatchedEvent;
        const classes = payload.object.get("classes").?.object;
        assert(self.class_count > 0);
        if (classes.count() != self.class_count) return error.MismatchedClasses;
        for (self.classes[0..self.class_count]) |*saved| {
            const entry = classes.get(saved.tag.slice()) orelse return error.MismatchedClasses;
            if (try seat.positive_u32(entry.object.get("total").?) != saved.total) {
                return error.MismatchedClasses;
            }
            saved.available = @intCast(entry.object.get("available").?.integer);
        }
    }

    fn switch_class(self: *Visit, event_id: u128) ?Outcome {
        const previous = &self.classes[self.class_index.?];
        assert(!previous.tried);
        previous.tried = true;
        self.contentions += 1;
        if (self.class_switches == self.options.preferences.class_switches_max) {
            return .insufficient_seats;
        }
        self.class_index = self.choose_class(true) orelse return .insufficient_seats;
        self.class_switches += 1;
        self.command = .{ .check_seats = event_id };
        return null;
    }

    fn choose_class(self: *Visit, use_availability: bool) ?usize {
        const configured = &self.options.preferences.classes;
        const weights_default: u64 = if (configured.count() == 0) 1 else 0;
        var weights: [seat.class_count_max]u64 = @splat(0);
        for (self.classes[0..self.class_count], weights[0..self.class_count]) |*class, *weight| {
            if (class.tried or class.total < self.quantity.?) continue;
            if (use_availability and class.available < self.quantity.?) continue;
            weight.* = configured.get(class.tag.slice()) orelse weights_default;
        }
        return self.choose(weights[0..self.class_count]);
    }

    fn choose_event(self: *Visit, entries: ?[]const std.json.Value, now_seconds: http.Time) ?u128 {
        const events = self.options.preferences.events;
        var weights: [seat.events_count_max]u64 = @splat(0);
        if (entries) |listing| {
            for (listing) |*entry| {
                if (!event_ready(entry) or !reservations_open(entry, now_seconds)) continue;
                const event_id = uuid_field(entry, "event_id") catch unreachable;
                for (events, weights[0..events.len]) |*allowed, *weight| {
                    if (allowed.event_id != event_id) continue;
                    weight.* = allowed.weight;
                    break;
                }
            }
        } else {
            for (events, weights[0..events.len]) |*event, *weight| weight.* = event.weight;
        }
        const index = self.choose(weights[0..events.len]) orelse return null;
        return events[index].event_id;
    }

    fn open_event(self: *Visit, event_id: u128) void {
        assert(self.event_id == null);
        self.event_id = event_id;
        self.command = .{ .get_event = event_id };
    }

    fn choose(self: *Visit, weights: []const u64) ?usize {
        // Every choice is a subset of a validated weight group.
        var total: u64 = 0;
        for (weights) |weight| total += weight;
        if (total == 0) return null;
        var ticket = self.streams.action.random().uintLessThan(u64, total);
        for (weights, 0..) |weight, index| {
            if (ticket < weight) return index;
            ticket -= weight;
        }
        unreachable;
    }

    fn finish(self: *Visit, outcome: Outcome) Scheduler.Action {
        assert(self.pending == null);
        assert(self.outcome == null);
        self.outcome = outcome;
        self.phase = .finished;
        return .stop;
    }
};

fn uuid_field(payload: *const std.json.Value, name: []const u8) !u128 {
    return seat.canonical_uuid(try seat.string_value(try seat.required(payload, name)));
}

fn event_ready(payload: *const std.json.Value) bool {
    return std.mem.eql(u8, payload.object.get("state").?.string, "ready");
}

fn reservations_open(payload: *const std.json.Value, now_seconds: http.Time) bool {
    const start = payload.object.get("sale_starts_at").?.integer;
    const end = payload.object.get("sale_ends_at").?.integer;
    const hold_seconds = payload.object.get("timeout_seconds").?.integer;
    return now_seconds >= start and now_seconds < end - hold_seconds;
}
