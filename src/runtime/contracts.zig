//! Interface types shared across directories. Imports only `base`, `config`,
//! `model/types.zig` and the runtime primitives, never an implementation.

const std = @import("std");
const builtin = @import("builtin");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const nfc = @import("../base/unicode_nfc.zig");
const types = @import("../model/types.zig");
const recovery = @import("recovery.zig");
const registry = @import("registry.zig");
const Allocator = std.mem.Allocator;

pub const Runtime = @import("Runtime.zig");
pub const Cancel = @import("Cancel.zig");
pub const RequestRecovery = recovery.State;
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
    /// A level or a number of thinking tokens; null inherits.
    effort: ?[]const u8 = null,
    temperature: ?f64 = null,
    /// 0 = unlimited
    max_turns: u32,
    /// What the running Turn uses. Valid from the selection to the end of the
    /// tool batch; null in between.
    selection: ?*const Selection = null,
    /// What the parent used when it started this agent; in `arena`.
    inherited: ?Selection = null,
    /// Of all Turns in this scope.
    usage: UsageByModel = .{},
    tool_uses: u32 = 0,

    /// Shell working directory; may change.
    cwd: []const u8,
    workspace: Workspace,
    /// null follows the parent.
    declared_permission_mode: ?PermissionMode,
    tools: *const ToolView,
    /// What this agent has read; never shared with another scope.
    read_state: FileState,
    compaction: CompactionState = .{},
    /// Persisted and in-memory request-level recovery watermarks (I1, N3).
    recovery: RequestRecovery = .{},
    /// A Turn is running in this scope.
    busy: bool = false,
    /// What the user said when a refusal stopped this agent; in `arena`.
    refusal: ?[]const u8 = null,
    /// In a worktree: files that Write and Edit were asked to write. Git does
    /// not show those that it ignores. In `arena`.
    written: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Some are missing in `written`.
    writes_lost: bool = false,
    /// Runs before a file is written that is new in `written`.
    on_write: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque) void } = null,
    /// Runs before a file is written with the target path (used by main-session worktrees).
    on_write_path: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void } = null,
    /// Definitions of agents whose own MCP servers this one can use, from the
    /// outermost on; known to `agent/subagent.zig`. In `arena`.
    lineage: []const *const anyopaque = &.{},
    /// Per-scope tools (such as a workflow agent's `StructuredOutput`) not registered globally.
    extra_tools: []const Tool = &.{},
    /// Execution-local tool restrictions enforced at the permission boundary.
    tool_constraints: ToolConstraints = .{},
    /// Suppresses `Bash` backgrounding and timeout auto-backgrounding (workflow agents).
    disable_shell_auto_background: bool = false,
    /// True for a `type: "agent"` hook verification subagent (and any descendant).
    /// Pins permissions to `dont_ask` and suppresses nested hooks to prevent recursion.
    is_hook_agent: bool = false,

    pub fn retain(s: *Scope) void {
        s.refs += 1;
    }

    pub fn resetWrites(s: *Scope) void {
        s.written.clearRetainingCapacity();
        s.writes_lost = false;
    }

    /// Before the file is written, because that can fail halfway.
    pub fn noteWrite(s: *Scope, path: []const u8) void {
        if (!s.workspace.clean_git_env) return;
        // An agent or skill without a worktree of its own shares that of its
        // parent, which must know as well what would be lost there.
        var next: ?*Scope = s;
        while (next) |x| : (next = x.parent) {
            if (!x.workspace.clean_git_env or !std.mem.eql(u8, x.workspace.root, s.workspace.root)) return;
            x.addWrite(path);
        }
    }

    fn addWrite(s: *Scope, path: []const u8) void {
        if (s.written.contains(path)) return;
        if (s.on_write) |f| f.func(f.ptr);
        if (s.on_write_path) |f| f.func(f.ptr, path);
        const a = s.arena.allocator();
        const own = a.dupe(u8, path) catch {
            s.writes_lost = true;
            return;
        };
        s.written.put(a, own, {}) catch {
            s.writes_lost = true;
        };
    }

    /// The key of the model that this conversation uses, also for an agent
    /// that has the one of its parent. "" when none is known.
    pub fn modelKey(s: *const Scope) []const u8 {
        if (s.model_key.len > 0) return s.model_key;
        if (s.inherited) |x| return x.model.key;
        return if (s.parent) |p| p.modelKey() else "";
    }

    /// Whether `s` is `other` or one of its foreground descendants. Background
    /// agents belong to nobody.
    pub fn within(s: *const Scope, other: *const Scope) bool {
        var next: ?*const Scope = s;
        while (next) |x| : (next = x.parent) {
            if (x == other) return true;
            if (x.background) return false;
        }
        return false;
    }

    /// Frees the scope with its last reference, and releases its parent.
    pub fn release(s: *Scope) void {
        s.refs -= 1;
        if (s.refs > 0) return;
        const parent = s.parent;
        const gpa = s.rt.gpa;
        s.read_state.deinit();
        s.arena.deinit();
        gpa.destroy(s);
        if (parent) |p| p.release();
    }
};

