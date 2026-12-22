//! Interface types shared across directories. Imports only `base`, `config`,
//! `model/types.zig` and the runtime primitives, never an implementation.

const std = @import("std");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const types = @import("../model/types.zig");
const registry = @import("registry.zig");
const Allocator = std.mem.Allocator;

pub const Runtime = @import("Runtime.zig");
pub const Cancel = @import("Cancel.zig");
pub const Uuid = ids.Uuid;
pub const Message = types.Message;
pub const Block = types.Block;
pub const ModelError = types.ModelError;
pub const UsageByModel = types.UsageByModel;

// ---- scope ------------------------------------------------------------------

pub const PermissionMode = enum {
    default,
    plan,
    auto,
    accept_edits,
    bypass_permissions,
    dont_ask,

    /// The name used in output frames.
    pub fn wireName(m: PermissionMode) []const u8 {
        return switch (m) {
            .default => "default",
            .plan => "plan",
            .auto => "auto",
            .accept_edits => "acceptEdits",
            .bypass_permissions => "bypassPermissions",
            .dont_ask => "dontAsk",
        };
    }
};

/// Set once at creation. Never use the process cwd for a decision.
pub const Workspace = struct {
    /// Relative paths and protected-path checks start here.
    root: []const u8,
    /// The original project; settings rules map from here.
    project_root: []const u8,
    write_roots: []const []const u8,
    read_roots: []const []const u8,
    /// Writes are denied in every mode.
    sealed: []const []const u8 = &.{},
    /// Set in a worktree: Bash drops GIT_DIR, GIT_WORK_TREE and similar.
    clean_git_env: bool = false,
};

/// Everything that belongs to one running agent. Reference counts change on
/// the main thread only; asynchronous work holds a reference.
pub const Scope = struct {
    rt: *Runtime,
    refs: u32 = 1,
    arena: std.heap.ArenaAllocator,
    session_id: []const u8,
    /// null for the main agent.
    agent_id: ?[]const u8 = null,
    agent_type: ?[]const u8 = null,
    parent: ?*Scope = null,
    /// Copied to every emitted frame.
    parent_tool_use_id: ?[]const u8 = null,
    background: bool = false,
    cancel: Cancel,
    depth: u8 = 0,

    /// "provider/model"
    model_key: []const u8,
    /// 0 = unlimited
    max_turns: u32,

    /// Shell working directory; may change.
    cwd: []const u8,
    workspace: Workspace,
    /// null follows the parent.
    declared_permission_mode: ?PermissionMode,
    tools: *const ToolView,
    /// A Turn is running in this scope.
    busy: bool = false,

    pub fn retain(s: *Scope) void {
        s.refs += 1;
    }

    /// Frees the scope with its last reference, and releases its parent.
    pub fn release(s: *Scope) void {
        s.refs -= 1;
        if (s.refs > 0) return;
        const parent = s.parent;
        const gpa = s.rt.gpa;
        s.arena.deinit();
        gpa.destroy(s);
        if (parent) |p| p.release();
    }
};

// ---- tools ------------------------------------------------------------------

pub const Traits = struct { read_only: bool, concurrency_safe: bool };

pub const PermissionTarget = struct {
    /// Canonical name used by rules.
    tool: []const u8,
    kind: union(enum) {
        /// Tool-level rules only.
        none,
        read_path: []const u8,
        write_path: []const u8,
        shell: struct { command: []const u8, cwd: []const u8 },
        content: []const u8,
    },
    /// Applies when no rule matches and `kind` has no policy of its own.
    default: enum { allow, ask } = .ask,
};

/// `permission_target` is required so that a new tool cannot forget it.
pub const Tool = struct {
    ptr: *anyopaque,
    spec: types.ToolSpec,
    vtable: *const VTable,
    /// Callable, but not declared to the model.
    deferred: bool = false,
    /// Belongs to one agent's MCP server; the main view skips it.
    private: bool = false,

    pub const VTable = struct {
        traits: *const fn (*anyopaque, *const ToolCall) Traits,
        /// Returns the problem with the input, or null.
        validate: *const fn (*anyopaque, *ToolCall) ?[]const u8,
        /// Read-only checks that fail a call before the user is asked.
        preflight: ?*const fn (*anyopaque, *ToolCall, ToolCont) void = null,
        permission_target: *const fn (*anyopaque, *const ToolCall) PermissionTarget,
        run: *const fn (*anyopaque, *ToolCall, ToolCont) void,
    };
};

pub const Registry = registry.Registry(Tool);
pub const ToolView = registry.ToolView;
pub const ViewFilter = registry.ViewFilter;

pub const ToolCall = struct {
    scope: *Scope,
    id: []const u8,
    name: []const u8,
    /// Hooks and permission replies may replace it.
    input: json.Value,
    input_modified_by_hook: bool = false,
    /// The assistant message that made the call.
    message_uuid: Uuid,
    arena: Allocator,
    /// Stops only this call.
    cancel: *const Cancel,
};

