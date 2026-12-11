const std = @import("std");
const operation = @import("operation");
const processor_message = @import("processor_message");
const Allocator = std.mem.Allocator;

pub const class_count_max = 31;
pub const tag_size_max = 54;
pub const description_size_max = 512;
// Exact in clients that represent JSON numbers as IEEE 754 doubles.
pub const timestamp_max: operation.UnixSeconds = (1 << 53) - 1;
pub const event_size_max = 16 * 1024;
pub const item_size_max = 32 * 1024;
pub const events_count_max = 100;
pub const supply_max: u64 = 133_143_986_145;
pub const native_id_max: u128 = std.math.maxInt(u128) - 1;

comptime {
    std.debug.assert(class_count_max * @as(u64, std.math.maxInt(u32)) == supply_max);
    std.debug.assert(tag_size_max + "available-".len == 64);
    std.debug.assert(2 * class_count_max + 2 == 64);
}

/// Tags own their decoded bytes, including whitespace and Unicode spelling.
pub const Tag = struct {
    bytes: [tag_size_max]u8 = @splat(0),
    len: u8,

    pub fn init(text: []const u8) !Tag {
        if (text.len == 0 or text.len > tag_size_max) return error.InvalidTag;
        if (std.mem.eql(u8, text, "capacity")) return error.InvalidTag;
        if (std.mem.eql(u8, text, "allocation")) return error.InvalidTag;
        const view = std.unicode.Utf8View.init(text) catch return error.InvalidTag;
        var iterator = view.iterator();
        while (iterator.nextCodepoint()) |codepoint| {
            if (codepoint <= 0x1f) return error.InvalidTag;
            if (codepoint >= 0x7f and codepoint <= 0x9f) return error.InvalidTag;
        }
        var tag: Tag = .{ .len = @intCast(text.len) };
        @memcpy(tag.bytes[0..text.len], text);
        return tag;
    }

    pub fn slice(tag: *const Tag) []const u8 {
        std.debug.assert(tag.len > 0);
        std.debug.assert(tag.len <= tag_size_max);
        return tag.bytes[0..tag.len];
    }
};

pub const Class = struct { tag: Tag, total: u32 };
pub const SaleWindow = struct {
    starts_at: operation.UnixSeconds,
    ends_at: operation.UnixSeconds,

    pub fn validate(window: SaleWindow) !void {
        if (window.starts_at < 0 or window.ends_at > timestamp_max or
            window.starts_at >= window.ends_at) return error.InvalidSaleWindow;
    }
};
pub const CreateEvent = struct {
    classes: []const Class,
    timeout_seconds: u32,
    description: []const u8,
    sale_window: SaleWindow,
};
pub const ReserveSeats = struct { event_id: u128, class: Tag, quantity: u32 };
pub const ConfirmSeats = struct { event_id: u128, reservation_id: u128 };
pub const Command = union(enum) {
    create_event: CreateEvent,
    reserve_seats: ReserveSeats,
    confirm_seats: ConfirmSeats,
    check_seats: u128,
    get_event: u128,
    get_events,

    pub fn jsonStringify(command: Command, json: anytype) !void {
        try write_command(json, &command, null);
    }
};

pub const EventClass = struct { tag: Tag, total: u32, tb_account_id: u128 };
pub const EventState = enum { creating, ready, failed };
pub const EventKey = struct { tenant: []const u8, event_id: u128 };
pub const Event = struct {
    tenant: []const u8,
    event_id: u128,
    ledger: u32,
    timeout_seconds: u32,
    description: []const u8,
    created_at: operation.UnixSeconds,
    sale_window: SaleWindow,
    capacity_account_id: u128,
    allocation_account_id: u128,
    classes: []const EventClass,
    state: EventState,

    pub fn jsonStringify(event: Event, json: anytype) !void {
        try json.beginObject();
        try field(json, "tenant", event.tenant);
        try uuid_field(json, "event_id", event.event_id);
        try field(json, "ledger", event.ledger);
        try field(json, "timeout_seconds", event.timeout_seconds);
        try write_event_metadata(json, &event);
        try id_field(json, "capacity_account_id", event.capacity_account_id);
        try id_field(json, "allocation_account_id", event.allocation_account_id);
        try field(json, "state", @tagName(event.state));
        try json.objectField("classes");
        try json.beginObject();
        for (event.classes) |*class| {
            try json.objectField(class.tag.slice());
            try json.beginObject();
            try field(json, "total", class.total);
            try id_field(json, "tb_account_id", class.tb_account_id);
            try json.endObject();
        }
        try json.endObject();
        try json.endObject();
    }
};

pub const Context = struct {
    command: Command,
    attempt_id: ?u128,

    pub fn jsonStringify(context: Context, json: anytype) !void {
        try write_command(json, &context.command, context.attempt_id);
    }
};

pub fn encode_context(
    arena: Allocator,
    command: *const Command,
    attempt_id: ?u128,
) ![]const u8 {
    try validate_command(command);
    switch (command.*) {
        .reserve_seats, .confirm_seats => {
            try validate_attempt_id(command, attempt_id orelse return error.InvalidContext);
        },
        else => if (attempt_id != null) return error.InvalidContext,
    }
    return encode_bounded(arena, Context{
        .command = command.*,
        .attempt_id = attempt_id,
    }, processor_message.context_size_max);
}

pub fn decode_context(arena: Allocator, input: []const u8) !Context {
    var value = try parse_value(arena, input, processor_message.context_size_max);
    _ = try bounded_size(value, processor_message.context_size_max);
    if (value != .object) return error.InvalidContext;
    var attempt_id: ?u128 = null;
    const name = try string_value(try required(&value, "command"));
    if (std.mem.eql(u8, name, "reserve_seats")) {
        if (value.object.fetchOrderedRemove("reservation_id")) |id| {
            attempt_id = try stored_reservation_id(try string_value(id.value));
        }
    }
    if (std.mem.eql(u8, name, "confirm_seats")) {
        if (value.object.fetchOrderedRemove("confirmation_id")) |id| {
            attempt_id = try native_uuid(try string_value(id.value));
        }
    }
    const command = try parse_command(arena, &value, true);
    _ = try encode_context(arena, &command, attempt_id);
    return .{ .command = command, .attempt_id = attempt_id };
}

pub const FailureCode = enum {
    invalid_request,
    event_unavailable,
    unknown_class,
    event_not_ready,
    event_failed,
    outside_sale_window,
    insufficient_seats,
    reservation_expired,
    invalid_reservation,
    operation_rejected,
};

/// Local admission failures never contain native lists or require valid command Context.
pub fn local_failure(body: *const std.json.Value) !FailureCode {
    try exact_fields(body, &.{"code"});
    const code = std.meta.stringToEnum(FailureCode, try string_value(try required(body, "code"))) orelse return error.InvalidLocalFailure;
    return switch (code) {
        .invalid_request, .event_unavailable, .unknown_class, .event_not_ready, .event_failed, .outside_sale_window => code,
        else => error.InvalidLocalFailure,
    };
}

/// A readback winner must have a valid public seat Result, independently of incoming evidence.
pub fn validate_completion(completion: *const operation.Completion) !void {
    switch (completion.*) {
        .failure => |payload| {
            try exact_fields(&payload, &.{"code"});
            _ = std.meta.stringToEnum(FailureCode, try string_value(try required(&payload, "code"))) orelse
                return error.InvalidSeatResult;
        },
        .success => |payload| try validate_success_payload(&payload),
    }
}

fn validate_success_payload(payload: *const std.json.Value) !void {
    if (payload.* != .object) return error.InvalidRequest;
    if (payload.object.contains("events")) return validate_event_list(payload, true);
    if (payload.object.contains("state")) {
        _ = try validate_event_details(payload, true);
        return;
    }
    _ = try canonical_uuid(try string_value(try required(payload, "event_id")));
    if (payload.object.contains("classes")) {
        try exact_fields(payload, &.{ "event_id", "classes" });
        const classes = try required(payload, "classes");
        if (classes != .object) return error.InvalidSeatResult;
        try validate_class_count(classes.object.count());
        for (classes.object.keys(), classes.object.values()) |tag, values| {
            _ = try Tag.init(tag);
            try exact_fields(&values, &.{ "total", "available" });
            const total = try positive_u32(try required(&values, "total"));
            const available = try required(&values, "available");
            if (available != .integer) return error.InvalidSeatResult;
            if (available.integer < 0 or available.integer > total) return error.InvalidSeatResult;
        }
    } else if (payload.object.contains("class")) {
        _ = try Tag.init(try string_value(try required(payload, "class")));
        _ = try stored_reservation_id(try string_value(try required(payload, "reservation_id")));
        try exact_fields(payload, &.{ "event_id", "class", "quantity", "reservation_id" });
        _ = try positive_u32(try required(payload, "quantity"));
    } else if (payload.object.contains("confirmation_id")) {
        try exact_fields(payload, &.{ "event_id", "confirmation_id" });
        _ = try native_uuid(try string_value(try required(payload, "confirmation_id")));
    } else if (payload.object.contains("reservation_id")) {
        // Completed Operations can retain the previous confirmation Result.
        try exact_fields(payload, &.{ "event_id", "reservation_id" });
        _ = try stored_reservation_id(try string_value(try required(payload, "reservation_id")));
    } else {
        try exact_fields(payload, &.{"event_id"});
    }
}

pub fn validate_get_event_payload(payload: *const std.json.Value) !u128 {
    return validate_event_details(payload, false);
}

fn validate_event_details(payload: *const std.json.Value, allow_legacy: bool) !u128 {
    if (allow_legacy and payload.* == .object and payload.object.count() == 4) {
        try exact_fields(payload, &.{ "event_id", "state", "timeout_seconds", "classes" });
    } else {
        try exact_fields(payload, &.{
            "event_id",    "state",      "timeout_seconds", "classes",
            "description", "created_at", "sale_starts_at",  "sale_ends_at",
        });
        try validate_description(try string_value(try required(payload, "description")));
        _ = try unix_seconds(try required(payload, "created_at"));
        try (try parse_sale_window(payload)).validate();
    }
    const event_id = try canonical_uuid(try string_value(try required(payload, "event_id")));
    const state = try string_value(try required(payload, "state"));
    if (std.meta.stringToEnum(EventState, state) == null) return error.InvalidSeatResult;
    _ = try positive_u32(try required(payload, "timeout_seconds"));
    const classes = try required(payload, "classes");
    if (classes != .object) return error.InvalidSeatResult;
    try validate_class_count(classes.object.count());
    for (classes.object.keys(), classes.object.values()) |tag, total| {
        _ = try Tag.init(tag);
        _ = try positive_u32(total);
    }
    return event_id;
}

pub fn validate_get_events_payload(payload: *const std.json.Value) !void {
    return validate_event_list(payload, false);
}

