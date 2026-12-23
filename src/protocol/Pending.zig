//! Requests to the host that wait for a reply. The only place where such a
//! request can end: a reply, a cancellation and the timeout race, the first
//! one wins, and the continuation runs exactly once. Main thread only.

const Pending = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const c = @import("../runtime/contracts.zig");
const envelope = @import("envelope.zig");
const Allocator = std.mem.Allocator;

pub const max_pending_outbound = 4096;
/// The SDK gives up on lines over 1 MiB.
pub const max_control_request_bytes = 1_000_000;

pub const Kind = enum { can_use_tool, hook_callback, mcp_message, get_model_policy, mcp_oauth_required };

pub const CancelCause = enum {
    withdrawn,
    interrupted,
    timeout,
    channel_closed,
    session_end,
    host_cancelled,

    /// Whether the host still waits for this request and can hear about it.
    fn announced(x: CancelCause) bool {
        return switch (x) {
            .withdrawn, .interrupted, .timeout => true,
            .channel_closed, .session_end, .host_cancelled => false,
        };
    }
};

pub const Outcome = union(enum) {
    /// null: the reply had no data.
    success: ?json.Value,
    failure: struct { message: []const u8, code: ?[]const u8 = null },
    cancelled: CancelCause,
};

/// Main thread, exactly once, never from inside `send` or `cancel`. The
/// outcome is valid only during the call.
pub const ReplyCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *c.Runtime, Outcome) void,
};

pub const SendError = error{ OutOfMemory, TooLarge, TooMany, Closed };

pub const Options = struct {
    kind: Kind,
    /// null waits forever.
    timeout_ms: ?u64 = null,
    /// null: the request belongs to the session, not to an agent.
    owner: ?*c.Scope = null,
};

/// Writes one control line.
pub const Sink = struct {
    ptr: *anyopaque,
    write: *const fn (*anyopaque, json.Value) void,
};

rt: *c.Runtime,
sink: Sink,
map: std.StringArrayHashMapUnmanaged(*Entry) = .empty,
/// The input ended: nobody can answer any more.
closed: bool = false,

const Entry = struct {
    p: *Pending,
    id: ids.Uuid,
    kind: Kind,
    owner: ?*c.Scope,
    timer: ?c.Runtime.TimerId = null,
    cont: ReplyCont,
    cause: CancelCause = undefined,
    node: c.Runtime.Node = undefined,

    fn onTimeout(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const e: *Entry = @ptrCast(@alignCast(ctx.?));
        e.timer = null;
        _ = e.p.cancel(&e.id, .timeout);
    }

    fn onCancelled(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const e: *Entry = @ptrCast(@alignCast(ctx.?));
        e.cont.func(e.cont.ctx, rt, .{ .cancelled = e.cause });
    }

    fn dispose(node: *c.Runtime.Node, rt: *c.Runtime) void {
        const e: *Entry = @fieldParentPtr("node", node);
        e.destroy(rt);
    }

    fn destroy(e: *Entry, rt: *c.Runtime) void {
        if (e.owner) |s| s.release();
        rt.gpa.destroy(e);
    }
};

/// Every request must have ended; see `cancelAll`.
pub fn deinit(p: *Pending) void {
    std.debug.assert(p.map.count() == 0);
    p.map.deinit(p.rt.gpa);
}

/// Sends a request and returns its id, which is valid while it waits. After an
/// error the continuation never runs.
pub fn send(p: *Pending, body: json.Value, opts: Options, cont: ReplyCont) SendError![]const u8 {
    if (p.closed) return error.Closed;
    if (p.map.count() >= max_pending_outbound) return error.TooMany;
    if (json.encodedLen(body) > max_control_request_bytes) return error.TooLarge;
    const gpa = p.rt.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const e = try gpa.create(Entry);
    errdefer gpa.destroy(e);
    e.* = .{ .p = p, .id = ids.newUuid(p.rt.io), .kind = opts.kind, .owner = opts.owner, .cont = cont };
    const frame = try envelope.request(arena.allocator(), &e.id, body);
    try p.map.put(gpa, &e.id, e);
    errdefer _ = p.map.orderedRemove(&e.id);
    if (opts.timeout_ms) |ms| e.timer = try p.rt.after(ms, .{ .ctx = e, .func = Entry.onTimeout });
    if (opts.owner) |s| s.retain();
    p.sink.write(p.sink.ptr, frame);
    return &e.id;
}

