//! One eventgoer's visits against the Seat Reservation API.
const std = @import("std");
const http = @import("load_http");
const PendingOperation = @import("load_operation").PendingOperation;
const operation = @import("operation");
const seat = @import("seat_reservation");
const assert = std.debug.assert;
const Scheduler = http.Scheduler;
const ns_per_s = std.time.ns_per_s;

pub const VirtualOperations = @import("seat_simulator_peer.zig").VirtualOperations;

const ObservedClass = struct {
    tag: seat.Tag,
    total: u32,
    available: u32 = 0,
    tried: bool = false,
};

pub const VisitPolicy = struct {
    available_weights: [3]u64 = .{ 65, 20, 15 }, // Reserve, refresh, leave.
    reserved_weights: [3]u64 = .{ 75, 15, 10 }, // Confirm, abandon, late Confirm.
    refreshes_max: u32 = 2,
    steps_max: u32 = 16,
    visit_timeout_ns: u64 = 120 * std.time.ns_per_s,
    browse_delay: Delay = .{ .min_ns = std.time.ns_per_s, .max_ns = 5 * std.time.ns_per_s },
    refresh_delay: Delay = .{ .min_ns = std.time.ns_per_s, .max_ns = 5 * std.time.ns_per_s },
    confirm_delay: Delay = .{ .min_ns = 2 * std.time.ns_per_s, .max_ns = 15 * std.time.ns_per_s },
    idle_delay: Delay = .fixed(std.time.ns_per_s),
    expiry_delay: Delay = .fixed(std.time.ns_per_s),

    pub const Delay = struct {
        min_ns: u64,
        max_ns: u64,

        pub fn fixed(ns: u64) Delay {
            return .{ .min_ns = ns, .max_ns = ns };
        }

        fn sample(delay: Delay, random: std.Random) u64 {
            assert(delay.min_ns <= delay.max_ns);
            if (delay.min_ns == delay.max_ns) return delay.min_ns;
            return random.intRangeAtMost(u64, delay.min_ns, delay.max_ns);
        }
    };

    pub fn validate(visit_policy: *const VisitPolicy) !void {
        for ([_][3]u64{ visit_policy.available_weights, visit_policy.reserved_weights }) |weights| {
            _ = try weight_add(try weight_add(weights[0], weights[1]), weights[2]);
        }
        if (visit_policy.steps_max == 0) return error.InvalidVisitSteps;
        if (visit_policy.visit_timeout_ns == 0) return error.InvalidVisitTimeout;
        if (visit_policy.idle_delay.min_ns == 0) return error.ZeroIdleDelay;
        for ([_]Delay{
            visit_policy.browse_delay, visit_policy.refresh_delay, visit_policy.confirm_delay,
            visit_policy.idle_delay,   visit_policy.expiry_delay,
        }) |delay| {
            if (delay.min_ns > delay.max_ns) return error.InvertedDelayRange;
        }
    }
};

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

    pub fn validate(preferences: *const Preferences) !void {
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
    number: u32,
    phase: enum { waiting, ready, awaiting_result, idle, finished } = .waiting,
    started_at: http.Time = 0,
    entry: enum { list, direct } = .list,
    command: seat.Command = .get_events,
    pending: ?PendingOperation = null,
    event_id: ?u128 = null,
    timing: ?EventTiming = null,
    quantity: ?u32 = null,
    classes: [seat.class_count_max]ObservedClass = undefined,
    class_count: usize = 0,
    class_index: ?usize = null,
    class_switches: u32 = 0,
    contentions: u32 = 0,
    refreshes: u32 = 0,
    operations_finished: u32 = 0,
    dispositions: std.ArrayList(Disposition) = .empty,
    draining: bool = false,
    late_reserve_success: bool = false,
    /// Owns recovery records when the caller supplies no run-level collection.
    unresolved: std.ArrayList(RecoveryRecord) = .empty,
    outcome: ?Outcome = null,

    const EventTiming = struct {
        hold_ns: u64,
        reserve_end: http.Time,
        sale_end: http.Time,
    };

    const Next = union(enum) {
        wait_ns: http.Time,
        end: Outcome,
    };

    pub const Options = struct {
        id: usize = 0,
        number: u32 = 1,
        seed: u64,
        user_id_offset: u64 = 0,
        clock: PendingOperation.ClockAnchor,
        /// Borrow the UUID generator's backing state for the visit.
        uuid_random: std.Random,
        /// Borrow the URL, headers, tenant and non-secret credential reference until deinit.
        submission_url: []const u8,
        headers: []const std.http.Header = &.{},
        tenant: []const u8,
        credential_ref: []const u8,
        /// Borrow the preference slices and class map for the visit.
        preferences: Preferences,
        visit_policy: VisitPolicy = .{},
        repeat_visits: bool = false,
        idle_between_visits: bool = true,
        /// The caller owns these records and frees the requests with the Visit allocator.
        recovery_records: ?*std.ArrayList(RecoveryRecord) = null,
        /// Recovery is opt-in and applies only to Reserve. The Visit adds the Event cutoffs.
        policy: PendingOperation.Policy,
    };

    pub const RecoveryRecord = struct {
        uuid: u128,
        tenant: []const u8,
        credential_ref: []const u8,
        request: []const u8,
        first_post_at: http.Time,
        visit_number: u32,
        reason: Reason,

        pub const Reason = union(enum) {
            delivery: PendingOperation.Stop.Reason,
            invalid_result: anyerror,
        };
    };

    pub const Disposition = enum { success, failure, stopped, unsent, unresolved };

    pub const Outcome = union(enum) {
        confirmed: u128,
        event_unavailable,
        event_not_ready,
        outside_sale_window,
        class_unavailable,
        insufficient_seats,
        left,
        abandoned,
        step_limit,
        visit_timeout,
        invalid_result: anyerror,
        operation_failed: seat.FailureCode,
        operation_stopped: PendingOperation.Stop,
        shutdown,
    };

    pub fn init(allocator: std.mem.Allocator, options: *const Options) !Visit {
        assert(options.number > 0);
        if (options.policy.recovery) |recovery| {
            if (recovery.grace_ns == 0) return error.InvalidVisitPolicy;
        }
        const unix_seconds = @divFloor(options.clock.unix_ns, ns_per_s);
        if (unix_seconds < 0 or unix_seconds > seat.timestamp_max) return error.InvalidClockAnchor;
        try options.preferences.validate();
        try options.visit_policy.validate();
        const user_id = try std.math.add(u64, options.user_id_offset, @intCast(options.id));
        return .{
            .options = options.*,
            .arena = .init(allocator),
            .streams = .init(options.seed, user_id),
            .number = options.number,
        };
    }

    pub fn selected_class(self: *const Visit) ?[]const u8 {
        const index = self.class_index orelse return null;
        assert(index < self.class_count);
        return self.classes[index].tag.slice();
    }

    /// If the run aborts, the scheduler drains any borrowed request bytes before returning.
    pub fn deinit(self: *Visit) void {
        if (self.pending) |*pending| pending.deinit();
        const allocator = self.arena.child_allocator;
        for (self.unresolved.items) |record| allocator.free(record.request);
        self.unresolved.deinit(allocator);
        self.dispositions.deinit(allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn step(self: *Visit, event: *const Scheduler.Event) !Scheduler.Action {
        assert(event.id == self.options.id);
        if (event.draining) self.draining = true;
        defer _ = self.arena.reset(.free_all);
        switch (self.phase) {
            .waiting => {
                assert(event.kind == .arrival);
                try self.begin(event.now);
            },
            .idle => {
                assert(self.options.repeat_visits);
                assert(self.outcome != null);
                assert(self.pending == null);
                if (self.draining or event.kind == .shutdown) return .stop;
                assert(event.kind == .timer);
                self.phase = .waiting;
                return .finish;
            },
            .finished => {
                assert(event.kind == .shutdown);
                return .stop;
            },
            .ready, .awaiting_result => {},
        }
        if (self.phase == .ready) {
            assert(self.pending == null);
            if (self.draining or event.kind == .shutdown) return self.finish(.shutdown, event.now);
            assert(event.kind == .arrival or event.kind == .timer or event.kind == .pending_ready);
            if (self.visit_limit(event.now)) |limit| return self.finish(limit, event.now);
            var deadline = self.visit_deadline();
            if (self.sale_cutoff()) |cutoff| {
                if (event.now >= cutoff) return self.finish(.outside_sale_window, event.now);
                deadline = @min(deadline, cutoff);
            }
            // The command and its random decisions already belong to this Visit.
            if (event.wait_for_pending) return .{ .wait_pending = deadline };
            self.pending = try self.start_operation(event.now);
            if (event.workload) |workload| workload.start_operation();
            self.phase = .awaiting_result;
        }
        const decision = try self.pending.?.advance(
            self.arena.allocator(),
            event,
            self.streams.jitter.random(),
        );
        if (decision == .action) {
            var action = decision.action;
            if (action != .request or action.request.attempt.method != .POST) return action;
            const cutoff = self.sale_cutoff() orelse return action;
            if (event.now < cutoff) {
                // Apply the cutoff to every POST, including retries after throttling.
                action.request.deadline = @min(action.request.deadline, cutoff);
                return action;
            }
            // PendingOperation applies the sale cutoff to recovery before proposing a POST.
            assert(!self.pending.?.publication_uncertain);
            assert(!self.pending.?.acceptance_observed);
        }
        return self.finish_operation(&decision, event);
    }

    fn finish_operation(
        self: *Visit,
        decision: *const PendingOperation.Decision,
        event: *const Scheduler.Event,
    ) !Scheduler.Action {
        const now = event.now;
        // Completion, queue expiry and shutdown return the attempt bytes before this callback.
        assert(self.operations_finished < self.options.visit_policy.steps_max);
        const disposition: Disposition = switch (decision.*) {
            .action => if (self.pending.?.first_post_at == null) .unsent else .stopped,
            .stopped => |stop| if (stop.unresolved)
                .unresolved
            else if (stop.reason == .unsent or stop.reason == .admission_deadline)
                .unsent
            else
                .stopped,
            .result => |result| if (result == .success) .success else .failure,
        };
        try self.dispositions.append(self.arena.child_allocator, disposition);
        self.operations_finished = @intCast(self.dispositions.items.len);
        const next: Next = switch (decision.*) {
            .action => .{ .end = .outside_sale_window },
            .stopped => |stopped| next: {
                if (stopped.unresolved) try self.retain_unresolved(.{ .delivery = stopped.reason });
                break :next .{ .end = .{ .operation_stopped = stopped } };
            },
            .result => |*result| self.accept_result(result, now) catch |err| next: {
                self.dispositions.items[self.operations_finished - 1] = .unresolved;
                try self.retain_unresolved(.{ .invalid_result = err });
                break :next .{ .end = .{ .invalid_result = err } };
            },
        };
        self.pending.?.deinit();
        self.pending = null;
        if (event.workload) |workload| {
            workload.finish_operation(self.dispositions.items[self.operations_finished - 1] ==
                .unresolved);
        }
        if (next == .end) return self.finish(next.end, now);

        // A completion at shutdown must not start another Operation.
        self.phase = .ready;
        return .{ .wake_at = @min(now + next.wait_ns, self.visit_deadline()) };
    }

    fn retain_unresolved(self: *Visit, reason: RecoveryRecord.Reason) !void {
        const pending = &self.pending.?;
        const allocator = self.arena.child_allocator;
        const records = self.options.recovery_records orelse &self.unresolved;
        try records.ensureUnusedCapacity(allocator, 1);
        records.appendAssumeCapacity(.{
            .uuid = pending.uuid,
            .tenant = self.options.tenant,
            .credential_ref = self.options.credential_ref,
            .request = try allocator.dupe(u8, pending.original_request),
            .first_post_at = pending.first_post_at.?,
            .visit_number = self.number,
            .reason = reason,
        });
    }

    fn begin(self: *Visit, now: http.Time) !void {
        assert(self.pending == null);
        if (self.outcome != null) {
            assert(self.options.repeat_visits);
            self.number = try std.math.add(u32, self.number, 1);
        }
        self.phase = .ready;
        self.started_at = now;
        self.entry = .list;
        self.command = .get_events;
        self.event_id = null;
        self.timing = null;
        self.quantity = null;
        self.class_count = 0;
        self.class_index = null;
        self.class_switches = 0;
        self.contentions = 0;
        self.refreshes = 0;
        self.operations_finished = 0;
        self.dispositions.clearRetainingCapacity();
        self.late_reserve_success = false;
        self.outcome = null;
        if (self.choose(&self.options.preferences.entry_weights).? == 1) {
            self.entry = .direct;
            const event_id = self.choose_event(null, 0).?;
            self.open_event(event_id);
        }
    }

    fn visit_deadline(self: *const Visit) http.Time {
        return self.started_at + self.options.visit_policy.visit_timeout_ns;
    }

    fn visit_limit(self: *const Visit, now: http.Time) ?Outcome {
        if (now >= self.visit_deadline()) return .visit_timeout;
        if (self.operations_finished == self.options.visit_policy.steps_max) return .step_limit;
        return null;
    }

    fn sale_cutoff(self: *const Visit) ?http.Time {
        return switch (self.command) {
            .reserve_seats => self.timing.?.reserve_end,
            .confirm_seats => self.timing.?.sale_end,
            else => null,
        };
    }

    fn start_operation(self: *Visit, now: http.Time) !PendingOperation {
        assert(self.pending == null);
        var policy = self.options.policy;
        policy.clock = self.options.clock;
        if (self.command == .reserve_seats) {
            if (policy.recovery) |*recovery| {
                const cutoff = self.sale_cutoff().?;
                const hold_ns = self.timing.?.hold_ns;
                recovery.domain_deadline = @min(recovery.domain_deadline orelse cutoff, cutoff);
                recovery.domain_window_ns = @min(recovery.domain_window_ns orelse hold_ns, hold_ns);
            }
        } else {
            policy.recovery = null;
        }
        return start_command(&self.arena, &self.command, self.options.uuid_random, .{
            .submission_url = self.options.submission_url,
            .headers = self.options.headers,
            .tenant = self.options.tenant,
            .started_at = now,
            .policy = policy,
        });
    }

    fn accept_result(self: *Visit, result: *const operation.Completion, now: http.Time) !Next {
        if (result.* == .failure) {
            try seat.validate_completion(result);
            const code = result.failure.object.get("code").?.string;
            const failure = std.meta.stringToEnum(seat.FailureCode, code).?;
            if (self.command == .reserve_seats and failure == .insufficient_seats and
                !self.draining)
            {
                return self.switch_class(self.command.reserve_seats.event_id, now);
            }
            return .{ .end = .{ .operation_failed = failure } };
        }
        assert(now >= 0);
        const now_seconds = @divFloor(self.options.clock.unix_at(now), ns_per_s);
        const payload = &result.success;
        switch (self.command) {
            .get_events => {
                try seat.validate_get_events_payload(payload);
                if (self.draining) return .{ .end = .shutdown };
                if (self.visit_limit(now)) |limit| return .{ .end = limit };
                const entries = payload.object.get("events").?.array.items;
                const event_id = self.choose_event(entries, now_seconds) orelse
                    return .{ .end = .event_unavailable };
                self.open_event(event_id);
                return .{ .wait_ns = 0 };
            },
            .get_event => |event_id| return self.accept_event_details(payload, event_id, now),
            .check_seats => |event_id| {
                try observe_availability(result, event_id, self.classes[0..self.class_count]);
                if (self.draining) return .{ .end = .shutdown };
                return self.after_check(event_id, now);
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
                const first_post_at = self.pending.?.first_post_at.?;
                // A Result can establish creation even after the original hold window elapses.
                self.late_reserve_success = now >= first_post_at +| self.timing.?.hold_ns;
                if (self.draining) return .{ .end = .shutdown };
                // The numeric UUID survives reuse of the callback arena and response buffer.
                self.command = .{ .confirm_seats = .{
                    .event_id = reserve.event_id,
                    .reservation_id = reservation_id,
                } };
                return self.after_reserve(now);
            },
            .confirm_seats => |confirm| {
                try seat.exact_fields(payload, &.{ "event_id", "confirmation_id" });
                if (try uuid_field(payload, "event_id") != confirm.event_id) {
                    return error.MismatchedEvent;
                }
                const confirmation_id = try uuid_field(payload, "confirmation_id");
                try seat.validate_attempt_id(&self.command, confirmation_id);
                return .{ .end = .{ .confirmed = confirmation_id } };
            },
            .create_event => unreachable,
        }
    }

    fn accept_event_details(
        self: *Visit,
        payload: *const std.json.Value,
        event_id: u128,
        now: http.Time,
    ) !Next {
        if (try seat.validate_get_event_payload(payload) != event_id) return error.MismatchedEvent;
        if (self.draining) return .{ .end = .shutdown };
        if (!event_ready(payload)) return .{ .end = .event_not_ready };
        const now_seconds = @divFloor(self.options.clock.unix_at(now), ns_per_s);
        if (!reservations_open(payload, now_seconds)) return .{ .end = .outside_sale_window };
        if (self.visit_limit(now)) |limit| return .{ .end = limit };
        const end_unix_ns = @as(i96, @intCast(payload.object.get("sale_ends_at").?.integer)) *
            ns_per_s;
        const hold_ns: u64 = @as(u64, @intCast(payload.object.get("timeout_seconds").?.integer)) *
            ns_per_s;
        const clock = self.options.clock;
        self.timing = .{
            .hold_ns = hold_ns,
            .reserve_end = clock.monotonic_at(end_unix_ns - hold_ns),
            .sale_end = clock.monotonic_at(end_unix_ns),
        };

        const parties = self.options.preferences.parties;
        var weights: [Preferences.party_count_max]u64 = undefined;
        for (parties, weights[0..parties.len]) |party, *weight| weight.* = party.weight;
        self.quantity = parties[self.choose(weights[0..parties.len]).?].quantity;

        self.class_count = try read_classes(payload, &self.classes);
        self.class_index = self.choose_class(false) orelse return .{ .end = .class_unavailable };
        self.command = .{ .check_seats = event_id };
        const browse_delay = self.options.visit_policy.browse_delay;
        return .{ .wait_ns = browse_delay.sample(self.streams.think.random()) };
    }

    fn after_check(self: *Visit, event_id: u128, now: http.Time) Next {
        const class = &self.classes[self.class_index.?];
        if (class.available < self.quantity.?) return self.switch_class(event_id, now);
        if (self.visit_limit(now)) |limit| return .{ .end = limit };
        const visit_policy = &self.options.visit_policy;
        const timing = self.timing.?;
        var weights = visit_policy.available_weights;
        if (now >= timing.reserve_end) weights[0] = 0;
        if (self.refreshes == visit_policy.refreshes_max) weights[1] = 0;
        switch (self.choose(&weights) orelse return .{ .end = .left }) {
            0 => {
                self.command = .{ .reserve_seats = .{
                    .event_id = event_id,
                    .class = class.tag,
                    .quantity = self.quantity.?,
                } };
                return .{ .wait_ns = 0 };
            },
            1 => {
                assert(self.command == .check_seats);
                self.refreshes += 1;
                const delay_ns = visit_policy.refresh_delay.sample(self.streams.think.random());
                return .{ .wait_ns = delay_ns };
            },
            2 => return .{ .end = .left },
            else => unreachable,
        }
    }

    fn after_reserve(self: *Visit, now: http.Time) Next {
        if (self.visit_limit(now)) |limit| return .{ .end = limit };
        const visit_policy = &self.options.visit_policy;
        const timing = self.timing.?;
        var weights = visit_policy.reserved_weights;
        if (now >= timing.sale_end) {
            weights[0] = 0;
            weights[2] = 0;
        }
        const think = self.streams.think.random();
        return switch (self.choose(&weights) orelse return .{ .end = .left }) {
            0 => .{ .wait_ns = visit_policy.confirm_delay.sample(think) },
            1 => .{ .end = if (self.late_reserve_success) .left else .abandoned },
            2 => .{
                .wait_ns = @as(http.Time, timing.hold_ns) + visit_policy.expiry_delay.sample(think),
            },
            else => unreachable,
        };
    }

    fn switch_class(self: *Visit, event_id: u128, now: http.Time) Next {
        const previous = &self.classes[self.class_index.?];
        assert(!previous.tried);
        previous.tried = true;
        self.contentions += 1;
        if (self.class_switches == self.options.preferences.class_switches_max) {
            return .{ .end = .insufficient_seats };
        }
        if (self.visit_limit(now)) |limit| return .{ .end = limit };
        self.class_index = self.choose_class(true) orelse return .{ .end = .insufficient_seats };
        self.class_switches += 1;
        self.command = .{ .check_seats = event_id };
        return .{ .wait_ns = 0 };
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

    fn finish(self: *Visit, outcome: Outcome, now: http.Time) Scheduler.Action {
        assert(self.pending == null);
        assert(self.outcome == null);
        self.outcome = outcome;
        if (!self.draining and self.options.repeat_visits and outcome != .shutdown) {
            if (!self.options.idle_between_visits) {
                self.phase = .waiting;
                return .finish;
            }
            self.phase = .idle;
            const idle_delay = self.options.visit_policy.idle_delay;
            const delay_ns = idle_delay.sample(self.streams.think.random());
            assert(delay_ns > 0);
            return .{ .wake_at = now + delay_ns };
        }
        self.phase = .finished;
        return .stop;
    }
};

/// One serial setup participant observes only the configured allowlist.
pub const Preflight = struct {
    options: Options,
    arena: std.heap.ArenaAllocator,
    uuid_random: std.Random.Xoshiro256,
    jitter: std.Random.Xoshiro256,
    pending: ?PendingOperation = null,
    checked: usize = 0,
    reading_details: bool = true,
    failure: ?Failure = null,

    pub const Options = struct {
        observations: []Observation,
        clock: PendingOperation.ClockAnchor,
        submission_url: []const u8,
        headers: []const std.http.Header = &.{},
        tenant: []const u8,
        policy: PendingOperation.Policy,
        seed: u64,
    };

    pub const Observation = struct {
        event_id: u128,
        timeout_seconds: u32 = undefined,
        sale_window: seat.SaleWindow = undefined,
        observed_at_unix: operation.UnixSeconds = undefined,
        class_count: usize = 0,
        classes: [seat.class_count_max]ObservedClass = undefined,
    };

    pub const Failure = union(enum) {
        not_ready: seat.EventState,
        operation_failed: seat.FailureCode,
        invalid_result: anyerror,
        stopped: PendingOperation.Stop,
        shutdown,
    };

    pub fn init(allocator: std.mem.Allocator, options: *const Options) Preflight {
        assert(options.observations.len > 0);
        assert(options.observations.len <= seat.events_count_max);
        return .{
            .options = options.*,
            .arena = .init(allocator),
            .uuid_random = .init(options.seed ^ 0x03ae_a1f5_627d_4948),
            .jitter = .init(options.seed ^ 0x63a2_9b7e_8d01_f52c),
        };
    }

    pub fn deinit(self: *Preflight) void {
        if (self.pending) |*pending| pending.deinit();
        self.arena.deinit();
    }

    pub fn command(self: *const Preflight) seat.Command {
        const event_id = self.options.observations[self.checked].event_id;
        return if (self.reading_details) .{ .get_event = event_id } else .{ .check_seats = event_id };
    }

    pub fn step(self: *Preflight, event: *const Scheduler.Event) !Scheduler.Action {
        assert(event.id == 0);
        if (self.failure != null or self.checked == self.options.observations.len) {
            assert(event.kind == .shutdown);
            return .stop;
        }
        assert(self.checked < self.options.observations.len);
        const workload = event.workload.?;
        defer _ = self.arena.reset(.free_all);
        if (self.pending == null) {
            if (event.draining or event.kind == .shutdown) {
                self.failure = .shutdown;
                return .stop;
            }
            assert(!event.wait_for_pending);
            var policy = self.options.policy;
            policy.recovery = null;
            policy.clock = self.options.clock;
            self.pending = try start_command(&self.arena, &self.command(), self.uuid_random.random(), .{
                .submission_url = self.options.submission_url,
                .headers = self.options.headers,
                .tenant = self.options.tenant,
                .started_at = event.now,
                .policy = policy,
            });
            workload.start_operation();
        }
        const decision = try self.pending.?.advance(self.arena.allocator(), event, self.jitter.random());
        switch (decision) {
            .action => |action| return action,
            .result => |*result| self.accept(result, event.now) catch |err| {
                self.failure = .{ .invalid_result = err };
            },
            .stopped => |stopped| self.failure = .{ .stopped = stopped },
        }
        workload.finish_operation(self.needs_recovery());
        // Preserve the submitted identity and original bytes until the caller reports failure.
        if (self.failure != null) return .stop;
        self.pending.?.deinit();
        self.pending = null;
        if (self.checked == self.options.observations.len) return .stop;
        return .{ .wake_at = event.now };
    }

    pub fn needs_recovery(self: *const Preflight) bool {
        return switch (self.failure orelse return false) {
            .stopped => |stop| stop.unresolved,
            .invalid_result => true,
            else => false,
        };
    }

    fn accept(self: *Preflight, result: *const operation.Completion, now: http.Time) !void {
        if (result.* == .failure) {
            try seat.validate_completion(result);
            const code = result.failure.object.get("code").?.string;
            self.failure = .{ .operation_failed = std.meta.stringToEnum(seat.FailureCode, code).? };
            return;
        }
        const observation = &self.options.observations[self.checked];
        if (self.reading_details) {
            const payload = &result.success;
            if (try seat.validate_get_event_payload(payload) != observation.event_id)
                return error.MismatchedEvent;
            const state = std.meta.stringToEnum(seat.EventState, payload.object.get("state").?.string).?;
            if (state != .ready) {
                self.failure = .{ .not_ready = state };
                return;
            }
            observation.timeout_seconds = @intCast(payload.object.get("timeout_seconds").?.integer);
            observation.sale_window = .{
                .starts_at = @intCast(payload.object.get("sale_starts_at").?.integer),
                .ends_at = @intCast(payload.object.get("sale_ends_at").?.integer),
            };
            observation.class_count = try read_classes(payload, &observation.classes);
        } else {
            try observe_availability(result, observation.event_id, observation.classes[0..observation.class_count]);
            observation.observed_at_unix = @intCast(@divFloor(self.options.clock.unix_at(now), ns_per_s));
            self.checked += 1;
        }
        self.reading_details = !self.reading_details;
    }
};

const CommandOptions = struct {
    submission_url: []const u8,
    headers: []const std.http.Header,
    tenant: []const u8,
    started_at: http.Time,
    policy: PendingOperation.Policy,
};

fn start_command(
    arena: *std.heap.ArenaAllocator,
    command: *const seat.Command,
    random: std.Random,
    options: CommandOptions,
) !PendingOperation {
    var bytes: [16]u8 = undefined;
    random.bytes(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
    const uuid = operation.uuidToString(std.mem.readInt(u128, &bytes, .big), &uuid_buffer);
    const request = try std.json.Stringify.valueAlloc(arena.allocator(), .{
        .id = uuid,
        .name = "SeatReservation",
        .body = command.*,
    }, .{});
    return PendingOperation.init(arena.child_allocator, &.{
        .submission_url = options.submission_url,
        .headers = options.headers,
        .tenant = options.tenant,
        .request = request,
        .started_at = options.started_at,
        .policy = options.policy,
    });
}

fn read_classes(payload: *const std.json.Value, saved: *[seat.class_count_max]ObservedClass) !usize {
    const classes = payload.object.get("classes").?.object;
    assert(classes.count() <= saved.len);
    for (classes.keys(), classes.values(), saved[0..classes.count()]) |tag, total, *class| {
        class.* = .{ .tag = try seat.Tag.init(tag), .total = try seat.positive_u32(total) };
    }
    return classes.count();
}

fn observe_availability(
    result: *const operation.Completion,
    event_id: u128,
    saved: []ObservedClass,
) !void {
    const payload = &result.success;
    try seat.exact_fields(payload, &.{ "event_id", "classes" });
    try seat.validate_completion(result);
    if (try uuid_field(payload, "event_id") != event_id) return error.MismatchedEvent;
    const classes = payload.object.get("classes").?.object;
    assert(saved.len > 0);
    if (classes.count() != saved.len) return error.MismatchedClasses;
    for (saved) |*class| {
        const entry = classes.get(class.tag.slice()) orelse return error.MismatchedClasses;
        if (try seat.positive_u32(entry.object.get("total").?) != class.total)
            return error.MismatchedClasses;
        class.available = @intCast(entry.object.get("available").?.integer);
    }
}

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
