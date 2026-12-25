//! Tests of servers that belong to agents, with small servers written in
//! shell. Agents themselves come later; here the test takes their place.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const util = @import("../base/util.zig");
const config = @import("config.zig");
const Manager = @import("Manager.zig");
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// $1 seconds before `initialize` is answered, $2 the name of the tool, $3 a
/// file for the process id.
const script =
    \\echo $$ >> "$3"
    \\while IFS= read -r l; do
    \\  id=${l#*\"id\":}; id=${id%%,*}
    \\  case $l in
    \\    *server/discover*) echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"error\":{\"code\":-32601,\"message\":\"no\"}}";;
    \\    *\"initialize\"*) sleep "$1"; echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"tools\":{}}}}";;
    \\    *tools/list*) echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"tools\":[{\"name\":\"$2\",\"inputSchema\":{\"type\":\"object\"}}]}}";;
    \\  esac
    \\done
;

const World = struct {
    t: c.Runtime.Testing,
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    pids: []const u8 = "",
    registry: c.Registry,
    m: *Manager = undefined,

    fn init(w: *World) !void {
        w.* = .{ .t = try .init(), .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{}), .registry = .init(testing.allocator) };
        try w.t.env.put("PATH", "/usr/bin:/bin");
        const a = w.arena.allocator();
        const cwd = try std.process.currentPathAlloc(testing.io, a);
        w.pids = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}/pids", .{ cwd, w.tmp.sub_path });
        w.m = try .init(w.t.rt, .{
            .registry = &w.registry,
            .client = .{ .rt = w.t.rt, .cwd = "/", .roots = &.{} },
            .host = .{ .registry = &w.registry },
            .lazy = false,
        });
    }

    fn deinit(w: *World) !void {
        w.m.close();
        while (w.t.rt.busy()) w.t.rt.pumpOnce();
        try testing.expectEqual(0, try w.alive());
        w.m.deinit();
        w.registry.deinit();
        w.tmp.cleanup();
        w.arena.deinit();
        w.t.deinit();
    }

    fn server(w: *World, name: []const u8, seconds: []const u8, tool: []const u8) !config.Server {
        const args = try w.arena.allocator().dupe([]const u8, &.{ "-c", script, "sh", seconds, tool, w.pids });
        return .{ .name = name, .scope = .user, .source = "", .command = "/bin/sh", .args = args };
    }

    /// How many servers were started, and how many still run.
    fn started(w: *World) !usize {
        const text = util.readFile(w.arena.allocator(), testing.io, w.pids, 10_000) orelse return 0;
        return std.mem.count(u8, text, "\n");
    }

    fn alive(w: *World) !usize {
        const text = util.readFile(w.arena.allocator(), testing.io, w.pids, 10_000) orelse return 0;
        var n: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |l| n += @intFromBool(std.c.kill(try std.fmt.parseInt(std.c.pid_t, l, 10), @fromBackingInt(0)) == 0);
        return n;
    }

    fn settle(w: *World, limit_ms: i64) void {
        const end = util.monoMs(testing.io) + limit_ms;
        while (w.t.rt.busy() and util.monoMs(testing.io) < end) w.t.rt.pumpOnce();
    }
};

/// An agent that waits for its servers.
const Agent = struct {
    w: *World,
    done: bool = false,
    times: usize = 0,
    tools: []const []const u8 = &.{},
    shared: []const []const u8 = &.{},
    failures: std.ArrayList(u8) = .empty,

    fn acquire(x: *Agent, owner: []const u8, servers: []const config.Server) !void {
        x.done = false;
        try x.w.m.acquire(owner, servers, .{ .ctx = x, .func = on });
    }

    fn on(ctx: ?*anyopaque, _: *c.Runtime, got: Manager.Acquired) void {
        const x: *Agent = @ptrCast(@alignCast(ctx.?));
        x.keep(got) catch {};
        x.done = true;
        x.times += 1;
    }

    fn keep(x: *Agent, got: Manager.Acquired) !void {
        const a = x.w.arena.allocator();
        x.tools = try copy(a, got.tool_names);
        x.shared = try copy(a, got.session_servers);
        x.failures.clearRetainingCapacity();
        for (got.failures) |f| try x.failures.print(a, "{s}: {s};", .{ f.server, f.message });
    }

    fn copy(a: Allocator, list: []const []const u8) ![]const []const u8 {
        const out = try a.alloc([]const u8, list.len);
        for (out, list) |*o, s| o.* = try a.dupe(u8, s);
        return out;
    }
};

