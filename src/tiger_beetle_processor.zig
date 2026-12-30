const std = @import("std");
const aws = @import("aws");
const lambda = @import("aws-lambda");
const processor_message = @import("processor_message");
const operation = @import("operation");
const logging = @import("outcome_log");
const observability = @import("operation_observability");
const component = "tigerbeetle_executor";
const sqs_queue = @import("sqs_queue");
const tigerbeetle = @import("tigerbeetle");

pub const std_options: std.Options = .{
    .log_scope_levels = &.{
        .{
            .scope = .tiger_beetle_processor,
            .level = .debug,
        },
        .{
            .scope = .aws_sdk,
            .level = .debug,
        },
    },
};

const Allocator = std.mem.Allocator;
const runtime_tests_enabled = if (@import("builtin").is_test)
    @import("runtime_test_options").enabled
else
    false;
const tigerbeetle_addresses_default = "10.200.0.2:3000";
const tigerbeetle_addresses_size_max = 4096;
const tigerbeetle_cluster_id_default = "0";
const log = std.log.scoped(.tiger_beetle_processor);

comptime {
    std.debug.assert(processor_message.encoded_size_max < 1024 * 1024);
    std.debug.assert(processor_message.queue_url_size_max == sqs_queue.queue_url_size_max);
    std.debug.assert(tigerbeetle_addresses_default.len > 0);
    std.debug.assert(tigerbeetle_addresses_default.len <= tigerbeetle_addresses_size_max);
}

var runtime_invocation: ?RuntimeInvocation = null;

const RuntimeInvocation = struct {
    execution: ExecutionAdapter,
    publisher: CompletionPublisher,
    batch_size: usize,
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

    installRuntimeAdapters(.{
        .execution = ExecutionAdapter.init(&resources),
        .publisher = CompletionPublisher.init(&resources, resources.completion_queue.queue_url),
        .batch_size = resources.batch_size,
    });
    defer uninstallRuntimeAdapters();
    lambda.handle(init, handler, .{});
}

fn handler(ctx: lambda.Context, event: []const u8) ![]const u8 {
    const invocation = runtime_invocation orelse return error.ExecutionNotInitialized;
    var publisher = invocation.publisher;
    if (ctx.request.deadline_ms != 0) {
        publisher.deadline = .{ .io = ctx.io, .timestamp_ms = ctx.request.deadline_ms };
    }
    const env = @field(ctx, "_").kv;
    publisher.origin_timestamp_attribute = env.get("ORIGIN_TIMESTAMP_ATTRIBUTE");
    return handle_invocation_observed(ctx.arena, ctx.gpa, event, invocation.execution, publisher, invocation.batch_size, .{
        .request_id = ctx.request.id,
        .metrics = logging.metrics.Sink.runtime(ctx.io, env),
    });
}

const RuntimeResources = struct {
    batch_size: usize,
    config: aws.Config,
    completion_queue: sqs_queue.Queue,
    tigerbeetle_client: *tigerbeetle.Client,

    fn init(resources: *RuntimeResources, process_init: std.process.Init) !void {
        resources.batch_size = try sqs_queue.configured_batch_size(process_init.environ_map);
        const tigerbeetle_config = tigerbeetleConfiguration(process_init.environ_map) catch {
            return error.TigerBeetleConfigurationFailure;
        };

        resources.config = aws.Config.load(
            process_init.gpa,
            process_init.io,
            process_init.environ_map,
            sqs_queue.aws_options(null),
        ) catch return error.AWSConfigurationFailure;
        errdefer resources.config.deinit();

        sqs_queue.Queue.init(
            &resources.completion_queue,
            process_init.gpa,
            &resources.config,
            process_init.environ_map,
            "COMPLETION_QUEUE_URL",
        ) catch return error.CompletionQueueConfigurationFailure;
        errdefer resources.completion_queue.deinit();

        resources.tigerbeetle_client = tigerbeetle.Client.create(
            process_init.gpa,
            process_init.io,
            tigerbeetle_config.cluster_id,
            tigerbeetle_config.addresses,
        ) catch return error.TigerBeetleInitializationFailure;
    }

    fn deinit(resources: *RuntimeResources) void {
        resources.tigerbeetle_client.destroy();
        resources.completion_queue.deinit();
        resources.config.deinit();
        resources.* = undefined;
    }

    fn createAccounts(
        resources: *RuntimeResources,
        accounts: []const tigerbeetle.Account,
        output: []tigerbeetle.CreateAccountResult,
    ) !usize {
        return resources.tigerbeetle_client.createAccounts(accounts, output);
    }

    fn createTransfers(
        resources: *RuntimeResources,
        transfers: []const tigerbeetle.Transfer,
        output: []tigerbeetle.CreateTransferResult,
    ) !usize {
        return resources.tigerbeetle_client.createTransfers(transfers, output);
    }

    fn lookupAccounts(
        resources: *RuntimeResources,
        ids: []const u128,
        output: []tigerbeetle.Account,
    ) !usize {
        return resources.tigerbeetle_client.lookupAccounts(ids, output);
    }

    fn send_completions(
        resources: *RuntimeResources,
        _: Allocator,
        batch: *Batch,
        logger: logging.Logger,
        result: *Batch.Result,
    ) !void {
        resources.completion_queue.sender.send_batch(batch, logger, result);
    }
};

const TigerBeetleConfiguration = struct {
    cluster_id: u128,
    addresses: []const u8,
};

fn tigerbeetleConfiguration(
    environment: *const std.process.Environ.Map,
) !TigerBeetleConfiguration {
    const cluster_id_raw = environment.get("TIGERBEETLE_CLUSTER_ID") orelse
        tigerbeetle_cluster_id_default;
    if (cluster_id_raw.len == 0) return error.InvalidConfiguration;
    for (cluster_id_raw) |character| {
        if (!std.ascii.isDigit(character)) return error.InvalidConfiguration;
    }
    const cluster_id = std.fmt.parseInt(u128, cluster_id_raw, 10) catch {
        return error.InvalidConfiguration;
    };

    const addresses = environment.get("TIGERBEETLE_ADDRESSES") orelse
        tigerbeetle_addresses_default;
    if (addresses.len == 0) return error.InvalidConfiguration;
    if (addresses.len > tigerbeetle_addresses_size_max) return error.InvalidConfiguration;
    for (addresses) |character| {
        if (std.ascii.isWhitespace(character)) return error.InvalidConfiguration;
    }

    return .{ .cluster_id = cluster_id, .addresses = addresses };
}

const CreateOutcome = union(enum) {
    accepted,
    rejected: u32,
};

const ExecutionAdapter = struct {
    context: *anyopaque,
    create_accounts_fn: *const fn (
        *anyopaque,
        []const tigerbeetle.Account,
        []tigerbeetle.CreateAccountResult,
    ) anyerror!usize,
    create_transfers_fn: *const fn (
        *anyopaque,
        []const tigerbeetle.Transfer,
        []tigerbeetle.CreateTransferResult,
    ) anyerror!usize,
    lookup_accounts_fn: *const fn (*anyopaque, []const u128, []tigerbeetle.Account) anyerror!usize,

    fn init(pointer: anytype) ExecutionAdapter {
        const Pointer = @TypeOf(pointer);
        const pointer_info = @typeInfo(Pointer);
        comptime std.debug.assert(pointer_info == .pointer);
        comptime std.debug.assert(pointer_info.pointer.size == .one);
        const Adapter = struct {
            fn createAccounts(
                context: *anyopaque,
                input: []const tigerbeetle.Account,
                output: []tigerbeetle.CreateAccountResult,
            ) anyerror!usize {
                const self: Pointer = @ptrCast(@alignCast(context));
                return self.createAccounts(input, output);
            }
            fn createTransfers(
                context: *anyopaque,
                input: []const tigerbeetle.Transfer,
                output: []tigerbeetle.CreateTransferResult,
            ) anyerror!usize {
                const self: Pointer = @ptrCast(@alignCast(context));
                return self.createTransfers(input, output);
            }
            fn lookupAccounts(
                context: *anyopaque,
                input: []const u128,
                output: []tigerbeetle.Account,
            ) anyerror!usize {
                const self: Pointer = @ptrCast(@alignCast(context));
                return self.lookupAccounts(input, output);
            }
        };
        return .{
            .context = pointer,
            .create_accounts_fn = Adapter.createAccounts,
            .create_transfers_fn = Adapter.createTransfers,
            .lookup_accounts_fn = Adapter.lookupAccounts,
        };
    }
    fn createAccounts(
        execution: ExecutionAdapter,
        input: []const tigerbeetle.Account,
        output: []tigerbeetle.CreateAccountResult,
    ) !usize {
        std.debug.assert(input.len > 0);
        std.debug.assert(output.len >= input.len);
        return execution.create_accounts_fn(execution.context, input, output);
    }
    fn createTransfers(
        execution: ExecutionAdapter,
        input: []const tigerbeetle.Transfer,
        output: []tigerbeetle.CreateTransferResult,
    ) !usize {
        std.debug.assert(input.len > 0);
        std.debug.assert(output.len >= input.len);
        return execution.create_transfers_fn(execution.context, input, output);
    }
    fn lookupAccounts(
        execution: ExecutionAdapter,
        input: []const u128,
        output: []tigerbeetle.Account,
    ) !usize {
        std.debug.assert(input.len > 0);
        std.debug.assert(output.len >= input.len);
        return execution.lookup_accounts_fn(execution.context, input, output);
    }
};

const Batch = sqs_queue.Batch;
const CompletionPublisher = struct {
    context: *anyopaque,
    default_queue: []const u8,
    deadline: ?struct { io: std.Io, timestamp_ms: u64 } = null,
    origin_timestamp_attribute: ?[]const u8 = null,
    send_fn: *const fn (
        *anyopaque,
        Allocator,
        *Batch,
        logging.Logger,
        *Batch.Result,
    ) anyerror!void,

    fn init(pointer: anytype, default_queue: []const u8) CompletionPublisher {
        const Pointer = @TypeOf(pointer);
        const Adapter = struct {
            fn send(
                context: *anyopaque,
                arena: Allocator,
                batch: *Batch,
                logger: logging.Logger,
                result: *Batch.Result,
            ) !void {
                const self: Pointer = @ptrCast(@alignCast(context));
                return self.send_completions(arena, batch, logger, result);
            }
        };
        return .{ .context = pointer, .default_queue = default_queue, .send_fn = Adapter.send };
    }

    fn time_remaining(self: *const CompletionPublisher) bool {
        const deadline = self.deadline orelse return true;
        const now_ms = std.Io.Clock.real.now(deadline.io).toMilliseconds();
        return now_ms + 1000 < deadline.timestamp_ms;
    }
};

const RecordObservation = struct {
    trace: logging.Context,
    sent_ms: i64 = 0,
};

fn installRuntimeAdapters(invocation: RuntimeInvocation) void {
    std.debug.assert(runtime_invocation == null);
    runtime_invocation = invocation;
}

fn uninstallRuntimeAdapters() void {
    std.debug.assert(runtime_invocation != null);
    runtime_invocation = null;
}

const RecordParseOutcome = union(enum) {
    acknowledged,
    retry,
    valid: processor_message.Message,
};

pub const test_support = if (@import("builtin").is_test) struct {
    pub const CompletionBatch = Batch;
    pub const Logger = logging.Logger;

    pub fn invoke(arena: Allocator, event: []const u8, effects: anytype) ![]const u8 {
        return handleInvocation(
            arena,
            event,
            ExecutionAdapter.init(effects),
            test_publisher(effects),
        );
    }
} else struct {};

fn handleInvocation(
    allocator: Allocator,
    event: []const u8,
    execution: ExecutionAdapter,
    publisher: CompletionPublisher,
) ![]const u8 {
    return handle_invocation_observed(allocator, std.testing.allocator, event, execution, publisher, test_batch_size, .{});
}

fn handle_invocation_observed(
    allocator: Allocator,
    scratch_allocator: Allocator,
    event: []const u8,
    execution: ExecutionAdapter,
    publisher: CompletionPublisher,
    batch_size: usize,
    logger: logging.Logger,
) ![]const u8 {
    std.debug.assert(batch_size > 0);
    var invocation = logging.Context.init(logger, component);
    const delivery = sqs_queue.parse_event(allocator, event) catch |err| {
        invocation.finish(.ERROR, "event_parse", "retry", @errorName(err));
        invocation.emit();
        return err;
    };
    const record_count = @min(delivery.len, batch_size);
    const records = delivery[0..record_count];
    logger.metrics.sqs_batch(component, delivery.len);
    const observations = try allocator.alloc(RecordObservation, record_count);
    defer allocator.free(observations);
    for (records, observations) |*record, *observation| {
        observation.* = .{ .trace = logging.Context.init(logger, component) };
        sqs_queue.set_log_metadata(&observation.trace, record);
        if (publisher.origin_timestamp_attribute) |key| {
            observation.sent_ms = observability.read_origin(
                sqs_queue.string_attribute(record, key),
            ) orelse 0;
        }
        observation.trace.finish(.ERROR, "scratch_allocate", "retry", "OutOfMemory");
    }
    defer for (observations) |*observation| {
        observation.trace.emit();
        observation.trace.emit_record_outcome();
    };
    const retry_records = try allocator.alloc(bool, delivery.len);
    defer allocator.free(retry_records);
    @memset(retry_records[0..record_count], false);
    @memset(retry_records[record_count..], true);
    const failures = try allocator.alloc([]const u8, delivery.len);
    defer allocator.free(failures);
    const result_buffer = try allocator.create([operation.result_size_max]u8);
    defer allocator.destroy(result_buffer);
    var batch: Batch = undefined;
    try batch.init(allocator, record_count);
    defer batch.deinit();
    if (publisher.origin_timestamp_attribute) |key| {
        if (key.len > 0 and key.len <= sqs_queue.attribute_name_size_max) {
            try batch.set_origin(key);
        }
    }
    try execute_and_publish(
        allocator,
        scratch_allocator,
        records,
        retry_records,
        result_buffer,
        &batch,
        execution,
        publisher,
        observations,
        &logger.metrics,
    );
    return encodeFailureResponse(allocator, delivery, retry_records, failures) catch |err| {
        for (observations) |*observation| observation.trace.finish(.ERROR, "response_encode", "retry", @errorName(err));
        return err;
    };
}

fn execute_and_publish(
    allocator: Allocator,
    scratch_allocator: Allocator,
    records: []const lambda.sqs.Message,
    retry_records: []bool,
    result_buffer: *[operation.result_size_max]u8,
    batch: *Batch,
    execution: ExecutionAdapter,
    publisher: CompletionPublisher,
    observations: []RecordObservation,
    metrics: *const logging.metrics.Sink,
) !void {
    const messages = try allocator.alloc(processor_message.Message, records.len);
    defer allocator.free(messages);
    const indexes = try allocator.alloc(usize, records.len);
    defer allocator.free(indexes);
    const plans = try allocator.alloc(?Planning, records.len);
    defer allocator.free(plans);
    @memset(plans, null);
    defer for (plans) |planning| {
        if (planning) |value| if (value == .admitted) {
            allocator.free(value.admitted.commands);
            allocator.free(value.admitted.outcomes);
        };
    };
    const count = prepare_records(
        allocator,
        scratch_allocator,
        records,
        messages,
        indexes,
        plans,
        retry_records,
        observations,
    );
    const queued = messages[0..count];
    const record_indexes = indexes[0..count];
    var has_native_work = false;
    for (plans[0..count], record_indexes) |planning, index| {
        const plan = planning orelse continue;
        const trace = &observations[index].trace;
        if (plan == .admitted) {
            has_native_work = true;
            trace.finish(.INFO, "native", "started", null);
            trace.emit();
            trace.finish(.ERROR, "native", "retry", "UnfinishedWork");
        } else {
            trace.record.diagnostic_code = @tagName(plan.rejected.log_code);
        }
    }
    const started = if (has_native_work and metrics.clock != null)
        std.Io.Clock.awake.now(metrics.clock.?)
    else
        null;
    execute_phases(allocator, plans[0..count], execution, metrics) catch |err| {
        for (record_indexes) |record_index| {
            const trace = &observations[record_index].trace;
            if (std.mem.eql(u8, trace.record.stage, "native")) trace.record.reason = @errorName(err);
        }
    };
    if (started) |timestamp| metrics.native_execution(component, timestamp);
    for (plans[0..count], record_indexes) |planning, index| {
        if (planning) |*plan| {
            if (plan.* == .admitted) emit_native_counts(&observations[index].trace, &plan.admitted);
        }
    }
    const publication: Publication = .{
        .arena = allocator,
        .batch = batch,
        .publisher = &publisher,
        .observations = observations,
        .retries = retry_records,
    };
    publication.publish(queued, plans[0..count], record_indexes, result_buffer);
}

fn prepare_records(
    allocator: Allocator,
    scratch_allocator: Allocator,
    records: []const lambda.sqs.Message,
    messages: []processor_message.Message,
    indexes: []usize,
    plans: []?Planning,
    retries: []bool,
    observations: []RecordObservation,
) usize {
    std.debug.assert(records.len == messages.len);
    std.debug.assert(records.len == indexes.len);
    std.debug.assert(records.len == plans.len);
    // Even rejected Bodies can contain thousands of objects. Reuse one tree's
    // storage across the delivery, including partial trees from malformed envelopes.
    var scratch = std.heap.ArenaAllocator.init(scratch_allocator);
    defer scratch.deinit();
    var count: usize = 0;
    for (records, 0..) |*record, index| {
        // A failed preallocation still releases the previous tree.
        _ = scratch.reset(.retain_capacity);
        const trace = &observations[index].trace;
        const message = switch (parse_record_observed(scratch.allocator(), record.body, trace)) {
            .acknowledged => continue,
            .retry => {
                retries[index] = true;
                continue;
            },
            .valid => |message| message,
        };
        trace.finish(.ERROR, "admission", "retry", "OutOfMemory");
        const plan = plan_body(allocator, &message.body) catch {
            retries[index] = true;
            continue;
        };
        const fields = retain_completion_fields(allocator, scratch.allocator(), &message) catch |err| {
            trace.finish(.ERROR, "admission", "retry", @errorName(err));
            retries[index] = true;
            continue;
        };
        plans[count] = plan;
        messages[count] = fields;
        indexes[count] = index;
        count += 1;
    }
    return count;
}

fn retain_completion_fields(
    allocator: Allocator,
    scratch: Allocator,
    message: *const processor_message.Message,
) !processor_message.Message {
    // Context is opaque and limited to 4 KiB. Copy its compact representation
    // into an independently owned tree, preserving the original number text.
    const context: std.json.Value = if (message.context == .null) .null else try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        try std.json.Stringify.valueAlloc(scratch, message.context, .{}),
        .{ .allocate = .alloc_always, .parse_numbers = false },
    );
    return .{
        .operation_id = message.operation_id,
        .internal_ulid = message.internal_ulid,
        .tenant = try allocator.dupe(u8, message.tenant),
        .result_queue = if (message.result_queue) |route| try allocator.dupe(u8, route) else null,
        .context = context,
        .body = .null,
    };
}

fn emit_native_counts(trace: *const logging.Context, plan: *const Plan) void {
    var counts: [command_count_max]logging.NativeCount = undefined;
    var used: usize = 0;
    for (plan.commands, plan.outcomes) |command, outcome| {
        if (outcome != .created) continue;
        const family: []const u8 = if (command.native == .account) "create_accounts" else "create_transfers";
        var found = false;
        for (counts[0..used]) |*count| {
            if (count.code == outcome.created and std.mem.eql(u8, count.family, family)) {
                count.count += 1;
                found = true;
                break;
            }
        }
        if (!found) {
            std.debug.assert(used < counts.len);
            counts[used] = .{ .family = family, .code = outcome.created, .count = 1 };
            used += 1;
        }
    }
    if (used == 0) return;
    var detail = trace.*;
    detail.record.native_status_counts = counts[0..used];
    detail.finish(if (plan.chains[0] == .rejected or plan.chains[1] == .rejected) .WARN else .INFO, "native", "native_status", null);
    detail.emit();
}

/// Pending entries stay retryable until the sender validates the complete reply.
const Publication = struct {
    arena: Allocator,
    batch: *Batch,
    publisher: *const CompletionPublisher,
    observations: []RecordObservation,
    retries: []bool,

    fn publish(
        self: *const Publication,
        queued: []const processor_message.Message,
        plans: []const ?Planning,
        record_indexes: []const usize,
        result_buffer: *[operation.result_size_max]u8,
    ) void {
        std.debug.assert(queued.len == plans.len);
        std.debug.assert(queued.len == record_indexes.len);
        // Only a confirmed entry can clear its own source's retry flag.
        for (record_indexes) |index| self.retries[index] = true;
        var blocked = false;
        for (queued, plans, record_indexes) |*entry, planning, index| {
            const trace = &self.observations[index].trace;
            const plan = &(planning orelse continue);
            if (blocked) {
                // Preserve the native retry reason for unfinished work.
                if (plan.* == .admitted and plan.admitted.has_unsubmitted_work()) continue;
                trace.finish(.ERROR, "publish", "retry", "BlockedByEarlierPublication");
                continue;
            }
            const body = switch (plan.*) {
                .rejected => |*diagnostic| write_diagnostic(result_buffer, diagnostic),
                .admitted => |*admitted| write_result(result_buffer, admitted) catch |err| switch (err) {
                    error.UnsupportedTigerBeetleAccountFlags => diagnostic: {
                        trace.record.diagnostic_code = "UnsupportedTigerBeetleAccountFlags";
                        break :diagnostic write_diagnostic(result_buffer, &.{
                            .message = "UnsupportedTigerBeetleAccountFlags",
                        });
                    },
                    else => continue,
                },
            };
            trace.record.stage = "publication_encode";
            const action = self.append(entry, index, body) catch |err| {
                // An encoding error cannot invalidate a committed prefix.
                if (self.batch.count > 0) _ = self.flush();
                const stage_name = switch (err) {
                    error.BlockedByEarlierPublication, error.PublicationDeadline => "publish",
                    else => "publication_encode",
                };
                trace.finish(.ERROR, stage_name, "retry", @errorName(err));
                blocked = true;
                continue;
            };
            trace.record.stage = "publish";
            if (action == .full) blocked = !self.flush();
        }
        _ = self.flush();
    }

    fn append(
        self: *const Publication,
        entry: *const processor_message.Message,
        index: usize,
        body: []const u8,
    ) !Batch.Action {
        const candidate: Batch.Candidate = .{
            .source = index,
            .queue_url = entry.result_queue orelse self.publisher.default_queue,
            .sent_ms = self.observations[index].sent_ms,
        };
        // The Result survives one destination or size flush. The next reservation
        // has the entire standalone allowance, so another flush is impossible.
        const action = try stage(self.batch, &candidate, entry, body);
        if (action != .flush_first) return action;
        if (!self.flush()) return error.BlockedByEarlierPublication;
        if (!self.publisher.time_remaining()) return error.PublicationDeadline;
        const retried = try stage(self.batch, &candidate, entry, body);
        std.debug.assert(retried != .flush_first);
        return retried;
    }

    fn stage(
        batch: *Batch,
        candidate: *const Batch.Candidate,
        entry: *const processor_message.Message,
        body: []const u8,
    ) !Batch.Action {
        const reservation = switch (try batch.reserve(candidate)) {
            .flush_first => return .flush_first,
            .reserved => |reservation| reservation,
        };
        const message = processor_message.frame(reservation.buffer, body, &.{
            .operation_id = entry.operation_id,
            .internal_ulid = entry.internal_ulid,
            .tenant = entry.tenant,
            .context = entry.context,
            .processor_grants = .null,
        }) catch |err| {
            if (err == error.WriteFailed) return reservation.overflow();
            try reservation.cancel();
            return err;
        };
        return reservation.commit(message.len);
    }

    fn flush(self: *const Publication) bool {
        const batch = self.batch;
        if (batch.count == 0) return true;
        std.debug.assert(!batch.pending);
        const publisher = self.publisher;
        const logger = self.observations[batch.slots[0].source].trace.logger;
        if (!publisher.time_remaining()) return self.stop_pending("PublicationDeadline");
        var result: Batch.Result = undefined;
        publisher.send_fn(publisher.context, self.arena, batch, logger, &result) catch |err| {
            return self.stop_pending(@errorName(err));
        };
        std.debug.assert(batch.count == 0);
        std.debug.assert(result.count > 0);
        for (result.entries[0..result.count]) |*outcome| {
            const trace = &self.observations[outcome.source].trace;
            if (result.uncertainty != null) {
                trace.finish(.ERROR, "publish", "retry", "UncertainPublication");
            } else if (outcome.accepted) {
                self.retries[outcome.source] = false;
                trace.finish(.INFO, "publish", "published", null);
            } else {
                trace.finish(.ERROR, "publish", "retry", "EntryFailed");
            }
        }
        return result.uncertainty == null and result.accepted == result.count;
    }

    fn stop_pending(self: *const Publication, reason: []const u8) bool {
        const batch = self.batch;
        std.debug.assert(batch.count > 0);
        for (batch.slots[0..batch.count]) |slot| {
            const trace = &self.observations[slot.source].trace;
            trace.finish(.ERROR, "publish", "retry", reason);
        }
        batch.reset();
        return false;
    }
};

fn encodeFailureResponse(
    allocator: Allocator,
    records: []const lambda.sqs.Message,
    retry_records: []const bool,
    failures: [][]const u8,
) ![]const u8 {
    std.debug.assert(records.len == retry_records.len);
    std.debug.assert(records.len == failures.len);
    var failure_count: usize = 0;
    for (records, 0..) |*record, record_index| {
        if (retry_records[record_index]) {
            failures[failure_count] = record.id;
            failure_count += 1;
        }
    }
    std.debug.assert(failure_count <= records.len);
    return lambda.sqs.encodeResponse(allocator, failures[0..failure_count]);
}

fn parseRecord(
    arena: Allocator,
    message_id: []const u8,
    body: []const u8,
) RecordParseOutcome {
    var trace = logging.Context.init(.{}, component);
    trace.record.sqs_message_id = message_id;
    return parse_record_observed(arena, body, &trace);
}

fn parse_record_observed(arena: Allocator, body: []const u8, trace: *logging.Context) RecordParseOutcome {
    const queued = processor_message.decode(arena, body) catch |err| {
        trace.finish(.ERROR, "envelope_decode", if (err == error.OutOfMemory) "retry" else "acknowledged_invalid", @errorName(err));
        return if (err == error.OutOfMemory) .retry else .acknowledged;
    };
    trace.identify(queued.operation_id);
    trace.record.command = observability.recognized_command(&queued.context);
    return .{ .valid = queued };
}

// The independent native packet bound is deliberately unrelated to SQS delivery size.
const native_capacity = 8189;
const ChainRange = struct { operation_index: usize, start: usize, count: usize };
const ChainState = enum { unfinished, accepted, rejected };

fn family_offset(plan: *const Plan, family: Family) usize {
    return switch (family) {
        .create_accounts => 0,
        .create_transfers => plan.counts[0],
        .lookup_accounts => plan.counts[0] + plan.counts[1],
    };
}

fn packet_fits(used: usize, count: usize, capacity: usize) bool {
    std.debug.assert(capacity <= native_capacity);
    std.debug.assert(used <= capacity);
    std.debug.assert(count > 0 and count <= capacity);
    return count <= capacity - used;
}

fn classify_chain(comptime family: Family, reply: anytype) !ChainState {
    std.debug.assert(family != .lookup_accounts);
    std.debug.assert(reply.len > 0 and reply.len <= native_capacity);
    const created = if (family == .create_accounts) tigerbeetle.account_created else tigerbeetle.transfer_created;
    const exists = if (family == .create_accounts) tigerbeetle.account_exists else tigerbeetle.transfer_exists;
    const linked_failed = if (family == .create_accounts) tigerbeetle.account_linked_event_failed else tigerbeetle.transfer_linked_event_failed;
    var created_count: usize = 0;
    var decisive: ?usize = null;
    for (reply, 0..) |result, index| {
        if (result.status == created) {
            created_count += 1;
        } else if (result.status != linked_failed) {
            if (decisive != null) return error.InvalidCreationReply;
            decisive = index;
        }
    }
    if (created_count == reply.len) return .accepted;
    if (created_count != 0) return error.InvalidCreationReply;
    const index = decisive orelse return error.InvalidCreationReply;
    return if (index == 0 and reply[0].status == exists) .accepted else .rejected;
}

fn apply_creation_reply(
    comptime family: Family,
    plans: []?Planning,
    ranges: []const ChainRange,
    reply: anytype,
    submitted: usize,
) !void {
    std.debug.assert(submitted > 0 and submitted <= native_capacity);
    if (reply.len != submitted) return error.InvalidCreationReply;
    var covered: usize = 0;
    // No prefix is trustworthy until every chain in the packet has validated.
    for (ranges) |range| {
        std.debug.assert(range.start == covered);
        std.debug.assert(range.count > 0 and range.count <= submitted - covered);
        std.debug.assert(range.operation_index < plans.len);
        const plan = &plans[range.operation_index].?.admitted;
        std.debug.assert(range.count == plan.counts[@backingInt(family)]);
        _ = try classify_chain(family, reply[range.start..][0..range.count]);
        covered += range.count;
    }
    std.debug.assert(covered == submitted);
    for (ranges) |range| {
        const plan = &plans[range.operation_index].?.admitted;
        const results = reply[range.start..][0..range.count];
        const state = classify_chain(family, results) catch unreachable;
        plan.chains[@backingInt(family)] = state;
        const offset = family_offset(plan, family);
        for (results, 0..) |result, index| plan.outcomes[offset + index] = .{ .created = result.status };
        if (family == .create_accounts and state == .rejected) {
            const transfer_offset = family_offset(plan, .create_transfers);
            for (plan.outcomes[transfer_offset..][0..plan.counts[1]]) |*outcome| {
                outcome.* = .{ .skipped = "Transfer was not submitted because account creation was rejected." };
            }
        }
    }
}

fn account_fields_equal(left: *const tigerbeetle.Account, right: *const tigerbeetle.Account) bool {
    inline for (@typeInfo(tigerbeetle.Account).@"struct".field_names) |name| {
        if (@field(left, name) != @field(right, name)) return false;
    }
    return true;
}

fn lookup_position_less(ids: []const u128, left: usize, right: usize) bool {
    return ids[left] < ids[right];
}

fn lookup_account_less(_: void, left: tigerbeetle.Account, right: tigerbeetle.Account) bool {
    return left.id < right.id;
}

fn correlate_lookup_reply(ids: []const u128, positions: []usize, reply: []tigerbeetle.Account) !void {
    std.debug.assert(ids.len > 0 and ids.len <= native_capacity);
    std.debug.assert(positions.len == ids.len);
    if (reply.len > ids.len) return error.InvalidLookupReply;
    for (positions, 0..) |*position, index| position.* = index;
    // Heapsort is nonrecursive with bounded O(n log n) worst-case work.
    std.sort.heap(usize, positions, ids, lookup_position_less);
    std.sort.heap(tigerbeetle.Account, reply, {}, lookup_account_less);
    var input_index: usize = 0;
    var output_index: usize = 0;
    while (input_index < positions.len) {
        const id = ids[positions[input_index]];
        var input_end = input_index + 1;
        while (input_end < positions.len and ids[positions[input_end]] == id) : (input_end += 1) {}
        if (output_index < reply.len and reply[output_index].id < id) return error.InvalidLookupReply;
        if (output_index < reply.len and reply[output_index].id == id) {
            var output_end = output_index + 1;
            while (output_end < reply.len and reply[output_end].id == id) : (output_end += 1) {
                if (!account_fields_equal(&reply[output_index], &reply[output_end])) return error.InvalidLookupReply;
            }
            if (output_end - output_index != input_end - input_index) return error.InvalidLookupReply;
            output_index = output_end;
        }
        input_index = input_end;
    }
    if (output_index != reply.len) return error.InvalidLookupReply;
}