fn validate_event_list(payload: *const std.json.Value, allow_legacy: bool) !void {
    try exact_fields(payload, &.{"events"});
    const list = try required(payload, "events");
    if (list != .array) return error.InvalidSeatResult;
    if (list.array.items.len > events_count_max) return error.InvalidSeatResult;
    var ids: [events_count_max]u128 = undefined;
    for (list.array.items, 0..) |*entry, index| {
        const id = try validate_event_details(entry, allow_legacy);
        if (std.mem.findScalar(u128, ids[0..index], id) != null) {
            return error.InvalidSeatResult;
        }
        ids[index] = id;
    }
}

pub const Availability = struct { tag: Tag, total: u32, available: u32 };
pub const Success = union(enum) {
    create_event: u128,
    reserve_seats: struct { request: ReserveSeats, reservation_id: u128 },
    confirm_seats: struct { event_id: u128, confirmation_id: u128 },
    check_seats: struct { event_id: u128, classes: []const Availability },
    get_event: *const Event,
    get_events: []const Event,
};
pub const Result = union(enum) {
    success: Success,
    failure: FailureCode,

    pub fn jsonStringify(result: Result, json: anytype) !void {
        try json.beginObject();
        try field(json, "type", if (result == .success) "SUCCESS" else "FAILURE");
        try json.objectField("payload");
        try json.beginObject();
        switch (result) {
            .failure => |code| try field(json, "code", @tagName(code)),
            .success => |*success| try write_success(json, success),
        }
        try json.endObject();
        try json.endObject();
    }
};

fn write_success(json: anytype, success: *const Success) !void {
    switch (success.*) {
        .create_event => |id| try uuid_field(json, "event_id", id),
        .reserve_seats => |*reserve| {
            try uuid_field(json, "event_id", reserve.request.event_id);
            try field(json, "class", reserve.request.class.slice());
            try field(json, "quantity", reserve.request.quantity);
            try uuid_field(json, "reservation_id", reserve.reservation_id);
        },
        .confirm_seats => |*confirm| {
            try uuid_field(json, "event_id", confirm.event_id);
            try uuid_field(json, "confirmation_id", confirm.confirmation_id);
        },
        .check_seats => |*check| {
            try uuid_field(json, "event_id", check.event_id);
            try json.objectField("classes");
            try json.beginObject();
            for (check.classes) |*class| {
                try json.objectField(class.tag.slice());
                try json.beginObject();
                try field(json, "total", class.total);
                try field(json, "available", class.available);
                try json.endObject();
            }
            try json.endObject();
        },
        .get_event => |event| try (EventDetails{ .event = event }).write_fields(json),
        .get_events => |entries| {
            try json.objectField("events");
            try json.beginArray();
            for (entries) |*event| try json.write(EventDetails{ .event = event });
            try json.endArray();
        },
    }
}

const EventDetails = struct {
    event: *const Event,

    pub fn jsonStringify(details: EventDetails, json: anytype) !void {
        try json.beginObject();
        try details.write_fields(json);
        try json.endObject();
    }

    fn write_fields(details: EventDetails, json: anytype) !void {
        const event = details.event;
        try uuid_field(json, "event_id", event.event_id);
        try field(json, "state", @tagName(event.state));
        try field(json, "timeout_seconds", event.timeout_seconds);
        try write_event_metadata(json, event);
        try json.objectField("classes");
        try json.beginObject();
        for (event.classes) |*class| try field(json, class.tag.slice(), class.total);
        try json.endObject();
    }
};

fn write_event_metadata(json: anytype, event: *const Event) !void {
    try field(json, "description", event.description);
    try field(json, "created_at", event.created_at);
    try field(json, "sale_starts_at", event.sale_window.starts_at);
    try field(json, "sale_ends_at", event.sale_window.ends_at);
}

fn fitting_events(entries: []const Event) ![]const Event {
    if (entries.len > events_count_max) return error.InvalidSeatResult;
    // Account for the complete Result using the same compact serializers as publication.
    const empty: Result = .{ .success = .{ .get_events = &.{} } };
    var size = try bounded_size(empty, operation.result_size_max);
    for (entries, 0..) |*event, index| {
        try validate_event(event);
        size += try bounded_size(EventDetails{ .event = event }, operation.result_size_max);
        if (index > 0) size += 1; // Array separator.
        if (size > operation.result_size_max) return entries[0..index];
    }
    return entries;
}

pub fn encode_result(arena: Allocator, result: *const Result) ![]const u8 {
    var output = result.*;
    if (result.* == .success) switch (result.success) {
        .create_event => {},
        .reserve_seats => |*reserve| {
            const command: Command = .{ .reserve_seats = reserve.request };
            try validate_command(&command);
            try validate_native_id(reserve.reservation_id);
        },
        .confirm_seats => |confirm| try validate_native_id(confirm.confirmation_id),
        .check_seats => |*check| {
            try validate_class_count(check.classes.len);
            for (check.classes, 0..) |*class, index| {
                try validate_tag(&class.tag);
                if (class.total == 0 or class.available > class.total) return error.InvalidNumber;
                if (index > 0) try ordered_tags(&check.classes[index - 1].tag, &class.tag);
            }
        },
        .get_event => |event| try validate_event(event),
        .get_events => |entries| output.success.get_events = try fitting_events(entries),
    };
    return encode_bounded(arena, output, operation.result_size_max);
}

/// The exact native input serializer is also used for pre-effect size admission.
pub const NativeBody = struct {
    command: *const Command,
    event: *const Event,
    attempt_id: u128,

    pub fn jsonStringify(body: NativeBody, json: anytype) !void {
        try json.beginObject();
        try json.objectField("create_accounts");
        try json.beginArray();
        if (body.command.* == .create_event) {
            try write_native_account(
                json,
                body.event.capacity_account_id,
                "capacity",
                body.event.ledger,
                3,
                "credits_must_not_exceed_debits",
            );
            try write_native_account(
                json,
                body.event.allocation_account_id,
                "allocation",
                body.event.ledger,
                2,
                "debits_must_not_exceed_credits",
            );
            for (body.event.classes) |*class| {
                try write_native_account(
                    json,
                    class.tb_account_id,
                    class.tag.slice(),
                    body.event.ledger,
                    1,
                    "debits_must_not_exceed_credits",
                );
            }
        }
        try json.endArray();
        try json.objectField("create_transfers");
        try json.beginArray();
        switch (body.command.*) {
            .create_event => for (body.event.classes) |*class| {
                try write_native_transfer(json, &.{
                    .id = class.tb_account_id,
                    .debit = body.event.capacity_account_id,
                    .credit = class.tb_account_id,
                    .amount = class.total,
                    .ledger = body.event.ledger,
                    .code = 1,
                    .alias_tag = &class.tag,
                    .alias_prefix = "available-",
                });
            },
            .reserve_seats, .confirm_seats => try write_seat_transfer(json, &body),
            .check_seats => {},
            .get_event, .get_events => unreachable,
        }
        try json.endArray();
        try json.objectField("lookup_accounts");
        try json.beginArray();
        if (body.command.* == .check_seats) for (body.event.classes) |*class| {
            try json.beginObject();
            try id_field(json, "id", class.tb_account_id);
            try field(json, "alias", class.tag.slice());
            try json.endObject();
        };
        try json.endArray();
        try json.endObject();
    }
};

fn write_native_account(
    json: anytype,
    id: u128,
    alias: []const u8,
    ledger: u32,
    code: u16,
    flag: []const u8,
) !void {
    std.debug.assert(id > 0);
    std.debug.assert(id <= native_id_max);
    std.debug.assert(ledger > 0);
    std.debug.assert(code > 0);
    std.debug.assert(alias.len <= 64);
    try json.beginObject();
    try id_field(json, "id", id);
    try field(json, "alias", alias);
    try field(json, "ledger", ledger);
    try field(json, "code", code);
    try field(json, "flags", &[_][]const u8{flag});
    try json.endObject();
}

const NativeTransfer = struct {
    id: u128,
    debit: u128,
    credit: u128,
    amount: u128,
    ledger: u32,
    code: u16,
    alias_tag: ?*const Tag = null,
    alias_prefix: []const u8,
    flag: ?[]const u8 = null,
    pending_id: ?u128 = null,
    timeout: ?u32 = null,
};

fn write_native_transfer(json: anytype, transfer: *const NativeTransfer) !void {
    std.debug.assert(transfer.id > 0);
    std.debug.assert(transfer.id <= native_id_max);
    std.debug.assert(transfer.credit > 0);
    std.debug.assert(transfer.debit != transfer.credit);
    std.debug.assert(transfer.debit > 0 or
        (transfer.pending_id != null and
            std.mem.eql(u8, transfer.flag orelse "", "post_pending_transfer")));
    std.debug.assert(transfer.amount > 0);
    std.debug.assert(transfer.ledger > 0);
    var alias_buffer: [64]u8 = undefined;
    const alias = std.fmt.bufPrint(
        &alias_buffer,
        "{s}{s}",
        .{ transfer.alias_prefix, if (transfer.alias_tag) |tag| tag.slice() else "" },
    ) catch unreachable;
    try json.beginObject();
    try id_field(json, "id", transfer.id);
    try field(json, "alias", alias);
    try id_field(json, "debit_account_id", transfer.debit);
    try id_field(json, "credit_account_id", transfer.credit);
    try id_field(json, "amount", transfer.amount);
    try field(json, "ledger", transfer.ledger);
    try field(json, "code", transfer.code);
    try field(json, "flags", if (transfer.flag) |flag| &[_][]const u8{flag} else &[_][]const u8{});
    if (transfer.pending_id) |id| try id_field(json, "pending_id", id);
    if (transfer.timeout) |timeout| try field(json, "timeout", timeout);
    try json.endObject();
}

fn write_seat_transfer(json: anytype, body: *const NativeBody) !void {
    var transfer: NativeTransfer = .{
        .id = body.attempt_id,
        .debit = 0,
        .credit = body.event.allocation_account_id,
        .amount = 0,
        .ledger = body.event.ledger,
        .code = 2,
        .alias_prefix = undefined,
    };
    switch (body.command.*) {
        .reserve_seats => |*reserve| {
            const class = &body.event.classes[class_index(body.event, &reserve.class).?];
            transfer.debit = class.tb_account_id;
            transfer.alias_tag = &reserve.class;
            transfer.amount = reserve.quantity;
            transfer.flag = "pending";
            transfer.timeout = body.event.timeout_seconds;
            transfer.alias_prefix = "reserve-";
        },
        .confirm_seats => |*confirm| {
            // Inherit the held class's debit; the explicit credit, ledger and code bind the Event.
            transfer.amount = std.math.maxInt(u128);
            transfer.pending_id = confirm.reservation_id;
            transfer.flag = "post_pending_transfer";
            transfer.alias_prefix = "confirm";
        },
        else => unreachable,
    }
    try write_native_transfer(json, &transfer);
}

pub fn encode_native_body(arena: Allocator, body: *const NativeBody) ![]const u8 {
    if (body.command.* == .get_event or body.command.* == .get_events) {
        return error.InvalidNativeCommand;
    }
    try validate_command(body.command);
    try validate_event(body.event);
    try validate_command_event(body.command, body.event);
    if (body.command.* == .reserve_seats or body.command.* == .confirm_seats) {
        try validate_attempt_id(body.command, body.attempt_id);
    }
    return encode_bounded(arena, body.*, processor_message.body_size_max);
}

