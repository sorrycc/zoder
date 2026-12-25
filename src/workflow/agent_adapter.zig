//! Adapter between the workflow script runtime (`workflow/runtime.zig`) and
//! zoder's subagent launcher (`agent/subagent.zig`).
//!
//! Follows qodercli's `workflows/workflow-agent-adapter.ts` and
//! `tools/agent-tool-constraints.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const mcp_names = @import("../mcp/names.zig");
const mcp_tools = @import("../mcp/tools.zig");
const subagent = @import("../agent/subagent.zig");
const agent_model = @import("../agent/model.zig");
const Definition = @import("../agent/definition.zig").Definition;
const Registry = @import("../agent/registry.zig");
const types = @import("types.zig");
const structured_output = @import("structured_output.zig");
const Allocator = std.mem.Allocator;

pub const workflow_subagent_agent_type = "workflow-subagent";

pub const workflow_agent_disallowed_tools = [_][]const u8{
    "Workflow",
    "RunWorkflow",
    "SendUserMessage",
    "Agent",
};

const workflow_text_subagent_prompt =
    \\You are a subagent spawned by a workflow orchestration script. Use the tools available to complete the task.
    \\
    \\CRITICAL: Your final text response is returned **verbatim** as a string to the calling script — it is your return value, not a message to a human.
    \\- Output the literal result (data, JSON, text). Do NOT output confirmations like "Done." or "Sent."
    \\- If asked for JSON, return ONLY the raw JSON — no code fences, no prose, no markdown.
    \\- Do NOT use SendUserMessage to deliver your answer. Put your answer in your final text response.
    \\- Be concise. The script will parse your output.
;

const workflow_structured_subagent_prompt =
    \\You are a subagent spawned by a workflow orchestration script. Use the tools available to complete the task.
    \\
    \\CRITICAL: You MUST call the StructuredOutput tool exactly once to return your final answer. The tool's input schema defines the required shape.
    \\- Do your work (Read files, run commands, etc.), then call StructuredOutput with your answer.
    \\- Do NOT put your answer in a text response. The script reads ONLY the StructuredOutput tool call.
    \\- If the schema validation fails, read the error and call StructuredOutput again with a corrected shape.
    \\- After calling StructuredOutput successfully, end your turn. No acknowledgment needed.
;

const workflow_text_user_note =
    "NOTE: You are running inside a workflow script. Your final text response is returned verbatim as a string to the calling script — it is your return value, not a message to a human. Output the literal result; do not output confirmations like \"Done.\" Be concise — the script will parse your output.";

const workflow_structured_user_note =
    "NOTE: You are running inside a workflow script. You MUST return your final answer by calling the StructuredOutput tool exactly once — the tool's input schema defines the required shape. Do your work, then call StructuredOutput; do NOT put your answer in a text response (the script reads ONLY the tool call). If validation fails, read the error and call StructuredOutput again with a corrected shape.";

/// Tracks one active workflow agent invocation so the parent workflow execution
/// can interrupt it immediately on stop and wait for it to settle.
pub const ActiveChild = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    agents: *subagent.Agents,
    parent_scope: *c.Scope,
    tool_use_id: ?[]const u8,
    invocation: types.AgentInvocation,
    handle: types.AgentHandle,
    /// Callback invoked on the main thread when this child has completely settled
    /// (after worktree cleanup and shell teardown), even if the workflow was aborted.
    on_settled_ctx: *anyopaque,
    on_settled_fn: *const fn (*anyopaque, *ActiveChild) void,
    child_handle: subagent.CancelHandle = .{},
    /// Non-null while an interactive `Agent` permission ask is in flight.
    pending_ask_id: ?[]const u8 = null,
    structured_holder: ?structured_output.Holder = null,
    recent_tools: std.ArrayList([]const u8) = .empty,
    /// Set once `interrupt()` has been requested externally.
    interrupted: bool = false,
    settled: bool = false,

    pub fn interrupt(self: *ActiveChild) void {
        self.interrupted = true;
        if (self.pending_ask_id) |ask_id| {
            self.pending_ask_id = null;
            if (self.agents.executor.asker) |asker| {
                asker.withdraw(asker.ptr, self.parent_scope, ask_id);
            }
        }
        self.child_handle.interrupt();
    }

    fn finish(self: *ActiveChild, outcome: types.AgentOutcome) void {
        if (self.settled) return;
        self.settled = true;
        self.handle.complete(outcome);
        const cb = self.on_settled_fn;
        const cb_ctx = self.on_settled_ctx;
        cb(cb_ctx, self);
        self.recent_tools.deinit(self.gpa);
        self.parent_scope.release();
        var arena = self.arena;
        const gpa = self.gpa;
        arena.deinit();
        gpa.destroy(self);
    }
};

