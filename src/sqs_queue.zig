const std = @import("std");
const lambda = @import("aws-lambda");
const aws = @import("aws");
const sqs = @import("sqs");
const logging = @import("outcome_log");

const Allocator = std.mem.Allocator;

pub const environment_variable_name_size_max = 256;
pub const queue_url_size_max = 2048;
// Bound per-invocation processing and match the supported sizes in template.yaml.
pub const batch_size_max = 20;
const message_size_max = 1024 * 1024;
const receipt_handle_size_max = 64 * 1024;
const attribute_count_max = 64;
const attribute_name_size_max = 256;
const attribute_value_size_max = 256 * 1024;
const receive_message_count_max: i32 = 1;
const receive_wait_time_seconds: i32 = 20;
const attribute_names_all = [_]sqs.types.QueueAttributeName{.all};

comptime {
    std.debug.assert(environment_variable_name_size_max < queue_url_size_max);
    std.debug.assert(queue_url_size_max < message_size_max);
    std.debug.assert(receipt_handle_size_max < message_size_max);
    std.debug.assert(attribute_count_max > 1);
    std.debug.assert(receive_message_count_max == 1);
    std.debug.assert(receive_wait_time_seconds > 0);
    std.debug.assert(receive_wait_time_seconds <= 20);
    std.debug.assert(attribute_names_all.len == 1);
}

pub const Message = struct {
    body: []const u8,
    receipt_handle: []const u8,
};

pub const Attribute = struct {
    key: []const u8,
    value: []const u8,
};

/// Check every ID before effects, including those needed only for deferred retries.
/// Records borrow the input and invocation arena.
pub fn parse_event(arena: Allocator, input: []const u8) ![]const lambda.sqs.Message {
    const event = try lambda.sqs.parseEvent(arena, input);
    std.debug.assert(event.records.len > 0);
    for (event.records) |*record| {
        std.debug.assert(record.id.len > 0);
    }
    return event.records;
}

/// The runtime uses zero for absent SQS timestamps.
pub fn set_log_metadata(trace: *logging.Context, record: *const lambda.sqs.Message) void {
    trace.record.sqs_message_id = record.id;
    trace.record.sqs_sent_ms = if (record.sent_ms > 0) record.sent_ms else null;
    trace.record.sqs_first_received_ms = if (record.first_received_ms > 0)
        record.first_received_ms
    else
        null;
}

/// Number attributes also use the string union variant. Only String carries timing.
pub fn string_attribute(record: *const lambda.sqs.Message, key: []const u8) ?[]const u8 {
    for (record.attributes) |*attribute| {
        if (!std.mem.eql(u8, attribute.name, key)) continue;
        const base = std.mem.sliceTo(attribute.data_type, '.');
        if (!std.mem.eql(u8, base, "String")) return null;
        return switch (attribute.value) {
            .string => |value| value,
            .binary => null,
        };
    }
    return null;
}

/// Owns the reusable SQS client used to send to validated queue URLs.
pub const Sender = struct {
    client: sqs.Client,

    const Self = @This();

    pub fn init(target: *Self, allocator: Allocator, aws_config: *aws.Config) void {
        target.* = .{ .client = sqs.Client.init(allocator, aws_config) };
        std.debug.assert(target.client.config == aws_config);
    }

    pub fn deinit(self: *Self) void {
        self.client.deinit();
        self.* = undefined;
    }

    pub fn send(
        self: *Self,
        arena: Allocator,
        queue_url: []const u8,
        body: []const u8,
    ) !void {
        return self.send_observed(arena, queue_url, body, null);
    }

    pub fn send_observed(
        self: *Self,
        arena: Allocator,
        queue_url: []const u8,
        body: []const u8,
        trace: ?*const logging.Context,
    ) !void {
        return self.send_observed_with_attribute(arena, queue_url, body, null, trace);
    }

    /// Optional transport metadata is omitted when it cannot fit alongside a valid body.
    pub fn send_observed_with_attribute(
        self: *Self,
        arena: Allocator,
        queue_url: []const u8,
        body: []const u8,
        attribute: ?Attribute,
        trace: ?*const logging.Context,
    ) !void {
        var request = try send_request(queue_url, body);
        var storage: [1]aws.map.MapEntry(sqs.types.MessageAttributeValue) = undefined;
        request.message_attributes = message_attributes(body.len, attribute, &storage);
        var call: logging.AwsCall = .{ .trace = trace, .service_operation = "SQS.SendMessage" };
        var client = sqs.Client.initWithOptions(
            self.client.allocator,
            self.client.config,
            call.options(&self.client.options),
        );
        defer client.deinit();

        var diagnostic: sqs.ServiceError = undefined;
        _ = client.sendMessage(arena, request, .{ .diagnostic = &diagnostic }) catch |err| {
            call.report_error(err, &diagnostic);
            if (err == error.ServiceError) diagnostic.deinit();
            return map_aws_error(err);
        };
    }
};

