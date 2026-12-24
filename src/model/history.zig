//! Turns the stored conversation into the messages of a request: roles
//! alternate, empty assistant turns disappear, system reminders that follow
//! tool results become part of the last result, every tool call has a name and
//! an id of its own, and the reasoning of other providers becomes text.
//! Follows QC `protocol/provider/request-converter.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Block = types.Block;
const Message = types.Message;

const reminder_tag = "<system-reminder>";

/// Every protocol refuses an empty name.
const missing_name = "tool_name_missing";

/// Wire-format hard upper bound for tool names across all protocols.
pub const max_tool_name_length: usize = 64;
const hash_suffix_length: usize = 6;
const base36_alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";

fn isJsWhitespace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0D, 0x20, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

/// Matches QC `hasToolName` (`name.trim().length > 0`).
fn isBlankToolName(name: []const u8) bool {
    var i: usize = 0;
    while (i < name.len) {
        const b = name[i];
        if (b < 0x80) {
            if (!isJsWhitespace(b)) return false;
            i += 1;
            continue;
        }
        var cp: u21 = 0xFFFD;
        var step: usize = 1;
        if (std.unicode.utf8ByteSequenceLength(b)) |n| {
            if (i + n <= name.len) {
                if (std.unicode.utf8Decode(name[i..][0..n])) |decoded| {
                    cp = decoded;
                    step = n;
                } else |_| {}
            }
        } else |_| {}
        if (!isJsWhitespace(cp)) return false;
        i += step;
    }
    return true;
}

fn isIdentityToolName(name: []const u8) bool {
    if (name.len > max_tool_name_length) return false;
    for (name) |b| if (!std.ascii.isAlphanumeric(b) and b != '_' and b != '-') return false;
    return true;
}

/// Sanitizes outbound tool names to `^[a-zA-Z0-9_-]{1,64}$`, matching QC
/// `utils/tool-name-utils.ts` (`sanitizeToolName`) over UTF-16 code units.
/// Callers map blank names to `missing_name` before invoking `sanitize`.
pub const ToolNameSanitizer = struct {
    arena: Allocator,
    forward: std.StringHashMapUnmanaged([]const u8) = .empty,
    reverse: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// Reserves valid declared tool names before walking history so an earlier
    /// colliding invalid name cannot claim a real tool's wire name.
    pub fn reserve(s: *ToolNameSanitizer, tools: []const types.ToolSpec) Allocator.Error!void {
        for (tools) |t| {
            if (t.name.len == 0 or !isIdentityToolName(t.name)) continue;
            try s.forward.put(s.arena, t.name, t.name);
            try s.reverse.put(s.arena, t.name, t.name);
        }
    }

    pub fn sanitize(s: *ToolNameSanitizer, name: []const u8) Allocator.Error![]const u8 {
        if (s.forward.get(name)) |cached| return cached;

        if (isIdentityToolName(name)) {
            const owner = s.reverse.get(name);
            if (owner == null or std.mem.eql(u8, owner.?, name)) {
                try s.forward.put(s.arena, name, name);
                try s.reverse.put(s.arena, name, name);
                return name;
            }
        }

        var cleaned: std.ArrayList(u8) = .empty;
        try cleaned.ensureTotalCapacity(s.arena, name.len);
        var hash: i32 = 0;
        var i: usize = 0;
        while (i < name.len) {
            const b = name[i];
            if (b < 0x80) {
                const valid = std.ascii.isAlphanumeric(b) or b == '_' or b == '-';
                try cleaned.append(s.arena, if (valid) b else '_');
                hash = (hash *% 31) +% @as(i32, b);
                i += 1;
                continue;
            }
            var cp: u21 = 0xFFFD;
            var step: usize = 1;
            if (std.unicode.utf8ByteSequenceLength(b)) |n| {
                if (i + n <= name.len) {
                    if (std.unicode.utf8Decode(name[i..][0..n])) |decoded| {
                        cp = decoded;
                        step = n;
                    } else |_| {}
                }
            } else |_| {}
            i += step;
            if (cp <= 0xFFFF) {
                try cleaned.append(s.arena, '_');
                hash = (hash *% 31) +% @as(i32, @intCast(cp));
            } else {
                const u: u21 = cp - 0x10000;
                const hi: u16 = @intCast(0xD800 + (u >> 10));
                const lo: u16 = @intCast(0xDC00 + (u & 0x3FF));
                try cleaned.appendSlice(s.arena, "__");
                hash = (hash *% 31) +% @as(i32, hi);
                hash = (hash *% 31) +% @as(i32, lo);
            }
        }

        var suffix: [1 + hash_suffix_length]u8 = undefined;
        suffix[0] = '_';
        var mag: u32 = @abs(hash);
        var k: usize = hash_suffix_length;
        while (k > 0) {
            k -= 1;
            suffix[1 + k] = base36_alphabet[mag % 36];
            mag /= 36;
        }

        const sanitized = cleaned.items;
        const max_base = max_tool_name_length - suffix.len;
        var result = try std.mem.concat(s.arena, u8, &.{ sanitized[0..@min(sanitized.len, max_base)], &suffix });

        var counter: usize = 1;
        while (s.reverse.get(result)) |existing| {
            if (std.mem.eql(u8, existing, name)) break;
            var tail_buf: [24]u8 = undefined;
            const tail = std.fmt.bufPrint(&tail_buf, "{d}", .{counter}) catch unreachable;
            const base = if (max_tool_name_length > suffix.len + tail.len)
                max_tool_name_length - suffix.len - tail.len
            else
                0;
            result = try std.mem.concat(s.arena, u8, &.{ sanitized[0..@min(sanitized.len, base)], &suffix, tail });
            counter += 1;
        }

        try s.forward.put(s.arena, name, result);
        try s.reverse.put(s.arena, result, name);
        return result;
    }
};