/// What an agent knows about files: a content hash, the modification time and
/// the range it saw. Main thread only.
pub const FileState = struct {
    gpa: Allocator,
    map: std.StringHashMapUnmanaged(Slot) = .empty,
    clock: u64 = 0,

    pub const max_entries = 5000;
    const Slot = struct { state: State, used: u64 };

    pub const State = struct {
        /// SHA-256 of the text without BOM and with LF line ends.
        hash: [32]u8,
        mtime_ms: i64,
        /// 1-based; null when the file was written, not read.
        offset: ?u32 = null,
        /// As given to Read; null when omitted.
        limit: ?u32 = null,
        /// The agent saw the whole file.
        full: bool,
        /// Changed by a hook or the user, or its output was truncated.
        not_in_context: bool = false,
        /// Restored from a transcript message timestamp where raw bytes/hash were not recorded.
        from_transcript: bool = false,
    };

    pub fn init(gpa: Allocator) FileState {
        return .{ .gpa = gpa };
    }

    pub fn deinit(f: *FileState) void {
        f.clear();
        f.map.deinit(f.gpa);
    }

    pub fn clear(f: *FileState) void {
        var it = f.map.keyIterator();
        while (it.next()) |k| f.gpa.free(k.*);
        f.map.clearRetainingCapacity();
    }

    const fold_unicode = builtin.os.tag.isDarwin();

    fn lookupKey(f: *const FileState, path: []const u8, buf: *[1024]u8) struct { key: []const u8, owned: bool } {
        if (!fold_unicode or nfc.isAscii(path)) return .{ .key = path, .owned = false };
        if (nfc.normalizeBuf(path, buf)) |k| return .{ .key = k, .owned = false };
        const norm = nfc.normalize(f.gpa, path) catch return .{ .key = path, .owned = false };
        return .{ .key = norm, .owned = norm.ptr != path.ptr };
    }

    pub fn get(f: *FileState, path: []const u8) ?State {
        var buf: [1024]u8 = undefined;
        const k = f.lookupKey(path, &buf);
        defer if (k.owned) f.gpa.free(k.key);
        const slot = f.map.getPtr(k.key) orelse return null;
        f.clock += 1;
        slot.used = f.clock;
        return slot.state;
    }

    pub fn put(f: *FileState, path: []const u8, state: State) error{OutOfMemory}!void {
        f.clock += 1;
        const norm = if (fold_unicode) try nfc.normalize(f.gpa, path) else path;
        const norm_owned = norm.ptr != path.ptr;
        if (f.map.getPtr(norm)) |slot| {
            if (norm_owned) f.gpa.free(norm);
            slot.* = .{ .state = state, .used = f.clock };
            return;
        }
        errdefer if (norm_owned) f.gpa.free(norm);
        if (f.map.count() >= max_entries) f.evict();
        const key = if (norm_owned) norm else try f.gpa.dupe(u8, norm);
        errdefer if (!norm_owned) f.gpa.free(key);
        try f.map.put(f.gpa, key, .{ .state = state, .used = f.clock });
    }

    pub fn remove(f: *FileState, path: []const u8) void {
        var buf: [1024]u8 = undefined;
        const k = f.lookupKey(path, &buf);
        defer if (k.owned) f.gpa.free(k.key);
        const e = f.map.fetchRemove(k.key) orelse return;
        f.gpa.free(e.key);
    }

    /// The files used last, latest first.
    pub fn recent(f: *const FileState, out: [][]const u8) [][]const u8 {
        var n: usize = 0;
        var before: u64 = std.math.maxInt(u64);
        while (n < out.len) : (n += 1) {
            var best: u64 = 0;
            var it = f.map.iterator();
            while (it.next()) |e| if (e.value_ptr.used < before and e.value_ptr.used > best) {
                best = e.value_ptr.used;
                out[n] = e.key_ptr.*;
            };
            if (best == 0) break;
            before = best;
        }
        return out[0..n];
    }

    fn evict(f: *FileState) void {
        var oldest: ?[]const u8 = null;
        var used: u64 = std.math.maxInt(u64);
        var it = f.map.iterator();
        while (it.next()) |e| if (e.value_ptr.used < used) {
            used = e.value_ptr.used;
            oldest = e.key_ptr.*;
        };
        if (oldest) |k| f.remove(k);
    }
};

