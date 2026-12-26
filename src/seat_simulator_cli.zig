//! Host terminal entry point for offline Seat Reservation visits.
const std = @import("std");
const builtin = @import("builtin");
const http = @import("load_http");
const PendingOperation = @import("load_operation").PendingOperation;
const operation = @import("operation");
const paseto = @import("paseto");
const seat = @import("seat_reservation");
const simulator = @import("seat_simulator");
const OperationIdSource = simulator.OperationIdSource;
const Preferences = simulator.Preferences;
const Preflight = simulator.Preflight;
const Visit = simulator.Visit;
const VisitPolicy = simulator.VisitPolicy;
const VirtualOperations = simulator.VirtualOperations;
const Fault = VirtualOperations.Fault;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Scheduler = http.Scheduler;
const Model = @FieldType(Scheduler.Config, "model");
const assert = std.debug.assert;
const ns_per_s = std.time.ns_per_s;
const progress_interval_ns_min = 100 * std.time.ns_per_ms;
const default_event_id = 1;
const default_classes = [_]seat.EventClass{.{
    .tag = seat.Tag.init("general") catch unreachable,
    .total = 100,
    .tb_account_id = 3,
}};
const tenant = "seat-simulator";
const credential_ref = "scripted-owner";
const submission_url = "https://seat-simulator.example.test/operations";
const event_argument_count_max = 2 + 4 * seat.class_count_max + 3 + 4 + 3;
const argument_count_max = 1 + 2 * std.enums.values(Option).len +
    seat.events_count_max * event_argument_count_max + 2 * VirtualOperations.fault_count_max +
    3 * (Preferences.class_count_max + Preferences.party_count_max) + 2 * phase_count_max;
const phase_count_max = 128;
const capacity_max = 10_000;
const slots_max = 1024;
const help_option = "--help";
const literal_value_prefix = "--literal=";
const default_phase: PhaseSpec = .{
    .duration_ns = 60 * ns_per_s,
    .demand = .{ .start = 1 },
    .routes = .{
        .{ .rate = .{ .start = 10 }, .burst = 20 },
        .{ .rate = .{ .start = 50 }, .burst = 100 },
    },
};
const usage =
    \\Usage
    \\  seat-simulator [scripted] [options]
    \\  seat-simulator live --api-url HTTPS_ORIGIN --event-id UUID [options]
    \\  seat-simulator [scripted|live] --help
    \\
    \\Simulate Seat Reservation Visits against virtual inventory or an HTTPS test origin.
    \\  --plan                       Validate and print configured assumptions without requests.
    \\  --output-dir PATH            Run-file parent (default current working directory).
    \\  Use --literal=VALUE in a value slot to pass a literal such as --plan.
    \\  --progress-interval DURATION Report progress every 1s by default (minimum 100ms).
    \\  --seed N                     Eventgoer seed (default 1)
    \\  --user-id-offset N           Synthetic user ID (default 0)
    \\
    \\Live options
    \\  --api-url HTTPS_ORIGIN       Operations API origin, with optional port and trailing slash.
    \\  --connect-timeout DURATION   Positive connection timeout (default 2s).
    \\  --warm-connections N         Connections to warm, up to --slots (default 0).
    \\  --dns-refresh DURATION       DNS refresh interval (default 60s, 0s disables).
    \\  Provide one unscoped owner token via PASETO_TOKEN and at least one --event-id.
    \\  Live plans inspect unverified claims. The Operations API authenticates requests.
    \\  Live execution can consume real test inventory.
    \\
    \\Scripted timing options
    \\  --start-unix N               Virtual start in UTC Unix seconds (default 1700000000)
    \\  --http-delay DURATION        Delay each HTTP reply (default 0ns)
    \\  --completion-delay DURATION  Delay each terminal Operation Result (default 0ns)
    \\
    \\Workload profile
    \\  --model closed|open          Closed population or open starts per second (default closed).
    \\  --capacity N                Participant records (default 1, maximum 10000).
    \\  --slots N                   Concurrent HTTP attempts (default 1, maximum 1024).
    \\  --max-pending N             Positive pending Operation cap (default capacity).
    \\  --max-unresolved N          Enter drain after N unresolved Operations (default 10).
    \\  --max-attempts N            Positive HTTP attempt ceiling for the run (default 1000).
    \\  --warmup-phase SPEC         Run before all active phases (repeatable).
    \\  --phase SPEC                Run an active phase (repeatable).
    \\  SPEC is DURATION,DEMAND,POST_RATE,POST_BURST,GET_RATE,GET_BURST.
    \\  Demand and rates accept whole numbers or START..END ramps. Zero rates pause dispatch.
    \\  Default active phase: 60s,1,10,20,50,100. At most 128 phases including warm-up.
    \\  --drain DURATION            Observe pending Operations for up to 60s by default (0s skips).
    \\  --drain-get-rate N          GETs per second during drain (default 50, 0 pauses).
    \\  --drain-get-burst N         Positive GET burst during drain (default 100).
    \\  Ctrl-C starts GET-only drain. A second Ctrl-C cancels outstanding attempts.
    \\
    \\  --event-id UUID              Allow a Seat Event (repeatable in both modes).
    \\
    \\Repeatable scripted fixture options
    \\  --inventory UUID TAG COUNT   Set one Seat Class and its capacity. Quote tags with spaces.
    \\  --hold-seconds UUID N        Set the hold duration in seconds once per Event.
    \\  --sale-window UUID START END Set the sale window in UTC Unix seconds once per Event.
    \\
    \\Eventgoer preferences
    \\  --entry-weights LIST,DIRECT  Set entry weights (default 40,60).
    \\  --event-weight UUID WEIGHT   Override an Event weight (repeatable, default 1 per Event).
    \\  --class-weight TAG WEIGHT    Set class weights (repeatable, quote the full tag).
    \\  --party-weight SIZE WEIGHT   Set party weights (repeatable, default size 1).
    \\  --max-class-switches N       Limit alternate class choices (default 1, maximum 30).
    \\
    \\Eventgoer decisions
    \\  --available-weights RESERVE,REFRESH,LEAVE  Default 65,20,15.
    \\  --reserved-weights CONFIRM,ABANDON,LATE    Default 75,15,10.
    \\  --max-refreshes N           Limit refreshes per visit (default 2).
    \\  --max-steps N               Limit Operations started per visit (default 16).
    \\  --visit-timeout DURATION    Limit time for new decisions per visit (default 120s).
    \\  --browse-delay DELAY        Before the first seat check (default 1s..5s).
    \\  --reserve-delay DELAY       After Check before a chosen Reserve (default 0ns).
    \\  --refresh-delay DELAY       Before a fresh seat check (default 1s..5s).
    \\  --confirm-delay DELAY       Before prompt confirmation (default 2s..15s).
    \\  --idle-delay DELAY          Between closed visits, with a positive minimum (default 1s).
    \\  --expiry-delay DELAY        Extra wait after the full hold duration (default 1s).
    \\
    \\Operation policy (per Operation)
    \\  --admission-timeout DURATION    Time to dispatch the first POST (default 10s).
    \\  --observation-timeout DURATION  Time from first POST dispatch (default 60s).
    \\  --attempt-timeout DURATION      Time for one HTTP attempt (default 5s).
    \\  --poll-interval DURATION        Time between healthy polls (default 1s).
    \\  --poll-jitter DURATION          Maximum extra healthy poll delay (default 0ns).
    \\  --backoff-initial DURATION      Initial retry backoff (default 2s).
    \\  --backoff-max DURATION          Maximum retry backoff interval (default 10s).
    \\  --max-posts N                   POST attempt budget (default 3).
    \\  --max-gets N                    GET attempt budget (default 60).
    \\  --reserve-recovery on|off       Allow one uncertain Reserve recovery POST (default on).
    \\  --recovery-grace DURATION       Earliest recovery after ambiguous dispatch (default 3s).
    \\
    \\Scripted faults (repeatable, one-based per selector kind)
    \\  --fault throttle-post:N     Return 429 on the Nth dispatched POST.
    \\  --fault throttle-get:N      Return 429 on the Nth dispatched GET.
    \\  --fault lose-reserve:N       Drop the reply after placing the Nth new Reserve hold.
    \\
    \\Reproduce a lost Reserve reply and its recovery POST with this command.
    \\  seat-simulator scripted --fault lose-reserve:1 --completion-delay 6s \
    \\    --entry-weights 0,1 --available-weights 1,0,0 --reserved-weights 1,0,0 \
    \\    --browse-delay 0ns --confirm-delay 0ns --idle-delay 60s
    \\
    \\Weights are unsigned integers. Zero excludes a choice.
    \\Class weights default to equal. With explicit weights, only specified tags are eligible.
    \\
    \\Use lowercase UUIDs and durations with ns, us, ms or s units.
    \\A delay accepts a fixed duration or an inclusive MIN..MAX range, with units on both ends.
    \\In scripted mode the default Event ID is 00000000-0000-0000-0000-000000000001.
    \\Each Event defaults to 100 general seats, a 30-second hold and the widest sale window.
    \\Inventory entries replace the default inventory for their Event.
    \\
;

const Mode = enum { scripted, live };

const LiveSettings = struct {
    authority: ?[]const u8 = null,
    transport: http.Backend.PrepareOptions = .{},
};

/// The simulator uses the subject as its expected Operation Tenant.
const UnverifiedOwnerHints = struct {
    claims: paseto.UnverifiedClaims,
    token: []const u8,

    fn read(allocator: Allocator, environ: std.process.Environ) !UnverifiedOwnerHints {
        const token = environ.getPosix("PASETO_TOKEN") orelse return error.MissingPasetoToken;
        if (token.len == 0) return error.MissingPasetoToken;
        const claims = try paseto.inspect_unverified_claims(allocator, token);
        if (claims.processor_grants == .non_null) return error.ProcessorGrantsNotAllowed;
        return .{ .claims = claims, .token = token };
    }
};

const Settings = struct {
    plan: bool = false,
    live: ?LiveSettings = null,
    output_dir: []const u8 = RunFiles.default_parent,
    progress_interval_ns: u64 = ns_per_s,
    seed: u64 = 1,
    user_id_offset: u64 = 0,
    start_unix: operation.UnixSeconds = 1_700_000_000,
    http_delay_ns: u64 = 0,
    completion_delay_ns: u64 = 0,
    model: Model = .closed,
    capacity: u32 = 1,
    slots: u32 = 1,
    pending_max: ?u32 = null,
    unresolved_max: u64 = 10,
    attempts_max: u64 = 1_000,
    warmup_phases: std.ArrayList(PhaseSpec) = .empty,
    active_phases: std.ArrayList(PhaseSpec) = .empty,
    drain_ns: u64 = 60 * ns_per_s,
    drain_routes: [2]Scheduler.Budget = .{
        .{ .rate = .{ .start = 0 }, .burst = 1 },
        default_phase.routes[1],
    },
    fixtures: std.ArrayList(Fixture) = .empty,
    party_weights: std.ArrayList(Preferences.PartyWeight) = .empty,
    faults: std.ArrayList(Fault) = .empty,
    preferences: Preferences = .{ .events = &.{} },
    visit_policy: VisitPolicy = .{},
    operation_policy: @FieldType(simulator.Visit.Options, "policy") = .{
        .routes = .{ .post = 0, .get = 1 },
        .admission_timeout_ns = 10 * ns_per_s,
        .observation_timeout_ns = 60 * ns_per_s,
        .attempt_timeout_ns = 5 * ns_per_s,
        .poll_interval_ns = ns_per_s,
        .backoff_initial_ns = 2 * ns_per_s,
        .backoff_max_ns = 10 * ns_per_s,
        .post_count_max = 3,
        .get_count_max = 60,
        .recovery = .{ .grace_ns = 3 * ns_per_s },
    },
    reserve_recovery: bool = true,
};

const PhaseSpec = struct {
    duration_ns: u64,
    demand: Scheduler.Ramp,
    routes: [2]Scheduler.Budget,
};

const Profile = struct {
    phases: []const Scheduler.Phase,
    drain_index: usize,
    warmup_count: usize,
    operation_count_max: u32,
    duration_ns: u64,
};

const Setup = struct {
    routes: [2]Scheduler.Budget,
    duration_ns: u64,
    settle_ns: u64,
    minimum_attempts: u64,
};

const Fixture = struct {
    id: u128,
    classes: std.ArrayList(seat.EventClass) = .empty,
    hold_seconds: ?u32 = null,
    sale_window: ?seat.SaleWindow = null,
    weight: ?u64 = null,
};

