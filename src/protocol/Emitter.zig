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
/// The reader went away; nothing more is written.
broken: bool = false,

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
    var arena: std.heap.ArenaAllocator = .init(e.rt.gpa);
    defer arena.deinit();
    e.write(arena.allocator(), scope, f) catch {
        // Losing output silently would be worse than stopping.
        e.broken = true;
        e.rt.root_cancel.set();
    };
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
    for (list.items) |v| {
        try json.write(e.writer, v, .{ .sort_keys = false });
        try e.writer.writeByte('\n');
        try e.writer.flush();
    }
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
    try std.testing.expect(e.broken and t.rt.root_cancel.requested());
}
