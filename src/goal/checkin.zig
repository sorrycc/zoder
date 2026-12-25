//! Background-task wait deferral and idle check-ins for active goals.
//! Follows QC `packages/core/src/goal/goalCheckin.ts`.

const std = @import("std");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const goal_types = @import("types.zig");
const templates = @import("templates.zig");
const Allocator = std.mem.Allocator;
const Goal = goal_types.Goal;
const GoalStatus = goal_types.GoalStatus;

pub const default_base_interval_ms: i64 = 30 * 60_000;
pub const default_busy_recheck_ms: i64 = 60_000;
pub const idle_checkin_limit: u32 = 3;

pub const WaitingTask = struct {
    public_id: []const u8,
    kind: Tasks.Kind,
    status: Tasks.Status,
    description: []const u8,
    started_ms: i64,
};

/// Collects running tasks that defer goal evaluation, matching QC
/// `getGoalWaitingTasks()` for the task kinds present in zoder.
/// Silent tasks are internal forked-skill entries (never announced and not
/// tracked as waiting tasks in QC).
pub fn collectWaitingTasks(a: Allocator, tasks: *const Tasks) Allocator.Error![]const WaitingTask {
    var out: std.ArrayList(WaitingTask) = .empty;
    for (tasks.list.items) |e| {
        if (e.superseded) continue;
        const x = &e.task;
        if (x.status != .running or x.silent) continue;
        if (x.kind != .local_bash and x.kind != .local_agent and x.kind != .local_workflow) continue;
        try out.append(a, .{
            .public_id = x.public_id,
            .kind = x.kind,
            .status = x.status,
            .description = x.description,
            .started_ms = x.started_ms,
        });
    }
    return out.items;
}

pub const RuntimeCallbacks = struct {
    ptr: *anyopaque,
    is_busy: *const fn (*anyopaque) bool,
    has_pending_input: *const fn (*anyopaque) bool,
    has_pending_notification: *const fn (*anyopaque) bool,
    get_tasks: *const fn (*anyopaque) *const Tasks,
    enqueue: *const fn (*anyopaque, text: []const u8) void,
};

pub const ActiveGoalProvider = struct {
    ptr: *anyopaque,
    get: *const fn (*anyopaque, Allocator) Allocator.Error!?Goal,
    now_ms: *const fn (*anyopaque) i64,
};

const State = struct {
    goal_id: []const u8,
    deferred_since: ?i64 = null,
    last_deferral_pass_at: ?i64 = null,
    checkin_count: u32 = 0,
    idle_checkin_count: u32 = 0,
};

