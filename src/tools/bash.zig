//! The Bash tool. A command runs in the user's login shell with its output in
//! a file. A command that takes too long moves to the background and reports
//! back when it ends. Follows QC `tools/shell.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const env_mod = @import("../base/env.zig");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const paths = @import("../permission/paths.zig");
const analyze = @import("../permission/shell/analyze.zig");
const readonly = @import("../permission/shell/readonly.zig");
const danger = @import("../permission/shell/danger.zig");
const Host = @import("Host.zig");
const spill = @import("spill.zig");
const Process = @import("shell/process.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const default_timeout_ms = 120_000;
const max_timeout_ms = 600_000;
const max_background_timeout_ms = 7_200_000;
const max_background = 64;
const long_sleep_seconds = 25;
const inline_bytes = 30_000;
const saved_bytes = 64 << 20;
const omitted_mark = "\n… middle omitted …\n";
/// At each end, so that the whole preview has 2000 characters.
const preview_chars = (2000 - 20) / 2;
const tail_preview_bytes = 4096;

pub const Bash = struct {
    host: *Host,
    tasks: *Tasks,
    /// How child processes see the environment.
    env: env_mod.Options = .{},
    /// How long a command may run in the background by default.
    background_timeout_ms: u64 = 600_000,
    /// What hooks want each command to have in its environment, as a script.
    session_env: ?struct { ctx: *anyopaque, script: *const fn (*anyopaque, session_id: []const u8) ?[]const u8 } = null,

    pub fn tool(b: *Bash, arena: Allocator) Allocator.Error!c.Tool {
        return .{ .ptr = b, .spec = try Host.spec(arena, "Bash"), .vtable = &vtable };
    }
};

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .preflight = preflight,
    .permission_target = permissionTarget,
    .run = run,
};

fn traits(_: *anyopaque, call: *const c.ToolCall) c.Traits {
    const x = analyze.analyze(call.arena, json.str(call.input, "command")) catch return .{ .read_only = false, .concurrency_safe = false };
    const safe = (readonly.check(call.arena, x) catch null) != null and !json.boolean(call.input, "run_in_background");
    return .{ .read_only = safe, .concurrency_safe = safe };
}

fn validate(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    const command = json.str(call.input, "command");
    if (util.trimSpace(command).len == 0) return "Command cannot be empty.";
    if (std.mem.findScalar(u8, command, 0) != null) return "command cannot contain null bytes.";
    return null;
}

fn permissionTarget(_: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "Bash", .kind = .{ .shell = .{ .command = json.str(call.input, "command"), .cwd = call.scope.cwd } } };
}

fn preflight(_: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const rt = call.scope.rt;
    const message = blockedSleep(call.arena, json.str(call.input, "command")) catch null;
    if (message == null or json.boolean(call.input, "run_in_background") or timeout(call.input, false) < long_sleep_seconds * 1000) return cont.func(cont.ctx, rt, null);
    cont.func(cont.ctx, rt, &.{
        .content = .{ .string = message.? },
        .is_error = true,
        .structured = json.object(call.arena, .{ .isHardFailure = false }) catch null,
    });
}

/// Refuses to wait in the foreground when there is a better way.
fn blockedSleep(a: Allocator, command: []const u8) Allocator.Error!?[]const u8 {
    var text = std.mem.trimStart(u8, command, " \t\r\n");
    while (text.len > 0 and text[0] == '#') {
        const end = std.mem.findScalar(u8, text, '\n') orelse return null;
        text = std.mem.trimStart(u8, text[end..], " \t\r\n");
    }
    if (!std.mem.startsWith(u8, text, "sleep")) return null;
    const after = std.mem.trimStart(u8, text[5..], " \t");
    if (after.len == text.len - 5) return null;
    const end = std.mem.findAny(u8, after, " \t\r\n;&|") orelse after.len;
    const word = std.mem.trim(u8, after[0..end], "'\"");
    if (word.len == 0) return null;
    const unit: f64 = switch (word[word.len - 1]) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => 86400,
        '0'...'9', '.' => 1,
        else => return null,
    };
    const number = std.mem.trimEnd(u8, word, "smhd");
    for (number) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return null;
    const seconds = (std.fmt.parseFloat(f64, number) catch return null) * unit;
    if (seconds < long_sleep_seconds) return null;
    var rest = std.mem.trimStart(u8, after[end..], " \t");
    if (rest.len > 0 and rest[0] == '#') rest = "";
    // Only when the sleep stands alone or is followed by another command.
    if (rest.len > 0 and std.mem.findScalar(u8, ";&|\r\n", rest[0]) == null) return null;
    if (rest.len > 0 and (rest[0] == '&' or rest[0] == '|') and (rest.len == 1 or rest[1] != rest[0])) return null;
    rest = std.mem.trim(u8, rest, ";&| \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "<tool_use_error>Blocked: {s}sleep {d}", .{ if (rest.len == 0) "standalone " else "", seconds });
    if (rest.len > 0) {
        try out.appendSlice(a, " followed by: ");
        for (rest) |ch| switch (ch) {
            '&' => try out.appendSlice(a, "&amp;"),
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            else => try out.append(a, ch),
        };
    }
    try out.appendSlice(a, ". To wait for a command you started, use run_in_background: true. Do not chain shorter sleeps to work around this block.</tool_use_error>");
    return out.items;
}

