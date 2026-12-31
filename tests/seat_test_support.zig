//! Seat test effects and runtime observations outlive invocation arena resets.
const std = @import("std");
const dynamodb = @import("dynamodb");
const operation = @import("operation");
const operations = @import("operation_persistence");
const messages = @import("processor_message");
const seat = @import("seat_reservation");
const events = @import("seat_reservation_persistence");
const logging = @import("outcome_log");
const runtime = @import("runtime_test_support");
const Allocator = std.mem.Allocator;
const capacity = 32;
pub const sqs_event = runtime.sqs_event;
pub const RuntimeEvent = runtime.Tester.Event;
pub const Phase = enum { submission, completion };

// Only the SDK's boot clock advances. Socket I/O, signing and elapsed time stay real.
pub const IdleClock = struct {
    // The synchronous SDK runs on the test thread, one installation at a time.
    // Forwarding all other operations requires keeping the test I/O userdata intact.
    threadlocal var idle_ms: u64 = 0;

    pub fn install(vtable: *std.Io.VTable) std.Io {
        vtable.* = std.testing.io.vtable.*;
        vtable.now = now;
        idle_ms = 0;
        return .{ .vtable = vtable, .userdata = std.testing.io.userdata };
    }

    pub fn advance(ms: u64) void {
        idle_ms += ms;
    }

    fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        if (clock == .boot) {
            return .{ .nanoseconds = @as(i96, idle_ms) * std.time.ns_per_ms };
        }
        return std.testing.io.vtable.now(userdata, clock);
    }
};

pub const SqsRecord = struct {
    messageId: []const u8,
    body: []const u8,
    receiptHandle: []const u8 = "receipt",
    eventSource: []const u8 = "aws:sqs",
    eventSourceARN: []const u8 = "arn",
    awsRegion: []const u8 = "ca-central-1",
    attributes: struct {
        SentTimestamp: ?[]const u8 = null,
        ApproximateFirstReceiveTimestamp: ?[]const u8 = null,
    } = .{},
    messageAttributes: struct {
        seat_origin_sent_ms: ?struct {
            dataType: []const u8 = "String",
            stringValue: []const u8,
        } = null,
    } = .{},
};

pub fn batch_records(arena: Allocator, phase: Phase, records: []SqsRecord) !void {
    for (records, 0..) |*record, index| record.* = .{
        .messageId = try std.fmt.allocPrint(arena, "message-{d}", .{index}),
        .body = try message(arena, phase, index + 1),
    };
}

pub fn batch_event(arena: Allocator, records: []const SqsRecord) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, .{ .Records = records }, .{
        .emit_null_optional_fields = false,
    });
}

pub fn expect_failures(arena: Allocator, response: []const u8, expected: []const SqsRecord) !void {
    const parsed = try std.json.parseFromSliceLeaky(struct {
        batchItemFailures: []const struct { itemIdentifier: []const u8 },
    }, arena, response, .{});
    try std.testing.expectEqual(expected.len, parsed.batchItemFailures.len);
    for (parsed.batchItemFailures, expected) |failure, record| {
        try std.testing.expectEqualStrings(record.messageId, failure.itemIdentifier);
    }
}

fn message(arena: Allocator, phase: Phase, id: u128) ![]const u8 {
    return switch (phase) {
        .submission => submission_message(arena, id,
            \\{"command":"confirm_seats","event_id":"00000000-0000-0000-0000-000000000001",
            \\"reservation_id":"00000000-0000-0000-0000-00000000007b"}
        ),
        .completion => completion_message(arena, id),
    };
}

pub const EffectCounts = struct {
    event_reads: usize = 0,
    event_queries: usize = 0,
    operation_reads: usize = 0,
    generated: usize = 0,
    batch_requests: usize = 0,
    send_attempts: usize = 0,
    published: usize = 0,
    update_attempts: usize = 0,
    completed: usize = 0,
    report_attempts: usize = 0,
    reports: usize = 0,
    allocations: usize = 0,
    insertions: usize = 0,
    transaction_writes: usize = 0,
    transaction_reads: usize = 0,
};

