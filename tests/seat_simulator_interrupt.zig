const std = @import("std");
const cli = @import("seat_simulator_cli");
const http = @import("load_http");
const Io = std.Io;
const ns_per_s = std.time.ns_per_s;

const Case = enum {
    preflight,
    queued_reserve,
    drain,
    cancel,
    scheduled_drain,
    cleanup_failure,
    live_wait,
    blocked_setup,
    blocked_cleanup,
    blocked_drain,
    blocked_scheduled_drain,
    blocked_cancel,
    blocked_empty_drain,
    slow_normal_run,

    fn watchdog_case(case: Case) bool {
        return switch (case) {
            .blocked_setup,
            .blocked_cleanup,
            .blocked_drain,
            .blocked_scheduled_drain,
            .blocked_cancel,
            .blocked_empty_drain,
            .slow_normal_run,
            => true,
            else => false,
        };
    }

    fn at_gate(case: Case, line: []const u8) bool {
        const prefix = switch (case) {
            .preflight => "progress phase=preflight phase_index=0 elapsed_ns=1500000000 ",
            .queued_reserve, .blocked_empty_drain => "progress phase=active phase_index=1 elapsed_ns=3200000000 ",
            .drain, .cancel, .cleanup_failure, .blocked_cleanup, .blocked_drain, .blocked_cancel => "progress phase=active phase_index=1 elapsed_ns=8700000000 ",
            .scheduled_drain => "progress phase=drain phase_index=2 elapsed_ns=8700000000 ",
            .blocked_scheduled_drain => "drain phase=drain ",
            .blocked_setup, .slow_normal_run => "startup phase=startup ",
            .live_wait => "ready live_wait",
        };
        return std.mem.startsWith(u8, line, prefix);
    }
};

pub fn main(init: std.process.Init) !u8 {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    const exe = args.next().?;
    if (args.next()) |name| {
        return try run_child(init, std.meta.stringToEnum(Case, name).?, args.next().?);
    }

    const io = init.io;
    const dir = Io.Dir.cwd();
    var id: [16]u8 = undefined;
    try io.randomSecure(&id);
    const parent = try std.fmt.allocPrint(init.arena.allocator(), "/tmp/seat-simulator-interrupt-{x}", .{&id});
    try dir.createDir(io, parent, .fromMode(0o700));
    defer dir.deleteTree(io, parent) catch {};
    for (std.enums.values(Case)) |case| {
        const Result = union(enum) { run: anyerror!void, timeout: Io.Cancelable!void };
        var results: [2]Result = undefined;
        var select: Io.Select(Result) = .init(io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.run, verify_child, .{ io, init.gpa, exe, parent, case });
        const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };
        try select.concurrent(.timeout, Io.Timeout.sleep, .{ timeout, io });
        switch (try select.await()) {
            .run => |result| result catch |err| {
                std.log.err("{s}: {s}", .{ @tagName(case), @errorName(err) });
                return err;
            },
            .timeout => {
                std.log.err("{s}: subprocess timed out", .{@tagName(case)});
                return error.ProcessTimeout;
            },
        }
    }
    return 0;
}

