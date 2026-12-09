const std = @import("std");
const builtin = @import("builtin");

const namespace = "AwsLambdaZigDemo/SeatReservation";
pub const origin_attribute = "seat_origin_sent_ms";
pub const timestamp_digits_max = 19;

pub const Observer = struct {
    context: *anyopaque,
    write: *const fn (*anyopaque, []const u8) anyerror!void,
};

pub const Sink = struct {
    clock: ?std.Io = null,
    stack_name: []const u8 = "",
    observer: ?Observer = null,

    pub fn runtime(io: std.Io, env: *const std.process.Environ.Map) Sink {
        const stack_name = env.get("SEAT_METRICS_STACK_NAME") orelse return .{};
        return .{ .clock = io, .stack_name = stack_name };
    }

    pub fn queue_publish(self: *const Sink, command: ?[]const u8) void {
        self.publish(&.{ .Command = command orelse "unknown", .QueuePublishes = 1 }, &.{
            count(&.{ &.{"StackName"}, &.{ "StackName", "Command" } }, "QueuePublishes"),
        });
    }

    pub fn intake_fault(self: *const Sink, stage: enum { persist_create, publish }) void {
        self.publish(&.{ .Stage = @tagName(stage), .IntakeFaults = 1 }, &.{
            count(&.{&.{ "StackName", "Stage" }}, "IntakeFaults"),
        });
    }

    pub fn record_issue(self: *const Sink, hop: Hop, issue: Issue, native_phase: bool) void {
        const issues = count(&.{&.{ "StackName", "Hop", "Issue" }}, "RecordIssues");
        const shared_native = hop == .native and issue == .retry and native_phase;
        const fields: Fields = .{
            .Hop = @tagName(hop),
            .Issue = @tagName(issue),
            .RecordIssues = 1,
            .NativeStageRetries = if (shared_native) 1 else null,
        };
        if (shared_native) {
            self.publish(&fields, &.{ issues, count(&.{&.{"StackName"}}, "NativeStageRetries") });
        } else self.publish(&fields, &.{issues});
    }

    pub fn finalized(
        self: *const Sink,
        command: ?[]const u8,
        result_type: []const u8,
        failure_code: ?[]const u8,
        origin_ms: ?i64,
    ) void {
        const io = self.clock orelse return;
        const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
        const latency_ms = queue_latency_ms(now_ms, origin_ms);
        const fields: Fields = .{
            .Command = command orelse "unknown",
            .Outcome = result_outcome(result_type, failure_code),
            .ResultType = result_type,
            .Finalized = 1,
            .QueueToResultMs = latency_ms,
            .LatencyUnavailable = if (latency_ms == null) 1 else null,
        };
        const finalization = count(&.{
            &.{"StackName"}, &.{ "StackName", "Command", "Outcome" },
        }, "Finalized");
        const timing: Directive = if (latency_ms != null) .{
            .Dimensions = &.{&.{ "StackName", "Command", "ResultType" }},
            .Metrics = &.{.{ .Name = "QueueToResultMs", .Unit = "Milliseconds" }},
        } else count(&.{&.{"StackName"}}, "LatencyUnavailable");
        self.emit_at(&fields, &.{ finalization, timing }, now_ms);
    }

    pub fn native_execution(self: *const Sink, started: std.Io.Timestamp) void {
        const io = self.clock orelse return;
        const elapsed_ms = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        self.publish(&.{ .NativeExecutionMs = elapsed_ms }, &.{.{
            .Dimensions = &.{&.{"StackName"}},
            .Metrics = &.{.{ .Name = "NativeExecutionMs", .Unit = "Milliseconds" }},
        }});
    }

    fn publish(self: *const Sink, fields: *const Fields, directives: []const Directive) void {
        const io = self.clock orelse return;
        self.emit_at(fields, directives, std.Io.Clock.real.now(io).toMilliseconds());
    }

    fn emit_at(
        self: *const Sink,
        fields: *const Fields,
        directives: []const Directive,
        now_ms: i64,
    ) void {
        if (self.stack_name.len == 0) return;
        std.debug.assert(directives.len > 0);
        std.debug.assert(directives.len <= 2);
        var record = fields.*;
        record.StackName = self.stack_name;
        record._aws = .{ .Timestamp = now_ms, .CloudWatchMetrics = directives };
        var buffer: [2048]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        std.json.Stringify.value(record, .{ .emit_null_optional_fields = false }, &writer) catch return;
        if (self.observer) |observer| {
            observer.write(observer.context, writer.buffered()) catch {};
        } else if (!builtin.is_test) {
            std.debug.print("{s}\n", .{writer.buffered()});
        }
    }
};

pub const Hop = enum { submission, native, completion };
pub const Issue = enum { retry, acknowledged_invalid };

// The capitalized fields are part of the CloudWatch EMF wire format.
const Fields = struct {
    _aws: ?struct { Timestamp: i64, CloudWatchMetrics: []const Directive } = null,
    StackName: ?[]const u8 = null,
    Command: ?[]const u8 = null,
    Outcome: ?[]const u8 = null,
    ResultType: ?[]const u8 = null,
    Hop: ?[]const u8 = null,
    Issue: ?[]const u8 = null,
    Stage: ?[]const u8 = null,
    QueuePublishes: ?u8 = null,
    IntakeFaults: ?u8 = null,
    Finalized: ?u8 = null,
    QueueToResultMs: ?i64 = null,
    LatencyUnavailable: ?u8 = null,
    RecordIssues: ?u8 = null,
    NativeStageRetries: ?u8 = null,
    NativeExecutionMs: ?i64 = null,
};
const Metric = struct { Name: []const u8, Unit: []const u8 };
const Directive = struct {
    Namespace: []const u8 = namespace,
    Dimensions: []const []const []const u8,
    Metrics: []const Metric,
};

fn count(comptime dimensions: []const []const []const u8, comptime name: []const u8) Directive {
    return .{ .Dimensions = dimensions, .Metrics = &.{.{ .Name = name, .Unit = "Count" }} };
}

pub fn parse_timestamp(value: []const u8) ?i64 {
    if (value.len == 0 or value.len > timestamp_digits_max) return null;
    for (value) |byte| if (!std.ascii.isDigit(byte)) return null;
    const timestamp_ms = std.fmt.parseInt(i64, value, 10) catch return null;
    return if (timestamp_ms > 0) timestamp_ms else null;
}

pub fn read_origin(attributes: anytype) ?i64 {
    for (attributes) |attribute| {
        if (!std.mem.eql(u8, attribute.name, origin_attribute)) continue;
        return switch (attribute.value) {
            .string => |value| parse_timestamp(value),
            else => null,
        };
    }
    return null;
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

pub const TestObserver = struct {
    arena: std.mem.Allocator,
    records: std.ArrayList(std.json.ObjectMap) = .empty,
    fail: bool = false,

    pub fn sink(self: *TestObserver) Sink {
        return .{
            .stack_name = "fixture",
            .clock = std.testing.io,
            .observer = .{ .context = self, .write = write },
        };
    }

    fn write(context: *anyopaque, bytes: []const u8) !void {
        const self: *TestObserver = @ptrCast(@alignCast(context));
        const object = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, bytes, .{
            .allocate = .alloc_always,
        });
        try self.records.append(self.arena, object.object);
        if (self.fail) return error.MetricObserverFailed;
    }
};
