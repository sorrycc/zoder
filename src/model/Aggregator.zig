//! Assembles the block-level events of a decoder into complete blocks and one
//! final response, and produces the public event stream.

const Aggregator = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const errors = @import("errors.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Event = types.Event;

/// All output is allocated here and never freed.
arena: Allocator,
request_id: []const u8 = "",
/// Receives the public events in order.
out: std.ArrayList(Event) = .empty,

id: []const u8 = "",
model: []const u8 = "",
usage: types.Usage = .{},
stop_reason: ?types.StopReason = null,
done: bool = false,
/// How often the server started the message over.
restarts: u32 = 0,
closed: std.AutoArrayHashMapUnmanaged(u32, types.Block) = .empty,
open: std.AutoArrayHashMapUnmanaged(u32, Buffer) = .empty,
/// Events held back while a tool call waits for the stop reason.
held: std.ArrayList(Held) = .empty,
/// Describes the last `error.Protocol` or `error.Failed`.
failure: errors.Failure = .incomplete,

pub const Error = error{
    OutOfMemory,
    /// The stream violates the protocol.
    Protocol,
    /// The server reported an error inside the stream.
    Failed,
};

const Kind = enum { text, thinking, redacted_thinking, tool_use };
const Buffer = struct {
    kind: Kind,
    /// Text, thinking, redacted data or tool arguments.
    body: std.ArrayList(u8) = .empty,
    signature: ?std.ArrayList(u8) = null,
    replay: ?json.Value = null,
    id: []const u8 = "",
    name: []const u8 = "",
    /// Arguments with their missing closers added.
    repaired: ?[]const u8 = null,
};
const Held = union(enum) { event: Event, tool: u32 };

pub fn init(arena: Allocator, request_id: []const u8) Aggregator {
    return .{ .arena = arena, .request_id = request_id };
}

pub fn protocolError(g: *Aggregator, message: []const u8) error{Protocol} {
    g.failure = .{ .malformed = message };
    return error.Protocol;
}

pub fn streamError(g: *Aggregator, message: []const u8, code: ?[]const u8, body: []const u8) error{Failed} {
    g.failure = .{ .stream = .{ .message = message, .code = code, .body = body } };
    return error.Failed;
}

// ---- input from decoders ----------------------------------------------------

pub fn start(g: *Aggregator, id: []const u8, model: []const u8, usage: ?types.Usage) Error!void {
    g.id = try g.arena.dupe(u8, id);
    g.model = try g.arena.dupe(u8, model);
    g.usage = usage orelse .{};
    try g.emit(.{ .message_start = .{ .id = g.id, .model = g.model, .usage = g.usage } });
}

/// Forgets the blocks received so far; the server started the message over.
pub fn restart(g: *Aggregator) void {
    g.restarts += 1;
    g.closed.clearRetainingCapacity();
    g.open.clearRetainingCapacity();
    g.out.clearRetainingCapacity();
}

pub fn openText(g: *Aggregator, index: u32) Error!void {
    try g.openBlock(index, .{ .kind = .text }, .{ .text = .{ .text = "" } });
}

pub fn openThinking(g: *Aggregator, index: u32, replay: ?json.Value) Error!void {
    try g.openBlock(index, .{ .kind = .thinking, .replay = replay }, .{ .thinking = .{ .text = "", .replay = replay } });
}

pub fn openTool(g: *Aggregator, index: u32, id: []const u8, name: []const u8, replay: ?json.Value) Error!void {
    const b: Buffer = .{ .kind = .tool_use, .id = try g.arena.dupe(u8, id), .name = try g.arena.dupe(u8, name), .replay = replay };
    try g.openBlock(index, b, .{ .tool_use = .{ .id = b.id, .name = b.name, .input = json.emptyObject(), .replay = replay } });
}

pub fn openRedacted(g: *Aggregator, index: u32, data: []const u8, replay: ?json.Value) Error!void {
    var b: Buffer = .{ .kind = .redacted_thinking, .replay = replay };
    try b.body.appendSlice(g.arena, data);
    try g.openBlock(index, b, .{ .redacted_thinking = .{ .data = b.body.items, .replay = replay } });
}

fn openBlock(g: *Aggregator, index: u32, b: Buffer, block: types.Block) Error!void {
    if (g.open.getPtr(index)) |old| if (old.repaired != null)
        return g.protocolError("Tool block index reused before pending input was settled");
    try g.open.put(g.arena, index, b);
    try g.emit(.{ .block_start = .{ .index = index, .block = block } });
}

/// Ignored when the block is not open.
pub fn delta(g: *Aggregator, index: u32, d: types.Delta) Error!void {
    const b = g.open.getPtr(index) orelse return;
    if (b.repaired != null) return g.protocolError("Tool input received after content_block_stop");
    const bytes = switch (d) {
        inline else => |s| try g.arena.dupe(u8, s),
    };
    switch (d) {
        .signature => {
            if (b.signature == null) b.signature = .empty;
            try b.signature.?.appendSlice(g.arena, bytes);
        },
        else => try b.body.appendSlice(g.arena, bytes),
    }
    try g.emit(.{ .block_delta = .{ .index = index, .delta = switch (d) {
        .text => .{ .text = bytes },
        .thinking => .{ .thinking = bytes },
        .signature => .{ .signature = bytes },
        .input_json => .{ .input_json = bytes },
    } } });
}

/// `replay`, when given, replaces the reasoning record of a thinking block.
pub fn close(g: *Aggregator, index: u32, replay: ?json.Value) Error!void {
    const b = g.open.getPtr(index) orelse return;
    if (b.repaired != null) return;
    if (replay) |r| b.replay = r;
    if (b.kind == .tool_use) {
        // The arguments were cut off; the call must not run.
        if (g.stop_reason == .max_tokens) return;
        if (g.stop_reason == null or g.stop_reason == .tool_use) {
            if (try repair(g.arena, b.body.items)) |fixed| {
                b.repaired = fixed;
                try g.held.append(g.arena, .{ .tool = index });
                if (g.stop_reason != null) try g.releaseHeld();
                return;
            }
        }
    }
    try g.finishBlock(index);
}

pub fn stop(g: *Aggregator, reason: types.StopReason, usage: ?types.Usage) Error!void {
    g.stop_reason = reason;
    if (usage) |u| g.usage = u;
    try g.releaseHeld();
}

/// Completes the message. Fails when a block is still open, except for tool
/// calls that the output limit cut off.
pub fn finish(g: *Aggregator) Error!void {
    if (g.done) return;
    for (g.open.values()) |b| {
        if (g.stop_reason != .max_tokens or b.kind != .tool_use)
            return g.protocolError("Model stream ended with unclosed content blocks");
    }
    g.done = true;
    try g.emit(.{ .message_complete = try g.response() });
}

// ---- output -----------------------------------------------------------------

/// What arrived so far. Unfinished text and thinking become blocks; tool calls
/// without complete arguments are listed in `abandoned_tools`.
pub fn partial(g: *Aggregator) Allocator.Error!types.Response {
    for (g.open.keys(), g.open.values()) |index, *b| {
        if (b.kind != .tool_use or b.repaired != null) try g.closed.put(g.arena, index, try g.assemble(b));
    }
    var r = try g.response();
    r.stop_reason = null;
    return r;
}

fn response(g: *Aggregator) Allocator.Error!types.Response {
    const Sorter = struct {
        keys: []const u32,
        pub fn lessThan(s: @This(), a: usize, b: usize) bool {
            return s.keys[a] < s.keys[b];
        }
    };
    g.closed.sort(Sorter{ .keys = g.closed.keys() });
    g.open.sort(Sorter{ .keys = g.open.keys() });
    var cut: std.ArrayList(types.CutTool) = .empty;
    for (g.open.values()) |b| {
        if (b.kind == .tool_use and (b.repaired == null or g.stop_reason == .max_tokens) and (b.id.len > 0 or b.name.len > 0))
            try cut.append(g.arena, .{ .id = b.id, .name = b.name });
    }
    return .{
        .id = g.id,
        .model = g.model,
        .blocks = try g.arena.dupe(types.Block, g.closed.values()),
        .stop_reason = g.stop_reason,
        .usage = g.usage,
        .abandoned_tools = cut.items,
        .request_id = g.request_id,
    };
}

fn emit(g: *Aggregator, e: Event) Allocator.Error!void {
    if (g.held.items.len > 0) try g.held.append(g.arena, .{ .event = e }) else try g.out.append(g.arena, e);
}

fn finishBlock(g: *Aggregator, index: u32) Allocator.Error!void {
    const block = try g.assemble(g.open.getPtr(index).?);
    _ = g.open.orderedRemove(index);
    try g.closed.put(g.arena, index, block);
    try g.emit(.{ .block_complete = .{ .index = index, .block = block } });
}

/// The stop reason is known: settle the waiting tool calls.
fn releaseHeld(g: *Aggregator) Allocator.Error!void {
    const held = g.held.items;
    g.held = .empty;
    for (held) |h| switch (h) {
        .event => |e| try g.out.append(g.arena, e),
        .tool => |index| {
            if (g.stop_reason == .max_tokens) continue;
            const b = g.open.getPtr(index).?; // held tools stay open until here
            if (g.stop_reason == .tool_use) {
                const suffix = b.repaired.?[b.body.items.len..];
                b.body = .empty;
                try b.body.appendSlice(g.arena, b.repaired.?);
                try g.out.append(g.arena, .{ .block_delta = .{ .index = index, .delta = .{ .input_json = suffix } } });
            }
            try g.finishBlock(index);
        },
    };
}

fn assemble(g: *Aggregator, b: *const Buffer) Allocator.Error!types.Block {
    // The buffer may grow again after a partial snapshot.
    const body = try g.arena.dupe(u8, b.body.items);
    return switch (b.kind) {
        .text => .{ .text = .{ .text = body } },
        .thinking => .{ .thinking = .{
            .text = body,
            .signature = if (b.signature) |s| try g.arena.dupe(u8, s.items) else null,
            .replay = b.replay,
        } },
        .redacted_thinking => .{ .redacted_thinking = .{ .data = body, .replay = b.replay } },
        .tool_use => blk: {
            const input = try parseToolInput(g.arena, body);
            break :blk .{ .tool_use = .{
                .id = b.id,
                .name = b.name,
                .input = input.value,
                .raw_input = if (input.failed) body else null,
                .replay = b.replay,
            } };
        },
    };
}

// ---- tool arguments ---------------------------------------------------------

pub const unparsed_key = "__qoder_unparsed_tool_input";
const max_raw_chars = 2048;

/// Arguments that are not a JSON object become an object that says so.
pub fn parseToolInput(arena: Allocator, raw: []const u8) Allocator.Error!struct { value: json.Value, failed: bool } {
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return .{ .value = json.emptyObject(), .failed = false };
    var reason: []const u8 = "json_parse";
    if (json.parseOrNull(arena, raw)) |v| {
        if (v == .object) return .{ .value = v, .failed = false };
        reason = "object_required";
    }
    const length = std.unicode.calcUtf16LeLen(raw) catch raw.len;
    var o = json.emptyObject();
    try json.put(arena, &o, unparsed_key, try json.object(arena, .{
        .reason = reason,
        .raw = errors.cutChars(raw, max_raw_chars),
        .length = length,
    }));
    return .{ .value = o, .failed = true };
}

/// The validation error for `input`, if it came from unusable arguments.
pub fn toolInputProblem(input: json.Value) ?[]const u8 {
    const detail = json.get(input, unparsed_key) orelse return null;
    return if (std.mem.eql(u8, json.str(detail, "reason"), "object_required"))
        "INVALID_TOOL_PARAMS: Tool arguments must be a JSON object."
    else
        "JSON_PARSE: Tool arguments are not valid JSON. Submit a complete JSON object.";
}

/// Adds missing closing brackets. null when that is not the only problem.
fn repair(arena: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    var closers: std.ArrayList(u8) = .empty;
    var in_string = false;
    var escaped = false;
    for (raw) |c| {
        if (in_string) {
            if (escaped) escaped = false else if (c == '\\') escaped = true else if (c == '"') in_string = false;
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '{' => try closers.append(arena, '}'),
            '[' => try closers.append(arena, ']'),
            '}', ']' => if (closers.pop() != c) return null,
            else => {},
        }
    }
    if (in_string or closers.items.len == 0) return null;
    std.mem.reverse(u8, closers.items);
    const fixed = try std.mem.concat(arena, u8, &.{ raw, closers.items });
    const v = json.parseOrNull(arena, fixed) orelse return null;
    return if (v == .object) fixed else null;
}

// ---- tests ------------------------------------------------------------------

/// Renders events compactly for tests in this directory.
pub fn dump(a: Allocator, events: []const Event) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (events) |e| switch (e) {
        .message_start => |m| try out.print(a, "start({s},{s},in={d})\n", .{ m.id, m.model, m.usage.input }),
        .block_start => |b| try out.print(a, "open{d} {t}\n", .{ b.index, b.block }),
        .block_delta => |d| switch (d.delta) {
            inline else => |s, tag| try out.print(a, "delta{d} {t} {s}\n", .{ d.index, tag, s }),
        },
        .block_complete => |b| {
            try out.print(a, "block{d} ", .{b.index});
            try dumpBlock(a, &out, b.block);
        },
        .message_complete => |r| {
            try out.print(a, "done {?t} in={d} out={d} read={d} write={d} blocks={d}", .{ r.stop_reason, r.usage.input, r.usage.output, r.usage.cache_read, r.usage.cache_write, r.blocks.len });
            for (r.abandoned_tools) |t| try out.print(a, " cut={s}/{s}", .{ t.id, t.name });
            try out.append(a, '\n');
        },
        .failed => |f| try out.print(a, "failed {t} {s}\n", .{ f.kind, f.message }),
    };
    return out.items;
}

