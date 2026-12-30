//! The Agent tool: starts a child agent, runs it to its end and reports what
//! it found. Follows QC `agents/subagent-tool.ts` and `agents/run-agent.ts`.
//!
//!   refuse -> slot, model -> task -> worktree -> MCP servers
//!     -> scope and tools -> context (worker) -> skills -> SubagentStart
//!     -> Turn -> stop its commands -> transcript -> worktree -> record -> result
//!
//! Whatever happens after the task was registered goes through `Child.end`,
//! the only place that gives back what the agent holds.
//!
//! In the background the call is answered as soon as the agent has its output
//! file; the task table tells about the end. `background.zig` wakes agents that
//! ended, and `fork.zig` runs skills this way.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const ids = @import("../base/ids.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const providers = @import("../config/providers.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const Scope = @import("../runtime/Scope.zig");
const Turn = @import("../runtime/Turn.zig");
const Tasks = @import("../runtime/tasks.zig");
const Engine = @import("../permission/Engine.zig");
const Executor = @import("../tools/executor.zig").Executor;
const ToolHost = @import("../tools/Host.zig");
const Catalog = @import("../skills/Catalog.zig");
const listing = @import("../skills/listing.zig");
const McpManager = @import("../mcp/Manager.zig");
const mcp_tools = @import("../mcp/tools.zig");
const Sidechain = @import("../session/store.zig").Sidechain;
const Registry = @import("registry.zig");
const Definition = @import("definition.zig").Definition;
const builtin = @import("builtin.zig");
const toolset = @import("toolset.zig");
const model = @import("model.zig");
const prompt = @import("prompt.zig");
const compact = @import("compact.zig");
const instructions = @import("instructions.zig");
const jit_instructions = @import("jit_instructions.zig");
const language_mod = @import("language.zig");
const git_context = @import("git_context.zig");
const task_record = @import("task_record.zig");
const activity = @import("activity.zig");
const origin = @import("origin.zig");
const resume_session = @import("../session/resume.zig");
const HookEngine = @import("../hooks/Engine.zig");
const skill_body = @import("../skills/body.zig");
const mcp_config = @import("../mcp/config.zig");
const servers = @import("servers.zig");
const preload_mod = @import("preload.zig");
const home_mod = @import("home.zig");
const Home = home_mod.Home;
const Allocator = std.mem.Allocator;
const Runtime = c.Runtime;
const Block = types.Block;

pub const sessions_env = "QODER_ENABLE_AGENT_SESSIONS";
/// How long the end of an agent waits for its background commands.
const shell_limit_ms = 10_000;
const shell_poll_ms = 20;
/// How soon an agent that waits for its MCP servers notices an interrupt.
const watch_ms = 100;

const nothing_said = "Agent execution completed.";

/// What the agents of one session share. Main thread only.
pub const Agents = struct {
    rt: *Runtime,
    svc: *const c.Services,
    registry: *Registry,
    tools: *c.Registry,
    tasks: *Tasks,
    engine: *Engine,
    executor: *Executor,
    skills: *Catalog,
    skill_budget: listing.Budget = .{},
    mcp: *McpManager,
    hooks: *HookEngine,
    /// Fills in the skills that agents start with.
    skill_body: *const skill_body.Host,
    homes: home_mod.Homes,
    /// For the MCP servers in definitions.
    server_env: servers.Env,
    catalog: providers.Catalog,
    env: *const std.process.Environ.Map,
    /// null keeps the conversations of agents in memory only.
    data: ?DataPaths,
    recorder: task_record.Recorder,
    home: []const u8,
    version: []const u8,
    limits: toolset.Limits,
    compaction: compact.Limits = .{},
    /// Normalized preferred reply language from `settings.language`.
    language: ?[]const u8 = null,
    /// False with `QODER_ENABLE_AGENT_SESSIONS=0`: nobody asks for the
    /// background then.
    sessions: bool = true,
    /// There is a SendMessage tool.
    messages: bool = false,
    /// True with `QODER_SIMPLE_SYSTEM_PROMPT=1`/`true`.
    lean: bool = false,
    /// Cached base description and dynamic metadata from `tool()`.
    spec_base: []const u8 = "",
    spec_dynamic: ToolHost.DynamicDesc = .{},
    include_partial: bool = false,
    /// `--forward-subagent-text`
    forward_text: bool = false,
    /// Where instructions are, for a session that did not load them.
    instruction_files: struct {
        user_root: []const u8,
        cwd: []const u8,
        agents_md_excludes: []const []const u8 = &.{},
        config_dir_name: []const u8 = ".qoder",
        user: bool = true,
        project: bool = true,
    },
    /// AGENTS.md as the main conversation got it.
    shared_instructions: ?[]const u8 = null,
    has_instructions: bool = false,
    /// Session-shared JIT instruction tracker (each subagent keeps its own `Cursor`).
    jit_rules: ?*jit_instructions.Tracker = null,
    /// For stderr.
    warn: struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void },
    /// Gets what an agent used, once, when it ends.
    used: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, *const c.UsageByModel) void } = null,
    /// Hears about the end of every agent, after everybody else.
    ended: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, *const Ended) void } = null,
    warned: std.StringHashMapUnmanaged(void) = .empty,

    /// No agent may be running.
    pub fn deinit(s: *Agents) void {
        var it = s.warned.keyIterator();
        while (it.next()) |k| s.rt.gpa.free(k.*);
        s.warned.deinit(s.rt.gpa);
        s.homes.deinit();
        s.recorder.deinit();
    }

    /// The main conversation read them. `text` must outlive the session.
    pub fn shareInstructions(s: *Agents, text: ?[]const u8) void {
        s.shared_instructions = text;
        s.has_instructions = true;
    }

    fn specEntryName(s: *const Agents) []const u8 {
        if (s.lean) return if (s.sessions) "Agent lean" else "Agent lean without sessions";
        return if (s.sessions) "Agent" else "Agent without sessions";
    }

    pub fn tool(s: *Agents, arena: Allocator) Allocator.Error!c.Tool {
        const entry = try ToolHost.entryByName(arena, s.specEntryName());
        var spec = entry.spec;
        spec.name = "Agent";
        s.spec_base = spec.description;
        s.spec_dynamic = entry.dynamic;
        return .{ .ptr = s, .spec = spec, .vtable = &vtable };
    }

    /// The agents that the conversation of `scope` can start, or what changed.
    pub fn reminder(s: *Agents, a: Allocator, scope: *const c.Scope) Allocator.Error!?[]const u8 {
        return s.registry.reminder(a, scope.agent_id, scope.tools, try s.engine.deniedAgents(a));
    }

    /// For `homes`.
    pub fn warnText(ptr: *anyopaque, text: []const u8) void {
        of(ptr).warnOnce("{s}", .{text});
    }

    fn warnOnce(s: *Agents, comptime fmt: []const u8, args: anytype) void {
        const gpa = s.rt.gpa;
        const text = std.fmt.allocPrint(gpa, fmt, args) catch return;
        if (s.warned.contains(text)) return gpa.free(text);
        s.warned.put(gpa, text, {}) catch return gpa.free(text);
        s.warn.func(s.warn.ptr, text);
    }

    /// From what the parent has now. `private` are tools of its own servers,
    /// `named` the keys of servers of the session that it asked for.
    pub fn toolsFor(s: *Agents, a: Allocator, d: *const Definition, parent: *const c.Scope, background: bool, private: []const []const u8, named: []const []const u8) Allocator.Error!toolset.Built {
        return s.toolsForWithExtras(a, d, parent, background, private, named, &.{}, &.{});
    }

    pub fn toolsForWithExtras(
        s: *Agents,
        a: Allocator,
        d: *const Definition,
        parent: *const c.Scope,
        background: bool,
        private: []const []const u8,
        named: []const []const u8,
        extra_names: []const []const u8,
        extra_disallowed: []const []const u8,
    ) Allocator.Error!toolset.Built {
        var allowed_private: std.ArrayList([]const u8) = .empty;
        for (private) |name| {
            const lookup = if (s.tools.find(name)) |t| (if (mcp_tools.bound(t)) |x| x.qualified else name) else name;
            if ((try s.engine.hiddenTools(a, &.{lookup})).len == 0) try allowed_private.append(a, name);
        }
        return toolset.build(a, .{
            .private = allowed_private.items,
            .servers = named,
            .extra_names = extra_names,
            .extra_disallowed = extra_disallowed,
            .definition = d,
            .parent = parent.tools,
            .registry = s.tools,
            .depth = parent.depth + 1,
            .max_depth = s.limits.depth,
            .background = background,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotPrivate => return .{ .bad = "The tools of its MCP servers belong to somebody else." },
        };
    }
};

// ---- the tool ---------------------------------------------------------------

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .refuse = refuse,
    .permission_target = target,
    .run = run,
    .describe = describe,
};

fn describe(ptr: *anyopaque, a: Allocator, view: *const c.ToolView) Allocator.Error![]const u8 {
    const s = of(ptr);
    if (s.spec_dynamic.empty) |empty| {
        const denied = try s.engine.deniedAgents(a);
        const has_fresh = for (s.registry.active.values()) |d| {
            if (try Registry.refusal(a, d, view, denied) == null) break true;
        } else false;
        if (!has_fresh) return empty;
    }
    return ToolHost.renderDynamic(a, s.spec_base, s.spec_dynamic, view, false);
}

fn of(ptr: *anyopaque) *Agents {
    return @ptrCast(@alignCast(ptr));
}

/// The tools of the agent are checked one by one.
fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    // In order, so that at the limit the last ones are refused.
    return .{ .read_only = true, .concurrency_safe = true, .unlimited = true, .ordered = true };
}

/// The schema says it all.
fn validate(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
    return null;
}

fn requestedType(input: json.Value) []const u8 {
    const v = json.get(input, "subagent_type") orelse return builtin.general_purpose;
    return if (v == .string) v.string else builtin.general_purpose;
}

/// Rules see the type that will run, however the call spells it.
fn target(ptr: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    const wanted = requestedType(call.input);
    const out: c.PermissionTarget = .{ .tool = "Agent", .kind = .{ .content = wanted }, .default = .allow };
    const found = of(ptr).registry.match(call.arena, wanted) catch return .{ .tool = "Agent", .kind = out.kind, .refusal = "Out of memory" };
    return switch (found) {
        .found => |d| .{ .tool = "Agent", .kind = .{ .content = d.name }, .default = .allow },
        .unknown, .ambiguous => out, // `run` refuses it
    };
}

fn refuse(ptr: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    return refusal(of(ptr), call) catch "Out of memory";
}

