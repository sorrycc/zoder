//! An MCP server that lives inside the SDK host. Every message goes through
//! the control protocol and gets one reply, also notifications.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const transport = @import("transport.zig");
const Allocator = std.mem.Allocator;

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

const Sdk = @This();

rt: *c.Runtime,
name: []const u8,
bridge: SdkBridge,
sink: transport.Sink,
shut: bool = false,
/// Messages without a reply.
open_count: usize = 0,
/// The handshake must not wait for a host that never answers.
connect_timeout_ms: u64,

pub fn open(rt: *c.Runtime, name: []const u8, bridge: SdkBridge, connect_timeout_ms: u64, sink: transport.Sink) Allocator.Error!transport.Transport {
    const s = try rt.gpa.create(Sdk);
    errdefer rt.gpa.destroy(s);
    s.* = .{ .rt = rt, .name = try rt.gpa.dupe(u8, name), .bridge = bridge, .sink = sink, .connect_timeout_ms = connect_timeout_ms };
    return .{ .ptr = s, .vtable = &.{ .send = send, .abort = abort, .close = close } };
}

fn from(ptr: *anyopaque) *Sdk {
    return @ptrCast(@alignCast(ptr));
}

const Sent = struct { s: *Sdk, id: ?i64 };

fn send(ptr: *anyopaque, m: transport.Outgoing) void {
    const s = from(ptr);
    const sent = s.rt.gpa.create(Sent) catch @panic("out of memory"); // the caller would wait for ever
    sent.* = .{ .s = s, .id = m.id };
    s.open_count += 1;
    s.bridge.request(s.bridge.ptr, s.name, m.message, m.owner, if (m.owner == null) s.connect_timeout_ms else null, .{ .ctx = sent, .func = onReply });
}

fn onReply(ctx: *anyopaque, rt: *c.Runtime, r: Reply) void {
    const sent: *Sent = @ptrCast(@alignCast(ctx));
    const s = sent.s;
    const id = sent.id;
    rt.gpa.destroy(sent);
    s.open_count -= 1;
    if (!s.shut) switch (r) {
        .message => |v| {
            // What answers a notification says nothing.
            const empty = json.get(v, "id") == null and json.get(v, "method") == null;
            if (!empty) s.sink.message(s.sink.ptr, v) else if (id) |x|
                s.sink.failed(s.sink.ptr, x, .{ .kind = .transport, .text = "The MCP server sent no result" });
        },
        .failed => |f| if (id) |x| s.sink.failed(s.sink.ptr, x, .{ .kind = if (f.canceled) .canceled else .transport, .text = f.text }) else {},
    };
    s.free();
}

/// The control protocol withdraws what an agent is not waiting for any more.
fn abort(_: *anyopaque, _: i64) void {}

fn close(ptr: *anyopaque) void {
    const s = from(ptr);
    s.shut = true;
    s.free();
}

fn free(s: *Sdk) void {
    if (!s.shut or s.open_count > 0) return;
    s.rt.gpa.free(s.name);
    s.rt.gpa.destroy(s);
}
