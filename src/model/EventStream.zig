//! Carries the events of one request from its worker to the main thread. The
//! queue is bounded: a worker that gets too far ahead waits. Many events share
//! one completion, so small deltas do not flood the runtime.

const EventStream = @This();

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

rt: *c.Runtime,
sink: c.EventSink,
cancel: *const c.Cancel,
node: c.Runtime.Node = undefined,
mutex: Io.Mutex = .init,
queue: std.ArrayList(types.Event) = .empty,
queued_bytes: usize = 0,
posted: bool = false,

const max_queued_bytes = 4 << 20;

pub fn init(rt: *c.Runtime, sink: c.EventSink, cancel: *const c.Cancel) EventStream {
    return .{ .rt = rt, .sink = sink, .cancel = cancel };
}

pub fn deinit(s: *EventStream) void {
    s.queue.deinit(s.rt.gpa);
}

/// Worker thread. Blocks while the queue is full. The final event (complete
/// or failed) must be pushed last and exactly once.
pub fn push(s: *EventStream, event: types.Event) error{OutOfMemory}!void {
    const io = s.rt.io;
    const bytes = @sizeOf(types.Event) + eventBytes(event);
    while (true) {
        s.mutex.lockUncancelable(io);
        // The final event always fits, so a canceled request still ends.
        if (s.queued_bytes == 0 or s.queued_bytes + bytes <= max_queued_bytes or isFinal(event)) break;
        s.mutex.unlock(io);
        s.cancel.sleep(io, 5) catch return; // dropped: the request is over
    }
    defer s.mutex.unlock(io);
    try s.queue.append(s.rt.gpa, event);
    s.queued_bytes += bytes;
    if (s.posted) return;
    s.posted = true;
    s.node = .{ .cont = .{ .ctx = s, .func = drain } };
    s.rt.post(&s.node);
}

fn drain(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
    const s: *EventStream = @ptrCast(@alignCast(ctx.?));
    s.mutex.lockUncancelable(rt.io);
    var batch = s.queue;
    s.queue = .empty;
    s.queued_bytes = 0;
    s.posted = false;
    s.mutex.unlock(rt.io);
    defer batch.deinit(rt.gpa);
    const sink = s.sink;
    for (batch.items) |e| sink.func(sink.ctx, rt, e);
}

pub fn isFinal(e: types.Event) bool {
    return e == .message_complete or e == .failed;
}

fn eventBytes(e: types.Event) usize {
    return switch (e) {
        .block_delta => |d| switch (d.delta) {
            inline else => |s| s.len,
        },
        else => 0,
    };
}
