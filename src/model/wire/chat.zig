//! OpenAI Chat Completions.

const std = @import("std");
const json = @import("../../base/json.zig");
const types = @import("../types.zig");
const Aggregator = @import("../Aggregator.zig");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const Object = common.Object;
const Value = json.Value;

pub const operation = "inference.chatCompletions.stream";
pub const transport = "openai-chat-completions";

pub fn url(arena: Allocator, base_url: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/chat/completions", .{base_url});
}

pub fn encode(arena: Allocator, sel: types.Selection, req: types.Request) common.EncodeError![]const u8 {
    const p = sel.params;
    var o: Object = .{ .arena = arena };
    try o.put("model", sel.model.id);
    try o.put("messages", try encodeMessages(arena, sel, req));
    try o.put("stream", true);
    try o.put("stream_options", .{ .include_usage = true });
    if (req.tools.len > 0) {
        var tools = json.emptyArray(arena);
        for (req.tools) |t| try json.push(&tools, try json.object(arena, .{
            .type = "function",
            .function = .{ .name = t.name, .description = nonEmpty(t.description), .parameters = t.input_schema },
        }));
        try o.put("tools", tools);
    }
    try o.putOptional("temperature", common.number(p.temperature));
    try o.put(if (isOpenAi(sel.provider.base_url)) "max_completion_tokens" else "max_tokens", common.maxTokens(sel, req));
    if (p.stop.len > 0) try o.put("stop", p.stop);
    try o.putOptional("top_p", common.number(p.top_p));
    try o.putOptional("top_k", common.number(p.top_k));
    if (sel.model.supportsThinking()) {
        if (p.thinkingDisabled()) {
            try o.put("reasoning_effort", "none");
        } else {
            if (p.effort) |e| try o.put("reasoning_effort", @as([]const u8, @tagName(e)));
            if (p.thinking) |t| if (t == .enabled) try o.put("thinking_budget", t.enabled);
        }
        try o.putOptional("preserve_thinking", p.preserve);
    }
    return o.text();
}

/// Whether the origin is OpenAI's own; hosts ignore case and 443 is the default.
fn isOpenAi(base_url: []const u8) bool {
    const uri = std.Uri.parse(base_url) catch return false;
    const host = switch (uri.host orelse return false) {
        inline else => |s| s,
    };
    return std.ascii.eqlIgnoreCase(uri.scheme, "https") and std.ascii.eqlIgnoreCase(host, "api.openai.com") and (uri.port orelse 443) == 443;
}

fn nonEmpty(s: []const u8) ?[]const u8 {
    return if (s.len > 0) s else null;
}

