//! How an MCP client reaches a server that lives inside the SDK host.

const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");

pub const Reply = union(enum) {
    /// A JSON-RPC message.
    message: json.Value,
    failed: struct { canceled: bool = false, text: []const u8 },
};

/// Main thread, exactly once, never from inside `request`. The reply is valid
/// only during the call.
pub const ReplyCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *c.Runtime, Reply) void,
};

/// Implemented by the control protocol. Every message gets one reply, also
/// notifications.
pub const SdkBridge = struct {
    ptr: *anyopaque,
    /// `owner` is the agent that called a tool; null for the connection
    /// itself, which no interrupt may cut.
    request: *const fn (*anyopaque, server: []const u8, message: json.Value, owner: ?*c.Scope, timeout_ms: ?u64, ReplyCont) void,
};
