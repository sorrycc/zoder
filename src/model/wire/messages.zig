//! Anthropic Messages.

const std = @import("std");
const json = @import("../../base/json.zig");
const types = @import("../types.zig");
const Aggregator = @import("../Aggregator.zig");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const Object = common.Object;
const Value = json.Value;
const eql = std.mem.eql;

pub const operation = "inference.messages.stream";
pub const transport = "anthropic-messages";

pub fn url(arena: Allocator, base_url: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/v1/messages", .{base_url});
}

pub fn encode(arena: Allocator, sel: types.Selection, req: types.Request) common.EncodeError![]const u8 {
    const p = sel.params;
    const cache: ?Value = if (sel.provider.promptCache(sel.model)) |ttl| try common.cacheControl(arena, ttl) else null;
    var o: Object = .{ .arena = arena };
    try o.put("model", sel.model.id);
    try o.put("max_tokens", common.maxTokens(sel, req));

    const Projected = struct { role: types.Role, content: std.ArrayList(Value) };
    var projected: std.ArrayList(Projected) = .empty;
    for (req.messages) |m| {
        var blocks: std.ArrayList(Value) = .empty;
        for (m.blocks) |b| if (try encodeBlock(arena, sel, b, p.preserve != false)) |v| try blocks.append(arena, v);
        if (blocks.items.len == 0) continue;
        if (projected.items.len > 0 and projected.items[projected.items.len - 1].role == m.role) {
            try projected.items[projected.items.len - 1].content.appendSlice(arena, blocks.items);
        } else {
            try projected.append(arena, .{ .role = m.role, .content = blocks });
        }
    }
    var last_user: ?usize = null;
    if (cache != null) {
        var i = projected.items.len;
        while (i > 0) {
            i -= 1;
            if (projected.items[i].role == .user) {
                last_user = i;
                break;
            }
        }
    }
    var messages = json.emptyArray(arena);
    for (projected.items, 0..) |*pm, mi| {
        const list = pm.content.items;
        if (last_user == mi) try json.put(arena, &list[list.len - 1], "cache_control", cache.?);
        var content = json.emptyArray(arena);
        try content.array.appendSlice(list);
        try json.push(&messages, try json.object(arena, .{ .role = @as([]const u8, @tagName(pm.role)), .content = content }));
    }
    try o.put("messages", messages);
    try o.put("stream", true);

    var system = json.emptyArray(arena);
    const mark = if (cache != null) common.lastSystemBlock(req.system) else null;
    for (req.system, 0..) |b, i| {
        if (b.text.text.len == 0) continue;
        try json.push(&system, try json.object(arena, .{
            .type = "text",
            .text = b.text.text,
            .cache_control = @as(?Value, if (mark == i) cache else null),
        }));
    }
    if (system.array.items.len > 0) try o.put("system", system);

    if (req.tools.len > 0) {
        var tools = json.emptyArray(arena);
        for (req.tools) |t| {
            var schema = try json.object(arena, .{ .type = "object" });
            if (t.input_schema == .object) {
                var it = t.input_schema.object.iterator();
                while (it.next()) |e| try json.put(arena, &schema, e.key_ptr.*, e.value_ptr.*);
            }
            try json.push(&tools, try json.object(arena, .{
                .name = t.name,
                .description = @as(?[]const u8, if (t.description.len > 0) t.description else null),
                .input_schema = schema,
            }));
        }
        try o.put("tools", tools);
    }
    try o.putOptional("temperature", common.number(p.temperature));
    if (p.stop.len > 0) try o.put("stop_sequences", p.stop);
    try o.putOptional("top_p", common.number(p.top_p));
    try o.putOptional("top_k", common.number(p.top_k));
    if (sel.model.supportsThinking()) {
        if (p.thinkingDisabled()) {
            try o.put("thinking", .{ .type = "disabled" });
        } else {
            if (p.thinking) |t| switch (t) {
                .enabled => |budget| try o.put("thinking", .{ .type = "enabled", .budget_tokens = budget }),
                .adaptive => try o.put("thinking", .{ .type = "adaptive" }),
                .disabled => {},
            };
            if (p.effort) |e| try o.put("output_config", .{ .effort = @as([]const u8, @tagName(e)) });
        }
    }
    return o.text();
}

