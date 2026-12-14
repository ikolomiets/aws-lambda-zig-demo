//! Host terminal entry point for one offline Seat Reservation visit.
const std = @import("std");
const http = @import("load_http");
const operation = @import("operation");
const seat = @import("seat_reservation");
const simulator = @import("seat_simulator");
const Preferences = simulator.Preferences;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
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
const argument_count_max = 1 + 2 * 7 + seat.events_count_max * event_argument_count_max +
    3 * (Preferences.class_count_max + Preferences.party_count_max);
const usage =
    \\Usage
    \\  seat-simulator [scripted] [options]
    \\  seat-simulator [scripted] --help
    \\
    \\Run one offline Seat Reservation visit against virtual inventory.
    \\  --seed N                     Scripted seed (default 1)
    \\  --user-id-offset N           Synthetic user ID (default 0)
    \\  --start-unix N               Virtual start in UTC Unix seconds (default 1700000000)
    \\  --http-delay DURATION        Delay each HTTP reply (default 0ns)
    \\  --completion-delay DURATION  Delay each terminal Operation Result (default 0ns)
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
    \\Weights are unsigned integers. Zero excludes a choice.
    \\Class weights default to equal. With explicit weights, only specified tags are eligible.
    \\
    \\Use lowercase UUIDs and durations with ns, us, ms or s units.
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
    fixtures: std.ArrayList(Fixture) = .empty,
    party_weights: std.ArrayList(Preferences.PartyWeight) = .empty,
    preferences: Preferences = .{ .events = &.{} },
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
    @"--event-id",
    @"--inventory",
    @"--hold-seconds",
    @"--sale-window",
    @"--event-weight",
    @"--class-weight",
    @"--party-weight",
    @"--entry-weights",
    @"--max-class-switches",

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
    const events = try prepare_events(arena.allocator(), &settings);
    const event_weights = try arena.allocator().alloc(Preferences.EventWeight, events.len);
    for (settings.fixtures.items, event_weights) |*fixture, *weight| {
        weight.* = .{ .event_id = fixture.id, .weight = fixture.weight orelse 1 };
    }
    settings.preferences.events = event_weights;
    if (settings.party_weights.items.len > 0) {
        settings.preferences.parties = settings.party_weights.items;
    }
    try run_visit(allocator, &settings, events, stdout);
}

