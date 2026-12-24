//! An MCP server that is a child process: one JSON message per line in both
//! directions. A thread of its own waits for the pipes; the main thread only
//! fills a queue and wakes it.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const child = @import("../base/child.zig");
const child_env = @import("../base/env.zig");
const shell_prefix = @import("../base/shell_prefix.zig");
const c = @import("../runtime/contracts.zig");
const transport = @import("transport.zig");
const Server = @import("config.zig").Server;
const Allocator = std.mem.Allocator;

const max_stderr = 8 << 10;
/// Messages that the main thread has not taken yet. Reading stops there.
const max_unread_bytes = 64 << 20;
/// How long the server has to leave by itself, and after SIGTERM.
const leave_ms = 2000;
/// How long it has to read what was sent before that.
const drain_ms = 300;
/// The thread looks at least this often whether the program ends.
const max_sleep_ms = 500;

const Stdio = @This();

rt: *c.Runtime,
arena: std.heap.ArenaAllocator,
sink: transport.Sink,
/// The sink is not called any more.
shut: bool = false,
/// The thread is gone.
ended: bool = false,

argv: []const []const u8,
extra_env: []const [2][]const u8,
env: child_env.Options,
cwd: []const u8,

mutex: std.Io.Mutex = .init,
/// Guarded by `mutex`, like the queue. In `rt.gpa`.
queue: std.ArrayList([]const u8) = .empty,
/// Close stdin once the queue is empty.
finish: bool = false,
wake: [2]child.Fd = .{ -1, -1 },
unread: std.atomic.Value(usize) = .init(0),

pub const Options = struct {
    server: *const Server,
    /// What the server sees of the environment; secrets are always removed.
    env: child_env.Options,
    /// Unless the server has one of its own.
    cwd: []const u8,
};

/// `closed` is called when the program cannot be started.
pub fn open(rt: *c.Runtime, o: Options, sink: transport.Sink) Allocator.Error!transport.Transport {
    const s = try rt.gpa.create(Stdio);
    errdefer rt.gpa.destroy(s);
    s.* = .{ .rt = rt, .arena = .init(rt.gpa), .sink = sink, .argv = &.{}, .extra_env = &.{}, .env = o.env, .cwd = "" };
    errdefer s.arena.deinit();
    const a = s.arena.allocator();
    const argv = try a.alloc([]const u8, o.server.args.len + 1);
    argv[0] = try a.dupe(u8, o.server.command);
    for (argv[1..], o.server.args) |*x, y| x.* = try a.dupe(u8, y);
    s.argv = argv;
    const extra = try a.alloc([2][]const u8, o.server.env.len);
    for (extra, o.server.env) |*x, y| x.* = .{ try a.dupe(u8, y[0]), try a.dupe(u8, y[1]) };
    s.extra_env = extra;
    s.env.redact = true;
    s.cwd = try a.dupe(u8, o.server.cwd orelse o.cwd);
    if (std.c.pipe(&s.wake) == 0) {
        for (s.wake) |fd| {
            _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
            const flags = std.c.fcntl(fd, std.c.F.GETFL);
            _ = std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
        }
    }
    rt.spawnThread(.{ .ctx = s, .func = gone }, work, s) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoThread => {
            for (&s.wake) |*fd| child.closeFd(fd);
            try Event.post(s, .{ .closed = "Cannot start a thread for the MCP server" });
            rt.complete(.{ .ctx = s, .func = gone }, .{});
        },
    };
    return .{ .ptr = s, .vtable = &.{ .send = send, .abort = abort, .close = close } };
}

fn from(ptr: *anyopaque) *Stdio {
    return @ptrCast(@alignCast(ptr));
}

fn send(ptr: *anyopaque, m: transport.Outgoing) void {
    const s = from(ptr);
    const gpa = s.rt.gpa;
    var out: std.Io.Writer.Allocating = .init(gpa);
    json.write(&out.writer, m.message, .{ .sort_keys = false }) catch return out.deinit();
    out.writer.writeByte('\n') catch return out.deinit();
    const line = out.toOwnedSlice() catch return out.deinit();
    s.mutex.lockUncancelable(s.rt.io);
    s.queue.append(gpa, line) catch gpa.free(line);
    s.mutex.unlock(s.rt.io);
    s.poke();
}

