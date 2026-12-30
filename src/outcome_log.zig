const std = @import("std");
const builtin = @import("builtin");
const aws = @import("aws");
pub const metrics = @import("operations_metrics.zig");

pub const size_max = 8 * 1024;
pub const Level = enum { INFO, WARN, ERROR };
pub const Observer = metrics.Observer;
pub const Logger = struct {
    request_id: ?[]const u8 = null,
    observer: ?Observer = null,
    metrics: metrics.Sink = .{},
};
pub const NativeCount = struct { family: []const u8, code: u32, count: u32 };
pub const SqsBatch = struct {
    elapsed_ms: i64 = 0,
    payload_bytes: usize,
    requests: u8 = 0,
    submitted: usize,
    accepted: usize = 0,
    failures: []const Failure = &.{},

    pub const Failure = struct {
        index: usize,
        code: ?[]const u8,
        sender_fault: bool,
    };
};

pub const Record = struct {
    schema_version: u8 = 1,
    level: Level = .ERROR,
    component: []const u8,
    stage: []const u8 = "invocation",
    outcome: []const u8 = "retry",
    lambda_request_id: ?[]const u8 = null,
    operation_id: ?[]const u8 = null,
    sqs_message_id: ?[]const u8 = null,
    sqs_sent_ms: ?i64 = null,
    sqs_first_received_ms: ?i64 = null,
    command: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    failure_code: ?[]const u8 = null,
    result_type: ?[]const u8 = null,
    http_status: ?u16 = null,
    sqs_batch: ?SqsBatch = null,
    service_operation: ?[]const u8 = null,
    service_code: ?[]const u8 = null,
    service_http_status: ?u16 = null,
    service_request_id: ?[]const u8 = null,
    sdk_invocation_id: ?[]const u8 = null,
    transport_error: ?[]const u8 = null,
    transport_phase: ?[]const u8 = null,
    transport_cause: ?[]const u8 = null,
    transport_attempt: ?u32 = null,
    transport_elapsed_ms: ?i64 = null,
    transport_connection_reused: ?bool = null,
    transport_connection_idle_ms: ?u64 = null,
    transport_connection_marked_closing: ?bool = null,
    transport_effective_max_attempts: ?u32 = null,
    transport_result: ?[]const u8 = null,
    transport_attempts: ?u32 = null,
    transport_failures: ?u32 = null,
    diagnostic_code: ?[]const u8 = null,
    native_status_counts: ?[]const NativeCount = null,
};

