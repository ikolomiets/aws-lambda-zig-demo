const std = @import("std");
const http = @import("load_http");
const t = std.testing;
const io = t.io;
const second = std.time.ns_per_s;
const loopback: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };

fn collect(b: *http.Backend) !http.Completion {
    return try b.next(b.now() + 5 * second) orelse error.MissingCompletion;
}

fn cleanup(b: *http.Backend) void {
    b.close();
    while (b.next(b.now() + 5 * second) catch unreachable) |_| {}
    b.deinit();
}

fn wait(event: *std.Io.Event) !void {
    try event.waitTimeout(io, .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(3),
    } });
}

// Keep the first connection open until the client cancels it. Only accept
// one more connection, so the third exchange must reuse the second.
fn serve(listener: *std.Io.net.Server, started: *std.Io.Event) !void {
    const slow = try listener.accept(io);
    defer slow.close(io);
    var input: [4096]u8 = undefined;
    var slow_reader = slow.reader(io, &input);
    try t.expectEqualStrings("GET / HTTP/1.1\r", (try slow_reader.interface.takeDelimiter('\n')).?);
    // Stall mid-body, with the response buffer already lent to the reader.
    var partial: [128]u8 = undefined;
    var slow_writer = slow.writer(io, &partial);
    try slow_writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\na");
    try slow_writer.interface.flush();
    started.set(io);
    const fast = try listener.accept(io);
    defer fast.close(io);
    var output: [4096]u8 = undefined;
    var reader = fast.reader(io, &input);
    var writer = fast.writer(io, &output);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var post = try server.receiveHead();
    try t.expectEqual(.POST, post.head.method);
    try t.expectEqualStrings("/operations", post.head.target);
    var headers = post.iterateHeaders();
    var identity = false;
    var authorized = false;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            try t.expectEqualStrings("Bearer synthetic-test", header.value);
            authorized = true;
        }
        if (!std.ascii.eqlIgnoreCase(header.name, "accept-encoding")) continue;
        try t.expectEqualStrings("identity", header.value);
        identity = true;
    }
    try t.expect(identity);
    try t.expect(authorized);
    var body: [8]u8 = undefined;
    const content = try post.readerExpectContinue(&body);
    try t.expectEqualStrings("{}", try content.take(2));
    try post.respond("ok", .{
        .status = .found,
        .extra_headers = &.{
            .{ .name = "Location", .value = "/elsewhere" },
            .{ .name = "Retry-After", .value = "23" },
        },
    });
    const reused = try server.receiveHead();
    try t.expectEqual(.GET, reused.head.method);
    try t.expectEqualStrings("/", reused.head.target);
    try writer.interface.writeAll(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n1\r\n!\r\n0\r\n\r\n",
    );
    try writer.interface.flush();
    try std.Io.sleep(io, .fromSeconds(15), .awake);
}

