// Adapted from oi dafb92a, MIT (see THIRD_PARTY_NOTICES.md).
//! Incremental Server-Sent Events parser (WHATWG event-stream subset):
//! `event:` and `data:` fields, multi-line data, CRLF tolerance, comments.
//! Lines and events have size limits, and the handler can stop the stream.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_line_bytes = 16 << 20;
pub const max_event_bytes = 32 << 20;

pub const Error = error{
    OutOfMemory,
    /// A line or an event is larger than allowed.
    ProtocolLimit,
    /// The handler returned false.
    HandlerStopped,
};

pub const Handler = struct {
    ctx: *anyopaque,
    /// Returns false to stop reading.
    func: *const fn (ctx: *anyopaque, event: []const u8, data: []const u8) bool,
};

pub const Parser = struct {
    gpa: Allocator,
    handler: Handler,
    line_limit: usize = max_line_bytes,
    event_limit: usize = max_event_bytes,
    line: std.ArrayList(u8) = .empty,
    event: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    n_data: usize = 0,

    pub fn init(gpa: Allocator, handler: Handler) Parser {
        return .{ .gpa = gpa, .handler = handler };
    }

    pub fn deinit(p: *Parser) void {
        p.line.deinit(p.gpa);
        p.event.deinit(p.gpa);
        p.data.deinit(p.gpa);
    }

    pub fn feed(p: *Parser, chunk: []const u8) Error!void {
        var rest = chunk;
        while (std.mem.findScalar(u8, rest, '\n')) |i| {
            if (p.line.items.len == 0) {
                const line = rest[0..i];
                rest = rest[i + 1 ..];
                try p.processLine(line);
            } else {
                try p.buffer(rest[0..i]);
                rest = rest[i + 1 ..];
                defer p.line.clearRetainingCapacity();
                try p.processLine(p.line.items);
            }
        }
        if (rest.len > 0) try p.buffer(rest);
    }

    /// Flushes a trailing event that was not terminated by a blank line.
    pub fn finish(p: *Parser) Error!void {
        if (p.line.items.len > 0) {
            defer p.line.clearRetainingCapacity();
            try p.processLine(p.line.items);
        }
        try p.processLine("");
    }

    fn buffer(p: *Parser, bytes: []const u8) Error!void {
        if (p.line.items.len + bytes.len > p.line_limit) return error.ProtocolLimit;
        try p.line.appendSlice(p.gpa, bytes);
    }

    fn processLine(p: *Parser, raw: []const u8) Error!void {
        if (raw.len > p.line_limit) return error.ProtocolLimit;
        const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        if (line.len == 0) {
            const fire = p.n_data > 0;
            p.n_data = 0;
            defer {
                p.event.clearRetainingCapacity();
                p.data.clearRetainingCapacity();
            }
            if (!fire) return;
            const name = if (p.event.items.len > 0) p.event.items else "message";
            if (!p.handler.func(p.handler.ctx, name, p.data.items)) return error.HandlerStopped;
            return;
        }
        if (line[0] == ':') return;
        var field = line;
        var value: []const u8 = "";
        if (std.mem.findScalar(u8, line, ':')) |i| {
            field = line[0..i];
            value = line[i + 1 ..];
            if (std.mem.startsWith(u8, value, " ")) value = value[1..];
        }
        if (std.mem.eql(u8, field, "event")) {
            p.event.clearRetainingCapacity();
            try p.event.appendSlice(p.gpa, value);
        } else if (std.mem.eql(u8, field, "data")) {
            if (p.data.items.len + value.len + 1 > p.event_limit) return error.ProtocolLimit;
            if (p.n_data > 0) try p.data.append(p.gpa, '\n');
            try p.data.appendSlice(p.gpa, value);
            p.n_data += 1;
        }
    }
};

const Collect = struct {
    buf: std.ArrayList(u8) = .empty,
    stop_at: []const u8 = "",

    fn handler(c: *Collect) Handler {
        return .{ .ctx = c, .func = on };
    }
    fn on(ctx: *anyopaque, event: []const u8, data: []const u8) bool {
        const c: *Collect = @ptrCast(@alignCast(ctx));
        c.buf.print(std.testing.allocator, "[{s}|{s}]", .{ event, data }) catch {};
        return c.stop_at.len == 0 or !std.mem.eql(u8, data, c.stop_at);
    }
};

test "sse: every split point gives the same events" {
    const input = "event: a\r\ndata: 1\ndata: 2\n\n: comment\ndata: x\n\nid: 7\ndata\n\ndata: tail";
    const want = "[a|1\n2][message|x][message|][message|tail]";
    for (0..input.len + 1) |split| {
        var c: Collect = .{};
        defer c.buf.deinit(std.testing.allocator);
        var p: Parser = .init(std.testing.allocator, c.handler());
        defer p.deinit();
        try p.feed(input[0..split]);
        try p.feed(input[split..]);
        try p.finish();
        try std.testing.expectEqualStrings(want, c.buf.items);
    }
}

test "sse: limits and stopping" {
    var c: Collect = .{ .stop_at = "[DONE]" };
    defer c.buf.deinit(std.testing.allocator);
    var p: Parser = .init(std.testing.allocator, c.handler());
    defer p.deinit();
    try std.testing.expectError(error.HandlerStopped, p.feed("data: 1\n\ndata: [DONE]\n\ndata: 2\n\n"));
    try std.testing.expectEqualStrings("[message|1][message|[DONE]]", c.buf.items);

    p.line_limit = 10;
    p.event_limit = 12;
    try std.testing.expectError(error.ProtocolLimit, p.feed("data: 0123456789"));
    p.line.clearRetainingCapacity();
    try std.testing.expectError(error.ProtocolLimit, p.feed("data: 0123456789\n"));
    try p.feed("data: 1234\ndata: 1234\n");
    try std.testing.expectError(error.ProtocolLimit, p.feed("data: 1234\n"));
}

test "fuzz sse" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, s: *std.testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const input = buf[0..s.slice(&buf)];
            const split = if (input.len == 0) 0 else input[0] % input.len;
            var whole: Collect = .{};
            defer whole.buf.deinit(std.testing.allocator);
            var parts: Collect = .{};
            defer parts.buf.deinit(std.testing.allocator);
            var a: Parser = .init(std.testing.allocator, whole.handler());
            defer a.deinit();
            var b: Parser = .init(std.testing.allocator, parts.handler());
            defer b.deinit();
            try a.feed(input);
            try a.finish();
            try b.feed(input[0..split]);
            try b.feed(input[split..]);
            try b.finish();
            try std.testing.expectEqualStrings(whole.buf.items, parts.buf.items);
        }
    }.one, .{ .corpus = &.{"event: a\r\ndata: 1\n\n: c\ndata: 2"} });
}
