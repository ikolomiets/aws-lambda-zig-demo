const std = @import("std");
const aws = @import("aws");
const dynamodb = @import("dynamodb");
const lambda = @import("aws-lambda");
const operation = @import("operation");
const operations = @import("operation_persistence");
const messages = @import("processor_message");
const seat = @import("seat_reservation");
const events = @import("seat_reservation_persistence");
const submission = @import("seat_reservation_processor");
const sqs_queue = @import("sqs_queue");
const logging = @import("outcome_log");
const seat_metrics = @import("seat_metrics");
const component = "seat_completion";
const Allocator = std.mem.Allocator;
const test_support = @import("seat_test_support");
const runtime_tests_enabled = if (@import("builtin").is_test)
    @import("runtime_test_options").enabled
else
    false;

pub const Options = struct {
    batch_size: usize,
    logger: logging.Logger = .{},
    operations_table: []const u8,
    events_table: []const u8 = "Events",
    now: operation.UnixSeconds,
    response_allocator: ?Allocator = null,
    scratch_allocator: ?Allocator = null,
    ready_cache: ?*events.ReadyCache = null,
    deadline: ?submission.BatchDeadline = null,
};
var runtime: ?*const InvocationAdapter = null;

pub fn main(init: std.process.Init) void {
    var resources: Runtime = undefined;
    resources.init(init) catch |err| {
        var trace = logging.Context.init(.{}, component);
        trace.finish(.ERROR, "initialization", "retry", @errorName(err));
        trace.emit();
        return;
    };
    defer resources.deinit();
    var adapter: InvocationAdapter = undefined;
    adapter.init(&resources, &.{
        .batch_size = resources.batch_size,
        .operations_table = resources.persistence.table_name,
        .events_table = resources.events_table,
        .now = 0, // Replaced by the handler's current invocation clock.
        .ready_cache = &resources.ready_cache,
    });
    install_runtime_adapter(&adapter);
    defer uninstall_runtime_adapter();
    lambda.handle(init, handler, .{});
}

fn handler(context: lambda.Context, input: []const u8) ![]const u8 {
    const adapter = runtime orelse return error.NotInitialized;
    var options = adapter.options;
    options.logger.request_id = context.request.id;
    options.logger.metrics = logging.metrics.Sink.runtime(context.io, @field(context, "_").kv);
    options.scratch_allocator = context.gpa;
    options.now = std.Io.Clock.real.now(context.io).toSeconds();
    options.deadline = .{ .io = context.io, .timestamp_ms = context.request.deadline_ms };
    return adapter.invoke(adapter.backend, context.arena, input, &options);
}

// Erase only the backend type; every adapter runs the same invocation implementation.
const InvocationAdapter = struct {
    backend: *anyopaque,
    options: Options,
    invoke: *const fn (*anyopaque, Allocator, []const u8, *const Options) anyerror![]const u8,

    fn init(self: *InvocationAdapter, backend: anytype, options: *const Options) void {
        const Pointer = @TypeOf(backend);
        comptime std.debug.assert(@typeInfo(Pointer) == .pointer);
        comptime std.debug.assert(@typeInfo(Pointer).pointer.size == .one);
        const Bridge = struct {
            fn invoke(
                pointer: *anyopaque,
                arena: Allocator,
                input: []const u8,
                invocation_options: *const Options,
            ) anyerror![]const u8 {
                const typed_backend: Pointer = @ptrCast(@alignCast(pointer));
                return handle_invocation(arena, input, invocation_options, typed_backend);
            }
        };
        self.* = .{ .backend = backend, .options = options.*, .invoke = Bridge.invoke };
    }
};

fn install_runtime_adapter(adapter: *const InvocationAdapter) void {
    std.debug.assert(runtime == null);
    runtime = adapter;
    std.debug.assert(runtime != null);
}

fn uninstall_runtime_adapter() void {
    std.debug.assert(runtime != null);
    runtime = null;
    std.debug.assert(runtime == null);
}

const Runtime = struct {
    batch_size: usize,
    config: aws.Config,
    persistence: operations.Persistence,
    events_table: []const u8,
    ready_cache: events.ReadyCache,

    fn init(self: *Runtime, process_init: std.process.Init) !void {
        self.batch_size = try sqs_queue.configured_batch_size(process_init.environ_map);
        self.events_table = process_init.environ_map.get("EVENTS_TABLE_NAME") orelse
            return error.InvalidConfiguration;
        try events.validate_table_name(self.events_table);
        self.config = try aws.Config.load(
            process_init.gpa,
            process_init.io,
            process_init.environ_map,
            sqs_queue.aws_options(1),
        );
        errdefer self.config.deinit();
        try self.persistence.init(process_init.gpa, &self.config, process_init.environ_map);
        errdefer self.persistence.deinit();
        try self.ready_cache.init(process_init.gpa, events.ReadyCache.budget_bytes_max);
    }

    fn deinit(self: *Runtime) void {
        self.ready_cache.deinit();
        self.persistence.deinit();
        self.config.deinit();
    }
};

const RuntimeEffects = struct {
    resources: *Runtime,
    trace: *logging.Context,

    fn observed_client(self: *RuntimeEffects, call: *logging.AwsCall) dynamodb.Client {
        const base = &self.resources.persistence.client;
        return dynamodb.Client.initWithOptions(base.allocator, base.config, call.options(&base.options));
    }

    fn request_failed(
        call: *const logging.AwsCall,
        err: anyerror,
        diagnostic: *dynamodb.ServiceError,
    ) error{AWSFailure} {
        call.report_error(err, diagnostic);
        if (err == error.ServiceError) diagnostic.deinit();
        return error.AWSFailure;
    }

    pub fn get(
        self: *RuntimeEffects,
        arena: Allocator,
        request: dynamodb.GetItemInput,
    ) !?[]const aws.map.MapEntry(dynamodb.types.AttributeValue) {
        self.trace.record.stage = if (std.mem.eql(u8, request.table_name, self.resources.persistence.table_name)) "winner_read" else "event_read";
        var diagnostic: dynamodb.ServiceError = undefined;
        var call: logging.AwsCall = .{ .trace = self.trace, .service_operation = "DynamoDB.GetItem" };
        var client = self.observed_client(&call);
        defer client.deinit();
        const response = client.getItem(
            arena,
            request,
            .{ .diagnostic = &diagnostic },
        ) catch |err| return request_failed(&call, err, &diagnostic);
        return response.item;
    }

    pub fn update(self: *RuntimeEffects, arena: Allocator, request: dynamodb.types.Update) !void {
        self.trace.record.stage = "persist";
        var diagnostic: dynamodb.ServiceError = undefined;
        var call: logging.AwsCall = .{ .trace = self.trace, .service_operation = "DynamoDB.UpdateItem" };
        var client = self.observed_client(&call);
        defer client.deinit();
        _ = client.updateItem(arena, .{
            .table_name = request.table_name,
            .key = request.key,
            .condition_expression = request.condition_expression,
            .expression_attribute_names = request.expression_attribute_names,
            .expression_attribute_values = request.expression_attribute_values,
            .update_expression = request.update_expression,
        }, .{ .diagnostic = &diagnostic }) catch |err| return request_failed(&call, err, &diagnostic);
    }

    pub fn report(_: *RuntimeEffects, diagnostic: []const u8) !void {
        std.log.err("{s}", .{diagnostic});
    }

    pub fn transact_write(
        self: *RuntimeEffects,
        arena: Allocator,
        request: dynamodb.TransactWriteItemsInput,
    ) !void {
        self.trace.record.stage = "creation_persist";
        var diagnostic: dynamodb.ServiceError = undefined;
        var call: logging.AwsCall = .{
            .trace = self.trace,
            .service_operation = "DynamoDB.TransactWriteItems",
        };
        var client = self.observed_client(&call);
        defer client.deinit();
        _ = client.transactWriteItems(arena, request, .{
            .diagnostic = &diagnostic,
        }) catch |err| return request_failed(&call, err, &diagnostic);
    }

    pub fn transact_get(
        self: *RuntimeEffects,
        arena: Allocator,
        request: dynamodb.TransactGetItemsInput,
    ) !dynamodb.TransactGetItemsOutput {
        self.trace.record.stage = "creation_winner_read";
        var diagnostic: dynamodb.ServiceError = undefined;
        var call: logging.AwsCall = .{
            .trace = self.trace,
            .service_operation = "DynamoDB.TransactGetItems",
        };
        var client = self.observed_client(&call);
        defer client.deinit();
        const response = client.transactGetItems(arena, request, .{
            .diagnostic = &diagnostic,
        }) catch |err| return request_failed(&call, err, &diagnostic);
        self.trace.record.stage = "creation_finalize";
        return response;
    }
};

pub fn handle_invocation(
    arena: Allocator,
    input: []const u8,
    options: *const Options,
    backend: anytype,
) ![]const u8 {
    return submission.handle_batch(arena, input, component, options, backend, complete_records);
}

fn complete_records(
    arena: Allocator,
    records: []const lambda.sqs.Message,
    failures: [][]const u8,
    options: *const Options,
    backend: anytype,
) !usize {
    var failure_count: usize = 0;
    var deadline_reached = false;
    for (records) |*record| {
        if (!deadline_reached) {
            if (options.deadline) |deadline| deadline_reached = deadline.reached();
        }
        var scratch = std.heap.ArenaAllocator.init(options.scratch_allocator orelse arena);
        defer scratch.deinit();
        var trace = logging.Context.init(options.logger, component);
        sqs_queue.set_log_metadata(&trace, record);
        const result: anyerror!void = if (deadline_reached) error.BatchDeadline else handle_record(
            scratch.allocator(),
            record,
            options,
            &trace,
            backend,
        );
        result catch |err| {
            if (deadline_reached) trace.record.stage = "batch_deadline";
            trace.finish(.ERROR, trace.record.stage, "retry", @errorName(err));
            failures[failure_count] = record.id;
            failure_count += 1;
        };
        trace.emit();
        trace.emit_record_outcome();
    }
    return failure_count;
}

