//! The provider for models configured under `settings.providers`: selects a
//! model and runs requests, repeating those that failed before useful output.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const types = @import("types.zig");
const errors = @import("errors.zig");
const history = @import("history.zig");
const retry = @import("retry.zig");
const thinking_recovery = @import("thinking_recovery.zig");
const wire = @import("wire.zig");
const transport = @import("transport.zig");
const Aggregator = @import("Aggregator.zig");
const EventStream = @import("EventStream.zig");
const Selector = @import("select.zig").Selector;
const Allocator = std.mem.Allocator;
const Event = types.Event;

pub const CustomProvider = struct {
    http: transport.HttpClient,
    selector: Selector,
    /// null until phase 3.
    policy: ?c.ModelPolicy = null,
    /// Divides the waits between attempts; tests raise it.
    backoff_divisor: u32 = 1,
    /// Total attempts allowed per request, including the first (1 = no retries).
    max_attempts: u64 = retry.default_max_attempts,
    /// Remembers committed Anthropic thinking-signature removals in memory.
    thinking_cache: thinking_recovery.Cache = undefined,

    /// `env` must outlive the provider.
    pub fn init(p: *CustomProvider, rt: *c.Runtime, env: *const std.process.Environ.Map, selector: Selector) void {
        p.* = .{ .http = undefined, .selector = selector, .thinking_cache = .init(rt.gpa) };
        p.http.init(rt.gpa, rt.io, env);
    }

    pub fn deinit(p: *CustomProvider) void {
        p.thinking_cache.deinit();
        p.http.deinit();
    }

    pub fn provider(p: *CustomProvider) c.Provider {
        return .{ .ptr = p, .vtable = &.{ .select = select, .inference = inference } };
    }

    fn select(ptr: *anyopaque, rt: *c.Runtime, arena: Allocator, ctx: c.SelectContext, cancel: *const c.Cancel, cont: c.SelectCont) error{OutOfMemory}!void {
        const p: *CustomProvider = @ptrCast(@alignCast(ptr));
        const local = p.selector.choose(arena, ctx);
        if (p.policy) |policy| {
            const base: ?c.Selection = local catch |e| switch (e) {
                error.ModelNotFound, error.NoModelConfigured => null,
                else => return completeSelect(rt, arena, cancel, cont, .{ .fail = .{ .err = e } }),
            };
            policy.apply(policy.ptr, rt, ctx, base, cancel, cont);
            return;
        }
        const result: c.SelectResult = if (local) |s| .{ .ok = s } else |e| .{ .fail = .{ .err = e } };
        return completeSelect(rt, arena, cancel, cont, result);
    }

    fn inference(ptr: *anyopaque, rt: *c.Runtime, arena: Allocator, sel: c.Selection, req: *const types.Request, sink: c.EventSink) error{OutOfMemory}!void {
        const p: *CustomProvider = @ptrCast(@alignCast(ptr));
        const run = try rt.gpa.create(Run);
        errdefer rt.gpa.destroy(run);
        run.* = .{ .http = &p.http, .thinking_cache = &p.thinking_cache, .backoff_divisor = p.backoff_divisor, .max_attempts = p.max_attempts, .arena = arena, .sel = sel, .req = req, .stream = .init(rt, sink, req.cancel) };
        try rt.spawn(.{ .ctx = run, .func = Run.destroy }, Run.main, run);
    }
};

/// Delivers a selection through the completion queue, never synchronously.
pub fn completeSelect(rt: *c.Runtime, arena: Allocator, cancel: *const c.Cancel, cont: c.SelectCont, result: c.SelectResult) error{OutOfMemory}!void {
    const Pending = struct {
        cancel: *const c.Cancel,
        cont: c.SelectCont,
        result: c.SelectResult,

        fn deliver(ctx: ?*anyopaque, r: *c.Runtime, _: c.Runtime.Result) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            const canceled: c.SelectResult = .{ .fail = .{ .err = error.Canceled } };
            s.cont.func(s.cont.ctx, r, if (s.cancel.requested()) canceled else s.result);
        }
    };
    const s = try arena.create(Pending);
    s.* = .{ .cancel = cancel, .cont = cont, .result = result };
    rt.complete(.{ .ctx = s, .func = Pending.deliver }, .{});
}

