//! RFC 1928 SOCKS5 client handshake with RFC 1929 username/password
//! authentication and remote DNS resolution (`ATYP = 0x03`).

const std = @import("std");
const Io = std.Io;

pub const default_port: u16 = 1080;

pub const Proxy = struct {
    /// Proxy host (hostname or bare IPv4/IPv6 literal, without brackets).
    host: []const u8,
    port: u16 = default_port,
    /// Optional RFC 1929 credentials. When present, both are non-empty and at
    /// most 255 bytes (percent-decoded).
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
};

const ver_socks5: u8 = 0x05;
const ver_userpass: u8 = 0x01;
const auth_none: u8 = 0x00;
const auth_userpass: u8 = 0x02;
const auth_no_acceptable: u8 = 0xff;
const cmd_connect: u8 = 0x01;
const atyp_ipv4: u8 = 0x01;
const atyp_domain: u8 = 0x03;
const atyp_ipv6: u8 = 0x04;

pub const HandshakeError = error{
    Socks5ProtocolError,
    Socks5NoAcceptableAuth,
    Socks5AuthFailed,
    Socks5GeneralFailure,
    Socks5NotAllowed,
    Socks5NetworkUnreachable,
    Socks5HostUnreachable,
    Socks5ConnectionRefused,
    Socks5TtlExpired,
    Socks5CommandNotSupported,
    Socks5AddressTypeNotSupported,
    Socks5DomainTooLong,
    ReadFailed,
    WriteFailed,
    EndOfStream,
    Canceled,
};

/// Opens a TCP connection to `proxy` and completes the SOCKS5 CONNECT
/// handshake to `target_host:target_port`. Domain targets are sent via
/// `ATYP = 0x03` so DNS resolves on the proxy side.
pub fn connect(io: Io, proxy: *const Proxy, target_host: []const u8, target_port: u16) !Io.net.Stream {
    var stream = try dialProxy(io, proxy.host, proxy.port);
    errdefer stream.close(io);
    try handshake(io, stream, proxy, target_host, target_port);
    return stream;
}

fn dialProxy(io: Io, host_in: []const u8, port: u16) !Io.net.Stream {
    const bare = stripBrackets(host_in);
    if (Io.net.IpAddress.parse(bare, port)) |ip| {
        return ip.connect(io, .{ .mode = .stream });
    } else |_| {}
    const host_name = try Io.net.HostName.init(bare);
    return host_name.connect(io, port, .{ .mode = .stream });
}

/// Runs the RFC 1928 / RFC 1929 handshake over an already-connected `stream`.
/// Uses an unbuffered reader so no bytes sent by the target immediately after
/// CONNECT are consumed or lost.
pub fn handshake(io: Io, stream: Io.net.Stream, proxy: *const Proxy, target_host: []const u8, target_port: u16) HandshakeError!void {
    var reader = stream.reader(io, &.{});
    var write_buf: [513]u8 = undefined;
    var writer = stream.writer(io, &write_buf);

    const has_auth = if (proxy.username != null or proxy.password != null) blk: {
        const u = proxy.username orelse return error.Socks5AuthFailed;
        const p = proxy.password orelse return error.Socks5AuthFailed;
        if (u.len == 0 or u.len > 255 or p.len == 0 or p.len > 255) return error.Socks5AuthFailed;
        break :blk true;
    } else false;
    if (has_auth) {
        try writeAll(&writer, &.{ ver_socks5, 2, auth_none, auth_userpass });
    } else {
        try writeAll(&writer, &.{ ver_socks5, 1, auth_none });
    }

    var method_reply: [2]u8 = undefined;
    try readExact(&reader, &method_reply);
    if (method_reply[0] != ver_socks5) return error.Socks5ProtocolError;

    switch (method_reply[1]) {
        auth_none => {},
        auth_userpass => {
            if (!has_auth) return error.Socks5NoAcceptableAuth;
            try authenticate(&reader, &writer, proxy.username.?, proxy.password.?);
        },
        auth_no_acceptable => return error.Socks5NoAcceptableAuth,
        else => return error.Socks5ProtocolError,
    }

    try sendConnect(&writer, target_host, target_port);
    try readConnectReply(&reader);
}

