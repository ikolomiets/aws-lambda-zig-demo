const std = @import("std");
const aws = @import("aws");
const lambda = @import("aws-lambda");
const processor_message = @import("processor_message");
const operation = @import("operation");
const logging = @import("outcome_log");
const observability = @import("operation_observability");
const component = "tigerbeetle_completion";
const operation_persistence = @import("operation_persistence");

pub const std_options: std.Options = .{
    .log_scope_levels = &.{
        .{
            .scope = .tiger_beetle_completion_processor,
            .level = .debug,
        },
        .{
            .scope = .aws_sdk,
            .level = .debug,
        },
    },
};

const Allocator = std.mem.Allocator;
const sqs_queue = @import("sqs_queue");
const runtime_tests_enabled = if (@import("builtin").is_test)
    @import("runtime_test_options").enabled
else
    false;

comptime {
    std.debug.assert(processor_message.encoded_size_max > operation.result_size_max);
}

var runtime_invocation: ?RuntimeInvocation = null;

const RuntimeInvocation = struct {
    persistence: CompletionPersistence,
    batch_size: u8,
};

pub fn main(init: std.process.Init) void {
    var resources: RuntimeResources = undefined;
    resources.init(init) catch |err| {
        var trace = logging.Context.init(.{}, component);
        trace.finish(.ERROR, "initialization", "retry", @errorName(err));
        trace.emit();
        return;
    };
    defer resources.deinit();

    installRuntimeInvocation(.{
        .persistence = CompletionPersistence.init(&resources),
        .batch_size = resources.batch_size,
    });
    defer uninstallRuntimeInvocation();
    lambda.handle(init, handler, .{});
}

fn handler(ctx: lambda.Context, event: []const u8) ![]const u8 {
    const invocation = runtime_invocation orelse return error.PersistenceNotInitialized;
    var clock: RuntimeClock = .{ .io = ctx.io };
    return handle_invocation_observed(
        ctx.arena,
        event,
        invocation.persistence,
        Clock.init(&clock),
        invocation.batch_size,
        .{
            .request_id = ctx.request.id,
            .metrics = logging.metrics.Sink.runtime(ctx.io, @field(ctx, "_").kv),
        },
    );
}

const RuntimeResources = struct {
    batch_size: u8,
    config: aws.Config,
    persistence: operation_persistence.Persistence,

    fn init(resources: *RuntimeResources, process_init: std.process.Init) !void {
        resources.batch_size = try sqs_queue.configured_batch_size(process_init.environ_map);
        resources.config = aws.Config.load(
            process_init.gpa,
            process_init.io,
            process_init.environ_map,
            .{},
        ) catch return error.AWSConfigurationFailure;
        errdefer resources.config.deinit();

        operation_persistence.Persistence.init(
            &resources.persistence,
            process_init.gpa,
            &resources.config,
            process_init.environ_map,
        ) catch return error.PersistenceConfigurationFailure;
    }

    fn deinit(resources: *RuntimeResources) void {
        resources.persistence.deinit();
        resources.config.deinit();
        resources.* = undefined;
    }

    pub fn complete_by_id_observed(
        resources: *RuntimeResources,
        arena: Allocator,
        operation_id: u128,
        completion: *const operation.Completion,
        now: operation.UnixSeconds,
        trace: *const logging.Context,
    ) !void {
        return resources.persistence.complete_by_id_observed(
            arena,
            operation_id,
            completion,
            now,
            trace,
        );
    }
};

