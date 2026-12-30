//! One user submission: model requests and tool batches until the model is
//! done. Every state starts asynchronous work and returns; a continuation
//! moves on. Any number of Turns can run on one runtime, one per scope.
//!
//!   prepare -> select -> before_request -> model -> finish
//!      ^                                     |
//!      +------ tools / output limit / cut stream

const Turn = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const util = @import("../base/util.zig");
const c = @import("contracts.zig");
const recovery = @import("recovery.zig");
const types = @import("../model/types.zig");
const history = @import("../model/history.zig");
const tokens = @import("../model/tokens.zig");
const Allocator = std.mem.Allocator;
const Runtime = c.Runtime;
const Block = types.Block;

pub const Options = struct {
    /// At least one message.
    user: []const c.PendingInput,
    /// Must stay valid until `on_done` ran.
    system: []const Block = &.{},
    on_done: c.TurnDone,
    include_partial: bool = false,
    /// The user chose the output limit, so it is never raised.
    fixed_output_limit: bool = false,
    drain_input: ?c.DrainInput = null,
    project_messages: ?c.ProjectMessages = null,
    before_request: []const c.BeforeRequest = &.{},
    on_overflow: ?c.OnOverflow = null,
    /// Of a skill that the user started. Copied.
    overlay: ?c.QueryOverlay = null,
    /// Tell hooks how the Turn ends.
    end_hooks: bool = true,
    /// Model selection/request purpose override (defaults to `.main` or `.subagent`).
    purpose: ?types.Purpose = null,
    /// Of an agent, for its hooks; "" for none.
    transcript_path: []const u8 = "",
    /// Honour `QODER_DISABLE_MALFORMED_TOOL_USE_RETRY`.
    disable_malformed_tool_use_retry: bool = false,
    /// Safety ceiling for goal-loop continuations (e.g. unlimited goal with `--max-turns 0`).
    max_goal_continuations: u32 = default_max_goal_continuations,
    /// Called when the safety ceiling halts a runaway goal loop.
    on_goal_cap: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque) void } = null,
    /// Emit `hook_event` / `display_reason` on Stop continuation and result frames.
    include_hook_events: bool = false,
};

pub const malformed_retry_disable_env = "QODER_DISABLE_MALFORMED_TOOL_USE_RETRY";

/// Matches QC `isMalformedToolUseRetryDisabled` (`parseBoolean`: only "true" or
/// "1", trimmed and ASCII case-insensitive, disables the retry).
pub fn malformedRetryDisabled(env: *const std.process.Environ.Map) bool {
    const raw = env.get(malformed_retry_disable_env) orelse return false;
    const v = util.trimSpace(raw);
    return std.ascii.eqlIgnoreCase(v, "true") or std.mem.eql(u8, v, "1");
}

pub const StartError = error{ OutOfMemory, Busy };

const max_restarts = 3;
const max_stream_recoveries = 2;
/// QC lets Stop hooks go on for ever.
const max_stop_continuations = 50;
/// Safety cap for unlimited goal continuations when `--max-turns 0` is set.
pub const default_max_goal_continuations: u32 = 1000;
const max_raised_output_tokens = 128_000;
const synthetic_model = "<synthetic>";

const refusal_text = "Sorry, I'm unable to answer this question for now. Let's change the topic!";
const output_limit_text = "The model reached its output token limit and the response is incomplete. Please try again or break the task into smaller parts.";
const malformed_retry_text = "Your tool call was malformed and could not be parsed. Please retry.";
const malformed_text = "The model's tool call could not be parsed.";
const malformed_exhausted_text = "The model's tool call could not be parsed (retry also failed).";
const malformed_code = "MALFORMED_TOOL_USE";
const malformed_exhausted_code = "MALFORMED_TOOL_USE_EXHAUSTED";
const request_error_code: u32 = 500;
const continuing_text = "Model response interrupted. Continuing with the preserved output.";
const stopped_text = "Model response interrupted. Completed output is preserved; automatic continuation stopped.";
const not_dispatched_text = "Error: Tool was not executed because the model response was interrupted before this call was dispatched. Reissue the call if it is still needed.";
const incomplete_arguments_text = "Error: Tool was not executed because the model response was interrupted before its arguments were fully received. Reissue the call with complete arguments.";
const oom: types.ModelError = .{ .kind = .unknown, .message = "Out of memory." };

rt: *Runtime,
svc: *const c.Services,
scope: *c.Scope,
log: c.SessionLog,
opts: Options,
/// Lives as long as the Turn.
arena: std.heap.ArenaAllocator,
/// One request and its tools. Reset by `prepare`.
step: std.heap.ArenaAllocator,
/// Carries the next transition through the completion queue.
node: Runtime.Node = undefined,
finished: bool = false,

num_turns: u32 = 0,
restarts: u32 = 0,
recoveries: u32 = 0,
/// Tool results were just added, so waiting input may join.
after_tools: bool = false,
/// The current request is the one retry after a malformed tool call stop.
malformed_tool_use_retried: bool = false,
/// Belongs to the model that was cut off; another one may not accept it.
raised_output_limit: ?struct { limit: u32, model_key: []const u8 } = null,
text: std.ArrayList(u8) = .empty,
last_stop: ?types.StopReason = null,
usage: types.UsageByModel = .{},
last_request_id: []const u8 = "",
last_model_key: []const u8 = "",
context_usage_ratio: ?f64 = null,
denials: std.ArrayList(json.Value) = .empty,
/// Set by tool results, and gone with the Turn.
overlay: ?c.QueryOverlay = null,
/// How often Stop hooks made the model go on (for `stop_hook_active`).
continuations: u32 = 0,
/// Consecutive continuations driven by user Stop hooks (capped at 50).
user_stop_continuations: u32 = 0,
/// Continuations driven by the built-in goal loop.
goal_continuations: u32 = 0,
/// The text of the latest answer, for hooks.
last_answer: std.ArrayList(u8) = .empty,
/// Entry tip captured when building the current request (watermark for recovery).
request_tip: ?c.Uuid = null,
/// Pending uncommitted request recovery action (committed only on success).
pending_recovery: ?recovery.Action = null,
/// Per-step retry guard for each recovery mechanism.
recovery_attempted: recovery.Attempted = .{},
/// User-facing warning note emitted to stderr at turn end (e.g. omitted images).
note: ?[]const u8 = null,
started_ms: i64,
request_ms: i64 = 0,
api_ms: u64 = 0,