test "mcp manager: agents share a server that nobody else sees" {
    var w: World = undefined;
    try w.init();
    const s = try w.server("db", "0", "query");
    var one: Agent = .{ .w = &w };
    var two: Agent = .{ .w = &w };
    try one.acquire("a1", &.{ s, s }); // listed twice, but given up once
    try testing.expect(!one.done); // never at once
    w.t.rt.pumpUntil(&one.done);
    try two.acquire("a2", &.{s});
    w.t.rt.pumpUntil(&two.done);
    try testing.expectEqual(1, try w.started());
    for ([_]*Agent{ &one, &two }) |x| {
        try testing.expectEqualStrings("mcp__db__query", x.tools[0]);
        try testing.expectEqualStrings("", x.failures.items);
    }

    const a = w.arena.allocator();
    const main: *c.ToolView = try .mainView(a, &w.registry, .{});
    try testing.expect(!main.contains("mcp__db__query"));
    try testing.expect((try main.derive(&w.registry, a, .{ .add = one.tools, .allow = &.{} })).contains("mcp__db__query"));
    // The session neither lists it nor hears about it.
    try testing.expectEqual(0, (try w.m.statuses(a)).len);
    try testing.expectEqual(0, (try w.m.reminders(a, null, main)).len);

    w.m.release("a1");
    w.m.release("a1");
    w.m.release("nobody");
    try testing.expectEqual(1, try w.alive());
    try testing.expect(w.registry.find("mcp__db__query") != null);
    w.m.release("a2");
    try testing.expect(w.registry.find("mcp__db__query") == null);
    w.settle(3000);
    try testing.expectEqual(0, try w.alive());
    // It starts again when somebody needs it.
    try one.acquire("a1", &.{s});
    w.t.rt.pumpUntil(&one.done);
    try testing.expectEqual(1, one.tools.len);
    try testing.expectEqual(2, try w.started());
    try w.deinit();
}

test "mcp manager: each agent is told on its own" {
    var w: World = undefined;
    try w.init();
    w.m.o.lazy = true;
    const a = w.arena.allocator();
    try w.m.configure(&.{try w.server("db", "0", "query")});
    var ready = false;
    try w.m.start(5000, .{ .ctx = &ready, .func = struct {
        fn on(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
            @as(*bool, @ptrCast(ctx.?)).* = true;
        }
    }.on });
    w.t.rt.pumpUntil(&ready);
    _ = try w.m.sync();
    var one: Agent = .{ .w = &w };
    try one.acquire("a1", &.{try w.server("own", "0", "look")});
    w.t.rt.pumpUntil(&one.done);
    const main: *c.ToolView = try .mainView(a, &w.registry, .{});
    const child = try main.derive(&w.registry, a, .{ .add = one.tools });
    const bare = try main.derive(&w.registry, a, .{ .allow = &.{} });

    const has = struct {
        fn has(list: []const []const u8, text: []const u8) bool {
            for (list) |x| if (std.mem.find(u8, x, text) != null) return true;
            return false;
        }
    }.has;
    const first = try w.m.reminders(a, null, main);
    try testing.expect(has(first, "mcp__db__query") and !has(first, "mcp__own__look"));
    const own = try w.m.reminders(a, "a1", child);
    try testing.expect(has(own, "mcp__db__query"));
    // Those of its own server are declared, so there is nothing to tell.
    try testing.expect(!has(own, "mcp__own__look") and !w.registry.find("mcp__own__look").?.deferred);
    // Neither the main conversation nor another agent changes that.
    try testing.expectEqual(0, (try w.m.reminders(a, null, main)).len);
    try testing.expectEqual(0, (try w.m.reminders(a, "a1", child)).len);
    try testing.expectEqual(0, (try w.m.reminders(a, "a2", bare)).len);
    w.m.forget("a1");
    try testing.expectEqual(0, (try w.m.reminders(a, null, main)).len);
    try testing.expect(has(try w.m.reminders(a, "a1", child), "mcp__db__query"));
    w.m.dropAgent("a1");
    w.m.dropAgent("a1");
    w.m.release("a1");
    try w.deinit();
}

