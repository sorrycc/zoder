//! Decides whether a tool call may run. Collects rules from settings, the
//! command line and the session, and applies the permission mode. Rules are
//! read on a worker from an immutable snapshot; everything else is main
//! thread only. When something cannot be determined, the answer is never
//! "allow".

const Engine = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const settings_mod = @import("../config/settings.zig");
const mcp_names = @import("../mcp/names.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const Snapshot = @import("Snapshot.zig");
const rules = @import("rules.zig");
const paths = @import("paths.zig");
const updates_mod = @import("updates.zig");
const web_fetch = @import("web_fetch.zig");
const bash = @import("shell/check.zig");
const analyze = @import("shell/analyze.zig");
const Allocator = std.mem.Allocator;

pub const dont_ask_text = "This action needs approval, and the \"Don't ask\" permission mode does not prompt. Switch modes to approve it.";
pub const disabled_text = "Bypass permissions mode is disabled by settings.";
pub const plan_disabled_text = "Plan mode is disabled.";
pub const plan_blocked_text = "Plan mode is unavailable while the \"Don't ask\" permission mode is active. Switch to another permission mode to use plan mode.";
pub const plan_write_deny_text = "Plan mode is active: modifying project files is not allowed. Only the session plan file may be edited.";
pub const plan_mcp_deny_text = "Plan mode is active: non-read-only MCP tools are not allowed.";
pub const plan_agent_deny_text = "Plan mode is active: the Agent tool is not allowed in plan mode.";
pub const plan_workflow_deny_text = "Plan mode is active: the Workflow tool is not allowed in plan mode.";

rt: *c.Runtime,
/// Owns the rule texts; only grows.
arena: std.heap.ArenaAllocator,
snapshot: *Snapshot,
sources: std.EnumArray(c.RuleSource, Lists),
data: DataPaths,
/// Where rules may be saved.
savable: updates_mod.Sources,
/// More directories that Read never asks about.
readable: []const []const u8,
mode: c.PermissionMode,
/// Non-plan mode to restore when leaving plan mode without an explicit target.
pre_plan_mode: c.PermissionMode = .default,
bypass_disabled: bool,
plan_disabled: bool = false,
/// Session plan file path allowed for Write/Edit by the main agent in plan mode.
plan_file: ?[]const u8 = null,
/// Notified on the main thread whenever the mode transitions into or out of `.plan`.
on_mode_change: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, c.PermissionMode) void } = null,
/// Added by permission updates, for this session only.
directories: []const []const u8 = &.{},
/// Canonicalized entries from `tools.exclude`; immutable after init.
excluded_tools: []const []const u8 = &.{},
/// Agent types named by `Agent(...)` entries in `tools.exclude`.
excluded_agent_types: []const []const u8 = &.{},
/// Set when `tools.exclude` contains `Agent(*)`.
excluded_all_agents: bool = false,
/// Diagnostics about ineffective or malformed `tools.exclude` entries.
exclude_warnings: []const []const u8 = &.{},
/// Grows with every change of the rules or the mode.
changes: u64 = 0,
/// Slows down `recheck`, so that tests can act before it ends.
test_recheck_ms: u64 = 0,
/// Worker-safe provider for user shell profile aliases and functions.
shell_profile: ?ShellProfileProvider = null,

pub const ShellProfileProvider = struct {
    ptr: *anyopaque,
    resolve: *const fn (*anyopaque, Allocator, cwd: []const u8) Allocator.Error!c.ShellProfile,
};

const Lists = std.EnumArray(c.RuleBehavior, []const []const u8);

pub const Options = struct {
    settings: settings_mod.Settings,
    home: []const u8,
    data: DataPaths,
    /// The sources whose files the settings come from; rules for others last
    /// until the end of the session.
    savable: updates_mod.Sources = .full,
    /// Usually `.qoder`.
    config_dir_name: []const u8,
    /// Rules of `--allowed-tools` and `--disallowed-tools`, split.
    allowed: []const []const u8 = &.{},
    disallowed: []const []const u8 = &.{},
    /// Further allow rules that count as local settings.
    local: []const []const u8 = &.{},
    /// Must outlive the engine.
    readable: []const []const u8 = &.{},
    mode: c.PermissionMode = .default,
    /// Current session plan file path below `<data.root>/plans`, if any.
    plan_file: ?[]const u8 = null,
};

pub fn init(rt: *c.Runtime, o: Options) error{OutOfMemory}!*Engine {
    const e = try rt.gpa.create(Engine);
    e.* = .{
        .rt = rt,
        .arena = .init(rt.gpa),
        .snapshot = undefined,
        .sources = .initFill(.initFill(&.{})),
        .data = o.data,
        .savable = o.savable,
        .readable = o.readable,
        .mode = o.mode,
        .pre_plan_mode = if (o.mode == .plan) .default else o.mode,
        .bypass_disabled = bypassDisabled(o.settings),
        .plan_disabled = planDisabled(o.settings),
    };
    errdefer {
        e.arena.deinit();
        rt.gpa.destroy(e);
    }
    const a = e.arena.allocator();
    if (o.plan_file) |p| e.plan_file = try a.dupe(u8, p);
    const Pair = struct { c.RuleSource, settings_mod.Layer };
    for ([_]Pair{ .{ .user, .user }, .{ .project, .project }, .{ .local, .local }, .{ .flag, .flag } }) |x| {
        const section = json.get(o.settings.layers.get(x[1]), "permissions") orelse continue;
        for (std.enums.values(c.RuleBehavior)) |b| e.sources.getPtr(x[0]).set(b, try strings(a, json.get(section, @tagName(b)) orelse continue));
    }
    const local = e.sources.getPtr(.local).getPtr(.allow);
    local.* = try std.mem.concat(a, []const u8, &.{ local.*, try dupe(a, o.local) });
    e.sources.getPtr(.cli).set(.allow, try dupe(a, o.allowed));
    e.sources.getPtr(.cli).set(.deny, try dupe(a, o.disallowed));
    try e.loadExcludes(a, o.settings);
    e.snapshot = try Snapshot.create(rt.gpa, .{ .home = "", .data_root = "", .config_dir_name = "" });
    errdefer e.snapshot.release();
    e.snapshot.home = try a.dupe(u8, o.home);
    e.snapshot.data_root = try a.dupe(u8, o.data.root);
    e.snapshot.config_dir_name = try a.dupe(u8, o.config_dir_name);
    try e.rebuild();
    return e;
}

