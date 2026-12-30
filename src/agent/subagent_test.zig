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
const Background = @import("background.zig");
const wind_down = @import("wind_down.zig");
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
    skill_body: @import("../skills/body.zig").Host = undefined,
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
    background: Background = undefined,
    /// What the main conversation was told.
    told: std.ArrayList([]const u8) = .empty,
    /// Written to the first agent as soon as its last answer is there.
    late: ?[]const u8 = null,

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
        w.skill_body = .{ .rt = rt, .engine = null, .bash = &w.bash, .config_dir_name = ".qoder", .user_root = root };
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
            .hooks = &w.hooks,
            .skill_body = &w.skill_body,
            .homes = .{ .rt = rt, .host = .{ .io = testing.io, .env = w.t.env, .data_root = data.root, .config_dir_name = ".qoder" }, .hooks = &w.hooks, .warn = .{ .ptr = &w.agents, .func = Agents.warnText } },
            .server_env = .{ .all = w.t.env, .project = w.t.env },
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
        w.background.init(&w.agents, w.scope);
        w.tasks.main_input = .{ .ptr = w, .push = push };
    }

    fn push(ptr: *anyopaque, i: c.Item) error{ OutOfMemory, Full }!void {
        const w = cast(ptr);
        try w.told.append(w.arena.allocator(), try w.arena.allocator().dupe(u8, i.text));
    }

    /// Until nothing runs and nobody is about to go on.
    fn settle(w: *World) !void {
        const end = util.monoMs(testing.io) + 20_000;
        while (!w.done or w.tasks.running() > 0 or w.background.busy() or w.agents.homes.busy()) {
            if (util.monoMs(testing.io) > end) return error.TooLate;
            const id = try w.t.rt.after(20, .{});
            w.t.rt.pumpOnce();
            w.t.rt.cancelTimer(id);
        }
    }

    /// The conversation of the only agent, in one text per message.
    fn conversation(w: *World) ![]const []const u8 {
        const a = w.arena.allocator();
        const id = w.tasks.recipient("general-purpose").one.agent.?.agent_id;
        const side = (try Sidechain.load(a, testing.io, w.agents.data.?, "s", id)).?;
        const out = try a.alloc([]const u8, side.entries.len);
        for (out, side.entries) |*to, e| {
            const last = e.message.blocks[e.message.blocks.len - 1];
            to.* = if (last == .text) last.text.text else @tagName(last);
        }
        const text = util.readFile(a, testing.io, try Sidechain.file(a, w.agents.data.?, "s", id), 1 << 20).?;
        try testing.expectEqual(1, std.mem.count(u8, text, "\"parentUuid\":null"));
        return out;
    }

    fn deinit(w: *World) !void {
        w.t.rt.root_cancel.set();
        while (w.t.rt.busy()) w.t.rt.pumpOnce();
        // Nothing may be left of any agent.
        try testing.expect(w.tasks.slots == 0 and w.tasks.running() == 0 and w.inbox.items.items.len == 0);
        try testing.expect(w.registry.agents.count() == 0 and w.mcp.agents.count() == 0 and w.mcp.holds == 0);
        w.background.close();
        w.background.deinit();
        w.bash.deinit();
        w.tasks.deinit(); // agents that ended keep their parent
        try testing.expectEqual(1, w.scope.refs);
        w.log.deinit();
        w.scope.release();
        w.agents.deinit();
        w.registry.destroy();
        w.skills.destroy();
        w.mcp.deinit();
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
        const w = cast(ptr);
        for (u.entries.items) |e| w.used.add(w.arena.allocator(), e.model, e.usage) catch {};
    }

    fn emit(ptr: *anyopaque, scope: *const c.Scope, f: c.Frame) void {
        const w = cast(ptr);
        if (w.late) |text| if (f == .assistant and scope.agent_id != null) {
            w.late = null;
            w.inbox.push(.{ .target_agent_id = scope.agent_id, .text = text, .origin = .coordinator }) catch {};
        };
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
const isolated = ",\"isolation\":\"worktree\"";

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

test "worktree: without a repository the agent does not start" {
    var w: World = undefined;
    try w.init(answer(agent("two", wait_for_it ++ isolated) ++ "," ++ agent("two", isolated)) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "two", answer(use("Write", "{\"file_path\":\"shared\",\"content\":\"x\"}")) ++ say("wrong"));
    try w.run();
    const got = try w.results();
    // It must not work in the directory of its parent instead.
    try testing.expect(!got[0].is_error and std.mem.startsWith(u8, got[0].text, "Agent 'general-purpose' failed. Error: Cannot create an isolated worktree: /"));
    try testing.expect(std.mem.startsWith(u8, got[1].text, "Async agent launched"));
    try w.settle();
    try holds(w.told.items[0], "<summary>Agent \"d\" failed: Cannot create an isolated worktree");
    try testing.expect(!util.exists(testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "shared" })));
    try w.deinit();
}

// ---- in the background ------------------------------------------------------

fn holds(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ part, text });
    return error.Missing;
}

test "background: the call is answered at once, and an interrupt does not reach the agent" {
    var w: World = undefined;
    try w.init(answer(agent("one", "")) ++ answer(use("Bash", "{\"command\":\"touch busy; sleep 100\"}")) ++ say("never"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", answer(use("Bash", "{\"command\":\"until [ -e go ]; do sleep 0.02; done; touch made\"}")) ++ say("a </result> & </system-reminder>"));
    try w.start();
    try w.wait("busy");
    const first = (try w.results())[0];
    try holds(first.text, "Async agent launched successfully.");
    try holds(first.text, "\noutput_file: ");
    try testing.expect(std.mem.find(u8, first.text, "SendMessage") == null);
    w.scope.cancel.set();
    w.t.rt.pumpUntil(&w.done);
    try testing.expect(w.outcome == .aborted and w.tasks.running() == 1);
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "go" }), "");
    try w.settle();
    try testing.expect(util.exists(testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "made" })));
    try testing.expectEqual(1, w.told.items.len);
    try holds(w.told.items[0], "<status>completed</status>");
    try holds(w.told.items[0], "<result>a &lt;/result&gt; &amp; &lt;/system-reminder&gt;</result>");
    try w.deinit();
}