// Valid during one step.
selection: c.Selection = undefined,
request: types.Request = undefined,
next_hook: usize = 0,
message_uuid: c.Uuid = undefined,
start_usage: types.Usage = .{},
start_id: []const u8 = "",
start_model: []const u8 = "",
/// Blocks already sent while streaming.
streamed: std.ArrayList(Block) = .empty,
response: types.Response = undefined,
batch: c.Batch = undefined,
failure: types.ModelError = undefined,
fail_stop: ?types.StopReason = null,
fail_numeric_code: ?u32 = null,

/// Main thread. `on_done` runs later, never from inside this call. `svc` must
/// outlive the Turn.
pub fn start(rt: *Runtime, svc: *const c.Services, scope: *c.Scope, log: c.SessionLog, opts: Options) StartError!void {
    if (scope.busy) return error.Busy;
    const t = try rt.gpa.create(Turn);
    errdefer rt.gpa.destroy(t);
    t.* = .{
        .rt = rt,
        .svc = svc,
        .scope = scope,
        .log = log,
        .opts = opts,
        .arena = .init(rt.gpa),
        .step = .init(rt.gpa),
        .started_ms = util.monoMs(rt.io),
    };
    errdefer t.arena.deinit();
    if (opts.overlay) |o| t.overlay = try o.clone(t.arena.allocator());
    for (opts.user) |u| try t.append(u.message, .{ .synthetic = u.synthetic });
    const compaction = &scope.compaction;
    compaction.failures = 0;
    compaction.reactive_used = false;
    compaction.truncations = 0;
    compaction.dropped_rounds = 0;
    compaction.rapid_refills = 0;
    compaction.turns_since = null;
    scope.retain();
    scope.busy = true;
    t.goto(prepare);
}

const Transition = fn (*Turn) error{OutOfMemory}!void;

/// Runs `f` from the event loop, so that nothing on the stack still uses the
/// step arena.
fn goto(t: *Turn, comptime f: Transition) void {
    t.node = .{ .cont = t.cont(f) };
    t.rt.post(&t.node);
}

fn cont(t: *Turn, comptime f: Transition) Runtime.Cont {
    return .{ .ctx = t, .func = struct {
        fn run(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
            const turn: *Turn = @ptrCast(@alignCast(ctx.?));
            f(turn) catch turn.fail(oom);
        }
    }.run };
}

fn canceled(t: *const Turn) bool {
    return t.scope.cancel.requested();
}

fn append(t: *Turn, message: types.Message, meta: c.Entry.Meta) error{OutOfMemory}!void {
    const v = t.log.vtable;
    try v.append(t.log.ptr, .{
        .uuid = ids.newUuid(t.rt.io),
        .parent = v.tip(t.log.ptr),
        .timestamp_ms = nowMs(t),
        .message = message,
        .meta = meta,
    });
}

fn nowMs(t: *Turn) i64 {
    return @divTrunc(util.nowNs(t.rt.io), std.time.ns_per_ms);
}

fn emit(t: *Turn, f: c.Frame) void {
    t.svc.output.emit(t.svc.output.ptr, t.scope, f);
}

/// Says something in the model's place.
fn emitSynthetic(t: *Turn, text: []const u8) error{OutOfMemory}!void {
    t.emit(.{ .synthetic = text });
    try t.usage.add(t.arena.allocator(), synthetic_model, .{});
}

// ---- prepare, select, before_request ----------------------------------------

fn prepare(t: *Turn) error{OutOfMemory}!void {
    if (t.canceled()) return t.finish(.{ .outcome = .aborted, .aborted_while = .streaming });
    const limit = t.scope.max_turns;
    if (limit > 0 and t.num_turns >= limit) return t.fireStop(struct {
        /// Hooks are only told: there is no turn left to go on with.
        fn after(x: *Turn, _: *const c.HookOutcome) error{OutOfMemory}!void {
            x.finish(.{ .outcome = .max_turns, .max_turns = x.scope.max_turns, .stop_reason = x.last_stop });
        }
    }.after);
    t.scope.selection = null; // it lives in the step
    _ = t.step.reset(.retain_capacity);
    if (t.opts.drain_input) |d| {
        for (try d.func(d.ptr, t.scope, t.step.allocator(), t.after_tools)) |i| try t.append(i.message, .{ .synthetic = i.synthetic });
    }
    t.after_tools = false;
    // The conversation must be durable before the model acts on it.
    t.log.vtable.barrier(t.log.ptr, t.cont(select));
}

