//! WHATWG-aligned HTTP/HTTPS URL parser and normalizer for WebFetch:
//! strips leading/trailing C0/space and embedded ASCII tab/CR/LF, accepts
//! special-scheme slash/backslash forms, normalizes Unicode hostnames via
//! UTS #46 punycode (`idna.zig`), canonicalizes IPv4 and IPv6 host literals,
//! resolves dot segments in paths while preserving empty segments (`//`), and
//! percent-encodes path and query bytes without double-encoding existing escapes.

const std = @import("std");
const idna = @import("idna.zig");
const Allocator = std.mem.Allocator;

pub const ParseOptions = struct {
    /// When true, accept WHATWG userinfo (`user:pass@`) and record whether
    /// username or password is non-empty instead of rejecting `@` as invalid.
    allow_credentials: bool = false,
};

pub const Parts = struct {
    /// Lowercase `"http"` or `"https"`.
    scheme: []const u8,
    /// Normalized ASCII/punycode/IPv4 host or RFC 5952 bracketed IPv6, lowercase.
    host: []const u8,
    /// Explicit port, or scheme default (80 / 443).
    port: u16,
    explicit_port: bool,
    /// Starts with `'/'`, dot-normalized and percent-encoded.
    path: []const u8,
    /// Empty or starts with `'?'`, percent-encoded.
    query: []const u8,
    /// True when parsed with `allow_credentials` and username or password was non-empty.
    has_credentials: bool = false,
    /// True when the preprocessed URL had a non-empty fragment after `#` (matches `url.hash.length > 0`).
    has_fragment: bool = false,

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
    return parseDetailedWithOptions(a, raw, .{});
}

/// Like `parseDetailed`, with options for callers (such as settings validation)
/// that need WHATWG userinfo acceptance while still inspecting credentials/fragments.
pub fn parseDetailedWithOptions(a: Allocator, raw: []const u8, opts: ParseOptions) Allocator.Error!ParseResult {
    const cleaned = try preprocess(a, raw);
    if (cleaned.len == 0) return .invalid;

    const colon = std.mem.findScalar(u8, cleaned, ':') orelse return .invalid;
    const raw_scheme = cleaned[0..colon];
    if (!isValidScheme(raw_scheme)) return .invalid;
    const scheme = try std.ascii.allocLowerString(a, raw_scheme);
    const tls = std.mem.eql(u8, scheme, "https");
    if (!tls and !std.mem.eql(u8, scheme, "http")) {
        if (!try isValidUnsupportedSchemeTail(a, scheme, cleaned[colon + 1 ..])) return .invalid;
        return .{ .unsupported_scheme = scheme };
    }

    // Special schemes consume any number of `/` and `\` after `:`.
    var rest = cleaned[colon + 1 ..];
    while (rest.len > 0 and isSlash(rest[0])) rest = rest[1..];

    const end = std.mem.findAny(u8, rest, "/\\?#") orelse rest.len;
    const authority = rest[0..end];
    if (authority.len == 0) return .invalid;

    var hostport = authority;
    var has_credentials = false;
    if (std.mem.findScalarLast(u8, authority, '@')) |at| {
        if (!opts.allow_credentials) return .invalid;
        const userinfo = authority[0..at];
        if (std.mem.findScalar(u8, userinfo, ':')) |c| {
            has_credentials = c > 0 or c + 1 < userinfo.len;
        } else {
            has_credentials = userinfo.len > 0;
        }
        hostport = authority[at + 1 ..];
        if (hostport.len == 0) return .invalid;
    }

    const host, const port, const explicit_port = if (hostport[0] == '[') blk: {
        const close = std.mem.findScalar(u8, hostport, ']') orelse return .invalid;
        const after = hostport[close + 1 ..];
        const parsed_port = parseOptionalPort(after, tls) orelse return .invalid;
        const canon = try parseHost(a, hostport[0 .. close + 1]) orelse return .invalid;
        break :blk .{ canon, parsed_port.port, parsed_port.explicit };
    } else blk: {
        const port_at = std.mem.findScalar(u8, hostport, ':') orelse hostport.len;
        if (port_at == 0) return .invalid;
        const after = hostport[port_at..];
        const parsed_port = parseOptionalPort(after, tls) orelse return .invalid;
        const canon = try parseHost(a, hostport[0..port_at]) orelse return .invalid;
        break :blk .{ canon, parsed_port.port, parsed_port.explicit };
    };

    const tail = rest[end..];
    const hash = std.mem.findScalar(u8, tail, '#') orelse tail.len;
    const has_fragment = hash < tail.len and hash + 1 < tail.len;
    const before_hash = tail[0..hash];
    const question = std.mem.findScalar(u8, before_hash, '?') orelse before_hash.len;
    const raw_path = before_hash[0..question];
    const raw_query = before_hash[question..];

    const norm_path = try normalizePath(a, raw_path);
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
        .has_credentials = has_credentials,
        .has_fragment = has_fragment,
    } };
}