pub const default_max_request_images: usize = 50;
pub const default_request_image_headroom_ratio: f64 = 0.4;
pub const removed_image_placeholder = "[media removed: request limit]";
pub const max_request_images_env = "QODER_MAX_REQUEST_IMAGES";
pub const request_image_headroom_ratio_env = "QODER_REQUEST_IMAGE_HEADROOM_RATIO";

const max_safe_integer_f64: f64 = @floatFromInt(std.math.maxInt(u53));

/// Controls how many images one wire request may carry before older images are
/// dropped in chunks to keep the request prefix stable for prompt caching.
pub const ImageLimits = struct {
    max_images: usize = default_max_request_images,
    headroom_ratio: f64 = default_request_image_headroom_ratio,

    pub fn fromEnv(env: *const std.process.Environ.Map) ImageLimits {
        return .{
            .max_images = parseMaxRequestImages(util.getenv(env, max_request_images_env)),
            .headroom_ratio = parseHeadroomRatio(util.getenv(env, request_image_headroom_ratio_env)),
        };
    }

    pub fn effectiveMax(l: ImageLimits) usize {
        return if (l.max_images > 0) l.max_images else default_max_request_images;
    }

    pub fn effectiveRatio(l: ImageLimits) f64 {
        return if (!std.math.isNan(l.headroom_ratio) and !std.math.isInf(l.headroom_ratio) and l.headroom_ratio >= 0.0 and l.headroom_ratio < 1.0)
            (if (l.headroom_ratio == 0.0) 0.0 else l.headroom_ratio)
        else
            default_request_image_headroom_ratio;
    }

    pub fn trimTarget(l: ImageLimits) usize {
        const max_images = l.effectiveMax();
        const drop: usize = @intFromFloat(@floor(@as(f64, @floatFromInt(max_images)) * l.effectiveRatio()));
        return max_images - @min(drop, max_images - 1);
    }
};

fn parseDecimalFloat(raw: []const u8) ?f64 {
    const trimmed = util.trimSpace(raw);
    if (trimmed.len == 0) return null;
    if (std.mem.findScalar(u8, trimmed, '_') != null) return null;
    const unsigned = if (trimmed[0] == '+' or trimmed[0] == '-') trimmed[1..] else trimmed;
    if (unsigned.len >= 2 and unsigned[0] == '0' and (unsigned[1] == 'x' or unsigned[1] == 'X')) return null;
    const v = std.fmt.parseFloat(f64, trimmed) catch return null;
    if (std.math.isNan(v) or std.math.isInf(v)) return null;
    return v;
}

fn parseMaxRequestImages(raw: []const u8) usize {
    const v = parseDecimalFloat(raw) orelse return default_max_request_images;
    if (v < 1.0 or v > max_safe_integer_f64 or @trunc(v) != v) return default_max_request_images;
    const n: u64 = @intFromFloat(v);
    return std.math.cast(usize, n) orelse std.math.maxInt(usize);
}

fn parseHeadroomRatio(raw: []const u8) f64 {
    const v = parseDecimalFloat(raw) orelse return default_request_image_headroom_ratio;
    if (v < 0.0 or v >= 1.0) return default_request_image_headroom_ratio;
    return if (v == 0.0) 0.0 else v;
}

