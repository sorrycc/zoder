// Adapted from oi dafb92a, MIT (see THIRD_PARTY_NOTICES.md).
//! HTTP for the model APIs over `std.http.Client`: proxies, custom CAs, and
//! streamed POST requests with first-payload and idle timeouts. Blocking; run
//! it in a job.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const util = @import("../base/util.zig");
const Cancel = @import("../runtime/Cancel.zig");
const sse = @import("sse.zig");
const socks5 = @import("socks5.zig");
const Tunnel = @import("Tunnel.zig");
const version = @import("build_options").version;

pub const Header = http.Header;

pub const user_agent = "qodercli/" ++ version;
const max_error_body = 1 << 20;
const max_thinking_mismatch_header = 2048;

/// The shared client. Thread-safe for one request per thread.
pub const HttpClient = struct {
    gpa: Allocator,
    io: Io,
    client: http.Client,
    env: *const std.process.Environ.Map,
    /// Owns the proxy configuration.
    arena: std.heap.ArenaAllocator,
    http_socks_proxy: ?*const socks5.Proxy = null,
    https_socks_proxy: ?*const socks5.Proxy = null,
    http_proxy_problem: ?ProxyProblem = null,
    https_proxy_problem: ?ProxyProblem = null,

    /// `env` supplies proxies and certificates and must outlive the client.
    pub fn init(hc: *HttpClient, gpa: Allocator, io: Io, env: *const std.process.Environ.Map) void {
        hc.* = .{ .gpa = gpa, .io = io, .client = .{ .allocator = gpa, .io = io }, .env = env, .arena = .init(gpa) };
        const cfg = configureClient(&hc.client, hc.arena.allocator(), env);
        hc.http_socks_proxy = cfg.http_socks;
        hc.https_socks_proxy = cfg.https_socks;
        hc.http_proxy_problem = cfg.problems.http;
        hc.https_proxy_problem = cfg.problems.https;
    }

    pub fn deinit(hc: *HttpClient) void {
        hc.client.deinit();
        hc.arena.deinit();
    }

    /// Returns why the proxy that applies to `uri` cannot be used, or null when
    /// no proxy applies, the proxy is valid, or `NO_PROXY` bypasses it.
    pub fn proxyProblemFor(hc: *const HttpClient, uri: std.Uri) ?ProxyProblem {
        const protocol = protocolFromScheme(uri.scheme) orelse return null;
        const problem = switch (protocol) {
            .plain => hc.http_proxy_problem,
            .tls => hc.https_proxy_problem,
        } orelse return null;
        if (shouldBypassProxy(hc.env, uri)) return null;
        return problem;
    }

    /// True when a valid HTTP(S) or SOCKS5 proxy is configured for `protocol`.
    pub fn hasProxyFor(hc: *const HttpClient, protocol: http.Client.Protocol) bool {
        return switch (protocol) {
            .plain => hc.client.http_proxy != null or hc.http_socks_proxy != null,
            .tls => hc.client.https_proxy != null or hc.https_socks_proxy != null,
        };
    }

    /// Returns the SOCKS5 proxy configured for `protocol`, if any.
    pub fn socksProxyFor(hc: *const HttpClient, protocol: http.Client.Protocol) ?*const socks5.Proxy {
        return switch (protocol) {
            .plain => hc.http_socks_proxy,
            .tls => hc.https_socks_proxy,
        };
    }
};

// ---- client configuration (proxies, NO_PROXY, custom CAs) ---------------------

pub const ProxyProblem = struct {
    /// Name of the environment variable or CLI option, e.g. `HTTPS_PROXY` or `--proxy`.
    source: []const u8,
    kind: Kind,
    /// Lowercase RFC 3986 scheme without `://` when `kind == .unsupported_scheme`.
    scheme_buf: [32]u8 = undefined,
    scheme_len: u8 = 0,

    pub const Kind = enum { unsupported_scheme, invalid_url, incomplete_socks5_credentials };

    pub fn scheme(p: *const ProxyProblem) []const u8 {
        return p.scheme_buf[0..p.scheme_len];
    }

    /// Safe to show to the user: names the source and supported schemes, never
    /// includes credentials or the raw URL.
    pub fn formatMessage(p: *const ProxyProblem, a: Allocator) Allocator.Error![]const u8 {
        return switch (p.kind) {
            .unsupported_scheme => if (p.scheme_len > 0)
                std.fmt.allocPrint(a, "Unsupported proxy scheme \"{s}://\" in {s}: only http://, https://, socks5://, socks5h://, and socks:// proxies are supported.", .{ p.scheme(), p.source })
            else
                std.fmt.allocPrint(a, "Unsupported proxy scheme in {s}: only http://, https://, socks5://, socks5h://, and socks:// proxies are supported.", .{p.source}),
            .invalid_url => std.fmt.allocPrint(a, "Invalid proxy URL in {s}: only http://, https://, socks5://, socks5h://, and socks:// proxies with a valid host are supported.", .{p.source}),
            .incomplete_socks5_credentials => std.fmt.allocPrint(a, "Invalid SOCKS5 proxy credentials in {s}: username and password must both be non-empty and at most 255 bytes (supported schemes: http://, https://, socks5://, socks5h://, socks://).", .{p.source}),
        };
    }
};

pub const ProxyProblems = struct {
    http: ?ProxyProblem = null,
    https: ?ProxyProblem = null,
};

pub const ClientProxyConfig = struct {
    http_socks: ?*const socks5.Proxy = null,
    https_socks: ?*const socks5.Proxy = null,
    problems: ProxyProblems = .{},
};

const ProxyScheme = enum {
    http,
    https,
    socks5,
    socks5h,
    socks,

    fn fromRaw(raw: []const u8) ?ProxyScheme {
        if (std.ascii.eqlIgnoreCase(raw, "http")) return .http;
        if (std.ascii.eqlIgnoreCase(raw, "https")) return .https;
        if (std.ascii.eqlIgnoreCase(raw, "socks5")) return .socks5;
        if (std.ascii.eqlIgnoreCase(raw, "socks5h")) return .socks5h;
        if (std.ascii.eqlIgnoreCase(raw, "socks")) return .socks;
        return null;
    }

    fn isSocks(s: ProxyScheme) bool {
        return switch (s) {
            .socks5, .socks5h, .socks => true,
            .http, .https => false,
        };
    }
};

const ParsedProxy = union(enum) {
    none,
    http: *http.Client.Proxy,
    socks5: *const socks5.Proxy,
    problem: ProxyProblem,
};

/// Validates a proxy value without allocating a `Proxy`. Set `require_scheme`
/// for explicit options such as `--proxy` where bare `host:port` is not allowed.
pub fn validateProxy(source: []const u8, raw: []const u8, require_scheme: bool) ?ProxyProblem {
    return switch (parseProxyValue(null, source, raw, require_scheme)) {
        .http, .socks5, .none => null,
        .problem => |p| p,
    };
}

