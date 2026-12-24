//! Helpers shared by the four wire protocols.

const std = @import("std");
const json = @import("../../base/json.zig");
const providers = @import("../../config/providers.zig");
const types = @import("../types.zig");
const Aggregator = @import("../Aggregator.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

pub const EncodeError = error{
    OutOfMemory,
    /// The protocol cannot express a configured parameter.
    Unsupported,
};

/// Builds a JSON object field by field, in insertion order.
pub const Object = struct {
    arena: Allocator,
    map: json.ObjectMap = .empty,

    pub fn put(o: *Object, key: []const u8, v: anytype) Allocator.Error!void {
        try o.map.put(o.arena, key, try json.from(o.arena, v));
    }

    pub fn putOptional(o: *Object, key: []const u8, v: anytype) Allocator.Error!void {
        if (v) |x| try o.put(key, x);
    }

    pub fn value(o: Object) Value {
        return .{ .object = o.map };
    }

    pub fn text(o: Object) Allocator.Error![]const u8 {
        return json.stringifyOpts(o.arena, o.value(), .{ .sort_keys = false });
    }
};

/// Whole numbers are written without a fraction.
pub fn number(v: ?f64) ?Value {
    const f = v orelse return null;
    if (f == @trunc(f) and @abs(f) < 1e15) return .{ .integer = @intFromFloat(f) };
    return .{ .float = f };
}

pub fn maxTokens(sel: types.Selection, req: types.Request) u32 {
    return req.max_output_tokens orelse sel.params.max_output_tokens;
}

/// System blocks joined into one text.
pub fn systemText(arena: Allocator, blocks: []const types.Block) Allocator.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (blocks) |b| if (b == .text) try parts.append(arena, b.text.text);
    return std.mem.join(arena, "\n\n", parts.items);
}

/// The index of the last non-empty system block: a cache breakpoint.
pub fn lastSystemBlock(blocks: []const types.Block) ?usize {
    var i = blocks.len;
    while (i > 0) {
        i -= 1;
        if (blocks[i] == .text and blocks[i].text.text.len > 0) return i;
    }
    return null;
}

/// The index of the last user message; its last block is the other breakpoint.
pub fn lastUserMessage(messages: []const types.Message) ?usize {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].role == .user) return i;
    }
    return null;
}

/// `ttl` is written only when it is not the default.
pub fn cacheControl(arena: Allocator, ttl: providers.CacheTtl) Allocator.Error!Value {
    return json.object(arena, .{
        .type = "ephemeral",
        .ttl = @as(?[]const u8, if (ttl == .@"1h") "1h" else null),
    });
}

pub const no_vision_text = "[Image omitted: the current model does not support image input. Ask the user to switch to a vision-capable model if the image content is needed.]";

/// The content of a tool result with a note in place of every picture that
/// the model cannot see.
pub fn visible(arena: Allocator, sel: types.Selection, content: Value) Allocator.Error!Value {
    if (sel.model.vision or content != .array) return content;
    var out = json.emptyArray(arena);
    for (content.array.items) |x| try json.push(&out, if (types.isImage(x)) try json.object(arena, .{ .type = "text", .text = no_vision_text }) else x);
    return out;
}

pub fn hasImage(content: Value) bool {
    for (json.items(content)) |x| if (types.isImage(x)) return true;
    return false;
}

/// `data:` URL (or direct URL) of a JSON image block.
pub fn imageUrl(arena: Allocator, block: Value) Allocator.Error![]const u8 {
    const source = json.get(block, "source") orelse .null;
    if (std.mem.eql(u8, json.str(source, "type"), "url")) return arena.dupe(u8, json.str(source, "url"));
    return std.fmt.allocPrint(arena, "data:{s};base64,{s}", .{ json.str(source, "media_type"), json.str(source, "data") });
}

/// Compact JSON with keys in their original order.
pub fn compact(arena: Allocator, v: Value) Allocator.Error![]const u8 {
    return json.stringifyOpts(arena, v, .{ .sort_keys = false });
}

/// Parses one stream event. Fails the stream when it is not JSON.
/// Lone surrogate escapes stay encoded as internal WTF-8 so `Aggregator` can
/// join halves split across consecutive deltas of the same block.
pub fn parseEvent(g: *Aggregator, operation: []const u8, data: []const u8) Aggregator.Error!Value {
    return json.parsePreservingSurrogates(g.arena, data) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => g.protocolError(try std.fmt.allocPrint(g.arena, "{s}: invalid SSE event", .{operation})),
    };
}

