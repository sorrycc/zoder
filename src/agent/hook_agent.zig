//! Executes `type: "agent"` hooks by spawning a restricted verification
//! subagent with tool access and a `StructuredOutput` tool.
//! Follows QC `core/hooks/hookRunner.ts` (`executeAgentHook`),
//! `core/hooks/structuredOutputTool.ts`, and `core/hooks/hookAgentLoopContext.ts`.
//! Main thread only.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const hook_types = @import("../hooks/types.zig");
const hook_output = @import("../hooks/output.zig");
const structured_output = @import("../workflow/structured_output.zig");
const Definition = @import("definition.zig").Definition;
const agent_model = @import("model.zig");
const subagent = @import("subagent.zig");
const Allocator = std.mem.Allocator;

const default_deny_reason = "Agent hook condition was not met";

const system_text =
    \\You are verifying a condition for a hook event. Your task is to evaluate whether the condition is met.
    \\
    \\Use the available tools to inspect the codebase and verify the condition.
    \\Use as few steps as possible - be efficient and direct.
    \\
    \\When done, return your result using the StructuredOutput tool with:
    \\- ok: true if the condition is met
    \\- ok: false with reason if the condition is not met
;

const structured_output_description =
    "Return structured output in the requested format. " ++
    "You MUST call this tool exactly once at the end to provide your verification result.";

const hook_response_schema_json =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "ok": {
    \\      "type": "boolean",
    \\      "description": "Whether the condition was met"
    \\    },
    \\    "reason": {
    \\      "type": "string",
    \\      "description": "Reason, if the condition was not met"
    \\    }
    \\  },
    \\  "required": ["ok"],
    \\  "additionalProperties": false
    \\}
;

/// Tools that agent hooks must never have access to: QC `AGENT_HOOK_DISALLOWED_TOOLS`
/// plus session-mutating / recursive-spawning tools (`Workflow`, `RunWorkflow`,
/// `Skill`, `SendMessage`, `CronCreate`, `CronDelete`, `TaskUpdate`,
/// `EnterWorktree`, `ExitWorktree`), in addition to `tool_names.never`.
const disallowed_tools = [_][]const u8{
    "Agent",
    "EnterPlanMode",
    "ExitPlanMode",
    "AskUserQuestion",
    "TaskCreate",
    "TaskStop",
    "TaskOutput",
    "TaskUpdate",
    "Workflow",
    "RunWorkflow",
    "Skill",
    "SendMessage",
    "CronCreate",
    "CronDelete",
    "EnterWorktree",
    "ExitWorktree",
};

pub fn runner(agents: *subagent.Agents) hook_types.AgentRunner {
    return .{ .ptr = agents, .start = start };
}

const Job = struct {
    agents: *subagent.Agents,
    arena: std.heap.ArenaAllocator,
    event: c.HookEvent,
    cont: hook_types.EndedCont,
    holder: structured_output.Holder,
    in_start: bool = true,
    ended: hook_types.Ended = .{},

    fn cast(ptr: *anyopaque) *Job {
        return @ptrCast(@alignCast(ptr));
    }

    fn deliver(j: *Job, ended: hook_types.Ended) void {
        j.ended = ended;
        if (j.in_start) {
            j.agents.rt.complete(.{ .ctx = j, .func = deliverDeferred }, .{});
            return;
        }
        j.finishNow();
    }

    fn deliverDeferred(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        cast(ctx.?).finishNow();
    }

    fn finishNow(j: *Job) void {
        j.cont.func(j.cont.ctx, j.agents.rt, &j.ended);
        // The caller may still read slices owned by `j.arena` during `cont`.
        j.agents.rt.complete(.{ .ctx = j, .func = destroy }, .{});
    }

    fn destroy(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const j = cast(ctx.?);
        j.arena.deinit();
        rt.gpa.destroy(j);
    }

    fn onDone(ctx: *anyopaque, _: *c.Runtime, o: *const subagent.Outcome) void {
        const j = cast(ctx);
        const a = j.arena.allocator();

        if (j.holder.result) |val| {
            const ok = json.boolean(val, "ok");
            if (!ok) {
                const raw_reason = json.str(val, "reason");
                const reason = if (raw_reason.len > 0) raw_reason else default_deny_reason;
                var eff = hook_types.blocking(reason);
                eff.from_json = true;
                return j.deliver(.{ .effect = eff });
            }
            // Match `prompt.zig`: an `ok: true` hook may object to a permission
            // request when false, but never grants approval on PermissionRequest.
            const eff: hook_output.Effect = .{
                .outcome = .{
                    .ran = true,
                    .decision = if (j.event == .PermissionRequest) .none else .allow,
                },
                .from_json = true,
            };
            return j.deliver(.{ .effect = eff });
        }

        switch (o.terminate) {
            .goal, .max_turns, .timeout, .aborted => {
                // No StructuredOutput recorded (completed without calling tool,
                // reached maxTurns, timed out, or cancelled) -> defer / cancelled.
                return j.deliver(.{ .cancelled = true });
            },
            .failed, .not_started => {
                const raw = o.error_text orelse "Agent hook failed";
                // Never fall back to `raw`, which lives in `subagent.Child.arena`
                // and is freed as soon as `onDone` returns (before deferred delivery).
                const msg = a.dupe(u8, raw) catch "Agent hook failed";
                return j.deliver(.{ .failure = msg });
            },
        }
    }
};

