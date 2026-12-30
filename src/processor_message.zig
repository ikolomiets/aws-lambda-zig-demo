const std = @import("std");
const operation = @import("operation");
const ulid = @import("ulid");
const opaque_json = @import("opaque_json");
const Allocator = std.mem.Allocator;

pub const body_size_max = 96 * 1024;
pub const context_size_max = 4096;
pub const processor_grants_size_max = 512;
pub const queue_url_size_max = 2048;
pub const encoded_size_max = 115328;
const json_depth_max = 32;
comptime {
    std.debug.assert(body_size_max == 98304);
    std.debug.assert(context_size_max == operation.body_size_max);
    std.debug.assert(json_depth_max <= opaque_json.stringify_depth_max);
    std.debug.assert(queue_url_size_max > 0);
    // Routes disallow control bytes, so JSON escaping expands them at most twice.
    std.debug.assert(encoded_size_max >= body_size_max + context_size_max +
        processor_grants_size_max + 6 * operation.tenant_size_max + 2 * queue_url_size_max + 256);
    std.debug.assert(encoded_size_max < 1024 * 1024);
}

pub const Message = struct {
    operation_id: u128,
    internal_ulid: u128 = 0,
    tenant: []const u8,
    body: std.json.Value,
    context: std.json.Value,
    processor_grants: std.json.Value = .null,
    result_queue: ?[]const u8 = null,
};

pub const FrameOptions = struct {
    operation_id: u128,
    internal_ulid: u128 = 0,
    tenant: []const u8,
    context: std.json.Value,
    processor_grants: std.json.Value = .null,
    result_queue: ?[]const u8 = null,
};

const WireMessage = struct {
    operation_id: std.json.Value,
    internal_ulid: opaque_json.Field = .{},
    tenant: std.json.Value,
    body: std.json.Value,
    context: std.json.Value,
    processor_grants: opaque_json.Field,
    result_queue: opaque_json.Field = .{},
};

/// Decodes a bounded envelope into values owned by the caller's arena.
pub fn decode(arena: Allocator, input: []const u8) !Message {
    if (input.len > encoded_size_max) return error.MessageTooLarge;
    var scanner = std.json.Scanner.initCompleteInput(arena, input);
    defer scanner.deinit();
    if (try scanner.peekNextTokenType() != .object_begin) return error.InvalidMessage;
    const wire = try std.json.parseFromTokenSourceLeaky(WireMessage, arena, &scanner, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
        .ignore_unknown_fields = false,
        .max_value_len = encoded_size_max,
        .parse_numbers = true,
    });
    const id = wire.operation_id;
    if (id != .string) return error.InvalidUUID;
    const uuid = try operation.uuidFromString(id.string);
    var text: [operation.uuid_string_size]u8 = undefined;
    if (!std.mem.eql(u8, id.string, operation.uuidToString(uuid, &text))) {
        return error.InvalidUUID;
    }
    const tenant = wire.tenant;
    if (tenant != .string) return error.InvalidTenant;
    try operation.validateTenant(tenant.string);
    try validate_compact_size(&wire.body, body_size_max, error.BodyTooLarge);
    const grants = wire.processor_grants.value.?;
    try validate_compact_size(&wire.context, context_size_max, error.ContextTooLarge);
    try validate_compact_size(&grants, processor_grants_size_max, error.ProcessorGrantsTooLarge);
    var route: ?[]const u8 = null;
    if (wire.result_queue.value) |queue| {
        if (queue != .string) return error.InvalidResultQueue;
        try validate_route(queue.string);
        route = queue.string;
    }
    return .{
        .operation_id = uuid,
        .internal_ulid = if (wire.internal_ulid.value) |value| blk: {
            if (value != .string) return error.InvalidULID;
            break :blk try ulid.decode(value.string);
        } else 0,
        .tenant = tenant.string,
        .body = wire.body,
        .context = wire.context,
        .processor_grants = grants,
        .result_queue = route,
    };
}

