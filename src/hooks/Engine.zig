//! Runs the hooks of an event side by side and merges what they say. So far
//! hooks are callbacks into the SDK host; phase 4 adds the other kinds and the
//! settings they come from. Outcomes always arrive through the completion
//! queue, never from inside `fire`. Main thread only.

const Engine = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const Regex = @import("../base/regex.zig").Regex;
const c = @import("../runtime/contracts.zig");
const output = @import("output.zig");
const Allocator = std.mem.Allocator;

pub const default_timeout_ms = 600_000;
const max_hooks = 1000;

pub const Reply = union(enum) {
    /// The hook's JSON output; null when it had none.
    output: ?json.Value,
    /// It failed, timed out or was taken back. Never blocks anything.
    failed,
};
/// Main thread, exactly once, never from inside `call`. The reply is valid
/// only during the call.
pub const ReplyCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *c.Runtime, Reply) void,
};

pub const Request = struct {
    scope: *c.Scope,
    id: []const u8,
    input: json.Value,
    tool_use_id: ?[]const u8,
    timeout_ms: u64,
};

/// Reaches the host. False: the request could not be sent, and the
/// continuation will not run.
pub const Caller = struct {
    ptr: *anyopaque,
    call: *const fn (*anyopaque, Request, ReplyCont) bool,
};

/// What every hook learns about the session.
pub const Session = struct {
    transcript_path: []const u8 = "",
    engine_mode: ?struct { ptr: *const anyopaque, get: *const fn (*const anyopaque, *const c.Scope) c.PermissionMode } = null,
    model: ?struct { ptr: *const anyopaque, get: *const fn (*const anyopaque) []const u8 } = null,
};

const Hook = struct {
    event: c.HookEvent,
    matcher: ?[]const u8,
    id: []const u8,
    name: []const u8,
    timeout_ms: u64,
};

rt: *c.Runtime,
session: Session = .{},
caller: ?Caller = null,
/// Owns the registered hooks.
arena: ?std.heap.ArenaAllocator = null,
registered: std.ArrayList(Hook) = .empty,
/// Told about problems that are not the model's business.
warn: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void } = null,

pub fn hooks(e: *Engine) c.Hooks {
    return .{ .ptr = e, .fire = fire };
}

pub fn deinit(e: *Engine) void {
    if (e.arena) |*a| a.deinit();
}

/// Adds the hooks of an `initialize` request: `{Event: [{matcher, hookCallbackIds, timeout}]}`.
/// Unknown events and entries without ids are skipped.
pub fn registerCallbacks(e: *Engine, config: json.Value) Allocator.Error!void {
    if (config != .object) return;
    if (e.arena == null) e.arena = .init(e.rt.gpa);
    const a = e.arena.?.allocator();
    for (config.object.keys(), config.object.values()) |name, groups| {
        const event = std.meta.stringToEnum(c.HookEvent, name) orelse continue;
        const before = e.registered.items.len;
        for (json.items(groups)) |group| {
            const matcher = json.str(group, "matcher");
            const seconds = json.float(group, "timeout");
            const ms: u64 = if (seconds > 0 and seconds < 1e9) @intFromFloat(seconds * 1000) else default_timeout_ms;
            for (json.arr(group, "hookCallbackIds")) |id| {
                if (id != .string or id.string.len == 0 or e.registered.items.len >= max_hooks) continue;
                try e.registered.append(a, .{
                    .event = event,
                    .matcher = if (matcher.len > 0) try a.dupe(u8, matcher) else null,
                    .id = try a.dupe(u8, id.string),
                    .name = try std.fmt.allocPrint(a, "sdk:{s}:{s}", .{ name, id.string }),
                    .timeout_ms = @max(ms, 1),
                });
            }
        }
        if (e.registered.items.len > before and !fired(event)) if (e.warn) |w|
            w.func(w.ptr, try std.fmt.allocPrint(a, "Warning: {s} hooks are not supported yet by qodercli-zig and will not run.", .{name}));
    }
}

/// Whether anything in this program raises the event yet.
fn fired(event: c.HookEvent) bool {
    return switch (event) {
        .SessionStart, .PreToolUse, .PermissionRequest, .PostToolUse, .PostToolUseFailure, .PreCompact, .PostCompact => true,
        .SessionEnd, .UserPromptSubmit, .PermissionDenied, .Stop, .StopFailure, .Notification, .SubagentStart, .SubagentStop => false,
    };
}