/// Configures an `std.http.Client` from `env`:
/// - `http_proxy` / `HTTP_PROXY` / `all_proxy` / `ALL_PROXY`
/// - `https_proxy` / `HTTPS_PROXY` / `all_proxy` / `ALL_PROXY`
/// - `SSL_CERT_FILE` and `SSL_CERT_DIR` (layered over system roots)
///
/// Proxy allocations live in `arena` (which must outlive `c.deinit()`).
/// Custom CA allocations use `c.allocator` and are freed by `c.deinit()`.
/// SOCKS5 proxies are returned in `ClientProxyConfig` rather than written to
/// `std.http.Client` (which only speaks HTTP/CONNECT). Invalid or unsupported
/// proxy values are returned in `problems` so requests that would use them fail
/// closed instead of connecting directly.
pub fn configureClient(c: *http.Client, arena: Allocator, env: *const std.process.Environ.Map) ClientProxyConfig {
    var cfg: ClientProxyConfig = .{};
    if (c.http_proxy == null) {
        switch (parseProxyFromEnv(arena, env, &.{ "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" })) {
            .none => {},
            .http => |p| c.http_proxy = p,
            .socks5 => |p| cfg.http_socks = p,
            .problem => |p| cfg.problems.http = p,
        }
    }
    if (c.https_proxy == null) {
        switch (parseProxyFromEnv(arena, env, &.{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" })) {
            .none => {},
            .http => |p| c.https_proxy = p,
            .socks5 => |p| cfg.https_socks = p,
            .problem => |p| cfg.problems.https = p,
        }
    }
    loadCustomCaBundle(c, env);
    return cfg;
}

fn parseProxyFromEnv(arena: Allocator, env: *const std.process.Environ.Map, names: []const []const u8) ParsedProxy {
    const found = firstEnvEntry(env, names) orelse return .none;
    return parseProxyValue(arena, found.name, found.value, false);
}

fn parseProxyValue(arena: ?Allocator, source: []const u8, raw_in: []const u8, require_scheme: bool) ParsedProxy {
    const raw = util.trimSpace(raw_in);
    if (raw.len == 0) return .{ .problem = .{ .source = source, .kind = .invalid_url } };

    var url_buf: [2048]u8 = undefined;
    const uri = if (std.mem.find(u8, raw, "://")) |sep| blk: {
        const raw_scheme = raw[0..sep];
        if (!isValidScheme(raw_scheme)) return .{ .problem = .{ .source = source, .kind = .invalid_url } };
        if (ProxyScheme.fromRaw(raw_scheme) == null) {
            var prob: ProxyProblem = .{ .source = source, .kind = .unsupported_scheme, .scheme_len = @intCast(raw_scheme.len) };
            for (raw_scheme, 0..) |ch, i| prob.scheme_buf[i] = std.ascii.toLower(ch);
            return .{ .problem = prob };
        }
        if (!hasValidBracketedAuthority(raw[sep + 3 ..])) return .{ .problem = .{ .source = source, .kind = .invalid_url } };
        break :blk std.Uri.parse(raw) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } };
    } else blk: {
        if (require_scheme) return .{ .problem = .{ .source = source, .kind = .invalid_url } };
        const prefixed = if (raw.len + 7 <= url_buf.len)
            (std.fmt.bufPrint(&url_buf, "http://{s}", .{raw}) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } })
        else if (arena) |a|
            (std.fmt.allocPrint(a, "http://{s}", .{raw}) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } })
        else
            return .{ .problem = .{ .source = source, .kind = .invalid_url } };
        break :blk std.Uri.parse(prefixed) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } };
    };

    const proxy_scheme = ProxyScheme.fromRaw(uri.scheme) orelse return .{ .problem = .{ .source = source, .kind = .invalid_url } };

    if (proxy_scheme.isSocks()) {
        var host_buf: [Io.net.HostName.max_len]u8 = undefined;
        const bare_host = uriTargetHost(uri, &host_buf) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } };

        var user_buf: [255]u8 = undefined;
        var pass_buf: [255]u8 = undefined;
        var decoded_user: ?[]const u8 = null;
        var decoded_pass: ?[]const u8 = null;
        if (uri.user != null or uri.password != null) {
            const u_comp = uri.user orelse return .{ .problem = .{ .source = source, .kind = .incomplete_socks5_credentials } };
            const p_comp = uri.password orelse return .{ .problem = .{ .source = source, .kind = .incomplete_socks5_credentials } };
            const u_raw = u_comp.toRaw(&user_buf) catch return .{ .problem = .{ .source = source, .kind = .incomplete_socks5_credentials } };
            const p_raw = p_comp.toRaw(&pass_buf) catch return .{ .problem = .{ .source = source, .kind = .incomplete_socks5_credentials } };
            if (u_raw.len == 0 or u_raw.len > 255 or p_raw.len == 0 or p_raw.len > 255) {
                return .{ .problem = .{ .source = source, .kind = .incomplete_socks5_credentials } };
            }
            decoded_user = u_raw;
            decoded_pass = p_raw;
        }

        const a = arena orelse return .none;
        const host_bytes = a.dupe(u8, bare_host) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } };
        const username = if (decoded_user) |u| (a.dupe(u8, u) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } }) else null;
        const password = if (decoded_pass) |p| (a.dupe(u8, p) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } }) else null;
        const proxy = a.create(socks5.Proxy) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } };
        proxy.* = .{
            .host = host_bytes,
            .port = uri.port orelse socks5.default_port,
            .username = username,
            .password = password,
        };
        return .{ .socks5 = proxy };
    }

    const protocol = protocolFromScheme(uri.scheme) orelse return .{ .problem = .{ .source = source, .kind = .invalid_url } };
    var host_buf: [Io.net.HostName.max_len]u8 = undefined;
    const raw_host = Io.net.HostName.fromUri(uri, &host_buf) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } };
    if (raw_host.bytes.len == 0) return .{ .problem = .{ .source = source, .kind = .invalid_url } };

    if (uri.user != null or uri.password != null) {
        const auth_len = http.Client.basic_authorization.valueLengthFromUri(uri);
        if (auth_len > http.Client.basic_authorization.max_value_len) {
            return .{ .problem = .{ .source = source, .kind = .invalid_url } };
        }
    }

    const a = arena orelse return .none;
    const authorization: ?[]const u8 = if (uri.user != null or uri.password != null) blk: {
        const auth_len = http.Client.basic_authorization.valueLengthFromUri(uri);
        const buf = a.alloc(u8, auth_len) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } };
        break :blk http.Client.basic_authorization.value(uri, buf);
    } else null;

    const host_bytes = a.dupe(u8, raw_host.bytes) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } };
    const proxy = a.create(http.Client.Proxy) catch return .{ .problem = .{ .source = source, .kind = .invalid_url } };
    proxy.* = .{
        .protocol = protocol,
        .host = .{ .bytes = host_bytes },
        .authorization = authorization,
        .port = uriPort(uri, protocol),
        .supports_connect = true,
    };
    return .{ .http = proxy };
}

fn isValidScheme(s: []const u8) bool {
    if (s.len == 0 or s.len > 32 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return false;
    }
    return true;
}

fn protocolFromScheme(scheme: []const u8) ?http.Client.Protocol {
    if (std.ascii.eqlIgnoreCase(scheme, "http")) return .plain;
    if (std.ascii.eqlIgnoreCase(scheme, "https")) return .tls;
    return null;
}

fn loadCustomCaBundle(c: *http.Client, env: *const std.process.Environ.Map) void {
    if (http.Client.disable_tls) return;
    const cert_file = util.trimSpace(util.getenv(env, "SSL_CERT_FILE"));
    const cert_dir = util.trimSpace(util.getenv(env, "SSL_CERT_DIR"));
    if (cert_file.len == 0 and cert_dir.len == 0) return;

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(c.allocator);
    const now = Io.Clock.real.now(c.io);

    // Keep default system roots when present so a single internal CA in
    // SSL_CERT_FILE doesn't break public endpoints; ignore failure in minimal
    // containers that only provide SSL_CERT_FILE.
    bundle.rescan(c.allocator, c.io, now) catch {};

    const cwd = Io.Dir.cwd();
    if (cert_file.len > 0) {
        bundle.addCertsFromFilePath(c.allocator, c.io, now, cwd, cert_file) catch {};
    }
    if (cert_dir.len > 0) {
        var dirs = std.mem.splitScalar(u8, cert_dir, Io.Dir.path.delimiter);
        while (dirs.next()) |raw_dir| {
            const dir_path = util.trimSpace(raw_dir);
            if (dir_path.len == 0) continue;
            var dir = cwd.openDir(c.io, dir_path, .{ .iterate = true }) catch continue;
            defer dir.close(c.io);
            var it = dir.iterate();
            while (it.next(c.io) catch null) |entry| {
                switch (entry.kind) {
                    .file, .sym_link => {},
                    else => continue,
                }
                bundle.addCertsFromFilePath(c.allocator, c.io, now, dir, entry.name) catch {};
            }
        }
    }

    if (bundle.map.count() > 0) {
        bundle.bytes.shrinkAndFree(c.allocator, bundle.bytes.items.len);
        c.ca_bundle_lock.lockUncancelable(c.io);
        defer c.ca_bundle_lock.unlock(c.io);
        c.now = now;
        std.mem.swap(std.crypto.Certificate.Bundle, &c.ca_bundle, &bundle);
    }
}