/// Owned by `agent/compact.zig`; the Turn only records token counts.
pub const CompactionState = struct {
    /// Reset by every user submission.
    failures: u32 = 0,
    reactive_used: bool = false,
    truncations: u8 = 0,
    /// Oldest rounds left out of requests, because even a summary failed.
    dropped_rounds: u32 = 0,
    rapid_refills: u8 = 0,
    turns_since: ?u32 = null,
    /// The next request is the first one after a compaction.
    fresh: bool = false,
    /// Input plus output of the last response; 0 when unknown.
    last_tokens: u64 = 0,
    /// Size of the request that is being made.
    request_tokens: u64 = 0,
    /// Estimate of the last request with its response.
    last_estimate: u64 = 0,
    fingerprint: u64 = 0,
};

// ---- tools ------------------------------------------------------------------

pub const ShellProfile = struct {
    pub const Alias = struct {
        name: []const u8,
        value: []const u8,
    };
    aliases: []const Alias = &.{},
    functions: []const []const u8 = &.{},
};

pub const Traits = struct {
    read_only: bool,
    concurrency_safe: bool,
    /// The tool limits by itself how many calls run at once.
    unlimited: bool = false,
    /// Calls that run together start in the order they were made, however long
    /// hooks and permission checks take for each.
    ordered: bool = false,
};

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
        web_fetch: []const u8,
    },
    /// Applies when no rule matches and `kind` has no policy of its own.
    default: enum { allow, ask } = .ask,
    /// Nobody can allow this call, for this reason.
    refusal: ?[]const u8 = null,
    /// True for MCP tools whose server annotation declares `readOnlyHint: true`.
    read_only: bool = false,
    /// True when no mode (including bypassPermissions) may auto-approve an `ask`.
    bypass_immune: bool = false,
    /// False when even a tool-level allow rule cannot auto-approve an `ask`.
    fillable: bool = true,
    /// Custom ask message for `kind == .none` with `default == .ask`.
    ask_message: ?[]const u8 = null,
    /// True when `kind == .none` offers no allow-rule suggestions.
    no_suggestions: bool = false,
};

/// Execution-local narrowing for a subagent scope (QC `AgentToolConstraints`).
pub const ToolConstraints = struct {
    disallowed_tools: []const []const u8 = &.{},
    bash_command_clamp: []const []const u8 = &.{},
};

pub const SchemaPathSegment = union(enum) {
    key: []const u8,
    index: usize,
};

pub const SchemaIssue = struct {
    keyword: enum { required, type, @"enum", additionalProperties, other },
    path: []const SchemaPathSegment = &.{},
    message: []const u8,
    missing_property: ?[]const u8 = null,
    expected_type: ?[]const u8 = null,
    allowed_values: ?json.Value = null,
};

pub const ValidationDetail = struct {
    message: []const u8,
    issue: ?SchemaIssue = null,
    required: []const []const u8 = &.{},
};