const Option = enum {
    @"--plan",
    @"--api-url",
    @"--connect-timeout",
    @"--warm-connections",
    @"--dns-refresh",
    @"--output-dir",
    @"--progress-interval",
    @"--seed",
    @"--user-id-offset",
    @"--start-unix",
    @"--http-delay",
    @"--completion-delay",
    @"--model",
    @"--capacity",
    @"--slots",
    @"--max-pending",
    @"--max-unresolved",
    @"--max-attempts",
    @"--warmup-phase",
    @"--phase",
    @"--drain",
    @"--drain-get-rate",
    @"--drain-get-burst",
    @"--event-id",
    @"--inventory",
    @"--hold-seconds",
    @"--sale-window",
    @"--event-weight",
    @"--class-weight",
    @"--party-weight",
    @"--entry-weights",
    @"--max-class-switches",
    @"--available-weights",
    @"--reserved-weights",
    @"--max-refreshes",
    @"--max-steps",
    @"--visit-timeout",
    @"--browse-delay",
    @"--reserve-delay",
    @"--refresh-delay",
    @"--confirm-delay",
    @"--idle-delay",
    @"--expiry-delay",
    @"--admission-timeout",
    @"--observation-timeout",
    @"--attempt-timeout",
    @"--poll-interval",
    @"--poll-jitter",
    @"--backoff-initial",
    @"--backoff-max",
    @"--max-posts",
    @"--max-gets",
    @"--reserve-recovery",
    @"--recovery-grace",
    @"--fault",

    fn supports(option: Option, mode: Mode) bool {
        return switch (option) {
            .@"--api-url",
            .@"--connect-timeout",
            .@"--warm-connections",
            .@"--dns-refresh",
            => mode == .live,
            .@"--start-unix",
            .@"--http-delay",
            .@"--completion-delay",
            .@"--inventory",
            .@"--hold-seconds",
            .@"--sale-window",
            .@"--fault",
            => mode == .scripted,
            else => true,
        };
    }

    fn value_count(option: Option) usize {
        return switch (option) {
            .@"--plan" => 0,
            .@"--hold-seconds", .@"--event-weight", .@"--class-weight", .@"--party-weight" => 2,
            .@"--inventory", .@"--sale-window" => 3,
            else => 1,
        };
    }
};

const OptionsIterator = struct {
    remaining: []const []const u8,
    values_buffer: [3][]const u8 = undefined,

    fn next(iterator: *OptionsIterator) !?struct { option: Option, values: []const []const u8 } {
        if (iterator.remaining.len == 0) return null;
        const option = std.meta.stringToEnum(Option, iterator.remaining[0]) orelse
            return error.UnknownOption;
        const value_count = option.value_count();
        assert(value_count <= iterator.values_buffer.len);
        const end = 1 + value_count;
        if (end > iterator.remaining.len) return error.MissingOptionValue;
        const values = iterator.values_buffer[0..value_count];
        for (values, iterator.remaining[1..end]) |*value, argument| {
            if (std.mem.startsWith(u8, argument, literal_value_prefix)) {
                value.* = argument[literal_value_prefix.len..];
            } else {
                if (std.mem.eql(u8, argument, help_option)) return error.MissingOptionValue;
                if (std.meta.stringToEnum(Option, argument) != null) return error.MissingOptionValue;
                value.* = argument;
            }
        }
        iterator.remaining = iterator.remaining[end..];
        return .{ .option = option, .values = values };
    }
};

pub const Output = struct { stdout: *Writer, stderr: *Writer };

pub fn main(init: std.process.Init.Minimal) u8 {
    const signal = SignalHandler.install() catch |err| {
        std.log.err("seat-simulator: failed to start shutdown watchdog: {s}", .{@errorName(err)});
        return 2;
    };
    const status = run_host(init);
    signal.restore();
    return if (SignalHandler.level() != .none) 130 else status;
}

fn run_host(init: std.process.Init.Minimal) u8 {
    const use_safe_allocator = builtin.mode == .debug or builtin.mode == .safe;
    var safe_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const allocator = if (use_safe_allocator) safe_allocator.allocator() else std.heap.c_allocator;
    defer if (use_safe_allocator) {
        _ = safe_allocator.deinit();
    };
    var threaded: std.Io.Threaded = .init(allocator, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    defer threaded.deinit();
    const io = threaded.io();
    var stdout_buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    var stderr_buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);
    const output: Output = .{ .stdout = &stdout.interface, .stderr = &stderr.interface };
    return exit_status(execute(&threaded, allocator, init, output), output.stderr);
}

pub fn exit_status(result: anyerror!void, stderr: *Writer) u8 {
    var status: u8 = 0;
    result catch |err| {
        status = 2;
        if (err != error.Interrupted) {
            write_run_error(stderr, err) catch {};
        }
    };
    return if (SignalHandler.level() != .none) 130 else status;
}

fn write_run_error(writer: *Writer, err: anyerror) !void {
    try writer.print("seat-simulator: {s}. See --help for usage.\n", .{@errorName(err)});
    try writer.flush();
}

fn execute(runtime: *std.Io.Threaded, allocator: Allocator, init: std.process.Init.Minimal, output: Output) !void {
    var arguments: std.ArrayList([]const u8) = .empty;
    defer arguments.deinit(allocator);
    var iterator = std.process.Args.Iterator.init(init.args);
    _ = iterator.next();
    while (iterator.next()) |argument| {
        if (SignalHandler.level() != .none) break;
        if (arguments.items.len == argument_count_max) return error.TooManyArguments;
        try arguments.append(allocator, argument);
    }
    try run_with_options(runtime.io(), allocator, arguments.items, output, .{
        .environ = init.environ,
        .live_runtime = runtime,
        .interrupt = SignalHandler.level,
        .on_drain_budget = SignalHandler.set_drain_budget,
    });
}

/// Owns the process-wide SIGINT handler and shutdown watchdog.
pub const SignalHandler = struct {
    const posix = std.posix;

    const cleanup_ms = 5 * std.time.ms_per_s;
    const poll_ms = 10;
    const unarmed = std.math.maxInt(u64);
    const State = enum(u8) { watching, finished, expired };

    previous: posix.Sigaction,
    watchdog: std.Thread,
    reporter: std.Thread,

    var state: State = .finished;
    var deadline_ms: u64 = unarmed;
    var cancelled: bool = false;
    // Positive values hold a drain allowance. Negative values hold an absolute drain cutoff.
    var drain_ms: i64 = 0;

    pub fn install() !@This() {
        std.debug.assert(@atomicLoad(State, &state, .monotonic) == .finished);
        @atomicStore(u64, &deadline_ms, unarmed, .monotonic);
        @atomicStore(bool, &cancelled, false, .monotonic);
        @atomicStore(i64, &drain_ms, 0, .monotonic);
        @atomicStore(State, &state, .watching, .monotonic);
        var previous: posix.Sigaction = undefined;
        posix.sigaction(.INT, &.{
            .handler = .{ .handler = on_signal },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESTART,
        }, &previous);
        errdefer posix.sigaction(.INT, &previous, null);
        const watchdog = std.Thread.spawn(.{}, watch, .{}) catch |err| {
            @atomicStore(State, &state, .finished, .monotonic);
            return err;
        };
        errdefer stop(watchdog);
        const reporter = try std.Thread.spawn(.{}, report, .{});
        return .{ .previous = previous, .watchdog = watchdog, .reporter = reporter };
    }

    pub fn restore(handler: *const @This()) void {
        stop(handler.watchdog);
        handler.reporter.join();
        posix.sigaction(.INT, &handler.previous, null);
    }

    fn stop(watchdog: std.Thread) void {
        _ = @cmpxchgStrong(State, &state, .watching, .finished, .monotonic, .monotonic);
        watchdog.join();
    }

    pub fn level() http.Interrupt {
        if (@atomicLoad(bool, &cancelled, .monotonic)) return .cancel;
        return if (@atomicLoad(u64, &deadline_ms, .monotonic) == unarmed) .none else .drain;
    }

    pub fn set_drain_budget(budget: http.Scheduler.DrainBudget) void {
        const window: i64 = switch (budget) {
            .none => 0,
            .available => |ns| @intCast(to_ms(ns)),
            .remaining => |ns| cutoff: {
                const previous_budget = @atomicLoad(i64, &drain_ms, .seq_cst);
                const cutoff: i64 = @intCast(monotonic_ms() + to_ms(ns));
                break :cutoff if (previous_budget < 0) @max(previous_budget, -cutoff) else -cutoff;
            },
        };
        // Publish the budget before checking for SIGINT. The handler publishes the deadline before
        // rechecking the budget, so at least one side applies a concurrent reduction.
        @atomicStore(i64, &drain_ms, window, .seq_cst);
        if (@atomicLoad(u64, &deadline_ms, .seq_cst) != unarmed) {
            tighten_deadline(monotonic_ms(), window);
        }
    }

    fn on_signal(_: posix.SIG) callconv(.c) void {
        // The monotonic clock and lock-free atomics are safe in a signal handler.
        const now = monotonic_ms();
        const window = @atomicLoad(i64, &drain_ms, .seq_cst);
        const deadline = drain_end_ms(now, window) + cleanup_ms;
        if (@cmpxchgStrong(u64, &deadline_ms, unarmed, deadline, .seq_cst, .seq_cst) == null) {
            tighten_deadline(now, @atomicLoad(i64, &drain_ms, .seq_cst));
        } else {
            tighten_deadline(now, 0);
            @atomicStore(bool, &cancelled, true, .monotonic);
        }
    }

    fn tighten_deadline(now: u64, window: i64) void {
        _ = @atomicRmw(u64, &deadline_ms, .Min, drain_end_ms(now, window) + cleanup_ms, .seq_cst);
    }

    fn drain_end_ms(now: u64, window: i64) u64 {
        return if (window < 0) @max(now, @as(u64, @intCast(-window))) else now + @as(u64, @intCast(window));
    }

    fn to_ms(ns: u64) u64 {
        return @intCast(@divFloor(@as(u65, ns) + std.time.ns_per_ms - 1, std.time.ns_per_ms));
    }

    fn monotonic_ms() u64 {
        var time: posix.timespec = undefined;
        const result = std.c.clock_gettime(.MONOTONIC, &time);
        std.debug.assert(result == 0);
        return @as(u64, @intCast(time.sec)) * std.time.ms_per_s +
            @as(u64, @intCast(time.nsec)) / std.time.ns_per_ms;
    }

    fn sleep_ms(ms: u64) void {
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = @intCast(ms * std.time.ns_per_ms) }, null);
    }

    fn watch() void {
        // A normal run can last indefinitely. Only SIGINT arms the deadline.
        while (@atomicLoad(State, &state, .monotonic) == .watching) {
            const deadline = @atomicLoad(u64, &deadline_ms, .monotonic);
            if (deadline != unarmed and monotonic_ms() >= deadline) {
                if (@cmpxchgStrong(State, &state, .watching, .expired, .monotonic, .monotonic) != null) return;
                // Give the independent writer a chance to report the overrun, even if stderr blocks.
                sleep_ms(2 * poll_ms);
                std.c._exit(130);
            }
            sleep_ms(poll_ms);
        }
    }

    fn report() void {
        var mask = posix.sigemptyset();
        posix.sigaddset(&mask, .PIPE);
        var previous_mask: posix.sigset_t = undefined;
        if (std.c.pthread_sigmask(posix.SIG.BLOCK, &mask, &previous_mask) != 0) return;
        while (true) {
            switch (@atomicLoad(State, &state, .monotonic)) {
                .watching => sleep_ms(poll_ms),
                .finished => return,
                .expired => {
                    const message = "seat-simulator: interrupted cleanup deadline exceeded\n";
                    _ = std.c.write(posix.STDERR_FILENO, message.ptr, message.len);
                    return;
                },
            }
        }
    }
};

/// Run the CLI with arguments after the executable name.
pub fn run(io: std.Io, allocator: Allocator, arguments: []const []const u8, output: Output) !void {
    try run_with_peer(io, allocator, arguments, output, null);
}

/// Optionally substitute the scripted request peer for composition tests.
pub fn run_with_peer(
    io: std.Io,
    allocator: Allocator,
    arguments: []const []const u8,
    output: Output,
    peer: ?http.ReplyProvider,
) !void {
    try run_with_options(io, allocator, arguments, output, .{ .peer = peer });
}

