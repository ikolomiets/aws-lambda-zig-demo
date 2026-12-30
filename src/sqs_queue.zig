const std = @import("std");
const lambda = @import("aws-lambda");
const aws = @import("aws");
const sqs = @import("sqs");
const processor_message = @import("processor_message");
const logging = @import("outcome_log");

const Allocator = std.mem.Allocator;

pub const environment_variable_name_size_max = 256;
pub const queue_url_size_max = 2048;
const message_size_max = 1024 * 1024;
const receipt_handle_size_max = 64 * 1024;
const attribute_count_max = 64;
pub const attribute_name_size_max = 256;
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

/// Number attributes also use the string union variant. Only accept String values.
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

/// Keep the batch at a stable address until all reservations and sends finish.
pub const Batch = struct {
    allocator: Allocator,
    bodies: []u8,
    url: [queue_url_size_max]u8 = undefined,
    url_len: usize = 0,
    slots: [capacity]Slot = undefined,
    count: usize = 0,
    body_bytes: usize = 0,
    payload_bytes: usize = 0,
    generation: u64 = 0,
    pending: bool = false,
    origin_name: [attribute_name_size_max]u8 = undefined,
    origin_len: usize = 0,

    pub const capacity: usize = 10;
    // Ten result records fit comfortably in 64 KiB. Limit the wire bytes before
    // the JSON parser can grow either result array in the request arena.
    const reply_size_max = 64 * 1024;
    const envelope_size = processor_message.encoded_size_max;
    const origin = "seat_origin_sent_ms";
    const ids = [_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" };
    const Slot = struct {
        source: usize,
        size: usize,
        timestamp: [19]u8,
        timestamp_len: usize,
    };
    pub const Candidate = struct {
        source: usize,
        queue_url: []const u8,
        sent_ms: i64 = 0,
        limit: usize = message_size_max,
    };
    pub const Action = enum { added, full, flush_first };
    pub const ReserveResult = union(enum) { reserved: Reservation, flush_first };

    /// The writable slice expires on commit, cancellation or overflow.
    pub const Reservation = struct {
        batch: *Batch,
        generation: u64,
        buffer: []u8,
        standalone: usize,
        overhead: usize,

        fn release(self: *const Reservation) !void {
            const batch = self.batch;
            if (!batch.pending or self.generation != batch.generation) {
                return error.InvalidReservation;
            }
            batch.pending = false;
        }

        pub fn cancel(self: *const Reservation) !void {
            try self.release();
            if (self.batch.count == 0) self.batch.url_len = 0;
        }

        /// A fixed writer reports WriteFailed without the required length.
        pub fn overflow(self: *const Reservation) !Action {
            try self.cancel();
            if (self.buffer.len == self.standalone) return error.MessageTooLarge;
            std.debug.assert(self.batch.count > 0);
            return .flush_first;
        }

        pub fn commit(self: *const Reservation, written_len: usize) !Action {
            try self.release();
            const batch = self.batch;
            if (written_len == 0 or written_len > self.buffer.len) {
                if (batch.count == 0) batch.url_len = 0;
                if (written_len == 0) return error.InvalidMessage;
                if (written_len > self.standalone) return error.MessageTooLarge;
                return .flush_first;
            }

            std.debug.assert(self.buffer.ptr == batch.bodies[batch.body_bytes..].ptr);
            batch.slots[batch.count].size = written_len;
            batch.body_bytes += written_len;
            batch.payload_bytes += written_len + self.overhead;
            batch.count += 1;
            std.debug.assert(batch.body_bytes <= batch.bodies.len);
            std.debug.assert(batch.payload_bytes <= message_size_max);
            std.debug.assert(batch.count <= capacity);
            if (batch.count == capacity or batch.payload_bytes == message_size_max) return .full;
            return .added;
        }
    };

    pub fn init(self: *Batch, allocator: Allocator, processed: usize) !void {
        const slots_needed: usize = @min(processed, capacity);
        const bytes = @min(message_size_max, slots_needed * envelope_size);
        self.* = .{ .allocator = allocator, .bodies = try allocator.alloc(u8, bytes) };
    }

    /// A producer uses one timing attribute name across destinations and resets.
    pub fn set_origin(self: *Batch, name: []const u8) !void {
        std.debug.assert(self.count == 0);
        std.debug.assert(!self.pending);
        if (name.len == 0 or name.len > attribute_name_size_max) return error.InvalidAttribute;
        @memcpy(self.origin_name[0..name.len], name);
        self.origin_len = name.len;
    }

    pub fn origin_key(self: *const Batch) []const u8 {
        if (self.origin_len == 0) return origin;
        return self.origin_name[0..self.origin_len];
    }

    pub fn deinit(self: *Batch) void {
        std.debug.assert(!self.pending);
        self.allocator.free(self.bodies);
        self.* = undefined;
    }

    pub fn reset(self: *Batch) void {
        std.debug.assert(!self.pending);
        self.count = 0;
        self.url_len = 0;
        self.body_bytes = 0;
        self.payload_bytes = 0;
    }

    pub const Entry = struct {
        source: usize,
        accepted: bool = false,
        sender_fault: ?bool = null,
        code_bytes: [128]u8 = undefined,
        code_len: usize = 0,

        pub fn code(self: *const Entry) ?[]const u8 {
            if (self.code_len == 0) return null;
            return self.code_bytes[0..self.code_len];
        }
    };

    pub const Result = struct {
        count: usize = 0,
        accepted: usize = 0,
        service_code: [128]u8 = undefined,
        entries: [capacity]Entry = undefined,
        uncertainty: ?enum { protocol, service, transport, allocation } = null,
    };

    // Zig also decodes byte slices from numeric arrays. SQS requires JSON strings.
    const WireString = struct {
        bytes: []const u8,

        pub fn jsonParse(
            allocator: Allocator,
            scanner: anytype,
            options: std.json.ParseOptions,
        ) !WireString {
            if (try scanner.peekNextTokenType() != .string) return error.UnexpectedToken;
            const bytes = try std.json.innerParse([]const u8, allocator, scanner, options);
            return .{ .bytes = bytes };
        }
    };

    const Response = struct {
        Successful: []const struct {
            Id: WireString,
            MessageId: WireString,
            MD5OfMessageBody: WireString,
            MD5OfMessageAttributes: ?WireString = null,
            MD5OfMessageSystemAttributes: ?WireString = null,
            SequenceNumber: ?WireString = null,
        } = &.{},
        Failed: []const struct {
            Id: WireString,
            SenderFault: bool,
            Code: WireString,
            Message: ?WireString = null,
        } = &.{},
    };

    fn claim_id(self: *const Batch, seen: *[capacity]bool, id: []const u8) !usize {
        if (id.len != 1 or !std.ascii.isDigit(id[0])) return error.InvalidServiceResponse;
        const index = id[0] - '0';
        if (index >= self.count or seen[index]) return error.InvalidServiceResponse;
        seen[index] = true;
        return index;
    }

    // The generated SDK decoder defaults missing strings and booleans to "" and false.
    // Require presence on the wire, including SenderFault, before committing any outcome.
    fn decode(self: *const Batch, allocator: Allocator, body: []const u8, result: *Result) !void {
        if (body.len > reply_size_max) return error.InvalidServiceResponse;
        const parsed = std.json.parseFromSlice(Response, allocator, body, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidServiceResponse,
        };
        defer parsed.deinit();
        const response = parsed.value;
        if (response.Successful.len > self.count) return error.InvalidServiceResponse;
        if (response.Failed.len != self.count - response.Successful.len) {
            return error.InvalidServiceResponse;
        }
        var seen: [capacity]bool = @splat(false);
        var validated: Result = .{ .count = self.count, .accepted = response.Successful.len };
        for (response.Successful) |success| {
            if (success.MessageId.bytes.len == 0) return error.InvalidServiceResponse;
            const digest = success.MD5OfMessageBody.bytes;
            if (digest.len != 32) return error.InvalidServiceResponse;
            for (digest) |byte| if (!std.ascii.isHex(byte)) return error.InvalidServiceResponse;
            const index = try self.claim_id(&seen, success.Id.bytes);
            validated.entries[index] = .{ .source = self.slots[index].source, .accepted = true };
        }
        for (response.Failed) |failure| {
            if (failure.Code.bytes.len == 0) return error.InvalidServiceResponse;
            const index = try self.claim_id(&seen, failure.Id.bytes);
            const entry = &validated.entries[index];
            entry.* = .{ .source = self.slots[index].source, .sender_fault = failure.SenderFault };
            if (logging.safe_code(failure.Code.bytes)) |code| {
                entry.code_len = code.len;
                @memcpy(entry.code_bytes[0..code.len], code);
            }
        }
        std.debug.assert(std.mem.allEqual(bool, seen[0..self.count], true));
        result.* = validated;
    }

    const Request = struct {
        entries: [capacity]sqs.types.SendMessageBatchRequestEntry,
        attributes: [capacity][1]aws.map.MapEntry(sqs.types.MessageAttributeValue),
    };

    fn input(self: *const Batch, request: *Request) sqs.SendMessageBatchInput {
        std.debug.assert(!self.pending);
        std.debug.assert(self.count > 0);
        std.debug.assert(self.count <= capacity);
        var offset: usize = 0;
        for (self.slots[0..self.count], 0..) |*slot, index| {
            const attribute: ?Attribute = if (slot.timestamp_len > 0)
                .{ .key = self.origin_key(), .value = slot.timestamp[0..slot.timestamp_len] }
            else
                null;
            request.entries[index] = .{
                .id = ids[index],
                .message_body = self.bodies[offset..][0..slot.size],
                .message_attributes = message_attributes(
                    slot.size,
                    attribute,
                    &request.attributes[index],
                ),
            };
            offset += slot.size;
        }
        std.debug.assert(offset == self.body_bytes);
        return .{
            .queue_url = self.url[0..self.url_len],
            .entries = request.entries[0..self.count],
        };
    }

    // The envelope is already JSON. Only quotes and backslashes can double its
    // bytes. Reserve separately for URL escapes and the SDK entry wrapper so
    // array growth cannot retain intermediate megabyte buffers in the arena.
    fn serialize(
        self: *const Batch,
        allocator: Allocator,
        input_value: *const sqs.SendMessageBatchInput,
    ) !std.ArrayList(u8) {
        const extra = 6 * (self.origin_key().len -| origin.len);
        const bytes = 2 * self.body_bytes + 6 * self.url_len + (256 + extra) * self.count + 32;
        var buffer = try std.ArrayList(u8).initCapacity(allocator, bytes);
        errdefer buffer.deinit(allocator);
        try aws.json.writeValue(sqs.SendMessageBatchInput, input_value.*, allocator, &buffer);
        return buffer;
    }

    /// Frame into the unused suffix. Only the producer may flush and retry.
    pub fn reserve(self: *Batch, candidate: *const Candidate) !ReserveResult {
        if (self.pending) return error.ReservationPending;
        try validate_queue_url(candidate.queue_url);
        const sent_ms = candidate.sent_ms;
        const digits = if (sent_ms > 0) std.fmt.count("{d}", .{sent_ms}) else 0;
        const overhead = if (digits > 0) self.origin_key().len + "String".len + digits else 0;
        const limit = @min(message_size_max, candidate.limit);
        if (overhead >= limit or self.bodies.len == 0) return error.MessageTooLarge;
        const standalone = @min(envelope_size, limit - overhead);
        if (self.count == capacity) return .flush_first;
        const remaining = message_size_max - self.payload_bytes;
        if (remaining <= overhead) return .flush_first;
        const unused = self.bodies[self.body_bytes..];
        if (unused.len == 0) return .flush_first;
        if (self.count == 0) {
            self.url_len = candidate.queue_url.len;
            @memcpy(self.url[0..self.url_len], candidate.queue_url);
        } else if (!std.mem.eql(u8, self.url[0..self.url_len], candidate.queue_url)) {
            return .flush_first;
        }

        const slot = &self.slots[self.count];
        slot.source = candidate.source;
        slot.timestamp_len = digits;
        if (digits > 0) {
            _ = std.fmt.bufPrint(&slot.timestamp, "{d}", .{sent_ms}) catch unreachable;
        }
        self.generation += 1;
        self.pending = true;
        return .{ .reserved = .{
            .batch = self,
            .generation = self.generation,
            .buffer = unused[0..@min(standalone, unused.len, remaining - overhead)],
            .standalone = standalone,
            .overhead = overhead,
        } };
    }
};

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

    /// Consume exactly the staged prefix. The caller owns the continuation decision.
    pub fn send_batch(
        self: *Self,
        batch: *Batch,
        logger: logging.Logger,
        result: *Batch.Result,
    ) void {
        std.debug.assert(!batch.pending);
        result.* = .{ .count = batch.count };
        if (batch.count == 0) return;
        defer batch.reset();
        for (batch.slots[0..batch.count], 0..) |slot, index| {
            result.entries[index] = .{ .source = slot.source };
        }

        var context = logging.Context.init(logger, "sqs");
        context.record.service_operation = "SQS.SendMessageBatch";
        context.record.sqs_batch = .{
            .payload_bytes = batch.payload_bytes,
            .submitted = batch.count,
        };
        const io = self.client.config.io;
        const start = std.Io.Clock.awake.now(io);
        self.publish(batch, &context, result) catch |err| {
            result.uncertainty = switch (err) {
                error.InvalidServiceResponse, error.ResponseTooLarge => .protocol,
                error.ServiceError => .service,
                error.OutOfMemory => .allocation,
                else => .transport,
            };
            context.record.reason = @tagName(result.uncertainty.?);
            context.record.diagnostic_code = @errorName(err);
        };
        const summary = &context.record.sqs_batch.?;
        summary.elapsed_ms = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        summary.accepted = result.accepted;
        const confirmed = result.uncertainty == null;
        if (confirmed) {
            const all = result.accepted == result.count;
            context.record.level = if (all) .INFO else .WARN;
            context.record.outcome = if (all) "accepted" else "entry_failure";
        } else {
            context.record.outcome = "uncertain";
        }
        var failures: [Batch.capacity]logging.SqsBatch.Failure = undefined;
        var failed: usize = 0;
        for (result.entries[0..result.count], 0..) |*entry, index| {
            const fault = entry.sender_fault orelse continue;
            failures[failed] = .{ .index = index, .code = entry.code(), .sender_fault = fault };
            failed += 1;
        }
        summary.failures = failures[0..failed];
        context.record.stage = "publication";
        context.emit();
    }

    // Use the SDK's SendMessageBatch model and signed HTTP client. The generated
    // sendMessageBatch discards the raw reply and defaults a missing SenderFault
    // to false. Decode strictly before releasing the SDK response instead.
    fn publish(
        self: *Self,
        batch: *const Batch,
        context: *logging.Context,
        result: *Batch.Result,
    ) !void {
        const client = &self.client;
        const config = client.config;
        var scratch = std.heap.ArenaAllocator.init(client.allocator);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        var storage: Batch.Request = undefined;
        const input = batch.input(&storage);
        var body = try batch.serialize(client.allocator, &input);
        defer body.deinit(client.allocator);
        const endpoint = try config.getEndpointForService("sqs", "SQS", allocator);
        const ep = try aws.url.parseEndpoint(endpoint);
        var request = aws.http.Request.init(ep.host);
        defer request.deinit(allocator);
        request.method = .POST;
        request.path = "/";
        request.tls = ep.tls;
        request.port = ep.port;
        request.body = body.items;
        try request.headers.put(allocator, "Content-Type", "application/x-amz-json-1.0");
        try request.headers.put(allocator, "X-Amz-Target", "AmazonSQS.SendMessageBatch");
        const credentials = try config.credentials.getCredentials(client.allocator);
        try aws.signing.signRequest(
            allocator,
            config.io,
            &request,
            credentials,
            config.region,
            "sqs",
            config.http_client.clock_skew_offset,
        );
        var options = client.options;
        options.max_response_size = @min(options.max_response_size, Batch.reply_size_max);
        context.record.sqs_batch.?.requests = 1;
        var response = try config.http_client.sendRequestWithOptions(&request, options);
        defer response.deinit();
        context.record.service_http_status = response.status;
        if (!response.isSuccess()) {
            var diagnostic = try sqs.errors.parseErrorResponse(
                client.allocator,
                response.body,
                response.status,
            );
            defer diagnostic.deinit();
            const code = logging.safe_code(diagnostic.code());
            if (code) |value| {
                @memcpy(result.service_code[0..value.len], value);
                context.record.service_code = result.service_code[0..value.len];
            }
            return error.ServiceError;
        }
        try batch.decode(allocator, response.body, result);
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
pub fn aws_options(max_attempts: ?u32) aws.config.LoadOptions {
    return .{
        .max_connection_idle_ms = 60_000,
        .max_attempts = max_attempts,
    };
}

test "AWS options preserve the retry limit and retire idle connections after one minute" {
    for ([_]?u32{ 1, null }) |attempts| {
        const options = aws_options(attempts);
        try std.testing.expectEqual(@as(?u64, 60_000), options.max_connection_idle_ms);
        try std.testing.expectEqual(attempts, options.max_attempts);
    }
}

pub fn configured_batch_size(
    environment: *const std.process.Environ.Map,
) error{ MissingSQSBatchSize, InvalidSQSBatchSize }!usize {
    const value = environment.get("SQS_BATCH_SIZE") orelse return error.MissingSQSBatchSize;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidSQSBatchSize;
    }
    const size = std.fmt.parseInt(usize, value, 10) catch return error.InvalidSQSBatchSize;
    if (size == 0) return error.InvalidSQSBatchSize;
    return size;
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

const test_queue_url = "https://sqs.example.invalid/primary";
const test_other_queue_url = "https://sqs.example.invalid/secondary";
const test_queue_setting = "QueueUrl";
const test_other_queue_setting = "OTHER_QUEUE_URL";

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

test "SQS batch size accepts positive decimal counts from the environment" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try std.testing.expectError(error.MissingSQSBatchSize, configured_batch_size(&environment));
    for ([_][]const u8{ "", "0", "00", " 3", "+3", "-3", "1_0", "1.5", "18446744073709551616" }) |invalid| {
        try environment.put("SQS_BATCH_SIZE", invalid);
        try std.testing.expectError(error.InvalidSQSBatchSize, configured_batch_size(&environment));
    }
    for ([_]usize{ 1, 9, 21, 51, 256, 10_000 }) |size| {
        var buffer: [20]u8 = undefined;
        try environment.put("SQS_BATCH_SIZE", try std.fmt.bufPrint(&buffer, "{d}", .{size}));
        try std.testing.expectEqual(size, try configured_batch_size(&environment));
    }
}

test "initialization requires a nonempty bounded URL for either requested setting" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    var config: aws.Config = undefined;
    var queue: Queue = undefined;

    const settings = [_][]const u8{ test_queue_setting, test_other_queue_setting };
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

test "initialization uses the caller's queue URL setting" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put(test_queue_setting, test_queue_url);
    try environment.put(test_other_queue_setting, test_other_queue_url);
    var config: aws.Config = undefined;
    const settings = [_]struct { name: []const u8, queue_url: []const u8 }{
        .{ .name = test_queue_setting, .queue_url = test_queue_url },
        .{ .name = test_other_queue_setting, .queue_url = test_other_queue_url },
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
    const send = try send_request(test_queue_url, "test-message");
    const receive = receive_request(test_queue_url);
    const delete = try delete_request(test_queue_url, "receipt");
    const attributes = get_attributes_request(test_queue_url);

    try std.testing.expectEqualStrings(test_queue_url, send.queue_url);
    try std.testing.expectEqualStrings("test-message", send.message_body);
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
        send_request("", "test-message"),
    );
    try std.testing.expectError(
        error.InvalidQueueURL,
        send_request(&@as([queue_url_size_max + 1]u8, @splat('a')), "test-message"),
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

test "batch preserves a configured origin key and charges its actual length" {
    var batch: Batch = undefined;
    try batch.init(std.testing.allocator, 1);
    defer batch.deinit();
    var name = "origin_ms".*;
    try batch.set_origin(&name);
    @memset(&name, 'x');
    const slot = (try batch.reserve(&.{
        .source = 0,
        .queue_url = test_queue_url,
        .sent_ms = 123,
        .limit = 20,
    })).reserved;
    try std.testing.expectEqual(2, slot.buffer.len);
    @memcpy(slot.buffer, "{}");
    try std.testing.expectEqual(.added, try slot.commit(2));
    try std.testing.expectEqual(20, batch.payload_bytes);
    var request: Batch.Request = undefined;
    const entry = batch.input(&request).entries[0];
    try std.testing.expectEqualStrings("origin_ms", entry.message_attributes.?[0].key);
}

test "batch preserves timing at the exact destination limit" {
    var batch: Batch = undefined;
    try batch.init(std.testing.allocator, 1);
    defer batch.deinit();
    var candidate: Batch.Candidate = .{
        .source = 7,
        .queue_url = test_queue_url,
        .sent_ms = 123,
        .limit = 29,
    };
    const short = (try batch.reserve(&candidate)).reserved;
    try std.testing.expectEqual(1, short.buffer.len);
    try std.testing.expectError(error.MessageTooLarge, short.overflow());
    candidate.limit = 30;
    const exact = (try batch.reserve(&candidate)).reserved;
    try std.testing.expectEqual(2, exact.buffer.len);
    @memcpy(exact.buffer, "é");
    try std.testing.expectEqual(.added, try exact.commit("é".len));
    try std.testing.expectEqual(30, batch.payload_bytes);
    var storage: Batch.Request = undefined;
    const entry = batch.input(&storage).entries[0];
    try std.testing.expectEqual(exact.buffer.ptr, entry.message_body.ptr);
    try std.testing.expectEqualStrings("é", entry.message_body);
    try std.testing.expectEqualStrings("123", entry.message_attributes.?[0].value.string_value.?);
}

fn stage_test_entry(batch: *Batch, source: usize) !void {
    const entry = (try batch.reserve(&.{ .source = source, .queue_url = test_queue_url })).reserved;
    entry.buffer[0] = 'x';
    _ = try entry.commit(1);
}

test "batch packs consecutive destinations and owns the SDK input across reuse" {
    const allocator = std.testing.allocator;
    var batch: Batch = undefined;
    try batch.init(allocator, 11);
    defer batch.deinit();
    const bodies = batch.bodies.ptr;
    for (0..2) |_| {
        var queue = test_queue_url.*;
        var body = "{\"a\":\"é\\\"\"}".*;
        for (0..11) |index| {
            const entry = (try batch.reserve(&.{
                .source = index * 2,
                .queue_url = &queue,
                .sent_ms = @intCast(index),
            })).reserved;
            body[2] = "01234567890"[index];
            @memcpy(entry.buffer[0..body.len], &body);
            const action = try entry.commit(body.len);
            try std.testing.expectEqual(if (index == 9) Batch.Action.full else .added, action);
            if (index == 9) {
                try std.testing.expectEqual(.flush_first, try batch.reserve(&.{
                    .source = 10,
                    .queue_url = &queue,
                }));
                @memset(&queue, 'x');
                @memset(&body, 'y');
                var storage: Batch.Request = undefined;
                const request = batch.input(&storage);
                try std.testing.expectEqualStrings(test_queue_url, request.queue_url);
                try std.testing.expectEqual(10, request.entries.len);
                try std.testing.expectEqual(null, request.entries[0].message_attributes);
                for (request.entries, 0..) |item, id| {
                    var expected = "{\"a\":\"é\\\"\"}".*;
                    expected[2] = "0123456789"[id];
                    try std.testing.expectEqualStrings(&expected, item.message_body);
                    try std.testing.expectEqual(bodies + id * expected.len, item.message_body.ptr);
                    if (id > 0) {
                        const value = item.message_attributes.?[0].value.string_value.?;
                        try std.testing.expectEqualStrings("0123456789"[id..][0..1], value);
                    }
                }
                batch.reset();
                queue = test_queue_url.*;
                body = "{\"a\":\"é\\\"\"}".*;
            }
        }
        try std.testing.expectEqual(1, batch.count);
        const other: Batch.Candidate = .{ .source = 32, .queue_url = "A" };
        try std.testing.expectEqual(.flush_first, try batch.reserve(&other));
        try std.testing.expectEqual(1, batch.count);
        batch.reset();
        const next = (try batch.reserve(&other)).reserved;
        next.buffer[0] = 'x';
        try std.testing.expectEqual(.added, try next.commit(1));
        try std.testing.expectEqual(.flush_first, try batch.reserve(&.{
            .source = 33,
            .queue_url = test_queue_url,
        }));
        batch.reset();
        try std.testing.expectEqual(bodies, batch.bodies.ptr);
    }
}

test "batch accepts only a complete disjoint partition before exposing successes" {
    var batch: Batch = undefined;
    try batch.init(std.testing.allocator, 2);
    defer batch.deinit();
    for ([_]usize{ 42, 71 }) |source| {
        try stage_test_entry(&batch, source);
    }
    const success =
        \\{"Id":"1","MessageId":"m","MD5OfMessageBody":"0123456789abcdef0123456789ABCDEF"}
    ;
    const failure =
        \\{"Id":"0","SenderFault":true,"Code":"InvalidMessageContents","Message":"private"}
    ;
    var result: Batch.Result = undefined;
    const valid = "{\"Successful\":[" ++ success ++ "],\"Failed\":[" ++ failure ++ "]}";
    try batch.decode(std.testing.allocator, valid, &result);
    try std.testing.expectEqual(1, result.accepted);
    try std.testing.expectEqual(42, result.entries[0].source);
    try std.testing.expect(result.entries[0].sender_fault.?);
    try std.testing.expectEqualStrings("InvalidMessageContents", result.entries[0].code().?);
    try std.testing.expectEqual(71, result.entries[1].source);
    try std.testing.expect(result.entries[1].accepted);
    for ([_][]const u8{
        \\{"Id":"1","SenderFault":true,"Code":"Duplicate"}
        ,
        \\{"Id":"0","Code":"MissingFault"}
        ,
        \\{"Id":"0","SenderFault":false}
        ,
        \\{"Id":"0","SenderFault":false,"Code":""}
        ,
        \\{"Id":"00","SenderFault":false,"Code":"Alias"}
        ,
        \\{"Id":"2","SenderFault":false,"Code":"Unknown"}
        ,
        \\{"SenderFault":true,"Code":"MissingId"}
        ,
        \\{"Id":"0","SenderFault":false,"Code":[65]}
        ,
        \\{"Id":"0","Id":"0","SenderFault":false,"Code":"DuplicateField"}
        ,
        \\{"Id":"0","SenderFault":1,"Code":"BadType"}
        ,
        \\{"Id":"0","SenderFault":false,"Code":"BadMessage","Message":123}
    }) |bad| {
        const reply = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"Successful\":[{s}],\"Failed\":[{s}]}}",
            .{ success, bad },
        );
        defer std.testing.allocator.free(reply);
        try std.testing.expectError(
            error.InvalidServiceResponse,
            batch.decode(std.testing.allocator, reply, &result),
        );
    }
    for ([_][]const u8{
        "{}",
        "{\"Successful\":[" ++ success ++ "]}",
        "{\"Successful\":[" ++ success ++ "," ++ success ++ "]}",
        "{\"Failed\":[" ++ failure ++ "," ++ failure ++ "]}",
        "{\"Successful\":[{\"Id\":\"1\"}],\"Failed\":[" ++ failure ++ "]}",
        "{\"Successful\":[{\"Id\":\"1\",\"MessageId\":\"m\"}],\"Failed\":[" ++ failure ++ "]}",
        "{\"Successful\":[{\"Id\":\"1\",\"MessageId\":\"m\"," ++
            "\"MD5OfMessageBody\":\"0123456789abcdef0123456789abcdef\"," ++
            "\"SequenceNumber\":true}],\"Failed\":[" ++ failure ++ "]}",
    }) |bad| {
        try std.testing.expectError(
            error.InvalidServiceResponse,
            batch.decode(std.testing.allocator, bad, &result),
        );
    }
}

test "a malformed body digest invalidates a mixed batch reply" {
    var batch: Batch = undefined;
    try batch.init(std.testing.allocator, 2);
    defer batch.deinit();
    try stage_test_entry(&batch, 42);
    try stage_test_entry(&batch, 71);
    for ([_][]const u8{
        "digest",
        "0123456789abcdef0123456789abcde",
        "0123456789abcdef0123456789abcdef0",
        "0123456789abcdef0123456789abcdeg",
    }) |digest| {
        const reply = try std.fmt.allocPrint(std.testing.allocator,
            \\{{"Successful":[{{"Id":"1","MessageId":"m","MD5OfMessageBody":"{s}"}}],
            \\"Failed":[{{"Id":"0","SenderFault":false,"Code":"Failure"}}]}}
        , .{digest});
        defer std.testing.allocator.free(reply);
        var result: Batch.Result = .{};
        try std.testing.expectError(
            error.InvalidServiceResponse,
            batch.decode(std.testing.allocator, reply, &result),
        );
        try std.testing.expectEqual(0, result.accepted);
        try std.testing.expectEqual(0, result.count);
    }
}

test "oversized batch reply arrays are rejected before allocating parser storage" {
    var batch: Batch = undefined;
    try batch.init(std.testing.allocator, 1);
    defer batch.deinit();
    try stage_test_entry(&batch, 0);
    const success =
        \\{"Id":"0","MessageId":"one","MD5OfMessageBody":"0123456789abcdef0123456789abcdef"}
    ;
    const failure =
        \\{"Id":"0","SenderFault":true,"Code":"InvalidMessageContents"}
    ;
    for ([_][]const u8{ "Successful", "Failed" }, [_][]const u8{ success, failure }) |key, item| {
        var reply = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer reply.deinit();
        try reply.writer.print("{{\"{s}\":[{s}", .{ key, item });
        for (0..1200) |_| try reply.writer.print(",{s}", .{item});
        try reply.writer.writeAll("]}");
        try std.testing.expect(reply.written().len > 64 * 1024);
        var result: Batch.Result = .{};
        try std.testing.expectError(
            error.InvalidServiceResponse,
            batch.decode(std.testing.failing_allocator, reply.written(), &result),
        );
        try std.testing.expectEqual(0, result.accepted);
    }
}

test "empty flush skips SDK and allocation failure preserves uncertain source positions" {
    var batch: Batch = undefined;
    try batch.init(std.testing.allocator, 1);
    defer batch.deinit();
    var config: aws.Config = undefined;
    config.io = std.testing.io;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var sender: Sender = undefined;
    sender.init(failing.allocator(), &config);
    defer sender.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var observer = logging.TestObserver.init(arena.allocator());
    var result: Batch.Result = undefined;
    sender.send_batch(&batch, observer.logger(), &result);
    try std.testing.expectEqual(0, result.count);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(0, observer.records.items.len);
    try stage_test_entry(&batch, 61);
    sender.send_batch(&batch, observer.logger(), &result);
    try std.testing.expectEqual(.allocation, result.uncertainty.?);
    try std.testing.expectEqual(1, observer.records.items.len);
    const record = observer.records.items[0];
    try std.testing.expectEqualStrings("allocation", record.reason.?);
    try std.testing.expectEqual(0, record.sqs_batch.?.requests);
    try std.testing.expectEqual(0, result.accepted);
    try std.testing.expectEqual(61, result.entries[0].source);
    try std.testing.expectEqual(0, batch.count);
}

test "nine large envelopes leave exactly the measured space for the tenth" {
    const allocator = std.testing.allocator;
    var batch: Batch = undefined;
    try batch.init(allocator, 100);
    defer batch.deinit();
    try std.testing.expectEqual(message_size_max, batch.bodies.len);
    var candidate: Batch.Candidate = .{
        .queue_url = test_queue_url,
        .source = 0,
    };
    for (0..9) |source| {
        candidate.source = source;
        const large = (try batch.reserve(&candidate)).reserved;
        try std.testing.expectEqual(115328, large.buffer.len);
        @memset(large.buffer, '"');
        try std.testing.expectEqual(.added, try large.commit(large.buffer.len));
    }
    try std.testing.expectEqual(1037952, batch.payload_bytes);
    candidate.source = 9;
    const over = (try batch.reserve(&candidate)).reserved;
    try std.testing.expectEqual(10624, over.buffer.len);
    var writer = std.Io.Writer.fixed(over.buffer);
    try std.testing.expectError(error.WriteFailed, writer.splatByteAll('"', 10625));
    try std.testing.expectEqual(.flush_first, try over.overflow());
    candidate.sent_ms = 1;
    const timed = (try batch.reserve(&candidate)).reserved;
    try std.testing.expectEqual(10598, timed.buffer.len);
    // The same body fits without the timestamp, which must survive a retry.
    var with_timestamp = std.Io.Writer.fixed(timed.buffer);
    try std.testing.expectError(error.WriteFailed, with_timestamp.splatByteAll('"', 10624));
    try std.testing.expectEqual(.flush_first, try timed.overflow());
    try std.testing.expectEqual(9, batch.count);
    const exact = (try batch.reserve(&candidate)).reserved;
    @memset(exact.buffer, '"');
    try std.testing.expectEqual(.full, try exact.commit(exact.buffer.len));
    try std.testing.expectEqual(message_size_max, batch.payload_bytes);
    var storage: Batch.Request = undefined;
    const input = batch.input(&storage);
    try std.testing.expectEqual(null, input.entries[0].message_attributes);
    try std.testing.expectEqual(exact.buffer.ptr, input.entries[9].message_body.ptr);
    var meter = std.testing.FailingAllocator.init(allocator, .{});
    var encoded = try batch.serialize(meter.allocator(), &input);
    try std.testing.expect(encoded.items.len > 2 * batch.body_bytes);
    try std.testing.expect(meter.allocated_bytes <= 2 * message_size_max + 16384);
    try std.testing.expectEqual(1, meter.alloc_index);
    encoded.deinit(meter.allocator());
    try std.testing.expectEqual(meter.allocated_bytes, meter.freed_bytes);
}

test "a failed fixed write preserves the prefix for a producer-authorized flush and retry" {
    var batch: Batch = undefined;
    try batch.init(std.testing.allocator, 10);
    defer batch.deinit();
    const candidate: Batch.Candidate = .{ .source = 9, .queue_url = test_queue_url };
    for (0..9) |source| {
        const entry = (try batch.reserve(&.{
            .source = source,
            .queue_url = test_queue_url,
        })).reserved;
        @memset(entry.buffer, @intCast('0' + source));
        _ = try entry.commit(entry.buffer.len);
    }
    const text = try std.testing.allocator.alloc(u8, 11000);
    defer std.testing.allocator.free(text);
    @memset(text, 'a');
    const message: processor_message.Message = .{
        .operation_id = 9,
        .tenant = "t",
        .context = .null,
        .body = .{ .string = text },
    };
    const short = (try batch.reserve(&candidate)).reserved;
    try std.testing.expectError(
        error.WriteFailed,
        processor_message.encode_into(short.buffer, &message),
    );
    try std.testing.expectEqual(.flush_first, try short.overflow());
    try std.testing.expectEqual(9, batch.count);
    try std.testing.expectEqual(1037952, batch.payload_bytes);
    var request: Batch.Request = undefined;
    const prefix = batch.input(&request);
    for (prefix.entries, 0..) |item, index| {
        try std.testing.expectEqual(115328, item.message_body.len);
        try std.testing.expect(std.mem.allEqual(u8, item.message_body, @intCast('0' + index)));
    }

    batch.reset();
    const retry = (try batch.reserve(&candidate)).reserved;
    const encoded = try processor_message.encode_into(retry.buffer, &message);
    try std.testing.expectEqual(.added, try retry.commit(encoded.len));
    const singleton = batch.input(&request);
    try std.testing.expectEqual(1, singleton.entries.len);
    try std.testing.expectEqual(9, batch.slots[0].source);
    try std.testing.expectEqual(retry.buffer.ptr, singleton.entries[0].message_body.ptr);
    try std.testing.expectEqual(encoded.len, singleton.entries[0].message_body.len);
}

test "cancellation preserves entries and stale handles cannot finish a new write" {
    var batch: Batch = undefined;
    try batch.init(std.testing.allocator, 2);
    defer batch.deinit();
    const candidate: Batch.Candidate = .{ .queue_url = test_queue_url, .source = 2 };
    try stage_test_entry(&batch, 1);
    const partial = (try batch.reserve(&candidate)).reserved;
    try std.testing.expectError(error.ReservationPending, batch.reserve(&candidate));
    const options: processor_message.FrameOptions = .{
        .operation_id = 1,
        .tenant = "t",
        .context = .null,
        .result_queue = "",
    };
    try std.testing.expectError(
        error.InvalidResultQueue,
        processor_message.frame(partial.buffer, "0", &options),
    );
    try std.testing.expectEqual('{', partial.buffer[0]);
    try partial.cancel();
    const replacement = (try batch.reserve(&candidate)).reserved;
    try std.testing.expectEqual(partial.buffer.ptr, replacement.buffer.ptr);
    try std.testing.expectError(error.InvalidReservation, partial.commit(1));
    replacement.buffer[0] = 'y';
    _ = try replacement.commit(1);
    try std.testing.expectError(error.InvalidReservation, replacement.commit(1));
    try std.testing.expectEqualStrings("xy", batch.bodies[0..batch.body_bytes]);
    try std.testing.expectEqual(2, batch.payload_bytes);

    batch.reset();
    const empty = (try batch.reserve(&candidate)).reserved;
    try std.testing.expectError(error.InvalidMessage, empty.commit(0));
    const over = (try batch.reserve(&candidate)).reserved;
    try std.testing.expectError(error.MessageTooLarge, over.commit(115329));
    try std.testing.expectEqual(0, batch.count);
    try std.testing.expectEqual(0, batch.url_len);
}

test "one envelope allocates only staging and repeated packing needs no more allocations" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var batch: Batch = undefined;
    try std.testing.expectError(error.OutOfMemory, batch.init(std.testing.failing_allocator, 1));
    try batch.init(failing.allocator(), 1);
    defer batch.deinit();
    try std.testing.expectEqual(115328, failing.allocated_bytes);
    for (0..32) |source| {
        const entry = (try batch.reserve(&.{
            .source = source,
            .queue_url = test_queue_url,
            .sent_ms = 1234,
        })).reserved;
        const framed = try processor_message.frame(entry.buffer, "true", &.{
            .operation_id = source,
            .tenant = "a",
            .context = .null,
        });
        _ = try entry.commit(framed.len);
        batch.reset();
    }
    try std.testing.expectEqual(1, failing.alloc_index);
    try std.testing.expectError(error.InvalidQueueURL, batch.reserve(&.{
        .source = 9,
        .queue_url = "",
    }));
    try std.testing.expectEqual(0, batch.count);
}