/// One logical request with all its attempts. Lives on a worker.
const Run = struct {
    http: *transport.HttpClient,
    thinking_cache: *thinking_recovery.Cache,
    backoff_divisor: u32,
    max_attempts: u64,
    arena: Allocator,
    sel: c.Selection,
    req: *const types.Request,
    stream: EventStream,

    fn destroy(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const r: *Run = @ptrCast(@alignCast(ctx.?));
        r.stream.deinit();
        rt.gpa.destroy(r);
    }

    fn main(_: Allocator, r: *Run) c.Runtime.Result {
        r.attempts() catch {
            const e: types.ModelError = .{ .kind = .unknown, .message = "Out of memory." };
            r.stream.push(.{ .failed = e }) catch @panic("out of memory"); // the Turn would wait forever
        };
        return .{};
    }

    fn attempts(r: *Run) error{OutOfMemory}!void {
        const a = r.arena;
        const provider = r.sel.provider;
        const url = try wire.url(a, r.sel);
        const headers = try wire.headers(a, r.sel, r.req.session_id);
        const image_limits: wire.ImageLimits = .fromEnv(r.http.env);
        var base_req = r.req.*;
        if (r.sel.model.vision) base_req.messages = try history.limitImages(a, base_req.messages, image_limits);
        var thinking: ?thinking_recovery.Session = if (provider.protocol == .messages and r.sel.params.preserve != false)
            try thinking_recovery.Session.begin(r.thinking_cache, r.http.io, a, r.sel, base_req)
        else
            null;
        var active_req = base_req;
        if (thinking) |*tr| active_req.messages = tr.initial_messages;
        var body = wire.encodeWithLimits(a, r.sel, active_req, image_limits) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unsupported => return r.stream.push(.{ .failed = .{
                .kind = .invalid_request,
                .message = "The OpenAI Responses protocol does not support the stop parameter.",
            } }),
        };
        const rng: std.Random.IoSource = .{ .io = r.http.io };
        var state: retry.AttemptState = .{ .max_attempts = r.max_attempts };
        var exposed = false;
        while (true) : (state.attempt += 1) {
            var act: transport.Activity = .init(r.http.io);
            var attempt: Attempt = .{
                .run = r,
                .act = &act,
                .g = .init(a, r.req.request_id),
                .decoder = undefined,
                .thinking = if (thinking) |*tr| tr else null,
            };
            attempt.decoder = .init(provider.protocol, &attempt.g, r.sel.model.id);
            const outcome = transport.post(r.http, a, .{
                .url = url,
                .headers = headers,
                .body = body,
                .handler = .{ .ctx = &attempt, .func = Attempt.onEvent },
                .limits = .{ .first_payload_ms = provider.first_payload_timeout_ms, .idle_ms = provider.stream_idle_timeout_ms },
            }, &act, r.req.cancel);

            const failure = try attempt.settle(outcome) orelse return;
            var e = failure.describe;
            if (attempt.had_payload) exposed = true;
            state.had_payload = attempt.had_payload;
            state.unsafe_payload = attempt.unsafe_payload;
            state.delivered_tool = attempt.delivered_tool;
            state.stop_reason = attempt.g.stop_reason;
            const stop_blocks = if (state.stop_reason) |sr| (sr == .refusal or sr == .max_tokens) else false;
            if (!failure.canceled and
                !r.req.cancel.requested() and
                !exposed and
                !attempt.delivered_tool and
                !stop_blocks and
                state.attempt < state.max_attempts)
            {
                if (thinking) |*tr| {
                    if (try tr.recover(a, r.sel, active_req, .{
                        .kind = e.kind,
                        .status = e.status,
                        .code = e.code,
                        .body = failure.raw_body,
                        .message = e.message,
                        .thinking_prefix_mismatch = failure.thinking_prefix_mismatch,
                    })) |step| {
                        active_req.messages = step.messages;
                        body = wire.encodeWithLimits(a, r.sel, active_req, image_limits) catch |enc_err| switch (enc_err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.Unsupported => unreachable,
                        };
                        continue;
                    }
                }
            }
            const decision: retry.Decision = if (failure.canceled) .give_up else retry.decide(state, e.kind, failure.permanent, rng.interface().float(f64));
            const wait = switch (decision) {
                .give_up => {
                    if (attempt.unsafe_payload) e.partial = try attempt.g.partial();
                    return r.stream.push(.{ .failed = e });
                },
                .retry_after_ms => |ms| ms,
            };
            if (e.kind == .empty_completion) state.empty_retries += 1 else if (attempt.had_payload) state.reasoning_retries += 1;
            r.req.cancel.sleep(r.http.io, wait / r.backoff_divisor) catch return r.stream.push(.{ .failed = canceled_error });
        }
    }
};

const canceled_error: types.ModelError = .{ .kind = .unknown, .message = "Operation aborted" };

const Attempt = struct {
    run: *Run,
    act: *transport.Activity,
    g: Aggregator,
    decoder: wire.Decoder,
    thinking: ?*thinking_recovery.Session = null,
    /// Held back until the first payload, so that a replay stays invisible.
    pending: std.ArrayList(Event) = .empty,
    /// Held back until the response is known to be usable.
    complete: ?types.Response = null,
    had_payload: bool = false,
    unsafe_payload: bool = false,
    delivered_tool: bool = false,
    decode_error: ?Aggregator.Error = null,

    fn onEvent(ctx: *anyopaque, event: []const u8, data: []const u8) bool {
        const s: *Attempt = @ptrCast(@alignCast(ctx));
        if (data.len == 0) return true; // a heartbeat
        s.act.markEvent();
        // Gateways end the streams of every protocol like this.
        if (std.mem.eql(u8, data, "[DONE]")) return false;
        s.consume(event, data) catch |e| {
            s.decode_error = e;
            return false;
        };
        return !s.decoder.isEnd(data);
    }

    fn consume(s: *Attempt, event: []const u8, data: []const u8) Aggregator.Error!void {
        const restarts = s.g.restarts;
        // Events decoded before an error still count.
        const result = s.decoder.feed(event, if (std.unicode.utf8ValidateSlice(data)) data else
            // One broken character must not cost the whole answer.
            try std.fmt.allocPrint(s.run.arena, "{f}", .{std.unicode.fmtUtf8(data)}));
        if (s.g.restarts != restarts) s.pending.clearRetainingCapacity();
        try s.forward();
        return result;
    }

    fn forward(s: *Attempt) error{OutOfMemory}!void {
        for (s.g.out.items) |e| {
            switch (payload(e)) {
                .none => {},
                .reasoning => s.had_payload = true,
                .output => {
                    s.had_payload = true;
                    s.unsafe_payload = true;
                },
            }
            if (e == .block_complete and e.block_complete.block == .tool_use) s.delivered_tool = true;
            if (e == .message_complete) s.complete = e.message_complete else try s.pending.append(s.run.arena, e);
        }
        s.g.out.clearRetainingCapacity();
        if (s.g.stop_reason == .refusal) {
            s.had_payload = true;
            s.unsafe_payload = true;
        }
        if (s.had_payload) {
            s.act.markPayload();
            try s.flush();
        }
    }

    fn flush(s: *Attempt) error{OutOfMemory}!void {
        for (s.pending.items) |e| try s.run.stream.push(e);
        s.pending.clearRetainingCapacity();
    }

    const Failed = struct {
        describe: types.ModelError,
        permanent: bool = false,
        canceled: bool = false,
        raw_body: ?[]const u8 = null,
        thinking_prefix_mismatch: ?[]const u8 = null,
    };

    /// Delivers a usable response, or returns why there is none.
    fn settle(s: *Attempt, outcome: transport.Outcome) error{OutOfMemory}!?Failed {
        const a = s.run.arena;
        const sel = s.run.sel;
        const op = wire.operation(sel.provider.protocol);
        var permanent = false;
        var raw_body: ?[]const u8 = null;
        var thinking_mismatch: ?[]const u8 = null;
        const failure: errors.Failure = switch (outcome) {
            .canceled => return .{ .describe = canceled_error, .canceled = true },
            .status => |x| blk: {
                raw_body = x.body;
                thinking_mismatch = x.thinking_prefix_mismatch;
                break :blk .{ .http = .{ .operation = op, .status = x.code, .body = x.body } };
            },
            .failed => |f| blk: {
                permanent = f.kind == .tls or f.kind == .proxy_config or f.kind == .proxy_auth;
                break :blk switch (f.kind) {
                    .protocol_limit => .{ .malformed = try std.fmt.allocPrint(a, "{s}: response event is too large", .{op}) },
                    .first_payload_timeout => .{ .network = .{ .message = "inference.custom.stream: first payload timeout", .interruption = .read_timeout } },
                    .idle_timeout => .{ .network = .{ .message = try std.fmt.allocPrint(a, "Model stream idle timeout after {d}s without data", .{(@as(u64, sel.provider.stream_idle_timeout_ms) + 500) / 1000}), .interruption = .read_timeout } },
                    .connection_refused => .{ .network = .{ .message = try std.fmt.allocPrint(a, "ECONNREFUSED: Unable to connect to {s}", .{sel.provider.base_url}) } },
                    .tls => .{ .network = .{ .message = try std.fmt.allocPrint(a, "{s}: TLS connection failed ({s})", .{ op, f.detail }) } },
                    .proxy_config => .{ .network = .{ .message = f.detail } },
                    .proxy_auth, .connect, .closed => .{ .network = .{ .message = try std.fmt.allocPrint(a, "{s}: network error ({s})", .{ op, f.detail }) } },
                };
            },
            .done => blk: {
                if (s.decode_error == null) {
                    if (s.decoder.finish()) |_| {} else |e| s.decode_error = e;
                    try s.forward();
                }
                if (s.decode_error) |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    if (s.g.failure == .stream) raw_body = s.g.failure.stream.body;
                    break :blk s.g.failure;
                }
                var response = s.complete orelse break :blk .incomplete;
                if (emptiness(response, sel)) |empty| break :blk .{ .empty = empty };
                const window: f64 = @floatFromInt(@max(sel.params.context_window, 1));
                response.context_usage_ratio = @min(1, @as(f64, @floatFromInt(response.usage.input)) / window);
                try s.flush();
                // Commit before publishing `message_complete` so the next turn
                // always observes the recovered strip.
                if (!s.run.req.cancel.requested()) {
                    if (s.thinking) |tr| try tr.commit();
                }
                try s.run.stream.push(.{ .message_complete = response });
                return null;
            },
        };
        return .{
            .describe = try errors.describe(a, failure, sel.provider.api_key),
            .permanent = permanent,
            .raw_body = raw_body,
            .thinking_prefix_mismatch = thinking_mismatch,
        };
    }
};

