//! Runs one shell command in a session and process group of its own, with all
//! output in a file. A worker starts it, watches time, cancellation and output
//! size, and ends the whole group when needed. The main thread only changes
//! what the worker looks at.

const Process = @This();

const std = @import("std");
const c = @import("../../runtime/contracts.zig");
const util = @import("../../base/util.zig");
const child = @import("../../base/child.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const grace_ms = 1500;
pub const default_max_output_bytes: u64 = 5 << 30;
const max_poll_ms = 50;

pub const Why = enum(u8) { none, canceled, timeout, stopped, output_limit };

pub const Exit = struct {
    code: i32,
    signal: ?u8 = null,
    why: Why = .none,
    /// The program never started.
    failed: ?[]const u8 = null,
};

pub const Options = struct {
    /// argv[0] is an absolute path.
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    /// Created by the worker, mode 0600.
    output: []const u8,
    /// Milliseconds from now.
    timeout_ms: u64,
    /// Terminate the process group if the output file grows past this size.
    max_output_bytes: u64 = default_max_output_bytes,
    cancel: *const c.Cancel,
    /// Called on the main thread at the deadline, instead of ending the
    /// process. The receiver calls `extend` or `stop`.
    on_deadline: ?c.Runtime.Cont = null,
    /// Main thread, once `pid` is known.
    on_started: ?c.Runtime.Cont = null,
};

rt: *c.Runtime,
/// Holds the options and lives until the end was reported.
arena: std.heap.ArenaAllocator,
o: Options,
pid: std.atomic.Value(i32) = .init(0),
cancel: std.atomic.Value(*const c.Cancel),
/// Monotonic.
deadline_ms: std.atomic.Value(i64),
request: std.atomic.Value(u8) = .init(0),
exit: Exit = .{ .code = 0 },
on_exit: c.Runtime.Cont,
/// Members of the group can outlive the leader, for example after `cmd &`.
/// Then the leader stays a zombie, which keeps the group id from being reused.
keep_leader: bool,

/// `on_exit` runs on the main thread exactly once; afterwards call `destroy`.
/// Copies the options.
pub fn start(rt: *c.Runtime, o: Options, keep_leader: bool, on_exit: c.Runtime.Cont) error{OutOfMemory}!*Process {
    const p = try rt.gpa.create(Process);
    errdefer rt.gpa.destroy(p);
    p.* = .{
        .rt = rt,
        .arena = .init(rt.gpa),
        .o = o,
        .cancel = .init(o.cancel),
        .deadline_ms = .init(util.monoMs(rt.io) +| std.math.lossyCast(i64, o.timeout_ms)),
        .on_exit = on_exit,
        .keep_leader = keep_leader,
    };
    errdefer p.arena.deinit();
    const a = p.arena.allocator();
    const argv = try a.alloc([]const u8, o.argv.len);
    for (argv, o.argv) |*x, s| x.* = try a.dupe(u8, s);
    p.o.argv = argv;
    p.o.cwd = try a.dupe(u8, o.cwd);
    p.o.output = try a.dupe(u8, o.output);
    const env = try a.create(std.process.Environ.Map);
    env.* = try o.env.clone(a);
    p.o.env = env;
    try rt.spawn(.{ .ctx = p, .func = finished }, work, p);
    return p;
}

pub fn destroy(p: *Process) void {
    const gpa = p.rt.gpa;
    p.arena.deinit();
    gpa.destroy(p);
}

/// Main thread. Ends the process group; the end is reported as usual.
pub fn stop(p: *Process, why: Why) void {
    _ = p.request.cmpxchgStrong(0, @backingInt(why), .acq_rel, .acquire);
}

/// Main thread. Lets the process run on, detached from the call that started
/// it.
pub fn extend(p: *Process, timeout_ms: u64, cancel: *const c.Cancel) void {
    p.cancel.store(cancel, .release);
    p.deadline_ms.store(util.monoMs(p.rt.io) +| std.math.lossyCast(i64, timeout_ms), .release);
}

fn finished(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
    const p: *Process = @ptrCast(@alignCast(ctx.?));
    p.on_exit.func.?(p.on_exit.ctx, rt, .{ .ok = p.exit.failed == null });
}

// ---- worker -----------------------------------------------------------------

fn work(_: Allocator, p: *Process) c.Runtime.Result {
    p.exit = p.runAll() catch .{ .code = -1, .failed = "Out of memory" };
    return .{};
}

fn runAll(p: *Process) error{OutOfMemory}!Exit {
    const io = p.rt.io;
    @import("../spill.zig").createPrivateDir(io, util.dirname(p.o.output)) catch |e|
        return .{ .code = -1, .failed = try std.fmt.allocPrint(p.arena.allocator(), "cannot create the output directory: {t}", .{e}) };
    // O_EXCL also refuses a link that somebody put there.
    const file = Io.Dir.cwd().createFile(io, p.o.output, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |e|
        return .{ .code = -1, .failed = try std.fmt.allocPrint(p.arena.allocator(), "cannot create the output file: {t}", .{e}) };
    defer file.close(io);
    // The script empties the file after the login files ran. Without this the
    // next write would land at the old offset, behind a hole of NUL bytes.
    _ = std.c.fcntl(file.handle, std.c.F.SETFL, @as(c_int, @bitCast(std.c.O{ .ACCMODE = .WRONLY, .APPEND = true })));
    const pid = try p.fork(file) orelse return .{ .code = -1, .failed = "cannot start a process" };
    p.pid.store(pid, .release);
    if (p.o.on_started) |cont| p.rt.complete(cont, .{});

    var why: Why = .none;
    var told_deadline = false;
    var poll_ms: u64 = 1;
    var looks: usize = 0;
    while (!child.leaderGone(pid)) {
        why = @fromBackingInt(@intCast(p.request.load(.acquire)));
        if (why != .none) break;
        if (p.cancel.load(.acquire).requested()) {
            why = .canceled;
            break;
        }
        if (util.monoMs(io) >= p.deadline_ms.load(.acquire)) {
            const cont = p.o.on_deadline;
            if (cont == null or told_deadline) {
                why = .timeout;
                break;
            }
            told_deadline = true;
            p.deadline_ms.store(std.math.maxInt(i64), .release);
            p.rt.complete(cont.?, .{});
        }
        looks += 1;
        if (looks % 32 == 0) if (file.stat(io)) |st| if (st.size > p.o.max_output_bytes) {
            why = .output_limit;
            break;
        } else {} else |_| {};
        Io.sleep(io, .fromMilliseconds(@intCast(poll_ms)), .awake) catch {};
        poll_ms = @min(poll_ms * 2, max_poll_ms);
    }
    if (why != .none) child.killGroup(io, pid, grace_ms);
    return p.reap(pid, why);
}

fn reap(p: *Process, pid: std.c.pid_t, why: Why) Exit {
    const keep = p.keep_leader and why == .none;
    if (keep) lingering.add(p.rt.io, pid);
    const s = if (keep) child.peek(pid) else child.reap(pid);
    return .{ .code = s.code, .signal = s.signal, .why = why };
}

/// Groups that may still have members although their command ended.
const lingering = struct {
    var mutex: Io.Mutex = .init;
    var pids: [64]std.c.pid_t = @splat(0);
    var next: usize = 0;

    fn add(io: Io, pid: std.c.pid_t) void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        // The oldest group is let go; its processes keep running.
        if (pids[next] != 0) _ = std.c.waitpid(pids[next], null, 0);
        pids[next] = pid;
        next = (next + 1) % pids.len;
    }
};

/// Ends what finished commands left running. Called once, at the end.
pub fn killLingering(io: Io) void {
    lingering.mutex.lockUncancelable(io);
    defer lingering.mutex.unlock(io);
    for (lingering.pids) |pid| if (pid != 0) {
        _ = std.c.kill(-pid, .TERM);
    };
    var waited: usize = 0;
    for (&lingering.pids) |*pid| if (pid.* != 0) {
        while (waited < 20 and std.c.kill(-pid.*, @fromBackingInt(@intCast(0))) == 0) : (waited += 1) Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
        _ = std.c.kill(-pid.*, .KILL);
        _ = std.c.waitpid(pid.*, null, 0);
        pid.* = 0;
    };
}

/// Not `std.process.spawn`: that cannot start a new session, and a command
/// with a terminal could wait for a password that nobody types.
fn fork(p: *Process, out: Io.File) error{OutOfMemory}!?std.c.pid_t {
    const a = p.arena.allocator();
    // Everything is allocated before the fork; afterwards only
    // async-signal-safe calls are allowed.
    const argv = try a.allocSentinel(?[*:0]const u8, p.o.argv.len, null);
    for (argv, p.o.argv) |*x, s| x.* = (try a.dupeSentinel(u8, s, 0)).ptr;
    const envp = try a.allocSentinel(?[*:0]const u8, p.o.env.count(), null);
    for (envp, p.o.env.keys(), p.o.env.values()) |*x, k, v| x.* = (try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ k, v }, 0)).ptr;
    const cwd = try a.dupeSentinel(u8, p.o.cwd, 0);

    const pid = std.c.fork();
    if (pid < 0) return null;
    if (pid > 0) return pid;

    child.prepareChild(.{ std.c.open("/dev/null", .{ .ACCMODE = .RDONLY }), out.handle, out.handle });
    if (std.c.chdir(cwd) != 0) child.exitWith(126, "cannot enter the working directory\n");
    _ = std.c.execve(argv[0].?, argv.ptr, envp.ptr);
    child.exitWith(127, "cannot start the shell\n");
}

