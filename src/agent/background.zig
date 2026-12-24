//! Agents that ended can go on: when a command that they left in the background
//! ends, or when somebody writes to them. Follows QC
//! `agents/background-agent-wake-router.ts` and
//! `agents/teams/agent-message-delivery.ts`.
//!
//!   look up the type -> read the conversation (worker) -> launch
//!
//! What is written to an agent while it starts goes into the same prompt, so
//! two messages never start it twice. Main thread only.

const Background = @This();

const std = @import("std");
const util = @import("../base/util.zig");
const ids = @import("../base/ids.zig");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const Sidechain = @import("../session/store.zig").Sidechain;
const subagent = @import("subagent.zig");
const task_record = @import("task_record.zig");
const Registry = @import("registry.zig");
const origin = @import("origin.zig");
const home_mod = @import("home.zig");
const Home = home_mod.Home;
const Agents = subagent.Agents;
const Allocator = std.mem.Allocator;
const Runtime = c.Runtime;

const max_attempts = 3;
const first_backoff_ms = 50;
const max_backoff_ms = 1_000;

agents: *Agents,
/// Parent of agents that an earlier process started.
main: *c.Scope,
/// By agent id, which the value owns.
starting: std.StringArrayHashMapUnmanaged(*Start) = .empty,
/// Conversations that no file has, by agent id.
histories: std.StringArrayHashMapUnmanaged(*History) = .empty,
/// Agents that could not be woken, by id.
retries: std.StringArrayHashMapUnmanaged(*Retry) = .empty,
/// Messages to agents of an earlier process, whose records are being read. The
/// list belongs to `send_message.zig`.
lookups: ?*anyopaque = null,
closed: bool = false,

const History = struct { arena: std.heap.ArenaAllocator, messages: []const c.Message };

const Retry = struct {
    b: *Background,
    agent_id: [17]u8,
    attempts: u32 = 0,
    timer: ?Runtime.TimerId = null,
};

pub fn init(b: *Background, agents: *Agents, main: *c.Scope) void {
    b.* = .{ .agents = agents, .main = main };
    agents.ended = .{ .ptr = b, .func = ended };
    agents.tasks.changed = .{ .ctx = b, .func = changed };
    agents.tasks.parked_stop = .{ .ptr = b, .func = parkedStopped };
}

/// Wakes nobody any more. Those that are starting give up.
pub fn close(b: *Background) void {
    b.closed = true;
    for (b.retries.values()) |r| if (r.timer) |id| {
        b.agents.rt.cancelTimer(id);
        r.timer = null;
    };
}

/// After `close`, and after the runtime ran everything.
pub fn deinit(b: *Background) void {
    const gpa = b.agents.rt.gpa;
    std.debug.assert(b.starting.count() == 0);
    b.agents.ended = null;
    b.agents.tasks.changed = null;
    b.agents.tasks.parked_stop = null;
    b.starting.deinit(gpa);
    for (b.histories.keys(), b.histories.values()) |k, h| {
        gpa.free(k);
        h.arena.deinit();
        gpa.destroy(h);
    }
    b.histories.deinit(gpa);
    for (b.retries.values()) |r| gpa.destroy(r);
    b.retries.deinit(gpa);
}

/// Whether an agent is about to go on.
pub fn busy(b: *const Background) bool {
    if (b.starting.count() > 0) return true;
    for (b.agents.tasks.list.items) |e| if (b.due(&e.task)) return true;
    return false;
}

pub fn isStarting(b: *const Background, agent_id: []const u8) bool {
    return b.starting.contains(agent_id);
}

// ---- waking by commands -----------------------------------------------------

/// It waits, and a command has reported.
fn due(b: *const Background, x: *const Tasks.Task) bool {
    const g = x.agent orelse return false;
    return g.waiting_for_shell and x.status == .completed and b.agents.tasks.inbox.has(g.agent_id, .notices);
}

fn changed(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
    const b: *Background = @ptrCast(@alignCast(ctx.?));
    b.look();
}