/// `permission_target` is required so that a new tool cannot forget it.
pub const Tool = struct {
    ptr: *anyopaque,
    spec: types.ToolSpec,
    /// Optional runtime schema used instead of `spec.input_schema` for validation.
    validation_schema: ?json.Value = null,
    vtable: *const VTable,
    /// Callable, but not declared to the model.
    deferred: bool = false,
    /// Belongs to one agent's MCP server; the main view skips it.
    private: bool = false,
    /// Heads permission questions; null derives one from the input.
    title: ?[]const u8 = null,
    /// Longer results go to a file. In UTF-16 units.
    max_result_chars: u32 = 50_000,
    /// Whether parameter validation errors use model-aligned formatting.
    align_model_validation_errors: bool = true,

    pub const VTable = struct {
        /// Optional live availability check (e.g. MCP tool still exposed by client).
        /// When false, the tool is treated as unknown.
        available: ?*const fn (*anyopaque) bool = null,
        /// Repairs the input before it is checked against the schema.
        normalize: ?*const fn (*anyopaque, *ToolCall) void = null,
        traits: *const fn (*anyopaque, *const ToolCall) Traits,
        /// Returns the problem with the input, or null.
        validate: *const fn (*anyopaque, *ToolCall) ?[]const u8,
        /// Optional replacement message when schema validation fails.
        steer: ?*const fn (*anyopaque, *const ToolCall) ?[]const u8 = null,
        /// Optional model-facing formatter for validation failures. Returning null
        /// falls back to `"Error: <display> tool parameter validation failed: ..."`.
        format_validation_error: ?*const fn (*anyopaque, *const ToolCall, ValidationDetail) Allocator.Error!?[]const u8 = null,
        /// Like `validate`, for a call that is well-formed and still cannot
        /// run. The model gets the text as it is, and no hook hears of it.
        refuse: ?*const fn (*anyopaque, *ToolCall) ?[]const u8 = null,
        /// Read-only checks that fail a call before the user is asked.
        preflight: ?*const fn (*anyopaque, *ToolCall, ToolCont) void = null,
        permission_target: *const fn (*anyopaque, *const ToolCall) PermissionTarget,
        run: *const fn (*anyopaque, *ToolCall, ToolCont) void,
        /// Optional per-view description override, called by `ToolView.specs`
        /// with a view containing only the non-deferred declared tools.
        describe: ?*const fn (*anyopaque, Allocator, *const ToolView) Allocator.Error![]const u8 = null,
        /// Of tools that reach an MCP server: what hooks learn about it, or
        /// null when this call concerns none.
        hook_context: ?*const fn (*anyopaque, *const ToolCall) Allocator.Error!?json.Value = null,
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
    input_modified_by_permission: bool = false,
    /// True once an external approval surface (`can_use_tool`) approved this call.
    approved_by_host: bool = false,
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

    pub fn clone(o: QueryOverlay, a: Allocator) Allocator.Error!QueryOverlay {
        const tools = try a.alloc([]const u8, o.allowed_tools.len);
        for (tools, o.allowed_tools) |*x, s| x.* = try a.dupe(u8, s);
        return .{
            .allowed_tools = tools,
            .model_key = if (o.model_key) |s| try a.dupe(u8, s) else null,
            .effort = if (o.effort) |s| try a.dupe(u8, s) else null,
        };
    }

    /// `next` on top of `o`: rights add up, the rest is replaced. Copies.
    pub fn with(o: QueryOverlay, next: QueryOverlay, a: Allocator) Allocator.Error!QueryOverlay {
        const both = try std.mem.concat(a, []const u8, &.{ o.allowed_tools, next.allowed_tools });
        return (QueryOverlay{ .allowed_tools = both, .model_key = next.model_key orelse o.model_key, .effort = next.effort orelse o.effort }).clone(a);
    }
};

pub const ToolResult = struct {
    /// A string or an array of content blocks.
    content: json.Value,
    is_error: bool = false,
    hard_failure: bool = false,
    /// Raw error message for PostToolUseFailure hooks when `content` is model-formatted.
    error_message: ?[]const u8 = null,
    /// The frame field `tool_use_result`.
    structured: ?json.Value = null,
    /// Messages behind the result. The first `followup_shown` also appear in
    /// the output.
    followup: []const Message = &.{},
    followup_shown: usize = 0,
    query_overlay: ?QueryOverlay = null,
    /// An entry of `result.permission_denials`.
    denial: ?json.Value = null,
    /// Optional `approval` metadata on tool_result `user` frame (`--include-hook-events`).
    approval: ?json.Value = null,
    /// Ends the Turn after this batch, with this error.
    stop: ?[]const u8 = null,
    /// A hook wants no more model requests: ends the Turn after this batch, but
    /// as a success.
    hook_stop: bool = false,
    /// A tool (such as `StructuredOutput`) ends the Turn after this batch as a success.
    ends_turn: bool = false,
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
    /// Temporary allow rules of the running Turn.
    overlay: ?*const QueryOverlay = null,
    arena: Allocator,
};
pub const BatchDone = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, *Batch) void,
};

