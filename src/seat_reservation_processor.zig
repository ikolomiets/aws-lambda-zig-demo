const std = @import("std");
const aws = @import("aws");
const dynamodb = @import("dynamodb");
const lambda = @import("aws-lambda");
const operation = @import("operation");
const ulid = @import("ulid");
const messages = @import("processor_message");
const seat = @import("seat_reservation");
const events = @import("seat_reservation_persistence");
const ledger_counter = @import("ledger_counter");
const sqs_queue = @import("sqs_queue");
const logging = @import("outcome_log");
const seat_metrics = @import("seat_metrics");
const component = "seat_submission";
const Allocator = std.mem.Allocator;
const test_support = @import("seat_test_support");
const runtime_tests_enabled = if (@import("builtin").is_test)
    @import("runtime_test_options").enabled
else
    false;

pub const Options = struct {
    batch_size: usize,
    logger: logging.Logger = .{},
    events_table: []const u8,
    completion_queue: []const u8,
    // The shared sender also enforces the SQS ceiling and counts the timing attribute.
    completion_message_limit: usize = std.math.maxInt(usize),
    account_lookup_queue: []const u8,
    native_queue: []const u8 = "",
    response_allocator: ?Allocator = null,
    scratch_allocator: ?Allocator = null,
    ready_cache: ?*events.ReadyCache = null,
    query_allocator: ?Allocator = null,
    deadline: ?BatchDeadline = null,
};

pub const BatchDeadline = struct {
    io: std.Io,
    timestamp_ms: u64,

    pub fn reached(self: BatchDeadline) bool {
        if (self.timestamp_ms == 0) return false;
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        const response_margin_ms = 1000;
        return now_ms + response_margin_ms >= self.timestamp_ms;
    }
};
pub const Stage = enum { submission, completion };
pub const diagnostic_size_max = 8192;
const preview_size_max = 512;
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
        .events_table = resources.events.table_name,
        .completion_queue = resources.completion_queue,
        .account_lookup_queue = resources.account_lookup_queue,
        .native_queue = resources.native_queue,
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
    options.query_allocator = context.gpa;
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
    events: events.Persistence,
    sender: sqs_queue.Sender,
    completion_queue: []const u8,
    account_lookup_queue: []const u8,
    native_queue: []const u8,
    counter: ledger_counter.Counter,
    io: std.Io,
    previous_account_id: u128,
    ready_cache: events.ReadyCache,
    response_id: ResponseId,

    fn init(self: *Runtime, process_init: std.process.Init) !void {
        self.batch_size = try sqs_queue.configured_batch_size(process_init.environ_map);
        self.io = process_init.io;
        self.previous_account_id = 0;
        self.native_queue = try sqs_queue.configured_queue_url(
            process_init.environ_map,
            "TigerBeetleQueue",
        );
        self.account_lookup_queue = try sqs_queue.configured_queue_url(
            process_init.environ_map,
            "TigerBeetleAccountLookupQueue",
        );
        self.completion_queue = try sqs_queue.configured_queue_url(
            process_init.environ_map,
            "SeatReservationCompletionQueue",
        );
        self.config = try aws.Config.load(
            process_init.gpa,
            process_init.io,
            process_init.environ_map,
            sqs_queue.aws_options(1),
        );
        errdefer self.config.deinit();
        try self.init_events(process_init.gpa, process_init.environ_map);
        errdefer self.events.deinit();
        try self.counter.init(process_init.gpa, &self.config, process_init.environ_map);
        errdefer self.counter.deinit();
        try self.ready_cache.init(process_init.gpa, events.ReadyCache.budget_bytes_max);
        sqs_queue.Sender.init(&self.sender, process_init.gpa, &self.config);
    }

    fn init_events(
        self: *Runtime,
        allocator: Allocator,
        environment: *const std.process.Environ.Map,
    ) !void {
        try self.events.init(allocator, &self.config, environment);
        std.debug.assert(self.config.http_client.interceptors.len == 0);
        self.response_id = .{ .hooks = .{.{
            .post_receive = ResponseId.capture,
            .user_data = &self.response_id,
        }} };
        self.config.http_client.interceptors = &self.response_id.hooks;
    }

    fn deinit(self: *Runtime) void {
        self.ready_cache.deinit();
        self.sender.deinit();
        self.counter.deinit();
        self.events.deinit();
        self.config.deinit();
    }
};

// The pinned DynamoDB decoder gets only the body and status. Copy the error header
// before the SDK releases it. This single-threaded runtime owns the hook and buffer
// for the full Config lifetime, and processes only one request at a time.
const ResponseId = struct {
    hooks: [1]aws.http.Interceptor,
    bytes: [256]u8 = undefined,
    len: usize = 0,

    fn capture(data: ?*anyopaque, response: *const aws.http.Response) aws.http.RequestError!void {
        const self: *ResponseId = @ptrCast(@alignCast(data.?));
        self.len = 0;
        if (response.isSuccess()) return;
        const id = response.headers.get("x-amzn-requestid") orelse
            response.headers.get("x-amz-request-id") orelse
            response.headers.get("x-amzn-request-id") orelse return;
        self.len = @min(id.len, self.bytes.len);
        @memcpy(self.bytes[0..self.len], id[0..self.len]);
    }
};

const RuntimeEffects = struct {
    resources: *Runtime,
    trace: *logging.Context,
    origin: ?sqs_queue.Attribute = null,
    deadline: ?BatchDeadline = null,

    fn observed_client(self: *RuntimeEffects, call: *logging.AwsCall) dynamodb.Client {
        const base = &self.resources.events.client;
        self.resources.response_id.len = 0;
        return dynamodb.Client.initWithOptions(
            base.allocator,
            base.config,
            call.options(&base.options),
        );
    }

    fn request_failed(
        self: *RuntimeEffects,
        call: *logging.AwsCall,
        err: anyerror,
        diagnostic: *dynamodb.ServiceError,
    ) error{AWSFailure} {
        const id = &self.resources.response_id;
        if (id.len > 0) call.response_request_id = id.bytes[0..id.len];
        call.report_error(err, diagnostic);
        if (err == error.ServiceError) diagnostic.deinit();
        return error.AWSFailure;
    }

    pub fn get(
        self: *RuntimeEffects,
        arena: Allocator,
        request: dynamodb.GetItemInput,
    ) !?[]const events.Attribute {
        self.trace.record.stage = "event_read";
        var call: logging.AwsCall = .{
            .trace = self.trace,
            .service_operation = "DynamoDB.GetItem",
        };
        var client = self.observed_client(&call);
        defer client.deinit();
        var diagnostic: dynamodb.ServiceError = undefined;
        const response = client.getItem(
            arena,
            request,
            .{ .diagnostic = &diagnostic },
        ) catch |err| return self.request_failed(&call, err, &diagnostic);
        return response.item;
    }

    pub fn query(
        self: *RuntimeEffects,
        arena: Allocator,
        request: dynamodb.QueryInput,
    ) !dynamodb.QueryOutput {
        if (self.deadline) |deadline| {
            if (deadline.reached()) return error.EventQueryDeadline;
        }

        var call: logging.AwsCall = .{ .trace = self.trace, .service_operation = "DynamoDB.Query" };
        var client = self.observed_client(&call);
        defer client.deinit();
        var diagnostic: dynamodb.ServiceError = undefined;
        return client.query(arena, request, .{ .diagnostic = &diagnostic }) catch |err|
            return self.request_failed(&call, err, &diagnostic);
    }

    fn send_batch(
        self: *RuntimeEffects,
        batch: *Batch,
        logger: logging.Logger,
        result: *Batch.Result,
    ) void {
        self.resources.sender.send_batch(batch, logger, result);
    }

    pub fn send(self: *RuntimeEffects, arena: Allocator, queue: []const u8, body: []const u8) !void {
        return self.resources.sender.send_observed_with_attribute(arena, queue, body, self.origin, self.trace);
    }

    pub fn now(self: *const RuntimeEffects) operation.UnixSeconds {
        return std.Io.Clock.real.now(self.resources.io).toSeconds();
    }

    pub fn allocate(self: *RuntimeEffects, arena: Allocator) !u32 {
        self.trace.record.stage = "ledger_allocate";
        return self.resources.counter.allocate_observed(arena, self.trace);
    }

    pub fn generate_account_id(self: *RuntimeEffects) !u128 {
        self.trace.record.stage = "id_generate";
        const previous = self.resources.previous_account_id;
        std.debug.assert(previous <= seat.native_id_max);

        const id = try ulid.generate_monotonic(self.resources.io, previous);
        if (id > seat.native_id_max) return error.IDGenerationFailed;
        std.debug.assert(id > previous);
        self.resources.previous_account_id = id;
        return id;
    }

    pub fn put(self: *RuntimeEffects, arena: Allocator, request: dynamodb.PutItemInput) !void {
        self.trace.record.stage = "event_insert";
        var call: logging.AwsCall = .{
            .trace = self.trace,
            .service_operation = "DynamoDB.PutItem",
        };
        var client = self.observed_client(&call);
        defer client.deinit();
        var diagnostic: dynamodb.ServiceError = undefined;
        _ = client.putItem(arena, request, .{ .diagnostic = &diagnostic }) catch |err|
            return self.request_failed(&call, err, &diagnostic);
    }

    pub fn report(_: *RuntimeEffects, diagnostic: []const u8) !void {
        std.log.err("{s}", .{diagnostic});
    }
};

/// Only external DynamoDB, SQS and diagnostic effects are supplied by the backend.
pub fn handle_invocation(
    arena: Allocator,
    input: []const u8,
    options: *const Options,
    backend: anytype,
) ![]const u8 {
    return handle_batch(arena, input, component, options, backend, submit_records);
}

pub fn handle_batch(
    arena: Allocator,
    input: []const u8,
    batch_component: []const u8,
    options: anytype,
    backend: anytype,
    comptime process_records_fn: anytype,
) ![]const u8 {
    std.debug.assert(options.batch_size > 0);
    var invocation = logging.Context.init(options.logger, batch_component);
    const records = sqs_queue.parse_event(arena, input) catch |err| {
        invocation.finish(.ERROR, "event_parse", "retry", @errorName(err));
        invocation.emit();
        return err;
    };
    const record_count = @min(records.len, options.batch_size);
    const failures = try arena.alloc([]const u8, records.len);
    defer arena.free(failures);
    var failure_count = try process_records_fn(
        arena,
        records[0..record_count],
        failures,
        options,
        backend,
    );
    std.debug.assert(failure_count <= record_count);
    for (records[record_count..]) |*record| {
        failures[failure_count] = record.id;
        failure_count += 1;
    }
    std.debug.assert(failure_count <= failures.len);
    return lambda.sqs.encodeResponse(
        options.response_allocator orelse arena,
        failures[0..failure_count],
    ) catch |err| {
        invocation.finish(.ERROR, "response_encode", "retry", @errorName(err));
        invocation.emit();
        return err;
    };
}

fn submit_records(
    arena: Allocator,
    records: []const lambda.sqs.Message,
    failures: [][]const u8,
    options: *const Options,
    backend: anytype,
) !usize {
    const retries = try arena.alloc(bool, records.len);
    defer arena.free(retries);
    @memset(retries, false);
    var local: LocalCompletions = .{ .batch = undefined, .options = options, .retries = retries };
    try local.batch.init(arena, records.len);
    defer local.batch.deinit();
    try local.batch.set_origin(seat_metrics.origin_attribute);
    local.process(arena, records, backend);

    var count: usize = 0;
    for (records, retries) |*record, retry| {
        if (!retry) continue;
        failures[count] = record.id;
        count += 1;
    }
    return count;
}

const Batch = sqs_queue.Batch;

const LocalCompletions = struct {
    batch: Batch,
    options: *const Options,
    // UUID slices refer to their own Context. One extra stable slot lets the
    // current record outlive a prefix flush without moving any pending trace.
    traces: [Batch.capacity + 1]logging.Context = undefined,
    pending: [Batch.capacity]*logging.Context = undefined,
    cursor: usize = 0,
    retries: []bool,
    index: usize = 0,
    stopped: bool = false,
    enqueued: bool = false,

    fn process(
        self: *LocalCompletions,
        arena: Allocator,
        records: []const lambda.sqs.Message,
        backend: anytype,
    ) void {
        const options = self.options;
        for (records, 0..) |*record, index| {
            self.index = index;
            self.enqueued = false;
            var scratch = std.heap.ArenaAllocator.init(options.scratch_allocator orelse arena);
            defer scratch.deinit();
            const trace = &self.traces[self.cursor];
            trace.* = logging.Context.init(options.logger, component);
            sqs_queue.set_log_metadata(trace, record);
            handle_record(scratch.allocator(), record, options, trace, backend, self) catch |err| {
                if (err == error.BatchDeadline) {
                    self.stopped = true;
                    trace.record.stage = "batch_deadline";
                }
                trace.finish(.ERROR, trace.record.stage, "retry", @errorName(err));
                self.retries[index] = true;
            };
            if (!self.enqueued) {
                trace.emit();
                trace.emit_record_outcome();
            }
        }
        self.flush(backend);
    }

    fn check_time(self: *LocalCompletions) !void {
        if (!self.stopped) {
            if (self.options.deadline) |deadline| self.stopped = deadline.reached();
        }
        if (self.stopped) return error.BatchDeadline;
    }

    fn flush(self: *LocalCompletions, backend: anytype) void {
        const batch = &self.batch;
        if (batch.count == 0) return;
        self.check_time() catch {
            for (self.pending[0..batch.count]) |trace| {
                trace.finish(.ERROR, "batch_deadline", "retry", "BatchDeadline");
                trace.emit();
                trace.emit_record_outcome();
            }
            batch.reset();
            return;
        };
        var result: Batch.Result = undefined;
        const submitted = batch.count;
        const sender = if (comptime @TypeOf(backend) == *Runtime) &backend.sender else backend;
        sender.send_batch(batch, self.options.logger, &result);
        std.debug.assert(batch.count == 0);
        std.debug.assert(result.count == submitted);
        for (result.entries[0..result.count], self.pending[0..result.count]) |*entry, trace| {
            if (result.uncertainty != null) {
                trace.finish(.ERROR, trace.record.stage, "retry", "UncertainPublication");
            } else if (!entry.accepted) {
                trace.finish(.ERROR, trace.record.stage, "retry", "EntryFailed");
            } else {
                self.retries[entry.source] = false;
                if (trace.record.failure_code != null) {
                    trace.finish(.WARN, "rejection_publish", "rejected", trace.record.reason);
                } else {
                    trace.record.result_type = "SUCCESS";
                    trace.finish(.INFO, "local_success_publish", "dispatched", null);
                }
            }
            trace.emit();
            trace.emit_record_outcome();
        }
    }

    fn before_work(self: *LocalCompletions, backend: anytype) !void {
        self.flush(backend);
        try self.check_time();
    }

    fn encode_entry(self: *LocalCompletions, output: *const messages.Message) !Batch.Action {
        const reservation = switch (try self.batch.reserve(&.{
            .source = self.index,
            .queue_url = self.options.completion_queue,
            .limit = self.options.completion_message_limit,
            .sent_ms = self.traces[self.cursor].record.sqs_sent_ms orelse 0,
        })) {
            .reserved => |reservation| reservation,
            .flush_first => return .flush_first,
        };
        const encoded = messages.encode_into(reservation.buffer, output) catch |err| {
            if (err == error.WriteFailed) return reservation.overflow();
            try reservation.cancel();
            return err;
        };
        return reservation.commit(encoded.len);
    }

    fn enqueue(self: *LocalCompletions, output: *const messages.Message, backend: anytype) !void {
        const trace = &self.traces[self.cursor];
        var action = try self.encode_entry(output);
        if (action == .flush_first) {
            try self.before_work(backend);
            action = try self.encode_entry(output);
            std.debug.assert(action != .flush_first);
        }
        trace.record.stage = if (trace.record.failure_code != null)
            "rejection_publish"
        else
            "local_success_publish";
        std.debug.assert(self.batch.count > 0);
        std.debug.assert(!self.batch.pending);
        self.pending[self.batch.count - 1] = trace;
        self.cursor = (self.cursor + 1) % self.traces.len;
        self.enqueued = true;
        self.retries[self.index] = true;
        if (action == .full) self.flush(backend);
    }
};