fn select(t: *Turn) error{OutOfMemory}!void {
    if (t.canceled()) return t.finish(.{ .outcome = .aborted, .aborted_while = .streaming });
    const p = t.svc.provider;
    const purpose = t.opts.purpose orelse if (t.scope.agent_id == null) types.Purpose.main else types.Purpose.subagent;
    try p.vtable.select(p.ptr, t.rt, t.step.allocator(), .{
        .purpose = purpose,
        .session_id = t.scope.session_id,
        .agent_id = t.scope.agent_id,
        .turn_index = t.num_turns,
        .requested_key = (if (t.overlay) |o| o.model_key else null) orelse
            if (t.scope.agent_id != null and t.scope.model_key.len > 0) t.scope.model_key else null,
        .effort = (if (t.overlay) |o| o.effort else null) orelse t.scope.effort,
        .temperature = t.scope.temperature,
        .main_key = t.scope.modelKey(),
        .parent = if (purpose == .hook_prompt) null else t.scope.inherited,
    }, &t.scope.cancel, .{ .ctx = t, .func = onSelect });
}

fn onSelect(ctx: *anyopaque, _: *Runtime, r: c.SelectResult) void {
    const t: *Turn = @ptrCast(@alignCast(ctx));
    switch (r) {
        .ok => |s| {
            t.selection = s;
            t.scope.selection = &t.selection;
            t.last_model_key = t.arena.allocator().dupe(u8, s.model.key) catch t.last_model_key;
            t.buildRequest() catch t.fail(oom);
        },
        .fail => |f| t.selectFailed(f) catch t.fail(oom),
    }
}

fn selectFailed(t: *Turn, f: c.SelectFailure) error{OutOfMemory}!void {
    const a = t.step.allocator();
    const kind: types.ErrorKind, const fallback: []const u8 = switch (f.err) {
        error.Canceled => return t.finish(.{ .outcome = .aborted, .aborted_while = .streaming }),
        // Another prompt can still work.
        error.ModelNotFound => if (t.overlay != null and t.overlay.?.model_key != null)
            .{ .invalid_request, try std.fmt.allocPrint(a, "Skill model \"{s}\" is not available in the current model list. Load the model through the model list before activating the Skill.", .{t.overlay.?.model_key.?}) }
        else
            .{ .model_not_found, try std.fmt.allocPrint(a, "Model \"{s}\" is not available.", .{t.scope.modelKey()}) },
        error.NoModelConfigured => .{ .model_not_found, "No model is configured." },
        error.PolicyFailed => .{ .unknown, "Model policy request failed." },
        error.OutOfMemory => .{ .unknown, oom.message },
    };
    t.fail(.{
        .kind = kind,
        .message = if (f.detail.len > 0) try a.dupe(u8, f.detail) else fallback,
        .code = if (f.code) |s| try a.dupe(u8, s) else null,
    });
}

fn buildRequest(t: *Turn) error{OutOfMemory}!void {
    const a = t.step.allocator();
    const request_id = ids.newUuid(t.rt.io);
    t.request_tip = t.log.vtable.tip(t.log.ptr);
    const active_recovery = recovery.merge(t.scope.recovery, t.pending_recovery);
    const tools = try t.scope.tools.specsWithExtra(t.svc.registry, t.scope.extra_tools, a);
    const normalized = try history.normalizeWithTools(a, try t.log.messagesFor(a, null, active_recovery), t.selection.provider.id, tools);
    const messages = if (t.opts.project_messages) |p| try p.func(p.ptr, a, normalized) else normalized;
    t.request = .{
        .purpose = t.opts.purpose orelse if (t.scope.agent_id == null) .main else .subagent,
        .session_id = t.scope.session_id,
        .request_id = try a.dupe(u8, &request_id),
        .system = t.opts.system,
        .messages = messages,
        .tools = tools,
        .max_output_tokens = if (t.raised_output_limit) |x| (if (std.mem.eql(u8, x.model_key, t.selection.model.key)) x.limit else null) else null,
        .cancel = &t.scope.cancel,
        .selection = &t.selection,
        .arena = a,
        .recovering = t.pending_recovery != null,
    };
    t.next_hook = 0;
    t.runHooks();
}

fn runHooks(t: *Turn) void {
    if (t.next_hook == t.opts.before_request.len) return t.goto(send);
    const h = t.opts.before_request[t.next_hook];
    t.next_hook += 1;
    h.func(h.ptr, t.scope, &t.request, .{ .ctx = t, .func = onHook });
}

fn onHook(ctx: *anyopaque, _: *Runtime, o: c.BeforeRequestOutcome) void {
    const t: *Turn = @ptrCast(@alignCast(ctx));
    switch (o) {
        .proceed => t.runHooks(),
        .restart => t.restart(),
        .fail => |e| t.fail(e),
    }
}

/// The history changed. Bounded, so that a hook cannot loop forever.
fn restart(t: *Turn) void {
    t.restarts += 1;
    if (t.restarts > max_restarts) return t.fail(.{ .kind = .unknown, .message = "The request was restarted too many times." });
    t.goto(prepare);
}

// ---- model ------------------------------------------------------------------

fn send(t: *Turn) error{OutOfMemory}!void {
    if (t.canceled()) return t.finish(.{ .outcome = .aborted, .aborted_while = .streaming });
    t.num_turns += 1;
    t.streamed = .empty;
    t.message_uuid = ids.newUuid(t.rt.io);
    t.request_ms = util.monoMs(t.rt.io);
    const p = t.svc.provider;
    try p.vtable.inference(p.ptr, t.rt, t.step.allocator(), t.selection, &t.request, .{ .ctx = t, .func = onEvent });
}

fn onEvent(ctx: *anyopaque, _: *Runtime, e: types.Event) void {
    const t: *Turn = @ptrCast(@alignCast(ctx));
    t.handleEvent(e) catch switch (e) {
        // Without the final event there is nothing more to wait for.
        .message_complete, .failed => t.fail(oom),
        else => {},
    };
}

