//! Dispatches to the wire protocol of a provider.

const std = @import("std");
const providers = @import("../config/providers.zig");
const types = @import("types.zig");
const history = @import("history.zig");
const Aggregator = @import("Aggregator.zig");
const chat = @import("wire/chat.zig");
const messages = @import("wire/messages.zig");
const responses = @import("wire/responses.zig");
const gemini = @import("wire/gemini.zig");
const Header = @import("transport.zig").Header;
const Allocator = std.mem.Allocator;
const Protocol = providers.Protocol;

pub const EncodeError = @import("wire/common.zig").EncodeError;
pub const ImageLimits = history.ImageLimits;

pub fn encode(arena: Allocator, sel: types.Selection, req: types.Request) EncodeError![]const u8 {
    return encodeWithLimits(arena, sel, req, .{});
}

pub fn encodeWithLimits(arena: Allocator, sel: types.Selection, req: types.Request, image_limits: ImageLimits) EncodeError![]const u8 {
    var effective = req;
    if (sel.model.vision) effective.messages = try history.limitImages(arena, req.messages, image_limits);
    return switch (sel.provider.protocol) {
        .chat => chat.encode(arena, sel, effective),
        .messages => messages.encode(arena, sel, effective),
        .responses => responses.encode(arena, sel, effective),
        .gemini => gemini.encode(arena, sel, effective),
    };
}

/// Prefix of HTTP error messages.
pub fn operation(p: Protocol) []const u8 {
    return switch (p) {
        .chat => chat.operation,
        .messages => messages.operation,
        .responses => responses.operation,
        .gemini => gemini.operation,
    };
}

/// Protocol name used in the empty-completion message.
pub fn transportName(p: Protocol) []const u8 {
    return switch (p) {
        .chat => chat.transport,
        .messages => messages.transport,
        .responses => responses.transport,
        .gemini => gemini.transport,
    };
}

pub fn url(arena: Allocator, sel: types.Selection) Allocator.Error![]const u8 {
    const base = sel.provider.base_url;
    return switch (sel.provider.protocol) {
        .chat => chat.url(arena, base),
        .messages => messages.url(arena, base),
        .responses => responses.url(arena, base),
        .gemini => gemini.url(arena, base, sel.model.id),
    };
}

pub fn headers(arena: Allocator, sel: types.Selection, session_id: []const u8) Allocator.Error![]const Header {
    var out: std.ArrayList(Header) = .empty;
    try out.appendSlice(arena, &.{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "accept", .value = "text/event-stream" },
        .{ .name = "session-id", .value = session_id },
    });
    if (sel.provider.protocol == .messages) try out.append(arena, .{ .name = "anthropic-version", .value = "2023-06-01" });
    const key = sel.provider.api_key;
    if (key.len > 0) try out.append(arena, switch (sel.provider.auth) {
        .bearer => .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{key}) },
        .@"api-key" => .{ .name = "x-api-key", .value = key },
        .@"google-api-key" => .{ .name = "x-goog-api-key", .value = key },
    });
    return out.items;
}

pub const Decoder = union(Protocol) {
    chat: chat.Decoder,
    messages: messages.Decoder,
    responses: responses.Decoder,
    gemini: gemini.Decoder,

    pub fn init(p: Protocol, g: *Aggregator, model: []const u8) Decoder {
        return switch (p) {
            inline else => |tag| @unionInit(Decoder, @tagName(tag), .init(g, operation(p), model)),
        };
    }

    pub fn feed(d: *Decoder, event: []const u8, data: []const u8) Aggregator.Error!void {
        switch (d.*) {
            inline else => |*x| try x.feed(event, data),
        }
    }

    /// Whether nothing useful can follow. `data` is the event just fed.
    pub fn isEnd(d: *const Decoder, data: []const u8) bool {
        return switch (d.*) {
            inline else => |*x| x.isEnd(data),
        };
    }

    pub fn finish(d: *Decoder) Aggregator.Error!void {
        switch (d.*) {
            inline else => |*x| try x.finish(),
        }
    }
};

