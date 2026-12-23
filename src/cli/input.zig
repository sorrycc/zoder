//! Reads user input: all of stdin as text, or stream-json lines one by one.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_text_bytes = 8 << 20;
pub const max_line_bytes = 32 << 20;

/// How long to wait for the first byte of stdin when there is a prompt.
pub const silence_ms = 3_000;

/// Reads `file` to its end. With `patience`, gives up when nothing at all
/// arrives in that many milliseconds: a pipe inherited from a program that
/// neither writes to it nor closes it would block for ever.
pub fn readText(arena: Allocator, io: Io, file: Io.File, patience: ?u31) error{ OutOfMemory, TooLong, ReadFailed, Silent }![]const u8 {
    if (patience) |ms| {
        var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, ms) catch 1; // then the read decides
        if (ready == 0) return error.Silent;
    }
    var buf: [64 * 1024]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |e| switch (e) {
            error.EndOfStream => return out.items,
            else => return error.ReadFailed,
        };
        if (out.items.len + n > max_text_bytes) return error.TooLong;
        try out.appendSlice(arena, buf[0..n]);
    }
}

// ---- stream-json lines ------------------------------------------------------

pub const Line = union(enum) {
    /// Nothing to submit.
    skip,
    /// Text blocks of a user message, at least one of them not empty.
    user: []const types.Block,
    /// Not JSON.
    malformed,
    /// A message this program cannot process.
    rejected: []const u8,
};

pub const image_text = "Image input is not supported by qodercli-zig.";
const block_text = "Invalid stream-json user content block";

pub const Content = union(enum) {
    /// Empty or not a message.
    skip,
    user: []const types.Block,
    /// The type of a block that cannot be processed.
    unsupported: []const u8,
};

/// The content of one user message from an SDK.
pub fn parseContent(arena: Allocator, content: json.Value) Allocator.Error!Content {
    var blocks: std.ArrayList(types.Block) = .empty;
    var spoke = false;
    switch (content) {
        .string => |s| {
            spoke = s.len > 0;
            try blocks.append(arena, .{ .text = .{ .text = s } });
        },
        .array => |xs| for (xs.items) |x| {
            const text = json.asStr(x) orelse blk: {
                const text = json.get(x, "text") orelse .null;
                const kind = json.strOr(x, "type", "unknown");
                if (!std.mem.eql(u8, kind, "text") or text != .string) return .{ .unsupported = kind };
                break :blk text.string;
            };
            spoke = spoke or text.len > 0;
            try blocks.append(arena, .{ .text = .{ .text = text } });
        },
        else => {},
    }
    return if (spoke) .{ .user = blocks.items } else .skip;
}

/// Total: any input yields one of the cases.
pub fn parseLine(arena: Allocator, raw: []const u8) Allocator.Error!Line {
    const line = util.trimSpace(raw);
    if (line.len == 0) return .skip;
    const v = json.parse(arena, line) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .malformed;
    if (!std.mem.eql(u8, json.str(v, "type"), "user")) return .skip;
    const content = json.get(json.get(v, "message") orelse .null, "content") orelse return .skip;
    var blocks: std.ArrayList(types.Block) = .empty;
    var spoke = false;
    switch (content) {
        .string => |s| {
            spoke = s.len > 0;
            try blocks.append(arena, .{ .text = .{ .text = s } });
        },
        .array => |xs| for (xs.items) |x| {
            const text = json.asStr(x) orelse blk: {
                const kind = json.str(x, "type");
                if (std.mem.eql(u8, kind, "image")) return .{ .rejected = image_text };
                const text = json.get(x, "text") orelse .null;
                if (!std.mem.eql(u8, kind, "text") or text != .string) return .{ .rejected = block_text };
                break :blk text.string;
            };
            spoke = spoke or text.len > 0;
            try blocks.append(arena, .{ .text = .{ .text = text } });
        },
        else => return .skip,
    }
    return if (spoke) .{ .user = blocks.items } else .skip;
}

