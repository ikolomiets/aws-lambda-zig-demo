const std = @import("std");
const aws = @import("aws");
const lambda = @import("aws-lambda");
const http = @import("http");
const http_test = if (@import("builtin").is_test) @import("http_test_support") else void;
const aws_http = @import("aws_http");
const bearer_auth = @import("bearer_auth");
const operation = @import("operation");
const ulid = @import("ulid");
const processor_message = @import("processor_message");
const operation_persistence = @import("operation_persistence");
const sqs_queue = @import("sqs_queue");
const logging = @import("outcome_log");
const observability = @import("operation_observability");
const component = "intake";

pub const std_options: std.Options = .{
    .log_scope_levels = &.{.{
        .scope = .aws_sdk,
        .level = .debug,
    }},
};

const Allocator = std.mem.Allocator;
const runtime_tests_enabled = if (@import("builtin").is_test)
    @import("runtime_test_options").enabled
else
    false;

const bad_request_body = "Bad Request\n";
const conflict_body = "Conflict\n";
const content_type_json = "application/json";
const content_type_text = "text/plain; charset=utf-8";
const internal_server_error_body = "Internal Server Error\n";
const internal_server_error_response = aws_http.internal_server_error_response;
const method_not_allowed_body = "Method Not Allowed\n";
const operation_message_size_max = 8 * 1024;
const operation_queue_key_suffix = "Queue";
const operation_queue_key_size_max = operation.name_size_max + operation_queue_key_suffix.len;
// CompletionQueue routes results from the TigerBeetle processor to the Completion processor.
const reserved_operation_name = "Completion";
const service_unavailable_body = "Service Unavailable\n";
const unauthorized_body = "Unauthorized\n";

comptime {
    std.debug.assert(operation_message_size_max > operation.body_size_max);
    std.debug.assert(operation_queue_key_size_max > operation.name_size_max);
    std.debug.assert(operation_queue_key_size_max <= sqs_queue.environment_variable_name_size_max);
    std.debug.assert(reserved_operation_name.len > 0);
    std.debug.assert(reserved_operation_name.len <= operation.name_size_max);
    std.debug.assert(bearer_auth.subject_size_max == operation.tenant_size_max);
}

var runtime_intake_adapter: ?IntakeAdapter = null;

pub fn main(init: std.process.Init) void {
    var resources: RuntimeResources = undefined;
    resources.init(init) catch |err| {
        var trace = logging.Context.init(.{}, component);
        trace.finish(.ERROR, "initialization", "failed", @errorName(err));
        trace.emit();
        return;
    };
    defer resources.deinit();

    installRuntimeIntakeAdapter(IntakeAdapter.init(init.io, &resources));
    defer uninstallRuntimeIntakeAdapter();
    lambda.handle(init, handler, .{});
}

fn handler(ctx: lambda.Context, event: []const u8) ![]const u8 {
    const intake = runtime_intake_adapter orelse {
        return error.PersistenceNotInitialized;
    };
    const now = std.Io.Clock.real.now(ctx.io);
    return handle_invocation_observed(
        ctx.arena,
        event,
        @field(ctx, "_").kv,
        intake,
        now,
        .{
            .request_id = ctx.request.id,
            .metrics = logging.metrics.Sink.runtime(ctx.io, @field(ctx, "_").kv),
        },
    );
}

const RuntimeResources = struct {
    config: aws.Config,
    persistence: operation_persistence.Persistence,
    sender: sqs_queue.Sender,

    fn init(resources: *RuntimeResources, process_init: std.process.Init) !void {
        resources.config = aws.Config.load(
            process_init.gpa,
            process_init.io,
            process_init.environ_map,
            .{},
        ) catch return error.AWSConfigurationFailure;
        errdefer resources.config.deinit();

        sqs_queue.Sender.init(&resources.sender, process_init.gpa, &resources.config);
        errdefer resources.sender.deinit();
        operation_persistence.Persistence.init(
            &resources.persistence,
            process_init.gpa,
            &resources.config,
            process_init.environ_map,
        ) catch return error.PersistenceConfigurationFailure;
    }

    fn deinit(resources: *RuntimeResources) void {
        resources.persistence.deinit();
        resources.sender.deinit();
        resources.config.deinit();
        resources.* = undefined;
    }

    pub fn create_observed(
        resources: *RuntimeResources,
        arena: Allocator,
        source: *const operation.Operation,
        trace: *const logging.Context,
    ) !operation.Operation {
        return resources.persistence.create_observed(arena, source, trace);
    }

    pub fn send_observed(
        resources: *RuntimeResources,
        arena: Allocator,
        queue_url: []const u8,
        message: []const u8,
        trace: *const logging.Context,
    ) !void {
        std.debug.assert(queue_url.len > 0);
        std.debug.assert(message.len > 0);
        return resources.sender.send_observed(arena, queue_url, message, trace);
    }
};

pub const IntakeAdapter = struct {
    io: std.Io,
    context: *anyopaque,
    create_fn: *const fn (
        *anyopaque,
        Allocator,
        *const operation.Operation,
        *const logging.Context,
    ) anyerror!operation.Operation,
    send_fn: *const fn (
        *anyopaque,
        Allocator,
        []const u8,
        []const u8,
        *const logging.Context,
    ) anyerror!void,

    pub fn init(io: std.Io, pointer: anytype) IntakeAdapter {
        const Pointer = @TypeOf(pointer);
        const pointer_info = @typeInfo(Pointer);
        comptime std.debug.assert(pointer_info == .pointer);
        comptime std.debug.assert(pointer_info.pointer.size == .one);

        const Adapter = struct {
            fn create(
                context: *anyopaque,
                allocator: Allocator,
                source: *const operation.Operation,
                trace: *const logging.Context,
            ) anyerror!operation.Operation {
                const self: Pointer = @ptrCast(@alignCast(context));
                if (comptime @hasDecl(pointer_info.pointer.child, "create_observed")) {
                    return self.create_observed(allocator, source, trace);
                }
                return self.create(allocator, source);
            }

            fn send(
                context: *anyopaque,
                allocator: Allocator,
                queue_url: []const u8,
                message: []const u8,
                trace: *const logging.Context,
            ) anyerror!void {
                const self: Pointer = @ptrCast(@alignCast(context));
                if (comptime @hasDecl(pointer_info.pointer.child, "send_observed")) {
                    return self.send_observed(allocator, queue_url, message, trace);
                }
                return self.send(allocator, queue_url, message);
            }
        };
        return .{
            .io = io,
            .context = pointer,
            .create_fn = Adapter.create,
            .send_fn = Adapter.send,
        };
    }

    fn create(
        intake: IntakeAdapter,
        allocator: Allocator,
        source: *const operation.Operation,
        trace: *const logging.Context,
    ) !operation.Operation {
        return intake.create_fn(intake.context, allocator, source, trace);
    }

    fn send(
        intake: IntakeAdapter,
        allocator: Allocator,
        queue_url: []const u8,
        message: []const u8,
        trace: *const logging.Context,
    ) !void {
        return intake.send_fn(intake.context, allocator, queue_url, message, trace);
    }
};

fn installRuntimeIntakeAdapter(intake: IntakeAdapter) void {
    std.debug.assert(runtime_intake_adapter == null);
    runtime_intake_adapter = intake;
    std.debug.assert(runtime_intake_adapter != null);
}

fn uninstallRuntimeIntakeAdapter() void {
    std.debug.assert(runtime_intake_adapter != null);
    runtime_intake_adapter = null;
    std.debug.assert(runtime_intake_adapter == null);
}

fn handleInvocation(
    allocator: Allocator,
    event: []const u8,
    env: *const std.process.Environ.Map,
    intake: IntakeAdapter,
    now: std.Io.Timestamp,
) []const u8 {
    return handle_invocation_observed(allocator, event, env, intake, now, .{});
}

fn handle_invocation_observed(
    allocator: Allocator,
    event: []const u8,
    env: *const std.process.Environ.Map,
    intake: IntakeAdapter,
    now: std.Io.Timestamp,
    logger: logging.Logger,
) []const u8 {
    var trace = logging.Context.init(logger, component);
    defer {
        trace.emit();
        logger.metrics.http_response(component, trace.record.http_status.?);
    }
    var transport = aws_http.Request.parse(allocator, event) catch |err| {
        trace.finish(.ERROR, "event_parse", "failed", @errorName(err));
        trace.record.http_status = 500;
        const response = response_from_outcome(allocator, .internal_server_error);
        return encode_response_observed(allocator, &response, &trace);
    };
    defer transport.deinit();
    const request = transport.application_request();
    var response = handle_http_observed(allocator, &request, env, intake, now, &trace);
    defer response.deinit();
    return encode_response_observed(allocator, &response, &trace);
}

fn encode_response_observed(
    allocator: Allocator,
    response: *const http.HttpResponse,
    trace: *logging.Context,
) []const u8 {
    return aws_http.encode_response(allocator, response) catch |err| {
        trace.record.http_status = 500;
        trace.finish(.ERROR, "response_encode", "failed", @errorName(err));
        return internal_server_error_response;
    };
}

pub fn handle_http(
    allocator: Allocator,
    request: *const http.HttpRequest,
    env: *const std.process.Environ.Map,
    intake: IntakeAdapter,
    now: std.Io.Timestamp,
    logger: logging.Logger,
) http.HttpResponse {
    var trace = logging.Context.init(logger, component);
    defer trace.emit();
    return handle_http_observed(allocator, request, env, intake, now, &trace);
}

fn handle_http_observed(
    allocator: Allocator,
    request: *const http.HttpRequest,
    env: *const std.process.Environ.Map,
    intake: IntakeAdapter,
    now: std.Io.Timestamp,
    trace: *logging.Context,
) http.HttpResponse {
    const outcome = invocationOutcome(allocator, request, env, intake, now, trace);
    const response = response_from_outcome(allocator, outcome);
    trace.record.http_status = @backingInt(response.status);
    if (outcome != .success) {
        const status = trace.record.http_status.?;
        trace.record.level = if (status >= 500) .ERROR else if (status == 409) .INFO else .WARN;
        trace.record.outcome = if (status == 409) "conflict" else if (status >= 500) "failed" else "rejected";
    }
    return response;
}

const InvocationOutcome = union(enum) {
    success: Success,
    bad_request,
    conflict,
    method_not_allowed,
    service_unavailable,
    unauthorized,
    internal_server_error,
};

const Success = struct {
    body: []const u8,
};

const test_queue_url = "https://sqs.example.invalid/tigerbeetle";

fn invocationOutcome(
    allocator: Allocator,
    request: *const http.HttpRequest,
    env: *const std.process.Environ.Map,
    intake: IntakeAdapter,
    now: std.Io.Timestamp,
    trace: *logging.Context,
) InvocationOutcome {
    trace.record.stage = "authenticate";
    var identity = bearer_auth.authenticate(allocator, request.headers, env, now) catch |err| {
        trace.record.reason = @errorName(err);
        return switch (err) {
            error.Unauthorized => .unauthorized,
            error.InternalFailure => .internal_server_error,
        };
    };
    defer identity.deinit();

    trace.record.stage = "method";
    const method = request.method orelse {
        return .method_not_allowed;
    };
    if (method != .POST) return .method_not_allowed;
    const now_seconds = now.toSeconds();
    return post_invocation_outcome(allocator, &identity, request, env, intake, now_seconds, trace);
}