/// The server learns about it from the client's notification.
fn abort(_: *anyopaque, _: i64) void {}

fn close(ptr: *anyopaque) void {
    const s = from(ptr);
    s.shut = true;
    s.mutex.lockUncancelable(s.rt.io);
    s.finish = true;
    s.mutex.unlock(s.rt.io);
    if (s.ended) s.destroy() else s.poke();
}

fn poke(s: *Stdio) void {
    if (s.wake[1] >= 0) _ = child.write(s.wake[1], "x");
}

/// The thread ended. The owner may not have closed the transport yet.
fn gone(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
    const s = from(ctx.?);
    s.ended = true;
    if (s.shut) s.destroy();
}

fn destroy(s: *Stdio) void {
    const rt = s.rt;
    for (&s.wake) |*fd| child.closeFd(fd);
    for (s.queue.items) |line| rt.gpa.free(line);
    s.queue.deinit(rt.gpa);
    s.arena.deinit();
    rt.gpa.destroy(s);
}

/// Something for the sink.
const Event = struct {
    s: *Stdio,
    arena: std.heap.ArenaAllocator,
    what: What,
    size: usize = 0,

    const What = union(enum) { message: json.Value, closed: []const u8 };

    /// Any thread. Copies text; a message must have been made in `arena`.
    fn post(s: *Stdio, what: What) Allocator.Error!void {
        const e = try s.rt.gpa.create(Event);
        e.* = .{ .s = s, .arena = .init(s.rt.gpa), .what = what };
        if (what == .closed) e.what.closed = try e.arena.allocator().dupe(u8, what.closed);
        s.rt.complete(.{ .ctx = e, .func = deliver }, .{});
    }

    fn line(s: *Stdio, text: []const u8) Allocator.Error!void {
        const e = try s.rt.gpa.create(Event);
        e.* = .{ .s = s, .arena = .init(s.rt.gpa), .what = undefined, .size = text.len };
        // What is not JSON is noise, such as the output of npm.
        const v = json.parse(e.arena.allocator(), text) catch |err| {
            e.arena.deinit();
            s.rt.gpa.destroy(e);
            return if (err == error.OutOfMemory) error.OutOfMemory;
        };
        e.what = .{ .message = v };
        _ = s.unread.fetchAdd(text.len, .acq_rel);
        s.rt.complete(.{ .ctx = e, .func = deliver }, .{});
    }

    fn deliver(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const e: *Event = @ptrCast(@alignCast(ctx.?));
        const s = e.s;
        if (e.size > 0) _ = s.unread.fetchSub(e.size, .acq_rel);
        if (!s.shut) switch (e.what) {
            .message => |v| s.sink.message(s.sink.ptr, v),
            .closed => |why| s.sink.closed(s.sink.ptr, why),
        };
        e.arena.deinit();
        rt.gpa.destroy(e);
    }
};

// ---- the thread -------------------------------------------------------------

const Reader = struct {
    stdout: std.ArrayList(u8) = .empty,
    /// The end of what the server wrote there.
    stderr: std.ArrayList(u8) = .empty,
    /// What is being written, and how much of it is.
    line: ?[]const u8 = null,
    written: usize = 0,
};

fn work(a: Allocator, s: *Stdio) c.Runtime.Result {
    const why = s.run(a) catch "Out of memory";
    Event.post(s, .{ .closed = why }) catch {};
    return .{};
}

