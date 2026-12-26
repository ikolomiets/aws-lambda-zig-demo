const std = @import("std");

const Allocator = std.mem.Allocator;
const JSONValue = std.json.Value;

pub const UnixSeconds = i64;
pub const body_size_max = 4096;
pub const result_size_max = 24 * body_size_max;
pub const name_size_max = 64;
pub const tenant_size_max = 64;
pub const output_size_max = body_size_max + result_size_max + 2048;
pub const ttl_seconds: UnixSeconds = 24 * 60 * 60;
pub const uuid_string_size = 36;
const hash_string_size = 64;

comptime {
    std.debug.assert(body_size_max == 4096);
    std.debug.assert(result_size_max == 98304);
    std.debug.assert(output_size_max > body_size_max + result_size_max);
    std.debug.assert(ttl_seconds == 86_400);
    std.debug.assert(uuid_string_size == 36);
    std.debug.assert(hash_string_size == 2 * 32);
}

pub const StateTag = enum {
    submitted,
    completed,
};

pub const Completion = union(enum) {
    success: std.json.Value,
    failure: std.json.Value,

    pub fn jsonStringify(completion: Completion, json: anytype) !void {
        try json.beginObject();
        try json.objectField("type");
        switch (completion) {
            .success => try json.write("SUCCESS"),
            .failure => try json.write("FAILURE"),
        }
        try json.objectField("payload");
        switch (completion) {
            .success => |payload| try json.write(payload),
            .failure => |payload| try json.write(payload),
        }
        try json.endObject();
    }
};

pub const State = union(enum) {
    submitted,
    completed: Completion,
};

/// Parses the uppercase representation shared by JSON and persistent storage.
pub fn stateTagFromString(value: []const u8) !StateTag {
    if (std.mem.eql(u8, value, "SUBMITTED")) return .submitted;
    if (std.mem.eql(u8, value, "COMPLETED")) return .completed;
    return error.InvalidState;
}

/// Returns the uppercase representation shared by JSON and persistent storage.
pub fn stateTagToString(state_tag: StateTag) []const u8 {
    return switch (state_tag) {
        .submitted => "SUBMITTED",
        .completed => "COMPLETED",
    };
}

/// Reports whether the state tag requires a non-null result.
pub fn stateTagIsTerminal(state_tag: StateTag) bool {
    return switch (state_tag) {
        .completed => true,
        .submitted => false,
    };
}

/// Validates the only mutable lifecycle: submitted may refresh or complete once.
pub fn validateStateTransition(current: *const State, replacement: *const State) !void {
    switch (current.*) {
        .submitted => switch (replacement.*) {
            .submitted, .completed => {},
        },
        .completed => return error.InvalidTransition,
    }
}

pub const Operation = struct {
    id: u128,
    /// Zero represents an Operation without an assigned Internal ULID.
    internal_ulid: u128 = 0,
    tenant: []const u8,
    name: []const u8,
    body: ?JSONValue = null,
    state: State,
    /// Callers must update both timestamps together for every Operation update.
    last_updated: ?UnixSeconds = null,
    /// DynamoDB may delete this Operation after this Unix timestamp.
    expires_at: ?UnixSeconds = null,
    hash: ?[32]u8 = null,
};

const InputFields = struct {
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    body: ?[]const u8 = null,
    state: ?[]const u8 = null,
};

const OutputFields = struct {
    id: ?[]const u8 = null,
    tenant: ?[]const u8 = null,
    name: ?[]const u8 = null,
    body: ?[]const u8 = null,
    state: ?[]const u8 = null,
    last_updated: ?[]const u8 = null,
    expires_at: ?[]const u8 = null,
    result: ?[]const u8 = null,
    hash: ?[]const u8 = null,
};

const CompletionFields = struct {
    type: ?[]const u8 = null,
    payload: ?[]const u8 = null,
};

/// Parses the input view into values owned by the lifetime arena.
pub fn parseInputJSON(
    arena: Allocator,
    input_json: []const u8,
    options: struct {
        tenant: []const u8,
        now: UnixSeconds,
    },
) !Operation {
    try validateTenant(options.tenant);
    const tenant = try arena.dupe(u8, options.tenant);
    const fields = try scanInputFields(arena, input_json);
    const id_json = fields.id orelse return error.MissingField;
    const name_json = fields.name orelse return error.MissingField;
    const body_json = fields.body orelse return error.MissingField;

    const id_string = try parseJSONString(arena, id_json);
    const id = try uuidFromString(id_string);
    const name = try parseJSONString(arena, name_json);
    try validateName(name);

    if (fields.state) |state_json| {
        _ = try parseInputStateTag(arena, state_json);
    }
    if (body_json.len > body_size_max) return error.BodyTooLarge;
    const body = try parseJSONValue(arena, body_json);
    const hash = try operationHash(tenant, name, &body);
    const expires_at = try expires_at_from_last_updated(options.now);

    return .{
        .id = id,
        .tenant = tenant,
        .name = name,
        .body = body,
        .state = .submitted,
        .last_updated = options.now,
        .expires_at = expires_at,
        .hash = hash,
    };
}

/// Parses the complete output view into values owned by the lifetime arena.
pub fn parseOutputJSON(arena: Allocator, output_json: []const u8) !Operation {
    return parseOutput(arena, output_json, null);
}

pub const OutputObservation = struct {
    view: Operation,
    /// When present, the view holds identity and metadata for a claimed terminal state.
    invalid_result: ?anyerror = null,
};

pub fn parseOutputObservation(arena: Allocator, output_json: []const u8) !OutputObservation {
    var invalid_result: ?anyerror = null;
    const view = try parseOutput(arena, output_json, &invalid_result);
    return .{ .view = view, .invalid_result = invalid_result };
}

fn parseOutput(arena: Allocator, output_json: []const u8, invalid_result: ?*?anyerror) !Operation {
    if (output_json.len > output_size_max) return error.OutputTooLarge;
    const fields = try scanOutputFields(arena, output_json);
    const id_text = try parseJSONString(arena, fields.id orelse return error.MissingField);
    const id = try uuidFromString(id_text);
    var id_buffer: [uuid_string_size]u8 = undefined;
    if (!std.mem.eql(u8, id_text, uuidToString(id, &id_buffer))) {
        return error.InvalidUUID;
    }
    const tenant = try parseJSONString(arena, fields.tenant orelse return error.MissingField);
    const name = try parseJSONString(arena, fields.name orelse return error.MissingField);
    const state_text = try parseJSONString(arena, fields.state orelse return error.MissingField);
    const hash_text = try parseJSONString(arena, fields.hash orelse return error.MissingField);

    const body = if (fields.body) |body_json| body: {
        if (body_json.len > body_size_max) return error.BodyTooLarge;
        break :body try parseJSONValue(arena, body_json);
    } else null;
    const state_tag = try stateTagFromString(state_text);
    const state: State = switch (state_tag) {
        .submitted => state: {
            if (fields.result != null) return error.UnexpectedResult;
            break :state .submitted;
        },
        .completed => state: {
            const completion = if (fields.result) |result_json|
                parseCompletionJSON(arena, result_json)
            else
                error.MissingResult;
            break :state .{ .completed = completion catch |err| {
                if (err == error.OutOfMemory) return err;
                const invalid = invalid_result orelse return err;
                invalid.* = err;
                break :state .submitted;
            } };
        },
    };
    const parsed: Operation = .{
        .id = id,
        .tenant = tenant,
        .name = name,
        .body = body,
        .state = state,
        .last_updated = try parseJSONInteger(
            arena,
            fields.last_updated orelse return error.MissingField,
        ),
        .expires_at = try parseJSONInteger(
            arena,
            fields.expires_at orelse return error.MissingField,
        ),
        .hash = try hashFromString(hash_text),
    };
    try validateView(&parsed);
    return parsed;
}

/// Computes the fixed DynamoDB expiration timestamp for an Operation update.
pub fn expires_at_from_last_updated(last_updated: UnixSeconds) !UnixSeconds {
    const expires_at = std.math.add(
        UnixSeconds,
        last_updated,
        ttl_seconds,
    ) catch return error.InvalidExpiresAt;
    if (expires_at <= last_updated) return error.InvalidExpiresAt;
    std.debug.assert(expires_at > last_updated);
    std.debug.assert(expires_at - last_updated == ttl_seconds);
    return expires_at;
}