fn refusal(s: *Agents, call: *c.ToolCall) Allocator.Error!?[]const u8 {
    const a = call.arena;
    const scope = call.scope;
    if (scope.depth >= s.limits.depth) return try std.fmt.allocPrint(a, "Subagent nesting limit reached (depth {d} of {d}). Complete this task directly using your tools instead of spawning another agent. If the user explicitly requested deeper nesting, ask them to raise {s}.", .{ scope.depth, s.limits.depth, toolset.Limits.depth_env });
    const wanted = requestedType(call.input);
    if (isFork(wanted)) return "Agent type 'fork' is not available because fork agents are disabled.";
    return switch (try s.registry.match(a, wanted)) {
        .unknown => blk: {
            const avail = try std.mem.join(a, ", ", s.registry.active.keys());
            break :blk try std.fmt.allocPrint(a, "\x00Agent type '{s}' not found. Available agents: {s}", .{ wanted, avail });
        },
        .ambiguous => |text| text,
        .found => |d| Registry.refusal(a, d, scope.tools, try s.engine.deniedAgents(a)),
    };
}

fn isFork(name: []const u8) bool {
    var left: []const u8 = "fork";
    for (name) |ch| {
        if (std.ascii.isWhitespace(ch) or ch == '-' or ch == '_') continue;
        if (left.len == 0 or std.ascii.toLower(ch) != left[0]) return false;
        left = left[1..];
    }
    return left.len == 0;
}

/// One call that waits for its agent.
const Waiting = struct { s: *Agents, call: *c.ToolCall, cont: c.ToolCont };

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    start(of(ptr), call, cont) catch cont.func(cont.ctx, call.scope.rt, &ToolHost.failure(call.arena, "Out of memory", true));
}

fn start(s: *Agents, call: *c.ToolCall, cont: c.ToolCont) Allocator.Error!void {
    const a = call.arena;
    // A hook can have changed the input, and an earlier call the registry.
    const d = switch (try s.registry.match(a, requestedType(call.input))) {
        .found => |d| d,
        .unknown, .ambiguous => |text| return cont.func(cont.ctx, s.rt, &ToolHost.failure(a, text, false)),
    };
    var slot = s.tasks.acquireAgentSlot(s.limits.concurrent) orelse return cont.func(cont.ctx, s.rt, &try ToolHost.failed(a, true, "Concurrent subagent limit reached. You can run {d} subagents at once. Do not retry. If the user wants more concurrent subagents, ask them to increase {s}.", .{ s.limits.concurrent, toolset.Limits.concurrent_env }));
    errdefer slot.release();
    const key = switch (try model.choose(a, s.catalog, util.getenv(s.env, model.env_name), null, d)) {
        .inherit => "",
        .key => |k| k,
        .bad => |why| {
            slot.release();
            return cont.func(cont.ctx, s.rt, &ToolHost.failure(a, why, true));
        },
    };
    const asked = json.get(call.input, "run_in_background");
    const background = s.sessions and (d.background or asked == null or asked.? != .bool or asked.?.bool);
    const isolation = json.str(call.input, "isolation");
    const w = try a.create(Waiting);
    w.* = .{ .s = s, .call = call, .cont = cont };
    const done: OutcomeCont = .{ .ctx = w, .func = finished };
    try launch(s, .{
        .parent = call.scope,
        .definition = d,
        .prompt = json.str(call.input, "prompt"),
        .description = json.str(call.input, "description"),
        .tool_use_id = call.id,
        .model_key = key,
        .slot = slot,
        .worktree = std.mem.eql(u8, isolation, "worktree") or (d.worktree and isolation.len == 0),
        .background = background,
        .started = if (background) .{ .ctx = w, .func = launched } else null,
    }, if (background) null else done);
}

fn finished(ctx: *anyopaque, rt: *Runtime, o: *const Outcome) void {
    const w: *Waiting = @ptrCast(@alignCast(ctx));
    const result = report(w.call.arena, o) catch ToolHost.failure(w.call.arena, "Out of memory", true);
    w.cont.func(w.cont.ctx, rt, &result);
}

fn launched(ctx: *anyopaque, rt: *Runtime, x: *const Started) void {
    const w: *Waiting = @ptrCast(@alignCast(ctx));
    const result = launchReport(w, x) catch ToolHost.failure(w.call.arena, "Out of memory", true);
    w.cont.func(w.cont.ctx, rt, &result);
}

/// The answer to a call whose agent runs in the background.
fn launchReport(w: *Waiting, x: *const Started) Allocator.Error!c.ToolResult {
    const a = w.call.arena;
    const view = w.call.scope.tools;
    const readable = x.output_path.len > 0 and (view.contains("Read") or view.contains("Bash"));
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Async agent launched successfully. (This tool result is internal metadata — never quote or paste any part of it, including the agentId below, into a user-facing reply.)\nagentId: {s} (internal ID - do not mention to user.", .{x.agent_id});
    if (w.s.data != null and view.contains("SendMessage")) try out.print(a, " Use SendMessage with to: '{s}', summary: '<5-10 word recap>' to continue this agent.", .{x.agent_id});
    try out.appendSlice(a, ")\nThe agent is working in the background. You will be notified automatically when it completes.\nContinue with independent work if available. If you need this result and have nothing else to do, end your turn and continue when notified. Do not sleep or poll for progress.\n");
    if (readable) {
        try out.print(a, "Do not duplicate this agent's work — avoid working with the same files or topics it is using.\noutput_file: {s}\nDo NOT read or tail this file via the shell tool — it is the full subagent JSONL transcript and reading it will overflow your context. If the user asks for progress, say the agent is still running; you will get a completion notification.", .{x.output_path});
    } else try out.appendSlice(a, "In your own words, briefly tell the user what you launched — do not echo this tool result. Agent results will arrive in a subsequent message. If the user asks for progress, say the agent is still running.");
    return .{ .content = .{ .string = out.items }, .structured = try json.object(a, .{
        .isAsync = true,
        .status = "async_launched",
        .agentId = try a.dupe(u8, x.agent_id),
        .description = json.str(w.call.input, "description"),
        .resolvedModel = try a.dupe(u8, x.model_key),
        .prompt = json.str(w.call.input, "prompt"),
        .outputFile = try a.dupe(u8, x.output_path),
        .canReadOutputFile = readable,
    }) };
}

/// What the model that made the call gets to read.
fn report(a: Allocator, o: *const Outcome) Allocator.Error!c.ToolResult {
    const text = try modelText(a, o);
    const is_error = switch (o.terminate) {
        .goal, .max_turns, .not_started => false,
        .timeout, .failed, .aborted => true,
    };
    const completed = o.terminate == .goal or o.terminate == .max_turns;
    const structured = if (o.terminate == .not_started) try json.object(a, .{
        .kind = "agent-result",
        .agentType = o.agent_type,
        .content = text,
        .state = "error",
    }) else try json.object(a, .{
        .kind = "agent-result",
        .agentId = o.agent_id,
        .agentType = o.agent_type,
        .content = if (completed) o.final_text orelse "" else text,
        .state = @as([]const u8, if (completed) "completed" else "error"),
        .apiError = if (o.terminate == .failed) o.error_text else null,
        .terminateReason = @as([]const u8, reasonName(o.terminate)),
        .terminationDetails = if (o.terminate == .max_turns) @as(?json.Value, try json.object(a, .{ .maxTurns = o.max_turns })) else null,
        .outputPath = o.output_path,
        .transcriptPath = @as(?[]const u8, if (o.transcript_path.len > 0) o.transcript_path else null),
        .worktreePath = if (o.worktree) |w| @as(?[]const u8, w.path) else null,
        .worktreeBranch = if (o.worktree) |w| @as(?[]const u8, w.branch) else null,
    });
    var shown: std.ArrayList(u8) = .empty;
    try shown.appendSlice(a, text);
    // The model cannot see the structured result.
    if (o.worktree) |w| try shown.print(a, "\n\nworktreePath: {s}\nworktreeBranch: {s}", .{ w.path, w.branch });
    if (o.note) |note| try shown.print(a, "\n\n{s}", .{note});
    return .{ .content = .{ .string = shown.items }, .is_error = is_error, .structured = structured };
}

fn reasonName(t: Terminate) []const u8 {
    return switch (t) {
        .goal => "GOAL",
        .max_turns => "MAX_TURNS",
        .timeout => "TIMEOUT",
        .aborted => "ABORTED",
        .failed, .not_started => "ERROR",
    };
}

fn modelText(a: Allocator, o: *const Outcome) Allocator.Error![]const u8 {
    switch (o.terminate) {
        .goal => return o.final_text orelse nothing_said,
        .max_turns => {
            const decide = "Decide how to proceed: if this partial progress is sufficient, adopt it and continue; if remaining work is needed, either finish it directly or spawn a new Agent with a self-contained prompt summarizing the findings so far and the remaining steps; if it went off track, re-delegate with adjusted instructions or take over directly.";
            const partial = o.final_text orelse return std.fmt.allocPrint(a, "Reached the maximum turn limit ({d}) while still executing tool calls and produced no final text report. {s}", .{ o.max_turns, decide });
            return std.fmt.allocPrint(a, "Reached the maximum turn limit ({d}) before finishing. The output below is a partial interim result; treat it as incomplete. {s}\n\nPartial result:\n{s}", .{ o.max_turns, decide, partial });
        },
        .not_started => return std.fmt.allocPrint(a, "Agent '{s}' failed. Error: {s}", .{ o.agent_type, o.error_text orelse "Unknown error" }),
        .timeout, .failed, .aborted => return std.fmt.allocPrint(a, "Agent did not complete its task ({s}).\n\n{s}", .{ reasonName(o.terminate), o.error_text orelse "Unknown error" }),
    }
}

// ---- launch -----------------------------------------------------------------

pub const QueryEvent = union(enum) {
    activity,
    assistant_tool_uses: []const []const u8,
    user_tool_results: []const []const u8,
};

pub const ProgressCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, tool_name: []const u8, summary: ?[]const u8, tool_uses: u32) void,
};

pub const QueryEventCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, event: QueryEvent) void,
};

/// Live cancellation handle returned for unregistered (e.g. workflow) subagents.
pub const CancelHandle = struct {
    ctx: ?*anyopaque = null,
    interrupt_fn: ?*const fn (*anyopaque) void = null,

    pub fn interrupt(self: CancelHandle) void {
        if (self.ctx) |ctx| if (self.interrupt_fn) |f| f(ctx);
    }
};

