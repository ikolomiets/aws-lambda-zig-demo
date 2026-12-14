//! Host terminal entry point for offline Seat Reservation visits.
const std = @import("std");
const http = @import("load_http");
const operation = @import("operation");
const seat = @import("seat_reservation");
const simulator = @import("seat_simulator");
const Preferences = simulator.Preferences;
const Visit = simulator.Visit;
const VisitPolicy = simulator.VisitPolicy;
const VirtualOperations = simulator.VirtualOperations;
const Fault = VirtualOperations.Fault;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Scheduler = http.Scheduler;
const Model = @FieldType(Scheduler.Config, "model");
const assert = std.debug.assert;
const ns_per_s = std.time.ns_per_s;
const default_event_id = 1;
const default_classes = [_]seat.EventClass{.{
    .tag = seat.Tag.init("general") catch unreachable,
    .total = 100,
    .tb_account_id = 3,
}};
const tenant = "seat-simulator";
const submission_url = "https://seat-simulator.example.test/operations";
const event_argument_count_max = 2 + 4 * seat.class_count_max + 3 + 4 + 3;
const argument_count_max = 1 + 2 * std.enums.values(Option).len +
    seat.events_count_max * event_argument_count_max + 2 * VirtualOperations.fault_count_max +
    3 * (Preferences.class_count_max + Preferences.party_count_max) + 2 * phase_count_max;
const phase_count_max = 128;
const capacity_max = 10_000;
const slots_max = 1024;
const default_phase: PhaseSpec = .{
    .duration_ns = 60 * ns_per_s,
    .demand = .{ .start = 1 },
    .routes = .{
        .{ .rate = .{ .start = 10 }, .burst = 20 },
        .{ .rate = .{ .start = 50 }, .burst = 100 },
    },
};
const usage =
    \\Usage
    \\  seat-simulator [scripted] [options]
    \\  seat-simulator [scripted] --help
    \\
    \\Simulate Seat Reservation visits with virtual time and shared inventory.
    \\  --seed N                     Scripted seed (default 1)
    \\  --user-id-offset N           Synthetic user ID (default 0)
    \\  --start-unix N               Virtual start in UTC Unix seconds (default 1700000000)
    \\  --http-delay DURATION        Delay each HTTP reply (default 0ns)
    \\  --completion-delay DURATION  Delay each terminal Operation Result (default 0ns)
    \\
    \\Workload profile
    \\  --model closed|open          Closed population or open starts per second (default closed).
    \\  --capacity N                Participant records (default 1, maximum 10000).
    \\  --slots N                   Concurrent HTTP attempts (default 1, maximum 1024).
    \\  --max-pending N             Positive pending Operation cap (default capacity).
    \\  --max-unresolved N          Enter drain after N unresolved Operations (default 10).
    \\  --max-attempts N            Positive HTTP attempt ceiling for the run (default 1000).
    \\  --warmup-phase SPEC         Run before all active phases (repeatable).
    \\  --phase SPEC                Run an active phase (repeatable).
    \\  SPEC is DURATION,DEMAND,POST_RATE,POST_BURST,GET_RATE,GET_BURST.
    \\  Demand and rates accept whole numbers or START..END ramps. Zero rates pause dispatch.
    \\  Default active phase: 60s,1,10,20,50,100. At most 128 phases including warm-up.
    \\  --drain DURATION            Observe pending Operations for up to 60s by default (0s skips).
    \\  --drain-get-rate N          GETs per second during drain (default 50, 0 pauses).
    \\  --drain-get-burst N         Positive GET burst during drain (default 100).
    \\
    \\Repeatable fixture options
    \\  --event-id UUID              Declare and allow a Seat Event.
    \\  --inventory UUID TAG COUNT   Set one Seat Class and its capacity. Quote tags with spaces.
    \\  --hold-seconds UUID N        Set the hold duration in seconds once per Event.
    \\  --sale-window UUID START END Set the sale window in UTC Unix seconds once per Event.
    \\
    \\Eventgoer preferences
    \\  --entry-weights LIST,DIRECT  Set entry weights (default 40,60).
    \\  --event-weight UUID WEIGHT   Override an Event weight (repeatable, default 1 per Event).
    \\  --class-weight TAG WEIGHT    Set class weights (repeatable, quote the full tag).
    \\  --party-weight SIZE WEIGHT   Set party weights (repeatable, default size 1).
    \\  --max-class-switches N       Limit alternate class choices (default 1, maximum 30).
    \\
    \\Eventgoer decisions
    \\  --available-weights RESERVE,REFRESH,LEAVE  Default 65,20,15.
    \\  --reserved-weights CONFIRM,ABANDON,LATE    Default 75,15,10.
    \\  --max-refreshes N           Limit refreshes per visit (default 2).
    \\  --max-steps N               Limit Operations started per visit (default 16).
    \\  --visit-timeout DURATION    Limit time for new decisions per visit (default 120s).
    \\  --browse-delay DELAY        Before the first seat check (default 1s..5s).
    \\  --refresh-delay DELAY       Before a fresh seat check (default 1s..5s).
    \\  --confirm-delay DELAY       Before prompt confirmation (default 2s..15s).
    \\  --idle-delay DELAY          Between closed visits, with a positive minimum (default 1s).
    \\  --expiry-delay DELAY        Extra wait after the full hold duration (default 1s).
    \\
    \\Operation policy (per Operation)
    \\  --admission-timeout DURATION    Time to dispatch the first POST (default 10s).
    \\  --observation-timeout DURATION  Time from first POST dispatch (default 60s).
    \\  --attempt-timeout DURATION      Time for one HTTP attempt (default 5s).
    \\  --poll-interval DURATION        Time between healthy polls (default 1s).
    \\  --poll-jitter DURATION          Maximum extra healthy poll delay (default 0ns).
    \\  --backoff-initial DURATION      Initial retry backoff (default 2s).
    \\  --backoff-max DURATION          Maximum retry backoff interval (default 10s).
    \\  --max-posts N                   POST attempt budget (default 3).
    \\  --max-gets N                    GET attempt budget (default 60).
    \\  --reserve-recovery on|off       Allow one uncertain Reserve recovery POST (default on).
    \\  --recovery-grace DURATION       Earliest recovery after ambiguous dispatch (default 3s).
    \\
    \\Scripted faults (repeatable, one-based per selector kind)
    \\  --fault throttle-post:N     Return 429 on the Nth dispatched POST.
    \\  --fault throttle-get:N      Return 429 on the Nth dispatched GET.
    \\  --fault lose-reserve:N       Drop the reply after placing the Nth new Reserve hold.
    \\
    \\Reproduce a lost Reserve reply and its recovery POST with this command.
    \\  seat-simulator scripted --fault lose-reserve:1 --completion-delay 6s \
    \\    --entry-weights 0,1 --available-weights 1,0,0 --reserved-weights 1,0,0 \
    \\    --browse-delay 0ns --confirm-delay 0ns --idle-delay 60s
    \\
    \\Weights are unsigned integers. Zero excludes a choice.
    \\Class weights default to equal. With explicit weights, only specified tags are eligible.
    \\
    \\Use lowercase UUIDs and durations with ns, us, ms or s units.
    \\A delay accepts a fixed duration or an inclusive MIN..MAX range, with units on both ends.
    \\Without --event-id, the Event ID is 00000000-0000-0000-0000-000000000001.
    \\Each Event defaults to 100 general seats, a 30-second hold and the widest sale window.
    \\Inventory entries replace the default inventory for their Event.
    \\