const LookupTarget = struct { operation_index: usize, command_index: usize };
const NativeBuffers = struct {
    accounts: []tigerbeetle.Account,
    account_results: []tigerbeetle.CreateAccountResult,
    transfers: []tigerbeetle.Transfer,
    transfer_results: []tigerbeetle.CreateTransferResult,
    ids: []u128,
    lookup_results: []tigerbeetle.Account,
    positions: []usize,
    targets: []LookupTarget,
    ranges: []ChainRange,

    fn init(allocator: Allocator, capacity: usize, operation_count: usize) !NativeBuffers {
        std.debug.assert(capacity > 0 and capacity <= native_capacity);
        // The caller owns an arena: every allocation completes before the first native effect.
        return .{
            .accounts = try allocator.alloc(tigerbeetle.Account, capacity),
            .account_results = try allocator.alloc(tigerbeetle.CreateAccountResult, capacity),
            .transfers = try allocator.alloc(tigerbeetle.Transfer, capacity),
            .transfer_results = try allocator.alloc(tigerbeetle.CreateTransferResult, capacity),
            .ids = try allocator.alloc(u128, capacity),
            .lookup_results = try allocator.alloc(tigerbeetle.Account, capacity),
            .positions = try allocator.alloc(usize, capacity),
            .targets = try allocator.alloc(LookupTarget, capacity),
            .ranges = try allocator.alloc(ChainRange, @min(operation_count, capacity)),
        };
    }
};

fn submit_packet(
    comptime family: Family,
    plans: []?Planning,
    execution: ExecutionAdapter,
    buffers: *const NativeBuffers,
    count: usize,
    range_count: usize,
    metrics: *const logging.metrics.Sink,
) !void {
    std.debug.assert(count > 0 and count <= buffers.ids.len);
    const ranges = buffers.ranges[0..range_count];
    metrics.native_batch(component, @tagName(family), @intCast(count));
    switch (family) {
        .create_accounts => {
            const n = try execution.createAccounts(buffers.accounts[0..count], buffers.account_results[0..count]);
            if (n != count) return error.InvalidCreationReply;
            try apply_creation_reply(family, plans, ranges, buffers.account_results[0..n], count);
        },
        .create_transfers => {
            const n = try execution.createTransfers(buffers.transfers[0..count], buffers.transfer_results[0..count]);
            if (n != count) return error.InvalidCreationReply;
            try apply_creation_reply(family, plans, ranges, buffers.transfer_results[0..n], count);
        },
        .lookup_accounts => {
            const n = try execution.lookupAccounts(buffers.ids[0..count], buffers.lookup_results[0..count]);
            if (n > count) return error.InvalidLookupReply;
            const reply = buffers.lookup_results[0..n];
            try correlate_lookup_reply(buffers.ids[0..count], buffers.positions[0..count], reply);
            var reply_index: usize = 0;
            for (buffers.positions[0..count]) |position| {
                const target = buffers.targets[position];
                const plan = &plans[target.operation_index].?.admitted;
                const id = buffers.ids[position];
                while (reply_index < reply.len and reply[reply_index].id < id) : (reply_index += 1) {}
                plan.outcomes[target.command_index] = if (reply_index < reply.len and reply[reply_index].id == id)
                    .{ .found = reply[reply_index] }
                else
                    .{ .missing = "Account was not found." };
            }
        },
    }
}

fn execute_family(
    comptime family: Family,
    plans: []?Planning,
    execution: ExecutionAdapter,
    buffers: *const NativeBuffers,
    metrics: *const logging.metrics.Sink,
) !void {
    var count: usize = 0;
    var range_count: usize = 0;
    for (plans, 0..) |*planning, operation_index| {
        if (planning.* == null or planning.*.? != .admitted) continue;
        const plan = &planning.*.?.admitted;
        if (family == .create_transfers and plan.chains[0] == .rejected) continue;
        const list_count = plan.counts[@backingInt(family)];
        if (list_count == 0) continue;
        if (!packet_fits(count, list_count, buffers.ids.len)) {
            try submit_packet(family, plans, execution, buffers, count, range_count, metrics);
            count = 0;
            range_count = 0;
        }
        buffers.ranges[range_count] = .{ .operation_index = operation_index, .start = count, .count = list_count };
        range_count += 1;
        const offset = family_offset(plan, family);
        for (plan.commands[offset..][0..list_count], 0..) |*command, index| {
            switch (family) {
                .create_accounts => buffers.accounts[count] = command.native.account,
                .create_transfers => buffers.transfers[count] = command.native.transfer,
                .lookup_accounts => {
                    buffers.ids[count] = command.id;
                    buffers.targets[count] = .{ .operation_index = operation_index, .command_index = offset + index };
                },
            }
            count += 1;
        }
    }
    if (count > 0) try submit_packet(family, plans, execution, buffers, count, range_count, metrics);
}

fn execute_phases(
    allocator: Allocator,
    plans: []?Planning,
    execution: ExecutionAdapter,
    metrics: *const logging.metrics.Sink,
) !void {
    var command_count: usize = 0;
    for (plans) |planning| {
        if (planning) |value| if (value == .admitted) {
            command_count = try std.math.add(usize, command_count, value.admitted.commands.len);
        };
    }
    if (command_count == 0) return;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const buffers = try NativeBuffers.init(scratch.allocator(), @min(command_count, native_capacity), plans.len);
    inline for (families) |family| try execute_family(family, plans, execution, &buffers, metrics);
}

const success_outcome: CreateOutcome = .accepted;

const test_batch_size = 50;

const FakeExecution = struct {
    accounts: [test_batch_size * command_count_max]tigerbeetle.Account = undefined,
    transfers: [test_batch_size * command_count_max]tigerbeetle.Transfer = undefined,
    account_outcomes: [test_batch_size * command_count_max]CreateOutcome = @splat(success_outcome),
    transfer_outcomes: [test_batch_size * command_count_max]CreateOutcome = @splat(success_outcome),
    account_errors: [test_batch_size * command_count_max]?anyerror = @splat(null),
    transfer_errors: [test_batch_size * command_count_max]?anyerror = @splat(null),
    account_count: usize = 0,
    transfer_count: usize = 0,
    lookup_results: [test_batch_size * command_count_max]tigerbeetle.Account = undefined,
    lookup_count: usize = 0,
    lookup_ids: [test_batch_size * command_count_max]u128 = undefined,
    lookup_error: ?anyerror = null,
    account_reply_count: ?usize = null,
    transfer_reply_count: ?usize = null,
    trace: [12]Family = undefined,
    trace_count: usize = 0,

    fn record_call(fake: *FakeExecution, family: Family) void {
        fake.trace[fake.trace_count] = family;
        fake.trace_count += 1;
    }

    fn createAccounts(
        fake: *FakeExecution,
        input: []const tigerbeetle.Account,
        output: []tigerbeetle.CreateAccountResult,
    ) !usize {
        std.debug.assert(output.len >= input.len);
        fake.record_call(.create_accounts);
        std.debug.assert(fake.account_count + input.len <= test_batch_size * command_count_max);
        for (input, 0..) |value, position| {
            const index = fake.account_count;
            fake.accounts[index] = value;
            fake.account_count += 1;
            if (fake.account_errors[index]) |err| return err;
            output[position] = std.mem.zeroes(tigerbeetle.CreateAccountResult);
            output[position].status = switch (fake.account_outcomes[index]) {
                .accepted => tigerbeetle.account_created,
                .rejected => |status| status,
            };
        }
        return fake.account_reply_count orelse input.len;
    }
    fn createTransfers(
        fake: *FakeExecution,
        input: []const tigerbeetle.Transfer,
        output: []tigerbeetle.CreateTransferResult,
    ) !usize {
        std.debug.assert(output.len >= input.len);
        fake.record_call(.create_transfers);
        std.debug.assert(fake.transfer_count + input.len <= test_batch_size * command_count_max);
        for (input, 0..) |value, position| {
            const index = fake.transfer_count;
            fake.transfers[index] = value;
            fake.transfer_count += 1;
            if (fake.transfer_errors[index]) |err| return err;
            output[position] = std.mem.zeroes(tigerbeetle.CreateTransferResult);
            output[position].status = switch (fake.transfer_outcomes[index]) {
                .accepted => tigerbeetle.transfer_created,
                .rejected => |status| status,
            };
        }
        return fake.transfer_reply_count orelse input.len;
    }
    fn lookupAccounts(
        fake: *FakeExecution,
        input: []const u128,
        output: []tigerbeetle.Account,
    ) !usize {
        std.debug.assert(output.len >= input.len);
        fake.record_call(.lookup_accounts);
        @memcpy(fake.lookup_ids[0..input.len], input);
        if (fake.lookup_error) |err| return err;
        if (fake.lookup_count > input.len) return fake.lookup_count;
        @memcpy(output[0..fake.lookup_count], fake.lookup_results[0..fake.lookup_count]);
        return fake.lookup_count;
    }
};

const test_queue = "https://sqs.example.invalid/completion";

fn test_publisher(pointer: anytype) CompletionPublisher {
    return CompletionPublisher.init(pointer, test_queue);
}

const FakePublisher = struct {
    allocator: ?Allocator = null,
    expected_route: ?[]const u8 = null,
    expected_origin: ?[]const u8 = null,
    message: []const u8 = undefined,
    messages: [test_batch_size][]const u8 = undefined,
    routes: [test_batch_size][]const u8 = undefined,
    timestamps: [test_batch_size]i64 = undefined,
    sizes: [test_batch_size]usize = undefined,
    execution: ?*const FakeExecution = null,
    send_error: ?anyerror = null,
    fail_at: ?usize = null,
    second_failure: ?usize = null,
    malformed_request: ?usize = null,
    ambiguous: bool = false,
    account_count_at_send: usize = 0,
    transfer_count_at_send: usize = 0,
    send_count: usize = 0,
    requests: usize = 0,

    fn send_completions(
        self: *FakePublisher,
        arena: Allocator,
        batch: *Batch,
        _: logging.Logger,
        result: *Batch.Result,
    ) !void {
        std.debug.assert(batch.count > 0);
        std.debug.assert(self.requests < self.sizes.len);
        std.debug.assert(batch.count <= self.messages.len - self.send_count);
        const storage = self.allocator orelse arena;
        const route = try storage.dupe(u8, batch.url[0..batch.url_len]);
        if (self.expected_route) |expected| try std.testing.expectEqualStrings(expected, route);
        self.sizes[self.requests] = batch.count;
        self.requests += 1;
        if (self.execution) |execution| {
            self.account_count_at_send = execution.account_count;
            self.transfer_count_at_send = execution.transfer_count;
        }
        if (self.expected_origin) |expected| {
            try std.testing.expectEqualStrings(expected, batch.origin_key());
        }
        result.* = .{ .count = batch.count };
        var offset: usize = 0;
        for (batch.slots[0..batch.count], 0..) |*slot, index| {
            const body = batch.bodies[offset..][0..slot.size];
            offset += slot.size;
            const failed = self.fail_at == slot.source or self.second_failure == slot.source;
            if (failed and self.ambiguous) result.uncertainty = .transport;
            result.entries[index] = .{ .source = slot.source, .accepted = !failed };
            if (failed and !self.ambiguous) continue;
            if (!failed) result.accepted += 1;
            std.debug.assert(self.send_count < test_batch_size);
            self.routes[self.send_count] = route;
            self.timestamps[self.send_count] = if ((slot.timestamp_len == 0))
                0
            else
                try std.fmt.parseInt(i64, slot.timestamp[0..slot.timestamp_len], 10);
            self.message = try storage.dupe(u8, body);
            self.messages[self.send_count] = self.message;
            self.send_count += 1;
        }
        std.debug.assert(offset == batch.body_bytes);
        if (self.send_error) |err| return err;
        if (self.malformed_request == self.requests) result.uncertainty = .protocol;
        if (result.uncertainty != null) {
            result.accepted = 0;
            for (result.entries[0..result.count]) |*outcome| outcome.accepted = false;
        }
        batch.reset();
    }
};

fn test_legacy_message(allocator: Allocator, id: u128) ![]u8 {
    const queued: operation.Operation = .{
        .id = id,
        .tenant = "tenant-a",
        .name = "echo",
        .body = .{ .bool = true },
        .state = .submitted,
        .last_updated = 1_700_000_000,
        .expires_at = 1_700_086_400,
        .hash = @as([32]u8, @splat(0xAB)),
    };
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try operation.writeOutputJSON(&output.writer, &queued);
    return output.toOwnedSlice();
}

const testEvent = @import("runtime_test_support").sqs_batch_event;

test "TigerBeetle configuration defaults and validates overrides" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();

    const defaults = try tigerbeetleConfiguration(&environment);
    try std.testing.expectEqual(@as(u128, 0), defaults.cluster_id);
    try std.testing.expectEqualStrings("10.200.0.2:3000", defaults.addresses);

    try environment.put("TIGERBEETLE_CLUSTER_ID", "340282366920938463463374607431768211455");
    try environment.put("TIGERBEETLE_ADDRESSES", "127.0.0.1:3000,127.0.0.1:3001");
    const configured = try tigerbeetleConfiguration(&environment);
    try std.testing.expectEqual(std.math.maxInt(u128), configured.cluster_id);
    try std.testing.expectEqualStrings(
        "127.0.0.1:3000,127.0.0.1:3001",
        configured.addresses,
    );

    const invalid_cluster_ids = [_][]const u8{
        "",
        "-1",
        "1a",
        "340282366920938463463374607431768211456",
    };
    for (invalid_cluster_ids) |invalid| {
        try environment.put("TIGERBEETLE_CLUSTER_ID", invalid);
        try std.testing.expectError(
            error.InvalidConfiguration,
            tigerbeetleConfiguration(&environment),
        );
    }
    try environment.put("TIGERBEETLE_CLUSTER_ID", "0");
    const invalid_addresses = [_][]const u8{
        "",
        "127.0.0.1:3000 127.0.0.1:3001",
        "\t3000",
    };
    for (invalid_addresses) |invalid| {
        try environment.put("TIGERBEETLE_ADDRESSES", invalid);
        try std.testing.expectError(
            error.InvalidConfiguration,
            tigerbeetleConfiguration(&environment),
        );
    }

    const oversized_addresses = &@as([tigerbeetle_addresses_size_max + 1]u8, @splat('a'));
    try environment.put("TIGERBEETLE_ADDRESSES", oversized_addresses);
    try std.testing.expectError(
        error.InvalidConfiguration,
        tigerbeetleConfiguration(&environment),
    );
}

test "unsupported queued operation schemas are acknowledged" {
    const hash = std.mem.asBytes(&@as([32][2]u8, @splat("ab".*)));
    const records = [_][]const u8{
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"tenant\":\"tenant-a\",\"name\":\"echo\",\"body\":true," ++
            "\"state\":\"UNKNOWN\",\"last_updated\":1700000000," ++
            "\"expires_at\":1700086400,\"hash\":\"" ++ hash ++ "\"}",
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"tenant\":\"tenant-a\",\"name\":\"echo\",\"body\":true," ++
            "\"state\":\"COMPLETED\",\"last_updated\":1700000000," ++
            "\"expires_at\":1700086400,\"result\":{" ++
            "\"type\":\"SUCCESS\",\"payload\":true},\"hash\":\"" ++ hash ++ "\"}",
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"tenant\":\"tenant-a\",\"name\":\"echo\",\"body\":true," ++
            "\"state\":\"COMPLETED\",\"last_updated\":1700000000," ++
            "\"expires_at\":1700086400,\"result\":{" ++
            "\"type\":\"FAILURE\",\"payload\":false},\"hash\":\"" ++ hash ++ "\"}",
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"tenant\":\"tenant-a\",\"name\":\"echo\",\"body\":true," ++
            "\"state\":\"COMPLETED\",\"last_updated\":1700000000," ++
            "\"expires_at\":1700086400,\"result\":{" ++
            "\"type\":\"success\",\"payload\":true},\"hash\":\"" ++ hash ++ "\"}",
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"tenant\":\"tenant-a\",\"name\":\"echo\"," ++
            "\"state\":\"SUBMITTED\",\"last_updated\":1700000000," ++
            "\"expires_at\":1700086400,\"hash\":\"" ++ hash ++ "\"}",
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"tenant\":\"tenant-a\",\"name\":\"echo\",\"body\":true," ++
            "\"state\":\"SUBMITTED\",\"last_updated\":1700000000," ++
            "\"expires_at\":1700086400,\"result\":null,\"hash\":\"" ++ hash ++ "\"}",
    };
    const event = try testEvent(std.testing.allocator, &records);
    defer std.testing.allocator.free(event);
    var fake: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const response = try handleInvocation(
        arena.allocator(),
        event,
        ExecutionAdapter.init(&fake),
        test_publisher(&publisher),
    );
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(@as(u8, 0), fake.account_count);
    try std.testing.expectEqual(@as(u8, 0), fake.transfer_count);
    try std.testing.expectEqual(@as(u8, 0), publisher.send_count);
}

test "record parsing allocation failure is retryable" {
    const message = try test_legacy_message(std.testing.allocator, 2);
    defer std.testing.allocator.free(message);

    const outcome = parseRecord(
        std.testing.failing_allocator,
        "message-0",
        message,
    );
    try std.testing.expect(outcome == .retry);
}

test "malformed SQS events are rejected before native work or publication" {
    var fake: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var metrics: logging.metrics.TestObserver = .{ .arena = arena.allocator() };
    const logger: logging.Logger = .{ .metrics = metrics.sink() };
    try std.testing.expectError(
        error.UnexpectedEndOfInput,
        handle_invocation_observed(
            arena.allocator(),
            std.testing.allocator,
            "{",
            ExecutionAdapter.init(&fake),
            test_publisher(&publisher),
            test_batch_size,
            logger,
        ),
    );

    const event =
        \\{"Records":[{"messageId":"message-1","receiptHandle":"receipt-1",
        \\"body":"body","attributes":{},"messageAttributes":{},
        \\"eventSource":"aws:sns","eventSourceARN":"arn","awsRegion":"region"}]}
    ;
    try std.testing.expectError(
        error.UnexpectedEventSource,
        handle_invocation_observed(
            arena.allocator(),
            std.testing.allocator,
            event,
            ExecutionAdapter.init(&fake),
            test_publisher(&publisher),
            test_batch_size,
            logger,
        ),
    );

    const storage = arena.allocator();
    const message = try test_body_message(storage, 1, execution_body);
    const delivery = try testEvent(storage, &@as([11][]const u8, @splat(message)));
    const attributes = "\"attributes\":{}";
    const last = std.mem.findLast(u8, delivery, attributes).?;
    const malformed = try std.mem.concat(storage, u8, &.{
        delivery[0..last],
        "\"attributes\":{\"SentTimestamp\":\"9223372036854775808\"}",
        delivery[last + attributes.len ..],
    });
    try std.testing.expectError(error.Overflow, handle_invocation_observed(
        storage,
        std.testing.allocator,
        malformed,
        ExecutionAdapter.init(&fake),
        test_publisher(&publisher),
        10,
        logger,
    ));
    try std.testing.expectEqual(0, metrics.records.items.len);
    try std.testing.expectEqual(0, fake.trace_count);
    try std.testing.expectEqual(0, publisher.send_count);
}

test "executor processes ten lookup messages in one invocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var bodies: [10][]const u8 = undefined;
    var expected_ids: [bodies.len]u128 = undefined;
    var execution: FakeExecution = .{ .lookup_count = bodies.len };
    for (&bodies, &expected_ids, 0..) |*message, *id, index| {
        id.* = index + 1;
        const body = try std.fmt.allocPrint(allocator, "{{\"create_accounts\":[],\"create_transfers\":[],\"lookup_accounts\":[{{\"id\":\"{d}\"}}]}}", .{id.*});
        message.* = try test_body_message(allocator, id.*, body);
        execution.lookup_results[index] = std.mem.zeroes(tigerbeetle.Account);
        execution.lookup_results[index].id = id.*;
    }
    var publisher: FakePublisher = .{};
    const response = try handle_invocation_observed(
        allocator,
        std.testing.allocator,
        try testEvent(allocator, &bodies),
        ExecutionAdapter.init(&execution),
        test_publisher(&publisher),
        10,
        .{},
    );
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqualSlices(Family, &.{.lookup_accounts}, execution.trace[0..execution.trace_count]);
    try std.testing.expectEqualSlices(u128, &expected_ids, execution.lookup_ids[0..bodies.len]);
    try std.testing.expectEqual(1, publisher.requests);
    try std.testing.expectEqual(bodies.len, publisher.send_count);
    for (publisher.messages[0..publisher.send_count], expected_ids) |published, id| {
        const completion = try processor_message.decode(allocator, published);
        try std.testing.expectEqual(id, completion.operation_id);
        const lookups = completion.body.object.get("lookup_accounts").?.array.items;
        try std.testing.expectEqual(1, lookups.len);
        const account = lookups[0].object.get("account").?;
        try std.testing.expectEqual(id, try std.fmt.parseInt(u128, account.object.get("id").?.string, 10));
    }
}

test "executor defers every record above its limit and measures a 256-record delivery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const storage = arena.allocator();
    const message = try test_body_message(storage, 1, execution_body);
    var messages: [256][]const u8 = @splat(message);
    @memset(messages[1..10], "invalid processed envelope");
    messages[10] = "invalid deferred envelope";
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    var observer = logging.TestObserver.init(storage);
    var metrics: logging.metrics.TestObserver = .{ .arena = storage };
    var logger = observer.logger();
    logger.metrics = metrics.sink();
    const response = try handle_invocation_observed(
        storage,
        std.testing.allocator,
        try testEvent(storage, &messages),
        ExecutionAdapter.init(&execution),
        test_publisher(&publisher),
        10,
        logger,
    );
    const parsed = try std.json.parseFromSliceLeaky(struct {
        batchItemFailures: []const struct { itemIdentifier: []const u8 },
    }, storage, response, .{});
    try std.testing.expectEqual(messages.len - 10, parsed.batchItemFailures.len);
    for (parsed.batchItemFailures, 10..) |failure, index| {
        const id = try std.fmt.allocPrint(storage, "message-{d}", .{index});
        try std.testing.expectEqualStrings(id, failure.itemIdentifier);
    }
    try std.testing.expectEqual(2, execution.account_count);
    try std.testing.expectEqual(1, execution.transfer_count);
    try std.testing.expectEqual(1, publisher.send_count);
    try expect_batch_metric(metrics.records.items[0], "SqsBatchMessages", messages.len, null);
    try expect_batch_metric(metrics.records.items[1], "NativeBatchEvents", 2, .create_accounts);
    var observed: [10]bool = @splat(false);
    for (observer.records.items) |record| {
        const id = record.sqs_message_id orelse continue;
        try std.testing.expect(std.mem.startsWith(u8, id, "message-"));
        const index = try std.fmt.parseInt(usize, id["message-".len..], 10);
        try std.testing.expect(index < 10);
        observed[index] = true;
    }
    try std.testing.expectEqual(@as([10]bool, @splat(true)), observed);
}

test "tiger_beetle_processor and AWS SDK debug logging are enabled in ReleaseSafe" {
    comptime {
        if (std_options.log_level != .info) @compileError("unexpected default log level");
        if (std_options.log_scope_levels.len != 2) @compileError("unexpected log scope count");
        if (std_options.log_scope_levels[0].scope != .tiger_beetle_processor) {
            @compileError("unexpected tiger_beetle_processor log scope");
        }
        if (std_options.log_scope_levels[0].level != .debug) {
            @compileError("tiger_beetle_processor debug logging is disabled");
        }
        if (std_options.log_scope_levels[1].scope != .aws_sdk) {
            @compileError("unexpected AWS SDK log scope");
        }
        if (std_options.log_scope_levels[1].level != .debug) {
            @compileError("AWS SDK debug logging is disabled");
        }
    }
}

test "execution adapter borrows all three batch outputs and preserves raw results" {
    var fake: FakeExecution = .{};
    const execution = ExecutionAdapter.init(&fake);
    var accounts = @as([2]tigerbeetle.Account, @splat(std.mem.zeroes(tigerbeetle.Account)));
    accounts[0].id = 11;
    accounts[1].id = 22;
    var account_output: [2]tigerbeetle.CreateAccountResult = undefined;
    fake.account_outcomes[1] = .{ .rejected = 1234 };
    try std.testing.expectEqual(@as(usize, 2), try execution.createAccounts(
        &accounts,
        &account_output,
    ));
    try std.testing.expectEqual(tigerbeetle.account_created, account_output[0].status);
    try std.testing.expectEqual(@as(u32, 1234), account_output[1].status);
    try std.testing.expectEqual(@as(u128, 22), fake.accounts[1].id);

    var transfers = @as([2]tigerbeetle.Transfer, @splat(std.mem.zeroes(tigerbeetle.Transfer)));
    transfers[0].id = 11;
    transfers[1].id = 22;
    var transfer_output: [2]tigerbeetle.CreateTransferResult = undefined;
    try std.testing.expectEqual(@as(usize, 2), try execution.createTransfers(
        &transfers,
        &transfer_output,
    ));
    try std.testing.expectEqual(tigerbeetle.transfer_created, transfer_output[1].status);
    fake.lookup_results[0] = accounts[1];
    fake.lookup_count = 1;
    var lookup_output: [2]tigerbeetle.Account = undefined;
    try std.testing.expectEqual(@as(usize, 1), try execution.lookupAccounts(
        &.{ 11, 22 },
        &lookup_output,
    ));
    try std.testing.expectEqual(@as(u128, 22), lookup_output[0].id);
}

test "preflight lookup plan preserves concrete IDs and repeated aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"lookup_accounts":[{"id":"1","alias":"same"},{"id":"2","alias":"same"}]}
    , .{});
    const result = try plan_body(arena.allocator(), &body);
    try std.testing.expect(result == .admitted);
    try std.testing.expectEqual(@as(u128, 1), result.admitted.commands[0].native.lookup);
    try std.testing.expectEqual(@as(u128, 2), result.admitted.commands[1].native.lookup);
    try std.testing.expectEqualStrings("same", result.admitted.commands[0].alias.?);
    try std.testing.expectEqualStrings("same", result.admitted.commands[1].alias.?);
}

// Uniform admission reserves the largest complete entry for every command.
const completion_buffer_size = processor_message.encoded_size_max;
const result_size_multiplier = 24;
const planned_result_size_max = std.math.mul(usize, operation.body_size_max, result_size_multiplier) catch unreachable;
const command_capacity_raw = (planned_result_size_max - 93) / 1435;
const command_count_max = std.math.floorPowerOfTwo(usize, command_capacity_raw);
comptime {
    std.debug.assert(planned_result_size_max == operation.result_size_max);
    std.debug.assert(completion_buffer_size > processor_message.body_size_max);
    std.debug.assert(completion_buffer_size <= (1024 * 1024));
    std.debug.assert(command_capacity_raw == 68);
    std.debug.assert(command_count_max == 64);
    std.debug.assert(93 + 1435 * command_count_max <= planned_result_size_max);
}

const Family = enum { create_accounts, create_transfers, lookup_accounts };
const families = [_]Family{ .create_accounts, .create_transfers, .lookup_accounts };
const NativeCommand = union(enum) {
    account: tigerbeetle.Account,
    transfer: tigerbeetle.Transfer,
    lookup: u128,
};
const Command = struct {
    id: u128,
    alias: ?[]const u8,
    native: NativeCommand,
};
const CommandOutcome = union(enum) {
    unsubmitted,
    created: u32,
    found: tigerbeetle.Account,
    missing: []const u8,
    skipped: []const u8,
};
const Plan = struct {
    // Commands and aliases survive reuse of the record decoding arena.
    commands: []Command,
    outcomes: []CommandOutcome,
    counts: [3]usize,
    chains: [2]ChainState = .{ .unfinished, .unfinished },

    fn has_unsubmitted_work(self: *const Plan) bool {
        for (self.outcomes) |*outcome| {
            if (outcome.* == .unsubmitted) return true;
        }
        return false;
    }
};
const Diagnostic = struct {
    log_code: enum { invalid_body, invalid_command, invalid_field, unknown_field, duplicate_id, empty_commands, command_limit } = .invalid_command,
    family: ?Family = null,
    command_index: usize = 0,
    id: ?u128 = null,
    alias: ?[]const u8 = null,
    message: []const u8,
    field: ?[]const u8 = null,
    member_index: ?u32 = null,
};
const Planning = union(enum) { admitted: Plan, rejected: Diagnostic };

fn decimal(value: std.json.Value, minimum: u128, maximum: u128) !u128 {
    if (value != .string) return error.InvalidDecimal;
    const bytes = value.string;
    if (bytes.len == 0 or bytes.len > 39) return error.InvalidDecimal;
    if (bytes.len > 1 and bytes[0] == '0') return error.InvalidDecimal;
    for (bytes) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidDecimal;
    const number = std.fmt.parseInt(u128, bytes, 10) catch return error.InvalidDecimal;
    if (number < minimum or number > maximum) return error.InvalidDecimal;
    return number;
}

fn small_number(value: std.json.Value, maximum: u32) !u32 {
    // Match the pinned Value serializer, including collapsed 1.0/1e0 and retained -0.
    var bytes: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    switch (value) {
        .integer, .float, .number_string => {},
        else => return error.InvalidNumber,
    }
    std.json.Stringify.value(value, .{}, &writer) catch return error.InvalidNumber;
    const spelling = writer.buffered();
    if (spelling.len == 0) return error.InvalidNumber;
    for (spelling) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidNumber;
    const number = std.fmt.parseInt(u32, spelling, 10) catch return error.InvalidNumber;
    if (number > maximum) return error.InvalidNumber;
    return number;
}

fn valid_alias(value: std.json.Value) ![]const u8 {
    if (value != .string) return error.InvalidAlias;
    if (value.string.len == 0 or value.string.len > 64) return error.InvalidAlias;
    if (!std.unicode.utf8ValidateSlice(value.string)) return error.InvalidAlias;
    return value.string;
}

fn known_field(family: ?Family, name: []const u8) bool {
    const names: []const []const u8 = if (family) |kind| switch (kind) {
        .create_accounts => &.{ "id", "alias", "flags", "ledger", "code" },
        .create_transfers => &.{ "id", "alias", "flags", "pending_id", "debit_account_id", "credit_account_id", "amount", "ledger", "code", "timeout" },
        .lookup_accounts => &.{ "id", "alias" },
    } else &.{ "create_accounts", "create_transfers", "lookup_accounts" };
    for (names) |known| if (std.mem.eql(u8, known, name)) return true;
    return false;
}

fn unknown_member(object: *const std.json.ObjectMap, family: ?Family) ?u32 {
    for (object.keys(), 0..) |name, index| {
        if (!known_field(family, name)) return @intCast(index);
    }
    return null;
}

fn field_error(field: []const u8, message: []const u8) Diagnostic {
    return .{ .log_code = .invalid_field, .field = field, .message = message };
}

