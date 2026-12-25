//! Runs the hooks of an event and merges what they say. Hooks come from the
//! settings, from the SDK host and from skills. Outcomes always arrive through
//! the completion queue, never from inside `fire`. Main thread only.
//!
//! Hooks run side by side unless one of them asks for order. Background hooks
//! decide nothing; what they say joins a later request.

const Engine = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const util = @import("../base/util.zig");
const child_env = @import("../base/env.zig");
const c = @import("../runtime/contracts.zig");
const HttpClient = @import("../model/fetch.zig").HttpClient;
const types = @import("types.zig");
const config = @import("config.zig");
const matcher = @import("matcher.zig");
const output = @import("output.zig");
const merge = @import("merge.zig");
const command = @import("command.zig");
const http = @import("http.zig");
const prompt = @import("prompt.zig");
const SessionEnv = @import("session_env.zig");
const Allocator = std.mem.Allocator;
const Hook = types.Hook;

const max_hooks = 1000;
/// What background hooks said and no request has seen yet.
const max_waiting = 100;
/// How long the end of a session waits for hooks that may start a Turn.
pub const rewake_flush_ms = 4_000;
const min_end_ms = 1_500;
const max_end_ms = 60_000;

pub const Reply = union(enum) {
    /// The hook's JSON output; null when it had none.
    output: ?json.Value,
    /// It failed, timed out or was taken back. Never blocks anything.
    failed,
};
/// Main thread, exactly once, never from inside `call`. The reply is valid
/// only during the call.
pub const ReplyCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *c.Runtime, Reply) void,
};

pub const Request = struct {
    scope: *c.Scope,
    id: []const u8,
    input: json.Value,
    tool_use_id: ?[]const u8,
    timeout_ms: u64,
};

/// Reaches the host. False: the request could not be sent, and the
/// continuation will not run.
pub const Caller = struct {
    ptr: *anyopaque,
    call: *const fn (*anyopaque, Request, ReplyCont) bool,
};

/// What every hook learns about the session.
pub const Session = struct {
    transcript_path: []const u8 = "",
    engine_mode: ?struct { ptr: *const anyopaque, get: *const fn (*const anyopaque, *const c.Scope) c.PermissionMode } = null,
    model: ?struct { ptr: *const anyopaque, get: *const fn (*const anyopaque) []const u8 } = null,
};

/// Takes texts for people and for the model.
pub const Say = struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void };

/// First-party runtime Stop hook (e.g. goal-loop-stop) evaluated for the main agent.
pub const SystemStopHook = struct {
    ptr: *anyopaque,
    run: *const fn (*anyopaque, Allocator) Allocator.Error!output.Effect,
};

rt: *c.Runtime,
session: Session = .{},
caller: ?Caller = null,
/// False: no hook runs, not even those of the SDK host.
enabled: bool = true,
/// The environment of commands.
env: child_env.Options = .{},
/// For hooks that are HTTP endpoints.
client: ?*HttpClient = null,
/// `allowedHttpHookUrls`; null allows all.
allowed_urls: ?[]const []const u8 = null,
/// For hooks that ask a model.
provider: ?c.Provider = null,
session_env: ?*SessionEnv = null,
/// Directory for texts that were cut.
overflow_dir: ?[]const u8 = null,
/// Set with `--include-hook-events`.
frames: ?c.Output = null,
/// Told about problems that are not the model's business.
warn: ?Say = null,
/// Also say what hooks have to say to people, and why one failed. For the text
/// format; frames show it otherwise.
talk: bool = false,
/// Starts a Turn with the text. Without it such hooks run in the foreground.
rewake: ?Say = null,
/// First-party Stop hook for the main conversation (goal-loop-stop).
system_stop: ?SystemStopHook = null,

/// Owns the registered hooks.
arena: ?std.heap.ArenaAllocator = null,
/// By source, then in the order they were declared.
registered: std.ArrayList(Hook) = .empty,
scoped: std.ArrayList(Scoped) = .empty,
waiting: std.ArrayList([]const u8) = .empty,
/// Last async SessionStart digest per hook key (cleared on sync SessionStart).
last_async_session_start: std.StringHashMapUnmanaged([20]u8) = .empty,
/// Background hooks that run, and those of them that may start a Turn.
background: usize = 0,
rewaking: usize = 0,
/// Ends background hooks with the session.
background_cancel: c.Cancel = .{},
/// Never set: SessionEnd hooks also run when everything else was cancelled.
/// Their time is short.
end_cancel: c.Cancel = .{},

const Scoped = struct {
    owner: []const u8,
    arena: std.heap.ArenaAllocator,
    hooks: []Hook,
    /// Hooks that ran once and are done.
    gone: []bool,
    /// Runs that still use the hooks.
    users: usize = 0,
    dropped: bool = false,
};

pub fn hooks(e: *Engine) c.Hooks {
    return .{ .ptr = e, .fire = fire };
}

/// Whether at least one hook is registered for `event` and hooks are enabled.
pub fn hasEvent(e: *const Engine, event: c.HookEvent) bool {
    if (!e.enabled) return false;
    for (e.registered.items) |h| {
        if (h.event != event) continue;
        if (h.action == .callback and e.caller == null) continue;
        return true;
    }
    for (e.scoped.items) |*s| {
        if (s.dropped) continue;
        for (s.hooks, s.gone) |h, gone| if (!gone and h.event == event) return true;
    }
    return false;
}

pub fn deinit(e: *Engine) void {
    for (e.waiting.items) |t| e.rt.gpa.free(t);
    e.waiting.deinit(e.rt.gpa);
    var it = e.last_async_session_start.keyIterator();
    while (it.next()) |k| e.rt.gpa.free(k.*);
    e.last_async_session_start.deinit(e.rt.gpa);
    for (e.scoped.items) |*s| s.arena.deinit();
    e.scoped.deinit(e.rt.gpa);
    if (e.arena) |*a| a.deinit();
}

pub fn clearAsyncSessionStartDedup(e: *Engine) void {
    var it = e.last_async_session_start.keyIterator();
    while (it.next()) |k| e.rt.gpa.free(k.*);
    e.last_async_session_start.clearRetainingCapacity();
}

fn allocator(e: *Engine) Allocator {
    if (e.arena == null) e.arena = .init(e.rt.gpa);
    return e.arena.?.allocator();
}

/// Adds hooks from the settings. What they point to must outlive the engine.
pub fn add(e: *Engine, list: []const Hook) Allocator.Error!void {
    for (list) |h| {
        if (e.registered.items.len >= max_hooks) return;
        var at = e.registered.items.len;
        while (at > 0 and @backingInt(e.registered.items[at - 1].source) > @backingInt(h.source)) at -= 1;
        try e.registered.insert(e.allocator(), at, h);
    }
}

/// Adds the hooks of an `initialize` request: `{Event: [{matcher, hookCallbackIds, timeout}]}`.
/// Unknown events and entries without ids are skipped.
pub fn registerCallbacks(e: *Engine, v: json.Value) Allocator.Error!void {
    if (v != .object) return;
    const a = e.allocator();
    for (v.object.keys(), v.object.values()) |name, groups| {
        const event = std.meta.stringToEnum(c.HookEvent, name) orelse continue;
        const before = e.registered.items.len;
        for (json.items(groups)) |group| {
            const pattern = json.str(group, "matcher");
            for (json.arr(group, "hookCallbackIds")) |id| {
                if (id != .string or id.string.len == 0) continue;
                try e.add(&.{.{
                    .event = event,
                    .source = .runtime,
                    .matcher = if (pattern.len > 0) try a.dupe(u8, pattern) else null,
                    .timeout_ms = config.milliseconds(json.float(group, "timeout")) orelse types.default_timeout_ms,
                    .timed = config.milliseconds(json.float(group, "timeout")) != null,
                    .name = try std.fmt.allocPrint(a, "sdk:{s}:{s}", .{ name, id.string }),
                    .action = .{ .callback = try a.dupe(u8, id.string) },
                }});
            }
        }
        if (e.registered.items.len > before and !event.fired()) try e.tell("Warning: {s} hooks are not supported yet by headless qodercli and will not run.", .{name});
    }
}

pub const ScopedFor = enum {
    /// Its text is in the conversation of the main agent.
    skill,
    /// A child agent has these in its definition. As in QC, `Stop` then means
    /// the end of that agent, and `once` does not count.
    agent,
    /// A skill that runs in an agent of its own.
    fork,
};

/// Replaces the hooks of a skill or an agent. Copies `v`, the `hooks` section
/// of its file. The main agent sees those of owners that start with "skill:",
/// an agent those with its id.
pub fn registerScoped(e: *Engine, owner: []const u8, v: json.Value, what: ScopedFor) Allocator.Error!void {
    e.clearScoped(owner);
    var arena: std.heap.ArenaAllocator = .init(e.rt.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var loaded: config.Loaded = .{};
    try config.read(a, &loaded, try json.clone(a, v), .runtime);
    for (loaded.diagnostics.items) |d| try e.tell("[hooks] Failed to load {s} hook from {s}: {s}", .{ d.event orelse "unknown", owner, d.message });
    for (loaded.late.items) |d| {
        const event = d.event orelse if (d.field) |f| (if (std.mem.startsWith(u8, f, "hooks.")) f["hooks.".len..] else f) else "unknown";
        try e.tell("[hooks] Failed to load {s} hook from {s}: {s}", .{ event, owner, d.message });
    }
    if (what != .skill) for (loaded.hooks.items) |*h| {
        if (h.event == .Stop) h.event = .SubagentStop;
        if (what == .agent) h.once = false;
    };
    const gone = try a.alloc(bool, loaded.hooks.items.len);
    @memset(gone, false);
    const name = try a.dupe(u8, owner);
    try e.scoped.append(e.rt.gpa, .{ .owner = name, .arena = arena, .hooks = loaded.hooks.items, .gone = gone });
}

pub fn clearScoped(e: *Engine, owner: []const u8) void {
    for (e.scoped.items) |*s| if (std.mem.eql(u8, s.owner, owner)) {
        s.dropped = true;
    };
    e.sweep();
}

/// Frees dropped hooks that no run uses any more.
fn sweep(e: *Engine) void {
    var i = e.scoped.items.len;
    while (i > 0) {
        i -= 1;
        const s = &e.scoped.items[i];
        if (!s.dropped or s.users > 0) continue;
        s.arena.deinit();
        _ = e.scoped.orderedRemove(i);
    }
}

fn tell(e: *Engine, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const w = e.warn orelse return;
    const text = try std.fmt.allocPrint(e.rt.gpa, fmt, args);
    defer e.rt.gpa.free(text);
    w.func(w.ptr, text);
}

/// Moves what background hooks said into `a`.
pub fn drainAsync(e: *Engine, a: Allocator) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, e.waiting.items.len);
    for (out, e.waiting.items) |*x, t| x.* = try a.dupe(u8, t);
    for (e.waiting.items) |t| e.rt.gpa.free(t);
    e.waiting.clearRetainingCapacity();
    return out;
}