pub const QueryPage = struct {
    items: []const seat.Event = &.{},
    start_id: ?u128 = null,
    next_id: ?u128 = null,
    err: ?anyerror = null,
};

pub const Backend = struct {
    allocator: Allocator,
    event: seat.Event,
    now_seconds: operation.UnixSeconds = 1,
    effects: EffectCounts = .{},
    outputs: [capacity]struct { queue: []const u8, body: []const u8 } = undefined,
    writes: [capacity]struct {
        id: []const u8,
        tenant: []const u8,
        result: []const u8,
        now: operation.UnixSeconds,
    } = undefined,
    diagnostics: [capacity][]const u8 = undefined,
    operation_item: ?[]const events.Attribute = null,
    operation_id: u128 = 1,
    event_read_key: ?seat.EventKey = null,
    query_tenant: []const u8 = "tenant-a",
    query_pages: []const QueryPage = &.{},
    read_error: ?anyerror = null,
    fail_next_send: ?anyerror = null,
    fail_next_update: ?anyerror = null,
    send_failures: u32 = 0,
    message_attempts: usize = 0,
    uncertain_batches: u32 = 0,
    malformed_batches: u32 = 0,
    batches_at_query: usize = 0,
    batches_at_last_read: usize = 0,
    batch_sizes: [capacity]usize = undefined,
    origins: [capacity]?i64 = undefined,
    batch_updates: ?struct {
        failures: u32 = 0,
        lost_responses: u32 = 0,
    } = null,
    transactions: ?struct {
        responses: []const dynamodb.types.ItemResponse,
        fail_next_write: ?anyerror = null,
        read_error: ?anyerror = null,
    } = null,

    pub fn expect_effects(self: *const Backend, expected: EffectCounts) !void {
        // Defaults check negative space: every unspecified effect must remain zero.
        try std.testing.expectEqualDeep(expected, self.effects);
    }

    pub fn get(
        self: *Backend,
        arena: Allocator,
        request: dynamodb.GetItemInput,
    ) !?[]const events.Attribute {
        try std.testing.expectEqual(true, request.consistent_read.?);
        if (std.mem.eql(u8, request.table_name, "Operations")) {
            const id_text = try attribute_text(request.key, "id");
            const id = if (self.batch_updates != null)
                try seat.canonical_uuid(id_text)
            else
                self.operation_id;
            const expected = try operations.read_request(arena, "Operations", id);
            try std.testing.expectEqualDeep(expected.key, request.key);
            self.effects.operation_reads += 1;
            if (self.read_error) |err| return err;
            if (self.batch_updates != null) {
                return try stored_operation_for(arena, id, self.saved_result(id_text));
            }
            return self.operation_item;
        }
        try std.testing.expectEqualStrings("Events", request.table_name);
        const key = self.event_read_key orelse seat.EventKey{
            .tenant = self.event.tenant,
            .event_id = self.event.event_id,
        };
        const expected = try events.read_request(arena, "Events", &key);
        try std.testing.expectEqualDeep(expected.key, request.key);
        self.batches_at_last_read = self.effects.batch_requests;
        self.effects.event_reads += 1;
        if (self.read_error) |err| return err;
        if (key.event_id != self.event.event_id) return null;
        if (!std.mem.eql(u8, key.tenant, self.event.tenant)) return null;
        return try events.encode_item(arena, &self.event);
    }

    pub fn now(self: *const Backend) operation.UnixSeconds {
        return self.now_seconds;
    }

    pub fn generate_account_id(self: *Backend) !u128 {
        std.debug.assert(self.effects.generated < capacity);
        self.effects.generated += 1;
        return 123 + self.effects.generated;
    }

    pub fn query(
        self: *Backend,
        arena: Allocator,
        request: dynamodb.QueryInput,
    ) !dynamodb.QueryOutput {
        try std.testing.expectEqualStrings("Events", request.table_name);
        try std.testing.expectEqualStrings("#tenant = :tenant", request.key_condition_expression.?);
        try std.testing.expectEqualStrings("tenant", request.expression_attribute_names.?[0].value);
        try std.testing.expectEqualStrings(self.query_tenant, request.expression_attribute_values.?[0].value.s.?);
        try std.testing.expect(request.consistent_read.? and request.scan_index_forward.?);
        try std.testing.expectEqual(seat.events_count_max, request.limit.?);
        self.batches_at_query = self.effects.batch_requests;
        const index = self.effects.event_queries;
        self.effects.event_queries += 1;
        const page = if (self.query_pages.len > 0) self.query_pages[index] else QueryPage{};
        if (page.start_id) |id| {
            const expected = try events.read_request(arena, "Events", &.{
                .tenant = self.query_tenant,
                .event_id = id,
            });
            try std.testing.expectEqualDeep(expected.key, request.exclusive_start_key.?);
        } else {
            try std.testing.expectEqual(null, request.exclusive_start_key);
        }
        if (page.err) |err| return err;
        const items = try arena.alloc([]const events.Attribute, page.items.len);
        for (items, page.items) |*item, *event| item.* = try events.encode_item(arena, event);
        const next_key = if (page.next_id) |id|
            (try events.read_request(arena, "Events", &.{
                .tenant = self.query_tenant,
                .event_id = id,
            })).key
        else
            null;
        return .{ .items = items, .last_evaluated_key = next_key };
    }

    pub fn send_batch(self: *Backend, batch: anytype, _: logging.Logger, result: anytype) void {
        defer batch.reset();
        const request = self.effects.batch_requests;
        std.debug.assert(request < self.batch_sizes.len);
        self.batch_sizes[request] = batch.count;
        self.effects.batch_requests += 1;
        const mask = @as(u32, 1) << @intCast(request);
        result.* = .{ .count = batch.count };
        var offset: usize = 0;
        for (batch.slots[0..batch.count], 0..) |slot, index| {
            const body = batch.bodies[offset..][0..slot.size];
            offset += slot.size;
            const entry = &result.entries[index];
            entry.* = .{ .source = slot.source };
            self.publish(batch.url[0..batch.url_len], body) catch |err| {
                if (err == error.OutOfMemory) result.uncertainty = .allocation;
                continue;
            };
            self.origins[self.effects.published - 1] = if (slot.timestamp_len > 0)
                std.fmt.parseInt(i64, slot.timestamp[0..slot.timestamp_len], 10) catch unreachable
            else
                null;
            entry.accepted = true;
            result.accepted += 1;
        }
        if (self.uncertain_batches & mask != 0) result.uncertainty = .transport;
        if (self.malformed_batches & mask != 0) result.uncertainty = .protocol;
        // Messages may have reached SQS even though the sender can confirm none.
        if (result.uncertainty != null) {
            result.accepted = 0;
            for (result.entries[0..result.count]) |*entry| entry.accepted = false;
        }
    }

    pub fn send(self: *Backend, _: Allocator, queue: []const u8, body: []const u8) !void {
        self.effects.send_attempts += 1;
        try self.publish(queue, body);
    }

    fn publish(self: *Backend, queue: []const u8, body: []const u8) !void {
        std.debug.assert(self.message_attempts < capacity);
        const attempt = @as(u32, 1) << @intCast(self.message_attempts);
        self.message_attempts += 1;
        if (self.send_failures & attempt != 0) return error.SendFailed;
        if (self.fail_next_send) |err| {
            self.fail_next_send = null;
            return err;
        }
        std.debug.assert(self.effects.published < self.outputs.len);
        self.outputs[self.effects.published] = .{
            .queue = try self.allocator.dupe(u8, queue),
            .body = try self.allocator.dupe(u8, body),
        };
        self.effects.published += 1;
    }

    pub fn update(self: *Backend, _: Allocator, request: dynamodb.types.Update) !void {
        std.debug.assert(self.effects.update_attempts < capacity);
        const attempt = @as(u32, 1) << @intCast(self.effects.update_attempts);
        self.effects.update_attempts += 1;
        try std.testing.expectEqualStrings("Operations", request.table_name);
        if (self.fail_next_update) |err| {
            self.fail_next_update = null;
            return err;
        }
        std.debug.assert(self.effects.completed < self.writes.len);
        const id = try attribute_text(request.key, "id");
        if (self.batch_updates) |script| {
            if (self.saved_result(id) != null) return error.ConditionalCheckFailed;
            if (script.failures & attempt != 0) return error.AWSFailure;
        }
        const values = request.expression_attribute_values.?;
        self.writes[self.effects.completed] = .{
            .id = try self.allocator.dupe(u8, id),
            .tenant = try self.allocator.dupe(u8, try attribute_text(values, ":tenant")),
            .result = try self.allocator.dupe(u8, try attribute_text(values, ":result")),
            .now = try std.fmt.parseInt(i64, try attribute_text(values, ":now"), 10),
        };
        self.effects.completed += 1;
        if (self.batch_updates) |script| {
            if (script.lost_responses & attempt != 0) return error.AWSFailure;
        }
    }

    fn saved_result(self: *const Backend, id: []const u8) ?[]const u8 {
        for (self.writes[0..self.effects.completed]) |write| {
            if (std.mem.eql(u8, write.id, id)) return write.result;
        }
        return null;
    }

    pub fn report(self: *Backend, diagnostic: []const u8) !void {
        std.debug.assert(self.effects.report_attempts < capacity);
        self.effects.report_attempts += 1;
        std.debug.assert(self.effects.reports < self.diagnostics.len);
        self.diagnostics[self.effects.reports] = try self.allocator.dupe(u8, diagnostic);
        self.effects.reports += 1;
    }

    pub fn allocate(self: *Backend, _: Allocator) !u32 {
        self.effects.allocations += 1;
        return error.UnexpectedEffect;
    }

    pub fn put(self: *Backend, _: Allocator, _: dynamodb.PutItemInput) !void {
        self.effects.insertions += 1;
        return error.UnexpectedEffect;
    }

    pub fn transact_write(self: *Backend, _: Allocator, _: dynamodb.TransactWriteItemsInput) !void {
        self.effects.transaction_writes += 1;
        const transaction = self.transactions orelse return error.UnexpectedEffect;
        if (transaction.fail_next_write) |err| {
            self.transactions.?.fail_next_write = null;
            return err;
        }
    }

    pub fn transact_get(
        self: *Backend,
        _: Allocator,
        _: dynamodb.TransactGetItemsInput,
    ) !dynamodb.TransactGetItemsOutput {
        self.effects.transaction_reads += 1;
        const transaction = self.transactions orelse return error.UnexpectedEffect;
        if (transaction.read_error) |err| return err;
        return .{ .responses = transaction.responses };
    }
};

