//! The SendMessage tool: writes to another agent or, from an agent, to the main
//! conversation. An agent that has ended goes on with what it is told. Follows
//! QC `agents/teams/agent-team-tools.ts`, without teams and other sessions.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const Inbox = @import("../runtime/inbox.zig");
const ToolHost = @import("../tools/Host.zig");
const model_errors = @import("../tools/model_errors.zig");
const origin = @import("origin.zig");
const task_record = @import("task_record.zig");
const Background = @import("background.zig");
const Allocator = std.mem.Allocator;

pub const env_name = "QODER_AGENT_TEAMS";
const max_summary_chars = 200;
/// The name that QC has for the main conversation.
const main_name = "team-lead";
const full_text = "Too many messages are waiting; none was sent. Try again later.";

/// As in QC the tool is only there when somebody asks for it.
pub fn enabled(env: *const std.process.Environ.Map) bool {
    const v = util.getenv(env, env_name);
    return std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true");
}

pub fn tool(arena: Allocator, b: *Background) Allocator.Error!c.Tool {
    return .{ .ptr = b, .spec = try ToolHost.spec(arena, "SendMessage"), .vtable = &.{
        .traits = traits,
        .validate = validate,
        .format_validation_error = formatValidationError,
        .permission_target = target,
        .run = run,
    } };
}

fn formatValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    const a = call.arena;
    if (detail.issue) |iss| {
        if (iss.keyword == .required and json.get(call.input, "to") == null) {
            return try model_errors.formatMissingParameters(a, "SendMessage", &.{"to"});
        }
        if (iss.keyword == .type and iss.path.len == 1 and iss.path[0] == .key and std.mem.eql(u8, iss.path[0].key, "message")) {
            return try model_errors.formatInputIssues(a, "SendMessage", &.{"The parameter `message` matches none of the accepted forms"});
        }
    }
    return try model_errors.formatValidationWithFallback(a, "SendMessage", call.input, detail);
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = true, .concurrency_safe = true, .ordered = true };
}

/// It reaches only agents of this session, whose tools are checked anyway.
fn target(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "SendMessage", .kind = .none, .default = .allow };
}

fn validate(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    const to = util.trimSpace(json.str(call.input, "to"));
    const message = json.str(call.input, "message");
    const summary = json.str(call.input, "summary");
    if (to.len == 0) return "Missing required argument \"to\".";
    if (std.mem.eql(u8, to, "*")) return "broadcast (to: \"*\") is no longer supported; send one message per recipient";
    if (util.trimSpace(message).len == 0) return "Missing required argument \"message\".";
    if (message.len > Inbox.max_item_bytes / 2) return "message is too long; write it to a file and send the path";
    if (util.trimSpace(summary).len == 0) return "summary is required when message is a string";
    if (util.utf16Len(summary) > max_summary_chars) return "summary must be 200 characters or fewer";
    return null;
}

const Send = struct {
    b: *Background,
    call: *c.ToolCall,
    cont: c.ToolCont,
    to: []const u8,
    /// Who writes, as results name it.
    from: []const u8,
    origin: c.Item.Origin,
    /// Of the agent that is written to.
    name: []const u8 = "",
    agent_id: []const u8 = "",
    status: []const u8 = "",
    record: ?task_record.Record = null,
    /// Its record is read after that of this one.
    next: ?*Send = null,

    fn finish(x: *Send, v: Allocator.Error!json.Value) void {
        const a = x.call.arena;
        const result: c.ToolResult = blk: {
            const value = v catch break :blk ToolHost.failure(a, "Out of memory", false);
            break :blk .{ .content = .{ .string = json.stringifyOpts(a, value, .{ .sort_keys = false }) catch break :blk ToolHost.failure(a, "Out of memory", false) }, .structured = value };
        };
        x.cont.func(x.cont.ctx, x.b.agents.rt, &result);
    }

    /// As in QC, not an error of the tool.
    fn refuse(x: *Send, message: []const u8) void {
        x.finish(json.object(x.call.arena, .{ .success = false, .from = x.from, .to = json.str(x.call.input, "to"), .message = message }));
    }

    fn refuseAgent(x: *Send, message: []const u8) void {
        x.finish(json.object(x.call.arena, .{ .success = false, .message = message, .from = x.from, .to = json.str(x.call.input, "to") }));
    }

    fn sent(x: *Send, message: []const u8) void {
        x.finish(json.object(x.call.arena, .{ .success = true, .message = message, .routing = .{
            .sender = x.from,
            .target = x.agent_id,
            .summary = json.str(x.call.input, "summary"),
            .content = json.str(x.call.input, "message"),
        } }));
    }
};

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    begin(@ptrCast(@alignCast(ptr)), call, cont) catch cont.func(cont.ctx, call.scope.rt, &ToolHost.failure(call.arena, "Out of memory", false));
}