pub const RunOptions = struct {
    environ: std.process.Environ = .empty,
    peer: ?http.ReplyProvider = null,
    /// Borrow the host's Threaded runtime. The allocator must also be thread-safe.
    live_runtime: ?*std.Io.Threaded = null,
    /// The loopback fixture adds its own trust root before preparation starts.
    configure_live_backend: ?*const fn (*http.Backend) anyerror!void = null,
    interrupt: ?http.InterruptSource = null,
    on_drain_budget: ?Scheduler.DrainBudget.Observer = null,

    fn check(options: *const RunOptions) error{Interrupted}!void {
        const read = options.interrupt orelse return;
        if (read() != .none) return error.Interrupted;
    }
};

pub fn run_with_options(
    io: std.Io,
    allocator: Allocator,
    arguments: []const []const u8,
    output: Output,
    options: RunOptions,
) !void {
    var progress: Progress = .{ .output = output };
    const result = run_configured(io, allocator, arguments, &progress, &options);
    if (!progress.started) options.check() catch return finish_run(&progress, result, true);
    return result;
}

fn finish_run(progress: *Progress, result: anyerror!void, interrupted: bool) !void {
    const failure: ?anyerror = if (result) |_| null else |err| if (err == error.Interrupted) null else err;
    progress.write_final(failure, interrupted) catch |err| {
        if (interrupted) try write_interruption(progress.output.stderr);
        return err;
    };
    if (interrupted and progress.stdout_failed) try write_interruption(progress.output.stderr);
    return result;
}

fn write_interruption(stderr: *Writer) !void {
    try stderr.writeAll("seat-simulator: stop_reason=interrupted\n");
    try stderr.flush();
}

fn run_configured(
    io: std.Io,
    allocator: Allocator,
    arguments: []const []const u8,
    progress: *Progress,
    run_options: *const RunOptions,
) !void {
    const output = progress.output;
    try run_options.check();
    if (arguments.len > argument_count_max) return error.TooManyArguments;
    const explicit_mode = arguments.len > 0 and !std.mem.startsWith(u8, arguments[0], "--");
    const mode = if (explicit_mode)
        std.meta.stringToEnum(Mode, arguments[0]) orelse return error.UnsupportedMode
    else
        .scripted;
    const options = arguments[@intFromBool(explicit_mode)..];
    if (options.len == 1 and std.mem.eql(u8, options[0], help_option)) {
        try output.stdout.writeAll(usage);
        return output.stdout.flush();
    }
    if (options.len > 0 and !std.mem.startsWith(u8, options[0], "--")) return error.UnsupportedMode;

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var settings = try parse_settings(arena.allocator(), options, mode);
    const profile = try prepare_profile(arena.allocator(), &settings);
    const event_count = settings.fixtures.items.len;
    const event_weights = try arena.allocator().alloc(Preferences.EventWeight, event_count);
    for (settings.fixtures.items, event_weights) |*fixture, *weight| {
        weight.* = .{ .event_id = fixture.id, .weight = fixture.weight orelse 1 };
    }
    settings.preferences.events = event_weights;
    if (settings.party_weights.items.len > 0) {
        settings.preferences.parties = settings.party_weights.items;
    }
    try settings.preferences.validate();
    try settings.visit_policy.validate();
    const setup = try prepare_setup(&settings, &profile, event_count);
    const owner: ?UnverifiedOwnerHints = if (settings.live) |*live| owner: {
        if (live.transport.warm_connections > settings.slots) return error.WarmPoolTooLarge;
        const hints = try UnverifiedOwnerHints.read(allocator, run_options.environ);
        try check_lifetime(std.Io.Clock.real.now(io), hints.claims.deadline, profile.duration_ns);
        break :owner hints;
    } else null;
    const events: []const seat.Event = if (mode == .scripted)
        try prepare_events(arena.allocator(), &settings)
    else
        &.{};
    try run_options.check();
    if (settings.plan) {
        try warn_get_sweep(output.stderr, &settings, &profile, &setup);
        try output.stderr.flush();
        try write_plan(output.stdout, &settings, &profile, &setup, events);
        return output.stdout.flush();
    }
    if (owner != null and run_options.live_runtime == null) return error.MissingLiveRuntime;
    var snapshot: RunSettings = .{
        .started_at_unix_ms = undefined,
        .settings = &settings,
        .profile = &profile,
        .setup = &setup,
        .events = events,
    };
    try run_with_files(io, allocator, &snapshot, progress, run_options, if (owner) |*hint| hint else null);
}

fn check_lifetime(now: std.Io.Timestamp, deadline: std.Io.Timestamp, profile_duration_ns: u64) !void {
    if (@as(i128, now.nanoseconds) + profile_duration_ns >= deadline.nanoseconds) {
        return error.InsufficientTokenLifetime;
    }
}

fn run_with_files(
    io: std.Io,
    allocator: Allocator,
    snapshot: *RunSettings,
    progress: *Progress,
    run_options: *const RunOptions,
    owner: ?*const UnverifiedOwnerHints,
) !void {
    var files = try RunFiles.create(io, allocator, snapshot.settings.output_dir);
    defer files.deinit();
    var log = files.log.writerStreaming(io, &.{});
    const console = progress.output;
    var stdout_buffer: [1024]u8 = undefined;
    var stdout = RunStream.init(&stdout_buffer, console.stdout, &log);
    var stderr_buffer: [256]u8 = undefined;
    var stderr = RunStream.init(&stderr_buffer, console.stderr, &log);
    progress.output = .{ .stdout = &stdout.writer, .stderr = &stderr.writer };
    defer progress.output = console;
    progress.started = true;

    const result = run_recorded(allocator, snapshot, &files, progress, run_options, owner);
    const interrupted = if (run_options.check()) |_| false else |_| true;
    if (log.err != null) {
        progress.output = console;
        return finish_run(progress, error.WriteFailed, interrupted);
    }
    if (progress.stdout_failed) {
        // The last console write may have stopped partway through a line.
        try log.interface.writeByte('\n');
        stdout.console = null;
    }
    const outcome = finish_run(progress, result, interrupted);
    outcome catch |err| {
        if (err != error.Interrupted and log.err == null) {
            try write_run_error(&log.interface, err);
        }
    };
    try files.log.sync(io);
    return outcome;
}

fn run_recorded(
    allocator: Allocator,
    snapshot: *RunSettings,
    files: *RunFiles,
    progress: *Progress,
    run_options: *const RunOptions,
    owner: ?*const UnverifiedOwnerHints,
) !void {
    const output = progress.output;
    const io = files.io;
    snapshot.started_at_unix_ms = std.Io.Clock.real.now(io).toMilliseconds();
    try files.write_settings(snapshot);
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try files.dir.realPath(io, &path);
    {
        errdefer progress.stdout_failed = true;
        try output.stdout.writeAll("startup phase=startup elapsed_ns=0 run_directory=");
        try std.json.Stringify.value(path[0..path_len], .{}, output.stdout);
        try output.stdout.writeByte('\n');
        try output.stdout.flush();
    }
    try warn_get_sweep(output.stderr, snapshot.settings, snapshot.profile, snapshot.setup);
    try output.stderr.flush();
    const result = if (owner) |hint|
        run_live(allocator, snapshot, files, progress, run_options, hint)
    else
        run_scripted(allocator, snapshot, files, progress, run_options);
    progress.recovery_count = files.recorded.count();
    try files.finish();
    try result;
}

fn parse_settings(arena: Allocator, arguments: []const []const u8, mode: Mode) !Settings {
    var settings: Settings = .{ .live = if (mode == .live) .{} else null };
    var seen: std.EnumSet(Option) = .empty;
    var faults: std.AutoHashMapUnmanaged(Fault, void) = .empty;
    var iterator: OptionsIterator = .{ .remaining = arguments };
    while (try iterator.next()) |entry| {
        if (!entry.option.supports(mode)) return error.OptionNotSupportedInMode;
        switch (entry.option) {
            .@"--event-id" => {
                if (settings.fixtures.items.len == seat.events_count_max) {
                    return error.TooManyEvents;
                }
                const id = try seat.canonical_uuid(entry.values[0]);
                if (find_fixture(settings.fixtures.items, id) != null) return error.DuplicateEvent;
                try settings.fixtures.append(arena, .{ .id = id });
            },
            .@"--inventory", .@"--hold-seconds", .@"--sale-window", .@"--event-weight" => {},
            .@"--class-weight", .@"--party-weight" => {
                try apply_preference(arena, &settings, entry.option, entry.values);
            },
            .@"--fault" => {
                if (settings.faults.items.len == VirtualOperations.fault_count_max)
                    return error.TooManyFaults;
                const fault = try parse_fault(entry.values[0]);
                if ((try faults.getOrPut(arena, fault)).found_existing) return error.DuplicateFault;
                try settings.faults.append(arena, fault);
            },
            .@"--warmup-phase", .@"--phase" => {
                if (settings.warmup_phases.items.len + settings.active_phases.items.len ==
                    phase_count_max) return error.TooManyPhases;
                const phases = if (entry.option == .@"--warmup-phase")
                    &settings.warmup_phases
                else
                    &settings.active_phases;
                try phases.append(arena, try parse_phase(entry.values[0]));
            },
            else => {
                if (seen.contains(entry.option)) return error.DuplicateOption;
                seen.insert(entry.option);
                if (entry.option == .@"--plan") {
                    settings.plan = true;
                } else {
                    try apply_singleton(&settings, entry.option, entry.values[0]);
                }
            },
        }
    }
    try settings.operation_policy.validate(.submit);
    if (!settings.reserve_recovery) {
        if (seen.contains(.@"--recovery-grace")) return error.ConflictingRecoveryOptions;
        settings.operation_policy.recovery = null;
    }
    if (settings.drain_ns == 0 and
        (seen.contains(.@"--drain-get-rate") or seen.contains(.@"--drain-get-burst")))
        return error.ConflictingDrainOptions;
    if (settings.live) |*live| {
        if (live.authority == null) return error.MissingApiUrl;
        if (settings.fixtures.items.len == 0) return error.MissingEventId;
    }
    if (settings.fixtures.items.len == 0) {
        try settings.fixtures.append(arena, .{ .id = default_event_id });
    }

    // Resolve fixture options after declarations so their argument order can vary.
    iterator = .{ .remaining = arguments };
    while (try iterator.next()) |entry| switch (entry.option) {
        .@"--inventory", .@"--hold-seconds", .@"--sale-window", .@"--event-weight" => {
            const id = try seat.canonical_uuid(entry.values[0]);
            const fixture = find_fixture(settings.fixtures.items, id) orelse
                return error.UnknownFixtureEvent;
            try apply_fixture_option(arena, fixture, entry.option, entry.values[1..]);
        },
        else => {},
    };
    return settings;
}

