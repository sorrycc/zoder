//! Tests of agents that a call waits for: real tools, a real permission engine
//! and transcripts on disk, with recorded answers of the model. What the host
//! and the model see is compared with QC in `tests/parity`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const Scope = @import("../runtime/Scope.zig");
const Turn = @import("../runtime/Turn.zig");
const Tasks = @import("../runtime/tasks.zig");
const Inbox = @import("../runtime/inbox.zig");
const Engine = @import("../permission/Engine.zig");
const Executor = @import("../tools/executor.zig").Executor;
const ToolHost = @import("../tools/Host.zig");
const HookEngine = @import("../hooks/Engine.zig");
const McpManager = @import("../mcp/Manager.zig");
const Catalog = @import("../skills/Catalog.zig");
const MemoryLog = @import("../session/memory.zig").MemoryLog;
const Sidechain = @import("../session/store.zig").Sidechain;
const FakeProvider = @import("../model/fake.zig").FakeProvider;
const SystemTmp = @import("../test_util.zig").SystemTmp;
const task_record = @import("task_record.zig");
const Registry = @import("registry.zig");
const Agents = @import("subagent.zig").Agents;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const World = struct {
    t: c.Runtime.Testing,
    arena: std.heap.ArenaAllocator,
    tmp: SystemTmp,
    fake: FakeProvider,
    tools: c.Registry,
    host: ToolHost = undefined,
    bash: @import("../tools/bash.zig").Bash = undefined,
    inbox: Inbox,
    tasks: Tasks = undefined,
    hooks: HookEngine = undefined,
    executor: Executor = undefined,
    engine: *Engine = undefined,
    mcp: *McpManager = undefined,
    skills: *Catalog = undefined,
    registry: *Registry = undefined,
    svc: c.Services = undefined,
    agents: Agents = undefined,
    scope: *c.Scope = undefined,
    log: MemoryLog = undefined,
    done: bool = false,
    outcome: c.Outcome = .err,
    /// Kinds of frames, with the call they belong to.
    frames: std.ArrayList(u8) = .empty,
    warnings: std.ArrayList(u8) = .empty,
    used: types.UsageByModel = .{},

    fn init(w: *World, main: []const u8) !void {
        w.* = .{ .t = try .init(), .arena = .init(testing.allocator), .tmp = try .init(), .fake = undefined, .tools = .init(testing.allocator), .inbox = .init(testing.allocator) };
        const a = w.arena.allocator();
        const rt = w.t.rt;
        const root = w.tmp.path();
        for ([_][]const u8{ "ws", "home" }) |d| try w.tmp.dir.createDirPath(testing.io, d);
        for ([_][2][]const u8{ .{ "PATH", "/usr/bin:/bin" }, .{ "HOME", root }, .{ "SHELL", "/bin/bash" } }) |x| try w.t.env.put(x[0], x[1]);
        const ws = try std.fs.path.join(a, &.{ root, "ws" });
        const data: @import("../config/paths.zig").DataPaths = .{ .root = try std.fs.path.join(a, &.{ root, "data" }), .project = try std.fs.path.join(a, &.{ root, "data/projects/p" }) };
        w.fake = try .init(a, main, null, null);
        w.host = .{ .rt = rt, .data = data, .home = root, .config_dir_name = ".qoder" };
        w.tasks = .{ .rt = rt, .output = .{ .ptr = w, .emit = emit }, .inbox = &w.inbox };
        w.bash = .{ .host = &w.host, .tasks = &w.tasks, .env = .{} };
        w.hooks = .{ .rt = rt };
        w.engine = try .init(rt, .{ .settings = .{ .merged = json.emptyObject(), .layers = .initFill(json.emptyObject()), .warnings = &.{} }, .home = root, .data = data, .config_dir_name = ".qoder", .mode = .bypass_permissions });
        w.host.engine = w.engine;
        w.executor = .{ .registry = &w.tools, .hooks = w.hooks.hooks(), .engine = w.engine, .data = data };
        w.mcp = try .init(rt, .{ .registry = &w.tools, .client = .{ .rt = rt, .cwd = "/", .roots = &.{} }, .host = .{ .registry = &w.tools } });
        w.skills = try .load(testing.allocator, testing.io, .{ .cwd = "/no", .config_dir_name = ".q", .user_root = "/no", .home = "/no", .project = false, .user = false });
        w.registry = try .init(testing.allocator, .{});
        w.svc = .{ .provider = w.fake.provider(), .registry = &w.tools, .tools = w.executor.runner(), .hooks = w.hooks.hooks(), .output = .{ .ptr = w, .emit = emit } };
        w.agents = .{
            .rt = rt,
            .svc = &w.svc,
            .registry = w.registry,
            .tools = &w.tools,
            .tasks = &w.tasks,
            .engine = w.engine,
            .executor = &w.executor,
            .skills = w.skills,
            .mcp = w.mcp,
            .catalog = .{},
            .env = w.t.env,
            .data = data,
            .recorder = .{ .rt = rt, .data = data, .session_id = "s" },
            .home = root,
            .version = "0",
            .limits = .{},
            .instruction_files = .{ .user_root = root, .cwd = ws },
            .warn = .{ .ptr = w, .func = warn },
            .used = .{ .ptr = w, .func = count },
        };
        try w.tools.setOwned(.builtin, &.{ try w.agents.tool(a), try w.bash.tool(a), try @import("../tools/write.zig").tool(a, &w.host) });
        w.scope = try Scope.create(rt, .{ .session_id = "s", .model_key = "fake/fake", .cwd = ws, .tools = try c.ToolView.mainView(a, &w.tools, .{}) });
        w.log = .init(rt);
    }

    fn deinit(w: *World) !void {
        w.t.rt.root_cancel.set();
        while (w.t.rt.busy()) w.t.rt.pumpOnce();
        // Nothing may be left of any agent.
        try testing.expect(w.tasks.slots == 0 and w.tasks.running() == 0 and w.inbox.items.items.len == 0);
        try testing.expect(w.registry.agents.count() == 0 and w.mcp.agents.count() == 0);
        try testing.expectEqual(1, w.scope.refs);
        w.log.deinit();
        w.scope.release();
        w.agents.deinit();
        w.registry.destroy();
        w.skills.destroy();
        w.mcp.deinit();
        w.tasks.deinit();
        w.inbox.deinit();
        w.hooks.deinit();
        w.engine.deinit();
        w.tools.deinit();
        w.tmp.deinit();
        w.arena.deinit();
        w.t.deinit();
    }

    fn cast(ptr: *anyopaque) *World {
        return @ptrCast(@alignCast(ptr));
    }

    fn warn(ptr: *anyopaque, text: []const u8) void {
        cast(ptr).warnings.print(cast(ptr).arena.allocator(), "{s}\n", .{text}) catch {};
    }

    fn count(ptr: *anyopaque, u: *const types.UsageByModel) void {
        for (u.entries.items) |e| cast(ptr).used.add(cast(ptr).arena.allocator(), e.model, e.usage) catch {};
    }

    fn emit(ptr: *anyopaque, scope: *const c.Scope, f: c.Frame) void {
        const w = cast(ptr);
        const name = switch (f) {
            .system => |v| json.str(v, "subtype"),
            else => @tagName(f),
        };
        w.frames.print(w.arena.allocator(), "{s}{s} ", .{ if (scope.agent_id != null) "." else "", name }) catch {};
        if (f == .system and std.mem.eql(u8, name, "task_notification")) w.frames.print(w.arena.allocator(), "({s}) ", .{json.str(f.system, "status")}) catch {};
    }

    fn start(w: *World) !void {
        try Turn.start(w.t.rt, &w.svc, w.scope, w.log.log(), .{
            .user = &.{.{ .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "hi" } }} } }},
            .on_done = .{ .ctx = w, .func = turnDone },
        });
    }

    fn turnDone(ctx: *anyopaque, _: *c.Runtime, r: *const c.TurnResult) void {
        cast(ctx).done = true;
        cast(ctx).outcome = r.outcome;
    }

    fn run(w: *World) !void {
        try w.start();
        w.t.rt.pumpUntil(&w.done);
    }

    /// Waits until a file appears.
    fn wait(w: *World, name: []const u8) !void {
        const path = try std.fs.path.join(w.arena.allocator(), &.{ w.scope.cwd, name });
        const end = util.monoMs(testing.io) + 10_000;
        while (!util.exists(testing.io, path)) {
            if (util.monoMs(testing.io) > end) return error.TooLate;
            const id = try w.t.rt.after(10, .{});
            w.t.rt.pumpOnce();
            w.t.rt.cancelTimer(id);
        }
    }

    const Result = struct { text: []const u8, is_error: bool };

    /// The results of the first batch of calls, in order.
    fn results(w: *World) ![]const Result {
        const a = w.arena.allocator();
        const l = w.log.log();
        var out: std.ArrayList(Result) = .empty;
        for (try l.vtable.messages(l.ptr, a, null)) |m| for (m.blocks) |b| if (b == .tool_result) try out.append(a, .{ .text = b.tool_result.content.string, .is_error = b.tool_result.is_error });
        return out.items;
    }
};