fn handle_record(
    arena: Allocator,
    record: *const lambda.sqs.Message,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
    local: *LocalCompletions,
) !void {
    try local.check_time();
    if (comptime @TypeOf(backend) != *Runtime) {
        return process_record(arena, record.id, record.body, options, trace, backend, local);
    }
    var timestamp: [std.fmt.count("{d}", .{std.math.maxInt(i64)})]u8 = undefined;
    const origin: ?sqs_queue.Attribute = if (record.sent_ms > 0)
        .{
            .key = seat_metrics.origin_attribute,
            .value = std.fmt.bufPrint(&timestamp, "{d}", .{record.sent_ms}) catch unreachable,
        }
    else
        null;
    var effects: RuntimeEffects = .{
        .resources = backend,
        .trace = trace,
        .origin = origin,
        .deadline = options.deadline,
    };
    return process_record(arena, record.id, record.body, options, trace, &effects, local);
}

fn process_record(
    arena: Allocator,
    sqs_id: []const u8,
    input: []const u8,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
    local: *LocalCompletions,
) anyerror!void {
    trace.record.stage = "envelope_decode";
    const message = messages.decode(arena, input) catch |err| {
        if (err == error.OutOfMemory) return err;
        trace.finish(.ERROR, trace.record.stage, "acknowledged_invalid", @errorName(err));
        diagnose(arena, .submission, @errorName(err), sqs_id, input, null, backend);
        return;
    };
    trace.identify(message.operation_id);
    trace.record.command = seat_metrics.recognized_command(&message.body);
    if (message.result_queue != null or message.context != .null) {
        trace.finish(.ERROR, "envelope_validate", "acknowledged_invalid", "InvalidSubmissionEnvelope");
        diagnose(arena, .submission, "InvalidSubmissionEnvelope", sqs_id, input, &message, backend);
        return;
    }
    trace.record.stage = "admission";
    const decision = admission(arena, &message, options, trace, backend) catch |err| {
        if (err == error.InvalidItem) {
            trace.finish(.ERROR, trace.record.stage, "acknowledged_invalid", @errorName(err));
            diagnose(arena, .submission, "InvalidEventMetadata", sqs_id, input, &message, backend);
            return;
        }
        return err;
    };
    const rejection = switch (decision) {
        .rejected => |rejection| rejection,
        .get_event => |*event| {
            try publish_local_success(
                arena,
                &message,
                &.{ .get_event = event },
                trace,
                backend,
                local,
            );
            return;
        },
        .get_events => {
            try local.before_work(backend);
            trace.record.stage = "events_query";
            const entries = try events.list_events(
                arena,
                options.query_allocator orelse arena,
                options.events_table,
                message.tenant,
                backend,
            );
            try publish_local_success(
                arena,
                &message,
                &.{ .get_events = entries },
                trace,
                backend,
                local,
            );
            return;
        },
        .accepted => |*accepted| {
            try local.before_work(backend);
            trace.record.stage = "dispatch";
            const dispatch = switch (accepted.command) {
                .create_event => create_event(arena, &message, &accepted.command, options, trace, backend),
                .reserve_seats, .confirm_seats, .check_seats => dispatch_native(
                    arena,
                    &message,
                    &.{
                        .command = &accepted.command,
                        .event = &accepted.event.?,
                        .attempt_id = accepted.attempt_id,
                    },
                    options,
                    trace,
                    backend,
                ),
                .get_event, .get_events => unreachable,
            };
            const published = dispatch catch |err| {
                if (err == error.InvalidItem or err == error.EventConflict) {
                    trace.finish(.ERROR, trace.record.stage, "acknowledged_invalid", @errorName(err));
                    diagnose(arena, .submission, @errorName(err), sqs_id, input, &message, backend);
                    return;
                }
                return err;
            };
            trace.finish(.INFO, if (published) "native_publish" else "event_terminal", "dispatched", if (published) null else "EventAlreadyTerminal");
            return;
        },
    };
    try publish_rejection(arena, sqs_id, input, &message, rejection, trace, backend, local);
}

fn publish_rejection(
    arena: Allocator,
    sqs_id: []const u8,
    input: []const u8,
    message: *const messages.Message,
    rejection: Rejection,
    trace: *logging.Context,
    backend: anytype,
    local: *LocalCompletions,
) !void {
    trace.record.failure_code = @tagName(rejection.code);
    trace.record.reason = rejection.reason;
    trace.record.stage = "rejection_encode";
    var body: std.json.ObjectMap = .empty;
    try body.put(arena, "code", .{ .string = @tagName(rejection.code) });
    local.enqueue(&.{
        .operation_id = message.operation_id,
        .internal_ulid = message.internal_ulid,
        .tenant = message.tenant,
        .body = .{ .object = body },
        .context = message.body,
        .processor_grants = .null,
    }, backend) catch |err| {
        if (err != error.ContextTooLarge) return err;
        trace.finish(.ERROR, trace.record.stage, "acknowledged_invalid", @errorName(err));
        diagnose(arena, .submission, @errorName(err), sqs_id, input, message, backend);
        return;
    };
}

fn publish_local_success(
    arena: Allocator,
    message: *const messages.Message,
    success: *const seat.Success,
    trace: *logging.Context,
    backend: anytype,
    local: *LocalCompletions,
) !void {
    trace.record.stage = "result_encode";
    const result = try seat.encode_result(arena, &.{ .success = success.* });
    try local.enqueue(&.{
        .operation_id = message.operation_id,
        .internal_ulid = message.internal_ulid,
        .tenant = message.tenant,
        .body = try seat.parse_value(arena, result, messages.body_size_max),
        .context = message.body,
        .processor_grants = .null,
    }, backend);
}

fn create_event(
    arena: Allocator,
    message: *const messages.Message,
    command: *const seat.Command,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !bool {
    std.debug.assert(command.* == .create_event);
    trace.record.stage = "event_read";
    var saved = events.read_event(arena, options.events_table, &.{
        .tenant = message.tenant,
        .event_id = message.operation_id,
    }, backend) catch |err| switch (err) {
        error.EventUnavailable => try insert_event(
            arena,
            message,
            &command.create_event,
            options,
            trace,
            backend,
        ),
        else => return err,
    };
    trace.record.stage = "event_validate";
    try seat.validate_configuration(&command.create_event, &saved);
    // Permanent terminal Events never restart native initialization.
    if (saved.state != .creating) return false;
    return dispatch_native(
        arena,
        message,
        &.{ .command = command, .event = &saved, .attempt_id = 0 },
        options,
        trace,
        backend,
    );
}

fn dispatch_native(
    arena: Allocator,
    message: *const messages.Message,
    native: *const seat.NativeBody,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !bool {
    trace.record.stage = "native_encode";
    const body = try seat.encode_native_body(arena, native);
    trace.record.stage = "context_encode";
    const context = try seat.encode_context(
        arena,
        native.command,
        switch (native.command.*) {
            .reserve_seats, .confirm_seats => native.attempt_id,
            else => null,
        },
    );
    trace.record.stage = "message_encode";
    const output = try messages.encode(arena, &.{
        .operation_id = message.operation_id,
        .internal_ulid = message.internal_ulid,
        .tenant = message.tenant,
        .body = try seat.parse_value(arena, body, messages.body_size_max),
        .context = try seat.parse_value(arena, context, messages.context_size_max),
        .processor_grants = .null,
        .result_queue = options.completion_queue,
    });
    trace.record.stage = "native_publish";
    const queue = switch (native.command.*) {
        .check_seats => options.account_lookup_queue,
        .create_event, .reserve_seats, .confirm_seats => options.native_queue,
        .get_event, .get_events => unreachable,
    };
    if (options.deadline) |deadline| {
        if (deadline.reached()) return error.BatchDeadline;
    }
    try backend.send(arena, queue, output);
    return true;
}

fn insert_event(
    arena: Allocator,
    message: *const messages.Message,
    create: *const seat.CreateEvent,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !seat.Event {
    trace.record.stage = "ledger_allocate";
    const ledger = try backend.allocate(arena);
    trace.record.stage = "id_generate";
    const capacity = try backend.generate_account_id();
    const allocation = try backend.generate_account_id();
    const classes = try arena.alloc(seat.EventClass, create.classes.len);
    for (create.classes, classes) |source, *target| target.* = .{
        .tag = source.tag,
        .total = source.total,
        .tb_account_id = try backend.generate_account_id(),
    };
    const candidate: seat.Event = .{
        .tenant = message.tenant,
        .event_id = message.operation_id,
        .ledger = ledger,
        .capacity_account_id = capacity,
        .allocation_account_id = allocation,
        .classes = classes,
        .timeout_seconds = create.timeout_seconds,
        .description = create.description,
        .created_at = backend.now(),
        .sale_window = create.sale_window,
        .state = .creating,
    };
    trace.record.stage = "event_insert";
    return events.insert(arena, options.events_table, &candidate, backend);
}

const Rejection = struct { code: seat.FailureCode, reason: []const u8 };

const Admission = union(enum) {
    rejected: Rejection,
    get_event: seat.Event,
    get_events,
    accepted: struct { command: seat.Command, event: ?seat.Event, attempt_id: u128 },
};

fn validate_processor_grant(
    grants: *const std.json.Value,
    command: *const seat.Command,
) error{ InvalidProcessorGrant, ProcessorGrantMismatch }!void {
    const commands_count_max = 3;
    if (grants.* == .null) return;
    seat.exact_fields(grants, &.{"SeatReservation"}) catch return error.InvalidProcessorGrant;

    const grant = grants.object.get("SeatReservation").?;
    seat.exact_fields(&grant, &.{ "commands", "event_id" }) catch
        return error.InvalidProcessorGrant;

    const commands = grant.object.get("commands").?;
    if (commands != .array) return error.InvalidProcessorGrant;
    const entries = commands.array.items;
    if (entries.len == 0 or entries.len > commands_count_max) return error.InvalidProcessorGrant;

    const requested_command = std.meta.activeTag(command.*);
    var command_matches = false;
    for (entries) |entry| {
        const name = seat.string_value(entry) catch return error.InvalidProcessorGrant;
        const allowed = std.meta.stringToEnum(std.meta.Tag(seat.Command), name) orelse
            return error.InvalidProcessorGrant;
        switch (allowed) {
            .get_event, .check_seats, .reserve_seats => {},
            .create_event, .confirm_seats, .get_events => return error.InvalidProcessorGrant,
        }
        if (requested_command == allowed) command_matches = true;
    }

    const event_id_text = seat.string_value(grant.object.get("event_id").?) catch
        return error.InvalidProcessorGrant;
    const event_id = seat.canonical_uuid(event_id_text) catch return error.InvalidProcessorGrant;
    if (!command_matches) return error.ProcessorGrantMismatch;
    const requested_event_id = seat.command_event_id(command) orelse return error.ProcessorGrantMismatch;
    if (requested_event_id != event_id) return error.ProcessorGrantMismatch;
}

fn admission(
    arena: Allocator,
    message: *const messages.Message,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !Admission {
    trace.record.stage = "schema_validate";
    _ = seat.bounded_size(message.body, operation.body_size_max) catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{ .rejected = .{ .code = .invalid_request, .reason = @errorName(err) } };
    };
    const command = seat.command_from_value(arena, &message.body) catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{ .rejected = .{ .code = .invalid_request, .reason = @errorName(err) } };
    };
    validate_processor_grant(&message.processor_grants, &command) catch |err| {
        return .{ .rejected = .{ .code = .invalid_request, .reason = @errorName(err) } };
    };
    if (command == .get_events) return .get_events;
    var saved: ?seat.Event = null;
    if (seat.command_event_id(&command)) |id| {
        trace.record.stage = "event_read";
        saved = events.read_cached_event(
            arena,
            options.events_table,
            &.{ .tenant = message.tenant, .event_id = id },
            options.ready_cache,
            backend,
        ) catch |err| {
            if (err == error.EventUnavailable) return .{ .rejected = .{ .code = .event_unavailable, .reason = @errorName(err) } };
            return err;
        };
    }
    if (command == .get_event) {
        const event = &saved.?;
        std.debug.assert(event.event_id == command.get_event);
        std.debug.assert(std.mem.eql(u8, event.tenant, message.tenant));
        return .{ .get_event = event.* };
    }
    trace.record.stage = "admission";
    _ = seat.admit(arena, &command, if (saved) |*event| event else null, &.{
        .operation_id = message.operation_id,
        .internal_ulid = message.internal_ulid,
        .tenant = message.tenant,
        .result_queue = options.completion_queue,
        .now = backend.now(),
    }) catch |err| return switch (err) {
        error.EventUnavailable => .{ .rejected = .{ .code = .event_unavailable, .reason = @errorName(err) } },
        error.EventNotReady => .{ .rejected = .{ .code = .event_not_ready, .reason = @errorName(err) } },
        error.EventFailed => .{ .rejected = .{ .code = .event_failed, .reason = @errorName(err) } },
        error.OutsideSaleWindow => .{ .rejected = .{ .code = .outside_sale_window, .reason = @errorName(err) } },
        error.UnknownClass => .{ .rejected = .{ .code = .unknown_class, .reason = @errorName(err) } },
        error.OutOfMemory => err,
        else => .{ .rejected = .{ .code = .invalid_request, .reason = @errorName(err) } },
    };
    const attempt_id = switch (command) {
        .reserve_seats, .confirm_seats => id: {
            const id = transfer_id(message);
            seat.validate_attempt_id(&command, id) catch |err| {
                return .{ .rejected = .{ .code = .invalid_request, .reason = @errorName(err) } };
            };
            break :id id;
        },
        .create_event, .check_seats => 0,
        .get_event, .get_events => unreachable,
    };
    return .{ .accepted = .{ .command = command, .event = saved, .attempt_id = attempt_id } };
}

fn transfer_id(message: *const messages.Message) u128 {
    if (message.internal_ulid != 0) return message.internal_ulid;

    // Older Operations lack an Internal ULID. A separate derivation gives their retries a stable ID.
    var uuid: [16]u8 = undefined;
    std.mem.writeInt(u128, &uuid, message.operation_id, .big);
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update("seat-reservation:legacy-transfer-id");
    hash.update(&uuid);
    var digest: [16]u8 = undefined;
    hash.final(&digest);
    return std.mem.readInt(u128, &digest, .big);
}

/// No allocation or log delivery is required to acknowledge a diagnosed message.
pub fn diagnose(
    arena: Allocator,
    stage: Stage,
    reason: []const u8,
    sqs_id: []const u8,
    input: []const u8,
    message: ?*const messages.Message,
    backend: anytype,
) void {
    var buffer: [diagnostic_size_max]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var preview_buffer: [preview_size_max * 4]u8 = undefined;
    var sqs_buffer: [128 * 4]u8 = undefined;
    var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
    var tenant: ?[]const u8 = null;
    var operation_id: ?[]const u8 = null;
    var preview: ?[]const u8 = null;
    if (message) |valid| {
        operation_id = operation.uuidToString(valid.operation_id, &uuid_buffer);
        tenant = valid.tenant;
        if (valid.processor_grants == .null) {
            preview = escaped_bytes(input[0..@min(input.len, preview_size_max)], &preview_buffer);
        }
    } else if (input.len <= messages.encoded_size_max) {
        // A usable correlation can survive missing Context or an invalid Body contract.
        if (seat.parse_value(arena, input, messages.encoded_size_max)) |value| {
            if (value == .object) {
                if (value.object.get("operation_id")) |id| {
                    if (id == .string) {
                        if (seat.canonical_uuid(id.string)) |parsed| {
                            operation_id = operation.uuidToString(parsed, &uuid_buffer);
                        } else |_| {}
                    }
                }
                if (value.object.get("tenant")) |candidate| {
                    if (candidate == .string) {
                        if (operation.validateTenant(candidate.string)) |_| {
                            tenant = candidate.string;
                        } else |_| {}
                    }
                }
            }
        } else |_| {}
    }
    std.json.Stringify.value(.{
        .level = "ERROR",
        .stage = @tagName(stage),
        .reason = reason,
        .sqs_id = escaped_bytes(sqs_id[0..@min(sqs_id.len, 128)], &sqs_buffer),
        .operation_id = operation_id,
        .tenant = tenant,
        .body_length = input.len,
        .preview = preview,
        .truncated = preview != null and input.len > preview_size_max,
    }, .{}, &writer) catch return;
    std.debug.assert(writer.end <= diagnostic_size_max);
    backend.report(writer.buffered()) catch {};
}

fn escaped_bytes(input: []const u8, output: []u8) []const u8 {
    std.debug.assert(output.len >= input.len * 4);
    const hex = "0123456789abcdef";
    var count: usize = 0;
    for (input) |byte| {
        if (byte >= 0x20 and byte <= 0x7e) {
            output[count] = byte;
            count += 1;
        } else {
            output[count..][0..4].* = .{ '\\', 'x', hex[byte >> 4], hex[byte & 15] };
            count += 4;
        }
    }
    return output[0..count];
}

fn run_runtime_test(
    fixture: *test_support.RuntimeFixture,
    script: []const test_support.RuntimeEvent,
) !void {
    var adapter: InvocationAdapter = undefined;
    adapter.init(&fixture.backend, &.{
        .logger = fixture.observer.logger(),
        .events_table = "Events",
        .account_lookup_queue = "lookup",
        .native_queue = "native",
        .batch_size = 10,
        .completion_queue = "completion",
        .ready_cache = &fixture.cache,
    });
    install_runtime_adapter(&adapter);
    defer uninstall_runtime_adapter();
    try fixture.run(script, handler);
}

test "seat account IDs follow the TigerBeetle sequence across clock and entropy changes" {
    const Clock = struct {
        timestamp_ms: i64 = -1,
        entropy: ?u80 = null,

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .real);
            const fixture: *@This() = @ptrCast(@alignCast(userdata.?));
            return .{ .nanoseconds = @as(i96, fixture.timestamp_ms) * std.time.ns_per_ms };
        }

        fn random(userdata: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
            const fixture: *@This() = @ptrCast(@alignCast(userdata.?));
            const entropy = fixture.entropy orelse return error.EntropyUnavailable;
            std.debug.assert(bytes.len == 10);
            std.mem.writeInt(u80, bytes[0..10], entropy, .big);
        }
    };
    var clock: Clock = .{};
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    vtable.randomSecure = Clock.random;
    var resources: Runtime = undefined;
    resources.io = .{ .userdata = &clock, .vtable = &vtable };
    resources.previous_account_id = 0;
    var trace = logging.Context.init(.{}, component);
    var effects: RuntimeEffects = .{ .resources = &resources, .trace = &trace };

    try std.testing.expectEqual(@as(u128, 1), try effects.generate_account_id());
    clock.timestamp_ms = 100;
    clock.entropy = std.math.maxInt(u80) - 1;
    const first = (@as(u128, 100) << 80) | (std.math.maxInt(u80) - 1);
    try std.testing.expectEqual(first, try effects.generate_account_id());
    clock.entropy = null;
    try std.testing.expectEqual(first + 1, try effects.generate_account_id());
    clock.timestamp_ms = 99;
    try std.testing.expectEqual(@as(u128, 101) << 80, try effects.generate_account_id());
    clock.timestamp_ms = 101;
    const carried_id = (@as(u128, 101) << 80) | 1;
    try std.testing.expectEqual(carried_id, try effects.generate_account_id());

    clock.timestamp_ms = 102;
    try std.testing.expectError(error.EntropyUnavailable, effects.generate_account_id());
    try std.testing.expectEqual(carried_id, resources.previous_account_id);
    clock.entropy = 42;
    try std.testing.expectEqual((@as(u128, 102) << 80) | 42, try effects.generate_account_id());

    resources.previous_account_id = seat.native_id_max;
    try std.testing.expectError(error.IDGenerationFailed, effects.generate_account_id());
    try std.testing.expectEqual(seat.native_id_max, resources.previous_account_id);
}