;

const Settings = struct {
    seed: u64 = 1,
    user_id_offset: u64 = 0,
    start_unix: operation.UnixSeconds = 1_700_000_000,
    http_delay_ns: u64 = 0,
    completion_delay_ns: u64 = 0,
    model: Model = .closed,
    capacity: u32 = 1,
    slots: u32 = 1,
    pending_max: ?u32 = null,
    unresolved_max: u64 = 10,
    attempts_max: u64 = 1_000,
    warmup_phases: std.ArrayList(PhaseSpec) = .empty,
    active_phases: std.ArrayList(PhaseSpec) = .empty,
    drain_ns: u64 = 60 * ns_per_s,
    drain_routes: [2]Scheduler.Budget = .{
        .{ .rate = .{ .start = 0 }, .burst = 1 },
        default_phase.routes[1],
    },
    fixtures: std.ArrayList(Fixture) = .empty,
    party_weights: std.ArrayList(Preferences.PartyWeight) = .empty,
    faults: std.ArrayList(Fault) = .empty,
    preferences: Preferences = .{ .events = &.{} },
    visit_policy: VisitPolicy = .{},
    operation_policy: @FieldType(simulator.Visit.Options, "policy") = .{
        .routes = .{ .post = 0, .get = 1 },
        .admission_timeout_ns = 10 * ns_per_s,
        .observation_timeout_ns = 60 * ns_per_s,
        .attempt_timeout_ns = 5 * ns_per_s,
        .poll_interval_ns = ns_per_s,
        .backoff_initial_ns = 2 * ns_per_s,
        .backoff_max_ns = 10 * ns_per_s,
        .post_count_max = 3,
        .get_count_max = 60,
        .recovery = .{ .grace_ns = 3 * ns_per_s },
    },
    reserve_recovery: bool = true,
};

const PhaseSpec = struct {
    duration_ns: u64,
    demand: Scheduler.Ramp,
    routes: [2]Scheduler.Budget,
};

const Profile = struct {
    phases: []const Scheduler.Phase,
    drain_index: usize,
    warmup_count: usize,
    operation_count_max: u32,
};

const Fixture = struct {
    id: u128,
    classes: std.ArrayList(seat.EventClass) = .empty,
    hold_seconds: ?u32 = null,
    sale_window: ?seat.SaleWindow = null,
    weight: ?u64 = null,
};