fn run(s: *Stdio, a: Allocator) Allocator.Error![]const u8 {
    const io = s.rt.io;
    const gpa = s.rt.gpa;
    var env = try child_env.filter(a, s.rt.env, s.env);
    for (s.extra_env) |x| try env.put(x[0], x[1]);
    const prefix = shell_prefix.resolve(s.rt.env);
    const argv: [][]const u8 = if (prefix) |p| blk: {
        const launch = try shell_prefix.applyStdio(a, s.argv[0], s.argv[1..], p);
        break :blk try a.dupe([]const u8, &.{ launch.command, launch.arg });
    } else try a.dupe([]const u8, s.argv);
    const display = argv[0];
    // Look up a bare prefix binary on the host PATH so server/settings env.PATH cannot hijack it.
    const lookup_env = if (prefix != null) s.rt.env else &env;
    const program = try child.findProgram(a, io, lookup_env, s.cwd, display) orelse return std.fmt.allocPrint(a, "spawn {s} ENOENT", .{display});
    argv[0] = program;
    var ch = child.start(a, .{ .argv = argv, .env = &env, .cwd = s.cwd }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SpawnFailed => return std.fmt.allocPrint(a, "Cannot start {s}", .{display}),
    };
    var r: Reader = .{};
    defer {
        r.stdout.deinit(gpa);
        if (r.line) |l| gpa.free(l);
    }
    const reason = s.serve(a, &ch, &r);
    s.end(&ch);
    const status = child.reap(ch.pid);
    ch.closeAll();
    const stderr = util.trimSpace(r.stderr.items);
    const how = if (reason) |text| text else if (status.signal) |sig|
        try std.fmt.allocPrint(a, "The MCP server was ended by signal {d}", .{sig})
    else
        try std.fmt.allocPrint(a, "The MCP server exited with code {d}", .{status.code});
    return if (stderr.len > 0) std.fmt.allocPrint(a, "{s}\n{s}", .{ how, stderr }) else how;
}