fn authenticate(reader: *Io.net.Stream.Reader, writer: *Io.net.Stream.Writer, user: []const u8, pass: []const u8) HandshakeError!void {
    if (user.len == 0 or user.len > 255 or pass.len == 0 or pass.len > 255) return error.Socks5AuthFailed;
    var req: [513]u8 = undefined;
    var pos: usize = 0;
    req[pos] = ver_userpass;
    pos += 1;
    req[pos] = @intCast(user.len);
    pos += 1;
    @memcpy(req[pos..][0..user.len], user);
    pos += user.len;
    req[pos] = @intCast(pass.len);
    pos += 1;
    @memcpy(req[pos..][0..pass.len], pass);
    pos += pass.len;
    try writeAll(writer, req[0..pos]);

    var reply: [2]u8 = undefined;
    try readExact(reader, &reply);
    if (reply[0] != ver_userpass) return error.Socks5ProtocolError;
    if (reply[1] != 0x00) return error.Socks5AuthFailed;
}

fn sendConnect(writer: *Io.net.Stream.Writer, target_host: []const u8, target_port: u16) HandshakeError!void {
    const bare = stripBrackets(target_host);
    if (bare.len == 0) return error.Socks5ProtocolError;

    var req: [4 + 1 + 255 + 2]u8 = undefined;
    req[0] = ver_socks5;
    req[1] = cmd_connect;
    req[2] = 0x00;
    var pos: usize = 4;

    if (Io.net.IpAddress.parse(bare, 0)) |ip| {
        switch (ip) {
            .ip4 => |v4| {
                req[3] = atyp_ipv4;
                @memcpy(req[pos..][0..4], &v4.bytes);
                pos += 4;
            },
            .ip6 => |v6| {
                req[3] = atyp_ipv6;
                @memcpy(req[pos..][0..16], &v6.bytes);
                pos += 16;
            },
        }
    } else |_| {
        if (bare.len > 255) return error.Socks5DomainTooLong;
        req[3] = atyp_domain;
        req[pos] = @intCast(bare.len);
        pos += 1;
        @memcpy(req[pos..][0..bare.len], bare);
        pos += bare.len;
    }

    std.mem.writeInt(u16, req[pos..][0..2], target_port, .big);
    pos += 2;
    try writeAll(writer, req[0..pos]);
}

fn readConnectReply(reader: *Io.net.Stream.Reader) HandshakeError!void {
    var head: [4]u8 = undefined;
    try readExact(reader, &head);
    if (head[0] != ver_socks5) return error.Socks5ProtocolError;
    if (head[1] != 0x00) {
        return switch (head[1]) {
            0x01 => error.Socks5GeneralFailure,
            0x02 => error.Socks5NotAllowed,
            0x03 => error.Socks5NetworkUnreachable,
            0x04 => error.Socks5HostUnreachable,
            0x05 => error.Socks5ConnectionRefused,
            0x06 => error.Socks5TtlExpired,
            0x07 => error.Socks5CommandNotSupported,
            0x08 => error.Socks5AddressTypeNotSupported,
            else => error.Socks5ProtocolError,
        };
    }

    var discard: [258]u8 = undefined;
    switch (head[3]) {
        atyp_ipv4 => try readExact(reader, discard[0..6]),
        atyp_ipv6 => try readExact(reader, discard[0..18]),
        atyp_domain => {
            var len_buf: [1]u8 = undefined;
            try readExact(reader, &len_buf);
            const rest_len: usize = @as(usize, len_buf[0]) + 2;
            try readExact(reader, discard[0..rest_len]);
        },
        else => return error.Socks5ProtocolError,
    }
}

fn readExact(reader: *Io.net.Stream.Reader, buf: []u8) HandshakeError!void {
    reader.interface.readSliceAll(buf) catch |err| switch (err) {
        error.EndOfStream => return error.EndOfStream,
        error.ReadFailed => {
            if (reader.err) |e| if (e == error.Canceled) return error.Canceled;
            return error.ReadFailed;
        },
    };
}