const WireField = enum {
    id,
    alias,
    pending_id,
    debit_account_id,
    credit_account_id,
    amount,
    ledger,
    code,
    timeout,
};
const ParsedFields = struct {
    id: u128 = 0,
    alias: ?[]const u8 = null,
    pending_id: u128 = 0,
    debit_account_id: u128 = 0,
    credit_account_id: u128 = 0,
    amount: u128 = 0,
    ledger: u128 = 0,
    code: u128 = 0,
    timeout: u128 = 0,
    flags: u16 = 0,
};

const account_output_flags = .{
    .{ .bit = tigerbeetle.account_linked, .name = "linked" },
    .{ .bit = tigerbeetle.account_debits_must_not_exceed_credits, .name = "debits_must_not_exceed_credits" },
    .{ .bit = tigerbeetle.account_credits_must_not_exceed_debits, .name = "credits_must_not_exceed_debits" },
    .{ .bit = tigerbeetle.account_history, .name = "history" },
    .{ .bit = tigerbeetle.account_imported, .name = "imported" },
    .{ .bit = tigerbeetle.account_closed, .name = "closed" },
};
const account_output_flags_mask: u16 = blk: {
    var mask: u16 = 0;
    for (account_output_flags) |entry| {
        std.debug.assert(mask & entry.bit == 0);
        mask |= entry.bit;
    }
    break :blk mask;
};

fn validate_command(family: Family, value: *const std.json.Value, command: *Command) ?Diagnostic {
    if (value.* != .object) return .{ .message = "Expected a command object." };
    const object = &value.object;
    if (unknown_member(object, family)) |index| {
        return .{ .log_code = .unknown_field, .member_index = index, .message = "Unknown field." };
    }
    var fields: ParsedFields = .{};
    if (family != .lookup_accounts) {
        const raw = object.get("flags") orelse return field_error("flags", "Required field is missing.");
        if (raw != .array) return field_error("flags", "Expected an array of flag names.");
        for (raw.array.items) |item| {
            if (item != .string) return field_error("flags", "Expected an array of flag names.");
            const flag: u16 = switch (family) {
                .create_accounts => if (std.mem.eql(u8, item.string, "debits_must_not_exceed_credits"))
                    tigerbeetle.account_debits_must_not_exceed_credits
                else if (std.mem.eql(u8, item.string, "credits_must_not_exceed_debits"))
                    tigerbeetle.account_credits_must_not_exceed_debits
                else if (std.mem.eql(u8, item.string, "history"))
                    tigerbeetle.account_history
                else
                    return field_error("flags", "Unsupported flags."),
                .create_transfers => if (std.mem.eql(u8, item.string, "pending"))
                    tigerbeetle.transfer_pending
                else if (std.mem.eql(u8, item.string, "post_pending_transfer"))
                    tigerbeetle.transfer_post_pending_transfer
                else if (std.mem.eql(u8, item.string, "void_pending_transfer"))
                    tigerbeetle.transfer_void_pending_transfer
                else
                    return field_error("flags", "Unsupported flags."),
                .lookup_accounts => unreachable,
            };
            if (fields.flags & flag != 0) return field_error("flags", "Unsupported flags.");
            fields.flags |= flag;
        }
        const account_bounds = tigerbeetle.account_debits_must_not_exceed_credits |
            tigerbeetle.account_credits_must_not_exceed_debits;
        const account_allowed = account_bounds | tigerbeetle.account_history;
        const allowed = fields.flags == 0 or (switch (family) {
            .create_accounts => fields.flags & ~account_allowed == 0 and
                fields.flags & account_bounds != account_bounds,
            .create_transfers => fields.flags == tigerbeetle.transfer_pending or
                fields.flags == tigerbeetle.transfer_post_pending_transfer or
                fields.flags == tigerbeetle.transfer_void_pending_transfer,
            .lookup_accounts => unreachable,
        });
        if (!allowed) return field_error("flags", "Unsupported flags.");
    }
    const resolution = family == .create_transfers and
        (fields.flags == tigerbeetle.transfer_post_pending_transfer or
            fields.flags == tigerbeetle.transfer_void_pending_transfer);
    const pending = family == .create_transfers and fields.flags == tigerbeetle.transfer_pending;
    // Enum order is the public diagnostic precedence, independent of JSON member order.
    inline for (@typeInfo(WireField).@"enum".field_names) |name| {
        const field = @field(WireField, name);
        if (known_field(family, name)) {
            if (validate_field(field, object.get(name), resolution, pending, &fields)) |problem| {
                return problem;
            }
        }
    }
    construct_command(family, &fields, command);
    return null;
}

fn validate_field(
    comptime field: WireField,
    raw: ?std.json.Value,
    resolution: bool,
    pending: bool,
    fields: *ParsedFields,
) ?Diagnostic {
    const name = @tagName(field);
    const reference = field == .debit_account_id or field == .credit_account_id;
    const forbidden = (field == .pending_id and !resolution) or (field == .timeout and !pending);
    if (forbidden) {
        if (raw != null) return field_error(name, "Field is forbidden in this transfer mode.");
        return null;
    }
    const required = field == .id or field == .amount or (field == .pending_id and resolution) or
        ((reference or field == .ledger or field == .code) and !resolution) or
        (field == .timeout and pending);
    const present = raw orelse {
        if (required) return field_error(name, "Required field is missing.");
        return null;
    };
    if (field == .alias) {
        fields.alias = valid_alias(present) catch
            return field_error(name, "Expected 1 to 64 bytes of UTF-8 alias text.");
    } else if (field == .id or field == .pending_id or reference or field == .amount) {
        const minimum: u128 = if (field == .amount or (resolution and reference)) 0 else 1;
        const maximum = std.math.maxInt(u128) - @as(u128, if (field == .amount) 0 else 1);
        @field(fields, name) = decimal(present, minimum, maximum) catch
            return field_error(name, "Expected a canonical decimal string in the allowed range.");
    } else {
        const maximum: u32 = if (field == .code) 65535 else std.math.maxInt(u32);
        @field(fields, name) = small_number(present, maximum) catch
            return field_error(name, "Expected an unsigned integer in the allowed range.");
        if (!resolution and @field(fields, name) == 0) {
            return field_error(name, "Expected a positive integer.");
        }
    }
    return null;
}

fn construct_command(family: Family, fields: *const ParsedFields, command: *Command) void {
    std.debug.assert(fields.id > 0);
    std.debug.assert(fields.id < std.math.maxInt(u128));
    command.* = .{ .id = fields.id, .alias = fields.alias, .native = undefined };
    switch (family) {
        .lookup_accounts => command.native = .{ .lookup = fields.id },
        .create_accounts => {
            var account = std.mem.zeroes(tigerbeetle.Account);
            account.id = fields.id;
            account.ledger = @intCast(fields.ledger);
            account.code = @intCast(fields.code);
            account.flags = fields.flags;
            command.native = .{ .account = account };
        },
        .create_transfers => {
            var transfer = std.mem.zeroes(tigerbeetle.Transfer);
            transfer.id = fields.id;
            transfer.pending_id = fields.pending_id;
            transfer.debit_account_id = fields.debit_account_id;
            transfer.credit_account_id = fields.credit_account_id;
            transfer.amount = fields.amount;
            transfer.ledger = @intCast(fields.ledger);
            transfer.code = @intCast(fields.code);
            transfer.timeout = @intCast(fields.timeout);
            transfer.flags = fields.flags;
            command.native = .{ .transfer = transfer };
        },
    }
}

fn command_relationship(command: *const Command) ?Diagnostic {
    if (command.native != .transfer) return null;
    const transfer = &command.native.transfer;
    const resolution = transfer.flags == tigerbeetle.transfer_post_pending_transfer or
        transfer.flags == tigerbeetle.transfer_void_pending_transfer;
    if (resolution and transfer.id == transfer.pending_id) {
        return field_error("pending_id", "Transfer ID and pending transfer ID must differ.");
    }
    if (transfer.debit_account_id != 0 and transfer.debit_account_id == transfer.credit_account_id) {
        return field_error("credit_account_id", "Debit and credit account IDs must differ.");
    }
    return null;
}

fn locate_diagnostic(diagnostic: Diagnostic, family: Family, index: usize, value: *const std.json.Value) Diagnostic {
    var located = diagnostic;
    located.family = family;
    located.command_index = index;
    // Projection is independent of the first validation error, including flags/unknown members.
    if (value.* == .object) {
        if (value.object.get("id")) |id| located.id = decimal(id, 1, std.math.maxInt(u128) - 1) catch null;
        if (value.object.get("alias")) |alias| located.alias = valid_alias(alias) catch null;
    }
    return located;
}

const ValidationId = struct {
    id: u128,
    command_index: usize,
};

// Even the smallest wire-valid command, {"id":"1"}, occupies ten Body bytes.
// Processor Message decoding enforces body_size_max before production validation.
const validation_id_count_max = processor_message.body_size_max / 10;

fn validation_id_less(_: void, left: ValidationId, right: ValidationId) bool {
    if (left.id == right.id) return left.command_index < right.command_index;
    return left.id < right.id;
}

fn first_duplicate_id(ids: []ValidationId) ?usize {
    std.debug.assert(ids.len <= validation_id_count_max);
    if (ids.len < 2) return null;
    std.sort.heap(ValidationId, ids, {}, validation_id_less);
    var first: ?usize = null;
    for (ids[1..], ids[0 .. ids.len - 1]) |current, previous| {
        std.debug.assert(current.command_index < ids.len);
        if (current.id != previous.id) continue;
        std.debug.assert(previous.command_index < current.command_index);
        if (first == null or current.command_index < first.?) first = current.command_index;
    }
    return first;
}

fn validate_body(body: *const std.json.Value, counts: *[3]usize) ?Diagnostic {
    counts.* = .{ 0, 0, 0 };
    if (body.* != .object) return .{ .log_code = .invalid_body, .message = "Expected a Body object." };
    if (unknown_member(&body.object, null)) |index| return .{ .log_code = .unknown_field, .member_index = index, .message = "Unknown field." };
    var ids: [validation_id_count_max]ValidationId = undefined;
    for (families, 0..) |family, family_index| {
        const list = body.object.get(@tagName(family)) orelse continue;
        if (list != .array) return field_error(@tagName(family), "Expected an array of commands.");
        counts[family_index] = list.array.items.len;
        var id_count: usize = 0;
        var first_problem: ?Diagnostic = null;
        for (list.array.items, 0..) |*value, index| {
            var command: Command = undefined;
            var diagnostic = validate_command(family, value, &command);
            if (diagnostic == null) {
                std.debug.assert(id_count == index);
                std.debug.assert(id_count < ids.len);
                ids[id_count] = .{ .id = command.id, .command_index = index };
                id_count += 1;
                diagnostic = command_relationship(&command);
            }
            if (diagnostic) |problem| {
                first_problem = locate_diagnostic(problem, family, index, value);
                break;
            }
        }
        // Excluding field failures but including relationship failures preserves precedence.
        // Only the validated prefix is sorted; the Body and execution order remain untouched.
        if (first_duplicate_id(ids[0..id_count])) |index| {
            std.debug.assert(index < list.array.items.len);
            var problem = field_error("id", "This ID repeats an earlier command's ID in the same list.");
            problem.log_code = .duplicate_id;
            return locate_diagnostic(problem, family, index, &list.array.items[index]);
        }
        if (first_problem) |problem| return problem;
    }
    const count = std.math.add(usize, counts[0], counts[1]) catch unreachable;
    const total = std.math.add(usize, count, counts[2]) catch unreachable;
    if (total == 0) return .{ .log_code = .empty_commands, .message = "At least one command is required." };
    if (total > command_count_max) return .{ .log_code = .command_limit, .message = "The Body exceeds the 64-command complete Result capacity." };
    return null;
}

fn plan_body(allocator: Allocator, body: *const std.json.Value) !Planning {
    var counts: [3]usize = undefined;
    if (validate_body(body, &counts)) |diagnostic| {
        var rejected = diagnostic;
        if (diagnostic.alias) |alias| rejected.alias = try allocator.dupe(u8, alias);
        return .{ .rejected = rejected };
    }
    const total = counts[0] + counts[1] + counts[2];
    std.debug.assert(total > 0);
    std.debug.assert(total <= command_count_max);
    const commands = try allocator.alloc(Command, total);
    errdefer allocator.free(commands);
    const outcomes = try allocator.alloc(CommandOutcome, total);
    errdefer allocator.free(outcomes);
    @memset(outcomes, .unsubmitted);
    var offset: usize = 0;
    for (families, 0..) |family, family_index| {
        if (counts[family_index] == 0) continue;
        const list = body.object.get(@tagName(family)).?.array.items;
        for (list, 0..) |*value, index| {
            const diagnostic = validate_command(family, value, &commands[offset]);
            std.debug.assert(diagnostic == null);
            if (commands[offset].alias) |alias| commands[offset].alias = try allocator.dupe(u8, alias);
            const linked = index + 1 < list.len;
            switch (commands[offset].native) {
                .account => |*account| if (linked) {
                    account.flags |= tigerbeetle.account_linked;
                },
                .transfer => |*transfer| if (linked) {
                    transfer.flags |= tigerbeetle.transfer_linked;
                },
                .lookup => {},
            }
            offset += 1;
        }
    }
    std.debug.assert(offset == total);
    return .{ .admitted = .{ .commands = commands, .outcomes = outcomes, .counts = counts } };
}

test "valid message invalid Body publishes diagnostics and admits neighbors without demo effects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const invalid = try test_body_message(allocator, 1, "{\"create_accounts\":[{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1}],\"lookup_accounts\":[null]}");
    const valid = try test_body_message(allocator, 2, "{\"lookup_accounts\":[{\"id\":\"1\"}]}");
    const event = try testEvent(allocator, &.{ invalid, valid, "{\"id\":\"broken\"}" });
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    const response = try handleInvocation(allocator, event, ExecutionAdapter.init(&execution), test_publisher(&publisher));
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(@as(u8, 0), execution.account_count);
    try std.testing.expectEqual(@as(u8, 0), execution.transfer_count);
    try std.testing.expectEqual(@as(usize, 0), execution.lookup_count);
    try std.testing.expectEqual(@as(u8, 2), publisher.send_count);
}

fn test_body_message(allocator: Allocator, id: u128, body_json: []const u8) ![]const u8 {
    const body = try std.json.parseFromSliceLeaky(std.json.Value, allocator, body_json, .{ .duplicate_field_behavior = .@"error" });
    return processor_message.encode(allocator, &.{ .operation_id = id, .tenant = "tenant-a", .body = body, .context = .null });
}

fn test_plan(allocator: Allocator, json: []const u8) !Planning {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{
        .duplicate_field_behavior = .@"error",
        .allocate = .alloc_always,
    });
    return plan_body(allocator, &value);
}

test "wire grammar and diagnostic precedence table" {
    const Case = struct { body: []const u8, family: ?Family = null, index: usize = 0, field: ?[]const u8 = null, member: ?u32 = null };
    const cases = [_]Case{
        .{ .body = "null" },                                                                                                                                                                               .{ .body = "true" },                                                                                                           .{ .body = "[]" },                                                                                                           .{ .body = "{}" },
        .{ .body = "{\"create_accounts\":[],\"lookup_accounts\":[]}" },                                                                                                                                    .{ .body = "{\"lookup_accounts\":null}", .field = "lookup_accounts" },                                                         .{ .body = "{\"lookup_accounts\":{},\"bad\":0}", .member = 1 },                                                              .{ .body = "{\"Lookup_accounts\":[]}", .member = 0 },
        .{ .body = "{\"lookup_accounts\":[\"1\"]}", .family = .lookup_accounts },                                                                                                                          .{ .body = "{\"lookup_accounts\":[null]}", .family = .lookup_accounts },                                                       .{ .body = "{\"lookup_accounts\":[{}]}", .family = .lookup_accounts, .field = "id" },                                        .{ .body = "{\"lookup_accounts\":[{\"id\":\"01\",\"alias\":\"main\",\"bad\":0}]}", .family = .lookup_accounts, .member = 2 },
        .{ .body = "{\"create_accounts\":[{\"id\":null}]}", .family = .create_accounts, .field = "flags" },                                                                                                .{ .body = "{\"create_accounts\":[{\"flags\":[],\"id\":null}]}", .family = .create_accounts, .field = "id" },                  .{ .body = "{\"lookup_accounts\":[{\"id\":\"1\"},{\"id\":\"1\"}]}", .family = .lookup_accounts, .index = 1, .field = "id" }, .{ .body = "{\"create_transfers\":[{\"id\":\"1\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"1\",\"amount\":\"0\"}]}", .family = .create_transfers, .field = "pending_id" },
        .{ .body = "{\"create_transfers\":[{\"id\":\"1\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\",\"timeout\":0}]}", .family = .create_transfers, .field = "timeout" }, .{ .body = "{\"lookup_accounts\":false,\"create_accounts\":[{\"id\":\"1\"}]}", .family = .create_accounts, .field = "flags" },
    };
    for (cases) |case| {
        errdefer std.debug.print("wire case: {s}\n", .{case.body});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const result = try test_plan(arena.allocator(), case.body);
        try std.testing.expect(result == .rejected);
        const diagnostic = result.rejected;
        try std.testing.expectEqual(case.family, diagnostic.family);
        try std.testing.expectEqual(case.index, diagnostic.command_index);
        try std.testing.expectEqual(case.member, diagnostic.member_index);
        if (case.field) |field| try std.testing.expectEqualStrings(field, diagnostic.field.?) else try std.testing.expect(diagnostic.field == null);
    }
}

test "canonical decimal IDs amounts and reference boundaries" {
    const invalid = [_][]const u8{ "0", "340282366920938463463374607431768211455", "340282366920938463463374607431768211456", "", "01", "+1", "-1", " 1", "1 ", "1.0", "1e0", "0x1", "١" };
    for (invalid) |id| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const body = try std.fmt.allocPrint(arena.allocator(), "{{\"lookup_accounts\":[{{\"id\":\"{s}\"}}]}}", .{id});
        const result = try test_plan(arena.allocator(), body);
        try std.testing.expect(result == .rejected);
        try std.testing.expectEqualStrings("id", result.rejected.field.?);
    }
    const valid = [_][]const u8{ "1", "340282366920938463463374607431768211454", "\\u0031" };
    for (valid) |id| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const body = try std.fmt.allocPrint(arena.allocator(), "{{\"lookup_accounts\":[{{\"id\":\"{s}\"}}]}}", .{id});
        try std.testing.expect((try test_plan(arena.allocator(), body)) == .admitted);
    }
    const amounts = [_][]const u8{ "0", "1", "340282366920938463463374607431768211455" };
    for (amounts) |amount| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const body = try std.fmt.allocPrint(arena.allocator(), "{{\"create_transfers\":[{{\"id\":\"1\",\"pending_id\":\"2\",\"flags\":[\"post_pending_transfer\"],\"amount\":\"{s}\"}}]}}", .{amount});
        const result = try test_plan(arena.allocator(), body);
        try std.testing.expectEqual(try std.fmt.parseInt(u128, amount, 10), result.admitted.commands[0].native.transfer.amount);
        try std.testing.expectEqual(@as(u128, 0), result.admitted.commands[0].native.transfer.debit_account_id);
    }
}

test "normalized small numbers range and negative zero" {
    const Case = struct { number: []const u8, accepted: bool };
    const cases = [_]Case{
        .{ .number = "1", .accepted = true },      .{ .number = "1.0", .accepted = true },
        .{ .number = "1e0", .accepted = true },    .{ .number = "4294967295", .accepted = true },
        .{ .number = "0", .accepted = false },     .{ .number = "-0", .accepted = false },
        .{ .number = "-0.0", .accepted = false },  .{ .number = "-1", .accepted = false },
        .{ .number = "1.5", .accepted = false },   .{ .number = "4294967296", .accepted = false },
        .{ .number = "\"1\"", .accepted = false }, .{ .number = "null", .accepted = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const json = try std.fmt.allocPrint(arena.allocator(), "{{\"create_accounts\":[{{\"id\":\"1\",\"flags\":[],\"ledger\":{s},\"code\":65535}}]}}", .{case.number});
        const queued = try test_body_message(arena.allocator(), 1, json);
        const parsed = parseRecord(arena.allocator(), "number", queued);
        try std.testing.expect(parsed == .valid);
        const result = try plan_body(arena.allocator(), &parsed.valid.body);
        errdefer std.debug.print("small number: {s}\n", .{case.number});
        try std.testing.expectEqual(case.accepted, result == .admitted);
    }
}

test "native construction preserves namespaces chain bits post defaults and original hash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"lookup_accounts":[{"id":"1","alias":"x"}],"create_transfers":[{"id":"1","flags":["pending"],"debit_account_id":"1","credit_account_id":"2","amount":"0","ledger":99,"code":1,"timeout":4294967295},{"id":"3","flags":["post_pending_transfer"],"pending_id":"1","amount":"340282366920938463463374607431768211455"}],"create_accounts":[{"id":"1","alias":"x","flags":["debits_must_not_exceed_credits"],"ledger":1,"code":1},{"id":"2","flags":[],"ledger":2,"code":1}]}
    , .{});
    const before = try operation.operationHash("tenant", "test", &body);
    const plan = (try plan_body(arena.allocator(), &body)).admitted;
    try std.testing.expectEqualSlices(usize, &.{ 2, 2, 1 }, &plan.counts);
    var expected_account = std.mem.zeroes(tigerbeetle.Account);
    expected_account.id = 1;
    expected_account.flags = 3;
    expected_account.ledger = 1;
    expected_account.code = 1;
    try std.testing.expectEqualDeep(expected_account, plan.commands[0].native.account);
    try std.testing.expectEqual(@as(u16, 0), plan.commands[1].native.account.flags);
    var expected_transfer = std.mem.zeroes(tigerbeetle.Transfer);
    expected_transfer.id = 1;
    expected_transfer.flags = 3;
    expected_transfer.debit_account_id = 1;
    expected_transfer.credit_account_id = 2;
    expected_transfer.ledger = 99;
    expected_transfer.code = 1;
    expected_transfer.timeout = 4294967295;
    try std.testing.expectEqualDeep(expected_transfer, plan.commands[2].native.transfer);
    expected_transfer = std.mem.zeroes(tigerbeetle.Transfer);
    expected_transfer.id = 3;
    expected_transfer.pending_id = 1;
    expected_transfer.flags = 4;
    expected_transfer.amount = std.math.maxInt(u128);
    try std.testing.expectEqualDeep(expected_transfer, plan.commands[3].native.transfer);
    try std.testing.expectEqual(@as(u128, 1), plan.commands[4].native.lookup);
    const after = try operation.operationHash("tenant", "test", &body);
    try std.testing.expectEqualSlices(u8, &before, &after);
    for (plan.outcomes) |outcome| try std.testing.expect(outcome == .unsubmitted);
}

test "void chain construction and lost-reply replay retain original native requests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body =
        \\{"create_transfers":[{"id":"11","flags":["pending"],"debit_account_id":"1","credit_account_id":"2","amount":"9","ledger":1,"code":1,"timeout":60},{"id":"12","flags":["void_pending_transfer"],"pending_id":"11","amount":"0"}]}
    ;
    const first = (try test_plan(arena.allocator(), body)).admitted;
    const replay = (try test_plan(arena.allocator(), body)).admitted;
    try std.testing.expectEqualDeep(first.commands[0].native.transfer, replay.commands[0].native.transfer);
    try std.testing.expectEqualDeep(first.commands[1].native.transfer, replay.commands[1].native.transfer);
    try std.testing.expectEqual(@as(u16, tigerbeetle.transfer_pending | tigerbeetle.transfer_linked), first.commands[0].native.transfer.flags);
    try std.testing.expectEqual(@as(u16, tigerbeetle.transfer_void_pending_transfer), first.commands[1].native.transfer.flags);
    try std.testing.expectEqual(@as(u128, 0), first.commands[1].native.transfer.amount);
    const Result = tigerbeetle.CreateTransferResult;
    var statuses = @as([2]Result, @splat(std.mem.zeroes(Result)));
    statuses[0].status = tigerbeetle.transfer_exists;
    statuses[1].status = tigerbeetle.transfer_linked_event_failed;
    try std.testing.expectEqual(ChainState.accepted, try classify_chain(.create_transfers, &statuses));
    statuses[0].status = tigerbeetle.transfer_linked_event_failed;
    statuses[1].status = tigerbeetle.transfer_exists;
    try std.testing.expectEqual(ChainState.rejected, try classify_chain(.create_transfers, &statuses));
    statuses[1].status = 123456;
    try std.testing.expectEqual(ChainState.rejected, try classify_chain(.create_transfers, &statuses));
}

test "aliases preserve escaped UTF-8 bytes and reject invalid decoded lengths" {
    const aliases = [_][]const u8{ "a", &@as([64]u8, @splat(' ')), std.mem.asBytes(&@as([32][2]u8, @splat("é".*))), "\\u0000", "é", "\\u0061" };
    const decoded = [_][]const u8{ "a", &@as([64]u8, @splat(' ')), std.mem.asBytes(&@as([32][2]u8, @splat("é".*))), "\x00", "é", "a" };
    for (aliases, decoded) |alias, expected| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const json = try std.fmt.allocPrint(arena.allocator(), "{{\"lookup_accounts\":[{{\"id\":\"1\",\"alias\":\"{s}\"}}]}}", .{alias});
        const plan = (try test_plan(arena.allocator(), json)).admitted;
        try std.testing.expectEqualStrings(expected, plan.commands[0].alias.?);
    }
    const invalid = [_][]const u8{ "", &@as([65]u8, @splat('a')), std.mem.asBytes(&@as([32][2]u8, @splat("é".*))) ++ "a" };
    for (invalid) |alias| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const json = try std.fmt.allocPrint(arena.allocator(), "{{\"lookup_accounts\":[{{\"id\":\"1\",\"alias\":\"{s}\"}}]}}", .{alias});
        const result = try test_plan(arena.allocator(), json);
        try std.testing.expectEqualStrings("alias", result.rejected.field.?);
        try std.testing.expect(result.rejected.alias == null);
    }
}

fn lookup_body(allocator: Allocator, count: usize, bad_suffix: bool) ![]u8 {
    std.debug.assert(count <= 100);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    try writer.writer.writeAll("{\"lookup_accounts\":[");
    for (0..count) |index| {
        if (index != 0) try writer.writer.writeByte(',');
        try writer.writer.print("{{\"id\":\"{d}\"}}", .{index + 1});
    }
    if (bad_suffix) try writer.writer.writeAll(",{\"id\":\"0\"}");
    try writer.writer.writeAll("]}");
    return writer.toOwnedSlice();
}

test "64 commands admitted 65 rejected and later wire error wins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]usize{ 64, 65 }) |count| {
        const body = try lookup_body(arena.allocator(), count, false);
        const result = try test_plan(arena.allocator(), body);
        try std.testing.expectEqual(count == 64, result == .admitted);
        if (result == .rejected) try std.testing.expect(result.rejected.family == null);
    }
    const body = try lookup_body(arena.allocator(), 65, true);
    const result = try test_plan(arena.allocator(), body);
    try std.testing.expectEqual(@as(usize, 65), result.rejected.command_index);
    try std.testing.expectEqualStrings("id", result.rejected.field.?);
}

test "diagnostic prefix and independent projection have exact Result shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try test_plan(arena.allocator(), "{\"lookup_accounts\":[{\"id\":\"1\"},{\"id\":\"01\",\"alias\":\"main\",\"unexpected\":true},{\"id\":\"3\"}]}");
    const buffer = try arena.allocator().create([operation.result_size_max]u8);
    const encoded = write_diagnostic(buffer, &result.rejected);
    var writer: std.Io.Writer.Allocating = .init(arena.allocator());
    try writer.writer.writeAll(encoded);
    try std.testing.expectEqualStrings(
        \\{"create_accounts":[],"create_transfers":[],"lookup_accounts":[null,{"error_code":null,"alias":"main","message":"Unknown field.","member_index":2}]}
    , writer.written());
}

test "field mode matrix rejects omissions prohibited fields and unsupported flags" {
    const bodies = [_][]const u8{
        "{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1}",
        "{\"id\":\"1\",\"flags\":[],\"debit_account_id\":\"2\",\"credit_account_id\":\"3\",\"amount\":\"0\",\"ledger\":1,\"code\":1}",
        "{\"id\":\"1\",\"flags\":[\"pending\"],\"debit_account_id\":\"2\",\"credit_account_id\":\"3\",\"amount\":\"0\",\"ledger\":1,\"code\":1,\"timeout\":1}",
        "{\"id\":\"1\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\"}",
        "{\"id\":\"1\",\"flags\":[\"void_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\"}",
    };
    for (bodies, 0..) |json, mode| {
        const family: Family = if (mode == 0) .create_accounts else .create_transfers;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const original = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        // Every member in these minimal mode fixtures is mandatory.
        for (original.object.keys()) |name| {
            var value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
            _ = value.object.orderedRemove(name);
            var command: Command = undefined;
            const diagnostic = validate_command(family, &value, &command).?;
            try std.testing.expectEqualStrings(name, diagnostic.field.?);
        }
        const prohibited = [_][]const u8{ "user_data_128", "user_data_64", "user_data_32", "timestamp", "reserved", "debits_pending", "debits_posted", "credits_pending", "credits_posted", "linked", "mode", "unexpected" };
        for (prohibited) |name| {
            var value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
            try value.object.put(allocator, name, .{ .integer = 0 });
            var command: Command = undefined;
            const diagnostic = validate_command(family, &value, &command).?;
            try std.testing.expectEqual(@as(?u32, @intCast(original.object.count())), diagnostic.member_index);
        }
        const invalid_flags: []const u32 = if (family == .create_accounts)
            &.{ 1, 3, 5, 6, 7, 9, 11, 13, 14, 15, 16, 32, 64, 128, 256, 65535, 65536 }
        else
            &.{ 1, 3, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15, 16, 32, 64, 128, 256, 65535, 65536 };
        for (invalid_flags) |flags| {
            var value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
            try value.object.put(allocator, "flags", .{ .integer = flags });
            var command: Command = undefined;
            const diagnostic = validate_command(family, &value, &command).?;
            try std.testing.expectEqualStrings("flags", diagnostic.field.?);
        }
        // A valid required value becoming null always rejects at that same field.
        for (original.object.keys()) |name| {
            var value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
            try value.object.put(allocator, name, .null);
            var command: Command = undefined;
            try std.testing.expectEqualStrings(name, validate_command(family, &value, &command).?.field.?);
        }
        if (mode == 1 or mode == 2) {
            var value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
            try value.object.put(allocator, "pending_id", .{ .string = "0" });
            var command: Command = undefined;
            try std.testing.expectEqualStrings("pending_id", validate_command(family, &value, &command).?.field.?);
        }
        if (mode == 1 or mode == 3 or mode == 4) {
            var value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
            try value.object.put(allocator, "timeout", .{ .integer = 0 });
            var command: Command = undefined;
            try std.testing.expectEqualStrings("timeout", validate_command(family, &value, &command).?.field.?);
        }
    }
}