/// Native results omit IDs; the trusted producer must reconstruct these immutable chains.
pub fn creation_result(arena: Allocator, body: *const std.json.Value, event: *const Event) !Result {
    try validate_event(event);
    try exact_fields(body, &.{ "create_accounts", "create_transfers", "lookup_accounts" });
    const accounts = try outcome_list(body, "create_accounts", event.classes.len + 2);
    const funding = try outcome_list(body, "create_transfers", event.classes.len);
    _ = try outcome_list(body, "lookup_accounts", 0);
    var account_aliases: [class_count_max + 2][]const u8 = undefined;
    var funding_aliases: [class_count_max][]const u8 = undefined;
    account_aliases[0] = "capacity";
    account_aliases[1] = "allocation";
    for (event.classes, 0..) |*class, index| {
        account_aliases[index + 2] = class.tag.slice();
        funding_aliases[index] = try std.fmt.allocPrint(
            arena,
            "available-{s}",
            .{class.tag.slice()},
        );
    }
    if (try creation_chain(accounts, account_aliases[0..accounts.len])) |_| {
        try skipped_funding(funding, funding_aliases[0..funding.len]);
        // Account rejections indicate invalid generated configuration or conflicting IDs.
        return error.InvalidNativeEvidence;
    }
    if (try creation_chain(funding, funding_aliases[0..funding.len])) |status| {
        if (std.mem.eql(u8, status, "id_already_failed")) {
            return .{ .failure = .operation_rejected };
        }
        // Funding has fixed valid accounts and bounded amounts. Other rejections
        // indicate missing/closed accounts, ID conflicts, or impossible server state.
        return error.InvalidNativeEvidence;
    }
    return .{ .success = .{ .create_event = event.event_id } };
}

/// Context names the submitted hold; only complete native evidence proves its outcome.
pub fn reservation_result(
    body: *const std.json.Value,
    event: *const Event,
    context: *const Context,
) !Result {
    if (context.command != .reserve_seats) return error.InvalidNativeEvidence;
    try validate_command(&context.command);
    try validate_event(event);
    try validate_command_event(&context.command, event);
    if (event.state != .ready) return error.InvalidNativeEvidence;
    const reservation_id = context.attempt_id orelse return error.InvalidNativeEvidence;
    try validate_native_id(reservation_id);
    try exact_fields(body, &.{ "create_accounts", "create_transfers", "lookup_accounts" });
    _ = try outcome_list(body, "create_accounts", 0);
    _ = try outcome_list(body, "lookup_accounts", 0);
    const transfers = try outcome_list(body, "create_transfers", 1);
    std.debug.assert(transfers.len == 1);
    const entry = &transfers[0];
    try exact_fields(entry, &.{ "error_code", "alias" });
    var alias_buffer: [64]u8 = undefined;
    const alias = try std.fmt.bufPrint(
        &alias_buffer,
        "reserve-{s}",
        .{context.command.reserve_seats.class.slice()},
    );
    if (!std.mem.eql(u8, alias, try string_value(try required(entry, "alias")))) {
        return error.InvalidNativeEvidence;
    }
    const status = try string_value(try required(entry, "error_code"));
    if (std.mem.eql(u8, status, "created") or std.mem.eql(u8, status, "exists")) {
        return .{ .success = .{ .reserve_seats = .{
            .request = context.command.reserve_seats,
            .reservation_id = reservation_id,
        } } };
    }
    if (std.mem.eql(u8, status, "exceeds_credits")) return .{ .failure = .insufficient_seats };
    if (std.mem.eql(u8, status, "id_already_failed")) return .{ .failure = .operation_rejected };
    // Every other pinned rejection contradicts this server-constructed pending
    // transfer or its saved accounts. Unknown statuses are inconclusive evidence.
    return error.InvalidNativeEvidence;
}

pub fn confirmation_result(
    body: *const std.json.Value,
    event: *const Event,
    context: *const Context,
) !Result {
    if (context.command != .confirm_seats) return error.InvalidNativeEvidence;
    const confirmation_id = context.attempt_id orelse return error.InvalidNativeEvidence;
    try validate_command(&context.command);
    try validate_attempt_id(&context.command, confirmation_id);
    try validate_event(event);
    try validate_command_event(&context.command, event);
    if (event.state != .ready) return error.InvalidNativeEvidence;
    try exact_fields(body, &.{ "create_accounts", "create_transfers", "lookup_accounts" });
    _ = try outcome_list(body, "create_accounts", 0);
    _ = try outcome_list(body, "lookup_accounts", 0);
    const transfers = try outcome_list(body, "create_transfers", 1);
    std.debug.assert(transfers.len == 1);
    const entry = &transfers[0];
    try exact_fields(entry, &.{ "error_code", "alias" });
    if (!std.mem.eql(u8, "confirm", try string_value(try required(entry, "alias")))) {
        return error.InvalidNativeEvidence;
    }
    const status = try string_value(try required(entry, "error_code"));
    if (std.mem.eql(u8, status, "created") or std.mem.eql(u8, status, "exists") or
        std.mem.eql(u8, status, "pending_transfer_already_posted"))
    {
        return .{ .success = .{ .confirm_seats = .{
            .event_id = context.command.confirm_seats.event_id,
            .confirmation_id = confirmation_id,
        } } };
    }
    if (std.mem.eql(u8, status, "pending_transfer_expired")) {
        return .{ .failure = .reservation_expired };
    }
    const invalid_reference_statuses = [_][]const u8{
        "pending_transfer_not_found",
        "pending_transfer_not_pending",
        "pending_transfer_has_different_debit_account_id",
        "pending_transfer_has_different_credit_account_id",
        "pending_transfer_has_different_ledger",
        "pending_transfer_has_different_code",
    };
    for (invalid_reference_statuses) |invalid| {
        if (std.mem.eql(u8, status, invalid)) return .{ .failure = .invalid_reservation };
    }
    if (std.mem.eql(u8, status, "pending_transfer_already_voided") or
        std.mem.eql(u8, status, "id_already_failed"))
    {
        return .{ .failure = .operation_rejected };
    }
    // Other pinned rejections contradict the server-generated posting or saved
    // accounts. Unknown statuses cannot establish a definite business outcome.
    return error.InvalidNativeEvidence;
}

/// A check is a complete observation of the configured accounts, never a reservation.
pub fn availability_result(
    arena: Allocator,
    body: *const std.json.Value,
    event: *const Event,
) !Result {
    try validate_event(event);
    if (event.state != .ready) return error.InvalidNativeEvidence;
    try exact_fields(body, &.{ "create_accounts", "create_transfers", "lookup_accounts" });
    _ = try outcome_list(body, "create_accounts", 0);
    _ = try outcome_list(body, "create_transfers", 0);
    const entries = try outcome_list(body, "lookup_accounts", event.classes.len);
    const classes = try arena.alloc(Availability, event.classes.len);
    for (entries, event.classes, classes, 0..) |*entry, *class, *observation, index| {
        try exact_fields(entry, &.{ "error_code", "alias", "account" });
        if (try required(entry, "error_code") != .null) return error.InvalidNativeEvidence;
        if (!std.mem.eql(u8, class.tag.slice(), try string_value(try required(entry, "alias")))) {
            return error.InvalidNativeEvidence;
        }
        const account = try required(entry, "account");
        observation.* = try account_availability(&account, event, index);
    }
    return .{ .success = .{ .check_seats = .{
        .event_id = event.event_id,
        .classes = classes,
    } } };
}

fn account_availability(
    account: *const std.json.Value,
    event: *const Event,
    class_index_value: usize,
) !Availability {
    std.debug.assert(class_index_value < event.classes.len);
    const class = &event.classes[class_index_value];
    try exact_fields(account, &.{
        "id",             "debits_pending", "debits_posted", "credits_pending",
        "credits_posted", "user_data_128",  "user_data_64",  "user_data_32",
        "reserved",       "ledger",         "code",          "flags",
        "timestamp",
    });
    if (try native_id(try string_value(try required(account, "id"))) != class.tb_account_id) {
        return error.InvalidNativeEvidence;
    }
    if (try positive_u32(try required(account, "ledger")) != event.ledger) {
        return error.InvalidNativeEvidence;
    }
    if (try positive_u32(try required(account, "code")) != 1) return error.InvalidNativeEvidence;
    if (try unsigned_field(u128, account, "user_data_128") != 0) return error.InvalidNativeEvidence;
    if (try unsigned_field(u64, account, "user_data_64") != 0) return error.InvalidNativeEvidence;
    for ([_][]const u8{ "user_data_32", "reserved" }) |name| {
        const value = try required(account, name);
        if (value != .integer) return error.InvalidNativeEvidence;
        if (value.integer != 0) return error.InvalidNativeEvidence;
    }
    const flags = try required(account, "flags");
    if (flags != .array) return error.InvalidNativeEvidence;
    // TigerBeetle persists the linked bit added to every initialization account
    // except the final Availability Account in the complete creation chain.
    const expected_flags: []const []const u8 = if (class_index_value + 1 < event.classes.len)
        &.{ "linked", "debits_must_not_exceed_credits" }
    else
        &.{"debits_must_not_exceed_credits"};
    if (flags.array.items.len != expected_flags.len) return error.InvalidNativeEvidence;
    for (flags.array.items, expected_flags) |value, expected| {
        if (!std.mem.eql(u8, try string_value(value), expected)) return error.InvalidNativeEvidence;
    }
    if (try unsigned_field(u64, account, "timestamp") == 0) return error.InvalidNativeEvidence;
    if (try unsigned_field(u128, account, "credits_pending") != 0) {
        return error.InvalidNativeEvidence;
    }
    const total = try unsigned_field(u128, account, "credits_posted");
    if (total != class.total) return error.InvalidNativeEvidence;
    const posted = try unsigned_field(u128, account, "debits_posted");
    const pending = try unsigned_field(u128, account, "debits_pending");
    const unposted = std.math.sub(u128, total, posted) catch return error.InvalidNativeEvidence;
    const available = std.math.sub(u128, unposted, pending) catch
        return error.InvalidNativeEvidence;
    std.debug.assert(available <= total);
    return .{ .tag = class.tag, .total = @intCast(total), .available = @intCast(available) };
}

fn unsigned_field(comptime T: type, object: *const std.json.Value, name: []const u8) !T {
    const text = try string_value(try required(object, name));
    if (text.len == 0) return error.InvalidNativeEvidence;
    if (text.len > 1 and text[0] == '0') return error.InvalidNativeEvidence;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return error.InvalidNativeEvidence;
    }
    return std.fmt.parseInt(T, text, 10) catch return error.InvalidNativeEvidence;
}

fn outcome_list(
    body: *const std.json.Value,
    name: []const u8,
    count: usize,
) ![]const std.json.Value {
    const value = try required(body, name);
    if (value != .array) return error.InvalidNativeEvidence;
    if (value.array.items.len != count) return error.InvalidNativeEvidence;
    return value.array.items;
}

