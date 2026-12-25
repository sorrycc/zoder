//! Asynchronous workflow script runtime on zoder's main event loop.
//!
//! Follows qodercli's `workflows/workflow-runtime.ts` and
//! `workflows/workflow-sandbox.ts`. Runs QuickJS on the main thread alongside
//! `Runtime.zig`; host functions return JS Promises that are settled from the
//! event loop.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const Cancel = @import("../runtime/Cancel.zig");
const Runtime = @import("../runtime/Runtime.zig");
const Engine = @import("engine.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

pub const WorkflowRun = @This();

pub const TimerHandle = u64;
pub const TimerCallback = *const fn (ctx: ?*anyopaque) void;

/// Clock and timer abstraction. Defaults to `Runtime.zig` timers and OS clocks;
/// tests may substitute a virtual clock so multi-minute stall tests finish in
/// milliseconds.
pub const Scheduler = struct {
    ctx: ?*anyopaque = null,
    mono_ms: *const fn (ctx: ?*anyopaque) i64,
    wall_ms: *const fn (ctx: ?*anyopaque) i64,
    after: *const fn (ctx: ?*anyopaque, ms: u64, cb: TimerCallback, cb_ctx: ?*anyopaque) error{OutOfMemory}!TimerHandle,
    cancel: *const fn (ctx: ?*anyopaque, id: TimerHandle) void,
};

pub const DoneCallback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, run: *WorkflowRun, result: types.RuntimeResult) void,
};

pub const Options = struct {
    script_body: []const u8,
    args: Engine.JsonValue = .undefined,
    cancel: ?*const Cancel = null,
    budget: ?types.Budget = null,
    seed_phase_titles: []const []const u8 = &.{},
    max_agents: usize = types.default_max_agents,
    max_concurrency: ?usize = null,
    max_items: usize = types.default_max_items,
    default_stall_ms: u64 = types.default_agent_stall_ms,
    sync_timeout_ms: u64 = types.default_sync_timeout_ms,
    memory_limit_bytes: usize = Engine.default_memory_limit_bytes,
    stack_limit_bytes: usize = Engine.default_stack_limit_bytes,
    nested_depth: usize = 0,
    journal: ?types.Journal = null,
    on_progress: ?types.ProgressCallback = null,
    invoke_agent: ?types.InvokeAgent = null,
    resolve_workflow: ?types.ResolveWorkflow = null,
    validate_value: ?types.ValidateValue = null,
    scheduler: ?Scheduler = null,
};

const RetryPolicy = struct {
    explicit_retries: u32,
    stall_retries: u32,
    max_attempts: u32,
    configured_max_attempts: ?u32,
};

const AttemptErrorKind = enum {
    generic,
    stalled,
    user_retry,
    api_error,
    structured_invalid,
};

const AttemptError = struct {
    kind: AttemptErrorKind,
    message: []const u8,
};

const RuntimeTimerSlot = struct {
    rt: *Runtime,
    sched: *DefaultScheduler,
    id: TimerHandle,
    rt_timer_id: Runtime.TimerId,
    cb: TimerCallback,
    cb_ctx: ?*anyopaque,
    active: bool = true,
};

const DefaultScheduler = struct {
    rt: *Runtime,
    next_id: TimerHandle = 1,
    slots: std.ArrayList(*RuntimeTimerSlot) = .empty,

    fn asScheduler(self: *DefaultScheduler) Scheduler {
        return .{
            .ctx = self,
            .mono_ms = monoMs,
            .wall_ms = wallMs,
            .after = after,
            .cancel = cancel,
        };
    }

    fn deinit(self: *DefaultScheduler) void {
        for (self.slots.items) |slot| {
            if (slot.active) {
                self.rt.cancelTimer(slot.rt_timer_id);
                slot.active = false;
            }
            self.rt.gpa.destroy(slot);
        }
        self.slots.deinit(self.rt.gpa);
    }

    fn monoMs(ctx: ?*anyopaque) i64 {
        const self: *DefaultScheduler = @ptrCast(@alignCast(ctx.?));
        return util.monoMs(self.rt.io);
    }

    fn wallMs(ctx: ?*anyopaque) i64 {
        const self: *DefaultScheduler = @ptrCast(@alignCast(ctx.?));
        return @divTrunc(util.nowNs(self.rt.io), std.time.ns_per_ms);
    }

    fn after(ctx: ?*anyopaque, ms: u64, cb: TimerCallback, cb_ctx: ?*anyopaque) error{OutOfMemory}!TimerHandle {
        const self: *DefaultScheduler = @ptrCast(@alignCast(ctx.?));
        const slot = try self.rt.gpa.create(RuntimeTimerSlot);
        errdefer self.rt.gpa.destroy(slot);
        const id = self.next_id;
        self.next_id += 1;
        slot.* = .{
            .rt = self.rt,
            .sched = self,
            .id = id,
            .rt_timer_id = 0,
            .cb = cb,
            .cb_ctx = cb_ctx,
        };
        slot.rt_timer_id = try self.rt.after(ms, .{ .ctx = slot, .func = onTimer });
        errdefer self.rt.cancelTimer(slot.rt_timer_id);
        try self.slots.append(self.rt.gpa, slot);
        return id;
    }

    fn cancel(ctx: ?*anyopaque, id: TimerHandle) void {
        const self: *DefaultScheduler = @ptrCast(@alignCast(ctx.?));
        for (self.slots.items, 0..) |slot, i| {
            if (slot.id == id) {
                if (slot.active) {
                    self.rt.cancelTimer(slot.rt_timer_id);
                    slot.active = false;
                }
                _ = self.slots.swapRemove(i);
                self.rt.gpa.destroy(slot);
                return;
            }
        }
    }

    fn onTimer(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const slot: *RuntimeTimerSlot = @ptrCast(@alignCast(ctx.?));
        if (!slot.active) return;
        slot.active = false;
        const self = slot.sched;
        const cb = slot.cb;
        const cb_ctx = slot.cb_ctx;
        for (self.slots.items, 0..) |s, i| {
            if (s == slot) {
                _ = self.slots.swapRemove(i);
                break;
            }
        }
        self.rt.gpa.destroy(slot);
        cb(cb_ctx);
    }
};

const JsTimer = struct {
    exec: *ScriptExec,
    js_id: u64,
    sched_id: TimerHandle,
    handler: Engine.Val,
    args: []Engine.Val,
    active: bool = true,
};

const PendingExecOutcome = union(enum) {
    ok: Engine.JsonValue,
    err: Engine.ErrorDetail,
    aborted,
};

const ScriptExec = struct {
    run: *WorkflowRun,
    engine: ?*Engine = null,
    depth: usize,
    parent_exec: ?*ScriptExec = null,
    parent_promise: ?Engine.Promise = null,
    prev_phase_index: ?usize = null,
    prev_phase_title: ?[]const u8 = null,
    restore_phase: bool = false,
    js_timers: std.ArrayList(*JsTimer) = .empty,
    pending_outcome: ?PendingExecOutcome = null,
    in_js_depth: u32 = 0,
    done: bool = false,

    fn teardownEngine(self: *ScriptExec) void {
        self.clearTimers();
        // Free any pending promises owned by agent/resolve calls attached to this exec.
        for (self.run.agent_calls.items) |call| {
            if (call.exec == self) {
                if (self.engine) |eng| eng.freePromise(&call.promise);
            }
        }
        for (self.run.resolve_calls.items) |rc| {
            if (rc.exec == self) {
                if (self.engine) |eng| eng.freePromise(&rc.promise);
            }
        }
        for (self.run.execs.items) |child| {
            if (child.parent_exec == self) {
                if (child.parent_promise) |*pp| {
                    if (self.engine) |eng| eng.freePromise(pp);
                }
            }
        }
        if (self.engine) |eng| {
            eng.markAborted();
            eng.deinit();
            self.engine = null;
        }
    }

    fn clearTimers(self: *ScriptExec) void {
        for (self.js_timers.items) |t| {
            if (t.active) {
                self.run.schedCancel(t.sched_id);
                t.active = false;
            }
            if (self.engine) |eng| {
                eng.freeVal(t.handler);
                for (t.args) |a| eng.freeVal(a);
            }
            self.run.gpa.free(t.args);
            self.run.gpa.destroy(t);
        }
        self.js_timers.clearRetainingCapacity();
    }

    fn deinit(self: *ScriptExec) void {
        self.teardownEngine();
        self.js_timers.deinit(self.run.gpa);
        self.run.gpa.destroy(self);
    }
};

const AgentCall = struct {
    run: *WorkflowRun,
    exec: *ScriptExec,
    promise: Engine.Promise,
    request: types.AgentRequest,
    index: usize,
    label: []const u8,
    requested_agent_type: ?[]const u8,
    phase_index: ?usize,
    phase_title: ?[]const u8,
    started_mono_ms: i64,
    started_wall_ms: i64,
    retry_policy: RetryPolicy,
    journal_key: ?[]const u8 = null,
    attempt: u32 = 1,
    attempt_transcript_paths: std.ArrayList([]const u8) = .empty,

    // Active attempt state
    holding_semaphore: bool = false,
    in_semaphore_queue: bool = false,
    active_attempt_id: u64 = 0,
    attempt_cancel: Cancel = .{},
    stall_timeout_ms: ?u64 = null,
    stall_timer_id: ?TimerHandle = null,
    last_query_progress_ms: i64 = 0,
    in_flight_tool_ids: std.StringHashMapUnmanaged(void) = .empty,

    fn clearStallTimer(self: *AgentCall) void {
        if (self.stall_timer_id) |tid| {
            self.run.schedCancel(tid);
            self.stall_timer_id = null;
        }
    }

    fn clearInFlightTools(self: *AgentCall) void {
        self.in_flight_tool_ids.clearRetainingCapacity();
    }

    fn deinit(self: *AgentCall) void {
        self.clearStallTimer();
        self.in_flight_tool_ids.deinit(self.run.gpa);
        self.attempt_transcript_paths.deinit(self.run.gpa);
        self.run.gpa.destroy(self);
    }
};

const ResolveCall = struct {
    run: *WorkflowRun,
    exec: *ScriptExec,
    promise: Engine.Promise,
    request: types.ChildRequest,
    depth: usize,
    active_resolve_id: u64 = 0,

    fn deinit(self: *ResolveCall) void {
        self.run.gpa.destroy(self);
    }
};

gpa: Allocator,
arena: std.heap.ArenaAllocator,
rt: *Runtime,
default_sched: DefaultScheduler,
custom_sched: ?Scheduler = null,
cancel: ?*const Cancel = null,
budget: ?types.Budget = null,
journal: ?types.Journal = null,
on_progress: ?types.ProgressCallback = null,
invoke_agent: ?types.InvokeAgent = null,
resolve_workflow: ?types.ResolveWorkflow = null,
validate_value: ?types.ValidateValue = null,
on_done: DoneCallback,

max_agents: usize,
max_items: usize,
max_concurrency: usize,
default_stall_ms: u64,
sync_timeout_ms: u64,
memory_limit_bytes: usize,
stack_limit_bytes: usize,
root_depth: usize,

started_mono_ms: i64 = 0,
aborted: bool = false,
finished: bool = false,
phase_index: usize = 0,
agent_count: usize = 0,
current_phase_index: ?usize = null,
current_phase_title: ?[]const u8 = null,
total_tokens: u64 = 0,
total_tool_calls: u64 = 0,

