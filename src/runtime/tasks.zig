//! Tasks: shell commands in the background, and agents. Knows their state,
//! emits their frames and tells their owner, exactly once, when they end.
//! Main thread only.

const Tasks = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("contracts.zig");
const Inbox = @import("inbox.zig");
const Allocator = std.mem.Allocator;

pub const Kind = c.TaskKind;
pub const Status = enum { running, completed, failed, killed };
pub const StopReason = enum { task_stop, sdk_stop, user_stop, wait_ceiling, owner_exit, shutdown, time_limit, monitor_timeout, monitor_overload };

/// How long a finished command can still be looked up. Agents stay, because a
/// message can wake them at any time.
const keep_ms = 30_000;
const max_kept_agents = 1000;
/// Of a description or an error in a summary. Results have more room.
const max_summary_part = 64 << 10;

const completion_note = "A task-notification fires each time this agent stops with no live background children of its own. The agent-id identifies this agent across runs. Resuming a completed agent starts a new run with its own task-id.";
const waiting_note = "This agent stopped with background work of its own still running. It may resume on its own when that work completes or reports, and the same task-id notifies again if it does; the result below may be interim.";
const time_limit_note = "If the work in progress still needs it, start it again with `run_in_background` and a longer `timeout`. If it already had the longest `timeout` allowed, do not restart it. Either way, report that it was stopped.";

const limit_text = "Reached the maximum turn limit ({d}); partial progress returned.";

pub const Task = struct {
    /// Registry key. "a-<agent_id>" for agents, the public id for shells.
    key: []const u8,
    /// What the model knows as `task_id`.
    public_id: []const u8,
    /// Set by `register`: one more than the last run with this key. Guards
    /// against late completions.
    run: u64 = 1,
    kind: Kind,
    status: Status = .running,
    /// null for the main conversation.
    owner_agent_id: ?[]const u8,
    tool_use_id: ?[]const u8,
    /// Of an agent, as it was given; can be empty.
    description: []const u8,
    /// Of a shell task.
    command: []const u8 = "",
    /// "" when nothing is written to disk.
    output_path: []const u8,
    /// false for an agent that a tool call waits for.
    backgrounded: bool = true,
    /// Visible to stop, never announced.
    silent: bool = false,
    notified: bool = false,
    started_ms: i64,
    ended_ms: ?i64 = null,
    /// Wall clock, when a shell task is stopped by itself.
    deadline_ms: ?i64 = null,
    agent: ?AgentPart = null,
    workflow: ?WorkflowPart = null,
    stop_reason: ?StopReason = null,
    exit_code: ?i32 = null,
    /// Explains an exit code that is not a failure.
    exit_note: []const u8 = "",
    /// True for Monitor shell tasks (same `local_bash` wire type, monitor summary/events).
    is_monitor: bool = false,
    /// True when a Monitor command produced any stdout bytes.
    has_stdout: bool = false,
    /// Final buffered Monitor output attached to its terminal notification.
    final_event: ?[]const u8 = null,
    /// True when the command was stopped for exceeding the output file size cap.
    output_limit_exceeded: bool = false,
    /// True when the main conversation stopped a subagent's background Bash,
    /// so the subagent must still be notified when it settles.
    notify_owner_on_stop: bool = false,
    /// Idempotent. The end arrives later through `settle`.
    stop_ctx: *anyopaque,
    stop_fn: *const fn (*anyopaque, *c.Runtime, StopReason) void,
    /// For frames; retained until the task settled. That of an agent is the
    /// parent, which it needs again when it is resumed.
    scope: *c.Scope,
};

pub const AgentPart = struct {
    agent_id: []const u8,
    /// Usually the same as the type, so often not unique.
    name: []const u8,
    agent_type: []const u8,
    model_key: []const u8,
    prompt: []const u8 = "",
    /// Where it works; its parent may have moved on when it is resumed.
    cwd: []const u8 = "",
    /// Not its first run: the summary of a failure leaves out its text, and as
    /// in QC there are fewer frames.
    resumed: bool = false,
    /// Told to the host when it is resumed.
    tools: ?[]const []const u8 = null,
    /// What the model reads: the final text, or the error.
    result: ?[]const u8 = null,
    /// Stopped, but its own background commands will wake it.
    waiting_for_shell: bool = false,
    max_turns: ?u32 = null,
    usage: ?AgentUsage = null,
    /// Told: a worktree that was kept.
    worktree_path: ?[]const u8 = null,
    worktree_branch: ?[]const u8 = null,
    /// Behind the usual note in the notification.
    note: ?[]const u8 = null,
    /// The worktree it works in and goes on in, also after it was removed.
    home: ?[]const u8 = null,
};

pub const WorkflowPart = struct {
    run_id: []const u8,
    workflow_name: []const u8,
    /// Pre-formatted `<task-notification>` XML built by `workflow/notification.zig`.
    notification_xml: ?[]const u8 = null,
    /// Error message when status == .failed (for `summary` in SDK frames).
    error_text: ?[]const u8 = null,
};

/// `tokens` is input plus output; cached tokens are part of the input.
pub const AgentUsage = struct { tokens: u64, tool_uses: u32, duration_ms: u64 };

pub const Outcome = struct {
    /// Never `running`.
    status: Status,
    exit_code: ?i32 = null,
    exit_note: []const u8 = "",
    has_stdout: bool = false,
    final_event: ?[]const u8 = null,
    output_limit_exceeded: bool = false,
    // Of agents.
    result: ?[]const u8 = null,
    waiting_for_shell: bool = false,
    /// The limit that ended the run.
    max_turns: ?u32 = null,
    usage: ?AgentUsage = null,
    worktree_path: ?[]const u8 = null,
    worktree_branch: ?[]const u8 = null,
    note: ?[]const u8 = null,
    // Of workflows.
    workflow_xml: ?[]const u8 = null,
    workflow_error: ?[]const u8 = null,
};

rt: *c.Runtime,
output: c.Output,
inbox: *Inbox,
/// Receives notifications for the main conversation.
main_input: ?c.MainInput = null,
/// Runs in the order they were registered.
list: std.ArrayList(*Entry) = .empty,
/// Agents started by the Agent tool that have not settled. Resumed agents and
/// skills take no slot.
slots: u32 = 0,
/// Of the last `background_tasks_changed` frame.
listed: ?u64 = null,
/// No more notifications: the session is over.
closing: bool = false,
/// Called when a task ended or a notification was delivered.
changed: ?c.Runtime.Cont = null,
/// Called when an agent was stopped that had ended and waited for a command.
parked_stop: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, *const Task) void } = null,

/// Owns the strings of its task.
const Entry = struct {
    arena: std.heap.ArenaAllocator,
    task: Task,
    /// Whoever runs it is done.
    settled: bool = false,
    holds_scope: bool = true,
    /// Another run has the same key; lookups find only that one.
    superseded: bool = false,
    stop_claimed: bool = false,

    fn dropScope(e: *Entry) void {
        if (!e.holds_scope) return;
        e.holds_scope = false;
        e.task.scope.release();
    }
};

pub fn deinit(t: *Tasks) void {
    for (t.list.items) |e| t.free(e);
    t.list.deinit(t.rt.gpa);
}

fn free(t: *Tasks, e: *Entry) void {
    e.dropScope();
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

/// `a` and 16 hexadecimal digits: the id of an agent, or of one of its runs.
pub fn newAgentId(io: std.Io) [17]u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    return ("a" ++ std.fmt.bytesToHex(random, .lower)).*;
}

// ---- slots ------------------------------------------------------------------

/// Held from the launch until the agent has settled.
pub const Slot = struct {
    tasks: *Tasks,
    held: bool = true,

    /// Idempotent.
    pub fn release(s: *Slot) void {
        if (!s.held) return;
        s.held = false;
        s.tasks.slots -= 1;
    }
};

/// null when `max` agents are running already. Nobody waits for a slot.
pub fn acquireAgentSlot(t: *Tasks, max: u32) ?Slot {
    if (t.slots >= max) return null;
    t.slots += 1;
    return .{ .tasks = t };
}

// ---- the table --------------------------------------------------------------