fn post_invocation_outcome(
    allocator: Allocator,
    identity: *const bearer_auth.Identity,
    request: *const http.HttpRequest,
    env: *const std.process.Environ.Map,
    intake: IntakeAdapter,
    now: operation.UnixSeconds,
    trace: *logging.Context,
) InvocationOutcome {
    trace.record.stage = "request_parse";
    const input_json = (request.read_body(allocator) catch |err| {
        trace.record.reason = @errorName(err);
        return switch (err) {
            error.InvalidBodyEncoding => .bad_request,
            else => .internal_server_error,
        };
    }) orelse {
        trace.record.reason = "MissingBody";
        return .bad_request;
    };
    var operation_arena = std.heap.ArenaAllocator.init(allocator);
    defer operation_arena.deinit();
    const arena = operation_arena.allocator();
    var parsed = operation.parseInputJSON(
        arena,
        input_json,
        .{
            .tenant = identity.sub,
            .now = now,
        },
    ) catch |err| {
        trace.record.reason = @errorName(err);
        return switch (err) {
            error.OutOfMemory => .internal_server_error,
            else => .bad_request,
        };
    };
    trace.identify(parsed.id);
    if (parsed.body) |body| trace.record.command = observability.recognized_command(&body);
    trace.record.stage = "route";
    var queue_key_buffer: [operation_queue_key_size_max]u8 = undefined;
    const queue_key = operation_queue_key(parsed.name, &queue_key_buffer) catch |err| {
        trace.record.reason = @errorName(err);
        return .bad_request;
    };
    const queue_url = sqs_queue.configured_queue_url(env, queue_key) catch |err| {
        trace.record.reason = @errorName(err);
        return .bad_request;
    };
    trace.record.stage = "id_generate";
    parsed.internal_ulid = ulid.generate(intake.io) catch |err| {
        trace.record.reason = @errorName(err);
        return .internal_server_error;
    };
    trace.record.stage = "persist_create";
    const created = intake.create(arena, &parsed, trace) catch |err| {
        trace.record.reason = @errorName(err);
        if (err != error.OperationConflict) {
            trace.logger.metrics.intake_fault(component, .persist_create);
        }
        return switch (err) {
            error.OperationConflict => .conflict,
            else => .internal_server_error,
        };
    };
    if (created.state == .completed) {
        trace.record.result_type = logging.result_type(&created.state.completed);
        trace.finish(.INFO, "persist_create", "winner_observed", null);
        return operation_success_outcome(allocator, &created, trace);
    }

    var queued = created;
    queued.body = parsed.body;
    trace.record.stage = "message_encode";
    const grants = identity.processor_grants orelse .null;
    const message = operation_message_body(arena, &queued, &grants) catch |err| {
        trace.record.reason = @errorName(err);
        return .internal_server_error;
    };
    trace.record.stage = "publish";
    intake.send(arena, queue_url, message, trace) catch |err| {
        trace.record.reason = @errorName(err);
        trace.logger.metrics.intake_fault(component, .publish);
        return .service_unavailable;
    };

    trace.finish(.INFO, "publish", "accepted", null);
    trace.logger.metrics.queue_publish(component);
    observability.intake_publish(&trace.logger.metrics, parsed.name, trace.record.command);
    return operation_success_outcome(allocator, &created, trace);
}

fn operation_queue_key(
    operation_name: []const u8,
    buffer: *[operation_queue_key_size_max]u8,
) ![]const u8 {
    if (operation_name.len == 0) return error.InvalidOperationName;
    if (operation_name.len > operation.name_size_max) return error.InvalidOperationName;
    if (std.mem.eql(u8, operation_name, reserved_operation_name)) {
        return error.InvalidOperationName;
    }
    const key_size = operation_name.len + operation_queue_key_suffix.len;
    std.debug.assert(key_size > operation_name.len);
    std.debug.assert(key_size <= buffer.len);

    @memcpy(buffer[0..operation_name.len], operation_name);
    @memcpy(buffer[operation_name.len..key_size], operation_queue_key_suffix);
    return buffer[0..key_size];
}

fn operation_message_body(
    allocator: Allocator,
    queued: *const operation.Operation,
    grants: *const std.json.Value,
) ![]const u8 {
    std.debug.assert(queued.body != null);
    std.debug.assert(queued.state == .submitted);

    return processor_message.encode(allocator, &.{
        .operation_id = queued.id,
        .internal_ulid = queued.internal_ulid,
        .tenant = queued.tenant,
        .body = queued.body.?,
        .context = .null,
        .processor_grants = grants.*,
    });
}

fn operation_success_outcome(
    allocator: Allocator,
    persisted: *const operation.Operation,
    trace: *logging.Context,
) InvocationOutcome {
    const body = operation_output_body(allocator, persisted) catch |err| {
        trace.finish(.ERROR, "operation_encode", "failed", @errorName(err));
        return .internal_server_error;
    };
    return .{ .success = .{
        .body = body,
    } };
}

fn operation_output_body(
    allocator: Allocator,
    persisted: *const operation.Operation,
) ![]const u8 {
    std.debug.assert(persisted.body == null);
    std.debug.assert(persisted.last_updated != null);
    std.debug.assert(persisted.expires_at != null);

    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try operation.writeOutputJSON(&output.writer, persisted);
    std.debug.assert(output.written().len > 0);
    return output.toOwnedSlice();
}

fn response_from_outcome(allocator: Allocator, outcome: InvocationOutcome) http.HttpResponse {
    return switch (outcome) {
        .success => |success| .{
            .status = .ok,
            .headers = &.{.{ .key = "Content-Type", .value = content_type_json }},
            .body = success.body,
            .body_allocator = allocator,
        },
        .bad_request => .{
            .status = .bad_request,
            .headers = &.{.{ .key = "Content-Type", .value = content_type_text }},
            .body = bad_request_body,
        },
        .method_not_allowed => .{
            .status = .method_not_allowed,
            .headers = &.{
                .{ .key = "Content-Type", .value = content_type_text },
                .{ .key = "Allow", .value = "POST" },
            },
            .body = method_not_allowed_body,
        },
        .service_unavailable => .{
            .status = .service_unavailable,
            .headers = &.{.{ .key = "Content-Type", .value = content_type_text }},
            .body = service_unavailable_body,
        },
        .unauthorized => .{
            .status = .unauthorized,
            .headers = &.{
                .{ .key = "Content-Type", .value = content_type_text },
                .{ .key = "WWW-Authenticate", .value = "Bearer" },
            },
            .body = unauthorized_body,
        },
        .internal_server_error => .{
            .status = .internal_server_error,
            .headers = &.{.{ .key = "Content-Type", .value = content_type_text }},
            .body = internal_server_error_body,
        },
        .conflict => .{
            .status = .conflict,
            .headers = &.{.{ .key = "Content-Type", .value = content_type_text }},
            .body = conflict_body,
        },
    };
}

const FakeIntake = struct {
    response: ?operation.Operation = null,
    create_error: ?anyerror = null,
    send_error: ?anyerror = null,
    create_count: u8 = 0,
    send_count: u8 = 0,
    last_id: u128 = 0,
    last_internal_ulid: u128 = 0,
    last_state: ?operation.StateTag = null,
    last_updated: ?operation.UnixSeconds = null,
    last_expires_at: ?operation.UnixSeconds = null,
    last_hash: ?[32]u8 = null,
    last_tenant_buffer: [operation.tenant_size_max]u8 = undefined,
    last_tenant_len: u8 = 0,
    last_name_buffer: [operation.name_size_max]u8 = undefined,
    last_name_len: u8 = 0,
    last_body_buffer: [operation.body_size_max]u8 = undefined,
    last_body_len: u16 = 0,
    last_queue_url_buffer: [sqs_queue.queue_url_size_max]u8 = undefined,
    last_queue_url_len: u16 = 0,
    last_message_buffer: [operation_message_size_max]u8 = undefined,
    last_message_len: u16 = 0,

    fn create(
        fake: *FakeIntake,
        _: Allocator,
        source: *const operation.Operation,
    ) !operation.Operation {
        std.debug.assert(fake.create_count < 32);
        std.debug.assert(source.tenant.len <= fake.last_tenant_buffer.len);
        std.debug.assert(source.name.len <= fake.last_name_buffer.len);
        fake.create_count += 1;
        fake.last_id = source.id;
        fake.last_internal_ulid = source.internal_ulid;
        fake.last_state = operation.stateTag(&source.state);
        fake.last_updated = source.last_updated;
        fake.last_expires_at = source.expires_at;
        fake.last_hash = source.hash;
        fake.last_tenant_len = @intCast(source.tenant.len);
        @memcpy(fake.last_tenant_buffer[0..source.tenant.len], source.tenant);
        fake.last_name_len = @intCast(source.name.len);
        @memcpy(fake.last_name_buffer[0..source.name.len], source.name);
        var body_writer: std.Io.Writer = .fixed(&fake.last_body_buffer);
        try std.json.Stringify.value(source.body.?, .{}, &body_writer);
        const body = body_writer.buffered();
        fake.last_body_len = @intCast(body.len);

        if (fake.create_error) |err| return err;
        if (fake.response) |response| return response;
        var created = source.*;
        created.body = null;
        std.debug.assert(created.body == null);
        return created;
    }

    fn send(
        fake: *FakeIntake,
        _: Allocator,
        queue_url: []const u8,
        message: []const u8,
    ) !void {
        std.debug.assert(fake.send_count < 32);
        std.debug.assert(queue_url.len <= fake.last_queue_url_buffer.len);
        std.debug.assert(message.len <= fake.last_message_buffer.len);
        fake.send_count += 1;
        fake.last_queue_url_len = @intCast(queue_url.len);
        @memcpy(fake.last_queue_url_buffer[0..queue_url.len], queue_url);
        fake.last_message_len = @intCast(message.len);
        @memcpy(fake.last_message_buffer[0..message.len], message);
        if (fake.send_error) |err| return err;
    }

    fn lastName(fake: *const FakeIntake) []const u8 {
        return fake.last_name_buffer[0..fake.last_name_len];
    }

    fn lastTenant(fake: *const FakeIntake) []const u8 {
        return fake.last_tenant_buffer[0..fake.last_tenant_len];
    }

    fn expect_submission_message(fake: *const FakeIntake, body: []const u8) !void {
        try std.testing.expect(fake.last_internal_ulid != 0);
        const expected = try std.fmt.allocPrint(std.testing.allocator,
            \\{{"operation_id":"00112233-4455-6677-8899-aabbccddeeff","tenant":"lambda-test-user","internal_ulid":"{s}","context":null,"processor_grants":null,"body":{s}}}
        , .{ ulid.encode(fake.last_internal_ulid), body });
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, fake.lastMessage());
    }

    fn lastBody(fake: *const FakeIntake) []const u8 {
        return fake.last_body_buffer[0..fake.last_body_len];
    }

    fn lastMessage(fake: *const FakeIntake) []const u8 {
        return fake.last_message_buffer[0..fake.last_message_len];
    }

    fn lastQueueURL(fake: *const FakeIntake) []const u8 {
        return fake.last_queue_url_buffer[0..fake.last_queue_url_len];
    }
};

