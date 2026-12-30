//! The headless session: takes prompts from the arguments and stdin, runs one
//! Turn per prompt, emits `init` and `result`, and decides the exit code.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const providers = @import("../config/providers.zig");
const select_mod = @import("../model/select.zig");
const ultracode_mod = @import("../workflow/ultracode.zig");
const workflow_tool = @import("../workflow/tool.zig");
const types = @import("../model/types.zig");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const time = @import("../base/time.zig");
const util = @import("../base/util.zig");
const errors = @import("../model/errors.zig");
const args_mod = @import("args.zig");
const attachment = @import("attachment.zig");
const exit_code = @import("exit_code.zig");
const input = @import("input.zig");
const signals = @import("signals.zig");
const Emitter = @import("../protocol/Emitter.zig");
const Turn = @import("../runtime/Turn.zig");
const Tasks = @import("../runtime/tasks.zig");
const Engine = @import("../permission/Engine.zig");
const Store = @import("../session/store.zig").Store;
const WorktreeSession = @import("../session/worktree_session.zig").WorktreeSession;
const compact = @import("../agent/compact.zig");
const Compactor = compact.Compactor;
const prompt = @import("../agent/prompt.zig");
const plan_mod = @import("../agent/plan.zig");
const GoalManager = @import("../goal/Manager.zig").Manager;
const goal_command = @import("../goal/command.zig");
const attachments = @import("../agent/attachments.zig");
const agent_registry = @import("../agent/registry.zig");
const InputQueue = @import("../protocol/InputQueue.zig");
const origin = @import("../agent/origin.zig");
const instructions = @import("../agent/instructions.zig");
const jit_instructions = @import("../agent/jit_instructions.zig");
const language_mod = @import("../agent/language.zig");
const git_context = @import("../agent/git_context.zig");
const subagent = @import("../agent/subagent.zig");
const Agents = subagent.Agents;
const fork = @import("../agent/fork.zig");
const toolset = @import("../agent/toolset.zig");
const Definition = @import("../agent/definition.zig").Definition;
const Background = @import("../agent/background.zig");
const wind_down = @import("../agent/wind_down.zig");
const HookEngine = @import("../hooks/Engine.zig");
const hook_types = @import("../hooks/types.zig");
const McpClient = @import("../mcp/Client.zig");
const McpManager = @import("../mcp/Manager.zig");
const mcp_names = @import("../mcp/names.zig");
const mcp_prompts = @import("../mcp/prompts.zig");
const mcp_tools = @import("../mcp/tools.zig");
const ToolHost = @import("../tools/Host.zig");
const CronManager = @import("../tools/cron/manager.zig").Manager;
const task_store_mod = @import("../tools/task_store.zig");
const task_list = @import("../tools/task_list.zig");
const Catalog = @import("../skills/Catalog.zig");
const listing = @import("../skills/listing.zig");
const body = @import("../skills/body.zig");
const slash = @import("../skills/slash.zig");
const skill_tool = @import("../skills/tool.zig");
const SkillTool = skill_tool.SkillTool;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Runtime = c.Runtime;
const Block = types.Block;

/// The first problem with the combination of flags, or null.
pub fn incompatibility(a: args_mod.Args, format: args_mod.OutputFormat) ?[]const u8 {
    const stream = format == .@"stream-json";
    if (a.input_format == .@"stream-json" and !stream)
        return "Error: --input-format=stream-json requires output-format=stream-json.";
    if (a.include_partial_messages and !stream)
        return "Error: --include-partial-messages requires --print and --output-format=stream-json.";
    if (a.forward_subagent_text and !stream)
        return "Error: --forward-subagent-text requires --print and --output-format=stream-json.";
    if (a.replay_user_messages and !(stream and a.input_format == .@"stream-json"))
        return "Error: --replay-user-messages requires both --input-format=stream-json and --output-format=stream-json.";
    return null;
}

pub const Options = struct {
    args: args_mod.Args,
    env: *const std.process.Environ.Map,
    /// Configured provider catalog, used to check model vision capability for `@` PDF attachments.
    catalog: providers.Catalog = .{},
    /// Optional model selector used to evaluate active model/effort for ultracode.
    selector: ?*const select_mod.Selector = null,
    /// Session-level ultracode request (`--reasoning-effort ultracode` or `settings.ultracode`).
    ultracode_enabled: bool = false,
    /// `settings.workflowKeywordTriggerEnabled !== false`.
    workflow_keyword_trigger_enabled: bool = true,
    /// Session ultracode reminder state (tracks enter/maintenance/exit cadence).
    ultracode: ?*ultracode_mod.SessionState = null,
    /// Normalized preferred reply language from `settings.language`.
    language: ?[]const u8 = null,
    /// Session reply-language reminder state (tracks resumed QC attachments & cadence).
    language_state: ?*language_mod.SessionState = null,
    user_root: []const u8,
    home: []const u8 = "",
    /// Name of the project configuration directory (usually `.qoder`).
    config_dir_name: []const u8 = ".qoder",
    /// Glob patterns or absolute paths excluded via `settings.agentsMdExcludes`.
    agents_md_excludes: []const []const u8 = &.{},
    /// Absolute, with symbolic links resolved.
    cwd: []const u8,
    model_display: []const u8,
    /// The model id sent to the provider.
    model_wire: []const u8,
    system: []const Block,
    stderr: *Io.Writer,
    engine: *Engine,
    plan: ?*plan_mod.PlanState = null,
    goal: ?*GoalManager = null,
    /// Holds the conversation so far when a session is resumed.
    store: *Store,
    /// Main-session worktree state (EnterWorktree / ExitWorktree), if wired.
    worktree_session: ?*WorktreeSession = null,
    tasks: *Tasks,
    task_store: ?*const task_store_mod.TaskStore = null,
    cron: ?*CronManager = null,
    resumed: bool = false,
    /// The conversation so far says where it takes place.
    introduced: bool = false,
    /// Custom display name from `-n`/`--name` or restored/inherited from the transcript.
    custom_title: ?[]const u8 = null,
    /// For `init` frames.
    output_style: []const u8 = "default",
    capabilities: []const []const u8 = &.{},
    mcp_servers: []const c.InitInfo.McpServer = &.{},
    mcp: *McpManager,
    /// How long the first request waits for MCP servers.
    mcp_budget_ms: u64 = McpManager.default_budget_ms,
    registry: *c.Registry,
    skills: *Catalog,
    skill_tool: *SkillTool,
    skill_budget: listing.Budget = .{},
    agents: *Agents,
    background: *Background,
    /// What the main conversation is; see `becomeAgent`.
    main_agent: ?*const Definition = null,
    /// `initialPrompt` of that agent; stands before the prompt of a text run.
    initial_prompt: []const u8 = "",
    /// Tools that exist but must not be shown to the model.
    hidden_tools: []const []const u8 = &.{},
    hooks: *HookEngine,
    hook_diagnostics: []const hook_types.Diagnostic = &.{},
    /// A settings file could not be read, so hooks may be missing.
    hooks_incomplete: bool = false,
    /// Compaction limits (env overrides + `compression.autoCompact.maxConsecutiveFailures`).
    compaction: ?compact.Limits = null,
    /// Prepared `--attachment` paths and `@path` prefix for the initial prompt.
    attachments: attachment.Prepared = .{},
};

/// Takes over where the input comes from: the SDK control session.
pub const Driver = struct {
    ptr: *anyopaque,
    /// Runs until there is no more input. Called instead of reading stdin.
    run: *const fn (*anyopaque) error{OutOfMemory}!void,
    /// Input that waits, and running it. Used while background tasks end.
    waiting: *const fn (*anyopaque) bool,
    next: *const fn (*anyopaque) error{OutOfMemory}!void,
    /// Joins a running Turn after its tool results.
    drain: *const fn (*anyopaque, Allocator) Allocator.Error![]const c.PendingInput,
    /// After the `init` frame of a submission.
    announced: *const fn (*anyopaque) void,
    /// Before a result is written.
    finishing: *const fn (*anyopaque, *const c.TurnResult) void,
};

const max_title_bytes = 1000;
const store_flush_ms = 500;