fn handleEvent(t: *Turn, e: types.Event) error{OutOfMemory}!void {
    if (t.opts.include_partial) try t.stream(e);
    switch (e) {
        .message_complete => |r| {
            t.api_ms += @intCast(util.monoMs(t.rt.io) - t.request_ms);
            t.restarts = 0;
            t.response = r;
            t.goto(answered);
        },
        .failed => |f| {
            t.api_ms += @intCast(util.monoMs(t.rt.io) - t.request_ms);
            t.failure = f;
            t.goto(interrupted);
        },
        else => {},
    }
}

/// Forwards one event of a partial message.
fn stream(t: *Turn, e: types.Event) error{OutOfMemory}!void {
    switch (e) {
        .message_start => |m| {
            t.start_usage = m.usage;
            t.start_id = m.id;
            t.start_model = m.model;
            t.streamed = .empty;
        },
        // Blocks of an agent appear with its whole message only.
        .block_complete => |b| if (t.scope.agent_id == null) {
            const r: types.Response = .{
                .id = t.start_id,
                .model = t.start_model,
                .blocks = &.{b.block},
                .stop_reason = null,
                .usage = t.start_usage,
                .request_id = t.request.request_id,
            };
            t.emit(.{ .assistant = .{ .message = &r, .block_index = 0, .uuid = ids.derive(t.message_uuid, b.index), .final = false, .partial = true } });
            try t.streamed.append(t.step.allocator(), b.block);
        },
        .failed => return,
        else => {},
    }
    t.emit(.{ .stream_event = .{ .event = e, .request_id = t.request.request_id } });
}

/// Emits the blocks of `r` that were not streamed, and accounts for it.
fn deliver(t: *Turn, r: *const types.Response, aborted: bool) error{OutOfMemory}!void {
    const skip = t.streamed.items.len;
    t.last_answer.clearRetainingCapacity();
    for (r.blocks, 0..) |b, i| {
        if (b == .text) try t.text.appendSlice(t.arena.allocator(), b.text.text);
        if (b == .text) try t.last_answer.appendSlice(t.arena.allocator(), b.text.text);
        if (i < skip) continue;
        const index: u32 = @intCast(i);
        t.emit(.{ .assistant = .{
            .message = r,
            .block_index = index,
            .uuid = if (r.blocks.len > 1) ids.derive(t.message_uuid, index) else t.message_uuid,
            .final = i + 1 == r.blocks.len,
            .aborted = aborted,
        } });
    }
    const a = t.arena.allocator();
    try t.usage.add(a, r.model, r.usage);
    try t.scope.usage.add(t.scope.arena.allocator(), r.model, r.usage);
    if (r.request_id.len > 0) t.last_request_id = try a.dupe(u8, r.request_id);
    if (r.context_usage_ratio) |x| t.context_usage_ratio = x;
    t.last_stop = r.stop_reason;
    if (r.blocks.len > 0) try t.append(.{ .role = .assistant, .blocks = r.blocks, .provider = t.selection.provider.id }, .{
        .request_id = r.request_id,
        .usage = r.usage,
        .model = r.model,
        .stop_reason = r.stop_reason,
        .message_id = r.id,
    });
    // What the next request adds is estimated on top of these.
    if (!aborted and r.usage.input > 0) {
        t.scope.compaction.last_tokens = r.usage.input + r.usage.output;
        t.scope.compaction.last_estimate = tokens.request(&t.request) + tokens.blocks(r.blocks);
    }
}

/// A complete response arrived.
fn answered(t: *Turn) error{OutOfMemory}!void {
    const r = &t.response;
    t.recoveries = 0;
    try t.commitRecovery();
    t.recovery_attempted = .{};
    const has_tool_use = for (r.blocks) |b| {
        if (b == .tool_use) break true;
    } else false;
    const malformed = r.stop_reason == .tool_use and !has_tool_use;
    const was_malformed_retry = t.malformed_tool_use_retried;
    if (!malformed) t.malformed_tool_use_retried = false;
    try t.deliver(r, false);
    if (r.stop_reason == .refusal) {
        try t.emitSynthetic(refusal_text);
        return t.finish(.{ .outcome = .refusal, .stop_reason = .refusal, .err = .{ .kind = .unknown, .message = refusal_text } });
    }
    if (malformed) return t.malformedToolUse(was_malformed_retry);
    if (has_tool_use) return t.log.vtable.barrier(t.log.ptr, t.cont(runTools));
    if (r.stop_reason == .max_tokens) return t.raiseOutputLimit();
    t.fireStop(afterStop);
}

fn malformedToolUse(t: *Turn, was_retry: bool) error{OutOfMemory}!void {
    const limit = t.scope.max_turns;
    const max_turns_blocked = limit > 0 and t.num_turns >= limit;
    const no_tools = t.request.tools.len == 0;
    if (!was_retry and !t.opts.disable_malformed_tool_use_retry and !max_turns_blocked and !no_tools) {
        t.malformed_tool_use_retried = true;
        t.text.clearRetainingCapacity();
        try t.addSyntheticUser(malformed_retry_text, true);
        t.goto(prepare);
        return;
    }
    const msg = if (was_retry) malformed_exhausted_text else malformed_text;
    const code = if (was_retry) malformed_exhausted_code else malformed_code;
    t.failWith(.{ .kind = .invalid_request, .message = msg, .code = code }, .tool_use, request_error_code);
}

const AfterHook = fn (*Turn, *const c.HookOutcome) error{OutOfMemory}!void;

