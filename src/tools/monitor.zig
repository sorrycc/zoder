//! The Monitor tool: watches a long-running shell command and streams stdout
//! lines to the model as task-notification events, with batching, rate limits,
//! and a hard deadline. Follows QC `tools/monitor.ts` and
//! `services/monitor-timeout.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const Bash = @import("bash.zig").Bash;
const Pipeline = @import("monitor_pipeline.zig");
const MonitorProcess = @import("shell/monitor_process.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_timeout_ms: u64 = 300_000;
pub const max_timeout_ms: u64 = 1_800_000;
pub const print_max_timeout_ms: u64 = 600_000;
pub const schema_max_timeout_ms: u64 = 3_600_000;
pub const min_timeout_ms: u64 = 1_000;
const max_background: usize = 64;

const stopping_agent_message =
    "This agent has been stopped and its stop is still completing; it cannot start monitors.";
const interrupted_message =
    "This call was interrupted before the monitor started; nothing is running.";
const ws_unsupported_message =
    "WebSocket monitor source (ws) is not supported by zoder; use command instead.";

const validation_schema_json =
    \\{"type":"object","properties":{"description":{"type":"string"},"timeout_ms":{"type":"number"},"command":{"type":"string"},"ws":{"type":"object"}},"required":["description"],"additionalProperties":true}
;

pub const Monitor = struct {
    bash: *Bash,
    /// Single-shot `-p` caps deadlines at 10m; stream-json / SDK sessions allow 30m.
    single_shot_print: bool = true,
    pipeline_cfg: Pipeline.Config = .{},
    /// Test-only overrides (gated by `ZODER_TEST_TOOLS=1`).
    default_timeout_override_ms: ?u64 = null,
    max_timeout_override_ms: ?u64 = null,

    pub fn initFromEnv(bash: *Bash, single_shot_print: bool, env: *const std.process.Environ.Map, test_tools: bool) Monitor {
        var m: Monitor = .{ .bash = bash, .single_shot_print = single_shot_print };
        if (test_tools) {
            if (parsePositiveU64(env, "ZODER_TEST_MONITOR_BATCH_MS")) |v| m.pipeline_cfg.batch_window_ms = v;
            if (parsePositiveI64(env, "ZODER_TEST_MONITOR_REFILL_MS", std.math.maxInt(i64) / 4)) |v| m.pipeline_cfg.token_refill_ms = v;
            if (parsePositiveI64(env, "ZODER_TEST_MONITOR_OVERLOAD_MS", std.math.maxInt(i64) / 4)) |v| m.pipeline_cfg.overload_stop_ms = v;
            if (parsePositiveU64(env, "ZODER_TEST_MONITOR_DEFAULT_TIMEOUT_MS")) |v| m.default_timeout_override_ms = v;
            if (parsePositiveU64(env, "ZODER_TEST_MONITOR_MAX_TIMEOUT_MS")) |v| m.max_timeout_override_ms = v;
        }
        return m;
    }

    pub fn tool(m: *Monitor, arena: Allocator) Allocator.Error!c.Tool {
        var spec = if (m.single_shot_print)
            try Host.spec(arena, "Monitor")
        else
            try Host.spec(arena, "Monitor stream");
        spec.name = "Monitor";
        return .{
            .ptr = m,
            .spec = spec,
            .validation_schema = json.parseBorrowedOrNull(arena, validation_schema_json) orelse return error.OutOfMemory,
            .vtable = &vtable,
        };
    }

    pub fn maxTimeoutMs(m: *const Monitor) u64 {
        return m.max_timeout_override_ms orelse if (m.single_shot_print) print_max_timeout_ms else max_timeout_ms;
    }

    pub fn resolveTimeoutMs(m: *const Monitor, input: json.Value) u64 {
        const limit = m.maxTimeoutMs();
        const default_ms = m.default_timeout_override_ms orelse default_timeout_ms;
        const v = json.get(input, "timeout_ms") orelse return @min(@max(default_ms, min_timeout_ms), limit);
        const requested: f64 = switch (v) {
            .integer => |n| @floatFromInt(n),
            .float => |f| f,
            else => @floatFromInt(default_ms),
        };
        const normalized = if (std.math.isFinite(requested)) requested else @as(f64, @floatFromInt(default_ms));
        const clamped = @min(@max(normalized, @as(f64, @floatFromInt(min_timeout_ms))), @as(f64, @floatFromInt(limit)));
        return std.math.lossyCast(u64, clamped);
    }
};

fn parsePositiveU64(env: *const std.process.Environ.Map, key: []const u8) ?u64 {
    const raw = util.trimSpace(util.getenv(env, key));
    if (raw.len == 0) return null;
    const n = std.fmt.parseInt(u64, raw, 10) catch return null;
    return if (n > 0) n else null;
}

fn parsePositiveI64(env: *const std.process.Environ.Map, key: []const u8, max_val: i64) ?i64 {
    const v = parsePositiveU64(env, key) orelse return null;
    return @min(std.math.lossyCast(i64, v), max_val);
}

const vtable: c.Tool.VTable = .{
    .normalize = normalize,
    .traits = traits,
    .validate = validate,
    .format_validation_error = formatValidationError,
    .permission_target = permissionTarget,
    .run = run,
};

fn normalize(_: *anyopaque, call: *c.ToolCall) void {
    if (call.input != .object) return;
    if (json.get(call.input, "ws")) |v| if (v == .string) {
        const trimmed = util.trimSpace(v.string);
        if (trimmed.len > 0 and trimmed[0] == '{') {
            if (json.parseOrNull(call.arena, trimmed)) |parsed| if (parsed == .object) {
                json.put(call.arena, &call.input, "ws", parsed) catch {};
            };
        }
    };
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = true };
}