pub const Session = struct {
    rt: *Runtime,
    arena: std.heap.ArenaAllocator,
    svc: *const c.Services,
    emitter: *Emitter,
    scope: *c.Scope,
    o: Options,
    compactor: Compactor,
    before_request: [1]c.BeforeRequest,
    driver: ?Driver = null,
    /// The id the host gave the message that is being submitted.
    message_uuid: ?[]const u8 = null,
    /// Results are not written any more; a protocol error is reported instead.
    silenced: bool = false,

    context: Context = .{},
    /// Ephemeral startup instructions projected onto outbound requests.
    startup_instructions: instructions.StartupBlocks = .{},
    /// True once the initial startup instructions have been collected and seeded.
    startup_ready: bool = false,
    jit_rules: jit_instructions.Tracker,
    /// Fallback language state when `Options.language_state` is null.
    fallback_language_state: language_mod.SessionState = .{},
    /// The next user message is the first one of the session.
    first: bool = true,
    /// What the SessionStart hooks say; goes in front of the next message.
    greeting: []const Block = &.{},
    /// Optional `hookSpecificOutput.initialUserMessage` from SessionStart.
    initial_user_message: ?[]const u8 = null,
    /// True after `init` was emitted for the upcoming turn and before `finish`.
    announced_pending: bool = false,
    /// The SessionStart hooks ran.
    begun: bool = false,
    /// The MCP servers were started.
    connected: bool = false,
    /// The model was told about skills and servers since the start.
    caught_up: bool = false,
    /// The records that start a session were written.
    noted: bool = false,
    /// The start of the latest prompt, the title of the session.
    title_buf: [max_title_bytes]u8 = undefined,
    title_len: usize = 0,
    /// User-supplied or inherited custom session title, re-emitted at tail.
    custom_title: ?[]const u8 = null,
    turn_done: bool = false,
    turn_running: bool = false,
    /// True once `Turn` has called `onDone` and is waiting on transcript flush/report.
    turn_finishing: bool = false,
    failed: bool = false,
    /// Nothing that happens later can succeed, such as a wrong key.
    hopeless: bool = false,
    /// The running Turn answers a background task or another agent.
    answering: ?c.InputKind = null,
    /// What background tasks and agents sent and no request has seen yet. A
    /// driver has a queue of its own.
    queue: InputQueue,
    /// The latest result, copied. The json format prints only one: the first
    /// that failed, which also decides the exit code, or else the last.
    result_arena: std.heap.ArenaAllocator,
    result: ?c.TurnResult = null,
    /// What agents used since the last result.
    agent_arena: std.heap.ArenaAllocator,
    agent_usage: types.UsageByModel = .{},
    compacted: ?compact.Outcome = null,
    /// Set for input that ends the process with this code.
    fatal: ?u8 = null,

    // stream-json input
    line_number: usize = 0,
    current: ?input.LineReader.Received = null,
    /// The input thread may still be blocked in a read that nothing can
    /// interrupt: the process must exit without tearing down the runtime.
    abandoned_reader: bool = false,
    /// Background tasks did not end in time: the same.
    stuck: bool = false,
    /// Set by the driver when the current user message had string `message.content`.
    replay_string: bool = false,
    /// Set by the final transcript flush barrier.
    store_flushed: bool = false,
    /// `Engine.changes` when `chooseTools` last rebuilt `scope.tools`.
    engine_changes: u64 = 0,
    /// Per-query request_set_id shared between UserPromptSubmit and QueryEnd.
    current_request_set_id: ?ids.Uuid = null,
    /// QueryEnd reason and last resolved model key captured from the current turn
    /// independently of `s.result` (which stays pinned on the first error in json mode).
    last_turn_reason: []const u8 = "",
    last_turn_model: ?[]u8 = null,
    /// File paths that have already emitted InstructionsLoaded since start / last compact.
    instructions_hook_fired: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(s: *Session, rt: *Runtime, svc: *const c.Services, emitter: *Emitter, scope: *c.Scope, o: Options) void {
        s.* = .{
            .rt = rt,
            .arena = .init(rt.gpa),
            .svc = svc,
            .emitter = emitter,
            .scope = scope,
            .o = o,
            .jit_rules = .init(rt.gpa, rt.io, .{
                .user_root = o.user_root,
                .config_dir_name = o.config_dir_name,
                .user = hasSource(o.args.setting_sources, .user),
                .project = hasSource(o.args.setting_sources, .project),
                .agents_md_excludes = o.agents_md_excludes,
                .engine = o.engine,
                .scope = scope,
            }),
            .first = !o.introduced,
            .custom_title = o.custom_title,
            .queue = .init(rt.gpa),
            .result_arena = .init(rt.gpa),
            .agent_arena = .init(rt.gpa),
            .compactor = .{
                .rt = rt,
                .svc = svc,
                .log = o.store.log(),
                .system = o.system,
                .limits = o.compaction orelse .fromEnv(o.env),
                .engine = o.engine,
                .store = o.store,
            },
            .before_request = undefined,
            .engine_changes = o.engine.changes,
        };
        s.before_request = .{s.compactor.beforeRequest()};
        s.jit_rules.opts.on_loaded = .{ .ptr = s, .func = onJitInstructionLoaded };
        s.compactor.project_messages = .{ .ptr = s, .func = projectMessages };
        s.compactor.retell = .{ .ptr = s, .func = retell };
        if (o.plan != null or o.goal != null) o.engine.on_mode_change = .{ .ptr = s, .func = onModeChange };
        if (o.goal) |g| g.bindCheckinRuntime(.{
            .ptr = s,
            .is_busy = checkinIsBusy,
            .has_pending_input = checkinHasPendingInput,
            .has_pending_notification = checkinHasPendingNotification,
            .get_tasks = checkinGetTasks,
            .enqueue = checkinEnqueue,
        });
        o.tasks.main_input = s.queue.mainInput();
        if (o.cron) |cm| {
            cm.is_busy = .{ .ptr = s, .func = cronBusy };
            cm.deliver = .{ .ptr = s, .func = cronDeliver };
            cm.get_cwd = .{ .ptr = s, .func = cronCwd };
        }
        o.agents.used = .{ .ptr = s, .func = agentUsed };
        s.showAgents(o.args.include_partial_messages, o.args.forward_subagent_text);
        o.store.onBroken(s, onBroken);
        emitter.before_messages = .{ .ptr = s, .func = diagnose };
    }

    pub fn deinit(s: *Session) void {
        if (s.o.cron) |cm| {
            cm.stop();
            cm.is_busy = null;
            cm.deliver = null;
            cm.get_cwd = null;
        }
        if (s.o.goal) |g| g.dispose();
        s.o.engine.on_mode_change = null;
        s.o.tasks.main_input = null;
        s.o.agents.used = null;
        s.queue.deinit();
        s.clearInstructionsHookFired();
        s.instructions_hook_fired.deinit(s.rt.gpa);
        if (s.last_turn_model) |m| s.rt.gpa.free(m);
        s.jit_rules.deinit();
        s.context.deinit();
        s.result_arena.deinit();
        s.agent_arena.deinit();
        s.arena.deinit();
    }

    /// How much of agents the output has. The SDK can still change it.
    pub fn showAgents(s: *Session, partial: bool, text: bool) void {
        s.o.args.include_partial_messages = partial;
        s.o.args.forward_subagent_text = text;
        s.o.agents.include_partial = partial;
        s.o.agents.forward_text = text;
    }

    fn agentUsed(ptr: *anyopaque, u: *const types.UsageByModel) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        for (u.entries.items) |e| s.agent_usage.add(s.agent_arena.allocator(), e.model, e.usage) catch return; // only a statistic
    }

    fn onBroken(ctx: *anyopaque, reason: []const u8) void {
        const s: *Session = @ptrCast(@alignCast(ctx));
        s.say("Warning: the session cannot be saved ({s}). It continues in memory; resuming it later will miss what follows.", .{reason});
    }

    /// Runs the whole session and returns the exit code.
    pub fn run(s: *Session) error{OutOfMemory}!u8 {
        defer signals.remove();
        if (s.driver) |d| {
            signals.install(s.rt);
            try d.run(d.ptr);
        } else if (s.o.args.input_format == .@"stream-json") try s.runLines() else try s.runText();
        if (s.o.cron) |cm| cm.stop();
        try s.windDown();
        if (s.o.goal) |g| g.dispose();
        s.o.hooks.endBackground();
        try s.flushStore();
        try s.end();
        if (s.emitter.format == .json) if (s.result) |*r| s.emitter.emit(s.scope, .{ .result = r });
        return s.finalExitCode(signals.received());
    }

    fn finalExitCode(s: *Session, sig: ?u8) u8 {
        if (sig) |code| return code;
        if (s.emitter.oversized) {
            s.say("Error: an output line is larger than {d} MiB.", .{Emitter.max_frame_bytes >> 20});
            return exit_code.failure;
        }
        if (s.emitter.lost) |e| {
            s.say("Error: cannot write the output: {t}.", .{e});
            return exit_code.failure;
        }
        if (s.emitter.broken) return exit_code.success; // the reader left; nothing went wrong here
        return s.fatal orelse if (s.failed) exit_code.failure else exit_code.success;
    }

    fn onStoreFlushed(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        @as(*Session, @ptrCast(@alignCast(ctx.?))).store_flushed = true;
    }

    /// Bounded transcript flush before SessionEnd hooks and exit, so buffered
    /// entries are durable even when `app.leave_now` skips `store.deinit()`.
    fn flushStore(s: *Session) error{OutOfMemory}!void {
        s.store_flushed = false;
        const log = s.o.store.log();
        log.vtable.barrier(log.ptr, .{ .ctx = s, .func = onStoreFlushed });
        const limit = util.monoMs(s.rt.io) + store_flush_ms;
        while (!s.store_flushed and util.monoMs(s.rt.io) < limit) {
            const id = try s.rt.after(50, .{});
            s.rt.pumpOnce();
            s.rt.cancelTimer(id);
        }
    }

    pub fn say(s: *Session, comptime fmt: []const u8, args: anytype) void {
        s.o.stderr.print(fmt ++ "\n", args) catch {};
        s.o.stderr.flush() catch {};
    }

    // ---- input --------------------------------------------------------------

    fn runText(s: *Session) error{OutOfMemory}!void {
        const a = s.arena.allocator();
        var text = try attachment.prependPrefix(a, s.o.args.prompt orelse "", s.o.attachments.prefix);
        const stdin: Io.File = .stdin();
        if (!(stdin.isTty(s.rt.io) catch false)) {
            const patience: ?u31 = if (text.len > 0) input.silence_ms else null;
            const piped = input.readText(a, s.rt.io, stdin, patience) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooLong => {
                    s.say("Error: stdin is larger than {d} MiB.", .{input.max_text_bytes >> 20});
                    s.fatal = exit_code.input;
                    return;
                },
                error.ReadFailed => "", // a closed stdin counts as empty
                error.Silent => blk: {
                    s.say("Warning: no data on stdin for {d} seconds, going on with the prompt alone. Use < /dev/null to skip the wait.", .{input.silence_ms / 1000});
                    break :blk "";
                },
            };
            // Not earlier: alone it is no reason to stop waiting for stdin.
            text = try s.withInitial(a, text);
            if (piped.len > 0) text = if (text.len > 0) try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ piped, text }) else piped;
        } else text = try s.withInitial(a, text);
        if (text.len == 0) {
            if (!s.o.hooks.hasEvent(.SessionStart)) {
                s.fatal = exit_code.input;
                return;
            }
            signals.install(s.rt);
            try s.context.start(s);
            s.announce();
            try s.begin();
            const init_msg = s.takeInitialUserMessage() orelse {
                s.fatal = exit_code.input;
                return;
            };
            const init_blocks = [_]Block{.{ .text = .{ .text = init_msg } }};
            return s.submit(&init_blocks);
        }
        // Not earlier: until here a signal should simply end the process.
        signals.install(s.rt);
        try s.context.start(s);
        const blocks = [_]Block{.{ .text = .{ .text = text } }};
        try s.submit(&blocks);
    }

    fn takeInitialUserMessage(s: *Session) ?[]const u8 {
        const msg = s.initial_user_message orelse return null;
        s.initial_user_message = null;
        return if (util.trimSpace(msg).len > 0) msg else null;
    }

    fn withInitial(s: *const Session, a: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
        const first = s.o.initial_prompt;
        if (first.len == 0) return text;
        return if (text.len > 0) std.fmt.allocPrint(a, "{s}\n\n{s}", .{ first, text }) else first;
    }

    fn runLines(s: *Session) error{OutOfMemory}!void {
        signals.install(s.rt);
        const reader = try std.heap.page_allocator.create(LineSource); // may outlive the session
        reader.* = .{ .s = s, .r = .{ .rt = s.rt, .file = .stdin(), .on_line = LineSource.onLine } };
        reader.r.start() catch {
            s.say("Error: cannot start the input thread.", .{});
            s.fatal = exit_code.failure;
            return;
        };
        while (true) {
            while (s.current == null) {
                if (s.rt.root_cancel.requested()) {
                    s.abandoned_reader = true;
                    return;
                }
                if (s.ready(&s.queue)) try s.answerNext() else s.rt.pumpOnce();
            }
            const received = s.current.?;
            s.current = null;
            const more = try s.handleLine(received);
            if (received != .line) break;
            if (!more) {
                s.abandoned_reader = true;
                return;
            }
            reader.r.next();
        }
        reader.r.join();
        std.heap.page_allocator.destroy(reader);
    }

    /// Returns false to stop reading.
    fn handleLine(s: *Session, received: input.LineReader.Received) error{OutOfMemory}!bool {
        const line = switch (received) {
            .end => return false,
            .too_long => {
                s.say("Error: stream-json input line is larger than {d} MiB.", .{input.max_line_bytes >> 20});
                s.fatal = exit_code.input;
                return false;
            },
            .line => |l| l,
        };
        s.line_number += 1;
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        switch (try input.parseLineWithScratch(a, s.rt.gpa, line)) {
            .skip => return true,
            .malformed => {
                const chars = std.unicode.calcUtf16LeLen(line) catch line.len;
                s.reject(try std.fmt.allocPrint(a, "API Error: invalid_stream_json: stream-json input line {d} ({d} chars)", .{ s.line_number, chars }), null);
                return false;
            },
            .image_error => |why| {
                s.announce();
                s.rejectImage(why);
                return !s.rt.root_cancel.requested();
            },
            .rejected => |why| {
                s.say("{s}", .{why});
                s.fatal = exit_code.input;
                return false;
            },
            .user => |u| {
                try s.context.start(s);
                try s.submitWithImageMeta(u.blocks, u.image_metadata);
                return !s.rt.root_cancel.requested();
            },
        }
    }

    // ---- MCP servers --------------------------------------------------------

    /// Starts the servers, once, and waits for them as long as the budget says.
    pub fn connect(s: *Session) error{OutOfMemory}!void {
        if (s.connected) return;
        s.connected = true;
        var done = false;
        try s.o.mcp.start(s.o.mcp_budget_ms, .{ .ctx = &done, .func = struct {
            fn on(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
                @as(*bool, @ptrCast(ctx.?)).* = true;
            }
        }.on });
        s.rt.pumpUntil(&done);
        const a = s.arena.allocator();
        const late = try s.o.mcp.unsettled(a);
        if (late.len > 0 and !s.rt.root_cancel.requested()) s.say("[mcp] going on without waiting any longer for: {s}", .{try std.mem.join(a, ", ", late)});
        try s.refresh();
    }

    /// Makes the tools that servers offer now visible. No tool may be running.
    pub fn refresh(s: *Session) error{OutOfMemory}!void {
        // Hold retired/replaced tool arenas until `chooseTools` replaces `s.scope.tools`.
        s.o.mcp.hold();
        {
            defer s.o.mcp.letGo();
            const synced = try s.o.mcp.sync();
            if (synced or s.o.engine.changes != s.engine_changes) try s.chooseTools();
        }
        s.o.mcp.reclaim();
    }

    /// The main conversation is an agent of this type from now on: it has the
    /// tools of the definition. Model and prompt are up to the caller.
    pub fn becomeAgent(s: *Session, d: *const Definition) error{OutOfMemory}!void {
        s.o.main_agent = d;
        try s.chooseTools();
    }

    fn chooseTools(s: *Session) error{OutOfMemory}!void {
        const a = s.arena.allocator();
        var hidden: std.ArrayList([]const u8) = .empty;
        for (s.o.registry.entries.items) |*e| {
            // Rules name a tool by its server, also when the host renamed it.
            const t = mcp_tools.bound(&e.tool);
            const name = if (t) |x| x.qualified else e.tool.spec.name;
            if ((try s.o.engine.hiddenTools(a, &.{name})).len > 0) try hidden.append(a, e.tool.spec.name);
        }
        try hidden.appendSlice(a, s.o.hidden_tools);
        const limits: toolset.MainLimits = if (s.o.main_agent) |d| try toolset.mainLimits(a, d, s.o.registry) else .{};
        try hidden.appendSlice(a, limits.deny);
        s.scope.tools = try c.ToolView.mainView(a, s.o.registry, .{ .deny = hidden.items, .deny_agent_types = limits.deny_types, .allow_agent_types = limits.allow_types });
        s.engine_changes = s.o.engine.changes;
    }

    /// For `init` frames.
    fn describeServers(s: *Session, a: Allocator) Allocator.Error![]const c.InitInfo.McpServer {
        const list = try s.o.mcp.statuses(a);
        const out = try a.alloc(c.InitInfo.McpServer, list.len);
        for (out, list) |*x, y| x.* = .{ .name = y.name, .status = switch (y.status) {
            .auth_required => "needs-auth",
            .disabled, .blocked => "disconnected",
            else => |t| @tagName(t),
        } };
        return out;
    }

    fn projectMessages(ptr: *anyopaque, a: Allocator, messages: []const types.Message) Allocator.Error![]const types.Message {
        const s: *Session = @ptrCast(@alignCast(ptr));
        return instructions.projectMessages(a, messages, s.startup_instructions);
    }

    fn reuseOrDupe(a: Allocator, existing: ?[]const u8, next: ?[]const u8) Allocator.Error!?[]const u8 {
        const text = next orelse return null;
        if (existing) |cur| if (std.mem.eql(u8, cur, text)) return cur;
        return try a.dupe(u8, text);
    }

    fn applyCollectedInstructions(s: *Session, collected: instructions.Collected) Allocator.Error!void {
        const a = s.arena.allocator();
        const inst = try reuseOrDupe(a, s.startup_instructions.instructions, collected.instructions);
        const rules = try reuseOrDupe(a, s.startup_instructions.model_decision_rules, collected.model_decision_rules);
        s.startup_instructions = .{ .instructions = inst, .model_decision_rules = rules };
        s.o.agents.shareInstructions(inst);
        try s.jit_rules.replaceStartup(collected.loaded_paths, collected.rule_bytes_used, collected.agents_md_bytes_used);
    }

    fn clearInstructionsHookFired(s: *Session) void {
        var it = s.instructions_hook_fired.keyIterator();
        while (it.next()) |k| s.rt.gpa.free(k.*);
        s.instructions_hook_fired.clearRetainingCapacity();
    }

    fn fireInstructionsLoadedOnce(s: *Session, fields: HookEngine.InstructionsLoadedFields) void {
        if (!s.o.hooks.enabled or !s.o.hooks.hasEvent(.InstructionsLoaded)) return;
        if (s.instructions_hook_fired.contains(fields.file_path)) return;
        const owned = s.rt.gpa.dupe(u8, fields.file_path) catch return;
        s.instructions_hook_fired.put(s.rt.gpa, owned, {}) catch {
            s.rt.gpa.free(owned);
            return;
        };
        s.o.hooks.fireInstructionsLoaded(s.scope, fields);
    }

    fn fireStartupInstructionsLoaded(s: *Session, collected: instructions.Collected, load_reason: []const u8) void {
        if (!s.o.hooks.enabled or !s.o.hooks.hasEvent(.InstructionsLoaded)) return;
        for (collected.loaded_files) |f| {
            if (f.parent_file_path != null) continue;
            const reason: []const u8 = if (f.globs.len > 0) "path_glob_match" else load_reason;
            s.fireInstructionsLoadedOnce(.{
                .file_path = f.path,
                .memory_type = f.memory_type,
                .load_reason = reason,
                .globs = if (f.globs.len > 0) f.globs else null,
            });
        }
        for (collected.loaded_files) |f| {
            const parent = f.parent_file_path orelse continue;
            s.fireInstructionsLoadedOnce(.{
                .file_path = f.path,
                .memory_type = f.memory_type,
                .load_reason = "include",
                .parent_file_path = parent,
            });
        }
    }

    fn onJitInstructionLoaded(ptr: *anyopaque, ev: jit_instructions.LoadedEvent) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        s.fireInstructionsLoadedOnce(.{
            .file_path = ev.file_path,
            .memory_type = ev.memory_type,
            .load_reason = ev.load_reason,
            .globs = if (ev.globs.len > 0) ev.globs else null,
            .trigger_file_path = ev.trigger_file_path,
            .parent_file_path = ev.parent_file_path,
        });
    }

    /// Awaits startup instruction collection once, emits any warnings, seeds
    /// JIT tracking and shares instructions with subagents.
    fn ensureStartupInstructions(s: *Session) error{OutOfMemory}!void {
        if (s.startup_ready) return;
        try s.context.start(s);
        s.rt.pumpUntil(&s.context.done);
        for (s.context.warnings.items) |w| s.say("{s}", .{w});
        try s.applyCollectedInstructions(s.context.collected);
        s.fireStartupInstructionsLoaded(s.context.collected, "session_start");
        s.startup_ready = true;
    }

    /// Re-reads startup instruction files from disk after compaction succeeds,
    /// matching QC `MemoryContextManager.refresh('compact')`.
    fn refreshStartupInstructions(s: *Session) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var warnings: std.ArrayList([]const u8) = .empty;
        const sources = s.o.args.setting_sources;
        const add_dirs = if (s.scope.workspace.write_roots.len > 1) s.scope.workspace.write_roots[1..] else &.{};
        const collected = instructions.collectDetailed(a, s.rt.io, .{
            .user_root = s.o.user_root,
            .cwd = s.o.cwd,
            .add_dirs = add_dirs,
            .agents_md_excludes = s.o.agents_md_excludes,
            .config_dir_name = s.o.config_dir_name,
            .user = hasSource(sources, .user),
            .project = hasSource(sources, .project),
            .warnings = &warnings,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        for (warnings.items) |w| s.say("{s}", .{w});
        try s.applyCollectedInstructions(collected);
        s.clearInstructionsHookFired();
        s.fireStartupInstructionsLoaded(collected, "compact");
        s.startup_ready = true;
    }

    /// After compaction.
    fn retell(ptr: *anyopaque, a: Allocator, pre_compact: []const types.Message) Allocator.Error![]const []const u8 {
        const s: *Session = @ptrCast(@alignCast(ptr));
        try s.refreshStartupInstructions();
        s.o.agents.registry.forget(null);
        s.o.mcp.forget(null);
        s.o.skills.forget(null);
        if (s.o.ultracode) |uc| uc.onCompact();
        const lang_replay = try s.languageState().postCompactReminder(a, pre_compact);
        s.languageState().onCompact();
        const log = s.o.store.log();
        const surviving = try log.vtable.messages(log.ptr, a, null);
        const jit_text = try s.jit_rules.reconcileAfterCompact(a, surviving);
        const list = try s.news(a);
        var out: std.ArrayList([]const u8) = .empty;
        if (try s.o.skills.invoked(a, null)) |texts| try out.append(a, texts);
        try out.appendSlice(a, list);
        if (jit_text) |text| try out.append(a, text);
        if (try s.planPostCompact(a)) |text| try out.append(a, text);
        if (lang_replay) |text| try out.append(a, text);
        return out.items;
    }

    fn languageState(s: *Session) *language_mod.SessionState {
        return s.o.language_state orelse &s.fallback_language_state;
    }

    fn languageReminder(s: *Session, a: Allocator) Allocator.Error!?[]const u8 {
        const log = s.o.store.log();
        const history = try log.vtable.messages(log.ptr, a, null);
        return s.languageState().reminder(a, s.o.language, history);
    }

    fn onModeChange(ptr: *anyopaque, mode: c.PermissionMode) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        if (s.o.goal) |g| g.syncPlanState(mode == .plan);
        const ps = s.o.plan orelse return;
        if (mode == .plan) {
            if (!ps.active) {
                Io.Dir.cwd().createDirPath(s.rt.io, ps.plans_dir) catch {};
                _ = ps.beginNewPlanIteration(s.rt.io) catch {};
                ps.enter();
                if (ps.planFilePath(s.arena.allocator(), s.rt.io)) |p| {
                    s.o.engine.setPlanFile(p) catch {};
                } else |_| {}
            }
        } else if (ps.active) {
            ps.exit();
        }
    }

    fn planReminders(s: *Session, a: Allocator, is_human_turn: bool) Allocator.Error![]const []const u8 {
        const ps = s.o.plan orelse return &.{};
        const log = s.o.store.log();
        const history = try log.vtable.messages(log.ptr, a, null);
        return ps.reminders(a, s.rt.io, history, .{
            .is_human_turn = is_human_turn,
            .has_plan_tools = s.scope.tools.contains("ExitPlanMode"),
            .agent_available = false,
        });
    }

    fn planPostCompact(s: *Session, a: Allocator) Allocator.Error!?[]const u8 {
        const ps = s.o.plan orelse return null;
        return ps.postCompactReminder(a, s.rt.io, .{
            .is_human_turn = false,
            .has_plan_tools = s.scope.tools.contains("ExitPlanMode"),
            .agent_available = false,
        });
    }

    /// Evaluates whether session UltraCode is currently active for `model_override` / `effort_override`
    /// and returns the enter/maintenance/exit reminder (if any) for an ordinary user prompt.
    fn ultracodeReminder(
        s: *Session,
        a: Allocator,
        model_override: ?[]const u8,
        effort_override: ?[]const u8,
    ) Allocator.Error!?[]const u8 {
        const uc = s.o.ultracode orelse return null;
        const sel: ?c.Selection = if (s.o.selector) |selector|
            selector.choose(a, .{
                .purpose = .main,
                .session_id = s.scope.session_id,
                .agent_id = null,
                .turn_index = 0,
                .main_key = s.scope.modelKey(),
                .requested_key = model_override,
                .effort = effort_override,
            }) catch null
        else if (s.scope.selection) |ptr|
            ptr.*
        else
            null;
        const active = if (sel) |chosen|
            ultracode_mod.isActive(
                s.o.ultracode_enabled,
                workflow_tool.isEnabled(s.o.env),
                s.scope.tools,
                chosen.model,
                chosen.params.effort,
                chosen.params.thinkingDisabled(),
            )
        else
            false;
        const log = s.o.store.log();
        const history = try log.vtable.messages(log.ptr, a, null);
        const rem = uc.reminder(active, history);
        uc.noteTurnCompleted(rem);
        return rem;
    }

    // ---- one submission -----------------------------------------------------

    pub fn announce(s: *Session) void {
        if (s.announced_pending) return;
        s.announced_pending = true;
        s.connect() catch {};
        s.refresh() catch {};
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const servers = if (s.driver != null) s.o.mcp_servers else s.describeServers(arena.allocator()) catch &.{};
        var declared: std.ArrayList([]const u8) = .empty;
        for (s.scope.tools.names) |n| if (s.o.registry.find(n)) |t| if (!t.deferred) declared.append(arena.allocator(), n) catch {};
        const a = arena.allocator();
        s.emitter.emit(s.scope, .{ .init = .{
            .skills = s.o.skills.names(a) catch &.{},
            .slash_commands = s.commandNames(a) catch &.{},
            .output_style = s.o.output_style,
            .cwd = s.scope.cwd,
            .model_display = s.o.model_display,
            .permission_mode = s.o.engine.effectiveMode(s.scope),
            .tools = declared.items,
            .mcp_servers = servers,
            .agents = s.o.agents.registry.active.keys(),
            .capabilities = s.o.capabilities,
        } });
    }

    fn commandNames(s: *Session, a: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(a, &slash.own);
        for (try s.o.skills.commands(a)) |x| try out.append(a, x.name);
        for (try s.o.mcp.sessionPrompts(a)) |p| try out.append(a, p.name);
        return out.items;
    }

    /// Starts collecting startup instructions (and first-message context when new).
    pub fn prepare(s: *Session) error{OutOfMemory}!void {
        try s.context.start(s);
    }

    /// Between Turns only: what the model sees from the next request on.
    pub fn setSystem(s: *Session, system: []const Block) void {
        s.o.system = system;
        s.compactor.system = system;
    }

    /// Writes a `runtime-config` metadata line reflecting the active model and
    /// effective main-session preferences (matching QC `recordTranscriptRuntimeConfig`).
    pub fn recordRuntimeConfig(s: *Session) error{OutOfMemory}!void {
        var scratch: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const prefs: providers.Preferences = if (s.o.selector) |sel|
            try sel.effectivePreferences(a, s.scope.model_key)
        else
            .{};
        const effort_val: json.Value = if (prefs.effort) |e| .{ .string = @tagName(e) } else .null;
        const window_val: json.Value = if (prefs.context_window) |w| .{ .integer = w } else .null;
        const gen_val = try providers.generationToJson(a, prefs);
        try s.o.store.note(.{
            .type = "runtime-config",
            .sessionId = s.scope.session_id,
            .model = s.scope.model_key,
            .reasoningEffort = effort_val,
            .contextWindow = window_val,
            .generation = gen_val,
            .timestamp = Io.Clock.real.now(s.rt.io).toMilliseconds(),
        });
    }

    /// Writes the records that belong to a new run and a new prompt.
    fn record(s: *Session, prompt_text: []const u8) error{OutOfMemory}!void {
        const store = s.o.store;
        const id = s.scope.session_id;
        if (!s.noted) {
            s.noted = true;
            try store.note(.{ .type = "workspace-directories", .sessionId = id, .directories = s.scope.workspace.write_roots });
            try s.recordRuntimeConfig();
            if (s.custom_title) |t| if (t.len > 0) {
                try store.note(.{ .type = "custom-title", .sessionId = id, .customTitle = t });
            };
        }
        if (prompt_text.len == 0) return;
        try store.note(.{ .type = "last-prompt", .sessionId = id, .lastPrompt = prompt_text });
        const title = util.cutUtf8(prompt_text, max_title_bytes);
        @memcpy(s.title_buf[0..title.len], title);
        s.title_len = title.len;
    }

    /// Writes the latest prompt and custom title again. `--list-sessions` reads
    /// only the end of the file, and what followed can be longer than that.
    fn repeatTitle(s: *Session) void {
        if (s.title_len > 0) {
            s.o.store.note(.{ .type = "last-prompt", .sessionId = s.scope.session_id, .lastPrompt = s.title_buf[0..s.title_len] }) catch {};
        }
        if (s.custom_title) |t| if (t.len > 0) {
            s.o.store.note(.{ .type = "custom-title", .sessionId = s.scope.session_id, .customTitle = t }) catch {};
        };
    }

    /// Runs one prompt to its result.
    pub fn submit(s: *Session, user: []const Block) error{OutOfMemory}!void {
        return s.submitWithImageMeta(user, &.{});
    }

    /// Runs one prompt to its result, appending any resized-image coordinate
    /// annotations as a trailing synthetic user message (matching QC
    /// `addImageMetadataMessage`).
    pub fn submitWithImageMeta(s: *Session, user: []const Block, image_metadata: []const []const u8) error{OutOfMemory}!void {
        s.hopeless = false; // the user may have done something about it
        s.announce();
        try s.begin();
        if (s.takeInitialUserMessage()) |init_msg| {
            const init_blocks = [_]Block{.{ .text = .{ .text = init_msg } }};
            try s.submitWithImageMeta(&init_blocks, &.{});
            if (s.failed or s.rt.root_cancel.requested()) return;
            s.announce();
        }
        if (s.driver) |d| d.announced(d.ptr);
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const command = try commandOf(a, s.rt.io, s.o.skills, user);
        var started: ?Started = null;
        var started_mcp: ?StartedMcp = null;
        var started_goal: ?struct { metadata: []const u8, prompt: []const u8 } = null;
        switch (command) {
            .none, .unknown => {},
            .rejected => |message| return s.reject(message, 500),
            .compact => |extra| return s.compactNow(a, extra),
            .goal => |raw_args| switch (try goal_command.execute(a, s.o.goal, raw_args)) {
                .direct => |res| {
                    if (res.is_error) {
                        s.finish(.{ .outcome = .err, .numeric_code = 500, .err = .{ .kind = .invalid_request, .message = res.text } });
                        s.failed = true;
                        return;
                    }
                    return s.finish(.{ .outcome = .end_turn, .text = res.text });
                },
                .query => |q| {
                    started_goal = .{ .metadata = q.metadata, .prompt = q.prompt };
                    if (q.restore_plan and s.o.plan != null) {
                        if (s.o.engine.effectiveMode(s.scope) != .dont_ask) {
                            s.o.engine.setMode(.plan) catch {};
                        }
                    }
                },
            },
            .skill => |x| started = try s.expand(a, x.skill, x.args) orelse return,
            .mcp_prompt => |x| started_mcp = try s.expandMcpPrompt(a, x.name, x.args) orelse return,
        }
        const req_set_id = ids.newUuid(s.rt.io);
        const said = try s.fire(a, .UserPromptSubmit, try json.object(a, .{
            .prompt = try joinText(a, user),
            .request_set_id = @as([]const u8, &req_set_id),
        }));
        if (said.stop or said.decision == .deny) return s.refuse(a, &said);
        s.current_request_set_id = req_set_id;
        defer s.current_request_set_id = null;
        try s.record(firstText(user));
        if (s.o.args.replay_user_messages) {
            const content: json.Value = if (s.replay_string and user.len == 1 and user[0] == .text)
                .{ .string = user[0].text.text }
            else blk: {
                var arr = json.emptyArray(a);
                for (user) |b| try json.push(&arr, switch (b) {
                    .text => |t| try json.object(a, .{ .type = "text", .text = t.text }),
                    .image => |img| try img.toJson(a),
                    else => continue,
                });
                break :blk arr;
            };
            const fallback_uuid = ids.newUuid(s.rt.io);
            s.emitter.emit(s.scope, .{ .user_replay = .{ .content = content, .uuid = s.message_uuid orelse &fallback_uuid } });
        }

        var blocks: std.ArrayList(Block) = .empty;
        try blocks.appendSlice(a, s.greeting);
        s.greeting = &.{};
        for ([_][]const []const u8{ said.reminders, try s.o.hooks.drainAsync(a) }) |list| {
            for (list) |text| try blocks.append(a, .{ .text = .{ .text = text } });
        }
        try s.ensureStartupInstructions();
        const about = if (s.first) try s.context.wait(s, a) else &.{};
        s.first = false;
        const cut = @min(prompt.general_blocks, about.len);
        try blocks.appendSlice(a, about[0..cut]);
        for (try s.news(a)) |text| try blocks.append(a, .{ .text = .{ .text = text } });
        const has_bypass = about.len > cut and about[about.len - 1] == .text and std.mem.eql(u8, about[about.len - 1].text.text, prompt.bypass_text);
        const before_bypass = if (has_bypass) about.len - 1 else about.len;
        try blocks.appendSlice(a, about[cut..before_bypass]);
        const mention_input = if (started) |x|
            x.text
        else if (started_goal) |x|
            x.prompt
        else if (started_mcp != null)
            ""
        else if (user.len > 0 and user[user.len - 1] == .text)
            user[user.len - 1].text.text
        else
            "";
        const model_override = if (started) |x| x.skill.model else null;
        const attached = try s.collectAttachments(a, mention_input, model_override);
        try blocks.appendSlice(a, attached.blocks);
        if (!s.scope.cancel.requested()) {
            for (attached.reads) |r| s.scope.read_state.put(r.path, r.state) catch {};
            if (attached.mentioned_paths.len > 0) {
                const roots = try s.effectiveWorkspaceRoots(a);
                for (attached.mentioned_paths) |p| try s.jit_rules.noteAccess(p, roots);
                if (try s.jit_rules.drain(a)) |text| try blocks.append(a, .{ .text = .{ .text = try std.fmt.allocPrint(a, "{s}\n", .{text}) } });
            }
        }
        if (has_bypass) try blocks.append(a, about[before_bypass]);
        for (try s.planReminders(a, true)) |text| try blocks.append(a, .{ .text = .{ .text = text } });
        const effort_override = if (started) |x| x.skill.effort else null;
        if (try s.ultracodeReminder(a, model_override, effort_override)) |text| {
            try blocks.append(a, .{ .text = .{ .text = text } });
        }
        if (try s.languageReminder(a)) |text| {
            try blocks.append(a, .{ .text = .{ .text = text } });
        }
        // Keyword opt-in reminder: gated on `is_tui_prompt` (false in headless `-p`/SDK),
        // matching QC `input/processor.ts` and `get-attachments.ts`.
        if (ultracode_mod.keywordReminder(firstText(user), .{
            .is_tui_prompt = false,
            .trigger_enabled = s.o.workflow_keyword_trigger_enabled,
            .workflow_declared = s.scope.tools.contains("Workflow"),
        })) |text| {
            try blocks.append(a, .{ .text = .{ .text = text } });
        }
        if (started) |x|
            try blocks.append(a, .{ .text = .{ .text = x.metadata } })
        else if (started_goal) |x|
            try blocks.append(a, .{ .text = .{ .text = x.metadata } })
        else if (started_mcp) |x|
            try blocks.append(a, .{ .text = .{ .text = x.metadata } })
        else {
            if (blocks.items.len > 0 and user.len > 0 and user[0] != .text) {
                const last = &blocks.items[blocks.items.len - 1];
                if (last.* == .text) last.text.text = std.mem.trimEnd(u8, last.text.text, "\n");
            }
            try blocks.appendSlice(a, user);
        }
        var messages: std.ArrayList(c.PendingInput) = .empty;
        if (try s.taskReminder(a)) |text| {
            const note = try a.dupe(Block, &.{.{ .text = .{ .text = text } }});
            try messages.append(a, .{ .message = .{ .role = .user, .blocks = note }, .synthetic = true });
        }
        try messages.append(a, .{ .message = .{ .role = .user, .blocks = blocks.items } });
        if (started_mcp) |x| {
            for (x.messages) |m| try messages.append(a, .{ .message = m, .synthetic = true });
        } else {
            const more: ?[]const u8 = if (started) |x|
                x.text
            else if (started_goal) |x|
                x.prompt
            else if (command == .unknown)
                command.unknown
            else
                null;
            if (more) |text| {
                const note = try a.dupe(Block, &.{.{ .text = .{ .text = text } }});
                try messages.append(a, .{ .message = .{ .role = .user, .blocks = note }, .synthetic = true });
            }
        }
        if (image_metadata.len > 0) {
            const meta_blocks = try a.alloc(Block, image_metadata.len);
            for (meta_blocks, image_metadata) |*slot, text| slot.* = .{ .text = .{ .text = text } };
            try messages.append(a, .{ .message = .{ .role = .user, .blocks = meta_blocks }, .synthetic = true });
        }
        if (started) |x| s.o.skill_tool.consumed(null, x.skill, x.text);
        if (s.o.goal) |g| g.noteHumanInput();
        try s.runTurn(messages.items, if (started) |x| SkillTool.overlay(x.skill) else null);
    }

    /// Runs a synthetic kickoff prompt (e.g. from SDK `set_goal` / `resume_goal`)
    /// without slash-command parsing, user replay, or `UserPromptSubmit` hooks.
    pub fn submitSynthetic(s: *Session, text: []const u8) error{OutOfMemory}!void {
        s.hopeless = false;
        s.announce();
        try s.begin();
        if (s.takeInitialUserMessage()) |init_msg| {
            const init_blocks = [_]Block{.{ .text = .{ .text = init_msg } }};
            try s.submitWithImageMeta(&init_blocks, &.{});
            if (s.failed or s.rt.root_cancel.requested()) return;
            s.announce();
        }
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try s.record("");

        var blocks: std.ArrayList(Block) = .empty;
        try blocks.appendSlice(a, s.greeting);
        s.greeting = &.{};
        for (try s.o.hooks.drainAsync(a)) |t| try blocks.append(a, .{ .text = .{ .text = t } });
        try s.ensureStartupInstructions();
        const about = if (s.first) try s.context.wait(s, a) else &.{};
        s.first = false;
        const cut = @min(prompt.general_blocks, about.len);
        try blocks.appendSlice(a, about[0..cut]);
        for (try s.news(a)) |t| try blocks.append(a, .{ .text = .{ .text = t } });
        try blocks.appendSlice(a, about[cut..]);
        for (try s.planReminders(a, false)) |t| try blocks.append(a, .{ .text = .{ .text = t } });
        if (try s.languageReminder(a)) |t| try blocks.append(a, .{ .text = .{ .text = t } });
        try blocks.append(a, .{ .text = .{ .text = text } });

        var messages: std.ArrayList(c.PendingInput) = .empty;
        if (try s.taskReminder(a)) |t| {
            const note = try a.dupe(Block, &.{.{ .text = .{ .text = t } }});
            try messages.append(a, .{ .message = .{ .role = .user, .blocks = note }, .synthetic = true });
        }
        try messages.append(a, .{ .message = .{ .role = .user, .blocks = blocks.items }, .synthetic = true });
        try s.runTurn(messages.items, null);
    }

    /// Resolves `@file` and `@directory` references on a worker thread.
    fn collectAttachments(s: *Session, a: Allocator, text: []const u8, model_override: ?[]const u8) error{OutOfMemory}!attachments.Result {
        if (std.mem.findScalar(u8, text, '@') == null) return .{};
        var agent_names: std.ArrayList([]const u8) = .empty;
        if (s.scope.tools.contains("Agent")) {
            const denied = try s.o.engine.deniedAgents(a);
            for (s.o.agents.registry.active.values()) |d| {
                if (try agent_registry.refusal(a, d, s.scope.tools, denied) == null) try agent_names.append(a, d.name);
            }
        }
        const mentions = try attachments.parseMentions(a, text, s.scope.cwd, s.o.home, agent_names.items);
        if (mentions.len == 0) return .{};

        const already = try a.alloc(?i64, mentions.len);
        for (already, mentions) |*slot, m| {
            slot.* = if (s.scope.read_state.get(m.path)) |st| (if (st.full and !st.not_in_context) st.mtime_ms else null) else null;
        }
        const vision = if (model_override) |key|
            if (s.o.catalog.find(key)) |ref| ref.model.vision else false
        else if (s.scope.selection) |sel|
            sel.model.vision
        else if (s.o.catalog.find(s.scope.modelKey())) |ref|
            ref.model.vision
        else
            false;
        const Job = struct {
            a: Allocator,
            io: Io,
            opts: attachments.CollectOptions,
            done: bool = false,
            out: Allocator.Error!attachments.Result = .{},

            fn work(_: Allocator, j: *@This()) Runtime.Result {
                j.out = attachments.collect(j.a, j.io, j.opts);
                return .{};
            }
            fn onDone(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
                @as(*@This(), @ptrCast(@alignCast(ctx.?))).done = true;
            }
        };
        const access = Engine.Access.init(s.o.engine, s.scope);
        defer access.deinit();
        var job: Job = .{
            .a = a,
            .io = s.rt.io,
            .opts = .{
                .mentions = mentions,
                .already_read = already,
                .access = access,
                .env = s.rt.env,
                .cancel = &s.scope.cancel,
                .cwd = s.scope.cwd,
                .vision = vision,
                .scratch = s.rt.gpa,
            },
        };
        try s.rt.spawn(.{ .ctx = &job, .func = Job.onDone }, Job.work, &job);
        s.rt.pumpUntil(&job.done);
        return job.out;
    }

    /// What the model has to hear about agents, skills and MCP servers now.
    fn news(s: *Session, a: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (try s.o.agents.reminder(a, s.scope)) |text| try out.append(a, text);
        if (s.scope.tools.contains("Skill")) if (try s.o.skills.reminder(a, s.o.skill_budget, null)) |text| try out.append(a, text);
        try out.appendSlice(a, try s.o.mcp.reminders(a, null, s.scope.tools));
        if (try s.jit_rules.drain(a)) |text| try out.append(a, text);
        if (s.o.resumed and !s.caught_up) {
            // Most of it was said before the session was resumed.
            const log = s.o.store.log();
            const before = try log.vtable.messages(log.ptr, a, null);
            var kept: usize = 0;
            for (out.items) |text| if (!compact.mentions(before, text)) {
                out.items[kept] = text;
                kept += 1;
            };
            out.shrinkRetainingCapacity(kept);
        }
        s.caught_up = true;
        return out.items;
    }

    // ---- MCP prompts that the user starts -----------------------------------

    const StartedMcp = struct { metadata: []const u8, messages: []const types.Message };

    /// Resolves and invokes `/mcp__<server>__<prompt> args`. Reports any
    /// error directly without sending raw text to the model.
    fn expandMcpPrompt(s: *Session, a: Allocator, full_name: []const u8, raw_args: []const u8) error{OutOfMemory}!?StartedMcp {
        const seg_check = mcp_names.serverOf(full_name);
        if (seg_check == null or 5 + seg_check.?.len + 2 >= full_name.len) {
            s.notStarted(try std.fmt.allocPrint(a, "Invalid MCP prompt command '/{s}': expected /mcp__<server>__<prompt>.", .{full_name}));
            return null;
        }
        const p = switch (s.o.mcp.lookupPrompt(full_name)) {
            .found => |p| p,
            .unknown_server => |seg| {
                s.notStarted(try std.fmt.allocPrint(a, "MCP server '{s}' not found for prompt '/{s}'.", .{ seg, full_name }));
                return null;
            },
            .server_unavailable => |info| {
                const msg = switch (info.status) {
                    .auth_required => try std.fmt.allocPrint(a, "MCP server '{s}' requires authentication; run: zoder mcp login {s}", .{ info.server, info.server }),
                    .disabled => try std.fmt.allocPrint(a, "MCP server '{s}' is disabled.", .{info.server}),
                    .blocked => if (info.reason.len > 0) info.reason else try std.fmt.allocPrint(a, "MCP server '{s}' is blocked.", .{info.server}),
                    .pending, .connecting => try std.fmt.allocPrint(a, "MCP server '{s}' is still connecting.", .{info.server}),
                    .disconnected => if (info.reason.len > 0)
                        try std.fmt.allocPrint(a, "MCP server '{s}' is not connected: {s}", .{ info.server, info.reason })
                    else
                        try std.fmt.allocPrint(a, "MCP server '{s}' is not connected.", .{info.server}),
                    .connected => unreachable,
                };
                s.notStarted(msg);
                return null;
            },
            .unknown_prompt => |info| {
                s.notStarted(try std.fmt.allocPrint(a, "Unknown MCP prompt '{s}' on server '{s}'.", .{ info.prompt, info.server }));
                return null;
            },
        };
        const args = switch (try mcp_prompts.parseArgs(a, raw_args, p.arguments)) {
            .ok => |v| v,
            .err => |why| {
                s.notStarted(why);
                return null;
            },
        };
        const server_name = try a.dupe(u8, p.client.server.name);
        const original = try a.dupe(u8, p.original);
        const Wait = struct {
            a: Allocator,
            done: bool = false,
            result: ?json.Value = null,
            failed_text: ?[]const u8 = null,
            canceled: bool = false,

            fn on(ctx: *anyopaque, _: *Runtime, o: McpClient.CallOutcome) void {
                const w: *@This() = @ptrCast(@alignCast(ctx));
                w.done = true;
                switch (o) {
                    .result => |v| w.result = json.clone(w.a, v) catch {
                        w.failed_text = "Out of memory";
                        return;
                    },
                    .failed => |f| {
                        w.canceled = f.kind == .canceled;
                        w.failed_text = w.a.dupe(u8, f.text) catch "Out of memory";
                    },
                }
            }
        };
        var wait: Wait = .{ .a = a };
        p.client.getPrompt(s.scope, original, args, .{ .ctx = &wait, .func = Wait.on });
        s.rt.pumpUntil(&wait.done);
        if (s.scope.cancel.requested() or wait.canceled) {
            s.finish(.{ .outcome = .aborted, .aborted_while = .streaming, .not_started = true });
            s.failed = true;
            return null;
        }
        if (wait.failed_text) |why| {
            s.notStarted(try std.fmt.allocPrint(a, "Error: {s}", .{why}));
            return null;
        }
        const converted = try mcp_prompts.convertResult(a, server_name, wait.result.?);
        switch (converted) {
            .ok => |msgs| return .{ .metadata = try slash.metadata(a, full_name, raw_args), .messages = msgs },
            .err => |why| {
                s.notStarted(why);
                return null;
            },
        }
    }

    // ---- skills that the user starts ----------------------------------------

    const Started = struct { skill: *const Catalog.Skill, metadata: []const u8, text: []const u8 };

    /// Fills in a skill, with the hooks that a call of the Skill tool has.
    /// null: there is a result already, because it did not work or because the
    /// skill ran in an agent of its own.
    fn expand(s: *Session, a: Allocator, wanted: *const Catalog.Skill, wanted_args: []const u8) error{OutOfMemory}!?Started {
        const id = try std.fmt.allocPrint(a, "skill-{s}", .{ids.newUuid(s.rt.io)});
        var in = try json.object(a, .{ .skill = wanted.name, .args = @as(?[]const u8, if (wanted_args.len > 0) wanted_args else null) });
        const pre = try s.fire(a, .PreToolUse, try json.object(a, .{ .tool_use_id = id, .tool_name = "Skill", .tool_input = in }));
        if (pre.stop or pre.decision == .deny or pre.decision == .ask) {
            const why = if (pre.stop_reason.len > 0) pre.stop_reason else pre.reason;
            const inc = s.o.args.deferred.include_hook_events;
            s.finish(.{
                .outcome = .err,
                .not_started = true,
                .refused = true,
                .numeric_code = 500,
                .hook_event = if (inc) "PreToolUse" else null,
                .display_reason = if (inc and pre.display_reason.len > 0) pre.display_reason else null,
                .err = .{ .kind = .invalid_request, .message = if (why.len > 0) why else "Skill call blocked by PreToolUse hook." },
            });
            s.failed = true;
            return null;
        }
        if (pre.updated_input) |v| if (v == .object) for (v.object.keys(), v.object.values()) |k, x| try json.put(a, &in, k, x);
        const args = json.str(in, "args");
        var failure: ?types.ModelError = null;
        const result: body.Rendered = blk: {
            const skill = s.o.skills.get(json.str(in, "skill")) orelse break :blk .{ .failed = "Requested skill is unavailable." };
            if (try s.o.skills.refusal(a, skill, true, true)) |r| break :blk .{ .failed = r.text };
            if (skill.fork and s.o.engine.effectiveMode(s.scope) == .plan) break :blk .{ .failed = Engine.plan_agent_deny_text };
            const r = try s.render(a, skill, args);
            if (r == .failed) break :blk r;
            if (skill.fork) {
                const o = try s.runApart(a, skill, args, r.ok);
                failure = o.failure;
                const said = switch (o.result) {
                    .failed => |why| break :blk .{ .failed = why },
                    .stopped => {
                        if (s.scope.cancel.requested()) break :blk .{ .failed = "Fork skill cancelled" };
                        // Alone, by its task id. As in QC that is not an error.
                        const what = try std.fmt.allocPrint(a, "/{s} {s}", .{ skill.name, args });
                        _ = try s.fire(a, .PostToolUseFailure, try json.object(a, .{ .tool_use_id = id, .tool_name = "Skill", .tool_input = in, .@"error" = "Fork skill cancelled" }));
                        s.finish(.{ .outcome = .end_turn, .not_started = true, .refused = true, .text = try std.fmt.allocPrint(a, "{s} was cancelled.", .{util.trimSpace(what)}) });
                        return null;
                    },
                    .ok => |text| util.trimSpace(text orelse ""),
                };
                const shown = if (said.len > 0) said else "Command completed";
                _ = try s.fire(a, .PostToolUse, try json.object(a, .{ .tool_use_id = id, .tool_name = "Skill", .tool_input = in, .tool_response = .{ .success = true, .commandName = skill.name, .status = "forked", .result = shown } }));
                s.finish(.{ .outcome = .end_turn, .not_started = true, .refused = true, .text = shown });
                return null;
            }
            const more = .{ .tool_use_id = id, .tool_name = "Skill", .tool_input = in, .tool_response = .{ .success = true, .commandName = skill.name, .status = "inline" } };
            _ = try s.fire(a, .PostToolUse, try json.object(a, more));
            return .{ .skill = skill, .metadata = try slash.metadata(a, wanted.name, wanted_args), .text = r.ok };
        };
        _ = try s.fire(a, .PostToolUseFailure, try json.object(a, .{ .tool_use_id = id, .tool_name = "Skill", .tool_input = in, .@"error" = result.failed }));
        if (s.scope.cancel.requested()) {
            s.finish(.{ .outcome = .aborted, .aborted_while = .streaming, .not_started = true });
            s.failed = true;
        } else if (failure) |e| {
            s.finish(.{ .outcome = .err, .not_started = true, .refused = true, .err = e });
            s.failed = true;
        } else s.notStarted(result.failed);
        return null;
    }

    const Apart = struct { result: fork.Result, failure: ?types.ModelError = null };

    /// Runs a skill in an agent and waits for it. The model of this
    /// conversation does not hear about it.
    fn runApart(s: *Session, a: Allocator, skill: *const Catalog.Skill, args: []const u8, text: []const u8) error{OutOfMemory}!Apart {
        const Wait = struct {
            a: Allocator,
            done: bool = false,
            out: Apart = .{ .result = .{ .failed = "Out of memory" } },

            fn on(ctx: *anyopaque, _: *Runtime, o: *const subagent.Outcome) void {
                const w: *@This() = @ptrCast(@alignCast(ctx));
                w.done = true;
                w.out = w.copy(o) catch return;
            }
            fn copy(w: *@This(), o: *const subagent.Outcome) Allocator.Error!Apart {
                return .{
                    .result = switch (fork.resultOf(o)) {
                        .ok => |said| .{ .ok = if (said) |t| try w.a.dupe(u8, t) else null },
                        .failed => |why| .{ .failed = try w.a.dupe(u8, why) },
                        .stopped => .stopped,
                    },
                    .failure = if (o.failure) |e| try e.clone(w.a) else null,
                };
            }
        };
        var wait: Wait = .{ .a = a };
        if (try fork.start(s.o.agents, a, s.scope, null, skill, args, text, .{ .ctx = &wait, .func = Wait.on })) |why| return .{ .result = .{ .failed = why } };
        s.rt.pumpUntil(&wait.done);
        return wait.out;
    }

    fn notStarted(s: *Session, why: []const u8) void {
        s.finish(.{ .outcome = .err, .not_started = true, .refused = true, .numeric_code = 500, .err = .{ .kind = .invalid_request, .message = why } });
        s.failed = true;
    }

    fn render(s: *Session, a: Allocator, skill: *const Catalog.Skill, args: []const u8) error{OutOfMemory}!body.Rendered {
        const Wait = struct {
            a: Allocator,
            done: bool = false,
            out: body.Rendered = .{ .failed = "Out of memory" },

            fn on(ctx: *anyopaque, _: *Runtime, r: body.Rendered) void {
                const w: *@This() = @ptrCast(@alignCast(ctx));
                w.done = true;
                w.out = switch (r) {
                    .ok => |text| .{ .ok = w.a.dupe(u8, text) catch return },
                    .failed => |text| .{ .failed = w.a.dupe(u8, text) catch return },
                };
            }
        };
        var wait: Wait = .{ .a = a };
        try body.render(s.o.skill_tool.body, s.scope, skill, args, &s.scope.cancel, .{ .ctx = &wait, .func = Wait.on });
        s.rt.pumpUntil(&wait.done);
        return wait.out;
    }

    /// A tool used a file; skills can depend on that.
    pub fn touched(ptr: *anyopaque, path: []const u8) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const rel = ToolHost.relative(arena.allocator(), s.scope, path) catch return;
        s.o.skills.noteTouched(rel);
    }

    fn effectiveWorkspaceRoots(s: *Session, a: Allocator) Allocator.Error![]const []const u8 {
        const access = Engine.Access.init(s.o.engine, s.scope);
        defer access.deinit();
        return access.workspaceRoots(a);
    }

    /// A Read tool call succeeded (in the main conversation or a subagent);
    /// load matching conditional rules and subdirectory AGENTS.md files on demand.
    pub fn onRead(ptr: *anyopaque, scope: *c.Scope, path: []const u8) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        var scratch: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const access = Engine.Access.init(s.o.engine, scope);
        defer access.deinit();
        const raw_roots = access.readRoots(a) catch scope.workspace.read_roots;
        if (s.o.worktree_session) |ws| {
            const mapped_path = ws.resolveResourcePath(a, path) catch path;
            const mapped_roots = a.alloc([]const u8, raw_roots.len) catch {
                s.jit_rules.noteAccessFor(scope, mapped_path, raw_roots) catch {};
                return;
            };
            for (mapped_roots, raw_roots) |*dst, r| dst.* = ws.resolveResourcePath(a, r) catch r;
            s.jit_rules.noteAccessFor(scope, mapped_path, mapped_roots) catch {};
            return;
        }
        s.jit_rules.noteAccessFor(scope, path, raw_roots) catch {};
    }

    // ---- hooks --------------------------------------------------------------

    /// Raises an event and waits. The outcome is copied to `a`.
    fn fire(s: *Session, a: Allocator, event: c.HookEvent, v: json.Value) error{OutOfMemory}!c.HookOutcome {
        const Wait = struct {
            a: Allocator,
            done: bool = false,
            out: Allocator.Error!c.HookOutcome = .{},

            fn on(ctx: ?*anyopaque, _: *Runtime, o: *const c.HookOutcome) void {
                const w: *@This() = @ptrCast(@alignCast(ctx.?));
                w.out = w.copy(o);
                w.done = true;
            }
            /// Only what the events of a session use.
            fn copy(w: *@This(), o: *const c.HookOutcome) Allocator.Error!c.HookOutcome {
                const list = try w.a.alloc([]const u8, o.reminders.len);
                for (list, o.reminders) |*x, text| x.* = try w.a.dupe(u8, text);
                return .{
                    .ran = o.ran,
                    .decision = o.decision,
                    .stop = o.stop,
                    .reason = try w.a.dupe(u8, o.reason),
                    .stop_reason = try w.a.dupe(u8, o.stop_reason),
                    .display_reason = try w.a.dupe(u8, o.display_reason),
                    .initial_user_message = try w.a.dupe(u8, o.initial_user_message),
                    .suppress_output = o.suppress_output,
                    .reminders = list,
                    .updated_input = if (o.updated_input) |x| try json.clone(w.a, x) else null,
                };
            }
        };
        var wait: Wait = .{ .a = a };
        const h = s.o.hooks.hooks();
        h.fire(h.ptr, s.scope, event, v, .{ .ctx = &wait, .func = Wait.on });
        s.rt.pumpUntil(&wait.done);
        return wait.out;
    }

    /// Tells hooks that the session starts, once.
    pub fn begin(s: *Session) error{OutOfMemory}!void {
        if (s.begun) return;
        s.begun = true;
        const a = s.arena.allocator();
        const o = try s.fire(a, .SessionStart, try json.object(a, .{ .source = @as([]const u8, if (s.o.resumed) "resume" else "startup") }));
        if (util.trimSpace(o.initial_user_message).len > 0) {
            s.initial_user_message = o.initial_user_message;
        }
        var blocks: std.ArrayList(Block) = .empty;
        const log = s.o.store.log();
        const before = if (s.o.resumed) try log.vtable.messages(log.ptr, a, null) else &.{};
        for (o.reminders) |text| {
            if (!s.o.resumed or !mentionsNormalizedHookOutput(a, before, text)) {
                try blocks.append(a, .{ .text = .{ .text = text } });
            }
        }
        s.greeting = blocks.items;
    }

    fn normalizeSpillPaths(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
        const prefix = "Full output saved to: ";
        if (std.mem.find(u8, text, prefix) == null) return util.trimSpace(text);
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, util.trimSpace(text), '\n');
        var first_line = true;
        while (it.next()) |line| {
            if (!first_line) try out.append(a, '\n');
            first_line = false;
            if (std.mem.find(u8, line, prefix)) |at| {
                try out.appendSlice(a, line[0 .. at + prefix.len]);
                try out.appendSlice(a, "<persisted>");
            } else {
                try out.appendSlice(a, line);
            }
        }
        return out.items;
    }

    fn mentionsNormalizedHookOutput(a: Allocator, messages: []const types.Message, text: []const u8) bool {
        const want = normalizeSpillPaths(a, text) catch return compact.mentions(messages, text);
        // Strip SessionStart:<source> prefix differences across startup/resume when matching stdout vs context.
        for (messages) |m| if (m.role == .user) for (m.blocks) |b| if (b == .text) {
            const norm = normalizeSpillPaths(a, b.text.text) catch continue;
            if (std.mem.eql(u8, norm, want)) return true;
            // Match `SessionStart:startup hook success: X` against `SessionStart:resume hook success: X`.
            const tag = " hook success: ";
            if (std.mem.find(u8, want, tag)) |wi| if (std.mem.find(u8, norm, tag)) |ni| {
                if (std.mem.startsWith(u8, want, "<system-reminder>\nSessionStart") and
                    std.mem.startsWith(u8, norm, "<system-reminder>\nSessionStart") and
                    std.mem.eql(u8, want[wi..], norm[ni..]))
                {
                    return true;
                }
            };
        };
        return false;
    }

    fn end(s: *Session) error{OutOfMemory}!void {
        if (!s.begun) return;
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        _ = try s.fire(arena.allocator(), .SessionEnd, try json.object(arena.allocator(), .{ .reason = "other" }));
    }

    /// Reports what is wrong with the configured hooks.
    fn diagnose(ptr: *anyopaque) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        if (s.emitter.format != .@"stream-json") return;
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        s.emitter.emit(s.scope, .{ .system = s.diagnostics(arena.allocator()) catch return });
    }

    fn diagnostics(s: *Session, a: Allocator) Allocator.Error!json.Value {
        var list = json.emptyArray(a);
        for (s.o.hook_diagnostics) |d| try json.push(&list, try json.object(a, .{ .code = d.code, .event = d.event, .hook_ref = d.hook_ref, .field = d.field, .message = d.message }));
        return json.object(a, .{
            .type = "system",
            .subtype = "hook_diagnostics",
            .read_status = @as([]const u8, if (s.o.hooks_incomplete) "partial" else "complete"),
            .checked_at = try time.iso(a, Io.Clock.real.now(s.rt.io).toMilliseconds()),
            .diagnostics = list,
        });
    }

    /// A hook does not let the prompt through.
    fn refuse(s: *Session, a: Allocator, o: *const c.HookOutcome) error{OutOfMemory}!void {
        const why = if (o.stop_reason.len > 0) o.stop_reason else if (o.reason.len > 0) o.reason else "No reason provided";
        if (s.emitter.format == .text and o.reason.len > 0) s.say("UserPromptSubmit hook: {s}", .{o.reason});
        const msg = if (o.stop)
            try std.fmt.allocPrint(a, "Operation stopped by hook: {s}", .{why})
        else
            "Agent execution blocked by hook";
        const inc = s.o.args.deferred.include_hook_events;
        s.finish(.{
            .outcome = .err,
            .not_started = true,
            .refused = true,
            .numeric_code = hook_blocked_code,
            .terminal = if (o.stop) "hook_stopped" else null,
            .hook_event = if (inc) "UserPromptSubmit" else null,
            .display_reason = if (inc and o.display_reason.len > 0) o.display_reason else null,
            .err = .{ .kind = .invalid_request, .message = msg },
        });
        s.failed = true;
    }

    fn firstText(user: []const Block) []const u8 {
        for (user) |b| if (b == .text and b.text.text.len > 0) return b.text.text;
        return "";
    }

    fn joinText(a: Allocator, user: []const Block) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var n: usize = 0;
        for (user) |b| if (b == .text) {
            if (n > 0) try out.append(a, '\n');
            n += 1;
            try out.appendSlice(a, b.text.text);
        };
        return out.items;
    }

    /// A background hook wants the model to go on.
    pub fn rewake(ptr: *anyopaque, text: []const u8) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        const main = s.o.tasks.main_input orelse return;
        main.push(main.ptr, .{ .target_agent_id = null, .text = text, .origin = .hook }) catch {};
    }

    fn cronBusy(ptr: *anyopaque) bool {
        const s: *Session = @ptrCast(@alignCast(ptr));
        return s.turn_running or s.scope.busy;
    }

    fn cronDeliver(ptr: *anyopaque, text: []const u8) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        const main = s.o.tasks.main_input orelse return;
        main.push(main.ptr, .{ .target_agent_id = null, .text = text, .origin = .cron }) catch {};
    }

    fn cronCwd(ptr: *const anyopaque) []const u8 {
        const s: *const Session = @ptrCast(@alignCast(ptr));
        return s.scope.cwd;
    }

    fn goalContinuationCap(s: *const Session) u32 {
        if (std.mem.eql(u8, util.getenv(s.o.env, "ZODER_TEST_TOOLS"), "1")) {
            if (std.fmt.parseInt(u32, util.trimSpace(util.getenv(s.o.env, "ZODER_TEST_GOAL_CONTINUATION_CAP")), 10)) |n| {
                if (n > 0) return n;
            } else |_| {}
        }
        return Turn.default_max_goal_continuations;
    }

    fn onGoalCap(ptr: *anyopaque) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        if (s.o.goal) |g| _ = g.pauseForSafetyLimit();
    }

    fn queryEndReason(r: *const c.TurnResult) []const u8 {
        if (r.terminal) |t| if (std.mem.eql(u8, t, "repeated_tool_call_denied")) return "repeated_tool_call_denied";
        return switch (r.outcome) {
            .end_turn => "end_turn",
            .max_turns => "max_turns",
            .aborted => "abort",
            .err, .refusal => "error",
        };
    }

    fn fireQueryEnd(s: *Session, request_set_id: []const u8, overlay: ?c.QueryOverlay) error{OutOfMemory}!void {
        if (!s.o.hooks.enabled or !s.o.hooks.hasEvent(.QueryEnd)) return;
        if (s.last_turn_reason.len == 0) return;
        var scratch: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const model_key = if (s.last_turn_model) |m|
            m
        else if (overlay) |ov|
            ov.model_key orelse s.scope.modelKey()
        else
            s.scope.modelKey();
        _ = try s.fire(a, .QueryEnd, try json.object(a, .{
            .request_set_id = request_set_id,
            .model = model_key,
            .reason = s.last_turn_reason,
        }));
    }

    fn runTurn(s: *Session, messages: []const c.PendingInput, overlay: ?c.QueryOverlay) error{OutOfMemory}!void {
        s.turn_running = true;
        s.turn_finishing = false;
        s.last_turn_reason = "";
        if (s.last_turn_model) |m| {
            s.rt.gpa.free(m);
            s.last_turn_model = null;
        }
        defer {
            s.turn_running = false;
            s.turn_finishing = false;
            if (!s.rt.root_cancel.requested() and !s.hopeless) if (s.o.cron) |cm| cm.poke();
        }
        const req_set_id = s.current_request_set_id orelse ids.newUuid(s.rt.io);
        s.turn_done = false;
        Turn.start(s.rt, s.svc, s.scope, s.o.store.log(), .{
            .user = messages,
            .system = s.o.system,
            .on_done = .{ .ctx = s, .func = onDone },
            .include_partial = s.o.args.include_partial_messages,
            .fixed_output_limit = s.o.args.overrides.preferences.max_output_tokens != null,
            .drain_input = .{ .ptr = s, .func = drain },
            .project_messages = .{ .ptr = s, .func = projectMessages },
            .before_request = &s.before_request,
            .on_overflow = s.compactor.onOverflow(),
            .overlay = overlay,
            .disable_malformed_tool_use_retry = Turn.malformedRetryDisabled(s.o.env),
            .max_goal_continuations = s.goalContinuationCap(),
            .on_goal_cap = .{ .ptr = s, .func = onGoalCap },
            .include_hook_events = s.o.args.deferred.include_hook_events,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Busy => unreachable, // submissions run one after another
        };
        s.rt.pumpUntil(&s.turn_done);
        try s.fireQueryEnd(&req_set_id, overlay);
        s.report();
    }

    /// The result appears only once the conversation is on disk.
    fn onDone(ctx: *anyopaque, _: *Runtime, r: *const c.TurnResult) void {
        const s: *Session = @ptrCast(@alignCast(ctx));
        s.turn_finishing = true;
        s.last_turn_reason = queryEndReason(r);
        if (s.last_turn_model) |m| {
            s.rt.gpa.free(m);
            s.last_turn_model = null;
        }
        if (r.last_model_key.len > 0) {
            s.last_turn_model = s.rt.gpa.dupe(u8, r.last_model_key) catch null;
        }
        s.keep(r) catch {
            s.result = .{ .outcome = .err, .err = .{ .kind = .unknown, .message = "Out of memory." } };
        };
        if (r.outcome != .end_turn) s.failed = true else s.hopeless = false;
        if (r.note.len > 0) s.say("{s}", .{r.note});
        if (r.err) |e| switch (e.kind) {
            .auth, .quota_exhausted, .model_not_found => s.hopeless = true,
            else => {},
        };
        const log = s.o.store.log();
        s.repeatTitle();
        log.vtable.mark.?(log.ptr, null) catch {}; // without it the latest message counts
        log.vtable.barrier(log.ptr, .{ .ctx = s, .func = saved });
    }

    fn saved(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const s: *Session = @ptrCast(@alignCast(ctx.?));
        s.turn_done = true;
    }

    /// Copies a result that is valid only during a callback.
    fn keep(s: *Session, r: *const c.TurnResult) error{OutOfMemory}!void {
        if (s.emitter.format == .json) if (s.result) |old| if (old.outcome != .end_turn) return;
        s.result = null;
        _ = s.result_arena.reset(.retain_capacity);
        const a = s.result_arena.allocator();
        var out = r.*;
        out.origin = if (s.answering) |kind| switch (kind) {
            .peer => |p| .{ .peer = try p.clone(a) },
            .@"task-notification" => kind,
        } else null;
        out.note = "";
        out.text = try a.dupe(u8, r.text);
        out.last_request_id = try a.dupe(u8, r.last_request_id);
        out.last_model_key = try a.dupe(u8, r.last_model_key);
        out.usage = .{};
        for (r.usage.entries.items) |e| try out.usage.add(a, e.model, e.usage);
        out.agent_usage = .{};
        for (s.agent_usage.entries.items) |e| try out.agent_usage.add(a, e.model, e.usage);
        s.agent_usage = .{};
        _ = s.agent_arena.reset(.retain_capacity);
        const denials = try a.alloc(json.Value, r.denials.len);
        for (denials, r.denials) |*x, d| x.* = try json.clone(a, d);
        out.denials = denials;
        if (r.err) |e| out.err = try e.clone(a);
        if (r.hook_event) |he| out.hook_event = try a.dupe(u8, he);
        if (r.display_reason) |dr| out.display_reason = try a.dupe(u8, dr);
        s.result = out;
    }

    fn report(s: *Session) void {
        s.announced_pending = false;
        if (s.silenced) return;
        if (s.driver) |d| d.finishing(d.ptr, &s.result.?);
        if (s.emitter.format != .json) s.emitter.emit(s.scope, .{ .result = &s.result.? });
    }

    /// Reports a failure of input that never reaches the model.
    pub fn reject(s: *Session, message: []const u8, code: ?u32) void {
        s.finish(.{ .outcome = .err, .not_started = true, .numeric_code = code, .err = .{ .kind = .invalid_request, .message = message } });
        s.failed = true;
    }

    /// Reports a stream-json image validation failure without ending the run.
    pub fn rejectImage(s: *Session, message: []const u8) void {
        s.finish(.{
            .outcome = .err,
            .not_started = true,
            .refused = true,
            .terminal = "image_processing_failed",
            .err = .{ .kind = .invalid_request, .code = "IMAGE_PROCESSING_FAILED", .message = message },
        });
        s.failed = true;
    }

    /// Reports something other than a Turn.
    pub fn finish(s: *Session, r: c.TurnResult) void {
        s.keep(&r) catch {
            s.result = .{ .outcome = .err, .err = .{ .kind = .unknown, .message = "Out of memory." } };
        };
        s.report();
    }

    // ---- /compact -----------------------------------------------------------

    fn compactNow(s: *Session, a: Allocator, extra: []const u8) error{OutOfMemory}!void {
        try s.ensureStartupInstructions();
        try s.record("");
        s.turn_done = false;
        s.compacted = null;
        s.compactor.compactNow(s.scope, extra, .{ .ctx = s, .func = onCompacted });
        s.rt.pumpUntil(&s.turn_done);
        s.repeatTitle();
        switch (s.compacted.?) {
            .done => |size| {
                const compact_uuid = ids.newUuid(s.rt.io);
                s.emitter.emit(s.scope, .{ .user_replay = .{
                    .content = .{ .string = "<local-command-stdout>Compacted </local-command-stdout>" },
                    .uuid = &compact_uuid,
                    .timestamp = try time.iso(a, Io.Clock.real.now(s.rt.io).toMilliseconds()),
                } });
                s.finish(.{ .outcome = .end_turn, .not_started = true, .shown_usage = .{ .input = size.before, .output = size.after } });
            },
            .nothing => s.finish(.{ .outcome = .end_turn, .not_started = true, .text = "Nothing to compress yet. /compact needs at least one model response in the current conversation." }),
            .blocked => |why| s.reject(try std.fmt.allocPrint(a, "Compaction was blocked by a hook: {s}", .{why}), null),
            .failed => |why| s.reject(try std.fmt.allocPrint(a, "Error compacting conversation: {s}", .{why}), null),
            .canceled => {
                s.finish(.{ .outcome = .aborted, .aborted_while = .streaming });
                s.failed = true;
            },
        }
    }

    fn onCompacted(ctx: *anyopaque, _: *Runtime, o: compact.Outcome) void {
        const s: *Session = @ptrCast(@alignCast(ctx));
        const a = s.arena.allocator();
        s.compacted = switch (o) {
            .blocked => |why| .{ .blocked = a.dupe(u8, why) catch "" },
            .failed => |why| .{ .failed = a.dupe(u8, why) catch "" },
            else => o,
        };
        s.turn_done = true;
    }

    // ---- background tasks ---------------------------------------------------

    /// Marks a message that no user wrote, and shows it. The queue has room for
    /// another one now.
    pub fn admit(s: *Session, a: Allocator, text: []const u8, from: c.Item.Origin, how: origin.Options) Allocator.Error!c.PendingInput {
        const blocks = try a.dupe(Block, &.{.{ .text = .{ .text = try origin.wrap(a, text, from, how) } }});
        // As in QC, only the result of its own turn names what an agent wrote.
        if (from != .peer) s.emitter.emit(s.scope, .{ .user = .{
            .block = if (how.mid_turn) .{ .text = .{ .text = text } } else blocks[0],
            .uuid = ids.newUuid(s.rt.io),
            .timestamp_ms = Io.Clock.real.now(s.rt.io).toMilliseconds(),
            .synthetic = true,
            .origin = kindOf(from),
            .replay = how.mid_turn,
        } });
        s.o.tasks.retry();
        return .{ .message = .{ .role = .user, .blocks = blocks }, .synthetic = true };
    }

    /// Everything that waits, for the running Turn.
    fn takeQueue(s: *Session, a: Allocator) Allocator.Error![]const c.PendingInput {
        const items = try s.queue.drainForStep(a);
        defer for (items) |i| i.destroy(s.rt.gpa);
        const out = try a.alloc(c.PendingInput, items.len);
        for (out, items) |*x, i| x.* = try s.admit(a, i.input.blocks[0].text.text, i.input.origin.?, .{ .mid_turn = true });
        return out;
    }

    /// Joins the running Turn after its tool results.
    fn drain(ptr: *anyopaque, _: *c.Scope, a: Allocator, after_tools: bool) Allocator.Error![]const c.PendingInput {
        const s: *Session = @ptrCast(@alignCast(ptr));
        try s.refresh();
        if (!after_tools) return &.{};
        const queued = if (s.driver) |d| try d.drain(d.ptr, a) else try s.takeQueue(a);
        var extra: std.ArrayList([]const u8) = .empty;
        try extra.appendSlice(a, try s.o.hooks.drainAsync(a));
        try extra.appendSlice(a, try s.news(a));
        try extra.appendSlice(a, try s.planReminders(a, false));
        if (s.o.goal) |g| if (try g.stateReminder(a)) |text| try extra.append(a, text);
        if (try s.languageReminder(a)) |text| try extra.append(a, text);
        if (try s.taskReminder(a)) |text| try extra.append(a, text);
        if (extra.items.len == 0) return queued;
        const blocks = try a.alloc(Block, extra.items.len);
        for (blocks, extra.items) |*b, text| b.* = .{ .text = .{ .text = text } };
        return std.mem.concat(a, c.PendingInput, &.{ &.{.{ .message = .{ .role = .user, .blocks = blocks }, .synthetic = true }}, queued });
    }

    fn taskReminder(s: *Session, a: Allocator) Allocator.Error!?[]const u8 {
        const ts = s.o.task_store orelse return null;
        const log = s.o.store.log();
        const history = try log.vtable.messages(log.ptr, a, null);
        return task_list.reminder(a, ts, s.o.env, s.scope.tools, history);
    }

    /// Nothing is running: the next message of `s.queue` gets a Turn.
    fn answerNext(s: *Session) error{OutOfMemory}!void {
        if (!s.ready(&s.queue)) return;
        s.hopeless = false;
        const item = s.queue.pop().?;
        defer item.destroy(s.rt.gpa);
        defer s.o.tasks.retry(); // there is room for another one
        try s.answer(&s.queue, item);
    }

    /// Whether something in `queue` may start a turn. After an error that will
    /// come again, reports stay there until somebody writes.
    pub fn ready(s: *const Session, queue: *const InputQueue) bool {
        if (!s.hopeless) return queue.items.items.len > 0;
        for (queue.items.items) |i| if (!isReport(i)) return true;
        return false;
    }

    /// A Turn for `item`, which was taken from `queue` and is not from the user.
    pub fn answer(s: *Session, queue: *InputQueue, item: *const InputQueue.Item) error{OutOfMemory}!void {
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        s.announce();
        try s.ensureStartupInstructions();
        s.answering = kindOf(item.input.origin.?);
        defer s.answering = null;
        const texts = try queue.merged(a, item);
        var messages: std.ArrayList(c.PendingInput) = .empty;
        if (try s.jit_rules.drain(a)) |rem| {
            const note = try a.dupe(Block, &.{.{ .text = .{ .text = rem } }});
            try messages.append(a, .{ .message = .{ .role = .user, .blocks = note }, .synthetic = true });
        }
        if (try s.languageReminder(a)) |rem| {
            const note = try a.dupe(Block, &.{.{ .text = .{ .text = rem } }});
            try messages.append(a, .{ .message = .{ .role = .user, .blocks = note }, .synthetic = true });
        }
        for (texts) |text| try messages.append(a, try s.admit(a, text, item.input.origin.?, .{}));
        try s.runTurn(messages.items, null);
    }

    fn checkinIsBusy(ptr: *anyopaque) bool {
        const s: *Session = @ptrCast(@alignCast(ptr));
        return s.turn_running or s.scope.busy;
    }

    fn checkinHasPendingInput(ptr: *anyopaque) bool {
        const s: *Session = @ptrCast(@alignCast(ptr));
        if (s.driver) |d| return d.waiting(d.ptr);
        for (s.queue.items.items) |i| if (i.input.origin == null) return true;
        return false;
    }

    fn checkinHasPendingNotification(ptr: *anyopaque) bool {
        const s: *Session = @ptrCast(@alignCast(ptr));
        if (s.o.tasks.hasUndelivered()) return true;
        if (s.driver) |d| return d.waiting(d.ptr);
        for (s.queue.items.items) |i| if (i.input.origin != null) return true;
        return false;
    }

    fn checkinGetTasks(ptr: *anyopaque) *const Tasks {
        const s: *Session = @ptrCast(@alignCast(ptr));
        return s.o.tasks;
    }

    fn checkinEnqueue(ptr: *anyopaque, text: []const u8) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        const main = s.o.tasks.main_input orelse return;
        main.push(main.ptr, .{ .target_agent_id = null, .text = text, .origin = .hook }) catch {};
    }

    /// After the last input: answers what background tasks report until none
    /// is left or waiting took too long, then stops the rest.
    fn windDown(s: *Session) error{OutOfMemory}!void {
        const Host = struct {
            fn of(ptr: *anyopaque) *Session {
                return @ptrCast(@alignCast(ptr));
            }
            fn waiting(ptr: *anyopaque) bool {
                const x = of(ptr);
                return if (x.driver) |d| d.waiting(d.ptr) else x.ready(&x.queue);
            }
            fn next(ptr: *anyopaque) error{OutOfMemory}!void {
                const x = of(ptr);
                return if (x.driver) |d| d.next(d.ptr) else x.answerNext();
            }
            fn hopeless(ptr: *anyopaque) bool {
                return of(ptr).hopeless;
            }
            fn over(ptr: *anyopaque) bool {
                return of(ptr).fatal != null;
            }
            fn lingers(ptr: *anyopaque, idle_ms: i64) bool {
                return of(ptr).o.hooks.rewaking > 0 and idle_ms < HookEngine.rewake_flush_ms;
            }
        };
        const clean = try wind_down.run(s.rt, s.o.tasks, s.o.background, &s.o.agents.recorder, .{
            .ptr = s,
            .waiting = Host.waiting,
            .next = Host.next,
            .hopeless = Host.hopeless,
            .over = Host.over,
            .lingers = Host.lingers,
        }, wind_down.waitCeiling(s.o.env));
        if (!clean) s.stuck = true;
    }
};

