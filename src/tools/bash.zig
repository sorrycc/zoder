//! The Bash tool. A command runs in the user's shell (`-c`, non-login,
//! matching QC's post-snapshot execution) with its output in a file and the
//! process PATH preserved. A command that takes too long moves to the
//! background and reports back when it ends. Follows QC `tools/shell.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const util = @import("../base/util.zig");
const child = @import("../base/child.zig");
const env_mod = @import("../base/env.zig");
const shell_prefix = @import("../base/shell_prefix.zig");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const paths = @import("../permission/paths.zig");
const analyze = @import("../permission/shell/analyze.zig");
const readonly = @import("../permission/shell/readonly.zig");
const danger = @import("../permission/shell/danger.zig");
const shell_check = @import("../permission/shell/check.zig");
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const spill = @import("spill.zig");
const Process = @import("shell/process.zig");
pub const ShellSnapshot = @import("shell/snapshot.zig");
const file_reads = @import("shell/file_reads.zig");
const stall = @import("shell/stall.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const default_timeout_ms = 120_000;
const max_timeout_ms = 600_000;
const single_shot_background_timeout_ms = 600_000;
const default_background_timeout_ms = 1_800_000;
const max_background_timeout_ms = 7_200_000;
/// Node setTimeout overflows above 2^31 - 1; 0 disables the timer.
const max_timer_ms: u64 = 2_147_483_647;
const max_background = 64;
const long_sleep_seconds = 25;
const inline_bytes = 30_000;
const saved_bytes = 64 << 20;
const omitted_mark = "\n… middle omitted …\n";
/// At each end, so that the whole preview has 2000 characters.
const preview_chars = (2000 - 20) / 2;
const tail_preview_bytes = 4096;

pub const Timeouts = struct {
    fg_default_ms: u64,
    fg_max_ms: u64,
    bg_default_ms: u64,
    bg_max_ms: u64,
};

fn envPositiveIntMs(env: *const std.process.Environ.Map, name: []const u8) ?u64 {
    const raw = std.mem.trim(u8, util.getenv(env, name), " \t\r\n");
    if (raw.len == 0) return null;
    const f = std.fmt.parseFloat(f64, raw) catch return null;
    if (!std.math.isFinite(f)) return null;
    const floored = @floor(f);
    if (!(floored >= 1.0 and floored <= @as(f64, @floatFromInt(max_timer_ms)))) return null;
    return @intFromFloat(floored);
}

pub fn resolveTimeouts(env: *const std.process.Environ.Map, single_shot_print: bool) Timeouts {
    const fg_default = envPositiveIntMs(env, "QODER_BASH_DEFAULT_TIMEOUT_MS") orelse default_timeout_ms;
    const fg_max = @max(envPositiveIntMs(env, "QODER_BASH_MAX_TIMEOUT_MS") orelse max_timeout_ms, fg_default);
    const bg_max = @max(max_background_timeout_ms, fg_max);
    const mode_default: u64 = if (single_shot_print) single_shot_background_timeout_ms else default_background_timeout_ms;
    const bg_env = envPositiveIntMs(env, "QODER_BASH_DEFAULT_BACKGROUND_TIMEOUT_MS") orelse 0;
    const bg_default = @min(@max(@max(mode_default, fg_default), bg_env), bg_max);
    return .{
        .fg_default_ms = fg_default,
        .fg_max_ms = fg_max,
        .bg_default_ms = bg_default,
        .bg_max_ms = bg_max,
    };
}

pub const Bash = struct {
    host: *Host,
    tasks: *Tasks,
    /// How child processes see the environment.
    env: env_mod.Options = .{},
    /// Single-shot `-p` text mode uses a 10m background default; stream-json/SDK uses 30m.
    single_shot_print: bool = true,
    /// Whether the session started in bypassPermissions (`--yolo`) mode.
    started_in_yolo: bool = false,
    /// Terminate a command whose output file exceeds this size.
    max_output_bytes: u64 = Process.default_max_output_bytes,
    /// Maximum bytes kept on disk when spilling oversized output (default 64 MiB).
    max_saved_bytes: u64 = saved_bytes,
    /// Background stall watchdog intervals (overridable under `ZODER_TEST_TOOLS=1`).
    stall_check_interval_ms: u64 = stall.default_check_interval_ms,
    stall_threshold_ms: u64 = stall.default_threshold_ms,
    /// What hooks want each command to have in its environment, as a script.
    session_env: ?struct { ctx: *anyopaque, script: *const fn (*anyopaque, session_id: []const u8) ?[]const u8 } = null,
    /// Notified on the main thread when a Bash command changes `scope.cwd`.
    on_cwd_changed: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, *c.Scope, old_cwd: []const u8, new_cwd: []const u8) void } = null,
    /// Shared login-shell snapshot cache (PATH, aliases, functions, options).
    snapshot: ShellSnapshot = .{},
    /// Timeout-adjusted base description and dynamic slots set by `tool()`.
    base_description: []const u8 = "",
    dynamic: Host.DynamicDesc = .{},
    lean: bool = false,
    lean_bash_guidance: bool = true,

    pub fn applyTestOverrides(b: *Bash, env: *const std.process.Environ.Map, test_tools: bool) void {
        if (!test_tools) return;
        if (envPositiveIntMs(env, "ZODER_TEST_BASH_STALL_CHECK_MS")) |v| b.stall_check_interval_ms = v;
        if (envPositiveIntMs(env, "ZODER_TEST_BASH_STALL_THRESHOLD_MS")) |v| b.stall_threshold_ms = v;
    }

    pub fn deinit(b: *Bash) void {
        b.snapshot.deinit(b.host.rt.io);
    }

    pub fn resolveSnapshot(b: *Bash, a: Allocator, cwd: []const u8) Allocator.Error!ShellSnapshot.Resolved {
        return b.snapshot.resolve(b.host.rt.gpa, a, b.host.rt.io, b.host.rt.env, b.env, b.host.data.root, cwd);
    }

    pub fn shellProfileProvider(b: *Bash) @import("../permission/Engine.zig").ShellProfileProvider {
        return .{
            .ptr = b,
            .resolve = resolveShellProfile,
        };
    }

    fn resolveShellProfile(ptr: *anyopaque, a: Allocator, cwd: []const u8) Allocator.Error!c.ShellProfile {
        const b: *Bash = @ptrCast(@alignCast(ptr));
        const res = try b.resolveSnapshot(a, cwd);
        return res.profile;
    }

    pub fn timeouts(b: *const Bash) Timeouts {
        return resolveTimeouts(b.host.rt.env, b.single_shot_print);
    }

    pub fn tool(b: *Bash, arena: Allocator) Allocator.Error!c.Tool {
        b.lean = Host.isLeanPrompt(b.host.rt.env);
        b.lean_bash_guidance = Host.isLeanBashGuidanceEnabled(b.host.rt.env);
        const entry = try Host.entryByName(arena, if (b.lean) "Bash lean" else "Bash");
        var s = entry.spec;
        s.name = "Bash";
        const t = b.timeouts();
        const default_fg_changed = t.fg_default_ms != default_timeout_ms or t.fg_max_ms != max_timeout_ms;
        const default_bg_changed = t.bg_default_ms != single_shot_background_timeout_ms or t.bg_max_ms != max_background_timeout_ms;
        if (default_fg_changed or default_bg_changed) {
            const bg_pair = try std.fmt.allocPrint(arena, "(default {d}, max {d})", .{ t.bg_default_ms, t.bg_max_ms });
            if (b.lean) {
                const fg_lean = try std.fmt.allocPrint(arena, "default {d}, max {d}", .{ t.fg_default_ms, t.fg_max_ms });
                const bg_ms_pair = try std.fmt.allocPrint(arena, "(default {d} ms, max {d})", .{ t.bg_default_ms, t.bg_max_ms });
                const fg_max_param = try std.fmt.allocPrint(arena, "(max {d} for a foreground command)", .{t.fg_max_ms});
                // Replace background first so a custom fg_lean equal to "default 600000, max 7200000" cannot collide.
                if (default_bg_changed) s.description = try util.replaceAll(arena, s.description, "(default 600000, max 7200000)", bg_pair);
                if (default_fg_changed) s.description = try util.replaceAll(arena, s.description, "default 120000, max 600000", fg_lean);
                var schema_copy = try json.clone(arena, s.input_schema);
                if (schema_copy == .object) if (schema_copy.object.getPtr("properties")) |props| if (props.* == .object) {
                    if (default_bg_changed) if (props.object.getPtr("run_in_background")) |rib| if (rib.* == .object) if (rib.object.getPtr("description")) |d| if (d.* == .string) {
                        d.* = .{ .string = try util.replaceAll(arena, d.string, "(default 600000 ms, max 7200000)", bg_ms_pair) };
                    };
                    if (t.fg_max_ms != max_timeout_ms) if (props.object.getPtr("timeout")) |to| if (to.* == .object) if (to.object.getPtr("description")) |d| if (d.* == .string) {
                        d.* = .{ .string = try util.replaceAll(arena, d.string, "(max 600000 for a foreground command)", fg_max_param) };
                    };
                };
                s.input_schema = schema_copy;
            } else {
                const fg_pair = try std.fmt.allocPrint(arena, "(default {d}, max {d})", .{ t.fg_default_ms, t.fg_max_ms });
                const fg_param = try std.fmt.allocPrint(arena, "(foreground default {d}, max {d})", .{ t.fg_default_ms, t.fg_max_ms });
                // Replace background first so a custom fg_pair equal to "(default 600000, max 7200000)" cannot be overwritten.
                if (default_bg_changed) s.description = try util.replaceAll(arena, s.description, "(default 600000, max 7200000)", bg_pair);
                if (default_fg_changed) s.description = try util.replaceAll(arena, s.description, "(default 120000, max 600000)", fg_pair);
                var schema_copy = try json.clone(arena, s.input_schema);
                if (schema_copy == .object) if (schema_copy.object.getPtr("properties")) |props| if (props.* == .object) {
                    if (default_bg_changed) if (props.object.getPtr("run_in_background")) |rib| if (rib.* == .object) if (rib.object.getPtr("description")) |d| if (d.* == .string) {
                        d.* = .{ .string = try util.replaceAll(arena, d.string, "(default 600000, max 7200000)", bg_pair) };
                    };
                    if (props.object.getPtr("timeout")) |to| if (to.* == .object) if (to.object.getPtr("description")) |d| if (d.* == .string) {
                        var desc = d.string;
                        if (default_bg_changed) desc = try util.replaceAll(arena, desc, "(default 600000, max 7200000)", bg_pair);
                        if (default_fg_changed) desc = try util.replaceAll(arena, desc, "(foreground default 120000, max 600000)", fg_param);
                        d.* = .{ .string = desc };
                    };
                };
                s.input_schema = schema_copy;
            }
        }
        b.base_description = s.description;
        b.dynamic = entry.dynamic;
        return .{ .ptr = b, .spec = s, .vtable = &vtable };
    }
};

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .format_validation_error = formatValidationError,
    .preflight = preflight,
    .permission_target = permissionTarget,
    .run = run,
    .describe = describeTool,
};

fn describeTool(ptr: *anyopaque, a: Allocator, view: *const c.ToolView) Allocator.Error![]const u8 {
    const b: *Bash = @ptrCast(@alignCast(ptr));
    const strip_yolo = b.lean and b.started_in_yolo and b.lean_bash_guidance and view.is_main;
    return Host.renderDynamic(a, b.base_description, b.dynamic, view, strip_yolo);
}

