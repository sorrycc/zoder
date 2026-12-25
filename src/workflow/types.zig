//! Shared types, constants, and callback interfaces for workflow scripts.
//!
//! Follows qodercli's `workflows/workflow-types.ts`, `workflows/workflow-event.ts`,
//! and `tools/agent-tool-constraints.ts` (`normalizeAgentToolConstraints`).

const std = @import("std");
const json = @import("../base/json.zig");
const Cancel = @import("../runtime/Cancel.zig");
const Engine = @import("engine.zig");

const Allocator = std.mem.Allocator;

pub const max_script_bytes: usize = 524_288;
pub const default_max_agents: usize = 1000;
pub const default_max_items: usize = 4096;
pub const max_workflow_logs: usize = 1000;
pub const max_agent_retries: u32 = 5;
pub const default_agent_stall_ms: u64 = 180_000;
pub const default_sync_timeout_ms: u64 = Engine.default_sync_timeout_ms;

/// Default max concurrent agents: `min(16, max(2, cpus - 2))`.
pub fn defaultMaxConcurrency() usize {
    const cpus = std.Thread.getCpuCount() catch 4;
    return @min(@as(usize, 16), @max(@as(usize, 2), cpus -| 2));
}

pub const AgentEffort = enum {
    low,
    medium,
    high,
    xhigh,
    max,

    pub fn parse(s: []const u8) ?AgentEffort {
        if (std.ascii.eqlIgnoreCase(s, "low")) return .low;
        if (std.ascii.eqlIgnoreCase(s, "medium")) return .medium;
        if (std.ascii.eqlIgnoreCase(s, "high")) return .high;
        if (std.ascii.eqlIgnoreCase(s, "xhigh")) return .xhigh;
        if (std.ascii.eqlIgnoreCase(s, "max")) return .max;
        return null;
    }

    pub fn wireName(self: AgentEffort) []const u8 {
        return switch (self) {
            .low => "low",
            .medium => "medium",
            .high => "high",
            .xhigh => "xhigh",
            .max => "max",
        };
    }
};

pub const Isolation = enum {
    worktree,

    pub fn parse(s: []const u8) ?Isolation {
        if (std.mem.eql(u8, s, "worktree")) return .worktree;
        return null;
    }

    pub fn wireName(self: Isolation) []const u8 {
        return switch (self) {
            .worktree => "worktree",
        };
    }
};

pub const PhaseSeed = struct {
    title: []const u8,
    detail: ?[]const u8 = null,
    model: ?[]const u8 = null,
};

pub const WorkflowMeta = struct {
    name: []const u8,
    description: []const u8,
    title: ?[]const u8 = null,
    when_to_use: ?[]const u8 = null,
    phases: []const PhaseSeed = &.{},
    input_schema: ?json.Value = null,
};

pub const ParsedWorkflowScript = struct {
    meta: WorkflowMeta,
    script_body: []const u8,
};

pub const ChildRequest = struct {
    name: ?[]const u8 = null,
    script_path: ?[]const u8 = null,
    args: Engine.JsonValue = .undefined,
};

pub const ResolvedScript = struct {
    meta: WorkflowMeta,
    script_body: []const u8,
    script_path: ?[]const u8 = null,
};

pub const AgentRequest = struct {
    prompt: []const u8,
    agent_type: ?[]const u8 = null,
    type: ?[]const u8 = null,
    subagent_type: ?[]const u8 = null,
    description: ?[]const u8 = null,
    label: ?[]const u8 = null,
    phase: ?[]const u8 = null,
    name: ?[]const u8 = null,
    team_name: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    isolation: ?Isolation = null,
    model: ?[]const u8 = null,
    effort: ?AgentEffort = null,
    schema: ?json.Value = null,
    retries: ?u32 = null,
    /// When `stall_ms_explicit` is false, defaults to `default_agent_stall_ms`.
    /// When true and `stall_ms` is null (e.g. `stallMs: 0`), stall timeout is disabled.
    stall_ms: ?u64 = null,
    stall_ms_explicit: bool = false,
    skip: bool = false,
    skip_reason: ?[]const u8 = null,
    disallowed_tools: []const []const u8 = &.{},
    bash_command_clamp: []const []const u8 = &.{},

    pub fn effectiveAgentType(self: *const AgentRequest) ?[]const u8 {
        return self.agent_type orelse self.type orelse self.subagent_type;
    }
};

