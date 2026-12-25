//! The control channel to the SDK host: reads and routes its lines, sends
//! requests and matches the replies. What a request means is up to the
//! session; see `cli/control_session.zig`. Main thread only.

const Control = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const envelope = @import("envelope.zig");
const Emitter = @import("Emitter.zig");
const LineReader = @import("LineReader.zig");
const Pending = @import("Pending.zig");

pub const Event = union(enum) {
    user: json.Value,
    request: envelope.Request,
    /// The host takes back a request of its own.
    cancelled: []const u8,
    /// The input is broken; nothing after it can be trusted. The text names
    /// the line but does not quote it.
    broken: []const u8,
    /// End of the input.
    end,
};

/// The event is valid only during the call.
pub const Handler = struct {
    ptr: *anyopaque,
    func: *const fn (*anyopaque, Event) void,
};

rt: *c.Runtime,
emitter: *Emitter,
handler: Handler,
pending: Pending,
/// Lives outside: its thread can outlast this object.
reader: ?*LineReader = null,
lines: usize = 0,
/// The host can still send lines.
open: bool = true,
/// Only replies count; stdin is not where the prompt comes from.
replies_only: bool = false,
/// Plain `--input-format stream-json` without an SDK host.
headless_stream: bool = false,

pub fn init(k: *Control, rt: *c.Runtime, emitter: *Emitter, handler: Handler) void {
    k.* = .{
        .rt = rt,
        .emitter = emitter,
        .handler = handler,
        .pending = .{ .rt = rt, .sink = .{ .ptr = emitter, .write = write } },
    };
}

pub fn deinit(k: *Control) void {
    k.pending.deinit();
}

fn write(ptr: *anyopaque, v: json.Value) void {
    const e: *Emitter = @ptrCast(@alignCast(ptr));
    e.control(v);
}

pub fn start(k: *Control, file: std.Io.File) error{ OutOfMemory, NoThread }!void {
    const r = try std.heap.page_allocator.create(LineReader);
    errdefer std.heap.page_allocator.destroy(r);
    r.* = .{ .rt = k.rt, .file = file, .handler = .{ .ptr = k, .func = onReceived } };
    r.start() catch return error.NoThread;
    k.reader = r;
}

/// Frees the reader. False: its thread is stuck in a read, so the process must
/// exit without tearing down the runtime.
pub fn finish(k: *Control) bool {
    const r = k.reader orelse return true;
    if (!r.ended) return false;
    r.join();
    std.heap.page_allocator.destroy(r);
    k.reader = null;
    return true;
}

/// Nobody can answer from now on.
pub fn close(k: *Control, cause: Pending.CancelCause) void {
    k.open = false;
    k.pending.closed = true;
    k.pending.cancelAll(cause);
}

fn onReceived(ptr: *anyopaque, x: LineReader.Received) void {
    const k: *Control = @ptrCast(@alignCast(ptr));
    if (!k.open) return;
    var arena: std.heap.ArenaAllocator = .init(k.rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    switch (x) {
        .end => k.emit(.end),
        .too_long => |n| k.brokenLine(a, k.lines + 1, n),
        .line => |line| {
            k.lines += 1;
            k.route(envelope.parse(a, line) catch .{ .skip = "out of memory" }, a, line);
        },
    }
}

fn emit(k: *Control, e: Event) void {
    k.handler.func(k.handler.ptr, e);
}

fn brokenLine(k: *Control, a: std.mem.Allocator, number: usize, chars: usize) void {
    k.emit(.{ .broken = std.fmt.allocPrint(a, "invalid_stream_json: stream-json input line {d} ({d} chars)", .{ number, chars }) catch "invalid_stream_json" });
}

fn route(k: *Control, x: envelope.Line, a: std.mem.Allocator, line: []const u8) void {
    switch (x) {
        .skip => {},
        .malformed => if (!k.replies_only) k.brokenLine(a, k.lines, util.utf16Len(line)),
        .user => |v| if (!k.replies_only) k.emit(.{ .user = v }),
        .request => |r| if (!k.replies_only) k.emit(.{ .request = r }) else k.unsupported(r.id, r.name),
        .bad_request => |id| if (k.headless_stream) k.unsupportedSubtype(id, "") else k.fail(id, "Malformed control request", null),
        .response => |r| _ = k.pending.settle(r.id, switch (r.result) {
            .success => |v| .{ .success = v },
            .failure => |f| .{ .failure = .{ .message = f.message, .code = f.code } },
        }),
        .cancel => |id| if (!k.pending.cancel(id, .host_cancelled)) k.emit(.{ .cancelled = id }),
    }
}

// ---- answers ----------------------------------------------------------------

/// Replies are small; one that cannot be built would leave the host waiting,
/// so running out of memory here ends the output.
fn send(k: *Control, frame: error{OutOfMemory}!json.Value) void {
    if (frame) |v| k.emitter.control(v) else |_| {
        k.emitter.broken = true;
        k.rt.root_cancel.set();
    }
}

pub fn reply(k: *Control, id: []const u8, data: ?json.Value) void {
    var arena: std.heap.ArenaAllocator = .init(k.rt.gpa);
    defer arena.deinit();
    k.send(envelope.success(arena.allocator(), id, data));
}

pub fn fail(k: *Control, id: []const u8, message: []const u8, code: ?[]const u8) void {
    k.failCoded(id, message, code, null);
}

pub fn failCoded(k: *Control, id: []const u8, message: []const u8, code: ?[]const u8, error_code: ?[]const u8) void {
    var arena: std.heap.ArenaAllocator = .init(k.rt.gpa);
    defer arena.deinit();
    k.send(envelope.failureCoded(arena.allocator(), id, message, code, error_code));
}

pub fn unsupported(k: *Control, id: []const u8, name: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(k.rt.gpa);
    defer arena.deinit();
    k.fail(id, envelope.unsupportedText(arena.allocator(), name) catch "Unsupported control request type", null);
}

pub fn unsupportedSubtype(k: *Control, id: []const u8, name: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(k.rt.gpa);
    defer arena.deinit();
    const msg = std.fmt.allocPrint(arena.allocator(), "Unsupported control request subtype: {s}", .{name}) catch "Unsupported control request subtype: ";
    k.failCoded(id, msg, null, "unsupported_request");
}