fn begin(b: *Background, call: *c.ToolCall, cont: c.ToolCont) Allocator.Error!void {
    const a = call.arena;
    const tasks = b.agents.tasks;
    const x = try a.create(Send);
    x.* = .{ .b = b, .call = call, .cont = cont, .to = util.trimSpace(json.str(call.input, "to")), .from = main_name, .origin = .coordinator };
    const message = json.str(call.input, "message");
    if (call.scope.agent_id) |id| {
        const me = tasks.agentById(id);
        x.from = if (me) |t| try a.dupe(u8, t.agent.?.name) else id;
        x.origin = .{ .peer = .{ .name = x.from, .task_id = if (me) |t| try a.dupe(u8, t.public_id) else id, .body = message } };
    }
    if (std.ascii.eqlIgnoreCase(x.to, "main")) {
        if (call.scope.agent_id == null) return x.refuse("You are the main conversation; \"main\" addresses you. Send to a named agent instead.");
        const main = tasks.main_input orelse return x.refuse(full_text);
        main.push(main.ptr, .{ .target_agent_id = null, .text = try tagged(a, x.from, message), .origin = x.origin }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Full => x.refuse(full_text),
        };
        return x.finish(json.object(a, .{ .success = true, .message = "Message queued for the main conversation's next turn." }));
    }
    switch (tasks.recipient(x.to)) {
        .one => |t| return toAgent(x, t),
        .many => return unreachableAgent(x),
        .none => {},
    }
    // An agent of an earlier process: only the id of its task finds it.
    if (b.agents.data == null) return unreachableAgent(x);
    // One after the other, or two messages could change places.
    if (b.lookups) |first| {
        var last: *Send = @ptrCast(@alignCast(first));
        while (last.next) |y| last = y;
        last.next = x;
        return;
    }
    try b.agents.rt.spawn(.{ .ctx = x, .func = looked }, look, x);
    b.lookups = x;
}

fn unreachableAgent(x: *Send) void {
    x.refuse(std.fmt.allocPrint(x.call.arena, "No agent named '{s}' is reachable. Check the spelling or use the agent ID from its spawn result.", .{json.str(x.call.input, "to")}) catch "Out of memory");
}

/// On a worker.
fn look(_: Allocator, x: *Send) c.Runtime.Result {
    const s = x.b.agents;
    x.record = task_record.read(x.call.arena, s.rt.io, s.data.?, x.b.main.session_id, x.to) catch return .{ .ok = false };
    return .{};
}

fn looked(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
    const x: *Send = @ptrCast(@alignCast(ctx.?));
    const b = x.b;
    var next = x.next;
    deliver(x); // `x` can be gone after this
    while (next) |y| {
        if (b.agents.rt.spawn(.{ .ctx = y, .func = looked }, look, y)) |_| break else |_| {}
        next = y.next;
        unreachableAgent(y);
    }
    b.lookups = next;
}

fn deliver(x: *Send) void {
    const r = x.record orelse return unreachableAgent(x);
    // It can be an earlier task of an agent that this process knows.
    if (x.b.agents.tasks.agentById(r.agent_id)) |t| return toAgent(x, t) catch unreachableAgent(x);
    x.name = r.agent_type;
    x.agent_id = r.agent_id;
    if (r.status == .cancelled) return wasStopped(x);
    x.status = if (r.status == .completed) "completed" else "failed";
    wake(x, .{
        .agent_id = r.agent_id,
        .task_id = r.task_id,
        .name = r.agent_type,
        .agent_type = r.agent_type,
        .description = r.description,
        .model_key = r.model orelse "",
        .tool_use_id = null,
        .parent = x.b.main,
    });
}

fn wasStopped(x: *Send) void {
    x.refuseAgent(std.fmt.allocPrint(x.call.arena, "Agent \"{s}\" was stopped and was not resumed.", .{x.name}) catch "Out of memory");
}

