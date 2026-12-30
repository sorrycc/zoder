//! Tests of the Turn state machine with a scripted provider and the real
//! executor. Separate from `Turn.zig`, which must not import implementations.

const std = @import("std");
const json = @import("base/json.zig");
const c = @import("runtime/contracts.zig");
const recovery = @import("runtime/recovery.zig");
const types = @import("model/types.zig");
const errors = @import("model/errors.zig");
const history = @import("model/history.zig");
const wire = @import("model/wire.zig");
const providers = @import("config/providers.zig");
const Turn = @import("runtime/Turn.zig");
const Scope = @import("runtime/Scope.zig");
const Executor = @import("tools/executor.zig").Executor;
const HookEngine = @import("hooks/Engine.zig");
const MemoryLog = @import("session/memory.zig").MemoryLog;
const stub = @import("tools/stub.zig");
const compact = @import("agent/compact.zig");
const instructions = @import("agent/instructions.zig");
const Compactor = compact.Compactor;
const Allocator = std.mem.Allocator;
const Runtime = c.Runtime;
const Block = types.Block;

const Reply = union(enum) {
    say: struct { blocks: []const Block, stop: types.StopReason = .end_turn, cut: []const types.CutTool = &.{}, input: u64 = 10 },
    fail: types.ModelError,
    /// Streams the blocks, then fails.
    broken: struct { blocks: []const Block, err: types.ModelError },
    /// Waits until the scope is canceled.
    hang,
};

fn text(comptime s: []const u8) Block {
    return .{ .text = .{ .text = s } };
}

// Container-level, so that slices of them stay valid.
const hi_input = [_]c.PendingInput{.{ .message = .{ .role = .user, .blocks = &.{text("hi")} } }};
const also_input = [_]c.PendingInput{.{ .message = .{ .role = .user, .blocks = &.{text("also")} } }};

/// Answers the requests of one scope in order; the last reply repeats.
const Script = struct {
    replies: []const Reply,
    select_error: ?c.SelectFailure = null,
    /// Holds back the selection until set.
    gate: ?*bool = null,
    /// Used after the first request.
    second_model: ?*const providers.ModelInfo = null,
    /// When set, used instead of the default non-vision `model`.
    first_model: ?*const providers.ModelInfo = null,
    params: providers.GenParams = .{},
    /// The latest selection asked for this, while the scope had that one.
    asked: ?c.SelectContext = null,
    sent: std.ArrayList(Sent) = .empty,

    const Sent = struct { messages: []const types.Message, limit: ?u32 };
};

const config: providers.ProviderConfig = .{ .id = "p", .base_url = "", .api_key = "", .protocol = .chat, .auth = .bearer, .default_model = "m", .models = &.{} };
const model: providers.ModelInfo = .{ .id = "m", .key = "p/m", .display_name = "m" };
const vision_model: providers.ModelInfo = .{ .id = "m", .key = "p/m", .display_name = "m", .vision = true };

const World = struct {
    t: Runtime.Testing,
    arena: std.heap.ArenaAllocator,
    scripts: std.StringHashMapUnmanaged(*Script) = .empty,
    registry: c.Registry,
    hooks: HookEngine,
    executor: Executor = undefined,
    view: *c.ToolView = undefined,
    svc: c.Services = undefined,
    out: std.ArrayList(u8) = .empty,
    /// Subtypes of emitted system frames.
    systems: std.ArrayList([]const u8) = .empty,
    /// Of the assistant frames.
    uuids: std.ArrayList(c.Uuid) = .empty,

    fn init(w: *World) !void {
        const t: Runtime.Testing = try .init();
        w.* = .{ .t = t, .arena = .init(std.testing.allocator), .registry = .init(std.testing.allocator), .hooks = .{ .rt = t.rt } };
        const a = w.arena.allocator();
        try w.registry.setOwned(.builtin, &.{try stub.tool(a)});
        w.view = try .mainView(a, &w.registry, .{});
        w.executor = .{ .registry = &w.registry, .hooks = w.hooks.hooks() };
        w.svc = .{
            .provider = .{ .ptr = w, .vtable = &.{ .select = select, .inference = inference } },
            .registry = &w.registry,
            .tools = w.executor.runner(),
            .hooks = w.hooks.hooks(),
            .output = .{ .ptr = w, .emit = emit },
        };
    }

    fn deinit(w: *World) void {
        w.t.deinit();
        w.registry.deinit();
        w.arena.deinit();
    }

    fn cast(ptr: *anyopaque) *World {
        return @ptrCast(@alignCast(ptr));
    }

    const Selecting = struct {
        s: *Script,
        cont: c.SelectCont,
        fn poll(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
            const p: *Selecting = @ptrCast(@alignCast(ctx.?));
            if (p.s.gate) |g| if (!g.*) {
                _ = rt.after(2, .{ .ctx = p, .func = poll }) catch unreachable;
                return;
            };
            const base_model = p.s.first_model orelse &model;
            p.cont.func(p.cont.ctx, rt, if (p.s.select_error) |f| .{ .fail = f } else .{ .ok = .{ .provider = &config, .model = if (p.s.sent.items.len > 0) p.s.second_model orelse base_model else base_model, .params = p.s.params } });
        }
    };

    fn select(ptr: *anyopaque, rt: *Runtime, arena: Allocator, ctx: c.SelectContext, _: *const c.Cancel, cont: c.SelectCont) error{OutOfMemory}!void {
        const p = try arena.create(Selecting);
        p.* = .{ .s = cast(ptr).scripts.get(ctx.session_id).?, .cont = cont };
        p.s.asked = ctx;
        rt.complete(.{ .ctx = p, .func = Selecting.poll }, .{});
    }

    /// Sends one event per loop iteration, so concurrent Turns interleave.
    const Sending = struct {
        rt: *Runtime,
        reply: Reply,
        req: *const types.Request,
        sink: c.EventSink,
        step: usize = 0,

        fn next(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
            const s: *Sending = @ptrCast(@alignCast(ctx.?));
            if (s.req.cancel.requested()) return s.last(.{ .failed = .{ .kind = .unknown, .message = "Operation aborted" } });
            const say = switch (s.reply) {
                .fail => |f| return s.last(.{ .failed = f }),
                .broken => |x| {
                    s.sink.func(s.sink.ctx, rt, .{ .message_start = .{ .id = "id", .model = "m", .usage = .{} } });
                    for (x.blocks, 0..) |b, i| s.sink.func(s.sink.ctx, rt, .{ .block_complete = .{ .index = @intCast(i), .block = b } });
                    return s.last(.{ .failed = x.err });
                },
                .hang => {
                    _ = rt.after(2, .{ .ctx = s, .func = next }) catch unreachable;
                    return;
                },
                .say => |x| x,
            };
            if (s.step == 0) {
                s.sink.func(s.sink.ctx, rt, .{ .message_start = .{ .id = "id", .model = "m", .usage = .{} } });
            } else if (s.step <= say.blocks.len) {
                const i: u32 = @intCast(s.step - 1);
                s.sink.func(s.sink.ctx, rt, .{ .block_complete = .{ .index = i, .block = say.blocks[i] } });
            } else return s.last(.{ .message_complete = .{
                .id = "id",
                .model = "m",
                .blocks = say.blocks,
                .stop_reason = say.stop,
                .usage = .{ .input = say.input, .output = 1 },
                .abandoned_tools = say.cut,
                .request_id = s.req.request_id,
                .context_usage_ratio = 0.5,
            } });
            s.step += 1;
            rt.complete(.{ .ctx = s, .func = next }, .{});
        }
        fn last(s: *Sending, e: types.Event) void {
            s.sink.func(s.sink.ctx, s.rt, e);
        }
    };

    fn inference(ptr: *anyopaque, rt: *Runtime, arena: Allocator, _: c.Selection, req: *const types.Request, sink: c.EventSink) error{OutOfMemory}!void {
        const w = cast(ptr);
        const script = w.scripts.get(req.session_id).?;
        const a = w.arena.allocator();
        const copy = try a.alloc(types.Message, req.messages.len);
        for (copy, req.messages) |*m, x| m.* = try x.clone(a);
        const reply = script.replies[@min(script.sent.items.len, script.replies.len - 1)];
        try script.sent.append(a, .{ .messages = copy, .limit = req.max_output_tokens });
        const s = try arena.create(Sending);
        s.* = .{ .rt = rt, .reply = reply, .req = req, .sink = sink };
        rt.complete(.{ .ctx = s, .func = Sending.next }, .{});
    }

    fn emit(ptr: *anyopaque, scope: *const c.Scope, f: c.Frame) void {
        const w = cast(ptr);
        const a = w.arena.allocator();
        _ = scope;
        switch (f) {
            .assistant => |x| {
                const b = x.message.blocks[x.block_index];
                w.uuids.append(a, x.uuid) catch {};
                w.out.print(a, "A{s}{s}:{s} ", .{ if (x.final) "!" else "", if (x.aborted) "x" else "", if (b == .text) b.text.text else @tagName(b) }) catch {};
            },
            .synthetic => |s| w.out.print(a, "S:{s} ", .{s[0..@min(s.len, 40)]}) catch {},
            .user => |u| w.out.print(a, "U{s}:{s} ", .{ if (u.synthetic) "s" else "", if (u.block == .tool_result) (if (u.block.tool_result.content == .string) u.block.tool_result.content.string else "blocks") else "prompt" }) catch {},
            .api_retry => |r| w.out.print(a, "retry{d} ", .{r.attempt}) catch {},
            .system => |v| w.systems.append(a, a.dupe(u8, json.str(v, "subtype")) catch "") catch {},
            else => {},
        }
    }
};

/// One conversation: its scope, log and collected result.
const Talk = struct {
    w: *World,
    script: *Script,
    scope: *c.Scope,
    log: MemoryLog,
    options: Turn.Options,
    done: bool = false,
    result: c.TurnResult = undefined,
    message: []const u8 = "",

    fn init(k: *Talk, w: *World, name: []const u8, replies: []const Reply, max_turns: u32) !void {
        const a = w.arena.allocator();
        const script = try a.create(Script);
        script.* = .{ .replies = replies };
        try w.scripts.put(a, name, script);
        k.* = .{
            .w = w,
            .script = script,
            .scope = try Scope.create(w.t.rt, .{ .session_id = name, .model_key = "p/m", .cwd = "/w", .tools = w.view, .max_turns = max_turns }),
            .log = .init(w.t.rt),
            .options = .{ .user = &hi_input, .on_done = .{ .ctx = k, .func = onDone } },
        };
    }

    fn deinit(k: *Talk) void {
        k.scope.release();
        k.log.deinit();
    }

    fn onDone(ctx: *anyopaque, _: *Runtime, r: *const c.TurnResult) void {
        const k: *Talk = @ptrCast(@alignCast(ctx));
        const a = k.w.arena.allocator();
        k.result = r.*;
        k.result.text = a.dupe(u8, r.text) catch "";
        k.result.note = a.dupe(u8, r.note) catch "";
        if (r.err) |e| k.message = a.dupe(u8, e.message) catch "";
        k.done = true;
    }

    fn start(k: *Talk) !void {
        k.done = false;
        try Turn.start(k.w.t.rt, &k.w.svc, k.scope, k.log.log(), k.options);
    }

    fn run(k: *Talk) !c.TurnResult {
        try k.start();
        k.w.t.rt.pumpUntil(&k.done);
        return k.result;
    }

    fn sentText(k: *Talk, request: usize) ![]const u8 {
        const a = k.w.arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        for (k.script.sent.items[request].messages) |m| for (m.blocks) |b| switch (b) {
            .text => |t| try out.print(a, "{c}:{s}|", .{ @tagName(m.role)[0], t.text }),
            .tool_use => |t| try out.print(a, "call:{s}|", .{t.id}),
            .tool_result => |t| try out.print(a, "result:{s}={s}|", .{ t.tool_use_id, t.content.string }),
            else => {},
        };
        return out.items;
    }
};