/// Parses a bounded completion envelope into values owned by the lifetime arena.
pub fn parseCompletionJSON(arena: Allocator, input_json: []const u8) !Completion {
    if (input_json.len > result_size_max) return error.ResultTooLarge;
    const fields = try scanCompletionFields(arena, input_json);
    const type_json = fields.type orelse return error.MissingField;
    const payload_json = fields.payload orelse return error.MissingField;
    const type_name = try parseJSONString(arena, type_json);
    const payload = try parseJSONValue(arena, payload_json);
    if (payload == .null) return error.MissingResult;

    const completion: Completion = completion: {
        if (std.mem.eql(u8, type_name, "SUCCESS")) {
            break :completion .{ .success = payload };
        }
        if (std.mem.eql(u8, type_name, "FAILURE")) {
            break :completion .{ .failure = payload };
        }
        return error.InvalidCompletionType;
    };
    _ = try completionEncodedSize(&completion);
    return completion;
}

/// Measures the complete canonical envelope without a Result-sized stack buffer.
pub fn completionEncodedSize(completion: *const Completion) !usize {
    switch (completion.*) {
        .success, .failure => |payload| if (payload == .null) return error.MissingResult,
    }
    var buffer: [256]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&buffer);
    try writeCompletionJSONToWriter(&counter.writer, completion);
    const size = counter.fullCount();
    if (size > result_size_max) return error.ResultTooLarge;
    return @intCast(size);
}

/// Serializes a completion into a compact, canonical, bounded envelope.
pub fn writeCompletionJSON(
    buffer: *[result_size_max]u8,
    completion: *const Completion,
) ![]const u8 {
    switch (completion.*) {
        .success => |payload| if (payload == .null) return error.MissingResult,
        .failure => |payload| if (payload == .null) return error.MissingResult,
    }
    var writer: std.Io.Writer = .fixed(buffer);
    writeCompletionJSONToWriter(&writer, completion) catch return error.ResultTooLarge;
    std.debug.assert(writer.buffered().len > 0);
    std.debug.assert(writer.buffered().len <= result_size_max);
    return writer.buffered();
}

/// Returns the persistent state tag represented by a state.
pub fn stateTag(state: *const State) StateTag {
    return switch (state.*) {
        .submitted => .submitted,
        .completed => .completed,
    };
}

/// Returns the tagged completion envelope when the operation is complete.
pub fn stateCompletion(state: *const State) ?*const Completion {
    return switch (state.*) {
        .submitted => null,
        .completed => |*completion| completion,
    };
}

/// Writes the Operation view while preserving body and completion Values when present.
pub fn writeOutputJSON(
    writer: *std.Io.Writer,
    operation: *const Operation,
) !void {
    try validateView(operation);
    const state_tag = stateTag(&operation.state);
    const last_updated = operation.last_updated.?;
    const expires_at = operation.expires_at.?;
    const hash = operation.hash.?;
    var id_buffer: [uuid_string_size]u8 = undefined;
    const id = uuidToString(operation.id, &id_buffer);
    const hash_hex = std.fmt.bytesToHex(hash, .lower);

    var json: std.json.Stringify = .{
        .writer = writer,
        .options = .{},
    };
    try json.beginObject();
    try json.objectField("id");
    try json.write(id);
    try json.objectField("tenant");
    try json.write(operation.tenant);
    try json.objectField("name");
    try json.write(operation.name);
    if (operation.body) |body| {
        try json.objectField("body");
        try json.write(body);
    }
    try json.objectField("state");
    try json.write(stateTagToString(state_tag));
    try json.objectField("last_updated");
    try json.write(last_updated);
    try json.objectField("expires_at");
    try json.write(expires_at);
    if (stateCompletion(&operation.state)) |completion| {
        try json.objectField("result");
        try json.write(completion.*);
    }
    try json.objectField("hash");
    try json.write(&hash_hex);
    try json.endObject();
}

/// Checks the invariants required before mapping an operation to a persistent entity.
pub fn validatePersistent(operation: *const Operation) !void {
    if (operation.body != null) return error.UnexpectedBody;
    try validateView(operation);
}

/// Converts the canonical hyphenated UUID representation to its numeric representation.
pub fn uuidFromString(uuid: []const u8) !u128 {
    if (uuid.len != uuid_string_size) return error.InvalidUUID;

    var value: u128 = 0;
    var digit_count: u8 = 0;
    for (uuid, 0..) |character, index| {
        if (uuidHyphenIndex(index)) {
            if (character != '-') return error.InvalidUUID;
            continue;
        }
        const digit = std.fmt.charToDigit(character, 16) catch return error.InvalidUUID;
        value = (value << 4) | digit;
        digit_count += 1;
    }
    std.debug.assert(digit_count == 32);
    std.debug.assert(value <= std.math.maxInt(u128));
    return value;
}

/// Converts a numeric UUID to a lowercase canonical hyphenated representation.
pub fn uuidToString(id: u128, buffer: *[uuid_string_size]u8) []const u8 {
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u128, &bytes, id, .big);
    const hex = std.fmt.bytesToHex(bytes, .lower);

    @memcpy(buffer[0..8], hex[0..8]);
    buffer[8] = '-';
    @memcpy(buffer[9..13], hex[8..12]);
    buffer[13] = '-';
    @memcpy(buffer[14..18], hex[12..16]);
    buffer[18] = '-';
    @memcpy(buffer[19..23], hex[16..20]);
    buffer[23] = '-';
    @memcpy(buffer[24..36], hex[20..32]);

    std.debug.assert(buffer.len == uuid_string_size);
    std.debug.assert(buffer[8] == '-');
    return buffer;
}

fn scanInputFields(arena: Allocator, input_json: []const u8) !InputFields {
    var scanner = std.json.Scanner.initCompleteInput(arena, input_json);
    defer scanner.deinit();

    const first = scanner.next() catch |err| return jsonError(err);
    if (first != .object_begin) return error.InvalidJSON;

    var fields: InputFields = .{};
    var field_count: u8 = 0;
    while (true) {
        const token = scanner.nextAllocMax(
            arena,
            .alloc_always,
            input_json.len,
        ) catch |err| return jsonError(err);
        if (token == .object_end) break;
        const field_name = switch (token) {
            .allocated_string => |value| value,
            else => return error.InvalidJSON,
        };
        const value_start = try jsonValueStart(input_json, scanner.cursor);
        try scannerSkipValue(&scanner);
        const value_json = input_json[value_start..scanner.cursor];
        try setInputField(&fields, field_name, value_json);
        field_count += 1;
        std.debug.assert(field_count <= 4);
    }
    const last = scanner.next() catch |err| return jsonError(err);
    if (last != .end_of_document) return error.InvalidJSON;
    return fields;
}

fn scanCompletionFields(arena: Allocator, input_json: []const u8) !CompletionFields {
    var scanner = std.json.Scanner.initCompleteInput(arena, input_json);
    defer scanner.deinit();

    const first = scanner.next() catch |err| return jsonError(err);
    if (first != .object_begin) return error.InvalidJSON;

    var fields: CompletionFields = .{};
    var field_count: u8 = 0;
    while (true) {
        const token = scanner.nextAllocMax(
            arena,
            .alloc_always,
            input_json.len,
        ) catch |err| return jsonError(err);
        if (token == .object_end) break;
        const field_name = switch (token) {
            .allocated_string => |value| value,
            else => return error.InvalidJSON,
        };
        const value_start = try jsonValueStart(input_json, scanner.cursor);
        try scannerSkipValue(&scanner);
        const value_json = input_json[value_start..scanner.cursor];
        try setCompletionField(&fields, field_name, value_json);
        field_count += 1;
        std.debug.assert(field_count <= 2);
    }
    const last = scanner.next() catch |err| return jsonError(err);
    if (last != .end_of_document) return error.InvalidJSON;
    return fields;
}

