//! Turns what an MCP tool returned into what the model sees. Pictures and
//! other files are saved or passed on, and text that is too long goes to a
//! file. Follows QC `core/mcp/tools/mcp-tool.ts` and `mcpOutputValidation.ts`.
//! Blocking; run it in a job.

const std = @import("std");
const image_mod = @import("../base/image.zig");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const default_max_tokens = 25_000;
const chars_per_token = 3;
const preview_chars = 2000;
const reflow_max = 4 << 20;
const saved_mark = "[OUTPUT TRUNCATED - MCP tool";

pub const Options = struct {
    server: []const u8,
    /// The server's own name of the tool.
    tool: []const u8,
    /// Files get this path, a number and an ending; null: nothing can be saved.
    file: ?[]const u8,
    /// `MAX_MCP_OUTPUT_TOKENS`
    max_tokens: usize = default_max_tokens,
    /// Removed from everything the server says.
    secrets: []const []const u8 = &.{},
    /// Scratch allocator for PNG scaling without retaining decoded buffers in
    /// the tool-result arena.
    scratch: ?Allocator = null,
};

const Blocks = std.ArrayList(json.Value);

pub fn convert(a: Allocator, io: Io, o: Options, v: json.Value) Allocator.Error!c.ToolResult {
    const failed = isError(v);
    const content = json.get(v, "content") orelse .null;
    var blocks: Blocks = .empty;
    if (content != .array and content != .null) {
        const text = if (errorMessage(v)) |m| try clean(a, m) else "[Error: Could not parse tool response]";
        return finish(a, io, o, &.{try textBlock(a, text)}, failed);
    }
    const structured = json.get(v, "structuredContent") orelse .null;
    const list = json.items(content);
    const with_structure = structured != .null and !failed;
    if (failed and list.len == 0) {
        if (errorMessage(v)) |m| try blocks.append(a, try textBlock(a, try clean(a, m)));
    }
    for (list, 0..) |b, i| {
        if (with_structure and std.mem.eql(u8, json.str(b, "type"), "text")) continue;
        try addBlock(a, io, o, &blocks, b, i);
    }
    if (with_structure) try blocks.append(a, try textBlock(a, try json.stringifyOpts(a, structured, .{ .sort_keys = false })));
    var r = try finish(a, io, o, blocks.items, failed);
    // The structure itself can be long or hold a token.
    if (with_structure and !r.is_error) {
        const text = json.stringify(a, r.structured.?) catch return error.OutOfMemory;
        const whole = std.mem.find(u8, text, "[REDACTED]") == null and std.mem.find(u8, text, saved_mark) == null;
        r.structured = try json.object(a, .{ .content = r.structured.?, .structuredContent = @as(?json.Value, if (whole) structured else null) });
    }
    return r;
}

fn isError(v: json.Value) bool {
    const own = json.get(v, "isError") orelse json.get(json.get(v, "error") orelse .null, "isError") orelse return false;
    return own == .bool and own.bool or own == .string and std.mem.eql(u8, own.string, "true");
}

fn errorMessage(v: json.Value) ?[]const u8 {
    const e = json.get(v, "error") orelse return null;
    if (e == .string) return e.string;
    const m = json.str(e, "message");
    return if (m.len > 0) m else null;
}

fn textBlock(a: Allocator, text: []const u8) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "text", .text = text });
}