test "account flag combinations and transfer modes are exact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]u16{ 0, 2, 4, 8, 10, 12 }) |flags| {
        const json = try std.fmt.allocPrint(
            allocator,
            "{{\"create_accounts\":[{{\"id\":\"1\",\"flags\":{s},\"ledger\":1,\"code\":1}}]}}",
            .{switch (flags) {
                0 => "[]",
                2 => "[\"debits_must_not_exceed_credits\"]",
                4 => "[\"credits_must_not_exceed_debits\"]",
                8 => "[\"history\"]",
                10 => "[\"history\",\"debits_must_not_exceed_credits\"]",
                12 => "[\"credits_must_not_exceed_debits\",\"history\"]",
                else => unreachable,
            }},
        );
        const plan = (try test_plan(allocator, json)).admitted;
        try std.testing.expectEqual(flags, plan.commands[0].native.account.flags);
    }
    for ([_]u16{ 0, 2, 4, 8 }) |flags| {
        const json = if (flags == 4 or flags == 8)
            try std.fmt.allocPrint(
                allocator,
                "{{\"create_transfers\":[{{\"id\":\"1\",\"pending_id\":\"2\",\"flags\":[\"{s}\"],\"amount\":\"0\"}}]}}",
                .{if (flags == 4) "post_pending_transfer" else "void_pending_transfer"},
            )
        else
            try std.fmt.allocPrint(
                allocator,
                "{{\"create_transfers\":[{{\"id\":\"1\",\"flags\":{s},\"debit_account_id\":\"2\",\"credit_account_id\":\"3\",\"amount\":\"0\",\"ledger\":1,\"code\":1{s}}}]}}",
                .{ if (flags == 2) "[\"pending\"]" else "[]", if (flags == 2) ",\"timeout\":1" else "" },
            );
        const plan = (try test_plan(allocator, json)).admitted;
        try std.testing.expectEqual(flags, plan.commands[0].native.transfer.flags);
    }
}

test "named flags reject unsupported duplicate conflicting and wrong-typed input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { family: Family, flags: []const u8 }{
        .{ .family = .create_accounts, .flags = "0" },
        .{ .family = .create_accounts, .flags = "null" },
        .{ .family = .create_accounts, .flags = "{}" },
        .{ .family = .create_accounts, .flags = "[2]" },
        .{ .family = .create_accounts, .flags = "[\"linked\"]" },
        .{ .family = .create_accounts, .flags = "[\"imported\"]" },
        .{ .family = .create_accounts, .flags = "[\"closed\"]" },
        .{ .family = .create_accounts, .flags = "[\"History\"]" },
        .{ .family = .create_accounts, .flags = "[\"history\",\"history\"]" },
        .{ .family = .create_accounts, .flags = "[\"debits_must_not_exceed_credits\",\"credits_must_not_exceed_debits\"]" },
        .{ .family = .create_transfers, .flags = "0" },
        .{ .family = .create_transfers, .flags = "[\"pending\",\"pending\"]" },
        .{ .family = .create_transfers, .flags = "[\"pending\",\"post_pending_transfer\"]" },
        .{ .family = .create_transfers, .flags = "[\"linked\"]" },
        .{ .family = .create_transfers, .flags = "[\"unknown\"]" },
    };
    for (cases) |case| {
        const json = if (case.family == .create_accounts)
            try std.fmt.allocPrint(allocator, "{{\"create_accounts\":[{{\"id\":\"1\",\"flags\":{s},\"ledger\":1,\"code\":1}}]}}", .{case.flags})
        else
            try std.fmt.allocPrint(allocator, "{{\"create_transfers\":[{{\"id\":\"1\",\"flags\":{s},\"debit_account_id\":\"2\",\"credit_account_id\":\"3\",\"amount\":\"0\",\"ledger\":1,\"code\":1}}]}}", .{case.flags});
        const plan = try test_plan(allocator, json);
        try std.testing.expect(plan == .rejected);
        try std.testing.expectEqualStrings("flags", plan.rejected.field.?);
    }
}

test "void fields inherit and direct relationships retain diagnostic precedence" {
    const cases = [_]struct { command: []const u8, field: ?[]const u8 }{
        .{ .command = "{\"id\":\"1\",\"flags\":[\"void_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\"}", .field = null },
        .{ .command = "{\"id\":\"1\",\"flags\":[\"void_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"42\",\"debit_account_id\":\"0\",\"credit_account_id\":\"0\",\"ledger\":0,\"code\":0}", .field = null },
        .{ .command = "{\"id\":\"1\",\"flags\":[\"void_pending_transfer\"],\"pending_id\":\"1\",\"amount\":\"0\"}", .field = "pending_id" },
        .{ .command = "{\"id\":\"1\",\"flags\":[\"void_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\",\"debit_account_id\":\"3\",\"credit_account_id\":\"3\"}", .field = "credit_account_id" },
        .{ .command = "{\"id\":\"1\",\"flags\":[\"void_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\",\"timeout\":0}", .field = "timeout" },
        .{ .command = "{\"id\":\"1\",\"flags\":[\"void_pending_transfer\"],\"pending_id\":\"2\"}", .field = "amount" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const json = try std.fmt.allocPrint(arena.allocator(), "{{\"create_transfers\":[{s}]}}", .{case.command});
        const plan = try test_plan(arena.allocator(), json);
        if (case.field) |field| {
            try std.testing.expectEqualStrings(field, plan.rejected.field.?);
        } else {
            try std.testing.expectEqual(@as(u16, 8), plan.admitted.commands[0].native.transfer.flags);
        }
    }
}

test "duplicates precede direct relationships and post references retain zero inheritance" {
    const cases = [_]struct { body: []const u8, field: ?[]const u8 }{
        .{ .body = "{\"create_accounts\":[{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1},{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1}]}", .field = "id" },
        .{ .body = "{\"create_transfers\":[{\"id\":\"1\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\"},{\"id\":\"1\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"1\",\"amount\":\"0\"}]}", .field = "id" },
        .{ .body = "{\"create_transfers\":[{\"id\":\"1\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\",\"debit_account_id\":\"3\",\"credit_account_id\":\"3\"}]}", .field = "credit_account_id" },
        .{ .body = "{\"create_transfers\":[{\"id\":\"1\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\",\"debit_account_id\":\"0\",\"credit_account_id\":\"0\",\"ledger\":0,\"code\":0}]}", .field = null },
        .{ .body = "{\"create_transfers\":[{\"id\":\"1\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\",\"debit_account_id\":\"3\"}]}", .field = null },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const result = try test_plan(arena.allocator(), case.body);
        if (case.field) |field| try std.testing.expectEqualStrings(field, result.rejected.field.?) else try std.testing.expect(result == .admitted);
    }
}

test "sorted duplicate validation preserves original diagnostic precedence" {
    const cases = [_]struct { body: []const u8, index: usize, field: []const u8 }{
        .{ .body =
        \\{"lookup_accounts":[{"id":"9"},{"id":"9"},{"id":"1"},{"id":"1"},{"id":"9"}]}
        , .index = 1, .field = "id" },
        .{ .body =
        \\{"lookup_accounts":[{"id":"340282366920938463463374607431768211454"},{"id":"1"},{"id":"340282366920938463463374607431768211454"}]}
        , .index = 2, .field = "id" },
        .{ .body =
        \\{"lookup_accounts":[{"id":"1"},{"id":"1","alias":null}]}
        , .index = 1, .field = "alias" },
        .{ .body =
        \\{"lookup_accounts":[{"id":"1"},{"id":"1"},{"id":"2","alias":null}]}
        , .index = 1, .field = "id" },
        .{ .body =
        \\{"lookup_accounts":[{"id":"1","alias":null},{"id":"2"},{"id":"2"}]}
        , .index = 0, .field = "alias" },
        .{ .body =
        \\{"create_transfers":[{"id":"1","flags":["post_pending_transfer"],"pending_id":"1","amount":"0"},{"id":"1","flags":["post_pending_transfer"],"pending_id":"2","amount":"0"}]}
        , .index = 0, .field = "pending_id" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const result = try test_plan(arena.allocator(), case.body);
        try std.testing.expect(result == .rejected);
        try std.testing.expectEqual(case.index, result.rejected.command_index);
        try std.testing.expectEqualStrings(case.field, result.rejected.field.?);
    }
}

test "stack duplicate validation covers near-limit Bodies beyond admission" {
    for (0..3) |scenario| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var body: std.Io.Writer.Allocating = .init(arena.allocator());
        try body.writer.writeAll("{\"lookup_accounts\":[");
        // Three hundred descending IDs exercise sorting and approach the 4 KiB boundary.
        for (0..300) |index| {
            if (index != 0) try body.writer.writeByte(',');
            const id: usize = if (scenario == 1 and index == 299) 300 else 300 - index;
            try body.writer.print("{{\"id\":\"{d}\"", .{id});
            if (scenario == 2 and index == 299) try body.writer.writeAll(",\"alias\":null");
            try body.writer.writeByte('}');
        }
        try body.writer.writeAll("]}");
        try std.testing.expect(body.written().len > 3800);
        try std.testing.expect(body.written().len <= operation.body_size_max);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body.written(), .{});
        // These diagnostics have no alias, so validation needs no allocation.
        const result = try plan_body(std.testing.failing_allocator, &parsed);
        try std.testing.expect(result == .rejected);
        if (scenario == 0) {
            try std.testing.expectEqualStrings("The Body exceeds the 64-command complete Result capacity.", result.rejected.message);
        } else {
            try std.testing.expectEqual(@as(usize, 299), result.rejected.command_index);
            try std.testing.expectEqualStrings(if (scenario == 1) "id" else "alias", result.rejected.field.?);
        }
    }
}

test "invalid envelopes never salvage an ID or publish Completion" {
    const invalid_bodies = [_][]const u8{
        "{\"lookup_accounts\":[],\"lookup_\\u0061ccounts\":[]}",
        "{\"lookup_accounts\":[{\"id\":\"1\",\"\\u0069d\":\"1\"}]}",
        "{\"lookup_accounts\":[}",
        "\"" ++ &@as([4097]u8, @splat('a')) ++ "\"",
        "{\"lookup_accounts\":[{\"id\":\"1\",\"alias\":\"\xff\"}]}",
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for (invalid_bodies) |body| {
        const message = try std.fmt.allocPrint(allocator, "{{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"tenant\":\"tenant-a\",\"name\":\"test\",\"body\":{s},\"state\":\"SUBMITTED\",\"last_updated\":1700000000,\"expires_at\":1700086400,\"hash\":\"" ++ std.mem.asBytes(&@as([32][2]u8, @splat("ab".*))) ++ "\"}}", .{body});
        if (operation.parseOutputJSON(allocator, message)) |_| {
            return error.InvalidEnvelopeWasAccepted;
        } else |err| {
            try std.testing.expect(err != error.OutOfMemory);
        }
        try std.testing.expect(parseRecord(allocator, "bad", message) == .acknowledged);
    }
    const mismatch = try test_legacy_message(allocator, 1);
    try std.testing.expect(parseRecord(allocator, "hash", mismatch) == .acknowledged);
    const event = try testEvent(allocator, &.{mismatch});
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", try handleInvocation(allocator, event, ExecutionAdapter.init(&execution), test_publisher(&publisher)));
    try std.testing.expectEqual(@as(u8, 0), publisher.send_count);
    try std.testing.expectEqual(@as(u8, 0), execution.account_count);
}

test "preflight publication failure retries only represented source records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const message = try test_body_message(allocator, 1, "true");
    const event = try testEvent(allocator, &.{ message, "malformed", message });
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{ .send_error = error.SendFailed };
    const response = try handleInvocation(allocator, event, ExecutionAdapter.init(&execution), test_publisher(&publisher));
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"},{\"itemIdentifier\":\"message-2\"}]}", response);
    try std.testing.expectEqual(@as(u8, 0), execution.account_count);
    try std.testing.expectEqual(@as(u8, 0), execution.transfer_count);
    try std.testing.expectEqual(1, publisher.requests);
    try std.testing.expectEqual(2, publisher.send_count);
}

fn planning_allocation_case(allocator: Allocator, body: *const std.json.Value) !void {
    const result = try plan_body(allocator, body);
    defer allocator.free(result.admitted.commands);
    defer allocator.free(result.admitted.outcomes);
    try std.testing.expectEqual(@as(usize, 1), result.admitted.commands.len);
}

test "typed command and outcome allocation failures are reachable without effects or leaks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"lookup_accounts\":[{\"id\":\"1\"}]}", .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, planning_allocation_case, .{&body});
    const message = try test_body_message(arena.allocator(), 1, "{\"lookup_accounts\":[{\"id\":\"1\"}]}");
    const queued = parseRecord(arena.allocator(), "valid", message).valid;
    try std.testing.expectError(error.OutOfMemory, plan_body(std.testing.failing_allocator, &queued.body));
    const invalid_message = try test_body_message(arena.allocator(), 2, "true");
    const invalid = parseRecord(arena.allocator(), "invalid", invalid_message).valid;
    try std.testing.expect((try plan_body(std.testing.failing_allocator, &invalid.body)) == .rejected);
}

test "seeded family mixes admit uniformly and preserve independent positions" {
    const seed: u64 = 0x02ad_1155_2026;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    for (0..96) |case_index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const count: usize = if (case_index < 2) (if (case_index == 0) 64 else 65) else 40;
        var counts = @as([3]usize, @splat(0));
        if (case_index < 6) {
            counts[case_index / 2] = count;
        } else {
            for (0..count) |_| counts[random.uintLessThan(usize, 3)] += 1;
        }
        var writer: std.Io.Writer.Allocating = .init(allocator);
        try writer.writer.writeByte('{');
        for (families, 0..) |family, fi| {
            if (fi != 0) try writer.writer.writeByte(',');
            try writer.writer.print("\"{s}\":[", .{@tagName(family)});
            for (0..counts[fi]) |index| {
                if (index != 0) try writer.writer.writeByte(',');
                try writer.writer.print("{{\"id\":\"{d}\"", .{index + 1});
                switch (family) {
                    .create_accounts => try writer.writer.writeAll(",\"flags\":[],\"ledger\":1,\"code\":1"),
                    .create_transfers => try writer.writer.writeAll(",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"999\",\"amount\":\"0\""),
                    .lookup_accounts => {},
                }
                try writer.writer.writeByte('}');
            }
            try writer.writer.writeByte(']');
        }
        try writer.writer.writeByte('}');
        errdefer std.debug.print("seed={x} case={d} input={s}\n", .{ seed, case_index, writer.written() });
        try std.testing.expect(writer.written().len <= 4096);
        const result = try test_plan(allocator, writer.written());
        try std.testing.expectEqual(count <= 64, result == .admitted);
        if (result == .admitted) {
            try std.testing.expectEqualSlices(usize, &counts, &result.admitted.counts);
            var offset: usize = 0;
            for (counts, 0..) |family_count, fi| {
                for (0..family_count) |index| {
                    const command = &result.admitted.commands[offset];
                    try std.testing.expectEqual(@as(u128, index + 1), command.id);
                    if (fi < 2) {
                        const flags = if (fi == 0) command.native.account.flags else command.native.transfer.flags;
                        try std.testing.expectEqual(index + 1 < family_count, flags & 1 != 0);
                    }
                    offset += 1;
                }
            }
        }
    }
}

test "canonical creation names fit the complete Result size bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const commands = try allocator.alloc(Command, 64);
    const outcomes = try allocator.alloc(CommandOutcome, 64);
    const scratch = try allocator.create([operation.result_size_max]u8);
    inline for (.{ Family.create_accounts, Family.create_transfers }) |family| {
        // Enumerate the pinned status range plus the separate created sentinel.
        for (0..70) |index| {
            const code: u32 = if (index == 69) 0xffffffff else @intCast(index);
            const name = if (family == .create_accounts)
                tigerbeetle.create_account_status_name(code)
            else
                tigerbeetle.create_transfer_status_name(code);
            if (name == null) continue;
            for (commands, outcomes) |*command, *outcome| {
                command.* = .{
                    .id = std.math.maxInt(u128) - 1,
                    .alias = &@as([64]u8, @splat('\x00')),
                    .native = if (family == .create_accounts)
                        .{ .account = std.mem.zeroes(tigerbeetle.Account) }
                    else
                        .{ .transfer = std.mem.zeroes(tigerbeetle.Transfer) },
                };
                outcome.* = .{ .created = code };
            }
            const plan: Plan = .{
                .commands = commands,
                .outcomes = outcomes,
                .counts = if (family == .create_accounts) .{ 64, 0, 0 } else .{ 0, 64, 0 },
            };
            const encoded = try write_result(scratch, &plan);
            // The existing maximal lookup/message shape still dominates creation results.
            try std.testing.expect(encoded.len < 91933);
        }
    }
}

test "bounded serializer fixtures establish complete Result and diagnostic size proofs" {
    // Artificial maximal shapes reserve all escaping, not a claim about a realizable Body.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const commands = try allocator.alloc(Command, 64);
    const outcomes = try allocator.alloc(CommandOutcome, 64);
    for (commands, outcomes) |*command, *outcome| {
        command.* = .{ .id = std.math.maxInt(u128) - 1, .alias = &@as([64]u8, @splat('\x00')), .native = .{ .lookup = std.math.maxInt(u128) - 1 } };
        outcome.* = .{ .missing = &@as([160]u8, @splat('\x00')) };
    }
    const scratch = try allocator.create([operation.result_size_max]u8);
    var entry_writer = std.Io.Writer.fixed(scratch);
    try write_outcome(&entry_writer, &commands[0], &outcomes[0]);
    try std.testing.expectEqual(@as(usize, 1387), entry_writer.buffered().len);
    var plan: Plan = .{ .commands = commands, .outcomes = outcomes, .counts = .{ 0, 0, 64 } };
    try std.testing.expectEqual(@as(usize, 88896), (try write_result(scratch, &plan)).len);
    plan = .{ .commands = commands[0..0], .outcomes = outcomes[0..0], .counts = .{ 0, 0, 0 } };
    try std.testing.expectEqual(@as(usize, 65), (try write_result(scratch, &plan)).len);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    const diagnostic: Diagnostic = .{
        .family = .lookup_accounts,
        .command_index = 409,
        .id = std.math.maxInt(u128) - 1,
        .alias = &@as([64]u8, @splat('\x00')),
        .message = &@as([160]u8, @splat('\x00')),
        .field = "credit_account_id",
    };
    writer.clearRetainingCapacity();
    const buffer = try arena.allocator().create([operation.result_size_max]u8);
    const encoded = write_diagnostic(buffer, &diagnostic);
    try writer.writer.writeAll(encoded);
    try std.testing.expectEqual(@as(usize, 3525), writer.written().len);
    _ = try test_interpret_body(arena.allocator(), writer.written());
}

test "hash normalization and explicit default identity remain unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const jsons = [_][]const u8{
        "{\"create_transfers\":[{\"id\":\"1\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\"}]}",
        "{ \"create_transfers\" : [ {\"id\":\"\\u0031\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\"} ] }",
        "{\"create_transfers\":[{\"id\":\"1\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\",\"ledger\":0}]}",
        "{\"create_transfers\":[{\"flags\":[\"post_pending_transfer\"],\"id\":\"1\",\"pending_id\":\"2\",\"amount\":\"0\"}]}",
    };
    var hashes: [4][32]u8 = undefined;
    var records: [4]tigerbeetle.Transfer = undefined;
    for (jsons, 0..) |json, index| {
        const message = try test_body_message(arena.allocator(), 1, json);
        const parsed = parseRecord(arena.allocator(), "hash", message).valid;
        hashes[index] = try operation.operationHash("tenant-a", "test", &parsed.body);
        records[index] = (try plan_body(arena.allocator(), &parsed.body)).admitted.commands[0].native.transfer;
    }
    try std.testing.expectEqualSlices(u8, &hashes[0], &hashes[1]);
    try std.testing.expect(!std.mem.eql(u8, &hashes[0], &hashes[2]));
    try std.testing.expect(!std.mem.eql(u8, &hashes[0], &hashes[3]));
    for (records[1..]) |record| try std.testing.expectEqualDeep(records[0], record);
}

test "routed numeric boundary table covers code timeout amount and every reference" {
    const pending = "{\"id\":\"1\",\"flags\":[\"pending\"],\"debit_account_id\":\"2\",\"credit_account_id\":\"3\",\"amount\":\"0\",\"ledger\":1,\"code\":1,\"timeout\":1}";
    const post = "{\"id\":\"1\",\"flags\":[\"post_pending_transfer\"],\"pending_id\":\"2\",\"amount\":\"0\"}";
    const Case = struct { field: []const u8, raw: []const u8, accepted: bool = false, post: bool = false };
    const cases = [_]Case{
        .{ .field = "code", .raw = "0" },                                                                                 .{ .field = "code", .raw = "65535", .accepted = true },
        .{ .field = "code", .raw = "65536" },                                                                             .{ .field = "code", .raw = "-0" },
        .{ .field = "code", .raw = "1.5" },                                                                               .{ .field = "code", .raw = "\"1\"" },
        .{ .field = "timeout", .raw = "0" },                                                                              .{ .field = "timeout", .raw = "0.0" },
        .{ .field = "timeout", .raw = "-0" },                                                                             .{ .field = "timeout", .raw = "-1" },
        .{ .field = "timeout", .raw = "1.5" },                                                                            .{ .field = "timeout", .raw = "\"1\"" },
        .{ .field = "timeout", .raw = "4294967295", .accepted = true },                                                   .{ .field = "timeout", .raw = "4294967296" },
        .{ .field = "timeout", .raw = "1e0", .accepted = true },                                                          .{ .field = "amount", .raw = "0" },
        .{ .field = "amount", .raw = "\"00\"" },                                                                          .{ .field = "amount", .raw = "\"340282366920938463463374607431768211456\"" },
        .{ .field = "amount", .raw = "\"340282366920938463463374607431768211455\"", .accepted = true },                   .{ .field = "debit_account_id", .raw = "\"0\"" },
        .{ .field = "debit_account_id", .raw = "\"340282366920938463463374607431768211454\"", .accepted = true },         .{ .field = "debit_account_id", .raw = "\"340282366920938463463374607431768211455\"" },
        .{ .field = "credit_account_id", .raw = "3" },                                                                    .{ .field = "credit_account_id", .raw = "\"03\"" },
        .{ .field = "credit_account_id", .raw = "\"0\"", .post = true, .accepted = true },                                .{ .field = "credit_account_id", .raw = "\"340282366920938463463374607431768211455\"", .post = true },
        .{ .field = "pending_id", .raw = "\"0\"", .post = true },                                                         .{ .field = "pending_id", .raw = "\"340282366920938463463374607431768211455\"", .post = true },
        .{ .field = "pending_id", .raw = "\"340282366920938463463374607431768211454\"", .post = true, .accepted = true }, .{ .field = "pending_id", .raw = "2", .post = true },
        .{ .field = "pending_id", .raw = "\"02\"", .post = true },                                                        .{ .field = "flags", .raw = "\"2\"" },
        .{ .field = "flags", .raw = "-0" },                                                                               .{ .field = "flags", .raw = "2.5" },
        .{ .field = "flags", .raw = "2e0" },
    };
    for (cases) |case| {
        errdefer std.debug.print("field={s} input={s} post={}\n", .{ case.field, case.raw, case.post });
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, if (case.post) post else pending, .{});
        const raw = try std.json.parseFromSliceLeaky(std.json.Value, allocator, case.raw, .{});
        try value.object.put(allocator, case.field, raw);
        var command: Command = undefined;
        const diagnostic = validate_command(.create_transfers, &value, &command);
        try std.testing.expectEqual(case.accepted, diagnostic == null);
        if (diagnostic) |problem| try std.testing.expectEqualStrings(case.field, problem.field.?);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rejected = try test_plan(arena.allocator(), "{\"create_accounts\":[{\"id\":\"1\",\"alias\":null,\"flags\":6,\"ledger\":1,\"code\":1}]}");
    try std.testing.expectEqualStrings("flags", rejected.rejected.field.?);
    try std.testing.expectEqual(@as(?u128, 1), rejected.rejected.id);
    try std.testing.expect(rejected.rejected.alias == null);
}

test "Body-level diagnostics encode empty families and one payload error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const planning = try test_plan(arena.allocator(), "{\"lookup_accounts\":{}}");
    const buffer = try arena.allocator().create([operation.result_size_max]u8);
    const encoded = write_diagnostic(buffer, &planning.rejected);
    var writer: std.Io.Writer.Allocating = .init(arena.allocator());
    try writer.writer.writeAll(encoded);
    try std.testing.expectEqualStrings(
        \\{"create_accounts":[],"create_transfers":[],"lookup_accounts":[],"error":{"message":"Expected an array of commands.","field":"lookup_accounts"}}
    , writer.written());
}

test "direct Result writer preserves replay positions and refuses unfinished work" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plan = (try test_plan(arena.allocator(), "{\"create_accounts\":[{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1},{\"id\":\"2\",\"flags\":[],\"ledger\":1,\"code\":1}]}")).admitted;
    const buffer = try arena.allocator().create([operation.result_size_max]u8);
    try std.testing.expectError(error.UnfinishedOperation, write_result(buffer, &plan));
    plan.outcomes[0] = .{ .created = 21 };
    plan.outcomes[1] = .{ .created = 1 };
    try std.testing.expectEqualStrings(
        "{\"create_accounts\":[{\"error_code\":\"exists\"},{\"error_code\":\"linked_event_failed\"}],\"create_transfers\":[],\"lookup_accounts\":[]}",
        try write_result(buffer, &plan),
    );
}

// Preserve native outcomes; terminal interpretation belongs to the final processor.
fn write_result(
    buffer: *[operation.result_size_max]u8,
    plan: *const Plan,
) ![]const u8 {
    std.debug.assert(plan.commands.len <= command_count_max);
    std.debug.assert(plan.commands.len == plan.outcomes.len);
    std.debug.assert(plan.commands.len == plan.counts[0] + plan.counts[1] + plan.counts[2]);
    for (plan.outcomes) |*outcome| {
        if (outcome.* == .unsubmitted) return error.UnfinishedOperation;
        if (outcome.* == .found and outcome.found.flags & ~account_output_flags_mask != 0) {
            return error.UnsupportedTigerBeetleAccountFlags;
        }
    }
    var writer = std.Io.Writer.fixed(buffer);
    writer.writeAll("{") catch unreachable;
    var offset: usize = 0;
    for (families, 0..) |family, family_index| {
        if (family_index != 0) writer.writeAll(",") catch unreachable;
        writer.print("\"{s}\":[", .{@tagName(family)}) catch unreachable;
        for (0..plan.counts[family_index]) |index| {
            if (index != 0) writer.writeAll(",") catch unreachable;
            write_outcome(&writer, &plan.commands[offset], &plan.outcomes[offset]) catch unreachable;
            offset += 1;
        }
        writer.writeAll("]") catch unreachable;
    }
    writer.writeAll("}") catch unreachable;
    return writer.buffered();
}

fn write_alias(writer: *std.Io.Writer, alias: ?[]const u8) !void {
    if (alias) |text| {
        std.debug.assert(text.len <= 64);
        std.debug.assert(std.unicode.utf8ValidateSlice(text));
        try writer.writeAll(",\"alias\":");
        try std.json.Stringify.value(text, .{}, writer);
    }
}

fn write_message(writer: *std.Io.Writer, message: []const u8) !void {
    std.debug.assert(message.len > 0);
    std.debug.assert(message.len <= 160);
    std.debug.assert(std.unicode.utf8ValidateSlice(message));
    try writer.writeAll("\"message\":");
    try std.json.Stringify.value(message, .{}, writer);
}

fn write_outcome(writer: *std.Io.Writer, command: *const Command, outcome: *const CommandOutcome) !void {
    std.debug.assert(command.id > 0);
    std.debug.assert(command.id < std.math.maxInt(u128));
    switch (outcome.*) {
        .created => std.debug.assert(command.native != .lookup),
        .found, .missing => std.debug.assert(command.native == .lookup),
        .skipped => std.debug.assert(command.native == .transfer),
        .unsubmitted => unreachable,
    }
    try writer.writeAll("{");
    try writer.writeAll("\"error_code\":");
    switch (outcome.*) {
        .unsubmitted => unreachable,
        .created => |code| {
            const name = switch (command.native) {
                .account => tigerbeetle.create_account_status_name(code),
                .transfer => tigerbeetle.create_transfer_status_name(code),
                .lookup => unreachable,
            };
            if (name == null) log.warn("unmapped creation status: family={s} status={d}", .{
                @tagName(command.native), code,
            });
            try std.json.Stringify.value(name orelse "unknown", .{}, writer);
        },
        else => try writer.writeAll("null"),
    }
    try write_alias(writer, command.alias);
    switch (outcome.*) {
        .unsubmitted => unreachable,
        .created => {},
        .found => |*account| {
            std.debug.assert(account.id == command.id);
            try writer.writeAll(",\"account\":");
            try write_account(writer, account);
        },
        .missing, .skipped => |message| {
            try writer.writeAll(",");
            try write_message(writer, message);
        },
    }
    try writer.writeAll("}");
}

fn write_account(writer: *std.Io.Writer, account: *const tigerbeetle.Account) !void {
    std.debug.assert(account.flags & ~account_output_flags_mask == 0);
    try writer.writeAll("{");
    inline for (.{ "id", "debits_pending", "debits_posted", "credits_pending", "credits_posted", "user_data_128", "user_data_64", "user_data_32", "reserved", "ledger", "code", "flags", "timestamp" }, 0..) |field, index| {
        if (index != 0) try writer.writeAll(",");
        try writer.print("\"{s}\":", .{field});
        const value = @field(account, field);
        if (comptime std.mem.eql(u8, field, "flags")) {
            try writer.writeAll("[");
            var first = true;
            inline for (account_output_flags) |entry| {
                if (account.flags & entry.bit != 0) {
                    if (!first) try writer.writeAll(",");
                    try std.json.Stringify.value(entry.name, .{}, writer);
                    first = false;
                }
            }
            try writer.writeAll("]");
        } else if (@bitSizeOf(@TypeOf(value)) >= 64) {
            try writer.print("\"{d}\"", .{value});
        } else {
            try writer.print("{d}", .{value});
        }
    }
    try writer.writeAll("}");
}

fn write_diagnostic(buffer: *[operation.result_size_max]u8, diagnostic: *const Diagnostic) []const u8 {
    std.debug.assert(diagnostic.field == null or diagnostic.member_index == null);
    std.debug.assert(diagnostic.command_index <= processor_message.body_size_max / 10);
    var writer = std.Io.Writer.fixed(buffer);
    writer.writeAll("{") catch unreachable;
    for (families, 0..) |family, family_index| {
        if (family_index != 0) writer.writeAll(",") catch unreachable;
        writer.print("\"{s}\":[", .{@tagName(family)}) catch unreachable;
        if (diagnostic.family == family) {
            for (0..diagnostic.command_index) |_| writer.writeAll("null,") catch unreachable;
            write_diagnostic_entry(&writer, diagnostic) catch unreachable;
        }
        writer.writeAll("]") catch unreachable;
    }
    if (diagnostic.family == null) {
        writer.writeAll(",\"error\":") catch unreachable;
        write_diagnostic_entry(&writer, diagnostic) catch unreachable;
    }
    writer.writeAll("}") catch unreachable;
    return writer.buffered();
}

fn write_diagnostic_entry(writer: *std.Io.Writer, diagnostic: *const Diagnostic) !void {
    try writer.writeAll("{");
    if (diagnostic.family != null) {
        try writer.writeAll("\"error_code\":null");
        try write_alias(writer, diagnostic.alias);
        try writer.writeAll(",");
    }
    try write_message(writer, diagnostic.message);
    if (diagnostic.field) |field| {
        try writer.writeAll(",\"field\":");
        try std.json.Stringify.value(field, .{}, writer);
    }
    if (diagnostic.member_index) |index| try writer.print(",\"member_index\":{d}", .{index});
    try writer.writeAll("}");
}