fn handle_record(
    arena: Allocator,
    record: *const lambda.sqs.Message,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !void {
    const origin = sqs_queue.string_attribute(record, seat_metrics.origin_attribute);
    const origin_ms = seat_metrics.read_origin(origin);
    if (comptime @TypeOf(backend) == *Runtime) {
        var effects: RuntimeEffects = .{ .resources = backend, .trace = trace };
        return process_record(arena, record.id, record.body, origin_ms, options, trace, &effects);
    }
    return process_record(arena, record.id, record.body, origin_ms, options, trace, backend);
}

fn process_record(
    arena: Allocator,
    sqs_id: []const u8,
    input: []const u8,
    origin_ms: ?i64,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) anyerror!void {
    trace.record.stage = "envelope_decode";
    const message = messages.decode(arena, input) catch |err| {
        if (err == error.OutOfMemory) return err;
        trace.finish(.ERROR, trace.record.stage, "acknowledged_invalid", @errorName(err));
        submission.diagnose(arena, .completion, @errorName(err), sqs_id, input, null, backend);
        return;
    };
    trace.identify(message.operation_id);
    trace.record.command = seat_metrics.recognized_command(&message.context);
    if (message.result_queue != null) {
        trace.finish(.ERROR, "envelope_validate", "acknowledged_invalid", "ResultQueueOverride");
        submission.diagnose(
            arena,
            .completion,
            "ResultQueueOverride",
            sqs_id,
            input,
            &message,
            backend,
        );
        return;
    }
    trace.record.stage = "finalization";
    const outcome = if (message.body == .object and message.body.object.contains("code"))
        complete_local(arena, &message, options, trace, backend)
    else if (message.body == .object and message.body.object.contains("type"))
        complete_event_details(arena, &message, options, trace, backend)
    else
        complete_native(arena, &message, options, trace, backend);
    const summary = outcome catch |err| {
        switch (err) {
            error.InvalidNativeEvidence,
            error.InconsistentCreation,
            error.InvalidItem,
            error.EventConflict,
            error.InvalidLocalFailure,
            error.InvalidEventDetails,
            error.InconsistentOperation,
            => {
                trace.finish(.ERROR, trace.record.stage, "acknowledged_invalid", @errorName(err));
                submission.diagnose(
                    arena,
                    .completion,
                    @errorName(err),
                    sqs_id,
                    input,
                    &message,
                    backend,
                );
                return;
            },
            else => return err,
        }
    };
    trace.record.result_type = logging.result_type(&summary.result);
    if (summary.result == .failure and summary.result.failure == .object) {
        if (summary.result.failure.object.get("code")) |code| {
            if (code == .string) trace.record.failure_code = code.string;
        }
    }
    trace.finish(.INFO, "finalization", if (summary.winner) "winner_observed" else "finalized", null);
    if (!summary.winner) {
        seat_metrics.finalized(
            &trace.logger.metrics,
            trace.record.command,
            &summary.result,
            trace.record.failure_code,
            origin_ms,
        );
    }
}

fn complete_local(
    arena: Allocator,
    message: *const messages.Message,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !events.Finalization {
    trace.record.stage = "local_validate";
    _ = seat.local_failure(&message.body) catch return error.InvalidLocalFailure;
    const result: operation.Completion = .{ .failure = message.body };
    return finalize_operation(arena, message, &result, options, trace, backend);
}

fn complete_event_details(
    arena: Allocator,
    message: *const messages.Message,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !events.Finalization {
    trace.record.stage = "local_validate";
    if (message.processor_grants != .null) return error.InvalidEventDetails;
    const command = seat.command_from_value(arena, &message.context) catch |err| {
        if (err == error.OutOfMemory) return err;
        return error.InvalidEventDetails;
    };
    seat.exact_fields(&message.body, &.{ "type", "payload" }) catch
        return error.InvalidEventDetails;
    const result_type = seat.string_value(message.body.object.get("type").?) catch
        return error.InvalidEventDetails;
    if (!std.mem.eql(u8, result_type, "SUCCESS")) return error.InvalidEventDetails;
    const payload = message.body.object.get("payload").?;
    switch (command) {
        .get_event => |expected_id| {
            const event_id = seat.validate_get_event_payload(&payload) catch
                return error.InvalidEventDetails;
            if (event_id != expected_id) return error.InvalidEventDetails;
        },
        .get_events => seat.validate_get_events_payload(&payload) catch
            return error.InvalidEventDetails,
        else => return error.InvalidEventDetails,
    }
    const result: operation.Completion = .{ .success = payload };
    return finalize_operation(arena, message, &result, options, trace, backend);
}

fn finalize_operation(
    arena: Allocator,
    message: *const messages.Message,
    result: *const operation.Completion,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !events.Finalization {
    trace.record.stage = "finalization_encode";
    const update = try operations.seat_completion_update(
        arena,
        options.operations_table,
        &.{ .id = message.operation_id, .tenant = message.tenant },
        result,
        options.now,
    );
    trace.record.stage = "persist";
    backend.update(arena, update) catch {
        // A failed condition or lost response proves nothing without authoritative readback.
        return .{ .winner = true, .result = try read_winner(arena, options.operations_table, message, trace, backend) };
    };
    return .{ .winner = false, .result = result.* };
}

fn complete_native(
    arena: Allocator,
    message: *const messages.Message,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !events.Finalization {
    trace.record.stage = "context_decode";
    const context_json = try seat.encode_bounded(arena, message.context, messages.context_size_max);
    const context = seat.decode_context(arena, context_json) catch |err| {
        if (err == error.OutOfMemory) return err;
        return error.InvalidNativeEvidence;
    };
    if (context.command == .get_event or context.command == .get_events) {
        return error.InvalidEventDetails;
    }
    if (context.command != .create_event) {
        return complete_ready(arena, message, &context, options, trace, backend);
    }
    trace.record.stage = "event_read";
    const saved = events.read_event(arena, options.events_table, &.{
        .tenant = message.tenant,
        .event_id = message.operation_id,
    }, backend) catch |err| {
        if (err == error.EventUnavailable) return error.InconsistentCreation;
        return err;
    };
    trace.record.stage = "event_validate";
    try seat.validate_configuration(&context.command.create_event, &saved);
    trace.record.stage = "evidence_validate";
    const projected = seat.creation_result(arena, &message.body, &saved) catch |err| {
        if (err == error.OutOfMemory) return err;
        return error.InvalidNativeEvidence;
    };
    trace.record.stage = "result_encode";
    const result_json = try seat.encode_result(arena, &projected);
    const result = try operation.parseCompletionJSON(arena, result_json);
    trace.record.stage = "creation_finalize";
    return events.finalize_creation(arena, &.{
        .events_table = options.events_table,
        .operations_table = options.operations_table,
        .now = options.now,
    }, &saved, &result, backend);
}

fn complete_ready(
    arena: Allocator,
    message: *const messages.Message,
    context: *const seat.Context,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !events.Finalization {
    const event_id = switch (context.command) {
        .reserve_seats => |reserve| reserve.event_id,
        .confirm_seats => |confirm| confirm.event_id,
        .check_seats => |id| id,
        else => unreachable,
    };
    trace.record.stage = "event_read";
    const saved = events.read_cached_event(arena, options.events_table, &.{
        .tenant = message.tenant,
        .event_id = event_id,
    }, options.ready_cache, backend) catch |err| {
        if (err == error.EventUnavailable) return error.InvalidNativeEvidence;
        return err;
    };
    trace.record.stage = "evidence_validate";
    const projected = (switch (context.command) {
        .reserve_seats => seat.reservation_result(&message.body, &saved, context),
        .confirm_seats => seat.confirmation_result(&message.body, &saved, context),
        .check_seats => seat.availability_result(arena, &message.body, &saved),
        else => unreachable,
    }) catch |err| {
        if (err == error.OutOfMemory) return err;
        return error.InvalidNativeEvidence;
    };
    trace.record.stage = "result_encode";
    const result_json = try seat.encode_result(arena, &projected);
    const result = try operation.parseCompletionJSON(arena, result_json);
    return finalize_operation(arena, message, &result, options, trace, backend);
}

fn read_winner(
    arena: Allocator,
    table: []const u8,
    message: *const messages.Message,
    trace: *logging.Context,
    backend: anytype,
) !operation.Completion {
    trace.record.stage = "winner_read";
    const request = try operations.read_request(arena, table, message.operation_id);
    const item = try backend.get(arena, request) orelse return error.InconsistentOperation;
    trace.record.stage = "winner_validate";
    const saved = try operations.decode_item(arena, item);
    if (saved.id != message.operation_id) return error.InconsistentOperation;
    if (!std.mem.eql(u8, saved.tenant, message.tenant)) return error.InconsistentOperation;
    if (!std.mem.eql(u8, saved.name, "SeatReservation")) return error.InconsistentOperation;
    switch (saved.state) {
        .submitted => return error.RetryFinalization,
        .completed => |*result| seat.validate_completion(result) catch
            return error.InconsistentOperation,
    }
    return saved.state.completed;
}

// Replace only external effects while exercising both processors' real codecs and adapters.
fn submit_test_command(
    arena: Allocator,
    id: u128,
    body: []const u8,
    backend: *test_support.Backend,
) !messages.Message {
    const input = try test_support.submission_message(arena, id, body);
    const published = backend.effects.published;
    const response = try submission.handle_invocation(
        arena,
        try test_support.sqs_event(arena, "seat-request", input),
        &.{ .events_table = "Events", .account_lookup_queue = "lookup", .native_queue = "native", .batch_size = 10, .completion_queue = "completion" },
        backend,
    );
    try std.testing.expectEqualStrings(seat_ack, response);
    try std.testing.expectEqual(published + 1, backend.effects.published);
    return messages.decode(arena, backend.outputs[published].body);
}

test "seat submission sends Event creation to the execution queue" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    backend.event.state = .creating;
    const submitted = try submit_test_command(arena, backend.event.event_id,
        \\{"command":"create_event","classes":{"a":10,"b":5},"timeout_seconds":30,
        \\"description":"Matinée","sale_starts_at":0,"sale_ends_at":4500000000}
    , &backend);
    try backend.expect_effects(.{ .event_reads = 1, .send_attempts = 1, .published = 1 });
    try std.testing.expectEqualStrings("native", backend.outputs[0].queue);
    try std.testing.expectEqualStrings("completion", submitted.result_queue.?);
    try std.testing.expectEqual(backend.event.event_id, submitted.operation_id);
    try std.testing.expectEqual(test_support.test_internal_ulid + backend.event.event_id, submitted.internal_ulid);
    try std.testing.expectEqualStrings(backend.event.tenant, submitted.tenant);
    try std.testing.expect(submitted.processor_grants == .null);
    try std.testing.expectEqualStrings("create_event", submitted.context.object.get("command").?.string);
    try std.testing.expectEqual(4, submitted.body.object.get("create_accounts").?.array.items.len);
    try std.testing.expectEqual(2, submitted.body.object.get("create_transfers").?.array.items.len);
    try std.testing.expectEqual(0, submitted.body.object.get("lookup_accounts").?.array.items.len);
}

test "seat submission checks both cutoffs before creating any native work" {
    const reserve =
        \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":1}
    ;
    const confirm =
        \\{"command":"confirm_seats","event_id":"00000000-0000-0000-0000-000000000001","reservation_id":"00000000-0000-0000-0000-00000000007b"}
    ;
    const cases = [_]struct {
        now: operation.UnixSeconds,
        end: operation.UnixSeconds = 200,
        allowed: [2]bool,
    }{
        .{ .now = 99, .allowed = .{ false, false } },
        .{ .now = 100, .allowed = .{ true, true } },
        .{ .now = 169, .allowed = .{ true, true } },
        .{ .now = 170, .allowed = .{ false, true } },
        .{ .now = 199, .allowed = .{ false, true } },
        .{ .now = 200, .allowed = .{ false, false } },
        .{ .now = 100, .end = 130, .allowed = .{ false, true } },
        .{ .now = 100, .end = 129, .allowed = .{ false, true } },
    };
    for (cases) |case| {
        for ([_][]const u8{ reserve, confirm }, case.allowed) |body, allowed| {
            var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer storage.deinit();
            const arena = storage.allocator();
            var backend: test_support.Backend = .{
                .allocator = arena,
                .event = try test_support.ready_event(arena),
                .now_seconds = case.now,
            };
            backend.event.sale_window = .{ .starts_at = 100, .ends_at = case.end };
            const input = try test_support.submission_message(arena, 1, body);
            const response = try submission.handle_invocation(
                arena,
                try test_support.sqs_event(arena, "sale-window", input),
                &.{ .events_table = "Events", .account_lookup_queue = "lookup", .native_queue = "native", .batch_size = 10, .completion_queue = "completion" },
                &backend,
            );
            try std.testing.expectEqualStrings(seat_ack, response);
            try std.testing.expectEqual(@as(usize, 0), backend.effects.generated);
            try std.testing.expectEqual(@as(usize, 1), backend.effects.published);
            try std.testing.expectEqualStrings(if (allowed) "native" else "completion", backend.outputs[0].queue);
            const output = try messages.decode(arena, backend.outputs[0].body);
            try std.testing.expectEqual(test_support.test_internal_ulid + 1, output.internal_ulid);
            if (!allowed) {
                try std.testing.expectEqual(seat.FailureCode.outside_sale_window, try seat.local_failure(&output.body));
            }
        }
    }
}

test "the UUID in a reservation Result confirms the same native transfer" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    const reserve = try submit_test_command(arena, 1,
        \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":2}
    , &backend);
    const hold = reserve.body.object.get("create_transfers").?.array.items[0];
    const native_id = hold.object.get("id").?.string;
    try std.testing.expectEqual(reserve.internal_ulid, try std.fmt.parseInt(u128, native_id, 10));
    const reserve_completion = try messages.encode(arena, &.{
        .operation_id = reserve.operation_id,
        .tenant = reserve.tenant,
        .context = reserve.context,
        .body = try seat.parse_value(arena,
            \\{"create_accounts":[],"create_transfers":[{"alias":"reserve-a","error_code":"created"}],"lookup_accounts":[]}
        , messages.body_size_max),
    });
    var metric_observer: logging.metrics.TestObserver = .{ .arena = arena, .fail = true };
    const options: Options = .{
        .batch_size = 10,
        .operations_table = "Operations",
        .events_table = "Events",
        .now = 2,
        .logger = .{ .metrics = metric_observer.sink() },
    };
    const delivery = try test_support.sqs_event(arena, "reserve-completion", reserve_completion);
    try std.testing.expectEqualStrings(seat_ack, try handle_invocation(arena, delivery, &options, &backend));
    try std.testing.expectEqual(@as(usize, 1), backend.effects.completed);
    try std.testing.expectEqual(2, metric_observer.records.items.len);
    const business = metric_observer.records.items[0];
    try std.testing.expectEqual(2, business.get("SeatsInFinalizedReservations").?.integer);
    try std.testing.expectEqual(1, business.get("Finalized").?.integer);
    const metadata = business.get("_aws").?.object;
    const directives = metadata.get("CloudWatchMetrics").?.array.items;
    const quantity_metric = directives[2].object.get("Metrics").?.array.items[0].object;
    try std.testing.expectEqualStrings("SeatsInFinalizedReservations", quantity_metric.get("Name").?.string);
    try std.testing.expectEqualStrings("Count", quantity_metric.get("Unit").?.string);

    backend.operation_item = try test_support.stored_operation(arena, backend.writes[0].result);
    backend.fail_next_update = error.OperationConflict;
    try std.testing.expectEqualStrings(seat_ack, try handle_invocation(arena, delivery, &options, &backend));
    try std.testing.expectEqual(@as(usize, 1), backend.effects.completed);
    try std.testing.expectEqual(3, metric_observer.records.items.len);
    const replay = metric_observer.records.items[2];
    try std.testing.expectEqualStrings("winner_observed", replay.get("Outcome").?.string);
    try std.testing.expect(!replay.contains("Finalized"));
    try std.testing.expect(!replay.contains("SeatsInFinalizedReservations"));
    const result = try operation.parseCompletionJSON(arena, backend.writes[0].result);
    const payload = result.success.object;
    const uuid = payload.get("reservation_id").?.string;
    try std.testing.expectEqual(reserve.internal_ulid, try operation.uuidFromString(uuid));
    try std.testing.expectEqualStrings(uuid, reserve.context.object.get("reservation_id").?.string);

    const confirm = try submit_test_command(arena, 6, try std.json.Stringify.valueAlloc(arena, .{
        .command = "confirm_seats",
        .event_id = payload.get("event_id").?.string,
        .reservation_id = uuid,
    }, .{}), &backend);
    const posting = confirm.body.object.get("create_transfers").?.array.items[0];
    try std.testing.expectEqualStrings(native_id, posting.object.get("pending_id").?.string);
    try std.testing.expectEqual(confirm.internal_ulid, try std.fmt.parseInt(
        u128,
        posting.object.get("id").?.string,
        10,
    ));
    try std.testing.expectEqualStrings(uuid, confirm.context.object.get("reservation_id").?.string);
    const confirmation_id = confirm.context.object.get("confirmation_id").?.string;
    try std.testing.expectEqual(confirm.internal_ulid, try operation.uuidFromString(confirmation_id));
    const confirm_completion = try messages.encode(arena, &.{
        .operation_id = confirm.operation_id,
        .tenant = confirm.tenant,
        .context = confirm.context,
        .body = try seat.parse_value(arena,
            \\{"create_accounts":[],"create_transfers":[{"alias":"confirm","error_code":"created"}],"lookup_accounts":[]}
        , messages.body_size_max),
    });
    try std.testing.expectEqualStrings(seat_ack, try handle_invocation(
        arena,
        try test_support.sqs_event(arena, "confirm-completion", confirm_completion),
        &.{ .batch_size = 10, .operations_table = "Operations", .events_table = "Events", .now = 3 },
        &backend,
    ));
    try std.testing.expectEqual(@as(usize, 2), backend.effects.completed);
    const confirmed = try operation.parseCompletionJSON(arena, backend.writes[1].result);
    try std.testing.expectEqual(@as(usize, 2), confirmed.success.object.count());
    try std.testing.expect(!confirmed.success.object.contains("reservation_id"));
    try std.testing.expectEqualStrings(
        confirmation_id,
        confirmed.success.object.get("confirmation_id").?.string,
    );
}

test "confirmation flows through submission native evidence and completion after closing" {
    const cases = [_]struct {
        status: []const u8,
        failure: ?seat.FailureCode = null,
        alias: []const u8 = "confirm",
        inconsistent: bool = false,
    }{
        .{ .status = "created" },
        .{ .status = "exists" },
        .{ .status = "pending_transfer_already_posted" },
        .{ .status = "pending_transfer_expired", .failure = .reservation_expired },
        .{ .status = "pending_transfer_not_found", .failure = .invalid_reservation },
        .{ .status = "pending_transfer_not_pending", .failure = .invalid_reservation },
        .{ .status = "pending_transfer_has_different_credit_account_id", .failure = .invalid_reservation },
        .{ .status = "pending_transfer_has_different_ledger", .failure = .invalid_reservation },
        .{ .status = "pending_transfer_has_different_code", .failure = .invalid_reservation },
        .{ .status = "pending_transfer_already_voided", .failure = .operation_rejected },
        .{ .status = "id_already_failed", .failure = .operation_rejected },
        .{ .status = "created", .alias = "confirm-a", .inconsistent = true },
        .{ .status = "unknown", .inconsistent = true },
    };
    for (cases) |case| {
        var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer storage.deinit();
        const arena = storage.allocator();
        var backend: test_support.Backend = .{ .allocator = arena, .event = try test_support.ready_event(arena) };
        backend.event.sale_window.ends_at = 200;
        backend.now_seconds = 199;
        const dispatched = try submit_test_command(arena, 5,
            \\{"command":"confirm_seats","event_id":"00000000-0000-0000-0000-000000000001","reservation_id":"ffffffff-ffff-ffff-ffff-fffffffffffe"}
        , &backend);
        try std.testing.expectEqualStrings("native", backend.outputs[0].queue);
        try std.testing.expectEqualStrings("completion", dispatched.result_queue.?);
        try std.testing.expect(dispatched.processor_grants == .null);
        const context_json = try seat.encode_bounded(arena, dispatched.context, messages.context_size_max);
        const context = try seat.decode_context(arena, context_json);
        try std.testing.expectEqual(seat.native_id_max, context.command.confirm_seats.reservation_id);
        const transfer = dispatched.body.object.get("create_transfers").?.array.items[0];
        const posting_id = try std.fmt.parseInt(u128, transfer.object.get("id").?.string, 10);
        try std.testing.expectEqual(@as(?u128, posting_id), context.attempt_id);
        try std.testing.expectEqualStrings("confirm", transfer.object.get("alias").?.string);
        try std.testing.expectEqualStrings("0", transfer.object.get("debit_account_id").?.string);
        try std.testing.expectEqualStrings(
            "340282366920938463463374607431768211454",
            transfer.object.get("pending_id").?.string,
        );
        const body = try std.json.Stringify.valueAlloc(arena, .{
            .create_accounts = [_]std.json.Value{},
            .create_transfers = &.{.{ .alias = case.alias, .error_code = case.status }},
            .lookup_accounts = [_]std.json.Value{},
        }, .{});
        const completion = try messages.encode(arena, &.{
            .operation_id = dispatched.operation_id,
            .tenant = dispatched.tenant,
            .context = dispatched.context,
            .body = try seat.parse_value(arena, body, messages.body_size_max),
        });
        var observer = logging.TestObserver.init(arena);
        observer.fail = true;
        const response = try handle_invocation(
            arena,
            try test_support.sqs_event(arena, "confirmation", completion),
            &.{ .batch_size = 10, .operations_table = "Operations", .events_table = "Events", .now = 201, .logger = observer.logger() },
            &backend,
        );
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
        try std.testing.expectEqual(@as(usize, 1), observer.records.items.len);
        const record = observer.records.items[0];
        try std.testing.expectEqualStrings("confirm_seats", record.command.?);
        try std.testing.expectEqualStrings(if (case.inconsistent) "acknowledged_invalid" else "finalized", record.outcome);
        if (case.inconsistent) {
            try std.testing.expectEqualStrings("evidence_validate", record.stage);
            try std.testing.expect(record.result_type == null);
            try std.testing.expectEqual(@as(usize, 0), backend.effects.completed);
        } else {
            const expected: seat.Result = if (case.failure) |failure|
                .{ .failure = failure }
            else
                .{ .success = .{ .confirm_seats = .{
                    .event_id = backend.event.event_id,
                    .confirmation_id = posting_id,
                } } };
            try std.testing.expectEqualStrings(if (case.failure != null) "FAILURE" else "SUCCESS", record.result_type.?);
            try std.testing.expectEqual(@as(usize, 1), backend.effects.completed);
            try std.testing.expectEqualStrings(try seat.encode_result(arena, &expected), backend.writes[0].result);
        }
        const inconsistent = @intFromBool(case.inconsistent);
        try backend.expect_effects(.{
            .event_reads = 2,
            .send_attempts = 1,
            .published = 1,
            .update_attempts = 1 - inconsistent,
            .completed = 1 - inconsistent,
            .report_attempts = inconsistent,
            .reports = inconsistent,
        });
    }
}

test "confirmation schema rejects unknown fields before metadata reads or native dispatch" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{ .allocator = arena, .event = try test_support.ready_event(arena) };
    const dispatched = try submit_test_command(arena, 5,
        \\{"command":"confirm_seats","event_id":"00000000-0000-0000-0000-000000000001","extra":true,"reservation_id":"00000000-0000-0000-0000-00000000007b"}
    , &backend);
    try std.testing.expectEqualStrings("completion", backend.outputs[0].queue);
    try std.testing.expect(dispatched.processor_grants == .null);
    try std.testing.expectEqual(seat.FailureCode.invalid_request, try seat.local_failure(&dispatched.body));
    try backend.expect_effects(.{ .batch_requests = 1, .published = 1 });
}

const get_event_id = "00000000-0000-0000-0000-000000000002";
const get_event_body = "{\"command\":\"get_event\",\"event_id\":\"" ++ get_event_id ++ "\"}";
const get_event_submission_options: submission.Options = .{
    .events_table = "Events",
    .account_lookup_queue = "lookup",
    .native_queue = "native",
    .batch_size = 10,
    .completion_queue = "completion",
};
const get_event_completion_options: Options = .{ .batch_size = 10, .operations_table = "Operations", .now = 2 };
const seat_ack = "{\"batchItemFailures\":[]}";
const get_event_retry = "{\"batchItemFailures\":[{\"itemIdentifier\":\"get-event\"}]}";

fn submit_test_get_event(
    arena: Allocator,
    tenant: []const u8,
    body: []const u8,
    options: *const submission.Options,
    backend: *test_support.Backend,
) ![]const u8 {
    const envelope = try messages.encode(arena, &.{
        .operation_id = 1,
        .tenant = tenant,
        .body = try seat.parse_value(arena, body, operation.body_size_max),
        .context = .null,
    });
    return submission.handle_invocation(
        arena,
        try test_support.sqs_event(arena, "get-event", envelope),
        options,
        backend,
    );
}

test "local batch replay preserves the first Result and records each original queue latency once" {
    for ([_]bool{ false, true }) |lose_response| {
        var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer storage.deinit();
        const arena = storage.allocator();
        var backend: test_support.Backend = .{
            .allocator = arena,
            .event = try test_support.ready_event(arena),
            .uncertain_batches = @intFromBool(!lose_response),
            .batch_updates = .{},
        };
        backend.event.event_id = 2;
        backend.event.state = .creating;
        var records: [2]test_support.SqsRecord = undefined;
        try test_support.batch_records(arena, .submission, &records);
        records[0].body = try test_support.submission_message(arena, 1, get_event_body);
        records[1].body = try test_support.submission_message(arena, 2, "{}");
        records[0].attributes.SentTimestamp = "1700000000000";
        records[1].attributes.SentTimestamp = "1700000001234";
        const request = try test_support.batch_event(arena, &records);
        var options = get_event_submission_options;
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = 0 },
        );
        if (lose_response) options.response_allocator = failing.allocator();
        const first = submission.handle_invocation(arena, request, &options, &backend);
        if (lose_response) {
            try std.testing.expectError(error.WriteFailed, first);
        } else {
            try test_support.expect_failures(arena, try first, &records);
        }
        var metrics: logging.metrics.TestObserver = .{ .arena = arena };
        var completion = get_event_completion_options;
        completion.logger.metrics = metrics.sink();
        for (0..2) |delivery| {
            if (delivery == 1) {
                backend.event.state = .ready;
                try std.testing.expectEqualStrings(seat_ack, try submission.handle_invocation(
                    arena,
                    request,
                    &get_event_submission_options,
                    &backend,
                ));
            }
            for (&records, delivery * 2..) |*record, index| {
                record.body = backend.outputs[index].body;
                record.messageAttributes.seat_origin_sent_ms = .{
                    .stringValue = try std.fmt.allocPrint(
                        arena,
                        "{d}",
                        .{backend.origins[index].?},
                    ),
                };
            }
            const input = try test_support.batch_event(arena, &records);
            const response = try handle_invocation(arena, input, &completion, &backend);
            try std.testing.expectEqualStrings(seat_ack, response);
        }
        try expect_local_winners(&backend, &metrics);
    }
}

fn expect_local_winners(
    backend: *const test_support.Backend,
    metrics: *const logging.metrics.TestObserver,
) !void {
    try std.testing.expectEqual(2, backend.effects.batch_requests);
    try std.testing.expectEqual(4, backend.effects.published);
    try std.testing.expectEqual(2, backend.effects.completed);
    try std.testing.expectEqual(2, backend.effects.operation_reads);
    try std.testing.expect(
        std.mem.containsAtLeast(u8, backend.writes[0].result, 1, "\"state\":\"creating\""),
    );
    try std.testing.expect(
        std.mem.containsAtLeast(u8, backend.outputs[2].body, 1, "\"state\":\"ready\""),
    );
    try std.testing.expectEqual(6, metrics.records.items.len);
    for ([_]i64{ 1700000000000, 1700000001234 }, 0..) |sent, index| {
        const observation = metrics.records.items[index * 2];
        const now = observation.get("_aws").?.object.get("Timestamp").?.integer;
        try std.testing.expectEqual(now - sent, observation.get("QueueToResultMs").?.integer);
        const replay = metrics.records.items[4 + index];
        try std.testing.expectEqualStrings("winner_observed", replay.get("Outcome").?.string);
        try std.testing.expect(!replay.contains("QueueToResultMs"));
    }
}

test "get_events completes an empty tenant list" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    try std.testing.expectEqualStrings(seat_ack, try submit_test_get_event(
        arena,
        "tenant-a",
        "{\"command\":\"get_events\"}",
        &get_event_submission_options,
        &backend,
    ));
    try std.testing.expectEqualStrings("completion", backend.outputs[0].queue);
    try std.testing.expectEqualStrings(seat_ack, try handle_invocation(
        arena,
        try test_support.sqs_event(arena, "get-events", backend.outputs[0].body),
        &get_event_completion_options,
        &backend,
    ));
    try std.testing.expectEqualStrings(
        "{\"type\":\"SUCCESS\",\"payload\":{\"events\":[]}}",
        backend.writes[0].result,
    );
    try backend.expect_effects(.{
        .event_queries = 1,
        .batch_requests = 1,
        .published = 1,
        .update_attempts = 1,
        .completed = 1,
    });
}