logs: std.ArrayList([]const u8) = .empty,
failures: std.ArrayList([]const u8) = .empty,
phases: std.StringHashMapUnmanaged(usize) = .empty,
agent_tokens: std.AutoHashMapUnmanaged(usize, u64) = .empty,
agent_tool_calls: std.AutoHashMapUnmanaged(usize, u64) = .empty,

semaphore_active: usize = 0,
semaphore_queue: std.ArrayList(*AgentCall) = .empty,
execs: std.ArrayList(*ScriptExec) = .empty,
agent_calls: std.ArrayList(*AgentCall) = .empty,
resolve_calls: std.ArrayList(*ResolveCall) = .empty,
next_attempt_id: u64 = 1,
next_resolve_id: u64 = 1,
next_js_timer_id: u64 = 1,

result: types.RuntimeResult = .{},

pub fn start(rt: *Runtime, opts: Options, on_done: DoneCallback) error{OutOfMemory}!*WorkflowRun {
    const run = try rt.gpa.create(WorkflowRun);
    errdefer rt.gpa.destroy(run);

    const max_conc = @max(@as(usize, 1), opts.max_concurrency orelse types.defaultMaxConcurrency());
    run.* = .{
        .gpa = rt.gpa,
        .arena = .init(rt.gpa),
        .rt = rt,
        .default_sched = .{ .rt = rt },
        .custom_sched = opts.scheduler,
        .cancel = opts.cancel,
        .budget = opts.budget,
        .journal = opts.journal,
        .on_progress = opts.on_progress,
        .invoke_agent = opts.invoke_agent,
        .resolve_workflow = opts.resolve_workflow,
        .validate_value = opts.validate_value,
        .on_done = on_done,
        .max_agents = opts.max_agents,
        .max_items = opts.max_items,
        .max_concurrency = max_conc,
        .default_stall_ms = opts.default_stall_ms,
        .sync_timeout_ms = opts.sync_timeout_ms,
        .memory_limit_bytes = opts.memory_limit_bytes,
        .stack_limit_bytes = opts.stack_limit_bytes,
        .root_depth = opts.nested_depth,
    };
    run.started_mono_ms = run.nowMonoMs();

    // Seed root phases upfront (matches QC lines 155-157).
    for (opts.seed_phase_titles) |title| {
        _ = run.resolvePhase(title, .root) catch {};
    }

    if (run.isAborted()) {
        run.finishAborted();
        return run;
    }

    run.startScriptExec(
        opts.script_body,
        opts.args,
        opts.nested_depth,
        &.{},
        null,
        null,
        false,
        null,
        null,
    ) catch |err| {
        run.finishError("Error", @errorName(err), null, .workflow_runtime);
    };
    return run;
}

pub fn deinit(run: *WorkflowRun) void {
    // Cancel all active attempts and tear down engines before freeing slots.
    for (run.agent_calls.items) |call| {
        call.active_attempt_id = 0;
        call.attempt_cancel.set();
        call.clearStallTimer();
    }
    for (run.resolve_calls.items) |rc| {
        rc.active_resolve_id = 0;
    }
    for (run.execs.items) |exec| {
        exec.deinit();
    }
    run.execs.deinit(run.gpa);

    for (run.agent_calls.items) |call| call.deinit();
    run.agent_calls.deinit(run.gpa);

    for (run.resolve_calls.items) |rc| rc.deinit();
    run.resolve_calls.deinit(run.gpa);

    run.default_sched.deinit();
    run.semaphore_queue.deinit(run.gpa);
    run.logs.deinit(run.gpa);
    run.failures.deinit(run.gpa);
    run.phases.deinit(run.gpa);
    run.agent_tokens.deinit(run.gpa);
    run.agent_tool_calls.deinit(run.gpa);
    run.arena.deinit();
    run.gpa.destroy(run);
}

/// Immediately aborts the workflow run. Safe to call multiple times.
/// Never settles pending JS Promises so user catch blocks cannot continue.
pub fn abort(run: *WorkflowRun) void {
    if (run.finished) return;
    run.aborted = true;
    run.finishAborted();
}

/// Polls the external Cancel token and aborts the workflow if requested.
pub fn checkAbort(run: *WorkflowRun) bool {
    if (run.aborted) return true;
    if (run.cancel) |c| {
        if (c.requested()) {
            run.abort();
            return true;
        }
    }
    return false;
}

fn isAborted(run: *const WorkflowRun) bool {
    if (run.aborted) return true;
    if (run.cancel) |c| return c.requested();
    return false;
}

fn sched(run: *WorkflowRun) Scheduler {
    return run.custom_sched orelse run.default_sched.asScheduler();
}

fn schedAfter(run: *WorkflowRun, ms: u64, cb: TimerCallback, cb_ctx: ?*anyopaque) error{OutOfMemory}!TimerHandle {
    const s = run.sched();
    return s.after(s.ctx, ms, cb, cb_ctx);
}

fn schedCancel(run: *WorkflowRun, id: TimerHandle) void {
    const s = run.sched();
    s.cancel(s.ctx, id);
}

fn nowMonoMs(run: *WorkflowRun) i64 {
    const s = run.sched();
    return s.mono_ms(s.ctx);
}

fn nowWallMs(run: *WorkflowRun) i64 {
    const s = run.sched();
    return s.wall_ms(s.ctx);
}

fn clockForEngine(ctx: ?*anyopaque) i64 {
    const run: *WorkflowRun = @ptrCast(@alignCast(ctx.?));
    return run.nowMonoMs();
}

fn finishAborted(run: *WorkflowRun) void {
    if (run.finished) return;
    run.aborted = true;
    run.teardownAllRuntimeActivity();
    run.finishWith(.{
        .result = .{ .value = .null },
        .error_message = "Workflow aborted",
        .error_telemetry = .{
            .error_class = "Error",
            .error_code = "script_runtime",
            .error_origin = .workflow_runtime,
        },
    });
}

fn finishError(
    run: *WorkflowRun,
    err_class: []const u8,
    message: []const u8,
    err_code: ?[]const u8,
    origin_override: ?types.ErrorOrigin,
) void {
    if (run.finished) return;
    run.teardownAllRuntimeActivity();
    const a = run.arena.allocator();
    const msg_copy = a.dupe(u8, message) catch message;
    const cls_copy = a.dupe(u8, err_class) catch err_class;
    const tel = classifyError(cls_copy, err_code, origin_override);
    run.finishWith(.{
        .result = .{ .value = .null },
        .error_message = msg_copy,
        .error_telemetry = tel,
    });
}

fn finishOk(run: *WorkflowRun, result_val: Engine.JsonValue) void {
    if (run.finished) return;
    run.teardownAllRuntimeActivity();
    run.finishWith(.{
        .result = result_val,
    });
}

fn finishWith(run: *WorkflowRun, partial: types.RuntimeResult) void {
    if (run.finished) return;
    run.finished = true;
    run.result = .{
        .result = partial.result,
        .logs = run.logs.items,
        .failures = run.failures.items,
        .phase_count = run.phase_index,
        .agent_count = run.agent_count,
        .total_tokens = run.total_tokens,
        .total_tool_calls = run.total_tool_calls,
        .duration_ms = @max(@as(i64, 0), run.nowMonoMs() - run.started_mono_ms),
        .error_message = partial.error_message,
        .error_telemetry = partial.error_telemetry,
    };
    run.on_done.func(run.on_done.ctx, run, run.result);
}

fn teardownAllRuntimeActivity(run: *WorkflowRun) void {
    run.semaphore_queue.clearRetainingCapacity();
    for (run.agent_calls.items) |call| {
        call.in_semaphore_queue = false;
        call.active_attempt_id = 0;
        call.attempt_cancel.set();
        call.clearStallTimer();
        call.clearInFlightTools();
    }
    for (run.resolve_calls.items) |rc| {
        rc.active_resolve_id = 0;
    }
    for (run.execs.items) |exec| {
        exec.teardownEngine();
    }
}

// ---- progress, logs, phases, budget -----------------------------------------

fn emit(run: *WorkflowRun, item: types.ProgressItem) void {
    if (item == .workflow_agent) {
        const a = item.workflow_agent;
        if (a.tokens) |tok| {
            const prev = run.agent_tokens.get(a.index) orelse 0;
            run.agent_tokens.put(run.gpa, a.index, tok) catch {};
            if (tok >= prev) {
                run.total_tokens += tok - prev;
            } else {
                run.total_tokens -|= prev - tok;
            }
        }
        if (a.tool_calls) |tc| {
            const prev = run.agent_tool_calls.get(a.index) orelse 0;
            run.agent_tool_calls.put(run.gpa, a.index, tc) catch {};
            if (tc >= prev) {
                run.total_tool_calls += tc - prev;
            } else {
                run.total_tool_calls -|= prev - tc;
            }
        }
    }
    if (run.on_progress) |cb| cb.func(cb.ctx, item);
}

fn recordLog(run: *WorkflowRun, msg: []const u8) Allocator.Error!void {
    const copy = try run.arena.allocator().dupe(u8, msg);
    if (run.logs.items.len < types.max_workflow_logs) {
        try run.logs.append(run.gpa, copy);
    }
    run.emit(.{ .workflow_log = .{
        .message = copy,
        .timestamp = run.nowWallMs(),
    } });
}

fn recordFailure(run: *WorkflowRun, msg: []const u8) Allocator.Error!void {
    const copy = try run.arena.allocator().dupe(u8, msg);
    try run.failures.append(run.gpa, copy);
}

fn resolvePhase(run: *WorkflowRun, title: []const u8, kind: types.PhaseKind) Allocator.Error!usize {
    if (run.phases.get(title)) |existing| return existing;
    const owned = try run.arena.allocator().dupe(u8, title);
    run.phase_index += 1;
    const idx = run.phase_index;
    try run.phases.put(run.gpa, owned, idx);
    run.emit(.{ .workflow_phase = .{
        .index = idx,
        .title = owned,
        .kind = kind,
    } });
    return idx;
}

fn budgetSpent(run: *const WorkflowRun) f64 {
    const b = run.budget orelse return 0;
    const raw = if (b.spent) |f| f(b.ctx) else 0;
    return @max(@as(f64, 0), raw);
}

fn budgetRemaining(run: *const WorkflowRun) f64 {
    const b = run.budget orelse return std.math.inf(f64);
    return @max(@as(f64, 0), b.total - run.budgetSpent());
}

// ---- script execution & sandbox ---------------------------------------------

