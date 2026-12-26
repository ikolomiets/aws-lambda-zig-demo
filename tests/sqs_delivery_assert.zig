const std = @import("std");
const sqs_queue = @import("sqs_queue");

/// Each input must abort in the adapter. Returning normally or propagating a parse error fails.
pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    _ = try sqs_queue.parse_event(init.arena.allocator(), args.next().?);
}