const EnvEntry = struct { name: []const u8, value: []const u8 };

fn firstEnvEntry(env: *const std.process.Environ.Map, names: []const []const u8) ?EnvEntry {
    for (names) |name| {
        const v = util.trimSpace(env.get(name) orelse continue);
        if (v.len > 0) return .{ .name = name, .value = v };
    }
    return null;
}

fn firstEnv(env: *const std.process.Environ.Map, names: []const []const u8) ?[]const u8 {
    return (firstEnvEntry(env, names) orelse return null).value;
}

fn uriPort(uri: std.Uri, protocol: http.Client.Protocol) u16 {
    return uri.port orelse switch (protocol) {
        .plain => 80,
        .tls => 443,
    };
}

/// True when `uri` matches `no_proxy` / `NO_PROXY` in `env`.
pub fn shouldBypassProxy(env: *const std.process.Environ.Map, uri: std.Uri) bool {
    const no_proxy = firstEnv(env, &.{ "no_proxy", "NO_PROXY" }) orelse return false;
    const protocol = protocolFromScheme(uri.scheme) orelse return false;
    const host_comp = uri.host orelse return false;
    const raw_host = switch (host_comp) {
        .raw => |r| r,
        .percent_encoded => |p| p,
    };
    return matchesNoProxy(no_proxy, raw_host, uriPort(uri, protocol));
}

/// Evaluates a comma-separated `NO_PROXY` list against `host` and `port`.
/// Supports `*`, domain suffixes (`example.com`, `.example.com`, `*.example.com`),
/// exact hostnames/IPs, optional `:port`, and IPv4/IPv6 CIDRs (`10.0.0.0/8`, `fd00::/8`).
pub fn matchesNoProxy(no_proxy: []const u8, host_in: []const u8, port: u16) bool {
    const host = stripTrailingDot(stripBrackets(util.trimSpace(host_in)));
    if (host.len == 0) return false;
    const target_ip = Io.net.IpAddress.parse(host, 0) catch null;

    var it = std.mem.splitScalar(u8, no_proxy, ',');
    while (it.next()) |raw_entry| {
        const entry = util.trimSpace(raw_entry);
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;

        // CIDR entry: e.g. 10.0.0.0/8 or fd00::/8
        if (std.mem.findScalar(u8, entry, '/')) |slash| {
            const ip_str = stripBrackets(entry[0..slash]);
            const prefix = std.fmt.parseInt(u8, entry[slash + 1 ..], 10) catch continue;
            const net_ip = Io.net.IpAddress.parse(ip_str, 0) catch continue;
            if (target_ip) |tip| {
                if (ipMatchesCidr(tip, net_ip, prefix)) return true;
            }
            continue;
        }

        // Optional :port suffix (careful with bare IPv6 literals like "::1").
        var entry_host = entry;
        var entry_port: ?u16 = null;
        if (entry[0] == '[') {
            const rb = std.mem.findScalar(u8, entry, ']') orelse continue;
            entry_host = entry[1..rb];
            if (rb + 1 < entry.len) {
                if (entry[rb + 1] != ':') continue;
                entry_port = std.fmt.parseInt(u16, entry[rb + 2 ..], 10) catch continue;
            }
        } else if (std.mem.findScalar(u8, entry, ':')) |first_colon| {
            if (std.mem.findScalarPos(u8, entry, first_colon + 1, ':') == null) {
                entry_host = entry[0..first_colon];
                entry_port = std.fmt.parseInt(u16, entry[first_colon + 1 ..], 10) catch continue;
            }
        }

        if (entry_port) |ep| if (ep != port) continue;
        entry_host = stripTrailingDot(entry_host);
        if (entry_host.len == 0) continue;

        if (target_ip) |tip| {
            if (Io.net.IpAddress.parse(entry_host, 0)) |eip| {
                if (ipAddrEql(tip, eip)) return true;
                continue;
            } else |_| {}
        }

        var pattern = entry_host;
        if (std.mem.startsWith(u8, pattern, "*.")) {
            pattern = pattern[2..];
        } else if (pattern[0] == '.') {
            pattern = pattern[1..];
        }
        if (pattern.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(host, pattern)) return true;
        if (host.len > pattern.len and host[host.len - pattern.len - 1] == '.' and
            std.ascii.eqlIgnoreCase(host[host.len - pattern.len ..], pattern))
        {
            return true;
        }
    }
    return false;
}

fn stripBrackets(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '[' and s[s.len - 1] == ']') return s[1 .. s.len - 1];
    return s;
}

fn stripTrailingDot(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, ".");
}

fn ipAddrEql(a: Io.net.IpAddress, b: Io.net.IpAddress) bool {
    return switch (a) {
        .ip4 => |a4| switch (b) {
            .ip4 => |b4| std.mem.eql(u8, &a4.bytes, &b4.bytes),
            .ip6 => false,
        },
        .ip6 => |a6| switch (b) {
            .ip4 => false,
            .ip6 => |b6| std.mem.eql(u8, &a6.bytes, &b6.bytes),
        },
    };
}

fn ipMatchesCidr(ip: Io.net.IpAddress, net: Io.net.IpAddress, prefix_len: u8) bool {
    return switch (ip) {
        .ip4 => |a4| switch (net) {
            .ip4 => |n4| {
                if (prefix_len > 32) return false;
                if (prefix_len == 0) return true;
                const a = std.mem.readInt(u32, &a4.bytes, .big);
                const b = std.mem.readInt(u32, &n4.bytes, .big);
                const shift: u5 = @intCast(32 - prefix_len);
                return (a >> shift) == (b >> shift);
            },
            .ip6 => false,
        },
        .ip6 => |a6| switch (net) {
            .ip4 => false,
            .ip6 => |n6| {
                if (prefix_len > 128) return false;
                if (prefix_len == 0) return true;
                const a = std.mem.readInt(u128, &a6.bytes, .big);
                const b = std.mem.readInt(u128, &n6.bytes, .big);
                const shift: u7 = @intCast(128 - prefix_len);
                return (a >> shift) == (b >> shift);
            },
        },
    };
}