pub const AgentInvocation = struct {
    request: AgentRequest,
    index: usize,
    label: []const u8,
    attempt: u32,
    phase_index: ?usize = null,
    phase_title: ?[]const u8 = null,
};

pub const AgentResultState = enum {
    done,
    @"error",
    backgrounded,
};

pub const AgentResult = struct {
    content: []const u8 = "",
    state: AgentResultState = .done,
    api_error: ?[]const u8 = null,
    agent_id: ?[]const u8 = null,
    agent_type: ?[]const u8 = null,
    output_path: ?[]const u8 = null,
    transcript_path: ?[]const u8 = null,
    structured: ?json.Value = null,
    cached: bool = false,
    attempts: ?u32 = null,
    skipped: bool = false,
    error_message: ?[]const u8 = null,
    tokens: ?u64 = null,
    tool_calls: ?u64 = null,
};

pub const AgentOutcome = union(enum) {
    result: AgentResult,
    /// Corresponds to `invokeAgent` returning `null` (live user skip).
    skipped,
    /// Corresponds to `invokeAgent` throwing `WorkflowAgentUserRetryError`.
    user_retry,
    /// Corresponds to `invokeAgent` throwing a regular error.
    err: []const u8,
};

pub const AgentLiveProgress = struct {
    last_tool_name: ?[]const u8 = null,
    last_tool_summary: ?[]const u8 = null,
    recent_tool_activities: []const []const u8 = &.{},
    tool_calls: ?u64 = null,
    last_progress_at: ?i64 = null,
};

/// Minimal query-event projection used by the stall detector:
/// - `activity` refreshes the stall timer (throttled).
/// - `assistant_tool_uses` adds `tool_use` IDs from an `assistant_block` event and pauses the stall timer.
/// - `user_tool_results` removes `tool_use_id`s from a `user` message and resumes the timer when all finish.
pub const QueryEvent = union(enum) {
    activity,
    assistant_tool_uses: []const []const u8,
    user_tool_results: []const []const u8,
};

pub const JournalKeyInput = struct {
    prompt: []const u8,
    schema: ?json.Value = null,
    model: ?[]const u8 = null,
    effort: ?AgentEffort = null,
    isolation: ?Isolation = null,
    agent_type: ?[]const u8 = null,
    disallowed_tools: []const []const u8 = &.{},
    bash_command_clamp: []const []const u8 = &.{},
};

pub const JournalEventKind = enum {
    attempt_started,
    retry,
    skipped,
    @"error",
};

pub const JournalEventReason = enum {
    stalled,
    user_retry,
    user_skip,
    @"error",
};

pub const JournalEvent = struct {
    kind: JournalEventKind,
    attempt: ?u32 = null,
    max_attempts: ?u32 = null,
    reason: ?JournalEventReason = null,
    error_message: ?[]const u8 = null,
};

pub const JournalCacheHit = struct {
    key: []const u8,
    result: ?AgentResult = null,
};

pub const Journal = struct {
    ctx: ?*anyopaque = null,
    next_cached_result: *const fn (ctx: ?*anyopaque, arena: Allocator, input: JournalKeyInput) Allocator.Error!JournalCacheHit,
    append_started: *const fn (ctx: ?*anyopaque, key: []const u8, agent_id: ?[]const u8) void,
    append_result: *const fn (ctx: ?*anyopaque, key: []const u8, result: AgentResult, agent_id: ?[]const u8) void,
    append_event: ?*const fn (ctx: ?*anyopaque, key: []const u8, event: JournalEvent, agent_id: ?[]const u8) void = null,
};

pub const PhaseKind = enum { root, child };