/// A thread that reads stdin line by line and hands each line to the main
/// thread. It waits for `next` before it reads on, so unread input stays in
/// the pipe. Not a runtime job: a blocked read cannot be interrupted.
pub const LineReader = struct {
    rt: *c.Runtime,
    file: Io.File,
    /// Main thread. The line is valid until `next` is called.
    on_line: *const fn (*LineReader, Received) void,
    limit: usize = max_line_bytes,
    node: c.Runtime.Node = undefined,
    received: Received = .end,
    ready: Io.Semaphore = .{},
    thread: ?std.Thread = null,
    /// The thread has exited or is about to.
    ended: bool = false,

    pub const Received = union(enum) { line: []const u8, too_long, end };

    pub fn start(r: *LineReader) std.Thread.SpawnError!void {
        r.thread = try std.Thread.spawn(.{}, loop, .{r});
    }

    pub fn next(r: *LineReader) void {
        r.ready.post(r.rt.io);
    }

    /// Only after `end` or `too_long` was received.
    pub fn join(r: *LineReader) void {
        if (r.thread) |t| t.join();
        r.thread = null;
    }

    fn loop(r: *LineReader) void {
        const io = r.rt.io;
        const gpa = r.rt.gpa;
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(gpa);
        var start_at: usize = 0;
        var scanned: usize = 0; // no line break before this
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            if (std.mem.findScalarPos(u8, pending.items, scanned, '\n')) |end| {
                r.deliver(.{ .line = std.mem.trimEnd(u8, pending.items[start_at..end], "\r") });
                r.ready.waitUncancelable(io);
                start_at = end + 1;
                scanned = start_at;
                continue;
            }
            pending.replaceRangeAssumeCapacity(0, start_at, &.{});
            start_at = 0;
            scanned = pending.items.len;
            if (pending.items.len > r.limit) return r.deliver(.too_long);
            const n = r.file.readStreaming(io, &.{&buf}) catch break;
            pending.appendSlice(gpa, buf[0..n]) catch return r.deliver(.too_long);
        }
        if (pending.items.len > 0) {
            r.deliver(.{ .line = std.mem.trimEnd(u8, pending.items, "\r") });
            r.ready.waitUncancelable(io);
        }
        r.deliver(.end);
    }

    fn deliver(r: *LineReader, x: Received) void {
        r.received = x;
        r.node = .{ .cont = .{ .ctx = r, .func = onMain } };
        r.rt.post(&r.node);
    }

    fn onMain(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const r: *LineReader = @ptrCast(@alignCast(ctx.?));
        if (r.received != .line) r.ended = true;
        r.on_line(r, r.received);
    }
};

// ---- tests ------------------------------------------------------------------

test "headless input: lines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "",                                                 "  ",                                                   "[]",
        "1",                                                "null",                                                 "{\"type\":\"x\"}",
        "{\"type\":\"user\"}",                              "{\"type\":\"user\",\"message\":{}}",                   "{\"type\":\"user\",\"message\":{\"content\":\"\"}}",
        "{\"type\":\"user\",\"message\":{\"content\":[]}}", "{\"type\":\"user\",\"message\":{\"content\":[\"\"]}}", "{\"type\":\"user\",\"message\":{\"content\":null}}",
    }) |s| try std.testing.expect(try parseLine(a, s) == .skip);
    for ([_][]const u8{ "{", "x", "{}}", "\xff" }) |s| try std.testing.expect(try parseLine(a, s) == .malformed);
    const two = (try parseLine(a, " {\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"a\"},\"b\"]}} ")).user;
    try std.testing.expectEqualStrings("b", two[1].text.text);
    try std.testing.expectEqualStrings(image_text, (try parseLine(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"image\"}]}}")).rejected);
    try std.testing.expectEqualStrings(block_text, (try parseLine(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"text\"}]}}")).rejected);
}

test "headless input: a silent stdin" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(0, std.c.pipe(&fds));
    const in: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const out: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer in.close(io);
    try std.testing.expectError(error.Silent, readText(gpa, io, in, 20));
    try out.writeStreamingAll(io, "data");
    out.close(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqualStrings("data", try readText(arena.allocator(), io, in, 20));
    // An end without data is not silence.
    try std.testing.expectEqualStrings("", try readText(arena.allocator(), io, in, 20));
}

test "headless input: reader keeps lines apart and ends" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.rt.io, .{ .sub_path = "in", .data = "one\r\n\ntwo\nlast" });
    const file = try tmp.dir.openFile(t.rt.io, "in", .{});
    defer file.close(t.rt.io);
    const S = struct {
        var out: std.ArrayList(u8) = .empty;
        fn on(r: *LineReader, x: LineReader.Received) void {
            switch (x) {
                .line => |l| {
                    out.print(std.testing.allocator, "[{s}]", .{l}) catch {};
                    r.next();
                },
                .too_long => out.appendSlice(std.testing.allocator, "!") catch {},
                .end => {},
            }
        }
    };
    defer S.out.deinit(std.testing.allocator);
    var r: LineReader = .{ .rt = t.rt, .file = file, .on_line = S.on };
    try r.start();
    t.rt.pumpUntil(&r.ended);
    r.join();
    try std.testing.expectEqualStrings("[one][][two][last]", S.out.items);
}

test "fuzz headless input" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, s: *std.testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var buf: [1024]u8 = undefined;
            _ = try parseLine(arena.allocator(), buf[0..s.slice(&buf)]);
        }
    }.one, .{ .corpus = &.{"{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"a\"},\"b\"]}}"} });
}
