//! Shared network safety checks for outbound HTTP requests (MCP OAuth and
//! WebFetch): IP classification, DNS resolution, pinned IP formatting, and
//! proxy detection. Blocking DNS calls must run on a worker thread.

const std = @import("std");
const fetch = @import("fetch.zig");
const transport = @import("transport.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Kind = enum { public, loopback, private, link_local, other };

/// Whether an HTTP request failed before any bytes were sent, so trying the
/// next resolved IP address of the same host is safe.
pub fn notConnected(detail: []const u8) bool {
    for ([_]anyerror{ error.ConnectionRefused, error.NetworkUnreachable, error.HostUnreachable, error.AddressUnavailable, error.AddressFamilyUnsupported }) |e| {
        if (std.mem.eql(u8, detail, @errorName(e))) return true;
    }
    return false;
}

pub const ProxyState = union(enum) {
    direct,
    proxied,
    invalid: transport.ProxyProblem,
};

/// Evaluates proxy status for `scheme://host:port`, respecting `NO_PROXY`.
pub fn proxyState(hc: *const fetch.HttpClient, a: Allocator, scheme: []const u8, host: []const u8, port: u16) Allocator.Error!ProxyState {
    const secure = if (std.ascii.eqlIgnoreCase(scheme, "https"))
        true
    else if (std.ascii.eqlIgnoreCase(scheme, "http"))
        false
    else
        return .direct;
    const canon_scheme = if (secure) "https" else "http";
    const default_port: u16 = if (secure) 443 else 80;
    const bracketed = if (std.mem.findScalar(u8, host, ':') != null and (host.len == 0 or host[0] != '['))
        try std.fmt.allocPrint(a, "[{s}]", .{host})
    else
        host;
    const raw = if (port == default_port)
        try std.fmt.allocPrint(a, "{s}://{s}/", .{ canon_scheme, bracketed })
    else
        try std.fmt.allocPrint(a, "{s}://{s}:{d}/", .{ canon_scheme, bracketed, port });
    const uri = std.Uri.parse(raw) catch {
        if (if (secure) hc.https_proxy_problem else hc.http_proxy_problem) |problem| return .{ .invalid = problem };
        return .direct;
    };
    if (hc.proxyProblemFor(uri)) |problem| return .{ .invalid = problem };
    if ((if (secure) hc.client.https_proxy else hc.client.http_proxy) == null) return .direct;
    return if (transport.shouldBypassProxy(hc.env, uri)) .direct else .proxied;
}

/// True when `hc` has a valid proxy configured for `scheme` and `NO_PROXY` does
/// not bypass `host:port`.
pub fn isProxied(hc: *const fetch.HttpClient, a: Allocator, scheme: []const u8, host: []const u8, port: u16) Allocator.Error!bool {
    return (try proxyState(hc, a, scheme, host, port)) == .proxied;
}

/// Resolves `host` (without IPv6 brackets) to IP addresses.
pub fn lookup(io: Io, a: Allocator, host: []const u8, port: u16) Allocator.Error![]const Io.net.IpAddress {
    if (Io.net.IpAddress.parse(host, port)) |ip| return a.dupe(Io.net.IpAddress, &.{ip}) else |_| {}
    const name = Io.net.HostName.init(host) catch return &.{};
    var buf: [32]Io.net.HostName.LookupResult = undefined;
    var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&buf);
    var canonical: [Io.net.HostName.max_len]u8 = undefined;
    name.lookup(io, &queue, .{ .port = port, .canonical_name_buffer = &canonical }) catch return &.{};
    var out: std.ArrayList(Io.net.IpAddress) = .empty;
    while (queue.getOne(io)) |r| switch (r) {
        .address => |ip| try out.append(a, ip),
        .canonical_name => {},
    } else |_| {}
    return out.items;
}