fn validate_compact_size(value: *const std.json.Value, size_max: usize, limit_error: anyerror) !void {
    if (!opaque_json.fits_depth(value, json_depth_max)) return limit_error;
    var buffer: [256]u8 = undefined;
    var counter = std.Io.Writer.Discarding.init(&buffer);
    try std.json.Stringify.value(value.*, .{}, &counter.writer);
    if (counter.fullCount() > size_max) return limit_error;
}

fn validate_route(route: []const u8) !void {
    if (route.len == 0 or route.len > queue_url_size_max) return error.InvalidResultQueue;
    if (!std.unicode.utf8ValidateSlice(route)) return error.InvalidResultQueue;
    for (route) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidResultQueue;
}

pub fn encode(arena: Allocator, message: *const Message) ![]const u8 {
    var output = std.Io.Writer.Allocating.init(arena);
    errdefer output.deinit();
    try write_message(&output.writer, message);
    return output.toOwnedSlice();
}

/// A short buffer returns WriteFailed and may contain a partial envelope.
pub fn encode_into(buffer: []u8, message: *const Message) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer[0..@min(buffer.len, encoded_size_max)]);
    try write_message(&writer, message);
    return writer.buffered();
}

fn write_message(writer: *std.Io.Writer, message: *const Message) !void {
    try validate_compact_size(&message.body, body_size_max, error.BodyTooLarge);
    try operation.validateTenant(message.tenant);
    try validate_compact_size(&message.context, context_size_max, error.ContextTooLarge);
    try validate_compact_size(&message.processor_grants, processor_grants_size_max, error.ProcessorGrantsTooLarge);
    try write_header(writer, &.{
        .operation_id = message.operation_id,
        .internal_ulid = message.internal_ulid,
        .tenant = message.tenant,
        .context = message.context,
        .processor_grants = message.processor_grants,
    });
    try std.json.Stringify.value(message.body, .{}, writer);
    try write_route(writer, message.result_queue);
    try writer.writeByte('}');
    std.debug.assert(writer.buffered().len <= encoded_size_max);
}

/// Frames trusted compact JSON from a processor without allocating another Value tree.
pub fn frame(buffer: []u8, body: []const u8, options: *const FrameOptions) ![]const u8 {
    if (body.len > body_size_max) return error.BodyTooLarge;
    std.debug.assert(body.len > 0);
    try validate_framed_body_depth(body);
    try operation.validateTenant(options.tenant);
    try validate_compact_size(&options.context, context_size_max, error.ContextTooLarge);
    try validate_compact_size(&options.processor_grants, processor_grants_size_max, error.ProcessorGrantsTooLarge);
    var writer = std.Io.Writer.fixed(buffer[0..@min(buffer.len, encoded_size_max)]);
    try write_header(&writer, options);
    try writer.writeAll(body);
    try write_route(&writer, options.result_queue);
    try writer.writeByte('}');
    std.debug.assert(writer.buffered().len <= encoded_size_max);
    return writer.buffered();
}

fn validate_framed_body_depth(body: []const u8) !void {
    // Reserve one extra nesting level so the scanner can report a size error there.
    const stack_bytes = @divFloor(json_depth_max, 8) + 1;
    var storage: [std.ArrayList(u8).growCapacity(stack_bytes)]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&storage);
    var scanner = std.json.Scanner.initCompleteInput(scratch.allocator(), body);
    defer scanner.deinit();
    try scanner.ensureTotalStackCapacity(json_depth_max + 1);
    while (try scanner.next() != .end_of_document) {
        if (scanner.stackHeight() > json_depth_max) return error.BodyTooLarge;
    }
}

fn write_header(writer: *std.Io.Writer, options: *const FrameOptions) !void {
    var uuid: [operation.uuid_string_size]u8 = undefined;
    try writer.print("{{\"operation_id\":\"{s}\",\"tenant\":", .{
        operation.uuidToString(options.operation_id, &uuid),
    });
    try std.json.Stringify.value(options.tenant, .{}, writer);
    if (options.internal_ulid != 0) {
        try writer.print(",\"internal_ulid\":\"{s}\"", .{ulid.encode(options.internal_ulid)});
    }
    try writer.writeAll(",\"context\":");
    try std.json.Stringify.value(options.context, .{}, writer);
    try writer.writeAll(",\"processor_grants\":");
    try std.json.Stringify.value(options.processor_grants, .{}, writer);
    try writer.writeAll(",\"body\":");
}

