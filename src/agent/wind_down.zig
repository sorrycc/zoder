//! What happens after the last input: waits for commands and agents in the
//! background, lets the session answer what they report, and stops the rest when
//! that takes too long. Follows QC
//! `thread-manager/thread-session/turn/backgroundWindDown.ts`.
//!
//! The limit counts from the end of the last turn, and every turn starts it
//! again. A command that will end by itself soon enough may do so.

const std = @import("std");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const Background = @import("background.zig");
const Recorder = @import("task_record.zig").Recorder;
const Runtime = c.Runtime;

pub const ceiling_env = "QODERCLI_PRINT_BG_WAIT_CEILING_MS";
const default_ceiling_ms = 600_000;
/// A command stops itself at its deadline; this much later it did not work.
const deadline_slack_ms = 5_000;
/// For tasks that were told to stop.
const stop_limit_ms = 10_000;
/// After a signal, and when the host ends the session, which kills the process
/// five seconds later. MCP servers and hooks need some of the time.
const hurried_limit_ms = 2_000;
const record_limit_ms = 500;

/// The session, which runs the turns.
pub const Session = struct {
    ptr: *anyopaque,
    /// Whether input waits.
    waiting: *const fn (*anyopaque) bool,
    /// Runs one turn for it.
    next: *const fn (*anyopaque) error{OutOfMemory}!void,
    /// Nothing more can succeed, so no report starts a turn.
    hopeless: *const fn (*anyopaque) bool,
    /// Ends without waiting for anybody.
    over: *const fn (*anyopaque) bool,
    /// A hook in the background can still ask for a turn; `idle_ms` is how long
    /// nothing has happened.
    lingers: *const fn (*anyopaque, idle_ms: i64) bool,
};

/// How long an idle session waits for background tasks; 0 has no limit. Only
/// digits count.
pub fn waitCeiling(env: *const std.process.Environ.Map) i64 {
    const text = util.getenv(env, ceiling_env);
    for (text) |ch| if (!std.ascii.isDigit(ch)) return default_ceiling_ms;
    return std.fmt.parseInt(u53, text, 10) catch default_ceiling_ms;
}

/// False when tasks are left that did not end in time. Then the runtime cannot
/// be taken down in order.
pub fn run(rt: *Runtime, tasks: *Tasks, background: *Background, recorder: *Recorder, s: Session, ceiling_ms: i64) error{OutOfMemory}!bool {
    var idle_since = util.monoMs(rt.io);
    while (!rt.root_cancel.requested() and !s.over(s.ptr)) {
        if (s.waiting(s.ptr)) {
            try s.next(s.ptr);
            idle_since = util.monoMs(rt.io);
            continue;
        }
        if (s.hopeless(s.ptr)) break;
        tasks.retry(); // what did not fit into the queue has room now
        if (s.waiting(s.ptr)) continue;
        const idle = util.monoMs(rt.io) - idle_since;
        const tasks_left = tasks.running() > 0 or background.busy() or tasks.hasUndelivered();
        if (!tasks_left) {
            if (!s.lingers(s.ptr, idle)) break;
            try pumpFor(rt, 100);
            continue;
        }
        if (ceiling_ms > 0 and idle >= ceiling_ms) {
            const until = tasks.lastDeadline() orelse 0;
            if (std.Io.Clock.real.now(rt.io).toMilliseconds() > until + deadline_slack_ms) break;
        }
        try pumpFor(rt, if (ceiling_ms > 0 and idle < ceiling_ms) @intCast(@min(500, ceiling_ms - idle)) else 500);
    }
    var hurried = rt.root_cancel.requested();
    // No report starts a turn, and nobody goes on, from here on.
    tasks.closing = true;
    background.close();
    tasks.stopAll(if (hurried) .shutdown else .wait_ceiling);
    var limit = util.monoMs(rt.io) + @as(i64, if (hurried) hurried_limit_ms else stop_limit_ms);
    const left = struct {
        /// Worktrees count until they were checked.
        fn left(t: *Tasks, b: *Background) bool {
            b.tidy();
            return t.running() > 0 or b.starting.count() > 0 or b.agents.homes.busy();
        }
    }.left;
    while (left(tasks, background) and util.monoMs(rt.io) < limit) {
        try pumpFor(rt, 100);
        if (hurried or !rt.root_cancel.requested()) continue;
        // The signal came while they were stopping.
        hurried = true;
        limit = @min(limit, util.monoMs(rt.io) + hurried_limit_ms);
    }
    if (!left(tasks, background)) return true;

    // The records say at least how far it got.
    var written = false;
    try recorder.barrier(.{ .ctx = &written, .func = struct {
        fn on(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
            @as(*bool, @ptrCast(ctx.?)).* = true;
        }
    }.on });
    const end = util.monoMs(rt.io) + record_limit_ms;
    while (!written and util.monoMs(rt.io) < end) try pumpFor(rt, 50);
    return false;
}

/// Handles events, but for no longer than `ms` when there are none.
fn pumpFor(rt: *Runtime, ms: u64) error{OutOfMemory}!void {
    const id = try rt.after(ms, .{});
    rt.pumpOnce();
    rt.cancelTimer(id);
}

test "wind down: how long to wait for tasks" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(600_000, waitCeiling(&env));
    for ([_]struct { []const u8, i64 }{ .{ "0", 0 }, .{ "2500", 2500 }, .{ "-1", 600_000 }, .{ "1e3", 600_000 }, .{ " 5", 600_000 }, .{ "+5", 600_000 }, .{ "1_0", 600_000 }, .{ "99999999999999999999", 600_000 } }) |x| {
        try env.put(ceiling_env, x[0]);
        try std.testing.expectEqual(x[1], waitCeiling(&env));
    }
}