fn kindOf(o: c.Item.Origin) c.InputKind {
    return switch (o) {
        .task_notification, .monitor_event, .hook, .cron => .@"task-notification",
        .peer => |p| .{ .peer = p },
        .coordinator => unreachable, // the main conversation does not write to itself
    };
}

/// Whether a report that nobody wrote brings `item`.
fn isReport(item: *const InputQueue.Item) bool {
    const from = item.input.origin orelse return false;
    return from != .peer;
}

/// `error_code` of a prompt that a hook refused.
const hook_blocked_code = 48716;

const LineSource = struct {
    r: input.LineReader,
    s: *Session,

    fn onLine(r: *input.LineReader, x: input.LineReader.Received) void {
        const source: *LineSource = @fieldParentPtr("r", r);
        if (x != .line) if (source.s.o.cron) |cm| cm.stop();
        source.s.current = x;
    }
};

// ---- slash commands ---------------------------------------------------------

/// Of a message with several blocks, only `/plan` is recognized.
fn commandOf(arena: Allocator, io: Io, skills: *const Catalog, user: []const Block) Allocator.Error!slash.Command {
    var all: std.ArrayList(u8) = .empty;
    for (user) |b| {
        if (b != .text) return .none;
        try all.appendSlice(arena, b.text.text);
    }
    const command = try slash.parse(arena, io, skills, all.items);
    const text = util.trimSpace(all.items);
    return if (user.len == 1 or (command == .rejected and std.mem.startsWith(u8, text, "/plan"))) command else .none;
}

