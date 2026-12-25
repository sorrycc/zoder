//! Starts a program in a session and process group of its own, connected by
//! three pipes, and ends the whole group. For hooks and MCP servers; Bash
//! writes to a file instead, see `tools/shell/process.zig`. Blocking; run it
//! in a job.

const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;

/// After SIGKILL; only a process stuck in the kernel takes longer.
const reap_ms = 5000;
/// Descriptors above this are not closed in the new program.
const max_inherited_fd = 1024;

pub const Fd = std.c.fd_t;
pub const Pid = std.c.pid_t;

pub const Options = struct {
    /// argv[0] is an absolute path, see `findProgram`.
    argv: []const []const u8,
    env: *const Environ.Map,
    cwd: []const u8,
};

/// All three descriptors are nonblocking. -1 when closed.
pub const Child = struct {
    pid: Pid,
    stdin: Fd,
    stdout: Fd,
    stderr: Fd,

    pub fn closeAll(ch: *Child) void {
        for ([_]*Fd{ &ch.stdin, &ch.stdout, &ch.stderr }) |fd| closeFd(fd);
    }
};

pub fn closeFd(fd: *Fd) void {
    if (fd.* >= 0) _ = std.c.close(fd.*);
    fd.* = -1;
}

/// Not `std.process.spawn`: that cannot start a new session.
pub fn start(arena: Allocator, o: Options) error{ OutOfMemory, SpawnFailed }!Child {
    // Everything is allocated before the fork; afterwards only
    // async-signal-safe calls are allowed.
    const argv = try arena.allocSentinel(?[*:0]const u8, o.argv.len, null);
    for (argv, o.argv) |*x, s| x.* = (try arena.dupeSentinel(u8, s, 0)).ptr;
    const envp = try arena.allocSentinel(?[*:0]const u8, o.env.count(), null);
    for (envp, o.env.keys(), o.env.values()) |*x, k, v| x.* = (try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ k, v }, 0)).ptr;
    const cwd = try arena.dupeSentinel(u8, o.cwd, 0);

    var fds: [6]Fd = @splat(-1);
    errdefer for (&fds) |*fd| closeFd(fd);
    for (0..3) |i| {
        if (std.c.pipe(fds[i * 2 ..][0..2]) != 0) return error.SpawnFailed;
        for (fds[i * 2 ..][0..2]) |fd| _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    }
    const pid = std.c.fork();
    if (pid < 0) return error.SpawnFailed;
    if (pid == 0) {
        prepareChild(.{ fds[0], fds[3], fds[5] });
        if (std.c.chdir(cwd) != 0) exitWith(126, "cannot enter the working directory\n");
        _ = std.c.execve(argv[0].?, argv.ptr, envp.ptr);
        exitWith(127, "cannot start the program\n");
    }
    for ([_]usize{ 0, 3, 5 }) |i| closeFd(&fds[i]);
    const out: Child = .{ .pid = pid, .stdin = fds[1], .stdout = fds[2], .stderr = fds[4] };
    for ([_]Fd{ out.stdin, out.stdout, out.stderr }) |fd| {
        const flags = std.c.fcntl(fd, std.c.F.GETFL);
        _ = std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
    }
    return out;
}

/// In the new process, before `execve`: a session of its own, default signals,
/// and only the three standard descriptors.
pub fn prepareChild(standard: [3]Fd) void {
    _ = setsid();
    // Ignored signals would stay ignored in the new program.
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for ([_]std.posix.SIG{ .PIPE, .INT, .TERM, .HUP, .QUIT }) |sig| std.posix.sigaction(sig, &act, null);
    var none = std.posix.sigemptyset();
    std.posix.sigprocmask(std.posix.SIG.SETMASK, &none, null);
    for (standard, 0..) |fd, i| if (fd < 0 or std.c.dup2(fd, @intCast(i)) < 0) std.c._exit(126);
    // Another thread may have opened a pipe for its own child in the meantime.
    // Holding the other end would keep that child from ever seeing the end.
    var fd: Fd = 3;
    while (fd < max_inherited_fd) : (fd += 1) _ = std.c.close(fd);
}

pub fn exitWith(code: u8, text: []const u8) noreturn {
    _ = std.c.write(2, text.ptr, text.len);
    std.c._exit(code);
}

