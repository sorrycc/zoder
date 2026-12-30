//! What the built-in tools share: configuration, and helpers to run blocking
//! work on a worker and to shape results.

const Host = @This();

const std = @import("std");
const builtin = @import("builtin");
const json = @import("../base/json.zig");
const nfc = @import("../base/unicode_nfc.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Engine = @import("../permission/Engine.zig");
const paths = @import("../permission/paths.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const Allocator = std.mem.Allocator;

rt: *c.Runtime,
engine: ?*Engine = null,
data: DataPaths,
home: []const u8,
/// Usually `.qoder`.
config_dir_name: []const u8,
/// Held while a file is compared and replaced, so that two agents cannot
/// overwrite each other's change.
write_lock: std.Io.Mutex = .init,
/// Overall timeout for a Read tool call (default 60 s, matching QC).
read_timeout_ms: u64 = 60_000,
/// Read workers still blocked in kernel I/O after their timeout fired.
abandoned_reads: std.atomic.Value(usize) = .init(0),
/// Tells skills which files the agent touched.
touched: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, path: []const u8) void } = null,
/// Tells on-demand instructions which file a successful Read accessed.
read_ok: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, scope: *c.Scope, path: []const u8) void } = null,
/// Fires `FileChanged` hooks after `Write`, `Edit`, or `NotebookEdit` updates a file.
file_changed: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, scope: *c.Scope, path: []const u8, event: []const u8) void } = null,

const definitions_text = @embedFile("definitions.json");

pub const lean_prompt_env = "QODER_SIMPLE_SYSTEM_PROMPT";
pub const lean_bash_guidance_env = "QODER_LEAN_BASH_GUIDANCE";

/// Parses boolean environment flags like QC's `gateParseUtils.parseBoolean`:
/// trimmed case-insensitive `1`/`true` -> true, `0`/`false` -> false, else null.
pub fn parseBoolEnv(env: *const std.process.Environ.Map, key: []const u8) ?bool {
    const raw = util.trimSpace(util.getenv(env, key));
    if (raw.len == 0) return null;
    if (std.mem.eql(u8, raw, "1") or std.ascii.eqlIgnoreCase(raw, "true")) return true;
    if (std.mem.eql(u8, raw, "0") or std.ascii.eqlIgnoreCase(raw, "false")) return false;
    return null;
}

/// Whether `QODER_SIMPLE_SYSTEM_PROMPT` selects lean tool descriptions.
pub fn isLeanPrompt(env: *const std.process.Environ.Map) bool {
    return parseBoolEnv(env, lean_prompt_env) orelse false;
}

/// Whether Lean YOLO Bash guidance stripping is enabled (`QODER_LEAN_BASH_GUIDANCE`, default true).
pub fn isLeanBashGuidanceEnabled(env: *const std.process.Environ.Map) bool {
    return parseBoolEnv(env, lean_bash_guidance_env) orelse true;
}

pub const DynamicSlot = struct {
    tools: []const []const u8,
    anchor: []const u8,
    variants: []const usize,
    phrases: []const []const u8,
};

pub const DynamicDesc = struct {
    empty: ?[]const u8 = null,
    yolo_strip: ?[]const u8 = null,
    slots: []const DynamicSlot = &.{},
};

pub const SpecEntry = struct {
    spec: @FieldType(c.Tool, "spec"),
    dynamic: DynamicDesc = .{},
};

/// The name, description and schema that QC sends for `name`.
pub fn spec(arena: Allocator, comptime name: []const u8) Allocator.Error!@FieldType(c.Tool, "spec") {
    return (try entryByName(arena, name)).spec;
}

/// Loads `lean_name` when `lean` is true, or `name` otherwise, always naming the
/// resulting `ToolSpec` as `name`.
pub fn specForBundle(arena: Allocator, comptime name: []const u8, comptime lean_name: []const u8, lean: bool) Allocator.Error!@FieldType(c.Tool, "spec") {
    var s = if (lean) try spec(arena, lean_name) else try spec(arena, name);
    s.name = name;
    return s;
}