/// Leaves the worktrees of agents that do not wait any more.
pub fn tidy(b: *Background) void {
    b.agents.homes.tidy(b.agents.tasks, b.starting);
}

fn look(b: *Background) void {
    b.tidy();
    if (b.closed) return;
    for (b.agents.tasks.list.items) |e| {
        const x = &e.task;
        if (!b.due(x) or b.isStarting(x.agent.?.agent_id)) continue;
        if (b.retries.get(x.agent.?.agent_id)) |r| if (r.timer != null) continue;
        b.start(targetOf(x), .commands, null, null) catch b.again(x.agent.?.agent_id, "OutOfMemory");
    }
}

/// Tries later, but not for ever.
fn again(b: *Background, agent_id: []const u8, why: []const u8) void {
    const s = b.agents;
    const tasks = s.tasks;
    const x = tasks.agentById(agent_id) orelse return;
    if (b.closed or x.status == .killed) return b.forgive(agent_id);
    if (b.retry(agent_id)) |r| {
        r.attempts += 1;
        if (r.attempts < max_attempts) {
            const ms = @min(max_backoff_ms, @as(u64, first_backoff_ms) << @intCast(r.attempts - 1));
            r.timer = s.rt.after(ms, .{ .ctx = r, .func = onTimer }) catch null;
            if (r.timer != null) return;
        }
    } else |_| {}
    tasks.inbox.purgeKind(agent_id, .notices);
    if (!tasks.ownsLiveShell(agent_id)) x.agent.?.waiting_for_shell = false;
    var buf: [256]u8 = undefined;
    s.warn.func(s.warn.ptr, std.fmt.bufPrint(&buf, "Warning: agent {s} could not go on after its background command ended: {s}", .{ agent_id, why[0..@min(why.len, 100)] }) catch "Warning: an agent could not go on.");
    b.forgive(agent_id);
}

fn retry(b: *Background, agent_id: []const u8) Allocator.Error!*Retry {
    if (b.retries.get(agent_id)) |r| return r;
    const gpa = b.agents.rt.gpa;
    const r = try gpa.create(Retry);
    errdefer gpa.destroy(r);
    r.* = .{ .b = b, .agent_id = agent_id[0..17].* };
    try b.retries.put(gpa, &r.agent_id, r);
    return r;
}

fn forgive(b: *Background, agent_id: []const u8) void {
    const old = b.retries.fetchSwapRemove(agent_id) orelse return;
    if (old.value.timer) |id| b.agents.rt.cancelTimer(id);
    b.agents.rt.gpa.destroy(old.value);
}

fn onTimer(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
    const r: *Retry = @ptrCast(@alignCast(ctx.?));
    r.timer = null;
    r.b.look();
}

// ---- the end of agents ------------------------------------------------------

fn ended(ptr: *anyopaque, e: *const subagent.Ended) void {
    const b: *Background = @ptrCast(@alignCast(ptr));
    if (e.history.len > 0) b.keep(e.agent_id, e.history) catch {};
    if (e.messages.len == 0 or b.closed) return;
    // Written to it after its last request: it goes on with that at once.
    const x = b.agents.tasks.agentById(e.agent_id) orelse return;
    var arena: std.heap.ArenaAllocator = .init(b.agents.rt.gpa);
    defer arena.deinit();
    for (e.messages) |m| {
        const text = origin.wrap(arena.allocator(), m.text, m.origin, .{}) catch return;
        b.wake(targetOf(x), text, null) catch return;
    }
}

fn keep(b: *Background, agent_id: []const u8, messages: []const c.Message) Allocator.Error!void {
    const gpa = b.agents.rt.gpa;
    const h = try gpa.create(History);
    errdefer gpa.destroy(h);
    h.* = .{ .arena = .init(gpa), .messages = &.{} };
    errdefer h.arena.deinit();
    const list = try h.arena.allocator().alloc(c.Message, messages.len);
    for (list, messages) |*to, *m| to.* = try m.clone(h.arena.allocator());
    h.messages = list;
    if (b.histories.getPtr(agent_id)) |old| {
        old.*.arena.deinit();
        gpa.destroy(old.*);
        old.* = h;
        return;
    }
    const key = try gpa.dupe(u8, agent_id);
    errdefer gpa.free(key);
    try b.histories.put(gpa, key, h);
}