test "creation and skipped transfer results omit IDs with and without aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]?[]const u8{ null, "same" }) |alias| {
        for ([_]Family{ .create_accounts, .create_transfers }) |family| {
            const command: Command = .{
                .id = 42,
                .alias = alias,
                .native = if (family == .create_accounts)
                    .{ .account = std.mem.zeroes(tigerbeetle.Account) }
                else
                    .{ .transfer = std.mem.zeroes(tigerbeetle.Transfer) },
            };
            const outcomes = [_]CommandOutcome{
                .{ .created = 0xffffffff },
                .{ .created = 1 },
                .{ .skipped = "Transfer was not submitted because account creation was rejected." },
            };
            for (outcomes) |outcome| {
                if (family == .create_accounts and outcome == .skipped) continue;
                var bytes: [2048]u8 = undefined;
                var writer = std.Io.Writer.fixed(&bytes);
                try write_outcome(&writer, &command, &outcome);
                const entry = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, writer.buffered(), .{})).object;
                try std.testing.expect(!entry.contains("id"));
                try std.testing.expectEqual(alias != null, entry.contains("alias"));
                try std.testing.expectEqual(outcome == .skipped, entry.contains("message"));
                if (outcome == .skipped) {
                    try std.testing.expect(entry.get("error_code").? == .null);
                } else {
                    try std.testing.expect(entry.get("error_code").? == .string);
                }
            }
            const diagnostic: Diagnostic = .{
                .family = family,
                .command_index = 1,
                .id = 42,
                .alias = alias,
                .message = "Unknown field.",
                .member_index = 2,
            };
            var bytes: [operation.result_size_max]u8 = undefined;
            const result = write_diagnostic(&bytes, &diagnostic);
            const decoded = try std.json.parseFromSliceLeaky(std.json.Value, allocator, result, .{});
            const entries = decoded.object.get(@tagName(family)).?.array.items;
            try std.testing.expectEqual(@as(usize, 2), entries.len);
            try std.testing.expect(entries[0] == .null);
            try std.testing.expect(!entries[1].object.contains("id"));
            try std.testing.expectEqual(alias != null, entries[1].object.contains("alias"));
        }
    }
}

test "lookup results omit outer IDs with and without aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]?[]const u8{ null, "same" }) |alias| {
        const command: Command = .{ .id = 42, .alias = alias, .native = .{ .lookup = 42 } };
        var account = std.mem.zeroes(tigerbeetle.Account);
        account.id = 42;
        for ([_]CommandOutcome{ .{ .found = account }, .{ .missing = "Account was not found." } }) |outcome| {
            var bytes: [2048]u8 = undefined;
            var writer = std.Io.Writer.fixed(&bytes);
            try write_outcome(&writer, &command, &outcome);
            const entry = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, writer.buffered(), .{})).object;
            try std.testing.expect(!entry.contains("id"));
            try std.testing.expectEqual(alias != null, entry.contains("alias"));
            try std.testing.expect(entry.get("error_code").? == .null);
            if (outcome == .found) {
                try std.testing.expectEqualStrings("42", entry.get("account").?.object.get("id").?.string);
            } else {
                try std.testing.expect(!entry.contains("account"));
            }
        }
        const diagnostic: Diagnostic = .{
            .family = .lookup_accounts,
            .command_index = 1,
            .id = 42,
            .alias = alias,
            .message = "Unknown field.",
            .member_index = 2,
        };
        var bytes: [operation.result_size_max]u8 = undefined;
        const result = write_diagnostic(&bytes, &diagnostic);
        const decoded = try std.json.parseFromSliceLeaky(std.json.Value, allocator, result, .{});
        const entries = decoded.object.get("lookup_accounts").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expect(entries[0] == .null);
        try std.testing.expect(!entries[1].object.contains("id"));
        try std.testing.expect(!entries[1].object.contains("account"));
        try std.testing.expectEqual(alias != null, entries[1].object.contains("alias"));
    }
}

fn maximum_test_account() tigerbeetle.Account {
    var account = std.mem.zeroes(tigerbeetle.Account);
    inline for (.{ "id", "debits_pending", "debits_posted", "credits_pending", "credits_posted", "user_data_128", "user_data_64", "user_data_32", "reserved", "ledger", "code", "flags", "timestamp" }) |field| {
        @field(account, field) = std.math.maxInt(@TypeOf(@field(account, field)));
    }
    account.flags = account_output_flags_mask;
    return account;
}

test "found Account projection preserves every native width and zero field" {
    var account = maximum_test_account();
    var bytes: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try write_account(&writer, &account);
    const expected =
        \\{"id":"340282366920938463463374607431768211455","debits_pending":"340282366920938463463374607431768211455","debits_posted":"340282366920938463463374607431768211455","credits_pending":"340282366920938463463374607431768211455","credits_posted":"340282366920938463463374607431768211455","user_data_128":"340282366920938463463374607431768211455","user_data_64":"18446744073709551615","user_data_32":4294967295,"reserved":4294967295,"ledger":4294967295,"code":65535,"flags":["linked","debits_must_not_exceed_credits","credits_must_not_exceed_debits","history","imported","closed"],"timestamp":"18446744073709551615"}
    ;
    try std.testing.expectEqualStrings(expected, writer.buffered());
    account.id -= 1;
    const command: Command = .{
        .id = account.id,
        .alias = &@as([64]u8, @splat('\x00')),
        .native = .{ .lookup = account.id },
    };
    const outcome: CommandOutcome = .{ .found = account };
    writer = .fixed(&bytes);
    try write_outcome(&writer, &command, &outcome);
    try std.testing.expect(writer.buffered().len <= 1434);
    account = std.mem.zeroes(tigerbeetle.Account);
    writer = .fixed(&bytes);
    try write_account(&writer, &account);
    try std.testing.expectEqualStrings(
        \\{"id":"0","debits_pending":"0","debits_posted":"0","credits_pending":"0","credits_posted":"0","user_data_128":"0","user_data_64":"0","user_data_32":0,"reserved":0,"ledger":0,"code":0,"flags":[],"timestamp":"0"}
    , writer.buffered());
}

test "found account flags serialize in native bit order and reject unknown bits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var account = std.mem.zeroes(tigerbeetle.Account);
    account.id = 1;
    var bytes: [2048]u8 = undefined;
    inline for (account_output_flags, 0..) |entry, index| {
        account.flags = entry.bit;
        var writer = std.Io.Writer.fixed(&bytes);
        try write_account(&writer, &account);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), writer.buffered(), .{});
        const flags = parsed.object.get("flags").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), flags.len);
        try std.testing.expectEqualStrings(account_output_flags[index].name, flags[0].string);
    }
    account.flags = account_output_flags_mask;
    var writer = std.Io.Writer.fixed(&bytes);
    try write_account(&writer, &account);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"flags\":[\"linked\",\"debits_must_not_exceed_credits\",\"credits_must_not_exceed_debits\",\"history\",\"imported\",\"closed\"]") != null);

    const plan = (try test_plan(arena.allocator(), "{\"lookup_accounts\":[{\"id\":\"1\"}]}")).admitted;
    account.flags = 0x8000;
    plan.outcomes[0] = .{ .found = account };
    const result_buffer = try arena.allocator().create([operation.result_size_max]u8);
    try std.testing.expectError(error.UnsupportedTigerBeetleAccountFlags, write_result(result_buffer, &plan));
}

test "unknown native account flags publish terminal failure and retry failed publication" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const message = try test_body_message(allocator, 1, "{\"lookup_accounts\":[{\"id\":\"1\"}]}");
    const event = try testEvent(allocator, &.{message});
    inline for (.{ false, true }) |send_fails| {
        var execution: FakeExecution = .{};
        execution.lookup_count = 1;
        execution.lookup_results[0] = std.mem.zeroes(tigerbeetle.Account);
        execution.lookup_results[0].id = 1;
        execution.lookup_results[0].flags = 0x8000;
        var publisher: FakePublisher = .{};
        if (send_fails) publisher.send_error = error.SendFailed;
        const response = try handleInvocation(allocator, event, ExecutionAdapter.init(&execution), test_publisher(&publisher));
        try std.testing.expectEqualStrings(if (send_fails)
            "{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"}]}"
        else
            "{\"batchItemFailures\":[]}", response);
        try std.testing.expectEqual(@as(u8, 1), publisher.send_count);
        if (!send_fails) {
            const decoded = try test_results(allocator, &.{publisher.message});
            const result = decoded.results[0].valid.result;
            try std.testing.expect(result == .failure);
            try std.testing.expectEqualStrings("UnsupportedTigerBeetleAccountFlags", result.failure.object.get("error").?.object.get("message").?.string);
        }
    }
}

fn expect_batch_metric(
    metric: std.json.ObjectMap,
    name: []const u8,
    count: i64,
    family: ?Family,
) !void {
    try std.testing.expect(metric.contains(name));
    try std.testing.expectEqual(count, metric.get(name).?.integer);
    try std.testing.expectEqualStrings("fixture", metric.get("StackName").?.string);
    try std.testing.expectEqualStrings(component, metric.get("Component").?.string);
    const directives = metric.get("_aws").?.object.get("CloudWatchMetrics").?.array.items;
    try std.testing.expectEqual(1, directives.len);
    const directive = directives[0].object;
    try std.testing.expectEqualStrings("AwsLambdaZigDemo/Operations", directive.get("Namespace").?.string);
    const dimensions = directive.get("Dimensions").?.array.items;
    try std.testing.expectEqual(1, dimensions.len);
    const names = dimensions[0].array.items;
    try std.testing.expectEqual(@as(usize, if (family == null) 2 else 3), names.len);
    try std.testing.expectEqualStrings("StackName", names[0].string);
    try std.testing.expectEqualStrings("Component", names[1].string);
    if (family) |value| {
        try std.testing.expectEqualStrings("CommandFamily", names[2].string);
        try std.testing.expectEqualStrings(@tagName(value), metric.get("CommandFamily").?.string);
    } else {
        try std.testing.expect(!metric.contains("CommandFamily"));
    }
    const definitions = directive.get("Metrics").?.array.items;
    try std.testing.expectEqual(1, definitions.len);
    try std.testing.expectEqualStrings(name, definitions[0].object.get("Name").?.string);
    try std.testing.expectEqualStrings("Count", definitions[0].object.get("Unit").?.string);
}

test "native execution relays configured timing and counts final record outcomes" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const body = "{\"create_accounts\":[{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1}]}";
    for ([_]enum { timed, invalid_timing, native_retry }{ .timed, .invalid_timing, .native_retry }) |scenario| {
        const message = try processor_message.frame(
            try arena.alloc(u8, completion_buffer_size),
            body,
            &.{
                .operation_id = 1,
                .tenant = "tenant-a",
                .context = .null,
            },
        );
        const attribute = if (scenario != .native_retry)
            try std.json.parseFromSliceLeaky(std.json.Value, arena, if (scenario == .timed)
                \\{"origin_ms":{"dataType":"String","stringValue":"0001700000000000"}}
            else
                \\{"origin_ms":{"dataType":"String","stringValue":"invalid"}}
            , .{})
        else
            std.json.Value{ .object = .empty };
        const event = try @import("runtime_test_support").sqs_event_with_metadata(arena, "native", message, .{
            .attributes = std.json.Value{ .object = .empty },
            .message_attributes = attribute,
        });
        var metrics: logging.metrics.TestObserver = .{ .arena = arena };
        var execution: FakeExecution = .{};
        if (scenario == .native_retry) execution.account_errors[0] = error.NativeUnavailable;
        var output: FakePublisher = .{ .expected_origin = "origin_ms" };
        var publisher = test_publisher(&output);
        publisher.origin_timestamp_attribute = "origin_ms";
        const response = try handle_invocation_observed(
            arena,
            std.testing.allocator,
            event,
            ExecutionAdapter.init(&execution),
            publisher,
            test_batch_size,
            .{ .metrics = metrics.sink() },
        );
        try std.testing.expectEqual(scenario != .native_retry, output.send_count == 1);
        if (output.send_count != 0) {
            const expected_ms: i64 = if (scenario == .timed) 1700000000000 else 0;
            try std.testing.expectEqual(expected_ms, output.timestamps[0]);
        }
        if (scenario != .native_retry) {
            try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
        } else {
            try std.testing.expectEqualStrings("{\"batchItemFailures\":[{\"itemIdentifier\":\"native\"}]}", response);
        }
        try std.testing.expectEqual(4, metrics.records.items.len);
        try expect_batch_metric(metrics.records.items[0], "SqsBatchMessages", 1, null);
        try expect_batch_metric(metrics.records.items[1], "NativeBatchEvents", 1, .create_accounts);
        try std.testing.expect(metrics.records.items[2].contains("NativeExecutionMs"));
        const outcome = metrics.records.items[3];
        try std.testing.expectEqual(1, outcome.get("Records").?.integer);
        if (scenario == .native_retry) {
            try std.testing.expectEqualStrings("retry", outcome.get("Outcome").?.string);
            try std.testing.expectEqual(1, outcome.get("NativeStageRetries").?.integer);
            var redelivery_execution: FakeExecution = .{};
            const redelivery_response = try handle_invocation_observed(
                arena,
                std.testing.allocator,
                event,
                ExecutionAdapter.init(&redelivery_execution),
                publisher,
                test_batch_size,
                .{ .metrics = metrics.sink() },
            );
            try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", redelivery_response);
            try std.testing.expectEqual(1, output.send_count);
            try std.testing.expectEqual(8, metrics.records.items.len);
            try expect_batch_metric(metrics.records.items[4], "SqsBatchMessages", 1, null);
            try expect_batch_metric(metrics.records.items[5], "NativeBatchEvents", 1, .create_accounts);
        } else {
            try std.testing.expectEqualStrings("published", outcome.get("Outcome").?.string);
            try std.testing.expect(!outcome.contains("NativeStageRetries"));
        }
    }
}

test "realizable lookup Body carries found data larger than 4 KiB through Completion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var body: std.Io.Writer.Allocating = .init(allocator);
    try body.writer.writeAll("{\"lookup_accounts\":[");
    for (0..64) |index| {
        if (index != 0) try body.writer.writeAll(",");
        try body.writer.print("{{\"id\":\"{d}\",\"alias\":\"same\"}}", .{index + 1});
    }
    try body.writer.writeAll("]}");
    try std.testing.expect(body.written().len < 4096);
    const plan = (try test_plan(allocator, body.written())).admitted;
    for (plan.outcomes, 0..) |*outcome, index| {
        var account = std.mem.zeroes(tigerbeetle.Account);
        account.id = index + 1;
        account.debits_posted = std.math.maxInt(u128);
        account.flags = account_output_flags_mask;
        outcome.* = .{ .found = account };
    }
    plan.outcomes[63] = .{ .missing = "Account was not found." };
    const buffer = try allocator.create([operation.result_size_max]u8);
    const result = try write_result(buffer, &plan);
    try std.testing.expect(result.len > 4096);
    const transport = try allocator.alloc(u8, completion_buffer_size);
    const message = try processor_message.frame(transport, result, &.{ .operation_id = 1, .tenant = "tenant-a", .context = .null });
    const decoded = try test_results(allocator, &.{message});
    const entry = decoded.results[0].valid;
    try std.testing.expectEqual(@as(u128, 1), entry.operation_id);
    const payload = entry.result.failure.object;
    try std.testing.expect(!payload.contains("operation_id"));
    const lookups = payload.get("lookup_accounts").?.array.items;
    try std.testing.expectEqual(@as(usize, 64), lookups.len);
    for (lookups[0..63], 1..) |lookup, requested_id| {
        try std.testing.expect(!lookup.object.contains("id"));
        try std.testing.expectEqual(requested_id, try std.fmt.parseInt(usize, lookup.object.get("account").?.object.get("id").?.string, 10));
        try std.testing.expectEqualStrings("same", lookup.object.get("alias").?.string);
        try std.testing.expectEqualStrings("340282366920938463463374607431768211455", lookup.object.get("account").?.object.get("debits_posted").?.string);
    }
    try std.testing.expectEqualStrings("Account was not found.", lookups[63].object.get("message").?.string);
}

fn invocation_allocation_case(allocator: Allocator, event: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    _ = try handleInvocation(arena.allocator(), event, ExecutionAdapter.init(&execution), test_publisher(&publisher));
}

test "invocation scratch and Completion storage clean up allocation failures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const message = try test_body_message(arena.allocator(), 1, "true");
    const event = try testEvent(arena.allocator(), &.{message});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, invocation_allocation_case, .{event});
}

test "mixed FAILURE retains writes skipped transfers found observations and aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plan = (try test_plan(arena.allocator(),
        \\{"create_accounts":[{"id":"1","flags":[],"ledger":1,"code":1}],"create_transfers":[{"id":"3","flags":[],"debit_account_id":"1","credit_account_id":"2","amount":"1","ledger":1,"code":1}],"lookup_accounts":[{"id":"1","alias":"same"},{"id":"2","alias":"same"}]}
    )).admitted;
    plan.outcomes[0] = .{ .created = 4294967295 };
    plan.outcomes[1] = .{ .created = 22 };
    var account = std.mem.zeroes(tigerbeetle.Account);
    account.id = 1;
    plan.outcomes[2] = .{ .found = account };
    plan.outcomes[3] = .{ .missing = "Account was not found." };
    const buffer = try arena.allocator().create([operation.result_size_max]u8);
    const result = try write_result(buffer, &plan);
    try std.testing.expectEqualStrings(
        \\{"create_accounts":[{"error_code":"created"}],"create_transfers":[{"error_code":"credit_account_not_found"}],"lookup_accounts":[{"error_code":null,"alias":"same","account":{"id":"1","debits_pending":"0","debits_posted":"0","credits_pending":"0","credits_posted":"0","user_data_128":"0","user_data_64":"0","user_data_32":0,"reserved":0,"ledger":0,"code":0,"flags":[],"timestamp":"0"}},{"error_code":null,"alias":"same","message":"Account was not found."}]}
    , result);
    plan.outcomes[0] = .{ .created = 2 };
    plan.outcomes[1] = .{ .skipped = "Transfer was not submitted because account creation was rejected." };
    const skipped = try write_result(buffer, &plan);
    const decoded = try test_interpret_body(arena.allocator(), skipped);
    const transfer = decoded.failure.object.get("create_transfers").?.array.items[0].object;
    try std.testing.expect(transfer.get("error_code").? == .null);
    try std.testing.expectEqualStrings("Transfer was not submitted because account creation was rejected.", transfer.get("message").?.string);
}

const execution_body =
    \\{"create_accounts":[{"id":"1","flags":[],"ledger":1,"code":1},{"id":"2","flags":[],"ledger":1,"code":1}],"create_transfers":[{"id":"3","flags":[],"debit_account_id":"1","credit_account_id":"2","amount":"10","ledger":1,"code":1}],"lookup_accounts":[{"id":"2","alias":"credit"},{"id":"1","alias":"debit"}]}
;

fn test_invoke(allocator: Allocator, bodies: []const []const u8, fake: *FakeExecution, publisher: *FakePublisher) ![]const u8 {
    return test_invoke_observed(allocator, bodies, fake, publisher, .{});
}

fn test_invoke_observed(
    allocator: Allocator,
    bodies: []const []const u8,
    fake: *FakeExecution,
    publisher: *FakePublisher,
    logger: logging.Logger,
) ![]const u8 {
    const messages = try allocator.alloc([]const u8, bodies.len);
    for (bodies, 0..) |body, index| messages[index] = try test_body_message(allocator, index + 1, body);
    return handle_invocation_observed(
        allocator,
        std.testing.allocator,
        try testEvent(allocator, messages),
        ExecutionAdapter.init(fake),
        test_publisher(publisher),
        test_batch_size,
        logger,
    );
}

test "family barriers intact duplicate chains and sparse repeated lookup aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fake: FakeExecution = .{};
    fake.account_outcomes[2] = .{ .rejected = tigerbeetle.account_exists };
    fake.account_outcomes[3] = .{ .rejected = tigerbeetle.account_linked_event_failed };
    fake.transfer_outcomes[1] = .{ .rejected = tigerbeetle.transfer_exists };
    var account = std.mem.zeroes(tigerbeetle.Account);
    account.id = 1;
    account.debits_posted = 10;
    fake.lookup_results[0] = account;
    fake.lookup_results[1] = account;
    fake.lookup_count = 2;
    var publisher: FakePublisher = .{};
    const response = try test_invoke(arena.allocator(), &.{ execution_body, execution_body }, &fake, &publisher);
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqualSlices(Family, &families, fake.trace[0..fake.trace_count]);
    try std.testing.expectEqual(@as(usize, 4), fake.account_count);
    try std.testing.expectEqual(@as(usize, 2), fake.transfer_count);
    for (fake.accounts[0..4], 0..) |account_input, index| {
        try std.testing.expectEqual(@as(u16, if (index % 2 == 0) tigerbeetle.account_linked else 0), account_input.flags);
    }
    for (fake.transfers[0..2]) |transfer| try std.testing.expectEqual(@as(u16, 0), transfer.flags);
    try std.testing.expectEqualSlices(u128, &.{ 2, 1, 2, 1 }, fake.lookup_ids[0..4]);
    const decoded = try test_results(arena.allocator(), publisher.messages[0..publisher.send_count]);
    try std.testing.expectEqual(@as(usize, 2), decoded.results.len);
    for (decoded.results) |entry| {
        const payload = entry.valid.result.failure.object;
        const lookups = payload.get("lookup_accounts").?.array.items;
        try std.testing.expectEqualStrings("credit", lookups[0].object.get("alias").?.string);
        try std.testing.expect(lookups[0].object.get("account") == null);
        try std.testing.expectEqualStrings("debit", lookups[1].object.get("alias").?.string);
        try std.testing.expectEqualStrings("10", lookups[1].object.get("account").?.object.get("debits_posted").?.string);
    }
}

test "account rejection skips only its transfers and lookup follows either rejection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fake: FakeExecution = .{};
    fake.account_outcomes[0] = .{ .rejected = 8 };
    fake.account_outcomes[1] = .{ .rejected = tigerbeetle.account_linked_event_failed };
    fake.transfer_outcomes[0] = .{ .rejected = 22 };
    var publisher: FakePublisher = .{};
    var metrics: logging.metrics.TestObserver = .{ .arena = arena.allocator() };
    _ = try test_invoke_observed(
        arena.allocator(),
        &.{ execution_body, execution_body },
        &fake,
        &publisher,
        .{ .metrics = metrics.sink() },
    );
    try std.testing.expectEqualSlices(Family, &families, fake.trace[0..fake.trace_count]);
    try std.testing.expectEqual(@as(usize, 1), fake.transfer_count);
    try expect_batch_metric(metrics.records.items[2], "NativeBatchEvents", 1, .create_transfers);
    const decoded = try test_results(arena.allocator(), publisher.messages[0..publisher.send_count]);
    const skipped = decoded.results[0].valid.result.failure.object.get("create_transfers").?.array.items[0].object;
    try std.testing.expect(skipped.get("error_code").? == .null);
    try std.testing.expect(skipped.get("message") != null);
    const rejected = decoded.results[1].valid.result.failure.object.get("create_transfers").?.array.items[0].object;
    try std.testing.expectEqualStrings("credit_account_not_found", rejected.get("error_code").?.string);
}

test "creation layouts validate entire packet before mutation for both families" {
    inline for (.{ Family.create_accounts, Family.create_transfers }) |family| {
        const Result = if (family == .create_accounts) tigerbeetle.CreateAccountResult else tigerbeetle.CreateTransferResult;
        const created = if (family == .create_accounts) tigerbeetle.account_created else tigerbeetle.transfer_created;
        const exists = if (family == .create_accounts) tigerbeetle.account_exists else tigerbeetle.transfer_exists;
        const failed = if (family == .create_accounts) tigerbeetle.account_linked_event_failed else tigerbeetle.transfer_linked_event_failed;
        const cases = [_]struct { statuses: [2]u32, expected: ?ChainState }{
            .{ .statuses = .{ created, created }, .expected = .accepted },
            .{ .statuses = .{ exists, failed }, .expected = .accepted },
            .{ .statuses = .{ failed, exists }, .expected = .rejected },
            .{ .statuses = .{ 123456, failed }, .expected = .rejected },
            .{ .statuses = .{ created, failed }, .expected = null },
            .{ .statuses = .{ failed, failed }, .expected = null },
            .{ .statuses = .{ exists, exists }, .expected = null },
            .{ .statuses = .{ created, exists }, .expected = null },
        };
        for (cases) |case| {
            var results = @as([2]Result, @splat(std.mem.zeroes(Result)));
            for (&results, case.statuses) |*result, status| result.status = status;
            if (case.expected) |expected| {
                try std.testing.expectEqual(expected, try classify_chain(family, &results));
            } else try std.testing.expectError(error.InvalidCreationReply, classify_chain(family, &results));
        }
        var singleton = [_]Result{std.mem.zeroes(Result)};
        singleton[0].status = exists;
        try std.testing.expectEqual(ChainState.accepted, try classify_chain(family, &singleton));
    }
    for ([_]?usize{ 0, 1, 3, 5, null }) |count| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var fake: FakeExecution = .{};
        fake.account_reply_count = count;
        if (count == null) fake.account_outcomes[3] = .{ .rejected = tigerbeetle.account_exists };
        var publisher: FakePublisher = .{};
        const response = try test_invoke(arena.allocator(), &.{ execution_body, execution_body }, &fake, &publisher);
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"},{\"itemIdentifier\":\"message-1\"}]}", response);
        try std.testing.expectEqualSlices(Family, &.{.create_accounts}, fake.trace[0..fake.trace_count]);
        try std.testing.expectEqual(@as(u8, 0), publisher.send_count);
    }
}

test "unmapped creation statuses publish unknown without retry" {
    // These fixtures deliberately produce warnings; keep successful tests quiet.
    const previous_log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = previous_log_level;

    inline for (.{ Family.create_accounts, Family.create_transfers }) |family| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var fake: FakeExecution = .{};
        if (family == .create_accounts) {
            fake.account_outcomes[2] = .{ .rejected = 123456 };
            fake.account_outcomes[3] = .{ .rejected = tigerbeetle.account_linked_event_failed };
        } else {
            fake.transfer_outcomes[1] = .{ .rejected = 123456 };
        }
        var publisher: FakePublisher = .{};
        const response = try test_invoke(
            arena.allocator(),
            &.{ execution_body, execution_body },
            &fake,
            &publisher,
        );
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
        try std.testing.expectEqual(@as(u8, 2), publisher.send_count);
        try std.testing.expectEqualSlices(Family, &families, fake.trace[0..fake.trace_count]);
        const batch = try test_results(arena.allocator(), publisher.messages[0..publisher.send_count]);
        try std.testing.expectEqual(@as(usize, 2), batch.results.len);
        const payload = batch.results[1].valid.result.failure.object;
        const entries = payload.get(@tagName(family)).?.array.items;
        try std.testing.expectEqualStrings("unknown", entries[0].object.get("error_code").?.string);
    }
}

test "request errors stop each phase and publish later fully determined Operations" {
    for (families, 0..) |family, phase| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var fake: FakeExecution = .{};
        switch (family) {
            .create_accounts => fake.account_errors[0] = error.NativeUnavailable,
            .create_transfers => fake.transfer_errors[0] = error.NativeUnavailable,
            .lookup_accounts => fake.lookup_error = error.NativeUnavailable,
        }
        var publisher: FakePublisher = .{};
        const account_only = "{\"create_accounts\":[{\"id\":\"9\",\"flags\":[],\"ledger\":1,\"code\":1}]}";
        const response = try test_invoke(arena.allocator(), &.{ execution_body, account_only, "true" }, &fake, &publisher);
        try std.testing.expectEqualSlices(Family, families[0 .. phase + 1], fake.trace[0..fake.trace_count]);
        try std.testing.expectEqualStrings(if (phase == 0)
            "{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"},{\"itemIdentifier\":\"message-1\"}]}"
        else
            "{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"}]}", response);
        const decoded = try test_results(arena.allocator(), publisher.messages[0..publisher.send_count]);
        try std.testing.expectEqual(@as(usize, if (phase == 0) 1 else 2), decoded.results.len);
        if (phase > 0) try std.testing.expect(decoded.results[0].valid.result == .success);
    }
}

test "lookup validation rejects unknown partial excess inconsistent groups before any routing" {
    const ids = [_]u128{ 3, 1, 2, 1 };
    const cases = [_][]const u128{ &.{ 1, 2 }, &.{ 1, 1, 1 }, &.{ 1, 1, 4 }, &.{ 1, 1, 2, 3, 3 } };
    for (cases) |returned| {
        var accounts: [5]tigerbeetle.Account = undefined;
        for (returned, 0..) |id, index| {
            accounts[index] = std.mem.zeroes(tigerbeetle.Account);
            accounts[index].id = id;
        }
        var positions: [4]usize = undefined;
        try std.testing.expectError(error.InvalidLookupReply, correlate_lookup_reply(&ids, &positions, accounts[0..returned.len]));
    }
    inline for (@typeInfo(tigerbeetle.Account).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "id")) continue;
        var accounts = @as([2]tigerbeetle.Account, @splat(std.mem.zeroes(tigerbeetle.Account)));
        accounts[0].id = 1;
        accounts[1].id = 1;
        @field(accounts[1], name) = 1;
        var positions: [4]usize = undefined;
        try std.testing.expectError(error.InvalidLookupReply, correlate_lookup_reply(&ids, &positions, &accounts));
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fake: FakeExecution = .{};
    fake.lookup_count = 1;
    fake.lookup_results[0] = std.mem.zeroes(tigerbeetle.Account);
    fake.lookup_results[0].id = 2; // A valid-looking prefix, but only one of two required copies.
    var publisher: FakePublisher = .{};
    const response = try test_invoke(arena.allocator(), &.{ execution_body, execution_body }, &fake, &publisher);
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"},{\"itemIdentifier\":\"message-1\"}]}", response);
    try std.testing.expectEqual(@as(u8, 0), publisher.send_count);
}

const PackingExecution = struct {
    calls: usize = 0,
    seen: usize = 0,
    sizes: [4]usize = undefined,
    input_address: ?usize = null,
    output_address: ?usize = null,
    fail_second: bool = false,
    malformed_second: bool = false,

    fn createAccounts(self: *PackingExecution, input: []const tigerbeetle.Account, output: []tigerbeetle.CreateAccountResult) !usize {
        try std.testing.expect(input.len > 0 and input.len <= native_capacity);
        if (self.input_address) |address| try std.testing.expectEqual(address, @intFromPtr(input.ptr));
        if (self.output_address) |address| try std.testing.expectEqual(address, @intFromPtr(output.ptr));
        self.input_address = @intFromPtr(input.ptr);
        self.output_address = @intFromPtr(output.ptr);
        self.sizes[self.calls] = input.len;
        self.calls += 1;
        for (input, 0..) |account, index| {
            try std.testing.expectEqual(@as(u128, self.seen + index + 1), account.id);
            output[index] = std.mem.zeroes(tigerbeetle.CreateAccountResult);
            output[index].status = tigerbeetle.account_created;
        }
        try std.testing.expectEqual(@as(u16, 0), input[input.len - 1].flags & tigerbeetle.account_linked);
        self.seen += input.len;
        if (self.calls == 2 and self.fail_second) return error.NativeUnavailable;
        if (self.calls == 2 and self.malformed_second) output[output.len - 1].status = tigerbeetle.account_exists;
        return input.len;
    }
    fn createTransfers(_: *PackingExecution, _: []const tigerbeetle.Transfer, _: []tigerbeetle.CreateTransferResult) !usize {
        return error.UnexpectedTransfer;
    }
    fn lookupAccounts(_: *PackingExecution, _: []const u128, _: []tigerbeetle.Account) !usize {
        return error.UnexpectedLookup;
    }
};