fn timeout(input: json.Value, background: bool) u64 {
    const v = json.get(input, "timeout") orelse return if (background) 0 else default_timeout_ms;
    const ms: f64 = switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => 0,
    };
    if (!(ms >= 1)) return if (background) 0 else default_timeout_ms;
    return std.math.lossyCast(u64, @min(ms, @as(f64, if (background) max_background_timeout_ms else max_timeout_ms)));
}

// ---- one command ------------------------------------------------------------

/// Lives until the command ended, which can be long after its call.
const Run = struct {
    b: *Bash,
    rt: *c.Runtime,
    arena: std.heap.ArenaAllocator,
    scope: *c.Scope,
    /// null once the call was answered.
    call: ?*c.ToolCall,
    cont: c.ToolCont,
    id: [9]u8,
    command: []const u8,
    description: []const u8,
    tool_use_id: []const u8,
    /// Where the command starts, and what to say when that is not `Scope.cwd`.
    cwd: []const u8,
    recovered: ?[]const u8 = null,
    output: []const u8,
    cwd_file: []const u8,
    timeout_ms: u64,
    background: bool,
    /// May move to the background at its time limit.
    detachable: bool,
    /// Can leave processes behind, as after `cmd &`.
    leaves_children: bool,
    /// Explains exit code 1.
    exit_one: []const u8,
    shell: []const u8 = "",
    process: ?*Process = null,
    task: bool = false,
    started: bool = false,
    text: []const u8 = "",

    fn destroy(r: *Run) void {
        if (r.process) |p| p.destroy();
        r.scope.release();
        const gpa = r.rt.gpa;
        r.arena.deinit();
        gpa.destroy(r);
    }

    fn answer(r: *Run, result: c.ToolResult) void {
        std.debug.assert(r.call != null);
        r.call = null;
        r.cont.func(r.cont.ctx, r.rt, &result);
    }
};

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    begin(@ptrCast(@alignCast(ptr)), call, cont) catch
        cont.func(cont.ctx, call.scope.rt, &Host.failure(call.arena, "Out of memory", false));
}

fn begin(b: *Bash, call: *c.ToolCall, cont: c.ToolCont) Allocator.Error!void {
    const rt = call.scope.rt;
    const r = try rt.gpa.create(Run);
    errdefer rt.gpa.destroy(r);
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const command = try a.dupe(u8, json.str(call.input, "command"));
    const description = util.trimSpace(json.str(call.input, "description"));
    const background = json.boolean(call.input, "run_in_background");
    const x = try analyze.analyze(a, command);
    const id = Tasks.newShellId(rt.io);
    const dir = try b.host.data.tasks(a, call.scope.session_id);
    const asked = timeout(call.input, background);
    r.* = .{
        .b = b,
        .rt = rt,
        .arena = undefined,
        .scope = call.scope,
        .call = call,
        .cont = cont,
        .id = id,
        .command = command,
        .description = if (description.len > 0) try a.dupe(u8, description) else command,
        .tool_use_id = try a.dupe(u8, call.id),
        .cwd = try a.dupe(u8, call.scope.cwd),
        .output = try std.fmt.allocPrint(a, "{s}/{s}.output", .{ dir, id }),
        .cwd_file = try std.fmt.allocPrint(a, "{s}/{s}.cwd", .{ dir, id }),
        .timeout_ms = if (background and asked == 0) b.background_timeout_ms else asked,
        .background = background,
        .detachable = !background and !std.mem.eql(u8, firstProgram(x), "sleep"),
        .leaves_children = x.incomplete != null or x.base.background,
        .exit_one = expectedExitOne(x),
    };
    // After the last allocation above, which a copy would not know about, and
    // before `prepare` starts, which allocates here on another thread.
    r.arena = arena;
    try rt.spawn(.{ .ctx = r, .func = prepared }, prepare, r);
    r.scope.retain();
}

