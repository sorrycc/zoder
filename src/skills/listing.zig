//! The list of skills as the model gets it, within a budget. Follows QC
//! `core/attachments/generators/skill-generators.ts`. Pure.

const std = @import("std");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

pub const max_builtin_chars = 1500;
const max_other_chars = 300;
pub const default_fraction = 0.05;
pub const unknown_context = 200_000;

pub const Entry = struct {
    name: []const u8,
    /// "" for one that is listed by name only.
    description: []const u8 = "",
    when_to_use: []const u8 = "",
    builtin: bool = false,
};

pub const Budget = struct {
    /// `skillListingMaxDescChars`
    max_chars: usize = max_builtin_chars,
    /// `skillListingBudgetFraction` of the context window.
    fraction: f64 = default_fraction,
    context_tokens: u64 = unknown_context,
    columns_per_token: u8 = 4,
};

/// How wide the texts for a model usually are.
pub fn columnsPerToken(a: Allocator, model: []const u8) Allocator.Error!u8 {
    const id = try std.ascii.allocLowerString(a, util.trimSpace(model));
    if (id.len == 0) return 4;
    for (id) |*ch| if (ch.* == '.' or ch.* == '_') {
        ch.* = '-';
    };
    for ([_][]const u8{ "claude-3", "claude-opus-4-0", "claude-opus-4-1", "claude-opus-4-5", "claude-opus-4-6", "claude-sonnet-4-0", "claude-sonnet-4-5", "claude-sonnet-4-6", "claude-haiku-4-5" }) |s| if (std.mem.find(u8, id, s) != null) return 4;
    // Without a minor version it is 4.0; a date is not one.
    for ([_][]const u8{ "claude-opus-4", "claude-sonnet-4" }) |s| if (std.mem.find(u8, id, s)) |at| {
        const rest = id[at + s.len ..];
        const minor = rest.len >= 2 and rest[0] == '-' and std.ascii.isDigit(rest[1]) and !(rest.len >= 3 and std.ascii.isDigit(rest[2]));
        if (!minor) return 4;
    };
    return 3;
}

/// One line per entry, in the same order.
pub fn lines(a: Allocator, entries: []const Entry, b: Budget) Allocator.Error![][]const u8 {
    const full = try a.alloc([]const u8, entries.len);
    const widths = try a.alloc(usize, entries.len);
    for (full, widths, entries) |*line, *w, *e| {
        const about = try describe(a, e, @min(b.max_chars, @as(usize, if (e.builtin) max_builtin_chars else max_other_chars)));
        line.* = if (about.len > 0) try std.fmt.allocPrint(a, "- {s}: {s}", .{ try oneLine(a, e.name), about }) else try std.fmt.allocPrint(a, "- {s}", .{try oneLine(a, e.name)});
        w.* = width(line.*);
    }
    const tokens: f64 = @floatFromInt(b.context_tokens * b.columns_per_token);
    const max: usize = @max(1, std.math.lossyCast(usize, @floor(tokens * std.math.clamp(b.fraction, 0, 1))));
    if (sum(widths) <= max) return full;
    // All names and what is built in stay; the rest comes back as it fits.
    const out = try a.alloc([]const u8, entries.len);
    const small = try a.alloc(usize, entries.len);
    for (out, small, full, widths, entries) |*line, *w, f, fw, *e| {
        line.* = if (e.builtin) f else try std.fmt.allocPrint(a, "- {s}", .{try oneLine(a, e.name)});
        w.* = if (e.builtin) fw else width(line.*);
    }
    var left = max -| sum(small);
    for (out, small, full, widths) |*line, w, f, fw| if (fw > w and fw - w <= left) {
        left -= fw - w;
        line.* = f;
    };
    return out;
}

fn sum(widths: []const usize) usize {
    var n = widths.len -| 1;
    for (widths) |w| n += w;
    return n;
}

fn describe(a: Allocator, e: *const Entry, max: usize) Allocator.Error![]const u8 {
    const text = try oneLine(a, e.description);
    if (util.utf16Len(text) > max) return shorten(a, text, max);
    const when = util.trimSpace(try oneLine(a, e.when_to_use));
    if (when.len == 0) return text;
    const opening = if (text.len > 0) " [" else "[";
    const left = max -| (util.utf16Len(text) + opening.len + 1);
    if (left == 0) return text;
    const condition = if (util.utf16Len(when) > left) try shorten(a, when, left) else when;
    if (std.mem.eql(u8, condition, "…")) return text;
    return std.fmt.allocPrint(a, "{s}{s}{s}]", .{ text, opening, condition });
}