fn validate(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    if (json.get(call.input, "timeout_ms")) |v| {
        const ms: f64 = switch (v) {
            .integer => |n| @floatFromInt(n),
            .float => |f| f,
            else => return "Too small: expected number to be >=1000",
        };
        if (!(ms >= @as(f64, @floatFromInt(min_timeout_ms)))) {
            return "Too small: expected number to be >=1000";
        }
        if (ms > @as(f64, @floatFromInt(schema_max_timeout_ms))) {
            return "timeout_ms must be ≤ 3600000";
        }
    }
    if (json.get(call.input, "command")) |v| if (v == .string) {
        if (hasHiddenControlChars(v.string)) {
            return "command contains control characters that would be hidden in the approval dialog";
        }
    };
    if (json.get(call.input, "ws")) |v| if (v != .null) {
        return ws_unsupported_message;
    };
    const cmd = json.str(call.input, "command");
    if (cmd.len == 0) {
        return "exactly one of command or ws";
    }
    return null;
}

fn formatValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    const a = call.arena;
    if (detail.issue) |iss| {
        if (iss.keyword == .required and json.get(call.input, "description") == null) {
            return try model_errors.formatMissingParameters(a, "Monitor", &.{"description"});
        }
        return model_errors.formatSchemaValidationError(a, "Monitor", call.input, detail);
    }
    if (json.get(call.input, "timeout_ms")) |v| {
        const ms: f64 = switch (v) {
            .integer => |n| @floatFromInt(n),
            .float => |f| f,
            else => -1,
        };
        if (!(ms >= @as(f64, @floatFromInt(min_timeout_ms)) and ms <= @as(f64, @floatFromInt(schema_max_timeout_ms)))) {
            const high = ms > @as(f64, @floatFromInt(schema_max_timeout_ms));
            var path_arr = json.emptyArray(a);
            try json.push(&path_arr, .{ .string = "timeout_ms" });
            const issue = if (high)
                try json.object(a, .{
                    .origin = "number",
                    .code = "too_big",
                    .maximum = schema_max_timeout_ms,
                    .inclusive = true,
                    .path = path_arr,
                    .message = "timeout_ms must be ≤ 3600000",
                })
            else
                try json.object(a, .{
                    .origin = "number",
                    .code = "too_small",
                    .minimum = min_timeout_ms,
                    .inclusive = true,
                    .path = path_arr,
                    .message = "Too small: expected number to be >=1000",
                });
            return try model_errors.formatStructuredInputError(a, issue);
        }
    }
    if (json.get(call.input, "command")) |v| if (v == .string and hasHiddenControlChars(v.string)) {
        var path_arr = json.emptyArray(a);
        try json.push(&path_arr, .{ .string = "command" });
        return try model_errors.formatStructuredInputError(a, try json.object(a, .{
            .code = "custom",
            .path = path_arr,
            .message = "command contains control characters that would be hidden in the approval dialog",
        }));
    };
    if (json.get(call.input, "ws")) |v| if (v != .null) {
        return try model_errors.toolUseError(a, ws_unsupported_message);
    };
    return try model_errors.formatStructuredInputError(a, try json.object(a, .{
        .code = "custom",
        .path = json.emptyArray(a),
        .message = detail.message,
    }));
}
fn hasHiddenControlChars(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x20) {
            if (b != '\t' and b != '\n') return true;
            i += 1;
            continue;
        }
        if (b == 0x7f) return true;
        if (b == 0xc2 and i + 1 < s.len and s[i + 1] >= 0x80 and s[i + 1] <= 0x9f) return true;
        i += 1;
    }
    return false;
}

fn permissionTarget(_: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    return .{
        .tool = "Monitor",
        .kind = .{ .shell = .{ .command = json.str(call.input, "command"), .cwd = call.scope.cwd } },
    };
}