/// The absolute path of `name`, looked up in `PATH` like a shell would.
/// Relative paths with a slash resolve against `cwd`.
pub fn findProgram(a: Allocator, io: Io, env: *const Environ.Map, cwd: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    if (name.len == 0) return null;
    if (std.mem.findScalar(u8, name, '/') != null) {
        const full = try std.fs.path.resolve(a, &.{ cwd, name });
        return if (executable(io, full)) full else null;
    }
    const list = env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    var it = std.mem.splitScalar(u8, list, ':');
    while (it.next()) |dir| {
        const full = try std.fs.path.resolve(a, &.{ cwd, dir, name });
        if (executable(io, full)) return full;
    }
    return null;
}

fn executable(io: Io, file: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, file, .{}) catch return false;
    if (st.kind == .directory) return false;
    Io.Dir.cwd().access(io, file, .{ .execute = true }) catch return false;
    return true;
}

// ---- waiting and ending -----------------------------------------------------

const Siginfo = extern struct { bytes: [128]u8 align(8) };
extern "c" fn waitid(idtype: c_int, id: Pid, info: *Siginfo, options: c_int) c_int;
extern "c" fn setsid() Pid;
const P_PID = 1;
const WNOHANG = 1;
const WEXITED = 4;
const WNOWAIT = if (builtin.os.tag.isDarwin()) 0x20 else 0x0100_0000;

pub const Status = struct { code: i32, signal: ?u8 = null };

/// Whether the leader ended. It stays a zombie, so its id is not reused.
pub fn leaderGone(pid: Pid) bool {
    var info: Siginfo = .{ .bytes = @splat(0) };
    if (waitid(P_PID, pid, &info, WNOHANG | WEXITED | WNOWAIT) != 0) return true;
    // Both systems leave the structure at zero when nothing happened.
    return !std.mem.allEqual(u8, &info.bytes, 0);
}

/// How the leader ended, without giving up its id.
pub fn peek(pid: Pid) Status {
    var info: Siginfo = .{ .bytes = @splat(0) };
    _ = waitid(P_PID, pid, &info, WNOHANG | WEXITED | WNOWAIT);
    // si_code is the third int. si_status is the sixth on macOS, and follows
    // the pid and uid at offset 16 on Linux.
    const endian = builtin.cpu.arch.endian();
    const code = std.mem.readInt(c_int, info.bytes[8..12], endian);
    const at: usize = if (builtin.os.tag.isDarwin()) 20 else 24;
    const status = std.mem.readInt(c_int, info.bytes[at..][0..4], endian);
    const CLD_EXITED = 1;
    if (code == CLD_EXITED) return .{ .code = status & 0xff };
    return .{ .code = 128 + status, .signal = @intCast(status & 0x7f) };
}

/// Gives up the id of an ended leader.
pub fn reap(pid: Pid) Status {
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    const s: u32 = @bitCast(status);
    if (s & 0x7f == 0) return .{ .code = @intCast((s >> 8) & 0xff) };
    return .{ .code = @intCast(128 + (s & 0x7f)), .signal = @intCast(s & 0x7f) };
}