const get_events_body = "{\"command\":\"get_events\"}";

test "get_events selects 100 by descending ledger and UUID across DynamoDB pages" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const base = try test_support.ready_event(arena);
    var rows: [102]seat.Event = undefined;
    for (&rows, 1..) |*row, id| {
        row.* = base;
        row.event_id = id;
        row.ledger = @intCast(10 + id);
    }
    rows[1].ledger = 1_000;
    rows[1].state = .failed;
    rows[101].ledger = 1_000;
    rows[101].state = .creating;
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = base,
        .query_pages = &.{
            .{ .items = rows[0..100], .next_id = 100 },
            .{ .items = rows[100..], .start_id = 100 },
        },
    };
    try std.testing.expectEqualStrings(seat_ack, try submit_test_get_event(
        arena,
        "tenant-a",
        get_events_body,
        &get_event_submission_options,
        &backend,
    ));
    try std.testing.expectEqualStrings("completion", backend.outputs[0].queue);
    try std.testing.expectEqualStrings(seat_ack, try handle_invocation(
        arena,
        try test_support.sqs_event(arena, "get-events", backend.outputs[0].body),
        &get_event_completion_options,
        &backend,
    ));
    const stored = try operation.parseCompletionJSON(arena, backend.writes[0].result);
    try seat.validate_get_events_payload(&stored.success);
    const listed = (try seat.required(&stored.success, "events")).array.items;
    try std.testing.expectEqual(100, listed.len);
    try std.testing.expectEqual(102, try seat.validate_get_event_payload(&listed[0]));
    try std.testing.expectEqualStrings("creating", (try seat.required(&listed[0], "state")).string);
    try std.testing.expectEqual(2, try seat.validate_get_event_payload(&listed[1]));
    try std.testing.expectEqualStrings("failed", (try seat.required(&listed[1], "state")).string);
    for (listed[2..], 0..) |*entry, index| {
        try std.testing.expectEqual(101 - index, try seat.validate_get_event_payload(entry));
        try std.testing.expectEqualStrings("ready", (try seat.required(entry, "state")).string);
        try std.testing.expectEqual(10, (try seat.required(entry, "classes")).object.get("a").?.integer);
    }
    try backend.expect_effects(.{
        .event_queries = 2,
        .batch_requests = 1,
        .published = 1,
        .update_attempts = 1,
        .completed = 1,
    });
}