fn write_route(writer: *std.Io.Writer, route: ?[]const u8) !void {
    if (route) |queue| {
        try validate_route(queue);
        try writer.writeAll(",\"result_queue\":");
        try std.json.Stringify.value(queue, .{}, writer);
    }
}

test "missing and zero internal ULIDs decode to zero and encode as absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const header =
        \\{"operation_id":"00000000-0000-0000-0000-000000000001","tenant":"t"
    ;
    const body = ",\"context\":null,\"processor_grants\":null,\"body\":false}";
    const absent = header ++ body;
    const zero = header ++ ",\"internal_ulid\":\"00000000000000000000000000\"" ++ body;
    for ([_][]const u8{ absent, zero }) |input| {
        const message = try decode(arena.allocator(), input);
        try std.testing.expectEqual(@as(u128, 0), message.internal_ulid);
        try std.testing.expectEqualStrings(absent, try encode(arena.allocator(), &message));
    }
}

test "internal ULID survives a Processor Message round trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input =
        \\{"operation_id":"00000000-0000-0000-0000-000000000001","tenant":"tenant-a","internal_ulid":"01ARZ3NDEKTSV4RRFFQ69G5FAV","context":null,"processor_grants":null,"body":false}
    ;
    const decoded = try decode(arena.allocator(), input);
    try std.testing.expectEqualStrings(input, try encode(arena.allocator(), &decoded));
    const prefix =
        \\{"operation_id":"00000000-0000-0000-0000-000000000001","tenant":"t","context":null,"processor_grants":null,"body":true,"internal_ulid":
    ;
    for ([_][]const u8{ "null", "42", "\"bad\"", "\"80000000000000000000000000\"" }) |bad| {
        const malformed = try std.mem.concat(arena.allocator(), u8, &.{ prefix, bad, "}" });
        try std.testing.expectError(error.InvalidULID, decode(arena.allocator(), malformed));
    }
}

test "Processor Messages require explicit Processor Grants and preserve JSON types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const header = "{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"tenant\":\"tenant-a\",\"context\":null";
    const body = ",\"body\":{\"qty\":1}}";
    var buffer: [1024]u8 = undefined;
    for ([_][]const u8{
        "null", "true", "\"A\"", "1.234567890123456789e100", "[false,42]", "{\"campaign\":\"A\"}",
    }) |json| {
        const input = try std.fmt.allocPrint(allocator, "{s},\"processor_grants\":{s}{s}", .{
            header, json, body,
        });
        const message = try decode(allocator, input);
        try std.testing.expectEqual(@as(i64, 1), message.body.object.get("qty").?.integer);
        try std.testing.expectEqualStrings(input, try encode(allocator, &message));
        try std.testing.expectEqualStrings(input, try frame(&buffer, "{\"qty\":1}", &.{
            .operation_id = message.operation_id,
            .tenant = message.tenant,
            .context = message.context,
            .processor_grants = message.processor_grants,
        }));
    }
    try std.testing.expectError(error.MissingField, decode(allocator, header ++ body));
    try std.testing.expectError(error.DuplicateField, decode(
        allocator,
        header ++ ",\"processor_grants\":{\"x\":1,\"\\u0078\":2}" ++ body,
    ));
    try std.testing.expectError(error.DuplicateField, decode(
        allocator,
        header ++ ",\"processor_grants\":true,\"processor_grants\":null" ++ body,
    ));
}

test "Processor Messages require trusted tenant and explicit Context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix = "{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"body\":true,\"processor_grants\":null";
    try std.testing.expectError(error.MissingField, decode(arena.allocator(), prefix ++ "}"));
    try std.testing.expectError(
        error.MissingField,
        decode(arena.allocator(), prefix ++ ",\"tenant\":\"tenant-a\"}"),
    );
    _ = try decode(arena.allocator(), prefix ++ ",\"tenant\":\"tenant-a\",\"context\":null}");
}