fn payload(e: Event) enum { none, reasoning, output } {
    switch (e) {
        .block_start => |b| switch (b.block) {
            .tool_use => |t| if (t.name.len > 0) return .output,
            .redacted_thinking => |t| if (t.data.len > 0 or t.replay != null) return .reasoning,
            .thinking => |t| if (t.replay != null) return .reasoning,
            else => {},
        },
        .block_delta => |d| switch (d.delta) {
            .text, .input_json => |s| if (s.len > 0) return .output,
            .thinking, .signature => |s| if (s.len > 0) return .reasoning,
        },
        else => {},
    }
    return .none;
}

/// Set when the model ended its turn without saying or calling anything.
fn emptiness(r: types.Response, sel: c.Selection) ?errors.EmptyCompletion {
    if (r.stop_reason != .end_turn) return null;
    var out: errors.EmptyCompletion = .{
        .transport = wire.transportName(sel.provider.protocol),
        .blocks = r.blocks.len,
        .reasoning_blocks = 0,
        .text_chars = 0,
    };
    for (r.blocks) |b| switch (b) {
        .tool_use => return null,
        .text => |t| {
            if (std.mem.trim(u8, t.text, " \t\r\n").len > 0) return null;
            out.text_chars += t.text.len;
        },
        .thinking, .redacted_thinking => out.reasoning_blocks += 1,
        .tool_result, .image => {},
    };
    return out;
}

// ---- tests ------------------------------------------------------------------

const Io = std.Io;
const util = @import("../base/util.zig");
const providers = @import("../config/providers.zig");
const Runtime = c.Runtime;

/// A server on a loopback port that sends one canned reply per connection.
const MockServer = struct {
    io: Io,
    server: Io.net.Server,
    replies: []const Reply,
    hits: std.atomic.Value(u32) = .init(0),
    group: Io.Group = .init,
    mutex: Io.Mutex = .init,
    bodies: std.ArrayList([]u8) = .empty,
    gpa: ?Allocator = null,

    const Reply = struct { status: []const u8 = "200 OK", headers: []const u8 = "", body: []const u8 = "", hang: bool = false };

    fn start(m: *MockServer, io: Io, replies: []const Reply) !void {
        const address: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
        m.* = .{ .io = io, .server = try address.listen(io, .{ .reuse_address = true }), .replies = replies };
        try m.group.concurrent(io, serve, .{m});
    }

    fn recordBodies(m: *MockServer, gpa: Allocator) void {
        m.gpa = gpa;
    }

    fn stop(m: *MockServer) void {
        m.group.cancel(m.io);
        m.server.deinit(m.io);
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        if (m.gpa) |g| {
            for (m.bodies.items) |b| g.free(b);
            m.bodies.deinit(g);
        }
    }

    fn lastBody(m: *MockServer) ?[]const u8 {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        return if (m.bodies.items.len > 0) m.bodies.items[m.bodies.items.len - 1] else null;
    }

    fn serve(m: *MockServer) Io.Cancelable!void {
        while (true) {
            const stream = m.server.accept(m.io) catch |e| switch (e) {
                error.Canceled => |x| return x,
                else => return,
            };
            m.group.concurrent(m.io, handle, .{ m, stream }) catch stream.close(m.io);
        }
    }

    fn handle(m: *MockServer, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(m.io);
        m.one(stream) catch |e| if (e == error.Canceled) return error.Canceled;
    }

    fn one(m: *MockServer, stream: Io.net.Stream) !void {
        var in_buf: [8192]u8 = undefined;
        var reader = stream.reader(m.io, &in_buf);
        // Head, then a body of the announced length.
        var length: usize = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            if (line.len <= 2) break;
            if (std.ascii.startsWithIgnoreCase(line, "content-length:"))
                length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " \r\n"), 10);
        }
        if (m.gpa) |g| {
            const buf = try g.alloc(u8, length);
            errdefer g.free(buf);
            try reader.interface.readSliceAll(buf);
            m.mutex.lockUncancelable(m.io);
            defer m.mutex.unlock(m.io);
            try m.bodies.append(g, buf);
        } else {
            try reader.interface.discardAll(length);
        }
        const i = m.hits.fetchAdd(1, .monotonic);
        const reply = m.replies[@min(i, m.replies.len - 1)];
        var out_buf: [1024]u8 = undefined;
        var writer = stream.writer(m.io, &out_buf);
        try writer.interface.print("HTTP/1.1 {s}\r\ncontent-type: text/event-stream\r\nconnection: close\r\n{s}\r\n{s}", .{ reply.status, reply.headers, reply.body });
        try writer.interface.flush();
        if (reply.hang) try Io.sleep(m.io, .fromSeconds(60), .awake);
    }
};