fn call(a: Allocator, id: []const u8, input: []const u8) !Block {
    return .{ .tool_use = .{ .id = id, .name = "StubEcho", .input = try json.parse(a, input) } };
}

fn single(replies: []const Reply, max_turns: u32, w: *World, k: *Talk) !c.TurnResult {
    try w.init();
    try k.init(w, "s", replies, max_turns);
    return k.run();
}

test "turn: plain answer" {
    var w: World = undefined;
    var k: Talk = undefined;
    const r = try single(&.{.{ .say = .{ .blocks = &.{ text("a"), text("b") } } }}, 0, &w, &k);
    defer w.deinit();
    defer k.deinit();
    try std.testing.expectEqual(c.Outcome.end_turn, r.outcome);
    try std.testing.expectEqualStrings("ab", r.text);
    try std.testing.expectEqual(1, r.num_turns);
    try std.testing.expectEqual(0.5, r.context_usage_ratio.?);
    try std.testing.expectEqualStrings("A:a A!:b ", w.out.items);
    try std.testing.expect(!k.scope.busy);
}

/// `StubEcho` that logs each call as it starts, with how many run then.
const Watched = struct {
    a: Allocator,
    inner: c.Tool,
    vtable: c.Tool.VTable,
    active: usize = 0,
    log: std.ArrayList(u8) = .empty,

    const Running = struct { s: *Watched, cont: c.ToolCont };

    fn init(a: Allocator) !*Watched {
        const s = try a.create(Watched);
        const inner = try stub.tool(a);
        s.* = .{ .a = a, .inner = inner, .vtable = inner.vtable.* };
        s.vtable.run = run;
        return s;
    }

    /// The other functions of `StubEcho` do not use their pointer.
    fn tool(s: *Watched) c.Tool {
        var t = s.inner;
        t.ptr = s;
        t.vtable = &s.vtable;
        return t;
    }

    fn run(ptr: *anyopaque, x: *c.ToolCall, cont: c.ToolCont) void {
        const s: *Watched = @ptrCast(@alignCast(ptr));
        s.active += 1;
        s.log.print(s.a, "{s}:{d} ", .{ x.id, s.active }) catch @panic("out of memory");
        const r = s.a.create(Running) catch @panic("out of memory");
        r.* = .{ .s = s, .cont = cont };
        s.inner.vtable.run(s.inner.ptr, x, .{ .ctx = r, .func = ended });
    }

    fn ended(ctx: *anyopaque, rt: *Runtime, result: ?*const c.ToolResult) void {
        const r: *Running = @ptrCast(@alignCast(ctx));
        r.s.active -= 1;
        r.cont.func(r.cont.ctx, rt, result);
    }
};

test "turn: tools run in order, in parallel where safe" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const watched: *Watched = try .init(a);
    try w.registry.setOwned(.builtin, &.{watched.tool()});
    const calls = [_]Block{
        text("let me"),
        try call(a, "1", "{\"text\":\"slow\",\"delay_ms\":60}"),
        try call(a, "2", "{\"text\":\"slow2\",\"delay_ms\":60}"),
        try call(a, "3", "{\"text\":\"bad\",\"fail\":true}"),
        try call(a, "4", "{}"),
        .{ .tool_use = .{ .id = "5", .name = "Nope", .input = json.emptyObject() } },
    };
    var k: Talk = undefined;
    try k.init(&w, "s", &.{ .{ .say = .{ .blocks = &calls, .stop = .tool_use } }, .{ .say = .{ .blocks = &.{text("hello")} } } }, 0);
    defer k.deinit();
    const r = try k.run();
    try std.testing.expectEqualStrings("hello", r.text);
    try std.testing.expectEqual(2, r.num_turns);
    // 1 and 2 overlap, 3 waits for both, 4 and 5 never start.
    try std.testing.expectEqualStrings("1:1 2:2 3:1 ", watched.log.items);
    try std.testing.expectEqualStrings(
        "u:hi|a:let me|call:1|call:2|call:3|call:4|call:5|result:1=slow|result:2=slow2|result:3=bad|result:4=<tool_use_error>InputValidationError: StubEcho failed due to the following issue:\nThe required parameter `text` is missing</tool_use_error>|result:5=Error: Tool \"Nope\" not found. Did you mean \"StubEcho\"?|",
        try k.sentText(1),
    );
}

test "turn: the results of one message share a limit" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    w.executor.data = .{ .root = root, .project = root };
    var calls: [5]Block = undefined;
    for (&calls, 0..) |*b, i| b.* = .{ .tool_use = .{
        .id = try std.fmt.allocPrint(a, "{d}", .{i}),
        .name = "StubEcho",
        .input = try json.object(a, .{ .text = @import("test_util.zig").repeat("0123456789", 4500)[i * 10 ..] }),
    } };
    var k: Talk = undefined;
    try k.init(&w, "s", &.{ .{ .say = .{ .blocks = &calls, .stop = .tool_use } }, .{ .say = .{ .blocks = &.{text("ok")} } } }, 0);
    defer k.deinit();
    _ = try k.run();
    const results = k.script.sent.items[1].messages[2].blocks;
    var saved: usize = 0;
    for (results) |b| saved += @intFromBool(std.mem.startsWith(u8, b.tool_result.content.string, "<persisted-output>\n"));
    try std.testing.expectEqual(1, saved);
    // The largest one went to a file.
    try std.testing.expect(std.mem.startsWith(u8, results[0].tool_result.content.string, "<persisted-output>\n"));
}

test "turn: turn limit applies after the tool results" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const calls = [_]Block{try call(w.arena.allocator(), "1", "{\"text\":\"x\"}")};
    var k: Talk = undefined;
    try k.init(&w, "s", &.{.{ .say = .{ .blocks = &calls, .stop = .tool_use } }}, 2);
    defer k.deinit();
    const r = try k.run();
    try std.testing.expectEqual(c.Outcome.max_turns, r.outcome);
    try std.testing.expectEqual(2, r.num_turns);
    try std.testing.expectEqual(types.StopReason.tool_use, r.stop_reason.?);
    try std.testing.expectEqualStrings("A!:tool_use U:x A!:tool_use U:x ", w.out.items);
}

test "turn: output limit is raised once" {
    var w: World = undefined;
    var k: Talk = undefined;
    const r = try single(&.{.{ .say = .{ .blocks = &.{text("one ")}, .stop = .max_tokens, .cut = &.{.{ .id = "c", .name = "N" }} } }}, 0, &w, &k);
    defer w.deinit();
    defer k.deinit();
    try std.testing.expectEqualStrings("max_output_tokens", r.err.?.code.?);
    try std.testing.expectEqual(types.StopReason.max_tokens, r.stop_reason.?);
    try std.testing.expectEqual(2, k.script.sent.items.len);
    try std.testing.expectEqual(128_000, k.script.sent.items[1].limit.?);
    try std.testing.expect(std.mem.find(u8, try k.sentText(1), "- c (N)\nReissue") != null);
    try std.testing.expectEqualStrings("A!:one  Us:prompt A!:one  S:The model reached its output token limit ", w.out.items);
}

test "turn: a raised output limit stays with its model" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const other: providers.ModelInfo = .{ .id = "n", .key = "p/n", .display_name = "n" };
    var k: Talk = undefined;
    try k.init(&w, "s", &.{ .{ .say = .{ .blocks = &.{text("one ")}, .stop = .max_tokens } }, .{ .say = .{ .blocks = &.{text("ok")} } } }, 0);
    defer k.deinit();
    k.script.second_model = &other;
    const r = try k.run();
    try std.testing.expectEqual(c.Outcome.end_turn, r.outcome);
    try std.testing.expectEqual(null, k.script.sent.items[1].limit);
}

test "turn: a fixed output limit is respected" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var k: Talk = undefined;
    try k.init(&w, "s", &.{.{ .say = .{ .blocks = &.{text("one ")}, .stop = .max_tokens } }}, 0);
    defer k.deinit();
    k.options.fixed_output_limit = true;
    _ = try k.run();
    try std.testing.expectEqual(1, k.script.sent.items.len);
}

fn cut(comptime s: []const u8, kind: types.ErrorKind, blocks: []const Block, lost: []const types.CutTool) Reply {
    return .{ .fail = .{
        .kind = kind,
        .message = s,
        .code = "incomplete_stream",
        .interruption = if (kind == .server) .server else if (kind == .network) .ended_early else .other,
        .partial = .{ .id = "id", .model = "m", .blocks = blocks, .stop_reason = null, .usage = .{}, .abandoned_tools = lost, .request_id = "r" },
    } };
}

test "turn: cut streams continue twice, then fail" {
    var w: World = undefined;
    var k: Talk = undefined;
    const r = try single(&.{cut("gone", .network, &.{text("x ")}, &.{})}, 0, &w, &k);
    defer w.deinit();
    defer k.deinit();
    try std.testing.expectEqual(3, r.num_turns);
    try std.testing.expectEqualStrings("incomplete_stream", r.err.?.code.?);
    const more = "A!:x  S:Model response interrupted. Continuing w ";
    try std.testing.expectEqualStrings(more ++ more ++ "A!:x  S:gone ", w.out.items);
    try std.testing.expect(std.mem.find(u8, try k.sentText(1), "because the response stream ended before completion.") != null);
}

test "turn: tools of a cut stream are recorded but never run" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const blocks = [_]Block{ text("t"), try call(w.arena.allocator(), "1", "{\"text\":\"ran\"}") };
    var k: Talk = undefined;
    try k.init(&w, "s", &.{ cut("gone", .server, &blocks, &.{.{ .id = "2", .name = "N" }}), .{ .say = .{ .blocks = &.{text("ok")} } } }, 0);
    defer k.deinit();
    const r = try k.run();
    try std.testing.expectEqualStrings("ok", r.text);
    const sent = try k.sentText(1);
    try std.testing.expect(std.mem.find(u8, sent, "result:1=Error: Tool was not executed because the model response was interrupted before this call was dispatched.") != null);
    try std.testing.expect(std.mem.find(u8, sent, "result:2=Error: Tool was not executed because the model response was interrupted before its arguments") != null);
    try std.testing.expect(std.mem.find(u8, sent, "temporarily unavailable") != null);
    try std.testing.expect(std.mem.find(u8, sent, "ran") == null);
    try std.testing.expect(std.mem.find(u8, w.out.items, "retry1 ") != null);
}

test "turn: text behind a streamed tool call of a cut stream is shown" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const blocks = [_]Block{ text("a"), try call(w.arena.allocator(), "1", "{\"text\":\"x\"}"), text(""), text("b"), text("rest") };
    const gone = cut("gone", .network, &blocks, &.{}).fail;
    var k: Talk = undefined;
    // The last block was still open.
    try k.init(&w, "s", &.{ .{ .broken = .{ .blocks = blocks[0..4], .err = gone } }, .{ .say = .{ .blocks = &.{text("ok")} } } }, 0);
    defer k.deinit();
    k.options.include_partial = true;
    _ = try k.run();
    try std.testing.expect(std.mem.startsWith(u8, w.out.items, "A:a A:tool_use A: A:b A!:rest S:Model response interrupted. Continuing"));
    // No two frames share a uuid.
    for (w.uuids.items, 0..) |x, i| for (w.uuids.items[0..i]) |y| try std.testing.expect(!std.mem.eql(u8, &x, &y));
}