/// Tells hooks that the agent is about to stop. Child agents have an event of
/// their own.
fn fireStop(t: *Turn, comptime next: AfterHook) void {
    if (!t.opts.end_hooks) return next(t, &.{}) catch t.fail(oom);
    const a = t.step.allocator();
    const active = t.continuations > 0;
    const child = t.scope.agent_id != null;
    const answer = t.last_answer.items;
    const input = (if (child) json.object(a, .{
        .stop_hook_active = active,
        .agent_transcript_path = @as(?[]const u8, if (t.opts.transcript_path.len > 0) t.opts.transcript_path else null),
        .last_assistant_message = @as(?[]const u8, if (answer.len > 0) answer else null),
    }) else json.object(a, .{ .stop_hook_active = active, .last_assistant_message = answer })) catch return t.fail(oom);
    const h = t.svc.hooks;
    h.fire(h.ptr, t.scope, if (child) .SubagentStop else .Stop, input, .{ .ctx = t, .func = struct {
        fn on(ctx: ?*anyopaque, _: *Runtime, o: *const c.HookOutcome) void {
            const x: *Turn = @ptrCast(@alignCast(ctx.?));
            next(x, o) catch x.fail(oom);
        }
    }.on });
}

fn afterStop(t: *Turn, o: *const c.HookOutcome) error{OutOfMemory}!void {
    const reason = t.last_stop;
    const is_main = t.scope.agent_id == null;
    const emit_hook_meta = is_main and t.opts.include_hook_events;
    if (o.stop) {
        const dr: ?[]const u8 = if (emit_hook_meta and o.display_reason.len > 0)
            try t.arena.allocator().dupe(u8, o.display_reason)
        else
            null;
        return t.finish(.{
            .outcome = .end_turn,
            .stop_reason = reason,
            .terminal = "hook_stopped",
            .hook_event = if (emit_hook_meta) "Stop" else null,
            .display_reason = dr,
        });
    }
    const should_continue = o.stop_continue or o.decision == .deny;
    if (!should_continue or t.canceled()) return t.finish(.{ .outcome = .end_turn, .stop_reason = reason });
    if (o.goal_continuation) {
        if (t.goal_continuations >= t.opts.max_goal_continuations) {
            if (t.opts.on_goal_cap) |cb| cb.func(cb.ptr);
            return t.finish(.{ .outcome = .end_turn, .stop_reason = reason, .note = "Goal continuation reached the safety limit; the session ended." });
        }
        t.goal_continuations += 1;
    } else {
        if (t.user_stop_continuations >= max_stop_continuations) return t.finish(.{ .outcome = .end_turn, .stop_reason = reason, .note = "Stop hooks asked for more too often; the session went on without them." });
        t.user_stop_continuations += 1;
    }
    t.continuations += 1;
    const inject = if (o.stop_inject.len > 0)
        o.stop_inject
    else if (o.model_injection.len > 0)
        o.model_injection
    else if (o.reason.len > 0)
        o.reason
    else
        "A Stop hook asked to continue.";
    const hook_event: ?[]const u8 = if (emit_hook_meta) "Stop" else null;
    const display_reason: ?[]const u8 = if (emit_hook_meta and o.decision == .deny and o.display_reason.len > 0) o.display_reason else null;
    try t.addSyntheticUserMeta(inject, true, hook_event, display_reason);
    t.goto(prepare);
}

/// The answer was cut off: ask for the rest once, with a higher limit.
fn raiseOutputLimit(t: *Turn) error{OutOfMemory}!void {
    const limit = t.request.max_output_tokens orelse t.selection.params.max_output_tokens;
    if (t.opts.fixed_output_limit or t.raised_output_limit != null or limit >= max_raised_output_tokens) {
        try t.emitSynthetic(output_limit_text);
        return t.finish(.{ .outcome = .err, .stop_reason = .max_tokens, .err = .{ .kind = .unknown, .message = output_limit_text, .code = "max_output_tokens" } });
    }
    t.raised_output_limit = .{
        .limit = @min(limit * 2, max_raised_output_tokens),
        .model_key = try t.arena.allocator().dupe(u8, t.selection.model.key),
    };
    try t.addSyntheticUser(try outputLimitPrompt(t.step.allocator(), &t.response), true);
    t.goto(prepare);
}

fn outputLimitPrompt(a: Allocator, r: *const types.Response) error{OutOfMemory}![]const u8 {
    var thought = false;
    var spoke = r.abandoned_tools.len > 0;
    for (r.blocks) |b| switch (b) {
        .thinking, .redacted_thinking => thought = true,
        .text => |x| if (std.mem.trim(u8, x.text, " \t\r\n").len > 0) {
            spoke = true;
        },
        else => spoke = true,
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, if (thought and !spoke)
        \\Output token limit hit before any answer or complete tool call.
        \\Restart from the visible conversation and verified tool results.
        \\Keep reasoning brief and produce an answer or a complete tool call promptly.
        \\Do not attempt to resume the discarded thinking block.
    else
        \\Output token limit hit. Resume directly — no apology or recap.
        \\Continue from the last verifiable point in the visible conversation and tool results.
        \\Break the remaining work into smaller pieces and continue until the original task is complete. Do not stop after completing only one piece.
    );
    if (r.abandoned_tools.len > 0) {
        try out.appendSlice(a, "\n\nThe following tool calls were cut off by the output limit and were not executed:\n");
        for (r.abandoned_tools) |x| {
            if (x.id.len > 0 and x.name.len > 0) try out.print(a, "- {s} ({s})\n", .{ x.id, x.name }) else try out.print(a, "- {s}{s}\n", .{ x.name, x.id });
        }
        try out.appendSlice(a, "Reissue them in smaller pieces if still needed. Do not repeat tool calls that already completed.");
    }
    return out.items;
}

fn addSyntheticUser(t: *Turn, text: []const u8, visible: bool) error{OutOfMemory}!void {
    return t.addSyntheticUserMeta(text, visible, null, null);
}

