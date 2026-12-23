//! `--permission-prompt-tool NAME`: a tool answers permission questions. It is
//! called directly, without hooks or permissions of its own.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const wire = @import("../protocol/permission_wire.zig");
const Allocator = std.mem.Allocator;

pub const NamedAsker = struct {
    rt: *c.Runtime,
    registry: *const c.Registry,
    name: []const u8,
    open: ?*Question = null,

    /// Outlives the call that asks, because the tool can take longer.
    const Question = struct {
        s: *NamedAsker,
        arena: std.heap.ArenaAllocator,
        scope: *c.Scope,
        asked_id: []const u8,
        cont: c.AskCont,
        cancel: c.Cancel,
        call: c.ToolCall,
        answered: bool = false,
        next: ?*Question = null,
    };

    pub fn asker(s: *NamedAsker) c.Asker {
        return .{ .ptr = s, .ask = ask, .withdraw = withdraw, .withdrawScope = withdrawScope };
    }

    fn ask(ptr: *anyopaque, call: *c.ToolCall, _: *const c.Decision, cont: c.AskCont) void {
        const s: *NamedAsker = @ptrCast(@alignCast(ptr));
        const problem = s.start(call, cont) catch "Out of memory";
        if (problem) |text| cont.func(cont.ctx, s.rt, &.{ .deny = .{ .message = text } });
    }

    /// Returns why the tool was not called.
    fn start(s: *NamedAsker, asked: *c.ToolCall, cont: c.AskCont) Allocator.Error!?[]const u8 {
        const tool = s.registry.find(s.name) orelse
            return try std.fmt.allocPrint(asked.arena, "Permission prompt tool \"{s}\" was not found.", .{s.name});
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const q = try a.create(Question);
        const input = try json.object(a, .{ .tool_name = asked.name, .input = asked.input, .tool_use_id = asked.id });
        const own = try json.clone(a, input);
        const id = try a.dupe(u8, asked.id);
        q.* = .{
            .s = s,
            .arena = undefined,
            .scope = asked.scope,
            .asked_id = id,
            .cont = cont,
            .cancel = .{ .parent = asked.cancel },
            .call = .{ .scope = asked.scope, .id = id, .name = tool.spec.name, .input = own, .message_uuid = asked.message_uuid, .arena = undefined, .cancel = undefined },
        };
        q.arena = arena; // after its last use here
        q.call.arena = q.arena.allocator();
        q.call.cancel = &q.cancel;
        if (tool.vtable.validate(tool.ptr, &q.call)) |text| {
            const message = try std.fmt.allocPrint(asked.arena, "Permission prompt tool \"{s}\" failed: {s}", .{ s.name, text });
            q.arena.deinit();
            return message;
        }
        q.scope.retain();
        q.next = s.open;
        s.open = q;
        tool.vtable.run(tool.ptr, &q.call, .{ .ctx = q, .func = onResult });
        return null;
    }

    fn onResult(ctx: *anyopaque, rt: *c.Runtime, r: ?*const c.ToolResult) void {
        const q: *Question = @ptrCast(@alignCast(ctx));
        const s = q.s;
        var at = &s.open;
        while (at.*) |x| : (at = &x.next) if (x == q) {
            at.* = q.next;
            break;
        };
        if (!q.answered) {
            const outcome: c.AskOutcome = read(q, r) catch .{ .deny = .{ .message = "Out of memory" } };
            q.cont.func(q.cont.ctx, rt, &outcome);
        }
        q.scope.release();
        var arena = q.arena; // holds `q` itself
        arena.deinit();
    }

    fn read(q: *Question, r: ?*const c.ToolResult) Allocator.Error!c.AskOutcome {
        const a = q.arena.allocator();
        const name = q.s.name;
        const result = r orelse return refuse(a, "Permission prompt tool \"{s}\" failed.", .{name});
        const text = util.trimSpace(try types.resultText(a, result.content, ""));
        if (result.is_error) return if (text.len > 0) refuse(a, "{s}", .{text}) else refuse(a, "Permission prompt tool \"{s}\" failed.", .{name});
        if (text.len == 0) return refuse(a, "Permission prompt tool \"{s}\" returned an empty response.", .{name});
        const v = json.parseOrNull(a, text) orelse return refuse(a, "Permission prompt tool \"{s}\" returned invalid JSON", .{name});
        var answer = (try wire.decode(a, v, q.asked_id)).outcome;
        if (answer == .allow) if (answer.allow.updated_input) |x| if (x.object.count() == 0) {
            answer.allow.updated_input = null;
        };
        return answer;
    }

    fn refuse(a: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!c.AskOutcome {
        return .{ .deny = .{ .message = try std.fmt.allocPrint(a, fmt, args) } };
    }

    /// Nobody waits for the tool any more; it is told to stop.
    fn drop(q: *Question) void {
        q.answered = true;
        q.cancel.set();
    }

    fn withdraw(ptr: *anyopaque, scope: *c.Scope, tool_use_id: []const u8) void {
        const s: *NamedAsker = @ptrCast(@alignCast(ptr));
        var next = s.open;
        while (next) |q| : (next = q.next) if (q.scope == scope and std.mem.eql(u8, q.asked_id, tool_use_id)) return drop(q);
    }

    /// Includes foreground descendants. The calls themselves are canceled too,
    /// which ends the tool.
    fn withdrawScope(ptr: *anyopaque, scope: *c.Scope) void {
        const s: *NamedAsker = @ptrCast(@alignCast(ptr));
        var next = s.open;
        while (next) |q| : (next = q.next) if (q.scope.within(scope)) q.cancel.set();
    }
};

test "named asker: withdrawing a scope includes foreground descendants only" {
    const Scope = @import("../runtime/Scope.zig");
    const T = struct {
        open: std.ArrayList(c.ToolCont) = .empty,
        fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
            return .{ .read_only = true, .concurrency_safe = true };
        }
        fn validate(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
            return null;
        }
        fn target(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
            return .{ .tool = "Ask", .kind = .none };
        }
        fn run(ptr: *anyopaque, _: *c.ToolCall, cont: c.ToolCont) void {
            const t: *@This() = @ptrCast(@alignCast(ptr));
            t.open.append(std.testing.allocator, cont) catch {};
        }
        fn answered(_: *anyopaque, _: *c.Runtime, _: *const c.AskOutcome) void {}
    };
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var t: T = .{};
    defer t.open.deinit(std.testing.allocator);
    var registry: c.Registry = .init(std.testing.allocator);
    defer registry.deinit();
    try registry.setOwned(.builtin, &.{.{ .ptr = &t, .spec = .{ .name = "Ask", .description = "", .input_schema = .null }, .vtable = &.{ .traits = T.traits, .validate = T.validate, .permission_target = T.target, .run = T.run } }});
    const view: c.ToolView = .{};
    const root = try Scope.create(env.rt, .{ .session_id = "s", .cwd = "/w", .tools = &view });
    defer root.release();
    const child = try Scope.create(env.rt, .{ .session_id = "s", .cwd = "/w", .tools = &view, .parent = root });
    defer child.release();
    const background = try Scope.create(env.rt, .{ .session_id = "s", .cwd = "/w", .tools = &view, .parent = root, .background = true });
    defer background.release();
    var named: NamedAsker = .{ .rt = env.rt, .registry = &registry, .name = "Ask" };
    const asker = named.asker();
    var calls: [2]c.ToolCall = undefined;
    for (&calls, [_]*c.Scope{ child, background }) |*x, scope| {
        // Separate tokens: only withdrawing may cancel the questions here.
        x.* = .{ .scope = scope, .id = "t", .name = "Bash", .input = json.emptyObject(), .message_uuid = undefined, .arena = arena.allocator(), .cancel = &env.rt.root_cancel };
        asker.ask(asker.ptr, x, &.{ .allow = .{} }, .{ .ctx = &t, .func = T.answered });
    }
    asker.withdrawScope(asker.ptr, root);
    const late = named.open.?; // the background agent asked last
    try std.testing.expect(late.scope == background and !late.cancel.requested());
    try std.testing.expect(late.next.?.scope == child and late.next.?.cancel.requested());
    for (t.open.items) |cont| cont.func(cont.ctx, env.rt, null);
    try std.testing.expect(named.open == null);
}