test "get_events retries incomplete queries and sends and preserves the first saved list" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const base = try test_support.ready_event(arena);
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = base,
        .fail_next_send = error.AWSFailure,
        .query_pages = &.{
            .{ .items = &.{base}, .next_id = base.event_id },
            .{ .start_id = base.event_id, .err = error.AWSFailure },
            .{ .items = &.{base} },
            .{ .items = &.{base} },
            .{},
        },
    };
    const options = &get_event_submission_options;
    try std.testing.expectEqualStrings(get_event_retry, try submit_test_get_event(
        arena,
        "tenant-a",
        get_events_body,
        options,
        &backend,
    ));
    try backend.expect_effects(.{ .event_queries = 2 });
    try std.testing.expectEqualStrings(get_event_retry, try submit_test_get_event(
        arena,
        "tenant-a",
        get_events_body,
        options,
        &backend,
    ));
    try std.testing.expectEqualStrings(seat_ack, try submit_test_get_event(
        arena,
        "tenant-a",
        get_events_body,
        options,
        &backend,
    ));
    try std.testing.expectEqualStrings(seat_ack, try handle_invocation(
        arena,
        try test_support.sqs_event(arena, "get-events", backend.outputs[0].body),
        &get_event_completion_options,
        &backend,
    ));
    backend.operation_item = try test_support.stored_operation(arena, backend.writes[0].result);
    backend.fail_next_update = error.ConditionalCheckFailed;
    try std.testing.expectEqualStrings(seat_ack, try submit_test_get_event(
        arena,
        "tenant-a",
        get_events_body,
        options,
        &backend,
    ));
    var observer = logging.TestObserver.init(arena);
    var completion_options = get_event_completion_options;
    completion_options.logger = observer.logger();
    try std.testing.expectEqualStrings(seat_ack, try handle_invocation(
        arena,
        try test_support.sqs_event(arena, "get-events", backend.outputs[1].body),
        &completion_options,
        &backend,
    ));
    try std.testing.expectEqualStrings("get_events", observer.records.items[0].command.?);
    try std.testing.expectEqualStrings("winner_observed", observer.records.items[0].outcome);
    try std.testing.expectEqualStrings("SUCCESS", observer.records.items[0].result_type.?);
    try backend.expect_effects(.{
        .event_queries = 5,
        .batch_requests = 3,
        .published = 2,
        .update_attempts = 2,
        .completed = 1,
        .operation_reads = 1,
    });
}

test "get_events rejects filters and Event-scoped grants before querying" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    for ([_][]const u8{
        "{\"command\":\"get_events\",\"tenant\":\"tenant-b\"}",
        "{\"command\":\"get_events\",\"limit\":10}",
        get_events_body,
    }, 0..) |body, index| {
        const grant = "{\"SeatReservation\":{\"commands\":[\"get_event\"],\"event_id\":\"" ++
            get_event_id ++ "\"}}";
        const envelope = try messages.encode(arena, &.{
            .operation_id = 1,
            .tenant = "tenant-a",
            .body = try seat.parse_value(arena, body, operation.body_size_max),
            .context = .null,
            .processor_grants = if (index == 2)
                try seat.parse_value(arena, grant, messages.processor_grants_size_max)
            else
                .null,
        });
        try std.testing.expectEqualStrings(seat_ack, try submission.handle_invocation(
            arena,
            try test_support.sqs_event(arena, "get-events", envelope),
            &get_event_submission_options,
            &backend,
        ));
        const output = try messages.decode(arena, backend.outputs[index].body);
        try std.testing.expectEqual(.invalid_request, try seat.local_failure(&output.body));
    }
    try backend.expect_effects(.{ .batch_requests = 3, .published = 3 });
}

test "get_events discards a foreign query row and a cursor that fails to advance" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const base = try test_support.ready_event(arena);
    var foreign = base;
    foreign.tenant = "tenant-b";
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = base,
        .query_pages = &.{
            .{ .items = &.{foreign} },
            .{ .items = &.{base}, .next_id = base.event_id },
            .{ .start_id = base.event_id, .next_id = base.event_id },
        },
    };
    for (0..2) |_| {
        try std.testing.expectEqualStrings(get_event_retry, try submit_test_get_event(
            arena,
            "tenant-a",
            get_events_body,
            &get_event_submission_options,
            &backend,
        ));
    }
    try backend.expect_effects(.{ .event_queries = 3 });
}

test "get_events completion rejects invalid lists" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    const entry = "{\"event_id\":\"" ++ get_event_id ++
        "\",\"state\":\"ready\",\"timeout_seconds\":30,\"classes\":{\"a\":1}}";
    const cases = [_][]const u8{
        "{\"events\":[],\"cursor\":\"hidden\"}",
        "{\"events\":[" ++ entry ++ "," ++ entry ++ "]}",
        "{\"events\":[{\"event_id\":\"" ++ get_event_id ++ "\"}]}",
        entry,
    };
    for (cases) |payload| {
        const result = try std.fmt.allocPrint(arena, "{{\"type\":\"SUCCESS\",\"payload\":{s}}}", .{payload});
        const envelope = try messages.encode(arena, &.{
            .operation_id = 1,
            .tenant = "tenant-a",
            .body = try seat.parse_value(arena, result, messages.body_size_max),
            .context = try seat.parse_value(arena, get_events_body, messages.context_size_max),
        });
        try std.testing.expectEqualStrings(seat_ack, try handle_invocation(
            arena,
            try test_support.sqs_event(arena, "get-events", envelope),
            &get_event_completion_options,
            &backend,
        ));
    }
    try backend.expect_effects(.{ .report_attempts = cases.len, .reports = cases.len });
}

