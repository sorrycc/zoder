//! Headless `/goal` slash command parsing and execution.
//! Follows QC `packages/cli/src/ui/commands/goalCommand.ts` and
//! `packages/cli/src/utils/commands.ts` subcommand backtracking.

const std = @import("std");
const time = @import("../base/time.zig");
const util = @import("../base/util.zig");
const slash = @import("../skills/slash.zig");
const goal_types = @import("types.zig");
const templates = @import("templates.zig");
const Manager = @import("Manager.zig").Manager;
const Allocator = std.mem.Allocator;

pub const Action = union(enum) {
    status,
    clear,
    pause,
    resume_goal,
    set: SetArgs,
};

pub const SetArgs = struct {
    objective: []const u8,
    max_turns: ?i64 = null,
    invalid_turns: ?[]const u8 = null,
};

pub const Result = union(enum) {
    direct: struct {
        text: []const u8,
        is_error: bool = false,
    },
    query: struct {
        metadata: []const u8,
        prompt: []const u8,
        restore_plan: bool = false,
    },
};

const usage_error = "Usage: /goal `<description> [--turns <number>]`";

/// Parses the trimmed argument tail after `/goal`.
/// Subcommands (`status`, `clear`, `pause`, `resume`) take no arguments, so
/// extra trailing tokens backtrack to `/goal <objective>`, matching QC.
pub fn parseAction(a: Allocator, raw_args: []const u8) Allocator.Error!Action {
    const trimmed = util.trimSpace(raw_args);
    if (trimmed.len == 0) return .status;

    const first_end = std.mem.findAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
    const first = trimmed[0..first_end];
    const rest = util.trimSpace(trimmed[first_end..]);

    if (rest.len == 0) {
        if (std.mem.eql(u8, first, "status")) return .status;
        if (std.mem.eql(u8, first, "clear")) return .clear;
        if (std.mem.eql(u8, first, "pause")) return .pause;
        if (std.mem.eql(u8, first, "resume")) return .resume_goal;
    }

    // Legacy `/goal set <objective>` strips the leading `set` token.
    const effective = if (std.mem.eql(u8, first, "set")) rest else trimmed;
    return .{ .set = try parseSetArgs(a, effective) };
}

fn parseSetArgs(a: Allocator, raw: []const u8) Allocator.Error!SetArgs {
    var pos: usize = 0;
    while (std.mem.findPos(u8, raw, pos, "--turns")) |match_start| {
        const after_flag = match_start + "--turns".len;
        if (after_flag < raw.len and isAsciiSpace(raw[after_flag])) {
            var val_start = after_flag;
            while (val_start < raw.len and isAsciiSpace(raw[val_start])) : (val_start += 1) {}
            if (val_start < raw.len) {
                var val_end = val_start;
                while (val_end < raw.len and !isAsciiSpace(raw[val_end])) : (val_end += 1) {}
                const turns_str = raw[val_start..val_end];
                const combined = try std.fmt.allocPrint(a, "{s}{s}", .{ raw[0..match_start], raw[val_end..] });
                const objective = util.trimSpace(combined);
                if (std.mem.eql(u8, turns_str, "-1")) {
                    return .{ .objective = objective, .max_turns = -1 };
                }
                if (parsePositiveTurns(turns_str)) |n| {
                    return .{ .objective = objective, .max_turns = n };
                }
                return .{ .objective = objective, .invalid_turns = turns_str };
            }
        }
        pos = after_flag;
    }
    return .{ .objective = util.trimSpace(raw) };
}

fn isAsciiSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

/// Mirrors JS `parseInt(turnsStr, 10)` followed by positive safe integer check.
fn parsePositiveTurns(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    var i: usize = 0;
    var neg = false;
    if (raw[0] == '+') {
        i = 1;
    } else if (raw[0] == '-') {
        neg = true;
        i = 1;
    }
    const start = i;
    while (i < raw.len and std.ascii.isDigit(raw[i])) : (i += 1) {}
    if (i == start or neg) return null;
    const n = std.fmt.parseInt(i64, raw[start..i], 10) catch return null;
    if (n <= 0 or n > goal_types.max_safe_integer) return null;
    return n;
}