test "submission reports the final SQS outcome after a rejected command is published" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    var observer: logging.metrics.TestObserver = .{ .arena = arena };
    const message = try test_support.submission_message(arena, 1, "{}");
    const event = try test_support.sqs_event(arena, "submission", message);
    const completion_queue = "https://sqs.example.invalid/completion";
    const response = try handle_invocation(arena, event, &.{
        .events_table = "Events",
        .batch_size = 10,
        .completion_queue = completion_queue,
        .account_lookup_queue = "lookup",
        .logger = .{ .metrics = observer.sink() },
    }, &backend);
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(1, backend.effects.published);
    try std.testing.expectEqual(1, backend.effects.batch_requests);
    try std.testing.expectEqualStrings(completion_queue, backend.outputs[0].queue);
    try std.testing.expectEqual(1, observer.records.items.len);
    const outcome = observer.records.items[0];
    try std.testing.expectEqualStrings(component, outcome.get("Component").?.string);
    try std.testing.expectEqualStrings("rejected", outcome.get("Outcome").?.string);
    try std.testing.expectEqual(1, outcome.get("Records").?.integer);
}

test "fifty seat reservations fit the framed execution delivery" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const body = try seat.parse_value(arena,
        \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":1}
    , messages.body_size_max);
    const options: Options = .{
        .events_table = "Events",
        .account_lookup_queue = "lookup",
        .native_queue = "native",
        .batch_size = 8,
        .completion_queue = "completion",
    };
    var reservations: [50][]const u8 = undefined;
    for (&reservations, 1..) |*reservation, id| {
        var backend: test_support.Backend = .{
            .allocator = arena,
            .event = try test_support.ready_event(arena),
        };
        const input = try messages.encode(arena, &.{
            .operation_id = id,
            .internal_ulid = test_support.test_internal_ulid + id,
            .tenant = "tenant-a",
            .body = body,
            .context = .null,
        });
        const event = try test_support.sqs_event(arena, "reserve", input);
        _ = try handle_invocation(arena, event, &options, &backend);
        try std.testing.expectEqual(1, backend.effects.published);
        try std.testing.expectEqualStrings("native", backend.outputs[0].queue);
        reservation.* = backend.outputs[0].body;
    }
    const delivery = try @import("runtime_test_support").framed_batch_event(arena, &reservations);
    try std.testing.expect(delivery.len <= 6 * 1024 * 1024);
    const records = try sqs_queue.parse_event(arena, delivery);
    try std.testing.expectEqual(50, records.len);
    for (records, 1..) |*record, id| {
        const queued = try messages.decode(arena, record.body);
        try std.testing.expectEqual(id, queued.operation_id);
        try std.testing.expectEqualStrings("completion", queued.result_queue.?);
    }
}

test "reserve submission reuses its native transfer and Context on redelivery" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const body = try seat.parse_value(arena,
        \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":1}
    , messages.body_size_max);
    const options: Options = .{
        .events_table = "Events",
        .account_lookup_queue = "lookup",
        .native_queue = "native",
        .batch_size = 10,
        .completion_queue = "completion",
    };
    var legacy_id: ?u128 = null;
    for ([_]u128{ test_support.test_internal_ulid, 0, 0 }, 1..) |internal_ulid, id| {
        var backend: test_support.Backend = .{
            .allocator = arena,
            .event = try test_support.ready_event(arena),
        };
        const input = try messages.encode(arena, &.{
            .operation_id = id,
            .internal_ulid = internal_ulid,
            .tenant = "tenant-a",
            .body = body,
            .context = .null,
        });
        const event = try test_support.sqs_event(arena, "reserve", input);
        for (0..2) |_| {
            try std.testing.expectEqualStrings(
                "{\"batchItemFailures\":[]}",
                try handle_invocation(arena, event, &options, &backend),
            );
        }
        try backend.expect_effects(.{ .event_reads = 2, .send_attempts = 2, .published = 2 });
        try std.testing.expectEqualStrings("native", backend.outputs[0].queue);
        try std.testing.expectEqualStrings(backend.outputs[0].body, backend.outputs[1].body);
        const native = try messages.decode(arena, backend.outputs[0].body);
        const transfer = native.body.object.get("create_transfers").?.array.items[0];
        const transfer_id_value = try std.fmt.parseInt(u128, transfer.object.get("id").?.string, 10);
        const reservation_id = native.context.object.get("reservation_id").?.string;
        try std.testing.expectEqual(internal_ulid, native.internal_ulid);
        try std.testing.expectEqual(transfer_id_value, try operation.uuidFromString(reservation_id));
        if (internal_ulid != 0) {
            try std.testing.expectEqual(internal_ulid, transfer_id_value);
        } else {
            try seat.validate_native_id(transfer_id_value);
            try std.testing.expect(legacy_id != transfer_id_value);
            legacy_id = transfer_id_value;
        }
    }
}

test "confirmation rejects an Internal ULID that cannot be its posting ID" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const body = try seat.parse_value(arena,
        \\{"command":"confirm_seats","event_id":"00000000-0000-0000-0000-000000000001","reservation_id":"00000000-0000-0000-0000-00000000007b"}
    , messages.body_size_max);
    for ([_]u128{ 123, std.math.maxInt(u128) }) |internal_ulid| {
        var backend: test_support.Backend = .{
            .allocator = arena,
            .event = try test_support.ready_event(arena),
        };
        const input = try messages.encode(arena, &.{
            .operation_id = 2,
            .internal_ulid = internal_ulid,
            .tenant = "tenant-a",
            .body = body,
            .context = .null,
        });
        const response = try handle_invocation(
            arena,
            try test_support.sqs_event(arena, "confirm", input),
            &.{ .events_table = "Events", .account_lookup_queue = "lookup", .native_queue = "native", .batch_size = 10, .completion_queue = "completion" },
            &backend,
        );
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
        try backend.expect_effects(.{ .event_reads = 1, .batch_requests = 1, .published = 1 });
        try std.testing.expectEqualStrings("completion", backend.outputs[0].queue);
        const rejected = try messages.decode(arena, backend.outputs[0].body);
        try std.testing.expectEqual(seat.FailureCode.invalid_request, try seat.local_failure(&rejected.body));
    }
}

const local_options: Options = .{
    .events_table = "Events",
    .batch_size = 20,
    .completion_queue = "completion",
    .account_lookup_queue = "lookup",
    .native_queue = "native",
    .scratch_allocator = std.testing.allocator,
};

const read_event =
    \\{"command":"get_event","event_id":"00000000-0000-0000-0000-000000000001"}
;

fn expect_local_entry(
    arena: Allocator,
    backend: *const test_support.Backend,
    published: usize,
    body: []const u8,
    id: usize,
) !void {
    const output = try messages.decode(arena, backend.outputs[published].body);
    try std.testing.expectEqual(id, output.operation_id);
    try std.testing.expectEqual(test_support.test_internal_ulid + id, output.internal_ulid);
    try std.testing.expectEqualStrings("tenant-a", output.tenant);
    try std.testing.expect(
        output.processor_grants == .null and output.result_queue == null,
    );
    const input = try messages.decode(arena, body);
    try std.testing.expectEqualStrings(
        try seat.encode_bounded(arena, input.body, 4096),
        try seat.encode_bounded(arena, output.context, 4096),
    );
    try std.testing.expectEqual(
        @as(i64, @intCast(1700000000000 + id)),
        backend.origins[published].?,
    );
}

fn mixed_delivery(arena: Allocator, records: []test_support.SqsRecord) !void {
    try test_support.batch_records(arena, .submission, records);
    const limit = records.len - 1;
    const check =
        \\{"command":"check_seats","event_id":"00000000-0000-0000-0000-000000000001"}
    ;
    const reserve =
        \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000001",
        \\"class":"a","quantity":1}
    ;
    const bodies = [_][]const u8{
        read_event, "{}",  "{\"command\":\"get_events\"}", storage_command,
        "{}",       check, read_event,                     reserve,
        "{}",       "{}",
    };
    for (records[0..limit], 0..) |*record, index| {
        const body = bodies[index % bodies.len];
        record.body = try test_support.submission_message(
            arena,
            if (index % 10 == 3) 1 else index + 11,
            body,
        );
    }
    records[8].body = "{";
    if (limit == 20) records[18].body = "{";
    records[limit].body = "{";
}

test "twenty local submissions continue after mixed, lost and malformed batch replies" {
    const Reply = enum { mixed, lost, malformed };
    for (std.enums.values(Reply)) |script| {
        var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer storage.deinit();
        const arena = storage.allocator();
        var backend: test_support.Backend = .{
            .allocator = arena,
            .event = try test_support.ready_event(arena),
            .send_failures = if (script == .mixed) (1 << 2) | (1 << 7) else 0,
            .uncertain_batches = @intFromBool(script == .lost),
            .malformed_batches = @intFromBool(script == .malformed),
        };
        var records: [20]test_support.SqsRecord = undefined;
        try test_support.batch_records(arena, .submission, &records);
        for (&records, 1..) |*record, id| {
            record.body = try test_support.submission_message(
                arena,
                id,
                if (id % 2 == 0) read_event else "{}",
            );
            record.attributes.SentTimestamp =
                try std.fmt.allocPrint(arena, "{d}", .{1700000000000 + id});
        }
        var observer = logging.TestObserver.init(arena);
        var options = local_options;
        options.logger = observer.logger();
        const delivery = try test_support.batch_event(arena, &records);
        const response = try handle_invocation(arena, delivery, &options, &backend);
        const failed = [_]test_support.SqsRecord{ records[2], records[7] };
        try test_support.expect_failures(
            arena,
            response,
            if (script == .mixed) &failed else records[0..10],
        );
        try std.testing.expectEqual(2, backend.effects.batch_requests);
        try std.testing.expectEqualSlices(usize, &.{ 10, 10 }, backend.batch_sizes[0..2]);
        try std.testing.expectEqual(
            if (script == .mixed) @as(usize, 18) else 20,
            backend.effects.published,
        );
        try std.testing.expectEqual(records.len, observer.records.items.len);
        var published: usize = 0;
        for (observer.records.items, records, 1..) |log, record, id| {
            var expected = logging.Context.init(.{}, component);
            expected.identify(id);
            try std.testing.expectEqualStrings(expected.record.operation_id.?, log.operation_id.?);
            try std.testing.expectEqualStrings(record.messageId, log.sqs_message_id.?);
            const individual = script == .mixed and (id == 3 or id == 8);
            if (individual or (script != .mixed and id <= 10)) {
                try std.testing.expectEqualStrings("retry", log.outcome);
                try std.testing.expectEqualStrings(
                    if (individual) "EntryFailed" else "UncertainPublication",
                    log.reason.?,
                );
                if (individual) continue;
            } else {
                try std.testing.expectEqualStrings(
                    if (id % 2 == 0) "dispatched" else "rejected",
                    log.outcome,
                );
            }
            try expect_local_entry(arena, &backend, published, record.body, id);
            published += 1;
        }
    }
}