fn addBlock(a: Allocator, io: Io, o: Options, out: *Blocks, b: json.Value, index: usize) Allocator.Error!void {
    const Kind = enum { text, image, audio, resource, resource_link };
    switch (std.meta.stringToEnum(Kind, json.str(b, "type")) orelse return) {
        .text => try out.append(a, try textBlock(a, try clean(a, json.str(b, "text")))),
        .image => try out.append(a, try image(a, o, json.str(b, "data"), json.str(b, "mimeType"), "image")),
        .audio => {
            const mime = json.str(b, "mimeType");
            const where = try save(a, io, o, json.str(b, "data"), mime, index);
            try out.append(a, try textBlock(a, switch (where) {
                .path => |p| try std.fmt.allocPrint(a, "[Audio from {s}] Binary content ({s}, {d} bytes) saved to {s}", .{ o.server, mime, p.size, p.path }),
                .problem => |why| try std.fmt.allocPrint(a, "[Audio from {s}] Binary content ({s}) could not be saved: {s}", .{ o.server, mime, why }),
            }));
        },
        .resource => {
            const r = json.get(b, "resource") orelse .null;
            const uri = json.strOr(r, "uri", "unknown URI");
            const text = json.str(r, "text");
            const blob = json.str(r, "blob");
            if (text.len > 0) return out.append(a, try textBlock(a, try std.fmt.allocPrint(a, "[Resource from {s} at {s}] {s}", .{ o.server, uri, try clean(a, text) })));
            if (blob.len == 0) return;
            const mime = json.strOr(r, "mimeType", "application/octet-stream");
            if (std.mem.startsWith(u8, mime, "image/")) {
                try out.append(a, try textBlock(a, try std.fmt.allocPrint(a, "[Resource from {s} at {s}]", .{ o.server, uri })));
                return out.append(a, try image(a, o, blob, mime, "resource image"));
            }
            try out.append(a, try textBlock(a, switch (try save(a, io, o, blob, mime, index)) {
                .path => |p| try std.fmt.allocPrint(a, "[Resource from {s} at {s}] Binary content ({s}, {d} bytes) saved to {s}", .{ o.server, uri, mime, p.size, p.path }),
                .problem => |why| try std.fmt.allocPrint(a, "[Resource from {s} at {s}] Binary content ({s}) could not be saved: {s}", .{ o.server, uri, mime, why }),
            }));
        },
        .resource_link => {
            const title = json.str(b, "title");
            const name = if (title.len > 0) title else json.strOr(b, "name", "resource");
            const about = json.str(b, "description");
            try out.append(a, try textBlock(a, try std.fmt.allocPrint(a, "[Resource link: {s}] {s}{s}{s}{s}", .{ name, json.str(b, "uri"), if (about.len > 0) " (" else "", about, if (about.len > 0) ")" else "" })));
        },
    }
}

/// Validates and (for PNGs) shrinks images to fit both the 2000px side limit
/// and QC's 25,000-token (~150,000 raw bytes) MCP image budget.
fn image(a: Allocator, o: Options, data: []const u8, mime: []const u8, label: []const u8) Allocator.Error!json.Value {
    const known = image_mod.isKnownMediaType(mime);
    // QC `processImageBufferWithTokenBudget`: `Math.ceil(len / 6) <= maxTokens`
    // (150,000 raw bytes for the default 25,000-token MCP budget).
    const effective_tokens = if (o.max_tokens == 0) default_max_tokens else o.max_tokens;
    const mcp_max_bytes: usize = @min(image_mod.max_raw_bytes, std.math.mul(usize, effective_tokens, 6) catch image_mod.max_raw_bytes);
    const img = switch (try image_mod.fromBase64WithOptions(a, data, .{ .max_bytes = mcp_max_bytes, .scratch = o.scratch })) {
        .ok => |v| v,
        .invalid_base64 => return textBlock(a, try std.fmt.allocPrint(a, "[{s} from tool '{s}' (mime-type: {s}) could not be processed: {s}]", .{ label, o.tool, mime, if (known) "invalid base64 data" else "unsupported image type" })),
        .not_an_image => return textBlock(a, try std.fmt.allocPrint(a, "[{s} from tool '{s}' (mime-type: {s}) could not be processed: {s}]", .{ label, o.tool, mime, if (known) "the data is not an image" else "unsupported image type" })),
        .corrupt => |why| return textBlock(a, try std.fmt.allocPrint(a, "[{s} from tool '{s}' (mime-type: {s}) could not be processed: {s}]", .{ label, o.tool, mime, if (known) why else "unsupported image type" })),
        .too_large => |info| return textBlock(a, try std.fmt.allocPrint(a, "[{s} from tool '{s}' (mime-type: {s}) could not be processed: {s}]", .{ label, o.tool, mime, try image_mod.tooLargeDetail(a, info) })),
    };
    return image_mod.toJsonBlock(a, img);
}

const Saved = union(enum) { path: struct { path: []const u8, size: usize }, problem: []const u8 };

fn save(a: Allocator, io: Io, o: Options, data: []const u8, mime: []const u8, index: usize) Allocator.Error!Saved {
    const file = o.file orelse return .{ .problem = "there is no place for files" };
    const bytes = try image_mod.decodeBase64(a, data) orelse return .{ .problem = "invalid base64 data" };
    const path = try std.fmt.allocPrint(a, "{s}-{d}{s}", .{ file, index, ending(mime) });
    write(io, path, bytes) catch |e| return .{ .problem = @errorName(e) };
    return .{ .path = .{ .path = path, .size = bytes.len } };
}