/// No check may be running.
pub fn deinit(e: *Engine) void {
    e.snapshot.release();
    e.arena.deinit();
    e.rt.gpa.destroy(e);
}

pub fn bypassDisabled(s: settings_mod.Settings) bool {
    if (s.get(&.{ "security", "disableYoloMode" })) |v| if (v == .bool and v.bool) return true;
    if (s.get(&.{ "permissions", "disableBypassPermissionsMode" })) |v| return (v == .string and std.mem.eql(u8, v.string, "disable")) or (v == .bool and v.bool);
    return false;
}

pub fn planDisabled(s: settings_mod.Settings) bool {
    if (s.get(&.{ "general", "plan", "enabled" })) |v| if (v == .bool and !v.bool) return true;
    return false;
}

fn strings(a: Allocator, v: json.Value) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (json.items(v)) |x| if (x == .string) {
        const s = util.trimSpace(x.string);
        if (s.len > 0) try out.append(a, try a.dupe(u8, s));
    };
    return out.items;
}

fn dupe(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*x, s| x.* = try a.dupe(u8, s);
    return out;
}

/// Replaces the snapshot with one made from `sources`.
fn rebuild(e: *Engine) error{OutOfMemory}!void {
    const old = e.snapshot;
    // These strings live in the engine's arena, which outlives every check.
    const s = try Snapshot.create(e.rt.gpa, .{ .home = old.home, .data_root = old.data_root, .config_dir_name = old.config_dir_name });
    errdefer s.release();
    const a = s.arena.allocator();
    inline for (.{ c.RuleBehavior.allow, c.RuleBehavior.deny, c.RuleBehavior.ask }) |b| {
        var out: std.ArrayList(rules.Rule) = .empty;
        for (std.enums.values(c.RuleSource)) |source| for (e.sources.get(source).get(b)) |text| {
            var r = try rules.parse(a, try a.dupe(u8, text));
            r.source = source;
            try out.append(a, r);
        };
        @field(s, @tagName(b)) = out.items;
    }
    s.directories = try dupe(a, e.directories);
    s.excluded_tools = e.excluded_tools;
    s.plan_file = e.plan_file;
    e.snapshot = s;
    e.changes += 1;
    old.release();
}

/// Updates the session plan file path allowed for Write/Edit in plan mode.
pub fn setPlanFile(e: *Engine, path: ?[]const u8) error{OutOfMemory}!void {
    e.plan_file = if (path) |p| try e.arena.allocator().dupe(u8, p) else null;
    try e.rebuild();
}

/// Problems with deny and ask rules that would make them silently useless.
pub fn warnings(e: *const Engine, a: Allocator, known: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    inline for (.{ c.RuleBehavior.deny, c.RuleBehavior.ask }) |b| for (e.snapshot.list(b)) |r| {
        const is_known = std.mem.eql(u8, r.tool, "*") or std.mem.startsWith(u8, r.tool, "mcp__") or for (known) |k| {
            if (std.mem.eql(u8, k, r.tool)) break true;
        } else false;
        if (!is_known) {
            try out.append(a, try std.fmt.allocPrint(a, "Permission rule \"{s}\" ({s}, {s}) matches no tool.", .{ r.text, @tagName(b), r.source.wireName() }));
        } else if (r.content) |content| {
            const file_rule = std.mem.eql(u8, r.tool, "Read") or std.mem.eql(u8, r.tool, "Edit");
            if (file_rule and paths.uselessPattern(content))
                try out.append(a, try std.fmt.allocPrint(a, "Permission rule \"{s}\" ({s}, {s}) matches no file. Start the path with \"/\" for the project, \"//\" for the file system or \"~/\".", .{ r.text, @tagName(b), r.source.wireName() }));
        }
    };
    try out.appendSlice(a, e.exclude_warnings);
    return out.items;
}

/// Whether a rule denies `name` completely or `tools.exclude` removes it.
pub fn isHiddenTool(e: *const Engine, name: []const u8) bool {
    return e.snapshot.toolRule(.deny, name) != null or e.snapshot.isExcluded(name);
}

pub fn isHiddenToolPtr(ptr: *anyopaque, name: []const u8) bool {
    const e: *const Engine = @ptrCast(@alignCast(ptr));
    return e.isHiddenTool(name);
}

/// Tools that a rule denies completely or `tools.exclude` removes; the model
/// does not see them.
pub fn hiddenTools(e: *const Engine, a: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (names) |n| if (e.isHiddenTool(n)) try out.append(a, n);
    return out.items;
}