/// Runs `/goal <raw_args>` against `manager` and returns direct output or the
/// prompt turn to submit to the model.
pub fn execute(a: Allocator, manager: ?*Manager, raw_args: []const u8) Allocator.Error!Result {
    const action = try parseAction(a, raw_args);
    const mgr = manager orelse return .{ .direct = .{
        .text = "Goal is unavailable because the session is not initialized.",
        .is_error = action != .status,
    } };
    return switch (action) {
        .status => try handleStatus(a, mgr),
        .clear => handleClear(mgr),
        .pause => try handlePause(a, mgr),
        .resume_goal => try handleResume(a, mgr, raw_args),
        .set => |parsed| try handleSet(a, mgr, raw_args, parsed),
    };
}

fn handleStatus(a: Allocator, mgr: *Manager) Allocator.Error!Result {
    mgr.refresh();
    const goal = (try mgr.getGoal(a)) orelse {
        return .{ .direct = .{ .text = "No active goal. Use /goal `<description>` to create one." } };
    };
    const turns_str = if (try maxTurnsLabel(a, goal.max_turns)) |label|
        try std.fmt.allocPrint(a, "{d} / {s}", .{ goal.turns_used, label })
    else
        try std.fmt.allocPrint(a, "{d}", .{goal.turns_used});
    const text = try std.fmt.allocPrint(
        a,
        "**Goal:** {s}\n**Status:** {s}\n**Turns:** {s}\n**Time:** {s}",
        .{
            goal.objective,
            goal.status.wireName(),
            turns_str,
            try formatTime(a, goal.time_used_seconds),
        },
    );
    return .{ .direct = .{ .text = text } };
}

fn handleClear(mgr: *Manager) Result {
    const cleared = mgr.clearGoal("user");
    return .{ .direct = .{ .text = if (cleared) "Goal cleared." else "No active goal to clear." } };
}

fn handlePause(a: Allocator, mgr: *Manager) Allocator.Error!Result {
    if (!mgr.pauseForInterrupt()) {
        return .{ .direct = .{ .text = "No active goal to pause." } };
    }
    const obj = if (try mgr.getGoal(a)) |g| g.objective else "unknown";
    return .{ .direct = .{ .text = try std.fmt.allocPrint(a, "Goal paused: {s}", .{obj}) } };
}

fn handleResume(a: Allocator, mgr: *Manager, raw_args: []const u8) Allocator.Error!Result {
    mgr.refresh();
    const goal = (try mgr.getGoal(a)) orelse {
        return .{ .direct = .{ .text = "No paused goal to resume." } };
    };
    if (goal.status == .active) {
        return .{ .query = .{
            .metadata = try slash.metadata(a, "goal", util.trimSpace(raw_args)),
            .prompt = try renderResumePrompt(a, goal, try time.iso(a, mgr.nowMs())),
        } };
    }
    if (!mgr.activateAfterResume(true)) {
        return .{ .direct = .{ .text = "No paused goal to resume." } };
    }
    const resumed = (try mgr.getGoal(a)) orelse {
        return .{ .direct = .{ .text = "No paused goal to resume." } };
    };
    return .{ .query = .{
        .metadata = try slash.metadata(a, "goal", util.trimSpace(raw_args)),
        .prompt = try renderResumePrompt(a, resumed, try time.iso(a, mgr.nowMs())),
        .restore_plan = resumed.plan_was_active == true,
    } };
}

