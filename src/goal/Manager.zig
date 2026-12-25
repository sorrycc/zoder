//! Core state manager for the Goal system.
//! Follows QC `packages/core/src/goal/GoalManager.ts` and `registerGoalHooks.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const time = @import("../base/time.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const goal_types = @import("types.zig");
const storage_mod = @import("storage.zig");
const templates = @import("templates.zig");
const checkin_mod = @import("checkin.zig");
const Allocator = std.mem.Allocator;
const Goal = goal_types.Goal;
const GoalStatus = goal_types.GoalStatus;
const GoalStorage = storage_mod.GoalStorage;
const GoalCheckin = checkin_mod.GoalCheckin;

pub const CreditsBudgetUpdate = union(enum) {
    unchanged,
    clear,
    set: f64,
};

pub const SetParams = struct {
    objective: ?[]const u8 = null,
    status: ?GoalStatus = null,
    max_turns: ?i64 = null,
    credits_budget: CreditsBudgetUpdate = .unchanged,
    custom_context: ?json.Value = null,
};

pub const SetResult = union(enum) {
    ok: Goal,
    err: []const u8,
};

pub const MaxTurnsResult = union(enum) {
    ok: i64,
    err: []const u8,
};

pub const EventListener = struct {
    ptr: *anyopaque,
    on_event: *const fn (*anyopaque, goal_types.GoalEvent) void,
};

pub const StopDecision = struct {
    allow: bool = true,
    reason: []const u8 = "",
    model_injection: []const u8 = "",
    /// True when the goal loop actively requested another continuation turn.
    from_goal: bool = false,
};