const Option = enum {
    @"--seed",
    @"--user-id-offset",
    @"--start-unix",
    @"--http-delay",
    @"--completion-delay",
    @"--model",
    @"--capacity",
    @"--slots",
    @"--max-pending",
    @"--max-unresolved",
    @"--max-attempts",
    @"--warmup-phase",
    @"--phase",
    @"--drain",
    @"--drain-get-rate",
    @"--drain-get-burst",
    @"--event-id",
    @"--inventory",
    @"--hold-seconds",
    @"--sale-window",
    @"--event-weight",
    @"--class-weight",
    @"--party-weight",
    @"--entry-weights",
    @"--max-class-switches",
    @"--available-weights",
    @"--reserved-weights",
    @"--max-refreshes",
    @"--max-steps",
    @"--visit-timeout",
    @"--browse-delay",
    @"--refresh-delay",
    @"--confirm-delay",
    @"--idle-delay",
    @"--expiry-delay",
    @"--admission-timeout",
    @"--observation-timeout",
    @"--attempt-timeout",
    @"--poll-interval",
    @"--poll-jitter",
    @"--backoff-initial",
    @"--backoff-max",
    @"--max-posts",
    @"--max-gets",
    @"--reserve-recovery",
    @"--recovery-grace",
    @"--fault",

    fn value_count(option: Option) usize {
        return switch (option) {
            .@"--hold-seconds", .@"--event-weight", .@"--class-weight", .@"--party-weight" => 2,
            .@"--inventory", .@"--sale-window" => 3,
            else => 1,
        };
    }
};

const OptionsIterator = struct {
    remaining: []const []const u8,

    fn next(iterator: *OptionsIterator) !?struct { option: Option, values: []const []const u8 } {
        if (iterator.remaining.len == 0) return null;
        const option = std.meta.stringToEnum(Option, iterator.remaining[0]) orelse
            return error.UnknownOption;
        const end = 1 + option.value_count();
        if (end > iterator.remaining.len) return error.MissingOptionValue;
        const values = iterator.remaining[1..end];
        iterator.remaining = iterator.remaining[end..];
        return .{ .option = option, .values = values };
    }
};

pub fn main(init: std.process.Init) u8 {
    var stdout_buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    execute(init, &stdout.interface) catch |err| {
        var stderr_buffer: [256]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &stderr_buffer);
        stderr.interface.print("seat-simulator: {s}. See --help for usage.\n", .{
            @errorName(err),
        }) catch return 2;
        stderr.interface.flush() catch return 2;
        return 2;
    };
    return 0;
}

fn execute(init: std.process.Init, stdout: *Writer) !void {
    var arguments: std.ArrayList([]const u8) = .empty;
    defer arguments.deinit(init.gpa);
    var iterator = std.process.Args.Iterator.init(init.minimal.args);
    _ = iterator.next();
    while (iterator.next()) |argument| {
        if (arguments.items.len == argument_count_max) return error.TooManyArguments;
        try arguments.append(init.gpa, argument);
    }
    try run(init.gpa, arguments.items, stdout);
    try stdout.flush();
}

/// Run the CLI with arguments after the executable name.
pub fn run(allocator: Allocator, arguments: []const []const u8, stdout: *Writer) !void {
    if (arguments.len > argument_count_max) return error.TooManyArguments;
    const options = if (arguments.len > 0 and std.mem.eql(u8, arguments[0], "scripted"))
        arguments[1..]
    else
        arguments;
    if (options.len == 1 and std.mem.eql(u8, options[0], "--help")) return stdout.writeAll(usage);
    if (options.len > 0 and !std.mem.startsWith(u8, options[0], "--")) return error.UnsupportedMode;

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var settings = try parse_settings(arena.allocator(), options);
    const profile = try prepare_profile(arena.allocator(), &settings);
    const events = try prepare_events(arena.allocator(), &settings);
    const event_weights = try arena.allocator().alloc(Preferences.EventWeight, events.len);
    for (settings.fixtures.items, event_weights) |*fixture, *weight| {
        weight.* = .{ .event_id = fixture.id, .weight = fixture.weight orelse 1 };
    }
    settings.preferences.events = event_weights;
    if (settings.party_weights.items.len > 0) {
        settings.preferences.parties = settings.party_weights.items;
    }
    try run_scripted(allocator, &settings, &profile, events, stdout);
}

fn parse_settings(arena: Allocator, arguments: []const []const u8) !Settings {
    var settings: Settings = .{};
    var seen: std.EnumSet(Option) = .empty;
    var iterator: OptionsIterator = .{ .remaining = arguments };
    while (try iterator.next()) |entry| {
        switch (entry.option) {
            .@"--event-id" => {
                if (settings.fixtures.items.len == seat.events_count_max) {
                    return error.TooManyEvents;
                }
                const id = try seat.canonical_uuid(entry.values[0]);
                if (find_fixture(settings.fixtures.items, id) != null) return error.DuplicateEvent;
                try settings.fixtures.append(arena, .{ .id = id });
            },
            .@"--inventory", .@"--hold-seconds", .@"--sale-window", .@"--event-weight" => {},
            .@"--class-weight", .@"--party-weight" => {
                try apply_preference(arena, &settings, entry.option, entry.values);
            },
            .@"--fault" => {
                if (settings.faults.items.len == VirtualOperations.fault_count_max)
                    return error.TooManyFaults;
                try settings.faults.append(arena, try parse_fault(entry.values[0]));
            },
            .@"--warmup-phase", .@"--phase" => {
                if (settings.warmup_phases.items.len + settings.active_phases.items.len ==
                    phase_count_max) return error.TooManyPhases;
                const phases = if (entry.option == .@"--warmup-phase")
                    &settings.warmup_phases
                else
                    &settings.active_phases;
                try phases.append(arena, try parse_phase(entry.values[0]));
            },
            else => {
                if (seen.contains(entry.option)) return error.DuplicateOption;
                seen.insert(entry.option);
                try apply_singleton(&settings, entry.option, entry.values[0]);
            },
        }
    }
    try settings.operation_policy.validate(.submit);
    if (!settings.reserve_recovery) settings.operation_policy.recovery = null;
    if (settings.fixtures.items.len == 0) {
        try settings.fixtures.append(arena, .{ .id = default_event_id });
    }

    // Resolve fixture options after declarations so their argument order can vary.
    iterator = .{ .remaining = arguments };
    while (try iterator.next()) |entry| switch (entry.option) {
        .@"--inventory", .@"--hold-seconds", .@"--sale-window", .@"--event-weight" => {
            const id = try seat.canonical_uuid(entry.values[0]);
            const fixture = find_fixture(settings.fixtures.items, id) orelse
                return error.UnknownFixtureEvent;
            try apply_fixture_option(arena, fixture, entry.option, entry.values[1..]);
        },
        else => {},
    };
    return settings;
}