/// Loads the `ToolSpec` and any `dynamic` description metadata for `name`.
pub fn entryByName(arena: Allocator, name: []const u8) Allocator.Error!SpecEntry {
    const list = json.parseBorrowedOrNull(arena, definitions_text) orelse return error.OutOfMemory; // the file is valid
    for (json.items(list)) |t| if (std.mem.eql(u8, json.str(t, "name"), name)) {
        return .{
            .spec = .{
                .name = json.str(t, "name"),
                .description = json.str(t, "description"),
                .input_schema = json.get(t, "input_schema").?,
            },
            .dynamic = try parseDynamic(arena, json.get(t, "dynamic")),
        };
    };
    unreachable; // checked by a test
}

fn parseDynamic(arena: Allocator, maybe: ?json.Value) Allocator.Error!DynamicDesc {
    const v = maybe orelse return .{};
    if (v != .object) return .{};
    const raw_slots = json.arr(v, "slots");
    const slots = try arena.alloc(DynamicSlot, raw_slots.len);
    for (slots, raw_slots) |*slot, sv| {
        const raw_tools = json.arr(sv, "tools");
        const tools = try arena.alloc([]const u8, raw_tools.len);
        for (tools, raw_tools) |*dst, item| dst.* = item.string;

        const raw_variants = json.arr(sv, "variants");
        const variants = try arena.alloc(usize, raw_variants.len);
        for (variants, raw_variants) |*dst, item| dst.* = @intCast(item.integer);

        const raw_phrases = json.arr(sv, "phrases");
        const phrases = try arena.alloc([]const u8, raw_phrases.len);
        for (phrases, raw_phrases) |*dst, item| dst.* = item.string;

        slot.* = .{
            .tools = tools,
            .anchor = json.str(sv, "anchor"),
            .variants = variants,
            .phrases = phrases,
        };
    }
    return .{
        .empty = if (json.get(v, "empty")) |e| (if (e == .string) e.string else null) else null,
        .yolo_strip = if (json.get(v, "yolo_strip")) |y| (if (y == .string) y.string else null) else null,
        .slots = slots,
    };
}

/// Applies `dyn` to `base` for the declared tools in `view`. Returns `base`
/// directly (no copy) when every slot matches its default anchor.
pub fn renderDynamic(arena: Allocator, base: []const u8, dyn: DynamicDesc, view: *const c.ToolView, strip_yolo: bool) Allocator.Error![]const u8 {
    var out = base;
    if (strip_yolo) {
        if (dyn.yolo_strip) |line| {
            out = try replaceOnce(arena, out, line, "");
        }
    }
    for (dyn.slots) |slot| {
        var mask: usize = 0;
        for (slot.tools, 0..) |tool_name, i| {
            if (view.contains(tool_name)) mask |= @as(usize, 1) << @intCast(i);
        }
        const phrase = slot.phrases[slot.variants[mask]];
        if (!std.mem.eql(u8, phrase, slot.anchor)) {
            if (strip_yolo) if (dyn.yolo_strip) |line| if (std.mem.find(u8, line, slot.anchor) != null) continue;
            out = try replaceOnce(arena, out, slot.anchor, phrase);
        }
    }
    return out;
}

/// Renders the dynamic description of entry `name` in `definitions.json` for `view`.
pub fn renderNamed(arena: Allocator, name: []const u8, view: *const c.ToolView, strip_yolo: bool) Allocator.Error![]const u8 {
    const e = try entryByName(arena, name);
    return renderDynamic(arena, e.spec.description, e.dynamic, view, strip_yolo);
}

fn replaceOnce(arena: Allocator, text: []const u8, target: []const u8, replacement: []const u8) Allocator.Error![]const u8 {
    if (target.len == 0) return text;
    const pos = std.mem.find(u8, text, target) orelse return text;
    return std.mem.concat(arena, u8, &.{ text[0..pos], replacement, text[pos + target.len ..] });
}

/// `~` and relative paths become absolute. "" stays "".
pub fn absolute(h: *const Host, a: Allocator, cwd: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (path.len == 0) return path;
    if (path[0] == '~' and (path.len == 1 or path[1] == '/')) return std.fs.path.resolve(a, &.{ h.home, std.mem.trimStart(u8, path[1..], "/") });
    return std.fs.path.resolve(a, &.{ cwd, path });
}