pub const StartParams = struct {
    agents: *subagent.Agents,
    parent_scope: *c.Scope,
    tool_use_id: ?[]const u8,
    invocation: types.AgentInvocation,
    handle: types.AgentHandle,
    on_settled_ctx: *anyopaque,
    on_settled_fn: *const fn (*anyopaque, *ActiveChild) void,
};

/// Starts a workflow subagent asynchronously. Always calls `on_settled_fn` once
/// (possibly synchronously on immediate validation failure) and returns the
/// `ActiveChild` pointer (null if it settled synchronously).
pub fn start(params: StartParams) Allocator.Error!?*ActiveChild {
    const gpa = params.agents.rt.gpa;
    const child = try gpa.create(ActiveChild);
    errdefer gpa.destroy(child);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const cloned_inv = try cloneInvocation(a, params.invocation);
    params.parent_scope.retain();
    child.* = .{
        .gpa = gpa,
        .arena = undefined,
        .agents = params.agents,
        .parent_scope = params.parent_scope,
        .tool_use_id = if (params.tool_use_id) |tid| try a.dupe(u8, tid) else null,
        .invocation = cloned_inv,
        .handle = params.handle,
        .on_settled_ctx = params.on_settled_ctx,
        .on_settled_fn = params.on_settled_fn,
    };
    child.arena = arena;

    if (params.handle.cancel.requested()) {
        child.finish(.{ .err = "Workflow aborted" });
        return null;
    }

    const prompt = util.trimSpace(child.invocation.request.prompt);
    if (prompt.len == 0) {
        child.finish(.{ .err = "agent() requires a non-empty prompt" });
        return null;
    }

    if (child.invocation.request.effectiveAgentType()) |req_type| {
        // Check `Agent` permission through the shared Engine, matching QC
        // `resolveWorkflowAgentDefinition`.
        const call = child.arena.allocator().create(c.ToolCall) catch {
            child.finish(.{ .err = "Out of memory" });
            return null;
        };
        const matched: Registry.Match = child.agents.registry.match(child.arena.allocator(), req_type) catch .{ .unknown = req_type };
        const resolved_name: []const u8 = switch (matched) {
            .found => |d| d.name,
            .unknown, .ambiguous => req_type,
        };
        const input = json.object(child.arena.allocator(), .{
            .prompt = prompt,
            .description = effectiveDescription(child),
            .subagent_type = req_type,
        }) catch json.emptyObject();
        call.* = .{
            .scope = child.parent_scope,
            .id = child.tool_use_id orelse "workflow-spawn",
            .name = "Agent",
            .input = input,
            .message_uuid = @splat(0),
            .arena = child.arena.allocator(),
            .cancel = child.handle.cancel,
        };
        const target: c.PermissionTarget = .{
            .tool = "Agent",
            .kind = .{ .content = resolved_name },
            .default = .allow,
        };
        child.agents.engine.check(call, target, .none, null, .{ .ctx = child, .func = onAgentPermission });
        return if (child.settled) null else child;
    }

    launchWithDefinition(child, null);
    return if (child.settled) null else child;
}