fn encodeMessages(arena: Allocator, sel: types.Selection, req: types.Request) Allocator.Error!Value {
    const ttl = sel.provider.promptCache(sel.model);
    var out = json.emptyArray(arena);
    if (req.system.len > 0) {
        const mark = if (ttl != null) common.lastSystemBlock(req.system) else null;
        var parts = json.emptyArray(arena);
        for (req.system, 0..) |b, i| try json.push(&parts, try textPart(arena, b.text.text, mark == i));
        try json.push(&out, try json.object(arena, .{ .role = "system", .content = parts }));
    }
    const last_user = if (ttl != null) common.lastUserMessage(req.messages) else null;
    for (req.messages, 0..) |m, mi| {
        if (m.role == .assistant) {
            try json.push(&out, try encodeAssistant(arena, m, sel.params.preserve != false));
            continue;
        }
        var parts = json.emptyArray(arena);
        for (m.blocks, 0..) |b, bi| {
            const mark = last_user == mi and bi + 1 == m.blocks.len;
            switch (b) {
                .text => |t| try json.push(&parts, try textPart(arena, t.text, mark)),
                .image => |img| if (sel.model.vision) {
                    var part = try json.object(arena, .{ .type = "image_url", .image_url = .{ .url = try img.dataUrl(arena) } });
                    if (mark) try json.put(arena, &part, "cache_control", try common.cacheControl(arena, .@"5m"));
                    try json.push(&parts, part);
                } else try json.push(&parts, try textPart(arena, common.no_vision_text, mark)),
                .tool_result => |r| {
                    if (r.tool_use_id.len == 0) continue;
                    const seen = try common.visible(arena, sel, r.content);
                    const text = try types.resultText(arena, seen, "");
                    var content: Value = .{ .string = text };
                    if (common.hasImage(seen)) {
                        content = json.emptyArray(arena);
                        const list = json.items(seen);
                        for (list, 0..) |x, i| {
                            var part = if (types.isImage(x))
                                try json.object(arena, .{ .type = "image_url", .image_url = .{ .url = try common.imageUrl(arena, x) } })
                            else
                                try textPart(arena, json.str(x, "text"), false);
                            if (mark and i + 1 == list.len) try json.put(arena, &part, "cache_control", try json.object(arena, .{ .type = "ephemeral" }));
                            try json.push(&content, part);
                        }
                    } else if (mark) {
                        content = json.emptyArray(arena);
                        try json.push(&content, try textPart(arena, text, true));
                    }
                    try json.push(&out, try json.object(arena, .{ .role = "tool", .tool_call_id = r.tool_use_id, .content = content }));
                },
                else => {},
            }
        }
        if (parts.array.items.len > 0) try json.push(&out, try json.object(arena, .{ .role = "user", .content = parts }));
    }
    return out;
}

fn textPart(arena: Allocator, text: []const u8, mark: bool) Allocator.Error!Value {
    return json.object(arena, .{
        .type = "text",
        .text = text,
        // This protocol has no lifetime setting.
        .cache_control = @as(?Value, if (mark) try common.cacheControl(arena, .@"5m") else null),
    });
}

fn encodeAssistant(arena: Allocator, m: types.Message, preserve: bool) Allocator.Error!Value {
    var texts: std.ArrayList([]const u8) = .empty;
    var reasoning: std.ArrayList(u8) = .empty;
    var calls = json.emptyArray(arena);
    for (m.blocks) |b| switch (b) {
        .text => |t| try texts.append(arena, t.text),
        .thinking => |t| if (preserve) try reasoning.appendSlice(arena, t.text),
        .tool_use => |t| try json.push(&calls, try json.object(arena, .{
            .id = t.id,
            .type = "function",
            .function = .{ .name = t.name, .arguments = try common.compact(arena, t.input) },
        })),
        .redacted_thinking, .tool_result, .image => {},
    };
    const text = try std.mem.join(arena, "\n", texts.items);
    const has_calls = calls.array.items.len > 0;
    var o: Object = .{ .arena = arena };
    try o.put("role", "assistant");
    if (text.len == 0 and has_calls) try o.put("content", null) else try o.put("content", text);
    if (reasoning.items.len > 0) try o.put("reasoning_content", reasoning.items);
    if (has_calls) try o.put("tool_calls", calls);
    return o.value();
}