fn take(p: *Pending, id: []const u8) ?*Entry {
    const e = (p.map.fetchOrderedRemove(id) orelse return null).value;
    if (e.timer) |t| p.rt.cancelTimer(t);
    return e;
}

/// Delivers a reply, before it returns. False: unknown or already ended.
pub fn settle(p: *Pending, id: []const u8, o: Outcome) bool {
    const e = p.take(id) orelse return false;
    e.cont.func(e.cont.ctx, p.rt, o);
    e.destroy(p.rt);
    return true;
}

/// Ends a request without a reply; its continuation runs later. A reply that
/// still arrives finds nothing.
pub fn cancel(p: *Pending, id: []const u8, cause: CancelCause) bool {
    const e = p.take(id) orelse return false;
    if (cause.announced()) {
        var arena: std.heap.ArenaAllocator = .init(p.rt.gpa);
        defer arena.deinit();
        // Without memory the host only learns less; the request still ends.
        if (envelope.cancel(arena.allocator(), &e.id)) |frame| p.sink.write(p.sink.ptr, frame) else |_| {}
    }
    e.cause = cause;
    e.node = .{ .cont = .{ .ctx = e, .func = Entry.onCancelled }, .dispose = Entry.dispose };
    p.rt.post(&e.node);
    return true;
}

/// Ends what `scope` and its foreground descendants asked. Background agents
/// keep their questions.
pub fn cancelOwned(p: *Pending, scope: *c.Scope, cause: CancelCause) void {
    p.cancelWhere(scope, null, cause);
}

/// Like `cancelOwned`, for one kind of request.
pub fn cancelOwnedKind(p: *Pending, scope: *c.Scope, kind: Kind, cause: CancelCause) void {
    p.cancelWhere(scope, kind, cause);
}

fn cancelWhere(p: *Pending, scope: *c.Scope, kind: ?Kind, cause: CancelCause) void {
    var i: usize = 0;
    while (i < p.map.count()) {
        const e = p.map.values()[i];
        const wanted = belongs(e.owner, scope) and (kind == null or e.kind == kind.?);
        if (!wanted) i += 1 else _ = p.cancel(&e.id, cause); // removes entry `i`
    }
}

fn belongs(owner: ?*c.Scope, scope: *c.Scope) bool {
    var x = owner;
    while (x) |s| : (x = s.parent) {
        if (s == scope) return true;
        if (s.background) return false;
    }
    return false;
}

/// For the end of the input and of the session.
pub fn cancelAll(p: *Pending, cause: CancelCause) void {
    while (p.map.count() > 0) _ = p.cancel(&p.map.values()[p.map.count() - 1].id, cause);
}

