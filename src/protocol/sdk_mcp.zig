//! Carries MCP messages to servers inside the SDK host with `mcp_message`.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const sdk = @import("../mcp/sdk.zig");
const Control = @import("Control.zig");
const Pending = @import("Pending.zig");

pub fn bridge(k: *Control) sdk.SdkBridge {
    return .{ .ptr = k, .request = request };
}

const Relay = struct {
    cont: sdk.ReplyCont,
    /// Of a request; the reply must carry the same one. null: a notification.
    id: ?i64,
    server: []const u8,
    problem: []const u8 = "",

    fn create(gpa: std.mem.Allocator, server: []const u8, id: ?i64, cont: sdk.ReplyCont) error{OutOfMemory}!*Relay {
        const r = try gpa.create(Relay);
        errdefer gpa.destroy(r);
        r.* = .{ .cont = cont, .id = id, .server = try gpa.dupe(u8, server) };
        return r;
    }

    fn finish(r: *Relay, rt: *c.Runtime, reply: sdk.Reply) void {
        r.cont.func(r.cont.ctx, rt, reply);
        rt.gpa.free(r.server);
        rt.gpa.destroy(r);
    }

    fn onReply(ctx: *anyopaque, rt: *c.Runtime, o: Pending.Outcome) void {
        const r: *Relay = @ptrCast(@alignCast(ctx));
        var buf: [512]u8 = undefined;
        r.finish(rt, switch (o) {
            .failure => |f| .{ .failed = .{ .text = f.message } },
            .cancelled => |cause| .{ .failed = switch (cause) {
                .timeout => .{ .text = "The SDK host did not answer in time" },
                .channel_closed => .{ .text = "The SDK host is gone" },
                .withdrawn, .interrupted, .session_end, .host_cancelled => .{ .canceled = true, .text = "The request was cancelled" },
            } },
            .success => |v| blk: {
                const m = json.get(v orelse .null, "mcp_response") orelse .null;
                if (m != .object) break :blk .{ .failed = .{ .text = std.fmt.bufPrint(&buf, "SDK returned malformed mcp_message response for \"{s}\": missing mcp_response", .{r.server}) catch
                    "SDK returned malformed mcp_message response: missing mcp_response" } };
                if (r.id) |id| if (json.intOr(m, "id", id -% 1) != id) break :blk .{ .failed = .{ .text = "The MCP response belongs to another request" } };
                break :blk .{ .message = m };
            },
        });
    }

    /// The request was never sent.
    fn onProblem(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const r: *Relay = @ptrCast(@alignCast(ctx.?));
        r.finish(rt, .{ .failed = .{ .text = r.problem } });
    }
};

fn request(ptr: *anyopaque, server: []const u8, message: json.Value, owner: ?*c.Scope, timeout_ms: ?u64, cont: sdk.ReplyCont) void {
    const k: *Control = @ptrCast(@alignCast(ptr));
    const id: ?i64 = if (json.get(message, "id")) |v| (if (v == .integer) v.integer else null) else null;
    const r = Relay.create(k.rt.gpa, server, id, cont) catch @panic("out of memory"); // the caller would wait forever
    var arena: std.heap.ArenaAllocator = .init(k.rt.gpa);
    defer arena.deinit();
    const sent = send(k, arena.allocator(), server, message, owner, timeout_ms, r);
    sent catch |e| {
        r.problem = switch (e) {
            error.TooLarge => "The MCP request is too large to send to the SDK host",
            error.TooMany => "Too many requests are waiting for the SDK host",
            error.Closed => "The SDK host is gone",
            error.OutOfMemory => "Out of memory",
        };
        k.rt.complete(.{ .ctx = r, .func = Relay.onProblem }, .{});
    };
}

fn send(k: *Control, a: std.mem.Allocator, server: []const u8, message: json.Value, owner: ?*c.Scope, timeout_ms: ?u64, r: *Relay) Pending.SendError!void {
    const body = try json.object(a, .{ .subtype = "mcp_message", .server_name = server, .message = message });
    _ = try k.pending.send(body, .{ .kind = .mcp_message, .owner = owner, .timeout_ms = timeout_ms }, .{ .ctx = r, .func = Relay.onReply });
}
