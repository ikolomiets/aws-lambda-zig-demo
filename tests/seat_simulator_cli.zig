const std = @import("std");
const cli = @import("seat_simulator_cli");
const http = @import("load_http");
const operation = @import("operation");
const paseto = @import("paseto");
const testing = std.testing;

const first_event = "00000000-0000-0000-0000-00000000000b";
const second_event = "00000000-0000-0000-0000-00000000000a";
const sentinel_token = "v4.public.sentinel-token-for-artifact-redaction";
const fixture_start_unix_ms = 1_788_000_123_456;
const live_origin = "https://private-operations.example.test:8443/";
const owner_subject = "private-owner-subject";
const owner_claims = "\"sub\":\"" ++ owner_subject ++ "\",\"exp\":\"2023-11-14T23:00:00Z\"";
const live_options = [_][]const u8{ "--api-url", live_origin, "--event-id", first_event };
const live_plan = .{ "live", "--plan" } ++ live_options;

test "default progress reports idle workload at one-second intervals" {
    var buffer: [8192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try run_test(&.{ "--phase", "5s,0,10,20,50,100", "--drain", "0s" }, &writer);
    const result = writer.buffered();
    try contains(result, "progress phase=active phase_index=1 elapsed_ns=1000000000");
    try contains(result, "progress phase=active phase_index=1 elapsed_ns=4000000000");
    try contains(result, "drain phase=drain phase_index=2 elapsed_ns=5000000000");
    try testing.expectEqual(4, std.mem.count(u8, result, "progress phase="));
    try testing.expectEqual(1, std.mem.count(u8, result, "final status="));
}

test "progress includes stalled exchanges, overloaded phases and scheduled drain" {
    const args = [_][]const u8{
        "--model",        "open", "--http-delay",   "500ms",              "--entry-weights", "0,1",
        "--browse-delay", "3s",   "--warmup-phase", "1s,10,10,20,50,100", "--phase",         "2s,20,0,1,0,1",
        "--drain",        "0s",
    };
    var capture: std.Io.Writer.Allocating = .init(testing.allocator);
    defer capture.deinit();
    try run_test(&(args ++ .{ "--progress-interval", "200ms" }), &capture.writer);
    const result = capture.written();
    try contains(result, "progress phase=preflight phase_index=0 elapsed_ns=200000000");
    try contains(result, "phase phase=warmup phase_index=1 elapsed_ns=1000000000");
    const stalled = try find_line(result, "progress phase=warmup phase_index=1 elapsed_ns=1200000000");
    try contains(stalled, "active_eventgoers=1");
    try contains(stalled, "pending_operations=1 posts=3");
    try contains(stalled, "missed=1");
    try contains(result, "progress phase=active phase_index=2 elapsed_ns=3000000000");
    try contains(result, "drain phase=drain phase_index=3 elapsed_ns=4000000000");
    try contains(result, "final status=completed phase=drain");

    var first: [4096]u8 = undefined;
    var second: [4096]u8 = undefined;
    try testing.expectEqualStrings(
        try output(&(args ++ .{ "--progress-interval", "200ms" }), &first),
        try output(&(args ++ .{ "--progress-interval", "700ms" }), &second),
    );
}

test "progress continues during attempt limit drain with a busy slot" {
    var capture: std.Io.Writer.Allocating = .init(testing.allocator);
    defer capture.deinit();
    try run_test(&.{
        "--phase",             "5s,1,10,20,50,100", "--drain",      "1s",
        "--max-attempts",      "3",                 "--http-delay", "500ms",
        "--progress-interval", "200ms",
    }, &capture.writer);
    const result = capture.written();
    const drain = try find_line(result, "drain phase=drain phase_index=2 elapsed_ns=1000000000");
    try contains(drain, "stop_reason=attempt_limit");
    const waiting = try find_line(result, "progress phase=drain phase_index=2 elapsed_ns=1200000000");
    try contains(waiting, "pending_operations=1 posts=3 gets=0");
    const final = try find_line(result, "final status=completed");
    try contains(final, "attempts=3 unresolved=0 stop_reason=attempt_limit");
}

test "required output flush errors preserve recovery from an admitted POST" {
    for ([_][]const u8{ "progress phase=active", "final status=" }) |marker| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const parent = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
        var peer: SetupPeer = .{ .mode = .cancel_visit };
        var buffer: [8192]u8 = undefined;
        var diagnostics: std.Io.Writer.Discarding = .init(&.{});
        var stdout: FailingFlush = .{ .marker = marker, .writer = .fixed(&buffer) };
        var vtable = stdout.writer.vtable.*;
        vtable.flush = FailingFlush.flush;
        stdout.writer.vtable = &vtable;
        try testing.expectError(error.WriteFailed, cli.run_with_peer(
            testing.io,
            allocator,
            &.{
                "--output-dir",    parent,                 "--event-id",          first_event,
                "--phase",         "500ms,1,10,20,50,100", "--drain",             "0s",
                "--entry-weights", "0,1",                  "--progress-interval", "200ms",
            },
            .{ .stdout = &stdout.writer, .stderr = &diagnostics.writer },
            peer.provider(),
        ));
        try testing.expectEqual(3, peer.calls);
        try testing.expectEqual(1, stdout.failures);
        const path = try run_path(allocator, stdout.writer.buffered());
        const dir = try std.Io.Dir.openDirAbsolute(testing.io, path, .{});
        defer dir.close(testing.io);
        const records = try read_run_file(allocator, dir, "recovery.jsonl");
        try testing.expectEqual(1, std.mem.count(u8, records, "\n"));
        _ = try assert_recovery(allocator, records, &peer);
        const log = try read_run_file(allocator, dir, "run.log");
        try testing.expectEqual(1, std.mem.count(u8, log, "final status="));
        try contains(log, "seat-simulator: WriteFailed");
        if (std.mem.startsWith(u8, marker, "progress")) {
            try contains(log, "final status=failed");
            try contains(log, "unresolved=1 stop_reason=WriteFailed");
        }
    }
}

const FailingFlush = struct {
    marker: []const u8,
    writer: std.Io.Writer,
    failures: u32 = 0,

    fn flush(writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *FailingFlush = @fieldParentPtr("writer", writer);
        if (std.mem.indexOf(u8, writer.buffered(), self.marker) != null) {
            self.failures += 1;
            return error.WriteFailed;
        }
    }
};

fn find_line(result: []const u8, prefix: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, result, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) return line;
    }
    return error.MissingOutputLine;
}

test "run files are private and settings preserve observed inventory and warm-up" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const parent = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    var first: SetupPeer = .{ .mode = .ready };
    var output_buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output_buffer);
    const args = [_][]const u8{
        "--output-dir",   parent,              "--event-id", first_event,         "--seed", "42", "--user-id-offset", "5",
        "--warmup-phase", "1s,0,10,20,50,100", "--phase",    "1s,0,10,20,50,100",
    };
    var vtable = testing.io.vtable.*;
    vtable.now = settings_clock_now;
    const io: std.Io = .{ .vtable = &vtable, .userdata = testing.io.userdata };
    try run_fixture(io, allocator, &args, &writer, first.provider());
    const first_path = try run_path(allocator, writer.buffered());
    var run_dir = try std.Io.Dir.openDirAbsolute(testing.io, first_path, .{});
    defer run_dir.close(testing.io);
    try testing.expectEqual(0o700, (try run_dir.stat(testing.io)).permissions.toMode() & 0o777);
    for ([_][]const u8{ "settings.json", "recovery.jsonl", "run.log" }) |name| {
        const stat = try run_dir.statFile(testing.io, name, .{ .follow_symlinks = false });
        try testing.expectEqual(.file, stat.kind);
        try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    }
    try testing.expectEqualStrings(
        writer.buffered(),
        try read_run_file(allocator, run_dir, "run.log"),
    );
    var second: SetupPeer = .{ .mode = .ready };
    writer = .fixed(&output_buffer);
    try run_fixture(testing.io, allocator, &args, &writer, second.provider());
    try testing.expect(!std.mem.eql(u8, first_path, try run_path(allocator, writer.buffered())));
    try testing.expectEqual(2, first.calls);
    try testing.expectEqual(2, second.calls);
    const settings = try read_run_file(allocator, run_dir, "settings.json");
    const value = try parse_json(allocator, settings);
    try testing.expectEqual(std.time.ns_per_s, value.object.get("progress_interval_ns").?.integer);
    try testing.expectEqual(3, value.object.get("version").?.integer);
    try testing.expectEqual(42, value.object.get("seed").?.integer);
    try testing.expectEqual(5, value.object.get("participant_offset").?.integer);
    try testing.expectEqual(fixture_start_unix_ms, value.object.get("started_at_unix_ms").?.integer);
    try testing.expect(value.object.get("zig_version").?.string.len > 0);
    try testing.expect(!value.object.contains("source_revision"));
    try testing.expectEqual(1, value.object.get("max_pending").?.integer);
    try testing.expectEqual(3, value.object.get("phases").?.array.items.len);
    const initial = value.object.get("starting_inventory").?.array.items[0].object;
    try testing.expectEqual(30, initial.get("timeout_seconds").?.integer);
    try testing.expectEqual(1_800_000_000, initial.get("sale_window").?.object.get("ends_at").?.integer);
    try testing.expectEqual(2, initial.get("classes").?.array.items[0].object.get("available").?.integer);
    const warmup = value.object.get("warmup").?.object;
    try testing.expectEqual(std.time.ns_per_s, warmup.get("at_ns").?.integer);
    try testing.expectEqual(0, warmup.get("totals").?.object.get("arrivals").?.integer);
    try testing.expectEqualStrings("", try read_run_file(allocator, run_dir, "recovery.jsonl"));
    try expect_redacted(settings);
}

fn settings_clock_now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
    if (clock == .real) return .fromNanoseconds(fixture_start_unix_ms * std.time.ns_per_ms);
    return testing.io.vtable.now(userdata, clock);
}

test "preflight recovery preserves exact input and classifies unusable terminal Results" {
    const modes = [_]SetupPeer.Mode{ .wrong_total, .wrong_event, .invalid_result, .unresolved };
    for (modes) |mode| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const parent = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
        var peer: SetupPeer = .{ .mode = mode };
        var buffer: [4096]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try testing.expectError(error.PreflightFailed, run_fixture(
            testing.io,
            allocator,
            &.{ "--output-dir", parent, "--event-id", first_event, "--max-attempts", "2" },
            &writer,
            peer.provider(),
        ));
        const path = try run_path(allocator, writer.buffered());
        const run_dir = try std.Io.Dir.openDirAbsolute(testing.io, path, .{});
        defer run_dir.close(testing.io);
        const log = try read_run_file(allocator, run_dir, "run.log");
        try contains(log, "warning pending_sweep");
        try contains(log, "preflight_failure ");
        try contains(log, "final status=failed");
        try contains(log, "stop_reason=PreflightFailed");
        try contains(log, "seat-simulator: PreflightFailed");
        try expect_redacted(log);
        const line = try read_run_file(allocator, run_dir, "recovery.jsonl");
        const record = try assert_recovery(allocator, line, &peer);
        try expect_scripted_uuid(record.object.get("operation_id").?.string, "01234567");
        try testing.expect(record.object.get("participant_id").? == .null);
        try testing.expect(record.object.get("visit").? == .null);
        try testing.expectEqualStrings(
            if (mode == .unresolved) "delivery_unresolved" else "invalid_result",
            record.object.get("disposition").?.string,
        );
        try expect_redacted(writer.buffered());
        try expect_redacted(line);
        try testing.expect(std.mem.indexOf(u8, writer.buffered(), "request=") == null);
        if (mode == .wrong_total) {
            const settings = try parse_json(allocator, try read_run_file(allocator, run_dir, "settings.json"));
            const event = settings.object.get("starting_inventory").?.array.items[0].object;
            try testing.expectEqual(30, event.get("timeout_seconds").?.integer);
            try testing.expect(event.get("classes").?.array.items[0].object.get("available").? == .null);
        }
    }
}

