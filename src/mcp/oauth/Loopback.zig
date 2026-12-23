//! Waits on this machine for the browser that comes back from a sign-in.
//! Listens on loopback addresses only. A request that does not belong to the
//! sign-in is turned away and does not end it. Blocking; for a thread of its
//! own.

const Loopback = @This();

const std = @import("std");
const util = @import("../../base/util.zig");
const Cancel = @import("../../runtime/Cancel.zig");
const token = @import("token.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sys = std.c;
const Fd = sys.fd_t;

const max_head = 16 << 10;
const read_ms = 5_000;
const poll_ms = 100;
pub const default_path = "/oauth/callback";

/// IPv4 and IPv6; -1 when there is none.
fds: [2]Fd,
port: u16,

/// `port` 0: any free one.
pub fn open(port: u16) error{Unavailable}!Loopback {
    var four: sys.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f00_0001) };
    const a = listen(sys.AF.INET, @ptrCast(&four), @sizeOf(sys.sockaddr.in)) orelse return error.Unavailable;
    errdefer _ = sys.close(a);
    var len: sys.socklen_t = @sizeOf(sys.sockaddr.in);
    if (sys.getsockname(a, @ptrCast(&four), &len) != 0) return error.Unavailable;
    const got = std.mem.bigToNative(u16, four.port);
    // `localhost` can mean either; many machines only have the first.
    var six: sys.sockaddr.in6 = .{ .port = std.mem.nativeToBig(u16, got), .addr = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, .flowinfo = 0, .scope_id = 0 };
    const b = listen(sys.AF.INET6, @ptrCast(&six), @sizeOf(sys.sockaddr.in6)) orelse -1;
    return .{ .fds = .{ a, b }, .port = got };
}

fn listen(family: c_uint, address: *const sys.sockaddr, len: sys.socklen_t) ?Fd {
    const fd = sys.socket(family, sys.SOCK.STREAM, 0);
    if (fd < 0) return null;
    _ = sys.fcntl(fd, sys.F.SETFD, @as(c_int, sys.FD_CLOEXEC));
    const yes: c_int = 1;
    // So that a port can be used again right after an earlier sign-in.
    _ = sys.setsockopt(fd, sys.SOL.SOCKET, sys.SO.REUSEADDR, &yes, @sizeOf(c_int));
    if (sys.bind(fd, address, len) != 0 or sys.listen(fd, 8) != 0) {
        _ = sys.close(fd);
        return null;
    }
    return fd;
}

pub fn close(l: *const Loopback) void {
    for (l.fds) |fd| if (fd >= 0) {
        _ = sys.close(fd);
    };
}

/// The first request to `path` with this state, or null once canceled. One
/// that a server refused counts as well.
pub fn wait(l: *const Loopback, a: Allocator, io: Io, path: []const u8, state: []const u8, cancel: *const Cancel) Allocator.Error!?token.Callback {
    while (!cancel.requested()) {
        // poll ignores negative descriptors.
        var fds = [_]sys.pollfd{ .{ .fd = l.fds[0], .events = sys.POLL.IN, .revents = 0 }, .{ .fd = l.fds[1], .events = sys.POLL.IN, .revents = 0 } };
        if (sys.poll(&fds, fds.len, poll_ms) <= 0) continue;
        for (fds) |f| if (f.revents != 0) {
            const fd = sys.accept(f.fd, null, null);
            if (fd < 0) continue;
            defer _ = sys.close(fd);
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const x = try serve(arena.allocator(), io, fd, path, state, cancel) orelse continue;
            return .{ .code = try a.dupe(u8, x.code), .state = try a.dupe(u8, x.state), .issuer = try a.dupe(u8, x.issuer), .problem = try a.dupe(u8, x.problem) };
        };
    }
    return null;
}

fn serve(a: Allocator, io: Io, fd: Fd, path: []const u8, state: []const u8, cancel: *const Cancel) Allocator.Error!?token.Callback {
    const target = try readTarget(a, io, fd, cancel) orelse {
        answer(fd, "400 Bad Request", "This request is not understood.");
        return null;
    };
    const mark = std.mem.findScalar(u8, target, '?') orelse target.len;
    if (!std.mem.eql(u8, target[0..mark], path)) {
        answer(fd, "404 Not Found", "There is nothing here.");
        return null;
    }
    const x = try token.Callback.parse(a, target[@min(mark + 1, target.len)..]);
    if (!token.same(x.state, state)) {
        // Any program and any page could send this.
        answer(fd, "400 Bad Request", "This request does not belong to the current sign-in.");
        return null;
    }
    if (x.problem.len > 0 or x.code.len == 0) answer(fd, "200 OK", "The authorization did not succeed. You can close this window.") else answer(fd, "200 OK", "The authorization was received. You can close this window and go back to the terminal.");
    return x;
}