fn firstProgram(x: analyze.Analysis) []const u8 {
    for (x.execs) |e| if (e.command.source.ptr == (if (x.base.commands.len > 0) x.base.commands[0].source.ptr else undefined)) return e.name;
    return "";
}

/// What exit code 1 of the last command means, or "" when it is a failure.
fn expectedExitOne(x: analyze.Analysis) []const u8 {
    if (x.incomplete != null or x.base.commands.len == 0) return "";
    const last = &x.base.commands[x.base.commands.len - 1];
    const e = for (x.execs) |e| {
        if (e.command.text.ptr == last.text.ptr and e.command.text.len == last.text.len) break e;
    } else return "";
    var name = e.name;
    if (std.mem.eql(u8, name, "git")) {
        const at = danger.gitCommand(e);
        if (at >= e.words.len) return "";
        name = if (std.mem.eql(u8, e.words[at].value, "grep")) "grep" else if (std.mem.eql(u8, e.words[at].value, "diff")) "diff" else return "";
    }
    if (analyze.oneOf(&.{ "grep", "rg", "egrep", "fgrep" }, name)) return "No matches found";
    if (std.mem.eql(u8, name, "find")) return "Some directories were inaccessible";
    if (std.mem.eql(u8, name, "diff")) return "Files differ";
    if (analyze.oneOf(&.{ "test", "[" }, name)) return "Condition is false";
    return "";
}

// ---- start ------------------------------------------------------------------

/// Worker: what the start needs from the file system.
fn prepare(_: Allocator, r: *Run) c.Runtime.Result {
    const io = r.rt.io;
    const a = r.arena.allocator();
    const cwd = Io.Dir.cwd();
    const there = if (cwd.statFile(io, r.cwd, .{})) |st| st.kind == .directory else |_| false;
    if (!there) {
        r.recovered = r.cwd;
        r.cwd = r.scope.workspace.root;
    }
    r.shell = findShell(a, io, r.rt.env) catch return .{ .ok = false };
    return .{};
}

/// `SHELL` when it is bash or zsh, else the first of them in the usual places.
pub fn findShell(a: Allocator, io: Io, env: *const std.process.Environ.Map) Allocator.Error![]const u8 {
    const own = util.getenv(env, "SHELL");
    const name = util.basename(own);
    const supported = own.len > 0 and own[0] == '/' and (std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "zsh"));
    if (supported) if (Io.Dir.cwd().access(io, own, .{ .execute = true })) |_| return own else |_| {};
    const names: [2][]const u8 = if (supported and name[0] == 'b') .{ "bash", "zsh" } else .{ "zsh", "bash" };
    for (names) |n| for ([_][]const u8{ "/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin" }) |dir| {
        const file = try std.fs.path.join(a, &.{ dir, n });
        if (Io.Dir.cwd().access(io, file, .{ .execute = true })) |_| return file else |_| {}
    };
    return "/bin/sh";
}

fn quoted(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "'{s}'", .{try std.mem.replaceOwned(u8, a, s, "'", "'\\''")});
}

/// The whole script. The command appears once, in single quotes.
fn script(r: *Run) Allocator.Error![]const u8 {
    // Nothing follows a background command.
    return scriptFor(r.b, r.arena.allocator(), r.scope, r.shell, r.command, r.output, if (r.background) null else r.cwd_file);
}