test "batch allocation faults during reply validation never commit a prefix" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, verify_reply_allocation, .{});
}

fn verify_reply_allocation(allocator: Allocator) !void {
    var batch: Batch = undefined;
    try batch.init(allocator, 2);
    defer batch.deinit();
    for (0..2) |source| {
        try stage_test_entry(&batch, source);
    }
    var result: Batch.Result = .{};
    errdefer std.debug.assert(result.accepted == 0);
    const body =
        \\{"Successful":[{"Id":"0","MessageId":"one","MD5OfMessageBody":"0123456789abcdef0123456789abcdef"}],
        \\"Failed":[{"Id":"1","Code":"Failure","SenderFault":false}]}
    ;
    try batch.decode(allocator, body, &result);
    try std.testing.expectEqual(1, result.accepted);
    try std.testing.expectEqualStrings("Failure", result.entries[1].code().?);
}

test "batch validates the singleton before disturbing a pending prefix" {
    var batch: Batch = undefined;
    try batch.init(std.testing.allocator, 2);
    defer batch.deinit();
    try stage_test_entry(&batch, 1);
    try std.testing.expectError(error.InvalidQueueURL, batch.reserve(&.{
        .source = 2,
        .queue_url = &@as([queue_url_size_max + 1]u8, @splat('x')),
    }));
    try std.testing.expectError(error.MessageTooLarge, batch.reserve(&.{
        .source = 2,
        .sent_ms = 123,
        .limit = 28,
        .queue_url = "B",
    }));
    const limited = (try batch.reserve(&.{
        .source = 2,
        .queue_url = test_queue_url,
        .limit = 1,
    })).reserved;
    try std.testing.expectError(error.MessageTooLarge, limited.overflow());
    try std.testing.expectEqual(1, batch.count);
    try std.testing.expectEqual(1, batch.payload_bytes);
}