/// Formats a duration the way QC Monitor's notices render it.
pub fn formatDuration(a: Allocator, ms: u64) Allocator.Error![]u8 {
    if (ms < 60_000) {
        if (ms == 0) return a.dupe(u8, "0s");
        return std.fmt.allocPrint(a, "{d}s", .{ms / 1_000});
    }
    var days = ms / 86_400_000;
    var hours = (ms % 86_400_000) / 3_600_000;
    var minutes = (ms % 3_600_000) / 60_000;
    var seconds = ((ms % 60_000) + 500) / 1_000;
    if (seconds == 60) {
        seconds = 0;
        minutes += 1;
    }
    if (minutes == 60) {
        minutes = 0;
        hours += 1;
    }
    if (hours == 24) {
        hours = 0;
        days += 1;
    }
    if (days > 0) {
        if (hours == 0 and minutes == 0) return std.fmt.allocPrint(a, "{d}d", .{days});
        if (minutes == 0) return std.fmt.allocPrint(a, "{d}d {d}h", .{ days, hours });
        return std.fmt.allocPrint(a, "{d}d {d}h {d}m", .{ days, hours, minutes });
    }
    if (hours > 0) {
        if (minutes == 0 and seconds == 0) return std.fmt.allocPrint(a, "{d}h", .{hours});
        if (seconds == 0) return std.fmt.allocPrint(a, "{d}h {d}m", .{ hours, minutes });
        return std.fmt.allocPrint(a, "{d}h {d}m {d}s", .{ hours, minutes, seconds });
    }
    if (minutes > 0) {
        return if (seconds == 0)
            std.fmt.allocPrint(a, "{d}m", .{minutes})
        else
            std.fmt.allocPrint(a, "{d}m {d}s", .{ minutes, seconds });
    }
    return std.fmt.allocPrint(a, "{d}s", .{seconds});
}

pub fn formatTimeoutEvent(a: Allocator, timeout_ms: u64, delivered_events: u64, stderr_path: ?[]const u8) Allocator.Error![]u8 {
    const dur = try formatDuration(a, timeout_ms);
    defer a.free(dur);
    const rearm = "Re-arm it if you still need the watch";
    if (delivered_events == 0) {
        if (stderr_path) |path| {
            return std.fmt.allocPrint(
                a,
                "[Monitor expired after {s} with no events delivered. Its command wrote to stderr, which isn't delivered as events and may mean it failed: see `{s}`. {s} — and widen the filter if silence was unexpected.]",
                .{ dur, path, rearm },
            );
        }
        return std.fmt.allocPrint(
            a,
            "[Monitor expired after {s} with no events delivered. {s} — and widen the filter if silence was unexpected.]",
            .{ dur, rearm },
        );
    }
    const label = if (delivered_events == 1) "event" else "events";
    return std.fmt.allocPrint(
        a,
        "[Monitor expired after {s} with {d} {s} delivered. {s}.]",
        .{ dur, delivered_events, label, rearm },
    );
}

// ---- one monitor ------------------------------------------------------------

const Run = struct {
    m: *Monitor,
    rt: *c.Runtime,
    arena: std.heap.ArenaAllocator,
    scope: *c.Scope,
    call: ?*c.ToolCall,
    cont: c.ToolCont,
    id: [9]u8,
    command: []const u8,
    description: []const u8,
    tool_use_id: []const u8,
    cwd: []const u8,
    output: []const u8,
    timeout_ms: u64,
    shell: []const u8 = "",
    login_path: ?[]const u8 = null,
    snapshot_path: ?[]const u8 = null,
    process: ?*MonitorProcess = null,
    pipeline: Pipeline = undefined,
    pipeline_ready: bool = false,
    flush_timer: ?c.Runtime.TimerId = null,
    timeout_timer: ?c.Runtime.TimerId = null,
    delivered_events: u64 = 0,
    registered: bool = false,
    stopping: bool = false,
    finished: bool = false,

    fn destroy(r: *Run) void {
        r.cancelTimers();
        if (r.pipeline_ready) r.pipeline.deinit();
        if (r.process) |p| p.destroy();
        r.scope.release();
        const gpa = r.rt.gpa;
        r.arena.deinit();
        gpa.destroy(r);
    }

    fn cancelTimers(r: *Run) void {
        if (r.flush_timer) |id| {
            r.rt.cancelTimer(id);
            r.flush_timer = null;
        }
        if (r.timeout_timer) |id| {
            r.rt.cancelTimer(id);
            r.timeout_timer = null;
        }
    }

    fn answer(r: *Run, result: c.ToolResult) void {
        std.debug.assert(r.call != null);
        r.call = null;
        r.cont.func(r.cont.ctx, r.rt, &result);
    }
};

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    begin(@ptrCast(@alignCast(ptr)), call, cont) catch
        cont.func(cont.ctx, call.scope.rt, &Host.failure(call.arena, "Out of memory", false));
}