test "overlap, bounded admission, redirect, reuse, oversize and close" {
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    const url = try std.fmt.allocPrint(t.allocator, "http://{f}/", .{listener.socket.address});
    defer t.allocator.free(url);
    var started: std.Io.Event = .unset;
    var peer = try io.concurrent(serve, .{ &listener, &started });
    defer peer.cancel(io) catch |err| if (err != error.Canceled) @panic(@errorName(err));
    var b = try http.Backend.network(t.allocator, 2, &t.io_instance);
    var slow: [2]u8 = undefined;
    var fast: [2]u8 = undefined;
    defer cleanup(&b);
    const deadline = b.now() + 12 * second;
    const get: http.Attempt = .{ .method = .GET, .url = url };
    const target = try std.fmt.allocPrint(t.allocator, "{s}operations", .{url});
    defer t.allocator.free(target);
    const post: http.Attempt = .{
        .method = .POST,
        .url = target,
        .body = "{}",
        .headers = &.{.{ .name = "Authorization", .value = "Bearer synthetic-test" }},
    };
    const first = (try b.trySubmit(.{ .attempt = get, .response = &slow }, deadline)).accepted;
    try wait(&started);
    try t.expect(try b.next(b.now() + std.time.ns_per_ms) == null);
    const second_id = (try b.trySubmit(.{ .attempt = post, .response = &fast }, deadline)).accepted;
    var spare: [2]u8 = undefined;
    try t.expect(try b.trySubmit(.{ .attempt = get, .response = &spare }, deadline) == .busy);
    const done = try collect(&b);
    try t.expectEqual(second_id, done.handle);
    try t.expectEqual(302, done.outcome.status);
    try t.expect(done.application_latency_ns().? <= done.finished - done.dispatched);
    try t.expectEqualStrings("23", done.retry_after().?);
    try t.expectEqualStrings("ok", fast[0..done.length]);
    const read: http.Request = .{ .attempt = get, .response = &fast };
    const third = (try b.trySubmit(read, deadline)).accepted;
    const large = try collect(&b);
    try t.expectEqual(third, large.handle);
    try t.expectEqual(error.ResponseTooLarge, large.outcome.failure);
    b.close();
    try t.expectError(error.Closed, b.trySubmit(read, deadline));
    const canceled = try collect(&b);
    try t.expectEqual(first, canceled.handle);
    try t.expectEqual(error.Canceled, canceled.outcome.failure);
    @memset(&slow, 1);
    try t.expect(try b.next(deadline) == null);
}

test "a hostname requires preparation before accepting an attempt" {
    var b = try http.Backend.network(t.allocator, 1, &t.io_instance);
    var response: [8]u8 = undefined;
    defer cleanup(&b);
    try t.expectError(error.OriginNotPrepared, b.trySubmit(.{
        .attempt = .{ .method = .GET, .url = "http://localhost:1/" },
        .response = &response,
    }, b.now() + second));
}

// Only the lookup and the first address are simulated. All successful
// connects and HTTP exchanges use the listener on 127.0.0.1.
const Hosts = struct {
    const net = std.Io.net;
    runtime: std.Io.Threaded,
    vtable: std.Io.VTable = undefined,
    lookups: std.atomic.Value(usize) = .init(0),
    connects: std.atomic.Value(usize) = .init(0),
    first: std.atomic.Value(usize) = .init(0),
    mode: enum { stall, rotate, local, refresh, offline } = .stall,
    refreshed: std.Io.Event = .unset,

    fn init(h: *Hosts) void {
        h.* = .{ .runtime = .init(t.allocator, .{ .async_limit = .nothing }) };
        h.vtable = h.runtime.io().vtable.*;
        h.vtable.netLookup = lookup;
        h.vtable.netConnectIp = connect;
    }

    fn from(userdata: ?*anyopaque) *Hosts {
        const runtime: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        return @fieldParentPtr("runtime", runtime);
    }

    fn lookup(
        userdata: ?*anyopaque,
        host: net.HostName,
        queue: *std.Io.Queue(net.HostName.LookupResult),
        options: net.HostName.LookupOptions,
    ) net.HostName.LookupError!void {
        const h = from(userdata);
        const runtime_io = h.runtime.io();
        if (!std.mem.eql(u8, host.bytes, "api.test")) {
            return runtime_io.vtable.netLookup(userdata, host, queue, options);
        }
        defer queue.close(runtime_io);
        const round = h.lookups.fetchAdd(1, .monotonic);
        if (h.mode == .refresh and round >= 2) {
            if (round >= 3) h.refreshed.set(runtime_io);
            return error.NameServerFailure;
        }
        const port = options.port;
        const results = [_]net.HostName.LookupResult{
            .{ .address = .{ .ip6 = .loopback(port) } },
            .{ .address = .{ .ip4 = .loopback(port) } },
            .{ .address = .{ .ip4 = .loopback(port) } },
        };
        const answers = switch (h.mode) {
            .local, .offline => results[1..],
            .refresh => if (round == 0) results[1..] else results[0..1],
            else => &results,
        };
        queue.putAll(runtime_io, answers) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => unreachable,
        };
    }

    fn connect(
        userdata: ?*anyopaque,
        address: *const net.IpAddress,
        options: net.IpAddress.ConnectOptions,
    ) net.IpAddress.ConnectError!net.Socket {
        const h = from(userdata);
        const runtime_io = h.runtime.io();
        if (h.mode == .offline) return error.ConnectionRefused;
        if (address.* == .ip6) {
            const count = h.first.fetchAdd(1, .monotonic);
            if (h.mode == .rotate or h.mode == .refresh) {
                if (count >= 2) return error.ConnectionRefused;
                const local: net.IpAddress = .{ .ip4 = .loopback(address.getPort()) };
                return runtime_io.vtable.netConnectIp(userdata, &local, options);
            }
            try runtime_io.sleep(.fromSeconds(3), .awake);
            return error.Timeout;
        }
        _ = h.connects.fetchAdd(1, .monotonic);
        return runtime_io.vtable.netConnectIp(userdata, address, options);
    }
};