/// Copies every string of `task` and announces it. A task with the same key is
/// an earlier run of the same agent.
pub fn register(t: *Tasks, task: Task) error{OutOfMemory}!*Task {
    try t.list.ensureUnusedCapacity(t.rt.gpa, 1);
    const e = try t.rt.gpa.create(Entry);
    errdefer t.rt.gpa.destroy(e);
    e.* = .{ .arena = .init(t.rt.gpa), .task = task };
    errdefer e.arena.deinit();
    const a = e.arena.allocator();
    const x = &e.task;
    inline for (.{ "key", "public_id", "description", "command", "output_path" }) |name| @field(x, name) = try a.dupe(u8, @field(task, name));
    x.owner_agent_id = try dupeOptional(a, task.owner_agent_id);
    x.tool_use_id = try dupeOptional(a, task.tool_use_id);
    if (x.agent) |*g| {
        inline for (.{ "agent_id", "name", "agent_type", "model_key", "prompt", "cwd" }) |name| @field(g, name) = try a.dupe(u8, @field(g, name));
        inline for (.{ "result", "worktree_path", "worktree_branch", "note", "home" }) |name| @field(g, name) = try dupeOptional(a, @field(g, name));
        if (g.tools) |list| {
            const own = try a.alloc([]const u8, list.len);
            for (own, list) |*to, s| to.* = try a.dupe(u8, s);
            g.tools = own;
        }
    }
    if (x.workflow) |*w| {
        w.run_id = try a.dupe(u8, w.run_id);
        w.workflow_name = try a.dupe(u8, w.workflow_name);
        w.notification_xml = try dupeOptional(a, w.notification_xml);
        w.error_text = try dupeOptional(a, w.error_text);
    }
    x.scope.retain();
    for (t.list.items) |old| if (std.mem.eql(u8, old.task.key, x.key)) {
        x.run = @max(x.run, old.task.run + 1);
        old.superseded = true;
        if (old.settled) old.dropScope();
        // The new run takes over what the old one waited for.
        if (old.task.agent) |*g| g.waiting_for_shell = false;
    };
    t.list.appendAssumeCapacity(e);
    t.evict();
    if (x.silent or x.kind == .local_workflow) return x;
    if (x.kind == .local_bash) {
        t.emitList(x.scope);
        // As in QC, subagent shells/monitors do not emit `task_started`.
        if (x.scope.agent_id != null) return x;
    }
    t.emit(x.scope, .{
        .type = "system",
        .subtype = "task_started",
        .task_id = x.public_id,
        .tool_use_id = x.tool_use_id,
        .description = x.description,
        .task_type = @as([]const u8, @tagName(x.kind)),
        .subagent_type = if (x.agent) |g| @as(?[]const u8, g.agent_type) else null,
        .prompt = if (x.agent) |g| @as(?[]const u8, g.prompt) else null,
        .tools = if (x.agent) |g| g.tools else null,
    });
    if (x.kind == .local_agent and x.backgrounded and !resumed(x)) t.emitList(x.scope);
    return x;
}

fn resumed(x: *const Task) bool {
    return if (x.agent) |g| g.resumed else false;
}

/// The output of a running task is somewhere else after all.
pub fn redirect(t: *Tasks, x: *Task, path: []const u8) void {
    _ = t;
    const e: *Entry = @fieldParentPtr("task", x);
    x.output_path = e.arena.allocator().dupe(u8, path) catch return;
}

/// A running agent called a tool. `what` tells about the call; null when nothing
/// is known.
pub fn progress(t: *Tasks, x: *const Task, tool: []const u8, what: ?[]const u8) void {
    if (x.silent or x.status != .running) return;
    t.emit(x.scope, .{
        .type = "system",
        .subtype = "task_progress",
        .task_id = x.public_id,
        .tool_use_id = x.tool_use_id,
        .description = what orelse x.description,
        .last_tool_name = tool,
        .subagent_type = if (x.agent) |g| @as(?[]const u8, g.agent_type) else null,
    });
}

fn dupeOptional(a: Allocator, s: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (s) |x| try a.dupe(u8, x) else null;
}

/// By task id, key, agent id or name. A name that several agents have finds
/// none of them.
pub fn find(t: *Tasks, id: []const u8) ?*Task {
    for (t.list.items) |e| if (!e.superseded and (std.mem.eql(u8, e.task.public_id, id) or std.mem.eql(u8, e.task.key, id))) return &e.task;
    var found: ?*Task = null;
    for (t.list.items) |e| if (!e.superseded) if (e.task.agent) |g| {
        if (std.mem.eql(u8, g.agent_id, id)) return &e.task;
        if (!std.mem.eql(u8, g.name, id)) continue;
        if (found != null) return null;
        found = &e.task;
    };
    return found;
}

pub const Recipient = union(enum) { none, many, one: *Task };

/// The agent that a message goes to, by agent id or name.
pub fn recipient(t: *Tasks, to: []const u8) Recipient {
    var found: Recipient = .none;
    for (t.list.items) |e| if (!e.superseded and !e.task.silent) if (e.task.agent) |g| {
        if (std.mem.eql(u8, g.agent_id, to)) return .{ .one = &e.task };
        if (!std.mem.eql(u8, g.name, to)) continue;
        found = if (found == .none) .{ .one = &e.task } else .many;
    };
    return found;
}

/// The latest run of an agent.
pub fn agentById(t: *const Tasks, agent_id: []const u8) ?*Task {
    for (t.list.items) |e| if (!e.superseded) if (e.task.agent) |g| if (std.mem.eql(u8, g.agent_id, agent_id)) return &e.task;
    return null;
}

/// A currently running workflow with `run_id`, if any.
pub fn findRunningWorkflowByRunId(t: *const Tasks, run_id: []const u8) ?*Task {
    for (t.list.items) |e| if (!e.superseded and e.task.kind == .local_workflow and e.task.status == .running) {
        if (e.task.workflow) |w| if (std.mem.eql(u8, w.run_id, run_id)) return &e.task;
    };
    return null;
}

/// Removes finished workflow entries for `run_id` before resuming it (matching QC).
pub fn removeFinishedWorkflowByRunId(t: *Tasks, run_id: []const u8) void {
    var i: usize = 0;
    while (i < t.list.items.len) {
        const e = t.list.items[i];
        if (e.task.kind == .local_workflow and e.task.status != .running and e.settled) {
            if (e.task.workflow) |w| if (std.mem.eql(u8, w.run_id, run_id)) {
                t.free(e);
                _ = t.list.orderedRemove(i);
                continue;
            };
        }
        i += 1;
    }
}

/// Stops all running workflow tasks (e.g. on interrupt).
pub fn stopWorkflows(t: *Tasks, reason: StopReason) void {
    for (t.list.items) |e| {
        if (e.task.kind == .local_workflow and e.task.status == .running) t.end(e, reason);
    }
}

/// Whether a run, or a command that its agent owns, has not ended yet.
pub fn ending(t: *const Tasks, key: []const u8, run: u64) bool {
    const e = t.entry(key, run) orelse return false;
    return !e.settled or (if (e.task.agent) |g| t.commandsOf(g.agent_id) else false);
}

/// Also those that were told to stop.
fn commandsOf(t: *const Tasks, agent_id: []const u8) bool {
    for (t.list.items) |e| if (!e.settled and ownedBy(&e.task, agent_id)) return true;
    return false;
}

fn ownedBy(x: *const Task, agent_id: []const u8) bool {
    const owner = x.owner_agent_id orelse return false;
    return x.kind == .local_bash and std.mem.eql(u8, owner, agent_id);
}

/// Whether a command of the agent still runs, or ended and it does not know.
pub fn waitsForShell(t: *const Tasks, agent_id: []const u8) bool {
    for (t.list.items) |e| if (ownedBy(&e.task, agent_id) and (e.task.status == .running or undelivered(&e.task))) return true;
    return t.inbox.has(agent_id, .notices);
}

fn entry(t: *const Tasks, key: []const u8, run: u64) ?*Entry {
    for (t.list.items) |e| if (e.task.run == run and std.mem.eql(u8, e.task.key, key)) return e;
    return null;
}

/// Tasks that still do something. Killed agents count until they settled.
pub fn running(t: *const Tasks) usize {
    var n: usize = 0;
    for (t.list.items) |e| n += @intFromBool(!e.settled);
    return n;
}

pub fn runningShells(t: *const Tasks) usize {
    var n: usize = 0;
    for (t.list.items) |e| n += @intFromBool(e.task.kind == .local_bash and !e.settled);
    return n;
}

/// A finished task whose owner does not know yet.
pub fn hasUndelivered(t: *const Tasks) bool {
    for (t.list.items) |e| if (undelivered(&e.task)) return true;
    return false;
}

fn undelivered(x: *const Task) bool {
    return x.status != .running and !x.notified and !x.silent;
}

pub fn ownsLiveShell(t: *const Tasks, agent_id: []const u8) bool {
    for (t.list.items) |e| if (ownedShell(&e.task, agent_id)) return true;
    return false;
}

fn ownedShell(x: *const Task, agent_id: []const u8) bool {
    return x.status == .running and ownedBy(x, agent_id);
}