fn apply_singleton(settings: *Settings, option: Option, value: []const u8) !void {
    const visit_policy = &settings.visit_policy;
    const policy = &settings.operation_policy;
    switch (option) {
        .@"--api-url" => settings.live.?.authority = try parse_https_authority(value),
        .@"--connect-timeout" => {
            const timeout_ns = try duration_ns(value);
            if (timeout_ns == 0) return error.InvalidConnectTimeout;
            settings.live.?.transport.connect_timeout_ns = timeout_ns;
        },
        .@"--warm-connections" => settings.live.?.transport.warm_connections = try decimal(u32, value),
        .@"--dns-refresh" => settings.live.?.transport.refresh_ns = try duration_ns(value),
        .@"--output-dir" => {
            if (value.len == 0) return error.InvalidOutputDirectory;
            settings.output_dir = value;
        },
        .@"--seed" => settings.seed = try decimal(u64, value),
        .@"--drain" => settings.drain_ns = try duration_ns(value),
        .@"--drain-get-rate" => settings.drain_routes[1].rate.start = try decimal(u32, value),
        .@"--drain-get-burst" => {
            const burst = try decimal(u32, value);
            if (burst == 0) return error.InvalidPhase;
            settings.drain_routes[1].burst = burst;
        },
        .@"--user-id-offset" => settings.user_id_offset = try decimal(u64, value),
        .@"--start-unix" => settings.start_unix = try unix_seconds(value),
        .@"--http-delay" => settings.http_delay_ns = try duration_ns(value),
        .@"--completion-delay" => settings.completion_delay_ns = try duration_ns(value),
        .@"--model" => settings.model = std.meta.stringToEnum(Model, value) orelse
            return error.InvalidModel,
        .@"--capacity" => settings.capacity = try decimal(u32, value),
        .@"--slots" => settings.slots = try decimal(u32, value),
        .@"--max-pending" => settings.pending_max = try decimal(u32, value),
        .@"--max-unresolved" => settings.unresolved_max = try decimal(u64, value),
        .@"--max-attempts" => settings.attempts_max = try decimal(u64, value),
        .@"--progress-interval" => {
            settings.progress_interval_ns = try duration_ns(value);
            if (settings.progress_interval_ns < progress_interval_ns_min) {
                return error.InvalidProgressInterval;
            }
        },
        .@"--entry-weights" => {
            settings.preferences.entry_weights = parse_weights(2, value) catch
                return error.InvalidEntryWeights;
        },
        .@"--max-class-switches" => settings.preferences.class_switches_max = try decimal(u32, value),
        .@"--available-weights" => visit_policy.available_weights = try parse_weights(3, value),
        .@"--reserved-weights" => visit_policy.reserved_weights = try parse_weights(3, value),
        .@"--max-refreshes" => visit_policy.refreshes_max = try decimal(u32, value),
        .@"--max-steps" => visit_policy.steps_max = try decimal(u32, value),
        .@"--visit-timeout" => visit_policy.visit_timeout_ns = try duration_ns(value),
        .@"--browse-delay" => visit_policy.browse_delay = try parse_delay(value),
        .@"--reserve-delay" => visit_policy.reserve_delay = try parse_delay(value),
        .@"--refresh-delay" => visit_policy.refresh_delay = try parse_delay(value),
        .@"--confirm-delay" => visit_policy.confirm_delay = try parse_delay(value),
        .@"--idle-delay" => visit_policy.idle_delay = try parse_delay(value),
        .@"--expiry-delay" => visit_policy.expiry_delay = try parse_delay(value),
        .@"--admission-timeout" => policy.admission_timeout_ns = try duration_ns(value),
        .@"--observation-timeout" => policy.observation_timeout_ns = try duration_ns(value),
        .@"--attempt-timeout" => policy.attempt_timeout_ns = try duration_ns(value),
        .@"--poll-interval" => policy.poll_interval_ns = try duration_ns(value),
        .@"--poll-jitter" => policy.poll_jitter_ns = try duration_ns(value),
        .@"--backoff-initial" => policy.backoff_initial_ns = try duration_ns(value),
        .@"--backoff-max" => policy.backoff_max_ns = try duration_ns(value),
        .@"--max-posts" => policy.post_count_max = try decimal(u32, value),
        .@"--max-gets" => policy.get_count_max = try decimal(u32, value),
        .@"--reserve-recovery" => {
            const recovery = std.meta.stringToEnum(enum { on, off }, value) orelse
                return error.InvalidReserveRecovery;
            settings.reserve_recovery = recovery == .on;
        },
        .@"--recovery-grace" => policy.recovery.?.grace_ns = try duration_ns(value),
        else => unreachable,
    }
}

fn parse_https_authority(text: []const u8) ![]const u8 {
    const prefix = "https://";
    const Host = std.Io.net.HostName;
    const port_digits_max = "65535".len;
    if (text.len < prefix.len or text.len > prefix.len + Host.max_len + 1 + port_digits_max + 1)
        return error.InvalidOrigin;
    if (!std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix)) return error.InvalidOrigin;
    const uri = std.Uri.parse(text) catch return error.InvalidOrigin;
    if (uri.user != null or uri.password != null) return error.InvalidOrigin;
    if (uri.query != null or uri.fragment != null) return error.InvalidOrigin;
    const path = uri.path.percent_encoded;
    if (path.len != 0 and !std.mem.eql(u8, path, "/")) return error.InvalidOrigin;
    const host = uri.host orelse return error.InvalidOrigin;
    Host.validate(host.percent_encoded) catch return error.InvalidOrigin;
    const authority = text[prefix.len .. text.len - path.len];
    if (uri.port) |port| {
        if (port == 0) return error.InvalidOrigin;
        const digits = authority[host.percent_encoded.len + 1 ..];
        if (digits.len > port_digits_max) return error.InvalidOrigin;
        for (digits) |digit| {
            if (!std.ascii.isDigit(digit)) return error.InvalidOrigin;
        }
    }
    return authority;
}

fn parse_fault(value: []const u8) !Fault {
    const kinds = std.StaticStringMap(Fault.Kind).initComptime(.{
        .{ "throttle-post", .throttle_post },
        .{ "throttle-get", .throttle_get },
        .{ "lose-reserve", .lose_reserve },
    });
    const separator = std.mem.indexOfScalar(u8, value, ':') orelse return error.InvalidFaultSelector;
    const kind = kinds.get(value[0..separator]) orelse return error.InvalidFaultSelector;
    const occurrence = decimal(u32, value[separator + 1 ..]) catch return error.InvalidFaultSelector;
    if (occurrence == 0) return error.InvalidFaultSelector;
    return .{ .kind = kind, .occurrence = occurrence };
}

fn apply_preference(
    arena: Allocator,
    settings: *Settings,
    option: Option,
    values: []const []const u8,
) !void {
    assert(values.len == 2);
    const weight = try decimal(u64, values[1]);
    switch (option) {
        .@"--class-weight" => {
            const weights = &settings.preferences.classes;
            if (weights.count() == Preferences.class_count_max) {
                return error.TooManyClassWeights;
            }
            _ = try seat.Tag.init(values[0]);
            const entry = try weights.getOrPut(arena, values[0]);
            if (entry.found_existing) return error.DuplicateClassWeight;
            entry.value_ptr.* = weight;
        },
        .@"--party-weight" => {
            if (settings.party_weights.items.len == Preferences.party_count_max) {
                return error.TooManyPartyWeights;
            }
            const quantity = try decimal(u32, values[0]);
            try settings.party_weights.append(arena, .{ .quantity = quantity, .weight = weight });
        },
        else => unreachable,
    }
}

fn parse_weights(comptime count: usize, value: []const u8) ![count]u64 {
    var fields = std.mem.splitScalar(u8, value, ',');
    var weights: [count]u64 = undefined;
    for (&weights) |*weight| {
        const text = fields.next() orelse return error.InvalidDecisionWeights;
        weight.* = decimal(u64, text) catch return error.InvalidDecisionWeights;
    }
    if (fields.next() != null) return error.InvalidDecisionWeights;
    return weights;
}

fn find_fixture(fixtures: []Fixture, id: u128) ?*Fixture {
    for (fixtures) |*fixture| {
        if (fixture.id == id) return fixture;
    }
    return null;
}

fn apply_fixture_option(
    arena: Allocator,
    fixture: *Fixture,
    option: Option,
    values: []const []const u8,
) !void {
    switch (option) {
        .@"--inventory" => {
            const classes = &fixture.classes;
            if (classes.items.len == seat.class_count_max) return error.TooManySeatClasses;
            const tag = try seat.Tag.init(values[0]);
            for (classes.items) |*class| {
                if (std.mem.eql(u8, class.tag.slice(), tag.slice())) {
                    return error.DuplicateSeatClass;
                }
            }
            const total = decimal(u32, values[1]) catch return error.InvalidSeatCount;
            if (total == 0) return error.InvalidSeatCount;
            // Virtual account IDs are unique within an Event and begin after its two accounts.
            try classes.append(arena, .{
                .tag = tag,
                .total = total,
                .tb_account_id = 3 + classes.items.len,
            });
        },
        .@"--hold-seconds" => {
            if (fixture.hold_seconds != null) return error.DuplicateHoldSeconds;
            const seconds = decimal(u32, values[0]) catch return error.InvalidHoldSeconds;
            if (seconds == 0) return error.InvalidHoldSeconds;
            fixture.hold_seconds = seconds;
        },
        .@"--sale-window" => {
            if (fixture.sale_window != null) return error.DuplicateSaleWindow;
            const window: seat.SaleWindow = .{
                .starts_at = try unix_seconds(values[0]),
                .ends_at = try unix_seconds(values[1]),
            };
            try window.validate();
            fixture.sale_window = window;
        },
        .@"--event-weight" => {
            if (fixture.weight != null) return error.DuplicateEventWeight;
            fixture.weight = try decimal(u64, values[0]);
        },
        else => unreachable,
    }
}

fn prepare_events(arena: Allocator, settings: *Settings) ![]const seat.Event {
    assert(settings.fixtures.items.len > 0);
    const events = try arena.alloc(seat.Event, settings.fixtures.items.len);
    for (settings.fixtures.items, events, 1..) |*fixture, *event, ledger| {
        const classes = fixture.classes.items;
        std.mem.sort(seat.EventClass, classes, {}, class_less_than);
        event.* = .{
            .tenant = tenant,
            .event_id = fixture.id,
            .ledger = @intCast(ledger),
            .timeout_seconds = fixture.hold_seconds orelse 30,
            .description = "Scripted Seat Event",
            .created_at = settings.start_unix,
            .sale_window = fixture.sale_window orelse .{
                .starts_at = 0,
                .ends_at = seat.timestamp_max,
            },
            .capacity_account_id = 1,
            .allocation_account_id = 2,
            .classes = if (classes.len > 0) classes else &default_classes,
            .state = .ready,
        };
        try seat.validate_event(event);
    }
    return events;
}

fn class_less_than(_: void, left: seat.EventClass, right: seat.EventClass) bool {
    return std.mem.order(u8, left.tag.slice(), right.tag.slice()) == .lt;
}

fn decimal(comptime T: type, text: []const u8) !T {
    if (text.len == 0 or text.len > 20) return error.InvalidNumber;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidNumber;
    }
    return std.fmt.parseInt(T, text, 10) catch error.InvalidNumber;
}

fn unix_seconds(text: []const u8) !operation.UnixSeconds {
    const seconds = decimal(operation.UnixSeconds, text) catch return error.InvalidTimestamp;
    if (seconds > seat.timestamp_max) return error.InvalidTimestamp;
    return seconds;
}

fn duration_ns(text: []const u8) !u64 {
    if (text.len > 22) return error.InvalidDuration;
    const units = .{
        .{ "ns", 1 },
        .{ "us", std.time.ns_per_us },
        .{ "ms", std.time.ns_per_ms },
        .{ "s", ns_per_s },
    };
    inline for (units) |unit| {
        if (std.mem.endsWith(u8, text, unit[0])) {
            const magnitude = decimal(u64, text[0 .. text.len - unit[0].len]) catch
                return error.InvalidDuration;
            return std.math.mul(u64, magnitude, unit[1]) catch error.InvalidDuration;
        }
    }
    return error.InvalidDuration;
}

fn parse_delay(text: []const u8) !VisitPolicy.Delay {
    if (std.mem.find(u8, text, "..")) |split| {
        return .{
            .min_ns = try duration_ns(text[0..split]),
            .max_ns = try duration_ns(text[split + 2 ..]),
        };
    }
    return .fixed(try duration_ns(text));
}

fn parse_phase(text: []const u8) !PhaseSpec {
    var fields = std.mem.splitScalar(u8, text, ',');
    const duration = try duration_ns(fields.next().?);
    if (duration == 0) return error.InvalidPhase;
    const demand = try parse_ramp(fields.next() orelse return error.InvalidPhase);
    var routes: [2]Scheduler.Budget = undefined;
    for (&routes) |*route| {
        const rate = try parse_ramp(fields.next() orelse return error.InvalidPhase);
        const burst = try decimal(u32, fields.next() orelse return error.InvalidPhase);
        if (burst == 0) return error.InvalidPhase;
        route.* = .{ .rate = rate, .burst = burst };
    }
    if (fields.next() != null) return error.InvalidPhase;
    return .{ .duration_ns = duration, .demand = demand, .routes = routes };
}

fn parse_ramp(text: []const u8) !Scheduler.Ramp {
    if (std.mem.find(u8, text, "..")) |split| {
        return .{
            .start = try decimal(u32, text[0..split]),
            .end = try decimal(u32, text[split + 2 ..]),
        };
    }
    return .{ .start = try decimal(u32, text) };
}