/// Drops the oldest images once a request exceeds `limits.max_images`, trimming
/// down to `limits.trimTarget()` and letting the count grow again so the prefix
/// stays stable across subsequent turns for prompt caching. Matches QC
/// `limitImagesForAPI` in `protocol/provider/request-converter.ts`.
///
/// Never mutates `messages` or stored history.
pub fn limitImages(arena: Allocator, messages: []const Message, limits: ImageLimits) Allocator.Error![]const Message {
    const max_images = limits.effectiveMax();
    const trim_target = limits.trimTarget();

    var retained: usize = 0;
    var to_remove: usize = 0;
    for (messages) |m| {
        if (m.role != .user) continue;
        for (m.blocks) |b| switch (b) {
            .image => {
                retained += 1;
                if (retained > max_images) {
                    to_remove += retained - trim_target;
                    retained = trim_target;
                }
            },
            .tool_result => |r| {
                if (r.tool_use_id.len == 0 or r.content != .array) continue;
                for (r.content.array.items) |item| {
                    if (!types.isImage(item)) continue;
                    retained += 1;
                    if (retained > max_images) {
                        to_remove += retained - trim_target;
                        retained = trim_target;
                    }
                }
            },
            else => {},
        };
    }
    if (to_remove == 0) return messages;

    const out = try arena.alloc(Message, messages.len);
    var remaining = to_remove;
    for (messages, 0..) |m, mi| {
        if (remaining == 0 or m.role != .user) {
            out[mi] = m;
            continue;
        }
        var new_blocks: std.ArrayList(Block) = .empty;
        var had_user_content = false;
        var kept_user_content = false;
        var changed = false;
        for (m.blocks) |b| switch (b) {
            .tool_result => |r| {
                if (remaining > 0 and r.tool_use_id.len > 0 and r.content == .array) {
                    const has_img = for (r.content.array.items) |item| {
                        if (types.isImage(item)) break true;
                    } else false;
                    if (has_img) {
                        var list = json.emptyArray(arena);
                        for (r.content.array.items) |item| {
                            if (remaining > 0 and types.isImage(item)) {
                                remaining -= 1;
                                changed = true;
                                try json.push(&list, try json.object(arena, .{ .type = "text", .text = removed_image_placeholder }));
                            } else {
                                try json.push(&list, item);
                            }
                        }
                        var copy = r;
                        copy.content = list;
                        try new_blocks.append(arena, .{ .tool_result = copy });
                        continue;
                    }
                }
                try new_blocks.append(arena, b);
            },
            .image => {
                had_user_content = true;
                if (remaining > 0) {
                    remaining -= 1;
                    changed = true;
                } else {
                    kept_user_content = true;
                    try new_blocks.append(arena, b);
                }
            },
            else => {
                had_user_content = true;
                kept_user_content = true;
                try new_blocks.append(arena, b);
            },
        };
        if (had_user_content and !kept_user_content) {
            try new_blocks.append(arena, textBlock(removed_image_placeholder));
            changed = true;
        }
        if (changed) {
            var copy = m;
            copy.blocks = new_blocks.items;
            out[mi] = copy;
        } else {
            out[mi] = m;
        }
    }
    return out;
}

/// `provider` is the id of the one that receives the request. The result
/// shares memory with `messages`.
pub fn normalize(arena: Allocator, messages: []const Message, provider: []const u8) Allocator.Error![]const Message {
    return normalizeWithTools(arena, messages, provider, &.{});
}