const sandbox_bootstrap_js =
    \\(function() {
    \\  // String.prototype compatibility aliases for legacy result.content / result.state
    \\  Object.defineProperty(String.prototype, "content", {
    \\    get() { return this.valueOf(); },
    \\    configurable: false,
    \\    enumerable: false,
    \\  });
    \\  Object.defineProperty(String.prototype, "state", {
    \\    get() { return "done"; },
    \\    configurable: false,
    \\    enumerable: false,
    \\  });
    \\
    \\  // Deterministic Date and Math.random
    \\  const __RealDate = Date;
    \\  function __WorkflowDate(...args) {
    \\    if (!(this instanceof __WorkflowDate)) {
    \\      throw new Error("Date() is unavailable in workflow scripts; pass timestamps via args.");
    \\    }
    \\    if (args.length === 0) {
    \\      throw new Error("new Date() is unavailable in workflow scripts; pass timestamps via args.");
    \\    }
    \\    return new __RealDate(...args);
    \\  }
    \\  Object.setPrototypeOf(__WorkflowDate, __RealDate);
    \\  __WorkflowDate.prototype = __RealDate.prototype;
    \\  Object.defineProperty(__WorkflowDate.prototype, "constructor", {
    \\    value: __WorkflowDate,
    \\    configurable: false,
    \\    writable: false,
    \\  });
    \\  __WorkflowDate.now = () => {
    \\    throw new Error("Date.now() is unavailable in workflow scripts; pass timestamps via args.");
    \\  };
    \\  __WorkflowDate.parse = __RealDate.parse.bind(__RealDate);
    \\  __WorkflowDate.UTC = __RealDate.UTC.bind(__RealDate);
    \\  Date = __WorkflowDate;
    \\  Math.random = () => {
    \\    throw new Error("Math.random() is unavailable in workflow scripts; pass deterministic values via args.");
    \\  };
    \\
    \\  // Capture internal host bindings and remove them from globalThis.
    \\  const __isAborted = globalThis.__wf_isAborted;
    \\  const __maxItems = globalThis.__wf_maxItems;
    \\  const __recordFailureAndLog = globalThis.__wf_recordFailureAndLog;
    \\  const __agentHost = globalThis.__wf_agent;
    \\  const __workflowHost = globalThis.__wf_workflow;
    \\  const __logHost = globalThis.__wf_log;
    \\  const __phaseHost = globalThis.__wf_phase;
    \\  const __budgetTotal = globalThis.__wf_budgetTotal;
    \\  const __budgetSpent = globalThis.__wf_budgetSpent;
    \\  const __budgetRemaining = globalThis.__wf_budgetRemaining;
    \\  const __setTimeoutHost = globalThis.__wf_setTimeout;
    \\  const __clearTimeoutHost = globalThis.__wf_clearTimeout;
    \\
    \\  delete globalThis.__wf_isAborted;
    \\  delete globalThis.__wf_maxItems;
    \\  delete globalThis.__wf_recordFailureAndLog;
    \\  delete globalThis.__wf_agent;
    \\  delete globalThis.__wf_workflow;
    \\  delete globalThis.__wf_log;
    \\  delete globalThis.__wf_phase;
    \\  delete globalThis.__wf_budgetTotal;
    \\  delete globalThis.__wf_budgetSpent;
    \\  delete globalThis.__wf_budgetRemaining;
    \\  delete globalThis.__wf_setTimeout;
    \\  delete globalThis.__wf_clearTimeout;
    \\
    \\  const __formatError = (err) => (err instanceof Error ? err.message : String(err));
    \\  const __suspendAborted = () => new Promise(() => {});
    \\
    \\  const log = (value) => __logHost(String(value));
    \\  const phase = (title) => __phaseHost(String(title));
    \\
    \\  const parallel = async (thunks) => {
    \\    if (__isAborted()) return __suspendAborted();
    \\    if (!Array.isArray(thunks)) {
    \\      throw new TypeError("parallel() expects an array of functions");
    \\    }
    \\    if (thunks.length > __maxItems) {
    \\      throw new Error(`parallel() item limit exceeded (${__maxItems})`);
    \\    }
    \\    const settled = await Promise.allSettled(
    \\      thunks.map((thunk) => {
    \\        if (typeof thunk !== "function") {
    \\          throw new TypeError("parallel() expects an array of functions, not promises");
    \\        }
    \\        return Promise.resolve().then(() => thunk());
    \\      })
    \\    );
    \\    return settled.map((entry, index) => {
    \\      if (entry.status === "fulfilled") return entry.value;
    \\      __recordFailureAndLog(`parallel[${index}] failed: ${__formatError(entry.reason)}`);
    \\      return null;
    \\    });
    \\  };
    \\
    \\  const pipeline = async (items, ...stages) => {
    \\    if (__isAborted()) return __suspendAborted();
    \\    if (!Array.isArray(items)) {
    \\      throw new TypeError("pipeline() expects an array as the first argument");
    \\    }
    \\    if (items.length > __maxItems) {
    \\      throw new Error(`pipeline() item limit exceeded (${__maxItems})`);
    \\    }
    \\    for (const stage of stages) {
    \\      if (typeof stage !== "function") {
    \\        throw new TypeError("pipeline() stages must be functions");
    \\      }
    \\    }
    \\    const settled = await Promise.allSettled(
    \\      items.map(async (item, index) => {
    \\        let current = item;
    \\        for (const stage of stages) {
    \\          if (current === null) break;
    \\          current = await stage(current, item, index);
    \\        }
    \\        return current;
    \\      })
    \\    );
    \\    return settled.map((entry, index) => {
    \\      if (entry.status === "fulfilled") return entry.value;
    \\      __recordFailureAndLog(`pipeline[${index}] failed: ${__formatError(entry.reason)}`);
    \\      return null;
    \\    });
    \\  };
    \\
    \\  const agent = async (input, opts) => __agentHost(input, opts);
    \\  const workflow = async (input, args) => __workflowHost(input, args);
    \\  const setTimeout = (handler, timeout, ...rest) => __setTimeoutHost(handler, timeout, ...rest);
    \\  const clearTimeout = (id) => __clearTimeoutHost(id);
    \\
    \\  globalThis.log = log;
    \\  globalThis.phase = phase;
    \\  globalThis.parallel = parallel;
    \\  globalThis.pipeline = pipeline;
    \\  globalThis.agent = agent;
    \\  globalThis.workflow = workflow;
    \\  globalThis.setTimeout = setTimeout;
    \\  globalThis.clearTimeout = clearTimeout;
    \\  globalThis.console = {
    \\    log,
    \\    info: log,
    \\    debug: log,
    \\    warn: (value) => log(`[warn] ${String(value)}`),
    \\    error: (value) => log(`[error] ${String(value)}`),
    \\  };
    \\  globalThis.budget = __budgetTotal === null
    \\    ? Object.freeze({ total: null, spent: () => 0, remaining: () => Infinity })
    \\    : Object.freeze({
    \\        total: __budgetTotal,
    \\        spent: () => __budgetSpent(),
    \\        remaining: () => __budgetRemaining(),
    \\      });
    \\
    \\  // Harden globals
    \\  delete globalThis.WebAssembly;
    \\  delete globalThis.ShadowRealm;
    \\  for (const name of [
    \\    "Object", "Array", "Function", "Promise", "Error", "TypeError",
    \\    "SyntaxError", "RangeError", "ReferenceError", "Map", "Set", "WeakMap",
    \\    "WeakSet", "RegExp", "ArrayBuffer", "DataView", "Int8Array", "Uint8Array",
    \\    "Uint8ClampedArray", "Int16Array", "Uint16Array", "Int32Array",
    \\    "Uint32Array", "Float32Array", "Float64Array", "BigInt64Array",
    \\    "BigUint64Array", "URL"
    \\  ]) {
    \\    const value = globalThis[name];
    \\    if (!value) continue;
    \\    try { Object.freeze(value.prototype); } catch {}
    \\    try { Object.freeze(value); } catch {}
    \\  }
    \\  try { Object.freeze(Math); } catch {}
    \\})();
;

fn startScriptExec(
    run: *WorkflowRun,
    script_body: []const u8,
    script_args: Engine.JsonValue,
    depth: usize,
    seed_phase_titles: []const []const u8,
    parent_exec: ?*ScriptExec,
    parent_promise: ?Engine.Promise,
    restore_phase: bool,
    prev_phase_index: ?usize,
    prev_phase_title: ?[]const u8,
) error{ OutOfMemory, InitFailed, TooDeep }!void {
    for (seed_phase_titles) |title| {
        _ = try run.resolvePhase(title, if (depth > run.root_depth) .child else .root);
    }

    const exec = try run.gpa.create(ScriptExec);
    exec.* = .{
        .run = run,
        .depth = depth,
        .parent_exec = parent_exec,
        .parent_promise = null,
        .restore_phase = restore_phase,
        .prev_phase_index = prev_phase_index,
        .prev_phase_title = prev_phase_title,
    };
    errdefer exec.deinit();

    const eng = try Engine.init(run.gpa, .{
        .memory_limit_bytes = run.memory_limit_bytes,
        .stack_limit_bytes = run.stack_limit_bytes,
        .sync_timeout_ms = run.sync_timeout_ms,
        .cancel = run.cancel,
        .now_ms = clockForEngine,
        .now_ctx = run,
        .io = run.rt.io,
    });
    exec.engine = eng;

    // Bind globals in a nested scope so temporary JSValues are freed BEFORE
    // script execution (which may synchronously finish and tear down `eng`).
    {
        const js_args = try eng.fromJsonOrUndefined(script_args);
        defer eng.freeVal(js_args);
        try eng.setGlobal("args", js_args);

        try eng.setGlobalFn("__wf_isAborted", hostIsAborted, exec);
        const max_items_val = eng.newInt(@intCast(run.max_items));
        defer eng.freeVal(max_items_val);
        try eng.setGlobal("__wf_maxItems", max_items_val);
        try eng.setGlobalFn("__wf_recordFailureAndLog", hostRecordFailureAndLog, exec);
        try eng.setGlobalFn("__wf_agent", hostAgent, exec);
        try eng.setGlobalFn("__wf_workflow", hostWorkflow, exec);
        try eng.setGlobalFn("__wf_log", hostLog, exec);
        try eng.setGlobalFn("__wf_phase", hostPhase, exec);
        const budget_total_val = if (run.budget) |b| eng.newFloat(b.total) else eng.newNull();
        defer eng.freeVal(budget_total_val);
        try eng.setGlobal("__wf_budgetTotal", budget_total_val);
        try eng.setGlobalFn("__wf_budgetSpent", hostBudgetSpent, exec);
        try eng.setGlobalFn("__wf_budgetRemaining", hostBudgetRemaining, exec);
        try eng.setGlobalFn("__wf_setTimeout", hostSetTimeout, exec);
        try eng.setGlobalFn("__wf_clearTimeout", hostClearTimeout, exec);
    }

    // Append `exec` and take ownership of `parent_promise` only after all
    // fallible setup succeeds so error unwinding never leaves a dangling entry
    // in `run.execs` or double-frees `parent_promise`.
    try run.execs.append(run.gpa, exec);
    exec.parent_promise = parent_promise;

    // From this point on, `exec` is owned by `run.execs`; report failures via
    // `onScriptExecFailed` instead of returning an error that would trigger `errdefer`.
    const a = run.arena.allocator();
    switch (eng.evalScript(a, sandbox_bootstrap_js, "sandbox.js", false) catch |e| {
        run.onScriptExecFailed(exec, .{ .name = "Error", .message = @errorName(e) });
        return;
    }) {
        .ok => |v| eng.freeVal(v),
        .err => |err| {
            run.onScriptExecFailed(exec, err);
            return;
        },
    }

    // Wrap script body in `(async () => {\n<body\n})()` and run in strict mode
    // (matching ES module strictness so `with` is always disallowed).
    const wrapped = std.fmt.allocPrint(a, "(async () => {{\n{s}\n}})()", .{script_body}) catch |e| {
        run.onScriptExecFailed(exec, .{ .name = "Error", .message = @errorName(e) });
        return;
    };
    exec.in_js_depth += 1;
    const eval_res = eng.evalScript(a, wrapped, "workflow.js", true) catch |e| {
        exec.in_js_depth -= 1;
        run.onScriptExecFailed(exec, .{ .name = "Error", .message = @errorName(e) });
        return;
    };
    exec.in_js_depth -= 1;
    switch (eval_res) {
        .err => |err| {
            run.onScriptExecFailed(exec, err);
            return;
        },
        .ok => |promise_val| {
            defer eng.freeVal(promise_val);
            eng.attachPromiseHandlers(promise_val, onScriptFulfill, onScriptReject, exec) catch {
                run.onScriptExecFailed(exec, .{ .name = "Error", .message = "Failed to attach workflow promise handlers" });
                return;
            };
        },
    }

    run.drainExec(exec);
}

