//! Background tasks: shell commands now, agents in phase 5. Knows their state,
//! emits their frames and tells their owner, exactly once, when they end.
//! Main thread only.

const Tasks = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("contracts.zig");
const Inbox = @import("inbox.zig");
const Allocator = std.mem.Allocator;

pub const Kind = enum { local_bash, local_agent };
pub const Status = enum { running, completed, failed, killed };
pub const StopReason = enum { task_stop, sdk_stop, wait_ceiling, owner_exit, shutdown, time_limit };

/// How long a finished task can still be looked up.
const keep_ms = 30_000;

pub const Task = struct {
    /// Registry key. "a-<agent_id>" for agents, the public id for shells.
    key: []const u8,
    /// What the model knows as `task_id`.
    public_id: []const u8,
    /// Changes when an agent is resumed; guards against late completions.
    run: u64 = 1,
    kind: Kind,
    status: Status = .running,
    /// null for the main conversation.
    owner_agent_id: ?[]const u8,
    tool_use_id: ?[]const u8,
    description: []const u8,
    /// Of a shell task.
    command: []const u8 = "",
    output_path: []const u8,
    /// Visible to stop, never announced.
    silent: bool = false,
    notified: bool = false,
    started_ms: i64,
    ended_ms: ?i64 = null,
    /// Wall clock, when the task is stopped by itself.
    deadline_ms: ?i64 = null,
    agent: ?AgentPart = null,
    stop_reason: ?StopReason = null,
    exit_code: ?i32 = null,
    /// Explains an exit code that is not a failure.
    exit_note: []const u8 = "",
    /// Idempotent. The end arrives later through `settle`.
    stop_ctx: *anyopaque,
    stop_fn: *const fn (*anyopaque, *c.Runtime, StopReason) void,
    /// For frames; retained while the task runs.
    scope: *c.Scope,
};

pub const AgentPart = struct {
    agent_id: []const u8,
    name: []const u8,
    agent_type: []const u8,
    model_key: []const u8,
    result: ?[]const u8 = null,
    waiting_for_shell: bool = false,
};

pub const Outcome = struct {
    status: Status,
    exit_code: ?i32 = null,
    exit_note: []const u8 = "",
    result: ?[]const u8 = null,
};

rt: *c.Runtime,
output: c.Output,
inbox: *Inbox,
/// Receives notifications for the main conversation.
main_input: ?c.MainInput = null,
list: std.ArrayList(*Entry) = .empty,
/// No more notifications: the session is over.
closing: bool = false,
/// Called when a task ended or a notification was delivered.
changed: ?c.Runtime.Cont = null,

/// Owns the strings of its task.
const Entry = struct { arena: std.heap.ArenaAllocator, task: Task };

pub fn deinit(t: *Tasks) void {
    for (t.list.items) |e| t.free(e);
    t.list.deinit(t.rt.gpa);
}

fn free(t: *Tasks, e: *Entry) void {
    if (e.task.status == .running) e.task.scope.release();
    e.arena.deinit();
    t.rt.gpa.destroy(e);
}

/// `b` and eight base-36 digits.
pub fn newShellId(io: std.Io) [9]u8 {
    var random: [5]u8 = undefined;
    io.random(&random);
    var n = std.mem.readInt(u40, &random, .big);
    var out: [9]u8 = undefined;
    out[0] = 'b';
    var i: usize = 8;
    while (i > 0) : (i -= 1) {
        out[i] = "0123456789abcdefghijklmnopqrstuvwxyz"[@intCast(n % 36)];
        n /= 36;
    }
    return out;
}

/// Copies every string of `task` and announces it.
pub fn register(t: *Tasks, task: Task) error{OutOfMemory}!*Task {
    try t.list.ensureUnusedCapacity(t.rt.gpa, 1);
    const e = try t.rt.gpa.create(Entry);
    errdefer t.rt.gpa.destroy(e);
    e.* = .{ .arena = .init(t.rt.gpa), .task = task };
    errdefer e.arena.deinit();
    const a = e.arena.allocator();
    const x = &e.task;
    x.key = try a.dupe(u8, task.key);
    x.public_id = try a.dupe(u8, task.public_id);
    x.owner_agent_id = if (task.owner_agent_id) |s| try a.dupe(u8, s) else null;
    x.tool_use_id = if (task.tool_use_id) |s| try a.dupe(u8, s) else null;
    x.description = try a.dupe(u8, task.description);
    x.command = try a.dupe(u8, task.command);
    x.output_path = try a.dupe(u8, task.output_path);
    x.scope.retain();
    t.list.appendAssumeCapacity(e);
    t.evict();
    if (x.silent) return x;
    t.emitList(x.scope);
    t.emit(x.scope, .{ .type = "system", .subtype = "task_started", .task_id = x.public_id, .tool_use_id = x.tool_use_id, .description = x.description, .task_type = @as([]const u8, @tagName(x.kind)) });
    return x;
}

