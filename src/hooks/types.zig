//! What a hook is, wherever it comes from. Pure data.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const output = @import("output.zig");
const Effect = output.Effect;
const Allocator = std.mem.Allocator;

pub const default_timeout_ms = 600_000;
pub const default_prompt_timeout_ms = 30_000;
pub const default_agent_timeout_ms = 60_000;
pub const default_agent_max_turns: u32 = 50;

/// In the order they run: a lower one comes first.
pub const Source = enum { runtime, flag, project, local, user, builtin };

pub const Command = struct {
    command: []const u8,
    /// Runs `command` directly, without a shell.
    args: ?[]const []const u8 = null,
    shell: enum { bash, powershell } = .bash,
};
pub const Http = struct {
    url: []const u8,
    headers: []const [2][]const u8 = &.{},
    /// null: every variable may appear in the headers.
    allowed_env: ?[]const []const u8 = null,
};
pub const Prompt = struct { prompt: []const u8, model: ?[]const u8 = null };
pub const Agent = struct {
    prompt: []const u8,
    tools: ?[]const []const u8 = null,
    max_turns: u32 = default_agent_max_turns,
    model: ?[]const u8 = null,
};

pub const Action = union(enum) {
    command: Command,
    http: Http,
    prompt: Prompt,
    agent: Agent,
    /// The id of a callback in the SDK host.
    callback: []const u8,
};

pub const Rewake = struct { message: ?[]const u8 = null, summary: ?[]const u8 = null };

pub const Hook = struct {
    event: c.HookEvent,
    source: Source,
    matcher: ?[]const u8 = null,
    /// `Tool` or `Tool(pattern)`
    condition: ?[]const u8 = null,
    sequential: bool = false,
    background: bool = false,
    /// Runs in the background and may start another Turn.
    rewake: ?Rewake = null,
    /// Gone after its first success. Only for hooks with an owner.
    once: bool = false,
    timeout_ms: u64 = default_timeout_ms,
    /// `timeout_ms` was configured.
    timed: bool = false,
    /// What people see: `statusMessage`, or else the command, URL or prompt.
    name: []const u8,
    action: Action,

    /// Equal for hooks that do the same.
    pub fn key(h: *const Hook, a: Allocator) Allocator.Error![]const u8 {
        const condition = h.condition orelse "";
        return switch (h.action) {
            .command => |x| if (x.args) |args| blk: {
                var list = json.emptyArray(a);
                for (args) |s| try json.push(&list, .{ .string = s });
                break :blk std.fmt.allocPrint(a, "exec\x00{s}\x00{s}\x00{s}", .{ x.command, try json.stringify(a, list), condition });
            } else std.fmt.allocPrint(a, "command\x00{t}\x00{s}\x00{s}", .{ x.shell, x.command, condition }),
            .http => |x| std.fmt.allocPrint(a, "http\x00{s}\x00{s}", .{ x.url, condition }),
            .prompt => |x| std.fmt.allocPrint(a, "prompt\x00{s}\x00{s}", .{ @import("../base/util.zig").truncateUtf16(x.prompt, 64), condition }),
            .agent => |x| std.fmt.allocPrint(a, "agent\x00{s}\x00{s}", .{ @import("../base/util.zig").truncateUtf16(x.prompt, 64), condition }),
            .callback => std.fmt.allocPrint(a, "runtime\x00{s}", .{h.name}),
        };
    }
};

pub const Diagnostic = struct {
    code: []const u8 = "hook_validation_error",
    event: ?[]const u8 = null,
    field: ?[]const u8 = null,
    hook_ref: ?[]const u8 = null,
    message: []const u8,
    /// Where the hook came from (for stderr; omitted from hook_diagnostics frames).
    origin: ?[]const u8 = null,
};

/// How one hook ended. Valid until its continuation returns.
pub const Ended = struct {
    /// null when it could not do its job; that blocks nothing.
    effect: ?Effect = null,
    /// Why there is no effect, for people.
    failure: []const u8 = "",
    /// True when the hook ended without a verdict (e.g. agent hook timed out,
    /// was cancelled, or finished without calling StructuredOutput). Blocks
    /// nothing and does not retire `once: true`.
    cancelled: bool = false,
    /// Of a command that ran to its end.
    exit_code: ?i32 = null,
    /// For output frames; null when none is due.
    response: ?Response = null,
};

pub const Response = struct {
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    /// Both in the order they arrived.
    output: []const u8 = "",
    exit_code: ?i32 = null,
    outcome: enum { success, @"error", cancelled } = .success,
};