/// SIGTERM, then SIGKILL for whatever is left after `wait_ms`; 0 kills at
/// once. `pid` must be an unreaped child that leads its group.
pub fn killGroup(io: Io, pid: Pid, wait_ms: i64) void {
    std.debug.assert(pid > 1);
    if (wait_ms > 0) {
        _ = std.c.kill(-pid, .TERM);
        const until = util.monoMs(io) + wait_ms;
        while (util.monoMs(io) < until and groupAlive(pid)) Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    _ = std.c.kill(-pid, .KILL);
    const last = util.monoMs(io) + reap_ms;
    while (util.monoMs(io) < last and !leaderGone(pid)) Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
}

/// Whether anything but the zombie of the leader is left.
fn groupAlive(pid: Pid) bool {
    if (!leaderGone(pid)) return true;
    // Linux still counts the zombie; then the grace period simply runs out.
    return std.c.kill(-pid, @fromBackingInt(@intCast(0))) == 0;
}

// ---- pipes ------------------------------------------------------------------

pub const Ready = struct { stdin: bool, stdout: bool, stderr: bool };

/// Waits until one of the open pipes can be used, at most `ms`.
pub fn wait(ch: *const Child, want_write: bool, ms: c_int) Ready {
    const in: i16 = std.c.POLL.IN;
    const out: i16 = std.c.POLL.OUT;
    // poll ignores negative descriptors.
    var fds = [_]std.c.pollfd{
        .{ .fd = if (want_write) ch.stdin else -1, .events = out, .revents = 0 },
        .{ .fd = ch.stdout, .events = in, .revents = 0 },
        .{ .fd = ch.stderr, .events = in, .revents = 0 },
    };
    if (std.c.poll(&fds, fds.len, ms) <= 0) return .{ .stdin = false, .stdout = false, .stderr = false };
    return .{ .stdin = fds[0].revents != 0, .stdout = fds[1].revents != 0, .stderr = fds[2].revents != 0 };
}

pub const Io_ = union(enum) { bytes: usize, again, closed };

pub fn read(fd: Fd, buf: []u8) Io_ {
    if (fd < 0) return .closed;
    const n = std.c.read(fd, buf.ptr, buf.len);
    if (n > 0) return .{ .bytes = @intCast(n) };
    if (n == 0) return .closed;
    return if (retry()) .again else .closed;
}

pub fn write(fd: Fd, bytes: []const u8) Io_ {
    if (fd < 0) return .closed;
    const n = std.c.write(fd, bytes.ptr, bytes.len);
    if (n >= 0) return .{ .bytes = @intCast(n) };
    return if (retry()) .again else .closed;
}

fn retry() bool {
    return switch (std.c.errno(@as(c_int, -1))) {
        .AGAIN, .INTR => true,
        else => false,
    };
}

test "child: pipes, exit status and program lookup" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var env: Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const sh = (try findProgram(a, io, &env, "/", "sh")).?;
    try std.testing.expect(sh[0] == '/');
    try std.testing.expect(try findProgram(a, io, &env, "/", "no-such-program-here") == null);
    try std.testing.expect(try findProgram(a, io, &env, "/", "bin") == null);
    var ch = try start(a, .{ .argv = &.{ sh, "-c", "read x; echo \"got $x in $PWD\"; exit 3" }, .env = &env, .cwd = "/" });
    defer ch.closeAll();
    try std.testing.expectEqual(5, write(ch.stdin, "word\n").bytes);
    closeFd(&ch.stdin);
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    while (ch.stdout >= 0) {
        _ = wait(&ch, false, 1000);
        switch (read(ch.stdout, buf[n..])) {
            .bytes => |k| n += k,
            .again => {},
            .closed => closeFd(&ch.stdout),
        }
    }
    try std.testing.expectEqualStrings("got word in /\n", buf[0..n]);
    while (!leaderGone(ch.pid)) Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    try std.testing.expectEqual(3, peek(ch.pid).code);
    try std.testing.expectEqual(3, reap(ch.pid).code);
}

test "child: the whole group ends" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var env: Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    // Keep the shell from exiting normally if SIGKILL kills `sleep` first and wakes `wait`.
    var ch = try start(a, .{ .argv = &.{ "/bin/sh", "-c", "trap '' TERM; sleep 60 </dev/null >/dev/null 2>&1 & child=$!; echo \"$child\"; while :; do wait \"$child\" 2>/dev/null; done" }, .env = &env, .cwd = "/" });
    var reaped = false;
    defer {
        if (!reaped) {
            killGroup(io, ch.pid, 0);
            _ = reap(ch.pid);
        }
        ch.closeAll();
    }
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    const ready_until = util.monoMs(io) + 5000;
    while (n < buf.len and std.mem.findScalar(u8, buf[0..n], '\n') == null and util.monoMs(io) < ready_until) {
        switch (read(ch.stdout, buf[n..])) {
            .bytes => |k| n += k,
            .again => _ = wait(&ch, false, 100),
            .closed => break,
        }
    }
    const line = std.mem.sliceTo(buf[0..n], '\n');
    const child_pid = try std.fmt.parseInt(Pid, std.mem.trim(u8, line, " \r\t"), 10);
    try std.testing.expect(child_pid > 1);
    const before = util.monoMs(io);
    killGroup(io, ch.pid, 50);
    try std.testing.expect(util.monoMs(io) - before < 4000);
    const status = reap(ch.pid);
    reaped = true;
    try std.testing.expectEqual(9, status.signal.?);
    const wait_reap = util.monoMs(io) + 1000;
    while (std.c.kill(child_pid, @fromBackingInt(@intCast(0))) == 0 and util.monoMs(io) < wait_reap) {
        Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(std.c.kill(child_pid, @fromBackingInt(@intCast(0))) != 0);
}