test "turn: an overlay outlives the step that set it" {
    const Runner = struct {
        batches: u32 = 0,
        seen: bool = false,

        fn run(ptr: *anyopaque, rt: *Runtime, b: *c.Batch, done: c.BatchDone) void {
            const r: *@This() = @ptrCast(@alignCast(ptr));
            r.batches += 1;
            if (b.overlay) |o| r.seen = o.allowed_tools.len == 1 and std.mem.eql(u8, o.allowed_tools[0], "Bash(npm:*)") and std.mem.eql(u8, o.model_key.?, "p/x");
            const name = b.arena.dupe(u8, "Bash(npm:*)") catch unreachable;
            const key = b.arena.dupe(u8, "p/x") catch unreachable;
            const list = b.arena.dupe([]const u8, &.{name}) catch unreachable;
            b.results[0] = .{ .content = .{ .string = "x" }, .query_overlay = if (r.batches == 1) .{ .allowed_tools = list, .model_key = key } else null };
            done.func(done.ctx, rt, b);
        }
        /// The first to allocate after the step was reset.
        fn drain(_: *anyopaque, _: *c.Scope, a: Allocator, after_tools: bool) Allocator.Error![]const c.PendingInput {
            if (!after_tools) return &.{};
            for (0..64) |_| @memset(try a.alloc(u8, 256), '#');
            return &.{};
        }
    };
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var runner: Runner = .{};
    w.svc.tools = .{ .ptr = &runner, .runBatch = Runner.run };
    const calls = [_]Block{try call(w.arena.allocator(), "1", "{\"text\":\"x\"}")};
    const use: Reply = .{ .say = .{ .blocks = &calls, .stop = .tool_use } };
    var k: Talk = undefined;
    try k.init(&w, "s", &.{ use, use, .{ .say = .{ .blocks = &.{text("ok")} } } }, 0);
    defer k.deinit();
    k.options.drain_input = .{ .ptr = &runner, .func = Runner.drain };
    _ = try k.run();
    try std.testing.expect(runner.batches == 2 and runner.seen);
}

test "turn: failures that cannot continue" {
    var w: World = undefined;
    var k: Talk = undefined;
    var r = try single(&.{cut("bad", .unknown, &.{text("x")}, &.{})}, 0, &w, &k);
    try std.testing.expectEqual(1, r.num_turns);
    try std.testing.expectEqualStrings("A!:x S:bad ", w.out.items);
    k.deinit();
    w.deinit();

    r = try single(&.{.{ .say = .{ .blocks = &.{text("no")}, .stop = .refusal } }}, 0, &w, &k);
    try std.testing.expectEqual(c.Outcome.refusal, r.outcome);
    try std.testing.expectEqual(types.StopReason.refusal, r.stop_reason.?);
    k.deinit();
    w.deinit();

    r = try single(&.{.{ .fail = .{ .kind = .auth, .message = "denied" } }}, 0, &w, &k);
    defer w.deinit();
    defer k.deinit();
    try std.testing.expectEqualStrings("S:denied ", w.out.items);
    try std.testing.expect(r.last_request_id.len == 0 and r.stop_reason == null);
}

test "turn: selection failures carry their detail" {
    for ([_]struct { c.SelectFailure, []const u8 }{
        .{ .{ .err = error.PolicyFailed, .detail = "host says no", .code = "h1" }, "host says no" },
        .{ .{ .err = error.PolicyFailed }, "Model policy request failed." },
        .{ .{ .err = error.ModelNotFound }, "Model \"p/m\" is not available." },
        .{ .{ .err = error.NoModelConfigured }, "No model is configured." },
    }) |case| {
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        var k: Talk = undefined;
        try k.init(&w, "s", &.{.hang}, 0);
        defer k.deinit();
        k.script.select_error = case[0];
        const r = try k.run();
        try std.testing.expectEqual(c.Outcome.err, r.outcome);
        try std.testing.expectEqualStrings(case[1], k.message);
        try std.testing.expectEqual(0, k.script.sent.items.len);
    }
}

test "turn: cancel while streaming and while running tools" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var k: Talk = undefined;
    try k.init(&w, "s", &.{.hang}, 0);
    defer k.deinit();
    try k.start();
    while (k.script.sent.items.len == 0) w.t.rt.pumpOnce();
    k.scope.cancel.set();
    w.t.rt.pumpUntil(&k.done);
    try std.testing.expectEqual(c.Outcome.aborted, k.result.outcome);
    try std.testing.expect(k.result.aborted_while.? == .streaming);

    const calls = [_]Block{ try call(w.arena.allocator(), "1", "{\"text\":\"x\",\"delay_ms\":50000}"), try call(w.arena.allocator(), "2", "{\"text\":\"y\",\"fail\":true}") };
    var b: Talk = undefined;
    try b.init(&w, "b", &.{.{ .say = .{ .blocks = &calls, .stop = .tool_use } }}, 0);
    defer b.deinit();
    try b.start();
    while (std.mem.find(u8, w.out.items, "tool_use") == null) w.t.rt.pumpOnce();
    b.scope.cancel.set();
    w.t.rt.pumpUntil(&b.done);
    try std.testing.expect(b.result.aborted_while.? == .tools);
    // Both calls still have a result.
    const log = b.log.log();
    const messages = try log.vtable.messages(log.ptr, w.arena.allocator(), null);
    try std.testing.expectEqual(2, messages[messages.len - 1].blocks.len);
}

test "turn: cancel after partial output keeps it" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var k: Talk = undefined;
    try k.init(&w, "s", &.{cut("Operation aborted", .unknown, &.{text("par")}, &.{})}, 0);
    defer k.deinit();
    // Cancel between the request and its failure.
    k.options.before_request = &.{.{ .ptr = k.scope, .func = struct {
        fn f(ptr: *anyopaque, _: *c.Scope, _: *types.Request, cont: c.BeforeRequestCont) void {
            const scope: *c.Scope = @ptrCast(@alignCast(ptr));
            cont.func(cont.ctx, scope.rt, .proceed);
        }
    }.f }};
    try k.start();
    while (k.script.sent.items.len == 0) w.t.rt.pumpOnce();
    w.t.rt.pumpOnce(); // the failure is on its way
    k.scope.cancel.set();
    w.t.rt.pumpUntil(&k.done);
    try std.testing.expect(k.result.outcome == .aborted and k.result.aborted_while == null);
    try std.testing.expectEqualStrings("A!x:par S:Model response interrupted. Completed ou ", w.out.items);
}

const Gatekeeper = struct {
    w: *World,
    restarts: u32,
    calls: u32 = 0,
    outcome: c.BeforeRequestOutcome = .restart,

    fn hook(g: *Gatekeeper) c.BeforeRequest {
        return .{ .ptr = g, .func = before };
    }
    fn before(ptr: *anyopaque, _: *c.Scope, req: *types.Request, cont: c.BeforeRequestCont) void {
        const g: *Gatekeeper = @ptrCast(@alignCast(ptr));
        g.calls += 1;
        req.max_output_tokens = 77;
        cont.func(cont.ctx, g.w.t.rt, if (g.calls <= g.restarts) g.outcome else .proceed);
    }
};

test "turn: request hooks can edit, restart and fail" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    for ([_]struct { u32, c.Outcome }{ .{ 3, .end_turn }, .{ 4, .err } }, 0..) |case, i| {
        var g: Gatekeeper = .{ .w = &w, .restarts = case[0] };
        var k: Talk = undefined;
        try k.init(&w, if (i == 0) "a" else "b", &.{.{ .say = .{ .blocks = &.{text("ok")} } }}, 0);
        defer k.deinit();
        k.options.before_request = &.{g.hook()};
        try std.testing.expectEqual(case[1], (try k.run()).outcome);
        if (i == 0) try std.testing.expectEqual(77, k.script.sent.items[0].limit.?);
    }
    var g: Gatekeeper = .{ .w = &w, .restarts = 1, .outcome = .{ .fail = .{ .kind = .unknown, .message = "stop" } } };
    var k: Talk = undefined;
    try k.init(&w, "c", &.{.hang}, 0);
    defer k.deinit();
    k.options.before_request = &.{g.hook()};
    _ = try k.run();
    try std.testing.expectEqualStrings("stop", k.message);
}

test "turn: overflow handler restarts the request" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var k: Talk = undefined;
    const long: Reply = .{ .fail = .{ .kind = .prompt_too_long, .message = "too long" } };
    try k.init(&w, "s", &.{ long, .{ .say = .{ .blocks = &.{text("ok")} } } }, 0);
    defer k.deinit();
    k.options.on_overflow = .{ .ptr = &w, .func = struct {
        fn f(ptr: *anyopaque, _: *c.Scope, _: types.ModelError, cont: c.BeforeRequestCont) void {
            cont.func(cont.ctx, World.cast(ptr).t.rt, .restart);
        }
    }.f };
    try std.testing.expectEqualStrings("ok", (try k.run()).text);
}

const padding = @import("test_util.zig").repeat("many words ", 60);

const long_input = [_]c.PendingInput{.{ .message = .{ .role = .user, .blocks = &.{ text("<system-reminder>env</system-reminder>"), text(padding) } } }};

/// A conversation with a compactor.
const Compacting = struct {
    w: World,
    k: Talk,
    m: Compactor,
    hooks: [1]c.BeforeRequest,

    fn init(x: *Compacting, comptime replies: fn (Allocator) anyerror![]const Reply) !void {
        try x.w.init();
        try x.k.init(&x.w, "s", try replies(x.w.arena.allocator()), 0);
        x.k.options.user = &long_input;
        x.m = .{ .rt = x.w.t.rt, .svc = &x.w.svc, .log = x.k.log.log(), .system = &.{} };
        x.hooks = .{x.m.beforeRequest()};
        x.k.options.before_request = &x.hooks;
        x.k.options.on_overflow = x.m.onOverflow();
    }
    fn deinit(x: *Compacting) void {
        x.k.deinit();
        x.w.deinit();
    }
};

fn answers(a: Allocator, s: []const u8) !Reply {
    return .{ .say = .{ .blocks = try a.dupe(Block, &.{.{ .text = .{ .text = s } }}) } };
}

fn useTool(a: Allocator, id: []const u8, input: u64) !Reply {
    const blocks = try a.dupe(Block, &.{try call(a, id, try std.fmt.allocPrint(a, "{{\"text\":\"out{s}\"}}", .{id}))});
    return .{ .say = .{ .blocks = blocks, .stop = .tool_use, .input = input } };
}