pub const Manager = struct {
    gpa: Allocator,
    rt: *c.Runtime,
    session_id: []const u8,
    storage: GoalStorage,
    checkin: GoalCheckin,
    arena: std.heap.ArenaAllocator,
    current: ?Goal = null,
    goal_max_turns: i64 = goal_types.default_max_turns,
    goal_start_time_ms: ?i64 = null,
    wall_clock_last_accounted_ms: i64 = 0,
    wall_clock_active_goal_id: ?[]const u8 = null,
    /// Optional lifecycle event observer (e.g. SDK `goal_updated`/`goal_cleared`).
    listener: ?EventListener = null,
    /// Test-only fake clock override in epoch milliseconds.
    test_now_ms: ?i64 = null,

    pub fn init(gpa: Allocator, rt: *c.Runtime, session_id: []const u8, file_path: ?[]const u8) Allocator.Error!*Manager {
        const m = try gpa.create(Manager);
        errdefer gpa.destroy(m);
        const sid = try gpa.dupe(u8, session_id);
        errdefer gpa.free(sid);
        var st = try GoalStorage.init(gpa, rt.io, file_path);
        errdefer st.deinit();
        m.* = .{
            .gpa = gpa,
            .rt = rt,
            .session_id = sid,
            .storage = st,
            .checkin = undefined,
            .arena = .init(gpa),
            .wall_clock_last_accounted_ms = std.Io.Clock.real.now(rt.io).toMilliseconds(),
        };
        m.checkin = GoalCheckin.init(gpa, rt, .{
            .ptr = m,
            .get = checkinGetActiveGoal,
            .now_ms = checkinNowMs,
        });
        m.loadInitial();
        return m;
    }

    pub fn deinit(m: *Manager) void {
        m.dispose();
        m.checkin.deinit();
        m.storage.deinit();
        m.clearWallClockActiveGoal();
        m.arena.deinit();
        m.gpa.free(m.session_id);
        m.gpa.destroy(m);
    }

    pub fn dispose(m: *Manager) void {
        m.checkin.dispose();
    }

    pub fn bindCheckinRuntime(m: *Manager, runtime: ?checkin_mod.RuntimeCallbacks) void {
        m.checkin.bindRuntime(runtime);
    }

    pub fn setEventListener(m: *Manager, listener: ?EventListener) void {
        m.listener = listener;
    }

    fn emitUpdated(m: *const Manager, reason: ?[]const u8) void {
        const l = m.listener orelse return;
        var scratch: std.heap.ArenaAllocator = .init(m.gpa);
        defer scratch.deinit();
        const g = (m.getGoal(scratch.allocator()) catch return) orelse return;
        l.on_event(l.ptr, .{ .updated = .{ .goal = g, .reason = reason } });
    }

    fn emitCleared(m: *const Manager, goal_id: []const u8, reason: ?[]const u8) void {
        const l = m.listener orelse return;
        l.on_event(l.ptr, .{ .cleared = .{ .goal_id = goal_id, .reason = reason } });
    }

    pub fn setGoalMaxTurns(m: *Manager, a: Allocator, max_turns: ?i64) Allocator.Error!MaxTurnsResult {
        const next = max_turns orelse goal_types.default_max_turns;
        if (try goal_types.validateMaxTurns(a, next)) |why| return .{ .err = why };
        m.goal_max_turns = next;
        return .{ .ok = m.goal_max_turns };
    }

    pub fn noteHumanInput(m: *Manager) void {
        m.checkin.noteHumanInput();
    }

    /// Test-only interval overrides when `ZODER_TEST_TOOLS=1`.
    pub fn applyTestOverrides(m: *Manager, env: *const std.process.Environ.Map) void {
        if (!std.mem.eql(u8, util.getenv(env, "ZODER_TEST_TOOLS"), "1")) return;
        if (std.fmt.parseInt(i64, util.trimSpace(util.getenv(env, "ZODER_TEST_GOAL_CHECKIN_MS")), 10)) |ms| {
            if (ms > 0) m.checkin.base_interval_ms = ms;
        } else |_| {}
        if (std.fmt.parseInt(i64, util.trimSpace(util.getenv(env, "ZODER_TEST_GOAL_BUSY_MS")), 10)) |ms| {
            if (ms > 0) m.checkin.busy_recheck_ms = ms;
        } else |_| {}
    }

    pub fn nowMs(m: *const Manager) i64 {
        return m.test_now_ms orelse std.Io.Clock.real.now(m.rt.io).toMilliseconds();
    }

    fn loadInitial(m: *Manager) void {
        if (m.storage.load(false)) |g| {
            m.replaceCurrent(g) catch return;
            if (m.current) |cur| if (cur.status == .active) {
                m.goal_start_time_ms = m.nowMs();
                m.markWallClockActiveGoal(cur.id);
            };
            m.checkin.syncGoal(if (m.current) |*cur| cur else null);
        }
    }

    fn replaceCurrent(m: *Manager, g: ?Goal) Allocator.Error!void {
        var next: std.heap.ArenaAllocator = .init(m.gpa);
        errdefer next.deinit();
        const cloned = if (g) |val| try val.clone(next.allocator()) else null;
        m.arena.deinit();
        m.arena = next;
        m.current = cloned;
    }

    fn markWallClockActiveGoal(m: *Manager, goal_id: []const u8) void {
        m.clearWallClockActiveGoal();
        m.wall_clock_active_goal_id = m.gpa.dupe(u8, goal_id) catch null;
        m.wall_clock_last_accounted_ms = m.nowMs();
    }

    fn clearWallClockActiveGoal(m: *Manager) void {
        if (m.wall_clock_active_goal_id) |id| m.gpa.free(id);
        m.wall_clock_active_goal_id = null;
    }

    fn wallClockDeltaSeconds(m: *const Manager) u64 {
        const diff = m.nowMs() - m.wall_clock_last_accounted_ms;
        return if (diff > 0) @intCast(@divTrunc(diff, 1000)) else 0;
    }

    fn updateTimeUsed(m: *Manager) void {
        if (m.current) |*cur| if (m.goal_start_time_ms) |start| {
            const diff = m.nowMs() - start;
            if (diff > 0) cur.time_used_seconds += @intCast(@divTrunc(diff, 1000));
        };
    }

    pub fn isGoalActive(m: *const Manager) bool {
        return if (m.current) |cur| cur.status == .active else false;
    }

    pub fn refresh(m: *Manager) void {
        const persisted = m.storage.load(true);
        const same_goal = if (persisted) |p|
            (if (m.current) |cur| std.mem.eql(u8, p.id, cur.id) else false)
        else
            false;
        m.replaceCurrent(persisted) catch {};
        m.checkin.syncGoal(if (m.current) |*cur| cur else null);
        const is_active = if (m.current) |cur| cur.status == .active else false;
        if (!is_active) {
            m.goal_start_time_ms = null;
            m.clearWallClockActiveGoal();
        } else if (!same_goal or m.goal_start_time_ms == null) {
            m.goal_start_time_ms = m.nowMs();
            m.markWallClockActiveGoal(m.current.?.id);
        }
    }

    /// Returns a copy of the current goal with live `time_used_seconds`.
    pub fn getGoal(m: *const Manager, a: Allocator) Allocator.Error!?Goal {
        const cur = m.current orelse return null;
        var out = try cur.clone(a);
        if (m.goal_start_time_ms) |start| {
            const diff = m.nowMs() - start;
            if (diff > 0) out.time_used_seconds += @intCast(@divTrunc(diff, 1000));
        }
        return out;
    }

    pub fn syncPlanState(m: *Manager, active: bool) void {
        const cur = &(m.current orelse return);
        if (cur.plan_was_active == active) return;
        cur.plan_was_active = active;
        m.storage.save(cur.*);
    }

    pub fn setGoal(m: *Manager, a: Allocator, params: SetParams) Allocator.Error!SetResult {
        m.refresh();
        if (params.objective) |obj| {
            if (goal_types.validateObjective(obj)) |why| return .{ .err = why };
        }
        if (params.max_turns) |mt| {
            if (try goal_types.validateMaxTurns(a, mt)) |why| return .{ .err = why };
        }
        switch (params.credits_budget) {
            .set => |cb| if (try goal_types.validateCreditsBudget(a, cb)) |why| return .{ .err = why },
            .unchanged, .clear => {},
        }

        const now = m.nowMs();
        var next_goal: Goal = undefined;
        var is_new_goal = false;
        if (m.current) |cur| {
            const is_new_objective = params.objective != null and !std.mem.eql(u8, params.objective.?, cur.objective);
            if (is_new_objective) {
                is_new_goal = true;
                next_goal = .{
                    .id = try goal_types.generateGoalId(a, m.rt.io, now),
                    .objective = params.objective.?,
                    .status = params.status orelse .active,
                    .max_turns = params.max_turns orelse m.goal_max_turns,
                    .turns_used = 0,
                    .time_used_seconds = 0,
                    .credits_budget = switch (params.credits_budget) {
                        .set => |cb| cb,
                        .unchanged, .clear => null,
                    },
                    .credits_used = 0,
                    .created_at = now,
                    .updated_at = now,
                    .custom_context = params.custom_context orelse cur.custom_context,
                };
            } else {
                next_goal = try cur.clone(a);
                if (params.status) |st| next_goal.status = st;
                if (params.max_turns) |mt| next_goal.max_turns = mt;
                switch (params.credits_budget) {
                    .unchanged => {},
                    .clear => next_goal.credits_budget = null,
                    .set => |cb| next_goal.credits_budget = cb,
                }
                if (params.custom_context) |cc| next_goal.custom_context = cc;
                next_goal.updated_at = now;
            }
        } else {
            is_new_goal = true;
            const obj = params.objective orelse return .{ .err = "An objective is required when creating a new goal." };
            next_goal = .{
                .id = try goal_types.generateGoalId(a, m.rt.io, now),
                .objective = obj,
                .status = params.status orelse .active,
                .max_turns = params.max_turns orelse m.goal_max_turns,
                .turns_used = 0,
                .time_used_seconds = 0,
                .credits_budget = switch (params.credits_budget) {
                    .set => |cb| cb,
                    .unchanged, .clear => null,
                },
                .credits_used = 0,
                .created_at = now,
                .updated_at = now,
                .custom_context = params.custom_context,
            };
        }

        try m.replaceCurrent(next_goal);
        if (m.current.?.status == .active) {
            if (is_new_goal or m.goal_start_time_ms == null) {
                m.goal_start_time_ms = now;
                m.markWallClockActiveGoal(m.current.?.id);
            } else if (m.wall_clock_active_goal_id == null or !std.mem.eql(u8, m.wall_clock_active_goal_id.?, m.current.?.id)) {
                m.markWallClockActiveGoal(m.current.?.id);
            }
        } else {
            if (!is_new_goal) m.updateTimeUsed();
            m.goal_start_time_ms = null;
            m.clearWallClockActiveGoal();
        }
        m.storage.save(m.current.?);
        m.checkin.syncGoal(if (m.current) |*cur| cur else null);
        m.emitUpdated(null);
        return .{ .ok = (try m.getGoal(a)).? };
    }

    pub fn clearGoal(m: *Manager, reason: ?[]const u8) bool {
        m.refresh();
        const cur = m.current orelse return false;
        const cleared_id = m.gpa.dupe(u8, cur.id) catch null;
        defer if (cleared_id) |id| m.gpa.free(id);
        m.updateTimeUsed();
        m.replaceCurrent(null) catch {
            m.current = null;
        };
        m.goal_start_time_ms = null;
        m.clearWallClockActiveGoal();
        m.storage.delete();
        m.checkin.syncGoal(null);
        if (cleared_id) |id| m.emitCleared(id, reason);
        return true;
    }

    pub fn markBlocked(m: *Manager) bool {
        m.refresh();
        const cur = &(m.current orelse return false);
        if (cur.status != .active) return false;
        m.updateTimeUsed();
        cur.status = .blocked;
        cur.updated_at = m.nowMs();
        m.storage.save(cur.*);
        m.clearWallClockActiveGoal();
        m.goal_start_time_ms = null;
        m.checkin.syncGoal(cur);
        m.emitUpdated("blocked");
        return true;
    }

    pub fn recordTurn(m: *Manager) void {
        m.refresh();
        const cur = &(m.current orelse return);
        if (cur.status != .active) return;
        cur.turns_used += 1;
        cur.updated_at = m.nowMs();
        m.storage.save(cur.*);
        m.emitUpdated(null);
    }

    pub fn hardTurnLimit(m: *const Manager) i64 {
        const cur = m.current orelse return goal_types.default_max_turns;
        return cur.max_turns orelse goal_types.default_max_turns;
    }

    pub fn isOverHardTurnLimit(m: *const Manager) bool {
        const cur = m.current orelse return false;
        return goal_types.hasReachedTurnLimit(cur.turns_used, m.hardTurnLimit());
    }

    pub fn pauseForInterrupt(m: *Manager) bool {
        return m.pauseActive(null);
    }

    pub fn pauseForSafetyLimit(m: *Manager) bool {
        return m.pauseActive("safety-limit");
    }

    fn pauseActive(m: *Manager, reason: ?[]const u8) bool {
        m.refresh();
        const cur = &(m.current orelse return false);
        if (cur.status != .active) return false;
        const delta = m.wallClockDeltaSeconds();
        if (delta > 0) cur.time_used_seconds += delta;
        cur.status = .paused;
        cur.updated_at = m.nowMs();
        m.storage.save(cur.*);
        m.clearWallClockActiveGoal();
        m.goal_start_time_ms = null;
        m.checkin.syncGoal(cur);
        m.emitUpdated(reason);
        return true;
    }

    /// Reactivates a paused or blocked goal. When `grant_fresh_budget` is true
    /// and the goal has reached its turn limit, tops up `max_turns` using the
    /// manager's configured `goal_max_turns`.
    pub fn activateAfterResume(m: *Manager, grant_fresh_budget: bool) bool {
        m.refresh();
        const cur = &(m.current orelse {
            m.clearWallClockActiveGoal();
            return false;
        });
        if (cur.status != .paused and cur.status != .blocked) {
            if (cur.status == .active) {
                m.markWallClockActiveGoal(cur.id);
            } else {
                m.clearWallClockActiveGoal();
            }
            return false;
        }
        cur.status = .active;
        if (grant_fresh_budget and m.isOverHardTurnLimit()) {
            if (goal_types.isUnlimitedTurns(m.goal_max_turns)) {
                cur.max_turns = m.goal_max_turns;
            } else {
                const used_i64: i64 = @intCast(@min(cur.turns_used, @as(u64, @intCast(goal_types.max_safe_integer))));
                cur.max_turns = @min(goal_types.max_safe_integer, used_i64 +| m.goal_max_turns);
            }
        }
        const now = m.nowMs();
        cur.updated_at = now;
        m.goal_start_time_ms = now;
        m.storage.save(cur.*);
        m.markWallClockActiveGoal(cur.id);
        m.checkin.syncGoal(cur);
        m.emitUpdated(null);
        return true;
    }

    /// Generates the `<system-reminder>` for an active goal, or null.
    pub fn stateReminder(m: *Manager, a: Allocator) Allocator.Error!?[]const u8 {
        m.refresh();
        const goal = (try m.getGoal(a)) orelse return null;
        if (goal.status != .active) return null;
        return try templates.renderGoalStateReminder(a, goal, try time.iso(a, m.nowMs()));
    }

    /// Built-in `goal-loop-stop` Stop hook handler, matching QC `GoalManager.goalLoopStopHook`.
    pub fn goalLoopStopHook(m: *Manager, a: Allocator, tasks: ?*const Tasks) Allocator.Error!StopDecision {
        m.refresh();
        const goal = (try m.getGoal(a)) orelse return .{ .allow = true };

        if (goal.status == .complete) {
            _ = m.clearGoal("completed");
            return .{ .allow = true, .reason = "Goal completed via update_goal tool" };
        }
        if (goal.status == .paused) {
            return .{ .allow = true, .reason = "Goal paused by user" };
        }
        if (goal.status == .blocked or goal.status == .usage_limited or goal.status == .budget_limited) {
            return .{ .allow = true, .reason = try std.fmt.allocPrint(a, "Goal halted: {s}", .{goal.status.wireName()}) };
        }

        if (!m.isOverHardTurnLimit()) {
            const waiting = if (tasks) |t| try checkin_mod.collectWaitingTasks(a, t) else &.{};
            const checkin_text = try m.checkin.onStop(a, goal, waiting);
            if (waiting.len > 0) {
                if (checkin_text) |body| {
                    return .{
                        .allow = false,
                        .reason = "Check background work for the active goal",
                        .model_injection = body,
                        .from_goal = true,
                    };
                }
                return .{ .allow = true, .reason = "Goal waiting for background work" };
            }
            m.recordTurn();
        }

        if (m.isOverHardTurnLimit()) {
            _ = m.pauseForSafetyLimit();
            return .{
                .allow = true,
                .reason = try std.fmt.allocPrint(a, "Goal auto-paused after reaching the hard turn limit ({d} turns). Use /goal resume to continue.", .{m.hardTurnLimit()}),
            };
        }

        const latest = (try m.getGoal(a)) orelse goal;
        const prompt = try templates.renderTurnPrompt(a, latest);
        return .{
            .allow = false,
            .reason = "Goal still active - model has not called update_goal(status=\"complete\")",
            .model_injection = prompt.text,
            .from_goal = true,
        };
    }

    fn checkinGetActiveGoal(ptr: *anyopaque, a: Allocator) Allocator.Error!?Goal {
        const m: *Manager = @ptrCast(@alignCast(ptr));
        m.refresh();
        if (!m.isGoalActive()) return null;
        if (m.isOverHardTurnLimit()) {
            _ = m.pauseForSafetyLimit();
            return null;
        }
        return try m.getGoal(a);
    }

    fn checkinNowMs(ptr: *anyopaque) i64 {
        return @as(*Manager, @ptrCast(@alignCast(ptr))).nowMs();
    }
};

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "goal manager: lifecycle, turn cadence, and safety auto-pause" {
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "goals", "s1.json" });

    const m = try Manager.init(testing.allocator, env.rt, "s1", path);
    defer m.deinit();
    m.test_now_ms = 1_000_000;

    // No goal -> allow stop.
    try testing.expect((try m.goalLoopStopHook(a, null)).allow);

    // Create goal with max_turns = 2.
    const created = (try m.setGoal(a, .{ .objective = "Finish task", .max_turns = 2 })).ok;
    try testing.expectEqual(GoalStatus.active, created.status);
    try testing.expectEqual(@as(?i64, 2), created.max_turns);

    // First stop records turn 1 -> remaining = 1 -> wrap_up continuation.
    m.test_now_ms = 1_005_000;
    const d1 = try m.goalLoopStopHook(a, null);
    try testing.expect(!d1.allow and d1.from_goal);
    try testing.expect(std.mem.find(u8, d1.model_injection, "nearly exhausted") != null);
    try testing.expectEqual(@as(u64, 1), (try m.getGoal(a)).?.turns_used);
    try testing.expectEqual(@as(u64, 5), (try m.getGoal(a)).?.time_used_seconds);

    // Second stop records turn 2 -> hits hard limit -> auto-pauses and allows stop.
    m.test_now_ms = 1_010_000;
    const d2 = try m.goalLoopStopHook(a, null);
    try testing.expect(d2.allow);
    try testing.expectEqual(GoalStatus.paused, (try m.getGoal(a)).?.status);
    try testing.expectEqual(@as(u64, 2), (try m.getGoal(a)).?.turns_used);
    try testing.expectEqual(@as(u64, 10), (try m.getGoal(a)).?.time_used_seconds);

    // Completing and firing stop clears the persisted file.
    _ = try m.setGoal(a, .{ .status = .complete });
    try testing.expect((try m.goalLoopStopHook(a, null)).allow);
    try testing.expect((try m.getGoal(a)) == null);
    try testing.expect(!util.exists(testing.io, path));
}