fn scanOutputFields(arena: Allocator, output_json: []const u8) !OutputFields {
    var scanner = std.json.Scanner.initCompleteInput(arena, output_json);
    defer scanner.deinit();

    const first = scanner.next() catch |err| return jsonError(err);
    if (first != .object_begin) return error.InvalidJSON;

    var fields: OutputFields = .{};
    var field_count: u8 = 0;
    while (true) {
        const token = scanner.nextAllocMax(
            arena,
            .alloc_always,
            output_json.len,
        ) catch |err| return jsonError(err);
        if (token == .object_end) break;
        const field_name = switch (token) {
            .allocated_string => |value| value,
            else => return error.InvalidJSON,
        };
        const value_start = try jsonValueStart(output_json, scanner.cursor);
        try scannerSkipValue(&scanner);
        const value_json = output_json[value_start..scanner.cursor];
        try setOutputField(&fields, field_name, value_json);
        field_count += 1;
        std.debug.assert(field_count <= 9);
    }
    const last = scanner.next() catch |err| return jsonError(err);
    if (last != .end_of_document) return error.InvalidJSON;
    return fields;
}

fn setOutputField(
    fields: *OutputFields,
    field_name: []const u8,
    value_json: []const u8,
) !void {
    if (std.mem.eql(u8, field_name, "id")) {
        if (fields.id != null) return error.DuplicateField;
        fields.id = value_json;
    } else if (std.mem.eql(u8, field_name, "tenant")) {
        if (fields.tenant != null) return error.DuplicateField;
        fields.tenant = value_json;
    } else if (std.mem.eql(u8, field_name, "name")) {
        if (fields.name != null) return error.DuplicateField;
        fields.name = value_json;
    } else if (std.mem.eql(u8, field_name, "body")) {
        if (fields.body != null) return error.DuplicateField;
        fields.body = value_json;
    } else if (std.mem.eql(u8, field_name, "state")) {
        if (fields.state != null) return error.DuplicateField;
        fields.state = value_json;
    } else if (std.mem.eql(u8, field_name, "last_updated")) {
        if (fields.last_updated != null) return error.DuplicateField;
        fields.last_updated = value_json;
    } else if (std.mem.eql(u8, field_name, "expires_at")) {
        if (fields.expires_at != null) return error.DuplicateField;
        fields.expires_at = value_json;
    } else if (std.mem.eql(u8, field_name, "result")) {
        if (fields.result != null) return error.DuplicateField;
        fields.result = value_json;
    } else if (std.mem.eql(u8, field_name, "hash")) {
        if (fields.hash != null) return error.DuplicateField;
        fields.hash = value_json;
    } else {
        return error.UnknownField;
    }
}

fn setInputField(
    fields: *InputFields,
    field_name: []const u8,
    value_json: []const u8,
) !void {
    if (std.mem.eql(u8, field_name, "id")) {
        if (fields.id != null) return error.DuplicateField;
        fields.id = value_json;
    } else if (std.mem.eql(u8, field_name, "name")) {
        if (fields.name != null) return error.DuplicateField;
        fields.name = value_json;
    } else if (std.mem.eql(u8, field_name, "body")) {
        if (fields.body != null) return error.DuplicateField;
        fields.body = value_json;
    } else if (std.mem.eql(u8, field_name, "state")) {
        if (fields.state != null) return error.DuplicateField;
        fields.state = value_json;
    } else if (std.mem.eql(u8, field_name, "tenant")) {
        return error.ForbiddenField;
    } else if (std.mem.eql(u8, field_name, "result")) {
        return error.ForbiddenField;
    } else if (std.mem.eql(u8, field_name, "hash")) {
        return error.ForbiddenField;
    } else if (std.mem.eql(u8, field_name, "last_updated")) {
        return error.ForbiddenField;
    } else if (std.mem.eql(u8, field_name, "expires_at")) {
        return error.ForbiddenField;
    } else {
        return error.UnknownField;
    }
}

fn setCompletionField(
    fields: *CompletionFields,
    field_name: []const u8,
    value_json: []const u8,
) !void {
    if (std.mem.eql(u8, field_name, "type")) {
        if (fields.type != null) return error.DuplicateField;
        fields.type = value_json;
    } else if (std.mem.eql(u8, field_name, "payload")) {
        if (fields.payload != null) return error.DuplicateField;
        fields.payload = value_json;
    } else {
        return error.UnknownField;
    }
}

fn jsonValueStart(input_json: []const u8, cursor_after_key: usize) !usize {
    // Inspect without advancing the scanner so that the original value bytes remain addressable.
    var cursor = cursor_after_key;
    while (cursor < input_json.len) : (cursor += 1) {
        if (!jsonWhitespace(input_json[cursor])) break;
    }
    if (cursor == input_json.len) return error.InvalidJSON;
    if (input_json[cursor] != ':') return error.InvalidJSON;
    cursor += 1;
    while (cursor < input_json.len) : (cursor += 1) {
        if (!jsonWhitespace(input_json[cursor])) break;
    }
    if (cursor == input_json.len) return error.InvalidJSON;
    return cursor;
}

fn scannerSkipValue(scanner: *std.json.Scanner) !void {
    const token_type = scanner.peekNextTokenType() catch |err| return jsonError(err);
    switch (token_type) {
        .object_end, .array_end, .end_of_document => return error.InvalidJSON,
        else => {},
    }
    scanner.skipValue() catch |err| return jsonError(err);
}

fn parseJSONString(arena: Allocator, json: []const u8) ![]const u8 {
    return std.json.parseFromSliceLeaky([]const u8, arena, json, .{
        .allocate = .alloc_always,
        .max_value_len = json.len,
    }) catch |err| return jsonError(err);
}

fn parseJSONInteger(arena: Allocator, json: []const u8) !UnixSeconds {
    return std.json.parseFromSliceLeaky(UnixSeconds, arena, json, .{
        .max_value_len = json.len,
    }) catch |err| return jsonError(err);
}

fn parseInputStateTag(arena: Allocator, state_json: []const u8) !StateTag {
    const state_string = try parseJSONString(arena, state_json);
    const state_tag = try stateTagFromString(state_string);
    if (state_tag != .submitted) return error.InvalidState;
    return state_tag;
}

pub fn operationHash(tenant: []const u8, name: []const u8, body: *const JSONValue) ![32]u8 {
    var hash_buffer: [64]u8 = undefined;
    var hashing: std.Io.Writer.Hashing(std.crypto.hash.Blake3) = .init(&hash_buffer);
    try hashEnvelopeWrite(&hashing.writer, tenant, name, body);
    try hashing.writer.flush();
    var hash: [32]u8 = undefined;
    hashing.hasher.final(&hash);
    return hash;
}

pub fn verifyHash(source: *const Operation, expected: []const u8) bool {
    const source_hash = source.hash orelse return false;
    if (expected.len != source_hash.len) return false;
    return std.mem.eql(u8, &source_hash, expected);
}

fn hashEnvelopeWrite(
    writer: *std.Io.Writer,
    tenant: []const u8,
    name: []const u8,
    body: *const JSONValue,
) !void {
    var json: std.json.Stringify = .{
        .writer = writer,
        .options = .{},
    };
    try json.beginObject();
    try json.objectField("tenant");
    try json.write(tenant);
    try json.objectField("name");
    try json.write(name);
    try json.objectField("body");
    try json.write(body.*);
    try json.endObject();
}

fn writeCompletionJSONToWriter(
    writer: *std.Io.Writer,
    completion: *const Completion,
) !void {
    var json: std.json.Stringify = .{
        .writer = writer,
        .options = .{},
    };
    try json.write(completion.*);
}

fn parseJSONValue(arena: Allocator, json: []const u8) !JSONValue {
    return std.json.parseFromSliceLeaky(JSONValue, arena, json, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
        .max_value_len = json.len,
        .parse_numbers = true,
    }) catch |err| return jsonError(err);
}

fn hashFromString(value: []const u8) ![32]u8 {
    if (value.len != hash_string_size) return error.InvalidHash;
    for (value) |character| {
        if (character >= '0' and character <= '9') continue;
        if (character >= 'a' and character <= 'f') continue;
        return error.InvalidHash;
    }
    var hash: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&hash, value) catch return error.InvalidHash;
    return hash;
}