fn drainExec(run: *WorkflowRun, exec: *ScriptExec) void {
    if (run.finished or exec.done or exec.in_js_depth > 0) return;
    if (run.checkAbort()) return;
    const eng = exec.engine orelse return;
    const a = run.arena.allocator();
    exec.in_js_depth += 1;
    const drain_err = eng.drainJobs(a) catch |e| {
        exec.in_js_depth -= 1;
        run.onScriptExecFailed(exec, .{ .name = "Error", .message = @errorName(e) });
        return;
    };
    exec.in_js_depth -= 1;
    if (exec.pending_outcome) |outcome| {
        exec.pending_outcome = null;
        run.completeExecOutcome(exec, outcome);
        return;
    }
    if (drain_err) |err| {
        run.onScriptExecFailed(exec, err);
        return;
    }
    _ = run.checkAbort();
}

fn onScriptFulfill(eng: *Engine, ctx: ?*anyopaque, args: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    const run = exec.run;
    if (run.finished or exec.done or exec.pending_outcome != null or run.isAborted()) {
        return .{ .ok = eng.newUndefined() };
    }

    const a = run.arena.allocator();
    const val = if (args.len > 0) args[0] else eng.newUndefined();
    const json_val = eng.toJson(a, val) catch |err| {
        const msg = switch (err) {
            error.Cyclic => "Workflow returned a cyclic value",
            error.TooDeep => "Workflow returned a value nested too deeply",
            error.TooLarge => "Workflow returned a value exceeding the size limit",
            error.OutOfMemory => "Out of memory converting workflow result",
        };
        exec.pending_outcome = .{ .err = .{ .name = "Error", .message = msg } };
        return .{ .ok = eng.newUndefined() };
    };

    exec.pending_outcome = .{ .ok = json_val };
    return .{ .ok = eng.newUndefined() };
}

fn onScriptReject(eng: *Engine, ctx: ?*anyopaque, args: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    const run = exec.run;
    if (run.finished or exec.done or exec.pending_outcome != null or run.isAborted()) {
        return .{ .ok = eng.newUndefined() };
    }

    const a = run.arena.allocator();
    const reason = if (args.len > 0) args[0] else eng.newUndefined();
    const detail: Engine.ErrorDetail = eng.extractError(a, reason, "workflow.js") catch .{
        .name = "Error",
        .message = "Out of memory extracting workflow error",
    };
    exec.pending_outcome = if (detail.is_canceled or run.isAborted())
        .aborted
    else
        .{ .err = detail };
    return .{ .ok = eng.newUndefined() };
}

fn completeExecOutcome(run: *WorkflowRun, exec: *ScriptExec, outcome: PendingExecOutcome) void {
    if (run.finished or exec.done) return;
    switch (outcome) {
        .aborted => {
            exec.done = true;
            if (exec.restore_phase) {
                run.current_phase_index = exec.prev_phase_index;
                run.current_phase_title = exec.prev_phase_title;
            }
            run.finishAborted();
        },
        .err => |detail| {
            run.onScriptExecFailed(exec, detail);
        },
        .ok => |json_val| {
            exec.done = true;
            if (exec.restore_phase) {
                run.current_phase_index = exec.prev_phase_index;
                run.current_phase_title = exec.prev_phase_title;
            }
            if (exec.parent_exec) |parent| {
                exec.teardownEngine();
                if (exec.parent_promise) |*pp| {
                    if (parent.engine) |peng| {
                        const a = run.arena.allocator();
                        const res_err = blk: {
                            const pval = peng.fromJsonOrUndefined(json_val) catch {
                                const rej_err = if (parent.in_js_depth > 0)
                                    peng.rejectPromiseNested(a, pp, .{ .message = "Out of memory passing child workflow result" }) catch null
                                else
                                    peng.rejectPromise(a, pp, .{ .message = "Out of memory passing child workflow result" }) catch null;
                                if (rej_err) |e| run.onScriptExecFailed(parent, e);
                                return;
                            };
                            defer peng.freeVal(pval);
                            break :blk if (parent.in_js_depth > 0)
                                peng.resolvePromiseNested(a, pp, pval) catch null
                            else
                                peng.resolvePromise(a, pp, pval) catch null;
                        };
                        if (res_err) |e| {
                            run.onScriptExecFailed(parent, e);
                            return;
                        }
                        run.drainExec(parent);
                    }
                }
            } else {
                run.finishOk(json_val);
            }
        },
    }
}

fn onScriptExecFailed(run: *WorkflowRun, exec: *ScriptExec, detail: Engine.ErrorDetail) void {
    if (run.finished or exec.done) return;
    exec.done = true;
    if (exec.restore_phase) {
        run.current_phase_index = exec.prev_phase_index;
        run.current_phase_title = exec.prev_phase_title;
    }
    if (detail.is_canceled or run.isAborted()) {
        run.finishAborted();
        return;
    }
    if (exec.parent_exec) |parent| {
        exec.teardownEngine();
        if (exec.parent_promise) |*pp| {
            if (parent.engine) |peng| {
                const a = run.arena.allocator();
                const rej_err = if (parent.in_js_depth > 0)
                    peng.rejectPromiseNested(a, pp, .{ .name = detail.name, .message = detail.message }) catch null
                else
                    peng.rejectPromise(a, pp, .{ .name = detail.name, .message = detail.message }) catch null;
                if (rej_err) |e| {
                    run.onScriptExecFailed(parent, e);
                    return;
                }
                run.drainExec(parent);
            }
        }
        return;
    }
    run.finishError(detail.name, detail.message, detail.code, null);
}

// ---- host callbacks ---------------------------------------------------------

fn hostIsAborted(eng: *Engine, ctx: ?*anyopaque, _: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    return .{ .ok = eng.newBool(exec.run.isAborted()) };
}

fn hostLog(eng: *Engine, ctx: ?*anyopaque, args: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    const run = exec.run;
    if (run.finished or run.isAborted()) return .{ .ok = eng.newUndefined() };
    const msg = if (args.len > 0)
        (eng.toOwnedString(run.arena.allocator(), args[0]) catch "")
    else
        "undefined";
    run.recordLog(msg) catch {};
    return .{ .ok = eng.newUndefined() };
}

fn hostRecordFailureAndLog(eng: *Engine, ctx: ?*anyopaque, args: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    const run = exec.run;
    if (run.finished or run.isAborted()) return .{ .ok = eng.newUndefined() };
    const msg = if (args.len > 0)
        (eng.toOwnedString(run.arena.allocator(), args[0]) catch "")
    else
        "";
    run.recordFailure(msg) catch {};
    run.recordLog(msg) catch {};
    return .{ .ok = eng.newUndefined() };
}

fn hostPhase(eng: *Engine, ctx: ?*anyopaque, args: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    const run = exec.run;
    if (run.finished or run.isAborted()) return .{ .ok = eng.newUndefined() };
    const title = if (args.len > 0)
        (eng.toOwnedString(run.arena.allocator(), args[0]) catch "undefined")
    else
        "undefined";
    const idx = run.resolvePhase(title, .root) catch return .{ .err = .{ .message = "Out of memory" } };
    run.current_phase_title = title;
    run.current_phase_index = idx;
    return .{ .ok = eng.newInt(@intCast(idx)) };
}

fn hostBudgetSpent(eng: *Engine, ctx: ?*anyopaque, _: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    return .{ .ok = eng.newFloat(exec.run.budgetSpent()) };
}

fn hostBudgetRemaining(eng: *Engine, ctx: ?*anyopaque, _: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    return .{ .ok = eng.newFloat(exec.run.budgetRemaining()) };
}

fn hostSetTimeout(eng: *Engine, ctx: ?*anyopaque, args: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    const run = exec.run;
    if (run.finished or run.isAborted()) return .{ .ok = eng.newInt(0) };
    if (args.len == 0 or !eng.isFunction(args[0])) return .{ .ok = eng.newInt(0) };

    var delay_ms: u64 = 0;
    if (args.len >= 2 and !eng.isUndefined(args[1])) {
        if (eng.toFloat64(args[1])) |d| {
            if (!std.math.isNan(d) and d > 0) {
                delay_ms = if (d >= @as(f64, @floatFromInt(std.math.maxInt(u32))))
                    std.math.maxInt(u32)
                else
                    @intFromFloat(@floor(d));
            }
        }
    }

    const extra_count = if (args.len > 2) args.len - 2 else 0;
    const extra_args = run.gpa.alloc(Engine.Val, extra_count) catch return .{ .err = .{ .message = "Out of memory" } };
    for (0..extra_count) |i| {
        extra_args[i] = eng.dupVal(args[2 + i]);
    }

    const timer = run.gpa.create(JsTimer) catch {
        for (extra_args) |a| eng.freeVal(a);
        run.gpa.free(extra_args);
        return .{ .err = .{ .message = "Out of memory" } };
    };
    const js_id = run.next_js_timer_id;
    run.next_js_timer_id += 1;
    timer.* = .{
        .exec = exec,
        .js_id = js_id,
        .sched_id = 0,
        .handler = eng.dupVal(args[0]),
        .args = extra_args,
    };

    const sched_id = run.schedAfter(delay_ms, onJsTimerFired, timer) catch {
        eng.freeVal(timer.handler);
        for (extra_args) |a| eng.freeVal(a);
        run.gpa.free(extra_args);
        run.gpa.destroy(timer);
        return .{ .err = .{ .message = "Out of memory" } };
    };
    timer.sched_id = sched_id;
    exec.js_timers.append(run.gpa, timer) catch {
        run.schedCancel(sched_id);
        eng.freeVal(timer.handler);
        for (extra_args) |a| eng.freeVal(a);
        run.gpa.free(extra_args);
        run.gpa.destroy(timer);
        return .{ .err = .{ .message = "Out of memory" } };
    };
    return .{ .ok = eng.newInt(@intCast(js_id)) };
}

fn hostClearTimeout(eng: *Engine, ctx: ?*anyopaque, args: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    const run = exec.run;
    if (args.len == 0 or eng.isNullOrUndefined(args[0])) return .{ .ok = eng.newUndefined() };
    const id_f = eng.toFloat64(args[0]) orelse return .{ .ok = eng.newUndefined() };
    if (!std.math.isFinite(id_f) or id_f <= 0 or id_f > 9007199254740991.0) return .{ .ok = eng.newUndefined() };
    const js_id: u64 = @intFromFloat(@floor(id_f));

    for (exec.js_timers.items, 0..) |t, i| {
        if (t.js_id == js_id) {
            if (t.active) {
                run.schedCancel(t.sched_id);
                t.active = false;
            }
            eng.freeVal(t.handler);
            for (t.args) |a| eng.freeVal(a);
            run.gpa.free(t.args);
            run.gpa.destroy(t);
            _ = exec.js_timers.swapRemove(i);
            break;
        }
    }
    return .{ .ok = eng.newUndefined() };
}

