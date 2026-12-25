//! The goal tools: GetGoal, CreateGoal, and UpdateGoal.
//! Follows QC `packages/core/src/tools/goalTools.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const time = @import("../base/time.zig");
const c = @import("../runtime/contracts.zig");
const Host = @import("Host.zig");
const goal_types = @import("../goal/types.zig");
const Manager = @import("../goal/Manager.zig").Manager;
const Allocator = std.mem.Allocator;

pub const GoalTools = struct {
    rt: *c.Runtime,
    manager: *Manager,

    pub fn getTool(t: *GoalTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{
            .ptr = t,
            .spec = try Host.spec(arena, "GetGoal"),
            .vtable = &get_vtable,
            .title = "Get Goal",
        };
    }

    pub fn createTool(t: *GoalTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{
            .ptr = t,
            .spec = try Host.spec(arena, "CreateGoal"),
            .vtable = &create_vtable,
            .title = "Create Goal",
        };
    }

    pub fn updateTool(t: *GoalTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{
            .ptr = t,
            .spec = try Host.spec(arena, "UpdateGoal"),
            .vtable = &update_vtable,
            .title = "Update Goal",
        };
    }
};

fn of(ptr: *anyopaque) *GoalTools {
    return @ptrCast(@alignCast(ptr));
}

fn noValidate(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
    return null;
}

fn refuseSubagent(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    if (call.scope.agent_id != null) return "Goal tools are only available in the main conversation.";
    return null;
}

// ---- GetGoal ----------------------------------------------------------------

const get_vtable: c.Tool.VTable = .{
    .traits = getTraits,
    .validate = noValidate,
    .refuse = refuseSubagent,
    .permission_target = getPermission,
    .run = runGet,
};

fn getTraits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = true, .concurrency_safe = true };
}

fn getPermission(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "GetGoal", .kind = .none, .default = .allow };
}

fn runGet(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const t = of(ptr);
    const res = executeGet(t, call) catch Host.failure(call.arena, "Out of memory", false);
    cont.func(cont.ctx, t.rt, &res);
}

fn executeGet(t: *GoalTools, call: *c.ToolCall) Allocator.Error!c.ToolResult {
    const a = call.arena;
    t.manager.refresh();
    const goal = (try t.manager.getGoal(a)) orelse {
        return .{ .content = .{ .string = "No active goal." } };
    };
    const rem: ?u64 = goal_types.remainingTurns(goal);
    var obj = json.emptyObject();
    try json.put(a, &obj, "objective", .{ .string = goal.objective });
    try json.put(a, &obj, "status", .{ .string = goal.status.wireName() });
    try json.put(a, &obj, "turns_used", .{ .integer = @intCast(goal.turns_used) });
    try json.put(a, &obj, "max_turns", if (goal.max_turns) |mt| .{ .integer = mt } else .null);
    try json.put(a, &obj, "remaining_turns", if (rem) |r| .{ .integer = @intCast(r) } else .null);
    try json.put(a, &obj, "time_used_seconds", .{ .integer = @intCast(goal.time_used_seconds) });
    return .{ .content = .{ .string = try json.stringifyOpts(a, obj, .{ .sort_keys = false }) } };
}

// ---- CreateGoal -------------------------------------------------------------

const create_vtable: c.Tool.VTable = .{
    .traits = editTraits,
    .validate = noValidate,
    .refuse = refuseSubagent,
    .permission_target = createPermission,
    .run = runCreate,
};

fn editTraits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = false };
}

fn createPermission(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "CreateGoal", .kind = .none, .default = .allow };
}

fn runCreate(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const t = of(ptr);
    const res = executeCreate(t, call) catch Host.failure(call.arena, "Out of memory", false);
    cont.func(cont.ctx, t.rt, &res);
}