fn buildPrompt(a: Allocator, template: []const u8, event: c.HookEvent, input: json.Value) Allocator.Error![]const u8 {
    const json_input = try json.stringifyOpts(a, input, .{ .sort_keys = false, .pretty = true });
    if (std.mem.find(u8, template, "$ARGUMENTS") != null) {
        return util.replaceAll(a, template, "$ARGUMENTS", json_input);
    }
    return std.fmt.allocPrint(a, "{s}\n\nHook event: {t}\nHook event data:\n{s}", .{ template, event, json_input });
}

fn start(ptr: *anyopaque, req: hook_types.AgentRequest, cont: hook_types.EndedCont) Allocator.Error!void {
    const agents: *subagent.Agents = @ptrCast(@alignCast(ptr));
    const rt = agents.rt;
    const j = try rt.gpa.create(Job);
    j.* = .{
        .agents = agents,
        .arena = .init(rt.gpa),
        .event = req.event,
        .cont = cont,
        .holder = .{ .arena = undefined, .max_retries = 0 },
    };
    errdefer {
        j.arena.deinit();
        rt.gpa.destroy(j);
    }
    const a = j.arena.allocator();
    j.holder.arena = a;

    if (req.cancel.requested()) {
        j.deliver(.{ .cancelled = true });
        return;
    }

    const model_key: []const u8 = if (req.agent.model) |wanted| switch (try agent_model.resolve(a, agents.catalog, wanted)) {
        .found => |m| m.key,
        .missing => try a.dupe(u8, wanted),
        .ambiguous => |why| {
            j.deliver(.{ .failure = why });
            return;
        },
    } else "";

    const processed_prompt = try buildPrompt(a, req.agent.prompt, req.event, req.input);
    const schema_val = json.parse(a, hook_response_schema_json) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // static valid JSON schema
    };

    const so_tool = try structured_output.toolWithOptions(a, &j.holder, schema_val, .{
        .description = structured_output_description,
        .enforce_retry_cap = false,
    });
    const extra_tools = try a.alloc(c.Tool, 1);
    extra_tools[0] = so_tool;

    const def: Definition = .{
        .name = "hook-agent",
        .description = "",
        .prompt = system_text,
        .tools = req.agent.tools,
        .disallowed_tools = &disallowed_tools,
        .model = if (model_key.len > 0) model_key else null,
        .permission_mode = "dontAsk",
        .max_turns = req.agent.max_turns,
        .bare = true,
        .source = .builtin,
        .location = "",
    };

    try subagent.launch(agents, .{
        .parent = req.scope,
        .definition = &def,
        .clone_definition = true,
        .prompt = processed_prompt,
        .description = "",
        .tool_use_id = null,
        .model_key = model_key,
        .slot = null,
        .worktree = false,
        .background = false,
        .extra_tools = extra_tools,
        .external_cancel = req.cancel,
        .register_task = false,
        .disable_shell_auto_background = true,
        .is_hook_agent = true,
        .timeout_ms = req.timeout_ms,
        .purpose = .hook_prompt,
    }, .{ .ctx = j, .func = Job.onDone });
    j.in_start = false;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "hook agent: prompt formatting with and without $ARGUMENTS" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = try json.parse(a, "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\"}}");

    const with_args = try buildPrompt(a, "Check: $ARGUMENTS (again: $ARGUMENTS)", .PreToolUse, input);
    try testing.expect(std.mem.find(u8, with_args, "$ARGUMENTS") == null);
    try testing.expect(std.mem.find(u8, with_args, "\"tool_name\": \"Bash\"") != null);
    try testing.expect(std.mem.find(u8, with_args, "Hook event:") == null);

    const without_args = try buildPrompt(a, "Evaluate this call", .PreToolUse, input);
    try testing.expect(std.mem.startsWith(u8, without_args, "Evaluate this call\n\nHook event: PreToolUse\nHook event data:\n"));
    try testing.expect(std.mem.find(u8, without_args, "\"tool_name\": \"Bash\"") != null);
}

