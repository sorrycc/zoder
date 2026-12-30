//! Output that is too large for the conversation: saved to a file below the
//! session directory and replaced by a preview. Follows QC `utils/fileUtils.ts`.

const std = @import("std");
const util = @import("../base/util.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const preview_chars = 2000;
/// How every preview of a saved text begins.
pub const persisted_start = "<persisted-output>\n";

/// Worker threads only. Never fails because of the file system: without a file
/// the text is cut and says so.
pub fn shorten(a: Allocator, io: Io, data: ?DataPaths, session_id: []const u8, tool: []const u8, call_id: []const u8, text: []const u8, limit: u32) Allocator.Error![]const u8 {
    const paths = data orelse return cut(a, text, limit, "");
    const file = try path(a, paths, session_id, tool, call_id);
    save(io, file, text) catch |e| return cut(a, text, limit, @errorName(e));
    return persisted(a, text, file);
}

/// Like `shorten`, but null when the file cannot be written or the preview
/// would not shorten `text` (so no orphaned file is written on disk).
pub fn replace(a: Allocator, io: Io, data: DataPaths, session_id: []const u8, tool: []const u8, call_id: []const u8, text: []const u8) ?[]const u8 {
    const file = path(a, data, session_id, tool, call_id) catch return null;
    const short = persisted(a, text, file) catch return null;
    if (util.utf16Len(short) >= util.utf16Len(text)) return null;
    save(io, file, text) catch return null;
    return short;
}

const max_stem_bytes = 200;

/// Where the output of one call goes. Keeps the filename bounded well under
/// 255 bytes even when callers strip `.txt` and append `-{index}.{ext}`.
pub fn path(a: Allocator, paths: DataPaths, session_id: []const u8, tool: []const u8, call_id: []const u8) Allocator.Error![]const u8 {
    const dir = try paths.toolResults(a, session_id);
    const id = try safeName(a, call_id);
    const name = try safeName(a, tool);
    const raw = if (std.mem.startsWith(u8, id, name))
        id
    else
        try std.fmt.allocPrint(a, "{s}_{s}", .{ name, id });
    const stem = if (raw.len <= max_stem_bytes) raw else blk: {
        var h: std.crypto.hash.sha2.Sha256 = .init(.{});
        h.update(tool);
        h.update("\x00");
        h.update(call_id);
        var digest: [32]u8 = undefined;
        h.final(&digest);
        // `raw` is pure ASCII, so slicing at byte index is always valid UTF-8.
        break :blk try std.fmt.allocPrint(a, "{s}_{x}", .{ raw[0 .. max_stem_bytes - 17], digest[0..8] });
    };
    return std.fmt.allocPrint(a, "{s}/{s}.txt", .{ dir, stem });
}

fn safeName(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const out = try a.dupe(u8, s[0..@min(s.len, max_stem_bytes + 1)]);
    for (out) |*ch| ch.* = if (std.ascii.isAlphanumeric(ch.*) or ch.* == '_' or ch.* == '-') std.ascii.toLower(ch.*) else '_';
    return out;
}

pub fn save(io: Io, file: []const u8, text: []const u8) !void {
    try createPrivateDir(io, util.dirname(file));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = text, .flags = .{ .permissions = .fromMode(0o600) } });
}

/// Creates missing directories with mode 0700.
pub fn createPrivateDir(io: Io, dir: []const u8) !void {
    _ = try Io.Dir.cwd().createDirPathStatus(io, dir, .fromMode(0o700));
}

fn persisted(a: Allocator, text: []const u8, file: []const u8) Allocator.Error![]const u8 {
    const raw = util.truncateUtf16(text, preview_chars);
    // Prefer whole lines, unless that loses half of the preview.
    const line = std.mem.findScalarLast(u8, raw, '\n') orelse 0;
    const preview = if (util.utf16Len(raw[0..line]) > preview_chars / 2) raw[0..line] else raw;
    return std.fmt.allocPrint(a, persisted_start ++
        \\Output too large ({s}). Full output saved to: {s}
        \\
        \\Preview (first {s}):
        \\{s}{s}
        \\</persisted-output>
    , .{ try fileSize(a, text.len), file, try fileSize(a, preview_chars), preview, if (preview.len < text.len) "\n..." else "" });
}