fn verify_child(io: Io, allocator: std.mem.Allocator, exe: []const u8, parent: []const u8, case: Case) !void {
    var child = try std.process.spawn(io, .{
        .argv = &.{ exe, @tagName(case), parent },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = if (case == .cleanup_failure or case.watchdog_case()) .pipe else .inherit,
    });
    defer child.kill(io);
    if (case.watchdog_case()) return verify_watchdog(io, allocator, &child, case);
    var buffer: [1024]u8 = undefined;
    var output = child.stdout.?.readerStreaming(io, &buffer);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var report: Io.Writer.Allocating = .init(arena.allocator());
    var run_path: ?[]const u8 = null;
    var signals: u8 = 0;
    var first_signal: ?Io.Timestamp = null;
    while (try output.interface.takeDelimiter('\n')) |line| {
        if (case.at_gate(line)) {
            if (signals != 0) return error.DuplicateReadiness;
            first_signal = Io.Clock.awake.now(io);
            try std.posix.kill(child.id.?, .INT);
            signals += 1;
            if (case != .live_wait) try child.stdin.?.writeStreamingAll(io, "\n");
        }
        if (case == .cancel and std.mem.startsWith(u8, line, "drain phase=")) {
            try std.testing.expectEqual(1, signals);
            try std.posix.kill(child.id.?, .INT);
            signals += 1;
            try child.stdin.?.writeStreamingAll(io, "\n");
        }
        if (std.mem.indexOf(u8, line, " run_directory=")) |index| {
            const quoted = line[index + " run_directory=".len ..];
            run_path = try std.json.parseFromSliceLeaky([]const u8, arena.allocator(), quoted, .{
                .allocate = .alloc_always,
            });
        }
        try report.writer.print("{s}\n", .{line});
    }
    errdefer {
        const trace = report.written();
        std.log.err("child output (tail):\n{s}", .{trace[trace.len -| 2000..]});
    }
    if (case == .cleanup_failure) {
        var stderr_buffer: [256]u8 = undefined;
        var stderr = child.stderr.?.readerStreaming(io, &stderr_buffer);
        const diagnostics = try stderr.interface.allocRemaining(arena.allocator(), .limited(2048));
        try std.testing.expectEqual(1, std.mem.count(u8, diagnostics, "stop_reason=interrupted"));
        try contains(diagnostics, "seat-simulator: WriteFailed");
        try std.testing.expectEqual(0, std.mem.count(u8, report.written(), "status=completed"));
    } else {
        try std.testing.expectEqual(1, std.mem.count(u8, report.written(), "stop_reason=interrupted"));
    }
    try std.testing.expectEqual(@as(u8, if (case == .cancel) 2 else 1), signals);
    try std.testing.expectEqualDeep(std.process.Child.Term{ .exited = 130 }, try child.wait(io));
    const exit_ms = first_signal.?.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    try std.testing.expect(exit_ms < 4000);
    if (case == .live_wait) return;
    const dir = try Io.Dir.openDirAbsolute(io, run_path orelse return error.MissingRunDirectory, .{});
    defer dir.close(io);
    const recovery = try dir.readFileAlloc(io, "recovery.jsonl", arena.allocator(), .limited(4096));
    const log = try dir.readFileAlloc(io, "run.log", arena.allocator(), .limited(128 * 1024));
    try std.testing.expectEqual(1, std.mem.count(u8, log, "final status=interrupted"));
    const final = last_line(report.written());
    if (case == .cleanup_failure) {
        try contains(log, "seat-simulator: WriteFailed");
    } else {
        try contains(final, "final status=interrupted");
        try contains(log, final);
    }
    switch (case) {
        .preflight => {
            try contains(final, "elapsed_ns=1700000000 ");
            try contains(final, "visits_ended=0 visits_interrupted=0");
            try contains(final, "posts=1 gets=1");
        },
        .queued_reserve => {
            try contains(final, "elapsed_ns=3200000000 ");
            try contains(final, "posts=4 gets=0 reservations=0");
            try contains(report.written(), "dispositions=success,success,unsent");
            try std.testing.expectEqual(0, recovery.len);
            return;
        },
        .drain, .cancel, .scheduled_drain => {
            try contains(final, switch (case) {
                .cancel => "elapsed_ns=8700000000 ",
                .scheduled_drain => "elapsed_ns=8800000000 ",
                else => "elapsed_ns=8900000000 ",
            });
            try contains(final, "visits_ended=1 visits_interrupted=1");
            try contains(final, "posts=5 gets=5");
            try contains(report.written(), "dispositions=success,success,unresolved");
        },
        .cleanup_failure => {},
        else => unreachable,
    }
    if (case != .cleanup_failure) try contains(final, "unresolved=1 stop_reason=interrupted");
    try std.testing.expectEqual(1, std.mem.count(u8, recovery, "\n"));
    const record = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), recovery, .{});
    const original = record.object.get("original_input_base64").?.string;
    const decoder = std.base64.standard.Decoder;
    const request = try arena.allocator().alloc(u8, try decoder.calcSizeForSlice(original));
    try decoder.decode(request, original);
    try contains(request, if (case == .preflight) "get_event" else "reserve_seats");
}