fn handleSet(a: Allocator, mgr: *Manager, raw_args: []const u8, parsed: SetArgs) Allocator.Error!Result {
    if (parsed.objective.len == 0) {
        return .{ .direct = .{ .text = usage_error, .is_error = true } };
    }
    if (parsed.invalid_turns) |bad| {
        return .{ .direct = .{
            .text = try std.fmt.allocPrint(a, "Invalid --turns value \"{s}\" — expected a positive integer or -1. {s}", .{ bad, usage_error }),
            .is_error = true,
        } };
    }
    const goal = switch (try mgr.setGoal(a, .{
        .objective = parsed.objective,
        .max_turns = parsed.max_turns,
    })) {
        .ok => |g| g,
        .err => |why| return .{ .direct = .{
            .text = try std.fmt.allocPrint(a, "Failed to set goal: {s}", .{why}),
            .is_error = true,
        } },
    };
    const label = try maxTurnsLabel(a, goal.max_turns);
    const limit_str = if (label == null)
        "none"
    else if (std.mem.eql(u8, label.?, "unlimited"))
        "unlimited"
    else
        try std.fmt.allocPrint(a, "{s} turns — when the limit is reached the goal is force-paused automatically", .{label.?});
    const prompt = try std.fmt.allocPrint(
        a,
        "{s}\n\n" ++
            "Goal state: turns used {s} | turn limit: {s} | current time: {s}.\n" ++
            "The goal is ALREADY registered in the goal system — do NOT call create_goal again. Start working towards this goal now, breaking it down into steps if needed.",
        .{
            try templates.renderFirstTurnTemplate(a, goal),
            try turnsProgress(a, goal.turns_used, goal.max_turns),
            limit_str,
            try time.iso(a, mgr.nowMs()),
        },
    );
    return .{ .query = .{
        .metadata = try slash.metadata(a, "goal", util.trimSpace(raw_args)),
        .prompt = prompt,
    } };
}

fn renderResumePrompt(a: Allocator, goal: goal_types.Goal, iso_now: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(
        a,
        "Goal resumed. {s}\n\n" ++
            "Goal state: turns used {s} | current time: {s}.\n" ++
            "Continuing work...",
        .{
            try templates.wrapUntrustedObjective(a, goal.objective),
            try turnsProgress(a, goal.turns_used, goal.max_turns),
            iso_now,
        },
    );
}

fn maxTurnsLabel(a: Allocator, max_turns: ?i64) Allocator.Error!?[]const u8 {
    const mt = max_turns orelse return null;
    if (goal_types.isUnlimitedTurns(mt)) return "unlimited";
    return try std.fmt.allocPrint(a, "{d}", .{mt});
}

fn turnsProgress(a: Allocator, turns_used: u64, max_turns: ?i64) Allocator.Error![]const u8 {
    if (try maxTurnsLabel(a, max_turns)) |label| {
        return std.fmt.allocPrint(a, "{d}/{s}", .{ turns_used, label });
    }
    return std.fmt.allocPrint(a, "{d}", .{turns_used});
}

fn formatTime(a: Allocator, seconds: u64) Allocator.Error![]const u8 {
    if (seconds < 60) return std.fmt.allocPrint(a, "{d}s", .{seconds});
    if (seconds < 3600) return std.fmt.allocPrint(a, "{d}m {d}s", .{ seconds / 60, seconds % 60 });
    return std.fmt.allocPrint(a, "{d}h {d}m", .{ seconds / 3600, (seconds % 3600) / 60 });
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;
const c = @import("../runtime/contracts.zig");

test "goal command: parseAction subcommands, backtracking, legacy set, and --turns" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect((try parseAction(a, "")) == .status);
    try testing.expect((try parseAction(a, "  status  ")) == .status);
    try testing.expect((try parseAction(a, "pause")) == .pause);
    try testing.expect((try parseAction(a, "clear")) == .clear);
    try testing.expect((try parseAction(a, "resume")) == .resume_goal);

    // Trailing args backtrack to setting an objective.
    const bt = (try parseAction(a, "status check all pods")).set;
    try testing.expectEqualStrings("status check all pods", bt.objective);
    try testing.expectEqual(@as(?i64, null), bt.max_turns);

    // Legacy `set` strips leading token and parses --turns.
    const legacy = (try parseAction(a, "set Ship feature --turns 12")).set;
    try testing.expectEqualStrings("Ship feature", legacy.objective);
    try testing.expectEqual(@as(?i64, 12), legacy.max_turns);

    const bare_set = (try parseAction(a, "set")).set;
    try testing.expectEqualStrings("", bare_set.objective);

    // Unlimited turns (-1) and non-turns flags preserved in objective.
    const unlim = (try parseAction(a, "Run ./build.sh --strict --turns -1")).set;
    try testing.expectEqualStrings("Run ./build.sh --strict", unlim.objective);
    try testing.expectEqual(@as(?i64, -1), unlim.max_turns);

    // Invalid --turns value is captured.
    const bad = (try parseAction(a, "Do work --turns abc")).set;
    try testing.expectEqualStrings("Do work", bad.objective);
    try testing.expectEqualStrings("abc", bad.invalid_turns.?);

    // Multi-line objective preserves line breaks (documented difference from QC).
    const ml = (try parseAction(a, "Fix bugs:\n- bug 1\n- bug 2 --turns 4")).set;
    try testing.expectEqualStrings("Fix bugs:\n- bug 1\n- bug 2", ml.objective);
    try testing.expectEqual(@as(?i64, 4), ml.max_turns);
}