fn onAgentPermission(ctx: ?*anyopaque, _: *c.Runtime, decision: *const c.Decision) void {
    const child: *ActiveChild = @ptrCast(@alignCast(ctx.?));
    if (child.interrupted or child.handle.cancel.requested()) {
        return child.finish(.{ .err = "Workflow aborted" });
    }
    switch (decision.*) {
        .allow => launchExplicitAgentType(child),
        .deny => |r| {
            const msg = child.arena.allocator().dupe(u8, r.message) catch "Agent invocation denied";
            child.finish(.{ .err = msg });
        },
        .ask => |q| {
            // If an approval channel (SDK/stdio asker) is present, ask it;
            // otherwise deny just as headless `-p` does.
            if (child.agents.executor.asker) |asker| {
                const a = child.arena.allocator();
                const req_type = child.invocation.request.effectiveAgentType() orelse "";
                const ask_id = std.fmt.allocPrint(a, "workflow-spawn-{d}-{d}", .{ child.invocation.index, child.invocation.attempt }) catch return child.finish(.{ .err = "Out of memory" });
                const call = a.create(c.ToolCall) catch return child.finish(.{ .err = "Out of memory" });
                call.* = .{
                    .scope = child.parent_scope,
                    .id = ask_id,
                    .name = "Agent",
                    .input = json.object(a, .{
                        .prompt = util.trimSpace(child.invocation.request.prompt),
                        .description = effectiveDescription(child),
                        .subagent_type = req_type,
                    }) catch json.emptyObject(),
                    .message_uuid = @splat(0),
                    .arena = a,
                    .cancel = child.handle.cancel,
                };
                child.pending_ask_id = ask_id;
                asker.ask(asker.ptr, call, decision, .{ .ctx = child, .func = onAgentAskOutcome });
                return;
            }
            const msg = if (q.reason.message.len > 0)
                (child.arena.allocator().dupe(u8, q.reason.message) catch "Agent invocation denied")
            else
                "Agent invocation denied";
            child.finish(.{ .err = msg });
        },
    }
}

fn onAgentAskOutcome(ctx: ?*anyopaque, _: *c.Runtime, outcome: *const c.AskOutcome) void {
    const child: *ActiveChild = @ptrCast(@alignCast(ctx.?));
    child.pending_ask_id = null;
    if (child.interrupted or child.handle.cancel.requested()) {
        return child.finish(.{ .err = "Workflow aborted" });
    }
    switch (outcome.*) {
        .allow => launchExplicitAgentType(child),
        .deny => |d| {
            const msg = if (d.message.len > 0)
                (child.arena.allocator().dupe(u8, d.message) catch "Agent invocation denied")
            else
                "Agent invocation denied";
            child.finish(.{ .err = msg });
        },
        .withdrawn => child.finish(.{ .err = "Agent invocation denied" }),
    }
}

fn launchExplicitAgentType(child: *ActiveChild) void {
    const a = child.arena.allocator();
    const req_type = child.invocation.request.effectiveAgentType() orelse return launchWithDefinition(child, null);
    if (isForkName(req_type)) {
        return child.finish(.{ .err = "Agent type 'fork' is not available because fork agents are disabled." });
    }
    const def: *const Definition = switch (child.agents.registry.match(a, req_type) catch {
        return child.finish(.{ .err = "Out of memory" });
    }) {
        .found => |d| d,
        .ambiguous => |msg| return child.finish(.{ .err = msg }),
        .unknown => {
            const avail = std.mem.join(a, ", ", child.agents.registry.active.keys()) catch "";
            const msg = std.fmt.allocPrint(a, "Unknown agent type: '{s}'. Available types: {s}", .{ req_type, avail }) catch "Unknown agent type";
            return child.finish(.{ .err = msg });
        },
    };
    const denied_agents = child.agents.engine.deniedAgents(a) catch return child.finish(.{ .err = "Out of memory" });
    if (Registry.refusal(a, def, child.parent_scope.tools, denied_agents) catch null) |why| {
        return child.finish(.{ .err = why });
    }
    launchWithDefinition(child, def);
}