fn apply_singleton(settings: *Settings, option: Option, value: []const u8) !void {
    const visit_policy = &settings.visit_policy;
    const policy = &settings.operation_policy;
    switch (option) {
        .@"--seed" => settings.seed = try decimal(u64, value),
        .@"--drain" => settings.drain_ns = try duration_ns(value),
        .@"--drain-get-rate" => settings.drain_routes[1].rate.start = try decimal(u32, value),
        .@"--drain-get-burst" => {
            const burst = try decimal(u32, value);
            if (burst == 0) return error.InvalidPhase;
            settings.drain_routes[1].burst = burst;
        },
        .@"--user-id-offset" => settings.user_id_offset = try decimal(u64, value),
        .@"--start-unix" => settings.start_unix = try unix_seconds(value),
        .@"--http-delay" => settings.http_delay_ns = try duration_ns(value),
        .@"--completion-delay" => settings.completion_delay_ns = try duration_ns(value),
        .@"--model" => settings.model = std.meta.stringToEnum(Model, value) orelse
            return error.InvalidModel,
        .@"--capacity" => settings.capacity = try decimal(u32, value),
        .@"--slots" => settings.slots = try decimal(u32, value),
        .@"--max-pending" => settings.pending_max = try decimal(u32, value),
        .@"--max-unresolved" => settings.unresolved_max = try decimal(u64, value),
        .@"--max-attempts" => settings.attempts_max = try decimal(u64, value),
        .@"--entry-weights" => {
            settings.preferences.entry_weights = parse_weights(2, value) catch
                return error.InvalidEntryWeights;
        },
        .@"--max-class-switches" => settings.preferences.class_switches_max = try decimal(u32, value),
        .@"--available-weights" => visit_policy.available_weights = try parse_weights(3, value),
        .@"--reserved-weights" => visit_policy.reserved_weights = try parse_weights(3, value),
        .@"--max-refreshes" => visit_policy.refreshes_max = try decimal(u32, value),
        .@"--max-steps" => visit_policy.steps_max = try decimal(u32, value),
        .@"--visit-timeout" => visit_policy.visit_timeout_ns = try duration_ns(value),
        .@"--browse-delay" => visit_policy.browse_delay = try parse_delay(value),
        .@"--refresh-delay" => visit_policy.refresh_delay = try parse_delay(value),
        .@"--confirm-delay" => visit_policy.confirm_delay = try parse_delay(value),
        .@"--idle-delay" => visit_policy.idle_delay = try parse_delay(value),
        .@"--expiry-delay" => visit_policy.expiry_delay = try parse_delay(value),
        .@"--admission-timeout" => policy.admission_timeout_ns = try duration_ns(value),
        .@"--observation-timeout" => policy.observation_timeout_ns = try duration_ns(value),
        .@"--attempt-timeout" => policy.attempt_timeout_ns = try duration_ns(value),
        .@"--poll-interval" => policy.poll_interval_ns = try duration_ns(value),
        .@"--poll-jitter" => policy.poll_jitter_ns = try duration_ns(value),
        .@"--backoff-initial" => policy.backoff_initial_ns = try duration_ns(value),
        .@"--backoff-max" => policy.backoff_max_ns = try duration_ns(value),
        .@"--max-posts" => policy.post_count_max = try decimal(u32, value),
        .@"--max-gets" => policy.get_count_max = try decimal(u32, value),
        .@"--reserve-recovery" => {
            const recovery = std.meta.stringToEnum(enum { on, off }, value) orelse
                return error.InvalidReserveRecovery;
            settings.reserve_recovery = recovery == .on;
        },
        .@"--recovery-grace" => policy.recovery.?.grace_ns = try duration_ns(value),
        else => unreachable,
    }
}