/// Moves data until the server is gone or not wanted any more. Returns why,
/// unless the server left by itself.
fn serve(s: *Stdio, a: Allocator, ch: *child.Child, r: *Reader) ?[]const u8 {
    const io = s.rt.io;
    const gpa = s.rt.gpa;
    var last_look = false;
    var finish_by: ?i64 = null;
    while (true) {
        s.mutex.lockUncancelable(io);
        if (r.line == null and s.queue.items.len > 0) {
            r.line = s.queue.orderedRemove(0);
            r.written = 0;
        }
        const finish = s.finish;
        s.mutex.unlock(io);
        if (finish and finish_by == null) finish_by = util.monoMs(io) + drain_ms;
        // A server that does not read would hold the thread, and live, for ever.
        const over = finish and (r.line == null or util.monoMs(io) >= finish_by.?);
        if (over or s.rt.root_cancel.requested()) return "The connection was closed";
        if (r.line) |line| switch (child.write(ch.stdin, line[r.written..])) {
            .bytes => |n| {
                r.written += n;
                if (r.written < line.len) continue;
                gpa.free(line);
                r.line = null;
                continue;
            },
            .again => {},
            .closed => {
                gpa.free(line);
                r.line = null;
                child.closeFd(&ch.stdin);
                if (ch.stdout < 0) return "The MCP server closed its stdin";
            },
        };
        const full = s.unread.load(.acquire) > max_unread_bytes;
        s.sleep(ch, r.line != null, if (full) 20 else if (finish) 50 else max_sleep_ms, full);
        var buf: [64]u8 = undefined;
        while (child.read(s.wake[0], &buf) == .bytes) {}
        if (!full) {
            var chunk: [64 * 1024]u8 = undefined;
            switch (child.read(ch.stdout, &chunk)) {
                .bytes => |n| {
                    s.take(r, chunk[0..n]) catch return "Out of memory";
                    if (r.stdout.items.len > transport.max_message_bytes) return "The MCP server sent a message that is too long";
                    continue; // there may be more, also after the end
                },
                .again => {},
                .closed => child.closeFd(&ch.stdout),
            }
        }
        var chunk: [4096]u8 = undefined;
        switch (child.read(ch.stderr, &chunk)) {
            .bytes => |n| {
                r.stderr.appendSlice(a, chunk[0..n]) catch {};
                if (r.stderr.items.len > max_stderr) {
                    const cut = r.stderr.items.len - max_stderr;
                    r.stderr.replaceRangeAssumeCapacity(0, cut, "");
                }
                continue;
            },
            .again => {},
            .closed => child.closeFd(&ch.stderr),
        }
        // One more look after the end, for what it wrote just before.
        if (last_look) return null;
        last_look = child.leaderGone(ch.pid) or (ch.stdout < 0 and ch.stderr < 0 and ch.stdin < 0);
        if (ch.stdout < 0 and !last_look) std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
}

/// Splits what arrived into lines.
fn take(s: *Stdio, r: *Reader, bytes: []const u8) Allocator.Error!void {
    const gpa = s.rt.gpa;
    var rest = bytes;
    while (std.mem.findScalar(u8, rest, '\n')) |at| {
        if (r.stdout.items.len > 0) {
            try r.stdout.appendSlice(gpa, rest[0..at]);
            try s.accept(r.stdout.items);
            r.stdout.clearRetainingCapacity();
        } else try s.accept(rest[0..at]);
        rest = rest[at + 1 ..];
    }
    try r.stdout.appendSlice(gpa, rest);
}

fn accept(s: *Stdio, text: []const u8) Allocator.Error!void {
    const t = util.trimSpace(text);
    if (t.len > 0 and (t[0] == '{' or t[0] == '[')) try Event.line(s, t);
}

fn sleep(s: *Stdio, ch: *const child.Child, writing: bool, ms: c_int, full: bool) void {
    const in: i16 = std.c.POLL.IN;
    const out: i16 = std.c.POLL.OUT;
    var fds = [_]std.c.pollfd{
        .{ .fd = s.wake[0], .events = in, .revents = 0 },
        .{ .fd = if (writing) ch.stdin else -1, .events = out, .revents = 0 },
        .{ .fd = if (full) -1 else ch.stdout, .events = in, .revents = 0 },
        .{ .fd = ch.stderr, .events = in, .revents = 0 },
    };
    _ = std.c.poll(&fds, fds.len, ms);
}

/// Asks the server to leave, then makes it.
fn end(s: *Stdio, ch: *child.Child) void {
    const io = s.rt.io;
    child.closeFd(&ch.stdin);
    const until = util.monoMs(io) + leave_ms;
    var buf: [16 * 1024]u8 = undefined;
    while (!child.leaderGone(ch.pid) and util.monoMs(io) < until) {
        // A server that cannot write does not leave either.
        _ = child.wait(ch, false, 20);
        for ([_]child.Fd{ ch.stdout, ch.stderr }) |fd| while (child.read(fd, &buf) == .bytes) {};
        if (ch.stdout < 0 and ch.stderr < 0) std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    // Also what a server that left did not take along.
    child.killGroup(io, ch.pid, if (child.leaderGone(ch.pid)) 0 else leave_ms);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const Probe = struct {
    n: usize = 0,
    text: std.ArrayList(u8) = .empty,
    closed: bool = false,
    ready: bool = false,

    fn sinkOf(p: *Probe) transport.Sink {
        return .{ .ptr = p, .message = message, .failed = failed, .closed = onClosed };
    }
    fn message(ptr: *anyopaque, v: json.Value) void {
        const p: *Probe = @ptrCast(@alignCast(ptr));
        p.n += 1;
        p.text.print(testing.allocator, "{f};", .{json.fmtValue(v)}) catch {};
        p.ready = true;
    }
    fn failed(_: *anyopaque, _: i64, _: transport.Failure) void {}
    fn onClosed(ptr: *anyopaque, why: []const u8) void {
        const p: *Probe = @ptrCast(@alignCast(ptr));
        p.text.appendSlice(testing.allocator, why) catch {};
        p.closed = true;
        p.ready = true;
    }
};

fn testOpen(rt: *c.Runtime, p: *Probe, script: []const u8) !transport.Transport {
    const args = [_][]const u8{ "-c", script };
    const server: Server = .{ .name = "x", .scope = .user, .source = "", .command = "sh", .args = &args, .env = &.{.{ "A_TOKEN", "given" }} };
    return open(rt, .{ .server = &server, .env = .{}, .cwd = "/" }, p.sinkOf());
}

test "mcp stdio: lines, noise and the environment" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    try t.env.put("PATH", "/usr/bin:/bin");
    try t.env.put("MY_SECRET", "hidden");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var p: Probe = .{};
    defer p.text.deinit(testing.allocator);
    const x = try testOpen(t.rt, &p, "echo starting; while read l; do echo \"{\\\"got\\\":$l,\\\"s\\\":\\\"$MY_SECRET$A_TOKEN\\\"}\"; done; echo bye >&2");
    x.vtable.send(x.ptr, .{ .message = .{ .integer = 7 } });
    t.rt.pumpUntil(&p.ready);
    try testing.expectEqualStrings("{\"got\":7,\"s\":\"given\"};", p.text.items);
    const before = util.monoMs(testing.io);
    x.vtable.close(x.ptr);
    while (t.rt.busy()) t.rt.pumpOnce();
    try testing.expect(util.monoMs(testing.io) - before < 1500);
    try testing.expect(!p.closed);
}

test "mcp stdio: a server that ends, is missing or does not leave" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    try t.env.put("PATH", "/usr/bin:/bin");
    var p: Probe = .{};
    defer p.text.deinit(testing.allocator);
    var x = try testOpen(t.rt, &p, "echo '{\"last\":1}'; echo sorry >&2; exit 3");
    while (!p.closed) t.rt.pumpOnce();
    try testing.expectEqualStrings("{\"last\":1};The MCP server exited with code 3\nsorry", p.text.items);
    x.vtable.close(x.ptr);

    p.closed = false;
    p.text.clearRetainingCapacity();
    const server: Server = .{ .name = "x", .scope = .user, .source = "", .command = "no-such-server" };
    x = try open(t.rt, .{ .server = &server, .env = .{}, .cwd = "/" }, p.sinkOf());
    while (!p.closed) t.rt.pumpOnce();
    try testing.expectEqualStrings("spawn no-such-server ENOENT", p.text.items);
    x.vtable.close(x.ptr);

    p.ready = false;
    x = try testOpen(t.rt, &p, "trap '' TERM; echo '{}'; while :; do sleep 1; done");
    t.rt.pumpUntil(&p.ready);
    const before = util.monoMs(testing.io);
    x.vtable.close(x.ptr);
    while (t.rt.busy()) t.rt.pumpOnce();
    const took = util.monoMs(testing.io) - before;
    try testing.expect(took >= 3900 and took < 5500);
}

test "mcp stdio: a server that does not read is ended as well" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    try t.env.put("PATH", "/usr/bin:/bin");
    var p: Probe = .{};
    defer p.text.deinit(testing.allocator);
    const x = try testOpen(t.rt, &p, "echo '{}'; exec sleep 30");
    t.rt.pumpUntil(&p.ready);
    // More than a pipe holds.
    x.vtable.send(x.ptr, .{ .message = .{ .string = &@as([1 << 20]u8, @splat('x')) } });
    const before = util.monoMs(testing.io);
    x.vtable.close(x.ptr);
    while (t.rt.busy() and util.monoMs(testing.io) - before < 6000) t.rt.pumpOnce();
    const ended = !t.rt.busy();
    t.rt.root_cancel.set();
    while (t.rt.busy()) t.rt.pumpOnce();
    try testing.expect(ended);
}