pub fn count(p: *const Pending, kind: Kind) usize {
    var n: usize = 0;
    for (p.map.values()) |e| n += @intFromBool(e.kind == kind);
    return n;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;
const Scope = @import("../runtime/Scope.zig");

const Host = struct {
    t: c.Runtime.Testing,
    p: Pending,
    frames: std.ArrayList(u8) = .empty,
    log: std.ArrayList(u8) = .empty,

    fn init(h: *Host) !void {
        const t: c.Runtime.Testing = try .init();
        h.* = .{ .t = t, .p = .{ .rt = t.rt, .sink = .{ .ptr = h, .write = write } } };
    }
    fn deinit(h: *Host) void {
        h.p.cancelAll(.session_end);
        while (h.t.rt.busy()) h.t.rt.pumpOnce();
        h.p.deinit();
        h.frames.deinit(testing.allocator);
        h.log.deinit(testing.allocator);
        h.t.deinit();
    }
    fn write(ptr: *anyopaque, v: json.Value) void {
        const h: *Host = @ptrCast(@alignCast(ptr));
        h.frames.appendSlice(testing.allocator, if (std.mem.eql(u8, json.str(v, "type"), "control_request")) "R" else "C") catch {};
    }
    fn on(ptr: *anyopaque, _: *c.Runtime, o: Outcome) void {
        const h: *Host = @ptrCast(@alignCast(ptr));
        const text = switch (o) {
            .success => "ok",
            .failure => |f| f.message,
            .cancelled => |x| @tagName(x),
        };
        h.log.print(testing.allocator, "{s} ", .{text}) catch {};
    }
    fn ask(h: *Host, opts: Options) SendError![]const u8 {
        return h.p.send(.{ .object = .empty }, opts, .{ .ctx = h, .func = on });
    }
    fn pump(h: *Host) void {
        while (h.t.rt.busy()) h.t.rt.pumpOnce();
    }
};

test "Pending: the first end wins" {
    var h: Host = undefined;
    try h.init();
    defer h.deinit();
    const a: ids.Uuid = (try h.ask(.{ .kind = .can_use_tool }))[0..36].*;
    try testing.expect(h.p.settle(&a, .{ .success = null }));
    try testing.expect(!h.p.settle(&a, .{ .success = null }) and !h.p.cancel(&a, .withdrawn));
    const b: ids.Uuid = (try h.ask(.{ .kind = .can_use_tool }))[0..36].*;
    try testing.expect(h.p.cancel(&b, .withdrawn));
    try testing.expect(!h.p.settle(&b, .{ .success = null }));
    try testing.expectEqualStrings("ok ", h.log.items); // a cancellation is never delivered from inside `cancel`
    h.pump();
    try testing.expectEqualStrings("ok withdrawn ", h.log.items);
    try testing.expectEqualStrings("RRC", h.frames.items);
}

test "Pending: timeouts, and causes the host is not told about" {
    var h: Host = undefined;
    try h.init();
    defer h.deinit();
    _ = try h.ask(.{ .kind = .hook_callback, .timeout_ms = 5 });
    const quick: ids.Uuid = (try h.ask(.{ .kind = .hook_callback, .timeout_ms = 60_000 }))[0..36].*;
    try testing.expect(h.p.settle(&quick, .{ .failure = .{ .message = "bad" } }));
    while (h.p.map.count() > 0) h.t.rt.pumpOnce();
    h.pump();
    try testing.expectEqualStrings("bad timeout ", h.log.items);
    try testing.expectEqualStrings("RRC", h.frames.items);
    try testing.expectEqual(0, h.t.rt.timers.items.len);
    const x: ids.Uuid = (try h.ask(.{ .kind = .hook_callback }))[0..36].*;
    _ = h.p.cancel(&x, .host_cancelled);
    try testing.expectEqualStrings("RRCR", h.frames.items);
}

test "Pending: an interrupt leaves background agents alone" {
    var h: Host = undefined;
    try h.init();
    defer h.deinit();
    const view: c.ToolView = .{};
    const root = try Scope.create(h.t.rt, .{ .session_id = "s", .cwd = "/w", .tools = &view });
    const child = try Scope.create(h.t.rt, .{ .session_id = "s", .cwd = "/w", .tools = &view, .parent = root });
    const background = try Scope.create(h.t.rt, .{ .session_id = "s", .cwd = "/w", .tools = &view, .parent = root, .background = true });
    const nested = try Scope.create(h.t.rt, .{ .session_id = "s", .cwd = "/w", .tools = &view, .parent = background });
    for ([_]?*c.Scope{ root, child, background, nested, null }) |owner| _ = try h.ask(.{ .kind = .can_use_tool, .owner = owner });
    h.p.cancelOwned(root, .interrupted);
    try testing.expectEqual(3, h.p.count(.can_use_tool));
    h.p.cancelOwnedKind(background, .hook_callback, .withdrawn);
    try testing.expectEqual(3, h.p.count(.can_use_tool));
    h.p.cancelOwned(background, .interrupted);
    try testing.expectEqual(1, h.p.count(.can_use_tool));
    h.pump();
    for ([_]*c.Scope{ nested, background, child, root }) |s| s.release();
}

test "Pending: limits" {
    var h: Host = undefined;
    try h.init();
    defer h.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, max_control_request_bytes);
    @memset(big, 'x');
    try testing.expectError(error.TooLarge, h.p.send(try json.object(a, .{ .x = @as([]const u8, big) }), .{ .kind = .can_use_tool }, .{ .ctx = &h, .func = Host.on }));
    for (0..max_pending_outbound) |_| _ = try h.ask(.{ .kind = .mcp_message });
    try testing.expectError(error.TooMany, h.ask(.{ .kind = .mcp_message }));
    h.p.cancelAll(.channel_closed);
    h.p.closed = true;
    try testing.expectError(error.Closed, h.ask(.{ .kind = .mcp_message }));
}
