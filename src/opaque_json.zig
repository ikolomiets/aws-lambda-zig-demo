const std = @import("std");

pub const stringify_depth_max = 256;

/// Retains field presence and preserves number text in opaque JSON.
pub const Field = struct {
    value: ?std.json.Value = null,

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Field {
        var exact_options = options;
        exact_options.parse_numbers = false;
        return .{ .value = try std.json.Value.jsonParse(allocator, source, exact_options) };
    }
};

/// Guard the standard serializer's fixed nesting stack before visiting untrusted JSON.
pub fn fits_depth(value: *const std.json.Value, comptime depth_max: usize) bool {
    comptime std.debug.assert(depth_max <= stringify_depth_max);
    const root: *const [1]std.json.Value = @ptrCast(value);
    var remaining: [depth_max + 1][]const std.json.Value = undefined;
    remaining[0] = root;
    var height: usize = 1;
    while (height > 0) {
        const siblings = &remaining[height - 1];
        if (siblings.len == 0) {
            height -= 1;
            continue;
        }
        const children: ?[]const std.json.Value = switch (siblings.*[0]) {
            .array => |array| array.items,
            .object => |object| object.values(),
            else => null,
        };
        siblings.* = siblings.*[1..];
        if (children) |values| {
            if (height > depth_max) return false;
            remaining[height] = values;
            height += 1;
        }
    }
    return true;
}
