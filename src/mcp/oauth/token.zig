//! Requests to the token endpoint, and what a browser needs to start one.
//! Parts copied from oi dafb92a, MIT (see THIRD_PARTY_NOTICES.md).

const std = @import("std");
const json = @import("../../base/json.zig");
const util = @import("../../base/util.zig");
const url_mod = @import("../url.zig");
const discovery = @import("discovery.zig");
const net = @import("net.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Client = struct {
    id: []const u8,
    secret: []const u8 = "",
    /// Send the secret as basic authentication.
    basic: bool = false,
};

pub const Tokens = struct {
    access_token: []const u8,
    refresh_token: []const u8 = "",
    token_type: []const u8 = "Bearer",
    /// "" when the server says nothing, which means: as asked.
    scope: []const u8 = "",
    /// Milliseconds since 1970; 0 when it is not known.
    expires_at: i64 = 0,
};

pub const Answer = union(enum) {
    ok: Tokens,
    /// The server says that these credentials are of no use any more.
    dead: []const u8,
    /// Something that may work another time.
    failed: []const u8,
    canceled,
};

/// `pairs` say what is wanted. Sent once: a code works only once, and a
/// refresh token may have been replaced by a request whose answer got lost.
pub fn request(n: *const net.Net, a: Allocator, url: []const u8, client: Client, pairs: []const [2][]const u8) Allocator.Error!Answer {
    var all: std.ArrayList([2][]const u8) = .empty;
    try all.appendSlice(a, pairs);
    var authorization: ?[]const u8 = null;
    if (client.basic and client.secret.len > 0) {
        // RFC 6749 §2.3.1: both parts are encoded like a form first.
        var raw: std.ArrayList(u8) = .empty;
        try net.escape(a, &raw, client.id);
        try raw.append(a, ':');
        try net.escape(a, &raw, client.secret);
        const buf = try a.alloc(u8, std.base64.standard.Encoder.calcSize(raw.items.len));
        authorization = try std.fmt.allocPrint(a, "Basic {s}", .{std.base64.standard.Encoder.encode(buf, raw.items)});
    } else try all.appendSlice(a, &.{ .{ "client_id", client.id }, .{ "client_secret", client.secret } });
    const r = switch (try net.post(n, a, url, "application/x-www-form-urlencoded", try net.form(a, all.items), authorization)) {
        .ok => |r| r,
        .failed, .proxy_error => |why| return .{ .failed = why },
        .canceled => return .canceled,
    };
    const now = Io.Clock.real.now(n.http.io).toMilliseconds();
    const v = try parse(a, r.body);
    if (!r.head.ok()) {
        const text = try std.fmt.allocPrint(a, "the token endpoint answered with HTTP {d}{s}", .{ r.head.status, try discovery.errorCode(a, v) });
        const code = json.str(v, "error");
        const dead = r.head.status >= 400 and r.head.status < 500 and r.head.status != 429 and for ([_][]const u8{ "invalid_grant", "invalid_client", "unauthorized_client" }) |x| {
            if (std.mem.eql(u8, code, x)) break true;
        } else false;
        return if (dead) .{ .dead = text } else .{ .failed = text };
    }
    return read(v, now);
}

/// JSON, or a form as some servers send.
fn parse(a: Allocator, body: []const u8) Allocator.Error!json.Value {
    if (net.object(a, body)) |v| return v;
    var out = json.emptyObject();
    for ([_][]const u8{ "access_token", "refresh_token", "token_type", "expires_in", "scope", "error" }) |k| {
        if (try net.queryValue(a, util.trimSpace(body), k)) |v| try json.put(a, &out, k, .{ .string = v });
    }
    return out;
}