fn onJsTimerFired(ctx: ?*anyopaque) void {
    const timer: *JsTimer = @ptrCast(@alignCast(ctx.?));
    const exec = timer.exec;
    const run = exec.run;
    if (!timer.active) return;
    timer.active = false;

    for (exec.js_timers.items, 0..) |t, i| {
        if (t == timer) {
            _ = exec.js_timers.swapRemove(i);
            break;
        }
    }

    const eng = exec.engine orelse {
        run.gpa.free(timer.args);
        run.gpa.destroy(timer);
        return;
    };

    var should_abort = false;
    const call_err: ?Engine.ErrorDetail = blk: {
        defer {
            eng.freeVal(timer.handler);
            for (timer.args) |a| eng.freeVal(a);
            run.gpa.free(timer.args);
            run.gpa.destroy(timer);
        }
        if (run.finished or exec.done) return;
        if (run.isAborted()) {
            should_abort = true;
            break :blk null;
        }

        const a = run.arena.allocator();
        exec.in_js_depth += 1;
        const call_res = eng.callFn(a, timer.handler, timer.args) catch |e| {
            exec.in_js_depth -= 1;
            break :blk .{ .name = "Error", .message = @errorName(e) };
        };
        exec.in_js_depth -= 1;
        switch (call_res) {
            .ok => |v| {
                eng.freeVal(v);
                break :blk null;
            },
            .err => |err| break :blk err,
        }
    };
    if (should_abort) {
        run.abort();
        return;
    }
    if (call_err) |err| {
        run.onScriptExecFailed(exec, err);
        return;
    }
    run.drainExec(exec);
}

// ---- agent() host implementation --------------------------------------------

fn hostAgent(eng: *Engine, ctx: ?*anyopaque, args: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    const run = exec.run;
    const a = run.arena.allocator();

    const input_val = if (args.len > 0) args[0] else eng.newUndefined();
    const opts_val = if (args.len > 1) args[1] else eng.newUndefined();

    const request = switch (parseAgentRequest(eng, a, input_val, opts_val) catch
        return .{ .err = .{ .message = "Out of memory parsing agent() options" } })
    {
        .ok => |req| req,
        .err => |e| return .{ .err = e },
    };

    if (run.isAborted()) {
        const p = eng.newUnsettledPromise() catch return .{ .err = .{ .message = "Out of memory" } };
        return .{ .ok = p };
    }
    if (request.prompt.len == 0) {
        return .{ .err = .{ .kind = .type_error, .message = "agent() requires a non-empty prompt" } };
    }
    if (run.invoke_agent == null) {
        return .{ .err = .{ .message = "workflow agent() is not available" } };
    }
    if (run.budgetRemaining() <= 0) {
        return .{ .err = .{
            .name = "WorkflowBudgetExceededError",
            .message = "Workflow budget exceeded",
        } };
    }
    if (run.agent_count >= run.max_agents) {
        const msg = std.fmt.allocPrint(a, "Workflow agent limit exceeded ({d})", .{run.max_agents}) catch "Workflow agent limit exceeded";
        return .{ .err = .{
            .name = "WorkflowAgentLimitExceededError",
            .message = msg,
        } };
    }

    run.agent_count += 1;
    const index = run.agent_count;
    const requested_agent_type = request.effectiveAgentType();
    const label = request.label orelse
        request.name orelse
        request.description orelse
        request.agent_type orelse
        requested_agent_type orelse
        (std.fmt.allocPrint(a, "agent-{d}", .{index}) catch "agent");

    const agent_phase_title = request.phase orelse run.current_phase_title;
    const agent_phase_index: ?usize = if (agent_phase_title) |pt|
        (run.resolvePhase(pt, .root) catch null)
    else
        null;

    const retry_policy = resolveRetryPolicy(request);
    const initial_display_max = displayMaxAttempts(retry_policy, 1, null);
    const started_mono = run.nowMonoMs();
    const started_wall = run.nowWallMs();

    var journal_key: ?[]const u8 = null;
    var cached_result: ?types.AgentResult = null;
    if (run.journal) |j| {
        const hit = j.next_cached_result(j.ctx, a, .{
            .prompt = request.prompt,
            .schema = request.schema,
            .model = request.model,
            .effort = request.effort,
            .isolation = request.isolation,
            .agent_type = requested_agent_type,
            .disallowed_tools = request.disallowed_tools,
            .bash_command_clamp = request.bash_command_clamp,
        }) catch return .{ .err = .{ .message = "Out of memory reading workflow journal" } };
        journal_key = hit.key;
        cached_result = hit.result;
    }

    if (run.isAborted()) {
        const p = eng.newUnsettledPromise() catch return .{ .err = .{ .message = "Out of memory" } };
        return .{ .ok = p };
    }

    const pair = eng.newPromise() catch return .{ .err = .{ .message = "Out of memory" } };
    const call = run.gpa.create(AgentCall) catch {
        var h = pair.handle;
        eng.freePromise(&h);
        eng.freeVal(pair.promise);
        return .{ .err = .{ .message = "Out of memory" } };
    };
    call.* = .{
        .run = run,
        .exec = exec,
        .promise = pair.handle,
        .request = request,
        .index = index,
        .label = label,
        .requested_agent_type = requested_agent_type,
        .phase_index = agent_phase_index,
        .phase_title = agent_phase_title,
        .started_mono_ms = started_mono,
        .started_wall_ms = started_wall,
        .retry_policy = retry_policy,
        .journal_key = journal_key,
    };
    run.agent_calls.append(run.gpa, call) catch {
        eng.freePromise(&call.promise);
        eng.freeVal(pair.promise);
        run.gpa.destroy(call);
        return .{ .err = .{ .message = "Out of memory" } };
    };

    emitAgentProgress(call, .{
        .state = .start,
        .prompt_preview = sliceUtf8Prefix(request.prompt, 200),
        .started_at = started_wall,
        .attempt = 1,
        .max_attempts = initial_display_max,
    });

    // Skip requested explicitly.
    if (request.skip) {
        if (call.journal_key) |k| {
            if (run.journal) |j| if (j.append_event) |ae| {
                ae(j.ctx, k, .{
                    .kind = .skipped,
                    .attempt = 0,
                    .max_attempts = initial_display_max,
                    .reason = .user_skip,
                }, null);
            };
        }
        emitAgentProgress(call, .{
            .state = .skipped,
            .skipped = true,
            .result_preview = request.skip_reason orelse "Skipped",
            .duration_ms = @max(@as(i64, 0), run.nowMonoMs() - started_mono),
        });
        _ = eng.resolvePromiseNested(a, &call.promise, eng.newNull()) catch {};
        return .{ .ok = pair.promise };
    }

    // Cached journal hit.
    if (cached_result) |cached| {
        if (request.schema) |schema| {
            if (validateStructured(run, a, schema, cached.structured) catch null) |val_err| {
                const msg = std.fmt.allocPrint(a, "agent structured output does not match schema: {s}", .{val_err}) catch "agent structured output does not match schema";
                _ = eng.rejectPromiseNested(a, &call.promise, .{
                    .name = "WorkflowStructuredOutputInvalidError",
                    .message = msg,
                }) catch {};
                return .{ .ok = pair.promise };
            }
        }
        var paths_buf: [1][]const u8 = undefined;
        const paths_slice: []const []const u8 = if (cached.transcript_path) |tp| blk: {
            paths_buf[0] = tp;
            break :blk paths_buf[0..1];
        } else &.{};
        emitAgentProgress(call, .{
            .agent_id = cached.agent_id,
            .agent_type = cached.agent_type orelse requested_agent_type,
            .state = .done,
            .cached = true,
            .result_preview = resultPreview(a, cached),
            .output_path = cached.output_path,
            .transcript_path = cached.transcript_path,
            .attempt_transcript_paths = paths_slice,
            .tokens = cached.tokens,
            .tool_calls = cached.tool_calls,
            .duration_ms = @max(@as(i64, 0), run.nowMonoMs() - started_mono),
        });
        const ret_val = agentReturnJsVal(eng, cached, request.schema != null) catch {
            _ = eng.rejectPromiseNested(a, &call.promise, .{ .message = "Out of memory converting cached agent result" }) catch {};
            return .{ .ok = pair.promise };
        };
        defer eng.freeVal(ret_val);
        _ = eng.resolvePromiseNested(a, &call.promise, ret_val) catch {};
        return .{ .ok = pair.promise };
    }

    // Enqueue or start live execution through semaphore.
    run.enqueueAgentAttempt(call);
    return .{ .ok = pair.promise };
}

fn enqueueAgentAttempt(run: *WorkflowRun, call: *AgentCall) void {
    if (run.finished or run.isAborted()) return;
    if (run.semaphore_active < run.max_concurrency) {
        run.semaphore_active += 1;
        call.holding_semaphore = true;
        run.startAgentAttempt(call);
    } else {
        call.in_semaphore_queue = true;
        run.semaphore_queue.append(run.gpa, call) catch {
            call.in_semaphore_queue = false;
            run.finishAgentError(call, .{ .kind = .generic, .message = "Out of memory queuing agent" });
        };
    }
}

fn releaseSemaphoreSlot(run: *WorkflowRun, call: *AgentCall) void {
    if (!call.holding_semaphore) return;
    call.holding_semaphore = false;
    run.semaphore_active -|= 1;
    while (run.semaphore_queue.items.len > 0 and run.semaphore_active < run.max_concurrency) {
        const next = run.semaphore_queue.orderedRemove(0);
        next.in_semaphore_queue = false;
        if (run.finished or run.isAborted()) return;
        run.semaphore_active += 1;
        next.holding_semaphore = true;
        run.startAgentAttempt(next);
    }
}

fn startAgentAttempt(run: *WorkflowRun, call: *AgentCall) void {
    if (run.finished or run.isAborted()) {
        run.releaseSemaphoreSlot(call);
        return;
    }

    if (call.journal_key) |k| {
        if (run.journal) |j| {
            j.append_started(j.ctx, k, null);
            if (j.append_event) |ae| {
                ae(j.ctx, k, .{
                    .kind = .attempt_started,
                    .attempt = call.attempt,
                    .max_attempts = call.retry_policy.max_attempts,
                }, null);
            }
        }
    }

    if (run.isAborted()) {
        run.releaseSemaphoreSlot(call);
        return;
    }

    const attempt_id = run.next_attempt_id;
    run.next_attempt_id += 1;
    call.active_attempt_id = attempt_id;
    call.attempt_cancel = .{ .parent = run.cancel };
    call.clearInFlightTools();
    call.last_query_progress_ms = 0;

    call.stall_timeout_ms = if (call.request.stall_ms_explicit)
        call.request.stall_ms
    else
        run.default_stall_ms;

    if (call.stall_timeout_ms != null) {
        scheduleStallTimer(call);
    }

    const invoker = run.invoke_agent orelse {
        call.active_attempt_id = 0;
        call.clearStallTimer();
        run.releaseSemaphoreSlot(call);
        run.finishAgentError(call, .{ .kind = .generic, .message = "workflow agent() is not available" });
        return;
    };

    const handle: types.AgentHandle = .{
        .ctx = call,
        .attempt_id = attempt_id,
        .cancel = &call.attempt_cancel,
        .progress_fn = onAgentLiveProgress,
        .query_event_fn = onAgentQueryEvent,
        .complete_fn = onAgentAttemptComplete,
    };

    invoker.func(invoker.ctx, .{
        .request = call.request,
        .index = call.index,
        .label = call.label,
        .attempt = call.attempt,
        .phase_index = call.phase_index,
        .phase_title = call.phase_title,
    }, handle);
}

