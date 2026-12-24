//! Prepares `--attachment` CLI arguments as a deduplicated `@path` prompt
//! prefix. Actual file loading and Read-permission enforcement run through
//! `src/agent/attachments.zig`, matching QC `cli/src/commands/index.ts`.

const std = @import("std");
const builtin = @import("builtin");
const nfc = @import("../base/unicode_nfc.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

pub const max_cli_attachments = 5;

pub const Prepared = struct {
    /// Absolute deduplicated paths in argument order.
    paths: []const []const u8 = &.{},
    /// `@escaped` prefix prepended to the user prompt, as in QC.
    prefix: []const u8 = "",
};

pub const PrepareResult = union(enum) {
    ok: Prepared,
    too_many,
};

/// Resolves `--attachment` arguments against `cwd`, deduplicates them, enforces
/// QC's 5-attachment cap, and builds the `@path` prompt prefix.
pub fn prepareCli(a: Allocator, raw: []const []const u8, cwd: []const u8, home: []const u8) Allocator.Error!PrepareResult {
    if (raw.len == 0) return .{ .ok = .{} };
    var unique: std.ArrayList([]const u8) = .empty;
    for (raw) |entry| {
        const trimmed = util.trimSpace(entry);
        if (trimmed.len == 0) continue;
        const abs = try resolvePath(a, trimmed, cwd, home) orelse continue;
        const dup = for (unique.items) |existing| {
            if (nfc.eql(existing, abs, .{ .fold_unicode = builtin.os.tag.isDarwin(), .fold_case = false })) break true;
        } else false;
        if (!dup) try unique.append(a, abs);
    }
    if (unique.items.len > max_cli_attachments) return .too_many;
    if (unique.items.len == 0) return .{ .ok = .{} };
    var prefix: std.ArrayList(u8) = .empty;
    for (unique.items, 0..) |p, i| {
        if (i > 0) try prefix.append(a, ' ');
        try prefix.append(a, '@');
        try appendEscapedPath(a, &prefix, p);
    }
    return .{ .ok = .{ .paths = unique.items, .prefix = prefix.items } };
}

pub fn prependPrefix(a: Allocator, text: []const u8, prefix: []const u8) Allocator.Error![]const u8 {
    if (prefix.len == 0) return text;
    if (text.len == 0) return prefix;
    return std.fmt.allocPrint(a, "{s} {s}", .{ prefix, text });
}

fn resolvePath(a: Allocator, raw: []const u8, cwd: []const u8, home: []const u8) Allocator.Error!?[]const u8 {
    if (raw[0] == '~' and (raw.len == 1 or raw[1] == '/')) {
        if (home.len == 0) return null;
        return try std.fs.path.resolve(a, &.{ home, std.mem.trimStart(u8, raw[1..], "/") });
    }
    return try std.fs.path.resolve(a, &.{ cwd, raw });
}

/// POSIX escaping matching QC `escapePath`, plus escaping trailing sentence
/// punctuation (`.`, `,`, `:`) so `@`-mention parsing preserves the full path.
fn appendEscapedPath(a: Allocator, out: *std.ArrayList(u8), p: []const u8) Allocator.Error!void {
    const special = " \t()[]{};|*?$`'\"#&<>!~\\";
    for (p, 0..) |ch, i| {
        const trailing_punct = i + 1 == p.len and (ch == '.' or ch == ',' or ch == ':');
        if (trailing_punct or std.mem.findScalar(u8, special, ch) != null) try out.append(a, '\\');
        try out.append(a, ch);
    }
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "attachment: prepareCli resolves, deduplicates, escapes and caps at 5" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok = (try prepareCli(a, &.{ " pic one.png ", "./pic one.png", "~/a.txt", "" }, "/ws", "/home/u")).ok;
    try testing.expectEqual(2, ok.paths.len);
    try testing.expectEqualStrings("/ws/pic one.png", ok.paths[0]);
    try testing.expectEqualStrings("/home/u/a.txt", ok.paths[1]);
    try testing.expectEqualStrings("@/ws/pic\\ one.png @/home/u/a.txt", ok.prefix);
    try testing.expectEqualStrings("@/ws/pic\\ one.png @/home/u/a.txt hello", try prependPrefix(a, "hello", ok.prefix));
    try testing.expectEqualStrings("@/ws/pic\\ one.png @/home/u/a.txt", try prependPrefix(a, "", ok.prefix));

    try testing.expect((try prepareCli(a, &.{ "1", "2", "3", "4", "5", "6" }, "/ws", "/home/u")) == .too_many);

    // Empty home skips tilde paths instead of producing relative paths, and trailing punctuation is escaped.
    const edge = (try prepareCli(a, &.{ "~/ignored.png", "photo.", "a:b:" }, "/ws", "")).ok;
    try testing.expectEqual(2, edge.paths.len);
    try testing.expectEqualStrings("@/ws/photo\\. @/ws/a:b\\:", edge.prefix);

    // NFC and NFD spellings of the same path deduplicate on macOS, stay distinct on Linux;
    // distinct ASCII case stays separate on both.
    const uni = (try prepareCli(a, &.{ "\u{00e9}.txt", "e\u{0301}.txt", "A.txt", "a.txt" }, "/ws", "/home/u")).ok;
    if (builtin.os.tag.isDarwin()) {
        try testing.expectEqual(3, uni.paths.len);
    } else {
        try testing.expectEqual(4, uni.paths.len);
    }
}