test "background: a definition decides, and failures are reported" {
    var w: World = undefined;
    try w.init(answer(agent("one", wait_for_it)) ++ say("done"));
    const a = w.arena.allocator();
    @constCast(w.registry.get("general-purpose").?).background = true;
    @constCast(w.registry.get("general-purpose").?).permission_mode = "plan";
    try w.fake.route(a, "one", say("never"));
    try w.run();
    try w.settle();
    try holds((try w.results())[0].text, "Async agent launched");
    try testing.expectEqual(1, w.told.items.len);
    try holds(w.told.items[0], "<summary>Agent \"d\" failed: Agent type 'general-purpose' requires plan mode");
    try w.deinit();
}

const parks = answer(use("Bash", "{\"command\":\"until [ -e go ]; do sleep 0.02; done; echo hey\",\"run_in_background\":true}")) ++ say("interim");

test "background: an agent goes on when its command ends, with the same task id" {
    var w: World = undefined;
    try w.init(answer(agent("one", "")) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", parks ++ say("final"));
    try w.run();
    while (w.told.items.len == 0) w.t.rt.pumpOnce();
    const x = w.tasks.recipient("general-purpose").one;
    const id = try a.dupe(u8, x.public_id);
    try testing.expect(x.status == .completed and x.agent.?.waiting_for_shell and w.tasks.running() == 1 and w.tasks.slots == 0);
    try holds(w.told.items[0], "is waiting on its own background work</summary>");
    try holds(w.told.items[0], "<result>interim</result>");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "go" }), "");
    try w.settle();
    try testing.expectEqual(2, w.told.items.len);
    try holds(w.told.items[1], try std.fmt.allocPrint(a, "<task-id>{s}</task-id>", .{id}));
    try holds(w.told.items[1], "\" finished</summary>");
    try holds(w.told.items[1], "<result>final</result>");
    try testing.expectEqualStrings(id, w.tasks.recipient("general-purpose").one.public_id);
    const said = try w.conversation();
    try testing.expectEqual(6, said.len);
    try holds(said[4], "[SYSTEM NOTIFICATION - NOT USER INPUT]");
    try testing.expect(w.inbox.items.items.len == 0);
    try w.deinit();
}

test "background: stopping an agent that waits for its command" {
    var w: World = undefined;
    try w.init(answer(agent("one", "")) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", parks ++ say("never"));
    try w.run();
    while (w.told.items.len == 0) w.t.rt.pumpOnce();
    const x = try w.tasks.stop("general-purpose", null, .task_stop);
    try w.settle();
    try testing.expect(x.status == .killed and w.told.items.len == 1);
    // Its command and the agent, once each.
    try testing.expectEqual(2, std.mem.count(u8, w.frames.items, "task_notification (stopped)"));
    var flushed = false;
    try w.agents.recorder.barrier(.{ .ctx = &flushed, .func = struct {
        fn on(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
            @as(*bool, @ptrCast(ctx.?)).* = true;
        }
    }.on });
    w.t.rt.pumpUntil(&flushed);
    try testing.expect((try task_record.read(a, testing.io, w.agents.data.?, "s", x.public_id)).?.status == .cancelled);
    try w.deinit();
}

test "background: stopping an agent while its command wakes it" {
    var w: World = undefined;
    try w.init(answer(agent("one", "")) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", parks ++ say("never"));
    try w.run();
    while (w.told.items.len == 0) w.t.rt.pumpOnce();
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "go" }), "");
    while (w.background.starting.count() == 0) w.t.rt.pumpOnce();
    const x = try w.tasks.stop("general-purpose", null, .task_stop);
    try w.settle();
    try testing.expect(x.status == .killed and w.told.items.len == 1 and w.warnings.items.len == 0);
    try testing.expectEqual(1, std.mem.count(u8, w.frames.items, "task_notification (stopped)"));
    try w.deinit();
}

test "background: two messages start an agent once, as a new task" {
    for ([_]bool{ true, false }) |persistent| {
        var w: World = undefined;
        try w.init(answer(agent("one", "")) ++ say("done"));
        const a = w.arena.allocator();
        if (!persistent) {
            w.agents.data = null;
            w.agents.recorder.data = null;
        }
        try w.fake.route(a, "one", say("first") ++ say("second"));
        try w.run();
        try w.settle();
        const x = w.tasks.recipient("general-purpose").one;
        const id = try a.dupe(u8, x.public_id);
        const agent_id = try a.dupe(u8, x.agent.?.agent_id);
        const T = struct {
            resumed: usize = 0,
            joined: usize = 0,
            fn on(ctx: *anyopaque, _: *c.Runtime, r: Background.Answer) void {
                const t: *@This() = @ptrCast(@alignCast(ctx));
                switch (r) {
                    .resumed => t.resumed += 1,
                    .joined => t.joined += 1,
                    .failed => {},
                }
            }
        };
        var t: T = .{};
        // Also with every slot taken.
        w.tasks.slots = 20;
        for ([_][]const u8{ "m1", "m2" }) |m| try w.background.wake(Background.targetOf(x), m, .{ .ctx = &t, .func = T.on });
        try testing.expect(w.background.isStarting(agent_id));
        try w.settle();
        w.tasks.slots = 0;
        try testing.expect(t.resumed == 1 and t.joined == 1 and w.told.items.len == 2);
        try holds(w.told.items[1], "<result>second</result>");
        const now = w.tasks.recipient(agent_id).one;
        try testing.expect(!std.mem.eql(u8, id, now.public_id) and std.mem.eql(u8, now.agent.?.prompt, "m1\n\nm2"));
        if (persistent) {
            const said = try w.conversation();
            try testing.expect(said.len == 4 and std.mem.eql(u8, said[2], "m1\n\nm2"));
        }
        try w.deinit();
    }
}

