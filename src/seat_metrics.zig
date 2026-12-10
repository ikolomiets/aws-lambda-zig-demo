const std = @import("std");
const logging = @import("outcome_log");
const metrics = logging.metrics;

const namespace = "AwsLambdaZigDemo/SeatReservation";
pub const origin_attribute = "seat_origin_sent_ms";

pub fn recognized_command(value: *const std.json.Value) ?[]const u8 {
    if (value.* != .object) return null;
    const command = value.object.get("command") orelse return null;
    if (command != .string) return null;
    const commands = [_][]const u8{
        "create_event", "reserve_seats", "confirm_seats", "check_seats", "get_event", "get_events",
    };
    for (commands) |name| {
        if (std.mem.eql(u8, name, command.string)) return name;
    }
    return null;
}

pub fn intake_publish(
    sink: *const metrics.Sink,
    operation_name: []const u8,
    command: ?[]const u8,
) void {
    if (!std.mem.eql(u8, operation_name, "SeatReservation")) return;
    const io = sink.clock orelse return;
    const fields: Fields = .{ .Command = command orelse "unknown", .QueuePublishes = 1 };
    sink.emit_at(&fields, &.{
        count(&.{ &.{"StackName"}, &.{ "StackName", "Command" } }, "QueuePublishes"),
    }, std.Io.Clock.real.now(io).toMilliseconds());
}

pub fn finalized(
    sink: *const metrics.Sink,
    command: ?[]const u8,
    result: anytype,
    failure_code: ?[]const u8,
    origin_ms: ?i64,
) void {
    const io = sink.clock orelse return;
    const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
    const result_type = logging.result_type(result);
    const latency_ms = queue_latency_ms(now_ms, origin_ms);
    const fields: Fields = .{
        .Command = command orelse "unknown",
        .Outcome = result_outcome(result_type, failure_code),
        .ResultType = result_type,
        .Finalized = 1,
        .QueueToResultMs = latency_ms,
        .LatencyUnavailable = if (latency_ms == null) 1 else null,
        .SeatsInFinalizedReservations = finalized_reservation_quantity(command, result),
    };
    const finalization = count(&.{
        &.{"StackName"}, &.{ "StackName", "Command", "Outcome" },
    }, "Finalized");
    const timing: metrics.Directive = if (latency_ms != null) .{
        .Namespace = namespace,
        .Dimensions = &.{&.{ "StackName", "Command", "ResultType" }},
        .Metrics = &.{.{ .Name = "QueueToResultMs", .Unit = "Milliseconds" }},
    } else count(&.{&.{"StackName"}}, "LatencyUnavailable");
    const quantity = count(&.{&.{"StackName"}}, "SeatsInFinalizedReservations");
    const directives = [_]metrics.Directive{ finalization, timing, quantity };
    sink.emit_at(&fields, directives[0..if (fields.SeatsInFinalizedReservations == null) 2 else 3], now_ms);
}

fn finalized_reservation_quantity(command: ?[]const u8, result: anytype) ?u32 {
    const name = command orelse return null;
    if (!std.mem.eql(u8, name, "reserve_seats")) return null;
    if (result.* != .success or result.success != .object) return null;
    const quantity = result.success.object.get("quantity") orelse return null;
    if (quantity != .integer or quantity.integer <= 0) return null;
    return std.math.cast(u32, quantity.integer);
}

// The capitalized fields are part of the CloudWatch EMF wire format.
const Fields = struct {
    _aws: ?metrics.Metadata = null,
    StackName: ?[]const u8 = null,
    Command: ?[]const u8 = null,
    Outcome: ?[]const u8 = null,
    ResultType: ?[]const u8 = null,
    QueuePublishes: ?u8 = null,
    Finalized: ?u8 = null,
    QueueToResultMs: ?i64 = null,
    LatencyUnavailable: ?u8 = null,
    SeatsInFinalizedReservations: ?u32 = null,
};

fn count(comptime dimensions: []const []const []const u8, comptime name: []const u8) metrics.Directive {
    return metrics.count(namespace, dimensions, name);
}

pub fn read_origin(attributes: anytype) ?i64 {
    const value = metrics.timestamp_attribute(attributes, origin_attribute) orelse return null;
    return std.fmt.parseInt(i64, value, 10) catch unreachable;
}

fn queue_latency_ms(now_ms: i64, origin_ms: ?i64) ?i64 {
    const origin = origin_ms orelse return null;
    if (origin <= 0 or origin > now_ms) return null;
    return now_ms - origin;
}

fn result_outcome(result_type: []const u8, failure_code: ?[]const u8) []const u8 {
    if (std.mem.eql(u8, result_type, "SUCCESS")) return "success";
    std.debug.assert(std.mem.eql(u8, result_type, "FAILURE"));
    const code = failure_code orelse return "other_failure";
    for ([_][]const u8{
        "insufficient_seats", "outside_sale_window", "reservation_expired", "operation_rejected",
    }) |reason| {
        if (std.mem.eql(u8, code, reason)) return reason;
    }
    return "other_failure";
}

test "seat publish policy preserves the historical series and bounds command labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var observer: metrics.TestObserver = .{ .arena = arena.allocator(), .fail = true };
    const sink = observer.sink();
    const body = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"command":"reserve_seats"}
    , .{});
    const unknown = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"command":"arbitrary user input"}
    , .{});
    intake_publish(&sink, "OtherOperation", recognized_command(&body));
    intake_publish(&sink, "SeatReservation", recognized_command(&body));
    intake_publish(&sink, "SeatReservation", recognized_command(&unknown));
    try std.testing.expectEqual(2, observer.records.items.len);
    for (observer.records.items, [_][]const u8{ "reserve_seats", "unknown" }) |record, label| {
        try std.testing.expectEqual(1, record.get("QueuePublishes").?.integer);
        try std.testing.expectEqualStrings(label, record.get("Command").?.string);
        const aws = record.get("_aws").?.object;
        const directive = aws.get("CloudWatchMetrics").?.array.items[0].object;
        try std.testing.expectEqualStrings(namespace, directive.get("Namespace").?.string);
        try std.testing.expectEqual(2, directive.get("Dimensions").?.array.items.len);
    }
}