/// For `shell -c -l`. `cwd_file` gets the directory where the command ended.
pub fn scriptFor(b: *const Bash, a: Allocator, scope: *const c.Scope, shell: []const u8, command: []const u8, output: []const u8, cwd_file: ?[]const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // What the login files printed is not output of the command.
    try out.print(a, ": >| {s}", .{try quoted(a, output)});
    if (b.session_env) |s| if (s.script(s.ctx, scope.session_id)) |text| try out.print(a, " && {{ {s}\n}}", .{text});
    if (scope.workspace.clean_git_env) {
        // After the parts above, which could have set them again.
        try out.appendSlice(a, " && { unset");
        for (@import("../base/git.zig").selector_vars) |v| try out.print(a, " {s}", .{v});
        try out.appendSlice(a, "; true; }");
    }
    const name = util.basename(shell);
    if (std.mem.startsWith(u8, name, "zsh")) {
        try out.appendSlice(a, " && { setopt NO_EXTENDED_GLOB 2>/dev/null || true; }");
    } else if (std.mem.startsWith(u8, name, "bash")) try out.appendSlice(a, " && { shopt -u extglob 2>/dev/null || true; }");
    try out.print(a, " && eval {s}", .{try quoted(a, command)});
    if (cwd_file) |file| try out.print(a, " && pwd -P >| {s}", .{try quoted(a, file)});
    return out.items;
}

/// The environment of a command.
pub fn childEnv(b: *const Bash, a: Allocator, scope: *const c.Scope) Allocator.Error!std.process.Environ.Map {
    var o = b.env;
    o.clean_git = scope.workspace.clean_git_env;
    var env = try env_mod.filter(a, scope.rt.env, o);
    for ([_][2][]const u8{ .{ "TERM", "xterm-256color" }, .{ "PAGER", "cat" }, .{ "GIT_PAGER", "cat" }, .{ "GIT_EDITOR", "true" } }) |x| try env.put(x[0], x[1]);
    return env;
}

fn prepared(ctx: ?*anyopaque, rt: *c.Runtime, res: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    const a = r.call.?.arena;
    if (r.call.?.cancel.requested()) return giveUp(r, .{ .content = .{ .string = "Command was cancelled by user before it could start." }, .is_error = true });
    if (r.background and r.b.tasks.runningShells() >= max_background) return giveUp(r, Host.failure(a, "Too many background commands are running. Stop one with TaskStop first.", false));
    if (!res.ok) return giveUp(r, Host.failure(a, "Out of memory", false));
    launch(r) catch return giveUp(r, Host.failure(a, "Out of memory", false));
    _ = rt;
}

fn giveUp(r: *Run, result: c.ToolResult) void {
    r.answer(result);
    r.destroy();
}

fn launch(r: *Run) Allocator.Error!void {
    const a = r.arena.allocator();
    const env = try childEnv(r.b, a, r.scope);
    r.process = try Process.start(r.rt, .{
        .argv = &.{ r.shell, "-c", "-l", try script(r) },
        .env = &env,
        .cwd = r.cwd,
        .output = r.output,
        .timeout_ms = r.timeout_ms,
        // A background command belongs to the session, not to the call.
        .cancel = if (r.background) &r.rt.root_cancel else r.call.?.cancel,
        .on_deadline = if (r.detachable) .{ .ctx = r, .func = onDeadline } else null,
        .on_started = .{ .ctx = r, .func = onStarted },
    }, r.leaves_children, .{ .ctx = r, .func = onExit });
}

fn onStarted(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    r.started = true;
    if (!r.background) return;
    const a = r.call.?.arena;
    detach(r) catch {
        // Without an entry nobody could stop it or hear about it.
        r.process.?.stop(.stopped);
        return r.answer(Host.failure(a, "Out of memory", false));
    };
    const id: []const u8 = a.dupe(u8, &r.id) catch "";
    r.answer(.{
        .content = .{ .string = std.fmt.allocPrint(a, "Command running in background with ID: {s}. Output is being written to: {s}.{s} To check interim output, use Read on that file path.", .{ id, r.output, whenDone(r) }) catch "" },
        .structured = json.object(a, .{
            .kind = "backgrounded",
            .taskId = id,
            .outputFile = r.output,
            .command = r.command,
            .stdout = std.fmt.allocPrint(a, "Background process started with ID {s}.", .{id}) catch "",
            .initialOutput = "",
            .pid = r.process.?.pid.load(.acquire),
            .backgroundReason = "model",
        }) catch null,
    });
}