pub const PhaseProgress = struct {
    index: usize,
    title: []const u8,
    detail: ?[]const u8 = null,
    model: ?[]const u8 = null,
    kind: PhaseKind = .root,
};

pub const AgentProgressState = enum {
    start,
    progress,
    retry,
    done,
    @"error",
    skipped,
};

pub const AgentProgress = struct {
    index: usize,
    label: []const u8,
    phase_index: ?usize = null,
    phase_title: ?[]const u8 = null,
    agent_id: ?[]const u8 = null,
    agent_type: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?AgentEffort = null,
    isolation: ?Isolation = null,
    state: AgentProgressState,
    cached: bool = false,
    skipped: bool = false,
    attempt: ?u32 = null,
    max_attempts: ?u32 = null,
    prompt: ?[]const u8 = null,
    journal_key: ?[]const u8 = null,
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

pub const LogProgress = struct {
    message: []const u8,
    timestamp: i64,
};

pub const ProgressItem = union(enum) {
    workflow_phase: PhaseProgress,
    workflow_agent: AgentProgress,
    workflow_log: LogProgress,
};

pub const ProgressCallback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, item: ProgressItem) void,
};

pub const Budget = struct {
    total: f64,
    ctx: ?*anyopaque = null,
    spent: ?*const fn (ctx: ?*anyopaque) f64 = null,
};

/// Validates a JSON Schema definition itself (for `meta.inputSchema`). Returns
/// an error message string if invalid, or null if valid.
pub const ValidateSchemaDef = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, arena: Allocator, schema: json.Value) Allocator.Error!?[]const u8,
};

/// Validates a structured output value against a JSON Schema (for `agent({ schema })`).
/// Returns an error message string if invalid, or null if valid.
pub const ValidateValue = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, arena: Allocator, schema: json.Value, value: ?json.Value) Allocator.Error!?[]const u8,
};

pub const ErrorOrigin = enum {
    workflow_runtime,
    workflow_agent,
    workflow_storage,
    unknown,
};

pub const ErrorTelemetry = struct {
    error_class: []const u8,
    error_code: []const u8,
    error_origin: ErrorOrigin,
};

pub const RuntimeResult = struct {
    result: Engine.JsonValue = .{ .value = .null },
    logs: []const []const u8 = &.{},
    failures: []const []const u8 = &.{},
    phase_count: usize = 0,
    agent_count: usize = 0,
    total_tokens: u64 = 0,
    total_tool_calls: u64 = 0,
    duration_ms: i64 = 0,
    error_message: ?[]const u8 = null,
    error_telemetry: ?ErrorTelemetry = null,
};

/// Opaque attempt handle passed to `InvokeAgentFn`. All methods must be called
/// on the main thread (typically via `Runtime.complete` / `Runtime.after`).
/// Calling any method after the attempt stalled or the workflow aborted is a safe no-op
/// while the `WorkflowRun` is alive.
pub const AgentHandle = struct {
    ctx: *anyopaque,
    attempt_id: u64,
    cancel: *const Cancel,
    progress_fn: *const fn (ctx: *anyopaque, attempt_id: u64, progress: AgentLiveProgress) void,
    query_event_fn: *const fn (ctx: *anyopaque, attempt_id: u64, event: QueryEvent) void,
    complete_fn: *const fn (ctx: *anyopaque, attempt_id: u64, outcome: AgentOutcome) void,

    pub fn onProgress(self: AgentHandle, progress: AgentLiveProgress) void {
        self.progress_fn(self.ctx, self.attempt_id, progress);
    }

    pub fn onQueryEvent(self: AgentHandle, event: QueryEvent) void {
        self.query_event_fn(self.ctx, self.attempt_id, event);
    }

    pub fn complete(self: AgentHandle, outcome: AgentOutcome) void {
        self.complete_fn(self.ctx, self.attempt_id, outcome);
    }
};

pub const InvokeAgent = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, invocation: AgentInvocation, handle: AgentHandle) void,
};