/// Its record says that it completed.
fn parkedStopped(ptr: *anyopaque, x: *const Tasks.Task) void {
    const b: *Background = @ptrCast(@alignCast(ptr));
    const s = b.agents;
    const g = x.agent.?;
    var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
    defer arena.deinit();
    s.recorder.save(&.{
        .task_id = x.public_id,
        .session_id = b.main.session_id,
        .agent_id = g.agent_id,
        .agent_type = g.agent_type,
        .model = g.model_key,
        .description = x.description,
        .tool_use_id = x.tool_use_id,
        .output_path = x.output_path,
        .transcript_path = if (s.data) |data| Sidechain.file(arena.allocator(), data, b.main.session_id, g.agent_id) catch return else "",
        .worktree_path = g.worktree_path,
        .status = .cancelled,
        .result = g.result,
        .created_ms = x.started_ms,
        .updated_ms = x.ended_ms.?,
        .completed_ms = x.ended_ms,
    }, .{}) catch {};
}

// ---- starting ---------------------------------------------------------------

/// An agent that has ended. Strings are copied.
pub const Target = struct {
    agent_id: []const u8,
    task_id: []const u8,
    /// What messages call it.
    name: []const u8,
    agent_type: []const u8,
    description: []const u8,
    /// It keeps its model.
    model_key: []const u8,
    /// The call that its frames belong to.
    tool_use_id: ?[]const u8,
    /// Where it worked; null for an agent of an earlier process, whose metadata
    /// then says whether it had a worktree.
    cwd: ?[]const u8 = null,
    /// It works only there, or not at all.
    worktree: ?[]const u8 = null,
    parent: *c.Scope,
};

pub fn targetOf(x: *const Tasks.Task) Target {
    const g = x.agent.?;
    return .{ .agent_id = g.agent_id, .task_id = x.public_id, .name = g.name, .agent_type = g.agent_type, .description = x.description, .model_key = g.model_key, .tool_use_id = x.tool_use_id, .cwd = g.cwd, .worktree = g.home, .parent = x.scope };
}

/// Valid only during the call.
pub const Answer = union(enum) {
    resumed: struct { output_path: []const u8 },
    /// It was starting already and reads this as well.
    joined,
    failed: []const u8,
};
pub const AnswerCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, Answer) void,
};

const Why = enum { commands, message };

const Start = struct {
    b: *Background,
    arena: std.heap.ArenaAllocator,
    target: Target,
    why: Why,
    /// Wrapped already.
    texts: std.ArrayList([]const u8) = .empty,
    first: ?AnswerCont = null,
    joined: std.ArrayList(AnswerCont) = .empty,
    /// Only the worker uses it while it reads.
    history: ?std.heap.ArenaAllocator,
    entries: []const c.Entry = &.{},
    recovery: c.RequestRecovery = .{},
    /// Its worktree, until the agent has it.
    home: ?*Home = null,

    fn destroy(x: *Start) void {
        // It can still be waiting for its commands.
        if (x.home) |home| x.b.agents.homes.park(home);
        if (x.history) |*h| h.deinit();
        x.target.parent.release();
        var arena = x.arena; // holds `x` itself
        arena.deinit();
    }

    fn answer(x: *Start, a: Answer) void {
        const rt = x.b.agents.rt;
        if (x.first) |cont| cont.func(cont.ctx, rt, a);
        for (x.joined.items) |cont| cont.func(cont.ctx, rt, if (a == .failed) a else .joined);
    }
};

