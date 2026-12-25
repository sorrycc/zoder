//! WHATWG-aligned HTTP/HTTPS URL parser and normalizer for WebFetch:
//! trims outer ASCII whitespace, normalizes Unicode hostnames via UTS #46
//! punycode (`idna.zig`), percent-decodes host escapes before IDNA, and
//! percent-encodes spaces and non-ASCII bytes in path and query without
//! double-encoding existing escapes.

const std = @import("std");
const idna = @import("idna.zig");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;

pub const Parts = struct {
    /// Lowercase `"http"` or `"https"`.
    scheme: []const u8,
    /// Normalized ASCII/punycode host, lowercase; IPv6 kept with brackets.
    host: []const u8,
    /// Explicit port, or scheme default (80 / 443).
    port: u16,
    explicit_port: bool,
    /// Starts with `'/'`, percent-encoded.
    path: []const u8,
    /// Empty or starts with `'?'`, percent-encoded.
    query: []const u8,

    pub fn secure(p: Parts) bool {
        return std.mem.eql(u8, p.scheme, "https");
    }

    /// Host without IPv6 brackets.
    pub fn hostName(p: Parts) []const u8 {
        return std.mem.trim(u8, p.host, "[]");
    }

    pub fn origin(p: Parts, a: Allocator) Allocator.Error![]const u8 {
        const default: u16 = if (p.secure()) 443 else 80;
        if (p.port == default) return std.fmt.allocPrint(a, "{s}://{s}", .{ p.scheme, p.host });
        return std.fmt.allocPrint(a, "{s}://{s}:{d}", .{ p.scheme, p.host, p.port });
    }

    /// Canonical ASCII URL string without fragment.
    pub fn format(p: Parts, a: Allocator) Allocator.Error![]const u8 {
        const default: u16 = if (p.secure()) 443 else 80;
        if (p.explicit_port and p.port != default) {
            return std.fmt.allocPrint(a, "{s}://{s}:{d}{s}{s}", .{ p.scheme, p.host, p.port, p.path, p.query });
        }
        return std.fmt.allocPrint(a, "{s}://{s}{s}{s}", .{ p.scheme, p.host, p.path, p.query });
    }
};

pub const ParseResult = union(enum) {
    ok: Parts,
    /// Valid RFC 3986 scheme other than `http`/`https` (lowercased, without `:`).
    unsupported_scheme: []const u8,
    invalid,
};

pub fn parse(a: Allocator, raw: []const u8) Allocator.Error!?Parts {
    return switch (try parseDetailed(a, raw)) {
        .ok => |p| p,
        .unsupported_scheme, .invalid => null,
    };
}

