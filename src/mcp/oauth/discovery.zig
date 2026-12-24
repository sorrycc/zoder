//! Finds out where and how to sign in to an MCP server: protected resource
//! metadata (RFC 9728), then authorization server metadata (RFC 8414 or
//! OpenID Connect). Parts copied from oi dafb92a, MIT (see
//! THIRD_PARTY_NOTICES.md).

const std = @import("std");
const json = @import("../../base/json.zig");
const url_mod = @import("../url.zig");
const challenge = @import("challenge.zig");
const net = @import("net.zig");
const Allocator = std.mem.Allocator;

/// The `oauth` object of a server's configuration.
pub const Config = struct {
    client_id: []const u8 = "",
    client_secret: []const u8 = "",
    authorization_url: []const u8 = "",
    token_url: []const u8 = "",
    registration_url: []const u8 = "",
    issuer: []const u8 = "",
    /// Separated by spaces.
    scopes: []const u8 = "",
    audiences: []const []const u8 = &.{},
    callback_port: ?u16 = null,
    redirect_uri: []const u8 = "",
    /// Fields that are there but do nothing.
    ignored: []const []const u8 = &.{},

    pub fn read(a: Allocator, v: json.Value) Allocator.Error!Config {
        var out: Config = .{
            .client_id = json.str(v, "clientId"),
            .client_secret = json.str(v, "clientSecret"),
            .authorization_url = json.str(v, "authorizationUrl"),
            .token_url = json.str(v, "tokenUrl"),
            .registration_url = json.str(v, "registrationUrl"),
            .issuer = json.str(v, "issuer"),
            .redirect_uri = json.str(v, "redirectUri"),
        };
        out.scopes = if (json.get(v, "scopes")) |x| try joined(a, x) else "";
        var list: std.ArrayList([]const u8) = .empty;
        for (json.arr(v, "audiences")) |x| if (x == .string) try list.append(a, x.string);
        out.audiences = list.items;
        if (json.get(v, "callbackPort")) |x| if (x == .integer) {
            out.callback_port = std.math.cast(u16, x.integer);
        };
        var ignored: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "resource", "tokenParamName" }) |k| if (json.get(v, k) != null) try ignored.append(a, k);
        out.ignored = ignored.items;
        return out;
    }

    /// Hosts that the user vouches for.
    pub fn hosts(c: *const Config, a: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ c.authorization_url, c.token_url, c.registration_url, c.issuer }) |u| {
            if (try url_mod.parse(a, u)) |p| try out.append(a, p.host);
        }
        return out.items;
    }
};

pub const Metadata = struct {
    issuer: []const u8 = "",
    authorization_url: []const u8,
    token_url: []const u8,
    registration_url: []const u8 = "",
    /// What to ask for; "" for nothing.
    scopes: []const u8 = "",
    /// Offered by the server in its challenge.
    client_id: []const u8 = "",
    /// The token endpoint takes a secret only as basic authentication.
    basic_only: bool = false,
    /// Answers must name the issuer (RFC 9207).
    names_issuer: bool = false,
    /// Something is odd, but not wrong. For stderr.
    warning: []const u8 = "",
};

pub const Found = union(enum) { ok: Metadata, failed: []const u8, canceled };