// ---- context ----------------------------------------------------------------

/// Collects the context blocks on a worker while the session starts.
const Context = struct {
    done: bool = true,
    started: bool = false,
    arena: std.heap.ArenaAllocator = undefined,
    warnings: std.ArrayList([]const u8) = .empty,
    is_git: bool = false,
    collected: instructions.Collected = .{},
    is_worktree: bool = false,
    git_status: ?[]const u8 = null,

    const Job = struct { s: *Session, x: *Context };

    fn start(x: *Context, s: *Session) error{OutOfMemory}!void {
        if (x.started) return;
        x.arena = .init(s.rt.gpa);
        x.started = true;
        x.done = false;
        errdefer x.done = true;
        try s.rt.spawn(.{ .ctx = x, .func = onDone }, work, .{ .s = s, .x = x });
    }

    fn deinit(x: *Context) void {
        if (x.started) x.arena.deinit();
    }

    fn work(_: Allocator, job: Job) Runtime.Result {
        const x = job.x;
        const s = job.s;
        const a = x.arena.allocator(); // thread-safe, and the main thread stays out until `done`
        const io = s.rt.io;
        const sources = s.o.args.setting_sources;
        const add_dirs = if (s.scope.workspace.write_roots.len > 1) s.scope.workspace.write_roots[1..] else &.{};
        if (!s.o.introduced) {
            if (instructions.gitRoot(a, io, s.scope.cwd) catch null) |root| {
                x.is_git = true;
                x.is_worktree = instructions.isWorktree(a, io, root) catch false;
            }
            if (s.o.worktree_session) |ws| if (ws.activeState() != null) {
                x.is_worktree = true;
            };
            var status = io.async(git_context.collect, .{ a, io, s.o.env, s.scope.cwd, &s.scope.cancel });
            x.collected = instructions.collectDetailed(a, io, .{
                .user_root = s.o.user_root,
                .cwd = s.o.cwd,
                .add_dirs = add_dirs,
                .agents_md_excludes = s.o.agents_md_excludes,
                .config_dir_name = s.o.config_dir_name,
                .user = hasSource(sources, .user),
                .project = hasSource(sources, .project),
                .warnings = &x.warnings,
            }) catch .{};
            x.git_status = status.await(io);
        } else {
            x.collected = instructions.collectDetailed(a, io, .{
                .user_root = s.o.user_root,
                .cwd = s.o.cwd,
                .add_dirs = add_dirs,
                .agents_md_excludes = s.o.agents_md_excludes,
                .config_dir_name = s.o.config_dir_name,
                .user = hasSource(sources, .user),
                .project = hasSource(sources, .project),
                .warnings = &x.warnings,
            }) catch .{};
        }
        return .{};
    }

    fn onDone(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const x: *Context = @ptrCast(@alignCast(ctx.?));
        x.done = true;
    }

    fn wait(x: *Context, s: *Session, arena: Allocator) Allocator.Error![]const Block {
        s.rt.pumpUntil(&x.done);
        return prompt.context(arena, .{
            .cwd = s.scope.cwd,
            .add_dirs = s.scope.workspace.write_roots[1..], // the first is `cwd`
            .is_git = x.is_git,
            .is_worktree = x.is_worktree,
            .shell = util.getenv(s.o.env, "SHELL"),
            .model = s.o.model_wire,
            .git_status = x.git_status,
            .date = try prompt.localDate(arena, s.rt.io),
            .bypass = s.o.engine.effectiveMode(s.scope) == .bypass_permissions and s.scope.tools.contains("Bash"),
        });
    }
};