const HookAgentWorld = struct {
    const Scope = @import("../runtime/Scope.zig");
    const Tasks = @import("../runtime/tasks.zig");
    const Inbox = @import("../runtime/inbox.zig");
    const PermEngine = @import("../permission/Engine.zig");
    const Executor = @import("../tools/executor.zig").Executor;
    const ToolHost = @import("../tools/Host.zig");
    const HookEngine = @import("../hooks/Engine.zig");
    const hook_config = @import("../hooks/config.zig");
    const McpManager = @import("../mcp/Manager.zig");
    const Catalog = @import("../skills/Catalog.zig");
    const Registry = @import("registry.zig");
    const SystemTmp = @import("../test_util.zig").SystemTmp;
    const types = @import("../model/types.zig");

    const Step = union(enum) {
        reply: []const c.Block,
        hang,
        fail: []const u8,
    };

    const ScriptProvider = struct {
        steps: []const Step,
        index: usize = 0,
        last_purpose: ?types.Purpose = null,
        last_tools: std.ArrayList([]const u8) = .empty,
        last_messages_len: usize = 0,
        last_user_text: []const u8 = "",
        last_tool_result_text: []const u8 = "",
        last_requested_key: ?[]const u8 = null,
        fail_select: bool = false,
        arena: Allocator,

        fn provider(self: *@This()) c.Provider {
            return .{ .ptr = self, .vtable = &.{ .select = selectFn, .inference = inferenceFn } };
        }

        const SelectDone = struct { cont: c.SelectCont, res: c.SelectResult };
        fn selectFn(ptr: *anyopaque, rt: *c.Runtime, arena: Allocator, ctx: c.SelectContext, _: *const c.Cancel, cont: c.SelectCont) error{OutOfMemory}!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.last_purpose = ctx.purpose;
            self.last_requested_key = if (ctx.requested_key) |k| try self.arena.dupe(u8, k) else null;
            const d = try arena.create(SelectDone);
            if (self.fail_select or (ctx.requested_key != null and std.mem.eql(u8, ctx.requested_key.?, "bad/model"))) {
                d.* = .{ .cont = cont, .res = .{ .fail = .{ .err = error.ModelNotFound, .detail = "model missing" } } };
            } else {
                const m = try arena.create(@import("../config/providers.zig").ModelInfo);
                m.* = .{ .id = "m1", .key = "p/m1", .display_name = "m1" };
                const p = try arena.create(@import("../config/providers.zig").ProviderConfig);
                p.* = .{ .id = "p", .base_url = "http://mock", .api_key = "", .protocol = .chat, .auth = .bearer, .default_model = "m1", .models = m[0..1] };
                d.* = .{ .cont = cont, .res = .{ .ok = .{ .provider = p, .model = m, .params = @import("../config/providers.zig").resolveParams(m, .{}) } } };
            }
            rt.complete(.{ .ctx = d, .func = struct {
                fn run(p: ?*anyopaque, r: *c.Runtime, _: c.Runtime.Result) void {
                    const x: *SelectDone = @ptrCast(@alignCast(p.?));
                    x.cont.func(x.cont.ctx, r, x.res);
                }
            }.run }, .{});
        }

        const InferDone = struct { sink: c.EventSink, ev: types.Event };
        const HangWatch = struct { sink: c.EventSink, cancel: *const c.Cancel, rt: *c.Runtime };
        fn inferenceFn(ptr: *anyopaque, rt: *c.Runtime, arena: Allocator, _: c.Selection, req: *const types.Request, sink: c.EventSink) error{OutOfMemory}!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.last_tools.clearRetainingCapacity();
            for (req.tools) |t| try self.last_tools.append(self.arena, try self.arena.dupe(u8, t.name));
            self.last_messages_len = req.messages.len;
            if (req.messages.len > 0 and req.messages[0].blocks.len > 0 and req.messages[0].blocks[0] == .text) {
                self.last_user_text = try self.arena.dupe(u8, req.messages[0].blocks[0].text.text);
            }
            for (req.messages) |m| for (m.blocks) |b| if (b == .tool_result) {
                if (b.tool_result.content == .string) {
                    self.last_tool_result_text = try self.arena.dupe(u8, b.tool_result.content.string);
                }
            };
            const step: Step = if (self.index < self.steps.len) blk: {
                const s = self.steps[self.index];
                self.index += 1;
                break :blk s;
            } else .{ .reply = &.{.{ .text = .{ .text = "done" } }} };
            switch (step) {
                .reply => |blocks| {
                    var has_tool = false;
                    for (blocks) |b| if (b == .tool_use) {
                        has_tool = true;
                    };
                    const d = try arena.create(InferDone);
                    d.* = .{
                        .sink = sink,
                        .ev = .{ .message_complete = .{
                            .id = "msg-1",
                            .model = "m1",
                            .blocks = blocks,
                            .stop_reason = if (has_tool) .tool_use else .end_turn,
                            .usage = .{},
                            .request_id = req.request_id,
                        } },
                    };
                    rt.complete(.{ .ctx = d, .func = deliverEvent }, .{});
                },
                .fail => |msg| {
                    const d = try arena.create(InferDone);
                    d.* = .{ .sink = sink, .ev = .{ .failed = .{ .kind = .network, .message = msg } } };
                    rt.complete(.{ .ctx = d, .func = deliverEvent }, .{});
                },
                .hang => {
                    const w = try arena.create(HangWatch);
                    w.* = .{ .sink = sink, .cancel = req.cancel, .rt = rt };
                    pollHang(w);
                },
            }
        }

        fn deliverEvent(p: ?*anyopaque, r: *c.Runtime, _: c.Runtime.Result) void {
            const x: *InferDone = @ptrCast(@alignCast(p.?));
            x.sink.func(x.sink.ctx, r, x.ev);
        }

        fn pollHang(w: *HangWatch) void {
            if (w.cancel.requested()) {
                w.sink.func(w.sink.ctx, w.rt, .{ .failed = .{ .kind = .unknown, .message = "aborted" } });
                return;
            }
            _ = w.rt.after(5, .{ .ctx = w, .func = struct {
                fn tick(p: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
                    pollHang(@ptrCast(@alignCast(p.?)));
                }
            }.tick }) catch {};
        }
    };

    t: c.Runtime.Testing,
    arena: std.heap.ArenaAllocator,
    tmp: SystemTmp,
    ws: []const u8 = "",
    data_root: []const u8 = "",
    script: ScriptProvider = undefined,
    tools: c.Registry,
    host: ToolHost = undefined,
    bash: @import("../tools/bash.zig").Bash = undefined,
    inbox: Inbox,
    tasks: Tasks = undefined,
    hooks: HookEngine = undefined,
    skill_body: @import("../skills/body.zig").Host = undefined,
    executor: Executor = undefined,
    engine: *PermEngine = undefined,
    mcp: *McpManager = undefined,
    skills: *Catalog = undefined,
    registry: *Registry = undefined,
    svc: c.Services = undefined,
    agents: subagent.Agents = undefined,
    scope: *c.Scope = undefined,
    emitted_frames: usize = 0,
    warnings: std.ArrayList(u8) = .empty,
    done: bool = false,
    outcome: c.HookOutcome = .{},

    fn init(w: *HookAgentWorld, steps: []const Step, hooks_json: []const u8) !void {
        w.* = .{
            .t = try .init(),
            .arena = .init(testing.allocator),
            .tmp = try .init(),
            .tools = .init(testing.allocator),
            .inbox = .init(testing.allocator),
        };
        const a = w.arena.allocator();
        const rt = w.t.rt;
        const root = w.tmp.path();
        for ([_][]const u8{ "ws", "home" }) |d| try w.tmp.dir.createDirPath(testing.io, d);
        for ([_][2][]const u8{ .{ "PATH", "/usr/bin:/bin" }, .{ "HOME", root }, .{ "SHELL", "/bin/bash" } }) |x| try w.t.env.put(x[0], x[1]);
        w.ws = try std.fs.path.join(a, &.{ root, "ws" });
        w.data_root = try std.fs.path.join(a, &.{ root, "data" });
        const data: @import("../config/paths.zig").DataPaths = .{
            .root = w.data_root,
            .project = try std.fs.path.join(a, &.{ w.data_root, "projects/p" }),
        };
        w.script = .{ .steps = steps, .arena = a };
        w.host = .{ .rt = rt, .data = data, .home = root, .config_dir_name = ".qoder" };
        w.tasks = .{ .rt = rt, .output = .{ .ptr = w, .emit = onEmit }, .inbox = &w.inbox };
        w.bash = .{ .host = &w.host, .tasks = &w.tasks, .env = .{} };
        w.hooks = .{ .rt = rt, .warn = .{ .ptr = w, .func = onWarn }, .talk = true };
        w.skill_body = .{ .rt = rt, .engine = null, .bash = &w.bash, .config_dir_name = ".qoder", .user_root = root };
        // Parent session runs in `--yolo` (`bypass_permissions`) to verify hook agents still enforce `dont_ask`.
        w.engine = try .init(rt, .{
            .settings = .{ .merged = json.emptyObject(), .layers = .initFill(json.emptyObject()), .warnings = &.{} },
            .home = root,
            .data = data,
            .config_dir_name = ".qoder",
            .mode = .bypass_permissions,
        });
        w.host.engine = w.engine;
        w.executor = .{ .registry = &w.tools, .hooks = w.hooks.hooks(), .engine = w.engine, .data = data };
        w.mcp = try .init(rt, .{ .registry = &w.tools, .client = .{ .rt = rt, .cwd = "/", .roots = &.{} }, .host = .{ .registry = &w.tools } });
        w.skills = try .load(testing.allocator, testing.io, .{ .cwd = "/no", .config_dir_name = ".q", .user_root = "/no", .home = "/no", .project = false, .user = false });
        w.registry = try .init(testing.allocator, .{});
        w.svc = .{
            .provider = w.script.provider(),
            .registry = &w.tools,
            .tools = w.executor.runner(),
            .hooks = w.hooks.hooks(),
            .output = .{ .ptr = w, .emit = onEmit },
        };
        w.agents = .{
            .rt = rt,
            .svc = &w.svc,
            .registry = w.registry,
            .tools = &w.tools,
            .tasks = &w.tasks,
            .engine = w.engine,
            .executor = &w.executor,
            .skills = w.skills,
            .mcp = w.mcp,
            .hooks = &w.hooks,
            .skill_body = &w.skill_body,
            .homes = .{ .rt = rt, .host = .{ .io = testing.io, .env = w.t.env, .data_root = data.root, .config_dir_name = ".qoder" }, .hooks = &w.hooks, .warn = .{ .ptr = &w.agents, .func = subagent.Agents.warnText } },
            .server_env = .{ .all = w.t.env, .project = w.t.env },
            .catalog = .{},
            .env = w.t.env,
            .data = data,
            .recorder = .{ .rt = rt, .data = data, .session_id = "s" },
            .home = root,
            .version = "0",
            .limits = .{},
            .instruction_files = .{ .user_root = root, .cwd = w.ws },
            .warn = .{ .ptr = w, .func = onWarn },
        };
        try w.tools.setOwned(.builtin, &.{
            try w.agents.tool(a),
            try w.bash.tool(a),
            try @import("../tools/read.zig").tool(a, &w.host),
            try @import("../tools/write.zig").tool(a, &w.host),
        });
        w.scope = try Scope.create(rt, .{
            .session_id = "s",
            .model_key = "p/m1",
            .cwd = w.ws,
            .tools = try c.ToolView.mainView(a, &w.tools, .{}),
        });
        w.hooks.agent_runner = runner(&w.agents);

        var loaded: hook_config.Loaded = .{};
        try hook_config.read(a, &loaded, json.parseOrNull(a, hooks_json).?, .user);
        try testing.expectEqual(@as(usize, 0), loaded.diagnostics.items.len);
        try w.hooks.add(loaded.hooks.items);
    }

    fn deinit(w: *HookAgentWorld) void {
        w.hooks.endBackground();
        while (w.t.rt.busy()) w.t.rt.pumpOnce();
        w.scope.release();
        w.hooks.deinit();
        w.agents.deinit();
        w.registry.destroy();
        w.skills.destroy();
        w.mcp.deinit();
        w.engine.deinit();
        w.tools.deinit();
        w.inbox.deinit();
        w.t.deinit();
        w.tmp.deinit();
        w.arena.deinit();
    }

    fn onEmit(ptr: *anyopaque, _: *const c.Scope, _: c.Frame) void {
        const w: *HookAgentWorld = @ptrCast(@alignCast(ptr));
        w.emitted_frames += 1;
    }

    fn onWarn(ptr: *anyopaque, text: []const u8) void {
        const w: *HookAgentWorld = @ptrCast(@alignCast(ptr));
        w.warnings.print(w.arena.allocator(), "{s}\n", .{text}) catch {};
    }

    fn onHook(ctx: ?*anyopaque, _: *c.Runtime, o: *const c.HookOutcome) void {
        const w: *HookAgentWorld = @ptrCast(@alignCast(ctx.?));
        const a = w.arena.allocator();
        w.outcome = o.*;
        w.outcome.reason = a.dupe(u8, o.reason) catch "";
        w.outcome.hook_name = a.dupe(u8, o.hook_name) catch "";
        w.done = true;
    }

    fn fire(w: *HookAgentWorld, event: c.HookEvent, input_json: []const u8) c.HookOutcome {
        w.done = false;
        const h = w.hooks.hooks();
        h.fire(h.ptr, w.scope, event, json.parseOrNull(w.arena.allocator(), input_json).?, .{ .ctx = w, .func = onHook });
        w.t.rt.pumpUntil(&w.done);
        return w.outcome;
    }

    fn useTool(a: Allocator, id: []const u8, name: []const u8, input_json: []const u8) ![]const c.Block {
        return a.dupe(c.Block, &.{.{ .tool_use = .{
            .id = id,
            .name = name,
            .input = try json.parse(a, input_json),
        } }});
    }
};