fn begin(m: *Monitor, call: *c.ToolCall, cont: c.ToolCont) Allocator.Error!void {
    const rt = call.scope.rt;
    const tasks = m.bash.tasks;
    if (call.scope.agent_id) |agent_id| {
        if (tasks.agentById(agent_id)) |owner| if (owner.status == .killed) {
            cont.func(cont.ctx, rt, &Host.failure(call.arena, stopping_agent_message, false));
            return;
        };
    }
    if (call.cancel.requested()) {
        cont.func(cont.ctx, rt, &Host.failure(call.arena, interrupted_message, false));
        return;
    }
    if (tasks.runningShells() >= max_background) {
        cont.func(cont.ctx, rt, &Host.failure(call.arena, "Too many background commands are running. Stop one with TaskStop first.", false));
        return;
    }

    const r = try rt.gpa.create(Run);
    errdefer rt.gpa.destroy(r);
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const command = try a.dupe(u8, json.str(call.input, "command"));
    const description = try a.dupe(u8, json.str(call.input, "description"));
    const id = Tasks.newShellId(rt.io);
    const dir = try m.bash.host.data.tasks(a, call.scope.session_id);

    r.* = .{
        .m = m,
        .rt = rt,
        .arena = undefined,
        .scope = call.scope,
        .call = call,
        .cont = cont,
        .id = id,
        .command = command,
        .description = description,
        .tool_use_id = try a.dupe(u8, call.id),
        .cwd = try a.dupe(u8, call.scope.cwd),
        .output = try std.fmt.allocPrint(a, "{s}/{s}.output", .{ dir, id }),
        .timeout_ms = m.resolveTimeoutMs(call.input),
    };
    r.arena = arena;
    try rt.spawn(.{ .ctx = r, .func = prepared }, prepare, r);
    r.scope.retain();
}

fn prepare(_: Allocator, r: *Run) c.Runtime.Result {
    const io = r.rt.io;
    const a = r.arena.allocator();
    const cwd = Io.Dir.cwd();
    const there = if (cwd.statFile(io, r.cwd, .{})) |st| st.kind == .directory else |_| false;
    if (!there) r.cwd = r.scope.workspace.root;
    const resolved = r.m.bash.resolveSnapshot(a, r.cwd) catch return .{ .ok = false };
    r.shell = resolved.shell;
    r.login_path = resolved.login_path;
    r.snapshot_path = resolved.snapshot_path;
    return .{};
}

fn prepared(ctx: ?*anyopaque, _: *c.Runtime, res: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    const a = r.call.?.arena;
    if (r.scope.agent_id) |agent_id| {
        if (r.m.bash.tasks.agentById(agent_id)) |owner| if (owner.status == .killed) {
            return giveUp(r, Host.failure(a, stopping_agent_message, false));
        };
    }
    if (r.call.?.cancel.requested()) return giveUp(r, Host.failure(a, interrupted_message, false));
    if (r.m.bash.tasks.runningShells() >= max_background) return giveUp(r, Host.failure(a, "Too many background commands are running. Stop one with TaskStop first.", false));
    if (!res.ok) return giveUp(r, Host.failure(a, "Out of memory", false));
    launch(r) catch return giveUp(r, Host.failure(a, "Out of memory", false));
}

fn giveUp(r: *Run, result: c.ToolResult) void {
    r.answer(result);
    r.destroy();
}

fn launch(r: *Run) Allocator.Error!void {
    const a = r.arena.allocator();
    r.pipeline = Pipeline.init(r.rt.gpa, .{
        .ctx = r,
        .emit_event = onPipelineEvent,
        .emit_housekeeping = onPipelineHousekeeping,
        .stop_for_overload = onPipelineOverload,
        .now_ms = onPipelineNow,
        .schedule_flush = onPipelineScheduleFlush,
        .cancel_flush = onPipelineCancelFlush,
    }, r.m.pipeline_cfg);
    r.pipeline_ready = true;

    const launch_env = try @import("bash.zig").launchEnvWithLoginPath(r.m.bash, a, r.scope, r.login_path);
    const full_script = try @import("bash.zig").scriptForWithSnapshot(
        r.m.bash,
        a,
        r.scope,
        r.shell,
        launch_env.host_path,
        launch_env.path,
        r.snapshot_path,
        r.command,
        null,
        null,
    );
    r.process = try MonitorProcess.start(r.rt, .{
        .argv = &.{ r.shell, "-c", full_script },
        .env = &launch_env.env,
        .cwd = r.cwd,
        .output = r.output,
        .max_output_bytes = r.m.bash.max_output_bytes,
        .cancel = &r.rt.root_cancel,
        .on_started = .{ .ctx = r, .func = onStarted },
        .on_stdout = .{ .ctx = r, .func = onStdout },
    }, .{ .ctx = r, .func = onExit });
}