test "prepare skips a stalled address and warms the original HTTP origin without async workers" {
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var text: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&text, "http://api.test:{d}/operations", .{port});
    var hosts: Hosts = undefined;
    hosts.init();
    defer hosts.runtime.deinit();
    var b = try http.Backend.network(t.allocator, 2, &hosts.runtime);
    b.live.?.client.io.vtable = &hosts.vtable;
    var response: [2]u8 = undefined;
    defer cleanup(&b);
    const start = b.now();
    try b.prepare(url, .{ .connect_timeout_ns = 300 * std.time.ns_per_ms, .warm_connections = 2 });
    try t.expect(b.now() - start < 2 * second);
    try t.expectEqual(1, hosts.first.load(.monotonic));
    try t.expectEqual(3, hosts.connects.load(.monotonic));
    try t.expectError(error.OriginMismatch, b.trySubmit(.{
        .attempt = .{ .method = .GET, .url = "http://api.test:1/" },
        .response = &response,
    }, b.now() + second));
    const probe = try listener.accept(io);
    defer probe.close(io);
    const warm = try listener.accept(io);
    defer warm.close(io);
    const cases = [_]Case{.{
        .wire = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
        .expected = .{ .status = 200 },
    }};
    var peer = try io.concurrent(serve_sequence, .{ &listener, &cases, null });
    defer peer.cancel(io) catch {};
    const request: http.Request = .{
        .attempt = .{ .method = .GET, .url = url },
        .response = &response,
    };
    try t.expectEqual(1, (try b.trySubmit(request, b.now() + second)).accepted);
    try t.expectEqualDeep(cases[0].expected, (try collect(&b)).outcome);
    try t.expectEqualStrings("ok", &response);
    try peer.await(io);
    try t.expectEqual(1, hosts.lookups.load(.monotonic));
    try t.expectEqual(3, hosts.connects.load(.monotonic));
}

test "new connections rotate, retry a refused address and keep it out of rotation" {
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var text: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&text, "http://api.test:{d}/operations", .{port});
    var hosts: Hosts = undefined;
    hosts.init();
    hosts.mode = .rotate;
    defer hosts.runtime.deinit();
    var b = try http.Backend.network(t.allocator, 1, &hosts.runtime);
    b.live.?.client.io.vtable = &hosts.vtable;
    var response: [2]u8 = undefined;
    defer cleanup(&b);
    try b.prepare(url, .{});
    for (0..2) |_| (try listener.accept(io)).close(io);
    var authority: [32]u8 = undefined;
    const cases = [_]Case{.{
        .wire = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n",
        .expected = .{ .status = 204 },
        .host = try std.fmt.bufPrint(&authority, "api.test:{d}", .{port}),
    }};
    for ([_]usize{ 2, 2, 3, 3, 3 }) |first_count| {
        var peer = try io.concurrent(serve_sequence, .{ &listener, &cases, null });
        defer peer.cancel(io) catch {};
        _ = try b.trySubmit(.{
            .attempt = .{ .method = .GET, .url = url },
            .response = &response,
        }, b.now() + second);
        const result = try collect(&b);
        try t.expectEqualDeep(cases[0].expected, result.outcome);
        try t.expect(result.application_latency_ns().? < result.finished - result.dispatched);
        try peer.await(io);
        try t.expectEqual(first_count, hosts.first.load(.monotonic));
    }
    try t.expectEqual(1, hosts.lookups.load(.monotonic));
}

