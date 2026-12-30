//! Plain HTTP requests, for hooks, MCP servers and signing in to them. Never
//! follows a redirect: the caller decides. Blocking; run it in a job.

const std = @import("std");
const util = @import("../base/util.zig");
const Cancel = @import("../runtime/Cancel.zig");
const transport = @import("transport.zig");
const http = std.http;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Header = http.Header;
pub const HttpClient = transport.HttpClient;

pub const Request = struct {
    method: http.Method = .POST,
    url: []const u8,
    headers: []const Header = &.{},
    body: ?[]const u8 = null,
    /// Monotonic time when it must be done; may move while it runs. null has
    /// no limit.
    deadline_ms: ?*const std.atomic.Value(i64) = null,
    /// A longer body fails, unless `on_chunk` takes it.
    max_body: usize = 1 << 20,
    /// Connect here instead of where the name of the host points; the
    /// certificate must still be the one of the host.
    address: ?[]const u8 = null,
    /// Return immediately after reading the head for non-2xx responses.
    skip_non_2xx_body: bool = false,
    sink: ?Sink = null,
};

/// Takes the body of a response piece by piece. Runs in the job.
pub const Sink = struct {
    ctx: *anyopaque,
    /// False: collect the body as usual.
    head: *const fn (*anyopaque, *const Head) bool,
    /// False stops reading.
    chunk: *const fn (*anyopaque, []const u8) bool,
};

pub const Head = struct {
    status: u16,
    reason: []const u8 = "",
    headers: []const Header,

    pub fn get(h: *const Head, name: []const u8) ?[]const u8 {
        for (h.headers) |x| if (std.ascii.eqlIgnoreCase(x.name, name)) return x.value;
        return null;
    }

    pub fn ok(h: *const Head) bool {
        return h.status >= 200 and h.status < 300;
    }
};

pub const Response = struct { head: Head, body: []const u8 };

pub const Outcome = union(enum) {
    /// Any status.
    ok: Response,
    canceled,
    timeout,
    /// The name of an error or a safe configuration diagnostic; nothing secret.
    /// `refused`: nobody listens there. `permanent`: repeating will not help.
    failed: struct { detail: []const u8, refused: bool = false, permanent: bool = false },
};

/// Allocations go to `arena`, which must be thread-safe.
pub fn fetch(hc: *HttpClient, arena: Allocator, r: Request, cancel: *const Cancel) Outcome {
    if (cancel.requested()) return .canceled;
    const U = union(enum) { http: Outcome, watch: Io.Cancelable!Watched };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(hc.io, &buf);
    sel.concurrent(.http, worker, .{ hc, arena, r, cancel }) catch return worker(hc, arena, r, cancel);
    sel.concurrent(.watch, watch, .{ hc.io, r.deadline_ms, cancel }) catch {};
    const first = sel.await() catch {
        sel.cancelDiscard();
        return .canceled;
    };
    sel.cancelDiscard(); // interrupts the request and waits for both tasks
    return switch (first) {
        .http => |o| o,
        .watch => |w| switch (w catch return .canceled) {
            .canceled => .canceled,
            .timeout => .timeout,
        },
    };
}

const Watched = enum { canceled, timeout };

fn watch(io: Io, deadline: ?*const std.atomic.Value(i64), cancel: *const Cancel) Io.Cancelable!Watched {
    while (true) {
        if (cancel.requested()) return .canceled;
        var step: i64 = 50;
        if (deadline) |d| {
            const left = d.load(.acquire) - util.monoMs(io);
            if (left <= 0) return .timeout;
            step = @min(step, left);
        }
        try Io.sleep(io, .fromMilliseconds(step), .awake);
    }
}

fn worker(hc: *HttpClient, arena: Allocator, r: Request, cancel: *const Cancel) Outcome {
    return exchange(hc, arena, r) catch |e| {
        if (e == error.Canceled or cancel.requested()) return .canceled;
        return .{ .failed = .{
            .detail = @errorName(e),
            .refused = e == error.ConnectionRefused,
            .permanent = e == error.Socks5AuthFailed or e == error.Socks5NoAcceptableAuth,
        } };
    };
}

