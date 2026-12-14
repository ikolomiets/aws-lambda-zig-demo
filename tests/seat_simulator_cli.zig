const std = @import("std");
const cli = @import("seat_simulator_cli");
const testing = std.testing;

const first_event = "00000000-0000-0000-0000-00000000000b";
const second_event = "00000000-0000-0000-0000-00000000000a";

test "zero weights force entry, Event, full class tag and party size" {
    const fixture = [_][]const u8{
        "--event-id",          first_event,
        "--event-id",          second_event,
        "--inventory",         second_event,
        " A, \"balcony\": 2 ", "2",
        "--inventory",         second_event,
        "other",               "8",
        "--event-weight",      first_event,
        "0",                   "--event-weight",
        second_event,          "7",
        "--party-weight",      "2",
        "5",                   "--party-weight",
        "1",                   "0",
    };
    var buffer: [512]u8 = undefined;
    const cases = [_]struct {
        entry_weights: []const u8,
        balcony_weight: []const u8,
        other_weight: []const u8,
        entry: []const u8,
        class: []const u8,
        operations: []const u8,
    }{
        .{
            .entry_weights = "1,0",
            .balcony_weight = "3",
            .other_weight = "0",
            .entry = "entry=list",
            .class = "class=\" A, \\\"balcony\\\": 2 \"",
            .operations = "operations=5 posts=5 gets=0",
        },
        .{
            .entry_weights = "0,1",
            .balcony_weight = "0",
            .other_weight = "9",
            .entry = "entry=direct",
            .class = "class=\"other\"",
            .operations = "operations=4 posts=4 gets=0",
        },
    };
    for (cases) |case| {
        const result = try output(&(fixture ++ .{
            "--entry-weights",   case.entry_weights,
            "--class-weight",    " A, \"balcony\": 2 ",
            case.balcony_weight, "--class-weight",
            "other",             case.other_weight,
        }), &buffer);
        try contains(result, "outcome=confirmed");
        try contains(result, "event_id=" ++ second_event);
        try contains(result, case.class);
        try contains(result, "quantity=2");
        try contains(result, case.entry);
        try contains(result, case.operations);
    }
}

test "invalid preferences fail before running the visit" {
    const largest = "18446744073709551615";
    const cases = [_]struct { args: []const []const u8, err: anyerror }{
        .{ .args = &.{ "--entry-weights", "0,0" }, .err = error.ZeroWeightSum },
        .{ .args = &.{ "--entry-weights", "1,2,3" }, .err = error.InvalidEntryWeights },
        .{ .args = &.{ "--entry-weights", largest ++ ",1" }, .err = error.WeightSumOverflow },
        .{ .args = &.{ "--max-class-switches", "31" }, .err = error.InvalidClassSwitches },
        .{ .args = &.{ "--event-weight", first_event, "1" }, .err = error.UnknownFixtureEvent },
        .{ .args = &.{ "--event-id", first_event, "--event-weight", first_event, "0" }, .err = error.ZeroWeightSum },
        .{
            .args = &.{ "--event-id", first_event, "--event-id", second_event, "--event-weight", first_event, largest },
            .err = error.WeightSumOverflow,
        },
        .{
            .args = &.{ "--event-id", first_event, "--event-weight", first_event, "1", "--event-weight", first_event, "2" },
            .err = error.DuplicateEventWeight,
        },
        .{ .args = &.{ "--class-weight", "general", "0" }, .err = error.ZeroWeightSum },
        .{ .args = &.{ "--class-weight", "general", "-1" }, .err = error.InvalidNumber },
        .{ .args = &.{ "--class-weight", "capacity", "1" }, .err = error.InvalidTag },
        .{
            .args = &.{ "--class-weight", "general", largest, "--class-weight", "premium", "1" },
            .err = error.WeightSumOverflow,
        },
        .{
            .args = &.{ "--class-weight", "general", "1", "--class-weight", "general", "0" },
            .err = error.DuplicateClassWeight,
        },
        .{ .args = &.{ "--party-weight", "0", "1" }, .err = error.InvalidPartySize },
        .{ .args = &.{ "--party-weight", "1", "0" }, .err = error.ZeroWeightSum },
        .{ .args = &.{ "--party-weight", "1", "18446744073709551616" }, .err = error.InvalidNumber },
        .{
            .args = &.{ "--party-weight", "1", largest, "--party-weight", "2", "1" },
            .err = error.WeightSumOverflow,
        },
        .{
            .args = &.{ "--party-weight", "1", "1", "--party-weight", "1", "2" },
            .err = error.DuplicatePartyWeight,
        },
    };
    for (cases) |case| {
        var buffer: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try testing.expectError(case.err, cli.run(testing.allocator, case.args, &writer));
        try testing.expectEqual(0, writer.buffered().len);
    }
}