test "compact: a long conversation goes on after its summary" {
    var x: Compacting = undefined;
    try x.init(struct {
        fn f(a: Allocator) ![]const Reply {
            return a.dupe(Reply, &.{
                try useTool(a, "1", 10),                                      try useTool(a, "2", 95_000),
                try answers(a, "<analysis>x</analysis><summary>S</summary>"), try answers(a, "fin"),
            });
        }
    }.f);
    defer x.deinit();
    const r = try x.k.run();
    try std.testing.expectEqualStrings("fin", r.text);
    try std.testing.expectEqual(4, x.k.script.sent.items.len);
    // The small last round is shown to the summarizer too.
    const asked = try x.k.sentText(2);
    try std.testing.expect(std.mem.find(u8, asked, "|call:2|result:2=out2|u:CRITICAL: Respond with TEXT ONLY.") != null);
    const after = try x.k.sentText(3);
    try std.testing.expect(std.mem.startsWith(u8, after, "u:<system-reminder>env</system-reminder>|u:This session is being continued"));
    try std.testing.expect(std.mem.find(u8, after, "Summary:\nS\n\nContinue the conversation") != null);
    try std.testing.expect(std.mem.endsWith(u8, after, "kept verbatim for exact details.|call:2|result:2=out2|"));
    try std.testing.expect(std.mem.find(u8, after, "call:1") == null);
    const s = x.k.scope.compaction;
    try std.testing.expect(s.failures == 0 and s.turns_since.? == 0 and s.last_tokens == 11);
}

test "compact: failures stop it until the next prompt" {
    var x: Compacting = undefined;
    try x.init(struct {
        fn f(a: Allocator) ![]const Reply {
            var out: std.ArrayList(Reply) = .empty;
            const broken: Reply = .{ .fail = .{ .kind = .server, .message = "down" } };
            for ([_][]const u8{ "1", "2", "3", "4", "5" }, 0..) |id, i| {
                try out.append(a, try useTool(a, id, 99_000));
                if (i < 3) try out.append(a, broken);
            }
            try out.append(a, try answers(a, "fin"));
            return out.items;
        }
    }.f);
    defer x.deinit();
    try std.testing.expectEqualStrings("fin", (try x.k.run()).text);
    try std.testing.expectEqual(9, x.k.script.sent.items.len);
    try std.testing.expectEqual(3, x.k.scope.compaction.failures);
}

test "compact: configured max_failures controls auto-compact circuit breaker" {
    // max_failures = 1 stops after the first auto-compact failure.
    {
        var x: Compacting = undefined;
        try x.init(struct {
            fn f(a: Allocator) ![]const Reply {
                var out: std.ArrayList(Reply) = .empty;
                const broken: Reply = .{ .fail = .{ .kind = .server, .message = "down" } };
                try out.append(a, try useTool(a, "1", 99_000));
                try out.append(a, broken); // 1st auto-compact fails -> breaker opens
                try out.append(a, try useTool(a, "2", 99_000));
                try out.append(a, try answers(a, "fin"));
                return out.items;
            }
        }.f);
        defer x.deinit();
        x.m.limits.max_failures = 1;
        try std.testing.expectEqualStrings("fin", (try x.k.run()).text);
        try std.testing.expectEqual(@as(usize, 4), x.k.script.sent.items.len);
        try std.testing.expectEqual(@as(u32, 1), x.k.scope.compaction.failures);
    }
    // max_failures = 0 disables automatic compaction immediately.
    {
        var x: Compacting = undefined;
        try x.init(struct {
            fn f(a: Allocator) ![]const Reply {
                return a.dupe(Reply, &.{
                    try useTool(a, "1", 99_000),
                    try useTool(a, "2", 99_000),
                    try answers(a, "fin"),
                });
            }
        }.f);
        defer x.deinit();
        x.m.limits.max_failures = 0;
        try std.testing.expectEqualStrings("fin", (try x.k.run()).text);
        try std.testing.expectEqual(@as(usize, 3), x.k.script.sent.items.len);
        try std.testing.expectEqual(@as(u32, 0), x.k.scope.compaction.failures);
    }
}

test "compact: a chosen context window counts, not that of the model" {
    var x: Compacting = undefined;
    try x.init(struct {
        fn f(a: Allocator) ![]const Reply {
            return a.dupe(Reply, &.{ try useTool(a, "1", 10), try useTool(a, "2", 50_000), try answers(a, "<summary>S</summary>"), try answers(a, "fin") });
        }
    }.f);
    defer x.deinit();
    x.k.script.params.context_window = 60_000;
    try std.testing.expectEqualStrings("fin", (try x.k.run()).text);
    try std.testing.expectEqual(4, x.k.script.sent.items.len);
    try std.testing.expect(std.mem.find(u8, try x.k.sentText(3), "Summary:\nS") != null);
}

test "compact: a refusal or a draft does not replace the conversation" {
    var x: Compacting = undefined;
    try x.init(struct {
        fn f(a: Allocator) ![]const Reply {
            // Not `&.{...}`: that would point into this function.
            const refusal: Reply = .{ .say = .{ .blocks = try a.dupe(c.Block, &.{text("I can't help with that.")}), .stop = .refusal } };
            const draft: Reply = .{ .say = .{ .blocks = try a.dupe(c.Block, &.{text("<analysis>half")}), .stop = .max_tokens } };
            return a.dupe(Reply, &.{
                try useTool(a, "1", 10),     try useTool(a, "2", 99_000), refusal,
                try useTool(a, "3", 99_000), draft,                       draft,
                try answers(a, "fin"),
            });
        }
    }.f);
    defer x.deinit();
    try std.testing.expectEqualStrings("fin", (try x.k.run()).text);
    try std.testing.expectEqual(7, x.k.script.sent.items.len);
    try std.testing.expectEqual(2, x.k.scope.compaction.failures);
    try std.testing.expect(std.mem.find(u8, try x.k.sentText(6), "call:1") != null);
}

test "compact: a prompt that is too long" {
    const long: Reply = .{ .fail = .{ .kind = .prompt_too_long, .message = "too long" } };
    // The summary helps.
    var x: Compacting = undefined;
    try x.init(struct {
        fn f(a: Allocator) ![]const Reply {
            return a.dupe(Reply, &.{ try useTool(a, "1", 10), try useTool(a, "2", 2_000), long, try answers(a, "S"), try answers(a, "fin") });
        }
    }.f);
    try std.testing.expectEqualStrings("fin", (try x.k.run()).text);
    // The overflowing request must not grow again.
    try std.testing.expect(std.mem.find(u8, try x.k.sentText(3), "call:2") == null);
    try std.testing.expect(std.mem.find(u8, try x.k.sentText(4), "The summary was written without seeing them") != null);
    x.deinit();

    // It does not: the oldest rounds are left out, then it is an error.
    try x.init(struct {
        fn f(a: Allocator) ![]const Reply {
            return a.dupe(Reply, &.{ try useTool(a, "1", 10), try useTool(a, "2", 10), try useTool(a, "3", 10), try useTool(a, "4", 10), long });
        }
    }.f);
    defer x.deinit();
    const r = try x.k.run();
    try std.testing.expect(r.outcome == .err and r.err.?.kind == .prompt_too_long);
    try std.testing.expectEqualStrings("too long", x.k.message);
    const sent = x.k.script.sent.items.len;
    try std.testing.expectEqual(4 + 1 + 4 + 3, sent);
    const last = try x.k.sentText(sent - 1);
    try std.testing.expect(std.mem.startsWith(u8, last, "u:<system-reminder>env</system-reminder>|u:[earlier conversation truncated for compaction retry]|call:3|result:3=out3|call:4"));
}

test "compact: on request" {
    var x: Compacting = undefined;
    try x.init(struct {
        fn f(a: Allocator) ![]const Reply {
            return a.dupe(Reply, &.{ try answers(a, "one"), .{ .say = .{ .blocks = &.{} } }, try answers(a, "S") });
        }
    }.f);
    defer x.deinit();
    const Waiter = struct {
        done: bool = false,
        outcome: std.meta.Tag(compact.Outcome) = .failed,
        fn on(ctx: *anyopaque, _: *Runtime, o: compact.Outcome) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.* = .{ .done = true, .outcome = o };
        }
    };
    var early: Waiter = .{};
    x.m.compactNow(x.k.scope, "", .{ .ctx = &early, .func = Waiter.on });
    x.w.t.rt.pumpUntil(&early.done);
    try std.testing.expect(early.outcome == .nothing);
    _ = try x.k.run();
    var s: Waiter = .{};
    x.m.compactNow(x.k.scope, "keep names", .{ .ctx = &s, .func = Waiter.on });
    x.w.t.rt.pumpUntil(&s.done);
    try std.testing.expect(s.outcome == .done);
    // An empty answer is asked for once more.
    try std.testing.expectEqual(3, x.k.script.sent.items.len);
    try std.testing.expect(std.mem.find(u8, try x.k.sentText(1), "Additional Instructions:\nkeep names") != null);
    try std.testing.expect(std.mem.endsWith(u8, try x.k.sentText(2), "the work that it asks for.|"));
    const log = x.k.log.log();
    const now = try log.vtable.messages(log.ptr, x.w.arena.allocator(), null);
    try std.testing.expectEqual(1, now.len);
}