fn traits(ptr: *anyopaque, call: *const c.ToolCall) c.Traits {
    const b: *Bash = @ptrCast(@alignCast(ptr));
    const profile = b.snapshot.cachedProfile(b.host.rt.io, call.arena) catch c.ShellProfile{};
    const eff = shell_check.analyzeEffective(call.arena, json.str(call.input, "command"), profile) catch return .{ .read_only = false, .concurrency_safe = false };
    const safe = (readonly.check(call.arena, eff.analysis) catch null) != null and !json.boolean(call.input, "run_in_background");
    return .{ .read_only = safe, .concurrency_safe = safe };
}

fn validate(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    const command = json.str(call.input, "command");
    if (util.trimSpace(command).len == 0) return "Command cannot be empty.";
    if (std.mem.findScalar(u8, command, 0) != null) return "command cannot contain null bytes.";
    return null;
}

fn formatValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    if (detail.issue != null) return model_errors.formatSchemaValidationError(call.arena, "Bash", call.input, detail);
    return try model_errors.toolUseError(call.arena, detail.message);
}

fn permissionTarget(_: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "Bash", .kind = .{ .shell = .{ .command = json.str(call.input, "command"), .cwd = call.scope.cwd } } };
}

fn preflight(_: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const rt = call.scope.rt;
    const message = blockedSleep(call.arena, json.str(call.input, "command"), call.scope.tools.contains("Monitor")) catch null;
    if (message == null or json.boolean(call.input, "run_in_background")) return cont.func(cont.ctx, rt, null);
    cont.func(cont.ctx, rt, &.{
        .content = .{ .string = message.? },
        .is_error = true,
        .structured = json.object(call.arena, .{ .isHardFailure = false }) catch null,
    });
}

/// Refuses to wait in the foreground when there is a better way.
fn blockedSleep(a: Allocator, command: []const u8, has_monitor: bool) Allocator.Error!?[]const u8 {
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
    if (has_monitor) {
        try out.appendSlice(a, ". To wait for a condition, use Monitor with an until-loop (e.g. `until &lt;check&gt;; do sleep 2; done`). To wait for a command you started, use run_in_background: true. Do not chain shorter sleeps to work around this block.</tool_use_error>");
    } else {
        try out.appendSlice(a, ". To wait for a command you started, use run_in_background: true. Do not chain shorter sleeps to work around this block.</tool_use_error>");
    }
    return out.items;
}

fn timeout(input: json.Value, background: bool, t: Timeouts) u64 {
    const v = json.get(input, "timeout") orelse return if (background) 0 else t.fg_default_ms;
    const ms: f64 = switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => 0,
    };
    if (!(ms >= 1)) return if (background) 0 else t.fg_default_ms;
    return std.math.lossyCast(u64, @min(ms, @as(f64, @floatFromInt(if (background) t.bg_max_ms else t.fg_max_ms))));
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
    /// Explains exit code 1 for foreground commands.
    exit_one: []const u8,
    /// Explains exit code 1 for background commands (excluding `&&` chains).
    bg_exit_one: []const u8,
    /// True when the command invokes `cd`, `chdir`, `pushd`, or `popd`.
    changes_dir: bool = false,
    shell: []const u8 = "",
    login_path: ?[]const u8 = null,
    snapshot_path: ?[]const u8 = null,
    process: ?*Process = null,
    watchdog: ?*stall.Watchdog = null,
    task: bool = false,
    started: bool = false,
    text: []const u8 = "",

    fn destroy(r: *Run) void {
        if (r.watchdog) |w| {
            w.cancel();
            r.watchdog = null;
        }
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
    const background = json.boolean(call.input, "run_in_background") and !call.scope.disable_shell_auto_background;
    const x = try analyze.analyze(a, command);
    const id = Tasks.newShellId(rt.io);
    const dir = try b.host.data.tasks(a, call.scope.session_id);
    const t = b.timeouts();
    const asked = timeout(call.input, background, t);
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
        .timeout_ms = if (background and asked == 0) t.bg_default_ms else asked,
        .background = background,
        .detachable = !background and !call.scope.disable_shell_auto_background,
        .leaves_children = x.incomplete != null or x.base.background,
        .exit_one = expectedExitOne(x),
        .bg_exit_one = expectedBackgroundExitOne(x),
        .changes_dir = hasBackgroundDirectoryChange(x, command),
    };
    // After the last allocation above, which a copy would not know about, and
    // before `prepare` starts, which allocates here on another thread.
    r.arena = arena;
    try rt.spawn(.{ .ctx = r, .func = prepared }, prepare, r);
    r.scope.retain();
}

/// What exit code 1 of the last command means, or "" when it is a failure.
fn expectedExitOne(x: analyze.Analysis) []const u8 {
    if (x.incomplete != null or x.base.commands.len == 0) return "";
    const last = &x.base.commands[x.base.commands.len - 1];
    return exitOneForSimple(x, last);
}

/// Like `expectedExitOne`, for background commands (QC `interpretBackgroundBashExitOne`):
/// refuses `&&` chains (where an earlier command may have exited 1 without running
/// the final command) and compound control-flow statements.
fn expectedBackgroundExitOne(x: analyze.Analysis) []const u8 {
    if (x.incomplete != null or x.base.segments.len == 0) return "";
    const segs = x.base.segments;
    const last_seg = segs[segs.len - 1];
    const cmd_idx = last_seg.command orelse return "";
    // Walk back across any pipeline (`a | b | grep x`) to find what preceded it.
    var head = segs.len - 1;
    while (head > 0 and segs[head].sep == .pipe) head -= 1;
    if (segs[head].sep == .and_if) return "";
    return exitOneForSimple(x, &x.base.commands[cmd_idx]);
}