const Harness = struct {
    t: Runtime.Testing,
    arena: std.heap.ArenaAllocator,
    mock: MockServer = undefined,
    custom: CustomProvider = undefined,
    cancel: c.Cancel = .{},
    events: std.ArrayList(Event) = .empty,
    done: bool = false,
    /// Overrides the mock's port.
    port: ?u16 = null,
    /// Cancels as soon as this many events arrived.
    cancel_after: usize = std.math.maxInt(usize),

    fn init(h: *Harness, replies: []const MockServer.Reply) !void {
        h.* = .{ .t = try .init(), .arena = .init(std.testing.allocator) };
        try h.mock.start(h.t.rt.io, replies);
        h.custom.init(h.t.rt, h.t.env, .{ .catalog = .{} });
        h.custom.backoff_divisor = 100;
    }

    fn deinit(h: *Harness) void {
        h.t.rt.root_cancel.set();
        h.t.deinit();
        h.custom.deinit();
        h.mock.stop();
        h.arena.deinit();
    }

    fn on(ctx: *anyopaque, _: *Runtime, e: Event) void {
        const h: *Harness = @ptrCast(@alignCast(ctx));
        h.events.append(h.arena.allocator(), e) catch {};
        if (h.events.items.len >= h.cancel_after) h.cancel.set();
        h.done = EventStream.isFinal(e);
    }

    /// Runs one request and returns its final event.
    fn run(h: *Harness, first_payload_ms: u32, idle_ms: u32) !Event {
        const a = h.arena.allocator();
        const p: providers.ProviderConfig = .{
            .id = "p",
            .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{h.port orelse h.mock.server.socket.address.getPort()}),
            .api_key = "KEY",
            .protocol = .chat,
            .auth = .bearer,
            .default_model = "m",
            .models = &.{},
            .first_payload_timeout_ms = first_payload_ms,
            .stream_idle_timeout_ms = idle_ms,
        };
        const model: providers.ModelInfo = .{ .id = "m", .key = "p/m", .display_name = "m" };
        const req: types.Request = .{
            .session_id = "s",
            .request_id = "r",
            .system = &.{},
            .messages = &.{.{ .role = .user, .blocks = &.{.{ .text = .{ .text = "hi" } }} }},
            .tools = &.{},
            .cancel = &h.cancel,
        };
        const provider = h.custom.provider();
        try provider.vtable.inference(provider.ptr, h.t.rt, a, .{ .provider = &p, .model = &model, .params = .{} }, &req, .{ .ctx = h, .func = on });
        h.t.rt.pumpUntil(&h.done);
        while (h.t.rt.inflight > 0) h.t.rt.pumpOnce();
        return h.events.items[h.events.items.len - 1];
    }
};

const ok_body = "data: {\"id\":\"i\",\"model\":\"m\",\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":128,\"completion_tokens\":1}}\n\ndata: [DONE]\n\n";
const cut_body = "data: {\"id\":\"i\",\"model\":\"m\",\"choices\":[{\"delta\":{\"content\":\"par\"}}]}\n\n";

test "provider: success and authentication errors take one request" {
    var h: Harness = undefined;
    try h.init(&.{.{ .body = ok_body }});
    const r = (try h.run(0, 0)).message_complete;
    try std.testing.expectEqualStrings("hi", r.blocks[0].text.text);
    try std.testing.expectApproxEqAbs(0.001, r.context_usage_ratio.?, 1e-9);
    try std.testing.expectEqual(1, h.mock.hits.load(.monotonic));
    h.deinit();

    try h.init(&.{.{ .status = "401 Unauthorized", .body = "{\"error\":{\"message\":\"bad KEY\"}}" }});
    defer h.deinit();
    const e = (try h.run(0, 0)).failed;
    try std.testing.expectEqual(types.ErrorKind.auth, e.kind);
    try std.testing.expect(std.mem.find(u8, e.message, "KEY") == null);
    try std.testing.expectEqual(1, h.mock.hits.load(.monotonic));
}

test "provider: server errors are repeated until one succeeds" {
    var h: Harness = undefined;
    try h.init(&.{ .{ .status = "500 Oops" }, .{ .body = "" }, .{ .body = ok_body } });
    defer h.deinit();
    try std.testing.expect((try h.run(0, 0)) == .message_complete);
    try std.testing.expectEqual(3, h.mock.hits.load(.monotonic));
    // Nothing of the failed attempts is visible.
    try std.testing.expect(h.events.items[0] == .message_start);
    try std.testing.expectEqual(5, h.events.items.len);
}

test "provider: a stream cut inside a line counts as cut" {
    var h: Harness = undefined;
    try h.init(&.{ .{ .body = "data: {\"id\":\"i\",\"cho" }, .{ .body = ok_body } });
    try std.testing.expect((try h.run(0, 0)) == .message_complete);
    try std.testing.expectEqual(2, h.mock.hits.load(.monotonic));
    h.deinit();

    try h.init(&.{.{ .body = cut_body ++ "data: {\"id\":\"i\",\"cho" }});
    defer h.deinit();
    const e = (try h.run(0, 0)).failed;
    try std.testing.expectEqual(types.ErrorKind.network, e.kind);
    try std.testing.expectEqualStrings("incomplete_stream", e.code.?);
    try std.testing.expectEqualStrings("par", e.partial.?.blocks[0].text.text);
}

test "provider: heartbeats and broken characters do not end a stream" {
    var h: Harness = undefined;
    try h.init(&.{.{ .body = "data:\n\ndata: {\"id\":\"i\",\"model\":\"m\",\"choices\":[{\"delta\":{\"content\":\"a\xffb\"}}]}\n\n" ++ ok_body }});
    defer h.deinit();
    const r = (try h.run(0, 0)).message_complete;
    try std.testing.expectEqualStrings("a\u{FFFD}bhi", r.blocks[0].text.text);
}