fn attribute_text(attributes: []const events.Attribute, name: []const u8) ![]const u8 {
    for (attributes) |attribute| {
        if (std.mem.eql(u8, attribute.key, name)) {
            return switch (attribute.value) {
                .s, .n => |text| text orelse error.MissingTestValue,
                else => error.UnexpectedTestValue,
            };
        }
    }
    return error.MissingTestAttribute;
}

pub fn ready_event(arena: Allocator) !seat.Event {
    return seat.decode_event(arena,
        \\{"tenant":"tenant-a","event_id":"00000000-0000-0000-0000-000000000001",
        \\"ledger":1001,"timeout_seconds":30,"description":"Matinée","created_at":0,"sale_starts_at":0,"sale_ends_at":4500000000,"capacity_account_id":"1",
        \\"allocation_account_id":"2","state":"ready",
        \\"classes":{"a":{"total":10,"tb_account_id":"3"},"b":{"total":5,"tb_account_id":"4"}}}
    );
}

pub fn stored_operation(arena: Allocator, result_json: ?[]const u8) ![]const events.Attribute {
    return stored_operation_for(arena, 1, result_json);
}

fn stored_operation_for(arena: Allocator, id: u128, result_json: ?[]const u8) ![]const events.Attribute {
    const json = try std.json.Stringify.valueAlloc(arena, .{
        .id = try seat.uuid_text(arena, id),
        .name = "SeatReservation",
        .body = null,
    }, .{});
    var pending = try operation.parseInputJSON(arena, json, .{ .tenant = "tenant-a", .now = 1 });
    pending.internal_ulid = test_internal_ulid;
    const request = try operations.create_request(arena, "Operations", &pending);
    if (result_json == null) return request.item;
    const items = try arena.alloc(events.Attribute, request.item.len + 1);
    @memcpy(items[0..request.item.len], request.item);
    for (items[0..request.item.len]) |*attribute| {
        if (std.mem.eql(u8, attribute.key, "state")) attribute.value = .{ .s = "COMPLETED" };
    }
    items[request.item.len] = .{ .key = "result", .value = .{ .s = result_json.? } };
    return items;
}