fn parse_settings(arena: Allocator, arguments: []const []const u8) !Settings {
    var settings: Settings = .{};
    var seen: std.EnumSet(Option) = .empty;
    var iterator: OptionsIterator = .{ .remaining = arguments };
    while (try iterator.next()) |entry| {
        const value = entry.values[0];
        switch (entry.option) {
            .@"--event-id" => {
                if (settings.fixtures.items.len == seat.events_count_max) {
                    return error.TooManyEvents;
                }
                const id = try seat.canonical_uuid(value);
                if (find_fixture(settings.fixtures.items, id) != null) return error.DuplicateEvent;
                try settings.fixtures.append(arena, .{ .id = id });
            },
            .@"--inventory", .@"--hold-seconds", .@"--sale-window", .@"--event-weight" => {},
            .@"--class-weight", .@"--party-weight" => {
                try apply_preference(arena, &settings, entry.option, entry.values);
            },
            else => {
                if (seen.contains(entry.option)) return error.DuplicateOption;
                seen.insert(entry.option);
                switch (entry.option) {
                    .@"--seed" => settings.seed = try decimal(u64, value),
                    .@"--user-id-offset" => settings.user_id_offset = try decimal(u64, value),
                    .@"--start-unix" => settings.start_unix = try unix_seconds(value),
                    .@"--http-delay" => settings.http_delay_ns = try duration_ns(value),
                    .@"--completion-delay" => settings.completion_delay_ns = try duration_ns(value),
                    .@"--entry-weights" => {
                        settings.preferences.entry_weights = try parse_entry_weights(value);
                    },
                    .@"--max-class-switches" => {
                        settings.preferences.class_switches_max = try decimal(u32, value);
                    },
                    else => unreachable,
                }
            },
        }
    }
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

fn parse_entry_weights(value: []const u8) ![2]u64 {
    const comma = std.mem.findScalar(u8, value, ',') orelse return error.InvalidEntryWeights;
    const list = decimal(u64, value[0..comma]) catch return error.InvalidEntryWeights;
    const direct = decimal(u64, value[comma + 1 ..]) catch return error.InvalidEntryWeights;
    return .{ list, direct };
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

fn run_visit(
    allocator: Allocator,
    settings: *const Settings,
    events: []const seat.Event,
    stdout: *Writer,
) !void {
    assert(events.len > 0);
    // Operation UUIDs use a generator independent of the eventgoer's decisions and polling.
    var user_seed: std.Random.SplitMix64 = .init(settings.user_id_offset);
    var uuid_random: std.Random.Xoshiro256 = .init(settings.seed ^ user_seed.next());
    var visit = try simulator.Visit.init(allocator, &.{
        .seed = settings.seed,
        .user_id_offset = settings.user_id_offset,
        .epoch_seconds = settings.start_unix,
        .uuid_random = uuid_random.random(),
        .submission_url = submission_url,
        .tenant = tenant,
        .preferences = settings.preferences,
        .policy = .{
            .routes = .{ .post = 0, .get = 1 },
            .admission_timeout_ns = 10 * ns_per_s,
            .observation_timeout_ns = 60 * ns_per_s,
            .attempt_timeout_ns = 5 * ns_per_s,
            .poll_interval_ns = ns_per_s,
            .backoff_initial_ns = 2 * ns_per_s,
            .backoff_max_ns = 10 * ns_per_s,
            .post_count_max = 3,
            .get_count_max = 60,
        },
    });
    defer visit.deinit();

    var peer = try simulator.VirtualOperations.init(allocator, &.{
        .submission_url = submission_url,
        .tenant = tenant,
        .events = events,
        .epoch_seconds = settings.start_unix,
        .operation_count_max = simulator.Visit.operation_count_max(settings.preferences.class_switches_max),
        .reply_delay_ns = settings.http_delay_ns,
        .terminal_delay_ns = settings.completion_delay_ns,
    });
    defer peer.deinit();
    var backend = try http.Backend.scripted_provider(allocator, 1, peer.reply_provider());
    defer {
        backend.close();
        backend.deinit();
    }
    var scheduler = try http.Scheduler.init(allocator, &backend, &.{
        .capacity = 1,
        .response_bytes = operation.output_size_max,
        .model = .closed,
        .phases = &.{.{
            .duration_ns = 60 * ns_per_s,
            .demand = .{ .start = 1 },
            .routes = &.{
                .{ .rate = .{ .start = 10 }, .burst = 20 },
                .{ .rate = .{ .start = 50 }, .burst = 100 },
            },
        }},
    });
    defer scheduler.deinit();
    try scheduler.run(&visit);
    assert(scheduler.stats.arrivals == 1);
    try write_outcome(stdout, settings.user_id_offset, &visit, &scheduler);
}

fn write_outcome(
    stdout: *Writer,
    user_id: u64,
    visit: *const simulator.Visit,
    scheduler: *const http.Scheduler,
) !void {
    assert(visit.outcome != null);
    const outcome = visit.outcome.?;
    var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
    try stdout.print("outcome={s} user_id={d} event_id={s} class=", .{
        @tagName(outcome),
        user_id,
        if (visit.event_id) |id| operation.uuidToString(id, &uuid_buffer) else "null",
    });
    try std.json.Stringify.value(visit.selected_class(), .{}, stdout);
    const routes = visit.options.policy.routes;
    try stdout.print(" operations={d} posts={d} gets={d}", .{
        visit.operations_finished,
        scheduler.routes[routes.post].stats.dispatched,
        scheduler.routes[routes.get].stats.dispatched,
    });
    try stdout.print(" entry={s} contentions={d} quantity=", .{
        @tagName(visit.entry),
        visit.contentions,
    });
    try std.json.Stringify.value(visit.quantity, .{}, stdout);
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