test "compact: long startup context keeps restored files across auto, overflow, and manual compaction" {
    const StartupProjector = struct {
        startup: instructions.StartupBlocks,
        fn project(ptr: *anyopaque, a: Allocator, messages: []const types.Message) Allocator.Error![]const types.Message {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return instructions.projectMessages(a, messages, self.startup);
        }
    };
    const makeStartupInput = struct {
        fn build(a: Allocator) ![]const c.PendingInput {
            const big_skills = try a.alloc(u8, 6_000);
            @memset(big_skills, 's');
            const skills_block = try std.fmt.allocPrint(a, "<system-reminder>\nThe following skills are available for use with the Skill tool:\n{s}\n</system-reminder>\n", .{big_skills});
            return a.dupe(c.PendingInput, &.{.{ .message = .{ .role = .user, .blocks = &.{
                .{ .text = .{ .text = "<system-reminder>\n# Environment\n</system-reminder>\n" } },
                .{ .text = .{ .text = skills_block } },
                .{ .text = .{ .text = "hi" } },
            } } }});
        }
    }.build;
    const makeLongInstructions = struct {
        fn build(a: Allocator) !instructions.StartupBlocks {
            const big_agents = try a.alloc(u8, 24_000);
            @memset(big_agents, 'a');
            const inst = try std.fmt.allocPrint(a, "<system-reminder>\nCodebase and user instructions are shown below. Be sure to adhere to these instructions. IMPORTANT: These instructions OVERRIDE any default behavior and you MUST follow them exactly as written.\n\n{s}\n</system-reminder>\n", .{big_agents});
            return .{ .instructions = inst };
        }
    }.build;
    const makeRestoreFile = struct {
        fn build(a: Allocator, io: std.Io, tmp: *std.testing.TmpDir) ![]const u8 {
            var body: std.ArrayList(u8) = .empty;
            for (0..900) |_| try body.appendSlice(a, "one is long\n");
            try tmp.dir.writeFile(io, .{ .sub_path = "b1.txt", .data = body.items });
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            return std.fs.path.join(a, &.{ root, "b1.txt" });
        }
    }.build;

    // 1. Overflow (reactive) compaction: pre_tokens (5_004) is smaller than startup
    // context (~7_500 tokens) and smaller than startup + summary + b1 (~11_400 tokens),
    // yet compaction must succeed and restore b1 (matching QC).
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const long_err: Reply = .{ .fail = .{ .kind = .prompt_too_long, .message = "too long" } };
        var x: Compacting = undefined;
        try x.init(struct {
            fn f(a: Allocator) ![]const Reply {
                return a.dupe(Reply, &.{
                    try useTool(a, "1", 10),
                    try useTool(a, "2", 5_000),
                    long_err,
                    try answers(a, "<summary>SUM</summary>"),
                    try answers(a, "fin"),
                });
            }
        }.f);
        defer x.deinit();
        const a = x.w.arena.allocator();
        const b1_path = try makeRestoreFile(a, x.w.t.rt.io, &tmp);
        try x.k.scope.read_state.put(b1_path, .{ .hash = @splat(0), .mtime_ms = 1, .full = true });
        var proj: StartupProjector = .{ .startup = try makeLongInstructions(a) };
        x.k.options.user = try makeStartupInput(a);
        x.k.options.project_messages = .{ .ptr = &proj, .func = StartupProjector.project };
        x.m.project_messages = .{ .ptr = &proj, .func = StartupProjector.project };

        try std.testing.expectEqualStrings("fin", (try x.k.run()).text);
        try std.testing.expectEqual(@as(usize, 5), x.k.script.sent.items.len);
        const after = try x.k.sentText(4);
        try std.testing.expect(std.mem.find(u8, after, "Summary:\nSUM") != null);
        try std.testing.expect(std.mem.find(u8, after, "Called the Read tool with the following input:") != null);
        try std.testing.expect(std.mem.find(u8, after, "1\tone is long") != null);
        try std.testing.expect(x.k.scope.read_state.get(b1_path) != null);
    }

    // 2. Automatic compaction with startup context larger than pre_tokens (8_000 in a
    // 20_000 window, threshold 7_500): must succeed, restore b1, and not compact again
    // on the immediate post-compact request.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var x: Compacting = undefined;
        try x.init(struct {
            fn f(a: Allocator) ![]const Reply {
                return a.dupe(Reply, &.{
                    try useTool(a, "1", 10),
                    try useTool(a, "2", 8_000),
                    try answers(a, "<summary>AUTO_SUM</summary>"),
                    try answers(a, "fin"),
                });
            }
        }.f);
        defer x.deinit();
        const a = x.w.arena.allocator();
        const b1_path = try makeRestoreFile(a, x.w.t.rt.io, &tmp);
        try x.k.scope.read_state.put(b1_path, .{ .hash = @splat(0), .mtime_ms = 1, .full = true });
        var proj: StartupProjector = .{ .startup = try makeLongInstructions(a) };
        x.k.script.params.context_window = 20_000;
        x.k.options.user = try makeStartupInput(a);
        x.k.options.project_messages = .{ .ptr = &proj, .func = StartupProjector.project };
        x.m.project_messages = .{ .ptr = &proj, .func = StartupProjector.project };

        try std.testing.expectEqualStrings("fin", (try x.k.run()).text);
        try std.testing.expectEqual(@as(usize, 4), x.k.script.sent.items.len);
        const after = try x.k.sentText(3);
        try std.testing.expect(std.mem.find(u8, after, "Summary:\nAUTO_SUM") != null);
        try std.testing.expect(std.mem.find(u8, after, "1\tone is long") != null);
        try std.testing.expectEqual(@as(u32, 0), x.k.scope.compaction.failures);
    }

    // 3. Manual compaction with long startup context succeeds and restores b1, while
    // a summary longer than pre_tokens is still rejected.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var x: Compacting = undefined;
        try x.init(struct {
            fn f(a: Allocator) ![]const Reply {
                const bloated = try a.alloc(u8, 40_000);
                @memset(bloated, 'z');
                return a.dupe(Reply, &.{
                    try answers(a, "one"),
                    try answers(a, bloated),
                    try answers(a, "<summary>MAN_SUM</summary>"),
                });
            }
        }.f);
        defer x.deinit();
        const a = x.w.arena.allocator();
        const b1_path = try makeRestoreFile(a, x.w.t.rt.io, &tmp);
        try x.k.scope.read_state.put(b1_path, .{ .hash = @splat(0), .mtime_ms = 1, .full = true });
        var proj: StartupProjector = .{ .startup = try makeLongInstructions(a) };
        x.k.options.user = try makeStartupInput(a);
        x.k.options.project_messages = .{ .ptr = &proj, .func = StartupProjector.project };
        x.m.project_messages = .{ .ptr = &proj, .func = StartupProjector.project };

        _ = try x.k.run();

        const Waiter = struct {
            done: bool = false,
            tag: std.meta.Tag(compact.Outcome) = .canceled,
            before: u64 = 0,
            after: u64 = 0,
            err: []const u8 = "",
            fn on(ctx: *anyopaque, _: *Runtime, o: compact.Outcome) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                s.done = true;
                s.tag = o;
                switch (o) {
                    .done => |d| {
                        s.before = d.before;
                        s.after = d.after;
                    },
                    .failed => |msg| s.err = msg,
                    else => {},
                }
            }
        };
        // Inflated summary (> pre_tokens) must still fail.
        var bad: Waiter = .{};
        x.m.compactNow(x.k.scope, "", .{ .ctx = &bad, .func = Waiter.on });
        x.w.t.rt.pumpUntil(&bad.done);
        try std.testing.expectEqual(std.meta.Tag(compact.Outcome).failed, bad.tag);
        try std.testing.expectEqualStrings("The summary is not shorter than the conversation.", bad.err);

        // Normal summary succeeds, reports conversation-only postTokens, and restores b1.
        var ok: Waiter = .{};
        x.m.compactNow(x.k.scope, "", .{ .ctx = &ok, .func = Waiter.on });
        x.w.t.rt.pumpUntil(&ok.done);
        try std.testing.expectEqual(std.meta.Tag(compact.Outcome).done, ok.tag);
        try std.testing.expect(ok.after < 500 and ok.after < ok.before);
        const log = x.k.log.log();
        const msgs = try log.vtable.messages(log.ptr, a, null);
        try std.testing.expectEqual(@as(usize, 2), msgs.len);
        const restored_text = msgs[1].blocks[1].text.text;
        try std.testing.expect(std.mem.find(u8, restored_text, "1\tone is long") != null);
    }

    // 4. Rapid-refill breaker still prevents compacting again and again when restored
    // files or startup context keep pushing subsequent turns over the threshold.
    {
        var x: Compacting = undefined;
        try x.init(struct {
            fn f(a: Allocator) ![]const Reply {
                return a.dupe(Reply, &.{
                    try useTool(a, "1", 10),
                    try useTool(a, "2", 50_000),
                    try answers(a, "<summary>S1</summary>"),
                    try useTool(a, "3", 50_000),
                    try answers(a, "<summary>S2</summary>"),
                    try useTool(a, "4", 50_000),
                    try answers(a, "<summary>S3</summary>"),
                    try useTool(a, "5", 50_000),
                    try answers(a, "<summary>S4</summary>"),
                    try useTool(a, "6", 50_000),
                    try answers(a, "fin"),
                });
            }
        }.f);
        defer x.deinit();
        x.k.script.params.context_window = 60_000;
        try std.testing.expectEqualStrings("fin", (try x.k.run()).text);
        try std.testing.expectEqual(@as(u8, 3), x.k.scope.compaction.rapid_refills);
        // After 3 rapid refills (4 total auto-compactions), the 5th over-threshold turn
        // proceeds directly to "fin" without compacting again.
        try std.testing.expectEqual(@as(usize, 11), x.k.script.sent.items.len);
    }

    // 5. Single-shot reactive overflow guard: if the post-compact request (with
    // restored b1) still overflows, reactive compaction does not run again and
    // falls back to round truncation.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const long_err: Reply = .{ .fail = .{ .kind = .prompt_too_long, .message = "too long" } };
        var x: Compacting = undefined;
        try x.init(struct {
            fn f(a: Allocator) ![]const Reply {
                return a.dupe(Reply, &.{
                    try useTool(a, "1", 10),
                    try useTool(a, "2", 5_000),
                    long_err,
                    try answers(a, "<summary>SUM</summary>"),
                    long_err,
                    try answers(a, "fin"),
                });
            }
        }.f);
        defer x.deinit();
        const a = x.w.arena.allocator();
        const b1_path = try makeRestoreFile(a, x.w.t.rt.io, &tmp);
        try x.k.scope.read_state.put(b1_path, .{ .hash = @splat(0), .mtime_ms = 1, .full = true });
        var proj: StartupProjector = .{ .startup = try makeLongInstructions(a) };
        x.k.options.user = try makeStartupInput(a);
        x.k.options.project_messages = .{ .ptr = &proj, .func = StartupProjector.project };
        x.m.project_messages = .{ .ptr = &proj, .func = StartupProjector.project };

        try std.testing.expectEqualStrings("fin", (try x.k.run()).text);
        // 6 requests: call 1, call 2, overflow, summary, post-compact overflow, truncated retry.
        try std.testing.expectEqual(@as(usize, 6), x.k.script.sent.items.len);
        try std.testing.expect(x.k.scope.compaction.reactive_used);
        try std.testing.expectEqual(@as(u8, 1), x.k.scope.compaction.truncations);
        const last = try x.k.sentText(5);
        try std.testing.expect(std.mem.find(u8, last, "[earlier conversation truncated for compaction retry]") != null);
    }
}

test "turn: waiting input joins after tool results only" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const calls = [_]Block{try call(w.arena.allocator(), "1", "{\"text\":\"x\"}")};
    var k: Talk = undefined;
    try k.init(&w, "s", &.{ .{ .say = .{ .blocks = &calls, .stop = .tool_use } }, .{ .say = .{ .blocks = &.{text("ok")} } } }, 0);
    defer k.deinit();
    var drained: u32 = 0;
    k.options.drain_input = .{ .ptr = &drained, .func = struct {
        fn f(ptr: *anyopaque, _: *c.Scope, a: Allocator, after_tools: bool) Allocator.Error![]const c.PendingInput {
            if (!after_tools) return &.{};
            @as(*u32, @ptrCast(@alignCast(ptr))).* += 1;
            return a.dupe(c.PendingInput, &also_input);
        }
    }.f };
    _ = try k.run();
    try std.testing.expectEqual(1, drained);
    try std.testing.expectEqualStrings("u:hi|call:1|result:1=x|u:also|", try k.sentText(1));
}

test "turn: nothing is sent before the log is durable" {
    const Slow = struct {
        inner: c.SessionLog,
        waiting: ?Runtime.Cont = null,

        fn log(s: *@This()) c.SessionLog {
            return .{ .ptr = s, .vtable = &.{ .append = append, .barrier = barrier, .messages = messages, .tip = tip } };
        }
        fn self(p: *anyopaque) *@This() {
            return @ptrCast(@alignCast(p));
        }
        fn append(p: *anyopaque, e: c.Entry) c.SessionLog.Error!void {
            return self(p).inner.vtable.append(self(p).inner.ptr, e);
        }
        fn messages(p: *anyopaque, a: Allocator, leaf: ?c.Uuid) c.SessionLog.Error![]const c.Message {
            return self(p).inner.vtable.messages(self(p).inner.ptr, a, leaf);
        }
        fn tip(p: *anyopaque) ?c.Uuid {
            return self(p).inner.vtable.tip(self(p).inner.ptr);
        }
        fn barrier(p: *anyopaque, cont: Runtime.Cont) void {
            self(p).waiting = cont;
        }
        /// Lets the pending barrier through after some idle time.
        fn release(s: *@This(), rt: *Runtime) void {
            while (s.waiting == null) rt.pumpOnce();
            for (0..5) |_| {
                rt.complete(.{}, .{}); // an empty round
                rt.pumpOnce();
            }
            const cont = s.waiting.?;
            s.waiting = null;
            rt.complete(cont, .{});
        }
    };
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const calls = [_]Block{try call(w.arena.allocator(), "1", "{\"text\":\"x\"}")};
    var k: Talk = undefined;
    try k.init(&w, "s", &.{ .{ .say = .{ .blocks = &calls, .stop = .tool_use } }, .{ .say = .{ .blocks = &.{text("ok")} } } }, 0);
    defer k.deinit();
    var slow: Slow = .{ .inner = k.log.log() };
    try Turn.start(w.t.rt, &w.svc, k.scope, slow.log(), k.options);
    while (slow.waiting == null) w.t.rt.pumpOnce();
    try std.testing.expectEqual(0, k.script.sent.items.len);
    slow.release(w.t.rt);
    while (slow.waiting == null) w.t.rt.pumpOnce();
    try std.testing.expect(std.mem.find(u8, w.out.items, "U:x") == null); // the tool did not run yet
    slow.release(w.t.rt);
    slow.release(w.t.rt);
    w.t.rt.pumpUntil(&k.done);
    try std.testing.expectEqualStrings("ok", k.result.text);
}