/// Parses and normalizes an HTTP/HTTPS URL, distinguishing unsupported schemes
/// from malformed URLs for model validation errors.
pub fn parseDetailed(a: Allocator, raw: []const u8) Allocator.Error!ParseResult {
    const trimmed = util.trimSpace(raw);
    if (trimmed.len == 0) return .invalid;
    for (trimmed) |b| if (b < 0x20 or b == 0x7f) return .invalid;

    const colon = std.mem.findScalar(u8, trimmed, ':') orelse return .invalid;
    const raw_scheme = trimmed[0..colon];
    if (!isValidScheme(raw_scheme)) return .invalid;
    const scheme = try std.ascii.allocLowerString(a, raw_scheme);
    const tls = std.mem.eql(u8, scheme, "https");
    if (!tls and !std.mem.eql(u8, scheme, "http")) {
        // Validate authority shape for `scheme://...` so malformed inputs like
        // `ftp://` or `ftp://ex ample.com/` report Invalid URL instead of
        // Unsupported protocol (matching WHATWG URL).
        const after_colon = trimmed[colon + 1 ..];
        if (std.mem.startsWith(u8, after_colon, "//")) {
            const auth_rest = after_colon[2..];
            const auth_end = std.mem.findAny(u8, auth_rest, "/?#") orelse auth_rest.len;
            const auth = auth_rest[0..auth_end];
            if (auth.len == 0 and !std.mem.eql(u8, scheme, "file")) return .invalid;
            if (std.mem.findScalar(u8, auth, ' ') != null) return .invalid;
        }
        return .{ .unsupported_scheme = scheme };
    }

    if (!std.mem.startsWith(u8, trimmed[colon..], "://")) return .invalid;
    const rest = trimmed[colon + 3 ..];
    const end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..end];
    if (authority.len == 0) return .invalid;
    if (std.mem.findAny(u8, authority, "@\\") != null) return .invalid;

    const host, const port, const explicit_port = if (authority[0] == '[') blk: {
        const close = std.mem.findScalar(u8, authority, ']') orelse return .invalid;
        const inner = authority[1..close];
        if (inner.len == 0 or std.mem.findScalar(u8, inner, '%') != null) return .invalid;
        _ = std.Io.net.IpAddress.parseIp6(inner, 0) catch return .invalid;
        const after = authority[close + 1 ..];
        const parsed_port = parseOptionalPort(after, tls) orelse return .invalid;
        const lower_host = try std.ascii.allocLowerString(a, authority[0 .. close + 1]);
        if (lower_host.len > std.Io.net.HostName.max_len) return .invalid;
        break :blk .{ lower_host, parsed_port.port, parsed_port.explicit };
    } else blk: {
        const port_at = std.mem.findScalar(u8, authority, ':') orelse authority.len;
        if (port_at == 0) return .invalid;
        const after = authority[port_at..];
        const parsed_port = parseOptionalPort(after, tls) orelse return .invalid;
        const decoded = try percentDecodeHost(a, authority[0..port_at]) orelse return .invalid;
        const ascii_host = try idna.toAscii(a, decoded) orelse return .invalid;
        if (ascii_host.len > std.Io.net.HostName.max_len) return .invalid;
        break :blk .{ ascii_host, parsed_port.port, parsed_port.explicit };
    };

    const tail = rest[end..];
    const hash = std.mem.findScalar(u8, tail, '#') orelse tail.len;
    const before_hash = tail[0..hash];
    const question = std.mem.findScalar(u8, before_hash, '?') orelse before_hash.len;
    const raw_path = before_hash[0..question];
    const raw_query = before_hash[question..];

    const norm_path = if (raw_path.len == 0) "/" else try percentEncode(a, raw_path, .path);
    const norm_query = if (raw_query.len == 0)
        ""
    else
        try std.fmt.allocPrint(a, "?{s}", .{try percentEncode(a, raw_query[1..], .query)});

    return .{ .ok = .{
        .scheme = scheme,
        .host = host,
        .port = port,
        .explicit_port = explicit_port,
        .path = norm_path,
        .query = norm_query,
    } };
}

/// Resolves a possibly-relative redirect `location` against `base`, normalizing
/// the result to a canonical ASCII URL.
pub fn resolve(a: Allocator, base_url: []const u8, location_raw: []const u8) Allocator.Error!?[]const u8 {
    const b = try parse(a, base_url) orelse return null;
    const location = util.trimSpace(location_raw);
    if (location.len == 0) return null;
    for (location) |ch| if (ch < 0x20 or ch == 0x7f) return null;

    if (std.mem.find(u8, location, "://")) |at| {
        if (std.mem.findAny(u8, location[0..at], "/?#") == null) {
            const p = try parse(a, location) orelse return null;
            return try p.format(a);
        }
    }
    const origin = try b.origin(a);
    const full = if (std.mem.startsWith(u8, location, "//"))
        try std.fmt.allocPrint(a, "{s}:{s}", .{ b.scheme, location })
    else if (std.mem.startsWith(u8, location, "/"))
        try std.fmt.allocPrint(a, "{s}{s}", .{ origin, location })
    else if (std.mem.startsWith(u8, location, "?"))
        try std.fmt.allocPrint(a, "{s}{s}{s}", .{ origin, b.path, location })
    else if (std.mem.startsWith(u8, location, "#"))
        try std.fmt.allocPrint(a, "{s}{s}{s}", .{ origin, b.path, b.query })
    else
        try std.fmt.allocPrint(a, "{s}{s}/{s}", .{ origin, b.path[0..std.mem.findScalarLast(u8, b.path, '/').?], location });

    const p = try parse(a, full) orelse return null;
    return try p.format(a);
}

