//! Host terminal entry point for one offline Seat Reservation visit.
const std = @import("std");
const http = @import("load_http");
const operation = @import("operation");
const seat = @import("seat_reservation");
const simulator = @import("seat_simulator");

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
const event_argument_count_max = 2 + 4 * seat.class_count_max + 3 + 4;
const argument_count_max = 1 + 2 * 5 + seat.events_count_max * event_argument_count_max;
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
    \\  --event-id UUID              Declare a Seat Event. The first declared Event is visited.
    \\  --inventory UUID TAG COUNT   Set one Seat Class and its capacity. Quote tags with spaces.
    \\  --hold-seconds UUID N        Set the hold duration in seconds once per Event.
    \\  --sale-window UUID START END Set the sale window in UTC Unix seconds once per Event.
    \\
    \\Use lowercase UUIDs and durations with ns, us, ms or s units.
    \\Without --event-id, the Event ID is 00000000-0000-0000-0000-000000000001.
    \\Each Event defaults to 100 general seats, a 30-second hold and the widest sale window.
    \\Inventory entries replace the default inventory for their Event.
    \\The visit chooses the first class tag in byte order.
    \\
;

const Settings = struct {
    seed: u64 = 1,
    user_id_offset: u64 = 0,
    start_unix: operation.UnixSeconds = 1_700_000_000,
    http_delay_ns: u64 = 0,
    completion_delay_ns: u64 = 0,
    fixtures: std.ArrayList(Fixture) = .empty,
};

const Fixture = struct {
    id: u128,
    classes: std.ArrayList(seat.EventClass) = .empty,
    hold_seconds: ?u32 = null,
    sale_window: ?seat.SaleWindow = null,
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

    fn value_count(option: Option) usize {
        return switch (option) {
            .@"--hold-seconds" => 2,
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
            .@"--inventory", .@"--hold-seconds", .@"--sale-window" => {},
            else => {
                if (seen.contains(entry.option)) return error.DuplicateOption;
                seen.insert(entry.option);
                switch (entry.option) {
                    .@"--seed" => settings.seed = try decimal(u64, value),
                    .@"--user-id-offset" => settings.user_id_offset = try decimal(u64, value),
                    .@"--start-unix" => settings.start_unix = try unix_seconds(value),
                    .@"--http-delay" => settings.http_delay_ns = try duration_ns(value),
                    .@"--completion-delay" => settings.completion_delay_ns = try duration_ns(value),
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
        .@"--inventory", .@"--hold-seconds", .@"--sale-window" => {
            const id = try seat.canonical_uuid(entry.values[0]);
            const fixture = find_fixture(settings.fixtures.items, id) orelse
                return error.UnknownFixtureEvent;
            try apply_fixture_option(arena, fixture, entry.option, entry.values[1..]);
        },
        else => {},
    };
    return settings;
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
    var peer = try simulator.VirtualOperations.init(allocator, &.{
        .submission_url = submission_url,
        .tenant = tenant,
        .events = events,
        .epoch_seconds = settings.start_unix,
        .operation_count_max = 4,
        .reply_delay_ns = settings.http_delay_ns,
        .terminal_delay_ns = settings.completion_delay_ns,
    });
    defer peer.deinit();

    // Derive UUIDs from their own generator so polling and shopping cannot consume them.
    var user_seed: std.Random.SplitMix64 = .init(settings.user_id_offset);
    var uuid_random: std.Random.Xoshiro256 = .init(settings.seed ^ user_seed.next());
    const event = &events[0];
    var visit = try simulator.Visit.init(allocator, &.{
        .seed = settings.seed,
        .uuid_random = uuid_random.random(),
        .submission_url = submission_url,
        .tenant = tenant,
        .event_id = event.event_id,
        .class = event.classes[0].tag,
        .quantity = 1,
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
        operation.uuidToString(visit.options.event_id, &uuid_buffer),
    });
    try std.json.Stringify.value(visit.options.class.slice(), .{}, stdout);
    const routes = visit.options.policy.routes;
    try stdout.print(" operations={d} posts={d} gets={d}", .{
        visit.operations_finished,
        scheduler.routes[routes.post].stats.dispatched,
        scheduler.routes[routes.get].stats.dispatched,
    });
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