test "provider: a status counts although its body was cut" {
    var h: Harness = undefined;
    try h.init(&.{.{ .status = "401 Unauthorized", .headers = "transfer-encoding: chunked\r\n", .body = "20\r\n{\"error" }});
    defer h.deinit();
    const e = (try h.run(0, 0)).failed;
    try std.testing.expectEqual(types.ErrorKind.auth, e.kind);
    try std.testing.expectEqual(401, e.status);
    try std.testing.expectEqual(1, h.mock.hits.load(.monotonic));
}

test "provider: the idle limit applies before the first output too" {
    var h: Harness = undefined;
    try h.init(&.{ .{ .body = "data: {\"id\":\"i\",\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\n\n", .hang = true }, .{ .body = ok_body } });
    defer h.deinit();
    try std.testing.expect((try h.run(5_000, 80)) == .message_complete);
    try std.testing.expectEqual(2, h.mock.hits.load(.monotonic));
}

test "provider: output is never repeated" {
    var h: Harness = undefined;
    try h.init(&.{.{ .body = cut_body }});
    defer h.deinit();
    const e = (try h.run(0, 0)).failed;
    try std.testing.expectEqualStrings("incomplete_stream", e.code.?);
    try std.testing.expectEqualStrings("par", e.partial.?.blocks[0].text.text);
    try std.testing.expectEqual(1, h.mock.hits.load(.monotonic));
}

test "provider: first payload and idle timeouts" {
    var h: Harness = undefined;
    try h.init(&.{.{ .body = cut_body, .hang = true }});
    const e = (try h.run(0, 80)).failed;
    try std.testing.expectEqual(types.Interruption.read_timeout, e.interruption);
    try std.testing.expect(e.partial != null);
    h.deinit();

    try h.init(&.{ .{ .hang = true }, .{ .body = ok_body } });
    defer h.deinit();
    try std.testing.expect((try h.run(80, 0)) == .message_complete);
    try std.testing.expectEqual(2, h.mock.hits.load(.monotonic));
}

test "provider: cancel during a stream returns quickly" {
    var h: Harness = undefined;
    try h.init(&.{.{ .body = cut_body, .hang = true }});
    defer h.deinit();
    h.cancel_after = 3;
    const start = util.monoMs(h.t.rt.io);
    const e = (try h.run(0, 0)).failed;
    try std.testing.expect(util.monoMs(h.t.rt.io) - start < 1000);
    try std.testing.expectEqualStrings("Operation aborted", e.message);
    try std.testing.expectEqualStrings("par", e.partial.?.blocks[0].text.text);
}

test "provider: refused connections are network errors" {
    var h: Harness = undefined;
    try h.init(&.{.{}});
    defer h.deinit();
    // Find a free port, then stop listening on it.
    const address: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var unused = try address.listen(h.t.rt.io, .{});
    h.port = unused.socket.address.getPort();
    unused.deinit(h.t.rt.io);
    const e = (try h.run(0, 0)).failed;
    try std.testing.expectEqual(types.ErrorKind.network, e.kind);
    try std.testing.expect(std.mem.startsWith(u8, e.message, "ECONNREFUSED: Unable to connect to http://127.0.0.1:"));
}

test "provider: max_attempts caps retries for main and compact requests" {
    const Case = struct { max_attempts: u64, purpose: types.Purpose, want_hits: u32 };
    for ([_]Case{
        .{ .max_attempts = 1, .purpose = .main, .want_hits = 1 },
        .{ .max_attempts = 2, .purpose = .main, .want_hits = 2 },
        .{ .max_attempts = 1, .purpose = .compact, .want_hits = 1 },
        .{ .max_attempts = 3, .purpose = .compact, .want_hits = 3 },
    }) |case| {
        var h: Harness = undefined;
        try h.init(&.{.{ .status = "500 Boom", .body = "{\"error\":{\"message\":\"boom\"}}" }});
        defer h.deinit();
        h.custom.max_attempts = case.max_attempts;
        const a = h.arena.allocator();
        const p: providers.ProviderConfig = .{
            .id = "p",
            .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{h.mock.server.socket.address.getPort()}),
            .api_key = "KEY",
            .protocol = .chat,
            .auth = .bearer,
            .default_model = "m",
            .models = &.{},
            .first_payload_timeout_ms = 0,
            .stream_idle_timeout_ms = 0,
        };
        const model: providers.ModelInfo = .{ .id = "m", .key = "p/m", .display_name = "m" };
        const req: types.Request = .{
            .purpose = case.purpose,
            .session_id = "s",
            .request_id = "r",
            .system = &.{},
            .messages = &.{.{ .role = .user, .blocks = &.{.{ .text = .{ .text = "hi" } }} }},
            .tools = &.{},
            .cancel = &h.cancel,
        };
        const provider = h.custom.provider();
        try provider.vtable.inference(provider.ptr, h.t.rt, a, .{ .provider = &p, .model = &model, .params = .{} }, &req, .{ .ctx = &h, .func = Harness.on });
        h.t.rt.pumpUntil(&h.done);
        while (h.t.rt.inflight > 0) h.t.rt.pumpOnce();
        try std.testing.expectEqual(types.ErrorKind.server, h.events.items[h.events.items.len - 1].failed.kind);
        try std.testing.expectEqual(case.want_hits, h.mock.hits.load(.monotonic));
    }
}