fn launchWithDefinition(child: *ActiveChild, explicit_def: ?*const Definition) void {
    const a = child.arena.allocator();
    const s = child.agents;
    const req = child.invocation.request;
    const has_schema = req.schema != null;

    // Build base definition (default workflow-subagent or explicit agentType).
    var base: Definition = if (explicit_def) |d| d.* else defaultWorkflowSubagentDefinition();

    // Merge workflow-mandatory disallowedTools (`Workflow`, `RunWorkflow`, `SendUserMessage`, `Agent`).
    const merged_def_denies = mergeDisallowed(a, base.disallowed_tools, &workflow_agent_disallowed_tools) catch {
        return child.finish(.{ .err = "Out of memory" });
    };
    base.disallowed_tools = merged_def_denies;

    // Validate and compute execution-local tool constraints (`disallowedTools`, `bashCommandClamp`).
    const constraints = buildToolConstraints(a, s, child.parent_scope, req.disallowed_tools, req.bash_command_clamp, merged_def_denies, has_schema) catch |e| switch (e) {
        error.OutOfMemory => return child.finish(.{ .err = "Out of memory" }),
    };
    const tc = switch (constraints) {
        .ok => |v| v,
        .err => |msg| return child.finish(.{ .err = msg }),
    };

    // Compose system prompt (preserving explicit agentType's resolved prompt if non-empty).
    const base_prompt: []const u8 = if (explicit_def) |d|
        util.trimSpace(s.registry.texts.prompt(d, child.parent_scope.tools, s.tools))
    else
        "";
    base.prompt = composePrompt(a, base_prompt, explicit_def != null, has_schema) catch {
        return child.finish(.{ .err = "Out of memory" });
    };

    // Resolve model override.
    const model_key = switch (agent_model.choose(a, s.catalog, util.getenv(s.env, agent_model.env_name), req.model, &base) catch {
        return child.finish(.{ .err = "Out of memory" });
    }) {
        .inherit => "",
        .key => |k| k,
        .bad => |why| return child.finish(.{ .err = why }),
    };

    // Prepare StructuredOutput tool when `schema` is requested.
    var extra_tools: []const c.Tool = &.{};
    if (req.schema) |schema_val| {
        child.structured_holder = .{
            .arena = a,
            .max_retries = structured_output.resolveMaxRetries(s.env),
        };
        const so_tool = structured_output.tool(a, &child.structured_holder.?, schema_val) catch {
            return child.finish(.{ .err = "Out of memory" });
        };
        const list = a.alloc(c.Tool, 1) catch return child.finish(.{ .err = "Out of memory" });
        list[0] = so_tool;
        extra_tools = list;
    }

    const want_worktree = req.isolation == .worktree or (explicit_def != null and base.worktree);
    const effort_str: ?[]const u8 = if (req.effort) |e| e.wireName() else null;
    const desc = effectiveDescription(child);

    subagent.launch(s, .{
        .parent = child.parent_scope,
        .definition = &base,
        .clone_definition = true,
        .prompt = util.trimSpace(req.prompt),
        .description = desc,
        .tool_use_id = child.tool_use_id,
        .model_key = model_key,
        .effort = effort_str,
        .slot = null, // Workflow agents do not consume Agent tool's 20 slots.
        .worktree = want_worktree,
        .background = false,
        .cwd = req.cwd,
        .extra_tools = extra_tools,
        .tool_constraints = tc,
        .external_cancel = child.handle.cancel,
        .register_task = false, // No local_agent task or main-session notification.
        .disable_shell_auto_background = true,
        .on_progress = .{ .ctx = child, .func = onChildProgress },
        .on_query_event = .{ .ctx = child, .func = onChildQueryEvent },
        .handle_out = &child.child_handle,
    }, .{ .ctx = child, .func = onChildDone }) catch {
        child.finish(.{ .err = "Out of memory" });
    };
}

fn onChildProgress(ctx: *anyopaque, tool_name: []const u8, summary: ?[]const u8, tool_uses: u32) void {
    const child: *ActiveChild = @ptrCast(@alignCast(ctx));
    if (child.settled) return;
    const a = child.arena.allocator();
    const entry = if (summary) |s|
        std.fmt.allocPrint(a, "{s}({s})", .{ tool_name, s }) catch tool_name
    else
        std.fmt.allocPrint(a, "{s}()", .{tool_name}) catch tool_name;
    child.recent_tools.append(child.gpa, entry) catch {};
    const start_idx = if (child.recent_tools.items.len > 3) child.recent_tools.items.len - 3 else 0;
    const now_ms = @divTrunc(util.nowNs(child.agents.rt.io), std.time.ns_per_ms);
    child.handle.onProgress(.{
        .last_tool_name = tool_name,
        .last_tool_summary = summary,
        .recent_tool_activities = child.recent_tools.items[start_idx..],
        .tool_calls = if (tool_uses > 0) tool_uses else null,
        .last_progress_at = now_ms,
    });
}

