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
    logger: logging.Logger = .{},
    events_table: []const u8,
    completion_queue: []const u8,
    native_queue: []const u8 = "",
    response_allocator: ?Allocator = null,
    ready_cache: ?*events.ReadyCache = null,
    query_allocator: ?Allocator = null,
    deadline_ms: u64 = 0,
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
        .events_table = resources.events.table_name,
        .completion_queue = resources.completion_queue,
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
    options.query_allocator = context.gpa;
    options.deadline_ms = context.request.deadline_ms;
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
    config: aws.Config,
    events: events.Persistence,
    sender: sqs_queue.Sender,
    completion_queue: []const u8,
    native_queue: []const u8,
    counter: ledger_counter.Counter,
    io: std.Io,
    previous_account_id: u128,
    ready_cache: events.ReadyCache,

    fn init(self: *Runtime, process_init: std.process.Init) !void {
        self.io = process_init.io;
        self.previous_account_id = 0;
        self.native_queue = try sqs_queue.configured_queue_url(
            process_init.environ_map,
            "TigerBeetleQueue",
        );
        self.completion_queue = try sqs_queue.configured_queue_url(
            process_init.environ_map,
            "SeatReservationCompletionQueue",
        );
        self.config = try aws.Config.load(
            process_init.gpa,
            process_init.io,
            process_init.environ_map,
            .{ .max_attempts = 1 },
        );
        errdefer self.config.deinit();
        try self.events.init(process_init.gpa, &self.config, process_init.environ_map);
        errdefer self.events.deinit();
        try self.counter.init(process_init.gpa, &self.config, process_init.environ_map);
        errdefer self.counter.deinit();
        try self.ready_cache.init(process_init.gpa, events.ReadyCache.budget_bytes_max);
        sqs_queue.Sender.init(&self.sender, process_init.gpa, &self.config);
    }

    fn deinit(self: *Runtime) void {
        self.ready_cache.deinit();
        self.sender.deinit();
        self.counter.deinit();
        self.events.deinit();
        self.config.deinit();
    }
};