// ---- permissions ------------------------------------------------------------

pub const RuleSource = enum {
    user,
    project,
    local,
    flag,
    cli,
    session,

    /// The name used in messages and permission updates.
    pub fn wireName(s: RuleSource) []const u8 {
        return switch (s) {
            .user => "userSettings",
            .project => "projectSettings",
            .local => "localSettings",
            .flag => "flagSettings",
            .cli => "cliArg",
            .session => "session",
        };
    }
};
pub const RuleBehavior = enum { allow, deny, ask };

pub const PermissionUpdate = union(enum) {
    add_rules: Rules,
    replace_rules: Rules,
    remove_rules: Rules,
    set_mode: struct { mode: PermissionMode, destination: RuleSource },
    add_directories: Directories,
    remove_directories: Directories,

    pub const Rules = struct { rules: []const []const u8, behavior: RuleBehavior, destination: RuleSource };
    pub const Directories = struct { directories: []const []const u8, destination: RuleSource };

    pub fn cloneAll(a: Allocator, list: []const PermissionUpdate) Allocator.Error![]const PermissionUpdate {
        const out = try a.alloc(PermissionUpdate, list.len);
        for (out, list) |*x, u| {
            x.* = u;
            switch (x.*) {
                .set_mode => {},
                inline .add_rules, .replace_rules, .remove_rules => |*r| r.rules = try cloneStrings(a, r.rules),
                inline .add_directories, .remove_directories => |*d| d.directories = try cloneStrings(a, d.directories),
            }
        }
        return out;
    }

    fn cloneStrings(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
        const out = try a.alloc([]const u8, list.len);
        for (out, list) |*x, s| x.* = try a.dupe(u8, s);
        return out;
    }
};

pub const Reason = struct {
    kind: enum { rule, mode, hook, safety_check, working_dir, other },
    message: []const u8,
    /// For logs; keeps the names QC uses.
    decision_point: []const u8 = "",

    /// `decision_reason_type` in frames.
    pub fn wireName(r: Reason) []const u8 {
        return switch (r.kind) {
            .rule => "rule",
            .mode => "mode",
            .hook => "hook",
            .safety_check => "safetyCheck",
            .working_dir => "workingDir",
            .other => "other",
        };
    }
};
pub const Ask = struct {
    reason: Reason,
    /// No rule mentioned this call, so a tool-level allow rule may answer.
    fillable: bool = false,
    /// Not even bypassPermissions answers this one.
    bypass_immune: bool = false,
    blocked_path: ?[]const u8 = null,
    suggestions: []const PermissionUpdate = &.{},
};
pub const Decision = union(enum) {
    /// `explicit`: a rule or a hook granted it.
    allow: struct { explicit: bool = false },
    deny: Reason,
    ask: Ask,
};
/// Main thread, exactly once. The decision is valid only during the call.
pub const DecisionCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, *const Decision) void,
};
/// A hook deny never reaches the engine.
pub const HookVerdict = enum { none, allow, ask };

pub const AskOutcome = union(enum) {
    allow: struct { updated_input: ?json.Value = null, updates: []const PermissionUpdate = &.{} },
    deny: struct { message: []const u8, interrupt: bool = false },
    /// The question was taken back; the call counts as canceled.
    withdrawn,
};
pub const AskCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, *const AskOutcome) void,
};
/// Someone who can answer. Without one, `ask` becomes `deny`.
pub const Asker = struct {
    ptr: *anyopaque,
    ask: *const fn (*anyopaque, *ToolCall, *const Decision, AskCont) void,
    /// Ids can repeat across agents, so the scope is part of the key.
    withdraw: *const fn (*anyopaque, *Scope, tool_use_id: []const u8) void,
    withdrawScope: *const fn (*anyopaque, *Scope) void,
};