/// The start and end of `text` with a note that the rest is lost.
fn cut(a: Allocator, text: []const u8, limit: u32, why: []const u8) Allocator.Error![]const u8 {
    const budget = limit -| 400; // room for the note
    const head = util.truncateUtf16(text, budget / 2);
    const tail = lastUtf16(text[head.len..], budget - budget / 2);
    return std.fmt.allocPrint(a,
        \\Output too large ({s}) and the full output could not be saved locally{s}{s}. Showing first {d} and last {d} characters; omitted content cannot be read locally.
        \\{s}
        \\
        \\... [{d} characters omitted] ...
        \\
        \\{s}
    , .{
        try fileSize(a, text.len),
        if (why.len > 0) ": " else "",
        why,
        util.utf16Len(head),
        util.utf16Len(tail),
        head,
        util.utf16Len(text[head.len .. text.len - tail.len]),
        tail,
    });
}

/// The longest end of `s` with at most `max` UTF-16 units.
pub fn lastUtf16(s: []const u8, max: usize) []const u8 {
    var units: usize = 0;
    var i = s.len;
    while (i > 0) {
        var start = i - 1;
        while (start > 0 and i - start < 4 and util.isContinuation(s[start])) start -= 1;
        units += if (i - start == 4) 2 else 1;
        if (units > max) break;
        i = start;
    }
    return s[i..];
}

/// 512 bytes, 245.2 KB, 3 MB
pub fn fileSize(a: Allocator, bytes: usize) Allocator.Error![]const u8 {
    if (bytes < 1024) return std.fmt.allocPrint(a, "{d} bytes", .{bytes});
    var n = @as(f64, @floatFromInt(bytes)) / 1024;
    const units = [_][]const u8{ "KB", "MB", "GB" };
    var i: usize = 0;
    while (n >= 1024 and i + 1 < units.len) : (i += 1) n /= 1024;
    const text = try std.fmt.allocPrint(a, "{d:.1}", .{n});
    return std.fmt.allocPrint(a, "{s} {s}", .{ if (std.mem.endsWith(u8, text, ".0")) text[0 .. text.len - 2] else text, units[i] });
}

test "executor spill: preview, permissions and fallback" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const paths: DataPaths = .{ .root = root, .project = try std.fmt.allocPrint(a, "{s}/projects/p", .{root}) };
    const text = @import("../test_util.zig").repeat("0123456789\n", 6000);
    const got = try shorten(a, io, paths, "s", "Glob", "../call/1", text, 50_000);
    try std.testing.expect(std.mem.startsWith(u8, got, "<persisted-output>\nOutput too large (64.5 KB). Full output saved to: "));
    try std.testing.expect(std.mem.find(u8, got, "\n\nPreview (first 2 KB):\n0123456789\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, got, "\n0123456789\n...\n</persisted-output>"));
    const file = try path(a, paths, "s", "Glob", "../call/1");
    try std.testing.expect(std.mem.endsWith(u8, file, "/projects/p/s/tool-results/glob____call_1.txt"));
    try std.testing.expectEqualStrings(text, util.readFile(a, io, file, 1 << 20).?);
    const mode = (try Io.Dir.cwd().statFile(io, file, .{})).permissions.toMode() & 0o777;
    try std.testing.expectEqual(0o600, mode);

    const bad: DataPaths = .{ .root = "/dev/null", .project = "/dev/null/x" };
    const lost = try shorten(a, io, bad, "s", "Glob", "1", text, 50_000);
    try std.testing.expect(std.mem.find(u8, lost, "could not be saved locally: ") != null and lost.len <= 50_000);
    try std.testing.expectEqualStrings("é😀", lastUtf16("aé😀", 3));
    try std.testing.expectEqualStrings("3 MB", try fileSize(a, 3 << 20));

    // Long tool + call_id stays well under 255 bytes (even with MCP binary suffixes) and avoids collisions.
    const repeat = @import("../test_util.zig").repeat;
    const long_tool = "mcp__srv__" ++ repeat("t", 140);
    const p1 = try path(a, paths, "s", long_tool, repeat("c", 140) ++ "1");
    const p2 = try path(a, paths, "s", long_tool, repeat("c", 140) ++ "2");
    try std.testing.expect(!std.mem.eql(u8, p1, p2));
    try std.testing.expect(std.mem.startsWith(u8, util.basename(p1), "mcp__srv__"));
    try std.testing.expect(util.basename(p1).len <= 204);
    try std.testing.expect(std.unicode.utf8ValidateSlice(p1));
    try save(io, p1, "long-ok");
    try std.testing.expectEqualStrings("long-ok", util.readFile(a, io, p1, 64).?);
}