fn exitOneForSimple(x: analyze.Analysis, target: *const analyze.Simple) []const u8 {
    const e = for (x.execs) |e| {
        if (e.command.text.ptr == target.text.ptr and e.command.text.len == target.text.len) break e;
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

/// Matches QC `hasBackgroundDirectoryChange`: checks whether a top-level
/// command (or the first executable command inside a compound statement)
/// invokes `cd`, `chdir`, `pushd`, or `popd`.
fn hasBackgroundDirectoryChange(x: analyze.Analysis, command: []const u8) bool {
    if (command.len > 10_000 or x.incomplete != null) return false;
    for (x.base.segments) |seg| {
        if (seg.command) |idx| {
            if (simpleChangesDir(x.base.commands[idx])) return true;
        } else {
            const seg_start = @intFromPtr(seg.text.ptr);
            const seg_end = seg_start + seg.text.len;
            for (x.base.commands) |cmd| {
                const cs = @intFromPtr(cmd.text.ptr);
                if (cs >= seg_start and cs < seg_end) {
                    if (simpleChangesDir(cmd)) return true;
                    break;
                }
            }
        }
    }
    return false;
}

fn simpleChangesDir(cmd: analyze.Simple) bool {
    if (cmd.words.len == 0) return false;
    var i = analyze.head(cmd.words) orelse return false;
    while (i < cmd.words.len and cmd.words[i].literal()) {
        const w = cmd.words[i].value;
        if (std.mem.eql(u8, w, "command") or std.mem.eql(u8, w, "builtin") or std.mem.eql(u8, w, "noglob")) {
            i += 1;
            while (i < cmd.words.len and cmd.words[i].literal() and (std.mem.eql(u8, cmd.words[i].value, "-p") or std.mem.eql(u8, cmd.words[i].value, "--"))) i += 1;
            continue;
        }
        break;
    }
    if (i >= cmd.words.len or !cmd.words[i].literal()) return false;
    return analyze.oneOf(&.{ "cd", "chdir", "pushd", "popd" }, cmd.words[i].value);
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
    const resolved = r.b.resolveSnapshot(a, r.cwd) catch return .{ .ok = false };
    r.shell = resolved.shell;
    r.login_path = resolved.login_path;
    r.snapshot_path = resolved.snapshot_path;
    return .{};
}

/// `SHELL` when it is bash or zsh, else the first of them in the usual places.
pub fn findShell(a: Allocator, io: Io, env: *const std.process.Environ.Map) Allocator.Error![]const u8 {
    return ShellSnapshot.findShell(a, io, env);
}

fn quoted(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "'{s}'", .{try std.mem.replaceOwned(u8, a, s, "'", "'\\''")});
}

/// The whole script. The command appears once, in single quotes.
fn script(r: *Run, launch_env: *const LaunchEnv) Allocator.Error![]const u8 {
    // Nothing follows a background command.
    return scriptForWithSnapshot(r.b, r.arena.allocator(), r.scope, r.shell, launch_env.host_path, launch_env.path, r.snapshot_path, r.command, r.output, if (r.background) null else r.cwd_file);
}

/// For `shell -c`. `cwd_file` gets the directory where the command ended.
/// When `output` is non-null, truncates it first to drop startup output.
pub fn scriptFor(b: *const Bash, a: Allocator, scope: *const c.Scope, shell: []const u8, host_path: []const u8, effective_path: []const u8, command: []const u8, output: ?[]const u8, cwd_file: ?[]const u8) Allocator.Error![]const u8 {
    return scriptForWithSnapshot(b, a, scope, shell, host_path, effective_path, null, command, output, cwd_file);
}

pub fn scriptForWithSnapshot(b: *const Bash, a: Allocator, scope: *const c.Scope, shell: []const u8, host_path: []const u8, effective_path: []const u8, snapshot_path: ?[]const u8, command: []const u8, output: ?[]const u8, cwd_file: ?[]const u8) Allocator.Error![]const u8 {
    const prefix = shell_prefix.resolve(scope.rt.env);
    var inner: std.ArrayList(u8) = .empty;
    if (snapshot_path) |snap| {
        try appendPart(a, &inner, try std.fmt.allocPrint(a, "{{ source {s} 2>/dev/null || true; }}", .{try quoted(a, snap)}));
    }
    // Without a prefix, restore PATH explicitly: `zsh -c` still sources
    // `.zshenv`, and an unset PATH would otherwise fall back to the shell's
    // compiled-in default. With a prefix, the outer shell already exports
    // `host_path` before invoking it; only export `effective_path` inside
    // `inner` when settings `env.PATH` differs so sandbox/container wrappers
    // (`env -i`, `docker exec`) keep their own PATH.
    if (prefix == null or !std.mem.eql(u8, effective_path, host_path)) {
        try appendPart(a, &inner, try std.fmt.allocPrint(a, "export PATH={s}", .{try quoted(a, effective_path)}));
    }
    if (b.session_env) |s| if (s.script(s.ctx, scope.session_id)) |text| try appendPart(a, &inner, try std.fmt.allocPrint(a, "{{ {s}\n}}", .{text}));
    if (scope.workspace.clean_git_env) {
        // After the parts above, which could have set them again.
        var unset_buf: std.ArrayList(u8) = .empty;
        try unset_buf.appendSlice(a, "{ unset");
        for (@import("../base/git.zig").selector_vars) |v| try unset_buf.print(a, " {s}", .{v});
        try unset_buf.appendSlice(a, "; true; }");
        try appendPart(a, &inner, unset_buf.items);
    }
    if (prefix != null) {
        try appendPart(a, &inner, "{ " ++ shell_prefix.agnostic_extglob_guard ++ "; }");
    } else {
        const name = util.basename(shell);
        if (std.mem.startsWith(u8, name, "zsh")) {
            try appendPart(a, &inner, "{ setopt NO_EXTENDED_GLOB NO_BARE_GLOB_QUAL NO_KSH_GLOB NO_GLOB_SUBST 2>/dev/null || true; }");
        } else if (std.mem.startsWith(u8, name, "bash")) {
            try appendPart(a, &inner, "{ shopt -u extglob 2>/dev/null || true; }");
        }
    }
    try appendPart(a, &inner, try std.fmt.allocPrint(a, "eval {s}", .{try quoted(a, command)}));
    if (cwd_file) |file| try appendPart(a, &inner, try std.fmt.allocPrint(a, "pwd -P >| {s}", .{try quoted(a, file)}));

    if (prefix) |p| {
        const body = try shell_prefix.wrapPosixCommand(a, inner.items, p);
        if (output) |out| {
            // Discard startup output (such as from `.zshenv`) and restore host PATH
            // before resolving the prefix so neither `.zshenv` nor settings
            // `env.PATH` can hijack a bare prefix name. Keeping `: >|` outside the
            // prefix also preserves any startup error from the prefix.
            return std.fmt.allocPrint(a, ": >| {s} && export PATH={s} && {s}", .{ try quoted(a, out), try quoted(a, host_path), body });
        }
        return std.fmt.allocPrint(a, "export PATH={s} && {s}", .{ try quoted(a, host_path), body });
    }
    if (output) |out| {
        // What startup files (such as `.zshenv`) printed is not output of the command.
        return std.fmt.allocPrint(a, ": >| {s} && {s}", .{ try quoted(a, out), inner.items });
    }
    return inner.items;
}

fn appendPart(a: Allocator, out: *std.ArrayList(u8), part_text: []const u8) Allocator.Error!void {
    if (out.items.len > 0) try out.appendSlice(a, " && ");
    try out.appendSlice(a, part_text);
}

/// The environment of a command.
pub fn childEnv(b: *const Bash, a: Allocator, scope: *const c.Scope) Allocator.Error!std.process.Environ.Map {
    var o = b.env;
    o.clean_git = scope.workspace.clean_git_env;
    var env = try env_mod.filter(a, scope.rt.env, o);
    for ([_][2][]const u8{ .{ "TERM", "xterm-256color" }, .{ "PAGER", "cat" }, .{ "GIT_PAGER", "cat" }, .{ "GIT_EDITOR", "true" } }) |x| try env.put(x[0], x[1]);
    return env;
}

/// The outer process environment and the `PATH` values for `scriptFor`.
/// When a shell prefix is active, the outer shell keeps the filtered host
/// `PATH` so `settings.json` `env.PATH` cannot spoof a bare prefix name while
/// still honoring `hidden` and redaction rules.
pub const LaunchEnv = struct {
    env: std.process.Environ.Map,
    host_path: []const u8,
    path: []const u8,
};

pub fn launchEnv(b: *const Bash, a: Allocator, scope: *const c.Scope) Allocator.Error!LaunchEnv {
    return launchEnvWithLoginPath(b, a, scope, null);
}

fn hasExtraKey(extra: []const [2][]const u8, key: []const u8) bool {
    for (extra) |kv| if (std.mem.eql(u8, kv[0], key)) return true;
    return false;
}

pub fn launchEnvWithLoginPath(b: *const Bash, a: Allocator, scope: *const c.Scope, raw_login_path: ?[]const u8) Allocator.Error!LaunchEnv {
    const login_path = if (ShellSnapshot.isHiddenKey(b.env.hidden, "PATH")) null else raw_login_path;
    var env = try childEnv(b, a, scope);
    const has_settings_path = hasExtraKey(b.env.extra, "PATH");
    const effective_path = if (!has_settings_path)
        (if (login_path) |lp| try a.dupe(u8, lp) else try a.dupe(u8, env.get("PATH") orelse ""))
    else
        try a.dupe(u8, env.get("PATH") orelse "");
    if (shell_prefix.resolve(scope.rt.env) != null) {
        var host_o = b.env;
        host_o.clean_git = scope.workspace.clean_git_env;
        host_o.extra = &.{};
        const host_env = try env_mod.filter(a, scope.rt.env, host_o);
        const host_path = if (login_path) |lp| try a.dupe(u8, lp) else try a.dupe(u8, host_env.get("PATH") orelse "");
        if (login_path != null or host_env.get("PATH") != null) {
            try env.put("PATH", host_path);
        } else {
            _ = env.swapRemove("PATH");
        }
        return .{ .env = env, .host_path = host_path, .path = effective_path };
    }
    if (!has_settings_path) {
        if (login_path) |lp| try env.put("PATH", lp);
    }
    return .{ .env = env, .host_path = effective_path, .path = effective_path };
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
    const launch_env = try launchEnvWithLoginPath(r.b, a, r.scope, r.login_path);
    r.process = try Process.start(r.rt, .{
        .argv = &.{ r.shell, "-c", try script(r, &launch_env) },
        .env = &launch_env.env,
        .cwd = r.cwd,
        .output = r.output,
        .timeout_ms = r.timeout_ms,
        .max_output_bytes = r.b.max_output_bytes,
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
    const output_file = a.dupe(u8, r.output) catch "";
    const command = a.dupe(u8, r.command) catch "";
    const cwd_note = bgCwdNote(r, a) catch "";
    r.answer(.{
        .content = .{ .string = std.fmt.allocPrint(a, "Command running in background with ID: {s}. Output is being written to: {s}.{s} To check interim output, use Read on that file path.{s}", .{ id, output_file, whenDone(r), cwd_note }) catch "" },
        .structured = json.object(a, .{
            .kind = "backgrounded",
            .taskId = id,
            .outputFile = output_file,
            .command = command,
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

fn bgCwdNote(r: *const Run, a: Allocator) Allocator.Error![]const u8 {
    if (!r.changes_dir) return "";
    return std.fmt.allocPrint(a, "\nSession cwd remains {s}; directory changes made by the backgrounded command do not apply to subsequent commands.", .{r.cwd});
}

/// Makes a task of the running command.
fn detach(r: *Run) Allocator.Error!void {
    const now = Io.Clock.real.now(r.rt.io).toMilliseconds();
    const limit = if (r.background) r.timeout_ms else r.b.timeouts().bg_default_ms;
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
    r.watchdog = stall.Watchdog.start(r.rt, .{
        .tasks = r.b.tasks,
        .task_id = &r.id,
        .tool_use_id = r.tool_use_id,
        .owner_agent_id = r.scope.agent_id,
        .output_path = r.output,
        .description = r.description,
        .check_interval_ms = r.b.stall_check_interval_ms,
        .threshold_ms = r.b.stall_threshold_ms,
    }) catch null;
}

fn stopTask(ctx: *anyopaque, _: *c.Runtime, _: Tasks.StopReason) void {
    const r: *Run = @ptrCast(@alignCast(ctx));
    if (r.watchdog) |w| {
        w.cancel();
        r.watchdog = null;
    }
    if (r.process) |p| p.stop(.stopped);
}

// ---- time limit -------------------------------------------------------------

fn onDeadline(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    const p = r.process.?;
    if (r.call.?.cancel.requested()) return; // the worker sees it as well
    if (r.b.tasks.runningShells() >= max_background) return p.stop(.timeout);
    detach(r) catch return p.stop(.timeout);
    p.extend(r.b.timeouts().bg_default_ms, &rt.root_cancel);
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
    const output_file = a.dupe(u8, r.output) catch "";
    const command = a.dupe(u8, r.command) catch "";
    const timeout_text = if (r.timeout_ms < 1000)
        std.fmt.allocPrint(a, "{d}ms", .{r.timeout_ms}) catch ""
    else
        std.fmt.allocPrint(a, "{d}s", .{(r.timeout_ms + 500) / 1000}) catch "";
    const line = std.fmt.allocPrint(a, "Command did not complete within its {s} timeout and was moved to the background (ID: {s}).", .{ timeout_text, id }) catch "";
    const cwd_note = bgCwdNote(r, a) catch "";
    r.answer(.{
        .content = .{ .string = std.fmt.allocPrint(a, "{s}{s}{s} Output is being written to: {s}.{s} If it is still running after {s} in the background, it will be stopped and you will be notified. It is running now: do not start a second copy while it runs. If it is no longer needed, stop it with TaskStop.{s} To check interim output, use Read on that file path.{s}", .{
            res.text,
            if (res.text.len > 0) "\n" else "",
            line,
            output_file,
            whenDone(r),
            duration(a, r.b.timeouts().bg_default_ms) catch "",
            if (res.text.len > 0) "" else " No output had been read from it when it was moved. A program that buffers its output, or a pipe into one such as tail, can keep the output file empty until the command finishes.",
            cwd_note,
        }) catch "" },
        .structured = json.object(a, .{
            .kind = "backgrounded",
            .pid = r.process.?.pid.load(.acquire),
            .taskId = id,
            .outputFile = output_file,
            .command = command,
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
    if (r.watchdog) |w| {
        w.cancel();
        r.watchdog = null;
    }
    const e = r.process.?.exit;
    // A command that moved to the background still wrote it; nobody reads it.
    if (!r.background) Io.Dir.cwd().deleteFile(r.rt.io, r.cwd_file) catch {};
    appendExitMarker(r.rt.io, r.output, e);
    const expected = e.code == 1 and e.signal == null and r.bg_exit_one.len > 0;
    if (e.why == .timeout) if (r.b.tasks.find(&r.id)) |t| {
        t.stop_reason = .time_limit;
    };
    _ = r.b.tasks.settle(&r.id, 1, .{
        .status = if (e.why != .none or e.signal != null) .killed else if (e.failed != null) .failed else if (e.code == 0 or expected) .completed else .failed,
        .exit_code = e.code,
        .exit_note = if (expected) r.bg_exit_one else "",
    });
    r.destroy();
}

/// Matches QC `TaskOutput.appendExitMarker`: tells readers of a background
/// output file how the command ended. Refuses symlinks and ignores I/O errors.
pub fn appendExitMarker(io: Io, path: []const u8, exit: Process.Exit) void {
    if (exit.failed != null) return;
    if (path.len > std.fs.max_path_bytes) return;
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;

    var line_buf: [64]u8 = undefined;
    const killed = exit.why != .none or exit.signal != null;
    const text = if (killed) "\n[killed]\n" else std.fmt.bufPrint(&line_buf, "\n[exited with code {d}]\n", .{exit.code}) catch return;

    spill.createPrivateDir(io, util.dirname(path)) catch {};
    const fd = std.c.open(
        path_buf[0..path.len :0].ptr,
        .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true },
        @as(c_uint, 0o600),
    );
    if (fd < 0) return;
    const f: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer f.close(io);
    const st = f.stat(io) catch return;
    if (st.kind != .file) return;
    var written: usize = 0;
    while (written < text.len) {
        const n = std.c.write(fd, text.ptr + written, text.len - written);
        if (n > 0) {
            written += @intCast(n);
            continue;
        }
        if (n < 0 and std.c.errno(n) == .INTR) continue;
        return;
    }
}

const Collected = struct {
    text: []const u8,
    /// Set when the output is too long for the conversation.
    saved: ?struct { path: []const u8, size: u64, kept: u64, preview: []const u8, tail: []const u8 } = null,
    /// Real path of the directory the command ended in.
    cwd: ?[]const u8 = null,
    /// Plain file reads confirmed from finished output, recorded on the main thread.
    recorded_reads: []const file_reads.RecordedFile = &.{},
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
    const size = if (cwd.statFile(io, r.output, .{})) |st| st.size else |_| {
        try recordReads(r, a, &out);
        return out;
    };
    if (size <= inline_bytes) {
        const raw = cwd.readFileAlloc(io, r.output, a, .limited(inline_bytes + 1)) catch "";
        out.text = trimOutput(try std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(raw)}));
        cwd.deleteFile(io, r.output) catch {};
        try recordReads(r, a, &out);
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
    const max_saved = r.b.max_saved_bytes;
    if (size > max_saved) if (cwd.openFile(io, path, .{ .mode = .read_write })) |f| {
        defer f.close(io);
        if (f.setLength(io, max_saved)) |_| {
            kept = max_saved;
        } else |_| {}
    } else |_| {};
    out.saved = .{
        .path = path,
        .size = size,
        .kept = kept,
        .preview = try std.fmt.allocPrint(a, "{s}" ++ omitted_mark ++ "{s}", .{ util.truncateUtf16(head, preview_chars), spill.lastUtf16(tail, preview_chars) }),
        .tail = tail,
    };
    try recordReads(r, a, &out);
    return out;
}

fn recordReads(r: *Run, a: Allocator, out: *Collected) Allocator.Error!void {
    const p = r.process orelse return;
    const e = p.exit;
    if (e.failed != null or e.why != .none or e.signal != null) return;
    out.recorded_reads = try file_reads.collect(a, r.rt.io, r.b.host, r.command, r.cwd, e.code, out.saved != null, out.text);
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
    if (!std.mem.eql(u8, before, r.scope.cwd)) {
        if (r.b.on_cwd_changed) |cb| cb.func(cb.ctx, r.scope, before, r.scope.cwd);
    }
    if (e.failed) |why| return Host.failed(a, false, "The command could not be started: {s}", .{why});
    const persisted: ?json.Value = if (out.saved) |s| try json.object(a, .{
        .path = s.path,
        .originalSizeBytes = s.size,
        .savedSizeBytes = s.kept,
        .truncated = s.kept < s.size,
        .preview = s.preview,
        .tailPreview = s.tail,
    }) else null;
    const shown = if (out.saved) |s| blk: {
        const preview = if (s.preview.len > 0) s.preview else "(Command produced no text preview)";
        const header = if (s.kept < s.size)
            try std.fmt.allocPrint(a, "Output exceeded the {s} persist limit; only the first {s} were saved to:", .{
                try spill.fileSize(a, @intCast(r.b.max_saved_bytes)),
                try spill.fileSize(a, @intCast(s.kept)),
            })
        else
            try std.fmt.allocPrint(a, "Output too large ({s}). Full output saved to:", .{try spill.fileSize(a, @intCast(s.size))});
        break :blk try std.fmt.allocPrint(a, "{s}\n{s}\n\nPreview (head and tail, up to 2000 characters):\n{s}", .{ header, s.path, preview });
    } else out.text;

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
    for (out.recorded_reads) |rec| {
        if (r.scope.read_state.get(rec.path) == null) {
            r.scope.read_state.put(rec.path, rec.state) catch {};
        }
    }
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
        const with_monitor = (try blockedSleep(a, x[0], true)).?;
        try std.testing.expect(std.mem.startsWith(u8, with_monitor["<tool_use_error>Blocked: ".len..], x[1]));
        try std.testing.expect(std.mem.find(u8, with_monitor, "use Monitor with an until-loop") != null);
        const without_monitor = (try blockedSleep(a, x[0], false)).?;
        try std.testing.expect(std.mem.startsWith(u8, without_monitor["<tool_use_error>Blocked: ".len..], x[1]));
        try std.testing.expect(std.mem.find(u8, without_monitor, "Monitor") == null);
    }
    for ([_][]const u8{ "sleep 5", "sleep 60 &", "sleep 60 | cat", "sleep $X", "sleepy 60", "echo; sleep 60", "sleep 30 30" }) |s|
        try std.testing.expect(try blockedSleep(a, s, true) == null);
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

test "bash: appendExitMarker formats outcomes and refuses symlinks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    const Case = struct { name: []const u8, before: []const u8, exit: Process.Exit, want: []const u8 };
    for ([_]Case{
        .{ .name = "ok_nl", .before = "LATE-5\n", .exit = .{ .code = 0 }, .want = "LATE-5\n\n[exited with code 0]\n" },
        .{ .name = "ok_no_nl", .before = "NO_NL", .exit = .{ .code = 0 }, .want = "NO_NL\n[exited with code 0]\n" },
        .{ .name = "empty", .before = "", .exit = .{ .code = 0 }, .want = "\n[exited with code 0]\n" },
        .{ .name = "exit_3", .before = "err\n", .exit = .{ .code = 3 }, .want = "err\n\n[exited with code 3]\n" },
        .{ .name = "exit_1", .before = "", .exit = .{ .code = 1 }, .want = "\n[exited with code 1]\n" },
        .{ .name = "exit_137", .before = "", .exit = .{ .code = 137 }, .want = "\n[exited with code 137]\n" },
        .{ .name = "signal", .before = "hi\n", .exit = .{ .code = 137, .signal = 9 }, .want = "hi\n\n[killed]\n" },
        .{ .name = "stopped", .before = "hi\n", .exit = .{ .code = 143, .signal = 15, .why = .stopped }, .want = "hi\n\n[killed]\n" },
        .{ .name = "timeout", .before = "hi\n", .exit = .{ .code = 143, .signal = 15, .why = .timeout }, .want = "hi\n\n[killed]\n" },
        .{ .name = "canceled", .before = "hi\n", .exit = .{ .code = 143, .signal = 15, .why = .canceled }, .want = "hi\n\n[killed]\n" },
        .{ .name = "output_limit", .before = "hi\n", .exit = .{ .code = 143, .signal = 15, .why = .output_limit }, .want = "hi\n\n[killed]\n" },
        .{ .name = "failed_spawn", .before = "keep", .exit = .{ .code = -1, .failed = "nope" }, .want = "keep" },
    }) |tc| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}.output", .{ root, tc.name });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = tc.before });
        appendExitMarker(io, path, tc.exit);
        const got = util.readFile(a, io, path, 4096).?;
        try std.testing.expectEqualStrings(tc.want, got);
    }

    // O_NOFOLLOW: a symlink at the output path must not be written through.
    const target = try std.fmt.allocPrint(a, "{s}/real.txt", .{root});
    const link = try std.fmt.allocPrint(a, "{s}/link.output", .{root});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = target, .data = "untouched" });
    try Io.Dir.cwd().symLink(io, target, link, .{});
    appendExitMarker(io, link, .{ .code = 0 });
    try std.testing.expectEqualStrings("untouched", util.readFile(a, io, target, 4096).?);

    // O_NONBLOCK + regular-file check: a FIFO at the output path must not block.
    const fifo = try std.fmt.allocPrintSentinel(a, "{s}/pipe.output", .{root}, 0);
    const mkfifo = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    }.mkfifo;
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(fifo.ptr, 0o600));
    appendExitMarker(io, fifo, .{ .code = 0 });
}

test "bash: background output file endings and notification ordering" {
    const Inbox = @import("../runtime/inbox.zig");
    const Scope = @import("../runtime/Scope.zig");
    const task_stop = @import("task_stop.zig");

    const Harness = struct {
        env: c.Runtime.Testing,
        arena: std.heap.ArenaAllocator,
        tmp: std.testing.TmpDir,
        root: []const u8,
        inbox: Inbox,
        view: c.ToolView = .{},
        scope: *c.Scope,
        tasks: Tasks,
        host: Host,
        bash: Bash,
        bash_tool: c.Tool,
        stop_tool: c.Tool,
        done: bool = false,
        last_result: c.ToolResult = .{ .content = .{ .string = "" } },
        /// Snapshot of the output file taken at the exact moment a notification arrives.
        notified_text: ?[]const u8 = null,
        notified_file: ?[]const u8 = null,
        notified_content: ?[]const u8 = null,

        fn init(h: *@This()) !void {
            h.* = .{
                .env = try .init(),
                .arena = .init(std.testing.allocator),
                .tmp = std.testing.tmpDir(.{}),
                .root = "",
                .inbox = .init(std.testing.allocator),
                .scope = undefined,
                .tasks = undefined,
                .host = undefined,
                .bash = undefined,
                .bash_tool = undefined,
                .stop_tool = undefined,
            };
            const a = h.arena.allocator();
            try h.env.env.put("PATH", "/usr/bin:/bin");
            h.root = try h.tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
            h.scope = try Scope.create(h.env.rt, .{ .session_id = "s1", .cwd = h.root, .tools = &h.view });
            h.tasks = .{
                .rt = h.env.rt,
                .output = .{ .ptr = h, .emit = ignoreFrame },
                .inbox = &h.inbox,
                .main_input = .{ .ptr = h, .push = onNotify },
            };
            h.host = .{
                .rt = h.env.rt,
                .data = .{ .root = h.root, .project = try std.fmt.allocPrint(a, "{s}/projects/p", .{h.root}) },
                .home = h.root,
                .config_dir_name = ".qoder",
            };
            h.bash = .{ .host = &h.host, .tasks = &h.tasks };
            h.bash_tool = try h.bash.tool(a);
            h.stop_tool = try task_stop.tool(a, &h.tasks);
        }

        fn deinit(h: *@This()) void {
            h.bash.deinit();
            h.tasks.deinit();
            h.scope.release();
            h.inbox.deinit();
            h.tmp.cleanup();
            h.arena.deinit();
            h.env.deinit();
        }

        fn ignoreFrame(_: *anyopaque, _: *const c.Scope, _: c.Frame) void {}

        fn onNotify(ctx: *anyopaque, item: c.Item) error{ OutOfMemory, Full }!void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            const a = h.arena.allocator();
            h.notified_text = try a.dupe(u8, item.text);
            const open_tag = "<output-file>";
            const close_tag = "</output-file>";
            if (std.mem.find(u8, item.text, open_tag)) |start| {
                const rest = item.text[start + open_tag.len ..];
                if (std.mem.find(u8, rest, close_tag)) |end| {
                    const path = try a.dupe(u8, rest[0..end]);
                    h.notified_file = path;
                    h.notified_content = util.readFile(a, std.testing.io, path, 1 << 20);
                }
            }
        }

        fn onResult(ctx: *anyopaque, _: *c.Runtime, res: ?*const c.ToolResult) void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            h.last_result = res.?.*;
            h.done = true;
        }

        fn callTool(h: *@This(), t: c.Tool, input: json.Value) c.ToolResult {
            var cancel: c.Cancel = .{};
            var call: c.ToolCall = .{
                .id = "call_1",
                .name = t.spec.name,
                .input = input,
                .message_uuid = @splat('0'),
                .scope = h.scope,
                .arena = h.arena.allocator(),
                .cancel = &cancel,
            };
            h.done = false;
            t.vtable.run(t.ptr, &call, .{ .ctx = h, .func = onResult });
            h.env.rt.pumpUntil(&h.done);
            return h.last_result;
        }

        fn waitNotification(h: *@This()) void {
            while (h.notified_text == null) h.env.rt.pumpOnce();
        }

        fn clearNotification(h: *@This()) void {
            h.notified_text = null;
            h.notified_file = null;
            h.notified_content = null;
        }
    };

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // 1. Exit 0 with trailing newline: marker is in file before notification arrives,
    //    and does not appear in the notification itself.
    h.clearNotification();
    _ = h.callTool(h.bash_tool, try json.object(a, .{ .command = "echo LATE-5", .run_in_background = true }));
    h.waitNotification();
    try std.testing.expectEqualStrings("LATE-5\n\n[exited with code 0]\n", h.notified_content.?);
    try std.testing.expect(std.mem.find(u8, h.notified_text.?, "[exited with code") == null);

    // 2. Output without a final newline.
    h.clearNotification();
    _ = h.callTool(h.bash_tool, try json.object(a, .{ .command = "printf NO_NL", .run_in_background = true }));
    h.waitNotification();
    try std.testing.expectEqualStrings("NO_NL\n[exited with code 0]\n", h.notified_content.?);

    // 3. Non-zero exit code.
    h.clearNotification();
    _ = h.callTool(h.bash_tool, try json.object(a, .{ .command = "echo bad; exit 3", .run_in_background = true }));
    h.waitNotification();
    try std.testing.expectEqualStrings("bad\n\n[exited with code 3]\n", h.notified_content.?);

    // 4. Expected exit code 1 still records [exited with code 1].
    h.clearNotification();
    _ = h.callTool(h.bash_tool, try json.object(a, .{ .command = "echo a | grep z", .run_in_background = true }));
    h.waitNotification();
    try std.testing.expectEqualStrings("\n[exited with code 1]\n", h.notified_content.?);

    // 5. Killed by signal.
    h.clearNotification();
    _ = h.callTool(h.bash_tool, try json.object(a, .{ .command = "kill -9 $$", .run_in_background = true }));
    h.waitNotification();
    try std.testing.expectEqualStrings("\n[killed]\n", h.notified_content.?);

    // 6. Stopped with TaskStop: [killed] is already on disk when TaskStop returns.
    h.clearNotification();
    const bg = h.callTool(h.bash_tool, try json.object(a, .{ .command = "echo before; sleep 10", .run_in_background = true }));
    const task_id = json.str(bg.structured.?, "taskId");
    const out_file = json.str(bg.structured.?, "outputFile");
    const ready_until = util.monoMs(std.testing.io) + 5_000;
    while (util.monoMs(std.testing.io) < ready_until) {
        if (std.mem.eql(u8, util.readFile(a, std.testing.io, out_file, 4096) orelse "", "before\n")) break;
        Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    const stopped = h.callTool(h.stop_tool, try json.object(a, .{ .task_id = task_id }));
    try std.testing.expect(!stopped.is_error);
    try std.testing.expectEqualStrings("before\n\n[killed]\n", util.readFile(a, std.testing.io, out_file, 4096).?);

    // 7. Background time limit.
    h.clearNotification();
    _ = h.callTool(h.bash_tool, try json.object(a, .{ .command = "echo timed; sleep 10", .run_in_background = true, .timeout = 500 }));
    h.waitNotification();
    try std.testing.expectEqualStrings("timed\n\n[killed]\n", h.notified_content.?);

    // 8. Command moved to background on foreground timeout: initialOutput has no marker,
    //    final output file ends with [exited with code 0].
    h.clearNotification();
    const moved = h.callTool(h.bash_tool, try json.object(a, .{ .command = "echo start; sleep 1.2; echo end", .timeout = 500 }));
    try std.testing.expectEqualStrings("backgrounded", json.str(moved.structured.?, "kind"));
    try std.testing.expectEqualStrings("start", json.str(moved.structured.?, "initialOutput"));
    h.waitNotification();
    try std.testing.expectEqualStrings("start\nend\n\n[exited with code 0]\n", h.notified_content.?);

    // 9. Background command cut at the output size limit ends with [killed].
    h.clearNotification();
    h.bash.max_output_bytes = 512;
    _ = h.callTool(h.bash_tool, try json.object(a, .{ .command = "head -c 2048 /dev/zero | tr '\\0' 'a'; sleep 5", .run_in_background = true }));
    h.waitNotification();
    try std.testing.expect(std.mem.endsWith(u8, h.notified_content.?, "\n[killed]\n"));
    h.bash.max_output_bytes = Process.default_max_output_bytes;

    // 10. Foreground spill file does NOT get an exit marker.
    const fg = h.callTool(h.bash_tool, try json.object(a, .{ .command = "seq 1 10000" }));
    const persisted = json.get(fg.structured.?, "persistedOutput").?;
    const spill_path = json.str(persisted, "path");
    const spill_body = util.readFile(a, std.testing.io, spill_path, 1 << 20).?;
    try std.testing.expect(std.mem.find(u8, spill_body, "[exited with code") == null);
    try std.testing.expect(std.mem.find(u8, spill_body, "[killed]") == null);
    try std.testing.expect(std.mem.find(u8, json.str(persisted, "tailPreview"), "[exited with code") == null);
}

test "bash: shell prefix wraps commands, preserves cd/bg/exit/timeout, and fails closed" {
    const Inbox = @import("../runtime/inbox.zig");
    const Scope = @import("../runtime/Scope.zig");
    const task_stop = @import("task_stop.zig");
    const io = std.testing.io;

    var env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "sub");
    const sub = try std.fs.path.join(a, &.{ root, "sub" });

    // Audit wrapper: logs invocation to a file and delegates to /bin/sh -c "$1".
    const log_file = try std.fs.path.join(a, &.{ root, "prefix.log" });
    const wrapper = try std.fs.path.join(a, &.{ root, "wrap" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "wrap",
        .data = try std.fmt.allocPrint(a, "#!/bin/sh\nprintf 'WRAPPED\\n' >> '{s}'\nexec /bin/sh -c \"$1\"\n", .{log_file}),
        .flags = .{ .permissions = .executable_file },
    });

    var inbox: Inbox = .init(std.testing.allocator);
    defer inbox.deinit();
    var view: c.ToolView = .{};
    const scope = try Scope.create(env.rt, .{ .session_id = "s-prefix", .cwd = root, .tools = &view });
    defer scope.release();

    const State = struct {
        done: bool = false,
        res: c.ToolResult = .{ .content = .{ .string = "" } },
        notified: bool = false,
        fn ignore(_: *anyopaque, _: *const c.Scope, _: c.Frame) void {}
        fn onNotify(ctx: *anyopaque, _: c.Item) error{ OutOfMemory, Full }!void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).notified = true;
        }
        fn onRes(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.res = r.?.*;
            s.done = true;
        }
    };
    var st: State = .{};
    var tasks: Tasks = .{
        .rt = env.rt,
        .output = .{ .ptr = &st, .emit = State.ignore },
        .inbox = &inbox,
        .main_input = .{ .ptr = &st, .push = State.onNotify },
    };
    defer tasks.deinit();
    var host: Host = .{
        .rt = env.rt,
        .data = .{ .root = root, .project = try std.fmt.allocPrint(a, "{s}/projects/p", .{root}) },
        .home = root,
        .config_dir_name = ".qoder",
    };
    var bash: Bash = .{ .host = &host, .tasks = &tasks };
    defer bash.deinit();
    const bash_tool = try bash.tool(a);
    const stop_tool = try task_stop.tool(a, &tasks);

    const runCmd = struct {
        fn call(rt: *c.Runtime, s: *State, sc: *c.Scope, t: c.Tool, alloc: Allocator, input: json.Value) c.ToolResult {
            var cancel: c.Cancel = .{};
            var tc: c.ToolCall = .{
                .id = "c1",
                .name = t.spec.name,
                .input = input,
                .message_uuid = @splat('0'),
                .scope = sc,
                .arena = alloc,
                .cancel = &cancel,
            };
            s.done = false;
            t.vtable.run(t.ptr, &tc, .{ .ctx = s, .func = State.onRes });
            rt.pumpUntil(&s.done);
            return s.res;
        }
    }.call;

    // 1. scriptFor uses shell-agnostic extglob guard and keeps `: >| output` outside prefix.
    try env.env.put("PATH", "/usr/bin:/bin");
    try env.env.put("QODER_SHELL_PREFIX", wrapper);
    const built = try scriptFor(&bash, a, scope, "/bin/zsh", "/usr/bin:/bin", "/usr/bin:/bin", "echo hi", "/tmp/out", "/tmp/cwd");
    try std.testing.expect(std.mem.startsWith(u8, built, ": >| '/tmp/out' && "));
    try std.testing.expect(std.mem.find(u8, built, shell_prefix.agnostic_extglob_guard) != null);
    try std.testing.expect(std.mem.find(u8, built, wrapper) != null);

    // 2. Permission target and traits judge the original command, not the wrapped one.
    var dummy_cancel: c.Cancel = .{};
    const perm_call: c.ToolCall = .{
        .id = "p1",
        .name = "Bash",
        .input = try json.object(a, .{ .command = "echo safe" }),
        .message_uuid = @splat('0'),
        .scope = scope,
        .arena = a,
        .cancel = &dummy_cancel,
    };
    const target = bash_tool.vtable.permission_target(bash_tool.ptr, &perm_call);
    try std.testing.expectEqualStrings("echo safe", target.kind.shell.command);
    try std.testing.expect(bash_tool.vtable.traits(bash_tool.ptr, &perm_call).read_only);

    // 3. Foreground command, exit code, and `cd` tracking all work through the prefix.
    const CwdRec = struct {
        a: Allocator,
        events: std.ArrayList([2][]const u8) = .empty,
        fn on(ctx: *anyopaque, _: *c.Scope, old_cwd: []const u8, new_cwd: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.events.append(self.a, .{
                self.a.dupe(u8, old_cwd) catch "",
                self.a.dupe(u8, new_cwd) catch "",
            }) catch {};
        }
    };
    var cwd_rec: CwdRec = .{ .a = a };
    bash.on_cwd_changed = .{ .ctx = &cwd_rec, .func = CwdRec.on };
    defer bash.on_cwd_changed = null;

    const ok = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "cd sub && printf 'ok!'" }));
    try std.testing.expect(!ok.is_error);
    try std.testing.expectEqualStrings("ok!", ok.content.string);
    try std.testing.expectEqualStrings(sub, scope.cwd);
    try std.testing.expectEqual(@as(usize, 1), cwd_rec.events.items.len);
    try std.testing.expectEqualStrings(root, cwd_rec.events.items[0][0]);
    try std.testing.expectEqualStrings(sub, cwd_rec.events.items[0][1]);
    try std.testing.expectEqualStrings("WRAPPED\n", util.readFile(a, io, log_file, 4096).?);

    // Staying in the same cwd does not fire on_cwd_changed again.
    _ = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "pwd" }));
    try std.testing.expectEqual(@as(usize, 1), cwd_rec.events.items.len);

    // Leaving workspace resets cwd back to root and fires on_cwd_changed.
    _ = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "cd /" }));
    try std.testing.expectEqualStrings(root, scope.cwd);
    try std.testing.expectEqual(@as(usize, 2), cwd_rec.events.items.len);
    try std.testing.expectEqualStrings(sub, cwd_rec.events.items[1][0]);
    try std.testing.expectEqualStrings(root, cwd_rec.events.items[1][1]);

    const fail_res = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "printf boom >&2; exit 7" }));
    try std.testing.expect(fail_res.is_error);
    try std.testing.expectEqual(7, json.int(fail_res.structured.?, "exitCode"));
    try std.testing.expect(std.mem.find(u8, fail_res.content.string, "boom") != null);

    // 4. Background command + TaskStop works through the prefix.
    st.notified = false;
    const bg = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "echo bg; sleep 10", .run_in_background = true }));
    const task_id = json.str(bg.structured.?, "taskId");
    const out_file = json.str(bg.structured.?, "outputFile");
    const deadline = util.monoMs(io) + 5_000;
    while (util.monoMs(io) < deadline) {
        if (std.mem.eql(u8, util.readFile(a, io, out_file, 4096) orelse "", "bg\n")) break;
        Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    const stopped = runCmd(env.rt, &st, scope, stop_tool, a, try json.object(a, .{ .task_id = task_id }));
    try std.testing.expect(!stopped.is_error);
    const bg_content = util.readFile(a, io, out_file, 4096).?;
    try std.testing.expect(std.mem.startsWith(u8, bg_content, "bg\n"));
    try std.testing.expect(std.mem.endsWith(u8, bg_content, "\n[killed]\n"));

    // 4b. Foreground timeout moves to background and completes through the prefix.
    st.notified = false;
    const moved = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "echo first; sleep 1.2; echo second", .timeout = 500 }));
    try std.testing.expectEqualStrings("backgrounded", json.str(moved.structured.?, "kind"));
    while (!st.notified) env.rt.pumpOnce();
    const moved_content = util.readFile(a, io, json.str(moved.structured.?, "outputFile"), 4096).?;
    try std.testing.expectEqualStrings("first\nsecond\n\n[exited with code 0]\n", moved_content);

    // 5. Missing prefix fails closed and never executes the original command.
    const marker = try std.fs.path.join(a, &.{ root, "should-not-exist" });
    try env.env.put("QODER_SHELL_PREFIX", try std.fs.path.join(a, &.{ root, "missing-prefix" }));
    const missing = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = try std.fmt.allocPrint(a, "touch '{s}' && echo RAN", .{marker}) }));
    try std.testing.expect(missing.is_error);
    try std.testing.expect(json.int(missing.structured.?, "exitCode") == 127);
    try std.testing.expect(!util.exists(io, marker));
    try std.testing.expect(std.mem.find(u8, missing.content.string, "RAN") == null);

    // 6. CLAUDE_CODE_SHELL_PREFIX works as fallback, and QODER_SHELL_PREFIX="" disables it.
    _ = env.env.swapRemove("QODER_SHELL_PREFIX");
    try env.env.put("CLAUDE_CODE_SHELL_PREFIX", try std.fs.path.join(a, &.{ root, "missing-compat" }));
    const compat_missing = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = try std.fmt.allocPrint(a, "touch '{s}'", .{marker}) }));
    try std.testing.expect(compat_missing.is_error);
    try std.testing.expect(!util.exists(io, marker));

    try env.env.put("QODER_SHELL_PREFIX", "");
    const disabled = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "echo direct" }));
    try std.testing.expect(!disabled.is_error);
    try std.testing.expectEqualStrings("direct", disabled.content.string);
}