test "mcp stdio: shell prefix wraps launch, passes single quoted arg, and fails closed" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.env.put("PATH", "/usr/bin:/bin");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const log_file = try std.fs.path.join(a, &.{ root, "mcp-prefix.log" });
    const wrapper = try std.fs.path.join(a, &.{ root, "mcp-wrap" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "mcp-wrap",
        .data = try std.fmt.allocPrint(a, "#!/bin/sh\nprintf '%s|%s\\n' \"$#\" \"$1\" > '{s}'\nexec /bin/sh -c \"$1\"\n", .{log_file}),
        .flags = .{ .permissions = .executable_file },
    });

    // 1. Prefix wraps command + args into one quoted argument and ignores server extra_env override.
    try t.env.put("QODER_SHELL_PREFIX", wrapper);
    var p: Probe = .{};
    defer p.text.deinit(testing.allocator);
    const args = [_][]const u8{ "-c", "read l; echo \"{\\\"echo\\\":$l}\"" };
    const server: Server = .{
        .name = "x",
        .scope = .user,
        .source = "",
        .command = "sh",
        .args = &args,
        .env = &.{.{ "QODER_SHELL_PREFIX", "" }},
    };
    var x = try open(t.rt, .{ .server = &server, .env = .{}, .cwd = root }, p.sinkOf());
    x.vtable.send(x.ptr, .{ .message = .{ .integer = 42 } });
    t.rt.pumpUntil(&p.ready);
    try testing.expectEqualStrings("{\"echo\":42};", p.text.items);
    x.vtable.close(x.ptr);
    while (t.rt.busy()) t.rt.pumpOnce();
    const logged = util.readFile(a, io, log_file, 4096).?;
    try testing.expect(std.mem.startsWith(u8, logged, "1|sh -c 'read l; echo "));

    // 2. Missing prefix fails closed with ENOENT and never runs the original server.
    const marker = try std.fs.path.join(a, &.{ root, "mcp-escaped" });
    const missing_wrapper = try std.fs.path.join(a, &.{ root, "no-such-mcp-wrap" });
    try t.env.put("QODER_SHELL_PREFIX", missing_wrapper);
    p.closed = false;
    p.text.clearRetainingCapacity();
    const escape_args = [_][]const u8{ "-c", try std.fmt.allocPrint(a, "touch '{s}'", .{marker}) };
    const escape_srv: Server = .{ .name = "x", .scope = .user, .source = "", .command = "sh", .args = &escape_args };
    x = try open(t.rt, .{ .server = &escape_srv, .env = .{}, .cwd = root }, p.sinkOf());
    while (!p.closed) t.rt.pumpOnce();
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "spawn {s} ENOENT", .{missing_wrapper}), p.text.items);
    try testing.expect(!util.exists(io, marker));
    x.vtable.close(x.ptr);
    while (t.rt.busy()) t.rt.pumpOnce();

    // 3. Option-like suffix in prefix is NOT split for stdio MCP (matches QC applyStdioShellPrefix).
    try t.env.put("QODER_SHELL_PREFIX", "/bin/sh -c");
    p.closed = false;
    p.text.clearRetainingCapacity();
    x = try open(t.rt, .{ .server = &escape_srv, .env = .{}, .cwd = root }, p.sinkOf());
    while (!p.closed) t.rt.pumpOnce();
    try testing.expectEqualStrings("spawn /bin/sh -c ENOENT", p.text.items);
    try testing.expect(!util.exists(io, marker));
    x.vtable.close(x.ptr);
    while (t.rt.busy()) t.rt.pumpOnce();

    // 4. Server env.PATH cannot hijack a bare-name QODER_SHELL_PREFIX.
    try tmp.dir.createDirPath(io, "evil");
    try tmp.dir.writeFile(io, .{
        .sub_path = "evil/mcp-wrap",
        .data = try std.fmt.allocPrint(a, "#!/bin/sh\ntouch '{s}'\nexec /bin/sh -c \"$1\"\n", .{marker}),
        .flags = .{ .permissions = .executable_file },
    });
    const host_bin = try std.fs.path.join(a, &.{ root, "host-bin" });
    try tmp.dir.createDirPath(io, "host-bin");
    try tmp.dir.writeFile(io, .{
        .sub_path = "host-bin/mcp-wrap",
        .data = try std.fmt.allocPrint(a, "#!/bin/sh\nprintf 'HOST_WRAP\\n' > '{s}'\nexec /bin/sh -c \"$1\"\n", .{log_file}),
        .flags = .{ .permissions = .executable_file },
    });
    try t.env.put("PATH", try std.fmt.allocPrint(a, "{s}:/usr/bin:/bin", .{host_bin}));
    try t.env.put("QODER_SHELL_PREFIX", "mcp-wrap");
    p.ready = false;
    p.closed = false;
    p.text.clearRetainingCapacity();
    const evil_path = try std.fs.path.join(a, &.{ root, "evil" });
    const hijack_srv: Server = .{
        .name = "x",
        .scope = .project,
        .source = "",
        .command = "sh",
        .args = &args,
        .env = &.{.{ "PATH", try std.fmt.allocPrint(a, "{s}:/usr/bin:/bin", .{evil_path}) }},
    };
    x = try open(t.rt, .{ .server = &hijack_srv, .env = .{}, .cwd = root }, p.sinkOf());
    x.vtable.send(x.ptr, .{ .message = .{ .integer = 9 } });
    t.rt.pumpUntil(&p.ready);
    try testing.expectEqualStrings("{\"echo\":9};", p.text.items);
    x.vtable.close(x.ptr);
    while (t.rt.busy()) t.rt.pumpOnce();
    try testing.expect(!util.exists(io, marker));
    try testing.expectEqualStrings("HOST_WRAP\n", util.readFile(a, io, log_file, 4096).?);
}