fn exchange(hc: *HttpClient, arena: Allocator, r: Request) !Outcome {
    const uri = try std.Uri.parse(r.url);
    if (hc.proxyProblemFor(uri)) |problem| {
        return .{ .failed = .{ .detail = try problem.formatMessage(arena), .permanent = true } };
    }
    var extra: std.ArrayList(Header) = .empty;
    var standard: http.Client.Request.Headers = .{ .user_agent = .{ .override = transport.user_agent } };
    for (r.headers) |h| {
        // The client writes these itself and would write them twice.
        inline for (.{ .{ "content-type", "content_type" }, .{ "authorization", "authorization" }, .{ "user-agent", "user_agent" }, .{ "accept-encoding", "accept_encoding" }, .{ "host", "host" } }) |x| {
            if (std.ascii.eqlIgnoreCase(h.name, x[0])) {
                @field(standard, x[1]) = .{ .override = h.value };
                break;
            }
        } else try extra.append(arena, h);
    }
    const tunnel = if (r.address == null) try transport.openTunnel(hc, uri) else null;
    defer if (tunnel) |t| t.close();
    var req = try transport.openRequest(hc, r.method, uri, .{
        .connection = if (tunnel) |t| &t.connection else if (r.address) |ip| try pinned(hc, uri, ip) else null,
        .redirect_behavior = .unhandled,
        // A connection kept by an MCP server that went away fails later.
        .keep_alive = false,
        .headers = standard,
        .extra_headers = extra.items,
    });
    defer {
        if (req.connection) |conn| conn.closing = true;
        if (tunnel != null) req.connection = null; // not from the pool
        req.deinit();
    }
    if (r.body) |text| {
        req.transfer_encoding = .{ .content_length = text.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(text);
        try body.end();
        try req.connection.?.flush();
    } else try req.sendBodiless();

    var response = try req.receiveHead(&.{});
    var headers: std.ArrayList(Header) = .empty;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| try headers.append(arena, .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) });
    const head: Head = .{
        .status = @backingInt(response.head.status),
        .reason = try arena.dupe(u8, response.head.reason),
        .headers = headers.items,
    };
    if (r.method == .HEAD or (r.skip_non_2xx_body and !head.ok())) return .{ .ok = .{ .head = head, .body = "" } };
    const sink = if (r.sink) |s| (if (s.head(s.ctx, &head)) s else null) else null;
    if (sink == null) if (response.head.content_length) |cl| if (cl > r.max_body) return error.ResponseTooLarge;

    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try hc.gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
        .deflate, .gzip => try hc.gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buf.len > 0) hc.gpa.free(decompress_buf);
    var transfer_buf: [16 * 1024]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
    var body: std.ArrayList(u8) = .empty;
    while (true) {
        if (reader.bufferedLen() == 0) reader.fillMore() catch |e| switch (e) {
            error.EndOfStream => break,
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        };
        const chunk = reader.buffered();
        if (sink) |s| {
            if (!s.chunk(s.ctx, chunk)) break;
        } else {
            if (body.items.len + chunk.len > r.max_body) return error.ResponseTooLarge;
            try body.appendSlice(arena, chunk);
        }
        reader.tossBuffered();
    }
    return .{ .ok = .{ .head = head, .body = body.items } };
}

/// A connection to `address`, checked against the host of `uri`.
fn pinned(hc: *HttpClient, uri: std.Uri, address: []const u8) !*http.Client.Connection {
    const protocol = http.Client.Protocol.fromUri(uri) orelse return error.UnsupportedUriScheme;
    if (protocol == .tls) try transport.ensureCaBundle(&hc.client);
    var host_buf: [Io.net.HostName.max_len]u8 = undefined;
    const host = try Io.net.HostName.fromUri(uri, &host_buf);
    const port = uri.port orelse @as(u16, if (protocol == .tls) 443 else 80);
    return hc.client.connectTcpOptions(.{ .host = .{ .bytes = address }, .port = port, .protocol = protocol, .proxied_host = host, .proxied_port = port });
}