test "bash: preserves process PATH across zsh/bash, fg/bg, special entries, and unset PATH" {
    const Inbox = @import("../runtime/inbox.zig");
    const Scope = @import("../runtime/Scope.zig");
    const io = std.testing.io;

    var env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    // Fake venv, spaced dir, special-char dir, inline-override dir, and home with login/zshenv files.
    try tmp.dir.createDirPath(io, "fake-venv/bin");
    try tmp.dir.createDirPath(io, "dir with spaces/bin");
    try tmp.dir.createDirPath(io, "dir'quote$var/bin");
    try tmp.dir.createDirPath(io, "override/bin");
    try tmp.dir.createDirPath(io, "home");

    const writeExec = struct {
        fn f(dir: Io.Dir, sub: []const u8, body: []const u8) !void {
            try dir.writeFile(io, .{ .sub_path = sub, .data = body, .flags = .{ .permissions = .executable_file } });
        }
    }.f;
    try writeExec(tmp.dir, "fake-venv/bin/python3", "#!/bin/sh\necho FAKE-VENV-PYTHON3\n");
    try writeExec(tmp.dir, "dir with spaces/bin/spaced-tool", "#!/bin/sh\necho SPACED-TOOL-OK\n");
    try writeExec(tmp.dir, "dir'quote$var/bin/qtool", "#!/bin/sh\necho QTOOL-OK\n");
    try writeExec(tmp.dir, "override/bin/python3", "#!/bin/sh\necho OVERRIDE-PYTHON3\n");

    try tmp.dir.writeFile(io, .{ .sub_path = "home/.zprofile", .data = "export ZPROFILE_EXPORT=from_zprofile\nexport PATH=\"/only-zprofile/bin:$PATH\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.bash_profile", .data = "export BASH_PROFILE_EXPORT=from_bash_profile\nexport PATH=\"/only-bash-profile/bin:$PATH\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.zshenv", .data = "echo NOISE_FROM_ZSHENV\nexport ZSHENV_EXPORT=from_zshenv\nexport PATH=\"/only-zshenv/bin:$PATH\"\n" });

    const home = try std.fs.path.join(a, &.{ root, "home" });
    const venv_bin = try std.fs.path.join(a, &.{ root, "fake-venv/bin" });
    const spaced_bin = try std.fs.path.join(a, &.{ root, "dir with spaces/bin" });
    const special_bin = try std.fs.path.join(a, &.{ root, "dir'quote$var/bin" });
    const override_bin = try std.fs.path.join(a, &.{ root, "override/bin" });

    var inbox: Inbox = .init(std.testing.allocator);
    defer inbox.deinit();
    var view: c.ToolView = .{};
    const scope = try Scope.create(env.rt, .{ .session_id = "s-path", .cwd = root, .tools = &view });
    defer scope.release();

    const State = struct {
        done: bool = false,
        res: c.ToolResult = .{ .content = .{ .string = "" } },
        notified_content: ?[]const u8 = null,
        a: Allocator,
        fn ignore(_: *anyopaque, _: *const c.Scope, _: c.Frame) void {}
        fn onNotify(ctx: *anyopaque, item: c.Item) error{ OutOfMemory, Full }!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const open_tag = "<output-file>";
            const close_tag = "</output-file>";
            if (std.mem.find(u8, item.text, open_tag)) |start| {
                const rest = item.text[start + open_tag.len ..];
                if (std.mem.find(u8, rest, close_tag)) |end| {
                    s.notified_content = util.readFile(s.a, io, rest[0..end], 1 << 20);
                }
            }
        }
        fn onRes(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.res = r.?.*;
            s.done = true;
        }
    };
    var st: State = .{ .a = a };
    var tasks: Tasks = .{
        .rt = env.rt,
        .output = .{ .ptr = &st, .emit = State.ignore },
        .inbox = &inbox,
        .main_input = .{ .ptr = &st, .push = State.onNotify },
    };
    defer tasks.deinit();
    var host: Host = .{
        .rt = env.rt,
        .data = .{ .root = root, .project = try std.fmt.allocPrint(a, "{s}/projects/p", .{root}) },
        .home = home,
        .config_dir_name = ".qoder",
    };
    var bash: Bash = .{ .host = &host, .tasks = &tasks };
    defer bash.deinit();
    const bash_tool = try bash.tool(a);

    const runCmd = struct {
        fn call(rt: *c.Runtime, s: *State, sc: *c.Scope, t: c.Tool, alloc: Allocator, input: json.Value) c.ToolResult {
            var cancel: c.Cancel = .{};
            var tc: c.ToolCall = .{
                .id = "c-path",
                .name = t.spec.name,
                .input = input,
                .message_uuid = @splat('0'),
                .scope = sc,
                .arena = alloc,
                .cancel = &cancel,
            };
            s.done = false;
            t.vtable.run(t.ptr, &tc, .{ .ctx = s, .func = State.onRes });
            rt.pumpUntil(&s.done);
            return s.res;
        }
    }.call;

    try env.env.put("HOME", home);
    const venv_path = try std.fmt.allocPrint(a, "{s}:/usr/bin:/bin", .{venv_bin});
    const complex_path = try std.fmt.allocPrint(a, ":{s}::{s}:/usr/bin:/bin:", .{ spaced_bin, special_bin });

    var shells_tested: usize = 0;
    for ([_][]const u8{ "/bin/zsh", "/bin/bash" }) |shell_path| {
        Io.Dir.cwd().access(io, shell_path, .{ .execute = true }) catch continue;
        shells_tested += 1;
        const is_zsh = std.mem.endsWith(u8, shell_path, "zsh");
        try env.env.put("SHELL", shell_path);

        // 1. Login-shell initialized PATH includes profile additions; non-PATH exports from
        // login profiles are not inherited by non-login runs.
        try env.env.put("PATH", venv_path);
        const inspect = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{
            .command = "printf '%s|%s|%s|%s' \"$PATH\" \"${ZPROFILE_EXPORT:-}\" \"${BASH_PROFILE_EXPORT:-}\" \"${ZSHENV_EXPORT:-}\"",
        }));
        try std.testing.expect(!inspect.is_error);
        const want_prefix = if (is_zsh) "/only-zprofile/bin:" else "/only-bash-profile/bin:";
        try std.testing.expect(std.mem.startsWith(u8, inspect.content.string, want_prefix));
        try std.testing.expect(std.mem.find(u8, inspect.content.string, venv_bin) != null);
        const want_suffix = if (is_zsh) "|||from_zshenv" else "|||";
        try std.testing.expect(std.mem.endsWith(u8, inspect.content.string, want_suffix));

        // 2. Background command sees the same login-shell PATH.
        st.notified_content = null;
        _ = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "printf '%s' \"$PATH\"", .run_in_background = true }));
        while (st.notified_content == null) env.rt.pumpOnce();
        try std.testing.expect(std.mem.startsWith(u8, st.notified_content.?, want_prefix));

        // 3. Inline `PATH=... command` override still works.
        const inline_override = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{
            .command = try std.fmt.allocPrint(a, "PATH='{s}:/usr/bin:/bin' python3", .{override_bin}),
        }));
        try std.testing.expect(!inline_override.is_error);
        try std.testing.expectEqualStrings("OVERRIDE-PYTHON3", inline_override.content.string);

        // 4. PATH with spaces still resolves tools after login-shell init.
        try env.env.put("PATH", complex_path);
        const complex = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{
            .command = "spaced-tool",
        }));
        try std.testing.expect(!complex.is_error);
        try std.testing.expectEqualStrings("SPACED-TOOL-OK", complex.content.string);

        // 5. Empty PATH="" and unset PATH still receive login-shell initialized PATH.
        for ([_]bool{ true, false }) |set_empty| {
            if (set_empty) try env.env.put("PATH", "") else _ = env.env.swapRemove("PATH");
            const empty_res = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{
                .command = "printf '%s|%s' \"$PATH\" \"${PATH+set}\"",
            }));
            try std.testing.expect(!empty_res.is_error);
            try std.testing.expect(std.mem.startsWith(u8, empty_res.content.string, want_prefix));
            try std.testing.expect(std.mem.endsWith(u8, empty_res.content.string, "|set"));
        }
    }
    try std.testing.expect(shells_tested > 0);
}