/// Like `normalize`, reserving declared `tools` so an earlier invalid tool name
/// cannot collide with a real tool's wire name.
pub fn normalizeWithTools(arena: Allocator, messages: []const Message, provider: []const u8, tools: []const types.ToolSpec) Allocator.Error![]const Message {
    var calls: Calls = .{ .arena = arena, .names = .{ .arena = arena } };
    try calls.names.reserve(tools);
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
    /// Outbound tool-name sanitizer shared across the normalized history.
    names: ToolNameSanitizer,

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
                t.name = if (isBlankToolName(t.name)) missing_name else try s.names.sanitize(t.name);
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

fn testUrlImage(a: Allocator, index: usize) !Block {
    return .{ .image = .{ .url = try std.fmt.allocPrint(a, "https://example.test/img-{d}.png", .{index}) } };
}

fn testToolImage(a: Allocator, index: usize) !json.Value {
    return json.object(a, .{
        .type = "image",
        .source = .{ .type = "url", .url = try std.fmt.allocPrint(a, "https://example.test/img-{d}.png", .{index}) },
    });
}

fn collectImageUrls(a: Allocator, messages: []const Message) ![]const []const u8 {
    var urls: std.ArrayList([]const u8) = .empty;
    for (messages) |m| {
        if (m.role != .user) continue;
        for (m.blocks) |b| switch (b) {
            .image => |img| switch (img) {
                .url => |u| try urls.append(a, u),
                .base64 => |x| try urls.append(a, x.data),
            },
            .tool_result => |r| if (r.content == .array) for (r.content.array.items) |item| {
                if (!types.isImage(item)) continue;
                const src = json.get(item, "source") orelse .null;
                try urls.append(a, if (std.mem.eql(u8, json.str(src, "type"), "url")) json.str(src, "url") else json.str(src, "data"));
            },
            else => {},
        };
    }
    return urls.items;
}

test "wire history: image limit env parsing and invalid values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = std.process.Environ.Map.init(a);
    const defaults = ImageLimits.fromEnv(&env);
    try std.testing.expectEqual(@as(usize, 50), defaults.max_images);
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), defaults.headroom_ratio, 1e-12);
    try std.testing.expectEqual(@as(usize, 30), defaults.trimTarget());

    const valid_max = [_]struct { raw: []const u8, want: usize }{
        .{ .raw = "1", .want = 1 },
        .{ .raw = "7", .want = 7 },
        .{ .raw = " 100 ", .want = 100 },
        .{ .raw = "+12", .want = 12 },
        .{ .raw = "5.0", .want = 5 },
        .{ .raw = "1e2", .want = 100 },
        .{ .raw = "9007199254740991", .want = 9_007_199_254_740_991 },
    };
    for (valid_max) |c| {
        try env.put(max_request_images_env, c.raw);
        try std.testing.expectEqual(c.want, ImageLimits.fromEnv(&env).max_images);
    }

    const invalid_max = [_][]const u8{ "", " ", "0", "-1", "1.5", "50junk", "invalid", "NaN", "Infinity", "9007199254740992", "0x10", "5_0" };
    for (invalid_max) |raw| {
        try env.put(max_request_images_env, raw);
        try std.testing.expectEqual(@as(usize, 50), ImageLimits.fromEnv(&env).max_images);
    }

    const valid_ratio = [_]struct { raw: []const u8, want: f64 }{
        .{ .raw = "0", .want = 0.0 },
        .{ .raw = "-0.0", .want = 0.0 },
        .{ .raw = "0.2", .want = 0.2 },
        .{ .raw = " 0.4 ", .want = 0.4 },
        .{ .raw = "0.5", .want = 0.5 },
    };
    for (valid_ratio) |c| {
        try env.put(request_image_headroom_ratio_env, c.raw);
        try std.testing.expectApproxEqAbs(c.want, ImageLimits.fromEnv(&env).headroom_ratio, 1e-12);
    }

    const invalid_ratio = [_][]const u8{ "", " ", "invalid", "-0.1", "1", "1.5", "Infinity", "-Infinity", "NaN", "0x1p-1", "0_4" };
    for (invalid_ratio) |raw| {
        try env.put(request_image_headroom_ratio_env, raw);
        try std.testing.expectApproxEqAbs(@as(f64, 0.4), ImageLimits.fromEnv(&env).headroom_ratio, 1e-12);
    }
}

test "wire history: limitImages counts, headroom ratios, and ratio 0" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Default 50 / 0.4 -> trimTarget 30.
    const default_cases = [_][2]usize{
        .{ 0, 0 },   .{ 1, 1 },   .{ 49, 49 }, .{ 50, 50 },
        .{ 51, 30 }, .{ 52, 31 }, .{ 71, 50 }, .{ 72, 30 },
        .{ 101, 38 },
    };
    for (default_cases) |case| {
        var blocks: std.ArrayList(Block) = .empty;
        try blocks.append(a, textBlock("Inspect these pages"));
        for (0..case[0]) |i| try blocks.append(a, try testUrlImage(a, i));
        const input = [_]Message{.{ .role = .user, .blocks = blocks.items }};
        const got = try limitImages(a, &input, .{});
        const urls = try collectImageUrls(a, got);
        try std.testing.expectEqual(case[1], urls.len);
        const start = case[0] - case[1];
        for (urls, 0..) |u, idx| {
            try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "https://example.test/img-{d}.png", .{start + idx}), u);
        }
        try std.testing.expectEqualStrings("Inspect these pages", got[0].blocks[0].text.text);
        // Stored input is unchanged.
        try std.testing.expectEqual(case[0] + 1, input[0].blocks.len);
    }

    // Custom limits and ratio 0 / 0.2 / 0.5.
    const ratio_cases = [_]struct { max: usize, ratio: f64, count: usize, want: usize }{
        .{ .max = 100, .ratio = 0.0, .count = 0, .want = 0 },
        .{ .max = 100, .ratio = 0.0, .count = 100, .want = 100 },
        .{ .max = 100, .ratio = 0.0, .count = 101, .want = 100 },
        .{ .max = 100, .ratio = 0.0, .count = 142, .want = 100 },
        .{ .max = 100, .ratio = 0.0, .count = 201, .want = 100 },
        .{ .max = 100, .ratio = 0.2, .count = 101, .want = 80 },
        .{ .max = 100, .ratio = 0.4, .count = 101, .want = 60 },
        .{ .max = 100, .ratio = 0.4, .count = 141, .want = 100 },
        .{ .max = 100, .ratio = 0.4, .count = 142, .want = 60 },
        .{ .max = 100, .ratio = 0.5, .count = 101, .want = 50 },
        .{ .max = 3, .ratio = 0.4, .count = 4, .want = 2 },
        .{ .max = 1, .ratio = 0.4, .count = 2, .want = 1 },
    };
    for (ratio_cases) |c| {
        var blocks: std.ArrayList(Block) = .empty;
        for (0..c.count) |i| try blocks.append(a, try testUrlImage(a, i));
        const input = [_]Message{.{ .role = .user, .blocks = blocks.items }};
        const got = try limitImages(a, &input, .{ .max_images = c.max, .headroom_ratio = c.ratio });
        const urls = try collectImageUrls(a, got);
        try std.testing.expectEqual(c.want, urls.len);
        const start = c.count - c.want;
        for (urls, 0..) |u, idx| {
            try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "https://example.test/img-{d}.png", .{start + idx}), u);
        }
    }
}