fn toAgent(x: *Send, t: *Tasks.Task) Allocator.Error!void {
    const a = x.call.arena;
    x.name = try a.dupe(u8, t.agent.?.name);
    x.agent_id = try a.dupe(u8, t.agent.?.agent_id);
    x.status = @tagName(t.status);
    if (t.status == .killed) return wasStopped(x);
    if (t.status != .running) return wake(x, Background.targetOf(t));
    x.b.agents.tasks.inbox.push(.{ .target_agent_id = x.agent_id, .text = json.str(x.call.input, "message"), .origin = x.origin }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Full => x.refuseAgent(full_text),
    };
    x.sent(try std.fmt.allocPrint(a, "Message queued for delivery to {s} at its next tool round.", .{x.name}));
}

fn wake(x: *Send, given: Background.Target) void {
    var t = given;
    // The frames of the new run belong to this call.
    t.tool_use_id = x.call.id;
    const text = origin.wrap(x.call.arena, json.str(x.call.input, "message"), x.origin, .{}) catch return answered(x, x.b.agents.rt, .{ .failed = "Out of memory" });
    x.b.wake(t, text, .{ .ctx = x, .func = answered }) catch answered(x, x.b.agents.rt, .{ .failed = "Out of memory" });
}

fn answered(ctx: *anyopaque, _: *c.Runtime, r: Background.Answer) void {
    const x: *Send = @ptrCast(@alignCast(ctx));
    const a = x.call.arena;
    switch (r) {
        .joined => x.sent(std.fmt.allocPrint(a, "Message included in the background wake for {s}.", .{x.name}) catch "Out of memory"),
        .failed => |why| x.refuseAgent(std.fmt.allocPrint(a, "Agent \"{s}\" could not be resumed: {s}", .{ x.name, why }) catch "Out of memory"),
        .resumed => |o| x.finish(json.object(a, .{
            .success = true,
            .message = std.fmt.allocPrint(a, "Agent \"{s}\" was stopped ({s}); resumed it in the background with your message.", .{ x.name, x.status }) catch "",
            .resumedAgentId = x.agent_id,
            .outputFile = a.dupe(u8, o.output_path) catch "",
        })),
    }
}

/// `<agent-message from="…">`; the text cannot end it.
fn tagged(a: Allocator, from: []const u8, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<agent-message from=\"");
    for (from) |ch| switch (ch) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&apos;"),
        else => try out.append(a, ch),
    };
    try out.appendSlice(a, "\">\n");
    for (text, 0..) |ch, i| {
        try out.append(a, ch);
        if (ch == '<' and isTag(text[i + 1 ..])) try out.append(a, '\\');
    }
    try out.appendSlice(a, "\n</agent-message>");
    return out.items;
}

fn isTag(after: []const u8) bool {
    const name = "agent-message";
    const rest = if (after.len > 0 and after[0] == '/') after[1..] else after;
    if (rest.len < name.len or !std.ascii.eqlIgnoreCase(rest[0..name.len], name)) return false;
    return rest.len == name.len or rest[name.len] == '>' or rest[name.len] == '/' or std.ascii.isWhitespace(rest[name.len]);
}

test "send message: the tag around it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("<agent-message from=\"a&quot;b\">\nx <b> <\\/agent-message> <\\Agent-Message > <agent-messages>\n</agent-message>", try tagged(a, "a\"b", "x <b> </agent-message> <Agent-Message > <agent-messages>"));
}

test "send message: what is wrong with the input" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var call: c.ToolCall = undefined;
    for ([_][2][]const u8{
        .{ "{\"to\":\" \"}", "Missing required argument \"to\"." },
        .{ "{\"to\":\"*\"}", "broadcast (to: \"*\") is no longer supported; send one message per recipient" },
        .{ "{\"to\":\"x\",\"message\":\"\"}", "Missing required argument \"message\"." },
        .{ "{\"to\":\"x\",\"message\":\"m\"}", "summary is required when message is a string" },
    }) |x| {
        call.input = try json.parse(a, x[0]);
        try std.testing.expectEqualStrings(x[1], validate(undefined, &call).?);
    }
    call.input = try json.parse(a, "{\"to\":\"x\",\"message\":\"m\",\"summary\":\"s\"}");
    try std.testing.expect(validate(undefined, &call) == null);
}