fn handleInvocationForTest(
    allocator: Allocator,
    event: []const u8,
    cfg: lambda.Context.ConfigMeta,
    req: lambda.Context.RequestMeta,
    env: *const std.process.Environ.Map,
    fake: *FakeIntake,
    now: i64,
) []const u8 {
    _ = cfg;
    _ = req;
    return handleInvocation(
        allocator,
        event,
        env,
        IntakeAdapter.init(std.testing.io, fake),
        bearer_auth.testing.timestamp(now),
    );
}

/// Composed tests authenticate payload 2.0 requests and replace only external effects.
pub const test_support = if (@import("builtin").is_test) struct {
    pub const Submission = struct {
        logger: logging.Logger = .{},
        input: []const u8,
        subject: []const u8,
        operation_name: []const u8 = "TigerBeetle",
        processor_grants: ?std.json.Value = null,
    };

    pub fn submit(
        allocator: Allocator,
        options: *const Submission,
        backend: anytype,
    ) ![]const u8 {
        const token = try bearer_auth.testing.issue_token(allocator, .{
            .seed_byte = 0x63,
            .subject = options.subject,
            .now = 1000,
            .ttl_seconds = 60,
            .processor_grants = options.processor_grants,
        });
        defer allocator.free(token);
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        try bearer_auth.testing.put_public_key(&environment, 0x63);
        try put_test_queue_url(&environment, options.operation_name);
        const event = try test_authorization_request_event(
            allocator,
            .POST,
            "Authorization",
            "Bearer",
            token,
            options.input,
        );
        defer allocator.free(event);
        return handle_invocation_observed(
            allocator,
            event,
            &environment,
            IntakeAdapter.init(std.testing.io, backend),
            bearer_auth.testing.timestamp(1000),
            options.logger,
        );
    }
} else struct {};

fn put_test_queue_url(
    environment: *std.process.Environ.Map,
    operation_name: []const u8,
) !void {
    var queue_key_buffer: [operation_queue_key_size_max]u8 = undefined;
    const queue_key = try operation_queue_key(operation_name, &queue_key_buffer);
    try environment.put(queue_key, test_queue_url);
}

test "AWS SDK exposes the runtime configuration type" {
    comptime {
        std.debug.assert(@TypeOf(aws.Config) == type);
    }
}

test "AWS SDK debug logging is enabled" {
    try std.testing.expectEqual(std.log.default_level, std_options.log_level);
    try std.testing.expectEqual(@as(usize, 1), std_options.log_scope_levels.len);
    try std.testing.expect(std_options.log_scope_levels[0].scope == .aws_sdk);
    try std.testing.expectEqual(
        std.log.Level.debug,
        std_options.log_scope_levels[0].level,
    );
    try std.testing.expect(std.log.logEnabled(.debug, .aws_sdk));
}

test "operation queue keys append Queue for routable names and reject invalid names" {
    var buffer: [operation_queue_key_size_max]u8 = undefined;
    try std.testing.expectEqualStrings(
        "TigerBeetleQueue",
        try operation_queue_key("TigerBeetle", &buffer),
    );
    try std.testing.expectEqualStrings(
        (&@as([operation.name_size_max]u8, @splat('a'))) ++ operation_queue_key_suffix,
        try operation_queue_key(&@as([operation.name_size_max]u8, @splat('a')), &buffer),
    );
    try std.testing.expectError(
        error.InvalidOperationName,
        operation_queue_key("", &buffer),
    );
    try std.testing.expectError(
        error.InvalidOperationName,
        operation_queue_key(&@as([operation.name_size_max + 1]u8, @splat('a')), &buffer),
    );
    try std.testing.expectError(
        error.InvalidOperationName,
        operation_queue_key(reserved_operation_name, &buffer),
    );
}

test "POST routes names exactly and rejects reserved and unmapped names" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x62,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x62);
    try environment.put("TigerBeetleQueue", test_queue_url);
    try environment.put("CompletionQueue", test_queue_url);
    try environment.put("completionQueue", test_queue_url);
    const cases = [_]struct { name: []const u8, mapped: bool }{
        .{ .name = "TigerBeetle", .mapped = true },
        .{ .name = "Completion", .mapped = false },
        .{ .name = "completion", .mapped = true },
        .{ .name = "tigerBeetle", .mapped = false },
        .{ .name = "Tigerbeetle", .mapped = false },
        .{ .name = "Unmapped", .mapped = false },
    };

    for (cases) |case| {
        const input = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
                "\"name\":\"{s}\",\"body\":true}}",
            .{case.name},
        );
        defer std.testing.allocator.free(input);
        const event = try test_authorization_request_event(
            std.testing.allocator,
            .POST,
            "Authorization",
            "Bearer",
            token,
            input,
        );
        defer std.testing.allocator.free(event);
        var fake: FakeIntake = .{};
        const response = handleInvocationForTest(
            std.testing.allocator,
            event,
            .{},
            .{},
            &environment,
            &fake,
            1000,
        );
        defer std.testing.allocator.free(response);

        if (case.mapped) {
            try expectContains(response, "\"statusCode\":200");
            try std.testing.expectEqual(@as(u8, 1), fake.create_count);
            try std.testing.expectEqual(@as(u8, 1), fake.send_count);
            try std.testing.expectEqualStrings(test_queue_url, fake.lastQueueURL());
        } else {
            try expectBadRequest(response);
            try std.testing.expectEqual(@as(u8, 0), fake.create_count);
            try std.testing.expectEqual(@as(u8, 0), fake.send_count);
        }
    }
}

test "POST rejects empty and oversized queue mappings before persistence" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x63,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var fixture = try http_test.Request.init(std.testing.allocator, .{
        .method = .POST,
        .header_name = "Authorization",
        .scheme = "Bearer",
        .token = token,
        .body = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"name\":\"TigerBeetle\",\"body\":true}",
    });
    defer fixture.deinit(std.testing.allocator);
    const invalid_urls = [_][]const u8{
        "",
        &@as([sqs_queue.queue_url_size_max + 1]u8, @splat('a')),
    };

    for (invalid_urls) |queue_url| {
        var environment = std.process.Environ.Map.init(std.testing.allocator);
        defer environment.deinit();
        try bearer_auth.testing.put_public_key(&environment, 0x63);
        try environment.put("TigerBeetleQueue", queue_url);
        var fake: FakeIntake = .{};
        var response = handle_http(
            std.testing.allocator,
            &fixture.request,
            &environment,
            IntakeAdapter.init(std.testing.io, &fake),
            bearer_auth.testing.timestamp(1000),
            .{},
        );
        defer response.deinit();

        try http_test.expect_text_response(
            .bad_request,
            bad_request_body,
            &response,
        );
        try std.testing.expectEqual(@as(u8, 0), fake.create_count);
        try std.testing.expectEqual(@as(u8, 0), fake.send_count);
    }
}

test "generic HTTP submission authenticates before method and deferred body access" {
    const Body = struct {
        bytes: ?[]const u8 = null,
        reads: u8 = 0,

        fn read(context: *anyopaque, _: Allocator) anyerror!?[]const u8 {
            const body: *@This() = @ptrCast(@alignCast(context));
            body.reads += 1;
            return body.bytes orelse error.BodyMustNotBeRead;
        }
    };
    var body: Body = .{};
    var request: http.HttpRequest = .{
        .method = .GET,
        .path = "/",
        .body = .{ .deferred = .{ .context = &body, .is_empty = false, .read_fn = Body.read } },
    };
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x42);
    var fake: FakeIntake = .{};
    var unauthorized = handle_http(
        std.testing.allocator,
        &request,
        &environment,
        IntakeAdapter.init(std.testing.io, &fake),
        bearer_auth.testing.timestamp(1000),
        .{},
    );
    defer unauthorized.deinit();
    try std.testing.expectEqual(.unauthorized, unauthorized.status);
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x42,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    const bearer = try std.fmt.allocPrint(std.testing.allocator, "Bearer {s}", .{token});
    defer std.testing.allocator.free(bearer);
    request.headers = &.{.{ .key = "Authorization", .value = bearer }};
    var unsupported = handle_http(
        std.testing.allocator,
        &request,
        &environment,
        IntakeAdapter.init(std.testing.io, &fake),
        bearer_auth.testing.timestamp(1000),
        .{},
    );
    defer unsupported.deinit();
    try std.testing.expectEqual(.method_not_allowed, unsupported.status);
    try std.testing.expectEqual(@as(u8, 0), body.reads);
    request.method = .POST;
    body.bytes = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"name\":\"echo\",\"body\":42}";
    try put_test_queue_url(&environment, "echo");
    var accepted = handle_http(
        std.testing.allocator,
        &request,
        &environment,
        IntakeAdapter.init(std.testing.io, &fake),
        bearer_auth.testing.timestamp(1000),
        .{},
    );
    defer accepted.deinit();
    try std.testing.expectEqual(.ok, accepted.status);
    try expectContains(accepted.body, "\"tenant\":\"lambda-test-user\"");
    try expectContains(accepted.body, "\"state\":\"SUBMITTED\"");
    try std.testing.expectEqualStrings("42", fake.lastBody());
    try std.testing.expectEqual(@as(u8, 1), fake.create_count);
    try std.testing.expectEqual(@as(u8, 1), fake.send_count);
    try std.testing.expectEqual(@as(u8, 1), body.reads);
}

test "AWS encoding retains an owned HTTP response and sanitizes allocation failure" {
    var response = response_from_outcome(std.testing.allocator, .{ .success = .{
        .body = try std.testing.allocator.dupe(u8, "{\"result\":\"private-value\"}"),
    } });
    defer response.deinit();
    var trace = logging.Context.init(.{}, component);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const fallback = encode_response_observed(failing.allocator(), &response, &trace);
    try std.testing.expectEqualStrings(internal_server_error_response, fallback);
    try std.testing.expectEqual(@as(?u16, 500), trace.record.http_status);
    try std.testing.expectEqualStrings("response_encode", trace.record.stage);
    // Encoding failure leaves the response valid for its owner to release or encode again.
    const encoded = try aws_http.encode_response(std.testing.allocator, &response);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"statusCode\":200,\"headers\":{\"Content-Type\":\"application/json\"}," ++
            "\"body\":\"{\\\"result\\\":\\\"private-value\\\"}\"}",
        encoded,
    );
}