/// Invocation and record metadata stay on the caller's stack, never in runtime globals.
pub const Context = struct {
    logger: Logger,
    record: Record,
    uuid_buffer: [36]u8 = undefined,

    pub fn init(logger: Logger, component: []const u8) Context {
        return .{ .logger = logger, .record = .{
            .component = component,
            .lambda_request_id = logger.request_id,
        } };
    }

    pub fn identify(self: *Context, id: u128) void {
        const hex = std.fmt.bytesToHex(std.mem.toBytes(std.mem.nativeToBig(u128, id)), .lower);
        self.uuid_buffer = (hex[0..8].* ++ "-" ++ hex[8..12].* ++ "-" ++
            hex[12..16].* ++ "-" ++ hex[16..20].* ++ "-" ++ hex[20..32].*).*;
        self.record.operation_id = &self.uuid_buffer;
    }

    pub fn finish(
        self: *Context,
        level: Level,
        stage: []const u8,
        outcome: []const u8,
        reason: ?[]const u8,
    ) void {
        self.record.level = level;
        self.record.stage = stage;
        self.record.outcome = outcome;
        self.record.reason = reason;
    }

    pub fn emit(self: *const Context) void {
        emit_record(&self.logger, &self.record);
    }

    pub fn emit_record_outcome(self: *const Context) void {
        if (self.record.sqs_message_id == null) return;
        self.logger.metrics.processor_record(
            self.record.component,
            self.record.outcome,
            self.record.stage,
        );
    }

    /// SDK diagnostics are borrowed only during this synchronous call, before deinit.
    pub fn aws_error(self: *const Context, err: anyerror, diagnostic: anytype) void {
        self.aws_call_error(null, err, diagnostic);
    }

    fn aws_call_error(
        self: *const Context,
        call: ?*const AwsCall,
        err: anyerror,
        diagnostic: anytype,
    ) void {
        var detail = self.aws_detail(if (call) |observed| observed.service_operation else null);
        if (call) |observed| {
            if (observed.outcome) |*outcome| detail.sdk_invocation_id = &outcome.invocation_id;
        }
        if (err == error.ServiceError) {
            const code = diagnostic.kind.code();
            detail.service_code = safe_code(code);
            detail.service_http_status = diagnostic.kind.httpStatus();
            const header = if (call) |observed| observed.response_request_id else null;
            detail.service_request_id = bounded(diagnostic.kind.requestId(), 256) orelse
                bounded(header, 256);
            if (std.mem.eql(u8, code, "ConditionalCheckFailedException")) detail.level = .INFO;
        } else {
            detail.transport_error = @errorName(err);
        }
        emit_record(&self.logger, &detail);
    }

    /// The SDK's response metadata is valid only while its callback is running.
    fn aws_transport_failure(
        self: *const Context,
        service_operation: []const u8,
        failure: *const aws.http.TransportFailure,
    ) void {
        std.debug.assert(failure.attempt > 0);
        var detail = self.aws_detail(service_operation);
        if (failure.invocation_id) |*id| detail.sdk_invocation_id = id;
        detail.transport_error = @errorName(failure.sdk_error);
        detail.transport_phase = @tagName(failure.phase);
        detail.transport_cause = @errorName(failure.cause);
        detail.transport_attempt = failure.attempt;
        detail.transport_elapsed_ms = failure.elapsed.toMilliseconds();
        detail.transport_connection_reused = failure.connection_reused;
        detail.transport_connection_idle_ms = failure.connection_idle_ms;
        detail.transport_connection_marked_closing = failure.connection_marked_closing;
        detail.transport_effective_max_attempts = failure.effective_max_attempts;
        detail.service_http_status = failure.status;
        detail.service_request_id = bounded(failure.aws_request_id, 256);
        emit_record(&self.logger, &detail);
    }

    fn aws_detail(self: *const Context, service_operation: ?[]const u8) Record {
        var detail = self.record;
        detail.service_operation = service_operation;
        detail.outcome = "service_error";
        detail.level = .ERROR;
        detail.result_type = null;
        detail.reason = null;
        return detail;
    }
};

/// One synchronous SDK call. Only the local client may borrow this observer.
pub const AwsCall = struct {
    trace: ?*const Context,
    service_operation: []const u8,
    /// Synchronous fallback for SDK diagnostics that omit the response header.
    response_request_id: ?[]const u8 = null,
    outcome: ?aws.http.TransportOutcome = null,

    pub fn options(self: *AwsCall, base: *const aws.http.RequestOptions) aws.http.RequestOptions {
        var result = base.*;
        if (self.trace != null) {
            result.transport_failure_observer = .{
                .on_failure = on_failure,
                .on_outcome = on_outcome,
                .user_data = self,
            };
        }
        return result;
    }

    fn on_failure(user_data: ?*anyopaque, failure: aws.http.TransportFailure) void {
        const self: *AwsCall = @ptrCast(@alignCast(user_data.?));
        self.trace.?.aws_transport_failure(self.service_operation, &failure);
    }

    fn on_outcome(user_data: ?*anyopaque, outcome: aws.http.TransportOutcome) void {
        const self: *AwsCall = @ptrCast(@alignCast(user_data.?));
        std.debug.assert(self.outcome == null);
        std.debug.assert(outcome.transport_failures > 0);
        std.debug.assert(outcome.transport_failures <= outcome.attempts);
        self.outcome = outcome;
        const trace = self.trace.?;
        var detail = trace.aws_detail(self.service_operation);
        detail.outcome = "transport_outcome";
        if (outcome.result == .success) detail.level = .INFO;
        detail.sdk_invocation_id = &outcome.invocation_id;
        detail.transport_result = @tagName(outcome.result);
        detail.transport_attempts = outcome.attempts;
        detail.transport_failures = outcome.transport_failures;
        detail.service_http_status = outcome.status;
        if (outcome.sdk_error) |err| detail.transport_error = @errorName(err);
        emit_record(&trace.logger, &detail);
    }

    pub fn report_error(self: *const AwsCall, err: anyerror, diagnostic: anytype) void {
        const trace = self.trace orelse return;
        // Preserve modeled diagnostics after a retry, but avoid repeating a final SDK error.
        if (self.outcome) |*outcome| {
            if (outcome.sdk_error) |observed| {
                if (observed == err) return;
            }
        }
        trace.aws_call_error(self, err, diagnostic);
    }
};

