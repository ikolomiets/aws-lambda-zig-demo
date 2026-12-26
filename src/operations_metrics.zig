const std = @import("std");
const builtin = @import("builtin");

const namespace = "AwsLambdaZigDemo/Operations";

pub const Observer = struct {
    context: *anyopaque,
    write: *const fn (*anyopaque, []const u8) anyerror!void,
};

pub const Sink = struct {
    clock: ?std.Io = null,
    stack_name: []const u8 = "",
    observer: ?Observer = null,

    pub fn runtime(io: std.Io, env: *const std.process.Environ.Map) Sink {
        const stack_name = env.get("METRICS_STACK_NAME") orelse return .{};
        return .{ .clock = io, .stack_name = stack_name };
    }

    pub fn http_response(self: *const Sink, component: []const u8, status: u16) void {
        const class: []const u8 = switch (status) {
            100...199 => "1xx",
            200...299 => "2xx",
            300...399 => "3xx",
            400...499 => "4xx",
            500...599 => "5xx",
            else => return,
        };
        self.publish(&.{
            .Component = component,
            .StatusClass = class,
            .HttpResponses = 1,
        }, &.{count(namespace, &.{&.{ "StackName", "Component", "StatusClass" }}, "HttpResponses")});
    }

    pub fn queue_publish(self: *const Sink, component: []const u8) void {
        self.publish(&.{
            .Component = component,
            .QueuePublishes = 1,
        }, &.{count(namespace, component_dimensions, "QueuePublishes")});
    }

    pub fn intake_fault(
        self: *const Sink,
        component: []const u8,
        stage: enum { persist_create, publish },
    ) void {
        self.publish(&.{
            .Component = component,
            .Stage = @tagName(stage),
            .IntakeFaults = 1,
        }, &.{count(namespace, &.{&.{ "StackName", "Component", "Stage" }}, "IntakeFaults")});
    }

    pub fn cache_lookup(self: *const Sink, component: []const u8, hit: bool) void {
        self.publish(&.{
            .Component = component,
            .Outcome = if (hit) "hit" else "miss",
            .CacheLookups = 1,
        }, &.{count(namespace, outcome_dimensions, "CacheLookups")});
    }

    pub fn deadline_exceeded(self: *const Sink, component: []const u8) void {
        self.publish(&.{
            .Component = component,
            .DeadlineExceeded = 1,
        }, &.{count(namespace, component_dimensions, "DeadlineExceeded")});
    }

    pub fn sqs_batch(self: *const Sink, component: []const u8, message_count: usize) void {
        self.publish(&.{
            .Component = component,
            .SqsBatchMessages = message_count,
        }, &.{count(namespace, component_dimensions, "SqsBatchMessages")});
    }

    pub fn native_batch(
        self: *const Sink,
        component: []const u8,
        comptime command_family: []const u8,
        event_count: u16,
    ) void {
        std.debug.assert(event_count > 0);
        self.publish(&.{
            .Component = component,
            .CommandFamily = command_family,
            .NativeBatchEvents = event_count,
        }, &.{count(namespace, command_family_dimensions, "NativeBatchEvents")});
    }

    pub fn processor_record(
        self: *const Sink,
        component: []const u8,
        outcome: []const u8,
        stage: []const u8,
    ) void {
        const tag = std.meta.stringToEnum(RecordOutcome, outcome) orelse return;
        const records = count(namespace, outcome_dimensions, "Records");
        const native_retry = tag == .retry and std.mem.eql(u8, stage, "native");
        const fields: Fields = .{
            .Component = component,
            .Outcome = @tagName(tag),
            .Records = 1,
            .NativeStageRetries = if (native_retry) 1 else null,
        };
        if (native_retry) {
            self.publish(&fields, &.{ records, count(namespace, component_dimensions, "NativeStageRetries") });
        } else self.publish(&fields, &.{records});
    }

    pub fn native_execution(self: *const Sink, component: []const u8, started: std.Io.Timestamp) void {
        const io = self.clock orelse return;
        const elapsed_ms = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        self.publish(&.{ .Component = component, .NativeExecutionMs = elapsed_ms }, &.{.{
            .Namespace = namespace,
            .Dimensions = component_dimensions,
            .Metrics = &.{.{ .Name = "NativeExecutionMs", .Unit = "Milliseconds" }},
        }});
    }

    fn publish(self: *const Sink, fields: *const Fields, directives: []const Directive) void {
        const io = self.clock orelse return;
        self.emit_at(fields, directives, std.Io.Clock.real.now(io).toMilliseconds());
    }

    pub fn emit_at(
        self: *const Sink,
        fields: anytype,
        directives: []const Directive,
        now_ms: i64,
    ) void {
        if (self.stack_name.len == 0) return;
        std.debug.assert(directives.len > 0);
        std.debug.assert(directives.len <= 3);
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

const RecordOutcome = enum {
    acknowledged_conflict,
    acknowledged_invalid,
    dispatched,
    finalized,
    published,
    rejected,
    retry,
    winner_observed,
};

const Fields = struct {
    _aws: ?Metadata = null,
    StackName: ?[]const u8 = null,
    Component: []const u8,
    StatusClass: ?[]const u8 = null,
    Outcome: ?[]const u8 = null,
    Stage: ?[]const u8 = null,
    CommandFamily: ?[]const u8 = null,
    HttpResponses: ?u8 = null,
    QueuePublishes: ?u8 = null,
    IntakeFaults: ?u8 = null,
    CacheLookups: ?u8 = null,
    DeadlineExceeded: ?u8 = null,
    SqsBatchMessages: ?usize = null,
    NativeBatchEvents: ?u16 = null,
    Records: ?u8 = null,
    NativeStageRetries: ?u8 = null,
    NativeExecutionMs: ?i64 = null,
};

pub const Metadata = struct { Timestamp: i64, CloudWatchMetrics: []const Directive };
pub const Directive = struct {
    Namespace: []const u8,
    Dimensions: []const []const []const u8,
    Metrics: []const struct { Name: []const u8, Unit: []const u8 },
};

const component_dimensions: []const []const []const u8 = &.{&.{ "StackName", "Component" }};
const outcome_dimensions: []const []const []const u8 = &.{&.{ "StackName", "Component", "Outcome" }};
const command_family_dimensions: []const []const []const u8 =
    &.{&.{ "StackName", "Component", "CommandFamily" }};

pub fn count(
    comptime metric_namespace: []const u8,
    comptime dimensions: []const []const []const u8,
    comptime name: []const u8,
) Directive {
    return .{
        .Namespace = metric_namespace,
        .Dimensions = dimensions,
        .Metrics = &.{.{ .Name = name, .Unit = "Count" }},
    };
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

/// Return a positive decimal millisecond timestamp in canonical form, borrowed from the event.
pub fn timestamp_text(value: []const u8) ?[]const u8 {
    if (value.len == 0 or value.len > 19) return null;
    for (value) |byte| if (!std.ascii.isDigit(byte)) return null;
    const timestamp_ms = std.fmt.parseInt(i64, value, 10) catch return null;
    if (timestamp_ms == 0) return null;
    return std.mem.trimStart(u8, value, "0");
}

pub fn timestamp_attribute(attributes: anytype, key: []const u8) ?[]const u8 {
    for (attributes) |attribute| {
        if (!std.mem.eql(u8, attribute.name, key)) continue;
        return switch (attribute.value) {
            .string => |value| timestamp_text(value),
            else => null,
        };
    }
    return null;
}
