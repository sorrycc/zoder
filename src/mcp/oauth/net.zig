//! The only way out for requests that sign in to an MCP server. Addresses in
//! metadata come from strangers, so each is checked before anything is sent
//! there: encrypted unless local, and no way into the network of the user
//! that the server itself is not part of. Blocking; run it in a job.

const std = @import("std");
const json = @import("../../base/json.zig");
const util = @import("../../base/util.zig");
const fetch = @import("../../model/fetch.zig");
const net_guard = @import("../../model/net_guard.zig");
const url_mod = @import("../url.zig");
const Cancel = @import("../../runtime/Cancel.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_body = 256 << 10;
const max_redirects = 3;
pub const request_ms = 30_000;

pub const Net = struct {
    http: *fetch.HttpClient,
    cancel: *const Cancel,
    /// The server that the sign-in is for.
    server: url_mod.Parts,
    /// Further hosts that the user wrote into the configuration.
    trusted: []const []const u8 = &.{},
    /// Monotonic. No request goes on after it.
    until_ms: i64 = std.math.maxInt(i64),
};

pub const Result = union(enum) {
    /// Any status but redirects.
    ok: fetch.Response,
    /// For people: no part of the answer, and of addresses only the origin.
    failed: []const u8,
    /// Configured proxy cannot be used; callers must stop rather than fall back.
    proxy_error: []const u8,
    canceled,
};

pub fn get(n: *const Net, a: Allocator, url: []const u8, timeout_ms: i64) Allocator.Error!Result {
    return send(n, a, .{ .method = .GET, .url = url, .headers = &.{.{ .name = "Accept", .value = "application/json" }} }, timeout_ms, max_redirects);
}

/// Codes and secrets go only where they were meant to: redirects fail.
pub fn post(n: *const Net, a: Allocator, url: []const u8, kind: []const u8, body: []const u8, authorization: ?[]const u8) Allocator.Error!Result {
    var headers: std.ArrayList(fetch.Header) = .empty;
    try headers.appendSlice(a, &.{ .{ .name = "Content-Type", .value = kind }, .{ .name = "Accept", .value = "application/json" } });
    if (authorization) |x| try headers.append(a, .{ .name = "Authorization", .value = x });
    return send(n, a, .{ .url = url, .headers = headers.items, .body = body }, request_ms, 0);
}

/// Asks the server itself what it wants.
pub fn probe(n: *const Net, a: Allocator, url: []const u8) Allocator.Error!Result {
    return send(n, a, .{ .method = .HEAD, .url = url }, 5_000, 0);
}

fn send(n: *const Net, a: Allocator, first: fetch.Request, timeout_ms: i64, redirects: usize) Allocator.Error!Result {
    var r = first;
    r.max_body = max_body;
    const deadline: std.atomic.Value(i64) = .init(@min(n.until_ms, util.monoMs(n.http.io) + timeout_ms));
    r.deadline_ms = &deadline;
    var hops: usize = 0;
    while (true) : (hops += 1) {
        const at = try url_mod.parse(a, r.url) orelse return .{ .failed = "an address is not valid" };
        const origin = try at.origin(a);
        const places = switch (try check(n, a, at)) {
            .refused => |why| return .{ .failed = try std.fmt.allocPrint(a, "{s} is not allowed: {s}", .{ origin, why }) },
            .proxy_error => |why| return .{ .proxy_error = why },
            .places => |list| list,
        };
        const o = for (places, 0..) |place, i| {
            r.address = place;
            const x = fetch.fetch(n.http, a, r, n.cancel);
            // The next address of the same host.
            if (x == .failed and net_guard.notConnected(x.failed.detail) and i + 1 < places.len) continue;
            break x;
        } else unreachable; // there is at least one
        switch (o) {
            .canceled => return .canceled,
            .timeout => return .{ .failed = try std.fmt.allocPrint(a, "{s} did not answer in time", .{origin}) },
            .failed => |f| return if (f.permanent) .{ .proxy_error = f.detail } else .{ .failed = try std.fmt.allocPrint(a, "cannot reach {s} ({s})", .{ origin, f.detail }) },
            .ok => |x| {
                if (x.head.status < 300 or x.head.status > 399) return .{ .ok = x };
                if (hops >= redirects) return .{ .failed = try std.fmt.allocPrint(a, "{s} redirects, which is not allowed here", .{origin}) };
                r.url = try url_mod.resolve(a, r.url, x.head.get("location") orelse "") orelse return .{ .failed = try std.fmt.allocPrint(a, "{s} redirects to an address that is not valid", .{origin}) };
            },
        }
    }
}

const Checked = union(enum) {
    refused: []const u8,
    proxy_error: []const u8,
    /// Where to connect. null: a proxy looks the name up.
    places: []const ?[]const u8,
};

fn check(n: *const Net, a: Allocator, at: url_mod.Parts) Allocator.Error!Checked {
    const local_server = isLocalName(n.server.hostName());
    if (!at.secure() and !(local_server and isLocalName(at.hostName()))) return .{ .refused = "it is not encrypted" };
    const trusted = std.mem.eql(u8, at.host, n.server.host) or for (n.trusted) |h| {
        if (std.ascii.eqlIgnoreCase(h, at.host)) break true;
    } else false;
    switch (try net_guard.proxyState(n.http, a, at.scheme, at.host, at.port)) {
        .invalid => |problem| return .{ .proxy_error = try problem.formatMessage(a) },
        .proxied => return .{ .places = try a.dupe(?[]const u8, &.{null}) },
        .direct => {},
    }
    const found = try net_guard.lookup(n.http.io, a, at.hostName(), at.port);
    if (found.len == 0) return .{ .refused = "its name is not known" };
    if (!trusted) for (found) |ip| {
        const kind = net_guard.classify(ip);
        if (kind == .public) continue;
        const near = for (try net_guard.lookup(n.http.io, a, n.server.hostName(), n.server.port)) |own| {
            if (net_guard.classify(own) == kind) break true;
        } else false;
        if (!near) return .{ .refused = "it is inside a private network" };
    };
    const out = try a.alloc(?[]const u8, found.len);
    for (out, found) |*o, ip| o.* = try net_guard.formatIp(a, ip);
    return .{ .places = out };
}

/// A name that always means this machine.
pub const isLocalName = net_guard.isLocalName;

/// `application/x-www-form-urlencoded`. Empty values are left out.
pub fn form(a: Allocator, pairs: []const [2][]const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (pairs) |p| {
        if (p[1].len == 0) continue;
        if (out.items.len > 0) try out.append(a, '&');
        try escape(a, &out, p[0]);
        try out.append(a, '=');
        try escape(a, &out, p[1]);
    }
    return out.items;
}

pub fn escape(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    for (s) |ch| if (std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "-._~", ch) != null) try out.append(a, ch) else try out.print(a, "%{X:0>2}", .{ch});
}