const CompletionPersistence = struct {
    context: *anyopaque,
    complete_by_id_fn: *const fn (
        *anyopaque,
        Allocator,
        u128,
        *const operation.Completion,
        operation.UnixSeconds,
        *const logging.Context,
    ) anyerror!void,

    fn init(pointer: anytype) CompletionPersistence {
        const Pointer = @TypeOf(pointer);
        const pointer_info = @typeInfo(Pointer);
        comptime std.debug.assert(pointer_info == .pointer);
        comptime std.debug.assert(pointer_info.pointer.size == .one);

        const Adapter = struct {
            fn completeById(
                context: *anyopaque,
                arena: Allocator,
                operation_id: u128,
                completion: *const operation.Completion,
                now: operation.UnixSeconds,
                trace: *const logging.Context,
            ) anyerror!void {
                const self: Pointer = @ptrCast(@alignCast(context));
                if (comptime @hasDecl(pointer_info.pointer.child, "complete_by_id_observed")) {
                    return self.complete_by_id_observed(arena, operation_id, completion, now, trace);
                }
                return self.completeById(arena, operation_id, completion, now);
            }
        };
        return .{
            .context = pointer,
            .complete_by_id_fn = Adapter.completeById,
        };
    }

    fn completeById(
        persistence: CompletionPersistence,
        arena: Allocator,
        operation_id: u128,
        completion: *const operation.Completion,
        now: operation.UnixSeconds,
        trace: *const logging.Context,
    ) !void {
        return persistence.complete_by_id_fn(
            persistence.context,
            arena,
            operation_id,
            completion,
            now,
            trace,
        );
    }
};

const RuntimeClock = struct {
    io: std.Io,

    fn now(clock: *RuntimeClock) operation.UnixSeconds {
        return std.Io.Clock.real.now(clock.io).toSeconds();
    }
};

const Clock = struct {
    context: *anyopaque,
    now_fn: *const fn (*anyopaque) operation.UnixSeconds,

    fn init(pointer: anytype) Clock {
        const Pointer = @TypeOf(pointer);
        const pointer_info = @typeInfo(Pointer);
        comptime std.debug.assert(pointer_info == .pointer);
        comptime std.debug.assert(pointer_info.pointer.size == .one);

        const Adapter = struct {
            fn now(context: *anyopaque) operation.UnixSeconds {
                const self: Pointer = @ptrCast(@alignCast(context));
                return self.now();
            }
        };
        return .{ .context = pointer, .now_fn = Adapter.now };
    }

    fn now(clock: Clock) operation.UnixSeconds {
        return clock.now_fn(clock.context);
    }
};

fn installRuntimeInvocation(invocation: RuntimeInvocation) void {
    std.debug.assert(runtime_invocation == null);
    runtime_invocation = invocation;
}

fn uninstallRuntimeInvocation() void {
    std.debug.assert(runtime_invocation != null);
    runtime_invocation = null;
}

const RecordOutcome = enum {
    acknowledged,
    retry,
};

fn handleInvocation(
    allocator: Allocator,
    event: []const u8,
    persistence: CompletionPersistence,
    clock: Clock,
) ![]const u8 {
    return handle_invocation_observed(allocator, event, persistence, clock, 1, .{});
}

fn handle_invocation_observed(
    allocator: Allocator,
    event: []const u8,
    persistence: CompletionPersistence,
    clock: Clock,
    batch_size: u8,
    logger: logging.Logger,
) ![]const u8 {
    std.debug.assert(batch_size > 0);
    std.debug.assert(batch_size <= sqs_queue.batch_size_max);
    var trace = logging.Context.init(logger, component);
    trace.record.stage = "event_parse";
    const sqs_event = lambda.sqs.parseEvent(allocator, event) catch |err| {
        trace.finish(.ERROR, "event_parse", "retry", @errorName(err));
        trace.emit();
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return error.MalformedSQSEvent;
    };
    defer sqs_event.deinit(allocator);
    if (sqs_event.records.len == 0) {
        trace.finish(.ERROR, "event_parse", "retry", "EmptySQSEvent");
        trace.emit();
        return error.EmptySQSEvent;
    }
    const record_count = @min(sqs_event.records.len, batch_size);
    const deferred = sqs_event.records[record_count..];
    for (deferred) |record| {
        if (record.message_id.len == 0) {
            trace.finish(.ERROR, "event_parse", "retry", "InvalidInput");
            trace.emit();
            return error.MalformedSQSEvent;
        }
    }

    const failures = try allocator.alloc(lambda.sqs.BatchItemFailure, sqs_event.records.len);
    defer allocator.free(failures);
    var failure_count: usize = 0;
    for (sqs_event.records[0..record_count]) |*record| {
        var record_trace = logging.Context.init(logger, component);
        record_trace.record.sqs_message_id = record.message_id;
        const outcome = process_record_observed(
            allocator,
            record.body,
            persistence,
            clock,
            &record_trace,
        );
        if (outcome == .retry) {
            std.debug.assert(failure_count < failures.len);
            failures[failure_count] = .{ .item_identifier = record.message_id };
            failure_count += 1;
        }
        record_trace.emit();
        record_trace.emit_record_outcome();
    }
    std.debug.assert(failure_count <= record_count);
    for (deferred) |record| {
        failures[failure_count] = .{ .item_identifier = record.message_id };
        failure_count += 1;
    }
    std.debug.assert(failure_count <= failures.len);
    return lambda.sqs.encodeResponse(allocator, .{
        .batch_item_failures = failures[0..failure_count],
    }) catch |err| {
        trace.finish(.ERROR, "response_encode", "retry", @errorName(err));
        trace.emit();
        return err;
    };
}