pub fn find(t: *Tasks, id: []const u8) ?*Task {
    for (t.list.items) |e| if (std.mem.eql(u8, e.task.public_id, id) or std.mem.eql(u8, e.task.key, id)) return &e.task;
    for (t.list.items) |e| if (e.task.agent) |x| if (std.mem.eql(u8, x.agent_id, id) or std.mem.eql(u8, x.name, id)) return &e.task;
    return null;
}

pub fn running(t: *const Tasks) usize {
    var n: usize = 0;
    for (t.list.items) |e| n += @intFromBool(e.task.status == .running);
    return n;
}

/// A finished task whose owner does not know yet.
pub fn hasUndelivered(t: *const Tasks) bool {
    for (t.list.items) |e| if (e.task.status != .running and !e.task.notified and !e.task.silent) return true;
    return false;
}

pub fn ownsLiveShell(t: *const Tasks, agent_id: []const u8) bool {
    for (t.list.items) |e| if (e.task.kind == .local_bash and e.task.status == .running) if (e.task.owner_agent_id) |o| if (std.mem.eql(u8, o, agent_id)) return true;
    return false;
}

/// The latest deadline of the running shells, or null when one has none.
pub fn lastDeadline(t: *const Tasks) ?i64 {
    var out: ?i64 = null;
    for (t.list.items) |e| if (e.task.status == .running) {
        out = @max(out orelse 0, e.task.deadline_ms orelse return null);
    };
    return out;
}

/// Records the end of a run and notifies the owner. False for a stale run.
pub fn settle(t: *Tasks, key: []const u8, run: u64, outcome: Outcome) bool {
    const e = for (t.list.items) |x| {
        if (std.mem.eql(u8, x.task.key, key)) break x;
    } else return false;
    const x = &e.task;
    if (x.run != run or x.status != .running) return false;
    x.status = outcome.status;
    x.exit_code = outcome.exit_code;
    x.exit_note = e.arena.allocator().dupe(u8, outcome.exit_note) catch "";
    x.ended_ms = std.Io.Clock.real.now(t.rt.io).toMilliseconds();
    if (!x.silent) {
        t.emit(x.scope, .{ .type = "system", .subtype = "task_updated", .task_id = x.public_id, .patch = .{ .status = @as([]const u8, @tagName(x.status)), .end_time = x.ended_ms.? } });
        t.emitEnded(x);
        t.emitList(x.scope);
    }
    // Whoever stopped it knows already.
    const told = if (x.stop_reason) |r| r != .time_limit else false;
    if (told or t.closing) x.notified = true;
    if (!x.notified and !x.silent) t.deliver(x);
    x.scope.release();
    if (t.changed) |cont| t.rt.complete(cont, .{});
    return true;
}

/// Tries again to deliver what did not fit into a queue before.
pub fn retry(t: *Tasks) void {
    for (t.list.items) |e| if (e.task.status != .running and !e.task.notified and !e.task.silent) t.deliver(&e.task);
}

fn deliver(t: *Tasks, x: *Task) void {
    var arena: std.heap.ArenaAllocator = .init(t.rt.gpa);
    defer arena.deinit();
    const text = notification(arena.allocator(), x) catch return; // tried again by `retry`
    const item: c.Item = .{ .target_agent_id = x.owner_agent_id, .text = text, .origin = .task_notification };
    if (x.owner_agent_id != null) {
        t.inbox.push(item) catch return;
    } else if (t.main_input) |m| {
        m.push(m.ptr, item) catch return;
    } else return;
    x.notified = true;
}

pub const StopError = error{ NotFound, NotRunning, NotOwner };