test "hook agent: multi-step Read + StructuredOutput retry + recursion guard + no disk/frames" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Wildcard PreToolUse agent hook: hook agent itself calls Read, invalid StructuredOutput,
    // then valid StructuredOutput({ok:true}) without recursing.
    var w: HookAgentWorld = undefined;
    try w.init(&.{},
        \\{"PreToolUse":[{"hooks":[{"type":"agent","prompt":"verify $ARGUMENTS","tools":["Read","Agent"]}]}]}
    );
    defer w.deinit();

    const secret_file = try std.fs.path.join(a, &.{ w.ws, "note.txt" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = secret_file, .data = "safe-marker\n" });

    const read_input = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}\"}}", .{secret_file});
    w.script.steps = &.{
        .{ .reply = try HookAgentWorld.useTool(a, "c1", "Read", read_input) },
        // Invalid StructuredOutput (extra key rejected by additionalProperties: false) -> retries cleanly.
        .{ .reply = try HookAgentWorld.useTool(a, "c2", "StructuredOutput", "{\"ok\":true,\"extra\":1}") },
        .{ .reply = try HookAgentWorld.useTool(a, "c3", "StructuredOutput", "{\"ok\":true}") },
    };

    const out = w.fire(.PreToolUse, "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"echo hi\"}}");
    try testing.expect(out.ran);
    try testing.expectEqual(.allow, out.decision);
    try testing.expectEqual(@as(usize, 3), w.script.index);
    try testing.expectEqual(@import("../model/types.zig").Purpose.hook_prompt, w.script.last_purpose.?);
    // `tools: ["Read", "Agent"]` keeps Read + StructuredOutput and still blocks Agent.
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Read", "StructuredOutput" }), w.script.last_tools.items);
    // Hook agent emits zero stdout frames and creates no transcript/task files on disk.
    try testing.expectEqual(@as(usize, 0), w.emitted_frames);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(testing.io, w.data_root, .{}));
    // `$ARGUMENTS` was expanded in user prompt.
    try testing.expect(std.mem.find(u8, w.script.last_user_text, "\"command\": \"echo hi\"") != null);
    try testing.expect(std.mem.find(u8, w.script.last_user_text, "$ARGUMENTS") == null);
}