/// A foreground agent cannot be told anything after its final answer.
fn whenDone(r: *const Run) []const u8 {
    return if (r.scope.agent_id != null and !r.scope.background)
        " If it exits while you are still working you will be notified, but it is terminated when you give your final response and no notification can follow that — so do not end your turn to wait for it; if you need its result, wait for it before giving your final response."
    else
        " You will be notified when it completes.";
}

/// Makes a task of the running command.
fn detach(r: *Run) Allocator.Error!void {
    const now = Io.Clock.real.now(r.rt.io).toMilliseconds();
    const limit = if (r.background) r.timeout_ms else r.b.background_timeout_ms;
    _ = try r.b.tasks.register(.{
        .key = &r.id,
        .public_id = &r.id,
        .kind = .local_bash,
        .owner_agent_id = r.scope.agent_id,
        .tool_use_id = r.tool_use_id,
        .description = r.description,
        .command = r.command,
        .output_path = r.output,
        .started_ms = now,
        .deadline_ms = now + @as(i64, @intCast(limit)),
        .stop_ctx = r,
        .stop_fn = stopTask,
        .scope = r.scope,
    });
    r.task = true;
}

fn stopTask(ctx: *anyopaque, _: *c.Runtime, _: Tasks.StopReason) void {
    const r: *Run = @ptrCast(@alignCast(ctx));
    if (r.process) |p| p.stop(.stopped);
}

// ---- time limit -------------------------------------------------------------

fn onDeadline(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    const p = r.process.?;
    if (r.call.?.cancel.requested()) return; // the worker sees it as well
    if (r.b.tasks.runningShells() >= max_background) return p.stop(.timeout);
    detach(r) catch return p.stop(.timeout);
    p.extend(r.b.background_timeout_ms, &rt.root_cancel);
    rt.spawn(.{ .ctx = r, .func = afterTail }, readTail, r) catch afterTail(r, rt, .{});
}

/// Worker: the last output for the answer.
fn readTail(_: Allocator, r: *Run) c.Runtime.Result {
    const a = r.call.?.arena;
    const max = 2000;
    const file = Io.Dir.cwd().openFile(r.rt.io, r.output, .{}) catch return .{};
    defer file.close(r.rt.io);
    const size = file.length(r.rt.io) catch return .{};
    const from = size -| max;
    const buf = a.alloc(u8, @intCast(size - from)) catch return .{};
    const n = file.readPositionalAll(r.rt.io, buf, from) catch return .{};
    var text: []const u8 = std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(buf[0..n])}) catch return .{};
    if (from == 0) return .{ .text = trimOutput(text) };
    if (std.mem.findScalar(u8, text, '\n')) |i| if (i + 1 < text.len) {
        text = text[i + 1 ..];
    };
    return .{ .text = std.fmt.allocPrint(a, "[… earlier output omitted; full output: {s}]\n{s}", .{ r.output, std.mem.trimEnd(u8, std.mem.trimStart(u8, text, "\n"), " \t\r\n") }) catch "" };
}

fn afterTail(ctx: ?*anyopaque, _: *c.Runtime, res: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    const a = r.call.?.arena;
    const id: []const u8 = a.dupe(u8, &r.id) catch "";
    const line = std.fmt.allocPrint(a, "Command did not complete within its {d}s timeout and was moved to the background (ID: {s}).", .{ @max(1, (r.timeout_ms + 500) / 1000), id }) catch "";
    r.answer(.{
        .content = .{ .string = std.fmt.allocPrint(a, "{s}{s}{s} Output is being written to: {s}.{s} If it is still running after {s} in the background, it will be stopped and you will be notified. It is running now: do not start a second copy while it runs. If it is no longer needed, stop it with TaskStop.{s} To check interim output, use Read on that file path.", .{
            res.text,
            if (res.text.len > 0) "\n" else "",
            line,
            r.output,
            whenDone(r),
            duration(a, r.b.background_timeout_ms) catch "",
            if (res.text.len > 0) "" else " No output had been read from it when it was moved. A program that buffers its output, or a pipe into one such as tail, can keep the output file empty until the command finishes.",
        }) catch "" },
        .structured = json.object(a, .{
            .kind = "backgrounded",
            .pid = r.process.?.pid.load(.acquire),
            .taskId = id,
            .outputFile = r.output,
            .command = r.command,
            .stdout = line,
            .initialOutput = res.text,
            .backgroundReason = "timeout",
            .processStarted = true,
        }) catch null,
    });
    // The process may have ended while the output was read.
    if (r.text.ptr == ended_mark.ptr) finishTask(r);
}