/// `header` is the `WWW-Authenticate` of a refusal, or "" when there is none.
pub fn discover(n: *const net.Net, a: Allocator, server_url: []const u8, header_: []const u8, c: *const Config) Allocator.Error!Found {
    var out: Metadata = .{ .authorization_url = c.authorization_url, .token_url = c.token_url, .registration_url = c.registration_url, .issuer = c.issuer, .scopes = c.scopes };
    const complete = c.authorization_url.len > 0 and c.token_url.len > 0;
    if (complete and out.scopes.len > 0) return checked(n, a, out);

    var header = header_;
    if (header.len == 0) switch (try net.probe(n, a, server_url)) {
        .ok => |r| header = r.head.get("www-authenticate") orelse "",
        .proxy_error => |why| return .{ .failed = why },
        .failed => {},
        .canceled => return .canceled,
    };
    if (complete) {
        // There is nothing to find out but what the server wants.
        out.scopes = try challenge.param(a, header, "scope") orelse "";
        return checked(n, a, out);
    }
    const server = (try url_mod.parse(a, server_url)) orelse return .{ .failed = "the URL of the server is not valid" };
    var resource: ?json.Value = null;
    const hint = try challenge.param(a, header, "resource_metadata") orelse "";
    var places: std.ArrayList([]const u8) = .empty;
    if (hint.len > 0) try places.append(a, hint);
    try places.appendSlice(a, try resourceUrls(a, server));
    for (places.items) |u| switch (try net.get(n, a, u, net.request_ms)) {
        .ok => |r| if (r.head.ok()) if (net.object(a, r.body)) |v| {
            resource = v;
            break;
        },
        .proxy_error => |why| return .{ .failed = why },
        // Another place may still be fine, but not one that was refused.
        .failed => |why| if (hint.len > 0 and u.ptr == hint.ptr and std.mem.find(u8, why, "not allowed") != null) return .{ .failed = why },
        .canceled => return .canceled,
    };
    var issuer = c.issuer;
    var named = issuer.len > 0;
    if (resource) |m| {
        if (!try covers(a, json.str(m, "resource"), server)) return .{ .failed = "its metadata is about another resource" };
        const servers = json.arr(m, "authorization_servers");
        if (issuer.len == 0 and servers.len > 0) {
            issuer = json.asStr(servers[0]) orelse "";
            named = issuer.len > 0;
        }
        // Only together with metadata that was checked.
        if (hint.len > 0) out.client_id = try challenge.param(a, header, "client_id") orelse "";
    }
    if (issuer.len == 0) issuer = try server.origin(a);
    if (out.scopes.len == 0) out.scopes = try challenge.param(a, header, "scope") orelse "";
    if (out.scopes.len == 0) if (resource) |m| if (json.get(m, "scopes_supported")) |v| {
        out.scopes = try joined(a, v);
    };

    const at = try url_mod.parse(a, issuer) orelse return .{ .failed = "the address of its authorization server is not valid" };
    const meta = for (try serverUrls(a, at)) |u| switch (try net.get(n, a, u, net.request_ms)) {
        .ok => |r| if (r.head.ok()) if (net.object(a, r.body)) |v| break v,
        .proxy_error => |why| return .{ .failed = why },
        .failed => |why| if (std.mem.find(u8, why, "not allowed") != null) return .{ .failed = why },
        .canceled => return .canceled,
    } else {
        if (named or resource != null) return .{ .failed = try std.fmt.allocPrint(a, "there is no metadata for the authorization server {s}", .{try at.origin(a)}) };
        // As in the first version of the protocol.
        const o = try server.origin(a);
        out.issuer = o;
        if (out.authorization_url.len == 0) out.authorization_url = try std.fmt.allocPrint(a, "{s}/authorize", .{o});
        if (out.token_url.len == 0) out.token_url = try std.fmt.allocPrint(a, "{s}/token", .{o});
        if (out.registration_url.len == 0) out.registration_url = try std.fmt.allocPrint(a, "{s}/register", .{o});
        return checked(n, a, out);
    };
    return described(n, a, out, issuer, meta);
}

/// Adds what the authorization server says about itself.
fn described(n: *const net.Net, a: Allocator, known_: Metadata, issuer: []const u8, meta: json.Value) Allocator.Error!Found {
    var out = known_;
    const own = json.str(meta, "issuer");
    // Entra ID publishes a pattern in place of the tenant.
    const pattern = std.mem.findAny(u8, own, "{}") != null;
    if (!pattern and !std.mem.eql(u8, own, issuer)) return .{ .failed = "the metadata of its authorization server is about another issuer" };
    out.issuer = issuer;
    if (json.get(meta, "code_challenge_methods_supported")) |v| {
        const known = for (json.items(v)) |x| {
            if (x == .string and std.mem.eql(u8, x.string, "S256")) break true;
        } else false;
        if (!known) return .{ .failed = "its authorization server does not support PKCE with S256" };
    } else out.warning = "The authorization server does not say whether it supports PKCE.";
    if (out.authorization_url.len == 0) out.authorization_url = json.str(meta, "authorization_endpoint");
    if (out.token_url.len == 0) out.token_url = json.str(meta, "token_endpoint");
    if (out.registration_url.len == 0) out.registration_url = json.str(meta, "registration_endpoint");
    var basic = false;
    var other = false;
    for (json.arr(meta, "token_endpoint_auth_methods_supported")) |x| if (x == .string) {
        if (std.mem.eql(u8, x.string, "client_secret_basic")) basic = true;
        if (std.mem.eql(u8, x.string, "client_secret_post")) other = true;
    };
    out.basic_only = basic and !other;
    out.names_issuer = json.boolean(meta, "authorization_response_iss_parameter_supported");
    return checked(n, a, out);
}

/// `net` checks addresses when it is used; the browser gets this one instead.
fn checked(n: *const net.Net, a: Allocator, m: Metadata) Allocator.Error!Found {
    const page = try url_mod.parse(a, m.authorization_url);
    if (page == null or try url_mod.parse(a, m.token_url) == null)
        return .{ .failed = "its authorization server names no usable endpoints" };
    if (!page.?.secure() and !(net.isLocalName(n.server.hostName()) and net.isLocalName(page.?.hostName())))
        return .{ .failed = "the authorization page is not encrypted" };
    return .{ .ok = m };
}