test "provider: unusable proxy fails immediately without retrying or direct connection" {
    var h: Harness = undefined;
    try h.init(&.{.{ .body = ok_body }});
    defer h.deinit();
    try h.t.env.put("HTTP_PROXY", "socks4://alice:s3cr3t@127.0.0.1:1080");
    h.custom.deinit();
    h.custom.init(h.t.rt, h.t.env, .{ .catalog = .{} });
    h.custom.backoff_divisor = 1; // would sleep >= 500ms if retried

    const start = util.monoMs(h.t.rt.io);
    const e = (try h.run(0, 0)).failed;
    try std.testing.expect(util.monoMs(h.t.rt.io) - start < 400);
    try std.testing.expectEqual(types.ErrorKind.network, e.kind);
    try std.testing.expect(std.mem.find(u8, e.message, "HTTP_PROXY") != null);
    try std.testing.expect(std.mem.find(u8, e.message, "http://") != null);
    try std.testing.expect(std.mem.find(u8, e.message, "https://") != null);
    try std.testing.expect(std.mem.find(u8, e.message, "alice") == null);
    try std.testing.expect(std.mem.find(u8, e.message, "s3cr3t") == null);
    try std.testing.expectEqual(@as(u32, 0), h.mock.hits.load(.monotonic));

    // NO_PROXY bypasses the unusable proxy and succeeds.
    try h.t.env.put("NO_PROXY", "127.0.0.1");
    h.custom.deinit();
    h.custom.init(h.t.rt, h.t.env, .{ .catalog = .{} });
    h.events.clearRetainingCapacity();
    h.done = false;
    try std.testing.expect((try h.run(0, 0)) == .message_complete);
    try std.testing.expectEqual(@as(u32, 1), h.mock.hits.load(.monotonic));
}

const messages_ok =
    "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"claude-x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
    "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" ++
    "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";

fn runCustomMessages(
    h: *Harness,
    protocol: providers.Protocol,
    session_id: []const u8,
    model_key: []const u8,
    preserve: ?bool,
    msgs: []const types.Message,
) !Event {
    h.events.clearRetainingCapacity();
    h.done = false;
    const a = h.arena.allocator();
    const p: providers.ProviderConfig = .{
        .id = "p",
        .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{h.mock.server.socket.address.getPort()}),
        .api_key = "KEY",
        .protocol = protocol,
        .auth = .@"api-key",
        .default_model = "m",
        .models = &.{},
        .first_payload_timeout_ms = 0,
        .stream_idle_timeout_ms = 0,
    };
    const model: providers.ModelInfo = .{ .id = "m", .key = model_key, .display_name = "m" };
    const req: types.Request = .{
        .session_id = session_id,
        .request_id = "r",
        .system = &.{},
        .messages = msgs,
        .tools = &.{},
        .cancel = &h.cancel,
    };
    const provider = h.custom.provider();
    try provider.vtable.inference(provider.ptr, h.t.rt, a, .{
        .provider = &p,
        .model = &model,
        .params = .{ .preserve = preserve },
    }, &req, .{ .ctx = h, .func = Harness.on });
    h.t.rt.pumpUntil(&h.done);
    while (h.t.rt.inflight > 0) h.t.rt.pumpOnce();
    return h.events.items[h.events.items.len - 1];
}