test "background refresh installs a changed address and retains it through lookup failures" {
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    var text: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&text, "http://api.test:{d}/", .{
        listener.socket.address.getPort(),
    });
    var hosts: Hosts = undefined;
    hosts.init();
    hosts.mode = .refresh;
    defer hosts.runtime.deinit();
    var b = try http.Backend.network(t.allocator, 1, &hosts.runtime);
    b.live.?.client.io.vtable = &hosts.vtable;
    var response: [2]u8 = undefined;
    defer cleanup(&b);
    try b.prepare(url, .{ .refresh_ns = 20 * std.time.ns_per_ms });
    try wait(&hosts.refreshed);
    for (0..2) |_| (try listener.accept(io)).close(io);
    const cases = [_]Case{.{
        .wire = "HTTP/1.1 204 No Content\r\n\r\n",
        .expected = .{ .status = 204 },
    }};
    var peer = try io.concurrent(serve_sequence, .{ &listener, &cases, null });
    defer peer.cancel(io) catch {};
    _ = try b.trySubmit(.{
        .attempt = .{ .method = .GET, .url = url },
        .response = &response,
    }, b.now() + second);
    try t.expectEqualDeep(cases[0].expected, (try collect(&b)).outcome);
    try peer.await(io);
    try t.expectEqual(2, hosts.first.load(.monotonic));
}

test "a failed preparation leaves the backend idle for a retry" {
    var hosts: Hosts = undefined;
    hosts.init();
    hosts.mode = .offline;
    defer hosts.runtime.deinit();
    var b = try http.Backend.network(t.allocator, 1, &hosts.runtime);
    b.live.?.client.io.vtable = &hosts.vtable;
    defer cleanup(&b);
    const url = "http://api.test/";
    try t.expectError(error.WarmPoolTooLarge, b.prepare(url, .{ .warm_connections = 2 }));
    try t.expectError(error.InvalidConnectTimeout, b.prepare(url, .{ .connect_timeout_ns = 0 }));
    try t.expectEqual(0, hosts.lookups.load(.monotonic));
    try t.expectError(error.NoReachableAddress, b.prepare(url, .{}));
    try t.expect(try b.next(b.now()) == null);
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    hosts.mode = .local;
    var text: [64]u8 = undefined;
    const retry = try std.fmt.bufPrint(&text, "http://api.test:{d}/", .{
        listener.socket.address.getPort(),
    });
    try b.prepare(retry, .{ .refresh_ns = 0 });
    try t.expectError(error.BackendBusy, b.prepare(retry, .{}));
    b.close();
    try t.expectError(error.Closed, b.prepare(retry, .{}));
}