test "background: messages of one turn arrive in their order" {
    var w: World = undefined;
    const send = struct {
        inline fn send(comptime text: []const u8) []const u8 {
            return use("SendMessage", "{\"to\":\"general-purpose\",\"summary\":\"s\",\"message\":\"" ++ text ++ "\"}");
        }
    }.send;
    try w.init(answer(agent("one", wait_for_it)) ++ answer(send("m1") ++ "," ++ send("m2") ++ "," ++ send("m3")) ++ say("done"));
    const a = w.arena.allocator();
    try w.tools.setOwned(.builtin, &.{ try w.agents.tool(a), try @import("send_message.zig").tool(a, &w.background) });
    w.scope.tools = try c.ToolView.mainView(a, &w.tools, .{});
    // The first is held up the longest, and the last does not get through.
    try w.hooks.add(&.{.{ .event = .PreToolUse, .source = .project, .matcher = "SendMessage", .name = "slow", .action = .{ .command = .{ .command = "in=$(cat); case $in in *m1*) sleep 0.4 ;; *m3*) exit 2 ;; esac" } } }});
    try w.fake.route(a, "one", say("first") ++ say("second"));
    try w.run();
    try w.settle();
    const got = try w.results();
    try testing.expectEqual(4, got.len);
    try holds(got[1].text, "resumed it in the background");
    try holds(got[2].text, "Message included in the background wake");
    try testing.expect(got[3].is_error);
    const prompt = w.tasks.recipient("general-purpose").one.agent.?.prompt;
    try testing.expect(std.mem.find(u8, prompt, "m1").? < std.mem.find(u8, prompt, "m2").?);
    try w.deinit();
}

test "background: a resumed agent works where it was, unless its type is denied" {
    var w: World = undefined;
    try w.init(answer(agent("one", "")) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", say("first") ++ answer(use("Bash", "{\"command\":\"touch here\"}")) ++ say("second"));
    try w.run();
    try w.settle();
    const ws = w.scope.cwd;
    try w.tmp.dir.createDirPath(testing.io, "ws/sub");
    w.scope.cwd = try std.fs.path.join(a, &.{ ws, "sub" }); // the main conversation moved on
    try w.background.wake(Background.targetOf(w.tasks.recipient("general-purpose").one), "m", null);
    try w.settle();
    try testing.expect(util.exists(testing.io, try std.fs.path.join(a, &.{ ws, "here" })));

    const T = struct {
        failed: bool = false,
        fn on(ctx: *anyopaque, _: *c.Runtime, r: Background.Answer) void {
            const t: *@This() = @ptrCast(@alignCast(ctx));
            t.failed = r == .failed and std.mem.find(u8, r.failed, "is disabled via disallowedTools") != null;
        }
    };
    var t: T = .{};
    var view = w.scope.tools.*;
    view.denied_agent_types = &.{"general-purpose"};
    w.scope.tools = &view;
    try w.background.wake(Background.targetOf(w.tasks.recipient("general-purpose").one), "m", .{ .ctx = &t, .func = T.on });
    try w.settle();
    try testing.expect(t.failed and w.told.items.len == 2);
    try w.deinit();
}

test "background: a message after the last request is not lost" {
    var w: World = undefined;
    try w.init(answer(agent("one", "")) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", say("first") ++ say("second"));
    w.late = "one more thing";
    w.agents.forward_text = true;
    try w.run();
    try w.settle();
    try testing.expectEqual(2, w.told.items.len);
    try holds(w.told.items[1], "<result>second</result>");
    try holds((try w.conversation())[2], "The coordinator sent a message while you were working:\none more thing\n");
    try w.deinit();
}

test "background: an agent that cannot go on is given up after three attempts" {
    var w: World = undefined;
    try w.init(answer(agent("one", "")) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", parks ++ say("never"));
    try w.run();
    while (w.told.items.len == 0) w.t.rt.pumpOnce();
    const gone = w.registry.active.fetchSwapRemove("general-purpose").?;
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "go" }), "");
    try w.settle();
    try testing.expect(w.told.items.len == 1 and !w.tasks.recipient("general-purpose").one.agent.?.waiting_for_shell);
    try holds(w.warnings.items, "is not available for local resume.");
    try testing.expectEqual(1, std.mem.count(u8, w.warnings.items, "\n"));
    try w.registry.active.put(testing.allocator, gone.key, gone.value);
    try w.deinit();
}

test "background: a command that reports while a message fails to wake the agent" {
    var w: World = undefined;
    try w.init(answer(agent("one", "")) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", parks ++ say("never"));
    try w.run();
    while (w.told.items.len == 0) w.t.rt.pumpOnce();
    const x = w.tasks.recipient("general-purpose").one;
    const agent_id = x.agent.?.agent_id;
    const gone = w.registry.active.fetchSwapRemove("general-purpose").?;
    // The report arrives while the message starts the agent.
    try w.background.wake(Background.targetOf(x), "m", null);
    try w.inbox.push(.{ .target_agent_id = agent_id, .text = "n", .origin = .{ .task_notification = .local_bash } });
    while (w.background.isStarting(agent_id)) w.t.rt.pumpOnce();
    try testing.expectEqual(1, w.background.retries.count()); // it tries again for the report
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "go" }), "");
    try w.settle();
    try testing.expect(!x.agent.?.waiting_for_shell);
    try w.registry.active.put(testing.allocator, gone.key, gone.value);
    try w.deinit();
}