fn processRecord(
    arena: Allocator,
    message_id: []const u8,
    body: []const u8,
    persistence: CompletionPersistence,
    clock: Clock,
) RecordOutcome {
    var trace = logging.Context.init(.{}, component);
    trace.record.sqs_message_id = message_id;
    defer trace.emit();
    return process_record_observed(arena, body, persistence, clock, &trace);
}

fn process_record_observed(
    arena: Allocator,
    body: []const u8,
    persistence: CompletionPersistence,
    clock: Clock,
    trace: *logging.Context,
) RecordOutcome {
    trace.record.stage = "envelope_decode";
    const message = processor_message.decode(arena, body) catch |err| {
        trace.finish(.ERROR, "envelope_decode", if (err == error.OutOfMemory) "retry" else "acknowledged_invalid", @errorName(err));
        return if (err == error.OutOfMemory) .retry else .acknowledged;
    };
    trace.identify(message.operation_id);
    trace.record.command = observability.recognized_command(&message.context);
    const result = interpret_result(&message.body) catch |err| {
        if (err == error.OutOfMemory) {
            trace.finish(.ERROR, "result_interpret", "retry", @errorName(err));
            return .retry;
        }
        trace.record.reason = @errorName(err);
        const invalid: Entry = .{
            .operation_id = message.operation_id,
            .result = .{ .failure = .{ .string = @errorName(err) } },
        };
        return persistCompletion(arena, &invalid, persistence, clock, trace);
    };
    const entry: Entry = .{ .operation_id = message.operation_id, .result = result };
    return persistCompletion(arena, &entry, persistence, clock, trace);
}

const Entry = struct {
    operation_id: u128,
    result: operation.Completion,
};

// The final processor owns terminal interpretation, including first-member replay success.
fn interpret_result(body: *const std.json.Value) !operation.Completion {
    if (body.* != .object) return error.InvalidTigerBeetleResult;
    for (body.object.keys()) |key| {
        if (!std.mem.eql(u8, key, "create_accounts") and
            !std.mem.eql(u8, key, "create_transfers") and
            !std.mem.eql(u8, key, "lookup_accounts") and
            !std.mem.eql(u8, key, "error")) return error.InvalidTigerBeetleResult;
    }
    var success = !body.object.contains("error");
    var count: usize = 0;
    for ([_][]const u8{ "create_accounts", "create_transfers", "lookup_accounts" }, 0..) |family, index| {
        const list = body.object.get(family) orelse return error.InvalidTigerBeetleResult;
        if (list != .array) return error.InvalidTigerBeetleResult;
        count += list.array.items.len;
        if (index < 2) {
            if (!try creation_success(list.array.items)) success = false;
        } else {
            for (list.array.items) |entry| {
                if (entry == .null) {
                    success = false;
                    continue;
                }
                if (entry != .object) return error.InvalidTigerBeetleResult;
                const code = entry.object.get("error_code") orelse return error.InvalidTigerBeetleResult;
                if (code != .null) return error.InvalidTigerBeetleResult;
                if (entry.object.get("account")) |account| {
                    if (account != .object or entry.object.contains("message")) return error.InvalidTigerBeetleResult;
                } else {
                    const message = entry.object.get("message") orelse return error.InvalidTigerBeetleResult;
                    if (message != .string) return error.InvalidTigerBeetleResult;
                    success = false;
                }
            }
        }
    }
    if (count == 0 and success) return error.InvalidTigerBeetleResult;
    const result: operation.Completion = if (success) .{ .success = body.* } else .{ .failure = body.* };
    _ = try operation.completionEncodedSize(&result);
    return result;
}