fn executeCreate(t: *GoalTools, call: *c.ToolCall) Allocator.Error!c.ToolResult {
    const a = call.arena;
    t.manager.refresh();
    const existing = try t.manager.getGoal(a);
    if (existing) |g| {
        if (g.status != .complete) {
            return Host.failure(a, "cannot create a new goal because this thread already has a goal", true);
        }
    }

    const objective = json.str(call.input, "objective");
    if (goal_types.validateObjective(objective)) |why| {
        return Host.failure(a, why, true);
    }

    const max_turns: ?i64 = if (json.get(call.input, "max_turns")) |v| switch (v) {
        .integer => |n| n,
        .float => |f| blk: {
            const bound = @as(f64, @floatFromInt(goal_types.max_safe_integer));
            if (std.math.isFinite(f) and f == @trunc(f) and f >= -bound and f <= bound) break :blk @intFromFloat(f);
            const why = try std.fmt.allocPrint(a, "Goal maxTurns must be a positive safe integer or -1, received {d}.", .{f});
            return Host.failure(a, why, true);
        },
        else => null,
    } else null;
    if (max_turns) |mt| {
        if (try goal_types.validateMaxTurns(a, mt)) |why| {
            return Host.failure(a, why, true);
        }
    }

    if (existing) |g| {
        if (g.status == .complete) _ = t.manager.clearGoal("completed");
    }

    const goal = switch (try t.manager.setGoal(a, .{
        .objective = objective,
        .status = .active,
        .max_turns = max_turns,
    })) {
        .ok => |g| g,
        .err => |why| return Host.failure(a, why, true),
    };

    const note = if (goal.max_turns) |mt|
        (if (goal_types.isUnlimitedTurns(mt)) "unlimited" else "the goal is force-paused automatically once max_turns is reached")
    else
        "the goal is force-paused automatically once max_turns is reached";

    var obj = json.emptyObject();
    try json.put(a, &obj, "id", .{ .string = goal.id });
    try json.put(a, &obj, "objective", .{ .string = goal.objective });
    try json.put(a, &obj, "status", .{ .string = goal.status.wireName() });
    try json.put(a, &obj, "turns_used", .{ .integer = @intCast(goal.turns_used) });
    try json.put(a, &obj, "max_turns", if (goal.max_turns) |mt| .{ .integer = mt } else .null);
    try json.put(a, &obj, "turn_limit_note", .{ .string = note });
    try json.put(a, &obj, "current_time", .{ .string = try time.iso(a, t.manager.nowMs()) });
    return .{ .content = .{ .string = try json.stringifyOpts(a, obj, .{ .sort_keys = false }) } };
}

// ---- UpdateGoal -------------------------------------------------------------

const update_vtable: c.Tool.VTable = .{
    .traits = editTraits,
    .validate = noValidate,
    .refuse = refuseSubagent,
    .permission_target = updatePermission,
    .run = runUpdate,
};

fn updatePermission(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "UpdateGoal", .kind = .none, .default = .allow };
}

fn runUpdate(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const t = of(ptr);
    const res = executeUpdate(t, call) catch Host.failure(call.arena, "Out of memory", false);
    cont.func(cont.ctx, t.rt, &res);
}

fn executeUpdate(t: *GoalTools, call: *c.ToolCall) Allocator.Error!c.ToolResult {
    const a = call.arena;
    t.manager.refresh();
    const goal = (try t.manager.getGoal(a)) orelse {
        return Host.failure(a, "No active goal to update.", true);
    };
    const status = json.str(call.input, "status");
    if (std.mem.eql(u8, status, "blocked")) {
        if (!t.manager.markBlocked()) {
            return Host.failure(a, "Goal is not in active state and cannot be marked blocked.", true);
        }
        var obj = json.emptyObject();
        try json.put(a, &obj, "id", .{ .string = goal.id });
        try json.put(a, &obj, "status", .{ .string = "blocked" });
        try json.put(a, &obj, "note", .{ .string = "The goal loop is halted. Report the blocker to the user and stop; the user can revive the goal with /goal resume." });
        return .{ .content = .{ .string = try json.stringifyOpts(a, obj, .{ .sort_keys = false }) } };
    }
    if (!std.mem.eql(u8, status, "complete")) {
        return Host.failure(a, "Only \"complete\" or \"blocked\" status is allowed.", true);
    }
    switch (try t.manager.setGoal(a, .{ .status = .complete })) {
        .ok => {},
        .err => |why| return Host.failure(a, why, true),
    }
    const report = try completionReport(a, goal);
    var obj = json.emptyObject();
    try json.put(a, &obj, "id", .{ .string = goal.id });
    try json.put(a, &obj, "status", .{ .string = "complete" });
    try json.put(a, &obj, "completion_report", if (report) |r| .{ .string = r } else .null);
    return .{ .content = .{ .string = try json.stringifyOpts(a, obj, .{ .sort_keys = false }) } };
}