pub fn ensureCaBundle(c: *http.Client) http.Client.RequestError!void {
    if (http.Client.disable_tls) unreachable;
    const io = c.io;
    {
        try c.ca_bundle_lock.lockShared(io);
        defer c.ca_bundle_lock.unlockShared(io);
        if (c.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(c.allocator);
    const now = Io.Clock.real.now(io);
    bundle.rescan(c.allocator, io, now) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return error.CertificateBundleLoadFailure,
    };
    try c.ca_bundle_lock.lock(io);
    defer c.ca_bundle_lock.unlock(io);
    if (c.now == null) {
        c.now = now;
        std.mem.swap(std.crypto.Certificate.Bundle, &c.ca_bundle, &bundle);
    }
}

fn hasValidBracketedAuthority(after_scheme: []const u8) bool {
    const auth_end = std.mem.findAny(u8, after_scheme, "/?#") orelse after_scheme.len;
    const authority = after_scheme[0..auth_end];
    const host_start = if (std.mem.findLast(u8, authority, "@")) |at| at + 1 else 0;
    const host_port = authority[host_start..];
    if (host_port.len == 0 or host_port[0] != '[') return true;
    const rb = std.mem.findScalar(u8, host_port, ']') orelse return false;
    // After `]`, only end-of-authority or `:port` is valid in RFC 3986.
    return rb + 1 == host_port.len or host_port[rb + 1] == ':';
}

fn uriTargetHost(uri: std.Uri, buf: *[Io.net.HostName.max_len]u8) ![]const u8 {
    const comp = uri.host orelse return error.UriMissingHost;
    const raw = comp.toRaw(buf) catch return error.NameTooLong;
    if (raw.len == 0) return error.InvalidHostName;
    if (raw[0] == '[' or raw[raw.len - 1] == ']') {
        if (raw.len < 2 or raw[0] != '[' or raw[raw.len - 1] != ']') return error.InvalidHostName;
        const inner = raw[1 .. raw.len - 1];
        const ip = Io.net.IpAddress.parse(inner, 0) catch return error.InvalidHostName;
        return switch (ip) {
            .ip6 => inner,
            .ip4 => error.InvalidHostName,
        };
    }
    try Io.net.HostName.validate(raw);
    return raw;
}

/// Opens a tunnel through the applicable SOCKS5 proxy (for HTTP or HTTPS) or
/// HTTPS CONNECT proxy (for HTTPS), or returns null when no tunnel is needed or
/// `NO_PROXY` bypasses the proxy.
pub fn openTunnel(hc: *HttpClient, uri: std.Uri) !?*Tunnel {
    const protocol = http.Client.Protocol.fromUri(uri) orelse return null;
    if (shouldBypassProxy(hc.env, uri)) return null;
    if (hc.socksProxyFor(protocol)) |socks_proxy| {
        if (protocol == .tls) try ensureCaBundle(&hc.client);
        var host_buf: [Io.net.HostName.max_len]u8 = undefined;
        const host = try uriTargetHost(uri, &host_buf);
        return try Tunnel.openSocks5(&hc.client, socks_proxy, host, uriPort(uri, protocol), protocol);
    }
    if (protocol != .tls) return null;
    const proxy = hc.client.https_proxy orelse return null;
    try ensureCaBundle(&hc.client);
    var host_buf: [Io.net.HostName.max_len]u8 = undefined;
    const host = try uriTargetHost(uri, &host_buf);
    return try Tunnel.open(&hc.client, proxy, host, uriPort(uri, .tls));
}

/// Opens an HTTP request on `hc`, bypassing configured proxies when `uri`
/// matches `no_proxy` / `NO_PROXY` in `hc.env`. SOCKS5 requests and HTTPS
/// through an HTTP proxy pass their `Tunnel.connection` in `options_in`.
pub fn openRequest(
    hc: *HttpClient,
    method: http.Method,
    uri: std.Uri,
    options_in: http.Client.RequestOptions,
) http.Client.RequestError!http.Client.Request {
    const c = &hc.client;
    var options = options_in;
    if (options.connection == null) {
        const protocol = http.Client.Protocol.fromUri(uri) orelse return error.UnsupportedUriScheme;
        const has_http_proxy = switch (protocol) {
            .plain => c.http_proxy != null,
            .tls => c.https_proxy != null,
        };
        if (has_http_proxy and shouldBypassProxy(hc.env, uri)) {
            if (protocol == .tls) try ensureCaBundle(c);
            var host_buf: [Io.net.HostName.max_len]u8 = undefined;
            const host_name = Io.net.HostName.fromUri(uri, &host_buf) catch |err| switch (err) {
                error.UriMissingHost => |e| return e,
                error.NameTooLong, error.InvalidHostName => return error.InvalidHostName,
            };
            const conn = try c.connectTcp(host_name, uriPort(uri, protocol), protocol);
            errdefer {
                conn.closing = true;
                c.connection_pool.release(conn, c.io);
            }
            options.connection = conn;
            return c.request(method, uri, options);
        }
    }
    return c.request(method, uri, options);
}

// ---- streamed requests -------------------------------------------------------

/// Zero disables a limit.
pub const Timeouts = struct {
    /// From sending the request to the first useful event.
    first_payload_ms: u32 = 0,
    /// Between two reads after the first event, useful or not.
    idle_ms: u32 = 0,
};

pub const NetFailure = enum {
    connection_refused,
    /// Name resolution, routing and other connection problems.
    connect,
    /// The TLS handshake failed. `std` does not say why; almost always it is
    /// the certificate, so repeating does not help.
    tls,
    /// The proxy configured for this request cannot be used (unsupported scheme
    /// or malformed URL). Never retried and never bypassed.
    proxy_config,
    /// Proxy authentication or method negotiation was rejected. Never retried.
    proxy_auth,
    first_payload_timeout,
    idle_timeout,
    closed,
    /// A line or an event was larger than allowed.
    protocol_limit,
};

pub const Outcome = union(enum) {
    /// The stream ended or the handler stopped it.
    done,
    /// A status other than 2xx, with the start of its body and any 400
    /// `anthropic-thinking-prefix-mismatch` header (up to 2048 bytes).
    status: struct { code: u16, body: []const u8, thinking_prefix_mismatch: ?[]const u8 = null },
    failed: struct { kind: NetFailure, detail: []const u8 },
    canceled,
};

/// Progress of one request, shared with its watcher.
pub const Activity = struct {
    started_ms: i64,
    last_ms: std.atomic.Value(i64),
    /// False while the events of the last read are handed over, which waits when
    /// the main thread is behind; the server is not to blame then.
    reading: std.atomic.Value(bool) = .init(true),
    event: std.atomic.Value(bool) = .init(false),
    payload: std.atomic.Value(bool) = .init(false),

    pub fn init(io: Io) Activity {
        const now = util.monoMs(io);
        return .{ .started_ms = now, .last_ms = .init(now) };
    }

    /// The stream began; the idle limit applies from here.
    pub fn markEvent(act: *Activity) void {
        act.event.store(true, .release);
    }

    /// The first useful event arrived; only the idle limit applies from here.
    pub fn markPayload(act: *Activity) void {
        act.payload.store(true, .release);
    }
};

const Watched = enum { first_payload_timeout, idle_timeout, canceled };

fn watch(io: Io, act: *const Activity, limits: Timeouts, cancel: *const Cancel) Io.Cancelable!Watched {
    while (true) {
        if (cancel.requested()) return .canceled;
        const now = util.monoMs(io);
        var step: i64 = 50;
        if (limits.first_payload_ms > 0 and !act.payload.load(.acquire)) {
            const left = limits.first_payload_ms - (now - act.started_ms);
            if (left <= 0) return .first_payload_timeout;
            step = @min(step, left);
        }
        if (limits.idle_ms > 0 and act.event.load(.acquire) and act.reading.load(.acquire)) {
            const left = limits.idle_ms - (now - act.last_ms.load(.acquire));
            if (left <= 0) return .idle_timeout;
            step = @min(step, left);
        }
        try Io.sleep(io, .fromMilliseconds(step), .awake);
    }
}

pub const Post = struct {
    url: []const u8,
    headers: []const Header,
    body: []const u8,
    handler: sse.Handler,
    limits: Timeouts = .{},
};

/// Sends one request and feeds a 2xx response to the SSE handler.
/// Allocations go to `arena`.
pub fn post(hc: *HttpClient, arena: Allocator, p: Post, act: *Activity, cancel: *const Cancel) Outcome {
    if (cancel.requested()) return .canceled;
    const U = union(enum) { http: Outcome, watch: Io.Cancelable!Watched };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(hc.io, &buf);
    sel.concurrent(.http, worker, .{ hc, arena, p, act, cancel }) catch return worker(hc, arena, p, act, cancel);
    sel.concurrent(.watch, watch, .{ hc.io, act, p.limits, cancel }) catch {};
    const first = sel.await() catch {
        sel.cancelDiscard();
        return .canceled;
    };
    sel.cancelDiscard(); // interrupts the request and waits for both tasks
    return switch (first) {
        .http => |o| o,
        .watch => |w| switch (w catch return .canceled) {
            .canceled => .canceled,
            .first_payload_timeout => .{ .failed = .{ .kind = .first_payload_timeout, .detail = "" } },
            .idle_timeout => .{ .failed = .{ .kind = .idle_timeout, .detail = "" } },
        },
    };
}

fn worker(hc: *HttpClient, arena: Allocator, p: Post, act: *Activity, cancel: *const Cancel) Outcome {
    return exchange(hc, arena, p, act, cancel) catch |e| {
        if (e == error.Canceled or cancel.requested()) return .canceled;
        const kind: NetFailure = switch (e) {
            error.ConnectionRefused => .connection_refused,
            error.TlsInitializationFailed, error.CertificateBundleLoadFailure => .tls,
            error.Socks5AuthFailed, error.Socks5NoAcceptableAuth => .proxy_auth,
            error.ProtocolLimit => .protocol_limit,
            error.HttpConnectionClosing, error.ReadFailed, error.WriteFailed, error.ConnectionResetByPeer, error.HttpChunkInvalid, error.HttpChunkTruncated, error.HttpHeadersInvalid, error.HttpRequestTruncated => .closed,
            else => .connect,
        };
        return .{ .failed = .{ .kind = kind, .detail = @errorName(e) } };
    };
}

fn exchange(hc: *HttpClient, arena: Allocator, p: Post, act: *Activity, cancel: *const Cancel) !Outcome {
    const uri = try std.Uri.parse(p.url);
    if (hc.proxyProblemFor(uri)) |problem| {
        return .{ .failed = .{ .kind = .proxy_config, .detail = try problem.formatMessage(arena) } };
    }
    var extra: std.ArrayList(Header) = .empty;
    var content_type: http.Client.Request.Headers.Value = .default;
    var authorization: http.Client.Request.Headers.Value = .default;
    for (p.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
            content_type = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            authorization = .{ .override = h.value };
        } else try extra.append(arena, h);
    }
    const tunnel = try openTunnel(hc, uri);
    defer if (tunnel) |t| t.close();
    var req = try openRequest(hc, .POST, uri, .{
        .connection = if (tunnel) |t| &t.connection else null,
        .redirect_behavior = .unhandled,
        .keep_alive = true,
        .headers = .{ .content_type = content_type, .authorization = authorization, .user_agent = .{ .override = user_agent } },
        .extra_headers = extra.items,
    });
    // Only a fully read response leaves the connection reusable.
    var reusable = false;
    defer {
        if (!reusable) if (req.connection) |conn| {
            conn.closing = true;
        };
        if (tunnel != null) req.connection = null; // not from the pool
        req.deinit();
    }
    req.transfer_encoding = .{ .content_length = p.body.len };
    var body = try req.sendBodyUnflushed(&.{});
    try body.writer.writeAll(p.body);
    try body.end();
    try req.connection.?.flush();

    var response = try req.receiveHead(&.{});
    act.last_ms.store(util.monoMs(hc.io), .release);
    const status: u16 = @backingInt(response.head.status);
    const success = status >= 200 and status < 300;
    const thinking_mismatch = try thinkingMismatchHeader(arena, &response.head, status);

    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try hc.gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
        .deflate, .gzip => try hc.gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buf.len > 0) hc.gpa.free(decompress_buf);
    var transfer_buf: [16 * 1024]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    var parser: sse.Parser = .init(hc.gpa, p.handler);
    defer parser.deinit();
    var raw: std.ArrayList(u8) = .empty;
    while (true) {
        if (r.bufferedLen() == 0) {
            r.fillMore() catch |e| switch (e) {
                error.EndOfStream => break,
                error.ReadFailed => {
                    if (cancel.requested()) return error.Canceled;
                    if (success) return response.bodyErr() orelse error.ReadFailed;
                    // The status says enough without the text that was cut off.
                    return .{ .status = .{ .code = status, .body = "", .thinking_prefix_mismatch = thinking_mismatch } };
                },
            };
            act.last_ms.store(util.monoMs(hc.io), .release);
        }
        const chunk = r.buffered();
        if (success) {
            act.reading.store(false, .release);
            defer {
                act.last_ms.store(util.monoMs(hc.io), .release);
                act.reading.store(true, .release);
            }
            parser.feed(chunk) catch |e| switch (e) {
                error.HandlerStopped => return .done,
                else => return e,
            };
        } else {
            try raw.appendSlice(arena, chunk[0..@min(chunk.len, max_error_body - raw.items.len)]);
            if (raw.items.len == max_error_body) break;
        }
        r.tossBuffered();
        if (cancel.requested()) return error.Canceled;
    }
    if (!success) {
        reusable = raw.items.len < max_error_body;
        return .{ .status = .{ .code = status, .body = raw.items, .thinking_prefix_mismatch = thinking_mismatch } };
    }
    parser.finish() catch |e| switch (e) {
        error.HandlerStopped => {},
        else => return e,
    };
    reusable = true;
    return .done;
}