fn parse_fault(value: []const u8) !Fault {
    const kinds = std.StaticStringMap(Fault.Kind).initComptime(.{
        .{ "throttle-post", .throttle_post },
        .{ "throttle-get", .throttle_get },
        .{ "lose-reserve", .lose_reserve },
    });
    const separator = std.mem.indexOfScalar(u8, value, ':') orelse return error.InvalidFaultSelector;
    const kind = kinds.get(value[0..separator]) orelse return error.InvalidFaultSelector;
    const occurrence = decimal(u32, value[separator + 1 ..]) catch return error.InvalidFaultSelector;
    if (occurrence == 0) return error.InvalidFaultSelector;
    return .{ .kind = kind, .occurrence = occurrence };
}

fn apply_preference(
    arena: Allocator,
    settings: *Settings,
    option: Option,
    values: []const []const u8,
) !void {
    assert(values.len == 2);
    const weight = try decimal(u64, values[1]);
    switch (option) {
        .@"--class-weight" => {
            const weights = &settings.preferences.classes;
            if (weights.count() == Preferences.class_count_max) {
                return error.TooManyClassWeights;
            }
            _ = try seat.Tag.init(values[0]);
            const entry = try weights.getOrPut(arena, values[0]);
            if (entry.found_existing) return error.DuplicateClassWeight;
            entry.value_ptr.* = weight;
        },
        .@"--party-weight" => {
            if (settings.party_weights.items.len == Preferences.party_count_max) {
                return error.TooManyPartyWeights;
            }
            const quantity = try decimal(u32, values[0]);
            try settings.party_weights.append(arena, .{ .quantity = quantity, .weight = weight });
        },
        else => unreachable,
    }
}

fn parse_weights(comptime count: usize, value: []const u8) ![count]u64 {
    var fields = std.mem.splitScalar(u8, value, ',');
    var weights: [count]u64 = undefined;
    for (&weights) |*weight| {
        const text = fields.next() orelse return error.InvalidDecisionWeights;
        weight.* = decimal(u64, text) catch return error.InvalidDecisionWeights;
    }
    if (fields.next() != null) return error.InvalidDecisionWeights;
    return weights;
}

fn find_fixture(fixtures: []Fixture, id: u128) ?*Fixture {
    for (fixtures) |*fixture| {
        if (fixture.id == id) return fixture;
    }
    return null;
}

fn apply_fixture_option(
    arena: Allocator,
    fixture: *Fixture,
    option: Option,
    values: []const []const u8,
) !void {
    switch (option) {
        .@"--inventory" => {
            const classes = &fixture.classes;
            if (classes.items.len == seat.class_count_max) return error.TooManySeatClasses;
            const tag = try seat.Tag.init(values[0]);
            for (classes.items) |*class| {
                if (std.mem.eql(u8, class.tag.slice(), tag.slice())) {
                    return error.DuplicateSeatClass;
                }
            }
            const total = decimal(u32, values[1]) catch return error.InvalidSeatCount;
            if (total == 0) return error.InvalidSeatCount;
            // Virtual account IDs are unique within an Event and begin after its two accounts.
            try classes.append(arena, .{
                .tag = tag,
                .total = total,
                .tb_account_id = 3 + classes.items.len,
            });
        },
        .@"--hold-seconds" => {
            if (fixture.hold_seconds != null) return error.DuplicateHoldSeconds;
            const seconds = decimal(u32, values[0]) catch return error.InvalidHoldSeconds;
            if (seconds == 0) return error.InvalidHoldSeconds;
            fixture.hold_seconds = seconds;
        },
        .@"--sale-window" => {
            if (fixture.sale_window != null) return error.DuplicateSaleWindow;
            const window: seat.SaleWindow = .{
                .starts_at = try unix_seconds(values[0]),
                .ends_at = try unix_seconds(values[1]),
            };
            try window.validate();
            fixture.sale_window = window;
        },
        .@"--event-weight" => {
            if (fixture.weight != null) return error.DuplicateEventWeight;
            fixture.weight = try decimal(u64, values[0]);
        },
        else => unreachable,
    }
}

fn prepare_events(arena: Allocator, settings: *Settings) ![]const seat.Event {
    assert(settings.fixtures.items.len > 0);
    const events = try arena.alloc(seat.Event, settings.fixtures.items.len);
    for (settings.fixtures.items, events, 1..) |*fixture, *event, ledger| {
        const classes = fixture.classes.items;
        std.mem.sort(seat.EventClass, classes, {}, class_less_than);
        event.* = .{
            .tenant = tenant,
            .event_id = fixture.id,
            .ledger = @intCast(ledger),
            .timeout_seconds = fixture.hold_seconds orelse 30,
            .description = "Scripted Seat Event",
            .created_at = settings.start_unix,
            .sale_window = fixture.sale_window orelse .{
                .starts_at = 0,
                .ends_at = seat.timestamp_max,
            },
            .capacity_account_id = 1,
            .allocation_account_id = 2,
            .classes = if (classes.len > 0) classes else &default_classes,
            .state = .ready,
        };
    }
    return events;
}

fn class_less_than(_: void, left: seat.EventClass, right: seat.EventClass) bool {
    return std.mem.order(u8, left.tag.slice(), right.tag.slice()) == .lt;
}