fn hasSource(list: anytype, source: anytype) bool {
    const l = list orelse return true;
    for (l) |y| if (y == source) return true;
    return false;
}

// ---- tests ------------------------------------------------------------------

test "headless: flag combinations" {
    try std.testing.expect(incompatibility(.{ .input_format = .@"stream-json" }, .json) != null);
    try std.testing.expect(incompatibility(.{ .include_partial_messages = true }, .text) != null);
    try std.testing.expect(incompatibility(.{ .replay_user_messages = true }, .@"stream-json") != null);
    try std.testing.expect(incompatibility(.{ .replay_user_messages = true, .input_format = .@"stream-json", .include_partial_messages = true }, .@"stream-json") == null);
}

test "headless: slash commands" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const skills = try Catalog.load(std.testing.allocator, io, .{ .cwd = "/no", .config_dir_name = ".q", .user_root = "/no", .home = "/no", .project = false, .user = false });
    defer skills.destroy();
    try std.testing.expectEqualStrings("Plan mode is not available in headless mode.", (try commandOf(a, io, skills, &.{.{ .text = .{ .text = " /plan x" } }})).rejected);
    const blocks = [_]Block{ .{ .text = .{ .text = "/plan" } }, .{ .text = .{ .text = " x" } } };
    try std.testing.expect(try commandOf(a, io, skills, &blocks) == .rejected);
    const other = [_]Block{ .{ .text = .{ .text = "/compact" } }, .{ .text = .{ .text = " x" } } };
    try std.testing.expect(try commandOf(a, io, skills, &other) == .none);
}