/// 90s, 10m, 1m 30s
fn duration(a: Allocator, ms: u64) Allocator.Error![]const u8 {
    if (ms < 60_000) return std.fmt.allocPrint(a, "{d}s", .{@max(1, ms / 1000)});
    const s = (ms + 500) / 1000;
    if (s % 60 == 0) return std.fmt.allocPrint(a, "{d}m", .{s / 60});
    return std.fmt.allocPrint(a, "{d}m {d}s", .{ s / 60, s % 60 });
}

// ---- end --------------------------------------------------------------------

const ended_mark: []const u8 = "ended";

fn onExit(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    if (r.task) {
        if (r.call != null) {
            // `afterTail` still needs this object.
            r.text = ended_mark;
            return;
        }
        return finishTask(r);
    }
    if (r.call == null) return r.destroy(); // could not become a task
    rt.spawn(.{ .ctx = r, .func = report }, collect, r) catch return giveUp(r, Host.failure(r.call.?.arena, "Out of memory", false));
}

fn finishTask(r: *Run) void {
    const e = r.process.?.exit;
    // A command that moved to the background still wrote it; nobody reads it.
    if (!r.background) Io.Dir.cwd().deleteFile(r.rt.io, r.cwd_file) catch {};
    const expected = e.code == 1 and e.signal == null and r.exit_one.len > 0;
    if (e.why == .timeout) if (r.b.tasks.find(&r.id)) |t| {
        t.stop_reason = .time_limit;
    };
    _ = r.b.tasks.settle(&r.id, 1, .{
        .status = if (e.why != .none or e.signal != null) .killed else if (e.failed != null) .failed else if (e.code == 0 or expected) .completed else .failed,
        .exit_code = e.code,
        .exit_note = if (expected) r.exit_one else "",
    });
    r.destroy();
}

const Collected = struct {
    text: []const u8,
    /// Set when the output is too long for the conversation.
    saved: ?struct { path: []const u8, size: u64, kept: u64, preview: []const u8, tail: []const u8 } = null,
    /// Real path of the directory the command ended in.
    cwd: ?[]const u8 = null,
};

/// Blank lines in front and all space at the end carry no information.
fn trimOutput(s: []const u8) []const u8 {
    var text = std.mem.trimEnd(u8, s, " \t\r\n");
    while (std.mem.findScalar(u8, text, '\n')) |i| {
        if (std.mem.trim(u8, text[0..i], " \t\r").len > 0) break;
        text = text[i + 1 ..];
    }
    return text;
}

/// Worker: reads the output and cleans up.
fn collect(_: Allocator, r: *Run) c.Runtime.Result {
    const a = r.call.?.arena;
    const out = a.create(Collected) catch return .{ .ok = false };
    out.* = collectAll(r, a) catch return .{ .ok = false };
    return .{ .data = out };
}

fn collectAll(r: *Run, a: Allocator) Allocator.Error!Collected {
    const io = r.rt.io;
    const cwd = Io.Dir.cwd();
    var out: Collected = .{ .text = "" };
    if (cwd.readFileAlloc(io, r.cwd_file, a, .limited(std.fs.max_path_bytes))) |text| {
        out.cwd = std.mem.trimEnd(u8, text, "\n");
        cwd.deleteFile(io, r.cwd_file) catch {};
    } else |_| {}
    const size = if (cwd.statFile(io, r.output, .{})) |st| st.size else |_| return out;
    if (size <= inline_bytes) {
        const raw = cwd.readFileAlloc(io, r.output, a, .limited(inline_bytes + 1)) catch "";
        out.text = trimOutput(try std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(raw)}));
        cwd.deleteFile(io, r.output) catch {};
        return out;
    }
    const head = try part(a, io, r.output, 0, inline_bytes);
    const tail = try part(a, io, r.output, size - tail_preview_bytes, tail_preview_bytes);
    out.text = trimOutput(head);
    const dir = try r.b.host.data.toolResults(a, r.scope.session_id);
    const saved = try std.fmt.allocPrint(a, "{s}/{s}.output", .{ dir, r.id });
    var path = r.output;
    spill.createPrivateDir(io, dir) catch {};
    if (Io.Dir.renameAbsolute(r.output, saved, io)) |_| {
        path = saved;
    } else |_| {}
    var kept = size;
    if (size > saved_bytes) if (cwd.openFile(io, path, .{ .mode = .read_write })) |f| {
        defer f.close(io);
        if (f.setLength(io, saved_bytes)) |_| {
            kept = saved_bytes;
        } else |_| {}
    } else |_| {};
    out.saved = .{
        .path = path,
        .size = size,
        .kept = kept,
        .preview = try std.fmt.allocPrint(a, "{s}" ++ omitted_mark ++ "{s}", .{ util.truncateUtf16(head, preview_chars), spill.lastUtf16(tail, preview_chars) }),
        .tail = tail,
    };
    return out;
}