fn dumpBlock(a: Allocator, out: *std.ArrayList(u8), b: types.Block) !void {
    switch (b) {
        .text => |t| try out.print(a, "text({s})", .{t.text}),
        .image => |img| switch (img) {
            .base64 => |x| try out.print(a, "image({s})", .{x.media_type}),
            .url => |u| try out.print(a, "image({s})", .{u}),
        },
        .thinking => |t| try out.print(a, "thinking({s},{s})", .{ t.text, t.signature orelse "-" }),
        .redacted_thinking => |t| try out.print(a, "redacted({s})", .{t.data}),
        .tool_use => |t| try out.print(a, "tool({s},{s},{s})", .{ t.id, t.name, try json.stringify(a, t.input) }),
        .tool_result => |t| try out.print(a, "result({s})", .{t.tool_use_id}),
    }
    const replay = switch (b) {
        .thinking => |t| t.replay,
        .redacted_thinking => |t| t.replay,
        .tool_use => |t| t.replay,
        else => null,
    };
    if (replay) |r| try out.print(a, " replay={s}", .{try json.stringify(a, r)});
    try out.append(a, '\n');
}

test "wire aggregator: repaired arguments wait for the stop reason" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { types.StopReason, []const u8 }{
        .{ .tool_use, "delta0 input_json ]}\nblock0 tool(c,N,{\"a\":[1]})\nopen1 text\nblock1 text()\ndone tool_use in=0 out=0 read=0 write=0 blocks=2\n" },
        .{ .end_turn, "block0 tool(c,N,{\"__qoder_unparsed_tool_input\":{\"length\":7,\"raw\":\"{\\\"a\\\":[1\",\"reason\":\"json_parse\"}})\nopen1 text\nblock1 text()\ndone end_turn in=0 out=0 read=0 write=0 blocks=2\n" },
        .{ .max_tokens, "open1 text\nblock1 text()\ndone max_tokens in=0 out=0 read=0 write=0 blocks=1 cut=c/N\n" },
    }) |case| {
        var g: Aggregator = .init(a, "r");
        try g.start("m", "x", null);
        try g.openTool(0, "c", "N", null);
        try g.delta(0, .{ .input_json = "{\"a\":[1" });
        g.out.clearRetainingCapacity();
        try g.close(0, null);
        try g.openText(1);
        try g.close(1, null);
        try std.testing.expectEqual(0, g.out.items.len);
        try g.stop(case[0], null);
        try g.finish();
        try std.testing.expectEqualStrings(case[1], try dump(a, g.out.items));
    }
}

test "wire aggregator: partial snapshot" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g: Aggregator = .init(a, "r");
    try g.start("m", "x", .{ .input = 3 });
    try g.openText(0);
    try g.delta(0, .{ .text = "hal" });
    try g.openTool(1, "c", "N", null);
    try g.delta(1, .{ .input_json = "{\"a\"" });
    try std.testing.expectError(error.Protocol, g.finish());
    const p = try g.partial();
    try std.testing.expectEqual(1, p.blocks.len);
    try std.testing.expectEqualStrings("hal", p.blocks[0].text.text);
    try std.testing.expectEqualStrings("N", p.abandoned_tools[0].name);
    try std.testing.expect(p.stop_reason == null and p.usage.input == 3);
}

test "wire aggregator: tool input parsing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!(try parseToolInput(a, "  ")).failed);
    const list = try parseToolInput(a, "[1]");
    try std.testing.expectEqualStrings("INVALID_TOOL_PARAMS: Tool arguments must be a JSON object.", toolInputProblem(list.value).?);
    try std.testing.expect(std.mem.startsWith(u8, toolInputProblem((try parseToolInput(a, "{")).value).?, "JSON_PARSE"));
    try std.testing.expect(toolInputProblem(json.emptyObject()) == null);
}