test "mcp manager: names, failures and the session" {
    var w: World = undefined;
    try w.init();
    const a = w.arena.allocator();
    const db = try w.server("db", "0", "query");
    try w.m.configure(&.{ db, try w.server("d b", "0", "x"), try w.server("d_b", "0", "y") });
    var ready = false;
    try w.m.start(5000, .{ .ctx = &ready, .func = struct {
        fn on(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
            const flag: *bool = @ptrCast(ctx.?);
            flag.* = true;
        }
    }.on });
    w.t.rt.pumpUntil(&ready);
    _ = try w.m.sync();
    try testing.expectEqual(2, (try w.m.statuses(a)).len);

    var one: Agent = .{ .w = &w };
    try one.acquire("a1", &.{ db, try w.server("d.b", "0", "other"), .{ .name = "gone", .scope = .user, .source = "", .command = "/no/such" }, try w.server("own", "0", "z") });
    w.t.rt.pumpUntil(&one.done);
    try testing.expectEqualStrings("db", one.shared[0]);
    try testing.expectEqual(1, one.tools.len);
    try testing.expectEqualStrings("mcp__own__z", one.tools[0]);
    try testing.expectEqualStrings("d.b: MCP server name \"d.b\" is already used with a different configuration;gone: spawn /no/such ENOENT;", one.failures.items);
    try testing.expect(!w.registry.find("mcp__db__query").?.private);

    // The session gives a server up that an agent still has.
    const Set = struct {
        done: bool = false,
        removed: usize = 0,
        fn on(ctx: *anyopaque, _: *c.Runtime, r: *const Manager.SetServers) void {
            const x: *@This() = @ptrCast(@alignCast(ctx));
            x.done = true;
            x.removed = r.removed.len;
        }
    };
    var set: Set = .{};
    var dynamic = try w.server("dyn", "0", "t");
    dynamic.scope = .dynamic;
    try w.m.setDynamic(&.{dynamic}, &.{}, .{ .ctx = &set, .func = Set.on });
    w.t.rt.pumpUntil(&set.done);
    var two: Agent = .{ .w = &w };
    try two.acquire("a2", &.{dynamic});
    w.t.rt.pumpUntil(&two.done);
    try testing.expectEqualStrings("dyn", two.shared[0]);
    set.done = false;
    try w.m.setDynamic(&.{}, &.{}, .{ .ctx = &set, .func = Set.on });
    w.t.rt.pumpUntil(&set.done);
    try testing.expectEqual(1, set.removed);
    _ = try w.m.sync();
    const now = try w.m.acquired("a2", a);
    try testing.expectEqualStrings("mcp__dyn__t", now.tool_names[0]);
    try testing.expect(w.registry.find("mcp__dyn__t").?.private);
    try w.deinit();
}

test "mcp manager: giving up while waiting" {
    var w: World = undefined;
    try w.init();
    const slow = try w.server("slow", "1", "x");
    var one: Agent = .{ .w = &w };
    var two: Agent = .{ .w = &w };
    try one.acquire("a1", &.{slow});
    try two.acquire("a2", &.{slow});
    w.settle(200);
    const before = util.monoMs(testing.io);
    w.m.release("a1");
    w.t.rt.pumpUntil(&one.done);
    try testing.expect(util.monoMs(testing.io) - before < 300);
    try testing.expectEqualStrings("slow: cancelled;", one.failures.items);
    // The other one still gets it.
    w.t.rt.pumpUntil(&two.done);
    try testing.expectEqual(1, two.tools.len);
    try testing.expectEqual(1, one.times);
    try testing.expectEqual(1, try w.started());
    w.m.release("a2");

    var alone: Agent = .{ .w = &w };
    try alone.acquire("a3", &.{try w.server("slow2", "5", "x")});
    w.settle(200);
    w.m.release("a3");
    w.settle(4500);
    try testing.expectEqual(1, alone.times);
    try testing.expectEqualStrings("slow2: cancelled;", alone.failures.items);
    try testing.expectEqual(0, try w.alive());
    try w.deinit();
}

test "mcp manager: shared server list_changed still marks sync dirty" {
    var w: World = undefined;
    try w.init();
    errdefer w.deinit() catch {};
    const db = try w.server("db", "0", "query");
    try w.m.configure(&.{db});
    var ready = false;
    try w.m.start(5000, .{ .ctx = &ready, .func = struct {
        fn on(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
            @as(*bool, @ptrCast(ctx.?)).* = true;
        }
    }.on });
    w.t.rt.pumpUntil(&ready);
    try testing.expect(try w.m.sync());

    var agent: Agent = .{ .w = &w };
    try agent.acquire("a1", &.{db});
    w.t.rt.pumpUntil(&agent.done);
    // Server is now shared by session and agent a1; onChanged publishes immediately,
    // and sync() must still report a change so Session.refresh() rebuilds scope.tools.
    const entry = w.m.find("db").?;
    entry.client.events.changed(entry.client.events.ptr, entry.client);
    try testing.expect(try w.m.sync());
    w.m.release("a1");
    try w.deinit();
}