/// Reads what a hook printed. Shared by the kinds that answer with text.
pub const Reader = struct {
    event: c.HookEvent,
    /// Background hooks may print anything.
    lenient: bool = false,
    http: bool = false,

    pub const Result = union(enum) { effect: Effect, bad: []const u8 };

    pub fn read(r: Reader, a: Allocator, raw: []const u8) Allocator.Error!Result {
        const text = std.mem.trim(u8, raw, " \t\r\n");
        if (text.len == 0) return .{ .effect = .{} };
        const plain: Result = .{ .effect = .{ .text = text } };
        if (text[0] != '{' and (r.http or text[0] != '"')) return plain;
        var v = json.parse(a, text) catch |e| return r.malformed(a, plain, e);
        // JSON inside a JSON string.
        if (v == .string) {
            const inner = std.mem.trim(u8, v.string, " \t\r\n");
            if (inner.len == 0 or inner[0] != '{') return plain;
            v = json.parse(a, inner) catch |e| return r.malformed(a, plain, e);
        }
        if (v != .object) return plain;
        return switch (try output.check(a, r.event, v, .{})) {
            .ok => |x| .{ .effect = x },
            .bad => |why| if (r.event == .PreToolUse)
                r.refuse(a, if (r.http) "PreToolUse HTTP hook output failed schema validation, denying tool" else "PreToolUse hook returned invalid JSON output", why)
            else if (r.lenient)
                plain
            else if (r.http)
                .{ .bad = try std.fmt.allocPrint(a, "HTTP hook output for {t} failed schema validation: {s}", .{ r.event, why }) }
            else
                .{ .bad = why },
        };
    }

    fn malformed(r: Reader, a: Allocator, plain: Result, e: anyerror) Allocator.Error!Result {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const why = try std.fmt.allocPrint(a, "JSON Parse error: {t}", .{e});
        if (r.event == .PreToolUse) return r.refuse(a, if (r.http) "PreToolUse HTTP hook returned malformed JSON output" else "PreToolUse hook returned malformed JSON output", why);
        if (!r.http) return plain;
        return .{ .bad = try std.fmt.allocPrint(a, "HTTP hook output for {t} looks like JSON but failed to parse: {s}", .{ r.event, why }) };
    }

    fn refuse(_: Reader, a: Allocator, what: []const u8, why: []const u8) Allocator.Error!Result {
        var eff = blocking(try std.fmt.allocPrint(a, "{s}: {s}", .{ what, why }));
        eff.display_reason = "Invalid PreToolUse hook output";
        return .{ .effect = eff };
    }
};

/// Parses a single JSON line as a hook output object (for async hooks).
pub fn parseJsonLine(a: Allocator, event: c.HookEvent, line: []const u8) Allocator.Error!?Effect {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return null;
    const v = json.parseOrNull(a, trimmed) orelse return null;
    if (v != .object) return null;
    return switch (try output.check(a, event, v, .{})) {
        .ok => |eff| eff,
        .bad => null,
    };
}

/// Reads an async hook response from stdout: whole stdout as JSON first, then
/// scanning line by line for the first valid JSON hook output without `async: true`.
pub fn readAsyncJson(a: Allocator, event: c.HookEvent, raw_stdout: []const u8) Allocator.Error!?Effect {
    if (try parseJsonLine(a, event, raw_stdout)) |eff| {
        return if (eff.is_async_header) null else eff;
    }
    var it = std.mem.splitScalar(u8, raw_stdout, '\n');
    while (it.next()) |line| {
        if (try parseJsonLine(a, event, line)) |eff| {
            if (!eff.is_async_header) return eff;
        }
    }
    return null;
}

/// True when `first_line` is a valid `{"async": true}` detach header.
pub fn isAsyncHeaderLine(a: Allocator, event: c.HookEvent, first_line: []const u8) Allocator.Error!bool {
    if (std.mem.find(u8, first_line, "\"async\"") == null) return false;
    const eff = (try parseJsonLine(a, event, first_line)) orelse return false;
    return eff.is_async_header;
}

pub fn blocking(reason: []const u8) Effect {
    return .{ .outcome = .{ .ran = true, .decision = .deny, .reason = reason } };
}

/// Main thread, exactly once, never from inside the call that takes it.
pub const EndedCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *c.Runtime, *const Ended) void,
};

pub const AgentRequest = struct {
    scope: *c.Scope,
    event: c.HookEvent,
    agent: Agent,
    input: json.Value,
    timeout_ms: u64,
    cancel: *const c.Cancel,
};

/// Executes a `type: "agent"` verification subagent. Main thread only.
/// `cont` runs exactly once, never from inside `start`.
pub const AgentRunner = struct {
    ptr: *anyopaque,
    start: *const fn (*anyopaque, AgentRequest, EndedCont) Allocator.Error!void,
};

test "hooks reader: lone surrogate in JSON output becomes U+FFFD" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const r: Reader = .{ .event = .PostToolUse };
    const got = try r.read(arena.allocator(), "{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"hi \\ud83d\"}}");
    try std.testing.expect(got == .effect);
    try std.testing.expectEqualStrings("hi \u{FFFD}", got.effect.context);
}
