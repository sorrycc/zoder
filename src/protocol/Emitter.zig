//! The only writer of stdout. Decides per output format which frames appear,
//! writes whole lines and flushes each one. Main thread only.

const Emitter = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const frames = @import("frames.zig");
const Allocator = std.mem.Allocator;

pub const Format = enum { text, json, @"stream-json" };

rt: *c.Runtime,
writer: *std.Io.Writer,
format: Format,
expose_usage: bool,
/// Where `writer` writes to; tells why writing failed.
file: ?*const std.Io.File.Writer = null,
/// The reader went away or writing failed; nothing more is written.
broken: bool = false,
/// Set together with `broken` when output was lost although somebody wanted it.
lost: ?anyerror = null,
/// Set together with `broken` when a line was too long to send.
oversized: bool = false,
/// Called once, before the first frame of the conversation.
before_messages: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque) void } = null,
announced: bool = false,

pub const max_frame_bytes = 16 << 20;

pub fn output(e: *Emitter) c.Output {
    return .{ .ptr = e, .emit = emitErased };
}

fn emitErased(ptr: *anyopaque, scope: *const c.Scope, f: c.Frame) void {
    const e: *Emitter = @ptrCast(@alignCast(ptr));
    e.emit(scope, f);
}

pub fn emit(e: *Emitter, scope: *const c.Scope, f: c.Frame) void {
    if (e.broken) return;
    if (e.format != .@"stream-json" and f != .result) return;
    switch (f) {
        .init => e.announced = true,
        .user_replay => {},
        else => if (e.announced) if (e.before_messages) |x| {
            const sub = if (f == .system) json.str(f.system, "subtype") else "";
            const other = f == .system and !std.mem.eql(u8, sub, "compact_boundary") and !std.mem.eql(u8, sub, "image_omitted");
            if (!other) {
                e.before_messages = null;
                x.func(x.ptr);
            }
        },
    }
    var arena: std.heap.ArenaAllocator = .init(e.rt.gpa);
    defer arena.deinit();
    // Losing output silently would be worse than stopping.
    e.write(arena.allocator(), scope, f) catch |err| e.stop(err);
}

fn stop(e: *Emitter, err: anyerror) void {
    e.broken = true;
    const cause = if (err != error.WriteFailed) err else if (e.file) |f| f.err orelse err else error.BrokenPipe;
    // A closed stdout has no reader either.
    if (cause != error.BrokenPipe and cause != error.NotOpenForWriting) e.lost = cause;
    e.rt.root_cancel.set();
}

/// Writes a control envelope. Only with stream-json, where every line is JSON.
pub fn control(e: *Emitter, v: json.Value) void {
    if (e.broken) return;
    std.debug.assert(e.format == .@"stream-json");
    e.writeLine(v) catch |err| e.stop(err);
}

fn writeLine(e: *Emitter, v: json.Value) !void {
    if (json.encodedLen(v) > max_frame_bytes) {
        e.oversized = true;
        return error.FrameTooLarge;
    }
    try json.write(e.writer, v, .{ .sort_keys = false });
    try e.writer.writeByte('\n');
    try e.writer.flush();
}

fn write(e: *Emitter, arena: Allocator, scope: *const c.Scope, f: c.Frame) !void {
    if (e.format == .text) {
        const r = f.result;
        if (r.outcome == .end_turn) {
            try e.writer.writeAll(r.text);
            if (!std.mem.endsWith(u8, r.text, "\n")) try e.writer.writeByte('\n');
        } else try e.writer.writeAll(try frames.errorText(arena, r.*));
        return e.writer.flush();
    }
    const encoder: frames.Encoder = .{ .arena = arena, .io = e.rt.io, .scope = scope, .expose_usage = e.expose_usage };
    var list: std.ArrayList(json.Value) = .empty;
    try encoder.encode(f, &list);
    for (list.items) |v| try e.writeLine(v);
}

/// `QODER_EXPOSE_TOKEN_USAGE`
pub fn exposesUsage(env: *const std.process.Environ.Map) bool {
    const v = std.mem.trim(u8, env.get("QODER_EXPOSE_TOKEN_USAGE") orelse return false, " \t\r\n");
    for ([_][]const u8{ "1", "true", "yes" }) |s| if (std.ascii.eqlIgnoreCase(s, v)) return true;
    return false;
}

test "frames emitter: formats and broken output" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var scope: c.Scope = undefined;
    scope.session_id = "S";
    scope.parent_tool_use_id = null;
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var e: Emitter = .{ .rt = t.rt, .writer = &w, .format = .text, .expose_usage = false };
    const ok: c.TurnResult = .{ .outcome = .end_turn, .text = "hello" };
    const bad: c.TurnResult = .{ .outcome = .max_turns, .max_turns = 2 };
    e.emit(&scope, .{ .synthetic = "hidden" });
    e.emit(&scope, .{ .result = &ok });
    e.emit(&scope, .{ .result = &bad });
    try std.testing.expectEqualStrings("hello\nReached maximum number of turns (2)", w.buffered());

    w = .fixed(&buf);
    e.format = .@"stream-json";
    e.emit(&scope, .{ .synthetic = "x" });
    e.emit(&scope, .{ .result = &ok });
    var lines = std.mem.splitScalar(u8, w.buffered(), '\n');
    var n: usize = 0;
    while (lines.next()) |line| if (line.len > 0) {
        n += 1;
        const parsed = try std.json.parseFromSlice(json.Value, std.testing.allocator, line, .{});
        parsed.deinit();
    };
    try std.testing.expectEqual(2, n);

    var small: [8]u8 = undefined;
    w = .fixed(&small);
    e.emit(&scope, .{ .result = &ok });
    try std.testing.expect(e.broken and e.lost == null and t.rt.root_cancel.requested());
}

test "frames emitter: a failed write is not a reader that left" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var scope: c.Scope = undefined;
    scope.session_id = "S";
    scope.parent_tool_use_id = null;
    const io = std.testing.io;
    const r: c.TurnResult = .{ .outcome = .end_turn, .text = "hello" };
    for ([_]struct { std.Io.File.Writer.Error, ?anyerror }{
        .{ error.NoSpaceLeft, error.NoSpaceLeft },
        .{ error.BrokenPipe, null },
        .{ error.NotOpenForWriting, null },
    }) |x| {
        var small: [2]u8 = undefined;
        var w: std.Io.Writer = .fixed(&small);
        var file: std.Io.File.Writer = .initStreaming(.stdout(), io, &.{});
        file.err = x[0];
        var e: Emitter = .{ .rt = t.rt, .writer = &w, .format = .text, .expose_usage = false, .file = &file };
        e.emit(&scope, .{ .result = &r });
        try std.testing.expect(e.broken);
        try std.testing.expectEqual(x[1], e.lost);
    }
}

test "frames emitter: control lines, and one that is too long" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var e: Emitter = .{ .rt = t.rt, .writer = &w, .format = .@"stream-json", .expose_usage = false };
    e.control(.{ .string = "a" });
    try std.testing.expectEqualStrings("\"a\"\n", w.buffered());
    const long = try std.testing.allocator.alloc(u8, max_frame_bytes);
    defer std.testing.allocator.free(long);
    @memset(long, 'x');
    e.control(.{ .string = long });
    // Not even a part of it is written.
    try std.testing.expectEqualStrings("\"a\"\n", w.buffered());
    try std.testing.expect(e.oversized and e.broken and t.rt.root_cancel.requested());
}