test "authenticated POST persists and queues SUBMITTED then returns without its body" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x42,
        .now = 1_700_000_000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x42);
    try put_test_queue_url(&environment, "echo");

    const inputs = [_][]const u8{
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"name\":\"echo\",\"body\":{\"message\":\"hello\",\"count\":2}}",
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"name\":\"echo\",\"body\":{\"message\":\"hello\",\"count\":2}," ++
            "\"state\":\"SUBMITTED\"}",
    };
    const expected =
        "{\"statusCode\":200,\"headers\":{\"Content-Type\":\"application/json\"}," ++
        "\"body\":\"{\\\"id\\\":\\\"00112233-4455-6677-8899-aabbccddeeff\\\"," ++
        "\\\"tenant\\\":\\\"lambda-test-user\\\",\\\"name\\\":\\\"echo\\\"," ++
        "\\\"state\\\":\\\"SUBMITTED\\\"," ++
        "\\\"last_updated\\\":1700000000," ++
        "\\\"expires_at\\\":1700086400," ++
        "\\\"hash\\\":\\\"471493bf210a9c6922a2f0870d05a655ba9f859bffecd57972ebfe39863b672c\\\"}\"}";
    for (inputs) |input| {
        var fake: FakeIntake = .{};
        const event = try test_authorization_request_event(
            std.testing.allocator,
            .POST,
            "Authorization",
            "Bearer",
            token,
            input,
        );
        defer std.testing.allocator.free(event);
        const response = handleInvocationForTest(
            std.testing.allocator,
            event,
            .{},
            .{},
            &environment,
            &fake,
            1_700_000_000,
        );
        defer std.testing.allocator.free(response);

        try std.testing.expectEqualStrings(expected, response);
        try expectNotContains(response, "message");
        try expectNotContains(response, "count");
        try std.testing.expectEqual(@as(u8, 1), fake.create_count);
        try std.testing.expectEqual(
            operation.uuidFromString("00112233-4455-6677-8899-aabbccddeeff") catch unreachable,
            fake.last_id,
        );
        try std.testing.expectEqual(operation.StateTag.submitted, fake.last_state.?);
        try std.testing.expectEqual(@as(i64, 1_700_000_000), fake.last_updated.?);
        try std.testing.expectEqual(@as(i64, 1_700_086_400), fake.last_expires_at.?);
        try std.testing.expectEqualStrings("lambda-test-user", fake.lastTenant());
        try std.testing.expectEqualStrings("echo", fake.lastName());
        try std.testing.expectEqualStrings(
            "{\"message\":\"hello\",\"count\":2}",
            fake.lastBody(),
        );
        try fake.expect_submission_message(fake.lastBody());
        try std.testing.expectEqualStrings(test_queue_url, fake.lastQueueURL());
        try std.testing.expectEqual(@as(u8, 1), fake.send_count);
        var expected_hash: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(
            &expected_hash,
            "471493bf210a9c6922a2f0870d05a655ba9f859bffecd57972ebfe39863b672c",
        );
        try std.testing.expectEqualSlices(u8, &expected_hash, &fake.last_hash.?);
    }
}

test "POST queues every JSON body variant as exact minimal Processor Message JSON" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x51,
        .now = 1_700_000_000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x51);
    try put_test_queue_url(&environment, "variants");

    const bodies = [_][]const u8{ "null", "false", "42", "\"text\"", "[1]", "{\"a\":1}" };
    for (bodies) |body| {
        const input = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
                "\"name\":\"variants\",\"body\":{s}}}",
            .{body},
        );
        defer std.testing.allocator.free(input);
        var fixture = try http_test.Request.init(std.testing.allocator, .{
            .method = .POST,
            .header_name = "Authorization",
            .scheme = "Bearer",
            .token = token,
            .body = input,
        });
        defer fixture.deinit(std.testing.allocator);
        var fake: FakeIntake = .{};
        var response = handle_http(
            std.testing.allocator,
            &fixture.request,
            &environment,
            IntakeAdapter.init(std.testing.io, &fake),
            bearer_auth.testing.timestamp(1_700_000_000),
            .{},
        );
        defer response.deinit();

        try fake.expect_submission_message(body);
        try expectContains(response.body, "\"state\":\"SUBMITTED\"");
        try expectNotContains(response.body, "\"body\":");
        try std.testing.expectEqual(@as(u8, 1), fake.send_count);
    }
}

test "POST derives tenant and hash from distinct bounded verified subjects" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x49);
    try put_test_queue_url(&environment, "echo");
    const subjects = [_][]const u8{
        &@as([bearer_auth.subject_size_max]u8, @splat('a')),
        "tenant-b",
        "github:42",
    };
    const input =
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
        "\"name\":\"echo\",\"body\":null}";
    var hashes: [subjects.len][32]u8 = undefined;

    for (subjects, 0..) |subject, index| {
        const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
            .seed_byte = 0x49,
            .subject = subject,
            .now = 1000,
            .ttl_seconds = 60,
        });
        defer std.testing.allocator.free(token);
        var fixture = try http_test.Request.init(std.testing.allocator, .{
            .method = .POST,
            .header_name = "Authorization",
            .scheme = "Bearer",
            .token = token,
            .body = input,
        });
        defer fixture.deinit(std.testing.allocator);
        var fake: FakeIntake = .{};
        var response = handle_http(
            std.testing.allocator,
            &fixture.request,
            &environment,
            IntakeAdapter.init(std.testing.io, &fake),
            bearer_auth.testing.timestamp(1000),
            .{},
        );
        defer response.deinit();

        try std.testing.expectEqual(.ok, response.status);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const response_body = try std.json.parseFromSliceLeaky(
            struct { tenant: []const u8 },
            arena.allocator(),
            response.body,
            .{ .ignore_unknown_fields = true },
        );
        try std.testing.expectEqualStrings(subject, response_body.tenant);
        try std.testing.expectEqualStrings(subject, fake.lastTenant());
        const queued = try processor_message.decode(arena.allocator(), fake.lastMessage());
        try std.testing.expectEqualStrings(subject, queued.tenant);
        try std.testing.expect(queued.context == .null);
        hashes[index] = fake.last_hash.?;
    }
    for (hashes, 0..) |hash, index| {
        for (hashes[0..index]) |previous| {
            try std.testing.expect(!std.mem.eql(u8, &hash, &previous));
        }
    }
}

test "matching SUBMITTED POST requeues and returns the stored snapshot" {
    const tenant = "github:42";
    const body = "{\"message\":\"hello\",\"count\":2}";
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x52,
        .subject = tenant,
        .now = 1_700_000_500,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x52);
    try put_test_queue_url(&environment, "echo");
    const input =
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
        "\"name\":\"echo\",\"body\":" ++ body ++ "}";
    var fixture = try http_test.Request.init(std.testing.allocator, .{
        .method = .POST,
        .header_name = "Authorization",
        .scheme = "Bearer",
        .token = token,
        .body = input,
    });
    defer fixture.deinit(std.testing.allocator);
    const parsed_body = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        body,
        .{},
    );
    defer parsed_body.deinit();
    const expected_hash = try operation.operationHash(tenant, "echo", &parsed_body.value);
    var fake = FakeIntake{ .response = .{
        .id = operation.uuidFromString(
            "00112233-4455-6677-8899-aabbccddeeff",
        ) catch unreachable,
        .tenant = tenant,
        .name = "echo",
        .internal_ulid = 42,
        .state = .submitted,
        .last_updated = 1_699_999_000,
        .expires_at = 1_700_085_400,
        .hash = expected_hash,
    } };

    var response = handle_http(
        std.testing.allocator,
        &fixture.request,
        &environment,
        IntakeAdapter.init(std.testing.io, &fake),
        bearer_auth.testing.timestamp(1_700_000_500),
        .{},
    );
    defer response.deinit();

    try std.testing.expectEqual(.ok, response.status);
    try std.testing.expectEqualStrings(tenant, fake.lastTenant());
    try expectContains(response.body, "\"tenant\":\"" ++ tenant ++ "\"");
    try expectContains(response.body, "\"state\":\"SUBMITTED\"");
    try expectContains(response.body, "\"last_updated\":1699999000");
    try expectContains(response.body, "\"expires_at\":1700085400");
    try expectContains(fake.lastMessage(), "\"body\":{\"message\":\"hello\",\"count\":2}");
    try expectNotContains(fake.lastMessage(), "last_updated");
    try expectContains(fake.lastMessage(), "0000000000000000000000001A");
    try expectNotContains(response.body, "internal_ulid");
    try std.testing.expectEqual(@as(u8, 1), fake.send_count);
}

test "matching POST retry returns the latest stored persistent view" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x45,
        .now = 1_700_000_000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x45);
    try put_test_queue_url(&environment, "echo");

    var expected_hash: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(
        &expected_hash,
        "471493bf210a9c6922a2f0870d05a655ba9f859bffecd57972ebfe39863b672c",
    );
    var fake = FakeIntake{ .response = .{
        .id = operation.uuidFromString(
            "00112233-4455-6677-8899-aabbccddeeff",
        ) catch unreachable,
        .tenant = "lambda-test-user",
        .name = "echo",
        .state = .{
            .completed = .{
                .success = (try operation.parseCompletionJSON(
                    result_arena.allocator(),
                    "{\"type\":\"SUCCESS\",\"payload\":{" ++
                        "\"message\":\"done\"}}",
                )).success,
            },
        },
        .last_updated = 1_700_000_123,
        .expires_at = 1_700_086_523,
        .hash = expected_hash,
    } };
    const input =
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
        "\"name\":\"echo\",\"body\":{\"message\":\"hello\",\"count\":2}}";
    var fixture = try http_test.Request.init(std.testing.allocator, .{
        .method = .POST,
        .header_name = "Authorization",
        .scheme = "Bearer",
        .token = token,
        .body = input,
    });
    defer fixture.deinit(std.testing.allocator);
    var response = handle_http(
        std.testing.allocator,
        &fixture.request,
        &environment,
        IntakeAdapter.init(std.testing.io, &fake),
        bearer_auth.testing.timestamp(1_700_000_000),
        .{},
    );
    defer response.deinit();

    const expected = http.HttpResponse{
        .status = .ok,
        .headers = &.{.{ .key = "Content-Type", .value = "application/json" }},
        .body = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"tenant\":\"" ++
            "lambda-test-user\",\"name\":\"echo\",\"state\":\"COMPLETED\",\"la" ++
            "st_updated\":1700000123,\"expires_at\":1700086523,\"result\"" ++
            ":{\"type\":\"SUCCESS\",\"payload\":{\"message\":\"done\"}},\"hash\"" ++
            ":\"471493bf210a9c6922a2f0870d05a655ba9f859bffecd57972ebf" ++
            "e39863b672c\"}",
    };
    try http_test.expect_response(&expected, &response);
    try std.testing.expectEqual(@as(u8, 1), fake.create_count);
}

