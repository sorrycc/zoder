//! Google Gemini `streamGenerateContent`.

const std = @import("std");
const json = @import("../../base/json.zig");
const types = @import("../types.zig");
const Aggregator = @import("../Aggregator.zig");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const Object = common.Object;
const Value = json.Value;
const eql = std.mem.eql;

pub const operation = "inference.gemini.stream";
pub const transport = "google-gemini";

pub fn url(arena: Allocator, base_url: []const u8, model: []const u8) Allocator.Error![]const u8 {
    const version = if (endsInVersion(base_url)) "" else "/v1beta";
    const id = if (std.mem.startsWith(u8, model, "models/")) model[7..] else model;
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}{s}/models/", .{ base_url, version });
    for (id) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-_.!~*'()", c) != null) {
            try out.append(arena, c);
        } else try out.print(arena, "%{X:0>2}", .{c});
    }
    try out.appendSlice(arena, ":streamGenerateContent?alt=sse");
    return out.items;
}

/// Whether the path ends in a segment like `v1` or `v1beta2`.
fn endsInVersion(base_url: []const u8) bool {
    const scheme = std.mem.find(u8, base_url, "://") orelse return false;
    const slash = std.mem.findScalarLast(u8, base_url, '/') orelse return false;
    if (slash < scheme + 3) return false;
    const s = base_url[slash + 1 ..];
    if (s.len < 2 or std.ascii.toLower(s[0]) != 'v') return false;
    var i: usize = 1;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == 1) return false;
    const letters = i;
    while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
    if (i > letters) while (i < s.len and std.ascii.isDigit(s[i])) {
        i += 1;
    };
    return i == s.len;
}

pub fn encode(arena: Allocator, sel: types.Selection, req: types.Request) common.EncodeError![]const u8 {
    const p = sel.params;
    var o: Object = .{ .arena = arena };
    try o.put("contents", try encodeContents(arena, sel, req.messages));
    if (req.system.len > 0) try o.put("systemInstruction", .{
        .role = "user",
        .parts = .{.{ .text = try common.systemText(arena, req.system) }},
    });
    if (req.tools.len > 0) {
        var list = json.emptyArray(arena);
        for (req.tools) |t| try json.push(&list, try json.object(arena, .{
            .name = t.name,
            .description = @as(?[]const u8, if (t.description.len > 0) t.description else null),
            .parameters = @as(?Value, if (t.input_schema == .object) try cleanSchema(arena, t.input_schema) else null),
        }));
        try o.put("tools", .{.{ .functionDeclarations = list }});
    }
    var config: Object = .{ .arena = arena };
    try config.putOptional("temperature", common.number(p.temperature));
    try config.putOptional("topP", common.number(p.top_p));
    try config.putOptional("topK", common.number(p.top_k));
    if (p.stop.len > 0) try config.put("stopSequences", p.stop);
    try config.put("maxOutputTokens", common.maxTokens(sel, req));
    if (sel.model.supportsThinking()) {
        if (p.thinkingDisabled()) {
            try config.put("thinkingConfig", .{ .thinkingBudget = 0, .includeThoughts = false });
        } else {
            const budget: ?u32 = if (p.thinking) |t| (if (t == .enabled) t.enabled else null) else null;
            const from_effort: ?u32 = if (p.effort) |e| switch (e) {
                .none => null,
                .low => 1024,
                .medium => 8192,
                .high => 24576,
                .xhigh => 49152,
                .max => 65536,
            } else null;
            try config.put("thinkingConfig", .{ .thinkingBudget = budget orelse from_effort, .includeThoughts = true });
        }
    }
    try o.put("generationConfig", config.value());
    return o.text();
}

fn encodeContents(arena: Allocator, sel: types.Selection, messages: []const types.Message) Allocator.Error!Value {
    var out = json.emptyArray(arena);
    var names: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (messages) |m| {
        var parts = json.emptyArray(arena);
        for (m.blocks) |b| switch (b) {
            .text => |t| try json.push(&parts, try json.object(arena, .{ .text = t.text })),
            .image => |img| if (sel.model.vision) switch (img) {
                .base64 => |x| try json.push(&parts, try json.object(arena, .{ .inlineData = .{ .mimeType = x.media_type, .data = x.data } })),
                .url => |u| try json.push(&parts, try json.object(arena, .{ .fileData = .{ .fileUri = u } })),
            } else try json.push(&parts, try json.object(arena, .{ .text = common.no_vision_text })),
            .thinking => |t| try json.push(&parts, try json.object(arena, .{ .text = t.text, .thought = true, .thoughtSignature = t.signature })),
            .redacted_thinking => {},
            .tool_use => |t| {
                try names.put(arena, t.id, t.name);
                try json.push(&parts, try json.object(arena, .{
                    .functionCall = .{ .name = t.name, .args = t.input },
                    .thoughtSignature = t.replay,
                }));
            },
            .tool_result => |r| {
                // The API matches results by name, not by id.
                const name = names.get(r.tool_use_id) orelse continue;
                const seen = try common.visible(arena, sel, r.content);
                const text = try types.resultText(arena, seen, "\n");
                const response = if (r.is_error) try json.object(arena, .{ .@"error" = text }) else try json.object(arena, .{ .result = text });
                try json.push(&out, try json.object(arena, .{
                    .role = "user",
                    .parts = .{.{ .functionResponse = .{ .name = name, .response = response } }},
                }));
            },
        };
        if (parts.array.items.len > 0)
            try json.push(&out, try json.object(arena, .{ .role = if (m.role == .user) "user" else "model", .parts = parts }));
    }
    return out;
}