test "turn: three Turns run independently" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var gate = false;
    var a: Talk = undefined;
    try a.init(&w, "a", &.{.{ .say = .{ .blocks = &.{ text("a1"), text("a2") } } }}, 0);
    defer a.deinit();
    var b: Talk = undefined;
    try b.init(&w, "b", &.{.{ .say = .{ .blocks = &.{ text("b1"), text("b2") } } }}, 0);
    defer b.deinit();
    b.script.gate = &gate; // stuck in `select`
    var d: Talk = undefined;
    try d.init(&w, "d", &.{.hang}, 0);
    defer d.deinit();
    for ([_]*Talk{ &a, &b, &d }) |k| try k.start();
    try std.testing.expectError(error.Busy, a.start());
    w.t.rt.pumpUntil(&a.done);
    try std.testing.expectEqualStrings("a1a2", a.result.text);
    try std.testing.expect(!b.done and !d.done);
    d.scope.cancel.set();
    w.t.rt.pumpUntil(&d.done);
    try std.testing.expect(!b.done and d.result.outcome == .aborted);
    gate = true;
    w.t.rt.pumpUntil(&b.done);
    try std.testing.expectEqualStrings("b1b2", b.result.text);
}

test "turn: an agent asks with its own model, effort and parent" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    var k: Talk = undefined;
    try k.init(&w, "s", &.{
        .{ .say = .{ .blocks = &.{try call(a, "1", "{\"text\":\"x\"}")}, .stop = .tool_use } },
        .{ .say = .{ .blocks = &.{text("done")} } },
    }, 0);
    defer k.deinit();
    const parent = k.scope;
    const used: c.Selection = .{ .provider = &config, .model = &model, .params = .{ .top_k = 7 } };
    parent.selection = &used;
    k.scope = try Scope.create(w.t.rt, .{ .session_id = "s", .model_key = "p/own", .effort = "2000", .temperature = 0.25, .cwd = "/w", .tools = w.view, .parent = parent, .agent_id = "a1", .max_turns = 0 });
    parent.selection = null;
    parent.release();
    try std.testing.expectEqual(.end_turn, (try k.run()).outcome);
    const asked = k.script.asked.?;
    try std.testing.expect(asked.purpose == .subagent and asked.temperature.? == 0.25);
    try std.testing.expectEqualStrings("p/own", asked.requested_key.?);
    try std.testing.expectEqualStrings("2000", asked.effort.?);
    try std.testing.expectEqualStrings("p/m", asked.parent.?.model.key);
    try std.testing.expect(asked.parent.?.model != &model and asked.parent.?.params.top_k.? == 7);
    // Two requests and one call; nothing points into the finished Turn.
    try std.testing.expectEqual(20, k.scope.usage.total().input);
    try std.testing.expect(k.scope.tool_uses == 1 and k.scope.selection == null);
}

test "compact: an agent is summarized by its own model and told on its own" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var k: Talk = undefined;
    try k.init(&w, "s", &.{ .{ .say = .{ .blocks = &.{text(&@as([4000]u8, @splat('a')))} } }, .{ .say = .{ .blocks = &.{text("<summary>S</summary>")} } } }, 0);
    defer k.deinit();
    const parent = k.scope;
    const used: c.Selection = .{ .provider = &config, .model = &model, .params = .{} };
    parent.selection = &used;
    k.scope = try Scope.create(w.t.rt, .{ .session_id = "s", .cwd = "/w", .tools = w.view, .parent = parent, .agent_id = "a1", .max_turns = 0 });
    parent.selection = null;
    parent.release();
    _ = try k.run();
    const T = struct {
        told: usize = 0,
        done: bool = false,
        fn retell(ptr: *anyopaque, a: Allocator, _: []const types.Message) Allocator.Error![]const []const u8 {
            const t: *@This() = @ptrCast(@alignCast(ptr));
            t.told += 1;
            return a.dupe([]const u8, &.{"agents and skills"});
        }
        fn compacted(ptr: *anyopaque, _: *Runtime, o: compact.Outcome) void {
            const t: *@This() = @ptrCast(@alignCast(ptr));
            t.done = o == .done;
        }
    };
    var t: T = .{};
    var m: Compactor = .{ .rt = w.t.rt, .svc = &w.svc, .log = k.log.log(), .system = &.{}, .retell = .{ .ptr = &t, .func = T.retell } };
    m.compactNow(k.scope, "", .{ .ctx = &t, .func = T.compacted });
    w.t.rt.pumpUntil(&t.done);
    try std.testing.expect(t.told == 1);
    try std.testing.expect(k.script.asked.?.purpose == .compact);
    try std.testing.expectEqualStrings("p/m", k.script.asked.?.parent.?.model.key);
}

test "compact: an idle agent keeps a model of its own" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var k: Talk = undefined;
    try k.init(&w, "s", &.{ .{ .say = .{ .blocks = &.{text(&@as([4000]u8, @splat('a')))} } }, .{ .say = .{ .blocks = &.{text("<summary>S</summary>")} } } }, 0);
    defer k.deinit();
    const parent = k.scope;
    const used: c.Selection = .{ .provider = &config, .model = &model, .params = .{} };
    parent.selection = &used;
    k.scope = try Scope.create(w.t.rt, .{ .session_id = "s", .model_key = "p/own", .cwd = "/w", .tools = w.view, .parent = parent, .agent_id = "a1", .max_turns = 0 });
    parent.selection = null;
    parent.release();
    _ = try k.run();
    const T = struct {
        fn compacted(ptr: *anyopaque, _: *Runtime, _: compact.Outcome) void {
            @as(*bool, @ptrCast(ptr)).* = true;
        }
    };
    var done = false;
    var m: Compactor = .{ .rt = w.t.rt, .svc = &w.svc, .log = k.log.log(), .system = &.{} };
    m.compactNow(k.scope, "", .{ .ctx = &done, .func = T.compacted });
    w.t.rt.pumpUntil(&done);
    const asked = k.script.asked.?;
    try std.testing.expect(asked.purpose == .compact and asked.parent == null);
    try std.testing.expectEqualStrings("p/own", asked.main_key);
}

test "turn: an agent started while its parent is idle uses the model of the parent" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var k: Talk = undefined;
    try k.init(&w, "s", &.{.{ .say = .{ .blocks = &.{text("done")} } }}, 0);
    defer k.deinit();
    const parent = k.scope;
    parent.model_key = "p/m";
    k.scope = try Scope.create(w.t.rt, .{ .session_id = "s", .cwd = "/w", .tools = w.view, .parent = parent, .agent_id = "a1", .max_turns = 0 });
    parent.release();
    try std.testing.expectEqual(.end_turn, (try k.run()).outcome);
    try std.testing.expect(k.script.asked.?.requested_key == null);
    try std.testing.expectEqualStrings("p/m", k.script.asked.?.main_key);
}

test "turn: canceling the parent ends every child" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var talks: [3]Talk = undefined;
    for (&talks, [_][]const u8{ "a", "b", "d" }) |*k, name| {
        try k.init(&w, name, &.{.hang}, 0);
        k.scope.cancel.parent = if (k == &talks[0]) &w.t.rt.root_cancel else &talks[0].scope.cancel;
        try k.start();
    }
    defer for (&talks) |*k| k.deinit();
    talks[0].scope.cancel.set();
    for (&talks) |*k| {
        w.t.rt.pumpUntil(&k.done);
        try std.testing.expectEqual(c.Outcome.aborted, k.result.outcome);
    }
}

const sample_img_block: Block = .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "iVBORw0KGgoAAAANSUhEUgAAAAsAAAALCAYAAACprHcmAAAACXBIWXMAAAPoAAAD6AG1e1JrAAAAFklEQVR4nGO4oyHyn1jMMKpYY2iHBgB1vfzgoM5voQAAAABJRU5ErkJggg==" } } };
const img_user_input = [_]c.PendingInput{.{ .message = .{ .role = .user, .blocks = &.{ sample_img_block, text("describe") } } }};

test "turn: refused user image 400 retries once with placeholder, notifies user, and persists" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const img_400 = try errors.describe(a, .{ .http = .{
        .operation = "op",
        .status = 400,
        .body = "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Could not process image\"}}",
    } }, "");
    var k: Talk = undefined;
    try k.init(&w, "s", &.{
        .{ .fail = img_400 },
        .{ .say = .{ .blocks = &.{text("omitted ok")} } },
        .{ .say = .{ .blocks = &.{text("turn 2 ok")} } },
        .{ .say = .{ .blocks = &.{text("turn 3 ok")} } },
    }, 0);
    defer k.deinit();
    k.script.first_model = &vision_model;
    k.options.user = &img_user_input;

    // Turn 1: initial request has image -> 400 -> retried once with placeholder -> succeeds.
    const r1 = try k.run();
    try std.testing.expectEqual(c.Outcome.end_turn, r1.outcome);
    try std.testing.expectEqualStrings("omitted ok", r1.text);
    try std.testing.expectEqual(@as(u32, 1), r1.num_turns);
    try std.testing.expectEqual(@as(usize, 2), k.script.sent.items.len);
    try std.testing.expect(history.hasImages(k.script.sent.items[0].messages));
    try std.testing.expect(!history.hasImages(k.script.sent.items[1].messages));
    try std.testing.expectEqualStrings(recovery.omitted_image_placeholder, k.script.sent.items[1].messages[0].blocks[0].text.text);
    try std.testing.expect(k.scope.recovery.strip_images_through != null);
    try std.testing.expect(std.mem.find(u8, r1.note, "Warning: the model provider rejected image content") != null);
    try std.testing.expect(std.mem.find(u8, r1.note, "Could not process image") != null);
    try std.testing.expect(w.systems.items.len == 1 and std.mem.eql(u8, w.systems.items[0], "image_omitted"));

    // Turn 2 (text follow-up): refused image from Turn 1 stays omitted on first attempt.
    k.options.user = &hi_input;
    const r2 = try k.run();
    try std.testing.expectEqual(c.Outcome.end_turn, r2.outcome);
    try std.testing.expectEqualStrings("turn 2 ok", r2.text);
    try std.testing.expectEqual(@as(usize, 3), k.script.sent.items.len);
    try std.testing.expect(!history.hasImages(k.script.sent.items[2].messages));
    try std.testing.expectEqualStrings(recovery.omitted_image_placeholder, k.script.sent.items[2].messages[0].blocks[0].text.text);

    // Turn 3 (new valid image): Turn 1 image stays omitted, Turn 3 new image is sent.
    k.options.user = &img_user_input;
    const r3 = try k.run();
    try std.testing.expectEqual(c.Outcome.end_turn, r3.outcome);
    try std.testing.expectEqualStrings("turn 3 ok", r3.text);
    try std.testing.expectEqual(@as(usize, 4), k.script.sent.items.len);
    const msgs3 = k.script.sent.items[3].messages;
    try std.testing.expect(msgs3[0].blocks[0] == .text);
    try std.testing.expect(msgs3[msgs3.len - 1].blocks[0] == .image);
}