/// Captures `anthropic-thinking-prefix-mismatch` on HTTP 400 responses,
/// matching QC `inferenceSse.ts` (Fetch `Headers.get` semantics, max 2048 bytes).
fn thinkingMismatchHeader(arena: Allocator, head: *const http.Client.Response.Head, status: u16) Allocator.Error!?[]const u8 {
    if (status != 400) return null;
    var out: std.ArrayList(u8) = .empty;
    var seen = false;
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "anthropic-thinking-prefix-mismatch")) continue;
        const val = util.trimSpace(h.value);
        if (seen) {
            if (out.items.len + 2 + val.len > max_thinking_mismatch_header) return null;
            try out.appendSlice(arena, ", ");
        } else if (val.len > max_thinking_mismatch_header) {
            return null;
        }
        seen = true;
        try out.appendSlice(arena, val);
    }
    return if (seen and out.items.len > 0) out.items else null;
}

// ---- tests -------------------------------------------------------------------

test "transport: configureClient parses proxy env vars" {
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Lowercase takes precedence over uppercase, auth is encoded, scheme defaults to http.
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("HTTP_PROXY", "http://upper.proxy:8080");
        try env.put("http_proxy", "HTTP://alice:secret@lower.proxy:3128");
        try env.put("HTTPS_PROXY", "secure.proxy:8443");

        var c: http.Client = .{ .allocator = testing.allocator, .io = io };
        defer c.deinit();
        const cfg = configureClient(&c, arena.allocator(), &env);
        try testing.expect(cfg.problems.http == null and cfg.problems.https == null);
        try testing.expect(cfg.http_socks == null and cfg.https_socks == null);

        try testing.expect(c.http_proxy != null);
        try testing.expectEqualStrings("lower.proxy", c.http_proxy.?.host.bytes);
        try testing.expectEqual(@as(u16, 3128), c.http_proxy.?.port);
        try testing.expectEqual(http.Client.Protocol.plain, c.http_proxy.?.protocol);
        try testing.expectEqualStrings("Basic YWxpY2U6c2VjcmV0", c.http_proxy.?.authorization.?);

        try testing.expect(c.https_proxy != null);
        try testing.expectEqualStrings("secure.proxy", c.https_proxy.?.host.bytes);
        try testing.expectEqual(@as(u16, 8443), c.https_proxy.?.port);
        try testing.expect(c.https_proxy.?.authorization == null);
    }

    // ALL_PROXY fallback and recording malformed HTTP_PROXY as a problem.
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("HTTP_PROXY", "://not-a-valid-uri");
        try env.put("ALL_PROXY", "http://all.proxy:9090");

        var c: http.Client = .{ .allocator = testing.allocator, .io = io };
        defer c.deinit();
        const cfg = configureClient(&c, arena.allocator(), &env);

        try testing.expect(c.http_proxy == null);
        try testing.expect(cfg.problems.http != null);
        try testing.expectEqualStrings("HTTP_PROXY", cfg.problems.http.?.source);
        try testing.expectEqual(ProxyProblem.Kind.invalid_url, cfg.problems.http.?.kind);
        try testing.expect(cfg.problems.https == null);
        try testing.expect(c.https_proxy != null);
        try testing.expectEqualStrings("all.proxy", c.https_proxy.?.host.bytes);
        try testing.expectEqual(@as(u16, 9090), c.https_proxy.?.port);
    }

    // SOCKS5 schemes (socks5, socks5h, socks), default port 1080, IPv6 host, and percent-decoded auth.
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("http_proxy", "SOCKS5H://alice%40corp:p%3Ass@proxy.socks");
        try env.put("HTTPS_PROXY", "socks://[::1]:1081");

        var c: http.Client = .{ .allocator = testing.allocator, .io = io };
        defer c.deinit();
        const cfg = configureClient(&c, arena.allocator(), &env);
        try testing.expect(cfg.problems.http == null and cfg.problems.https == null);
        try testing.expect(c.http_proxy == null and c.https_proxy == null);

        try testing.expect(cfg.http_socks != null);
        try testing.expectEqualStrings("proxy.socks", cfg.http_socks.?.host);
        try testing.expectEqual(@as(u16, 1080), cfg.http_socks.?.port);
        try testing.expectEqualStrings("alice@corp", cfg.http_socks.?.username.?);
        try testing.expectEqualStrings("p:ss", cfg.http_socks.?.password.?);

        try testing.expect(cfg.https_socks != null);
        try testing.expectEqualStrings("::1", cfg.https_socks.?.host);
        try testing.expectEqual(@as(u16, 1081), cfg.https_socks.?.port);
        try testing.expect(cfg.https_socks.?.username == null);
        try testing.expect(cfg.https_socks.?.password == null);
    }
}