fn prepare_profile(arena: Allocator, settings: *const Settings) !Profile {
    if (settings.capacity == 0 or settings.capacity > capacity_max) return error.InvalidCapacity;
    if (settings.slots == 0 or settings.slots > slots_max) return error.InvalidSlotCount;
    if (settings.pending_max == 0 or settings.unresolved_max == 0 or settings.attempts_max == 0)
        return error.InvalidWorkloadLimits;
    _ = std.math.add(u64, settings.user_id_offset, settings.capacity - 1) catch
        return error.UserIdRangeOverflow;

    const warmup = settings.warmup_phases.items;
    const active = if (settings.active_phases.items.len > 0)
        settings.active_phases.items
    else
        &.{default_phase};
    const count = warmup.len + active.len;
    if (count > phase_count_max) return error.TooManyPhases;
    const phases = try arena.alloc(Scheduler.Phase, count + @intFromBool(settings.drain_ns > 0));
    var duration: u64 = settings.drain_ns;
    if (settings.drain_ns > 0) {
        phases[count] = .{
            .duration_ns = settings.drain_ns,
            .demand = .{ .start = 0 },
            .routes = &settings.drain_routes,
        };
    }
    var post_area_twice: u128 = 0;
    const demand_max = if (settings.model == .closed) settings.capacity else ns_per_s;
    for (phases[0..count], 0..) |*phase, index| {
        const spec = if (index < warmup.len) &warmup[index] else &active[index - warmup.len];
        if (@max(spec.demand.start, spec.demand.end orelse spec.demand.start) > demand_max)
            return error.InvalidDemand;
        duration = std.math.add(u64, duration, spec.duration_ns) catch return error.ProfileTooLong;
        phase.* = .{ .duration_ns = spec.duration_ns, .demand = spec.demand, .routes = &spec.routes };
        const rate = spec.routes[0].rate;
        post_area_twice += (@as(u128, rate.start) + (rate.end orelse rate.start)) * spec.duration_ns;
    }
    if (settings.live == null) {
        const last_second = @divFloor(duration - 1, ns_per_s);
        if (settings.start_unix + @as(i96, last_second) > seat.timestamp_max)
            return error.ProfileTooLong;
    }

    // Distinct Operations and recovery records are bounded by the initial POST credit
    // plus the integral of all POST rates. Later phases carry credit without granting a burst.
    const token_twice = 2 * ns_per_s;
    const setup_posts = 2 * settings.fixtures.items.len;
    const post_count_max = setup_posts + phases[0].routes[0].burst + post_area_twice / token_twice;
    return .{
        .phases = phases,
        .drain_index = count,
        .warmup_count = warmup.len,
        .operation_count_max = std.math.cast(u32, @min(post_count_max, settings.attempts_max)) orelse return error.PostBudgetTooLarge,
        .duration_ns = duration,
    };
}

const Participant = struct {
    visit: Visit,
    attempts: [2]u64 = @splat(0),
};

fn prepare_setup(settings: *const Settings, profile: *const Profile, event_count: usize) !Setup {
    const commands: u64 = 2 * @as(u64, @intCast(event_count));
    // Fresh live Operations and delayed scripted Operations need a GET to observe a Result.
    const needs_poll = settings.live != null or settings.completion_delay_ns > 0;
    const minimum_attempts = commands * @as(u64, if (needs_poll) 2 else 1);
    if (settings.attempts_max < minimum_attempts) return error.InsufficientSetupAttempts;
    var routes: [2]Scheduler.Budget = undefined;
    for (&routes, 0..) |*route, index| {
        route.* = for (profile.phases) |phase| {
            const budget = phase.routes[index];
            const rate = if (budget.rate.start != 0) budget.rate.start else budget.rate.end orelse 0;
            if (rate != 0) break .{ .rate = .{ .start = rate }, .burst = budget.burst };
        } else return error.DisabledSetupRoute;
    }
    const policy = &settings.operation_policy;
    const per_command = @as(u128, policy.admission_timeout_ns) + policy.observation_timeout_ns;
    const duration = commands * per_command + 1;
    // Allow the final admitted exchange to report its disposition at the attempt ceiling.
    const settle_ns = @as(u128, @min(policy.attempt_timeout_ns, policy.observation_timeout_ns)) + 1;
    if (duration + settle_ns > std.math.maxInt(u64)) return error.SetupTooLong;
    if (settings.live == null) {
        const last_second = @divFloor(duration + profile.duration_ns - 1, ns_per_s);
        if (@as(u128, @intCast(settings.start_unix)) + last_second > seat.timestamp_max)
            return error.ProfileTooLong;
    }
    return .{
        .routes = routes,
        .duration_ns = @intCast(duration),
        .settle_ns = @intCast(settle_ns),
        .minimum_attempts = minimum_attempts,
    };
}

fn warn_get_sweep(stderr: *Writer, settings: *const Settings, profile: *const Profile, setup: *const Setup) !void {
    const pending = @min(settings.capacity, settings.pending_max orelse settings.capacity);
    const observation_ns = settings.operation_policy.observation_timeout_ns;
    const remaining_attempts = settings.attempts_max - setup.minimum_attempts;
    // Compare against the best possible sustained rate in each phase, with a full burst.
    for (profile.phases[0..profile.drain_index], 1..) |phase, index| {
        const get = phase.routes[1];
        const rate = @max(get.rate.start, get.rate.end orelse get.rate.start);
        const route_attempts = if (rate == 0) 0 else get.burst + @as(u128, rate) * (observation_ns - 1) / ns_per_s;
        const available = @min(route_attempts, remaining_attempts);
        if (available < pending) {
            try stderr.print("warning pending_sweep phase={d} pending={d} get_attempts_at_most={d}" ++
                " observation_ns={d}\n", .{ index, pending, available, observation_ns });
        }
    }
}

fn write_plan(
    stdout: *Writer,
    settings: *const Settings,
    profile: *const Profile,
    setup: *const Setup,
    events: []const seat.Event,
) !void {
    try stdout.print("plan mode={s} model={s} capacity={d} slots={d} max_pending={d}" ++
        " max_unresolved={d} max_attempts={d} inventory=unobserved progress_interval_ns={d}\n", .{
        if (settings.live == null) "scripted" else "live",
        @tagName(settings.model),
        settings.capacity,
        settings.slots,
        settings.pending_max orelse settings.capacity,
        settings.unresolved_max,
        settings.attempts_max,
        settings.progress_interval_ns,
    });
    if (settings.live) |*live| {
        assert(live.authority != null);
        const transport = &live.transport;
        try stdout.print("plan_live origin=redacted credential=unverified_owner_hints" ++
            " connect_timeout_ns={d} warm_connections={d} dns_refresh_ns={d}\n", .{
            transport.connect_timeout_ns, transport.warm_connections, transport.refresh_ns,
        });
    }
    try stdout.print("plan_setup minimum_attempts={d} post_rate={d} post_burst={d} get_rate={d}" ++
        " get_burst={d}\n", .{
        setup.minimum_attempts,     setup.routes[0].rate.start, setup.routes[0].burst,
        setup.routes[1].rate.start, setup.routes[1].burst,
    });
    try write_plan_phases(stdout, profile);
    try write_plan_settings(stdout, settings, events);
}

fn write_plan_phases(stdout: *Writer, profile: *const Profile) !void {
    var elapsed_ns: u64 = 0;
    for (profile.phases, 0..) |phase, index| {
        const post = phase.routes[0];
        const get = phase.routes[1];
        const period = if (index < profile.warmup_count) "warmup" else if (index < profile.drain_index)
            "active"
        else
            "drain";
        try stdout.print("plan_phase period={s} start_ns={d} duration_ns={d} demand={d}..{d}" ++
            " post_rate={d}..{d} post_burst={d} get_rate={d}..{d} get_burst={d}\n", .{
            period,                                     elapsed_ns,                         phase.duration_ns,                    phase.demand.start,
            phase.demand.end orelse phase.demand.start, post.rate.start,                    post.rate.end orelse post.rate.start, post.burst,
            get.rate.start,                             get.rate.end orelse get.rate.start, get.burst,
        });
        elapsed_ns += phase.duration_ns;
    }
}

fn write_plan_settings(stdout: *Writer, settings: *const Settings, events: []const seat.Event) !void {
    const scripted = settings.live == null;
    try stdout.writeAll("plan_settings ");
    try std.json.Stringify.value(.{
        .seed = settings.seed,
        .user_id_offset = settings.user_id_offset,
        .start_unix = if (scripted) settings.start_unix else null,
        .http_delay_ns = if (scripted) settings.http_delay_ns else null,
        .completion_delay_ns = if (scripted) settings.completion_delay_ns else null,
        .entry_weights = settings.preferences.entry_weights,
        .party_weights = settings.preferences.parties,
        .max_class_switches = settings.preferences.class_switches_max,
        .visit = settings.visit_policy,
        .operation = settings.operation_policy,
        .faults = if (scripted) settings.faults.items else null,
    }, .{}, stdout);
    try stdout.writeByte('\n');
    var class_weights = settings.preferences.classes.iterator();
    while (class_weights.next()) |class| {
        try stdout.writeAll("plan_class_weight class=");
        try std.json.Stringify.value(class.key_ptr.*, .{}, stdout);
        try stdout.print(" weight={d}\n", .{class.value_ptr.*});
    }
    assert(events.len == if (scripted) settings.preferences.events.len else 0);
    for (settings.preferences.events, 0..) |weight, index| {
        var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
        const event_id = operation.uuidToString(weight.event_id, &uuid_buffer);
        try stdout.print("plan_event event_id={s} weight={d}", .{ event_id, weight.weight });
        if (!scripted) {
            try stdout.writeByte('\n');
            continue;
        }
        const event = &events[index];
        assert(event.event_id == weight.event_id);
        try stdout.print(" timeout_seconds={d} sale_starts_at={d} sale_ends_at={d}\n", .{
            event.timeout_seconds, event.sale_window.starts_at, event.sale_window.ends_at,
        });
        for (event.classes) |*class| {
            try stdout.print("planned_capacity event_id={s} class=", .{event_id});
            try std.json.Stringify.value(class.tag.slice(), .{}, stdout);
            try stdout.print(" total={d}\n", .{class.total});
        }
    }
}

/// Mirrors one console stream into the shared run log.
const RunStream = struct {
    writer: Writer,
    console: ?*Writer,
    log: *std.Io.File.Writer,

    fn init(buffer: []u8, console: *Writer, log: *std.Io.File.Writer) RunStream {
        return .{
            .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain, .flush = flush } },
            .console = console,
            .log = log,
        };
    }

    fn drain(writer: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const stream: *RunStream = @fieldParentPtr("writer", writer);
        const buffered = writer.buffered();
        if (buffered.len > 0) {
            writer.end = 0;
            try stream.write(buffered);
            return 0;
        }
        // The next call resumes at the first byte after this slice, including splats.
        const slices = data[0 .. data.len - @intFromBool(splat == 0)];
        for (slices) |bytes| {
            if (bytes.len == 0) continue;
            try stream.write(bytes);
            return bytes.len;
        }
        unreachable;
    }

    fn write(stream: *RunStream, bytes: []const u8) Writer.Error!void {
        // Preserve streamed output even when the console disappears.
        if (stream.log.err != null) return error.WriteFailed;
        try stream.log.interface.writeAll(bytes);
        if (stream.console) |console| try console.writeAll(bytes);
    }

    fn flush(writer: *Writer) Writer.Error!void {
        const stream: *RunStream = @fieldParentPtr("writer", writer);
        try Writer.defaultFlush(writer);
        if (stream.console) |console| try console.flush();
    }
};