/// Whether an agent or a command that was started in the workspace at `root`
/// can still write there. Agents with a worktree of their own do not count.
pub fn worksIn(t: *const Tasks, root: []const u8) bool {
    for (t.list.items) |e| {
        const waits = if (e.task.agent) |g| g.waiting_for_shell else false;
        if ((e.settled and !waits) or !e.holds_scope) continue;
        if (e.task.agent) |g| if (g.home != null) continue;
        const w = &e.task.scope.workspace;
        if (w.clean_git_env and std.mem.eql(u8, w.root, root)) return true;
    }
    return false;
}

/// The latest deadline of the running background Bash shells, or null when one
/// has none. Monitors do not extend past the print wait ceiling on their own.
pub fn lastDeadline(t: *const Tasks) ?i64 {
    var out: ?i64 = null;
    for (t.list.items) |e| if (e.task.kind == .local_bash and !e.task.is_monitor and e.task.status == .running) {
        out = @max(out orelse 0, e.task.deadline_ms orelse return null);
    };
    return out;
}

/// Records the end of a run and notifies the owner. Every run ends with it,
/// also after `stop`. False when that changed nothing any more.
pub fn settle(t: *Tasks, key: []const u8, run: u64, outcome: Outcome) bool {
    std.debug.assert(outcome.status != .running);
    const e = t.entry(key, run) orelse return false;
    if (e.settled) return false;
    e.settled = true;
    const x = &e.task;
    defer {
        if (x.agent == null or x.silent or e.superseded or x.status == .killed) e.dropScope();
        if (t.changed) |cont| t.rt.complete(cont, .{});
    }
    if (x.status != .running) return false; // stopped, and that was told
    const a = e.arena.allocator();
    x.status = outcome.status;
    x.exit_code = outcome.exit_code;
    x.exit_note = a.dupe(u8, outcome.exit_note) catch "";
    x.has_stdout = outcome.has_stdout;
    x.final_event = dupeOptional(a, outcome.final_event) catch null;
    x.output_limit_exceeded = outcome.output_limit_exceeded;
    x.ended_ms = std.Io.Clock.real.now(t.rt.io).toMilliseconds();
    if (x.agent) |*g| {
        g.result = dupeOptional(a, outcome.result) catch null;
        g.waiting_for_shell = outcome.waiting_for_shell and x.backgrounded and !e.superseded;
        g.max_turns = outcome.max_turns;
        g.usage = outcome.usage;
        g.worktree_path = dupeOptional(a, outcome.worktree_path) catch null;
        g.worktree_branch = dupeOptional(a, outcome.worktree_branch) catch null;
        g.note = dupeOptional(a, outcome.note) catch null;
        if (x.status == .killed) {
            t.told(e);
            return true;
        }
    }
    if (x.workflow) |*w| {
        w.notification_xml = dupeOptional(a, outcome.workflow_xml) catch null;
        w.error_text = dupeOptional(a, outcome.workflow_error) catch null;
        if (x.status == .killed) {
            t.toldWorkflow(e);
            return true;
        }
    }
    if (!x.silent) t.emitEnd(x);
    // Whoever stopped it knows already, and a tool call has its own result,
    // except when the main conversation stops a subagent's background command.
    const known = if (x.stop_reason) |r| r != .time_limit else false;
    if ((known and !x.notify_owner_on_stop) or t.closing or !x.backgrounded) x.notified = true;
    if (undelivered(x)) t.deliver(x);
    t.releaseOwner(x);
    return true;
}

/// The worktree that a running agent got.
pub fn moveIn(t: *Tasks, x: *Task, path: []const u8, cwd: []const u8) error{OutOfMemory}!void {
    _ = t;
    const e: *Entry = @fieldParentPtr("task", x);
    const a = e.arena.allocator();
    const own = try a.dupe(u8, cwd);
    x.agent.?.home = try a.dupe(u8, path);
    x.agent.?.cwd = own;
}

/// An agent that waits for its commands does so no longer when the last one
/// ended without a report, because somebody stopped it.
fn releaseOwner(t: *Tasks, x: *const Task) void {
    const id = x.owner_agent_id orelse return;
    const owner = t.agentById(id) orelse return;
    if (owner.agent.?.waiting_for_shell and !t.waitsForShell(id)) owner.agent.?.waiting_for_shell = false;
}

pub fn markNotified(t: *Tasks, key: []const u8, run: u64) void {
    if (t.entry(key, run)) |e| e.task.notified = true;
}

/// True exactly once per run; decides who emits the "stopped" frame.
pub fn claimStopped(t: *Tasks, key: []const u8, run: u64) bool {
    const e = t.entry(key, run) orelse return false;
    defer e.stop_claimed = true;
    return !e.stop_claimed;
}

/// Tries again to deliver what did not fit into a queue before.
pub fn retry(t: *Tasks) void {
    for (t.list.items) |e| if (undelivered(&e.task)) t.deliver(&e.task);
}

fn deliver(t: *Tasks, x: *Task) void {
    if (x.owner_agent_id) |id| if (t.agentById(id)) |owner| if (owner.status != .running and !owner.agent.?.waiting_for_shell) {
        x.notified = true; // nobody reads it any more
        return;
    };
    var arena: std.heap.ArenaAllocator = .init(t.rt.gpa);
    defer arena.deinit();
    const text = notification(arena.allocator(), x) catch return; // tried again by `retry`
    const item: c.Item = .{ .target_agent_id = x.owner_agent_id, .text = text, .origin = .{ .task_notification = x.kind } };
    if (x.owner_agent_id != null) {
        t.inbox.push(item) catch return;
    } else if (t.main_input) |m| {
        m.push(m.ptr, item) catch return;
    } else return;
    if (x.owner_agent_id != null) if (t.changed) |cont| t.rt.complete(cont, .{});
    x.notified = true;
}

/// Enqueues one intermediate Monitor stdout or housekeeping event.
/// Returns true if the event was accepted by the destination queue.
pub fn emitMonitorEvent(t: *Tasks, owner_agent_id: ?[]const u8, task_id: []const u8, description: []const u8, event: []const u8) bool {
    if (t.closing) return false;
    if (owner_agent_id) |id| if (t.agentById(id)) |owner| if (owner.status != .running and !owner.agent.?.waiting_for_shell) return false;
    var arena: std.heap.ArenaAllocator = .init(t.rt.gpa);
    defer arena.deinit();
    const text = buildMonitorEventNotificationXml(arena.allocator(), task_id, description, event) catch return false;
    const item: c.Item = .{ .target_agent_id = owner_agent_id, .text = text, .origin = .monitor_event };
    if (owner_agent_id != null) {
        if (text.len > Inbox.max_item_bytes) return false;
        t.inbox.push(item) catch return false;
        if (t.changed) |cont| t.rt.complete(cont, .{});
        return true;
    } else if (t.main_input) |m| {
        m.push(m.ptr, item) catch return false;
        return true;
    }
    return false;
}

/// Enqueues a statusless stall-detection ping for a background Bash command.
pub fn emitBashStallNotification(t: *Tasks, owner_agent_id: ?[]const u8, text: []const u8) bool {
    if (t.closing) return false;
    if (owner_agent_id) |id| if (t.agentById(id)) |owner| if (owner.status != .running and !owner.agent.?.waiting_for_shell) return false;
    const item: c.Item = .{ .target_agent_id = owner_agent_id, .text = text, .origin = .{ .task_notification = .local_bash } };
    if (owner_agent_id != null) {
        if (text.len > Inbox.max_item_bytes) return false;
        t.inbox.push(item) catch return false;
        if (t.changed) |cont| t.rt.complete(cont, .{});
        return true;
    } else if (t.main_input) |m| {
        m.push(m.ptr, item) catch return false;
        return true;
    }
    return false;
}

pub fn buildMonitorEventNotificationXml(a: Allocator, task_id: []const u8, description: []const u8, event: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<task-notification>\n<task-id>");
    try xml(a, &out, task_id);
    try out.appendSlice(a, "</task-id>\n<summary>Monitor event: \"");
    try xml(a, &out, util.cutUtf8(description, max_summary_part));
    try out.appendSlice(a, "\"</summary>\n<event>");
    try xml(a, &out, event);
    try out.appendSlice(a, "</event>\n</task-notification>");
    return out.items;
}

/// True when a Monitor task is already stopping or has exited.
pub fn isStoppingOrExited(t: *const Tasks, key: []const u8) bool {
    for (t.list.items) |e| if (!e.superseded and std.mem.eql(u8, e.task.key, key)) {
        return e.settled or e.task.status != .running or e.task.stop_reason != null;
    };
    return true;
}