test "goal command: execute status, set, pause, resume, blocked resume, and clear" {
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const mgr = try Manager.init(testing.allocator, env.rt, "s-cmd", null);
    defer mgr.deinit();
    mgr.test_now_ms = 1_700_000_000_000;

    // Empty status / clear / pause / resume.
    try testing.expectEqualStrings("No active goal. Use /goal `<description>` to create one.", (try execute(a, mgr, "")).direct.text);
    try testing.expectEqualStrings("No active goal to clear.", (try execute(a, mgr, "clear")).direct.text);
    try testing.expectEqualStrings("No active goal to pause.", (try execute(a, mgr, "pause")).direct.text);
    try testing.expectEqualStrings("No paused goal to resume.", (try execute(a, mgr, "resume")).direct.text);

    // Errors on empty objective / bad --turns.
    const e1 = (try execute(a, mgr, "--turns 5")).direct;
    try testing.expect(e1.is_error);
    try testing.expectEqualStrings(usage_error, e1.text);
    const e2 = (try execute(a, mgr, "Work --turns 0")).direct;
    try testing.expect(e2.is_error);
    try testing.expect(std.mem.find(u8, e2.text, "Invalid --turns value \"0\"") != null);

    // Set goal -> returns query with first-turn prompt and metadata.
    const q1 = (try execute(a, mgr, "Fix bug --turns 2")).query;
    try testing.expect(std.mem.find(u8, q1.metadata, "<command-name>/goal</command-name>") != null);
    try testing.expect(std.mem.find(u8, q1.metadata, "<command-args>Fix bug --turns 2</command-args>") != null);
    try testing.expect(std.mem.find(u8, q1.prompt, "A goal has been set.") != null);
    try testing.expect(std.mem.find(u8, q1.prompt, "turns used 0/2 | turn limit: 2 turns") != null);

    // Status reflects active goal and formatted time.
    mgr.test_now_ms = 1_700_000_065_000;
    const st = (try execute(a, mgr, "status")).direct;
    try testing.expect(!st.is_error);
    try testing.expect(std.mem.find(u8, st.text, "**Goal:** Fix bug") != null);
    try testing.expect(std.mem.find(u8, st.text, "**Status:** active") != null);
    try testing.expect(std.mem.find(u8, st.text, "**Turns:** 0 / 2") != null);
    try testing.expect(std.mem.find(u8, st.text, "**Time:** 1m 5s") != null);

    // Pause then resume.
    try testing.expectEqualStrings("Goal paused: Fix bug", (try execute(a, mgr, "pause")).direct.text);
    mgr.syncPlanState(true);
    const q2 = (try execute(a, mgr, "resume")).query;
    try testing.expect(q2.restore_plan);
    try testing.expect(std.mem.find(u8, q2.metadata, "<command-args>resume</command-args>") != null);
    try testing.expect(std.mem.find(u8, q2.prompt, "Goal resumed.") != null);

    // Block then resume revives blocked goal.
    try testing.expect(mgr.markBlocked());
    const q3 = (try execute(a, mgr, "resume")).query;
    try testing.expect(std.mem.find(u8, q3.prompt, "Goal resumed.") != null);
    try testing.expect(mgr.isGoalActive());

    // Clear removes goal.
    try testing.expectEqualStrings("Goal cleared.", (try execute(a, mgr, "clear")).direct.text);
    try testing.expect((try mgr.getGoal(a)) == null);
}
