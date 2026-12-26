//! One prepared HTTP origin. Only TCP destinations vary. The URL, pool key
//! and TLS peer identity always use the original hostname.
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Client = std.http.Client;
const Host = Io.net.HostName;
const Address = Io.net.IpAddress;
const Origin = @This();

/// Live attempt deadlines include time spent suspended.
pub const deadline_clock: Io.Clock = .boot;

pub const Options = struct {
    connect_timeout_ns: u64 = 2 * std.time.ns_per_s,
    warm_connections: usize = 0,
    refresh_ns: u64 = 60 * std.time.ns_per_s,
};

const limit = 16;
const Destinations = struct {
    addresses: [limit]Address = undefined,
    retry_at: [limit]i96 = @splat(0),
    count: usize = 0,
    next: usize = 0,

    fn append(d: *Destinations, address: *const Address) void {
        if (d.count == limit) return;
        // Numeric dials below carry no interface scope.
        if (address.* == .ip6 and !address.ip6.interface.isNone()) return;
        for (d.addresses[0..d.count]) |*existing| {
            if (existing.eql(address)) return;
        }
        d.addresses[d.count] = address.*;
        d.count += 1;
    }
};

name: [Host.max_len]u8 = undefined,
len: u8 = 0,
protocol: Client.Protocol = undefined,
port: u16 = undefined,
options: Options = .{},
mutex: Io.Mutex = .init,
destinations: Destinations = .{},
handshakes: Io.RwLock = .init,

pub fn prepared(o: *const Origin) bool {
    return o.len != 0;
}

fn host(o: *const Origin) Host {
    return .{ .bytes = o.name[0..o.len] };
}

fn protocol_of(uri: *const std.Uri) !Client.Protocol {
    if (std.mem.eql(u8, uri.scheme, "https")) return .tls;
    if (std.mem.eql(u8, uri.scheme, "http")) return .plain;
    return error.UnsupportedUriScheme;
}

fn port_of(uri: *const std.Uri, protocol: Client.Protocol) u16 {
    return uri.port orelse if (protocol == .tls) @as(u16, 443) else 80;
}

pub fn check(o: *const Origin, url: []const u8) !void {
    const uri = try std.Uri.parse(url);
    const protocol = try protocol_of(&uri);
    var buffer: [Host.max_len]u8 = undefined;
    const name = try Host.fromUri(uri, &buffer);
    if (!o.prepared()) {
        _ = Address.parseIp4(name.bytes, 0) catch return error.OriginNotPrepared;
        return;
    }
    if (protocol != o.protocol or port_of(&uri, protocol) != o.port or
        !o.host().eql(name)) return error.OriginMismatch;
}

pub fn init(url: []const u8, options: Options) !Origin {
    if (options.connect_timeout_ns == 0) return error.InvalidConnectTimeout;
    const uri = try std.Uri.parse(url);
    const protocol = try protocol_of(&uri);
    var buffer: [Host.max_len]u8 = undefined;
    const name = try Host.fromUri(uri, &buffer);
    var origin: Origin = .{
        .len = @intCast(name.bytes.len),
        .protocol = protocol,
        .port = port_of(&uri, protocol),
        .options = options,
    };
    @memcpy(origin.name[0..origin.len], name.bytes);
    return origin;
}

pub fn prepare(o: *Origin, client: *Client, tasks: *Io.Group) !void {
    if (o.options.warm_connections > client.connection_pool.free_size) {
        return error.WarmPoolTooLarge;
    }
    try o.discover(client);
    if (o.options.refresh_ns != 0) {
        try tasks.concurrent(client.io, refresh, .{ o, client });
    }
    errdefer tasks.cancel(client.io);
    try o.warm(client);
}

fn refresh(o: *Origin, client: *Client) Io.Cancelable!void {
    assert(o.options.refresh_ns > 0);
    while (true) {
        try client.io.sleep(.fromNanoseconds(o.options.refresh_ns), .awake);
        // Only replace the cache after a complete lookup and a successful probe.
        o.discover(client) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
    }
}