const Run = struct {
    e: *Engine,
    event: c.HookEvent,
    arena: std.heap.ArenaAllocator,
    node: c.Runtime.Node,
    cont: c.HookCont,
    calls: []Call = &.{},
    outcomes: []c.HookOutcome = &.{},
    open: usize = 1, // `fire` itself

    const Call = struct { run: *Run, hook: *const Hook, index: usize };

    fn done(run: *Run) void {
        run.open -= 1;
        if (run.open == 0) run.e.rt.post(&run.node);
    }

    fn deliver(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const run: *Run = @ptrCast(@alignCast(ctx.?));
        // Without memory nothing is known, and a tool must not run on that.
        const merged = output.merge(run.arena.allocator(), run.outcomes) catch
            c.HookOutcome{ .ran = true, .decision = .deny, .reason = "Out of memory" };
        run.cont.func(run.cont.ctx, rt, &merged);
    }

    fn dispose(node: *c.Runtime.Node, rt: *c.Runtime) void {
        const run: *Run = @fieldParentPtr("node", node);
        run.arena.deinit();
        rt.gpa.destroy(run);
    }

    fn onReply(ctx: *anyopaque, _: *c.Runtime, r: Reply) void {
        const call: *Call = @ptrCast(@alignCast(ctx));
        const run = call.run;
        run.outcomes[call.index] = run.read(call.hook, r) catch .{};
        run.done();
    }

    fn read(run: *Run, hook: *const Hook, r: Reply) Allocator.Error!c.HookOutcome {
        const a = run.arena.allocator();
        const v = switch (r) {
            .failed => return .{},
            .output => |v| try json.clone(a, v orelse return .{ .ran = true }),
        };
        var out = output.parse(run.event, v) orelse {
            if (run.e.warn) |w| w.func(w.ptr, try std.fmt.allocPrint(a, "Warning: the output of hook {s} is not valid and was ignored.", .{hook.name}));
            return .{};
        };
        out.hook_name = hook.name;
        if (output.context(v)) |text| out.reminders = try a.dupe([]const u8, &.{try std.fmt.allocPrint(a, "<system-reminder>\n{s}\n</system-reminder>", .{text})});
        return out;
    }
};

fn fire(ptr: *anyopaque, scope: *c.Scope, event: c.HookEvent, input: json.Value, cont: c.HookCont) void {
    const e: *Engine = @ptrCast(@alignCast(ptr));
    const run = e.rt.gpa.create(Run) catch @panic("out of memory"); // a lost outcome would hang the caller
    run.* = .{ .e = e, .event = event, .arena = .init(e.rt.gpa), .node = undefined, .cont = cont };
    run.node = .{ .cont = .{ .ctx = run, .func = Run.deliver }, .dispose = Run.dispose };
    if (e.caller) |caller| e.start(caller, run, scope, input) catch {};
    run.done();
}

fn start(e: *Engine, caller: Caller, run: *Run, scope: *c.Scope, input: json.Value) Allocator.Error!void {
    const a = run.arena.allocator();
    const value = matchValue(run.event, input);
    var chosen: std.ArrayList(*const Hook) = .empty;
    for (e.registered.items) |*h| if (h.event == run.event and try matches(a, run.event, h.matcher, value)) try chosen.append(a, h);
    if (chosen.items.len == 0) return;
    const full = try e.describe(a, scope, run.event, input);
    const id = json.str(input, "tool_use_id");
    run.calls = try a.alloc(Run.Call, chosen.items.len);
    run.outcomes = try a.alloc(c.HookOutcome, chosen.items.len);
    @memset(run.outcomes, .{});
    for (run.calls, chosen.items, 0..) |*call, h, i| {
        call.* = .{ .run = run, .hook = h, .index = i };
        run.open += 1;
        const sent = caller.call(caller.ptr, .{
            .scope = scope,
            .id = h.id,
            .input = full,
            .tool_use_id = if (id.len > 0) id else null,
            .timeout_ms = h.timeout_ms,
        }, .{ .ctx = call, .func = Run.onReply });
        if (!sent) run.done();
    }
}

/// The input with the fields that every event has.
fn describe(e: *Engine, a: Allocator, scope: *c.Scope, event: c.HookEvent, input: json.Value) Allocator.Error!json.Value {
    const compaction = event == .PreCompact or event == .PostCompact;
    var v = try json.object(a, .{
        .session_id = scope.session_id,
        .transcript_path = e.session.transcript_path,
        .cwd = scope.cwd,
        .hook_event_name = @as([]const u8, @tagName(event)),
        .workspace_dirs = scope.workspace.write_roots,
        .model = @as(?[]const u8, if (e.session.model) |m| m.get(m.ptr) else null),
        .permission_mode = @as(?[]const u8, if (compaction) null else if (e.session.engine_mode) |m| m.get(m.ptr, scope).wireName() else null),
        .agent_id = @as(?[]const u8, if (compaction) null else scope.agent_id),
        .agent_type = @as(?[]const u8, if (compaction) null else scope.agent_type),
    });
    if (input == .object) for (input.object.keys(), input.object.values()) |key, x| try json.put(a, &v, key, x);
    return v;
}