/// The first value of `name` in a query or form, or null.
pub fn queryValue(a: Allocator, query: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    var it = std.mem.splitScalar(u8, std.mem.trimStart(u8, query, "?"), '&');
    while (it.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse pair.len;
        if (!std.mem.eql(u8, try unescape(a, pair[0..eq]), name)) continue;
        return try unescape(a, if (eq < pair.len) pair[eq + 1 ..] else "");
    }
    return null;
}

fn unescape(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len + 0) if (std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16)) |byte| {
            try out.append(a, byte);
            i += 2;
            continue;
        } else |_| {};
        try out.append(a, if (s[i] == '+') ' ' else s[i]);
    }
    return out.items;
}

/// The object in the body, or null.
pub fn object(a: Allocator, body: []const u8) ?json.Value {
    const v = json.parseOrNull(a, body) orelse return null;
    return if (v == .object) v else null;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "oauth net: addresses" {
    const Case = struct { []const u8, net_guard.Kind };
    for ([_]Case{
        .{ "127.0.0.2", .loopback },          .{ "10.1.2.3", .private },              .{ "172.32.0.1", .public },       .{ "172.31.0.1", .private },
        .{ "192.168.1.1", .private },         .{ "169.254.169.254", .link_local },    .{ "100.100.100.200", .private }, .{ "0.0.0.0", .other },
        .{ "8.8.8.8", .public },              .{ "255.255.255.255", .other },         .{ "::1", .loopback },            .{ "::", .other },
        .{ "::ffff:127.0.0.1", .loopback },   .{ "::ffff:10.0.0.1", .private },       .{ "fe80::1", .link_local },      .{ "fd00:ec2::254", .private },
        .{ "2001:4860:4860::8888", .public }, .{ "64:ff9b::a9fe:a9fe", .link_local }, .{ "2002:7f00:1::", .loopback },  .{ "ff02::1", .other },
    }) |x| try testing.expectEqual(x[1], net_guard.classify(try .parse(x[0], 0)));
    for ([_][]const u8{ "localhost", "a.localhost", "127.1.1.1", "::1" }) |h| try testing.expect(isLocalName(h));
    for ([_][]const u8{ "localhost.example.com", "10.0.0.1", "example.com" }) |h| try testing.expect(!isLocalName(h));
}

test "oauth net: when the next address is tried" {
    for ([_][]const u8{ "ConnectionRefused", "NetworkUnreachable", "HostUnreachable", "AddressUnavailable", "AddressFamilyUnsupported" }) |s| try testing.expect(net_guard.notConnected(s));
    // A code may have arrived: it is not sent twice.
    for ([_][]const u8{ "ConnectionResetByPeer", "HttpConnectionClosing", "ReadFailed", "WriteFailed", "TlsInitializationFailed", "" }) |s| try testing.expect(!net_guard.notConnected(s));
}

test "oauth net: forms" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try form(a, &.{ .{ "a b", "c&d=é" }, .{ "none", "" }, .{ "x", "~" } });
    try testing.expectEqualStrings("a%20b=c%26d%3D%C3%A9&x=~", f);
    try testing.expectEqualStrings("c&d=é", (try queryValue(a, f, "a b")).?);
    try testing.expectEqualStrings("1 2%zz%4", (try queryValue(a, "?q=1+2%zz%4&q=3", "q")).?);
    try testing.expect(try queryValue(a, f, "none") == null);
    for ([_][]const u8{ "[]", "x", "" }) |s| try testing.expect(object(a, s) == null);
}