const RuntimeEffects = struct {
    resources: *Runtime,
    trace: *logging.Context,
    origin: ?sqs_queue.Attribute = null,
    deadline_ms: u64,

    const QueryObserver = struct {
        trace: *const logging.Context,
        last_error: ?anyerror = null,

        fn on_failure(user_data: ?*anyopaque, failure: aws.http.TransportFailure) void {
            const self: *QueryObserver = @ptrCast(@alignCast(user_data.?));
            self.last_error = failure.sdk_error;
            self.trace.aws_transport_failure(&failure);
        }
    };

    pub fn get(
        self: *RuntimeEffects,
        arena: Allocator,
        request: dynamodb.GetItemInput,
    ) !?[]const events.Attribute {
        self.trace.record.stage = "event_read";
        var diagnostic: dynamodb.ServiceError = undefined;
        const response = self.resources.events.client.getItem(
            arena,
            request,
            .{ .diagnostic = &diagnostic },
        ) catch |err| {
            self.trace.aws_error(err, &diagnostic);
            if (err == error.ServiceError) diagnostic.deinit();
            return error.AWSFailure;
        };
        return response.item;
    }

    pub fn query(
        self: *RuntimeEffects,
        arena: Allocator,
        request: dynamodb.QueryInput,
    ) !dynamodb.QueryOutput {
        if (self.deadline_ms != 0) {
            const now_ms = std.Io.Clock.real.now(self.resources.io).toMilliseconds();
            const response_margin_ms = 1000;
            if (now_ms + response_margin_ms >= self.deadline_ms) {
                return error.EventQueryDeadline;
            }
        }

        // Scope correlation to one Query while keeping the warm Config and connection pool.
        const events_client = &self.resources.events.client;
        var observer: QueryObserver = .{ .trace = self.trace };
        var request_options = events_client.options;
        request_options.transport_failure_observer = .{
            .on_failure = QueryObserver.on_failure,
            .user_data = &observer,
        };
        var client = dynamodb.Client.initWithOptions(
            events_client.allocator,
            events_client.config,
            request_options,
        );
        defer client.deinit();

        var diagnostic: dynamodb.ServiceError = undefined;
        return client.query(arena, request, .{ .diagnostic = &diagnostic }) catch |err| {
            const already_observed = if (observer.last_error) |observed| observed == err else false;
            if (err == error.ServiceError or !already_observed) {
                self.trace.aws_error(err, &diagnostic);
            }
            if (err == error.ServiceError) diagnostic.deinit();
            return error.AWSFailure;
        };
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
        var diagnostic: dynamodb.ServiceError = undefined;
        _ = self.resources.events.client.putItem(arena, request, .{ .diagnostic = &diagnostic }) catch |err| {
            self.trace.aws_error(err, &diagnostic);
            if (err == error.ServiceError) diagnostic.deinit();
            return error.AWSFailure;
        };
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
    var trace = logging.Context.init(options.logger, component);
    trace.record.stage = "event_parse";
    const event = parse_event(arena, input) catch |err| {
        trace.record.reason = @errorName(err);
        trace.emit();
        return err;
    };
    defer event.deinit(arena);
    defer {
        trace.emit();
        trace.emit_record_outcome();
    }
    const record = &event.records[0];
    trace.record.sqs_message_id = record.message_id;
    const origin: ?sqs_queue.Attribute = origin: {
        for (record.attributes) |attribute| {
            if (!std.mem.eql(u8, attribute.key, "SentTimestamp")) continue;
            const value = logging.metrics.timestamp_text(attribute.value) orelse break;
            break :origin .{ .key = seat_metrics.origin_attribute, .value = value };
        }
        break :origin null;
    };
    const retry = if (comptime @TypeOf(backend) == *Runtime) scoped: {
        var effects: RuntimeEffects = .{
            .resources = backend,
            .trace = &trace,
            .origin = origin,
            .deadline_ms = options.deadline_ms,
        };
        break :scoped process_record(arena, record.message_id, record.body, options, &trace, &effects);
    } else process_record(arena, record.message_id, record.body, options, &trace, backend);
    const should_retry = retry catch |err| failed: {
        trace.finish(.ERROR, trace.record.stage, "retry", @errorName(err));
        break :failed true;
    };
    return encode_response(options.response_allocator orelse arena, record.message_id, should_retry) catch |err| {
        trace.finish(.ERROR, "response_encode", "retry", @errorName(err));
        return err;
    };
}

pub fn parse_event(arena: Allocator, input: []const u8) !lambda.sqs.Event {
    const event = try lambda.sqs.parseEvent(arena, input);
    errdefer event.deinit(arena);
    if (event.records.len == 0) return error.EmptySQSEvent;
    if (event.records.len != 1) return error.TooManyRecords;
    std.debug.assert(event.records.len == 1);
    return event;
}

fn process_record(
    arena: Allocator,
    sqs_id: []const u8,
    input: []const u8,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) anyerror!bool {
    trace.record.stage = "envelope_decode";
    const message = messages.decode(arena, input) catch |err| {
        if (err == error.OutOfMemory) return err;
        trace.finish(.ERROR, trace.record.stage, "acknowledged_invalid", @errorName(err));
        diagnose(arena, .submission, @errorName(err), sqs_id, input, null, backend);
        return false;
    };
    trace.identify(message.operation_id);
    trace.record.command = seat_metrics.recognized_command(&message.body);
    if (message.result_queue != null or message.context != .null) {
        trace.finish(.ERROR, "envelope_validate", "acknowledged_invalid", "InvalidSubmissionEnvelope");
        diagnose(arena, .submission, "InvalidSubmissionEnvelope", sqs_id, input, &message, backend);
        return false;
    }
    trace.record.stage = "admission";
    const decision = admission(arena, &message, options, trace, backend) catch |err| {
        if (err == error.InvalidItem) {
            trace.finish(.ERROR, trace.record.stage, "acknowledged_invalid", @errorName(err));
            diagnose(arena, .submission, "InvalidEventMetadata", sqs_id, input, &message, backend);
            return false;
        }
        return err;
    };
    const rejection = switch (decision) {
        .rejected => |rejection| rejection,
        .get_event => |*event| {
            try publish_local_success(arena, &message, &.{ .get_event = event }, options, trace, backend);
            return false;
        },
        .get_events => {
            trace.record.stage = "events_query";
            const entries = try events.list_events(
                arena,
                options.query_allocator orelse arena,
                options.events_table,
                message.tenant,
                backend,
            );
            try publish_local_success(arena, &message, &.{ .get_events = entries }, options, trace, backend);
            return false;
        },
        .accepted => |*accepted| {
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
                    return false;
                }
                return err;
            };
            trace.finish(.INFO, if (published) "native_publish" else "event_terminal", "dispatched", if (published) null else "EventAlreadyTerminal");
            return false;
        },
    };
    try publish_rejection(arena, sqs_id, input, &message, rejection, options, trace, backend);
    return false;
}