fn discover(o: *Origin, client: *Client) !void {
    const io = client.io;
    var buffer: [limit]Host.LookupResult = undefined;
    var queue: Io.Queue(Host.LookupResult) = .init(&buffer);
    // Drain concurrently even when the platform returns more than the cache holds.
    var lookup = try io.concurrent(Host.lookup, .{ o.host(), io, &queue, .{ .port = o.port } });
    defer lookup.cancel(io) catch {};
    var candidates: Destinations = .{};
    while (queue.getOne(io)) |result| {
        if (result == .address) candidates.append(&result.address);
    } else |err| switch (err) {
        error.Closed => {},
        error.Canceled => return err,
    }
    try lookup.await(io);
    var reachable: Destinations = .{};
    for (candidates.addresses[0..candidates.count]) |*address| {
        _ = o.timed_connect(client, address) catch |err| switch (err) {
            error.Canceled, error.ConcurrencyUnavailable, error.OutOfMemory => return err,
            else => continue,
        };
        reachable.append(address);
    }
    if (reachable.count == 0) return error.NoReachableAddress;
    try o.mutex.lock(io);
    defer o.mutex.unlock(io);
    o.destinations = reachable;
}

fn warm(o: *Origin, client: *Client) !void {
    if (o.options.warm_connections == 0) return;
    // Hold all leases until the last dial so the pool cannot return one twice.
    const leases = try client.allocator.alloc(*Client.Connection, o.options.warm_connections);
    defer client.allocator.free(leases);
    var count: usize = 0;
    defer for (leases[0..count]) |connection| {
        connection.closing = count != leases.len;
        client.connection_pool.release(connection, client.io);
    };
    for (leases) |*lease| {
        lease.* = (try o.timed_connect(client, null)).?;
        count += 1;
    }
}

// The bundled POSIX connect does not implement a socket timeout. Cancel and
// join each setup task, including any late successful connection.
fn timed_connect(o: *Origin, client: *Client, probe: ?*const Address) !?*Client.Connection {
    const io = client.io;
    var done: Io.Event = .unset;
    var task = try io.concurrent(setup, .{ o, client, probe, &done });
    done.waitTimeout(io, .{ .duration = .{
        .clock = deadline_clock,
        .raw = .fromNanoseconds(o.options.connect_timeout_ns),
    } }) catch |err| {
        if (task.cancel(io) catch null) |connection| {
            connection.closing = true;
            client.connection_pool.release(connection, io);
        }
        return err;
    };
    return task.await(io);
}

fn setup(
    o: *Origin,
    client: *Client,
    probe: ?*const Address,
    done: *Io.Event,
) !?*Client.Connection {
    defer done.set(client.io);
    if (probe) |address| {
        const stream = try address.connect(client.io, .{ .mode = .stream });
        stream.close(client.io);
        return null;
    }
    return try o.acquire_prepared(client, std.math.maxInt(i96));
}

// Copy a bounded rotation under the lock. No DNS, TCP, TLS or pool operations
// hold this mutex, and each acquisition tries each eligible IP at most once.
fn select(o: *Origin, io: Io, choices: *[limit]Address) ![]const Address {
    try o.mutex.lock(io);
    defer o.mutex.unlock(io);
    const d = &o.destinations;
    assert(d.next < d.count);
    const start = d.next;
    const now = Io.Clock.awake.now(io).nanoseconds;
    var len: usize = 0;
    for (0..d.count) |offset| {
        const index = (start + offset) % d.count;
        if (now < d.retry_at[index]) continue;
        if (len == 0) d.next = (index + 1) % d.count;
        choices[len] = d.addresses[index];
        len += 1;
    }
    return choices[0..len];
}

