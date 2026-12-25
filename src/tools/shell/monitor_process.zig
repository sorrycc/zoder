//! Runs one Monitor shell command in a session and process group of its own,
//! streaming stdout chunks to the main thread while persisting stdout and
//! `[stderr] ` chunks to the task output file. Guarantees the entire process
//! group terminates on stop, cancel, output limit, or exit.

const MonitorProcess = @This();

const std = @import("std");
const c = @import("../../runtime/contracts.zig");
const util = @import("../../base/util.zig");
const child = @import("../../base/child.zig");
const spill = @import("../spill.zig");
const Process = @import("process.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Why = Process.Why;
pub const Exit = Process.Exit;

const poll_ms: c_int = 20;
const post_exit_drain_ms: i64 = 50;
const max_chunks_per_turn: usize = 8;

pub const Options = struct {
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    output: []const u8,
    max_output_bytes: u64 = Process.default_max_output_bytes,
    cancel: *const c.Cancel,
    on_started: ?c.Runtime.Cont = null,
    on_stdout: c.Runtime.Cont,
};

rt: *c.Runtime,
arena: std.heap.ArenaAllocator,
o: Options,
pid: std.atomic.Value(i32) = .init(0),
request: std.atomic.Value(u8) = .init(0),
has_stdout: std.atomic.Value(bool) = .init(false),
has_stderr: std.atomic.Value(bool) = .init(false),
/// Self-pipe to wake the worker's `poll()` immediately on `stop()`.
wake_read: child.Fd = -1,
wake_write: child.Fd = -1,
/// Shared stdout queue drained on the main thread.
mu: Io.Mutex = .init,
pending_stdout: std.ArrayList(u8) = .empty,
stdout_notified: std.atomic.Value(bool) = .init(false),
exited: bool = false,
exit: Exit = .{ .code = 0 },
on_exit: c.Runtime.Cont,

pub fn start(rt: *c.Runtime, o: Options, on_exit: c.Runtime.Cont) error{OutOfMemory}!*MonitorProcess {
    const p = try rt.gpa.create(MonitorProcess);
    errdefer rt.gpa.destroy(p);
    p.* = .{
        .rt = rt,
        .arena = .init(rt.gpa),
        .o = o,
        .on_exit = on_exit,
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

    var wake: [2]child.Fd = .{ -1, -1 };
    if (std.c.pipe(&wake) == 0) {
        for (wake) |fd| {
            _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
            const flags = std.c.fcntl(fd, std.c.F.GETFL);
            _ = std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
        }
        p.wake_read = wake[0];
        p.wake_write = wake[1];
    }
    errdefer {
        child.closeFd(&p.wake_read);
        child.closeFd(&p.wake_write);
    }

    try rt.spawn(.{ .ctx = p, .func = finished }, work, p);
    return p;
}

pub fn destroy(p: *MonitorProcess) void {
    child.closeFd(&p.wake_read);
    child.closeFd(&p.wake_write);
    p.pending_stdout.deinit(p.rt.gpa);
    const gpa = p.rt.gpa;
    p.arena.deinit();
    gpa.destroy(p);
}

/// Main thread. Stops the process group immediately.
pub fn stop(p: *MonitorProcess, why: Why) void {
    if (p.request.cmpxchgStrong(0, @backingInt(why), .acq_rel, .acquire) == null) {
        if (p.wake_write >= 0) _ = std.c.write(p.wake_write, "x", 1);
    }
}

/// Main thread. Drains all queued UTF-8 stdout bytes into `out` (owned by caller).
pub fn takeStdout(p: *MonitorProcess, out: *std.ArrayList(u8), a: Allocator) Allocator.Error!void {
    p.stdout_notified.store(false, .release);
    p.mu.lockUncancelable(p.rt.io);
    defer p.mu.unlock(p.rt.io);
    if (p.pending_stdout.items.len == 0) return;
    try out.appendSlice(a, p.pending_stdout.items);
    p.pending_stdout.clearRetainingCapacity();
}

fn finished(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
    const p: *MonitorProcess = @ptrCast(@alignCast(ctx.?));
    p.exited = true;
    p.on_exit.func.?(p.on_exit.ctx, rt, .{ .ok = p.exit.failed == null });
}

// ---- worker -----------------------------------------------------------------

fn work(_: Allocator, p: *MonitorProcess) c.Runtime.Result {
    p.exit = p.runAll() catch .{ .code = -1, .failed = "Out of memory" };
    return .{};
}

const Utf8Carry = struct {
    buf: [4]u8 = undefined,
    len: usize = 0,

    /// Decodes `raw` plus any held trailing bytes into valid UTF-8, carrying
    /// any incomplete multi-byte sequence at the end until the next chunk.
    fn decode(self: *Utf8Carry, a: Allocator, raw: []const u8, final: bool, out: *std.ArrayList(u8)) Allocator.Error!void {
        var combined: std.ArrayList(u8) = .empty;
        defer combined.deinit(a);
        try combined.ensureTotalCapacity(a, self.len + raw.len);
        combined.appendSliceAssumeCapacity(self.buf[0..self.len]);
        combined.appendSliceAssumeCapacity(raw);
        self.len = 0;

        const data = combined.items;
        var i: usize = 0;
        while (i < data.len) {
            const b = data[i];
            if (b < 0x80) {
                try out.append(a, b);
                i += 1;
                continue;
            }
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
                try out.appendSlice(a, "\u{fffd}");
                i += 1;
                continue;
            };
            if (i + seq_len > data.len) {
                if (final) {
                    try out.appendSlice(a, "\u{fffd}");
                    i += 1;
                } else {
                    const rem = data.len - i;
                    @memcpy(self.buf[0..rem], data[i..]);
                    self.len = rem;
                    break;
                }
                continue;
            }
            if (std.unicode.utf8Decode(data[i .. i + seq_len])) |_| {
                try out.appendSlice(a, data[i .. i + seq_len]);
                i += seq_len;
            } else |_| {
                try out.appendSlice(a, "\u{fffd}");
                i += 1;
            }
        }
    }
};

fn runAll(p: *MonitorProcess) error{OutOfMemory}!Exit {
    const io = p.rt.io;
    spill.createPrivateDir(io, util.dirname(p.o.output)) catch |e|
        return .{ .code = -1, .failed = try std.fmt.allocPrint(p.arena.allocator(), "cannot create the output directory: {t}", .{e}) };
    const file = Io.Dir.cwd().createFile(io, p.o.output, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |e|
        return .{ .code = -1, .failed = try std.fmt.allocPrint(p.arena.allocator(), "cannot create the output file: {t}", .{e}) };
    defer file.close(io);

    var spawned = (try p.fork()) orelse return .{ .code = -1, .failed = "cannot start a process" };
    defer {
        child.closeFd(&spawned.stdout);
        child.closeFd(&spawned.stderr);
    }

    const pid = spawned.pid;
    p.pid.store(pid, .release);
    if (p.o.on_started) |cont| p.rt.complete(cont, .{});

    var why: Why = .none;
    var total_bytes: u64 = 0;
    var carry: Utf8Carry = .{};
    var buf: [8192]u8 = undefined;
    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(p.rt.gpa);

    var leader_exited_at: ?i64 = null;

    while (true) {
        why = @fromBackingInt(@intCast(p.request.load(.acquire)));
        if (why != .none) break;
        if (p.o.cancel.requested()) {
            why = .canceled;
            break;
        }
        const gone = child.leaderGone(pid);
        if (gone and leader_exited_at == null) {
            leader_exited_at = util.monoMs(io);
        }

        const open_pipes = spawned.stdout >= 0 or spawned.stderr >= 0;
        if (gone and !open_pipes) break;
        if (leader_exited_at) |at| {
            if (util.monoMs(io) - at >= post_exit_drain_ms) break;
        }

        var fds = [_]std.c.pollfd{
            .{ .fd = spawned.stdout, .events = std.c.POLL.IN, .revents = 0 },
            .{ .fd = spawned.stderr, .events = std.c.POLL.IN, .revents = 0 },
            .{ .fd = p.wake_read, .events = std.c.POLL.IN, .revents = 0 },
        };
        const wait_ms: c_int = if (gone) 5 else poll_ms;
        _ = std.c.poll(&fds, fds.len, wait_ms);

        if (fds[2].revents != 0) {
            var tmp: [32]u8 = undefined;
            _ = child.read(p.wake_read, &tmp);
        }

        if (spawned.stdout >= 0 and (fds[0].revents != 0 or gone)) {
            var chunks: usize = 0;
            while (chunks < max_chunks_per_turn) : (chunks += 1) {
                why = @fromBackingInt(@intCast(p.request.load(.acquire)));
                if (why != .none) break;
                if (p.o.cancel.requested()) {
                    why = .canceled;
                    break;
                }
                switch (child.read(spawned.stdout, &buf)) {
                    .bytes => |n| {
                        const raw = buf[0..n];
                        p.has_stdout.store(true, .release);
                        writeAll(file.handle, raw);
                        total_bytes += raw.len;
                        decoded.clearRetainingCapacity();
                        try carry.decode(p.rt.gpa, raw, false, &decoded);
                        if (decoded.items.len > 0) try p.enqueueStdout(decoded.items);
                        if (total_bytes > p.o.max_output_bytes) {
                            why = .output_limit;
                            break;
                        }
                    },
                    .again => break,
                    .closed => {
                        child.closeFd(&spawned.stdout);
                        break;
                    },
                }
            }
            if (why != .none) break;
        }

        if (spawned.stderr >= 0 and (fds[1].revents != 0 or gone)) {
            var chunks: usize = 0;
            while (chunks < max_chunks_per_turn) : (chunks += 1) {
                why = @fromBackingInt(@intCast(p.request.load(.acquire)));
                if (why != .none) break;
                if (p.o.cancel.requested()) {
                    why = .canceled;
                    break;
                }
                switch (child.read(spawned.stderr, &buf)) {
                    .bytes => |n| {
                        const raw = buf[0..n];
                        p.has_stderr.store(true, .release);
                        writeAll(file.handle, "[stderr] ");
                        writeAll(file.handle, raw);
                        total_bytes += 9 + raw.len;
                        if (total_bytes > p.o.max_output_bytes) {
                            why = .output_limit;
                            break;
                        }
                    },
                    .again => break,
                    .closed => {
                        child.closeFd(&spawned.stderr);
                        break;
                    },
                }
            }
            if (why != .none) break;
        }
    }

    if (why == .none and carry.len > 0) {
        decoded.clearRetainingCapacity();
        try carry.decode(p.rt.gpa, "", true, &decoded);
        if (decoded.items.len > 0) try p.enqueueStdout(decoded.items);
    }

    // Close pipes before killing the group so any blocked writer gets SIGPIPE.
    child.closeFd(&spawned.stdout);
    child.closeFd(&spawned.stderr);

    if (why != .none) {
        child.killGroup(io, pid, Process.grace_ms);
    } else if (std.c.kill(-pid, @fromBackingInt(@intCast(0))) == 0) {
        // Ensure no background child spawned by the monitor command outlives it
        // without stalling for a grace period on Linux's unreaped leader zombie.
        child.killGroup(io, pid, 0);
    }
    const status = child.reap(pid);
    return .{ .code = status.code, .signal = status.signal, .why = why };
}

fn enqueueStdout(p: *MonitorProcess, text: []const u8) Allocator.Error!void {
    p.mu.lockUncancelable(p.rt.io);
    defer p.mu.unlock(p.rt.io);
    try p.pending_stdout.appendSlice(p.rt.gpa, text);
    if (p.stdout_notified.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
        p.rt.complete(p.o.on_stdout, .{});
    }
}

fn writeAll(fd: child.Fd, bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + written, bytes.len - written);
        if (n > 0) {
            written += @intCast(n);
            continue;
        }
        if (n < 0 and std.c.errno(n) == .INTR) continue;
        return;
    }
}