pub const DeniedAgents = struct { all: bool = false, types: []const []const u8 = &.{} };

/// The types of agents that deny rules or `tools.exclude` name for the Agent tool.
pub fn deniedAgents(e: *const Engine, a: Allocator) Allocator.Error!DeniedAgents {
    if (e.excluded_all_agents or e.snapshot.isExcluded("Agent")) return .{ .all = true };
    var types: std.ArrayList([]const u8) = .empty;
    for (e.snapshot.list(.deny)) |r| if (std.mem.eql(u8, r.tool, "Agent") or std.mem.eql(u8, r.tool, "*")) {
        const content = r.content orelse return .{ .all = true };
        try types.append(a, try a.dupe(u8, content));
    };
    for (e.excluded_agent_types) |t| try types.append(a, try a.dupe(u8, t));
    return .{ .types = types.items };
}

/// QC class / `configurationName` aliases matched by `ToolRegistry.isToolEnabledByConfig`.
const exclude_class_aliases: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "AgentTool", "Agent" },
    .{ "ShellTool", "Bash" },
    .{ "CreateGoalTool", "CreateGoal" },
    .{ "CronCreateTool", "CronCreate" },
    .{ "CronDeleteTool", "CronDelete" },
    .{ "CronListTool", "CronList" },
    .{ "EditTool", "Edit" },
    .{ "EnterPlanModeTool", "EnterPlanMode" },
    .{ "EnterWorktreeTool", "EnterWorktree" },
    .{ "ExitPlanModeTool", "ExitPlanMode" },
    .{ "ExitWorktreeTool", "ExitWorktree" },
    .{ "GetGoalTool", "GetGoal" },
    .{ "GlobTool", "Glob" },
    .{ "GrepTool", "Grep" },
    .{ "MonitorTool", "Monitor" },
    .{ "NotebookEditTool", "NotebookEdit" },
    .{ "ReadFileTool", "Read" },
    .{ "ScheduleWakeupTool", "ScheduleWakeup" },
    .{ "SendMessageTool", "SendMessage" },
    .{ "ActivateSkillTool", "Skill" },
    .{ "TaskCreateTool", "TaskCreate" },
    .{ "TaskGetTool", "TaskGet" },
    .{ "TaskListTool", "TaskList" },
    .{ "TaskStopTool", "TaskStop" },
    .{ "TaskUpdateTool", "TaskUpdate" },
    .{ "UpdateGoalTool", "UpdateGoal" },
    .{ "WebFetchTool", "WebFetch" },
    .{ "WriteFileTool", "Write" },
    .{ "MCP ListTool", "mcp_list" },
    .{ "MCP GetTool", "mcp_get" },
    .{ "MCP CallTool", "mcp_call" },
});

fn canonicalExcludeName(name: []const u8) []const u8 {
    return exclude_class_aliases.get(name) orelse c.Registry.canonicalName(name);
}

fn excludeAgentTypes(entry: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, entry, "Agent(") or entry[entry.len - 1] != ')') return null;
    const inner = entry["Agent(".len .. entry.len - 1];
    return if (inner.len == 0 or std.mem.findScalar(u8, inner, ')') != null) null else inner;
}

fn appendUnique(a: Allocator, list: *std.ArrayList([]const u8), item: []const u8) Allocator.Error!void {
    for (list.items) |existing| if (std.mem.eql(u8, existing, item)) return;
    try list.append(a, item);
}

fn loadExcludes(e: *Engine, a: Allocator, settings: settings_mod.Settings) Allocator.Error!void {
    var tools_out: std.ArrayList([]const u8) = .empty;
    var agent_types: std.ArrayList([]const u8) = .empty;
    var warns: std.ArrayList([]const u8) = .empty;

    for ([_]settings_mod.Layer{ .user, .project, .local, .flag }) |layer| {
        const tools_sec = json.get(settings.expanded.get(layer), "tools") orelse continue;
        if (tools_sec != .object) {
            if (tools_sec != .null) {
                try warns.append(a, try std.fmt.allocPrint(a, "Ignoring invalid tools in {s} settings: expected an object.", .{@tagName(layer)}));
            }
            continue;
        }
        const raw_exc = json.get(tools_sec, "exclude") orelse continue;
        if (raw_exc != .array and raw_exc != .null) {
            try warns.append(a, try std.fmt.allocPrint(a, "Ignoring invalid tools.exclude in {s} settings: expected an array of tool names.", .{@tagName(layer)}));
        }
    }

    const merged = settings.get(&.{ "tools", "exclude" }) orelse {
        e.exclude_warnings = warns.items;
        return;
    };
    if (merged != .array) {
        e.exclude_warnings = warns.items;
        return;
    }

    var warned_non_string = false;
    for (merged.array.items) |item| {
        if (item != .string) {
            if (!warned_non_string) {
                warned_non_string = true;
                try warns.append(a, "Ignoring non-string entry in tools.exclude: expected tool name strings.");
            }
            continue;
        }
        const raw = item.string;
        if (raw.len == 0) continue;
        if (excludeAgentTypes(raw)) |list| {
            var it = std.mem.splitScalar(u8, list, ',');
            var any = false;
            while (it.next()) |part| {
                const trimmed = util.trimSpace(part);
                if (trimmed.len == 0) continue;
                any = true;
                if (std.mem.eql(u8, trimmed, "*")) {
                    e.excluded_all_agents = true;
                    try appendUnique(a, &tools_out, "Agent");
                } else {
                    try appendUnique(a, &agent_types, try a.dupe(u8, trimmed));
                }
            }
            if (!any) {
                try warns.append(a, try std.fmt.allocPrint(a, "tools.exclude entry \"{s}\" has no effect. Only tool names, MCP patterns, and Agent(<type>) are supported; use permissions.deny for conditional rules.", .{raw}));
            }
            continue;
        }
        if (std.mem.findAny(u8, raw, "()") != null) {
            try warns.append(a, try std.fmt.allocPrint(a, "tools.exclude entry \"{s}\" has no effect. Only tool names, MCP patterns, and Agent(<type>) are supported; use permissions.deny for conditional rules.", .{raw}));
            continue;
        }
        if (std.mem.startsWith(u8, raw, "mcp__")) {
            try appendUnique(a, &tools_out, try mcp_names.rule(a, try a.dupe(u8, raw)));
        } else {
            try appendUnique(a, &tools_out, try a.dupe(u8, canonicalExcludeName(raw)));
        }
    }

    e.excluded_tools = tools_out.items;
    e.excluded_agent_types = agent_types.items;
    e.exclude_warnings = warns.items;
}