fn message_attributes(
    body_size: usize,
    attribute: ?Attribute,
    storage: *[1]aws.map.MapEntry(sqs.types.MessageAttributeValue),
) ?[]const aws.map.MapEntry(sqs.types.MessageAttributeValue) {
    const value = attribute orelse return null;
    const data_type = "String";
    std.debug.assert(body_size <= message_size_max);
    if (value.key.len == 0 or value.key.len > attribute_name_size_max) return null;
    if (value.value.len == 0 or value.value.len > message_size_max) return null;
    const attribute_size = value.key.len + value.value.len + data_type.len;
    if (attribute_size > message_size_max - body_size) return null;
    storage[0] = .{
        .key = value.key,
        .value = .{ .data_type = data_type, .string_value = value.value },
    };
    return storage;
}

/// Owns SQS configuration and operations for one fixed queue.
pub const Queue = struct {
    sender: Sender,
    queue_url: []const u8,

    const Self = @This();

    pub fn init(
        target: *Self,
        allocator: Allocator,
        aws_config: *aws.Config,
        environment: *const std.process.Environ.Map,
        queue_url_environment_variable: []const u8,
    ) !void {
        const queue_url = configured_queue_url(
            environment,
            queue_url_environment_variable,
        ) catch {
            return error.InvalidConfiguration;
        };
        target.* = .{
            .sender = undefined,
            .queue_url = queue_url,
        };
        Sender.init(&target.sender, allocator, aws_config);
        std.debug.assert(target.sender.client.config == aws_config);
        std.debug.assert(target.queue_url.len > 0);
        std.debug.assert(target.queue_url.len <= queue_url_size_max);
    }

    pub fn deinit(self: *Self) void {
        self.sender.deinit();
        self.* = undefined;
    }

    pub fn send(self: *Self, arena: Allocator, body: []const u8) !void {
        return self.sender.send(arena, self.queue_url, body);
    }

    /// Returns at most one message after polling for up to 20 seconds.
    pub fn receive(self: *Self, arena: Allocator) !?Message {
        const request = receive_request(self.queue_url);
        const output = self.sender.client.receiveMessage(arena, request, .{}) catch |err| {
            return map_aws_error(err);
        };
        return decode_receive_output(output);
    }

    pub fn delete(self: *Self, arena: Allocator, receipt_handle: []const u8) !void {
        const request = try delete_request(self.queue_url, receipt_handle);
        _ = self.sender.client.deleteMessage(arena, request, .{}) catch |err| {
            return map_aws_error(err);
        };
    }

    /// Returns every queue attribute, including attributes added by future SDK versions.
    pub fn get_attributes(self: *Self, arena: Allocator) ![]const Attribute {
        const request = get_attributes_request(self.queue_url);
        const output = self.sender.client.getQueueAttributes(arena, request, .{}) catch |err| {
            return map_aws_error(err);
        };
        return decode_attributes_output(arena, output);
    }
};

fn send_request(queue_url: []const u8, body: []const u8) !sqs.SendMessageInput {
    try validate_queue_url(queue_url);
    try validate_message_body(body);
    return .{
        .message_body = body,
        .queue_url = queue_url,
    };
}

fn receive_request(queue_url: []const u8) sqs.ReceiveMessageInput {
    return .{
        .max_number_of_messages = receive_message_count_max,
        .queue_url = queue_url,
        .wait_time_seconds = receive_wait_time_seconds,
    };
}

fn decode_receive_output(output: sqs.ReceiveMessageOutput) !?Message {
    const messages = output.messages orelse return null;
    if (messages.len == 0) return null;
    if (messages.len != 1) return error.InvalidServiceResponse;
    return @as(?Message, try decode_message(messages[0]));
}