/// Text or a list, separated by spaces.
fn joined(a: Allocator, v: json.Value) Allocator.Error![]const u8 {
    if (v == .string) return v.string;
    var out: std.ArrayList(u8) = .empty;
    for (json.items(v)) |x| if (x == .string and x.string.len > 0) try out.print(a, "{s}{s}", .{ if (out.items.len > 0) " " else "", x.string });
    return out.items;
}

fn trimmed(path: []const u8) []const u8 {
    return std.mem.trimEnd(u8, path, "/");
}

/// Whether metadata about `resource` is good for the server: same origin, and
/// the same path or one above.
fn covers(a: Allocator, resource: []const u8, server: url_mod.Parts) Allocator.Error!bool {
    const r = try url_mod.parse(a, resource) orelse return false;
    if (!r.sameOrigin(server)) return false;
    const above = trimmed(r.path);
    const path = trimmed(server.path);
    return std.mem.startsWith(u8, path, above) and (path.len == above.len or path[above.len] == '/');
}

fn resourceUrls(a: Allocator, p: url_mod.Parts) Allocator.Error![]const []const u8 {
    const o = try p.origin(a);
    const start = "/.well-known/oauth-protected-resource";
    var out: std.ArrayList([]const u8) = .empty;
    if (trimmed(p.path).len > 0) try out.append(a, try std.fmt.allocPrint(a, "{s}{s}{s}", .{ o, start, trimmed(p.path) }));
    try out.append(a, try std.fmt.allocPrint(a, "{s}{s}", .{ o, start }));
    return out.items;
}

fn serverUrls(a: Allocator, p: url_mod.Parts) Allocator.Error![]const []const u8 {
    const o = try p.origin(a);
    const path = trimmed(p.path);
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, try std.fmt.allocPrint(a, "{s}/.well-known/oauth-authorization-server{s}", .{ o, path }));
    try out.append(a, try std.fmt.allocPrint(a, "{s}/.well-known/openid-configuration{s}", .{ o, path }));
    if (path.len > 0) try out.append(a, try std.fmt.allocPrint(a, "{s}{s}/.well-known/openid-configuration", .{ o, path }));
    return out.items;
}

// ---- registration -----------------------------------------------------------

pub const Client = struct { id: []const u8, secret: []const u8 = "" };
pub const Registered = union(enum) { ok: Client, failed: []const u8, canceled };

/// Dynamic registration (RFC 7591) as a program without a secret.
pub fn register(n: *const net.Net, a: Allocator, m: *const Metadata, server: []const u8, redirect_uri: []const u8) Allocator.Error!Registered {
    if (m.registration_url.len == 0) return .{ .failed = "No client ID provided and dynamic registration not supported" };
    const body = try json.stringifyOpts(a, try json.object(a, .{
        .client_name = try std.fmt.allocPrint(a, "Qoder CLI ({s})", .{server}),
        .redirect_uris = .{redirect_uri},
        .grant_types = .{ "authorization_code", "refresh_token" },
        .response_types = .{"code"},
        .token_endpoint_auth_method = "none",
        .scope = @as(?[]const u8, if (m.scopes.len > 0) m.scopes else null),
    }), .{ .sort_keys = false });
    const r = switch (try net.post(n, a, m.registration_url, "application/json", body, null)) {
        .ok => |r| r,
        .failed, .proxy_error => |why| return .{ .failed = why },
        .canceled => return .canceled,
    };
    const v = net.object(a, r.body) orelse json.emptyObject();
    if (!r.head.ok()) return .{ .failed = try std.fmt.allocPrint(a, "client registration failed with HTTP {d}{s}", .{ r.head.status, try errorCode(a, v) }) };
    const id = json.str(v, "client_id");
    if (id.len == 0) return .{ .failed = "client registration returned no client_id" };
    return .{ .ok = .{ .id = id, .secret = json.str(v, "client_secret") } };
}