test "get_event returns only public metadata for every owned Event state" {
    for ([_]seat.EventState{ .creating, .ready, .failed }) |state| {
        var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer storage.deinit();
        const arena = storage.allocator();
        var backend: test_support.Backend = .{
            .allocator = arena,
            .event = try test_support.ready_event(arena),
        };
        backend.event.event_id = 2;
        backend.event.state = state;
        var observer = logging.TestObserver.init(arena);
        var options = get_event_submission_options;
        options.logger = observer.logger();
        try std.testing.expectEqualStrings(seat_ack, try submit_test_get_event(
            arena,
            "tenant-a",
            get_event_body,
            &options,
            &backend,
        ));

        try std.testing.expectEqualStrings("completion", backend.outputs[0].queue);
        const result = try handle_invocation(
            arena,
            try test_support.sqs_event(arena, "get-event", backend.outputs[0].body),
            &get_event_completion_options,
            &backend,
        );
        try std.testing.expectEqualStrings(seat_ack, result);
        try std.testing.expectEqualStrings("get_event", observer.records.items[0].command.?);
        try std.testing.expectEqualStrings("dispatched", observer.records.items[0].outcome);
        try std.testing.expectEqualStrings("SUCCESS", observer.records.items[0].result_type.?);
        try std.testing.expectEqualStrings("tenant-a", backend.writes[0].tenant);
        try std.testing.expectEqualStrings("00000000-0000-0000-0000-000000000001", backend.writes[0].id);
        const expected = try std.fmt.allocPrint(arena,
            \\{{"type":"SUCCESS","payload":{{"event_id":"{s}","state":"{s}","timeout_seconds":30,"description":"Matinée","created_at":0,"sale_starts_at":0,"sale_ends_at":4500000000,"classes":{{"a":10,"b":5}}}}}}
        , .{ get_event_id, @tagName(state) });
        try std.testing.expectEqualStrings(expected, backend.writes[0].result);
        try backend.expect_effects(.{
            .event_reads = 1,
            .batch_requests = 1,
            .published = 1,
            .update_attempts = 1,
            .completed = 1,
        });
    }
}

test "get_event distinguishes neither a foreign cached Event nor a missing Event" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    backend.event.event_id = 2;
    var ready_cache: events.ReadyCache = undefined;
    try ready_cache.init(arena, events.ReadyCache.budget_bytes_max);
    defer ready_cache.deinit();
    try ready_cache.put(&backend.event);
    var options = get_event_submission_options;
    options.ready_cache = &ready_cache;

    try std.testing.expectEqualStrings(seat_ack, try submit_test_get_event(
        arena,
        "tenant-a",
        get_event_body,
        &options,
        &backend,
    ));
    try backend.expect_effects(.{ .batch_requests = 1, .published = 1 });
    backend.event_read_key = .{ .tenant = "tenant-b", .event_id = 2 };
    try std.testing.expectEqualStrings(seat_ack, try submit_test_get_event(
        arena,
        "tenant-b",
        get_event_body,
        &options,
        &backend,
    ));
    backend.event_read_key = .{ .tenant = "tenant-b", .event_id = 3 };
    const missing_body =
        \\{"command":"get_event","event_id":"00000000-0000-0000-0000-000000000003"}
    ;
    try std.testing.expectEqualStrings(seat_ack, try submit_test_get_event(
        arena,
        "tenant-b",
        missing_body,
        &options,
        &backend,
    ));

    for (backend.outputs[1..3]) |output| {
        try std.testing.expectEqualStrings("completion", output.queue);
        const completion = try messages.decode(arena, output.body);
        try std.testing.expectEqualStrings("tenant-b", completion.tenant);
        try std.testing.expectEqual(.event_unavailable, try seat.local_failure(&completion.body));
    }
    try backend.expect_effects(.{ .event_reads = 2, .batch_requests = 3, .published = 3 });
}

test "invalid get_event fields are rejected before Event lookup" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    const bodies = [_][]const u8{
        "{\"command\":\"get_event\"}",
        "{\"command\":\"get_event\",\"event_id\":1}",
        "{\"command\":\"get_event\",\"event_id\":\"not-a-uuid\"}",
        "{\"command\":\"get_event\",\"event_id\":\"" ++ get_event_id ++ "\",\"tenant\":\"tenant-b\"}",
    };
    for (bodies, 0..) |body, index| {
        try std.testing.expectEqualStrings(seat_ack, try submit_test_get_event(
            arena,
            "tenant-a",
            body,
            &get_event_submission_options,
            &backend,
        ));
        const output = backend.outputs[index];
        try std.testing.expectEqualStrings("completion", output.queue);
        const rejection = try messages.decode(arena, output.body);
        try std.testing.expectEqual(.invalid_request, try seat.local_failure(&rejection.body));
    }
    try backend.expect_effects(.{ .batch_requests = bodies.len, .published = bodies.len });
}

test "get_event completion rejects malformed metadata and mismatched Context" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    const prefix = "{\"type\":\"SUCCESS\",\"payload\":{\"event_id\":\"" ++ get_event_id ++ "\",";
    const details = "\"state\":\"ready\",\"timeout_seconds\":30,\"classes\":{\"a\":10}";
    const cases = [_]struct { body: []const u8, context: []const u8 = get_event_body }{
        .{ .body = prefix ++ details ++ ",\"ledger\":1001}}" },
        .{ .body = prefix ++ "\"state\":\"unknown\",\"timeout_seconds\":30,\"classes\":{\"a\":10}}}" },
        .{ .body = prefix ++ "\"state\":\"ready\",\"timeout_seconds\":0,\"classes\":{\"a\":10}}}" },
        .{ .body = prefix ++ "\"state\":\"ready\",\"timeout_seconds\":30,\"classes\":{\"a\":0}}}" },
        .{ .body = "{\"create_accounts\":[],\"create_transfers\":[],\"lookup_accounts\":[]}" },
        .{
            .body = prefix ++ details ++ "}}",
            .context =
            \\{"command":"get_event","event_id":"00000000-0000-0000-0000-000000000001"}
            ,
        },
        .{
            .body = prefix ++ details ++ "}}",
            .context = "{\"command\":\"check_seats\",\"event_id\":\"" ++ get_event_id ++ "\"}",
        },
    };
    for (cases) |case| {
        const envelope = try messages.encode(arena, &.{
            .operation_id = 1,
            .tenant = "tenant-a",
            .body = try seat.parse_value(arena, case.body, messages.body_size_max),
            .context = try seat.parse_value(arena, case.context, messages.context_size_max),
        });
        const response = try handle_invocation(
            arena,
            try test_support.sqs_event(arena, "get-event", envelope),
            &get_event_completion_options,
            &backend,
        );
        try std.testing.expectEqualStrings(seat_ack, response);
    }
    try backend.expect_effects(.{ .report_attempts = cases.len, .reports = cases.len });
}

test "get_event retries effects and preserves a creating Result after readiness changes" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
        .read_error = error.AWSFailure,
        .fail_next_send = error.AWSFailure,
    };
    backend.event.event_id = 2;
    backend.event.state = .creating;
    try std.testing.expectEqualStrings(get_event_retry, try submit_test_get_event(
        arena,
        "tenant-a",
        get_event_body,
        &get_event_submission_options,
        &backend,
    ));
    backend.read_error = null;
    try std.testing.expectEqualStrings(get_event_retry, try submit_test_get_event(
        arena,
        "tenant-a",
        get_event_body,
        &get_event_submission_options,
        &backend,
    ));
    try std.testing.expectEqualStrings(seat_ack, try submit_test_get_event(
        arena,
        "tenant-a",
        get_event_body,
        &get_event_submission_options,
        &backend,
    ));
    const first = try test_support.sqs_event(arena, "get-event", backend.outputs[0].body);
    backend.operation_item = try test_support.stored_operation(arena, null);
    backend.fail_next_update = error.AWSFailure;
    const options = &get_event_completion_options;
    try std.testing.expectEqualStrings(get_event_retry, try handle_invocation(
        arena,
        first,
        options,
        &backend,
    ));
    try std.testing.expectEqualStrings(seat_ack, try handle_invocation(
        arena,
        first,
        options,
        &backend,
    ));
    const stored_result = backend.writes[0].result;
    try std.testing.expect(std.mem.indexOf(u8, stored_result, "\"state\":\"creating\"") != null);

    backend.operation_item = try test_support.stored_operation(arena, stored_result);
    backend.event.state = .ready;
    try std.testing.expectEqualStrings(seat_ack, try submit_test_get_event(
        arena,
        "tenant-a",
        get_event_body,
        &get_event_submission_options,
        &backend,
    ));
    const second = try test_support.sqs_event(arena, "get-event", backend.outputs[1].body);
    var observer = logging.TestObserver.init(arena);
    var observed_options = get_event_completion_options;
    observed_options.logger = observer.logger();
    backend.fail_next_update = error.ConditionalCheckFailed;
    try std.testing.expectEqualStrings(seat_ack, try handle_invocation(
        arena,
        second,
        &observed_options,
        &backend,
    ));
    try std.testing.expect(std.mem.indexOf(u8, backend.outputs[1].body, "\"state\":\"ready\"") != null);
    try std.testing.expectEqualStrings("winner_observed", observer.records.items[0].outcome);
    try backend.expect_effects(.{
        .event_reads = 4,
        .batch_requests = 3,
        .published = 2,
        .update_attempts = 3,
        .completed = 1,
        .operation_reads = 2,
    });
}