// ---- messages between agents ------------------------------------------------

pub const TaskKind = enum { local_bash, local_agent, local_workflow };

pub const Item = struct {
    /// null: the main conversation.
    target_agent_id: ?[]const u8,
    /// As it was sent; `agent/origin.zig` wraps it for the model.
    text: []const u8,
    origin: Origin,
    seq: u64 = 0,

    pub const Origin = union(enum) {
        task_notification: TaskKind,
        /// Intermediate Monitor stdout or housekeeping event; never coalesced into another turn.
        monitor_event,
        /// A background hook wants the model to go on.
        hook,
        /// A scheduled cron task or wakeup fired.
        cron,
        /// The main conversation wrote to an agent.
        coordinator,
        /// Another agent wrote.
        peer: Peer,

        pub fn clone(o: Origin, a: std.mem.Allocator) error{OutOfMemory}!Origin {
            return if (o == .peer) .{ .peer = try o.peer.clone(a) } else o;
        }
    };

    pub const Peer = struct {
        name: []const u8,
        task_id: []const u8 = "",
        /// What it wrote, for the host; `text` can have a tag around it.
        body: []const u8 = "",

        pub fn clone(p: Peer, a: std.mem.Allocator) error{OutOfMemory}!Peer {
            const name = try a.dupe(u8, p.name);
            errdefer a.free(name);
            const task_id = try a.dupe(u8, p.task_id);
            errdefer a.free(task_id);
            return .{ .name = name, .task_id = task_id, .body = try a.dupe(u8, p.body) };
        }

        pub fn free(p: Peer, a: std.mem.Allocator) void {
            for ([_][]const u8{ p.name, p.task_id, p.body }) |s| a.free(s);
        }
    };
};

/// `origin` in frames, for input that is not from the user.
pub const InputKind = union(enum) { @"task-notification", peer: Item.Peer };

/// Delivers to the main conversation. `Full` means: try again later.
pub const MainInput = struct {
    ptr: *anyopaque,
    /// Main thread. Copies the item.
    push: *const fn (*anyopaque, Item) error{ OutOfMemory, Full }!void,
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
    /// A level or a number of thinking tokens. Wins over every setting.
    effort: ?[]const u8 = null,
    temperature: ?f64 = null,
    /// The model of the conversation that asks.
    main_key: []const u8,
    /// For an agent: what its parent uses. For its compaction: what it uses.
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
    // Valid in the settings, but nothing here raises them.
    ImagePrepare,
    Setup,
    PreModelSwitch,
    PostModelSwitch,
    QueryEnd,
    ConfigChange,
    TeammateIdle,
    InstructionsLoaded,
    CwdChanged,
    FileChanged,
    WorktreeCreate,
    WorktreeRemove,
    Elicitation,
    ElicitationResult,
    TaskCreated,
    TaskCompleted,

    /// Whether anything in this program raises the event yet.
    pub fn fired(e: HookEvent) bool {
        return switch (e) {
            .SessionStart, .SessionEnd, .UserPromptSubmit, .PreToolUse, .PermissionRequest, .PostToolUse, .PostToolUseFailure, .Stop, .StopFailure, .PreCompact, .PostCompact, .Notification, .SubagentStart, .SubagentStop, .TaskCreated, .TaskCompleted, .WorktreeCreate, .WorktreeRemove, .FileChanged, .QueryEnd, .InstructionsLoaded, .CwdChanged, .PreModelSwitch, .PostModelSwitch => true,
            else => false,
        };
    }
};

pub const WorktreeRemoveStatus = enum { removed, retained, unknown };