/// Sends `text`, which is wrapped already, to an agent that ended, and starts a
/// run with a task id of its own. `cont` runs once, maybe before this returns.
pub fn wake(b: *Background, t: Target, text: []const u8, cont: ?AnswerCont) Allocator.Error!void {
    if (b.starting.get(t.agent_id)) |x| {
        const a = x.arena.allocator();
        const own = try a.dupe(u8, text);
        try x.joined.ensureUnusedCapacity(a, 1);
        try x.texts.append(a, own);
        if (cont) |k| x.joined.appendAssumeCapacity(k);
        return;
    }
    return b.start(t, .message, text, cont);
}

fn start(b: *Background, t: Target, why: Why, text: ?[]const u8, cont: ?AnswerCont) Allocator.Error!void {
    const s = b.agents;
    const gpa = s.rt.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const x = try a.create(Start);
    x.* = .{ .b = b, .arena = undefined, .target = t, .why = why, .first = cont, .history = .init(gpa) };
    errdefer if (x.history) |*h| h.deinit();
    inline for (.{ "agent_id", "task_id", "name", "agent_type", "description", "model_key" }) |name| @field(x.target, name) = try a.dupe(u8, @field(t, name));
    if (t.tool_use_id) |id| x.target.tool_use_id = try a.dupe(u8, id);
    if (t.cwd) |dir| x.target.cwd = try a.dupe(u8, dir);
    if (t.worktree) |dir| x.target.worktree = try a.dupe(u8, dir);
    if (text) |s_| try x.texts.append(a, try a.dupe(u8, s_));
    try b.starting.put(gpa, x.target.agent_id, x);
    errdefer _ = b.starting.swapRemove(x.target.agent_id);
    if (s.data != null) {
        try s.rt.spawn(.{ .ctx = x, .func = loaded }, load, x);
    } else {
        if (b.histories.get(t.agent_id)) |h| x.entries = try entriesOf(x.history.?.allocator(), s.rt.io, h.messages);
        s.rt.complete(.{ .ctx = x, .func = loaded }, .{});
    }
    x.target.parent.retain();
    x.arena = arena; // after its last use here
}

fn entriesOf(a: Allocator, io: std.Io, messages: []const c.Message) Allocator.Error![]const c.Entry {
    const out = try a.alloc(c.Entry, messages.len);
    var parent: ?c.Uuid = null;
    for (out, messages) |*e, *m| {
        e.* = .{ .uuid = ids.newUuid(io), .parent = parent, .timestamp_ms = std.Io.Clock.real.now(io).toMilliseconds(), .message = try m.clone(a) };
        parent = e.uuid;
    }
    return out;
}

/// On a worker.
fn load(_: Allocator, x: *Start) Runtime.Result {
    const s = x.b.agents;
    const got = Sidechain.load(x.history.?.allocator(), s.rt.io, s.data.?, x.b.main.session_id, x.target.agent_id) catch |e| return .{ .ok = false, .text = @errorName(e) };
    if (got) |l| {
        x.entries = l.entries;
        x.recovery = l.recovery;
    }
    if (x.target.cwd) |dir| {
        // One without a worktree of its own can have worked in that of the agent
        // that started it, which is removed when nothing changed there.
        if (x.target.worktree == null and !util.exists(s.rt.io, dir)) return .{ .ok = false, .text = "the directory it worked in no longer exists." };
        return .{};
    }
    const a = x.history.?.allocator();
    // Without it nobody knows whether the agent may work in the directory of
    // its parent.
    const meta = task_record.readMeta(a, s.rt.io, s.data.?, x.b.main.session_id, x.target.agent_id) catch return .{ .ok = false, .text = "Out of memory" };
    const m = meta orelse return .{ .ok = false, .text = "Its metadata was not saved." };
    if (m.isolation != null and std.mem.eql(u8, m.isolation.?, "worktree")) x.target.worktree = m.worktree_path orelse return .{ .ok = false, .text = "it has no worktree of its own to go on in." };
    return .{};
}

fn loaded(ctx: ?*anyopaque, _: *Runtime, r: Runtime.Result) void {
    const x: *Start = @ptrCast(@alignCast(ctx.?));
    const homes = &x.b.agents.homes;
    if (!r.ok) return x.b.proceed(x, r.text);
    const path = x.target.worktree orelse return x.b.proceed(x, null);
    x.home = homes.take(x.target.agent_id);
    if (x.home != null) return x.b.proceed(x, null);
    homes.open(x.target.agent_id, path, x.b.main.session_id, &x.b.agents.rt.root_cancel, .{ .ctx = x, .func = opened }) catch x.b.proceed(x, "Out of memory");
}