test "internal bodies accept 96 KiB including above intake limit and reject larger bodies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try allocator.alloc(u8, body_size_max - 2);
    @memset(text, 'x');
    const encoded = try encode(allocator, &.{ .operation_id = 1, .tenant = "tenant-a", .context = .null, .body = .{ .string = text } });
    const decoded = try decode(allocator, encoded);
    try std.testing.expectEqual(@as(usize, body_size_max - 2), decoded.body.string.len);
    try std.testing.expect(decoded.result_queue == null);
    const too_large = try allocator.alloc(u8, body_size_max - 1);
    @memset(too_large, 'x');
    try std.testing.expectError(error.BodyTooLarge, encode(allocator, &.{ .operation_id = 1, .tenant = "tenant-a", .context = .null, .body = .{ .string = too_large } }));
    const oversized = try std.fmt.allocPrint(allocator, "{{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":\"{s}\"}}", .{too_large});
    try std.testing.expectError(error.BodyTooLarge, decode(allocator, oversized));
}

test "messages reject ambiguous IDs duplicate keys invalid routes and legacy envelopes" {
    const cases = [_][]const u8{
        "{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":{},\"body\":true}",
        "{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":{\"a\":1,\"\\u0061\":2}}",
        "{\"operation_id\":\"00112233-4455-6677-8899-AABBCCDDEEFF\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":{}}",
        "{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":{},\"result_queue\":null}",
        "{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":{},\"result_queue\":\"\"}",
        "{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":{},\"name\":\"private\"}",
        "{\"results\":[{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"result\":true}]}",
    };
    for (cases) |input| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        if (decode(arena.allocator(), input)) |_| return error.InvalidMessageAccepted else |err| {
            try std.testing.expect(err != error.OutOfMemory);
        }
    }
}

test "message round trips an internal route without lifecycle metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input = "{\"operation_id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"tenant\":\"tenant-a\",\"context\":null,\"processor_grants\":null,\"body\":{\"x\":1},\"result_queue\":\"https://sqs.example.invalid/next\"}";
    const message = try decode(arena.allocator(), input);
    try std.testing.expectEqualStrings("https://sqs.example.invalid/next", message.result_queue.?);
    try std.testing.expectEqualStrings(input, try encode(arena.allocator(), &message));
}

// The decoded string uses both six-byte JSON escapes and literal bytes. Expected
// compact sizes are specified independently of the serializer under test.
fn test_escaped_text(allocator: Allocator, target_size: usize) ![]const u8 {
    std.debug.assert(target_size >= 2);
    const escaped_count = (target_size - 2) / 6;
    const literal_count = (target_size - 2) % 6;
    const text = try allocator.alloc(u8, escaped_count + literal_count);
    @memset(text[0..escaped_count], 0);
    @memset(text[escaped_count..], 'x');
    return text;
}

test "opaque Context values round trip through encoding and allocation-free framing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const buffer = try allocator.alloc(u8, encoded_size_max);
    for ([_][]const u8{ "null", "true", "42", "1.5", "\"é\\n\\\"\"", "[false,null]", "{\"seat\":\"a\"}" }) |json| {
        const context = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        const message: Message = .{
            .operation_id = std.math.maxInt(u128),
            .tenant = "é\"\\\n",
            .body = .{ .bool = true },
            .context = context,
            .result_queue = "https://sqs.example.invalid/\"\\é",
        };
        const encoded = try encode(allocator, &message);
        try std.testing.expectEqualStrings(encoded, try encode_into(buffer, &message));
        const framed = try frame(buffer, "true", &.{
            .operation_id = message.operation_id,
            .tenant = message.tenant,
            .context = message.context,
            .result_queue = message.result_queue,
        });
        try std.testing.expectEqualStrings(encoded, framed);
        const decoded = try decode(allocator, framed);
        try std.testing.expectEqualStrings(message.tenant, decoded.tenant);
        try std.testing.expectEqualStrings(message.result_queue.?, decoded.result_queue.?);
        try std.testing.expectEqualStrings(
            try std.json.Stringify.valueAlloc(allocator, context, .{}),
            try std.json.Stringify.valueAlloc(allocator, decoded.context, .{}),
        );
        try std.testing.expectError(
            error.WriteFailed,
            frame(buffer[0 .. framed.len - 1], "true", &.{
                .operation_id = message.operation_id,
                .tenant = message.tenant,
                .context = message.context,
                .result_queue = message.result_queue,
            }),
        );
    }
}