fn synthetic_plans(allocator: Allocator, counts: []const usize) ![]?Planning {
    const plans = try allocator.alloc(?Planning, counts.len);
    var id: u128 = 1;
    for (plans, counts) |*planning, count| {
        const commands = try allocator.alloc(Command, count);
        const outcomes = try allocator.alloc(CommandOutcome, count);
        @memset(outcomes, .unsubmitted);
        for (commands, 0..) |*command, index| {
            var account = std.mem.zeroes(tigerbeetle.Account);
            account.id = id;
            account.flags = if (index + 1 < count) tigerbeetle.account_linked else 0;
            command.* = .{ .id = id, .alias = null, .native = .{ .account = account } };
            id += 1;
        }
        planning.* = .{ .admitted = .{ .commands = commands, .outcomes = outcomes, .counts = .{ count, 0, 0 } } };
    }
    return plans;
}

test "exact 8189 capacity flushes next intact chain reuses buffers and preserves earlier packet facts" {
    for (0..3) |mode| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var counts = @as([129]usize, @splat(64));
        counts[127] = 61; // 127 * 64 + 61 = 8189; the next chain remains intact.
        const plans = try synthetic_plans(arena.allocator(), &counts);
        var fake: PackingExecution = .{ .fail_second = mode == 1, .malformed_second = mode == 2 };
        var metrics: logging.metrics.TestObserver = .{ .arena = arena.allocator() };
        const result = execute_phases(
            arena.allocator(),
            plans,
            ExecutionAdapter.init(&fake),
            &metrics.sink(),
        );
        if (mode == 1) try std.testing.expectError(error.NativeUnavailable, result) else if (mode == 2)
            try std.testing.expectError(error.InvalidCreationReply, result)
        else
            try result;
        try std.testing.expectEqualSlices(usize, &.{ 8189, 64 }, fake.sizes[0..fake.calls]);
        try std.testing.expectEqual(2, metrics.records.items.len);
        try expect_batch_metric(metrics.records.items[0], "NativeBatchEvents", 8189, .create_accounts);
        try expect_batch_metric(metrics.records.items[1], "NativeBatchEvents", 64, .create_accounts);
        for (plans[0..128]) |planning| {
            try std.testing.expectEqual(ChainState.accepted, planning.?.admitted.chains[0]);
            for (planning.?.admitted.outcomes) |outcome| try std.testing.expectEqual(tigerbeetle.account_created, outcome.created);
        }
        for (plans[128].?.admitted.outcomes) |outcome| {
            if (mode == 0) try std.testing.expect(outcome == .created) else try std.testing.expect(outcome == .unsubmitted);
        }
    }
}

test "seeded whole chain packing preserves order boundaries and greedy request counts" {
    const seed = 0x4c696e6b;
    var random_state: std.Random.DefaultPrng = .init(seed);
    const random = random_state.random();
    for (0..32) |case| {
        errdefer std.debug.print("packing seed={d} case={d}\n", .{ seed, case });
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var counts: [300]usize = undefined;
        var expected_calls: usize = 1;
        var remaining: usize = native_capacity;
        for (&counts) |*count| {
            count.* = random.intRangeAtMost(usize, 1, 64);
            if (count.* > remaining) {
                expected_calls += 1;
                remaining = native_capacity;
            }
            remaining -= count.*;
        }
        const plans = try synthetic_plans(arena.allocator(), &counts);
        var fake: PackingExecution = .{};
        try execute_phases(arena.allocator(), plans, ExecutionAdapter.init(&fake), &.{});
        try std.testing.expectEqual(expected_calls, fake.calls);
        for (plans) |planning| try std.testing.expectEqual(ChainState.accepted, planning.?.admitted.chains[0]);
    }
}

test "seeded unordered lookup copies validate and route every original position" {
    const seed = 0x4c6f6f6b;
    var random_state: std.Random.DefaultPrng = .init(seed);
    const random = random_state.random();
    for (0..32) |case| {
        errdefer std.debug.print("lookup seed={d} case={d}\n", .{ seed, case });
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var plans: [4]?Planning = undefined;
        var fake: FakeExecution = .{};
        for (&plans) |*planning| {
            var ids: [16]u128 = undefined;
            for (&ids, 0..) |*id, index| id.* = index + 1;
            random.shuffle(u128, &ids);
            const commands = try allocator.alloc(Command, 16);
            const outcomes = try allocator.alloc(CommandOutcome, 16);
            @memset(outcomes, .unsubmitted);
            for (commands, ids) |*command, id| {
                command.* = .{ .id = id, .alias = "same", .native = .{ .lookup = id } };
                if (id % 3 != 0) {
                    var account = std.mem.zeroes(tigerbeetle.Account);
                    account.id = id;
                    account.credits_posted = id * 7;
                    fake.lookup_results[fake.lookup_count] = account;
                    fake.lookup_count += 1;
                }
            }
            planning.* = .{ .admitted = .{ .commands = commands, .outcomes = outcomes, .counts = .{ 0, 0, 16 } } };
        }
        random.shuffle(tigerbeetle.Account, fake.lookup_results[0..fake.lookup_count]);
        try execute_phases(allocator, &plans, ExecutionAdapter.init(&fake), &.{});
        try std.testing.expectEqualSlices(Family, &.{.lookup_accounts}, fake.trace[0..fake.trace_count]);
        for (plans, 0..) |planning, operation_index| {
            const plan = planning.?.admitted;
            for (plan.commands, plan.outcomes, 0..) |command, outcome, index| {
                try std.testing.expectEqual(command.id, fake.lookup_ids[operation_index * 16 + index]);
                if (command.id % 3 == 0) {
                    try std.testing.expect(outcome == .missing);
                } else {
                    try std.testing.expectEqual(command.id, outcome.found.id);
                    try std.testing.expectEqual(command.id * 7, outcome.found.credits_posted);
                }
            }
        }
    }
}

fn workspace_allocation_case(allocator: Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const planning = try test_plan(arena.allocator(), execution_body);
    var plans = [_]?Planning{planning};
    var fake: FakeExecution = .{};
    execute_phases(allocator, &plans, ExecutionAdapter.init(&fake), &.{}) catch |err| {
        try std.testing.expectEqual(@as(usize, 0), fake.trace_count);
        for (plans[0].?.admitted.outcomes) |outcome| try std.testing.expect(outcome == .unsubmitted);
        return err;
    };
    try std.testing.expectEqual(@as(usize, 3), fake.trace_count);
}

test "every native workspace allocation failure precedes effects and releases scratch" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, workspace_allocation_case, .{});
}

test "fifty admitted Operations use three native calls and five Completion requests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var body: std.Io.Writer.Allocating = .init(allocator);
    try body.writer.writeAll("{\"create_accounts\":[{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1}],\"create_transfers\":[{\"id\":\"2\",\"flags\":[],\"debit_account_id\":\"1\",\"credit_account_id\":\"3\",\"amount\":\"1\",\"ledger\":1,\"code\":1}],\"lookup_accounts\":[");
    for (0..62) |index| {
        if (index > 0) try body.writer.writeAll(",");
        try body.writer.print("{{\"id\":\"{d}\"}}", .{index + 1});
    }
    try body.writer.writeAll("]}");
    try std.testing.expect(body.written().len <= operation.body_size_max);
    var fake: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    var messages: [test_batch_size][]const u8 = undefined;
    for (&messages, 1..) |*message, id| {
        message.* = try test_body_message(allocator, id, body.written());
    }
    const event = try testEvent(allocator, &messages);
    var measured: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var invocation = std.heap.ArenaAllocator.init(measured.allocator());
    defer invocation.deinit();
    var metrics: logging.metrics.TestObserver = .{ .arena = allocator };
    const response = try handle_invocation_observed(
        invocation.allocator(),
        measured.allocator(),
        event,
        ExecutionAdapter.init(&fake),
        test_publisher(&publisher),
        test_batch_size,
        .{ .metrics = metrics.sink() },
    );
    errdefer std.debug.print("maximum invocation: allocated_bytes={d} allocations={d} native_calls={d} sends={d}\n", .{
        measured.allocated_bytes, measured.allocations, fake.trace_count, publisher.send_count,
    });
    // Count backing pages for both arenas, including unused capacity in each page.
    try std.testing.expect(measured.allocated_bytes < 16 * 1024 * 1024);
    try std.testing.expect(measured.allocations < 128);
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(@as(usize, 50), fake.account_count);
    try std.testing.expectEqual(@as(usize, 50), fake.transfer_count);
    try std.testing.expectEqualSlices(Family, &families, fake.trace[0..fake.trace_count]);
    try std.testing.expectEqual(55, metrics.records.items.len);
    try expect_batch_metric(metrics.records.items[0], "SqsBatchMessages", 50, null);
    try expect_batch_metric(metrics.records.items[1], "NativeBatchEvents", 50, .create_accounts);
    try expect_batch_metric(metrics.records.items[2], "NativeBatchEvents", 50, .create_transfers);
    try expect_batch_metric(metrics.records.items[3], "NativeBatchEvents", 3100, .lookup_accounts);
    try std.testing.expect(metrics.records.items[4].contains("NativeExecutionMs"));
    try std.testing.expectEqual(5, publisher.requests);
    try std.testing.expectEqual(@as(u8, 50), publisher.send_count);
    const decoded = try test_results(allocator, publisher.messages[0..publisher.send_count]);
    try std.testing.expectEqual(@as(usize, 50), decoded.results.len);
    for (decoded.results) |entry| try std.testing.expectEqual(@as(usize, 62), entry.valid.result.failure.object.get("lookup_accounts").?.array.items.len);
}

test "fifty dense over-limit Bodies reuse decoding storage and publish every diagnostic" {
    var fixtures = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer fixtures.deinit();
    const allocator = fixtures.allocator();
    var body: std.Io.Writer.Allocating = .init(allocator);
    try body.writer.writeAll("{\"lookup_accounts\":[");
    const lookup_count = 6800;
    for (1..lookup_count + 1) |id| {
        if (id > 1) try body.writer.writeByte(',');
        try body.writer.print("{{\"id\":\"{d}\"}}", .{id});
    }
    try body.writer.writeAll("]}");
    const message = try processor_message.frame(
        try allocator.alloc(u8, processor_message.encoded_size_max),
        body.written(),
        &.{ .operation_id = 1, .tenant = "tenant-a", .context = .null },
    );
    const framed = @import("runtime_test_support").framed_batch_event;
    const event = try framed(allocator, &@as([test_batch_size][]const u8, @splat(message)));
    try std.testing.expect(event.len <= 6 * 1024 * 1024);
    try std.testing.expect(event.len > 6_000_000);

    var measured: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var invocation = std.heap.ArenaAllocator.init(measured.allocator());
    defer invocation.deinit();
    var fake: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    const response = try handle_invocation_observed(
        invocation.allocator(),
        measured.allocator(),
        event,
        ExecutionAdapter.init(&fake),
        test_publisher(&publisher),
        test_batch_size,
        .{},
    );
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(0, fake.trace_count);
    try std.testing.expectEqual(5, publisher.requests);
    try std.testing.expectEqual(test_batch_size, publisher.send_count);
    for (publisher.messages) |encoded| {
        const completion = try processor_message.decode(allocator, encoded);
        const diagnostic = completion.body.object.get("error").?.object;
        try std.testing.expectEqualStrings(
            "The Body exceeds the 64-command complete Result capacity.",
            diagnostic.get("message").?.string,
        );
        try std.testing.expectEqualStrings("tenant-a", completion.tenant);
    }
    errdefer std.debug.print("dense delivery arena={d} bytes={d}\n", .{
        invocation.queryCapacity(), measured.allocated_bytes,
    });
    try std.testing.expect(measured.allocated_bytes < 32 * 1024 * 1024);
}

test "fifty maximum lookup bodies fit one native request and publish complete accounts" {
    var fixtures = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer fixtures.deinit();
    const allocator = fixtures.allocator();
    const fake = try allocator.create(FakeExecution);
    fake.* = .{ .lookup_count = test_batch_size * command_count_max };
    var body: std.Io.Writer.Allocating = .init(allocator);
    try body.writer.writeAll("{\"lookup_accounts\":[");
    for (0..command_count_max) |index| {
        if (index > 0) try body.writer.writeByte(',');
        const id = @as(u128, std.math.maxInt(u128)) - command_count_max + index;
        try body.writer.print("{{\"id\":\"{d}\",\"alias\":", .{id});
        try std.json.Stringify.value(&@as([64]u8, @splat('\x00')), .{}, &body.writer);
        try body.writer.writeByte('}');
        for (0..test_batch_size) |copy| {
            const account = &fake.lookup_results[index * test_batch_size + copy];
            account.* = maximum_test_account();
            account.id = id;
        }
    }
    try body.writer.writeAll("]}");
    const message = try test_body_message(allocator, 1, body.written());
    // Valid JSON whitespace consumes the entire raw envelope allowance.
    const padded = try allocator.alloc(u8, processor_message.encoded_size_max);
    @memcpy(padded[0..message.len], message);
    @memset(padded[message.len..], ' ');
    const framed = @import("runtime_test_support").framed_batch_event;
    const event = try framed(allocator, &@as([test_batch_size][]const u8, @splat(padded)));
    try std.testing.expect(event.len <= 6 * 1024 * 1024);
    var measured: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var invocation = std.heap.ArenaAllocator.init(measured.allocator());
    defer invocation.deinit();
    var publisher: FakePublisher = .{};
    const response = try handle_invocation_observed(
        invocation.allocator(),
        measured.allocator(),
        event,
        ExecutionAdapter.init(fake),
        test_publisher(&publisher),
        test_batch_size,
        .{},
    );
    errdefer std.debug.print("payload={d} arena={d} bytes={d} allocations={d} send={d}\n", .{
        event.len,            invocation.queryCapacity(), measured.allocated_bytes,
        measured.allocations, publisher.message.len,
    });
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqualSlices(Family, &.{.lookup_accounts}, fake.trace[0..fake.trace_count]);
    for (fake.lookup_ids, 0..) |id, index| {
        const first = @as(u128, std.math.maxInt(u128)) - command_count_max;
        try std.testing.expectEqual(first + index % command_count_max, id);
    }
    try std.testing.expectEqual(5, publisher.requests);
    try std.testing.expectEqual(50, publisher.send_count);
    // The fake publisher retains all 50 full-width replies through the end of the test.
    try std.testing.expect(invocation.queryCapacity() < 24 * 1024 * 1024);
    try std.testing.expect(measured.allocated_bytes < 24 * 1024 * 1024);
    try std.testing.expect(measured.allocations < 128);
    for (publisher.messages[0..publisher.send_count]) |message_body| {
        try std.testing.expect(message_body.len > 64 * 1024);
        try std.testing.expect(message_body.len <= completion_buffer_size);
    }
    const completion = try processor_message.decode(allocator, publisher.message);
    const accounts = completion.body.object.get("lookup_accounts").?.array.items;
    try std.testing.expectEqual(64, accounts.len);
    for (accounts) |lookup| try std.testing.expect(lookup.object.contains("account"));
}

test "malformed final creation range cannot publish a valid looking prefix in either family" {
    const account_body = "{\"create_accounts\":[{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1},{\"id\":\"2\",\"flags\":[],\"ledger\":1,\"code\":1}]}";
    const transfer_body = "{\"create_transfers\":[{\"id\":\"3\",\"flags\":[],\"debit_account_id\":\"1\",\"credit_account_id\":\"2\",\"amount\":\"1\",\"ledger\":1,\"code\":1},{\"id\":\"4\",\"flags\":[],\"debit_account_id\":\"1\",\"credit_account_id\":\"2\",\"amount\":\"1\",\"ledger\":1,\"code\":1}]}";
    for ([_][]const u8{ account_body, transfer_body }, 0..) |body, family| {
        for ([_]?usize{ 0, 1, 3, 5, null }) |count| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var fake: FakeExecution = .{};
            if (family == 0) {
                fake.account_reply_count = count;
                if (count == null) fake.account_outcomes[3] = .{ .rejected = tigerbeetle.account_exists };
            } else {
                fake.transfer_reply_count = count;
                if (count == null) fake.transfer_outcomes[3] = .{ .rejected = tigerbeetle.transfer_exists };
            }
            var publisher: FakePublisher = .{};
            const response = try test_invoke(arena.allocator(), &.{ body, body }, &fake, &publisher);
            try std.testing.expectEqualStrings("{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"},{\"itemIdentifier\":\"message-1\"}]}", response);
            try std.testing.expectEqual(@as(usize, 1), fake.trace_count);
            try std.testing.expectEqual(@as(u8, 0), publisher.send_count);
        }
    }
}

test "fully found created and replayed Operations publish SUCCESS with actual codes" {
    for (0..2) |attempt| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var fake: FakeExecution = .{};
        if (attempt == 1) {
            fake.account_outcomes[0] = .{ .rejected = tigerbeetle.account_exists };
            fake.account_outcomes[1] = .{ .rejected = tigerbeetle.account_linked_event_failed };
            fake.transfer_outcomes[0] = .{ .rejected = tigerbeetle.transfer_exists };
        }
        for (0..2) |index| {
            fake.lookup_results[index] = std.mem.zeroes(tigerbeetle.Account);
            fake.lookup_results[index].id = index + 1;
        }
        fake.lookup_count = 2;
        var publisher: FakePublisher = .{};
        const response = try test_invoke(arena.allocator(), &.{execution_body}, &fake, &publisher);
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
        const decoded = try test_results(arena.allocator(), publisher.messages[0..publisher.send_count]);
        const payload = decoded.results[0].valid.result.success.object;
        const accounts = payload.get("create_accounts").?.array.items;
        try std.testing.expectEqualStrings(if (attempt == 0) "created" else "exists", accounts[0].object.get("error_code").?.string);
        try std.testing.expectEqualStrings(if (attempt == 0) "created" else "linked_event_failed", accounts[1].object.get("error_code").?.string);
    }
}

fn executable_invocation_allocation_case(allocator: Allocator, event: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    const response = try handleInvocation(arena.allocator(), event, ExecutionAdapter.init(&execution), test_publisher(&publisher));
    try std.testing.expect(execution.trace_count == 0 or execution.trace_count == 3);
    if (publisher.send_count > 0) try std.testing.expectEqual(@as(usize, 3), execution.trace_count);
    try std.testing.expect(response.len > 0);
}

test "executable invocation allocation faults include post effect publication and response cleanup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const message = try test_body_message(arena.allocator(), 1, execution_body);
    const event = try testEvent(arena.allocator(), &.{message});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, executable_invocation_allocation_case, .{event});
}

test "alternating queues preserve delivery order and stop after failed or uncertain replies" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var messages: [test_batch_size][]const u8 = undefined;
    for (&messages, 0..) |*message, index| {
        message.* = try processor_message.frame(
            try arena.alloc(u8, completion_buffer_size),
            "true",
            &.{
                .operation_id = index + 1,
                .tenant = if (index % 2 == 0) "tenant-a" else "tenant-b",
                .context = .{ .integer = @intCast(index) },
                .result_queue = if (index % 2 == 0) null else "https://sqs.example.invalid/next",
            },
        );
    }
    const event = try testEvent(arena, &messages);
    for ([_]?usize{ null, 0, 1, 2 }) |fail_at| {
        for ([_]bool{ false, true }) |ambiguous| {
            var execution: FakeExecution = .{};
            var publisher: FakePublisher = .{ .fail_at = fail_at, .ambiguous = ambiguous };
            const response = try handleInvocation(
                arena,
                event,
                ExecutionAdapter.init(&execution),
                test_publisher(&publisher),
            );
            const prefix = fail_at orelse messages.len;
            try expect_retry_suffix(arena, response, prefix, messages.len);
            try std.testing.expectEqual(@min(prefix + 1, messages.len), publisher.requests);
            const captured = prefix + @as(usize, @intFromBool(fail_at != null and ambiguous));
            try std.testing.expectEqual(captured, publisher.send_count);
            for (publisher.messages[0..captured], 0..) |message, index| {
                const decoded = try processor_message.decode(arena, message);
                const source = try processor_message.decode(arena, messages[index]);
                try std.testing.expectEqual(source.operation_id, decoded.operation_id);
                try std.testing.expectEqualStrings(source.tenant, decoded.tenant);
                try std.testing.expectEqual(source.context.integer, decoded.context.integer);
                try std.testing.expect(decoded.result_queue == null);
                try std.testing.expectEqualStrings(source.result_queue orelse test_queue, publisher.routes[index]);
                const batch = try test_results(arena, &.{message});
                try std.testing.expectEqual(1, batch.results.len);
                try std.testing.expect(batch.results[0].valid.result == .failure);
            }
        }
    }
}

test "large lookup and mixed Results traverse Completion conditional persistence and authenticated query first wins" {
    const tiger_beetle_completion_processor = @import("tiger_beetle_completion_processor");
    const persistence = @import("operation_persistence");
    const query = @import("query_lambda");
    for ([_]bool{ false, true }) |mixed| {
        for ([_]bool{ false, true }) |reverse| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();
            var body: std.Io.Writer.Allocating = .init(allocator);
            try body.writer.writeByte('{');
            if (mixed) try body.writer.writeAll("\"create_accounts\":[{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1}],");
            try body.writer.writeAll("\"lookup_accounts\":[");
            for (0..32) |i| {
                if (i != 0) try body.writer.writeByte(',');
                try body.writer.print("{{\"id\":\"{d}\",\"alias\":\"same\"}}", .{i + 1});
            }
            try body.writer.writeAll("]}");
            const original = try test_body_message(allocator, 1, body.written());
            const queued = (parseRecord(allocator, "source", original)).valid;
            const stored_operation = try test_stored_operation(allocator, &queued);
            var store = persistence.test_support.Store.init(&stored_operation);
            var messages: [2][]const u8 = undefined;
            for (&messages, 0..) |*message, attempt| {
                // Only the queued bytes survive invocation restart. No saved native observation.
                var execution: FakeExecution = .{};
                execution.lookup_count = if (attempt == 0) 32 else 31;
                for (execution.lookup_results[0..execution.lookup_count], 0..) |*account, i| {
                    account.* = std.mem.zeroes(tigerbeetle.Account);
                    account.id = i + 1;
                    account.debits_posted = if (attempt == 0) 90 else 70;
                    account.user_data_128 = std.math.maxInt(u128);
                }
                if (attempt == 1) execution.account_outcomes[0] = .{ .rejected = tigerbeetle.account_exists };
                var publisher: FakePublisher = .{};
                const response = try handleInvocation(allocator, try testEvent(allocator, &.{original}), ExecutionAdapter.init(&execution), test_publisher(&publisher));
                try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
                try std.testing.expectEqualSlices(Family, if (mixed) &.{ .create_accounts, .lookup_accounts } else &.{.lookup_accounts}, execution.trace[0..execution.trace_count]);
                try std.testing.expect(publisher.message.len > 4096);
                message.* = publisher.message;
            }
            const first: usize = @intFromBool(reverse);
            for ([_]usize{ first, 1 - first, first }) |arrival| {
                const response = try tiger_beetle_completion_processor.test_support.invoke(allocator, messages[arrival], &store);
                try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
            }
            try std.testing.expectEqual(@as(usize, 1), store.writes);
            const stored = try store.read(allocator, 1);
            const queried = try query.test_support.query(allocator, &stored);
            const outer = try std.json.parseFromSliceLeaky(std.json.Value, allocator, queried, .{});
            try std.testing.expectEqual(@as(i64, 200), outer.object.get("statusCode").?.integer);
            const restored = try operation.parseOutputJSON(allocator, outer.object.get("body").?.string);
            const expected = (try test_results(allocator, &.{messages[first]})).results[0].valid.result;
            const expected_buffer = try allocator.create([operation.result_size_max]u8);
            const actual_buffer = try allocator.create([operation.result_size_max]u8);
            try std.testing.expectEqualStrings(try operation.writeCompletionJSON(expected_buffer, &expected), try operation.writeCompletionJSON(actual_buffer, &restored.state.completed));
            const payload = if (reverse) restored.state.completed.failure else restored.state.completed.success;
            const lookups = payload.object.get("lookup_accounts").?.array.items;
            try std.testing.expectEqual(@as(usize, 32), lookups.len);
            try std.testing.expectEqualStrings(if (reverse) "70" else "90", lookups[0].object.get("account").?.object.get("debits_posted").?.string);
            try std.testing.expectEqualStrings("340282366920938463463374607431768211455", lookups[0].object.get("account").?.object.get("user_data_128").?.string);
        }
    }
}

test "individual completion retry preserves other persisted results and source acknowledgements" {
    const tiger_beetle_completion_processor = @import("tiger_beetle_completion_processor");
    const persistence = @import("operation_persistence");
    for ([_]bool{ false, true }) |completed_subset| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var execution: FakeExecution = .{};
        var publisher: FakePublisher = .{};
        const source_response = try test_invoke(allocator, &.{ "true", "true", "true" }, &execution, &publisher);
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", source_response);
        try std.testing.expectEqual(@as(usize, 0), execution.trace_count);
        var store: persistence.test_support.Store = .{};
        for (&store.entries, 0..) |*entry, i| {
            const message = (parseRecord(allocator, "source", try test_body_message(allocator, i + 1, "true"))).valid;
            entry.* = try test_stored_operation(allocator, &message);
        }
        if (completed_subset) {
            // A different aggregate has already completed the middle entry.
            try store.completeById(allocator, 2, &.{ .success = .{ .string = "earlier winner" } }, 1_700_000_000);
        }
        store.fail_at = store.calls + 2;
        for (publisher.messages[0..2]) |message| {
            _ = try tiger_beetle_completion_processor.test_support.invoke(allocator, message, &store);
        }
        const failed = try tiger_beetle_completion_processor.test_support.invoke(allocator, publisher.messages[2], &store);
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"}]}", failed);
        try std.testing.expectEqual(@as(usize, 2), store.writes);
        try std.testing.expect(store.entries[2].?.state == .submitted);
        store.fail_at = null;
        const replayed = try tiger_beetle_completion_processor.test_support.invoke(allocator, publisher.messages[2], &store);
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", replayed);
        try std.testing.expectEqual(@as(usize, 3), store.writes);
        _ = try tiger_beetle_completion_processor.test_support.invoke(allocator, publisher.message, &store);
        try std.testing.expectEqual(@as(usize, 3), store.writes);
        const batch = try test_results(allocator, publisher.messages[0..publisher.send_count]);
        for (store.entries, batch.results, 0..) |slot, decoded, i| {
            if (completed_subset and i == 1) {
                try std.testing.expectEqualStrings("earlier winner", slot.?.state.completed.success.string);
                try std.testing.expectEqual(@as(i64, 1_700_000_000), slot.?.last_updated.?);
            } else {
                const expected = try allocator.create([operation.result_size_max]u8);
                const actual = try allocator.create([operation.result_size_max]u8);
                try std.testing.expectEqualStrings(try operation.writeCompletionJSON(expected, &decoded.valid.result), try operation.writeCompletionJSON(actual, &slot.?.state.completed));
            }
        }
    }
}

test "restarted deliveries repeat original chains after every interruption without a recovery journal" {
    const Boundary = enum { account_error, account_malformed, after_accounts, after_transfers, rejected_lookup, before_publish, lost_ack };
    for (std.enums.values(Boundary)) |boundary| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const original = try test_body_message(allocator, 1, execution_body);
        const event = try testEvent(allocator, &.{original});
        // These copies are assertions only. The restarted driver receives only original JSON.
        var original_accounts: [2]tigerbeetle.Account = undefined;
        var original_transfer: tigerbeetle.Transfer = undefined;
        {
            var invocation = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer invocation.deinit();
            var execution: FakeExecution = .{};
            switch (boundary) {
                .account_error => execution.account_errors[1] = error.LostReply,
                .account_malformed => execution.account_reply_count = 1,
                .after_accounts => execution.transfer_errors[0] = error.Interrupted,
                .after_transfers => execution.lookup_error = error.Interrupted,
                .rejected_lookup => {
                    execution.transfer_outcomes[0] = .{ .rejected = 21 };
                    execution.lookup_error = error.Interrupted;
                },
                .before_publish, .lost_ack => {},
            }
            var publisher: FakePublisher = .{};
            if (boundary == .before_publish) publisher.send_error = error.AmbiguousSend;
            const response = try handleInvocation(invocation.allocator(), event, ExecutionAdapter.init(&execution), test_publisher(&publisher));
            try std.testing.expectEqualStrings(if (boundary == .lost_ack) "{\"batchItemFailures\":[]}" else "{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"}]}", response);
            const phase_count: usize = switch (boundary) {
                .account_error, .account_malformed => 1,
                .after_accounts => 2,
                else => 3,
            };
            try std.testing.expectEqualSlices(Family, families[0..phase_count], execution.trace[0..execution.trace_count]);
            try std.testing.expectEqual(@as(u8, if (boundary == .before_publish or boundary == .lost_ack) 1 else 0), publisher.send_count);
            @memcpy(&original_accounts, execution.accounts[0..2]);
            if (phase_count > 1) original_transfer = execution.transfers[0];
        }
        var invocation = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer invocation.deinit();
        var execution: FakeExecution = .{};
        execution.account_outcomes[0] = .{ .rejected = tigerbeetle.account_exists };
        execution.account_outcomes[1] = .{ .rejected = tigerbeetle.account_linked_event_failed };
        execution.transfer_outcomes[0] = .{ .rejected = if (boundary == .rejected_lookup) 68 else tigerbeetle.transfer_exists };
        execution.lookup_count = 2;
        for (execution.lookup_results[0..2], 0..) |*account, i| {
            account.* = std.mem.zeroes(tigerbeetle.Account);
            account.id = i + 1;
            account.credits_posted = 70;
        }
        var publisher: FakePublisher = .{};
        const response = try handleInvocation(invocation.allocator(), event, ExecutionAdapter.init(&execution), test_publisher(&publisher));
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
        try std.testing.expectEqualSlices(Family, &families, execution.trace[0..execution.trace_count]);
        for (original_accounts, execution.accounts[0..2]) |expected, actual| try std.testing.expectEqualDeep(expected, actual);
        if (boundary != .account_error and boundary != .account_malformed) try std.testing.expectEqualDeep(original_transfer, execution.transfers[0]);
        try std.testing.expectEqualSlices(u128, &.{ 2, 1 }, execution.lookup_ids[0..2]);
        const entry = (try test_results(invocation.allocator(), publisher.messages[0..publisher.send_count])).results[0].valid;
        try std.testing.expectEqual(@as(u128, 1), entry.operation_id);
        const payload = if (boundary == .rejected_lookup) entry.result.failure else entry.result.success;
        try std.testing.expect(!payload.object.contains("operation_id"));
        const transfers = payload.object.get("create_transfers").?.array.items;
        try std.testing.expectEqualStrings(if (boundary == .rejected_lookup) "id_already_failed" else "exists", transfers[0].object.get("error_code").?.string);
        const lookups = payload.object.get("lookup_accounts").?.array.items;
        try std.testing.expectEqualStrings("credit", lookups[0].object.get("alias").?.string);
        try std.testing.expectEqualStrings("70", lookups[0].object.get("account").?.object.get("credits_posted").?.string);
        // Exact complete bytes are checked against independently constructed typed outcomes.
        var expected_plan = (try test_plan(allocator, execution_body)).admitted;
        expected_plan.chains = .{ .accepted, if (boundary == .rejected_lookup) .rejected else .accepted };
        expected_plan.outcomes[0] = .{ .created = tigerbeetle.account_exists };
        expected_plan.outcomes[1] = .{ .created = tigerbeetle.account_linked_event_failed };
        expected_plan.outcomes[2] = .{ .created = if (boundary == .rejected_lookup) 68 else tigerbeetle.transfer_exists };
        expected_plan.outcomes[3] = .{ .found = execution.lookup_results[1] };
        expected_plan.outcomes[4] = .{ .found = execution.lookup_results[0] };
        const expected_buffer = try allocator.create([operation.result_size_max]u8);
        const actual_buffer = try allocator.create([operation.result_size_max]u8);
        try std.testing.expectEqualStrings(try write_result(expected_buffer, &expected_plan), try test_result_body(actual_buffer, &entry.result));
    }
}

