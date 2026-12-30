//! The EnterWorktree tool: creates an isolated git worktree (or runs a
//! configured WorktreeCreate hook), or attaches to an existing registered git
//! worktree, and switches the main session into it. Follows QC
//! `tools/enter-worktree.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const worktree = @import("../agent/worktree.zig");
const WorktreeSession = @import("../session/worktree_session.zig").WorktreeSession;
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const Allocator = std.mem.Allocator;

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .format_validation_error = formatValidationError,
    .permission_target = permissionTarget,
    .run = run,
};

pub fn tool(arena: Allocator, ws: *WorktreeSession) Allocator.Error!c.Tool {
    return .{ .ptr = ws, .spec = try Host.spec(arena, "EnterWorktree"), .vtable = &vtable };
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = false };
}

fn validate(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    const name_val = json.get(call.input, "name");
    const path_val = json.get(call.input, "path");
    const has_name = name_val != null and name_val.? != .null;
    const has_path = path_val != null and path_val.? != .null;
    if (has_name and has_path) {
        return "Provide at most one of name or path, not both.";
    }
    if (has_path) {
        const raw_path = json.str(call.input, "path");
        if (util.trimSpace(raw_path).len == 0) return "Worktree path must not be empty.";
    }
    if (has_name) {
        const raw_name = json.str(call.input, "name");
        if (raw_name.len > 0) {
            if (worktree.slugProblem(call.arena, raw_name) catch "Invalid worktree name.") |why| return why;
        }
    }
    return null;
}

fn formatValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    const a = call.arena;
    if (detail.issue != null) return model_errors.formatSchemaValidationError(a, "EnterWorktree", call.input, detail);
    const has_name = json.get(call.input, "name") != null and json.get(call.input, "name").? != .null;
    const has_path = json.get(call.input, "path") != null and json.get(call.input, "path").? != .null;
    if (has_name and has_path) {
        return try model_errors.formatStructuredInputError(a, try json.object(a, .{
            .code = "custom",
            .path = json.emptyArray(a),
            .message = "Provide at most one of `name` or `path`, not both.",
        }));
    }
    var path_arr = json.emptyArray(a);
    try json.push(&path_arr, .{ .string = if (has_path) "path" else "name" });
    return try model_errors.formatStructuredInputError(a, try json.object(a, .{
        .code = "custom",
        .message = detail.message,
        .path = path_arr,
    }));
}

fn permissionTarget(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "EnterWorktree", .kind = .none, .default = .allow };
}

const Pending = struct {
    ws: *WorktreeSession,
    call: *c.ToolCall,
    cont: c.ToolCont,

    fn onEnter(ctx: *anyopaque, rt: *c.Runtime, out: WorktreeSession.EnterOutcome) void {
        const p: *Pending = @ptrCast(@alignCast(ctx));
        const a = p.call.arena;
        const result: c.ToolResult = switch (out) {
            .ok => |r| formatOk(a, r) catch Host.failure(a, "Out of memory", true),
            .err => |msg| blk: {
                const dup = a.dupe(u8, msg) catch msg;
                break :blk model_errors.rawFailure(a, dup, dup, true);
            },
            .not_git_repo => |msg| blk: {
                const dup = a.dupe(u8, msg) catch msg;
                break :blk model_errors.xmlFailure(a, "Cannot enter worktree: the current directory is not in a git repository.", dup, true) catch model_errors.rawFailure(a, dup, dup, true);
            },
        };
        const cont = p.cont;
        p.ws.gpa.destroy(p);
        cont.func(cont.ctx, rt, &result);
    }
};

fn formatOk(a: Allocator, r: anytype) Allocator.Error!c.ToolResult {
    const s = r.active;
    var msg: std.ArrayList(u8) = .empty;
    const action: []const u8 = if (s.entered_existing) "Entered" else "Created";
    try msg.print(a, "{s} worktree at {s}", .{ action, s.path });
    if (s.worktree_branch) |b| if (b.len > 0) try msg.print(a, " on branch {s}", .{b});
    if (s.hook_based) try msg.appendSlice(a, " (hook-based)");
    if (!s.entered_existing and !r.created) try msg.appendSlice(a, " (resumed existing worktree)");
    try msg.appendSlice(a, ".\n\nThe session is now working in the worktree. ");
    if (s.lifecycle != .owner) {
        if (s.entered_existing) {
            try msg.appendSlice(a, "This session entered an existing worktree and will never remove it. ");
        } else {
            try msg.appendSlice(a, "Lifecycle ownership could not be verified, so this session is attached and will never remove the worktree. ");
        }
    }
    if (s.lifecycle == .owner) {
        try msg.appendSlice(a, "Use ExitWorktree to leave mid-session, or exit the session to choose whether to keep or remove it.");
    } else {
        try msg.appendSlice(a, "Use ExitWorktree with action \"keep\" to return to the original directory, or exit the CLI normally to leave the worktree untouched.");
    }
    if (r.previous_path) |prev| {
        try msg.print(a, " The previous worktree is preserved at {s}.", .{prev});
    }
    if (r.warning) |w| if (w.len > 0) {
        try msg.print(a, "\n\nWarning: {s}", .{w});
    };

    var structured = try json.object(a, .{
        .worktreePath = s.path,
        .message = msg.items,
    });
    if (s.worktree_branch) |b| try json.put(a, &structured, "worktreeBranch", .{ .string = b });
    return .{
        .content = .{ .string = msg.items },
        .structured = structured,
        .followup = try envUpdateNote(a, r.before_cwd, s.worktree_cwd, !r.was_in_worktree, r.before_is_git, r.after_is_git),
    };
}