// ---- mode -------------------------------------------------------------------

/// The mode that applies to `scope` right now. What an agent declares counts
/// only while the session is in the default mode. In a chain of agents the
/// outermost declaration wins, so that none can lift what bounds its parent.
pub fn effectiveMode(e: *const Engine, scope: *const c.Scope) c.PermissionMode {
    // A hook verification agent has no user attached and always runs in
    // `dont_ask` regardless of the session mode (matching QC `hookAgentLoopContext`).
    if (scope.is_hook_agent) return .dont_ask;
    if (e.mode != .default) return e.mode;
    var mode = e.mode;
    var next = scope;
    while (next.parent) |parent| : (next = parent) {
        if (next.declared_permission_mode) |m| mode = m;
    }
    return if (mode == .bypass_permissions and e.bypass_disabled) .accept_edits else mode;
}

pub fn setMode(e: *Engine, m: c.PermissionMode) error{ UnsupportedMode, Disabled, PlanDisabled, PlanBlocked }!void {
    if (m == .auto) return error.UnsupportedMode;
    if (m == .bypass_permissions and e.bypass_disabled) return error.Disabled;
    if (m == .plan) {
        if (e.plan_disabled) return error.PlanDisabled;
        if (e.mode == .dont_ask) return error.PlanBlocked;
        if (e.mode != .plan) e.pre_plan_mode = e.mode;
        e.mode = .plan;
        e.changes += 1;
        if (e.on_mode_change) |cb| cb.func(cb.ptr, .plan);
        return;
    }
    const was_plan = e.mode == .plan;
    e.mode = m;
    e.pre_plan_mode = m;
    e.changes += 1;
    if (was_plan) if (e.on_mode_change) |cb| cb.func(cb.ptr, m);
}

/// Leaves plan mode and switches to `requested` (or restores `pre_plan_mode`,
/// falling back to `.default` if `pre_plan_mode` is disabled or unsupported).
pub fn exitPlanMode(e: *Engine, requested: ?c.PermissionMode) error{ UnsupportedMode, Disabled }!void {
    const next: c.PermissionMode = if (requested) |req| blk: {
        if (req == .auto) return error.UnsupportedMode;
        if (req == .bypass_permissions and e.bypass_disabled) return error.Disabled;
        break :blk if (req == .plan) .default else req;
    } else blk: {
        const pre = e.pre_plan_mode;
        if (pre == .plan or pre == .auto or (pre == .bypass_permissions and e.bypass_disabled)) break :blk .default;
        break :blk pre;
    };
    const was_plan = e.mode == .plan;
    e.mode = next;
    e.pre_plan_mode = next;
    e.changes += 1;
    if (was_plan) if (e.on_mode_change) |cb| cb.func(cb.ptr, next);
}

// ---- updates ----------------------------------------------------------------

/// Applies everything but mode changes, which are returned: they start after
/// the call that brought them.
pub fn applyNow(e: *Engine, a: Allocator, list: []const c.PermissionUpdate) []const c.PermissionUpdate {
    var now: std.ArrayList(c.PermissionUpdate) = .empty;
    var later: std.ArrayList(c.PermissionUpdate) = .empty;
    for (list) |u| (if (u == .set_mode) &later else &now).append(a, u) catch return &.{};
    e.applyUpdates(now.items) catch {};
    return later.items;
}