fn delete_request(queue_url: []const u8, receipt_handle: []const u8) !sqs.DeleteMessageInput {
    try validate_receipt_handle(receipt_handle);
    return .{
        .queue_url = queue_url,
        .receipt_handle = receipt_handle,
    };
}

fn get_attributes_request(queue_url: []const u8) sqs.GetQueueAttributesInput {
    return .{
        .attribute_names = &attribute_names_all,
        .queue_url = queue_url,
    };
}

fn decode_attributes_output(
    arena: Allocator,
    output: sqs.GetQueueAttributesOutput,
) ![]const Attribute {
    const sdk_attributes = output.attributes orelse return &.{};
    try validate_attributes(sdk_attributes);
    if (sdk_attributes.len == 0) return &.{};

    const attributes = try arena.alloc(Attribute, sdk_attributes.len);
    for (sdk_attributes, attributes) |source, *target| {
        target.* = .{ .key = source.key, .value = source.value };
    }
    std.debug.assert(attributes.len == sdk_attributes.len);
    return attributes;
}

fn decode_message(source: sqs.types.Message) !Message {
    const body = source.body orelse return error.InvalidServiceResponse;
    const receipt_handle = source.receipt_handle orelse {
        return error.InvalidServiceResponse;
    };
    validate_message_body(body) catch return error.InvalidServiceResponse;
    validate_receipt_handle(receipt_handle) catch return error.InvalidServiceResponse;
    return .{ .body = body, .receipt_handle = receipt_handle };
}

fn validate_message_body(body: []const u8) !void {
    if (body.len == 0) return error.InvalidMessage;
    if (body.len > message_size_max) return error.InvalidMessage;
    std.debug.assert(body.len > 0);
    std.debug.assert(body.len <= message_size_max);
}

fn validate_receipt_handle(receipt_handle: []const u8) !void {
    if (receipt_handle.len == 0) return error.InvalidReceiptHandle;
    if (receipt_handle.len > receipt_handle_size_max) return error.InvalidReceiptHandle;
    std.debug.assert(receipt_handle.len > 0);
    std.debug.assert(receipt_handle.len <= receipt_handle_size_max);
}

fn validate_attributes(attributes: []const aws.map.StringMapEntry) !void {
    if (attributes.len > attribute_count_max) return error.InvalidServiceResponse;
    for (attributes) |attribute| {
        if (attribute.key.len == 0) return error.InvalidServiceResponse;
        if (attribute.key.len > attribute_name_size_max) return error.InvalidServiceResponse;
        if (attribute.value.len > attribute_value_size_max) {
            return error.InvalidServiceResponse;
        }
        if (!std.unicode.utf8ValidateSlice(attribute.key)) return error.InvalidServiceResponse;
        if (!std.unicode.utf8ValidateSlice(attribute.value)) return error.InvalidServiceResponse;
    }
    std.debug.assert(attributes.len <= attribute_count_max);
}

/// Reuse direct AWS connections across warm invocations until a minute of inactivity.
pub fn processor_aws_options(max_attempts: ?u32) aws.config.LoadOptions {
    return .{
        .max_connection_idle_ms = 60_000,
        .max_attempts = max_attempts,
    };
}

test "both processor retry policies retire direct connections after one idle minute" {
    for ([_]?u32{ 1, null }) |attempts| {
        const options = processor_aws_options(attempts);
        try std.testing.expectEqual(@as(?u64, 60_000), options.max_connection_idle_ms);
        try std.testing.expectEqual(attempts, options.max_attempts);
    }
}

pub fn configured_batch_size(
    environment: *const std.process.Environ.Map,
) error{ MissingSQSBatchSize, InvalidSQSBatchSize }!u8 {
    const value = environment.get("SQS_BATCH_SIZE") orelse return error.MissingSQSBatchSize;
    if (value.len == 0 or value.len > 3) return error.InvalidSQSBatchSize;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidSQSBatchSize;
    }
    const batch_size = std.fmt.parseInt(u8, value, 10) catch return error.InvalidSQSBatchSize;
    if (batch_size == 0 or batch_size > batch_size_max) return error.InvalidSQSBatchSize;
    return batch_size;
}