pub fn result_type(result: anytype) []const u8 {
    return if (result.* == .success) "SUCCESS" else "FAILURE";
}

fn bounded(value: ?[]const u8, limit: usize) ?[]const u8 {
    const bytes = value orelse return null;
    if (bytes.len == 0) return null;
    return bytes[0..@min(bytes.len, limit)];
}

pub fn safe_code(value: []const u8) ?[]const u8 {
    if (value.len == 0 or value.len > 128) return null;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return null;
    }
    return value;
}

fn emit_record(logger: *const Logger, record: *const Record) void {
    var buffer: [size_max]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var output = record.*;
    output.lambda_request_id = bounded(output.lambda_request_id, 256);
    output.sqs_message_id = bounded(output.sqs_message_id, 128);
    std.json.Stringify.value(output, .{}, &writer) catch return;
    std.debug.assert(writer.end <= size_max);
    if (logger.observer) |observer| {
        observer.write(observer.context, writer.buffered()) catch {};
    } else if (!builtin.is_test) {
        std.debug.print("{s}\n", .{writer.buffered()});
    }
}

/// Test observer owns copies because production emission borrows a fixed stack buffer.
pub const TestObserver = struct {
    arena: std.mem.Allocator,
    records: std.array_list.Managed(Record),
    fail: bool = false,

    pub fn init(arena: std.mem.Allocator) TestObserver {
        return .{ .arena = arena, .records = .init(arena) };
    }
    pub fn logger(self: *TestObserver) Logger {
        return .{ .request_id = "lambda-test", .observer = .{ .context = self, .write = write } };
    }
    fn write(pointer: *anyopaque, bytes: []const u8) !void {
        const self: *TestObserver = @ptrCast(@alignCast(pointer));
        try std.testing.expect(bytes.len <= size_max);
        const parsed = try std.json.parseFromSlice(Record, self.arena, bytes, .{ .allocate = .alloc_always });
        try self.records.append(parsed.value);
        if (self.fail) return error.ObserverUnavailable;
    }
};

test "JSON escaping, bounded metadata and observer failures do not escape emission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var observer = TestObserver.init(arena.allocator());
    observer.fail = true;
    var context = Context.init(observer.logger(), "intake");
    context.identify(1);
    context.record.sqs_message_id = "quote\"\n\\";
    context.finish(.INFO, "publish", "accepted", null);
    context.emit();
    try std.testing.expectEqualStrings("quote\"\n\\", observer.records.items[0].sqs_message_id.?);
    try std.testing.expectEqualStrings("00000000-0000-0000-0000-000000000001", observer.records.items[0].operation_id.?);
    context.record.sqs_message_id = &@as([10000]u8, @splat('x'));
    context.emit();
    try std.testing.expectEqual(@as(usize, 128), observer.records.items[1].sqs_message_id.?.len);
    try std.testing.expect(observer.records.items[1].result_type == null);
}