fn writeAll(writer: *Io.net.Stream.Writer, bytes: []const u8) HandshakeError!void {
    writer.interface.writeAll(bytes) catch {
        if (writer.err) |e| if (e == error.Canceled) return error.Canceled;
        return error.WriteFailed;
    };
    writer.interface.flush() catch {
        if (writer.err) |e| if (e == error.Canceled) return error.Canceled;
        return error.WriteFailed;
    };
}

fn stripBrackets(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '[' and s[s.len - 1] == ']') return s[1 .. s.len - 1];
    return s;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

/// Minimal local SOCKS5 test server that records the negotiated auth/target and
/// optionally replies with a fixed payload or relays to a target IPv4 port.
pub const TestSocksServer = struct {
    io: Io,
    server: Io.net.Server,
    /// When set, requires RFC 1929 username/password authentication.
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    /// Forced reply status (0x00 = succeeded).
    reply_code: u8 = 0x00,
    /// Forced method reply override (e.g. 0xff).
    force_method: ?u8 = null,
    /// Reply ATYP in CONNECT response (0x01 IPv4, 0x03 domain, 0x04 IPv6).
    reply_atyp: u8 = atyp_ipv4,
    /// When set, connects to this local port instead of the requested host
    /// (used to verify remote DNS resolution for `*.invalid` hostnames).
    forward_loopback_port: ?u16 = null,
    /// When `forward_loopback_port` is null and this is set, writes these bytes
    /// immediately after CONNECT reply.
    static_reply: ?[]const u8 = null,
    /// When true, reads client bytes sent after CONNECT reply into `after`.
    capture_after: bool = false,

    connects: std.atomic.Value(u32) = .init(0),
    saw_auth: std.atomic.Value(bool) = .init(false),
    last_atyp: std.atomic.Value(u8) = .init(0),
    last_port: std.atomic.Value(u16) = .init(0),
    last_host_buf: [256]u8 = undefined,
    last_host_len: std.atomic.Value(usize) = .init(0),
    last_ipv6: [16]u8 = @splat(0),
    after: [4096]u8 = undefined,
    after_len: std.atomic.Value(usize) = .init(0),

    pub fn init(io: Io) !TestSocksServer {
        const address: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
        return .{ .io = io, .server = try address.listen(io, .{}) };
    }

    pub fn port(s: *const TestSocksServer) u16 {
        return s.server.socket.address.getPort();
    }

    pub fn lastHost(s: *const TestSocksServer) []const u8 {
        return s.last_host_buf[0..s.last_host_len.load(.acquire)];
    }

    pub fn serve(s: *TestSocksServer) Io.Cancelable!void {
        while (true) {
            const stream = s.server.accept(s.io) catch |e| return if (e == error.Canceled) error.Canceled;
            defer stream.close(s.io);
            s.handleOne(stream) catch |e| if (e == error.Canceled) return error.Canceled;
        }
    }

    fn handleOne(s: *TestSocksServer, stream: Io.net.Stream) !void {
        _ = s.connects.fetchAdd(1, .monotonic);
        var reader = stream.reader(s.io, &.{});
        var wbuf: [512]u8 = undefined;
        var writer = stream.writer(s.io, &wbuf);

        // 1. Method negotiation
        var greet: [2]u8 = undefined;
        try readExact(&reader, &greet);
        if (greet[0] != ver_socks5) return;
        var methods: [255]u8 = undefined;
        try readExact(&reader, methods[0..greet[1]]);

        const need_auth = s.username != null or s.password != null;
        const chosen: u8 = if (s.force_method) |fm| fm else if (need_auth) blk: {
            break :blk if (std.mem.findScalar(u8, methods[0..greet[1]], auth_userpass) != null) auth_userpass else auth_no_acceptable;
        } else blk: {
            break :blk if (std.mem.findScalar(u8, methods[0..greet[1]], auth_none) != null) auth_none else auth_no_acceptable;
        };
        try writeAll(&writer, &.{ ver_socks5, chosen });
        if (chosen == auth_no_acceptable) return;

        // 2. Username/password subnegotiation
        if (chosen == auth_userpass) {
            var ah: [2]u8 = undefined;
            try readExact(&reader, &ah);
            var ubuf: [255]u8 = undefined;
            try readExact(&reader, ubuf[0..ah[1]]);
            var plen_buf: [1]u8 = undefined;
            try readExact(&reader, &plen_buf);
            var pbuf: [255]u8 = undefined;
            try readExact(&reader, pbuf[0..plen_buf[0]]);

            const ok = ah[0] == ver_userpass and
                std.mem.eql(u8, ubuf[0..ah[1]], s.username orelse "") and
                std.mem.eql(u8, pbuf[0..plen_buf[0]], s.password orelse "");
            s.saw_auth.store(true, .release);
            try writeAll(&writer, &.{ ver_userpass, if (ok) 0x00 else 0x01 });
            if (!ok) return;
        }

        // 3. CONNECT request
        var req_head: [4]u8 = undefined;
        try readExact(&reader, &req_head);
        if (req_head[0] != ver_socks5 or req_head[1] != cmd_connect) return;
        s.last_atyp.store(req_head[3], .release);

        var host_len: usize = 0;
        var target_ip: ?Io.net.IpAddress = null;
        switch (req_head[3]) {
            atyp_ipv4 => {
                var ip4: [4]u8 = undefined;
                try readExact(&reader, &ip4);
                const formatted = std.fmt.bufPrint(&s.last_host_buf, "{d}.{d}.{d}.{d}", .{ ip4[0], ip4[1], ip4[2], ip4[3] }) catch "";
                host_len = formatted.len;
                target_ip = .{ .ip4 = .{ .bytes = ip4, .port = 0 } };
            },
            atyp_domain => {
                var dlen: [1]u8 = undefined;
                try readExact(&reader, &dlen);
                try readExact(&reader, s.last_host_buf[0..dlen[0]]);
                host_len = dlen[0];
            },
            atyp_ipv6 => {
                var ip6: [16]u8 = undefined;
                try readExact(&reader, &ip6);
                s.last_ipv6 = ip6;
                target_ip = .{ .ip6 = .{ .bytes = ip6, .port = 0 } };
                const formatted = std.fmt.bufPrint(&s.last_host_buf, "{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}", .{
                    ip6[0],  ip6[1],  ip6[2],  ip6[3],  ip6[4],  ip6[5],  ip6[6],  ip6[7],
                    ip6[8],  ip6[9],  ip6[10], ip6[11], ip6[12], ip6[13], ip6[14], ip6[15],
                }) catch "";
                host_len = formatted.len;
            },
            else => return,
        }
        s.last_host_len.store(host_len, .release);

        var port_bytes: [2]u8 = undefined;
        try readExact(&reader, &port_bytes);
        const req_port = std.mem.readInt(u16, &port_bytes, .big);
        s.last_port.store(req_port, .release);

        if (s.reply_code != 0x00) {
            try writeAll(&writer, &.{ ver_socks5, s.reply_code, 0x00, atyp_ipv4, 0, 0, 0, 0, 0, 0 });
            return;
        }

        // Send CONNECT success reply in the configured BND.ADDR format.
        switch (s.reply_atyp) {
            atyp_ipv4 => try writeAll(&writer, &.{ ver_socks5, 0x00, 0x00, atyp_ipv4, 127, 0, 0, 1, 0, 0 }),
            atyp_domain => try writeAll(&writer, &.{ ver_socks5, 0x00, 0x00, atyp_domain, 9, 'l', 'o', 'c', 'a', 'l', 'h', 'o', 's', 't', 0, 0 }),
            atyp_ipv6 => try writeAll(&writer, &.{ ver_socks5, 0x00, 0x00, atyp_ipv6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0 }),
            else => return,
        }

        if (s.static_reply) |payload| {
            try writeAll(&writer, payload);
        }
        if (s.capture_after) {
            var in_buf: [4096]u8 = undefined;
            var r2 = stream.reader(s.io, &in_buf);
            r2.interface.fillMore() catch {
                if (r2.err) |e| if (e == error.Canceled) return error.Canceled;
                return;
            };
            const got = r2.interface.buffered();
            const n = @min(got.len, s.after.len);
            @memcpy(s.after[0..n], got[0..n]);
            s.after_len.store(n, .release);
            return;
        }
        if (s.static_reply != null) return;

        const dst_ip: Io.net.IpAddress = if (s.forward_loopback_port) |fp|
            .{ .ip4 = Io.net.Ip4Address.loopback(fp) }
        else if (target_ip) |ip| switch (ip) {
            .ip4 => |v4| .{ .ip4 = .{ .bytes = v4.bytes, .port = req_port } },
            .ip6 => |v6| .{ .ip6 = .{ .bytes = v6.bytes, .port = req_port } },
        } else return;

        var upstream = dst_ip.connect(s.io, .{ .mode = .stream }) catch |e| {
            if (e == error.Canceled) return error.Canceled;
            return;
        };
        defer upstream.close(s.io);

        // Bidirectional relay until either side closes.
        var relay_group: Io.Group = .init;
        relay_group.concurrent(s.io, relayHalf, .{ s.io, stream, upstream }) catch |e| {
            if (e == error.Canceled) return error.Canceled;
            return;
        };
        defer relay_group.cancel(s.io);
        relayHalf(s.io, upstream, stream) catch |e| if (e == error.Canceled) return error.Canceled;
        upstream.shutdown(s.io, .both) catch {};
        stream.shutdown(s.io, .both) catch {};
    }

    fn relayHalf(io: Io, from: Io.net.Stream, to: Io.net.Stream) Io.Cancelable!void {
        var rbuf: [4096]u8 = undefined;
        var r = from.reader(io, &rbuf);
        var w = to.writer(io, &.{});
        while (true) {
            r.interface.fillMore() catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed => {
                    if (r.err) |e| if (e == error.Canceled) return error.Canceled;
                    return;
                },
            };
            const data = r.interface.buffered();
            w.interface.writeAll(data) catch {
                if (w.err) |e| if (e == error.Canceled) return error.Canceled;
                return;
            };
            r.interface.tossBuffered();
        }
    }
};