test "wire: image limit applies across all four protocols and skips non-vision models" {
    const json = @import("../base/json.zig");
    const common = @import("wire/common.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1 image-only user turn + 1 image-only tool_result + 2 later user images = 4 images.
    // With max=3, ratio=0.4 -> trimTarget=2, so the first 2 images are removed and the last 2 kept.
    var tool_arr = json.emptyArray(a);
    try json.push(&tool_arr, try json.object(a, .{
        .type = "image",
        .source = .{ .type = "base64", .media_type = "image/png", .data = "IMG1" },
    }));
    const conv = [_]types.Message{
        .{ .role = .user, .blocks = &.{.{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "IMG0" } } }} },
        .{ .role = .assistant, .blocks = &.{.{ .tool_use = .{ .id = "call_1", .name = "Read", .input = json.emptyObject() } }} },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .tool_use_id = "call_1", .content = tool_arr } }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = .{ .text = "ok" } }} },
        .{ .role = .user, .blocks = &.{
            .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "IMG2" } } },
            .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "IMG3" } } },
        } },
    };

    const limits: ImageLimits = .{ .max_images = 3, .headroom_ratio = 0.4 };
    for ([_]Protocol{ .chat, .messages, .responses, .gemini }) |proto| {
        var t: common.TestRequest = .{};
        t.provider.protocol = proto;
        t.model.vision = true;
        const body = try encodeWithLimits(a, t.selection(), t.request(&conv), limits);
        try std.testing.expect(std.mem.find(u8, body, "IMG0") == null);
        try std.testing.expect(std.mem.find(u8, body, "IMG1") == null);
        try std.testing.expect(std.mem.find(u8, body, "IMG2") != null);
        try std.testing.expect(std.mem.find(u8, body, "IMG3") != null);
        try std.testing.expect(std.mem.find(u8, body, history.removed_image_placeholder) != null);
        if (proto == .gemini) try std.testing.expect(std.mem.find(u8, body, "[image result omitted]") == null);

        // Ratio 0 keeps 3 images (only IMG0 is dropped).
        const body_zero = try encodeWithLimits(a, t.selection(), t.request(&conv), .{ .max_images = 3, .headroom_ratio = 0.0 });
        try std.testing.expect(std.mem.find(u8, body_zero, "IMG0") == null);
        try std.testing.expect(std.mem.find(u8, body_zero, "IMG2") != null);
        try std.testing.expect(std.mem.find(u8, body_zero, "IMG3") != null);
        if (proto == .gemini) {
            try std.testing.expect(std.mem.find(u8, body_zero, "[image result omitted]") != null);
        } else {
            try std.testing.expect(std.mem.find(u8, body_zero, "IMG1") != null);
        }

        // Non-vision models skip image-limit trimming and emit non-vision placeholders instead.
        t.model.vision = false;
        const body_novis = try encodeWithLimits(a, t.selection(), t.request(&conv), limits);
        try std.testing.expect(std.mem.find(u8, body_novis, history.removed_image_placeholder) == null);
        try std.testing.expect(std.mem.find(u8, body_novis, common.no_vision_text) != null);
    }
}