test "ten and twenty mixed submissions flush before Query, creation, native and lookup work" {
    for ([_]usize{ 10, 20 }) |limit| {
        var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer storage.deinit();
        const arena = storage.allocator();
        var backend: test_support.Backend = .{
            .allocator = arena,
            .event = try test_support.ready_event(arena),
            .send_failures = (1 << 1) | (1 << 4),
        };
        var delivery: [21]test_support.SqsRecord = undefined;
        const records = delivery[0 .. limit + 1];
        try mixed_delivery(arena, records);
        var cache: events.ReadyCache = undefined;
        try cache.init(arena, events.ReadyCache.budget_bytes_max);
        defer cache.deinit();
        var options = local_options;
        options.ready_cache = &cache;
        options.batch_size = limit;
        var observer = logging.TestObserver.init(arena);
        options.logger = observer.logger();
        const input = try test_support.batch_event(arena, records);
        const response = try handle_invocation(arena, input, &options, &backend);
        try test_support.expect_failures(arena, response, &.{
            records[1], records[5], records[limit],
        });
        const passes = limit / 10;
        // The tenth record can share the next request with the eleventh and twelfth.
        const prefix = (passes - 1) * 4;
        try std.testing.expectEqual(passes, backend.effects.event_queries);
        try std.testing.expectEqual(prefix + 1, backend.batches_at_query);
        try std.testing.expectEqual(prefix + 2, backend.batches_at_last_read);
        try std.testing.expectEqual(1, cache.count);
        try std.testing.expectEqual(prefix + 5, backend.effects.batch_requests);
        const sizes = [_]usize{ 2, 1, 1, 1, 1 };
        const extended = [_]usize{ 2, 1, 1, 1, 3, 1, 1, 1, 1 };
        const expected: []const usize = if (limit == 10) &sizes else &extended;
        try std.testing.expectEqualSlices(usize, expected, backend.batch_sizes[0..expected.len]);
        try std.testing.expectEqual(passes * 2, backend.effects.send_attempts);
        try std.testing.expectEqual(passes * 8 - 2, backend.effects.published);
        try std.testing.expectEqual(passes, backend.effects.reports);
        try std.testing.expectEqualStrings("native", backend.outputs[4].queue);
        try std.testing.expectEqualStrings("completion", backend.outputs[1].queue);
        const listing = try messages.decode(arena, backend.outputs[1].body);
        try std.testing.expectEqualStrings(
            "get_events",
            listing.context.object.get("command").?.string,
        );
        try std.testing.expectEqual(
            0,
            listing.body.object.get("payload").?.object.get("events").?.array.items.len,
        );
        try std.testing.expectEqual(limit, observer.records.items.len);
        try std.testing.expectEqualStrings("event_terminal", observer.records.items[3].stage);
        if (limit == 20) {
            try std.testing.expectEqualStrings("lookup", backend.outputs[10].queue);
            try std.testing.expectEqualStrings("native", backend.outputs[12].queue);
            try std.testing.expectEqualStrings("event_terminal", observer.records.items[13].stage);
        }
    }
}

test "creation retries after a slow initial read consumes the native send margin" {
    const Clock = struct {
        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .real);
            const backend: *test_support.Backend = @ptrCast(@alignCast(userdata.?));
            const ms: i96 = if (backend.effects.event_reads > 0) 9000 else 8999;
            return .{ .nanoseconds = ms * std.time.ns_per_ms };
        }
    };
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    backend.event.state = .creating;
    var records: [3]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    records[0].body = try test_support.submission_message(arena, 3, "{}");
    records[1].body = try test_support.submission_message(arena, 1, storage_command);
    records[2].body = "{";
    var options = local_options;
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    options.deadline = .{
        .io = .{ .vtable = &vtable, .userdata = &backend },
        .timestamp_ms = 10_000,
    };
    const request = try test_support.batch_event(arena, &records);
    const response = try handle_invocation(arena, request, &options, &backend);
    try test_support.expect_failures(arena, response, records[1..]);
    try backend.expect_effects(.{ .batch_requests = 1, .published = 1, .event_reads = 1 });
}

test "one second remaining stops pending sends, Query, creation and deferred work" {
    const Clock = struct {
        permitted: usize,
        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .real);
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            if (self.permitted == 0) return .{ .nanoseconds = 9000 * std.time.ns_per_ms };
            self.permitted -= 1;
            return .{ .nanoseconds = 8999 * std.time.ns_per_ms };
        }
    };
    for ([_][]const u8{ "{\"command\":\"get_events\"}", storage_command }) |barrier| {
        for ([_]usize{ 2, 3 }) |permitted| {
            var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer storage.deinit();
            const arena = storage.allocator();
            var backend: test_support.Backend = .{
                .allocator = arena,
                .event = try test_support.ready_event(arena),
            };
            var records: [4]test_support.SqsRecord = undefined;
            try test_support.batch_records(arena, .submission, &records);
            records[0].body = try test_support.submission_message(arena, 4, "{}");
            records[1].body = try test_support.submission_message(arena, 1, barrier);
            records[2].body = "{";
            records[3].body = "{";
            var clock = Clock{ .permitted = permitted };
            var vtable = std.testing.io.vtable.*;
            vtable.now = Clock.now;
            var options = local_options;
            options.batch_size = 3;
            options.deadline = .{
                .io = .{ .vtable = &vtable, .userdata = &clock },
                .timestamp_ms = 10_000,
            };
            var observer = logging.TestObserver.init(arena);
            options.logger = observer.logger();
            const input = try test_support.batch_event(arena, &records);
            const response = try handle_invocation(arena, input, &options, &backend);
            const sent: usize = @intFromBool(permitted == 3);
            try test_support.expect_failures(arena, response, records[sent..]);
            try backend.expect_effects(.{ .batch_requests = sent, .published = sent });
            try std.testing.expectEqual(3, observer.records.items.len);
            for (observer.records.items[sent..]) |record| {
                try std.testing.expectEqualStrings("BatchDeadline", record.reason.?);
            }
        }
    }
}

test "a slow paginated listing preserves prefix outcomes and leaves its result and tail pending" {
    const Clock = struct {
        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .real);
            const backend: *test_support.Backend = @ptrCast(@alignCast(userdata.?));
            const ms: i96 = if (backend.effects.event_queries >= 2) 9000 else 8999;
            return .{ .nanoseconds = ms * std.time.ns_per_ms };
        }
    };
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
        .query_pages = &.{ .{ .next_id = 1 }, .{ .start_id = 1 } },
        .send_failures = 1,
    };
    var records: [4]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    records[0].body = try test_support.submission_message(arena, 1, "{}");
    records[1].body = try test_support.submission_message(arena, 2, read_event);
    records[2].body = try test_support.submission_message(arena, 3, "{\"command\":\"get_events\"}");
    records[3].body = "{";
    var options = local_options;
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    options.deadline = .{
        .io = .{ .vtable = &vtable, .userdata = &backend },
        .timestamp_ms = 10_000,
    };
    const input = try test_support.batch_event(arena, &records);
    const response = try handle_invocation(arena, input, &options, &backend);
    try test_support.expect_failures(arena, response, &.{ records[0], records[2], records[3] });
    try backend.expect_effects(.{
        .event_reads = 1,
        .event_queries = 2,
        .batch_requests = 1,
        .published = 1,
    });
    try std.testing.expectEqual(1, backend.batches_at_query);
    try std.testing.expectEqual(2, backend.batch_sizes[0]);
}

test "a local message above the destination limit retries alone and preserves both neighbors" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    var records: [3]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    for (&records, 1..) |*record, index| {
        record.body = try test_support.submission_message(
            arena,
            index,
            if (index == 2) read_event else "{}",
        );
    }
    var options = local_options;
    options.completion_message_limit = 300;
    const input = try test_support.batch_event(arena, &records);
    const response = try handle_invocation(arena, input, &options, &backend);
    try test_support.expect_failures(arena, response, records[1..2]);
    try std.testing.expectEqual(1, backend.effects.batch_requests);
    try std.testing.expectEqual(2, backend.effects.published);
    for (backend.outputs[0..2], [_]u128{ 1, 3 }) |output, id| {
        const decoded = try messages.decode(arena, output.body);
        try std.testing.expectEqual(id, decoded.operation_id);
        try std.testing.expectEqual(.invalid_request, try seat.local_failure(&decoded.body));
    }
}

test "local publication handles allocation failure before reads and after a prefix send" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    var records: [3]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    records[0].body = try test_support.submission_message(arena, 1, read_event);
    records[1].body = try test_support.submission_message(arena, 2, "{\"command\":\"get_events\"}");
    records[2].body = try test_support.submission_message(arena, 3, "{}");
    const input = try test_support.batch_event(arena, &records);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        handle_invocation(failing.allocator(), input, &local_options, &backend),
    );
    try backend.expect_effects(.{});
    var options = local_options;
    options.query_allocator = failing.allocator();
    backend.query_pages = &.{.{ .items = &.{backend.event} }};
    const response = try handle_invocation(arena, input, &options, &backend);
    try test_support.expect_failures(arena, response, records[1..2]);
    try std.testing.expectEqual(2, backend.effects.batch_requests);
    try std.testing.expectEqual(2, backend.effects.published);
}

test "seat submission acknowledges a batch with 21 records" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    var records: [21]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    const input = try test_support.batch_event(arena, &records);
    const response = try handle_invocation(arena, input, &.{
        .events_table = "Events",
        .batch_size = records.len,
        .completion_queue = "completion",
        .account_lookup_queue = "lookup",
        .native_queue = "native",
    }, &backend);
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try backend.expect_effects(.{
        .event_reads = records.len,
        .send_attempts = records.len,
        .published = records.len,
    });
}

test "seat submission reports all ten retryable records in order" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
        .send_failures = 0b11_1111_1111,
    };
    var records: [10]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    const input = try test_support.batch_event(arena, &records);
    const response = try handle_invocation(arena, input, &.{ .events_table = "Events", .batch_size = 10, .completion_queue = "completion", .account_lookup_queue = "lookup", .native_queue = "native" }, &backend);
    try test_support.expect_failures(arena, response, &records);
    try backend.expect_effects(.{ .event_reads = 10, .send_attempts = 10 });
}

test "seat batch retries deadline-stopped and deferred records in delivery order" {
    const Clock = struct {
        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .real);
            const calls: *u32 = @ptrCast(@alignCast(userdata.?));
            defer calls.* += 1;
            const timestamp_ms: i96 = if (calls.* < 6) 8999 else 9000;
            return .{ .nanoseconds = timestamp_ms * std.time.ns_per_ms };
        }
    };
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
        .send_failures = 1 << 1,
    };
    var records: [4]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    records[0].attributes = .{
        .SentTimestamp = "1700000000000",
        .ApproximateFirstReceiveTimestamp = "1700000000037",
    };
    records[1].attributes.SentTimestamp = "1700000000010";
    var observer = logging.TestObserver.init(arena);
    var clock_calls: u32 = 0;
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    const response = try handle_invocation(arena, try test_support.batch_event(arena, &records), &.{
        .events_table = "Events",
        .batch_size = 3,
        .completion_queue = "completion",
        .account_lookup_queue = "lookup",
        .native_queue = "native",
        .logger = observer.logger(),
        .deadline = .{
            .io = .{ .vtable = &vtable, .userdata = &clock_calls },
            .timestamp_ms = 10_000,
        },
    }, &backend);
    try test_support.expect_failures(arena, response, records[1..]);
    try backend.expect_effects(.{ .event_reads = 2, .send_attempts = 2, .published = 1 });
    try std.testing.expectEqual(7, clock_calls);

    const logs = observer.records.items;
    try std.testing.expectEqual(3, logs.len);
    for (logs, records[0..3]) |log, record| {
        try std.testing.expectEqualStrings("lambda-test", log.lambda_request_id.?);
        try std.testing.expectEqualStrings(record.messageId, log.sqs_message_id.?);
    }
    try std.testing.expectEqual(1700000000000, logs[0].sqs_sent_ms.?);
    try std.testing.expectEqual(1700000000037, logs[0].sqs_first_received_ms.?);
    try std.testing.expectEqual(1700000000010, logs[1].sqs_sent_ms.?);
    try std.testing.expectEqual(null, logs[1].sqs_first_received_ms);
    try std.testing.expectEqual(null, logs[2].sqs_sent_ms);
    try std.testing.expectEqual(null, logs[2].sqs_first_received_ms);
}

test "seat submission defers a delivery beyond the configured batch size" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    var records: [23]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    records[2].body = "invalid deferred envelope";
    var observer = logging.TestObserver.init(arena);
    const response = try handle_invocation(arena, try test_support.batch_event(arena, &records), &.{
        .batch_size = 2,
        .events_table = "Events",
        .completion_queue = "completion",
        .account_lookup_queue = "lookup",
        .native_queue = "native",
        .logger = observer.logger(),
    }, &backend);
    try test_support.expect_failures(arena, response, records[2..]);
    try backend.expect_effects(.{ .event_reads = 2, .send_attempts = 2, .published = 2 });
    try std.testing.expectEqual(2, observer.records.items.len);
}

test "seat submission rejects malformed SQS deliveries before effects" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    var records: [3]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    const options: Options = .{
        .batch_size = 2,
        .events_table = "Events",
        .completion_queue = "completion",
        .account_lookup_queue = "lookup",
        .native_queue = "native",
    };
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
    records[2].attributes.SentTimestamp = "malformed";
    try std.testing.expectError(
        error.InvalidCharacter,
        handle_invocation(arena, try test_support.batch_event(arena, &records), &options, &backend),
    );
    try backend.expect_effects(.{});
}

test "seat batch response encoding failure returns an invocation error after record effects" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: test_support.Backend = .{
        .allocator = arena,
        .event = try test_support.ready_event(arena),
    };
    var records: [2]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    const input = try test_support.batch_event(arena, &records);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var observer = logging.TestObserver.init(arena);
    try std.testing.expectError(error.WriteFailed, handle_invocation(arena, input, &.{
        .events_table = "Events",
        .batch_size = 10,
        .completion_queue = "completion",
        .account_lookup_queue = "lookup",
        .native_queue = "native",
        .response_allocator = failing.allocator(),
        .logger = observer.logger(),
    }, &backend));
    try backend.expect_effects(.{ .event_reads = 2, .send_attempts = 2, .published = 2 });
    try std.testing.expectEqual(3, observer.records.items.len);
    const invocation = observer.records.items[2];
    try std.testing.expectEqualStrings("response_encode", invocation.stage);
    try std.testing.expectEqualStrings("retry", invocation.outcome);
    try std.testing.expectEqual(null, invocation.sqs_message_id);
}

test "runtime integration: seat submission reuses ready metadata across warm invocations" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    var fixture: test_support.RuntimeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const script = try fixture.warm_events(.submission);
    try run_runtime_test(&fixture, &script);
    try fixture.expect_warm();
    try fixture.backend.expect_effects(.{ .event_reads = 1, .send_attempts = 3, .published = 3 });
}

test "runtime integration: seat submission retries a failed lookup publication then acknowledges" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    var fixture: test_support.RuntimeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.backend.allocator;
    const lookup = try test_support.submission_message(arena, 2,
        \\{"command":"check_seats","event_id":"00000000-0000-0000-0000-000000000001"}
    );
    const payload = try test_support.sqs_event(arena, "lookup", lookup);
    const script: [2]test_support.RuntimeEvent = .{
        .{ .request_id = "seat-effect-failed", .payload = payload },
        .{ .request_id = "seat-effect-retry", .payload = payload },
    };
    fixture.backend.fail_next_send = error.SendFailed;
    try run_runtime_test(&fixture, &script);
    try fixture.expect_batch_failures(0, &.{.{ .messageId = "lookup", .body = lookup }});
    try fixture.expect_batch_failures(1, &.{});
    try fixture.backend.expect_effects(.{ .event_reads = 1, .send_attempts = 2, .published = 1 });
    const output = fixture.backend.outputs[0];
    try std.testing.expectEqualStrings("lookup", output.queue);
    const message = try messages.decode(arena, output.body);
    try std.testing.expectEqual(2, message.operation_id);
    try std.testing.expectEqual(test_support.test_internal_ulid + 2, message.internal_ulid);
    try std.testing.expectEqualStrings("completion", message.result_queue.?);
}

