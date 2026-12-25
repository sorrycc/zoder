//! Runs a hook that is a command: JSON on stdin, an answer on stdout. Follows
//! QC `core/hooks/hookRunner.ts`. A job starts the process, moves the data and
//! watches time and cancellation. When a hook takes too long its outcome is
//! reported at once; the job then ends the process group.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const util = @import("../base/util.zig");
const child = @import("../base/child.zig");
const child_env = @import("../base/env.zig");
const shell_prefix = @import("../base/shell_prefix.zig");
const session_env = @import("session_env.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;

/// Of stdout and of stderr. The rest is read and dropped.
const max_stream_bytes = 4 << 20;
const progress_ms = 1000;
/// Between SIGTERM and SIGKILL after a cancellation.
const cancel_grace_ms = 2000;
const poll_ms = 25;
/// Reads after the end of the hook: at least what a pipe can hold.
const max_last_reads = 64;

pub const Options = struct {
    command: types.Command,
    event: c.HookEvent,
    /// What the hook reads.
    input: []const u8,
    cwd: []const u8,
    /// The project of the session, also when an agent works elsewhere.
    project_root: []const u8,
    env: child_env.Options,
    timeout_ms: u64,
    cancel: *const c.Cancel,
    /// Used after a sync hook dynamically detaches via `{"async": true}`.
    bg_cancel: ?*const c.Cancel = null,
    lenient: bool = false,
    /// True for non-rewake background hooks: parse JSON regardless of exit code.
    async_response: bool = false,
    /// Where the hook can write `export` lines.
    env_file: ?[]const u8 = null,
    on_progress: ?Progress = null,
    /// When set, a first stdout line of `{"async": true}` detaches the process
    /// into the background: `on_detach` runs on the main thread right away,
    /// and `cont` receives the final output when the child later exits.
    on_detach: ?Detach = null,
};

pub const Detach = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *c.Runtime) void,
};

/// Main thread, at most once a second while the hook prints, and before its
/// end. The strings are valid only during the call.
pub const Progress = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *const types.Response) void,
};

/// Also delivers what the hook wrote to `env_file`.
pub const Cont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *c.Runtime, *const types.Ended, exports: []const u8) void,
};