fn validateView(operation: *const Operation) !void {
    try validateTenant(operation.tenant);
    try validateName(operation.name);
    if (operation.body) |*body| try validateBodySize(body);
    const last_updated = operation.last_updated orelse return error.MissingLastUpdated;
    const expires_at = operation.expires_at orelse return error.MissingExpiresAt;
    const expected_expires_at = try expires_at_from_last_updated(last_updated);
    if (expires_at != expected_expires_at) return error.InvalidExpiresAt;
    if (operation.hash == null) return error.MissingHash;
    if (stateCompletion(&operation.state)) |completion| {
        _ = try completionEncodedSize(completion);
    }
}

fn validateBodySize(body: *const JSONValue) !void {
    var count_buffer: [256]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&count_buffer);
    try std.json.Stringify.value(body.*, .{}, &counter.writer);
    if (counter.fullCount() > body_size_max) return error.BodyTooLarge;
}

/// Validates server-owned tenant metadata at every ingress and storage boundary.
pub fn validateTenant(tenant: []const u8) !void {
    if (tenant.len == 0) return error.InvalidTenant;
    if (tenant.len > tenant_size_max) return error.InvalidTenant;
    if (!std.unicode.utf8ValidateSlice(tenant)) return error.InvalidTenant;
    std.debug.assert(tenant.len > 0);
    std.debug.assert(tenant.len <= tenant_size_max);
}

fn validateName(name: []const u8) !void {
    if (name.len == 0) return error.InvalidName;
    if (name.len > name_size_max) return error.InvalidName;
    if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidName;
    std.debug.assert(name.len > 0);
    std.debug.assert(name.len <= name_size_max);
}

fn uuidHyphenIndex(index: usize) bool {
    if (index == 8) return true;
    if (index == 13) return true;
    if (index == 18) return true;
    return index == 23;
}

fn jsonWhitespace(character: u8) bool {
    if (character == ' ') return true;
    if (character == '\t') return true;
    if (character == '\n') return true;
    return character == '\r';
}

fn jsonError(err: anyerror) error{ OutOfMemory, InvalidJSON } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJSON,
    };
}

const test_uuid = "00112233-4455-6677-8899-aabbccddeeff";
const test_tenant = "tenant-a";
const test_now: UnixSeconds = 1_700_000_000;

fn parseTestInput(arena: Allocator, input_json: []const u8, now: UnixSeconds) !Operation {
    return parseInputJSON(arena, input_json, .{
        .tenant = test_tenant,
        .now = now,
    });
}

fn testInput(
    allocator: Allocator,
    name: []const u8,
    body: []const u8,
    state: ?[]const u8,
) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try output.writer.writeAll("{\"id\":\"");
    try output.writer.writeAll(test_uuid);
    try output.writer.writeAll("\",\"name\":");
    try std.json.Stringify.value(name, .{}, &output.writer);
    try output.writer.writeAll(",\"body\":");
    try output.writer.writeAll(body);
    if (state) |value| {
        try output.writer.writeAll(",\"state\":");
        try std.json.Stringify.value(value, .{}, &output.writer);
    }
    try output.writer.writeByte('}');
    std.debug.assert(output.written().len > body.len);
    std.debug.assert(output.written().len > name.len);
    return output.toOwnedSlice();
}

fn testOutput(operation: *const Operation) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer output.deinit();
    try writeOutputJSON(&output.writer, operation);
    std.debug.assert(output.written().len > operation.name.len);
    std.debug.assert(output.written().len > 0);
    return output.toOwnedSlice();
}