/// Stops a Monitor for expiry or overload without requiring a caller lookup.
pub fn stopForMonitor(t: *Tasks, key: []const u8, reason: StopReason) void {
    for (t.list.items) |e| if (!e.superseded and std.mem.eql(u8, e.task.key, key)) {
        if (e.settled or e.task.status != .running) return;
        t.end(e, reason);
        return;
    };
}

// ---- stopping ---------------------------------------------------------------

pub const StopError = error{ NotFound, NotRunning, NotOwner };

/// Asks a task to end. `caller` is null for the main conversation. A shell
/// counts as running until it ended; an agent counts as killed at once.
pub fn stop(t: *Tasks, id: []const u8, caller: ?[]const u8, reason: StopReason) StopError!*Task {
    const x = t.find(id) orelse return error.NotFound;
    if (x.is_monitor and x.status == .killed) return error.NotFound;
    if (caller) |agent| if (x.owner_agent_id == null or !std.mem.eql(u8, x.owner_agent_id.?, agent)) return error.NotOwner;
    const parked = if (x.agent) |g| g.waiting_for_shell else false;
    if (x.status != .running and !parked) return error.NotRunning;
    if (caller == null and x.kind == .local_bash and !x.is_monitor and x.owner_agent_id != null and (reason == .task_stop or reason == .sdk_stop)) {
        x.notify_owner_on_stop = true;
    }
    t.end(@fieldParentPtr("task", x), reason);
    return x;
}

/// Includes agents that wait for a command.
pub fn stopAll(t: *Tasks, reason: StopReason) void {
    for (t.list.items) |e| {
        const parked = if (e.task.agent) |g| g.waiting_for_shell else false;
        if (e.task.status == .running or parked) t.end(e, reason);
    }
}

/// Those of an agent that will not read what they report.
pub fn stopOwnedShells(t: *Tasks, agent_id: []const u8) void {
    for (t.list.items) |e| if (ownedShell(&e.task, agent_id)) t.end(e, .owner_exit);
}

fn end(t: *Tasks, e: *Entry, reason: StopReason) void {
    const x = &e.task;
    x.stop_reason = x.stop_reason orelse reason;
    const parked = x.status != .running;
    if (x.kind == .local_workflow) {
        x.status = .killed;
        x.ended_ms = std.Io.Clock.real.now(t.rt.io).toMilliseconds();
        t.toldWorkflow(e);
        if (!parked) x.stop_fn(x.stop_ctx, t.rt, reason);
        return;
    }
    if (!parked) x.stop_fn(x.stop_ctx, t.rt, reason);
    if (x.agent == null) return;
    // What it was told while it worked has no reader any more.
    t.inbox.purge(x.agent.?.agent_id);
    t.stopOwnedShells(x.agent.?.agent_id);
    x.status = .killed;
    x.ended_ms = std.Io.Clock.real.now(t.rt.io).toMilliseconds();
    t.told(e);
    if (!parked) return;
    if (t.parked_stop) |f| f.func(f.ptr, x);
    e.dropScope();
}

fn toldWorkflow(t: *Tasks, e: *Entry) void {
    const x = &e.task;
    x.notified = true;
    if (!t.claimStopped(x.key, x.run) or x.silent) return;
    if (x.stop_reason == .task_stop or x.stop_reason == .sdk_stop) {
        t.emitUpdated(x);
        t.emitNotification(x);
        t.emitList(x.scope);
        return;
    }
    // Wait ceiling / shutdown / user_stop: emit task_notification only (QC backgroundWindDown.ts).
    t.emitNotification(x);
}

/// The session stopped it, nobody asked for that.
fn forced(x: *const Task) bool {
    return x.stop_reason == .wait_ceiling or x.stop_reason == .shutdown;
}

/// The frames of an agent that was stopped. The model is not notified.
fn told(t: *Tasks, e: *Entry) void {
    const x = &e.task;
    x.agent.?.waiting_for_shell = false;
    x.notified = true;
    if (!t.claimStopped(x.key, x.run) or x.silent) return;
    // Canceled together with the call that waits for it.
    if (!x.backgrounded and x.stop_reason == null) return t.emitNotification(x);
    if (forced(x)) t.emitList(x.scope);
    t.emitUpdated(x);
    t.emitNotification(x);
    t.emitList(x.scope);
}

fn evict(t: *Tasks) void {
    const now = std.Io.Clock.real.now(t.rt.io).toMilliseconds();
    var agents: usize = 0;
    for (t.list.items) |e| agents += @intFromBool(reachable(e));
    var i: usize = 0;
    while (i < t.list.items.len) {
        const e = t.list.items[i];
        const waiting = if (e.task.agent) |g| g.waiting_for_shell else false;
        const kept = reachable(e) and agents <= max_kept_agents;
        if (e.settled and !waiting and !kept and !undelivered(&e.task) and now - e.task.ended_ms.? > keep_ms) {
            agents -= @intFromBool(reachable(e));
            t.free(e);
            _ = t.list.orderedRemove(i);
        } else i += 1;
    }
}

/// An agent that messages can name.
fn reachable(e: *const Entry) bool {
    return e.task.agent != null and !e.superseded and !e.task.silent;
}

// ---- frames and texts -------------------------------------------------------

fn emit(t: *Tasks, scope: *c.Scope, fields: anytype) void {
    var arena: std.heap.ArenaAllocator = .init(t.rt.gpa);
    defer arena.deinit();
    const v = json.object(arena.allocator(), fields) catch return;
    t.output.emit(t.output.ptr, scope, .{ .system = v });
}

/// The order differs, as in QC.
fn emitEnd(t: *Tasks, x: *const Task) void {
    if (x.kind == .local_workflow) return t.emitNotification(x);
    if (!x.backgrounded or resumed(x)) return t.emitNotification(x);
    if (x.kind == .local_agent) t.emitList(x.scope);
    t.emitUpdated(x);
    t.emitNotification(x);
    if (x.kind == .local_bash) t.emitList(x.scope);
}