pub fn configured_queue_url(
    environment: *const std.process.Environ.Map,
    queue_url_environment_variable: []const u8,
) ![]const u8 {
    try validate_environment_variable_name(queue_url_environment_variable);
    const queue_url = environment.get(queue_url_environment_variable) orelse {
        return error.InvalidConfiguration;
    };
    validate_queue_url(queue_url) catch return error.InvalidConfiguration;
    return queue_url;
}

fn validate_queue_url(queue_url: []const u8) !void {
    if (queue_url.len == 0) return error.InvalidQueueURL;
    if (queue_url.len > queue_url_size_max) return error.InvalidQueueURL;
    std.debug.assert(queue_url.len > 0);
    std.debug.assert(queue_url.len <= queue_url_size_max);
}

fn validate_environment_variable_name(name: []const u8) !void {
    if (name.len == 0) return error.InvalidConfiguration;
    if (name.len > environment_variable_name_size_max) return error.InvalidConfiguration;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidConfiguration;
    if (std.mem.indexOfScalar(u8, name, '=') != null) return error.InvalidConfiguration;
    std.debug.assert(name.len > 0);
    std.debug.assert(name.len <= environment_variable_name_size_max);
    std.debug.assert(std.mem.indexOfScalar(u8, name, 0) == null);
    std.debug.assert(std.mem.indexOfScalar(u8, name, '=') == null);
}

fn map_aws_error(err: anyerror) error{ OutOfMemory, AWSFailure } {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return error.AWSFailure;
}

const test_queue_url = "https://sqs.example.invalid/tigerbeetle";
const test_completion_queue_url = "https://sqs.example.invalid/completions";
const tigerbeetle_queue_url_environment_variable = "TigerBeetleQueue";
const completion_queue_url_environment_variable = "COMPLETION_QUEUE_URL";

test "SQS delivery accepts missing transport metadata and defaults a missing body" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const records = try parse_event(storage.allocator(),
        \\{"Records":[{"messageId":"first","body":"work"},{"messageId":"second"}]}
    );
    try std.testing.expectEqual(2, records.len);
    try std.testing.expectEqualStrings("work", records[0].body);
    try std.testing.expectEqualStrings("", records[1].body);
    try std.testing.expectEqual(0, records[1].sent_ms);
}

test "SQS timing reads typed system time and only string message attributes" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const records = try parse_event(storage.allocator(),
        \\{"Records":[{"messageId":"id","attributes":{"SentTimestamp":"1234"},
        \\"messageAttributes":{
        \\"origin":{"dataType":"String.ms","stringValue":"123","binaryValue":null},
        \\"count":{"dataType":"Number","stringValue":"456","stringListValues":[]},
        \\"data":{"dataType":"Binary","binaryValue":"YQ==","binaryListValues":[]},
        \\"unknown":{"dataType":"Unknown","stringValue":"789"},
        \\"mixed":{"dataType":"String","binaryValue":"YQ=="}
        \\}}]}
    );
    const record = &records[0];
    try std.testing.expectEqual(1234, record.sent_ms);
    try std.testing.expectEqualStrings("123", string_attribute(record, "origin").?);
    for ([_][]const u8{ "count", "data", "unknown", "mixed", "absent" }) |key| {
        try std.testing.expectEqual(null, string_attribute(record, key));
    }
}

test "sender initialization does not require a fixed queue URL" {
    var config: aws.Config = undefined;
    var sender: Sender = undefined;
    Sender.init(&sender, std.testing.allocator, &config);
    defer sender.deinit();

    try std.testing.expect(sender.client.config == &config);
}