test "background: agents take slots until they end" {
    var w: World = undefined;
    try w.init(answer(agent("one", "") ++ "," ++ agent("one", "") ++ "," ++ agent("one", "")) ++ say("done"));
    const a = w.arena.allocator();
    w.agents.limits.concurrent = 2;
    // Both that get a slot keep it until `go` is there.
    const waits = answer(use("Bash", "{\"command\":\"until [ -e go ]; do sleep 0.02; done\"}"));
    try w.fake.route(a, "one", waits ++ waits ++ say("x") ++ say("x"));
    try w.run();
    const got = try w.results();
    try testing.expect(!got[0].is_error and !got[1].is_error and got[2].is_error);
    try holds(got[2].text, "You can run 2 subagents at once.");
    try testing.expectEqual(2, w.tasks.slots);
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "go" }), "");
    try w.settle();
    try testing.expect(w.tasks.slots == 0 and w.told.items.len == 2);
    try w.deinit();
}

test "background: an agent outlives the one that started it" {
    var w: World = undefined;
    try w.init(answer(agent("one", wait_for_it)) ++ say("done"));
    const a = w.arena.allocator();
    w.agents.limits.depth = 2;
    try w.fake.route(a, "one", answer(agent("two", "")) ++ say("first"));
    try w.fake.route(a, "two", answer(use("Bash", "{\"command\":\"until [ -e go ]; do sleep 0.02; done\"}")) ++ answer(use("Bash", "{\"command\":\"touch made\"}")) ++ say("second"));
    try w.run();
    try testing.expectEqualStrings("first", (try w.results())[0].text);
    try testing.expectEqual(1, w.tasks.running());
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "go" }), "");
    try w.settle();
    try testing.expect(util.exists(testing.io, try std.fs.path.join(a, &.{ w.scope.cwd, "made" })));
    // Nobody is left who would read its report.
    try testing.expect(w.told.items.len == 0 and !w.tasks.hasUndelivered());
    try w.deinit();
}

test "wind down: agents are stopped when waiting takes too long" {
    var w: World = undefined;
    try w.init(answer(agent("one", "")) ++ say("done"));
    const a = w.arena.allocator();
    try w.fake.route(a, "one", answer(use("Bash", "{\"command\":\"touch started; sleep 100\"}")) ++ say("never"));
    try w.run();
    try w.wait("started");
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn next(_: *anyopaque) error{OutOfMemory}!void {
            unreachable;
        }
        fn lingers(_: *anyopaque, _: i64) bool {
            return false;
        }
    };
    const begin = util.monoMs(testing.io);
    try testing.expect(try wind_down.run(w.t.rt, &w.tasks, &w.background, &w.agents.recorder, .{ .ptr = &w, .waiting = T.no, .next = T.next, .hopeless = T.no, .over = T.no, .lingers = T.lingers }, 300));
    const took = util.monoMs(testing.io) - begin;
    try testing.expect(took >= 300 and took < 5_000);
    try testing.expect(w.told.items.len == 0 and w.tasks.running() == 0);
    try testing.expect(std.mem.endsWith(u8, w.frames.items, "background_tasks_changed task_updated task_notification (stopped) .user "));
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

// ---- many -------------------------------------------------------------------
// `zig build stress-subagents` runs this one. It takes too long for every day.

const stress_env = "ZODER_STRESS";
const stress_agents = 200;
const stress_at_once = 20;

/// File descriptors of this process.
fn openFiles() usize {
    var n: usize = 0;
    for (0..4096) |fd| n += @intFromBool(std.c.fcntl(@intCast(fd), std.c.F.GETFD) != -1);
    return n;
}

/// What the agents of the stress test do, by their number.
const Fate = enum { answers, uses_tools, parks, fails, breaks, stopped, stopped_early };

const Stress = struct {
    w: *World,
    random: std.Random,
    started: usize = 0,
    ended: usize = 0,
    most: usize = 0,
    /// When to stop which task.
    stops: std.ArrayList(struct { id: [17]u8, at: i64 }) = .empty,

    fn done(ctx: *anyopaque, _: *c.Runtime, _: *const @import("subagent.zig").Outcome) void {
        @as(*Stress, @ptrCast(@alignCast(ctx))).ended += 1;
    }

    fn launch(s: *Stress, fate: Fate) !void {
        const w = s.w;
        const a = w.arena.allocator();
        const slot = w.tasks.acquireAgentSlot(stress_at_once) orelse return error.TooMany;
        const n = s.started;
        const prompt = try std.fmt.allocPrint(a, "agent {d}", .{n});
        const root = w.tmp.path();
        const ms = s.random.uintLessThan(u32, 60);
        const quick = try std.fmt.allocPrint(a, "{{\"functionCall\":{{\"name\":\"Bash\",\"args\":{{\"command\":\"echo {s} >/dev/null; sleep 0.0{d:0>2}\"}}}}}}", .{ root, ms });
        const later = try std.fmt.allocPrint(a, "{{\"functionCall\":{{\"name\":\"Bash\",\"args\":{{\"command\":\"echo {s} >/dev/null; sleep 0.{d}\",\"run_in_background\":true}}}}}}", .{ root, 1 + ms % 4 });
        const never = try std.fmt.allocPrint(a, "{{\"functionCall\":{{\"name\":\"Bash\",\"args\":{{\"command\":\"until [ -e {s}/never ]; do sleep 0.05; done\"}}}}}}", .{root});
        const calls = struct {
            fn calls(x: Allocator, part: []const u8) ![]const u8 {
                return std.fmt.allocPrint(x, "{{\"method\":\"generateContentStream\",\"response\":[{{\"candidates\":[{{\"content\":{{\"parts\":[{s}]}},\"finishReason\":\"STOP\"}}],\"usageMetadata\":{{\"promptTokenCount\":10,\"candidatesTokenCount\":2}}}}]}}\n", .{part});
            }
        }.calls;
        try w.fake.route(a, prompt, switch (fate) {
            .answers => say("fine"),
            .uses_tools => try std.mem.concat(a, u8, &.{ try calls(a, quick), try calls(a, quick), say("fine") }),
            // It goes on when the command ends.
            .parks => try std.mem.concat(a, u8, &.{ try calls(a, later), say("interim"), say("final") }),
            .fails => "",
            .breaks => "{\"method\":\"other\"}\n",
            .stopped, .stopped_early => try calls(a, never),
        });
        const background = fate == .parks or s.random.boolean();
        try @import("subagent.zig").launch(&w.agents, .{
            .parent = w.scope,
            .definition = w.registry.get("general-purpose").?,
            .prompt = prompt,
            .description = prompt,
            .tool_use_id = null,
            .slot = slot,
            .background = background,
        }, if (background) null else .{ .ctx = s, .func = done });
        s.started += 1;
        if (background) s.ended += 1;
        if (fate == .stopped or fate == .stopped_early) {
            const x = w.tasks.list.items[w.tasks.list.items.len - 1].task.public_id;
            const wait: i64 = if (fate == .stopped) 100 + ms * 3 else ms / 20;
            try s.stops.append(a, .{ .id = x[0..17].*, .at = util.monoMs(testing.io) + wait });
        }
    }

    fn step(s: *Stress) !void {
        const w = s.w;
        const now = util.monoMs(testing.io);
        var i: usize = 0;
        while (i < s.stops.items.len) {
            const x = s.stops.items[i];
            if (x.at > now) {
                i += 1;
                continue;
            }
            _ = s.stops.swapRemove(i);
            _ = try w.tasks.stop(&x.id, null, .sdk_stop);
        }
        s.most = @max(s.most, w.tasks.slots);
        const id = try w.t.rt.after(5, .{});
        w.t.rt.pumpOnce();
        w.t.rt.cancelTimer(id);
    }

    fn run(s: *Stress, count: usize) !void {
        const w = s.w;
        const end = util.monoMs(testing.io) + 60_000;
        const goal = s.started + count;
        while (s.started < goal or s.stops.items.len > 0 or s.ended < s.started or w.tasks.running() > 0 or w.background.busy()) {
            if (util.monoMs(testing.io) > end) return error.TooLate;
            while (s.started < goal and w.tasks.slots < stress_at_once) try s.launch(s.random.enumValue(Fate));
            try s.step();
        }
    }
};