/// Parses and canonicalizes a WHATWG special-scheme host (bracketed IPv6,
/// IPv4 in hex/octal/short/trailing-dot/fullwidth forms, or UTS #46 domain).
/// Rejects invalid IPv4-like names such as `1.2.3.256` and `foo.1`.
/// Safe with both arena and general-purpose allocators (owns returned slice
/// unless it aliases `raw`).
pub fn parseHost(a: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (raw.len == 0) return null;
    if (raw[0] == '[') {
        if (raw.len < 3 or raw[raw.len - 1] != ']') return null;
        const pieces = parseIpv6(raw[1 .. raw.len - 1]) orelse return null;
        return try formatIpv6(a, pieces);
    }

    const decoded = try percentDecodeHost(a, raw) orelse return null;
    const decoded_owned = decoded.ptr != raw.ptr;
    var keep_decoded = false;
    defer if (decoded_owned and !keep_decoded) a.free(decoded);

    const ascii_host = try idna.toAscii(a, decoded) orelse return null;
    const ascii_owned = ascii_host.ptr != decoded.ptr;
    var keep_ascii = false;
    defer if (ascii_owned and !keep_ascii) a.free(ascii_host);

    if (endsInANumber(ascii_host)) {
        const ipv4 = parseIpv4(ascii_host) orelse return null;
        return try std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{
            (ipv4 >> 24) & 0xff,
            (ipv4 >> 16) & 0xff,
            (ipv4 >> 8) & 0xff,
            ipv4 & 0xff,
        });
    }
    if (ascii_host.len > std.Io.net.HostName.max_len) return null;
    if (ascii_owned) {
        keep_ascii = true;
    } else if (decoded_owned) {
        keep_decoded = true;
    }
    return ascii_host;
}

/// Resolves a possibly-relative redirect `location` against `base_url` per
/// WHATWG special-scheme URL resolution, returning a canonical ASCII URL.
pub fn resolve(a: Allocator, base_url: []const u8, location_raw: []const u8) Allocator.Error!?[]const u8 {
    const b = try parse(a, base_url) orelse return null;
    const location = try preprocess(a, location_raw);
    if (location.len == 0) return null;

    if (findSchemeColon(location)) |colon| {
        const loc_scheme = try std.ascii.allocLowerString(a, location[0..colon]);
        if (!std.mem.eql(u8, loc_scheme, b.scheme)) {
            const p = try parse(a, location) orelse return null;
            return try p.format(a);
        }
        const after = location[colon + 1 ..];
        if (after.len >= 2 and isSlash(after[0]) and isSlash(after[1])) {
            const p = try parse(a, location) orelse return null;
            return try p.format(a);
        }
        return try resolveRelative(a, b, after);
    }

    return try resolveRelative(a, b, location);
}