fn onStarted(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    if (r.call == null) return;
    const a = r.call.?.arena;
    const now = Io.Clock.real.now(rt.io).toMilliseconds();
    _ = r.m.bash.tasks.register(.{
        .key = &r.id,
        .public_id = &r.id,
        .kind = .local_bash,
        .is_monitor = true,
        .owner_agent_id = r.scope.agent_id,
        .tool_use_id = r.tool_use_id,
        .description = r.description,
        .command = r.command,
        .output_path = r.output,
        .started_ms = now,
        .deadline_ms = now +| std.math.lossyCast(i64, r.timeout_ms),
        .stop_ctx = r,
        .stop_fn = stopTask,
        .scope = r.scope,
    }) catch {
        r.stopping = true;
        if (r.process) |p| p.stop(.stopped);
        r.answer(Host.failure(a, "Out of memory", false));
        return;
    };
    r.registered = true;

    if (!r.finished and !r.stopping) {
        r.timeout_timer = rt.after(r.timeout_ms, .{ .ctx = r, .func = onTimeout }) catch null;
    }

    const id = a.dupe(u8, &r.id) catch "";
    const dur = formatDuration(a, r.timeout_ms) catch "";
    const ends_with_final = r.scope.agent_id != null and !r.scope.background;
    const follow_up = if (ends_with_final)
        "You will be notified on each event only while you are still working: it is stopped when you give your final response, so do not end your turn to wait for it. If you need its result, wait for it first with a foreground Bash command, such as `until <check>; do sleep 2; done`, and then reply."
    else
        "You will be notified on each event. Keep working — do not poll or sleep. Events may arrive while you are waiting for the user — an event is not their reply.";

    const content = std.fmt.allocPrint(
        a,
        "Monitor started (task {s}, expires in {s} unless the source ends first; you get one notice at expiry — re-arm if you still need the watch). {s}",
        .{ id, dur, follow_up },
    ) catch "";

    const structured = if (ends_with_final)
        json.object(a, .{
            .taskId = id,
            .timeoutMs = r.timeout_ms,
            .persistent = false,
            .endsWithFinalResponse = true,
        }) catch null
    else
        json.object(a, .{
            .taskId = id,
            .timeoutMs = r.timeout_ms,
            .persistent = false,
        }) catch null;

    r.answer(.{ .content = .{ .string = content }, .structured = structured });
}

fn onStdout(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    if (r.finished or r.stopping or !r.pipeline_ready) return;
    const p = r.process orelse return;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(r.rt.gpa);
    p.takeStdout(&buf, r.rt.gpa) catch return;
    if (buf.items.len > 0) r.pipeline.onData(buf.items) catch {};
}

fn onPipelineEvent(ctx: *anyopaque, event: []const u8) void {
    const r: *Run = @ptrCast(@alignCast(ctx));
    if (r.m.bash.tasks.emitMonitorEvent(r.scope.agent_id, &r.id, r.description, event)) {
        r.delivered_events += 1;
    }
}

fn onPipelineHousekeeping(ctx: *anyopaque, event: []const u8) void {
    const r: *Run = @ptrCast(@alignCast(ctx));
    _ = r.m.bash.tasks.emitMonitorEvent(r.scope.agent_id, &r.id, r.description, event);
}

fn onPipelineOverload(ctx: *anyopaque) void {
    const r: *Run = @ptrCast(@alignCast(ctx));
    r.stopping = true;
    r.cancelTimers();
    if (r.registered) {
        r.m.bash.tasks.stopForMonitor(&r.id, .monitor_overload);
    } else if (r.process) |p| {
        p.stop(.stopped);
    }
}

fn onPipelineNow(ctx: *anyopaque) i64 {
    const r: *Run = @ptrCast(@alignCast(ctx));
    return util.monoMs(r.rt.io);
}

fn onPipelineScheduleFlush(ctx: *anyopaque, delay_ms: u64) void {
    const r: *Run = @ptrCast(@alignCast(ctx));
    if (r.flush_timer) |id| r.rt.cancelTimer(id);
    r.flush_timer = r.rt.after(delay_ms, .{ .ctx = r, .func = onFlushTimer }) catch null;
}

fn onPipelineCancelFlush(ctx: *anyopaque) void {
    const r: *Run = @ptrCast(@alignCast(ctx));
    if (r.flush_timer) |id| {
        r.rt.cancelTimer(id);
        r.flush_timer = null;
    }
}

fn onFlushTimer(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    r.flush_timer = null;
    if (r.finished or r.stopping or !r.pipeline_ready) return;
    r.pipeline.onFlushTimer() catch {};
}