test "stress: many agents end in every way" {
    if (!testing.environ.containsUnemptyConstant(stress_env)) return error.SkipZigTest;
    var w: World = undefined;
    try w.init(say("unused"));
    w.done = true;
    const seed: u64 = @bitCast(util.nowNs(testing.io));
    errdefer std.debug.print("seed {d}\n", .{seed});
    var prng: std.Random.DefaultPrng = .init(seed);
    var s: Stress = .{ .w = &w, .random = prng.random() };
    // Whatever is opened once and stays is there afterwards.
    try s.run(stress_at_once);
    const files = openFiles();
    try s.run(stress_agents);
    try testing.expectEqual(stress_at_once, s.most);
    try testing.expectEqual(files, openFiles());
    var ends: [4]usize = @splat(0);
    for (w.tasks.list.items) |e| {
        try testing.expect(e.settled and e.task.status != .running);
        if (e.task.agent != null) ends[@backingInt(e.task.status)] += 1;
    }
    // Each kind has happened. Those that were woken are there twice.
    try testing.expect(ends[1] > 0 and ends[2] > 0 and ends[3] > 0 and ends[1] + ends[2] + ends[3] >= stress_agents);
    // Every command has this path in its text.
    const found = try std.process.run(w.arena.allocator(), testing.io, .{ .argv = &.{ "/usr/bin/pgrep", "-f", w.tmp.path() } });
    try testing.expectEqualStrings("", found.stdout);
    try w.deinit();
}

test "subagent: tools.exclude removes tools, Agent(type), and private MCP tools" {
    var w: World = undefined;
    try w.init(answer(agent("try-explore", ",\"subagent_type\":\"Explore\"")) ++ answer(agent("try-runner", ",\"subagent_type\":\"runner\",\"run_in_background\":false")) ++ say("done"));
    errdefer w.deinit() catch {};
    const a = w.arena.allocator();
    const root = w.tmp.path();
    const data: @import("../config/paths.zig").DataPaths = .{
        .root = try std.fs.path.join(a, &.{ root, "data" }),
        .project = try std.fs.path.join(a, &.{ root, "data/projects/p" }),
    };
    const settings: @import("../config/settings.zig").Settings = .{
        .merged = try json.parse(a, "{\"tools\":{\"exclude\":[\"Bash\",\"Agent(Explore)\",\"mcp__priv__*\"]}}"),
        .layers = .initFill(json.emptyObject()),
        .warnings = &.{},
    };
    const excluded_engine = try Engine.init(w.t.rt, .{
        .settings = settings,
        .home = root,
        .data = data,
        .config_dir_name = ".qoder",
        .mode = .bypass_permissions,
    });
    w.engine.deinit();
    w.engine = excluded_engine;
    w.host.engine = excluded_engine;
    w.executor.engine = excluded_engine;
    w.agents.engine = excluded_engine;

    try w.tools.setOwned(.builtin, &.{
        try w.agents.tool(a),
        try w.bash.tool(a),
        try @import("../tools/read.zig").tool(a, &w.host),
        try @import("../tools/write.zig").tool(a, &w.host),
    });
    // Register a private MCP-named tool to verify toolsFor filters private MCP tools too.
    const dummy_vtable: c.Tool.VTable = .{
        .traits = struct {
            fn f(_: *anyopaque, _: *const c.ToolCall) c.Traits {
                return .{ .read_only = false, .concurrency_safe = false };
            }
        }.f,
        .validate = struct {
            fn f(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
                return null;
            }
        }.f,
        .permission_target = struct {
            fn f(_: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
                return .{ .tool = call.name, .kind = .none };
            }
        }.f,
        .run = struct {
            fn f(_: *anyopaque, _: *c.ToolCall, _: c.ToolCont) void {}
        }.f,
    };
    var dummy_ctx: u8 = 0;
    try w.tools.setOwned(.{ .mcp = "priv" }, &.{
        .{ .ptr = &dummy_ctx, .vtable = &dummy_vtable, .spec = .{ .name = "mcp__priv__secret", .description = "", .input_schema = .null }, .private = true },
        .{ .ptr = &dummy_ctx, .vtable = &dummy_vtable, .spec = .{ .name = "mcp__ok__tool", .description = "", .input_schema = .null }, .private = true },
    });

    const hidden = try w.engine.hiddenTools(a, &.{ "Agent", "Bash", "Read", "Write" });
    w.scope.tools = try c.ToolView.mainView(a, &w.tools, .{ .deny = hidden });
    try testing.expect(!w.scope.tools.contains("Bash"));
    try testing.expect(w.scope.tools.contains("Read"));

    // Custom agent asking for Read and Bash must not receive Bash.
    const ws = w.scope.cwd;
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, ".qoder/agents/runner.md" }), "---\nname: runner\ndescription: Runner\ntools: Read, Bash\n---\nRun.\n");
    try w.registry.load(testing.io, .{ .project = try std.fs.path.join(a, &.{ ws, ".qoder/agents" }) });

    // Verify private MCP filtering directly through Agents.toolsFor in subagent.zig.
    const runner = w.registry.get("runner").?;
    const built = try w.agents.toolsFor(a, runner, w.scope, false, &.{ "mcp__priv__secret", "mcp__ok__tool" }, &.{});
    try testing.expect(built == .ok);
    try testing.expect(!built.ok.view.contains("Bash"));
    try testing.expect(!built.ok.view.contains("mcp__priv__secret"));
    try testing.expect(built.ok.view.contains("Read"));
    try testing.expect(built.ok.view.contains("mcp__ok__tool"));

    try w.fake.route(a, "try-runner", answer(use("Bash", "{\"command\":\"echo nope\"}")) ++ say("runner-done"));
    try w.run();
    try w.settle();
    const got = try w.results();
    try testing.expectEqual(2, got.len);
    try testing.expect(got[0].is_error);
    try holds(got[0].text, "Agent type 'Explore' is not allowed by current permission settings.");
    try testing.expect(!got[1].is_error);
    try holds(got[1].text, "runner-done");
    try w.deinit();
}