test "deadline joins a stalled reader before readmission" {
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    const url = try std.fmt.allocPrint(t.allocator, "http://{f}/", .{listener.socket.address});
    defer t.allocator.free(url);
    var b = try http.Backend.network(t.allocator, 1, &t.io_instance);
    var buf: [2]u8 = undefined;
    defer cleanup(&b);
    const req: http.Request = .{ .attempt = .{ .method = .GET, .url = url }, .response = &buf };
    const deadline = b.now() + second;
    _ = try b.trySubmit(req, deadline);
    var started: std.Io.Event = .unset;
    var peer = try io.concurrent(serve, .{ &listener, &started });
    defer peer.cancel(io) catch {};
    try wait(&started);
    const expired = try collect(&b);
    try t.expectEqual(error.Timeout, expired.outcome.failure);
    try t.expect(expired.finished >= deadline);
    @memset(&buf, 1);
    try t.expectEqual(2, (try b.trySubmit(req, deadline)).accepted);
    try t.expectEqual(2, (try collect(&b)).handle);
}

const Case = struct {
    wire: []const u8,
    expected: http.Outcome,
    body: []const u8 = "",
    retry_after: ?[]const u8 = null,
    host: ?[]const u8 = null,
};

const Gate = struct {
    received: std.Io.Event = .unset,
    respond: std.Io.Event = .unset,
};

// Keep one connection for the entire sequence. Raw writes let the fixture
// omit a body or close the stream before the advertised length.
fn serve_sequence(listener: *std.Io.net.Server, cases: []const Case, gate: ?*Gate) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var input: [4096]u8 = undefined;
    var output: [1024]u8 = undefined;
    var reader = stream.reader(io, &input);
    var writer = stream.writer(io, &output);
    for (cases) |case| {
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        const request = try server.receiveHead();
        try t.expectEqual(.GET, request.head.method);
        if (case.host) |host| {
            try t.expectEqualStrings("/operations", request.head.target);
            var headers = request.iterateHeaders();
            while (headers.next()) |header| {
                if (!std.ascii.eqlIgnoreCase(header.name, "host")) continue;
                try t.expectEqualStrings(host, header.value);
                break;
            } else return error.MissingHost;
        }
        if (gate) |g| {
            g.received.set(io);
            try wait(&g.respond);
        }
        try writer.interface.writeAll(case.wire);
        try writer.interface.flush();
    }
}

fn check_sequence(cases: []const Case) !void {
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    const url = try std.fmt.allocPrint(t.allocator, "http://{f}/", .{listener.socket.address});
    defer t.allocator.free(url);
    var peer = try io.concurrent(serve_sequence, .{ &listener, cases, null });
    defer peer.cancel(io) catch {};
    var b = try http.Backend.network(t.allocator, 1, &t.io_instance);
    var buf: [2]u8 = undefined;
    defer cleanup(&b);
    for (cases) |case| {
        const id = (try b.trySubmit(.{
            .attempt = .{ .method = .GET, .url = url },
            .response = &buf,
        }, b.now() + 3 * second)).accepted;
        const result = try collect(&b);
        try t.expectEqual(id, result.handle);
        try t.expectEqualDeep(case.expected, result.outcome);
        try t.expectEqualStrings(case.body, buf[0..result.length]);
        try t.expectEqualDeep(case.retry_after, result.retry_after());
    }
    try peer.await(io);
}

test "premature EOF fails a fixed-length response" {
    try check_sequence(&.{.{
        .wire = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\na",
        .expected = .{ .failure = error.TruncatedResponse },
    }});
}

test "informational responses lead to the final response and preserve connection reuse" {
    try check_sequence(&.{
        .{
            .wire = "HTTP/1.1 103 Early Hints\r\nRetry-After: 99\r\n\r\n" ++
                "HTTP/1.1 100 Continue\r\n\r\n" ++
                "HTTP/1.1 103 Early Hints\r\n\r\n" ++
                "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
            .expected = .{ .status = 200 },
            .body = "ok",
        },
        .{
            .wire = "HTTP/1.1 503 Service Unavailable\r\nRetry-After: 11\r\nContent-Length: 0\r\n\r\n",
            .expected = .{ .status = 503 },
            .retry_after = "11",
        },
    });
}

test "informational response switching protocols fails the exchange" {
    try check_sequence(&.{.{
        .wire = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n",
        .expected = .{ .failure = error.HttpProtocolUpgradeUnsupported },
    }});
}