fn onTimeout(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    r.timeout_timer = null;
    if (r.finished or r.stopping or !r.pipeline_ready or r.pipeline.isClosed()) return;
    if (r.registered and r.m.bash.tasks.isStoppingOrExited(&r.id)) return;

    // Drain any stdout queued by the worker and flush completed lines before
    // checking event count.
    if (r.process) |p| {
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(r.rt.gpa);
        p.takeStdout(&pending, r.rt.gpa) catch {};
        if (pending.items.len > 0) r.pipeline.onData(pending.items) catch {};
    }
    r.pipeline.flush(false, null) catch {};
    if (r.pipeline.isClosed()) return;
    r.pipeline.dispose();
    r.stopping = true;

    const stderr_path: ?[]const u8 = if (r.process) |p|
        if (p.has_stderr.load(.acquire)) r.output else null
    else
        null;
    const notice = formatTimeoutEvent(r.rt.gpa, r.timeout_ms, r.delivered_events, stderr_path) catch null;
    if (notice) |text| {
        defer r.rt.gpa.free(text);
        _ = r.m.bash.tasks.emitMonitorEvent(r.scope.agent_id, &r.id, r.description, text);
    }
    if (r.registered) {
        r.m.bash.tasks.stopForMonitor(&r.id, .monitor_timeout);
    } else if (r.process) |p| {
        p.stop(.stopped);
    }
}

fn stopTask(ctx: *anyopaque, _: *c.Runtime, _: Tasks.StopReason) void {
    const r: *Run = @ptrCast(@alignCast(ctx));
    r.stopping = true;
    r.cancelTimers();
    if (r.pipeline_ready) r.pipeline.dispose();
    if (r.process) |p| p.stop(.stopped);
}

fn onExit(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
    const r: *Run = @ptrCast(@alignCast(ctx.?));
    r.finished = true;
    r.cancelTimers();
    const p = r.process orelse return r.destroy();
    const e = p.exit;

    if (r.call != null) {
        const a = r.call.?.arena;
        if (r.pipeline_ready) r.pipeline.dispose();
        if (r.call.?.cancel.requested()) return giveUp(r, Host.failure(a, interrupted_message, false));
        const why = e.failed orelse "Monitor failed to start";
        return giveUp(r, Host.failed(a, false, "The command could not be started: {s}", .{why}) catch Host.failure(a, why, false));
    }

    const gpa = r.rt.gpa;
    var tail: ?[]u8 = null;
    defer if (tail) |t| gpa.free(t);

    const suppress_flush = r.stopping or e.why != .none;
    if (r.pipeline_ready) {
        if (suppress_flush) {
            r.pipeline.dispose();
        } else {
            var remaining: std.ArrayList(u8) = .empty;
            defer remaining.deinit(r.rt.gpa);
            p.takeStdout(&remaining, r.rt.gpa) catch {};
            if (remaining.items.len > 0) r.pipeline.onData(remaining.items) catch {};
            r.pipeline.close(&tail) catch {};
        }
    }

    @import("bash.zig").appendExitMarker(r.rt.io, r.output, e);

    if (r.registered) {
        const status: Tasks.Status = if (e.why != .none or e.signal != null)
            .killed
        else if (e.failed != null)
            .failed
        else if (e.code == 0)
            .completed
        else
            .failed;
        _ = r.m.bash.tasks.settle(&r.id, 1, .{
            .status = status,
            .exit_code = e.code,
            .has_stdout = p.has_stdout.load(.acquire),
            .final_event = tail,
            .output_limit_exceeded = e.why == .output_limit,
        });
    }
    r.destroy();
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "monitor: duration formatting matches QC" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { u64, []const u8 }{
        .{ 0, "0s" },
        .{ 1_000, "1s" },
        .{ 59_999, "59s" },
        .{ 60_000, "1m" },
        .{ 90_000, "1m 30s" },
        .{ 300_000, "5m" },
        .{ 600_000, "10m" },
        .{ 1_800_000, "30m" },
        .{ 3_600_000, "1h" },
        .{ 5_400_000, "1h 30m" },
        .{ 5_405_000, "1h 30m 5s" },
        .{ 86_400_000, "1d" },
        .{ 90_000_000, "1d 1h" },
        .{ 90_060_000, "1d 1h 1m" },
    };
    for (cases) |row| {
        try testing.expectEqualStrings(row[1], try formatDuration(a, row[0]));
    }
}

