//! Jupyter notebook (.ipynb) parsing, formatting, and editing helpers.
//! Follows QC `utils/notebook.ts` and `tools/notebook-edit.ts`.

const std = @import("std");
const diff = @import("../base/diff.zig");
const image_mod = @import("../base/image.zig");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

/// Per-cell combined output size limit before replacing with a jq hint (UTF-16 code units).
pub const large_output_threshold: usize = 10_000;
/// Single output text truncation limit (UTF-16 code units), matching QC `MAX_OUTPUT_TEXT_LENGTH`.
pub const max_output_text_chars: usize = 160 * 1024;
const truncated_suffix = "...[TRUNCATED]";

pub const OutputImage = struct {
    image_data: []const u8,
    media_type: []const u8,
};

pub const CellOutput = struct {
    output_type: []const u8,
    text: []const u8 = "",
    image: ?OutputImage = null,
};

pub const Cell = struct {
    cell_type: []const u8,
    source: []const u8,
    execution_count: ?i64 = null,
    cell_id: []const u8,
    language: ?[]const u8 = null,
    outputs: ?[]const CellOutput = null,
};

pub const Format = struct {
    indent: []const u8 = " ",
    trailing_newline: bool = false,
};

pub const ParseError = error{ OutOfMemory, InvalidJson };

/// Case-insensitive `.ipynb` extension check (used by Read, Write, compact).
pub fn isExtension(ext: []const u8) bool {
    return std.ascii.eqlIgnoreCase(ext, ".ipynb");
}

/// Parses a `cell-N` synthetic cell id into its 0-based index, or null.
pub fn parseCellId(cell_id: []const u8) ?usize {
    if (!std.mem.startsWith(u8, cell_id, "cell-")) return null;
    const digits = cell_id["cell-".len..];
    if (digits.len == 0) return null;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(usize, digits, 10) catch null;
}

/// Joins a cell's `source` (string or array of strings) into one string.
pub fn cellSourceText(a: Allocator, cell: json.Value) Allocator.Error![]const u8 {
    const src = json.get(cell, "source") orelse return "";
    return stringOrJoin(a, src);
}

fn stringOrJoin(a: Allocator, v: json.Value) Allocator.Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        .array => |arr| blk: {
            var out: std.ArrayList(u8) = .empty;
            for (arr.items) |item| {
                if (item == .string) try out.appendSlice(a, item.string);
            }
            break :blk out.items;
        },
        else => "",
    };
}