/// Owns the private settings, recovery records, and log for one run.
const RunFiles = struct {
    const Io = std.Io;
    const Dir = Io.Dir;
    const File = Io.File;

    const default_parent = ".";
    const directory_permissions: File.Permissions = .fromMode(0o700);
    const file_permissions: File.Permissions = .fromMode(0o600);

    io: Io,
    allocator: Allocator,
    dir: Dir,
    recovery: File,
    log: File,
    recorded: std.AutoHashMapUnmanaged(u128, void) = .empty,
    recovery_write_error: ?anyerror = null,

    fn create(io: Io, allocator: Allocator, parent_path: []const u8) !RunFiles {
        const parent = try Dir.cwd().createDirPathOpen(io, parent_path, .{
            .permissions = directory_permissions,
        });
        defer parent.close(io);
        const dir = try create_run_dir(io, parent);
        errdefer dir.close(io);
        const recovery = try dir.createFile(io, "recovery.jsonl", .{
            .exclusive = true,
            .permissions = file_permissions,
        });
        errdefer recovery.close(io);
        const log = try dir.createFile(io, "run.log", .{
            .exclusive = true,
            .permissions = file_permissions,
        });
        return .{ .io = io, .allocator = allocator, .dir = dir, .recovery = recovery, .log = log };
    }

    fn create_run_dir(io: Io, parent: Dir) !Dir {
        for (0..16) |_| {
            var nonce: [16]u8 = undefined;
            io.random(&nonce);
            const hex = std.fmt.bytesToHex(nonce, .lower);
            const name = "run-" ++ hex;
            parent.createDir(io, name, directory_permissions) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            return parent.openDir(io, name, .{ .follow_symlinks = false });
        }
        return error.RunDirectoryCollision;
    }

    fn deinit(files: *RunFiles) void {
        files.recorded.deinit(files.allocator);
        files.log.close(files.io);
        files.recovery.close(files.io);
        files.dir.close(files.io);
    }

    fn write_settings(files: *const RunFiles, snapshot: *const RunSettings) !void {
        var output = try files.dir.createFileAtomic(files.io, "settings.json", .{
            .permissions = file_permissions,
            .replace = true,
        });
        defer output.deinit(files.io);
        var buffer: [4096]u8 = undefined;
        var writer = output.file.writerStreaming(files.io, &buffer);
        std.json.Stringify.value(snapshot, .{ .whitespace = .indent_2 }, &writer.interface) catch
            return writer.err orelse error.WriteFailed;
        writer.interface.writeByte('\n') catch return writer.err orelse error.WriteFailed;
        try writer.flush();
        try output.file.sync(files.io);
        try output.replace(files.io);
    }

    fn write_recovery(context: *anyopaque, record: *const Visit.RecoveryRecord) !void {
        const files: *RunFiles = @ptrCast(@alignCast(context));
        if (files.recorded.contains(record.uuid)) return;
        if (files.recovery_write_error) |err| return err;
        try files.recorded.ensureUnusedCapacity(files.allocator, 1);

        const encoder = std.base64.standard.Encoder;
        const encoded = try files.allocator.alloc(u8, encoder.calcSize(record.request.len));
        defer files.allocator.free(encoded);
        var uuid: [operation.uuid_string_size]u8 = undefined;
        var line: Io.Writer.Allocating = .init(files.allocator);
        defer line.deinit();
        try std.json.Stringify.value(.{
            .operation_id = operation.uuidToString(record.uuid, &uuid),
            .original_input_base64 = encoder.encode(encoded, record.request),
            .credential_ref = record.credential_ref,
            .tenant = record.tenant,
            .participant_id = record.participant_id,
            .visit = record.visit_number,
            .started_at_ns = record.started_at,
            .first_post_at_ns = record.first_post_at,
            .recorded_at_ns = record.recorded_at,
            .disposition = @as([]const u8, if (record.reason == .invalid_result)
                "invalid_result"
            else
                "delivery_unresolved"),
            .reason = switch (record.reason) {
                .invalid_result, .run_error => |err| @errorName(err),
                .delivery => |reason| @tagName(reason),
            },
            .status = switch (record.reason) {
                .delivery => |reason| switch (reason) {
                    .rejected, .unexpected_status => |status| status,
                    else => @as(?u16, null),
                },
                else => null,
            },
            .detail = if (record.reason == .delivery and record.reason.delivery == .invalid_view)
                @errorName(record.reason.delivery.invalid_view)
            else
                null,
        }, .{}, &line.writer);
        try line.writer.writeByte('\n');
        files.recovery.writeStreamingAll(files.io, line.written()) catch |err| {
            // A short write may have left a partial final line. Preserve the preceding records.
            files.recovery_write_error = err;
            return err;
        };
        files.recorded.putAssumeCapacityNoClobber(record.uuid, {});
        try files.recovery.sync(files.io);
    }

    fn finish(files: *const RunFiles) !void {
        try files.recovery.sync(files.io);
    }
};

const RunSettings = struct {
    started_at_unix_ms: i64,
    settings: *const Settings,
    profile: *const Profile,
    setup: *const Setup,
    events: []const seat.Event,
    observations: []const Preflight.Observation = &.{},
    warmup: ?Warmup = null,

    const Warmup = struct {
        at_ns: http.Time,
        totals: Totals,
        inventory: []const [seat.class_count_max]u32,
    };

    pub fn jsonStringify(snapshot: *const RunSettings, json: *std.json.Stringify) !void {
        const settings = snapshot.settings;
        const profile = snapshot.profile;
        try json.beginObject();
        const controls = .{
            .version = @as(u32, 3),
            .mode = if (settings.live == null) "scripted" else "live",
            .started_at_unix_ms = snapshot.started_at_unix_ms,
            .zig_version = builtin.zig_version_string,
            .seed = settings.seed,
            .participant_offset = settings.user_id_offset,
            .start_unix = if (settings.live == null) settings.start_unix else null,
            .model = settings.model,
            .capacity = settings.capacity,
            .slots = settings.slots,
            .max_pending = settings.pending_max orelse settings.capacity,
            .max_unresolved = settings.unresolved_max,
            .max_attempts = settings.attempts_max,
            .progress_interval_ns = settings.progress_interval_ns,
            .http_delay_ns = settings.http_delay_ns,
            .completion_delay_ns = settings.completion_delay_ns,
            .phases = profile.phases,
            .warmup_phase_count = profile.warmup_count,
            .drain_index = profile.drain_index,
            .operation_count_max = profile.operation_count_max,
            .setup = snapshot.setup,
            .visit_policy = &settings.visit_policy,
            .operation_policy = &settings.operation_policy,
            .faults = settings.faults.items,
            .entry_weights = settings.preferences.entry_weights,
            .party_weights = settings.preferences.parties,
            .max_class_switches = settings.preferences.class_switches_max,
        };
        inline for (@typeInfo(@TypeOf(controls)).@"struct".field_names) |name| {
            try json.objectField(name);
            try json.write(@field(controls, name));
        }
        if (settings.live) |*live| {
            try json.objectField("live_transport");
            try json.write(live.transport);
            try json.objectField("event_allowlist");
            try json.beginArray();
            for (settings.preferences.events) |weight| {
                var uuid: [operation.uuid_string_size]u8 = undefined;
                try json.write(.{
                    .event_id = operation.uuidToString(weight.event_id, &uuid),
                    .weight = weight.weight,
                });
            }
            try json.endArray();
        }
        try json.objectField("class_weights");
        try json.beginObject();
        var weights = settings.preferences.classes.iterator();
        while (weights.next()) |entry| {
            try json.objectField(entry.key_ptr.*);
            try json.write(entry.value_ptr.*);
        }
        try json.endObject();
        try snapshot.write_inventory(json);
        try json.endObject();
    }

    fn write_inventory(snapshot: *const RunSettings, json: *std.json.Stringify) !void {
        try json.objectField("configured_events");
        try json.beginArray();
        for (snapshot.events, 0..) |*event, index| {
            var uuid: [operation.uuid_string_size]u8 = undefined;
            try json.write(.{
                .event_id = operation.uuidToString(event.event_id, &uuid),
                .weight = snapshot.settings.preferences.events[index].weight,
                .timeout_seconds = event.timeout_seconds,
                .sale_window = event.sale_window,
                .classes = inventory_classes(event.classes, null),
            });
        }
        try json.endArray();
        try json.objectField("starting_inventory");
        try json.beginArray();
        for (snapshot.observations) |*observation| {
            var uuid: [operation.uuid_string_size]u8 = undefined;
            var classes = inventory_classes(observation.classes[0..observation.class_count], null);
            classes.observed = observation.observed_at_unix != null;
            try json.write(.{
                .event_id = operation.uuidToString(observation.event_id, &uuid),
                .timeout_seconds = observation.timeout_seconds,
                .sale_window = observation.sale_window,
                .details_observed_at_unix = observation.details_observed_at_unix,
                .observed_at_unix = observation.observed_at_unix,
                .classes = classes,
            });
        }
        try json.endArray();
        try json.objectField("warmup");
        const warmup = snapshot.warmup orelse return json.write(null);
        try json.beginObject();
        try json.objectField("at_ns");
        try json.write(warmup.at_ns);
        try json.objectField("totals");
        try json.write(warmup.totals);
        try json.objectField("inventory");
        try json.beginArray();
        for (snapshot.events, warmup.inventory) |*event, *available| {
            var uuid: [operation.uuid_string_size]u8 = undefined;
            try json.write(.{
                .event_id = operation.uuidToString(event.event_id, &uuid),
                .classes = inventory_classes(event.classes, available),
            });
        }
        try json.endArray();
        try json.endObject();
    }
};

fn InventoryClasses(comptime Class: type) type {
    return struct {
        classes: []const Class,
        available: ?*const [seat.class_count_max]u32,
        observed: bool = true,

        pub fn jsonStringify(inventory: @This(), json: *std.json.Stringify) !void {
            try json.beginArray();
            for (inventory.classes, 0..) |*class, index| {
                const available: ?u32 = if (@hasField(Class, "available"))
                    if (inventory.observed) class.available else null
                else if (inventory.available) |counts|
                    counts[index]
                else
                    null;
                try json.write(.{
                    .class = class.tag.slice(),
                    .total = class.total,
                    .available = available,
                });
            }
            try json.endArray();
        }
    };
}

fn inventory_classes(
    classes: anytype,
    available: ?*const [seat.class_count_max]u32,
) InventoryClasses(@typeInfo(@TypeOf(classes)).pointer.child) {
    return .{ .classes = classes, .available = available };
}

const Progress = struct {
    output: Output,
    started: bool = false,
    recovery_count: usize = 0,
    started_at: http.Time = 0,
    elapsed_ns: http.Time = 0,
    phase: enum { startup, preflight, warmup, active, drain } = .startup,
    phase_index: usize = 0,
    stop_reason: Scheduler.StopReason = .profile_complete,
    setup_posts: u64 = 0,
    setup_gets: u64 = 0,
    posts: u64 = 0,
    gets: u64 = 0,
    active_eventgoers: u32 = 0,
    visits_ended: u64 = 0,
    visits_interrupted: u64 = 0,
    pending: u32 = 0,
    reservations: u64 = 0,
    confirmed: u64 = 0,
    abandonments: u64 = 0,
    failures: u64 = 0,
    missed: u64 = 0,
    unresolved: u64 = 0,
    peak_participants: u32 = 0,
    peak_slots: u32 = 0,
    peak_pending: u32 = 0,
    stdout_failed: bool = false,

    fn observe_preflight(
        context: *anyopaque,
        scheduler: *const Scheduler,
        event: Scheduler.Observation,
    ) !void {
        const self: *Progress = @ptrCast(@alignCast(context));
        if (event == .phase) {
            if (scheduler.stop_reason == .interrupted) {
                self.capture(scheduler, scheduler.phase_start);
                try self.line("drain");
            }
            return;
        }
        self.capture(scheduler, event.progress);
        try self.line("progress");
    }

    fn capture(self: *Progress, scheduler: *const Scheduler, now: http.Time) void {
        const workload = scheduler.config.workload.?;
        self.elapsed_ns = now - self.started_at;
        self.stop_reason = scheduler.stop_reason;
        self.posts = self.setup_posts + scheduler.routes[0].stats.dispatched;
        self.gets = self.setup_gets + scheduler.routes[1].stats.dispatched;
        assert(self.posts + self.gets == workload.attempts);
        self.pending = workload.pending;
        self.unresolved = workload.unresolved;
        self.peak_pending = workload.peak_pending;
        self.peak_slots = @max(self.peak_slots, @as(u32, @intCast(scheduler.stats.peak_in_flight)));
        if (self.phase == .preflight) return;
        self.active_eventgoers = @intCast(scheduler.stats.active);
        self.peak_participants = @intCast(scheduler.stats.peak_active);
        self.missed = scheduler.missed_at(now);
    }

    fn end_visit(self: *Progress, visit: *const Visit, event: *const Scheduler.Event) void {
        self.visits_ended += 1;
        self.abandonments += @intFromBool(visit.abandoned_reservation);
        switch (visit.outcome.?) {
            .confirmed => self.confirmed += 1,
            .shutdown => self.visits_interrupted += 1,
            .invalid_result => self.failures += 1,
            .operation_stopped => |stop| {
                if (event.draining and (stop.reason == .shutdown or stop.reason == .unsent)) {
                    self.visits_interrupted += 1;
                } else {
                    self.failures += 1;
                }
            },
            else => {},
        }
    }

    fn line(self: *Progress, label: []const u8) !void {
        errdefer self.stdout_failed = true;
        const stdout = self.output.stdout;
        try self.write_counts(label);
        try stdout.print(" unresolved={d}", .{self.unresolved});
        if (self.stop_reason != .interrupted) {
            try stdout.print(" stop_reason={s}", .{@tagName(self.stop_reason)});
        }
        try stdout.writeByte('\n');
        try stdout.flush();
    }

    fn write_counts(self: *const Progress, label: []const u8) !void {
        try self.output.stdout.print("{s} phase={s} phase_index={d} elapsed_ns={d}" ++
            " active_eventgoers={d} visits_ended={d} visits_interrupted={d} pending_operations={d}" ++
            " posts={d} gets={d} reservations={d} confirmed={d} abandonments={d} failures={d}" ++
            " missed={d}", .{
            label,                  @tagName(self.phase), self.phase_index,        self.elapsed_ns,
            self.active_eventgoers, self.visits_ended,    self.visits_interrupted, self.pending,
            self.posts,             self.gets,            self.reservations,       self.confirmed,
            self.abandonments,      self.failures,        self.missed,
        });
    }

    fn write_final(self: *Progress, failure: ?anyerror, interrupted: bool) !void {
        self.active_eventgoers = 0;
        self.pending = 0;
        const stdout = self.output.stdout;
        const status = if (failure != null) "final status=failed" else if (interrupted)
            "final status=interrupted"
        else
            "final status=completed";
        try self.write_counts(status);
        try stdout.print(" peak_participants={d} peak_slots={d} peak_pending={d}" ++
            " attempts={d} unresolved={d} stop_reason={s}\n", .{
            self.peak_participants, self.peak_slots, self.peak_pending, self.posts + self.gets,
            self.recovery_count,
            if (interrupted) "interrupted" else if (failure) |err|
                @errorName(err)
            else
                @tagName(self.stop_reason),
        });
        try stdout.flush();
    }
};