fn write(io: Io, path: []const u8, bytes: []const u8) !void {
    Io.Dir.cwd().createDirPath(io, util.dirname(path)) catch {};
    const f = try Io.Dir.cwd().createFile(io, path, .{ .permissions = .fromMode(0o600) });
    defer f.close(io);
    try f.writeStreamingAll(io, bytes);
}

fn ending(mime: []const u8) []const u8 {
    const table = [_][2][]const u8{
        .{ "image/png", ".png" }, .{ "image/jpeg", ".jpg" }, .{ "image/gif", ".gif" }, .{ "image/webp", ".webp" }, .{ "image/svg+xml", ".svg" },
        .{ "image/bmp", ".bmp" }, .{ "audio/mpeg", ".mp3" }, .{ "audio/wav", ".wav" }, .{ "audio/ogg", ".ogg" },   .{ "application/pdf", ".pdf" },
    };
    for (table) |row| if (std.mem.eql(u8, row[0], mime)) return row[1];
    return ".bin";
}

/// Without characters that nobody sees, which could hide something.
pub fn clean(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var kept: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + n, text.len);
        const cp: u21 = if (n == 1) text[i] else std.unicode.utf8Decode(text[i..end]) catch 0xfffd;
        const bad = switch (cp) {
            0...8, 0x0b, 0x0c, 0x0e...0x1f, 0x7f, 0x200b...0x200f, 0xfeff, 0x2060, 0x2063 => true,
            else => false,
        };
        if (bad) {
            try out.appendSlice(a, text[kept..i]);
            kept = end;
        }
        i = end;
    }
    if (kept == 0) return text;
    try out.appendSlice(a, text[kept..]);
    return out.items;
}

fn isText(b: json.Value) bool {
    return std.mem.eql(u8, json.str(b, "type"), "text");
}

fn finish(a: Allocator, io: Io, o: Options, all: []const json.Value, failed: bool) Allocator.Error!c.ToolResult {
    const blocks = try limit(a, io, o, try redact(a, all, o.secrets));
    if (failed) {
        var out: std.ArrayList(u8) = .empty;
        for (blocks, 0..) |b, i| {
            if (i > 0) try out.append(a, '\n');
            if (isText(b)) try out.appendSlice(a, json.str(b, "text")) else try out.print(a, "[Image: {s}]", .{json.str(json.get(b, "source") orelse .null, "media_type")});
        }
        const text = if (out.items.len > 0) out.items else "(no content)";
        return .{ .content = .{ .string = text }, .is_error = true, .structured = .{ .string = try std.fmt.allocPrint(a, "Error: {s}", .{text}) } };
    }
    var list = json.emptyArray(a);
    for (blocks) |b| try json.push(&list, b);
    // The frame keeps the blocks; for the model text is joined and comes first.
    var text: std.ArrayList(u8) = .empty;
    var pictures = json.emptyArray(a);
    var texts: usize = 0;
    for (blocks) |b| if (isText(b)) {
        if (texts > 0) try text.append(a, '\n');
        texts += 1;
        try text.appendSlice(a, json.str(b, "text"));
    } else try json.push(&pictures, b);
    if (pictures.array.items.len == 0) return .{ .content = .{ .string = text.items }, .structured = if (std.mem.startsWith(u8, text.items, saved_mark)) .{ .string = text.items } else list };
    if (text.items.len == 0) return .{ .content = pictures, .structured = list };
    var content = json.emptyArray(a);
    try json.push(&content, try textBlock(a, text.items));
    for (pictures.array.items) |b| try json.push(&content, b);
    return .{ .content = content, .structured = list };
}

fn redact(a: Allocator, blocks: []const json.Value, secrets: []const []const u8) Allocator.Error![]const json.Value {
    const out = try a.dupe(json.Value, blocks);
    for (out) |*b| if (isText(b.*)) for (secrets) |s| {
        const text = json.str(b.*, "text");
        if (s.len >= 8 and std.mem.find(u8, text, s) != null) b.* = try textBlock(a, try util.replaceAll(a, text, s, "[REDACTED]"));
    };
    return out;
}

