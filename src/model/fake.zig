//! `--fake-responses`: replays recorded Gemini-shaped responses in order, for
//! tests of this program. One JSON object per line, one line per request.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("types.zig");
const providers = @import("../config/providers.zig");
const Aggregator = @import("Aggregator.zig");
const EventStream = @import("EventStream.zig");
const gemini = @import("wire/gemini.zig");
const common = @import("wire/common.zig");
const completeSelect = @import("custom.zig").completeSelect;
const Allocator = std.mem.Allocator;

const method = "generateContentStream";

/// `QODERCLI_ZIG_FAKE_ROUTES`: a JSON object with files of responses. The keys
/// are `main` and the whole prompts of agents, which ask at the same time.
pub const routes_env = "QODERCLI_ZIG_FAKE_ROUTES";

/// Answers one conversation in order.
const Script = struct {
    /// "" for every conversation without a script of its own.
    key: []const u8 = "",
    calls: []const json.Value,
    next: usize = 0,

    fn parse(arena: Allocator, key: []const u8, text: []const u8) FakeProvider.Error!Script {
        var calls: std.ArrayList(json.Value) = .empty;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
            try calls.append(arena, json.parse(arena, line) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidResponses);
        }
        return .{ .key = key, .calls = calls.items };
    }
};

pub const FakeProvider = struct {
    main: Script,
    routes: std.ArrayList(Script) = .empty,
    /// Sends every recorded chunk with this pause, instead of the last only.
    delay_ms: ?u64 = null,
    config: providers.ProviderConfig,
    model: providers.ModelInfo,

    pub const Error = error{ OutOfMemory, InvalidResponses };

    /// `text` is the file content; everything is allocated in `arena`.
    pub fn init(arena: Allocator, text: []const u8, model_key: ?[]const u8, delay_ms: ?u64) Error!FakeProvider {
        const key = model_key orelse "fake/fake";
        const id = key[if (std.mem.findScalar(u8, key, '/')) |i| i + 1 else 0..];
        return .{
            .main = try .parse(arena, "", text),
            .delay_ms = delay_ms,
            .config = .{ .id = "fake", .base_url = "", .api_key = "", .protocol = .gemini, .auth = .bearer, .default_model = id, .models = &.{} },
            .model = .{ .id = id, .key = key, .display_name = id },
        };
    }

    /// Gives one conversation its own responses; see `routes_env`.
    pub fn route(f: *FakeProvider, arena: Allocator, key: []const u8, text: []const u8) Error!void {
        const script: Script = try .parse(arena, key, text);
        if (std.mem.eql(u8, key, "main")) f.main = script else try f.routes.append(arena, script);
    }

    fn scriptFor(f: *FakeProvider, req: *const types.Request) *Script {
        // The prompt is the end of the first message, behind the context.
        if (req.purpose != .main and req.messages.len > 0) for (req.messages[0].blocks) |b| if (b == .text) {
            for (f.routes.items) |*x| if (std.mem.eql(u8, x.key, b.text.text)) return x;
        };
        return &f.main;
    }

    pub fn provider(f: *FakeProvider) c.Provider {
        return .{ .ptr = f, .vtable = &.{ .select = select, .inference = inference } };
    }

    fn select(ptr: *anyopaque, rt: *c.Runtime, arena: Allocator, _: c.SelectContext, cancel: *const c.Cancel, cont: c.SelectCont) error{OutOfMemory}!void {
        const f: *FakeProvider = @ptrCast(@alignCast(ptr));
        try completeSelect(rt, arena, cancel, cont, .{ .ok = .{ .provider = &f.config, .model = &f.model, .params = .{} } });
    }

    fn inference(ptr: *anyopaque, rt: *c.Runtime, arena: Allocator, _: c.Selection, req: *const types.Request, sink: c.EventSink) error{OutOfMemory}!void {
        const f: *FakeProvider = @ptrCast(@alignCast(ptr));
        const run = try rt.gpa.create(Run);
        errdefer rt.gpa.destroy(run);
        run.* = .{ .f = f, .arena = arena, .req = req, .call = null, .stream = .init(rt, sink, req.cancel) };
        const script = f.scriptFor(req);
        if (script.next < script.calls.len) run.call = script.calls[script.next];
        try rt.spawn(.{ .ctx = run, .func = Run.destroy }, Run.main, run);
        script.next += 1;
    }
};