fn isStringOrStringArray(v: json.Value) bool {
    return switch (v) {
        .string => true,
        .array => |arr| blk: {
            for (arr.items) |item| if (item != .string) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

/// Parses decoded notebook JSON into processed cells matching QC `readNotebook`.
pub fn parseForRead(a: Allocator, content: []const u8) ParseError![]const Cell {
    const root = json.parse(a, content) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
    if (root != .object) return error.InvalidJson;

    const language = blk: {
        const meta = json.get(root, "metadata") orelse break :blk "python";
        const info = json.get(meta, "language_info") orelse break :blk "python";
        const name = json.get(info, "name") orelse break :blk "python";
        break :blk if (name == .string) name.string else "python";
    };

    const raw_cells = json.arr(root, "cells");
    var cells: std.ArrayList(Cell) = try .initCapacity(a, raw_cells.len);
    for (raw_cells, 0..) |raw_cell, idx| {
        if (raw_cell != .object) continue;
        try cells.append(a, try processCell(a, raw_cell, idx, language));
    }
    return cells.items;
}

fn processCell(a: Allocator, raw: json.Value, index: usize, code_language: []const u8) Allocator.Error!Cell {
    const cell_type = json.str(raw, "cell_type");
    const is_code = std.mem.eql(u8, cell_type, "code");
    const cell_id = blk: {
        if (json.get(raw, "id")) |id_val| {
            if (id_val == .string) break :blk id_val.string;
        }
        break :blk try std.fmt.allocPrint(a, "cell-{d}", .{index});
    };
    const execution_count: ?i64 = if (is_code) blk: {
        const n = json.intOr(raw, "execution_count", 0);
        break :blk if (n != 0) n else null;
    } else null;

    var cell: Cell = .{
        .cell_type = cell_type,
        .source = try cellSourceText(a, raw),
        .execution_count = execution_count,
        .cell_id = cell_id,
        .language = if (is_code) code_language else null,
    };

    if (is_code) {
        const raw_outputs = json.arr(raw, "outputs");
        if (raw_outputs.len > 0) {
            var outputs: std.ArrayList(CellOutput) = .empty;
            for (raw_outputs) |raw_out| {
                if (raw_out != .object) continue;
                if (try processOutput(a, raw_out)) |o| try outputs.append(a, o);
            }
            if (isLargeOutputs(outputs.items)) {
                const hint = try std.fmt.allocPrint(
                    a,
                    "Outputs are too large to include. Use the available shell tool with: cat <notebook_path> | jq '.cells[{d}].outputs'",
                    .{index},
                );
                const one = try a.alloc(CellOutput, 1);
                one[0] = .{ .output_type = "stream", .text = hint };
                cell.outputs = one;
            } else {
                cell.outputs = outputs.items;
            }
        }
    }
    return cell;
}

fn processOutput(a: Allocator, raw: json.Value) Allocator.Error!?CellOutput {
    const output_type = json.str(raw, "output_type");
    if (std.mem.eql(u8, output_type, "stream")) {
        const text = if (json.get(raw, "text")) |t| try processOutputText(a, try stringOrJoin(a, t)) else "";
        return .{ .output_type = output_type, .text = text };
    }
    if (std.mem.eql(u8, output_type, "execute_result") or std.mem.eql(u8, output_type, "display_data")) {
        const data = json.get(raw, "data");
        const raw_plain = if (data) |d| json.get(d, "text/plain") else null;
        const text = if (raw_plain) |p|
            if (isStringOrStringArray(p)) try processOutputText(a, try stringOrJoin(a, p)) else ""
        else
            "";
        const img = if (data) |d| try extractImage(a, d) else null;
        return .{ .output_type = output_type, .text = text, .image = img };
    }
    if (std.mem.eql(u8, output_type, "error")) {
        const ename = blk: {
            const v = json.get(raw, "ename") orelse break :blk "Error";
            break :blk if (v == .string) v.string else "Error";
        };
        const evalue = json.str(raw, "evalue");
        var tb: std.ArrayList(u8) = .empty;
        for (json.arr(raw, "traceback"), 0..) |line, i| {
            if (i > 0) try tb.append(a, '\n');
            if (line == .string) try tb.appendSlice(a, line.string);
        }
        const combined = try std.fmt.allocPrint(a, "{s}: {s}\n{s}", .{ ename, evalue, tb.items });
        return .{ .output_type = output_type, .text = try processOutputText(a, combined) };
    }
    return null;
}

fn extractImage(a: Allocator, data: json.Value) Allocator.Error!?OutputImage {
    if (json.get(data, "image/png")) |v| if (v == .string) {
        return .{ .image_data = try stripWhitespace(a, v.string), .media_type = "image/png" };
    };
    if (json.get(data, "image/jpeg")) |v| if (v == .string) {
        return .{ .image_data = try stripWhitespace(a, v.string), .media_type = "image/jpeg" };
    };
    return null;
}

fn stripWhitespace(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(a, s.len);
    for (s) |ch| switch (ch) {
        ' ', '\t', '\r', '\n', 0x0b, 0x0c => {},
        else => out.appendAssumeCapacity(ch),
    };
    return out.items;
}

fn utf16Len(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            n += 1;
            i += 1;
            continue;
        };
        if (i + len > s.len) {
            n += 1;
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(s[i..][0..len]) catch {
            n += 1;
            i += 1;
            continue;
        };
        n += if (cp >= 0x10000) 2 else 1;
        i += len;
    }
    return n;
}

fn processOutputText(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (raw.len == 0) return "";
    if (raw.len <= max_output_text_chars) return raw;
    if (utf16Len(raw) <= max_output_text_chars) return raw;
    const cut = util.truncateUtf16(raw, max_output_text_chars);
    return std.mem.concat(a, u8, &.{ cut, truncated_suffix });
}

fn isLargeOutputs(outputs: []const CellOutput) bool {
    var size: usize = 0;
    for (outputs) |o| {
        size += utf16Len(o.text);
        if (o.image) |img| size += utf16Len(img.image_data);
        if (size > large_output_threshold) return true;
    }
    return false;
}

/// Serializes processed cells into QC's `NotebookCellSource[]` JSON shape
/// (used for byte/token limit checks and `tool_use_result.file.cells`).
pub fn cellsToJsonValue(a: Allocator, cells: []const Cell) Allocator.Error!json.Value {
    var out = json.emptyArray(a);
    for (cells) |cell| {
        var obj: json.ObjectMap = .empty;
        try obj.put(a, "cellType", .{ .string = cell.cell_type });
        try obj.put(a, "source", .{ .string = cell.source });
        if (cell.execution_count) |ec| try obj.put(a, "execution_count", .{ .integer = ec });
        try obj.put(a, "cell_id", .{ .string = cell.cell_id });
        if (cell.language) |lang| try obj.put(a, "language", .{ .string = lang });
        if (cell.outputs) |outputs| {
            var outs = json.emptyArray(a);
            for (outputs) |o| {
                var oobj: json.ObjectMap = .empty;
                try oobj.put(a, "output_type", .{ .string = o.output_type });
                try oobj.put(a, "text", .{ .string = o.text });
                if (o.image) |img| {
                    try oobj.put(a, "image", try json.object(a, .{
                        .image_data = img.image_data,
                        .media_type = img.media_type,
                    }));
                }
                try json.push(&outs, .{ .object = oobj });
            }
            try obj.put(a, "outputs", outs);
        }
        try json.push(&out, .{ .object = obj });
    }
    return out;
}

/// Formats one cell as `<cell id="...">...</cell id="...">`.
pub fn formatCellText(a: Allocator, cell: Cell) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "<cell id=\"{s}\">", .{cell.cell_id});
    if (!std.mem.eql(u8, cell.cell_type, "code")) {
        try out.print(a, "<cell_type>{s}</cell_type>", .{cell.cell_type});
    }
    if (std.mem.eql(u8, cell.cell_type, "code")) {
        if (cell.language) |lang| {
            if (!std.mem.eql(u8, lang, "python")) {
                try out.print(a, "<language>{s}</language>", .{lang});
            }
        }
    }
    try out.appendSlice(a, cell.source);
    try out.print(a, "</cell id=\"{s}\">", .{cell.cell_id});
    return out.items;
}