fn part(a: Allocator, io: Io, path: []const u8, from: u64, len: usize) Allocator.Error![]const u8 {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return "";
    defer file.close(io);
    const buf = try a.alloc(u8, len);
    const n = file.readPositionalAll(io, buf, from) catch return "";
    return std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(buf[0..n])});
}

fn report(ctx: ?*anyopaque, _: *c.Runtime, res: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    const a = r.call.?.arena;
    const result = if (!res.ok) null else describe(r, a, @ptrCast(@alignCast(res.data.?))) catch null;
    giveUp(r, result orelse Host.failure(a, "Out of memory", false));
}

fn describe(r: *Run, a: Allocator, out: *const Collected) Allocator.Error!c.ToolResult {
    const e = r.process.?.exit;
    const before = r.scope.cwd;
    const reset = try followCwd(r, a, out.cwd);
    if (e.failed) |why| return Host.failed(a, false, "The command could not be started: {s}", .{why});
    const persisted: ?json.Value = if (out.saved) |s| try json.object(a, .{
        .path = s.path,
        .originalSizeBytes = s.size,
        .savedSizeBytes = s.kept,
        .truncated = s.kept < s.size,
        .preview = s.preview,
        .tailPreview = s.tail,
    }) else null;
    const shown = if (out.saved) |s| try std.fmt.allocPrint(a, "Output too large ({s}). Full output saved to:\n{s}\n\nPreview (head and tail, up to 2000 characters):\n{s}", .{ try spill.fileSize(a, @intCast(s.size)), s.path, s.preview }) else out.text;

    if (e.why != .none) {
        const reason = switch (e.why) {
            .timeout => try std.fmt.allocPrint(a, "Command timed out after {s} and was terminated.", .{if (r.timeout_ms < 1000) try std.fmt.allocPrint(a, "{d}ms", .{r.timeout_ms}) else try duration(a, r.timeout_ms)}),
            .output_limit => "Command was terminated because its output reached 5 GB.",
            else => "Command was cancelled by user before it could complete.",
        };
        return .{
            .content = .{ .string = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ reason, if (shown.len > 0) " Below is the output before it was cancelled:\n" else " There was no output before it was cancelled.", shown }) },
            .is_error = true,
            .structured = try json.object(a, .{
                .kind = "cancelled",
                .stdout = out.text,
                .stderr = "",
                .timedOut = e.why == .timeout,
                .timeoutMs = @as(?u64, if (e.why == .timeout) r.timeout_ms else null),
                .outputLimitExceeded = e.why == .output_limit,
                .isError = @as(?bool, if (e.why != .canceled) true else null),
                .persistedOutput = persisted,
                .processStarted = true,
            }),
        };
    }

    const expected = e.code == 1 and e.signal == null and r.exit_one.len > 0;
    const bad = e.code != 0 and !expected;
    var text: std.ArrayList(u8) = .empty;
    if (r.recovered) |old| try text.print(a, "Shell cwd was recovered from {s} to {s}.", .{ old, r.cwd });
    if (bad) try addLine(a, &text, try std.fmt.allocPrint(a, "Exit code {d}", .{e.code}));
    if (e.signal) |s| try addLine(a, &text, try std.fmt.allocPrint(a, "Signal: {d}", .{s}));
    if (shown.len > 0) try addLine(a, &text, shown);
    if (reset.len > 0) {
        if (text.items.len > 0) try text.append(a, '\n');
        try text.appendSlice(a, reset);
    }
    if (expected) try addLine(a, &text, r.exit_one);
    return .{
        .content = .{ .string = text.items },
        .is_error = bad,
        .followup = try movedNote(a, before, r.scope.cwd),
        .structured = try json.object(a, .{
            .kind = "completed",
            .stdout = out.text,
            .stderr = reset,
            .exitCode = e.code,
            .signal = if (e.signal) |s| json.Value{ .integer = s } else json.Value.null,
            .interrupted = false,
            .isImage = false,
            .noOutputExpected = false,
            .isError = @as(?bool, if (bad) true else null),
            .returnCodeInterpretation = @as(?[]const u8, if (expected) r.exit_one else null),
            .persistedOutput = persisted,
            .processStarted = true,
        }),
    };
}