test "Context admission counts compact escaped JSON at exactly 4096 bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const buffer = try allocator.alloc(u8, encoded_size_max);
    for ([_]usize{ 4096, 4097 }) |size| {
        const context: std.json.Value = .{ .string = try test_escaped_text(allocator, size) };
        try std.testing.expectEqual(
            size,
            (try std.json.Stringify.valueAlloc(allocator, context, .{})).len,
        );
        const raw = try std.json.Stringify.valueAlloc(allocator, .{
            .operation_id = "00000000-0000-0000-0000-000000000001",
            .tenant = "tenant-a",
            .body = true,
            .context = context,
            .processor_grants = @as(std.json.Value, .null),
        }, .{});
        const message: Message = .{
            .operation_id = 1,
            .tenant = "tenant-a",
            .body = .{ .bool = true },
            .context = context,
        };
        const options: FrameOptions = .{
            .operation_id = 1,
            .tenant = "tenant-a",
            .context = context,
        };
        if (size == 4096) {
            _ = try decode(allocator, raw);
            try std.testing.expectEqualStrings(
                try encode(allocator, &message),
                try frame(buffer, "true", &options),
            );
        } else {
            try std.testing.expectError(error.ContextTooLarge, decode(allocator, raw));
            try std.testing.expectError(error.ContextTooLarge, encode(allocator, &message));
            try std.testing.expectError(error.ContextTooLarge, encode_into(buffer, &message));
            try std.testing.expectError(error.ContextTooLarge, frame(buffer, "true", &options));
        }
    }
}

test "trusted tenant and route enforce decoded UTF-8 byte bounds on every codec entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const buffer = try allocator.alloc(u8, encoded_size_max);
    const cases = [_]struct { tenant: []const u8, route: ?[]const u8, failure: ?anyerror }{
        .{ .tenant = "a", .route = null, .failure = null },
        .{ .tenant = std.mem.asBytes(&@as([32][2]u8, @splat("é".*))), .route = &@as([2048]u8, @splat('\"')), .failure = null },
        .{ .tenant = "", .route = null, .failure = error.InvalidTenant },
        .{ .tenant = std.mem.asBytes(&@as([32][2]u8, @splat("é".*))) ++ "a", .route = null, .failure = error.InvalidTenant },
        .{ .tenant = "\xff", .route = null, .failure = error.InvalidTenant },
        .{ .tenant = "a", .route = "", .failure = error.InvalidResultQueue },
        .{ .tenant = "a", .route = std.mem.asBytes(&@as([1024][2]u8, @splat("é".*))) ++ "a", .failure = error.InvalidResultQueue },
        .{ .tenant = "a", .route = "\xff", .failure = error.InvalidResultQueue },
        .{ .tenant = "a", .route = "a\n", .failure = error.InvalidResultQueue },
        .{ .tenant = "a", .route = "a\x7f", .failure = error.InvalidResultQueue },
    };
    for (cases) |case| {
        const message: Message = .{
            .operation_id = 0,
            .tenant = case.tenant,
            .body = .null,
            .context = .null,
            .result_queue = case.route,
        };
        const options: FrameOptions = .{
            .operation_id = 0,
            .tenant = case.tenant,
            .context = .null,
            .result_queue = case.route,
        };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, encode(allocator, &message));
            try std.testing.expectError(failure, encode_into(buffer, &message));
            try std.testing.expectError(failure, frame(buffer, "null", &options));
        } else {
            const encoded = try encode(allocator, &message);
            const decoded = try decode(allocator, encoded);
            try std.testing.expectEqualStrings(case.tenant, decoded.tenant);
            try std.testing.expectEqualStrings(encoded, try frame(buffer, "null", &options));
        }
    }
}