test "204 and 304 finish at the headers and preserve the connection" {
    try check_sequence(&.{
        .{
            .wire = "HTTP/1.1 204 No Content\r\n\r\n",
            .expected = .{ .status = 204 },
        },
        .{
            .wire = "HTTP/1.1 304 Not Modified\r\nContent-Length: 1000\r\n\r\n",
            .expected = .{ .status = 304 },
        },
        .{
            .wire = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
            .expected = .{ .status = 200 },
            .body = "ok",
        },
    });
}

test "an unexpected content coding cannot reach the JSON parser" {
    try check_sequence(&.{.{
        .wire = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 2\r\n\r\n\x1f\x8b",
        .expected = .{ .failure = error.HttpContentEncodingUnsupported },
    }});
}

test "close during connection release preserves receipt time and waits for the worker" {
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    const url = try std.fmt.allocPrint(t.allocator, "http://{f}/", .{listener.socket.address});
    defer t.allocator.free(url);
    const cases = [_]Case{.{
        .wire = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
        .expected = .{ .status = 200 },
    }};
    var gate: Gate = .{};
    var peer = try io.concurrent(serve_sequence, .{ &listener, &cases, &gate });
    defer peer.cancel(io) catch {};
    var b = try http.Backend.network(t.allocator, 1, &t.io_instance);
    var buf: [2]u8 = undefined;
    defer cleanup(&b);
    _ = try b.trySubmit(.{
        .attempt = .{ .method = .GET, .url = url },
        .response = &buf,
    }, b.now() + 5 * second);
    try wait(&gate.received);
    {
        // Delay Request.deinit without delaying the actual response.
        const pool = &b.live.?.client.connection_pool;
        try pool.mutex.lock(io);
        defer pool.mutex.unlock(io);
        gate.respond.set(io);
        try wait(&b.slots[0].stop);
        b.close();
        try t.expect(try b.next(b.now()) == null);
    }
    const done = try collect(&b);
    try t.expect(done.finished < b.closed.?);
    try t.expectEqualDeep(cases[0].expected, done.outcome);
    try t.expectEqualStrings("ok", buf[0..done.length]);
    try peer.await(io);
}

test "a POST whose budget expires during connect sends no HTTP bytes" {
    // Simulate suspension during TCP connection by advancing only the boot clock.
    // The worker must enforce the deadline independently of the supervisor timer.
    const SlowConnect = struct {
        var connected: std.Io.Event = .unset;

        fn connect(
            userdata: ?*anyopaque,
            address: *const std.Io.net.IpAddress,
            options: std.Io.net.IpAddress.ConnectOptions,
        ) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
            const socket = try io.vtable.netConnectIp(userdata, address, options);
            connected.set(io);
            return socket;
        }

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            var time = io.vtable.now(userdata, clock);
            if (clock == .boot and connected.isSet()) time.nanoseconds += 10 * second;
            return time;
        }
    };
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    const url = try std.fmt.allocPrint(t.allocator, "http://{f}/", .{listener.socket.address});
    defer t.allocator.free(url);
    {
        var vtable = io.vtable.*;
        vtable.netConnectIp = SlowConnect.connect;
        vtable.now = SlowConnect.now;
        var b = try http.Backend.network(t.allocator, 1, &t.io_instance);
        b.live.?.client.io.vtable = &vtable;
        var buf: [2]u8 = undefined;
        defer cleanup(&b);
        _ = try b.trySubmit(.{
            .attempt = .{ .method = .POST, .url = url, .body = "{}" },
            .response = &buf,
        }, b.now() + 3 * second);
        const done = try collect(&b);
        try t.expectEqual(error.Timeout, done.outcome.failure);
        try t.expectEqual(null, done.application_latency_ns());
    }
    try t.expect(SlowConnect.connected.isSet());
    const stream = try listener.accept(io);
    defer stream.close(io);
    var input: [128]u8 = undefined;
    var reader = stream.reader(io, &input);
    var first: [1]u8 = undefined;
    try t.expectEqual(0, try reader.interface.readSliceShort(&first));
}

