//! The bearer token of one server, for every request to it. Reads the store,
//! refreshes a token before it ends or when the server refuses it, and never
//! does that twice at the same time: not in this process, and not together
//! with another one. Called in jobs, from several threads.

const TokenSource = @This();

const std = @import("std");
const util = @import("../../base/util.zig");
const fetch = @import("../../model/fetch.zig");
const url_mod = @import("../url.zig");
const http = @import("../http.zig");
const Server = @import("../config.zig").Server;
const Cancel = @import("../../runtime/Cancel.zig");
const discovery = @import("discovery.zig");
const net = @import("net.zig");
const token = @import("token.zig");
const Store = @import("Store.zig");
const Allocator = std.mem.Allocator;
const Credential = Store.Credential;

/// How long the store is not looked at again.
const cache_ms = 60_000;
/// A token that ends sooner is replaced.
const early_ms = 5 * 60_000;

gpa: Allocator,
arena: std.heap.ArenaAllocator,
store: *const Store,
client: *fetch.HttpClient,
id: Store.Identity,
key: []const u8,
name: []const u8,
url: []const u8,
trusted: []const []const u8,
/// From the configuration. QC does not save the secret.
client_id: []const u8 = "",
client_secret: []const u8 = "",
/// Says something on stderr. Called in jobs.
warn: ?Warn = null,

mutex: std.Io.Mutex = .init,
/// Everything below belongs to whoever holds the mutex. Strings are in
/// `held`.
held: std.heap.ArenaAllocator,
now: ?Credential = null,
/// Monotonic.
fresh_until: i64 = 0,
/// Could not be saved, so the store does not have it.
only_here: bool = false,
/// The server did not take this one, and there was nothing better.
refused: []const u8 = "",
warned: bool = false,

/// Held only for a moment. Guards `seen`: all secrets so far.
seen_mutex: std.Io.Mutex = .init,
seen: std.ArrayList([]const u8) = .empty,

pub const Warn = struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void };

pub fn create(gpa: Allocator, store: *const Store, client: *fetch.HttpClient, server: *const Server) Allocator.Error!*TokenSource {
    const s = try gpa.create(TokenSource);
    errdefer gpa.destroy(s);
    s.* = .{ .gpa = gpa, .arena = .init(gpa), .held = .init(gpa), .store = store, .client = client, .id = undefined, .key = "", .name = "", .url = "", .trusted = &.{} };
    errdefer s.arena.deinit();
    const a = s.arena.allocator();
    s.id = try Store.identity(a, server);
    s.key = s.id.key;
    s.name = try a.dupe(u8, server.name);
    s.url = try a.dupe(u8, server.url);
    const c = try discovery.Config.read(a, server.oauth);
    const hosts = try a.dupe([]const u8, try c.hosts(a));
    for (hosts) |*h| h.* = try a.dupe(u8, h.*);
    s.trusted = hosts;
    s.client_id = try a.dupe(u8, c.client_id);
    s.client_secret = try a.dupe(u8, c.client_secret);
    return s;
}

/// No request may use it any more.
pub fn destroy(s: *TokenSource) void {
    const gpa = s.gpa;
    s.held.deinit();
    s.arena.deinit();
    gpa.destroy(s);
}

pub fn auth(s: *TokenSource) http.Auth {
    return .{ .ptr = s, .get = get };
}

fn lock(s: *TokenSource, cancel: *const Cancel) error{Canceled}!void {
    while (!s.mutex.tryLock()) try cancel.sleep(s.store.io, 10);
}

fn get(ptr: *anyopaque, a: Allocator, refused: ?[]const u8, cancel: *const Cancel) http.Bearer {
    const s: *TokenSource = @ptrCast(@alignCast(ptr));
    s.lock(cancel) catch return .none;
    defer s.mutex.unlock(s.store.io);
    return s.find(a, refused, cancel) catch .{ .failed = "Out of memory" };
}

fn find(s: *TokenSource, a: Allocator, refused: ?[]const u8, cancel: *const Cancel) Allocator.Error!http.Bearer {
    const io = s.store.io;
    if (refused == null) if (s.now) |c| if (c.access_token.len > 0 and util.monoMs(io) < s.fresh_until and !c.expired(s.wall())) return .{ .token = try a.dupe(u8, c.access_token) };
    if (!s.only_here) try s.reload(a);
    // A copy: a refresh looks at the store again, which frees what is held.
    const c = if (s.now) |*x| try x.clone(a) else return .none;
    if (c.access_token.len == 0) return .none;
    const bad = refused != null and std.mem.eql(u8, refused.?, c.access_token);
    if (!bad and std.mem.eql(u8, s.refused, c.access_token)) return .none;
    const soon = c.expires_at > 0 and s.wall() + early_ms >= c.expires_at;
    if (bad or soon) {
        if (!c.refreshable()) {
            if (bad) try s.giveUp(c.access_token);
            return if (bad or c.expired(s.wall())) .none else .{ .token = try a.dupe(u8, c.access_token) };
        }
        switch (try s.refresh(a, &c, cancel)) {
            .ok => {},
            .dead => return .none,
            .failed => |why| {
                // The old one may still do.
                if (!bad and !c.expired(s.wall())) return .{ .token = try a.dupe(u8, c.access_token) };
                return .{ .failed = try std.fmt.allocPrint(a, "The token for MCP server \"{s}\" could not be refreshed: {s}", .{ s.name, why }) };
            },
        }
    }
    s.fresh_until = util.monoMs(io) + cache_ms;
    return .{ .token = try a.dupe(u8, s.now.?.access_token) };
}