test "traced sends report every failed attempt once and preserve warm request options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var observer = logging.TestObserver.init(arena.allocator());
    const trace = logging.Context.init(observer.logger(), "intake");
    const base: aws.http.RequestOptions = .{ .max_attempts = 2, .keep_alive = false };
    var call: logging.AwsCall = .{ .trace = &trace, .service_operation = "SQS.SendMessage" };
    const options = call.options(&base);
    try std.testing.expectEqual(base.max_attempts, options.max_attempts);
    try std.testing.expectEqual(base.keep_alive, options.keep_alive);
    const hook = options.transport_failure_observer.?;
    const id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa".*;
    hook.on_failure(hook.user_data, .{
        .invocation_id = id,
        .phase = .connect,
        .sdk_error = error.ConnectionFailed,
        .cause = error.ConnectionRefused,
    });
    hook.on_failure(hook.user_data, .{
        .invocation_id = id,
        .phase = .receive_headers,
        .sdk_error = error.RequestFailed,
        .cause = error.ConnectionResetByPeer,
        .attempt = 2,
    });
    hook.on_outcome.?(hook.user_data, .{
        .invocation_id = id,
        .attempts = 2,
        .transport_failures = 2,
        .sdk_error = error.RequestFailed,
    });
    var diagnostic: sqs.ServiceError = undefined;
    call.report_error(error.RequestFailed, &diagnostic);
    const records = observer.records.items;
    try std.testing.expectEqual(3, records.len);
    try std.testing.expectEqualStrings("connect", records[0].transport_phase.?);
    try std.testing.expectEqualStrings("receive_headers", records[1].transport_phase.?);
    for (records[0..2], 1..) |record, attempt| {
        try std.testing.expectEqualStrings(&id, record.sdk_invocation_id.?);
        try std.testing.expectEqual(attempt, record.transport_attempt.?);
        try std.testing.expectEqual(null, record.transport_connection_reused);
        try std.testing.expectEqual(null, record.service_http_status);
        try std.testing.expectEqual(null, record.service_request_id);
    }

    try std.testing.expectEqualStrings(&id, records[2].sdk_invocation_id.?);
    try std.testing.expectEqualStrings("transport_error", records[2].transport_result.?);
    try std.testing.expectEqual(2, records[2].transport_attempts.?);
    try std.testing.expectEqual(2, records[2].transport_failures.?);

    var untraced: logging.AwsCall = .{ .trace = null, .service_operation = "SQS.SendMessage" };
    try std.testing.expectEqual(null, untraced.options(&base).transport_failure_observer);
}

test "batch size is a required bounded decimal environment setting" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try std.testing.expectError(error.MissingSQSBatchSize, configured_batch_size(&environment));
    for ([_][]const u8{ "", "0", " 2", "+2", "1_0", "1.5", "256", "21" }) |invalid| {
        try environment.put("SQS_BATCH_SIZE", invalid);
        try std.testing.expectError(error.InvalidSQSBatchSize, configured_batch_size(&environment));
    }
    for ([_]u8{ 1, 10, 11, 20 }) |size| {
        var buffer: [3]u8 = undefined;
        try environment.put("SQS_BATCH_SIZE", try std.fmt.bufPrint(&buffer, "{d}", .{size}));
        try std.testing.expectEqual(size, try configured_batch_size(&environment));
    }
}

test "initialization requires a nonempty bounded URL for either requested setting" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    var config: aws.Config = undefined;
    var queue: Queue = undefined;

    const settings = [_][]const u8{
        tigerbeetle_queue_url_environment_variable,
        completion_queue_url_environment_variable,
    };
    for (settings) |setting| {
        try std.testing.expectError(
            error.InvalidConfiguration,
            Queue.init(&queue, std.testing.allocator, &config, &environment, setting),
        );
        const invalid_urls = [_][]const u8{
            "",
            &@as([queue_url_size_max + 1]u8, @splat('a')),
        };
        for (invalid_urls) |queue_url| {
            try environment.put(setting, queue_url);
            try std.testing.expectError(
                error.InvalidConfiguration,
                Queue.init(&queue, std.testing.allocator, &config, &environment, setting),
            );
        }
        _ = environment.swapRemove(setting);
    }
}

test "initialization supports TigerBeetle and completion queue URL settings" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put(tigerbeetle_queue_url_environment_variable, test_queue_url);
    try environment.put(completion_queue_url_environment_variable, test_completion_queue_url);
    var config: aws.Config = undefined;
    const settings = [_]struct { name: []const u8, queue_url: []const u8 }{
        .{ .name = tigerbeetle_queue_url_environment_variable, .queue_url = test_queue_url },
        .{
            .name = completion_queue_url_environment_variable,
            .queue_url = test_completion_queue_url,
        },
    };
    for (settings) |setting| {
        var queue: Queue = undefined;
        try Queue.init(
            &queue,
            std.testing.allocator,
            &config,
            &environment,
            setting.name,
        );
        defer queue.deinit();

        try std.testing.expect(queue.sender.client.config == &config);
        try std.testing.expectEqualStrings(setting.queue_url, queue.queue_url);
    }
}