test "hook agent: enforces dont_ask even when parent session is bypass_permissions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var w: HookAgentWorld = undefined;
    try w.init(&.{},
        \\{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"agent","prompt":"check"}]}]}
    );
    defer w.deinit();

    const target = try std.fs.path.join(a, &.{ w.ws, "mutated.txt" });
    const write_in = try std.fmt.allocPrint(a, "{{\"file_path\":\"{s}\",\"content\":\"x\"}}", .{target});
    w.script.steps = &.{
        .{ .reply = try HookAgentWorld.useTool(a, "c1", "Write", write_in) },
        .{ .reply = try HookAgentWorld.useTool(a, "c2", "StructuredOutput", "{\"ok\":false}") },
    };

    const out = w.fire(.PreToolUse, "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"echo hi\"}}");
    try testing.expectEqual(.deny, out.decision);
    try testing.expectEqualStrings("Agent hook condition was not met", out.reason);
    // Write was refused by `dont_ask` despite parent `--yolo`, and file was not created.
    try testing.expect(std.mem.find(u8, w.script.last_tool_result_text, "Don't ask") != null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(testing.io, target, .{}));
    // Default denylist excludes Agent while exposing Bash, Read, StructuredOutput, Write.
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Bash", "Read", "StructuredOutput", "Write" }), w.script.last_tools.items);
}

