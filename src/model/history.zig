//! Turns the stored conversation into the messages of a request: roles
//! alternate, empty assistant turns disappear, system reminders that follow
//! tool results become part of the last result, every tool call has a name and
//! an id of its own, and the reasoning of other providers becomes text.
//! Follows QC `protocol/provider/request-converter.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Block = types.Block;
const Message = types.Message;

const reminder_tag = "<system-reminder>";

/// Every protocol refuses an empty name.
const missing_name = "tool_name_missing";

/// `provider` is the id of the one that receives the request. The result
/// shares memory with `messages`.
pub fn normalize(arena: Allocator, messages: []const Message, provider: []const u8) Allocator.Error![]const Message {
    var calls: Calls = .{ .arena = arena };
    var out: std.ArrayList(Message) = .empty;
    var results: std.ArrayList(Block) = .empty;
    var content: std.ArrayList(Block) = .empty;
    for (messages) |m| switch (m.role) {
        .user => {
            for (m.blocks, 0..) |b, i| {
                if (b == .tool_result) {
                    if (calls.result(b)) |r| try results.append(arena, r);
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
            const foreign = if (m.provider) |p| !std.mem.eql(u8, p, provider) else false;
            const blocks = if (foreign) try withoutReasoning(arena, m.blocks) else m.blocks;
            // A turn that only thought says nothing to the model.
            if (!speaks(blocks)) continue;
            try flushUser(arena, &out, &results, &content);
            try out.append(arena, .{ .role = .assistant, .blocks = try calls.answer(blocks), .provider = m.provider });
        },
    };
    try flushUser(arena, &out, &results, &content);
    return out.items;
}

fn speaks(blocks: []const Block) bool {
    for (blocks) |b| switch (b) {
        .thinking, .redacted_thinking => {},
        .text => |t| if (std.mem.trim(u8, t.text, " \t\r\n").len > 0) return true,
        else => return true,
    };
    return false;
}

/// Signatures and encrypted reasoning are only valid where they were made.
fn withoutReasoning(arena: Allocator, blocks: []const Block) Allocator.Error![]const Block {
    var out: std.ArrayList(Block) = .empty;
    for (blocks) |b| switch (b) {
        .thinking => |t| if (t.text.len > 0) try out.append(arena, textBlock(t.text)),
        .redacted_thinking => {},
        else => try out.append(arena, b),
    };
    return out.items;
}

/// Some servers number their calls anew in every answer, or repeat one. The
/// new ids depend only on what came before, so prompt caches stay valid.
const Calls = struct {
    arena: Allocator,
    /// Ids in use, with the suffix to try first when one comes back.
    used: std.StringHashMapUnmanaged(u32) = .empty,
    /// The calls of the last answer by the ids they arrived with.
    last: std.StringHashMapUnmanaged(Call) = .empty,

    const Call = struct { id: []const u8, answered: bool = false };

    fn answer(s: *Calls, blocks: []const Block) Allocator.Error![]const Block {
        s.last.clearRetainingCapacity();
        const out = try s.arena.alloc(Block, blocks.len);
        var n: usize = 0;
        for (blocks) |b| {
            out[n] = b;
            if (b == .tool_use) {
                const t = &out[n].tool_use;
                const slot = try s.last.getOrPut(s.arena, t.id);
                if (slot.found_existing) continue;
                t.id = try s.unique(t.id);
                slot.value_ptr.* = .{ .id = t.id };
                if (std.mem.trim(u8, t.name, " \t\r\n").len == 0) t.name = missing_name;
            }
            n += 1;
        }
        return out[0..n];
    }

    fn unique(s: *Calls, id: []const u8) Allocator.Error![]const u8 {
        var suffix = s.used.get(id) orelse {
            try s.used.put(s.arena, id, 2);
            return id;
        };
        while (true) : (suffix += 1) {
            const next = try std.fmt.allocPrint(s.arena, "{s}_dup{d}", .{ id, suffix });
            if (s.used.contains(next)) continue;
            try s.used.put(s.arena, id, suffix + 1);
            try s.used.put(s.arena, next, 2);
            return next;
        }
    }

    /// null for a second result of the same call.
    fn result(s: *Calls, b: Block) ?Block {
        const call = s.last.getPtr(b.tool_result.tool_use_id) orelse return b;
        if (call.answered) return null;
        call.answered = true;
        var out = b;
        out.tool_result.tool_use_id = call.id;
        return out;
    }
};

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
        const pictures = for (json.items(r.content)) |x| {
            if (types.isImage(x)) break true;
        } else false;
        var text: std.ArrayList(u8) = .empty;
        if (!pictures) try text.appendSlice(arena, std.mem.trim(u8, try types.resultText(arena, r.content, "\n\n"), " \t\r\n"));
        for (reminders.items) |s| {
            if (text.items.len > 0) try text.appendSlice(arena, "\n\n");
            try text.appendSlice(arena, s);
        }
        if (pictures) {
            var list = json.emptyArray(arena);
            for (json.items(r.content)) |x| try json.push(&list, x);
            try json.push(&list, try json.object(arena, .{ .type = "text", .text = text.items }));
            r.content = list;
        } else r.content = .{ .string = text.items };
    }
    try out.append(arena, .{ .role = .user, .blocks = blocks.items });
    results.* = .empty;
    content.* = .empty;
}

fn textBlock(s: []const u8) Block {
    return .{ .text = .{ .text = s } };
}

/// Whether `messages` contains any inline image block (user image or tool
/// result image).
pub fn hasImages(messages: []const Message) bool {
    for (messages) |m| if (m.role == .user) for (m.blocks) |b| switch (b) {
        .image => return true,
        .tool_result => |r| if (r.content == .array) for (r.content.array.items) |x| if (types.isImage(x)) return true,
        else => {},
    };
    return false;
}

