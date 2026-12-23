//! A thread that reads lines from the host and posts each one to the main
//! thread, in order. Unlike the reader in `cli/input.zig` it reads ahead, so
//! that replies arrive while a turn is running. Not a runtime job: nothing can
//! interrupt a blocked read.

const LineReader = @This();

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const envelope = @import("envelope.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_input_line_bytes = 64 << 20;
/// Lines that were read but not handled yet. Replies do not count.
pub const max_queued_lines = 1024;

pub const Received = union(enum) {
    /// Without the line break. Valid during the call.
    line: []const u8,
    /// The line is longer than the limit; this many bytes were read.
    too_long: usize,
    /// The input ended or cannot be read any more.
    end,
};

/// Main thread.
pub const Handler = struct {
    ptr: *anyopaque,
    func: *const fn (*anyopaque, Received) void,
};

rt: *c.Runtime,
file: Io.File,
handler: Handler,
limit: usize = max_input_line_bytes,
slots: Io.Semaphore = .{ .permits = max_queued_lines },
thread: ?std.Thread = null,
/// The thread has exited or is about to; `join` will not block.
ended: bool = false,
last: Message = undefined,

const Message = struct {
    r: *LineReader,
    node: c.Runtime.Node,
    received: Received,
    /// Occupies a slot.
    counted: bool,

    fn onMain(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const m: *Message = @ptrCast(@alignCast(ctx.?));
        if (m.received != .line) m.r.ended = true;
        m.r.handler.func(m.r.handler.ptr, m.received);
        if (m.counted) m.r.slots.post(m.r.rt.io);
    }

    fn dispose(node: *c.Runtime.Node, rt: *c.Runtime) void {
        const m: *Message = @fieldParentPtr("node", node);
        rt.gpa.free(m.received.line);
        rt.gpa.destroy(m);
    }
};

/// The reader must not move or be freed until `end` or `too_long` was handled
/// and `join` returned.
pub fn start(r: *LineReader) std.Thread.SpawnError!void {
    r.thread = try std.Thread.spawn(.{}, run, .{r});
}

/// Only after `ended` is set.
pub fn join(r: *LineReader) void {
    if (r.thread) |t| t.join();
    r.thread = null;
}

fn run(r: *LineReader) void {
    // Running out of memory ends the input like a line that is too long.
    r.finish(r.loop() catch .{ .too_long = 0 });
}

fn loop(r: *LineReader) Allocator.Error!Received {
    const gpa = r.rt.gpa;
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(gpa);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = r.file.readStreaming(r.rt.io, &.{&buf}) catch break;
        var rest: []const u8 = buf[0..n];
        while (std.mem.findScalar(u8, rest, '\n')) |end| {
            try pending.appendSlice(gpa, rest[0..end]);
            rest = rest[end + 1 ..];
            if (pending.items.len > r.limit) return .{ .too_long = pending.items.len };
            try r.deliver(pending.items);
            pending.clearRetainingCapacity();
        }
        try pending.appendSlice(gpa, rest);
        if (pending.items.len > r.limit) return .{ .too_long = pending.items.len };
        // One huge line should not keep its memory for the whole session.
        if (rest.len == 0 and pending.capacity > 1 << 20) pending.clearAndFree(gpa);
    }
    if (pending.items.len > 0) try r.deliver(pending.items);
    return .end;
}

fn deliver(r: *LineReader, line: []const u8) Allocator.Error!void {
    const gpa = r.rt.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const counted = envelope.classify(arena.allocator(), line) == .ordinary;
    if (counted) r.slots.waitUncancelable(r.rt.io);
    const m = try gpa.create(Message);
    errdefer gpa.destroy(m);
    m.* = .{ .r = r, .node = undefined, .received = .{ .line = try gpa.dupe(u8, line) }, .counted = counted };
    m.node = .{ .cont = .{ .ctx = m, .func = Message.onMain }, .dispose = Message.dispose };
    r.rt.post(&m.node);
}

fn finish(r: *LineReader, x: Received) void {
    r.last = .{ .r = r, .node = undefined, .received = x, .counted = false };
    r.last.node = .{ .cont = .{ .ctx = &r.last, .func = Message.onMain } };
    r.rt.post(&r.last.node);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const Recorder = struct {
    out: std.ArrayList(u8) = .empty,
    lines: usize = 0,

    fn on(ptr: *anyopaque, x: Received) void {
        const s: *Recorder = @ptrCast(@alignCast(ptr));
        switch (x) {
            .line => |l| {
                s.lines += 1;
                if (l.len < 40) s.out.print(testing.allocator, "[{s}]", .{l}) catch {};
            },
            .too_long => |n| s.out.print(testing.allocator, "long {d}", .{n}) catch {},
            .end => s.out.appendSlice(testing.allocator, "end") catch {},
        }
    }

    fn read(s: *Recorder, data: []const u8, limit: usize) !void {
        const t: c.Runtime.Testing = try .init();
        defer t.deinit();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(t.rt.io, .{ .sub_path = "in", .data = data });
        const file = try tmp.dir.openFile(t.rt.io, "in", .{});
        defer file.close(t.rt.io);
        var r: LineReader = .{ .rt = t.rt, .file = file, .handler = .{ .ptr = s, .func = on }, .limit = limit };
        try r.start();
        t.rt.pumpUntil(&r.ended);
        r.join();
    }
};

test "LineReader: only line feeds end a line, and the last one needs none" {
    var s: Recorder = .{};
    defer s.out.deinit(testing.allocator);
    try s.read("one\r\n\nt\u{2028}wo\nlast", 100);
    try testing.expectEqualStrings("[one\r][][t\u{2028}wo][last]end", s.out.items);
}

test "LineReader: a line over the limit ends the input" {
    var s: Recorder = .{};
    defer s.out.deinit(testing.allocator);
    try s.read("ok\n123456789\nnever\n", 8);
    try testing.expectEqualStrings("[ok]long 9", s.out.items);
}

test "LineReader: more lines than slots, all in order" {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    const total = max_queued_lines * 2 + 5;
    for (0..total) |_| try data.appendSlice(testing.allocator, "{\"type\":\"user\",\"padding\":\"0123456789012345678901234567890\"}\n");
    var s: Recorder = .{};
    defer s.out.deinit(testing.allocator);
    try s.read(data.items, 1000);
    try testing.expectEqual(total, s.lines);
    try testing.expectEqualStrings("end", s.out.items);
}

test "LineReader: replies pass while every slot is taken" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var s: Recorder = .{};
    defer s.out.deinit(testing.allocator);
    var r: LineReader = .{ .rt = t.rt, .file = undefined, .handler = .{ .ptr = &s, .func = Recorder.on }, .slots = .{ .permits = 0 } };
    try r.deliver("{\"type\":\"control_response\",\"response\":{}}"); // would block if it needed a slot
    r.finish(.end);
    t.rt.pumpUntil(&r.ended);
    try testing.expectEqual(1, s.lines);
}