fn scheduleStallTimer(call: *AgentCall) void {
    const run = call.run;
    if (call.active_attempt_id == 0 or call.in_flight_tool_ids.count() > 0) return;
    const timeout_ms = call.stall_timeout_ms orelse return;
    call.clearStallTimer();
    call.stall_timer_id = run.schedAfter(timeout_ms, onStallTimerFired, call) catch null;
}

fn onStallTimerFired(ctx: ?*anyopaque) void {
    const call: *AgentCall = @ptrCast(@alignCast(ctx.?));
    const run = call.run;
    call.stall_timer_id = null;
    if (call.active_attempt_id == 0 or run.finished or run.checkAbort()) return;
    const timeout_ms = call.stall_timeout_ms orelse return;

    call.active_attempt_id = 0;
    call.attempt_cancel.set();
    call.clearInFlightTools();
    run.releaseSemaphoreSlot(call);

    const a = run.arena.allocator();
    const msg = std.fmt.allocPrint(a, "workflow agent stalled after {d}ms without completing", .{timeout_ms}) catch
        "workflow agent stalled without completing";
    run.handleAttemptFailure(call, .{ .kind = .stalled, .message = msg });
}

fn onAgentLiveProgress(ctx: ?*anyopaque, attempt_id: u64, progress: types.AgentLiveProgress) void {
    const call: *AgentCall = @ptrCast(@alignCast(ctx.?));
    const run = call.run;
    if (call.active_attempt_id == 0 or call.active_attempt_id != attempt_id) return;
    if (run.finished or run.isAborted()) return;

    // UI progress intentionally does NOT refresh the stall timer (matches QC).
    emitAgentProgress(call, .{
        .state = .progress,
        .prompt_preview = sliceUtf8Prefix(call.request.prompt, 200),
        .started_at = call.started_wall_ms,
        .duration_ms = @max(@as(i64, 0), run.nowMonoMs() - call.started_mono_ms),
        .attempt = call.attempt,
        .max_attempts = displayMaxAttempts(call.retry_policy, call.attempt, null),
        .last_tool_name = progress.last_tool_name,
        .last_tool_summary = progress.last_tool_summary,
        .recent_tool_activities = progress.recent_tool_activities,
        .tool_calls = progress.tool_calls,
        .last_progress_at = progress.last_progress_at orelse run.nowWallMs(),
    });
}

fn onAgentQueryEvent(ctx: ?*anyopaque, attempt_id: u64, event: types.QueryEvent) void {
    const call: *AgentCall = @ptrCast(@alignCast(ctx.?));
    const run = call.run;
    if (call.active_attempt_id == 0 or call.active_attempt_id != attempt_id) return;
    if (run.finished or run.isAborted()) return;
    const timeout_ms = call.stall_timeout_ms orelse return;

    // Mark query progress (throttled to min(timeout_ms * 0.1, 1000)).
    if (call.in_flight_tool_ids.count() == 0) {
        const refresh_interval: i64 = @intCast(@min(timeout_ms / 10, @as(u64, 1000)));
        const now = run.nowMonoMs();
        if (call.last_query_progress_ms == 0 or now - call.last_query_progress_ms >= refresh_interval) {
            call.last_query_progress_ms = now;
            scheduleStallTimer(call);
        }
    }

    switch (event) {
        .activity => {},
        .assistant_tool_uses => |ids| {
            if (ids.len > 0) {
                const a = run.arena.allocator();
                for (ids) |id| {
                    const dup = a.dupe(u8, id) catch continue;
                    call.in_flight_tool_ids.put(run.gpa, dup, {}) catch {};
                }
                call.clearStallTimer();
            }
        },
        .user_tool_results => |ids| {
            for (ids) |id| {
                _ = call.in_flight_tool_ids.remove(id);
            }
            if (ids.len > 0 and call.in_flight_tool_ids.count() == 0 and call.stall_timer_id == null) {
                scheduleStallTimer(call);
            }
        },
    }
}

fn onAgentAttemptComplete(ctx: ?*anyopaque, attempt_id: u64, outcome: types.AgentOutcome) void {
    const call: *AgentCall = @ptrCast(@alignCast(ctx.?));
    const run = call.run;
    // Ignore stale/late completions after stall, retry, or abort.
    if (call.active_attempt_id == 0 or call.active_attempt_id != attempt_id) return;
    call.active_attempt_id = 0;
    call.clearStallTimer();
    call.clearInFlightTools();
    run.releaseSemaphoreSlot(call);

    if (run.finished or run.checkAbort()) return;

    const a = run.arena.allocator();
    switch (outcome) {
        .skipped => {
            if (call.journal_key) |k| {
                if (run.journal) |j| if (j.append_event) |ae| {
                    ae(j.ctx, k, .{
                        .kind = .skipped,
                        .attempt = call.attempt,
                        .max_attempts = call.retry_policy.max_attempts,
                        .reason = .user_skip,
                    }, null);
                };
            }
            emitAgentProgress(call, .{
                .state = .skipped,
                .skipped = true,
                .result_preview = "Skipped",
                .attempt_transcript_paths = call.attempt_transcript_paths.items,
                .duration_ms = @max(@as(i64, 0), run.nowMonoMs() - call.started_mono_ms),
                .attempt = call.attempt,
                .max_attempts = displayMaxAttempts(call.retry_policy, call.attempt, null),
            });
            run.resolveAgentPromiseWithNull(call);
            return;
        },
        .user_retry => {
            run.handleAttemptFailure(call, .{
                .kind = .user_retry,
                .message = "workflow agent retry requested by user",
            });
            return;
        },
        .err => |msg| {
            const dup = a.dupe(u8, msg) catch msg;
            run.handleAttemptFailure(call, .{ .kind = .generic, .message = dup });
            return;
        },
        .result => |res_in| {
            var res = res_in;
            if (res.transcript_path) |tp| {
                appendUniqueString(run.gpa, a, &call.attempt_transcript_paths, tp) catch {};
            }
            if (res.state == .@"error") {
                if (res.api_error) |api_err| {
                    const dup = a.dupe(u8, api_err) catch api_err;
                    run.handleAttemptFailure(call, .{ .kind = .api_error, .message = dup });
                } else {
                    const msg = if (res.content.len > 0) res.content else "workflow agent failed";
                    const dup = a.dupe(u8, msg) catch msg;
                    run.handleAttemptFailure(call, .{ .kind = .generic, .message = dup });
                }
                return;
            }
            if (call.request.schema) |schema| {
                if (validateStructured(run, a, schema, res.structured) catch null) |val_err| {
                    const msg = std.fmt.allocPrint(a, "agent structured output does not match schema: {s}", .{val_err}) catch
                        "agent structured output does not match schema";
                    run.handleAttemptFailure(call, .{ .kind = .structured_invalid, .message = msg });
                    return;
                }
            }
            res.attempts = call.attempt;
            if (call.journal_key) |k| {
                if (run.journal) |j| {
                    j.append_result(j.ctx, k, res, res.agent_id);
                }
            }
            emitAgentProgress(call, .{
                .agent_id = res.agent_id,
                .agent_type = res.agent_type orelse call.requested_agent_type,
                .state = if (res.state == .backgrounded) .progress else .done,
                .result_preview = resultPreview(a, res),
                .output_path = res.output_path,
                .transcript_path = res.transcript_path,
                .attempt_transcript_paths = call.attempt_transcript_paths.items,
                .tokens = res.tokens,
                .tool_calls = res.tool_calls,
                .duration_ms = @max(@as(i64, 0), run.nowMonoMs() - call.started_mono_ms),
                .attempt = call.attempt,
                .max_attempts = displayMaxAttempts(call.retry_policy, call.attempt, null),
            });
            run.resolveAgentPromiseWithResult(call, res);
        },
    }
}

fn handleAttemptFailure(run: *WorkflowRun, call: *AgentCall, err: AttemptError) void {
    call.attempt_cancel.set();
    if (run.finished or run.checkAbort()) return;

    const should_retry = switch (err.kind) {
        .stalled => call.attempt <= call.retry_policy.stall_retries,
        .user_retry => call.attempt <= types.max_agent_retries,
        .generic, .api_error, .structured_invalid => call.attempt <= call.retry_policy.explicit_retries,
    };

    const disp_max = displayMaxAttempts(call.retry_policy, call.attempt, err.kind);
    const reason: types.JournalEventReason = switch (err.kind) {
        .stalled => .stalled,
        .user_retry => .user_retry,
        else => .@"error",
    };

    if (should_retry) {
        if (call.journal_key) |k| {
            if (run.journal) |j| if (j.append_event) |ae| {
                ae(j.ctx, k, .{
                    .kind = .retry,
                    .attempt = call.attempt,
                    .max_attempts = disp_max,
                    .reason = reason,
                    .error_message = err.message,
                }, null);
            };
        }
        emitAgentProgress(call, .{
            .state = .retry,
            .error_message = err.message,
            .attempt_transcript_paths = call.attempt_transcript_paths.items,
            .duration_ms = @max(@as(i64, 0), run.nowMonoMs() - call.started_mono_ms),
            .attempt = call.attempt,
            .max_attempts = disp_max,
        });
        call.attempt += 1;
        run.enqueueAgentAttempt(call);
        return;
    }

    run.finishAgentError(call, err);
}

fn finishAgentError(run: *WorkflowRun, call: *AgentCall, err: AttemptError) void {
    const a = run.arena.allocator();
    const failure_msg = std.fmt.allocPrint(a, "agent[{d}] {s} failed: {s}", .{ call.index, call.label, err.message }) catch err.message;
    run.recordFailure(failure_msg) catch {};

    const disp_max = displayMaxAttempts(call.retry_policy, call.attempt, err.kind);
    const reason: types.JournalEventReason = switch (err.kind) {
        .stalled => .stalled,
        .user_retry => .user_retry,
        else => .@"error",
    };
    if (call.journal_key) |k| {
        if (run.journal) |j| if (j.append_event) |ae| {
            ae(j.ctx, k, .{
                .kind = .@"error",
                .attempt = call.attempt,
                .max_attempts = disp_max,
                .reason = reason,
                .error_message = err.message,
            }, null);
        };
    }
    emitAgentProgress(call, .{
        .state = .@"error",
        .error_message = err.message,
        .attempt_transcript_paths = call.attempt_transcript_paths.items,
        .duration_ms = @max(@as(i64, 0), run.nowMonoMs() - call.started_mono_ms),
        .attempt = call.attempt,
        .max_attempts = disp_max,
    });

    // API errors degrade to `null` instead of throwing (matches QC lines 572-574).
    if (err.kind == .api_error) {
        run.resolveAgentPromiseWithNull(call);
        return;
    }

    const err_name: []const u8 = switch (err.kind) {
        .stalled => "WorkflowAgentStallError",
        .user_retry => "WorkflowAgentUserRetryError",
        .structured_invalid => "WorkflowStructuredOutputInvalidError",
        .api_error => "WorkflowAgentApiError",
        .generic => "Error",
    };
    const eng = call.exec.engine orelse return;
    const rej_err = if (call.exec.in_js_depth > 0)
        eng.rejectPromiseNested(a, &call.promise, .{ .name = err_name, .message = err.message }) catch null
    else
        eng.rejectPromise(a, &call.promise, .{ .name = err_name, .message = err.message }) catch null;
    if (rej_err) |e| {
        run.onScriptExecFailed(call.exec, e);
        return;
    }
    run.drainExec(call.exec);
}