pub const GoalCheckin = struct {
    gpa: Allocator,
    rt: *c.Runtime,
    provider: ActiveGoalProvider,
    runtime: ?RuntimeCallbacks = null,
    state: ?State = null,
    timer: ?c.Runtime.TimerId = null,
    base_interval_ms: i64 = default_base_interval_ms,
    busy_recheck_ms: i64 = default_busy_recheck_ms,

    pub fn init(gpa: Allocator, rt: *c.Runtime, provider: ActiveGoalProvider) GoalCheckin {
        return .{ .gpa = gpa, .rt = rt, .provider = provider };
    }

    pub fn deinit(self: *GoalCheckin) void {
        self.dispose();
    }

    pub fn dispose(self: *GoalCheckin) void {
        self.cancelTimer();
        self.runtime = null;
        self.clearState();
    }

    pub fn bindRuntime(self: *GoalCheckin, runtime: ?RuntimeCallbacks) void {
        self.cancelTimer();
        self.runtime = runtime;
        self.schedule(null);
    }

    pub fn syncGoal(self: *GoalCheckin, goal: ?*const Goal) void {
        if (goal) |g| {
            if (g.status == .active) {
                if (self.state) |st| {
                    if (std.mem.eql(u8, st.goal_id, g.id)) return;
                }
            }
        }
        self.cancelTimer();
        self.clearState();
        if (goal) |g| {
            if (g.status == .active) {
                const copy = self.gpa.dupe(u8, g.id) catch return;
                self.state = .{ .goal_id = copy };
            }
        }
    }

    pub fn noteHumanInput(self: *GoalCheckin) void {
        if (self.state) |*st| st.idle_checkin_count = 0;
        self.schedule(null);
    }

    /// Evaluates waiting tasks at Stop hook time. Returns check-in body text
    /// when a turn-end check-in is due, or null when deferring silently (or
    /// when no waiting tasks exist).
    pub fn onStop(self: *GoalCheckin, a: Allocator, goal: Goal, tasks: []const WaitingTask) Allocator.Error!?[]const u8 {
        self.cancelTimer();
        if (self.state == null) self.syncGoal(&goal);
        const st = &(self.state orelse return null);
        if (tasks.len == 0) {
            st.deferred_since = null;
            st.last_deferral_pass_at = null;
            st.checkin_count = 0;
            return null;
        }
        const now = self.provider.now_ms(self.provider.ptr);
        _ = self.startBatch(st, tasks, now);
        const elapsed_ms = @max(@as(i64, 0), now - st.deferred_since.?);
        st.last_deferral_pass_at = now;
        var text: ?[]const u8 = null;
        if (elapsed_ms >= self.interval(st.*)) {
            recordCheckin(st, now, false);
            const rendered = try renderCheckin(a, goal, tasks, elapsed_ms, false);
            text = rendered.body;
        }
        self.schedule(null);
        return text;
    }

    fn clearState(self: *GoalCheckin) void {
        if (self.state) |st| self.gpa.free(st.goal_id);
        self.state = null;
    }

    fn interval(self: *const GoalCheckin, st: State) i64 {
        const shift: u6 = @intCast(@min(st.checkin_count, 2));
        return self.base_interval_ms * (@as(i64, 1) << shift);
    }

    fn startBatch(self: *const GoalCheckin, st: *State, tasks: []const WaitingTask, now: i64) bool {
        var earliest_start: i64 = std.math.maxInt(i64);
        for (tasks) |t| earliest_start = @min(earliest_start, t.started_ms);
        const new_batch = tasks.len > 0 and
            st.last_deferral_pass_at != null and
            earliest_start > st.last_deferral_pass_at.? and
            now - st.last_deferral_pass_at.? > self.base_interval_ms;
        if (st.deferred_since != null and !new_batch) return false;
        st.deferred_since = now;
        st.checkin_count = 0;
        st.last_deferral_pass_at = now;
        return true;
    }

    fn recordCheckin(st: *State, now: i64, idle: bool) void {
        st.deferred_since = now;
        st.last_deferral_pass_at = now;
        st.checkin_count += 1;
        if (idle) st.idle_checkin_count += 1;
    }

    fn cancelTimer(self: *GoalCheckin) void {
        if (self.timer) |id| {
            self.rt.cancelTimer(id);
            self.timer = null;
        }
    }

    fn schedule(self: *GoalCheckin, explicit_delay: ?i64) void {
        self.cancelTimer();
        const st = self.state orelse return;
        if (self.runtime == null or st.deferred_since == null) return;
        if (st.idle_checkin_count >= idle_checkin_limit) return;
        const now = self.provider.now_ms(self.provider.ptr);
        const elapsed: i64 = @max(0, now - st.deferred_since.?);
        const delay_ms = explicit_delay orelse @max(self.busy_recheck_ms, self.interval(st) - elapsed);
        const clamped: u64 = @intCast(@max(@as(i64, 1), delay_ms));
        self.timer = self.rt.after(clamped, .{ .ctx = self, .func = onTimer }) catch null;
    }

    fn onTimer(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const self: *GoalCheckin = @ptrCast(@alignCast(ctx.?));
        self.timer = null;
        self.tick();
    }

    pub fn tick(self: *GoalCheckin) void {
        const rt_cb = self.runtime orelse return;
        if (self.state == null) return;
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        const goal = (self.provider.get(self.provider.ptr, a) catch return) orelse return;
        // Re-check state in case get() paused/replaced/cleared the goal.
        const st_now = &(self.state orelse return);
        if (!std.mem.eql(u8, goal.id, st_now.goal_id) or st_now.deferred_since == null) return;
        if (st_now.idle_checkin_count >= idle_checkin_limit) return;

        if (rt_cb.is_busy(rt_cb.ptr) or rt_cb.has_pending_input(rt_cb.ptr)) {
            self.schedule(self.busy_recheck_ms);
            return;
        }
        const tasks_mgr = rt_cb.get_tasks(rt_cb.ptr);
        if (tasks_mgr.closing) return;
        const waiting = collectWaitingTasks(a, tasks_mgr) catch return;
        if (waiting.len == 0 and rt_cb.has_pending_notification(rt_cb.ptr)) {
            self.schedule(self.busy_recheck_ms);
            return;
        }
        const now = self.provider.now_ms(self.provider.ptr);
        if (self.startBatch(st_now, waiting, now)) {
            self.schedule(null);
            return;
        }
        const elapsed_ms = @max(@as(i64, 0), now - st_now.deferred_since.?);
        recordCheckin(st_now, now, true);
        const final_idle = st_now.idle_checkin_count == idle_checkin_limit;
        const rendered = renderCheckin(a, goal, waiting, elapsed_ms, final_idle) catch return;
        const notif = std.fmt.allocPrint(
            a,
            "<task-notification>\n<summary>{s}</summary>\n{s}\n</task-notification>",
            .{ rendered.summary, rendered.body },
        ) catch return;
        rt_cb.enqueue(rt_cb.ptr, notif);
        self.schedule(null);
    }
};