/// Without line breaks and NUL, so that a value cannot add a header.
pub fn cleanHeader(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, s, "\r\n\x00") == null) return s;
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| if (ch != '\r' and ch != '\n' and ch != 0) try out.append(a, ch);
    return out.items;
}

/// Answers one connection after another with fixed text and records what came.
pub const TestServer = struct {
    io: Io,
    server: Io.net.Server,
    replies: []const []const u8,
    /// After the head of the reply.
    hang: bool = false,
    group: Io.Group = .init,
    seen: std.ArrayList(u8) = .empty,
    n: usize = 0,

    pub fn init(io: Io, replies: []const []const u8) !TestServer {
        const address: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
        return .{ .io = io, .server = try address.listen(io, .{}), .replies = replies };
    }
    pub fn start(s: *TestServer) !void {
        try s.group.concurrent(s.io, serve, .{s});
    }
    pub fn deinit(s: *TestServer) void {
        s.group.cancel(s.io);
        s.server.deinit(s.io);
        s.seen.deinit(std.testing.allocator);
    }
    pub fn port(s: *const TestServer) u16 {
        return s.server.socket.address.getPort();
    }
    fn serve(s: *TestServer) Io.Cancelable!void {
        while (true) {
            const stream = s.server.accept(s.io) catch |e| return if (e == error.Canceled) error.Canceled;
            defer stream.close(s.io);
            s.one(stream) catch |e| if (e == error.Canceled) return error.Canceled;
        }
    }
    fn one(s: *TestServer, stream: Io.net.Stream) !void {
        var in: [8192]u8 = undefined;
        var reader = stream.reader(s.io, &in);
        var length: usize = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            try s.seen.appendSlice(std.testing.allocator, line);
            if (std.ascii.startsWithIgnoreCase(line, "content-length:")) length = try std.fmt.parseInt(usize, util.trimSpace(line[15..]), 10);
            if (line.len <= 2) break;
        }
        try s.seen.appendSlice(std.testing.allocator, try reader.interface.take(length));
        var writer = stream.writer(s.io, &.{});
        try writer.interface.writeAll(s.replies[@min(s.n, s.replies.len - 1)]);
        s.n += 1;
        if (s.hang) try Io.sleep(s.io, .fromMilliseconds(60_000), .awake);
    }
};

test "fetch: status, headers, limits and a pinned address" {
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    var hc: HttpClient = undefined;
    hc.init(testing.allocator, io, &env);
    defer hc.deinit();
    var s: TestServer = try .init(io, &.{
        "HTTP/1.1 302 Found\r\nlocation: /x\r\ncontent-length: 2\r\n\r\nno",
        "HTTP/1.1 200 OK\r\ncontent-length: 5\r\nx-a: b\r\n\r\nhello",
    });
    defer s.deinit();
    try s.start();
    const never: Cancel = .{};
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/p", .{s.port()});
    const moved = fetch(&hc, a, .{ .url = url, .body = "BODY", .headers = &.{ .{ .name = "Authorization", .value = "T" }, .{ .name = "x-q", .value = "1" } } }, &never).ok;
    try testing.expectEqual(302, moved.head.status);
    try testing.expectEqualStrings("/x", moved.head.get("Location").?);
    try testing.expect(std.mem.find(u8, s.seen.items, "authorization: T\r\n") != null and std.mem.endsWith(u8, s.seen.items, "BODY"));
    // The name is never looked up.
    const pin = fetch(&hc, a, .{ .method = .GET, .url = try std.fmt.allocPrint(a, "http://no-such-host.invalid:{d}/", .{s.port()}), .address = "127.0.0.1" }, &never);
    try testing.expectEqualStrings("hello", pin.ok.body);
    try testing.expect(std.mem.find(u8, s.seen.items, "host: no-such-host.invalid") != null);
    try testing.expect(fetch(&hc, a, .{ .method = .GET, .url = url, .max_body = 3 }, &never) == .failed);

    s.hang = true;
    s.replies = &.{"HTTP/1.1 200 OK\r\n\r\npart"};
    const soon: std.atomic.Value(i64) = .init(util.monoMs(io) + 100);
    try testing.expect(fetch(&hc, a, .{ .method = .GET, .url = url, .deadline_ms = &soon }, &never) == .timeout);
    try testing.expectEqualStrings("ab", try cleanHeader(a, "a\r\n\x00b"));
}