inline fn answer(comptime parts: []const u8) []const u8 {
    return "{\"method\":\"generateContentStream\",\"response\":[{\"candidates\":[{\"content\":{\"parts\":[" ++ parts ++ "]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":10,\"candidatesTokenCount\":2}}]}\n";
}
inline fn say(comptime text: []const u8) []const u8 {
    return answer("{\"text\":\"" ++ text ++ "\"}");
}
inline fn use(comptime name: []const u8, comptime args: []const u8) []const u8 {
    return "{\"functionCall\":{\"name\":\"" ++ name ++ "\",\"args\":" ++ args ++ "}}";
}
inline fn agent(comptime prompt: []const u8, comptime more: []const u8) []const u8 {
    return use("Agent", "{\"description\":\"d\",\"prompt\":\"" ++ prompt ++ "\"" ++ more ++ "}");
}
const wait_for_it = ",\"run_in_background\":false";

test "subagent: agents run at once, and their results keep the order" {
    var w: World = undefined;
    try w.init(answer(agent("one", wait_for_it) ++ "," ++ agent("two", wait_for_it) ++ "," ++ agent("three", wait_for_it)) ++ say("done"));
    const a = w.arena.allocator();
    // Each waits for the file of the next, so they can only end from the back.
    try w.fake.route(a, "one", answer(use("Bash", "{\"command\":\"until [ -e 2 ]; do sleep 0.02; done; touch 1\"}")) ++ say("first"));
    try w.fake.route(a, "two", answer(use("Bash", "{\"command\":\"until [ -e 3 ]; do sleep 0.02; done; touch 2\"}")) ++ say("second"));
    try w.fake.route(a, "three", answer(use("Bash", "{\"command\":\"touch 3\"}")) ++ say("third"));
    try w.run();
    const got = try w.results();
    for (got, [_][]const u8{ "first", "second", "third" }) |r, want| try testing.expect(!r.is_error and std.mem.eql(u8, r.text, want));
    try testing.expectEqual(3, got.len);
    // Two requests of each.
    try testing.expectEqual(60, w.used.total().input);
    try testing.expectEqual(20, w.scope.usage.total().input);
    try w.deinit();
}

