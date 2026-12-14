//! One eventgoer's visit to a known Seat Event.
const std = @import("std");
const http = @import("load_http");
const PendingOperation = @import("load_operation").PendingOperation;
const operation = @import("operation");
const seat = @import("seat_reservation");
const assert = std.debug.assert;
const Scheduler = http.Scheduler;

pub const VirtualOperations = @import("seat_simulator_peer.zig").VirtualOperations;

pub const Visit = struct {
    options: Options,
    arena: std.heap.ArenaAllocator,
    streams: http.Streams,
    phase: enum { ready, awaiting_result, finished } = .ready,
    command: seat.Command,
    pending: ?PendingOperation = null,
    classes: [seat.class_count_max]seat.Class = undefined,
    class_count: usize = 0,
    operations_finished: u32 = 0,
    outcome: ?Outcome = null,

    pub const Options = struct {
        id: usize = 0,
        number: u32 = 1,
        seed: u64,
        /// Borrow the UUID generator's backing state for the visit.
        uuid_random: std.Random,
        /// Borrow the URL, headers and tenant, including their bytes, for the visit.
        submission_url: []const u8,
        headers: []const std.http.Header = &.{},
        tenant: []const u8,
        event_id: u128,
        class: seat.Tag,
        quantity: u32,
        policy: PendingOperation.Policy,
    };

    pub const Outcome = union(enum) {
        confirmed: u128,
        event_not_ready,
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
        try seat.validate_command(&.{ .reserve_seats = .{
            .event_id = options.event_id,
            .class = options.class,
            .quantity = options.quantity,
        } });
        return .{
            .options = options.*,
            .arena = .init(allocator),
            .streams = .init(options.seed, @intCast(options.id)),
            .command = .{ .get_event = options.event_id },
        };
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
        assert(self.operations_finished <= 4);
        switch (decision) {
            .action => unreachable,
            .stopped => |stopped| return self.finish(.{ .operation_stopped = stopped }),
            .result => |*result| {
                const outcome = self.accept_result(result) catch |err|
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

    fn accept_result(self: *Visit, result: *const operation.Completion) !?Outcome {
        if (result.* == .failure) {
            try seat.validate_completion(result);
            const code = result.failure.object.get("code").?.string;
            return .{ .operation_failed = std.meta.stringToEnum(seat.FailureCode, code).? };
        }
        const payload = &result.success;
        switch (self.command) {
            .get_event => |event_id| {
                if (try seat.validate_get_event_payload(payload) != event_id) {
                    return error.MismatchedEvent;
                }
                if (!std.mem.eql(u8, payload.object.get("state").?.string, "ready")) {
                    return .event_not_ready;
                }
                const classes = payload.object.get("classes").?.object;
                if (!classes.contains(self.options.class.slice())) return .class_unavailable;
                const saved_classes = self.classes[0..classes.count()];
                for (classes.keys(), classes.values(), saved_classes) |tag, total, *saved| {
                    saved.* = .{
                        .tag = try seat.Tag.init(tag),
                        .total = try seat.positive_u32(total),
                    };
                }
                self.class_count = classes.count();
                self.command = .{ .check_seats = event_id };
            },
            .check_seats => |event_id| {
                if (try self.available_quantity(result, event_id) < self.options.quantity) {
                    return .insufficient_seats;
                }
                self.command = .{ .reserve_seats = .{
                    .event_id = event_id,
                    .class = self.options.class,
                    .quantity = self.options.quantity,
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
            .create_event, .get_events => unreachable,
        }
        return null;
    }

    fn available_quantity(
        self: *const Visit,
        result: *const operation.Completion,
        event_id: u128,
    ) !u32 {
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
        }
        const selected = classes.get(self.options.class.slice()).?;
        return @intCast(selected.object.get("available").?.integer);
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