test "shutdown records the cancelled Visit POST once and skips the queued Visit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const parent = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    var peer: SetupPeer = .{ .mode = .cancel_visit };
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try run_fixture(testing.io, allocator, &.{
        "--output-dir",     parent, "--event-id", first_event, "--entry-weights", "0,1",
        "--user-id-offset", "50",   "--capacity", "2",         "--phase",         "1ns,2,10,20,50,100",
        "--drain",          "0ns",
    }, &writer, peer.provider());
    try testing.expectEqual(3, peer.calls);
    try contains(writer.buffered(), "attempts=3 unresolved=1");
    const path = try run_path(allocator, writer.buffered());
    const run_dir = try std.Io.Dir.openDirAbsolute(testing.io, path, .{});
    defer run_dir.close(testing.io);
    const line = try read_run_file(allocator, run_dir, "recovery.jsonl");
    const record = try assert_recovery(allocator, line, &peer);
    try expect_scripted_uuid(record.object.get("operation_id").?.string, "89abcdef");
    try testing.expectEqual(50, record.object.get("participant_id").?.integer);
    try testing.expectEqual(1, record.object.get("visit").?.integer);
    try testing.expectEqualStrings("delivery_unresolved", record.object.get("disposition").?.string);
    try testing.expectEqualStrings("shutdown", record.object.get("reason").?.string);
}

test "run directory collision preserves the existing directory and chooses another" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const parent = path_buffer[0..try tmp.dir.realPath(testing.io, &path_buffer)];
    const existing = "run-00000000000000000000000000000000";
    try tmp.dir.createDir(testing.io, existing, .fromMode(0o700));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = existing ++ "/settings.json", .data = "previous" });
    var vtable = testing.io.vtable.*;
    vtable.random = run_directory_random;
    fixture_random_calls = 0;
    const io: std.Io = .{ .vtable = &vtable, .userdata = testing.io.userdata };
    var peer: SetupPeer = .{ .mode = .ready };
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try run_fixture(io, testing.allocator, &.{
        "--output-dir", parent, "--event-id", first_event, "--phase", "1s,0,10,20,50,100",
    }, &writer, peer.provider());
    try contains(writer.buffered(), "run-01010101010101010101010101010101");
    const previous = try read_run_file(testing.allocator, tmp.dir, existing ++ "/settings.json");
    defer testing.allocator.free(previous);
    try testing.expectEqualStrings("previous", previous);
}

test "scheduler error preserves a dispatched POST before releasing its Visit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const parent = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    var peer: SetupPeer = .{ .mode = .abort_visit };
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try testing.expectError(error.FixtureDispatchFailed, run_fixture(testing.io, allocator, &.{
        "--output-dir", parent, "--event-id", first_event, "--entry-weights", "0,1",
        "--capacity",   "2",    "--slots",    "2",         "--phase",         "1s,2,10,20,50,100",
    }, &writer, peer.provider()));
    try testing.expectEqual(4, peer.calls);
    const path = try run_path(allocator, writer.buffered());
    const dir = try std.Io.Dir.openDirAbsolute(testing.io, path, .{});
    defer dir.close(testing.io);
    const line = try read_run_file(allocator, dir, "recovery.jsonl");
    const record = try assert_recovery(allocator, line, &peer);
    try testing.expectEqual(0, record.object.get("participant_id").?.integer);
    try testing.expectEqualStrings("FixtureDispatchFailed", record.object.get("reason").?.string);
}

test "run-file failures surface and stop request dispatch" {
    const cases = [_]struct { fault: FileFault, mode: SetupPeer.Mode, calls: u32, err: anyerror }{
        .{ .fault = .directory, .mode = .fail_on_contact, .calls = 0, .err = error.AccessDenied },
        .{ .fault = .create, .mode = .fail_on_contact, .calls = 0, .err = error.AccessDenied },
        .{ .fault = .create_log, .mode = .fail_on_contact, .calls = 0, .err = error.AccessDenied },
        .{ .fault = .write_log, .mode = .cancel_visit, .calls = 3, .err = error.WriteFailed },
        .{ .fault = .write, .mode = .bad_visit, .calls = 3, .err = error.NoSpaceLeft },
        .{ .fault = .sync, .mode = .ready, .calls = 2, .err = error.InputOutput },
        .{ .fault = .sync_record, .mode = .bad_visit, .calls = 3, .err = error.InputOutput },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const parent = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
        var buffer: [4096]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var vtable = testing.io.vtable.*;
        vtable.dirCreateDir = fixture_create_dir;
        vtable.dirCreateFile = fixture_create_file;
        vtable.fileSync = fixture_sync;
        vtable.operate = fixture_operate;
        file_fault = case.fault;
        recovery_handle = null;
        log_handle = null;
        recovery_syncs = 0;
        const io: std.Io = .{ .vtable = &vtable, .userdata = testing.io.userdata };
        var peer: SetupPeer = .{ .mode = case.mode };
        const demand = switch (case.mode) {
            .bad_visit => "1s,2,10,20,50,100",
            .cancel_visit => "1s,1,10,20,50,100",
            else => "1s,0,10,20,50,100",
        };
        try testing.expectError(case.err, run_fixture(io, allocator, &.{
            "--output-dir", parent, "--event-id", first_event, "--entry-weights",     "0,1",
            "--capacity",   "2",    "--phase",    demand,      "--progress-interval", "200ms",
        }, &writer, peer.provider()));
        try testing.expectEqual(case.calls, peer.calls);
        if (case.fault == .sync_record or case.fault == .write_log) {
            const dir = try std.Io.Dir.openDirAbsolute(
                testing.io,
                try run_path(allocator, writer.buffered()),
                .{},
            );
            defer dir.close(testing.io);
            const line = try read_run_file(allocator, dir, "recovery.jsonl");
            const record = try assert_recovery(allocator, line, &peer);
            const disposition = if (case.fault == .write_log) "delivery_unresolved" else "invalid_result";
            try testing.expectEqualStrings(disposition, record.object.get("disposition").?.string);
            if (case.fault == .write_log) {
                try testing.expectEqual(1, std.mem.count(u8, line, "\n"));
                try testing.expectEqual(1, std.mem.count(u8, writer.buffered(), "final status=failed"));
                try contains(writer.buffered(), "unresolved=1 stop_reason=WriteFailed\n");
            }
        }
    }
}

const FileFault = enum { directory, create, create_log, write, write_log, sync, sync_record };
threadlocal var fixture_random_calls: u8 = 0;
threadlocal var file_fault: FileFault = undefined;
threadlocal var recovery_handle: ?std.Io.File.Handle = null;
threadlocal var log_handle: ?std.Io.File.Handle = null;
threadlocal var recovery_syncs: u8 = 0;

fn run_directory_random(_: ?*anyopaque, bytes: []u8) void {
    @memset(bytes, fixture_random_calls);
    fixture_random_calls += 1;
}

fn fixture_create_dir(
    userdata: ?*anyopaque,
    dir: std.Io.Dir,
    path: []const u8,
    permissions: std.Io.Dir.Permissions,
) std.Io.Dir.CreateDirError!void {
    if (file_fault == .directory) return error.AccessDenied;
    return testing.io.vtable.dirCreateDir(userdata, dir, path, permissions);
}

fn fixture_create_file(
    userdata: ?*anyopaque,
    dir: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.CreateFileOptions,
) std.Io.File.OpenError!std.Io.File {
    const recovery = std.mem.eql(u8, path, "recovery.jsonl");
    const log = std.mem.eql(u8, path, "run.log");
    if (recovery and file_fault == .create) return error.AccessDenied;
    if (log and file_fault == .create_log) return error.AccessDenied;
    const file = try testing.io.vtable.dirCreateFile(userdata, dir, path, options);
    if (recovery) recovery_handle = file.handle;
    if (log) log_handle = file.handle;
    return file;
}

fn fixture_sync(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
    if (file.handle == recovery_handle) {
        recovery_syncs += 1;
        if (file_fault == .sync or (file_fault == .sync_record and recovery_syncs == 1))
            return error.InputOutput;
    }
    return testing.io.vtable.fileSync(userdata, file);
}

fn fixture_operate(userdata: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
    if (op == .file_write_streaming) {
        const write = op.file_write_streaming;
        if (file_fault == .write and write.file.handle == recovery_handle)
            return .{ .file_write_streaming = error.NoSpaceLeft };
        if (file_fault == .write_log and write.file.handle == log_handle) {
            for (write.data) |bytes| {
                if (std.mem.indexOf(u8, bytes, "progress phase=active") != null)
                    return .{ .file_write_streaming = error.NoSpaceLeft };
            }
        }
    }
    return testing.io.vtable.operate(userdata, op);
}

fn assert_recovery(allocator: std.mem.Allocator, line: []const u8, peer: *const SetupPeer) !std.json.Value {
    var lines = std.mem.splitScalar(u8, line, '\n');
    const record = try parse_json(allocator, lines.next().?);
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expect(lines.next() == null);
    try testing.expectEqualStrings("scripted-owner", record.object.get("credential_ref").?.string);
    const encoded = record.object.get("original_input_base64").?.string;
    const decoder = std.base64.standard.Decoder;
    const decoded = try allocator.alloc(u8, try decoder.calcSizeForSlice(encoded));
    try decoder.decode(decoded, encoded);
    try testing.expectEqualStrings(peer.last_post[0..peer.last_post_len], decoded);
    try testing.expectEqualStrings(
        (try parse_json(allocator, decoded)).object.get("id").?.string,
        record.object.get("operation_id").?.string,
    );
    const dispatch = record.object.get("first_post_at_ns").?.integer;
    try testing.expect(record.object.get("started_at_ns").?.integer <= dispatch);
    try testing.expect(record.object.get("recorded_at_ns").?.integer >= dispatch);
    return record;
}

fn run_path(allocator: std.mem.Allocator, output_text: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, output_text, '\n');
    const marker = "run_directory=";
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, marker)) |index| {
            return (try parse_json(allocator, line[index + marker.len ..])).string;
        }
    }
    return error.MissingRunDirectory;
}

fn parse_json(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always });
}

fn read_run_file(allocator: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) ![]const u8 {
    return dir.readFileAlloc(testing.io, name, allocator, .limited(64 * 1024));
}

fn expect_redacted(bytes: []const u8) !void {
    try testing.expect(std.mem.indexOf(u8, bytes, sentinel_token) == null);
    try testing.expect(std.mem.indexOf(u8, bytes, "Authorization") == null);
}

test "help and plan leave the requested output parent empty" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buffer[0..try tmp.dir.realPath(testing.io, &path_buffer)];
    var buffer: [8192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var diagnostics: std.Io.Writer.Discarding = .init(&.{});
    const streams: cli.Output = .{ .stdout = &writer, .stderr = &diagnostics.writer };
    try cli.run(testing.io, testing.allocator, &.{"--help"}, streams);
    writer = .fixed(&buffer);
    try cli.run(testing.io, testing.allocator, &.{ "--plan", "--output-dir", path }, streams);
    var entries = tmp.dir.iterate();
    try testing.expect(try entries.next(testing.io) == null);
}

test "recognized options cannot fill a missing value in scripted or live mode" {
    const cases = [_][]const []const u8{
        &.{ "scripted", "--output-dir", "--plan" },
        &(.{"live"} ++ live_options ++ .{ "--output-dir", "--plan" }),
        &.{ "--output-dir", "--help" },
        &.{ "--output-dir", "--api-url", live_origin },
        &.{ "--event-id", first_event, "--inventory", "--plan", "general", "2" },
        &.{ "--event-id", first_event, "--inventory", first_event, "--plan", "2" },
        &.{ "--event-id", first_event, "--inventory", first_event, "general", "--plan" },
    };
    for (cases) |arguments| {
        var writer: std.Io.Writer = .fixed(&.{});
        var diagnostics: std.Io.Writer.Discarding = .init(&.{});
        const streams: cli.Output = .{ .stdout = &writer, .stderr = &diagnostics.writer };
        try testing.expectError(error.MissingOptionValue, cli.run(
            .failing,
            testing.allocator,
            arguments,
            streams,
        ));
    }
}

test "literal option values preserve flag-like paths and class tags in a plan" {
    var buffer: [8192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var diagnostics: std.Io.Writer.Discarding = .init(&.{});
    try cli.run(.failing, testing.allocator, &.{
        "--output-dir",   "--literal=--plan", "--plan",
        "--event-id",     first_event,        "--inventory",
        first_event,      "--literal=--plan", "2",
        "--class-weight", "--literal=--plan", "3",
        "--class-weight", "--unrecognized",   "4",
    }, .{ .stdout = &writer, .stderr = &diagnostics.writer });
    const result = writer.buffered();
    try contains(result, "planned_capacity event_id=" ++ first_event ++ " class=\"--plan\" total=2");
    try contains(result, "plan_class_weight class=\"--plan\" weight=3");
    try contains(result, "plan_class_weight class=\"--unrecognized\" weight=4");
}

test "live plan requires the owner credential from the environment" {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.MissingPasetoToken, cli.run(
        .failing,
        testing.allocator,
        &.{ "live", "--plan", "--api-url", "https://operations.example.test", "--event-id", first_event },
        .{ .stdout = &stdout, .stderr = &stderr.writer },
    ));
    try testing.expectEqualStrings("", stdout.buffered());
}

