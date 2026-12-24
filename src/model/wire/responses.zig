//! OpenAI Responses, without server-side state.

const std = @import("std");
const json = @import("../../base/json.zig");
const types = @import("../types.zig");
const Aggregator = @import("../Aggregator.zig");
const errors = @import("../errors.zig");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const Object = common.Object;
const Value = json.Value;
const eql = std.mem.eql;

pub const operation = "inference.responses.stream";
pub const transport = "openai-responses";

/// Adds `/v1` unless the base URL already ends in `/v1` or `/responses`.
pub fn url(arena: Allocator, base_url: []const u8) Allocator.Error![]const u8 {
    if (std.mem.endsWith(u8, base_url, "/responses")) return base_url;
    const version = if (std.mem.endsWith(u8, base_url, "/v1")) "" else "/v1";
    return std.fmt.allocPrint(arena, "{s}{s}/responses", .{ base_url, version });
}

pub fn encode(arena: Allocator, sel: types.Selection, req: types.Request) common.EncodeError![]const u8 {
    const p = sel.params;
    if (p.stop.len > 0) return error.Unsupported;
    var input = json.emptyArray(arena);
    if (req.system.len > 0) try json.push(&input, try message(arena, "developer", .{ .string = try common.systemText(arena, req.system) }));
    for (req.messages) |m| switch (m.role) {
        .user => try encodeUser(arena, sel, &input, m),
        .assistant => try encodeAssistant(arena, &input, m, p.preserve != false),
    };
    var o: Object = .{ .arena = arena };
    try o.put("model", sel.model.id);
    try o.put("input", input);
    try o.put("stream", true);
    try o.put("store", false);
    try o.put("include", .{"reasoning.encrypted_content"});
    try o.put("prompt_cache_key", req.session_id);
    if (req.tools.len > 0) {
        var tools = json.emptyArray(arena);
        for (req.tools) |t| try json.push(&tools, try json.object(arena, .{
            .type = "function",
            .name = t.name,
            .description = @as(?[]const u8, if (t.description.len > 0) t.description else null),
            .parameters = if (t.input_schema == .object) t.input_schema else try json.object(arena, .{ .type = "object", .properties = .{} }),
            .strict = false,
        }));
        try o.put("tools", tools);
    }
    try o.putOptional("temperature", common.number(p.temperature));
    try o.put("max_output_tokens", common.maxTokens(sel, req));
    try o.putOptional("top_p", common.number(p.top_p));
    if (sel.model.supportsThinking()) {
        if (effort(p)) |e| {
            try o.put("reasoning", .{ .effort = e, .summary = @as(?[]const u8, if (eql(u8, e, "none")) null else "auto") });
        } else if (p.thinking) |t| if (t == .adaptive) try o.put("reasoning", .{ .summary = "auto" });
    }
    return o.text();
}

/// The explicit effort, or the one closest to a fixed budget.
fn effort(p: @import("../../config/providers.zig").GenParams) ?[]const u8 {
    if (p.thinkingDisabled()) return "none";
    if (p.effort) |e| return @tagName(e);
    const budget = switch (p.thinking orelse return null) {
        .enabled => |b| b,
        else => return null,
    };
    return if (budget <= 1024) "low" else if (budget <= 8192) "medium" else if (budget <= 24576) "high" else if (budget <= 49152) "xhigh" else "max";
}

fn message(arena: Allocator, role: []const u8, content: Value) Allocator.Error!Value {
    return json.object(arena, .{ .type = "message", .role = role, .content = content });
}

/// Text alone stays a string.
fn toolOutput(arena: Allocator, sel: types.Selection, given: Value) Allocator.Error!Value {
    const content = try common.visible(arena, sel, given);
    if (!common.hasImage(content)) return .{ .string = try types.resultText(arena, content, "\n") };
    var parts = json.emptyArray(arena);
    for (json.items(content)) |x| try json.push(&parts, if (types.isImage(x))
        try json.object(arena, .{ .type = "input_image", .image_url = try common.imageUrl(arena, x) })
    else
        try json.object(arena, .{ .type = "input_text", .text = json.str(x, "text") }));
    return parts;
}