fn addSyntheticUserMeta(t: *Turn, text: []const u8, visible: bool, hook_event: ?[]const u8, display_reason: ?[]const u8) error{OutOfMemory}!void {
    const block: Block = .{ .text = .{ .text = text } };
    if (visible) t.emit(.{ .user = .{
        .block = block,
        .uuid = ids.newUuid(t.rt.io),
        .timestamp_ms = nowMs(t),
        .synthetic = true,
        .hook_event = hook_event,
        .display_reason = display_reason,
    } });
    try t.append(.{ .role = .user, .blocks = &.{block} }, .{ .synthetic = true });
}

// ---- failed and cut requests ------------------------------------------------

/// Not part of what is kept of a cut response.
fn leftOut(b: Block) bool {
    return b == .tool_use or (b == .text and b.text.text.len == 0);
}

/// The request ended without a complete response.
fn interrupted(t: *Turn) error{OutOfMemory}!void {
    const e = t.failure;
    const stopping = t.canceled();
    const partial = e.partial orelse {
        if (stopping) return t.finish(.{ .outcome = .aborted, .aborted_while = .streaming });
        // Do not persist an unsuccessful recovery attempt.
        t.pending_recovery = null;
        if (try t.tryRecover(e)) return;
        if (e.kind == .prompt_too_long) if (t.opts.on_overflow) |o| {
            return o.func(o.ptr, t.scope, e, .{ .ctx = t, .func = onOverflow });
        };
        return t.fail(e);
    };
    // The provider accepted the request and began streaming output.
    try t.commitRecovery();
    // Tool calls of a cut response never run; `recover` accounts for them.
    t.malformed_tool_use_retried = false;
    var shown = partial;
    var blocks: std.ArrayList(Block) = .empty;
    for (partial.blocks) |b| if (!leftOut(b)) try blocks.append(t.step.allocator(), b);
    shown.blocks = blocks.items;
    // `deliver` skips as many blocks as were streamed, so count only those that
    // are still there.
    var kept: usize = 0;
    for (t.streamed.items) |b| kept += @intFromBool(!leftOut(b));
    // The others moved the rest to indexes whose uuids are taken.
    if (kept < t.streamed.items.len) t.message_uuid = ids.newUuid(t.rt.io);
    t.streamed.shrinkRetainingCapacity(@min(kept, shown.blocks.len));
    try t.deliver(&shown, stopping);
    if (stopping) {
        try t.emitSynthetic(stopped_text);
        return t.finish(.{ .outcome = .aborted });
    }
    const transient = e.kind == .server or e.kind == .rate_limited;
    const lost_connection = e.kind == .network and e.interruption != .other;
    if (!(transient or lost_connection) or t.recoveries >= max_stream_recoveries) return t.fail(e);

    try t.emitSynthetic(continuing_text);
    const limit = t.scope.max_turns;
    if (!transient or (limit > 0 and t.num_turns >= limit)) return t.recover();
    var jitter: [4]u8 = undefined;
    t.rt.io.random(&jitter);
    const attempt = t.recoveries + 1;
    const base: u64 = @as(u64, 500) << @intCast(attempt - 1);
    const delay = base + base * std.mem.readInt(u32, &jitter, .little) / (4 << 32);
    t.emit(.{ .api_retry = .{
        .attempt = attempt,
        .max_retries = max_stream_recoveries,
        .delay_ms = delay,
        .status = e.status,
        .rate_limited = e.kind == .rate_limited,
    } });
    // A job rather than a timer: it notices cancellation.
    try t.rt.spawn(t.cont(recover), waitJob, .{ .io = t.rt.io, .cancel = &t.scope.cancel, .ms = delay });
}

const Wait = struct { io: std.Io, cancel: *const c.Cancel, ms: u64 };
fn waitJob(_: Allocator, w: Wait) Runtime.Result {
    w.cancel.sleep(w.io, w.ms) catch return .{ .ok = false };
    return .{};
}

fn onOverflow(ctx: *anyopaque, _: *Runtime, o: c.BeforeRequestOutcome) void {
    const t: *Turn = @ptrCast(@alignCast(ctx));
    if (t.canceled()) return t.finish(.{ .outcome = .aborted, .aborted_while = .streaming });
    switch (o) {
        // The handler gives up by itself after a few attempts.
        .proceed, .restart => {
            t.num_turns -= 1; // the refused request does not count
            t.goto(prepare);
        },
        .fail => |e| t.fail(e),
    }
}

/// Attempts request-level recovery (e.g. omitting refused images on 400/413).
/// Extensible for N3 (thinking signatures) via `recovery.match`.
fn tryRecover(t: *Turn, e: types.ModelError) error{OutOfMemory}!bool {
    const action = recovery.match(&t.recovery_attempted, t.selection, &t.request, t.request_tip, e) orelse return false;
    t.pending_recovery = switch (action) {
        .strip_images => |x| .{ .strip_images = .{
            .through = x.through,
            .reason = try t.arena.allocator().dupe(u8, x.reason),
        } },
    };
    t.num_turns -= 1; // the refused request does not count against max_turns
    t.goto(prepare);
    return true;
}

/// Persists a recovery action once the retried request succeeds and tells the
/// user that images were omitted.
fn commitRecovery(t: *Turn) error{OutOfMemory}!void {
    const pending = t.pending_recovery orelse return;
    t.pending_recovery = null;
    switch (pending) {
        .strip_images => |x| {
            t.scope.recovery.strip_images_through = x.through;
            if (t.log.vtable.record_recovery) |f| try f(t.log.ptr, "strip_images", x.through);
            const warning = try recovery.userWarning(t.arena.allocator(), x.reason);
            t.note = if (t.note) |prev|
                (if (std.mem.eql(u8, prev, warning)) prev else try std.fmt.allocPrint(t.arena.allocator(), "{s}\n{s}", .{ prev, warning }))
            else
                warning;
            if (t.scope.agent_id == null) {
                const frame = try json.object(t.step.allocator(), .{
                    .type = "system",
                    .subtype = "image_omitted",
                    .message = warning,
                });
                t.emit(.{ .system = frame });
            }
        },
    }
}