pub const ResolveOutcome = union(enum) {
    ok: ResolvedScript,
    err: []const u8,
};

pub const ResolveHandle = struct {
    ctx: *anyopaque,
    resolve_id: u64,
    complete_fn: *const fn (ctx: *anyopaque, resolve_id: u64, outcome: ResolveOutcome) void,

    pub fn complete(self: ResolveHandle, outcome: ResolveOutcome) void {
        self.complete_fn(self.ctx, self.resolve_id, outcome);
    }
};

pub const ResolveWorkflow = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, request: ChildRequest, handle: ResolveHandle) void,
};

/// Normalizes `disallowedTools` and `bashCommandClamp` matching QC's
/// `normalizeAgentToolConstraints` in `tools/agent-tool-constraints.ts`.
pub const NormalizedConstraints = struct {
    disallowed_tools: []const []const u8 = &.{},
    bash_command_clamp: []const []const u8 = &.{},
};

pub const ConstraintResult = union(enum) {
    ok: NormalizedConstraints,
    type_error: []const u8,
};

pub fn normalizeAgentToolConstraints(
    arena: Allocator,
    disallowed_raw: ?json.Value,
    clamp_raw: ?json.Value,
) Allocator.Error!ConstraintResult {
    const disallowed = switch (try normalizeStringList(arena, disallowed_raw, "disallowedTools")) {
        .ok => |list| list,
        .err => |msg| return .{ .type_error = msg },
    };
    const clamp = switch (try normalizeStringList(arena, clamp_raw, "bashCommandClamp")) {
        .ok => |list| list,
        .err => |msg| return .{ .type_error = msg },
    };
    for (clamp) |entry| {
        if (!isValidBashClamp(entry)) {
            const msg = try std.fmt.allocPrint(
                arena,
                "agent() opts.bashCommandClamp entry '{s}' must be a Bash(<command or prefix>) rule with non-empty, unpadded content. Spawn refused.",
                .{entry},
            );
            return .{ .type_error = msg };
        }
    }
    return .{ .ok = .{
        .disallowed_tools = disallowed,
        .bash_command_clamp = clamp,
    } };
}

fn isValidBashClamp(entry: []const u8) bool {
    if (!std.mem.startsWith(u8, entry, "Bash(") or !std.mem.endsWith(u8, entry, ")")) return false;
    const inner = entry["Bash(".len .. entry.len - 1];
    if (inner.len == 0) return false;
    const trimmed = std.mem.trim(u8, inner, " \t\r\n");
    return trimmed.len > 0 and trimmed.len == inner.len;
}

const ListResult = union(enum) {
    ok: []const []const u8,
    err: []const u8,
};

fn normalizeStringList(arena: Allocator, raw: ?json.Value, field_name: []const u8) Allocator.Error!ListResult {
    const val = raw orelse return .{ .ok = &.{} };
    if (val != .array) {
        return .{ .err = try std.fmt.allocPrint(
            arena,
            "agent() opts.{s} must be an array of non-empty strings without surrounding whitespace. Spawn refused.",
            .{field_name},
        ) };
    }
    var list: std.ArrayList([]const u8) = .empty;
    for (val.array.items) |item| {
        if (item != .string or item.string.len == 0) {
            return .{ .err = try std.fmt.allocPrint(
                arena,
                "agent() opts.{s} must be an array of non-empty strings without surrounding whitespace. Spawn refused.",
                .{field_name},
            ) };
        }
        const trimmed = std.mem.trim(u8, item.string, " \t\r\n");
        if (trimmed.len != item.string.len) {
            return .{ .err = try std.fmt.allocPrint(
                arena,
                "agent() opts.{s} must be an array of non-empty strings without surrounding whitespace. Spawn refused.",
                .{field_name},
            ) };
        }
        const dup = for (list.items) |existing| {
            if (std.mem.eql(u8, existing, item.string)) break true;
        } else false;
        if (!dup) try list.append(arena, try arena.dupe(u8, item.string));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return .{ .ok = list.items };
}
