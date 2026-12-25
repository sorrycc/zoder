//! Per-session cron and wakeup scheduler sharing one runtime timer.
//! Follows QC `cron/cronManager.ts` and `cron/cron-scheduler.ts` (without telemetry).

const std = @import("std");
const ids = @import("../../base/ids.zig");
const util = @import("../../base/util.zig");
const c = @import("../../runtime/contracts.zig");
const parser = @import("parser.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Runtime = c.Runtime;

pub const max_jobs: usize = 50;
pub const default_max_age_days: u32 = 7;
pub const wakeup_min_delay_ms: i64 = 60_000;
pub const wakeup_max_delay_ms: i64 = 3_600_000;
const max_loop_md_bytes: usize = 8192;
const check_interval_ms: i64 = 1000;

const sentinel_loop_md = "<<loop.md>>";
const sentinel_loop_md_dynamic = "<<loop.md-dynamic>>";
const sentinel_auto = "<<autonomous-loop>>";
const sentinel_auto_dynamic = "<<autonomous-loop-dynamic>>";

const autonomous_tick_prompt =
    "Autonomous loop tick (dynamic pacing): run the autonomous check using the loop instructions established earlier in this conversation. If you cannot find them, treat this as a no-op tick and end the loop by calling ScheduleWakeup with stop: true.";

pub const CronTask = struct {
    id: [8]u8,
    cron: []const u8,
    prompt: []const u8,
    created_at: i64,
    last_fired_at: ?i64 = null,
    fire_count: u32 = 0,
    max_turns: ?u32 = null,
    recurring: bool = true,
    permanent: bool = false,
    expires_at: ?i64 = null,
    next_fire_at: ?i64 = null,

    fn deinit(t: *CronTask, gpa: Allocator) void {
        gpa.free(t.cron);
        gpa.free(t.prompt);
    }
};

pub const AddOptions = struct {
    recurring: bool = true,
    permanent: bool = false,
    expires_at: ?i64 = null,
    max_turns: ?u32 = null,
};

pub const ScheduleWakeupResult = struct {
    scheduled_at: i64,
    actual_delay_ms: i64,
    was_clamped: bool,
};

const PendingWakeup = struct {
    prompt: []const u8,
    reason: ?[]const u8,
    scheduled_at: i64,
    fire_at: i64,
    inject_loop_md: bool,
    autonomous: bool,

    fn deinit(w: *PendingWakeup, gpa: Allocator) void {
        gpa.free(w.prompt);
        if (w.reason) |r| gpa.free(r);
    }
};

pub const Manager = struct {
    rt: *Runtime,
    gpa: Allocator,
    cwd: []const u8 = "",
    config_dir_name: []const u8 = ".qoder",
    /// False in single-turn `-p` mode where the process exits after the turn.
    can_fire_timers: bool = true,
    jitter: parser.JitterConfig = parser.default_jitter_config,

    /// Checks whether a turn is currently running in the owning session.
    is_busy: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque) bool } = null,
    /// Delivers a fired prompt to the owning session's input queue.
    deliver: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, text: []const u8) void } = null,
    /// Returns the live session working directory (follows EnterWorktree/ExitWorktree).
    get_cwd: ?struct { ptr: *const anyopaque, func: *const fn (*const anyopaque) []const u8 } = null,

    /// Test-only clock override. Null uses wall clock (`Io.Clock.real`).
    clock: ?struct { ptr: ?*anyopaque = null, now_ms: *const fn (?*anyopaque) i64 } = null,
    /// Test-only overrides (populated only when `ZODER_TEST_TOOLS=1`).
    test_cron_fire_ms: ?i64 = null,
    test_wakeup_delay_ms: ?i64 = null,

    tasks: std.ArrayList(CronTask) = .empty,
    wakeup: ?PendingWakeup = null,
    wakeup_max_turns: ?u32 = null,
    wakeup_turns_used: u32 = 0,
    last_loop_md_hash: ?[32]u8 = null,

    timer_id: ?Runtime.TimerId = null,
    stopped: bool = false,

    pub fn init(rt: *Runtime, cwd: []const u8, config_dir_name: []const u8, can_fire_timers: bool) Manager {
        var m: Manager = .{
            .rt = rt,
            .gpa = rt.gpa,
            .cwd = cwd,
            .config_dir_name = config_dir_name,
            .can_fire_timers = can_fire_timers,
        };
        if (std.mem.eql(u8, util.getenv(rt.env, "ZODER_TEST_TOOLS"), "1")) {
            m.test_cron_fire_ms = parsePositiveMs(rt.env, "ZODER_TEST_CRON_FIRE_MS");
            m.test_wakeup_delay_ms = parsePositiveMs(rt.env, "ZODER_TEST_WAKEUP_MS");
        }
        return m;
    }

    pub fn deinit(m: *Manager) void {
        m.stop();
        m.clearTasks();
        if (m.wakeup) |*w| w.deinit(m.gpa);
        m.wakeup = null;
        m.tasks.deinit(m.gpa);
    }

    pub fn stop(m: *Manager) void {
        m.stopped = true;
        if (m.timer_id) |id| {
            m.rt.cancelTimer(id);
            m.timer_id = null;
        }
        if (m.wakeup) |*w| w.deinit(m.gpa);
        m.wakeup = null;
    }

    fn clearTasks(m: *Manager) void {
        for (m.tasks.items) |*t| t.deinit(m.gpa);
        m.tasks.clearRetainingCapacity();
    }

    pub fn nowMs(m: *const Manager) i64 {
        if (m.clock) |clk| return clk.now_ms(clk.ptr);
        return Io.Clock.real.now(m.rt.io).toMilliseconds();
    }

    fn busy(m: *const Manager) bool {
        return if (m.is_busy) |b| b.func(b.ptr) else false;
    }

    fn emit(m: *Manager, text: []const u8) void {
        if (m.deliver) |d| d.func(d.ptr, text);
    }

    // ---- cron tasks ---------------------------------------------------------

    pub fn listTasks(m: *const Manager) []const CronTask {
        return m.tasks.items;
    }

    pub fn addTask(m: *Manager, cron: []const u8, prompt: []const u8, opts: AddOptions) Allocator.Error![8]u8 {
        const uuid = ids.newUuid(m.rt.io);
        var id: [8]u8 = undefined;
        @memcpy(&id, uuid[0..8]);
        const cron_copy = try m.gpa.dupe(u8, cron);
        errdefer m.gpa.free(cron_copy);
        const prompt_copy = try m.gpa.dupe(u8, prompt);
        errdefer m.gpa.free(prompt_copy);

        const now = m.nowMs();
        const next_fire: ?i64 = if (m.test_cron_fire_ms) |ms|
            now + ms
        else if (opts.recurring)
            parser.jitteredNextCronRunMs(cron, now, &id, m.jitter)
        else
            parser.oneShotJitteredNextCronRunMs(cron, now, &id, m.jitter);

        try m.tasks.append(m.gpa, .{
            .id = id,
            .cron = cron_copy,
            .prompt = prompt_copy,
            .created_at = now,
            .max_turns = opts.max_turns,
            .recurring = opts.recurring,
            .permanent = opts.permanent,
            .expires_at = if (opts.permanent) null else opts.expires_at,
            .next_fire_at = next_fire,
        });
        m.stopped = false;
        m.rescheduleTimer();
        return id;
    }

    pub fn removeTask(m: *Manager, id: []const u8) bool {
        for (m.tasks.items, 0..) |*t, i| {
            if (std.mem.eql(u8, &t.id, id)) {
                t.deinit(m.gpa);
                _ = m.tasks.orderedRemove(i);
                m.rescheduleTimer();
                return true;
            }
        }
        return false;
    }

    // ---- one-shot wakeup ----------------------------------------------------

    pub fn scheduleWakeup(
        m: *Manager,
        delay_ms: i64,
        prompt: []const u8,
        reason: ?[]const u8,
        max_turns: ?u32,
    ) Allocator.Error!ScheduleWakeupResult {
        const actual_delay = std.math.clamp(delay_ms, wakeup_min_delay_ms, wakeup_max_delay_ms);
        const was_clamped = actual_delay != delay_ms;

        // Clear any previous wakeup timer while keeping sticky loop budget.
        if (m.wakeup) |*w| w.deinit(m.gpa);
        m.wakeup = null;

        if (max_turns) |mt| {
            if (mt > 0 and m.wakeup_max_turns == null) m.wakeup_max_turns = mt;
        }

        const has_loop_md = hasLoopMdSentinel(prompt);
        const has_auto = hasAutoSentinel(prompt);
        const clean = try stripSentinels(m.gpa, prompt);
        errdefer m.gpa.free(clean);
        const reason_copy = if (reason) |r| try m.gpa.dupe(u8, r) else null;
        errdefer if (reason_copy) |r| m.gpa.free(r);

        const now = m.nowMs();
        const scheduled_at = now + actual_delay;
        const fire_at = now + (m.test_wakeup_delay_ms orelse actual_delay);

        m.wakeup = .{
            .prompt = clean,
            .reason = reason_copy,
            .scheduled_at = scheduled_at,
            .fire_at = fire_at,
            .inject_loop_md = has_loop_md,
            .autonomous = has_auto,
        };
        m.stopped = false;
        m.rescheduleTimer();
        return .{
            .scheduled_at = scheduled_at,
            .actual_delay_ms = actual_delay,
            .was_clamped = was_clamped,
        };
    }

    pub fn cancelWakeup(m: *Manager) bool {
        const had = m.wakeup != null;
        if (m.wakeup) |*w| w.deinit(m.gpa);
        m.wakeup = null;
        m.wakeup_max_turns = null;
        m.wakeup_turns_used = 0;
        m.rescheduleTimer();
        return had;
    }

    /// Call after a turn finishes so any due task or wakeup fires promptly.
    pub fn poke(m: *Manager) void {
        if (m.stopped or m.rt.root_cancel.requested()) return;
        if (m.tasks.items.len == 0 and m.wakeup == null) return;
        m.tick();
        m.rescheduleTimer();
    }

    // ---- shared timer & tick ------------------------------------------------

    fn rescheduleTimer(m: *Manager) void {
        if (m.timer_id) |id| {
            m.rt.cancelTimer(id);
            m.timer_id = null;
        }
        if (m.stopped or m.rt.root_cancel.requested()) return;
        const soonest = m.soonestFireMs() orelse return;
        const now = m.nowMs();
        const remaining = soonest - now;
        const wait_ms: i64 = if (remaining <= 0)
            (if (m.busy()) check_interval_ms else 1)
        else if (m.tasks.items.len > 0)
            @min(remaining, check_interval_ms)
        else
            remaining;
        m.timer_id = m.rt.after(@intCast(@max(wait_ms, 1)), .{ .ctx = m, .func = onTimer }) catch null;
    }

    fn soonestFireMs(m: *const Manager) ?i64 {
        var best: ?i64 = null;
        if (m.wakeup) |w| best = w.fire_at;
        for (m.tasks.items) |t| {
            const nf = t.next_fire_at orelse continue;
            best = if (best) |b| @min(b, nf) else nf;
        }
        return best;
    }

    fn onTimer(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const m: *Manager = @ptrCast(@alignCast(ctx.?));
        m.timer_id = null;
        if (m.stopped) return;
        m.tick();
        m.rescheduleTimer();
    }

    pub fn tick(m: *Manager) void {
        if (m.stopped or m.rt.root_cancel.requested() or m.busy()) return;
        const now = m.nowMs();
        var arena: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        // 1. Check due one-shot wakeup.
        if (m.wakeup) |w| {
            if (now >= w.fire_at) {
                var owned = w;
                m.wakeup = null;
                defer owned.deinit(m.gpa);
                m.fireWakeup(a, &owned, now) catch {};
            }
        }

        // 2. Check due cron tasks.
        var i: usize = 0;
        while (i < m.tasks.items.len) {
            const t = &m.tasks.items[i];
            if (t.next_fire_at == null) {
                t.next_fire_at = if (m.test_cron_fire_ms) |ms|
                    t.created_at + ms
                else if (t.recurring)
                    parser.jitteredNextCronRunMs(t.cron, t.last_fired_at orelse t.created_at, &t.id, m.jitter)
                else
                    parser.oneShotJitteredNextCronRunMs(t.cron, t.created_at, &t.id, m.jitter);
            }
            const next = t.next_fire_at orelse {
                i += 1;
                continue;
            };
            if (now < next) {
                i += 1;
                continue;
            }

            // Budget gate checked before firing so maxTurns=N fires exactly N times.
            if (t.max_turns) |limit| if (t.fire_count >= limit) {
                const msg = std.fmt.allocPrint(
                    a,
                    "Scheduled task {s} stopped: it used {d} of {d} turns. The task has been removed and will not fire again. Do not recreate it unless the user asks; report the stop instead, and mention that a new limit can be set with /loop --max-turns.",
                    .{ &t.id, t.fire_count, limit },
                ) catch "";
                if (msg.len > 0) m.emit(msg);
                t.deinit(m.gpa);
                _ = m.tasks.orderedRemove(i);
                continue;
            };

            const expanded = m.expandCronSentinel(a, t.prompt) catch t.prompt;
            const stamped = withTimestamp(a, expanded, now) catch expanded;
            m.emit(stamped);

            const aged = isRecurringTaskAged(t, now, m.jitter.recurring_max_age_ms);
            if (t.recurring and !aged) {
                t.last_fired_at = now;
                t.fire_count += 1;
                t.next_fire_at = if (m.test_cron_fire_ms) |ms|
                    now + ms
                else
                    parser.jitteredNextCronRunMs(t.cron, now, &t.id, m.jitter);
                i += 1;
            } else {
                t.deinit(m.gpa);
                _ = m.tasks.orderedRemove(i);
            }
        }
    }

    fn fireWakeup(m: *Manager, a: Allocator, w: *const PendingWakeup, now: i64) Allocator.Error!void {
        var final_prompt: []const u8 = w.prompt;
        if (w.inject_loop_md) {
            if (try m.readLoopMd(a)) |md| {
                const body = if (md.truncated)
                    try std.fmt.allocPrint(a, "> WARNING: loop.md was truncated to {d} bytes.\n\n{s}", .{ max_loop_md_bytes, md.content })
                else
                    md.content;
                final_prompt = if (final_prompt.len > 0)
                    try std.fmt.allocPrint(a, "## Loop tasks (from loop.md)\n\n{s}\n\n---\n\n{s}", .{ body, final_prompt })
                else
                    try std.fmt.allocPrint(a, "## Loop tasks (from loop.md)\n\n{s}", .{body});
            }
        }
        if (final_prompt.len == 0) {
            if (w.autonomous) {
                final_prompt = autonomous_tick_prompt;
            } else if (w.inject_loop_md) {
                final_prompt = try std.fmt.allocPrint(
                    a,
                    "Loop tick: the {s}/loop.md task file was scheduled for this loop but no longer exists. End the loop by calling ScheduleWakeup with stop: true, or ask the user how to proceed.",
                    .{m.config_dir_name},
                );
            } else return;
        }

        if (m.wakeup_max_turns) |limit| if (m.wakeup_turns_used >= limit) {
            const used = m.wakeup_turns_used;
            _ = m.cancelWakeup();
            const msg = try std.fmt.allocPrint(
                a,
                "Loop stopped: it used {d} of {d} turns. The dynamic loop has been cancelled and will not wake again. Do not reschedule it unless the user asks; report the stop instead, and mention that a new limit can be set with /loop --max-turns.",
                .{ used, limit },
            );
            m.emit(msg);
            return;
        };

        m.wakeup_turns_used += 1;
        m.emit(try withTimestamp(a, final_prompt, now));
    }

    // ---- sentinel expansion -------------------------------------------------

    const LoopMd = struct { content: []const u8, truncated: bool, hash: [32]u8 };

    fn activeCwd(m: *const Manager) []const u8 {
        return if (m.get_cwd) |g| g.func(g.ptr) else m.cwd;
    }

    fn readLoopMd(m: *const Manager, a: Allocator) Allocator.Error!?LoopMd {
        const dir = m.activeCwd();
        if (dir.len == 0) return null;
        const path = try std.fs.path.join(a, &.{ dir, m.config_dir_name, "loop.md" });
        const st = Io.Dir.cwd().statFile(m.rt.io, path, .{}) catch return null;
        if (st.kind != .file) return null;
        var f = Io.Dir.cwd().openFile(m.rt.io, path, .{}) catch return null;
        defer f.close(m.rt.io);
        var buf: [max_loop_md_bytes + 1]u8 = undefined;
        const total = f.readPositionalAll(m.rt.io, &buf, 0) catch return null;
        const truncated = total > max_loop_md_bytes;
        const slice = if (truncated) util.cutUtf8(buf[0..total], max_loop_md_bytes) else buf[0..total];
        const content = try a.dupe(u8, slice);
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(content, &hash, .{});
        return .{ .content = content, .truncated = truncated, .hash = hash };
    }

    fn expandCronSentinel(m: *Manager, a: Allocator, prompt: []const u8) Allocator.Error![]const u8 {
        const has_md = hasLoopMdSentinel(prompt);
        const has_auto = hasAutoSentinel(prompt);
        if (!has_md and !has_auto) return prompt;
        var result = prompt;
        if (has_md) {
            if (try m.readLoopMd(a)) |md| {
                const first_or_changed = if (m.last_loop_md_hash) |prev| !std.mem.eql(u8, &prev, &md.hash) else true;
                m.last_loop_md_hash = md.hash;
                const injection = if (first_or_changed) blk: {
                    const warn = if (md.truncated)
                        try std.fmt.allocPrint(a, "> WARNING: loop.md was truncated to {d} bytes. Keep the task list concise.\n\n", .{max_loop_md_bytes})
                    else
                        "";
                    break :blk try std.fmt.allocPrint(
                        a,
                        "## Loop tasks (from loop.md)\n\n{s}The user configured a loop-tasks file. Work through the tasks defined below; these are the instructions for this tick and every subsequent tick (the reminder on later fires refers back to this message).\n\n---\n\n{s}\n\n---",
                        .{ warn, md.content },
                    );
                } else "Reminder: continue working through the loop.md tasks from the first fire (the full content is in the cached message-prefix above). Refer back to those instructions.";
                result = try util.replaceAll(a, result, sentinel_loop_md, injection);
                result = try util.replaceAll(a, result, sentinel_loop_md_dynamic, injection);
            } else {
                result = try util.replaceAll(a, result, sentinel_loop_md, "");
                result = try util.replaceAll(a, result, sentinel_loop_md_dynamic, "");
            }
        }
        if (has_auto) {
            result = try util.replaceAll(a, result, sentinel_auto, "");
            result = try util.replaceAll(a, result, sentinel_auto_dynamic, "");
        }
        return util.trimSpace(result);
    }
};