test "transport: matchesNoProxy and shouldBypassProxy" {
    const testing = std.testing;
    try testing.expect(matchesNoProxy("*", "api.anthropic.com", 443));
    try testing.expect(matchesNoProxy("localhost, 127.0.0.1", "localhost", 80));
    try testing.expect(matchesNoProxy("localhost, 127.0.0.1", "LOCALHOST.", 8080));
    try testing.expect(matchesNoProxy("localhost, 127.0.0.1", "127.0.0.1", 8080));
    try testing.expect(!matchesNoProxy("localhost, 127.0.0.1", "127.0.0.2", 8080));

    // Domain suffixes (plain, leading dot, wildcard prefix)
    try testing.expect(matchesNoProxy("example.com", "example.com", 443));
    try testing.expect(matchesNoProxy("example.com", "api.example.com", 443));
    try testing.expect(!matchesNoProxy("example.com", "badexample.com", 443));
    try testing.expect(matchesNoProxy(".corp.local", "svc.corp.local", 443));
    try testing.expect(matchesNoProxy(".corp.local", "corp.local", 443));
    try testing.expect(matchesNoProxy("*.corp.local", "a.b.corp.local", 443));
    try testing.expect(!matchesNoProxy(".corp.local", "evilcorp.local", 443));

    // Port-specific rules and IPv6
    try testing.expect(matchesNoProxy("localhost:8080", "localhost", 8080));
    try testing.expect(!matchesNoProxy("localhost:8080", "localhost", 8081));
    try testing.expect(matchesNoProxy("::1", "[::1]", 443));
    try testing.expect(matchesNoProxy("[::1]:8443", "::1", 8443));
    try testing.expect(!matchesNoProxy("[::1]:8443", "::1", 443));
    try testing.expect(matchesNoProxy("::1", "0:0:0:0:0:0:0:1", 80));

    // CIDRs
    try testing.expect(matchesNoProxy("10.0.0.0/8, 192.168.1.0/24", "10.23.45.67", 443));
    try testing.expect(!matchesNoProxy("10.0.0.0/8, 192.168.1.0/24", "11.0.0.1", 443));
    try testing.expect(matchesNoProxy("192.168.1.0/24", "192.168.1.99", 80));
    try testing.expect(!matchesNoProxy("192.168.1.0/24", "192.168.2.1", 80));
    try testing.expect(matchesNoProxy("fd00::/8", "fd12:3456::1", 443));
    try testing.expect(!matchesNoProxy("fd00::/8", "fe80::1", 443));

    // Env precedence: no_proxy over NO_PROXY
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("NO_PROXY", "upper.internal");
    try env.put("no_proxy", "lower.internal");
    try testing.expect(shouldBypassProxy(&env, try std.Uri.parse("https://api.lower.internal/v1")));
    try testing.expect(!shouldBypassProxy(&env, try std.Uri.parse("https://api.upper.internal/v1")));
}

/// Accepts connections as a proxy would and records what comes after CONNECT.
const TestProxy = struct {
    io: Io,
    server: Io.net.Server,
    accept: bool,
    connects: u32 = 0,
    head: [1024]u8 = undefined,
    head_len: usize = 0,
    after: [4096]u8 = undefined,
    after_len: usize = 0,

    fn serve(p: *TestProxy) Io.Cancelable!void {
        while (true) {
            const stream = p.server.accept(p.io) catch |e| return if (e == error.Canceled) error.Canceled;
            defer stream.close(p.io);
            p.one(stream) catch |e| if (e == error.Canceled) return error.Canceled;
        }
    }

    fn one(p: *TestProxy, stream: Io.net.Stream) !void {
        p.connects += 1;
        var in_buf: [4096]u8 = undefined;
        var reader = stream.reader(p.io, &in_buf);
        p.head_len = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            @memcpy(p.head[p.head_len..][0..line.len], line);
            p.head_len += line.len;
            if (line.len <= 2) break;
        }
        var writer = stream.writer(p.io, &.{});
        if (!p.accept) return writer.interface.writeAll("HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n");
        try writer.interface.writeAll("HTTP/1.1 200 Connection established\r\n\r\n");
        try reader.interface.fillMore();
        const got = reader.interface.buffered();
        @memcpy(p.after[0..got.len], got);
        p.after_len = got.len;
    }
};

test "transport: HTTPS through a proxy never leaves TLS" {
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    for ([_]bool{ true, false }) |accept| {
        const address: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
        var proxy: TestProxy = .{ .io = io, .server = try address.listen(io, .{}), .accept = accept };
        defer proxy.server.deinit(io);
        var group: Io.Group = .init;
        try group.concurrent(io, TestProxy.serve, .{&proxy});
        defer group.cancel(io);

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("HTTPS_PROXY", try std.fmt.allocPrint(arena.allocator(), "http://u:pw@127.0.0.1:{d}", .{proxy.server.socket.address.getPort()}));
        var hc: HttpClient = undefined;
        hc.init(testing.allocator, io, &env);
        defer hc.deinit();

        const ignore = struct {
            fn on(_: *anyopaque, _: []const u8, _: []const u8) bool {
                return true;
            }
        }.on;
        var act: Activity = .init(io);
        const cancel: Cancel = .{};
        const outcome = post(&hc, arena.allocator(), .{
            .url = "https://api.test/v1",
            .headers = &.{.{ .name = "authorization", .value = "Bearer SECRET" }},
            .body = "SECRET",
            .handler = .{ .ctx = &act, .func = ignore },
            .limits = .{ .first_payload_ms = 10_000 },
        }, &act, &cancel);
        try testing.expect(outcome == .failed);
        // Nothing is sent to the proxy instead when it refuses.
        try testing.expectEqual(1, proxy.connects);
        const head = proxy.head[0..proxy.head_len];
        try testing.expect(std.mem.startsWith(u8, head, "CONNECT api.test:443 HTTP/1.1\r\n"));
        try testing.expect(std.mem.find(u8, head, "proxy-authorization: Basic dTpwdw==\r\n") != null);
        try testing.expect(std.mem.find(u8, head, "SECRET") == null);
        if (!accept) {
            try testing.expectEqualStrings("ProxyRefusedConnect", outcome.failed.detail);
            continue;
        }
        // A TLS handshake record.
        try testing.expect(proxy.after_len > 5);
        try testing.expectEqualSlices(u8, &.{ 0x16, 0x03 }, proxy.after[0..2]);
        try testing.expect(std.mem.find(u8, proxy.after[0..proxy.after_len], "SECRET") == null);
    }
}