test "subagent: what stays on disk" {
    var w: World = undefined;
    try w.init(answer(agent("look", wait_for_it)) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "look", say("found"));
    try w.run();
    const data = w.agents.data.?;
    var dir = try std.Io.Dir.cwd().openDir(testing.io, try data.subagents(a, "s"), .{ .iterate = true });
    defer dir.close(testing.io);
    var files: usize = 0;
    var it = dir.iterate();
    while (try it.next(testing.io)) |e| {
        files += 1;
        if (!std.mem.startsWith(u8, e.name, "task-")) continue;
        const r = (try task_record.read(a, testing.io, data, "s", e.name["task-".len .. e.name.len - ".json".len])).?;
        try testing.expect(r.status == .completed and r.completed_ms != null);
        try testing.expectEqualStrings("found", r.result.?);
        try testing.expectEqualStrings("general-purpose", (try task_record.readMeta(a, testing.io, data, "s", r.agent_id)).?.agent_type);
        const side = (try Sidechain.load(a, testing.io, data, "s", r.agent_id)).?;
        try testing.expectEqual(2, side.entries.len);
        const blocks = side.entries[0].message.blocks;
        try testing.expectEqualStrings("look", blocks[blocks.len - 1].text.text);
        // The output file leads to it.
        try testing.expect(util.readFile(a, testing.io, r.output_path, 1 << 20) != null);
    }
    try testing.expectEqual(3, files);
    try w.deinit();
}

test "subagent: canceling the parent ends its agents" {
    var w: World = undefined;
    try w.init(answer(agent("one", wait_for_it) ++ "," ++ agent("two", wait_for_it)) ++ say("never"));
    const a = w.arena.allocator();
    for ([_][]const u8{ "one", "two" }) |name| try w.fake.route(a, name, answer(use("Bash", "{\"command\":\"touch started; sleep 100\"}")) ++ say("never"));
    try w.start();
    try w.wait("started");
    const begin = util.monoMs(testing.io);
    w.scope.cancel.set();
    w.t.rt.pumpUntil(&w.done);
    try testing.expect(w.outcome == .aborted and util.monoMs(testing.io) - begin < 5_000);
    for (try w.results()) |r| try testing.expect(r.is_error and std.mem.eql(u8, r.text, "[Request interrupted by user for tool use]"));
    try testing.expectEqual(2, std.mem.count(u8, w.frames.items, "task_notification (stopped)"));
    try testing.expect(std.mem.find(u8, w.frames.items, "task_updated") == null);
    try w.deinit();
}