test "wire history: limitImages placeholders, tool results, and cache-stable prefixes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Image-only user turn becomes a single placeholder; later turn keeps its 30 images.
    var first_imgs: std.ArrayList(Block) = .empty;
    for (0..21) |i| try first_imgs.append(a, try testUrlImage(a, i));
    var second_imgs: std.ArrayList(Block) = .empty;
    for (21..51) |i| try second_imgs.append(a, try testUrlImage(a, i));
    const user_only_input = [_]Message{
        .{ .role = .user, .blocks = first_imgs.items },
        .{ .role = .assistant, .blocks = &.{textBlock("Continue")} },
        .{ .role = .user, .blocks = second_imgs.items },
    };
    const user_only_got = try limitImages(a, &user_only_input, .{});
    try std.testing.expectEqual(@as(usize, 1), user_only_got[0].blocks.len);
    try std.testing.expectEqualStrings(removed_image_placeholder, user_only_got[0].blocks[0].text.text);
    try std.testing.expectEqual(@as(usize, 30), (try collectImageUrls(a, user_only_got)).len);

    // 2. Combined tool_result + image-only user blocks in the same Message:
    // removing the user image inserts one user placeholder after the tool_result.
    var tool_only_arr = json.emptyArray(a);
    try json.push(&tool_only_arr, try testToolImage(a, 0));
    var tool_mixed_arr = json.emptyArray(a);
    try json.push(&tool_mixed_arr, try json.object(a, .{ .type = "text", .text = "pages" }));
    try json.push(&tool_mixed_arr, try testToolImage(a, 2));
    try json.push(&tool_mixed_arr, try testToolImage(a, 3));
    const combined_input = [_]Message{
        .{ .role = .assistant, .blocks = &.{
            .{ .thinking = .{ .text = "reason", .signature = "sig" } },
            .{ .redacted_thinking = .{ .data = "enc" } },
            .{ .tool_use = .{ .id = "t1", .name = "Read", .input = json.emptyObject() } },
        } },
        .{ .role = .user, .blocks = &.{
            .{ .tool_result = .{ .tool_use_id = "t1", .content = tool_only_arr } },
            try testUrlImage(a, 1),
        } },
        .{ .role = .assistant, .blocks = &.{
            .{ .tool_use = .{ .id = "t2", .name = "Read", .input = json.emptyObject() } },
        } },
        .{ .role = .user, .blocks = &.{
            .{ .tool_result = .{ .tool_use_id = "t2", .content = tool_mixed_arr } },
            try testUrlImage(a, 4),
        } },
    };
    // max=3, ratio=0.4 -> trimTarget=2. 5 images -> triggers at #4 (+2 -> 2), #5 -> retained=3, to_remove=2.
    const combined_got = try limitImages(a, &combined_input, .{ .max_images = 3, .headroom_ratio = 0.4 });
    // Assistant thinking/redacted_thinking/tool_use untouched.
    try std.testing.expectEqual(@as(usize, 3), combined_got[0].blocks.len);
    // Message 1: tool_result image[0] replaced with placeholder; user image[1] dropped -> user placeholder appended.
    try std.testing.expectEqual(@as(usize, 2), combined_got[1].blocks.len);
    const r1_items = json.items(combined_got[1].blocks[0].tool_result.content);
    try std.testing.expectEqual(@as(usize, 1), r1_items.len);
    try std.testing.expectEqualStrings("text", json.str(r1_items[0], "type"));
    try std.testing.expectEqualStrings(removed_image_placeholder, json.str(r1_items[0], "text"));
    try std.testing.expectEqualStrings(removed_image_placeholder, combined_got[1].blocks[1].text.text);
    // Message 3: images 2, 3, 4 all retained.
    const kept_urls = try collectImageUrls(a, combined_got);
    try std.testing.expectEqual(@as(usize, 3), kept_urls.len);
    try std.testing.expectEqualStrings("https://example.test/img-2.png", kept_urls[0]);
    try std.testing.expectEqualStrings("https://example.test/img-3.png", kept_urls[1]);
    try std.testing.expectEqualStrings("https://example.test/img-4.png", kept_urls[2]);
    // Original tool_result JSON array was not mutated.
    try std.testing.expect(types.isImage(json.items(combined_input[1].blocks[0].tool_result.content)[0]));

    // 3. Partial removal inside a tool_result replaces only removed images in-place.
    var partial_arr = json.emptyArray(a);
    try json.push(&partial_arr, try json.object(a, .{ .type = "text", .text = "pages" }));
    for (0..4) |i| try json.push(&partial_arr, try testToolImage(a, i));
    const partial_input = [_]Message{.{ .role = .user, .blocks = &.{.{ .tool_result = .{ .tool_use_id = "t", .content = partial_arr } }} }};
    // max=3, ratio=0.4 -> trimTarget=2; 4 images -> removes 2, keeps 2.
    const partial_got = try limitImages(a, &partial_input, .{ .max_images = 3, .headroom_ratio = 0.4 });
    const p_items = json.items(partial_got[0].blocks[0].tool_result.content);
    try std.testing.expectEqual(@as(usize, 5), p_items.len);
    try std.testing.expectEqualStrings("pages", json.str(p_items[0], "text"));
    try std.testing.expectEqualStrings(removed_image_placeholder, json.str(p_items[1], "text"));
    try std.testing.expectEqualStrings(removed_image_placeholder, json.str(p_items[2], "text"));
    try std.testing.expect(types.isImage(p_items[3]));
    try std.testing.expect(types.isImage(p_items[4]));

    // 4. Prefix stability between consecutive requests (51 -> 52 images):
    // both remove the first 21 images, so the first 51 turns are identical.
    var turns51: std.ArrayList(Message) = .empty;
    for (0..51) |i| {
        const id = try std.fmt.allocPrint(a, "read-{d}", .{i});
        try turns51.append(a, .{ .role = .assistant, .blocks = try a.dupe(Block, &.{
            .{ .tool_use = .{ .id = id, .name = "Read", .input = json.emptyObject() } },
        }) });
        var arr = json.emptyArray(a);
        try json.push(&arr, try testToolImage(a, i));
        try turns51.append(a, .{ .role = .user, .blocks = try a.dupe(Block, &.{
            .{ .tool_result = .{ .tool_use_id = id, .content = arr } },
        }) });
    }
    var turns52: std.ArrayList(Message) = .empty;
    try turns52.appendSlice(a, turns51.items);
    try turns52.append(a, .{ .role = .assistant, .blocks = &.{.{ .tool_use = .{ .id = "read-51", .name = "Read", .input = json.emptyObject() } }} });
    var arr51 = json.emptyArray(a);
    try json.push(&arr51, try testToolImage(a, 51));
    try turns52.append(a, .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .tool_use_id = "read-51", .content = arr51 } }} });

    const lim51 = try limitImages(a, turns51.items, .{});
    const lim52 = try limitImages(a, turns52.items, .{});
    try std.testing.expectEqual(@as(usize, 30), (try collectImageUrls(a, lim51)).len);
    try std.testing.expectEqual(@as(usize, 31), (try collectImageUrls(a, lim52)).len);
    for (0..lim51.len) |i| {
        if (lim51[i].role != .user) continue;
        const s1 = try json.stringify(a, lim51[i].blocks[0].tool_result.content);
        const s2 = try json.stringify(a, lim52[i].blocks[0].tool_result.content);
        try std.testing.expectEqualStrings(s1, s2);
    }

    // 5. Empty-id tool_result blocks (which wire encoders skip) do not consume image budget.
    var empty_id_arr = json.emptyArray(a);
    try json.push(&empty_id_arr, try testToolImage(a, 99));
    const empty_id_input = [_]Message{.{ .role = .user, .blocks = &.{
        .{ .tool_result = .{ .tool_use_id = "", .content = empty_id_arr } },
        try testUrlImage(a, 0),
        try testUrlImage(a, 1),
    } }};
    const empty_id_got = try limitImages(a, &empty_id_input, .{ .max_images = 2, .headroom_ratio = 0.0 });
    try std.testing.expectEqual(@as(usize, 3), empty_id_got[0].blocks.len);
    try std.testing.expectEqualStrings("https://example.test/img-0.png", empty_id_got[0].blocks[1].image.url);
    try std.testing.expectEqualStrings("https://example.test/img-1.png", empty_id_got[0].blocks[2].image.url);
}