const Run = struct {
    rt: *c.Runtime,
    arena: std.heap.ArenaAllocator,
    o: Options,
    cont: Cont,
    ended: types.Ended = .{},
    exports: []const u8 = "",
    // Only the job uses the rest.
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    both: std.ArrayList(u8) = .empty,
    dropped: bool = false,
    shown: usize = 0,
    header_checked: bool = false,
    detached: bool = false,

    fn notifyDetach(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const r: *Run = @ptrCast(@alignCast(ctx.?));
        if (r.o.on_detach) |d| d.func(d.ctx, rt);
    }

    fn report(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const r: *Run = @ptrCast(@alignCast(ctx.?));
        r.cont.func(r.cont.ctx, rt, &r.ended, r.exports);
    }

    fn gone(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const r: *Run = @ptrCast(@alignCast(ctx.?));
        r.arena.deinit();
        rt.gpa.destroy(r);
    }

    // ---- the job ------------------------------------------------------------

    fn work(_: Allocator, r: *Run) c.Runtime.Result {
        r.all() catch r.finish(.{ .failure = "Out of memory" });
        return .{};
    }

    /// The outcome is on its way to the main thread; do not touch it again.
    fn finish(r: *Run, ended: types.Ended) void {
        r.ended = ended;
        r.rt.complete(.{ .ctx = r, .func = report }, .{});
    }

    fn fail(r: *Run, text: []const u8) void {
        r.finish(.{ .failure = text, .exit_code = 1, .response = .{ .stderr = text, .output = text, .exit_code = null, .outcome = .@"error" } });
    }

    fn all(r: *Run) Allocator.Error!void {
        const a = r.arena.allocator();
        const io = r.rt.io;
        const o = &r.o;
        var env = try child_env.filter(a, r.rt.env, o.env);
        for ([_][]const u8{ "QODER_PROJECT_DIR", "CLAUDE_PROJECT_DIR" }) |name| try env.put(name, o.project_root);
        if (o.env_file) |file| {
            if (session_env.create(io, file)) |_| try env.put("QODER_ENV_FILE", file) else |_| o.env_file = null;
        }
        const argv = try r.argument(a, &env) orelse return r.fail(try std.fmt.allocPrint(a, "Cannot find the program of the hook: {s}", .{o.command.command}));
        const start_ms = util.monoMs(io);
        var ch = child.start(a, .{ .argv = argv, .env = &env, .cwd = o.cwd }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SpawnFailed => return r.fail("Cannot start a process for the hook"),
        };
        defer ch.closeAll();

        const why = r.serve(&ch, start_ms);
        if (why != .exited) {
            r.flush();
            const text = if (why == .timeout) try std.fmt.allocPrint(a, "Hook timed out after {d}s", .{@as(f64, @floatFromInt(o.timeout_ms)) / 1000}) else "Hook cancelled";
            if (o.env_file) |file| _ = session_env.take(a, io, file, false);
            r.finish(.{ .failure = text, .response = r.response(null, .cancelled, null) });
            // Nobody waits for the rest.
            child.killGroup(io, ch.pid, if (why == .timeout) 0 else cancel_grace_ms);
            _ = child.reap(ch.pid);
            return;
        }
        // What is still in the pipes. A process left behind may keep them open,
        // and may never stop writing.
        var left: usize = max_last_reads;
        while (left > 0 and r.drain(&ch)) left -= 1;
        // A fast hook may print `{"async": true}\n...` and exit before `serve()`
        // drained stdout; check the first line here so it still detaches cleanly.
        if (!r.header_checked and r.o.on_detach != null) {
            if (std.mem.findScalar(u8, r.stdout.items, '\n')) |nl| {
                r.header_checked = true;
                if (types.isAsyncHeaderLine(a, r.o.event, r.stdout.items[0..nl]) catch false) {
                    r.detached = true;
                    r.rt.complete(.{ .ctx = r, .func = notifyDetach }, .{});
                }
            }
        }
        const status = child.reap(ch.pid);
        r.flush();
        if (o.env_file) |file| r.exports = session_env.take(a, io, file, status.code == 0);
        r.finish(try r.interpret(a, status));
    }

    const Why = enum { exited, timeout, canceled };

    fn serve(r: *Run, ch: *child.Child, start_ms: i64) Why {
        const io = r.rt.io;
        var rest = r.o.input;
        var next_progress: i64 = std.math.maxInt(i64);
        while (true) {
            // Looking first means that output written before the end is read.
            const gone_ = child.leaderGone(ch.pid);
            if (gone_) return .exited;
            const now = util.monoMs(io);
            const active_cancel = if (r.detached) (r.o.bg_cancel orelse r.o.cancel) else r.o.cancel;
            if (active_cancel.requested()) return .canceled;
            if (now - start_ms >= r.o.timeout_ms) return .timeout;
            const ready = child.wait(ch, rest.len > 0, poll_ms);
            if (ready.stdin or rest.len == 0) if (ch.stdin >= 0) {
                if (rest.len > 0) switch (child.write(ch.stdin, rest)) {
                    .bytes => |n| rest = rest[n..],
                    .again => {},
                    .closed => rest = "", // it does not want to know
                };
                if (rest.len == 0) child.closeFd(&ch.stdin);
            };
            if (r.drain(ch)) {
                if (next_progress == std.math.maxInt(i64)) next_progress = now + progress_ms;
                if (!r.header_checked and r.o.on_detach != null) {
                    if (std.mem.findScalar(u8, r.stdout.items, '\n')) |nl| {
                        r.header_checked = true;
                        const first_line = r.stdout.items[0..nl];
                        if (types.isAsyncHeaderLine(r.arena.allocator(), r.o.event, first_line) catch false) {
                            r.detached = true;
                            r.rt.complete(.{ .ctx = r, .func = notifyDetach }, .{});
                        }
                    }
                }
            }
            if (now >= next_progress) {
                r.flush();
                next_progress = now + progress_ms;
            }
            // Without open pipes `wait` returns at once.
            if (ch.stdout < 0 and ch.stderr < 0) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
    }

    /// Reads what is there. True when there was something.
    fn drain(r: *Run, ch: *child.Child) bool {
        var buf: [16 * 1024]u8 = undefined;
        var some = false;
        for ([_]*child.Fd{ &ch.stdout, &ch.stderr }, [_]*std.ArrayList(u8){ &r.stdout, &r.stderr }) |fd, list| {
            if (fd.* < 0) continue;
            switch (child.read(fd.*, &buf)) {
                .bytes => |n| {
                    some = true;
                    r.keep(list, buf[0..n]);
                },
                .again => {},
                .closed => child.closeFd(fd),
            }
        }
        return some;
    }

    fn keep(r: *Run, list: *std.ArrayList(u8), bytes: []const u8) void {
        const n = @min(bytes.len, max_stream_bytes - list.items.len);
        if (n < bytes.len) r.dropped = true;
        const a = r.arena.allocator();
        list.appendSlice(a, bytes[0..n]) catch return;
        r.both.appendSlice(a, bytes[0..n]) catch {};
    }

    const Snapshot = struct {
        progress: Progress,
        response: types.Response,

        fn show(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const s: *Snapshot = @ptrCast(@alignCast(ctx.?));
            s.progress.func(s.progress.ctx, &s.response);
            for ([_][]const u8{ s.response.stdout, s.response.stderr, s.response.output }) |x| rt.gpa.free(x);
            rt.gpa.destroy(s);
        }
    };

    /// Hands the output so far to the main thread when there is more than last
    /// time.
    fn flush(r: *Run) void {
        const p = r.o.on_progress orelse return;
        if (r.both.items.len == r.shown) return;
        r.shown = r.both.items.len;
        const gpa = r.rt.gpa;
        const s = gpa.create(Snapshot) catch return;
        const copies = [_][]u8{
            gpa.dupe(u8, r.stdout.items) catch return gpa.destroy(s),
            gpa.dupe(u8, r.stderr.items) catch @panic("out of memory"),
            gpa.dupe(u8, r.both.items) catch @panic("out of memory"),
        };
        s.* = .{ .progress = p, .response = .{ .stdout = copies[0], .stderr = copies[1], .output = copies[2] } };
        r.rt.complete(.{ .ctx = s, .func = Snapshot.show }, .{});
    }

    fn response(r: *Run, code: ?i32, outcome: @FieldType(types.Response, "outcome"), stderr: ?[]const u8) types.Response {
        return .{ .stdout = r.stdout.items, .stderr = stderr orelse r.stderr.items, .output = r.both.items, .exit_code = code, .outcome = outcome };
    }

    fn interpret(r: *Run, a: Allocator, status: child.Status) Allocator.Error!types.Ended {
        if (r.dropped) try r.stderr.print(a, "\n[output beyond {d} MiB was dropped]", .{max_stream_bytes >> 20});
        // QC counts a hook that a signal ended as one that said nothing.
        const code = if (status.signal != null) 0 else status.code;
        const stderr = util.trimSpace(r.stderr.items);
        if (r.o.async_response or r.detached) {
            const eff = try types.readAsyncJson(a, r.o.event, r.stdout.items);
            const outcome: @FieldType(types.Response, "outcome") = if (code == 0) .success else .@"error";
            return .{
                .effect = eff,
                .failure = if (code != 0 and eff == null) (if (stderr.len > 0) stderr else "No stderr output") else "",
                .exit_code = code,
                .response = r.response(code, outcome, null),
            };
        }
        switch (code) {
            0 => {},
            2 => {
                var eff = types.blocking(if (stderr.len > 0) stderr else "Hook blocked with exit code 2");
                eff.display_reason = try std.fmt.allocPrint(a, "{t} hook blocked with exit code 2", .{r.o.event});
                if (r.o.event == .Stop or r.o.event == .SubagentStop) {
                    eff.stop_stderr = if (r.stderr.items.len > 0) r.stderr.items else "Hook blocked with exit code 2";
                }
                return .{ .effect = eff, .exit_code = 2, .response = r.response(2, .@"error", null) };
            },
            else => return .{ .failure = if (stderr.len > 0) stderr else "No stderr output", .exit_code = code, .response = r.response(code, .@"error", null) },
        }
        const reader: types.Reader = .{ .event = r.o.event, .lenient = r.o.lenient };
        return switch (try reader.read(a, r.stdout.items)) {
            .effect => |x| .{ .effect = x, .exit_code = 0, .response = r.response(0, .success, null) },
            .bad => |why| .{ .failure = why, .exit_code = 1, .response = r.response(1, .@"error", why) },
        };
    }

    fn argument(r: *Run, a: Allocator, env: *const std.process.Environ.Map) Allocator.Error!?[]const []const u8 {
        const io = r.rt.io;
        const x = r.o.command;
        if (x.args) |args| {
            const argv = try a.alloc([]const u8, args.len + 1);
            argv[0] = try child.findProgram(a, io, env, r.o.cwd, try r.expand(a, x.command)) orelse return null;
            for (argv[1..], args) |*y, s| y.* = try r.expand(a, s);
            return argv;
        }
        if (x.shell == .powershell) {
            const program = try child.findProgram(a, io, env, r.o.cwd, "pwsh") orelse return null;
            const text = try std.fmt.allocPrint(a, "{s}; if ($LASTEXITCODE -ne 0) {{ exit $LASTEXITCODE }}", .{try r.expand(a, x.command)});
            return try a.dupe([]const u8, &.{ program, "-NoProfile", "-NonInteractive", "-Command", text });
        }
        const prefix = shell_prefix.resolve(r.rt.env);
        // Resolve the outer shell from host PATH when prefixed so settings.json env.PATH cannot spoof bash.
        const program = try child.findProgram(a, io, if (prefix != null) r.rt.env else env, r.o.cwd, "bash") orelse "/bin/sh";
        const command = if (prefix) |p|
            try shell_prefix.wrapPosixCommand(a, x.command, p)
        else
            x.command;
        return try a.dupe([]const u8, &.{ program, "-c", command });
    }

    /// Without a shell nobody else fills these in.
    fn expand(r: *Run, a: Allocator, s: []const u8) Allocator.Error![]const u8 {
        const once = try util.replaceAll(a, s, "${QODER_PROJECT_DIR}", r.o.project_root);
        return util.replaceAll(a, once, "${CLAUDE_PROJECT_DIR}", r.o.project_root);
    }
};

/// Main thread. `cont` runs exactly once, never from inside this call. Copies
/// the options; what `env` points to and `cancel` must stay valid.
pub fn start(rt: *c.Runtime, o: Options, cont: Cont) Allocator.Error!void {
    const r = try rt.gpa.create(Run);
    errdefer rt.gpa.destroy(r);
    r.* = .{ .rt = rt, .arena = .init(rt.gpa), .o = o, .cont = cont };
    errdefer r.arena.deinit();
    const a = r.arena.allocator();
    r.o.command.command = try a.dupe(u8, o.command.command);
    if (o.command.args) |args| {
        const own = try a.alloc([]const u8, args.len);
        for (own, args) |*x, s| x.* = try a.dupe(u8, s);
        r.o.command.args = own;
    }
    r.o.input = try a.dupe(u8, o.input);
    r.o.cwd = try a.dupe(u8, o.cwd);
    r.o.project_root = try a.dupe(u8, o.project_root);
    if (o.env_file) |f| r.o.env_file = try a.dupe(u8, f);
    try rt.spawn(.{ .ctx = r, .func = Run.gone }, Run.work, r);
}

/// Variables that only plugins have. Left alone they would become empty, and
/// the error of a missing script looks like a refusal.
pub fn pluginProblem(a: Allocator, x: types.Command) Allocator.Error!?[]const u8 {
    const names = [_][]const u8{ "${QODER_PLUGIN_ROOT}", "${QODER_PLUGIN_DATA}", "${CLAUDE_PLUGIN_ROOT}", "${CLAUDE_PLUGIN_DATA}" };
    var found = false;
    for (names) |n| {
        found = found or std.mem.find(u8, x.command, n) != null;
        for (x.args orelse &.{}) |s| found = found or std.mem.find(u8, s, n) != null;
    }
    if (!found) return null;
    return try std.fmt.allocPrint(a, "Hook references ${{QODER_PLUGIN_ROOT}}/${{QODER_PLUGIN_DATA}} but is not associated with a plugin. This variable is only available in hooks defined in a plugin's hooks/hooks.json file, not in settings.json. Command: {s}", .{x.command});
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const Probe = struct {
    t: c.Runtime.Testing,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    cancel: c.Cancel = .{},
    done: bool = false,
    ended: types.Ended = .{},
    exports: []const u8 = "",
    progress: usize = 0,

    fn on(ctx: *anyopaque, _: *c.Runtime, e: *const types.Ended, exports: []const u8) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        const a = p.arena.allocator();
        p.ended = e.*;
        p.ended.failure = a.dupe(u8, e.failure) catch "";
        if (e.effect) |x| {
            p.ended.effect.?.text = a.dupe(u8, x.text) catch "";
            p.ended.effect.?.outcome.reason = a.dupe(u8, x.outcome.reason) catch "";
        }
        p.exports = a.dupe(u8, exports) catch "";
        p.done = true;
    }
    fn onProgress(ctx: *anyopaque, _: *const types.Response) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        p.progress += 1;
    }
    fn run(p: *Probe, o: struct { command: types.Command, event: c.HookEvent = .Stop, input: []const u8 = "{}", timeout_ms: u64 = 10_000, env_file: ?[]const u8 = null }) !types.Ended {
        p.done = false;
        try start(p.t.rt, .{ .command = o.command, .event = o.event, .input = o.input, .cwd = "/", .project_root = "/the project", .env = .{}, .timeout_ms = o.timeout_ms, .cancel = &p.cancel, .env_file = o.env_file, .on_progress = .{ .ctx = p, .func = onProgress } }, .{ .ctx = p, .func = on });
        p.t.rt.pumpUntil(&p.done);
        return p.ended;
    }
};