pub const LaunchOptions = struct {
    parent: *c.Scope,
    /// Lives as long as the registry, unless `clone_definition` is true.
    definition: *const Definition,
    /// Clone `definition` strings into the child arena (for ephemeral workflow definitions).
    clone_definition: bool = false,
    prompt: []const u8,
    description: []const u8,
    tool_use_id: ?[]const u8,
    /// "" for the model of the parent.
    model_key: []const u8 = "",
    /// Optional per-call reasoning effort override (wins over `definition.effort`).
    effort: ?[]const u8 = null,
    slot: ?Tasks.Slot = null,
    /// It gets a worktree of its own, or fails.
    worktree: bool = false,
    /// The worktree it had before. Belongs to the agent once this succeeded.
    home: ?*Home = null,
    fork: ?Fork = null,
    /// It goes on when its parent ends or is interrupted.
    background: bool = false,
    /// Runs once, when the output file is there or the start failed.
    started: ?StartedCont = null,
    /// An agent that ended before; `prompt` is what it gets to read now.
    earlier: ?*Earlier = null,
    /// null for the directory of the parent.
    cwd: ?[]const u8 = null,
    /// Per-scope additional tools not registered globally (e.g. `StructuredOutput`).
    extra_tools: []const c.Tool = &.{},
    /// Execution-local tool restrictions enforced at toolset and permission layers.
    tool_constraints: c.ToolConstraints = .{},
    /// Explicit parent cancel token (e.g. workflow attempt cancel).
    external_cancel: ?*const c.Cancel = null,
    /// False for workflow agents: no `local_agent` task registration or main-session notification.
    register_task: bool = true,
    /// True for workflow agents: prevents Bash `run_in_background` and auto-backgrounding.
    disable_shell_auto_background: bool = false,
    /// True for `type: "agent"` hook verification subagents: runs in-memory
    /// with raw custom system/user prompt, `dont_ask` permissions, recursion
    /// suppression, no SubagentStart/Stop hooks, and no output frames.
    is_hook_agent: bool = false,
    /// Optional millisecond timeout (overrides `definition.timeout_minutes`).
    timeout_ms: ?u64 = null,
    /// Optional model selection/request purpose override (e.g. `.hook_prompt`).
    purpose: ?types.Purpose = null,
    /// Optional live tool progress callback.
    on_progress: ?ProgressCont = null,
    /// Optional query event callback (for workflow stall tracking).
    on_query_event: ?QueryEventCont = null,
    /// If non-null, receives a live handle that can interrupt the child immediately.
    handle_out: ?*CancelHandle = null,
};

/// The agent runs a skill for the one that called it: nothing is announced, it
/// has the rights of the caller, and its definition only says which prompt,
/// tools and servers it has.
pub const Fork = struct {
    /// `allowed-tools`: all it has, and allowed without a question.
    tools: []const []const u8 = &.{},
    effort: ?[]const u8 = null,
    hooks: json.Value = .null,
};

/// What an agent goes on from.
pub const Earlier = struct {
    agent_id: [17]u8,
    /// null for a new one.
    task_id: ?[17]u8,
    name: []const u8,
    /// Its conversation, in `arena`, which `launch` takes over.
    entries: []const c.Entry,
    recovery: c.RequestRecovery = .{},
    arena: std.heap.ArenaAllocator,
};

/// Valid only during the call.
pub const Started = struct { agent_id: []const u8, model_key: []const u8, output_path: []const u8 };
pub const StartedCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, *const Started) void,
};

/// Valid only during the call.
pub const Ended = struct {
    agent_id: []const u8,
    /// Written to it after its last request.
    messages: []const c.Item,
    /// Its conversation, when no file has it.
    history: []const c.Message,
};

pub const Terminate = enum {
    goal,
    max_turns,
    timeout,
    /// Stopped alone; its parent goes on.
    aborted,
    failed,
    /// It never made a request.
    not_started,
};

/// Valid only during the call.
pub const Outcome = struct {
    terminate: Terminate,
    agent_id: []const u8,
    agent_type: []const u8,
    final_text: ?[]const u8 = null,
    error_text: ?[]const u8 = null,
    /// What the model said was wrong.
    failure: ?types.ModelError = null,
    /// The limit that was reached.
    max_turns: u32 = 0,
    output_path: []const u8,
    transcript_path: []const u8,
    /// Input plus output.
    tokens: u64,
    tool_uses: u32,
    duration_ms: u64,
    /// One that was kept.
    worktree: ?struct { path: []const u8, branch: []const u8 } = null,
    /// What else the caller should know.
    note: ?[]const u8 = null,
};

/// Main thread, exactly once.
pub const OutcomeCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, *const Outcome) void,
};

/// Never blocks. Without an error `done` runs, maybe before this returns, and
/// the slot and `earlier` belong to the agent. Strings are copied.
pub fn launch(s: *Agents, o: LaunchOptions, done: ?OutcomeCont) error{OutOfMemory}!void {
    const x = try s.rt.gpa.create(Child);
    errdefer s.rt.gpa.destroy(x);
    var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const session = o.parent.session_id;
    x.* = .{
        .s = s,
        .arena = undefined,
        .d = o.definition,
        .registered = o.definition,
        .parent = o.parent,
        .done = done,
        .started = o.started,
        .background = o.background,
        .resumed = o.earlier != null,
        .caught_up = o.earlier == null,
        .slot = null,
        .prompt = try a.dupe(u8, o.prompt),
        .description = try a.dupe(u8, o.description),
        .tool_use_id = if (o.tool_use_id) |id| try a.dupe(u8, id) else null,
        .model_key = try a.dupe(u8, o.model_key),
        .cwd = try a.dupe(u8, if (o.home) |h| h.w.cwd else o.cwd orelse o.parent.cwd),
        .agent_id = if (o.earlier) |e| e.agent_id else Tasks.newAgentId(s.rt.io),
        .task_id = (if (o.earlier) |e| e.task_id else null) orelse Tasks.newAgentId(s.rt.io),
        .started_ms = util.monoMs(s.rt.io),
        .created_ms = std.Io.Clock.real.now(s.rt.io).toMilliseconds(),
        .svc = s.svc.*,
        .cancel = .{ .parent = o.external_cancel orelse if (o.background) &s.rt.root_cancel else &o.parent.cancel },
        .wants_home = o.worktree,
        .fork = o.fork,
        .effort_override = if (o.effort) |e| try a.dupe(u8, e) else null,
        .extra_tools = try a.dupe(c.Tool, o.extra_tools),
        .tool_constraints = .{
            .disallowed_tools = try dupeAll(a, o.tool_constraints.disallowed_tools),
            .bash_command_clamp = try dupeAll(a, o.tool_constraints.bash_command_clamp),
        },
        .register_task = o.register_task,
        .disable_shell_auto_background = o.disable_shell_auto_background,
        .is_hook_agent = o.is_hook_agent,
        .timeout_ms = o.timeout_ms,
        .purpose = o.purpose,
        .on_progress = o.on_progress,
        .on_query_event = o.on_query_event,
    };
    if (o.clone_definition) {
        const own = try cloneDefinition(a, o.definition);
        x.d = own;
        x.registered = own;
    }
    if (!o.is_hook_agent) {
        if (o.parent.selection orelse if (o.parent.inherited) |*i| i else null) |i| x.inherited = try i.clone(a);
    }
    if (o.fork) |f| {
        x.task_id = x.agent_id;
        const own = try a.create(Definition);
        own.* = o.definition.*;
        own.permission_mode = null;
        own.skills = &.{};
        own.hooks = .null;
        own.timeout_minutes = null;
        own.memory = false;
        if (f.tools.len > 0) own.tools = try toolNames(a, f.tools);
        x.d = own;
        x.fork = .{ .tools = try dupeAll(a, f.tools), .effort = if (f.effort) |e| try a.dupe(u8, e) else null, .hooks = try json.clone(a, f.hooks) };
    }
    if (!o.is_hook_agent) if (s.data) |data| {
        x.transcript_path = try Sidechain.file(a, data, session, &x.agent_id);
        x.output_path = try std.fmt.allocPrint(a, "{s}/{s}.output", .{ try data.tasks(a, session), x.task_id });
    };
    x.key = try std.fmt.allocPrint(a, "a-{s}", .{x.agent_id});
    x.svc.output = .{ .ptr = x, .emit = Child.emit };
    if (o.register_task) {
        const tools: ?[]const []const u8 = if (o.earlier == null) null else switch (try s.toolsFor(a, o.definition, o.parent, o.background, &.{}, &.{})) {
            .ok => |b| b.view.names,
            .bad => null, // `begin` tells
        };
        x.task = try s.tasks.register(.{
            .key = x.key,
            .public_id = &x.task_id,
            .kind = .local_agent,
            .owner_agent_id = o.parent.agent_id,
            .tool_use_id = x.tool_use_id,
            .description = x.description,
            .output_path = x.output_path,
            .backgrounded = o.background,
            .silent = o.fork != null,
            .started_ms = x.created_ms,
            .agent = .{
                .agent_id = &x.agent_id,
                .resumed = x.resumed,
                .tools = tools,
                .name = if (o.earlier) |e| e.name else o.definition.name,
                .agent_type = o.definition.name,
                .model_key = if (x.model_key.len > 0) x.model_key else o.parent.modelKey(),
                .prompt = x.prompt,
                .cwd = x.cwd,
                // Also when it ends before `livesHere`: a later run must not
                // go on anywhere else.
                .home = if (o.home) |h| h.w.rec.path else null,
            },
            .stop_ctx = x,
            .stop_fn = Child.stop,
            .scope = o.parent,
        });
        // From here on `end` cleans up.
        x.run = x.task.?.run;
    }
    if (o.earlier) |e| {
        x.entries = e.entries;
        x.recovery = e.recovery;
        x.history = e.arena;
    }
    x.slot = o.slot;
    x.home = o.home;
    x.arena = arena;
    if (o.handle_out) |h| {
        h.* = .{ .ctx = x, .interrupt_fn = Child.interruptFromHandle };
    }
    o.parent.retain();
    x.begin() catch x.failStart("Out of memory");
}

fn cloneDefinition(a: Allocator, d: *const Definition) Allocator.Error!*const Definition {
    const own = try a.create(Definition);
    own.* = .{
        .name = try a.dupe(u8, d.name),
        .description = try a.dupe(u8, d.description),
        .prompt = try a.dupe(u8, d.prompt),
        .tools = if (d.tools) |list| try dupeAll(a, list) else null,
        .disallowed_tools = try dupeAll(a, d.disallowed_tools),
        .model = if (d.model) |m| try a.dupe(u8, m) else null,
        .effort = d.effort,
        .permission_mode = if (d.permission_mode) |pm| try a.dupe(u8, pm) else null,
        .max_turns = d.max_turns,
        .timeout_minutes = d.timeout_minutes,
        .temperature = d.temperature,
        .skills = try dupeAll(a, d.skills),
        .mcp_servers = try json.clone(a, d.mcp_servers),
        .hooks = try json.clone(a, d.hooks),
        .background = d.background,
        .worktree = d.worktree,
        .memory = d.memory,
        .bare = d.bare,
        .source = d.source,
        .location = try a.dupe(u8, d.location),
    };
    return own;
}

