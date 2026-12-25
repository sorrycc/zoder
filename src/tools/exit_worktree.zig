//! The ExitWorktree tool: exits a worktree session created by EnterWorktree
//! and restores the original working directory, either keeping or safely
//! removing the worktree. Follows QC `tools/exitWorktree.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const WorktreeSession = @import("../session/worktree_session.zig").WorktreeSession;
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const Allocator = std.mem.Allocator;

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .permission_target = permissionTarget,
    .run = run,
};

pub fn tool(arena: Allocator, ws: *WorktreeSession) Allocator.Error!c.Tool {
    return .{ .ptr = ws, .spec = try Host.spec(arena, "ExitWorktree"), .vtable = &vtable };
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = false };
}

fn validate(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    const action = json.str(call.input, "action");
    if (!std.mem.eql(u8, action, "keep") and !std.mem.eql(u8, action, "remove")) {
        return "Action must be either \"keep\" or \"remove\".";
    }
    return null;
}

fn permissionTarget(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "ExitWorktree", .kind = .none, .default = .allow };
}

const Pending = struct {
    ws: *WorktreeSession,
    call: *c.ToolCall,
    action: WorktreeSession.ExitAction,
    active_path: []const u8,
    cont: c.ToolCont,

    fn onExit(ctx: *anyopaque, rt: *c.Runtime, out: WorktreeSession.ExitOutcome) void {
        const p: *Pending = @ptrCast(@alignCast(ctx));
        const a = p.call.arena;
        const result: c.ToolResult = switch (out) {
            .kept => |r| formatKept(a, r) catch Host.failure(a, "Out of memory", true),
            .removed => |r| formatRemoved(a, r) catch Host.failure(a, "Out of memory", true),
            .partial => |r| formatPartial(a, r) catch Host.failure(a, "Out of memory", true),
            .refused => |msg| .{ .content = .{ .string = a.dupe(u8, msg) catch msg } },
            .no_active => |msg| blk: {
                const dup = a.dupe(u8, msg) catch msg;
                break :blk model_errors.xmlFailure(a, dup, dup, true) catch Host.failure(a, dup, true);
            },
            .failed => |msg| blk: {
                const verb: []const u8 = if (p.action == .remove) "remove" else "exit";
                const text = std.fmt.allocPrint(a, "Failed to {s} worktree at {s}: {s}. The session remains in the worktree so it can be inspected or retried.", .{ verb, p.active_path, msg }) catch msg;
                break :blk model_errors.xmlFailure(a, text, text, true) catch Host.failure(a, text, true);
            },
        };
        const cont = p.cont;
        p.ws.gpa.destroy(p);
        cont.func(cont.ctx, rt, &result);
    }
};

fn formatKept(a: Allocator, r: anytype) Allocator.Error!c.ToolResult {
    var msg: std.ArrayList(u8) = .empty;
    try msg.print(a, "Exited worktree. Your work is preserved at {s}", .{r.worktree_path});
    if (r.branch) |b| if (b.len > 0) try msg.print(a, " on branch {s}", .{b});
    try msg.print(a, ". Session is now back in {s}.", .{r.original_cwd});
    var structured = try json.object(a, .{
        .action = "keep",
        .originalCwd = r.original_cwd,
        .worktreePath = r.worktree_path,
        .message = msg.items,
    });
    if (r.branch) |b| try json.put(a, &structured, "worktreeBranch", .{ .string = b });
    return .{
        .content = .{ .string = msg.items },
        .structured = structured,
        .followup = try exitEnvNote(a, r.before_cwd, r.original_cwd, r.before_is_git, r.after_is_git),
    };
}

fn formatRemoved(a: Allocator, r: anytype) Allocator.Error!c.ToolResult {
    const msg = try std.fmt.allocPrint(a, "Exited and removed worktree at {s}. Session is now back in {s}.", .{ r.worktree_path, r.original_cwd });
    var structured = try json.object(a, .{
        .action = "remove",
        .originalCwd = r.original_cwd,
        .worktreePath = r.worktree_path,
        .message = msg,
    });
    if (r.branch) |b| try json.put(a, &structured, "worktreeBranch", .{ .string = b });
    return .{
        .content = .{ .string = msg },
        .structured = structured,
        .followup = try exitEnvNote(a, r.before_cwd, r.original_cwd, r.before_is_git, r.after_is_git),
    };
}

