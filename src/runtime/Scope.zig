//! Creates scopes. The type and its reference counting are in `contracts.zig`.

const std = @import("std");
const c = @import("contracts.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    session_id: []const u8,
    /// "" for an agent that uses the model of its parent.
    model_key: []const u8 = "",
    effort: ?[]const u8 = null,
    temperature: ?f64 = null,
    max_turns: u32 = default_max_turns,
    /// Absolute.
    cwd: []const u8,
    /// What an agent declares; null follows its parent. The mode of the session
    /// is in the permission engine.
    permission_mode: ?c.PermissionMode = null,
    tools: *const c.ToolView,
    parent: ?*c.Scope = null,
    parent_tool_use_id: ?[]const u8 = null,
    agent_id: ?[]const u8 = null,
    agent_type: ?[]const u8 = null,
    /// A background agent is canceled only with the whole runtime.
    background: bool = false,
    /// Further directories the agent may read and write.
    add_dirs: []const []const u8 = &.{},
    /// null: the parent's, or one made from `cwd`. Strings are copied.
    workspace: ?c.Workspace = null,
    /// null: what the parent uses now. Copied.
    inherited: ?*const c.Selection = null,
    lineage: []const *const anyopaque = &.{},
    /// Per-scope tools not registered in the shared Registry.
    extra_tools: []const c.Tool = &.{},
    /// Execution-local narrowing enforced by the permission engine.
    tool_constraints: c.ToolConstraints = .{},
    /// Suppresses Bash `run_in_background` and foreground-timeout auto-backgrounding.
    disable_shell_auto_background: bool = false,
    /// Marks a `type: "agent"` hook verification subagent (propagated to descendants).
    is_hook_agent: bool = false,
    /// Optional explicit parent cancel token (overrides default parent/root wiring).
    external_cancel: ?*const c.Cancel = null,
};

pub const default_max_turns = 1000;

/// refs = 1. Copies every string; retains the parent. Main thread only.
pub fn create(rt: *c.Runtime, opts: Options) error{OutOfMemory}!*c.Scope {
    const s = try rt.gpa.create(c.Scope);
    errdefer rt.gpa.destroy(s);
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const cwd = try a.dupe(u8, opts.cwd);
    const workspace: c.Workspace = if (opts.workspace orelse (if (opts.parent) |p| p.workspace else null)) |w| .{
        .root = try a.dupe(u8, w.root),
        .project_root = try a.dupe(u8, w.project_root),
        .write_roots = try dupeList(a, null, w.write_roots),
        .read_roots = try dupeList(a, null, w.read_roots),
        .sealed = try dupeList(a, null, w.sealed),
        .clean_git_env = w.clean_git_env,
    } else blk: {
        const roots = try dupeList(a, cwd, opts.add_dirs);
        break :blk .{ .root = cwd, .project_root = cwd, .write_roots = roots, .read_roots = roots };
    };
    const token_parent = opts.external_cancel orelse if (opts.parent != null and !opts.background) &opts.parent.?.cancel else &rt.root_cancel;
    const is_hook_agent = opts.is_hook_agent or (if (opts.parent) |p| p.is_hook_agent else false);
    s.* = .{
        .rt = rt,
        .arena = undefined,
        .session_id = try a.dupe(u8, opts.session_id),
        .agent_id = try dupeOptional(a, opts.agent_id),
        .agent_type = try dupeOptional(a, opts.agent_type),
        .parent = opts.parent,
        .parent_tool_use_id = try dupeOptional(a, opts.parent_tool_use_id),
        .background = opts.background,
        .cancel = .{ .parent = token_parent },
        .depth = if (opts.parent) |p| p.depth + 1 else 0,
        .model_key = try a.dupe(u8, opts.model_key),
        .effort = try dupeOptional(a, opts.effort),
        .temperature = opts.temperature,
        .lineage = try a.dupe(*const anyopaque, opts.lineage),
        .extra_tools = try a.dupe(c.Tool, opts.extra_tools),
        .tool_constraints = .{
            .disallowed_tools = try dupeList(a, null, opts.tool_constraints.disallowed_tools),
            .bash_command_clamp = try dupeList(a, null, opts.tool_constraints.bash_command_clamp),
        },
        .disable_shell_auto_background = opts.disable_shell_auto_background,
        .is_hook_agent = is_hook_agent,
        .inherited = if (is_hook_agent) null else if (opts.inherited) |x| try x.clone(a) else if (opts.parent) |p| (if (p.selection) |x| try x.clone(a) else if (p.inherited) |x| try x.clone(a) else null) else null,
        .max_turns = opts.max_turns,
        .cwd = cwd,
        .workspace = workspace,
        .declared_permission_mode = opts.permission_mode,
        .tools = opts.tools,
        .read_state = .init(rt.gpa),
    };
    s.arena = arena; // moved in only after its last allocation
    if (opts.parent) |p| p.retain();
    return s;
}

fn dupeOptional(a: Allocator, s: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (s) |x| try a.dupe(u8, x) else null;
}

fn dupeList(a: Allocator, first: ?[]const u8, rest: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (first) |s| try out.append(a, s);
    for (rest) |s| try out.append(a, try a.dupe(u8, s));
    return out.items;
}

test "runtime scope: file state forgets the least recently used" {
    var f: c.FileState = .init(std.testing.allocator);
    defer f.deinit();
    const s: c.FileState.State = .{ .hash = undefined, .mtime_ms = 1, .full = true };
    var buf: [16]u8 = undefined;
    for (0..c.FileState.max_entries) |i| try f.put(try std.fmt.bufPrint(&buf, "/{d}", .{i}), s);
    try std.testing.expect(f.get("/0") != null);
    try f.put("/new", s);
    try std.testing.expect(f.get("/1") == null and f.get("/0") != null and f.get("/new") != null);
    f.remove("/new");
    try std.testing.expect(f.get("/new") == null);
    if (@import("builtin").os.tag.isDarwin()) {
        try f.put("/ws/\u{00e9}.txt", s);
        try std.testing.expect(f.get("/ws/e\u{0301}.txt") != null);
        f.remove("/ws/e\u{0301}.txt");
        try std.testing.expect(f.get("/ws/\u{00e9}.txt") == null);
    }
}

test "runtime scope: references and cancellation" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    const view: c.ToolView = .{};
    const root = try create(t.rt, .{ .session_id = "s", .cwd = "/w", .tools = &view });
    const child = try create(t.rt, .{ .session_id = "s", .cwd = "/w", .tools = &view, .parent = root });
    const background = try create(t.rt, .{ .session_id = "s", .cwd = "/w", .tools = &view, .parent = root, .background = true });
    try std.testing.expectEqual(3, root.refs);
    root.release(); // children keep it alive
    root.cancel.set();
    try std.testing.expect(child.cancel.requested() and !background.cancel.requested());
    try std.testing.expectEqual(1, child.depth);
    try std.testing.expect(child.within(root) and child.within(child) and !root.within(child));
    try std.testing.expect(!background.within(root) and background.within(background));
    child.release();
    background.release();
}