// ---- tests ------------------------------------------------------------------

const Run = struct {
    t: c.Runtime.Testing,
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    tmp: std.testing.TmpDir,
    cancel: c.Cancel = .{},
    done: bool = false,
    deadline: bool = false,
    n: usize = 0,

    fn init() !Run {
        return .{ .t = try .init(), .tmp = std.testing.tmpDir(.{}) };
    }
    fn deinit(r: *Run) void {
        r.t.deinit();
        r.tmp.cleanup();
        r.arena.deinit();
    }
    fn onExit(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        @as(*Run, @ptrCast(@alignCast(ctx.?))).done = true;
    }
    fn onDeadline(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        @as(*Run, @ptrCast(@alignCast(ctx.?))).deadline = true;
    }
    fn begin(r: *Run, script: []const u8, timeout_ms: u64, detach: bool) !struct { *Process, []const u8 } {
        const a = r.arena.allocator();
        const root = try r.tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        r.n += 1;
        const out = try std.fmt.allocPrint(a, "{s}/out/{d}", .{ root, r.n });
        r.done = false;
        r.deadline = false;
        const p = try start(r.t.rt, .{
            .argv = &.{ "/bin/sh", "-c", script },
            .env = r.t.env,
            .cwd = root,
            .output = out,
            .timeout_ms = timeout_ms,
            .cancel = &r.cancel,
            .on_deadline = if (detach) .{ .ctx = r, .func = onDeadline } else null,
        }, false, .{ .ctx = r, .func = onExit });
        return .{ p, out };
    }
    fn end(r: *Run, x: anytype) !struct { Exit, []const u8 } {
        r.t.rt.pumpUntil(&r.done);
        defer x[0].destroy();
        return .{ x[0].exit, util.readFile(r.arena.allocator(), std.testing.io, x[1], 1 << 20) orelse "" };
    }
};