test "hook agent: timeout, maxTurns without StructuredOutput, and provider error semantics" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Timeout -> defer (non-blocking).
    {
        var w: HookAgentWorld = undefined;
        try w.init(&.{.hang},
            \\{"PreToolUse":[{"hooks":[{"type":"agent","prompt":"slow","timeout":0.05,"tools":[]}]}]}
        );
        defer w.deinit();
        const out = w.fire(.PreToolUse, "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\"}}");
        try testing.expectEqual(.none, out.decision);
        try testing.expectEqualDeep(@as([]const []const u8, &.{"StructuredOutput"}), w.script.last_tools.items);
    }

    // 2. Completes without calling StructuredOutput -> defer (non-blocking).
    {
        var w: HookAgentWorld = undefined;
        try w.init(&.{.{ .reply = &.{.{ .text = .{ .text = "looks fine" } }} }},
            \\{"PreToolUse":[{"hooks":[{"type":"agent","prompt":"no tool","maxTurns":2}]}]}
        );
        defer w.deinit();
        const out = w.fire(.PreToolUse, "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\"}}");
        try testing.expectEqual(.none, out.decision);
    }

    // 3. Unknown hook model -> non-blocking error warning, does not block.
    {
        var w: HookAgentWorld = undefined;
        try w.init(&.{},
            \\{"PreToolUse":[{"hooks":[{"type":"agent","prompt":"bad model","model":"bad/model"}]}]}
        );
        defer w.deinit();
        const out = w.fire(.PreToolUse, "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\"}}");
        try testing.expectEqual(.none, out.decision);
        try testing.expectEqualStrings("bad/model", w.script.last_requested_key.?);
        try testing.expect(std.mem.find(u8, w.warnings.items, "Model 'bad/model' is unavailable.") != null);
    }

    // 4. PermissionRequest: ok=true does not grant permission, ok=false denies.
    {
        var w: HookAgentWorld = undefined;
        try w.init(&.{
            .{ .reply = try HookAgentWorld.useTool(a, "c1", "StructuredOutput", "{\"ok\":true}") },
            .{ .reply = try HookAgentWorld.useTool(a, "c2", "StructuredOutput", "{\"ok\":false,\"reason\":\"no perm\"}") },
        },
            \\{"PermissionRequest":[{"hooks":[{"type":"agent","prompt":"check perm","tools":[]}]}]}
        );
        defer w.deinit();
        const ok_out = w.fire(.PermissionRequest, "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\"}}");
        try testing.expect(ok_out.ran and ok_out.decision == .none);
        const deny_out = w.fire(.PermissionRequest, "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\"}}");
        try testing.expectEqual(.deny, deny_out.decision);
        try testing.expectEqualStrings("no perm", deny_out.reason);
    }
}

