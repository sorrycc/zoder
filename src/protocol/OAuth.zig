//! MCP sign-in over the control protocol: answers the requests of the host and
//! tells it, with `mcp_oauth_required`, when a server needs a sign-in. The
//! flows themselves belong to the MCP manager. Main thread only.

const OAuth = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const auth = @import("../mcp/auth.zig");
const wire = @import("oauth_wire.zig");
const Control = @import("Control.zig");
const Pending = @import("Pending.zig");
const Allocator = std.mem.Allocator;

/// Shorter than the 60 seconds the SDK waits.
pub const default_limit_ms = 55_000;
/// How long a person may take.
const user_timeout_ms = 5 * 60_000;
const max_waiting = 100;
/// The SDK says this when the program did not register a callback.
const no_callback_prefix = "MCP OAuth required but no on_mcp_oauth_required";

pub const Name = enum { mcp_authenticate, mcp_oauth_callback_url, mcp_inject_token, mcp_clear_auth, mcp_reconnect, mcp_toggle };

control: *Control,
manager: auth.Manager,
limit_ms: u64 = default_limit_ms,
/// The host is the Python SDK, the only one that knows `mcp_oauth_required`.
may_push: bool,
/// Set after the reply to `initialize`.
ready: bool = false,
/// The host answered a push, so more than one at a time makes sense.
confirmed: bool = false,
ops: ?*Op = null,
pushes: ?*Push = null,
/// Servers that need a sign-in the host has not heard of.
waiting: std.ArrayList([]const u8) = .empty,

pub fn start(o: *OAuth) void {
    o.manager.vtable.onNeedsAuth(o.manager.ptr, .{ .ctx = o, .func = onNeedsAuth });
}

/// No operation may be open.
pub fn deinit(o: *OAuth) void {
    const gpa = o.control.rt.gpa;
    for (o.waiting.items) |s| gpa.free(s);
    o.waiting.deinit(gpa);
}

// ---- requests of the host ---------------------------------------------------

const Op = struct {
    o: *OAuth,
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    server: []const u8,
    name: Name,
    cancel: c.Cancel,
    timer: ?c.Runtime.TimerId = null,
    /// The host got its reply, or wants none any more.
    answered: bool = false,
    next: ?*Op = null,

    fn close(op: *Op) void {
        op.answered = true;
        if (op.timer) |t| op.o.control.rt.cancelTimer(t);
        op.timer = null;
    }

    fn fail(op: *Op, text: []const u8) void {
        if (op.answered) return;
        op.close();
        op.o.control.fail(op.id, text, null);
    }

    fn onTimeout(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const op: *Op = @ptrCast(@alignCast(ctx.?));
        op.timer = null;
        const what: []const u8 = switch (op.name) {
            .mcp_reconnect, .mcp_toggle => "MCP",
            else => "MCP OAuth",
        };
        if (op.name == .mcp_authenticate) op.cancel.set(); // nobody would see its address
        op.fail(std.fmt.allocPrint(op.arena.allocator(), "{s} request timed out for \"{s}\"", .{ what, op.server }) catch "MCP request timed out");
    }

    fn onStarted(ctx: *anyopaque, _: *c.Runtime, r: auth.AuthStarted) void {
        const op: *Op = @ptrCast(@alignCast(ctx));
        defer op.finish();
        if (op.answered) return;
        if (r == .failed) return op.fail(r.failed);
        const data = wire.encodeStarted(op.arena.allocator(), r) catch return op.fail("Out of memory");
        op.close();
        op.o.control.reply(op.id, data);
    }

    fn onDone(ctx: *anyopaque, _: *c.Runtime, r: auth.AuthDone) void {
        const op: *Op = @ptrCast(@alignCast(ctx));
        defer op.finish();
        if (op.answered) return;
        if (r == .failed) return op.fail(r.failed);
        op.close();
        op.o.control.reply(op.id, null);
    }

    /// The manager is done with it.
    fn finish(op: *Op) void {
        op.close();
        var at = &op.o.ops;
        while (at.*) |x| : (at = &x.next) if (x == op) {
            at.* = op.next;
            break;
        };
        var arena = op.arena; // holds `op` itself
        arena.deinit();
    }
};