test "matching submitted POST retry publishes the current verified Processor Grants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x54);
    try put_test_queue_url(&environment, "CustomOperation");

    const input = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"name\":\"CustomOperation\",\"body\":{}}";
    var fake: FakeIntake = .{ .send_error = error.AWSFailure };
    const cases = [_]struct { grants: []const u8, now: i64, status: std.http.Status }{
        .{ .grants = "[\"A\",1.000000000000000001]", .now = 1000, .status = .service_unavailable },
        .{ .grants = "{\"campaign\":\"B\"}", .now = 1001, .status = .ok },
    };
    for (cases) |case| {
        const grants = try std.json.parseFromSliceLeaky(std.json.Value, allocator, case.grants, .{
            .parse_numbers = false,
        });
        const token = try bearer_auth.testing.issue_token(allocator, .{
            .seed_byte = 0x54,
            .now = case.now,
            .ttl_seconds = 60,
            .processor_grants = grants,
        });
        var fixture = try http_test.Request.init(allocator, .{
            .method = .POST,
            .header_name = "Authorization",
            .scheme = "Bearer",
            .token = token,
            .body = input,
        });
        defer fixture.deinit(allocator);
        var response = handle_http(
            allocator,
            &fixture.request,
            &environment,
            IntakeAdapter.init(std.testing.io, &fake),
            bearer_auth.testing.timestamp(case.now),
            .{},
        );
        defer response.deinit();
        try std.testing.expectEqual(case.status, response.status);
        const message = try processor_message.decode(allocator, fake.lastMessage());
        try std.testing.expectEqual(try operation.uuidFromString("00112233-4455-6677-8899-aabbccddeeff"), message.operation_id);
        try std.testing.expectEqualStrings(test_queue_url, fake.lastQueueURL());
        const forwarded = try std.json.Stringify.valueAlloc(allocator, message.processor_grants, .{});
        try std.testing.expectEqualStrings(case.grants, forwarded);
        try expectNotContains(response.body, "processor_grants");
        if (fake.response) |stored| {
            try std.testing.expectEqual(stored.hash, fake.last_hash.?);
            try expectContains(response.body, "\"state\":\"SUBMITTED\"");
            try expectContains(response.body, "\"last_updated\":1000");
        } else {
            try std.testing.expectEqual(.submitted, fake.last_state.?);
            fake.response = .{
                .id = fake.last_id,
                .tenant = "lambda-test-user",
                .name = "CustomOperation",
                .state = .submitted,
                .last_updated = fake.last_updated.?,
                .expires_at = fake.last_expires_at.?,
                .hash = fake.last_hash.?,
            };
            fake.send_error = null;
        }
    }
    try std.testing.expectEqual(@as(u8, 2), fake.send_count);
}

test "matching POST with every completed outcome returns without enqueueing" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x53,
        .now = 1_700_000_000,
        .ttl_seconds = 60,
        .processor_grants = .{ .bool = true },
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x53);
    try put_test_queue_url(&environment, "echo");
    const input =
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
        "\"name\":\"echo\",\"body\":{\"message\":\"hello\",\"count\":2}}";
    var fixture = try http_test.Request.init(std.testing.allocator, .{
        .method = .POST,
        .header_name = "Authorization",
        .scheme = "Bearer",
        .token = token,
        .body = input,
    });
    defer fixture.deinit(std.testing.allocator);
    var expected_hash: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(
        &expected_hash,
        "471493bf210a9c6922a2f0870d05a655ba9f859bffecd57972ebfe39863b672c",
    );
    const completions = [_]operation.Completion{
        .{ .success = .{ .bool = true } },
        .{ .failure = .{ .bool = false } },
    };

    for (completions) |completion| {
        var fake = FakeIntake{ .response = .{
            .id = operation.uuidFromString(
                "00112233-4455-6677-8899-aabbccddeeff",
            ) catch unreachable,
            .tenant = "lambda-test-user",
            .name = "echo",
            .state = .{ .completed = completion },
            .last_updated = 1_700_000_123,
            .expires_at = 1_700_086_523,
            .hash = expected_hash,
        } };
        var response = handle_http(
            std.testing.allocator,
            &fixture.request,
            &environment,
            IntakeAdapter.init(std.testing.io, &fake),
            bearer_auth.testing.timestamp(1_700_000_000),
            .{},
        );
        defer response.deinit();
        try expectContains(response.body, "\"state\":\"COMPLETED\"");
        try expectContains(response.body, switch (completion) {
            .success => "\"type\":\"SUCCESS\"",
            .failure => "\"type\":\"FAILURE\"",
        });
        try std.testing.expectEqual(@as(u8, 1), fake.create_count);
        try std.testing.expectEqual(@as(u8, 0), fake.send_count);
    }
}

test "POST conflict returns only the static conflict response" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x46,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x46);
    try put_test_queue_url(&environment, "conflict-marker");
    var fake = FakeIntake{ .create_error = error.OperationConflict };
    var fixture = try http_test.Request.init(std.testing.allocator, .{
        .method = .POST,
        .header_name = "Authorization",
        .scheme = "Bearer",
        .token = token,
        .body = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"name\":\"conflict-marker\",\"body\":true}",
    });
    defer fixture.deinit(std.testing.allocator);
    var response = handle_http(
        std.testing.allocator,
        &fixture.request,
        &environment,
        IntakeAdapter.init(std.testing.io, &fake),
        bearer_auth.testing.timestamp(1000),
        .{},
    );
    defer response.deinit();

    try http_test.expect_text_response(
        .conflict,
        conflict_body,
        &response,
    );
    try expectNotContains(response.body, "conflict-marker");
    try std.testing.expectEqual(@as(u8, 1), fake.create_count);
}

test "POST persistence failures return only the static internal error" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x47,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x47);
    try put_test_queue_url(&environment, "failure-marker");
    var fixture = try http_test.Request.init(std.testing.allocator, .{
        .method = .POST,
        .header_name = "Authorization",
        .scheme = "Bearer",
        .token = token,
        .body = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"name\":\"failure-marker\",\"body\":true}",
    });
    defer fixture.deinit(std.testing.allocator);

    const failures = [_]anyerror{
        error.AWSFailure,
        error.InvalidItem,
        error.ConnectionFailed,
        error.OutOfMemory,
    };
    for (failures) |failure| {
        var fake = FakeIntake{ .create_error = failure };
        var response = handle_http(
            std.testing.allocator,
            &fixture.request,
            &environment,
            IntakeAdapter.init(std.testing.io, &fake),
            bearer_auth.testing.timestamp(1000),
            .{},
        );
        defer response.deinit();

        try http_test.expect_text_response(
            .internal_server_error,
            internal_server_error_body,
            &response,
        );
        try expectNotContains(response.body, "failure-marker");
        try std.testing.expectEqual(@as(u8, 1), fake.create_count);
    }
}

test "SQS failure leaves SUBMITTED unchanged and a matching POST can requeue" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x50,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x50);
    try put_test_queue_url(&environment, "queue-failure-marker");
    var fixture = try http_test.Request.init(std.testing.allocator, .{
        .method = .POST,
        .header_name = "Authorization",
        .scheme = "Bearer",
        .token = token,
        .body = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"name\":\"queue-failure-marker\",\"body\":true}",
    });
    defer fixture.deinit(std.testing.allocator);
    var fake: FakeIntake = .{};
    const failures = [_]anyerror{ error.AWSFailure, error.OutOfMemory };
    for (failures, 0..) |failure, index| {
        fake.send_error = failure;
        var failed = handle_http(
            std.testing.allocator,
            &fixture.request,
            &environment,
            IntakeAdapter.init(std.testing.io, &fake),
            bearer_auth.testing.timestamp(1000),
            .{},
        );
        defer failed.deinit();
        try http_test.expect_text_response(
            .service_unavailable,
            service_unavailable_body,
            &failed,
        );
        try expectNotContains(failed.body, "queue-failure-marker");
        try expectNotContains(failed.body, @errorName(failure));
        const expected_count: u8 = @intCast(index + 1);
        try std.testing.expectEqual(expected_count, fake.create_count);
        try std.testing.expectEqual(expected_count, fake.send_count);
        try std.testing.expectEqualStrings(test_queue_url, fake.lastQueueURL());
    }

    fake.send_error = null;
    var retried = handle_http(
        std.testing.allocator,
        &fixture.request,
        &environment,
        IntakeAdapter.init(std.testing.io, &fake),
        bearer_auth.testing.timestamp(1001),
        .{},
    );
    defer retried.deinit();
    try expectContains(retried.body, "SUBMITTED");
    try std.testing.expectEqual(@as(u8, failures.len + 1), fake.create_count);
    try std.testing.expectEqual(@as(u8, failures.len + 1), fake.send_count);
    try std.testing.expectEqualStrings(test_queue_url, fake.lastQueueURL());
}

test "warm invocations reuse one adapter without retaining request data" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x48,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x48);
    try put_test_queue_url(&environment, "first-operation");
    try put_test_queue_url(&environment, "second-operation");
    var fake: FakeIntake = .{};
    const intake = IntakeAdapter.init(std.testing.io, &fake);
    const inputs = [_][]const u8{
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"name\":\"first-operation\",\"body\":{\"value\":1}}",
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeef0\"," ++
            "\"name\":\"second-operation\",\"body\":{\"value\":2}}",
    };

    for (inputs, 0..) |input, index| {
        const event = try test_authorization_request_event(
            std.testing.allocator,
            .POST,
            "Authorization",
            "Bearer",
            token,
            input,
        );
        defer std.testing.allocator.free(event);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const response = handleInvocation(
            arena.allocator(),
            event,
            &environment,
            intake,
            bearer_auth.testing.timestamp(1000 + @as(i64, @intCast(index))),
        );
        if (index == 0) {
            try expectContains(response, "first-operation");
            try expectNotContains(response, "second-operation");
        } else {
            try expectContains(response, "second-operation");
            try expectNotContains(response, "first-operation");
        }
    }
    try std.testing.expectEqual(@as(u8, 2), fake.create_count);
    try std.testing.expectEqualStrings("second-operation", fake.lastName());
    try std.testing.expectEqualStrings("{\"value\":2}", fake.lastBody());
}

test "authenticated POST rejects missing and invalid operation JSON" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x43,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x43);
    try put_test_queue_url(&environment, "echo");
    var fake: FakeIntake = .{};

    const invalid_inputs = [_]?[]const u8{
        null,
        "{invalid-json-marker",
        \\{"id":"00112233-4455-6677-8899-aabbccddeeff","name":"echo","body":null,"internal_ulid":"01ARZ3NDEKTSV4RRFFQ69G5FAV"}
        ,
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"name\":\"echo\"}",
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"tenant\":\"spoofed\",\"name\":\"echo\",\"body\":null}",
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"name\":\"echo\",\"body\":null,\"state\":\"UNKNOWN\"}",
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"name\":\"echo\",\"body\":null,\"state\":\"submitted\"}",
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"name\":\"echo\",\"body\":null,\"state\":\"COMPLETED\"}",
    };
    for (invalid_inputs) |input| {
        var fixture = try http_test.Request.init(std.testing.allocator, .{
            .method = .POST,
            .header_name = "Authorization",
            .scheme = "Bearer",
            .token = token,
            .body = input,
        });
        defer fixture.deinit(std.testing.allocator);
        var response = handle_http(
            std.testing.allocator,
            &fixture.request,
            &environment,
            IntakeAdapter.init(std.testing.io, &fake),
            bearer_auth.testing.timestamp(1000),
            .{},
        );
        defer response.deinit();

        try http_test.expect_text_response(
            .bad_request,
            bad_request_body,
            &response,
        );
        try expectNotContains(response.body, "invalid-json-marker");
        try expectNotContains(response.body, "UNKNOWN");
    }
    try std.testing.expectEqual(@as(u8, 0), fake.create_count);
}

