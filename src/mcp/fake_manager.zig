//! A stand-in for the MCP manager in tests of the control protocol. Used only
//! when `QODERCLI_ZIG_TEST_MCP_MANAGER=1`, next to the other test tools. It
//! knows a few servers whose names say how they behave:
//!
//! github, gitlab  need a person; the state of a callback must be "abc"
//! quiet           signs in without one
//! local           has no OAuth
//! slow            never answers until it is canceled
//!
//! Switching "needs:<server>" or "scope:<server>" on reports that the server
//! needs a sign-in, or more rights.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const auth = @import("auth.zig");
const Status = @import("Client.zig").Status;
const Allocator = std.mem.Allocator;

pub const FakeManager = struct {
    rt: *c.Runtime,
    needs_auth: ?auth.NeedsAuthCallback = null,
    servers: [5]Server = .{ .{ .name = "github" }, .{ .name = "gitlab" }, .{ .name = "quiet" }, .{ .name = "local", .status = .connected }, .{ .name = "slow" } },

    const Server = struct { name: []const u8, status: Status = .auth_required, flow: bool = false };

    pub fn manager(f: *FakeManager) auth.Manager {
        return .{ .ptr = f, .vtable = &.{
            .authStart = authStart,
            .authComplete = authComplete,
            .authCancel = authCancel,
            .authClear = authClear,
            .injectToken = injectToken,
            .onNeedsAuth = onNeedsAuth,
            .reconnect = reconnect,
            .setEnabled = setEnabled,
            .statuses = statuses,
        } };
    }

    fn from(ptr: *anyopaque) *FakeManager {
        return @ptrCast(@alignCast(ptr));
    }

    fn find(f: *FakeManager, name: []const u8) ?*Server {
        for (&f.servers) |*s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    /// Delivers one answer later, or once `cancel` is set.
    const Answer = struct {
        arena: std.heap.ArenaAllocator,
        rt: *c.Runtime,
        cancel: ?*const c.Cancel = null,
        what: union(enum) { start: struct { auth.AuthStartCont, auth.AuthStarted }, done: struct { auth.AuthDoneCont, auth.AuthDone } },

        fn deliver(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const x: *Answer = @ptrCast(@alignCast(ctx.?));
            switch (x.what) {
                .start => |s| s[0].func(s[0].ctx, rt, s[1]),
                .done => |d| d[0].func(d[0].ctx, rt, d[1]),
            }
            var arena = x.arena;
            arena.deinit();
        }

        fn wait(_: Allocator, x: *Answer) c.Runtime.Result {
            x.cancel.?.sleep(x.rt.io, 60_000) catch {};
            return .{};
        }
    };

    fn answer(f: *FakeManager, cancel: ?*const c.Cancel) *Answer {
        var arena: std.heap.ArenaAllocator = .init(f.rt.gpa);
        const x = arena.allocator().create(Answer) catch @panic("out of memory");
        x.* = .{ .arena = arena, .rt = f.rt, .cancel = cancel, .what = undefined };
        return x;
    }

    fn send(f: *FakeManager, x: *Answer) void {
        if (x.cancel != null) {
            f.rt.spawn(.{ .ctx = x, .func = Answer.deliver }, Answer.wait, x) catch @panic("out of memory");
        } else f.rt.complete(.{ .ctx = x, .func = Answer.deliver }, .{});
    }

    fn authStart(ptr: *anyopaque, server: []const u8, redirect_uri: ?[]const u8, cancel: *const c.Cancel, cont: auth.AuthStartCont) void {
        const f = from(ptr);
        const s = f.find(server);
        const slow = std.mem.eql(u8, server, "slow");
        const x = f.answer(if (slow) cancel else null);
        const a = x.arena.allocator();
        x.what = .{ .start = .{ cont, startResult(a, s, server, redirect_uri) catch .{ .failed = "Out of memory" } } };
        f.send(x);
    }

    fn startResult(a: Allocator, found: ?*Server, name: []const u8, redirect_uri: ?[]const u8) Allocator.Error!auth.AuthStarted {
        const s = found orelse return .{ .failed = try auth.unknownServer(a, name) };
        if (std.mem.eql(u8, name, "local")) return .{ .failed = try auth.noOAuth(a, name) };
        if (std.mem.eql(u8, name, "slow")) return .{ .failed = "Canceled" };
        if (std.mem.eql(u8, name, "quiet")) {
            s.status = .connected;
            return .silent;
        }
        if (s.flow) return .{ .failed = try auth.alreadyInProgress(a, name) };
        s.flow = true;
        const redirect = try a.dupe(u8, redirect_uri orelse "http://localhost:3118/callback");
        return .{ .needs_user = .{
            .server = s.name,
            .auth_url = try std.fmt.allocPrint(a, "https://auth.test/authorize?state=abc&redirect_uri={s}", .{redirect}),
            .state = "abc",
            .scopes = &.{"repo"},
            .redirect_uri = redirect,
        } };
    }

    fn finish(f: *FakeManager, cont: auth.AuthDoneCont, problem: ?[]const u8) void {
        const x = f.answer(null);
        x.what = .{ .done = .{ cont, if (problem) |p| .{ .failed = x.arena.allocator().dupe(u8, p) catch "Out of memory" } else .ok } };
        f.send(x);
    }

    fn authComplete(ptr: *anyopaque, server: []const u8, how: auth.AuthCompletion, _: *const c.Cancel, cont: auth.AuthDoneCont) void {
        const f = from(ptr);
        var buf: [256]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buf);
        const s = f.find(server);
        if (s == null or !s.?.flow) return f.finish(cont, auth.notInProgress(fixed.allocator(), server) catch "no OAuth flow in progress");
        const good = switch (how) {
            .callback_url => |url| std.mem.find(u8, url, "state=abc") != null,
            .code => |x| x.state == null or std.mem.eql(u8, x.state.?, "abc"),
            .token => true,
        };
        if (!good) return f.finish(cont, "OAuth state does not match");
        s.?.flow = false;
        s.?.status = .connected;
        f.finish(cont, null);
    }

    fn authCancel(ptr: *anyopaque, server: []const u8) bool {
        const s = from(ptr).find(server) orelse return false;
        defer s.flow = false;
        return s.flow;
    }

    fn authClear(ptr: *anyopaque, server: []const u8, cont: auth.AuthDoneCont) void {
        const f = from(ptr);
        if (f.find(server)) |s| s.status = .auth_required;
        f.finish(cont, null); // also for a server that is not configured
    }

    fn injectToken(ptr: *anyopaque, server: []const u8, _: auth.OAuthToken, cont: auth.AuthDoneCont) void {
        const f = from(ptr);
        f.change(server, .connected, cont);
    }

    fn change(f: *FakeManager, server: []const u8, status: Status, cont: auth.AuthDoneCont) void {
        var buf: [256]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buf);
        const s = f.find(server) orelse return f.finish(cont, auth.unknownServer(fixed.allocator(), server) catch "unknown MCP server");
        s.status = status;
        f.finish(cont, null);
    }

    fn onNeedsAuth(ptr: *anyopaque, cb: ?auth.NeedsAuthCallback) void {
        from(ptr).needs_auth = cb;
    }

    fn reconnect(ptr: *anyopaque, server: []const u8, cancel: *const c.Cancel, cont: auth.AuthDoneCont) void {
        const f = from(ptr);
        if (std.mem.eql(u8, server, "slow")) {
            const x = f.answer(cancel);
            x.what = .{ .done = .{ cont, .{ .failed = "Canceled" } } };
            return f.send(x);
        }
        f.change(server, .connected, cont);
    }

    fn setEnabled(ptr: *anyopaque, server: []const u8, enabled: bool, cont: auth.AuthDoneCont) void {
        const f = from(ptr);
        for ([_]struct { []const u8, auth.NeedsAuthReason }{ .{ "needs:", .unauthorized }, .{ "scope:", .insufficient_scope } }) |x| {
            if (!std.mem.startsWith(u8, server, x[0])) continue;
            f.finish(cont, null);
            if (f.needs_auth) |cb| cb.func(cb.ctx, f.rt, server[x[0].len..], x[1]);
            return;
        }
        f.change(server, if (enabled) .connected else .disabled, cont);
    }

    fn statuses(ptr: *anyopaque, a: Allocator) Allocator.Error![]const auth.ServerStatus {
        const f = from(ptr);
        const out = try a.alloc(auth.ServerStatus, f.servers.len);
        for (out, f.servers) |*x, s| x.* = .{ .name = s.name, .status = s.status };
        return out;
    }
};
