//! What MCP and OAuth need to know about URLs. Pure.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Parts = struct {
    /// Lower case.
    scheme: []const u8,
    /// Lower case, IPv6 addresses with brackets.
    host: []const u8,
    /// The default of the scheme when none is written.
    port: u16,
    explicit_port: bool,
    /// Starts with `/`; `/` when there is none.
    path: []const u8,
    /// With `?`, or empty.
    query: []const u8,

    pub fn secure(p: Parts) bool {
        return std.mem.eql(u8, p.scheme, "https");
    }

    /// Without brackets.
    pub fn hostName(p: Parts) []const u8 {
        return std.mem.trim(u8, p.host, "[]");
    }

    pub fn origin(p: Parts, a: Allocator) Allocator.Error![]const u8 {
        const default: u16 = if (p.secure()) 443 else 80;
        if (p.port == default) return std.fmt.allocPrint(a, "{s}://{s}", .{ p.scheme, p.host });
        return std.fmt.allocPrint(a, "{s}://{s}:{d}", .{ p.scheme, p.host, p.port });
    }

    pub fn sameOrigin(p: Parts, q: Parts) bool {
        return p.port == q.port and std.mem.eql(u8, p.scheme, q.scheme) and std.mem.eql(u8, p.host, q.host);
    }
};

/// null for anything but http and https, and for URLs with user names or
/// control characters, which only serve to deceive.
pub fn parse(a: Allocator, url: []const u8) Allocator.Error!?Parts {
    for (url) |ch| if (ch <= ' ' or ch == 0x7f or ch == '\\') return null;
    const colon = std.mem.find(u8, url, "://") orelse return null;
    const scheme = try std.ascii.allocLowerString(a, url[0..colon]);
    const tls = std.mem.eql(u8, scheme, "https");
    if (!tls and !std.mem.eql(u8, scheme, "http")) return null;
    const rest = url[colon + 3 ..];
    const end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..end];
    if (std.mem.findScalar(u8, authority, '@') != null) return null;
    const bracket = if (authority.len > 0 and authority[0] == '[') std.mem.findScalar(u8, authority, ']') orelse return null else 0;
    const port_at = std.mem.findScalarPos(u8, authority, bracket, ':') orelse authority.len;
    if (port_at == 0 or (bracket > 0 and port_at != authority.len and port_at != bracket + 1)) return null;
    const port_text = if (port_at < authority.len) authority[port_at + 1 ..] else "";
    const port = if (port_text.len == 0) @as(u16, if (tls) 443 else 80) else std.fmt.parseInt(u16, port_text, 10) catch return null;
    const tail = rest[end..];
    const hash = std.mem.findScalar(u8, tail, '#') orelse tail.len;
    const question = std.mem.findScalar(u8, tail[0..hash], '?') orelse hash;
    return .{
        .scheme = scheme,
        .host = try std.ascii.allocLowerString(a, authority[0..port_at]),
        .port = port,
        .explicit_port = port_text.len > 0,
        .path = if (question == 0) "/" else tail[0..question],
        .query = tail[question..hash],
    };
}

/// The absolute form of `location`, seen from `base`; null when it is not a
/// usable URL.
pub fn resolve(a: Allocator, base: []const u8, location: []const u8) Allocator.Error!?[]const u8 {
    const b = try parse(a, base) orelse return null;
    if (std.mem.find(u8, location, "://")) |at| if (std.mem.findAny(u8, location[0..at], "/?#") == null)
        return if (try parse(a, location) != null) location else null;
    const origin = try b.origin(a);
    const full = if (std.mem.startsWith(u8, location, "//"))
        try std.fmt.allocPrint(a, "{s}:{s}", .{ b.scheme, location })
    else if (std.mem.startsWith(u8, location, "/"))
        try std.fmt.allocPrint(a, "{s}{s}", .{ origin, location })
    else if (std.mem.startsWith(u8, location, "?"))
        try std.fmt.allocPrint(a, "{s}{s}{s}", .{ origin, b.path, location })
    else
        try std.fmt.allocPrint(a, "{s}{s}/{s}", .{ origin, b.path[0..std.mem.findScalarLast(u8, b.path, '/').?], location });
    return if (try parse(a, full) != null) full else null;
}

test "mcp url" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parse(a, "HTTPS://Example.com:443/a/b?c=d#e")).?;
    try t.expectEqualStrings("https://example.com", try p.origin(a));
    try t.expectEqualStrings("/a/b", p.path);
    try t.expectEqualStrings("?c=d", p.query);
    const six = (try parse(a, "http://[::1]:8080")).?;
    try t.expectEqualStrings("::1", six.hostName());
    try t.expect(six.port == 8080 and !six.sameOrigin(p));
    for ([_][]const u8{ "ftp://x/", "http://u:p@x/", "http://x\\@y/", "http://", "x", "http://x:99999/", "http://a b/", "http://[::1/" }) |u| try t.expect(try parse(a, u) == null);
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "/m?s=1", "https://example.com/m?s=1" },                              .{ "m", "https://example.com/a/m" },    .{ "//other/x", "https://other/x" },
        .{ "http://other/x", "http://other/x" },                                 .{ "?q", "https://example.com/a/b?q" }, .{ "ftp://x/", null },
        .{ "javascript:alert(1)", "https://example.com/a/javascript:alert(1)" },
    }) |x| {
        const got = try resolve(a, "https://example.com/a/b", x[0]);
        if (x[1]) |want| try t.expectEqualStrings(want, got.?) else try t.expect(got == null);
    }
}