/// Text and thinking alternate, so at most one of them is open. Tool calls
/// stay open until the finish reason: their pieces may interleave.
pub const Decoder = struct {
    g: *Aggregator,
    op: []const u8,
    started: bool = false,
    next_index: u32 = 0,
    text: ?u32 = null,
    thinking: ?u32 = null,
    received: std.ArrayList(u8) = .empty,
    usage: ?types.Usage = null,
    stop_reason: ?types.StopReason = null,
    tools: std.ArrayList(ToolBlock) = .empty,
    /// The wire index to the position in `tools` of the call it last named.
    by_index: std.AutoArrayHashMapUnmanaged(u64, usize) = .empty,

    const ToolBlock = struct { id: []const u8, block: u32, closed: bool = false };

    pub fn init(g: *Aggregator, op: []const u8, _: []const u8) Decoder {
        return .{ .g = g, .op = op };
    }

    pub fn isEnd(_: *const Decoder, data: []const u8) bool {
        return std.mem.eql(u8, std.mem.trim(u8, data, " "), "[DONE]");
    }

    pub fn feed(d: *Decoder, _: []const u8, data: []const u8) Aggregator.Error!void {
        if (d.isEnd(data)) return;
        const g = d.g;
        const v = try common.parseEvent(g, d.op, data);
        if (json.get(v, "error")) |e| if (e != .null) return d.errorChunk(e);
        const choice: Value = if (json.arr(v, "choices").len > 0) json.arr(v, "choices")[0] else .null;
        const delta = json.get(choice, "delta") orelse .null;
        const content = json.str(delta, "content");
        const finish_reason = json.str(choice, "finish_reason");
        if (std.mem.eql(u8, finish_reason, "error_finish")) {
            const own = std.mem.trim(u8, try json.sanitizeWtf8(g.arena, content), " \t\r\n");
            const all = std.mem.trim(u8, try json.sanitizeWtf8(g.arena, d.received.items), " \t\r\n");
            const message = if (own.len > 0) own else if (all.len > 0) all else "Unknown stream error";
            return g.streamError(try std.fmt.allocPrint(g.arena, "Chat Completions stream error: {s}", .{message}), null, "");
        }
        if (json.get(v, "usage")) |u| if (u == .object) {
            d.usage = .{
                .input = common.counter(u, "prompt_tokens") orelse 0,
                .output = common.counter(u, "completion_tokens") orelse 0,
                .cache_read = common.counter(json.get(u, "prompt_tokens_details") orelse .null, "cached_tokens") orelse 0,
            };
        };
        if (!d.started) {
            d.started = true;
            try g.start(json.str(v, "id"), json.str(v, "model"), d.usage);
        }
        if (delta != .object) return;

        const thinking = json.str(delta, "reasoning_content");
        if (thinking.len > 0) {
            try d.closeOne(&d.text);
            if (d.thinking == null) {
                d.thinking = d.take();
                try g.openThinking(d.thinking.?, null);
            }
            try g.delta(d.thinking.?, .{ .thinking = thinking });
        }
        if (content.len > 0) {
            try d.received.appendSlice(g.arena, content);
            try d.closeOne(&d.thinking);
            if (d.text == null) {
                d.text = d.take();
                try g.openText(d.text.?);
            }
            try g.delta(d.text.?, .{ .text = content });
        }
        for (json.arr(delta, "tool_calls")) |call| try d.toolCall(call);
        if (finish_reason.len > 0) {
            const reason = stopReason(finish_reason);
            try d.closeOne(&d.thinking);
            try d.closeOne(&d.text);
            if (reason != .max_tokens) for (d.tools.items) |*t| {
                if (!t.closed) try g.close(t.block, null);
                t.closed = true;
            };
            d.stop_reason = reason;
        }
    }

    pub fn finish(d: *Decoder) Aggregator.Error!void {
        const reason = d.stop_reason orelse return;
        try d.g.stop(reason, d.usage);
        try d.g.finish();
    }

    fn errorChunk(d: *Decoder, e: Value) Aggregator.Error {
        const g = d.g;
        const message = if (json.get(e, "message")) |m| json.asStr(m) else null;
        return g.streamError(
            try std.fmt.allocPrint(g.arena, "Chat Completions stream error: {s}", .{message orelse try common.compact(g.arena, e)}),
            @import("../errors.zig").codeText(g.arena, json.get(e, "code")),
            try common.compact(g.arena, try json.object(g.arena, .{ .@"error" = e })),
        );
    }

    fn take(d: *Decoder) u32 {
        d.next_index += 1;
        return d.next_index - 1;
    }

    fn closeOne(d: *Decoder, slot: *?u32) Aggregator.Error!void {
        const i = slot.* orelse return;
        slot.* = null;
        try d.g.close(i, null);
    }

    /// Servers may reuse an index for the next call, so a new id always starts
    /// a new block.
    fn toolCall(d: *Decoder, call: Value) Aggregator.Error!void {
        const g = d.g;
        const wire_index = common.counter(call, "index") orelse 0;
        const id = try json.sanitizeWtf8(g.arena, json.str(call, "id"));
        const function = json.get(call, "function") orelse .null;
        const current = d.by_index.get(wire_index);
        var found = current;
        if (id.len > 0) for (d.tools.items, 0..) |t, i| {
            if (std.mem.eql(u8, t.id, id)) found = i;
        };
        if (current) |i| if (d.tools.items[i].closed) return;
        if (found) |i| {
            const t = &d.tools.items[i];
            if (t.closed) return;
            if (id.len > 0 and t.id.len > 0 and !std.mem.eql(u8, t.id, id)) found = null;
        }
        const at = found orelse d.tools.items.len;
        if (found == null) {
            try d.closeOne(&d.thinking);
            try d.closeOne(&d.text);
            const block = d.take();
            try d.tools.append(g.arena, .{ .id = try g.arena.dupe(u8, id), .block = block });
            try g.openTool(block, id, json.str(function, "name"), null);
        } else if (id.len > 0) d.tools.items[at].id = try g.arena.dupe(u8, id);
        try d.by_index.put(g.arena, wire_index, at);
        const args = json.str(function, "arguments");
        if (args.len > 0) try g.delta(d.tools.items[at].block, .{ .input_json = args });
    }
};