test "initialization rejects invalid environment variable names" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    var config: aws.Config = undefined;
    var queue: Queue = undefined;
    const invalid_names = [_][]const u8{
        "",
        &@as([environment_variable_name_size_max + 1]u8, @splat('a')),
        "QUEUE=URL",
        "QUEUE\x00URL",
    };
    for (invalid_names) |name| {
        try std.testing.expectError(
            error.InvalidConfiguration,
            Queue.init(&queue, std.testing.allocator, &config, &environment, name),
        );
    }
}

test "requests use the configured URL and fixed queue contracts" {
    const send = try send_request(test_queue_url, "queued-operation");
    const receive = receive_request(test_queue_url);
    const delete = try delete_request(test_queue_url, "receipt");
    const attributes = get_attributes_request(test_queue_url);

    try std.testing.expectEqualStrings(test_queue_url, send.queue_url);
    try std.testing.expectEqualStrings("queued-operation", send.message_body);
    try std.testing.expectEqualStrings(test_queue_url, receive.queue_url);
    try std.testing.expectEqual(receive_message_count_max, receive.max_number_of_messages.?);
    try std.testing.expectEqual(receive_wait_time_seconds, receive.wait_time_seconds.?);
    try std.testing.expectEqualStrings(test_queue_url, delete.queue_url);
    try std.testing.expectEqualStrings("receipt", delete.receipt_handle);
    try std.testing.expectEqualStrings(test_queue_url, attributes.queue_url);
    try std.testing.expectEqual(@as(usize, 1), attributes.attribute_names.?.len);
    try std.testing.expectEqual(sqs.types.QueueAttributeName.all, attributes.attribute_names.?[0]);
}

test "optional string metadata is included only when it fits the SQS request" {
    const sample: Attribute = .{ .key = "timestamp", .value = "9223372036854775807" };
    var storage: [1]aws.map.MapEntry(sqs.types.MessageAttributeValue) = undefined;
    const length = message_size_max - sample.key.len - sample.value.len - "String".len;
    try std.testing.expectEqual(null, message_attributes(length, null, &storage));
    try std.testing.expectEqual(null, message_attributes(length + 1, sample, &storage));
    const attribute = message_attributes(length, sample, &storage).?[0];
    try std.testing.expectEqualStrings(sample.key, attribute.key);
    try std.testing.expectEqualStrings("String", attribute.value.data_type);
    try std.testing.expectEqualStrings(sample.value, attribute.value.string_value.?);
}

test "send and delete requests reject empty and oversized values" {
    try std.testing.expectError(
        error.InvalidQueueURL,
        send_request("", "queued-operation"),
    );
    try std.testing.expectError(
        error.InvalidQueueURL,
        send_request(&@as([queue_url_size_max + 1]u8, @splat('a')), "queued-operation"),
    );
    try std.testing.expectError(
        error.InvalidMessage,
        send_request(test_queue_url, ""),
    );
    const oversized_message = try std.testing.allocator.alloc(u8, message_size_max + 1);
    defer std.testing.allocator.free(oversized_message);
    try std.testing.expectError(
        error.InvalidMessage,
        send_request(test_queue_url, oversized_message),
    );
    try std.testing.expectError(
        error.InvalidReceiptHandle,
        delete_request(test_queue_url, ""),
    );
    const oversized_receipt = try std.testing.allocator.alloc(u8, receipt_handle_size_max + 1);
    defer std.testing.allocator.free(oversized_receipt);
    try std.testing.expectError(
        error.InvalidReceiptHandle,
        delete_request(test_queue_url, oversized_receipt),
    );
}

test "receive accepts empty and one valid arbitrary-byte message" {
    try std.testing.expect((try decode_receive_output(.{})) == null);
    try std.testing.expect((try decode_receive_output(.{ .messages = &.{} })) == null);

    const body = [_]u8{ 0x00, 0xFF, '\n' };
    const messages = [_]sqs.types.Message{.{
        .body = &body,
        .receipt_handle = "receipt",
    }};
    const message = (try decode_receive_output(.{ .messages = &messages })).?;
    try std.testing.expectEqualSlices(u8, &body, message.body);
    try std.testing.expectEqualStrings("receipt", message.receipt_handle);
}