/// Whether a thinking block actually emits a wire block in Anthropic Messages.
/// Mirrors QC `hasThinkingPayload` so recovery does not retry after removing only empty blocks.
pub fn hasThinkingPayload(b: types.Block) bool {
    return switch (b) {
        .thinking => |t| t.text.len > 0 or (if (t.signature) |s| s.len > 0 else false),
        .redacted_thinking => |t| t.data.len > 0,
        else => false,
    };
}

/// Validates a `block=messages.<m>.content.<b>` wire coordinate against the
/// projected Messages request and returns the 0-based emitted thinking block
/// index where removal should start, or null when the target is missing,
/// invalid, unsigned, or ambiguous. Mirrors QC `findRejectedThinkingIndex`.
pub fn findRejectedThinkingIndex(
    arena: Allocator,
    sel: types.Selection,
    req: types.Request,
    location: []const u8,
) Allocator.Error!?usize {
    const coord = parseBlockLocation(location) orelse return null;
    const preserve = sel.params.preserve != false;

    const WireBlock = struct {
        kind: enum { thinking, redacted_thinking, tool_result, other },
        identity: []const u8 = "",
    };
    const WireMsg = struct {
        role: types.Role,
        blocks: std.ArrayList(WireBlock) = .empty,
    };

    var wire_msgs: std.ArrayList(WireMsg) = .empty;
    for (req.messages) |m| {
        var blocks: std.ArrayList(WireBlock) = .empty;
        for (m.blocks) |b| {
            const wb: ?WireBlock = switch (b) {
                .text => |t| if (t.text.len == 0) null else .{ .kind = .other },
                .image => .{ .kind = .other },
                .thinking => |t| if (!preserve or !hasThinkingPayload(b)) null else .{
                    .kind = .thinking,
                    .identity = t.signature orelse "",
                },
                .redacted_thinking => |t| if (!preserve or !hasThinkingPayload(b)) null else .{
                    .kind = .redacted_thinking,
                    .identity = t.data,
                },
                .tool_use => .{ .kind = .other },
                .tool_result => |r| if (r.tool_use_id.len == 0) null else .{ .kind = .tool_result },
            };
            if (wb) |x| try blocks.append(arena, x);
        }
        if (blocks.items.len == 0) continue;
        if (wire_msgs.items.len > 0 and wire_msgs.items[wire_msgs.items.len - 1].role == m.role) {
            try wire_msgs.items[wire_msgs.items.len - 1].blocks.appendSlice(arena, blocks.items);
        } else {
            try wire_msgs.append(arena, .{ .role = m.role, .blocks = blocks });
        }
    }

    if (coord.msg >= wire_msgs.items.len) return null;
    const msg = &wire_msgs.items[coord.msg];
    if (msg.role != .assistant or coord.block >= msg.blocks.items.len) return null;
    const target = msg.blocks.items[coord.block];
    if (target.kind != .thinking and target.kind != .redacted_thinking) return null;
    if (target.identity.len == 0) return null;

    // Active tool turn: a contiguous run of thinking/redacted_thinking blocks
    // must be kept or removed as a unit.
    var start = coord.block;
    if (wire_msgs.items.len >= 2 and coord.msg == wire_msgs.items.len - 2) {
        const last = &wire_msgs.items[wire_msgs.items.len - 1];
        if (last.role == .user) {
            var has_tool_result = false;
            for (last.blocks.items) |b| if (b.kind == .tool_result) {
                has_tool_result = true;
                break;
            };
            if (has_tool_result) {
                while (start > 0) {
                    const prev = msg.blocks.items[start - 1];
                    if (prev.kind != .thinking and prev.kind != .redacted_thinking) break;
                    start -= 1;
                }
            }
        }
    }

    // Duplicate signatures/data cannot be uniquely targeted.
    var emitted: usize = 0;
    var found: ?usize = null;
    for (wire_msgs.items, 0..) |wm, wi| {
        if (wm.role != .assistant) continue;
        for (wm.blocks.items, 0..) |cand, bi| {
            if (cand.kind != .thinking and cand.kind != .redacted_thinking) continue;
            if (!(wi == coord.msg and bi == coord.block) and
                cand.kind == target.kind and
                eql(u8, cand.identity, target.identity))
            {
                return null;
            }
            if (wi == coord.msg and bi == start) found = emitted;
            emitted += 1;
        }
    }
    return found;
}