fn verify_watchdog(io: Io, allocator: std.mem.Allocator, child: *std.process.Child, case: Case) !void {
    var buffer: [1024]u8 = undefined;
    var output = child.stdout.?.readerStreaming(io, &buffer);
    const stdin = child.stdin.?;
    var started: ?Io.Timestamp = null;
    var final = false;
    var reported_drain = false;
    while (try output.interface.takeDelimiter('\n')) |line| {
        if (case.at_gate(line)) {
            try std.testing.expect(started == null);
            if (case == .blocked_scheduled_drain) try Io.sleep(io, .fromMilliseconds(900), .awake);
            started = Io.Clock.awake.now(io);
            if (case == .slow_normal_run) {
                try Io.sleep(io, .fromMilliseconds(5300), .awake);
            } else {
                try std.posix.kill(child.id.?, .INT);
            }
            if (case != .blocked_setup and case != .blocked_scheduled_drain) {
                try stdin.writeStreamingAll(io, "\n");
            }
        }
        if (std.mem.startsWith(u8, line, "drain phase=")) {
            reported_drain = true;
            if (case == .blocked_cancel) {
                try Io.sleep(io, .fromMilliseconds(500), .awake);
                started = Io.Clock.awake.now(io);
                try std.posix.kill(child.id.?, .INT);
                try Io.sleep(io, .fromMilliseconds(600), .awake);
                try std.posix.kill(child.id.?, .INT);
            }
        }
        if (std.mem.startsWith(u8, line, "final status=")) final = true;
    }
    const from = started orelse return error.MissingReadiness;
    const elapsed_ms = from.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    const normal = case == .slow_normal_run;
    try std.testing.expectEqual(normal or case == .blocked_cleanup, final);
    if (case == .blocked_cancel) try std.testing.expect(reported_drain);
    if (normal) return std.testing.expectEqualDeep(std.process.Child.Term{ .exited = 0 }, try child.wait(io));

    const expected_ms: i64 = switch (case) {
        .blocked_drain => 7000,
        .blocked_scheduled_drain => 6100,
        else => 5000,
    };
    if (elapsed_ms < expected_ms - 100 or elapsed_ms > expected_ms + 450) {
        std.log.err("expected exit after {d} ms, observed {d} ms", .{ expected_ms, elapsed_ms });
        return error.UnexpectedExitTime;
    }
    if (case != .blocked_cleanup) {
        var stderr_buffer: [256]u8 = undefined;
        var stderr = child.stderr.?.readerStreaming(io, &stderr_buffer);
        const diagnostics = try stderr.interface.allocRemaining(allocator, .limited(2048));
        defer allocator.free(diagnostics);
        try contains(diagnostics, "interrupted cleanup deadline exceeded");
    }
    try std.testing.expectEqualDeep(std.process.Child.Term{ .exited = 130 }, try child.wait(io));
}

fn last_line(output: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, output, "\n");
    const index = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return trimmed;
    return trimmed[index + 1 ..];
}

fn contains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.log.err("missing expected output '{s}'", .{needle});
    return error.MissingOutput;
}

fn run_child(init: std.process.Init, case: Case, parent: []const u8) !u8 {
    const handler = try cli.SignalHandler.install();
    defer handler.restore();
    if (case == .live_wait) return live_wait(init);
    var buffer: [1024]u8 = undefined;
    var gate: Gate = .{ .io = init.io, .case = case, .writer = .{
        .vtable = &.{ .drain = Gate.drain },
        .buffer = &buffer,
    } };
    var stderr_buffer: [256]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(init.io, &stderr_buffer);
    const phase = switch (case) {
        .queued_reserve, .blocked_empty_drain => "6s,1,1,1,50,100",
        .scheduled_drain, .blocked_scheduled_drain => "5s,1,10,20,50,100",
        else => "6s,1,10,20,50,100",
    };
    const fast = case == .queued_reserve or case == .blocked_empty_drain;
    const args = [_][]const u8{
        "--output-dir",        parent,                       "--entry-weights",    "0,1",                                       "--browse-delay",      "0ns",
        "--available-weights", "1,0,0",                      "--reserved-weights", "1,0,0",                                     "--confirm-delay",     "30s",
        "--phase",             phase,                        "--drain",            if (case.watchdog_case()) "2s" else "200ms", "--progress-interval", "100ms",
        "--completion-delay",  if (fast) "0ns" else "500ms", "--http-delay",       if (fast) "0ns" else "400ms",
    };
    return cli.exit_status(cli.run_with_options(init.io, init.gpa, &args, .{
        .stdout = &gate.writer,
        .stderr = &stderr.interface,
    }, .{
        .interrupt = cli.SignalHandler.level,
        .on_drain_budget = cli.SignalHandler.set_drain_budget,
    }), &stderr.interface);
}

// Leave no space for the watchdog diagnostic when final stdout also stalls.
fn fill_stderr() !void {
    const fd = std.posix.STDERR_FILENO;
    const flags = std.c.fcntl(fd, std.posix.F.GETFL);
    if (flags == -1) return error.GetStderrFlags;
    const nonblocking: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
    if (std.c.fcntl(fd, std.posix.F.SETFL, flags | nonblocking) == -1) {
        return error.SetStderrFlags;
    }
    const buffer: [4096]u8 = @splat(' ');
    for (0..1024) |_| {
        const result = std.c.write(fd, &buffer, buffer.len);
        switch (std.posix.errno(result)) {
            .SUCCESS => continue,
            .AGAIN => break,
            else => return error.FillStderr,
        }
    } else return error.StderrPipeTooLarge;
    for (0..buffer.len) |_| {
        const result = std.c.write(fd, &buffer, 1);
        switch (std.posix.errno(result)) {
            .SUCCESS => continue,
            .AGAIN => break,
            else => return error.FillStderr,
        }
    } else return error.StderrPipeTooLarge;
    if (std.c.fcntl(fd, std.posix.F.SETFL, flags) == -1) return error.RestoreStderrFlags;
}