test "subagent: one that is stopped alone leaves its parent running" {
    var w: World = undefined;
    try w.init(answer(agent("one", wait_for_it)) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", answer(use("Bash", "{\"command\":\"touch started; sleep 100\"}")) ++ say("never"));
    try w.start();
    try w.wait("started");
    _ = try w.tasks.stop("general-purpose", null, .sdk_stop);
    w.t.rt.pumpUntil(&w.done);
    try testing.expect(w.outcome == .end_turn);
    const got = try w.results();
    try testing.expect(got.len == 1 and got[0].is_error);
    try testing.expectEqualStrings("Agent did not complete its task (ABORTED).\n\nOperation cancelled by user", got[0].text);
    try testing.expectEqual(1, std.mem.count(u8, w.frames.items, "task_notification"));
    try w.deinit();
}

test "subagent: a time limit" {
    var w: World = undefined;
    try w.init(answer(agent("one", wait_for_it)) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", answer(use("Bash", "{\"command\":\"sleep 100\"}")) ++ say("never"));
    @constCast(w.registry.get("general-purpose").?).timeout_minutes = 0;
    try w.run();
    const got = try w.results();
    try testing.expect(w.outcome == .end_turn and got[0].is_error);
    try testing.expectEqualStrings("Agent did not complete its task (TIMEOUT).\n\nAgent timed out.", got[0].text);
    try w.deinit();
}

test "subagent: its background commands end with it" {
    var w: World = undefined;
    try w.init(answer(agent("one", wait_for_it)) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", answer(use("Bash", "{\"command\":\"echo $$ > pid; sleep 100\",\"run_in_background\":true}")) ++ answer(use("Bash", "{\"command\":\"until [ -s pid ]; do sleep 0.02; done\"}")) ++ say("found"));
    try w.run();
    try testing.expectEqualStrings("found", (try w.results())[0].text);
    const text = util.readFile(a, testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "pid" }), 100).?;
    const pid = try std.fmt.parseInt(std.c.pid_t, util.trimSpace(text), 10);
    try testing.expect(std.c.kill(pid, @fromBackingInt(0)) != 0);
    try w.deinit();
}

test "subagent: what does not work yet is told" {
    var w: World = undefined;
    try w.init(answer(agent("one", "") ++ "," ++ agent("two", wait_for_it ++ ",\"isolation\":\"worktree\"")) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", say("found"));
    try w.fake.route(a, "two", answer(use("Write", "{\"file_path\":\"shared\",\"content\":\"x\"}")) ++ say("wrong"));
    try w.run();
    const got = try w.results();
    try testing.expect(std.mem.startsWith(u8, got[0].text, "found\n\nNote: agents cannot run in the background yet"));
    // It must not work in the directory of its parent instead.
    try testing.expect(!got[1].is_error and std.mem.startsWith(u8, got[1].text, "Agent 'general-purpose' failed. Error: Agents in a worktree"));
    try testing.expect(!util.exists(testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "shared" })));
    try testing.expectEqualStrings("Agents cannot run in the background yet; they run in the foreground.\n", w.warnings.items);
    try w.deinit();
}

test "subagent: a slot is free again when an agent ended" {
    var w: World = undefined;
    try w.init(answer(agent("one", wait_for_it) ++ "," ++ agent("two", wait_for_it)) ++ answer(agent("two", wait_for_it)) ++ say("done"));
    const a = w.arena.allocator();
    w.agents.limits.concurrent = 1;
    try w.fake.route(a, "one", say("1"));
    try w.fake.route(a, "two", say("2"));
    try w.run();
    const got = try w.results();
    try testing.expectEqual(3, got.len);
    try testing.expectEqualStrings("1", got[0].text);
    try testing.expect(got[1].is_error and std.mem.startsWith(u8, got[1].text, "Error: Concurrent subagent limit reached. You can run 1 subagents at once."));
    try testing.expectEqualStrings("2", got[2].text);
    try w.deinit();
}

test "subagent: permission rules see the type that runs" {
    var w: World = undefined;
    try w.init(say("done"));
    const a = w.arena.allocator();
    const tool = try w.agents.tool(a);
    for ([_][2][]const u8{ .{ "general_purpose", "general-purpose" }, .{ " EXPLORE ", "Explore" }, .{ "nope", "nope" } }) |x| {
        var call: c.ToolCall = undefined;
        call.arena = a;
        call.input = try json.object(a, .{ .subagent_type = x[0] });
        try testing.expectEqualStrings(x[1], tool.vtable.permission_target(tool.ptr, &call).kind.content);
    }
    try w.deinit();
}