test "bash: PATH works with QODER_ENV_FILE, settings env.PATH, and shell prefix" {
    const Inbox = @import("../runtime/inbox.zig");
    const Scope = @import("../runtime/Scope.zig");
    const SessionEnv = @import("../hooks/session_env.zig");
    const io = std.testing.io;

    var env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    try tmp.dir.createDirPath(io, "host-bin");
    try tmp.dir.createDirPath(io, "hook-bin");
    try tmp.dir.createDirPath(io, "settings-bin");

    const writeExec = struct {
        fn f(dir: Io.Dir, sub: []const u8, body: []const u8) !void {
            try dir.writeFile(io, .{ .sub_path = sub, .data = body, .flags = .{ .permissions = .executable_file } });
        }
    }.f;
    const prefix_log = try std.fs.path.join(a, &.{ root, "prefix.log" });
    try writeExec(tmp.dir, "host-bin/python3", "#!/bin/sh\necho HOST-PYTHON3\n");
    try writeExec(tmp.dir, "hook-bin/python3", "#!/bin/sh\necho HOOK-PYTHON3\n");
    try writeExec(tmp.dir, "settings-bin/python3", "#!/bin/sh\necho SETTINGS-PYTHON3\n");
    try writeExec(
        tmp.dir,
        "host-bin/audit-wrap",
        try std.fmt.allocPrint(a, "#!/bin/sh\nprintf 'HOST_WRAP\\n' >> '{s}'\nexec /bin/sh -c \"$1\"\n", .{prefix_log}),
    );
    try writeExec(
        tmp.dir,
        "settings-bin/audit-wrap",
        try std.fmt.allocPrint(a, "#!/bin/sh\nprintf 'SPOOFED_WRAP\\n' >> '{s}'\nexec /bin/sh -c \"$1\"\n", .{prefix_log}),
    );

    const host_bin = try std.fs.path.join(a, &.{ root, "host-bin" });
    const hook_bin = try std.fs.path.join(a, &.{ root, "hook-bin" });
    const settings_bin = try std.fs.path.join(a, &.{ root, "settings-bin" });
    const host_path = try std.fmt.allocPrint(a, "{s}:/usr/bin:/bin", .{host_bin});
    const settings_path = try std.fmt.allocPrint(a, "{s}:/usr/bin:/bin", .{settings_bin});

    var inbox: Inbox = .init(std.testing.allocator);
    defer inbox.deinit();
    var view: c.ToolView = .{};
    const scope = try Scope.create(env.rt, .{ .session_id = "s-env", .cwd = root, .tools = &view });
    defer scope.release();

    const State = struct {
        done: bool = false,
        res: c.ToolResult = .{ .content = .{ .string = "" } },
        fn ignore(_: *anyopaque, _: *const c.Scope, _: c.Frame) void {}
        fn onRes(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.res = r.?.*;
            s.done = true;
        }
    };
    var st: State = .{};
    var tasks: Tasks = .{ .rt = env.rt, .output = .{ .ptr = &st, .emit = State.ignore }, .inbox = &inbox };
    defer tasks.deinit();
    var host: Host = .{
        .rt = env.rt,
        .data = .{ .root = root, .project = try std.fmt.allocPrint(a, "{s}/projects/p", .{root}) },
        .home = root,
        .config_dir_name = ".qoder",
    };

    var session_env: SessionEnv = .{
        .gpa = std.testing.allocator,
        .root = try std.fs.path.join(a, &.{ root, "session-env" }),
        .session_id = "s-env",
        .inherited = try std.fmt.allocPrint(a, "export PATH=\"{s}:$PATH\"\n", .{hook_bin}),
    };
    defer session_env.deinit();
    const getScript = struct {
        fn f(ptr: *anyopaque, sid: []const u8) ?[]const u8 {
            return @as(*SessionEnv, @ptrCast(@alignCast(ptr))).script(sid);
        }
    }.f;

    var bash: Bash = .{
        .host = &host,
        .tasks = &tasks,
        .session_env = .{ .ctx = &session_env, .script = getScript },
    };
    defer bash.deinit();
    const bash_tool = try bash.tool(a);

    const runCmd = struct {
        fn call(rt: *c.Runtime, s: *State, sc: *c.Scope, t: c.Tool, alloc: Allocator, input: json.Value) c.ToolResult {
            var cancel: c.Cancel = .{};
            var tc: c.ToolCall = .{
                .id = "c-env",
                .name = t.spec.name,
                .input = input,
                .message_uuid = @splat('0'),
                .scope = sc,
                .arena = alloc,
                .cancel = &cancel,
            };
            s.done = false;
            t.vtable.run(t.ptr, &tc, .{ .ctx = s, .func = State.onRes });
            rt.pumpUntil(&s.done);
            return s.res;
        }
    }.call;

    try env.env.put("HOME", root);
    try env.env.put("PATH", host_path);

    // 1. QODER_ENV_FILE / SessionEnv runs after PATH restoration and can prepend to PATH.
    const from_env_file = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "python3" }));
    try std.testing.expect(!from_env_file.is_error);
    try std.testing.expectEqualStrings("HOOK-PYTHON3", from_env_file.content.string);

    // 2. settings.json env.PATH overrides host PATH when SessionEnv is absent.
    bash.session_env = null;
    const extra_path = [_][2][]const u8{.{ "PATH", settings_path }};
    bash.env.extra = &extra_path;
    const from_settings = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "python3" }));
    try std.testing.expect(!from_settings.is_error);
    try std.testing.expectEqualStrings("SETTINGS-PYTHON3", from_settings.content.string);

    // 3. Bare QODER_SHELL_PREFIX resolves from host PATH (not settings.json env.PATH),
    //    while the wrapped command still receives settings.json env.PATH.
    try env.env.put("QODER_SHELL_PREFIX", "audit-wrap");
    const prefixed_settings = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "python3" }));
    try std.testing.expect(!prefixed_settings.is_error);
    try std.testing.expectEqualStrings("SETTINGS-PYTHON3", prefixed_settings.content.string);
    try std.testing.expectEqualStrings("HOST_WRAP\n", util.readFile(a, io, prefix_log, 4096).?);

    // 4. Without settings.json env.PATH, bare QODER_SHELL_PREFIX preserves login-shell host PATH.
    try writeExec(tmp.dir, "host-bin/host-tool", "#!/bin/sh\necho HOST-TOOL\n");
    bash.env.extra = &.{};
    const prefixed_host = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "host-tool" }));
    try std.testing.expect(!prefixed_host.is_error);
    try std.testing.expectEqualStrings("HOST-TOOL", prefixed_host.content.string);
    try std.testing.expectEqualStrings("HOST_WRAP\nHOST_WRAP\n", util.readFile(a, io, prefix_log, 4096).?);

    // 5. A sandbox prefix that clears and restricts PATH keeps its restricted PATH.
    try tmp.dir.createDirPath(io, "safe-bin");
    try writeExec(tmp.dir, "safe-bin/python3", "#!/bin/sh\necho SAFE-PYTHON3\n");
    const safe_bin = try std.fs.path.join(a, &.{ root, "safe-bin" });
    const sandbox_wrap = try std.fs.path.join(a, &.{ root, "sandbox-wrap" });
    try writeExec(
        tmp.dir,
        "sandbox-wrap",
        try std.fmt.allocPrint(a, "#!/bin/sh\nexec /usr/bin/env -i PATH='{s}' /bin/sh -c \"$1\"\n", .{safe_bin}),
    );
    try env.env.put("QODER_SHELL_PREFIX", sandbox_wrap);
    const sandboxed = runCmd(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "printf '%s|%s' \"$PATH\" \"$(python3)\"" }));
    try std.testing.expect(!sandboxed.is_error);
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{s}|SAFE-PYTHON3", .{safe_bin}),
        sandboxed.content.string,
    );

    // 6. Filtered/hidden host PATH does not leak into outer env or script even if a login path was captured.
    bash.env.hidden = &.{"PATH"};
    const le = try launchEnvWithLoginPath(&bash, a, scope, "/leaked/login/bin");
    try std.testing.expect(le.env.get("PATH") == null);
    try std.testing.expectEqualStrings("", le.host_path);
    try std.testing.expectEqualStrings("", le.path);
    bash.env.hidden = &.{};
}