/// All or nothing in memory. `Persist`: active, but not saved.
pub fn applyUpdates(e: *Engine, list: []const c.PermissionUpdate) error{ OutOfMemory, Persist, UnsupportedMode }!void {
    var sim_mode = e.mode;
    for (list) |u| if (u == .set_mode) {
        const m = u.set_mode.mode;
        if (m == .auto or (m == .bypass_permissions and e.bypass_disabled) or (m == .plan and (e.plan_disabled or sim_mode == .dont_ask))) return error.UnsupportedMode;
        sim_mode = m;
    };
    var next = e.sources;
    var directories = e.directories;
    const a = e.arena.allocator();
    var saved: std.EnumSet(c.RuleSource) = .empty;
    for (list) |u| switch (u) {
        .set_mode => {},
        .add_directories => |x| directories = try e.withDirectories(directories, x.directories, true),
        .remove_directories => |x| directories = try e.withDirectories(directories, x.directories, false),
        inline .add_rules, .replace_rules, .remove_rules => |x, tag| {
            const slot = next.getPtr(x.destination).getPtr(x.behavior);
            var out: std.ArrayList([]const u8) = .empty;
            if (tag != .replace_rules) for (slot.*) |old| {
                if (tag == .remove_rules and analyze.oneOf(x.rules, old)) continue;
                try out.append(a, old);
            };
            if (tag != .remove_rules) for (x.rules) |r| if (!analyze.oneOf(out.items, r)) try out.append(a, try a.dupe(u8, r));
            slot.* = out.items;
            saved.insert(x.destination);
        },
    };
    const before = e.sources;
    const old_directories = e.directories;
    e.sources = next;
    e.directories = directories;
    e.rebuild() catch |err| {
        e.sources = before;
        e.directories = old_directories;
        return err;
    };
    var mode_changed = false;
    for (list) |u| if (u == .set_mode) {
        const m = u.set_mode.mode;
        if (m == .plan) {
            if (e.mode != .plan) {
                e.pre_plan_mode = e.mode;
                mode_changed = true;
            }
            e.mode = .plan;
        } else {
            if (e.mode == .plan) mode_changed = true;
            e.mode = m;
            e.pre_plan_mode = m;
        }
    };
    if (mode_changed) if (e.on_mode_change) |cb| cb.func(cb.ptr, e.mode);
    for (list) |u| if (updates_mod.persistent(u)) |_| {
        updates_mod.save(a, e.rt.io, e.data, e.savable, list) catch return error.Persist;
        break;
    };
}