/// Like `absolute`, and normalizes to Unicode NFC on macOS (matching QC
/// `expandPath` for Read, Edit, Glob and Grep while keeping Linux paths
/// byte-exact so NFD files on normalization-sensitive file systems still open).
pub fn absoluteNormalized(h: *const Host, a: Allocator, cwd: []const u8, path: []const u8) Allocator.Error![]const u8 {
    const full = try h.absolute(a, cwd, path);
    return if (builtin.os.tag.isDarwin()) nfc.normalize(a, full) else full;
}

/// Writes the absolute form of `key` back into the input, so that permission
/// checks and the tool see the same file.
pub fn pinPath(h: *const Host, call: *c.ToolCall, key: []const u8) void {
    const path = json.str(call.input, key);
    const full = h.absolute(call.arena, call.scope.cwd, path) catch return;
    json.put(call.arena, &call.input, key, .{ .string = full }) catch {};
}

/// Like `pinPath`, normalizing to NFC on macOS.
pub fn pinPathNormalized(h: *const Host, call: *c.ToolCall, key: []const u8) void {
    const path = json.str(call.input, key);
    const full = h.absoluteNormalized(call.arena, call.scope.cwd, path) catch return;
    json.put(call.arena, &call.input, key, .{ .string = full }) catch {};
}

/// Relative to the workspace, with `..` for files outside.
pub fn relative(a: Allocator, scope: *const c.Scope, path: []const u8) Allocator.Error![]const u8 {
    return relativeTo(a, scope.workspace.root, path);
}

/// Relative to `workspace_root`, with `..` for files outside.
pub fn relativeTo(a: Allocator, workspace_root: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (builtin.os.tag.isDarwin()) {
        if (paths.below(workspace_root, path)) |rel| {
            return if (rel.len == 0) "." else rel;
        }
        const norm_root = try nfc.normalize(a, workspace_root);
        const norm_path = try nfc.normalize(a, path);
        const out = std.fs.path.relative(a, "/", null, norm_root, norm_path) catch return path;
        return if (out.len == 0) "." else out;
    }
    const out = std.fs.path.relative(a, "/", null, workspace_root, path) catch return path;
    return if (out.len == 0) "." else out;
}

/// Runs `work(state)` on a worker, then `after(state, result)` on the main
/// thread, then reports the result. `work` allocates in `call.arena`.
pub fn background(
    call: *c.ToolCall,
    cont: c.ToolCont,
    state: anytype,
    comptime work: fn (*@TypeOf(state), Allocator) Allocator.Error!?c.ToolResult,
    comptime after: ?fn (*@TypeOf(state), *c.ToolResult) void,
) void {
    const Job = struct {
        state: @TypeOf(state),
        call: *c.ToolCall,
        cont: c.ToolCont,
        result: ?c.ToolResult = null,

        fn run(_: Allocator, j: *@This()) c.Runtime.Result {
            j.result = work(&j.state, j.call.arena) catch failure(j.call.arena, "Out of memory", false);
            return .{};
        }
        fn finished(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const j: *@This() = @ptrCast(@alignCast(ctx.?));
            if (after) |f| if (j.result) |*r| if (!r.is_error) f(&j.state, r);
            j.cont.func(j.cont.ctx, rt, if (j.result) |*r| r else null);
        }
    };
    const j = call.arena.create(Job) catch @panic("out of memory"); // a lost result would hang the batch
    j.* = .{ .state = state, .call = call, .cont = cont };
    call.scope.rt.spawn(.{ .ctx = j, .func = Job.finished }, Job.run, j) catch @panic("out of memory");
}

/// A failed call. `hard` marks problems the model cannot solve by trying
/// something else.
pub fn failure(a: Allocator, message: []const u8, hard: bool) c.ToolResult {
    return .{
        .content = .{ .string = std.fmt.allocPrint(a, "Error: {s}", .{message}) catch message },
        .is_error = true,
        .hard_failure = hard,
        .structured = json.object(a, .{ .isHardFailure = hard }) catch null,
    };
}

pub fn failed(a: Allocator, hard: bool, comptime fmt: []const u8, args: anytype) Allocator.Error!c.ToolResult {
    return failure(a, try std.fmt.allocPrint(a, fmt, args), hard);
}