test "oversized detail is dropped as a whole and service messages never enter records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var observer = TestObserver.init(arena.allocator());
    var context = Context.init(observer.logger(), "intake");
    context.record.reason = &@as([size_max + 1]u8, @splat('x'));
    context.emit();
    try std.testing.expectEqual(@as(usize, 0), observer.records.items.len);
    context.record.reason = null;
    const Diagnostic = struct {
        kind: Kind,
        const Kind = struct {
            code_value: []const u8 = "AccessDeniedException",
            pub fn code(self: @This()) []const u8 {
                return self.code_value;
            }
            pub fn httpStatus(_: @This()) u16 {
                return 403;
            }
            pub fn requestId(_: @This()) []const u8 {
                return "service-request";
            }
        };
    };
    context.aws_error(error.ServiceError, &Diagnostic{ .kind = .{} });
    context.aws_error(error.ConnectionResetByPeer, &Diagnostic{ .kind = .{} });
    try std.testing.expectEqualStrings("AccessDeniedException", observer.records.items[0].service_code.?);
    try std.testing.expectEqual(@as(?u16, 403), observer.records.items[0].service_http_status);
    try std.testing.expectEqualStrings("service-request", observer.records.items[0].service_request_id.?);
    try std.testing.expect(observer.records.items[0].transport_error == null);
    try std.testing.expect(observer.records.items[1].service_code == null);
    try std.testing.expectEqualStrings("ConnectionResetByPeer", observer.records.items[1].transport_error.?);
    context.aws_error(error.ServiceError, &Diagnostic{ .kind = .{ .code_value = "ConditionalCheckFailedException" } });
    try std.testing.expectEqual(Level.INFO, observer.records.items[2].level);
    context.aws_error(error.ServiceError, &Diagnostic{ .kind = .{ .code_value = "unsafe caller text" } });
    try std.testing.expect(observer.records.items[3].service_code == null);
    try std.testing.expect(!@hasField(Record, "body"));
    try std.testing.expect(!@hasField(Record, "tenant"));
    try std.testing.expect(!@hasField(Record, "token"));
}

test "HTTP recovery and service rejection after a transport fault retain call correlation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var observer = TestObserver.init(arena.allocator());
    const trace = Context.init(observer.logger(), "seat_completion");
    const id = "baadbaad-0000-4000-8000-000000000001".*;
    for ([_]aws.http.TransportOutcome.Result{ .success, .service_error }) |result| {
        observer.records.clearRetainingCapacity();
        var call: AwsCall = .{ .trace = &trace, .service_operation = "DynamoDB.UpdateItem" };
        const hook = call.options(&.{}).transport_failure_observer.?;
        hook.on_failure(hook.user_data, .{
            .invocation_id = id,
            .phase = .send,
            .sdk_error = error.RequestFailed,
            .cause = error.ConnectionResetByPeer,
            .connection_reused = true,
            .connection_idle_ms = 92000,
            .connection_marked_closing = true,
            .effective_max_attempts = 3,
        });
        const status: u16 = if (result == .success) 200 else 400;
        hook.on_outcome.?(hook.user_data, .{
            .invocation_id = id,
            .result = result,
            .attempts = 3,
            .transport_failures = 1,
            .status = status,
        });
        const records = observer.records.items;
        try std.testing.expectEqual(2, records.len);
        try std.testing.expectEqualStrings(&id, records[0].sdk_invocation_id.?);
        try std.testing.expectEqual(92000, records[0].transport_connection_idle_ms.?);
        try std.testing.expectEqualStrings(&id, records[1].sdk_invocation_id.?);
        try std.testing.expectEqualStrings(@tagName(result), records[1].transport_result.?);
        try std.testing.expectEqual(status, records[1].service_http_status.?);
        try std.testing.expectEqual(3, records[1].transport_attempts.?);
        try std.testing.expectEqual(1, records[1].transport_failures.?);
        try std.testing.expectEqual(null, records[1].transport_error);
        try std.testing.expectEqual(if (result == .success) Level.INFO else Level.ERROR, records[1].level);
        try std.testing.expectEqual(null, trace.record.sdk_invocation_id);
    }
}

test "maximum native status detail fits the fixed buffer with correlation metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var observer = TestObserver.init(arena.allocator());
    var context = Context.init(observer.logger(), "tigerbeetle_executor");
    context.identify(std.math.maxInt(u128));
    context.record.sqs_message_id = "sqs-message";
    var counts: [64]NativeCount = undefined;
    for (&counts, 0..) |*count, index| count.* = .{
        .family = "create_transfers",
        .code = std.math.maxInt(u32) - @as(u32, @intCast(index)),
        .count = 64,
    };
    context.record.native_status_counts = &counts;
    context.finish(.INFO, "native", "native_status", null);
    context.emit();
    try std.testing.expectEqual(@as(usize, 1), observer.records.items.len);
    try std.testing.expectEqual(@as(usize, 64), observer.records.items[0].native_status_counts.?.len);
}