/// Replaces inline images in a single message with text blocks carrying
/// `placeholder`. Returns `m` unchanged when it contains no images.
pub fn stripMessageImages(a: Allocator, m: Message, placeholder: []const u8) Allocator.Error!Message {
    if (m.role != .user) return m;
    var has_any = false;
    for (m.blocks) |b| switch (b) {
        .image => {
            has_any = true;
            break;
        },
        .tool_result => |r| if (r.content == .array) for (r.content.array.items) |x| if (types.isImage(x)) {
            has_any = true;
            break;
        },
        else => {},
    };
    if (!has_any) return m;
    var blocks = try a.alloc(Block, m.blocks.len);
    for (m.blocks, 0..) |b, bi| {
        blocks[bi] = switch (b) {
            .image => .{ .text = .{ .text = placeholder } },
            .tool_result => |r| blk: {
                if (r.content != .array) break :blk b;
                var has = false;
                for (r.content.array.items) |x| if (types.isImage(x)) {
                    has = true;
                    break;
                };
                if (!has) break :blk b;
                var list = json.emptyArray(a);
                for (r.content.array.items) |x| try json.push(&list, if (types.isImage(x))
                    try json.object(a, .{ .type = "text", .text = placeholder })
                else
                    x);
                var copy = r;
                copy.content = list;
                break :blk .{ .tool_result = copy };
            },
            else => b,
        };
    }
    var copy = m;
    copy.blocks = blocks;
    return copy;
}

/// Replaces all inline images in `messages` with text blocks carrying
/// `placeholder`.
pub fn stripImages(a: Allocator, messages: []const Message, placeholder: []const u8) Allocator.Error![]const Message {
    var out = try a.alloc(Message, messages.len);
    for (messages, 0..) |m, mi| out[mi] = try stripMessageImages(a, m, placeholder);
    return out;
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
        .{ .role = .assistant, .blocks = &.{ .{ .thinking = .{ .text = "hmm" } }, textBlock("\n\n") } },
        .{ .role = .user, .blocks = &.{textBlock("more")} },
    }, "p");
    try std.testing.expectEqual(3, got.len);
    try std.testing.expectEqualStrings("a", got[0].blocks[0].text.text);
    try std.testing.expectEqualStrings("b\n", got[0].blocks[1].text.text);
    try std.testing.expectEqualStrings("c", got[0].blocks[2].text.text);
    try std.testing.expectEqualStrings("out\n\n<system-reminder>\nr\n</system-reminder>", got[2].blocks[0].tool_result.content.string);
    try std.testing.expectEqualStrings("more", got[2].blocks[1].text.text);
}

test "wire history: tool calls with used ids or without a name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const S = struct {
        fn call(id: []const u8, name: []const u8) Block {
            return .{ .tool_use = .{ .id = id, .name = name, .input = json.emptyObject() } };
        }
        fn result(id: []const u8, text: []const u8) Block {
            return .{ .tool_result = .{ .tool_use_id = id, .content = .{ .string = text } } };
        }
    };
    const turn = [_]Message{
        .{ .role = .assistant, .blocks = &.{ S.call("c", "A"), S.call("c", "B"), S.call("d", " ") } },
        .{ .role = .user, .blocks = &.{ S.result("c", "1"), S.result("c", "2"), S.result("d", "3") } },
    };
    const taken = [_]Message{
        .{ .role = .assistant, .blocks = &.{S.call("c_dup2", "A")} },
        .{ .role = .user, .blocks = &.{S.result("c_dup2", "4")} },
    };
    var got = try normalize(a, &(turn ++ taken ++ turn ++ turn), "p");
    for (0..2) |_| {
        for ([_][2][]const u8{ .{ "c", "d" }, .{ "c_dup2", "" }, .{ "c_dup3", "d_dup2" }, .{ "c_dup4", "d_dup3" } }, 0..) |want, i| {
            const calls = got[2 * i].blocks;
            const results = got[2 * i + 1].blocks;
            const n: usize = if (want[1].len > 0) 2 else 1;
            try std.testing.expect(calls.len == n and results.len == n);
            for (want[0..n], calls, results) |id, x, r| {
                try std.testing.expectEqualStrings(id, x.tool_use.id);
                try std.testing.expectEqualStrings(id, r.tool_result.tool_use_id);
            }
            if (n == 2) {
                try std.testing.expectEqualStrings("1", results[0].tool_result.content.string);
                try std.testing.expectEqualStrings("tool_name_missing", calls[1].tool_use.name);
            }
        }
        // Compaction normalizes twice.
        got = try normalize(a, got, "p");
    }
}

test "wire history: reasoning of another provider" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blocks = [_]Block{ .{ .thinking = .{ .text = "hmm", .signature = "sig" } }, .{ .redacted_thinking = .{ .data = "enc" } }, textBlock("x") };
    const messages = [_]Message{.{ .role = .assistant, .blocks = &blocks, .provider = "p" }};
    try std.testing.expectEqual(3, (try normalize(a, &messages, "p"))[0].blocks.len);
    const other = (try normalize(a, &messages, "q"))[0].blocks;
    try std.testing.expectEqual(2, other.len);
    try std.testing.expectEqualStrings("hmm", other[0].text.text);
    // Sessions written before the provider was recorded.
    try std.testing.expectEqual(3, (try normalize(a, &.{.{ .role = .assistant, .blocks = &blocks }}, "q"))[0].blocks.len);
}