/// `Bash(git *)` gives the agent Bash. What it may do there is in the rights.
fn toolNames(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*x, entry| {
        const name = entry[0 .. std.mem.findScalar(u8, entry, '(') orelse entry.len];
        x.* = try a.dupe(u8, util.trimSpace(name));
    }
    return out;
}

fn dupeAll(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*x, s| x.* = try a.dupe(u8, s);
    return out;
}

fn inBackground(scope: *const c.Scope) bool {
    var next: ?*const c.Scope = scope;
    while (next) |x| : (next = x.parent) if (x.background) return true;
    return false;
}

const no_tools: c.ToolView = .{};

const Child = struct {
    s: *Agents,
    /// While the worker prepares the context, only the worker uses it.
    arena: std.heap.ArenaAllocator,
    /// Of a fork a changed copy of `registered`.
    d: *const Definition,
    registered: *const Definition,
    parent: *c.Scope,
    done: ?OutcomeCont,
    started: ?StartedCont,
    background: bool,
    /// It ran before; `entries` are its conversation, in `history`.
    resumed: bool,
    entries: []const c.Entry = &.{},
    recovery: c.RequestRecovery = .{},
    history: ?std.heap.ArenaAllocator = null,
    /// Else `news` can repeat what is in the conversation already.
    caught_up: bool,
    /// Keeps the tools of MCP servers alive.
    holding: bool = false,
    slot: ?Tasks.Slot,
    prompt: []const u8,
    description: []const u8,
    tool_use_id: ?[]const u8,
    model_key: []const u8,
    cwd: []const u8,
    agent_id: [17]u8,
    task_id: [17]u8,
    key: []const u8 = "",
    run: u64 = 0,
    /// Valid until it settled; null when `register_task == false`.
    task: ?*Tasks.Task = null,
    output_path: []const u8 = "",
    transcript_path: []const u8 = "",
    started_ms: i64,
    created_ms: i64,

    /// There is no scope while it gets ready. Afterwards both are set.
    cancel: c.Cancel,
    mode: ?c.PermissionMode = null,
    /// What the parent used for the call; it may be somewhere else soon.
    inherited: ?c.Selection = null,
    fork: ?Fork,
    effort_override: ?[]const u8 = null,
    extra_tools: []const c.Tool = &.{},
    tool_constraints: c.ToolConstraints = .{},
    register_task: bool = true,
    disable_shell_auto_background: bool = false,
    is_hook_agent: bool = false,
    timeout_ms: ?u64 = null,
    purpose: ?types.Purpose = null,
    on_progress: ?ProgressCont = null,
    on_query_event: ?QueryEventCont = null,
    wants_home: bool,
    /// While it has it. `tree` is what remains to be said about it.
    home: ?*Home = null,
    leaving: ?*const Home = null,
    tree: ?struct { path: []const u8, branch: []const u8, kept: bool = true, note: ?[]const u8 = null } = null,
    /// MCP servers that are being started for it.
    acquiring: usize = 0,
    watcher: ?Runtime.TimerId = null,
    /// It has servers of its own; the same for those of the agents above it.
    has_servers: bool = false,
    has_inherited: bool = false,
    named_servers: []const []const u8 = &.{},
    preloaded: []const []const u8 = &.{},
    /// From SubagentStart hooks.
    hints: []const []const u8 = &.{},

    scope: ?*c.Scope = null,
    side: ?*Sidechain = null,
    compactor: compact.Compactor = undefined,
    before_request: [1]c.BeforeRequest = undefined,
    language_state: language_mod.SessionState = .{},
    jit_cursor: ?jit_instructions.Cursor = null,
    /// Those of the session, but frames go through `emit`.
    svc: c.Services,
    /// What the tools were made from.
    generation: u64 = 0,
    parent_tools: *const c.ToolView = undefined,
    /// Snapshot of main-session instructions captured on the main thread before spawning `prepare`.
    shared_has_instructions: bool = false,
    shared_instructions: ?[]const u8 = null,
    needs_startup_seed: bool = false,
    ready: Ready = .{},

    timer: ?Runtime.TimerId = null,
    timed_out: bool = false,
    /// The disk failed; the agent must not go on without its transcript.
    broken: bool = false,
    broken_buf: [96]u8 = undefined,
    broken_len: usize = 0,
    ending: bool = false,
    terminate: Terminate = .goal,
    final_text: ?[]const u8 = null,
    error_text: ?[]const u8 = null,
    failure: ?types.ModelError = null,
    shells_until: i64 = 0,
    /// Its commands go on, and wake it when they end.
    parking: bool = false,
    /// For a later run, when nothing is on disk.
    kept: []const c.Message = &.{},

    /// Collected on a worker.
    const Ready = struct {
        is_git: bool = false,
        is_worktree: bool = false,
        git_status: ?[]const u8 = null,
        instructions: ?[]const u8 = null,
        collected: ?instructions.Collected = null,
        branch: ?[]const u8 = null,
        output_path: ?[]const u8 = null,
    };

    fn cast(ptr: *anyopaque) *Child {
        return @ptrCast(@alignCast(ptr));
    }

    fn stop(ptr: *anyopaque, _: *Runtime, _: Tasks.StopReason) void {
        cast(ptr).interrupt();
    }

    fn interruptFromHandle(ptr: *anyopaque) void {
        cast(ptr).interrupt();
    }

    /// Also takes back what it asked the host: nobody else would end that wait.
    fn interrupt(x: *Child) void {
        x.cancel.set();
        // Their continuations run soon then.
        if (x.acquiring > 0) x.releaseServers();
        x.s.tasks.stopOwnedShells(&x.agent_id);
        const scope = x.scope orelse return;
        scope.cancel.set();
        if (x.s.executor.asker) |asker| asker.withdrawScope(asker.ptr, scope);
    }

    // ---- start --------------------------------------------------------------

    fn begin(x: *Child) Allocator.Error!void {
        const s = x.s;
        const d = x.d;
        if (d.memory) s.warnOnce("Agent type '{s}': memory is not supported; it is ignored.", .{d.name});
        x.mode = switch (try toolset.permissionMode(x.arena.allocator(), d, s.engine.bypass_disabled)) {
            .bad => |why| return x.failStart(why),
            .ok => |m| blk: {
                if (m.warning) |text| s.warnOnce("{s}", .{text});
                break :blk m.mode;
            },
        };
        if (x.register_task and x.fork == null) try x.save(.running, null, .{ .ctx = x, .func = saved });
        if (x.register_task and !x.resumed) try x.saveMeta();
        if (x.timeout_ms) |ms| {
            x.timer = try s.rt.after(ms, .{ .ctx = x, .func = expired });
        } else if (d.timeout_minutes) |n| {
            x.timer = try s.rt.after(@as(u64, n) * 60_000, .{ .ctx = x, .func = expired });
        }
        // Whoever waits for the start should not wait for git as well.
        if (x.started != null) return s.rt.spawn(.{ .ctx = x, .func = linked }, linkFirst, x);
        try x.moveIn();
    }

    fn saveMeta(x: *Child) Allocator.Error!void {
        // One that shares the worktree of its parent has no path of its own. A
        // later process must not let it go on in the main checkout.
        const isolated = x.wants_home or x.home != null or x.parent.workspace.clean_git_env;
        try x.s.recorder.saveMeta(&x.agent_id, &.{
            .agent_type = x.d.name,
            .tool_use_id = x.tool_use_id,
            .description = x.description,
            .isolation = if (isolated) "worktree" else null,
            .worktree_path = if (x.home) |h| h.w.rec.path else null,
            .worktree_branch = if (x.home) |h| h.w.branch() else null,
        }, .{ .ctx = x, .func = saved });
    }

    // ---- the worktree -------------------------------------------------------

    fn moveIn(x: *Child) Allocator.Error!void {
        const s = x.s;
        if (x.home != null) return x.livesHere();
        if (!x.wants_home) return x.connect();
        try s.homes.make(.{
            .agent_id = &x.agent_id,
            .agent_type = x.d.name,
            .session_id = x.parent.session_id,
            .cwd = x.cwd,
            .project_root = x.parent.workspace.project_root,
        }, &x.cancel, .{ .ctx = x, .func = movedIn });
    }

    fn movedIn(ctx: *anyopaque, _: *Runtime, m: home_mod.Moved) void {
        const x = cast(ctx);
        switch (m) {
            .canceled => x.canceled(),
            // Never in the directory of its parent instead.
            .failed => |why| x.failStart(x.arena.allocator().dupe(u8, why) catch "Out of memory"),
            .ok => |home| {
                x.home = home;
                x.livesHere() catch x.failStart("Out of memory");
            },
        }
    }

    fn livesHere(x: *Child) Allocator.Error!void {
        const a = x.arena.allocator();
        const w = &x.home.?.w;
        x.cwd = try a.dupe(u8, w.cwd);
        x.tree = .{ .path = try a.dupe(u8, w.rec.path), .branch = try a.dupe(u8, w.branch()) };
        if (x.task) |t| try x.s.tasks.moveIn(t, w.rec.path, w.cwd);
        if (x.register_task and !x.resumed) try x.saveMeta();
        if (x.cancel.requested()) return x.canceled();
        try x.connect();
    }

    // ---- MCP servers --------------------------------------------------------

    /// Starts the servers that only this agent sees. One in the background can
    /// outlive the agents above it, and then still needs theirs.
    fn connect(x: *Child) Allocator.Error!void {
        const s = x.s;
        const a = x.arena.allocator();
        const wanted = try servers.read(a, x.d, s.server_env);
        for (wanted.warnings) |text| s.warnOnce("{s}", .{text});
        for (wanted.named) |name| if (s.mcp.find(name) == null)
            s.warnOnce("Agent type '{s}': there is no MCP server \"{s}\"; the agent starts without it.", .{ x.d.name, name });
        x.named_servers = try servers.keys(a, wanted.named);
        var above: std.ArrayList(mcp_config.Server) = .empty;
        if (x.background) for (x.parent.lineage) |p| {
            const d: *const Definition = @ptrCast(@alignCast(p));
            try above.appendSlice(a, (try servers.read(a, d, s.server_env)).own);
        };
        x.has_servers = wanted.own.len > 0;
        x.has_inherited = above.items.len > 0;
        // Such servers publish a new list of tools at once, also while a call
        // still uses the old one.
        if (x.has_servers or x.has_inherited) x.keepTools();
        const other = try x.inheritedOwner(a);
        const cont: McpManager.AcquireCont = .{ .ctx = x, .func = acquired };
        if (x.has_servers) {
            try s.mcp.acquire(&x.agent_id, wanted.own, cont);
            x.acquiring += 1;
        }
        if (x.has_inherited) {
            // The first one cannot be taken back without its continuation.
            if (s.mcp.acquire(other, above.items, cont)) |_| {
                x.acquiring += 1;
            } else |e| if (x.acquiring == 0) return e;
        }
        if (x.acquiring == 0) return x.enter();
        x.watch();
    }

    /// Nobody tells an agent that the one waiting for it was interrupted, and a
    /// server can take a minute.
    fn watch(x: *Child) void {
        x.watcher = x.s.rt.after(watch_ms, .{ .ctx = x, .func = struct {
            fn on(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
                const y = cast(ctx.?);
                y.watcher = null;
                if (y.acquiring == 0) return;
                if (y.cancel.requested()) y.releaseServers() else y.watch();
            }
        }.on }) catch null;
    }

    fn keepTools(x: *Child) void {
        if (x.holding) return;
        x.s.mcp.hold();
        x.holding = true;
    }

    fn inheritedOwner(x: *const Child, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/inherited", .{x.agent_id});
    }

    fn acquired(ctx: ?*anyopaque, _: *Runtime, r: McpManager.Acquired) void {
        const x = cast(ctx.?);
        x.acquiring -= 1;
        // As in QC, the agent starts without them.
        if (!x.cancel.requested()) for (r.failures) |f| x.s.warnOnce("Agent type '{s}': MCP server \"{s}\": {s}", .{ x.d.name, f.server, f.message });
        if (x.acquiring > 0) return;
        if (x.watcher) |id| x.s.rt.cancelTimer(id);
        if (x.cancel.requested()) return x.canceled();
        x.enter() catch x.failStart("Out of memory");
    }

    fn releaseServers(x: *Child) void {
        if (x.has_servers) x.s.mcp.release(&x.agent_id);
        if (!x.has_inherited) return;
        var buf: [32]u8 = undefined;
        x.s.mcp.release(std.fmt.bufPrint(&buf, "{s}/inherited", .{x.agent_id}) catch unreachable); // it fits
    }

    // ---- the scope ----------------------------------------------------------

    fn enter(x: *Child) Allocator.Error!void {
        const s = x.s;
        const a = x.arena.allocator();
        const d = x.d;
        const tools = switch (try x.buildTools()) {
            .bad => |why| return x.failStart(why),
            .ok => |b| b,
        };
        if (x.tool_constraints.bash_command_clamp.len > 0 and !tools.view.contains("Bash")) {
            return x.failStart("agent() opts.bashCommandClamp cannot bind: the resolved tool pool has no Bash. Drop the clamp or the Bash deny. Spawn refused.");
        }
        for (tools.ignored) |entry| s.warnOnce("Agent type '{s}': \"{s}\" in disallowedTools has no effect. Only whole tools and Agent(<type>) can be taken away.", .{ d.name, entry });
        var workspace: ?c.Workspace = null;
        if (x.home) |home| {
            workspace = home.workspace(a, &x.parent.workspace) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unsafe => return x.failStart("Failed to create worktree: the checkout to protect is not known."),
            };
            // Whatever it changes there concerns nobody else.
            if (x.mode == null or x.mode == .default) x.mode = .accept_edits;
        }
        var lineage: std.ArrayList(*const anyopaque) = .empty;
        try lineage.appendSlice(a, x.parent.lineage);
        if (x.has_servers) try lineage.append(a, x.registered); // lives as long as the registry
        x.scope = try Scope.create(s.rt, .{
            .session_id = x.parent.session_id,
            .model_key = x.model_key,
            .effort = x.effort_override orelse (if (x.fork) |f| f.effort else null) orelse if (d.effort) |e| @tagName(e) else null,
            .temperature = d.temperature,
            .max_turns = d.max_turns,
            .cwd = x.cwd,
            .permission_mode = x.mode,
            .tools = tools.view,
            .parent = x.parent,
            .parent_tool_use_id = x.tool_use_id,
            .agent_id = &x.agent_id,
            .agent_type = d.name,
            .background = x.background,
            .workspace = workspace,
            .inherited = if (x.inherited) |*i| i else null,
            .lineage = lineage.items,
            .extra_tools = x.extra_tools,
            .tool_constraints = x.tool_constraints,
            .disable_shell_auto_background = x.disable_shell_auto_background,
            .is_hook_agent = x.is_hook_agent,
            .external_cancel = if (!x.register_task) &x.cancel else null,
        });
        if (!x.register_task and x.tool_use_id != null) {
            // Matching QC `run-agent.ts` (`registerTask: false`, `emitSdkSideEvents: true`):
            // emit `system/task_started` with the effective tool list (sorted).
            var tool_names: std.ArrayList([]const u8) = .empty;
            try tool_names.appendSlice(a, tools.view.names);
            std.mem.sort([]const u8, tool_names.items, {}, struct {
                fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                    return std.mem.order(u8, lhs, rhs) == .lt;
                }
            }.lessThan);
            const ev = json.object(a, .{
                .type = "system",
                .subtype = "task_started",
                .task_id = &x.task_id,
                .tool_use_id = x.tool_use_id,
                .description = x.description,
                .task_type = "local_agent",
                .subagent_type = x.d.name,
                .prompt = x.prompt,
                .tools = tool_names.items,
            }) catch null;
            if (ev) |v| s.svc.output.emit(s.svc.output.ptr, x.parent, .{ .system = v });
        }
        if (x.home) |home| try home.follow(x.scope.?);
        if (x.background or !x.register_task) x.keepTools();
        if (x.is_hook_agent) {
            if (x.scope.?.cancel.requested()) return x.canceled();
            return x.talk();
        }
        x.shared_has_instructions = s.has_instructions;
        x.shared_instructions = s.shared_instructions;
        x.needs_startup_seed = !s.has_instructions and (if (s.jit_rules) |jit| !jit.startup_seeded else false);
        try s.rt.spawn(.{ .ctx = x, .func = prepared }, prepare, x);
    }

    /// On a worker.
    fn linkFirst(_: Allocator, x: *Child) Runtime.Result {
        x.link();
        return .{};
    }

    fn link(x: *Child) void {
        const s = x.s;
        if (s.data) |data| x.ready.output_path = task_record.linkOutput(x.arena.allocator(), s.rt.io, data, x.parent.session_id, &x.task_id, &x.agent_id) catch null;
    }

    fn linked(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const x = cast(ctx.?);
        x.takeLink();
        x.tellStarted();
        if (x.cancel.requested()) return x.canceled();
        x.moveIn() catch x.failStart("Out of memory");
    }

    fn takeLink(x: *Child) void {
        const path = x.ready.output_path orelse return;
        if (std.mem.eql(u8, path, x.output_path)) return;
        x.output_path = path;
        if (x.task) |t| x.s.tasks.redirect(t, path);
    }

    fn tellStarted(x: *Child) void {
        const cont = x.started orelse return;
        x.started = null;
        cont.func(cont.ctx, x.s.rt, &.{ .agent_id = &x.agent_id, .model_key = if (x.model_key.len > 0) x.model_key else x.parent.modelKey(), .output_path = x.output_path });
    }

    fn rootScope(scope: *const c.Scope) *const c.Scope {
        var cur = scope;
        while (cur.parent) |p| cur = p;
        return cur;
    }

    fn buildTools(x: *Child) Allocator.Error!toolset.Built {
        const s = x.s;
        const a = x.arena.allocator();
        const got: McpManager.Acquired = if (x.has_servers) try s.mcp.acquired(&x.agent_id, a) else .{};
        // Some of its servers can be the same as those of the session.
        const named = try std.mem.concat(a, []const u8, &.{ x.named_servers, got.session_servers });
        const extra_names = try a.alloc([]const u8, x.extra_tools.len);
        for (extra_names, x.extra_tools) |*dst, et| dst.* = et.spec.name;
        const base_scope = if (x.is_hook_agent) rootScope(x.parent) else x.parent;
        const built = try s.toolsForWithExtras(a, x.d, base_scope, x.background, got.tool_names, named, extra_names, x.tool_constraints.disallowed_tools);
        x.generation = s.tools.generation();
        x.parent_tools = base_scope.tools;
        return built;
    }

    fn save(x: *Child, status: task_record.Status, summary: ?[]const u8, cont: Runtime.Cont) Allocator.Error!void {
        const now = std.Io.Clock.real.now(x.s.rt.io).toMilliseconds();
        try x.s.recorder.save(&.{
            .task_id = &x.task_id,
            .session_id = x.parent.session_id,
            .agent_id = &x.agent_id,
            .agent_type = x.d.name,
            .model = if (x.model_key.len > 0) x.model_key else x.parent.modelKey(),
            .description = x.description,
            .tool_use_id = x.tool_use_id,
            .output_path = x.output_path,
            .transcript_path = x.transcript_path,
            .status = status,
            .worktree_path = if (x.tree) |t| (if (t.kept) t.path else null) else null,
            .summary = summary,
            .result = if (status == .running) null else x.final_text orelse x.error_text,
            .created_ms = x.created_ms,
            .updated_ms = now,
            .completed_ms = if (status == .running) null else now,
        }, cont);
    }

    /// Runs before the record of the end is written, so the agent still exists.
    fn saved(ctx: ?*anyopaque, _: *Runtime, r: Runtime.Result) void {
        if (!r.ok) cast(ctx.?).breakDown(r.text);
    }

    fn trouble(ctx: *anyopaque, denied: bool, reason: []const u8) void {
        const x = cast(ctx);
        if (denied) return x.s.warnOnce("Warning: the conversations of agents cannot be saved ({s}). They go on, but cannot be resumed later.", .{reason});
        x.breakDown(reason);
    }

    fn breakDown(x: *Child, reason: []const u8) void {
        if (x.broken or x.ending) return;
        x.broken = true;
        const text = std.fmt.bufPrint(&x.broken_buf, "The transcript of the agent cannot be written: {s}", .{util.cutUtf8(reason, 40)}) catch unreachable; // it fits
        x.broken_len = text.len;
        x.interrupt();
    }

    fn expired(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const x = cast(ctx.?);
        x.timer = null;
        if (x.ending) return;
        x.timed_out = true;
        x.interrupt();
    }

    /// On a worker.
    fn prepare(_: Allocator, x: *Child) Runtime.Result {
        const s = x.s;
        const a = x.arena.allocator();
        const io = s.rt.io;
        const cwd = x.scope.?.cwd;
        if (instructions.gitRoot(a, io, cwd) catch null) |root| {
            x.ready.is_git = true;
            x.ready.is_worktree = instructions.isWorktree(a, io, root) catch false;
        }
        x.ready.branch = if (x.tree) |t| t.branch else instructions.gitBranch(a, io, cwd) catch null;
        if (x.ready.output_path == null) x.link();
        const want_instructions = !x.d.bare and !x.resumed and x.fork == null;
        if (!x.d.bare and !x.resumed) {
            // Collected anew: the session may be old, and the directory another.
            x.ready.git_status = git_context.collect(a, io, s.env, cwd, &x.scope.?.cancel);
        }
        if (want_instructions and x.shared_has_instructions) {
            x.ready.instructions = x.shared_instructions;
        } else if (want_instructions or x.needs_startup_seed) {
            var ignored: std.ArrayList([]const u8) = .empty; // `--resume` said it when the session was new
            const f = s.instruction_files;
            const add_dirs = if (x.scope.?.workspace.write_roots.len > 1) x.scope.?.workspace.write_roots[1..] else &.{};
            if (instructions.collectDetailed(a, io, .{
                .user_root = f.user_root,
                .cwd = f.cwd,
                .add_dirs = add_dirs,
                .agents_md_excludes = f.agents_md_excludes,
                .config_dir_name = f.config_dir_name,
                .user = f.user,
                .project = f.project,
                .warnings = &ignored,
            })) |collected| {
                if (want_instructions) x.ready.instructions = collected.instructions;
                x.ready.collected = collected;
            } else |_| {}
        }
        return .{};
    }

    fn prepared(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const x = cast(ctx.?);
        x.takeLink();
        if (x.scope.?.cancel.requested()) return x.canceled();
        x.preload() catch x.failStart("Out of memory");
    }

    // ---- skills and hooks ---------------------------------------------------

    fn preload(x: *Child) Allocator.Error!void {
        const s = x.s;
        if (x.resumed or x.d.skills.len == 0) return x.greet();
        try preload_mod.start(s.rt, x.arena.allocator(), .{
            .names = x.d.skills,
            .catalog = s.skills,
            .body = s.skill_body,
            .hooks = x.svc.hooks,
            .scope = x.scope.?,
        }, .{ .ctx = x, .func = preloadedAll });
    }

    fn preloadedAll(ctx: *anyopaque, _: *Runtime, r: preload_mod.Result) void {
        const x = cast(ctx);
        if (x.scope.?.cancel.requested()) return x.canceled();
        switch (r) {
            .failed => |why| x.failStart(why),
            .ok => |texts| {
                x.preloaded = texts;
                x.greet() catch x.failStart("Out of memory");
            },
        }
    }

    /// Tells hooks that it starts. They cannot prevent it.
    fn greet(x: *Child) Allocator.Error!void {
        if (x.fork) |f| {
            if (f.hooks == .object) try x.s.hooks.registerScoped(&x.agent_id, f.hooks, .fork);
            return x.talk();
        }
        const h = x.svc.hooks;
        h.fire(h.ptr, x.scope.?, .SubagentStart, json.emptyObject(), .{ .ctx = x, .func = greeted });
    }

    fn greeted(ctx: ?*anyopaque, _: *Runtime, o: *const c.HookOutcome) void {
        const x = cast(ctx.?);
        if (x.scope.?.cancel.requested()) return x.canceled();
        x.takeHints(o) catch return x.failStart("Out of memory");
        x.talk() catch x.failStart("Out of memory");
    }

    fn takeHints(x: *Child, o: *const c.HookOutcome) Allocator.Error!void {
        x.hints = try dupeAll(x.arena.allocator(), o.reminders);
        // As in QC, only now: its own hooks do not hear about the start.
        if (x.d.hooks == .object) try x.s.hooks.registerScoped(&x.agent_id, x.d.hooks, .agent);
    }

    /// Puts the first message together and starts the Turn.
    fn talk(x: *Child) Allocator.Error!void {
        const s = x.s;
        const a = x.arena.allocator();
        const scope = x.scope.?;
        x.side = Sidechain.open(s.rt, if (x.is_hook_agent) null else s.data, .{ .session_id = scope.session_id, .cwd = scope.cwd, .version = s.version, .git_branch = x.ready.branch }, &x.agent_id) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidId => unreachable, // made by `newAgentId`
        };
        x.side.?.onTrouble(.{ .ctx = x, .func = trouble });
        const system = if (x.is_hook_agent)
            try prompt.customSystem(a, x.d.prompt)
        else blk: {
            const system_text = if (!x.register_task) x.d.prompt else s.registry.texts.prompt(x.d, scope.tools, s.tools);
            break :blk try prompt.agentSystem(a, system_text);
        };
        x.compactor = .{
            .rt = s.rt,
            .svc = &x.svc,
            .log = x.side.?.log(),
            .system = system,
            .limits = s.compaction,
            .engine = s.engine,
            .store = &x.side.?.store,
            .retell = .{ .ptr = x, .func = retell },
        };
        x.before_request = .{x.compactor.beforeRequest()};
        const task: Block = .{ .text = .{ .text = x.prompt } };
        if (x.is_hook_agent) {
            return x.ask(task, system, try a.dupe(Block, &.{task}));
        }
        if (s.jit_rules) |jit| {
            if (!jit.startup_seeded) if (x.ready.collected) |collected| {
                try jit.replaceStartup(collected.loaded_paths, collected.rule_bytes_used, collected.agents_md_bytes_used);
            };
            x.jit_cursor = jit.cursor(scope, x.d.bare or x.fork != null);
        }
        if (x.resumed) {
            try x.side.?.restore(x.entries);
            scope.recovery = x.recovery;
            try resume_session.restoreFiles(&scope.read_state, x.entries);
            if (s.jit_rules) |jit| if (x.jit_cursor) |*cur| {
                try cur.restoreFromEntries(jit, x.entries);
            };
            // It knows the rest.
            var again: std.ArrayList(Block) = .empty;
            for (x.hints) |text| try again.append(a, .{ .text = .{ .text = text } });
            try again.append(a, task);
            return x.ask(task, system, again.items);
        }

        const about = try prompt.context(a, .{
            .cwd = scope.cwd,
            .add_dirs = scope.workspace.write_roots[1..], // the first is the workspace itself
            .is_git = x.ready.is_git,
            .is_worktree = x.ready.is_worktree,
            .shell = util.getenv(s.env, "SHELL"),
            .model = x.modelId(),
            .instructions = x.ready.instructions,
            .worktree = if (x.home) |home| try home.context(a) else null,
            .preloaded = x.preloaded,
            .git_status = x.ready.git_status,
            .date = try prompt.localDate(a, s.rt.io),
            .bypass = s.engine.effectiveMode(scope) == .bypass_permissions and scope.tools.contains("Bash"),
        });
        var blocks: std.ArrayList(Block) = .empty;
        for (x.hints) |text| try blocks.append(a, .{ .text = .{ .text = text } });
        try blocks.appendSlice(a, about[0..prompt.general_blocks]);
        for (try x.news(a)) |text| try blocks.append(a, .{ .text = .{ .text = text } });
        try blocks.appendSlice(a, about[prompt.general_blocks..]);
        try blocks.append(a, task);
        try x.ask(task, system, blocks.items);
    }

    fn ask(x: *Child, task: Block, system: []const Block, blocks: []const Block) Allocator.Error!void {
        const s = x.s;
        const scope = x.scope.?;
        const messages = try x.arena.allocator().dupe(c.PendingInput, &.{.{ .message = .{ .role = .user, .blocks = blocks } }});
        if (x.register_task) {
            x.svc.output.emit(x, scope, .{ .user = .{ .block = task, .uuid = ids.newUuid(s.rt.io), .timestamp_ms = std.Io.Clock.real.now(s.rt.io).toMilliseconds() } });
        }
        Turn.start(s.rt, &x.svc, scope, x.side.?.log(), .{
            .user = messages,
            .system = system,
            .on_done = .{ .ctx = x, .func = turnDone },
            .include_partial = if (x.is_hook_agent) false else s.include_partial,
            .drain_input = if (x.is_hook_agent) null else .{ .ptr = x, .func = drain },
            .before_request = &x.before_request,
            .on_overflow = x.compactor.onOverflow(),
            .overlay = if (x.fork) |f| .{ .allowed_tools = f.tools } else null,
            .end_hooks = x.fork == null and !x.is_hook_agent,
            .purpose = x.purpose,
            .transcript_path = x.transcript_path,
            .disable_malformed_tool_use_retry = Turn.malformedRetryDisabled(s.env),
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Busy => unreachable, // the scope is new
        };
    }

    /// What the provider calls the model.
    fn modelId(x: *const Child) []const u8 {
        const scope = x.scope.?;
        if (scope.model_key.len == 0) if (scope.inherited) |i| return i.model.id;
        const key = scope.modelKey();
        return if (x.s.catalog.find(key)) |ref| ref.model.id else key;
    }

    // ---- while it runs ------------------------------------------------------

    /// What the agent has to hear about other agents, skills and servers now.
    fn news(x: *Child, a: Allocator) Allocator.Error![]const []const u8 {
        const s = x.s;
        const scope = x.scope.?;
        var out: std.ArrayList([]const u8) = .empty;
        if (try s.reminder(a, scope)) |text| try out.append(a, text);
        if (scope.tools.contains("Skill")) if (try s.skills.reminder(a, s.skill_budget, scope.agent_id)) |text| try out.append(a, text);
        try out.appendSlice(a, try s.mcp.reminders(a, scope.agent_id, scope.tools));
        if (!x.caught_up) {
            const log = x.side.?.log();
            const before = try log.vtable.messages(log.ptr, a, null);
            var kept: usize = 0;
            for (out.items) |text| if (!compact.mentions(before, text)) {
                out.items[kept] = text;
                kept += 1;
            };
            out.shrinkRetainingCapacity(kept);
            x.caught_up = true;
        }
        return out.items;
    }

    /// After a compaction.
    fn retell(ptr: *anyopaque, a: Allocator, pre_compact: []const types.Message) Allocator.Error![]const []const u8 {
        const x = cast(ptr);
        if (x.is_hook_agent) return &.{};
        const s = x.s;
        const id = x.scope.?.agent_id;
        x.caught_up = true;
        s.registry.forget(id);
        s.mcp.forget(id);
        s.skills.forget(id);
        const lang_replay = try x.language_state.postCompactReminder(a, pre_compact);
        x.language_state.onCompact();
        const log = x.side.?.log();
        const surviving = try log.vtable.messages(log.ptr, a, null);
        const jit_text = if (s.jit_rules) |jit|
            (if (x.jit_cursor) |*cur| try cur.reconcileAfterCompact(a, jit, surviving) else null)
        else
            null;
        const list = try x.news(a);
        var out: std.ArrayList([]const u8) = .empty;
        if (try s.skills.invoked(a, id)) |texts| try out.append(a, texts);
        try out.appendSlice(a, list);
        if (jit_text) |text| try out.append(a, text);
        if (lang_replay) |text| try out.append(a, text);
        return out.items;
    }

    fn drain(ptr: *anyopaque, scope: *c.Scope, a: Allocator, after_tools: bool) Allocator.Error![]const c.PendingInput {
        const x = cast(ptr);
        const s = x.s;
        // Tools of servers come and go. It is too late to refuse the agent, so
        // without any it keeps what it had.
        if (x.generation != s.tools.generation() or x.parent_tools != x.parent.tools) switch (try x.buildTools()) {
            .ok => |b| scope.tools = b.view,
            .bad => {},
        };
        if (!after_tools) return &.{};
        var out: std.ArrayList(c.PendingInput) = .empty;
        var extra: std.ArrayList([]const u8) = .empty;
        try extra.appendSlice(a, try x.news(a));
        if (s.jit_rules) |jit| if (x.jit_cursor) |*cur| {
            if (try cur.drain(a, jit)) |text| try extra.append(a, text);
        };
        if (x.side) |side| {
            const log = side.log();
            const before = try log.vtable.messages(log.ptr, a, null);
            if (try x.language_state.reminder(a, s.language, before)) |text| try extra.append(a, text);
        }
        if (extra.items.len > 0) {
            const blocks = try a.alloc(Block, extra.items.len);
            for (blocks, extra.items) |*b, text| b.* = .{ .text = .{ .text = text } };
            try out.append(a, .{ .message = .{ .role = .user, .blocks = blocks }, .synthetic = true });
        }
        // Its background commands report here.
        const items = try s.tasks.inbox.take(&x.agent_id, a);
        for (items) |i| {
            const blocks = try a.dupe(Block, &.{.{ .text = .{ .text = try origin.wrap(a, i.text, i.origin, .{ .mid_turn = true }) } }});
            try out.append(a, .{ .message = .{ .role = .user, .blocks = blocks }, .synthetic = true });
        }
        if (items.len > 0) s.tasks.retry();
        return out.items;
    }

    /// Lets through what the host may see of an agent: its calls and their
    /// results, the task it got, and with `--forward-subagent-text` what it
    /// says and thinks.
    fn emit(ptr: *anyopaque, scope: *const c.Scope, f: c.Frame) void {
        const x = cast(ptr);
        const s = x.s;
        if (x.fork != null or x.is_hook_agent) return; // the call has a result, that is all
        const out = s.svc.output;
        switch (f) {
            .assistant => |m| {
                const block = m.message.blocks[m.block_index];
                if (x.on_query_event) |cb| {
                    if (block == .tool_use) {
                        const ids_slice = [_][]const u8{block.tool_use.id};
                        cb.func(cb.ctx, .{ .assistant_tool_uses = &ids_slice });
                    } else {
                        cb.func(cb.ctx, .activity);
                    }
                }
                if (block != .tool_use) {
                    if (x.register_task and s.forward_text) out.emit(out.ptr, scope, f);
                    return;
                }
                if (x.register_task) out.emit(out.ptr, scope, f);
                x.progress(block.tool_use.name, block.tool_use.input);
            },
            .synthetic => {
                if (x.on_query_event) |cb| cb.func(cb.ctx, .activity);
                if (x.register_task and s.forward_text) out.emit(out.ptr, scope, f);
            },
            .user => |u| {
                if (x.on_query_event) |cb| {
                    if (u.block == .tool_result) {
                        const ids_slice = [_][]const u8{u.block.tool_result.tool_use_id};
                        cb.func(cb.ctx, .{ .user_tool_results = &ids_slice });
                    } else {
                        cb.func(cb.ctx, .activity);
                    }
                }
                if (x.register_task) out.emit(out.ptr, scope, f);
            },
            .stream_event => {
                if (x.on_query_event) |cb| cb.func(cb.ctx, .activity);
                if (x.register_task) out.emit(out.ptr, scope, f);
            },
            // Retries and compactions stay between the agent and its model.
            .api_retry, .system => {},
            .init, .user_replay, .result, .raw => unreachable, // of the session only
        }
    }

    fn progress(x: *Child, name: []const u8, input: json.Value) void {
        const s = x.s;
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const what = if (s.tools.find(name)) |t| activity.describe(arena.allocator(), .{ .home = s.home, .skills = s.skills }, x.scope.?, t, input) catch null else null;
        if (x.task) |t| {
            s.tasks.progress(t, name, what);
        } else if (!x.register_task and x.tool_use_id != null) {
            const ev = json.object(arena.allocator(), .{
                .type = "system",
                .subtype = "task_progress",
                .task_id = &x.task_id,
                .tool_use_id = x.tool_use_id,
                .description = what orelse x.description,
                .last_tool_name = name,
                .subagent_type = x.d.name,
            }) catch null;
            if (ev) |v| s.svc.output.emit(s.svc.output.ptr, x.parent, .{ .system = v });
        }
        if (x.on_progress) |cb| cb.func(cb.ctx, name, what, if (x.scope) |sc| sc.tool_uses else 0);
    }

    // ---- the end ------------------------------------------------------------

    fn failStart(x: *Child, why: []const u8) void {
        x.terminate = .not_started;
        x.error_text = why;
        x.end();
    }

    /// Someone canceled it before or while it ran.
    fn canceled(x: *Child) void {
        x.terminate = if (x.timed_out) .timeout else if (x.broken) .failed else .aborted;
        x.error_text = if (x.timed_out) "Agent timed out." else if (x.broken) x.broken_buf[0..x.broken_len] else "Operation cancelled by user";
        // Nobody sees the call that was refused, so the report has the reason.
        if (x.terminate == .aborted and x.background and !x.stopped()) if (x.scope) |scope| if (scope.refusal) |why| {
            x.error_text = why;
        };
        x.end();
    }

    /// By its task id, or together with what it belongs to. An interrupted
    /// parent does not concern an agent in the background.
    fn stopped(x: *const Child) bool {
        if (x.task) |t| if (t.stop_reason != null) return true;
        if (!x.register_task) return x.cancel.requested();
        return if (x.background) x.s.rt.root_cancel.requested() else x.parent.cancel.requested();
    }

    fn turnDone(ctx: *anyopaque, _: *Runtime, r: *const c.TurnResult) void {
        const x = cast(ctx);
        const s = x.s;
        const a = x.arena.allocator();
        if (r.note.len > 0) s.warn.func(s.warn.ptr, r.note);
        // As in QC, no result counts what agents in the background, workflow
        // agents, and skills of their own use.
        if (s.used) |u| if (x.register_task and x.fork == null and !inBackground(x.scope.?)) u.func(u.ptr, &r.usage);
        switch (r.outcome) {
            .aborted => return x.canceled(),
            .end_turn, .max_turns => {
                x.terminate = if (r.outcome == .end_turn) .goal else .max_turns;
                x.final_text = x.lastText(a) catch null;
            },
            .refusal, .err => {
                const message = if (r.err) |e| e.message else "Unknown error";
                x.terminate = .failed;
                // Without a model it has not even begun.
                if (r.num_turns == 0) {
                    x.terminate = .not_started;
                    if (r.err) |e| if (e.kind == .model_not_found) {
                        x.error_text = std.fmt.allocPrint(a, "Model '{s}' is unavailable.", .{x.scope.?.modelKey()}) catch null;
                    };
                }
                if (x.error_text == null) x.error_text = a.dupe(u8, message) catch "Out of memory";
                if (r.err) |e| x.failure = e.clone(a) catch null;
            },
        }
        x.end();
    }

    /// The last text the agent wrote, wherever that was. As in QC, one block.
    fn lastText(x: *Child, a: Allocator) Allocator.Error!?[]const u8 {
        const log = x.side.?.log();
        const messages = try log.vtable.messages(log.ptr, a, null);
        var i = messages.len;
        while (i > 0) {
            i -= 1;
            if (messages[i].role != .assistant) continue;
            var k = messages[i].blocks.len;
            while (k > 0) {
                k -= 1;
                const b = messages[i].blocks[k];
                // A copy: the transcript is closed before anybody reads it.
                if (b == .text) return if (util.trimSpace(b.text.text).len > 0) try a.dupe(u8, b.text.text) else null;
            }
        }
        return null;
    }

    /// Once, on every way out.
    fn end(x: *Child) void {
        std.debug.assert(!x.ending);
        x.ending = true;
        const s = x.s;
        if (x.timer) |id| s.rt.cancelTimer(id);
        if (x.scope) |scope| if (s.executor.asker) |asker| asker.withdrawScope(asker.ptr, scope);
        x.tellStarted();
        x.parking = x.background and x.terminate == .goal and !x.stopped() and s.tasks.waitsForShell(&x.agent_id);
        // Nobody would hear what they report.
        if (!x.parking) s.tasks.stopOwnedShells(&x.agent_id);
        x.shells_until = util.monoMs(s.rt.io) + shell_limit_ms;
        x.awaitShells();
    }

    fn awaitShells(x: *Child) void {
        const s = x.s;
        if (!x.parking and s.tasks.ownsLiveShell(&x.agent_id) and util.monoMs(s.rt.io) < x.shells_until) {
            if (s.rt.after(shell_poll_ms, .{ .ctx = x, .func = lookAgain })) |_| return else |_| {}
        }
        const side = x.side orelse return x.moveOut();
        x.side = null;
        const log = side.log();
        if (x.register_task and s.data == null and s.ended != null) x.kept = keepHistory(x.arena.allocator(), log, x.scope.?.recovery) catch &.{};
        log.vtable.mark.?(log.ptr, null) catch {}; // without it the latest message counts
        side.close(.{ .ctx = x, .func = closed });
    }

    fn keepHistory(a: Allocator, log: c.SessionLog, rec: c.RequestRecovery) Allocator.Error![]const c.Message {
        const latest = try task_record.keepLatest(a, try log.messagesFor(a, null, rec));
        const out = try a.alloc(c.Message, latest.len);
        for (out, latest) |*to, *m| to.* = try m.clone(a);
        return out;
    }

    fn lookAgain(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        cast(ctx.?).awaitShells();
    }

    fn closed(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        cast(ctx.?).moveOut();
    }

    /// Removes the worktree when the agent left nothing there. Not while its
    /// commands may still write: then the worktree waits with it.
    fn moveOut(x: *Child) void {
        const s = x.s;
        const home = x.home orelse return x.record();
        // Agents that it started can go on there; `tidy` looks after them.
        if (x.parking or s.tasks.worksIn(home.w.root)) {
            if (x.tree) |*t| t.note = home.note(x.arena.allocator(), s.homes.host.config_dir_name, true) catch null;
            return x.record();
        }
        x.home = null;
        x.leaving = home; // valid until the continuation returns
        s.homes.leave(home, !s.tasks.ownsLiveShell(&x.agent_id), .{ .ctx = x, .func = struct {
            fn on(ctx: ?*anyopaque, _: *Runtime, r: Runtime.Result) void {
                const y = cast(ctx.?);
                if (y.tree) |*t| {
                    t.kept = !r.ok;
                    t.note = y.leaving.?.note(y.arena.allocator(), y.s.homes.host.config_dir_name, t.kept) catch null;
                }
                y.record();
            }
        }.on });
    }

    fn record(x: *Child) void {
        // It has no record, but what `saveMeta` was given still needs `x`.
        if (!x.register_task or x.fork != null) return x.s.recorder.barrier(.{ .ctx = x, .func = over }) catch x.finish();
        const killed = if (x.background) x.stopped() else x.terminate == .aborted;
        const text = std.fmt.allocPrint(x.arena.allocator(), "Agent \"{s}\" {s}", .{
            if (util.trimSpace(x.description).len > 0) x.description else x.d.name,
            switch (x.terminate) {
                .goal => "finished",
                .max_turns => "reached its turn limit",
                .aborted => "cancelled",
                .timeout, .failed, .not_started => "failed",
            },
        }) catch null;
        const status: task_record.Status = if (killed) .cancelled else if (x.terminate == .goal or x.terminate == .max_turns) .completed else .failed;
        x.save(status, text, .{ .ctx = x, .func = over }) catch x.finish();
    }

    fn over(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        cast(ctx.?).finish();
    }

    /// Tells everybody and frees the agent.
    fn finish(x: *Child) void {
        const s = x.s;
        const used: types.Usage = if (x.scope) |scope| scope.usage.total() else .{};
        const o: Outcome = .{
            .terminate = x.terminate,
            .agent_id = &x.agent_id,
            .agent_type = x.d.name,
            .final_text = x.final_text,
            .error_text = x.error_text,
            .failure = x.failure,
            .max_turns = x.d.max_turns,
            .output_path = x.output_path,
            .transcript_path = x.transcript_path,
            .tokens = used.input + used.output,
            .tool_uses = if (x.scope) |scope| scope.tool_uses else 0,
            .duration_ms = @intCast(util.monoMs(s.rt.io) - x.started_ms),
            .worktree = if (x.tree) |t| (if (t.kept) .{ .path = t.path, .branch = t.branch } else null) else null,
            .note = if (x.tree) |t| t.note else null,
        };
        // The next run gets it, or `tidy` when there is none.
        if (x.home) |home| {
            x.home = null;
            s.homes.park(home);
        }
        // A refused question that stops only the agent is a failure of its own.
        const killed = x.terminate == .aborted and x.stopped();
        // Stopped after the record of its end was written.
        if (x.register_task and x.background and x.fork == null) if (x.task) |t| if (t.status == .killed) x.save(.cancelled, null, .{}) catch {};
        const messages = s.tasks.inbox.takeKind(&x.agent_id, .messages, x.arena.allocator()) catch &.{};
        const waiting = x.parking and !x.stopped() and s.tasks.waitsForShell(&x.agent_id);
        if (!waiting) s.tasks.inbox.purge(&x.agent_id);
        const mine = x.register_task and !killed and (if (x.task) |t| t.status == .running else false) and !s.tasks.closing;
        const full: ?[]const u8 = if (x.background and (o.terminate == .goal or o.terminate == .max_turns)) modelText(x.arena.allocator(), &o) catch null else null;
        if (x.register_task) {
            _ = s.tasks.settle(x.key, x.run, .{
                .waiting_for_shell = waiting,
                .status = if (killed) .killed else switch (x.terminate) {
                    .goal, .max_turns => .completed,
                    else => .failed,
                },
                // As in a tool result, only the error counts then.
                .result = full orelse if (x.background) x.error_text else x.final_text orelse x.error_text,
                .max_turns = if (x.terminate == .max_turns) x.d.max_turns else null,
                .usage = .{ .tokens = o.tokens, .tool_uses = o.tool_uses, .duration_ms = o.duration_ms },
                .worktree_path = if (o.worktree) |w| w.path else null,
                .worktree_branch = if (o.worktree) |w| w.branch else null,
                .note = o.note,
            });
        }
        if (x.slot) |*slot| slot.release();
        x.releaseServers();
        s.hooks.clearScoped(&x.agent_id);
        s.registry.dropAgent(&x.agent_id);
        s.skills.dropAgent(&x.agent_id);
        s.mcp.dropAgent(&x.agent_id);
        if (x.holding) s.mcp.letGo();
        if (x.done) |done| done.func(done.ctx, s.rt, &o);
        if (mine) if (s.ended) |f| f.func(f.ptr, &.{ .agent_id = &x.agent_id, .messages = messages, .history = x.kept });
        if (x.jit_cursor) |*cur| cur.deinit();
        if (x.scope) |scope| {
            // Agents that it started can go on, and look at what it had.
            if (scope.refs > 1) scope.tools = scope.tools.clone(scope.arena.allocator()) catch &no_tools;
            scope.release();
        }
        x.parent.release();
        if (x.history) |*h| h.deinit();
        x.arena.deinit();
        s.rt.gpa.destroy(x);
    }
};