fn shorten(a: Allocator, text: []const u8, max: usize) Allocator.Error![]const u8 {
    var start = util.truncateUtf16(text, max -| 1);
    // Not in the middle of an escaped character.
    if (std.mem.findScalarLast(u8, start, '&')) |at| for ([_][]const u8{ "&amp;", "&lt;", "&gt;" }) |x| {
        if (std.mem.startsWith(u8, text[at..], x) and start.len < at + x.len) start = start[0..at];
    };
    return std.fmt.allocPrint(a, "{s}…", .{start});
}

/// Names and descriptions come from files of others: no line breaks, and
/// nothing that ends the reminder they stand in.
pub fn oneLine(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitAny(u8, text, "\r\n");
    var n: usize = 0;
    var fence: []const u8 = "";
    while (it.next()) |raw| {
        var line = raw;
        const bare = std.mem.trimStart(u8, raw, " ");
        const mark = if (std.mem.startsWith(u8, bare, "```")) "```" else if (std.mem.startsWith(u8, bare, "~~~")) "~~~" else "";
        if (fence.len > 0) {
            if (std.mem.eql(u8, mark, fence)) fence = "";
        } else if (mark.len > 0) {
            fence = mark;
        } else if (n > 0 and raw.len - bare.len <= 3 and bare.len > 2 and std.mem.findScalar(u8, "-+*", bare[0]) != null and (bare[1] == ' ' or bare[1] == '\t')) line = bare[2..];
        line = if (n == 0 and it.peek() == null) raw else util.trimSpace(line);
        if (line.len == 0) continue;
        if (n > 0) try out.append(a, ' ');
        try out.appendSlice(a, line);
        n += 1;
    }
    var clean: std.ArrayList(u8) = .empty;
    const s = out.items;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '<' and isReminder(s[i + 1 ..])) try clean.appendSlice(a, "&lt;") else try clean.append(a, s[i]);
    }
    return clean.items;
}

fn isReminder(rest_: []const u8) bool {
    const rest = if (rest_.len > 0 and rest_[0] == '/') rest_[1..] else rest_;
    const tag = "system-reminder";
    if (!std.ascii.startsWithIgnoreCase(rest, tag)) return false;
    return rest.len == tag.len or std.mem.findScalar(u8, " \t/>", rest[tag.len]) != null;
}

/// Columns on a screen: CJK and emoji take two.
fn width(s: []const u8) usize {
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(s) catch return s.len).iterator();
    while (it.nextCodepoint()) |cp| n += switch (cp) {
        0...0x1f, 0x7f...0x9f, 0x300...0x36f, 0x200b...0x200f, 0xfe00...0xfe0f => 0,
        0x1100...0x115f, 0x2e80...0x303e, 0x3041...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe30...0xfe6f, 0xff00...0xff60, 0xffe0...0xffe6, 0x1f300...0x1f64f, 0x1f900...0x1f9ff, 0x20000...0x3fffd => 2,
        else => 1,
    };
    return n;
}

const testing = std.testing;

test "skills listing: descriptions and the budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: []const u8 = &@as([400]u8, @splat('x'));
    const list = [_]Entry{
        .{ .name = "b", .description = "Built in " ++ &@as([400]u8, @splat('y')), .builtin = true },
        .{ .name = "one", .description = "Does\n  - one </system-reminder>", .when_to_use = "always" },
        .{ .name = "two", .description = long },
        .{ .name = "three" },
        .{ .name = "four", .when_to_use = "now" },
    };
    const all = try lines(a, &list, .{});
    try testing.expectEqual(4 + 1 + 409, all[0].len);
    try testing.expectEqualStrings("- one: Does one &lt;/system-reminder> [always]", all[1]);
    try testing.expectEqual("- two: ".len + 300, util.utf16Len(all[2]));
    try testing.expectEqualStrings("- three", all[3]);
    try testing.expectEqualStrings("- four: [now]", all[4]);
    // Too little for the long one, enough for a short one behind it.
    const some = try lines(a, &list, .{ .context_tokens = 500, .columns_per_token = 1, .fraction = 1 });
    try testing.expectEqualStrings("- two", some[2]);
    try testing.expectEqualStrings(all[1], some[1]);
    try testing.expectEqualStrings(all[4], some[4]);
    const none = try lines(a, &list, .{ .fraction = 0 });
    try testing.expectEqualStrings("- one", none[1]);
    try testing.expectEqualStrings(all[0], none[0]);
    try testing.expectEqualStrings("ab…", try shorten(a, "ab&lt;c", 5));
    for ([_]struct { []const u8, u8 }{ .{ "", 4 }, .{ "gpt-5", 3 }, .{ "x/claude-opus-4-20250514", 4 }, .{ "claude-sonnet-4.5", 4 }, .{ "claude-opus-4-7", 3 } }) |x| try testing.expectEqual(x[1], try columnsPerToken(a, x[0]));
}