const BlockCoord = struct { msg: usize, block: usize };

/// Parses `location` (e.g. `kind=prefix; block=messages.1.content.1`) matching
/// QC's `^\s*block\s*=\s*messages\.(\d{1,6})\.content\.(\d{1,6})\s*$` with
/// exactly one `block=` field.
fn parseBlockLocation(location: []const u8) ?BlockCoord {
    var found_field: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, location, ';');
    while (it.next()) |raw| {
        const trimmed = trimAsciiWs(raw);
        if (!std.mem.startsWith(u8, trimmed, "block")) continue;
        const after_key = trimAsciiWs(trimmed["block".len..]);
        if (after_key.len == 0 or after_key[0] != '=') continue;
        if (found_field != null) return null;
        found_field = trimAsciiWs(after_key[1..]);
    }
    const val = found_field orelse return null;
    return parseMessagesContentCoord(val);
}

/// Parses exact `messages.<1..6 digits>.content.<1..6 digits>`.
pub fn parseMessagesContentCoord(s: []const u8) ?BlockCoord {
    if (!std.mem.startsWith(u8, s, "messages.")) return null;
    const after_msgs = s["messages.".len..];
    const dot = std.mem.findScalar(u8, after_msgs, '.') orelse return null;
    const msg_digits = after_msgs[0..dot];
    const msg = parseShortUint(msg_digits) orelse return null;
    const rest = after_msgs[dot + 1 ..];
    if (!std.mem.startsWith(u8, rest, "content.")) return null;
    const block_digits = rest["content.".len..];
    const block = parseShortUint(block_digits) orelse return null;
    return .{ .msg = msg, .block = block };
}

fn parseShortUint(s: []const u8) ?usize {
    if (s.len == 0 or s.len > 6) return null;
    var acc: usize = 0;
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
        acc = acc * 10 + (ch - '0');
    }
    return acc;
}