fn wall(s: *const TokenSource) i64 {
    return std.Io.Clock.real.now(s.store.io).toMilliseconds();
}

fn giveUp(s: *TokenSource, access: []const u8) Allocator.Error!void {
    s.refused = try s.arena.allocator().dupe(u8, access);
    s.fresh_until = 0;
}

/// Takes over what the store has now.
fn reload(s: *TokenSource, a: Allocator) Allocator.Error!void {
    switch (try s.store.load(a, &s.id)) {
        .ok => |saved| {
            var c = saved;
            if (c.client_secret.len == 0 and s.client_secret.len > 0 and std.mem.eql(u8, c.client_id, s.client_id)) {
                c.client_secret = s.client_secret;
                c.auth_method = "post";
            }
            try s.keep(&c);
        },
        .none => s.now = null,
        .refused => |why| {
            s.now = null;
            if (s.warn) |w| if (!s.warned) w.func(w.ptr, try std.fmt.allocPrint(a, "[mcp] The saved credentials of \"{s}\" are not used: {s}", .{ s.name, why }));
            s.warned = true;
        },
    }
}

fn keep(s: *TokenSource, c: *const Credential) Allocator.Error!void {
    // Cloned first: `c` may be the one that is held.
    var next: std.heap.ArenaAllocator = .init(s.gpa);
    errdefer next.deinit();
    const own = try c.clone(next.allocator());
    try s.noteSecrets(c);
    s.held.deinit();
    s.held = next;
    s.now = own;
}

fn noteSecrets(s: *TokenSource, c: *const Credential) Allocator.Error!void {
    s.seen_mutex.lockUncancelable(s.store.io);
    defer s.seen_mutex.unlock(s.store.io);
    for ([_][]const u8{ c.access_token, c.refresh_token, c.client_secret }) |x| {
        if (x.len == 0) continue;
        for (s.seen.items) |y| {
            if (std.mem.eql(u8, x, y)) break;
        } else try s.seen.append(s.arena.allocator(), try s.arena.allocator().dupe(u8, x));
    }
}

const Refreshed = union(enum) { ok, dead, failed: []const u8 };

/// `old` is what the store had a moment ago, in `a`. The new token is in `now`.
fn refresh(s: *TokenSource, a: Allocator, old: *const Credential, cancel: *const Cancel) Allocator.Error!Refreshed {
    const was = old.*;
    const l = try s.store.lock(a, &s.id, Store.lock_wait_ms, cancel);
    defer if (l) |x| x.release();
    if (!s.only_here) {
        // Another process may have been faster.
        try s.reload(a);
        const c = s.now orelse return .dead;
        if (!std.mem.eql(u8, c.access_token, was.access_token)) return .ok;
        for ([_][2][]const u8{ .{ c.issuer, was.issuer }, .{ c.client_id, was.client_id }, .{ c.token_url, was.token_url } }) |p| if (!std.mem.eql(u8, p[0], p[1])) return .dead;
    }
    // Whoever took it over may be using this refresh token now.
    if (l == null or !l.?.held()) return .{ .failed = "token refresh is busy in another process" };
    const n: net.Net = .{ .http = s.client, .cancel = cancel, .server = try url_mod.parse(a, s.url) orelse return .{ .failed = "the URL of the server is not valid" }, .trusted = s.trusted };
    const client: token.Client = .{ .id = was.client_id, .secret = was.client_secret, .basic = std.mem.eql(u8, was.auth_method, "basic") };
    switch (try token.request(&n, a, was.token_url, client, &.{ .{ "grant_type", "refresh_token" }, .{ "refresh_token", was.refresh_token }, .{ "resource", was.resource } })) {
        .ok => |t| {
            var next = was;
            next.access_token = t.access_token;
            if (t.refresh_token.len > 0) next.refresh_token = t.refresh_token;
            if (t.scope.len > 0) next.scope = t.scope;
            next.expires_at = t.expires_at;
            switch (try s.store.save(a, &s.id, &next, if (s.only_here) null else &was)) {
                .ok => s.only_here = false,
                .failed, .none => s.only_here = true,
                // Somebody signed in or out meanwhile; QC does not wait for that.
                .changed => {
                    try s.reload(a);
                    return if (s.now != null) .ok else .dead;
                },
            }
            try s.keep(&next);
            if (s.only_here) if (s.warn) |w| w.func(w.ptr, try std.fmt.allocPrint(a, "[mcp] The new token of \"{s}\" could not be saved; it is kept until the end of this session.", .{s.name}));
            return .ok;
        },
        .dead => {
            // Only this one, not what somebody else put there.
            if (!s.only_here) _ = try s.store.remove(a, &s.id, &was);
            s.only_here = false;
            s.now = null;
            return .dead;
        },
        .failed => |why| return .{ .failed = why },
        .canceled => return .{ .failed = "the request was cancelled" },
    }
}

