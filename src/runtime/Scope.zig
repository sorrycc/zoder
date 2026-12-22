//! Creates scopes. The type and its reference counting are in `contracts.zig`.

const std = @import("std");
const c = @import("contracts.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    session_id: []const u8,
    model_key: []const u8 = "",
    max_turns: u32 = default_max_turns,
    /// Absolute.
    cwd: []const u8,
    permission_mode: ?c.PermissionMode = .default,
    tools: *const c.ToolView,
    parent: ?*c.Scope = null,
    parent_tool_use_id: ?[]const u8 = null,
    agent_id: ?[]const u8 = null,
    agent_type: ?[]const u8 = null,
    /// A background agent is canceled only with the whole runtime.
    background: bool = false,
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
    const roots = try a.dupe([]const u8, &.{cwd});
    const token_parent = if (opts.parent != null and !opts.background) &opts.parent.?.cancel else &rt.root_cancel;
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
        .max_turns = opts.max_turns,
        .cwd = cwd,
        .workspace = .{ .root = cwd, .project_root = cwd, .write_roots = roots, .read_roots = roots },
        .declared_permission_mode = opts.permission_mode,
        .tools = opts.tools,
    };
    s.arena = arena; // moved in only after its last allocation
    if (opts.parent) |p| p.retain();
    return s;
}

fn dupeOptional(a: Allocator, s: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (s) |x| try a.dupe(u8, x) else null;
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
    child.release();
    background.release();
}