fn quarantine(o: *Origin, io: Io, address: *const Address) void {
    o.mutex.lockUncancelable(io);
    defer o.mutex.unlock(io);
    const d = &o.destinations;
    for (d.addresses[0..d.count], 0..) |*candidate, index| {
        if (address.eql(candidate)) {
            d.retry_at[index] = Io.Clock.awake.now(io).nanoseconds +| 5 * std.time.ns_per_s;
            return;
        }
    }
}

pub fn acquire(
    o: *Origin,
    client: *Client,
    uri: *const std.Uri,
    deadline: i96,
) !*Client.Connection {
    if (o.prepared()) return o.acquire_prepared(client, deadline);
    // Admission already verified this is a literal IPv4 address.
    var buffer: [Host.max_len]u8 = undefined;
    const name = try Host.fromUri(uri.*, &buffer);
    const protocol = try protocol_of(uri);
    return o.connect(client, .{
        .host = name,
        .port = port_of(uri, protocol),
        .protocol = protocol,
    });
}

fn acquire_prepared(o: *Origin, client: *Client, deadline: i96) !*Client.Connection {
    const io = client.io;
    assert(o.prepared());
    if (try client.connection_pool.findConnection(io, .{
        .host = o.host(),
        .port = o.port,
        .protocol = o.protocol,
    })) |connection| return connection;

    var choices: [limit]Address = undefined;
    var failure: anyerror = error.NoReachableAddress;
    for (try o.select(io, &choices)) |*address| {
        try io.checkCancel();
        if (deadline_clock.now(io).nanoseconds >= deadline) return error.Timeout;
        return o.dial(client, address) catch |err| switch (err) {
            error.ConnectionRefused,
            error.ConnectionResetByPeer,
            error.HostUnreachable,
            error.NetworkUnreachable,
            error.AddressUnavailable,
            error.Timeout,
            => {
                o.quarantine(io, address);
                failure = err;
                continue;
            },
            error.Canceled => {
                if (deadline_clock.now(io).nanoseconds >= deadline) o.quarantine(io, address);
                return err;
            },
            else => return err,
        };
    }
    return failure;
}

// Zig reads client.now in both Client.request (under ca_bundle_lock) and
// Connection.Tls.create (without that lock). Readers may dial in parallel
// within the same certificate-validation second.
fn begin_tls(o: *Origin, client: *Client) !void {
    const io = client.io;
    try o.handshakes.lockShared(io);
    if (client.now.?.toSeconds() == Io.Clock.real.now(io).toSeconds()) return;
    o.handshakes.unlockShared(io);
    {
        try o.handshakes.lock(io);
        defer o.handshakes.unlock(io);
        try client.ca_bundle_lock.lock(io);
        defer client.ca_bundle_lock.unlock(io);
        client.now = Io.Clock.real.now(io);
    }
    try o.handshakes.lockShared(io);
}

fn connect(o: *Origin, client: *Client, options: Client.ConnectTcpOptions) !*Client.Connection {
    if (options.protocol == .tls) try o.begin_tls(client);
    defer if (options.protocol == .tls) o.handshakes.unlockShared(client.io);
    return client.connectTcpOptions(options);
}

fn dial(o: *Origin, client: *Client, address: *const Address) !*Client.Connection {
    // Only a numeric address reaches HostName.connect, so even its inline
    // fallback never waits on one address before scheduling another.
    var buffer: [64]u8 = undefined;
    const numeric = switch (address.*) {
        .ip4 => |ip| try std.fmt.bufPrint(&buffer, "{d}.{d}.{d}.{d}", .{
            ip.bytes[0], ip.bytes[1], ip.bytes[2], ip.bytes[3],
        }),
        .ip6 => |ip| try std.fmt.bufPrint(&buffer, "{f}", .{
            Io.net.Ip6Address.Unresolved{ .bytes = ip.bytes, .interface_name = null },
        }),
    };
    return o.connect(client, .{
        .host = .{ .bytes = numeric },
        .proxied_host = o.host(),
        .protocol = o.protocol,
        .port = o.port,
    });
}