test "oauth net: only allowed places are asked" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    var hc: fetch.HttpClient = undefined;
    hc.init(testing.allocator, io, &env);
    defer hc.deinit();
    var s: fetch.TestServer = try .init(io, &.{ "HTTP/1.1 302 Found\r\nlocation: http://169.254.169.254/x\r\ncontent-length: 0\r\n\r\n", "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}" });
    defer s.deinit();
    try s.start();
    const never: Cancel = .{};
    const url = try std.fmt.allocPrint(a, "http://localhost:{d}/m", .{s.port()});
    var n: Net = .{ .http = &hc, .cancel = &never, .server = (try url_mod.parse(a, url)).? };
    try testing.expect(std.mem.find(u8, (try get(&n, a, url, 5000)).failed, "http://169.254.169.254 is not allowed: it is not encrypted") != null);
    try testing.expectEqualStrings("{}", (try get(&n, a, url, 5000)).ok.body);
    try testing.expect(std.mem.find(u8, (try get(&n, a, "https://10.0.0.1/", 5000)).failed, "private network") != null);
    // The server is somewhere else, so this machine is off limits.
    n.server = (try url_mod.parse(a, "https://203.0.113.5/mcp")).?;
    try testing.expect(std.mem.find(u8, (try get(&n, a, url, 5000)).failed, "not encrypted") != null);
    try testing.expect(std.mem.find(u8, (try get(&n, a, "https://127.0.0.1:1/", 5000)).failed, "private network") != null);
    n.trusted = &.{"127.0.0.1"};
    try testing.expect(std.mem.find(u8, (try get(&n, a, "https://127.0.0.1:1/", 5000)).failed, "cannot reach https://127.0.0.1:1 ") != null);
    try testing.expectEqualStrings("a:b:0:0:0:0:0:1", try net_guard.formatIp(a, try .parse("a:b::1", 0)));
}

test "oauth net: unusable proxy blocks request and NO_PROXY allows bypass" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s: fetch.TestServer = try .init(io, &.{"HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}"});
    defer s.deinit();
    try s.start();
    const url = try std.fmt.allocPrint(a, "http://localhost:{d}/meta", .{s.port()});
    const never: Cancel = .{};

    var env: std.process.Environ.Map = .init(a);
    try env.put("HTTP_PROXY", "socks5://alice:s3cr3t@127.0.0.1:1080");
    var hc: fetch.HttpClient = undefined;
    hc.init(testing.allocator, io, &env);
    defer hc.deinit();

    const n: Net = .{ .http = &hc, .cancel = &never, .server = (try url_mod.parse(a, url)).? };
    for ([_]Result{
        try get(&n, a, url, 5000),
        try post(&n, a, url, "application/x-www-form-urlencoded", "grant_type=refresh_token", null),
        try probe(&n, a, url),
    }) |res| {
        try testing.expect(res == .proxy_error);
        try testing.expect(std.mem.find(u8, res.proxy_error, "HTTP_PROXY") != null);
        try testing.expect(std.mem.find(u8, res.proxy_error, "http://") != null);
        try testing.expect(std.mem.find(u8, res.proxy_error, "https://") != null);
        try testing.expect(std.mem.find(u8, res.proxy_error, "alice") == null);
        try testing.expect(std.mem.find(u8, res.proxy_error, "s3cr3t") == null);
    }
    try testing.expectEqual(@as(usize, 0), s.n);

    try env.put("NO_PROXY", "localhost");
    var bypassed: fetch.HttpClient = undefined;
    bypassed.init(testing.allocator, io, &env);
    defer bypassed.deinit();
    const n2: Net = .{ .http = &bypassed, .cancel = &never, .server = (try url_mod.parse(a, url)).? };
    try testing.expectEqualStrings("{}", (try get(&n2, a, url, 5000)).ok.body);
    try testing.expectEqual(@as(usize, 1), s.n);
}