fn resolveAgentPromiseWithNull(run: *WorkflowRun, call: *AgentCall) void {
    const eng = call.exec.engine orelse return;
    const a = run.arena.allocator();
    const res_err = if (call.exec.in_js_depth > 0)
        eng.resolvePromiseNested(a, &call.promise, eng.newNull()) catch null
    else
        eng.resolvePromise(a, &call.promise, eng.newNull()) catch null;
    if (res_err) |e| {
        run.onScriptExecFailed(call.exec, e);
        return;
    }
    run.drainExec(call.exec);
}

fn resolveAgentPromiseWithResult(run: *WorkflowRun, call: *AgentCall, res: types.AgentResult) void {
    const eng = call.exec.engine orelse return;
    const a = run.arena.allocator();
    const res_err = blk: {
        const ret = agentReturnJsVal(eng, res, call.request.schema != null) catch {
            const rej_err = if (call.exec.in_js_depth > 0)
                eng.rejectPromiseNested(a, &call.promise, .{ .message = "Out of memory converting agent result" }) catch null
            else
                eng.rejectPromise(a, &call.promise, .{ .message = "Out of memory converting agent result" }) catch null;
            if (rej_err) |e| run.onScriptExecFailed(call.exec, e);
            return;
        };
        defer eng.freeVal(ret);
        break :blk if (call.exec.in_js_depth > 0)
            eng.resolvePromiseNested(a, &call.promise, ret) catch null
        else
            eng.resolvePromise(a, &call.promise, ret) catch null;
    };
    if (res_err) |e| {
        run.onScriptExecFailed(call.exec, e);
        return;
    }
    run.drainExec(call.exec);
}

fn agentReturnJsVal(eng: *Engine, res: types.AgentResult, has_schema: bool) error{ OutOfMemory, TooDeep }!Engine.Val {
    if (!has_schema) {
        return eng.newString(res.content);
    }
    if (res.structured) |sv| {
        return eng.fromJson(sv);
    }
    return eng.newUndefined();
}

// ---- workflow() child execution ---------------------------------------------

fn hostWorkflow(eng: *Engine, ctx: ?*anyopaque, args: []const Engine.Val) Engine.HostResult {
    const exec: *ScriptExec = @ptrCast(@alignCast(ctx.?));
    const run = exec.run;
    const a = run.arena.allocator();

    if (run.isAborted()) {
        const p = eng.newUnsettledPromise() catch return .{ .err = .{ .message = "Out of memory" } };
        return .{ .ok = p };
    }
    if (exec.depth > run.root_depth) {
        return .{ .err = .{
            .name = "WorkflowNestedInvalidError",
            .message = "workflow() nesting is limited to one child level",
        } };
    }
    const resolver = run.resolve_workflow orelse {
        return .{ .err = .{ .message = "workflow() is not available" } };
    };

    const input_val = if (args.len > 0) args[0] else eng.newUndefined();
    const args_val = if (args.len > 1) args[1] else eng.newUndefined();
    const request = switch (parseChildRequest(eng, a, input_val, args_val) catch
        return .{ .err = .{ .message = "Out of memory parsing workflow() arguments" } })
    {
        .ok => |req| req,
        .err => |e| return .{ .err = e },
    };

    const pair = eng.newPromise() catch return .{ .err = .{ .message = "Out of memory" } };
    const rc = run.gpa.create(ResolveCall) catch {
        var h = pair.handle;
        eng.freePromise(&h);
        eng.freeVal(pair.promise);
        return .{ .err = .{ .message = "Out of memory" } };
    };
    const rid = run.next_resolve_id;
    run.next_resolve_id += 1;
    rc.* = .{
        .run = run,
        .exec = exec,
        .promise = pair.handle,
        .request = request,
        .depth = exec.depth,
        .active_resolve_id = rid,
    };
    run.resolve_calls.append(run.gpa, rc) catch {
        eng.freePromise(&rc.promise);
        eng.freeVal(pair.promise);
        run.gpa.destroy(rc);
        return .{ .err = .{ .message = "Out of memory" } };
    };

    resolver.func(resolver.ctx, request, .{
        .ctx = rc,
        .resolve_id = rid,
        .complete_fn = onResolveWorkflowComplete,
    });
    return .{ .ok = pair.promise };
}

fn onResolveWorkflowComplete(ctx: ?*anyopaque, resolve_id: u64, outcome: types.ResolveOutcome) void {
    const rc: *ResolveCall = @ptrCast(@alignCast(ctx.?));
    const run = rc.run;
    if (rc.active_resolve_id == 0 or rc.active_resolve_id != resolve_id) return;
    rc.active_resolve_id = 0;

    if (run.finished or run.checkAbort()) return;

    const a = run.arena.allocator();
    switch (outcome) {
        .err => |msg| {
            const peng = rc.exec.engine orelse return;
            const dup = a.dupe(u8, msg) catch msg;
            const rej_err = if (rc.exec.in_js_depth > 0)
                peng.rejectPromiseNested(a, &rc.promise, .{ .message = dup }) catch null
            else
                peng.rejectPromise(a, &rc.promise, .{ .message = dup }) catch null;
            if (rej_err) |e| {
                run.onScriptExecFailed(rc.exec, e);
                return;
            }
            run.drainExec(rc.exec);
        },
        .ok => |child| {
            const child_phase_title = child.meta.title orelse child.meta.name;
            const prev_idx = run.current_phase_index;
            const prev_title = run.current_phase_title;
            const child_idx = run.resolvePhase(child_phase_title, .child) catch null;
            run.current_phase_title = child_phase_title;
            run.current_phase_index = child_idx;

            var seed_titles: std.ArrayList([]const u8) = .empty;
            for (child.meta.phases) |p| seed_titles.append(a, p.title) catch {};

            // Transfer promise ownership to the child ScriptExec so teardown frees it once.
            const transferred = rc.promise;
            rc.promise.settled = true;

            run.startScriptExec(
                child.script_body,
                rc.request.args,
                rc.depth + 1,
                seed_titles.items,
                rc.exec,
                transferred,
                true,
                prev_idx,
                prev_title,
            ) catch |err| {
                run.current_phase_index = prev_idx;
                run.current_phase_title = prev_title;
                if (rc.exec.engine) |peng| {
                    var p = transferred;
                    const rej_err = if (rc.exec.in_js_depth > 0)
                        peng.rejectPromiseNested(a, &p, .{ .message = @errorName(err) }) catch null
                    else
                        peng.rejectPromise(a, &p, .{ .message = @errorName(err) }) catch null;
                    if (rej_err) |e| {
                        run.onScriptExecFailed(rc.exec, e);
                        return;
                    }
                    run.drainExec(rc.exec);
                }
            };
        },
    }
}

// ---- argument parsing helpers -----------------------------------------------

const ParsedAgentReq = union(enum) {
    ok: types.AgentRequest,
    err: Engine.HostError,
};

fn parseAgentRequest(
    eng: *Engine,
    arena: Allocator,
    input: Engine.Val,
    opts: Engine.Val,
) Allocator.Error!ParsedAgentReq {
    var obj_val: ?Engine.Val = null;
    var prompt_override: ?[]const u8 = null;

    if (eng.isString(input)) {
        prompt_override = try eng.toOwnedString(arena, input);
        if (!eng.isUndefined(opts)) {
            if (!eng.isObject(opts) or eng.isNull(opts) or eng.isArray(opts)) {
                return .{ .err = .{ .kind = .type_error, .message = "agent(prompt, opts) opts must be an object" } };
            }
            obj_val = opts;
        }
    } else {
        if (!eng.isObject(input) or eng.isNull(input) or eng.isArray(input)) {
            return .{ .err = .{ .kind = .type_error, .message = "agent() expects an object or prompt string" } };
        }
        if (!eng.isUndefined(opts)) {
            return .{ .err = .{ .kind = .type_error, .message = "agent({ ... }) does not accept a second argument" } };
        }
        obj_val = input;
    }

    var req: types.AgentRequest = .{ .prompt = prompt_override orelse "" };

    if (obj_val) |obj| {
        if (prompt_override == null) {
            const p = eng.getProp(obj, "prompt");
            defer eng.freeVal(p);
            if (try eng.toStringExact(arena, p)) |s| req.prompt = s;
        }
        req.agent_type = try getOptionalStr(eng, arena, obj, "agentType");
        req.type = try getOptionalStr(eng, arena, obj, "type");
        req.subagent_type = try getOptionalStr(eng, arena, obj, "subagent_type");
        req.description = try getOptionalStr(eng, arena, obj, "description");
        req.label = try getOptionalStr(eng, arena, obj, "label");
        req.name = try getOptionalStr(eng, arena, obj, "name");
        req.team_name = try getOptionalStr(eng, arena, obj, "teamName");
        req.cwd = try getOptionalStr(eng, arena, obj, "cwd");
        req.model = try getOptionalStr(eng, arena, obj, "model");
        req.skip_reason = try getOptionalStr(eng, arena, obj, "skipReason");

        const phase_v = eng.getProp(obj, "phase");
        defer eng.freeVal(phase_v);
        if (!eng.isNullOrUndefined(phase_v)) {
            req.phase = try eng.toOwnedString(arena, phase_v);
        }

        if (try getOptionalStr(eng, arena, obj, "isolation")) |iso| {
            req.isolation = types.Isolation.parse(iso);
        }
        if (try getOptionalStr(eng, arena, obj, "effort")) |eff| {
            req.effort = types.AgentEffort.parse(eff);
        }

        const skip_v = eng.getProp(obj, "skip");
        defer eng.freeVal(skip_v);
        if (eng.isBool(skip_v) and eng.toBool(skip_v)) {
            req.skip = true;
        }

        const retries_v = eng.getProp(obj, "retries");
        defer eng.freeVal(retries_v);
        if (eng.isNumber(retries_v)) {
            if (eng.toFloat64(retries_v)) |d| {
                if (std.math.isFinite(d)) {
                    const clamped = std.math.clamp(@floor(d), 0.0, @as(f64, @floatFromInt(types.max_agent_retries)));
                    req.retries = @intFromFloat(clamped);
                }
            }
        }

        const stall_v = eng.getProp(obj, "stallMs");
        defer eng.freeVal(stall_v);
        if (!eng.isNullOrUndefined(stall_v)) {
            req.stall_ms_explicit = true;
            if (eng.isNumber(stall_v)) {
                if (eng.toFloat64(stall_v)) |d| {
                    if (std.math.isFinite(d)) {
                        const floored = @floor(d);
                        if (floored > 0) {
                            req.stall_ms = @intFromFloat(@min(floored, @as(f64, @floatFromInt(std.math.maxInt(u32)))));
                        }
                    }
                }
            }
        }

        const schema_v = eng.getProp(obj, "schema");
        defer eng.freeVal(schema_v);
        if (!eng.isNullOrUndefined(schema_v)) {
            const conv = eng.toJson(arena, schema_v) catch {
                return .{ .err = .{ .kind = .type_error, .message = "agent() schema must be a JSON-serializable value" } };
            };
            if (conv == .value) req.schema = conv.value;
        }

        // Normalize disallowedTools and bashCommandClamp matching QC.
        const dis_v = eng.getProp(obj, "disallowedTools");
        defer eng.freeVal(dis_v);
        var dis_json: ?json.Value = null;
        if (!eng.isUndefined(dis_v)) {
            const conv = eng.toJson(arena, dis_v) catch {
                return .{ .err = .{ .kind = .type_error, .message = "agent() opts.disallowedTools must be an array of non-empty strings without surrounding whitespace. Spawn refused." } };
            };
            dis_json = switch (conv) {
                .undefined => .null,
                .value => |v| v,
            };
        }
        const clamp_v = eng.getProp(obj, "bashCommandClamp");
        defer eng.freeVal(clamp_v);
        var clamp_json: ?json.Value = null;
        if (!eng.isUndefined(clamp_v)) {
            const conv = eng.toJson(arena, clamp_v) catch {
                return .{ .err = .{ .kind = .type_error, .message = "agent() opts.bashCommandClamp must be an array of non-empty strings without surrounding whitespace. Spawn refused." } };
            };
            clamp_json = switch (conv) {
                .undefined => .null,
                .value => |v| v,
            };
        }
        switch (try types.normalizeAgentToolConstraints(arena, dis_json, clamp_json)) {
            .ok => |nc| {
                req.disallowed_tools = nc.disallowed_tools;
                req.bash_command_clamp = nc.bash_command_clamp;
            },
            .type_error => |msg| return .{ .err = .{ .kind = .type_error, .message = msg } },
        }
    }

    return .{ .ok = req };
}