test "live plan redacts owner inputs and reports settings without external effects" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buffer[0..try tmp.dir.realPath(testing.io, &path_buffer)];
    var stdout_buffer: [8192]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    const streams: cli.Output = .{ .stdout = &stdout, .stderr = &stderr };
    var peer: SetupPeer = .{ .mode = .fail_on_contact };

    const absent_grants = try sign_live_token("{" ++ owner_claims ++ "}");
    defer testing.allocator.free(absent_grants);
    const absent_claims = try paseto.inspect_unverified_claims(testing.allocator, absent_grants);
    try testing.expectEqual(.absent, absent_claims.processor_grants);
    try run_live_test(&(live_plan ++ .{ "--output-dir", path }), absent_grants, streams, peer.provider());
    try contains(stdout.buffered(), "plan mode=live model=closed capacity=1 slots=1");
    try contains(stdout.buffered(), "origin=redacted credential=unverified_owner_hints");
    try contains(stdout.buffered(), "connect_timeout_ns=2000000000 warm_connections=0 dns_refresh_ns=60000000000");
    try contains(stdout.buffered(), "plan_event event_id=" ++ first_event ++ " weight=1\n");
    try contains(stdout.buffered(), "plan_setup minimum_attempts=4");
    try expect_live_redacted(streams, absent_grants);
    for ([_][]const u8{ "planned_capacity", "initial_inventory", "run_directory", "2023-11-14" }) |text| {
        try testing.expect(std.mem.find(u8, stdout.buffered(), text) == null);
    }

    const null_grants = try sign_live_token("{" ++ owner_claims ++ ",\"processor_grants\":null}");
    defer testing.allocator.free(null_grants);
    const null_claims = try paseto.inspect_unverified_claims(testing.allocator, null_grants);
    try testing.expectEqualStrings(owner_subject, null_claims.subject());
    try testing.expectEqual(.null_value, null_claims.processor_grants);
    stdout = .fixed(&stdout_buffer);
    try run_live_test(&(live_plan ++ .{
        "--output-dir",   path,            "--event-id",        second_event,
        "--slots",        "2",             "--connect-timeout", "125ms",
        "--event-weight", second_event,    "9",                 "--warm-connections",
        "2",              "--dns-refresh", "0s",
    }), null_grants, streams, peer.provider());
    try contains(stdout.buffered(), "connect_timeout_ns=125000000 warm_connections=2 dns_refresh_ns=0");
    try contains(stdout.buffered(), "plan_event event_id=" ++ second_event ++ " weight=9\n");
    try expect_live_redacted(streams, null_grants);

    stdout = .fixed(&stdout_buffer);
    const missing_runtime = run_live_test(&(.{"live"} ++ live_options ++ .{ "--output-dir", path }), null_grants, streams, peer.provider());
    try testing.expectError(error.MissingLiveRuntime, missing_runtime);
    try testing.expectEqual(@as(u8, 2), cli.exit_status(missing_runtime, &stderr));
    try contains(stderr.buffered(), "MissingLiveRuntime");
    try testing.expectEqualStrings("", stdout.buffered());
    try expect_live_redacted(streams, null_grants);
    try testing.expectEqual(0, peer.calls);
    var entries = tmp.dir.iterate();
    try testing.expect(try entries.next(testing.io) == null);
}

test "live plan enforces expiry through warmup active and drain at nanosecond precision" {
    const args = live_plan ++ .{
        "--warmup-phase", "2s,0,10,20,50,100", "--phase", "3s,1,10,20,50,100", "--drain", "5s",
    };
    const cases = [_]struct { expires: []const u8, enough: bool }{
        .{ .expires = "2023-11-14T22:13:20Z", .enough = false },
        .{ .expires = "2023-11-14T22:13:29.999999999Z", .enough = false },
        .{ .expires = "2023-11-14T22:13:30Z", .enough = false },
        .{ .expires = "2023-11-14T22:13:30.000000001Z", .enough = true },
        .{ .expires = "2023-11-14T17:13:30.0000000001-05:00", .enough = true },
    };
    for (cases) |case| {
        var payload: [paseto.payload_size_max]u8 = undefined;
        const token = try sign_live_token(try std.fmt.bufPrint(&payload, "{{\"sub\":\"" ++ owner_subject ++ "\",\"exp\":\"{s}\"}}", .{case.expires}));
        defer testing.allocator.free(token);
        var buffer: [4096]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&buffer);
        var stderr: std.Io.Writer.Discarding = .init(&.{});
        const result = run_live_test(&args, token, .{ .stdout = &stdout, .stderr = &stderr.writer }, null);
        if (case.enough) {
            try result;
            try contains(stdout.buffered(), "period=drain start_ns=5000000000 duration_ns=5000000000");
        } else {
            try testing.expectError(error.InsufficientTokenLifetime, result);
            try testing.expectEqualStrings("", stdout.buffered());
        }
    }
}

test "live plan rejects restricted and malformed credentials with redacted errors" {
    const valid_claims = "{" ++ owner_claims ++ "}";
    const padding = &@as([paseto.payload_size_max + 1 - valid_claims.len]u8, @splat(' '));
    const malformed_claims = [_][]const u8{
        "{}",                                                     "{" ++ owner_claims ++ ",\"sub\":\"second\"}",
        "{" ++ owner_claims ++ ",\"unknown\":null}",              "{\"sub\":\"\",\"exp\":\"2023-11-14T23:00:00Z\"}",
        "{\"sub\":\"theatre\",\"exp\":\"2023-02-30T23:00:00Z\"}", valid_claims ++ padding,
    };
    for (malformed_claims) |payload| {
        const token = try sign_live_token(payload);
        defer testing.allocator.free(token);
        try expect_live_error(&live_plan, token, error.InvalidToken);
    }
    for ([_][]const u8{ "{}", "false", "[]", "0", "\"restricted\"" }) |grants| {
        var payload: [paseto.payload_size_max]u8 = undefined;
        const token = try sign_live_token(try std.fmt.bufPrint(&payload, "{{" ++ owner_claims ++ ",\"processor_grants\":{s}}}", .{grants}));
        defer testing.allocator.free(token);
        const claims = try paseto.inspect_unverified_claims(testing.allocator, token);
        try testing.expectEqual(.non_null, claims.processor_grants);
        try expect_live_error(&live_plan, token, error.ProcessorGrantsNotAllowed);
    }
    try expect_live_error(&live_plan, sentinel_token, error.InvalidToken);
    const oversize = &@as([paseto.token_size_max + 1]u8, @splat('x'));
    try expect_live_error(&live_plan, oversize, error.InvalidToken);
    try expect_live_error(&live_plan, "", error.MissingPasetoToken);
    const token = try sign_live_token("{" ++ owner_claims ++ "}");
    defer testing.allocator.free(token);
    const footer_start = std.mem.findScalarLast(u8, token, '.').? + 1;
    const bad_footer = try std.mem.concat(testing.allocator, u8, &.{ token[0..footer_start], "e30" });
    defer testing.allocator.free(bad_footer);
    try expect_live_error(&live_plan, bad_footer, error.InvalidToken);
}

test "live plan rejects invalid HTTPS origins and mode mismatches" {
    const invalid_origins = [_][]const u8{
        "http://example.test",                        "https://",                   "https:example.test",              "https:///example.test",
        "https://user:private-password@example.test", "https://@example.test",      "https://example.test/operations", "https://example.test//",
        "https://example.test/??",                    "https://example.test?",      "https://example.test#",           "https://example.test:/",
        "https://example.test:0",                     "https://example.test:65536", "https://example.test:+443",       "https://example.test:4_43",
        "https://example.test:443junk",               "https://bad%2eexample.test", "https://example.test..",          "https://example.test \n",
        "https://example.test\\@other.test",
    };
    for (invalid_origins) |origin| {
        try expect_live_error(&.{ "live", "--plan", "--api-url", origin, "--event-id", first_event }, sentinel_token, error.InvalidOrigin);
    }
    const cases = [_]struct { args: []const []const u8, err: anyerror }{
        .{ .args = &.{ "live", "--plan", "--api-url", live_origin }, .err = error.MissingEventId },
        .{ .args = &.{ "--api-url", live_origin }, .err = error.OptionNotSupportedInMode },
        .{ .args = &.{ "scripted", "--connect-timeout", "1s" }, .err = error.OptionNotSupportedInMode },
        .{ .args = &.{ "scripted", "--warm-connections", "1" }, .err = error.OptionNotSupportedInMode },
        .{ .args = &.{ "scripted", "--dns-refresh", "0s" }, .err = error.OptionNotSupportedInMode },
        .{ .args = &(live_plan ++ .{ "--event-id", first_event }), .err = error.DuplicateEvent },
        .{ .args = &(live_plan ++ .{ "--event-id", "00000000-0000-0000-0000-00000000000A" }), .err = error.InvalidUUID },
        .{ .args = &(live_plan ++ .{ "--token", sentinel_token }), .err = error.UnknownOption },
        .{ .args = &(live_plan ++ .{ "--api-url", live_origin }), .err = error.DuplicateOption },
        .{ .args = &(live_plan ++ .{ "--connect-timeout", "0s" }), .err = error.InvalidConnectTimeout },
        .{ .args = &(live_plan ++ .{ "--connect-timeout", "-1s" }), .err = error.InvalidDuration },
        .{ .args = &(live_plan ++ .{ "--dns-refresh", "18446744074s" }), .err = error.InvalidDuration },
        .{ .args = &(live_plan ++ .{ "--warm-connections", "2" }), .err = error.WarmPoolTooLarge },
        .{ .args = &(live_plan ++ .{ "--warm-connections", "-1" }), .err = error.InvalidNumber },
    };
    for (cases) |case| try expect_live_error(case.args, sentinel_token, case.err);
    const fixtures = [_][]const []const u8{
        &.{ "--start-unix", "1" },                        &.{ "--http-delay", "0s" },                &.{ "--completion-delay", "0s" },
        &.{ "--inventory", first_event, "general", "1" }, &.{ "--hold-seconds", first_event, "30" }, &.{ "--sale-window", first_event, "1", "2" },
        &.{ "--fault", "throttle-post:1" },
    };
    for (fixtures) |fixture| {
        const args = try std.mem.concat(testing.allocator, []const u8, &.{ &live_plan, fixture });
        defer testing.allocator.free(args);
        try expect_live_error(args, sentinel_token, error.OptionNotSupportedInMode);
    }
}

fn sign_live_token(payload: []const u8) ![]u8 {
    const key_pair = try paseto.Ed25519.KeyPair.generateDeterministic(@splat(32));
    return paseto.testing.sign_token(&key_pair, payload);
}

fn run_live_test(
    arguments: []const []const u8,
    token: []const u8,
    streams: cli.Output,
    peer: ?http.ReplyProvider,
) !void {
    const entry = try testing.allocator.printSentinel("PASETO_TOKEN={s}", .{token}, 0);
    defer testing.allocator.free(entry);
    const entries = [_:null]?[*:0]const u8{entry.ptr};
    var io_vtable = std.Io.failing.vtable.*;
    io_vtable.now = live_plan_now;
    try cli.run_with_options(.{ .userdata = null, .vtable = &io_vtable }, testing.allocator, arguments, streams, .{ .environ = .{ .block = .{ .slice = &entries } }, .peer = peer });
}

fn live_plan_now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
    testing.expectEqual(std.Io.Clock.real, clock) catch unreachable;
    return paseto.testing.timestamp(1_700_000_000);
}

fn expect_live_redacted(streams: cli.Output, token: []const u8) !void {
    for ([_][]const u8{ streams.stdout.buffered(), streams.stderr.buffered() }) |bytes| {
        try expect_redacted(bytes);
        if (token.len != 0) try testing.expect(std.mem.find(u8, bytes, token) == null);
        for ([_][]const u8{ owner_subject, live_origin, "private-password" }) |secret| {
            try testing.expect(std.mem.find(u8, bytes, secret) == null);
        }
    }
}

fn expect_live_error(arguments: []const []const u8, token: []const u8, expected: anyerror) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [512]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    const streams: cli.Output = .{ .stdout = &stdout, .stderr = &stderr };
    const result = run_live_test(arguments, token, streams, null);
    try testing.expectError(expected, result);
    try testing.expectEqual(@as(u8, 2), cli.exit_status(result, &stderr));
    try contains(stderr.buffered(), @errorName(expected));
    try testing.expectEqualStrings("", stdout.buffered());
    try expect_live_redacted(streams, token);
}