fn publish_rejection(
    arena: Allocator,
    sqs_id: []const u8,
    input: []const u8,
    message: *const messages.Message,
    rejection: Rejection,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !void {
    trace.record.failure_code = @tagName(rejection.code);
    trace.record.reason = rejection.reason;
    trace.record.stage = "rejection_encode";
    var body: std.json.ObjectMap = .empty;
    try body.put(arena, "code", .{ .string = @tagName(rejection.code) });
    const output = messages.encode(arena, &.{
        .operation_id = message.operation_id,
        .internal_ulid = message.internal_ulid,
        .tenant = message.tenant,
        .body = .{ .object = body },
        .context = message.body,
        .processor_grants = .null,
    }) catch |err| {
        if (err == error.OutOfMemory) return err;
        trace.finish(.ERROR, trace.record.stage, "acknowledged_invalid", @errorName(err));
        diagnose(arena, .submission, @errorName(err), sqs_id, input, message, backend);
        return;
    };
    trace.record.stage = "rejection_publish";
    try backend.send(arena, options.completion_queue, output);
    trace.finish(.WARN, "rejection_publish", "rejected", rejection.reason);
}

fn publish_local_success(
    arena: Allocator,
    message: *const messages.Message,
    success: *const seat.Success,
    options: *const Options,
    trace: *logging.Context,
    backend: anytype,
) !void {
    trace.record.stage = "result_encode";
    const result = try seat.encode_result(arena, &.{ .success = success.* });
    const output = try messages.encode(arena, &.{
        .operation_id = message.operation_id,
        .internal_ulid = message.internal_ulid,
        .tenant = message.tenant,
        .body = try seat.parse_value(arena, result, messages.body_size_max),
        .context = message.body,
        .processor_grants = .null,
    });
    trace.record.stage = "local_success_publish";
    try backend.send(arena, options.completion_queue, output);
    trace.record.result_type = "SUCCESS";
    trace.finish(.INFO, "local_success_publish", "dispatched", null);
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
    try backend.send(arena, options.native_queue, output);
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

pub fn encode_response(arena: Allocator, sqs_id: []const u8, retry: bool) ![]const u8 {
    const Failure = struct { itemIdentifier: []const u8 };
    const failures = [_]Failure{.{ .itemIdentifier = sqs_id }};
    return std.json.Stringify.valueAlloc(arena, .{
        .batchItemFailures = if (retry) failures[0..] else failures[0..0],
    }, .{});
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
        .native_queue = "native",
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
    var effects: RuntimeEffects = .{ .resources = &resources, .trace = &trace, .deadline_ms = 0 };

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
        .completion_queue = completion_queue,
        .logger = .{ .metrics = observer.sink() },
    }, &backend);
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(1, backend.effects.published);
    try std.testing.expectEqual(1, observer.records.items.len);
    const outcome = observer.records.items[0];
    try std.testing.expectEqualStrings(component, outcome.get("Component").?.string);
    try std.testing.expectEqualStrings("rejected", outcome.get("Outcome").?.string);
    try std.testing.expectEqual(1, outcome.get("Records").?.integer);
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
        .native_queue = "native",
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
            &.{ .events_table = "Events", .native_queue = "native", .completion_queue = "completion" },
            &backend,
        );
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
        try backend.expect_effects(.{ .event_reads = 1, .send_attempts = 1, .published = 1 });
        try std.testing.expectEqualStrings("completion", backend.outputs[0].queue);
        const rejected = try messages.decode(arena, backend.outputs[0].body);
        try std.testing.expectEqual(seat.FailureCode.invalid_request, try seat.local_failure(&rejected.body));
    }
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