fn encodeUser(arena: Allocator, sel: types.Selection, input: *Value, m: types.Message) Allocator.Error!void {
    var parts = json.emptyArray(arena);
    for (m.blocks) |b| switch (b) {
        .text => |t| try json.push(&parts, try json.object(arena, .{ .type = "input_text", .text = t.text })),
        .image => |img| try json.push(&parts, if (sel.model.vision)
            try json.object(arena, .{ .type = "input_image", .image_url = try img.dataUrl(arena), .detail = "auto" })
        else
            try json.object(arena, .{ .type = "input_text", .text = common.no_vision_text })),
        .tool_result => |r| if (r.tool_use_id.len > 0) try json.push(input, try json.object(arena, .{
            .type = "function_call_output",
            .call_id = r.tool_use_id,
            .output = try toolOutput(arena, sel, r.content),
        })),
        else => {},
    };
    const list = parts.array.items;
    if (list.len == 0) return;
    const single_text = list.len == 1 and eql(u8, json.str(list[0], "type"), "input_text");
    try json.push(input, try message(arena, "user", if (single_text) json.get(list[0], "text").? else parts));
}

const Draft = struct { id: []const u8, thinking: std.ArrayList(u8) = .empty, record: Value = .null, encrypted: ?[]const u8 = null };

fn encodeAssistant(arena: Allocator, input: *Value, m: types.Message, preserve: bool) Allocator.Error!void {
    var drafts: std.ArrayList(Draft) = .empty;
    const Item = union(enum) { text: []const u8, draft: usize };
    var items: std.ArrayList(Item) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    for (m.blocks) |b| switch (b) {
        .text => |t| try texts.append(arena, t.text),
        .thinking, .redacted_thinking => {
            const replay = (if (b == .thinking) b.thinking.replay else b.redacted_thinking.replay) orelse continue;
            const id = json.str(replay, "id");
            if (!preserve or id.len == 0) continue;
            const at = for (drafts.items, 0..) |d, i| {
                if (eql(u8, d.id, id)) break i;
            } else blk: {
                if (texts.items.len > 0) try items.append(arena, .{ .text = try std.mem.join(arena, "\n", texts.items) });
                texts = .empty;
                try drafts.append(arena, .{ .id = id });
                try items.append(arena, .{ .draft = drafts.items.len - 1 });
                break :blk drafts.items.len - 1;
            };
            const d = &drafts.items[at];
            if (b == .thinking) {
                try d.thinking.appendSlice(arena, b.thinking.text);
                d.record = replay;
            } else {
                if (d.encrypted == null and b.redacted_thinking.data.len > 0) d.encrypted = b.redacted_thinking.data;
                if (d.record == .null) d.record = replay;
            }
        },
        else => {},
    };
    if (texts.items.len > 0) try items.append(arena, .{ .text = try std.mem.join(arena, "\n", texts.items) });
    for (items.items) |item| switch (item) {
        .text => |t| if (t.len > 0) try json.push(input, try message(arena, "assistant", .{ .string = t })),
        .draft => |i| if (try reasoningItem(arena, drafts.items[i])) |v| try json.push(input, v),
    };
    for (m.blocks) |b| if (b == .tool_use) try json.push(input, try json.object(arena, .{
        .type = "function_call",
        .call_id = b.tool_use.id,
        .name = b.tool_use.name,
        .arguments = try common.compact(arena, b.tool_use.input),
    }));
}

/// null when the record holds neither visible nor encrypted reasoning.
fn reasoningItem(arena: Allocator, d: Draft) Allocator.Error!?Value {
    var visible = false;
    var summary = json.emptyArray(arena);
    var content = json.emptyArray(arena);
    for (json.arr(d.record, "summary")) |part| {
        const text = json.str(part, "text");
        visible = visible or text.len > 0;
        try json.push(&summary, try json.object(arena, .{ .type = "summary_text", .text = text }));
    }
    for (json.arr(d.record, "content")) |part| {
        const text = json.str(part, "text");
        visible = visible or text.len > 0;
        try json.push(&content, try json.object(arena, .{ .type = "reasoning_text", .text = text }));
    }
    const has_content = content.array.items.len > 0;
    if (summary.array.items.len == 0 and !has_content and d.thinking.items.len > 0) {
        visible = true;
        try json.push(&summary, try json.object(arena, .{ .type = "summary_text", .text = d.thinking.items }));
    }
    if (d.encrypted == null and !visible) return null;
    const status = json.str(d.record, "status");
    return try json.object(arena, .{
        .type = "reasoning",
        .id = d.id,
        .summary = summary,
        .content = @as(?Value, if (has_content) content else null),
        .encrypted_content = d.encrypted,
        .status = @as(?[]const u8, if (status.len > 0) status else null),
    });
}