test "transport: a slow receiver is not an idle stream" {
    const io = std.testing.io;
    var act: Activity = .init(io);
    act.markEvent();
    act.markPayload();
    act.last_ms.store(act.started_ms - 1000, .release);
    const never: Cancel = .{};
    try std.testing.expectEqual(.idle_timeout, try watch(io, &act, .{ .idle_ms = 100 }, &never));
    act.reading.store(false, .release);
    var stopped: Cancel = .{};
    var stop = try io.concurrent(struct {
        fn stop(i: Io, x: *Cancel) void {
            i.sleep(.fromMilliseconds(150), .awake) catch {};
            x.set();
        }
    }.stop, .{ io, &stopped });
    defer stop.cancel(io);
    try std.testing.expectEqual(.canceled, try watch(io, &act, .{ .idle_ms = 100 }, &stopped));
}

test "transport: unusable proxy fails closed without direct connection or credential leak" {
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Target = struct {
        io: Io,
        server: Io.net.Server,
        hits: std.atomic.Value(u32) = .init(0),

        fn serve(t: *@This()) Io.Cancelable!void {
            while (true) {
                const stream = t.server.accept(t.io) catch |e| return if (e == error.Canceled) error.Canceled;
                defer stream.close(t.io);
                _ = t.hits.fetchAdd(1, .monotonic);
                var in_buf: [2048]u8 = undefined;
                var reader = stream.reader(t.io, &in_buf);
                while (true) {
                    const line = reader.interface.takeDelimiterInclusive('\n') catch break;
                    if (line.len <= 2) break;
                }
                var writer = stream.writer(t.io, &.{});
                writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch {};
            }
        }
    };

    const address: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var target: Target = .{ .io = io, .server = try address.listen(io, .{}) };
    defer target.server.deinit(io);
    var group: Io.Group = .init;
    try group.concurrent(io, Target.serve, .{&target});
    defer group.cancel(io);

    const ignore = struct {
        fn on(_: *anyopaque, _: []const u8, _: []const u8) bool {
            return true;
        }
    }.on;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const http_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{target.server.socket.address.getPort()});
    const https_url = try std.fmt.allocPrint(a, "https://127.0.0.1:{d}/v1", .{target.server.socket.address.getPort()});

    const BadCase = struct {
        env_key: []const u8,
        env_val: []const u8,
        url: []const u8,
        want_scheme: ?[]const u8,
        secret: []const u8,
    };
    for ([_]BadCase{
        .{ .env_key = "HTTP_PROXY", .env_val = "socks4://alice:s3cr3t@127.0.0.1:1080", .url = http_url, .want_scheme = "socks4://", .secret = "s3cr3t" },
        .{ .env_key = "ALL_PROXY", .env_val = "socks4a://bob:hunter2@127.0.0.1:1080", .url = http_url, .want_scheme = "socks4a://", .secret = "hunter2" },
        .{ .env_key = "HTTPS_PROXY", .env_val = "ftp://carol:topsecret@127.0.0.1:1080", .url = https_url, .want_scheme = "ftp://", .secret = "topsecret" },
        .{ .env_key = "HTTP_PROXY", .env_val = "socks5://alice:@127.0.0.1:1080", .url = http_url, .want_scheme = null, .secret = "alice" },
        .{ .env_key = "HTTP_PROXY", .env_val = "socks5://:pw999@127.0.0.1:1080", .url = http_url, .want_scheme = null, .secret = "pw999" },
        .{ .env_key = "HTTP_PROXY", .env_val = "socks5://alice@127.0.0.1:1080", .url = http_url, .want_scheme = null, .secret = "alice" },
        .{ .env_key = "HTTP_PROXY", .env_val = "://eve:leakme@bad", .url = http_url, .want_scheme = null, .secret = "leakme" },
        .{ .env_key = "HTTP_PROXY", .env_val = "http://frank:mysecret@", .url = http_url, .want_scheme = null, .secret = "mysecret" },
    }) |case| {
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put(case.env_key, case.env_val);
        var hc: HttpClient = undefined;
        hc.init(testing.allocator, io, &env);
        defer hc.deinit();

        var act: Activity = .init(io);
        const cancel: Cancel = .{};
        const outcome = post(&hc, a, .{
            .url = case.url,
            .headers = &.{.{ .name = "authorization", .value = "Bearer SECRET" }},
            .body = "PROMPT",
            .handler = .{ .ctx = &act, .func = ignore },
        }, &act, &cancel);
        try testing.expect(outcome == .failed);
        try testing.expectEqual(NetFailure.proxy_config, outcome.failed.kind);
        try testing.expect(std.mem.find(u8, outcome.failed.detail, case.env_key) != null);
        try testing.expect(std.mem.find(u8, outcome.failed.detail, "http://") != null);
        try testing.expect(std.mem.find(u8, outcome.failed.detail, "https://") != null);
        try testing.expect(std.mem.find(u8, outcome.failed.detail, "socks5://") != null);
        if (case.want_scheme) |s| try testing.expect(std.mem.find(u8, outcome.failed.detail, s) != null);
        try testing.expect(std.mem.find(u8, outcome.failed.detail, case.secret) == null);
        try testing.expect(std.mem.find(u8, outcome.failed.detail, "alice") == null);
        try testing.expect(std.mem.find(u8, outcome.failed.detail, "bob") == null);
        try testing.expectEqual(@as(u32, 0), target.hits.load(.monotonic));
    }

    // Unused bad HTTPS_PROXY does not break an HTTP request.
    {
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("HTTPS_PROXY", "socks4://127.0.0.1:1080");
        var hc: HttpClient = undefined;
        hc.init(testing.allocator, io, &env);
        defer hc.deinit();

        var act: Activity = .init(io);
        const cancel: Cancel = .{};
        const outcome = post(&hc, a, .{ .url = http_url, .headers = &.{}, .body = "", .handler = .{ .ctx = &act, .func = ignore } }, &act, &cancel);
        try testing.expect(outcome == .done);
        try testing.expectEqual(@as(u32, 1), target.hits.load(.monotonic));
    }

    // NO_PROXY allows direct connections even when HTTP_PROXY is unusable.
    {
        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("HTTP_PROXY", "socks4://127.0.0.1:1080");
        try env.put("NO_PROXY", "127.0.0.1");
        var hc: HttpClient = undefined;
        hc.init(testing.allocator, io, &env);
        defer hc.deinit();

        var act: Activity = .init(io);
        const cancel: Cancel = .{};
        const outcome = post(&hc, a, .{ .url = http_url, .headers = &.{}, .body = "", .handler = .{ .ctx = &act, .func = ignore } }, &act, &cancel);
        try testing.expect(outcome == .done);
        try testing.expectEqual(@as(u32, 2), target.hits.load(.monotonic));
    }
}