pub fn isRecurringTaskAged(t: *const CronTask, now_ms: i64, max_age_ms: i64) bool {
    if (!t.recurring or t.permanent) return false;
    if (t.expires_at) |exp| return now_ms >= exp;
    if (max_age_ms == 0) return false;
    return now_ms - t.created_at >= max_age_ms;
}

fn withTimestamp(a: Allocator, prompt: []const u8, now_ms: i64) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "[Running scheduled task ({s})]\n{s}", .{
        try parser.formatTimestamp(a, now_ms),
        prompt,
    });
}

fn hasLoopMdSentinel(s: []const u8) bool {
    return std.mem.find(u8, s, sentinel_loop_md) != null or std.mem.find(u8, s, sentinel_loop_md_dynamic) != null;
}

fn hasAutoSentinel(s: []const u8) bool {
    return std.mem.find(u8, s, sentinel_auto) != null or std.mem.find(u8, s, sentinel_auto_dynamic) != null;
}

fn stripSentinels(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        const matched: ?usize = for ([_][]const u8{ sentinel_loop_md, sentinel_loop_md_dynamic, sentinel_auto, sentinel_auto_dynamic }) |tok| {
            if (std.mem.startsWith(u8, s[i..], tok)) break tok.len;
        } else null;
        if (matched) |len| {
            i += len;
            if (i < s.len and s[i] == '\n') i += 1;
        } else {
            try out.append(a, s[i]);
            i += 1;
        }
    }
    const trimmed = util.trimSpace(out.items);
    const copy = try a.dupe(u8, trimmed);
    out.deinit(a);
    return copy;
}