test "headless: signal exit code wins over EIO and EPIPE output errors" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var out_buf: [64]u8 = undefined;
    var out_w: Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err_w: Io.Writer = .fixed(&err_buf);
    var emitter: Emitter = .{ .rt = t.rt, .writer = &out_w, .format = .@"stream-json", .expose_usage = false };
    var s: Session = undefined;
    s.emitter = &emitter;
    s.o.stderr = &err_w;
    s.fatal = null;
    s.failed = false;

    // EIO (closed PTY) during SIGHUP still exits 129 without writing to stderr.
    emitter.broken = true;
    emitter.lost = error.InputOutput;
    try std.testing.expectEqual(exit_code.hangup, s.finalExitCode(exit_code.hangup));
    try std.testing.expectEqualStrings("", err_w.buffered());

    // EPIPE during SIGHUP still exits 129, not 0.
    emitter.lost = null;
    try std.testing.expectEqual(exit_code.hangup, s.finalExitCode(exit_code.hangup));

    // Without a signal, EPIPE exits 0 and disk-full exits 1 with a message.
    try std.testing.expectEqual(exit_code.success, s.finalExitCode(null));
    emitter.lost = error.NoSpaceLeft;
    try std.testing.expectEqual(exit_code.failure, s.finalExitCode(null));
    try std.testing.expect(std.mem.find(u8, err_w.buffered(), "NoSpaceLeft") != null);
}