fn decimal(comptime T: type, text: []const u8) !T {
    if (text.len == 0 or text.len > 20) return error.InvalidNumber;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidNumber;
    }
    return std.fmt.parseInt(T, text, 10) catch error.InvalidNumber;
}

fn unix_seconds(text: []const u8) !operation.UnixSeconds {
    const seconds = decimal(operation.UnixSeconds, text) catch return error.InvalidTimestamp;
    if (seconds > seat.timestamp_max) return error.InvalidTimestamp;
    return seconds;
}

fn duration_ns(text: []const u8) !u64 {
    if (text.len > 22) return error.InvalidDuration;
    const units = .{
        .{ "ns", 1 },
        .{ "us", std.time.ns_per_us },
        .{ "ms", std.time.ns_per_ms },
        .{ "s", ns_per_s },
    };
    inline for (units) |unit| {
        if (std.mem.endsWith(u8, text, unit[0])) {
            const magnitude = decimal(u64, text[0 .. text.len - unit[0].len]) catch
                return error.InvalidDuration;
            return std.math.mul(u64, magnitude, unit[1]) catch error.InvalidDuration;
        }
    }
    return error.InvalidDuration;
}

fn parse_delay(text: []const u8) !VisitPolicy.Delay {
    if (std.mem.find(u8, text, "..")) |split| {
        return .{
            .min_ns = try duration_ns(text[0..split]),
            .max_ns = try duration_ns(text[split + 2 ..]),
        };
    }
    return .fixed(try duration_ns(text));
}

fn parse_phase(text: []const u8) !PhaseSpec {
    var fields = std.mem.splitScalar(u8, text, ',');
    const duration = try duration_ns(fields.next().?);
    if (duration == 0) return error.InvalidPhase;
    const demand = try parse_ramp(fields.next() orelse return error.InvalidPhase);
    var routes: [2]Scheduler.Budget = undefined;
    for (&routes) |*route| {
        const rate = try parse_ramp(fields.next() orelse return error.InvalidPhase);
        const burst = try decimal(u32, fields.next() orelse return error.InvalidPhase);
        if (burst == 0) return error.InvalidPhase;
        route.* = .{ .rate = rate, .burst = burst };
    }
    if (fields.next() != null) return error.InvalidPhase;
    return .{ .duration_ns = duration, .demand = demand, .routes = routes };
}

fn parse_ramp(text: []const u8) !Scheduler.Ramp {
    if (std.mem.find(u8, text, "..")) |split| {
        return .{
            .start = try decimal(u32, text[0..split]),
            .end = try decimal(u32, text[split + 2 ..]),
        };
    }
    return .{ .start = try decimal(u32, text) };
}

fn prepare_profile(arena: Allocator, settings: *const Settings) !Profile {
    if (settings.capacity == 0 or settings.capacity > capacity_max) return error.InvalidCapacity;
    if (settings.slots == 0 or settings.slots > slots_max) return error.InvalidSlotCount;
    if (settings.pending_max == 0 or settings.unresolved_max == 0 or settings.attempts_max == 0)
        return error.InvalidWorkloadLimits;
    _ = std.math.add(u64, settings.user_id_offset, settings.capacity - 1) catch
        return error.UserIdRangeOverflow;

    const warmup = settings.warmup_phases.items;
    const active = if (settings.active_phases.items.len > 0)
        settings.active_phases.items
    else
        &.{default_phase};
    const count = warmup.len + active.len;
    if (count > phase_count_max) return error.TooManyPhases;
    const phases = try arena.alloc(Scheduler.Phase, count + @intFromBool(settings.drain_ns > 0));
    var duration: u64 = settings.drain_ns;
    if (settings.drain_ns > 0) {
        phases[count] = .{
            .duration_ns = settings.drain_ns,
            .demand = .{ .start = 0 },
            .routes = &settings.drain_routes,
        };
    }
    var post_area_twice: u128 = 0;
    const demand_max = if (settings.model == .closed) settings.capacity else ns_per_s;
    for (phases[0..count], 0..) |*phase, index| {
        const spec = if (index < warmup.len) &warmup[index] else &active[index - warmup.len];
        if (@max(spec.demand.start, spec.demand.end orelse spec.demand.start) > demand_max)
            return error.InvalidDemand;
        duration = std.math.add(u64, duration, spec.duration_ns) catch return error.ProfileTooLong;
        phase.* = .{ .duration_ns = spec.duration_ns, .demand = spec.demand, .routes = &spec.routes };
        const rate = spec.routes[0].rate;
        post_area_twice += (@as(u128, rate.start) + (rate.end orelse rate.start)) * spec.duration_ns;
    }
    const last_second = @divFloor(duration - 1, ns_per_s);
    if (settings.start_unix + @as(i96, last_second) > seat.timestamp_max)
        return error.ProfileTooLong;

    // Distinct Operations and recovery records are bounded by the initial POST credit
    // plus the integral of all POST rates. Later phases carry credit without granting a burst.
    const token_twice = 2 * ns_per_s;
    const post_count_max = phases[0].routes[0].burst + post_area_twice / token_twice;
    return .{
        .phases = phases,
        .drain_index = count,
        .warmup_count = warmup.len,
        .operation_count_max = std.math.cast(u32, @min(post_count_max, settings.attempts_max)) orelse return error.PostBudgetTooLarge,
    };
}