/// Blocks open lazily, keyed by output index. A finished item supplies its
/// full text when no delta arrived.
pub const Decoder = struct {
    g: *Aggregator,
    op: []const u8,
    started: bool = false,
    stopped: bool = false,
    next_index: u32 = 0,
    saw_tool: bool = false,
    saw_refusal: bool = false,
    open: std.AutoArrayHashMapUnmanaged(u32, Open) = .empty,

    const Open = struct { block: u32, kind: enum { text, thinking, tool }, streamed: bool = false };

    pub fn init(g: *Aggregator, op: []const u8, _: []const u8) Decoder {
        return .{ .g = g, .op = op };
    }

    pub fn isEnd(d: *const Decoder, data: []const u8) bool {
        return d.stopped or eql(u8, data, "[DONE]");
    }

    pub fn feed(d: *Decoder, _: []const u8, data: []const u8) Aggregator.Error!void {
        if (d.isEnd(data)) return;
        const g = d.g;
        const v = try common.parseEvent(g, d.op, data);
        const kind = json.str(v, "type");
        const response = json.get(v, "response") orelse .null;
        if (eql(u8, kind, "error")) {
            const code = errors.codeText(g.arena, json.get(v, "code"));
            const text = json.str(v, "message");
            const sep = if (code != null and text.len > 0) ": " else "";
            return g.streamError(try std.fmt.allocPrint(g.arena, "Responses stream error: {s}{s}{s}", .{ code orelse "", sep, text }), code, try common.compact(g.arena, v));
        }
        if (eql(u8, kind, "response.failed")) {
            const e = json.get(response, "error") orelse .null;
            const code = errors.codeText(g.arena, json.get(e, "code"));
            const text = if (e == .object) try std.fmt.allocPrint(g.arena, "{s}: {s}", .{ code orelse "", json.str(e, "message") }) else "unknown error";
            return g.streamError(try std.fmt.allocPrint(g.arena, "Responses request failed: {s}", .{text}), code, try common.compact(g.arena, try json.object(g.arena, .{ .@"error" = e })));
        }
        if (!d.started) {
            d.started = true;
            const described = eql(u8, kind, "response.created") or eql(u8, kind, "response.in_progress");
            const r: Value = if (described) response else .null;
            try g.start(json.str(r, "id"), json.str(r, "model"), null);
        }
        const i = common.index(v, "output_index") orelse 0;
        const item = json.get(v, "item") orelse .null;
        if (eql(u8, kind, "response.output_item.added")) {
            if (eql(u8, json.str(item, "type"), "function_call")) try d.openTool(i, item);
        } else if (eql(u8, kind, "response.output_text.delta")) {
            try d.onText(i, json.str(v, "delta"));
        } else if (eql(u8, kind, "response.refusal.delta")) {
            d.saw_refusal = true;
            try d.onText(i, json.str(v, "delta"));
        } else if (eql(u8, kind, "response.reasoning_summary_part.added")) {
            if (json.int(v, "summary_index") > 0) try d.onThinking(i, json.str(v, "item_id"), "\n\n");
        } else if (eql(u8, kind, "response.reasoning_text.delta") or eql(u8, kind, "response.reasoning_summary_text.delta")) {
            try d.onThinking(i, json.str(v, "item_id"), json.str(v, "delta"));
        } else if (eql(u8, kind, "response.function_call_arguments.delta")) {
            const args = json.str(v, "delta");
            if (d.open.getPtr(i)) |b| if (b.kind == .tool and args.len > 0) {
                b.streamed = true;
                try g.delta(b.block, .{ .input_json = args });
            };
        } else if (eql(u8, kind, "response.output_item.done")) {
            try d.itemDone(i, item);
        } else if (eql(u8, kind, "response.completed") or eql(u8, kind, "response.incomplete")) {
            try d.complete(response);
        }
    }

    pub fn finish(_: *Decoder) Aggregator.Error!void {}

    fn take(d: *Decoder) u32 {
        d.next_index += 1;
        return d.next_index - 1;
    }

    fn close(d: *Decoder, i: u32, replay: ?Value) Aggregator.Error!void {
        const entry = d.open.fetchOrderedRemove(i) orelse return;
        try d.g.close(entry.value.block, replay);
    }

    fn openTool(d: *Decoder, i: u32, item: Value) Aggregator.Error!void {
        d.saw_tool = true;
        try d.close(i, null);
        const block = d.take();
        try d.open.put(d.g.arena, i, .{ .block = block, .kind = .tool });
        try d.g.openTool(block, json.str(item, "call_id"), json.str(item, "name"), null);
    }

    fn onText(d: *Decoder, i: u32, s: []const u8) Aggregator.Error!void {
        if (s.len == 0) return;
        if (d.open.get(i) == null or d.open.get(i).?.kind != .text) {
            try d.close(i, null);
            const block = d.take();
            try d.open.put(d.g.arena, i, .{ .block = block, .kind = .text });
            try d.g.openText(block);
        }
        const b = d.open.getPtr(i).?; // opened above
        b.streamed = true;
        try d.g.delta(b.block, .{ .text = s });
    }

    fn onThinking(d: *Decoder, i: u32, item_id: []const u8, s: []const u8) Aggregator.Error!void {
        if (s.len == 0) return;
        if (d.open.get(i) == null or d.open.get(i).?.kind != .thinking) {
            try d.close(i, null);
            const block = d.take();
            try d.open.put(d.g.arena, i, .{ .block = block, .kind = .thinking });
            try d.g.openThinking(block, try json.object(d.g.arena, .{ .id = item_id, .type = "reasoning" }));
        }
        const b = d.open.getPtr(i).?; // opened above
        b.streamed = true;
        try d.g.delta(b.block, .{ .thinking = s });
    }

    fn itemDone(d: *Decoder, i: u32, item: Value) Aggregator.Error!void {
        const g = d.g;
        const kind = json.str(item, "type");
        const streamed = if (d.open.get(i)) |b| b.streamed else false;
        if (eql(u8, kind, "message")) {
            if (!streamed) {
                var all: std.ArrayList(u8) = .empty;
                for (json.arr(item, "content")) |part| {
                    const refusal = eql(u8, json.str(part, "type"), "refusal");
                    if (refusal) d.saw_refusal = true;
                    try all.appendSlice(g.arena, json.str(part, if (refusal) "refusal" else "text"));
                }
                try d.onText(i, all.items);
            }
            try d.close(i, null);
        } else if (eql(u8, kind, "function_call")) {
            if (d.open.get(i) == null or d.open.get(i).?.kind != .tool) try d.openTool(i, item);
            const b = d.open.get(i).?; // opened above
            const args = json.str(item, "arguments");
            if (!b.streamed and args.len > 0) try g.delta(b.block, .{ .input_json = args });
            try d.close(i, null);
        } else if (eql(u8, kind, "reasoning")) {
            const id = json.str(item, "id");
            if (!streamed) try d.onThinking(i, id, try visibleReasoning(g.arena, item));
            const record = try reasoningRecord(g.arena, item);
            const had_block = d.open.contains(i);
            try d.close(i, record);
            const encrypted = json.str(item, "encrypted_content");
            if (encrypted.len > 0) {
                const block = d.take();
                try g.openRedacted(block, encrypted, if (had_block) try json.object(g.arena, .{ .id = id, .type = "reasoning" }) else record);
                try g.close(block, null);
            }
        } else try d.close(i, null);
    }

    fn complete(d: *Decoder, response: Value) Aggregator.Error!void {
        const g = d.g;
        d.stopped = true;
        const why = json.str(json.get(response, "incomplete_details") orelse .null, "reason");
        const reason: types.StopReason = if (eql(u8, why, "max_output_tokens"))
            .max_tokens
        else if (eql(u8, why, "content_filter") or d.saw_refusal)
            .refusal
        else if (d.saw_tool) .tool_use else .end_turn;
        for (d.open.values()) |b| {
            if (reason != .max_tokens or b.kind != .tool) try g.close(b.block, null);
        }
        const usage: ?types.Usage = if (json.get(response, "usage")) |u| (if (u == .object) .{
            .input = common.counter(u, "input_tokens") orelse 0,
            .output = common.counter(u, "output_tokens") orelse 0,
            .cache_read = common.counter(json.get(u, "input_tokens_details") orelse .null, "cached_tokens") orelse 0,
        } else null) else null;
        try g.stop(reason, usage);
        try g.finish();
    }
};