test "runtime integration: seat submission continues a batch and retries only failed sends" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    var fixture: test_support.RuntimeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.backend.allocator;
    var records: [10]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    records[3].body = "{";
    records[5].body = try test_support.submission_message(arena, 6, "{\"command\":\"unknown\"}");
    const failed = [_]test_support.SqsRecord{ records[1], records[7] };
    const script: [2]test_support.RuntimeEvent = .{
        .{ .request_id = "submission-batch", .payload = try test_support.batch_event(arena, &records) },
        .{ .request_id = "submission-retry", .payload = try test_support.batch_event(arena, &failed) },
    };
    fixture.backend.send_failures = (1 << 1) | (1 << 6);
    try run_runtime_test(&fixture, &script);
    try fixture.expect_batch_failures(0, &failed);
    try fixture.expect_batch_failures(1, &.{});
    try fixture.backend.expect_effects(.{
        .event_reads = 1,
        .batch_requests = 1,
        .send_attempts = 10,
        .published = 9,
        .report_attempts = 1,
        .reports = 1,
    });
    try std.testing.expectEqual(1, fixture.cache.count);
    const operation_ids = [_]u128{ 1, 3, 5, 6, 7, 9, 10, 2, 8 };
    for (fixture.backend.outputs[0..operation_ids.len], operation_ids) |output, id| {
        const published = try messages.decode(arena, output.body);
        try std.testing.expectEqual(id, published.operation_id);
        try std.testing.expectEqualStrings(if (id == 6) "completion" else "native", output.queue);
    }
    const outcomes = [_][]const u8{
        "dispatched", "retry",      "dispatched", "acknowledged_invalid", "dispatched",
        "rejected",   "dispatched", "retry",      "dispatched",           "dispatched",
    };
    try std.testing.expectEqual(12, fixture.observer.records.items.len);
    for (fixture.observer.records.items[0..10], &records, outcomes) |trace, record, outcome| {
        try std.testing.expectEqualStrings(record.messageId, trace.sqs_message_id.?);
        try std.testing.expectEqualStrings(outcome, trace.outcome);
    }
    const diagnostic = try std.json.parseFromSliceLeaky(std.json.Value, arena, fixture.backend.diagnostics[0], .{});
    try std.testing.expectEqualStrings("message-3", diagnostic.object.get("sqs_id").?.string);
}

test "runtime integration: seat submission reports malformed SQS input and recovers" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    var fixture: test_support.RuntimeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const script = try fixture.recovery_events(.submission);
    try run_runtime_test(&fixture, &script);
    try fixture.expect_recovery();
    try fixture.backend.expect_effects(.{ .event_reads = 1, .send_attempts = 1, .published = 1 });
}

test "runtime integration: seat submission isolates pooled send errors and origin timestamps" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    try expect_sqs_publish_recovery(.truncated_body);
    try expect_sqs_publish_recovery(.stale_write);
}

const PublishFault = enum { truncated_body, stale_write };

fn expect_sqs_publish_recovery(fault: PublishFault) !void {
    const io = std.testing.io;
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    var peer = try io.concurrent(serve_sqs_publish, .{ &listener, io, fault });
    defer peer.cancel(io) catch {};

    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var environment = std.process.Environ.Map.init(arena);
    defer environment.deinit();
    var resources: Runtime = undefined;
    var vtable = io.vtable.*;
    try init_aws_test_runtime(&resources, arena, &environment, listener.socket.address, null);
    defer resources.config.deinit();
    if (fault == .stale_write) {
        StaleWrite.socket = null;
        StaleWrite.failures = 0;
        vtable.operate = StaleWrite.operate;
        vtable.netClose = StaleWrite.close;
        resources.config.http_client.inner.io = .{ .vtable = &vtable, .userdata = io.userdata };
    }
    defer resources.events.deinit();
    sqs_queue.Sender.init(&resources.sender, arena, &resources.config);
    defer resources.sender.deinit();
    try resources.ready_cache.init(arena, events.ReadyCache.budget_bytes_max);
    defer resources.ready_cache.deinit();
    try resources.ready_cache.put(&try test_support.ready_event(arena));

    const message = try test_support.submission_message(arena, 2,
        \\{"command":"check_seats","event_id":"00000000-0000-0000-0000-000000000001"}
    );
    const records: [3]test_support.SqsRecord = .{
        .{ .messageId = "service", .body = message, .attributes = .{ .SentTimestamp = "1700000000000" } },
        .{ .messageId = "transport", .body = message },
        .{ .messageId = "recovery", .body = message, .attributes = .{ .SentTimestamp = "1700000002000" } },
    };
    const event = try test_support.batch_event(arena, &records);
    var observer = logging.TestObserver.init(arena);
    var logger = observer.logger();
    logger.request_id = "publish-batch";
    var metrics: logging.metrics.TestObserver = .{ .arena = arena };
    logger.metrics = metrics.sink();
    const response = try handle_invocation(arena, event, &.{
        .logger = logger,
        .events_table = resources.events.table_name,
        .native_queue = "https://sqs.example.invalid/native",
        .account_lookup_queue = "https://sqs.example.invalid/lookup",
        .batch_size = 10,
        .completion_queue = "https://sqs.example.invalid/completions",
        .ready_cache = &resources.ready_cache,
        .scratch_allocator = std.testing.allocator,
    }, &resources);
    try test_support.expect_failures(arena, response, records[0..2]);
    try std.testing.expectEqual(null, resources.sender.client.options.transport_failure_observer);
    try std.testing.expectEqual(3, metrics.records.items.len);
    for (metrics.records.items, [_][]const u8{ "retry", "retry", "dispatched" }) |metric, outcome| {
        try std.testing.expectEqualStrings(outcome, metric.get("Outcome").?.string);
        try std.testing.expectEqual(1, metric.get("Records").?.integer);
    }
    try peer.await(io);
    try expect_publish_records(observer.records.items, fault);
    if (fault == .stale_write) try std.testing.expectEqual(1, StaleWrite.failures);
    const logs = try std.json.Stringify.valueAlloc(arena, observer.records.items, .{});
    for ([_][]const u8{
        "sqs.example.invalid", "tenant-a", "private service message", "private-body",
        "private-header",      "fixture",  "Authorization",
    }) |private| {
        try std.testing.expect(std.mem.indexOf(u8, logs, private) == null);
    }
}

fn expect_publish_records(records: []const logging.Record, fault: PublishFault) !void {
    try std.testing.expectEqual(6, records.len);
    const ids = [_][]const u8{ "service", "service", "transport", "transport", "transport", "recovery" };
    for (records, ids) |record, id| {
        try std.testing.expectEqualStrings(component, record.component);
        try std.testing.expectEqualStrings("native_publish", record.stage);
        try std.testing.expectEqualStrings("check_seats", record.command.?);
        const expected_id = "00000000-0000-0000-0000-000000000002";
        try std.testing.expectEqualStrings(expected_id, record.operation_id.?);
        try std.testing.expectEqualStrings(id, record.sqs_message_id.?);
        try std.testing.expectEqualStrings("publish-batch", record.lambda_request_id.?);
    }
    for ([_]usize{ 0, 2 }) |index| {
        try std.testing.expectEqual(.ERROR, records[index].level);
        try std.testing.expectEqualStrings("service_error", records[index].outcome);
        try std.testing.expectEqualStrings("SQS.SendMessage", records[index].service_operation.?);
    }
    for ([_]usize{ 1, 4 }) |index| {
        try std.testing.expectEqualStrings("retry", records[index].outcome);
        try std.testing.expectEqual(null, records[index].service_operation);
        try std.testing.expectEqualStrings("AWSFailure", records[index].reason.?);
        try std.testing.expectEqual(null, records[index].transport_error);
    }
    try std.testing.expectEqualStrings("InvalidMessageContents", records[0].service_code.?);
    try std.testing.expectEqual(@as(?u16, 400), records[0].service_http_status);
    try std.testing.expectEqual(null, records[0].transport_error);
    const detail = &records[2];
    try std.testing.expectEqualStrings("RequestFailed", detail.transport_error.?);
    try std.testing.expectEqual(1, detail.transport_effective_max_attempts.?);
    try std.testing.expect(detail.transport_connection_idle_ms != null);
    try std.testing.expectEqual(null, records[0].sdk_invocation_id);
    try expect_transport_outcome(detail, &records[3]);
    switch (fault) {
        .truncated_body => {
            try std.testing.expectEqual(null, detail.transport_connection_marked_closing);
            try std.testing.expectEqualStrings("receive_body", detail.transport_phase.?);
            try std.testing.expectEqualStrings("HttpChunkTruncated", detail.transport_cause.?);
            try std.testing.expectEqual(@as(?u16, 200), detail.service_http_status);
            try std.testing.expectEqualStrings("sqs-attempt", detail.service_request_id.?);
        },
        .stale_write => {
            try std.testing.expectEqual(true, detail.transport_connection_marked_closing);
            try std.testing.expectEqualStrings("send", detail.transport_phase.?);
            try std.testing.expectEqualStrings("ConnectionResetByPeer", detail.transport_cause.?);
            try std.testing.expectEqual(null, detail.service_http_status);
        },
    }
    try std.testing.expectEqual(@as(?u32, 1), detail.transport_attempt);
    try std.testing.expect(detail.transport_elapsed_ms.? >= 0);
    try std.testing.expectEqual(@as(?bool, true), detail.transport_connection_reused);
    try std.testing.expectEqualStrings("dispatched", records[5].outcome);
}

fn expect_transport_outcome(attempt: *const logging.Record, final: *const logging.Record) !void {
    try std.testing.expectEqualStrings(attempt.sdk_invocation_id.?, final.sdk_invocation_id.?);
    try std.testing.expectEqualStrings(attempt.service_operation.?, final.service_operation.?);
    try std.testing.expectEqualStrings("transport_outcome", final.outcome);
    try std.testing.expectEqualStrings("transport_error", final.transport_result.?);
    try std.testing.expectEqual(1, final.transport_attempts.?);
    try std.testing.expectEqual(1, final.transport_failures.?);
    try std.testing.expectEqual(null, final.transport_phase);
}

const StaleWrite = struct {
    threadlocal var socket: ?std.Io.net.Socket.Handle = null;
    threadlocal var failures: u32 = 0;

    fn operate(userdata: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        if (op == .net_read and failures == 0) socket = op.net_read.socket_handle;
        if (op == .net_write and op.net_write.socket_handle == socket) {
            failures += 1;
            return .{ .net_write = error.ConnectionResetByPeer };
        }
        return std.testing.io.vtable.operate(userdata, op);
    }

    fn close(userdata: ?*anyopaque, sockets: []const std.Io.net.Socket) void {
        for (sockets) |closed| {
            if (closed.handle == socket) socket = null;
        }
        std.testing.io.vtable.netClose(userdata, sockets);
    }
};

fn serve_sqs_publish(listener: *std.Io.net.Server, io: std.Io, fault: PublishFault) !void {
    for (0..2) |index| {
        const connection = try listener.accept(io);
        defer connection.close(io);
        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var reader = connection.reader(io, &input);
        var writer = connection.writer(io, &output);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var body_buffer: [4096]u8 = undefined;
        const origin = if (index == 0) "1700000000000" else "1700000002000";
        var request = try receive_sqs_publish(&server, &body_buffer, origin);
        if (index == 0) {
            // Leave the first connection eligible for reuse by the next record.
            try request.respond(
                \\{"__type":"InvalidMessageContents","message":"private service message"}
            , .{ .status = .bad_request, .keep_alive = true });
            if (fault == .stale_write) continue;
            _ = try receive_sqs_publish(&server, &body_buffer, null);
            try writer.interface.writeAll(
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n" ++
                    "X-Amzn-RequestId: sqs-attempt\r\nX-Test: private-header\r\n" ++
                    "Connection: close\r\n\r\n20\r\nprivate-body",
            );
            try writer.interface.flush();
        } else {
            try request.respond("{\"MessageId\":\"published\"}", .{ .keep_alive = false });
        }
    }
}

fn receive_sqs_publish(
    server: *std.http.Server,
    buffer: *[4096]u8,
    origin: ?[]const u8,
) !std.http.Server.Request {
    var request = try server.receiveHead();
    const body = try read_aws_test_body(&request, "AmazonSQS.SendMessage", buffer);
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "https://sqs.example.invalid/lookup",
        parsed.value.object.get("QueueUrl").?.string,
    );
    const attrs = parsed.value.object.get("MessageAttributes");
    if (origin) |expected| {
        const attribute = attrs.?.object.get(seat_metrics.origin_attribute).?;
        try std.testing.expectEqualStrings(expected, attribute.object.get("StringValue").?.string);
    } else {
        try std.testing.expectEqual(null, attrs);
    }
    return request;
}

const read_aws_test_body = test_support.read_aws_test_body;

const storage_command =
    \\{"command":"create_event","classes":{"a":10,"b":5},"timeout_seconds":30,
    \\"description":"Matinée","sale_starts_at":0,"sale_ends_at":4500000000}
;

const StorageStep = enum {
    warm,
    lose_initial_read,
    absent,
    counter,
    allocate,
    insert,
    lose_insert,
    conflict,
    readback,
    terminal_readback,
    lose_readback,
    publish,

    fn target(step: StorageStep) []const u8 {
        return switch (step) {
            .insert, .lose_insert, .conflict => "DynamoDB_20120810.PutItem",
            .allocate => "DynamoDB_20120810.UpdateItem",
            .publish => "AmazonSQS.SendMessage",
            else => "DynamoDB_20120810.GetItem",
        };
    }

    fn summary_stage(last: StorageStep) []const u8 {
        return switch (last) {
            .lose_initial_read, .lose_readback => "event_read",
            .terminal_readback => "event_terminal",
            .publish => "native_publish",
            else => unreachable,
        };
    }

    // Reject unexpected calls before they can block on an exhausted peer.
    fn before_send(data: ?*anyopaque, request: *const aws.http.Request) void {
        const script: *StorageScript = @ptrCast(@alignCast(data.?));
        const pending = script.pending;
        std.debug.assert(pending.len > 0);
        const name = request.headers.get("X-Amz-Target") orelse "";
        std.testing.expectEqualStrings(pending[0].target(), name) catch
            @panic("Unexpected AWS request during Event creation");
        script.attempts += 1;
        if (pending[0] == script.case.gap_before) {
            if (script.case.close_idle and script.attempts == 2) {
                script.closed.waitTimeout(std.testing.io, .{
                    .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
                }) catch @panic("Peer did not close during idle");
            }
            test_support.IdleClock.advance(script.case.idle_ms);
        }
        script.pending = pending[1..];
    }
};

test "runtime integration: seat submission retries only the failed warm Event read" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    try expect_event_storage(&.{ .warm, .lose_initial_read }, &.{ .accepts = 1 });
}

const before_insert = [_]StorageStep{ .warm, .absent, .counter, .allocate };