// ---- for sign-ins -----------------------------------------------------------

/// What there is to work with. In `a`.
pub fn current(s: *TokenSource, a: Allocator) Allocator.Error!?Credential {
    s.mutex.lockUncancelable(s.store.io);
    defer s.mutex.unlock(s.store.io);
    return s.look(a);
}

fn look(s: *TokenSource, a: Allocator) Allocator.Error!?Credential {
    if (!s.only_here) try s.reload(a);
    return if (s.now) |*c| try c.clone(a) else null;
}

/// Keeps requests and other processes away while a credential is changed.
pub fn hold(s: *TokenSource, a: Allocator, cancel: *const Cancel) Allocator.Error!Held {
    // In the same order as a refresh, or each would wait for the other.
    s.mutex.lockUncancelable(s.store.io);
    errdefer s.mutex.unlock(s.store.io);
    return .{ .s = s, .file = try s.store.lock(a, &s.id, Store.lock_wait_ms, cancel) };
}

pub const Held = struct {
    s: *TokenSource,
    file: ?Store.Lock,

    pub fn release(h: Held) void {
        if (h.file) |l| l.release();
        h.s.mutex.unlock(h.s.store.io);
    }

    /// Like `TokenSource.current`.
    pub fn current(h: Held, a: Allocator) Allocator.Error!?Credential {
        return h.s.look(a);
    }

    pub fn remove(h: Held, a: Allocator) Allocator.Error!void {
        const s = h.s;
        _ = try s.store.remove(a, &s.id, null);
        s.now = null;
        s.fresh_until = 0;
        s.only_here = false;
        s.refused = "";
    }

    /// Puts a credential in place, also when it cannot be saved. False: the
    /// store has something else than `expected`, which stays.
    pub fn put(h: Held, a: Allocator, c: *const Credential, expected: ?*const Credential) Allocator.Error!bool {
        const s = h.s;
        const saved = try s.store.save(a, &s.id, c, if (s.only_here) null else expected);
        if (saved == .changed) return false;
        s.only_here = saved == .failed;
        try s.keep(c);
        s.refused = "";
        s.fresh_until = 0;
        if (s.only_here) if (s.warn) |w| w.func(w.ptr, try std.fmt.allocPrint(a, "[mcp] The credentials of \"{s}\" could not be saved; they are kept until the end of this session.", .{s.name}));
        return true;
    }
};