test "provider: anthropic thinking recovery strips rejected blocks immediately and remembers per session" {
    const sig = struct {
        fn mk(s: []const u8) types.Block {
            return .{ .thinking = .{ .text = "hmm", .signature = s } };
        }
    }.mk;
    const history_msgs = [_]types.Message{
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "hi" } }} },
        .{ .role = .assistant, .blocks = &.{
            sig("sigA"),
            sig("sigB"),
            .{ .redacted_thinking = .{ .data = "encC" } },
            .{ .text = .{ .text = "let me check" } },
            .{ .tool_use = .{ .id = "toolu_1", .name = "Read", .input = @import("../base/json.zig").emptyObject() } },
        } },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .tool_use_id = "toolu_1", .content = .{ .string = "data" } } }} },
        .{ .role = .assistant, .blocks = &.{ sig("sigD"), .{ .text = .{ .text = "done" } } } },
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "follow up" } }} },
    };

    // 1. Targeted recovery via anthropic-thinking-prefix-mismatch header on a completed tool turn:
    // immediate retry (no backoff), retains sigA and tool_use, strips sigB/encC/sigD,
    // remembers for same (session, model), isolated from other session/model.
    {
        var h: Harness = undefined;
        try h.init(&.{
            .{
                .status = "400 Bad Request",
                .headers = "anthropic-thinking-prefix-mismatch: kind=prefix; block=messages.1.content.1\r\n",
                .body = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Invalid `signature` in `thinking` block\"}}",
            },
            .{ .body = messages_ok },
            .{ .body = messages_ok },
            .{ .body = messages_ok },
            .{ .body = messages_ok },
        });
        defer h.deinit();
        h.custom.backoff_divisor = 1; // would sleep >= 500ms if backoff ran
        h.mock.recordBodies(std.testing.allocator);

        const start = util.monoMs(h.t.rt.io);
        try std.testing.expect((try runCustomMessages(&h, .messages, "sess-1", "p/m", null, &history_msgs)) == .message_complete);
        try std.testing.expect(util.monoMs(h.t.rt.io) - start < 400);
        try std.testing.expectEqual(@as(u32, 2), h.mock.hits.load(.monotonic));
        // Attempt 1 sent all thinking blocks; attempt 2 kept sigA and toolu_1, stripped sigB, encC, sigD.
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[0], "sigB") != null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "sigA") != null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "sigB") == null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "encC") == null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "sigD") == null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "toolu_1") != null);

        // Next turn in same session appends new thinking 'sigN': sends sigA + sigN on first try!
        const next_msgs = history_msgs ++ [_]types.Message{
            .{ .role = .assistant, .blocks = &.{ sig("sigN"), .{ .text = .{ .text = "mid" } } } },
            .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "more" } }} },
        };
        try std.testing.expect((try runCustomMessages(&h, .messages, "sess-1", "p/m", null, &next_msgs)) == .message_complete);
        try std.testing.expectEqual(@as(u32, 3), h.mock.hits.load(.monotonic));
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[2], "sigA") != null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[2], "sigB") == null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[2], "sigN") != null);

        // Different session and different model key are unaffected by sess-1's cache.
        try std.testing.expect((try runCustomMessages(&h, .messages, "sess-2", "p/m", null, &history_msgs)) == .message_complete);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[3], "sigB") != null);
        try std.testing.expect((try runCustomMessages(&h, .messages, "sess-1", "p/other", null, &history_msgs)) == .message_complete);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[4], "sigB") != null);
    }

    // 1b. Active tool turn removes the contiguous thinking/redacted_thinking group as a unit
    // while preserving thinking in earlier turns.
    {
        const active_msgs = [_]types.Message{
            .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "hi" } }} },
            .{ .role = .assistant, .blocks = &.{ sig("sigA"), .{ .text = .{ .text = "ok" } } } },
            .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "run" } }} },
            .{ .role = .assistant, .blocks = &.{
                sig("sigB"),
                .{ .redacted_thinking = .{ .data = "encC" } },
                .{ .tool_use = .{ .id = "toolu_1", .name = "Read", .input = @import("../base/json.zig").emptyObject() } },
            } },
            .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .tool_use_id = "toolu_1", .content = .{ .string = "data" } } }} },
        };
        var h: Harness = undefined;
        try h.init(&.{
            .{
                .status = "400 Bad Request",
                .headers = "anthropic-thinking-prefix-mismatch: block=messages.3.content.1\r\n",
                .body = "{\"error\":{\"message\":\"Invalid data in redacted_thinking block.\"}}",
            },
            .{ .body = messages_ok },
        });
        defer h.deinit();
        h.mock.recordBodies(std.testing.allocator);
        try std.testing.expect((try runCustomMessages(&h, .messages, "sess-active", "p/m", null, &active_msgs)) == .message_complete);
        try std.testing.expectEqual(@as(u32, 2), h.mock.hits.load(.monotonic));
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "sigA") != null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "sigB") == null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "encC") == null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "toolu_1") != null);
    }

    // 2. SSE invalid_request_error with redacted_thinking recovers cleanly.
    {
        var h: Harness = undefined;
        try h.init(&.{
            .{ .body = "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Invalid data in redacted_thinking block\"}}\n\n" },
            .{ .body = messages_ok },
        });
        defer h.deinit();
        h.mock.recordBodies(std.testing.allocator);
        try std.testing.expect((try runCustomMessages(&h, .messages, "s", "p/m", null, &history_msgs)) == .message_complete);
        try std.testing.expectEqual(@as(u32, 2), h.mock.hits.load(.monotonic));
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "sigA") == null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "encC") == null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[1], "toolu_1") != null);
    }

    // 3. Caps targeted partial retries at 2 before clearing remaining blocks (4 total requests).
    {
        const four_msgs = [_]types.Message{
            .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "hi" } }} },
            .{ .role = .assistant, .blocks = &.{ sig("A"), sig("B"), .{ .redacted_thinking = .{ .data = "C" } }, .{ .text = .{ .text = "t" } } } },
            .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "next" } }} },
            .{ .role = .assistant, .blocks = &.{ sig("D"), .{ .text = .{ .text = "t2" } } } },
            .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "go" } }} },
        };
        const rej_body = "{\"error\":{\"message\":\"Invalid signature in thinking block\"}}";
        var h: Harness = undefined;
        try h.init(&.{
            .{ .status = "400 Bad Request", .headers = "anthropic-thinking-prefix-mismatch: block=messages.3.content.0\r\n", .body = rej_body },
            .{ .status = "400 Bad Request", .headers = "anthropic-thinking-prefix-mismatch: block=messages.1.content.2\r\n", .body = rej_body },
            .{ .status = "400 Bad Request", .headers = "anthropic-thinking-prefix-mismatch: block=messages.1.content.1\r\n", .body = rej_body },
            .{ .body = messages_ok },
        });
        defer h.deinit();
        h.mock.recordBodies(std.testing.allocator);
        try std.testing.expect((try runCustomMessages(&h, .messages, "s", "p/m", null, &four_msgs)) == .message_complete);
        try std.testing.expectEqual(@as(u32, 4), h.mock.hits.load(.monotonic));
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[2], "\"signature\":\"A\"") != null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[2], "\"signature\":\"B\"") != null);
        try std.testing.expect(std.mem.find(u8, h.mock.bodies.items[3], "thinking") == null);
    }

    // 4. Guards: preserve=false, after-output, non-Anthropic protocols, unrelated 400, max_attempts=1,
    // repeated rejection does not commit cache, >2048-byte header ignored.
    const rej_400: MockServer.Reply = .{
        .status = "400 Bad Request",
        .body = "{\"error\":{\"message\":\"Invalid signature in thinking block\"}}",
    };

    // preserve=false
    {
        var h: Harness = undefined;
        try h.init(&.{ rej_400, .{ .body = messages_ok } });
        defer h.deinit();
        try std.testing.expect((try runCustomMessages(&h, .messages, "s", "p/m", false, &history_msgs)) == .failed);
        try std.testing.expectEqual(@as(u32, 1), h.mock.hits.load(.monotonic));
    }
    // non-Anthropic protocols never use Messages thinking recovery
    for ([_]providers.Protocol{ .chat, .responses, .gemini }) |proto| {
        var h: Harness = undefined;
        try h.init(&.{ rej_400, .{ .body = ok_body } });
        defer h.deinit();
        try std.testing.expect((try runCustomMessages(&h, proto, "s", "p/m", null, &history_msgs)) == .failed);
        try std.testing.expectEqual(@as(u32, 1), h.mock.hits.load(.monotonic));
    }
    // unrelated 400 and after-output SSE error do not retry
    {
        var h: Harness = undefined;
        try h.init(&.{.{ .status = "400 Bad Request", .body = "{\"error\":{\"message\":\"Invalid tool schema\"}}" }});
        defer h.deinit();
        try std.testing.expect((try runCustomMessages(&h, .messages, "s", "p/m", null, &history_msgs)) == .failed);
        try std.testing.expectEqual(@as(u32, 1), h.mock.hits.load(.monotonic));
    }
    {
        var h: Harness = undefined;
        try h.init(&.{
            .{ .body = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"c\"}}\n\n" ++
                "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"visible\"}}\n\n" ++
                "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Invalid signature in thinking block\"}}\n\n" },
            .{ .body = messages_ok },
        });
        defer h.deinit();
        try std.testing.expect((try runCustomMessages(&h, .messages, "s", "p/m", null, &history_msgs)) == .failed);
        try std.testing.expectEqual(@as(u32, 1), h.mock.hits.load(.monotonic));
    }
    // max_attempts=1 caps recovery retries
    {
        var h: Harness = undefined;
        try h.init(&.{ rej_400, .{ .body = messages_ok } });
        defer h.deinit();
        h.custom.max_attempts = 1;
        try std.testing.expect((try runCustomMessages(&h, .messages, "s", "p/m", null, &history_msgs)) == .failed);
        try std.testing.expectEqual(@as(u32, 1), h.mock.hits.load(.monotonic));
    }
    // unsuccessful recovery does not commit to cache
    {
        var h: Harness = undefined;
        try h.init(&.{ rej_400, rej_400, .{ .body = messages_ok } });
        defer h.deinit();
        h.mock.recordBodies(std.testing.allocator);
        try std.testing.expect((try runCustomMessages(&h, .messages, "s", "p/m", null, &history_msgs)) == .failed);
        try std.testing.expectEqual(@as(u32, 2), h.mock.hits.load(.monotonic));
        try std.testing.expect((try runCustomMessages(&h, .messages, "s", "p/m", null, &history_msgs)) == .message_complete);
        try std.testing.expectEqualStrings(h.mock.bodies.items[0], h.mock.bodies.items[2]);
    }
    // reasoning-only EOF on attempt 1 exposes output, so attempt 2 must not run thinking recovery
    {
        var h: Harness = undefined;
        try h.init(&.{
            .{ .body = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"c\"}}\n\n" ++
                "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n" ++
                "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hm\"}}\n\n" },
            rej_400,
            .{ .body = messages_ok },
        });
        defer h.deinit();
        try std.testing.expect((try runCustomMessages(&h, .messages, "s-exp", "p/m", null, &history_msgs)) == .failed);
        try std.testing.expectEqual(@as(u32, 2), h.mock.hits.load(.monotonic));
    }
    // oversized (>2048-byte) mismatch header is ignored, so short binding does not recover
    {
        var big_hdr: [2049]u8 = @splat('x');
        var hdr_line: [2100]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&hdr_line, "anthropic-thinking-prefix-mismatch: {s}\r\n", .{&big_hdr});
        var h: Harness = undefined;
        try h.init(&.{
            .{
                .status = "400 Bad Request",
                .headers = hdr,
                .body = "{\"message\":\"The block is bound to a different conversation.\"}",
            },
            .{ .body = messages_ok },
        });
        defer h.deinit();
        try std.testing.expect((try runCustomMessages(&h, .messages, "s", "p/m", null, &history_msgs)) == .failed);
        try std.testing.expectEqual(@as(u32, 1), h.mock.hits.load(.monotonic));
    }
}