const RunTarget = struct {
    clock: PendingOperation.ClockAnchor,
    submission_url: []const u8,
    tenant: []const u8,
    credential_ref: []const u8,
    headers: []const std.http.Header = &.{},
    operation_ids: OperationIdSource,
    token_deadline: ?std.Io.Timestamp = null,
};

fn run_live(
    allocator: Allocator,
    snapshot: *RunSettings,
    files: *RunFiles,
    progress: *Progress,
    options: *const RunOptions,
    owner: *const UnverifiedOwnerHints,
) !void {
    const live = &snapshot.settings.live.?;
    const runtime = options.live_runtime.?;
    const io = runtime.io();
    try options.check();
    const url = try std.fmt.allocPrint(allocator, "https://{s}/operations", .{live.authority.?});
    defer allocator.free(url);
    const authorization = try std.fmt.allocPrint(allocator, "Bearer {s}", .{owner.token});
    defer {
        std.crypto.secureZero(u8, authorization);
        allocator.free(authorization);
    }
    var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
    try io.randomSecure(&seed);
    var random: std.Random.DefaultCsprng = .init(seed);
    std.crypto.secureZero(u8, &seed);
    try progress.line("preparation status=started");
    var backend = try http.Backend.network(allocator, snapshot.settings.slots, runtime);
    defer backend.deinit();
    defer backend.close();
    if (options.configure_live_backend) |configure| try configure(&backend);
    try options.check();
    try prepare_live(io, &backend, url, live.transport, options);
    // If the host suspends between reads, the UTC conversion can only move a cutoff earlier.
    const monotonic = backend.now();
    const now = std.Io.Clock.real.now(files.io);
    try check_lifetime(now, owner.claims.deadline, snapshot.profile.duration_ns);
    try run_workload(allocator, snapshot, files, progress, options, &backend, null, &.{
        .clock = .{ .unix_ns = now.nanoseconds, .monotonic = monotonic },
        .submission_url = url,
        .tenant = owner.claims.subject(),
        .headers = &.{
            .{ .name = "authorization", .value = authorization },
            .{ .name = "content-type", .value = "application/json" },
        },
        .credential_ref = "live-owner",
        .operation_ids = .{ .random = random.random() },
        .token_deadline = owner.claims.deadline,
    });
}

fn prepare_live(
    io: std.Io,
    backend: *http.Backend,
    url: []const u8,
    transport: http.Backend.PrepareOptions,
    options: *const RunOptions,
) !void {
    const interrupt = options.interrupt orelse return backend.prepare(url, transport);
    const Result = union(enum) { prepared: anyerror!void, interrupted: std.Io.Cancelable!void };
    var results: [2]Result = undefined;
    var select: std.Io.Select(Result) = .init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.prepared, http.Backend.prepare, .{ backend, url, transport });
    try select.concurrent(.interrupted, wait_for_interrupt, .{ io, interrupt });
    switch (try select.await()) {
        .prepared => |result| {
            try options.check();
            try result;
        },
        .interrupted => |result| {
            try result;
            return error.Interrupted;
        },
    }
}

fn wait_for_interrupt(io: std.Io, interrupt: http.InterruptSource) std.Io.Cancelable!void {
    while (interrupt() == .none) try io.sleep(.fromMilliseconds(10), .awake);
}

fn run_scripted(
    allocator: Allocator,
    snapshot: *RunSettings,
    files: *RunFiles,
    progress: *Progress,
    options: *const RunOptions,
) !void {
    try options.check();
    const settings = snapshot.settings;
    const events = snapshot.events;
    assert(events.len > 0);
    var peer = try simulator.VirtualOperations.init(allocator, &.{
        .submission_url = submission_url,
        .tenant = tenant,
        .events = events,
        .epoch_seconds = settings.start_unix,
        .operation_count_max = snapshot.profile.operation_count_max,
        .reply_delay_ns = settings.http_delay_ns,
        .terminal_delay_ns = settings.completion_delay_ns,
        .faults = settings.faults.items,
    });
    defer peer.deinit();
    var backend = try http.Backend.scripted_provider(allocator, settings.slots, options.peer orelse
        peer.reply_provider());
    defer {
        backend.close();
        backend.deinit();
    }
    try run_workload(allocator, snapshot, files, progress, options, &backend, &peer, &.{
        .clock = .{ .unix_ns = @as(i96, settings.start_unix) * ns_per_s, .monotonic = 0 },
        .submission_url = submission_url,
        .tenant = tenant,
        .credential_ref = credential_ref,
        .operation_ids = .scripted,
    });
}

fn run_workload(
    allocator: Allocator,
    snapshot: *RunSettings,
    files: *RunFiles,
    progress: *Progress,
    options: *const RunOptions,
    backend: *http.Backend,
    peer: ?*VirtualOperations,
    target: *const RunTarget,
) !void {
    const settings = snapshot.settings;
    assert((peer == null) == (settings.live != null));
    const event_count = settings.preferences.events.len;
    var workload: Scheduler.Workload = .{
        .pending_max = settings.pending_max orelse settings.capacity,
        .unresolved_max = settings.unresolved_max,
        .attempts_max = settings.attempts_max,
        .on_drain_budget = options.on_drain_budget,
    };
    var observations: [seat.events_count_max]Preflight.Observation = undefined;
    progress.started_at = backend.now();
    var observer: Scheduler.Observer = .{
        .context = progress,
        .interval_ns = settings.progress_interval_ns,
        .next_at = progress.started_at + settings.progress_interval_ns,
        .on_event = Progress.observe_preflight,
    };
    const credit = try run_preflight(
        allocator,
        snapshot,
        files,
        observations[0..event_count],
        backend,
        &workload,
        progress,
        &observer,
        options,
        target,
    );
    if (target.token_deadline) |deadline| {
        try check_lifetime(std.Io.Clock.real.now(files.io), deadline, snapshot.profile.duration_ns);
    }
    progress.setup_posts = progress.posts;
    progress.setup_gets = progress.gets;
    try run_profile(allocator, snapshot, files, peer, backend, &workload, &credit, progress, &observer, options, target);
}

fn run_preflight(
    allocator: Allocator,
    snapshot: *RunSettings,
    files: *RunFiles,
    observations: []Preflight.Observation,
    backend: *http.Backend,
    workload: *Scheduler.Workload,
    progress: *Progress,
    observer: *Scheduler.Observer,
    options: *const RunOptions,
    target: *const RunTarget,
) ![2]u128 {
    const settings = snapshot.settings;
    const setup = snapshot.setup;
    for (settings.preferences.events, observations) |*event, *observation| {
        observation.* = .{ .event_id = event.event_id };
    }
    const phases = [_]Scheduler.Phase{
        .{ .duration_ns = setup.duration_ns, .demand = .{ .start = 1 }, .routes = &setup.routes },
        .{ .duration_ns = setup.settle_ns, .demand = .{ .start = 0 }, .routes = &setup.routes },
    };
    var preflight = Preflight.init(allocator, &.{
        .observations = observations,
        .clock = target.clock,
        .submission_url = target.submission_url,
        .tenant = target.tenant,
        .headers = target.headers,
        .operation_ids = target.operation_ids,
        .policy = settings.operation_policy,
        .seed = settings.seed,
    });
    defer preflight.deinit();
    var scheduler = try Scheduler.init(allocator, backend, &.{
        .capacity = 1,
        .response_bytes = operation.output_size_max,
        .model = .closed,
        .phases = &phases,
        .drain_index = 1,
        .workload = workload,
        .keep_backend_open_on_retirement = true,
        .observer = observer,
        .interrupt = options.interrupt,
        .interrupt_drain = if (options.interrupt != null) .{
            .duration_ns = settings.drain_ns,
            .demand = .{ .start = 0 },
            .routes = &settings.drain_routes,
        } else null,
    });
    defer scheduler.deinit();
    progress.phase = .preflight;
    try progress.line("preflight status=started");
    const result = scheduler.run(&preflight);
    progress.capture(&scheduler, backend.now());
    const scheduler_failed = if (result) |_| false else |_| true;
    progress.failures += @intFromBool(scheduler_failed or
        (preflight.failure != null and scheduler.stop_reason != .interrupted));
    try save_preflight_recovery(files, &preflight, &scheduler, backend.now(), result, target.credential_ref);
    const details_count = preflight.checked + @intFromBool(!preflight.reading_details);
    snapshot.observations = observations[0..details_count];
    try files.write_settings(snapshot);
    try result;
    try options.check();

    {
        const stdout = progress.output.stdout;
        errdefer progress.stdout_failed = true;
        assert(progress.posts + progress.gets == workload.attempts);
        try stdout.print("preflight status={s} posts={d} gets={d} attempts={d} unresolved={d}" ++
            " elapsed_ns={d} stop_reason={s}\n", .{
            if (preflight.failure == null) "ready" else "failed",
            progress.posts,
            progress.gets,
            workload.attempts,
            workload.unresolved,
            progress.elapsed_ns,
            @tagName(scheduler.stop_reason),
        });
        for (observations[0..preflight.checked]) |*observation| {
            try write_observation(stdout, observation);
        }
        try stdout.flush();
    }
    if (preflight.failure != null) {
        try write_setup_failure(progress.output.stderr, &preflight);
        try progress.output.stderr.flush();
        return error.PreflightFailed;
    }
    assert(preflight.checked == observations.len);
    return .{ scheduler.route_credit(0), scheduler.route_credit(1) };
}

fn save_preflight_recovery(
    files: *RunFiles,
    preflight: *Preflight,
    scheduler: *const Scheduler,
    now: http.Time,
    result: anyerror!void,
    run_credential_ref: []const u8,
) !void {
    if (preflight.needs_recovery()) {
        const reason: Visit.RecoveryRecord.Reason = switch (preflight.failure.?) {
            .stopped => |stop| .{ .delivery = stop.reason },
            .invalid_result => |err| .{ .invalid_result = err },
            else => unreachable,
        };
        const record = Visit.RecoveryRecord.init(&preflight.pending.?, run_credential_ref, now, reason, null);
        try RunFiles.write_recovery(files, &record);
    } else if (result) |_| {} else |err| {
        const pending = if (preflight.pending) |*value| value else return;
        const record = Visit.RecoveryRecord.interrupted(
            pending,
            run_credential_ref,
            now,
            scheduler.interrupted_post_at(0),
            err,
        ) orelse return;
        try RunFiles.write_recovery(files, &record);
    }
}

fn write_observation(stdout: *Writer, observation: *const Preflight.Observation) !void {
    var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
    const id = operation.uuidToString(observation.event_id, &uuid_buffer);
    try stdout.print("initial_event event_id={s} state=ready timeout_seconds={d} sale_starts_at={d}" ++
        " sale_ends_at={d} observed_at_unix={d}\n", .{
        id,                              observation.timeout_seconds,    observation.sale_window.starts_at,
        observation.sale_window.ends_at, observation.observed_at_unix.?,
    });
    for (observation.classes[0..observation.class_count]) |*class| {
        try stdout.print("initial_inventory event_id={s} class=", .{id});
        try std.json.Stringify.value(class.tag.slice(), .{}, stdout);
        try stdout.print(" available={d} total={d}\n", .{ class.available, class.total });
    }
}