/// Records what was lost with a cut response, then asks the model to go on.
fn recover(t: *Turn) error{OutOfMemory}!void {
    if (t.canceled()) return t.finish(.{ .outcome = .aborted, .aborted_while = .streaming });
    const a = t.step.allocator();
    const partial = t.failure.partial.?; // only cut responses get here
    var calls: std.ArrayList(Block) = .empty;
    var results: std.ArrayList(Block) = .empty;
    for (partial.blocks) |b| if (b == .tool_use and b.tool_use.id.len > 0 and b.tool_use.name.len > 0) {
        try calls.append(a, b);
        try results.append(a, lostResult(b.tool_use.id, not_dispatched_text));
    };
    for (partial.abandoned_tools) |x| if (x.id.len > 0 and x.name.len > 0) {
        try calls.append(a, .{ .tool_use = .{ .id = x.id, .name = x.name, .input = json.emptyObject() } });
        try results.append(a, lostResult(x.id, incomplete_arguments_text));
    };
    if (calls.items.len > 0) {
        t.streamed = .empty;
        t.message_uuid = ids.newUuid(t.rt.io);
        const id = if (partial.id.len > 0) partial.id else "recovery";
        try t.deliver(&.{
            .id = try std.fmt.allocPrint(a, "{s}_recovery", .{id}),
            .model = partial.model,
            .blocks = calls.items,
            .stop_reason = .tool_use,
            .usage = .{},
            .request_id = "",
        }, false);
        try t.addResults(results.items, null);
    }
    try t.addSyntheticUser(try std.fmt.allocPrint(a,
        \\<system-reminder>
        \\The previous model response was interrupted before completion because {s}.
        \\Tool execution details are recorded in the corresponding tool results.
        \\Continue the original task using those results. Do not repeat completed tool calls because of this interruption.
        \\</system-reminder>
    , .{t.failure.interruption.describe()}), false);
    t.recoveries += 1;
    t.goto(prepare);
}

fn lostResult(id: []const u8, text: []const u8) Block {
    return .{ .tool_result = .{ .tool_use_id = id, .content = .{ .string = text }, .is_error = true } };
}

// ---- tools ------------------------------------------------------------------

fn runTools(t: *Turn) error{OutOfMemory}!void {
    const a = t.step.allocator();
    var calls: std.ArrayList(*c.ToolCall) = .empty;
    for (t.response.blocks) |b| if (b == .tool_use) {
        const call = try a.create(c.ToolCall);
        call.* = .{
            .scope = t.scope,
            .id = b.tool_use.id,
            .name = b.tool_use.name,
            .input = b.tool_use.input,
            .message_uuid = t.message_uuid,
            .arena = a,
            .cancel = &t.scope.cancel,
        };
        try calls.append(a, call);
    };
    t.scope.tool_uses +|= @intCast(calls.items.len);
    const results = try a.alloc(?c.ToolResult, calls.items.len);
    @memset(results, null);
    t.batch = .{
        .calls = calls.items,
        .results = results,
        .view = t.scope.tools,
        .overlay = if (t.overlay) |*o| o else null,
        .arena = a,
    };
    const r = t.svc.tools;
    r.runBatch(r.ptr, t.rt, &t.batch, .{ .ctx = t, .func = onTools });
}

fn onTools(ctx: *anyopaque, _: *Runtime, _: *c.Batch) void {
    const t: *Turn = @ptrCast(@alignCast(ctx));
    t.goto(toolsDone);
}

fn toolsDone(t: *Turn) error{OutOfMemory}!void {
    const a = t.step.allocator();
    const blocks = try a.alloc(Block, t.batch.calls.len);
    for (blocks, t.batch.calls, t.batch.results) |*b, call, r| {
        // Every call needs a result, or the next request would be invalid.
        const result: c.ToolResult = r orelse .{ .content = .{ .string = "Tool returned no result" }, .is_error = true };
        b.* = .{ .tool_result = .{ .tool_use_id = call.id, .content = result.content, .is_error = result.is_error } };
    }
    try t.addResults(blocks, t.batch.results);
    var stop: ?[]const u8 = null;
    var hook_stop = false;
    var ends_turn = false;
    for (t.batch.results) |r| if (r) |x| {
        for (x.followup) |m| try t.append(m, .{ .synthetic = true });
        if (x.denial) |d| try t.denials.append(t.arena.allocator(), try json.clone(t.arena.allocator(), d));
        // Outlives the step.
        if (x.query_overlay) |o| t.overlay = try (t.overlay orelse c.QueryOverlay{}).with(o, t.arena.allocator());
        stop = stop orelse x.stop;
        hook_stop = hook_stop or x.hook_stop;
        ends_turn = ends_turn or x.ends_turn;
    };
    if (stop) |message| return t.finish(.{
        .outcome = .err,
        .stop_reason = t.last_stop,
        .terminal = "repeated_tool_call_denied",
        .err = .{ .kind = .unknown, .message = message, .code = "REPEATED_TOOL_CALL_STOPPED" },
    });
    if (t.canceled()) return t.finish(.{ .outcome = .aborted, .aborted_while = .tools });
    if (hook_stop) return t.finish(.{ .outcome = .end_turn, .stop_reason = t.last_stop, .terminal = "hook_stopped" });
    if (ends_turn) return t.finish(.{ .outcome = .end_turn, .stop_reason = t.last_stop, .terminal = "tool_ended_turn" });
    t.after_tools = true;
    if (t.response.stop_reason == .max_tokens) return t.raiseOutputLimit();
    t.goto(prepare);
}