fn read(v: json.Value, now_ms: i64) Answer {
    const access = json.str(v, "access_token");
    if (access.len == 0) return .{ .failed = "the token endpoint returned no access token" };
    const kind = json.str(v, "token_type");
    if (kind.len > 0 and !std.ascii.eqlIgnoreCase(kind, "bearer")) return .{ .failed = "the token endpoint returned a token of an unknown type" };
    const seconds: f64 = switch (json.get(v, "expires_in") orelse .null) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
    return .{ .ok = .{
        .access_token = access,
        .refresh_token = json.str(v, "refresh_token"),
        .scope = json.str(v, "scope"),
        .expires_at = if (seconds > 0) now_ms +| std.math.lossyCast(i64, seconds * 1000) else 0,
    } };
}

// ---- the start of a sign-in -------------------------------------------------

/// Random text for `state` (32 bytes) and PKCE verifiers (64 bytes).
pub fn random(a: Allocator, io: Io, comptime bytes: usize) Allocator.Error![]const u8 {
    var raw: [bytes]u8 = undefined;
    io.random(&raw);
    const e = std.base64.url_safe_no_pad.Encoder;
    return e.encode(try a.alloc(u8, e.calcSize(bytes)), &raw);
}

/// base64url(SHA-256(verifier)), RFC 7636 §4.2.
pub fn codeChallenge(a: Allocator, verifier: []const u8) Allocator.Error![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    const e = std.base64.url_safe_no_pad.Encoder;
    return e.encode(try a.alloc(u8, e.calcSize(digest.len)), &digest);
}

/// How the server is called in requests (RFC 8707).
pub fn resourceOf(a: Allocator, server_url: []const u8) Allocator.Error![]const u8 {
    const p = try url_mod.parse(a, server_url) orelse return server_url;
    const start = std.mem.find(u8, server_url, "://").? + 3;
    const end = std.mem.findAnyPos(u8, server_url, start, "/?#") orelse server_url.len;
    const hash = std.mem.findScalar(u8, server_url, '#') orelse server_url.len;
    return std.fmt.allocPrint(a, "{s}://{s}{s}", .{ p.scheme, try std.ascii.allocLowerString(a, server_url[start..end]), server_url[end..@max(end, hash)] });
}

pub const Start = struct {
    client_id: []const u8,
    redirect_uri: []const u8,
    state: []const u8,
    challenge: []const u8,
    scope: []const u8,
    audiences: []const []const u8,
    resource: []const u8,
};

/// Where the browser has to go.
pub fn authorizeUrl(a: Allocator, endpoint: []const u8, s: Start) Allocator.Error![]const u8 {
    var pairs: std.ArrayList([2][]const u8) = .empty;
    try pairs.appendSlice(a, &.{
        .{ "client_id", s.client_id }, .{ "response_type", "code" },       .{ "redirect_uri", s.redirect_uri },
        .{ "state", s.state },         .{ "code_challenge", s.challenge }, .{ "code_challenge_method", "S256" },
        .{ "scope", s.scope },
    });
    if (s.audiences.len > 0) try pairs.append(a, .{ "audience", try std.mem.join(a, " ", s.audiences) });
    try pairs.append(a, .{ "resource", s.resource });
    const bare = endpoint[0 .. std.mem.findScalar(u8, endpoint, '#') orelse endpoint.len];
    const separator = if (std.mem.findScalar(u8, bare, '?') == null) "?" else if (std.mem.endsWith(u8, bare, "?") or std.mem.endsWith(u8, bare, "&")) "" else "&";
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ bare, separator, try net.form(a, pairs.items) });
}

/// All scopes of both lists, each once.
pub fn unite(a: Allocator, x: []const u8, y: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ x, y }) |list| {
        var it = std.mem.tokenizeAny(u8, list, " \t");
        while (it.next()) |s| {
            for (out.items) |have| {
                if (std.mem.eql(u8, have, s)) break;
            } else try out.append(a, s);
        }
    }
    return std.mem.join(a, " ", out.items);
}

// ---- its end ----------------------------------------------------------------