test "decoded metadata rejects missing fields wrong types unknown and duplicate decoded keys" {
    const prefix = "{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"body\":null,\"processor_grants\":null,";
    const invalid = [_][]const u8{
        "{\"tenant\":\"a\",\"body\":null,\"context\":null,\"processor_grants\":null}",
        "{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"tenant\":\"a\",\"context\":null,\"processor_grants\":null}",
        prefix ++ "\"context\":null}",
        prefix ++ "\"tenant\":null,\"context\":null}",
        prefix ++ "\"tenant\":42,\"context\":null}",
        prefix ++ "\"tenant\":\"\",\"context\":null}",
        prefix ++ "\"tenant\":\"" ++ &@as([65]u8, @splat('a')) ++ "\",\"context\":null}",
        prefix ++ "\"tenant\":\"a\",\"context\":null,\"\\u0074enant\":\"b\"}",
        prefix ++ "\"tenant\":\"a\",\"context\":null,\"\\u0063ontext\":null}",
        prefix ++ "\"tenant\":\"a\",\"context\":{\"a\":1,\"\\u0061\":2}}",
        prefix ++ "\"tenant\":\"a\",\"context\":null,\"hash\":null}",
        prefix ++ "\"tenant\":\"a\",\"context\":null,\"result_queue\":\"a\\u0000\"}",
        prefix ++ "\"tenant\":\"a\",\"context\":null,\"result_queue\":\"" ++ &@as([2049]u8, @splat('a')) ++ "\"}",
        prefix ++ "\"tenant\":\"a\",\"context\":null,\"result_queue\":\"a\",\"result_\\u0071ueue\":\"b\"}",
    };
    for (invalid) |input| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        if (decode(arena.allocator(), input)) |_| return error.InvalidMessageAccepted else |err| {
            try std.testing.expect(err != error.OutOfMemory);
        }
    }
}

test "maximum escaped components fit the envelope and raw input has an independent bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const body: std.json.Value = .{ .string = try test_escaped_text(allocator, 98304) };
    const context: std.json.Value = .{ .string = try test_escaped_text(allocator, 4096) };
    const grants: std.json.Value = .{ .string = try test_escaped_text(allocator, 512) };
    const message: Message = .{
        .operation_id = std.math.maxInt(u128),
        .tenant = &@as([64]u8, @splat('\x00')),
        .body = body,
        .context = context,
        .processor_grants = grants,
        .result_queue = &@as([2048]u8, @splat('\"')),
    };
    const encoded = try encode(allocator, &message);
    try std.testing.expect(encoded.len < 115328);
    const buffer = try allocator.alloc(u8, 115329);
    try std.testing.expectEqualStrings(encoded, try encode_into(buffer[0..encoded.len], &message));
    const short = buffer[0 .. encoded.len - 1];
    try std.testing.expectError(error.WriteFailed, encode_into(short, &message));
    const body_json = try std.json.Stringify.valueAlloc(allocator, body, .{});
    try std.testing.expectEqual(@as(usize, 98304), body_json.len);
    const framed = try frame(buffer, body_json, &.{
        .operation_id = message.operation_id,
        .tenant = message.tenant,
        .context = context,
        .processor_grants = grants,
        .result_queue = message.result_queue,
    });
    try std.testing.expectEqualStrings(encoded, framed);
    const decoded = try decode(allocator, framed);
    try std.testing.expectEqualStrings(message.tenant, decoded.tenant);
    try std.testing.expectEqualStrings(context.string, decoded.context.string);
    try std.testing.expectEqualStrings(grants.string, decoded.processor_grants.string);
    const oversized_body: std.json.Value = .{ .string = try test_escaped_text(allocator, 98305) };
    const raw = try std.json.Stringify.valueAlloc(allocator, .{
        .operation_id = "00000000-0000-0000-0000-000000000001",
        .tenant = "a",
        .body = oversized_body,
        .context = @as(std.json.Value, .null),
        .processor_grants = @as(std.json.Value, .null),
    }, .{});
    try std.testing.expectError(error.BodyTooLarge, decode(allocator, raw));
    try std.testing.expectError(error.BodyTooLarge, frame(
        buffer,
        try std.json.Stringify.valueAlloc(allocator, oversized_body, .{}),
        &.{ .operation_id = 1, .tenant = "a", .context = .null },
    ));
    const padded = try allocator.alloc(u8, 115329);
    @memcpy(padded[0..encoded.len], encoded);
    @memset(padded[encoded.len..], ' ');
    _ = try decode(allocator, padded[0..115328]);
    try std.testing.expectError(error.MessageTooLarge, decode(allocator, padded));
}