fn onChildQueryEvent(ctx: *anyopaque, ev: subagent.QueryEvent) void {
    const child: *ActiveChild = @ptrCast(@alignCast(ctx));
    if (child.settled) return;
    switch (ev) {
        .activity => child.handle.onQueryEvent(.activity),
        .assistant_tool_uses => |ids| child.handle.onQueryEvent(.{ .assistant_tool_uses = ids }),
        .user_tool_results => |ids| child.handle.onQueryEvent(.{ .user_tool_results = ids }),
    }
}

fn onChildDone(ctx: *anyopaque, _: *c.Runtime, o: *const subagent.Outcome) void {
    const child: *ActiveChild = @ptrCast(@alignCast(ctx));
    child.child_handle = .{};
    const a = child.arena.allocator();

    if (child.interrupted or child.handle.cancel.requested()) {
        return child.finish(.{ .err = "Workflow aborted" });
    }

    switch (o.terminate) {
        .aborted, .timeout, .not_started => {
            const msg = a.dupe(u8, o.error_text orelse "Agent execution failed") catch "Agent execution failed";
            return child.finish(.{ .err = msg });
        },
        .failed => {
            // Distinguish terminal API/provider error (returned as `api_error`
            // so the workflow runtime can retry and return `null` on terminal failure).
            if (o.failure != null) {
                const err_txt = a.dupe(u8, o.error_text orelse "API error") catch "API error";
                return child.finish(.{ .result = .{
                    .content = err_txt,
                    .state = .@"error",
                    .api_error = err_txt,
                    .agent_id = a.dupe(u8, o.agent_id) catch null,
                    .agent_type = a.dupe(u8, o.agent_type) catch null,
                    .output_path = if (o.output_path.len > 0) (a.dupe(u8, o.output_path) catch null) else null,
                    .transcript_path = if (o.transcript_path.len > 0) (a.dupe(u8, o.transcript_path) catch null) else null,
                    .tokens = o.tokens,
                    .tool_calls = o.tool_uses,
                } });
            }
            const msg = a.dupe(u8, o.error_text orelse "Agent execution failed") catch "Agent execution failed";
            return child.finish(.{ .err = msg });
        },
        .max_turns => {
            const msg = std.fmt.allocPrint(a, "Reached the maximum turn limit ({d}); workflow agent did not finish.", .{o.max_turns}) catch "Reached the maximum turn limit; workflow agent did not finish.";
            return child.finish(.{ .err = msg });
        },
        .goal => {},
    }

    var res: types.AgentResult = .{
        .content = a.dupe(u8, o.final_text orelse "") catch "",
        .state = .done,
        .agent_id = a.dupe(u8, o.agent_id) catch null,
        .agent_type = a.dupe(u8, o.agent_type) catch null,
        .output_path = if (o.output_path.len > 0) (a.dupe(u8, o.output_path) catch null) else null,
        .transcript_path = if (o.transcript_path.len > 0) (a.dupe(u8, o.transcript_path) catch null) else null,
        .tokens = o.tokens,
        .tool_calls = o.tool_uses,
    };

    if (child.structured_holder) |*holder| {
        if (holder.retry_cap_exceeded) {
            const msg = holder.retryCapMessage(a) catch "agent({schema}): StructuredOutput retry cap exceeded";
            return child.finish(.{ .err = msg });
        }
        const val = holder.result orelse {
            return child.finish(.{ .err = "agent({schema}): subagent completed without calling StructuredOutput" });
        };
        res.structured = val;
        res.content = json.stringifyOpts(a, val, .{ .sort_keys = false }) catch "";
    }

    child.finish(.{ .result = res });
}

// ---- helpers & constraints --------------------------------------------------