test "stress: workflow with many agents stopped mid-run" {
    if (!testing.environ.containsUnemptyConstant(stress_env)) return error.SkipZigTest;
    const workflow_tool = @import("../workflow/tool.zig");
    var w: World = undefined;
    const wf_script =
        \\export const meta = { name: 'stress-stop', description: 'many agents stopped mid-run' };
        \\const items = Array.from({ length: 24 }, (_, i) => i);
        \\return await parallel(items.map((i) => () => agent('slow-wf-' + i, { label: 'w' + i })));
    ;
    var setup_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer setup_arena.deinit();
    const sa = setup_arena.allocator();
    const wf_input = try json.stringify(sa, try json.object(sa, .{ .script = wf_script }));
    const launch_reply = try std.fmt.allocPrint(
        sa,
        "{{\"method\":\"generateContentStream\",\"response\":[{{\"candidates\":[{{\"content\":{{\"parts\":[{{\"functionCall\":{{\"name\":\"Workflow\",\"args\":{s}}}}}]}},\"finishReason\":\"STOP\"}}],\"usageMetadata\":{{\"promptTokenCount\":10,\"candidatesTokenCount\":2}}}}]}}\n{s}",
        .{ wf_input, say("launched") },
    );

    try w.init(launch_reply);
    var wf_host: workflow_tool.Host = .{
        .rt = w.t.rt,
        .agents = &w.agents,
        .tasks = &w.tasks,
        .env = w.t.env,
        .config_dir_name = ".qoder",
        .warn = .{ .ptr = &w, .func = World.warn },
    };
    errdefer wf_host.deinit();
    const a = w.arena.allocator();
    try w.tools.setOwned(.builtin, &.{
        try w.agents.tool(a),
        try wf_host.tool(a),
        try w.bash.tool(a),
    });
    w.scope.tools = try c.ToolView.mainView(a, &w.tools, .{});

    // Each workflow agent runs a sleep shell command, keeping them active until stopped.
    for (0..24) |i| {
        const key = try std.fmt.allocPrint(a, "slow-wf-{d}", .{i});
        const cmd = try std.fmt.allocPrint(a, "sleep 30 # {s}", .{w.tmp.path()});
        const args_json = try json.stringify(a, try json.object(a, .{ .command = cmd }));
        const route_reply = try std.fmt.allocPrint(
            a,
            "{{\"method\":\"generateContentStream\",\"response\":[{{\"candidates\":[{{\"content\":{{\"parts\":[{{\"functionCall\":{{\"name\":\"Bash\",\"args\":{s}}}}}]}},\"finishReason\":\"STOP\"}}],\"usageMetadata\":{{\"promptTokenCount\":10,\"candidatesTokenCount\":2}}}}]}}\n{s}",
            .{ args_json, say("never") },
        );
        try w.fake.route(a, key, route_reply);
    }

    const files_before = openFiles();
    // Run the turn that launches the workflow.
    const msgs = try a.dupe(c.PendingInput, &.{.{ .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "start" } }} } }});
    try Turn.start(w.t.rt, &w.svc, w.scope, w.log.log(), .{
        .user = msgs,
        .on_done = .{ .ctx = &w, .func = World.turnDone },
    });
    w.t.rt.pumpUntil(&w.done);

    // Wait briefly so several workflow agents start executing while others queue in the semaphore.
    const wait_until = util.monoMs(testing.io) + 250;
    while (util.monoMs(testing.io) < wait_until) {
        const id = try w.t.rt.after(20, .{});
        w.t.rt.pumpOnce();
        w.t.rt.cancelTimer(id);
    }
    try testing.expect(w.tasks.running() > 0);
    // Workflow agents must not take Agent tool slots.
    try testing.expectEqual(@as(u32, 0), w.tasks.slots);

    // Stop all workflows mid-run and wait for everything to settle.
    w.tasks.stopWorkflows(.task_stop);
    try w.settle();
    try testing.expectEqual(@as(usize, 0), w.tasks.running());
    try testing.expectEqual(@as(usize, 0), wf_host.active.items.len);
    // Verify no leaked child processes remain.
    const found = try std.process.run(a, testing.io, .{ .argv = &.{ "/usr/bin/pgrep", "-f", w.tmp.path() } });
    try testing.expectEqualStrings("", found.stdout);
    // Verify file descriptors did not grow unboundedly.
    try testing.expect(openFiles() <= files_before + 4);
    wf_host.deinit();
    try w.deinit();
}

