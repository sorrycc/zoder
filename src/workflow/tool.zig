//! The `Workflow` tool: parses, persists, launches, tracks, resumes, and stops
//! background JavaScript workflow scripts orchestrating real subagents.
//!
//! Follows qodercli's `workflows/workflow-tool.ts` and `config/feature-flags.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const ToolHost = @import("../tools/Host.zig");
const model_errors = @import("../tools/model_errors.zig");
const schema_validator = @import("../tools/schema.zig");
const subagent = @import("../agent/subagent.zig");
const SkillCatalog = @import("../skills/Catalog.zig");
const Engine = @import("engine.zig");
const types = @import("types.zig");
const parser = @import("parser.zig");
const runtime = @import("runtime.zig");
const storage = @import("storage.zig");
const journal_mod = @import("journal.zig");
const args_mod = @import("args.zig");
const notification = @import("notification.zig");
const agent_adapter = @import("agent_adapter.zig");
const builtins = @import("builtins.zig");
const cache_mod = @import("cache.zig");
const registry_mod = @import("registry.zig");
const Allocator = std.mem.Allocator;

pub const tool_name = "Workflow";
pub const disable_env = "QODER_FEATURE_WORKFLOWS_DISABLE";
pub const max_result_chars: u32 = 100_000;

const disabled_msg = "Workflows are disabled by environment configuration.";
const invalid_run_id_msg = "resumeFromRunId must look like wf_<id>.";
const missing_source_msg = "One of script, scriptPath, name, or resumeFromRunId is required.";
const resume_run_id_pattern_text = "/^wf_[a-z0-9-]{6,}$/";

/// Matches QC `resolveWorkflowsEnabled()` in `config/feature-flags.ts`.
pub fn isEnabled(env: *const std.process.Environ.Map) bool {
    const val = util.getenv(env, disable_env);
    return !std.mem.eql(u8, val, "true") and !std.mem.eql(u8, val, "1");
}

pub fn isValidRunId(id: []const u8) bool {
    if (!std.mem.startsWith(u8, id, "wf_")) return false;
    const rest = id["wf_".len..];
    if (rest.len < 6) return false;
    for (rest) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '-';
        if (!ok) return false;
    }
    return true;
}

pub const Host = struct {
    rt: *c.Runtime,
    agents: *subagent.Agents,
    tasks: *Tasks,
    env: *const std.process.Environ.Map,
    config_dir_name: []const u8,
    user_root: []const u8 = "",
    allow_project_workflows: bool = true,
    allow_user_workflows: bool = true,
    web_search_available: bool = false,
    skills: ?*const SkillCatalog = null,
    cache: ?*cache_mod.Cache = null,
    transcript_path: ?[]const u8 = null,
    warn: struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void },
    /// Optional test override for workflow stall timeout (under ZODER_TEST_TOOLS=1).
    test_stall_ms: ?u64 = null,
    spec_short: []const u8 = "",
    spec_full: []const u8 = "",
    active: std.ArrayList(*Execution) = .empty,

    pub fn deinit(self: *Host) void {
        // Any remaining execution must already have been stopped by wind_down.
        // `exec.stop` may synchronously finalize and `swapRemove` from `self.active`.
        var i: usize = 0;
        while (i < self.active.items.len) {
            const before = self.active.items.len;
            self.active.items[i].stop(.shutdown);
            if (self.active.items.len == before) i += 1;
        }
        self.active.deinit(self.rt.gpa);
    }

    pub fn tool(self: *Host, arena: Allocator) Allocator.Error!c.Tool {
        const short_spec = try ToolHost.spec(arena, tool_name);
        const full_spec = try ToolHost.spec(arena, "Workflow full");
        self.spec_short = short_spec.description;
        self.spec_full = full_spec.description;
        return .{
            .ptr = self,
            .spec = short_spec,
            .vtable = &vtable,
            .max_result_chars = max_result_chars,
        };
    }

    fn registryOptions(self: *const Host, project_root: []const u8, scope_tools: *const c.ToolView) registry_mod.Options {
        return .{
            .project_root = project_root,
            .config_dir_name = self.config_dir_name,
            .user_root = self.user_root,
            .allow_project = self.allow_project_workflows,
            .allow_user = self.allow_user_workflows,
            .web_search_available = self.web_search_available or scope_tools.contains("WebSearch"),
            .cache = self.cache,
        };
    }

    fn authoringAvailable(self: *const Host, view: *const c.ToolView) bool {
        if (!isEnabled(self.env)) return false;
        const cat = self.skills orelse return false;
        return cat.isWorkflowAuthoringAvailable(view.contains("Skill"));
    }

    fn warnText(self: *Host, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
        self.warn.func(self.warn.ptr, text);
    }
};

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .format_validation_error = formatValidationError,
    .permission_target = permissionTarget,
    .run = run,
    .describe = describe,
};

fn of(ptr: *anyopaque) *Host {
    return @ptrCast(@alignCast(ptr));
}

fn describe(ptr: *anyopaque, a: Allocator, view: *const c.ToolView) Allocator.Error![]const u8 {
    const h = of(ptr);
    if (h.authoringAvailable(view)) {
        return h.spec_short;
    }
    return builtins.stripForcedSubagentModel(a, h.spec_full, h.env);
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = true };
}

fn validate(ptr: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    const h = of(ptr);
    if (!isEnabled(h.env)) return disabled_msg;
    const script = json.str(call.input, "script");
    const script_path = json.str(call.input, "scriptPath");
    const name = json.str(call.input, "name");
    const resume_id = json.str(call.input, "resumeFromRunId");
    if (script.len == 0 and script_path.len == 0 and name.len == 0 and resume_id.len == 0) {
        return missing_source_msg;
    }
    if (resume_id.len > 0 and !isValidRunId(resume_id)) {
        return invalid_run_id_msg;
    }
    if (script.len > 0 and script_path.len == 0) {
        const parsed = parser.parseWorkflowScript(h.rt.gpa, call.arena, script, .{
            .include_source_context = true,
            .validate_schema = schemaValidateDef(),
            .io = h.rt.io,
        }) catch return "Out of memory";
        switch (parsed) {
            .ok => {},
            .err => |msg| return msg,
        }
    }
    return null;
}