const unsupported_keywords = [_][]const u8{ "additionalProperties", "$schema", "$id", "$defs", "definitions", "examples" };

/// Drops keywords the API rejects. Names under `properties` are data.
fn cleanSchema(arena: Allocator, v: Value) Allocator.Error!Value {
    switch (v) {
        .array => |xs| {
            var out = json.emptyArray(arena);
            for (xs.items) |x| try json.push(&out, try cleanSchema(arena, x));
            return out;
        },
        .object => |o| {
            var out = json.emptyObject();
            var it = o.iterator();
            entries: while (it.next()) |e| {
                const key = e.key_ptr.*;
                for (unsupported_keywords) |k| if (eql(u8, k, key)) continue :entries;
                if (eql(u8, key, "properties") and e.value_ptr.* == .object) {
                    var properties = json.emptyObject();
                    var inner = e.value_ptr.object.iterator();
                    while (inner.next()) |p| try json.put(arena, &properties, p.key_ptr.*, try cleanSchema(arena, p.value_ptr.*));
                    try json.put(arena, &out, key, properties);
                } else try json.put(arena, &out, key, try cleanSchema(arena, e.value_ptr.*));
            }
            return out;
        },
        else => return v,
    }
}

/// Function calls arrive whole and without an id.
pub const Decoder = struct {
    g: *Aggregator,
    op: []const u8,
    fallback_model: []const u8,
    started: bool = false,
    next_index: u32 = 0,
    text: ?u32 = null,
    thinking: ?u32 = null,
    saw_tool: bool = false,
    usage: ?types.Usage = null,
    stop_reason: ?types.StopReason = null,

    pub fn init(g: *Aggregator, op: []const u8, fallback_model: []const u8) Decoder {
        return .{ .g = g, .op = op, .fallback_model = fallback_model };
    }

    pub fn isEnd(_: *const Decoder, _: []const u8) bool {
        return false;
    }

    pub fn feed(d: *Decoder, _: []const u8, data: []const u8) Aggregator.Error!void {
        const g = d.g;
        const v = try common.parseEvent(g, d.op, data);
        if (json.get(v, "error")) |e| if (e == .object) {
            const text = try json.sanitizeWtf8(g.arena, json.strOr(e, "message", "unknown error"));
            // The code is the HTTP status the request would have had.
            g.failure = .{ .stream = .{
                .message = try std.fmt.allocPrint(g.arena, "Gemini stream error: {s}", .{text}),
                .body = try common.compact(g.arena, v),
                .status = std.math.cast(u16, common.counter(e, "code") orelse 0),
            } };
            return error.Failed;
        };
        if (json.get(v, "usageMetadata")) |u| if (u == .object) {
            d.usage = .{
                .input = common.counter(u, "promptTokenCount") orelse 0,
                .output = common.counter(u, "candidatesTokenCount") orelse 0,
                .cache_read = common.counter(u, "cachedContentTokenCount") orelse 0,
            };
        };
        if (!d.started) {
            d.started = true;
            try g.start("", json.strOr(v, "modelVersion", d.fallback_model), d.usage);
        }
        const candidates = json.arr(v, "candidates");
        if (candidates.len == 0) return;
        const candidate = candidates[0];
        for (json.arr(json.get(candidate, "content") orelse .null, "parts")) |part| try d.onPart(part);
        const reason = json.str(candidate, "finishReason");
        if (reason.len > 0) {
            try d.closeOne(&d.thinking);
            try d.closeOne(&d.text);
            d.stop_reason = if (d.saw_tool) .tool_use else stopReason(reason);
        }
    }

    pub fn finish(d: *Decoder) Aggregator.Error!void {
        const reason = d.stop_reason orelse return;
        try d.closeOne(&d.thinking);
        try d.closeOne(&d.text);
        try d.g.stop(reason, d.usage);
        try d.g.finish();
    }

    fn onPart(d: *Decoder, part: Value) Aggregator.Error!void {
        const g = d.g;
        const signature: ?Value = if (json.get(part, "thoughtSignature")) |s| (if (s == .string) s else null) else null;
        if (json.get(part, "functionCall")) |call| if (call == .object) {
            try d.closeOne(&d.thinking);
            try d.closeOne(&d.text);
            const i = d.take();
            d.saw_tool = true;
            // The request id keeps ids apart across turns; the block index
            // alone repeats and would mix up results.
            const id = try std.fmt.allocPrint(g.arena, "gemini-tool-{d}-{s}", .{ i, g.request_id[0..@min(8, g.request_id.len)] });
            try g.openTool(i, id, json.str(call, "name"), signature);
            const args = json.get(call, "args") orelse .null;
            try g.delta(i, .{ .input_json = if (args == .null) "{}" else try common.compact(g.arena, args) });
            try g.close(i, null);
            return;
        };
        const s = json.str(part, "text");
        if (s.len == 0) return;
        if (json.boolean(part, "thought")) {
            try d.closeOne(&d.text);
            if (d.thinking == null) {
                d.thinking = d.take();
                try g.openThinking(d.thinking.?, null);
            }
            try g.delta(d.thinking.?, .{ .thinking = s });
            if (signature) |x| try g.delta(d.thinking.?, .{ .signature = x.string });
        } else {
            try d.closeOne(&d.thinking);
            if (d.text == null) {
                d.text = d.take();
                try g.openText(d.text.?);
            }
            try g.delta(d.text.?, .{ .text = s });
        }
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
};

fn stopReason(s: []const u8) types.StopReason {
    if (eql(u8, s, "MAX_TOKENS")) return .max_tokens;
    for ([_][]const u8{ "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY" }) |r| if (eql(u8, s, r)) return .refusal;
    return .end_turn;
}

// ---- tests ------------------------------------------------------------------

fn expectDecode(want: []const u8, events: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(want, try common.decodeForTest(Decoder, arena.allocator(), events));
}

fn frame(comptime parts: []const u8, comptime reason: []const u8) []const u8 {
    return "{\"candidates\":[{\"content\":{\"parts\":[" ++ parts ++ "]}" ++ (if (reason.len > 0) ",\"finishReason\":\"" ++ reason ++ "\"" else "") ++ "}],\"usageMetadata\":{\"promptTokenCount\":8,\"candidatesTokenCount\":3}}";
}

test "wire gemini: thinking, text and tools" {
    try expectDecode(
        \\start(,fallback,in=8)
        \\open0 thinking
        \\delta0 thinking hmm
        \\block0 thinking(hmm,-)
        \\open1 text
        \\delta1 text hi
        \\block1 text(hi)
        \\open2 tool_use
        \\delta2 input_json {"a":1}
        \\block2 tool(gemini-tool-2-r,N,{"a":1}) replay="sig"
        \\done tool_use in=8 out=3 read=0 write=0 blocks=3
        \\
    , &.{ frame("{\"text\":\"hmm\",\"thought\":true}", ""), frame("{\"text\":\"hi\"}", ""), frame("{\"functionCall\":{\"name\":\"N\",\"args\":{\"a\":1}},\"thoughtSignature\":\"sig\"}", "STOP") });
}

test "wire gemini: a call without arguments" {
    for ([_][]const u8{ "{\"functionCall\":{\"name\":\"N\"}}", "{\"functionCall\":{\"name\":\"N\",\"args\":null}}" }) |part| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const event = try std.fmt.allocPrint(arena.allocator(), "{{\"candidates\":[{{\"content\":{{\"parts\":[{s}]}},\"finishReason\":\"STOP\"}}]}}", .{part});
        try expectDecode("start(,fallback,in=0)\nopen0 tool_use\ndelta0 input_json {}\nblock0 tool(gemini-tool-0-r,N,{})\ndone tool_use in=0 out=0 read=0 write=0 blocks=1\n", &.{event});
    }
}