test "socks5: RFC 1928 handshake, RFC 1929 auth, remote DNS and reply variants" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // 1. No-auth + domain remote DNS (ATYP=0x03) + domain BND.ADDR + immediate server bytes preserved.
    {
        var srv: TestSocksServer = try .init(io);
        defer srv.server.deinit(io);
        srv.reply_atyp = atyp_domain;
        srv.static_reply = "HELLO_AFTER_CONNECT";
        var group: Io.Group = .init;
        try group.concurrent(io, TestSocksServer.serve, .{&srv});
        defer group.cancel(io);

        const proxy: Proxy = .{ .host = "127.0.0.1", .port = srv.port() };
        var stream = try connect(io, &proxy, "only-remote.invalid", 443);
        defer stream.close(io);

        try testing.expectEqual(atyp_domain, srv.last_atyp.load(.acquire));
        try testing.expectEqualStrings("only-remote.invalid", srv.lastHost());
        try testing.expectEqual(@as(u16, 443), srv.last_port.load(.acquire));
        try testing.expect(!srv.saw_auth.load(.acquire));

        var r = stream.reader(io, &.{});
        var got: [19]u8 = undefined;
        try r.interface.readSliceAll(&got);
        try testing.expectEqualStrings("HELLO_AFTER_CONNECT", &got);
    }

    // 2. Username/password auth success + IPv4 target + IPv6 BND.ADDR.
    {
        var srv: TestSocksServer = try .init(io);
        defer srv.server.deinit(io);
        srv.username = "alice";
        srv.password = "s3cr3t";
        srv.reply_atyp = atyp_ipv6;
        srv.static_reply = "OK";
        var group: Io.Group = .init;
        try group.concurrent(io, TestSocksServer.serve, .{&srv});
        defer group.cancel(io);

        const proxy: Proxy = .{ .host = "127.0.0.1", .port = srv.port(), .username = "alice", .password = "s3cr3t" };
        var stream = try connect(io, &proxy, "93.184.216.34", 8443);
        defer stream.close(io);

        try testing.expect(srv.saw_auth.load(.acquire));
        try testing.expectEqual(atyp_ipv4, srv.last_atyp.load(.acquire));
        try testing.expectEqualStrings("93.184.216.34", srv.lastHost());
        try testing.expectEqual(@as(u16, 8443), srv.last_port.load(.acquire));
    }

    // 3. Wrong password fails with Socks5AuthFailed.
    {
        var srv: TestSocksServer = try .init(io);
        defer srv.server.deinit(io);
        srv.username = "alice";
        srv.password = "right";
        var group: Io.Group = .init;
        try group.concurrent(io, TestSocksServer.serve, .{&srv});
        defer group.cancel(io);

        const proxy: Proxy = .{ .host = "127.0.0.1", .port = srv.port(), .username = "alice", .password = "wrong" };
        try testing.expectError(error.Socks5AuthFailed, connect(io, &proxy, "example.com", 443));
    }

    // 4. Auth required by server when client has no credentials fails with Socks5NoAcceptableAuth.
    {
        var srv: TestSocksServer = try .init(io);
        defer srv.server.deinit(io);
        srv.username = "alice";
        srv.password = "right";
        var group: Io.Group = .init;
        try group.concurrent(io, TestSocksServer.serve, .{&srv});
        defer group.cancel(io);

        const proxy: Proxy = .{ .host = "127.0.0.1", .port = srv.port() };
        try testing.expectError(error.Socks5NoAcceptableAuth, connect(io, &proxy, "example.com", 443));
    }

    // 5. Non-zero CONNECT reply codes map to distinct errors.
    for ([_]struct { code: u8, err: HandshakeError }{
        .{ .code = 0x01, .err = error.Socks5GeneralFailure },
        .{ .code = 0x02, .err = error.Socks5NotAllowed },
        .{ .code = 0x03, .err = error.Socks5NetworkUnreachable },
        .{ .code = 0x04, .err = error.Socks5HostUnreachable },
        .{ .code = 0x05, .err = error.Socks5ConnectionRefused },
        .{ .code = 0x06, .err = error.Socks5TtlExpired },
        .{ .code = 0x07, .err = error.Socks5CommandNotSupported },
        .{ .code = 0x08, .err = error.Socks5AddressTypeNotSupported },
    }) |tc| {
        var srv: TestSocksServer = try .init(io);
        defer srv.server.deinit(io);
        srv.reply_code = tc.code;
        var group: Io.Group = .init;
        try group.concurrent(io, TestSocksServer.serve, .{&srv});
        defer group.cancel(io);

        const proxy: Proxy = .{ .host = "127.0.0.1", .port = srv.port() };
        try testing.expectError(tc.err, connect(io, &proxy, "example.com", 443));
    }

    // 6. IPv6 target literals (bare and bracketed) encode ATYP=0x04 with exact 16 bytes,
    // and half-specified credentials fail closed before sending no-auth.
    {
        var srv: TestSocksServer = try .init(io);
        defer srv.server.deinit(io);
        srv.static_reply = "V6";
        var group: Io.Group = .init;
        try group.concurrent(io, TestSocksServer.serve, .{&srv});
        defer group.cancel(io);

        const proxy: Proxy = .{ .host = "127.0.0.1", .port = srv.port() };
        var stream = try connect(io, &proxy, "[2001:db8::1]", 443);
        defer stream.close(io);
        try testing.expectEqual(atyp_ipv6, srv.last_atyp.load(.acquire));
        try testing.expectEqualSlices(u8, &.{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, &srv.last_ipv6);

        const half_proxy: Proxy = .{ .host = "127.0.0.1", .port = srv.port(), .username = "alice", .password = null };
        try testing.expectError(error.Socks5AuthFailed, connect(io, &half_proxy, "::1", 443));
    }
}