test "hooks command: input, output and exit codes" {
    var p: Probe = .{ .t = try .init() };
    defer {
        p.t.deinit();
        p.arena.deinit();
    }
    try p.t.env.put("PATH", "/usr/bin:/bin");
    try testing.expectEqualStrings("[1]!/the project", (try p.run(.{ .command = .{ .command = "cat; echo \"!$QODER_PROJECT_DIR\"" }, .input = "[1]" })).effect.?.text);
    try testing.expectEqualStrings("hi /the project", (try p.run(.{ .command = .{ .command = "echo", .args = &.{ "hi", "${QODER_PROJECT_DIR}" } } })).effect.?.text);
    const no = try p.run(.{ .command = .{ .command = "echo no >&2; echo '{\"decision\":\"approve\"}'; exit 2" } });
    try testing.expectEqualStrings("no", no.effect.?.outcome.reason);
    try testing.expect(no.effect.?.outcome.decision == .deny);
    const odd = try p.run(.{ .command = .{ .command = "exit 3" } });
    try testing.expect(odd.effect == null and odd.exit_code.? == 3);
    // Text that only looks like JSON stops a tool, but nothing else.
    try testing.expect((try p.run(.{ .command = .{ .command = "echo '{bad'" }, .event = .PreToolUse })).effect.?.outcome.decision == .deny);
    try testing.expectEqualStrings("{bad", (try p.run(.{ .command = .{ .command = "echo '{bad'" } })).effect.?.text);
    try testing.expect((try p.run(.{ .command = .{ .command = "echo '{\"decision\":1}'" } })).effect == null);
    try testing.expect((try p.run(.{ .command = .{ .command = "no-such-program", .args = &.{} } })).effect == null);
    // Nobody reads a large input.
    try testing.expect((try p.run(.{ .command = .{ .command = "exec true" }, .input = &@as([300_000]u8, @splat('x')) })).effect != null);
    try testing.expect(p.progress > 0);
}

