const std = @import("std");

const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
pub const Text = [26]u8;

pub fn generate(io: std.Io) !u128 {
    const timestamp_ms = std.Io.Clock.real.now(io).toMilliseconds();
    const timestamp = std.math.cast(u48, timestamp_ms) orelse return error.InvalidTimestamp;
    return generate_at(io, timestamp);
}

pub fn generate_monotonic(io: std.Io, previous: u128) !u128 {
    const timestamp_ms = @max(0, std.Io.Clock.real.now(io).toMilliseconds());
    const timestamp = std.math.cast(u48, timestamp_ms) orelse return error.IDGenerationFailed;
    if (timestamp > previous >> 80) return generate_at(io, timestamp);

    // Increment the entire ID to stay ordered after clock rollback or entropy overflow.
    return std.math.add(u128, previous, 1) catch return error.IDGenerationFailed;
}

fn generate_at(io: std.Io, timestamp: u48) !u128 {
    var random: [10]u8 = undefined;
    try io.randomSecure(&random);
    return (@as(u128, timestamp) << 80) | std.mem.readInt(u80, &random, .big);
}

pub fn encode(value: u128) Text {
    var text: Text = undefined;
    var remaining = value;
    for (0..text.len) |index| {
        text[text.len - 1 - index] = alphabet[@as(u5, @truncate(remaining))];
        remaining >>= 5;
    }
    std.debug.assert(remaining == 0);
    return text;
}

/// Internal storage and transport use the canonical uppercase spelling.
pub fn decode(text: []const u8) !u128 {
    if (text.len != @sizeOf(Text) or text[0] > '7') return error.InvalidULID;
    var value: u128 = 0;
    for (text) |char| {
        const digit = std.mem.indexOfScalar(u8, alphabet, char) orelse return error.InvalidULID;
        value = (value << 5) | digit;
    }
    return value;
}

test "generation combines Unix milliseconds with ten bytes of secure entropy" {
    const Fixed = struct {
        fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .real);
            return .{ .nanoseconds = 0x01563e3ab5d3 * std.time.ns_per_ms + 999 };
        }

        fn random(_: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
            @memcpy(bytes, &[_]u8{ 0xd6, 0x76, 0x4c, 0x61, 0xef, 0xb9, 0x93, 0x02, 0xbd, 0x5b });
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.now = Fixed.now;
    vtable.randomSecure = Fixed.random;
    const io: std.Io = .{ .userdata = null, .vtable = &vtable };
    try std.testing.expectEqualStrings("01ARZ3NDEKTSV4RRFFQ69G5FAV", &encode(try generate(io)));
}

test "ULID canonical encoding covers the entire u128 range" {
    for ([_]u128{ 0, 0x01563e3ab5d3d6764c61efb99302bd5b, std.math.maxInt(u128) }, [_][]const u8{
        "00000000000000000000000000", "01ARZ3NDEKTSV4RRFFQ69G5FAV", "7ZZZZZZZZZZZZZZZZZZZZZZZZZ",
    }) |value, text| {
        try std.testing.expectEqualStrings(text, &encode(value));
        try std.testing.expectEqual(value, try decode(text));
    }
    for ([_][]const u8{ "", "80000000000000000000000000", "0000000000000000000000000I" }) |bad| {
        try std.testing.expectError(error.InvalidULID, decode(bad));
    }
}