fn stopReason(s: []const u8) types.StopReason {
    const names: std.StaticStringMap(types.StopReason) = comptime .initComptime(.{
        .{ "length", .max_tokens },      .{ "tool_calls", .tool_use }, .{ "function", .tool_use },
        .{ "content_filter", .refusal },
    });
    return names.get(s) orelse .end_turn;
}

// ---- tests ------------------------------------------------------------------

fn expectDecode(want: []const u8, events: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(want, try common.decodeForTest(Decoder, arena.allocator(), events));
}

fn chunk(comptime delta: []const u8) []const u8 {
    return "{\"id\":\"i\",\"model\":\"m\",\"choices\":[{\"delta\":" ++ delta ++ ",\"finish_reason\":null}]}";
}
fn end(comptime reason: []const u8) []const u8 {
    return "{\"id\":\"i\",\"model\":\"m\",\"choices\":[{\"delta\":{},\"finish_reason\":\"" ++ reason ++ "\"}]}";
}
const usage_chunk = "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":2,\"prompt_tokens_details\":{\"cached_tokens\":4}}}";

test "wire chat: thinking, text and usage after the finish reason" {
    try expectDecode(
        \\start(i,m,in=0)
        \\open0 thinking
        \\delta0 thinking hmm
        \\block0 thinking(hmm,-)
        \\open1 text
        \\delta1 text he
        \\delta1 text y
        \\block1 text(hey)
        \\done end_turn in=10 out=2 read=4 write=0 blocks=2
        \\
    , &.{ chunk("{\"reasoning_content\":\"hmm\"}"), chunk("{\"content\":\"he\"}"), chunk("{\"content\":\"y\"}"), end("stop"), usage_chunk, "[DONE]" });
}

test "wire chat: tool calls may share an index" {
    try expectDecode(
        \\start(i,m,in=0)
        \\open0 tool_use
        \\delta0 input_json {"a":
        \\delta0 input_json 1}
        \\open1 tool_use
        \\delta1 input_json {}
        \\block0 tool(c1,A,{"a":1})
        \\block1 tool(c2,B,{})
        \\done tool_use in=0 out=0 read=0 write=0 blocks=2
        \\
    , &.{
        chunk("{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"A\",\"arguments\":\"{\\\"a\\\":\"}}]}"),
        chunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"1}\"}}]}"),
        chunk("{\"tool_calls\":[{\"index\":0,\"id\":\"c2\",\"function\":{\"name\":\"B\",\"arguments\":\"{}\"}}]}"),
        end("tool_calls"),
    });
}