fn visibleReasoning(arena: Allocator, item: Value) Allocator.Error![]const u8 {
    const summary = json.arr(item, "summary");
    var parts: std.ArrayList([]const u8) = .empty;
    for (if (summary.len > 0) summary else json.arr(item, "content")) |p| {
        const s = json.str(p, "text");
        if (s.len > 0) try parts.append(arena, s);
    }
    return std.mem.join(arena, "\n\n", parts.items);
}

/// What must be sent back with the next request, without the ciphertext.
fn reasoningRecord(arena: Allocator, item: Value) Allocator.Error!Value {
    const status = json.str(item, "status");
    return json.object(arena, .{
        .id = json.str(item, "id"),
        .type = "reasoning",
        .status = @as(?[]const u8, if (status.len > 0) status else null),
        .summary = try textParts(arena, json.arr(item, "summary")),
        .content = @as(?Value, if (json.get(item, "content")) |c| (if (c == .array) try textParts(arena, c.array.items) else null) else null),
    });
}

fn textParts(arena: Allocator, parts: []const Value) Allocator.Error!Value {
    var out = json.emptyArray(arena);
    for (parts) |p| try json.push(&out, try json.object(arena, .{ .type = json.str(p, "type"), .text = json.str(p, "text") }));
    return out;
}