fn write_setup_failure(stderr: *Writer, preflight: *const Preflight) !void {
    const command = preflight.command();
    var event_buffer: [operation.uuid_string_size]u8 = undefined;
    const event_id = operation.uuidToString(seat.command_event_id(&command).?, &event_buffer);
    const failure = preflight.failure.?;
    const reason = switch (failure) {
        .not_ready => "event_not_ready",
        .invalid_result => |err| @errorName(err),
        .operation_failed => |code| @tagName(code),
        .stopped => |stop| @tagName(stop.reason),
        .shutdown => "shutdown",
    };
    try stderr.print("preflight_failure event_id={s} command={s} reason={s}", .{
        event_id, @tagName(command), reason,
    });
    switch (failure) {
        .not_ready => |state| try stderr.print(" state={s}", .{@tagName(state)}),
        .stopped => |stop| switch (stop.reason) {
            .rejected, .unexpected_status => |status| try stderr.print(" status={d}", .{status}),
            .invalid_view => |err| try stderr.print(" detail={s}", .{@errorName(err)}),
            else => {},
        },
        else => {},
    }
    try stderr.writeByte('\n');
}

fn run_profile(
    allocator: Allocator,
    snapshot: *RunSettings,
    files: *RunFiles,
    peer: ?*VirtualOperations,
    backend: *http.Backend,
    workload: *Scheduler.Workload,
    credit: *const [2]u128,
    progress: *Progress,
    observer: *Scheduler.Observer,
    options: *const RunOptions,
    target: *const RunTarget,
) !void {
    const setup_attempts = workload.attempts;
    const settings = snapshot.settings;
    const profile = snapshot.profile;
    const participants = try allocator.alloc(Participant, settings.capacity);
    defer allocator.free(participants);
    var initialized: usize = 0;
    defer for (participants[0..initialized]) |*participant| participant.visit.deinit();
    for (participants, 0..) |*participant, id| {
        try options.check();
        try init_participant(allocator, settings, id, participant, files, target);
        initialized += 1;
    }
    const inventory = try allocator.alloc([seat.class_count_max]u32, if (profile.warmup_count > 0)
        snapshot.events.len
    else
        0);
    defer allocator.free(inventory);
    var report: Report = .{
        .participants = participants,
        .peer = peer,
        .warmup_count = profile.warmup_count,
        .warmup_inventory = inventory,
        .progress = progress,
        .snapshot = snapshot,
        .files = files,
    };
    observer.context = &report;
    observer.on_event = Report.observe;
    var scheduler = try Scheduler.init(allocator, backend, &.{
        .capacity = settings.capacity,
        .response_bytes = operation.output_size_max,
        .model = settings.model,
        .phases = profile.phases,
        .drain_index = profile.drain_index,
        .workload = workload,
        .initial_route_credit = credit,
        .observer = observer,
        .interrupt = options.interrupt,
    });
    defer scheduler.deinit();
    const result = scheduler.run(&report);
    progress.capture(&scheduler, backend.now());
    result catch |err| {
        var recovery_error: ?anyerror = null;
        for (participants, 0..) |*participant, id| {
            const abandoned = participant.visit.recover_after_error(
                backend.now(),
                scheduler.interrupted_post_at(id),
                err,
            ) catch |save_error| {
                recovery_error = save_error;
                continue;
            };
            progress.abandonments += @intFromBool(abandoned);
        }
        try report.persist_warmup();
        const interrupted = scheduler.stats.arrivals - progress.visits_ended;
        progress.visits_ended += interrupted;
        progress.visits_interrupted += interrupted;
        progress.failures += 1;
        return recovery_error orelse err;
    };
    try report.write_warmup();
    const totals = report.totals(&scheduler);
    assert(totals.outcomes == totals.arrivals);
    assert(setup_attempts + totals.posts + totals.gets == workload.attempts);
    assert(files.recorded.count() == workload.unresolved);
    errdefer progress.stdout_failed = true;
    try totals.since(&report.warmup).write(progress.output.stdout, "active");
}

fn init_participant(
    allocator: Allocator,
    settings: *const Settings,
    id: usize,
    participant: *Participant,
    files: *RunFiles,
    target: *const RunTarget,
) !void {
    participant.* = .{ .visit = try Visit.init(allocator, &.{
        .id = id,
        .seed = settings.seed,
        .user_id_offset = settings.user_id_offset,
        .clock = target.clock,
        .operation_ids = target.operation_ids,
        .submission_url = target.submission_url,
        .tenant = target.tenant,
        .headers = target.headers,
        .credential_ref = target.credential_ref,
        .preferences = settings.preferences,
        .visit_policy = settings.visit_policy,
        .repeat_visits = true,
        .idle_between_visits = settings.model == .closed,
        .recovery_sink = .{ .context = files, .write = RunFiles.write_recovery },
        .policy = settings.operation_policy,
    }) };
}

const Report = struct {
    participants: []Participant,
    peer: ?*VirtualOperations,
    warmup_count: usize,
    warmup_inventory: [][seat.class_count_max]u32,
    progress: *Progress,
    snapshot: *const RunSettings,
    files: *RunFiles,
    warmup: Totals = .{},
    warmup_at_ns: http.Time = undefined,
    warmup_pending: bool = false,
    warmup_captured: bool = false,
    warmup_persisted: bool = false,

    fn observe(context: *anyopaque, scheduler: *const Scheduler, event: Scheduler.Observation) !void {
        const self: *Report = @ptrCast(@alignCast(context));
        const progress = self.progress;
        switch (event) {
            .progress => |now| {
                progress.capture(scheduler, now);
                try progress.line("progress");
            },
            .phase => {
                self.capture_warmup(scheduler);
                progress.phase_index = scheduler.phase_index + 1;
                progress.phase = if (scheduler.phase_index >= self.snapshot.profile.drain_index)
                    .drain
                else if (scheduler.phase_index < self.warmup_count)
                    .warmup
                else
                    .active;
                progress.capture(scheduler, scheduler.phase_start);
                try progress.line(if (progress.phase == .drain) "drain" else "phase");
            },
        }
    }

    fn capture_warmup(self: *Report, scheduler: *const Scheduler) void {
        if (self.warmup_count == 0) return;
        if (scheduler.phase_index < self.warmup_count or self.warmup_captured) return;
        self.warmup = self.totals(scheduler);
        self.warmup_at_ns = scheduler.phase_start;
        self.warmup_captured = true;
        self.warmup_pending = true;
        const peer = self.peer orelse return;
        const inventory = peer.inventory(scheduler.phase_start);
        for (peer.options.events, inventory, self.warmup_inventory) |*event, *available, *saved| {
            const count = event.classes.len;
            @memcpy(saved[0..count], available[0..count]);
        }
    }

    fn write_warmup(self: *Report) !void {
        if (!self.warmup_pending) return;
        try self.persist_warmup();
        const stdout = self.progress.output.stdout;
        errdefer self.progress.stdout_failed = true;
        try self.warmup.write(stdout, "warmup");
        for (self.snapshot.events, self.warmup_inventory) |*event, *available| {
            var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
            const event_id = operation.uuidToString(event.event_id, &uuid_buffer);
            for (event.classes, available[0..event.classes.len]) |*class, count| {
                try stdout.print("warmup_inventory event_id={s} class=", .{event_id});
                try std.json.Stringify.value(class.tag.slice(), .{}, stdout);
                try stdout.print(" available={d} total={d}\n", .{ count, class.total });
            }
        }
        self.warmup_pending = false;
    }

    fn persist_warmup(self: *Report) !void {
        if (!self.warmup_captured or self.warmup_persisted) return;
        var snapshot = self.snapshot.*;
        snapshot.warmup = .{
            .at_ns = self.warmup_at_ns,
            .totals = self.warmup,
            .inventory = self.warmup_inventory,
        };
        try self.files.write_settings(&snapshot);
        self.warmup_persisted = true;
    }

    pub fn step(self: *Report, event: *const Scheduler.Event) !Scheduler.Action {
        const participant = &self.participants[event.id];
        const visit = &participant.visit;
        const had_outcome = event.kind != .arrival and visit.outcome != null;
        const had_reservation = event.kind != .arrival and visit.reservation_active_until != null;
        switch (event.kind) {
            .arrival => participant.attempts = @splat(0),
            .completion => |completion| participant.attempts[completion.route] += 1,
            else => {},
        }
        const action = try visit.step(event);
        self.progress.reservations += @intFromBool(!had_reservation and
            visit.reservation_active_until != null);
        const ended = !had_outcome and visit.outcome != null;
        if (ended) {
            self.progress.end_visit(visit, event);
        }
        try self.write_warmup();
        if (ended) {
            write_outcome(
                self.progress.output.stdout,
                visit,
                &participant.attempts,
                if (event.phase_index < self.warmup_count) "warmup" else "active",
            ) catch |err| {
                self.progress.stdout_failed = true;
                return err;
            };
            const outcome = visit.outcome.?;
            if (outcome == .operation_stopped and
                outcome.operation_stopped.reason == .authentication_failed)
            {
                // A single credential is shared by every Eventgoer.
                return error.AuthenticationFailed;
            }
        }
        return action;
    }

    fn totals(self: *const Report, scheduler: *const Scheduler) Totals {
        return .{
            .arrivals = scheduler.stats.arrivals,
            .missed = scheduler.stats.missed,
            .posts = scheduler.routes[0].stats.dispatched,
            .gets = scheduler.routes[1].stats.dispatched,
            .outcomes = self.progress.visits_ended,
            .confirmed = self.progress.confirmed,
        };
    }
};

const Totals = struct {
    arrivals: u64 = 0,
    missed: u64 = 0,
    posts: u64 = 0,
    gets: u64 = 0,
    outcomes: u64 = 0,
    confirmed: u64 = 0,

    fn since(totals: *const Totals, earlier: *const Totals) Totals {
        return .{
            .arrivals = totals.arrivals - earlier.arrivals,
            .missed = totals.missed - earlier.missed,
            .posts = totals.posts - earlier.posts,
            .gets = totals.gets - earlier.gets,
            .outcomes = totals.outcomes - earlier.outcomes,
            .confirmed = totals.confirmed - earlier.confirmed,
        };
    }

    fn write(totals: *const Totals, stdout: *Writer, label: []const u8) !void {
        try stdout.print("{s} arrivals={d} missed={d} posts={d} gets={d} outcomes={d} confirmed={d}\n", .{
            label,           totals.arrivals,  totals.missed, totals.posts, totals.gets,
            totals.outcomes, totals.confirmed,
        });
    }
};

fn write_outcome(
    stdout: *Writer,
    visit: *const Visit,
    attempts: *const [2]u64,
    period: []const u8,
) !void {
    assert(visit.outcome != null);
    const outcome = visit.outcome.?;
    var uuid_buffer: [operation.uuid_string_size]u8 = undefined;
    try stdout.print("outcome={s} user_id={d} event_id={s} class=", .{
        @tagName(outcome),
        visit.user_id,
        if (visit.event_id) |id| operation.uuidToString(id, &uuid_buffer) else "null",
    });
    try std.json.Stringify.value(visit.selected_class(), .{}, stdout);
    try stdout.print(" operations={d} posts={d} gets={d}", .{
        visit.operations_finished, attempts[0], attempts[1],
    });
    try stdout.print(" visit={d} entry={s} contentions={d} quantity=", .{
        visit.number,
        @tagName(visit.entry),
        visit.contentions,
    });
    try std.json.Stringify.value(visit.quantity, .{}, stdout);
    try stdout.print(" period={s}", .{period});
    assert(visit.dispositions.items.len == visit.operations_finished);
    try stdout.writeAll(" dispositions=");
    for (visit.dispositions.items, 0..) |disposition, index| {
        if (index > 0) try stdout.writeByte(',');
        try stdout.writeAll(@tagName(disposition));
    }
    if (visit.late_reserve_success) try stdout.writeAll(" late_reserve_success=true");
    switch (outcome) {
        .confirmed => |id| try stdout.print(" confirmation_id={s}", .{
            operation.uuidToString(id, &uuid_buffer),
        }),
        .operation_failed => |code| try stdout.print(" code={s}", .{@tagName(code)}),
        .invalid_result => |err| try stdout.print(" reason={s}", .{@errorName(err)}),
        .operation_stopped => |stop| try stdout.print(" reason={s} unresolved={}", .{
            @tagName(stop.reason),
            stop.unresolved,
        }),
        else => {},
    }
    try stdout.writeByte('\n');
}