test "runtime integration: seat submission retries a failed publication then acknowledges" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    var fixture: test_support.RuntimeFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const script = try fixture.retry_events(.submission);
    fixture.backend.fail_next_send = error.SendFailed;
    try run_runtime_test(&fixture, &script);
    try fixture.expect_retry("dispatched");
    try fixture.backend.expect_effects(.{ .event_reads = 1, .send_attempts = 2, .published = 1 });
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
    try init_events_query_test_runtime(&resources, arena, &environment, listener.socket.address);
    defer resources.config.deinit();
    defer resources.events.deinit();
    var trace = logging.Context.init(.{}, component);
    var effects: RuntimeEffects = .{ .resources = &resources, .trace = &trace, .deadline_ms = 0 };
    const listed = try events.list_events(arena, std.testing.allocator, "Events", first.tenant, &effects);
    try peer.await(io);
    try std.testing.expectEqual(2, listed.len);
    try std.testing.expectEqual(second.event_id, listed[0].event_id);
    try std.testing.expectEqual(first.event_id, listed[1].event_id);
    effects.deadline_ms = 1;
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
    try init_events_query_test_runtime(&resources, arena, &environment, listener.socket.address);
    defer resources.config.deinit();
    defer resources.events.deinit();
    sqs_queue.Sender.init(&resources.sender, arena, &resources.config);
    defer resources.sender.deinit();
    // Fail before sending if a partial result ever reaches the Completion queue.
    resources.config.http_client.interceptors = &.{.{ .pre_send = struct {
        fn check(_: ?*anyopaque, request: *const aws.http.Request) void {
            const target = request.headers.get("X-Amz-Target") orelse "";
            std.testing.expectEqualStrings("DynamoDB_20120810.Query", target) catch
                @panic("Unexpected AWS request during failed Event listing");
        }
    }.check }};

    var observer = logging.TestObserver.init(arena);
    const detail = try expect_events_query_retry(arena, &resources, &observer, 1, "transport");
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
    try std.testing.expectEqual(null, modeled.transport_error);
    try std.testing.expectEqual(null, modeled.transport_attempt);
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
        .completion_queue = "https://sqs.example.invalid/completions",
    }, resources);
    const expected = try std.fmt.allocPrint(
        arena,
        "{{\"batchItemFailures\":[{{\"itemIdentifier\":\"{s}\"}}]}}",
        .{message_id},
    );
    try std.testing.expectEqualStrings(expected, response);

    const records = observer.records.items[before..];
    try std.testing.expectEqual(2, records.len);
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
    try std.testing.expectEqualStrings("retry", records[1].outcome);
    try std.testing.expectEqualStrings("AWSFailure", records[1].reason.?);
    try std.testing.expectEqual(null, records[1].transport_phase);
    return records[0];
}

fn init_events_query_test_runtime(
    resources: *Runtime,
    arena: Allocator,
    environment: *std.process.Environ.Map,
    address: std.Io.net.IpAddress,
) !void {
    try environment.put("AWS_ACCESS_KEY_ID", "fixture");
    try environment.put("AWS_SECRET_ACCESS_KEY", "fixture");
    try environment.put("AWS_EC2_METADATA_DISABLED", "true");
    try environment.put("AWS_CONFIG_FILE", "/dev/null");
    try environment.put("AWS_SHARED_CREDENTIALS_FILE", "/dev/null");
    try environment.put("EVENTS_TABLE_NAME", "Events");
    resources.io = std.testing.io;
    resources.config = try aws.Config.load(arena, resources.io, environment, .{
        .region = "ca-central-1",
        .endpoint_url = try std.fmt.allocPrint(arena, "http://{f}", .{address}),
    });
    errdefer resources.config.deinit();
    try resources.events.init(arena, &resources.config, environment);
    resources.events.client.options.max_attempts = 1;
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
        try std.testing.expectEqual(.POST, request.head.method);
        try std.testing.expectEqualStrings("/", request.head.target);
        var headers = request.iterateHeaders();
        var target: ?[]const u8 = null;
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "x-amz-target")) target = header.value;
        }
        try std.testing.expectEqualStrings("DynamoDB_20120810.Query", target orelse return error.MissingTarget);
        var body_buffer: [4096]u8 = undefined;
        const length = request.head.content_length orelse return error.MissingRequestBody;
        if (length > body_buffer.len) return error.OversizedRequestBody;
        const body_reader = try request.readerExpectContinue(&body_buffer);
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            try body_reader.take(@intCast(length)),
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