pub const test_internal_ulid: u128 = 12345;

pub fn submission_message(arena: Allocator, id: u128, body: []const u8) ![]const u8 {
    return messages.encode(arena, &.{
        .operation_id = id,
        .internal_ulid = test_internal_ulid + id,
        .tenant = "tenant-a",
        .body = try seat.parse_value(arena, body, messages.body_size_max),
        .context = .null,
    });
}

pub fn completion_message(arena: Allocator, id: u128) ![]const u8 {
    const command: seat.Command = .{ .confirm_seats = .{ .event_id = 1, .reservation_id = 123 } };
    return messages.encode(arena, &.{
        .operation_id = id,
        .tenant = "tenant-a",
        .body = try seat.parse_value(arena,
            \\{"create_accounts":[],"create_transfers":[{"alias":"confirm","error_code":"created"}],
            \\"lookup_accounts":[]}
        , messages.body_size_max),
        .context = try seat.parse_value(
            arena,
            try seat.encode_context(arena, &command, 124),
            messages.context_size_max,
        ),
    });
}

pub const RuntimeFixture = struct {
    seen: runtime.Observations = .{},
    cache: events.ReadyCache,
    observer: logging.TestObserver,
    backend: Backend,
    tester: runtime.Tester = undefined,
    tester_initialized: bool = false,

    pub fn init(self: *RuntimeFixture) !void {
        self.* = .{ .cache = undefined, .observer = undefined, .backend = undefined };
        errdefer self.seen.deinit();
        const arena = self.seen.arena.allocator();
        self.backend = .{ .allocator = arena, .event = try ready_event(arena) };
        self.observer = .init(arena);
        try self.cache.init(std.testing.allocator, events.ReadyCache.budget_bytes_max);
    }

    pub fn deinit(self: *RuntimeFixture) void {
        if (self.tester_initialized) self.tester.deinit();
        self.cache.deinit();
        self.seen.deinit();
        self.* = undefined;
    }

    pub fn run(
        self: *RuntimeFixture,
        script: []const RuntimeEvent,
        comptime handler: anytype,
    ) !void {
        std.debug.assert(!self.tester_initialized);
        try self.tester.init(std.testing.allocator, script);
        self.tester_initialized = true;
        const before = std.Io.Clock.real.now(std.testing.io).toSeconds();
        runtime.run(&self.tester, &self.seen, .{}, handler);
        const after = std.Io.Clock.real.now(std.testing.io).toSeconds();
        try runtime.expect_protocol(&self.tester, &self.seen);
        var record_index: usize = 0;
        for (script) |event| {
            const start = record_index;
            for (self.observer.records.items[start..]) |record| {
                if (!std.mem.eql(u8, event.request_id, record.lambda_request_id.?)) break;
                record_index += 1;
            }
            try std.testing.expect(record_index > start);
        }
        try std.testing.expectEqual(self.observer.records.items.len, record_index);
        for (self.backend.writes[0..self.backend.effects.completed]) |write| {
            try std.testing.expect(write.now >= before);
            try std.testing.expect(write.now <= after);
        }
    }

    fn input(self: *RuntimeFixture, phase: Phase, id: u128) ![]const u8 {
        const arena = self.backend.allocator;
        return sqs_event(arena, "seat-message", try message(arena, phase, id));
    }

    pub fn warm_events(self: *RuntimeFixture, phase: Phase) ![3]RuntimeEvent {
        var script: [3]RuntimeEvent = undefined;
        const arena = self.backend.allocator;
        const deadline_ms: u64 = @intCast(std.Io.Clock.real.now(std.testing.io).toMilliseconds() + 15_000);
        for (&script, 0..) |*event, index| {
            event.* = .{
                .request_id = try std.fmt.allocPrint(arena, "seat-{s}-{d}", .{
                    @tagName(phase), index,
                }),
                .payload = try self.input(phase, index + 1),
                .invocation_id = if (index == 1) "" else try std.fmt.allocPrint(
                    arena,
                    "attempt-{d}",
                    .{index},
                ),
                .xray_trace = if (index == 2) "" else try std.fmt.allocPrint(
                    arena,
                    "trace-{d}",
                    .{index},
                ),
                .invoked_arn = try std.fmt.allocPrint(arena, "seat-function-{s}-{d}", .{
                    @tagName(phase), index,
                }),
                .deadline_ms = deadline_ms + index,
            };
        }
        return script;
    }

    pub fn retry_events(self: *RuntimeFixture, phase: Phase) ![2]RuntimeEvent {
        const payload = try self.input(phase, 1);
        return .{
            .{ .request_id = "seat-effect-failed", .payload = payload },
            .{ .request_id = "seat-effect-retry", .payload = payload },
        };
    }

    pub fn recovery_events(self: *RuntimeFixture, phase: Phase) ![2]RuntimeEvent {
        return .{
            .{ .request_id = "seat-bad", .payload = "{" },
            .{ .request_id = "seat-good", .payload = try self.input(phase, 1) },
        };
    }

    fn expect_path(self: *RuntimeFixture, index: usize, suffix: []const u8) !void {
        const path = try std.fmt.allocPrint(
            self.backend.allocator,
            "/2018-06-01/runtime/invocation/{s}/{s}",
            .{ self.tester.script[index].request_id, suffix },
        );
        try self.tester.expectPath(index, path);
    }

    pub fn expect_response(self: *RuntimeFixture, index: usize, body: []const u8) !void {
        try self.expect_path(index, "response");
        try self.tester.expectBody(index, body);
    }

    pub fn expect_batch_failures(
        self: *RuntimeFixture,
        index: usize,
        failures: []const SqsRecord,
    ) !void {
        try self.expect_path(index, "response");
        const post = try self.tester.post(index);
        try expect_failures(self.backend.allocator, post.body, failures);
    }

    pub fn expect_warm(self: *RuntimeFixture) !void {
        try std.testing.expectEqual(@as(usize, 1), self.cache.count);
        for (0..3) |index| try self.expect_response(index, "{\"batchItemFailures\":[]}");
    }

    pub fn expect_retry(self: *RuntimeFixture, outcome: []const u8) !void {
        try self.expect_response(
            0,
            "{\"batchItemFailures\":[{\"itemIdentifier\":\"seat-message\"}]}",
        );
        try self.expect_response(1, "{\"batchItemFailures\":[]}");
        try std.testing.expectEqualStrings("retry", self.observer.records.items[0].outcome);
        try std.testing.expectEqualStrings(outcome, self.observer.records.items[1].outcome);
    }

    pub fn expect_recovery(self: *RuntimeFixture) !void {
        try self.expect_path(0, "error");
        const failure = try self.tester.post(0);
        const error_type = "Handler.UnexpectedEndOfInput";
        try std.testing.expectEqualStrings(
            error_type,
            failure.header("Lambda-Runtime-Function-Error-Type").?,
        );
        const report = try std.json.parseFromSliceLeaky(
            std.json.Value,
            self.backend.allocator,
            failure.body,
            .{},
        );
        try std.testing.expectEqualStrings(error_type, report.object.get("errorType").?.string);
        try self.expect_response(1, "{\"batchItemFailures\":[]}");
    }
};

pub fn read_aws_test_body(
    request: *std.http.Server.Request,
    expected_target: []const u8,
    buffer: *[4096]u8,
) ![]const u8 {
    try std.testing.expectEqual(.POST, request.head.method);
    try std.testing.expectEqualStrings("/", request.head.target);
    var headers = request.iterateHeaders();
    var target: ?[]const u8 = null;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "x-amz-target")) target = header.value;
    }
    try std.testing.expectEqualStrings(expected_target, target orelse return error.MissingTarget);
    const length = request.head.content_length orelse return error.MissingRequestBody;
    if (length > buffer.len) return error.OversizedRequestBody;
    const reader = try request.readerExpectContinue(buffer);
    return reader.take(@intCast(length));
}