test "repeated unresolved deliveries never manufacture exhaustion FAILURE" {
    for (0..5) |_| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var execution: FakeExecution = .{};
        execution.lookup_error = error.SyntheticTermination;
        var publisher: FakePublisher = .{};
        const response = try test_invoke(arena.allocator(), &.{execution_body}, &execution, &publisher);
        try std.testing.expectEqualSlices(Family, &families, execution.trace[0..execution.trace_count]);
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"}]}", response);
        try std.testing.expectEqual(@as(u8, 0), publisher.send_count);
    }
}

test "synthetic maximum envelopes retain nineteen digit timing across six requests" {
    // Real Results leave headroom for metadata. Fill the entire transport allowance
    // here to verify the producer and sender agree on the worst-case request shape.
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var batch: Batch = undefined;
    try batch.init(arena, test_batch_size);
    defer batch.deinit();
    var observations: [test_batch_size]RecordObservation = undefined;
    var retries = @as([test_batch_size]bool, @splat(true));
    var publisher: FakePublisher = .{};
    const adapter = test_publisher(&publisher);
    const publication: Publication = .{
        .arena = arena,
        .publisher = &adapter,
        .batch = &batch,
        .retries = &retries,
        .observations = &observations,
    };
    for (&observations, 0..) |*observation, index| {
        observation.* = .{ .trace = logging.Context.init(.{}, component) };
        const candidate: Batch.Candidate = .{
            .source = index,
            .sent_ms = std.math.maxInt(i64) - @as(i64, @intCast(index)),
            .queue_url = test_queue,
        };
        var reservation = (try batch.reserve(&candidate)).reserved;
        if (reservation.buffer.len < completion_buffer_size) {
            try std.testing.expectEqual(.flush_first, try reservation.overflow());
            try std.testing.expect(publication.flush());
            reservation = (try batch.reserve(&candidate)).reserved;
        }
        try std.testing.expectEqual(115328, reservation.buffer.len);
        @memset(reservation.buffer, @intCast('A' + index % 26));
        try std.testing.expectEqual(.added, try reservation.commit(reservation.buffer.len));
    }
    try std.testing.expect(publication.flush());
    try std.testing.expectEqualSlices(usize, &.{ 9, 9, 9, 9, 9, 5 }, publisher.sizes[0..publisher.requests]);
    try std.testing.expectEqual(50, publisher.send_count);
    for (publisher.messages, publisher.timestamps, retries, 0..) |body, timestamp, retry, index| {
        try std.testing.expect(!retry);
        try std.testing.expectEqual(115328, body.len);
        try std.testing.expect(std.mem.allEqual(u8, body, @intCast('A' + index % 26)));
        try std.testing.expectEqual(std.math.maxInt(i64) - @as(i64, @intCast(index)), timestamp);
    }
}

test "bounded publication flushes before retrying the same Result after overflow" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var queued: [3]processor_message.Message = undefined;
    var plans: [3]?Planning = undefined;
    var observations: [3]RecordObservation = undefined;
    for (&queued, &plans, &observations, 0..) |*entry, *plan, *observation, index| {
        const message = try test_body_message(arena, index + 1, "true");
        entry.* = (parseRecord(arena, "source", message)).valid;
        plan.* = try plan_body(arena, &entry.body);
        observation.* = .{ .trace = logging.Context.init(.{}, component) };
    }
    const result = try arena.create([operation.result_size_max]u8);
    var batch: Batch = undefined;
    try batch.init(arena, queued.len);
    defer batch.deinit();
    // Simulate a short tail without altering the production reservation limits.
    const single_size = (try processor_message.frame(
        batch.bodies,
        write_diagnostic(result, &plans[0].?.rejected),
        &.{ .operation_id = 1, .tenant = queued[0].tenant, .context = .null },
    )).len;
    const original = batch.bodies;
    batch.bodies = original[0 .. single_size + 1];
    defer batch.bodies = original;
    var retries = @as([3]bool, @splat(false));
    var publisher: FakePublisher = .{ .fail_at = 1, .ambiguous = true };
    const adapter = test_publisher(&publisher);
    const publication: Publication = .{
        .arena = arena,
        .publisher = &adapter,
        .batch = &batch,
        .retries = &retries,
        .observations = &observations,
    };
    publication.publish(&queued, &plans, &.{ 0, 1, 2 }, result);
    try std.testing.expectEqualSlices(bool, &.{ false, true, true }, &retries);
    try std.testing.expectEqual(2, publisher.requests);
    for (publisher.messages[0..2], 0..) |message, i| {
        try std.testing.expectEqual(single_size, message.len);
        const decoded = try processor_message.decode(arena, message);
        try std.testing.expectEqual(i + 1, decoded.operation_id);
    }
    const limited: Batch.Candidate = .{
        .source = 0,
        .queue_url = test_queue,
        .limit = single_size - 1,
    };
    try std.testing.expectError(error.MessageTooLarge, Publication.stage(
        &batch,
        &limited,
        &queued[0],
        write_diagnostic(result, &plans[0].?.rejected),
    ));
    try std.testing.expect(!batch.pending);
    try std.testing.expectEqual(0, batch.count);

    // A non-writer error cancels the candidate and still publishes the pending prefix.
    queued[1].tenant = "";
    plans[2] = try test_plan(arena, "{\"lookup_accounts\":[{\"id\":\"3\"}]}");
    plans[2].?.admitted.outcomes[0] = .{ .missing = "Account was not found." };
    const expected = try arena.dupe(u8, write_diagnostic(result, &plans[1].?.rejected));
    for ([_]?usize{ null, 0 }) |failure| {
        publisher = .{ .fail_at = failure };
        publication.publish(&queued, &plans, &.{ 0, 1, 2 }, result);
        try std.testing.expectEqual(1, publisher.requests);
        try std.testing.expectEqualSlices(bool, &.{ failure != null, true, true }, &retries);
        try std.testing.expectEqualStrings("publication_encode", observations[1].trace.record.stage);
        try std.testing.expectEqualStrings("BlockedByEarlierPublication", observations[2].trace.record.reason.?);
        // The blocked lookup must leave the preceding diagnostic in the scratch buffer.
        try std.testing.expectEqualStrings(expected, result[0..expected.len]);
        try std.testing.expect(!batch.pending);
    }

    plans[2].?.admitted.outcomes[0] = .unsubmitted;
    observations[2].trace.finish(.ERROR, "native", "retry", "NativeDisconnected");
    publisher = .{};
    publication.publish(&queued, &plans, &.{ 0, 1, 2 }, result);
    try std.testing.expect(retries[2]);
    try std.testing.expectEqualStrings("NativeDisconnected", observations[2].trace.record.reason.?);
}

test "redelivery regroups only intact original chains after a lost shared reply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const original = try test_body_message(allocator, 17, execution_body);
    const neighbor = try test_body_message(allocator, 18, "{\"create_accounts\":[{\"id\":\"9\",\"flags\":[],\"ledger\":1,\"code\":1}]}");
    {
        var first = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer first.deinit();
        var execution: FakeExecution = .{ .account_reply_count = 0 };
        var publisher: FakePublisher = .{};
        const response = try handleInvocation(first.allocator(), try testEvent(first.allocator(), &.{ original, neighbor }), ExecutionAdapter.init(&execution), test_publisher(&publisher));
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"},{\"itemIdentifier\":\"message-1\"}]}", response);
        try std.testing.expectEqualSlices(Family, &.{.create_accounts}, execution.trace[0..execution.trace_count]);
        try std.testing.expectEqual(@as(usize, 3), execution.account_count);
        try std.testing.expectEqual(@as(u8, 0), publisher.send_count);
    }
    const different_neighbor = try test_body_message(allocator, 19, "{\"create_accounts\":[{\"id\":\"10\",\"flags\":[],\"ledger\":1,\"code\":1}]}");
    var execution: FakeExecution = .{};
    execution.account_outcomes[1] = .{ .rejected = tigerbeetle.account_exists };
    execution.account_outcomes[2] = .{ .rejected = tigerbeetle.account_linked_event_failed };
    var publisher: FakePublisher = .{};
    const response = try handleInvocation(allocator, try testEvent(allocator, &.{ different_neighbor, original }), ExecutionAdapter.init(&execution), test_publisher(&publisher));
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqualSlices(Family, &families, execution.trace[0..execution.trace_count]);
    for ([_]u128{ 10, 1, 2 }, execution.accounts[0..3], [_]u16{ 0, tigerbeetle.account_linked, 0 }) |id, account, flags| {
        try std.testing.expectEqual(id, account.id);
        try std.testing.expectEqual(flags, account.flags);
    }
    const batch = try test_results(allocator, publisher.messages[0..publisher.send_count]);
    try std.testing.expectEqual(@as(u128, 19), batch.results[0].valid.operation_id);
    try std.testing.expectEqual(@as(u128, 17), batch.results[1].valid.operation_id);
    try std.testing.expectEqualStrings("exists", batch.results[1].valid.result.failure.object.get("create_accounts").?.array.items[0].object.get("error_code").?.string);
}

test "pending resolution replay retains original timeout amount and inheritance sentinels" {
    const modes = [_]struct { flags: u16, amount: []const u8, parsed_amount: u128 }{
        .{ .flags = 4, .amount = "340282366920938463463374607431768211455", .parsed_amount = std.math.maxInt(u128) },
        .{ .flags = 8, .amount = "0", .parsed_amount = 0 },
        .{ .flags = 8, .amount = "10", .parsed_amount = 10 },
    };
    for (modes) |mode| {
        for (0..2) |attempt| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const body = try std.fmt.allocPrint(
                arena.allocator(),
                "{{\"create_transfers\":[{{\"id\":\"3\",\"flags\":[\"pending\"],\"debit_account_id\":\"1\",\"credit_account_id\":\"2\",\"amount\":\"10\",\"ledger\":1,\"code\":1,\"timeout\":7}},{{\"id\":\"4\",\"flags\":[\"{s}\"],\"pending_id\":\"3\",\"amount\":\"{s}\"}}]}}",
                .{ if (mode.flags == 4) "post_pending_transfer" else "void_pending_transfer", mode.amount },
            );
            var execution: FakeExecution = .{};
            if (attempt == 1) {
                execution.transfer_outcomes[0] = .{ .rejected = tigerbeetle.transfer_exists };
                execution.transfer_outcomes[1] = .{ .rejected = tigerbeetle.transfer_linked_event_failed };
            }
            var publisher: FakePublisher = .{ .send_error = if (attempt == 0) error.AmbiguousSend else null };
            const response = try test_invoke(arena.allocator(), &.{body}, &execution, &publisher);
            try std.testing.expectEqualStrings(if (attempt == 0) "{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"}]}" else "{\"batchItemFailures\":[]}", response);
            try std.testing.expectEqualSlices(Family, &.{.create_transfers}, execution.trace[0..execution.trace_count]);
            const pending = execution.transfers[0];
            const post = execution.transfers[1];
            try std.testing.expectEqual(@as(u128, 3), pending.id);
            try std.testing.expectEqual(@as(u32, 7), pending.timeout);
            try std.testing.expectEqual(@as(u16, 3), pending.flags);
            try std.testing.expectEqual(@as(u128, 4), post.id);
            try std.testing.expectEqual(@as(u128, 3), post.pending_id);
            try std.testing.expectEqual(mode.parsed_amount, post.amount);
            try std.testing.expectEqual(@as(u128, 0), post.debit_account_id);
            try std.testing.expectEqual(@as(u128, 0), post.credit_account_id);
            try std.testing.expectEqual(@as(u32, 0), post.ledger);
            try std.testing.expectEqual(@as(u16, 0), post.code);
            try std.testing.expectEqual(@as(u32, 0), post.timeout);
            try std.testing.expectEqual(mode.flags, post.flags);
            const result = (try test_results(arena.allocator(), publisher.messages[0..publisher.send_count])).results[0].valid.result;
            try std.testing.expect(result == .success);
        }
    }
}

test "response allocation failure after successful publication leaves safe whole invocation redelivery" {
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    const event = try testEvent(outer.allocator(), &.{try test_body_message(outer.allocator(), 1, execution_body)});
    var after_send: usize = 0;
    var before_send: usize = 0;
    var reached_success = false;
    // Fail logical allocations above the arena, including a response that fits an existing chunk.
    for (0..1000) |fail_index| {
        var invocation = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer invocation.deinit();
        var failing = std.testing.FailingAllocator.init(invocation.allocator(), .{ .fail_index = fail_index });
        var execution: FakeExecution = .{};
        var publisher: FakePublisher = .{};
        const response = handleInvocation(failing.allocator(), event, ExecutionAdapter.init(&execution), test_publisher(&publisher)) catch |err| {
            // Allocating JSON writers report allocation failure as WriteFailed.
            try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
            if (publisher.send_count == 1) {
                try std.testing.expectEqualSlices(Family, &families, execution.trace[0..execution.trace_count]);
                after_send += 1;
            } else before_send += 1;
            continue;
        };
        try std.testing.expectEqualStrings(if (publisher.send_count == 1)
            "{\"batchItemFailures\":[]}"
        else
            "{\"batchItemFailures\":[{\"itemIdentifier\":\"message-0\"}]}", response);
        if (!failing.has_induced_failure) {
            reached_success = true;
            break;
        }
    }
    try std.testing.expect(reached_success);
    try std.testing.expect(before_send > 0);
    try std.testing.expect(after_send > 0);
}

test "internal route overrides publication destination while outgoing route is absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const input = "{\"operation_id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":true,\"result_queue\":\"https://sqs.example.invalid/next\"}";
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    const response = try handleInvocation(allocator, try testEvent(allocator, &.{input}), ExecutionAdapter.init(&execution), test_publisher(&publisher));
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(@as(u8, 1), publisher.send_count);
    try std.testing.expectEqualStrings("https://sqs.example.invalid/next", publisher.routes[0]);
    const result = try processor_message.decode(allocator, publisher.messages[0]);
    try std.testing.expect(result.result_queue == null);
    try std.testing.expect(result.body.object.contains("error"));
    try std.testing.expect(!result.body.object.contains("type"));
    try std.testing.expect(!result.body.object.contains("payload"));
}

// Tests observe separately published messages through the actual codec and final interpreter.
const TestResults = struct {
    results: []const struct { valid: struct { operation_id: u128, result: operation.Completion } },
};
fn test_results(allocator: Allocator, messages: []const []const u8) !TestResults {
    const results = try allocator.alloc(@typeInfo(@TypeOf(@as(TestResults, undefined).results)).pointer.child, messages.len);
    for (messages, results) |bytes, *entry| {
        const message = try processor_message.decode(allocator, bytes);
        entry.* = .{ .valid = .{
            .operation_id = message.operation_id,
            .result = try @import("tiger_beetle_completion_processor").test_support.interpret(&message.body),
        } };
    }
    return .{ .results = results };
}
fn test_interpret_body(allocator: Allocator, bytes: []const u8) !operation.Completion {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{});
    return @import("tiger_beetle_completion_processor").test_support.interpret(&value);
}
fn test_result_body(buffer: []u8, result: *const operation.Completion) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    const body = switch (result.*) {
        .success, .failure => |value| value,
    };
    try std.json.Stringify.value(body, .{}, &writer);
    return writer.buffered();
}
fn test_stored_operation(allocator: Allocator, message: *const processor_message.Message) !operation.Operation {
    _ = allocator;
    return .{ .id = message.operation_id, .tenant = "tenant-a", .name = "test", .body = null, .state = .submitted, .last_updated = 1700000000, .expires_at = 1700086400, .hash = try operation.operationHash("tenant-a", "test", &message.body) };
}

test "internal Body above public intake cap reaches admission and missing route uses default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try allocator.alloc(u8, processor_message.body_size_max - 2);
    @memset(text, 'x');
    const input = try processor_message.encode(allocator, &.{ .operation_id = 1, .tenant = "tenant-a", .body = .{ .string = text }, .context = .null });
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    const response = try handleInvocation(allocator, try testEvent(allocator, &.{input}), ExecutionAdapter.init(&execution), test_publisher(&publisher));
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(@as(u8, 1), publisher.send_count);
    try std.testing.expect(std.mem.eql(u8, publisher.routes[0], test_queue));
    try std.testing.expectEqual(@as(usize, 0), execution.trace_count);
    const output = try processor_message.decode(allocator, publisher.messages[0]);
    try std.testing.expectEqualStrings("Expected a Body object.", output.body.object.get("error").?.object.get("message").?.string);
}

test "large internal command diagnostic preserves its prefix within the output bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var body = std.Io.Writer.Allocating.init(allocator);
    try body.writer.writeAll("{\"lookup_accounts\":[");
    for (0..5000) |index| {
        if (index > 0) try body.writer.writeByte(',');
        try body.writer.print("{{\"id\":\"{d}\"}}", .{index + 1});
    }
    try body.writer.writeAll(",{\"id\":\"5001\",\"alias\":null}]}");
    try std.testing.expect(body.written().len > operation.body_size_max);
    try std.testing.expect(body.written().len <= processor_message.body_size_max);
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    const response = try test_invoke(allocator, &.{body.written()}, &execution, &publisher);
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(@as(usize, 0), execution.trace_count);
    const message = try processor_message.decode(allocator, publisher.messages[0]);
    const entries = message.body.object.get("lookup_accounts").?.array.items;
    try std.testing.expectEqual(@as(usize, 5001), entries.len);
    for (entries[0..5000]) |entry| try std.testing.expect(entry == .null);
    try std.testing.expectEqualStrings("alias", entries[5000].object.get("field").?.string);
    // The final consumer can wrap the entire diagnostic without losing its prefix.
    const result = try @import("tiger_beetle_completion_processor").test_support.interpret(&message.body);
    try std.testing.expect(result == .failure);
    try std.testing.expect((try operation.completionEncodedSize(&result)) <= operation.result_size_max);
}

test "decoder reuse preserves aliases and completion metadata across records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const inputs = [_][]const u8{
        \\{"lookup_accounts":[{"id":"1","alias":"first"}]}
        ,
        \\{"lookup_accounts":[{"id":"0","alias":"second"}]}
        ,
        \\{"lookup_accounts":[{"id":"2","alias":"third"}]}
    };
    var messages: [inputs.len][]const u8 = undefined;
    for (inputs, &messages, 1..) |body, *encoded, id| {
        const tenant = try std.fmt.allocPrint(allocator, "tenant-{d}", .{id});
        const route = try std.fmt.allocPrint(allocator, "https://sqs.example.invalid/{d}", .{id});
        encoded.* = try processor_message.frame(
            try allocator.alloc(u8, completion_buffer_size),
            body,
            &.{
                .operation_id = id,
                .tenant = tenant,
                .context = .{ .string = tenant },
                .result_queue = route,
            },
        );
    }
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{};
    const response = try handleInvocation(
        allocator,
        try testEvent(allocator, &messages),
        ExecutionAdapter.init(&execution),
        test_publisher(&publisher),
    );
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
    try std.testing.expectEqual(messages.len, publisher.send_count);
    for (messages, [_][]const u8{ "first", "second", "third" }, 0..) |input, alias, index| {
        const source = try processor_message.decode(allocator, input);
        const completion = try processor_message.decode(allocator, publisher.messages[index]);
        try std.testing.expectEqual(source.operation_id, completion.operation_id);
        try std.testing.expectEqualStrings(source.tenant, completion.tenant);
        try std.testing.expectEqualStrings(source.context.string, completion.context.string);
        try std.testing.expectEqualStrings(source.result_queue.?, publisher.routes[index]);
        const result = completion.body.object.get("lookup_accounts").?.array.items[0];
        try std.testing.expectEqualStrings(alias, result.object.get("alias").?.string);
    }
}

test "normal native outputs and diagnostics preserve opaque trusted metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const context = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"unrecognized-domain":[null,true,"é\n\""],"reservation_id":"123"}
    , .{});
    for ([_][]const u8{ "{\"create_accounts\":[{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1}]}", "true" }) |body| {
        var source = try processor_message.decode(
            allocator,
            try test_body_message(allocator, 7, body),
        );
        source.tenant = "tenant-é\"\\\n";
        source.context = context;
        source.processor_grants = .{ .string = "opaque-grant" };
        source.result_queue = "https://sqs.example.invalid/domain-completion";
        const message = try processor_message.encode(allocator, &source);
        var execution: FakeExecution = .{};
        var publisher: FakePublisher = .{};
        const response = try handleInvocation(
            allocator,
            try testEvent(allocator, &.{message}),
            ExecutionAdapter.init(&execution),
            test_publisher(&publisher),
        );
        try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", response);
        const output = try processor_message.decode(allocator, publisher.message);
        try std.testing.expectEqual(source.operation_id, output.operation_id);
        try std.testing.expectEqualStrings(source.tenant, output.tenant);
        try std.testing.expectEqualStrings(
            try std.json.Stringify.valueAlloc(allocator, source.context, .{}),
            try std.json.Stringify.valueAlloc(allocator, output.context, .{}),
        );
        try std.testing.expectEqualStrings(source.result_queue.?, publisher.routes[0]);
        try std.testing.expect(output.result_queue == null);
        try std.testing.expect(output.processor_grants == .null);
        try std.testing.expectEqual(body[0] != '{', output.body.object.contains("error"));
    }
}

const PipelineIntake = struct {
    allocator: Allocator,
    store: *@import("operation_persistence").test_support.Store,
    messages: [3][]const u8 = undefined,
    sends: usize = 0,

    pub fn create(
        self: *PipelineIntake,
        _: Allocator,
        source: *const operation.Operation,
    ) !operation.Operation {
        return self.store.create(self.allocator, source);
    }

    pub fn send(
        self: *PipelineIntake,
        _: Allocator,
        queue_url: []const u8,
        message: []const u8,
    ) !void {
        try std.testing.expectEqualStrings("https://sqs.example.invalid/tigerbeetle", queue_url);
        std.debug.assert(self.sends < self.messages.len);
        self.messages[self.sends] = try self.allocator.dupe(u8, message);
        self.sends += 1;
    }
};

fn test_pipeline_submit(allocator: Allocator, backend: *PipelineIntake) !void {
    const intake = @import("intake_lambda");
    for ([_][]const u8{
        "{\"create_accounts\":[{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1}]}",
        "true",
        "{\"create_accounts\":[{\"id\":\"2\",\"flags\":[],\"ledger\":1,\"code\":1}]}",
    }, 0..) |body, i| {
        var uuid: [operation.uuid_string_size]u8 = undefined;
        const input = try std.fmt.allocPrint(
            allocator,
            "{{\"id\":\"{s}\",\"name\":\"TigerBeetle\",\"body\":{s}}}",
            .{ operation.uuidToString(i + 1, &uuid), body },
        );
        const response = try intake.test_support.submit(allocator, &.{
            .input = input,
            .subject = "tenant-é",
            .processor_grants = .{ .string = "original" },
        }, backend);
        const http = try std.json.parseFromSliceLeaky(std.json.Value, allocator, response, .{});
        try std.testing.expectEqual(@as(i64, 200), http.object.get("statusCode").?.integer);
        const queued = try processor_message.decode(allocator, backend.messages[i]);
        try std.testing.expectEqualStrings("tenant-é", queued.tenant);
        try std.testing.expect(queued.context == .null);
        try std.testing.expectEqualStrings("original", queued.processor_grants.string);
        try std.testing.expect(queued.result_queue == null);
        const stored = try backend.store.read(allocator, queued.operation_id);
        try std.testing.expect(stored.internal_ulid != 0);
        try std.testing.expectEqual(stored.internal_ulid, queued.internal_ulid);
        try std.testing.expectEqualStrings(queued.tenant, stored.tenant);
        try std.testing.expect(stored.state == .submitted);
    }
}

fn test_pipeline_query(
    allocator: Allocator,
    store: *@import("operation_persistence").test_support.Store,
    id: u128,
) !operation.Operation {
    const stored = try store.read(allocator, id);
    const response = try @import("query_lambda").test_support.query(allocator, &stored);
    const http = try std.json.parseFromSliceLeaky(std.json.Value, allocator, response, .{});
    try std.testing.expectEqual(@as(i64, 200), http.object.get("statusCode").?.integer);
    return operation.parseOutputJSON(allocator, http.object.get("body").?.string);
}

fn test_pipeline_redelivery(allocator: Allocator, intake: *PipelineIntake) !void {
    const completion = @import("tiger_beetle_completion_processor");
    // Restart with only queue bytes and durable state. Successful sends may
    // also be redelivered; the real completion request keeps the first Result.
    for (intake.messages) |message| {
        const queued = try processor_message.decode(allocator, message);
        try std.testing.expectEqualStrings("original", queued.processor_grants.string);
    }
    var replay_execution: FakeExecution = .{};
    @memset(replay_execution.account_outcomes[0..2], .{ .rejected = tigerbeetle.account_exists });
    var replay_publisher: FakePublisher = .{};
    const replay = try handleInvocation(
        allocator,
        try testEvent(allocator, &intake.messages),
        ExecutionAdapter.init(&replay_execution),
        test_publisher(&replay_publisher),
    );
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", replay);
    try std.testing.expectEqual(1, replay_publisher.requests);
    try std.testing.expectEqual(2, replay_execution.account_count);
    try std.testing.expectEqual(1, replay_execution.accounts[0].id);
    try std.testing.expectEqual(2, replay_execution.accounts[1].id);
    for (replay_publisher.messages[0..3]) |message| {
        const output = try processor_message.decode(allocator, message);
        const stored = try intake.store.read(allocator, output.operation_id);
        try std.testing.expectEqual(stored.internal_ulid, output.internal_ulid);
        try std.testing.expect(output.processor_grants == .null);
        _ = try completion.test_support.invoke(allocator, message, intake.store);
        _ = try completion.test_support.invoke(allocator, message, intake.store);
    }
    try std.testing.expectEqual(@as(usize, 3), intake.store.writes);
    for (0..3) |i| {
        const queried = try test_pipeline_query(allocator, intake.store, i + 1);
        const result = queried.state.completed;
        if (i != 1) {
            const accounts = result.success.object.get("create_accounts").?.array.items;
            try std.testing.expectEqualStrings("created", accounts[0].object.get("error_code").?.string);
        }
        try std.testing.expectEqual(i == 1, result == .failure);
        const payload = if (result == .success)
            result.success.object
        else
            result.failure.object;
        for ([_][]const u8{ "operation_id", "tenant", "context", "processor_grants", "result_queue" }) |key| {
            try std.testing.expect(!payload.contains(key));
        }
    }
}

test "authenticated pipeline retains Results through diagnostics duplicates and failed sends" {
    const completion = @import("tiger_beetle_completion_processor");
    for ([_]?usize{ null, 1 }) |fail_at| {
        for ([_]bool{ false, true }) |ambiguous| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();
            var store: @import("operation_persistence").test_support.Store = .{};
            var intake: PipelineIntake = .{ .allocator = allocator, .store = &store };
            try test_pipeline_submit(allocator, &intake);
            var execution: FakeExecution = .{};
            var publisher: FakePublisher = .{ .fail_at = fail_at, .ambiguous = ambiguous };
            const response = try handleInvocation(
                allocator,
                try testEvent(allocator, &intake.messages),
                ExecutionAdapter.init(&execution),
                test_publisher(&publisher),
            );
            try std.testing.expectEqual(1, publisher.requests);
            if (fail_at == null) {
                try expect_retry_suffix(allocator, response, 3, 3);
            } else if (ambiguous) {
                try expect_retry_suffix(allocator, response, 0, 3);
            } else {
                try expect_retry_suffix(allocator, response, 1, 2);
            }
            try std.testing.expectEqual(@as(usize, if (fail_at != null and !ambiguous) 2 else 3), publisher.send_count);
            for (publisher.messages[0..publisher.send_count]) |message| {
                const decoded = try processor_message.decode(allocator, message);
                try std.testing.expectEqualStrings("tenant-é", decoded.tenant);
                try std.testing.expect(decoded.context == .null);
                try std.testing.expectEqualStrings(
                    "{\"batchItemFailures\":[]}",
                    try completion.test_support.invoke(allocator, message, &store),
                );
                const queried = try test_pipeline_query(allocator, &store, decoded.operation_id);
                try std.testing.expect(queried.state == .completed);
            }
            if (fail_at != null and !ambiguous) {
                const queried = try test_pipeline_query(allocator, &store, 2);
                try std.testing.expect(queried.state == .submitted);
            }
            try test_pipeline_redelivery(allocator, &intake);
        }
    }
}

const AcceptedRequest = struct {
    bodies: [3][1024]u8 = undefined,
    lengths: [3]usize = undefined,

    // Read every envelope before closing the socket without an acknowledgement.
    fn receive(self: *AcceptedRequest, listener: *std.Io.net.Server, io: std.Io) !void {
        const connection = try listener.accept(io);
        defer connection.close(io);
        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var reader = connection.reader(io, &input);
        var writer = connection.writer(io, &output);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        var buffer: [4096]u8 = undefined;
        const wire = try @import("seat_test_support").read_aws_test_body(
            &request,
            "AmazonSQS.SendMessageBatch",
            &buffer,
        );
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, wire, .{});
        defer parsed.deinit();
        const payload = parsed.value.object;
        try std.testing.expectEqualStrings(test_queue, payload.get("QueueUrl").?.string);
        const entries = payload.get("Entries").?.array.items;
        try std.testing.expectEqual(3, entries.len);
        for (entries, 0..) |entry, index| {
            const id = entry.object.get("Id").?.string;
            try std.testing.expectEqualStrings("012"[index..][0..1], id);
            const body = entry.object.get("MessageBody").?.string;
            try std.testing.expect(body.len <= self.bodies[index].len);
            @memcpy(self.bodies[index][0..body.len], body);
            self.lengths[index] = body.len;
        }
    }
};