fn resolveRelative(a: Allocator, b: Parts, ref: []const u8) Allocator.Error!?[]const u8 {
    if (ref.len == 0) return try b.format(a);
    const origin = try b.origin(a);
    const full = if (ref.len >= 2 and isSlash(ref[0]) and isSlash(ref[1]))
        try std.fmt.allocPrint(a, "{s}:{s}", .{ b.scheme, ref })
    else if (isSlash(ref[0]))
        try std.fmt.allocPrint(a, "{s}{s}", .{ origin, ref })
    else if (ref[0] == '?')
        try std.fmt.allocPrint(a, "{s}{s}{s}", .{ origin, b.path, ref })
    else if (ref[0] == '#')
        return try b.format(a)
    else blk: {
        const slash = std.mem.findScalarLast(u8, b.path, '/') orelse 0;
        break :blk try std.fmt.allocPrint(a, "{s}{s}/{s}", .{ origin, b.path[0..slash], ref });
    };
    const p = try parse(a, full) orelse return null;
    return try p.format(a);
}

/// WHATWG URL preprocessing: trims leading/trailing C0 controls and ASCII
/// space (`<= 0x20`), then removes all ASCII tab, LF, and CR anywhere inside.
fn preprocess(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var start: usize = 0;
    while (start < raw.len and raw[start] <= 0x20) start += 1;
    var end: usize = raw.len;
    while (end > start and raw[end - 1] <= 0x20) end -= 1;
    const trimmed = raw[start..end];

    if (std.mem.findAny(u8, trimmed, "\t\n\r") == null) return trimmed;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, trimmed.len);
    for (trimmed) |b| {
        if (b != '\t' and b != '\n' and b != '\r') try out.append(a, b);
    }
    return try out.toOwnedSlice(a);
}

fn isSlash(b: u8) bool {
    return b == '/' or b == '\\';
}

fn findSchemeColon(s: []const u8) ?usize {
    const colon = std.mem.findScalar(u8, s, ':') orelse return null;
    if (std.mem.findAny(u8, s[0..colon], "/\\?#") != null) return null;
    if (!isValidScheme(s[0..colon])) return null;
    return colon;
}

fn isValidScheme(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return false;
    }
    return true;
}

/// Validates authority shape for non-http(s) schemes so malformed inputs like
/// `ftp://`, `ftp://1.2.3.256/`, `ws://[::1/`, or `custom://a[b/` report
/// Invalid URL instead of Unsupported protocol (matching WHATWG URL).
fn isValidUnsupportedSchemeTail(a: Allocator, scheme: []const u8, after_colon: []const u8) Allocator.Error!bool {
    const is_special = std.mem.eql(u8, scheme, "ftp") or
        std.mem.eql(u8, scheme, "ws") or
        std.mem.eql(u8, scheme, "wss") or
        std.mem.eql(u8, scheme, "file");
    if (is_special) {
        if (std.mem.eql(u8, scheme, "file")) {
            if (after_colon.len < 2 or !isSlash(after_colon[0]) or !isSlash(after_colon[1])) return true;
            const rest = after_colon[2..];
            if (rest.len == 0 or isSlash(rest[0]) or rest[0] == '?' or rest[0] == '#') return true;
            const host_end = std.mem.findAny(u8, rest, "/\\?#") orelse rest.len;
            const host = rest[0..host_end];
            if (host.len == 2 and std.ascii.isAlphabetic(host[0]) and (host[1] == ':' or host[1] == '|')) return true;
            const parsed_host = try parseHost(a, host) orelse return false;
            if (parsed_host.ptr != host.ptr) a.free(parsed_host);
            return true;
        }
        var rest = after_colon;
        while (rest.len > 0 and isSlash(rest[0])) rest = rest[1..];
        const auth_end = std.mem.findAny(u8, rest, "/\\?#") orelse rest.len;
        const auth = rest[0..auth_end];
        if (auth.len == 0) return false;
        const hostport = if (std.mem.findScalarLast(u8, auth, '@')) |at| auth[at + 1 ..] else auth;
        if (hostport.len == 0) return false;
        if (hostport[0] == '[') {
            const close = std.mem.findScalar(u8, hostport, ']') orelse return false;
            if (parseOptionalPort(hostport[close + 1 ..], false) == null) return false;
            return parseIpv6(hostport[1..close]) != null;
        }
        const port_at = std.mem.findScalar(u8, hostport, ':') orelse hostport.len;
        if (port_at == 0) return false;
        if (parseOptionalPort(hostport[port_at..], false) == null) return false;
        const parsed_host = try parseHost(a, hostport[0..port_at]) orelse return false;
        if (parsed_host.ptr != hostport[0..port_at].ptr) a.free(parsed_host);
        return true;
    }
    if (std.mem.startsWith(u8, after_colon, "//")) {
        const auth_rest = after_colon[2..];
        const auth_end = std.mem.findAny(u8, auth_rest, "/?#") orelse auth_rest.len;
        const auth = auth_rest[0..auth_end];
        const at_idx = std.mem.findScalarLast(u8, auth, '@');
        const hostport = if (at_idx) |at| auth[at + 1 ..] else auth;
        if (hostport.len == 0) return at_idx == null;
        if (hostport[0] == '[') {
            const close = std.mem.findScalar(u8, hostport, ']') orelse return false;
            if (parseOptionalPort(hostport[close + 1 ..], false) == null) return false;
            return parseIpv6(hostport[1..close]) != null;
        }
        const port_at = std.mem.findScalar(u8, hostport, ':') orelse hostport.len;
        if (port_at == 0) return false;
        if (parseOptionalPort(hostport[port_at..], false) == null) return false;
        for (hostport[0..port_at]) |b| {
            if (isForbiddenOpaqueHostByte(b)) return false;
        }
    }
    return true;
}