/// Formats an IP address without brackets, ready for `fetch.Request.address`.
pub fn formatIp(a: Allocator, ip: Io.net.IpAddress) Allocator.Error![]const u8 {
    return switch (ip) {
        .ip4 => |x| std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{ x.bytes[0], x.bytes[1], x.bytes[2], x.bytes[3] }),
        .ip6 => |x| blk: {
            var out: std.ArrayList(u8) = .empty;
            for (0..8) |i| try out.print(a, "{s}{x}", .{ if (i > 0) ":" else "", std.mem.readInt(u16, x.bytes[i * 2 ..][0..2], .big) });
            break :blk out.items;
        },
    };
}

/// A name that always means this machine.
pub fn isLocalName(host: []const u8) bool {
    const bare = std.mem.trimEnd(u8, std.mem.trim(u8, host, "[]"), ".");
    if (std.ascii.eqlIgnoreCase(bare, "localhost") or std.ascii.endsWithIgnoreCase(bare, ".localhost")) return true;
    const ip = parseIpLiteral(bare, 0) orelse return false;
    return classify(ip) == .loopback;
}

/// Parses standard IPv4/IPv6 literals as well as non-canonical `inet_aton` IPv4
/// forms (`127.1`, `0177.0.0.1`, `0x7f000001`, `2130706433`) so proxies cannot
/// reinterpret them into loopback/private/link-local addresses.
pub fn parseIpLiteral(host: []const u8, port: u16) ?Io.net.IpAddress {
    const bare = std.mem.trimEnd(u8, std.mem.trim(u8, host, "[]"), ".");
    if (bare.len == 0) return null;
    if (Io.net.IpAddress.parse(bare, port)) |ip| return ip else |_| {}
    if (parseLegacyIpv4(bare)) |bytes| return .{ .ip4 = .{ .bytes = bytes, .port = port } };
    return null;
}

fn parseLegacyIpv4(s: []const u8) ?[4]u8 {
    var parts: [4]u32 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |seg| {
        if (seg.len == 0 or count >= 4) return null;
        parts[count] = parseIpv4Part(seg) orelse return null;
        count += 1;
    }
    const val: u32 = switch (count) {
        1 => parts[0],
        2 => blk: {
            if (parts[0] > 0xff or parts[1] > 0xffffff) return null;
            break :blk (parts[0] << 24) | parts[1];
        },
        3 => blk: {
            if (parts[0] > 0xff or parts[1] > 0xff or parts[2] > 0xffff) return null;
            break :blk (parts[0] << 24) | (parts[1] << 16) | parts[2];
        },
        4 => blk: {
            if (parts[0] > 0xff or parts[1] > 0xff or parts[2] > 0xff or parts[3] > 0xff) return null;
            break :blk (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3];
        },
        else => return null,
    };
    return .{ @intCast((val >> 24) & 0xff), @intCast((val >> 16) & 0xff), @intCast((val >> 8) & 0xff), @intCast(val & 0xff) };
}

fn parseIpv4Part(seg: []const u8) ?u32 {
    if (std.mem.startsWith(u8, seg, "0x") or std.mem.startsWith(u8, seg, "0X")) {
        if (seg.len == 2) return null;
        return std.fmt.parseInt(u32, seg[2..], 16) catch null;
    }
    if (seg.len > 1 and seg[0] == '0') {
        return std.fmt.parseInt(u32, seg[1..], 8) catch null;
    }
    return std.fmt.parseInt(u32, seg, 10) catch null;
}

pub fn classify(ip: Io.net.IpAddress) Kind {
    switch (ip) {
        .ip4 => |x| return classify4(x.bytes),
        .ip6 => |x| {
            const b = x.bytes;
            const zeros = std.mem.allEqual(u8, b[0..10], 0);
            // IPv4 in IPv6: mapped, compatible, and NAT64.
            if (zeros and b[10] == 0xff and b[11] == 0xff) return classify4(b[12..16].*);
            if (std.mem.eql(u8, b[0..12], &.{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 })) return classify4(b[12..16].*);
            // RFC 8215 local-use NAT64 prefix 64:ff9b:1::/48.
            if (std.mem.eql(u8, b[0..6], &.{ 0, 0x64, 0xff, 0x9b, 0, 1 })) return .private;
            if (std.mem.allEqual(u8, b[0..15], 0)) return if (b[15] == 1) .loopback else .other;
            if (zeros and b[10] == 0 and b[11] == 0) return classify4(b[12..16].*);
            // 6to4 carries an IPv4 address too.
            if (b[0] == 0x20 and b[1] == 0x02) return classify4(b[2..6].*);
            // Teredo (2001:0000::/32) and discard-only (100::/64).
            if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0 and b[3] == 0) return .other;
            if (std.mem.eql(u8, b[0..8], &.{ 1, 0, 0, 0, 0, 0, 0, 0 })) return .other;
            if (b[0] & 0xfe == 0xfc) return .private;
            if (b[0] == 0xfe and b[1] & 0xc0 == 0x80) return .link_local;
            if (b[0] == 0xfe and b[1] & 0xc0 == 0xc0) return .private;
            if (b[0] == 0xff) return .other;
            return .public;
        },
    }
}