fn isValidWireToolName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_tool_name_length) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    return true;
}

test "wire history: ToolNameSanitizer matches QC vectors, lengths, Unicode, and collisions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long64 = &@as([64]u8, @splat('a'));
    const long65 = &@as([65]u8, @splat('a'));
    const long200 = &@as([200]u8, @splat('a'));
    const emoji_boundary_56 = @as([56]u8, @splat('x')) ++ "🚀".*;
    const emoji_boundary_57 = @as([57]u8, @splat('x')) ++ "🚀".*;

    const vectors = [_]struct { input: []const u8, want: []const u8 }{
        // Exact QC outputs verified against packages/core/src/utils/tool-name-utils.ts
        .{ .input = "functions.my tool", .want = "functions_my_tool_vme3lz" },
        .{ .input = "a b", .want = "a_b_0020rn" },
        .{ .input = "a.b", .want = "a_b_00213p" },
        .{ .input = "a/b", .want = "a_b_00214k" },
        .{ .input = "工具", .want = "___00gf1u" },
        .{ .input = "🚀", .want = "___01202r" },
        .{ .input = "tool🚀", .want = "tool___ebrmo5" },
        .{ .input = "a🚀b", .want = "a__b_0yg066" },
        .{ .input = &emoji_boundary_56, .want = &(@as([56]u8, @splat('x')) ++ "__ikpejn".*) },
        .{ .input = &emoji_boundary_57, .want = &(@as([57]u8, @splat('x')) ++ "_6pdhsr".*) },
        .{ .input = "\x00polygenelubricants", .want = "_polygenelubricants_zik0zk" }, // i32 min hash (-2147483648)
        .{ .input = long64, .want = long64 },
        .{ .input = long65, .want = &(@as([57]u8, @splat('a')) ++ "_6jqaov".*) },
        .{ .input = long200, .want = &(@as([57]u8, @splat('a')) ++ "_7rhocg".*) },
        // Real built-in and MCP names stay unchanged
        .{ .input = "Read", .want = "Read" },
        .{ .input = "Bash", .want = "Bash" },
        .{ .input = "mcp__my-server__my_tool-1", .want = "mcp__my-server__my_tool-1" },
        .{ .input = "mcp__u_abcdef123456__greet", .want = "mcp__u_abcdef123456__greet" },
    };
    for (vectors) |v| {
        var s: ToolNameSanitizer = .{ .arena = a };
        const got = try s.sanitize(v.input);
        try std.testing.expectEqualStrings(v.want, got);
        try std.testing.expect(isValidWireToolName(got));
        // Repeated lookup returns the same sanitized name.
        try std.testing.expectEqualStrings(got, try s.sanitize(v.input));
    }

    // Two names that become equal after character replacement stay distinct via hash.
    {
        var s: ToolNameSanitizer = .{ .arena = a };
        const s1 = try s.sanitize("a.b");
        const s2 = try s.sanitize("a b");
        const s3 = try s.sanitize("a/b");
        try std.testing.expect(!std.mem.eql(u8, s1, s2));
        try std.testing.expect(!std.mem.eql(u8, s1, s3));
        try std.testing.expect(!std.mem.eql(u8, s2, s3));

        const prefix = @as([80]u8, @splat('x'));
        const long_a = try s.sanitize(&(prefix ++ "_aaa".*));
        const long_b = try s.sanitize(&(prefix ++ "_bbb".*));
        try std.testing.expect(!std.mem.eql(u8, long_a, long_b));
        try std.testing.expectEqual(@as(usize, 64), long_a.len);
        try std.testing.expectEqual(@as(usize, 64), long_b.len);
    }

    // Exact hash + cleaned-prefix collision disambiguated with counter tiebreaker.
    {
        var s: ToolNameSanitizer = .{ .arena = a };
        try std.testing.expectEqualStrings("___0000tb", try s.sanitize(" ?"));
        try std.testing.expectEqualStrings("___0000tb1", try s.sanitize("! "));
        // Re-fetching returns the cached disambiguated names.
        try std.testing.expectEqualStrings("___0000tb", try s.sanitize(" ?"));
        try std.testing.expectEqualStrings("___0000tb1", try s.sanitize("! "));
    }

    // Identity path does not clobber a prior hash-suffixed reverse mapping.
    {
        var s: ToolNameSanitizer = .{ .arena = a };
        const hashed = try s.sanitize("functions.my tool");
        try std.testing.expectEqualStrings("functions_my_tool_vme3lz", hashed);
        const literal = try s.sanitize(hashed);
        try std.testing.expectEqualStrings("functions_my_tool_vme3lz_ubl4tx", literal);
        try std.testing.expect(!std.mem.eql(u8, hashed, literal));
    }

    // Many long names sharing a long prefix stay distinct and <= 64 chars.
    {
        var s: ToolNameSanitizer = .{ .arena = a };
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (0..50) |i| {
            const name = try std.fmt.allocPrint(a, "very_long_mcp_server_tool_name_that_exceeds_sixty_four_characters_{d}", .{i});
            const got = try s.sanitize(name);
            try std.testing.expect(isValidWireToolName(got));
            try std.testing.expect(!(try seen.getOrPut(a, got)).found_existing);
        }
    }
}