test "fetch: unusable proxy fails closed even with pinned address, NO_PROXY bypasses" {
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s: TestServer = try .init(io, &.{"HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok"});
    defer s.deinit();
    try s.start();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/p", .{s.port()});
    const never: Cancel = .{};

    var env: std.process.Environ.Map = .init(a);
    try env.put("HTTP_PROXY", "socks4://alice:s3cr3t@127.0.0.1:1080");
    var hc: HttpClient = undefined;
    hc.init(testing.allocator, io, &env);
    defer hc.deinit();

    // Direct request and pinned-IP request both stop before connecting.
    for ([_]?[]const u8{ null, "127.0.0.1" }) |addr| {
        const out = fetch(&hc, a, .{ .method = .GET, .url = url, .address = addr }, &never);
        try testing.expect(out == .failed);
        try testing.expect(out.failed.permanent);
        try testing.expect(std.mem.find(u8, out.failed.detail, "HTTP_PROXY") != null);
        try testing.expect(std.mem.find(u8, out.failed.detail, "http://") != null);
        try testing.expect(std.mem.find(u8, out.failed.detail, "https://") != null);
        try testing.expect(std.mem.find(u8, out.failed.detail, "alice") == null);
        try testing.expect(std.mem.find(u8, out.failed.detail, "s3cr3t") == null);
    }
    try testing.expectEqual(@as(usize, 0), s.n);

    // NO_PROXY allows direct connection.
    try env.put("NO_PROXY", "127.0.0.1");
    var bypassed: HttpClient = undefined;
    bypassed.init(testing.allocator, io, &env);
    defer bypassed.deinit();
    const ok = fetch(&bypassed, a, .{ .method = .GET, .url = url }, &never);
    try testing.expectEqualStrings("ok", ok.ok.body);
    try testing.expectEqual(@as(usize, 1), s.n);
}

test "fetch: SOCKS5 proxy forwards requests with auth and remote DNS" {
    const testing = std.testing;
    const socks5 = @import("socks5.zig");
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var target: TestServer = try .init(io, &.{"HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nvia5h"});
    defer target.deinit();
    try target.start();

    var srv: socks5.TestSocksServer = try .init(io);
    defer srv.server.deinit(io);
    srv.username = "bob";
    srv.password = "pw";
    srv.forward_loopback_port = target.port();
    var g: Io.Group = .init;
    try g.concurrent(io, socks5.TestSocksServer.serve, .{&srv});
    defer g.cancel(io);

    var env: std.process.Environ.Map = .init(a);
    try env.put("HTTP_PROXY", try std.fmt.allocPrint(a, "socks5h://bob:pw@127.0.0.1:{d}", .{srv.port()}));
    var hc: HttpClient = undefined;
    hc.init(testing.allocator, io, &env);
    defer hc.deinit();

    const never: Cancel = .{};
    const url = try std.fmt.allocPrint(a, "http://remote-fetch.invalid:{d}/page", .{target.port()});
    const res = fetch(&hc, a, .{ .method = .GET, .url = url }, &never);
    try testing.expectEqualStrings("via5h", res.ok.body);
    try testing.expect(srv.saw_auth.load(.acquire));
    try testing.expectEqualStrings("remote-fetch.invalid", srv.lastHost());
    try testing.expectEqual(@as(usize, 1), target.n);
}