fn effectiveDescription(child: *const ActiveChild) []const u8 {
    const req = child.invocation.request;
    if (req.description) |d| {
        const trimmed = util.trimSpace(d);
        if (trimmed.len > 0) return trimmed;
    }
    if (req.name) |n| {
        const trimmed = util.trimSpace(n);
        if (trimmed.len > 0) return trimmed;
    }
    const p = util.trimSpace(req.prompt);
    return util.cutUtf8(p, 80);
}

fn defaultWorkflowSubagentDefinition() Definition {
    return .{
        .name = workflow_subagent_agent_type,
        .description = "Internal subagent for workflow script orchestration.",
        .prompt = "",
        .tools = &.{"*"},
        .disallowed_tools = &workflow_agent_disallowed_tools,
        .model = null,
        .source = .sdk,
        .location = "workflow",
    };
}

fn composePrompt(a: Allocator, base_prompt: []const u8, preserve_base: bool, structured: bool) Allocator.Error![]const u8 {
    if (preserve_base and base_prompt.len > 0) {
        const note = if (structured) workflow_structured_user_note else workflow_text_user_note;
        return std.fmt.allocPrint(a, "{s}\n\n---\n\n{s}", .{ base_prompt, note });
    }
    return if (structured) workflow_structured_subagent_prompt else workflow_text_subagent_prompt;
}

fn mergeDisallowed(a: Allocator, existing: []const []const u8, extra: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (existing) |s| try appendUnique(a, &out, s);
    for (extra) |s| try appendUnique(a, &out, s);
    return out.items;
}

fn appendUnique(a: Allocator, list: *std.ArrayList([]const u8), item: []const u8) Allocator.Error!void {
    for (list.items) |x| if (std.mem.eql(u8, x, item)) return;
    try list.append(a, item);
}

const ConstraintsBuilt = union(enum) {
    ok: c.ToolConstraints,
    err: []const u8,
};

/// Mirrors QC `applyAgentToolConstraints` in `tools/agent-tool-constraints.ts`.
pub fn buildToolConstraints(
    a: Allocator,
    agents: *subagent.Agents,
    parent_scope: *const c.Scope,
    disallowed_tools: []const []const u8,
    bash_command_clamp: []const []const u8,
    definition_denies: []const []const u8,
    has_schema: bool,
) Allocator.Error!ConstraintsBuilt {
    if (has_schema) {
        for (definition_denies) |r| {
            if (denyMatchesName(r, structured_output.tool_name)) {
                return .{ .err = "agent() schema mode needs StructuredOutput, but the spawn's merged disallowedTools deny it. Spawn refused." };
            }
        }
    }
    if (disallowed_tools.len == 0 and bash_command_clamp.len == 0) {
        return .{ .ok = .{} };
    }

    // Reject bashCommandClamp if an MCP tool aliases Bash.
    if (bash_command_clamp.len > 0) {
        if (agents.tools.find("Bash")) |t| {
            if (mcp_tools.bound(t) != null) {
                return .{ .err = "agent() opts.bashCommandClamp cannot bind under an MCP Bash alias. Spawn refused." };
            }
        }
    }

    // Build validation name pool from parent tools + aliases + Skill + StructuredOutput.
    var pool: std.ArrayList([]const u8) = .empty;
    for (parent_scope.tools.names) |name| {
        try pool.append(a, name);
        if (agents.tools.find(name)) |t| {
            if (mcp_tools.bound(t)) |b| {
                try pool.append(a, b.qualified);
            }
        }
        var alias_buf: [4][]const u8 = undefined;
        for (c.Registry.aliases(name, &alias_buf)) |al| try pool.append(a, al);
    }
    try pool.append(a, "Skill");
    try pool.append(a, structured_output.tool_name);

    for (disallowed_tools) |rule| {
        if (try validateDenyRule(a, rule, pool.items)) |err_msg| {
            return .{ .err = err_msg };
        }
    }

    var denies: std.ArrayList([]const u8) = .empty;
    for (disallowed_tools) |r| try appendUnique(a, &denies, r);
    // Narrowed spawns always strip REPL.
    try appendUnique(a, &denies, "REPL");
    if (bash_command_clamp.len > 0) {
        for ([_][]const u8{ "mcp__*", "PowerShell", "Monitor", "BashInput" }) |r| {
            try appendUnique(a, &denies, r);
        }
    }
    for (denies.items) |r| {
        const tn = ruleToolName(r);
        if (std.mem.eql(u8, tn, "mcp__*") or std.mem.eql(u8, tn, "mcp__*__*")) {
            try appendUnique(a, &denies, "mcp_call");
            break;
        }
    }

    if (has_schema) {
        for (denies.items) |r| {
            if (denyMatchesName(r, structured_output.tool_name)) {
                return .{ .err = "agent() schema mode needs StructuredOutput, but the spawn's merged disallowedTools deny it. Spawn refused." };
            }
        }
    }

    return .{ .ok = .{
        .disallowed_tools = denies.items,
        .bash_command_clamp = bash_command_clamp,
    } };
}