const Gate = struct {
    io: Io,
    case: Case,
    writer: Io.Writer,

    fn drain(writer: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const gate: *Gate = @fieldParentPtr("writer", writer);
        const bytes = writer.buffered();
        if (gate.case == .cleanup_failure and std.mem.indexOf(u8, bytes, "final status=") != null) {
            return error.WriteFailed;
        }
        const stdout = Io.File.stdout();
        stdout.writeStreamingAll(gate.io, bytes) catch return error.WriteFailed;
        writer.end = 0;
        if (gate.case.watchdog_case()) {
            const blocked = switch (gate.case) {
                .blocked_cleanup => std.mem.indexOf(u8, bytes, "final status=") != null,
                .blocked_drain, .blocked_cancel, .blocked_empty_drain => std.mem.startsWith(u8, bytes, "drain phase="),
                else => false,
            };
            if (blocked) {
                if (gate.case == .blocked_cleanup) fill_stderr() catch return error.WriteFailed;
                try gate.read_release();
            }
            if (gate.case == .slow_normal_run and gate.case.at_gate(bytes)) try gate.read_release();
        }
        const cancel = gate.case == .cancel and std.mem.startsWith(u8, bytes, "drain phase=");
        if ((gate.case != .slow_normal_run and gate.case.at_gate(bytes)) or cancel) {
            try gate.read_release();
            // The signal may still be pending when the parent releases the pipe.
            const expected: http.Interrupt = if (cancel) .cancel else .drain;
            for (0..100) |_| {
                if (cli.SignalHandler.level() == expected) break;
                Io.sleep(gate.io, .fromMilliseconds(1), .awake) catch return error.WriteFailed;
            } else return error.WriteFailed;
        }
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |chunk| {
            stdout.writeStreamingAll(gate.io, chunk) catch return error.WriteFailed;
            written += chunk.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| stdout.writeStreamingAll(gate.io, last) catch return error.WriteFailed;
        return written + splat * last.len;
    }

    fn read_release(gate: *const Gate) Io.Writer.Error!void {
        var storage: [1]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(gate.io, &storage);
        _ = input.interface.takeByte() catch return error.WriteFailed;
    }
};

const LiveWait = struct {
    var io: Io = undefined;
    var ready = false;
    const timer_ns = 30 * ns_per_s;

    fn timed_wait(
        context: ?*anyopaque,
        ptr: *const u32,
        expected: u32,
        timeout: Io.Timeout,
    ) Io.Cancelable!void {
        if (!ready and timeout != .none) {
            ready = true;
            Io.File.stdout().writeStreamingAll(io, "ready live_wait\n") catch unreachable;
        }
        return io.vtable.futexWait(context, ptr, expected, timeout);
    }

    pub fn step(_: LiveWait, event: *const http.Scheduler.Event) !http.Scheduler.Action {
        return if (event.draining) .stop else .{ .wake_at = event.now + timer_ns };
    }

    fn progress(_: *anyopaque, _: *const http.Scheduler, _: http.Scheduler.Observation) !void {}
};

fn live_wait(init: std.process.Init) !u8 {
    var runtime: Io.Threaded = .init(init.gpa, .{});
    defer runtime.deinit();
    LiveWait.io = runtime.io();
    var vtable = LiveWait.io.vtable.*;
    vtable.futexWait = LiveWait.timed_wait;
    var backend = try http.Backend.network(init.gpa, 1, &runtime);
    defer backend.deinit();
    defer backend.close();
    backend.live.?.client.io.vtable = &vtable;
    const routes = [_]http.Scheduler.Budget{.{ .rate = .{ .start = 1 }, .burst = 1 }};
    const phases = [_]http.Scheduler.Phase{.{
        .duration_ns = LiveWait.timer_ns * 2,
        .demand = .{ .start = 1 },
        .routes = &routes,
    }};
    var observer: http.Scheduler.Observer = .{
        .context = &backend,
        .interval_ns = LiveWait.timer_ns,
        .next_at = backend.now() + LiveWait.timer_ns,
        .on_event = LiveWait.progress,
    };
    var scheduler = try http.Scheduler.init(init.gpa, &backend, &.{
        .capacity = 1,
        .response_bytes = 1,
        .model = .closed,
        .phases = &phases,
        .drain_index = phases.len,
        .interrupt = cli.SignalHandler.level,
        .observer = &observer,
    });
    defer scheduler.deinit();
    try scheduler.run(LiveWait{});
    try std.testing.expectEqual(http.Scheduler.StopReason.interrupted, scheduler.stop_reason);
    try Io.File.stdout().writeStreamingAll(init.io, "final stop_reason=interrupted\n");
    return 130;
}