test "wire history: normalize sanitizes invalid tool names without mutating input" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long300 = &@as([300]u8, @splat('z'));
    const calls = [_]Block{
        .{ .tool_use = .{ .id = "c1", .name = "functions.my tool", .input = json.emptyObject() } },
        .{ .tool_use = .{ .id = "c2", .name = "a/b", .input = json.emptyObject() } },
        .{ .tool_use = .{ .id = "c3", .name = "a b", .input = json.emptyObject() } },
        .{ .tool_use = .{ .id = "c4", .name = "工具🚀", .input = json.emptyObject() } },
        .{ .tool_use = .{ .id = "c5", .name = long300, .input = json.emptyObject() } },
        .{ .tool_use = .{ .id = "c6", .name = "   \u{3000}", .input = json.emptyObject() } },
        .{ .tool_use = .{ .id = "c7", .name = "mcp__my-server__my_tool", .input = json.emptyObject() } },
    };
    const results = [_]Block{
        .{ .tool_result = .{ .tool_use_id = "c1", .content = .{ .string = "e1" }, .is_error = true } },
        .{ .tool_result = .{ .tool_use_id = "c2", .content = .{ .string = "e2" }, .is_error = true } },
        .{ .tool_result = .{ .tool_use_id = "c3", .content = .{ .string = "e3" }, .is_error = true } },
        .{ .tool_result = .{ .tool_use_id = "c4", .content = .{ .string = "e4" }, .is_error = true } },
        .{ .tool_result = .{ .tool_use_id = "c5", .content = .{ .string = "e5" }, .is_error = true } },
        .{ .tool_result = .{ .tool_use_id = "c6", .content = .{ .string = "e6" }, .is_error = true } },
        .{ .tool_result = .{ .tool_use_id = "c7", .content = .{ .string = "ok" } } },
    };
    const input = [_]Message{
        .{ .role = .user, .blocks = &.{textBlock("hi")} },
        .{ .role = .assistant, .blocks = &calls },
        .{ .role = .user, .blocks = &results },
    };

    const got = try normalize(a, &input, "p");
    const got_calls = got[1].blocks;
    try std.testing.expectEqualStrings("functions_my_tool_vme3lz", got_calls[0].tool_use.name);
    try std.testing.expectEqualStrings("a_b_00214k", got_calls[1].tool_use.name);
    try std.testing.expectEqualStrings("a_b_0020rn", got_calls[2].tool_use.name);
    try std.testing.expect(isValidWireToolName(got_calls[3].tool_use.name));
    try std.testing.expectEqual(@as(usize, 64), got_calls[4].tool_use.name.len);
    try std.testing.expect(isValidWireToolName(got_calls[4].tool_use.name));
    try std.testing.expectEqualStrings("tool_name_missing", got_calls[5].tool_use.name);
    try std.testing.expectEqualStrings("mcp__my-server__my_tool", got_calls[6].tool_use.name);

    // Input history is never mutated (transcript/frames keep original names).
    try std.testing.expectEqualStrings("functions.my tool", input[1].blocks[0].tool_use.name);
    try std.testing.expectEqualStrings("工具🚀", input[1].blocks[3].tool_use.name);

    // Normalizing again (as compaction does) is idempotent.
    const again = try normalize(a, got, "p");
    for (got_calls, again[1].blocks) |first, second| {
        try std.testing.expectEqualStrings(first.tool_use.name, second.tool_use.name);
    }

    // Reserved declared tool names keep their exact wire name even when an earlier
    // invalid call would hash to the same string.
    const declared = [_]types.ToolSpec{
        .{ .name = "functions_my_tool_vme3lz", .description = "real", .input_schema = json.emptyObject() },
    };
    const collision_input = [_]Message{
        .{ .role = .user, .blocks = &.{textBlock("hi")} },
        .{ .role = .assistant, .blocks = &.{
            .{ .tool_use = .{ .id = "c1", .name = "functions.my tool", .input = json.emptyObject() } },
            .{ .tool_use = .{ .id = "c2", .name = "functions_my_tool_vme3lz", .input = json.emptyObject() } },
        } },
        .{ .role = .user, .blocks = &.{
            .{ .tool_result = .{ .tool_use_id = "c1", .content = .{ .string = "err" }, .is_error = true } },
            .{ .tool_result = .{ .tool_use_id = "c2", .content = .{ .string = "ok" } } },
        } },
    };
    const reserved_got = try normalizeWithTools(a, &collision_input, "p", &declared);
    try std.testing.expectEqualStrings("functions_my_tool_vme3lz1", reserved_got[1].blocks[0].tool_use.name);
    try std.testing.expectEqualStrings("functions_my_tool_vme3lz", reserved_got[1].blocks[1].tool_use.name);
}