/// Renders processed cells and outputs into canonical ToolResult content:
/// a plain string when there are no image outputs, or `[text, ...images]`
/// when image outputs are present (matching QC's tool-result conversion, which
/// joins all text parts with `"\n"` and appends image parts after).
pub fn renderContent(a: Allocator, cells: []const Cell, offset_or_limit: bool) Allocator.Error!json.Value {
    return renderContentWithScratch(a, null, cells, offset_or_limit);
}

pub fn renderContentWithScratch(a: Allocator, scratch: ?Allocator, cells: []const Cell, offset_or_limit: bool) Allocator.Error!json.Value {
    var text_parts: std.ArrayList([]const u8) = .empty;
    var images: std.ArrayList(image_mod.Image) = .empty;

    if (offset_or_limit) {
        try text_parts.append(a, try std.fmt.allocPrint(
            a,
            "Note: offset and limit parameters are not supported for Jupyter notebooks. The entire notebook ({d} cells) has been returned. Use cell IDs shown in the output to reference specific cells.\n\n",
            .{cells.len},
        ));
    }

    var current: std.ArrayList(u8) = .empty;
    var has_current = false;

    for (cells) |cell| {
        const cell_text = try formatCellText(a, cell);
        if (has_current) {
            try current.append(a, '\n');
            try current.appendSlice(a, cell_text);
        } else {
            try current.appendSlice(a, cell_text);
            has_current = true;
        }

        if (cell.outputs) |outputs| {
            for (outputs) |o| {
                if (o.text.len > 0) {
                    try current.append(a, '\n');
                    try current.appendSlice(a, o.text);
                    has_current = true;
                }
            }
            for (outputs) |o| {
                const raw_img = o.image orelse continue;
                const validated = switch (try image_mod.fromBase64WithOptions(a, raw_img.image_data, .{ .scratch = scratch })) {
                    .ok => |v| v,
                    .too_large => |info| {
                        const note = try std.fmt.allocPrint(
                            a,
                            "\n[Image omitted: notebook image is too large: {s}]",
                            .{try image_mod.tooLargeDetail(a, info)},
                        );
                        try current.appendSlice(a, note);
                        has_current = true;
                        continue;
                    },
                    .invalid_base64, .not_an_image, .corrupt => continue,
                };
                if (has_current) {
                    try text_parts.append(a, try current.toOwnedSlice(a));
                    current = .empty;
                    has_current = false;
                }
                try images.append(a, validated);
            }
        }
    }
    if (has_current) {
        try text_parts.append(a, current.items);
    }

    const joined = try std.mem.join(a, "\n", text_parts.items);
    if (images.items.len == 0) return .{ .string = joined };

    var blocks = json.emptyArray(a);
    if (joined.len > 0) try json.push(&blocks, try json.object(a, .{ .type = "text", .text = joined }));
    for (images.items) |img| try json.push(&blocks, try image_mod.toJsonBlock(a, img));
    return blocks;
}