const worktree_notice = "This is a git worktree — an isolated copy of the repository. Run all commands from this directory. Do NOT `cd` to the original repository root.";

fn envUpdateNote(a: Allocator, before_cwd: []const u8, after_cwd: []const u8, entered_worktree: bool, before_is_git: bool, after_is_git: bool) Allocator.Error![]const c.Message {
    const moved = !std.mem.eql(u8, before_cwd, after_cwd);
    const git_changed = before_is_git != after_is_git;
    if (!moved and !entered_worktree and !git_changed) return &.{};
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<system-reminder>\n# Environment update");
    if (moved) try out.print(a, "\n- Primary working directory: {s} (was {s})", .{ after_cwd, before_cwd });
    if (entered_worktree) try out.print(a, "\n- {s}", .{worktree_notice});
    if (git_changed) try out.print(a, "\n- Is a git repository: {} (was {})", .{ after_is_git, before_is_git });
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
        return finishNow(ws.rt, cont, Host.failure(a, "EnterWorktree can only be used in the main session. Use the Agent tool with isolation: \"worktree\" to run a subagent in an isolated worktree.", false));
    }

    const raw_path = util.trimSpace(json.str(call.input, "path"));
    if (ws.activeState() != null and raw_path.len == 0) {
        return finishNow(ws.rt, cont, .{
            .content = .{ .string = "Already in a worktree session. Pass path to switch into another existing worktree, or use ExitWorktree to leave first." },
        });
    }

    const req: WorktreeSession.EnterRequest = if (raw_path.len > 0)
        .{ .attach = raw_path }
    else blk: {
        const raw_name = util.trimSpace(json.str(call.input, "name"));
        const slug = if (raw_name.len > 0)
            raw_name
        else
            worktree.randomSlug(a, ws.rt.io) catch return finishNow(ws.rt, cont, Host.failure(a, "Out of memory", true));
        if (worktree.slugProblem(a, slug) catch null) |why| {
            const text = std.fmt.allocPrint(a, "Invalid worktree name: {s}", .{why}) catch why;
            return finishNow(ws.rt, cont, model_errors.rawFailure(a, text, text, true));
        }
        break :blk .{ .create = .{ .slug = slug } };
    };

    const p = ws.gpa.create(Pending) catch return finishNow(ws.rt, cont, Host.failure(a, "Out of memory", true));
    p.* = .{ .ws = ws, .call = call, .cont = cont };
    ws.enter(req, call.cancel, .{ .ctx = p, .func = Pending.onEnter }) catch {
        ws.gpa.destroy(p);
        finishNow(ws.rt, cont, Host.failure(a, "Out of memory", true));
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "enter_worktree: validation rules match QC" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scope: c.Scope = undefined;
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "EnterWorktree", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };
    var dummy: u8 = 0;

    // Empty object is valid (generates random slug).
    try testing.expect(validate(&dummy, &call) == null);

    // Mutually exclusive name & path.
    call.input = try json.object(a, .{ .name = "feat", .path = "/tmp/wt" });
    try testing.expectEqualStrings("Provide at most one of name or path, not both.", validate(&dummy, &call).?);

    // Blank path rejected.
    call.input = try json.object(a, .{ .path = "   " });
    try testing.expectEqualStrings("Worktree path must not be empty.", validate(&dummy, &call).?);

    // Invalid slug segments rejected.
    call.input = try json.object(a, .{ .name = "../escape" });
    try testing.expect(std.mem.find(u8, validate(&dummy, &call).?, "must not contain") != null);

    call.input = try json.object(a, .{ .name = "bad name!" });
    try testing.expect(std.mem.find(u8, validate(&dummy, &call).?, "each \"/\"-separated segment") != null);

    // Nested valid slug accepted.
    call.input = try json.object(a, .{ .name = "user/feature-1.0_x" });
    try testing.expect(validate(&dummy, &call) == null);
}