test "monitor: timeout notice formatting matches QC" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings(
        "[Monitor expired after 5m with no events delivered. Re-arm it if you still need the watch — and widen the filter if silence was unexpected.]",
        try formatTimeoutEvent(a, 300_000, 0, null),
    );
    try testing.expectEqualStrings(
        "[Monitor expired after 5m with no events delivered. Its command wrote to stderr, which isn't delivered as events and may mean it failed: see `/tmp/m.output`. Re-arm it if you still need the watch — and widen the filter if silence was unexpected.]",
        try formatTimeoutEvent(a, 300_000, 0, "/tmp/m.output"),
    );
    try testing.expectEqualStrings(
        "[Monitor expired after 10s with 1 event delivered. Re-arm it if you still need the watch.]",
        try formatTimeoutEvent(a, 10_000, 1, "/tmp/m.output"),
    );
    try testing.expectEqualStrings(
        "[Monitor expired after 10s with 3 events delivered. Re-arm it if you still need the watch.]",
        try formatTimeoutEvent(a, 10_000, 3, null),
    );
}

test "monitor: validation and hidden control characters" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var call: c.ToolCall = .{
        .scope = undefined,
        .id = "c1",
        .name = "Monitor",
        .input = .null,
        .message_uuid = undefined,
        .arena = a,
        .cancel = undefined,
    };
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "{\"description\":\"d\",\"command\":\"echo hi\"}", null },
        .{ "{\"description\":\"d\",\"command\":\"echo hi\\tthere\\n\"}", null },
        .{ "{\"description\":\"d\",\"command\":\"echo hi\",\"timeout_ms\":1000}", null },
        .{ "{\"description\":\"d\",\"command\":\"echo hi\",\"timeout_ms\":3600000}", null },
        .{ "{\"description\":\"d\",\"command\":\"echo hi\",\"timeout_ms\":999}", "Too small: expected number to be >=1000" },
        .{ "{\"description\":\"d\",\"command\":\"echo hi\",\"timeout_ms\":3600001}", "timeout_ms must be ≤ 3600000" },
        .{ "{\"description\":\"d\"}", "exactly one of command or ws" },
        .{ "{\"description\":\"d\",\"command\":\"\"}", "exactly one of command or ws" },
        .{ "{\"description\":\"d\",\"ws\":{\"url\":\"wss://example.com/events\"}}", ws_unsupported_message },
        .{ "{\"description\":\"d\",\"command\":\"echo \\u0007\"}", "command contains control characters that would be hidden in the approval dialog" },
        .{ "{\"description\":\"d\",\"command\":\"echo \\r\"}", "command contains control characters that would be hidden in the approval dialog" },
        .{ "{\"description\":\"d\",\"command\":\"echo \\u0085\"}", "command contains control characters that would be hidden in the approval dialog" },
    };
    for (cases) |row| {
        call.input = try json.parse(a, row[0]);
        const got = validate(undefined, &call);
        if (row[1]) |want| {
            try testing.expectEqualStrings(want, got orelse "");
        } else {
            try testing.expect(got == null);
        }
    }
}

