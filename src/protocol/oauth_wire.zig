//! Encodes and decodes the payloads of MCP OAuth. Pure. Problems never quote
//! what was sent, because it can be a secret.

const std = @import("std");
const json = @import("../base/json.zig");
const auth = @import("../mcp/auth.zig");
const Allocator = std.mem.Allocator;

pub const Token = union(enum) { ok: auth.OAuthToken, problem: []const u8 };

/// Optional fields of the wrong type are ignored.
pub fn decodeToken(v: ?json.Value) Token {
    const x = v orelse return .{ .problem = "`token` must be an object" };
    if (x != .object) return .{ .problem = "`token` must be an object" };
    const access = text(x, "accessToken") orelse return .{ .problem = "`token.accessToken` is required" };
    return .{ .ok = .{
        .access_token = access,
        .token_type = text(x, "tokenType") orelse "Bearer",
        .refresh_token = text(x, "refreshToken"),
        .scope = text(x, "scope"),
        .expires_at_ms = if (json.get(x, "expiresAt")) |e| switch (e) {
            .integer => |n| n,
            .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e15) @intFromFloat(f) else null,
            else => null,
        } else null,
    } };
}

pub fn text(v: json.Value, key: []const u8) ?[]const u8 {
    const s = json.asStr(json.get(v, key) orelse return null) orelse return null;
    return if (s.len > 0) s else null;
}

pub fn encodeRequired(a: Allocator, x: auth.AuthStart) Allocator.Error!json.Value {
    return json.object(a, .{
        .subtype = "mcp_oauth_required",
        .server_name = x.server,
        .auth_url = x.auth_url,
        .state = x.state,
        .scopes = @as(?[]const []const u8, if (x.scopes.len > 0) x.scopes else null),
        .redirect_uri = x.redirect_uri,
    });
}

/// What the host answered to `mcp_oauth_required`; null when it makes no sense.
pub fn decodeResolution(v: ?json.Value) ?auth.AuthCompletion {
    const x = v orelse return null;
    if (x != .object) return null;
    if (json.get(x, "token")) |t| if (t != .null) return switch (decodeToken(t)) {
        .ok => |token| .{ .token = token },
        .problem => null,
    };
    if (text(x, "callbackUrl")) |url| return .{ .callback_url = url };
    if (text(x, "code")) |code| return .{ .code = .{ .code = code, .state = text(x, "state") } };
    return null;
}

pub fn encodeStarted(a: Allocator, x: auth.AuthStarted) Allocator.Error!json.Value {
    return switch (x) {
        .needs_user => |u| json.object(a, .{ .authUrl = u.auth_url, .requiresUserAction = true }),
        else => json.object(a, .{ .requiresUserAction = false }),
    };
}

const testing = std.testing;

test "oauth_wire: tokens" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = decodeToken(json.parseOrNull(a, "{\"accessToken\":\"a\",\"expiresAt\":1790000000000,\"refreshToken\":\"r\",\"scope\":5}")).ok;
    try testing.expectEqualStrings("Bearer", full.token_type);
    try testing.expectEqual(1790000000000, full.expires_at_ms);
    try testing.expect(full.scope == null and full.refresh_token != null);
    try testing.expectEqualStrings("`token` must be an object", decodeToken(null).problem);
    try testing.expectEqualStrings("`token` must be an object", decodeToken(.{ .string = "secret" }).problem);
    try testing.expectEqualStrings("`token.accessToken` is required", decodeToken(json.parseOrNull(a, "{\"accessToken\":\"\"}")).problem);
}

test "oauth_wire: required and its answers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        \\{"subtype":"mcp_oauth_required","server_name":"g","auth_url":"https://x","scopes":["repo"]}
    , try json.stringifyOpts(a, try encodeRequired(a, .{ .server = "g", .auth_url = "https://x", .scopes = &.{"repo"} }), .{ .sort_keys = false }));
    const of = struct {
        fn of(al: Allocator, s: []const u8) ?auth.AuthCompletion {
            return decodeResolution(json.parseOrNull(al, s));
        }
    }.of;
    try testing.expect(of(a, "{\"token\":{\"accessToken\":\"x\"}}").? == .token);
    try testing.expect(of(a, "{\"callbackUrl\":\"u\"}").? == .callback_url);
    try testing.expectEqualStrings("s", of(a, "{\"code\":\"c\",\"state\":\"s\"}").?.code.state.?);
    for ([_][]const u8{ "{}", "[]", "{\"token\":{}}", "{\"token\":1}", "{\"code\":1}" }) |s| try testing.expect(of(a, s) == null);
}

test "fuzz oauth_wire" {
    try testing.fuzz({}, struct {
        fn one(_: void, s: *testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var buf: [1024]u8 = undefined;
            const v = json.parseOrNull(arena.allocator(), buf[0..s.slice(&buf)]);
            _ = decodeToken(v);
            _ = decodeResolution(v);
        }
    }.one, .{ .corpus = &.{ "{\"accessToken\":\"a\",\"expiresAt\":1e300}", "{\"token\":{\"accessToken\":\"a\"}}" } });
}