// ---- tests ------------------------------------------------------------------

fn expectDecode(want: []const u8, events: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(want, try common.decodeForTest(Decoder, arena.allocator(), events));
}

const created = "{\"type\":\"response.created\",\"response\":{\"id\":\"r\",\"model\":\"g\"}}";
const completed = "{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":9,\"input_tokens_details\":{\"cached_tokens\":2},\"output_tokens\":3}}}";

test "wire responses: reasoning, text and tools" {
    try expectDecode(
        \\start(r,g,in=0)
        \\open0 thinking
        \\delta0 thinking a
        \\delta0 thinking
    ++ " \n\n\n" ++
        \\delta0 thinking b
        \\block0 thinking(a
        \\
        \\b,-) replay={"id":"rs","summary":[{"text":"a","type":"summary_text"},{"text":"b","type":"summary_text"}],"type":"reasoning"}
        \\open1 redacted_thinking
        \\block1 redacted(enc) replay={"id":"rs","type":"reasoning"}
        \\open2 text
        \\delta2 text hi
        \\block2 text(hi)
        \\open3 tool_use
        \\delta3 input_json {"a":1}
        \\block3 tool(c,N,{"a":1})
        \\done tool_use in=9 out=3 read=2 write=0 blocks=4
        \\
    , &.{
        created,
        "{\"type\":\"response.reasoning_summary_text.delta\",\"output_index\":0,\"item_id\":\"rs\",\"delta\":\"a\"}",
        "{\"type\":\"response.reasoning_summary_part.added\",\"output_index\":0,\"item_id\":\"rs\",\"summary_index\":1}",
        "{\"type\":\"response.reasoning_summary_text.delta\",\"output_index\":0,\"item_id\":\"rs\",\"delta\":\"b\"}",
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"a\"},{\"type\":\"summary_text\",\"text\":\"b\"}],\"encrypted_content\":\"enc\"}}",
        "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"hi\"}]}}",
        "{\"type\":\"response.output_item.added\",\"output_index\":2,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"N\"}}",
        "{\"type\":\"response.output_item.done\",\"output_index\":2,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"N\",\"arguments\":\"{\\\"a\\\":1}\"}}",
        completed,
    });
}

test "wire responses: limits, refusals, cuts and errors" {
    const tool = "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"N\"}}";
    try expectDecode("start(r,g,in=0)\nopen0 tool_use\ndone max_tokens in=0 out=0 read=0 write=0 blocks=0 cut=c/N\n", &.{ created, tool, "{\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}" });
    try expectDecode("start(r,g,in=0)\nopen0 text\ndelta0 text no\nblock0 text(no)\ndone refusal in=9 out=3 read=2 write=0 blocks=1\n", &.{ created, "{\"type\":\"response.refusal.delta\",\"output_index\":0,\"delta\":\"no\"}", completed });
    try expectDecode("start(r,g,in=0)\nopen0 text\ndelta0 text x\n", &.{ created, "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"x\"}" });
    try expectDecode("Failed: Responses stream error: c: m\n", &.{"{\"type\":\"error\",\"code\":\"c\",\"message\":\"m\"}"});
    try expectDecode("Failed: Responses request failed: server_error: m\n", &.{"{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"m\"}}}"});
}