const RenderedCheckin = struct {
    summary: []const u8,
    body: []const u8,
};

fn renderCheckin(
    a: Allocator,
    goal: Goal,
    tasks: []const WaitingTask,
    elapsed_ms: i64,
    final_idle_checkin: bool,
) Allocator.Error!RenderedCheckin {
    var task_lines: std.ArrayList([]const u8) = .empty;
    for (tasks) |task| {
        const collapsed = try collapseWhitespace(a, task.description);
        const raw_line = try std.fmt.allocPrint(a, "- {s} ({t}, {t}): {s}", .{ task.public_id, task.kind, task.status, collapsed });
        const cut = util.truncateUtf16(raw_line, 120);
        try task_lines.append(a, try templates.escapeXmlText(a, cut));
    }
    const minutes: u64 = @max(1, @as(u64, @intCast(@divTrunc(@max(elapsed_ms, 0) + 30_000, 60_000))));
    const base_summary = if (tasks.len > 0)
        "Goal check-in: background work still running"
    else
        "Goal check-in: background work no longer running";
    const summary = if (final_idle_checkin)
        try std.fmt.allocPrint(a, "{s} · idle check-ins paused until your next message", .{base_summary})
    else
        base_summary;

    const work = if (tasks.len > 0)
        try std.fmt.allocPrint(
            a,
            "Background tasks still awaiting completion:\n{s}\n" ++
                "Check their actual progress and whether they are still needed for the goal. If they are progressing, briefly report their state and keep waiting. If they are stuck or no longer needed, address that and continue toward the goal. A paused task may need attention; do not assume it is making progress.",
            .{try std.mem.join(a, "\n", task_lines.items)},
        )
    else
        "The background tasks you were waiting for have ended or stopped without reporting back. Inspect their results and continue toward the active goal.";

    const final_note = if (final_idle_checkin)
        "\nThis is the final automatic idle check-in. No more idle check-ins will be sent until the user sends a new message. Task notifications can still arrive."
    else
        "";

    const body = try std.fmt.allocPrint(
        a,
        "{s}\n" ++
            "This goal is still active. Its evaluation has been deferred for {d} min while waiting for background work.\n" ++
            "{s}\n" ++
            "Continue any useful work toward the goal, or keep waiting if appropriate. A wait timeout alone does not mean the task failed; do not restart it merely because a wait timed out.{s}",
        .{ try templates.wrapUntrustedObjective(a, goal.objective), minutes, work, final_note },
    );
    return .{ .summary = summary, .body = body };
}

fn collapseWhitespace(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_ws = false;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    for (trimmed) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            if (!in_ws) {
                try out.append(a, ' ');
                in_ws = true;
            }
        } else {
            try out.append(a, ch);
            in_ws = false;
        }
    }
    return out.items;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "goal checkin: deferral, backoff, and idle cap" {
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Fake = struct {
        now: i64 = 1_000,
        goal: Goal = .{ .id = "g1", .objective = "Build <app>", .status = .active, .max_turns = 10 },
        fn get(ptr: *anyopaque, _: Allocator) Allocator.Error!?Goal {
            return @as(*@This(), @ptrCast(@alignCast(ptr))).goal;
        }
        fn nowMs(ptr: *anyopaque) i64 {
            return @as(*@This(), @ptrCast(@alignCast(ptr))).now;
        }
    };
    var fake: Fake = .{};
    var ci = GoalCheckin.init(testing.allocator, env.rt, .{ .ptr = &fake, .get = Fake.get, .now_ms = Fake.nowMs });
    defer ci.deinit();
    ci.base_interval_ms = 1_000;
    ci.busy_recheck_ms = 100;
    ci.syncGoal(&fake.goal);

    const waiting = [_]WaitingTask{.{ .public_id = "b12345678", .kind = .local_bash, .status = .running, .description = "sleep  10", .started_ms = 900 }};

    // First stop starts the deferral window without injecting a check-in.
    try testing.expect((try ci.onStop(a, fake.goal, &waiting)) == null);
    // Before interval elapses, still deferred silently.
    fake.now += 500;
    try testing.expect((try ci.onStop(a, fake.goal, &waiting)) == null);
    // At base interval, turn-end check-in fires.
    fake.now += 600;
    const msg = (try ci.onStop(a, fake.goal, &waiting)).?;
    try testing.expect(std.mem.find(u8, msg, "Build &lt;app&gt;") != null);
    try testing.expect(std.mem.find(u8, msg, "- b12345678 (local_bash, running): sleep 10") != null);
    // Backoff doubles to 2000ms after first check-in.
    fake.now += 1500;
    try testing.expect((try ci.onStop(a, fake.goal, &waiting)) == null);
    fake.now += 600;
    try testing.expect((try ci.onStop(a, fake.goal, &waiting)) != null);
    // Clearing waiting tasks resets deferral.
    try testing.expect((try ci.onStop(a, fake.goal, &.{})) == null);

    // Multi-byte UTF-8 descriptions crossing 120 bytes/code units stay valid UTF-8.
    const long_cjk = [_]WaitingTask{.{
        .public_id = "b12345678",
        .kind = .local_bash,
        .status = .running,
        .description = "执行构建任务测试中文字符截断边界处理验证执行构建任务测试中文字符截断边界处理验证执行构建任务测试中文字符截断边界处理验证执行构建任务测试中文字符截断边界处理验证🚀🔥✅",
        .started_ms = 900,
    }};
    const rendered = try renderCheckin(a, fake.goal, &long_cjk, 60_000, false);
    try testing.expect(std.unicode.utf8ValidateSlice(rendered.body));
    try testing.expect(std.unicode.utf8ValidateSlice(rendered.summary));
}