fn ruleToolName(rule: []const u8) []const u8 {
    if (std.mem.findScalar(u8, rule, '(')) |open| {
        if (std.mem.endsWith(u8, rule, ")")) return rule[0..open];
    }
    return rule;
}

fn denyMatchesName(rule: []const u8, name: []const u8) bool {
    const denied = c.Registry.canonicalName(ruleToolName(rule));
    if (std.mem.eql(u8, denied, c.Registry.canonicalName(name))) return true;
    if (!std.mem.startsWith(u8, name, "mcp__") or !std.mem.startsWith(u8, denied, "mcp__")) return false;
    if (std.mem.eql(u8, denied, "mcp__*") or std.mem.eql(u8, denied, "mcp__*__*")) return true;
    const rest = denied["mcp__".len..];
    const server = if (std.mem.endsWith(u8, rest, "__*")) rest[0 .. rest.len - "__*".len] else if (std.mem.find(u8, rest, "__") == null) rest else return false;
    if (server.len == 0) return false;
    const name_rest = name["mcp__".len..];
    return std.mem.startsWith(u8, name_rest, server) and std.mem.startsWith(u8, name_rest[server.len..], "__");
}

fn validateDenyRule(a: Allocator, rule: []const u8, pool: []const []const u8) Allocator.Error!?[]const u8 {
    const name = ruleToolName(rule);
    if (name.len == 0 or std.mem.findAny(u8, name, " \t\r\n()") != null) {
        return try std.fmt.allocPrint(a, "agent() opts.disallowedTools entry '{s}' has an unparseable tool name. Spawn refused.", .{rule});
    }
    var normalized_mcp: ?[]const u8 = null;
    if (name.len >= 5 and std.ascii.eqlIgnoreCase(name[0..5], "mcp__")) {
        const rest = name[5..];
        const first_sep = std.mem.find(u8, rest, "__");
        const p0 = if (first_sep) |idx| rest[0..idx] else rest;
        const p1: ?[]const u8 = if (first_sep) |idx| rest[idx + 2 ..] else null;
        const extra_sep = if (p1) |s| std.mem.find(u8, s, "__") != null else false;
        const bad_star_0 = std.mem.findScalar(u8, p0, '*') != null and !std.mem.eql(u8, p0, "*");
        const bad_star_1 = if (p1) |s| (std.mem.findScalar(u8, s, '*') != null and !std.mem.eql(u8, s, "*")) else false;
        if (extra_sep or p0.len == 0 or (p1 != null and p1.?.len == 0) or bad_star_0 or bad_star_1) {
            return try std.fmt.allocPrint(a, "agent() opts.disallowedTools entry '{s}' is not an MCP tool/server name. Use mcp__*, mcp__server, mcp__server__*, or an exact tool name. Spawn refused.", .{rule});
        }
        normalized_mcp = try mcp_names.rule(a, name);
    } else if (std.mem.findScalar(u8, name, '*') != null) {
        return try std.fmt.allocPrint(a, "agent() opts.disallowedTools entry '{s}' uses a wildcard outside an MCP server specification. Spawn refused.", .{rule});
    }

    for (pool) |cand| {
        if (denyMatchesName(rule, cand)) return null;
    }

    // Check case-insensitive or normalized-MCP typo against pool.
    var corrected: ?[]const u8 = null;
    for (pool) |cand| {
        if (std.ascii.eqlIgnoreCase(cand, name)) {
            corrected = cand;
            break;
        }
    }
    if (corrected == null) {
        if (normalized_mcp) |nm| {
            const nm_lower = try std.ascii.allocLowerString(a, nm);
            for (pool) |cand| {
                const cand_lower = try std.ascii.allocLowerString(a, cand);
                if (denyMatchesName(nm_lower, cand_lower)) {
                    corrected = nm;
                    break;
                }
            }
        }
    }
    if (corrected) |corr| {
        return try std.fmt.allocPrint(a, "agent() opts.disallowedTools entry '{s}' does not match the tool pool; check case and normalized spelling ('{s}'). Spawn refused.", .{ rule, corr });
    }
    return null;
}