test "tools: every definition is complete" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{
        "Agent",         "Agent lean",     "Agent lean without sessions", "Agent without sessions",
        "Bash",          "Bash lean",      "CreateGoal",                  "CronCreate",
        "CronDelete",    "CronList",       "Edit",                        "Edit lean",
        "EnterPlanMode", "EnterWorktree",  "ExitPlanMode",                "ExitWorktree",
        "GetGoal",       "Glob",           "Glob lean",                   "Grep",
        "Grep lean",     "Monitor",        "Monitor stream",              "NotebookEdit",
        "Read",          "Read lean",      "ScheduleWakeup",              "SendMessage",
        "Skill",         "TaskCreate",     "TaskGet",                     "TaskList",
        "TaskStop",      "TaskUpdate",     "UpdateGoal",                  "WebFetch",
        "WebFetch lean", "Write",          "Write lean",
    }) |name| {
        const e = try entryByName(a, name);
        const s = e.spec;
        try std.testing.expect(s.description.len > 50 and json.get(s.input_schema, "properties") != null);
        // These features do not exist here.
        for ([_][]const u8{ "agent-team", "**ws source**", "AskUserQuestion" }) |word| try std.testing.expect(std.mem.find(u8, s.description, word) == null);
        if (std.mem.eql(u8, name, "TaskStop")) {
            const task_id_desc = json.str(json.get(json.get(s.input_schema, "properties").?, "task_id").?, "description");
            try std.testing.expect(std.ascii.findIgnoreCase(task_id_desc, "teammate") == null);
        }
        // Verify dynamic metadata invariants so renderDynamic cannot go out of bounds.
        if (e.dynamic.yolo_strip) |line| {
            try std.testing.expect(std.mem.startsWith(u8, line, "- ") and std.mem.endsWith(u8, line, "\n"));
            try std.testing.expect(std.mem.find(u8, s.description, line) != null);
        }
        for (e.dynamic.slots) |slot| {
            try std.testing.expect(slot.tools.len > 0 and slot.tools.len <= 8);
            try std.testing.expectEqual(@as(usize, 1) << @intCast(slot.tools.len), slot.variants.len);
            try std.testing.expect(std.mem.find(u8, s.description, slot.anchor) != null);
            for (slot.variants) |idx| try std.testing.expect(idx < slot.phrases.len);
        }
    }
    const cron_props = json.get((try spec(a, "CronCreate")).input_schema, "properties").?;
    try std.testing.expect(json.get(cron_props, "durable") == null);
    try std.testing.expect(json.get(cron_props, "maxCredits") == null);
    const wakeup_props = json.get((try spec(a, "ScheduleWakeup")).input_schema, "properties").?;
    try std.testing.expect(json.get(wakeup_props, "maxCredits") == null);
    // Skill omits plugin skills and directory-scoped skills, neither of which exist here.
    const skill_spec = try spec(a, "Skill");
    try std.testing.expect(std.mem.find(u8, skill_spec.description, "plugin:skill") == null);
    try std.testing.expect(std.mem.find(u8, skill_spec.description, "apps/web:deploy") == null);
    try std.testing.expect(std.mem.find(u8, skill_spec.description, "- `skill`: exact name from the listing, no leading slash.\n") != null);
}

test "Host: parseBoolEnv and lean env helpers match QC" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    try std.testing.expect(!isLeanPrompt(&env));
    try std.testing.expect(isLeanBashGuidanceEnabled(&env));

    for ([_][]const u8{ "1", "true", "TRUE", " True " }) |v| {
        try env.put(lean_prompt_env, v);
        try std.testing.expect(isLeanPrompt(&env));
    }
    for ([_][]const u8{ "0", "false", "FALSE", " False ", "", "yes" }) |v| {
        try env.put(lean_prompt_env, v);
        try std.testing.expect(!isLeanPrompt(&env));
    }

    try env.put(lean_bash_guidance_env, "false");
    try std.testing.expect(!isLeanBashGuidanceEnabled(&env));
    try env.put(lean_bash_guidance_env, "0");
    try std.testing.expect(!isLeanBashGuidanceEnabled(&env));
    try env.put(lean_bash_guidance_env, "1");
    try std.testing.expect(isLeanBashGuidanceEnabled(&env));
}