/// Renders text-only notebook summary (used by compaction restore).
pub fn renderPlainText(a: Allocator, cells: []const Cell) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cells, 0..) |cell, i| {
        if (i > 0) try out.append(a, '\n');
        try out.appendSlice(a, try formatCellText(a, cell));
        if (cell.outputs) |outputs| {
            for (outputs) |o| {
                if (o.text.len > 0) {
                    try out.append(a, '\n');
                    try out.appendSlice(a, o.text);
                }
            }
        }
    }
    return out.items;
}

// ---- notebook serialization and diffing -------------------------------------

/// Detects indentation and trailing newline from decoded LF notebook text.
/// Falls back to QC's 1-space indent without trailing newline for compact files.
pub fn detectFormat(content: []const u8) Format {
    const trailing_newline = content.len > 0 and content[content.len - 1] == '\n';
    var indent: []const u8 = " ";
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, content, i, '\n')) |nl| {
        const start = nl + 1;
        var end = start;
        while (end < content.len and (content[end] == ' ' or content[end] == '\t')) end += 1;
        if (end > start and end < content.len and content[end] != '\n' and content[end] != '}' and content[end] != ']') {
            const candidate = content[start..end];
            const first = candidate[0];
            const uniform = for (candidate) |ch| {
                if (ch != first) break false;
            } else true;
            if (uniform and candidate.len <= 8) {
                indent = candidate;
                break;
            }
        }
        i = start;
    }
    return .{ .indent = indent, .trailing_newline = trailing_newline };
}

/// Serializes a notebook JSON Value keeping key order, number formats,
/// indentation, and trailing newline.
pub fn stringifyNotebook(a: Allocator, root: json.Value, fmt: Format) Allocator.Error![]u8 {
    const body = try json.stringifyOpts(a, root, .{
        .sort_keys = false,
        .pretty = true,
        .indent = fmt.indent,
    });
    if (!fmt.trailing_newline) return body;
    return std.mem.concat(a, u8, &.{ body, "\n" });
}

/// Generates an 11-character lowercase base36 cell id (matching QC's
/// `Math.random().toString(36).substring(2, 15)`).
pub fn generateCellId(io: std.Io, buf: *[11]u8) []const u8 {
    const alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";
    var raw: [11]u8 = undefined;
    io.random(&raw);
    for (buf, raw) |*dst, b| dst.* = alphabet[b % alphabet.len];
    return buf;
}

pub const DiffStat = struct {
    model_added_lines: usize = 0,
    model_removed_lines: usize = 0,
    model_added_chars: usize = 0,
    model_removed_chars: usize = 0,
};

pub const PatchResult = struct {
    file_diff: []const u8,
    stat: DiffStat,
};