/// Emits one frame per result and stores them as one message.
fn addResults(t: *Turn, blocks: []const Block, results: ?[]const ?c.ToolResult) error{OutOfMemory}!void {
    const uuid = ids.newUuid(t.rt.io);
    for (blocks, 0..) |b, i| {
        const result = if (results) |rs| rs[i] else null;
        const structured = if (result) |r| r.structured else null;
        const approval = if (result) |r| r.approval else null;
        const kind = if (result) |r| (if (r.denial) |d| json.str(d, "tool_denial_kind") else "") else "";
        t.emit(.{ .user = .{
            .denial_kind = if (kind.len > 0) kind else null,
            .block = b,
            .uuid = if (blocks.len > 1) ids.derive(uuid, @intCast(i)) else uuid,
            .timestamp_ms = nowMs(t),
            .structured = structured,
            .approval = approval,
        } });
    }
    if (results) |rs| for (rs) |result| if (result) |r| for (r.followup[0..r.followup_shown]) |m| for (m.blocks) |x| t.emit(.{ .user = .{
        .block = x,
        .uuid = ids.newUuid(t.rt.io),
        .timestamp_ms = nowMs(t),
        .synthetic = true,
    } });
    const structured = try t.step.allocator().alloc(?json.Value, blocks.len);
    for (structured, 0..) |*s, i| s.* = if (results) |rs| (if (rs[i]) |r| r.structured else null) else null;
    try t.append(.{ .role = .user, .blocks = blocks }, .{ .structured = structured });
    // The final text starts after the last tool result.
    t.text.clearRetainingCapacity();
}

// ---- finish -----------------------------------------------------------------

/// Reports `e` as the model's answer and ends the Turn.
fn fail(t: *Turn, e: types.ModelError) void {
    t.failWith(e, null, null);
}

fn failWith(t: *Turn, e: types.ModelError, stop_reason: ?types.StopReason, numeric_code: ?u32) void {
    t.emitSynthetic(e.message) catch {};
    t.failure = e;
    t.fail_stop = stop_reason;
    t.fail_numeric_code = numeric_code;
    if (!t.opts.end_hooks) return t.failed();
    // `e` lives in the step arena, which stays until the Turn is over.
    const input = json.object(t.step.allocator(), .{
        .@"error" = failureName(e.kind),
        .error_details = e.message,
        .last_assistant_message = @as(?[]const u8, if (t.last_answer.items.len > 0) t.last_answer.items else null),
    }) catch return t.failed();
    const h = t.svc.hooks;
    h.fire(h.ptr, t.scope, .StopFailure, input, .{
        .ctx = t,
        .func = struct {
            fn on(ctx: ?*anyopaque, _: *Runtime, _: *const c.HookOutcome) void {
                const x: *Turn = @ptrCast(@alignCast(ctx.?));
                x.failed(); // whatever the hook says
            }
        }.on,
    });
}

fn failed(t: *Turn) void {
    t.finish(.{ .outcome = .err, .stop_reason = t.fail_stop, .numeric_code = t.fail_numeric_code, .err = t.failure });
}

/// The names QC has for hooks.
fn failureName(kind: types.ErrorKind) []const u8 {
    return switch (kind) {
        .auth => "authentication_failed",
        .quota_exhausted => "billing_error",
        .rate_limited => "rate_limit",
        .invalid_request, .prompt_too_long => "invalid_request",
        .model_not_found => "model_not_found",
        .server => "server_error",
        .empty_completion => "empty_response",
        else => "unknown",
    };
}

fn finish(t: *Turn, partial_result: c.TurnResult) void {
    std.debug.assert(!t.finished);
    t.finished = true;
    var r = partial_result;
    r.text = t.text.items;
    r.num_turns = t.num_turns;
    r.duration_ms = @intCast(util.monoMs(t.rt.io) - t.started_ms);
    r.api_ms = t.api_ms;
    r.usage = t.usage;
    r.last_request_id = t.last_request_id;
    r.last_model_key = t.last_model_key;
    r.context_usage_ratio = t.context_usage_ratio;
    r.denials = t.denials.items;
    if (t.note) |n| {
        r.note = if (r.note.len == 0) n else std.fmt.allocPrint(t.arena.allocator(), "{s}\n{s}", .{ n, r.note }) catch n;
    }
    t.scope.busy = false;
    t.scope.selection = null;
    const done = t.opts.on_done;
    done.func(done.ctx, t.rt, &r);
    // The caller may still be inside this Turn's arenas.
    t.node = .{ .cont = .{ .ctx = t, .func = destroy } };
    t.rt.post(&t.node);
}

fn destroy(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
    const t: *Turn = @ptrCast(@alignCast(ctx.?));
    t.scope.release();
    t.step.deinit();
    t.arena.deinit();
    rt.gpa.destroy(t);
}

test "turn: QODER_DISABLE_MALFORMED_TOOL_USE_RETRY parsing matches QC parseBoolean" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect(!malformedRetryDisabled(&env));
    for ([_][]const u8{ "true", "TRUE", " True ", "1", " 1\n" }) |v| {
        try env.put(malformed_retry_disable_env, v);
        try std.testing.expect(malformedRetryDisabled(&env));
    }
    for ([_][]const u8{ "", "   ", "false", "0", "yes", "on", "invalid", "2" }) |v| {
        try env.put(malformed_retry_disable_env, v);
        try std.testing.expect(!malformedRetryDisabled(&env));
    }
}