test "Processor Grants above 512 compact JSON bytes fail every codec entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const grants: std.json.Value = .{ .string = try test_escaped_text(allocator, 513) };
    const raw = try std.json.Stringify.valueAlloc(allocator, .{
        .operation_id = "00000000-0000-0000-0000-000000000001",
        .tenant = "a",
        .body = true,
        .context = @as(std.json.Value, .null),
        .processor_grants = grants,
    }, .{});
    try std.testing.expectError(error.ProcessorGrantsTooLarge, decode(allocator, raw));
    try std.testing.expectError(error.ProcessorGrantsTooLarge, encode(allocator, &.{
        .operation_id = 1,
        .tenant = "a",
        .body = .{ .bool = true },
        .context = .null,
        .processor_grants = grants,
    }));
    var buffer: [1024]u8 = undefined;
    try std.testing.expectError(error.ProcessorGrantsTooLarge, frame(&buffer, "true", &.{
        .operation_id = 1,
        .tenant = "a",
        .context = .null,
        .processor_grants = grants,
    }));
}

test "Processor Message values enforce 32 nested containers at every codec entry point" {
    const fits = &@as([32]u8, @splat('[')) ++ "\"escaped \\\" [ {\"" ++ &@as([32]u8, @splat(']'));
    const deep = "{\"nested\":" ++ fits ++ "}";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct {
        body: []const u8,
        context: []const u8,
        grants: []const u8,
        failure: ?anyerror = null,
    }{
        .{ .body = fits, .context = fits, .grants = fits },
        .{ .body = deep, .context = "null", .grants = "null", .failure = error.BodyTooLarge },
        .{ .body = "null", .context = deep, .grants = "null", .failure = error.ContextTooLarge },
        .{ .body = "null", .context = "null", .grants = deep, .failure = error.ProcessorGrantsTooLarge },
    };
    var buffer: [1024]u8 = undefined;
    for (cases) |case| {
        const raw = try std.fmt.allocPrint(allocator, "{{\"operation_id\":\"00000000-0000-0000-0000-000000000001\",\"tenant\":\"a\"," ++
            "\"context\":{s},\"processor_grants\":{s},\"body\":{s}}}", .{ case.context, case.grants, case.body });
        const options: FrameOptions = .{
            .operation_id = 1,
            .tenant = "a",
            .context = try std.json.parseFromSliceLeaky(std.json.Value, allocator, case.context, .{}),
            .processor_grants = try std.json.parseFromSliceLeaky(std.json.Value, allocator, case.grants, .{}),
        };
        const message: Message = .{
            .operation_id = options.operation_id,
            .tenant = options.tenant,
            .body = try std.json.parseFromSliceLeaky(std.json.Value, allocator, case.body, .{}),
            .context = options.context,
            .processor_grants = options.processor_grants,
        };
        if (case.failure) |failure| {
            try std.testing.expectError(failure, decode(allocator, raw));
            try std.testing.expectError(failure, encode(allocator, &message));
            try std.testing.expectError(failure, frame(&buffer, case.body, &options));
        } else {
            const decoded = try decode(allocator, raw);
            try std.testing.expectEqualStrings(raw, try encode(allocator, &decoded));
            try std.testing.expectEqualStrings(raw, try frame(&buffer, case.body, &options));
        }
    }
}