test "wire: normalized invalid tool names match across all four protocols and keep real tools unchanged" {
    const json = @import("../base/json.zig");
    const common = @import("wire/common.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Two turns reusing the same call id with two invalid names that clean to the same prefix,
    // plus a real MCP tool call whose name must stay unchanged.
    const raw = [_]types.Message{
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "go" } }} },
        .{ .role = .assistant, .blocks = &.{
            .{ .tool_use = .{ .id = "call_1", .name = "functions.my tool", .input = json.emptyObject() } },
            .{ .tool_use = .{ .id = "call_2", .name = "mcp__my-server__my_tool", .input = json.emptyObject() } },
        } },
        .{ .role = .user, .blocks = &.{
            .{ .tool_result = .{ .tool_use_id = "call_1", .content = .{ .string = "Error: Tool \"functions.my tool\" not found." }, .is_error = true } },
            .{ .tool_result = .{ .tool_use_id = "call_2", .content = .{ .string = "mcp ok" } } },
        } },
        .{ .role = .assistant, .blocks = &.{
            .{ .tool_use = .{ .id = "call_1", .name = "functions/my tool", .input = json.emptyObject() } },
        } },
        .{ .role = .user, .blocks = &.{
            .{ .tool_result = .{ .tool_use_id = "call_1", .content = .{ .string = "Error: Tool \"functions/my tool\" not found." }, .is_error = true } },
        } },
    };
    const norm = try history.normalize(a, &raw, "p");
    const want_first = "functions_my_tool_vme3lz";
    const want_second = norm[3].blocks[0].tool_use.name;
    try std.testing.expect(!std.mem.eql(u8, want_first, want_second));
    try std.testing.expect(std.mem.startsWith(u8, want_second, "functions_my_tool_"));

    const tools = [_]types.ToolSpec{
        .{ .name = "Read", .description = "read", .input_schema = json.emptyObject() },
        .{ .name = "mcp__my-server__my_tool", .description = "mcp", .input_schema = json.emptyObject() },
    };

    for ([_]Protocol{ .chat, .messages, .responses, .gemini }) |proto| {
        var t: common.TestRequest = .{};
        t.provider.protocol = proto;
        var req = t.request(norm);
        req.tools = &tools;
        const body = try encode(a, t.selection(), req);
        const parsed = try json.parse(a, body);

        switch (proto) {
            .chat => {
                const msgs = json.arr(parsed, "messages");
                const tc1 = json.arr(msgs[2], "tool_calls");
                try std.testing.expectEqualStrings(want_first, json.str(json.get(tc1[0], "function").?, "name"));
                try std.testing.expectEqualStrings("mcp__my-server__my_tool", json.str(json.get(tc1[1], "function").?, "name"));
                try std.testing.expectEqualStrings("call_1", json.str(msgs[3], "tool_call_id"));
                try std.testing.expectEqualStrings("call_2", json.str(msgs[4], "tool_call_id"));
                const tc2 = json.arr(msgs[5], "tool_calls");
                try std.testing.expectEqualStrings("call_1_dup2", json.str(tc2[0], "id"));
                try std.testing.expectEqualStrings(want_second, json.str(json.get(tc2[0], "function").?, "name"));
                try std.testing.expectEqualStrings("call_1_dup2", json.str(msgs[6], "tool_call_id"));
            },
            .messages => {
                const msgs = json.arr(parsed, "messages");
                const c1 = json.arr(msgs[1], "content");
                try std.testing.expectEqualStrings(want_first, json.str(c1[0], "name"));
                try std.testing.expectEqualStrings("mcp__my-server__my_tool", json.str(c1[1], "name"));
                const r1 = json.arr(msgs[2], "content");
                try std.testing.expectEqualStrings("call_1", json.str(r1[0], "tool_use_id"));
                try std.testing.expectEqualStrings("call_2", json.str(r1[1], "tool_use_id"));
                const c2 = json.arr(msgs[3], "content");
                try std.testing.expectEqualStrings("call_1_dup2", json.str(c2[0], "id"));
                try std.testing.expectEqualStrings(want_second, json.str(c2[0], "name"));
                const r2 = json.arr(msgs[4], "content");
                try std.testing.expectEqualStrings("call_1_dup2", json.str(r2[0], "tool_use_id"));
            },
            .responses => {
                const inp = json.arr(parsed, "input");
                // developer, user, fn_call 1, fn_call 2, fn_out 1, fn_out 2, fn_call 3, fn_out 3
                try std.testing.expectEqualStrings(want_first, json.str(inp[2], "name"));
                try std.testing.expectEqualStrings("call_1", json.str(inp[2], "call_id"));
                try std.testing.expectEqualStrings("mcp__my-server__my_tool", json.str(inp[3], "name"));
                try std.testing.expectEqualStrings("call_1", json.str(inp[4], "call_id"));
                try std.testing.expectEqualStrings("call_2", json.str(inp[5], "call_id"));
                try std.testing.expectEqualStrings(want_second, json.str(inp[6], "name"));
                try std.testing.expectEqualStrings("call_1_dup2", json.str(inp[6], "call_id"));
                try std.testing.expectEqualStrings("call_1_dup2", json.str(inp[7], "call_id"));
            },
            .gemini => {
                const contents = json.arr(parsed, "contents");
                // user, model(2 calls), user(resp1), user(resp2), model(1 call), user(resp3)
                const p1 = json.arr(contents[1], "parts");
                try std.testing.expectEqualStrings(want_first, json.str(json.get(p1[0], "functionCall").?, "name"));
                try std.testing.expectEqualStrings("mcp__my-server__my_tool", json.str(json.get(p1[1], "functionCall").?, "name"));
                try std.testing.expectEqualStrings(want_first, json.str(json.get(json.arr(contents[2], "parts")[0], "functionResponse").?, "name"));
                try std.testing.expectEqualStrings("mcp__my-server__my_tool", json.str(json.get(json.arr(contents[3], "parts")[0], "functionResponse").?, "name"));
                try std.testing.expectEqualStrings(want_second, json.str(json.get(json.arr(contents[4], "parts")[0], "functionCall").?, "name"));
                try std.testing.expectEqualStrings(want_second, json.str(json.get(json.arr(contents[5], "parts")[0], "functionResponse").?, "name"));
            },
        }
    }
}