fn creation_success(entries: []const std.json.Value) !bool {
    if (entries.len == 0) return true;
    var created: usize = 0;
    var decisive: ?usize = null;
    var replay = false;
    var diagnostic = false;
    for (entries, 0..) |entry, index| {
        if (entry == .null) {
            diagnostic = true;
            continue;
        }
        if (entry != .object) return error.InvalidTigerBeetleResult;
        const code = entry.object.get("error_code") orelse return error.InvalidTigerBeetleResult;
        if (code == .null) {
            const message = entry.object.get("message") orelse return error.InvalidTigerBeetleResult;
            if (message != .string) return error.InvalidTigerBeetleResult;
            diagnostic = true;
            continue;
        }
        if (code != .string) return error.InvalidTigerBeetleResult;
        if (std.mem.eql(u8, code.string, "created")) {
            created += 1;
        } else if (!std.mem.eql(u8, code.string, "linked_event_failed")) {
            if (decisive != null) return error.InvalidTigerBeetleResult;
            decisive = index;
            replay = index == 0 and std.mem.eql(u8, code.string, "exists");
        }
    }
    if (diagnostic) return false;
    if (created == entries.len) return true;
    if (created != 0 or decisive == null) return error.InvalidTigerBeetleResult;
    return replay;
}

fn persistCompletion(
    arena: Allocator,
    entry: *const Entry,
    persistence: CompletionPersistence,
    clock: Clock,
    trace: *logging.Context,
) RecordOutcome {
    trace.record.stage = "persist";
    const now = clock.now();
    persistence.completeById(arena, entry.operation_id, &entry.result, now, trace) catch |err| {
        if (err == error.OperationConflict) {
            trace.finish(.INFO, "persist", "acknowledged_conflict", @errorName(err));
            return .acknowledged;
        }
        trace.finish(.ERROR, "persist", "retry", @errorName(err));
        return .retry;
    };
    trace.record.result_type = logging.result_type(&entry.result);
    trace.finish(.INFO, "persist", "finalized", trace.record.reason);
    return .acknowledged;
}

const test_call_count_max = sqs_queue.batch_size_max;
const test_uuid = "00112233-4455-6677-8899-aabbccddeeff";
const test_uuid_2 = "ffeeddcc-bbaa-9988-7766-554433221100";

const FakePersistence = struct {
    operation_ids: [test_call_count_max]u128 = undefined,
    completions: [test_call_count_max]operation.Completion = undefined,
    times: [test_call_count_max]operation.UnixSeconds = undefined,
    errors: [test_call_count_max]?anyerror = @splat(null),
    clock: ?*const FakeClock = null,
    call_count: u8 = 0,

    fn completeById(
        fake: *FakePersistence,
        arena: Allocator,
        operation_id: u128,
        completion: *const operation.Completion,
        now: operation.UnixSeconds,
    ) !void {
        _ = arena;
        std.debug.assert(fake.call_count < test_call_count_max);
        if (fake.clock) |clock| {
            std.debug.assert(clock.sample_count == fake.call_count + 1);
        }
        const index = fake.call_count;
        fake.operation_ids[index] = operation_id;
        fake.completions[index] = completion.*;
        fake.times[index] = now;
        fake.call_count += 1;
        if (fake.errors[index]) |err| return err;
    }
};