test "Host: dynamic tool descriptions adapt to declared tools" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Default tool view preserves every description byte-for-byte without copying.
    const full_view: c.ToolView = .{ .names = &.{ "Agent", "Bash", "EnterPlanMode", "Glob", "Grep", "Read", "WebFetch" } };
    inline for (.{ "Agent", "Agent without sessions", "Bash", "Bash lean", "EnterPlanMode", "WebFetch" }) |name| {
        const e = try entryByName(a, name);
        const rendered = try renderDynamic(a, e.spec.description, e.dynamic, &full_view, false);
        try std.testing.expectEqualStrings(e.spec.description, rendered);
        try std.testing.expectEqual(e.spec.description.ptr, rendered.ptr);
    }

    // WebFetch adapts to Read/Grep in full mode; lean WebFetch is static.
    const wf_none = try renderNamed(a, "WebFetch", &.{ .names = &.{"WebFetch"} }, false);
    const wf_read = try renderNamed(a, "WebFetch", &.{ .names = &.{ "Read", "WebFetch" } }, false);
    const wf_grep = try renderNamed(a, "WebFetch", &.{ .names = &.{ "Grep", "WebFetch" } }, false);
    try std.testing.expect(std.mem.find(u8, wf_none, "Inspect the saved file") != null);
    try std.testing.expect(std.mem.find(u8, wf_none, "Use Read with line ranges") == null);
    try std.testing.expect(std.mem.find(u8, wf_read, "Use Read with line ranges on the saved file") != null);
    try std.testing.expect(std.mem.find(u8, wf_grep, "Use Grep on the saved file") != null);
    const wf_lean = try entryByName(a, "WebFetch lean");
    try std.testing.expectEqualStrings(wf_lean.spec.description, try renderDynamic(a, wf_lean.spec.description, wf_lean.dynamic, &.{ .names = &.{"WebFetch"} }, false));

    // EnterPlanMode adapts exploration guidance while preserving its clarified user-question wording.
    const ep_none = try renderNamed(a, "EnterPlanMode", &.{ .names = &.{"EnterPlanMode"} }, false);
    const ep_bash = try renderNamed(a, "EnterPlanMode", &.{ .names = &.{ "Bash", "EnterPlanMode" } }, false);
    const ep_read = try renderNamed(a, "EnterPlanMode", &.{ .names = &.{ "EnterPlanMode", "Read" } }, false);
    try std.testing.expect(std.mem.find(u8, ep_none, "Thoroughly explore the codebase using the available tools") != null);
    try std.testing.expect(std.mem.find(u8, ep_bash, "Thoroughly explore the codebase using Bash with find or grep") != null);
    try std.testing.expect(std.mem.find(u8, ep_read, "Thoroughly explore the codebase using Read") != null);
    try std.testing.expect(std.mem.find(u8, ep_none, "Ask the user directly in your response") != null);
    try std.testing.expect(std.mem.find(u8, ep_none, "AskUserQuestion") == null);

    // Bash adapts file-op command list, preferences, and find guidance across Glob/Grep.
    const bash_none = try renderNamed(a, "Bash", &.{ .names = &.{"Bash"} }, false);
    const bash_glob = try renderNamed(a, "Bash", &.{ .names = &.{ "Bash", "Glob" } }, false);
    const bash_grep = try renderNamed(a, "Bash", &.{ .names = &.{ "Bash", "Grep" } }, false);
    try std.testing.expect(std.mem.find(u8, bash_none, "to run `cat`, `head`, `tail`, `sed`, `awk`, or `echo` commands") != null);
    try std.testing.expect(std.mem.find(u8, bash_none, "- File search: Use Glob") == null);
    try std.testing.expect(std.mem.find(u8, bash_none, "- Content search: Use Grep") == null);
    try std.testing.expect(std.mem.find(u8, bash_none, "When using `find -regex`") != null);
    try std.testing.expect(std.mem.find(u8, bash_glob, "- File search: Use Glob") != null);
    try std.testing.expect(std.mem.find(u8, bash_glob, "- Content search: Use Grep") == null);
    try std.testing.expect(std.mem.find(u8, bash_glob, "When using `find -regex`") == null);
    try std.testing.expect(std.mem.find(u8, bash_grep, "- Content search: Use Grep") != null);
    try std.testing.expect(std.mem.find(u8, bash_grep, "When using `find -regex`") != null);

    // Bash lean adapts commands and strips guidance in YOLO mode regardless of Glob/Grep.
    const lean_bash_none = try renderNamed(a, "Bash lean", &.{ .names = &.{"Bash"} }, false);
    const lean_bash_yolo_none = try renderNamed(a, "Bash lean", &.{ .names = &.{"Bash"} }, true);
    const lean_bash_yolo_all = try renderNamed(a, "Bash lean", &full_view, true);
    try std.testing.expect(std.mem.find(u8, lean_bash_none, "to run `cat`, `head`, `tail`, `sed`, `awk`, or `echo` commands") != null);
    try std.testing.expect(std.mem.find(u8, lean_bash_yolo_none, "Avoid using this tool to run") == null);
    try std.testing.expectEqualStrings(lean_bash_yolo_none, lean_bash_yolo_all);

    // Agent adapts "## When not to use" (Grep supersedes Bash; omitting leaves no triple newline) and SendMessage.
    const ag_none = try renderNamed(a, "Agent", &.{ .names = &.{"Agent"} }, false);
    const ag_bash = try renderNamed(a, "Agent", &.{ .names = &.{ "Agent", "Bash" } }, false);
    const ag_read_bash = try renderNamed(a, "Agent", &.{ .names = &.{ "Agent", "Bash", "Read" } }, false);
    const ag_grep_bash = try renderNamed(a, "Agent", &.{ .names = &.{ "Agent", "Bash", "Grep" } }, false);
    const ag_msg = try renderNamed(a, "Agent", &.{ .names = &.{ "Agent", "Bash", "Grep", "Read", "SendMessage" } }, false);
    const ag_lean_msg = try renderNamed(a, "Agent lean", &.{ .names = &.{ "Agent", "SendMessage" } }, false);
    try std.testing.expect(std.mem.find(u8, ag_none, "## When not to use") == null);
    try std.testing.expect(std.mem.find(u8, ag_none, "\n\n\n") == null);
    try std.testing.expect(std.mem.find(u8, ag_bash, "Bash for a direct text search") != null);
    try std.testing.expect(std.mem.find(u8, ag_read_bash, "Read for a known path, Bash for a direct text search") != null);
    try std.testing.expect(std.mem.find(u8, ag_grep_bash, "Grep for a specific symbol or string") != null);
    try std.testing.expect(std.mem.find(u8, ag_grep_bash, "Bash for a direct text search") == null);
    try std.testing.expect(std.mem.find(u8, ag_msg, "use SendMessage with the agent's ID;") != null);
    try std.testing.expect(std.mem.find(u8, ag_msg, "ID or name") == null);
    try std.testing.expect(std.mem.find(u8, ag_lean_msg, "Use SendMessage with the agent's ID to continue") != null);
    try std.testing.expect(std.mem.find(u8, ag_lean_msg, "ID or name") == null);
}

test "Host.relative: matches NFD workspace root against NFC paths on macOS" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scope: c.Scope = undefined;
    scope.workspace = .{
        .root = "/tmp/cafe\u{0301}",
        .project_root = "/tmp/cafe\u{0301}",
        .write_roots = &.{"/tmp/cafe\u{0301}"},
        .read_roots = &.{"/tmp/cafe\u{0301}"},
    };
    try std.testing.expectEqualStrings("a.txt", try relative(a, &scope, "/tmp/caf\u{00e9}/a.txt"));
    try std.testing.expectEqualStrings("sub/e\u{0301}.txt", try relative(a, &scope, "/tmp/caf\u{00e9}/sub/e\u{0301}.txt"));
    try std.testing.expectEqualStrings(".", try relative(a, &scope, "/tmp/caf\u{00e9}"));
    try std.testing.expectEqualStrings("../other.txt", try relative(a, &scope, "/tmp/other.txt"));
}