const Spawned = struct {
    pid: child.Pid,
    stdout: child.Fd,
    stderr: child.Fd,
};

fn fork(p: *MonitorProcess) error{OutOfMemory}!?Spawned {
    const a = p.arena.allocator();
    const argv = try a.allocSentinel(?[*:0]const u8, p.o.argv.len, null);
    for (argv, p.o.argv) |*x, s| x.* = (try a.dupeSentinel(u8, s, 0)).ptr;
    const envp = try a.allocSentinel(?[*:0]const u8, p.o.env.count(), null);
    for (envp, p.o.env.keys(), p.o.env.values()) |*x, k, v| x.* = (try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ k, v }, 0)).ptr;
    const cwd = try a.dupeSentinel(u8, p.o.cwd, 0);

    var fds: [4]child.Fd = @splat(-1);
    var ok = false;
    defer if (!ok) for (&fds) |*fd| child.closeFd(fd);
    for (0..2) |i| {
        if (std.c.pipe(fds[i * 2 ..][0..2]) != 0) return null;
        for (fds[i * 2 ..][0..2]) |fd| _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    }

    const pid = std.c.fork();
    if (pid < 0) return null;
    if (pid == 0) {
        child.prepareChild(.{ std.c.open("/dev/null", .{ .ACCMODE = .RDONLY }), fds[1], fds[3] });
        if (std.c.chdir(cwd) != 0) child.exitWith(126, "cannot enter the working directory\n");
        _ = std.c.execve(argv[0].?, argv.ptr, envp.ptr);
        child.exitWith(127, "cannot start the shell\n");
    }

    child.closeFd(&fds[1]);
    child.closeFd(&fds[3]);
    for ([_]child.Fd{ fds[0], fds[2] }) |fd| {
        const flags = std.c.fcntl(fd, std.c.F.GETFL);
        _ = std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
    }
    ok = true;
    return .{ .pid = pid, .stdout = fds[0], .stderr = fds[2] };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "monitor process: streams stdout, logs stderr, kills children on stop and exit" {
    var env_test = try c.Runtime.Testing.init();
    defer env_test.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);

    const State = struct {
        p: ?*MonitorProcess = null,
        got: std.ArrayList(u8) = .empty,
        done: bool = false,
        started: bool = false,

        fn onStarted(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).started = true;
        }
        fn onStdout(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            if (s.p) |p| p.takeStdout(&s.got, testing.allocator) catch {};
        }
        fn onExit(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            if (s.p) |p| p.takeStdout(&s.got, testing.allocator) catch {};
            s.done = true;
        }
    };

    var st: State = .{};
    defer st.got.deinit(testing.allocator);
    const out_path = try std.fmt.allocPrint(a, "{s}/m1.output", .{root});
    var cancel: c.Cancel = .{};
    st.p = try start(env_test.rt, .{
        .argv = &.{ "/bin/sh", "-c", "echo line1; echo err1 >&2; echo line2" },
        .env = env_test.env,
        .cwd = root,
        .output = out_path,
        .cancel = &cancel,
        .on_started = .{ .ctx = &st, .func = State.onStarted },
        .on_stdout = .{ .ctx = &st, .func = State.onStdout },
    }, .{ .ctx = &st, .func = State.onExit });
    defer st.p.?.destroy();

    env_test.rt.pumpUntil(&st.done);
    try testing.expect(st.started);
    try testing.expectEqualStrings("line1\nline2\n", st.got.items);
    try testing.expect(st.p.?.has_stdout.load(.acquire));
    try testing.expect(st.p.?.has_stderr.load(.acquire));
    try testing.expectEqual(0, st.p.?.exit.code);
    const saved = util.readFile(a, testing.io, out_path, 4096) orelse "";
    try testing.expect(std.mem.find(u8, saved, "[stderr] err1\n") != null);

    // Stopping a long-running command with background children kills the whole group.
    var st2: State = .{};
    defer st2.got.deinit(testing.allocator);
    const out2 = try std.fmt.allocPrint(a, "{s}/m2.output", .{root});
    st2.p = try start(env_test.rt, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 100 & echo $!; trap '' TERM; sleep 100" },
        .env = env_test.env,
        .cwd = root,
        .output = out2,
        .cancel = &cancel,
        .on_stdout = .{ .ctx = &st2, .func = State.onStdout },
    }, .{ .ctx = &st2, .func = State.onExit });
    defer st2.p.?.destroy();

    while (std.mem.findScalar(u8, st2.got.items, '\n') == null and !st2.done) env_test.rt.pumpOnce();
    const child_pid = try std.fmt.parseInt(std.c.pid_t, util.trimSpace(st2.got.items), 10);
    st2.p.?.stop(.stopped);
    env_test.rt.pumpUntil(&st2.done);
    try testing.expectEqual(Why.stopped, st2.p.?.exit.why);
    try testing.expect(std.c.kill(child_pid, @fromBackingInt(@intCast(0))) != 0);

    // Stopping a continuous stdout flood interrupts promptly instead of draining until output_limit.
    var st3: State = .{};
    defer st3.got.deinit(testing.allocator);
    const out3 = try std.fmt.allocPrint(a, "{s}/m3.output", .{root});
    st3.p = try start(env_test.rt, .{
        .argv = &.{ "/bin/sh", "-c", "while true; do echo spam-line-output; done" },
        .env = env_test.env,
        .cwd = root,
        .output = out3,
        .cancel = &cancel,
        .on_stdout = .{ .ctx = &st3, .func = State.onStdout },
    }, .{ .ctx = &st3, .func = State.onExit });
    defer st3.p.?.destroy();

    while (st3.got.items.len == 0 and !st3.done) env_test.rt.pumpOnce();
    st3.p.?.stop(.stopped);
    env_test.rt.pumpUntil(&st3.done);
    try testing.expectEqual(Why.stopped, st3.p.?.exit.why);
}