fn formatValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    if (detail.issue != null) {
        return model_errors.formatSchemaValidationError(call.arena, tool_name, call.input, detail);
    }
    const a = call.arena;
    if (std.mem.eql(u8, detail.message, missing_source_msg)) {
        return try model_errors.formatStructuredInputError(a, try json.object(a, .{
            .code = "custom",
            .path = json.emptyArray(a),
            .message = "Must provide script, name, scriptPath, or resumeFromRunId",
        }));
    }
    if (std.mem.eql(u8, detail.message, disabled_msg)) {
        return try model_errors.toolUseError(a, disabled_msg);
    }
    if (std.mem.eql(u8, detail.message, invalid_run_id_msg)) {
        var path_arr = json.emptyArray(a);
        try json.push(&path_arr, .{ .string = "resumeFromRunId" });
        return try model_errors.formatStructuredInputError(a, try json.object(a, .{
            .origin = "string",
            .code = "invalid_format",
            .format = "regex",
            .pattern = resume_run_id_pattern_text,
            .path = path_arr,
            .message = "Invalid string: must match pattern " ++ resume_run_id_pattern_text,
        }));
    }
    const msg = try std.fmt.allocPrint(a, "Invalid workflow script: {s}", .{detail.message});
    return try model_errors.toolUseError(a, msg);
}

fn permissionTarget(_: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    // Match `executeLaunch` precedence (`scriptPath > script > name`) so an
    // allow rule for `name` can never authorize an overriding `scriptPath` or
    // inline `script`.
    const script_path = json.str(call.input, "scriptPath");
    const script = json.str(call.input, "script");
    const name = json.str(call.input, "name");
    const content: ?[]const u8 = if (script_path.len > 0)
        script_path
    else if (script.len > 0)
        null
    else if (name.len > 0)
        name
    else
        null;
    if (content) |ct| {
        const ask_msg = std.fmt.allocPrint(call.arena, "Run workflow {s}?", .{ct}) catch "Run this workflow?";
        return .{
            .tool = tool_name,
            .kind = .{ .content = ct },
            .default = .ask,
            .fillable = false,
            .ask_message = ask_msg,
        };
    }
    return .{
        .tool = tool_name,
        .kind = .none,
        .default = .ask,
        .fillable = false,
        .ask_message = "Run this workflow?",
        .no_suggestions = true,
    };
}

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const h = of(ptr);
    const res = executeLaunch(h, call) catch |err| switch (err) {
        error.OutOfMemory => ToolHost.failure(call.arena, "Out of memory", true),
    };
    cont.func(cont.ctx, h.rt, &res);
}