/// Temporary permissions and model choice of a skill; lives on the Turn.
pub const QueryOverlay = struct {
    allowed_tools: []const []const u8 = &.{},
    model_key: ?[]const u8 = null,
    effort: ?[]const u8 = null,
};

pub const ToolResult = struct {
    /// A string or an array of content blocks.
    content: json.Value,
    is_error: bool = false,
    hard_failure: bool = false,
    /// The frame field `tool_use_result`.
    structured: ?json.Value = null,
    followup: []const Message = &.{},
    query_overlay: ?QueryOverlay = null,
};

/// Main thread, exactly once. null means "continue" from `preflight`.
/// The result is valid only during the call.
pub const ToolCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, ?*const ToolResult) void,
};

/// The calls of one assistant message, all from the same scope and view.
pub const Batch = struct {
    calls: []*ToolCall,
    /// Filled in by the runner, in call order.
    results: []?ToolResult,
    /// The view the request was made with.
    view: *const ToolView,
    arena: Allocator,
};
pub const BatchDone = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, *Batch) void,
};

// ---- model ------------------------------------------------------------------

pub const Selection = types.Selection;

pub const SelectContext = struct {
    purpose: types.Purpose,
    session_id: []const u8,
    /// null for the main agent
    agent_id: ?[]const u8,
    /// Model requests already made in this Turn.
    turn_index: u32,
    /// Explicit override
    requested_key: ?[]const u8 = null,
    main_key: []const u8,
    parent: ?Selection = null,
};

pub const SelectError = error{ ModelNotFound, NoModelConfigured, PolicyFailed, Canceled, OutOfMemory };

pub const SelectFailure = struct {
    err: SelectError,
    /// Shown to the user; must not contain secrets.
    detail: []const u8 = "",
    /// Copied to `result.error_code`.
    code: ?[]const u8 = null,
};
pub const SelectResult = union(enum) { ok: Selection, fail: SelectFailure };

/// Runs on the main thread exactly once, never from inside `select` itself.
/// Strings in the result are valid only during the call.
pub const SelectCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, SelectResult) void,
};

/// Lets the host choose the model. Installed by phase 3.
pub const ModelPolicy = struct {
    ptr: *anyopaque,
    apply: *const fn (*anyopaque, *Runtime, SelectContext, base: ?Selection, *const Cancel, SelectCont) void,
};

/// Receives the events of one request on the main thread. The last one is
/// `message_complete` or `failed`.
pub const EventSink = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, types.Event) void,
};

pub const Provider = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The selection is allocated in `arena`.
        select: *const fn (*anyopaque, *Runtime, arena: Allocator, SelectContext, *const Cancel, SelectCont) error{OutOfMemory}!void,
        /// Events are allocated in `arena`, which must be thread-safe and
        /// outlive the request. `req` must stay valid until the last event.
        inference: *const fn (*anyopaque, *Runtime, arena: Allocator, Selection, *const types.Request, EventSink) error{OutOfMemory}!void,
    };
};

// ---- hooks ------------------------------------------------------------------

pub const HookEvent = enum {
    SessionStart,
    SessionEnd,
    UserPromptSubmit,
    PreToolUse,
    PermissionRequest,
    PermissionDenied,
    PostToolUse,
    PostToolUseFailure,
    Stop,
    StopFailure,
    PreCompact,
    PostCompact,
    Notification,
    SubagentStart,
    SubagentStop,
};

pub const HookOutcome = struct {
    ran: bool = false,
    decision: enum { none, allow, ask, deny } = .none,
    reason: []const u8 = "",
    hook_name: []const u8 = "",
    hook_command: []const u8 = "",
    stop: bool = false,
    stop_reason: []const u8 = "",
    updated_input: ?json.Value = null,
    updated_output: ?json.Value = null,
    updated_mcp_output: ?json.Value = null,
    /// Ready to append as system reminders, in order.
    reminders: []const []const u8 = &.{},
};

/// The outcome is valid only during the call.
pub const HookCont = struct {
    ctx: ?*anyopaque,
    func: *const fn (?*anyopaque, *Runtime, *const HookOutcome) void,
};

// ---- session ----------------------------------------------------------------

pub const Entry = struct {
    uuid: Uuid,
    parent: ?Uuid,
    timestamp_ms: i64,
    message: Message,
    meta: Meta = .{},

    pub const Meta = struct {
        synthetic: bool = false,
        request_id: ?[]const u8 = null,
        usage: ?types.Usage = null,
        model: ?[]const u8 = null,
        stop_reason: ?types.StopReason = null,
    };
};

pub const SessionLog = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const Error = error{OutOfMemory};
    pub const VTable = struct {
        /// Ordered and buffered. Copies the entry.
        append: *const fn (*anyopaque, Entry) Error!void,
        /// Reports when all earlier appends are durable. Never synchronously.
        barrier: *const fn (*anyopaque, Runtime.Cont) void,
        /// The conversation that ends at `leaf`, or at the latest entry.
        messages: *const fn (*anyopaque, Allocator, leaf: ?Uuid) Error![]const Message,
        /// The latest entry; the parent of the next one.
        tip: *const fn (*anyopaque) ?Uuid,
    };
};