/// Produces `Diff.createPatch(fileName, old, new, "Current", "Proposed")` and
/// `getDiffStat(...)` matching QC's `notebook-edit.ts`.
pub fn createPatchAndStat(a: Allocator, file_name: []const u8, old_source: []const u8, new_source: []const u8) Allocator.Error!PatchResult {
    const u = diff.unified(a, old_source, new_source, .{ .max_lines = 0 }) catch return error.OutOfMemory;
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        a,
        "Index: {s}\n===================================================================\n--- {s}\tCurrent\n+++ {s}\tProposed\n",
        .{ file_name, file_name, file_name },
    );

    var stat: DiffStat = .{};
    if (u.text.len > 0) {
        var lines = std.mem.splitScalar(u8, u.text, '\n');
        while (lines.next()) |line| {
            if (lines.index == null and line.len == 0) break;
            if (std.mem.startsWith(u8, line, "@@ -")) {
                try writeExplicitHunkHeader(a, &out, line);
            } else {
                if (line.len > 0 and line[0] == '+') {
                    stat.model_added_lines += 1;
                    stat.model_added_chars += utf16Len(line[1..]);
                } else if (line.len > 0 and line[0] == '-') {
                    stat.model_removed_lines += 1;
                    stat.model_removed_chars += utf16Len(line[1..]);
                }
                try out.appendSlice(a, line);
            }
            try out.append(a, '\n');
        }
    }
    return .{ .file_diff = out.items, .stat = stat };
}

/// Expands `@@ -1 +1 @@` to `@@ -1,1 +1,1 @@` while keeping `0,0` untouched.
fn writeExplicitHunkHeader(a: Allocator, out: *std.ArrayList(u8), line: []const u8) Allocator.Error!void {
    var it = std.mem.tokenizeScalar(u8, line[3..], ' ');
    try out.appendSlice(a, "@@");
    for (0..2) |_| {
        const part = it.next() orelse break;
        const comma = std.mem.findScalar(u8, part, ',');
        const start = part[1 .. comma orelse part.len];
        const count = if (comma) |idx| part[idx + 1 ..] else "1";
        try out.print(a, " {c}{s},{s}", .{ part[0], start, count });
    }
    try out.appendSlice(a, " @@");
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "notebook: parseForRead, formatting, outputs, and large output threshold" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw =
        \\{
        \\ "cells": [
        \\  {
        \\   "id": "c1",
        \\   "cell_type": "code",
        \\   "source": ["print('hi')\n", "1+1"],
        \\   "execution_count": 2,
        \\   "outputs": [
        \\    {"output_type": "stream", "text": ["hi\n"]},
        \\    {"output_type": "execute_result", "data": {"text/plain": ["2"]}},
        \\    {"output_type": "error", "ename": "ValueError", "evalue": "bad", "traceback": ["line 1", "line 2"]}
        \\   ]
        \\  },
        \\  {
        \\   "cell_type": "markdown",
        \\   "source": "# Title"
        \\  }
        \\ ],
        \\ "metadata": {"language_info": {"name": "julia"}},
        \\ "nbformat": 4,
        \\ "nbformat_minor": 5
        \\}
    ;

    const cells = try parseForRead(a, raw);
    try testing.expectEqual(@as(usize, 2), cells.len);
    try testing.expectEqualStrings("c1", cells[0].cell_id);
    try testing.expectEqual(@as(?i64, 2), cells[0].execution_count);
    try testing.expectEqualStrings("julia", cells[0].language.?);
    try testing.expectEqualStrings("cell-1", cells[1].cell_id);
    try testing.expect(cells[1].language == null);

    const rendered = try renderContent(a, cells, false);
    try testing.expect(rendered == .string);
    try testing.expect(std.mem.find(u8, rendered.string, "<cell id=\"c1\"><language>julia</language>print('hi')\n1+1</cell id=\"c1\">") != null);
    try testing.expect(std.mem.find(u8, rendered.string, "\nhi\n\n2\nValueError: bad\nline 1\nline 2\n") != null);
    try testing.expect(std.mem.find(u8, rendered.string, "<cell id=\"cell-1\"><cell_type>markdown</cell_type># Title</cell id=\"cell-1\">") != null);

    const with_note = try renderContent(a, cells, true);
    try testing.expect(std.mem.startsWith(u8, with_note.string, "Note: offset and limit parameters are not supported for Jupyter notebooks. The entire notebook (2 cells) has been returned."));

    // Large output (>10000 chars) is replaced with jq hint.
    const big = try a.alloc(u8, 10_050);
    @memset(big, 'x');
    const big_nb = try std.fmt.allocPrint(a, "{{\"cells\":[{{\"cell_type\":\"code\",\"source\":\"a\",\"outputs\":[{{\"output_type\":\"stream\",\"text\":\"{s}\"}}]}}]}}", .{big});
    const big_cells = try parseForRead(a, big_nb);
    try testing.expectEqualStrings(
        "Outputs are too large to include. Use the available shell tool with: cat <notebook_path> | jq '.cells[0].outputs'",
        big_cells[0].outputs.?[0].text,
    );

    // Huge finite float execution_count clamps without panicking.
    const huge_ec = try parseForRead(a, "{\"cells\":[{\"cell_type\":\"code\",\"source\":\"x\",\"execution_count\":1e30}]}");
    try testing.expectEqual(@as(usize, 1), huge_ec.len);
    try testing.expect(huge_ec[0].execution_count != null);
}