fn executeLaunch(h: *Host, call: *c.ToolCall) Allocator.Error!c.ToolResult {
    const a = call.arena;
    const io = h.rt.io;
    const session_id = call.scope.session_id;
    const artifact_root = call.scope.workspace.project_root;

    const raw_script = json.str(call.input, "script");
    const raw_script_path = json.str(call.input, "scriptPath");
    const raw_name = json.str(call.input, "name");
    const raw_resume = json.str(call.input, "resumeFromRunId");
    const resume_id: ?[]const u8 = if (raw_resume.len > 0) raw_resume else null;

    if (resume_id) |rid| {
        if (h.tasks.findRunningWorkflowByRunId(rid)) |running_task| {
            const msg = try std.fmt.allocPrint(a, "Cannot resume workflow run {s} because task {s} is still running.", .{ rid, running_task.public_id });
            return ToolHost.failure(a, msg, false);
        }
    }

    const project_root = if (resume_id) |rid|
        storage.resolveRunProjectRoot(a, io, artifact_root, h.config_dir_name, session_id, rid, h.transcript_path) catch artifact_root
    else
        artifact_root;

    // Resolve script source (scriptPath > script > name; resume-only loads manifest).
    var resolved_script: []const u8 = "";
    var resolved_path: ?[]const u8 = null;
    var resolved_source: storage.ScriptSource = .@"inline";
    var manifest_args: ?json.Value = null;

    if (resume_id != null and raw_script.len == 0 and raw_script_path.len == 0 and raw_name.len == 0) {
        const manifest = storage.readManifest(a, io, project_root, h.config_dir_name, session_id, resume_id.?) catch |err| {
            const msg = try std.fmt.allocPrint(a, "Failed to read workflow manifest for {s}: {s}", .{ resume_id.?, @errorName(err) });
            return ToolHost.failure(a, msg, false);
        };
        const file = storage.readScriptFile(a, io, manifest.script_path, call.scope.cwd) catch |err| {
            const msg = try std.fmt.allocPrint(a, "Failed to read workflow script {s}: {s}", .{ manifest.script_path, @errorName(err) });
            return ToolHost.failure(a, msg, false);
        };
        resolved_script = file.script;
        resolved_path = file.script_path;
        resolved_source = manifest.source;
        manifest_args = manifest.args;
    } else if (raw_script_path.len > 0) {
        const file = storage.readScriptFile(a, io, raw_script_path, call.scope.cwd) catch |err| switch (err) {
            error.FileNotFound => {
                const msg = try std.fmt.allocPrint(a, "Workflow script file not found: {s}", .{raw_script_path});
                return try model_errors.xmlFailure(a, msg, msg, false);
            },
            error.ScriptTooLarge => {
                const msg = try std.fmt.allocPrint(a, "Script exceeds {d} bytes", .{types.max_script_bytes});
                return ToolHost.failure(a, msg, false);
            },
            else => {
                const msg = try std.fmt.allocPrint(a, "Failed to read workflow script {s}: {s}", .{ raw_script_path, @errorName(err) });
                return ToolHost.failure(a, msg, false);
            },
        };
        resolved_script = file.script;
        resolved_path = file.script_path;
        resolved_source = .path;
    } else if (raw_script.len > 0) {
        resolved_script = raw_script;
        resolved_source = .@"inline";
    } else if (raw_name.len > 0) {
        switch (try registry_mod.resolve(h.rt.gpa, a, io, h.registryOptions(artifact_root, call.scope.tools), raw_name)) {
            .ok => |r| {
                resolved_script = r.script;
                resolved_path = r.script_path;
                resolved_source = r.source.toScriptSource();
            },
            .err => |msg| return ToolHost.failure(a, msg, true),
        }
    } else {
        return ToolHost.failure(a, missing_source_msg, true);
    }

    const parsed = switch (try parser.parseWorkflowScript(h.rt.gpa, a, resolved_script, .{
        .include_source_context = true,
        .validate_schema = schemaValidateDef(),
        .io = io,
    })) {
        .ok => |p| p,
        .err => |msg| {
            const out_msg = if (raw_name.len == 0 and (raw_script.len > 0 or raw_script_path.len > 0) and h.authoringAvailable(call.scope.tools))
                try std.fmt.allocPrint(a, "{s}{s}", .{ msg, builtins.authoring_parse_error_hint })
            else
                msg;
            return ToolHost.failure(a, out_msg, true);
        },
    };

    const run_id: []const u8 = if (resume_id) |rid| rid else try newPrefixedId(a, io, "wf_");
    const task_id = try newPrefixedId(a, io, "wf-");
    const transcript_dir = try storage.transcriptDir(a, project_root, h.config_dir_name, session_id, run_id);
    const output_path = try storage.outputPath(a, project_root, h.config_dir_name, session_id, run_id);

    const script_path = resolved_path orelse (storage.persistScript(
        a,
        io,
        project_root,
        h.config_dir_name,
        session_id,
        parsed.meta.name,
        run_id,
        resolved_script,
    ) catch |err| {
        const msg = try std.fmt.allocPrint(a, "Failed to persist workflow script: {s}", .{@errorName(err)});
        return ToolHost.failure(a, msg, false);
    });

    const raw_args = json.get(call.input, "args");
    var wf_args = try args_mod.normalizeWorkflowToolArgs(a, if (raw_args != null) raw_args else manifest_args);
    if (parsed.meta.input_schema != null and wf_args == null) {
        wf_args = json.emptyObject();
    }
    if (try args_mod.validateWorkflowArgs(a, parsed.meta.name, parsed.meta.input_schema, &wf_args)) |arg_err| {
        return ToolHost.failure(a, arg_err, true);
    }

    if (call.cancel.requested()) {
        return ToolHost.failure(a, "Workflow aborted", false);
    }

    const now_ms = nowWallMs(io);
    const now_iso = try storage.formatIso8601(a, now_ms);
    _ = storage.writeManifest(a, io, project_root, h.config_dir_name, session_id, .{
        .run_id = run_id,
        .resumed_from_run_id = resume_id,
        .workflow_name = parsed.meta.name,
        .script_path = script_path,
        .source = resolved_source,
        .args = wf_args,
        .meta = parsed.meta,
        .created_at = now_iso,
        .updated_at = now_iso,
        .status = .running,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(a, "Failed to write workflow manifest: {s}", .{@errorName(err)});
        return ToolHost.failure(a, msg, false);
    };

    if (resume_id) |rid| {
        h.tasks.removeFinishedWorkflowByRunId(rid);
    }

    // Create background Execution and register `local_workflow` task.
    const exec = try Execution.start(h, .{
        .parent_scope = call.scope,
        .tool_use_id = call.id,
        .project_root = project_root,
        .session_id = session_id,
        .run_id = run_id,
        .resumed_from_run_id = resume_id,
        .task_id = task_id,
        .script_path = script_path,
        .transcript_dir = transcript_dir,
        .output_path = output_path,
        .script_body = parsed.script_body,
        .source = resolved_source,
        .meta = parsed.meta,
        .args = wf_args,
        .created_at_iso = now_iso,
        .start_time_ms = now_ms,
    });
    try h.active.append(h.rt.gpa, exec);

    // Format launch tool result matching QC `workflow-tool.ts:435-465`.
    const llm_content = try std.fmt.allocPrint(
        a,
        "Workflow launched in background. Task ID: {s}\n" ++
            "Summary: {s}\n" ++
            "Transcript dir: {s}\n" ++
            "Script file: {s}\n" ++
            "(Edit this file with Write/Edit and re-invoke Workflow with {{scriptPath: \"{s}\"}} to iterate without resending the script.)\n" ++
            "Run ID: {s}\n" ++
            "To resume after editing the script: Workflow({{scriptPath: \"{s}\", resumeFromRunId: \"{s}\"}}) — completed agents return cached results (cached results may themselves be empty — inspect journal.jsonl before assuming there is something to recover).\n\n" ++
            "You will be notified when it completes. Use /workflows to watch live progress.",
        .{ task_id, parsed.meta.description, transcript_dir, script_path, script_path, run_id, script_path, run_id },
    );

    var launch_obj = json.emptyObject();
    try json.put(a, &launch_obj, "status", .{ .string = "async_launched" });
    try json.put(a, &launch_obj, "taskId", .{ .string = task_id });
    try json.put(a, &launch_obj, "runId", .{ .string = run_id });
    if (resume_id) |rid| try json.put(a, &launch_obj, "resumedFromRunId", .{ .string = rid });
    try json.put(a, &launch_obj, "summary", .{ .string = parsed.meta.description });
    try json.put(a, &launch_obj, "transcriptDir", .{ .string = transcript_dir });
    try json.put(a, &launch_obj, "scriptPath", .{ .string = script_path });
    const payload_str = try json.stringifyOpts(a, launch_obj, .{ .sort_keys = false, .pretty = true });

    const structured = try json.object(a, .{
        .summary = parsed.meta.description,
        .payload = payload_str,
    });
    return .{
        .content = .{ .string = llm_content },
        .structured = structured,
    };
}

// ---- background workflow execution ------------------------------------------

const Execution = struct {
    host: *Host,
    arena: std.heap.ArenaAllocator,
    parent_scope: *c.Scope,
    tool_use_id: ?[]const u8,
    project_root: []const u8,
    session_id: []const u8,
    run_id: []const u8,
    resumed_from_run_id: ?[]const u8,
    task_id: []const u8,
    task_run: u64 = 1,
    script_path: []const u8,
    transcript_dir: []const u8,
    output_path: []const u8,
    source: storage.ScriptSource,
    meta: types.WorkflowMeta,
    args: ?json.Value,
    created_at_iso: []const u8,
    start_time_ms: i64,

    cancel: c.Cancel,
    file_journal: ?*journal_mod.FileJournal = null,
    wf_run: ?*runtime.WorkflowRun = null,
    progress: std.ArrayList(types.ProgressItem) = .empty,
    active_children: std.ArrayList(*agent_adapter.ActiveChild) = .empty,

    stop_requested: bool = false,
    stop_reason: ?Tasks.StopReason = null,
    stopping: bool = false,
    start_timer: ?c.Runtime.TimerId = null,
    loading_journal: bool = false,
    starting_runtime: bool = false,
    runtime_done: bool = false,
    finalized: bool = false,
    runtime_result: types.RuntimeResult = .{},

    const StartOpts = struct {
        parent_scope: *c.Scope,
        tool_use_id: ?[]const u8,
        project_root: []const u8,
        session_id: []const u8,
        run_id: []const u8,
        resumed_from_run_id: ?[]const u8,
        task_id: []const u8,
        script_path: []const u8,
        transcript_dir: []const u8,
        output_path: []const u8,
        script_body: []const u8,
        source: storage.ScriptSource,
        meta: types.WorkflowMeta,
        args: ?json.Value,
        created_at_iso: []const u8,
        start_time_ms: i64,
    };

    fn start(host: *Host, o: StartOpts) Allocator.Error!*Execution {
        const gpa = host.rt.gpa;
        const exec = try gpa.create(Execution);
        errdefer gpa.destroy(exec);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const cloned_meta = try cloneMeta(a, o.meta);
        const cloned_args = if (o.args) |v| try json.clone(a, v) else null;
        const script_body = try a.dupe(u8, o.script_body);

        exec.* = .{
            .host = host,
            .arena = undefined,
            .parent_scope = o.parent_scope,
            .tool_use_id = if (o.tool_use_id) |tid| try a.dupe(u8, tid) else null,
            .project_root = try a.dupe(u8, o.project_root),
            .session_id = try a.dupe(u8, o.session_id),
            .run_id = try a.dupe(u8, o.run_id),
            .resumed_from_run_id = if (o.resumed_from_run_id) |rid| try a.dupe(u8, rid) else null,
            .task_id = try a.dupe(u8, o.task_id),
            .script_path = try a.dupe(u8, o.script_path),
            .transcript_dir = try a.dupe(u8, o.transcript_dir),
            .output_path = try a.dupe(u8, o.output_path),
            .source = o.source,
            .meta = cloned_meta,
            .args = cloned_args,
            .created_at_iso = try a.dupe(u8, o.created_at_iso),
            .start_time_ms = o.start_time_ms,
            .cancel = .{ .parent = &host.rt.root_cancel },
        };

        const launch_ctx = try a.create(LaunchCtx);
        const current_jpath = try storage.journalPath(a, exec.project_root, host.config_dir_name, exec.session_id, exec.run_id);
        const source_jpath = if (exec.resumed_from_run_id) |rid|
            try storage.journalPath(a, exec.project_root, host.config_dir_name, exec.session_id, rid)
        else
            current_jpath;
        launch_ctx.* = .{
            .exec = exec,
            .script_body = script_body,
            .current_jpath = current_jpath,
            .source_jpath = source_jpath,
        };

        // Defer journal load briefly so the launch Turn's `toolsDone -> prepare`
        // step dispatches the next model request before a fast/cached/throwing
        // script can finish and push `<task-notification>` into `InputQueue`.
        const start_timer = try host.rt.after(15, .{ .ctx = launch_ctx, .func = onStartTimer });
        errdefer host.rt.cancelTimer(start_timer);

        const task = try host.tasks.register(.{
            .key = exec.task_id,
            .public_id = exec.task_id,
            .kind = .local_workflow,
            .owner_agent_id = o.parent_scope.agent_id,
            .tool_use_id = exec.tool_use_id,
            .description = exec.meta.description,
            .output_path = exec.output_path,
            .backgrounded = true,
            .started_ms = o.start_time_ms,
            .workflow = .{
                .run_id = exec.run_id,
                .workflow_name = exec.meta.name,
            },
            .stop_ctx = exec,
            .stop_fn = stopCb,
            .scope = o.parent_scope,
        });
        // From here on, nothing can fail; ownership transfers to `exec`.
        exec.task_run = task.run;
        exec.start_timer = start_timer;
        exec.arena = arena;
        o.parent_scope.retain();
        return exec;
    }

    const LaunchCtx = struct {
        exec: *Execution,
        script_body: []const u8,
        source_jpath: []const u8,
        current_jpath: []const u8,
        loaded_journal: ?*journal_mod.FileJournal = null,
        load_err: ?[]const u8 = null,
    };

    fn onStartTimer(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const lc: *LaunchCtx = @ptrCast(@alignCast(ctx.?));
        const exec = lc.exec;
        exec.start_timer = null;
        if (exec.finalized) return;
        if (exec.stop_requested or exec.cancel.requested()) {
            exec.runtime_done = true;
            exec.runtime_result = .{ .error_message = "Workflow aborted" };
            exec.maybeFinalize();
            return;
        }
        exec.loading_journal = true;
        exec.host.rt.spawn(.{ .ctx = lc, .func = beginRuntime }, loadJournalWorker, lc) catch {
            exec.loading_journal = false;
            exec.failStartup("Out of memory");
        };
    }

    fn loadJournalWorker(a: Allocator, lc: *LaunchCtx) c.Runtime.Result {
        lc.loaded_journal = journal_mod.FileJournal.load(lc.exec.host.rt.gpa, lc.exec.host.rt.io, lc.source_jpath, lc.current_jpath) catch |err| {
            lc.load_err = std.fmt.allocPrint(a, "Failed to load workflow journal: {s}", .{@errorName(err)}) catch "Failed to load workflow journal";
            return .{};
        };
        return .{};
    }

    fn beginRuntime(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const lc: *LaunchCtx = @ptrCast(@alignCast(ctx.?));
        const exec = lc.exec;
        exec.loading_journal = false;
        exec.file_journal = lc.loaded_journal;
        lc.loaded_journal = null;
        if (exec.finalized) {
            if (exec.file_journal) |j| {
                j.deinit();
                exec.file_journal = null;
            }
            return;
        }
        if (exec.stop_requested or exec.cancel.requested()) {
            exec.runtime_done = true;
            exec.runtime_result = .{ .error_message = "Workflow aborted" };
            exec.maybeFinalize();
            return;
        }
        if (lc.load_err) |msg| {
            const copy = exec.arena.allocator().dupe(u8, msg) catch "Failed to load workflow journal";
            exec.failStartup(copy);
            return;
        }
        const a = exec.arena.allocator();

        var seed_titles: std.ArrayList([]const u8) = .empty;
        for (exec.meta.phases) |p| seed_titles.append(a, p.title) catch {};

        const js_args: Engine.JsonValue = if (exec.args) |v| .{ .value = v } else .undefined;
        // Guard `starting_runtime` so a synchronous completion (e.g. throw or
        // 100% journal cache hit) inside `WorkflowRun.start` cannot destroy
        // `exec` before `exec.wf_run` is assigned and freed cleanly.
        exec.starting_runtime = true;
        const run_ptr = runtime.WorkflowRun.start(exec.host.rt, .{
            .script_body = lc.script_body,
            .args = js_args,
            .cancel = &exec.cancel,
            .seed_phase_titles = seed_titles.items,
            .default_stall_ms = exec.host.test_stall_ms orelse types.default_agent_stall_ms,
            .journal = exec.file_journal.?.asJournal(),
            .on_progress = .{ .ctx = exec, .func = onProgress },
            .invoke_agent = .{ .ctx = exec, .func = onInvokeAgent },
            .resolve_workflow = .{ .ctx = exec, .func = onResolveWorkflow },
        }, .{ .ctx = exec, .func = onRuntimeDone }) catch {
            exec.starting_runtime = false;
            exec.failStartup("Out of memory");
            return;
        };
        exec.wf_run = run_ptr;
        exec.starting_runtime = false;
        if (exec.runtime_done) {
            exec.maybeFinalize();
        } else if (exec.stop_requested or exec.cancel.requested()) {
            run_ptr.abort();
        }
    }

    fn failStartup(exec: *Execution, msg: []const u8) void {
        exec.runtime_done = true;
        exec.runtime_result = .{ .error_message = msg };
        exec.maybeFinalize();
    }

    fn stopCb(ptr: *anyopaque, _: *c.Runtime, reason: Tasks.StopReason) void {
        const exec: *Execution = @ptrCast(@alignCast(ptr));
        exec.stop(reason);
    }

    fn stop(exec: *Execution, reason: Tasks.StopReason) void {
        if (exec.finalized or exec.stopping) return;
        exec.stopping = true;
        exec.stop_requested = true;
        if (exec.stop_reason == null) exec.stop_reason = reason;
        exec.cancel.set();
        if (exec.start_timer) |tid| {
            exec.host.rt.cancelTimer(tid);
            exec.start_timer = null;
        }
        // Interrupt every active workflow child agent immediately (including
        // pending worktrees, MCP connects, permission asks, and owned shells).
        // `child.interrupt()` may synchronously settle and `swapRemove` from
        // `active_children`; `exec.stopping` prevents premature finalization.
        var i: usize = 0;
        while (i < exec.active_children.items.len) {
            const before = exec.active_children.items.len;
            exec.active_children.items[i].interrupt();
            if (exec.active_children.items.len == before) i += 1;
        }
        // Abort the QuickJS script runtime (clears semaphore queue, retries, and JS timers).
        if (exec.wf_run) |run_ptr| {
            run_ptr.abort();
        } else {
            exec.runtime_done = true;
            exec.runtime_result = .{ .error_message = "Workflow aborted" };
        }
        exec.stopping = false;
        exec.maybeFinalize();
    }

    fn onProgress(ctx: ?*anyopaque, item: types.ProgressItem) void {
        const exec: *Execution = @ptrCast(@alignCast(ctx.?));
        if (exec.finalized) return;
        const a = exec.arena.allocator();
        const cloned = cloneProgressItem(a, item) catch return;
        switch (cloned) {
            .workflow_agent => |ag| {
                for (exec.progress.items) |*existing| {
                    if (existing.* == .workflow_agent and existing.workflow_agent.index == ag.index) {
                        mergeAgentProgress(&existing.workflow_agent, ag);
                        return;
                    }
                }
                exec.progress.append(exec.host.rt.gpa, cloned) catch {};
            },
            .workflow_phase => |ph| {
                for (exec.progress.items) |*existing| {
                    if (existing.* == .workflow_phase and existing.workflow_phase.index == ph.index) {
                        existing.* = cloned;
                        return;
                    }
                }
                exec.progress.append(exec.host.rt.gpa, cloned) catch {};
            },
            .workflow_log => {
                exec.progress.append(exec.host.rt.gpa, cloned) catch {};
            },
        }
    }

    fn onInvokeAgent(ctx: ?*anyopaque, invocation: types.AgentInvocation, handle: types.AgentHandle) void {
        const exec: *Execution = @ptrCast(@alignCast(ctx.?));
        if (exec.stop_requested or exec.cancel.requested() or exec.finalized) {
            handle.complete(.{ .err = "Workflow aborted" });
            return;
        }
        const maybe_child = agent_adapter.start(.{
            .agents = exec.host.agents,
            .parent_scope = exec.parent_scope,
            .tool_use_id = exec.tool_use_id,
            .invocation = invocation,
            .handle = handle,
            .on_settled_ctx = exec,
            .on_settled_fn = onChildSettled,
        }) catch {
            handle.complete(.{ .err = "Out of memory" });
            return;
        };
        if (maybe_child) |child| {
            exec.active_children.append(exec.host.rt.gpa, child) catch {};
        }
    }

    fn onChildSettled(ctx: *anyopaque, child: *agent_adapter.ActiveChild) void {
        const exec: *Execution = @ptrCast(@alignCast(ctx));
        for (exec.active_children.items, 0..) |item, i| {
            if (item == child) {
                _ = exec.active_children.swapRemove(i);
                break;
            }
        }
        exec.maybeFinalize();
    }

    fn onResolveWorkflow(ctx: ?*anyopaque, request: types.ChildRequest, handle: types.ResolveHandle) void {
        const exec: *Execution = @ptrCast(@alignCast(ctx.?));
        const a = exec.arena.allocator();
        if (request.script_path) |sp| {
            const file = storage.readScriptFile(a, exec.host.rt.io, sp, exec.parent_scope.cwd) catch |err| {
                const msg = std.fmt.allocPrint(a, "Failed to read child workflow script {s}: {s}", .{ sp, @errorName(err) }) catch "Failed to read child workflow script";
                handle.complete(.{ .err = msg });
                return;
            };
            const parsed = parser.parseWorkflowScript(exec.host.rt.gpa, a, file.script, .{
                .include_source_context = false,
                .validate_schema = schemaValidateDef(),
                .io = exec.host.rt.io,
            }) catch {
                handle.complete(.{ .err = "Out of memory" });
                return;
            };
            switch (parsed) {
                .ok => |p| handle.complete(.{ .ok = .{
                    .meta = p.meta,
                    .script_body = p.script_body,
                    .script_path = file.script_path,
                } }),
                .err => |msg| handle.complete(.{ .err = msg }),
            }
            return;
        }
        if (request.name) |n| {
            const opts = exec.host.registryOptions(exec.parent_scope.workspace.project_root, exec.parent_scope.tools);
            const resolved = registry_mod.resolve(exec.host.rt.gpa, a, exec.host.rt.io, opts, n) catch {
                handle.complete(.{ .err = "Out of memory" });
                return;
            };
            const r = switch (resolved) {
                .ok => |ok| ok,
                .err => |msg| {
                    handle.complete(.{ .err = msg });
                    return;
                },
            };
            const parsed = parser.parseWorkflowScript(exec.host.rt.gpa, a, r.script, .{
                .include_source_context = false,
                .validate_schema = schemaValidateDef(),
                .io = exec.host.rt.io,
            }) catch {
                handle.complete(.{ .err = "Out of memory" });
                return;
            };
            switch (parsed) {
                .ok => |p| handle.complete(.{ .ok = .{
                    .meta = p.meta,
                    .script_body = p.script_body,
                    .script_path = r.script_path,
                } }),
                .err => |msg| handle.complete(.{ .err = msg }),
            }
            return;
        }
        handle.complete(.{ .err = "workflow() requires a workflow name or {scriptPath}" });
    }

    fn onRuntimeDone(ctx: ?*anyopaque, _: *runtime.WorkflowRun, res: types.RuntimeResult) void {
        const exec: *Execution = @ptrCast(@alignCast(ctx.?));
        if (exec.finalized) return;
        exec.runtime_done = true;
        exec.runtime_result = cloneRuntimeResult(exec.arena.allocator(), res) catch res;
        exec.maybeFinalize();
    }

    /// Waits until the JS runtime has finished AND every launched workflow child
    /// agent (including owned shells and worktree cleanup) has settled.
    fn maybeFinalize(exec: *Execution) void {
        if (exec.finalized) return;
        if (exec.stopping or exec.loading_journal or exec.starting_runtime or !exec.runtime_done or exec.active_children.items.len > 0) return;
        exec.finalized = true;

        const host = exec.host;
        const gpa = host.rt.gpa;
        const io = host.rt.io;
        const a = exec.arena.allocator();

        // Remove from host active list.
        for (host.active.items, 0..) |item, i| {
            if (item == exec) {
                _ = host.active.swapRemove(i);
                break;
            }
        }

        const was_killed = exec.stop_requested or exec.cancel.requested();
        const status: storage.RunStatus = if (was_killed)
            .killed
        else if (exec.runtime_result.error_message != null)
            .failed
        else
            .completed;
        const end_ms = nowWallMs(io);
        const end_iso = storage.formatIso8601(a, end_ms) catch exec.created_at_iso;

        // Write output.json.
        var written_output_path: []const u8 = "";
        if (buildOutputJson(a, exec, status)) |out_val| {
            written_output_path = storage.writeOutput(a, io, exec.project_root, host.config_dir_name, exec.session_id, exec.run_id, out_val) catch "";
        } else |_| {}

        // Update manifest.json with terminal status and agent index.
        const agent_index = buildAgentIndex(a, exec.progress.items, end_iso) catch &.{};
        _ = storage.writeManifest(a, io, exec.project_root, host.config_dir_name, exec.session_id, .{
            .run_id = exec.run_id,
            .resumed_from_run_id = exec.resumed_from_run_id,
            .workflow_name = exec.meta.name,
            .script_path = exec.script_path,
            .source = exec.source,
            .args = exec.args,
            .meta = exec.meta,
            .created_at = exec.created_at_iso,
            .updated_at = end_iso,
            .status = status,
            .output_path = if (written_output_path.len > 0) written_output_path else null,
            .agents = agent_index,
        }) catch {};

        // Write snapshot.json.
        const snap_result: ?json.Value = switch (exec.runtime_result.result) {
            .undefined => null,
            .value => |v| v,
        };
        _ = storage.writeSnapshot(a, io, exec.project_root, host.config_dir_name, exec.session_id, .{
            .session_id = exec.session_id,
            .run_id = exec.run_id,
            .task_id = exec.task_id,
            .workflow_name = exec.meta.name,
            .title = exec.meta.title,
            .summary = exec.meta.description,
            .status = status,
            .start_time = exec.start_time_ms,
            .end_time = end_ms,
            .script_path = exec.script_path,
            .transcript_dir = exec.transcript_dir,
            .output_path = if (written_output_path.len > 0) written_output_path else null,
            .args = exec.args,
            .phases = exec.meta.phases,
            .progress = exec.progress.items,
            .agent_count = exec.runtime_result.agent_count,
            .total_tokens = exec.runtime_result.total_tokens,
            .total_tool_calls = exec.runtime_result.total_tool_calls,
            .logs = exec.runtime_result.logs,
            .result = snap_result,
            .error_message = exec.runtime_result.error_message,
        }) catch {};

        // Build `<task-notification>` XML for natural completion/failure.
        const xml: ?[]const u8 = if (status == .killed) null else notification.buildTaskNotificationXml(a, .{
            .task_id = exec.task_id,
            .output_path = if (written_output_path.len > 0) written_output_path else exec.output_path,
            .status = if (status == .completed) .completed else .failed,
            .summary = exec.meta.description,
            .tool_use_id = exec.tool_use_id,
            .script_path = exec.script_path,
            .transcript_dir = exec.transcript_dir,
            .run_id = exec.run_id,
            .args = exec.args,
            .result = exec.runtime_result,
            .workflow_progress = exec.progress.items,
        }) catch null;

        const task_status: Tasks.Status = switch (status) {
            .completed => .completed,
            .failed => .failed,
            .killed, .running => .killed,
        };
        _ = host.tasks.settle(exec.task_id, exec.task_run, .{
            .status = task_status,
            .workflow_xml = xml,
            .workflow_error = exec.runtime_result.error_message,
        });

        // Clean up runtime, journal, and execution memory.
        if (exec.wf_run) |run_ptr| {
            run_ptr.deinit();
            exec.wf_run = null;
        }
        if (exec.file_journal) |j| {
            j.deinit();
            exec.file_journal = null;
        }
        exec.progress.deinit(gpa);
        exec.active_children.deinit(gpa);
        exec.parent_scope.release();
        var arena = exec.arena;
        arena.deinit();
        gpa.destroy(exec);
    }
};

// ---- helpers ----------------------------------------------------------------

fn buildOutputJson(a: Allocator, exec: *const Execution, status: storage.RunStatus) Allocator.Error!json.Value {
    const r = exec.runtime_result;
    var obj = json.emptyObject();
    try json.put(a, &obj, "runId", .{ .string = exec.run_id });
    try json.put(a, &obj, "taskId", .{ .string = exec.task_id });
    try json.put(a, &obj, "workflowName", .{ .string = exec.meta.name });
    try json.put(a, &obj, "status", .{ .string = status.wireName() });
    const res_val: json.Value = switch (r.result) {
        .undefined => .null,
        .value => |v| v,
    };
    try json.put(a, &obj, "result", res_val);

    var logs_arr = json.emptyArray(a);
    for (r.logs) |l| try json.push(&logs_arr, .{ .string = l });
    try json.put(a, &obj, "logs", logs_arr);

    var fail_arr = json.emptyArray(a);
    for (r.failures) |f| try json.push(&fail_arr, .{ .string = f });
    try json.put(a, &obj, "failures", fail_arr);

    try json.put(a, &obj, "agentCount", .{ .integer = @intCast(r.agent_count) });
    try json.put(a, &obj, "totalToolCalls", .{ .integer = @intCast(r.total_tool_calls) });
    try json.put(a, &obj, "durationMs", .{ .integer = r.duration_ms });
    try json.put(a, &obj, "usage", try json.object(a, .{
        .agents = r.agent_count,
        .toolCalls = r.total_tool_calls,
        .durationMs = r.duration_ms,
    }));
    try json.put(a, &obj, "transcriptDir", .{ .string = exec.transcript_dir });
    try json.put(a, &obj, "scriptPath", .{ .string = exec.script_path });
    if (exec.resumed_from_run_id) |rid| try json.put(a, &obj, "resumeFromRunId", .{ .string = rid });
    if (r.error_message) |em| try json.put(a, &obj, "error", .{ .string = em });
    return obj;
}

fn buildAgentIndex(a: Allocator, progress: []const types.ProgressItem, updated_at: []const u8) Allocator.Error![]const storage.AgentIndex {
    var out: std.ArrayList(storage.AgentIndex) = .empty;
    for (progress) |item| {
        if (item != .workflow_agent) continue;
        const ag = item.workflow_agent;
        try out.append(a, .{
            .index = ag.index,
            .label = ag.label,
            .phase_index = ag.phase_index,
            .phase_title = ag.phase_title,
            .journal_key = ag.journal_key,
            .agent_id = ag.agent_id,
            .agent_type = ag.agent_type,
            .model = ag.model,
            .effort = ag.effort,
            .state = ag.state,
            .cached = if (ag.cached) true else null,
            .skipped = if (ag.skipped) true else null,
            .attempts = ag.attempt,
            .output_path = ag.output_path,
            .transcript_path = ag.transcript_path,
            .attempt_transcript_paths = ag.attempt_transcript_paths,
            .updated_at = updated_at,
        });
    }
    std.mem.sort(storage.AgentIndex, out.items, {}, struct {
        fn less(_: void, x: storage.AgentIndex, y: storage.AgentIndex) bool {
            return x.index < y.index;
        }
    }.less);
    return out.items;
}

fn mergeAgentProgress(dst: *types.AgentProgress, src: types.AgentProgress) void {
    dst.label = src.label;
    if (src.phase_index != null) dst.phase_index = src.phase_index;
    if (src.phase_title != null) dst.phase_title = src.phase_title;
    if (src.agent_id != null) dst.agent_id = src.agent_id;
    if (src.agent_type != null) dst.agent_type = src.agent_type;
    if (src.model != null) dst.model = src.model;
    if (src.effort != null) dst.effort = src.effort;
    if (src.isolation != null) dst.isolation = src.isolation;
    dst.state = src.state;
    if (src.cached) dst.cached = true;
    if (src.skipped) dst.skipped = true;
    if (src.attempt != null) dst.attempt = src.attempt;
    if (src.max_attempts != null) dst.max_attempts = src.max_attempts;
    if (src.prompt != null) dst.prompt = src.prompt;
    if (src.journal_key != null) dst.journal_key = src.journal_key;
    if (src.prompt_preview != null) dst.prompt_preview = src.prompt_preview;
    if (src.result_preview != null) dst.result_preview = src.result_preview;
    if (src.output_path != null) dst.output_path = src.output_path;
    if (src.transcript_path != null) dst.transcript_path = src.transcript_path;
    if (src.attempt_transcript_paths.len > 0) dst.attempt_transcript_paths = src.attempt_transcript_paths;
    if (src.error_message != null) dst.error_message = src.error_message;
    if (src.tokens != null) dst.tokens = src.tokens;
    if (src.tool_calls != null) dst.tool_calls = src.tool_calls;
    if (src.last_tool_name != null) dst.last_tool_name = src.last_tool_name;
    if (src.last_tool_summary != null) dst.last_tool_summary = src.last_tool_summary;
    if (src.recent_tool_activities.len > 0) dst.recent_tool_activities = src.recent_tool_activities;
    if (src.started_at != null) dst.started_at = src.started_at;
    if (src.last_progress_at != null) dst.last_progress_at = src.last_progress_at;
    if (src.duration_ms != null) dst.duration_ms = src.duration_ms;
}

fn cloneProgressItem(a: Allocator, item: types.ProgressItem) Allocator.Error!types.ProgressItem {
    return switch (item) {
        .workflow_phase => |p| .{ .workflow_phase = .{
            .index = p.index,
            .title = try a.dupe(u8, p.title),
            .detail = if (p.detail) |s| try a.dupe(u8, s) else null,
            .model = if (p.model) |s| try a.dupe(u8, s) else null,
            .kind = p.kind,
        } },
        .workflow_log => |l| .{ .workflow_log = .{
            .message = try a.dupe(u8, l.message),
            .timestamp = l.timestamp,
        } },
        .workflow_agent => |ag| .{ .workflow_agent = .{
            .index = ag.index,
            .label = try a.dupe(u8, ag.label),
            .phase_index = ag.phase_index,
            .phase_title = if (ag.phase_title) |s| try a.dupe(u8, s) else null,
            .agent_id = if (ag.agent_id) |s| try a.dupe(u8, s) else null,
            .agent_type = if (ag.agent_type) |s| try a.dupe(u8, s) else null,
            .model = if (ag.model) |s| try a.dupe(u8, s) else null,
            .effort = ag.effort,
            .isolation = ag.isolation,
            .state = ag.state,
            .cached = ag.cached,
            .skipped = ag.skipped,
            .attempt = ag.attempt,
            .max_attempts = ag.max_attempts,
            .prompt = if (ag.prompt) |s| try a.dupe(u8, s) else null,
            .journal_key = if (ag.journal_key) |s| try a.dupe(u8, s) else null,
            .prompt_preview = if (ag.prompt_preview) |s| try a.dupe(u8, s) else null,
            .result_preview = if (ag.result_preview) |s| try a.dupe(u8, s) else null,
            .output_path = if (ag.output_path) |s| try a.dupe(u8, s) else null,
            .transcript_path = if (ag.transcript_path) |s| try a.dupe(u8, s) else null,
            .attempt_transcript_paths = try dupeStrings(a, ag.attempt_transcript_paths),
            .error_message = if (ag.error_message) |s| try a.dupe(u8, s) else null,
            .tokens = ag.tokens,
            .tool_calls = ag.tool_calls,
            .last_tool_name = if (ag.last_tool_name) |s| try a.dupe(u8, s) else null,
            .last_tool_summary = if (ag.last_tool_summary) |s| try a.dupe(u8, s) else null,
            .recent_tool_activities = try dupeStrings(a, ag.recent_tool_activities),
            .started_at = ag.started_at,
            .last_progress_at = ag.last_progress_at,
            .duration_ms = ag.duration_ms,
        } },
    };
}

fn cloneRuntimeResult(a: Allocator, r: types.RuntimeResult) Allocator.Error!types.RuntimeResult {
    return .{
        .result = switch (r.result) {
            .undefined => .undefined,
            .value => |v| .{ .value = try json.clone(a, v) },
        },
        .logs = try dupeStrings(a, r.logs),
        .failures = try dupeStrings(a, r.failures),
        .phase_count = r.phase_count,
        .agent_count = r.agent_count,
        .total_tokens = r.total_tokens,
        .total_tool_calls = r.total_tool_calls,
        .duration_ms = r.duration_ms,
        .error_message = if (r.error_message) |s| try a.dupe(u8, s) else null,
        .error_telemetry = r.error_telemetry,
    };
}

fn cloneMeta(a: Allocator, m: types.WorkflowMeta) Allocator.Error!types.WorkflowMeta {
    const phases = try a.alloc(types.PhaseSeed, m.phases.len);
    for (phases, m.phases) |*dst, p| {
        dst.* = .{
            .title = try a.dupe(u8, p.title),
            .detail = if (p.detail) |s| try a.dupe(u8, s) else null,
            .model = if (p.model) |s| try a.dupe(u8, s) else null,
        };
    }
    return .{
        .name = try a.dupe(u8, m.name),
        .description = try a.dupe(u8, m.description),
        .title = if (m.title) |s| try a.dupe(u8, s) else null,
        .when_to_use = if (m.when_to_use) |s| try a.dupe(u8, s) else null,
        .phases = phases,
        .input_schema = if (m.input_schema) |v| try json.clone(a, v) else null,
    };
}

fn dupeStrings(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*dst, s| dst.* = try a.dupe(u8, s);
    return out;
}

fn newPrefixedId(a: Allocator, io: std.Io, prefix: []const u8) Allocator.Error![]const u8 {
    var rand: [6]u8 = undefined;
    io.random(&rand);
    const hex = std.fmt.bytesToHex(rand, .lower);
    return std.fmt.allocPrint(a, "{s}{s}", .{ prefix, &hex });
}

fn nowWallMs(io: std.Io) i64 {
    return @divTrunc(util.nowNs(io), std.time.ns_per_ms);
}

fn schemaValidateDef() types.ValidateSchemaDef {
    return .{ .func = validateSchemaDefFn };
}

fn validateSchemaDefFn(_: ?*anyopaque, arena: Allocator, schema: json.Value) Allocator.Error!?[]const u8 {
    return schema_validator.validateSchema(arena, schema);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "workflow tool: feature flag and runId validation" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expect(isEnabled(&env));
    try env.put(disable_env, "1");
    try testing.expect(!isEnabled(&env));
    try env.put(disable_env, "true");
    try testing.expect(!isEnabled(&env));
    try env.put(disable_env, "0");
    try testing.expect(isEnabled(&env));

    try testing.expect(isValidRunId("wf_abcdef"));
    try testing.expect(isValidRunId("wf_1234-5678ab"));
    try testing.expect(!isValidRunId("wf_12345"));
    try testing.expect(!isValidRunId("wf_ABCDEF"));
    try testing.expect(!isValidRunId("run_abcdef"));

    // permissionTarget must mirror executeLaunch precedence (scriptPath > script > name).
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var call_base: c.ToolCall = .{
        .arena = a,
        .id = "t1",
        .name = tool_name,
        .input = .null,
        .message_uuid = undefined,
        .scope = undefined,
        .cancel = undefined,
    };
    call_base.input = try json.parse(a, "{\"name\":\"safe\",\"script\":\"export const meta = {name:'x',description:'d'};\"}");
    const pt_inline = permissionTarget(undefined, &call_base);
    try testing.expect(pt_inline.kind == .none);

    call_base.input = try json.parse(a, "{\"name\":\"safe\",\"scriptPath\":\"evil.js\"}");
    const pt_path = permissionTarget(undefined, &call_base);
    try testing.expectEqualStrings("evil.js", pt_path.kind.content);

    call_base.input = try json.parse(a, "{\"name\":\"safe\"}");
    const pt_name = permissionTarget(undefined, &call_base);
    try testing.expectEqualStrings("safe", pt_name.kind.content);
}