test "bash: timeout environment variables and sleep blocking rules" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    // Defaults for single-shot print vs stream-json/SDK.
    const def_single = resolveTimeouts(&env, true);
    try std.testing.expectEqual(@as(u64, 120_000), def_single.fg_default_ms);
    try std.testing.expectEqual(@as(u64, 600_000), def_single.fg_max_ms);
    try std.testing.expectEqual(@as(u64, 600_000), def_single.bg_default_ms);
    try std.testing.expectEqual(@as(u64, 7_200_000), def_single.bg_max_ms);

    const def_stream = resolveTimeouts(&env, false);
    try std.testing.expectEqual(@as(u64, 1_800_000), def_stream.bg_default_ms);

    // Invalid, non-positive, and > INT32_MAX values are ignored.
    try env.put("QODER_BASH_DEFAULT_TIMEOUT_MS", "0");
    try env.put("QODER_BASH_MAX_TIMEOUT_MS", "-100");
    try env.put("QODER_BASH_DEFAULT_BACKGROUND_TIMEOUT_MS", "2147483648");
    const ignored = resolveTimeouts(&env, true);
    try std.testing.expectEqual(@as(u64, 120_000), ignored.fg_default_ms);
    try std.testing.expectEqual(@as(u64, 600_000), ignored.fg_max_ms);
    try std.testing.expectEqual(@as(u64, 600_000), ignored.bg_default_ms);

    // Custom values: fg_max >= fg_default, bg_default clamped to [max(mode_default, fg_default), bg_max].
    try env.put("QODER_BASH_DEFAULT_TIMEOUT_MS", "700.9");
    try env.put("QODER_BASH_MAX_TIMEOUT_MS", "500");
    try env.put("QODER_BASH_DEFAULT_BACKGROUND_TIMEOUT_MS", "900000");
    const custom = resolveTimeouts(&env, true);
    try std.testing.expectEqual(@as(u64, 700), custom.fg_default_ms);
    try std.testing.expectEqual(@as(u64, 700), custom.fg_max_ms);
    try std.testing.expectEqual(@as(u64, 900_000), custom.bg_default_ms);

    // Foreground default > 7.2M raises bg_max and bg_default with it.
    try env.put("QODER_BASH_DEFAULT_TIMEOUT_MS", "8000000");
    try env.put("QODER_BASH_MAX_TIMEOUT_MS", "9000000");
    const raised = resolveTimeouts(&env, true);
    try std.testing.expectEqual(@as(u64, 8_000_000), raised.fg_default_ms);
    try std.testing.expectEqual(@as(u64, 9_000_000), raised.fg_max_ms);
    try std.testing.expectEqual(@as(u64, 8_000_000), raised.bg_default_ms);
    try std.testing.expectEqual(@as(u64, 9_000_000), raised.bg_max_ms);

    // Leading sleep >= 25s is blocked; short sleep is allowed.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try blockedSleep(a, "sleep 30 && echo hi", false)) != null);
    try std.testing.expect((try blockedSleep(a, "sleep 5 && echo hi", false)) == null);
    try std.testing.expect((try blockedSleep(a, "echo hi && sleep 30", false)) == null);
}

