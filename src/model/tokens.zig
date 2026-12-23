//! Rough token counts without a tokenizer, as in QC
//! `utils/tokenCalculation.ts`: an ASCII character is a quarter of a token,
//! any other UTF-16 unit a whole one.

const std = @import("std");
const json = @import("../base/json.zig");
const types = @import("types.zig");

/// Token count times four, so that sums stay exact.
pub const Quarters = u64;

pub fn quarters(s: []const u8) Quarters {
    var n: Quarters = 0;
    for (s) |b| n += if (b < 0x80) 1 else if (b & 0xc0 == 0x80) 0 else if (b >= 0xf0) 8 else 4;
    return n;
}

fn up(q: Quarters) u64 {
    return (q + 3) / 4;
}

pub fn text(s: []const u8) u64 {
    return up(quarters(s));
}

/// Counts the JSON text of `v` without building it.
fn value(v: json.Value) Quarters {
    return switch (v) {
        .null => 4,
        .bool => |b| if (b) 4 else 5,
        .integer, .float => 4,
        .number_string => |s| s.len,
        .string => |s| quarters(s) + 2,
        .array => |a| blk: {
            var n: Quarters = 2;
            for (a.items) |x| n += value(x) + 1;
            break :blk n;
        },
        .object => |o| blk: {
            var n: Quarters = 2;
            for (o.keys(), o.values()) |k, x| n += quarters(k) + 4 + value(x);
            break :blk n;
        },
    };
}

fn block(b: types.Block) Quarters {
    return switch (b) {
        .text => |t| quarters(t.text),
        .image => image_tokens * 4,
        .thinking => |t| quarters(t.text),
        .redacted_thinking => |t| quarters(t.data),
        .tool_use => |t| quarters(t.name) + value(t.input),
        .tool_result => |t| switch (t.content) {
            .string => |s| quarters(s),
            .array => |list| blk: {
                var n: Quarters = 2;
                for (list.items) |x| n += if (types.isImage(x)) image_tokens * 4 else value(x) + 1;
                break :blk n;
            },
            else => value(t.content),
        },
    };
}

/// Of any picture; its data says nothing about what it costs.
const image_tokens = 3000;

pub fn blocks(list: []const types.Block) u64 {
    var n: Quarters = 0;
    for (list) |b| n += block(b);
    return up(n);
}

pub fn messages(list: []const types.Message) u64 {
    var n: Quarters = 0;
    for (list) |m| for (m.blocks) |b| {
        n += block(b);
    };
    return up(n);
}

/// System prompt, tool declarations and messages.
pub fn request(r: *const types.Request) u64 {
    var n: Quarters = 0;
    for (r.tools) |t| n += quarters(t.name) + quarters(t.description) + value(t.input_schema);
    return up(n) + blocks(r.system) + messages(r.messages);
}

test "compact tokens: estimates" {
    try std.testing.expectEqual(1, text("abcd"));
    try std.testing.expectEqual(2, text("abcde"));
    try std.testing.expectEqual(3, text("é😀"));
    try std.testing.expectEqual(0, text(""));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const v = try json.parse(arena.allocator(), "{\"a\":\"b\"}");
    try std.testing.expectEqual(3, up(value(v))); // {"a":"b"} has 9 characters
}