/// Each directory counts as given and as its real path.
fn withDirectories(e: *Engine, old: []const []const u8, given: []const []const u8, add: bool) error{OutOfMemory}![]const []const u8 {
    const a = e.arena.allocator();
    var named: std.ArrayList([]const u8) = .empty;
    for (given) |raw| {
        if (!std.fs.path.isAbsolute(raw)) continue;
        const path = try std.fs.path.resolve(a, &.{raw});
        try named.append(a, path);
        const real = std.Io.Dir.cwd().realPathFileAlloc(e.rt.io, path, a) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
        if (!paths.same(real, path)) try named.append(a, real);
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (old) |d| {
        const matched = for (named.items) |n| {
            if (paths.same(n, d)) break true;
        } else false;
        if (!matched) try out.append(a, d);
    }
    if (add) try out.appendSlice(a, named.items);
    return out.items;
}

// ---- checks -----------------------------------------------------------------

/// What a tool may ask about reading while it runs, for example before it
/// overwrites a file. Made on the main thread, used and freed on a worker.
pub const Access = struct {
    e: ?*Engine,
    s: ?*Snapshot,
    scope: *c.Scope,
    mode: c.PermissionMode,

    pub const Answer = enum { denied, automatic, asks };

    pub fn init(engine: ?*Engine, scope: *c.Scope) Access {
        const e = engine orelse return .{ .e = null, .s = null, .scope = scope, .mode = .default };
        return .{ .e = e, .s = e.snapshot.retain(), .scope = scope, .mode = e.effectiveMode(scope) };
    }

    pub fn deinit(x: Access) void {
        if (x.s) |s| s.release();
    }

    pub fn read(x: Access, a: Allocator, facts: paths.Facts) Allocator.Error!Answer {
        const s = x.s orelse return .automatic;
        if (s.toolRule(.deny, "Read") != null) return .denied;
        const own = try paths.checkRead(a, s, try s.workspace(a, x.scope.workspace), try internalDirs(a, x.e.?, x.scope), facts);
        return switch (try combine(a, s, "Read", .none, x.mode, own)) {
            .allow => .automatic,
            .ask => .asks,
            .deny => if (own == .deny) .denied else .asks,
        };
    }

    /// Whether search results must leave out some files.
    pub fn filters(x: Access) bool {
        return if (x.s) |s| s.hasContentRule(.deny, "Read") else false;
    }

    /// For files found below a directory without following links.
    pub fn hides(x: Access, a: Allocator, path: []const u8) Allocator.Error!bool {
        return x.hidesFacts(a, .{ .lexical = path, .real = null });
    }

    /// Like `hides`, checking both the lexical path and its resolved target.
    pub fn hidesFacts(x: Access, a: Allocator, facts: paths.Facts) Allocator.Error!bool {
        const s = x.s orelse return false;
        return try paths.readDeny(a, s, try s.workspace(a, x.scope.workspace), facts) != null;
    }

    /// Effective workspace roots, including directories added while the session runs.
    pub fn workspaceRoots(x: Access, a: Allocator) Allocator.Error![]const []const u8 {
        const s = x.s orelse return x.scope.workspace.write_roots;
        return (try s.workspace(a, x.scope.workspace)).write_roots;
    }

    /// Effective readable workspace roots, including parent workspace roots for
    /// worktree subagents and directories added while the session runs.
    pub fn readRoots(x: Access, a: Allocator) Allocator.Error![]const []const u8 {
        const s = x.s orelse return x.scope.workspace.read_roots;
        return (try s.workspace(a, x.scope.workspace)).read_roots;
    }
};

const Check = struct {
    e: *Engine,
    s: *Snapshot,
    scope: *c.Scope,
    target: c.PermissionTarget,
    hook: c.HookVerdict,
    mode: c.PermissionMode,
    overlay: []const []const u8,
    cancel: *const c.Cancel,
    again: bool,
    cwd: []const u8,
    /// When `target.tool == "mcp_call"`, the requested `toolName` for constraint matching.
    mcp_call_target: ?[]const u8 = null,
    cont: c.DecisionCont,
    decision: c.Decision = undefined,
};

/// `call.arena` must live until `cont` ran. Runs on a worker.
pub fn check(e: *Engine, call: *c.ToolCall, target: c.PermissionTarget, hook: c.HookVerdict, overlay: ?*const c.QueryOverlay, cont: c.DecisionCont) void {
    e.start(call, target, hook, overlay, false, cont);
}

/// After an approval: only sealed directories and deny rules can still refuse.
/// Resolves paths again, because files can have changed meanwhile.
pub fn recheck(e: *Engine, call: *c.ToolCall, target: c.PermissionTarget, cont: c.DecisionCont) void {
    e.start(call, target, .none, null, true, cont);
}

fn start(e: *Engine, call: *c.ToolCall, target: c.PermissionTarget, hook: c.HookVerdict, overlay: ?*const c.QueryOverlay, again: bool, cont: c.DecisionCont) void {
    const x = call.arena.create(Check) catch @panic("out of memory"); // the call would wait forever
    const mcp_target: ?[]const u8 = if (std.mem.eql(u8, target.tool, "mcp_call")) blk: {
        const tn = json.str(call.input, "toolName");
        break :blk if (tn.len > 0) tn else null;
    } else null;
    x.* = .{
        .e = e,
        .s = e.snapshot.retain(),
        .scope = call.scope,
        .target = target,
        .hook = hook,
        .mode = e.effectiveMode(call.scope),
        .overlay = if (overlay) |o| o.allowed_tools else &.{},
        .cancel = call.cancel,
        .again = again,
        .cwd = call.scope.cwd,
        .mcp_call_target = mcp_target,
        .cont = cont,
    };
    call.scope.retain();
    e.rt.spawn(.{ .ctx = x, .func = finished }, work, x) catch @panic("out of memory");
}

fn work(arena: Allocator, x: *Check) c.Runtime.Result {
    if (x.again and x.e.test_recheck_ms > 0) std.Io.sleep(x.e.rt.io, .fromMilliseconds(@intCast(x.e.test_recheck_ms)), .awake) catch {};
    x.decision = decide(arena, x) catch
        // Undecided is not allowed.
        .{ .deny = .{ .kind = .other, .message = "Out of memory while checking permissions." } };
    return .{};
}

fn finished(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
    const x: *Check = @ptrCast(@alignCast(ctx.?));
    const scope = x.scope;
    x.s.release();
    x.cont.func(x.cont.ctx, rt, &x.decision);
    scope.release();
}

fn decide(a: Allocator, x: *Check) Allocator.Error!c.Decision {
    if (x.target.refusal) |why| return .{ .deny = .{ .kind = .other, .message = why } };
    if (try checkScopeConstraints(a, x)) |denied| return denied;
    // Overlay rules act like session rules, for this call only.
    var view = x.s.*;
    if (x.overlay.len > 0) {
        var allow: std.ArrayList(rules.Rule) = .empty;
        try allow.appendSlice(a, x.s.allow);
        for (x.overlay) |text| try allow.append(a, try rules.parse(a, text));
        view.allow = allow.items;
    }
    const s: *const Snapshot = &view;
    const tool = x.target.tool;
    if (s.isExcluded(tool)) return .{ .deny = .{
        .kind = .rule,
        .message = try std.fmt.allocPrint(a, "{s} is excluded by tools.exclude settings.", .{tool}),
    } };
    if (s.toolRule(.deny, tool)) |r| return .{ .deny = .{
        .kind = .rule,
        .message = try std.fmt.allocPrint(a, "{s} is denied by a {s} rule: {s}", .{ tool, r.source.wireName(), r.text }),
    } };
    const own = if (x.again) try stillDenied(a, x, s) else try toolDecision(a, x, s);
    if (x.again) return own;
    return combine(a, s, tool, x.hook, x.mode, own);
}

/// Enforces execution-local agent tool constraints (`disallowedTools` and
/// `bashCommandClamp`) on both initial check and post-approval recheck,
/// matching QC `permissions/agent-tool-constraints.ts`.
fn checkScopeConstraints(a: Allocator, x: *Check) Allocator.Error!?c.Decision {
    const tc = x.scope.tool_constraints;
    if (tc.disallowed_tools.len == 0 and tc.bash_command_clamp.len == 0) return null;
    const tool = x.target.tool;
    const target_name = x.mcp_call_target orelse tool;
    for (tc.disallowed_tools) |rule| {
        if (constraintDenyMatches(rule, tool) or constraintDenyMatches(rule, target_name)) {
            return .{ .deny = .{
                .kind = .other,
                .message = try std.fmt.allocPrint(a, "Permission to use {s} has been denied by this agent's disallowedTools.", .{tool}),
            } };
        }
    }
    if (tc.bash_command_clamp.len > 0) {
        if (std.mem.eql(u8, c.Registry.canonicalName(tool), "PowerShell")) {
            return .{ .deny = .{
                .kind = .other,
                .message = "Permission to use PowerShell has been denied by this agent's bashCommandClamp: Bash command restrictions cannot authorize a different interpreter.",
            } };
        }
        if (x.target.kind == .shell and std.mem.eql(u8, c.Registry.canonicalName(tool), "Bash")) {
            const profile: c.ShellProfile = if (x.e.shell_profile) |sp|
                try sp.resolve(sp.ptr, a, x.target.kind.shell.cwd)
            else
                .{};
            if (try bash.checkBashClamp(a, x.target.kind.shell.command, profile, tc.bash_command_clamp)) |msg| {
                return .{ .deny = .{ .kind = .other, .message = msg } };
            }
        }
    }
    return null;
}

fn constraintDenyMatches(rule: []const u8, name: []const u8) bool {
    const open = std.mem.findScalar(u8, rule, '(');
    const rule_tool = if (open != null and std.mem.endsWith(u8, rule, ")")) rule[0..open.?] else rule;
    const denied = c.Registry.canonicalName(rule_tool);
    if (std.mem.eql(u8, denied, c.Registry.canonicalName(name))) return true;
    if (!std.mem.startsWith(u8, name, "mcp__") or !std.mem.startsWith(u8, denied, "mcp__")) return false;
    if (std.mem.eql(u8, denied, "mcp__*") or std.mem.eql(u8, denied, "mcp__*__*")) return true;
    const rest = denied["mcp__".len..];
    const server = if (std.mem.endsWith(u8, rest, "__*")) rest[0 .. rest.len - "__*".len] else if (std.mem.find(u8, rest, "__") == null) rest else return false;
    if (server.len == 0) return false;
    const name_rest = name["mcp__".len..];
    return std.mem.startsWith(u8, name_rest, server) and std.mem.startsWith(u8, name_rest[server.len..], "__");
}

/// What the kind of tool says, before tool-level rules and the mode.
fn toolDecision(a: Allocator, x: *Check, s: *const Snapshot) Allocator.Error!c.Decision {
    const io = x.e.rt.io;
    const w = try s.workspace(a, x.scope.workspace);
    if (x.mode == .plan) {
        if (std.mem.eql(u8, x.target.tool, "Agent")) return .{ .deny = .{ .kind = .mode, .message = plan_agent_deny_text } };
        if (std.mem.eql(u8, x.target.tool, "Workflow")) return .{ .deny = .{ .kind = .mode, .message = plan_workflow_deny_text } };
        if (std.mem.startsWith(u8, x.target.tool, "mcp__") and !x.target.read_only) return .{ .deny = .{ .kind = .mode, .message = plan_mcp_deny_text } };
    }
    switch (x.target.kind) {
        .read_path => |p| return paths.checkRead(a, s, w, try internalDirs(a, x.e, x.scope), try paths.resolve(a, io, p)),
        .write_path => |p| {
            const facts = try paths.resolve(a, io, p);
            if (x.mode == .plan) {
                if (try paths.writeDeny(a, s, w, facts)) |r| return .{ .deny = r };
                const allowed_plan = x.scope.agent_id == null and s.plan_file != null and try paths.isPlanFile(a, io, s.plan_file.?, facts);
                if (!allowed_plan) return .{ .deny = .{ .kind = .mode, .message = plan_write_deny_text } };
                if (try paths.writeAsk(a, s, w, facts)) |q| return q;
                return .{ .allow = .{} };
            }
            return paths.checkWrite(a, s, w, facts);
        },
        .shell => |sh| {
            const in = try bashInput(a, x, s, sh.command, sh.cwd);
            return if (x.mode == .plan) bash.checkPlan(a, in) else bash.check(a, in);
        },
        .web_fetch => |url| return web_fetch.check(a, s, url),
        .none, .content => {
            const content: ?[]const u8 = if (x.target.kind == .content) x.target.kind.content else null;
            if (content) |text| {
                for ([_]c.RuleBehavior{ .deny, .ask, .allow }) |b| for (s.list(b)) |r| {
                    const pattern = r.content orelse continue;
                    // Types of agents are written in any case, without patterns;
                    // Workflow rules match content literally (QC workflow-checker.ts).
                    const fits = if (std.mem.eql(u8, x.target.tool, "Agent"))
                        std.ascii.eqlIgnoreCase(pattern, text)
                    else if (std.mem.eql(u8, x.target.tool, "Workflow"))
                        std.mem.eql(u8, pattern, text)
                    else
                        rules.matchContent(pattern, text, .{});
                    if (!rules.toolMatches(r.tool, x.target.tool) or !fits) continue;
                    const message = try std.fmt.allocPrint(a, "{s} is covered by a {s} rule: {s}", .{ x.target.tool, r.source.wireName(), r.text });
                    return switch (b) {
                        .deny => .{ .deny = .{ .kind = .rule, .message = message } },
                        .ask => .{ .ask = .{ .reason = .{ .kind = .rule, .message = message } } },
                        .allow => .{ .allow = .{ .explicit = true } },
                    };
                };
            }
            if (x.target.default == .allow) return .{ .allow = .{} };
            const suggestions: []const c.PermissionUpdate = if (x.target.no_suggestions) &.{} else blk: {
                const rule_text = if (std.mem.eql(u8, x.target.tool, "Workflow"))
                    (if (content) |ct| try std.fmt.allocPrint(a, "Workflow({s})", .{ct}) else break :blk &.{})
                else
                    x.target.tool;
                const list = try a.alloc(c.PermissionUpdate, 1);
                list[0] = .{ .add_rules = .{ .rules = try a.dupe([]const u8, &.{rule_text}), .behavior = .allow, .destination = .local } };
                break :blk list;
            };
            const message = x.target.ask_message orelse try std.fmt.allocPrint(a, "Allow {s}?", .{x.target.tool});
            return .{ .ask = .{
                .reason = .{ .kind = .other, .message = message },
                .fillable = x.target.fillable,
                .bypass_immune = x.target.bypass_immune,
                .suggestions = suggestions,
            } };
        },
    }
}

fn stillDenied(a: Allocator, x: *Check, s: *const Snapshot) Allocator.Error!c.Decision {
    const io = x.e.rt.io;
    const w = try s.workspace(a, x.scope.workspace);
    if (x.mode == .plan) {
        if (std.mem.eql(u8, x.target.tool, "Agent")) return .{ .deny = .{ .kind = .mode, .message = plan_agent_deny_text } };
        if (std.mem.eql(u8, x.target.tool, "Workflow")) return .{ .deny = .{ .kind = .mode, .message = plan_workflow_deny_text } };
        if (std.mem.startsWith(u8, x.target.tool, "mcp__") and !x.target.read_only) return .{ .deny = .{ .kind = .mode, .message = plan_mcp_deny_text } };
    }
    const reason: ?c.Reason = switch (x.target.kind) {
        .read_path => |p| try paths.readDeny(a, s, w, try paths.resolve(a, io, p)),
        .write_path => |p| blk: {
            const facts = try paths.resolve(a, io, p);
            if (try paths.writeDeny(a, s, w, facts)) |r| break :blk r;
            if (x.mode == .plan) {
                const allowed_plan = x.scope.agent_id == null and s.plan_file != null and try paths.isPlanFile(a, io, s.plan_file.?, facts);
                if (!allowed_plan) break :blk .{ .kind = .mode, .message = plan_write_deny_text };
            }
            break :blk null;
        },
        .shell => |sh| {
            const in = try bashInput(a, x, s, sh.command, sh.cwd);
            const parsed = try analyze.analyze(a, sh.command);
            return (if (x.mode == .plan) try bash.planDenied(a, in, parsed) else try bash.denied(a, in, parsed)) orelse .{ .allow = .{} };
        },
        .none => null,
        .web_fetch => |url| try web_fetch.denied(a, s, url),
        .content => {
            const d = try toolDecision(a, x, s);
            return if (d == .deny) d else .{ .allow = .{} };
        },
    };
    return if (reason) |r| .{ .deny = r } else .{ .allow = .{} };
}

/// Files of this session and shared instructions: Read never asks for them.
fn internalDirs(a: Allocator, e: *const Engine, scope: *const c.Scope) Allocator.Error![]const []const u8 {
    const id = scope.session_id;
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, &.{ try e.data.toolResults(a, id), try e.data.tasks(a, id), try e.data.subagents(a, id), try e.data.plansDir(a) });
    try out.appendSlice(a, e.readable);
    return out.items;
}