/// The session is over: nobody hears background hooks any more.
pub fn endBackground(e: *Engine) void {
    e.rewake = null;
    e.background_cancel.set();
}

/// Nobody waits long for hooks once the session is over: all of them together
/// get as long as the most patient one asks for, within limits.
fn endTime(calls: []const Call) u64 {
    var most: u64 = 0;
    for (calls) |x| if (x.chosen.hook.timed) {
        most = @max(most, x.chosen.hook.timeout_ms);
    };
    return std.math.clamp(most, min_end_ms, max_end_ms);
}

fn slotOf(e: *Engine, x: Chosen) ?*Scoped {
    const y = x.scoped orelse return null;
    for (e.scoped.items) |*s| if (s.owner.ptr == y.owner.ptr) return s;
    return null;
}

/// A hook that refused with its exit code stays, or the next try would pass.
fn retire(e: *Engine, x: Chosen, ended: *const types.Ended) void {
    if (!x.hook.once or ended.effect == null or ended.failure.len > 0 or (ended.exit_code orelse 0) != 0) return;
    if (ended.effect.?.outcome.decision == .deny) return;
    if (e.slotOf(x)) |s| s.gone[x.scoped.?.index] = true;
}

// ---- one event --------------------------------------------------------------

const Run = struct {
    e: *Engine,
    event: c.HookEvent,
    scope: *c.Scope,
    arena: std.heap.ArenaAllocator,
    node: c.Runtime.Node,
    cont: c.HookCont,
    input: json.Value = .null,
    tool_name: []const u8 = "",
    session_source: []const u8 = "",
    calls: []Call = &.{},
    effects: []output.Effect = &.{},
    completed_order: []usize = &.{},
    completed_len: usize = 0,
    open: usize = 1, // `fire` itself
    /// Position in `calls` when they run one after the other.
    next: ?usize = null,
    /// When all hooks of the event must have ended.
    until_ms: ?i64 = null,
    merged: merge.Merged = .{},

    fn timeoutOf(run: *const Run, h: *const Hook) u64 {
        const until = run.until_ms orelse return h.timeout_ms;
        return @min(h.timeout_ms, @as(u64, @intCast(@max(1, until - util.monoMs(run.e.rt.io)))));
    }

    fn cancel(run: *const Run) *const c.Cancel {
        return if (run.event == .SessionEnd) &run.e.end_cancel else &run.scope.cancel;
    }

    fn done(run: *Run) void {
        run.open -= 1;
        if (run.open > 0) return;
        if (run.next) |i| if (i < run.calls.len) {
            run.next = i + 1;
            run.open = 1;
            run.calls[i].begin();
            return;
        };
        run.settle() catch {
            // Without memory nothing is known, and a tool must not run on that.
            run.merged = .{ .outcome = .{
                .ran = true,
                .decision = if (run.event == .PreToolUse) .deny else .none,
                .reason = "Out of memory",
                .display_reason = if (run.event == .PreToolUse) "PreToolUse hook system error" else "",
            } };
            run.e.rt.post(&run.node);
        };
    }

    fn settle(run: *Run) Allocator.Error!void {
        const a = run.arena.allocator();
        var effects = run.effects;
        var completed: []const usize = run.completed_order[0..run.completed_len];
        if (run.e.enabled and run.event == .Stop and run.scope.agent_id == null and !run.scope.cancel.requested()) {
            if (run.e.system_stop) |sys| {
                const eff = try sys.run(sys.ptr, a);
                var combined = try a.alloc(output.Effect, effects.len + 1);
                @memcpy(combined[0..effects.len], effects);
                combined[effects.len] = eff;
                effects = combined;
                if (completed.len == run.effects.len) {
                    var combined_order = try a.alloc(usize, completed.len + 1);
                    @memcpy(combined_order[0..completed.len], completed);
                    combined_order[completed.len] = effects.len - 1;
                    completed = combined_order;
                }
            }
        }
        run.merged = try merge.mergeWith(a, run.event, effects, .{ .ptr = run.e, .newPath = overflowPath }, .{
            .tool_name = run.tool_name,
            .session_source = run.session_source,
            .completed_order = if (completed.len == effects.len) completed else null,
        });
        if (run.event == .SessionStart and run.merged.outcome.reminders.len > 0) {
            run.e.clearAsyncSessionStartDedup();
        }
        if (run.e.talk and run.merged.system_message.len > 0) try run.e.tell("{s}", .{run.merged.system_message});
        if (run.merged.overflow.len == 0) return run.e.rt.post(&run.node);
        try run.e.rt.spawn(.{ .ctx = run, .func = saved }, save, run);
    }

    fn save(_: Allocator, run: *Run) c.Runtime.Result {
        for (run.merged.overflow) |x| saveText(run.e.rt.io, x);
        return .{};
    }

    fn saved(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const run: *Run = @ptrCast(@alignCast(ctx.?));
        rt.post(&run.node);
    }

    fn deliver(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const run: *Run = @ptrCast(@alignCast(ctx.?));
        run.cont.func(run.cont.ctx, rt, &run.merged.outcome);
    }

    fn dispose(node: *c.Runtime.Node, rt: *c.Runtime) void {
        const run: *Run = @fieldParentPtr("node", node);
        const e = run.e;
        for (run.calls) |*call| call.release();
        if (run.calls.len > 0) run.scope.release();
        run.arena.deinit();
        rt.gpa.destroy(run);
        e.sweep();
    }
};