test "wire chat: a piece without an id belongs to the call last named at its index" {
    try expectDecode(
        \\start(i,m,in=0)
        \\open0 tool_use
        \\open1 tool_use
        \\delta1 input_json {}
        \\delta0 input_json {"a":
        \\delta0 input_json 1
        \\delta0 input_json }
        \\block0 tool(c1,A,{"a":1})
        \\block1 tool(c2,B,{})
        \\done tool_use in=0 out=0 read=0 write=0 blocks=2
        \\
    , &.{
        chunk("{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"A\"}}]}"),
        chunk("{\"tool_calls\":[{\"index\":0,\"id\":\"c2\",\"function\":{\"name\":\"B\",\"arguments\":\"{}\"}}]}"),
        chunk("{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"arguments\":\"{\\\"a\\\":\"}}]}"),
        // The call answers to both of its indexes.
        chunk("{\"tool_calls\":[{\"index\":7,\"id\":\"c1\",\"function\":{\"arguments\":\"1\"}}]}"),
        chunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"}\"}}]}"),
        end("tool_calls"),
    });
}

test "wire chat: cut off by the output limit or by the connection" {
    const tool = chunk("{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"A\",\"arguments\":\"{\"}}]}");
    try expectDecode(
        \\start(i,m,in=0)
        \\open0 tool_use
        \\delta0 input_json {
        \\done max_tokens in=0 out=0 read=0 write=0 blocks=0 cut=c1/A
        \\
    , &.{ tool, end("length") });
    try expectDecode("start(i,m,in=0)\nopen0 text\ndelta0 text x\n", &.{chunk("{\"content\":\"x\"}")});
}

test "wire chat: errors inside the stream" {
    try expectDecode("Failed: Chat Completions stream error: no\n", &.{"{\"error\":{\"message\":\"no\",\"code\":429}}"});
    try expectDecode("start(i,m,in=0)\nopen0 text\ndelta0 text bad\nFailed: Chat Completions stream error: bad\n", &.{ chunk("{\"content\":\"bad\"}"), end("error_finish") });
    try expectDecode("Protocol: op: invalid SSE event\n", &.{"{x"});
}

test "wire chat: split and lone surrogates in thinking, text, and tool arguments" {
    try expectDecode(
        "start(i,m,in=0)\n" ++
            "open0 thinking\n" ++
            "delta0 thinking think \n" ++
            "delta0 thinking 😀\n" ++
            "block0 thinking(think 😀,-)\n" ++
            "open1 text\n" ++
            "delta1 text hi \n" ++
            "delta1 text 😀!\n" ++
            "delta1 text \u{FFFD}\n" ++
            "block1 text(hi 😀!\u{FFFD})\n" ++
            "open2 tool_use\n" ++
            "delta2 input_json {\"msg\":\"\n" ++
            "delta2 input_json 😀\",\"lone\":\"\\ud83d\"}\n" ++
            "block2 tool(c1,Echo,{\"lone\":\"\u{FFFD}\",\"msg\":\"😀\"})\n" ++
            "done tool_use in=0 out=0 read=0 write=0 blocks=3\n",
        &.{
        chunk("{\"reasoning_content\":\"think \\ud83d\"}"),
        chunk("{\"reasoning_content\":\"\"}"),
        chunk("{\"reasoning_content\":\"\\ude00\"}"),
        chunk("{\"content\":\"hi \\ud83d\"}"),
        chunk("{}"),
        chunk("{\"content\":\"\\ude00!\\ud83d\"}"),
        chunk("{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"Echo\",\"arguments\":\"{\\\"msg\\\":\\\"\\ud83d\"}}]}"),
        chunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\ude00\\\",\\\"lone\\\":\\\"\\\\ud83d\\\"}\"}}]}"),
        end("tool_calls"),
    });
}