fn parsePositiveMs(env: *const std.process.Environ.Map, key: []const u8) ?i64 {
    const raw = util.trimSpace(util.getenv(env, key));
    if (raw.len == 0) return null;
    const n = std.fmt.parseInt(i64, raw, 10) catch return null;
    return if (n > 0) n else null;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const FakeClock = struct {
    now: i64,
    fn read(ctx: ?*anyopaque) i64 {
        return @as(*const FakeClock, @ptrCast(@alignCast(ctx.?))).now;
    }
};

const Sink = struct {
    gpa: Allocator,
    messages: std.ArrayList([]const u8) = .empty,
    is_busy: bool = false,

    fn deinit(s: *Sink) void {
        for (s.messages.items) |m| s.gpa.free(m);
        s.messages.deinit(s.gpa);
    }

    fn busy(ptr: *anyopaque) bool {
        return @as(*const Sink, @ptrCast(@alignCast(ptr))).is_busy;
    }

    fn push(ptr: *anyopaque, text: []const u8) void {
        const s: *Sink = @ptrCast(@alignCast(ptr));
        const copy = s.gpa.dupe(u8, text) catch return;
        s.messages.append(s.gpa, copy) catch s.gpa.free(copy);
    }
};

test "cron manager: one-shot, recurring, expiry, maxTurns, and busy deferral" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    var clk: FakeClock = .{ .now = 1_750_000_000_000 };
    var sink: Sink = .{ .gpa = testing.allocator };
    defer sink.deinit();

    var m = Manager.init(t.rt, "", ".qoder", true);
    defer m.deinit();
    m.clock = .{ .ptr = &clk, .now_ms = FakeClock.read };
    m.is_busy = .{ .ptr = &sink, .func = Sink.busy };
    m.deliver = .{ .ptr = &sink, .func = Sink.push };
    m.jitter = .{ .recurring_frac = 0, .recurring_cap_ms = 0, .one_shot_max_ms = 0, .one_shot_floor_ms = 0, .one_shot_minute_mod = 0, .recurring_max_age_ms = 7 * parser.ms_per_day };

    const one = try m.addTask("* * * * *", "once", .{ .recurring = false });
    const rec = try m.addTask("* * * * *", "repeat", .{ .recurring = true, .max_turns = 2 });
    try testing.expectEqual(@as(usize, 2), m.listTasks().len);

    // Advance past first minute while busy: nothing fires yet.
    sink.is_busy = true;
    clk.now += 2 * parser.ms_per_minute;
    m.tick();
    try testing.expectEqual(@as(usize, 0), sink.messages.items.len);

    // Become idle and poke: both fire once; one-shot auto-deletes.
    sink.is_busy = false;
    m.poke();
    try testing.expectEqual(@as(usize, 2), sink.messages.items.len);
    try testing.expect(std.mem.find(u8, sink.messages.items[0], "[Running scheduled task (") != null);
    try testing.expect(std.mem.endsWith(u8, sink.messages.items[0], "\nonce"));
    try testing.expect(std.mem.endsWith(u8, sink.messages.items[1], "\nrepeat"));
    try testing.expectEqual(@as(usize, 1), m.listTasks().len);
    try testing.expect(!std.mem.eql(u8, &m.listTasks()[0].id, &one));
    try testing.expectEqualSlices(u8, &rec, &m.listTasks()[0].id);

    // Second fire of recurring task succeeds (fireCount becomes 2).
    clk.now += 2 * parser.ms_per_minute;
    m.tick();
    try testing.expectEqual(@as(usize, 3), sink.messages.items.len);
    try testing.expect(std.mem.endsWith(u8, sink.messages.items[2], "\nrepeat"));
    try testing.expectEqual(@as(usize, 1), m.listTasks().len);

    // Third due tick hits maxTurns=2: retires with budget-exhausted notice, never runs a 3rd time.
    clk.now += 2 * parser.ms_per_minute;
    m.tick();
    try testing.expectEqual(@as(usize, 4), sink.messages.items.len);
    try testing.expect(std.mem.find(u8, sink.messages.items[3], "stopped: it used 2 of 2 turns") != null);
    try testing.expect(std.mem.find(u8, sink.messages.items[3], "/loop --max-turns") != null);
    try testing.expect(std.mem.find(u8, sink.messages.items[3], "--max-credits") == null);
    try testing.expectEqual(@as(usize, 0), m.listTasks().len);

    // Expiry: recurring task ages out after 7 days; permanent task does not.
    _ = try m.addTask("* * * * *", "aged", .{ .recurring = true });
    _ = try m.addTask("* * * * *", "forever", .{ .recurring = true, .permanent = true });
    clk.now += 7 * parser.ms_per_day + parser.ms_per_minute;
    m.tick();
    try testing.expectEqual(@as(usize, 1), m.listTasks().len);
    try testing.expectEqualStrings("forever", m.listTasks()[0].prompt);
}