fn bashInput(a: Allocator, x: *Check, s: *const Snapshot, command: []const u8, cwd: []const u8) Allocator.Error!bash.Input {
    const profile: c.ShellProfile = if (x.e.shell_profile) |sp|
        try sp.resolve(sp.ptr, a, cwd)
    else
        .{};
    return .{
        .tool = x.target.tool,
        .command = command,
        .cwd = cwd,
        .s = s,
        .w = try s.workspace(a, x.scope.workspace),
        .internal = try internalDirs(a, x.e, x.scope),
        .io = x.e.rt.io,
        .env = x.e.rt.env,
        .cancel = x.cancel,
        .profile = profile,
    };
}

/// Steps 5 to 10 of 02 §5.2.
fn combine(a: Allocator, s: *const Snapshot, tool: []const u8, hook: c.HookVerdict, mode: c.PermissionMode, own: c.Decision) Allocator.Error!c.Decision {
    if (own == .deny) return own;
    var q: c.Ask = undefined;
    var by_hook = false;
    if (own == .ask and own.ask.bypass_immune) {
        // Unskippable tools with `fillable` (EnterPlanMode) still honor explicit
        // allow rules, while surviving mode-level auto-approval.
        if (own.ask.fillable and s.toolRule(.ask, tool) == null and hook != .ask and (hook == .allow or s.toolRule(.allow, tool) != null)) {
            return .{ .allow = .{ .explicit = true } };
        }
        q = own.ask;
    } else if (s.toolRule(.ask, tool)) |r| {
        q = .{ .reason = .{ .kind = .rule, .message = try std.fmt.allocPrint(a, "A {s} rule requires confirmation: {s}", .{ r.source.wireName(), r.text }) } };
    } else if (hook == .ask) {
        q = .{ .reason = .{ .kind = .hook, .message = "A hook asked for confirmation." }, .bypass_immune = true };
        by_hook = true;
    } else switch (own) {
        .allow => return own,
        .deny => unreachable, // returned above
        .ask => |ask| {
            if (ask.fillable and (hook == .allow or s.toolRule(.allow, tool) != null)) return .{ .allow = .{ .explicit = true } };
            q = ask;
        },
    }
    return switch (mode) {
        .dont_ask => .{ .deny = .{ .kind = .mode, .message = dont_ask_text } },
        .bypass_permissions => if (q.bypass_immune) .{ .ask = q } else .{ .allow = .{} },
        .accept_edits => if (q.fillable and (std.mem.eql(u8, tool, "Write") or std.mem.eql(u8, tool, "Edit") or std.mem.eql(u8, tool, "NotebookEdit"))) .{ .allow = .{} } else .{ .ask = q },
        .default, .auto, .plan => .{ .ask = q },
    };
}