test "authentication precedes method routing" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x44,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x44);
    var fake: FakeIntake = .{};

    const unsupported_event = try test_authorization_request_event(
        std.testing.allocator,
        .GET,
        "Authorization",
        "Bearer",
        token,
        null,
    );
    defer std.testing.allocator.free(unsupported_event);
    const unsupported_response = handleInvocationForTest(
        std.testing.allocator,
        unsupported_event,
        .{},
        .{},
        &environment,
        &fake,
        1000,
    );
    defer std.testing.allocator.free(unsupported_response);
    try expectMethodNotAllowed(unsupported_response);

    const missing_method_event = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"headers\":{{\"Authorization\":\"Bearer {s}\"}}}}",
        .{token},
    );
    defer std.testing.allocator.free(missing_method_event);
    const missing_method_response = handleInvocationForTest(
        std.testing.allocator,
        missing_method_event,
        .{},
        .{},
        &environment,
        &fake,
        1000,
    );
    defer std.testing.allocator.free(missing_method_response);
    try expectMethodNotAllowed(missing_method_response);

    const unauthenticated_events = [_][]const u8{
        "{\"requestContext\":{\"http\":{\"method\":\"POST\"}}}",
        "{\"requestContext\":{\"http\":{\"method\":\"PUT\"}}}",
    };
    for (unauthenticated_events) |event| {
        const response = handleInvocationForTest(
            std.testing.allocator,
            event,
            .{},
            .{},
            &environment,
            &fake,
            1000,
        );
        defer std.testing.allocator.free(response);
        try expectUnauthorized(response);
    }
    try std.testing.expectEqual(@as(u8, 0), fake.create_count);
}

test "missing and malformed credentials return a Bearer challenge" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    var fake: FakeIntake = .{};
    const missing_event =
        "{\"version\":\"2.0\",\"routeKey\":\"$default\",\"headers\":{}}";
    const missing_response = handleInvocationForTest(
        std.testing.allocator,
        missing_event,
        .{},
        .{},
        &environment,
        &fake,
        1000,
    );
    defer std.testing.allocator.free(missing_response);
    try expectUnauthorized(missing_response);

    const malformed_values = [_][]const u8{
        "",
        "Bearer",
        "Bearer ",
        "Basic token",
        "Bearertoken",
        "Bearer token extra",
        "Bearer\\ttoken",
    };
    for (malformed_values) |value| {
        const event = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"headers\":{{\"Authorization\":\"{s}\"}}}}",
            .{value},
        );
        defer std.testing.allocator.free(event);
        const response = handleInvocationForTest(
            std.testing.allocator,
            event,
            .{},
            .{},
            &environment,
            &fake,
            1000,
        );
        defer std.testing.allocator.free(response);
        try expectUnauthorized(response);
    }

    const duplicate_event =
        "{\"headers\":{\"Authorization\":\"Bearer one\"," ++
        "\"authorization\":\"Bearer two\"}}";
    const duplicate_response = handleInvocationForTest(
        std.testing.allocator,
        duplicate_event,
        .{},
        .{},
        &environment,
        &fake,
        1000,
    );
    defer std.testing.allocator.free(duplicate_response);
    try expectUnauthorized(duplicate_response);
    try std.testing.expectEqual(@as(u8, 0), fake.create_count);
}

test "wrong, expired, and legacy tokens return a sanitized unauthorized response" {
    const wrong_token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x52,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(wrong_token);
    const expired_token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x51,
        .now = 1000,
        .ttl_seconds = 1,
    });
    defer std.testing.allocator.free(expired_token);
    const legacy_token = try bearer_auth.testing.sign_token(
        0x51,
        "{\"sub\":\"lambda-test-user\",\"exp\":1100}",
    );
    defer std.testing.allocator.free(legacy_token);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x51);
    try put_test_queue_url(&environment, "echo");
    var fake: FakeIntake = .{};

    const input = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
        "\"name\":\"echo\",\"body\":null}";
    const tokens = [_][]const u8{ wrong_token, expired_token, legacy_token };
    for (tokens) |token| {
        const event = try http_test.aws_event(std.testing.allocator, .{
            .method = .POST,
            .token = token,
            .body = input,
        });
        defer std.testing.allocator.free(event);
        const response = handleInvocationForTest(
            std.testing.allocator,
            event,
            .{},
            .{},
            &environment,
            &fake,
            1001,
        );
        defer std.testing.allocator.free(response);
        try expectUnauthorized(response);
        try expectNotContains(response, token);
    }
    try std.testing.expectEqual(@as(u8, 0), fake.create_count);
    try std.testing.expectEqual(@as(u8, 0), fake.send_count);
}

test "Intake checks fractional token expiry and stores Operation times in seconds" {
    const allocator = std.testing.allocator;
    const token = try bearer_auth.testing.sign_token(
        0x54,
        "{\"sub\":\"lambda-test-user\",\"exp\":\"1969-12-31T23:46:40.125-00:30\"}",
    );
    defer allocator.free(token);
    const event = try http_test.aws_event(allocator, .{
        .method = .POST,
        .token = token,
        .body = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"name\":\"echo\",\"body\":null}",
    });
    defer allocator.free(event);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x54);
    try put_test_queue_url(&environment, "echo");
    var fake: FakeIntake = .{};
    const intake = IntakeAdapter.init(std.testing.io, &fake);
    const deadline_ns = 1_000_125_000_000;
    const rejected = handleInvocation(
        allocator,
        event,
        &environment,
        intake,
        .fromNanoseconds(deadline_ns),
    );
    defer allocator.free(rejected);
    try expectUnauthorized(rejected);
    try std.testing.expectEqual(0, fake.create_count);
    try std.testing.expectEqual(0, fake.send_count);

    const accepted = handleInvocation(
        allocator,
        event,
        &environment,
        intake,
        .fromNanoseconds(deadline_ns - 1),
    );
    defer allocator.free(accepted);
    try expectContains(accepted, "\"statusCode\":200");
    try std.testing.expectEqual(1, fake.create_count);
    try std.testing.expectEqual(1, fake.send_count);
    try std.testing.expectEqual(@as(operation.UnixSeconds, 1000), fake.last_updated.?);
}

test "missing and invalid public key configuration return sanitized errors" {
    const token = try bearer_auth.testing.issue_token(std.testing.allocator, .{
        .seed_byte = 0x61,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer std.testing.allocator.free(token);
    const event = try testAuthorizationEvent(
        std.testing.allocator,
        "Authorization",
        "Bearer",
        token,
    );
    defer std.testing.allocator.free(event);
    var fake: FakeIntake = .{};

    var missing_environment = std.process.Environ.Map.init(std.testing.allocator);
    defer missing_environment.deinit();
    const missing_response = handleInvocationForTest(
        std.testing.allocator,
        event,
        .{},
        .{},
        &missing_environment,
        &fake,
        1000,
    );
    defer std.testing.allocator.free(missing_response);
    try expectInternalServerError(missing_response);

    const key_marker = "invalid-public-key-marker";
    var invalid_environment = std.process.Environ.Map.init(std.testing.allocator);
    defer invalid_environment.deinit();
    try invalid_environment.put("PASETO_PUBLIC_KEY", key_marker);
    const invalid_response = handleInvocationForTest(
        std.testing.allocator,
        event,
        .{},
        .{},
        &invalid_environment,
        &fake,
        1000,
    );
    defer std.testing.allocator.free(invalid_response);
    try expectInternalServerError(invalid_response);
    try expectNotContains(invalid_response, key_marker);
    try expectNotContains(invalid_response, token);
    try std.testing.expectEqual(@as(u8, 0), fake.create_count);
}

test "internal failures return only the static sanitized response" {
    const event_marker = "malformed-event-marker";
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    var fake: FakeIntake = .{};
    const malformed_response = handleInvocationForTest(
        std.testing.allocator,
        "{\"headers\":" ++ event_marker,
        .{},
        .{},
        &environment,
        &fake,
        1000,
    );
    defer std.testing.allocator.free(malformed_response);
    try expectInternalServerError(malformed_response);
    try expectNotContains(malformed_response, event_marker);

    var failing_allocator = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    const allocation_response = handleInvocationForTest(
        failing_allocator.allocator(),
        "{}",
        .{},
        .{},
        &environment,
        &fake,
        1000,
    );
    try std.testing.expectEqualStrings(
        internal_server_error_response,
        allocation_response,
    );
    try std.testing.expectEqual(@as(u8, 0), fake.create_count);
}

fn testAuthorizationEvent(
    allocator: std.mem.Allocator,
    header_name: []const u8,
    scheme: []const u8,
    token: []const u8,
) ![]u8 {
    return test_authorization_request_event(
        allocator,
        .GET,
        header_name,
        scheme,
        token,
        null,
    );
}

fn test_authorization_request_event(
    allocator: std.mem.Allocator,
    method: std.http.Method,
    header_name: []const u8,
    scheme: []const u8,
    token: []const u8,
    body: ?[]const u8,
) ![]u8 {
    std.debug.assert(header_name.len > 0);
    std.debug.assert(scheme.len > 0);
    std.debug.assert(token.len > 0);

    var event: std.Io.Writer.Allocating = .init(allocator);
    errdefer event.deinit();
    try event.writer.writeAll("{\"version\":\"2.0\",\"routeKey\":\"$default\",");
    try event.writer.writeAll("\"headers\":{");
    try std.json.Stringify.encodeJsonString(header_name, .{}, &event.writer);
    try event.writer.writeByte(':');
    try event.writer.writeByte('"');
    try event.writer.writeAll(scheme);
    try event.writer.writeByte(' ');
    try event.writer.writeAll(token);
    try event.writer.writeByte('"');
    try event.writer.writeAll("},\"requestContext\":{\"http\":{\"method\":");
    try std.json.Stringify.encodeJsonString(@tagName(method), .{}, &event.writer);
    try event.writer.writeAll("}}");
    if (body) |value| {
        try event.writer.writeAll(",\"body\":");
        try std.json.Stringify.encodeJsonString(value, .{}, &event.writer);
    }
    try event.writer.writeByte('}');
    std.debug.assert(event.written().len > token.len);
    std.debug.assert(event.written().len > header_name.len);
    return event.toOwnedSlice();
}

fn expectUnauthorized(response: []const u8) !void {
    try std.testing.expectEqualStrings(
        "{\"statusCode\":401,\"headers\":{\"Content-Type\":\"" ++ content_type_text ++
            "\",\"WWW-Authenticate\":\"Bearer\"},\"body\":\"Unauthorized\\n\"}",
        response,
    );
}

fn expectBadRequest(response: []const u8) !void {
    try std.testing.expectEqualStrings(
        "{\"statusCode\":400,\"headers\":{\"Content-Type\":\"" ++ content_type_text ++
            "\"},\"body\":\"Bad Request\\n\"}",
        response,
    );
}

fn expectConflict(response: []const u8) !void {
    try std.testing.expectEqualStrings(
        "{\"statusCode\":409,\"headers\":{\"Content-Type\":\"" ++ content_type_text ++
            "\"},\"body\":\"Conflict\\n\"}",
        response,
    );
}

fn expectMethodNotAllowed(response: []const u8) !void {
    try std.testing.expectEqualStrings(
        "{\"statusCode\":405,\"headers\":{\"Content-Type\":\"" ++ content_type_text ++
            "\",\"Allow\":\"POST\"},\"body\":\"Method Not Allowed\\n\"}",
        response,
    );
}

fn expectInternalServerError(response: []const u8) !void {
    try std.testing.expectEqualStrings(internal_server_error_response, response);
}

fn expectServiceUnavailable(response: []const u8) !void {
    try std.testing.expectEqualStrings(
        "{\"statusCode\":503,\"headers\":{\"Content-Type\":\"" ++ content_type_text ++
            "\"},\"body\":\"Service Unavailable\\n\"}",
        response,
    );
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) == null);
}