test "turn: refused tool-result and MCP-style image recovers and persists" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const img_400 = try errors.describe(a, .{ .http = .{
        .operation = "op",
        .status = 400,
        .body = "{\"error\":{\"message\":\"Invalid image data\"}}",
    } }, "");
    // Register a fake tool that returns [text, image] like MCP / Read.
    const ImgTool = struct {
        fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
            return .{ .read_only = true, .concurrency_safe = true };
        }
        fn validate(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
            return null;
        }
        fn target(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
            return .{ .tool = "Img", .kind = .none, .default = .allow };
        }
        fn run(_: *anyopaque, call_arg: *c.ToolCall, cont: c.ToolCont) void {
            var arr = json.emptyArray(call_arg.arena);
            json.push(&arr, json.object(call_arg.arena, .{ .type = "text", .text = "mcp caption" }) catch unreachable) catch unreachable;
            json.push(&arr, json.object(call_arg.arena, .{
                .type = "image",
                .source = .{ .type = "base64", .media_type = "image/png", .data = sample_img_block.image.base64.data },
            }) catch unreachable) catch unreachable;
            const res: c.ToolResult = .{ .content = arr };
            cont.func(cont.ctx, call_arg.scope.rt, &res);
        }
        const vt: c.Tool.VTable = .{ .traits = traits, .validate = validate, .permission_target = target, .run = run };
    };
    try w.registry.setOwned(.builtin, &.{.{
        .ptr = @ptrCast(@constCast(&ImgTool.vt)),
        .spec = .{ .name = "Img", .description = "returns image", .input_schema = json.emptyObject() },
        .vtable = &ImgTool.vt,
    }});
    w.view = try .mainView(a, &w.registry, .{});

    const tool_call: Block = .{ .tool_use = .{ .id = "t1", .name = "Img", .input = json.emptyObject() } };
    var k: Talk = undefined;
    try k.init(&w, "s", &.{
        .{ .say = .{ .blocks = &.{tool_call}, .stop = .tool_use } },
        .{ .fail = img_400 },
        .{ .say = .{ .blocks = &.{text("recovered after tool image")} } },
    }, 0);
    defer k.deinit();
    k.script.first_model = &vision_model;

    const r = try k.run();
    try std.testing.expectEqual(c.Outcome.end_turn, r.outcome);
    try std.testing.expectEqualStrings("recovered after tool image", r.text);
    try std.testing.expectEqual(@as(usize, 3), k.script.sent.items.len);
    try std.testing.expect(history.hasImages(k.script.sent.items[1].messages));
    try std.testing.expect(!history.hasImages(k.script.sent.items[2].messages));
    const tool_res = k.script.sent.items[2].messages[2].blocks[0].tool_result.content.array.items;
    try std.testing.expectEqualStrings("mcp caption", json.str(tool_res[0], "text"));
    try std.testing.expectEqualStrings(recovery.omitted_image_placeholder, json.str(tool_res[1], "text"));
    try std.testing.expect(k.scope.recovery.strip_images_through != null);
}

test "turn: HTTP 413 with image strips once and falls through to on_overflow if still 413" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const e413 = try errors.describe(a, .{ .http = .{
        .operation = "op",
        .status = 413,
        .body = "{\"error\":{\"message\":\"Request Entity Too Large\"}}",
    } }, "");

    // Case 1: 413 recovered by stripping image.
    var k1: Talk = undefined;
    try k1.init(&w, "s1", &.{ .{ .fail = e413 }, .{ .say = .{ .blocks = &.{text("413 ok")} } } }, 0);
    defer k1.deinit();
    k1.script.first_model = &vision_model;
    k1.options.user = &img_user_input;
    const r1 = try k1.run();
    try std.testing.expectEqual(c.Outcome.end_turn, r1.outcome);
    try std.testing.expectEqualStrings("413 ok", r1.text);
    try std.testing.expect(k1.scope.recovery.strip_images_through != null);

    // Case 2: stripped retry still gets 413 -> does not commit, falls through to on_overflow.
    const OverflowSpy = struct {
        rt: *Runtime,
        called: usize = 0,
        fn hook(s: *@This()) c.OnOverflow {
            return .{ .ptr = s, .func = on };
        }
        fn on(ptr: *anyopaque, _: *c.Scope, e: types.ModelError, cont: c.BeforeRequestCont) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.called += 1;
            cont.func(cont.ctx, s.rt, .{ .fail = e });
        }
    };
    var spy: OverflowSpy = .{ .rt = w.t.rt };
    var k2: Talk = undefined;
    try k2.init(&w, "s2", &.{ .{ .fail = e413 }, .{ .fail = e413 } }, 0);
    defer k2.deinit();
    k2.script.first_model = &vision_model;
    k2.options.user = &img_user_input;
    k2.options.on_overflow = spy.hook();
    const r2 = try k2.run();
    try std.testing.expectEqual(c.Outcome.err, r2.outcome);
    try std.testing.expectEqual(@as(usize, 2), k2.script.sent.items.len);
    try std.testing.expectEqual(@as(usize, 1), spy.called);
    try std.testing.expect(k2.scope.recovery.strip_images_through == null);
}

test "turn: unrelated 400 with image fails immediately with original message" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const unrelated = try errors.describe(a, .{ .http = .{
        .operation = "op",
        .status = 400,
        .body = "{\"error\":{\"message\":\"Invalid parameter: temperature must be between 0 and 2\"}}",
    } }, "");
    var k: Talk = undefined;
    try k.init(&w, "s", &.{.{ .fail = unrelated }}, 0);
    defer k.deinit();
    k.script.first_model = &vision_model;
    k.options.user = &img_user_input;

    const r = try k.run();
    try std.testing.expectEqual(c.Outcome.err, r.outcome);
    try std.testing.expectEqual(@as(usize, 1), k.script.sent.items.len);
    try std.testing.expect(std.mem.find(u8, r.err.?.message, "temperature must be between 0 and 2") != null);
    try std.testing.expect(k.scope.recovery.strip_images_through == null);
    try std.testing.expectEqualStrings("", r.note);
}

test "turn: stripped image placeholders encode cleanly on all four wire protocols" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tool_content = json.emptyArray(a);
    try json.push(&tool_content, try json.object(a, .{ .type = "text", .text = "caption" }));
    try json.push(&tool_content, try json.object(a, .{
        .type = "image",
        .source = .{ .type = "base64", .media_type = "image/png", .data = sample_img_block.image.base64.data },
    }));
    const raw_msgs = [_]types.Message{
        .{ .role = .user, .blocks = &.{ sample_img_block, text("hi") } },
        .{ .role = .assistant, .blocks = &.{.{ .tool_use = .{ .id = "c1", .name = "Img", .input = json.emptyObject() } }} },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .tool_use_id = "c1", .content = tool_content } }} },
    };
    const stripped = try history.stripImages(a, &raw_msgs, recovery.omitted_image_placeholder);
    const cancel: c.Cancel = .{};
    for ([_]providers.Protocol{ .chat, .responses, .messages, .gemini }) |proto| {
        const p: providers.ProviderConfig = .{
            .id = "p",
            .base_url = "http://localhost",
            .api_key = "k",
            .protocol = proto,
            .auth = .bearer,
            .default_model = "m",
            .models = &.{},
        };
        const req: types.Request = .{
            .session_id = "s",
            .request_id = "r",
            .system = &.{},
            .messages = stripped,
            .tools = &.{},
            .cancel = &cancel,
        };
        const body = try wire.encode(a, .{ .provider = &p, .model = &vision_model, .params = .{} }, req);
        try std.testing.expect(std.mem.find(u8, body, sample_img_block.image.base64.data) == null);
        try std.testing.expect(std.mem.find(u8, body, "\"image_url\"") == null);
        try std.testing.expect(std.mem.find(u8, body, "\"input_image\"") == null);
        try std.testing.expect(std.mem.find(u8, body, "\"inlineData\"") == null);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, body, recovery.omitted_image_placeholder));
    }
}

test "turn: recovery retry skips auto-compaction so pending watermark stays valid" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const img_400 = try errors.describe(a, .{ .http = .{
        .operation = "op",
        .status = 400,
        .body = "{\"error\":{\"message\":\"Could not process image\"}}",
    } }, "");
    var k: Talk = undefined;
    try k.init(&w, "s", &.{
        .{ .say = .{ .blocks = &.{text("prior")} } },
        .{ .fail = img_400 },
        .{ .say = .{ .blocks = &.{text("recovered without compact")} } },
    }, 0);
    defer k.deinit();
    k.script.first_model = &vision_model;
    // Small window so auto-compaction would fire if `Compactor.check` did not skip `req.recovering`.
    k.script.params.context_window = 10_000;
    k.script.params.max_output_tokens = 2_000;
    var compactor: Compactor = .{ .rt = w.t.rt, .svc = &w.svc, .log = k.log.log(), .system = &.{} };
    const hooks = [_]c.BeforeRequest{compactor.beforeRequest()};
    k.options.before_request = &hooks;
    k.options.on_overflow = compactor.onOverflow();

    // Turn 1 seeds an assistant answer; then mark `fresh = true` and `last_tokens` above threshold.
    _ = try k.run();
    k.scope.compaction.fresh = true;
    k.scope.compaction.last_tokens = 9_500;
    k.options.user = &img_user_input;

    const r = try k.run();
    try std.testing.expectEqual(c.Outcome.end_turn, r.outcome);
    try std.testing.expectEqualStrings("recovered without compact", r.text);
    // Only 3 model requests total (Turn 1, Turn 2 failed 400, Turn 2 stripped retry) — no compaction summary request.
    try std.testing.expectEqual(@as(usize, 3), k.script.sent.items.len);
    try std.testing.expect(!history.hasImages(k.script.sent.items[2].messages));
    try std.testing.expect(k.scope.recovery.strip_images_through != null);
}