test "wire gemini: limits, refusals, cuts and errors" {
    try expectDecode("start(,fallback,in=8)\nopen0 text\ndelta0 text x\nblock0 text(x)\ndone max_tokens in=8 out=3 read=0 write=0 blocks=1\n", &.{frame("{\"text\":\"x\"}", "MAX_TOKENS")});
    try expectDecode("start(,fallback,in=8)\ndone refusal in=8 out=3 read=0 write=0 blocks=0\n", &.{frame("", "SAFETY")});
    try expectDecode("start(,fallback,in=8)\nopen0 text\ndelta0 text x\n", &.{frame("{\"text\":\"x\"}", "")});
    try expectDecode("Failed: Gemini stream error: m\n", &.{"{\"error\":{\"message\":\"m\"}}"});
}

test "wire gemini: split and lone surrogates in thinking, text, and function args" {
    try expectDecode(
        "start(,fallback,in=8)\n" ++
            "open0 thinking\n" ++
            "delta0 thinking t \n" ++
            "delta0 thinking 😀\n" ++
            "block0 thinking(t 😀,-)\n" ++
            "open1 text\n" ++
            "delta1 text hi \n" ++
            "delta1 text 😀\n" ++
            "delta1 text \u{FFFD}\n" ++
            "block1 text(hi 😀\u{FFFD})\n" ++
            "open2 tool_use\n" ++
            "delta2 input_json {\"msg\":\"\u{FFFD}\"}\n" ++
            "block2 tool(gemini-tool-2-r,Echo,{\"msg\":\"\u{FFFD}\"})\n" ++
            "done tool_use in=8 out=3 read=0 write=0 blocks=3\n",
        &.{
        frame("{\"text\":\"t \\ud83d\",\"thought\":true}", ""),
        frame("{\"text\":\"\"}", ""),
        frame("{\"text\":\"\\ude00\",\"thought\":true}", ""),
        frame("{\"text\":\"hi \\ud83d\"}", ""),
        frame("{\"text\":\"\\ude00\\ud83d\"}", ""),
        frame("{\"functionCall\":{\"name\":\"Echo\",\"args\":{\"msg\":\"\\ud83d\"}}}", "STOP"),
    });
}