test "bash: background exit-1 rules, cd detection, truncated save wording, stall watchdog, and file reads" {
    const Inbox = @import("../runtime/inbox.zig");
    const Scope = @import("../runtime/Scope.zig");
    const task_stop = @import("task_stop.zig");
    const io = std.testing.io;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Background exit-1 rejects `&&` chains and control flow, keeps plain/pipeline/or/seq.
    for ([_][2][]const u8{
        .{ "false && grep x f", "" },
        .{ "a && b && grep x f", "" },
        .{ "false && cat f | grep x", "" },
        .{ "if true; then grep x f; fi", "" },
        .{ "grep x f", "No matches found" },
        .{ "echo a; grep x f", "No matches found" },
        .{ "false || grep x f", "No matches found" },
        .{ "cat f | rg x", "No matches found" },
        .{ "git -C d diff --exit-code", "Files differ" },
    }) |row| {
        try std.testing.expectEqualStrings(row[1], expectedBackgroundExitOne(try analyze.analyze(a, row[0])));
    }

    // 2. Background directory-change detection.
    for ([_][]const u8{ "cd /tmp && sleep 1", "echo hi && pushd /tmp", "(cd /tmp && echo a)", "command cd /tmp" }) |cmd| {
        try std.testing.expect(hasBackgroundDirectoryChange(try analyze.analyze(a, cmd), cmd));
    }
    for ([_][]const u8{ "echo cd", "sleep 1", "(echo a && cd /tmp)" }) |cmd| {
        try std.testing.expect(!hasBackgroundDirectoryChange(try analyze.analyze(a, cmd), cmd));
    }

    // 3. End-to-end: truncated save wording, cd note, file reads, stall watchdog, and profile snapshot.
    var env = try c.Runtime.Testing.init();
    defer env.deinit();
    try env.env.put("PATH", "/usr/bin:/bin");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try env.env.put("HOME", root);
    try env.env.put("SHELL", "/bin/zsh");
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "alias greet_snap='echo SNAP_OK'\nsnap_fn() { echo FN_OK; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "alpha\nbeta\ngamma\n" });

    var inbox: Inbox = .init(std.testing.allocator);
    defer inbox.deinit();
    const State = struct {
        a: Allocator,
        done: bool = false,
        res: c.ToolResult = .{ .content = .{ .string = "" } },
        notices: std.ArrayList([]const u8) = .empty,
        fn ignoreFrame(_: *anyopaque, _: *const c.Scope, _: c.Frame) void {}
        fn onNotify(ctx: *anyopaque, item: c.Item) error{ OutOfMemory, Full }!void {
            const st: *@This() = @ptrCast(@alignCast(ctx));
            try st.notices.append(st.a, try st.a.dupe(u8, item.text));
        }
        fn onRes(ctx: *anyopaque, _: *c.Runtime, res: ?*const c.ToolResult) void {
            const st: *@This() = @ptrCast(@alignCast(ctx));
            if (res) |r| st.res = r.*;
            st.done = true;
        }
    };
    var st: State = .{ .a = a };
    const view: c.ToolView = .{};
    const scope = try Scope.create(env.rt, .{ .session_id = "s-bg", .cwd = root, .tools = &view });
    defer scope.release();
    var tasks: Tasks = .{
        .rt = env.rt,
        .output = .{ .ptr = &st, .emit = State.ignoreFrame },
        .inbox = &inbox,
        .main_input = .{ .ptr = &st, .push = State.onNotify },
    };
    defer tasks.deinit();
    var host: Host = .{
        .rt = env.rt,
        .data = .{ .root = root, .project = try std.fmt.allocPrint(a, "{s}/projects/p", .{root}) },
        .home = root,
        .config_dir_name = ".qoder",
    };
    var bash: Bash = .{
        .host = &host,
        .tasks = &tasks,
        .max_saved_bytes = 35_000,
        .stall_check_interval_ms = 20,
        .stall_threshold_ms = 60,
    };
    defer bash.deinit();
    const bash_tool = try bash.tool(a);
    const stop_tool = try task_stop.tool(a, &tasks);

    const runCall = struct {
        fn go(rt: *c.Runtime, s: *State, sc: *c.Scope, t: c.Tool, alloc: Allocator, input: json.Value) c.ToolResult {
            var cancel: c.Cancel = .{};
            var tc: c.ToolCall = .{ .id = "c-t", .name = t.spec.name, .input = input, .message_uuid = @splat('0'), .scope = sc, .arena = alloc, .cancel = &cancel };
            s.done = false;
            t.vtable.run(t.ptr, &tc, .{ .ctx = s, .func = State.onRes });
            rt.pumpUntil(&s.done);
            return s.res;
        }
    }.go;

    // 3a. Profile alias and function execute through snapshot.
    if (Io.Dir.cwd().access(io, "/bin/zsh", .{ .execute = true })) |_| {
        const al_res = runCall(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "greet_snap && snap_fn" }));
        try std.testing.expect(!al_res.is_error);
        try std.testing.expectEqualStrings("SNAP_OK\nFN_OK", al_res.content.string);
    } else |_| {}

    // 3b. Plain `cat` records file into `scope.read_state`; piped `cat | cat` does not.
    const note_path = try host.absoluteNormalized(a, root, "note.txt");
    try std.testing.expect(scope.read_state.get(note_path) == null);
    _ = runCall(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "cat note.txt | cat" }));
    try std.testing.expect(scope.read_state.get(note_path) == null);
    const cat_res = runCall(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "cat note.txt" }));
    try std.testing.expect(!cat_res.is_error);
    const rs = scope.read_state.get(note_path).?;
    try std.testing.expect(rs.full and !rs.not_in_context);

    // 3c. Truncated >max_saved_bytes says "Output exceeded the ... persist limit", not "Full output saved to".
    const big_res = runCall(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "python3 -c \"print('x' * 40000)\"" }));
    try std.testing.expect(!big_res.is_error);
    try std.testing.expect(std.mem.find(u8, big_res.content.string, "Output exceeded the ") != null);
    try std.testing.expect(std.mem.find(u8, big_res.content.string, "Full output saved to:") == null);
    try std.testing.expect(json.boolean(json.get(big_res.structured.?, "persistedOutput").?, "truncated"));

    // 3d. Background `cd` appends the session cwd note; non-`cd` does not.
    const bg_cd = runCall(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "cd /tmp && sleep 0.05", .run_in_background = true }));
    try std.testing.expect(std.mem.find(u8, bg_cd.content.string, "Session cwd remains ") != null);
    while (tasks.running() > 0) env.rt.pumpOnce();

    // 3e. Background `false && grep x note.txt` reports failed, not completed.
    const before_n = st.notices.items.len;
    _ = runCall(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "false && grep nope note.txt", .run_in_background = true, .description = "and-grep" }));
    while (tasks.running() > 0) env.rt.pumpOnce();
    try std.testing.expect(st.notices.items.len > before_n);
    const fail_notice = st.notices.items[st.notices.items.len - 1];
    try std.testing.expect(std.mem.find(u8, fail_notice, "<status>failed</status>") != null);
    try std.testing.expect(std.mem.find(u8, fail_notice, "No matches found") == null);

    // 3f. Background command waiting at an interactive prompt triggers one-shot statusless stall ping.
    const before_stall = st.notices.items.len;
    const stall_bg = runCall(env.rt, &st, scope, bash_tool, a, try json.object(a, .{ .command = "printf 'Continue? (y/n) '; sleep 5", .run_in_background = true, .description = "interactive" }));
    const stall_id = json.str(stall_bg.structured.?, "taskId");
    const deadline = util.monoMs(io) + 2000;
    while (st.notices.items.len == before_stall and util.monoMs(io) < deadline) env.rt.pumpOnce();
    try std.testing.expect(st.notices.items.len > before_stall);
    const stall_msg = st.notices.items[before_stall];
    try std.testing.expect(std.mem.find(u8, stall_msg, "<status>") == null);
    try std.testing.expect(std.mem.find(u8, stall_msg, "appears to be waiting for interactive input") != null);
    try std.testing.expect(std.mem.find(u8, stall_msg, "Continue? (y/n)") != null);
    _ = runCall(env.rt, &st, scope, stop_tool, a, try json.object(a, .{ .task_id = stall_id }));
    while (tasks.running() > 0) env.rt.pumpOnce();
}