test "bash process: output, exit codes, signals and stdin" {
    var r: Run = try .init();
    defer r.deinit();
    const ok = try r.end(try r.begin("echo a; echo b >&2; cat; echo c; exit 3", 5000, false));
    try std.testing.expectEqualStrings("a\nb\nc\n", ok[1]);
    try std.testing.expectEqual(3, ok[0].code);
    const killed = try r.end(try r.begin("kill -9 $$", 5000, false));
    try std.testing.expect(killed[0].signal.? == 9 and killed[0].code == 137);
    const emptied = try r.end(try r.begin("echo login; : >| \"out/$(ls -t out | head -1)\"; echo a", 5000, false));
    try std.testing.expectEqualStrings("a\n", emptied[1]);
    // There is no terminal to ask on.
    const tty = try r.end(try r.begin("(: </dev/tty) 2>/dev/null && echo tty || echo none", 5000, false));
    try std.testing.expectEqualStrings("none\n", tty[1]);
}

fn alive(pid: std.c.pid_t) bool {
    return std.c.kill(pid, @fromBackingInt(@intCast(0))) == 0;
}

test "bash process: cancel and timeout end the whole group" {
    var r: Run = try .init();
    defer r.deinit();
    const script = "sleep 100 & echo $!; trap '' TERM; sleep 100";
    for ([_]Why{ .canceled, .timeout, .stopped }) |why| {
        r.cancel = .{};
        const start_ms = util.monoMs(std.testing.io);
        // Long enough for the shell to begin on a busy machine.
        const x = try r.begin(script, if (why == .timeout) 600 else 60_000, false);
        Io.sleep(std.testing.io, .fromMilliseconds(600), .awake) catch {};
        if (why == .canceled) r.cancel.set();
        if (why == .stopped) x[0].stop(.stopped);
        const got = try r.end(x);
        try std.testing.expectEqual(why, got[0].why);
        try std.testing.expect(util.monoMs(std.testing.io) - start_ms < 3500);
        // The shell can still report the command that was killed before it.
        const first = got[1][0 .. std.mem.findScalar(u8, got[1], '\n') orelse got[1].len];
        const left = try std.fmt.parseInt(std.c.pid_t, first, 10);
        try std.testing.expect(!alive(left));
    }
}

test "bash process: a deadline can be extended" {
    var r: Run = try .init();
    defer r.deinit();
    const x = try r.begin("sleep 0.3; echo late", 50, true);
    r.t.rt.pumpUntil(&r.deadline);
    try std.testing.expect(!r.done);
    const other: c.Cancel = .{};
    x[0].extend(5000, &other);
    r.cancel.set(); // no longer matters
    const got = try r.end(x);
    try std.testing.expectEqualStrings("late\n", got[1]);
    try std.testing.expectEqual(Why.none, got[0].why);
}