/// ` (invalid_grant)`; "" for anything that is not a plain code. Texts of
/// servers are not repeated: they could contain what was sent to them.
pub fn errorCode(a: Allocator, v: json.Value) Allocator.Error![]const u8 {
    const code = json.str(v, "error");
    if (code.len == 0 or code.len > 64) return "";
    for (code) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return "";
    return std.fmt.allocPrint(a, " ({s})", .{code});
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "fuzz oauth metadata" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const text = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const v = json.parseOrNull(a, text) orelse json.Value{ .string = text };
            const server = (try url_mod.parse(a, "https://h.example/mcp")).?;
            // Nothing is sent, so there is no need for the rest.
            const n: net.Net = .{ .http = undefined, .cancel = undefined, .server = server };
            const found = try described(&n, a, .{ .authorization_url = "", .token_url = "" }, json.str(v, "issuer"), v);
            if (found == .ok) try testing.expect((try url_mod.parse(a, found.ok.authorization_url)).?.secure());
            _ = try covers(a, json.str(v, "resource"), server);
            _ = try joined(a, v);
            _ = try errorCode(a, v);
            if (try url_mod.parse(a, text)) |p| {
                _ = try resourceUrls(a, p);
                _ = try serverUrls(a, p);
            }
        }
    }.run, .{ .corpus = &.{
        "{\"issuer\":\"https://a\",\"authorization_endpoint\":\"https://a/x\",\"token_endpoint\":\"https://a/t\",\"code_challenge_methods_supported\":[\"S256\"],\"token_endpoint_auth_methods_supported\":[\"client_secret_basic\"]}",
        "{\"resource\":\"https://h.example/\",\"error\":\"x_y\"}",
        "https://a.example:1/b/c?d#e",
    } });
}

test "oauth discovery: places and resources" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try url_mod.parse(a, "https://H.example/public/mcp/?x=1#f")).?;
    try testing.expectEqualStrings("https://h.example/.well-known/oauth-protected-resource/public/mcp https://h.example/.well-known/oauth-protected-resource", try std.mem.join(a, " ", try resourceUrls(a, p)));
    try testing.expectEqual(1, (try resourceUrls(a, (try url_mod.parse(a, "http://h:1")).?)).len);
    try testing.expectEqualStrings("https://h.example/.well-known/oauth-authorization-server/t https://h.example/.well-known/openid-configuration/t https://h.example/t/.well-known/openid-configuration", try std.mem.join(a, " ", try serverUrls(a, (try url_mod.parse(a, "https://h.example/t/")).?)));
    for ([_][]const u8{ "https://h.example", "https://h.example/public", "https://h.example:443/public/mcp/" }) |r| try testing.expect(try covers(a, r, p));
    for ([_][]const u8{ "", "https://h.example/pub", "https://h.example/public/mcp/x", "https://other.example/public/mcp", "http://h.example/public/mcp", "https://h.example:444/" }) |r| try testing.expect(!try covers(a, r, p));
    const c = try Config.read(a, try json.parse(a, "{\"clientId\":\"i\",\"scopes\":[\"a\",\"b\"],\"callbackPort\":99999,\"issuer\":\"https://Auth.example/x\",\"resource\":\"y\"}"));
    try testing.expectEqualStrings("a b", c.scopes);
    try testing.expect(c.callback_port == null and c.ignored.len == 1);
    try testing.expectEqualStrings("auth.example", (try c.hosts(a))[0]);
    try testing.expectEqualStrings(" (invalid_grant)", try errorCode(a, try json.parse(a, "{\"error\":\"invalid_grant\"}")));
    try testing.expectEqualStrings("", try errorCode(a, try json.parse(a, "{\"error\":\"token abc is bad\"}")));
}

test "oauth discovery: unusable proxy fails immediately instead of falling back" {
    const fetch = @import("../../model/fetch.zig");
    const Cancel = @import("../../runtime/Cancel.zig");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s: fetch.TestServer = try .init(io, &.{"HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}"});
    defer s.deinit();
    try s.start();
    const url = try std.fmt.allocPrint(a, "http://localhost:{d}/mcp", .{s.port()});
    const never: Cancel = .{};

    var env: std.process.Environ.Map = .init(a);
    try env.put("HTTP_PROXY", "socks5://alice:s3cr3t@127.0.0.1:1080");
    var hc: fetch.HttpClient = undefined;
    hc.init(testing.allocator, io, &env);
    defer hc.deinit();

    const n: net.Net = .{ .http = &hc, .cancel = &never, .server = (try url_mod.parse(a, url)).? };
    const cfg: Config = .{};
    // Both without a challenge header (fails at probe) and with one (fails at metadata fetch).
    for ([_][]const u8{ "", "Bearer realm=\"mcp\"" }) |hdr| {
        const res = try discover(&n, a, url, hdr, &cfg);
        try testing.expect(res == .failed);
        try testing.expect(std.mem.find(u8, res.failed, "HTTP_PROXY") != null);
        try testing.expect(std.mem.find(u8, res.failed, "http://") != null);
        try testing.expect(std.mem.find(u8, res.failed, "https://") != null);
        try testing.expect(std.mem.find(u8, res.failed, "alice") == null);
        try testing.expect(std.mem.find(u8, res.failed, "s3cr3t") == null);
    }
    try testing.expectEqual(@as(usize, 0), s.n);
}