test "provider: tool_calls stop without content bypasses empty-completion retries" {
    const empty_tool_stop = "data: {\"id\":\"i\",\"model\":\"m\",\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n";
    const thinking_tool_stop = "data: {\"id\":\"i\",\"model\":\"m\",\"choices\":[{\"delta\":{\"reasoning_content\":\"hmm\"},\"finish_reason\":null}]}\n\n" ++ empty_tool_stop;
    const empty_normal_stop = "data: {\"id\":\"i\",\"model\":\"m\",\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";

    // Empty and thinking-only tool_calls responses complete in 1 hit so Turn handles malformed tool-use retry.
    for ([_][]const u8{ empty_tool_stop, thinking_tool_stop }) |body| {
        var h: Harness = undefined;
        try h.init(&.{.{ .body = body }});
        defer h.deinit();
        const r = (try h.run(0, 0)).message_complete;
        try std.testing.expectEqual(types.StopReason.tool_use, r.stop_reason.?);
        try std.testing.expectEqual(@as(u32, 1), h.mock.hits.load(.monotonic));
    }

    // Empty normal stop still retries up to 2 times (3 hits) and fails with empty_completion.
    var h: Harness = undefined;
    try h.init(&.{.{ .body = empty_normal_stop }});
    const e = (try h.run(0, 0)).failed;
    try std.testing.expectEqual(types.ErrorKind.empty_completion, e.kind);
    try std.testing.expectEqual(@as(u32, 3), h.mock.hits.load(.monotonic));
    h.deinit();

    // An empty normal stop followed by an empty tool_calls stop delivers message_complete on attempt 2.
    try h.init(&.{ .{ .body = empty_normal_stop }, .{ .body = empty_tool_stop } });
    defer h.deinit();
    const r = (try h.run(0, 0)).message_complete;
    try std.testing.expectEqual(types.StopReason.tool_use, r.stop_reason.?);
    try std.testing.expectEqual(@as(u32, 2), h.mock.hits.load(.monotonic));
}

test "provider: request image limits honor env variables without mutating request" {
    var h: Harness = undefined;
    try h.init(&.{.{ .body = ok_body }});
    defer h.deinit();
    h.mock.gpa = std.testing.allocator;
    try h.t.env.put("QODER_MAX_REQUEST_IMAGES", "3");
    try h.t.env.put("QODER_REQUEST_IMAGE_HEADROOM_RATIO", "0.4");
    h.custom.deinit();
    h.custom.init(h.t.rt, h.t.env, .{ .catalog = .{} });

    const a = h.arena.allocator();
    const p: providers.ProviderConfig = .{
        .id = "p",
        .base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{h.mock.server.socket.address.getPort()}),
        .api_key = "KEY",
        .protocol = .chat,
        .auth = .bearer,
        .default_model = "m",
        .models = &.{},
    };
    const model: providers.ModelInfo = .{ .id = "m", .key = "p/m", .display_name = "m", .vision = true };
    const msgs = [_]types.Message{.{ .role = .user, .blocks = &.{
        .{ .text = .{ .text = "inspect" } },
        .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "AAA0" } } },
        .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "AAA1" } } },
        .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "AAA2" } } },
        .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "AAA3" } } },
    } }};
    const req: types.Request = .{
        .session_id = "s",
        .request_id = "r",
        .system = &.{},
        .messages = &msgs,
        .tools = &.{},
        .cancel = &h.cancel,
    };
    const provider = h.custom.provider();
    try provider.vtable.inference(provider.ptr, h.t.rt, a, .{ .provider = &p, .model = &model, .params = .{} }, &req, .{ .ctx = &h, .func = Harness.on });
    h.t.rt.pumpUntil(&h.done);
    while (h.t.rt.inflight > 0) h.t.rt.pumpOnce();
    try std.testing.expect(h.events.items[h.events.items.len - 1] == .message_complete);
    const body = h.mock.lastBody().?;
    try std.testing.expect(std.mem.find(u8, body, "AAA0") == null);
    try std.testing.expect(std.mem.find(u8, body, "AAA1") == null);
    try std.testing.expect(std.mem.find(u8, body, "AAA2") != null);
    try std.testing.expect(std.mem.find(u8, body, "AAA3") != null);
    // Stored request messages keep all 4 images.
    try std.testing.expectEqual(@as(usize, 5), msgs[0].blocks.len);
}
