//! Deterministic Operations peer for offline Seat Reservation workloads.
const std = @import("std");
const assert = std.debug.assert;
const http = @import("load_http");
const operation = @import("operation");
const seat = @import("seat_reservation");

const operation_name = "SeatReservation";
const submission_size_max = operation.body_size_max + 2048;

const Hold = struct {
    event_index: usize,
    class_index: usize,
    quantity: u32,
    state: enum { pending, confirmed, expired } = .pending,
};

const Expiry = struct {
    at: http.Time,
    reservation_id: u128,

    fn compare(_: void, a: Expiry, b: Expiry) std.math.Order {
        return std.math.order(a.at, b.at);
    }
};

const Record = struct {
    hash: [32]u8,
    submitted_at: operation.UnixSeconds,
    visible_at: http.Time,
    outcome: Outcome,
};

const Outcome = union(enum) {
    failure: seat.FailureCode,
    get_events,
    get_event: usize,
    check_seats: struct { event_index: usize, available: []const u32 },
    reserve_seats: Hold,
    confirm_seats: usize,
};

pub const VirtualOperations = struct {
    options: Options,
    storage: std.heap.ArenaAllocator,
    available: [][seat.class_count_max]u32,
    listed_events: []const seat.Event,
    operations: std.AutoHashMapUnmanaged(u128, Record) = .empty,
    expiries: std.PriorityQueue(Expiry, void, Expiry.compare) = .empty,
    faults: std.AutoHashMapUnmanaged(Fault, void),
    fault_occurrences: std.EnumArray(Fault.Kind, u32) = .initFill(0),

    pub const fault_count_max = 1024;

    pub const Fault = struct {
        kind: Kind,
        occurrence: u32,

        pub const Kind = enum { throttle_post, throttle_get, lose_reserve };
    };

    pub const Options = struct {
        /// Borrow the URL, tenant, and immutable Event metadata for the peer's lifetime.
        submission_url: []const u8,
        tenant: []const u8,
        events: []const seat.Event,
        /// Unix time at the scripted backend's virtual time zero.
        epoch_seconds: operation.UnixSeconds,
        operation_count_max: u32,
        reply_delay_ns: u64 = 0,
        terminal_delay_ns: u64 = 0,
        /// One-based dispatch selectors. Lost replies count only new holds.
        faults: []const Fault = &.{},
    };

    pub fn init(allocator: std.mem.Allocator, options: *const Options) !VirtualOperations {
        try operation.validateTenant(options.tenant);
        if (options.epoch_seconds < 0 or options.epoch_seconds > seat.timestamp_max)
            return error.InvalidVirtualEpoch;
        if (options.operation_count_max == 0) return error.EmptyOperationStore;
        if (options.faults.len > fault_count_max) return error.TooManyFaults;

        var storage: std.heap.ArenaAllocator = .init(allocator);
        errdefer storage.deinit();
        var faults: std.AutoHashMapUnmanaged(Fault, void) = .empty;
        try faults.ensureTotalCapacity(storage.allocator(), @intCast(options.faults.len));
        for (options.faults) |fault| {
            if (fault.occurrence == 0) return error.InvalidFaultSelector;
            if (faults.getOrPutAssumeCapacity(fault).found_existing) return error.DuplicateFault;
        }
        const available = try storage.allocator().alloc([seat.class_count_max]u32, options.events.len);
        for (options.events, available, 0..) |*event, *counts, i| {
            try seat.validate_event(event);
            if (!std.mem.eql(u8, options.tenant, event.tenant)) return error.ForeignEvent;
            for (options.events[0..i]) |*previous| {
                if (previous.event_id == event.event_id) return error.DuplicateEvent;
            }
            for (event.classes, 0..) |*class, j| counts[j] = class.total;
        }
        const listed_events = try storage.allocator().dupe(seat.Event, options.events);
        std.mem.sort(seat.Event, listed_events, {}, event_newer);
        return .{
            .options = options.*,
            .storage = storage,
            .available = available,
            .listed_events = listed_events[0..@min(listed_events.len, seat.events_count_max)],
            .faults = faults,
        };
    }

    pub fn deinit(self: *VirtualOperations) void {
        const allocator = self.storage.child_allocator;
        self.expiries.deinit(allocator);
        self.operations.deinit(allocator);
        self.storage.deinit();
        self.* = undefined;
    }

    pub fn reply_provider(self: *VirtualOperations) http.ReplyProvider {
        return .{ .context = self, .provide = provide };
    }

    /// Return the available seats in fixture order at the given virtual time.
    pub fn inventory(self: *VirtualOperations, now: http.Time) []const [seat.class_count_max]u32 {
        self.expire_holds(now);
        return self.available;
    }

    fn provide(context: *anyopaque, request: *const http.Request, now: http.Time) !http.ProvidedReply {
        const self: *VirtualOperations = @ptrCast(@alignCast(context));
        var scratch: std.heap.ArenaAllocator = .init(self.storage.child_allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();

        self.expire_holds(now);
        const attempt = &request.attempt;
        const url = self.options.submission_url;
        switch (attempt.method) {
            .POST => {
                if (!std.mem.eql(u8, url, attempt.url)) return self.status(404);
                if (self.take_fault(.throttle_post)) return self.throttled();
                return self.submit(arena, request, now);
            },
            .GET => {
                if (!std.mem.startsWith(u8, attempt.url, url)) return self.status(404);
                const path = attempt.url[url.len..];
                if (path.len == 0 or path[0] != '/') return self.status(404);
                const id = seat.canonical_uuid(path[1..]) catch return self.status(404);
                if (self.take_fault(.throttle_get)) return self.throttled();
                const saved = self.operations.getPtr(id) orelse return self.status(404);
                return self.view(arena, request.response, now, id, saved);
            },
        }
    }

    fn submit(
        self: *VirtualOperations,
        arena: std.mem.Allocator,
        request: *const http.Request,
        now: http.Time,
    ) !http.ProvidedReply {
        if (request.attempt.body.len > submission_size_max) return self.status(400);
        const submitted_at = try self.unix_seconds(now);
        const input = operation.parseInputJSON(arena, request.attempt.body, .{
            .tenant = self.options.tenant,
            .now = submitted_at,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.status(400),
        };
        if (self.operations.getPtr(input.id)) |saved| {
            if (!operation.verifyHash(&input, &saved.hash)) return self.status(409);
            return self.view(arena, request.response, now, input.id, saved);
        }
        if (!std.mem.eql(u8, operation_name, input.name)) return self.status(400);
        assert(self.operations.count() <= self.options.operation_count_max);
        if (self.operations.count() == self.options.operation_count_max)
            return error.VirtualOperationLimit;

        const visible_at = now +| self.options.terminal_delay_ns;
        _ = try operation.expires_at_from_last_updated(try self.unix_seconds(visible_at));
        try self.operations.ensureUnusedCapacity(self.storage.child_allocator, 1);
        const command = seat.command_from_value(arena, &input.body.?) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        const outcome = if (command) |*valid|
            try self.execute(valid, input.id, now, submitted_at)
        else
            Outcome{ .failure = .invalid_request };

        // Reserve and Confirm may change stock. No fallible storage step follows execution.
        const saved = self.operations.getOrPutAssumeCapacity(input.id);
        assert(!saved.found_existing);
        saved.value_ptr.* = .{
            .hash = input.hash.?,
            .submitted_at = submitted_at,
            .visible_at = visible_at,
            .outcome = outcome,
        };
        if (outcome == .reserve_seats and self.take_fault(.lose_reserve)) {
            return .{
                .delay_ns = self.options.reply_delay_ns,
                .outcome = .{ .failure = error.ConnectionResetByPeer },
            };
        }
        return self.view(arena, request.response, now, input.id, saved.value_ptr);
    }

    fn execute(
        self: *VirtualOperations,
        command: *const seat.Command,
        id: u128,
        now: http.Time,
        now_seconds: operation.UnixSeconds,
    ) !Outcome {
        if (command.* == .get_events) return .get_events;
        const event_id = seat.command_event_id(command) orelse
            return .{ .failure = .invalid_request };
        const index = for (self.options.events, 0..) |*event, i| {
            if (event.event_id == event_id) break i;
        } else return .{ .failure = .event_unavailable };
        const event = &self.options.events[index];
        if (command.* == .get_event) return .{ .get_event = index };
        switch (event.state) {
            .creating => return .{ .failure = .event_not_ready },
            .failed => return .{ .failure = .event_failed },
            .ready => {},
        }

        switch (command.*) {
            .check_seats => return .{ .check_seats = .{
                .event_index = index,
                .available = try self.storage.allocator().dupe(
                    u32,
                    self.available[index][0..event.classes.len],
                ),
            } },
            .reserve_seats, .confirm_seats => {},
            else => unreachable,
        }
        var cutoff_seconds = event.sale_window.ends_at;
        if (command.* == .reserve_seats) cutoff_seconds -= event.timeout_seconds;
        if (now_seconds < event.sale_window.starts_at or now_seconds >= cutoff_seconds)
            return .{ .failure = .outside_sale_window };
        // Use the Operation UUID as the peer's synthetic Internal ULID and transfer ID.
        seat.validate_attempt_id(command, id) catch return .{ .failure = .invalid_request };
        return switch (command.*) {
            .reserve_seats => |*request| self.reserve(index, request, id, now),
            .confirm_seats => |request| self.confirm(index, request.reservation_id),
            else => unreachable,
        };
    }

    fn reserve(
        self: *VirtualOperations,
        event_index: usize,
        request: *const seat.ReserveSeats,
        id: u128,
        now: http.Time,
    ) !Outcome {
        const event = &self.options.events[event_index];
        const class_index = seat.class_index(event, &request.class) orelse
            return .{ .failure = .unknown_class };
        const available = &self.available[event_index][class_index];
        if (request.quantity > available.*) return .{ .failure = .insufficient_seats };

        try self.expiries.push(self.storage.child_allocator, .{
            .at = now + @as(http.Time, event.timeout_seconds) * std.time.ns_per_s,
            .reservation_id = id,
        });
        available.* -= request.quantity;
        return .{ .reserve_seats = .{
            .event_index = event_index,
            .class_index = class_index,
            .quantity = request.quantity,
        } };
    }

    fn confirm(self: *VirtualOperations, event_index: usize, reservation_id: u128) Outcome {
        const record = self.operations.getPtr(reservation_id) orelse
            return .{ .failure = .invalid_reservation };
        if (record.outcome != .reserve_seats) return .{ .failure = .invalid_reservation };
        const hold = &record.outcome.reserve_seats;
        if (hold.event_index != event_index) return .{ .failure = .invalid_reservation };
        if (hold.state == .expired) return .{ .failure = .reservation_expired };
        hold.state = .confirmed;
        return .{ .confirm_seats = event_index };
    }

    fn expire_holds(self: *VirtualOperations, now: http.Time) void {
        while (self.expiries.peek()) |expiry| {
            if (expiry.at > now) break;
            _ = self.expiries.pop().?;
            const hold = &self.operations.getPtr(expiry.reservation_id).?.outcome.reserve_seats;
            if (hold.state == .confirmed) continue;

            assert(hold.state == .pending);
            const available = &self.available[hold.event_index][hold.class_index];
            const class = &self.options.events[hold.event_index].classes[hold.class_index];
            assert(hold.quantity <= class.total - available.*);
            available.* += hold.quantity;
            hold.state = .expired;
        }
    }

    fn view(
        self: *const VirtualOperations,
        arena: std.mem.Allocator,
        response: []u8,
        now: http.Time,
        id: u128,
        record: *const Record,
    ) http.ProvidedReply {
        var reply = self.status(200);
        reply.length = self.write_view(arena, response, now, id, record) catch |err| {
            // The Operation can already be saved when delivery fails.
            reply.outcome = .{ .failure = err };
            return reply;
        };
        return reply;
    }

    fn write_view(
        self: *const VirtualOperations,
        arena: std.mem.Allocator,
        response: []u8,
        now: http.Time,
        id: u128,
        record: *const Record,
    ) !usize {
        var state: operation.State = .submitted;
        var updated_at = record.submitted_at;
        if (now >= record.visible_at) {
            updated_at = try self.unix_seconds(record.visible_at);
            var classes: [seat.class_count_max]seat.Availability = undefined;
            const seat_result = self.result(&record.outcome, id, &classes);
            const json = try seat.encode_result(arena, &seat_result);
            state = .{ .completed = try operation.parseCompletionJSON(arena, json) };
        }
        var writer: std.Io.Writer = .fixed(response);
        operation.writeOutputJSON(&writer, &.{
            .id = id,
            .name = operation_name,
            .tenant = self.options.tenant,
            .state = state,
            .last_updated = updated_at,
            .expires_at = try operation.expires_at_from_last_updated(updated_at),
            .hash = record.hash,
        }) catch |err| return switch (err) {
            error.WriteFailed => error.ResponseTooLarge,
            else => err,
        };
        return writer.buffered().len;
    }

    fn result(
        self: *const VirtualOperations,
        outcome: *const Outcome,
        id: u128,
        classes: *[seat.class_count_max]seat.Availability,
    ) seat.Result {
        const events = self.options.events;
        return switch (outcome.*) {
            .failure => |code| .{ .failure = code },
            .get_events => .{ .success = .{ .get_events = self.listed_events } },
            .get_event => |index| .{ .success = .{ .get_event = &events[index] } },
            .check_seats => |*check| payload: {
                const event = &events[check.event_index];
                for (check.available, event.classes, 0..) |available, *class, i| {
                    classes[i] = .{ .tag = class.tag, .total = class.total, .available = available };
                }
                break :payload .{ .success = .{ .check_seats = .{
                    .event_id = event.event_id,
                    .classes = classes[0..check.available.len],
                } } };
            },
            .reserve_seats => |*hold| .{ .success = .{ .reserve_seats = .{
                .request = .{
                    .event_id = events[hold.event_index].event_id,
                    .class = events[hold.event_index].classes[hold.class_index].tag,
                    .quantity = hold.quantity,
                },
                .reservation_id = id,
            } } },
            .confirm_seats => |index| .{ .success = .{ .confirm_seats = .{
                .event_id = events[index].event_id,
                .confirmation_id = id,
            } } },
        };
    }

    fn unix_seconds(self: *const VirtualOperations, now: http.Time) !operation.UnixSeconds {
        assert(now >= 0);
        const seconds = self.options.epoch_seconds + @divFloor(now, std.time.ns_per_s);
        return std.math.cast(operation.UnixSeconds, seconds) orelse error.InvalidVirtualTime;
    }

    fn status(self: *const VirtualOperations, code: u16) http.ProvidedReply {
        return .{ .delay_ns = self.options.reply_delay_ns, .outcome = .{ .status = code } };
    }

    fn throttled(self: *const VirtualOperations) http.ProvidedReply {
        var reply = self.status(429);
        reply.retry_after = "2";
        return reply;
    }

    fn take_fault(self: *VirtualOperations, kind: Fault.Kind) bool {
        if (self.faults.count() == 0) return false;
        const occurrence = self.fault_occurrences.getPtr(kind);
        occurrence.* +|= 1;
        return self.faults.remove(.{ .kind = kind, .occurrence = occurrence.* });
    }
};

fn event_newer(_: void, left: seat.Event, right: seat.Event) bool {
    if (left.ledger != right.ledger) return left.ledger > right.ledger;
    return left.event_id > right.event_id;
}