test "seat submission enforces Processor Grants before tenant-scoped Event lookup" {
    const event_id = "00112233-4455-6677-8899-aabbccddeeff";
    const event_field = "\"event_id\":\"" ++ event_id ++ "\"";
    const reserve = "{\"command\":\"reserve_seats\"," ++ event_field ++
        ",\"class\":\"a\",\"quantity\":1}";
    const grant_prefix = "{\"SeatReservation\":{\"commands\":[\"reserve_seats\"],";
    const matching_grant = grant_prefix ++ event_field ++ "}}";
    const full_grant = "{\"SeatReservation\":{\"commands\":[" ++
        "\"get_event\",\"check_seats\",\"reserve_seats\"]," ++ event_field ++ "}}";
    const get_event = "{\"command\":\"get_event\"," ++ event_field ++ "}";
    const get_event_grant_prefix = "{\"SeatReservation\":{\"commands\":[\"get_event\"],";
    const get_event_grant = get_event_grant_prefix ++ event_field ++ "}}";
    const check_seats = "{\"command\":\"check_seats\"," ++ event_field ++ "}";
    const check_seats_grant_prefix = "{\"SeatReservation\":{\"commands\":[\"check_seats\"],";
    const check_seats_grant = check_seats_grant_prefix ++ event_field ++ "}}";
    const cases = [_]struct {
        grant: []const u8 = matching_grant,
        body: []const u8 = reserve,
        tenant: []const u8 = "tenant-a",
        event_state: seat.EventState = .ready,
        event_reads: usize = 0,
        failure: ?seat.FailureCode = .invalid_request,
        native_command: ?std.meta.Tag(seat.Command) = null,
    }{
        .{ .event_reads = 1, .failure = null, .native_command = .reserve_seats },
        .{ .grant = full_grant, .body = get_event, .event_reads = 1, .failure = null },
        .{
            .grant = full_grant,
            .body = check_seats,
            .event_reads = 1,
            .failure = null,
            .native_command = .check_seats,
        },
        .{ .grant = full_grant, .event_reads = 1, .failure = null, .native_command = .reserve_seats },
        .{
            .grant = "{\"SeatReservation\":{\"commands\":[\"reserve_seats\",\"reserve_seats\"]," ++
                event_field ++ "}}",
            .event_reads = 1,
            .failure = null,
            .native_command = .reserve_seats,
        },
        .{ .grant = "null", .event_reads = 1, .failure = null, .native_command = .reserve_seats },
        .{ .event_state = .creating, .event_reads = 1, .failure = .event_not_ready },
        .{ .grant = grant_prefix ++ "\"event_id\":\"00000000-0000-0000-0000-000000000002\"}}" },
        .{ .body = "{\"command\":\"create_event\",\"classes\":{\"a\":1},\"timeout_seconds\":30," ++
            "\"description\":\"Matinée\",\"sale_starts_at\":0,\"sale_ends_at\":4500000000}" },
        .{ .body = "{\"command\":\"confirm_seats\"," ++ event_field ++
            ",\"reservation_id\":\"00000000-0000-0000-0000-00000000007b\"}" },
        .{ .body = check_seats },
        .{ .body = get_event },
        .{ .grant = get_event_grant },
        .{ .grant = get_event_grant, .body = check_seats },
        .{
            .grant = get_event_grant_prefix ++
                "\"event_id\":\"00000000-0000-0000-0000-000000000002\"}}",
            .body = get_event,
        },
        .{
            .grant = get_event_grant,
            .body = get_event,
            .event_state = .creating,
            .event_reads = 1,
            .failure = null,
        },
        .{
            .grant = get_event_grant,
            .body = get_event,
            .tenant = "tenant-b",
            .event_reads = 1,
            .failure = .event_unavailable,
        },
        .{ .grant = check_seats_grant, .body = get_event },
        .{
            .grant = check_seats_grant_prefix ++
                "\"event_id\":\"00000000-0000-0000-0000-000000000002\"}}",
            .body = check_seats,
        },
        .{
            .grant = check_seats_grant,
            .body = check_seats,
            .event_reads = 1,
            .failure = null,
            .native_command = .check_seats,
        },
        .{
            .grant = check_seats_grant,
            .body = check_seats,
            .tenant = "tenant-b",
            .event_reads = 1,
            .failure = .event_unavailable,
        },
        .{
            .grant = check_seats_grant,
            .body = check_seats,
            .event_state = .creating,
            .event_reads = 1,
            .failure = .event_not_ready,
        },
        .{
            .grant = check_seats_grant,
            .body = check_seats,
            .event_state = .failed,
            .event_reads = 1,
            .failure = .event_failed,
        },
        .{ .grant = "\"opaque-grant\"" },
        .{ .grant = "{\"commands\":[\"reserve_seats\"]," ++ event_field ++ "}" },
        .{ .grant = "{\"seatReservation\":{\"commands\":[\"reserve_seats\"]," ++ event_field ++ "}}" },
        .{ .grant = grant_prefix ++ event_field ++ "},\"OtherProcessor\":{}}" },
        .{ .grant = "{\"SeatReservation\":null}" },
        .{ .grant = "{\"SeatReservation\":{" ++ event_field ++ "}}" },
        .{ .grant = grant_prefix ++ event_field ++ ",\"extra\":true}}" },
        .{ .grant = "{\"SeatReservation\":{\"commands\":[\"reserve_seats\"]}}" },
        .{ .grant = "{\"SeatReservation\":{\"command\":\"reserve_seat\"," ++ event_field ++ "}}" },
        .{ .grant = "{\"SeatReservation\":{\"commands\":\"reserve_seats\"," ++ event_field ++ "}}" },
        .{ .grant = "{\"SeatReservation\":{\"commands\":[]," ++ event_field ++ "}}" },
        .{ .grant = "{\"SeatReservation\":{\"commands\":[\"reserve_seat\"]," ++ event_field ++ "}}" },
        .{ .grant = "{\"SeatReservation\":{\"commands\":[\"reserve_seats\",1]," ++ event_field ++ "}}" },
        .{
            .grant = "{\"SeatReservation\":{\"commands\":[\"reserve_seats\",\"confirm_seats\"]," ++
                event_field ++ "}}",
        },
        .{
            .grant = "{\"SeatReservation\":{\"commands\":[" ++
                "\"reserve_seats\",\"get_event\",\"check_seats\",\"reserve_seats\"]," ++
                event_field ++ "}}",
        },
        .{ .grant = grant_prefix ++ "\"event_id\":1}}" },
        .{ .grant = grant_prefix ++ "\"event_id\":\"00112233-4455-6677-8899-AABBCCDDEEFF\"}}" },
    };
    for (cases) |case| {
        var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer storage.deinit();
        const arena = storage.allocator();
        var backend: test_support.Backend = .{
            .allocator = arena,
            .event = try test_support.ready_event(arena),
        };
        backend.event.event_id = try seat.canonical_uuid(event_id);
        backend.event.state = case.event_state;
        backend.event_read_key = .{ .tenant = case.tenant, .event_id = backend.event.event_id };
        const input = try messages.encode(arena, &.{
            .operation_id = 5,
            .internal_ulid = test_support.test_internal_ulid,
            .tenant = case.tenant,
            .body = try seat.parse_value(arena, case.body, messages.body_size_max),
            .context = .null,
            .processor_grants = try seat.parse_value(
                arena,
                case.grant,
                messages.processor_grants_size_max,
            ),
        });
        const response = try submission.handle_invocation(
            arena,
            try test_support.sqs_event(arena, "processor-grant", input),
            &.{ .events_table = "Events", .account_lookup_queue = "lookup", .native_queue = "native", .batch_size = 10, .completion_queue = "completion" },
            &backend,
        );
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
        try backend.expect_effects(.{
            .event_reads = case.event_reads,
            .batch_requests = @intFromBool(case.native_command == null),
            .send_attempts = @intFromBool(case.native_command != null),
            .published = 1,
        });
        const output = backend.outputs[0];
        const message = try messages.decode(arena, output.body);
        try std.testing.expectEqual(5, message.operation_id);
        try std.testing.expectEqual(test_support.test_internal_ulid, message.internal_ulid);
        try std.testing.expectEqualStrings(case.tenant, message.tenant);
        try std.testing.expect(message.processor_grants == .null);
        if (case.failure) |failure| {
            try std.testing.expectEqualStrings("completion", output.queue);
            try std.testing.expectEqual(failure, try seat.local_failure(&message.body));
        } else if (case.native_command) |expected_command| {
            try std.testing.expectEqualStrings(if (expected_command == .check_seats) "lookup" else "native", output.queue);
            try std.testing.expectEqualStrings("completion", message.result_queue.?);
            const context_json = try seat.encode_bounded(arena, message.context, messages.context_size_max);
            const context = try seat.decode_context(arena, context_json);
            try std.testing.expectEqual(expected_command, std.meta.activeTag(context.command));
            if (expected_command == .check_seats) {
                try std.testing.expectEqual(backend.event.event_id, context.command.check_seats);
                try std.testing.expectEqual(3, message.body.object.count());
                try std.testing.expectEqual(0, message.body.object.get("create_accounts").?.array.items.len);
                try std.testing.expectEqual(0, message.body.object.get("create_transfers").?.array.items.len);
                const lookups = message.body.object.get("lookup_accounts").?.array.items;
                try std.testing.expectEqual(backend.event.classes.len, lookups.len);
                for (lookups, backend.event.classes) |lookup, class| {
                    const id = lookup.object.get("id").?.string;
                    try std.testing.expectEqual(class.tb_account_id, try std.fmt.parseInt(u128, id, 10));
                    try std.testing.expectEqualStrings(class.tag.slice(), lookup.object.get("alias").?.string);
                }
            }
        } else {
            try std.testing.expectEqualStrings("completion", output.queue);
            try std.testing.expectEqualStrings("SUCCESS", message.body.object.get("type").?.string);
            const payload = message.body.object.get("payload").?;
            try std.testing.expectEqual(backend.event.event_id, try seat.validate_get_event_payload(&payload));
            try std.testing.expectEqualStrings(@tagName(case.event_state), payload.object.get("state").?.string);
        }
    }
}

test "seat diagnostics retain correlation while suppressing untrusted or grant-bearing previews" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const id = "00000000-0000-0000-0000-000000000005";
    const prefix = "{\"operation_id\":\"" ++ id ++ "\",\"tenant\":\"tenant-a\",\"context\":true,\"body\":null,";
    const cases = [_]struct { suffix: []const u8, preview: bool }{
        .{ .suffix = "\"processor_grants\":null}", .preview = true },
        .{ .suffix = "\"processor_grants\":\"grant-marker\"}", .preview = false },
        .{ .suffix = "\"processor_grants\":\"grant-marker\",\"unknown\":true}", .preview = false },
    };
    for (cases) |case| {
        var backend: test_support.Backend = .{ .allocator = arena, .event = try test_support.ready_event(arena) };
        const response = try submission.handle_invocation(
            arena,
            try test_support.sqs_event(arena, "seat-correlation", try std.mem.concat(arena, u8, &.{ prefix, case.suffix })),
            &.{ .events_table = "Events", .account_lookup_queue = "lookup", .native_queue = "native", .batch_size = 10, .completion_queue = "completion" },
            &backend,
        );
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
        try backend.expect_effects(.{ .report_attempts = 1, .reports = 1 });
        const report = backend.diagnostics[0];
        try std.testing.expect(std.mem.indexOf(u8, report, "grant-marker") == null);
        const diagnostic = try std.json.parseFromSliceLeaky(std.json.Value, arena, report, .{});
        try std.testing.expectEqualStrings(id, diagnostic.object.get("operation_id").?.string);
        try std.testing.expectEqualStrings("seat-correlation", diagnostic.object.get("sqs_id").?.string);
        try std.testing.expectEqual(case.preview, diagnostic.object.get("preview").? == .string);
    }
}

test "seat finalization summaries describe authoritative winners and retain retries" {
    const success = "{\"type\":\"SUCCESS\",\"payload\":{\"event_id\":\"00000000-0000-0000-0000-000000000001\",\"reservation_id\":\"00000000-0000-0000-0000-00000000007b\"}}";
    const legacy_success = "{\"type\":\"SUCCESS\",\"payload\":{\"event_id\":\"00000000-0000-0000-0000-000000000001\",\"reservation_id\":\"123\"}}";
    const failure = "{\"type\":\"FAILURE\",\"payload\":{\"code\":\"event_not_ready\"}}";
    const invalid = "{\"type\":\"SUCCESS\",\"payload\":{\"event_id\":\"00000000-0000-0000-0000-000000000001\",\"class\":\"a\",\"reservation_id\":\"123\"}}";
    const cases = [_]struct { stored: ?[]const u8 = null, write_error: ?anyerror = error.AWSFailure, read_error: ?anyerror = null, outcome: []const u8, result_type: ?[]const u8 = null, code: ?[]const u8 = null }{
        .{ .write_error = null, .outcome = "finalized", .result_type = "FAILURE", .code = "invalid_request" },
        .{ .stored = success, .outcome = "winner_observed", .result_type = "SUCCESS" },
        .{ .stored = legacy_success, .outcome = "winner_observed", .result_type = "SUCCESS" },
        .{ .stored = failure, .outcome = "winner_observed", .result_type = "FAILURE", .code = "event_not_ready" },
        .{ .outcome = "retry" },
        .{ .read_error = error.AWSFailure, .outcome = "retry" },
        .{ .stored = invalid, .outcome = "acknowledged_invalid" },
    };
    for (cases) |case| {
        var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer storage.deinit();
        const arena = storage.allocator();
        var observer = logging.TestObserver.init(arena);
        observer.fail = true;
        var metrics: logging.metrics.TestObserver = .{ .arena = arena, .fail = true };
        var logger = observer.logger();
        logger.metrics = metrics.sink();
        var backend: test_support.Backend = .{
            .allocator = arena,
            .event = try test_support.ready_event(arena),
            .operation_item = try test_support.stored_operation(arena, case.stored),
            .read_error = case.read_error,
            .fail_next_update = case.write_error,
        };
        const input = try messages.encode(arena, &.{
            .operation_id = 1,
            .tenant = "tenant-a",
            .body = try seat.parse_value(arena, "{\"code\":\"invalid_request\"}", messages.body_size_max),
            .context = .null,
        });
        const event = try test_support.sqs_event(arena, "confirmation", input);
        const response = try handle_invocation(arena, event, &.{
            .batch_size = 10,
            .operations_table = "Operations",
            .now = 2,
            .logger = logger,
        }, &backend);
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, response, .{});
        try std.testing.expectEqual(@as(usize, @intFromBool(std.mem.eql(u8, case.outcome, "retry"))), parsed.value.object.get("batchItemFailures").?.array.items.len);
        try std.testing.expectEqual(@as(usize, 1), observer.records.items.len);
        const record = observer.records.items[0];
        try std.testing.expectEqualStrings(case.outcome, record.outcome);
        try std.testing.expectEqualDeep(case.result_type, record.result_type);
        try std.testing.expectEqualDeep(case.code, record.failure_code);
        const finalized = std.mem.eql(u8, case.outcome, "finalized");
        try std.testing.expectEqual(if (finalized) @as(usize, 2) else 1, metrics.records.items.len);
        if (finalized) {
            const business = metrics.records.items[0];
            try std.testing.expectEqual(1, business.get("Finalized").?.integer);
            try std.testing.expectEqual(1, business.get("LatencyUnavailable").?.integer);
            try std.testing.expect(!business.contains("QueueToResultMs"));
            try std.testing.expect(!business.contains("SeatsInFinalizedReservations"));
        }
        const metric = metrics.records.items[metrics.records.items.len - 1];
        try std.testing.expectEqualStrings(case.outcome, metric.get("Outcome").?.string);
        try std.testing.expectEqual(1, metric.get("Records").?.integer);
        if (std.mem.eql(u8, case.outcome, "retry")) {
            try std.testing.expectEqualStrings(if (case.read_error != null) "winner_read" else "winner_validate", record.stage);
        }
        try backend.expect_effects(.{
            .update_attempts = 1,
            .completed = @intFromBool(case.write_error == null),
            .operation_reads = @intFromBool(case.write_error != null),
            .report_attempts = @intFromBool(std.mem.eql(u8, case.outcome, "acknowledged_invalid")),
            .reports = @intFromBool(std.mem.eql(u8, case.outcome, "acknowledged_invalid")),
        });
    }
}