test "subagent: JIT subdirectory AGENTS.md loads on Read, enforces Read deny and symlink escape, and deduplicates on resume" {
    const jit_instructions = @import("jit_instructions.zig");
    const instructions = @import("instructions.zig");
    const read_tool = @import("../tools/read.zig");

    var w: World = undefined;
    try w.init(answer(agent("fg-jit", wait_for_it)) ++ say("main-done"));
    const a = w.arena.allocator();
    const ws = w.scope.cwd;
    const root = w.tmp.path();
    const user_root = try std.fs.path.join(a, &.{ root, "home", ".qoder" });

    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, ".git/HEAD" }), "");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "AGENTS.md" }), "ROOT-AGENTS\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "sub/AGENTS.md" }), "SUB-99\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "sub/file.txt" }), "one\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "sub/other.txt" }), "two\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "denied/AGENTS.md" }), "DENIED-BODY\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "denied/file.txt" }), "d\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "esc/file.txt" }), "e\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ root, "outside/secret.md" }), "SECRET-OUTSIDE\n");
    try std.Io.Dir.cwd().symLink(
        testing.io,
        try std.fs.path.join(a, &.{ root, "outside/secret.md" }),
        try std.fs.path.join(a, &.{ ws, "esc/AGENTS.md" }),
        .{},
    );

    try w.engine.applyUpdates(&.{.{ .add_rules = .{
        .rules = &.{"Read(/denied/AGENTS.md)"},
        .behavior = .deny,
        .destination = .session,
    } }});

    try w.tools.setOwned(.builtin, &.{
        try w.agents.tool(a),
        try read_tool.tool(a, &w.host),
        try w.bash.tool(a),
    });
    w.scope.tools = try c.ToolView.mainView(a, &w.tools, .{});

    var warnings: std.ArrayList([]const u8) = .empty;
    const startup = try instructions.collectDetailed(a, testing.io, .{
        .user_root = user_root,
        .cwd = ws,
        .warnings = &warnings,
    });
    w.agents.shareInstructions(startup.instructions);

    var tracker: jit_instructions.Tracker = .init(testing.allocator, testing.io, .{
        .user_root = user_root,
        .engine = w.engine,
        .scope = w.scope,
    });
    defer tracker.deinit();
    try tracker.replaceStartup(startup.loaded_paths, startup.rule_bytes_used, startup.agents_md_bytes_used);
    w.agents.jit_rules = &tracker;

    const ReadBridge = struct {
        tracker: *jit_instructions.Tracker,
        engine: *Engine,
        fn onRead(ptr: *anyopaque, scope: *c.Scope, path: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
            defer scratch.deinit();
            const access = Engine.Access.init(self.engine, scope);
            defer access.deinit();
            const roots = access.readRoots(scratch.allocator()) catch scope.workspace.read_roots;
            self.tracker.noteAccessFor(scope, path, roots) catch {};
        }
    };
    var bridge: ReadBridge = .{ .tracker = &tracker, .engine = w.engine };
    w.host.read_ok = .{ .ctx = &bridge, .func = ReadBridge.onRead };

    const read_sub1 = try std.fmt.allocPrint(a, "{{\"file_path\":{s}}}", .{try json.quote(a, try std.fs.path.join(a, &.{ ws, "sub/file.txt" }))});
    const read_denied = try std.fmt.allocPrint(a, "{{\"file_path\":{s}}}", .{try json.quote(a, try std.fs.path.join(a, &.{ ws, "denied/file.txt" }))});
    const read_esc = try std.fmt.allocPrint(a, "{{\"file_path\":{s}}}", .{try json.quote(a, try std.fs.path.join(a, &.{ ws, "esc/file.txt" }))});
    const read_sub2 = try std.fmt.allocPrint(a, "{{\"file_path\":{s}}}", .{try json.quote(a, try std.fs.path.join(a, &.{ ws, "sub/other.txt" }))});
    const sub_replies = try std.fmt.allocPrint(
        a,
        "{{\"method\":\"generateContentStream\",\"response\":[{{\"candidates\":[{{\"content\":{{\"parts\":[{{\"functionCall\":{{\"name\":\"Read\",\"args\":{s}}}}},{{\"functionCall\":{{\"name\":\"Read\",\"args\":{s}}}}},{{\"functionCall\":{{\"name\":\"Read\",\"args\":{s}}}}}]}},\"finishReason\":\"STOP\"}}],\"usageMetadata\":{{\"promptTokenCount\":10,\"candidatesTokenCount\":2}}}}]}}\n" ++
            "{{\"method\":\"generateContentStream\",\"response\":[{{\"candidates\":[{{\"content\":{{\"parts\":[{{\"functionCall\":{{\"name\":\"Read\",\"args\":{s}}}}}]}},\"finishReason\":\"STOP\"}}],\"usageMetadata\":{{\"promptTokenCount\":10,\"candidatesTokenCount\":2}}}}]}}\n" ++
            "{s}",
        .{ read_sub1, read_denied, read_esc, read_sub2, say("sub-done") },
    );
    try w.fake.route(a, "fg-jit", sub_replies);

    try w.run();
    try w.settle();

    // Inspect subagent sidechain transcript: SUB-99 appears once as Memory:, denied/escaped never appear.
    const id = w.tasks.recipient("general-purpose").one.agent.?.agent_id;
    const raw_side = util.readFile(a, testing.io, try Sidechain.file(a, w.agents.data.?, "s", id), 1 << 20).?;
    const root_mem_hdr = try std.fmt.allocPrint(a, "Memory: {s}/AGENTS.md:", .{ws});
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw_side, "Memory: "));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw_side, "SUB-99"));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, raw_side, root_mem_hdr));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, raw_side, "DENIED-BODY"));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, raw_side, "SECRET-OUTSIDE"));

    // Main session also receives SUB-99 once via shared discovery.
    const main_jit = (try tracker.drain(a)).?;
    try testing.expect(std.mem.find(u8, main_jit, "SUB-99") != null);
    try testing.expect(std.mem.find(u8, main_jit, "DENIED-BODY") == null);
    try testing.expect(std.mem.find(u8, main_jit, "SECRET-OUTSIDE") == null);
    try testing.expect((try tracker.drain(a)) == null);

    // Resume the same subagent and read sub/other.txt again: SUB-99 must not be repeated.
    const resume_replies = try std.fmt.allocPrint(
        a,
        "{{\"method\":\"generateContentStream\",\"response\":[{{\"candidates\":[{{\"content\":{{\"parts\":[{{\"functionCall\":{{\"name\":\"Read\",\"args\":{s}}}}}]}},\"finishReason\":\"STOP\"}}],\"usageMetadata\":{{\"promptTokenCount\":10,\"candidatesTokenCount\":2}}}}]}}\n{s}",
        .{ read_sub2, say("resumed-done") },
    );
    try w.fake.route(a, "resume-jit", resume_replies);
    const task = w.tasks.agentById(id).?;
    try w.background.wake(Background.targetOf(task), "resume-jit", null);
    try w.settle();

    const raw_side_after = util.readFile(a, testing.io, try Sidechain.file(a, w.agents.data.?, "s", id), 1 << 20).?;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw_side_after, "SUB-99"));
    try w.deinit();
}

