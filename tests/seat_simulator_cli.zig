const std = @import("std");
const cli = @import("seat_simulator_cli");
const testing = std.testing;

const first_event = "00000000-0000-0000-0000-00000000000b";
const second_event = "00000000-0000-0000-0000-00000000000a";

test "default and explicit scripted visits reproduce independently seeded Operation IDs" {
    var first: [512]u8 = undefined;
    var second: [512]u8 = undefined;
    try testing.expectEqualStrings(try output(&.{}, &first), try output(&.{"scripted"}, &second));

    const baseline = try output(&.{ "--seed", "42" }, &first);
    try contains(baseline, "outcome=confirmed");
    try contains(baseline, "operations=4 posts=4 gets=0");
    try testing.expectEqualStrings(baseline, try output(&.{ "scripted", "--seed", "42" }, &second));
    const confirmation = try confirmation_id(baseline);
    const changed_seed = try output(&.{ "--seed", "43" }, &second);
    try testing.expect(!std.mem.eql(u8, confirmation, try confirmation_id(changed_seed)));
    const changed_user = try output(&.{ "--seed", "42", "--user-id-offset", "1" }, &second);
    try contains(changed_user, "user_id=1 ");
    try testing.expect(!std.mem.eql(u8, confirmation, try confirmation_id(changed_user)));
    const with_polls = try output(&.{ "--seed", "42", "--completion-delay", "1us" }, &second);
    try contains(with_polls, "gets=4");
    try testing.expectEqualStrings(confirmation, try confirmation_id(with_polls));
}

test "fixture declarations choose the first Event and poll pending Results" {
    var buffer: [512]u8 = undefined;
    const result = try output(&.{
        "scripted",
        "--inventory",
        first_event,
        "z",
        "4294967295",
        "--event-id",
        first_event,
        "--event-id",
        second_event,
        "--inventory",
        first_event,
        " A, \"balcony\": 2 ",
        "2",
        "--inventory",
        second_event,
        "side",
        "3",
        "--hold-seconds",
        first_event,
        "10",
        "--hold-seconds",
        second_event,
        "11",
        "--sale-window",
        first_event,
        "100",
        "200",
        "--sale-window",
        second_event,
        "20",
        "30",
        "--start-unix",
        "120",
        "--http-delay",
        "20ms",
        "--completion-delay",
        "250ms",
    }, &buffer);
    try contains(result, "outcome=confirmed");
    try contains(result, "event_id=" ++ first_event);
    try contains(result, "class=\" A, \\\"balcony\\\": 2 \"");
    try contains(result, "operations=4 posts=4 gets=4");
}

test "closed sale returns the Reserve failure without Confirm" {
    var buffer: [512]u8 = undefined;
    const result = try output(&.{
        "--event-id",    first_event,
        "--sale-window", first_event,
        "100",           "200",
        "--start-unix",  "200",
    }, &buffer);
    try contains(result, "outcome=operation_failed");
    try contains(result, "operations=3 posts=3 gets=0");
    try contains(result, "code=outside_sale_window");
}

test "reply delay can push Reserve past the configured hold cutoff" {
    const fixture = [_][]const u8{
        "--event-id",     first_event,
        "--sale-window",  first_event,
        "100",            "131",
        "--start-unix",   "120",
        "--hold-seconds", first_event,
        "10",
    };
    var buffer: [512]u8 = undefined;
    try contains(try output(&fixture, &buffer), "outcome=confirmed");
    const delayed = try output(&(fixture ++ .{ "--http-delay", "500ms" }), &buffer);
    try contains(delayed, "outcome=operation_failed");
    try contains(delayed, "code=outside_sale_window");
}

test "help lists the scripted interface" {
    var buffer: [2048]u8 = undefined;
    const result = try output(&.{ "scripted", "--help" }, &buffer);
    for ([_][]const u8{
        "scripted",
        "--help",
        "--seed",
        "--user-id-offset",
        "--event-id",
        "--inventory",
        "--hold-seconds",
        "--sale-window",
        "--start-unix",
        "--http-delay",
        "--completion-delay",
    }) |option| try contains(result, option);
    try testing.expect(std.mem.indexOf(u8, result, "live") == null);
}

