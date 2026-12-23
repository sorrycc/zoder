//! How a client reaches its server. Messages are JSON-RPC objects. Everything
//! here is called on the main thread; answers never arrive from inside `send`.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Allocator = std.mem.Allocator;

/// Of one message in either direction.
pub const max_message_bytes = 16 << 20;

pub const Failure = struct {
    kind: Kind,
    text: []const u8,
    /// Of an HTTP response.
    status: u16 = 0,
    /// The `WWW-Authenticate` header of a refusal.
    challenge: []const u8 = "",

    pub const Kind = enum {
        canceled,
        timeout,
        /// The server may or may not have seen the request.
        transport,
        /// HTTP said no; the request did not run.
        status,
        unauthorized,
        /// Signed in, but not for this.
        insufficient_scope,
        /// The server forgot the session; the request did not run.
        session_lost,
        not_connected,
    };
};

pub const Outgoing = struct {
    message: json.Value,
    /// null for notifications and answers.
    id: ?i64 = null,
    method: []const u8 = "",
    /// The tool that is called.
    target: []const u8 = "",
    /// Protocol version once it is known.
    version: []const u8 = "",
    modern: bool = false,
    /// The agent behind it; null for the connection itself.
    owner: ?*c.Scope = null,
};

/// What a transport reports. Not called any more after `close`.
pub const Sink = struct {
    ptr: *anyopaque,
    /// Valid during the call.
    message: *const fn (*anyopaque, json.Value) void,
    /// The request will not be answered.
    failed: *const fn (*anyopaque, id: i64, Failure) void,
    /// Nothing can be sent any more.
    closed: *const fn (*anyopaque, reason: []const u8) void,
};

pub const Transport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Copies what it needs.
        send: *const fn (*anyopaque, Outgoing) void,
        /// Gives up on a request; `failed` is not called for it.
        abort: *const fn (*anyopaque, id: i64) void,
        /// Also receive what the server says without being asked. After the
        /// handshake.
        listen: ?*const fn (*anyopaque, version: []const u8) void = null,
        /// Ends it in the background and frees the transport.
        close: *const fn (*anyopaque) void,
    };
};

/// The text of an error that a server reported.
pub fn errorText(v: json.Value) ?[]const u8 {
    const e = json.get(v, "error") orelse return null;
    if (e == .null) return null;
    if (e == .string) return e.string;
    return json.strOr(e, "message", "The MCP server reported an error");
}

test "mcp transport: error texts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("no", errorText(json.parseOrNull(a, "{\"error\":{\"code\":1,\"message\":\"no\"}}").?).?);
    try std.testing.expect(errorText(json.parseOrNull(a, "{\"error\":null,\"result\":{}}").?) == null);
}