fn isForbiddenOpaqueHostByte(b: u8) bool {
    if (b <= 0x20 or b == 0x7f) return true;
    return switch (b) {
        '#', '/', ':', '<', '>', '?', '@', '[', '\\', ']', '^', '|' => true,
        else => false,
    };
}

fn parseOptionalPort(after: []const u8, tls: bool) ?struct { port: u16, explicit: bool } {
    const default: u16 = if (tls) 443 else 80;
    if (after.len == 0) return .{ .port = default, .explicit = false };
    if (after[0] != ':') return null;
    const text = after[1..];
    if (text.len == 0) return .{ .port = default, .explicit = false };
    var val: u32 = 0;
    for (text) |b| {
        if (b < '0' or b > '9') return null;
        val = val * 10 + (b - '0');
        if (val > 65535) return null;
    }
    const port: u16 = @intCast(val);
    return .{ .port = port, .explicit = port != default };
}

// ---- WHATWG IPv4 & IPv6 host parsers/serializers ----------------------------

/// WHATWG URL Standard §3.5.3 "ends in a number checker".
fn endsInANumber(input: []const u8) bool {
    if (input.len == 0) return false;
    const trimmed = if (input[input.len - 1] == '.') input[0 .. input.len - 1] else input;
    if (trimmed.len == 0) return false;
    const last = if (std.mem.findScalarLast(u8, trimmed, '.')) |dot| trimmed[dot + 1 ..] else trimmed;
    if (last.len == 0) return false;

    var all_digits = true;
    for (last) |b| {
        if (b < '0' or b > '9') {
            all_digits = false;
            break;
        }
    }
    if (all_digits) return true;

    if (last.len >= 2 and last[0] == '0' and (last[1] == 'x' or last[1] == 'X')) {
        for (last[2..]) |b| {
            if (hexDigit(b) == null) return false;
        }
        return true;
    }
    return false;
}

/// WHATWG URL Standard §3.5.4 IPv4 parser.
fn parseIpv4(input: []const u8) ?u32 {
    const trimmed = if (input.len > 1 and input[input.len - 1] == '.') input[0 .. input.len - 1] else input;
    var nums: [4]u64 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, trimmed, '.');
    while (it.next()) |part| {
        if (part.len == 0 or count >= 4) return null;
        nums[count] = parseIpv4Number(part) orelse return null;
        count += 1;
    }
    if (count == 0) return null;
    for (nums[0 .. count - 1]) |n| {
        if (n >= 256) return null;
    }
    const last_limit: u64 = switch (count) {
        1 => @as(u64, 1) << 32,
        2 => @as(u64, 1) << 24,
        3 => @as(u64, 1) << 16,
        4 => @as(u64, 1) << 8,
        else => unreachable,
    };
    if (nums[count - 1] >= last_limit) return null;

    var ipv4: u64 = nums[count - 1];
    for (nums[0 .. count - 1], 0..) |n, idx| {
        const shift: u6 = @intCast(8 * (3 - idx));
        ipv4 += n << shift;
    }
    return @intCast(ipv4);
}