test "turn: malformed tool_use retries once across text, thinking, and empty responses and resets after recovery" {
    const Case = struct { blocks: []const Block };
    for ([_]Case{
        .{ .blocks = &.{text("let me look")} },
        .{ .blocks = &.{.{ .thinking = .{ .text = "hmm" } }} },
        .{ .blocks = &.{} },
    }) |case| {
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        var k: Talk = undefined;
        try k.init(&w, "s", &.{
            .{ .say = .{ .blocks = case.blocks, .stop = .tool_use } },
            .{ .say = .{ .blocks = &.{text("fixed")} } },
        }, 0);
        defer k.deinit();
        const r = try k.run();
        try std.testing.expectEqual(c.Outcome.end_turn, r.outcome);
        try std.testing.expectEqual(@as(u32, 2), r.num_turns);
        try std.testing.expectEqual(types.StopReason.end_turn, r.stop_reason.?);
        // The malformed first attempt's text must not leak into the final result.
        try std.testing.expectEqualStrings("fixed", r.text);
        try std.testing.expectEqual(@as(usize, 2), k.script.sent.items.len);
        const retry_msgs = k.script.sent.items[1].messages;
        const last_user = retry_msgs[retry_msgs.len - 1];
        try std.testing.expectEqual(types.Role.user, last_user.role);
        try std.testing.expectEqualStrings(
            "Your tool call was malformed and could not be parsed. Please retry.",
            last_user.blocks[last_user.blocks.len - 1].text.text,
        );
    }

    // Recovery resets the retry flag so a later malformed response in the same Turn can retry again.
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    var k: Talk = undefined;
    try k.init(&w, "s", &.{
        .{ .say = .{ .blocks = &.{text("bad 1")}, .stop = .tool_use } },
        .{ .say = .{ .blocks = &.{try call(a, "c1", "{\"text\":\"ok\"}")}, .stop = .tool_use } },
        .{ .say = .{ .blocks = &.{text("bad 2")}, .stop = .tool_use } },
        .{ .say = .{ .blocks = &.{text("done")} } },
    }, 0);
    defer k.deinit();
    const r = try k.run();
    try std.testing.expectEqual(c.Outcome.end_turn, r.outcome);
    try std.testing.expectEqual(@as(u32, 4), r.num_turns);
    try std.testing.expectEqualStrings("done", r.text);
}

test "turn: malformed tool_use fails with MALFORMED_TOOL_USE_EXHAUSTED and fires StopFailure" {
    const HookSpy = struct {
        stop_fired: u32 = 0,
        stop_failure_fired: u32 = 0,
        err_kind: []const u8 = "",
        err_details: []const u8 = "",
        last_msg: []const u8 = "",
        arena: Allocator,
        fn hooks(s: *@This()) c.Hooks {
            return .{ .ptr = s, .fire = fire };
        }
        fn fire(ptr: *anyopaque, _: *c.Scope, event: c.HookEvent, input: json.Value, cont: c.HookCont) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (event == .Stop) s.stop_fired += 1;
            if (event == .StopFailure) {
                s.stop_failure_fired += 1;
                s.err_kind = s.arena.dupe(u8, json.str(input, "error")) catch "";
                s.err_details = s.arena.dupe(u8, json.str(input, "error_details")) catch "";
                s.last_msg = s.arena.dupe(u8, json.str(input, "last_assistant_message")) catch "";
            }
            const empty: c.HookOutcome = .{};
            cont.func(cont.ctx, undefined, &empty);
        }
    };
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var spy: HookSpy = .{ .arena = w.arena.allocator() };
    w.svc.hooks = spy.hooks();
    var k: Talk = undefined;
    try k.init(&w, "s", &.{
        .{ .say = .{ .blocks = &.{text("first broken")}, .stop = .tool_use } },
        .{ .say = .{ .blocks = &.{text("second broken")}, .stop = .tool_use } },
    }, 0);
    defer k.deinit();
    const r = try k.run();
    try std.testing.expectEqual(c.Outcome.err, r.outcome);
    try std.testing.expectEqual(@as(u32, 2), r.num_turns);
    try std.testing.expectEqual(types.StopReason.tool_use, r.stop_reason.?);
    try std.testing.expectEqual(@as(?u32, 500), r.numeric_code);
    try std.testing.expectEqual(types.ErrorKind.invalid_request, r.err.?.kind);
    try std.testing.expectEqualStrings("MALFORMED_TOOL_USE_EXHAUSTED", r.err.?.code.?);
    try std.testing.expectEqualStrings("The model's tool call could not be parsed (retry also failed).", r.err.?.message);
    try std.testing.expectEqual(@as(u32, 0), spy.stop_fired);
    try std.testing.expectEqual(@as(u32, 1), spy.stop_failure_fired);
    try std.testing.expectEqualStrings("invalid_request", spy.err_kind);
    try std.testing.expectEqualStrings("The model's tool call could not be parsed (retry also failed).", spy.err_details);
    try std.testing.expectEqualStrings("second broken", spy.last_msg);

    // When the exhausted retry carries no text (thinking-only), StopFailure omits last_assistant_message
    // rather than leaking text from the first attempt.
    var w2: World = undefined;
    try w2.init();
    defer w2.deinit();
    var spy2: HookSpy = .{ .arena = w2.arena.allocator() };
    w2.svc.hooks = spy2.hooks();
    var k2: Talk = undefined;
    try k2.init(&w2, "s", &.{
        .{ .say = .{ .blocks = &.{text("first broken")}, .stop = .tool_use } },
        .{ .say = .{ .blocks = &.{.{ .thinking = .{ .text = "hmm" } }}, .stop = .tool_use } },
    }, 0);
    defer k2.deinit();
    const r2 = try k2.run();
    try std.testing.expectEqual(c.Outcome.err, r2.outcome);
    try std.testing.expectEqual(@as(u32, 1), spy2.stop_failure_fired);
    try std.testing.expectEqualStrings("", spy2.last_msg);
}

test "turn: partial stream interruption resets malformed tool_use retry budget" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const partial_blocks = [_]Block{text("partial")};
    var k: Talk = undefined;
    try k.init(&w, "s", &.{
        .{ .say = .{ .blocks = &.{text("bad 1")}, .stop = .tool_use } },
        .{ .broken = .{ .blocks = &partial_blocks, .err = .{
            .kind = .network,
            .message = "cut",
            .interruption = .ended_early,
            .partial = .{ .id = "id", .model = "m", .blocks = &partial_blocks, .stop_reason = null, .usage = .{}, .request_id = "" },
        } } },
        .{ .say = .{ .blocks = &.{text("bad 2")}, .stop = .tool_use } },
        .{ .say = .{ .blocks = &.{text("recovered")} } },
    }, 0);
    defer k.deinit();
    const r = try k.run();
    try std.testing.expectEqual(c.Outcome.end_turn, r.outcome);
    try std.testing.expectEqual(@as(u32, 4), r.num_turns);
    try std.testing.expectEqualStrings("recovered", r.text);
}

test "turn: malformed tool_use skips retry when disabled, at max_turns, or with no tools" {
    const Reason = enum { disabled, max_turns, no_tools };
    for ([_]Reason{ .disabled, .max_turns, .no_tools }) |reason| {
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        var k: Talk = undefined;
        try k.init(&w, "s", &.{
            .{ .say = .{ .blocks = &.{text("let me look")}, .stop = .tool_use } },
            .{ .say = .{ .blocks = &.{text("should not run")} } },
        }, if (reason == .max_turns) 1 else 0);
        defer k.deinit();
        if (reason == .disabled) k.options.disable_malformed_tool_use_retry = true;
        const empty_view: c.ToolView = .{};
        if (reason == .no_tools) k.scope.tools = &empty_view;
        const r = try k.run();
        try std.testing.expectEqual(c.Outcome.err, r.outcome);
        try std.testing.expectEqual(@as(u32, 1), r.num_turns);
        try std.testing.expectEqual(@as(usize, 1), k.script.sent.items.len);
        try std.testing.expectEqual(types.StopReason.tool_use, r.stop_reason.?);
        try std.testing.expectEqual(@as(?u32, 500), r.numeric_code);
        try std.testing.expectEqualStrings("MALFORMED_TOOL_USE", r.err.?.code.?);
        try std.testing.expectEqualStrings("The model's tool call could not be parsed.", r.err.?.message);
    }
}

test "turn: real tool call with non-tool_use stop_reason still executes" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    var k: Talk = undefined;
    try k.init(&w, "s", &.{
        .{ .say = .{ .blocks = &.{try call(a, "c1", "{\"text\":\"ping\"}")}, .stop = .end_turn } },
        .{ .say = .{ .blocks = &.{text("done")}, .stop = .end_turn } },
    }, 0);
    defer k.deinit();
    const r = try k.run();
    try std.testing.expectEqual(c.Outcome.end_turn, r.outcome);
    try std.testing.expectEqual(@as(u32, 2), r.num_turns);
    try std.testing.expectEqual(@as(u32, 1), k.scope.tool_uses);
    try std.testing.expectEqualStrings("done", r.text);
}

test "turn: concurrent permission_denied frames keep call order" {
    const OutOfOrderHooks = struct {
        held_ctx: ?*anyopaque = null,
        held_fn: ?*const fn (?*anyopaque, *Runtime, *const c.HookOutcome) void = null,

        fn hooks(s: *@This()) c.Hooks {
            return .{ .ptr = s, .fire = fire };
        }

        fn fire(ptr: *anyopaque, scope: *c.Scope, event: c.HookEvent, input: json.Value, cont: c.HookCont) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (event != .PreToolUse) {
                const empty: c.HookOutcome = .{};
                return cont.func(cont.ctx, scope.rt, &empty);
            }
            const id = json.str(input, "tool_use_id");
            if (std.mem.eql(u8, id, "c0")) {
                s.held_ctx = cont.ctx;
                s.held_fn = cont.func;
                return;
            }
            if (std.mem.eql(u8, id, "c1")) {
                const deny1: c.HookOutcome = .{ .ran = true, .decision = .deny, .reason = "deny c1" };
                cont.func(cont.ctx, scope.rt, &deny1);
                const deny0: c.HookOutcome = .{ .ran = true, .decision = .deny, .reason = "deny c0" };
                s.held_fn.?(s.held_ctx, scope.rt, &deny0);
                return;
            }
            const allow: c.HookOutcome = .{ .ran = true, .decision = .allow };
            cont.func(cont.ctx, scope.rt, &allow);
        }
    };
    const Recorder = struct {
        a: Allocator,
        events: std.ArrayList([]const u8) = .empty,

        fn emit(ptr: *anyopaque, _: *const c.Scope, f: c.Frame) void {
            const r: *@This() = @ptrCast(@alignCast(ptr));
            switch (f) {
                .system => |v| if (std.mem.eql(u8, json.str(v, "subtype"), "permission_denied")) {
                    const tag = std.fmt.allocPrint(r.a, "deny:{s}", .{json.str(v, "tool_use_id")}) catch return;
                    r.events.append(r.a, tag) catch {};
                },
                .user => |u| if (u.block == .tool_result) {
                    const tag = std.fmt.allocPrint(r.a, "res:{s}", .{u.block.tool_result.tool_use_id}) catch return;
                    r.events.append(r.a, tag) catch {};
                },
                else => {},
            }
        }
    };

    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    var h: OutOfOrderHooks = .{};
    var rec: Recorder = .{ .a = a };
    w.executor.hooks = h.hooks();
    w.executor.output = .{ .ptr = &rec, .emit = Recorder.emit };
    w.svc.hooks = h.hooks();
    w.svc.output = .{ .ptr = &rec, .emit = Recorder.emit };

    var k: Talk = undefined;
    try k.init(&w, "s", &.{
        .{ .say = .{ .blocks = &.{
            try call(a, "c0", "{\"text\":\"zero\"}"),
            try call(a, "c1", "{\"text\":\"one\"}"),
            try call(a, "c2", "{\"text\":\"two\"}"),
        }, .stop = .tool_use } },
        .{ .say = .{ .blocks = &.{text("done")}, .stop = .end_turn } },
    }, 0);
    defer k.deinit();
    const r = try k.run();
    try std.testing.expectEqual(c.Outcome.end_turn, r.outcome);
    const joined = try std.mem.join(a, ",", rec.events.items);
    try std.testing.expectEqualStrings("deny:c0,deny:c1,res:c0,res:c1,res:c2", joined);
}