fn creation_chain(entries: []const std.json.Value, aliases: []const []const u8) !?[]const u8 {
    std.debug.assert(entries.len > 0);
    std.debug.assert(entries.len == aliases.len);
    var created_count: usize = 0;
    var decisive: ?[]const u8 = null;
    var decisive_index: usize = 0;
    for (entries, aliases, 0..) |*entry, alias, index| {
        try exact_fields(entry, &.{ "error_code", "alias" });
        if (!std.mem.eql(u8, alias, try string_value(try required(entry, "alias")))) {
            return error.InvalidNativeEvidence;
        }
        const status = try string_value(try required(entry, "error_code"));
        if (std.mem.eql(u8, status, "created")) {
            created_count += 1;
        } else if (!std.mem.eql(u8, status, "linked_event_failed")) {
            if (decisive != null) return error.InvalidNativeEvidence;
            decisive = status;
            decisive_index = index;
        }
    }
    if (created_count == entries.len) return null;
    if (created_count != 0) return error.InvalidNativeEvidence;
    const status = decisive orelse return error.InvalidNativeEvidence;
    if (std.mem.eql(u8, status, "exists")) {
        if (decisive_index != 0) return error.InvalidNativeEvidence;
        return null;
    }
    return status;
}

fn skipped_funding(entries: []const std.json.Value, aliases: []const []const u8) !void {
    std.debug.assert(entries.len == aliases.len);
    for (entries, aliases) |*entry, alias| {
        try exact_fields(entry, &.{ "error_code", "alias", "message" });
        if (try required(entry, "error_code") != .null) return error.InvalidNativeEvidence;
        if (!std.mem.eql(u8, alias, try string_value(try required(entry, "alias")))) {
            return error.InvalidNativeEvidence;
        }
        const reason = try string_value(try required(entry, "message"));
        const expected = "Transfer was not submitted because account creation was rejected.";
        if (!std.mem.eql(u8, reason, expected)) {
            return error.InvalidNativeEvidence;
        }
    }
}

fn validate_command_event(command: *const Command, event: *const Event) !void {
    switch (command.*) {
        .create_event => |*create| try validate_configuration(create, event),
        .reserve_seats => |*reserve| {
            if (reserve.event_id != event.event_id) return error.EventUnavailable;
            if (class_index(event, &reserve.class) == null) return error.UnknownClass;
        },
        .confirm_seats => |*confirm| {
            if (confirm.event_id != event.event_id) return error.EventUnavailable;
        },
        .check_seats, .get_event => |id| if (id != event.event_id) {
            return error.EventUnavailable;
        },
        .get_events => return error.InvalidNativeCommand,
    }
}

/// Compares the immutable configuration of a creation command or Event candidate.
/// Generated identities and creation time belong to the saved winner.
pub fn validate_configuration(requested: anytype, saved: *const Event) !void {
    comptime std.debug.assert(@TypeOf(requested) == *const CreateEvent or
        @TypeOf(requested) == *const Event);
    std.debug.assert(requested.classes.len <= class_count_max);
    std.debug.assert(saved.classes.len <= class_count_max);
    if (requested.timeout_seconds != saved.timeout_seconds) return error.EventConflict;
    if (!std.mem.eql(u8, requested.description, saved.description)) return error.EventConflict;
    if (requested.sale_window.starts_at != saved.sale_window.starts_at) return error.EventConflict;
    if (requested.sale_window.ends_at != saved.sale_window.ends_at) return error.EventConflict;
    if (requested.classes.len != saved.classes.len) return error.EventConflict;
    for (requested.classes, saved.classes) |*input, *stored| {
        if (input.total != stored.total) return error.EventConflict;
        if (!std.mem.eql(u8, input.tag.slice(), stored.tag.slice())) return error.EventConflict;
    }
}

pub const AdmissionOptions = struct {
    internal_ulid: u128 = 0,
    operation_id: u128,
    tenant: []const u8,
    result_queue: []const u8,
    now: operation.UnixSeconds,
};
pub const AdmissionSizes = struct {
    public_body: usize,
    context: usize,
    native_body: usize,
    result: usize,
    envelope: usize,
    logical_event: usize,
};

/// Native admission uses saved metadata without allocating native identities or performing effects.
/// Creation is proven with maximum-width synthetic IDs before a ledger or real IDs are allocated.
pub fn admit(
    arena: Allocator,
    command: *const Command,
    saved: ?*const Event,
    options: *const AdmissionOptions,
) !AdmissionSizes {
    if (command.* == .get_event or command.* == .get_events) return error.InvalidNativeCommand;
    try operation.validateTenant(options.tenant);
    const public_body = try encode_command(arena, command);
    var candidate: Event = undefined;
    const event = if (command.* == .create_event) event: {
        candidate = try admission_event(arena, &command.create_event, options);
        break :event &candidate;
    } else saved orelse return error.EventUnavailable;
    // Authorization and readiness precede class disclosure.
    if (!std.mem.eql(u8, event.tenant, options.tenant)) return error.EventUnavailable;
    if (command_event_id(command)) |id| {
        if (id != event.event_id) return error.EventUnavailable;
    }
    try validate_event(event);
    if (command.* != .create_event) switch (event.state) {
        .creating => return error.EventNotReady,
        .failed => return error.EventFailed,
        .ready => {},
    };
    if (command.* == .reserve_seats or command.* == .confirm_seats) {
        const sale = event.sale_window;
        if (options.now < sale.starts_at or options.now >= sale.ends_at) {
            return error.OutsideSaleWindow;
        }
        // The range check keeps this subtraction nonnegative and within i64.
        std.debug.assert(options.now >= 0);
        if (command.* == .reserve_seats and sale.ends_at - options.now <= event.timeout_seconds) {
            return error.OutsideSaleWindow;
        }
    }
    const attempt_id = if (command.* == .confirm_seats and
        command.confirm_seats.reservation_id == native_id_max) native_id_max - 1 else native_id_max;
    const context = try encode_context(
        arena,
        command,
        switch (command.*) {
            .reserve_seats, .confirm_seats => attempt_id,
            else => null,
        },
    );
    const native = try encode_native_body(arena, &.{
        .command = command,
        .event = event,
        .attempt_id = attempt_id,
    });
    const result = try admission_result(arena, command, event, attempt_id);
    const message = try processor_message.encode(arena, &.{
        .operation_id = options.operation_id,
        .internal_ulid = options.internal_ulid,
        .tenant = options.tenant,
        .result_queue = options.result_queue,
        .context = try parse_value(arena, context, processor_message.context_size_max),
        .body = try parse_value(arena, native, processor_message.body_size_max),
    });
    return .{
        .public_body = public_body.len,
        .context = context.len,
        .native_body = native.len,
        .result = result.len,
        .envelope = message.len,
        .logical_event = try bounded_size(event.*, event_size_max),
    };
}

pub fn command_event_id(command: *const Command) ?u128 {
    return switch (command.*) {
        .create_event, .get_events => null,
        .reserve_seats => |reserve| reserve.event_id,
        .confirm_seats => |confirm| confirm.event_id,
        .check_seats, .get_event => |id| id,
    };
}

pub fn uuid_text(arena: Allocator, id: u128) ![]const u8 {
    var buffer: [operation.uuid_string_size]u8 = undefined;
    return arena.dupe(u8, operation.uuidToString(id, &buffer));
}

fn admission_event(
    arena: Allocator,
    create: *const CreateEvent,
    options: *const AdmissionOptions,
) !Event {
    const classes = try arena.alloc(EventClass, create.classes.len);
    for (classes, create.classes, 0..) |*class, *input, index| {
        class.* = .{
            .tag = input.tag,
            .total = input.total,
            .tb_account_id = native_id_max - index - 2,
        };
    }
    return .{
        .tenant = options.tenant,
        .event_id = options.operation_id,
        .ledger = std.math.maxInt(u32),
        .timeout_seconds = create.timeout_seconds,
        .description = create.description,
        .created_at = options.now,
        .sale_window = create.sale_window,
        .capacity_account_id = native_id_max,
        .allocation_account_id = native_id_max - 1,
        .classes = classes,
        .state = .creating,
    };
}

fn admission_result(
    arena: Allocator,
    command: *const Command,
    event: *const Event,
    attempt_id: u128,
) ![]const u8 {
    var availability: [class_count_max]Availability = undefined;
    for (event.classes, availability[0..event.classes.len]) |*class, *observation| {
        observation.* = .{ .tag = class.tag, .total = class.total, .available = class.total };
    }
    const result: Result = .{ .success = switch (command.*) {
        .create_event => .{ .create_event = event.event_id },
        .reserve_seats => |reserve| .{ .reserve_seats = .{
            .request = reserve,
            .reservation_id = attempt_id,
        } },
        .confirm_seats => |confirm| .{ .confirm_seats = .{
            .event_id = confirm.event_id,
            .confirmation_id = attempt_id,
        } },
        .check_seats => |id| .{ .check_seats = .{
            .event_id = id,
            .classes = availability[0..event.classes.len],
        } },
        .get_event, .get_events => unreachable,
    } };
    return encode_result(arena, &result);
}

/// Raw JSON is bounded before parsing; decoded duplicate keys are errors at every depth.
pub fn decode_command(arena: Allocator, input: []const u8) !Command {
    const value = try parse_value(arena, input, operation.body_size_max);
    return command_from_value(arena, &value);
}

/// Intake may already have normalized number spellings. This validates that complete value.
pub fn command_from_value(arena: Allocator, value: *const std.json.Value) !Command {
    return parse_command(arena, value, false);
}

fn parse_command(
    arena: Allocator,
    value: *const std.json.Value,
    allow_legacy_confirmation_field: bool,
) !Command {
    _ = try bounded_size(value.*, operation.body_size_max);
    if (value.* != .object) return error.InvalidRequest;
    const name = try string_value(try required(value, "command"));
    if (std.mem.eql(u8, name, "create_event")) {
        try exact_fields(value, &.{
            "command", "classes", "timeout_seconds", "description", "sale_starts_at", "sale_ends_at",
        });
        const classes_value = try required(value, "classes");
        if (classes_value != .object) return error.InvalidClasses;
        try validate_class_count(classes_value.object.count());
        const classes = try arena.alloc(Class, classes_value.object.count());
        for (
            classes_value.object.keys(),
            classes_value.object.values(),
            classes,
        ) |tag, total, *class| {
            class.* = .{ .tag = try Tag.init(tag), .total = try positive_u32(total) };
        }
        std.mem.sort(Class, classes, {}, class_less_than);
        const command: Command = .{ .create_event = .{
            .classes = classes,
            .timeout_seconds = try positive_u32(try required(value, "timeout_seconds")),
            .description = try string_value(try required(value, "description")),
            .sale_window = try parse_sale_window(value),
        } };
        try validate_command(&command);
        return command;
    }
    if (std.mem.eql(u8, name, "reserve_seats")) {
        try exact_fields(value, &.{ "command", "event_id", "class", "quantity" });
        return .{ .reserve_seats = .{
            .event_id = try canonical_uuid(try string_value(try required(value, "event_id"))),
            .class = try Tag.init(try string_value(try required(value, "class"))),
            .quantity = try positive_u32(try required(value, "quantity")),
        } };
    }
    if (std.mem.eql(u8, name, "confirm_seats")) {
        const legacy_field = allow_legacy_confirmation_field and value.object.contains("pending_id");
        const id_field_name: []const u8 = if (legacy_field) "pending_id" else "reservation_id";
        try exact_fields(value, &.{ "command", "event_id", id_field_name });
        const event_id = try canonical_uuid(try string_value(try required(value, "event_id")));
        const id = try string_value(try required(value, id_field_name));
        return .{ .confirm_seats = .{
            .event_id = event_id,
            .reservation_id = if (legacy_field)
                try stored_reservation_id(id)
            else
                try native_uuid(id),
        } };
    }
    if (std.mem.eql(u8, name, "get_events")) {
        try exact_fields(value, &.{"command"});
        return .get_events;
    }
    const get_event = std.mem.eql(u8, name, "get_event");
    if (get_event or std.mem.eql(u8, name, "check_seats")) {
        try exact_fields(value, &.{ "command", "event_id" });
        const event_id = try canonical_uuid(
            try string_value(try required(value, "event_id")),
        );
        return if (get_event)
            .{ .get_event = event_id }
        else
            .{ .check_seats = event_id };
    }
    return error.UnknownCommand;
}