fn parseIpv4Number(part: []const u8) ?u64 {
    if (part.len == 0) return null;
    var radix: u64 = 10;
    var digits = part;
    if (part.len >= 2 and part[0] == '0' and (part[1] == 'x' or part[1] == 'X')) {
        radix = 16;
        digits = part[2..];
        if (digits.len == 0) return 0;
    } else if (part.len >= 2 and part[0] == '0') {
        radix = 8;
        digits = part[1..];
    }

    var val: u64 = 0;
    for (digits) |b| {
        const d: u64 = switch (radix) {
            8 => if (b >= '0' and b <= '7') b - '0' else return null,
            10 => if (b >= '0' and b <= '9') b - '0' else return null,
            16 => hexDigit(b) orelse return null,
            else => unreachable,
        };
        val = val * radix + d;
        if (val > 0xffff_ffff) return null;
    }
    return val;
}

/// WHATWG URL Standard §3.5.5 IPv6 parser.
fn parseIpv6(input: []const u8) ?[8]u16 {
    var address: [8]u16 = @splat(0);
    var piece_idx: usize = 0;
    var compress: ?usize = null;
    var i: usize = 0;

    if (input.len == 0) return null;
    if (input[0] == ':') {
        if (input.len < 2 or input[1] != ':') return null;
        i = 2;
        piece_idx = 1;
        compress = 1;
    }

    while (i < input.len) {
        if (piece_idx == 8) return null;
        if (input[i] == ':') {
            if (compress != null) return null;
            i += 1;
            piece_idx += 1;
            compress = piece_idx;
            continue;
        }

        var value: u16 = 0;
        var digits: usize = 0;
        while (digits < 4 and i < input.len) {
            const d = hexDigit(input[i]) orelse break;
            value = value * 16 + d;
            i += 1;
            digits += 1;
        }

        if (i < input.len and input[i] == '.') {
            if (digits == 0) return null;
            i -= digits;
            if (piece_idx > 6) return null;
            var numbers_seen: usize = 0;
            while (i < input.len) {
                var ipv4_piece: ?u16 = null;
                if (numbers_seen > 0) {
                    if (input[i] == '.' and numbers_seen < 4) {
                        i += 1;
                    } else return null;
                }
                if (i >= input.len or input[i] < '0' or input[i] > '9') return null;
                while (i < input.len and input[i] >= '0' and input[i] <= '9') {
                    const num: u16 = input[i] - '0';
                    if (ipv4_piece == null) {
                        ipv4_piece = num;
                    } else if (ipv4_piece.? == 0) {
                        return null; // leading zero forbidden in IPv4-in-IPv6
                    } else {
                        ipv4_piece = ipv4_piece.? * 10 + num;
                    }
                    if (ipv4_piece.? > 255) return null;
                    i += 1;
                }
                address[piece_idx] = address[piece_idx] * 256 + ipv4_piece.?;
                numbers_seen += 1;
                if (numbers_seen == 2 or numbers_seen == 4) piece_idx += 1;
            }
            if (numbers_seen != 4) return null;
            break;
        } else if (i < input.len and input[i] == ':') {
            i += 1;
            if (i == input.len) return null;
        } else if (i < input.len) {
            return null;
        }

        address[piece_idx] = value;
        piece_idx += 1;
    }

    if (compress) |c| {
        var swaps = piece_idx - c;
        piece_idx = 7;
        while (piece_idx != 0 and swaps > 0) {
            const tmp = address[piece_idx];
            address[piece_idx] = address[c + swaps - 1];
            address[c + swaps - 1] = tmp;
            piece_idx -= 1;
            swaps -= 1;
        }
    } else if (piece_idx != 8) {
        return null;
    }
    return address;
}