fn trimAsciiWs(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// null for blocks the API would reject.
fn encodeBlock(arena: Allocator, sel: types.Selection, b: types.Block, preserve: bool) Allocator.Error!?Value {
    switch (b) {
        .text => |t| return if (t.text.len == 0) null else try json.object(arena, .{ .type = "text", .text = t.text }),
        .image => |img| return if (sel.model.vision)
            try img.toJson(arena)
        else
            try json.object(arena, .{ .type = "text", .text = common.no_vision_text }),
        .thinking => |t| {
            const signature = t.signature orelse "";
            if (!preserve or !hasThinkingPayload(b)) return null;
            return try json.object(arena, .{ .type = "thinking", .thinking = t.text, .signature = signature });
        },
        .redacted_thinking => |t| {
            if (!preserve or !hasThinkingPayload(b)) return null;
            return try json.object(arena, .{ .type = "redacted_thinking", .data = t.data });
        },
        .tool_use => |t| return try json.object(arena, .{ .type = "tool_use", .id = t.id, .name = t.name, .input = t.input }),
        .tool_result => |r| {
            if (r.tool_use_id.len == 0) return null;
            return try json.object(arena, .{
                .type = "tool_result",
                .tool_use_id = r.tool_use_id,
                .content = try common.visible(arena, sel, r.content),
                .is_error = @as(?bool, if (r.is_error) true else null),
            });
        },
    }
}

/// Unknown block types are skipped and the remaining blocks renumbered.
pub const Decoder = struct {
    g: *Aggregator,
    op: []const u8,
    message_id: ?[]const u8 = null,
    /// Only thinking arrived so far, so the server may start over.
    replaceable: bool = true,
    next_index: u32 = 0,
    /// Wire index to block index, for open blocks.
    indexes: std.AutoArrayHashMapUnmanaged(u32, u32) = .empty,
    usage: WireUsage = .{},
    stopped: bool = false,

    const WireUsage = struct {
        input: ?u64 = null,
        output: ?u64 = null,
        cache_write: ?u64 = null,
        cache_read: ?u64 = null,

        /// A missing or null counter keeps its previous value.
        fn merge(u: *WireUsage, v: ?Value) void {
            const x = v orelse return;
            u.input = common.counter(x, "input_tokens") orelse u.input;
            u.output = common.counter(x, "output_tokens") orelse u.output;
            u.cache_write = common.counter(x, "cache_creation_input_tokens") orelse u.cache_write;
            u.cache_read = common.counter(x, "cache_read_input_tokens") orelse u.cache_read;
        }

        fn total(u: WireUsage) types.Usage {
            const read = u.cache_read orelse 0;
            const write = u.cache_write orelse 0;
            return .{
                .input = if (u.input) |n| n +| read +| write else 0,
                .output = u.output orelse 0,
                .cache_read = read,
                .cache_write = write,
            };
        }
    };

    pub fn init(g: *Aggregator, op: []const u8, _: []const u8) Decoder {
        return .{ .g = g, .op = op };
    }

    pub fn isEnd(d: *const Decoder, _: []const u8) bool {
        return d.stopped;
    }

    pub fn feed(d: *Decoder, _: []const u8, data: []const u8) Aggregator.Error!void {
        const g = d.g;
        const v = try common.parseEvent(g, d.op, data);
        const kind = json.str(v, "type");
        if (eql(u8, kind, "message_start")) {
            const message = json.get(v, "message") orelse .null;
            const id = try json.sanitizeWtf8(g.arena, json.str(message, "id"));
            if (d.message_id) |old| {
                const blank = std.mem.trim(u8, old, " ").len == 0 or std.mem.trim(u8, id, " ").len == 0;
                if (!d.replaceable or blank or eql(u8, old, id)) return g.protocolError("Unexpected repeated Messages message_start");
                g.restart();
                d.indexes.clearRetainingCapacity();
                d.next_index = 0;
                d.usage = .{};
            }
            d.message_id = try g.arena.dupe(u8, id);
            d.usage.merge(json.get(message, "usage"));
            try g.start(id, json.str(message, "model"), d.usage.total());
        } else if (eql(u8, kind, "content_block_start")) {
            try d.blockStart(common.index(v, "index") orelse 0, json.get(v, "content_block") orelse .null);
        } else if (eql(u8, kind, "content_block_delta")) {
            const delta = json.get(v, "delta") orelse .null;
            const name = json.str(delta, "type");
            const thinking = eql(u8, name, "thinking_delta") or eql(u8, name, "signature_delta");
            const i = d.indexes.get(common.index(v, "index") orelse 0) orelse {
                d.replaceable = false;
                return;
            };
            if (!thinking) d.replaceable = false;
            if (eql(u8, name, "text_delta")) try g.delta(i, .{ .text = json.str(delta, "text") });
            if (eql(u8, name, "thinking_delta")) try g.delta(i, .{ .thinking = json.str(delta, "thinking") });
            if (eql(u8, name, "signature_delta")) try g.delta(i, .{ .signature = json.str(delta, "signature") });
            if (eql(u8, name, "input_json_delta")) try g.delta(i, .{ .input_json = json.str(delta, "partial_json") });
        } else if (eql(u8, kind, "content_block_stop")) {
            const entry = d.indexes.fetchOrderedRemove(common.index(v, "index") orelse 0) orelse {
                d.replaceable = false;
                return;
            };
            try g.close(entry.value, null);
        } else if (eql(u8, kind, "message_delta")) {
            d.replaceable = false;
            d.usage.merge(json.get(v, "usage"));
            try g.stop(stopReason(json.str(json.get(v, "delta") orelse .null, "stop_reason")), d.usage.total());
        } else if (eql(u8, kind, "message_stop")) {
            d.replaceable = false;
            if (g.stop_reason == null) return;
            d.stopped = true;
            try g.finish();
        } else if (eql(u8, kind, "error")) {
            const e = json.get(v, "error") orelse .null;
            const code = json.str(e, "type");
            const text = json.str(e, "message");
            const sep = if (code.len > 0 and text.len > 0) ": " else "";
            const detail = if (code.len + text.len > 0) text else "unknown error";
            return g.streamError(
                try std.fmt.allocPrint(g.arena, "Messages stream error: {s}{s}{s}", .{ code, sep, detail }),
                if (code.len > 0) code else null,
                try common.compact(g.arena, v),
            );
        } else if (!eql(u8, kind, "ping")) d.replaceable = false;
    }

    pub fn finish(_: *Decoder) Aggregator.Error!void {}

    fn blockStart(d: *Decoder, wire_index: u32, b: Value) Aggregator.Error!void {
        const g = d.g;
        const kind = json.str(b, "type");
        const thinking = eql(u8, kind, "thinking");
        const redacted = eql(u8, kind, "redacted_thinking");
        if (d.indexes.contains(wire_index) or !(thinking or redacted)) d.replaceable = false;
        const i = d.next_index;
        if (eql(u8, kind, "text")) {
            try g.openText(i);
            const text = json.str(b, "text");
            if (text.len > 0) try g.delta(i, .{ .text = text });
        } else if (thinking) {
            try g.openThinking(i, null);
            const text = json.str(b, "thinking");
            if (text.len > 0) try g.delta(i, .{ .thinking = text });
            const signature = json.str(b, "signature");
            if (signature.len > 0) try g.delta(i, .{ .signature = signature });
        } else if (redacted) {
            try g.openRedacted(i, json.str(b, "data"), null);
        } else if (eql(u8, kind, "tool_use")) {
            try g.openTool(i, json.str(b, "id"), json.str(b, "name"), null);
            if (json.get(b, "input")) |input| if (input == .object and input.object.count() > 0)
                try g.delta(i, .{ .input_json = try common.compact(g.arena, input) });
        } else return;
        try d.indexes.put(g.arena, wire_index, i);
        d.next_index += 1;
    }
};

fn stopReason(s: []const u8) types.StopReason {
    const names: std.StaticStringMap(types.StopReason) = comptime .initComptime(.{
        .{ "max_tokens", .max_tokens }, .{ "model_context_window_exceeded", .max_tokens },
        .{ "tool_use", .tool_use },     .{ "refusal", .refusal },
    });
    return names.get(s) orelse .end_turn;
}

// ---- tests ------------------------------------------------------------------

fn expectDecode(want: []const u8, events: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(want, try common.decodeForTest(Decoder, arena.allocator(), events));
}

fn started(comptime id: []const u8) []const u8 {
    return "{\"type\":\"message_start\",\"message\":{\"id\":\"" ++ id ++ "\",\"model\":\"c\",\"usage\":{\"input_tokens\":7,\"cache_read_input_tokens\":3,\"cache_creation_input_tokens\":2,\"output_tokens\":1}}}";
}
fn open(comptime i: []const u8, comptime block: []const u8) []const u8 {
    return "{\"type\":\"content_block_start\",\"index\":" ++ i ++ ",\"content_block\":" ++ block ++ "}";
}
fn piece(comptime i: []const u8, comptime d: []const u8) []const u8 {
    return "{\"type\":\"content_block_delta\",\"index\":" ++ i ++ ",\"delta\":" ++ d ++ "}";
}
fn closed(comptime i: []const u8) []const u8 {
    return "{\"type\":\"content_block_stop\",\"index\":" ++ i ++ "}";
}
fn stopped(comptime reason: []const u8) [2][]const u8 {
    return .{ "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"" ++ reason ++ "\"},\"usage\":{\"output_tokens\":5,\"input_tokens\":null}}", "{\"type\":\"message_stop\"}" };
}

test "wire messages: thinking, unknown blocks, text and usage" {
    try expectDecode(
        \\start(a,c,in=12)
        \\open0 thinking
        \\delta0 thinking hmm
        \\delta0 signature sig
        \\block0 thinking(hmm,sig)
        \\open1 text
        \\delta1 text hi
        \\block1 text(hi)
        \\done end_turn in=12 out=5 read=3 write=2 blocks=2
        \\
    , &(.{
        started("a"),
        "{\"type\":\"ping\"}",
        open("0", "{\"type\":\"thinking\",\"thinking\":\"\"}"),
        piece("0", "{\"type\":\"thinking_delta\",\"thinking\":\"hmm\"}"),
        piece("0", "{\"type\":\"signature_delta\",\"signature\":\"sig\"}"),
        closed("0"),
        open("1", "{\"type\":\"server_tool_use\",\"id\":\"x\"}"),
        piece("1", "{\"type\":\"input_json_delta\",\"partial_json\":\"{\"}"),
        closed("1"),
        open("2", "{\"type\":\"text\",\"text\":\"\"}"),
        piece("2", "{\"type\":\"text_delta\",\"text\":\"hi\"}"),
        closed("2"),
    } ++ stopped("end_turn")));
}

test "wire messages: tools, limits and cuts" {
    const tool = [_][]const u8{ started("a"), open("0", "{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"N\",\"input\":{}}"), piece("0", "{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"a\\\":1}\"}") };
    try expectDecode(
        \\start(a,c,in=12)
        \\open0 tool_use
        \\delta0 input_json {"a":1}
        \\block0 tool(t,N,{"a":1})
        \\done tool_use in=12 out=5 read=3 write=2 blocks=1
        \\
    , &(tool ++ .{closed("0")} ++ stopped("tool_use")));
    try expectDecode(
        \\start(a,c,in=12)
        \\open0 tool_use
        \\delta0 input_json {"a":1}
        \\done max_tokens in=12 out=5 read=3 write=2 blocks=0 cut=t/N
        \\
    , &(tool ++ stopped("max_tokens")));
    try expectDecode("start(a,c,in=12)\nopen0 tool_use\ndelta0 input_json {\"a\":1}\n", &tool);
}

test "wire messages: errors and restarts" {
    try expectDecode("Failed: Messages stream error: overloaded_error: busy\n", &.{"{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}"});
    const thought = [_][]const u8{ started("a"), open("0", "{\"type\":\"thinking\",\"thinking\":\"x\"}") };
    // `restart` drops the first attempt from the output.
    try expectDecode("start(b,c,in=12)\n", &(thought ++ .{started("b")}));
    try expectDecode("start(a,c,in=12)\nopen0 text\nProtocol: Unexpected repeated Messages message_start\n", &.{ started("a"), open("0", "{\"type\":\"text\",\"text\":\"\"}"), started("b") });
}

test "wire messages: split and lone surrogates across ping gaps" {
    try expectDecode(
        "start(a,c,in=12)\n" ++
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
            "delta2 input_json {\"x\":\"\n" ++
            "delta2 input_json 😀\"}\n" ++
            "block2 tool(t1,Echo,{\"x\":\"😀\"})\n" ++
            "done tool_use in=12 out=5 read=3 write=2 blocks=3\n",
        &(.{
        started("a"),
        open("0", "{\"type\":\"thinking\",\"thinking\":\"t \\ud83d\"}"),
        "{\"type\":\"ping\"}",
        piece("0", "{\"type\":\"thinking_delta\",\"thinking\":\"\\ude00\"}"),
        closed("0"),
        open("1", "{\"type\":\"text\",\"text\":\"\"}"),
        piece("1", "{\"type\":\"text_delta\",\"text\":\"hi \\ud83d\"}"),
        "{\"type\":\"ping\"}",
        piece("1", "{\"type\":\"text_delta\",\"text\":\"\\ude00\\ud83d\"}"),
        closed("1"),
        open("2", "{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Echo\",\"input\":{}}"),
        piece("2", "{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"x\\\":\\\"\\ud83d\"}"),
        "{\"type\":\"ping\"}",
        piece("2", "{\"type\":\"input_json_delta\",\"partial_json\":\"\\ude00\\\"}\"}"),
        closed("2"),
    } ++ stopped("tool_use")));
}

test "wire messages: request body" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: common.TestRequest = .{};
    t.provider.protocol = .messages;
    t.provider.cache_ttl = .@"1h";
    t.model.thinking_modes = &.{.enabled};
    t.params = .{ .effort = .low, .thinking = .{ .enabled = 9 } };
    var req = t.request(try common.testMessages(a));
    req.max_output_tokens = 64;
    req.tools = &.{.{ .name = "Echo", .description = "", .input_schema = try json.parse(a, "{\"properties\":{}}") }};
    try std.testing.expectEqualStrings(
        \\{"model":"m","max_tokens":64,"messages":[{"role":"user","content":[{"type":"text","text":"c1"},{"type":"text","text":"hi"}]},{"role":"assistant","content":[{"type":"thinking","thinking":"hmm","signature":"sig"},{"type":"redacted_thinking","data":"enc"},{"type":"text","text":"t1"},{"type":"text","text":"t2"},{"type":"tool_use","id":"c1","name":"Echo","input":{"b":1,"a":[2.5]}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"c1","content":[{"type":"text","text":"r1"},{"type":"text","text":"r2"}],"is_error":true},{"type":"text","text":"next","cache_control":{"type":"ephemeral","ttl":"1h"}}]}],"stream":true,"system":[{"type":"text","text":"S1"},{"type":"text","text":"S2","cache_control":{"type":"ephemeral","ttl":"1h"}}],"tools":[{"name":"Echo","input_schema":{"type":"object","properties":{}}}],"thinking":{"type":"enabled","budget_tokens":9},"output_config":{"effort":"low"}}
    , try encode(a, t.selection(), req));

    t.provider.cache_ttl = null;
    t.params = .{ .effort = .none, .preserve = false };
    const body = try json.parse(a, try encode(a, t.selection(), t.request(try common.testMessages(a))));
    try std.testing.expectEqualStrings("disabled", json.str(json.get(body, "thinking").?, "type"));
    try std.testing.expectEqual(3, json.arr(json.arr(body, "messages")[1], "content").len);
    try std.testing.expect(json.get(json.arr(body, "system")[1], "cache_control") == null);

    // User image blocks follow model vision capability.
    const msgs = [_]types.Message{.{ .role = .user, .blocks = &.{
        .{ .text = .{ .text = "see" } },
        .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "AAA=" } } },
    } }};
    t.model.vision = true;
    const vis = try json.parse(a, try encode(a, t.selection(), t.request(&msgs)));
    const vis_img = json.arr(json.arr(vis, "messages")[0], "content")[1];
    try std.testing.expectEqualStrings("image", json.str(vis_img, "type"));
    try std.testing.expectEqualStrings("image/png", json.str(json.get(vis_img, "source").?, "media_type"));
    t.model.vision = false;
    const novis = try json.parse(a, try encode(a, t.selection(), t.request(&msgs)));
    const novis_img = json.arr(json.arr(novis, "messages")[0], "content")[1];
    try std.testing.expectEqualStrings("text", json.str(novis_img, "type"));
    try std.testing.expectEqualStrings(common.no_vision_text, json.str(novis_img, "text"));
}

test "fuzz wire messages" {
    try common.fuzzDecoder(Decoder, &.{comptime started("a") ++ "\n" ++ open("0", "{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"N\",\"input\":{\"a\":1}}") ++ "\n" ++ closed("0") ++ "\n" ++ stopped("tool_use")[0] ++ "\n" ++ stopped("tool_use")[1]});
}