test "notebook: image outputs validate through base/image.zig" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const png16 = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAGUlEQVR42mP4z8CAFeEQ/s8wqmFUw/DVAACR6v8BNLV1nQAAAABJRU5ErkJggg==";
    const raw = try std.fmt.allocPrint(
        a,
        "{{\"cells\":[{{\"id\":\"img\",\"cell_type\":\"code\",\"source\":\"plot()\",\"outputs\":[{{\"output_type\":\"display_data\",\"data\":{{\"text/plain\":\"<Figure>\",\"image/png\":\"{s}\\n\"}}}}]}}]}}",
        .{png16},
    );
    const cells = try parseForRead(a, raw);
    const content = try renderContent(a, cells, false);
    try testing.expect(content == .array);
    try testing.expectEqual(@as(usize, 2), content.array.items.len);
    try testing.expectEqualStrings("text", json.str(content.array.items[0], "type"));
    try testing.expect(std.mem.find(u8, json.str(content.array.items[0], "text"), "<Figure>") != null);
    try testing.expectEqualStrings("image", json.str(content.array.items[1], "type"));
    const src = json.get(content.array.items[1], "source").?;
    try testing.expectEqualStrings("image/png", json.str(src, "media_type"));
    try testing.expectEqualStrings(png16, json.str(src, "data"));

    // Boundary sizes in renderContent: max_raw_bytes - 1 and max_raw_bytes pass; max_raw_bytes + 1 becomes a note.
    for ([_][]const u8{
        try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes - 1),
        try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes),
    }) |slice| {
        const b64 = try image_mod.encodeBase64(a, slice);
        const out = [_]CellOutput{.{ .output_type = "display_data", .image = .{ .image_data = b64, .media_type = "image/png" } }};
        const cs = [_]Cell{.{ .cell_type = "code", .source = "plot()", .cell_id = "c0", .language = "python", .outputs = &out }};
        const rendered = try renderContent(a, &cs, false);
        try testing.expect(rendered == .array);
        try testing.expectEqual(@as(usize, 5 << 20), json.str(json.get(rendered.array.items[1], "source").?, "data").len);
    }
    // Oversized PNG and >2000px PNG shrink to JPEG; oversized JPEG becomes a note.
    const wide_png_b64 = try image_mod.encodeBase64(a, try image_mod.makeSolidTestPng(a, 2400, 1200, .{ 100, 150, 200 }));
    const wide_out = [_]CellOutput{.{ .output_type = "display_data", .image = .{ .image_data = wide_png_b64, .media_type = "image/png" } }};
    const wide_cells = [_]Cell{.{ .cell_type = "code", .source = "plot()", .cell_id = "c0", .language = "python", .outputs = &wide_out }};
    const wide_rendered = try renderContentWithScratch(a, testing.allocator, &wide_cells, false);
    try testing.expect(wide_rendered == .array);
    try testing.expectEqualStrings("image/jpeg", json.str(json.get(wide_rendered.array.items[1], "source").?, "media_type"));

    const over_png_b64 = try image_mod.encodeBase64(a, try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes + 1));
    const over_png_out = [_]CellOutput{.{ .output_type = "display_data", .image = .{ .image_data = over_png_b64, .media_type = "image/png" } }};
    const over_png_cells = [_]Cell{.{ .cell_type = "code", .source = "plot()", .cell_id = "c0", .language = "python", .outputs = &over_png_out }};
    const over_png_rendered = try renderContentWithScratch(a, testing.allocator, &over_png_cells, false);
    try testing.expect(over_png_rendered == .array);
    try testing.expectEqualStrings("image/jpeg", json.str(json.get(over_png_rendered.array.items[1], "source").?, "media_type"));

    const over_jpg_b64 = try image_mod.encodeBase64(a, try image_mod.makeSizedTestJpeg(a, image_mod.max_raw_bytes + 1));
    const over_out = [_]CellOutput{.{ .output_type = "display_data", .image = .{ .image_data = over_jpg_b64, .media_type = "image/jpeg" } }};
    const over_cells = [_]Cell{.{ .cell_type = "code", .source = "plot()", .cell_id = "c0", .language = "python", .outputs = &over_out }};
    const over_rendered = try renderContent(a, &over_cells, false);
    try testing.expect(over_rendered == .string);
    try testing.expect(std.mem.find(u8, over_rendered.string, "notebook image is too large") != null);
    try testing.expect(std.mem.find(u8, over_rendered.string, "3,932,161 bytes") != null);
    try testing.expect(std.mem.find(u8, over_rendered.string, "3,932,160 raw bytes") != null);
    try testing.expect(std.mem.find(u8, over_rendered.string, "sips -Z 2000") != null);
    try testing.expect(std.mem.find(u8, over_rendered.string, "ImageMagick") != null);
}