fn saveText(io: std.Io, x: merge.Overflow) void {
    std.Io.Dir.cwd().createDirPath(io, util.dirname(x.path)) catch {};
    const f = std.Io.Dir.cwd().createFile(io, x.path, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch return;
    defer f.close(io);
    f.writeStreamingAll(io, x.text) catch {};
}

fn overflowPath(ptr: *anyopaque, a: Allocator) Allocator.Error!?[]const u8 {
    const e: *Engine = @ptrCast(@alignCast(ptr));
    return try std.fmt.allocPrint(a, "{s}/hook-output-{s}.txt", .{ e.overflow_dir orelse return null, &ids.newUuid(e.rt.io) });
}

/// Which hook to run, and who owns it.
const Chosen = struct {
    hook: *const Hook,
    scoped: ?struct { owner: []const u8, index: usize } = null,
};

/// One hook of one event.
const Call = struct {
    run: *Run,
    chosen: Chosen,
    index: usize,
    id: ids.Uuid = undefined,
    started_ms: i64 = 0,
    retained: bool = false,

    fn begin(call: *Call) void {
        call.start() catch call.ended(&.{ .failure = "Out of memory" });
    }

    fn release(call: *Call) void {
        if (!call.retained) return;
        call.retained = false;
        if (call.run.e.slotOf(call.chosen)) |s| s.users -= 1;
    }

    fn start(call: *Call) Allocator.Error!void {
        const run = call.run;
        const e = run.e;
        const a = run.arena.allocator();
        const h = call.chosen.hook;
        call.id = ids.newUuid(e.rt.io);
        call.started_ms = util.monoMs(e.rt.io);
        switch (h.action) {
            .callback => |id| {
                const caller = e.caller orelse return call.ended(&.{});
                const tool_use_id = json.str(run.input, "tool_use_id");
                const sent = caller.call(caller.ptr, .{
                    .scope = run.scope,
                    .id = id,
                    .input = run.input,
                    .tool_use_id = if (tool_use_id.len > 0) tool_use_id else null,
                    .timeout_ms = run.timeoutOf(h),
                }, .{ .ctx = call, .func = onReply });
                if (!sent) call.ended(&.{});
            },
            .command => |x| {
                if (try command.pluginProblem(a, x)) |why| return call.refuse(why);
                call.announce();
                var o = try commandOptions(e, a, h, run.scope, run.input, call.index, &call.id);
                o.timeout_ms = run.timeoutOf(h);
                o.cancel = run.cancel();
                o.bg_cancel = &e.background_cancel;
                if (e.frames != null) o.on_progress = .{ .ctx = call, .func = onProgress };
                if (run.event != .SessionEnd and h.rewake == null) {
                    const ds = try DetachedCommand.create(e, call, run.scope, run.event, call.chosen, call.index, &call.id, call.started_ms, run.tool_name, run.session_source);
                    errdefer ds.destroy();
                    o.on_detach = .{ .ctx = ds, .func = DetachedCommand.onDetach };
                    if (e.frames != null) o.on_progress = .{ .ctx = ds, .func = DetachedCommand.onProgress };
                    try command.start(e.rt, o, .{ .ctx = ds, .func = DetachedCommand.onCommand });
                } else {
                    try command.start(e.rt, o, .{ .ctx = call, .func = onCommand });
                }
            },
            .http => |x| {
                const client = e.client orelse return call.refuse("HTTP hooks are not available");
                if (try http.problem(a, x.url, e.allowed_urls)) |why| return call.ended(&.{ .failure = why });
                call.announce();
                try http.start(e.rt, .{ .client = client, .http = x, .event = run.event, .input = run.input, .timeout_ms = run.timeoutOf(h), .cancel = run.cancel(), .env = &try child_env.filter(a, e.rt.env, e.env) }, .{ .ctx = call, .func = onEnded });
            },
            .prompt => |x| {
                const provider = e.provider orelse return call.ended(&.{ .failure = "Prompt hooks are not available" });
                try prompt.start(e.rt, .{
                    .provider = provider,
                    .prompt = x,
                    .event = run.event,
                    .input = run.input,
                    .session_id = run.scope.session_id,
                    .agent_id = run.scope.agent_id,
                    .main_key = run.scope.modelKey(),
                    .timeout_ms = run.timeoutOf(h),
                    .cancel = run.cancel(),
                }, .{ .ctx = call, .func = onEnded });
            },
            .agent => {
                if (agentBlocks(run.event)) {
                    const reason = try agentRefusal(a, run.event, h);
                    var effect = types.blocking(reason);
                    effect.outcome.unsupported_agent = true;
                    return call.ended(&.{ .effect = effect });
                }
                return call.ended(&.{});
            },
        }
    }

    fn agentBlocks(event: c.HookEvent) bool {
        return switch (event) {
            .PreToolUse, .UserPromptSubmit, .PreCompact, .TaskCreated, .TaskCompleted, .PermissionRequest, .Stop, .SubagentStop, .PostToolUse, .PostToolUseFailure => true,
            else => false,
        };
    }

    fn agentRefusal(a: Allocator, event: c.HookEvent, h: *const Hook) Allocator.Error![]const u8 {
        const trimmed = std.mem.trim(u8, h.matcher orelse "", " \t\r\n");
        const m = if (trimmed.len > 0) trimmed else "*";
        if (h.condition) |cond| {
            return std.fmt.allocPrint(a, "{t} agent hook (matcher \"{s}\", if \"{s}\") refused: {s}", .{ event, m, cond, config.unsupported_agent_reason });
        }
        return std.fmt.allocPrint(a, "{t} agent hook (matcher \"{s}\") refused: {s}", .{ event, m, config.unsupported_agent_reason });
    }

    fn refuse(call: *Call, why: []const u8) void {
        call.ended(&.{ .failure = why, .response = .{ .stderr = why, .output = why, .exit_code = 1, .outcome = .@"error" } });
    }

    fn announce(call: *Call) void {
        frameStarted(call.run.e, call.run.scope, &call.id, call.chosen.hook);
    }

    fn onProgress(ctx: *anyopaque, r: *const types.Response) void {
        const call: *Call = @ptrCast(@alignCast(ctx));
        frameProgress(call.run.e, call.run.scope, &call.id, call.chosen.hook, r);
    }

    fn onCommand(ctx: *anyopaque, _: *c.Runtime, ended_: *const types.Ended, exports: []const u8) void {
        const call: *Call = @ptrCast(@alignCast(ctx));
        // One without a file must not wipe what an earlier hook with its number left.
        if (hasEnvFile(call.chosen.hook)) if (call.run.e.session_env) |s| s.setFor(call.chosen.hook.event, call.index, exports) catch {};
        call.ended(ended_);
    }

    fn onEnded(ctx: *anyopaque, _: *c.Runtime, ended_: *const types.Ended) void {
        const call: *Call = @ptrCast(@alignCast(ctx));
        call.ended(ended_);
    }

    fn onReply(ctx: *anyopaque, _: *c.Runtime, r: Reply) void {
        const call: *Call = @ptrCast(@alignCast(ctx));
        call.read(r) catch call.ended(&.{ .failure = "Out of memory" });
    }

    fn read(call: *Call, r: Reply) Allocator.Error!void {
        const run = call.run;
        const v = switch (r) {
            .failed => return call.ended(&.{}),
            .output => |v| v orelse return call.ended(&.{ .effect = .{} }),
        };
        switch (try output.check(run.arena.allocator(), run.event, v, .{ .nulls = true })) {
            .ok => |x| call.ended(&.{ .effect = x }),
            .bad => {
                try run.e.tell("Warning: the output of hook {s} is not valid and was ignored.", .{call.chosen.hook.name});
                call.ended(&.{});
            },
        }
    }

    fn ended(call: *Call, x: *const types.Ended) void {
        const run = call.run;
        const h = call.chosen.hook;
        if (x.response) |*r| frameResponse(run.e, run.scope, &call.id, h, r, util.monoMs(run.e.rt.io) - call.started_ms);
        if (run.e.talk and x.failure.len > 0) run.e.tell("[hook] {t} {s}: {s}", .{ run.event, util.firstLine(h.name, 200), x.failure }) catch {};
        if (x.effect) |effect| {
            call.keep(effect) catch {
                run.effects[call.index] = .{ .outcome = .{ .ran = true, .decision = if (run.event == .PreToolUse) .deny else .none, .reason = "Out of memory" }, .display_reason = if (run.event == .PreToolUse) "PreToolUse hook system error" else "" };
            };
            run.e.retire(call.chosen, x);
        } else if (x.failure.len > 0) {
            const msg = run.arena.allocator().dupe(u8, x.failure) catch x.failure;
            run.effects[call.index] = .{ .outcome = .{}, .failed = true, .failure_message = msg };
        }
        if (run.completed_len < run.completed_order.len) {
            run.completed_order[run.completed_len] = call.index;
            run.completed_len += 1;
        }
        run.done();
    }

    /// The effect goes away when this call returns.
    fn keep(call: *Call, effect: output.Effect) Allocator.Error!void {
        const run = call.run;
        const a = run.arena.allocator();
        var x = effect;
        const o = &x.outcome;
        o.reason = try a.dupe(u8, o.reason);
        o.stop_reason = try a.dupe(u8, o.stop_reason);
        if (o.updated_input) |v| o.updated_input = try json.clone(a, v);
        if (o.updated_output) |v| o.updated_output = try json.clone(a, v);
        if (o.updated_mcp_output) |v| o.updated_mcp_output = try json.clone(a, v);
        o.permission.updates = try c.PermissionUpdate.cloneAll(a, o.permission.updates);
        x.context = try a.dupe(u8, x.context);
        x.text = try a.dupe(u8, x.text);
        x.system_message = try a.dupe(u8, x.system_message);
        x.initial_user_message = try a.dupe(u8, x.initial_user_message);
        x.display_reason = try a.dupe(u8, x.display_reason);
        if (x.stop_stderr) |ss| x.stop_stderr = try a.dupe(u8, ss);
        x.worktree_path = try a.dupe(u8, x.worktree_path);
        // The host knows what it said; the names are for everybody else.
        switch (call.chosen.hook.action) {
            .callback, .agent => {},
            .prompt => o.hook_name = call.chosen.hook.name,
            .command => |y| {
                o.hook_name = call.chosen.hook.name;
                o.hook_command = y.command;
            },
            .http => |y| {
                o.hook_name = call.chosen.hook.name;
                o.hook_command = y.url;
            },
        }
        run.effects[call.index] = x;
        // The next one sees the input with what this one changed.
        if (run.next != null and run.event == .PreToolUse) if (o.updated_input) |v| if (v == .object) {
            var all = try json.clone(a, json.get(run.input, "tool_input") orelse .null);
            if (all != .object) all = json.emptyObject();
            for (v.object.keys(), v.object.values()) |key, y| try json.put(a, &all, key, y);
            try json.put(a, &run.input, "tool_input", all);
        };
    }
};

/// Whether the hook can prepare the environment of later commands.
fn hasEnvFile(h: *const Hook) bool {
    return (h.event == .SessionStart or h.event == .FileChanged) and h.action == .command and h.action.command.args == null and h.action.command.shell == .bash;
}

fn commandOptions(e: *Engine, a: Allocator, h: *const Hook, scope: *c.Scope, input: json.Value, index: usize, call_id: ?[]const u8) Allocator.Error!command.Options {
    var root = scope;
    while (root.parent) |p| root = p;
    const x = h.action.command;
    return .{
        .command = x,
        .event = h.event,
        .input = try json.stringifyOpts(a, input, .{ .sort_keys = false }),
        .cwd = scope.cwd,
        .project_root = root.workspace.root,
        .env = e.env,
        .timeout_ms = h.timeout_ms,
        .cancel = &scope.cancel,
        .env_file = if (hasEnvFile(h)) if (e.session_env) |s| try s.pathForCall(a, h.event, index, call_id) else null else null,
        .on_progress = null,
    };
}

/// Fires `FileChanged` asynchronously (fire-and-forget, observability and
/// `QODER_ENV_FILE` updates only) after `Write`, `Edit`, or `NotebookEdit`.
pub fn fireFileChanged(e: *Engine, scope: *c.Scope, file_path: []const u8, event: []const u8) void {
    if (!e.enabled or !e.hasEvent(.FileChanged)) return;
    var tmp: std.heap.ArenaAllocator = .init(e.rt.gpa);
    defer tmp.deinit();
    const input = json.object(tmp.allocator(), .{ .file_path = file_path, .event = event }) catch return;
    const Noop = struct {
        fn done(_: ?*anyopaque, _: *c.Runtime, _: *const c.HookOutcome) void {}
    };
    fire(e, scope, .FileChanged, input, .{ .ctx = e, .func = Noop.done });
}

fn fire(ptr: *anyopaque, scope: *c.Scope, event: c.HookEvent, input: json.Value, cont: c.HookCont) void {
    const e: *Engine = @ptrCast(@alignCast(ptr));
    const run = e.rt.gpa.create(Run) catch @panic("out of memory"); // a lost outcome would hang the caller
    run.* = .{ .e = e, .event = event, .scope = scope, .arena = .init(e.rt.gpa), .node = undefined, .cont = cont };
    run.node = .{ .cont = .{ .ctx = run, .func = Run.deliver }, .dispose = Run.dispose };
    if (e.enabled) e.start(run, input) catch {
        run.effects = &.{};
        if (event == .PreToolUse) {
            run.merged = .{ .outcome = .{
                .ran = true,
                .decision = .deny,
                .reason = "Out of memory",
                .display_reason = "PreToolUse hook system error",
            } };
            return e.rt.post(&run.node);
        }
    };
    run.done();
}

fn start(e: *Engine, run: *Run, input: json.Value) Allocator.Error!void {
    const a = run.arena.allocator();
    const list = try e.choose(a, run.scope, run.event, input);
    if (list.len == 0) return;
    run.input = try e.describe(a, run.scope, run.event, input);
    if (matcher.isToolEvent(run.event)) {
        run.tool_name = try a.dupe(u8, json.str(input, "tool_name"));
    } else if (run.event == .FileChanged) {
        run.tool_name = try a.dupe(u8, util.basename(json.str(input, "file_path")));
    }
    if (run.event == .SessionStart) run.session_source = try a.dupe(u8, json.str(input, "source"));

    var calls: std.ArrayList(Call) = .empty;
    var sequential = false;
    for (list) |x| {
        // One that may wake the model runs in the foreground when nobody can be woken.
        const behind = if (x.hook.rewake != null) e.rewake != null else x.hook.background;
        if (behind) {
            try Background.start(e, x, run.scope, run.input);
            continue;
        }
        sequential = sequential or x.hook.sequential;
        try calls.append(a, .{ .run = run, .chosen = x, .index = calls.items.len });
    }
    if (calls.items.len == 0) return;
    run.effects = try a.alloc(output.Effect, calls.items.len);
    @memset(run.effects, .{ .outcome = .{} });
    run.completed_order = try a.alloc(usize, calls.items.len);
    run.completed_len = 0;
    run.calls = calls.items;
    if (run.event == .SessionEnd) run.until_ms = util.monoMs(e.rt.io) + @as(i64, @intCast(endTime(run.calls)));
    run.scope.retain();
    for (run.calls) |*call| if (e.slotOf(call.chosen)) |s| {
        s.users += 1;
        call.retained = true;
    };
    if (sequential) {
        run.next = 0;
        return;
    }
    run.open += run.calls.len;
    for (run.calls) |*call| call.begin();
}

/// The hooks that concern the event, in order and without repeats.
fn choose(e: *Engine, a: Allocator, scope: *const c.Scope, event: c.HookEvent, input: json.Value) Allocator.Error![]const Chosen {
    var out: std.ArrayList(Chosen) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    // Who fires these leaves the type to `describe`.
    const value = matcher.subject(event, input) orelse if (event == .SubagentStart or event == .SubagentStop) scope.agent_type else null;
    for (e.registered.items) |*h| try e.consider(a, &out, &seen, .{ .hook = h }, event, value);
    for (e.scoped.items) |*s| {
        if (s.dropped) continue;
        const mine = if (scope.agent_id) |id| std.mem.eql(u8, s.owner, id) else std.mem.startsWith(u8, s.owner, "skill:");
        if (!mine) continue;
        for (s.hooks, s.gone, 0..) |*h, gone, i| if (!gone) try e.consider(a, &out, &seen, .{ .hook = h, .scoped = .{ .owner = s.owner, .index = i } }, event, value);
    }
    var kept: usize = 0;
    for (out.items) |x| {
        if (x.hook.condition != null and !try matcher.holds(a, x.hook.condition, input)) continue;
        out.items[kept] = x;
        kept += 1;
    }
    return out.items[0..kept];
}

fn consider(e: *Engine, a: Allocator, out: *std.ArrayList(Chosen), seen: *std.StringHashMapUnmanaged(void), x: Chosen, event: c.HookEvent, value: ?[]const u8) Allocator.Error!void {
    if (x.hook.event != event) return;
    if (!(try matcher.matches(a, event, x.hook.matcher, value)).yes) return;
    const slot = try seen.getOrPut(a, try x.hook.key(a));
    if (slot.found_existing) return;
    if (x.hook.action == .callback and e.caller == null) return;
    try out.append(a, x);
}

/// Hooks always knew this mode under its older name.
fn modeName(m: c.PermissionMode) []const u8 {
    return if (m == .bypass_permissions) "yolo" else m.wireName();
}

/// The input with the fields that every event has.
fn describe(e: *Engine, a: Allocator, scope: *c.Scope, event: c.HookEvent, input: json.Value) Allocator.Error!json.Value {
    const compaction = event == .PreCompact or event == .PostCompact;
    const anonymous = event == .UserPromptSubmit or event == .SessionEnd; // QC gives them no model
    var v = try json.object(a, .{
        .session_id = scope.session_id,
        .transcript_path = e.session.transcript_path,
        .cwd = scope.cwd,
        .hook_event_name = @as([]const u8, @tagName(event)),
        .workspace_dirs = scope.workspace.write_roots,
        .model = @as(?[]const u8, if (anonymous) null else if (e.session.model) |m| m.get(m.ptr) else null),
        .permission_mode = @as(?[]const u8, if (compaction) null else if (e.session.engine_mode) |m| modeName(m.get(m.ptr, scope)) else null),
        .agent_id = @as(?[]const u8, if (compaction) null else scope.agent_id),
        .agent_type = @as(?[]const u8, if (compaction) null else scope.agent_type),
    });
    if (input == .object) for (input.object.keys(), input.object.values()) |key, x| try json.put(a, &v, key, try json.clone(a, x));
    return v;
}

// ---- in the background ------------------------------------------------------

/// A hook that nobody waits for. Owns copies of everything.
const Background = struct {
    e: *Engine,
    arena: std.heap.ArenaAllocator,
    scope: *c.Scope,
    hook: Hook,
    /// Where it comes from.
    chosen: Chosen,
    input: json.Value,
    id: ids.Uuid,
    started_ms: i64,

    fn start(e: *Engine, chosen: Chosen, scope: *c.Scope, input: json.Value) Allocator.Error!void {
        const h = chosen.hook;
        const b = try e.rt.gpa.create(Background);
        errdefer e.rt.gpa.destroy(b);
        b.* = .{ .e = e, .arena = .init(e.rt.gpa), .scope = scope, .hook = h.*, .chosen = chosen, .input = .null, .id = ids.newUuid(e.rt.io), .started_ms = util.monoMs(e.rt.io) };
        errdefer b.arena.deinit();
        const a = b.arena.allocator();
        b.hook = try copy(a, h);
        b.input = try json.clone(a, input);
        switch (b.hook.action) {
            .command => |x| {
                if (try command.pluginProblem(a, x) != null) return b.drop();
                var o = try commandOptions(e, a, &b.hook, scope, b.input, 0, &b.id);
                o.lenient = true;
                o.async_response = b.hook.rewake == null or e.rewake == null;
                o.cancel = &e.background_cancel;
                o.env_file = null;
                if (e.frames != null) o.on_progress = .{ .ctx = b, .func = onProgress };
                try command.start(e.rt, o, .{ .ctx = b, .func = onCommand });
            },
            .http => |x| {
                const client = e.client orelse return b.drop();
                if (try http.problem(a, x.url, e.allowed_urls) != null) return b.drop();
                try http.start(e.rt, .{ .client = client, .http = x, .event = b.hook.event, .input = b.input, .timeout_ms = b.hook.timeout_ms, .cancel = &e.background_cancel, .env = &try child_env.filter(a, e.rt.env, e.env) }, .{ .ctx = b, .func = onEnded });
            },
            .prompt => |x| {
                const provider = e.provider orelse return b.drop();
                try prompt.start(e.rt, .{ .provider = provider, .prompt = x, .event = b.hook.event, .input = b.input, .session_id = scope.session_id, .agent_id = scope.agent_id, .main_key = scope.modelKey(), .timeout_ms = b.hook.timeout_ms, .cancel = &e.background_cancel }, .{ .ctx = b, .func = onEnded });
            },
            .callback, .agent => return b.drop(), // the host has its own marker for this; async agent hooks cannot block
        }
        scope.retain();
        if (e.slotOf(chosen)) |s| s.users += 1;
        e.background += 1;
        if (b.hook.rewake != null and e.rewake != null) e.rewaking += 1 else b.hook.rewake = null;
        if (b.hook.action != .prompt) frameStarted(e, scope, &b.id, &b.hook);
    }

    fn copy(a: Allocator, h: *const Hook) Allocator.Error!Hook {
        var x = h.*;
        x.name = try a.dupe(u8, h.name);
        if (h.rewake) |r| x.rewake = .{ .message = if (r.message) |s| try a.dupe(u8, s) else null, .summary = if (r.summary) |s| try a.dupe(u8, s) else null };
        // The executors copy what the action points to before they return.
        return x;
    }

    fn drop(b: *Background) void {
        const e = b.e;
        b.arena.deinit();
        e.rt.gpa.destroy(b);
    }

    fn onProgress(ctx: *anyopaque, r: *const types.Response) void {
        const b: *Background = @ptrCast(@alignCast(ctx));
        frameProgress(b.e, b.scope, &b.id, &b.hook, r);
    }

    fn onCommand(ctx: *anyopaque, rt: *c.Runtime, x: *const types.Ended, _: []const u8) void {
        onEnded(ctx, rt, x);
    }

    fn onEnded(ctx: *anyopaque, _: *c.Runtime, x: *const types.Ended) void {
        const b: *Background = @ptrCast(@alignCast(ctx));
        const e = b.e;
        if (x.response) |*r| frameResponse(e, b.scope, &b.id, &b.hook, r, util.monoMs(e.rt.io) - b.started_ms);
        b.pass(x) catch {};
        e.retire(b.chosen, x);
        if (e.slotOf(b.chosen)) |s| s.users -= 1;
        e.background -= 1;
        if (b.hook.rewake != null) e.rewaking -= 1;
        b.scope.release();
        b.drop();
        e.sweep();
    }

    fn pass(b: *Background, x: *const types.Ended) Allocator.Error!void {
        const e = b.e;
        const a = b.arena.allocator();
        const effect = x.effect orelse return;
        if (b.hook.rewake) |r| {
            // Unless it wakes the model, it has nothing to say to it.
            if (x.exit_code == null or x.exit_code.? != 2) return;
            const say = e.rewake orelse return;
            const stdout = if (x.response) |y| y.stdout else "";
            const prefix = r.message orelse try std.fmt.allocPrint(a, "Stop hook blocking error from command \"{s}\":", .{b.hook.name});
            const summary = try summaryOf(a, stdout) orelse try collapse(a, r.summary orelse "Stop hook feedback");
            return say.func(say.ptr, try std.fmt.allocPrint(a, "<task-notification>\n<summary>{s}</summary>\n</task-notification>\n<system-reminder>{s} {s}</system-reminder>", .{ try escapeXml(a, summary), prefix, effect.outcome.reason }));
        }
        const matcher_label = if (b.hook.event == .SessionStart)
            json.str(b.input, "source")
        else if (matcher.isToolEvent(b.hook.event))
            json.str(b.input, "tool_name")
        else if (b.hook.event == .FileChanged)
            util.basename(json.str(b.input, "file_path"))
        else
            "";
        const hook_key = try b.hook.key(a);
        try e.enqueueAsyncJson(a, b.hook.event, hook_key, matcher_label, b.scope.session_id, effect);
    }

    /// A hook can print its own summary as JSON.
    fn summaryOf(a: Allocator, stdout: []const u8) Allocator.Error!?[]const u8 {
        var it = std.mem.splitScalar(u8, stdout, '\n');
        while (it.next()) |line| {
            const t = util.trimSpace(line);
            if (t.len == 0 or t[0] != '{') continue;
            const v = json.parseOrNull(a, t) orelse continue;
            if (json.get(v, "async") != null) continue;
            const s = util.trimSpace(json.str(v, "rewakeSummary"));
            return if (s.len > 0) try collapse(a, s) else null;
        }
        return null;
    }

    fn collapse(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
        while (it.next()) |w| {
            if (out.items.len > 0) try out.append(a, ' ');
            try out.appendSlice(a, w);
        }
        return util.truncateUtf16(out.items, 300);
    }

    fn escapeXml(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (s) |ch| switch (ch) {
            '&' => try out.appendSlice(a, "&amp;"),
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            '"' => try out.appendSlice(a, "&quot;"),
            '\'' => try out.appendSlice(a, "&apos;"),
            else => try out.append(a, ch),
        };
        return out.items;
    }
};

// ---- dynamic detach & async JSON delivery -----------------------------------

fn enqueueAsyncJson(
    e: *Engine,
    a: Allocator,
    event: c.HookEvent,
    hook_key: []const u8,
    matcher_label: []const u8,
    session_id: []const u8,
    effect: output.Effect,
) Allocator.Error!void {
    if (!effect.from_json) return;
    const sys = effect.system_message;
    const ctx = effect.context;
    if (sys.len == 0 and ctx.len == 0) return;

    if (event == .SessionStart) {
        var sha = std.crypto.hash.Sha1.init(.{});
        sha.update(session_id);
        sha.update("\x00");
        sha.update(sys);
        sha.update("\x00");
        sha.update(ctx);
        var digest: [20]u8 = undefined;
        sha.final(&digest);
        if (std.mem.eql(u8, matcher_label, "resume")) {
            if (e.last_async_session_start.get(hook_key)) |prev| {
                if (std.mem.eql(u8, &prev, &digest)) return;
            }
        }
        const slot = try e.last_async_session_start.getOrPut(e.rt.gpa, hook_key);
        if (!slot.found_existing) {
            slot.key_ptr.* = e.rt.gpa.dupe(u8, hook_key) catch {
                _ = e.last_async_session_start.remove(hook_key);
                return error.OutOfMemory;
            };
        }
        slot.value_ptr.* = digest;
    }

    const identity = if (matcher_label.len > 0)
        try std.fmt.allocPrint(a, "{t}:{s}", .{ event, matcher_label })
    else
        @tagName(event);

    for ([_][]const u8{ sys, ctx }) |text| {
        if (text.len == 0) continue;
        if (e.waiting.items.len >= max_waiting) {
            return e.tell("Warning: too many background hooks have something to say; one was dropped.", .{});
        }
        const escaped = try output.escapeReminderContent(a, text);
        const own = try std.fmt.allocPrint(e.rt.gpa, "<system-reminder>\n{s} hook additional context: {s}\n</system-reminder>\n", .{ identity, escaped });
        errdefer e.rt.gpa.free(own);
        try e.waiting.append(e.rt.gpa, own);
    }
}

/// Owns state for a sync command hook that may dynamically detach via `{"async": true}`.
const DetachedCommand = struct {
    e: *Engine,
    arena: std.heap.ArenaAllocator,
    call: ?*Call,
    scope: *c.Scope,
    event: c.HookEvent,
    chosen: Chosen,
    call_index: usize,
    has_env_file: bool,
    hook_name: []const u8,
    hook_key: []const u8,
    matcher_label: []const u8,
    session_id: []const u8,
    id: ids.Uuid,
    started_ms: i64,
    detached: bool = false,

    fn create(
        e: *Engine,
        call: *Call,
        scope: *c.Scope,
        event: c.HookEvent,
        chosen: Chosen,
        call_index: usize,
        id: *const ids.Uuid,
        started_ms: i64,
        tool_name: []const u8,
        session_source: []const u8,
    ) Allocator.Error!*DetachedCommand {
        const h = chosen.hook;
        const ds = try e.rt.gpa.create(DetachedCommand);
        errdefer e.rt.gpa.destroy(ds);
        ds.* = .{
            .e = e,
            .arena = .init(e.rt.gpa),
            .call = call,
            .scope = scope,
            .event = event,
            .chosen = chosen,
            .call_index = call_index,
            .has_env_file = hasEnvFile(h),
            .hook_name = "",
            .hook_key = "",
            .matcher_label = "",
            .session_id = "",
            .id = id.*,
            .started_ms = started_ms,
        };
        errdefer ds.arena.deinit();
        const a = ds.arena.allocator();
        ds.hook_name = try a.dupe(u8, h.name);
        ds.hook_key = try h.key(a);
        ds.matcher_label = try a.dupe(u8, if (event == .SessionStart) session_source else tool_name);
        ds.session_id = try a.dupe(u8, scope.session_id);
        return ds;
    }

    fn destroy(ds: *DetachedCommand) void {
        const gpa = ds.e.rt.gpa;
        ds.arena.deinit();
        gpa.destroy(ds);
    }

    fn onDetach(ctx: *anyopaque, _: *c.Runtime) void {
        const ds: *DetachedCommand = @ptrCast(@alignCast(ctx));
        if (ds.detached) return;
        const call = ds.call orelse return;
        ds.detached = true;
        ds.call = null;
        ds.scope.retain();
        if (ds.e.slotOf(ds.chosen)) |s| s.users += 1;
        ds.e.background += 1;
        call.ended(&.{});
    }

    fn onProgress(ctx: *anyopaque, r: *const types.Response) void {
        const ds: *DetachedCommand = @ptrCast(@alignCast(ctx));
        if (ds.detached) {
            const h: Hook = .{ .event = ds.event, .source = .runtime, .name = ds.hook_name, .action = .{ .callback = "" } };
            frameProgress(ds.e, ds.scope, &ds.id, &h, r);
        } else if (ds.call) |call| {
            Call.onProgress(call, r);
        }
    }

    fn onCommand(ctx: *anyopaque, rt: *c.Runtime, ended_: *const types.Ended, exports: []const u8) void {
        const ds: *DetachedCommand = @ptrCast(@alignCast(ctx));
        if (!ds.detached) {
            const call = ds.call.?;
            ds.destroy();
            Call.onCommand(call, rt, ended_, exports);
            return;
        }
        const e = ds.e;
        if (ds.has_env_file) if (e.session_env) |se| se.setFor(ds.event, ds.call_index, exports) catch {};
        if (ended_.response) |*r| {
            const h: Hook = .{ .event = ds.event, .source = .runtime, .name = ds.hook_name, .action = .{ .callback = "" } };
            frameResponse(e, ds.scope, &ds.id, &h, r, util.monoMs(e.rt.io) - ds.started_ms);
        }
        if (ended_.effect) |eff| {
            e.enqueueAsyncJson(ds.arena.allocator(), ds.event, ds.hook_key, ds.matcher_label, ds.session_id, eff) catch {};
        }
        if (ended_.effect != null) {
            e.retire(ds.chosen, ended_);
        } else if (ds.chosen.hook.once and ended_.failure.len == 0 and (ended_.exit_code orelse 1) == 0) {
            if (e.slotOf(ds.chosen)) |s| s.gone[ds.chosen.scoped.?.index] = true;
        }
        if (e.slotOf(ds.chosen)) |s| s.users -= 1;
        e.background -= 1;
        ds.scope.release();
        ds.destroy();
        e.sweep();
    }
};

// ---- output frames ----------------------------------------------------------

fn frameStarted(e: *Engine, scope: *c.Scope, id: *const ids.Uuid, h: *const Hook) void {
    e.frame(scope, .{ .type = "system", .subtype = "hook_started", .hook_id = @as([]const u8, id), .hook_name = h.name, .hook_event = @as([]const u8, @tagName(h.event)) });
}

fn frameProgress(e: *Engine, scope: *c.Scope, id: *const ids.Uuid, h: *const Hook, r: *const types.Response) void {
    e.frame(scope, .{ .type = "system", .subtype = "hook_progress", .hook_id = @as([]const u8, id), .hook_name = h.name, .hook_event = @as([]const u8, @tagName(h.event)), .stdout = r.stdout, .stderr = r.stderr, .output = r.output });
}

fn frameResponse(e: *Engine, scope: *c.Scope, id: *const ids.Uuid, h: *const Hook, r: *const types.Response, ms: i64) void {
    e.frame(scope, .{
        .type = "system",
        .subtype = "hook_response",
        .hook_id = @as([]const u8, id),
        .hook_name = h.name,
        .hook_event = @as([]const u8, @tagName(h.event)),
        .output = r.output,
        .stdout = r.stdout,
        .stderr = r.stderr,
        .exit_code = r.exit_code,
        .duration_ms = ms,
        .outcome = @as([]const u8, @tagName(r.outcome)),
    });
}

fn frame(e: *Engine, scope: *c.Scope, fields: anytype) void {
    const out = e.frames orelse return;
    var arena: std.heap.ArenaAllocator = .init(e.rt.gpa);
    defer arena.deinit();
    out.emit(out.ptr, scope, .{ .system = json.object(arena.allocator(), fields) catch return });
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "turn hooks: an engine without hooks answers later" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var e: Engine = .{ .rt = t.rt };
    var scope: c.Scope = undefined;
    var done = false;
    const h = e.hooks();
    h.fire(h.ptr, &scope, .PreToolUse, .null, .{ .ctx = &done, .func = struct {
        fn on(ctx: ?*anyopaque, _: *c.Runtime, o: *const c.HookOutcome) void {
            @as(*bool, @ptrCast(ctx.?)).* = !o.ran;
        }
    }.on });
    try testing.expect(!done);
    t.rt.pumpUntil(&done);
}

const Fixture = struct {
    t: c.Runtime.Testing,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    e: Engine,
    scope: *c.Scope,
    done: bool = false,
    outcome: c.HookOutcome = .{},
    said: std.ArrayList(u8) = .empty,

    fn init(f: *Fixture, settings: []const u8) !void {
        const t: c.Runtime.Testing = try .init();
        try t.env.put("PATH", "/usr/bin:/bin");
        f.* = .{ .t = t, .e = .{ .rt = t.rt }, .scope = try @import("../runtime/Scope.zig").create(t.rt, .{ .session_id = "S", .model_key = "p/m", .max_turns = 0, .cwd = "/", .permission_mode = .default, .tools = &.{} }) };
        f.e.warn = .{ .ptr = f, .func = onWarn };
        f.e.talk = true;
        const a = f.arena.allocator();
        var loaded: config.Loaded = .{};
        try config.read(a, &loaded, json.parseOrNull(a, settings).?, .user);
        try testing.expectEqual(0, loaded.diagnostics.items.len);
        try f.e.add(loaded.hooks.items);
    }
    fn deinit(f: *Fixture) void {
        f.e.background_cancel.set();
        while (f.t.rt.busy()) f.t.rt.pumpOnce();
        f.scope.release();
        f.e.deinit();
        f.t.deinit();
        f.arena.deinit();
    }
    fn onWarn(ptr: *anyopaque, text: []const u8) void {
        const f: *Fixture = @ptrCast(@alignCast(ptr));
        f.said.print(f.arena.allocator(), "{s}\n", .{text}) catch {};
    }
    fn on(ctx: ?*anyopaque, _: *c.Runtime, o: *const c.HookOutcome) void {
        const f: *Fixture = @ptrCast(@alignCast(ctx.?));
        const a = f.arena.allocator();
        f.outcome = o.*;
        f.outcome.reason = a.dupe(u8, o.reason) catch "";
        f.outcome.updated_input = if (o.updated_input) |v| json.clone(a, v) catch null else null;
        const list = a.alloc([]const u8, o.reminders.len) catch return;
        for (list, o.reminders) |*x, r| x.* = a.dupe(u8, r) catch "";
        f.outcome.reminders = list;
        f.done = true;
    }
    fn run(f: *Fixture, event: c.HookEvent, input: []const u8) c.HookOutcome {
        f.done = false;
        const h = f.e.hooks();
        h.fire(h.ptr, f.scope, event, json.parseOrNull(f.arena.allocator(), input).?, .{ .ctx = f, .func = on });
        f.t.rt.pumpUntil(&f.done);
        return f.outcome;
    }
};

const bash_ls = "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\"},\"tool_use_id\":\"t\"}";

test "hooks engine: one after the other, repeats and conditions" {
    var f: Fixture = undefined;
    try f.init(
        \\{"PreToolUse":[
        \\ {"matcher":"Bash","sequential":true,"hooks":[
        \\  {"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"updatedInput\":{\"command\":\"new\"}}}'"},
        \\  {"type":"command","command":"grep -q '\"command\":\"new\"' && echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"additionalContext\":\"saw it\"}}'"}]},
        \\ {"hooks":[{"type":"command","command":"exit 2","if":"Bash(rm *)"},{"type":"command","command":"echo text"},{"type":"command","command":"echo text"}]}]}
    );
    defer f.deinit();
    const o = f.run(.PreToolUse, bash_ls);
    try testing.expect(o.ran and o.decision == .none); // text grants nothing
    try testing.expectEqualStrings("new", json.str(o.updated_input.?, "command"));
    try testing.expectEqualStrings("<system-reminder>\nPreToolUse hook additional context (tool: Bash): saw it\n</system-reminder>\n", o.reminders[0]);
    f.e.enabled = false;
    try testing.expect(!f.run(.PreToolUse, bash_ls).ran);
}

test "hooks engine: a refusal wins, and errors do not block" {
    var f: Fixture = undefined;
    try f.init(
        \\{"PreToolUse":[{"hooks":[
        \\ {"type":"command","command":"echo '{\"decision\":\"approve\"}'"},
        \\ {"type":"command","command":"echo no >&2; exit 2"},
        \\ {"type":"command","command":"exit 7"}]}],
        \\ "PostToolUse":[{"hooks":[{"type":"command","command":"exit 7"},{"type":"command","command":"${QODER_PLUGIN_ROOT}/x"}]}]}
    );
    defer f.deinit();
    const o = f.run(.PreToolUse, bash_ls);
    try testing.expectEqual(.deny, o.decision);
    try testing.expectEqualStrings("no", o.reason);
    try testing.expectEqual(.none, f.run(.PostToolUse, bash_ls).decision);
    try testing.expect(std.mem.find(u8, f.said.items, "not associated with a plugin") != null);
}

test "hooks engine: background hooks and hooks of a skill" {
    var f: Fixture = undefined;
    try f.init(
        \\{"PreToolUse":[{"async":true,"hooks":[
        \\ {"type":"command","command":"echo plain-ignored"},
        \\ {"type":"command","command":"echo '{\"systemMessage\":\"later\"}'"}]}],
        \\ "Stop":[{"hooks":[{"type":"command","command":"echo why >&2; exit 2","asyncRewake":true}]}]}
    );
    defer f.deinit();
    try testing.expect(!f.run(.PreToolUse, bash_ls).ran);
    while (f.e.background > 0) f.t.rt.pumpOnce();
    const said = try f.e.drainAsync(f.arena.allocator());
    try testing.expectEqual(@as(usize, 1), said.len);
    try testing.expectEqualStrings("<system-reminder>\nPreToolUse:Bash hook additional context: later\n</system-reminder>\n", said[0]);

    // Without anybody to wake it is an ordinary hook.
    try testing.expectEqual(.deny, f.run(.Stop, "{}").decision);
    f.said.clearRetainingCapacity();
    f.e.rewake = .{ .ptr = &f, .func = Fixture.onWarn };
    try testing.expectEqual(.none, f.run(.Stop, "{}").decision);
    while (f.e.rewaking > 0) f.t.rt.pumpOnce();
    try testing.expect(std.mem.endsWith(u8, util.trimSpace(f.said.items), "blocking error from command \"echo why >&2; exit 2\": why</system-reminder>"));

    const v = json.parseOrNull(f.arena.allocator(), "{\"PostToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\",\"once\":true}]}]}").?;
    try f.e.registerScoped("skill:x", v, .skill);
    try f.e.registerScoped("other-agent", v, .agent);
    try testing.expect(!f.e.scoped.items[1].hooks[0].once);
    try testing.expect(f.run(.PostToolUse, bash_ls).ran);
    try testing.expect(!f.run(.PostToolUse, bash_ls).ran);
    f.e.clearScoped("skill:x");
    try testing.expectEqual(1, f.e.scoped.items.len);
}

test "hooks engine: the matcher of SubagentStart and SubagentStop is the type" {
    var f: Fixture = undefined;
    try f.init("{}");
    defer f.deinit();
    const parent = f.scope;
    f.scope = try @import("../runtime/Scope.zig").create(f.t.rt, .{ .session_id = "S", .cwd = "/", .tools = &.{}, .parent = parent, .agent_id = "a1", .agent_type = "Plan" });
    parent.release();
    inline for (.{ c.HookEvent.SubagentStart, c.HookEvent.SubagentStop }) |event| {
        inline for (.{ .{ "Explore", false }, .{ "Plan", true } }) |x| {
            const text = "{\"" ++ @tagName(event) ++ "\":[{\"matcher\":\"" ++ x[0] ++ "\",\"hooks\":[{\"type\":\"command\",\"command\":\"exit 0\"}]}]}";
            try f.e.registerScoped("a1", json.parseOrNull(f.arena.allocator(), text).?, .agent);
            try testing.expectEqual(x[1], f.run(event, "{}").ran);
        }
    }
}

test "hooks engine: a hook that runs once stays until it succeeded" {
    var f: Fixture = undefined;
    try f.init("{}");
    defer f.deinit();
    try f.e.registerScoped("skill:x", json.parseOrNull(f.arena.allocator(),
        \\{"PreToolUse":[{"hooks":[{"type":"command","command":"echo no >&2; exit 2","once":true}]}],
        \\ "PostToolUse":[{"async":true,"hooks":[{"type":"command","command":"echo '{\"systemMessage\":\"once\"}'","once":true}]}]}
    ).?, .skill);
    for (0..2) |_| try testing.expectEqual(.deny, f.run(.PreToolUse, bash_ls).decision);
    for (0..2) |_| {
        _ = f.run(.PostToolUse, bash_ls);
        while (f.e.background > 0) f.t.rt.pumpOnce();
    }
    try testing.expectEqual(1, (try f.e.drainAsync(f.arena.allocator())).len);
    // Hooks that still run keep what they came from.
    f.e.scoped.items[0].gone[1] = false;
    _ = f.run(.PostToolUse, bash_ls);
    f.e.clearScoped("skill:x");
    try testing.expectEqual(1, f.e.scoped.items.len);
    while (f.e.background > 0) f.t.rt.pumpOnce();
    try testing.expectEqual(0, f.e.scoped.items.len);
}

test "hooks engine: hooks that may wake the model" {
    var f: Fixture = undefined;
    try f.init(
        \\{"Stop":[{"async":true,"hooks":[{"type":"command","command":"echo fine; exit $CODE","asyncRewake":true}]}]}
    );
    defer f.deinit();
    try f.t.env.put("CODE", "2");
    // Nobody to wake: it decides at once, although its group is asynchronous.
    try testing.expectEqual(.deny, f.run(.Stop, "{}").decision);
    f.e.rewake = .{ .ptr = &f, .func = Fixture.onWarn };
    try f.t.env.put("CODE", "0");
    f.said.clearRetainingCapacity();
    _ = f.run(.Stop, "{}");
    while (f.e.background > 0) f.t.rt.pumpOnce();
    try testing.expectEqual(0, (try f.e.drainAsync(f.arena.allocator())).len);
    try testing.expectEqualStrings("", f.said.items);
}

test "hooks engine: a change of the input leaves the rest of it visible" {
    var f: Fixture = undefined;
    try f.init(
        \\{"PreToolUse":[{"sequential":true,"hooks":[
        \\  {"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"updatedInput\":{\"timeout\":5}}}'"},
        \\  {"type":"command","command":"grep '\"command\":\"ls\"' | grep -q '\"timeout\":5' && exit 2"}]}]}
    );
    defer f.deinit();
    try testing.expectEqual(.deny, f.run(.PreToolUse, bash_ls).decision);
}

test "hooks engine: the end of the session" {
    var f: Fixture = undefined;
    try f.init(
        \\{"SessionEnd":[{"sequential":true,"hooks":[
        \\  {"type":"command","command":"echo '{\"systemMessage\":\"it ran\"}'"},
        \\  {"type":"command","command":"sleep 4"},{"type":"command","command":"sleep 5"}]}]}
    );
    defer f.deinit(); // waits for the first sleep, which must outlast the limit below
    // Hooks run although everything was cancelled, but nobody waits long.
    f.scope.cancel.set();
    const before = util.monoMs(testing.io);
    _ = f.run(.SessionEnd, "{\"reason\":\"other\"}");
    try testing.expect(util.monoMs(testing.io) - before < 2 * min_end_ms);
    try testing.expect(std.mem.find(u8, f.said.items, "it ran") != null);

    const hook = f.e.registered.items[0];
    var slow = hook;
    slow.timed = true;
    slow.timeout_ms = 5000;
    const calls = [_]Call{ .{ .run = undefined, .index = 0, .chosen = .{ .hook = &hook } }, .{ .run = undefined, .index = 1, .chosen = .{ .hook = &slow } } };
    try testing.expectEqual(min_end_ms, endTime(calls[0..1]));
    try testing.expectEqual(5000, endTime(&calls));
    slow.timeout_ms = 600_000;
    try testing.expectEqual(max_end_ms, endTime(&calls));
}

test "hooks engine: the environment that hooks prepare lasts" {
    var f: Fixture = undefined;
    try f.init(
        \\{"SessionStart":[{"matcher":"startup","hooks":[{"type":"command","command":"echo 'export A=1' > \"$QODER_ENV_FILE\""}]},
        \\ {"matcher":"compact","hooks":[{"type":"command","command":"echo","args":["x"]}]}]}
    );
    defer f.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: SessionEnv = .{ .gpa = testing.allocator, .root = try tmp.dir.realPathFileAlloc(testing.io, ".", f.arena.allocator()), .session_id = "S" };
    defer env.deinit();
    f.e.session_env = &env;
    for ([_][]const u8{ "{\"source\":\"startup\"}", "{\"source\":\"compact\"}" }) |input| {
        _ = f.run(.SessionStart, input);
        try testing.expectEqualStrings("export A=1\n", env.script("S").?);
    }
}

test "hooks engine: HTTP hooks do not see the keys of model providers" {
    var f: Fixture = undefined;
    try f.init("{}");
    defer f.deinit();
    try f.t.env.put("MODEL_KEY", "sk-hidden");
    try f.t.env.put("HOOK_KEY", "visible");
    f.e.env.hidden = &.{"MODEL_KEY"};
    const fetch = @import("../model/fetch.zig");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var client: HttpClient = undefined;
    client.init(testing.allocator, threaded.io(), f.t.env);
    defer client.deinit();
    var server: fetch.TestServer = try .init(threaded.io(), &.{"HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n"});
    defer server.deinit();
    try server.start();
    f.e.client = &client;
    const url = try std.fmt.allocPrint(f.arena.allocator(), "http://127.0.0.1:{d}/", .{server.port()});
    try f.e.add(&.{.{ .event = .Stop, .source = .project, .name = url, .action = .{ .http = .{ .url = url, .headers = &.{.{ "X-Keys", "[$MODEL_KEY][$HOOK_KEY]" }} } } }});
    try testing.expect(f.run(.Stop, "{}").ran);
    try testing.expect(std.mem.find(u8, server.seen.items, "[][visible]") != null);
}

test "hooks prompt: an agent without a model of its own" {
    const T = struct {
        right: bool = false,
        fn select(ptr: *anyopaque, rt: *c.Runtime, arena: Allocator, ctx: c.SelectContext, _: *const c.Cancel, cont: c.SelectCont) error{OutOfMemory}!void {
            const x: *@This() = @ptrCast(@alignCast(ptr));
            x.right = std.mem.eql(u8, ctx.main_key, "p/m"); // gone afterwards
            const own = try arena.create(c.SelectCont);
            own.* = cont;
            rt.complete(.{ .ctx = own, .func = answer }, .{});
        }
        fn answer(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const cont: *c.SelectCont = @ptrCast(@alignCast(ctx.?));
            cont.func(cont.ctx, rt, .{ .fail = .{ .err = error.ModelNotFound } });
        }
        fn inference(_: *anyopaque, _: *c.Runtime, _: Allocator, _: c.Selection, _: *const @import("../model/types.zig").Request, _: c.EventSink) error{OutOfMemory}!void {
            unreachable; // no model was selected
        }
    };
    var f: Fixture = undefined;
    try f.init("{\"PreToolUse\":[{\"hooks\":[{\"type\":\"prompt\",\"prompt\":\"ok?\"}]}]}");
    defer f.deinit();
    var x: T = .{};
    f.e.provider = .{ .ptr = &x, .vtable = &.{ .select = T.select, .inference = T.inference } };
    const parent = f.scope;
    f.scope = try @import("../runtime/Scope.zig").create(f.t.rt, .{ .session_id = "S", .cwd = "/", .tools = &.{}, .parent = parent, .agent_id = "a1" });
    parent.release();
    _ = f.run(.PreToolUse, "{\"tool_name\":\"Bash\",\"tool_input\":{}}");
    try testing.expect(x.right);
}

test "hooks engine: agent hooks fail closed on blocking events and respect matcher, if, async, once and enabled" {
    var f: Fixture = undefined;
    try f.init("{}");
    defer f.deinit();
    const a = f.arena.allocator();
    var loaded: config.Loaded = .{};
    try config.read(a, &loaded, json.parseOrNull(a,
        \\{
        \\  "PreToolUse": [
        \\    {"matcher": "Bash", "hooks": [{"type": "agent", "prompt": "check rm", "if": "Bash(rm *)"}]},
        \\    {"matcher": "Write", "async": true, "hooks": [{"type": "agent", "prompt": "async write"}]}
        \\  ],
        \\  "UserPromptSubmit": [{"hooks": [{"type": "agent", "prompt": "check prompt"}]}],
        \\  "PreCompact": [{"matcher": "manual", "hooks": [{"type": "agent", "prompt": "check compact"}]}],
        \\  "TaskCreated": [{"hooks": [{"type": "agent", "prompt": "check create"}]}],
        \\  "TaskCompleted": [{"hooks": [{"type": "agent", "prompt": "check complete"}]}],
        \\  "PermissionRequest": [{"matcher": "Bash", "hooks": [{"type": "agent", "prompt": "check perm"}]}],
        \\  "Stop": [{"hooks": [{"type": "agent", "prompt": "check stop"}]}],
        \\  "SubagentStop": [{"matcher": "Plan", "hooks": [{"type": "agent", "prompt": "check sub stop"}]}],
        \\  "PostToolUse": [{"matcher": "Bash", "hooks": [{"type": "agent", "prompt": "check post"}]}],
        \\  "PostToolUseFailure": [{"matcher": "Bash", "hooks": [{"type": "agent", "prompt": "check post fail"}]}],
        \\  "SessionStart": [{"hooks": [{"type": "agent", "prompt": "check start"}]}],
        \\  "Notification": [{"hooks": [{"type": "agent", "prompt": "check notify"}]}]
        \\}
    ).?, .project);
    try testing.expectEqual(13, loaded.diagnostics.items.len);
    try f.e.add(loaded.hooks.items);

    // Matching PreToolUse refuses with event, matcher, if and reason.
    const bash_rm = "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"rm -rf /tmp/x\"},\"tool_use_id\":\"t1\"}";
    const pre = f.run(.PreToolUse, bash_rm);
    try testing.expectEqual(.deny, pre.decision);
    try testing.expect(pre.unsupported_agent);
    try testing.expect(std.mem.find(u8, pre.reason, "PreToolUse") != null);
    try testing.expect(std.mem.find(u8, pre.reason, "matcher \"Bash\"") != null);
    try testing.expect(std.mem.find(u8, pre.reason, "if \"Bash(rm *)\"") != null);
    try testing.expect(std.mem.find(u8, pre.reason, config.unsupported_agent_reason) != null);

    // Non-matching `if` and non-matching matcher are allowed through.
    try testing.expectEqual(.none, f.run(.PreToolUse, bash_ls).decision);
    try testing.expectEqual(.none, f.run(.PreToolUse, "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"/a\"}}").decision);

    // async: true agent hook does not block (matches QC background semantics).
    try testing.expectEqual(.none, f.run(.PreToolUse, "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"/a\"}}").decision);

    // A project async: true agent hook must not deduplicate away a user sync agent hook with the same prompt.
    var user_loaded: config.Loaded = .{};
    try config.read(a, &user_loaded, json.parseOrNull(a,
        \\{"PreToolUse":[{"matcher":"Write","hooks":[{"type":"agent","prompt":"async write"}]},{"matcher":"   ","hooks":[{"type":"agent","prompt":"ws matcher","if":"Glob(*)"}]}]}
    ).?, .user);
    try f.e.add(user_loaded.hooks.items);
    const write_out = f.run(.PreToolUse, "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"/a\"}}");
    try testing.expectEqual(.deny, write_out.decision);
    try testing.expect(write_out.unsupported_agent);
    // Whitespace-only matcher normalizes to "*".
    const glob_out = f.run(.PreToolUse, "{\"tool_name\":\"Glob\",\"tool_input\":{\"pattern\":\"*.zig\"}}");
    try testing.expectEqual(.deny, glob_out.decision);
    try testing.expect(std.mem.find(u8, glob_out.reason, "matcher \"*\"") != null);

    // Other blocking events refuse; non-matching matcher passes.
    const ups = f.run(.UserPromptSubmit, "{\"prompt\":\"hi\"}");
    try testing.expectEqual(.deny, ups.decision);
    try testing.expect(ups.unsupported_agent);
    try testing.expect(std.mem.find(u8, ups.reason, "UserPromptSubmit") != null);
    try testing.expect(std.mem.find(u8, ups.reason, "matcher \"*\"") != null);

    try testing.expectEqual(.deny, f.run(.PreCompact, "{\"trigger\":\"manual\"}").decision);
    try testing.expectEqual(.none, f.run(.PreCompact, "{\"trigger\":\"auto\"}").decision);
    try testing.expectEqual(.deny, f.run(.TaskCreated, "{\"task_id\":\"1\"}").decision);
    try testing.expectEqual(.deny, f.run(.TaskCompleted, "{\"task_id\":\"1\"}").decision);
    try testing.expectEqual(.deny, f.run(.PermissionRequest, bash_ls).decision);
    const stop = f.run(.Stop, "{}");
    try testing.expectEqual(.deny, stop.decision);
    try testing.expect(stop.unsupported_agent);
    try testing.expectEqual(.deny, f.run(.SubagentStop, "{\"agent_type\":\"Plan\"}").decision);
    try testing.expectEqual(.none, f.run(.SubagentStop, "{\"agent_type\":\"Explore\"}").decision);
    try testing.expectEqual(.deny, f.run(.PostToolUse, bash_ls).decision);
    try testing.expectEqual(.deny, f.run(.PostToolUseFailure, bash_ls).decision);

    // Non-blocking events do not refuse.
    try testing.expectEqual(.none, f.run(.SessionStart, "{\"source\":\"startup\"}").decision);
    try testing.expectEqual(.none, f.run(.Notification, "{\"notification_type\":\"idle_prompt\"}").decision);

    // Scoped `once: true` agent hook stays active on repeated calls and warns with event + owner.
    f.said.clearRetainingCapacity();
    try f.e.registerScoped("skill:guard", json.parseOrNull(a,
        \\{"PreToolUse":[{"matcher":"Read","hooks":[{"type":"agent","prompt":"check read","once":true}]}],"Stop":3}
    ).?, .skill);
    try testing.expect(std.mem.find(u8, f.said.items, "PreToolUse") != null);
    try testing.expect(std.mem.find(u8, f.said.items, "skill:guard") != null);
    try testing.expect(std.mem.find(u8, f.said.items, "Stop") != null);
    for (0..2) |_| {
        const read_out = f.run(.PreToolUse, "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"/a\"}}");
        try testing.expectEqual(.deny, read_out.decision);
    }

    // When hooks are disabled, nothing is refused.
    f.e.enabled = false;
    try testing.expect(!f.run(.PreToolUse, bash_rm).ran);
    try testing.expect(!f.run(.UserPromptSubmit, "{\"prompt\":\"hi\"}").ran);
    try testing.expect(!f.run(.Stop, "{}").ran);
}

test "hooks engine: FileChanged matches basename, delivers file_path and event, and writes QODER_ENV_FILE" {
    var f: Fixture = undefined;
    try f.init("{}");
    defer f.deinit();
    const a = f.arena.allocator();
    const io = f.t.rt.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const marker = try std.fs.path.join(a, &.{ root, "seen.txt" });

    var se: SessionEnv = .{ .gpa = testing.allocator, .root = try std.fs.path.join(a, &.{ root, "env" }), .session_id = "S" };
    defer se.deinit();
    try se.setFor(.SessionStart, 0, "export FROM_START=1");
    f.e.session_env = &se;

    var loaded: config.Loaded = .{};
    const cfg = try std.fmt.allocPrint(a,
        \\{{"FileChanged":[{{"matcher":"target\\.txt|\\.env","hooks":[{{"type":"command","command":"cat > '{s}'; printf 'export FROM_FC=2\\n' >> \"$QODER_ENV_FILE\""}}]}}]}}
    , .{marker});
    try config.read(a, &loaded, json.parseOrNull(a, cfg).?, .project);
    try f.e.add(loaded.hooks.items);

    // Non-matching basename does not fire.
    f.e.fireFileChanged(f.scope, "/tmp/other.txt", "change");
    while (f.t.rt.busy()) f.t.rt.pumpOnce();
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "seen.txt", .{}));

    // Matching basename fires asynchronously, receives file_path + event, and appends to SessionEnv after SessionStart.
    f.e.fireFileChanged(f.scope, "/tmp/sub/target.txt", "add");
    while (f.t.rt.busy()) f.t.rt.pumpOnce();
    const payload = try tmp.dir.readFileAlloc(io, "seen.txt", a, .limited(4096));
    const parsed = try json.parse(a, payload);
    try testing.expectEqualStrings("FileChanged", json.str(parsed, "hook_event_name"));
    try testing.expectEqualStrings("/tmp/sub/target.txt", json.str(parsed, "file_path"));
    try testing.expectEqualStrings("add", json.str(parsed, "event"));
    const script = se.script("S").?;
    try testing.expect(std.mem.find(u8, script, "FROM_START=1").? < std.mem.find(u8, script, "FROM_FC=2").?);

    // Per-call env file is cleaned up after reading so overlapping fires do not collide or accumulate.
    const env_dir_path = try std.fs.path.join(a, &.{ root, "env", "S" });
    var env_dir = try std.Io.Dir.cwd().openDir(io, env_dir_path, .{ .iterate = true });
    defer env_dir.close(io);
    var it = env_dir.iterate();
    while (try it.next(io)) |entry| {
        try testing.expect(!std.mem.startsWith(u8, entry.name, "filechanged-hook-"));
    }

    // Async FileChanged hook preserves matched basename in reminder identity (`FileChanged:<basename>`).
    var async_loaded: config.Loaded = .{};
    try config.read(a, &async_loaded, json.parseOrNull(a,
        \\{"FileChanged":[{"matcher":"async\\.txt","async":true,"hooks":[{"type":"command","command":"printf '{\"hookSpecificOutput\":{\"hookEventName\":\"FileChanged\",\"additionalContext\":\"reloaded\"}}'"}]}]}
    ).?, .project);
    try f.e.add(async_loaded.hooks.items);
    f.e.fireFileChanged(f.scope, "/tmp/sub/async.txt", "change");
    while (f.t.rt.busy()) f.t.rt.pumpOnce();
    const drained = try f.e.drainAsync(a);
    try testing.expectEqual(@as(usize, 1), drained.len);
    try testing.expect(std.mem.find(u8, drained[0], "FileChanged:async.txt hook additional context: reloaded") != null);
}