fn formatPartial(a: Allocator, r: anytype) Allocator.Error!c.ToolResult {
    var msg: std.ArrayList(u8) = .empty;
    if (r.action == .keep) {
        try msg.print(a, "Exited worktree. Your work is preserved at {s}", .{r.worktree_path});
        if (r.branch) |b| if (b.len > 0) try msg.print(a, " on branch {s}", .{b});
        try msg.appendSlice(a, ". Cleanup incomplete; the checkout may require attention.");
        if (r.message.len > 0) try msg.print(a, " {s}", .{r.message});
        try msg.print(a, " Session is now back in {s}.", .{r.original_cwd});
    } else if (r.checkout_removed) {
        try msg.print(a, "Exited and removed worktree at {s}, but cleanup is incomplete.", .{r.worktree_path});
        if (r.message.len > 0) try msg.print(a, " {s}", .{r.message});
        try msg.print(a, " Session is now back in {s}.", .{r.original_cwd});
    } else {
        try msg.print(a, "Exited worktree. Cleanup incomplete; the checkout may remain at {s}.", .{r.worktree_path});
        if (r.message.len > 0) try msg.print(a, " {s}", .{r.message});
        try msg.print(a, " Session is now back in {s}.", .{r.original_cwd});
    }
    var structured = try json.object(a, .{
        .action = @as([]const u8, @tagName(r.action)),
        .originalCwd = r.original_cwd,
        .worktreePath = r.worktree_path,
        .cleanup = .{ .status = "partial", .message = r.message },
        .message = msg.items,
    });
    if (r.branch) |b| try json.put(a, &structured, "worktreeBranch", .{ .string = b });
    return .{
        .content = .{ .string = msg.items },
        .structured = structured,
        .followup = try exitEnvNote(a, r.before_cwd, r.original_cwd, r.before_is_git, r.after_is_git),
    };
}

fn exitEnvNote(a: Allocator, before_cwd: []const u8, after_cwd: []const u8, before_is_git: bool, after_is_git: bool) Allocator.Error![]const c.Message {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<system-reminder>\n# Environment update");
    if (!std.mem.eql(u8, before_cwd, after_cwd)) {
        try out.print(a, "\n- Primary working directory: {s} (was {s})", .{ after_cwd, before_cwd });
    }
    try out.appendSlice(a, "\n- The primary working directory is no longer a git worktree.");
    if (before_is_git != after_is_git) {
        try out.print(a, "\n- Is a git repository: {} (was {})", .{ after_is_git, before_is_git });
    }
    try out.appendSlice(a, "\n</system-reminder>");
    const blocks = try a.dupe(c.Block, &.{.{ .text = .{ .text = out.items } }});
    return a.dupe(c.Message, &.{.{ .role = .user, .blocks = blocks }});
}

fn finishNow(rt: *c.Runtime, cont: c.ToolCont, res: c.ToolResult) void {
    const Box = struct {
        rt: *c.Runtime,
        cont: c.ToolCont,
        res: c.ToolResult,
        fn on(ctx: ?*anyopaque, r: *c.Runtime, _: c.Runtime.Result) void {
            const b: *@This() = @ptrCast(@alignCast(ctx.?));
            b.cont.func(b.cont.ctx, r, &b.res);
            b.rt.gpa.destroy(b);
        }
    };
    const b = rt.gpa.create(Box) catch {
        var r = res;
        cont.func(cont.ctx, rt, &r);
        return;
    };
    b.* = .{ .rt = rt, .cont = cont, .res = res };
    rt.complete(.{ .ctx = b, .func = Box.on }, .{});
}

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const ws: *WorktreeSession = @ptrCast(@alignCast(ptr));
    const a = call.arena;
    if (call.scope.agent_id != null) {
        return finishNow(ws.rt, cont, Host.failure(a, "ExitWorktree can only be used in the main session.", false));
    }

    const raw_action = json.str(call.input, "action");
    const action: WorktreeSession.ExitAction = if (std.mem.eql(u8, raw_action, "remove")) .remove else .keep;
    const discard = json.boolean(call.input, "discard_changes");
    const active_path = if (ws.activeState()) |s| s.path else "";

    const p = ws.gpa.create(Pending) catch return finishNow(ws.rt, cont, Host.failure(a, "Out of memory", true));
    p.* = .{ .ws = ws, .call = call, .action = action, .active_path = active_path, .cont = cont };
    ws.exit(action, discard, .{ .ctx = p, .func = Pending.onExit }) catch {
        ws.gpa.destroy(p);
        finishNow(ws.rt, cont, Host.failure(a, "Out of memory", true));
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "exit_worktree: validation rules match QC" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scope: c.Scope = undefined;
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "ExitWorktree", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };
    var dummy: u8 = 0;

    try testing.expectEqualStrings("Action must be either \"keep\" or \"remove\".", validate(&dummy, &call).?);
    call.input = try json.object(a, .{ .action = "delete" });
    try testing.expectEqualStrings("Action must be either \"keep\" or \"remove\".", validate(&dummy, &call).?);
    call.input = try json.object(a, .{ .action = "keep" });
    try testing.expect(validate(&dummy, &call) == null);
    call.input = try json.object(a, .{ .action = "remove", .discard_changes = true });
    try testing.expect(validate(&dummy, &call) == null);
}