test "public intake preserves the 4 KiB cap and rejects internal routing metadata" {
    const allocator = std.testing.allocator;
    const token = try bearer_auth.testing.issue_token(allocator, .{
        .seed_byte = 0x43,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer allocator.free(token);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x43);
    try put_test_queue_url(&environment, "echo");
    const prefix = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"name\":\"echo\",\"body\":";
    const cases = [_]struct { input: []const u8, accepted: bool }{
        .{ .input = prefix ++ "\"" ++ &@as([4094]u8, @splat('x')) ++ "\"}", .accepted = true },
        .{ .input = prefix ++ "\"" ++ &@as([4095]u8, @splat('x')) ++ "\"}", .accepted = false },
        .{ .input = prefix ++ "{},\"result_queue\":\"https://sqs.example.invalid/internal\"}", .accepted = false },
        .{ .input = prefix ++ "{},\"tenant\":\"spoofed\"}", .accepted = false },
        .{ .input = prefix ++ "{},\"context\":null}", .accepted = false },
        .{ .input = prefix ++ "{},\"processor_grants\":[\"caller\"]}", .accepted = false },
    };
    for (cases) |case| {
        var fake: FakeIntake = .{};
        var fixture = try http_test.Request.init(allocator, .{
            .method = .POST,
            .header_name = "Authorization",
            .scheme = "Bearer",
            .token = token,
            .body = case.input,
        });
        defer fixture.deinit(allocator);
        var response = handle_http(
            allocator,
            &fixture.request,
            &environment,
            IntakeAdapter.init(std.testing.io, &fake),
            bearer_auth.testing.timestamp(1000),
            .{},
        );
        defer response.deinit();
        if (case.accepted) {
            try std.testing.expectEqual(std.http.Status.ok, response.status);
            try std.testing.expectEqual(@as(u8, 1), fake.send_count);
            try expectNotContains(fake.lastMessage(), "result_queue");
        } else {
            try http_test.expect_text_response(
                .bad_request,
                bad_request_body,
                &response,
            );
            try std.testing.expectEqual(@as(u8, 0), fake.create_count);
            try std.testing.expectEqual(@as(u8, 0), fake.send_count);
        }
    }
}

test "structured intake summaries preserve HTTP decisions and ignore observer failures" {
    const cases = [_]struct { create_error: ?anyerror = null, send_error: ?anyerror = null, status: u16, outcome: []const u8, stage: []const u8 }{
        .{ .status = 200, .outcome = "accepted", .stage = "publish" },
        .{ .create_error = error.OperationConflict, .status = 409, .outcome = "conflict", .stage = "persist_create" },
        .{ .create_error = error.AWSFailure, .status = 500, .outcome = "failed", .stage = "persist_create" },
        .{ .send_error = error.AWSFailure, .status = 503, .outcome = "failed", .stage = "publish" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var observer = logging.TestObserver.init(arena.allocator());
        observer.fail = true;
        var backend: FakeIntake = .{ .create_error = case.create_error, .send_error = case.send_error };
        const response = try test_support.submit(arena.allocator(), &.{
            .input = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"name\":\"TigerBeetle\",\"body\":null}",
            .subject = "tenant-a",
            .logger = observer.logger(),
        }, &backend);
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), response, .{});
        try std.testing.expectEqual(@as(i64, case.status), parsed.value.object.get("statusCode").?.integer);
        try std.testing.expectEqual(@as(usize, 1), observer.records.items.len);
        const record = observer.records.items[0];
        try std.testing.expectEqualStrings(case.outcome, record.outcome);
        try std.testing.expectEqualStrings(case.stage, record.stage);
        try std.testing.expectEqual(@as(?u16, case.status), record.http_status);
        try std.testing.expectEqualStrings("00112233-4455-6677-8899-aabbccddeeff", record.operation_id.?);
        try std.testing.expect(record.result_type == null);
        try std.testing.expectEqual(@as(u8, if (case.create_error == null) 1 else 0), backend.send_count);
    }
}

test "intake matching completed retries log the saved outcome without publication" {
    for ([_]operation.Completion{ .{ .success = .{ .bool = true } }, .{ .failure = .{ .bool = false } } }) |completion| {
        var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer storage.deinit();
        const arena = storage.allocator();
        var observer = logging.TestObserver.init(arena);
        var backend: FakeIntake = .{ .response = .{
            .id = 1,
            .tenant = "tenant-a",
            .name = "TigerBeetle",
            .state = .{ .completed = completion },
            .last_updated = 1,
            .expires_at = 86401,
            .hash = @splat(0),
        } };
        _ = try test_support.submit(arena, &.{
            .input = "{\"id\":\"00000000-0000-0000-0000-000000000001\",\"name\":\"TigerBeetle\",\"body\":null}",
            .subject = "tenant-a",
            .logger = observer.logger(),
        }, &backend);
        try std.testing.expectEqual(@as(u8, 0), backend.send_count);
        try std.testing.expectEqual(@as(usize, 1), observer.records.items.len);
        const record = observer.records.items[0];
        try std.testing.expectEqualStrings("winner_observed", record.outcome);
        try std.testing.expectEqualStrings(logging.result_type(&completion), record.result_type.?);
        try std.testing.expectEqual(@as(?u16, 200), record.http_status);
    }
}

test "intake metrics distinguish publishes, write faults, publish faults, and conflicts" {
    const cases = [_]struct {
        create_error: ?anyerror = null,
        send_error: ?anyerror = null,
        metric: ?[]const u8,
        status: i64,
    }{
        .{ .metric = "QueuePublishes", .status = 200 },
        .{ .metric = "IntakeFaults", .status = 500, .create_error = error.AWSFailure },
        .{ .metric = "IntakeFaults", .status = 503, .send_error = error.AWSFailure },
        .{ .metric = null, .status = 409, .create_error = error.OperationConflict },
    };
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    for (cases) |case| {
        var metrics: logging.metrics.TestObserver = .{ .arena = arena, .fail = true };
        var backend: FakeIntake = .{ .create_error = case.create_error, .send_error = case.send_error };
        const input =
            \\{"id":"00112233-4455-6677-8899-aabbccddeeff","name":"CustomOperation","body":{}}
        ;
        const response = try test_support.submit(arena, &.{
            .input = input,
            .subject = "tenant-a",
            .operation_name = "CustomOperation",
            .logger = .{ .metrics = metrics.sink() },
        }, &backend);
        const http_response = try std.json.parseFromSliceLeaky(std.json.Value, arena, response, .{});
        try std.testing.expectEqual(case.status, http_response.object.get("statusCode").?.integer);
        try std.testing.expectEqual(1 + @as(usize, @intFromBool(case.metric != null)), metrics.records.items.len);
        const http_metric = metrics.records.items[metrics.records.items.len - 1];
        try std.testing.expectEqual(1, http_metric.get("HttpResponses").?.integer);
        try std.testing.expectEqualStrings(switch (case.status) {
            200 => "2xx",
            409 => "4xx",
            else => "5xx",
        }, http_metric.get("StatusClass").?.string);
        if (case.metric) |metric| {
            try std.testing.expectEqual(1, metrics.records.items[0].get(metric).?.integer);
        }
    }
}

test "runtime integration: authenticated intake persists and publishes through the event loop" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const runtime = @import("runtime_test_support");
    var fixture: runtime.Fixture = .{};
    defer fixture.deinit();
    const allocator = fixture.allocator();
    const input =
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
        "\"name\":\"TigerBeetle\",\"body\":true}";
    // The private handler uses the runtime clock, so fixed-time tokens are invalid here.
    const token = try bearer_auth.testing.issue_token(allocator, .{
        .seed_byte = 0x62,
        .now = std.Io.Clock.real.now(std.testing.io).toSeconds(),
        .ttl_seconds = 300,
    });
    var encoded: [std.base64.standard.Encoder.calcSize(input.len)]u8 = undefined;
    const event = try http_test.aws_event(allocator, .{
        .token = token,
        .body = std.base64.standard.Encoder.encode(&encoded, input),
        .base64 = true,
        .origin = "https://app.example.test",
    });
    const unauthorized = try http_test.aws_event(allocator, .{
        .body = "!",
        .base64 = true,
        .origin = "https://app.example.test",
    });
    const malformed = try http_test.aws_event(allocator, .{
        .token = token,
        .body = "!",
        .base64 = true,
    });
    try fixture.init(&.{
        .{ .request_id = "intake-invalid-event", .payload = "{" },
        .{ .request_id = "intake-unauthorized", .payload = unauthorized },
        .{ .request_id = "intake-invalid-base64", .payload = malformed },
        .{ .request_id = "intake-1", .invocation_id = "intake-attempt-1", .payload = event },
    });
    try bearer_auth.testing.put_public_key(&fixture.tester.env_map, 0x62);
    try fixture.tester.env_map.put("TigerBeetleQueue", test_queue_url);
    var fake: FakeIntake = .{};
    installRuntimeIntakeAdapter(IntakeAdapter.init(std.testing.io, &fake));
    defer uninstallRuntimeIntakeAdapter();

    try fixture.run_handler(.{}, handler);
    for ([_]u16{ 500, 401, 400 }, 0..) |status, index| {
        const envelope = try std.json.parseFromSlice(
            std.json.Value,
            allocator,
            (try fixture.tester.post(index)).body,
            .{},
        );
        defer envelope.deinit();
        try std.testing.expectEqual(
            @as(i64, status),
            envelope.value.object.get("statusCode").?.integer,
        );
    }
    try fixture.tester.expectPath(3, "/2018-06-01/runtime/invocation/intake-1/response");
    const output = try runtime.http_body(allocator, &fixture.tester, 3, 200);
    try std.testing.expectEqualStrings("SUBMITTED", output.object.get("state").?.string);
    try std.testing.expectEqualStrings(
        "00112233-4455-6677-8899-aabbccddeeff",
        output.object.get("id").?.string,
    );
    try std.testing.expectEqualStrings("lambda-test-user", output.object.get("tenant").?.string);
    try std.testing.expectEqualStrings("TigerBeetle", output.object.get("name").?.string);
    try std.testing.expectEqual(fake.last_updated.?, output.object.get("last_updated").?.integer);
    try std.testing.expectEqual(fake.last_expires_at.?, output.object.get("expires_at").?.integer);
    const expected_hash = std.fmt.bytesToHex(fake.last_hash.?, .lower);
    try std.testing.expectEqualStrings(&expected_hash, output.object.get("hash").?.string);
    try std.testing.expectEqual(@as(u8, 1), fake.create_count);
    try std.testing.expectEqual(@as(u8, 1), fake.send_count);
    try std.testing.expectEqualStrings(test_queue_url, fake.lastQueueURL());
    try std.testing.expectEqualStrings("true", fake.lastBody());
    const message = try processor_message.decode(allocator, fake.lastMessage());
    try std.testing.expectEqual(fake.last_id, message.operation_id);
    try std.testing.expectEqualStrings(fake.lastTenant(), message.tenant);
    try std.testing.expect(message.body.bool);
    try std.testing.expect(message.context == .null);
    try std.testing.expectEqual(null, message.result_queue);
}