test "monitor: end-to-end event delivery, timeout with stderr note, and TaskStop" {
    var env_test = try c.Runtime.Testing.init();
    defer env_test.deinit();
    try env_test.env.put("PATH", "/usr/bin:/bin");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);

    const Collector = struct {
        gpa: Allocator,
        items: std.ArrayList(c.Item) = .empty,
        done: bool = false,
        result_text: []const u8 = "",
        task_id: []const u8 = "",

        fn deinit(col: *@This()) void {
            for (col.items.items) |i| col.gpa.free(i.text);
            col.items.deinit(col.gpa);
        }
        fn push(ptr: *anyopaque, item: c.Item) error{ OutOfMemory, Full }!void {
            const col: *@This() = @ptrCast(@alignCast(ptr));
            var copy = item;
            copy.text = try col.gpa.dupe(u8, item.text);
            try col.items.append(col.gpa, copy);
        }
        fn emit(_: *anyopaque, _: *const c.Scope, _: c.Frame) void {}
        fn onCallDone(ctx: ?*anyopaque, _: *c.Runtime, res: ?*const c.ToolResult) void {
            const col: *@This() = @ptrCast(@alignCast(ctx.?));
            if (res) |r| {
                col.result_text = r.content.string;
                if (r.structured) |v| col.task_id = json.str(v, "taskId");
            }
            col.done = true;
        }
    };

    var col: Collector = .{ .gpa = testing.allocator };
    defer col.deinit();
    var inbox = @import("../runtime/inbox.zig").init(testing.allocator);
    defer inbox.deinit();
    var tasks: Tasks = .{
        .rt = env_test.rt,
        .output = .{ .ptr = &col, .emit = Collector.emit },
        .inbox = &inbox,
        .main_input = .{ .ptr = &col, .push = Collector.push },
    };
    defer tasks.deinit();
    var host: Host = .{
        .rt = env_test.rt,
        .data = .{ .root = root, .project = root, .project_config = root },
        .home = root,
        .config_dir_name = ".qoder",
    };
    var bash_inst: Bash = .{ .host = &host, .tasks = &tasks };
    defer bash_inst.deinit();
    var mon: Monitor = .{
        .bash = &bash_inst,
        .single_shot_print = true,
        .pipeline_cfg = .{ .batch_window_ms = 30 },
    };
    const tool_inst = try mon.tool(a);
    const view: c.ToolView = .{ .names = &.{ "Bash", "Monitor", "TaskStop" } };
    const scope = try @import("../runtime/Scope.zig").create(env_test.rt, .{
        .session_id = "s1",
        .cwd = root,
        .tools = &view,
    });
    defer scope.release();

    // 1. Streaming stdout lines + natural exit.
    var cancel: c.Cancel = .{};
    var call1: c.ToolCall = .{
        .scope = scope,
        .id = "call1",
        .name = "Monitor",
        .input = try json.parse(a, "{\"description\":\"watch events\",\"command\":\"echo alpha; sleep 0.25; echo beta\",\"timeout_ms\":5000}"),
        .message_uuid = undefined,
        .arena = a,
        .cancel = &cancel,
    };
    tool_inst.vtable.run(tool_inst.ptr, &call1, .{ .ctx = &col, .func = Collector.onCallDone });
    env_test.rt.pumpUntil(&col.done);
    try testing.expect(std.mem.find(u8, col.result_text, "Monitor started (task ") != null);
    while (tasks.running() > 0) env_test.rt.pumpOnce();
    try testing.expect(col.items.items.len >= 2);
    try testing.expect(std.mem.find(u8, col.items.items[0].text, "<event>alpha</event>") != null);
    const last1 = col.items.items[col.items.items.len - 1].text;
    try testing.expect(std.mem.find(u8, last1, "Monitor \"watch events\" stream ended") != null);

    // 2. Timeout with no stdout events and stderr output mentions the output file.
    col.done = false;
    const before_count = col.items.items.len;
    var call2: c.ToolCall = .{
        .scope = scope,
        .id = "call2",
        .name = "Monitor",
        .input = try json.parse(a, "{\"description\":\"silent fail\",\"command\":\"echo boom >&2; sleep 10\",\"timeout_ms\":1000}"),
        .message_uuid = undefined,
        .arena = a,
        .cancel = &cancel,
    };
    tool_inst.vtable.run(tool_inst.ptr, &call2, .{ .ctx = &col, .func = Collector.onCallDone });
    env_test.rt.pumpUntil(&col.done);
    while (tasks.running() > 0) env_test.rt.pumpOnce();
    try testing.expectEqual(before_count + 1, col.items.items.len);
    const expiry = col.items.items[before_count].text;
    try testing.expect(std.mem.find(u8, expiry, "Monitor expired after 1s with no events delivered.") != null);
    try testing.expect(std.mem.find(u8, expiry, "Its command wrote to stderr") != null);

    // 3. Output-limit termination suppresses trailing <event> attachment.
    col.done = false;
    const before_limit = col.items.items.len;
    bash_inst.max_output_bytes = 64;
    defer bash_inst.max_output_bytes = @import("shell/process.zig").default_max_output_bytes;
    var call3: c.ToolCall = .{
        .scope = scope,
        .id = "call3",
        .name = "Monitor",
        .input = try json.parse(a, "{\"description\":\"too much\",\"command\":\"printf '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'\",\"timeout_ms\":5000}"),
        .message_uuid = undefined,
        .arena = a,
        .cancel = &cancel,
    };
    tool_inst.vtable.run(tool_inst.ptr, &call3, .{ .ctx = &col, .func = Collector.onCallDone });
    env_test.rt.pumpUntil(&col.done);
    while (tasks.running() > 0) env_test.rt.pumpOnce();
    const limit_msg = col.items.items[col.items.items.len - 1].text;
    try testing.expect(col.items.items.len > before_limit);
    try testing.expect(std.mem.find(u8, limit_msg, "output file exceeded 5 GB") != null);
    try testing.expect(std.mem.find(u8, limit_msg, "<event>") == null);

    // 4. Huge test env values clamp safely without overflowing i64.
    var test_env: std.process.Environ.Map = .init(a);
    try test_env.put("ZODER_TEST_MONITOR_REFILL_MS", "18446744073709551615");
    try test_env.put("ZODER_TEST_MONITOR_OVERLOAD_MS", "18446744073709551615");
    const clamped = Monitor.initFromEnv(&bash_inst, true, &test_env, true);
    try testing.expectEqual(@as(i64, std.math.maxInt(i64) / 4), clamped.pipeline_cfg.token_refill_ms);
    try testing.expectEqual(@as(i64, std.math.maxInt(i64) / 4), clamped.pipeline_cfg.overload_stop_ms);

    // 5. `ws` refusal error names zoder, not headless qodercli.
    try testing.expect(std.mem.find(u8, ws_unsupported_message, "zoder") != null);
    try testing.expect(std.mem.find(u8, ws_unsupported_message, "qodercli") == null);
}