// ---- tests ------------------------------------------------------------------
// How agents run is tested in `subagent_test.zig`.

test "subagent: what the parent reads" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: Outcome = .{ .terminate = .goal, .agent_id = "a1", .agent_type = "Explore", .output_path = "/o", .transcript_path = "", .tokens = 0, .tool_uses = 0, .duration_ms = 0, .max_turns = 3 };
    var o = base;
    try std.testing.expectEqualStrings(nothing_said, (try report(a, &o)).content.string);
    o.final_text = "found";
    const good = try report(a, &o);
    try std.testing.expect(!good.is_error and std.mem.eql(u8, good.content.string, "found"));
    try std.testing.expectEqualStrings("found", json.str(good.structured.?, "content"));
    o.terminate = .max_turns;
    const cut = try report(a, &o);
    try std.testing.expect(!cut.is_error and std.mem.endsWith(u8, cut.content.string, "\n\nPartial result:\nfound"));
    try std.testing.expectEqual(3, json.int(json.get(cut.structured.?, "terminationDetails").?, "maxTurns"));
    o = base;
    o.terminate = .failed;
    o.error_text = "no";
    const bad = try report(a, &o);
    try std.testing.expect(bad.is_error and json.get(bad.structured.?, "transcriptPath") == null);
    try std.testing.expectEqualStrings("Agent did not complete its task (ERROR).\n\nno", bad.content.string);
    try std.testing.expectEqualStrings("no", json.str(bad.structured.?, "apiError"));
    o.terminate = .not_started;
    const never = try report(a, &o);
    try std.testing.expect(!never.is_error and json.get(never.structured.?, "agentId") == null);
    try std.testing.expectEqualStrings("Agent 'Explore' failed. Error: no", never.content.string);
    for ([_][]const u8{ "fork", "Fo-rk", " FORK" }) |s| try std.testing.expect(isFork(s));
    for ([_][]const u8{ "", "for", "forks" }) |s| try std.testing.expect(!isFork(s));
}