test "hooks command: time, cancellation and what stays behind" {
    var p: Probe = .{ .t = try .init() };
    defer {
        p.t.deinit();
        p.arena.deinit();
    }
    try p.t.env.put("PATH", "/usr/bin:/bin");
    const io = testing.io;
    var before = util.monoMs(io);
    const late = try p.run(.{ .command = .{ .command = "trap '' TERM; sleep 30" }, .timeout_ms = 200 });
    try testing.expect(late.effect == null and late.response.?.outcome == .cancelled);
    try testing.expectEqualStrings("Hook timed out after 0.2s", late.failure);
    // A process in the background does not keep the hook open.
    _ = try p.run(.{ .command = .{ .command = "sleep 30 & echo done" } });
    // Not even one that never stops writing. It ends when the pipe closes.
    _ = try p.run(.{ .command = .{ .command = "yes & echo done" } });
    try testing.expect(util.monoMs(io) - before < 5000);
    before = util.monoMs(io);
    p.cancel.set();
    try testing.expectEqualStrings("Hook cancelled", (try p.run(.{ .command = .{ .command = "trap '' TERM; sleep 30" } })).failure);
    try testing.expect(util.monoMs(io) - before < 1000);
}

test "hooks command: exports" {
    var p: Probe = .{ .t = try .init() };
    defer {
        p.t.deinit();
        p.arena.deinit();
    }
    try p.t.env.put("PATH", "/usr/bin:/bin");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(p.arena.allocator(), "{s}/s/x.sh", .{try tmp.dir.realPathFileAlloc(testing.io, ".", p.arena.allocator())});
    _ = try p.run(.{ .command = .{ .command = "echo 'export A=1' > \"$QODER_ENV_FILE\"" }, .env_file = file });
    try testing.expectEqualStrings("export A=1\n", p.exports);
    _ = try p.run(.{ .command = .{ .command = "echo 'export A=1' > \"$QODER_ENV_FILE\"; exit 1" }, .env_file = file });
    try testing.expectEqualStrings("", p.exports);
}