const Run = struct {
    f: *const FakeProvider,
    arena: Allocator,
    req: *const types.Request,
    call: ?json.Value,
    stream: EventStream,

    fn destroy(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const r: *Run = @ptrCast(@alignCast(ctx.?));
        r.stream.deinit();
        rt.gpa.destroy(r);
    }

    fn main(_: Allocator, r: *Run) c.Runtime.Result {
        r.replay() catch |e| {
            const message = switch (e) {
                error.OutOfMemory => "Out of memory.",
                error.Canceled => "Operation aborted",
                error.Failed, error.Protocol => "Recorded response is malformed",
            };
            r.stream.push(.{ .failed = .{ .kind = .unknown, .message = message } }) catch @panic("out of memory"); // the Turn would wait forever
        };
        return .{};
    }

    fn replay(r: *Run) (Aggregator.Error || error{Canceled})!void {
        const a = r.arena;
        const call = r.call orelse return r.fail("No more mock responses for " ++ method, .{});
        const got = json.str(call, "method");
        if (!std.mem.eql(u8, got, method))
            return r.fail("Unexpected response type, next response was for {s} but expected {s}", .{ got, method });
        var chunks = json.arr(call, "response");
        if (r.f.delay_ms == null and chunks.len > 1) chunks = chunks[chunks.len - 1 ..];

        var g: Aggregator = .init(a, r.req.request_id);
        var d: gemini.Decoder = .init(&g, gemini.operation, r.f.model.id);
        for (chunks, 0..) |chunk, i| {
            if (i > 0) if (r.f.delay_ms) |ms| try r.req.cancel.sleep(r.stream.rt.io, ms);
            try d.feed("message", try common.compact(a, chunk));
            try r.flush(&g);
        }
        try d.finish();
        try r.flush(&g);
        if (!g.done) return r.fail("Model stream ended before completion", .{});
    }

    fn flush(r: *Run, g: *Aggregator) error{OutOfMemory}!void {
        for (g.out.items) |e| try r.stream.push(e);
        g.out.clearRetainingCapacity();
    }

    fn fail(r: *Run, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try r.stream.push(.{ .failed = .{ .kind = .unknown, .message = try std.fmt.allocPrint(r.arena, fmt, args) } });
    }
};

test "frames fake provider: order, mismatch and exhaustion" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try FakeProvider.init(a,
        \\{"method":"generateContentStream","response":[{"candidates":[{"content":{"parts":[{"text":"Par"}]}}]},{"candidates":[{"content":{"parts":[{"text":"Paris."}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":7,"candidatesTokenCount":3}}]}
        \\
        \\{"method":"countTokens","response":{}}
    , null, null);
    const Sink = struct {
        last: ?types.Event = null,
        done: bool = false,
        fn on(ctx: *anyopaque, _: *c.Runtime, e: types.Event) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.last = e;
            s.done = EventStream.isFinal(e);
        }
    };
    const cancel: c.Cancel = .{};
    const req: types.Request = .{ .session_id = "s", .request_id = "r", .system = &.{}, .messages = &.{}, .tools = &.{}, .cancel = &cancel };
    const p = f.provider();
    const sel: c.Selection = .{ .provider = &f.config, .model = &f.model, .params = .{} };
    for (0..3) |i| {
        var s: Sink = .{};
        try p.vtable.inference(p.ptr, t.rt, a, sel, &req, .{ .ctx = &s, .func = Sink.on });
        t.rt.pumpUntil(&s.done);
        switch (i) {
            0 => {
                try std.testing.expectEqualStrings("Paris.", s.last.?.message_complete.blocks[0].text.text);
                try std.testing.expectEqual(7, s.last.?.message_complete.usage.input);
            },
            1 => try std.testing.expectEqualStrings("Unexpected response type, next response was for countTokens but expected generateContentStream", s.last.?.failed.message),
            else => try std.testing.expectEqualStrings("No more mock responses for generateContentStream", s.last.?.failed.message),
        }
    }
    try std.testing.expectError(error.InvalidResponses, FakeProvider.init(a, "{bad", null, null));
}