test "goal checkin: collectWaitingTasks includes foreground running tasks and excludes silent or settled tasks" {
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(env.rt, .{ .session_id = "s-wait", .cwd = "/w", .tools = &view });
    defer scope.release();

    var inbox: @import("../runtime/inbox.zig") = .{ .gpa = testing.allocator };
    defer inbox.deinit();
    const Noop = struct {
        fn emit(_: *anyopaque, _: *const c.Scope, _: c.Frame) void {}
        fn stop(_: *anyopaque, _: *c.Runtime, _: Tasks.StopReason) void {}
    };
    var dummy: u8 = 0;
    var tasks: Tasks = .{
        .rt = env.rt,
        .output = .{ .ptr = &dummy, .emit = Noop.emit },
        .inbox = &inbox,
    };
    defer tasks.deinit();

    // Background shell -> waiting.
    _ = try tasks.register(.{
        .key = "b1",
        .public_id = "b1",
        .kind = .local_bash,
        .owner_agent_id = null,
        .tool_use_id = "t1",
        .description = "bg shell",
        .output_path = "",
        .backgrounded = true,
        .silent = false,
        .started_ms = 100,
        .stop_ctx = &dummy,
        .stop_fn = Noop.stop,
        .scope = scope,
    });
    // Foreground running agent -> waiting (matches QC getGoalWaitingTasks).
    _ = try tasks.register(.{
        .key = "a-fg",
        .public_id = "afg",
        .kind = .local_agent,
        .owner_agent_id = null,
        .tool_use_id = "t2",
        .description = "fg agent",
        .output_path = "",
        .backgrounded = false,
        .silent = false,
        .started_ms = 200,
        .stop_ctx = &dummy,
        .stop_fn = Noop.stop,
        .scope = scope,
    });
    // Silent forked skill -> excluded.
    _ = try tasks.register(.{
        .key = "a-fork",
        .public_id = "afork",
        .kind = .local_agent,
        .owner_agent_id = null,
        .tool_use_id = "t3",
        .description = "fork skill",
        .output_path = "",
        .backgrounded = false,
        .silent = true,
        .started_ms = 300,
        .stop_ctx = &dummy,
        .stop_fn = Noop.stop,
        .scope = scope,
    });
    // Completed shell -> excluded.
    _ = try tasks.register(.{
        .key = "b-done",
        .public_id = "bdone",
        .kind = .local_bash,
        .owner_agent_id = null,
        .tool_use_id = "t4",
        .description = "done shell",
        .output_path = "",
        .backgrounded = true,
        .silent = false,
        .started_ms = 400,
        .stop_ctx = &dummy,
        .stop_fn = Noop.stop,
        .scope = scope,
    });
    _ = tasks.settle("b-done", 1, .{ .status = .completed, .exit_code = 0 });

    // Running workflow -> waiting (matches QC getGoalWaitingTasks).
    _ = try tasks.register(.{
        .key = "wf-112233445566",
        .public_id = "wf-112233445566",
        .kind = .local_workflow,
        .owner_agent_id = null,
        .tool_use_id = "t5",
        .description = "running workflow",
        .output_path = "",
        .backgrounded = true,
        .silent = false,
        .started_ms = 500,
        .workflow = .{ .run_id = "wf_112233445566", .workflow_name = "flow" },
        .stop_ctx = &dummy,
        .stop_fn = Noop.stop,
        .scope = scope,
    });

    const waiting = try collectWaitingTasks(a, &tasks);
    try testing.expectEqual(@as(usize, 3), waiting.len);
    try testing.expectEqualStrings("b1", waiting[0].public_id);
    try testing.expectEqualStrings("afg", waiting[1].public_id);
    try testing.expectEqualStrings("wf-112233445566", waiting[2].public_id);
    try testing.expectEqual(Tasks.Kind.local_workflow, waiting[2].kind);
}