test "durable local and native completions measure each batch record's queue timing" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const local = try messages.encode(arena, &.{
        .operation_id = 2,
        .tenant = "tenant-a",
        .body = try seat.parse_value(arena, "{\"code\":\"invalid_request\"}", messages.body_size_max),
        .context = .null,
    });
    const cases = [_]struct {
        origin: ?[]const u8,
        command: []const u8 = "confirm_seats",
        sent_ms: ?i64 = null,
    }{
        .{ .origin = "1700000000000", .sent_ms = 1700000000000 },
        .{ .origin = "1700000001000", .command = "unknown", .sent_ms = 1700000001000 },
        .{ .origin = "malformed" },
        .{ .origin = "9223372036854775807" },
        .{ .origin = null },
    };
    var records: [cases.len]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .completion, &records);
    for (&records, cases) |*record, case| {
        if (case.origin) |origin| {
            record.messageAttributes.seat_origin_sent_ms = .{ .stringValue = origin };
        }
    }
    records[1].body = local;
    var backend: test_support.Backend = .{ .allocator = arena, .event = try test_support.ready_event(arena) };
    var metrics: logging.metrics.TestObserver = .{ .arena = arena };
    const input = try test_support.batch_event(arena, &records);
    const response = try handle_invocation(arena, input, &.{
        .batch_size = 10,
        .operations_table = "Operations",
        .now = 2,
        .logger = .{ .metrics = metrics.sink() },
    }, &backend);
    try std.testing.expectEqualStrings(seat_ack, response);
    try std.testing.expectEqual(cases.len * 2, metrics.records.items.len);
    for (cases, 0..) |case, index| {
        const observation = metrics.records.items[index * 2];
        const outcome_metric = metrics.records.items[index * 2 + 1];
        try std.testing.expectEqual(1, observation.get("Finalized").?.integer);
        try std.testing.expect(!observation.contains("SeatsInFinalizedReservations"));
        try std.testing.expectEqualStrings("finalized", outcome_metric.get("Outcome").?.string);
        try std.testing.expectEqual(1, outcome_metric.get("Records").?.integer);
        try std.testing.expectEqualStrings(case.command, observation.get("Command").?.string);
        if (case.sent_ms) |sent_ms| {
            const timestamp = observation.get("_aws").?.object.get("Timestamp").?.integer;
            try std.testing.expectEqual(timestamp - sent_ms, observation.get("QueueToResultMs").?.integer);
            try std.testing.expect(!observation.contains("LatencyUnavailable"));
        } else {
            try std.testing.expectEqual(1, observation.get("LatencyUnavailable").?.integer);
            try std.testing.expect(!observation.contains("QueueToResultMs"));
        }
    }
}

test "confirmation schema errors log safe reasons and public codes only after publication" {
    const bodies = [_][]const u8{
        "{\"command\":\"confirm_seats\",\"event_id\":\"00000000-0000-0000-0000-000000000001\"}",
        "{\"command\":\"confirm_seats\",\"event_id\":\"00000000-0000-0000-0000-000000000001\",\"reservation_id\":1}",
        "{\"command\":\"confirm_seats\",\"event_id\":\"00000000-0000-0000-0000-000000000001\",\"reservation_id\":\"1\"}",
        "{\"command\":\"confirm_seats\",\"event_id\":\"00000000-0000-0000-0000-000000000001\",\"pending_id\":\"00000000-0000-0000-0000-000000000001\"}",
        "{\"command\":\"confirm_seats\",\"event_id\":\"00000000-0000-0000-0000-000000000001\",\"reservation_id\":\"00000000-0000-0000-0000-000000000001\",\"extra\":true}",
    };
    for (bodies) |body| {
        for ([_]bool{ false, true }) |fail_send| {
            var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer storage.deinit();
            const arena = storage.allocator();
            var observer = logging.TestObserver.init(arena);
            var backend: test_support.Backend = .{
                .allocator = arena,
                .event = try test_support.ready_event(arena),
                .fail_next_send = if (fail_send) error.SendFailed else null,
            };
            const input = try messages.encode(arena, &.{
                .operation_id = 1,
                .tenant = "tenant-a",
                .body = try seat.parse_value(arena, body, messages.body_size_max),
                .context = .null,
            });
            const event = try test_support.sqs_event(arena, "confirmation", input);
            _ = try submission.handle_invocation(arena, event, &.{
                .events_table = "Events",
                .batch_size = 10,
                .completion_queue = "completion",
                .account_lookup_queue = "lookup",
                .native_queue = "native",
                .logger = observer.logger(),
            }, &backend);
            const record = observer.records.items[0];
            try std.testing.expectEqualStrings(if (fail_send) "retry" else "rejected", record.outcome);
            try std.testing.expectEqualStrings("invalid_request", record.failure_code.?);
            try std.testing.expect(record.reason != null);
            try std.testing.expectEqualStrings("rejection_publish", record.stage);
            try backend.expect_effects(.{
                .batch_requests = 1,
                .published = @intFromBool(!fail_send),
            });
        }
    }
}

test "creation finalization returns the coherent winner even when the proposal differs" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var saved = try test_support.ready_event(arena);
    const winner = saved;
    saved.state = .creating;
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = saved,
        .transactions = .{
            .responses = &.{
                .{ .item = try events.encode_item(arena, &winner) },
                .{ .item = try test_support.stored_operation(arena, "{\"type\":\"SUCCESS\",\"payload\":{\"event_id\":\"00000000-0000-0000-0000-000000000001\"}}") },
            },
            .fail_next_write = error.AWSFailure,
        },
    };
    const proposal = try operation.parseCompletionJSON(arena, "{\"type\":\"FAILURE\",\"payload\":{\"code\":\"operation_rejected\"}}");
    const options: events.FinalizationOptions = .{ .events_table = "Events", .operations_table = "Operations", .now = 2 };
    const observed = try events.finalize_creation(arena, &options, &saved, &proposal, &backend);
    try std.testing.expect(observed.winner);
    try std.testing.expect(observed.result == .success);
    const written = try events.finalize_creation(arena, &options, &saved, &proposal, &backend);
    try std.testing.expect(!written.winner);
    try std.testing.expect(written.result == .failure);
    try backend.expect_effects(.{ .transaction_writes = 2, .transaction_reads = 1 });
}

fn run_runtime_test(
    fixture: *test_support.RuntimeFixture,
    script: []const test_support.RuntimeEvent,
) !void {
    var adapter: InvocationAdapter = undefined;
    adapter.init(&fixture.backend, &.{
        .logger = fixture.observer.logger(),
        .events_table = "Events",
        .batch_size = 10,
        .operations_table = "Operations",
        .now = -1, // The real handler must supply the invocation timestamp.
        .ready_cache = &fixture.cache,
    });
    install_runtime_adapter(&adapter);
    defer uninstall_runtime_adapter();
    try fixture.run(script, handler);
}

test "seat completion acknowledges a batch with 21 records" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{ .allocator = arena, .event = try test_support.ready_event(arena) };
    var records: [21]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .completion, &records);
    const input = try test_support.batch_event(arena, &records);
    const response = try handle_invocation(arena, input, &.{
        .batch_size = records.len,
        .operations_table = "Operations",
        .now = 2,
    }, &backend);
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try backend.expect_effects(.{
        .event_reads = records.len,
        .update_attempts = records.len,
        .completed = records.len,
    });
}

test "seat completion reports all ten retryable records in order" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
        .batch_updates = .{ .failures = 0b11_1111_1111 },
    };
    var records: [10]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .completion, &records);
    const input = try test_support.batch_event(arena, &records);
    const response = try handle_invocation(arena, input, &.{ .batch_size = 10, .operations_table = "Operations", .now = 2 }, &backend);
    try test_support.expect_failures(arena, response, &records);
    try backend.expect_effects(.{ .event_reads = 10, .update_attempts = 10, .operation_reads = 10 });
}

test "seat completion reports retryable finalizations before deferred deliveries" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
        .batch_updates = .{ .failures = 1 },
    };
    var records: [4]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .completion, &records);
    records[3].body = "invalid deferred envelope";
    var observer = logging.TestObserver.init(arena);
    const response = try handle_invocation(arena, try test_support.batch_event(arena, &records), &.{
        .batch_size = 2,
        .operations_table = "Operations",
        .now = 2,
        .logger = observer.logger(),
    }, &backend);
    try test_support.expect_failures(arena, response, &.{ records[0], records[2], records[3] });
    try backend.expect_effects(.{ .event_reads = 2, .update_attempts = 2, .operation_reads = 1, .completed = 1 });
    try std.testing.expectEqual(2, observer.records.items.len);
}

test "seat completion rejects malformed SQS deliveries before effects" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{ .allocator = arena, .event = try test_support.ready_event(arena) };
    var records: [3]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .completion, &records);
    const options: Options = .{ .batch_size = 2, .operations_table = "Operations", .now = 2 };
    try std.testing.expectError(
        error.UnexpectedEndOfInput,
        handle_invocation(arena, "{", &options, &backend),
    );
    records[2].eventSource = "aws:sns";
    try std.testing.expectError(
        error.UnexpectedEventSource,
        handle_invocation(arena, try test_support.batch_event(arena, &records), &options, &backend),
    );
    records[2].eventSource = "aws:sqs";
    records[2].attributes.SentTimestamp = "9223372036854775808";
    try std.testing.expectError(
        error.Overflow,
        handle_invocation(arena, try test_support.batch_event(arena, &records), &options, &backend),
    );
    try backend.expect_effects(.{});
}

test "seat completion retries deadline-stopped and deferred records without finalization effects" {
    var fixture: test_support.RuntimeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.backend.allocator;
    var records: [2]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .completion, &records);
    const response = try handle_invocation(arena, try test_support.batch_event(arena, &records), &.{
        .batch_size = 1,
        .operations_table = "Operations",
        .now = 0,
        .deadline = .{ .io = std.testing.io, .timestamp_ms = 1 },
    }, &fixture.backend);
    try test_support.expect_failures(arena, response, &records);
    try fixture.backend.expect_effects(.{});
}

test "runtime integration: seat completion retires shared sockets between authoritative reads" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    try expect_completion_pool(null, .{ 1, 1, 1 });
    try expect_completion_pool(0, .{ 1, 2, 3 });
    const processor_limit = sqs_queue.aws_options(1).max_connection_idle_ms;
    try expect_completion_pool(processor_limit, .{ 1, 1, 2 });
}