test "cron manager: wakeup clamping, sticky maxTurns, stop, and autonomous sentinel" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    var clk: FakeClock = .{ .now = 1_750_000_000_000 };
    var sink: Sink = .{ .gpa = testing.allocator };
    defer sink.deinit();

    var m = Manager.init(t.rt, "", ".qoder", true);
    defer m.deinit();
    m.clock = .{ .ptr = &clk, .now_ms = FakeClock.read };
    m.is_busy = .{ .ptr = &sink, .func = Sink.busy };
    m.deliver = .{ .ptr = &sink, .func = Sink.push };

    const low = try m.scheduleWakeup(5_000, "ping", "fast", 2);
    try testing.expect(low.was_clamped and low.actual_delay_ms == 60_000);

    const high = try m.scheduleWakeup(99_000_000, "<<autonomous-loop-dynamic>>", "slow", null);
    try testing.expect(high.was_clamped and high.actual_delay_ms == 3_600_000);
    // Sticky maxTurns survived re-arm with null.
    try testing.expectEqual(@as(?u32, 2), m.wakeup_max_turns);

    // Fire #1 (autonomous sentinel falls back to autonomous tick prompt).
    clk.now += 3_600_000;
    m.tick();
    try testing.expectEqual(@as(usize, 1), sink.messages.items.len);
    try testing.expect(std.mem.find(u8, sink.messages.items[0], "Autonomous loop tick") != null);

    // Re-arm without maxTurns; fire #2 succeeds.
    _ = try m.scheduleWakeup(60_000, "second", "r", null);
    clk.now += 60_000;
    m.tick();
    try testing.expectEqual(@as(usize, 2), sink.messages.items.len);
    try testing.expect(std.mem.endsWith(u8, sink.messages.items[1], "\nsecond"));

    // Re-arm #3 hits sticky maxTurns=2 and emits stop notice instead of waking.
    _ = try m.scheduleWakeup(60_000, "third", "r", null);
    clk.now += 60_000;
    m.tick();
    try testing.expectEqual(@as(usize, 3), sink.messages.items.len);
    try testing.expect(std.mem.find(u8, sink.messages.items[2], "Loop stopped: it used 2 of 2 turns") != null);
    try testing.expect(std.mem.find(u8, sink.messages.items[2], "/loop --max-turns") != null);
    try testing.expect(std.mem.find(u8, sink.messages.items[2], "--max-credits") == null);
    try testing.expectEqual(@as(?u32, null), m.wakeup_max_turns);

    // cancelWakeup reports true when pending and false when idle.
    _ = try m.scheduleWakeup(120_000, "later", "r", 5);
    try testing.expect(m.cancelWakeup());
    try testing.expect(!m.cancelWakeup());
    try testing.expectEqual(@as(?u32, null), m.wakeup_max_turns);
}