fn classify4(b: [4]u8) Kind {
    return switch (b[0]) {
        127 => .loopback,
        10 => .private,
        172 => if (b[1] >= 16 and b[1] < 32) .private else .public,
        192 => if (b[1] == 168) .private else if (b[1] == 0 and b[2] == 0) .other else .public,
        100 => if (b[1] >= 64 and b[1] < 128) .private else .public,
        169 => if (b[1] == 254) .link_local else .public,
        198 => if (b[1] == 18 or b[1] == 19) .other else .public,
        0, 224...255 => .other,
        else => .public,
    };
}

pub fn blockedReason(kind: Kind) []const u8 {
    return switch (kind) {
        .loopback => "Access to loopback address is blocked",
        .private => "Access to private network address is blocked",
        .link_local => "Access to link-local address is blocked",
        .other => "Access to reserved or non-public address is blocked",
        .public => "",
    };
}

pub const PublicTarget = union(enum) {
    /// Refused for security (loopback, link-local, private, or reserved).
    refused: []const u8,
    /// Hostname did not resolve.
    unresolved,
    /// Validated destination addresses to connect to. A single `null` means a
    /// configured proxy handles DNS and connection.
    places: []const ?[]const u8,
};

/// Resolves and validates that `host` only reaches public addresses (plus
/// loopback when `allow_loopback` is set for tests). Pins direct connections
/// to the validated IP addresses so DNS rebinding cannot bypass the check.
pub fn resolvePublic(
    hc: *const fetch.HttpClient,
    a: Allocator,
    scheme: []const u8,
    host: []const u8,
    port: u16,
    allow_loopback: bool,
) Allocator.Error!PublicTarget {
    const bare = std.mem.trim(u8, host, "[]");
    if (isLocalName(bare) and !allow_loopback) return .{ .refused = blockedReason(.loopback) };

    const proxy_state = try proxyState(hc, a, scheme, host, port);
    if (parseIpLiteral(bare, port)) |ip| {
        const kind = classify(ip);
        if (!allowed(kind, allow_loopback)) return .{ .refused = blockedReason(kind) };
        return switch (proxy_state) {
            .invalid => |problem| .{ .refused = try problem.formatMessage(a) },
            .proxied => .{ .places = try a.dupe(?[]const u8, &.{null}) },
            .direct => .{ .places = try a.dupe(?[]const u8, &.{try formatIp(a, ip)}) },
        };
    }

    switch (proxy_state) {
        .invalid => |problem| return .{ .refused = try problem.formatMessage(a) },
        .proxied => return .{ .places = try a.dupe(?[]const u8, &.{null}) },
        .direct => {},
    }

    const found = try lookup(hc.io, a, bare, port);
    if (found.len == 0) return .unresolved;
    for (found) |ip| {
        const kind = classify(ip);
        if (!allowed(kind, allow_loopback)) return .{ .refused = blockedReason(kind) };
    }

    const out = try a.alloc(?[]const u8, found.len);
    for (out, found) |*slot, ip| slot.* = try formatIp(a, ip);
    return .{ .places = out };
}