/// Checks a request and hands it to the manager. Replies now or later.
pub fn handle(o: *OAuth, id: []const u8, name: Name, body: json.Value) Allocator.Error!void {
    const k = o.control;
    const server = wire.text(body, "serverName") orelse
        return k.fail(id, if (name == .mcp_oauth_callback_url) "`serverName` and `callbackUrl` are required" else "`serverName` is required", null);
    var token: auth.OAuthToken = undefined;
    switch (name) {
        .mcp_oauth_callback_url => if (wire.text(body, "callbackUrl") == null) return k.fail(id, "`serverName` and `callbackUrl` are required", null),
        .mcp_inject_token => switch (wire.decodeToken(json.get(body, "token"))) {
            .ok => |t| token = t,
            .problem => |text| return k.fail(id, text, null),
        },
        .mcp_toggle => if ((json.get(body, "enabled") orelse .null) != .bool) return k.fail(id, "`enabled` must be a boolean", null),
        else => {},
    }

    var arena: std.heap.ArenaAllocator = .init(k.rt.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const op = try a.create(Op);
    const own_id = try a.dupe(u8, id);
    const own_server = try a.dupe(u8, server);
    op.* = .{ .o = o, .arena = arena, .id = own_id, .server = own_server, .name = name, .cancel = .{ .parent = &k.rt.root_cancel } };
    op.timer = try k.rt.after(o.limit_ms, .{ .ctx = op, .func = Op.onTimeout });
    op.next = o.ops;
    o.ops = op;

    const m = o.manager;
    const done: auth.AuthDoneCont = .{ .ctx = op, .func = Op.onDone };
    switch (name) {
        .mcp_authenticate => {
            // What the host asks for itself goes before what it was offered.
            if (o.pushFor(server)) |p| p.abandon();
            m.vtable.authStart(m.ptr, server, wire.text(body, "redirectUri"), &op.cancel, .{ .ctx = op, .func = Op.onStarted });
        },
        .mcp_oauth_callback_url => m.vtable.authComplete(m.ptr, server, .{ .callback_url = wire.text(body, "callbackUrl").? }, &op.cancel, done),
        .mcp_inject_token => {
            if (o.pushFor(server)) |p| p.abandon();
            _ = m.vtable.authCancel(m.ptr, server);
            m.vtable.injectToken(m.ptr, server, token, done);
        },
        .mcp_clear_auth => {
            if (o.pushFor(server)) |p| p.abandon();
            _ = m.vtable.authCancel(m.ptr, server);
            m.vtable.authClear(m.ptr, server, done);
        },
        .mcp_reconnect => m.vtable.reconnect(m.ptr, server, &op.cancel, done),
        .mcp_toggle => m.vtable.setEnabled(m.ptr, server, json.boolean(body, "enabled"), done),
    }
}

/// The host takes a request back that is being worked on. Only what waits for
/// the network can be stopped; the rest ends as if nothing had happened.
pub fn cancelRequest(o: *OAuth, id: []const u8) void {
    var next = o.ops;
    while (next) |op| : (next = op.next) if (!op.answered and std.mem.eql(u8, op.id, id)) {
        switch (op.name) {
            .mcp_authenticate, .mcp_oauth_callback_url, .mcp_reconnect => {
                op.close();
                op.cancel.set();
            },
            else => {},
        }
        return;
    };
}

/// The session ends: nothing is signed in any more.
pub fn stop(o: *OAuth) void {
    o.ready = false;
    var next = o.ops;
    while (next) |op| : (next = op.next) {
        op.fail("Session ended");
        op.cancel.set();
    }
    var offer = o.pushes;
    while (offer) |p| : (offer = p.next) p.cancel.set();
}

// ---- telling the host -------------------------------------------------------

const Push = struct {
    o: *OAuth,
    arena: std.heap.ArenaAllocator,
    server: []const u8,
    cancel: c.Cancel,
    /// While the host decides.
    request: ?[36]u8 = null,
    next: ?*Push = null,

    /// The host acts by itself: takes the offer back and ends its flow.
    fn abandon(p: *Push) void {
        p.cancel.set();
        if (p.request) |id| _ = p.o.control.pending.cancel(&id, .withdrawn);
        _ = p.o.manager.vtable.authCancel(p.o.manager.ptr, p.server);
    }

    fn onStarted(ctx: *anyopaque, _: *c.Runtime, r: auth.AuthStarted) void {
        const p: *Push = @ptrCast(@alignCast(ctx));
        // Silent success and failure show in `mcp_status`.
        if (r != .needs_user or p.cancel.requested()) return p.finish();
        p.offer(r.needs_user) catch {
            _ = p.o.manager.vtable.authCancel(p.o.manager.ptr, p.server);
            p.finish();
        };
    }

    fn offer(p: *Push, x: auth.AuthStart) Pending.SendError!void {
        const body = try wire.encodeRequired(p.arena.allocator(), x);
        const id = try p.o.control.pending.send(body, .{ .kind = .mcp_oauth_required, .timeout_ms = user_timeout_ms }, .{ .ctx = p, .func = onReply });
        p.request = id[0..36].*;
    }

    fn onReply(ctx: *anyopaque, _: *c.Runtime, r: Pending.Outcome) void {
        const p: *Push = @ptrCast(@alignCast(ctx));
        const o = p.o;
        const m = o.manager;
        p.request = null;
        switch (r) {
            .success => |v| {
                o.confirmed = true;
                if (wire.decodeResolution(v)) |how| {
                    const done: auth.AuthDoneCont = .{ .ctx = p, .func = onDone };
                    if (how == .token) {
                        _ = m.vtable.authCancel(m.ptr, p.server);
                        m.vtable.injectToken(m.ptr, p.server, how.token, done);
                    } else m.vtable.authComplete(m.ptr, p.server, how, &p.cancel, done);
                    return;
                }
            },
            .failure => |f| if (std.mem.startsWith(u8, f.message, no_callback_prefix)) {
                o.may_push = false;
            } else {
                o.confirmed = true;
            },
            // `abandon` has ended the flow already.
            .cancelled => |cause| if (cause == .withdrawn) return p.finish(),
        }
        _ = m.vtable.authCancel(m.ptr, p.server);
        p.finish();
    }

    fn onDone(ctx: *anyopaque, _: *c.Runtime, _: auth.AuthDone) void {
        const p: *Push = @ptrCast(@alignCast(ctx));
        p.finish();
    }

    fn finish(p: *Push) void {
        const o = p.o;
        var at = &o.pushes;
        while (at.*) |x| : (at = &x.next) if (x == p) {
            at.* = p.next;
            break;
        };
        var arena = p.arena; // holds `p` itself
        arena.deinit();
        o.advance();
    }
};

fn pushFor(o: *OAuth, server: []const u8) ?*Push {
    var next = o.pushes;
    while (next) |p| : (next = p.next) if (std.mem.eql(u8, p.server, server)) return p;
    return null;
}

/// The reason does not matter here: a server that only lacks a scope stays
/// connected, and a failed sign-in leaves it that way.
fn onNeedsAuth(ctx: *anyopaque, _: *c.Runtime, server: []const u8, _: auth.NeedsAuthReason) void {
    const o: *OAuth = @ptrCast(@alignCast(ctx));
    if (!o.may_push or o.waiting.items.len >= max_waiting) return;
    const gpa = o.control.rt.gpa;
    const own = gpa.dupe(u8, server) catch return;
    o.waiting.append(gpa, own) catch return gpa.free(own);
    o.advance();
}

/// Offers what waits. One server at a time until the host has shown that it
/// handles this; every offer registers a client with the server.
pub fn advance(o: *OAuth) void {
    const gpa = o.control.rt.gpa;
    while (o.waiting.items.len > 0) {
        if (!o.ready or !o.control.open) return;
        if (!o.confirmed and o.pushes != null) return;
        const server = o.waiting.orderedRemove(0);
        defer gpa.free(server);
        if (!o.may_push or o.busy(server)) continue;
        o.push(server) catch {};
    }
}

fn busy(o: *OAuth, server: []const u8) bool {
    if (o.pushFor(server) != null) return true;
    var next = o.ops;
    while (next) |op| : (next = op.next) if (std.mem.eql(u8, op.server, server)) return true;
    return false;
}

fn push(o: *OAuth, server: []const u8) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(o.control.rt.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const p = try a.create(Push);
    const own = try a.dupe(u8, server);
    p.* = .{ .o = o, .arena = arena, .server = own, .cancel = .{ .parent = &o.control.rt.root_cancel }, .next = o.pushes };
    o.pushes = p;
    o.manager.vtable.authStart(o.manager.ptr, own, null, &p.cancel, .{ .ctx = p, .func = Push.onStarted });
}