fn isForkName(name: []const u8) bool {
    var left: []const u8 = "fork";
    for (name) |ch| {
        if (std.ascii.isWhitespace(ch) or ch == '-' or ch == '_') continue;
        if (left.len == 0 or std.ascii.toLower(ch) != left[0]) return false;
        left = left[1..];
    }
    return left.len == 0;
}

fn cloneInvocation(a: Allocator, inv: types.AgentInvocation) Allocator.Error!types.AgentInvocation {
    const r = inv.request;
    return .{
        .request = .{
            .prompt = try a.dupe(u8, r.prompt),
            .agent_type = if (r.agent_type) |s| try a.dupe(u8, s) else null,
            .type = if (r.type) |s| try a.dupe(u8, s) else null,
            .subagent_type = if (r.subagent_type) |s| try a.dupe(u8, s) else null,
            .description = if (r.description) |s| try a.dupe(u8, s) else null,
            .label = if (r.label) |s| try a.dupe(u8, s) else null,
            .phase = if (r.phase) |s| try a.dupe(u8, s) else null,
            .name = if (r.name) |s| try a.dupe(u8, s) else null,
            .team_name = if (r.team_name) |s| try a.dupe(u8, s) else null,
            .cwd = if (r.cwd) |s| try a.dupe(u8, s) else null,
            .isolation = r.isolation,
            .model = if (r.model) |s| try a.dupe(u8, s) else null,
            .effort = r.effort,
            .schema = if (r.schema) |v| try json.clone(a, v) else null,
            .retries = r.retries,
            .stall_ms = r.stall_ms,
            .stall_ms_explicit = r.stall_ms_explicit,
            .skip = r.skip,
            .skip_reason = if (r.skip_reason) |s| try a.dupe(u8, s) else null,
            .disallowed_tools = try dupeSlice(a, r.disallowed_tools),
            .bash_command_clamp = try dupeSlice(a, r.bash_command_clamp),
        },
        .index = inv.index,
        .label = try a.dupe(u8, inv.label),
        .attempt = inv.attempt,
        .phase_index = inv.phase_index,
        .phase_title = if (inv.phase_title) |s| try a.dupe(u8, s) else null,
    };
}

fn dupeSlice(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*dst, s| dst.* = try a.dupe(u8, s);
    return out;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "workflow agent adapter: deny rule validation and case typos" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pool = [_][]const u8{ "Bash", "Read", "Write", "mcp__db__query", "Skill", "StructuredOutput" };

    try testing.expect((try validateDenyRule(a, "Bash", &pool)) == null);
    try testing.expect((try validateDenyRule(a, "mcp__db__*", &pool)) == null);
    try testing.expect((try validateDenyRule(a, "NonExistentTool", &pool)) == null);

    const typo = (try validateDenyRule(a, "bash", &pool)).?;
    try testing.expect(std.mem.find(u8, typo, "check case and normalized spelling ('Bash')") != null);

    const wild = (try validateDenyRule(a, "Ba*", &pool)).?;
    try testing.expect(std.mem.find(u8, wild, "wildcard outside an MCP server specification") != null);

    const bad_mcp = (try validateDenyRule(a, "mcp__a__b__c", &pool)).?;
    try testing.expect(std.mem.find(u8, bad_mcp, "not an MCP tool/server name") != null);
}