const Participant = struct {
    visit: Visit,
    uuid_random: std.Random.Xoshiro256,
    attempts: [2]u64 = @splat(0),
};

fn run_scripted(
    allocator: Allocator,
    settings: *const Settings,
    profile: *const Profile,
    events: []const seat.Event,
    stdout: *Writer,
) !void {
    assert(events.len > 0);
    var recovery_records: std.ArrayList(Visit.RecoveryRecord) = .empty;
    defer {
        for (recovery_records.items) |record| allocator.free(record.request);
        recovery_records.deinit(allocator);
    }
    const participants = try allocator.alloc(Participant, settings.capacity);
    defer allocator.free(participants);
    var initialized: usize = 0;
    defer for (participants[0..initialized]) |*participant| participant.visit.deinit();
    for (participants, 0..) |*participant, id| {
        try init_participant(allocator, settings, id, participant, &recovery_records);
        initialized += 1;
    }
    var peer = try simulator.VirtualOperations.init(allocator, &.{
        .submission_url = submission_url,
        .tenant = tenant,
        .events = events,
        .epoch_seconds = settings.start_unix,
        .operation_count_max = profile.operation_count_max,
        .reply_delay_ns = settings.http_delay_ns,
        .terminal_delay_ns = settings.completion_delay_ns,
        .faults = settings.faults.items,
    });
    defer peer.deinit();
    var backend = try http.Backend.scripted_provider(allocator, settings.slots, peer.reply_provider());
    defer {
        backend.close();
        backend.deinit();
    }
    const inventory = try allocator.alloc([seat.class_count_max]u32, if (profile.warmup_count > 0)
        events.len
    else
        0);
    defer allocator.free(inventory);
    var report: Report = .{
        .participants = participants,
        .peer = &peer,
        .warmup_count = profile.warmup_count,
        .warmup_inventory = inventory,
        .stdout = stdout,
    };
    var workload: Scheduler.Workload = .{
        .pending_max = settings.pending_max orelse settings.capacity,
        .unresolved_max = settings.unresolved_max,
        .attempts_max = settings.attempts_max,
    };
    var scheduler = try Scheduler.init(allocator, &backend, &.{
        .capacity = settings.capacity,
        .response_bytes = operation.output_size_max,
        .model = settings.model,
        .phases = profile.phases,
        .drain_index = profile.drain_index,
        .workload = &workload,
        .phase_observer = if (profile.warmup_count > 0)
            .{ .context = &report, .on_change = Report.phase_changed }
        else
            null,
    });
    defer scheduler.deinit();
    try scheduler.run(&report);
    try report.write_warmup();
    const totals = report.totals(&scheduler);
    assert(totals.outcomes == totals.arrivals);
    try totals.since(&report.warmup).write(stdout, "active");
    assert(totals.posts + totals.gets == workload.attempts);
    assert(recovery_records.items.len == workload.unresolved);
    try stdout.print("profile peak_participants={d} peak_slots={d} peak_pending={d}" ++
        " attempts={d} unresolved={d} stop_reason={s}\n", .{
        scheduler.stats.peak_active,
        scheduler.stats.peak_in_flight,
        workload.peak_pending,
        workload.attempts,
        workload.unresolved,
        @tagName(scheduler.stop_reason),
    });
}

fn init_participant(
    allocator: Allocator,
    settings: *const Settings,
    id: usize,
    participant: *Participant,
    recovery_records: *std.ArrayList(Visit.RecoveryRecord),
) !void {
    // Keep the UUID generator in its final location and independent of decision streams.
    var user_seed: std.Random.SplitMix64 = .init(settings.user_id_offset + @as(u64, @intCast(id)));
    participant.* = .{ .visit = undefined, .uuid_random = .init(settings.seed ^ user_seed.next()) };
    participant.visit = try Visit.init(allocator, &.{
        .id = id,
        .seed = settings.seed,
        .user_id_offset = settings.user_id_offset,
        .clock = .{ .unix_ns = @as(i96, settings.start_unix) * ns_per_s, .monotonic = 0 },
        .uuid_random = participant.uuid_random.random(),
        .submission_url = submission_url,
        .tenant = tenant,
        .credential_ref = "scripted-owner",
        .preferences = settings.preferences,
        .visit_policy = settings.visit_policy,
        .repeat_visits = true,
        .idle_between_visits = settings.model == .closed,
        .recovery_records = recovery_records,
        .policy = settings.operation_policy,
    });
}