test "runtime integration: authenticated pipeline replays a fully received request on disconnect" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const io = std.testing.io;
    const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    var accepted: AcceptedRequest = .{};
    var peer = try io.concurrent(AcceptedRequest.receive, .{ &accepted, &listener, io });
    defer peer.cancel(io) catch {};
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var env = std.process.Environ.Map.init(arena);
    defer env.deinit();
    try env.put("AWS_ACCESS_KEY_ID", "fixture");
    try env.put("AWS_SECRET_ACCESS_KEY", "fixture");
    try env.put("AWS_EC2_METADATA_DISABLED", "true");
    try env.put("AWS_CONFIG_FILE", "/dev/null");
    try env.put("AWS_SHARED_CREDENTIALS_FILE", "/dev/null");
    const endpoint = try std.fmt.allocPrint(arena, "http://{f}", .{listener.socket.address});
    try env.put("AWS_ENDPOINT_URL_SQS", endpoint);
    try env.put("COMPLETION_QUEUE_URL", test_queue);
    var resources: RuntimeResources = undefined;
    resources.config = try aws.Config.load(arena, io, &env, .{
        .region = "ca-central-1",
        .max_attempts = 1,
    });
    defer resources.config.deinit();
    try resources.completion_queue.init(std.testing.allocator, &resources.config, &env, "COMPLETION_QUEUE_URL");
    defer resources.completion_queue.deinit();

    var store: @import("operation_persistence").test_support.Store = .{};
    var intake: PipelineIntake = .{ .allocator = arena, .store = &store };
    try test_pipeline_submit(arena, &intake);
    var observer = logging.TestObserver.init(arena);
    var execution: FakeExecution = .{};
    const response = try handle_invocation_observed(
        arena,
        std.testing.allocator,
        try testEvent(arena, &intake.messages),
        ExecutionAdapter.init(&execution),
        CompletionPublisher.init(&resources, test_queue),
        test_batch_size,
        observer.logger(),
    );
    // The peer closes after reading the request. A pre-connect failure leaves it in accept.
    try peer.cancel(io);
    try expect_retry_suffix(arena, response, 0, 3);
    var requests: usize = 0;
    for (observer.records.items) |record| {
        if (record.sqs_batch) |summary| {
            requests += 1;
            try std.testing.expectEqual(3, summary.submitted);
            try std.testing.expectEqual(0, summary.accepted);
            try std.testing.expectEqualStrings("uncertain", record.outcome);
        }
    }
    try std.testing.expectEqual(1, requests);
    const completion = @import("tiger_beetle_completion_processor");
    for (&accepted.bodies, accepted.lengths, 1..) |*bytes, len, id| {
        const message = bytes[0..len];
        const output = try processor_message.decode(arena, message);
        try std.testing.expectEqual(id, output.operation_id);
        const ack = try completion.test_support.invoke(arena, message, &store);
        try expect_retry_suffix(arena, ack, 0, 0);
    }
    try test_pipeline_redelivery(arena, &intake);
}

test "escaped maximum Processor Message survives SQS request and maximum Lambda batch wrapping" {
    const sqs = @import("sqs");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const content_bytes = processor_message.body_size_max - 2;
    const text = try allocator.alloc(u8, content_bytes / 6 + content_bytes % 6);
    @memset(text[0 .. content_bytes / 6], 0);
    @memset(text[content_bytes / 6 ..], 'x');
    const compact = try processor_message.encode(allocator, &.{
        .operation_id = std.math.maxInt(u128),
        .internal_ulid = std.math.maxInt(u128),
        .tenant = &@as([64]u8, @splat('\x00')),
        .body = .{ .string = text },
        .context = .{ .string = &@as([2047]u8, @splat('\"')) },
        .processor_grants = .{ .string = &@as([255]u8, @splat('\"')) },
        .result_queue = &@as([2048]u8, @splat('\\')),
    });
    const message = try allocator.alloc(u8, processor_message.encoded_size_max);
    @memcpy(message[0..compact.len], compact);
    @memset(message[compact.len..], ' ');
    const request: sqs.SendMessageInput = .{
        .queue_url = "https://sqs.example.invalid/next",
        .message_body = message,
    };
    const request_json = try aws.json.jsonStringify(request, allocator);
    const request_value = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        request_json,
        .{},
    );
    try std.testing.expectEqualStrings(message, request_value.object.get("MessageBody").?.string);
    try std.testing.expect(request_json.len > message.len);
    try std.testing.expect(request_json.len < 1024 * 1024);
    const framed = @import("runtime_test_support").framed_batch_event;
    const messages = @as([test_batch_size][]const u8, @splat(message));
    const limit = 6 * 1024 * 1024;
    const single = try framed(allocator, messages[0..1]);
    try std.testing.expect(single.len < limit);
    const full = try framed(allocator, &messages);
    try std.testing.expect(full.len > limit);
    // Estimate from the average framed record, then prove both sides by serialization.
    const count = limit * messages.len / full.len;
    try std.testing.expect(count >= 10 and count < messages.len);
    const event = try framed(allocator, messages[0..count]);
    try std.testing.expect(event.len <= limit);
    try std.testing.expect((try framed(allocator, messages[0 .. count + 1])).len > limit);
    errdefer std.debug.print("single={d} full={d} count={d} event={d}\n", .{
        single.len, full.len, count, event.len,
    });
    const records = try sqs_queue.parse_event(allocator, event);
    try std.testing.expectEqual(count, records.len);
    for (records, 0..) |*record, index| {
        const expected_id = try std.fmt.allocPrint(allocator, "message-{d}", .{index});
        try std.testing.expectEqualStrings(expected_id, record.id);
        try std.testing.expectEqualStrings(message, record.body);
        const decoded = try processor_message.decode(allocator, record.body);
        try std.testing.expectEqualStrings(&@as([64]u8, @splat('\x00')), decoded.tenant);
        try std.testing.expectEqualStrings(&@as([2047]u8, @splat('\"')), decoded.context.string);
    }
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{
        .allocator = allocator,
        .fail_at = count - 2,
        .expected_route = &@as([2048]u8, @splat('\\')),
    };
    var invocation = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer invocation.deinit();
    var measured: std.testing.FailingAllocator = .init(invocation.allocator(), .{});
    const response = try handleInvocation(
        measured.allocator(),
        event,
        ExecutionAdapter.init(&execution),
        test_publisher(&publisher),
    );
    errdefer std.debug.print("escaped arena={d} requested={d} allocations={d}\n", .{
        invocation.queryCapacity(), measured.allocated_bytes, measured.allocations,
    });
    try std.testing.expect(invocation.queryCapacity() < 16 * 1024 * 1024);
    try std.testing.expectEqual(0, execution.trace_count);
    try std.testing.expectEqual(count - 1, publisher.send_count);
    try std.testing.expectEqual((count + 9) / 10, publisher.requests);
    try expect_retry_suffix(allocator, response, count - 2, count - 1);
}

test "executor summaries distinguish publication, native rejection, admission and mixed acknowledgements" {
    const rejection_status: u32 = 19;
    try std.testing.expectEqualStrings(
        "exists_with_different_ledger",
        tigerbeetle.create_account_status_name(rejection_status).?,
    );

    for ([_]bool{ false, true }) |fail_send| {
        var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer storage.deinit();
        const arena = storage.allocator();
        var observer = logging.TestObserver.init(arena);
        observer.fail = true;
        const bodies = [_][]const u8{
            "{\"create_accounts\":[{\"id\":\"1\",\"flags\":[],\"ledger\":1,\"code\":1}]}",
            "true",
            "{\"lookup_accounts\":[{\"id\":\"2\"}]}",
            "invalid envelope",
        };
        var messages: [bodies.len][]const u8 = undefined;
        for (bodies[0..3], 0..) |body, i| messages[i] = try test_body_message(arena, i + 1, body);
        messages[3] = bodies[3];
        var execution: FakeExecution = .{};
        execution.account_outcomes[0] = .{ .rejected = rejection_status };
        var metrics_observer: logging.metrics.TestObserver = .{ .arena = arena, .fail = true };
        var logger = observer.logger();
        logger.metrics = metrics_observer.sink();
        var publisher: FakePublisher = .{ .fail_at = if (fail_send) 1 else null };
        const response = try handle_invocation_observed(arena, std.testing.allocator, try testEvent(arena, &messages), ExecutionAdapter.init(&execution), test_publisher(&publisher), test_batch_size, logger);
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, response, .{});
        try std.testing.expectEqual(@as(usize, if (fail_send) 1 else 0), parsed.value.object.get("batchItemFailures").?.array.items.len);
        try std.testing.expectEqual(8, metrics_observer.records.items.len);
        try expect_batch_metric(metrics_observer.records.items[0], "SqsBatchMessages", 4, null);
        try expect_batch_metric(metrics_observer.records.items[1], "NativeBatchEvents", 1, .create_accounts);
        try expect_batch_metric(metrics_observer.records.items[2], "NativeBatchEvents", 1, .lookup_accounts);
        try std.testing.expect(metrics_observer.records.items[3].contains("NativeExecutionMs"));
        const expected_outcomes = if (fail_send)
            [_][]const u8{ "published", "retry", "published", "acknowledged_invalid" }
        else
            [_][]const u8{ "published", "published", "published", "acknowledged_invalid" };
        for (metrics_observer.records.items[4..], expected_outcomes) |metric, outcome| {
            try std.testing.expectEqualStrings(outcome, metric.get("Outcome").?.string);
            try std.testing.expectEqual(1, metric.get("Records").?.integer);
            try std.testing.expect(!metric.contains("NativeStageRetries"));
        }
        var summaries: usize = 0;
        var starts: usize = 0;
        var native_counts: usize = 0;
        for (observer.records.items) |record| {
            try std.testing.expect(record.result_type == null);
            try std.testing.expectEqualStrings("lambda-test", record.lambda_request_id.?);
            if (std.mem.eql(u8, record.outcome, "started")) {
                starts += 1;
                continue;
            }
            if (std.mem.eql(u8, record.outcome, "native_status")) {
                native_counts += 1;
                try std.testing.expectEqual(rejection_status, record.native_status_counts.?[0].code);
                continue;
            }
            summaries += 1;
            if (std.mem.eql(u8, record.sqs_message_id.?, "message-0")) try std.testing.expectEqualStrings("published", record.outcome);
            if (std.mem.eql(u8, record.sqs_message_id.?, "message-1")) {
                try std.testing.expectEqualStrings("invalid_body", record.diagnostic_code.?);
                try std.testing.expectEqualStrings(if (fail_send) "retry" else "published", record.outcome);
                if (fail_send) try std.testing.expectEqualStrings("EntryFailed", record.reason.?);
            }
            if (std.mem.eql(u8, record.sqs_message_id.?, "message-2")) {
                try std.testing.expectEqualStrings("published", record.outcome);
            }
            if (std.mem.eql(u8, record.sqs_message_id.?, "message-3")) try std.testing.expectEqualStrings("acknowledged_invalid", record.outcome);
        }
        try std.testing.expectEqual(@as(usize, 4), summaries);
        try std.testing.expectEqual(@as(usize, 2), starts);
        try std.testing.expectEqual(@as(usize, 1), native_counts);
    }
}

test "executor unfinished native work logs a correlated retry while diagnostics publish" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var observer = logging.TestObserver.init(arena);
    const native = try test_body_message(arena, 1, "{\"lookup_accounts\":[{\"id\":\"1\"}]}");
    const diagnostic = try test_body_message(arena, 2, "true");
    var execution: FakeExecution = .{ .lookup_error = error.NativeDisconnected };
    var publisher: FakePublisher = .{};
    const response = try handle_invocation_observed(arena, std.testing.allocator, try testEvent(arena, &.{ native, diagnostic }), ExecutionAdapter.init(&execution), test_publisher(&publisher), test_batch_size, observer.logger());
    try std.testing.expect(std.mem.indexOf(u8, response, "message-0") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "message-1") == null);
    try std.testing.expectEqual(@as(usize, 3), observer.records.items.len);
    try std.testing.expectEqualStrings("started", observer.records.items[0].outcome);
    try std.testing.expectEqualStrings("retry", observer.records.items[1].outcome);
    try std.testing.expectEqualStrings("native", observer.records.items[1].stage);
    try std.testing.expectEqualStrings("NativeDisconnected", observer.records.items[1].reason.?);
    try std.testing.expectEqualStrings("published", observer.records.items[2].outcome);
}

// Publication observations belong to the test, independently of invocation arenas.
test "runtime integration: malformed SQS invocation reports error and recovers" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const runtime = @import("runtime_test_support");
    var fixture: runtime.Fixture = .{};
    defer fixture.deinit();
    const allocator = fixture.allocator();
    const message = try test_body_message(allocator, 1,
        \\{"create_accounts":[{"id":"1","flags":[],"ledger":1,"code":1}]}
    );
    const event = try testEvent(allocator, &.{message});
    try fixture.init(&.{
        .{
            .request_id = "bad-sqs",
            .payload = "{",
            .invocation_id = "bad-attempt",
            .xray_trace = "bad-trace",
        },
        .{
            .request_id = "good-sqs",
            .payload = event,
            .invocation_id = "good-attempt",
            .xray_trace = "good-trace",
        },
    });
    var execution: FakeExecution = .{};
    var publisher: FakePublisher = .{ .allocator = allocator };
    installRuntimeAdapters(.{
        .execution = ExecutionAdapter.init(&execution),
        .publisher = test_publisher(&publisher),
        .batch_size = 10,
    });
    defer uninstallRuntimeAdapters();

    try fixture.run_handler(.{}, handler);
    try fixture.tester.expectPath(0, "/2018-06-01/runtime/invocation/bad-sqs/error");
    const failed = try fixture.tester.post(0);
    try std.testing.expectEqualStrings(
        "Handler.UnexpectedEndOfInput",
        failed.header("Lambda-Runtime-Function-Error-Type").?,
    );
    const failure = try std.json.parseFromSliceLeaky(std.json.Value, allocator, failed.body, .{});
    try std.testing.expectEqualStrings(
        "Handler.UnexpectedEndOfInput",
        failure.object.get("errorType").?.string,
    );
    try fixture.tester.expectPath(1, "/2018-06-01/runtime/invocation/good-sqs/response");
    try fixture.tester.expectBody(1, "{\"batchItemFailures\":[]}");
    try std.testing.expectEqual(@as(usize, 1), execution.account_count);
    try std.testing.expectEqual(@as(usize, 1), publisher.send_count);
    const completion = try processor_message.decode(allocator, publisher.messages[0]);
    try std.testing.expectEqual(@as(u128, 1), completion.operation_id);
    try std.testing.expectEqualStrings("tenant-a", completion.tenant);
    const accounts = completion.body.object.get("create_accounts").?.array.items;
    try std.testing.expectEqualStrings(
        "created",
        accounts[0].object.get("error_code").?.string,
    );
}

fn expect_retry_ids(arena: Allocator, response: []const u8, indexes: []const usize) !void {
    const parsed = try std.json.parseFromSliceLeaky(struct {
        batchItemFailures: []const struct { itemIdentifier: []const u8 },
    }, arena, response, .{});
    try std.testing.expectEqual(indexes.len, parsed.batchItemFailures.len);
    for (parsed.batchItemFailures, indexes) |failure, index| {
        const expected = try std.fmt.allocPrint(arena, "message-{d}", .{index});
        try std.testing.expectEqualStrings(expected, failure.itemIdentifier);
    }
}

fn expect_retry_suffix(
    arena: Allocator,
    response: []const u8,
    first: usize,
    count: usize,
) !void {
    const indexes = try arena.alloc(usize, count - first);
    for (indexes, first..) |*index, id| index.* = id;
    try expect_retry_ids(arena, response, indexes);
}

fn creation_test_body(allocator: Allocator, id: usize) ![]const u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"create_accounts\":[{{\"id\":\"{d}\"," ++
            "\"flags\":[],\"ledger\":1,\"code\":1}}]}}",
        .{id},
    );
}

fn seat_native_records(
    arena: Allocator,
    backend: *@import("seat_test_support").Backend,
    records: []@import("seat_test_support").SqsRecord,
) !void {
    const support = @import("seat_test_support");
    const submission = @import("seat_submission");
    for (records, 1..) |*record, id| {
        const input = try support.submission_message(arena, id,
            \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":2}
        );
        const response = try submission.handle_invocation(
            arena,
            try support.sqs_event(arena, "seat", input),
            &.{
                .events_table = "Events",
                .native_queue = "native",
                .account_lookup_queue = "lookup",
                .completion_queue = "seat-results",
                .batch_size = 10,
            },
            backend,
        );
        try expect_retry_suffix(arena, response, 0, 0);
        record.* = .{
            .messageId = try std.fmt.allocPrint(arena, "message-{d}", .{id - 1}),
            .body = backend.outputs[id - 1].body,
            .messageAttributes = .{ .seat_origin_sent_ms = .{
                .stringValue = if (id == 1) "1700000000000" else "1700000001000",
            } },
        };
    }
}

test "lost Seat reply replays identical holds and completion reads both durable winners" {
    const support = @import("seat_test_support");
    const completion = @import("seat_completion");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var backend: support.Backend = .{
        .allocator = arena,
        .event = try support.ready_event(arena),
        .batch_updates = .{},
    };
    var records: [2]support.SqsRecord = undefined;
    try seat_native_records(arena, &backend, &records);
    const event = try support.batch_event(arena, &records);
    var metrics: logging.metrics.TestObserver = .{ .arena = arena };
    var original: [2]u128 = undefined;
    var accepted_results: [2][]const u8 = undefined;
    for (0..2) |attempt| {
        var execution: FakeExecution = .{};
        if (attempt == 1) {
            @memset(execution.transfer_outcomes[0..2], .{ .rejected = tigerbeetle.transfer_exists });
        }
        var publisher: FakePublisher = .{
            .expected_route = "seat-results",
            .fail_at = if (attempt == 0) 0 else null,
            .ambiguous = true,
        };
        var adapter = test_publisher(&publisher);
        adapter.origin_timestamp_attribute = "seat_origin_sent_ms";
        const response = try handleInvocation(arena, event, ExecutionAdapter.init(&execution), adapter);
        try expect_retry_suffix(arena, response, attempt * 2, 2);
        try std.testing.expectEqual(1, publisher.requests);
        try std.testing.expectEqual(2, publisher.send_count);
        try std.testing.expectEqual(2, execution.transfer_count);
        for (&records, 0..) |*record, index| {
            const id = execution.transfers[index].id;
            if (attempt == 0) original[index] = id;
            try std.testing.expectEqual(original[index], id);
            try std.testing.expectEqual(support.test_internal_ulid + index + 1, id);
            const message = publisher.messages[index];
            const decoded = try processor_message.decode(arena, message);
            try std.testing.expectEqual(id, decoded.internal_ulid);
            try std.testing.expectEqual(index + 1, decoded.operation_id);
            record.body = message;
            const timestamp = publisher.timestamps[index];
            try std.testing.expectEqual(@as(i64, @intCast(1700000000000 + index * 1000)), timestamp);
            record.messageAttributes.seat_origin_sent_ms = .{
                .stringValue = try std.fmt.allocPrint(arena, "{d}", .{timestamp}),
            };
        }
        const outcome = try completion.handle_invocation(
            arena,
            try support.batch_event(arena, &records),
            &.{
                .batch_size = 10,
                .operations_table = "Operations",
                .now = 2,
                .logger = .{ .metrics = metrics.sink() },
            },
            &backend,
        );
        try expect_retry_suffix(arena, outcome, 0, 0);
        try std.testing.expectEqual(2, backend.effects.completed);
        for (backend.writes[0..2], original, 0..) |write, id, position| {
            if (attempt == 0) accepted_results[position] = write.result;
            try std.testing.expectEqualStrings(accepted_results[position], write.result);
            const saved = try operation.parseCompletionJSON(arena, write.result);
            const uuid = saved.success.object.get("reservation_id").?.string;
            try std.testing.expectEqual(id, try operation.uuidFromString(uuid));
        }
    }
    try std.testing.expectEqual(2, backend.effects.operation_reads);
    var timed: usize = 0;
    for (metrics.records.items) |metric| {
        const latency = metric.get("QueueToResultMs") orelse continue;
        const now = metric.get("_aws").?.object.get("Timestamp").?.integer;
        const sent_ms: i64 = if (timed == 0) 1700000000000 else 1700000001000;
        try std.testing.expectEqual(now - sent_ms, latency.integer);
        timed += 1;
    }
    try std.testing.expectEqual(2, timed);
}

test "a malformed first reply or an expired second flush stops publication" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var messages: [21][]const u8 = undefined;
    for (&messages, 1..) |*message, id| message.* = try test_body_message(arena, id, "true");
    for ([_]bool{ true, false }) |malformed| {
        var observer = logging.TestObserver.init(arena);
        var execution: FakeExecution = .{};
        var publisher: FakePublisher = .{ .malformed_request = if (malformed) 1 else null };
        var adapter = test_publisher(&publisher);
        const Clock = struct {
            fn now(context: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
                const fake: *const FakePublisher = @ptrCast(@alignCast(context.?));
                // The first full request consumes the remaining send budget.
                return .{ .nanoseconds = if (fake.requests == 0) 0 else std.time.ns_per_s };
            }
        };
        var vtable = std.testing.io.vtable.*;
        vtable.now = Clock.now;
        adapter.deadline = .{
            .io = .{ .userdata = &publisher, .vtable = &vtable },
            .timestamp_ms = 2000,
        };
        const response = try handle_invocation_observed(
            arena,
            std.testing.allocator,
            try testEvent(arena, &messages),
            ExecutionAdapter.init(&execution),
            adapter,
            test_batch_size,
            observer.logger(),
        );
        try expect_retry_suffix(arena, response, if (malformed) 0 else 10, messages.len);
        try std.testing.expectEqual(1, publisher.requests);
        try std.testing.expectEqual(10, publisher.send_count);
        try std.testing.expectEqual(messages.len, observer.records.items.len);
        for (observer.records.items, 0..) |record, index| {
            const expected: ?[]const u8 = if (index < 10)
                if (malformed) "UncertainPublication" else null
            else if (index < 20 and !malformed)
                "PublicationDeadline"
            else
                "BlockedByEarlierPublication";
            try std.testing.expectEqualStrings(if (expected == null) "published" else "retry", record.outcome);
            if (expected) |reason| try std.testing.expectEqualStrings(reason, record.reason.?);
        }
    }
}

test "mixed first request retries entries 3 and 8 and later sources in delivery order" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var messages: [test_batch_size + 1][]const u8 = undefined;
    for (&messages, 1..) |*message, id| message.* = try test_body_message(arena, id, "true");
    messages[test_batch_size] = "deferred before decoding";
    for ([_]usize{ 50, 51 }) |count| {
        var execution: FakeExecution = .{};
        var publisher: FakePublisher = .{ .fail_at = 2, .second_failure = 7 };
        const response = try handleInvocation(
            arena,
            try testEvent(arena, messages[0..count]),
            ExecutionAdapter.init(&execution),
            test_publisher(&publisher),
        );
        try std.testing.expectEqual(1, publisher.requests);
        try std.testing.expectEqual(8, publisher.send_count);
        for (publisher.messages[0..8], [_]u128{ 1, 2, 4, 5, 6, 7, 9, 10 }) |message, id| {
            const decoded = try processor_message.decode(arena, message);
            try std.testing.expectEqual(id, decoded.operation_id);
        }
        var indexes: [test_batch_size + 1]usize = undefined;
        indexes[0..2].* = .{ 2, 7 };
        for (indexes[2 .. count - 8], 10..) |*source, index| source.* = index;
        try expect_retry_ids(arena, response, indexes[0 .. count - 8]);
    }
}

test "a mixed fifth reply retries only source 48 and a malformed reply retries its ten" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var messages: [test_batch_size][]const u8 = undefined;
    for (&messages, 1..) |*message, id| message.* = try test_body_message(arena, id, "true");
    for ([_]bool{ false, true }) |malformed| {
        var execution: FakeExecution = .{};
        var publisher: FakePublisher = if (malformed)
            .{ .malformed_request = 5 }
        else
            .{ .fail_at = 47 };
        const response = try handleInvocation(
            arena,
            try testEvent(arena, &messages),
            ExecutionAdapter.init(&execution),
            test_publisher(&publisher),
        );
        if (malformed) {
            try expect_retry_suffix(arena, response, 40, 50);
        } else {
            try expect_retry_suffix(arena, response, 47, 48);
        }
        try std.testing.expectEqual(5, publisher.requests);
        try std.testing.expectEqual(@as(usize, if (malformed) 50 else 49), publisher.send_count);
    }
}

test "uncertain fifth request retries the suffix with the same operation and native IDs" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var messages: [test_batch_size][]const u8 = undefined;
    for (&messages, 1..) |*message, id| {
        message.* = try test_body_message(arena, id, try creation_test_body(arena, id));
    }
    const execution = try arena.create(FakeExecution);
    execution.* = .{};
    var publisher: FakePublisher = .{
        .allocator = arena,
        .fail_at = 47,
        .ambiguous = true,
    };
    const initial = try testEvent(arena, &messages);
    const response = try handleInvocation(
        arena,
        initial,
        ExecutionAdapter.init(execution),
        test_publisher(&publisher),
    );
    try std.testing.expectEqual(5, publisher.requests);
    try std.testing.expectEqual(50, publisher.send_count);
    try expect_retry_suffix(arena, response, 40, 50);
    // Re-deliver the actual SQS records, preserving their original identifiers.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, initial, .{});
    const records = parsed.object.get("Records").?.array.items;
    const suffix = try std.json.Stringify.valueAlloc(arena, .{ .Records = records[40..] }, .{});
    var replay: FakeExecution = .{};
    @memset(replay.account_outcomes[0..10], .{ .rejected = tigerbeetle.account_exists });
    var retry: FakePublisher = .{};
    var limited = test_publisher(&retry);
    limited.deadline = .{
        .io = std.testing.io,
        .timestamp_ms = @intCast(std.Io.Clock.real.now(std.testing.io).toMilliseconds() + 500),
    };
    const incomplete = try handleInvocation(arena, suffix, ExecutionAdapter.init(&replay), limited);
    try expect_retry_suffix(arena, incomplete, 40, 50);
    try std.testing.expectEqual(0, retry.send_count);
    try std.testing.expectEqual(10, replay.account_count);
    for (replay.accounts[0..10], execution.accounts[40..50]) |actual, original| {
        try std.testing.expectEqual(original.id, actual.id);
    }
    replay.account_count = 0;
    const complete = try handleInvocation(
        arena,
        suffix,
        ExecutionAdapter.init(&replay),
        test_publisher(&retry),
    );
    try std.testing.expectEqualStrings("{\"batchItemFailures\":[]}", complete);
    try std.testing.expectEqual(10, retry.send_count);
    const ambiguous = try processor_message.decode(arena, publisher.messages[47]);
    try std.testing.expectEqual(48, ambiguous.operation_id);
    for (retry.messages[0..10], 41..) |completion, id| {
        const decoded = try processor_message.decode(arena, completion);
        try std.testing.expectEqual(id, decoded.operation_id);
        const account = decoded.body.object.get("create_accounts").?.array.items[0];
        try std.testing.expectEqualStrings("exists", account.object.get("error_code").?.string);
    }
}

fn runtime_test_batch_size(fixture: *@import("runtime_test_support").Fixture, value: []const u8) !usize {
    const environment = &fixture.tester.env_map;
    try environment.put("TIGERBEETLE_CLUSTER_ID", "invalid");
    var resources: RuntimeResources = undefined;
    for ([_][]const u8{ "0", "bad" }) |invalid| {
        try environment.put("SQS_BATCH_SIZE", invalid);
        try std.testing.expectError(
            error.InvalidSQSBatchSize,
            resources.init(fixture.tester.processInit()),
        );
    }
    try environment.put("SQS_BATCH_SIZE", value);
    // Stop immediately after batch validation, before initializing external clients.
    try std.testing.expectError(
        error.TigerBeetleConfigurationFailure,
        resources.init(fixture.tester.processInit()),
    );
    return resources.batch_size;
}

test "runtime integration: executor returns unpublished and deferred SQS records for retry" {
    if (comptime !runtime_tests_enabled) return error.SkipZigTest;
    const runtime = @import("runtime_test_support");
    const Case = struct {
        size: []const u8,
        delivery: usize,
        fail_at: ?usize = null,
        lookup: bool = false,
        short_retry: bool = false,
    };
    for ([_]Case{
        .{ .size = "1", .delivery = 2 },
        .{ .size = "256", .delivery = 3 },
        .{ .size = "10", .delivery = 10, .lookup = true },
        .{ .size = "10", .delivery = 10, .fail_at = 1 },
        .{ .size = "10", .delivery = 11, .fail_at = 1 },
        .{ .size = "20", .delivery = 50 },
        .{ .size = "50", .delivery = 51 },
        .{ .size = "50", .delivery = 50, .fail_at = 47 },
        .{ .size = "50", .delivery = 51, .fail_at = 48 },
        .{ .size = "50", .delivery = 3, .short_retry = true },
    }) |case| {
        var fixture: runtime.Fixture = .{};
        defer fixture.deinit();
        const allocator = fixture.allocator();
        const delivery_count = case.delivery;
        var messages: [test_batch_size + 1][]const u8 = undefined;
        for (messages[0..delivery_count], 0..) |*message, index| {
            const id = index + 1;
            const body = if (case.lookup)
                try std.fmt.allocPrint(allocator, "{{\"lookup_accounts\":[{{\"id\":\"{d}\"}}]}}", .{id})
            else
                try creation_test_body(allocator, id);
            message.* = try test_body_message(allocator, id, body);
        }
        try fixture.init(&.{.{
            .request_id = "mixed-batch",
            .payload = try testEvent(allocator, messages[0..delivery_count]),
            .deadline_ms = if (case.short_retry) 1 else 0,
        }});
        var execution: FakeExecution = .{};
        const size = try runtime_test_batch_size(&fixture, case.size);
        var publisher: FakePublisher = .{ .allocator = allocator, .fail_at = case.fail_at };
        installRuntimeAdapters(.{
            .execution = ExecutionAdapter.init(&execution),
            .publisher = test_publisher(&publisher),
            .batch_size = size,
        });
        defer uninstallRuntimeAdapters();

        try fixture.run_handler(.{}, handler);
        try fixture.tester.expectPath(0, "/2018-06-01/runtime/invocation/mixed-batch/response");
        const response = try fixture.tester.post(0);
        const processed = @min(size, delivery_count);
        const published = if (case.short_retry) 0 else processed - @as(usize, @intFromBool(case.fail_at != null));
        var retries: [test_batch_size + 1]usize = undefined;
        var count: usize = 0;
        for (0..delivery_count) |index| {
            if (!case.short_retry and index < processed and case.fail_at != index) continue;
            retries[count] = index;
            count += 1;
        }
        try expect_retry_ids(allocator, response.body, retries[0..count]);
        if (case.lookup) {
            try std.testing.expectEqual(0, execution.account_count);
            for (execution.lookup_ids[0..processed], 1..) |actual, id| {
                try std.testing.expectEqual(id, actual);
            }
        } else {
            try std.testing.expectEqual(processed, execution.account_count);
            for (execution.accounts[0..processed], 1..) |account, id| {
                try std.testing.expectEqual(id, account.id);
            }
        }
        const calls = if (case.short_retry) 0 else (processed + 9) / 10;
        try std.testing.expectEqual(calls, publisher.requests);
        try std.testing.expectEqual(published, publisher.send_count);
        var next_id: usize = 1;
        for (publisher.messages[0..published]) |encoded| {
            if (case.fail_at == next_id - 1) next_id += 1;
            const completion = try processor_message.decode(allocator, encoded);
            try std.testing.expectEqual(next_id, completion.operation_id);
            next_id += 1;
        }
    }
}