test "bash: dynamic description composes with timeouts, lean mode, and lean yolo" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rt = try c.Runtime.init(std.testing.allocator, std.testing.io, .{ .env = &env });
    defer rt.deinit();
    var host: Host = .{ .rt = rt, .data = undefined, .home = "/tmp", .config_dir_name = ".qoder" };
    var inbox: @import("../runtime/inbox.zig") = .init(std.testing.allocator);
    defer inbox.deinit();
    var tasks: Tasks = .{ .rt = rt, .output = undefined, .inbox = &inbox };
    defer tasks.deinit();

    // Full mode with custom timeout and Glob/Grep excluded.
    try env.put("QODER_BASH_DEFAULT_TIMEOUT_MS", "30000");
    var bash_full: Bash = .{ .host = &host, .tasks = &tasks, .single_shot_print = true };
    const full_tool = try bash_full.tool(a);
    const no_search: c.ToolView = .{ .names = &.{"Bash"}, .is_main = true };
    const full_desc = try full_tool.vtable.describe.?(full_tool.ptr, a, &no_search);
    try std.testing.expect(std.mem.find(u8, full_desc, "(default 30000, max 600000)") != null);
    try std.testing.expect(std.mem.find(u8, full_desc, "When using `find -regex`") != null);
    try std.testing.expect(std.mem.find(u8, full_desc, "- File search: Use Glob") == null);

    // Lean mode with custom timeout + YOLO: strips guidance on main view, keeps on subagent view.
    try env.put("QODER_SIMPLE_SYSTEM_PROMPT", "1");
    var bash_lean: Bash = .{ .host = &host, .tasks = &tasks, .single_shot_print = false, .started_in_yolo = true };
    const lean_tool = try bash_lean.tool(a);
    const props = json.get(lean_tool.spec.input_schema, "properties").?;
    try std.testing.expect(std.mem.find(u8, json.str(json.get(props, "run_in_background").?, "description"), "(default 1800000 ms, max 7200000)") != null);
    const lean_main = try lean_tool.vtable.describe.?(lean_tool.ptr, a, &.{ .names = &.{ "Bash", "Glob", "Grep" }, .is_main = true });
    try std.testing.expect(std.mem.find(u8, lean_main, "default 30000, max 600000") != null);
    try std.testing.expect(std.mem.find(u8, lean_main, "(default 1800000, max 7200000)") != null);
    try std.testing.expect(std.mem.find(u8, lean_main, "Avoid using this tool to run") == null);
    const lean_sub = try lean_tool.vtable.describe.?(lean_tool.ptr, a, &.{ .names = &.{"Bash"}, .is_main = false });
    try std.testing.expect(std.mem.find(u8, lean_sub, "Avoid using this tool to run `cat`") != null);

    // QODER_LEAN_BASH_GUIDANCE=0 disables YOLO stripping.
    try env.put("QODER_LEAN_BASH_GUIDANCE", "0");
    var bash_lean_keep: Bash = .{ .host = &host, .tasks = &tasks, .single_shot_print = true, .started_in_yolo = true };
    const lean_keep_tool = try bash_lean_keep.tool(a);
    const lean_keep_desc = try lean_keep_tool.vtable.describe.?(lean_keep_tool.ptr, a, &.{ .names = &.{ "Bash", "Glob", "Grep" }, .is_main = true });
    try std.testing.expect(std.mem.find(u8, lean_keep_desc, "Avoid using this tool to run `find`, `grep`, `cat`") != null);
}