/// Saves text that is too long and leaves its start.
fn limit(a: Allocator, io: Io, o: Options, blocks: []const json.Value) Allocator.Error![]const json.Value {
    var tokens: usize = 0;
    var pictures = false;
    for (blocks) |b| if (isText(b)) {
        tokens += (util.utf16Len(json.str(b, "text")) + chars_per_token - 1) / chars_per_token;
    } else {
        pictures = true;
    };
    if (tokens <= o.max_tokens) return blocks;
    var full: std.ArrayList(u8) = .empty;
    var some = false;
    for (blocks) |b| if (isText(b)) {
        if (some) try full.append(a, '\n');
        some = true;
        try full.appendSlice(a, try reflow(a, json.str(b, "text")));
    };
    const chars = util.utf16Len(full.items);
    const path = try std.fmt.allocPrint(a, "{s}.txt", .{o.file orelse "/dev/null"});
    const saved = o.file != null and if (write(io, path, full.items)) |_| true else |_| false;
    const notice = try std.fmt.allocPrint(a, saved_mark ++
        \\ '{s}' from server '{s}' produced ~{d} tokens ({s} characters), exceeding the {d} token limit]
        \\
        \\Full output {s}{s}
        \\
        \\Use the Read tool with offset and limit parameters to read specific portions of the file. If the MCP server provides pagination or filtering tools, prefer using those to retrieve targeted data.
        \\
        \\
    , .{ o.tool, o.server, (chars + chars_per_token - 1) / chars_per_token, try grouped(a, chars), o.max_tokens, if (saved) "has been saved to: " else "could not be saved", if (saved) path else "" });
    if (!pictures) {
        const start = util.truncateUtf16(full.items, preview_chars);
        const text = try std.fmt.allocPrint(a, "{s}Preview (first 2,000 bytes):\n{s}{s}", .{ notice, start, if (start.len < full.items.len) "\n..." else "" });
        return a.dupe(json.Value, &.{try textBlock(a, text)});
    }
    var out: Blocks = .empty;
    var left: usize = preview_chars;
    for (blocks) |b| {
        if (!isText(b)) {
            try out.append(a, b);
            continue;
        }
        const text = util.truncateUtf16(json.str(b, "text"), left);
        if (text.len == 0) continue;
        left -|= util.utf16Len(text);
        try out.append(a, try textBlock(a, text));
    }
    try out.append(a, try textBlock(a, try std.fmt.allocPrint(a, "{s}The text blocks above contain the first 2,000 characters in their original positions; image positions are preserved.", .{notice})));
    return out.items;
}

/// JSON on one long line cannot be read in parts.
fn reflow(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const t = util.trimSpace(text);
    if (t.len == 0 or t.len > reflow_max or (t[0] != '{' and t[0] != '[') or std.mem.findScalar(u8, t, '\n') != null) return text;
    const v = json.parse(a, t) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else text;
    return json.stringifyOpts(a, v, .{ .sort_keys = false, .pretty = true });
}

fn grouped(a: Allocator, n: usize) Allocator.Error![]const u8 {
    const digits = try std.fmt.allocPrint(a, "{d}", .{n});
    var out: std.ArrayList(u8) = .empty;
    for (digits, 0..) |ch, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try out.append(a, ',');
        try out.append(a, ch);
    }
    return out.items;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "mcp result: blocks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(a, "{s}/r/x", .{try tmp.dir.realPathFileAlloc(io, ".", a)});
    const o: Options = .{ .server = "s", .tool = "t", .file = file, .secrets = &.{"tok-12345678"} };
    const of = struct {
        fn of(al: Allocator, opts: Options, text: []const u8) !c.ToolResult {
            return convert(al, testing.io, opts, json.parseOrNull(al, text).?);
        }
    }.of;
    try testing.expectEqualStrings("a [REDACTED] b", (try of(a, o, "{\"content\":[{\"type\":\"text\",\"text\":\"a tok-12345678\\u200b b\"}]}")).content.string);
    const e = try of(a, o, "{\"isError\":\"true\",\"content\":[{\"type\":\"text\",\"text\":\"bad\"}]}");
    try testing.expect(e.is_error);
    try testing.expectEqualStrings("bad", e.content.string);
    try testing.expectEqualStrings("Error: bad", e.structured.?.string);
    try testing.expectEqualStrings("old", (try of(a, o, "{\"content\":[],\"error\":{\"isError\":true,\"message\":\"old\"}}")).content.string);
    try testing.expectEqualStrings("{\"z\":1,\"a\":2}", (try of(a, o, "{\"structuredContent\":{\"z\":1,\"a\":2},\"content\":[{\"type\":\"text\",\"text\":\"x\"}]}")).content.string);
    const audio = (try of(a, o, "{\"content\":[{\"type\":\"audio\",\"mimeType\":\"audio/wav\",\"data\":\"aGVsbG8=\"}]}")).content.string;
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "[Audio from s] Binary content (audio/wav, 5 bytes) saved to {s}-0.wav", .{file}), audio);
    try testing.expectEqualStrings("hello", util.readFile(a, io, try std.fmt.allocPrint(a, "{s}-0.wav", .{file}), 100).?);
    const mixed = try of(a, o, "{\"content\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"" ++ image_mod.test_png_b64 ++ "\"},{\"type\":\"resource_link\",\"name\":\"n\",\"uri\":\"u\"},{\"type\":\"image\",\"mimeType\":\"image/tiff\",\"data\":\"\"},{\"type\":\"nope\"}]}");
    try testing.expectEqual(2, mixed.content.array.items.len);
    try testing.expectEqual(3, mixed.structured.?.array.items.len);
    try testing.expectEqualStrings("[Resource link: n] u\n[image from tool 't' (mime-type: image/tiff) could not be processed: unsupported image type]", json.str(mixed.content.array.items[0], "text"));
    try testing.expectEqualStrings("[Resource from s at u] hi", (try of(a, o, "{\"content\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"u\",\"text\":\"hi\"}}]}")).content.string);
}