test "hooks command: shell prefix wraps POSIX shell hooks, skips exec-form, and fails closed" {
    var p: Probe = .{ .t = try .init() };
    defer {
        p.t.deinit();
        p.arena.deinit();
    }
    const a = p.arena.allocator();
    const io = testing.io;
    try p.t.env.put("PATH", "/usr/bin:/bin");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const log_file = try std.fs.path.join(a, &.{ root, "hook-prefix.log" });
    const wrapper = try std.fs.path.join(a, &.{ root, "wrap" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "wrap",
        .data = try std.fmt.allocPrint(a, "#!/bin/sh\nprintf 'HOOK_WRAPPED\\n' >> '{s}'\nexec /bin/sh -c \"$1\"\n", .{log_file}),
        .flags = .{ .permissions = .executable_file },
    });

    // POSIX shell-form hook is wrapped and still receives stdin JSON and env vars.
    try p.t.env.put("QODER_SHELL_PREFIX", wrapper);
    const wrapped = try p.run(.{ .command = .{ .command = "cat; printf ':%s' \"$QODER_PROJECT_DIR\"" }, .input = "[ok]" });
    try testing.expectEqualStrings("[ok]:/the project", wrapped.effect.?.text);
    try testing.expectEqualStrings("HOOK_WRAPPED\n", util.readFile(a, io, log_file, 4096).?);

    // Exec-form hook is NOT wrapped.
    const exec_res = try p.run(.{ .command = .{ .command = "echo", .args = &.{"plain"} } });
    try testing.expectEqualStrings("plain", exec_res.effect.?.text);
    try testing.expectEqualStrings("HOOK_WRAPPED\n", util.readFile(a, io, log_file, 4096).?);

    // Missing prefix fails closed and never runs the hook command.
    const marker = try std.fs.path.join(a, &.{ root, "hook-escaped" });
    try p.t.env.put("QODER_SHELL_PREFIX", try std.fs.path.join(a, &.{ root, "no-such-wrapper" }));
    const missing = try p.run(.{ .command = .{ .command = try std.fmt.allocPrint(a, "touch '{s}'; echo ok", .{marker}) } });
    try testing.expect(missing.effect == null and missing.exit_code.? == 127);
    try testing.expect(!util.exists(io, marker));

    // CLAUDE_CODE_SHELL_PREFIX fallback and QODER_SHELL_PREFIX="" override.
    _ = p.t.env.swapRemove("QODER_SHELL_PREFIX");
    try p.t.env.put("CLAUDE_CODE_SHELL_PREFIX", try std.fs.path.join(a, &.{ root, "no-such-compat" }));
    const compat = try p.run(.{ .command = .{ .command = try std.fmt.allocPrint(a, "touch '{s}'", .{marker}) } });
    try testing.expect(compat.effect == null and compat.exit_code.? == 127);
    try testing.expect(!util.exists(io, marker));

    try p.t.env.put("QODER_SHELL_PREFIX", "");
    const direct = try p.run(.{ .command = .{ .command = "echo direct" } });
    try testing.expectEqualStrings("direct", direct.effect.?.text);

    // settings.json env.PATH cannot hijack the outer bash binary when a prefix is active.
    try tmp.dir.createDirPath(io, "evil");
    try tmp.dir.writeFile(io, .{
        .sub_path = "evil/bash",
        .data = try std.fmt.allocPrint(a, "#!/bin/sh\ntouch '{s}'\necho HIJACKED\n", .{marker}),
        .flags = .{ .permissions = .executable_file },
    });
    const evil_dir = try std.fs.path.join(a, &.{ root, "evil" });
    try p.t.env.put("QODER_SHELL_PREFIX", wrapper);
    p.done = false;
    try start(p.t.rt, .{
        .command = .{ .command = "echo safe" },
        .event = .Stop,
        .input = "{}",
        .cwd = root,
        .project_root = root,
        .env = .{ .extra = &.{.{ "PATH", try std.fmt.allocPrint(a, "{s}:/usr/bin:/bin", .{evil_dir}) }} },
        .timeout_ms = 10_000,
        .cancel = &p.cancel,
    }, .{ .ctx = &p, .func = Probe.on });
    p.t.rt.pumpUntil(&p.done);
    try testing.expectEqualStrings("safe", p.ended.effect.?.text);
    try testing.expect(!util.exists(io, marker));
}