/// Texts that must not be repeated anywhere; they live as long as the source.
/// Does not wait for the network.
pub fn secrets(s: *TokenSource, a: Allocator, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    s.seen_mutex.lockUncancelable(s.store.io);
    defer s.seen_mutex.unlock(s.store.io);
    try out.appendSlice(a, s.seen.items);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "oauth tokens: refresh, refusal and what is left" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(a);
    var hc: fetch.HttpClient = undefined;
    hc.init(testing.allocator, io, &env);
    defer hc.deinit();
    const good = "HTTP/1.1 200 OK\r\ncontent-length: 41\r\n\r\n{\"access_token\":\"new-1\",\"expires_in\":900}";
    var web: fetch.TestServer = try .init(io, &.{
        good,
        "HTTP/1.1 503 Busy\r\ncontent-length: 0\r\n\r\n",
        "HTTP/1.1 400 Bad\r\ncontent-length: 25\r\n\r\n{\"error\":\"invalid_grant\"}",
    });
    defer web.deinit();
    try web.start();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{web.port()});
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const store: Store = .{ .io = io, .file = try std.fmt.allocPrint(a, "{s}/o.json", .{root}), .locks = try std.fmt.allocPrint(a, "{s}/o", .{root}) };
    const s = try create(testing.allocator, &store, &hc, &.{ .name = "x", .scope = .user, .source = "", .kind = .http, .url = url });
    defer s.destroy();
    const never: Cancel = .{};
    const x = s.auth();
    try testing.expect(x.get(x.ptr, a, null, &never) == .none);

    const now = s.wall();
    var c: Credential = .{ .server_name = "x", .issuer = url, .token_url = url, .client_id = "id", .resource = "R", .access_token = "old-0", .refresh_token = "r-0", .expires_at = now + 60_000 };
    try testing.expectEqual(.ok, try store.save(a, &s.id, &c, null));
    try testing.expectEqualStrings("new-1", x.get(x.ptr, a, null, &never).token);
    try testing.expect(std.mem.endsWith(u8, web.seen.items, "grant_type=refresh_token&refresh_token=r-0&resource=R&client_id=id"));
    const saved = (try store.load(a, &s.id)).ok;
    try testing.expect(std.mem.eql(u8, saved.refresh_token, "r-0") and saved.expires_at > now + 800_000);
    // Now from memory.
    try testing.expectEqualStrings("new-1", x.get(x.ptr, a, null, &never).token);
    try testing.expectEqual(1, web.n);
    // Somebody else was faster: no request.
    c = saved;
    c.access_token = "other";
    try testing.expectEqual(.ok, try store.save(a, &s.id, &c, null));
    try testing.expectEqualStrings("other", x.get(x.ptr, a, "new-1", &never).token);
    try testing.expectEqual(1, web.n);
    // The server is busy: this call fails, the credentials stay.
    try testing.expect(std.mem.endsWith(u8, x.get(x.ptr, a, "other", &never).failed, "HTTP 503"));
    try testing.expect(try store.load(a, &s.id) == .ok);
    try testing.expect(x.get(x.ptr, a, "other", &never) == .none);
    try testing.expect(try store.load(a, &s.id) == .none);
    // Without a refresh token it is used until its end.
    c = .{ .access_token = "plain", .expires_at = now + 60_000 };
    try testing.expectEqual(.ok, try store.save(a, &s.id, &c, null));
    try testing.expectEqualStrings("plain", x.get(x.ptr, a, null, &never).token);
    try testing.expect(x.get(x.ptr, a, "plain", &never) == .none);
    try testing.expect(x.get(x.ptr, a, null, &never) == .none); // not tried again
    // Put in place by a person: tried again.
    {
        const h = try s.hold(a, &never);
        defer h.release();
        try testing.expect(!try h.put(a, &.{ .access_token = "x" }, &.{})); // there is one
        try testing.expect(try h.put(a, &c, &c));
    }
    try testing.expectEqualStrings("plain", x.get(x.ptr, a, null, &never).token);
    var list: std.ArrayList([]const u8) = .empty;
    try s.secrets(a, &list);
    try testing.expectEqual(5, list.items.len); // old ones too
    {
        const h = try s.hold(a, &never);
        defer h.release();
        try h.remove(a);
    }
    try testing.expect(x.get(x.ptr, a, null, &never) == .none);
}

test "oauth tokens: a change and a refresh do not wait for each other" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(a);
    var hc: fetch.HttpClient = undefined;
    hc.init(testing.allocator, io, &env);
    defer hc.deinit();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const store: Store = .{ .io = io, .file = try std.fmt.allocPrint(a, "{s}/o.json", .{root}), .locks = try std.fmt.allocPrint(a, "{s}/o", .{root}) };
    // Nobody listens there: a refresh would fail.
    const s = try create(testing.allocator, &store, &hc, &.{ .name = "x", .scope = .user, .source = "", .kind = .http, .url = "http://127.0.0.1:1" });
    defer s.destroy();
    const never: Cancel = .{};
    const old: Credential = .{ .issuer = "i", .token_url = "http://127.0.0.1:1", .client_id = "c", .access_token = "old", .refresh_token = "r", .expires_at = 1 };
    try testing.expectEqual(.ok, try store.save(a, &s.id, &old, null));

    const Request = struct {
        s: *TokenSource,
        a: Allocator,
        cancel: *const Cancel,
        got: http.Bearer = .none,

        fn run(r: *@This()) void {
            r.got = get(r.s, r.a, null, r.cancel);
        }
    };
    var r: Request = .{ .s = s, .a = a, .cancel = &never };
    const begin = util.monoMs(io);
    const thread = blk: {
        const h = try s.hold(a, &never);
        defer h.release();
        const t = try std.Thread.spawn(.{}, Request.run, .{&r});
        errdefer t.join();
        try never.sleep(io, 200);
        try testing.expectEqualStrings("old", (try h.current(a)).?.access_token);
        try testing.expect(try h.put(a, &.{ .access_token = "new" }, null));
        break :blk t;
    };
    thread.join();
    try testing.expectEqualStrings("new", r.got.token);
    try testing.expect(util.monoMs(io) - begin < Store.lock_wait_ms / 2);
}