test "prepared HTTPS verifies the original hostname and uses the current certificate time" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var generate = try std.process.spawn(io, .{
        .cwd = .{ .dir = tmp.dir },
        .argv = &.{
            "openssl", "req",          "-x509",   "-newkey",                     "rsa:2048", "-nodes",
            "-keyout", "key.pem",      "-out",    "cert.pem",                    "-days",    "1",
            "-subj",   "/CN=api.test", "-addext", "subjectAltName=DNS:api.test",
        },
        .stderr = .ignore,
    });
    try t.expectEqualDeep(std.process.Child.Term{ .exited = 0 }, try generate.wait(io));
    var server = try std.process.spawn(io, .{
        .cwd = .{ .dir = tmp.dir },
        .argv = &.{
            "openssl", "s_server", "-accept", "127.0.0.1:0", "-www",
            "-cert",   "cert.pem", "-key",    "key.pem",     "-ign_eof",
        },
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer server.kill(io);
    var lines: [1024]u8 = undefined;
    var output = server.stdout.?.readerStreaming(io, &lines);
    const prefix = "ACCEPT 127.0.0.1:";
    const port = for (0..8) |_| {
        const line = try output.interface.takeDelimiter('\n') orelse return error.ServerExited;
        if (std.mem.startsWith(u8, line, prefix)) {
            break try std.fmt.parseInt(u16, line[prefix.len..], 10);
        }
    } else return error.NoPort;
    const url = try std.fmt.allocPrint(t.allocator, "https://api.test:{d}/", .{port});
    defer t.allocator.free(url);
    var hosts: Hosts = undefined;
    hosts.init();
    hosts.mode = .local;
    defer hosts.runtime.deinit();
    for ([_]bool{ false, true }) |trust| {
        var b = try http.Backend.network(t.allocator, 2, &hosts.runtime);
        var buffers: [2][32768]u8 = undefined;
        defer cleanup(&b);
        const client = &b.live.?.client;
        client.io.vtable = &hosts.vtable;
        try t.expect(client.now != null);
        if (trust) try client.ca_bundle.addCertsFromFilePath(
            t.allocator,
            io,
            client.now.?,
            tmp.dir,
            "cert.pem",
        );
        // Model a backend initialized before this certificate became valid.
        client.now.?.nanoseconds -= 24 * std.time.ns_per_hour;
        if (trust) {
            try b.prepare(url, .{ .warm_connections = 1 });
        } else {
            try t.expectError(error.TlsInitializationFailed, b.prepare(url, .{
                .warm_connections = 1,
            }));
            try b.prepare(url, .{});
        }
        for (&buffers) |*buf| {
            const admission = try b.trySubmit(.{
                .attempt = .{ .method = .GET, .url = url },
                .response = buf,
            }, b.now() + 4 * second);
            try t.expect(admission == .accepted);
        }
        for (0..buffers.len) |_| {
            const done = try collect(&b);
            if (trust) {
                try t.expectEqual(200, done.outcome.status);
                try t.expect(done.length > 0);
            } else {
                try t.expectEqual(error.TlsInitializationFailed, done.outcome.failure);
            }
        }
    }
}

test "route tokens refill from backend dispatch after delayed acceptance" {
    const DelayedAcceptance = struct {
        threadlocal var clock_reads_until_delay: u8 = 0;

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock == .boot and clock_reads_until_delay > 0) {
                clock_reads_until_delay -= 1;
                if (clock_reads_until_delay == 0) {
                    io.sleep(.fromSeconds(1), .awake) catch unreachable;
                }
            }
            return io.vtable.now(userdata, clock);
        }

        fn connect(
            _: ?*anyopaque,
            _: *const std.Io.net.IpAddress,
            _: std.Io.net.IpAddress.ConnectOptions,
        ) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
            return error.ConnectionRefused;
        }
    };
    var vtable = io.vtable.*;
    vtable.now = DelayedAcceptance.now;
    vtable.netConnectIp = DelayedAcceptance.connect;
    var b = try http.Backend.network(t.allocator, 2, &t.io_instance);
    b.live.?.client.io.vtable = &vtable;
    defer cleanup(&b);
    var s = try http.Scheduler.init(t.allocator, &b, &.{
        .capacity = 2,
        .response_bytes = 0,
        .model = .closed,
        .phases = &.{.{
            .duration_ns = 4 * second,
            .demand = .{ .start = 2 },
            .routes = &.{.{ .rate = .{ .start = 1 }, .burst = 1 }},
        }},
    });
    defer s.deinit();
    var driver = struct {
        dispatched: [2]?http.Time = @splat(null),

        pub fn step(self: *@This(), event: *const http.Scheduler.Event) !http.Scheduler.Action {
            switch (event.kind) {
                .arrival => {
                    // The scheduler samples eligibility first. Delay the backend's clock read.
                    if (event.id == 1) DelayedAcceptance.clock_reads_until_delay = 2;
                    return .{ .request = .{
                        .route = 0,
                        .attempt = .{ .method = .GET, .url = "http://127.0.0.1/" },
                        .deadline = event.now + 4 * second,
                    } };
                },
                .completion => |done| {
                    try t.expectEqual(error.ConnectionRefused, done.result.outcome.failure);
                    self.dispatched[event.id] = done.result.dispatched;
                    return .stop;
                },
                else => return error.UnexpectedEvent,
            }
        }
    }{};
    try s.run(&driver);
    const first = driver.dispatched[0] orelse return error.MissingCompletion;
    const next = driver.dispatched[1] orelse return error.MissingCompletion;
    try t.expect(next - first >= second);
}