pub fn encode_command(arena: Allocator, command: *const Command) ![]const u8 {
    try validate_command(command);
    return encode_bounded(arena, command.*, operation.body_size_max);
}

pub fn validate_command(command: *const Command) !void {
    switch (command.*) {
        .create_event => |*create| {
            if (create.timeout_seconds == 0) return error.InvalidNumber;
            try validate_description(create.description);
            try create.sale_window.validate();
            try validate_class_count(create.classes.len);
            var supply: u64 = 0;
            for (create.classes, 0..) |*class, index| {
                try validate_tag(&class.tag);
                if (class.total == 0) return error.InvalidNumber;
                supply = std.math.add(u64, supply, class.total) catch return error.InvalidNumber;
                if (index > 0) try ordered_tags(&create.classes[index - 1].tag, &class.tag);
            }
            if (supply > supply_max) return error.InvalidNumber;
        },
        .reserve_seats => |*reserve| {
            try validate_tag(&reserve.class);
            if (reserve.quantity == 0) return error.InvalidNumber;
        },
        .confirm_seats => |*confirm| {
            try validate_native_id(confirm.reservation_id);
        },
        .check_seats, .get_event, .get_events => {},
    }
}

pub fn canonical_uuid(text: []const u8) !u128 {
    const id = operation.uuidFromString(text) catch return error.InvalidUUID;
    var buffer: [operation.uuid_string_size]u8 = undefined;
    if (!std.mem.eql(u8, text, operation.uuidToString(id, &buffer))) return error.InvalidUUID;
    return id;
}

pub fn validate_attempt_id(command: *const Command, attempt_id: u128) !void {
    try validate_native_id(attempt_id);
    if (command.* == .confirm_seats and attempt_id == command.confirm_seats.reservation_id) {
        return error.InvalidNativeID;
    }
}

fn native_uuid(text: []const u8) !u128 {
    const id = try canonical_uuid(text);
    try validate_native_id(id);
    return id;
}

// In-flight Context and saved Results may still encode the ID in decimal.
fn stored_reservation_id(text: []const u8) !u128 {
    return native_uuid(text) catch native_id(text);
}

pub fn native_id(text: []const u8) !u128 {
    if (text.len == 0 or text.len > 39) return error.InvalidNativeID;
    if (text[0] == '0') return error.InvalidNativeID;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidNativeID;
    const id = std.fmt.parseInt(u128, text, 10) catch return error.InvalidNativeID;
    try validate_native_id(id);
    return id;
}

pub fn validate_native_id(id: u128) !void {
    if (id == 0 or id > native_id_max) return error.InvalidNativeID;
}

pub fn positive_u32(value: std.json.Value) !u32 {
    switch (value) {
        .integer => |number| {
            if (number <= 0) return error.InvalidNumber;
            return std.math.cast(u32, number) orelse error.InvalidNumber;
        },
        .float => |number| {
            if (!std.math.isFinite(number)) return error.InvalidNumber;
            if (number < 1 or number > std.math.maxInt(u32)) return error.InvalidNumber;
            if (@trunc(number) != number) return error.InvalidNumber;
            return @intFromFloat(number);
        },
        else => return error.InvalidNumber,
    }
}

fn unix_seconds(value: std.json.Value) !operation.UnixSeconds {
    if (value != .integer) return error.InvalidTimestamp;
    if (value.integer < 0 or value.integer > timestamp_max) return error.InvalidTimestamp;
    return value.integer;
}

fn parse_sale_window(value: *const std.json.Value) !SaleWindow {
    return .{
        .starts_at = try unix_seconds(try required(value, "sale_starts_at")),
        .ends_at = try unix_seconds(try required(value, "sale_ends_at")),
    };
}

fn validate_description(description: []const u8) !void {
    if (description.len == 0 or description.len > description_size_max or
        !std.unicode.utf8ValidateSlice(description)) return error.InvalidDescription;
}

pub fn decode_event(arena: Allocator, input: []const u8) !Event {
    const value = try parse_value(arena, input, event_size_max);
    try exact_fields(
        &value,
        &.{
            "tenant",
            "event_id",
            "ledger",
            "timeout_seconds",
            "description",
            "created_at",
            "sale_starts_at",
            "sale_ends_at",
            "capacity_account_id",
            "allocation_account_id",
            "state",
            "classes",
        },
    );
    const classes_value = try required(&value, "classes");
    if (classes_value != .object) return error.InvalidClasses;
    try validate_class_count(classes_value.object.count());
    const classes = try arena.alloc(EventClass, classes_value.object.count());
    for (classes_value.object.keys(), classes_value.object.values(), classes) |tag, raw, *class| {
        try exact_fields(&raw, &.{ "total", "tb_account_id" });
        class.* = .{
            .tag = try Tag.init(tag),
            .total = try positive_u32(try required(&raw, "total")),
            .tb_account_id = try native_id(try string_value(try required(&raw, "tb_account_id"))),
        };
    }
    std.mem.sort(EventClass, classes, {}, event_class_less_than);
    const state = std.meta.stringToEnum(
        EventState,
        try string_value(try required(&value, "state")),
    ) orelse return error.InvalidState;
    const event: Event = .{
        .tenant = try string_value(try required(&value, "tenant")),
        .event_id = try canonical_uuid(try string_value(try required(&value, "event_id"))),
        .ledger = try positive_u32(try required(&value, "ledger")),
        .timeout_seconds = try positive_u32(try required(&value, "timeout_seconds")),
        .description = try string_value(try required(&value, "description")),
        .created_at = try unix_seconds(try required(&value, "created_at")),
        .sale_window = try parse_sale_window(&value),
        .capacity_account_id = try native_id(try string_value(try required(
            &value,
            "capacity_account_id",
        ))),
        .allocation_account_id = try native_id(try string_value(try required(
            &value,
            "allocation_account_id",
        ))),
        .classes = classes,
        .state = state,
    };
    try validate_event(&event);
    return event;
}

pub fn encode_event(arena: Allocator, event: *const Event) ![]const u8 {
    try validate_event(event);
    return encode_bounded(arena, event.*, event_size_max);
}

pub fn validate_key(key: *const EventKey) !void {
    try operation.validateTenant(key.tenant);
}

pub fn validate_event(event: *const Event) !void {
    try operation.validateTenant(event.tenant);
    try validate_description(event.description);
    if (event.created_at < 0 or event.created_at > timestamp_max) return error.InvalidTimestamp;
    try event.sale_window.validate();
    if (event.ledger == 0 or event.timeout_seconds == 0) return error.InvalidNumber;
    try validate_native_id(event.capacity_account_id);
    try validate_native_id(event.allocation_account_id);
    if (event.capacity_account_id == event.allocation_account_id) return error.DuplicateAccountID;
    _ = try total_supply(event);
    for (event.classes, 0..) |*class, index| {
        try validate_native_id(class.tb_account_id);
        if (class.tb_account_id == event.capacity_account_id) return error.DuplicateAccountID;
        if (class.tb_account_id == event.allocation_account_id) return error.DuplicateAccountID;
        for (event.classes[0..index]) |*previous| {
            if (previous.tb_account_id == class.tb_account_id) return error.DuplicateAccountID;
        }
    }
    _ = try bounded_size(event.*, event_size_max);
}

pub fn total_supply(event: *const Event) !u64 {
    try validate_class_count(event.classes.len);
    var total: u64 = 0;
    for (event.classes, 0..) |*class, index| {
        try validate_tag(&class.tag);
        if (class.total == 0) return error.InvalidNumber;
        total = std.math.add(u64, total, class.total) catch return error.InvalidNumber;
        if (index > 0) try ordered_tags(&event.classes[index - 1].tag, &class.tag);
    }
    if (total > supply_max) return error.InvalidNumber;
    std.debug.assert(total > 0);
    return total;
}

pub fn class_index(event: *const Event, tag: *const Tag) ?usize {
    std.debug.assert(event.classes.len <= class_count_max);
    for (event.classes, 0..) |*class, index| {
        if (std.mem.eql(u8, class.tag.slice(), tag.slice())) return index;
    }
    return null;
}

pub fn clone_event(arena: Allocator, event: *const Event) !Event {
    try validate_event(event);
    var copy = event.*;
    copy.tenant = try arena.dupe(u8, event.tenant);
    copy.description = try arena.dupe(u8, event.description);
    copy.classes = try arena.dupe(EventClass, event.classes);
    return copy;
}

fn event_class_less_than(_: void, left: EventClass, right: EventClass) bool {
    return std.mem.order(u8, left.tag.slice(), right.tag.slice()) == .lt;
}

fn validate_tag(tag: *const Tag) !void {
    if (tag.len == 0 or tag.len > tag_size_max) return error.InvalidTag;
    _ = try Tag.init(tag.slice());
}

pub fn parse_value(arena: Allocator, input: []const u8, size_max: usize) !std.json.Value {
    if (input.len > size_max) return error.InputTooLarge;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
        .max_value_len = size_max,
        .parse_numbers = true,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJSON,
    };
}

pub fn exact_fields(value: *const std.json.Value, names: []const []const u8) !void {
    if (value.* != .object) return error.InvalidRequest;
    if (value.object.count() != names.len) return error.InvalidFields;
    for (names) |name| if (!value.object.contains(name)) return error.InvalidFields;
}

pub fn required(value: *const std.json.Value, name: []const u8) !std.json.Value {
    if (value.* != .object) return error.InvalidRequest;
    return value.object.get(name) orelse error.InvalidFields;
}

pub fn string_value(value: std.json.Value) ![]const u8 {
    if (value != .string) return error.InvalidString;
    return value.string;
}