fn expect_completion_pool(limit_ms: ?u64, expected: [3]u8) !void {
    const io = std.testing.io;
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    var environment = std.process.Environ.Map.init(arena);
    defer environment.deinit();
    var resources: Runtime = undefined;
    var vtable: std.Io.VTable = undefined;
    try init_completion_peer(&resources, arena, &environment, listener.socket.address, limit_ms);
    defer resources.config.deinit();
    defer resources.persistence.deinit();
    resources.config.http_client.io = test_support.IdleClock.install(&vtable);
    var observer = logging.TestObserver.init(arena);
    var trace = logging.Context.init(observer.logger(), component);
    trace.identify(1);
    var effects: RuntimeEffects = .{ .resources = &resources, .trace = &trace };
    var peer = try io.concurrent(serve_completion_reads, .{&listener});
    defer _ = peer.cancel(io) catch {};
    const event = try events.read_request(arena, "Events", &.{
        .tenant = "tenant-a",
        .event_id = 1,
    });
    const winner = try operations.read_request(arena, "Operations", 1);
    try std.testing.expectEqual(null, try effects.get(arena, event));
    test_support.IdleClock.advance(59_999);
    try std.testing.expectEqual(null, try effects.get(arena, winner));
    test_support.IdleClock.advance(195_797);
    const pair = try effects.transact_get(arena, .{ .transact_items = &.{
        .{ .get = .{ .table_name = event.table_name, .key = event.key } },
        .{ .get = .{ .table_name = winner.table_name, .key = winner.key } },
    } });
    try std.testing.expectEqual(2, pair.responses.?.len);
    const sockets = try peer.await(io);
    try std.testing.expectEqualSlices(u8, &expected, &sockets);
    try std.testing.expectEqual(0, observer.records.items.len);
    try std.testing.expectEqual(1, resources.config.http_client.default_max_attempts);
    const options = &resources.persistence.client.options;
    try std.testing.expectEqual(null, options.transport_failure_observer);
}

fn serve_completion_reads(listener: *std.Io.net.Server) ![3]u8 {
    const io = std.testing.io;
    const targets = [_][]const u8{
        "DynamoDB_20120810.GetItem",
        "DynamoDB_20120810.GetItem",
        "DynamoDB_20120810.TransactGetItems",
    };
    var sockets: [targets.len]u8 = undefined;
    var index: usize = 0;
    for (1..targets.len + 1) |accepts| {
        const connection = try listener.accept(io);
        defer connection.close(io);
        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var reader = connection.reader(io, &input);
        var writer = connection.writer(io, &output);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        for (targets[index..]) |target| {
            var request = server.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => break,
                else => return err,
            };
            var buffer: [4096]u8 = undefined;
            const body = try test_support.read_aws_test_body(&request, target, &buffer);
            sockets[index] = @intCast(accepts);
            if (index == 2) {
                try std.testing.expect(std.mem.indexOf(u8, body, "Events") != null);
                try std.testing.expect(std.mem.indexOf(u8, body, "Operations") != null);
                try request.respond("{\"Responses\":[{},{}]}", .{ .keep_alive = false });
                return sockets;
            }
            const table = if (index == 0) "Events" else "Operations";
            try std.testing.expect(std.mem.indexOf(u8, body, table) != null);
            try request.respond("{}", .{ .keep_alive = true });
            index += 1;
        }
    }
    return error.MissingRead;
}

test "runtime integration: seat completion correlates uncertain writes with separate winner reads" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const io = std.testing.io;
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    var environment = std.process.Environ.Map.init(arena);
    defer environment.deinit();
    var resources: Runtime = undefined;
    try init_completion_peer(&resources, arena, &environment, listener.socket.address, null);
    defer resources.config.deinit();
    defer resources.persistence.deinit();

    try expect_uncertain_writes(arena, &resources);
}

fn init_completion_peer(
    resources: *Runtime,
    arena: Allocator,
    environment: *std.process.Environ.Map,
    address: std.Io.net.IpAddress,
    limit_ms: ?u64,
) !void {
    try environment.put("AWS_ACCESS_KEY_ID", "fixture");
    try environment.put("AWS_SECRET_ACCESS_KEY", "fixture");
    try environment.put("AWS_EC2_METADATA_DISABLED", "true");
    try environment.put("AWS_CONFIG_FILE", "/dev/null");
    try environment.put("AWS_SHARED_CREDENTIALS_FILE", "/dev/null");
    try environment.put("OPERATIONS_TABLE_NAME", "Operations");
    resources.config = try aws.Config.load(arena, std.testing.io, environment, .{
        .region = "ca-central-1",
        .endpoint_url = try std.fmt.allocPrint(arena, "http://{f}", .{address}),
        .max_attempts = 1,
        .max_connection_idle_ms = limit_ms,
    });
    errdefer resources.config.deinit();
    try resources.persistence.init(arena, &resources.config, environment);
}

fn expect_uncertain_writes(arena: Allocator, resources: *Runtime) !void {
    const io = std.testing.io;
    // Fail each write before any bytes reach the peer, including any unexpected retry.
    var vtable = io.vtable.*;
    vtable.operate = struct {
        fn fail_write(data: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
            if (op == .net_write) return .{ .net_write = error.ConnectionResetByPeer };
            return std.testing.io.vtable.operate(data, op);
        }
    }.fail_write;
    resources.config.http_client.inner.io = .{ .vtable = &vtable, .userdata = io.userdata };

    var observer = logging.TestObserver.init(arena);
    var trace = logging.Context.init(observer.logger(), component);
    trace.identify(1);
    trace.record.sqs_message_id = "completion";
    var effects: RuntimeEffects = .{ .resources = resources, .trace = &trace };
    const options: Options = .{ .operations_table = "Operations", .batch_size = 10, .now = 2 };
    const message = try messages.decode(arena, try test_support.completion_message(arena, 1));
    var saved = try test_support.ready_event(arena);
    saved.state = .creating;
    const proposal = try operation.parseCompletionJSON(arena,
        \\{"type":"FAILURE","payload":{"code":"operation_rejected"}}
    );
    try std.testing.expectError(error.AWSFailure, finalize_operation(
        arena,
        &message,
        &proposal,
        &options,
        &trace,
        &effects,
    ));
    try std.testing.expectError(error.AWSFailure, events.finalize_creation(arena, &.{
        .events_table = "Events",
        .operations_table = "Operations",
        .now = 2,
    }, &saved, &proposal, &effects));
    try std.testing.expectEqual(null, resources.persistence.client.options.transport_failure_observer);
    try std.testing.expectEqual(8, observer.records.items.len);
    const operations_seen = [_][]const u8{
        "DynamoDB.UpdateItem",         "DynamoDB.GetItem",
        "DynamoDB.TransactWriteItems", "DynamoDB.TransactGetItems",
    };
    const stages = [_][]const u8{ "persist", "winner_read", "creation_persist", "creation_winner_read" };
    for (operations_seen, stages, 0..) |name, stage, index| {
        const records = observer.records.items;
        const attempt = records[2 * index];
        const final = records[2 * index + 1];
        for (records[2 * index ..][0..2]) |record| {
            try std.testing.expectEqualStrings(name, record.service_operation.?);
            try std.testing.expectEqualStrings(stage, record.stage);
            try std.testing.expectEqualStrings("completion", record.sqs_message_id.?);
            try std.testing.expectEqualStrings(trace.record.operation_id.?, record.operation_id.?);
        }
        try std.testing.expectEqualStrings("send", attempt.transport_phase.?);
        try std.testing.expectEqual(true, attempt.transport_connection_marked_closing);
        try std.testing.expectEqual(1, attempt.transport_effective_max_attempts.?);
        try std.testing.expectEqualStrings(attempt.sdk_invocation_id.?, final.sdk_invocation_id.?);
        try std.testing.expectEqualStrings("transport_error", final.transport_result.?);
        try std.testing.expectEqual(1, final.transport_attempts.?);
        try std.testing.expectEqual(1, final.transport_failures.?);
        for (0..index) |earlier| {
            const previous = records[2 * earlier].sdk_invocation_id.?;
            try std.testing.expect(!std.mem.eql(u8, previous, final.sdk_invocation_id.?));
        }
    }
}

test "runtime integration: seat completion reuses ready metadata across warm invocations" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    var fixture: test_support.RuntimeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const script = try fixture.warm_events(.completion);
    try run_runtime_test(&fixture, &script);
    try fixture.expect_warm();
    try fixture.backend.expect_effects(.{ .event_reads = 1, .update_attempts = 3, .completed = 3 });
}

test "runtime integration: seat completion retries an uncertain write then acknowledges" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    var fixture: test_support.RuntimeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const script = try fixture.retry_events(.completion);
    fixture.backend.fail_next_update = error.AWSFailure;
    // Authoritative SUBMITTED readback keeps the uncertain first write retryable.
    fixture.backend.operation_item = try test_support.stored_operation(fixture.backend.allocator, null);
    try run_runtime_test(&fixture, &script);
    try fixture.expect_retry("finalized");
    try fixture.backend.expect_effects(.{ .event_reads = 1, .operation_reads = 1, .update_attempts = 2, .completed = 1 });
}

test "runtime integration: seat completion isolates batch retries and preserves durable Results" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    var fixture: test_support.RuntimeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.backend.allocator;
    var records: [10]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .completion, &records);
    records[3].body = "{";
    const failed = [_]test_support.SqsRecord{ records[1], records[7] };
    const competing: test_support.SqsRecord = .{
        .messageId = "competing",
        .body = try messages.encode(arena, &.{
            .operation_id = 5,
            .tenant = "tenant-a",
            .body = try seat.parse_value(arena, "{\"code\":\"invalid_request\"}", messages.body_size_max),
            .context = .null,
        }),
    };
    const script: [3]test_support.RuntimeEvent = .{
        .{ .request_id = "completion-batch", .payload = try test_support.batch_event(arena, &records) },
        .{ .request_id = "completion-retry", .payload = try test_support.batch_event(arena, &failed) },
        .{ .request_id = "completion-repeat", .payload = try test_support.batch_event(arena, &.{competing}) },
    };
    fixture.backend.batch_updates = .{
        .failures = (1 << 1) | (1 << 6),
        .lost_responses = 1 << 3,
    };
    try run_runtime_test(&fixture, &script);
    try fixture.expect_batch_failures(0, &failed);
    try fixture.expect_batch_failures(1, &.{});
    try fixture.expect_batch_failures(2, &.{});
    try fixture.backend.expect_effects(.{
        .event_reads = 1,
        .update_attempts = 12,
        .completed = 9,
        .operation_reads = 4,
        .report_attempts = 1,
        .reports = 1,
    });
    try std.testing.expectEqual(1, fixture.cache.count);
    const operation_ids = [_]u128{ 1, 3, 5, 6, 7, 9, 10, 2, 8 };
    for (fixture.backend.writes[0..operation_ids.len], operation_ids) |write, id| {
        try std.testing.expectEqual(id, try seat.canonical_uuid(write.id));
        const result = try operation.parseCompletionJSON(arena, write.result);
        try std.testing.expect(result == .success);
    }
    const outcomes = [_][]const u8{
        "finalized", "retry",     "finalized", "acknowledged_invalid", "winner_observed",
        "finalized", "finalized", "retry",     "finalized",            "finalized",
    };
    const summaries = fixture.observer.records.items;
    try std.testing.expectEqual(13, summaries.len);
    for (summaries[0..10], &records, outcomes) |trace, record, outcome| {
        try std.testing.expectEqualStrings(record.messageId, trace.sqs_message_id.?);
        try std.testing.expectEqualStrings(outcome, trace.outcome);
    }
    try std.testing.expectEqualStrings("RetryFinalization", summaries[1].reason.?);
    try std.testing.expectEqualStrings("RetryFinalization", summaries[7].reason.?);
    try std.testing.expectEqualStrings("winner_observed", summaries[12].outcome);
    try std.testing.expectEqualStrings("SUCCESS", summaries[12].result_type.?);
    const diagnostic = try std.json.parseFromSliceLeaky(std.json.Value, arena, fixture.backend.diagnostics[0], .{});
    try std.testing.expectEqualStrings("message-3", diagnostic.object.get("sqs_id").?.string);
}

test "runtime integration: seat completion reports malformed SQS input and recovers" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    var fixture: test_support.RuntimeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const script = try fixture.recovery_events(.completion);
    try run_runtime_test(&fixture, &script);
    try fixture.expect_recovery();
    try fixture.backend.expect_effects(.{ .event_reads = 1, .update_attempts = 1, .completed = 1 });
}