test "plan reports configured inventory without running preflight" {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var peer: SetupPeer = .{ .mode = .fail_on_contact };
    var diagnostics_buffer: [1024]u8 = undefined;
    var diagnostics: std.Io.Writer = .fixed(&diagnostics_buffer);
    try run_test_output(&.{
        "scripted", "--plan",            "--event-id",            first_event, "--capacity",     "100",
        "--phase",  "2s,100,100,20,1,1", "--observation-timeout", "2s",        "--max-attempts", "4",
    }, .{ .stdout = &writer, .stderr = &diagnostics }, peer.provider());
    const result = writer.buffered();
    try testing.expectEqual(0, peer.calls);
    try contains(result, "planned_capacity event_id=" ++ first_event ++ " class=\"general\" total=100");
    try contains(result, "inventory=unobserved");
    try contains(result, "capacity=100 slots=1 max_pending=100 max_unresolved=10 max_attempts=4");
    try contains(result, "plan_phase period=active start_ns=0 duration_ns=2000000000");
    try contains(diagnostics.buffered(), "warning pending_sweep phase=1 pending=100 get_attempts_at_most=2");
    try testing.expect(std.mem.indexOf(u8, result, "warning") == null);
    try testing.expect(std.mem.indexOf(u8, result, "initial_inventory") == null);
}

test "preflight observes every allowlisted Event before admitting Visits" {
    var buffer: [4096]u8 = undefined;
    const result = try output(&.{ "--event-id", first_event, "--event-id", second_event }, &buffer);
    try contains(result, "preflight status=ready posts=4 gets=0 attempts=4");
    try contains(result, "initial_inventory event_id=" ++ first_event);
    try contains(result, "initial_inventory event_id=" ++ second_event);
    try testing.expect(std.mem.indexOf(u8, result, "initial_inventory event_id=" ++ second_event).? <
        std.mem.indexOf(u8, result, "outcome=").?);
}

test "preflight completes a large allowlist without advancing virtual time" {
    const event_count = 40;
    const phase_args = [_][]const u8{ "--phase", "1s,0,10,100,50,100" };
    var event_ids: [event_count][operation.uuid_string_size]u8 = undefined;
    var arguments: [phase_args.len + event_count * 2][]const u8 = undefined;
    arguments[0..phase_args.len].* = phase_args;
    for (&event_ids, 0..) |*event_id, index| {
        const arg_index = phase_args.len + index * 2;
        arguments[arg_index] = "--event-id";
        arguments[arg_index + 1] = operation.uuidToString(@as(u128, index) + 1, event_id);
    }
    var capture: std.Io.Writer.Allocating = .init(testing.allocator);
    defer capture.deinit();
    try run_test(&arguments, &capture.writer);
    try contains(capture.written(), "preflight status=ready posts=80 gets=0 attempts=80 unresolved=0 elapsed_ns=0");
    try testing.expectEqual(event_count, std.mem.count(u8, capture.written(), "initial_inventory "));
}

test "a Visit completes a burst of zero-delay Availability Refreshes" {
    var buffer: [4096]u8 = undefined;
    const result = try output(&.{
        "--phase",             "1s,1,10,100,50,100", "--entry-weights", "0,1",
        "--available-weights", "0,1,0",              "--max-refreshes", "70",
        "--max-steps",         "80",                 "--browse-delay",  "0ns",
        "--refresh-delay",     "0ns",                "--idle-delay",    "10s",
    }, &buffer);
    const visit = try find_line(result, "outcome=left ");
    try contains(visit, "operations=72 posts=72 gets=0");
    try contains(result, "attempts=74 unresolved=0 stop_reason=profile_complete");
}

test "preflight reports observed availability independently of planned capacity" {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var peer: SetupPeer = .{ .mode = .ready };
    try run_with_test_peer(&.{
        "--event-id", first_event, "--phase", "1s,0,10,20,50,100",
    }, &writer, peer.provider());
    try testing.expectEqual(2, peer.calls);
    try contains(writer.buffered(), "initial_inventory event_id=" ++ first_event ++
        " class=\"general\" available=2 total=100");
}

test "preflight refuses invalid, unavailable and unauthorized Events before Visits" {
    const cases = [_]struct { mode: SetupPeer.Mode, calls: u32, reason: []const u8 }{
        .{ .mode = .creating, .calls = 1, .reason = "reason=event_not_ready state=creating" },
        .{ .mode = .unknown, .calls = 1, .reason = "reason=event_unavailable" },
        .{ .mode = .unauthorized, .calls = 1, .reason = "reason=authentication_failed" },
        .{ .mode = .wrong_event, .calls = 1, .reason = "reason=MismatchedEvent" },
        .{ .mode = .wrong_total, .calls = 2, .reason = "reason=MismatchedClasses" },
    };
    for (cases) |case| {
        var peer: SetupPeer = .{ .mode = case.mode };
        var buffer: [4096]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var diagnostics_buffer: [1024]u8 = undefined;
        var diagnostics: std.Io.Writer = .fixed(&diagnostics_buffer);
        try testing.expectError(error.PreflightFailed, run_test_output(&.{
            "--event-id", first_event,
        }, .{ .stdout = &writer, .stderr = &diagnostics }, peer.provider()));
        const result = writer.buffered();
        try testing.expectEqual(case.calls, peer.calls);
        try contains(diagnostics.buffered(), case.reason);
        try testing.expect(std.mem.indexOf(u8, result, "preflight_failure") == null);
        try testing.expect(std.mem.indexOf(u8, result, "outcome=") == null);
        try testing.expect(std.mem.indexOf(u8, result, "request=") == null);
    }
}

test "preflight time can open a future sale before the first Visit" {
    var buffer: [4096]u8 = undefined;
    const result = try output(&(reserve_and_confirm ++ .{
        "--event-id",   first_event, "--sale-window",   first_event, "1700000002", "1700000600",
        "--http-delay", "1s",        "--entry-weights", "0,1",       "--phase",    "5s,1,10,20,50,100",
    }), &buffer);
    try contains(result, "elapsed_ns=2000000000");
    try contains(result, "sale_starts_at=1700000002 sale_ends_at=1700000600 observed_at_unix=1700000002");
    try contains(result, "outcome=confirmed");
}