/// The target of a GET request; null for anything else.
fn readTarget(a: Allocator, io: Io, fd: Fd, cancel: *const Cancel) Allocator.Error!?[]const u8 {
    const buf = try a.alloc(u8, max_head);
    var n: usize = 0;
    const until = util.monoMs(io) + read_ms;
    while (std.mem.find(u8, buf[0..n], "\r\n\r\n") == null) {
        if (n == buf.len or util.monoMs(io) >= until or cancel.requested()) return null;
        var fds = [_]sys.pollfd{.{ .fd = fd, .events = sys.POLL.IN, .revents = 0 }};
        if (sys.poll(&fds, 1, poll_ms) <= 0) continue;
        const got = sys.read(fd, buf[n..].ptr, buf.len - n);
        if (got <= 0) return null;
        n += @intCast(got);
    }
    return requestTarget(buf[0..n]);
}

fn requestTarget(head: []const u8) ?[]const u8 {
    const line = head[0 .. std.mem.find(u8, head, "\r\n") orelse return null];
    var it = std.mem.splitScalar(u8, line, ' ');
    if (!std.mem.eql(u8, it.next() orelse "", "GET")) return null;
    const target = it.next() orelse return null;
    if (!std.mem.startsWith(u8, it.next() orelse "", "HTTP/1.") or it.next() != null) return null;
    return if (target.len > 0 and target[0] == '/') target else null;
}

/// Nothing of the request is repeated.
fn answer(fd: Fd, status: []const u8, text: []const u8) void {
    var body: [512]u8 = undefined;
    const page = std.fmt.bufPrint(&body, "<!doctype html><meta charset=\"utf-8\"><title>qodercli-zig</title><p>{s}</p>\n", .{text}) catch return;
    var all: [1024]u8 = undefined;
    const out = std.fmt.bufPrint(&all, "HTTP/1.1 {s}\r\ncontent-type: text/html; charset=utf-8\r\ncontent-length: {d}\r\ncache-control: no-store\r\nreferrer-policy: no-referrer\r\nconnection: close\r\n\r\n{s}", .{ status, page.len, page }) catch return;
    _ = sys.write(fd, out.ptr, out.len); // fits into the buffer of any socket
    _ = sys.shutdown(fd, sys.SHUT.WR);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn testSend(port: u16, text: []const u8) !Fd {
    const fd = sys.socket(sys.AF.INET, sys.SOCK.STREAM, 0);
    const address: sys.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f00_0001) };
    try testing.expectEqual(0, sys.connect(fd, @ptrCast(&address), @sizeOf(sys.sockaddr.in)));
    try testing.expectEqual(@as(isize, @intCast(text.len)), sys.write(fd, text.ptr, text.len));
    return fd;
}

test "oauth loopback" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try open(0);
    defer l.close();
    try testing.expect(open(l.port) == error.Unavailable);
    const never: Cancel = .{};
    var fds: [5]Fd = undefined;
    for (&fds, [_][]const u8{
        "GET /favicon.ico HTTP/1.1\r\n\r\n",                           "POST /cb?state=S&code=x HTTP/1.1\r\n\r\n", "GET /cb?code=bad&state=T HTTP/1.1\r\n\r\n", "GET /cb HTTP/1.1\r\n\r\n",
        "GET /cb?code=C%2B&state=S&iss=I HTTP/1.1\r\nhost: x\r\n\r\n",
    }) |*fd, text| fd.* = try testSend(l.port, text);
    const x = (try l.wait(a, testing.io, "/cb", "S", &never)).?;
    try testing.expectEqualStrings("C+", x.code);
    try testing.expectEqualStrings("I", x.issuer);
    for (fds, [_][]const u8{ "404", "400", "400", "400", "200" }) |fd, status| {
        var buf: [1024]u8 = undefined;
        const n = sys.read(fd, &buf, buf.len);
        try testing.expect(n > 0 and std.mem.startsWith(u8, buf[9..@intCast(n)], status));
        try testing.expect(std.mem.find(u8, buf[0..@intCast(n)], "C%2B") == null);
        _ = sys.close(fd);
    }
    var stop: Cancel = .{};
    stop.set();
    try testing.expect(try l.wait(a, testing.io, "/cb", "S", &stop) == null);
    for ([_][]const u8{ "", "GET", "GET /\r\n", "GET x HTTP/1.1\r\n", "GET / HTTP/2\r\n", "GET / a HTTP/1.1\r\n" }) |s| try testing.expect(requestTarget(s) == null);
}

test "fuzz oauth loopback" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const text = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const target = requestTarget(text) orelse return;
            _ = try token.Callback.parse(arena.allocator(), target);
        }
    }.run, .{ .corpus = &.{"GET /oauth/callback?code=a&state=%62&iss=x HTTP/1.1\r\nhost: x\r\n\r\n"} });
}