/// A non-negative counter, or null when missing or null.
pub fn counter(v: Value, key: []const u8) ?u64 {
    return switch (json.get(v, key) orelse return null) {
        .integer => |n| if (n >= 0) @intCast(n) else 0,
        .float => |f| if (f >= 0 and f < 1e18) @intFromFloat(f) else 0,
        else => null,
    };
}

/// A block index from the stream, or null when it is unusable.
pub fn index(v: Value, key: []const u8) ?u32 {
    return std.math.cast(u32, counter(v, key) orelse return null);
}

// ---- test support -----------------------------------------------------------

/// Runs a decoder over canned events and renders the result.
pub fn decodeForTest(comptime Decoder: type, a: Allocator, events: []const []const u8) ![]const u8 {
    var g: Aggregator = .init(a, "r");
    var d: Decoder = .init(&g, "op", "fallback");
    const failure: ?Aggregator.Error = run: {
        for (events) |e| d.feed("message", e) catch |err| break :run err;
        d.finish() catch |err| break :run err;
        break :run null;
    };
    const text = try Aggregator.dump(a, g.out.items);
    if (failure) |err| {
        const message = switch (g.failure) {
            .stream => |s| s.message,
            .malformed => |m| m,
            else => "",
        };
        return std.fmt.allocPrint(a, "{s}{s}: {s}\n", .{ text, @errorName(err), message });
    }
    return text;
}

pub fn fuzzDecoder(comptime Decoder: type, comptime corpus: []const []const u8) !void {
    try std.testing.fuzz({}, struct {
        fn one(_: void, s: *std.testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var g: Aggregator = .init(arena.allocator(), "r");
            var d: Decoder = .init(&g, "op", "m");
            var buf: [2048]u8 = undefined;
            const input = buf[0..s.slice(&buf)];
            // One event per line, so a mutated corpus still forms a stream.
            var lines = std.mem.splitScalar(u8, input, '\n');
            while (lines.next()) |line| d.feed("message", line) catch break;
            d.finish() catch {};
            _ = try g.partial();
        }
    }.one, .{ .corpus = corpus });
}

pub const TestRequest = struct {
    provider: providers.ProviderConfig = .{
        .id = "p",
        .base_url = "http://h",
        .api_key = "k",
        .protocol = .chat,
        .auth = .bearer,
        .default_model = "m",
        .models = &.{},
        .cache_ttl = null,
    },
    model: providers.ModelInfo = .{ .id = "m", .key = "p/m", .display_name = "m" },
    params: providers.GenParams = .{},
    cancel: @import("../../runtime/Cancel.zig") = .{},

    pub fn selection(t: *const TestRequest) types.Selection {
        return .{ .provider = &t.provider, .model = &t.model, .params = t.params };
    }

    pub fn request(t: *const TestRequest, messages: []const types.Message) types.Request {
        return .{
            .session_id = "sid",
            .request_id = "rid",
            .system = &.{ .{ .text = .{ .text = "S1" } }, .{ .text = .{ .text = "S2" } } },
            .messages = messages,
            .tools = &.{},
            .cancel = &t.cancel,
        };
    }
};

/// A conversation with every kind of block.
pub fn testMessages(a: Allocator) ![]const types.Message {
    const input = try json.parse(a, "{\"b\":1,\"a\":[2.5]}");
    const reasoning = try json.parse(a, "{\"id\":\"rs\",\"type\":\"reasoning\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"hmm\"}]}");
    return a.dupe(types.Message, &.{
        .{ .role = .user, .blocks = &.{ .{ .text = .{ .text = "c1" } }, .{ .text = .{ .text = "hi" } } } },
        .{ .role = .assistant, .blocks = try a.dupe(types.Block, &.{
            .{ .thinking = .{ .text = "hmm", .signature = "sig", .replay = reasoning } },
            .{ .redacted_thinking = .{ .data = "enc", .replay = try json.parse(a, "{\"id\":\"rs\",\"type\":\"reasoning\"}") } },
            .{ .text = .{ .text = "t1" } },
            .{ .text = .{ .text = "t2" } },
            .{ .tool_use = .{ .id = "c1", .name = "Echo", .input = input, .replay = .{ .string = "ts" } } },
        }) },
        .{ .role = .user, .blocks = try a.dupe(types.Block, &.{
            .{ .tool_result = .{ .tool_use_id = "c1", .content = try json.parse(a, "[{\"type\":\"text\",\"text\":\"r1\"},{\"type\":\"text\",\"text\":\"r2\"}]"), .is_error = true } },
            .{ .text = .{ .text = "next" } },
        }) },
    });
}
