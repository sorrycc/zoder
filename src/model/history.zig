//! Turns the stored conversation into the messages of a request: roles
//! alternate, empty assistant turns disappear, and system reminders that
//! follow tool results become part of the last result. Follows QC
//! `protocol/provider/request-converter.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Block = types.Block;
const Message = types.Message;

const reminder_tag = "<system-reminder>";

/// The result shares memory with `messages`.
pub fn normalize(arena: Allocator, messages: []const Message) Allocator.Error![]const Message {
    var out: std.ArrayList(Message) = .empty;
    var results: std.ArrayList(Block) = .empty;
    var content: std.ArrayList(Block) = .empty;
    for (messages) |m| switch (m.role) {
        .user => {
            for (m.blocks, 0..) |b, i| {
                if (b == .tool_result) {
                    try results.append(arena, b);
                    continue;
                }
                // Two messages meet here: keep their texts apart.
                if (i == 0 and b == .text) if (content.items.len > 0 and content.items[content.items.len - 1] == .text) {
                    const last = &content.items[content.items.len - 1].text;
                    last.text = try std.mem.concat(arena, u8, &.{ last.text, "\n" });
                };
                try content.append(arena, b);
            }
        },
        .assistant => {
            // A turn that only thought says nothing to the model.
            if (!speaks(m)) continue;
            try flushUser(arena, &out, &results, &content);
            try out.append(arena, m);
        },
    };
    try flushUser(arena, &out, &results, &content);
    return out.items;
}

fn speaks(m: Message) bool {
    for (m.blocks) |b| switch (b) {
        .thinking, .redacted_thinking => {},
        else => return true,
    };
    return false;
}

fn flushUser(arena: Allocator, out: *std.ArrayList(Message), results: *std.ArrayList(Block), content: *std.ArrayList(Block)) Allocator.Error!void {
    if (results.items.len == 0 and content.items.len == 0) return;
    var blocks: std.ArrayList(Block) = .empty;
    try blocks.appendSlice(arena, results.items);
    var reminders: std.ArrayList([]const u8) = .empty;
    for (content.items) |b| {
        if (results.items.len > 0 and b == .text and std.mem.startsWith(u8, b.text.text, reminder_tag)) {
            try reminders.append(arena, std.mem.trim(u8, b.text.text, " \t\r\n"));
        } else try blocks.append(arena, b);
    }
    if (reminders.items.len > 0) {
        const r = &blocks.items[results.items.len - 1].tool_result;
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, std.mem.trim(u8, try types.resultText(arena, r.content, "\n\n"), " \t\r\n"));
        for (reminders.items) |s| {
            if (text.items.len > 0) try text.appendSlice(arena, "\n\n");
            try text.appendSlice(arena, s);
        }
        r.content = .{ .string = text.items };
    }
    try out.append(arena, .{ .role = .user, .blocks = blocks.items });
    results.* = .empty;
    content.* = .empty;
}

fn textBlock(s: []const u8) Block {
    return .{ .text = .{ .text = s } };
}

test "wire history: merging" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result: Block = .{ .tool_result = .{ .tool_use_id = "c", .content = .{ .string = "out\n" } } };
    const got = try normalize(a, &.{
        .{ .role = .user, .blocks = &.{ textBlock("a"), textBlock("b") } },
        .{ .role = .assistant, .blocks = &.{.{ .thinking = .{ .text = "hmm" } }} },
        .{ .role = .user, .blocks = &.{textBlock("c")} },
        .{ .role = .assistant, .blocks = &.{textBlock("x")} },
        .{ .role = .user, .blocks = &.{result} },
        .{ .role = .user, .blocks = &.{textBlock("<system-reminder>\nr\n</system-reminder>\n")} },
        .{ .role = .user, .blocks = &.{textBlock("more")} },
    });
    try std.testing.expectEqual(3, got.len);
    try std.testing.expectEqualStrings("a", got[0].blocks[0].text.text);
    try std.testing.expectEqualStrings("b\n", got[0].blocks[1].text.text);
    try std.testing.expectEqualStrings("c", got[0].blocks[2].text.text);
    try std.testing.expectEqualStrings("out\n\n<system-reminder>\nr\n</system-reminder>", got[2].blocks[0].tool_result.content.string);
    try std.testing.expectEqualStrings("more", got[2].blocks[1].text.text);
}