fn isValidScheme(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return false;
    }
    return true;
}

fn parseOptionalPort(after: []const u8, tls: bool) ?struct { port: u16, explicit: bool } {
    const default: u16 = if (tls) 443 else 80;
    if (after.len == 0) return .{ .port = default, .explicit = false };
    if (after[0] != ':') return null;
    const text = after[1..];
    if (text.len == 0) return .{ .port = default, .explicit = false };
    const port = std.fmt.parseInt(u16, text, 10) catch return null;
    return .{ .port = port, .explicit = true };
}

/// Percent-decodes `%XX` sequences in a hostname before UTS #46 ToASCII,
/// matching WHATWG URL host parsing. Rejects malformed `%` escapes.
fn percentDecodeHost(a: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.findScalar(u8, raw, '%') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%') {
            if (i + 2 >= raw.len) return null;
            const hi = hexDigit(raw[i + 1]) orelse return null;
            const lo = hexDigit(raw[i + 2]) orelse return null;
            try out.append(a, (hi << 4) | lo);
            i += 3;
        } else {
            try out.append(a, raw[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(a);
}

fn hexDigit(b: u8) ?u8 {
    if (b >= '0' and b <= '9') return b - '0';
    if (b >= 'a' and b <= 'f') return b - 'a' + 10;
    if (b >= 'A' and b <= 'F') return b - 'A' + 10;
    return null;
}

const EncodeKind = enum { path, query };

pub fn percentEncodePath(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return percentEncode(a, s, .path);
}

/// Percent-encodes bytes in the WHATWG path or special-query encode set while
/// preserving existing `%XX` escapes (canonicalizing hex digits to uppercase)
/// and normalizing `\` to `/` in paths.
fn percentEncode(a: Allocator, s: []const u8, kind: EncodeKind) Allocator.Error![]const u8 {
    var needs = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const b = s[i];
        if (kind == .path and b == '\\') {
            needs = true;
            break;
        }
        if (b == '%' and i + 2 < s.len and hexDigit(s[i + 1]) != null and hexDigit(s[i + 2]) != null) {
            if ((s[i + 1] >= 'a' and s[i + 1] <= 'f') or (s[i + 2] >= 'a' and s[i + 2] <= 'f')) {
                needs = true;
                break;
            }
            i += 2;
            continue;
        }
        if (shouldEncode(b, kind)) {
            needs = true;
            break;
        }
    }
    if (!needs) return s;

    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, s.len + 16);
    i = 0;
    while (i < s.len) : (i += 1) {
        const b = s[i];
        if (kind == .path and b == '\\') {
            try out.append(a, '/');
        } else if (b == '%' and i + 2 < s.len and hexDigit(s[i + 1]) != null and hexDigit(s[i + 2]) != null) {
            try out.appendSlice(a, &.{ '%', std.ascii.toUpper(s[i + 1]), std.ascii.toUpper(s[i + 2]) });
            i += 2;
        } else if (shouldEncode(b, kind)) {
            try out.appendSlice(a, &.{ '%', hex[b >> 4], hex[b & 0x0f] });
        } else {
            try out.append(a, b);
        }
    }
    return try out.toOwnedSlice(a);
}