test "receive rejects multiple messages and missing empty or oversized fields" {
    const valid: sqs.types.Message = .{ .body = "body", .receipt_handle = "receipt" };
    const invalid_responses = [_][]const sqs.types.Message{
        &.{ valid, valid },
        &.{.{ .receipt_handle = "receipt" }},
        &.{.{ .body = "body" }},
        &.{.{ .body = "", .receipt_handle = "receipt" }},
        &.{.{ .body = "body", .receipt_handle = "" }},
    };
    for (invalid_responses) |messages| {
        try std.testing.expectError(
            error.InvalidServiceResponse,
            decode_receive_output(.{ .messages = messages }),
        );
    }

    const oversized_body = try std.testing.allocator.alloc(u8, message_size_max + 1);
    defer std.testing.allocator.free(oversized_body);
    const body_message = [_]sqs.types.Message{.{
        .body = oversized_body,
        .receipt_handle = "receipt",
    }};
    try std.testing.expectError(
        error.InvalidServiceResponse,
        decode_receive_output(.{ .messages = &body_message }),
    );

    const oversized_receipt = try std.testing.allocator.alloc(u8, receipt_handle_size_max + 1);
    defer std.testing.allocator.free(oversized_receipt);
    const receipt_message = [_]sqs.types.Message{.{
        .body = "body",
        .receipt_handle = oversized_receipt,
    }};
    try std.testing.expectError(
        error.InvalidServiceResponse,
        decode_receive_output(.{ .messages = &receipt_message }),
    );
}

test "attributes preserve all entries and reject malformed service data" {
    try std.testing.expectEqual(
        @as(usize, 0),
        (try decode_attributes_output(std.testing.allocator, .{})).len,
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        (try decode_attributes_output(std.testing.allocator, .{ .attributes = &.{} })).len,
    );
    const valid = [_]aws.map.StringMapEntry{
        .{ .key = "Known", .value = "value" },
        .{ .key = "Future-Attribute", .value = "é" },
    };
    const attributes = try decode_attributes_output(
        std.testing.allocator,
        .{ .attributes = &valid },
    );
    defer std.testing.allocator.free(attributes);
    try std.testing.expectEqual(@as(usize, 2), attributes.len);
    try std.testing.expectEqualStrings("Known", attributes[0].key);
    try std.testing.expectEqualStrings("value", attributes[0].value);
    try std.testing.expectEqualStrings("Future-Attribute", attributes[1].key);
    try std.testing.expectEqualStrings("é", attributes[1].value);

    const entry: aws.map.StringMapEntry = .{ .key = "key", .value = "value" };
    const too_many = @as([attribute_count_max + 1]aws.map.StringMapEntry, @splat(entry));
    const invalid = [_][]const aws.map.StringMapEntry{
        &too_many,
        &.{.{ .key = "", .value = "value" }},
        &.{.{ .key = &@as([attribute_name_size_max + 1]u8, @splat('k')), .value = "value" }},
        &.{.{ .key = "key", .value = &@as([attribute_value_size_max + 1]u8, @splat('v')) }},
        &.{.{ .key = &.{0xFF}, .value = "value" }},
        &.{.{ .key = "key", .value = &.{0xFF} }},
    };
    for (invalid) |sdk_attributes| {
        try std.testing.expectError(
            error.InvalidServiceResponse,
            decode_attributes_output(
                std.testing.allocator,
                .{ .attributes = sdk_attributes },
            ),
        );
    }
}

test "SDK and conversion allocation errors preserve only OutOfMemory" {
    try std.testing.expectEqual(error.OutOfMemory, map_aws_error(error.OutOfMemory));
    try std.testing.expectEqual(error.AWSFailure, map_aws_error(error.ConnectionFailed));
    const sdk_attributes = [_]aws.map.StringMapEntry{.{ .key = "key", .value = "value" }};
    try std.testing.expectError(
        error.OutOfMemory,
        decode_attributes_output(
            std.testing.failing_allocator,
            .{ .attributes = &sdk_attributes },
        ),
    );
}