test "invalid invocations fail before writing a visit outcome" {
    const declare = [_][]const u8{ "--event-id", first_event };
    const inventory = declare ++ .{ "--inventory", first_event, "general" };
    const hold = declare ++ .{ "--hold-seconds", first_event };
    const sale = declare ++ .{ "--sale-window", first_event };
    const cases = [_]struct { arguments: []const []const u8, err: anyerror }{
        .{ .arguments = &.{"live"}, .err = error.UnsupportedMode },
        .{ .arguments = &.{"--unknown"}, .err = error.UnknownOption },
        .{ .arguments = &.{"--seed"}, .err = error.MissingOptionValue },
        .{ .arguments = &.{ "--seed", "1", "--seed", "2" }, .err = error.DuplicateOption },
        .{ .arguments = &.{ "--seed", "18446744073709551616" }, .err = error.InvalidNumber },
        .{ .arguments = &.{ "--user-id-offset", "-1" }, .err = error.InvalidNumber },
        .{ .arguments = &.{ "--start-unix", "9007199254740992" }, .err = error.InvalidTimestamp },
        .{ .arguments = &.{ "--http-delay", "3" }, .err = error.InvalidDuration },
        .{ .arguments = &.{ "--completion-delay", "18446744074s" }, .err = error.InvalidDuration },
        .{
            .arguments = &.{ "--event-id", "00000000-0000-0000-0000-00000000000B" },
            .err = error.InvalidUUID,
        },
        .{ .arguments = &(declare ++ declare), .err = error.DuplicateEvent },
        .{
            .arguments = &.{ "--inventory", first_event, "general", "1" },
            .err = error.UnknownFixtureEvent,
        },
        .{ .arguments = &(inventory ++ .{"0"}), .err = error.InvalidSeatCount },
        .{ .arguments = &(inventory ++ .{"4294967296"}), .err = error.InvalidSeatCount },
        .{
            .arguments = &(declare ++ .{ "--inventory", first_event, "capacity", "1" }),
            .err = error.InvalidTag,
        },
        .{
            .arguments = &(inventory ++ .{ "1", "--inventory", first_event, "general", "2" }),
            .err = error.DuplicateSeatClass,
        },
        .{ .arguments = &(hold ++ .{"0"}), .err = error.InvalidHoldSeconds },
        .{ .arguments = &(hold ++ .{"4294967296"}), .err = error.InvalidHoldSeconds },
        .{
            .arguments = &(hold ++ .{ "1", "--hold-seconds", first_event, "2" }),
            .err = error.DuplicateHoldSeconds,
        },
        .{ .arguments = &(sale ++ .{ "2", "1" }), .err = error.InvalidSaleWindow },
        .{
            .arguments = &(sale ++ .{ "0", "1", "--sale-window", first_event, "2", "3" }),
            .err = error.DuplicateSaleWindow,
        },
    };
    for (cases) |case| {
        var buffer: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try testing.expectError(case.err, cli.run(testing.allocator, case.arguments, &writer));
        try testing.expectEqual(0, writer.buffered().len);
    }
}

fn output(arguments: []const []const u8, buffer: []u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    try cli.run(testing.allocator, arguments, &writer);
    return writer.buffered();
}

fn contains(result: []const u8, expected: []const u8) !void {
    if (std.mem.indexOf(u8, result, expected) != null) return;
    std.debug.print("Expected {s} in {s}\n", .{ expected, result });
    return error.TestExpectedSubstring;
}

fn confirmation_id(result: []const u8) ![]const u8 {
    const marker = "confirmation_id=";
    const index = std.mem.indexOf(u8, result, marker) orelse return error.MissingConfirmationID;
    const id = std.mem.trimEnd(u8, result[index + marker.len ..], "\n");
    try testing.expectEqual(36, id.len);
    try testing.expectEqual('4', id[14]);
    try testing.expect(std.mem.indexOfScalar(u8, "89ab", id[19]) != null);
    return id;
}