/// The background tasks that run now, unless that was the last thing said.
fn emitList(t: *Tasks, scope: *c.Scope) void {
    var arena: std.heap.ArenaAllocator = .init(t.rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tasks = json.emptyArray(a);
    var hash: std.hash.Wyhash = .init(0);
    for (t.list.items) |e| {
        const x = &e.task;
        if (x.status != .running or x.silent or !x.backgrounded) continue;
        json.push(&tasks, json.object(a, .{
            .task_id = x.public_id,
            .task_type = @as([]const u8, @tagName(x.kind)),
            .description = x.description,
        }) catch return) catch return;
        for ([_][]const u8{ x.public_id, x.description }) |s| {
            hash.update(s);
            hash.update("\x00");
        }
    }
    const now = hash.final();
    if (t.listed == now) return;
    t.listed = now;
    t.emit(scope, .{ .type = "system", .subtype = "background_tasks_changed", .tasks = tasks });
}

fn emitUpdated(t: *Tasks, x: *const Task) void {
    t.emit(x.scope, .{ .type = "system", .subtype = "task_updated", .task_id = x.public_id, .patch = .{ .status = @as([]const u8, @tagName(x.status)), .end_time = x.ended_ms.? } });
}

fn emitNotification(t: *Tasks, x: *const Task) void {
    var arena: std.heap.ArenaAllocator = .init(t.rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // These have shorter texts.
    const plain = if (x.kind == .local_agent)
        x.status == .killed or !x.backgrounded
    else if (x.kind == .local_workflow)
        x.status == .killed
    else if (x.is_monitor)
        x.status == .killed and !x.output_limit_exceeded and x.stop_reason != null
    else
        x.status == .killed and (x.stop_reason == .owner_exit or x.stop_reason == .task_stop or x.stop_reason == .sdk_stop);
    const limit = if (x.agent) |g| g.max_turns else null;
    const text = if (!plain) summary(a, x) else if (limit) |n| std.fmt.allocPrint(a, "{s}: " ++ limit_text, .{ x.description, n }) else x.description;
    const forced_no_ctx = (x.agent != null or x.kind == .local_workflow) and forced(x);
    t.emit(x.scope, .{
        .type = "system",
        .subtype = "task_notification",
        .task_id = x.public_id,
        .tool_use_id = if (forced_no_ctx) null else x.tool_use_id,
        // The SDK calls it "stopped".
        .status = @as([]const u8, if (x.status == .killed) "stopped" else @tagName(x.status)),
        .output_file = if (x.backgrounded and !forced_no_ctx) x.output_path else "",
        .summary = text catch return,
    });
}

fn summary(a: Allocator, x: *const Task) Allocator.Error![]const u8 {
    if (x.agent) |g| return agentSummary(a, x, g);
    if (x.kind == .local_workflow) {
        const what = if (x.description.len > 0) x.description else "Dynamic workflow";
        return switch (x.status) {
            .running => "",
            .completed => std.fmt.allocPrint(a, "Dynamic workflow \"{s}\" completed", .{what}),
            .failed => blk: {
                const err_txt = if (x.workflow) |w| w.error_text else null;
                break :blk std.fmt.allocPrint(a, "Dynamic workflow \"{s}\" failed: {s}", .{
                    what,
                    if (err_txt != null and err_txt.?.len > 0) err_txt.? else "Unknown error",
                });
            },
            .killed => std.fmt.allocPrint(a, "Dynamic workflow \"{s}\" was stopped", .{what}),
        };
    }
    const what = x.description;
    if (x.output_limit_exceeded) return std.fmt.allocPrint(a, "Background command \"{s}\" was stopped: output file exceeded 5 GB", .{what});
    if (x.is_monitor) return monitorSummary(a, x);
    switch (x.status) {
        .running => return "",
        .completed => {
            const code = x.exit_code orelse return std.fmt.allocPrint(a, "Background command \"{s}\" completed", .{what});
            return std.fmt.allocPrint(a, "Background command \"{s}\" completed (exit code {d}{s}{s})", .{ what, code, if (x.exit_note.len > 0) ": " else "", x.exit_note });
        },
        .failed => {
            const code = x.exit_code orelse return std.fmt.allocPrint(a, "Background command \"{s}\" failed", .{what});
            return std.fmt.allocPrint(a, "Background command \"{s}\" failed with exit code {d}", .{ what, code });
        },
        .killed => return std.fmt.allocPrint(a, "Background command \"{s}\" was stopped{s}", .{ what, if (x.stop_reason == .time_limit) " after reaching its background time limit" else "" }),
    }
}

fn monitorSummary(a: Allocator, x: *const Task) Allocator.Error![]const u8 {
    const what = x.description;
    switch (x.status) {
        .running => return "",
        .completed => {
            const has_output = x.has_stdout or (x.final_event != null and x.final_event.?.len > 0);
            if (!has_output) {
                const code = x.exit_code orelse return std.fmt.allocPrint(a, "Monitor \"{s}\" ended without producing output", .{what});
                return std.fmt.allocPrint(a, "Monitor \"{s}\" ended without producing output (exit {d})", .{ what, code });
            }
            return std.fmt.allocPrint(a, "Monitor \"{s}\" stream ended", .{what});
        },
        .failed => {
            const code = x.exit_code orelse return std.fmt.allocPrint(a, "Monitor \"{s}\" script failed", .{what});
            return std.fmt.allocPrint(a, "Monitor \"{s}\" script failed (exit {d})", .{ what, code });
        },
        .killed => return std.fmt.allocPrint(a, "Monitor \"{s}\" stopped", .{what}),
    }
}

fn agentSummary(a: Allocator, x: *const Task, g: AgentPart) Allocator.Error![]const u8 {
    const label = util.cutUtf8(if (util.trimSpace(x.description).len > 0) x.description else g.agent_type, max_summary_part);
    if (g.max_turns) |n| return std.fmt.allocPrint(a, "Agent \"{s}\": " ++ limit_text, .{ label, n });
    switch (x.status) {
        .running => return "",
        .completed => return std.fmt.allocPrint(a, "Agent \"{s}\" {s}", .{ label, if (g.waiting_for_shell) "is waiting on its own background work" else "finished" }),
        .failed => {
            if (g.resumed) return std.fmt.allocPrint(a, "Agent \"{s}\" failed", .{label});
            const why = util.cutUtf8(g.result orelse "", max_summary_part);
            return std.fmt.allocPrint(a, "Agent \"{s}\" failed: {s}", .{ label, if (why.len > 0) why else "Unknown error" });
        },
        .killed => return std.fmt.allocPrint(a, "Agent \"{s}\" was stopped", .{label}),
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

fn tag(a: Allocator, out: *std.ArrayList(u8), comptime name: []const u8, text: []const u8) Allocator.Error!void {
    try out.appendSlice(a, "\n<" ++ name ++ ">");
    try xml(a, out, text);
    try out.appendSlice(a, "</" ++ name ++ ">");
}

/// What the model reads about a finished task, at most `Inbox.max_item_bytes`.
fn notification(a: Allocator, x: *const Task) Allocator.Error![]const u8 {
    if (x.workflow) |w| if (w.notification_xml) |custom| return a.dupe(u8, custom);
    var head: std.ArrayList(u8) = .empty;
    if (x.notify_owner_on_stop and x.status == .killed and x.agent == null) {
        try head.appendSlice(a, "<task-notification>\n<task-id>");
        try xml(a, &head, x.public_id);
        try head.appendSlice(a, "</task-id>");
        if (x.tool_use_id) |id| if (id.len > 0) {
            try head.appendSlice(a, "\n<tool-use-id>");
            try xml(a, &head, id);
            try head.appendSlice(a, "</tool-use-id>");
        };
        try head.appendSlice(a, "\n<status>stopped</status>\n<summary>Task \"");
        try xml(a, &head, util.cutUtf8(x.description, max_summary_part));
        try head.appendSlice(a, "\" was stopped by main session</summary>\n</task-notification>");
        return head.items;
    }
    try head.print(a, "<task-notification>\n<task-id>{s}</task-id>", .{x.public_id});
    if (x.agent) |g| try tag(a, &head, "agent-id", g.agent_id);
    if (x.tool_use_id) |id| try head.print(a, "\n<tool-use-id>{s}</tool-use-id>", .{id});
    if (x.output_path.len > 0) try tag(a, &head, "output-file", x.output_path);
    try head.print(a, "\n<status>{t}</status>", .{x.status});
    try tag(a, &head, "summary", try summary(a, x));
    if (x.final_event) |ev| if (ev.len > 0) try tag(a, &head, "event", ev);
    if (x.stop_reason == .time_limit) try tag(a, &head, "note", time_limit_note);

    var tail: std.ArrayList(u8) = .empty;
    if (x.agent) |g| {
        const usual = if (g.waiting_for_shell and g.max_turns == null) waiting_note else completion_note;
        try tag(a, &head, "note", if (g.note) |more| try std.fmt.allocPrint(a, "{s} {s}", .{ usual, more }) else usual);
        if (g.usage) |u| try tail.print(a, "\n<usage><subagent_tokens>{d}</subagent_tokens><tool_uses>{d}</tool_uses><duration_ms>{d}</duration_ms></usage>", .{ u.tokens, u.tool_uses, u.duration_ms });
        if (g.worktree_path) |path| {
            try tail.appendSlice(a, "\n<worktree><worktreePath>");
            try xml(a, &tail, path);
            try tail.appendSlice(a, "</worktreePath>");
            if (g.worktree_branch) |branch| {
                try tail.appendSlice(a, "<worktreeBranch>");
                try xml(a, &tail, branch);
                try tail.appendSlice(a, "</worktreeBranch>");
            }
            try tail.appendSlice(a, "</worktree>");
        }
        const text = g.result orelse "";
        if (text.len > 0) {
            const cut = if (x.output_path.len > 0) "\n[The result was cut off here. The complete content is in the output-file.]" else "\n[The result was cut off here.]";
            const room = Inbox.max_item_bytes -| (head.items.len + tail.items.len + cut.len + 64);
            const shown = fitting(text, room);
            try head.appendSlice(a, "\n<result>");
            try xml(a, &head, shown);
            if (shown.len < text.len) try head.appendSlice(a, cut);
            try head.appendSlice(a, "</result>");
        }
    }
    try tail.appendSlice(a, "\n</task-notification>");
    try head.appendSlice(a, tail.items);
    return head.items;
}

/// The longest start of `s` that takes at most `room` bytes when escaped.
fn fitting(s: []const u8, room: usize) []const u8 {
    var used: usize = 0;
    for (s, 0..) |ch, i| {
        used += switch (ch) {
            '&' => 5,
            '<', '>' => 4,
            else => 1,
        };
        if (used > room) return util.cutUtf8(s, i);
    }
    return s;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

/// Collects frames and what the main conversation is told.
const World = struct {
    env: c.Runtime.Testing,
    arena: std.heap.ArenaAllocator,
    inbox: Inbox,
    view: c.ToolView = .{},
    scope: *c.Scope = undefined,
    t: Tasks = undefined,
    /// Subtypes, with the status when there is one.
    frames: std.ArrayList(u8) = .empty,
    last: json.Value = .null,
    full: bool = false,
    got: std.ArrayList(c.Item) = .empty,
    stopped: usize = 0,

    fn init(w: *World) !void {
        w.* = .{ .env = try .init(), .arena = .init(testing.allocator), .inbox = .init(testing.allocator) };
        w.scope = try @import("Scope.zig").create(w.env.rt, .{ .session_id = "s", .cwd = "/w", .tools = &w.view });
        w.t = .{ .rt = w.env.rt, .output = .{ .ptr = w, .emit = emitFrame }, .inbox = &w.inbox, .main_input = .{ .ptr = w, .push = push } };
    }

    fn deinit(w: *World) !void {
        w.t.deinit();
        // Every task gave back its scope.
        try testing.expectEqual(1, w.scope.refs);
        w.scope.release();
        w.inbox.deinit();
        w.arena.deinit();
        w.env.deinit();
    }

    fn emitFrame(ctx: *anyopaque, _: *const c.Scope, f: c.Frame) void {
        const w: *World = @ptrCast(@alignCast(ctx));
        const a = w.arena.allocator();
        w.last = json.clone(a, f.system) catch return;
        const state = json.str(f.system, "status");
        const patch = if (json.get(f.system, "patch")) |p| json.str(p, "status") else "";
        w.frames.print(a, "{s}{s}{s}{s} ", .{ json.str(f.system, "subtype"), if (state.len + patch.len > 0) ":" else "", state, patch }) catch {};
        if (json.get(f.system, "tasks")) |list| w.frames.print(a, "[{d}] ", .{json.items(list).len}) catch {};
    }

    fn push(ctx: *anyopaque, i: c.Item) error{ OutOfMemory, Full }!void {
        const w: *World = @ptrCast(@alignCast(ctx));
        if (w.full) return error.Full;
        const a = w.arena.allocator();
        var copy = i;
        copy.text = try a.dupe(u8, i.text);
        try w.got.append(a, copy);
    }

    fn stopFn(ctx: *anyopaque, _: *c.Runtime, _: StopReason) void {
        const w: *World = @ptrCast(@alignCast(ctx));
        w.stopped += 1;
    }

    fn shell(w: *World, id: []const u8, owner: ?[]const u8) Task {
        return .{ .key = id, .public_id = id, .kind = .local_bash, .owner_agent_id = owner, .tool_use_id = "c1", .description = "a & \"b\"", .output_path = "/o", .started_ms = 0, .stop_ctx = w, .stop_fn = stopFn, .scope = w.scope };
    }

    fn agent(w: *World, comptime id: []const u8, task_id: []const u8, name: []const u8) Task {
        var x = w.shell(task_id, null);
        x.key = "a-" ++ id;
        x.kind = .local_agent;
        x.agent = .{ .agent_id = id, .name = name, .agent_type = "Explore", .model_key = "p/m", .prompt = "do <it>" };
        return x;
    }

    fn expectFrames(w: *World, want: []const u8) !void {
        try testing.expectEqualStrings(want, w.frames.items);
        w.frames.clearRetainingCapacity();
    }
};

test "tasks: one notification per run, retried when the queue is full" {
    var w: World = undefined;
    try w.init();
    const t = &w.t;
    w.full = true;
    _ = try t.register(w.shell("b1", null));
    try testing.expect(t.settle("b1", 1, .{ .status = .failed, .exit_code = 3 }));
    try testing.expect(!t.settle("b1", 1, .{ .status = .completed }));
    try testing.expect(t.hasUndelivered() and w.got.items.len == 0);
    w.full = false;
    t.retry();
    t.retry();
    try testing.expectEqual(1, w.got.items.len);
    try testing.expectEqualStrings("<task-notification>\n<task-id>b1</task-id>\n<tool-use-id>c1</tool-use-id>\n<output-file>/o</output-file>\n<status>failed</status>\n<summary>Background command \"a &amp; \"b\"\" failed with exit code 3</summary>\n</task-notification>", w.got.items[0].text);
    try testing.expectEqual(c.TaskKind.local_bash, w.got.items[0].origin.task_notification);
    try w.expectFrames("background_tasks_changed [1] task_started task_updated:failed task_notification:failed background_tasks_changed [0] ");

    // A task that belongs to an agent.
    _ = try t.register(w.shell("b2", "a1"));
    try testing.expect(t.ownsLiveShell("a1") and t.running() == 1);
    try testing.expectError(error.NotOwner, t.stop("b2", "a2", .task_stop));
    try testing.expectError(error.NotRunning, t.stop("b1", null, .task_stop));
    try testing.expectError(error.NotFound, t.stop("zz", null, .task_stop));
    _ = try t.stop("b2", "a1", .task_stop);
    try testing.expectEqual(1, w.stopped);
    _ = t.settle("b2", 1, .{ .status = .killed });
    try testing.expect(!w.inbox.hasFor("a1")); // the agent stopped it itself
    _ = try t.register(w.shell("b3", "a1"));
    _ = t.settle("b3", 1, .{ .status = .completed, .exit_code = 1, .exit_note = "No matches found" });
    const got = try w.inbox.take("a1", w.arena.allocator());
    try testing.expect(std.mem.find(u8, got[0].text, "completed (exit code 1: No matches found)") != null);
    try w.deinit();
}

test "tasks: an agent in the background" {
    var w: World = undefined;
    try w.init();
    const t = &w.t;
    _ = try t.register(w.agent("a1", "t1", "Explore"));
    try w.expectFrames("task_started background_tasks_changed [1] ");
    try testing.expect(t.settle("a-a1", 1, .{
        .status = .completed,
        .result = "x </result> & y",
        .usage = .{ .tokens = 12, .tool_uses = 3, .duration_ms = 45 },
        .worktree_path = "/w/<t>",
        .worktree_branch = "b&c",
    }));
    try w.expectFrames("background_tasks_changed [0] task_updated:completed task_notification:completed ");
    try testing.expectEqualStrings("Agent \"a & \"b\"\" finished", json.str(w.last, "summary"));
    try testing.expectEqualStrings("/o", json.str(w.last, "output_file"));
    try testing.expectEqual(c.TaskKind.local_agent, w.got.items[0].origin.task_notification);
    try testing.expectEqualStrings("<task-notification>\n<task-id>t1</task-id>\n<agent-id>a1</agent-id>\n<tool-use-id>c1</tool-use-id>\n<output-file>/o</output-file>\n<status>completed</status>\n<summary>Agent \"a &amp; \"b\"\" finished</summary>\n<note>" ++ completion_note ++ "</note>\n<result>x &lt;/result&gt; &amp; y</result>\n<usage><subagent_tokens>12</subagent_tokens><tool_uses>3</tool_uses><duration_ms>45</duration_ms></usage>\n<worktree><worktreePath>/w/&lt;t&gt;</worktreePath><worktreeBranch>b&amp;c</worktreeBranch></worktree>\n</task-notification>", w.got.items[0].text);

    const Case = struct { o: Outcome, resumed: bool = false, want: []const u8 };
    for ([_]Case{
        .{ .o = .{ .status = .failed, .result = "boom" }, .want = "<summary>Agent \"L\" failed: boom</summary>" },
        .{ .o = .{ .status = .failed }, .want = "<summary>Agent \"L\" failed: Unknown error</summary>" },
        .{ .o = .{ .status = .failed, .result = "boom" }, .resumed = true, .want = "<summary>Agent \"L\" failed</summary>" },
        .{ .o = .{ .status = .completed, .waiting_for_shell = true }, .want = "<summary>Agent \"L\" is waiting on its own background work</summary>\n<note>This agent stopped with" },
        .{ .o = .{ .status = .completed, .max_turns = 7, .result = "part" }, .want = "<summary>Agent \"L\": Reached the maximum turn limit (7); partial progress returned.</summary>\n<note>A task-notification fires" },
    }) |x| {
        var task = w.agent("a1", "t1", "Explore");
        task.description = "L";
        task.agent.?.resumed = x.resumed;
        const run = (try t.register(task)).run;
        try testing.expect(t.settle("a-a1", run, x.o));
        try testing.expect(std.mem.find(u8, w.got.items[w.got.items.len - 1].text, x.want) != null);
    }

    // A description may be missing, and a result may be huge.
    var task = w.agent("a2", "t2", "Explore");
    task.description = " ";
    _ = try t.register(task);
    const huge = try w.arena.allocator().alloc(u8, Inbox.max_item_bytes);
    @memset(huge, '<');
    _ = t.settle("a-a2", 1, .{ .status = .completed, .result = huge });
    const text = w.got.items[w.got.items.len - 1].text;
    try testing.expect(text.len <= Inbox.max_item_bytes and text.len > Inbox.max_item_bytes - 200);
    try testing.expect(std.mem.find(u8, text, "Agent \"Explore\" finished") != null and std.mem.find(u8, text, "&lt;\n[The result was cut off here. The complete content is in the output-file.]</result>") != null);
    try w.deinit();
}

test "tasks: an agent that a call waits for is not listed or notified" {
    var w: World = undefined;
    try w.init();
    const t = &w.t;
    var task = w.agent("a1", "t1", "Explore");
    task.backgrounded = false;
    _ = try t.register(task);
    try testing.expectEqualStrings("Explore", json.str(w.last, "subagent_type"));
    try testing.expectEqualStrings("do <it>", json.str(w.last, "prompt"));
    try testing.expectEqualStrings("local_agent", json.str(w.last, "task_type"));
    _ = t.settle("a-a1", 1, .{ .status = .completed, .result = "r", .waiting_for_shell = true });
    try w.expectFrames("task_started task_notification:completed ");
    try testing.expectEqualStrings("a & \"b\"", json.str(w.last, "summary"));
    try testing.expectEqualStrings("", json.str(w.last, "output_file"));
    // Out of turns, canceled with its call, and stopped by its id.
    for ([_]Outcome{ .{ .status = .completed, .max_turns = 7 }, .{ .status = .killed } }, [_][]const u8{ "a & \"b\": Reached the maximum turn limit (7); partial progress returned.", "a & \"b\"" }, [_][]const u8{ "completed", "stopped" }) |o, text, state| {
        const run = (try t.register(task)).run;
        _ = t.settle("a-a1", run, o);
        try testing.expectEqualStrings(text, json.str(w.last, "summary"));
        try w.expectFrames(try std.fmt.allocPrint(w.arena.allocator(), "task_started task_notification:{s} ", .{state}));
    }
    const run = (try t.register(task)).run;
    _ = try t.stop("t1", null, .task_stop);
    _ = t.settle("a-a1", run, .{ .status = .killed });
    try w.expectFrames("task_started task_updated:killed task_notification:stopped background_tasks_changed [0] ");
    // Of a skill nothing is told at all.
    task = w.agent("a2", "t2", "Explore");
    task.silent = true;
    _ = try t.register(task);
    _ = try t.stop("a2", null, .task_stop);
    _ = t.settle("a-a2", 1, .{ .status = .completed });
    try w.expectFrames("");
    try testing.expect(w.got.items.len == 0 and !t.hasUndelivered());
    try w.deinit();
}

test "tasks: stopping an agent" {
    var w: World = undefined;
    try w.init();
    const t = &w.t;
    _ = try t.register(w.agent("a1", "t1", "Explore"));
    _ = try t.register(w.shell("b1", "a1"));
    try w.inbox.push(.{ .target_agent_id = "a1", .text = "m", .origin = .coordinator });
    w.frames.clearRetainingCapacity();
    const x = try t.stop("t1", null, .sdk_stop);
    try testing.expectEqual(2, w.stopped); // with its command
    try testing.expect(x.status == .killed and !w.inbox.hasFor("a1"));
    try w.expectFrames("task_updated:killed task_notification:stopped background_tasks_changed [1] ");
    try testing.expectError(error.NotRunning, t.stop("t1", null, .sdk_stop));
    // It still winds down; a late success changes nothing.
    try testing.expectEqual(2, t.running());
    try testing.expect(!t.settle("a-a1", 1, .{ .status = .completed, .result = "late" }));
    try testing.expect(!t.settle("a-a1", 1, .{ .status = .completed, .result = "later" }));
    _ = t.settle("b1", 1, .{ .status = .killed });
    try testing.expect(t.running() == 0 and w.got.items.len == 0 and !w.inbox.hasFor("a1"));
    try testing.expect(!t.claimStopped("a-a1", 1));

    // One that ended itself, but waits for its command.
    _ = try t.register(w.agent("a2", "t2", "Explore"));
    _ = try t.register(w.shell("b2", "a2"));
    _ = t.settle("a-a2", 1, .{ .status = .completed, .waiting_for_shell = true });
    w.stopped = 0;
    _ = try t.stop("a2", null, .task_stop);
    try testing.expect(w.stopped == 1 and t.find("a2").?.status == .killed);
    _ = t.settle("b2", 1, .{ .status = .killed });
    try testing.expect(!w.inbox.hasFor("a2"));

    // When the agent stops its own command, nothing wakes it, and the end of
    // the session does not stop what has finished.
    _ = try t.register(w.agent("a3", "t3", "Explore"));
    _ = try t.register(w.shell("b3", "a3"));
    _ = t.settle("a-a3", 1, .{ .status = .completed, .waiting_for_shell = true });
    _ = try t.stop("b3", "a3", .task_stop);
    try testing.expect(t.find("a3").?.agent.?.waiting_for_shell);
    _ = t.settle("b3", 1, .{ .status = .killed });
    try testing.expect(!t.find("a3").?.agent.?.waiting_for_shell);
    t.stopAll(.shutdown);
    try testing.expectEqual(.completed, t.find("a3").?.status);
    try w.deinit();
}

test "tasks: agents that the session stops, and those that were resumed" {
    var w: World = undefined;
    try w.init();
    const t = &w.t;
    _ = try t.register(w.agent("a1", "t1", "Explore"));
    var parked = w.agent("a2", "t2", "Explore");
    parked.agent.?.resumed = true;
    parked.agent.?.tools = &.{"Read"};
    _ = try t.register(parked);
    _ = try t.register(w.shell("b2", "a2"));
    try testing.expect(t.waitsForShell("a2") and !t.waitsForShell("a1"));
    try testing.expect(t.settle("a-a2", 1, .{ .status = .completed, .waiting_for_shell = true }));
    try w.expectFrames("task_started background_tasks_changed [1] task_started background_tasks_changed [3] task_started task_notification:completed ");
    t.stopAll(.wait_ceiling);
    // The command is still there until it ended.
    try w.expectFrames("background_tasks_changed [1] task_updated:killed task_notification:stopped task_updated:killed task_notification:stopped ");
    try testing.expect(json.get(w.last, "tool_use_id") == null);
    try testing.expectEqualStrings("", json.str(w.last, "output_file"));
    try testing.expect(t.ending("a-a2", 1));
    _ = t.settle("a-a1", 1, .{ .status = .killed });
    _ = t.settle("b2", 1, .{ .status = .killed });
    try testing.expect(!t.ending("a-a2", 1) and t.running() == 0 and w.got.items.len == 1);

    try testing.expect(t.recipient("Explore") == .many and t.recipient("t1") == .none and t.recipient("a1") == .one);
    // Agents can still be reached after a long time, commands cannot.
    for (t.list.items) |e| e.task.ended_ms = 0;
    t.evict();
    try testing.expect(t.agentById("a1") != null and t.find("b2") == null);
    try w.deinit();
}

test "tasks: resuming starts a new run" {
    var w: World = undefined;
    try w.init();
    const t = &w.t;
    try testing.expectEqual(1, (try t.register(w.agent("a1", "t1", "Explore"))).run);
    w.full = true;
    _ = t.settle("a-a1", 1, .{ .status = .completed, .result = "first" });
    // Notifications of the old run still arrive, but lookups find the new one.
    const second = try t.register(w.agent("a1", "t2", "Explore"));
    try testing.expectEqual(2, second.run);
    try testing.expect(t.find("t1") == null and t.find("a1") == second and t.find("Explore") == second);
    w.full = false;
    t.retry();
    try testing.expect(w.got.items.len == 1 and std.mem.find(u8, w.got.items[0].text, "first") != null);
    try testing.expect(!t.settle("a-a1", 1, .{ .status = .failed }));
    try testing.expectEqual(.running, second.status);
    t.markNotified("a-a1", 2);
    try testing.expect(t.settle("a-a1", 2, .{ .status = .completed }));
    try testing.expectEqual(1, w.got.items.len);

    // Another agent with the same name makes the name useless.
    const other = try t.register(w.agent("a2", "t3", "Explore"));
    try testing.expect(t.find("Explore") == null and t.find("a2") == other);
    try testing.expectError(error.NotFound, t.stop("Explore", null, .task_stop));
    _ = t.settle("a-a2", 1, .{ .status = .completed });
    try w.deinit();
}

test "tasks: slots, shells and what is kept" {
    var w: World = undefined;
    try w.init();
    const t = &w.t;
    var held: [20]Slot = undefined;
    for (&held) |*s| s.* = t.acquireAgentSlot(20).?;
    try testing.expect(t.acquireAgentSlot(20) == null);
    held[3].release();
    held[3].release();
    held[3] = t.acquireAgentSlot(20).?;
    try testing.expect(t.acquireAgentSlot(20) == null);
    for (&held) |*s| s.release();
    try testing.expectEqual(0, t.slots);

    // Agents have no deadline and do not count as commands.
    _ = try t.register(w.agent("a1", "t1", "Explore"));
    var shell = w.shell("b1", null);
    shell.deadline_ms = 5;
    _ = try t.register(shell);
    try testing.expect(t.lastDeadline().? == 5 and t.runningShells() == 1 and t.running() == 2);

    _ = t.settle("a-a1", 1, .{ .status = .completed, .waiting_for_shell = true });
    _ = t.settle("b1", 1, .{ .status = .completed });
    for (t.list.items) |e| e.task.ended_ms = 0;
    t.evict();
    try testing.expect(t.find("b1") == null and t.find("a1") != null);
    const id = newAgentId(testing.io);
    try testing.expect(id[0] == 'a' and id.len == 17);
    for (id[1..]) |ch| try testing.expect(std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f'));
    try w.deinit();
}

test "tasks: monitor events, terminal summaries, stop suppression and lastDeadline" {
    var w: World = undefined;
    try w.init();
    const t = &w.t;

    // Monitors do not extend lastDeadline(), while sibling background Bash shells do.
    var mon = w.shell("bmon0001", null);
    mon.is_monitor = true;
    mon.description = "watch <log>";
    mon.deadline_ms = 999_999;
    _ = try t.register(mon);
    try testing.expect(t.lastDeadline() == null);

    var bash_task = w.shell("bbsh0001", null);
    bash_task.deadline_ms = 500;
    _ = try t.register(bash_task);
    try testing.expectEqual(@as(?i64, 500), t.lastDeadline());

    // Intermediate monitor event uses .monitor_event origin and escapes XML.
    try testing.expect(t.emitMonitorEvent(null, "bmon0001", "watch <log>", "ERR & <bad>"));
    try testing.expectEqual(1, w.got.items.len);
    try testing.expect(w.got.items[0].origin == .monitor_event);
    try testing.expectEqualStrings(
        "<task-notification>\n<task-id>bmon0001</task-id>\n<summary>Monitor event: \"watch &lt;log&gt;\"</summary>\n<event>ERR &amp; &lt;bad&gt;</event>\n</task-notification>",
        w.got.items[0].text,
    );
    // Queue-full drop returns false; huge subagent description is capped below Inbox.max_item_bytes.
    w.full = true;
    try testing.expect(!t.emitMonitorEvent(null, "bmon0001", "watch <log>", "dropped"));
    w.full = false;
    const huge_desc = try testing.allocator.alloc(u8, 250_000);
    defer testing.allocator.free(huge_desc);
    @memset(huge_desc, '&');
    try testing.expect(t.emitMonitorEvent("a1", "bmon0001", huge_desc, "ok"));
    try testing.expect(w.inbox.has("a1", .notices));
    w.inbox.purge("a1");

    // Natural monitor exit with final buffered event attaches <event> and uses "stream ended".
    try testing.expect(t.settle("bmon0001", 1, .{ .status = .completed, .exit_code = 0, .has_stdout = true, .final_event = "last line" }));
    try testing.expectEqual(2, w.got.items.len);
    try testing.expect(std.mem.find(u8, w.got.items[1].text, "<summary>Monitor \"watch &lt;log&gt;\" stream ended</summary>") != null);
    try testing.expect(std.mem.find(u8, w.got.items[1].text, "<event>last line</event>") != null);
    // Completed monitor reports NotRunning on TaskStop.
    try testing.expectError(error.NotRunning, t.stop("bmon0001", null, .task_stop));

    // Monitor ending with no stdout reports "ended without producing output (exit 0)".
    var mon2 = w.shell("bmon0002", null);
    mon2.is_monitor = true;
    mon2.description = "quiet";
    _ = try t.register(mon2);
    try testing.expect(t.settle("bmon0002", 1, .{ .status = .completed, .exit_code = 0, .has_stdout = false }));
    try testing.expect(std.mem.find(u8, w.got.items[2].text, "Monitor \"quiet\" ended without producing output (exit 0)") != null);

    // Monitor stopped for timeout suppresses terminal notification and reports NotFound afterwards.
    var mon3 = w.shell("bmon0003", null);
    mon3.is_monitor = true;
    mon3.description = "timed";
    _ = try t.register(mon3);
    t.stopForMonitor("bmon0003", .monitor_timeout);
    try testing.expect(t.isStoppingOrExited("bmon0003"));
    try testing.expect(t.settle("bmon0003", 1, .{ .status = .killed, .exit_code = 143 }));
    try testing.expectEqual(3, w.got.items.len); // no extra terminal XML
    try testing.expectError(error.NotFound, t.stop("bmon0003", null, .task_stop));

    _ = t.settle("bbsh0001", 1, .{ .status = .completed, .exit_code = 0 });
    try w.deinit();
}

test "tasks: main stopping a subagent background bash notifies the subagent" {
    var w: World = undefined;
    try w.init();
    const t = &w.t;

    // Register a subagent that parks waiting for its background command.
    _ = try t.register(w.agent("a1", "t1", "worker"));
    _ = try t.register(w.shell("bsub0001", "a1"));
    _ = t.settle("a-a1", 1, .{ .status = .completed, .waiting_for_shell = true });
    try testing.expect(t.agentById("a1").?.agent.?.waiting_for_shell);

    // Main session stops the subagent's background command -> subagent gets notified.
    _ = try t.stop("bsub0001", null, .task_stop);
    try testing.expect(t.settle("bsub0001", 1, .{ .status = .killed }));
    try testing.expect(w.inbox.has("a1", .notices));
    // Parked agent remains waiting until its inbox notice is drained.
    try testing.expect(t.agentById("a1").?.agent.?.waiting_for_shell);
    const items = try w.inbox.take("a1", w.arena.allocator());
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings(
        "<task-notification>\n<task-id>bsub0001</task-id>\n<tool-use-id>c1</tool-use-id>\n<status>stopped</status>\n<summary>Task \"a &amp; \"b\"\" was stopped by main session</summary>\n</task-notification>",
        items[0].text,
    );

    // Subagent stopping its own command stays silent.
    _ = try t.register(w.shell("bsub0002", "a1"));
    _ = try t.stop("bsub0002", "a1", .task_stop);
    try testing.expect(t.settle("bsub0002", 1, .{ .status = .killed }));
    try testing.expect(!w.inbox.has("a1", .notices));

    try w.deinit();
}

test "tasks: local_workflow lifecycle, frames, stop, and custom notification" {
    var w: World = undefined;
    try w.init();
    const t = &w.t;

    _ = try t.register(.{
        .key = "wf-111111111111",
        .public_id = "wf-111111111111",
        .kind = .local_workflow,
        .owner_agent_id = null,
        .tool_use_id = "c1",
        .description = "audit",
        .output_path = "/tmp/out.json",
        .started_ms = 0,
        .workflow = .{ .run_id = "wf_111111111111", .workflow_name = "audit" },
        .stop_ctx = &w,
        .stop_fn = World.stopFn,
        .scope = w.scope,
    });
    try testing.expect(t.findRunningWorkflowByRunId("wf_111111111111") != null);
    try w.expectFrames("");

    const xml_body = "<task-notification>\n<task-id>wf-111111111111</task-id>\n<status>completed</status>\n</task-notification>";
    try testing.expect(t.settle("wf-111111111111", 1, .{ .status = .completed, .workflow_xml = xml_body }));
    try testing.expect(t.findRunningWorkflowByRunId("wf_111111111111") == null);
    try testing.expectEqual(@as(usize, 1), w.got.items.len);
    try testing.expectEqual(c.TaskKind.local_workflow, w.got.items[0].origin.task_notification);
    try testing.expectEqualStrings(xml_body, w.got.items[0].text);
    try w.expectFrames("task_notification:completed ");

    // Stopping a running workflow via TaskStop emits task_updated, task_notification, background_tasks_changed.
    t.removeFinishedWorkflowByRunId("wf_111111111111");
    _ = try t.register(.{
        .key = "wf-222222222222",
        .public_id = "wf-222222222222",
        .kind = .local_workflow,
        .owner_agent_id = null,
        .tool_use_id = "c2",
        .description = "audit 2",
        .output_path = "/tmp/out2.json",
        .started_ms = 0,
        .workflow = .{ .run_id = "wf_111111111111", .workflow_name = "audit" },
        .stop_ctx = &w,
        .stop_fn = World.stopFn,
        .scope = w.scope,
    });
    try w.expectFrames("");
    _ = try t.stop("wf-222222222222", null, .task_stop);
    try testing.expectEqual(@as(usize, 1), w.stopped);
    try w.expectFrames("task_updated:killed task_notification:stopped background_tasks_changed [0] ");
    try testing.expect(!t.settle("wf-222222222222", 1, .{ .status = .killed }));
    try testing.expectEqual(@as(usize, 1), w.got.items.len);

    try w.deinit();
}