const FakeClock = struct {
    times: [test_call_count_max]operation.UnixSeconds = undefined,
    sample_count: u8 = 0,

    fn init(times: []const operation.UnixSeconds) FakeClock {
        std.debug.assert(times.len > 0);
        std.debug.assert(times.len <= test_call_count_max);
        var clock: FakeClock = .{};
        @memcpy(clock.times[0..times.len], times);
        return clock;
    }

    fn now(clock: *FakeClock) operation.UnixSeconds {
        std.debug.assert(clock.sample_count < test_call_count_max);
        const now_value = clock.times[clock.sample_count];
        clock.sample_count += 1;
        return now_value;
    }
};

const testEvent = @import("runtime_test_support").sqs_batch_event;

fn expectCompletionJSON(
    expected: []const u8,
    completion: *const operation.Completion,
) !void {
    var buffer: [operation.result_size_max]u8 = undefined;
    try std.testing.expectEqualStrings(
        expected,
        try operation.writeCompletionJSON(&buffer, completion),
    );
}

test "completion derives success and failure from native bodies and preserves details" {
    const cases = [_]struct { body: []const u8, success: bool }{
        .{ .body = "{\"create_accounts\":[{\"error_code\":\"created\"}],\"create_transfers\":[],\"lookup_accounts\":[]}", .success = true },
        .{ .body = "{\"create_accounts\":[{\"error_code\":\"exists\"},{\"error_code\":\"linked_event_failed\"}],\"create_transfers\":[],\"lookup_accounts\":[]}", .success = true },
        .{ .body = "{\"create_accounts\":[],\"create_transfers\":[],\"lookup_accounts\":[{\"error_code\":null,\"message\":\"Account was not found.\"}]}", .success = false },
        .{ .body = "{\"create_accounts\":[],\"create_transfers\":[{\"error_code\":\"exists\"},{\"error_code\":\"linked_event_failed\"}],\"lookup_accounts\":[]}", .success = true },
        .{ .body = "{\"create_accounts\":[],\"create_transfers\":[{\"error_code\":\"pending_transfer_has_different_amount\"}],\"lookup_accounts\":[]}", .success = false },
        .{ .body = "{\"create_accounts\":[],\"create_transfers\":[{\"error_code\":\"pending_transfer_already_posted\"}],\"lookup_accounts\":[]}", .success = false },
        .{ .body = "{\"create_accounts\":[],\"create_transfers\":[{\"error_code\":\"pending_transfer_already_voided\"}],\"lookup_accounts\":[]}", .success = false },
        .{ .body = "{\"create_accounts\":[],\"create_transfers\":[{\"error_code\":\"pending_transfer_expired\"}],\"lookup_accounts\":[]}", .success = false },
        .{ .body = "{\"create_accounts\":[{\"error_code\":\"linked_event_failed\"},{\"error_code\":\"exists\"}],\"create_transfers\":[],\"lookup_accounts\":[]}", .success = false },
        .{ .body = "{\"create_accounts\":[],\"create_transfers\":[],\"lookup_accounts\":[],\"error\":{\"message\":\"Invalid Body.\"}}", .success = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const input = try std.fmt.allocPrint(arena.allocator(), "{{\"operation_id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":{s}}}", .{case.body});
        var store: FakePersistence = .{};
        const response = try test_support.invoke(arena.allocator(), input, &store);
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
        try std.testing.expectEqual(@as(u8, 1), store.call_count);
        try std.testing.expectEqual(case.success, store.completions[0] == .success);
        const value = switch (store.completions[0]) {
            .success, .failure => |body| body,
        };
        const actual = try std.json.Stringify.valueAlloc(arena.allocator(), value, .{});
        try std.testing.expectEqualStrings(case.body, actual);
    }
}

/// Cross-component tests enter the same SQS/codec/persistence boundary as the runtime.
pub const test_support = if (@import("builtin").is_test) struct {
    pub const interpret = interpret_result;
    pub fn invoke(allocator: Allocator, message: []const u8, store: anytype) ![]const u8 {
        var clock = FakeClock.init(&(@as([10]operation.UnixSeconds, @splat(1_800_000_000))));
        return handleInvocation(allocator, try testEvent(allocator, &.{message}), CompletionPersistence.init(store), Clock.init(&clock));
    }
} else struct {};