test "preflight rejects impossible plans and contradictory options" {
    const cases = [_]struct { args: []const []const u8, err: anyerror }{
        .{ .args = &.{ "--max-attempts", "1" }, .err = error.InsufficientSetupAttempts },
        .{ .args = &.{ "--completion-delay", "1ns", "--max-attempts", "3" }, .err = error.InsufficientSetupAttempts },
        .{ .args = &.{ "--phase", "1s,1,0,1,10,20" }, .err = error.DisabledSetupRoute },
        .{ .args = &.{ "--phase", "1s,1,10,20,0,1", "--drain", "0s" }, .err = error.DisabledSetupRoute },
        .{ .args = &.{ "--reserve-recovery", "off", "--recovery-grace", "1s" }, .err = error.ConflictingRecoveryOptions },
        .{ .args = &.{ "--drain", "0s", "--drain-get-rate", "10" }, .err = error.ConflictingDrainOptions },
        .{ .args = &.{"--plan"}, .err = error.DuplicateOption },
    };
    for (cases) |case| {
        var buffer: [1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var args: [16][]const u8 = undefined;
        args[0] = "--plan";
        @memcpy(args[1..][0..case.args.len], case.args);
        try testing.expectError(case.err, run_test(args[0 .. 1 + case.args.len], &writer));
        try testing.expectEqual(0, writer.buffered().len);
    }
}

test "preflight exhaustion preserves the original request and never starts Visitors" {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var diagnostics_buffer: [1024]u8 = undefined;
    var diagnostics: std.Io.Writer = .fixed(&diagnostics_buffer);
    try testing.expectError(error.PreflightFailed, run_test_output(&.{
        "--event-id", first_event,      "--max-attempts", "4", "--completion-delay", "1ns",
        "--fault",    "throttle-get:2",
    }, .{ .stdout = &writer, .stderr = &diagnostics }, null));
    const result = writer.buffered();
    try contains(result, "preflight status=failed posts=2 gets=2 attempts=4 unresolved=1");
    try contains(result, "stop_reason=attempt_limit");
    try contains(diagnostics.buffered(), "command=check_seats reason=shutdown");
    try testing.expect(std.mem.indexOf(u8, result, "request=") == null);
    try testing.expect(std.mem.indexOf(u8, result, "outcome=") == null);

    const carried = try output(&.{
        "--event-id",      first_event, "--max-attempts", "5", "--completion-delay", "1ns",
        "--entry-weights", "0,1",
    }, &buffer);
    try contains(carried, "preflight status=ready posts=2 gets=2 attempts=4 unresolved=0");
    try contains(carried, "active arrivals=1 missed=0 posts=1 gets=0 outcomes=1");
    try contains(carried, "attempts=5 unresolved=1 stop_reason=attempt_limit");
}

const SetupPeer = struct {
    mode: Mode,
    calls: u32 = 0,
    last_post: [1024]u8 = undefined,
    last_post_len: usize = 0,

    const Mode = enum {
        fail_on_contact,
        ready,
        creating,
        unknown,
        unauthorized,
        wrong_event,
        wrong_total,
        invalid_result,
        unresolved,
        cancel_visit,
        bad_visit,
        abort_visit,
        abort_confirm,
    };

    fn provider(self: *SetupPeer) http.ReplyProvider {
        return .{ .context = self, .provide = provide };
    }

    fn provide(context: *anyopaque, request: *const http.Request, _: http.Time) !http.ProvidedReply {
        const self: *SetupPeer = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (self.mode == .fail_on_contact) return error.PlanContactedPeer;
        if (self.mode == .abort_visit and self.calls == 4) return error.FixtureDispatchFailed;
        if (self.mode == .unresolved and self.calls > 1) {
            try testing.expectEqual(.GET, request.attempt.method);
            return .{ .delay_ns = 0, .outcome = .{ .status = 404 } };
        }
        try testing.expectEqual(.POST, request.attempt.method);
        self.last_post_len = request.attempt.body.len;
        @memcpy(self.last_post[0..self.last_post_len], request.attempt.body);
        try testing.expectEqualStrings("https://seat-simulator.example.test/operations", request.attempt.url);
        if (self.mode == .unresolved) {
            return .{ .delay_ns = 0, .outcome = .{ .failure = error.ConnectionResetByPeer } };
        }
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const input = try operation.parseInputJSON(arena.allocator(), request.attempt.body, .{
            .tenant = "seat-simulator",
            .now = 1_700_000_000,
        });
        const details = self.calls != 2 and !(self.mode == .abort_confirm and self.calls == 4);
        const command = input.body.?.object.get("command").?.string;
        try testing.expectEqualStrings(first_event, input.body.?.object.get("event_id").?.string);
        if (self.mode == .abort_confirm and self.calls == 6) {
            try testing.expectEqualStrings("confirm_seats", command);
            return error.FixtureDispatchFailed;
        }
        const reserve = self.mode == .abort_confirm and self.calls == 5;
        try testing.expectEqualStrings(if (reserve) "reserve_seats" else if (details)
            "get_event"
        else
            "check_seats", command);
        if (self.mode == .unauthorized) return .{ .delay_ns = 0, .outcome = .{ .status = 401 } };
        const id = if (self.mode == .wrong_event or (self.mode == .bad_visit and self.calls >= 3))
            second_event
        else
            first_event;
        const result_json = if (self.mode == .unknown)
            "{\"type\":\"FAILURE\",\"payload\":{\"code\":\"event_unavailable\"}}"
        else if (reserve)
            "{\"type\":\"SUCCESS\",\"payload\":{\"event_id\":\"" ++ first_event ++ "\"," ++
                "\"class\":\"general\",\"quantity\":1,\"reservation_id\":\"" ++ second_event ++ "\"}}"
        else if (details)
            try std.fmt.allocPrint(arena.allocator(), "{{\"type\":\"SUCCESS\",\"payload\":{{" ++
                "\"event_id\":\"{s}\",\"state\":\"{s}\",\"timeout_seconds\":30," ++
                "\"description\":\"Authorization: Bearer " ++ sentinel_token ++ "\"," ++
                "\"created_at\":0,\"sale_starts_at\":0,\"sale_ends_at\":1800000000,\"classes\":{{\"general\":100}}}}}}", .{
                id, if (self.mode == .creating) "creating" else "ready",
            })
        else
            try std.fmt.allocPrint(arena.allocator(), "{{\"type\":\"SUCCESS\",\"payload\":{{\"event_id\":\"{s}\"," ++
                "\"classes\":{{\"general\":{{\"total\":{d},\"available\":2}}}}}}}}", .{
                id, @as(u32, if (self.mode == .wrong_total) 101 else 100),
            });
        var writer: std.Io.Writer = .fixed(request.response);
        try operation.writeOutputJSON(&writer, &.{
            .id = input.id,
            .name = input.name,
            .tenant = input.tenant,
            .state = .{ .completed = try operation.parseCompletionJSON(arena.allocator(), result_json) },
            .last_updated = input.last_updated,
            .expires_at = input.expires_at,
            .hash = input.hash,
        });
        if (self.mode == .invalid_result) {
            const kind = std.mem.indexOf(u8, writer.buffered(), "SUCCESS").?;
            @memcpy(request.response[kind..][0..7], "INVALID");
        }
        return .{
            .delay_ns = if ((self.mode == .cancel_visit or self.mode == .abort_visit) and self.calls == 3)
                std.time.ns_per_s
            else
                0,
            .outcome = .{ .status = 200 },
            .length = writer.buffered().len,
        };
    }
};
const reserve_and_confirm = [_][]const u8{
    "--available-weights", "1,0,0",
    "--reserved-weights",  "1,0,0",
    "--browse-delay",      "0ns",
    "--confirm-delay",     "0ns",
    "--idle-delay",        "60s",
};

test "logical totals count limited active holds and keep uncertain confirmations unresolved" {
    var buffer: [4096]u8 = undefined;
    const limited = try output(&(reserve_and_confirm ++ .{
        "--entry-weights", "0,1", "--max-steps", "3", "--phase", "2s,1,10,20,50,100",
    }), &buffer);
    try contains(limited, "outcome=step_limit");
    try contains(try find_line(limited, "final "), "reservations=1 confirmed=0 abandonments=1 failures=0");

    const uncertain = try output(&(reserve_and_confirm ++ .{
        "--entry-weights", "0,1",                  "--http-delay", "200ms",
        "--phase",         "700ms,1,10,20,50,100", "--drain",      "0s",
    }), &buffer);
    try contains(uncertain, "dispositions=success,success,success,unresolved");
    const final = try find_line(uncertain, "final ");
    try contains(final, "visits_ended=1 visits_interrupted=1 pending_operations=0");
    try contains(final, "reservations=1 confirmed=0 abandonments=0 failures=0");
    try contains(final, "attempts=6 unresolved=1");
}

test "scheduler error counts a hold when Confirm could not dispatch" {
    var capture: std.Io.Writer.Allocating = .init(testing.allocator);
    defer capture.deinit();
    var peer: SetupPeer = .{ .mode = .abort_confirm };
    try testing.expectError(error.FixtureDispatchFailed, run_with_test_peer(
        &(reserve_and_confirm ++ .{ "--event-id", first_event, "--entry-weights", "0,1" }),
        &capture.writer,
        peer.provider(),
    ));
    try testing.expectEqual(6, peer.calls);
    const final = try find_line(capture.written(), "final status=failed");
    try contains(final, "visits_ended=1 visits_interrupted=1 pending_operations=0");
    try contains(final, "reservations=1 confirmed=0 abandonments=1 failures=1");
    try contains(final, "attempts=5 unresolved=0");
}

test "zero weights force entry, Event, full class tag and party size" {
    const fixture = [_][]const u8{
        "--event-id",          first_event,
        "--event-id",          second_event,
        "--inventory",         second_event,
        " A, \"balcony\": 2 ", "2",
        "--inventory",         second_event,
        "other",               "8",
        "--event-weight",      first_event,
        "0",                   "--event-weight",
        second_event,          "7",
        "--party-weight",      "2",
        "5",                   "--party-weight",
        "1",                   "0",
    };
    var buffer: [2048]u8 = undefined;
    const cases = [_]struct {
        entry_weights: []const u8,
        balcony_weight: []const u8,
        other_weight: []const u8,
        entry: []const u8,
        class: []const u8,
        operations: []const u8,
    }{
        .{
            .entry_weights = "1,0",
            .balcony_weight = "3",
            .other_weight = "0",
            .entry = "entry=list",
            .class = "class=\" A, \\\"balcony\\\": 2 \"",
            .operations = "operations=5 posts=5 gets=0",
        },
        .{
            .entry_weights = "0,1",
            .balcony_weight = "0",
            .other_weight = "9",
            .entry = "entry=direct",
            .class = "class=\"other\"",
            .operations = "operations=4 posts=4 gets=0",
        },
    };
    for (cases) |case| {
        const result = try output(&(reserve_and_confirm ++ fixture ++ .{
            "--entry-weights",   case.entry_weights,
            "--class-weight",    " A, \"balcony\": 2 ",
            case.balcony_weight, "--class-weight",
            "other",             case.other_weight,
        }), &buffer);
        try contains(result, "outcome=confirmed");
        try contains(result, "event_id=" ++ second_event);
        try contains(result, case.class);
        try contains(result, "quantity=2");
        try contains(result, case.entry);
        try contains(result, case.operations);
    }
}

test "invalid preferences fail before running the visit" {
    const largest = "18446744073709551615";
    const cases = [_]struct { args: []const []const u8, err: anyerror }{
        .{ .args = &.{ "--entry-weights", "0,0" }, .err = error.ZeroWeightSum },
        .{ .args = &.{ "--entry-weights", "1,2,3" }, .err = error.InvalidEntryWeights },
        .{ .args = &.{ "--entry-weights", largest ++ ",1" }, .err = error.WeightSumOverflow },
        .{ .args = &.{ "--max-class-switches", "31" }, .err = error.InvalidClassSwitches },
        .{ .args = &.{ "--event-weight", first_event, "1" }, .err = error.UnknownFixtureEvent },
        .{ .args = &.{ "--event-id", first_event, "--event-weight", first_event, "0" }, .err = error.ZeroWeightSum },
        .{
            .args = &.{ "--event-id", first_event, "--event-id", second_event, "--event-weight", first_event, largest },
            .err = error.WeightSumOverflow,
        },
        .{
            .args = &.{ "--event-id", first_event, "--event-weight", first_event, "1", "--event-weight", first_event, "2" },
            .err = error.DuplicateEventWeight,
        },
        .{ .args = &.{ "--class-weight", "general", "0" }, .err = error.ZeroWeightSum },
        .{ .args = &.{ "--class-weight", "general", "-1" }, .err = error.InvalidNumber },
        .{ .args = &.{ "--class-weight", "capacity", "1" }, .err = error.InvalidTag },
        .{
            .args = &.{ "--class-weight", "general", largest, "--class-weight", "premium", "1" },
            .err = error.WeightSumOverflow,
        },
        .{
            .args = &.{ "--class-weight", "general", "1", "--class-weight", "general", "0" },
            .err = error.DuplicateClassWeight,
        },
        .{ .args = &.{ "--party-weight", "0", "1" }, .err = error.InvalidPartySize },
        .{ .args = &.{ "--party-weight", "1", "0" }, .err = error.ZeroWeightSum },
        .{ .args = &.{ "--party-weight", "1", "18446744073709551616" }, .err = error.InvalidNumber },
        .{
            .args = &.{ "--party-weight", "1", largest, "--party-weight", "2", "1" },
            .err = error.WeightSumOverflow,
        },
        .{
            .args = &.{ "--party-weight", "1", "1", "--party-weight", "1", "2" },
            .err = error.DuplicatePartyWeight,
        },
    };
    for (cases) |case| {
        var buffer: [2048]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try testing.expectError(case.err, run_test(case.args, &writer));
        try testing.expectEqual(0, writer.buffered().len);
    }
}

test "scripted Visit UUIDs reproduce across runs and polling schedules" {
    var first: [16 * 1024]u8 = undefined;
    var second: [16 * 1024]u8 = undefined;
    try testing.expectEqualStrings(try output(&.{}, &first), try output(&.{"scripted"}, &second));

    const direct = reserve_and_confirm ++ .{ "--entry-weights", "0,1", "--seed" };
    const baseline = try output(&(direct ++ .{"42"}), &first);
    try contains(baseline, "outcome=confirmed");
    try contains(baseline, "operations=4 posts=4 gets=0");
    try testing.expectEqualStrings(baseline, try output(&(.{"scripted"} ++ direct ++ .{"42"}), &second));
    const confirmation = try confirmation_id(baseline);
    const changed_seed = try output(&(direct ++ .{"43"}), &second);
    try testing.expect(!std.mem.eql(u8, confirmation, try confirmation_id(changed_seed)));
    const changed_user = try output(&(direct ++ .{ "42", "--user-id-offset", "1" }), &second);
    try contains(changed_user, "user_id=1 ");
    try testing.expect(!std.mem.eql(u8, confirmation, try confirmation_id(changed_user)));
    const with_polls = try output(&(direct ++ .{ "42", "--completion-delay", "1us" }), &second);
    try contains(with_polls, "gets=4");
    try testing.expectEqualStrings(confirmation, try confirmation_id(with_polls));
}

test "scripted preflight and Visits use distinct UUIDs at the formerly colliding user ID" {
    const arguments = reserve_and_confirm ++ .{
        "--user-id-offset", "17906071049154247627", "--entry-weights", "1,0",
        "--phase",          "1s,1,10,20,50,100",    "--seed",
    };
    var buffer: [4096]u8 = undefined;
    for ([_][]const u8{ "1", "42" }) |seed| {
        const result = try output(&(arguments ++ .{seed}), &buffer);
        try contains(result, "preflight status=ready posts=2");
        const visit = try find_line(result, "outcome=");
        try contains(visit, "entry=list");
        try contains(visit, "outcome=confirmed");
        try contains(visit, "operations=5 posts=5 gets=0");
        _ = try confirmation_id(visit);
    }
}

test "fixture declarations configure weighted Events and poll pending Results" {
    var buffer: [2048]u8 = undefined;
    const result = try output(&(.{"scripted"} ++ reserve_and_confirm ++ .{
        "--entry-weights",
        "0,1",
        "--event-weight",
        second_event,
        "0",
        "--class-weight",
        " A, \"balcony\": 2 ",
        "1",
        "--inventory",
        first_event,
        "z",
        "4294967295",
        "--event-id",
        first_event,
        "--event-id",
        second_event,
        "--inventory",
        first_event,
        " A, \"balcony\": 2 ",
        "2",
        "--inventory",
        second_event,
        "side",
        "3",
        "--hold-seconds",
        first_event,
        "10",
        "--hold-seconds",
        second_event,
        "11",
        "--sale-window",
        first_event,
        "100",
        "200",
        "--sale-window",
        second_event,
        "20",
        "30",
        "--start-unix",
        "120",
        "--http-delay",
        "20ms",
        "--completion-delay",
        "250ms",
    }), &buffer);
    try contains(result, "outcome=confirmed");
    try contains(result, "event_id=" ++ first_event);
    try contains(result, "class=\" A, \\\"balcony\\\": 2 \"");
    try contains(result, "operations=4 posts=4 gets=4");
}

test "closed sale stops after current Event details" {
    var buffer: [2048]u8 = undefined;
    const result = try output(&.{
        "--event-id",      first_event,
        "--sale-window",   first_event,
        "100",             "200",
        "--start-unix",    "200",
        "--entry-weights", "0,1",
        "--idle-delay",    "60s",
    }, &buffer);
    try contains(result, "outcome=outside_sale_window");
    try contains(result, "operations=1 posts=1 gets=0");
}

test "reply delay removes Reserve from the eligible choices at the hold cutoff" {
    const fixture = reserve_and_confirm ++ .{
        "--event-id",     first_event,
        "--sale-window",  first_event,
        "100",            "132",
        "--start-unix",   "120",
        "--hold-seconds", first_event,
        "10",             "--entry-weights",
        "0,1",
    };
    var buffer: [2048]u8 = undefined;
    try contains(try output(&fixture, &buffer), "outcome=confirmed");
    const delayed = try output(&(fixture ++ .{ "--http-delay", "500ms" }), &buffer);
    try contains(delayed, "outcome=left");
    try contains(delayed, "operations=2 posts=2 gets=0");
}

test "zero decision weights can force a visit to leave before Reserve" {
    var buffer: [2048]u8 = undefined;
    const result = try output(&.{
        "--entry-weights", "0,1", "--available-weights", "0,0,1",
        "--browse-delay",  "0ns", "--idle-delay",        "60s",
    }, &buffer);
    try contains(result, "outcome=left");
    try contains(result, "operations=2 posts=2 gets=0");
}

test "Reserve waits after Check and rechecks the sale cutoff" {
    const arguments = reserve_and_confirm ++ .{
        "--event-id",      first_event, "--entry-weights", "0,1",
        "--reserve-delay", "2s..3s",    "--phase",         "5s,1,10,20,50,100",
    };
    var capture: std.Io.Writer.Allocating = .init(testing.allocator);
    defer capture.deinit();
    try run_test(&arguments, &capture.writer);
    const waiting = try find_line(
        capture.written(),
        "progress phase=active phase_index=1 elapsed_ns=1000000000",
    );
    try contains(waiting, "pending_operations=0 posts=4");
    try contains(waiting, "reservations=0 confirmed=0");
    try contains(capture.written(), "outcome=confirmed");

    var buffer: [2048]u8 = undefined;
    const closed = try output(&(arguments ++ .{
        "--sale-window", first_event, "1700000000", "1700000032",
    }), &buffer);
    try contains(closed, "outcome=outside_sale_window");
    try contains(closed, "operations=2 posts=2 gets=0");
}

test "closed scripted population starts fresh visits after abandonment" {
    var buffer: [2048]u8 = undefined;
    const result = try output(&.{
        "--event-id",     first_event,          "--inventory", first_event,       "general", "1",
        "--hold-seconds", first_event,          "5",           "--entry-weights", "0,1",     "--available-weights",
        "1,0,0",          "--reserved-weights", "0,1,0",       "--browse-delay",  "0ns",     "--idle-delay",
        "15s..15s",
    }, &buffer);
    const visits = result[std.mem.indexOf(u8, result, "outcome=").?..];
    var lines = std.mem.tokenizeScalar(u8, visits, '\n');
    for ([_][]const u8{ "visit=1", "visit=2", "visit=3", "visit=4" }) |number| {
        const line = lines.next() orelse return error.MissingVisit;
        try contains(line, "outcome=abandoned user_id=0");
        try contains(line, "operations=3 posts=3 gets=0");
        try contains(line, number);
    }
    try contains(lines.next() orelse return error.MissingTotals, "active arrivals=4");
    try contains(lines.next() orelse return error.MissingPeaks, "peak_participants=1 peak_slots=1");
    try testing.expectEqual(null, lines.next());
}

test "scripted late confirmation reports the virtual peer's expiry Result" {
    var buffer: [2048]u8 = undefined;
    const result = try output(&.{
        "--event-id",      first_event,      "--hold-seconds",      first_event,      "2",
        "--entry-weights", "0,1",            "--available-weights", "1,0,0",          "--reserved-weights",
        "0,0,1",           "--browse-delay", "0ns",                 "--expiry-delay", "1ns..3ns",
        "--idle-delay",    "60s",
    }, &buffer);
    try contains(result, "outcome=operation_failed");
    try contains(result, "code=reservation_expired");
    try contains(result, "operations=4 posts=4 gets=0");
    try contains(try find_line(result, "final "), "reservations=1 confirmed=0 abandonments=0 failures=0");
}

test "closed profile ramps demand and lets excess Eventgoers finish" {
    var buffer: [4096]u8 = undefined;
    const result = try output(&.{
        "--model",          "closed",                       "--capacity",      "4",                    "--slots",             "2",
        "--phase",          "3s,0..3,10..20,20,20..10,100", "--phase",         "2s,4..0,20,20,10,100", "--phase",             "6s,0,20,20,10,100",
        "--user-id-offset", "10",                           "--entry-weights", "0,1",                  "--available-weights", "0,0,1",
        "--browse-delay",   "3s",                           "--http-delay",    "200ms",                "--idle-delay",        "60s",
    }, &buffer);
    try contains(result, "outcome=left user_id=13");
    try contains(result, "active arrivals=4 missed=0 posts=8 gets=0 outcomes=4 confirmed=0");
    try contains(result, "peak_participants=4 peak_slots=2");
}

test "open profiles miss arrivals at capacity and reuse participant streams without idle waits" {
    var first: [4096]u8 = undefined;
    var second: [4096]u8 = undefined;
    const args = reserve_and_confirm ++ .{
        "--model", "open",               "--capacity",      "1",   "--slots",      "1",
        "--phase", "3s,4,100,20,50,100", "--entry-weights", "0,1", "--http-delay", "100ms",
    };
    const result = try output(&args, &first);
    try testing.expectEqualStrings(result, try output(&args, &second));
    try contains(result, "active arrivals=6 missed=6 posts=24 gets=0 outcomes=6 confirmed=6");
    try contains(result, "peak_participants=1 peak_slots=1");
    try contains(try find_line(result, "final "), "reservations=6 confirmed=6 abandonments=0 failures=0 missed=6");
    const visits = result[std.mem.indexOf(u8, result, "outcome=").?..];
    var lines = std.mem.splitScalar(u8, visits, '\n');
    const first_visit = lines.next().?;
    const second_visit = lines.next().?;
    try contains(first_visit, "user_id=0 ");
    try contains(second_visit, "user_id=0 ");
    try contains(first_visit, "visit=1 ");
    try contains(second_visit, "visit=2 ");
    try testing.expect(!std.mem.eql(u8, try confirmation_id(first_visit), try confirmation_id(second_visit)));
}

test "warm-up sale changes active inventory and preserves the participant" {
    var buffer: [4096]u8 = undefined;
    const result = try output(&.{
        "--event-id",      first_event,            "--inventory",         first_event,            "general",            "1",
        "--warmup-phase",  "500ms,1,10,20,50,100", "--warmup-phase",      "500ms,1,10,20,50,100", "--phase",            "500ms,1,10,20,50,100",
        "--entry-weights", "0,1",                  "--available-weights", "1,0,0",                "--reserved-weights", "1,0,0",
        "--browse-delay",  "0ns",                  "--confirm-delay",     "0ns",
    }, &buffer);
    try contains(result, "warmup arrivals=1 missed=0 posts=4 gets=0 outcomes=1 confirmed=1");
    try contains(result, "class=\"general\" available=0 total=1");
    try contains(result, "outcome=insufficient_seats user_id=0");
    try contains(result, "visit=2 ");
    try contains(result, "active arrivals=1 missed=0 posts=2 gets=0 outcomes=1 confirmed=0");
}

test "profile route budgets disable dispatch independently and retain rate credit" {
    var buffer: [4096]u8 = undefined;
    const get_only = try output(&.{
        "--warmup-phase",  "1s,1,1,1,0,1", "--phase",            "500ms,1,0,1,10,1",
        "--entry-weights", "0,1",          "--completion-delay", "1ns",
        "--browse-delay",  "0ns",
    }, &buffer);
    try contains(get_only, "warmup arrivals=1 missed=0 posts=1 gets=0");
    try contains(get_only, "active arrivals=0 missed=0 posts=0 gets=1");

    const credit = try output(&.{
        "--warmup-phase",  "600ms,1,1,1,0,1", "--phase",        "600ms,1,1,1,0,1",
        "--entry-weights", "0,1",             "--browse-delay", "0ns",
    }, &buffer);
    try contains(credit, "warmup arrivals=1 missed=0 posts=0 gets=0");
    try contains(credit, "active arrivals=0 missed=0 posts=1 gets=0");
}

test "open warm-up counts missed arrivals before remaining in-flight work completes" {
    var buffer: [4096]u8 = undefined;
    const result = try output(&.{
        "--model",         "open",          "--warmup-phase", "1s,4,10,2,0,1",
        "--phase",         "1s,2,10,2,0,1", "--http-delay",   "1500ms",
        "--entry-weights", "0,1",
    }, &buffer);
    try contains(result, "warmup arrivals=1 missed=3 posts=1 gets=0 outcomes=0 confirmed=0");
    try contains(result, "active arrivals=0 missed=2 posts=0 gets=0 outcomes=1 confirmed=0");
    try contains(result, "operations=1 posts=1 gets=0 visit=1");
}

test "invalid profiles fail before writing results" {
    const cases = [_]struct { arguments: []const []const u8, err: anyerror }{
        .{ .arguments = &.{ "--model", "other" }, .err = error.InvalidModel },
        .{ .arguments = &.{ "--model", "closed", "--model", "open" }, .err = error.DuplicateOption },
        .{ .arguments = &.{ "--capacity", "0" }, .err = error.InvalidCapacity },
        .{ .arguments = &.{ "--capacity", "10001" }, .err = error.InvalidCapacity },
        .{ .arguments = &.{ "--slots", "0" }, .err = error.InvalidSlotCount },
        .{ .arguments = &.{ "--slots", "1025" }, .err = error.InvalidSlotCount },
        .{ .arguments = &.{ "--slots", "1", "--slots", "2" }, .err = error.DuplicateOption },
        .{ .arguments = &.{ "--max-pending", "0" }, .err = error.InvalidWorkloadLimits },
        .{ .arguments = &.{ "--max-unresolved", "0" }, .err = error.InvalidWorkloadLimits },
        .{ .arguments = &.{ "--max-attempts", "0" }, .err = error.InvalidWorkloadLimits },
        .{
            .arguments = &.{ "--max-attempts", "18446744073709551616" },
            .err = error.InvalidNumber,
        },
        .{
            .arguments = &.{ "--max-pending", "1", "--max-pending", "2" },
            .err = error.DuplicateOption,
        },
        .{ .arguments = &.{ "--phase", "1s,1,2,3,4" }, .err = error.InvalidPhase },
        .{ .arguments = &.{ "--phase", "1s,1,2,3,4,5,6" }, .err = error.InvalidPhase },
        .{ .arguments = &.{ "--phase", "0s,1,2,3,4,5" }, .err = error.InvalidPhase },
        .{ .arguments = &.{ "--drain", "60" }, .err = error.InvalidDuration },
        .{ .arguments = &.{ "--drain", "0s", "--drain", "1s" }, .err = error.DuplicateOption },
        .{ .arguments = &.{ "--drain-get-rate", "4294967296" }, .err = error.InvalidNumber },
        .{ .arguments = &.{ "--drain-get-burst", "0" }, .err = error.InvalidPhase },
        .{ .arguments = &.{ "--drain", "18446744073709551615ns" }, .err = error.ProfileTooLong },
        .{ .arguments = &.{ "--phase", "1s,1,2,0,4,5" }, .err = error.InvalidPhase },
        .{ .arguments = &.{ "--phase", "1s,1,2,3,4,0" }, .err = error.InvalidPhase },
        .{ .arguments = &.{ "--phase", "1s,1,2..3..4,3,4,5" }, .err = error.InvalidNumber },
        .{ .arguments = &.{ "--phase", "1s,1..2,2,3,4,5" }, .err = error.InvalidDemand },
        .{
            .arguments = &.{ "--model", "open", "--phase", "1s,1000000001..0,2,3,4,5" },
            .err = error.InvalidDemand,
        },
        .{
            .arguments = &.{ "--warmup-phase", "18446744073709551615ns,0,0,1,0,1" },
            .err = error.ProfileTooLong,
        },
        .{
            .arguments = &.{ "--start-unix", "9007199254740991" },
            .err = error.ProfileTooLong,
        },
        .{
            .arguments = &.{ "--user-id-offset", "18446744073709551615", "--capacity", "2" },
            .err = error.UserIdRangeOverflow,
        },
        .{
            .arguments = &.{ "--phase", "1s,1,4294967295,1,0,1", "--max-attempts", "4294967296" },
            .err = error.PostBudgetTooLarge,
        },
    };
    for (cases) |case| {
        var buffer: [2048]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try testing.expectError(case.err, run_test(case.arguments, &writer));
        try testing.expectEqual(0, writer.buffered().len);
    }
}

test "help lists scripted options and the live plan interface" {
    var buffer: [8192]u8 = undefined;
    const result = try output(&.{ "scripted", "--help" }, &buffer);
    for ([_][]const u8{
        "scripted",
        "--help",
        "--seed",
        "--user-id-offset",
        "--event-id",
        "--inventory",
        "--hold-seconds",
        "--sale-window",
        "--start-unix",
        "--http-delay",
        "--completion-delay",
        "--model closed|open",
        "--capacity",
        "--slots",
        "--max-pending",
        "--max-unresolved",
        "--max-attempts",
        "--plan",
        "live --api-url HTTPS_ORIGIN --event-id UUID",
        "--connect-timeout",
        "--warm-connections",
        "--dns-refresh",
        "PASETO_TOKEN",
        "Live execution can consume real test inventory",
        "--warmup-phase",
        "--phase",
        "--drain DURATION",
        "--drain-get-rate",
        "--drain-get-burst",
        "DURATION,DEMAND,POST_RATE,POST_BURST,GET_RATE,GET_BURST",
        "--entry-weights",
        "--event-weight",
        "--class-weight",
        "--party-weight",
        "--max-class-switches",
        "--available-weights",
        "--reserved-weights",
        "--max-refreshes",
        "--max-steps",
        "--visit-timeout",
        "--browse-delay",
        "--reserve-delay",
        "--refresh-delay",
        "--confirm-delay",
        "--idle-delay",
        "--expiry-delay",
        "--admission-timeout",
        "--observation-timeout",
        "--attempt-timeout",
        "--poll-interval",
        "--poll-jitter",
        "--backoff-initial",
        "--backoff-max",
        "--max-posts",
        "--max-gets",
        "--reserve-recovery",
        "--recovery-grace",
        "--fault throttle-post:N",
        "--fault throttle-get:N",
        "--fault lose-reserve:N",
        "seat-simulator scripted --fault lose-reserve:1",
    }) |option| try contains(result, option);
    var live_buffer: [8192]u8 = undefined;
    try testing.expectEqualStrings(result, try output(&.{ "live", "--help" }, &live_buffer));
}

test "scripted faults exercise query-only and POST recovery" {
    const arguments = reserve_and_confirm ++ .{ "--entry-weights", "0,1", "--fault", "lose-reserve:1" };
    var buffer: [2048]u8 = undefined;
    const immediate = try output(&arguments, &buffer);
    try contains(immediate, "outcome=confirmed");
    try contains(immediate, "operations=4 posts=4 gets=1");

    const delayed = arguments ++ .{ "--completion-delay", "6s" };
    try contains(try output(&delayed, &buffer), "operations=4 posts=5");
    try contains(try output(&(delayed ++ .{ "--reserve-recovery", "off" }), &buffer), "operations=4 posts=4");
    const spent = try output(&(delayed ++ .{ "--max-posts", "1" }), &buffer);
    try contains(spent, "outcome=confirmed");
    try contains(spent, "operations=4 posts=4");
    const throttled = try output(&(delayed ++ .{ "--fault", "throttle-post:6" }), &buffer);
    try contains(throttled, "outcome=confirmed");
    try contains(throttled, "operations=4 posts=5");
    const long_grace = try output(&(delayed ++ .{ "--recovery-grace", "7s" }), &buffer);
    try contains(long_grace, "outcome=confirmed");
    try contains(long_grace, "operations=4 posts=4");
}

test "scripted throttles retry both routes reproducibly without changing choices" {
    const arguments = [_][]const u8{
        "--entry-weights",     "0,1",
        "--available-weights", "1,0,0",
        "--reserved-weights",  "1,0,0",
        "--party-weight",      "1",
        "10",                  "--party-weight",
        "2",                   "10",
        "--browse-delay",      "100ms..400ms",
        "--confirm-delay",     "100ms..400ms",
        "--idle-delay",        "60s",
        "--completion-delay",  "250ms",
        "--poll-interval",     "500ms",
        "--poll-jitter",       "100ms",
    };
    const faults = arguments ++ .{ "--fault", "throttle-get:3", "--fault", "throttle-post:3" };
    var baseline_buffer: [2048]u8 = undefined;
    var fault_buffer: [2048]u8 = undefined;
    var repeat_buffer: [2048]u8 = undefined;
    const baseline = try output(&arguments, &baseline_buffer);
    const fault = try output(&faults, &fault_buffer);
    const repeat = try output(&faults, &repeat_buffer);
    try testing.expectEqualStrings(fault, repeat);
    try contains(baseline, "outcome=confirmed");
    try contains(baseline, "operations=4 posts=4 gets=4");
    try contains(fault, "operations=4 posts=5 gets=5");
    var baseline_lines = std.mem.splitScalar(u8, baseline[std.mem.indexOf(u8, baseline, "outcome=").?..], '\n');
    var fault_lines = std.mem.splitScalar(u8, fault[std.mem.indexOf(u8, fault, "outcome=").?..], '\n');
    var baseline_parts = std.mem.splitSequence(u8, baseline_lines.first(), " operations=4 posts=4 gets=4");
    var fault_parts = std.mem.splitSequence(u8, fault_lines.first(), " operations=4 posts=5 gets=5");
    try testing.expectEqualStrings(baseline_parts.first(), fault_parts.first());
    try testing.expectEqualStrings(baseline_parts.rest(), fault_parts.rest());
    try contains(baseline_lines.rest(), "active arrivals=1 missed=0 posts=4 gets=4");
    try contains(fault_lines.rest(), "active arrivals=1 missed=0 posts=5 gets=5");
}

test "scripted faults respect Retry-After, attempt deadlines and route budgets" {
    const direct = reserve_and_confirm ++ .{ "--entry-weights", "0,1" };
    const first_throttled = direct ++ .{ "--fault", "throttle-post:3" };
    var buffer: [2048]u8 = undefined;
    const deadline = try output(&(first_throttled ++ .{
        "--admission-timeout", "1s",  "--observation-timeout", "2s",
        "--backoff-initial",   "1ms", "--backoff-max",         "1ms",
    }), &buffer);
    try contains(deadline, "operations=1 posts=1 gets=0");
    try contains(deadline, "reason=observation_deadline unresolved=false");
    const posts = try output(&(first_throttled ++ .{ "--max-posts", "1" }), &buffer);
    try contains(posts, "reason=post_budget unresolved=false");
    const gets = try output(&(direct ++ .{
        "--fault", "lose-reserve:1", "--fault", "throttle-get:1", "--max-gets", "1",
    }), &buffer);
    try contains(gets, "operations=3 posts=3 gets=1");
    try contains(gets, "reason=get_budget unresolved=true");
    var writer: std.Io.Writer = .fixed(&buffer);
    var diagnostics_buffer: [1024]u8 = undefined;
    var diagnostics: std.Io.Writer = .fixed(&diagnostics_buffer);
    try testing.expectError(error.PreflightFailed, run_test_output(&(direct ++ .{
        "--attempt-timeout", "1ms", "--http-delay", "2ms", "--max-gets", "1",
    }), .{ .stdout = &writer, .stderr = &diagnostics }, null));
    try contains(writer.buffered(), "preflight status=failed posts=1 gets=1 attempts=2 unresolved=1");
    try contains(diagnostics.buffered(), "command=get_event reason=get_budget");
}

test "invalid invocations fail before writing a visit outcome" {
    const declare = [_][]const u8{ "--event-id", first_event };
    const inventory = declare ++ .{ "--inventory", first_event, "general" };
    const hold = declare ++ .{ "--hold-seconds", first_event };
    const sale = declare ++ .{ "--sale-window", first_event };
    const cases = [_]struct { arguments: []const []const u8, err: anyerror }{
        .{ .arguments = &.{"live"}, .err = error.MissingApiUrl },
        .{ .arguments = &.{"--unknown"}, .err = error.UnknownOption },
        .{ .arguments = &.{"--seed"}, .err = error.MissingOptionValue },
        .{ .arguments = &.{ "--seed", "1", "--seed", "2" }, .err = error.DuplicateOption },
        .{ .arguments = &.{ "--seed", "18446744073709551616" }, .err = error.InvalidNumber },
        .{ .arguments = &.{ "--user-id-offset", "-1" }, .err = error.InvalidNumber },
        .{ .arguments = &.{ "--start-unix", "9007199254740992" }, .err = error.InvalidTimestamp },
        .{ .arguments = &.{ "--http-delay", "3" }, .err = error.InvalidDuration },
        .{ .arguments = &.{ "--progress-interval", "99ms" }, .err = error.InvalidProgressInterval },
        .{ .arguments = &.{ "--progress-interval", "2" }, .err = error.InvalidDuration },
        .{ .arguments = &.{ "--progress-interval", "1s", "--progress-interval", "1s" }, .err = error.DuplicateOption },
        .{ .arguments = &.{ "--completion-delay", "18446744074s" }, .err = error.InvalidDuration },
        .{ .arguments = &.{ "--available-weights", "1,2" }, .err = error.InvalidDecisionWeights },
        .{ .arguments = &.{ "--reserved-weights", "1,2,3,4" }, .err = error.InvalidDecisionWeights },
        .{
            .arguments = &.{ "--reserved-weights", "1,18446744073709551615,0" },
            .err = error.WeightSumOverflow,
        },
        .{ .arguments = &.{ "--browse-delay", "1s..9ms" }, .err = error.InvertedDelayRange },
        .{ .arguments = &.{ "--reserve-delay", "35s..25s" }, .err = error.InvertedDelayRange },
        .{ .arguments = &.{ "--refresh-delay", "1..2s" }, .err = error.InvalidDuration },
        .{ .arguments = &.{ "--confirm-delay", "1s..2s..3s" }, .err = error.InvalidDuration },
        .{ .arguments = &.{ "--idle-delay", "0ns..1s" }, .err = error.ZeroIdleDelay },
        .{ .arguments = &.{ "--expiry-delay", "18446744074s" }, .err = error.InvalidDuration },
        .{ .arguments = &.{ "--max-steps", "0" }, .err = error.InvalidVisitSteps },
        .{ .arguments = &.{ "--visit-timeout", "0ns" }, .err = error.InvalidVisitTimeout },
        .{ .arguments = &.{ "--max-refreshes", "0", "--max-refreshes", "1" }, .err = error.DuplicateOption },
        .{ .arguments = &.{ "--admission-timeout", "0ns" }, .err = error.InvalidPolicy },
        .{ .arguments = &.{ "--observation-timeout", "0ns" }, .err = error.InvalidPolicy },
        .{ .arguments = &.{ "--attempt-timeout", "0ns" }, .err = error.InvalidPolicy },
        .{ .arguments = &.{ "--poll-interval", "0ns" }, .err = error.InvalidPolicy },
        .{ .arguments = &.{ "--poll-jitter", "1" }, .err = error.InvalidDuration },
        .{ .arguments = &.{ "--backoff-initial", "0ns" }, .err = error.InvalidPolicy },
        .{ .arguments = &.{ "--backoff-max", "1s" }, .err = error.InvalidPolicy },
        .{ .arguments = &.{ "--max-posts", "0" }, .err = error.InvalidPolicy },
        .{ .arguments = &.{ "--max-gets", "0" }, .err = error.InvalidPolicy },
        .{ .arguments = &.{ "--max-gets", "4294967296" }, .err = error.InvalidNumber },
        .{ .arguments = &.{ "--reserve-recovery", "true" }, .err = error.InvalidReserveRecovery },
        .{
            .arguments = &.{ "--reserve-recovery", "off", "--recovery-grace", "0ns" },
            .err = error.InvalidPolicy,
        },
        .{
            .arguments = &.{ "--poll-interval", "1s", "--poll-interval", "2s" },
            .err = error.DuplicateOption,
        },
        .{ .arguments = &.{ "--fault", "unknown:1" }, .err = error.InvalidFaultSelector },
        .{ .arguments = &.{ "--fault", "throttle-get" }, .err = error.InvalidFaultSelector },
        .{ .arguments = &.{ "--fault", "throttle-post:0" }, .err = error.InvalidFaultSelector },
        .{ .arguments = &.{ "--fault", "lose-reserve:1:2" }, .err = error.InvalidFaultSelector },
        .{ .arguments = &.{ "--fault", "throttle-post:4294967296" }, .err = error.InvalidFaultSelector },
        .{
            .arguments = &.{ "--fault", "throttle-get:1", "--fault", "throttle-get:01" },
            .err = error.DuplicateFault,
        },
        .{ .arguments = &.{ "live", "--fault", "throttle-post:1" }, .err = error.OptionNotSupportedInMode },
        .{
            .arguments = &.{ "--event-id", "00000000-0000-0000-0000-00000000000B" },
            .err = error.InvalidUUID,
        },
        .{ .arguments = &(declare ++ declare), .err = error.DuplicateEvent },
        .{
            .arguments = &.{ "--inventory", first_event, "general", "1" },
            .err = error.UnknownFixtureEvent,
        },
        .{ .arguments = &(inventory ++ .{"0"}), .err = error.InvalidSeatCount },
        .{ .arguments = &(inventory ++ .{"4294967296"}), .err = error.InvalidSeatCount },
        .{
            .arguments = &(declare ++ .{ "--inventory", first_event, "capacity", "1" }),
            .err = error.InvalidTag,
        },
        .{
            .arguments = &(inventory ++ .{ "1", "--inventory", first_event, "general", "2" }),
            .err = error.DuplicateSeatClass,
        },
        .{ .arguments = &(hold ++ .{"0"}), .err = error.InvalidHoldSeconds },
        .{ .arguments = &(hold ++ .{"4294967296"}), .err = error.InvalidHoldSeconds },
        .{
            .arguments = &(hold ++ .{ "1", "--hold-seconds", first_event, "2" }),
            .err = error.DuplicateHoldSeconds,
        },
        .{ .arguments = &(sale ++ .{ "2", "1" }), .err = error.InvalidSaleWindow },
        .{
            .arguments = &(sale ++ .{ "0", "1", "--sale-window", first_event, "2", "3" }),
            .err = error.DuplicateSaleWindow,
        },
    };
    for (cases) |case| {
        var buffer: [2048]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try testing.expectError(case.err, run_test(case.arguments, &writer));
        try testing.expectEqual(0, writer.buffered().len);
    }
}

fn output(arguments: []const []const u8, buffer: []u8) ![]const u8 {
    var capture: std.Io.Writer.Allocating = .init(testing.allocator);
    defer capture.deinit();
    try run_test(arguments, &capture.writer);
    var writer: std.Io.Writer = .fixed(buffer);
    var lines = std.mem.splitScalar(u8, capture.written(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or std.mem.startsWith(u8, line, "startup ") or
            std.mem.startsWith(u8, line, "progress ") or
            std.mem.startsWith(u8, line, "phase ") or
            std.mem.startsWith(u8, line, "drain ") or
            std.mem.startsWith(u8, line, "preflight status=started ")) continue;
        try writer.print("{s}\n", .{line});
    }
    return writer.buffered();
}

fn run_test(arguments: []const []const u8, writer: *std.Io.Writer) !void {
    try run_with_test_peer(arguments, writer, null);
}

fn run_with_test_peer(
    arguments: []const []const u8,
    writer: *std.Io.Writer,
    peer: ?http.ReplyProvider,
) !void {
    var diagnostics: std.Io.Writer.Discarding = .init(&.{});
    try run_test_output(arguments, .{ .stdout = writer, .stderr = &diagnostics.writer }, peer);
}

fn run_fixture(
    io: std.Io,
    allocator: std.mem.Allocator,
    arguments: []const []const u8,
    writer: *std.Io.Writer,
    peer: ?http.ReplyProvider,
) !void {
    var diagnostics: std.Io.Writer.Discarding = .init(&.{});
    try cli.run_with_peer(io, allocator, arguments, .{
        .stdout = writer,
        .stderr = &diagnostics.writer,
    }, peer);
}

fn run_test_output(arguments: []const []const u8, streams: cli.Output, peer: ?http.ReplyProvider) !void {
    const has_mode = arguments.len > 0 and !std.mem.startsWith(u8, arguments[0], "--");
    if ((has_mode and !std.mem.eql(u8, arguments[0], "scripted")) or
        (arguments.len > 0 and std.mem.eql(u8, arguments[arguments.len - 1], "--help")))
        return cli.run_with_peer(testing.io, testing.allocator, arguments, streams, peer);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buffer[0..try tmp.dir.realPath(testing.io, &path_buffer)];
    const mode_count: usize = @intFromBool(has_mode);
    const with_output = try std.mem.concat(testing.allocator, []const u8, &.{
        arguments[0..mode_count], &.{ "--output-dir", path }, arguments[mode_count..],
    });
    defer testing.allocator.free(with_output);
    try cli.run_with_peer(testing.io, testing.allocator, with_output, streams, peer);
}

fn contains(result: []const u8, expected: []const u8) !void {
    if (std.mem.indexOf(u8, result, expected) != null) return;
    std.debug.print("Expected {s} in {s}\n", .{ expected, result });
    return error.TestExpectedSubstring;
}

fn confirmation_id(result: []const u8) ![]const u8 {
    const marker = "confirmation_id=";
    const index = std.mem.indexOf(u8, result, marker) orelse return error.MissingConfirmationID;
    const tail = result[index + marker.len ..];
    const id = tail[0 .. std.mem.indexOfScalar(u8, tail, '\n') orelse tail.len];
    try expect_scripted_uuid(id, "89abcdef");
    return id;
}

fn expect_scripted_uuid(id: []const u8, first_digits: []const u8) !void {
    _ = try operation.uuidFromString(id);
    try testing.expectEqual('8', id[14]);
    try testing.expect(std.mem.indexOfScalar(u8, "89ab", id[19]) != null);
    try testing.expect(std.mem.indexOfScalar(u8, first_digits, id[0]) != null);
}

test "drain collects an in-flight Reserve without starting Confirm" {
    var buffer: [1024]u8 = undefined;
    const args = reserve_and_confirm ++ .{
        "--entry-weights", "0,1",
        "--http-delay",    "100ms",
        "--phase",         "250ms,1,10,20,50,100",
    };
    const result = try output(&args, &buffer);
    try contains(result, "outcome=shutdown");
    try contains(result, "dispositions=success,success,success");
    try contains(result, "operations=3 posts=3 gets=0");
    try contains(result, "outcomes=1 confirmed=0");
}

test "a queued first POST is unsent even without a drain interval" {
    var buffer: [2048]u8 = undefined;
    for ([_][]const u8{ "0s", "10s" }) |duration| {
        const result = try output(&.{
            "--warmup-phase", "1ns,0,1,1,1,1", "--phase", "1s,1,0,1,1,1", "--drain", duration,
        }, &buffer);
        try contains(result, "operations=1 posts=0 gets=0");
        try contains(result, "reason=unsent unresolved=false");
        try contains(result, "dispositions=unsent");
        try contains(result, "outcomes=1");
    }
}

test "drain cancels a stalled GET and accepts an exact cutoff response once" {
    var buffer: [2048]u8 = undefined;
    const args = [_][]const u8{
        "--phase",            "500ms,1,1,1,1,1",
        "--http-delay",       "400ms",
        "--completion-delay", "1ns",
    };
    const stalled = try output(&(args ++ .{ "--drain", "1s" }), &buffer);
    try contains(stalled, "operations=1 posts=1 gets=1");
    try contains(stalled, "reason=shutdown unresolved=true");
    try contains(stalled, "dispositions=unresolved");
    try contains(stalled, "outcomes=1");
    const exact = try output(&(args ++ .{ "--drain", "1300ms" }), &buffer);
    try contains(exact, "outcome=shutdown");
    try contains(exact, "dispositions=success\n");
    try contains(exact, "operations=1 posts=1 gets=1");
    try contains(exact, "outcomes=1");
    const paused_args = args ++ .{ "--drain-get-rate", "0", "--drain-get-burst", "1" };
    const paused = try output(&paused_args, &buffer);
    try contains(paused, "operations=1 posts=1 gets=0");
    try contains(paused, "reason=observation_deadline unresolved=true");
}

test "a sleeping Visit stops at the active boundary and a final Confirm is counted once" {
    var buffer: [2048]u8 = undefined;
    const sleeping = try output(&.{
        "--phase",         "1s,1,10,20,50,100",
        "--entry-weights", "0,1",
        "--browse-delay",  "1s",
    }, &buffer);
    try contains(sleeping, "outcome=shutdown");
    try contains(sleeping, "operations=1 posts=1 gets=0");
    const exact = try output(&(reserve_and_confirm ++ .{
        "--model",         "open",
        "--phase",         "300ms,1,10,20,50,100",
        "--entry-weights", "0,1",
        "--http-delay",    "75ms",
        "--drain",         "0s",
    }), &buffer);
    try contains(exact, "outcome=confirmed");
    try contains(exact, "operations=4 posts=4 gets=0");
    try contains(exact, "outcomes=1 confirmed=1");
}

test "drain applies the GET burst to queued polls and respects the refill rate" {
    var buffer: [2048]u8 = undefined;
    const result = try output(&.{
        "--phase",            "1s,0,10,20,1,1",
        "--phase",            "1100ms,2,10,20,0,100",
        "--capacity",         "2",
        "--slots",            "2",
        "--completion-delay", "1ns",
        "--drain",            "500ms",
        "--drain-get-rate",   "1",
        "--drain-get-burst",  "1",
    }, &buffer);
    try contains(result, "posts=2 gets=1 outcomes=2");
    try contains(result, "dispositions=success");
    try contains(result, "dispositions=unresolved");
}

test "pending cap gives waiting Eventgoers FIFO turns while GETs complete" {
    var buffer: [4096]u8 = undefined;
    const args = [_][]const u8{
        "--capacity",         "3",                 "--slots",         "8",    "--max-pending", "1",
        "--phase",            "1s,3,50,20,50,100", "--entry-weights", "0,1",  "--http-delay",  "10ms",
        "--completion-delay", "1ns",               "--poll-interval", "10ms", "--max-steps",   "2",
        "--browse-delay",     "0ns",               "--idle-delay",    "1s",
    };
    const result = try output(&args, &buffer);
    try contains(result, "posts=6 gets=6 outcomes=3");
    try contains(result, "peak_pending=1 attempts=16 unresolved=0 stop_reason=profile_complete");

    // The second queued Visitor gets a turn before the first Visitor's next command.
    const limited = try output(&(args ++ .{ "--max-attempts", "8" }), &buffer);
    for ([_][]const u8{ "user_id=0 ", "user_id=1 ", "user_id=2 " }, 0..) |marker, id| {
        const start = std.mem.indexOf(u8, limited, marker) orelse return error.MissingVisitor;
        const tail = limited[start..];
        const line = tail[0 .. std.mem.indexOfScalar(u8, tail, '\n') orelse tail.len];
        const expected = if (id < 2) "operations=1 posts=1 gets=1" else "operations=0 posts=0 gets=0";
        try contains(line, expected);
    }
}

test "unresolved limit stops new POSTs but counts later unresolved dispositions" {
    var buffer: [4096]u8 = undefined;
    const result = try output(&.{
        "--capacity",      "3",              "--slots",            "8",              "--max-unresolved", "1",
        "--phase",         "5s,3,10,20,1,1", "--entry-weights",    "0,1",            "--max-gets",       "1",
        "--poll-interval", "2s",             "--completion-delay", "2s",             "--idle-delay",     "10ms",
        "--fault",         "throttle-get:3", "--fault",            "throttle-get:4", "--fault",          "throttle-get:5",
    }, &buffer);
    try contains(result, "posts=3 gets=3 outcomes=3");
    try contains(result, "attempts=10 unresolved=3 stop_reason=unresolved_limit");
}

test "pending wait preserves the Visit deadline without starting an Operation" {
    var buffer: [4096]u8 = undefined;
    const result = try output(&.{
        "--capacity",   "3",                    "--slots",         "8",    "--max-pending",      "1",
        "--phase",      "400ms,3,50,20,50,100", "--entry-weights", "0,1",  "--completion-delay", "1ns",
        "--http-delay", "100ms",                "--poll-interval", "10ms", "--visit-timeout",    "30ms",
    }, &buffer);
    try contains(result, "posts=1 gets=1 outcomes=3");
    try contains(result, "peak_pending=1 attempts=6 unresolved=0");
    try contains(result, "outcome=visit_timeout user_id=1 ");
    try contains(result, "outcome=visit_timeout user_id=2 ");
    try testing.expectEqual(2, std.mem.count(u8, result, "operations=0 posts=0 gets=0"));
}

test "attempt limit spans warm-up and drain and collects the final GET" {
    var buffer: [4096]u8 = undefined;
    const result = try output(&.{
        "--slots",         "8",                 "--max-attempts",     "6",
        "--warmup-phase",  "100ms,1,10,20,0,1", "--phase",            "200ms,1,10,20,0,1",
        "--entry-weights", "0,1",               "--completion-delay", "1ns",
        "--poll-interval", "20ms",              "--http-delay",       "10ms",
    }, &buffer);
    try contains(result, "warmup arrivals=1 missed=0 posts=1 gets=0");
    try contains(result, "active arrivals=0 missed=0 posts=0 gets=1 outcomes=1");
    try contains(result, "dispositions=success");
    try contains(result, "attempts=6 unresolved=0 stop_reason=attempt_limit");
}

test "attempt ceiling counts a throttled retry and cuts off a stalled POST" {
    var buffer: [4096]u8 = undefined;
    const retry = try output(&.{
        "--max-attempts", "4",   "--fault", "throttle-post:3", "--entry-weights", "0,1",
        "--browse-delay", "0ns",
    }, &buffer);
    try contains(retry, "operations=1 posts=2 gets=0");
    try contains(retry, "dispositions=success");
    try contains(retry, "peak_pending=1 attempts=4 unresolved=0 stop_reason=attempt_limit");

    const stalled = try output(&.{
        "--max-attempts", "3", "--http-delay", "2s", "--drain", "1s",
    }, &buffer);
    try contains(stalled, "operations=1 posts=1 gets=0");
    try contains(stalled, "dispositions=unresolved");
    try contains(stalled, "peak_pending=1 attempts=3 unresolved=1 stop_reason=attempt_limit");
}