fn expectValueJSON(expected: []const u8, value: *const JSONValue) !void {
    var buffer: [result_size_max]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try std.json.Stringify.value(value.*, .{}, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

fn testCompletionInput(
    allocator: Allocator,
    type_name: []const u8,
    payload_json: []const u8,
) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try output.writer.writeAll("{\"type\":");
    try std.json.Stringify.value(type_name, .{}, &output.writer);
    try output.writer.writeAll(",\"payload\":");
    try output.writer.writeAll(payload_json);
    try output.writer.writeByte('}');
    std.debug.assert(output.written().len > payload_json.len);
    return output.toOwnedSlice();
}

fn expectCompletionJSON(expected: []const u8, completion: *const Completion) !void {
    var buffer: [result_size_max]u8 = undefined;
    try std.testing.expectEqualStrings(
        expected,
        try writeCompletionJSON(&buffer, completion),
    );
}

test "persistent state tag parsing formatting and terminal classification are exhaustive" {
    const state_tags = [_]StateTag{
        .submitted,
        .completed,
    };
    const names = [_][]const u8{
        "SUBMITTED",
        "COMPLETED",
    };
    for (state_tags, names, 0..) |state_tag, name, index| {
        try std.testing.expectEqualStrings(name, stateTagToString(state_tag));
        try std.testing.expectEqual(state_tag, try stateTagFromString(name));
        try std.testing.expectEqual(index == 1, stateTagIsTerminal(state_tag));
    }

    try std.testing.expectError(error.InvalidState, stateTagFromString("submitted"));
    try std.testing.expectError(error.InvalidState, stateTagFromString("completed"));
    try std.testing.expectError(error.InvalidState, stateTagFromString("UNKNOWN"));
    try std.testing.expectError(error.InvalidState, stateTagFromString(""));
}

test "all state transitions enforce immutable completion" {
    const states = [_]State{
        .submitted,
        .{ .completed = .{ .success = .{ .bool = true } } },
        .{ .completed = .{ .failure = .{ .bool = false } } },
    };
    for (&states) |*current| {
        for (&states) |*replacement| {
            const allowed = current.* == .submitted;
            if (allowed) {
                try validateStateTransition(current, replacement);
            } else {
                try std.testing.expectError(
                    error.InvalidTransition,
                    validateStateTransition(current, replacement),
                );
            }
        }
    }
}

test "states map exhaustively to state tags and optional completions" {
    const states = [_]State{
        .submitted,
        .{ .completed = .{ .success = .{ .bool = true } } },
        .{ .completed = .{ .failure = .{ .bool = false } } },
    };
    for (&states, 0..) |*state, index| {
        const expected_state_tag: StateTag = if (index == 0) .submitted else .completed;
        try std.testing.expectEqual(expected_state_tag, stateTag(state));
        try std.testing.expectEqual(index != 0, stateCompletion(state) != null);
    }
}

test "UUID conversion is symmetric and output is lowercase" {
    const id = try uuidFromString("00112233-4455-6677-8899-AABBCCDDEEFF");
    var buffer: [uuid_string_size]u8 = undefined;
    try std.testing.expectEqualStrings(test_uuid, uuidToString(id, &buffer));
    try std.testing.expectEqual(id, try uuidFromString(uuidToString(id, &buffer)));

    try std.testing.expectError(error.InvalidUUID, uuidFromString("00112233"));
    try std.testing.expectError(
        error.InvalidUUID,
        uuidFromString("001122334455-6677-8899-aabbccddeeff"),
    );
    try std.testing.expectError(
        error.InvalidUUID,
        uuidFromString("00112233-4455-6677-8899-aabbccddeezz"),
    );
}

test "input parses an arena-owned body Value and defaults state" {
    const input = try testInput(
        std.testing.allocator,
        "echo",
        "{ \"message\" : \"hello\" }",
        null,
    );
    defer std.testing.allocator.free(input);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const operation = try parseTestInput(
        arena.allocator(),
        input,
        test_now,
    );
    try std.testing.expectEqualStrings(test_tenant, operation.tenant);
    try std.testing.expectEqualStrings("echo", operation.name);
    try expectValueJSON("{\"message\":\"hello\"}", &operation.body.?);
    try std.testing.expect(operation.state == .submitted);
    try std.testing.expectEqual(test_now, operation.last_updated.?);
    try std.testing.expectEqual(test_now + ttl_seconds, operation.expires_at.?);
    try std.testing.expect(operation.hash != null);
}

test "hash verification requires an exact present 32-byte match" {
    const hash = @as([32]u8, @splat(0xAB));
    var source: Operation = .{
        .id = 1,
        .tenant = "tenant",
        .name = "name",
        .state = .submitted,
        .hash = hash,
    };

    try std.testing.expect(verifyHash(&source, &hash));

    var mismatched = hash;
    mismatched[0] ^= 1;
    try std.testing.expect(!verifyHash(&source, &mismatched));
    try std.testing.expect(!verifyHash(&source, hash[0 .. hash.len - 1]));

    const oversized = @as([33]u8, @splat(0xAB));
    try std.testing.expect(!verifyHash(&source, &oversized));

    source.hash = null;
    try std.testing.expect(!verifyHash(&source, &hash));
}

test "input copies validated tenant metadata into the Operation arena" {
    const input = try testInput(std.testing.allocator, "echo", "null", null);
    defer std.testing.allocator.free(input);
    var tenant = [_]u8{ 't', 'e', 'n', 'a', 'n', 't' };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const parsed = try parseInputJSON(arena.allocator(), input, .{
        .tenant = &tenant,
        .now = test_now,
    });
    tenant[0] = 'X';
    try std.testing.expectEqualStrings("tenant", parsed.tenant);
    try std.testing.expectEqualStrings("Xenant", &tenant);
}

test "tenant validation enforces UTF-8 byte boundaries" {
    const valid = [_][]const u8{
        "a",
        &@as([tenant_size_max]u8, @splat('a')),
        std.mem.asBytes(&@as([tenant_size_max / 2][2]u8, @splat("é".*))),
    };
    for (valid) |tenant| try validateTenant(tenant);

    const invalid = [_][]const u8{
        "",
        &@as([tenant_size_max + 1]u8, @splat('a')),
        (std.mem.asBytes(&@as([tenant_size_max / 2][2]u8, @splat("é".*)))) ++ "a",
        &.{0xFF},
    };
    for (invalid) |tenant| {
        try std.testing.expectError(error.InvalidTenant, validateTenant(tenant));
    }
}

test "body accepts exactly 4096 serialized bytes" {
    var body: [body_size_max]u8 = undefined;
    body[0] = '"';
    @memset(body[1 .. body.len - 1], 'a');
    body[body.len - 1] = '"';
    const input = try testInput(std.testing.allocator, "boundary", &body, null);
    defer std.testing.allocator.free(input);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const operation = try parseTestInput(
        arena.allocator(),
        input,
        test_now,
    );
    try std.testing.expect(operation.body.? == .string);
    try std.testing.expectEqual(@as(usize, body_size_max - 2), operation.body.?.string.len);
}

test "body rejects more than 4096 serialized bytes and invalid JSON" {
    var body: [body_size_max + 1]u8 = undefined;
    body[0] = '"';
    @memset(body[1 .. body.len - 1], 'a');
    body[body.len - 1] = '"';
    const oversized = try testInput(std.testing.allocator, "boundary", &body, null);
    defer std.testing.allocator.free(oversized);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(
        error.BodyTooLarge,
        parseTestInput(arena.allocator(), oversized, test_now),
    );
    try std.testing.expectError(
        error.InvalidJSON,
        parseTestInput(
            arena.allocator(),
            "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"name\":\"x\",\"body\":[}",
            test_now,
        ),
    );
}

test "normalized hash matches the documented BLAKE3-256 digest" {
    const input = try testInput(
        std.testing.allocator,
        "echo",
        "{\"message\":\"hello\",\"count\":2}",
        null,
    );
    defer std.testing.allocator.free(input);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const operation = try parseTestInput(
        arena.allocator(),
        input,
        test_now,
    );
    var expected_buffer: [32]u8 = undefined;
    const expected = std.fmt.hexToBytes(
        &expected_buffer,
        "d271e3bd560113d2b82e42dfc46be33fb90b43d7f4b12114f3da4888eae445d4",
    ) catch unreachable;

    try std.testing.expectEqualSlices(u8, expected, &operation.hash.?);
}

test "hash normalizes whitespace and equivalent string escapes" {
    const compact = try testInput(
        std.testing.allocator,
        "echo",
        "{\"message\":\"hello\",\"items\":[1,2]}",
        null,
    );
    defer std.testing.allocator.free(compact);
    const spaced = try testInput(
        std.testing.allocator,
        "echo",
        "{ \"message\" : \"he\\u006clo\", \"items\" : [ 1, 2 ] }",
        null,
    );
    defer std.testing.allocator.free(spaced);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const first = try parseTestInput(
        arena.allocator(),
        compact,
        test_now,
    );
    const second = try parseTestInput(
        arena.allocator(),
        spaced,
        test_now,
    );
    try std.testing.expectEqualSlices(u8, &first.hash.?, &second.hash.?);
    try expectValueJSON("{\"message\":\"hello\",\"items\":[1,2]}", &first.body.?);
    try expectValueJSON("{\"message\":\"hello\",\"items\":[1,2]}", &second.body.?);
}

test "hash includes the operation name and preserves object key order" {
    const first_input = try testInput(
        std.testing.allocator,
        "first",
        "{\"a\":1,\"b\":2}",
        null,
    );
    defer std.testing.allocator.free(first_input);
    const second_input = try testInput(
        std.testing.allocator,
        "second",
        "{\"a\":1,\"b\":2}",
        null,
    );
    defer std.testing.allocator.free(second_input);
    const reordered_input = try testInput(
        std.testing.allocator,
        "first",
        "{\"b\":2,\"a\":1}",
        null,
    );
    defer std.testing.allocator.free(reordered_input);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const first = try parseTestInput(
        arena.allocator(),
        first_input,
        test_now,
    );
    const second = try parseTestInput(
        arena.allocator(),
        second_input,
        test_now,
    );
    const reordered = try parseTestInput(
        arena.allocator(),
        reordered_input,
        test_now,
    );
    const other_tenant = try parseInputJSON(arena.allocator(), first_input, .{
        .tenant = "tenant-b",
        .now = test_now,
    });
    try std.testing.expect(!std.mem.eql(u8, &first.hash.?, &second.hash.?));
    try std.testing.expect(!std.mem.eql(u8, &first.hash.?, &reordered.hash.?));
    try std.testing.expect(!std.mem.eql(u8, &first.hash.?, &other_tenant.hash.?));
}

test "input accepts only omitted state or explicit SUBMITTED" {
    const explicit = try testInput(std.testing.allocator, "echo", "null", "SUBMITTED");
    defer std.testing.allocator.free(explicit);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const operation = try parseTestInput(
        arena.allocator(),
        explicit,
        test_now,
    );
    try std.testing.expect(operation.state == .submitted);
    for ([_][]const u8{
        "COMPLETED",
        "UNKNOWN",
        "submitted",
        "completed",
    }) |state| {
        const later = try testInput(std.testing.allocator, "echo", "null", state);
        defer std.testing.allocator.free(later);
        try std.testing.expectError(
            error.InvalidState,
            parseTestInput(arena.allocator(), later, test_now),
        );
    }
}

test "input rejects spoofed output fields duplicates and unknown fields" {
    const prefix =
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
        "\"name\":\"echo\",\"body\":null";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(
        error.ForbiddenField,
        parseTestInput(
            arena.allocator(),
            prefix ++ ",\"tenant\":\"spoofed\"}",
            test_now,
        ),
    );
    try std.testing.expectError(
        error.ForbiddenField,
        parseTestInput(
            arena.allocator(),
            prefix ++ ",\"hash\":\"spoofed\"}",
            test_now,
        ),
    );
    try std.testing.expectError(
        error.ForbiddenField,
        parseTestInput(
            arena.allocator(),
            prefix ++ ",\"result\":null}",
            test_now,
        ),
    );
    try std.testing.expectError(
        error.ForbiddenField,
        parseTestInput(
            arena.allocator(),
            prefix ++ ",\"last_updated\":0}",
            test_now,
        ),
    );
    try std.testing.expectError(
        error.ForbiddenField,
        parseTestInput(
            arena.allocator(),
            prefix ++ ",\"expires_at\":0}",
            test_now,
        ),
    );
    try std.testing.expectError(
        error.UnknownField,
        parseTestInput(
            arena.allocator(),
            prefix ++ ",\"extra\":true}",
            test_now,
        ),
    );
    try std.testing.expectError(
        error.DuplicateField,
        parseTestInput(
            arena.allocator(),
            prefix ++ ",\"name\":\"again\"}",
            test_now,
        ),
    );
}

test "input requires id name and body and validates name bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const missing_body =
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\",\"name\":\"echo\"}";
    try std.testing.expectError(
        error.MissingField,
        parseTestInput(arena.allocator(), missing_body, test_now),
    );
    const empty = try testInput(std.testing.allocator, "", "null", null);
    defer std.testing.allocator.free(empty);
    try std.testing.expectError(
        error.InvalidName,
        parseTestInput(arena.allocator(), empty, test_now),
    );
    const long_name = @as([name_size_max + 1]u8, @splat('a'));
    const long = try testInput(std.testing.allocator, &long_name, "null", null);
    defer std.testing.allocator.free(long);
    try std.testing.expectError(
        error.InvalidName,
        parseTestInput(arena.allocator(), long, test_now),
    );

    const maximum_name = @as([name_size_max]u8, @splat('a'));
    const maximum = try testInput(std.testing.allocator, &maximum_name, "null", null);
    defer std.testing.allocator.free(maximum);
    const operation = try parseTestInput(
        arena.allocator(),
        maximum,
        test_now,
    );
    try std.testing.expectEqual(@as(usize, name_size_max), operation.name.len);
}

