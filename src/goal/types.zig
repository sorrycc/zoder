//! Data types and validation helpers for the Goal system.
//! Follows QC `packages/core/src/goal/types.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Explicit sentinel for a Goal whose interaction turns are not capped.
pub const unlimited_turns: i64 = -1;

/// Default safety ceiling written into new goals when `max_turns` is omitted.
pub const default_max_turns: i64 = 100;

/// JavaScript `Number.MAX_SAFE_INTEGER`.
pub const max_safe_integer: i64 = 9_007_199_254_740_991;

pub const GoalStatus = enum {
    active,
    paused,
    blocked,
    usage_limited,
    budget_limited,
    complete,

    pub fn wireName(s: GoalStatus) []const u8 {
        return @tagName(s);
    }

    pub fn fromWire(raw: []const u8) ?GoalStatus {
        return std.meta.stringToEnum(GoalStatus, raw);
    }
};

pub const Goal = struct {
    id: []const u8,
    objective: []const u8,
    status: GoalStatus,
    max_turns: ?i64 = null,
    turns_used: u64 = 0,
    time_used_seconds: u64 = 0,
    created_at: i64 = 0,
    updated_at: i64 = 0,
    /// Optional QC fields preserved losslessly across load/save.
    plan_was_active: ?bool = null,
    credits_budget: ?f64 = null,
    credits_used: ?f64 = null,
    custom_context: ?json.Value = null,

    pub fn clone(g: Goal, a: Allocator) Allocator.Error!Goal {
        return .{
            .id = try a.dupe(u8, g.id),
            .objective = try a.dupe(u8, g.objective),
            .status = g.status,
            .max_turns = g.max_turns,
            .turns_used = g.turns_used,
            .time_used_seconds = g.time_used_seconds,
            .created_at = g.created_at,
            .updated_at = g.updated_at,
            .plan_was_active = g.plan_was_active,
            .credits_budget = g.credits_budget,
            .credits_used = g.credits_used,
            .custom_context = if (g.custom_context) |v| try json.clone(a, v) else null,
        };
    }
};

pub const GoalEvent = union(enum) {
    updated: struct {
        goal: Goal,
        reason: ?[]const u8 = null,
    },
    cleared: struct {
        goal_id: []const u8,
        reason: ?[]const u8 = null,
    },
};

/// Projects a Goal into the SDK wire snapshot shape (`SDKGoalSnapshot`).
pub fn snapshotJson(a: Allocator, g: Goal) Allocator.Error!json.Value {
    var obj = json.emptyObject();
    try json.put(a, &obj, "id", .{ .string = g.id });
    try json.put(a, &obj, "objective", .{ .string = g.objective });
    try json.put(a, &obj, "status", .{ .string = g.status.wireName() });
    try json.put(a, &obj, "turns_used", .{ .integer = @intCast(g.turns_used) });
    if (g.max_turns) |mt| try json.put(a, &obj, "max_turns", .{ .integer = mt });
    try json.put(a, &obj, "time_used_seconds", .{ .integer = @intCast(g.time_used_seconds) });
    if (g.credits_budget) |cb| try json.put(a, &obj, "credits_budget", numberValue(cb));
    if (g.credits_used) |cu| try json.put(a, &obj, "credits_used", numberValue(cu));
    try json.put(a, &obj, "created_at", .{ .integer = g.created_at });
    try json.put(a, &obj, "updated_at", .{ .integer = g.updated_at });
    return obj;
}

fn numberValue(n: f64) json.Value {
    const bound = @as(f64, @floatFromInt(max_safe_integer));
    if (std.math.isFinite(n) and n == @trunc(n) and n >= -bound and n <= bound) {
        return .{ .integer = @intFromFloat(n) };
    }
    return .{ .float = n };
}

pub fn isUnlimitedTurns(max_turns: i64) bool {
    return max_turns == unlimited_turns;
}