/// WHATWG URL Standard §3.6 IPv6 serializer (RFC 5952 compressed lowercase hex,
/// wrapped in `[...]`).
fn formatIpv6(a: Allocator, address: [8]u16) Allocator.Error![]const u8 {
    var best_start: usize = 8;
    var best_len: usize = 0;
    var i: usize = 0;
    while (i < 8) {
        if (address[i] != 0) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < 8 and address[i] == 0) i += 1;
        const run = i - start;
        if (run >= 2 and run > best_len) {
            best_start = start;
            best_len = run;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '[');
    i = 0;
    while (i < 8) {
        if (best_len >= 2 and i == best_start) {
            try out.appendSlice(a, "::");
            i += best_len;
        } else {
            if (out.items.len > 1 and out.items[out.items.len - 1] != ':') try out.append(a, ':');
            try out.print(a, "{x}", .{address[i]});
            i += 1;
        }
    }
    try out.append(a, ']');
    return try out.toOwnedSlice(a);
}

/// Percent-decodes `%XX` sequences in a hostname before UTS #46 ToASCII,
/// matching WHATWG URL host parsing. Rejects malformed `%` escapes.
fn percentDecodeHost(a: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.findScalar(u8, raw, '%') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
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

/// Normalizes a WHATWG special-scheme path: strips at most one leading slash
/// (preserving empty segments such as `//QwenLM/x`), converts `\` to `/`,
/// resolves `.` and `..` segments (including `%2e`/`%2E`), and percent-encodes
/// path bytes. Always returns an allocated slice (or static `"/"` when empty).
pub fn normalizePath(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (raw.len == 0) return try a.dupe(u8, "/");
    const body = if (isSlash(raw[0])) raw[1..] else raw;
    const Seg = struct { text: []const u8, owned: bool };
    var parts: std.ArrayList(Seg) = .empty;
    defer {
        for (parts.items) |p| if (p.owned) a.free(p.text);
        parts.deinit(a);
    }

    var it = std.mem.splitAny(u8, body, "/\\");
    while (it.next()) |seg| {
        const is_last = it.peek() == null;
        const dots = dotCount(seg);
        if (dots == 2) {
            if (parts.pop()) |popped| if (popped.owned) a.free(popped.text);
            if (is_last) try parts.append(a, .{ .text = "", .owned = false });
        } else if (dots == 1) {
            if (is_last) try parts.append(a, .{ .text = "", .owned = false });
        } else {
            const enc = try percentEncode(a, seg, .path);
            const owned = enc.ptr != seg.ptr;
            errdefer if (owned) a.free(enc);
            try parts.append(a, .{ .text = enc, .owned = owned });
        }
    }
    if (parts.items.len == 0) return try a.dupe(u8, "/");
    var total: usize = 1;
    for (parts.items, 0..) |p, idx| {
        if (idx > 0) total += 1;
        total += p.text.len;
    }
    const out = try a.alloc(u8, total);
    out[0] = '/';
    var pos: usize = 1;
    for (parts.items, 0..) |p, idx| {
        if (idx > 0) {
            out[pos] = '/';
            pos += 1;
        }
        @memcpy(out[pos .. pos + p.text.len], p.text);
        pos += p.text.len;
    }
    return out;
}

fn dotCount(name: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < name.len) : (n += 1) {
        if (name[i] == '.') {
            i += 1;
        } else if (std.ascii.startsWithIgnoreCase(name[i..], "%2e")) {
            i += 3;
        } else return 0;
    }
    return if (n <= 2) n else 0;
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
        .{ "https://[::ffff:198.18.0.1]/", "[::ffff:c612:1]", "https://[::ffff:c612:1]/" },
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

    // allow_credentials option distinguishes credentials/fragments without relaxing WebFetch defaults.
    try testing.expect((try parseDetailed(a, "https://user:pass@example.com/")) == .invalid);
    const with_creds = (try parseDetailedWithOptions(a, "https://user:pass@example.com/#frag", .{ .allow_credentials = true })).ok;
    try testing.expect(with_creds.has_credentials and with_creds.has_fragment);
    try testing.expectEqualStrings("example.com", with_creds.host);
    const empty_creds = (try parseDetailedWithOptions(a, "https://:@example.com/#", .{ .allow_credentials = true })).ok;
    try testing.expect(!empty_creds.has_credentials and !empty_creds.has_fragment);
    try testing.expect((try parseDetailedWithOptions(a, "https://user:pass@a b/", .{ .allow_credentials = true })) == .invalid);
    for ([_][]const u8{
        "file://a b/c",
        "file://example.com:80/a",
        "file://user@localhost/a",
        "file://[::1/",
        "custom://user@/",
        "custom://@/",
        "custom://:80/",
        "custom://:/",
    }) |bad_non_http| {
        try testing.expect((try parseDetailed(a, bad_non_http)) == .invalid);
    }
    for ([_][]const u8{
        "file:///",
        "file://localhost/etc/hosts",
        "file://C:/a",
        "custom://",
        "custom://host:/",
    }) |ok_non_http| {
        try testing.expect((try parseDetailed(a, ok_non_http)) == .unsupported_scheme);
    }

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
        "https://ex\x00ample.com/",
        "https://ex\x7fample.com/",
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

test "web_url: canonical IPv4/IPv6, RTL IDN, double-slash paths, and WHATWG slashes/tabs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        // Canonical IPv4
        .{ "https://0x8.0x8.0x8.0x8/", "8.8.8.8", "https://8.8.8.8/" },
        .{ "https://8.8.2056/", "8.8.8.8", "https://8.8.8.8/" },
        .{ "https://010.010.010.010/", "8.8.8.8", "https://8.8.8.8/" },
        .{ "https://8.8.8.8./", "8.8.8.8", "https://8.8.8.8/" },
        .{ "https://134744072/", "8.8.8.8", "https://8.8.8.8/" },
        .{ "https://\u{FF18}.\u{FF18}.\u{FF18}.\u{FF18}/", "8.8.8.8", "https://8.8.8.8/" },
        .{ "https://\u{FF10}\u{FF58}\u{FF18}.\u{FF18}.\u{FF18}.\u{FF18}/", "8.8.8.8", "https://8.8.8.8/" },
        .{ "https://0x/", "0.0.0.0", "https://0.0.0.0/" },
        // Canonical IPv6
        .{ "https://[2001:0db8:0000:0000:0000:ff00:0042:8329]/", "[2001:db8::ff00:42:8329]", "https://[2001:db8::ff00:42:8329]/" },
        .{ "https://[0:0:0:0:0:0:0:1]/", "[::1]", "https://[::1]/" },
        .{ "https://[::ffff:198.18.0.1]/", "[::ffff:c612:1]", "https://[::ffff:c612:1]/" },
        // RTL & joiner IDN
        .{ "https://ישראל.com/", "xn--4dbrk0ce.com", "https://xn--4dbrk0ce.com/" },
        .{ "https://xn--4dbrk0ce.com/", "xn--4dbrk0ce.com", "https://xn--4dbrk0ce.com/" },
        .{ "https://مثال.إختبار/", "xn--mgbh0fb.xn--kgbechtv", "https://xn--mgbh0fb.xn--kgbechtv/" },
        .{ "https://ب\u{200C}ب.com/", "xn--ngba799q.com", "https://xn--ngba799q.com/" },
        .{ "https://\u{0D9A}\u{0DCA}\u{200D}\u{0DBB}.com/", "xn--3zc0eybz95j.com", "https://xn--3zc0eybz95j.com/" },
        // Double slash preserved & dot segments resolved
        .{ "https://github.com//QwenLM/x", "github.com", "https://github.com//QwenLM/x" },
        .{ "https://github.com//a/../QwenLM/x", "github.com", "https://github.com//QwenLM/x" },
        .{ "https://github.com/a/../QwenLM/x", "github.com", "https://github.com/QwenLM/x" },
        .{ "https://github.com/QwenLM/%2e%2e/Other", "github.com", "https://github.com/Other" },
        // Special-scheme slashes, backslashes, and tab/CR/LF removal
        .{ "https:docs.python.org/", "docs.python.org", "https://docs.python.org/" },
        .{ "https:\\\\docs.python.org\\a", "docs.python.org", "https://docs.python.org/a" },
        .{ "https:\\docs.python.org\\a", "docs.python.org", "https://docs.python.org/a" },
        .{ "https://docs.\tpython.org/3/", "docs.python.org", "https://docs.python.org/3/" },
        .{ "https://docs.\npython.org/a\rb", "docs.python.org", "https://docs.python.org/ab" },
        .{ "https://example.com\\@evil.com/", "example.com", "https://example.com/@evil.com/" },
    }) |tc| {
        const p = (try parse(a, tc[0])) orelse return error.TestUnexpectedNull;
        try testing.expectEqualStrings(tc[1], p.host);
        try testing.expectEqualStrings(tc[2], try p.format(a));
    }

    // Invalid IPv4-like and IPv6-like hosts rejected like WHATWG new URL.
    for ([_][]const u8{
        "https://1.2.3.256/",
        "https://foo.1/",
        "https://foo.0x1/",
        "https://foo.01/",
        "https://foo.09/",
        "https://08.0.0.1/",
        "https://1.2.3.4.5/",
        "https://1..2/",
        "https://4294967296/",
        "https://[::01.2.3.4]/",
        "https://[1::2::3]/",
        "https://aישראל.com/",
        "https://docs\u{200C}.python.org/",
    }) |bad| {
        try testing.expect((try parse(a, bad)) == null);
    }

    // Redirect resolution with WHATWG slashes, backslashes, tabs, and IPv4.
    try testing.expectEqualStrings("https://8.8.8.8/p", (try resolve(a, "https://example.com/a/b", "https://0x8.0x8.0x8.0x8/p")).?);
    try testing.expectEqualStrings("https://other.com/p", (try resolve(a, "https://example.com/a/b", "\\\\other.com\\p")).?);
    try testing.expectEqualStrings("https://example.com/root", (try resolve(a, "https://example.com/a/b", "\\root")).?);
    try testing.expectEqualStrings("https://example.com/c", (try resolve(a, "https://example.com/a/b", "../c")).?);
    try testing.expectEqualStrings("https://docs.python.org/3/", (try resolve(a, "https://example.com/", "https://docs.\tpython.org/3/")).?);

    // Malformed unsupported-scheme authorities report `.invalid` like WHATWG new URL.
    for ([_][]const u8{
        "ftp://1.2.3.256/",
        "ftp://foo.1/",
        "ftp://a%20b.com/",
        "ws://[::1/",
        "custom://a[b/",
        "custom://example.com:99999/",
    }) |bad| {
        try testing.expect((try parseDetailed(a, bad)) == .invalid);
    }
    try testing.expect((try parseDetailed(a, "ftp://user:pass@example.com:21/")) == .unsupported_scheme);
    try testing.expect((try parseDetailed(a, "custom://a%20b.com/")) == .unsupported_scheme);

    // Public helpers `parseHost` and `normalizePath` must not leak under a GPA.
    const gpa = testing.allocator;
    const h1 = (try parseHost(gpa, "%30%78%38.%38.%38.%38")).?;
    defer gpa.free(h1);
    try testing.expectEqualStrings("8.8.8.8", h1);
    try testing.expect((try parseHost(gpa, "%31.2.3.256")) == null);
    const p1 = try normalizePath(gpa, "//a b/../QwenLM/路径");
    defer gpa.free(p1);
    try testing.expectEqualStrings("//QwenLM/%E8%B7%AF%E5%BE%84", p1);
}