fn testParseAllocationFailures(allocator: Allocator) !void {
    const input =
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
        "\"name\":\"echo\",\"body\":{\"message\":\"hello\"}}";
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const operation = try parseTestInput(arena.allocator(), input, test_now);
    std.debug.assert(operation.name.len > 0);
    std.debug.assert(operation.body.? == .object);
}

test "input parsing cleans up every allocation failure path" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        testParseAllocationFailures,
        .{},
    );
}

test "input rejects expiration timestamp overflow" {
    const input = try testInput(std.testing.allocator, "echo", "null", null);
    defer std.testing.allocator.free(input);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(
        error.InvalidExpiresAt,
        parseTestInput(arena.allocator(), input, std.math.maxInt(UnixSeconds)),
    );
}

test "persistent validation enforces state completion invariants" {
    const hash = @as([32]u8, @splat(0xAB));
    var operation = Operation{
        .id = try uuidFromString(test_uuid),
        .tenant = test_tenant,
        .name = "echo",
        .state = .submitted,
        .last_updated = test_now,
        .expires_at = test_now + ttl_seconds,
        .hash = hash,
    };
    try validatePersistent(&operation);
    operation.state = .{ .completed = .{ .success = .{ .bool = true } } };
    try validatePersistent(&operation);
    operation.state = .{ .completed = .{ .failure = .{ .string = "failed" } } };
    operation.last_updated = test_now + 2;
    operation.expires_at = test_now + 2 + ttl_seconds;
    try validatePersistent(&operation);
    operation.state = .{ .completed = .{ .failure = .null } };
    try std.testing.expectError(
        error.MissingResult,
        validatePersistent(&operation),
    );
    operation.state = .{ .completed = .{ .success = .null } };
    try std.testing.expectError(
        error.MissingResult,
        validatePersistent(&operation),
    );
}

test "completion codec round trips every non-null JSON Value variant" {
    const payloads = [_][]const u8{
        "false",
        "42",
        "1.5",
        "9223372036854775808",
        "\"hello\"",
        "[null,true,42]",
        "{\"nested\":null,\"value\":\"text\"}",
    };
    const payload_tags = [_]std.meta.Tag(JSONValue){
        .bool,
        .integer,
        .float,
        .number_string,
        .string,
        .array,
        .object,
    };
    const type_names = [_][]const u8{ "SUCCESS", "FAILURE" };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    for (type_names) |type_name| {
        for (payloads, payload_tags) |payload_json, payload_tag| {
            const input = try testCompletionInput(
                std.testing.allocator,
                type_name,
                payload_json,
            );
            defer std.testing.allocator.free(input);
            const completion = try parseCompletionJSON(arena.allocator(), input);
            const payload = switch (completion) {
                .success => |value| value,
                .failure => |value| value,
            };
            try std.testing.expectEqual(payload_tag, std.meta.activeTag(payload));
            try std.testing.expectEqualStrings(type_name, switch (completion) {
                .success => "SUCCESS",
                .failure => "FAILURE",
            });
            try expectCompletionJSON(input, &completion);
        }
    }
}

test "completion codec requires exactly type and payload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(error.MissingField, parseCompletionJSON(arena.allocator(), "{}"));
    try std.testing.expectError(
        error.MissingField,
        parseCompletionJSON(arena.allocator(), "{\"payload\":true}"),
    );
    try std.testing.expectError(
        error.MissingField,
        parseCompletionJSON(arena.allocator(), "{\"type\":\"SUCCESS\"}"),
    );
    try std.testing.expectError(
        error.DuplicateField,
        parseCompletionJSON(
            arena.allocator(),
            "{\"type\":\"SUCCESS\",\"payload\":true,\"type\":\"FAILURE\"}",
        ),
    );
    try std.testing.expectError(
        error.DuplicateField,
        parseCompletionJSON(
            arena.allocator(),
            "{\"type\":\"SUCCESS\",\"payload\":true,\"payload\":false}",
        ),
    );
    try std.testing.expectError(
        error.UnknownField,
        parseCompletionJSON(
            arena.allocator(),
            "{\"type\":\"SUCCESS\",\"payload\":true,\"extra\":false}",
        ),
    );
}

test "completion codec accepts only uppercase known string types" {
    const invalid_types = [_][]const u8{ "success", "Success", "UNKNOWN" };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    for (invalid_types) |type_name| {
        const input = try testCompletionInput(std.testing.allocator, type_name, "true");
        defer std.testing.allocator.free(input);
        try std.testing.expectError(
            error.InvalidCompletionType,
            parseCompletionJSON(arena.allocator(), input),
        );
    }
    try std.testing.expectError(
        error.InvalidJSON,
        parseCompletionJSON(arena.allocator(), "{\"type\":true,\"payload\":false}"),
    );

    const reversed = "{\"payload\":{\"ok\":true},\"type\":\"SUCCESS\"}";
    const completion = try parseCompletionJSON(arena.allocator(), reversed);
    try expectCompletionJSON(
        "{\"type\":\"SUCCESS\",\"payload\":{\"ok\":true}}",
        &completion,
    );
}

test "completion codec rejects null and malformed payloads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(
        error.MissingResult,
        parseCompletionJSON(arena.allocator(), "{\"type\":\"SUCCESS\",\"payload\":null}"),
    );
    try std.testing.expectError(
        error.InvalidJSON,
        parseCompletionJSON(arena.allocator(), "{\"type\":\"SUCCESS\",\"payload\":[}"),
    );
    try std.testing.expectError(
        error.InvalidJSON,
        parseCompletionJSON(
            arena.allocator(),
            "{\"type\":\"SUCCESS\",\"payload\":{\"key\":1,\"key\":2}}",
        ),
    );
    try std.testing.expectError(
        error.InvalidJSON,
        parseCompletionJSON(arena.allocator(), "[\"SUCCESS\",true]"),
    );

    var buffer: [result_size_max]u8 = undefined;
    const success: Completion = .{ .success = .null };
    const failure: Completion = .{ .failure = .null };
    try std.testing.expectError(error.MissingResult, writeCompletionJSON(&buffer, &success));
    try std.testing.expectError(error.MissingResult, writeCompletionJSON(&buffer, &failure));
}

test "completion envelope enforces input and compact output bounds" {
    const maximum = "{\"type\":\"SUCCESS\",\"payload\":\"" ++
        (&@as([result_size_max - 31]u8, @splat('a'))) ++ "\"}";
    const oversized = "{\"type\":\"SUCCESS\",\"payload\":\"" ++
        (&@as([result_size_max - 30]u8, @splat('a'))) ++ "\"}";
    comptime std.debug.assert(maximum.len == result_size_max);
    comptime std.debug.assert(oversized.len == result_size_max + 1);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const completion = try parseCompletionJSON(arena.allocator(), maximum);
    try expectCompletionJSON(maximum, &completion);
    try std.testing.expectError(
        error.ResultTooLarge,
        parseCompletionJSON(arena.allocator(), oversized),
    );

    const large_completion: Completion = .{
        .success = .{ .string = &@as([result_size_max - 30]u8, @splat('a')) },
    };
    var buffer: [result_size_max]u8 = undefined;
    try std.testing.expectError(
        error.ResultTooLarge,
        writeCompletionJSON(&buffer, &large_completion),
    );
}

test "completion parser bounds compact normalization independently of input" {
    const expanding = "{\"type\":\"SUCCESS\",\"payload\":[" ++
        (std.mem.asBytes(&@as([19000][5]u8, @splat("1e20,".*)))) ++ "1e20]}";
    comptime std.debug.assert(expanding.len <= result_size_max);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(
        error.ResultTooLarge,
        parseCompletionJSON(arena.allocator(), expanding),
    );
}

