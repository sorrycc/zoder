//! Lets the host answer permission questions with `can_use_tool`. A question
//! belongs to the agent that asked and has no time limit. Main thread only.

const StdioAsker = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Control = @import("Control.zig");
const Pending = @import("Pending.zig");
const wire = @import("permission_wire.zig");
const web_url = @import("../base/web_url.zig");

const too_large_text = "Permission request is too large to send to the SDK host.";

control: *Control,
registry: *const c.Registry,
home: []const u8,
/// Told about answers that are only partly usable.
warn: struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void },
open: ?*Question = null,

/// Lives in the arena of its call.
const Question = struct {
    s: *StdioAsker,
    call: *c.ToolCall,
    cont: c.AskCont,
    id: [36]u8 = undefined,
    next: ?*Question = null,
};

pub fn asker(s: *StdioAsker) c.Asker {
    return .{ .ptr = s, .ask = ask, .withdraw = withdraw, .withdrawScope = withdrawScope };
}

fn from(ptr: *anyopaque) *StdioAsker {
    return @ptrCast(@alignCast(ptr));
}

fn ask(ptr: *anyopaque, call: *c.ToolCall, decision: *const c.Decision, cont: c.AskCont) void {
    const s = from(ptr);
    const rt = s.control.rt;
    s.send(call, decision, cont) catch |e| cont.func(cont.ctx, rt, &switch (e) {
        error.TooLarge => .{ .deny = .{ .message = too_large_text } },
        error.TooMany => .{ .deny = .{ .message = "Too many requests are waiting for the SDK host." } },
        error.OutOfMemory => .{ .deny = .{ .message = "Out of memory" } },
        error.Closed => .withdrawn,
    });
}

fn send(s: *StdioAsker, call: *c.ToolCall, decision: *const c.Decision, cont: c.AskCont) Pending.SendError!void {
    const a = call.arena;
    const body = try wire.encode(a, .{
        .tool_name = call.name,
        .input = call.input,
        .tool_use_id = call.id,
        .description = try s.description(call),
        .title = try s.title(call),
        .ask = decision.ask,
        .agent_id = call.scope.agent_id,
    });
    const q = try a.create(Question);
    q.* = .{ .s = s, .call = call, .cont = cont };
    const id = try s.control.pending.send(body, .{ .kind = .can_use_tool, .owner = call.scope }, .{ .ctx = q, .func = onReply });
    q.id = id[0..36].*;
    q.next = s.open;
    s.open = q;
}

fn title(s: *StdioAsker, call: *c.ToolCall) error{OutOfMemory}!?[]const u8 {
    if (s.registry.find(call.name)) |t| if (t.title) |own| return own;
    if (std.mem.eql(u8, call.name, "Bash")) return json.str(call.input, "command");
    if (std.mem.eql(u8, call.name, "WebFetch")) {
        const raw = json.str(call.input, "url");
        const host = if (try web_url.parse(call.arena, raw)) |p| p.host else raw;
        return try std.fmt.allocPrint(call.arena, "Fetching {s}", .{host});
    }
    const file_path = json.str(call.input, "file_path");
    const path = if (file_path.len > 0) file_path else json.str(call.input, "notebook_path");
    if (path.len == 0) return null;
    if (std.mem.eql(u8, call.name, "Read")) return try std.fmt.allocPrint(call.arena, "Read {s}", .{path});
    return try std.fmt.allocPrint(call.arena, "Edit {s}", .{std.fs.path.basename(path)});
}

fn description(s: *StdioAsker, call: *c.ToolCall) error{OutOfMemory}![]const u8 {
    const own = json.str(call.input, "description");
    if (own.len > 0) return own;
    const path = json.str(call.input, "file_path");
    if (std.mem.eql(u8, call.name, "Read") and path.len > 0) {
        if (s.home.len == 0 or !std.mem.startsWith(u8, path, s.home)) return path;
        const rest = path[s.home.len..];
        return if (rest.len == 0 or rest[0] == '/') std.fmt.allocPrint(call.arena, "~{s}", .{rest}) else path;
    }
    const t = s.registry.find(call.name) orelse return "";
    if (t.vtable.describe) |desc| return desc(t.ptr, call.arena, call.scope.tools);
    return t.spec.description;
}

fn onReply(ctx: *anyopaque, rt: *c.Runtime, o: Pending.Outcome) void {
    const q: *Question = @ptrCast(@alignCast(ctx));
    const s = q.s;
    var at = &s.open;
    while (at.*) |x| : (at = &x.next) if (x == q) {
        at.* = q.next;
        break;
    };
    const outcome: c.AskOutcome = switch (o) {
        .cancelled => .withdrawn,
        .failure => |f| .{ .deny = .{ .message = std.fmt.allocPrint(q.call.arena, "Permission request failed: {s}", .{f.message}) catch "Permission request failed" } },
        .success => |v| blk: {
            const answer = wire.decode(q.call.arena, v, q.call.id) catch break :blk .{ .deny = .{ .message = "Out of memory" } };
            if (answer.bad_updates) s.warn.func(s.warn.ptr, "Warning: updatedPermissions of a permission response is not valid and was ignored.");
            if (answer.outcome == .allow) for (answer.outcome.allow.updates) |u| if (u == .set_mode and u.set_mode.mode == .auto)
                s.warn.func(s.warn.ptr, "Warning: the SDK host asked for a permission mode that is not supported by headless qodercli; the mode stays as it is.");
            break :blk answer.outcome;
        },
    };
    q.cont.func(q.cont.ctx, rt, &outcome);
}

fn withdraw(ptr: *anyopaque, scope: *c.Scope, tool_use_id: []const u8) void {
    const s = from(ptr);
    var next = s.open;
    while (next) |q| : (next = q.next) if (q.call.scope == scope and std.mem.eql(u8, q.call.id, tool_use_id)) {
        _ = s.control.pending.cancel(&q.id, .withdrawn);
        return;
    };
}

/// Everything the agent waits for, not only questions: it is being stopped.
fn withdrawScope(ptr: *anyopaque, scope: *c.Scope) void {
    from(ptr).control.pending.cancelOwned(scope, .withdrawn);
}