const ParsedChildReq = union(enum) {
    ok: types.ChildRequest,
    err: Engine.HostError,
};

fn parseChildRequest(
    eng: *Engine,
    arena: Allocator,
    input: Engine.Val,
    args_val: Engine.Val,
) Allocator.Error!ParsedChildReq {
    if (eng.isString(input)) {
        const name = try eng.toOwnedString(arena, input);
        if (std.mem.trim(u8, name, " \t\r\n").len == 0) {
            return .{ .err = .{ .kind = .type_error, .message = "workflow() requires a non-empty workflow name" } };
        }
        const conv_args = eng.toJson(arena, args_val) catch {
            return .{ .err = .{ .kind = .type_error, .message = "workflow() args must be JSON-serializable" } };
        };
        return .{ .ok = .{ .name = name, .args = conv_args } };
    }
    if (!eng.isObject(input) or eng.isNull(input) or eng.isArray(input)) {
        return .{ .err = .{ .kind = .type_error, .message = "workflow() expects a workflow name or { scriptPath }" } };
    }
    const name = try getOptionalStr(eng, arena, input, "name");
    const script_path = try getOptionalStr(eng, arena, input, "scriptPath");
    const has_name = name != null and name.?.len > 0;
    const has_path = script_path != null and script_path.?.len > 0;

    const obj_args_v = eng.getProp(input, "args");
    defer eng.freeVal(obj_args_v);
    if (!eng.isUndefined(args_val) and !eng.isUndefined(obj_args_v)) {
        return .{ .err = .{ .kind = .type_error, .message = "workflow({ ... }) cannot combine object args with a second args parameter" } };
    }
    if (!has_name and !has_path) {
        return .{ .err = .{ .kind = .type_error, .message = "workflow() requires name or scriptPath" } };
    }
    if (has_name and has_path) {
        return .{ .err = .{ .kind = .type_error, .message = "workflow() accepts name or scriptPath, not both" } };
    }

    const chosen_args_v = if (eng.isUndefined(obj_args_v)) args_val else obj_args_v;
    const conv_args = eng.toJson(arena, chosen_args_v) catch {
        return .{ .err = .{ .kind = .type_error, .message = "workflow() args must be JSON-serializable" } };
    };
    return .{ .ok = .{
        .name = if (has_name) name else null,
        .script_path = if (has_path) script_path else null,
        .args = conv_args,
    } };
}

fn getOptionalStr(eng: *Engine, arena: Allocator, obj: Engine.Val, name: [:0]const u8) Allocator.Error!?[]const u8 {
    const v = eng.getProp(obj, name);
    defer eng.freeVal(v);
    return try eng.toStringExact(arena, v);
}

// ---- retry, progress, schema, telemetry helpers -----------------------------

fn resolveRetryPolicy(req: types.AgentRequest) RetryPolicy {
    const explicit = req.retries orelse 0;
    return .{
        .explicit_retries = explicit,
        .stall_retries = types.max_agent_retries,
        .max_attempts = 1 + @max(explicit, types.max_agent_retries),
        .configured_max_attempts = if (explicit > 0) 1 + explicit else null,
    };
}

fn displayMaxAttempts(policy: RetryPolicy, attempt: u32, err_kind: ?AttemptErrorKind) ?u32 {
    if (err_kind == .user_retry) return policy.max_attempts;
    if (policy.configured_max_attempts) |cfg| {
        if (attempt <= cfg) return cfg;
    }
    if (attempt > 1) return policy.max_attempts;
    return null;
}

fn validateStructured(
    run: *WorkflowRun,
    arena: Allocator,
    schema: json.Value,
    structured: ?json.Value,
) Allocator.Error!?[]const u8 {
    if (run.validate_value) |vv| {
        return vv.func(vv.ctx, arena, schema, structured);
    }
    // Minimal built-in fallback when no external JSON Schema validator (part B)
    // is supplied: ensures structured output is present when a schema is given.
    const val = structured orelse return "value must be defined";
    const want = json.str(schema, "type");
    if (want.len > 0) {
        const matches = switch (val) {
            .object => std.mem.eql(u8, want, "object"),
            .array => std.mem.eql(u8, want, "array"),
            .string => std.mem.eql(u8, want, "string"),
            .bool => std.mem.eql(u8, want, "boolean"),
            .integer => std.mem.eql(u8, want, "integer") or std.mem.eql(u8, want, "number"),
            .float, .number_string => std.mem.eql(u8, want, "number"),
            .null => std.mem.eql(u8, want, "null"),
        };
        if (!matches) return try std.fmt.allocPrint(arena, "must be {s}", .{want});
    }
    if (val == .object) {
        for (json.arr(schema, "required")) |req| {
            if (req == .string and val.object.get(req.string) == null) {
                return try std.fmt.allocPrint(arena, "must have required property '{s}'", .{req.string});
            }
        }
        if (json.get(schema, "properties")) |props| if (props == .object) {
            if (!json.boolOr(schema, "additionalProperties", true)) {
                for (val.object.keys()) |k| {
                    if (props.object.get(k) == null) {
                        return try std.fmt.allocPrint(arena, "must NOT have additional property '{s}'", .{k});
                    }
                }
            }
            var it = props.object.iterator();
            while (it.next()) |e| {
                const sub = val.object.get(e.key_ptr.*) orelse continue;
                if (try validateStructured(run, arena, e.value_ptr.*, sub)) |sub_err| {
                    return try std.fmt.allocPrint(arena, "/{s} {s}", .{ e.key_ptr.*, sub_err });
                }
            }
        };
    }
    return null;
}

const AgentProgressFields = struct {
    state: types.AgentProgressState,
    agent_id: ?[]const u8 = null,
    agent_type: ?[]const u8 = null,
    cached: bool = false,
    skipped: bool = false,
    attempt: ?u32 = null,
    max_attempts: ?u32 = null,
    prompt_preview: ?[]const u8 = null,
    result_preview: ?[]const u8 = null,
    output_path: ?[]const u8 = null,
    transcript_path: ?[]const u8 = null,
    attempt_transcript_paths: []const []const u8 = &.{},
    error_message: ?[]const u8 = null,
    tokens: ?u64 = null,
    tool_calls: ?u64 = null,
    last_tool_name: ?[]const u8 = null,
    last_tool_summary: ?[]const u8 = null,
    recent_tool_activities: []const []const u8 = &.{},
    started_at: ?i64 = null,
    last_progress_at: ?i64 = null,
    duration_ms: ?i64 = null,
};

fn emitAgentProgress(call: *AgentCall, f: AgentProgressFields) void {
    call.run.emit(.{ .workflow_agent = .{
        .index = call.index,
        .label = call.label,
        .phase_index = call.phase_index,
        .phase_title = call.phase_title,
        .agent_id = f.agent_id,
        .agent_type = f.agent_type orelse call.requested_agent_type,
        .model = call.request.model,
        .effort = call.request.effort,
        .isolation = call.request.isolation,
        .state = f.state,
        .cached = f.cached,
        .skipped = f.skipped,
        .attempt = f.attempt,
        .max_attempts = f.max_attempts,
        .prompt = call.request.prompt,
        .journal_key = call.journal_key,
        .prompt_preview = f.prompt_preview,
        .result_preview = f.result_preview,
        .output_path = f.output_path,
        .transcript_path = f.transcript_path,
        .attempt_transcript_paths = f.attempt_transcript_paths,
        .error_message = f.error_message,
        .tokens = f.tokens,
        .tool_calls = f.tool_calls,
        .last_tool_name = f.last_tool_name,
        .last_tool_summary = f.last_tool_summary,
        .recent_tool_activities = f.recent_tool_activities,
        .started_at = f.started_at,
        .last_progress_at = f.last_progress_at,
        .duration_ms = f.duration_ms,
    } });
}

fn resultPreview(arena: Allocator, res: types.AgentResult) []const u8 {
    if (res.structured) |sv| {
        const s = json.stringify(arena, sv) catch "";
        return sliceUtf8Prefix(s, 500);
    }
    return sliceUtf8Prefix(res.content, 500);
}

fn sliceUtf8Prefix(s: []const u8, max_chars: usize) []const u8 {
    return util.truncateUtf16(s, max_chars);
}

fn appendUniqueString(gpa: Allocator, arena: Allocator, list: *std.ArrayList([]const u8), value: []const u8) Allocator.Error!void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, value)) return;
    }
    try list.append(gpa, try arena.dupe(u8, value));
}

fn classifyError(
    error_class: []const u8,
    code: ?[]const u8,
    origin_override: ?types.ErrorOrigin,
) types.ErrorTelemetry {
    const is_agent = std.mem.eql(u8, error_class, "WorkflowAgentApiError") or
        std.mem.eql(u8, error_class, "WorkflowAgentStallError") or
        std.mem.eql(u8, error_class, "WorkflowAgentUserRetryError") or
        std.mem.eql(u8, error_class, "WorkflowStructuredOutputInvalidError");

    const error_code: []const u8 = blk: {
        if (std.mem.eql(u8, error_class, "WorkflowAgentApiError")) break :blk "agent_api";
        if (std.mem.eql(u8, error_class, "WorkflowAgentStallError")) break :blk "agent_stalled";
        if (std.mem.eql(u8, error_class, "WorkflowAgentUserRetryError")) break :blk "agent_retry_exhausted";
        if (std.mem.eql(u8, error_class, "WorkflowStructuredOutputInvalidError")) break :blk "structured_output_invalid";
        if (std.mem.eql(u8, error_class, "WorkflowBudgetExceededError")) break :blk "budget_exceeded";
        if (std.mem.eql(u8, error_class, "WorkflowAgentLimitExceededError")) break :blk "agent_limit_exceeded";
        if (std.mem.eql(u8, error_class, "WorkflowNestedInvalidError")) break :blk "nested_workflow_invalid";
        if (std.mem.eql(u8, error_class, "SyntaxError")) break :blk "script_compile";
        if (code) |c| {
            if (std.mem.eql(u8, c, "EACCES") or std.mem.eql(u8, c, "ENOSPC") or std.mem.eql(u8, c, "EMFILE")) {
                break :blk c;
            }
        }
        if (origin_override == .workflow_storage) break :blk "journal_io";
        break :blk "script_runtime";
    };

    return .{
        .error_class = error_class,
        .error_code = error_code,
        .error_origin = origin_override orelse if (is_agent) .workflow_agent else .workflow_runtime,
    };
}