test "completion parser owns strings and nested values in its arena" {
    const source =
        "{\"payload\":{\"key\":[\"value\",9223372036854775808]}," ++
        "\"type\":\"FAILURE\"}";
    const input = try std.testing.allocator.dupe(u8, source);
    defer std.testing.allocator.free(input);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const completion = try parseCompletionJSON(arena.allocator(), input);
    @memset(input, 'x');
    try expectCompletionJSON(
        "{\"type\":\"FAILURE\",\"payload\":{" ++
            "\"key\":[\"value\",9223372036854775808]}}",
        &completion,
    );
}

fn testCompletionParseAllocationFailures(allocator: Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const completion = try parseCompletionJSON(
        arena.allocator(),
        "{\"type\":\"SUCCESS\",\"payload\":{\"key\":[\"value\",42]}}",
    );
    std.debug.assert(completion == .success);
    std.debug.assert(completion.success == .object);
}

test "completion parsing cleans up every allocation failure path" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        testCompletionParseAllocationFailures,
        .{},
    );
}

test "body parses every JSON Value variant and rejects duplicate object keys" {
    const bodies = [_][]const u8{ "null", "false", "42", "\"text\"", "[1]", "{\"a\":1}" };
    const tags = [_]std.meta.Tag(JSONValue){ .null, .bool, .integer, .string, .array, .object };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (bodies, tags) |body, tag| {
        const input = try testInput(std.testing.allocator, "variants", body, null);
        defer std.testing.allocator.free(input);
        const parsed = try parseTestInput(arena.allocator(), input, test_now);
        try std.testing.expectEqual(tag, std.meta.activeTag(parsed.body.?));
    }
    const duplicate = try testInput(
        std.testing.allocator,
        "variants",
        "{\"a\":1,\"a\":2}",
        null,
    );
    defer std.testing.allocator.free(duplicate);
    try std.testing.expectError(
        error.InvalidJSON,
        parseTestInput(arena.allocator(), duplicate, test_now),
    );
}

test "persistent view rejects body and requires timestamps and hash" {
    var operation = Operation{
        .id = try uuidFromString(test_uuid),
        .tenant = test_tenant,
        .name = "echo",
        .body = .null,
        .state = .submitted,
        .last_updated = test_now,
        .expires_at = test_now + ttl_seconds,
        .hash = @as([32]u8, @splat(0)),
    };
    try std.testing.expectError(
        error.UnexpectedBody,
        validatePersistent(&operation),
    );
    operation.body = null;
    operation.tenant = "";
    try std.testing.expectError(
        error.InvalidTenant,
        validatePersistent(&operation),
    );
    operation.tenant = test_tenant;
    operation.last_updated = null;
    try std.testing.expectError(
        error.MissingLastUpdated,
        validatePersistent(&operation),
    );
    operation.last_updated = test_now;
    operation.expires_at = null;
    try std.testing.expectError(
        error.MissingExpiresAt,
        validatePersistent(&operation),
    );
    operation.expires_at = test_now + ttl_seconds + 1;
    try std.testing.expectError(
        error.InvalidExpiresAt,
        validatePersistent(&operation),
    );
    operation.expires_at = test_now + ttl_seconds;
    operation.hash = null;
    try std.testing.expectError(
        error.MissingHash,
        validatePersistent(&operation),
    );
}

test "output writes exact completed success and failure envelopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const operation = Operation{
        .id = try uuidFromString(test_uuid),
        .tenant = test_tenant,
        .name = "echo",
        .body = .{ .bool = true },
        .state = .{
            .completed = .{
                .success = try parseJSONValue(arena.allocator(), "{\"ok\":true}"),
            },
        },
        .last_updated = test_now,
        .expires_at = test_now + ttl_seconds,
        .hash = @as([32]u8, @splat(0xAB)),
    };
    var output_buffer: [512]u8 = undefined;
    var output: std.Io.Writer = .fixed(&output_buffer);
    try writeOutputJSON(&output, &operation);
    try std.testing.expectEqualStrings(
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"tenant\":\"tenant-a\",\"name\":\"echo\"," ++
            "\"body\":true," ++
            "\"state\":\"COMPLETED\"," ++
            "\"last_updated\":1700000000," ++
            "\"expires_at\":1700086400," ++
            "\"result\":{\"type\":\"SUCCESS\",\"payload\":{\"ok\":true}}," ++
            "\"hash\":\"abababababababababababababababab" ++
            "abababababababababababababababab\"}",
        output.buffered(),
    );

    var failed = operation;
    failed.state = .{ .completed = .{ .failure = operation.state.completed.success } };
    var failed_buffer: [512]u8 = undefined;
    var failed_output: std.Io.Writer = .fixed(&failed_buffer);
    try writeOutputJSON(&failed_output, &failed);
    try std.testing.expectEqualStrings(
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"tenant\":\"tenant-a\",\"name\":\"echo\"," ++
            "\"body\":true," ++
            "\"state\":\"COMPLETED\"," ++
            "\"last_updated\":1700000000," ++
            "\"expires_at\":1700086400," ++
            "\"result\":{\"type\":\"FAILURE\",\"payload\":{\"ok\":true}}," ++
            "\"hash\":\"abababababababababababababababab" ++
            "abababababababababababababababab\"}",
        failed_output.buffered(),
    );

    var invalid = operation;
    invalid.last_updated = null;
    try std.testing.expectError(error.MissingLastUpdated, writeOutputJSON(&output, &invalid));
}

test "output distinguishes object explicit-null and absent bodies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var operation = Operation{
        .id = try uuidFromString(test_uuid),
        .tenant = test_tenant,
        .name = "echo",
        .body = try parseJSONValue(arena.allocator(), "{\"message\":\"hello\"}"),
        .state = .submitted,
        .last_updated = test_now + 1,
        .expires_at = test_now + 1 + ttl_seconds,
        .hash = @as([32]u8, @splat(0xAB)),
    };
    const object_output = try testOutput(&operation);
    defer std.testing.allocator.free(object_output);
    try std.testing.expect(std.mem.indexOf(
        u8,
        object_output,
        "\"body\":{\"message\":\"hello\"},\"state\"",
    ) != null);

    operation.body = .null;
    const null_output = try testOutput(&operation);
    defer std.testing.allocator.free(null_output);
    try std.testing.expect(std.mem.indexOf(u8, null_output, "\"body\":null,\"state\"") != null);

    operation.body = null;
    const absent_output = try testOutput(&operation);
    defer std.testing.allocator.free(absent_output);
    try std.testing.expectEqualStrings(
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"tenant\":\"tenant-a\",\"name\":\"echo\"," ++
            "\"state\":\"SUBMITTED\",\"last_updated\":1700000001," ++
            "\"expires_at\":1700086401," ++
            "\"hash\":\"abababababababababababababababab" ++
            "abababababababababababababababab\"}",
        absent_output,
    );
}

test "every valid output shape round trips through the output parser" {
    var value_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer value_arena.deinit();
    const bodies = [_]?JSONValue{
        null,
        .null,
        try parseJSONValue(value_arena.allocator(), "{\"message\":\"hello\"}"),
    };
    const states = [_]State{
        .submitted,
        .{ .completed = .{ .success = .{ .bool = true } } },
        .{ .completed = .{ .failure = .{ .bool = false } } },
    };
    for (states) |state| {
        for (bodies) |body| {
            const source: Operation = .{
                .id = try uuidFromString(test_uuid),
                .tenant = test_tenant,
                .name = "echo",
                .body = body,
                .state = state,
                .last_updated = test_now,
                .expires_at = test_now + ttl_seconds,
                .hash = @as([32]u8, @splat(0xAB)),
            };
            const serialized = try testOutput(&source);
            defer std.testing.allocator.free(serialized);
            var parse_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer parse_arena.deinit();
            const parsed = try parseOutputJSON(parse_arena.allocator(), serialized);
            const round_trip = try testOutput(&parsed);
            defer std.testing.allocator.free(round_trip);
            try std.testing.expectEqualStrings(serialized, round_trip);
        }
    }
}