test "mcp result: pictures that a model would refuse" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o: Options = .{ .server = "s", .tool = "t", .file = null };
    const url_jpeg = try a.dupe(u8, image_mod.test_jpeg_b64);
    for (url_jpeg) |*ch| switch (ch.*) {
        '+' => ch.* = '-',
        '/' => ch.* = '_',
        else => {},
    };
    const split_png = try std.fmt.allocPrint(a, "{s}\\r\\n{s}", .{ image_mod.test_png_b64[0..12], std.mem.trimEnd(u8, image_mod.test_png_b64[12..], "=") });
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ image_mod.test_png_b64, "image/png", "image/png " ++ image_mod.test_png_b64 },
        // Line breaks, no padding, the wrong type.
        .{ split_png, "image/png", "image/png " ++ image_mod.test_png_b64 },
        .{ std.mem.trimEnd(u8, url_jpeg, "="), "image/png", "image/jpeg " ++ image_mod.test_jpeg_b64 },
        .{ std.mem.trimEnd(u8, url_jpeg, "="), "image/jpg", "image/jpeg " ++ image_mod.test_jpeg_b64 },
        .{ "iVBORw0KGgo=", "image/png", "[image from tool 't' (mime-type: image/png) could not be processed: invalid PNG structure (missing initial IHDR chunk)]" },
        .{ "_9j_4A", "image/jpeg", "[image from tool 't' (mime-type: image/jpeg) could not be processed: incomplete JPEG image (truncated segment length)]" },
        .{ "data:image/png;base64,iVBORw0KGgo=", "image/png", "[image from tool 't' (mime-type: image/png) could not be processed: invalid base64 data]" },
        .{ "aGVsbG8=", "image/png", "[image from tool 't' (mime-type: image/png) could not be processed: the data is not an image]" },
        .{ "", "image/png", "[image from tool 't' (mime-type: image/png) could not be processed: invalid base64 data]" },
    }) |x| {
        const text = try std.fmt.allocPrint(a, "{{\"content\":[{{\"type\":\"image\",\"data\":\"{s}\",\"mimeType\":\"{s}\"}}]}}", .{ x[0], x[1] });
        const r = try convert(a, testing.io, o, json.parseOrNull(a, text).?);
        const got = if (r.content == .string) r.content.string else blk: {
            const source = json.get(r.content.array.items[0], "source").?;
            break :blk try std.fmt.allocPrint(a, "{s} {s}", .{ json.str(source, "media_type"), json.str(source, "data") });
        };
        try testing.expectEqualStrings(x[2], got);
    }
}