fn addLine(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    if (out.items.len > 0) try out.append(a, '\n');
    try out.appendSlice(a, s);
}

/// Tells the model where it is now.
fn movedNote(a: Allocator, before: []const u8, after: []const u8) Allocator.Error![]const c.Message {
    if (std.mem.eql(u8, before, after)) return &.{};
    const text = try std.fmt.allocPrint(a, "<system-reminder>\n# Environment update\n- Primary working directory: {s} (was {s})\n</system-reminder>", .{ after, before });
    const blocks = try a.dupe(c.Block, &.{.{ .text = .{ .text = text } }});
    return a.dupe(c.Message, &.{.{ .role = .user, .blocks = blocks }});
}

/// The next command starts where this one ended, unless that is outside the
/// workspace. Returns the notice for that case.
fn followCwd(r: *Run, a: Allocator, ended: ?[]const u8) Allocator.Error![]const u8 {
    const scope = r.scope;
    if (scope.agent_id != null) return "";
    if (r.recovered != null) scope.cwd = scope.workspace.root;
    const dir = ended orelse return "";
    if (dir.len == 0 or dir[0] != '/') return "";
    for ([_][]const []const u8{ scope.workspace.write_roots, scope.workspace.read_roots }) |roots| for (roots) |root| if (paths.below(root, dir) != null) {
        // Only when it changes: the scope's memory is freed with the scope.
        if (!std.mem.eql(u8, scope.cwd, dir)) scope.cwd = try scope.arena.allocator().dupe(u8, dir);
        return "";
    };
    scope.cwd = scope.workspace.root;
    return std.fmt.allocPrint(a, "\nShell cwd was reset to {s}", .{scope.cwd});
}

test "bash: long sleeps are refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "sleep 60", "standalone sleep 60." },
        .{ "# wait\nsleep 0.5m && echo <x>", "sleep 30 followed by: echo &lt;x&gt;." },
        .{ "sleep '30s'; ls", "sleep 30 followed by: ls." },
        .{ "sleep 26 # c", "standalone sleep 26." },
    }) |x| {
        const got = (try blockedSleep(a, x[0])).?;
        try std.testing.expect(std.mem.startsWith(u8, got["<tool_use_error>Blocked: ".len..], x[1]));
    }
    for ([_][]const u8{ "sleep 5", "sleep 60 &", "sleep 60 | cat", "sleep $X", "sleepy 60", "echo; sleep 60", "sleep 30 30" }) |s|
        try std.testing.expect(try blockedSleep(a, s) == null);
}

test "bash: exit code 1 and trimming" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "grep x f", "No matches found" },   .{ "cat f | rg x", "No matches found" },               .{ "false || grep x f", "No matches found" },
        .{ "grep x f && echo y", "" },         .{ "git -C d diff --exit-code", "Files differ" },      .{ "git push", "" },
        .{ "[ -f x ]", "Condition is false" }, .{ "if true; then grep x f; fi", "No matches found" }, .{ "X=1 timeout 5 diff a b", "Files differ" },
        .{ "echo $(grep x f)", "" },           .{ "npm test", "" },
    }) |x| try std.testing.expectEqualStrings(x[1], expectedExitOne(try analyze.analyze(a, x[0])));
    try std.testing.expectEqualStrings(" a", trimOutput("\n  \n a \n\n"));
    try std.testing.expectEqualStrings("", trimOutput(" \n\n"));
    try std.testing.expectEqualStrings("1m 30s", try duration(a, 90_000));
    try std.testing.expectEqualStrings("10m", try duration(a, 600_000));
}