test "completion retries transient writes acknowledges conflicts and never writes malformed envelopes" {
    const input = "{\"operation_id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":{\"create_accounts\":[{\"error_code\":\"created\"}],\"create_transfers\":[],\"lookup_accounts\":[]}}";
    for ([_]?anyerror{ null, error.OperationConflict, error.AWSFailure, error.OutOfMemory }) |failure| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var store: FakePersistence = .{};
        store.errors[0] = failure;
        const response = try test_support.invoke(arena.allocator(), input, &store);
        const retry = if (failure) |err| err == error.AWSFailure or err == error.OutOfMemory else false;
        try std.testing.expectEqualStrings(if (retry)
            "{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"}]}"
        else
            "{\"batchItemFailures\":[]}", response);
        try std.testing.expectEqual(@as(u8, 1), store.call_count);
        try std.testing.expectEqual(try operation.uuidFromString(test_uuid), store.operation_ids[0]);
        try std.testing.expectEqual(@as(i64, 1_800_000_000), store.times[0]);
    }
    for ([_][]const u8{ "{}", "{\"operation_id\":\"bad\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":true}", "{\"results\":[]}" }) |invalid| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var store: FakePersistence = .{};
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", try test_support.invoke(arena.allocator(), invalid, &store));
        try std.testing.expectEqual(@as(u8, 0), store.call_count);
    }
}

test "valid identity with invalid native body persists diagnostic and decode allocation failure retries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input = "{\"operation_id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":true}";
    var store: FakePersistence = .{};
    _ = try test_support.invoke(arena.allocator(), input, &store);
    try std.testing.expectEqualStrings("InvalidTigerBeetleResult", store.completions[0].failure.string);
    var clock = FakeClock.init(&.{1});
    const outcome = processRecord(std.testing.failing_allocator, "source", input, CompletionPersistence.init(&store), Clock.init(&clock));
    try std.testing.expect(outcome == .retry);
    try std.testing.expectEqual(@as(u8, 1), store.call_count);
    try std.testing.expectEqual(@as(u8, 0), clock.sample_count);
}

test "completion rejects empty or malformed SQS events before persistence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const storage = arena.allocator();
    var store: FakePersistence = .{};
    var clock = FakeClock.init(&.{1});
    const persistence = CompletionPersistence.init(&store);
    try std.testing.expectError(error.EmptySQSEvent, handleInvocation(storage, try testEvent(storage, &.{}), persistence, Clock.init(&clock)));
    try std.testing.expectError(error.MalformedSQSEvent, handleInvocation(storage, "{}", persistence, Clock.init(&clock)));
    const message = "{\"operation_id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\"," ++
        "\"context\":null,\"processor_grants\":null,\"body\":true}";
    const delivery = try testEvent(storage, &.{ message, message });
    for ([_][2][]const u8{
        .{ "\"message-1\"", "\"\"" },
        .{ "\"receiptHandle\":\"receipt-1\"", "\"receiptHandle\":null" },
    }) |replacement| {
        const malformed = try std.mem.replaceOwned(u8, storage, delivery, replacement[0], replacement[1]);
        try std.testing.expectError(error.MalformedSQSEvent, handleInvocation(
            storage,
            malformed,
            persistence,
            Clock.init(&clock),
        ));
    }
    try std.testing.expectEqual(0, store.call_count);
    try std.testing.expectEqual(0, clock.sample_count);
}