test "transport: SOCKS5 proxy relays HTTP, HTTPS TLS, auth, remote DNS and respects NO_PROXY" {
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Target = struct {
        io: Io,
        server: Io.net.Server,
        hits: std.atomic.Value(u32) = .init(0),
        last_head: [1024]u8 = undefined,
        last_head_len: std.atomic.Value(usize) = .init(0),

        fn serve(t: *@This()) Io.Cancelable!void {
            while (true) {
                const stream = t.server.accept(t.io) catch |e| return if (e == error.Canceled) error.Canceled;
                defer stream.close(t.io);
                _ = t.hits.fetchAdd(1, .monotonic);
                var in_buf: [2048]u8 = undefined;
                var reader = stream.reader(t.io, &in_buf);
                var len: usize = 0;
                while (true) {
                    const line = reader.interface.takeDelimiterInclusive('\n') catch break;
                    const take_n = @min(line.len, t.last_head.len - len);
                    @memcpy(t.last_head[len..][0..take_n], line[0..take_n]);
                    len += take_n;
                    if (line.len <= 2) break;
                }
                t.last_head_len.store(len, .release);
                var writer = stream.writer(t.io, &.{});
                writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch {};
            }
        }
    };

    const address: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var target: Target = .{ .io = io, .server = try address.listen(io, .{}) };
    defer target.server.deinit(io);
    var target_group: Io.Group = .init;
    try target_group.concurrent(io, Target.serve, .{&target});
    defer target_group.cancel(io);
    const target_port = target.server.socket.address.getPort();

    const ignore = struct {
        fn on(_: *anyopaque, _: []const u8, _: []const u8) bool {
            return true;
        }
    }.on;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Plain HTTP through socks5h:// with RFC 1929 percent-decoded auth and remote DNS (only-remote.invalid).
    {
        var srv: socks5.TestSocksServer = try .init(io);
        defer srv.server.deinit(io);
        srv.username = "alice@corp";
        srv.password = "s3:cr3t";
        srv.forward_loopback_port = target_port;
        var g: Io.Group = .init;
        try g.concurrent(io, socks5.TestSocksServer.serve, .{&srv});
        defer g.cancel(io);

        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("HTTP_PROXY", try std.fmt.allocPrint(a, "socks5h://alice%40corp:s3%3Acr3t@127.0.0.1:{d}", .{srv.port()}));
        var hc: HttpClient = undefined;
        hc.init(testing.allocator, io, &env);
        defer hc.deinit();

        var act: Activity = .init(io);
        const cancel: Cancel = .{};
        const outcome = post(&hc, a, .{
            .url = try std.fmt.allocPrint(a, "http://only-remote.invalid:{d}/v1/chat", .{target_port}),
            .headers = &.{},
            .body = "hello",
            .handler = .{ .ctx = &act, .func = ignore },
        }, &act, &cancel);
        try testing.expect(outcome == .done);
        try testing.expect(srv.saw_auth.load(.acquire));
        try testing.expectEqual(@as(u8, 0x03), srv.last_atyp.load(.acquire));
        try testing.expectEqualStrings("only-remote.invalid", srv.lastHost());
        try testing.expectEqual(@as(u32, 1), target.hits.load(.monotonic));
        const head = target.last_head[0..target.last_head_len.load(.acquire)];
        // Origin-form request line and no Proxy-Authorization header leaked to target.
        try testing.expect(std.mem.startsWith(u8, head, "POST /v1/chat HTTP/1.1\r\n"));
        try testing.expect(std.mem.find(u8, head, "proxy-authorization") == null);
    }

    // 2. ALL_PROXY with socks:// no-auth relays HTTP, and NO_PROXY bypasses it.
    {
        var srv: socks5.TestSocksServer = try .init(io);
        defer srv.server.deinit(io);
        srv.forward_loopback_port = target_port;
        var g: Io.Group = .init;
        try g.concurrent(io, socks5.TestSocksServer.serve, .{&srv});
        defer g.cancel(io);

        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("ALL_PROXY", try std.fmt.allocPrint(a, "socks://127.0.0.1:{d}", .{srv.port()}));
        var hc: HttpClient = undefined;
        hc.init(testing.allocator, io, &env);
        defer hc.deinit();

        var act: Activity = .init(io);
        const cancel: Cancel = .{};
        const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{target_port});
        try testing.expect(post(&hc, a, .{ .url = url, .headers = &.{}, .body = "", .handler = .{ .ctx = &act, .func = ignore } }, &act, &cancel) == .done);
        try testing.expectEqual(@as(u32, 1), srv.connects.load(.monotonic));
        try testing.expectEqual(@as(u32, 2), target.hits.load(.monotonic));

        // Now bypass with NO_PROXY.
        try env.put("NO_PROXY", "127.0.0.1");
        var bypassed: HttpClient = undefined;
        bypassed.init(testing.allocator, io, &env);
        defer bypassed.deinit();
        var act2: Activity = .init(io);
        try testing.expect(post(&bypassed, a, .{ .url = url, .headers = &.{}, .body = "", .handler = .{ .ctx = &act2, .func = ignore } }, &act2, &cancel) == .done);
        try testing.expectEqual(@as(u32, 1), srv.connects.load(.monotonic));
        try testing.expectEqual(@as(u32, 3), target.hits.load(.monotonic));
    }

    // 3. HTTPS through SOCKS5 performs TLS inside the tunnel and never sends plaintext SECRET.
    {
        var srv: socks5.TestSocksServer = try .init(io);
        defer srv.server.deinit(io);
        srv.capture_after = true;
        var g: Io.Group = .init;
        try g.concurrent(io, socks5.TestSocksServer.serve, .{&srv});
        defer g.cancel(io);

        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("HTTPS_PROXY", try std.fmt.allocPrint(a, "socks5://127.0.0.1:{d}", .{srv.port()}));
        var hc: HttpClient = undefined;
        hc.init(testing.allocator, io, &env);
        defer hc.deinit();

        var act: Activity = .init(io);
        const cancel: Cancel = .{};
        const outcome = post(&hc, a, .{
            .url = "https://api.test/v1",
            .headers = &.{.{ .name = "authorization", .value = "Bearer SECRET" }},
            .body = "SECRET",
            .handler = .{ .ctx = &act, .func = ignore },
            .limits = .{ .first_payload_ms = 10_000 },
        }, &act, &cancel);
        try testing.expect(outcome == .failed);
        try testing.expectEqual(@as(u32, 1), srv.connects.load(.monotonic));
        try testing.expectEqual(@as(u8, 0x03), srv.last_atyp.load(.acquire));
        try testing.expectEqualStrings("api.test", srv.lastHost());
        try testing.expectEqual(@as(u16, 443), srv.last_port.load(.acquire));
        const after_len = srv.after_len.load(.acquire);
        try testing.expect(after_len > 5);
        try testing.expectEqualSlices(u8, &.{ 0x16, 0x03 }, srv.after[0..2]);
        try testing.expect(std.mem.find(u8, srv.after[0..after_len], "SECRET") == null);
    }

    // 4. Wrong SOCKS5 credentials fail without leaking password or touching target.
    {
        var srv: socks5.TestSocksServer = try .init(io);
        defer srv.server.deinit(io);
        srv.username = "alice";
        srv.password = "right";
        srv.forward_loopback_port = target_port;
        var g: Io.Group = .init;
        try g.concurrent(io, socks5.TestSocksServer.serve, .{&srv});
        defer g.cancel(io);

        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("HTTP_PROXY", try std.fmt.allocPrint(a, "socks5://alice:wrongpass@127.0.0.1:{d}", .{srv.port()}));
        var hc: HttpClient = undefined;
        hc.init(testing.allocator, io, &env);
        defer hc.deinit();

        var act: Activity = .init(io);
        const cancel: Cancel = .{};
        const outcome = post(&hc, a, .{
            .url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{target_port}),
            .headers = &.{},
            .body = "",
            .handler = .{ .ctx = &act, .func = ignore },
        }, &act, &cancel);
        try testing.expect(outcome == .failed);
        try testing.expectEqual(NetFailure.proxy_auth, outcome.failed.kind);
        try testing.expectEqualStrings("Socks5AuthFailed", outcome.failed.detail);
        try testing.expect(std.mem.find(u8, outcome.failed.detail, "wrongpass") == null);
        try testing.expectEqual(@as(u32, 3), target.hits.load(.monotonic));
    }
}