// ---- matching ---------------------------------------------------------------

fn isToolEvent(event: c.HookEvent) bool {
    return switch (event) {
        .PreToolUse, .PostToolUse, .PostToolUseFailure, .PermissionRequest, .PermissionDenied => true,
        else => false,
    };
}

/// What the matcher looks at; null when the event has nothing to match.
fn matchValue(event: c.HookEvent, input: json.Value) ?[]const u8 {
    const key: []const u8 = switch (event) {
        .PreToolUse, .PostToolUse, .PostToolUseFailure, .PermissionRequest, .PermissionDenied => "tool_name",
        .SessionStart => "source",
        .SessionEnd => "reason",
        .StopFailure => "error",
        .PreCompact, .PostCompact => "trigger",
        .Notification => "notification_type",
        .SubagentStart, .SubagentStop => "agent_type",
        .UserPromptSubmit, .Stop => return null,
    };
    return json.str(input, key);
}

fn matches(a: Allocator, event: c.HookEvent, matcher: ?[]const u8, value: ?[]const u8) Allocator.Error!bool {
    const pattern = matcher orelse return true;
    const text = value orelse return true;
    if (pattern.len == 0 or std.mem.eql(u8, pattern, "*")) return true;
    const tool = isToolEvent(event);
    if (!tool and std.mem.findAny(u8, pattern, "\\^$.*+?()[]{}") == null) {
        var it = std.mem.splitScalar(u8, pattern, '|');
        while (it.next()) |x| if (std.mem.eql(u8, x, text)) return true;
        return false;
    }
    var names: [5][]const u8 = undefined;
    names[0] = text;
    const more = if (tool) c.Registry.aliases(text, names[1..]).len else 0;
    const all = names[0 .. 1 + more];
    var re = Regex.compile(a, pattern, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // A hook often guards something: running it too often is safer.
        if (needsBacktracking(pattern)) return true;
        for (all) |n| if (std.mem.eql(u8, n, pattern)) return true;
        return false;
    };
    var m = try re.matcher(a);
    for (all) |n| if (m.isMatch(n)) return true;
    return false;
}

/// Valid in JavaScript, but not in this engine.
fn needsBacktracking(pattern: []const u8) bool {
    for ([_][]const u8{ "(?=", "(?!", "(?<=", "(?<!", "\\k<" }) |s| if (std.mem.find(u8, pattern, s) != null) return true;
    for (pattern, 0..) |ch, i| if (ch == '\\' and i + 1 < pattern.len and pattern[i + 1] >= '1' and pattern[i + 1] <= '9') return true;
    return false;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "turn hooks: an engine without hooks answers later" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var e: Engine = .{ .rt = t.rt };
    var scope: c.Scope = undefined;
    var done = false;
    const h = e.hooks();
    h.fire(h.ptr, &scope, .PreToolUse, .null, .{ .ctx = &done, .func = struct {
        fn on(ctx: ?*anyopaque, _: *c.Runtime, o: *const c.HookOutcome) void {
            @as(*bool, @ptrCast(ctx.?)).* = !o.ran;
        }
    }.on });
    try testing.expect(!done);
    t.rt.pumpUntil(&done);
}

test "hooks engine: matchers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { c.HookEvent, ?[]const u8, ?[]const u8, bool };
    for ([_]Case{
        .{ .PreToolUse, null, "Bash", true },                  .{ .PreToolUse, "*", "Bash", true },
        .{ .PreToolUse, "Edit", "NotebookEdit", true },        .{ .PreToolUse, "Edit|Write", "Write", true },
        .{ .PreToolUse, "^Edit$", "NotebookEdit", false },     .{ .PreToolUse, "Bash", "Read", false },
        .{ .PreToolUse, "*bash", "Bash", false },              .{ .PreToolUse, "^(?!Read)", "Read", true },
        .{ .SessionStart, "startup", "startup", true },        .{ .SessionStart, "start", "startup", false },
        .{ .SessionStart, "resume|startup", "startup", true }, .{ .SessionStart, "start.*", "startup", true },
        .{ .Stop, "anything", null, true },
    }) |x| testing.expectEqual(x[3], try matches(a, x[0], x[1], x[2])) catch |err| {
        std.debug.print("{t} {?s} {?s}\n", .{ x[0], x[1], x[2] });
        return err;
    };
}