fn opened(ctx: *anyopaque, _: *Runtime, m: home_mod.Moved) void {
    const x: *Start = @ptrCast(@alignCast(ctx));
    switch (m) {
        .ok => |home| {
            x.home = home;
            x.b.proceed(x, null);
        },
        .canceled => x.b.proceed(x, "The session is closing."),
        .failed => |why| x.b.proceed(x, why),
    }
}

/// `wrong`: why it cannot go on.
fn proceed(b: *Background, x: *Start, wrong: ?[]const u8) void {
    // From here on it counts as running, or it failed.
    _ = b.starting.swapRemove(x.target.agent_id);
    const problem: ?[]const u8 = if (wrong) |w| w else b.go(x) catch "Out of memory";
    if (problem) |why| {
        x.answer(.{ .failed = why });
        const by_message = x.why == .message;
        if (!by_message) b.again(x.target.agent_id, why);
        x.destroy();
        // A command can have reported in the meantime.
        if (by_message) b.look() else b.tidy();
    }
}

/// Returns why the agent cannot go on. Without that `x` ends by itself.
fn go(b: *Background, x: *Start) Allocator.Error!?[]const u8 {
    const s = b.agents;
    const t = &x.target;
    const a = x.arena.allocator();
    if (b.closed) return "The session is closing.";
    if (s.tasks.agentById(t.agent_id)) |task| if (task.status == .killed) return "Agent was stopped.";
    const d = s.registry.get(t.agent_type) orelse return try std.fmt.allocPrint(a, "Agent type \"{s}\" is not available for local resume.", .{t.agent_type});
    // What rules forbid to start must not go on either.
    if (try Registry.refusal(a, d, t.parent.tools, try s.engine.deniedAgents(a))) |why| return why;
    if (x.entries.len == 0) return "Its conversation was not saved.";
    var earlier: subagent.Earlier = .{
        .agent_id = t.agent_id[0..17].*,
        .task_id = if (x.why == .commands) t.task_id[0..17].* else null,
        .name = t.name,
        .entries = x.entries,
        .recovery = x.recovery,
        .arena = x.history.?,
    };
    var texts: std.ArrayList([]const u8) = .empty;
    const notices = if (x.why == .commands) try s.tasks.inbox.takeKind(t.agent_id, .notices, a) else &.{};
    if (notices.len > 0) {
        const list = try a.alloc([]const u8, notices.len);
        for (list, notices) |*to, n| to.* = n.text;
        try texts.append(a, try origin.wrap(a, try std.mem.join(a, "\n", list), .{ .task_notification = .local_bash }, .{}));
    }
    try texts.appendSlice(a, x.texts.items);
    const prompt = try std.mem.join(a, "\n\n", texts.items);
    const home = x.home;
    x.home = null; // the agent has it, unless this fails
    subagent.launch(s, .{
        .home = home,
        .parent = t.parent,
        .definition = d,
        .prompt = prompt,
        .description = t.description,
        .tool_use_id = t.tool_use_id,
        .model_key = t.model_key,
        .background = true,
        .started = .{ .ctx = x, .func = started },
        .earlier = &earlier,
        .cwd = t.cwd,
    }, null) catch |e| {
        x.home = home;
        for (notices) |n| s.tasks.inbox.push(n) catch {}; // for the next attempt
        return e;
    };
    // `x` may be gone already.
    return null;
}

fn started(ctx: *anyopaque, _: *Runtime, r: *const subagent.Started) void {
    const x: *Start = @ptrCast(@alignCast(ctx));
    x.history = null; // the agent has it now
    x.b.forgive(x.target.agent_id);
    x.answer(.{ .resumed = .{ .output_path = r.output_path } });
    x.destroy();
}