fn completionReport(a: Allocator, goal: goal_types.Goal) Allocator.Error!?[]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    if (goal.max_turns) |mt| {
        if (goal_types.isUnlimitedTurns(mt)) {
            try parts.append(a, try std.fmt.allocPrint(a, "turns used: {d} of unlimited", .{goal.turns_used}));
        } else {
            try parts.append(a, try std.fmt.allocPrint(a, "turns used: {d} of {d}", .{ goal.turns_used, mt }));
        }
    } else {
        try parts.append(a, try std.fmt.allocPrint(a, "turns used: {d}", .{goal.turns_used}));
    }
    if (goal.time_used_seconds > 0) {
        try parts.append(a, try std.fmt.allocPrint(a, "time used: {d} seconds", .{goal.time_used_seconds}));
    }
    if (parts.items.len == 0) return null;
    return try std.fmt.allocPrint(a, "Goal achieved. Report final usage to the user: {s}.", .{try std.mem.join(a, "; ", parts.items)});
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "goal tools: create, get, duplicate refusal, blocked, complete, and recreate" {
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const mgr = try Manager.init(testing.allocator, env.rt, "s-tools", null);
    defer mgr.deinit();
    mgr.test_now_ms = 1_700_000_000_000;

    var tools: GoalTools = .{ .rt = env.rt, .manager = mgr };
    const get_t = try tools.getTool(a);
    const create_t = try tools.createTool(a);
    const update_t = try tools.updateTool(a);

    const view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(env.rt, .{ .session_id = "s-tools", .cwd = "/w", .tools = &view });
    defer scope.release();

    const runOne = struct {
        fn runOne(al: Allocator, sc: *c.Scope, tool: c.Tool, raw_json: []const u8) !c.ToolResult {
            var call: c.ToolCall = .{
                .scope = sc,
                .id = "c1",
                .name = tool.spec.name,
                .input = try json.parse(al, raw_json),
                .message_uuid = undefined,
                .arena = al,
                .cancel = &sc.cancel,
            };
            const Cap = struct {
                res: ?c.ToolResult = null,
                fn on(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
                    @as(*@This(), @ptrCast(@alignCast(ctx))).res = r.?.*;
                }
            };
            var cap: Cap = .{};
            tool.vtable.run(tool.ptr, &call, .{ .ctx = &cap, .func = Cap.on });
            return cap.res.?;
        }
    }.runOne;

    // Empty state.
    const r0 = try runOne(a, scope, get_t, "{}");
    try testing.expect(!r0.is_error);
    try testing.expectEqualStrings("No active goal.", r0.content.string);

    const upd0 = try runOne(a, scope, update_t, "{\"status\":\"complete\"}");
    try testing.expect(upd0.is_error);
    try testing.expectEqualStrings("Error: No active goal to update.", upd0.content.string);

    // Invalid objective / max_turns.
    const bad_obj = try runOne(a, scope, create_t, "{\"objective\":\"   \"}");
    try testing.expect(bad_obj.is_error);
    try testing.expectEqualStrings("Error: Goal objective must be a non-empty string.", bad_obj.content.string);

    const bad_turns = try runOne(a, scope, create_t, "{\"objective\":\"x\",\"max_turns\":0}");
    try testing.expect(bad_turns.is_error);
    try testing.expectEqualStrings("Error: Goal maxTurns must be a positive safe integer or -1, received 0.", bad_turns.content.string);

    // Create goal with explicit max_turns.
    const c1 = try runOne(a, scope, create_t, "{\"objective\":\"Ship goal tools\",\"max_turns\":5}");
    try testing.expect(!c1.is_error);
    const c1_val = try json.parse(a, c1.content.string);
    try testing.expectEqualStrings("Ship goal tools", json.str(c1_val, "objective"));
    try testing.expectEqualStrings("active", json.str(c1_val, "status"));
    try testing.expectEqual(@as(i64, 5), json.int(c1_val, "max_turns"));
    try testing.expectEqualStrings("the goal is force-paused automatically once max_turns is reached", json.str(c1_val, "turn_limit_note"));

    // Duplicate create fails while active.
    const dup = try runOne(a, scope, create_t, "{\"objective\":\"Another\"}");
    try testing.expect(dup.is_error);
    try testing.expectEqualStrings("Error: cannot create a new goal because this thread already has a goal", dup.content.string);

    // GetGoal reflects live elapsed time and remaining turns.
    mgr.test_now_ms = 1_700_000_007_000;
    const g1 = try runOne(a, scope, get_t, "{}");
    const g1_val = try json.parse(a, g1.content.string);
    try testing.expectEqual(@as(i64, 5), json.int(g1_val, "remaining_turns"));
    try testing.expectEqual(@as(i64, 7), json.int(g1_val, "time_used_seconds"));

    // Mark blocked, then cannot mark blocked twice.
    const b1 = try runOne(a, scope, update_t, "{\"status\":\"blocked\"}");
    try testing.expect(!b1.is_error);
    try testing.expect(std.mem.find(u8, b1.content.string, "\"status\":\"blocked\"") != null);
    const b2 = try runOne(a, scope, update_t, "{\"status\":\"blocked\"}");
    try testing.expect(b2.is_error);
    try testing.expectEqualStrings("Error: Goal is not in active state and cannot be marked blocked.", b2.content.string);

    // Duplicate create still fails while blocked.
    try testing.expect((try runOne(a, scope, create_t, "{\"objective\":\"Another\"}")).is_error);

    // Complete works from blocked too; invalid CreateGoal preserves the completed goal before valid CreateGoal replaces it.
    const done = try runOne(a, scope, update_t, "{\"status\":\"complete\"}");
    try testing.expect(!done.is_error);
    try testing.expect(std.mem.find(u8, done.content.string, "turns used: 0 of 5; time used: 7 seconds") != null);

    const bad_recreate = try runOne(a, scope, create_t, "{\"objective\":\"   \"}");
    try testing.expect(bad_recreate.is_error);
    try testing.expect((try mgr.getGoal(a)).?.status == .complete);

    const huge_turns = try runOne(a, scope, create_t, "{\"objective\":\"Huge\",\"max_turns\":1e20}");
    try testing.expect(huge_turns.is_error);
    try testing.expect((try mgr.getGoal(a)).?.status == .complete);

    const c2 = try runOne(a, scope, create_t, "{\"objective\":\"Unlimited goal\",\"max_turns\":-1}");
    try testing.expect(!c2.is_error);
    const c2_val = try json.parse(a, c2.content.string);
    try testing.expectEqualStrings("unlimited", json.str(c2_val, "turn_limit_note"));

    // Subagent scope is refused at defense-in-depth layer.
    const child = try @import("../runtime/Scope.zig").create(env.rt, .{ .session_id = "s-tools", .agent_id = "a1", .cwd = "/w", .tools = &view, .parent = scope });
    defer child.release();
    var child_call: c.ToolCall = .{ .scope = child, .id = "c2", .name = "GetGoal", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &child.cancel };
    try testing.expect(get_t.vtable.refuse.?(get_t.ptr, &child_call) != null);
}