/// What the authorization server sent through the browser.
pub const Callback = struct {
    code: []const u8 = "",
    state: []const u8 = "",
    issuer: []const u8 = "",
    /// Of the server; "" when it worked.
    problem: []const u8 = "",

    pub fn parse(a: Allocator, query: []const u8) Allocator.Error!Callback {
        const bare = query[0 .. std.mem.findScalar(u8, query, '#') orelse query.len];
        return .{
            .code = try net.queryValue(a, bare, "code") orelse "",
            .state = try net.queryValue(a, bare, "state") orelse "",
            .issuer = try net.queryValue(a, bare, "iss") orelse "",
            .problem = try net.queryValue(a, bare, "error") orelse "",
        };
    }

    /// Of a whole URL.
    pub fn fromUrl(a: Allocator, url: []const u8) Allocator.Error!Callback {
        const at = std.mem.findScalar(u8, url, '?') orelse return .{};
        return Callback.parse(a, url[at + 1 ..]);
    }
};

/// Takes the same time wherever two texts of the same length differ.
pub fn same(x: []const u8, y: []const u8) bool {
    if (x.len != y.len) return false;
    var diff: u8 = 0;
    for (x, y) |p, q| diff |= p ^ q;
    return diff == 0;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "oauth token: answers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = read(try parse(a, "{\"access_token\":\"A\",\"token_type\":\"bearer\",\"expires_in\":\"60\",\"refresh_token\":\"R\",\"scope\":\"a b\"}"), 1000).ok;
    try testing.expectEqualStrings("R", t.refresh_token);
    try testing.expectEqual(61_000, t.expires_at);
    const f = read(try parse(a, "access_token=A%2B&expires_in=1.5&scope=x\n"), 0).ok;
    try testing.expectEqualStrings("A+", f.access_token);
    try testing.expectEqual(1500, f.expires_at);
    for ([_][]const u8{ "", "{}", "[1]", "{\"access_token\":\"\"}", "{\"access_token\":\"x\",\"token_type\":\"mac\"}", "error=x" }) |s| try testing.expect(read(try parse(a, s), 0) == .failed);
}

test "oauth token: addresses, PKCE and callbacks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // RFC 7636 appendix B
    try testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", try codeChallenge(a, "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"));
    try testing.expectEqual(86, (try random(a, testing.io, 64)).len);
    try testing.expectEqualStrings("https://h.example:443/MCP?a=B", try resourceOf(a, "HTTPS://H.Example:443/MCP?a=B#c"));
    try testing.expectEqualStrings("https://h.example", try resourceOf(a, "https://h.example"));
    const url = try authorizeUrl(a, "https://a/x?tenant=1#f", .{ .client_id = "c", .redirect_uri = "http://localhost:1/cb", .state = "s", .challenge = "h", .scope = "", .audiences = &.{ "p", "q" }, .resource = "https://r" });
    try testing.expectEqualStrings("https://a/x?tenant=1&client_id=c&response_type=code&redirect_uri=http%3A%2F%2Flocalhost%3A1%2Fcb&state=s&code_challenge=h&code_challenge_method=S256&audience=p%20q&resource=https%3A%2F%2Fr", url);
    try testing.expectEqualStrings("a b c", try unite(a, "a b", " b  c a"));
    const x = try Callback.fromUrl(a, "http://localhost:1/cb?code=a%2Fb&state=s&iss=https%3A%2F%2Fi#x");
    try testing.expect(std.mem.eql(u8, x.code, "a/b") and std.mem.eql(u8, x.state, "s") and std.mem.eql(u8, x.issuer, "https://i"));
    try testing.expectEqualStrings("denied", (try Callback.parse(a, "error=denied")).problem);
    try testing.expect((try Callback.fromUrl(a, "nothing")).state.len == 0);
    try testing.expect(same("ab", "ab") and !same("ab", "ac") and !same("a", "ab"));
}

test "fuzz oauth token" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const text = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            _ = read(try parse(a, text), 1);
            _ = try Callback.fromUrl(a, text);
            _ = try resourceOf(a, text);
            _ = try discovery.Config.read(a, json.parseOrNull(a, text) orelse .null);
        }
    }.run, .{ .corpus = &.{ "{\"access_token\":\"x\",\"expires_in\":1e300}", "http://h/cb?code=%4&state=+&error" } });
}