/// Asks a task to end. `caller` is null for the main conversation.
pub fn stop(t: *Tasks, id: []const u8, caller: ?[]const u8, reason: StopReason) StopError!*Task {
    const x = t.find(id) orelse return error.NotFound;
    if (caller) |agent| if (x.owner_agent_id == null or !std.mem.eql(u8, x.owner_agent_id.?, agent)) return error.NotOwner;
    if (x.status != .running) return error.NotRunning;
    x.stop_reason = x.stop_reason orelse reason;
    x.stop_fn(x.stop_ctx, t.rt, reason);
    return x;
}

pub fn stopAll(t: *Tasks, reason: StopReason) void {
    for (t.list.items) |e| if (e.task.status == .running) {
        e.task.stop_reason = e.task.stop_reason orelse reason;
        e.task.stop_fn(e.task.stop_ctx, t.rt, reason);
    };
}

fn evict(t: *Tasks) void {
    const now = std.Io.Clock.real.now(t.rt.io).toMilliseconds();
    var i: usize = 0;
    while (i < t.list.items.len) {
        const e = t.list.items[i];
        if (e.task.status != .running and (e.task.notified or e.task.silent) and now - e.task.ended_ms.? > keep_ms) {
            t.free(e);
            _ = t.list.orderedRemove(i);
        } else i += 1;
    }
}

// ---- frames and texts -------------------------------------------------------

fn emit(t: *Tasks, scope: *c.Scope, fields: anytype) void {
    var arena: std.heap.ArenaAllocator = .init(t.rt.gpa);
    defer arena.deinit();
    const v = json.object(arena.allocator(), fields) catch return;
    t.output.emit(t.output.ptr, scope, .{ .system = v });
}

fn emitList(t: *Tasks, scope: *c.Scope) void {
    var arena: std.heap.ArenaAllocator = .init(t.rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tasks = json.emptyArray(a);
    for (t.list.items) |e| if (e.task.status == .running and !e.task.silent) json.push(&tasks, json.object(a, .{
        .task_id = e.task.public_id,
        .task_type = @as([]const u8, @tagName(e.task.kind)),
        .description = e.task.description,
    }) catch return) catch return;
    t.emit(scope, .{ .type = "system", .subtype = "background_tasks_changed", .tasks = tasks });
}

fn emitEnded(t: *Tasks, x: *const Task) void {
    var arena: std.heap.ArenaAllocator = .init(t.rt.gpa);
    defer arena.deinit();
    t.emit(x.scope, .{
        .type = "system",
        .subtype = "task_notification",
        .task_id = x.public_id,
        .tool_use_id = x.tool_use_id,
        // The SDK calls it "stopped".
        .status = @as([]const u8, if (x.status == .killed) "stopped" else @tagName(x.status)),
        .output_file = x.output_path,
        .summary = summary(arena.allocator(), x) catch return,
    });
}

fn summary(a: Allocator, x: *const Task) Allocator.Error![]const u8 {
    const what = if (x.kind == .local_bash) "Background command" else "Background agent";
    switch (x.status) {
        .running => return "",
        .completed => {
            const code = x.exit_code orelse return std.fmt.allocPrint(a, "{s} \"{s}\" completed", .{ what, x.description });
            return std.fmt.allocPrint(a, "{s} \"{s}\" completed (exit code {d}{s}{s})", .{ what, x.description, code, if (x.exit_note.len > 0) ": " else "", x.exit_note });
        },
        .failed => {
            const code = x.exit_code orelse return std.fmt.allocPrint(a, "{s} \"{s}\" failed", .{ what, x.description });
            return std.fmt.allocPrint(a, "{s} \"{s}\" failed with exit code {d}", .{ what, x.description, code });
        },
        .killed => return std.fmt.allocPrint(a, "{s} \"{s}\" was stopped{s}", .{ what, x.description, if (x.stop_reason == .time_limit) " after reaching its background time limit" else "" }),
    }
}

fn xml(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    for (s) |ch| switch (ch) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        else => try out.append(a, ch),
    };
}

/// What the model reads about a finished task.
fn notification(a: Allocator, x: *const Task) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "<task-notification>\n<task-id>{s}</task-id>", .{x.public_id});
    if (x.tool_use_id) |id| try out.print(a, "\n<tool-use-id>{s}</tool-use-id>", .{id});
    if (x.output_path.len > 0) {
        try out.appendSlice(a, "\n<output-file>");
        try xml(a, &out, x.output_path);
        try out.appendSlice(a, "</output-file>");
    }
    try out.print(a, "\n<status>{t}</status>\n<summary>", .{x.status});
    try xml(a, &out, try summary(a, x));
    try out.appendSlice(a, "</summary>");
    if (x.stop_reason == .time_limit) try out.appendSlice(a, "\n<note>If the work in progress still needs it, start it again with `run_in_background` and a longer `timeout`. If it already had the longest `timeout` allowed, do not restart it. Either way, report that it was stopped.</note>");
    try out.appendSlice(a, "\n</task-notification>");
    return out.items;
}