test "runtime integration: seat submission dispatches saved identities after a lost insert" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const steps = before_insert ++ .{ .lose_insert, .readback, .publish };
    try expect_event_storage(&steps, &.{ .accepts = 3 });
    // A young socket can still lose the response after the peer commits the write.
    try expect_event_storage(&steps, &.{ .limit_ms = 60_000, .accepts = 3 });
}

test "runtime integration: seat submission separates a lost insert from a failed readback" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const steps = before_insert ++ .{ .lose_insert, .lose_readback };
    try expect_event_storage(&steps, &.{ .accepts = 2 });
}

test "runtime integration: seat submission dispatches only the conditional insertion winner" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const winner = before_insert ++ .{ .conflict, .readback, .publish };
    const terminal = before_insert ++ .{ .conflict, .terminal_readback };
    try expect_event_storage(&winner, &.{ .accepts = 2 });
    try expect_event_storage(&terminal, &.{ .accepts = 1 });
}

test "runtime integration: seat submission omits transport details for a clean insert" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const steps = before_insert ++ .{ .insert, .publish };
    try expect_event_storage(&steps, &.{ .accepts = 2 });
}

test "runtime integration: fresh connections preserve single-attempt Event creation" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const steps = before_insert ++ .{ .insert, .publish };
    try expect_event_storage(&steps, &.{ .limit_ms = 0, .accepts = steps.len });
}

test "runtime integration: seat submission distinguishes stale reuse from idle retirement" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const reads = [_]StorageStep{ .warm, .terminal_readback };
    const processor_limit = sqs_queue.aws_options(1).max_connection_idle_ms;
    for ([_]u64{ 59_999, 60_000, 60_001, 195_797 }) |gap| {
        for ([_]?u64{ null, 0, processor_limit }) |limit| {
            const reuse = if (limit) |ms| gap < ms else true;
            for ([_]bool{ false, true }) |close| {
                try expect_event_storage(&reads, &.{
                    .limit_ms = limit,
                    .idle_ms = gap,
                    .close_idle = close,
                    .redeliver = close and reuse,
                    .accepts = if (close or !reuse) 2 else 1,
                });
            }
        }
    }
}

test "runtime integration: seat submission expires a counter release before Event insertion" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const clean = before_insert ++ .{ .insert, .publish };
    try expect_event_storage(&clean, &.{
        .limit_ms = 60_000,
        .idle_ms = 60_000,
        .gap_before = .insert,
        .accepts = 3,
    });
    const lost = before_insert ++ .{ .lose_insert, .readback, .publish };
    for ([_]u64{ 59_999, 60_000 }) |gap| {
        try expect_event_storage(&lost, &.{
            .limit_ms = 60_000,
            .idle_ms = gap,
            .gap_before = .lose_insert,
            .accepts = if (gap == 59_999) 3 else 4,
        });
    }
}

test "runtime integration: seat submission redelivers a complete read after missing headers" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const reads = [_]StorageStep{ .warm, .lose_initial_read, .terminal_readback };
    for ([_]u64{ 59_999, 60_000 }) |gap| {
        try expect_event_storage(&reads, &.{
            .limit_ms = 60_000,
            .idle_ms = gap,
            .gap_before = .lose_initial_read,
            .redeliver = true,
            .accepts = if (gap == 59_999) 2 else 3,
        });
    }
}

test "runtime integration: seat submission preserves failure order after a slow Event read" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    try expect_event_storage(&.{ .warm, .lose_initial_read }, &.{
        .gap_before = .lose_initial_read,
        .idle_ms = 59_999,
        .limit_ms = 60_000,
        .accepts = 1,
        .stall_ms = 1_250,
    });
}

const StorageScript = struct {
    pending: []const StorageStep,
    case: *const StorageCase,
    closed: std.Io.Event = .unset,
    attempts: usize = 0,
};

const StorageCase = struct {
    gap_before: StorageStep = .terminal_readback,
    limit_ms: ?u64 = null,
    idle_ms: u64 = 0,
    accepts: usize,
    close_idle: bool = false,
    redeliver: bool = false,
    stall_ms: u32 = 0,

    fn reusable(self: *const StorageCase) bool {
        return if (self.limit_ms) |ms| self.idle_ms < ms else true;
    }
};

// Run both records through the production adapters. The first Event is already terminal,
// so it warms the pool without allocating a ledger or dispatching any work.
fn expect_event_storage(steps: []const StorageStep, case: *const StorageCase) !void {
    const io = std.testing.io;
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var peer_started = false;
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer if (!peer_started) listener.deinit(io);
    var queue = try loopback.listen(io, .{ .mode = .stream });
    defer if (!peer_started) queue.deinit(io);
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var environment = std.process.Environ.Map.init(arena);
    defer environment.deinit();
    var vtable: std.Io.VTable = undefined;
    var resources: Runtime = undefined;
    const endpoint = try std.fmt.allocPrint(arena, "http://{f}", .{queue.socket.address});
    try environment.put("AWS_ENDPOINT_URL_SQS", endpoint);
    try init_aws_test_runtime(
        &resources,
        arena,
        &environment,
        listener.socket.address,
        case.limit_ms,
    );
    defer resources.config.deinit();
    defer resources.events.deinit();
    try environment.put("LEDGER_COUNTER_TABLE_NAME", "Counters");
    try resources.counter.init(arena, &resources.config, &environment);
    defer resources.counter.deinit();
    resources.previous_account_id = 0;
    sqs_queue.Sender.init(&resources.sender, arena, &resources.config);
    defer resources.sender.deinit();

    resources.config.http_client.io = test_support.IdleClock.install(&vtable);
    var script = StorageScript{ .pending = steps, .case = case };
    resources.config.http_client.interceptors = &.{
        resources.response_id.hooks[0],
        .{ .user_data = @ptrCast(&script), .pre_send = StorageStep.before_send },
    };
    const ids = try arena.alloc([36]u8, steps.len);
    var accepts: usize = 0;
    var peer = try io.concurrent(serve_event_storage, .{
        &listener, &queue, steps, ids, &accepts, &script.closed, case,
    });
    peer_started = true;

    var observer = logging.TestObserver.init(arena);
    const batch_result = run_storage_batch(arena, &resources, &script, &observer);
    // Prefer the peer's original error over a resulting batch or script mismatch.
    if (std.meta.isError(batch_result) or script.pending.len != 0) {
        peer.cancel(io) catch |err| {
            if (err != error.Canceled) return err;
        };
    } else {
        try peer.await(io);
    }
    try batch_result;
    try std.testing.expectEqual(0, script.pending.len);
    const missing = case.redeliver and case.close_idle;
    const attempts = steps.len + @as(usize, @intFromBool(missing));
    try std.testing.expectEqual(attempts, script.attempts);
    try std.testing.expectEqual(case.accepts, accepts);
    if (case.redeliver) {
        return expect_failed_delivery(observer.records.items[0..4], ids, case);
    }
    if (case.stall_ms > 0) {
        const logs = observer.records.items;
        try std.testing.expectEqual(5, logs.len);
        try expect_failed_delivery(logs[0..4], ids, case);
        try std.testing.expectEqualStrings("deferred", logs[4].sqs_message_id.?);
        try std.testing.expectEqualStrings("batch_deadline", logs[4].stage);
        try std.testing.expectEqualStrings("BatchDeadline", logs[4].reason.?);
        return;
    }
    try std.testing.expectEqual(steps.len == 2, resources.previous_account_id == 0);
    try std.testing.expectEqual(null, resources.events.client.options.transport_failure_observer);
    try expect_storage_records(arena, steps, ids, observer.records.items, case);
}

fn run_storage_batch(
    arena: Allocator,
    resources: *Runtime,
    script: *StorageScript,
    observer: *logging.TestObserver,
) !void {
    const io = std.testing.io;
    const case = script.case;
    const steps = script.pending;
    const records = [_]test_support.SqsRecord{
        .{
            .messageId = "warm",
            .body = try test_support.submission_message(arena, 1, storage_command),
        },
        .{
            .messageId = "create",
            .body = try test_support.submission_message(arena, 2, storage_command),
        },
    };
    var logger = observer.logger();
    logger.request_id = "storage-batch";
    var options: Options = .{
        .logger = logger,
        .events_table = resources.events.table_name,
        .native_queue = "https://sqs.example.invalid/native",
        .account_lookup_queue = "https://sqs.example.invalid/lookup",
        .completion_queue = "https://sqs.example.invalid/completions",
        .batch_size = 10,
        .scratch_allocator = std.testing.allocator,
    };
    const with_tail = records ++ .{test_support.SqsRecord{
        .messageId = "deferred",
        .body = records[1].body,
    }};
    const batch = if (case.stall_ms > 0) &with_tail else records[0..];
    const input = try test_support.batch_event(arena, batch);
    if (case.stall_ms > 0) {
        const now = std.Io.Clock.real.now(io).toMilliseconds();
        options.deadline = .{ .io = io, .timestamp_ms = @intCast(now + 2_000) };
    }
    const started = std.Io.Clock.awake.now(io);
    const response = try handle_invocation(arena, input, &options, resources);
    if (case.stall_ms > 0) {
        const elapsed = started.durationTo(std.Io.Clock.awake.now(io));
        try std.testing.expect(elapsed.toMilliseconds() >= case.stall_ms);
        try test_support.expect_failures(arena, response, batch[1..]);
    } else if (case.redeliver) {
        try test_support.expect_failures(arena, response, records[1..]);
        try std.testing.expectEqual(@as(usize, @intFromBool(!case.close_idle)), script.pending.len);
        script.pending = steps[steps.len - 1 ..];
        options.logger.request_id = "storage-redelivery";
        const replay = try test_support.batch_event(arena, records[1..]);
        const result = try handle_invocation(arena, replay, &options, resources);
        try test_support.expect_failures(arena, result, &.{});
        try std.testing.expectEqual(5, observer.records.items.len);
        const summary = observer.records.items[4];
        try std.testing.expectEqualStrings("storage-redelivery", summary.lambda_request_id.?);
        try std.testing.expectEqualStrings("create", summary.sqs_message_id.?);
        try std.testing.expectEqualStrings("dispatched", summary.outcome);
        try std.testing.expectEqual(null, summary.transport_error);
        try std.testing.expectEqual(null, summary.sdk_invocation_id);
        try std.testing.expectEqualStrings("event_terminal", summary.stage);
        const first = observer.records.items[1];
        try std.testing.expectEqualStrings(first.operation_id.?, summary.operation_id.?);
    } else {
        const last = steps[steps.len - 1];
        const retry = last == .lose_initial_read or last == .lose_readback;
        try test_support.expect_failures(arena, response, if (retry) records[1..] else &.{});
    }
}

fn expect_failed_delivery(
    records: []const logging.Record,
    ids: []const [36]u8,
    case: *const StorageCase,
) !void {
    try std.testing.expectEqual(4, records.len);
    for (records[1..]) |record| {
        try std.testing.expectEqualStrings("storage-batch", record.lambda_request_id.?);
        try std.testing.expectEqualStrings("create", record.sqs_message_id.?);
        try std.testing.expectEqualStrings(records[1].operation_id.?, record.operation_id.?);
    }
    const attempt = &records[1];
    try std.testing.expectEqualStrings("DynamoDB.GetItem", attempt.service_operation.?);
    try std.testing.expectEqual(case.reusable(), attempt.transport_connection_reused.?);
    if (case.close_idle) {
        try std.testing.expectEqual(case.idle_ms, attempt.transport_connection_idle_ms.?);
    } else {
        try std.testing.expectEqualStrings(&ids[1], attempt.sdk_invocation_id.?);
        try std.testing.expectEqualStrings("receive_headers", attempt.transport_phase.?);
    }
    try std.testing.expectEqual(1, attempt.transport_effective_max_attempts.?);
    try std.testing.expectEqual(1, attempt.transport_attempt.?);
    try expect_transport_outcome(attempt, &records[2]);
    try std.testing.expectEqualStrings("retry", records[3].outcome);
    try std.testing.expectEqualStrings("AWSFailure", records[3].reason.?);
}

fn expect_storage_records(
    arena: Allocator,
    steps: []const StorageStep,
    ids: []const [36]u8,
    records: []const logging.Record,
    case: *const StorageCase,
) !void {
    const logs = try std.json.Stringify.valueAlloc(arena, records, .{});
    for ([_][]const u8{
        "tenant-a",
        "Matinée",
        "private message",
        "private-header",
        "fixture",
        "Authorization",
        "sqs.example.invalid",
        "capacity_account_id",
    }) |private| try std.testing.expect(std.mem.indexOf(u8, logs, private) == null);

    try std.testing.expect(records.len >= 2);
    for (records, 0..) |record, index| {
        try std.testing.expectEqualStrings(component, record.component);
        try std.testing.expectEqualStrings("create_event", record.command.?);
        try std.testing.expectEqualStrings("storage-batch", record.lambda_request_id.?);
        const message_id = if (index == 0) "warm" else "create";
        try std.testing.expectEqualStrings(message_id, record.sqs_message_id.?);
        const uuid = try seat.uuid_text(arena, if (index == 0) 1 else 2);
        try std.testing.expectEqualStrings(uuid, record.operation_id.?);
    }
    try std.testing.expectEqualStrings("event_terminal", records[0].stage);
    try std.testing.expectEqualStrings("dispatched", records[0].outcome);
    var details = records[1 .. records.len - 1];
    for (steps, ids) |step, *id| switch (step) {
        .lose_initial_read, .lose_insert, .lose_readback => {
            try std.testing.expect(details.len >= 2);
            const reused = step != .lose_readback and (step != case.gap_before or case.reusable());
            try expect_storage_disconnect(step, id, &details[0], &details[1], reused);
            details = details[2..];
        },
        .conflict => {
            try std.testing.expectEqual(1, details.len);
            const detail = &details[0];
            try std.testing.expectEqual(.INFO, detail.level);
            try std.testing.expectEqualStrings("service_error", detail.outcome);
            try std.testing.expectEqualStrings("event_insert", detail.stage);
            const name = detail.service_operation orelse return error.MissingServiceOperation;
            try std.testing.expectEqualStrings("DynamoDB.PutItem", name);
            const code = "ConditionalCheckFailedException";
            try std.testing.expectEqualStrings(code, detail.service_code.?);
            try std.testing.expectEqual(400, detail.service_http_status.?);
            try std.testing.expectEqualStrings("conflict-id", detail.service_request_id orelse "");
            try std.testing.expectEqual(null, detail.transport_error);
            try std.testing.expectEqual(null, detail.sdk_invocation_id);
            details = details[1..];
        },
        else => {},
    };
    try std.testing.expectEqual(0, details.len);
    const summary = &records[records.len - 1];
    const last = steps[steps.len - 1];
    const retry = last == .lose_initial_read or last == .lose_readback;
    try std.testing.expectEqualStrings(if (retry) "retry" else "dispatched", summary.outcome);
    try std.testing.expectEqualStrings(last.summary_stage(), summary.stage);
    if (retry) try std.testing.expectEqualStrings("AWSFailure", summary.reason.?);
    if (last == .terminal_readback) {
        try std.testing.expectEqualStrings("EventAlreadyTerminal", summary.reason.?);
    }
    try std.testing.expectEqual(null, summary.service_operation);
    try std.testing.expectEqual(null, summary.sdk_invocation_id);
    try std.testing.expectEqual(null, summary.transport_error);
}