pub const HookOutcome = struct {
    ran: bool = false,
    decision: enum { none, allow, ask, deny } = .none,
    reason: []const u8 = "",
    /// Explicit prompt injected by a runtime hook (e.g. goal-loop-stop), taking
    /// precedence over `reason` when blocking a Stop event.
    model_injection: []const u8 = "",
    /// Set when the built-in goal-loop Stop hook requested continuation.
    goal_continuation: bool = false,
    hook_name: []const u8 = "",
    hook_command: []const u8 = "",
    /// Visible formatted reason for `--include-hook-events` decision reporting.
    display_reason: []const u8 = "",
    /// Pre-formatted continuation text for Stop / SubagentStop.
    stop_inject: []const u8 = "",
    /// True when Stop / SubagentStop should continue (blocking decision or additionalContext).
    stop_continue: bool = false,
    /// SessionStart `hookSpecificOutput.initialUserMessage` (last completed non-blank).
    initial_user_message: []const u8 = "",
    /// True when winning decision's output had `suppressOutput: true`.
    suppress_output: bool = false,
    stop: bool = false,
    stop_reason: []const u8 = "",
    updated_input: ?json.Value = null,
    updated_output: ?json.Value = null,
    updated_mcp_output: ?json.Value = null,
    /// WorktreeCreate only: worktree path returned via hookSpecificOutput or stdout.
    worktree_path: []const u8 = "",
    /// WorktreeRemove only: aggregated cleanup confirmation status.
    worktree_remove_status: ?WorktreeRemoveStatus = null,
    /// Joined failure messages from hooks that errored (for WorktreeCreate/WorktreeRemove).
    hook_errors: []const u8 = "",
    /// PermissionRequest only.
    permission: PermissionVerdict = .{},
    /// PermissionDenied only: `hookSpecificOutput.retry`.
    retry: bool = false,
    /// Ready to append as system reminders, in order.
    reminders: []const []const u8 = &.{},

    pub const PermissionVerdict = struct {
        /// With an approval.
        updates: []const PermissionUpdate = &.{},
        /// With a refusal: the agent stops.
        interrupt: bool = false,
    };

    /// Names the hook that blocked, for the model.
    pub fn blockedBy(o: *const HookOutcome, a: Allocator) Allocator.Error![]const u8 {
        const reason = if (o.stop_reason.len > 0) o.stop_reason else if (o.reason.len > 0) o.reason else "No reason provided";
        if (o.hook_name.len == 0) return a.dupe(u8, reason);
        if (o.hook_command.len == 0) return std.fmt.allocPrint(a, "{s} hook blocking error: {s}", .{ o.hook_name, reason });
        return std.fmt.allocPrint(a, "{s} hook blocking error from command: \"{s}\": {s}", .{ o.hook_name, o.hook_command, reason });
    }
};

/// The outcome is valid only during the call.
pub const HookCont = struct {
    ctx: ?*anyopaque,
    func: *const fn (?*anyopaque, *Runtime, *const HookOutcome) void,
};

// ---- session ----------------------------------------------------------------

pub const PlanAttachmentEvent = struct {
    kind: enum { exit, active, reentry },
    plan_file_path: []const u8 = "",
    /// UUID of the nearest preceding non-link entry on the active chain, or null.
    after_uuid: ?Uuid = null,
};

pub const UltraEffortAttachmentEvent = struct {
    kind: enum { enter, exit },
    /// UUID of the nearest preceding non-link entry on the active chain, or null.
    after_uuid: ?Uuid = null,
};

pub const LanguageAttachmentEvent = struct {
    /// Configured reply language, or null when the attachment cleared a prior preference.
    language: ?[]const u8 = null,
    supersedes_previous: bool = false,
    /// UUID of the nearest preceding non-link entry on the active chain, or null.
    after_uuid: ?Uuid = null,
};

pub const Entry = struct {
    uuid: Uuid,
    parent: ?Uuid,
    timestamp_ms: i64,
    message: Message,
    meta: Meta = .{},

    pub const Meta = struct {
        synthetic: bool = false,
        forked: bool = false,
        kind: enum { message, compact_boundary, compact_summary, link_anchor } = .message,
        /// `tool_use_result` of each block; empty when there is none.
        structured: []const ?json.Value = &.{},
        /// Of a compact boundary.
        boundary: ?json.Value = null,
        message_id: ?[]const u8 = null,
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
        /// Like `messages`, applying persisted/pending request-recovery
        /// projections (such as omitting refused images up through a watermark).
        messages_for: ?*const fn (*anyopaque, Allocator, leaf: ?Uuid, RequestRecovery) Error![]const Message = null,
        /// The latest entry; the parent of the next one.
        tip: *const fn (*anyopaque) ?Uuid,
        /// Makes the latest entry the end of the conversation for a later
        /// resume. `boundary` is set after compaction.
        mark: ?*const fn (*anyopaque, boundary: ?Uuid) Error!void = null,
        /// Persists a request-recovery watermark (for example, `"strip_images"`).
        record_recovery: ?*const fn (*anyopaque, kind: []const u8, through: Uuid) Error!void = null,
    };

    pub fn messagesFor(l: SessionLog, a: Allocator, leaf: ?Uuid, r: RequestRecovery) Error![]const Message {
        if (l.vtable.messages_for) |f| return f(l.ptr, a, leaf, r);
        return l.vtable.messages(l.ptr, a, leaf);
    }
};