fn allowed(kind: Kind, allow_loopback: bool) bool {
    return kind == .public or (allow_loopback and kind == .loopback);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "net_guard: IP classification and local names" {
    const Case = struct { []const u8, Kind };
    for ([_]Case{
        .{ "127.0.0.1", .loopback },
        .{ "127.0.0.2", .loopback },
        .{ "10.1.2.3", .private },
        .{ "172.16.0.1", .private },
        .{ "172.31.255.255", .private },
        .{ "172.32.0.1", .public },
        .{ "192.168.1.1", .private },
        .{ "169.254.169.254", .link_local },
        .{ "100.64.0.1", .private },
        .{ "100.127.255.254", .private },
        .{ "100.128.0.1", .public },
        .{ "198.18.0.1", .other },
        .{ "0.0.0.0", .other },
        .{ "224.0.0.1", .other },
        .{ "255.255.255.255", .other },
        .{ "8.8.8.8", .public },
        .{ "93.184.216.34", .public },
        .{ "::1", .loopback },
        .{ "::", .other },
        .{ "::ffff:127.0.0.1", .loopback },
        .{ "::ffff:10.0.0.1", .private },
        .{ "::ffff:169.254.169.254", .link_local },
        .{ "::ffff:93.184.216.34", .public },
        .{ "fe80::1", .link_local },
        .{ "fc00::1", .private },
        .{ "fd00:ec2::254", .private },
        .{ "fec0::1", .private },
        .{ "64:ff9b::a9fe:a9fe", .link_local },
        .{ "64:ff9b:1::1", .private },
        .{ "2002:7f00:1::", .loopback },
        .{ "2001:0::1", .other },
        .{ "100::1", .other },
        .{ "ff02::1", .other },
        .{ "2001:4860:4860::8888", .public },
    }) |x| try testing.expectEqual(x[1], classify(try .parse(x[0], 0)));

    for ([_][]const u8{ "localhost", "LOCALHOST", "localhost.", "a.localhost.", "127.1.1.1", "127.1", "0177.0.0.1", "0x7f000001", "::1", "[::1]" }) |h|
        try testing.expect(isLocalName(h));
    for ([_][]const u8{ "localhost.example.com", "10.0.0.1", "example.com" }) |h|
        try testing.expect(!isLocalName(h));
}

test "net_guard: resolvePublic blocks private and loopback addresses" {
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

    for ([_][]const u8{ "127.0.0.1", "localhost", "a.localhost", "[::1]", "10.0.0.1", "172.16.0.1", "192.168.1.1", "169.254.169.254", "[fe80::1]", "[fd00::1]", "0.0.0.0" }) |h| {
        const res = try resolvePublic(&hc, a, "https", h, 443, false);
        try testing.expect(res == .refused);
    }

    // Test-only loopback opt-in allows loopback but still blocks private/link-local.
    const lb = try resolvePublic(&hc, a, "http", "127.0.0.1", 8080, true);
    try testing.expect(lb == .places and lb.places.len == 1);
    try testing.expectEqualStrings("127.0.0.1", lb.places[0].?);
    try testing.expect((try resolvePublic(&hc, a, "https", "10.0.0.1", 443, true)) == .refused);
    try testing.expect((try resolvePublic(&hc, a, "https", "169.254.169.254", 443, true)) == .refused);

    // Public IP literal resolves directly without DNS.
    const pub_res = try resolvePublic(&hc, a, "https", "93.184.216.34", 443, false);
    try testing.expect(pub_res == .places and pub_res.places.len == 1);
    try testing.expectEqualStrings("93.184.216.34", pub_res.places[0].?);

    // Even with a proxy configured, private IP literals and localhost are blocked.
    try env.put("HTTPS_PROXY", "http://127.0.0.1:8888");
    var proxied_hc: fetch.HttpClient = undefined;
    proxied_hc.init(testing.allocator, io, &env);
    defer proxied_hc.deinit();
    try testing.expect((try resolvePublic(&proxied_hc, a, "https", "169.254.169.254", 443, false)) == .refused);
    try testing.expect((try resolvePublic(&proxied_hc, a, "https", "localhost", 443, false)) == .refused);
    try testing.expect((try resolvePublic(&proxied_hc, a, "https", "localhost.", 443, false)) == .refused);
    try testing.expect((try resolvePublic(&proxied_hc, a, "https", "127.1", 443, false)) == .refused);
    try testing.expect((try resolvePublic(&proxied_hc, a, "https", "0177.0.0.1", 443, false)) == .refused);
    try testing.expect((try resolvePublic(&proxied_hc, a, "https", "0x7f.0.0.1", 443, false)) == .refused);
    try testing.expect((try resolvePublic(&proxied_hc, a, "https", "169.254.43518", 443, false)) == .refused);
    const via_proxy = try resolvePublic(&proxied_hc, a, "https", "93.184.216.34", 443, false);
    try testing.expect(via_proxy == .places and via_proxy.places.len == 1 and via_proxy.places[0] == null);
    // Proxied hostnames let the proxy resolve DNS (e.g. corporate or TUN fake-IP networks).
    const host_via_proxy = try resolvePublic(&proxied_hc, a, "https", "no-such-host.invalid", 443, false);
    try testing.expect(host_via_proxy == .places and host_via_proxy.places.len == 1 and host_via_proxy.places[0] == null);
}

test "net_guard: unusable proxy fails closed before DNS and respects NO_PROXY" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env: std.process.Environ.Map = .init(a);
    try env.put("HTTPS_PROXY", "socks5://alice:s3cr3t@127.0.0.1:1080");
    var hc: fetch.HttpClient = undefined;
    hc.init(testing.allocator, io, &env);
    defer hc.deinit();

    const st = try proxyState(&hc, a, "https", "no-such-host.invalid", 443);
    try testing.expect(st == .invalid);
    try testing.expectEqualStrings("HTTPS_PROXY", st.invalid.source);

    // Uppercase scheme and unbracketed IPv6 literal also fail closed.
    try testing.expect((try proxyState(&hc, a, "HTTPS", "no-such-host.invalid", 443)) == .invalid);
    try testing.expect((try proxyState(&hc, a, "https", "::1", 443)) == .invalid);
    const v6_proxy_err = try resolvePublic(&hc, a, "https", "::1", 443, true);
    try testing.expect(v6_proxy_err == .refused);
    try testing.expect(std.mem.find(u8, v6_proxy_err.refused, "HTTPS_PROXY") != null);

    // Hostname fails with proxy error before any DNS lookup (.refused, not .unresolved).
    const host_res = try resolvePublic(&hc, a, "https", "no-such-host.invalid", 443, false);
    try testing.expect(host_res == .refused);
    try testing.expect(std.mem.find(u8, host_res.refused, "HTTPS_PROXY") != null);
    try testing.expect(std.mem.find(u8, host_res.refused, "alice") == null);
    try testing.expect(std.mem.find(u8, host_res.refused, "s3cr3t") == null);

    // Loopback SSRF check still applies when allow_loopback is false.
    const lb_blocked = try resolvePublic(&hc, a, "https", "127.0.0.1", 443, false);
    try testing.expectEqualStrings(blockedReason(.loopback), lb_blocked.refused);

    // Even when allow_loopback is true, an applicable bad proxy fails closed.
    const lb_proxy_err = try resolvePublic(&hc, a, "https", "127.0.0.1", 443, true);
    try testing.expect(lb_proxy_err == .refused);
    try testing.expect(std.mem.find(u8, lb_proxy_err.refused, "HTTPS_PROXY") != null);

    // Unused bad HTTPS_PROXY does not block HTTP targets.
    const http_ok = try resolvePublic(&hc, a, "http", "127.0.0.1", 8080, true);
    try testing.expect(http_ok == .places and http_ok.places.len == 1);

    // NO_PROXY bypasses the bad HTTPS_PROXY.
    try env.put("NO_PROXY", "127.0.0.1");
    var bypassed: fetch.HttpClient = undefined;
    bypassed.init(testing.allocator, io, &env);
    defer bypassed.deinit();
    const lb_ok = try resolvePublic(&bypassed, a, "https", "127.0.0.1", 443, true);
    try testing.expect(lb_ok == .places and lb_ok.places.len == 1);
    try testing.expectEqualStrings("127.0.0.1", lb_ok.places[0].?);
}