test "named HTTP API routes and Function URL events submit equivalent plain and base64 input" {
    const allocator = std.testing.allocator;
    const token = try bearer_auth.testing.issue_token(allocator, .{
        .seed_byte = 0x43,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer allocator.free(token);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x43);
    try put_test_queue_url(&environment, "echo");
    const input = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"name\":\"echo\"," ++
        "\"body\": { \"message\" : \"hello\", \"count\": 2 }}";
    var encoded: [std.base64.standard.Encoder.calcSize(input.len)]u8 = undefined;
    const base64 = std.base64.standard.Encoder.encode(&encoded, input);
    for ([_]?[]const u8{ "POST /operations", null }) |route| {
        for ([_]bool{ false, true }) |is_base64| {
            const event = try http_test.aws_event(allocator, .{
                .route = route,
                .token = token,
                .body = if (is_base64) base64 else input,
                .base64 = is_base64,
                .content_type = "text/plain",
            });
            defer allocator.free(event);
            var fake: FakeIntake = .{};
            const response = handleInvocationForTest(
                allocator,
                event,
                .{},
                .{},
                &environment,
                &fake,
                1000,
            );
            defer allocator.free(response);
            try expectContains(response, "\"statusCode\":200");
            try expectContains(
                response,
                "471493bf210a9c6922a2f0870d05a655ba9f859bffecd57972ebfe39863b672c",
            );
            try std.testing.expectEqualStrings(
                "{\"message\":\"hello\",\"count\":2}",
                fake.lastBody(),
            );
            try std.testing.expectEqual(@as(u8, 1), fake.send_count);
        }
    }
}

test "transport body materialization is deferred beyond authentication and method rejection" {
    const allocator = std.testing.allocator;
    const token = try bearer_auth.testing.issue_token(allocator, .{
        .seed_byte = 0x43,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer allocator.free(token);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x43);
    for ([_]std.http.Method{ .POST, .GET }) |method| {
        const event = try http_test.aws_event(allocator, .{
            .method = method,
            .token = if (method == .GET) token else null,
            .body = &@as([32768]u8, @splat('!')),
            .base64 = true,
        });
        defer allocator.free(event);
        // Enough for metadata, but not a body-sized allocation (even while unescaping JSON).
        var buffer: [8192]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        var transport = try aws_http.Request.parse(fixed.allocator(), event);
        defer transport.deinit();
        const request = transport.application_request();
        var fake: FakeIntake = .{};
        var response = handle_http(
            allocator,
            &request,
            &environment,
            IntakeAdapter.init(std.testing.io, &fake),
            bearer_auth.testing.timestamp(1000),
            .{},
        );
        defer response.deinit();
        try std.testing.expectEqual(
            if (method == .GET) std.http.Status.method_not_allowed else .unauthorized,
            response.status,
        );
        try std.testing.expectEqual(@as(u8, 0), fake.create_count);
    }
}

test "base64 errors missing bodies and ambiguous credentials preserve rejection precedence" {
    const allocator = std.testing.allocator;
    const token = try bearer_auth.testing.issue_token(allocator, .{
        .seed_byte = 0x43,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer allocator.free(token);
    const combined = try std.fmt.allocPrint(allocator, "{s},Bearer {s}", .{ token, token });
    defer allocator.free(combined);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x43);
    const cases = [_]struct {
        method: std.http.Method = .POST,
        token: ?[]const u8,
        body: ?[]const u8 = "!bad-base64",
        status: i64,
    }{
        .{ .token = null, .status = 401 },
        .{ .token = combined, .status = 401 },
        .{ .method = .GET, .token = token, .status = 405 },
        .{ .token = token, .status = 400 },
        .{ .token = token, .body = "YQ=", .status = 400 },
        .{ .token = token, .body = "____", .status = 400 },
        .{ .token = token, .body = null, .status = 400 },
    };
    for (cases) |case| {
        const event = try http_test.aws_event(allocator, .{
            .method = case.method,
            .token = case.token,
            .body = case.body,
            .base64 = true,
        });
        defer allocator.free(event);
        var fake: FakeIntake = .{};
        const response = handleInvocationForTest(
            allocator,
            event,
            .{},
            .{},
            &environment,
            &fake,
            1000,
        );
        defer allocator.free(response);
        const outer = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
        defer outer.deinit();
        try std.testing.expectEqual(
            case.status,
            outer.value.object.get("statusCode").?.integer,
        );
        try std.testing.expectEqual(@as(u8, 0), fake.create_count);
    }
}

test "plain and base64 transport preserve serialized Operation Body bounds and validation" {
    const allocator = std.testing.allocator;
    const token = try bearer_auth.testing.issue_token(allocator, .{
        .seed_byte = 0x43,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer allocator.free(token);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x43);
    try put_test_queue_url(&environment, "echo");
    const prefix = "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"name\":\"echo\",\"body\":";
    const escaped = std.mem.asBytes(&@as([682][6]u8, @splat("\\u0061".*)));
    const cases = [_]struct { input: []const u8, status: i64 }{
        .{ .input = prefix ++ "\"" ++ &@as([4094]u8, @splat('x')) ++ "\"}", .status = 200 },
        .{ .input = prefix ++ "\"" ++ &@as([4095]u8, @splat('x')) ++ "\"}", .status = 400 },
        .{ .input = prefix ++ "[" ++ &@as([4093]u8, @splat(' ')) ++ "0]}", .status = 200 },
        .{ .input = prefix ++ "[" ++ &@as([4094]u8, @splat(' ')) ++ "0]}", .status = 400 },
        .{ .input = prefix ++ "\"" ++ escaped ++ "xx\"}", .status = 200 },
        .{ .input = prefix ++ "\"" ++ escaped ++ "xxx\"}", .status = 400 },
        .{ .input = prefix ++ "{\"x\":1,\"\\u0078\":2}}", .status = 400 },
        .{ .input = " \n" ++ prefix ++ " true }\t\n", .status = 200 },
    };
    for (cases) |case| {
        const encoded = try allocator.alloc(
            u8,
            std.base64.standard.Encoder.calcSize(case.input.len),
        );
        defer allocator.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, case.input);
        for ([_]bool{ false, true }) |is_base64| {
            const event = try http_test.aws_event(allocator, .{
                .token = token,
                .body = if (is_base64) encoded else case.input,
                .base64 = is_base64,
            });
            defer allocator.free(event);
            var fake: FakeIntake = .{};
            const response = handleInvocationForTest(
                allocator,
                event,
                .{},
                .{},
                &environment,
                &fake,
                1000,
            );
            defer allocator.free(response);
            const outer = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
            defer outer.deinit();
            try std.testing.expectEqual(
                case.status,
                outer.value.object.get("statusCode").?.integer,
            );
            try std.testing.expectEqual(@as(u8, if (case.status == 200) 1 else 0), fake.send_count);
        }
    }
}

test "AWS adaptation releases allocations across parse decode and response encoding failures" {
    const event = try http_test.aws_event(std.testing.allocator, .{
        .body = "e30=",
        .base64 = true,
    });
    defer std.testing.allocator.free(event);
    const Case = struct {
        fn run(allocator: Allocator, input: []const u8) !void {
            var transport = try aws_http.Request.parse(allocator, input);
            defer transport.deinit();
            const request = transport.application_request();
            const body = (try request.read_body(allocator)).?;
            try std.testing.expectEqualStrings("{}", body);
            const encoded = aws_http.encode_response(allocator, &.{
                .status = .ok,
                .headers = &.{},
                .body = body,
            }) catch |err| switch (err) {
                // The pinned writer maps allocation failure to WriteFailed.
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            };
            defer allocator.free(encoded);
            try std.testing.expectEqualStrings("{\"statusCode\":200,\"body\":\"{}\"}", encoded);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{event});
}

test "AWS adaptation preserves duplicate decoded Authorization keys for rejection" {
    const allocator = std.testing.allocator;
    const token = try bearer_auth.testing.issue_token(allocator, .{
        .seed_byte = 0x43,
        .now = 1000,
        .ttl_seconds = 60,
    });
    defer allocator.free(token);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try bearer_auth.testing.put_public_key(&environment, 0x43);
    for ([_][]const u8{ "Authorization", "authorization", "\\u0041uthorization" }) |key| {
        const event = try std.fmt.allocPrint(
            allocator,
            "{{\"version\":\"2.0\",\"routeKey\":\"POST /operations\",\"headers\":{{" ++
                "\"Authorization\":\"Bearer {s}\",\"{s}\":\"Bearer {s}\"}}," ++
                "\"requestContext\":{{\"http\":{{\"method\":\"POST\"}}}}," ++
                "\"body\":\"!\",\"isBase64Encoded\":true}}",
            .{ token, key, token },
        );
        defer allocator.free(event);
        var fake: FakeIntake = .{};
        const response = handleInvocationForTest(
            allocator,
            event,
            .{},
            .{},
            &environment,
            &fake,
            1000,
        );
        defer allocator.free(response);
        try expectUnauthorized(response);
        try std.testing.expectEqual(@as(u8, 0), fake.create_count);
    }
}