fn expect_storage_disconnect(
    step: StorageStep,
    id: *const [36]u8,
    attempt: *const logging.Record,
    final: *const logging.Record,
    reused: bool,
) !void {
    const insert = step == .lose_insert;
    for ([_]*const logging.Record{ attempt, final }) |record| {
        try std.testing.expectEqual(.ERROR, record.level);
        const stage = if (insert) "event_insert" else "event_read";
        try std.testing.expectEqualStrings(stage, record.stage);
        const name = if (insert) "DynamoDB.PutItem" else "DynamoDB.GetItem";
        try std.testing.expectEqualStrings(name, record.service_operation orelse "");
        try std.testing.expectEqualStrings(id, record.sdk_invocation_id orelse "");
        try std.testing.expectEqualStrings("RequestFailed", record.transport_error.?);
        try std.testing.expectEqual(null, record.service_request_id);
        try std.testing.expectEqual(null, record.service_http_status);
    }
    try std.testing.expectEqualStrings("service_error", attempt.outcome);
    try std.testing.expectEqualStrings("receive_headers", attempt.transport_phase.?);
    try std.testing.expectEqualStrings("HttpConnectionClosing", attempt.transport_cause.?);
    try std.testing.expectEqual(1, attempt.transport_attempt.?);
    try std.testing.expectEqual(1, attempt.transport_effective_max_attempts.?);
    try std.testing.expect(attempt.transport_elapsed_ms.? >= 0);
    try std.testing.expectEqual(reused, attempt.transport_connection_reused.?);
    // Only the warm read follows an observed release. The counter uses the same pool.
    const idle_known = attempt.transport_connection_idle_ms != null;
    try std.testing.expectEqual(step == .lose_initial_read, idle_known);
    try std.testing.expectEqual(null, attempt.transport_connection_marked_closing);
    try expect_transport_outcome(attempt, final);
}

// Consume the full request before disconnecting. A lost PutItem response leaves the
// accepted item available on the next connection, just as it would be on redelivery.
fn serve_event_storage(
    listener: *std.Io.net.Server,
    queue: *std.Io.net.Server,
    steps: []const StorageStep,
    ids: [][36]u8,
    accepts: *usize,
    closed: *std.Io.Event,
    case: *const StorageCase,
) !void {
    const io = std.testing.io;
    // A failed PutItem check can trigger a readback. Stop accepting connections
    // when the peer exits so the client cannot wait on an unattended listener.
    defer listener.deinit(io);
    defer queue.deinit(io);
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var saved = try test_support.ready_event(arena);
    var index: usize = 0;
    while (index < steps.len) {
        const origin = if (steps[index] == .publish) queue else listener;
        const connection = try origin.accept(io);
        accepts.* += 1;
        const accepted_at = index;
        const silent = case.close_idle and index == 0;
        defer if (silent) closed.set(io);
        defer connection.close(io);
        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var reader = connection.reader(io, &input);
        var writer = connection.writer(io, &output);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        for (steps[index..]) |step| {
            var request = server.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => if (index == accepted_at) return err else break,
                else => return err,
            };
            var headers = request.iterateHeaders();
            const id = while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "amz-sdk-invocation-id")) {
                    break header.value;
                }
            } else return error.MissingInvocationId;
            try std.testing.expectEqual(36, id.len);
            for (ids[0..index]) |*prior| try std.testing.expect(!std.mem.eql(u8, prior, id));
            ids[index] = id[0..36].*;
            index += 1;
            var buffer: [4096]u8 = undefined;
            const body = try read_aws_test_body(&request, step.target(), &buffer);
            if (step == .lose_initial_read and case.stall_ms > 0) {
                try io.sleep(.fromMilliseconds(case.stall_ms), .awake);
            }
            const reply = try storage_response(arena, step, body, &saved) orelse break;
            try request.respond(reply, .{
                .status = if (step == .conflict) .bad_request else .ok,
                .extra_headers = if (step == .conflict) &.{
                    .{ .name = "X-Amzn-RequestId", .value = "conflict-id" },
                    .{ .name = "X-Test", .value = "private-header" },
                } else &.{},
                .keep_alive = index < steps.len,
            });
            if (silent) break;
            if (index < steps.len and steps[index] == .publish) break;
        }
    }
}

fn storage_response(
    arena: Allocator,
    step: StorageStep,
    body: []const u8,
    saved: *seat.Event,
) !?[]const u8 {
    switch (step) {
        .counter => return
        \\{"Item":{"counter_id":{"S":"global"},"high_water":{"N":"1000"}}}
        ,
        .allocate => return
        \\{"Attributes":{"counter_id":{"S":"global"},"high_water":{"N":"1001"}}}
        ,
        .insert, .lose_insert, .conflict => {
            const put = try aws.json.parseJsonObject(dynamodb.PutItemInput, body, arena);
            try std.testing.expectEqualStrings("Events", put.table_name);
            try std.testing.expectEqualStrings(events.create_condition, put.condition_expression.?);
            const candidate = try events.decode_item(arena, put.item);
            try std.testing.expectEqual(.creating, candidate.state);
            try std.testing.expectEqual(2, candidate.event_id);
            try std.testing.expectEqualStrings("tenant-a", candidate.tenant);
            if (step == .conflict) {
                // A competing creator won with different ledger and account identities.
                saved.event_id = 2;
                saved.ledger = 1002;
                saved.state = .creating;
                try std.testing.expect(saved.capacity_account_id != candidate.capacity_account_id);
                return
                \\{"__type":"ConditionalCheckFailedException","message":"private message"}
                ;
            }
            saved.* = candidate;
            return if (step == .lose_insert) null else "{}";
        },
        .publish => {
            const send = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            const queue = send.object.get("QueueUrl").?.string;
            try std.testing.expectEqualStrings("https://sqs.example.invalid/native", queue);
            const message = try messages.decode(arena, send.object.get("MessageBody").?.string);
            try std.testing.expectEqual(saved.event_id, message.operation_id);
            const expected = try seat.encode_native_body(arena, &.{
                .event = saved,
                .command = &try seat.decode_command(arena, storage_command),
                .attempt_id = 0,
            });
            const actual = try std.json.Stringify.valueAlloc(arena, message.body, .{});
            try std.testing.expectEqualStrings(expected, actual);
            return "{\"MessageId\":\"published\"}";
        },
        .warm, .absent, .lose_initial_read, .readback, .terminal_readback, .lose_readback => {
            const get = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
            try std.testing.expectEqualStrings("Events", get.object.get("TableName").?.string);
            try std.testing.expect(get.object.get("ConsistentRead").?.bool);
            const key = get.object.get("Key").?.object;
            const tenant = key.get("tenant").?.object.get("S").?.string;
            try std.testing.expectEqualStrings("tenant-a", tenant);
            const id = try seat.canonical_uuid(key.get("event_id").?.object.get("S").?.string);
            try std.testing.expectEqual(if (step == .warm) @as(u128, 1) else 2, id);
            if (step == .absent) return "{}";
            if (step == .lose_initial_read or step == .lose_readback) return null;
            if (step == .terminal_readback) {
                saved.event_id = id;
                saved.state = .ready;
            }
            try std.testing.expectEqual(saved.event_id, id);
            const item = try aws.json.jsonStringify(try events.encode_item(arena, saved), arena);
            return try std.fmt.allocPrint(arena, "{{\"Item\":{s}}}", .{item});
        },
    }
}

test "runtime integration: seat submission queries DynamoDB with the tenant and cursor" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const io = std.testing.io;
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);

    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var first = try test_support.ready_event(arena);
    first.event_id = 1;
    var second = first;
    second.event_id = 2;
    second.ledger += 1;
    const second_json = try aws.json.jsonStringify(try events.encode_item(arena, &second), arena);
    const replies = [_]EventsQueryReply{
        .{ .body = try events_query_page_with_cursor(arena, &first) },
        .{ .body = try std.fmt.allocPrint(arena, "{{\"Items\":[{s}]}}", .{second_json}), .cursor = 1 },
    };
    var peer = try io.concurrent(serve_events_query, .{ &listener, io, &replies });
    defer peer.cancel(io) catch {};

    var environment = std.process.Environ.Map.init(arena);
    defer environment.deinit();
    var resources: Runtime = undefined;
    try init_aws_test_runtime(&resources, arena, &environment, listener.socket.address, null);
    defer resources.config.deinit();
    defer resources.events.deinit();
    var trace = logging.Context.init(.{}, component);
    var effects: RuntimeEffects = .{ .resources = &resources, .trace = &trace };
    const listed = try events.list_events(arena, std.testing.allocator, "Events", first.tenant, &effects);
    try peer.await(io);
    try std.testing.expectEqual(2, listed.len);
    try std.testing.expectEqual(second.event_id, listed[0].event_id);
    try std.testing.expectEqual(first.event_id, listed[1].event_id);
    effects.deadline = .{ .io = resources.io, .timestamp_ms = 1 };
    try std.testing.expectError(error.EventQueryDeadline, events.list_events(arena, std.testing.allocator, "Events", first.tenant, &effects));
}

test "runtime integration: seat submission logs Query failures and retries the SQS delivery" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const io = std.testing.io;
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);

    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var first = try test_support.ready_event(arena);
    first.event_id = 1;
    const replies = [_]EventsQueryReply{
        .{ .body = try events_query_page_with_cursor(arena, &first) },
        .{
            .body = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n" ++
                "X-Amzn-RequestId: query-attempt\r\nConnection: close\r\n\r\n5\r\nabc",
            .cursor = 1,
            .raw_http = true,
        },
        .{
            .body = "{\"__type\":\"ResourceNotFoundException\",\"message\":\"fixture\"}",
            .status = .bad_request,
        },
    };
    var peer = try io.concurrent(serve_events_query, .{ &listener, io, &replies });
    defer peer.cancel(io) catch {};

    var environment = std.process.Environ.Map.init(arena);
    defer environment.deinit();
    var resources: Runtime = undefined;
    try init_aws_test_runtime(&resources, arena, &environment, listener.socket.address, null);
    defer resources.config.deinit();
    defer resources.events.deinit();
    sqs_queue.Sender.init(&resources.sender, arena, &resources.config);
    defer resources.sender.deinit();
    // Fail before sending if a partial result ever reaches the Completion queue.
    const guard: aws.http.Interceptor = .{ .pre_send = struct {
        fn check(_: ?*anyopaque, request: *const aws.http.Request) void {
            const target = request.headers.get("X-Amz-Target") orelse "";
            std.testing.expectEqualStrings("DynamoDB_20120810.Query", target) catch
                @panic("Unexpected AWS request during failed Event listing");
        }
    }.check };
    resources.config.http_client.interceptors = &.{ resources.response_id.hooks[0], guard };

    var observer = logging.TestObserver.init(arena);
    const detail = try expect_events_query_retry(arena, &resources, &observer, 1, "transport");
    try std.testing.expectEqualStrings("DynamoDB.Query", detail.service_operation.?);
    try std.testing.expectEqualStrings("RequestFailed", detail.transport_error.?);
    try std.testing.expectEqualStrings("receive_body", detail.transport_phase.?);
    try std.testing.expectEqualStrings("HttpChunkTruncated", detail.transport_cause.?);
    try std.testing.expectEqual(@as(?u32, 1), detail.transport_attempt);
    try std.testing.expect(detail.transport_elapsed_ms.? >= 0);
    try std.testing.expectEqual(@as(?bool, false), detail.transport_connection_reused);
    try std.testing.expectEqual(@as(?u16, 200), detail.service_http_status);
    try std.testing.expectEqualStrings("query-attempt", detail.service_request_id.?);
    try std.testing.expectEqual(null, detail.service_code);

    const modeled = try expect_events_query_retry(arena, &resources, &observer, 2, "service");
    try std.testing.expectEqualStrings("ResourceNotFoundException", modeled.service_code.?);
    try std.testing.expectEqual(@as(?u16, 400), modeled.service_http_status);
    try std.testing.expectEqual(null, modeled.service_request_id);
    try std.testing.expectEqual(null, modeled.transport_error);
    try std.testing.expectEqual(null, modeled.transport_attempt);
    try std.testing.expectEqual(null, resources.events.client.options.transport_failure_observer);
    try peer.await(io);
}

fn expect_events_query_retry(
    arena: Allocator,
    resources: *Runtime,
    observer: *logging.TestObserver,
    operation_id: u128,
    message_id: []const u8,
) !logging.Record {
    const message = try test_support.submission_message(arena, operation_id, "{\"command\":\"get_events\"}");
    const event = try test_support.sqs_event(arena, message_id, message);
    var logger = observer.logger();
    logger.request_id = try std.fmt.allocPrint(arena, "lambda-{s}", .{message_id});
    const before = observer.records.items.len;
    const response = try handle_invocation(arena, event, &.{
        .logger = logger,
        .events_table = resources.events.table_name,
        .batch_size = 10,
        .completion_queue = "https://sqs.example.invalid/completions",
        .account_lookup_queue = "https://sqs.example.invalid/lookup",
    }, resources);
    const expected = try std.fmt.allocPrint(
        arena,
        "{{\"batchItemFailures\":[{{\"itemIdentifier\":\"{s}\"}}]}}",
        .{message_id},
    );
    try std.testing.expectEqualStrings(expected, response);

    const records = observer.records.items[before..];
    try std.testing.expect(records.len >= 2);
    const summary = records[records.len - 1];
    const transport = records[0].transport_phase != null;
    try std.testing.expectEqual(if (transport) @as(usize, 3) else 2, records.len);
    if (transport) try expect_transport_outcome(&records[0], &records[1]);
    var correlation = logging.Context.init(logger, component);
    correlation.identify(operation_id);
    for (records) |record| {
        try std.testing.expectEqual(.ERROR, record.level);
        try std.testing.expectEqualStrings(component, record.component);
        try std.testing.expectEqualStrings("events_query", record.stage);
        try std.testing.expectEqualStrings("get_events", record.command.?);
        try std.testing.expectEqualStrings(logger.request_id.?, record.lambda_request_id.?);
        try std.testing.expectEqualStrings(message_id, record.sqs_message_id.?);
        try std.testing.expectEqualStrings(correlation.record.operation_id.?, record.operation_id.?);
    }
    try std.testing.expectEqualStrings("service_error", records[0].outcome);
    try std.testing.expectEqualStrings("retry", summary.outcome);
    try std.testing.expectEqualStrings("AWSFailure", summary.reason.?);
    try std.testing.expectEqual(null, summary.transport_phase);
    return records[0];
}

fn init_aws_test_runtime(
    resources: *Runtime,
    arena: Allocator,
    environment: *std.process.Environ.Map,
    address: std.Io.net.IpAddress,
    max_connection_idle_ms: ?u64,
) !void {
    try environment.put("AWS_ACCESS_KEY_ID", "fixture");
    try environment.put("AWS_SECRET_ACCESS_KEY", "fixture");
    try environment.put("AWS_EC2_METADATA_DISABLED", "true");
    try environment.put("AWS_CONFIG_FILE", "/dev/null");
    try environment.put("AWS_SHARED_CREDENTIALS_FILE", "/dev/null");
    try environment.put("EVENTS_TABLE_NAME", "Events");
    const endpoint = try std.fmt.allocPrint(arena, "http://{f}", .{address});
    try environment.put("AWS_ENDPOINT_URL_DYNAMODB", endpoint);
    if (environment.get("AWS_ENDPOINT_URL_SQS") == null) {
        try environment.put("AWS_ENDPOINT_URL_SQS", endpoint);
    }
    resources.io = std.testing.io;
    resources.config = try aws.Config.load(arena, resources.io, environment, .{
        .region = "ca-central-1",
        .max_attempts = 1,
        .max_connection_idle_ms = max_connection_idle_ms,
    });
    errdefer resources.config.deinit();
    try resources.init_events(arena, environment);
}

fn events_query_page_with_cursor(arena: Allocator, event: *const seat.Event) ![]const u8 {
    const key = try events.read_request(arena, "Events", &.{
        .tenant = event.tenant,
        .event_id = event.event_id,
    });
    const key_json = try aws.json.jsonStringify(key.key, arena);
    const item_json = try aws.json.jsonStringify(try events.encode_item(arena, event), arena);
    return std.fmt.allocPrint(arena, "{{\"Items\":[{s}],\"LastEvaluatedKey\":{s}}}", .{ item_json, key_json });
}