pub const ContextProvider = struct {
    ptr: *anyopaque,
    slot: enum { agents, skills, permission_mode },
    render: *const fn (*anyopaque, Allocator, *const Scope) Allocator.Error!?[]const u8,
};

pub const PendingInput = struct { message: Message, synthetic: bool = false, source_uuid: ?Uuid = null };

/// Main thread, synchronous. Returned messages are copied into the session.
pub const DrainInput = struct {
    ptr: *anyopaque,
    func: *const fn (*anyopaque, *Scope, Allocator) Allocator.Error![]const PendingInput,
};

pub const BeforeRequestOutcome = union(enum) {
    /// The request may have been edited in place.
    proceed,
    /// The session history changed; rebuild the request.
    restart,
    fail: ModelError,
};
/// Main thread, exactly once.
pub const BeforeRequestCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, BeforeRequestOutcome) void,
};
/// Runs before every model request; may finish later through the continuation.
pub const BeforeRequest = struct {
    ptr: *anyopaque,
    func: *const fn (*anyopaque, *Scope, *types.Request, BeforeRequestCont) void,
};
/// Runs when the prompt does not fit the model.
pub const OnOverflow = struct {
    ptr: *anyopaque,
    func: *const fn (*anyopaque, *Scope, ModelError, BeforeRequestCont) void,
};

// ---- output -----------------------------------------------------------------

pub const InitInfo = struct {
    cwd: []const u8,
    model_display: []const u8,
    permission_mode: PermissionMode,
    tools: []const []const u8 = &.{},
    mcp_servers: []const McpServer = &.{},
    slash_commands: []const []const u8 = &.{},
    agents: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},
    /// Empty in plain headless mode.
    capabilities: []const []const u8 = &.{},

    pub const McpServer = struct { name: []const u8, status: []const u8 };
};

pub const RetryInfo = struct {
    attempt: u32,
    max_retries: u32,
    delay_ms: u64,
    status: ?u16,
    rate_limited: bool,
};

pub const Outcome = enum { end_turn, max_turns, aborted, refusal, err };

pub const TurnResult = struct {
    outcome: Outcome,
    text: []const u8 = "",
    stop_reason: ?types.StopReason = null,
    num_turns: u32 = 0,
    max_turns: u32 = 0,
    duration_ms: u64 = 0,
    api_ms: u64 = 0,
    usage: UsageByModel = .{},
    /// Of the last request that answered; "" when none did.
    last_request_id: []const u8 = "",
    context_usage_ratio: ?f64 = null,
    /// What was running when the user canceled; null after partial output.
    aborted_while: ?enum { streaming, tools } = null,
    err: ?ModelError = null,
    /// A result for input that never reached a Turn.
    not_started: bool = false,
    /// `error_code` when it is a number.
    numeric_code: ?u32 = null,
};
/// Main thread, exactly once. The result is valid only during the call.
pub const TurnDone = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, *const TurnResult) void,
};

pub const Frame = union(enum) {
    init: InitInfo,
    assistant: Assistant,
    /// An assistant message made up by the client.
    synthetic: []const u8,
    user: User,
    user_replay: struct { content: json.Value, uuid: Uuid, timestamp: ?[]const u8 = null },
    stream_event: struct { event: types.Event, request_id: []const u8 },
    api_retry: RetryInfo,
    /// Emitted by the session layer only.
    result: *const TurnResult,
    /// For later phases; must already carry uuid and session_id.
    raw: json.Value,

    pub const Assistant = struct {
        message: *const types.Response,
        block_index: u32,
        uuid: Uuid,
        /// The last block carries the stop reason and usage.
        final: bool,
        /// Sent while streaming, with --include-partial-messages.
        partial: bool = false,
        aborted: bool = false,
    };
    pub const User = struct {
        block: Block,
        uuid: Uuid,
        timestamp_ms: i64,
        synthetic: bool = false,
        structured: ?json.Value = null,
    };
};

pub const Output = struct {
    ptr: *anyopaque,
    emit: *const fn (*anyopaque, *const Scope, Frame) void,
};
pub const ToolRunner = struct {
    ptr: *anyopaque,
    runBatch: *const fn (*anyopaque, *Runtime, *Batch, BatchDone) void,
};
pub const Hooks = struct {
    ptr: *anyopaque,
    fire: *const fn (*anyopaque, *Scope, HookEvent, input: json.Value, HookCont) void,
};

/// A Turn sees every implementation through this struct. Built by `main`.
pub const Services = struct {
    provider: Provider,
    registry: *Registry,
    tools: ToolRunner,
    hooks: Hooks,
    output: Output,
    context: []const ContextProvider = &.{},
};