test "default and explicit scripted visits reproduce independently seeded Operation IDs" {
    var first: [512]u8 = undefined;
    var second: [512]u8 = undefined;
    try testing.expectEqualStrings(try output(&.{}, &first), try output(&.{"scripted"}, &second));

    const direct = [_][]const u8{ "--entry-weights", "0,1", "--seed" };
    const baseline = try output(&(direct ++ .{"42"}), &first);
    try contains(baseline, "outcome=confirmed");
    try contains(baseline, "operations=4 posts=4 gets=0");
    try testing.expectEqualStrings(baseline, try output(&(.{"scripted"} ++ direct ++ .{"42"}), &second));
    const confirmation = try confirmation_id(baseline);
    const changed_seed = try output(&(direct ++ .{"43"}), &second);
    try testing.expect(!std.mem.eql(u8, confirmation, try confirmation_id(changed_seed)));
    const changed_user = try output(&(direct ++ .{ "42", "--user-id-offset", "1" }), &second);
    try contains(changed_user, "user_id=1 ");
    try testing.expect(!std.mem.eql(u8, confirmation, try confirmation_id(changed_user)));
    const with_polls = try output(&(direct ++ .{ "42", "--completion-delay", "1us" }), &second);
    try contains(with_polls, "gets=4");
    try testing.expectEqualStrings(confirmation, try confirmation_id(with_polls));
}

test "fixture declarations configure weighted Events and poll pending Results" {
    var buffer: [512]u8 = undefined;
    const result = try output(&.{
        "scripted",
        "--entry-weights",
        "0,1",
        "--event-weight",
        second_event,
        "0",
        "--class-weight",
        " A, \"balcony\": 2 ",
        "1",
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

test "closed sale stops after current Event details" {
    var buffer: [512]u8 = undefined;
    const result = try output(&.{
        "--event-id",      first_event,
        "--sale-window",   first_event,
        "100",             "200",
        "--start-unix",    "200",
        "--entry-weights", "0,1",
    }, &buffer);
    try contains(result, "outcome=outside_sale_window");
    try contains(result, "operations=1 posts=1 gets=0");
}

test "reply delay can push Reserve past the configured hold cutoff" {
    const fixture = [_][]const u8{
        "--event-id",     first_event,
        "--sale-window",  first_event,
        "100",            "131",
        "--start-unix",   "120",
        "--hold-seconds", first_event,
        "10",             "--entry-weights",
        "0,1",
    };
    var buffer: [512]u8 = undefined;
    try contains(try output(&fixture, &buffer), "outcome=confirmed");
    const delayed = try output(&(fixture ++ .{ "--http-delay", "500ms" }), &buffer);
    try contains(delayed, "outcome=operation_failed");
    try contains(delayed, "code=outside_sale_window");
}

test "help lists the scripted interface" {
    var buffer: [3072]u8 = undefined;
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
        "--entry-weights",
        "--event-weight",
        "--class-weight",
        "--party-weight",
        "--max-class-switches",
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