pub const ContextProvider = struct {
    ptr: *anyopaque,
    slot: enum { agents, skills, permission_mode },
    render: *const fn (*anyopaque, Allocator, *const Scope) Allocator.Error!?[]const u8,
};

pub const PendingInput = struct { message: Message, synthetic: bool = false, source_uuid: ?Uuid = null };

/// Main thread, synchronous, before each request is put together; no tool call
/// is running then. Returned messages are copied into the session. Input may
/// join only `after_tools`.
pub const DrainInput = struct {
    ptr: *anyopaque,
    func: *const fn (*anyopaque, *Scope, Allocator, after_tools: bool) Allocator.Error![]const PendingInput,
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
/// Projects ephemeral request-time context (such as startup instructions) onto
/// normalized conversation messages without modifying the stored transcript.
pub const ProjectMessages = struct {
    ptr: *anyopaque,
    func: *const fn (*anyopaque, Allocator, []const Message) Allocator.Error![]const Message,
};

/// Runs before every model request; may finish later through the continuation.
pub const BeforeRequest = struct {
    ptr: *anyopaque,
    func: *const fn (*anyopaque, *Scope, *types.Request, BeforeRequestCont) void,
};
/// Runs when the prompt does not fit the model. Must fail in the end: the Turn
/// does not count its restarts.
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
    output_style: []const u8 = "default",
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
    /// Of agents that ended since the last result: part of `modelUsage`, but not
    /// of `usage`. Set by the session.
    agent_usage: UsageByModel = .{},
    /// Of the last request that answered; "" when none did.
    last_request_id: []const u8 = "",
    /// Key of the last model selected during the turn; "" if no selection succeeded.
    last_model_key: []const u8 = "",
    context_usage_ratio: ?f64 = null,
    /// What was running when the user canceled; null after partial output.
    aborted_while: ?enum { streaming, tools } = null,
    err: ?ModelError = null,
    /// A result for input that never reached a Turn.
    not_started: bool = false,
    /// A hook refused the input, or a skill dealt with it.
    refused: bool = false,
    /// `error_code` when it is a number.
    numeric_code: ?u32 = null,
    denials: []const json.Value = &.{},
    /// Overrides `terminal_reason`.
    terminal: ?[]const u8 = null,
    /// For stderr.
    note: []const u8 = "",
    /// What the Turn answered; null for the user.
    origin: ?InputKind = null,
    /// Shown instead of `usage`, even where token counts are hidden.
    shown_usage: ?types.Usage = null,
    /// Optional hook decision metadata on `result` frames (`--include-hook-events`).
    hook_event: ?[]const u8 = null,
    display_reason: ?[]const u8 = null,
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
    user_replay: struct { content: json.Value, uuid: []const u8, timestamp: ?[]const u8 = null },
    stream_event: struct { event: types.Event, request_id: []const u8 },
    api_retry: RetryInfo,
    /// Emitted by the session layer only.
    result: *const TurnResult,
    /// An object with `type` and `subtype`; uuid and session_id are added.
    system: json.Value,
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
        /// Who wrote it; null for the user, tools and this program.
        origin: ?InputKind = null,
        /// It joined a running turn.
        replay: bool = false,
        /// Why a call did not run, such as "permission-rule".
        denial_kind: ?[]const u8 = null,
        /// Optional hook decision metadata (`--include-hook-events`).
        hook_event: ?[]const u8 = null,
        display_reason: ?[]const u8 = null,
        /// Optional tool approval metadata on tool_result user frames (`--include-hook-events`).
        approval: ?json.Value = null,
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