const Report = struct {
    participants: []Participant,
    peer: *VirtualOperations,
    warmup_count: usize,
    warmup_inventory: [][seat.class_count_max]u32,
    stdout: *Writer,
    outcomes: u64 = 0,
    confirmed: u64 = 0,
    warmup: Totals = .{},
    warmup_pending: bool = false,
    warmup_captured: bool = false,

    fn phase_changed(context: *anyopaque, scheduler: *const Scheduler) void {
        const self: *Report = @ptrCast(@alignCast(context));
        if (scheduler.phase_index < self.warmup_count or self.warmup_captured) return;
        self.warmup = self.totals(scheduler);
        self.warmup_captured = true;
        self.warmup_pending = true;
        const inventory = self.peer.inventory(scheduler.phase_start);
        for (self.peer.options.events, inventory, self.warmup_inventory) |*event, *available, *saved| {
            const count = event.classes.len;
            @memcpy(saved[0..count], available[0..count]);
        }
    }

    fn write_warmup(self: *Report) !void {
        if (!self.warmup_pending) return;
        try self.warmup.write(self.stdout, "warmup");
        for (self.peer.options.events, self.warmup_inventory) |*event, *available| {
            var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
            const event_id = operation.uuidToString(event.event_id, &uuid_buffer);
            for (event.classes, available[0..event.classes.len]) |*class, count| {
                try self.stdout.print("warmup_inventory event_id={s} class=", .{event_id});
                try std.json.Stringify.value(class.tag.slice(), .{}, self.stdout);
                try self.stdout.print(" available={d} total={d}\n", .{ count, class.total });
            }
        }
        self.warmup_pending = false;
    }

    pub fn step(self: *Report, event: *const Scheduler.Event) !Scheduler.Action {
        try self.write_warmup();
        const participant = &self.participants[event.id];
        const visit = &participant.visit;
        const had_outcome = event.kind != .arrival and visit.outcome != null;
        switch (event.kind) {
            .arrival => participant.attempts = @splat(0),
            .completion => |completion| participant.attempts[completion.route] += 1,
            else => {},
        }
        const action = try visit.step(event);
        if (!had_outcome and visit.outcome != null) {
            self.outcomes += 1;
            self.confirmed += @intFromBool(visit.outcome.? == .confirmed);
            try write_outcome(
                self.stdout,
                visit,
                &participant.attempts,
                if (event.phase_index < self.warmup_count) "warmup" else "active",
            );
        }
        return action;
    }

    fn totals(self: *const Report, scheduler: *const Scheduler) Totals {
        return .{
            .arrivals = scheduler.stats.arrivals,
            .missed = scheduler.stats.missed,
            .posts = scheduler.routes[0].stats.dispatched,
            .gets = scheduler.routes[1].stats.dispatched,
            .outcomes = self.outcomes,
            .confirmed = self.confirmed,
        };
    }
};

const Totals = struct {
    arrivals: u64 = 0,
    missed: u64 = 0,
    posts: u64 = 0,
    gets: u64 = 0,
    outcomes: u64 = 0,
    confirmed: u64 = 0,

    fn since(totals: *const Totals, earlier: *const Totals) Totals {
        return .{
            .arrivals = totals.arrivals - earlier.arrivals,
            .missed = totals.missed - earlier.missed,
            .posts = totals.posts - earlier.posts,
            .gets = totals.gets - earlier.gets,
            .outcomes = totals.outcomes - earlier.outcomes,
            .confirmed = totals.confirmed - earlier.confirmed,
        };
    }

    fn write(totals: *const Totals, stdout: *Writer, label: []const u8) !void {
        try stdout.print("{s} arrivals={d} missed={d} posts={d} gets={d} outcomes={d} confirmed={d}\n", .{
            label,           totals.arrivals,  totals.missed, totals.posts, totals.gets,
            totals.outcomes, totals.confirmed,
        });
    }
};

fn write_outcome(
    stdout: *Writer,
    visit: *const Visit,
    attempts: *const [2]u64,
    period: []const u8,
) !void {
    assert(visit.outcome != null);
    const outcome = visit.outcome.?;
    var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
    try stdout.print("outcome={s} user_id={d} event_id={s} class=", .{
        @tagName(outcome),
        visit.options.user_id_offset + @as(u64, @intCast(visit.options.id)),
        if (visit.event_id) |id| operation.uuidToString(id, &uuid_buffer) else "null",
    });
    try std.json.Stringify.value(visit.selected_class(), .{}, stdout);
    try stdout.print(" operations={d} posts={d} gets={d}", .{
        visit.operations_finished, attempts[0], attempts[1],
    });
    try stdout.print(" visit={d} entry={s} contentions={d} quantity=", .{
        visit.number,
        @tagName(visit.entry),
        visit.contentions,
    });
    try std.json.Stringify.value(visit.quantity, .{}, stdout);
    try stdout.print(" period={s}", .{period});
    assert(visit.dispositions.items.len == visit.operations_finished);
    try stdout.writeAll(" dispositions=");
    for (visit.dispositions.items, 0..) |disposition, index| {
        if (index > 0) try stdout.writeByte(',');
        try stdout.writeAll(@tagName(disposition));
    }
    if (visit.late_reserve_success) try stdout.writeAll(" late_reserve_success=true");
    switch (outcome) {
        .confirmed => |id| try stdout.print(" confirmation_id={s}", .{
            operation.uuidToString(id, &uuid_buffer),
        }),
        .operation_failed => |code| try stdout.print(" code={s}", .{@tagName(code)}),
        .invalid_result => |err| try stdout.print(" reason={s}", .{@errorName(err)}),
        .operation_stopped => |stop| try stdout.print(" reason={s} unresolved={}", .{
            @tagName(stop.reason),
            stop.unresolved,
        }),
        else => {},
    }
    try stdout.writeByte('\n');
}