const EventsQueryReply = struct {
    body: []const u8,
    cursor: ?u128 = null,
    status: std.http.Status = .ok,
    raw_http: bool = false,
};

fn serve_events_query(
    listener: *std.Io.net.Server,
    io: std.Io,
    replies: []const EventsQueryReply,
) !void {
    for (replies) |reply| {
        const connection = try listener.accept(io);
        defer connection.close(io);
        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var reader = connection.reader(io, &input);
        var writer = connection.writer(io, &output);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        var body_buffer: [4096]u8 = undefined;
        const body = try read_aws_test_body(&request, "DynamoDB_20120810.Query", &body_buffer);
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            body,
            .{},
        );
        defer parsed.deinit();
        const object = parsed.value.object;
        try std.testing.expectEqualStrings("Events", object.get("TableName").?.string);
        try std.testing.expectEqualStrings("#tenant = :tenant", object.get("KeyConditionExpression").?.string);
        try std.testing.expect(object.get("ConsistentRead").?.bool);
        const tenant = object.get("ExpressionAttributeValues").?.object.get(":tenant").?;
        try std.testing.expectEqualStrings("tenant-a", tenant.object.get("S").?.string);
        const start = object.get("ExclusiveStartKey");
        if (reply.cursor) |cursor| {
            const id = start.?.object.get("event_id").?.object.get("S").?.string;
            try std.testing.expectEqual(cursor, try seat.canonical_uuid(id));
        } else {
            try std.testing.expectEqual(null, start);
        }
        if (reply.raw_http) {
            try writer.interface.writeAll(reply.body);
            try writer.interface.flush();
        } else {
            try request.respond(reply.body, .{
                .status = reply.status,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "Content-Type", .value = "application/x-amz-json-1.0" }},
            });
        }
    }
}

test "runtime integration: local batches retry a lost pooled reply and recover on redelivery" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const io = std.testing.io;
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    var peer = try io.concurrent(serve_local_batches, .{ &listener, io });
    defer peer.cancel(io) catch {};
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var environment = std.process.Environ.Map.init(arena);
    defer environment.deinit();
    var resources: Runtime = undefined;
    try init_aws_test_runtime(&resources, arena, &environment, listener.socket.address, null);
    defer resources.config.deinit();
    defer resources.events.deinit();
    resources.sender.init(std.testing.allocator, &resources.config);
    defer resources.sender.deinit();
    var records: [2]test_support.SqsRecord = undefined;
    try test_support.batch_records(arena, .submission, &records);
    for (&records, 1..) |*record, id| {
        record.body = try test_support.submission_message(arena, id, "{}");
        record.attributes.SentTimestamp =
            try std.fmt.allocPrint(arena, "{d}", .{1700000000000 + id});
    }
    var observer = logging.TestObserver.init(arena);
    var options = local_options;
    options.logger = observer.logger();
    options.completion_queue = batch_queue;
    const event = try test_support.batch_event(arena, &records);
    for (0..3) |index| {
        const response = try handle_invocation(arena, event, &options, &resources);
        try test_support.expect_failures(arena, response, if (index == 1) &records else &.{});
    }
    try peer.await(io);
    var summaries: usize = 0;
    var requests: usize = 0;
    for (observer.records.items) |record| {
        if (record.sqs_batch) |batch| {
            if (requests == 1) try std.testing.expectEqualStrings("uncertain", record.outcome);
            try std.testing.expectEqual(2, batch.submitted);
            try std.testing.expectEqual(@as(usize, if (requests == 1) 0 else 2), batch.accepted);
            requests += 1;
        }
        if (record.sqs_message_id != null) {
            try std.testing.expectEqualStrings(
                if (summaries / 2 == 1) "retry" else "rejected",
                record.outcome,
            );
            summaries += 1;
        }
    }
    try std.testing.expectEqual(3, requests);
    try std.testing.expectEqual(6, summaries);
}

fn serve_local_batches(listener: *std.Io.net.Server, io: std.Io) !void {
    const reply =
        \\{"Successful":[
        \\{"Id":"1","MessageId":"b","MD5OfMessageBody":"0123456789abcdef0123456789abcdef"},
        \\{"Id":"0","MessageId":"a","MD5OfMessageBody":"0123456789abcdef0123456789abcdef"}]}
    ;
    for ([_]usize{ 2, 1 }) |calls| {
        const connection = try listener.accept(io);
        defer connection.close(io);
        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var reader = connection.reader(io, &input);
        var writer = connection.writer(io, &output);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        for (0..calls) |call| {
            var request = try server.receiveHead();
            var buffer: [4096]u8 = undefined;
            const body = try read_aws_test_body(&request, "AmazonSQS.SendMessageBatch", &buffer);
            const parsed = try std.json.parseFromSlice(
                std.json.Value,
                std.testing.allocator,
                body,
                .{},
            );
            defer parsed.deinit();
            try std.testing.expectEqualStrings(
                batch_queue,
                parsed.value.object.get("QueueUrl").?.string,
            );
            const entries = parsed.value.object.get("Entries").?.array.items;
            try std.testing.expectEqual(2, entries.len);
            var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer storage.deinit();
            for (entries, 1..) |entry, id| {
                const message = try messages.decode(
                    storage.allocator(),
                    entry.object.get("MessageBody").?.string,
                );
                try std.testing.expectEqual(id, message.operation_id);
                try std.testing.expectEqual(
                    .invalid_request,
                    try seat.local_failure(&message.body),
                );
                const attrs = entry.object.get("MessageAttributes").?;
                const origin = attrs.object.get(seat_metrics.origin_attribute).?;
                try std.testing.expectEqualStrings(
                    if (id == 1) "1700000000001" else "1700000000002",
                    origin.object.get("StringValue").?.string,
                );
            }
            if (call == 1) break;
            try request.respond(reply, .{ .keep_alive = calls == 2 });
        }
    }
}

const batch_queue = "https://sqs.example.invalid/lookup";
const batch_bodies = [_][]const u8{ "{\"message\":\"café\\\"\"}", "{\"i\":2}" };
const BatchReply = enum {
    singleton,
    shuffled,
    mixed,
    failed,
    malformed_digest,
    oversized,
    malformed,
    invalid_optional,
    contradictory,
    missing,
    unknown,
    undecodable,
    service,
    timeout,
    lost,
};

test "runtime integration: SQS batch publication validates the wire and reports one outcome" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const io = std.testing.io;
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    var peer = try io.concurrent(serve_batch, .{ &listener, io });
    defer peer.cancel(io) catch {};
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var environment = std.process.Environ.Map.init(arena);
    defer environment.deinit();
    var resources: Runtime = undefined;
    try init_aws_test_runtime(&resources, arena, &environment, listener.socket.address, null);
    defer resources.config.deinit();
    defer resources.events.deinit();
    resources.sender.init(std.testing.allocator, &resources.config);
    defer resources.sender.deinit();
    var batch: sqs_queue.Batch = undefined;
    try batch.init(std.testing.allocator, 2);
    defer batch.deinit();
    var observer = logging.TestObserver.init(arena);
    var vtable = io.vtable.*;
    vtable.operate = BatchTimeout.operate;
    resources.config.http_client.inner.io = .{ .vtable = &vtable, .userdata = io.userdata };
    for (std.enums.values(BatchReply), 0..) |reply, index| {
        const count: usize = if (reply == .singleton) 1 else 2;
        for (batch_bodies[0..count], 0..) |body, position| {
            const entry = (try batch.reserve(&.{
                .queue_url = batch_queue,
                .source = 12 + position,
                .sent_ms = @intCast(1700000000000 + position),
            })).reserved;
            const framed = try messages.frame(entry.buffer, body, &.{
                .operation_id = 1,
                .tenant = "a",
                .context = .null,
            });
            try std.testing.expectEqual(.added, try entry.commit(framed.len));
        }
        const bytes = batch.payload_bytes;
        BatchTimeout.inject = reply == .timeout;
        var result: sqs_queue.Batch.Result = undefined;
        resources.sender.send_batch(&batch, observer.logger(), &result);
        try std.testing.expectEqual(0, batch.count);
        try std.testing.expectEqual(index + 1, observer.records.items.len);
        try expect_batch_reply(reply, &result, &observer.records.items[index], bytes);
    }
    try peer.await(io);
}

fn expect_batch_reply(
    reply: BatchReply,
    result: *const sqs_queue.Batch.Result,
    record: *const logging.Record,
    bytes: usize,
) !void {
    const count: usize = if (reply == .singleton) 1 else 2;
    try std.testing.expectEqualStrings("SQS.SendMessageBatch", record.service_operation.?);
    const summary = record.sqs_batch.?;
    try std.testing.expectEqual(count, result.count);
    try std.testing.expectEqual(count, summary.submitted);
    try std.testing.expectEqual(1, summary.requests);
    try std.testing.expectEqual(bytes, summary.payload_bytes);
    try std.testing.expectEqual(result.accepted, summary.accepted);
    try std.testing.expect(summary.elapsed_ms >= 0);
    for (result.entries[0..count], 12..) |entry, source| {
        try std.testing.expectEqual(source, entry.source);
    }
    switch (reply) {
        .singleton, .shuffled => try std.testing.expectEqual(count, result.accepted),
        .mixed => {
            try std.testing.expectEqual(1, result.accepted);
            try std.testing.expect(result.entries[1].accepted);
            try std.testing.expect(result.entries[0].sender_fault.?);
            const code = result.entries[0].code().?;
            try std.testing.expectEqualStrings("InvalidMessageContents", code);
            try std.testing.expectEqualStrings(code, summary.failures[0].code.?);
            try std.testing.expectEqual(1, summary.failures.len);
            try std.testing.expect(summary.failures[0].sender_fault);
        },
        .failed => {
            try std.testing.expectEqual(null, result.uncertainty);
            try std.testing.expectEqual(0, result.accepted);
            try std.testing.expectEqual(2, summary.failures.len);
            try std.testing.expectEqual(null, summary.failures[1].code);
            try std.testing.expect(!result.entries[1].sender_fault.?);
        },
        .service => {
            try std.testing.expectEqual(.service, result.uncertainty.?);
            try std.testing.expectEqual(400, record.service_http_status.?);
        },
        .malformed,
        .malformed_digest,
        .oversized,
        .invalid_optional,
        .contradictory,
        .missing,
        .unknown,
        .undecodable,
        => {
            try std.testing.expectEqual(.protocol, result.uncertainty.?);
        },
        .timeout, .lost => try std.testing.expectEqual(.transport, result.uncertainty.?),
    }
    if (result.uncertainty != null) {
        try std.testing.expectEqual(0, result.accepted);
        for (result.entries[0..count]) |entry| try std.testing.expect(!entry.accepted);
    }
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, record.*, .{});
    defer std.testing.allocator.free(json);
    for ([_][]const u8{ "private", "café", batch_queue }) |sensitive| {
        try std.testing.expect(std.mem.indexOf(u8, json, sensitive) == null);
    }
}

// Deliver the POST to the peer and fail the response read deterministically.
const BatchTimeout = struct {
    threadlocal var inject: bool = false;

    fn operate(
        userdata: ?*anyopaque,
        op: std.Io.Operation,
    ) std.Io.Cancelable!std.Io.Operation.Result {
        if (inject and op == .net_read) {
            inject = false;
            return .{ .net_read = error.ConnectionTimedOut };
        }
        return std.testing.io.vtable.operate(userdata, op);
    }
};

fn serve_batch(listener: *std.Io.net.Server, io: std.Io) !void {
    const first =
        \\{"Id":"0","MessageId":"one","MD5OfMessageBody":"0123456789abcdef0123456789abcdef"}
    ;
    const second =
        \\{"Id":"1","MessageId":"two","MD5OfMessageBody":"0123456789ABCDEF0123456789ABCDEF"}
    ;
    const failed =
        \\{"Id":"0","Code":"InvalidMessageContents","SenderFault":true,"Message":"private"}
    ;
    for (std.enums.values(BatchReply)) |reply| {
        const connection = try listener.accept(io);
        defer connection.close(io);
        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var reader = connection.reader(io, &input);
        var writer = connection.writer(io, &output);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        try expect_batch_request(&request, if (reply == .singleton) 1 else 2);
        const response = switch (reply) {
            .singleton => "{\"Successful\":[" ++ first ++ "]}",
            .malformed_digest =>
            \\{"Successful":[{"Id":"1","MessageId":"two","MD5OfMessageBody":"digest"}],
            \\"Failed":[{"Id":"0","Code":"Failure","SenderFault":false}]}
            ,
            .oversized => "{\"Successful\":[" ++ first ++ "," ++ second ++ "]}" ++
                @as([64 * 1024]u8, @splat(' ')),
            .shuffled => "{\"Successful\":[" ++ second ++ "," ++ first ++ "]}",
            .mixed => "{\"Failed\":[" ++ failed ++ "],\"Successful\":[" ++ second ++ "]}",
            .failed => "{\"Failed\":[" ++ failed ++
                ",{\"Id\":\"1\",\"Code\":\"private message\",\"SenderFault\":false}]}",
            .malformed => "{\"Successful\":[" ++ first ++
                "],\"Failed\":[{\"Id\":\"1\",\"Code\":\"MissingFault\"}]}",
            .invalid_optional => "{\"Successful\":[" ++ first ++
                "],\"Failed\":[{\"Id\":\"1\",\"Code\":\"Bad\",\"SenderFault\":true," ++
                "\"Message\":123}]}",
            .contradictory => "{\"Successful\":[" ++ first ++ "],\"Failed\":[" ++ failed ++ "]}",
            .missing => "{\"Successful\":[" ++ first ++ "]}",
            .unknown => "{\"Successful\":[" ++ first ++
                "],\"Failed\":[{\"Id\":\"2\",\"Code\":\"Bad\",\"SenderFault\":true}]}",
            .undecodable => "private text",
            .service =>
            \\{"__type":"InvalidMessageContents","message":"private text"}
            ,
            .lost, .timeout => continue,
        };
        try request.respond(response, .{
            .status = if (reply == .service) .bad_request else .ok,
            .keep_alive = false,
        });
    }
}

fn expect_batch_request(request: *std.http.Server.Request, count: usize) !void {
    var buffer: [4096]u8 = undefined;
    const body = try read_aws_test_body(request, "AmazonSQS.SendMessageBatch", &buffer);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const queue = parsed.value.object.get("QueueUrl").?.string;
    try std.testing.expectEqualStrings(batch_queue, queue);
    const entries = parsed.value.object.get("Entries").?.array.items;
    try std.testing.expectEqual(count, entries.len);
    for (entries, 0..) |entry, i| {
        try std.testing.expectEqualStrings("01"[i..][0..1], entry.object.get("Id").?.string);
        const message = entry.object.get("MessageBody").?.string;
        const header =
            \\{"operation_id":"00000000-0000-0000-0000-000000000001","tenant":"a",
        ++
            \\"context":null,"processor_grants":null,"body":
        ;
        try std.testing.expectStringStartsWith(message, header);
        try std.testing.expectEqualStrings(batch_bodies[i], message[header.len .. message.len - 1]);
        try std.testing.expectEqual('}', message[message.len - 1]);
        const attributes = entry.object.get("MessageAttributes").?;
        const attribute = attributes.object.get(seat_metrics.origin_attribute).?;
        const expected = if (i == 0) "1700000000000" else "1700000000001";
        try std.testing.expectEqualStrings(expected, attribute.object.get("StringValue").?.string);
        try std.testing.expectEqualStrings("String", attribute.object.get("DataType").?.string);
    }
}