test "completion retries failed writes and defers records beyond its configured batch size" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const body = ",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null," ++
        "\"body\":{\"create_accounts\":[{\"error_code\":\"created\"}]," ++
        "\"create_transfers\":[],\"lookup_accounts\":[]}}";
    const first = "{\"operation_id\":\"" ++ test_uuid ++ "\"" ++ body;
    const second = "{\"operation_id\":\"" ++ test_uuid_2 ++ "\"" ++ body;
    const event = try testEvent(arena, &.{ first, "invalid", second, first, "invalid deferred" });
    for ([_]u8{ 3, 5 }) |batch_size| {
        var store: FakePersistence = .{};
        store.errors[0] = error.AWSFailure;
        store.errors[2] = error.AWSFailure;
        var clock = FakeClock.init(&.{ 1, 2, 3 });
        var observer = logging.TestObserver.init(arena);
        const response = try handle_invocation_observed(
            arena,
            event,
            CompletionPersistence.init(&store),
            Clock.init(&clock),
            batch_size,
            observer.logger(),
        );
        const expected = "{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"}," ++
            "{\"itemIdentifier\":\"message-3\"}";
        try std.testing.expectEqualStrings(if (batch_size == 3)
            expected ++ ",{\"itemIdentifier\":\"message-4\"}]}"
        else
            expected ++ "]}", response);
        try std.testing.expectEqual(@as(u8, if (batch_size == 3) 2 else 3), store.call_count);
        try std.testing.expectEqual(store.call_count, clock.sample_count);
        try std.testing.expectEqual(try operation.uuidFromString(test_uuid), store.operation_ids[0]);
        try std.testing.expectEqual(try operation.uuidFromString(test_uuid_2), store.operation_ids[1]);
        try std.testing.expectEqual(batch_size, observer.records.items.len);
    }
}

test "completion persists a batch at the configured maximum" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const message = "{\"operation_id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\"," ++
        "\"context\":null,\"processor_grants\":null,\"body\":true}";
    const bodies: [sqs_queue.batch_size_max][]const u8 = @splat(message);
    const times: [bodies.len]operation.UnixSeconds = @splat(1);
    var clock = FakeClock.init(&times);
    var store: FakePersistence = .{};
    const response = try handle_invocation_observed(
        arena,
        try testEvent(arena, &bodies),
        CompletionPersistence.init(&store),
        Clock.init(&clock),
        bodies.len,
        .{},
    );
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(bodies.len, store.call_count);
}

test "completion summary reports durable Results, unknown conflicts and retries" {
    const cases = [_]struct { body: []const u8, failure: ?anyerror = null, outcome: []const u8, result_type: ?[]const u8 }{
        .{ .body = "{\"create_accounts\":[{\"error_code\":\"created\"}],\"create_transfers\":[],\"lookup_accounts\":[]}", .outcome = "finalized", .result_type = "SUCCESS" },
        .{ .body = "{\"create_accounts\":[],\"create_transfers\":[],\"lookup_accounts\":[null]}", .outcome = "finalized", .result_type = "FAILURE" },
        .{ .body = "true", .outcome = "finalized", .result_type = "FAILURE" },
        .{ .body = "true", .failure = error.OperationConflict, .outcome = "acknowledged_conflict", .result_type = null },
        .{ .body = "true", .failure = error.AWSFailure, .outcome = "retry", .result_type = null },
    };
    for (cases) |case| {
        var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer storage.deinit();
        const arena = storage.allocator();
        var observer = logging.TestObserver.init(arena);
        observer.fail = true;
        var metrics_observer: logging.metrics.TestObserver = .{ .arena = arena };
        var logger = observer.logger();
        logger.metrics = metrics_observer.sink();
        var store: FakePersistence = .{};
        store.errors[0] = case.failure;
        var clock = FakeClock.init(&.{1});
        const payload = try std.json.parseFromSlice(std.json.Value, arena, case.body, .{});
        const input = try processor_message.encode(arena, &.{ .operation_id = 1, .tenant = "tenant-a", .body = payload.value, .context = .null });
        const response = try handle_invocation_observed(arena, try testEvent(arena, &.{input}), CompletionPersistence.init(&store), Clock.init(&clock), 1, logger);
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, response, .{});
        try std.testing.expectEqual(@as(usize, @intFromBool(if (case.failure) |err| err == error.AWSFailure else false)), parsed.value.object.get("batchItemFailures").?.array.items.len);
        try std.testing.expectEqual(@as(usize, 1), observer.records.items.len);
        const record = observer.records.items[0];
        try std.testing.expectEqualStrings(case.outcome, record.outcome);
        try std.testing.expectEqualDeep(case.result_type, record.result_type);
        try std.testing.expectEqual(@as(u8, 1), store.call_count);
        try std.testing.expectEqual(1, metrics_observer.records.items.len);
        const metric = metrics_observer.records.items[0];
        try std.testing.expectEqualStrings(component, metric.get("Component").?.string);
        try std.testing.expectEqualStrings(case.outcome, metric.get("Outcome").?.string);
        try std.testing.expectEqual(1, metric.get("Records").?.integer);
    }
}