test "headless: recordRuntimeConfig persists effort, contextWindow, and generation" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.rt.io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "session.jsonl" });

    const models = [_]providers.ModelInfo{.{
        .id = "m1",
        .key = "p/m1",
        .display_name = "m1",
        .context_window = 200_000,
        .thinking_modes = &.{.enabled},
        .efforts = &.{ .low, .medium, .high },
    }};
    const list = [_]providers.ProviderConfig{.{
        .id = "p",
        .base_url = "http://h",
        .api_key = "k",
        .protocol = .chat,
        .auth = .bearer,
        .default_model = "m1",
        .models = &models,
    }};
    const sel: select_mod.Selector = .{
        .catalog = .{ .providers = &list },
        .overrides = .{ .preferences = .{
            .effort = .high,
            .context_window = 160_000,
            .temperature = 0.4,
            .max_output_tokens = 8192,
            .preserve = false,
        } },
    };

    var empty_view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(t.rt, .{
        .session_id = "11111111-2222-4333-8444-555555555555",
        .model_key = "p/m1",
        .cwd = root,
        .tools = &empty_view,
    });
    defer scope.release();
    var store: Store = undefined;
    store.init(t.rt, .{
        .header = .{ .session_id = scope.session_id, .cwd = root, .version = "0" },
        .path = path,
    });

    var s: Session = undefined;
    s.rt = t.rt;
    s.scope = scope;
    s.o.store = &store;
    s.o.selector = &sel;
    try s.recordRuntimeConfig();
    store.deinit();

    const resume_mod = @import("../session/resume.zig");
    const loaded = try resume_mod.load(a, t.rt.io, path);
    try std.testing.expectEqualStrings("p/m1", loaded.model.?);
    try std.testing.expectEqual(providers.Effort.high, loaded.runtime_config.reasoning_effort.set);
    try std.testing.expectEqual(@as(u32, 160_000), loaded.runtime_config.context_window.set);
    const g = loaded.runtime_config.generation.set;
    try std.testing.expectEqual(@as(f64, 0.4), g.temperature.?);
    try std.testing.expectEqual(@as(u32, 8192), g.max_output_tokens.?);
    try std.testing.expectEqual(providers.Effort.high, g.effort.?);
    try std.testing.expectEqual(false, g.preserve.?);
}