fn shouldEncode(b: u8, kind: EncodeKind) bool {
    if (b <= 0x20 or b >= 0x7f) return true;
    return switch (kind) {
        .path => switch (b) {
            '"', '#', '<', '>', '?', '^', '`', '{', '}' => true,
            else => false,
        },
        .query => switch (b) {
            '"', '#', '\'', '<', '>' => true,
            else => false,
        },
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "web_url: normalizes spaces, non-ASCII path/query, and IDNA hostnames" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "https://example.com/a b?c=d e#frag 1", "example.com", "https://example.com/a%20b?c=d%20e" },
        .{ "https://example.com/文档?q=测试", "example.com", "https://example.com/%E6%96%87%E6%A1%A3?q=%E6%B5%8B%E8%AF%95" },
        .{ "https://例え.jp/路径", "xn--r8jz45g.jp", "https://xn--r8jz45g.jp/%E8%B7%AF%E5%BE%84" },
        .{ "https://MÜLLER.de/a b", "xn--mller-kva.de", "https://xn--mller-kva.de/a%20b" },
        .{ "https://docs.python.org/3/%20a b", "docs.python.org", "https://docs.python.org/3/%20a%20b" },
        .{ " https://example.com/a ", "example.com", "https://example.com/a" },
        .{ "https://127\u{3002}0\u{3002}0\u{3002}1/x", "127.0.0.1", "https://127.0.0.1/x" },
        .{ "https://\u{FF11}\u{FF12}\u{FF17}.\u{FF10}.\u{FF10}.\u{FF11}/", "127.0.0.1", "https://127.0.0.1/" },
        .{ "https://%31%32%37.0.0.1/", "127.0.0.1", "https://127.0.0.1/" },
        .{ "https://%6c%6f%63%61%6c%68%6f%73%74/", "localhost", "https://localhost/" },
        .{ "https://\u{24DB}\u{24DE}\u{24D2}\u{24D0}\u{24DB}\u{24D7}\u{24DE}\u{24E2}\u{24E3}/", "localhost", "https://localhost/" },
        .{ "https://local\u{00AD}host/", "localhost", "https://localhost/" },
        .{ "https://[::1]:8080/a b", "[::1]", "https://[::1]:8080/a%20b" },
        .{ "https://[::ffff:198.18.0.1]/", "[::ffff:198.18.0.1]", "https://[::ffff:198.18.0.1]/" },
        .{ "https://example.com/a\\b^c/%e8%b7%af", "example.com", "https://example.com/a/b%5Ec/%E8%B7%AF" },
    }) |tc| {
        const p = (try parse(a, tc[0])) orelse return error.TestUnexpectedNull;
        try testing.expectEqualStrings(tc[1], p.host);
        try testing.expectEqualStrings(tc[2], try p.format(a));
    }

    // Unsupported schemes vs invalid URLs.
    const ftp = try parseDetailed(a, "FTP://例え.jp/file");
    try testing.expect(ftp == .unsupported_scheme);
    try testing.expectEqualStrings("ftp", ftp.unsupported_scheme);
    try testing.expect((try parseDetailed(a, "ftp://")) == .invalid);
    try testing.expect((try parseDetailed(a, "ftp://ex ample.com/")) == .invalid);

    const long_host = "https://" ++ @as([std.Io.net.HostName.max_len + 1]u8, @splat('a')) ++ ".com/";
    for ([_][]const u8{
        "",
        "not-a-url",
        "https://",
        "https://ex ample.com/",
        "https://a%20b.com/",
        "https://a%2fb.com/",
        "https://a%40b.com/",
        "https://user:pass@example.com/",
        "https://example.com\\@evil.com/",
        "https://example.com/a\nb",
        "https://example.com/a\tb",
        "https://xn--localhost/",
        "https://xn--xn--tda.example/",
        "https://127\u{2024}0\u{2024}0\u{2024}1/",
        "https://[::1/",
        "https://[fe80::1%eth0]/",
        long_host,
    }) |bad| {
        try testing.expect((try parse(a, bad)) == null);
    }

    // Redirect resolution preserves normalization.
    try testing.expectEqualStrings("https://xn--r8jz45g.jp/a%20b?q=%E6%B5%8B%E8%AF%95", (try resolve(a, "https://例え.jp/start", "/a b?q=测试")).?);
    try testing.expectEqualStrings("https://www.xn--r8jz45g.jp/next", (try resolve(a, "https://例え.jp/start", "https://www.例え.jp/next")).?);
    try testing.expectEqualStrings("https://127.0.0.1/secret", (try resolve(a, "https://example.com/", "https://127\u{3002}0\u{3002}0\u{3002}1/secret")).?);
}