test "goal manager: blocked state halts loop and rejects non-active block" {
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const m = try Manager.init(testing.allocator, env.rt, "s2", null);
    defer m.deinit();
    m.test_now_ms = 2_000_000;

    try testing.expect(!m.markBlocked());
    _ = (try m.setGoal(a, .{ .objective = "Wait for API key" })).ok;
    try testing.expect(m.markBlocked());
    try testing.expectEqual(GoalStatus.blocked, (try m.getGoal(a)).?.status);
    try testing.expect(!m.markBlocked()); // already blocked
    try testing.expect((try m.goalLoopStopHook(a, null)).allow);
}

test "goal manager: replacement resets timer, resume tracks elapsed time, and stateReminder refreshes" {
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "goals", "s3.json" });

    const m1 = try Manager.init(testing.allocator, env.rt, "s3", path);
    defer m1.deinit();
    m1.test_now_ms = 1_000_000;
    _ = (try m1.setGoal(a, .{ .objective = "Old objective" })).ok;
    m1.test_now_ms = 1_600_000;
    try testing.expectEqual(@as(u64, 600), (try m1.getGoal(a)).?.time_used_seconds);

    // Replacing with a new objective resets live elapsed time to 0 instead of keeping 600s.
    _ = (try m1.setGoal(a, .{ .objective = "New objective", .status = .active })).ok;
    try testing.expectEqual(@as(u64, 0), (try m1.getGoal(a)).?.time_used_seconds);
    m1.test_now_ms = 1_605_000;
    try testing.expectEqual(@as(u64, 5), (try m1.getGoal(a)).?.time_used_seconds);

    // A resumed manager starts tracking live elapsed time immediately on loadInitial.
    const m2 = try Manager.init(testing.allocator, env.rt, "s3", path);
    defer m2.deinit();
    try testing.expect(m2.goal_start_time_ms != null);
    m2.test_now_ms = m2.goal_start_time_ms.? + 12_000;
    try testing.expectEqual(@as(u64, 12), (try m2.getGoal(a)).?.time_used_seconds);

    // Deleting the persisted goal externally makes stateReminder return null on next call.
    try testing.expect((try m2.stateReminder(a)) != null);
    std.Io.Dir.cwd().deleteFile(testing.io, path) catch {};
    try testing.expect((try m2.stateReminder(a)) == null);
}

