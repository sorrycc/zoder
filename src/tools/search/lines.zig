//! Searches one text and reports matching lines, with the results `rg --crlf`
//! would give. Without multi-line mode a match never contains a line break.

const std = @import("std");
const regex = @import("../../base/regex.zig");
const Allocator = std.mem.Allocator;

/// Lines `first..last` (1-based, inclusive) that belong to one match, or to
/// matches that share lines.
pub const Hit = struct {
    first: usize,
    last: usize,
    /// Of the lines, without the final line break.
    start: usize,
    end: usize,
};

/// CRLF becomes LF, so that `$` matches in front of both. May return `text`.
pub fn normalize(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.find(u8, text, "\r\n") == null) return text;
    return std.mem.replaceOwned(u8, a, text, "\r\n", "\n");
}

/// A match with its line, as wide as the pattern allows.
const Found = struct { m: regex.Match, start: usize, end: usize };

pub const Scanner = struct {
    matcher: *regex.Matcher,
    text: []const u8,
    multiline: bool,
    /// When set in multiline mode, coalesces a match ending in `\n` with a
    /// match starting on the immediately following line, as ripgrep's
    /// `MultiLine` searcher does.
    coalesce_nl: bool = false,
    at: usize = 0,
    /// Line number of `counted`.
    line: usize = 1,
    counted: usize = 0,

    fn next(s: *Scanner) ?Found {
        while (s.at <= s.text.len) {
            // A final line break does not start another line.
            if (s.at == s.text.len and (s.text.len == 0 or s.text[s.text.len - 1] == '\n')) return null;
            const m = s.matcher.find(s.text, s.at) orelse return null;
            if (m.start == s.text.len and s.text.len > 0 and s.text[s.text.len - 1] == '\n') return null;
            const start = if (std.mem.findScalarLast(u8, s.text[0..m.start], '\n')) |i| i + 1 else 0;
            // A match that ends in a line break ends on that line.
            const tail = if (m.end > m.start and s.text[m.end - 1] == '\n') m.end - 1 else m.end;
            const end = std.mem.findScalarPos(u8, s.text, tail, '\n') orelse s.text.len;
            if (s.multiline) return .{ .m = m, .start = start, .end = end };
            const line_end = std.mem.findScalarPos(u8, s.text, m.start, '\n') orelse s.text.len;
            if (m.end <= line_end) return .{ .m = m, .start = start, .end = line_end };
            // It crosses a line break: is there a match in this line alone?
            if (s.matcher.find(s.text[start..line_end], @max(s.at, start) - start)) |x|
                return .{ .m = .{ .start = start + x.start, .end = start + x.end }, .start = start, .end = line_end };
            s.at = line_end + 1;
        }
        return null;
    }

    fn lineAt(s: *Scanner, offset: usize) usize {
        s.line += std.mem.count(u8, s.text[s.counted..offset], "\n");
        s.counted = offset;
        return s.line;
    }

    /// The next group of matching lines.
    pub fn hit(s: *Scanner) ?Hit {
        var f = s.next() orelse return null;
        const first = s.lineAt(f.start);
        if (s.multiline) {
            // Another match can start on the last line and reach further (or on
            // the next line right after a match ending in `\n`).
            while (true) {
                const ended_nl = s.coalesce_nl and f.m.end > f.m.start and s.text[f.m.end - 1] == '\n';
                const limit = f.end + @intFromBool(ended_nl);
                s.at = behind(s.text, f.m);
                if (s.at > limit) break;
                const more = s.next() orelse {
                    s.at = s.text.len + 1;
                    break;
                };
                if (more.start > limit) {
                    s.at = more.m.start;
                    break;
                }
                f.m = more.m;
                f.end = @max(f.end, more.end);
            }
        } else s.at = f.end + 1;
        return .{ .first = first, .last = first + std.mem.count(u8, s.text[f.start..f.end], "\n"), .start = f.start, .end = f.end };
    }

    pub const Part = struct { line: usize, text: []const u8, line_start: usize, line_end: usize };

    /// The next match itself; empty ones are left out.
    pub fn part(s: *Scanner) ?Part {
        while (s.next()) |f| {
            s.at = behind(s.text, f.m);
            if (f.m.end > f.m.start) return .{
                .line = s.lineAt(f.m.start),
                .text = s.text[f.m.start..f.m.end],
                .line_start = f.start,
                .line_end = f.end,
            };
        }
        return null;
    }
};

/// Where the search goes on after `m`.
fn behind(text: []const u8, m: regex.Match) usize {
    return if (m.end > m.start) m.end else regex.after(text, m.end);
}

/// The line that starts at `start`, and where the following one starts.
pub fn lineFrom(text: []const u8, start: usize) struct { text: []const u8, next: usize } {
    const end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
    return .{ .text = text[start..end], .next = end + 1 };
}

fn dump(a: Allocator, pattern: []const u8, text: []const u8, multiline: bool) ![]const u8 {
    var re: regex.Regex = try .compile(a, pattern, .{ .multiline = true, .dot_all = multiline });
    defer re.deinit(a);
    var m = try re.matcher(a);
    defer m.deinit();
    var out: std.ArrayList(u8) = .empty;
    var s: Scanner = .{ .matcher = &m, .text = text, .multiline = multiline };
    while (s.hit()) |h| try out.print(a, "{d}-{d}={s};", .{ h.first, h.last, text[h.start..h.end] });
    return out.items;
}

test "search lines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct { []const u8, []const u8, bool, []const u8 };
    for ([_]T{
        .{ "b", "a\nb\nc b b\n", false, "2-2=b;3-3=c b b;" },
        .{ "", "a\n\nb\n", false, "1-1=a;2-2=;3-3=b;" },
        .{ "", "", false, "" },
        .{ "^$", "a\n\nb\n", false, "2-2=;" },
        .{ "a\\s*b", "a\nb\nab\n", false, "3-3=ab;" },
        .{ "a\\s*b", "a\nb\nab\n", true, "1-2=a\nb;3-3=ab;" },
        .{ "x\\s+", "x\ny\n", false, "" },
        .{ "a.*c", "a\nb\nc\nd", true, "1-3=a\nb\nc;" },
        .{ "a.*?z", "a\nz a\nz\nq\naz", true, "1-3=a\nz a\nz;5-5=az;" },
        .{ "end$", "the end\nend.\nend", false, "1-1=the end;3-3=end;" },
        .{ "\\s", "a b\nab\n c", false, "1-1=a b;3-3= c;" },
        .{ "[^x]", "x\nxa\n", false, "2-2=xa;" },
    }) |x| std.testing.expectEqualStrings(x[3], try dump(a, x[0], x[1], x[2])) catch |e| {
        std.debug.print("pattern: {s}\n", .{x[0]});
        return e;
    };
    // The search never goes on inside a character.
    var re: regex.Regex = try .compile(a, "\\W*", .{ .multiline = true });
    var m = try re.matcher(a);
    var s: Scanner = .{ .matcher = &m, .text = "é中-é\n", .multiline = false };
    try std.testing.expectEqualStrings("-", s.part().?.text);
    try std.testing.expectEqual(null, s.part());
    try std.testing.expectEqualStrings("a\nb\rc", try normalize(a, "a\r\nb\rc"));
}