pub fn hasReachedTurnLimit(turns_used: u64, max_turns: i64) bool {
    if (isUnlimitedTurns(max_turns)) return false;
    if (max_turns <= 0) return true;
    return turns_used >= @as(u64, @intCast(max_turns));
}

pub fn remainingTurns(goal: Goal) ?u64 {
    const max = goal.max_turns orelse return null;
    if (isUnlimitedTurns(max)) return null;
    if (max <= 0) return 0;
    const cap: u64 = @intCast(max);
    return if (goal.turns_used >= cap) 0 else cap - goal.turns_used;
}

/// Validates that an objective is non-empty after trimming.
pub fn validateObjective(objective: []const u8) ?[]const u8 {
    if (util.trimSpace(objective).len == 0) {
        return "Goal objective must be a non-empty string.";
    }
    return null;
}

/// Validates that `max_turns` is a positive safe integer or -1.
pub fn validateMaxTurns(a: Allocator, max_turns: i64) Allocator.Error!?[]const u8 {
    if (max_turns == unlimited_turns) return null;
    if (max_turns <= 0 or max_turns > max_safe_integer) {
        return try std.fmt.allocPrint(a, "Goal maxTurns must be a positive safe integer or -1, received {d}.", .{max_turns});
    }
    return null;
}

/// Validates that `credits_budget` is a positive finite number.
pub fn validateCreditsBudget(a: Allocator, credits_budget: f64) Allocator.Error!?[]const u8 {
    if (!std.math.isFinite(credits_budget) or credits_budget <= 0) {
        return try std.fmt.allocPrint(a, "Goal creditsBudget must be a positive number, received {d}.", .{credits_budget});
    }
    return null;
}

/// Generates `<timestamp_ms>-<6 hex chars>`, matching QC `generateGoalId()`.
pub fn generateGoalId(a: Allocator, io: Io, now_ms: i64) Allocator.Error![]const u8 {
    var rnd: [3]u8 = undefined;
    io.random(&rnd);
    const hex = std.fmt.bytesToHex(rnd, .lower);
    return std.fmt.allocPrint(a, "{d}-{s}", .{ now_ms, hex });
}

/// Matches QC `GoalStorage.ts` `sanitizeSessionId`.
pub fn sanitizeSessionId(a: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
    const out = try a.alloc(u8, session_id.len);
    for (session_id, 0..) |ch, i| {
        out[i] = if (std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-') ch else '_';
    }
    return out;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "goal types: validation and turn limits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(validateObjective("ship it") == null);
    try testing.expectEqualStrings("Goal objective must be a non-empty string.", validateObjective("").?);
    try testing.expectEqualStrings("Goal objective must be a non-empty string.", validateObjective("  \n\t ").?);

    try testing.expect(try validateMaxTurns(a, -1) == null);
    try testing.expect(try validateMaxTurns(a, 1) == null);
    try testing.expect(try validateMaxTurns(a, 100) == null);
    try testing.expectEqualStrings("Goal maxTurns must be a positive safe integer or -1, received 0.", (try validateMaxTurns(a, 0)).?);
    try testing.expectEqualStrings("Goal maxTurns must be a positive safe integer or -1, received -2.", (try validateMaxTurns(a, -2)).?);

    try testing.expect(isUnlimitedTurns(-1));
    try testing.expect(!isUnlimitedTurns(10));
    try testing.expect(!hasReachedTurnLimit(999, -1));
    try testing.expect(!hasReachedTurnLimit(9, 10));
    try testing.expect(hasReachedTurnLimit(10, 10));
    try testing.expect(hasReachedTurnLimit(11, 10));

    try testing.expectEqualStrings("abc_def-1.2", try sanitizeSessionId(a, "abc/def-1.2"));
    const id = try generateGoalId(a, testing.io, 1700000000000);
    try testing.expect(std.mem.startsWith(u8, id, "1700000000000-"));
    try testing.expectEqual("1700000000000-".len + 6, id.len);
}