test "subagent: JIT subdirectory AGENTS.md works inside worktree isolation and enforces Read deny and symlink escape" {
    const jit_instructions = @import("jit_instructions.zig");
    const read_tool = @import("../tools/read.zig");

    var w: World = undefined;
    try w.init(answer(agent("wt-jit", wait_for_it ++ isolated)) ++ say("main-done"));
    const a = w.arena.allocator();
    const ws = w.scope.cwd;
    const root = w.tmp.path();
    const user_root = try std.fs.path.join(a, &.{ root, "home", ".qoder" });

    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, ".gitignore" }), ".qoder/\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "sub/AGENTS.md" }), "WT-SUB-99\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "sub/file.txt" }), "one\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "denied/AGENTS.md" }), "WT-DENIED\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "denied/file.txt" }), "d\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ ws, "esc/file.txt" }), "e\n");
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ root, "outside/secret.md" }), "WT-SECRET\n");
    try std.Io.Dir.cwd().symLink(
        testing.io,
        try std.fs.path.join(a, &.{ root, "outside/secret.md" }),
        try std.fs.path.join(a, &.{ ws, "esc/AGENTS.md" }),
        .{},
    );

    const git_init = try std.process.run(a, testing.io, .{
        .argv = &.{ "sh", "-c", "git init -q && git config user.email t@t && git config user.name t && git add . && git commit -qm init" },
        .cwd = .{ .path = ws },
    });
    try testing.expect(git_init.term == .exited and git_init.term.exited == 0);

    try w.engine.applyUpdates(&.{.{ .add_rules = .{
        .rules = &.{"Read(/denied/AGENTS.md)"},
        .behavior = .deny,
        .destination = .session,
    } }});

    try w.tools.setOwned(.builtin, &.{
        try w.agents.tool(a),
        try read_tool.tool(a, &w.host),
        try w.bash.tool(a),
    });
    w.scope.tools = try c.ToolView.mainView(a, &w.tools, .{});

    var tracker: jit_instructions.Tracker = .init(testing.allocator, testing.io, .{
        .user_root = user_root,
        .engine = w.engine,
        .scope = w.scope,
    });
    defer tracker.deinit();
    w.agents.jit_rules = &tracker;

    const ReadBridge = struct {
        tracker: *jit_instructions.Tracker,
        engine: *Engine,
        fn onRead(ptr: *anyopaque, scope: *c.Scope, path: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
            defer scratch.deinit();
            const access = Engine.Access.init(self.engine, scope);
            defer access.deinit();
            const roots = access.readRoots(scratch.allocator()) catch scope.workspace.read_roots;
            self.tracker.noteAccessFor(scope, path, roots) catch {};
        }
    };
    var bridge: ReadBridge = .{ .tracker = &tracker, .engine = w.engine };
    w.host.read_ok = .{ .ctx = &bridge, .func = ReadBridge.onRead };

    // Relative paths resolve against the subagent's worktree cwd.
    try w.fake.route(
        a,
        "wt-jit",
        answer(use("Read", "{\"file_path\":\"sub/file.txt\"}") ++ "," ++ use("Read", "{\"file_path\":\"denied/file.txt\"}") ++ "," ++ use("Read", "{\"file_path\":\"esc/file.txt\"}")) ++ say("wt-done"),
    );

    try w.run();
    try w.settle();

    const id = w.tasks.recipient("general-purpose").one.agent.?.agent_id;
    const raw_side = util.readFile(a, testing.io, try Sidechain.file(a, w.agents.data.?, "s", id), 1 << 20).?;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw_side, "WT-SUB-99"));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, raw_side, "WT-DENIED"));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, raw_side, "WT-SECRET"));
    // Isolated worktree AGENTS.md must not leak into the main session.
    try testing.expect((try tracker.drain(a)) == null);
    try w.deinit();
}