test "invalid completion envelopes log an error without claiming or persisting a Result" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var observer = logging.TestObserver.init(arena);
    var store: FakePersistence = .{};
    var clock = FakeClock.init(&.{1});
    const response = try handle_invocation_observed(arena, try testEvent(arena, &.{"invalid"}), CompletionPersistence.init(&store), Clock.init(&clock), 1, observer.logger());
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(@as(u8, 0), store.call_count);
    try std.testing.expectEqual(@as(usize, 1), observer.records.items.len);
    const record = observer.records.items[0];
    try std.testing.expectEqualStrings("acknowledged_invalid", record.outcome);
    try std.testing.expectEqualStrings("envelope_decode", record.stage);
    try std.testing.expectEqual(logging.Level.ERROR, record.level);
    try std.testing.expect(record.result_type == null);
}

test "runtime integration: Completion retries a transient write then acknowledges durable success" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const runtime = @import("runtime_test_support");
    var fixture: runtime.Fixture = .{};
    defer fixture.deinit();
    const allocator = fixture.allocator();
    const Store = struct {
        allocator: Allocator,
        calls: u8 = 0,
        saved_id: ?u128 = null,
        saved_result: []const u8 = "",
        saved_time: operation.UnixSeconds = 0,

        fn completeById(
            self: *@This(),
            _: Allocator,
            id: u128,
            completion: *const operation.Completion,
            now: operation.UnixSeconds,
        ) !void {
            std.debug.assert(self.calls < 2);
            self.calls += 1;
            if (self.calls == 1) return error.AWSFailure;
            var buffer: [operation.result_size_max]u8 = undefined;
            self.saved_result = try self.allocator.dupe(
                u8,
                try operation.writeCompletionJSON(&buffer, completion),
            );
            self.saved_id = id;
            self.saved_time = now;
        }
    };
    const input = "{\"operation_id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\"," ++
        "\"context\":null,\"processor_grants\":null,\"body\":{\"create_accounts\":[{\"error_code\":\"created\"}]," ++
        "\"create_transfers\":[],\"lookup_accounts\":[]}}";
    const event = try testEvent(allocator, &.{input});
    try fixture.init(&.{
        .{
            .request_id = "completion-1",
            .payload = event,
            .invocation_id = "write-attempt-1",
            .xray_trace = "write-trace-1",
        },
        .{
            .request_id = "completion-2",
            .payload = event,
            .invocation_id = "write-attempt-2",
            .xray_trace = "write-trace-2",
        },
    });
    var store: Store = .{ .allocator = allocator };
    installRuntimeInvocation(.{
        .persistence = CompletionPersistence.init(&store),
        .batch_size = 1,
    });
    defer uninstallRuntimeInvocation();

    try fixture.run_handler(.{}, handler);
    try fixture.tester.expectPath(0, "/2018-06-01/runtime/invocation/completion-1/response");
    try fixture.tester.expectBody(0, "{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"}]}");
    try fixture.tester.expectPath(1, "/2018-06-01/runtime/invocation/completion-2/response");
    try fixture.tester.expectBody(1, "{\"batchItemFailures\":[]}");
    try std.testing.expectEqual(@as(u8, 2), store.calls);
    try std.testing.expectEqual(try operation.uuidFromString(test_uuid), store.saved_id.?);
    try std.testing.expect(store.saved_time > 0);
    try std.testing.expectEqualStrings(
        "{\"type\":\"SUCCESS\",\"payload\":{\"create_accounts\":[{\"error_code\":\"created\"}]," ++
            "\"create_transfers\":[],\"lookup_accounts\":[]}}",
        store.saved_result,
    );
}