pub fn bounded_size(value: anytype, size_max: usize) !usize {
    var buffer: [256]u8 = undefined;
    var counter = std.Io.Writer.Discarding.init(&buffer);
    try std.json.Stringify.value(value, .{}, &counter.writer);
    if (counter.fullCount() > size_max) return error.EncodedValueTooLarge;
    return @intCast(counter.fullCount());
}

pub fn encode_bounded(arena: Allocator, value: anytype, size_max: usize) ![]const u8 {
    _ = try bounded_size(value, size_max);
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

fn class_less_than(_: void, left: Class, right: Class) bool {
    return std.mem.order(u8, left.tag.slice(), right.tag.slice()) == .lt;
}

fn validate_class_count(count: usize) !void {
    if (count == 0 or count > class_count_max) return error.InvalidClasses;
}

fn ordered_tags(previous: *const Tag, current: *const Tag) !void {
    if (std.mem.order(u8, previous.slice(), current.slice()) != .lt) return error.InvalidClasses;
}

fn field(json: anytype, name: []const u8, value: anytype) !void {
    try json.objectField(name);
    try json.write(value);
}

fn uuid_field(json: anytype, name: []const u8, id: u128) !void {
    var buffer: [operation.uuid_string_size]u8 = undefined;
    try field(json, name, operation.uuidToString(id, &buffer));
}

fn id_field(json: anytype, name: []const u8, id: u128) !void {
    var buffer: [39]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d}", .{id}) catch unreachable;
    try field(json, name, text);
}

fn write_command(json: anytype, command: *const Command, attempt_id: ?u128) !void {
    try json.beginObject();
    try field(json, "command", @tagName(command.*));
    switch (command.*) {
        .create_event => |*create| {
            try json.objectField("classes");
            try json.beginObject();
            for (create.classes) |*class| try field(json, class.tag.slice(), class.total);
            try json.endObject();
            try field(json, "timeout_seconds", create.timeout_seconds);
            try field(json, "description", create.description);
            try field(json, "sale_starts_at", create.sale_window.starts_at);
            try field(json, "sale_ends_at", create.sale_window.ends_at);
        },
        .reserve_seats => |*reserve| {
            try uuid_field(json, "event_id", reserve.event_id);
            try field(json, "class", reserve.class.slice());
            try field(json, "quantity", reserve.quantity);
            if (attempt_id) |id| try uuid_field(json, "reservation_id", id);
        },
        .confirm_seats => |*confirm| {
            try uuid_field(json, "event_id", confirm.event_id);
            try uuid_field(json, "reservation_id", confirm.reservation_id);
            if (attempt_id) |id| try uuid_field(json, "confirmation_id", id);
        },
        .check_seats, .get_event => |id| try uuid_field(json, "event_id", id),
        .get_events => {},
    }
    try json.endObject();
}

test "creation preserves decoded tags and orders classes by unsigned UTF-8 bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const command = try decode_command(arena.allocator(),
        \\{"command":"create_event","classes":{"é":2,"a":3," A ":4},"timeout_seconds":5,"description":"Matinée","sale_starts_at":0,"sale_ends_at":4500000000}
    );
    try std.testing.expectEqualStrings(" A ", command.create_event.classes[0].tag.slice());
    try std.testing.expectEqualStrings("a", command.create_event.classes[1].tag.slice());
    try std.testing.expectEqualStrings("é", command.create_event.classes[2].tag.slice());
    try std.testing.expectEqualStrings(
        \\{"command":"create_event","classes":{" A ":4,"a":3,"é":2},"timeout_seconds":5,"description":"Matinée","sale_starts_at":0,"sale_ends_at":4500000000}
    , try encode_command(arena.allocator(), &command));
}

test "commands reject decoded duplicates and scalar reserve admits one class only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const invalid = [_][]const u8{
        \\{"command":"create_event","classes":{"a":1,"\u0061":2},"timeout_seconds":1,"description":"Matinée","sale_starts_at":0,"sale_ends_at":4500000000}
        ,
        \\{"command":"check_seats","command":"check_seats","event_id":"00000000-0000-0000-0000-000000000000"}
        ,
        \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000000","class":["a","b"],"quantity":1}
        ,
        \\{"command":"confirm_seats","event_id":"00000000-0000-0000-0000-000000000000","class":{"a":1},"reservation_id":"00000000-0000-0000-0000-000000000001"}
        ,
    };
    for (invalid) |input| {
        if (decode_command(allocator, input)) |_| return error.InvalidCommandAccepted else |err| {
            try std.testing.expect(err != error.OutOfMemory);
        }
    }
    const reserve = try decode_command(allocator,
        \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000000","class":"a","quantity":4294967295}
    );
    try std.testing.expectEqual(@as(u32, 4_294_967_295), reserve.reserve_seats.quantity);
}

test "event metadata round trips owned tenant tags and immutable account identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input = try std.testing.allocator.dupe(u8,
        \\{"tenant":"tenant-a","event_id":"00000000-0000-0000-0000-000000000001","ledger":1001,"timeout_seconds":30,"description":"Matinée","created_at":0,"sale_starts_at":0,"sale_ends_at":4500000000,"capacity_account_id":"1","allocation_account_id":"2","state":"creating","classes":{"a":{"total":10,"tb_account_id":"3"}}}
    );
    defer std.testing.allocator.free(input);
    const event = try decode_event(arena.allocator(), input);
    @memset(input, 'x');
    try std.testing.expectEqualStrings("tenant-a", event.tenant);
    try std.testing.expectEqual(@as(u128, 3), event.classes[0].tb_account_id);
    try std.testing.expectEqual(@as(u64, 10), try total_supply(&event));
    _ = try decode_event(arena.allocator(), try encode_event(arena.allocator(), &event));
}

test "new Event details require sale metadata and stored legacy Results remain valid" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const legacy =
        \\{"event_id":"00000000-0000-0000-0000-000000000001","state":"ready","timeout_seconds":30,"classes":{"a":10}}
    ;
    const detail = try parse_value(arena, legacy, operation.result_size_max);
    try validate_completion(&.{ .success = detail });
    try std.testing.expectError(error.InvalidFields, validate_get_event_payload(&detail));
    const list = try parse_value(arena, "{\"events\":[" ++ legacy ++ "]}", operation.result_size_max);
    try validate_completion(&.{ .success = list });
    try std.testing.expectError(error.InvalidFields, validate_get_events_payload(&list));
}

test "Event creation validates description and ordered whole Unix seconds" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const input =
        \\{"command":"create_event","classes":{"a":1},"timeout_seconds":30,"description":"Matinée","sale_starts_at":0,"sale_ends_at":1}
    ;
    const command = try decode_command(arena, input);
    try std.testing.expectEqualStrings("Matinée", command.create_event.description);
    for ([_]std.json.Value{ .{ .integer = -1 }, .{ .float = 1.5 }, .{ .integer = timestamp_max + 1 } }) |bad| {
        var invalid = try parse_value(arena, input, operation.body_size_max);
        try invalid.object.put(arena, "sale_ends_at", bad);
        try std.testing.expectError(error.InvalidTimestamp, command_from_value(arena, &invalid));
    }
    var invalid = command;
    invalid.create_event.sale_window.starts_at = 1;
    try std.testing.expectError(error.InvalidSaleWindow, validate_command(&invalid));
    invalid = command;
    for ([_][]const u8{ "", "\xff", &@as([description_size_max + 1]u8, @splat('a')) }) |bad| {
        invalid.create_event.description = bad;
        try std.testing.expectError(error.InvalidDescription, validate_command(&invalid));
    }
}

test "reserve and confirm Context carry their generated transfer IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const reserve = try decode_command(arena.allocator(),
        \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":2}
    );
    try std.testing.expectEqualStrings(
        \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":2,"reservation_id":"00000000-0000-0000-0000-00000000007b"}
    , try encode_context(arena.allocator(), &reserve, 123));
    const confirm = try decode_command(arena.allocator(),
        \\{"command":"confirm_seats","event_id":"00000000-0000-0000-0000-000000000001","reservation_id":"00000000-0000-0000-0000-00000000007b"}
    );
    const decoded = try decode_context(
        arena.allocator(),
        try encode_context(arena.allocator(), &confirm, 124),
    );
    try std.testing.expectEqual(@as(u128, 123), decoded.command.confirm_seats.reservation_id);
    try std.testing.expectEqual(@as(?u128, 124), decoded.attempt_id);
    const confirm_context =
        \\{"command":"confirm_seats","event_id":"00000000-0000-0000-0000-000000000001","reservation_id":"00000000-0000-0000-0000-00000000007b","confirmation_id":"00000000-0000-0000-0000-00000000007c"}
    ;
    try std.testing.expectEqualStrings(
        confirm_context,
        try encode_context(arena.allocator(), &confirm, 124),
    );
    try std.testing.expectError(error.InvalidFields, decode_command(arena.allocator(), confirm_context));
    try std.testing.expectError(
        error.InvalidContext,
        decode_context(arena.allocator(), try encode_command(arena.allocator(), &confirm)),
    );
    try std.testing.expectError(
        error.InvalidNativeID,
        encode_context(arena.allocator(), &confirm, 123),
    );
    try std.testing.expectError(error.InvalidFields, decode_command(arena.allocator(),
        \\{"command":"confirm_seats","event_id":"00000000-0000-0000-0000-000000000001","class":"a","reservation_id":"00000000-0000-0000-0000-00000000007b"}
    ));
    const legacy_reserve = try decode_context(arena.allocator(),
        \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":2,"reservation_id":"123"}
    );
    try std.testing.expectEqual(@as(?u128, 123), legacy_reserve.attempt_id);
}

test "confirmation Context can decode the former pending reference with the posting ID" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const prefix = "{\"command\":\"confirm_seats\",\"event_id\":" ++
        "\"00000000-0000-0000-0000-000000000001\"";
    const posting = ",\"confirmation_id\":\"00000000-0000-0000-0000-00000000007c\"}";
    for ([_][]const u8{ "123", "00000000-0000-0000-0000-00000000007b" }) |id| {
        const legacy = try std.fmt.allocPrint(arena, "{s},\"pending_id\":\"{s}\"{s}", .{ prefix, id, posting });
        try std.testing.expectError(error.InvalidFields, decode_command(arena, legacy));
        const context = try decode_context(arena, legacy);
        try std.testing.expectEqual(@as(u128, 123), context.command.confirm_seats.reservation_id);
        try std.testing.expectEqual(@as(?u128, 124), context.attempt_id);
    }
    const both = prefix ++ ",\"pending_id\":\"123\"," ++
        "\"reservation_id\":\"00000000-0000-0000-0000-00000000007b\"" ++ posting;
    try std.testing.expectError(error.InvalidFields, decode_command(arena, both));
    try std.testing.expectError(error.InvalidFields, decode_context(arena, both));
}