test "cron manager: loop.md follows live working directory across worktree switches" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.rt.io, ".", a);
    const main_dir = try std.fs.path.join(a, &.{ root, "main" });
    const wt_dir = try std.fs.path.join(a, &.{ root, "wt" });
    try util.writeFile(t.rt.io, try std.fs.path.join(a, &.{ main_dir, ".qoder", "loop.md" }), "- main task\n");
    try util.writeFile(t.rt.io, try std.fs.path.join(a, &.{ wt_dir, ".qoder", "loop.md" }), "- worktree task\n");

    const CwdBox = struct {
        dir: []const u8,
        fn read(ptr: *const anyopaque) []const u8 {
            return @as(*const @This(), @ptrCast(@alignCast(ptr))).dir;
        }
    };
    var cwd_box: CwdBox = .{ .dir = main_dir };
    var clk: FakeClock = .{ .now = 1_750_000_000_000 };
    var sink: Sink = .{ .gpa = testing.allocator };
    defer sink.deinit();

    var m = Manager.init(t.rt, main_dir, ".qoder", true);
    defer m.deinit();
    m.clock = .{ .ptr = &clk, .now_ms = FakeClock.read };
    m.is_busy = .{ .ptr = &sink, .func = Sink.busy };
    m.deliver = .{ .ptr = &sink, .func = Sink.push };
    m.get_cwd = .{ .ptr = &cwd_box, .func = CwdBox.read };
    m.jitter = .{ .recurring_frac = 0, .recurring_cap_ms = 0, .one_shot_max_ms = 0, .one_shot_floor_ms = 0, .one_shot_minute_mod = 0, .recurring_max_age_ms = 7 * parser.ms_per_day };

    // Cron sentinel reads from main checkout first, sends reminder when unchanged, then follows switch into worktree.
    const cid = try m.addTask("* * * * *", "<<loop.md>>", .{ .recurring = true });
    clk.now += 2 * parser.ms_per_minute;
    m.tick();
    try testing.expectEqual(@as(usize, 1), sink.messages.items.len);
    try testing.expect(std.mem.find(u8, sink.messages.items[0], "- main task") != null);

    clk.now += 2 * parser.ms_per_minute;
    m.tick();
    try testing.expectEqual(@as(usize, 2), sink.messages.items.len);
    try testing.expect(std.mem.find(u8, sink.messages.items[1], "Reminder: continue working through the loop.md tasks") != null);

    cwd_box.dir = wt_dir;
    clk.now += 2 * parser.ms_per_minute;
    m.tick();
    try testing.expectEqual(@as(usize, 3), sink.messages.items.len);
    try testing.expect(std.mem.find(u8, sink.messages.items[2], "- worktree task") != null);
    try testing.expect(m.removeTask(&cid));

    // Wakeup reads from worktree while inside, then returns to main after exit.
    _ = try m.scheduleWakeup(60_000, "<<loop.md-dynamic>>", "wt", null);
    clk.now += 60_000;
    m.tick();
    try testing.expectEqual(@as(usize, 4), sink.messages.items.len);
    try testing.expect(std.mem.find(u8, sink.messages.items[3], "- worktree task") != null);

    cwd_box.dir = main_dir;
    _ = try m.scheduleWakeup(60_000, "<<loop.md-dynamic>>", "main", null);
    clk.now += 60_000;
    m.tick();
    try testing.expectEqual(@as(usize, 5), sink.messages.items.len);
    try testing.expect(std.mem.find(u8, sink.messages.items[4], "- main task") != null);
}