test "mcp result: PNG budget shrinking and JPEG size limit for image and resource blocks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o: Options = .{ .server = "s", .tool = "shot", .file = null, .scratch = testing.allocator };

    // PNG within 150 KB MCP budget passes unchanged; PNG over 150 KB or over 2000px shrinks to JPEG <= 150 KB.
    const small_png_b64 = try image_mod.encodeBase64(a, try image_mod.makeSizedTestPng(a, 150_000));
    const over_budget_png_b64 = try image_mod.encodeBase64(a, try image_mod.makeSizedTestPng(a, 250_000));
    const over_raw_png_b64 = try image_mod.encodeBase64(a, try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes + 1));

    const small_v = try json.object(a, .{ .content = .{.{ .type = "image", .data = small_png_b64, .mimeType = "image/png" }} });
    const r_small = try convert(a, testing.io, o, small_v);
    try testing.expect(!r_small.is_error and r_small.content == .array);
    try testing.expectEqualStrings("image/png", json.str(json.get(r_small.content.array.items[0], "source").?, "media_type"));
    try testing.expectEqualStrings(small_png_b64, json.str(json.get(r_small.content.array.items[0], "source").?, "data"));

    for ([_][]const u8{ over_budget_png_b64, over_raw_png_b64 }) |d| {
        const v = try json.object(a, .{ .content = .{.{ .type = "image", .data = d, .mimeType = "image/png" }} });
        const r = try convert(a, testing.io, o, v);
        try testing.expect(!r.is_error and r.content == .array);
        const src = json.get(r.content.array.items[0], "source").?;
        try testing.expectEqualStrings("image/jpeg", json.str(src, "media_type"));
        try testing.expect(json.str(src, "data").len <= 200_000);
    }

    // JPEG boundary: exact max_raw_bytes passes; max_raw_bytes + 1 becomes a text note.
    const b64_exact_jpg = try image_mod.encodeBase64(a, try image_mod.makeSizedTestJpeg(a, image_mod.max_raw_bytes));
    const b64_over_jpg = try image_mod.encodeBase64(a, try image_mod.makeSizedTestJpeg(a, image_mod.max_raw_bytes + 1));

    const exact_jpg_v = try json.object(a, .{ .content = .{.{ .type = "image", .data = b64_exact_jpg, .mimeType = "image/jpeg" }} });
    const r_exact = try convert(a, testing.io, o, exact_jpg_v);
    try testing.expect(!r_exact.is_error and r_exact.content == .array);
    try testing.expectEqual(@as(usize, 5 << 20), json.str(json.get(r_exact.content.array.items[0], "source").?, "data").len);

    const over_img = try json.object(a, .{ .content = .{.{ .type = "image", .data = b64_over_jpg, .mimeType = "image/jpeg" }} });
    const r_over = try convert(a, testing.io, o, over_img);
    try testing.expect(!r_over.is_error);
    try testing.expect(r_over.content == .string);
    try testing.expect(std.mem.find(u8, r_over.content.string, "3,932,161 bytes") != null);
    try testing.expect(std.mem.find(u8, r_over.content.string, "3,932,160 raw bytes") != null);
    try testing.expect(std.mem.find(u8, r_over.content.string, "sips -Z 2000") != null);
    try testing.expect(std.mem.find(u8, r_over.content.string, "ImageMagick") != null);

    // Embedded image resource respects the same shrinking and refusal boundaries.
    const over_png_res = try json.object(a, .{ .content = .{.{ .type = "resource", .resource = .{ .uri = "file:///a.png", .mimeType = "image/png", .blob = over_raw_png_b64 } }} });
    const r_png_res = try convert(a, testing.io, o, over_png_res);
    try testing.expect(r_png_res.content == .array);
    try testing.expectEqual(@as(usize, 2), r_png_res.content.array.items.len);
    try testing.expectEqualStrings("image/jpeg", json.str(json.get(r_png_res.content.array.items[1], "source").?, "media_type"));

    const over_res = try json.object(a, .{ .content = .{.{ .type = "resource", .resource = .{ .uri = "file:///b.jpg", .mimeType = "image/jpeg", .blob = b64_over_jpg } }} });
    const r_over_res = try convert(a, testing.io, o, over_res);
    try testing.expect(r_over_res.content == .string);
    try testing.expect(std.mem.find(u8, r_over_res.content.string, "resource image from tool 'shot'") != null);
    try testing.expect(std.mem.find(u8, r_over_res.content.string, "3,932,161 bytes") != null);
}

test "mcp result: long text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(a, "{s}/x", .{try tmp.dir.realPathFileAlloc(testing.io, ".", a)});
    const v = try json.object(a, .{ .content = .{.{ .type = "text", .text = "[" ++ &@as([9000]u8, @splat('1')) ++ "]" }} });
    const text = (try convert(a, testing.io, .{ .server = "s", .tool = "t", .file = file, .max_tokens = 1000 }, v)).content.string;
    try testing.expect(std.mem.startsWith(u8, text, "[OUTPUT TRUNCATED - MCP tool 't' from server 's' produced ~3002 tokens (9,006 characters), exceeding the 1000 token limit]\n\nFull output has been saved to: "));
    try testing.expect(std.mem.endsWith(u8, text, "\n..."));
    try testing.expectEqual(9006, util.readFile(a, testing.io, try std.fmt.allocPrint(a, "{s}.txt", .{file}), 1 << 20).?.len);
}
