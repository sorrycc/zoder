//! MCP prompt arguments and response conversion. Argument mapping follows QC
//! `cli/services/McpPromptLoader.ts`. Prompt responses preserve each message's
//! role, keep text unquoted, handle embedded resources, and reject images.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const types = @import("../model/types.zig");
const result = @import("result.zig");
const Allocator = std.mem.Allocator;

pub const Arg = struct {
    name: []const u8,
    description: []const u8 = "",
    required: bool = false,
};

pub const ParsedArgs = union(enum) {
    /// JSON object of string values to pass to `prompts/get`.
    ok: json.Value,
    /// User-facing error (for example missing required arguments).
    err: []const u8,
};

/// Parses user argument text (`--key="val"`, `--key=val`, and quoted/unquoted
/// positional words) onto `defs`.
pub fn parseArgs(a: Allocator, user_args: []const u8, defs: []const Arg) Allocator.Error!ParsedArgs {
    var named: std.StringHashMapUnmanaged([]const u8) = .empty;
    var positional_buf: std.ArrayList(u8) = .empty;

    var i: usize = 0;
    while (i < user_args.len) {
        // Leave quoted spans intact so `--key=val` inside a quoted positional
        // argument is not stolen as a named argument.
        if (user_args[i] == '"' and (i == 0 or user_args[i - 1] != '\\')) {
            if (try readQuoted(a, user_args, i)) |q| {
                try positional_buf.appendSlice(a, user_args[i..q.end]);
                i = q.end;
                continue;
            }
        }
        if (i == 0 or std.ascii.isWhitespace(user_args[i - 1])) {
            if (try matchNamed(a, user_args, i)) |m| {
                try named.put(a, m.key, m.value);
                i = m.end;
                continue;
            }
        }
        try positional_buf.append(a, user_args[i]);
        i += 1;
    }

    var positional: std.ArrayList([]const u8) = .empty;
    const pos_text = util.trimSpace(positional_buf.items);
    var j: usize = 0;
    while (j < pos_text.len) {
        while (j < pos_text.len and std.ascii.isWhitespace(pos_text[j])) j += 1;
        if (j >= pos_text.len) break;
        if (pos_text[j] == '"') {
            if (try readQuoted(a, pos_text, j)) |q| {
                try positional.append(a, q.value);
                j = q.end;
                continue;
            }
        }
        const tok = try readUnquoted(a, pos_text, j);
        try positional.append(a, tok.value);
        j = tok.end;
    }

    var out = json.emptyObject();
    if (defs.len == 0) return .{ .ok = out };

    for (defs) |arg| {
        if (named.get(arg.name)) |val| if (val.len > 0) {
            try json.put(a, &out, arg.name, .{ .string = val });
        };
    }

    var unfilled: std.ArrayList(Arg) = .empty;
    for (defs) |arg| {
        if (json.get(out, arg.name) == null) try unfilled.append(a, arg);
    }

    if (unfilled.items.len == 1) {
        if (positional.items.len > 0) {
            try json.put(a, &out, unfilled.items[0].name, .{ .string = try std.mem.join(a, " ", positional.items) });
        }
    } else {
        for (unfilled.items, 0..) |arg, idx| {
            if (idx < positional.items.len) {
                try json.put(a, &out, arg.name, .{ .string = positional.items[idx] });
            }
        }
    }

    var missing: std.ArrayList([]const u8) = .empty;
    for (defs) |arg| {
        if (!arg.required) continue;
        const val = json.str(out, arg.name);
        if (val.len == 0) try missing.append(a, try std.fmt.allocPrint(a, "--{s}", .{arg.name}));
    }
    if (missing.items.len > 0) {
        return .{ .err = try std.fmt.allocPrint(a, "Missing required argument(s): {s}", .{try std.mem.join(a, ", ", missing.items)}) };
    }
    return .{ .ok = out };
}

const NamedMatch = struct { key: []const u8, value: []const u8, end: usize };

fn matchNamed(a: Allocator, s: []const u8, start: usize) Allocator.Error!?NamedMatch {
    if (start + 3 > s.len or s[start] != '-' or s[start + 1] != '-') return null;
    // Key runs up to `=` without spaces so an unrelated `--flag` earlier does
    // not swallow the rest of the line.
    var k = start + 2;
    while (k < s.len and s[k] != '=' and !std.ascii.isWhitespace(s[k])) k += 1;
    if (k == start + 2 or k >= s.len or s[k] != '=') return null;
    const key = s[start + 2 .. k];
    const vstart = k + 1;
    if (vstart >= s.len or std.ascii.isWhitespace(s[vstart])) return null;
    if (s[vstart] == '"') {
        const q = try readQuoted(a, s, vstart) orelse return null;
        return .{ .key = key, .value = q.value, .end = q.end };
    }
    const u = try readUnquoted(a, s, vstart);
    return .{ .key = key, .value = u.value, .end = u.end };
}

