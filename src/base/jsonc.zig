//! Turns JSON with comments and trailing commas into plain JSON. Removed text
//! becomes spaces, so line and column numbers in parse errors stay correct.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Returns `text` without its BOM, comments and trailing commas. Total: any
/// input yields a string of the same length (minus the BOM).
pub fn strip(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const src = if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text[3..] else text;
    const out = try arena.dupe(u8, src);
    var i: usize = 0;
    // Index of a comma that is trailing if a closer follows it.
    var comma: ?usize = null;
    while (i < out.len) {
        const c = out[i];
        const next: u8 = if (i + 1 < out.len) out[i + 1] else 0;
        if (c == '"') {
            comma = null;
            i += 1;
            while (i < out.len and out[i] != '"') i += if (out[i] == '\\') 2 else 1;
            i += 1;
        } else if (c == '/' and next == '/') {
            while (i < out.len and out[i] != '\n' and out[i] != '\r') : (i += 1) out[i] = ' ';
        } else if (c == '/' and next == '*') {
            const end = if (std.mem.findPos(u8, out, i + 2, "*/")) |e| e + 2 else out.len;
            for (out[i..end]) |*b| {
                if (b.* != '\n' and b.* != '\r') b.* = ' ';
            }
            i = end;
        } else {
            switch (c) {
                ',' => comma = i,
                '}', ']' => {
                    if (comma) |at| out[at] = ' ';
                    comma = null;
                },
                ' ', '\t', '\r', '\n' => {},
                else => comma = null,
            }
            i += 1;
        }
    }
    return out;
}

fn expectStrip(want: []const u8, input: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(want, try strip(arena.allocator(), input));
}

test "jsonc: comments become spaces and strings are untouched" {
    try expectStrip("{\"a\": \"http://x /* y */\"}", "{\"a\": \"http://x /* y */\"}");
    try expectStrip("{      \n\"a\":1}", "{// hey\n\"a\":1}");
    try expectStrip("{       \n    1}", "{/* a //\n b*/1}");
    try expectStrip("{\"a\":\"\\\"//\"      }", "{\"a\":\"\\\"//\"/*ab*/}");
}

test "jsonc: trailing commas and BOM" {
    try expectStrip("{\"a\":[1,2 ] }", "\xEF\xBB\xBF{\"a\":[1,2,],}");
    try expectStrip("[1        ]", "[1,/* x */]");
    try expectStrip("[1,2]", "[1,2]");
    try expectStrip("[\",]\"]", "[\",]\"]");
}

test "jsonc: malformed input is total" {
    try expectStrip("\"abc\\", "\"abc\\");
    try expectStrip("     ", "/* ab");
    try expectStrip("/", "/");
    try expectStrip("", "");
}

test "fuzz jsonc" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, s: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const input = buf[0..s.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const out = try strip(arena.allocator(), input);
            try std.testing.expect(out.len == input.len or out.len + 3 == input.len);
        }
    }.one, .{ .corpus = &.{ "{\"a\":1,}", "// x\n[1,/* y */]" } });
}