test "goal manager: pause, resume with fresh budget, setGoalMaxTurns, and lifecycle events" {
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const m = try Manager.init(testing.allocator, env.rt, "s4", null);
    defer m.deinit();
    m.test_now_ms = 5_000_000;

    const Recorder = struct {
        events: std.ArrayList([]const u8) = .empty,
        a: Allocator,

        fn onEvent(ptr: *anyopaque, ev: goal_types.GoalEvent) void {
            const r: *@This() = @ptrCast(@alignCast(ptr));
            const line = switch (ev) {
                .updated => |u| std.fmt.allocPrint(r.a, "updated:{s}:{s}", .{ u.goal.status.wireName(), u.reason orelse "" }) catch return,
                .cleared => |cl| std.fmt.allocPrint(r.a, "cleared:{s}", .{cl.reason orelse ""}) catch return,
            };
            r.events.append(r.a, line) catch {};
        }
    };
    var rec: Recorder = .{ .a = a };
    m.setEventListener(.{ .ptr = &rec, .on_event = Recorder.onEvent });

    // Configure goalMaxTurns, reset with null, then set to 3.
    try testing.expectEqual(@as(i64, 5), (try m.setGoalMaxTurns(a, 5)).ok);
    try testing.expectEqual(@as(i64, 100), (try m.setGoalMaxTurns(a, null)).ok);
    try testing.expectEqual(@as(i64, 3), (try m.setGoalMaxTurns(a, 3)).ok);
    try testing.expect((try m.setGoalMaxTurns(a, 0)) == .err);

    // Create goal with default max_turns from goal_max_turns (= 3) and credits_budget.
    const g1 = (try m.setGoal(a, .{ .objective = "Resume me", .credits_budget = .{ .set = 10 } })).ok;
    try testing.expectEqual(@as(?i64, 3), g1.max_turns);
    try testing.expectEqual(@as(?f64, 10), g1.credits_budget);

    // Clear credits_budget explicitly.
    const g2 = (try m.setGoal(a, .{ .credits_budget = .clear })).ok;
    try testing.expectEqual(@as(?f64, null), g2.credits_budget);

    // Exhaust 3 turns so it auto-pauses.
    m.test_now_ms = 5_004_000;
    _ = try m.goalLoopStopHook(a, null);
    _ = try m.goalLoopStopHook(a, null);
    const d3 = try m.goalLoopStopHook(a, null);
    try testing.expect(d3.allow);
    try testing.expectEqual(GoalStatus.paused, (try m.getGoal(a)).?.status);

    // Resume grants a fresh budget of 3 turns (3 + 3 = 6).
    try testing.expect(m.activateAfterResume(true));
    const resumed = (try m.getGoal(a)).?;
    try testing.expectEqual(GoalStatus.active, resumed.status);
    try testing.expectEqual(@as(?i64, 6), resumed.max_turns);

    // Pause by user, then resume without hitting limit preserves max_turns = 6.
    try testing.expect(m.pauseForInterrupt());
    try testing.expect(!m.pauseForInterrupt());
    try testing.expect(m.activateAfterResume(true));
    try testing.expectEqual(@as(?i64, 6), (try m.getGoal(a)).?.max_turns);

    // Block, then resume reactivates blocked goal.
    try testing.expect(m.markBlocked());
    try testing.expect(m.activateAfterResume(true));
    try testing.expectEqual(GoalStatus.active, (try m.getGoal(a)).?.status);

    // Clear emits cleared:user.
    try testing.expect(m.clearGoal("user"));
    try testing.expect(!m.clearGoal("user"));

    const expected = [_][]const u8{
        "updated:active:",
        "updated:active:",
        "updated:active:",
        "updated:active:",
        "updated:active:",
        "updated:paused:safety-limit",
        "updated:active:",
        "updated:paused:",
        "updated:active:",
        "updated:blocked:blocked",
        "updated:active:",
        "cleared:user",
    };
    try testing.expectEqual(expected.len, rec.events.items.len);
    for (expected, rec.events.items) |want, got| try testing.expectEqualStrings(want, got);

    // Incremental update on an active goal does not reset wall-clock accounting;
    // replacing an active goal with a new paused goal does not leak old elapsed time.
    m.test_now_ms = 6_000_000;
    _ = (try m.setGoal(a, .{ .objective = "Timer check" })).ok;
    m.test_now_ms = 6_060_000;
    _ = (try m.setGoal(a, .{ .credits_budget = .{ .set = 5 } })).ok;
    m.test_now_ms = 6_065_000;
    try testing.expect(m.pauseForInterrupt());
    try testing.expectEqual(@as(u64, 65), (try m.getGoal(a)).?.time_used_seconds);

    try testing.expect(m.activateAfterResume(true));
    m.test_now_ms = 6_125_000;
    const replaced_paused = (try m.setGoal(a, .{ .objective = "Fresh paused", .status = .paused })).ok;
    try testing.expectEqual(@as(u64, 0), replaced_paused.time_used_seconds);
}
