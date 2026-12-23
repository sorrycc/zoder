//! What the control protocol needs from the MCP manager: signing in to servers,
//! connecting them again, switching them off. Names and shapes follow
//! 04 §3.11.10. `oauth/Flow.zig` implements it. Everything runs on the main thread; continuations run
//! exactly once and never from inside the call that takes them.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const Client = @import("Client.zig");
const Status = Client.Status;
const Allocator = std.mem.Allocator;

pub const AuthStart = struct {
    server: []const u8,
    auth_url: []const u8,
    state: ?[]const u8 = null,
    scopes: []const []const u8 = &.{},
    redirect_uri: ?[]const u8 = null,
};
/// `failed` is shown to the host: no token, code, secret or callback URL.
pub const AuthStarted = union(enum) { silent, needs_user: AuthStart, failed: []const u8 };
pub const OAuthToken = struct {
    access_token: []const u8,
    token_type: []const u8 = "Bearer",
    refresh_token: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    expires_at_ms: ?i64 = null,
};
pub const AuthCompletion = union(enum) {
    callback_url: []const u8,
    code: struct { code: []const u8, state: ?[]const u8 },
    token: OAuthToken,
};
pub const AuthDone = union(enum) { ok, failed: []const u8 };
pub const NeedsAuthReason = enum { unauthorized, insufficient_scope };

pub const AuthStartCont = struct { ctx: *anyopaque, func: *const fn (*anyopaque, *c.Runtime, AuthStarted) void };
pub const AuthDoneCont = struct { ctx: *anyopaque, func: *const fn (*anyopaque, *c.Runtime, AuthDone) void };
pub const NeedsAuthCallback = struct { ctx: *anyopaque, func: *const fn (*anyopaque, *c.Runtime, server: []const u8, NeedsAuthReason) void };

pub const ServerStatus = struct {
    name: []const u8,
    status: Status,
    kind: []const u8 = "http",
    problem: []const u8 = "",
    scope: []const u8 = "dynamic",
    /// Of a program, before variables were filled in.
    command: []const u8 = "",
    tools: []const Client.Tool = &.{},
};

/// Arguments are copied by the manager; `cancel` lives until the continuation.
pub const Manager = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        authStart: *const fn (*anyopaque, server: []const u8, redirect_uri: ?[]const u8, cancel: *const c.Cancel, AuthStartCont) void,
        authComplete: *const fn (*anyopaque, server: []const u8, AuthCompletion, cancel: *const c.Cancel, AuthDoneCont) void,
        /// false: no flow was in progress.
        authCancel: *const fn (*anyopaque, server: []const u8) bool,
        authClear: *const fn (*anyopaque, server: []const u8, AuthDoneCont) void,
        injectToken: *const fn (*anyopaque, server: []const u8, OAuthToken, AuthDoneCont) void,
        onNeedsAuth: *const fn (*anyopaque, ?NeedsAuthCallback) void,
        reconnect: *const fn (*anyopaque, server: []const u8, cancel: *const c.Cancel, AuthDoneCont) void,
        setEnabled: *const fn (*anyopaque, server: []const u8, enabled: bool, AuthDoneCont) void,
        statuses: *const fn (*anyopaque, Allocator) Allocator.Error![]const ServerStatus,
    };
};

// The host sees these texts.

pub fn unknownServer(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "unknown MCP server \"{s}\"", .{name});
}
pub fn alreadyInProgress(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "MCP OAuth flow already in progress for \"{s}\"", .{name});
}
pub fn notInProgress(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "no OAuth flow in progress for \"{s}\"", .{name});
}
pub fn noOAuth(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "MCP server \"{s}\" does not support OAuth", .{name});
}