test "confirmation accepts only canonical UUIDs in the native ID range" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const prefix = "{\"command\":\"confirm_seats\",\"event_id\":" ++
        "\"00000000-0000-0000-0000-000000000001\",\"reservation_id\":";
    const valid = [_]struct { uuid: []const u8, id: u128 }{
        .{ .uuid = "\"00000000-0000-0000-0000-000000000001\"", .id = 1 },
        .{ .uuid = "\"ffffffff-ffff-ffff-ffff-fffffffffffe\"", .id = native_id_max },
    };
    for (valid) |case| {
        const input = try std.mem.concat(arena, u8, &.{ prefix, case.uuid, "}" });
        const command = try decode_command(arena, input);
        try std.testing.expectEqual(case.id, command.confirm_seats.reservation_id);
        try std.testing.expectEqualStrings(input, try encode_command(arena, &command));
    }
    for ([_][]const u8{
        "1",
        "\"123\"",
        "\"00000000-0000-0000-0000-000000000000\"",
        "\"ffffffff-ffff-ffff-ffff-ffffffffffff\"",
        "\"00000000-0000-0000-0000-00000000007B\"",
        "\"0000000000000000000000000000007b\"",
        "\"00000000-0000-0000-0000-00000000007z\"",
    }) |id| {
        const input = try std.mem.concat(arena, u8, &.{ prefix, id, "}" });
        const value = try parse_value(arena, input, operation.body_size_max);
        try expect_invalid_command(arena, &value);
    }
}

test "seat Results validate exact fields and both current and stored reservation IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const payloads = [_][]const u8{
        \\{"event_id":"00000000-0000-0000-0000-000000000001","reservation_id":"ffffffff-ffff-ffff-ffff-fffffffffffe"}
        ,
        \\{"event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":1,"reservation_id":"00000000-0000-0000-0000-00000000007b"}
        ,
        \\{"event_id":"00000000-0000-0000-0000-000000000001","reservation_id":"340282366920938463463374607431768211454"}
        ,
        \\{"event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":1,"reservation_id":"123"}
        ,
    };
    for (payloads) |input| {
        const payload = try parse_value(allocator, input, operation.result_size_max);
        try validate_completion(&.{ .success = payload });
        var invalid = try parse_value(allocator, input, operation.result_size_max);
        try invalid.object.put(allocator, "reservation_id", .{ .string = "0" });
        try std.testing.expectError(error.InvalidNativeID, validate_completion(&.{ .success = invalid }));
        invalid = try parse_value(allocator, input, operation.result_size_max);
        try invalid.object.put(allocator, "pending_id", .{ .string = "1" });
        try std.testing.expectError(error.InvalidFields, validate_completion(&.{ .success = invalid }));
    }

    const confirmation = try parse_value(allocator,
        \\{"event_id":"00000000-0000-0000-0000-000000000001","confirmation_id":"ffffffff-ffff-ffff-ffff-fffffffffffe"}
    , operation.result_size_max);
    try validate_completion(&.{ .success = confirmation });
    var invalid = confirmation;
    try invalid.object.put(allocator, "confirmation_id", .{ .string = "123" });
    try std.testing.expectError(error.InvalidUUID, validate_completion(&.{ .success = invalid }));
    try invalid.object.put(allocator, "confirmation_id", .{ .string = "00000000-0000-0000-0000-000000000000" });
    try std.testing.expectError(error.InvalidNativeID, validate_completion(&.{ .success = invalid }));
    try invalid.object.put(allocator, "reservation_id", .{ .string = "123" });
    try std.testing.expectError(error.InvalidFields, validate_completion(&.{ .success = invalid }));
}

test "get_events preserves the largest whole prefix that fits the Result with escaped tags" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var classes: [class_count_max]Class = undefined;
    for (&classes, 0..) |*class, index| {
        var tag: [tag_size_max]u8 = @splat('"');
        tag[0] = @intCast('A' + index);
        class.* = .{ .tag = try Tag.init(&tag), .total = std.math.maxInt(u32) };
    }
    const fixture = try admission_event(arena, &.{
        .classes = &classes,
        .timeout_seconds = std.math.maxInt(u32),
        .description = "Matinée",
        .sale_window = .{ .starts_at = 0, .ends_at = 4_500_000_000 },
    }, &.{ .operation_id = 1, .tenant = "tenant-a", .result_queue = "completion", .now = 1 });
    var entries: [events_count_max]Event = undefined;
    for (&entries, 0..) |*entry, index| {
        entry.* = fixture;
        entry.event_id = entries.len - index;
    }
    const encoded = try encode_result(arena, &.{ .success = .{ .get_events = &entries } });
    const parsed = try operation.parseCompletionJSON(arena, encoded);
    try validate_completion(&parsed);
    const list = (try required(&parsed.success, "events")).array.items;
    try std.testing.expect(list.len > 0 and list.len < events_count_max);
    for (list, 0..) |*entry, index| {
        try std.testing.expectEqual(entries[index].event_id, try validate_get_event_payload(entry));
        try std.testing.expectEqual(
            std.math.maxInt(u32),
            (try required(entry, "classes")).object.get(classes[0].tag.slice()).?.integer,
        );
    }
    const next = try std.json.Stringify.valueAlloc(
        arena,
        EventDetails{ .event = &entries[list.len] },
        .{},
    );
    try std.testing.expect(encoded.len + 1 + next.len > operation.result_size_max);
}

test "31 maximum classes pass real serialization admission before generated identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var classes: [31]Class = undefined;
    for (&classes, 0..) |*class, index| {
        var bytes: [54]u8 = @splat('"');
        bytes[0] = @intCast('A' + index);
        class.* = .{ .tag = try Tag.init(&bytes), .total = std.math.maxInt(u32) };
    }
    const command: Command = .{ .create_event = .{
        .classes = &classes,
        .timeout_seconds = std.math.maxInt(u32),
        .description = "Matinée",
        .sale_window = .{ .starts_at = 0, .ends_at = 4_500_000_000 },
    } };
    const options: AdmissionOptions = .{
        .operation_id = std.math.maxInt(u128),
        .tenant = &@as([64]u8, @splat('\x00')),
        .result_queue = &@as([2048]u8, @splat('\"')),
        .now = 1,
    };
    const sizes = try admit(allocator, &command, null, &options);
    try std.testing.expect(sizes.public_body <= 4096);
    try std.testing.expectEqual(sizes.public_body, sizes.context);
    try std.testing.expect(sizes.native_body < 33329);
    try std.testing.expect(sizes.envelope < 115328);
    const event = try admission_event(allocator, &command.create_event, &options);
    try std.testing.expectEqual(@as(u64, 133_143_986_145), try total_supply(&event));
    const native = try parse_value(allocator, try encode_native_body(allocator, &.{
        .command = &command,
        .event = &event,
        .attempt_id = 1,
    }), processor_message.body_size_max);
    try std.testing.expectEqual(
        @as(usize, 33),
        native.object.get("create_accounts").?.array.items.len,
    );
    try std.testing.expectEqual(
        @as(usize, 31),
        native.object.get("create_transfers").?.array.items.len,
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        native.object.get("lookup_accounts").?.array.items.len,
    );
    var ready = event;
    ready.state = .ready;
    const check: Command = .{ .check_seats = event.event_id };
    const check_sizes = try admit(allocator, &check, &ready, &options);
    try std.testing.expect(check_sizes.result < operation.result_size_max);
    const public = try parse_value(
        allocator,
        try admission_result(allocator, &check, &ready, 1),
        operation.result_size_max,
    );
    try std.testing.expectEqual(
        @as(usize, 31),
        public.object.get("payload").?.object.get("classes").?.object.count(),
    );
    const details = try encode_result(allocator, &.{ .success = .{ .get_event = &ready } });
    const result = try operation.parseCompletionJSON(allocator, details);
    try validate_completion(&result);
    try std.testing.expectEqual(ready.event_id, try validate_get_event_payload(&result.success));
    const totals = result.success.object.get("classes").?;
    try std.testing.expectEqual(class_count_max, totals.object.count());
    for (&classes) |*class| {
        const total = try positive_u32(totals.object.get(class.tag.slice()).?);
        try std.testing.expectEqual(class.total, total);
    }
}

test "all commands enforce exact fields types numbers and canonical identifiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bases = [_][]const u8{
        \\{"command":"create_event","classes":{"a":1},"timeout_seconds":1,"description":"Matinée","sale_starts_at":0,"sale_ends_at":4500000000}
        ,
        \\{"command":"reserve_seats","event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":1}
        ,
        \\{"command":"confirm_seats","event_id":"00000000-0000-0000-0000-000000000001","reservation_id":"00000000-0000-0000-0000-000000000001"}
        ,
        \\{"command":"check_seats","event_id":"00000000-0000-0000-0000-000000000001"}
        ,
        \\{"command":"get_event","event_id":"00000000-0000-0000-0000-000000000001"}
        ,
    };
    for (bases) |input| {
        const command = try decode_command(allocator, input);
        const canonical = try encode_command(allocator, &command);
        try std.testing.expectEqualStrings(input, canonical);
        const object = try parse_value(allocator, input, 4096);
        for (object.object.keys()) |key| {
            var missing = try parse_value(allocator, input, 4096);
            _ = missing.object.orderedRemove(key);
            try expect_invalid_command(allocator, &missing);
            var wrong = try parse_value(allocator, input, 4096);
            try wrong.object.put(allocator, key, .null);
            try expect_invalid_command(allocator, &wrong);
        }
        for ([_][]const u8{
            "tenant",
            "ledger",
            "event",
            "flags",
            "result_queue",
            "classes_extra",
        }) |key| {
            var extra = try parse_value(allocator, input, 4096);
            try extra.object.put(allocator, key, .{ .integer = 1 });
            try expect_invalid_command(allocator, &extra);
        }
    }
    for ([_][]const u8{
        "0",
        "-0",
        "-0.0",
        "1.5",
        "4294967296",
        "-1",
        "\"1\"",
        "null",
        "true",
        "1e100",
        "1e-100",
    }) |number| {
        try std.testing.expectError(
            error.InvalidNumber,
            positive_u32(try parse_value(allocator, number, 4096)),
        );
    }
    for ([_][]const u8{
        "01",
        "0",
        "-1",
        "+1",
        " 1",
        "1 ",
        "1.0",
        "1e0",
        "１",
        "",
        "340282366920938463463374607431768211455",
        "340282366920938463463374607431768211456",
    }) |id| {
        try std.testing.expectError(error.InvalidNativeID, native_id(id));
    }
    try std.testing.expectEqual(
        native_id_max,
        try native_id("340282366920938463463374607431768211454"),
    );
    try std.testing.expectEqual(
        @as(u128, 0),
        try canonical_uuid("00000000-0000-0000-0000-000000000000"),
    );
    try std.testing.expectError(
        error.InvalidUUID,
        canonical_uuid("00112233-4455-6677-8899-AABBCCDDEEFF"),
    );
}

fn expect_invalid_command(arena: Allocator, value: *const std.json.Value) !void {
    if (command_from_value(arena, value)) |_| return error.InvalidCommandAccepted else |err| {
        try std.testing.expect(err != error.OutOfMemory);
    }
}