const Token = struct { value: []const u8, end: usize };

fn readQuoted(a: Allocator, s: []const u8, start: usize) Allocator.Error!?Token {
    if (start >= s.len or s[start] != '"') return null;
    var out: std.ArrayList(u8) = .empty;
    var i = start + 1;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            try out.append(a, s[i + 1]);
            i += 2;
            continue;
        }
        if (s[i] == '"') return .{ .value = out.items, .end = i + 1 };
        try out.append(a, s[i]);
        i += 1;
    }
    return null;
}

fn readUnquoted(a: Allocator, s: []const u8, start: usize) Allocator.Error!Token {
    var out: std.ArrayList(u8) = .empty;
    var i = start;
    while (i < s.len and !std.ascii.isWhitespace(s[i])) {
        if (s[i] == '\\' and i + 1 < s.len) {
            try out.append(a, s[i + 1]);
            i += 2;
            continue;
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return .{ .value = out.items, .end = i };
}

// ---- prompts/get response ---------------------------------------------------

pub const Converted = union(enum) {
    ok: []const types.Message,
    err: []const u8,
};

/// Converts a `prompts/get` JSON result into model messages. Preserves each
/// message's `user`/`assistant` role, supports text and resource content, and
/// rejects images, empty responses, and trailing assistant messages.
pub fn convertResult(a: Allocator, server: []const u8, v: json.Value) Allocator.Error!Converted {
    if (json.get(v, "error")) |e| if (e != .null) {
        const detail = switch (e) {
            .string => |s| s,
            .object => blk: {
                const m = json.str(e, "message");
                break :blk if (m.len > 0) m else try json.stringify(a, e);
            },
            else => try json.stringify(a, e),
        };
        return .{ .err = try std.fmt.allocPrint(a, "Error invoking prompt: {s}", .{detail}) };
    };

    const raw_msgs = json.get(v, "messages") orelse .null;
    if (raw_msgs != .array or raw_msgs.array.items.len == 0) {
        return .{ .err = "Received an empty or invalid prompt response from the server." };
    }

    var out: std.ArrayList(types.Message) = .empty;
    for (raw_msgs.array.items) |m| {
        if (m != .object) return .{ .err = "Received an empty or invalid prompt response from the server." };
        const role_name = json.str(m, "role");
        const role: types.Role = if (std.mem.eql(u8, role_name, "user"))
            .user
        else if (std.mem.eql(u8, role_name, "assistant"))
            .assistant
        else
            return .{ .err = "Received an invalid prompt message role from the server." };

        const content = json.get(m, "content") orelse .null;
        const items: []const json.Value = switch (content) {
            .object => &.{content},
            .array => |arr| arr.items,
            else => return .{ .err = "Received an empty or invalid prompt response from the server." },
        };
        if (items.len == 0) return .{ .err = "Received an empty or invalid prompt response from the server." };

        var blocks: std.ArrayList(types.Block) = .empty;
        for (items) |b| {
            switch (try convertBlock(a, server, b)) {
                .ok => |text| try blocks.append(a, .{ .text = .{ .text = text } }),
                .err => |why| return .{ .err = why },
            }
        }
        // Merge consecutive messages with the same role so provider requests
        // never contain adjacent assistant turns.
        if (out.items.len > 0 and out.items[out.items.len - 1].role == role) {
            const prev = &out.items[out.items.len - 1];
            prev.blocks = try std.mem.concat(a, types.Block, &.{ prev.blocks, blocks.items });
        } else {
            try out.append(a, .{ .role = role, .blocks = blocks.items });
        }
    }

    if (out.items[out.items.len - 1].role == .assistant) {
        return .{ .err = "MCP prompt cannot end with an assistant message." };
    }
    // Wire encoders drop empty text blocks; a trailing empty user message after
    // an assistant message would leave the request ending with assistant.
    if (out.items.len > 1 and !hasText(out.items[out.items.len - 1].blocks)) {
        return .{ .err = "MCP prompt cannot end with an empty user message after an assistant message." };
    }
    return .{ .ok = out.items };
}

fn hasText(blocks: []const types.Block) bool {
    for (blocks) |b| if (b == .text and b.text.text.len > 0) return true;
    return false;
}

const BlockResult = union(enum) { ok: []const u8, err: []const u8 };

fn convertBlock(a: Allocator, server: []const u8, b: json.Value) Allocator.Error!BlockResult {
    if (b != .object) return .{ .err = "Received an empty or invalid prompt response from the server." };
    const kind = json.str(b, "type");
    if (std.mem.eql(u8, kind, "text")) {
        const tv = json.get(b, "text") orelse return .{ .err = "Received an empty or invalid prompt response from the server." };
        if (tv != .string) return .{ .err = "Received an empty or invalid prompt response from the server." };
        return .{ .ok = try result.clean(a, tv.string) };
    }
    if (std.mem.eql(u8, kind, "resource")) {
        const r = json.get(b, "resource") orelse .null;
        if (r != .object) return .{ .err = "Received an empty or invalid prompt response from the server." };
        const uri = json.strOr(r, "uri", "unknown URI");
        if (json.get(r, "text")) |tv| if (tv == .string) {
            return .{ .ok = try std.fmt.allocPrint(a, "[Resource from {s} at {s}] {s}", .{ server, uri, try result.clean(a, tv.string) }) };
        };
        if (json.get(r, "blob")) |bv| if (bv == .string and bv.string.len > 0) {
            const mime = json.strOr(r, "mimeType", "application/octet-stream");
            const essence = mimeEssence(mime);
            if (std.ascii.startsWithIgnoreCase(essence, "image/")) {
                return .{ .err = "MCP prompt returned image content, which is not supported." };
            }
            const bytes = try decodeBase64(a, bv.string) orelse return .{ .err = "MCP prompt returned a resource with invalid base64 data." };
            if (isTextMime(essence) and std.unicode.utf8ValidateSlice(bytes)) {
                return .{ .ok = try std.fmt.allocPrint(a, "[Resource from {s} at {s}] {s}", .{ server, uri, try result.clean(a, bytes) }) };
            }
            return .{ .ok = try std.fmt.allocPrint(a, "[Resource from {s} at {s}] Binary content ({s}, {d} bytes)", .{ server, uri, mime, bytes.len }) };
        };
        return .{ .err = "Received an empty or invalid prompt response from the server." };
    }
    if (std.mem.eql(u8, kind, "resource_link")) {
        const title = json.str(b, "title");
        const name = if (title.len > 0) title else json.strOr(b, "name", "resource");
        const about = json.str(b, "description");
        return .{ .ok = try std.fmt.allocPrint(a, "[Resource link: {s}] {s}{s}{s}{s}", .{ name, json.str(b, "uri"), if (about.len > 0) " (" else "", about, if (about.len > 0) ")" else "" }) };
    }
    if (std.mem.eql(u8, kind, "image")) {
        return .{ .err = "MCP prompt returned image content, which is not supported." };
    }
    if (std.mem.eql(u8, kind, "audio")) {
        return .{ .err = "MCP prompt returned audio content, which is not supported." };
    }
    return .{ .err = "Received an empty or invalid prompt response from the server." };
}

fn mimeEssence(mime: []const u8) []const u8 {
    const semi = std.mem.findScalar(u8, mime, ';') orelse mime.len;
    return util.trimSpace(mime[0..semi]);
}

fn isTextMime(essence: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(essence, "text/") or
        std.ascii.eqlIgnoreCase(essence, "application/json") or
        std.ascii.eqlIgnoreCase(essence, "application/xml");
}

fn decodeBase64(a: Allocator, data: []const u8) Allocator.Error!?[]const u8 {
    var text: std.ArrayList(u8) = try .initCapacity(a, data.len);
    for (data) |ch| switch (ch) {
        ' ', '\t', '\r', '\n' => {},
        '-' => text.appendAssumeCapacity('+'),
        '_' => text.appendAssumeCapacity('/'),
        else => text.appendAssumeCapacity(ch),
    };
    const bare = std.mem.trimEnd(u8, text.items, "=");
    const decoder = std.base64.standard_no_pad.Decoder;
    const out = try a.alloc(u8, decoder.calcSizeForSlice(bare) catch return null);
    decoder.decode(out, bare) catch return null;
    return out;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "mcp prompts: parseArgs positional and named" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Multi-word positional
    {
        const defs = [_]Arg{ .{ .name = "arg1", .required = true }, .{ .name = "arg2", .required = true } };
        const r = (try parseArgs(a, "hello world", &defs)).ok;
        try testing.expectEqualStrings("hello", json.str(r, "arg1"));
        try testing.expectEqualStrings("world", json.str(r, "arg2"));
    }
    // Quoted multi-word positional
    {
        const defs = [_]Arg{ .{ .name = "arg1", .required = true }, .{ .name = "arg2", .required = true } };
        const r = (try parseArgs(a, "\"hello world\" foo", &defs)).ok;
        try testing.expectEqualStrings("hello world", json.str(r, "arg1"));
        try testing.expectEqualStrings("foo", json.str(r, "arg2"));
    }
    // Single positional joins remaining words
    {
        const defs = [_]Arg{.{ .name = "arg1", .required = true }};
        const r = (try parseArgs(a, "hello world", &defs)).ok;
        try testing.expectEqualStrings("hello world", json.str(r, "arg1"));
    }
    // Escaped quotes and backslashes
    {
        const defs = [_]Arg{.{ .name = "arg1", .required = true }};
        const r = (try parseArgs(a, "\"hello \\\"world\\\"\"", &defs)).ok;
        try testing.expectEqualStrings("hello \"world\"", json.str(r, "arg1"));
        const r2 = (try parseArgs(a, "\"hello\\\\world\"", &defs)).ok;
        try testing.expectEqualStrings("hello\\world", json.str(r2, "arg1"));
    }
    // Escaped quote at start is literal
    {
        const defs = [_]Arg{ .{ .name = "arg1", .required = true }, .{ .name = "arg2", .required = true } };
        const r = (try parseArgs(a, "\\\"hello world", &defs)).ok;
        try testing.expectEqualStrings("\"hello", json.str(r, "arg1"));
        try testing.expectEqualStrings("world", json.str(r, "arg2"));
    }
    // Complex mix of named and positional
    {
        const defs = [_]Arg{
            .{ .name = "pos1", .required = true },
            .{ .name = "named1", .required = true },
            .{ .name = "pos2", .required = true },
            .{ .name = "named2", .required = true },
            .{ .name = "pos3", .required = true },
        };
        const r = (try parseArgs(a, "p1 --named1=\"value 1\" \"p2 has spaces\" --named2=value2 \"p3 \\\"with quotes\\\"\"", &defs)).ok;
        try testing.expectEqualStrings("p1", json.str(r, "pos1"));
        try testing.expectEqualStrings("value 1", json.str(r, "named1"));
        try testing.expectEqualStrings("p2 has spaces", json.str(r, "pos2"));
        try testing.expectEqualStrings("value2", json.str(r, "named2"));
        try testing.expectEqualStrings("p3 \"with quotes\"", json.str(r, "pos3"));
    }
    // Missing required arguments (both multi-arg and single-arg)
    {
        const defs = [_]Arg{
            .{ .name = "name", .required = true },
            .{ .name = "age", .required = true },
            .{ .name = "species", .required = true },
        };
        try testing.expectEqualStrings("Missing required argument(s): --age, --species", (try parseArgs(a, "leo", &defs)).err);
    }
    {
        const defs = [_]Arg{.{ .name = "topic", .required = true }};
        try testing.expectEqualStrings("Missing required argument(s): --topic", (try parseArgs(a, "", &defs)).err);
    }
    // Single optional argument with empty input succeeds without inserting empty key
    {
        const defs = [_]Arg{.{ .name = "topic", .required = false }};
        const r = (try parseArgs(a, "", &defs)).ok;
        try testing.expectEqual(0, r.object.count());
    }
    // Quoted `--key=val` and mid-token `--key=val` stay positional
    {
        const defs = [_]Arg{ .{ .name = "name", .required = true }, .{ .name = "greeting", .required = false } };
        const r = (try parseArgs(a, "\"say --greeting=hi\"", &defs)).ok;
        try testing.expectEqualStrings("say --greeting=hi", json.str(r, "name"));
        try testing.expect(json.get(r, "greeting") == null);
        const r2 = (try parseArgs(a, "foo--greeting=hi", &defs)).ok;
        try testing.expectEqualStrings("foo--greeting=hi", json.str(r2, "name"));
        try testing.expect(json.get(r2, "greeting") == null);
    }
}

test "mcp prompts: convertResult" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Multi-message with text and resource
    {
        const v = json.parseOrNull(a,
            \\{"messages":[
            \\  {"role":"user","content":{"type":"text","text":"First"}},
            \\  {"role":"assistant","content":{"type":"text","text":"Ack"}},
            \\  {"role":"user","content":{"type":"resource","resource":{"uri":"file:///a.txt","text":"hello"}}}
            \\]}
        ).?;
        const msgs = (try convertResult(a, "t", v)).ok;
        try testing.expectEqual(3, msgs.len);
        try testing.expectEqual(.user, msgs[0].role);
        try testing.expectEqualStrings("First", msgs[0].blocks[0].text.text);
        try testing.expectEqual(.assistant, msgs[1].role);
        try testing.expectEqualStrings("Ack", msgs[1].blocks[0].text.text);
        try testing.expectEqual(.user, msgs[2].role);
        try testing.expectEqualStrings("[Resource from t at file:///a.txt] hello", msgs[2].blocks[0].text.text);
    }
    // Text resource blob (base64 "hi")
    {
        const v = json.parseOrNull(a,
            \\{"messages":[{"role":"user","content":{"type":"resource","resource":{"uri":"file:///b.txt","mimeType":"text/plain","blob":"aGk="}}}]}
        ).?;
        const msgs = (try convertResult(a, "t", v)).ok;
        try testing.expectEqualStrings("[Resource from t at file:///b.txt] hi", msgs[0].blocks[0].text.text);
    }
    // Image content rejected
    {
        const v = json.parseOrNull(a,
            \\{"messages":[{"role":"user","content":{"type":"image","data":"AA==","mimeType":"image/png"}}]}
        ).?;
        try testing.expect(std.mem.find(u8, (try convertResult(a, "t", v)).err, "image") != null);
    }
    // Image resource blob rejected
    {
        const v = json.parseOrNull(a,
            \\{"messages":[{"role":"user","content":{"type":"resource","resource":{"uri":"file:///x.png","mimeType":"image/png","blob":"AA=="}}}]}
        ).?;
        try testing.expect(std.mem.find(u8, (try convertResult(a, "t", v)).err, "image") != null);
    }
    // Trailing assistant message rejected
    {
        const v = json.parseOrNull(a,
            \\{"messages":[{"role":"assistant","content":{"type":"text","text":"nope"}}]}
        ).?;
        try testing.expect(std.mem.find(u8, (try convertResult(a, "t", v)).err, "assistant") != null);
    }
    // Empty messages and error field
    try testing.expect((try convertResult(a, "t", json.parseOrNull(a, "{\"messages\":[]}").?)) == .err);
    try testing.expectEqualStrings("Error invoking prompt: boom", (try convertResult(a, "t", json.parseOrNull(a, "{\"error\":\"boom\"}").?)).err);
    // Consecutive assistant messages merge; trailing empty user after assistant is rejected
    {
        const v = json.parseOrNull(a,
            \\{"messages":[
            \\  {"role":"assistant","content":{"type":"text","text":"A"}},
            \\  {"role":"assistant","content":{"type":"text","text":"B"}},
            \\  {"role":"user","content":{"type":"text","text":"C"}}
            \\]}
        ).?;
        const msgs = (try convertResult(a, "t", v)).ok;
        try testing.expectEqual(2, msgs.len);
        try testing.expectEqual(.assistant, msgs[0].role);
        try testing.expectEqual(2, msgs[0].blocks.len);
        try testing.expectEqual(.user, msgs[1].role);
    }
    {
        const v = json.parseOrNull(a,
            \\{"messages":[
            \\  {"role":"assistant","content":{"type":"text","text":"A"}},
            \\  {"role":"user","content":{"type":"text","text":""}}
            \\]}
        ).?;
        try testing.expect((try convertResult(a, "t", v)) == .err);
    }
    // Parameterized JSON MIME and uppercase IMAGE MIME
    {
        const v = json.parseOrNull(a,
            \\{"messages":[{"role":"user","content":{"type":"resource","resource":{"uri":"file:///a.json","mimeType":"application/json; charset=utf-8","blob":"e30="}}}]}
        ).?;
        const msgs = (try convertResult(a, "t", v)).ok;
        try testing.expectEqualStrings("[Resource from t at file:///a.json] {}", msgs[0].blocks[0].text.text);
    }
    {
        const v = json.parseOrNull(a,
            \\{"messages":[{"role":"user","content":{"type":"resource","resource":{"uri":"file:///x.png","mimeType":"IMAGE/PNG; foo=1","blob":"AA=="}}}]}
        ).?;
        try testing.expect(std.mem.find(u8, (try convertResult(a, "t", v)).err, "image") != null);
    }
}