test "wire gemini: request body and URL" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("http://h/v1beta/models/m%2Fx:streamGenerateContent?alt=sse", try url(a, "http://h", "models/m/x"));
    try std.testing.expectEqualStrings("http://h/p/v1/models/m:streamGenerateContent?alt=sse", try url(a, "http://h/p/v1", "m"));
    try std.testing.expect(endsInVersion("http://h/v1beta2") and !endsInVersion("http://v1") and !endsInVersion("http://h/v1x!"));

    var t: common.TestRequest = .{};
    t.model.thinking_modes = &.{.enabled};
    t.params = .{ .effort = .high, .top_p = 0.9 };
    var req = t.request(try common.testMessages(a));
    req.tools = &.{.{ .name = "Echo", .description = "d", .input_schema = try json.parse(a, "{\"$schema\":\"x\",\"properties\":{\"examples\":{\"type\":\"string\",\"examples\":[1]}},\"additionalProperties\":false}") }};
    try std.testing.expectEqualStrings(
        \\{"contents":[{"role":"user","parts":[{"text":"c1"},{"text":"hi"}]},{"role":"model","parts":[{"text":"hmm","thought":true,"thoughtSignature":"sig"},{"text":"t1"},{"text":"t2"},{"functionCall":{"name":"Echo","args":{"b":1,"a":[2.5]}},"thoughtSignature":"ts"}]},{"role":"user","parts":[{"functionResponse":{"name":"Echo","response":{"error":"r1\nr2"}}}]},{"role":"user","parts":[{"text":"next"}]}],"systemInstruction":{"role":"user","parts":[{"text":"S1\n\nS2"}]},"tools":[{"functionDeclarations":[{"name":"Echo","description":"d","parameters":{"properties":{"examples":{"type":"string"}}}}]}],"generationConfig":{"topP":0.9,"maxOutputTokens":64000,"thinkingConfig":{"thinkingBudget":24576,"includeThoughts":true}}}
    , try encode(a, t.selection(), req));

    const imgs = [_]types.Message{.{ .role = .user, .blocks = &.{
        .{ .text = .{ .text = "see" } },
        .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "AAA=" } } },
    } }};
    t.model.vision = true;
    const vis = try json.parse(a, try encode(a, t.selection(), t.request(&imgs)));
    const vis_inline = json.get(json.arr(json.arr(vis, "contents")[0], "parts")[1], "inlineData").?;
    try std.testing.expectEqualStrings("image/png", json.str(vis_inline, "mimeType"));
    try std.testing.expectEqualStrings("AAA=", json.str(vis_inline, "data"));
    t.model.vision = false;
    const novis = try json.parse(a, try encode(a, t.selection(), t.request(&imgs)));
    try std.testing.expectEqualStrings(common.no_vision_text, json.str(json.arr(json.arr(novis, "contents")[0], "parts")[1], "text"));
}

test "fuzz wire gemini" {
    try common.fuzzDecoder(Decoder, &.{comptime frame("{\"text\":\"a\",\"thought\":true}", "") ++ "\n" ++ frame("{\"functionCall\":{\"name\":\"N\",\"args\":{}}}", "STOP")});
}