test "subagent: Agent tool description adapts to view, SendMessage, lean mode, and empty agents" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rt = try c.Runtime.init(std.testing.allocator, std.testing.io, .{ .env = &env });
    defer rt.deinit();
    const reg = try Registry.init(std.testing.allocator, .{});
    defer reg.destroy();
    const engine = try Engine.init(rt, .{
        .settings = .{ .merged = json.emptyObject(), .layers = .initFill(json.emptyObject()), .warnings = &.{} },
        .home = "/tmp",
        .data = undefined,
        .config_dir_name = ".qoder",
    });
    defer engine.deinit();

    var agents: Agents = undefined;
    agents.registry = reg;
    agents.engine = engine;
    agents.sessions = true;
    agents.messages = true;
    agents.lean = false;
    const t = try agents.tool(a);

    // Without Read/Grep, recommends Bash; without SendMessage in view, omits continuation note even when globally enabled.
    const no_rg = try t.vtable.describe.?(t.ptr, a, &.{ .names = &.{ "Agent", "Bash" } });
    try std.testing.expect(std.mem.find(u8, no_rg, "Bash for a direct text search") != null);
    try std.testing.expect(std.mem.find(u8, no_rg, "Read for a known path") == null);
    try std.testing.expect(std.mem.find(u8, no_rg, "cannot be continued from here") != null);

    // With SendMessage in view, includes continuation note using agent ID.
    const with_msg = try t.vtable.describe.?(t.ptr, a, &.{ .names = &.{ "Agent", "Bash", "Grep", "Read", "SendMessage" } });
    try std.testing.expect(std.mem.find(u8, with_msg, "use SendMessage with the agent's ID;") != null);

    // When every registered agent type is denied, returns only the base intro.
    const all_denied = try t.vtable.describe.?(t.ptr, a, &.{
        .names = &.{ "Agent", "Bash", "Grep", "Read" },
        .denied_agent_types = &.{ "general-purpose", "Explore", "Plan" },
    });
    try std.testing.expect(std.mem.find(u8, all_denied, "Usage notes:") == null);
    try std.testing.expect(std.mem.find(u8, all_denied, "Available agent types are listed in <system-reminder>") != null);

    // Lean mode omits "## When not to use" and still reflects SendMessage availability.
    agents.lean = true;
    const lean_t = try agents.tool(a);
    const lean_no_msg = try lean_t.vtable.describe.?(lean_t.ptr, a, &.{ .names = &.{ "Agent", "Read" } });
    const lean_with_msg = try lean_t.vtable.describe.?(lean_t.ptr, a, &.{ .names = &.{ "Agent", "Read", "SendMessage" } });
    try std.testing.expect(std.mem.find(u8, lean_no_msg, "## When not to use") == null);
    try std.testing.expect(std.mem.find(u8, lean_no_msg, "cannot be continued from here") != null);
    try std.testing.expect(std.mem.find(u8, lean_with_msg, "Use SendMessage with the agent's ID to continue") != null);
}