test "scheduler shutdown cancels a live reader before releasing its buffer" {
    var listener = try loopback.listen(io, .{ .mode = .stream });
    defer listener.deinit(io);
    const url = try std.fmt.allocPrint(t.allocator, "http://{f}/", .{listener.socket.address});
    defer t.allocator.free(url);
    var b = try http.Backend.network(t.allocator, 1, &t.io_instance);
    defer cleanup(&b);
    var started: std.Io.Event = .unset;
    var peer = try io.concurrent(serve, .{ &listener, &started });
    defer peer.cancel(io) catch {};
    var s = try http.Scheduler.init(t.allocator, &b, &.{
        .capacity = 1,
        .response_bytes = 2,
        .model = .closed,
        .phases = &.{.{
            .duration_ns = second,
            .demand = .{ .start = 1 },
            .routes = &.{.{ .rate = .{ .start = 1 }, .burst = 1 }},
        }},
    });
    defer s.deinit();
    var driver = struct {
        url: []const u8,
        canceled: bool = false,
        stopped: bool = false,

        pub fn step(self: *@This(), event: *const http.Scheduler.Event) !http.Scheduler.Action {
            switch (event.kind) {
                .arrival => return .{ .request = .{
                    .route = 0,
                    .attempt = .{ .method = .GET, .url = self.url },
                    .deadline = event.now + 5 * second,
                } },
                .completion => |done| {
                    try t.expectEqual(error.Canceled, done.result.outcome.failure);
                    try t.expectEqual(0, done.body.len);
                    self.canceled = true;
                },
                .shutdown => {
                    try t.expect(self.canceled);
                    self.stopped = true;
                },
                else => return error.UnexpectedEvent,
            }
            return .stop;
        }
    }{ .url = url };
    try s.run(&driver);
    try t.expect(started.isSet());
    try t.expect(driver.stopped);
    try t.expectEqual(1, s.routes[0].stats.completed);
}