test "tag byte boundaries permit distinct Unicode spellings and exclude every control" {
    _ = try Tag.init(&@as([54]u8, @splat('a')));
    _ = try Tag.init(std.mem.asBytes(&@as([27][2]u8, @splat("é".*))));
    _ = try Tag.init(" ");
    _ = try Tag.init("Capacity");
    _ = try Tag.init("\u{200d}");
    for ([_][]const u8{ "", &@as([55]u8, @splat('a')), std.mem.asBytes(&@as([28][2]u8, @splat("é".*))), "capacity", "allocation", "\xff" }) |text| {
        try std.testing.expectError(error.InvalidTag, Tag.init(text));
    }
    for (0..0xa0) |codepoint| {
        if (codepoint > 0x1f and codepoint < 0x7f) continue;
        var bytes: [4]u8 = undefined;
        const size = try std.unicode.utf8Encode(@intCast(codepoint), &bytes);
        try std.testing.expectError(error.InvalidTag, Tag.init(bytes[0..size]));
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const command = try decode_command(arena.allocator(),
        \\{"command":"create_event","classes":{"é":1,"é":1," A ":1,"a":1},"timeout_seconds":1,"description":"Matinée","sale_starts_at":0,"sale_ends_at":4500000000}
    );
    try std.testing.expectEqual(@as(usize, 4), command.create_event.classes.len);
    try std.testing.expectEqualStrings("é", command.create_event.classes[2].tag.slice());
    try std.testing.expectError(error.InvalidTag, decode_command(arena.allocator(),
        \\{"command":"create_event","classes":{"\u0063apacity":1},"timeout_seconds":1,"description":"Matinée","sale_starts_at":0,"sale_ends_at":4500000000}
    ));
}

test "raw and compact boundaries reject entire inputs without admitting prefixes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const input =
        \\{"command":"check_seats","event_id":"00000000-0000-0000-0000-000000000001"}
    ;
    const padded = try allocator.alloc(u8, 4097);
    @memset(padded, ' ');
    @memcpy(padded[0..input.len], input);
    _ = try decode_command(allocator, padded[0..4096]);
    try std.testing.expectError(error.InputTooLarge, decode_command(allocator, padded));
    for ([_]usize{ 4096, 98304, 16384 }) |limit| {
        const text = try allocator.alloc(u8, limit - 1);
        @memset(text, 'x');
        try std.testing.expectEqual(limit, try bounded_size(text[0 .. limit - 2], limit));
        try std.testing.expectError(
            error.EncodedValueTooLarge,
            encode_bounded(allocator, text, limit),
        );
    }
    const completion = try std.fmt.allocPrint(
        allocator,
        "{{\"type\":\"SUCCESS\",\"payload\":\"{s}\"}}",
        .{&@as([98304 - 31]u8, @splat('x'))},
    );
    try std.testing.expectEqual(@as(usize, 98304), completion.len);
    _ = try operation.parseCompletionJSON(allocator, completion);
    const too_large = try std.fmt.allocPrint(
        allocator,
        "{{\"type\":\"SUCCESS\",\"payload\":\"{s}\"}}",
        .{&@as([98304 - 30]u8, @splat('x'))},
    );
    try std.testing.expectError(
        error.ResultTooLarge,
        operation.parseCompletionJSON(allocator, too_large),
    );
}

test "admission authorizes event identity before readiness and class existence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const request: Command = .{ .reserve_seats = .{
        .event_id = 1,
        .class = try Tag.init("unknown"),
        .quantity = 1,
    } };
    const options: AdmissionOptions = .{
        .operation_id = 2,
        .tenant = "tenant-a",
        .result_queue = "https://sqs.example.invalid/results",
        .now = 1,
    };
    var event = try decode_event(allocator,
        \\{"tenant":"tenant-b","event_id":"00000000-0000-0000-0000-000000000001","ledger":1,"timeout_seconds":1,"description":"Matinée","created_at":0,"sale_starts_at":0,"sale_ends_at":4500000000,"capacity_account_id":"1","allocation_account_id":"2","state":"creating","classes":{"a":{"total":10,"tb_account_id":"3"}}}
    );
    try std.testing.expectError(error.EventUnavailable, admit(allocator, &request, null, &options));
    try std.testing.expectError(
        error.EventUnavailable,
        admit(allocator, &request, &event, &options),
    );
    event.tenant = "tenant-a";
    event.event_id = 3;
    try std.testing.expectError(
        error.EventUnavailable,
        admit(allocator, &request, &event, &options),
    );
    event.event_id = 1;
    try std.testing.expectError(error.EventNotReady, admit(allocator, &request, &event, &options));
    event.state = .failed;
    try std.testing.expectError(error.EventFailed, admit(allocator, &request, &event, &options));
    event.state = .ready;
    try std.testing.expectError(error.UnknownClass, admit(allocator, &request, &event, &options));
}

test "reserve and full confirm serializers bind authorized accounts and exact public Results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const event = try decode_event(allocator,
        \\{"tenant":"tenant-a","event_id":"00000000-0000-0000-0000-000000000001","ledger":1001,"timeout_seconds":30,"description":"Matinée","created_at":0,"sale_starts_at":0,"sale_ends_at":4500000000,"capacity_account_id":"1","allocation_account_id":"2","state":"ready","classes":{"a":{"total":10,"tb_account_id":"3"}}}
    );
    const options: AdmissionOptions = .{
        .operation_id = 2,
        .tenant = "tenant-a",
        .result_queue = "https://sqs.example.invalid/results",
        .now = 1,
    };
    const reserve: Command = .{ .reserve_seats = .{
        .event_id = 1,
        .class = try Tag.init("a"),
        .quantity = 2,
    } };
    _ = try admit(allocator, &reserve, &event, &options);
    const native = try encode_native_body(
        allocator,
        &.{ .command = &reserve, .event = &event, .attempt_id = 123 },
    );
    try std.testing.expectEqualStrings(
        \\{"create_accounts":[],"create_transfers":[{"id":"123","alias":"reserve-a","debit_account_id":"3","credit_account_id":"2","amount":"2","ledger":1001,"code":2,"flags":["pending"],"timeout":30}],"lookup_accounts":[]}
    , native);
    const context = try decode_context(allocator, try encode_context(allocator, &reserve, 123));
    try std.testing.expectEqual(@as(?u128, 123), context.attempt_id);
    const confirm: Command = .{ .confirm_seats = .{
        .event_id = 1,
        .reservation_id = 123,
    } };
    _ = try admit(allocator, &confirm, &event, &options);
    try std.testing.expectEqualStrings(
        \\{"create_accounts":[],"create_transfers":[{"id":"124","alias":"confirm","debit_account_id":"0","credit_account_id":"2","amount":"340282366920938463463374607431768211455","ledger":1001,"code":2,"flags":["post_pending_transfer"],"pending_id":"123"}],"lookup_accounts":[]}
    , try encode_native_body(
        allocator,
        &.{ .command = &confirm, .event = &event, .attempt_id = 124 },
    ));
    const reserve_result: Result = .{ .success = .{ .reserve_seats = .{
        .request = reserve.reserve_seats,
        .reservation_id = 123,
    } } };
    try std.testing.expectEqualStrings(
        \\{"type":"SUCCESS","payload":{"event_id":"00000000-0000-0000-0000-000000000001","class":"a","quantity":2,"reservation_id":"00000000-0000-0000-0000-00000000007b"}}
    , try encode_result(allocator, &reserve_result));
    const confirm_result: Result = .{ .success = .{ .confirm_seats = .{
        .event_id = 1,
        .confirmation_id = 124,
    } } };
    try std.testing.expectEqualStrings(
        \\{"type":"SUCCESS","payload":{"event_id":"00000000-0000-0000-0000-000000000001","confirmation_id":"00000000-0000-0000-0000-00000000007c"}}
    , try encode_result(allocator, &confirm_result));
    try std.testing.expectEqualStrings(
        \\{"type":"FAILURE","payload":{"code":"invalid_request"}}
    , try encode_result(allocator, &.{ .failure = .invalid_request }));
    try std.testing.expectError(
        error.InvalidContext,
        decode_context(allocator, try encode_command(allocator, &reserve)),
    );
    try std.testing.expectError(error.InvalidContext, encode_context(allocator, &reserve, null));
}

test "class count and normalized integers retain the accepted ceiling and number semantics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]usize{ 0, 1, 31, 32 }) |count| {
        const classes = try allocator.alloc(Class, count);
        for (classes, 0..) |*class, index| {
            const text = try std.fmt.allocPrint(allocator, "class-{d:0>2}", .{index});
            class.* = .{ .tag = try Tag.init(text), .total = 1 };
        }
        const command: Command = .{ .create_event = .{
            .classes = classes,
            .timeout_seconds = 1,
            .description = "Matinée",
            .sale_window = .{ .starts_at = 0, .ends_at = 2 },
        } };
        if (count == 0 or count == 32) {
            try std.testing.expectError(error.InvalidClasses, encode_command(allocator, &command));
        } else {
            const decoded = try decode_command(allocator, try encode_command(allocator, &command));
            try std.testing.expectEqual(count, decoded.create_event.classes.len);
        }
    }
    const parsed = try operation.parseInputJSON(allocator,
        \\{"id":"00000000-0000-0000-0000-000000000001","name":"SeatReservation","body":{"command":"create_event","classes":{"a":1e0},"timeout_seconds":1.0,"description":"Matinée","sale_starts_at":0,"sale_ends_at":4500000000}}
    , .{ .tenant = "tenant-a", .now = 1 });
    const envelope = try processor_message.encode(allocator, &.{
        .operation_id = parsed.id,
        .tenant = parsed.tenant,
        .body = parsed.body.?,
        .context = .null,
    });
    const message = try processor_message.decode(allocator, envelope);
    const command = try command_from_value(allocator, &message.body);
    try std.testing.expectEqual(@as(u32, 1), command.create_event.classes[0].total);
    try std.testing.expectEqual(@as(u32, 1), command.create_event.timeout_seconds);
}

test "metadata and Context accept exact raw boundaries and reject over-boundary input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const event_text =
        \\{"tenant":"tenant-a","event_id":"00000000-0000-0000-0000-000000000001","ledger":1,"timeout_seconds":1,"description":"Matinée","created_at":0,"sale_starts_at":0,"sale_ends_at":4500000000,"capacity_account_id":"1","allocation_account_id":"2","state":"creating","classes":{"a":{"total":1,"tb_account_id":"3"}}}
    ;
    const raw_event = try allocator.alloc(u8, 16385);
    @memset(raw_event, ' ');
    @memcpy(raw_event[0..event_text.len], event_text);
    _ = try decode_event(allocator, raw_event[0..16384]);
    try std.testing.expectError(error.InputTooLarge, decode_event(allocator, raw_event));
    const context_text =
        \\{"command":"check_seats","event_id":"00000000-0000-0000-0000-000000000001"}
    ;
    const raw_context = try allocator.alloc(u8, 4097);
    @memset(raw_context, ' ');
    @memcpy(raw_context[0..context_text.len], context_text);
    _ = try decode_context(allocator, raw_context[0..4096]);
    try std.testing.expectError(error.InputTooLarge, decode_context(allocator, raw_context));
}