test "notebook: detectFormat, parseCellId, and createPatchAndStat" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(@as(?usize, 0), parseCellId("cell-0"));
    try testing.expectEqual(@as(?usize, 42), parseCellId("cell-42"));
    try testing.expect(parseCellId("cell-") == null);
    try testing.expect(parseCellId("cell-1a") == null);
    try testing.expect(parseCellId("c1") == null);

    const f1 = detectFormat("{\n \"cells\": []\n}");
    try testing.expectEqualStrings(" ", f1.indent);
    try testing.expect(!f1.trailing_newline);

    const f2 = detectFormat("{\n  \"cells\": []\n}\n");
    try testing.expectEqualStrings("  ", f2.indent);
    try testing.expect(f2.trailing_newline);

    const f3 = detectFormat("{\"cells\":[]}");
    try testing.expectEqualStrings(" ", f3.indent);
    try testing.expect(!f3.trailing_newline);

    const p1 = try createPatchAndStat(a, "nb.ipynb", "print(1)", "print(2)");
    try testing.expectEqualStrings(
        "Index: nb.ipynb\n===================================================================\n--- nb.ipynb\tCurrent\n+++ nb.ipynb\tProposed\n@@ -1,1 +1,1 @@\n-print(1)\n\\ No newline at end of file\n+print(2)\n\\ No newline at end of file\n",
        p1.file_diff,
    );
    try testing.expectEqual(@as(usize, 1), p1.stat.model_added_lines);
    try testing.expectEqual(@as(usize, 1), p1.stat.model_removed_lines);
    try testing.expectEqual(@as(usize, 8), p1.stat.model_added_chars);
    try testing.expectEqual(@as(usize, 8), p1.stat.model_removed_chars);

    const p_ins = try createPatchAndStat(a, "nb.ipynb", "", "print(1)");
    try testing.expect(std.mem.find(u8, p_ins.file_diff, "@@ -0,0 +1,1 @@") != null);

    const p_del = try createPatchAndStat(a, "nb.ipynb", "print(1)", "");
    try testing.expect(std.mem.find(u8, p_del.file_diff, "@@ -1,1 +0,0 @@") != null);

    const p_same = try createPatchAndStat(a, "nb.ipynb", "x", "x");
    try testing.expectEqualStrings(
        "Index: nb.ipynb\n===================================================================\n--- nb.ipynb\tCurrent\n+++ nb.ipynb\tProposed\n",
        p_same.file_diff,
    );
}

test "notebook: lone surrogate in cell source parses with U+FFFD" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cells = try parseForRead(arena.allocator(), "{\"cells\":[{\"cell_type\":\"markdown\",\"id\":\"c1\",\"source\":[\"hi \\ud83d\"]}],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":0}");
    try testing.expectEqual(@as(usize, 1), cells.len);
    try testing.expectEqualStrings("hi \u{FFFD}", cells[0].source);
}