test "wire responses: split and lone surrogates in reasoning, text, and tool arguments" {
    try expectDecode(
        "start(r,g,in=0)\n" ++
            "open0 thinking\n" ++
            "delta0 thinking t \n" ++
            "delta0 thinking 😀\n" ++
            "block0 thinking(t 😀,-) replay={\"id\":\"rs\",\"summary\":[{\"text\":\"t 😀\",\"type\":\"summary_text\"}],\"type\":\"reasoning\"}\n" ++
            "open1 text\n" ++
            "delta1 text hi \n" ++
            "delta1 text 😀\n" ++
            "delta1 text \u{FFFD}\n" ++
            "block1 text(hi 😀\u{FFFD})\n" ++
            "open2 tool_use\n" ++
            "delta2 input_json {\"x\":\"\n" ++
            "delta2 input_json 😀\"}\n" ++
            "block2 tool(c1,Echo,{\"x\":\"😀\"})\n" ++
            "done tool_use in=9 out=3 read=2 write=0 blocks=3\n",
        &.{
        created,
        "{\"type\":\"response.reasoning_summary_text.delta\",\"output_index\":0,\"item_id\":\"rs\",\"delta\":\"t \\ud83d\"}",
        "{\"type\":\"response.reasoning_summary_text.delta\",\"output_index\":0,\"item_id\":\"rs\",\"delta\":\"\\ude00\"}",
        "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"t \\ud83d\\ude00\"}]}}",
        "{\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"hi \\ud83d\"}",
        "{\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"\\ude00\\ud83d\"}",
        "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"hi \\ud83d\\ude00\\ud83d\"}]}}",
        "{\"type\":\"response.output_item.added\",\"output_index\":2,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"Echo\"}}",
        "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":2,\"delta\":\"{\\\"x\\\":\\\"\\ud83d\"}",
        "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":2,\"delta\":\"\\ude00\\\"}\"}",
        "{\"type\":\"response.output_item.done\",\"output_index\":2,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"Echo\",\"arguments\":\"{\\\"x\\\":\\\"\\ud83d\\ude00\\\"}\"}}",
        completed,
    });
}

test "wire responses: request body and URL" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("http://h/v1/responses", try url(a, "http://h"));
    try std.testing.expectEqualStrings("http://h/x/v1/responses", try url(a, "http://h/x/v1"));
    try std.testing.expectEqualStrings("http://h/responses", try url(a, "http://h/responses"));

    var t: common.TestRequest = .{};
    t.model.thinking_modes = &.{.adaptive};
    t.params = .{ .effort = .medium };
    try std.testing.expectEqualStrings(
        \\{"model":"m","input":[{"type":"message","role":"developer","content":"S1\n\nS2"},{"type":"message","role":"user","content":[{"type":"input_text","text":"c1"},{"type":"input_text","text":"hi"}]},{"type":"reasoning","id":"rs","summary":[{"type":"summary_text","text":"hmm"}],"encrypted_content":"enc"},{"type":"message","role":"assistant","content":"t1\nt2"},{"type":"function_call","call_id":"c1","name":"Echo","arguments":"{\"b\":1,\"a\":[2.5]}"},{"type":"function_call_output","call_id":"c1","output":"r1\nr2"},{"type":"message","role":"user","content":"next"}],"stream":true,"store":false,"include":["reasoning.encrypted_content"],"prompt_cache_key":"sid","max_output_tokens":32000,"reasoning":{"effort":"medium","summary":"auto"}}
    , try encode(a, t.selection(), t.request(try common.testMessages(a))));

    t.params = .{ .effort = .none };
    const off = try json.parse(a, try encode(a, t.selection(), t.request(&.{})));
    try std.testing.expect(json.get(json.get(off, "reasoning").?, "summary") == null);
    t.params = .{ .stop = &.{"x"} };
    try std.testing.expectError(error.Unsupported, encode(a, t.selection(), t.request(&.{})));

    t.params = .{};
    const img_only = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "AAA=" } } }} }};
    t.model.vision = true;
    const vis = try json.parse(a, try encode(a, t.selection(), t.request(&img_only)));
    const vis_part = json.arr(json.arr(vis, "input")[1], "content")[0];
    try std.testing.expectEqualStrings("input_image", json.str(vis_part, "type"));
    try std.testing.expectEqualStrings("data:image/png;base64,AAA=", json.str(vis_part, "image_url"));
    try std.testing.expectEqualStrings("auto", json.str(vis_part, "detail"));
    t.model.vision = false;
    const novis = try json.parse(a, try encode(a, t.selection(), t.request(&img_only)));
    try std.testing.expectEqualStrings(common.no_vision_text, json.str(json.arr(novis, "input")[1], "content"));
}

test "fuzz wire responses" {
    try common.fuzzDecoder(Decoder, &.{created ++ "\n{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs\",\"summary\":[{\"text\":\"a\"}],\"encrypted_content\":\"e\"}}\n" ++ completed});
}