test "output parser preserves strings and JSON Values in its arena" {
    const serialized = try std.testing.allocator.dupe(
        u8,
        "{\"id\":\"00112233-4455-6677-8899-aabbccddeeff\"," ++
            "\"tenant\":\"tenant-a\",\"name\":\"echo\"," ++
            "\"body\":{\"message\":\"hello\"},\"state\":\"COMPLETED\"," ++
            "\"last_updated\":1700000000,\"expires_at\":1700086400," ++
            "\"result\":{\"type\":\"SUCCESS\",\"payload\":{\"success\":true}}," ++
            "\"hash\":\"" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("ab".*)))) ++ "\"}",
    );
    defer std.testing.allocator.free(serialized);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parseOutputJSON(arena.allocator(), serialized);
    @memset(serialized, 'x');

    try std.testing.expectEqualStrings("tenant-a", parsed.tenant);
    try std.testing.expectEqualStrings("echo", parsed.name);
    try expectValueJSON("{\"message\":\"hello\"}", &parsed.body.?);
    try std.testing.expect(parsed.state == .completed);
    try std.testing.expect(parsed.state.completed == .success);
    try expectValueJSON("{\"success\":true}", &parsed.state.completed.success);
}

test "output parser requires all owned fields and rejects extra fields" {
    const hash = std.mem.asBytes(&@as([32][2]u8, @splat("ab".*)));
    const missing = [_][]const u8{
        "{\"tenant\":\"tenant-a\",\"name\":\"echo\",\"state\":\"SUBMITTED\"," ++
            "\"last_updated\":1700000000,\"expires_at\":1700086400,\"hash\":\"" ++ hash ++ "\"}",
        "{\"id\":\"" ++ test_uuid ++ "\",\"name\":\"echo\",\"state\":\"SUBMITTED\"," ++
            "\"last_updated\":1700000000,\"expires_at\":1700086400,\"hash\":\"" ++ hash ++ "\"}",
        "{\"id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\",\"state\":\"SUBMITTED\"," ++
            "\"last_updated\":1700000000,\"expires_at\":1700086400,\"hash\":\"" ++ hash ++ "\"}",
        "{\"id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\",\"name\":\"echo\"," ++
            "\"last_updated\":1700000000,\"expires_at\":1700086400,\"hash\":\"" ++ hash ++ "\"}",
        "{\"id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\",\"name\":\"echo\"," ++
            "\"state\":\"SUBMITTED\",\"expires_at\":1700086400,\"hash\":\"" ++ hash ++ "\"}",
        "{\"id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\",\"name\":\"echo\"," ++
            "\"state\":\"SUBMITTED\",\"last_updated\":1700000000,\"hash\":\"" ++ hash ++ "\"}",
        "{\"id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\",\"name\":\"echo\"," ++
            "\"state\":\"SUBMITTED\",\"last_updated\":1700000000,\"expires_at\":1700086400}",
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (missing) |input| {
        try std.testing.expectError(error.MissingField, parseOutputJSON(arena.allocator(), input));
    }

    const prefix =
        "{\"id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\",\"name\":\"echo\"," ++
        "\"state\":\"SUBMITTED\",\"last_updated\":1700000000," ++
        "\"expires_at\":1700086400,\"hash\":\"" ++ hash ++ "\"";
    try std.testing.expectError(
        error.DuplicateField,
        parseOutputJSON(arena.allocator(), prefix ++ ",\"name\":\"again\"}"),
    );
    try std.testing.expectError(
        error.UnknownField,
        parseOutputJSON(arena.allocator(), prefix ++ ",\"extra\":true}"),
    );
    try std.testing.expectError(
        error.InvalidJSON,
        parseOutputJSON(arena.allocator(), prefix ++ ",\"body\":[}"),
    );
}

test "output parser rejects oversized and invariant-breaking fields" {
    const prefix =
        "{\"id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\",\"name\":\"echo\",";
    const suffix =
        ",\"last_updated\":1700000000,\"expires_at\":1700086400," ++
        "\"hash\":\"" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("ab".*)))) ++ "\"}";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(
        error.InvalidTenant,
        parseOutputJSON(
            arena.allocator(),
            "{\"id\":\"" ++ test_uuid ++ "\",\"tenant\":\"" ++
                (&@as([tenant_size_max + 1]u8, @splat('a'))) ++ "\",\"name\":\"echo\"," ++
                "\"state\":\"SUBMITTED\"" ++ suffix,
        ),
    );
    try std.testing.expectError(
        error.InvalidName,
        parseOutputJSON(
            arena.allocator(),
            "{\"id\":\"" ++ test_uuid ++ "\",\"tenant\":\"tenant-a\",\"name\":\"" ++
                (&@as([name_size_max + 1]u8, @splat('a'))) ++ "\",\"state\":\"SUBMITTED\"" ++ suffix,
        ),
    );
    try std.testing.expectError(
        error.BodyTooLarge,
        parseOutputJSON(
            arena.allocator(),
            prefix ++ "\"body\":\"" ++ (&@as([body_size_max - 1]u8, @splat('a'))) ++
                "\",\"state\":\"SUBMITTED\"" ++ suffix,
        ),
    );
    try std.testing.expectError(
        error.ResultTooLarge,
        parseOutputJSON(
            arena.allocator(),
            prefix ++ "\"state\":\"COMPLETED\",\"result\":" ++
                "{\"type\":\"SUCCESS\",\"payload\":\"" ++
                (&@as([result_size_max - 1]u8, @splat('a'))) ++ "\"}" ++ suffix,
        ),
    );
    try std.testing.expectError(
        error.OutputTooLarge,
        parseOutputJSON(arena.allocator(), &@as([output_size_max + 1]u8, @splat(' '))),
    );
    try std.testing.expectError(
        error.UnexpectedResult,
        parseOutputJSON(
            arena.allocator(),
            prefix ++ "\"state\":\"SUBMITTED\",\"result\":true" ++ suffix,
        ),
    );
    try std.testing.expectError(
        error.UnexpectedResult,
        parseOutputJSON(
            arena.allocator(),
            prefix ++ "\"state\":\"SUBMITTED\",\"result\":null" ++ suffix,
        ),
    );
    try std.testing.expectError(
        error.MissingResult,
        parseOutputJSON(arena.allocator(), prefix ++ "\"state\":\"COMPLETED\"" ++ suffix),
    );
    try std.testing.expectError(
        error.InvalidState,
        parseOutputJSON(arena.allocator(), prefix ++ "\"state\":\"UNKNOWN\"" ++ suffix),
    );
    try std.testing.expectError(
        error.InvalidJSON,
        parseOutputJSON(
            arena.allocator(),
            prefix ++ "\"state\":\"COMPLETED\",\"result\":null" ++ suffix,
        ),
    );
    try std.testing.expectError(
        error.InvalidJSON,
        parseOutputJSON(
            arena.allocator(),
            prefix ++ "\"state\":\"COMPLETED\",\"result\":true" ++ suffix,
        ),
    );
    try std.testing.expectError(
        error.InvalidExpiresAt,
        parseOutputJSON(
            arena.allocator(),
            prefix ++ "\"state\":\"SUBMITTED\"" ++
                ",\"last_updated\":1700000000,\"expires_at\":1700086401," ++
                "\"hash\":\"" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("ab".*)))) ++ "\"}",
        ),
    );
    try std.testing.expectError(
        error.InvalidHash,
        parseOutputJSON(
            arena.allocator(),
            prefix ++ "\"state\":\"SUBMITTED\"," ++
                "\"last_updated\":1700000000,\"expires_at\":1700086400," ++
                "\"hash\":\"" ++ (std.mem.asBytes(&@as([32][2]u8, @splat("AB".*)))) ++ "\"}",
        ),
    );
}

test "expiration calculation rejects timestamp overflow" {
    try std.testing.expectEqual(
        test_now + ttl_seconds,
        try expires_at_from_last_updated(test_now),
    );
    try std.testing.expectError(
        error.InvalidExpiresAt,
        expires_at_from_last_updated(std.math.maxInt(UnixSeconds)),
    );
}

test "complete Result contract is 96 KiB while Body remains 4 KiB" {
    try std.testing.expectEqual(@as(usize, 98304), result_size_max);
    try std.testing.expectEqual(@as(usize, 4096), body_size_max);
}