test "tasks: one notification per run, retried when the queue is full" {
    const T = struct {
        frames: usize = 0,
        full: bool = true,
        got: std.ArrayList([]const u8) = .empty,
        stopped: usize = 0,
        fn emitFrame(ctx: *anyopaque, _: *const c.Scope, _: c.Frame) void {
            const x: *@This() = @ptrCast(@alignCast(ctx));
            x.frames += 1;
        }
        fn push(ctx: *anyopaque, i: c.Item) error{ OutOfMemory, Full }!void {
            const x: *@This() = @ptrCast(@alignCast(ctx));
            if (x.full) return error.Full;
            try x.got.append(std.testing.allocator, try std.testing.allocator.dupe(u8, i.text));
        }
        fn stopFn(ctx: *anyopaque, _: *c.Runtime, _: StopReason) void {
            const x: *@This() = @ptrCast(@alignCast(ctx));
            x.stopped += 1;
        }
    };
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var x: T = .{};
    defer {
        for (x.got.items) |s| std.testing.allocator.free(s);
        x.got.deinit(std.testing.allocator);
    }
    var inbox: Inbox = .init(std.testing.allocator);
    defer inbox.deinit();
    const view: c.ToolView = .{};
    const scope = try @import("Scope.zig").create(env.rt, .{ .session_id = "s", .cwd = "/w", .tools = &view });
    defer scope.release();
    var t: Tasks = .{ .rt = env.rt, .output = .{ .ptr = &x, .emit = T.emitFrame }, .inbox = &inbox, .main_input = .{ .ptr = &x, .push = T.push } };
    defer t.deinit();
    const base: Task = .{ .key = "b1", .public_id = "b1", .kind = .local_bash, .owner_agent_id = null, .tool_use_id = "c1", .description = "a & \"b\"", .output_path = "/o", .started_ms = 0, .stop_ctx = &x, .stop_fn = T.stopFn, .scope = scope };
    _ = try t.register(base);
    try std.testing.expect(t.settle("b1", 1, .{ .status = .failed, .exit_code = 3 }));
    try std.testing.expect(!t.settle("b1", 1, .{ .status = .completed }));
    try std.testing.expect(t.hasUndelivered() and x.got.items.len == 0);
    x.full = false;
    t.retry();
    t.retry();
    try std.testing.expectEqual(1, x.got.items.len);
    try std.testing.expectEqualStrings("<task-notification>\n<task-id>b1</task-id>\n<tool-use-id>c1</tool-use-id>\n<output-file>/o</output-file>\n<status>failed</status>\n<summary>Background command \"a &amp; \"b\"\" failed with exit code 3</summary>\n</task-notification>", x.got.items[0]);
    try std.testing.expectEqual(5, x.frames);

    // A task that belongs to an agent.
    var owned = base;
    owned.key = "b2";
    owned.public_id = "b2";
    owned.owner_agent_id = "a1";
    _ = try t.register(owned);
    try std.testing.expect(t.ownsLiveShell("a1") and t.running() == 1);
    try std.testing.expectError(error.NotOwner, t.stop("b2", "a2", .task_stop));
    try std.testing.expectError(error.NotRunning, t.stop("b1", null, .task_stop));
    try std.testing.expectError(error.NotFound, t.stop("zz", null, .task_stop));
    _ = try t.stop("b2", "a1", .task_stop);
    try std.testing.expectEqual(1, x.stopped);
    _ = t.settle("b2", 1, .{ .status = .killed });
    try std.testing.expect(!inbox.hasFor("a1")); // the agent stopped it itself
    owned.key = "b3";
    owned.public_id = "b3";
    _ = try t.register(owned);
    _ = t.settle("b3", 1, .{ .status = .completed, .exit_code = 1, .exit_note = "No matches found" });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try inbox.take("a1", arena.allocator());
    try std.testing.expect(std.mem.find(u8, got[0].text, "completed (exit code 1: No matches found)") != null);
}