test "wire chat: request body" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: common.TestRequest = .{};
    t.model.cache_control = true;
    t.model.thinking_modes = &.{.enabled};
    t.params = .{ .effort = .high, .thinking = .{ .enabled = 9 }, .preserve = true, .temperature = 0.5, .top_k = 40, .stop = &.{"X"}, .max_output_tokens = 7 };
    var req = t.request(try common.testMessages(a));
    req.tools = &.{.{ .name = "Echo", .description = "d", .input_schema = json.emptyObject() }};
    try std.testing.expectEqualStrings(
        \\{"model":"m","messages":[{"role":"system","content":[{"type":"text","text":"S1"},{"type":"text","text":"S2","cache_control":{"type":"ephemeral"}}]},{"role":"user","content":[{"type":"text","text":"c1"},{"type":"text","text":"hi"}]},{"role":"assistant","content":"t1\nt2","reasoning_content":"hmm","tool_calls":[{"id":"c1","type":"function","function":{"name":"Echo","arguments":"{\"b\":1,\"a\":[2.5]}"}}]},{"role":"tool","tool_call_id":"c1","content":"r1r2"},{"role":"user","content":[{"type":"text","text":"next","cache_control":{"type":"ephemeral"}}]}],"stream":true,"stream_options":{"include_usage":true},"tools":[{"type":"function","function":{"name":"Echo","description":"d","parameters":{}}}],"temperature":0.5,"max_tokens":7,"stop":["X"],"top_k":40,"reasoning_effort":"high","thinking_budget":9,"preserve_thinking":true}
    , try encode(a, t.selection(), req));

    t.params = .{ .effort = .none, .preserve = false };
    t.provider.base_url = "https://api.openai.com/v1";
    const body = try json.parse(a, try encode(a, t.selection(), t.request(try common.testMessages(a))));
    try std.testing.expectEqualStrings("none", json.str(body, "reasoning_effort"));
    try std.testing.expectEqual(32000, json.int(body, "max_completion_tokens"));
    try std.testing.expect(json.get(json.arr(body, "messages")[2], "reasoning_content") == null);
    for ([_][]const u8{ "https://api.openai.com", "HTTPS://API.OpenAI.com:443/v1" }) |u| try std.testing.expect(isOpenAi(u));
    for ([_][]const u8{ "http://api.openai.com/v1", "https://api.openai.com:8443", "https://api.openai.com.example/v1" }) |u| try std.testing.expect(!isOpenAi(u));

    const msgs = [_]types.Message{.{ .role = .user, .blocks = &.{
        .{ .text = .{ .text = "see" } },
        .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "AAA=" } } },
    } }};
    t.model.vision = true;
    const vis = try json.parse(a, try encode(a, t.selection(), t.request(&msgs)));
    const vis_img = json.arr(json.arr(vis, "messages")[1], "content")[1];
    try std.testing.expectEqualStrings("image_url", json.str(vis_img, "type"));
    try std.testing.expectEqualStrings("data:image/png;base64,AAA=", json.str(json.get(vis_img, "image_url").?, "url"));
    t.model.vision = false;
    const novis = try json.parse(a, try encode(a, t.selection(), t.request(&msgs)));
    const novis_img = json.arr(json.arr(novis, "messages")[1], "content")[1];
    try std.testing.expectEqualStrings("text", json.str(novis_img, "type"));
    try std.testing.expectEqualStrings(common.no_vision_text, json.str(novis_img, "text"));
}

test "fuzz wire chat" {
    try common.fuzzDecoder(Decoder, &.{comptime chunk("{\"content\":\"x\",\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"A\",\"arguments\":\"{\"}}]}") ++ "\n" ++ end("tool_calls")});
}
