//! The lines of a session file. The format is QC's (`protocol/transcript/`),
//! plus `_qz_` fields for what providers need to see again. One message can
//! take several lines: one per block of an answer, one per tool result.

const std = @import("std");
const image_mod = @import("../base/image.zig");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const time = @import("../base/time.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;
const Uuid = c.Uuid;

pub const max_line_bytes = 32 << 20;

/// What every message line repeats.
pub const Header = struct {
    session_id: []const u8,
    cwd: []const u8,
    version: []const u8,
    git_branch: ?[]const u8 = null,
    /// Set for the transcript of a child agent.
    agent_id: ?[]const u8 = null,
    /// How messages with other ids are called in the file.
    names: []const Name = &.{},

    /// `u` as it is in the file.
    pub fn nameOf(h: *const Header, a: Allocator, u: Uuid) Allocator.Error![]const u8 {
        for (h.names) |*n| if (std.mem.eql(u8, &n.uuid, &u)) return n.text;
        return a.dupe(u8, &u);
    }
};

/// QC and its hosts also use ids that are not UUIDs, such as `usr:<uuid>`.
/// Here they have a UUID that depends on nothing else.
pub const Name = struct { uuid: Uuid, text: []const u8 };

/// null when there is no id.
pub fn toUuid(s: ?[]const u8) ?Uuid {
    const text = s orelse return null;
    if (text.len == 0) return null;
    if (ids.isUuid(text)) return text[0..36].*;
    var b: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &b, .{});
    var out: Uuid = undefined;
    _ = std.fmt.bufPrint(&out, "{x}-{x}-{x}-{x}-{x}", .{ b[0..4], b[4..6], b[6..8], b[8..10], b[10..16] }) catch unreachable; // exactly 36 bytes
    return out;
}

/// Appends the lines of `e` to `out`. The last line has the uuid of the entry.
pub fn encode(a: Allocator, h: Header, e: c.Entry, forked_from: ?struct { session_id: []const u8, uuid: Uuid }, out: *std.ArrayList(u8)) Allocator.Error!void {
    const m = e.message;
    if (e.meta.kind == .compact_boundary) {
        var v = try json.object(a, .{ .type = "system", .subtype = "compact_boundary", .content = "Conversation compacted", .level = "info", .compactMetadata = e.meta.boundary });
        return line(a, h, e, &v, e.uuid, e.parent, out);
    }
    // Only tool results and answers are split.
    const split = m.blocks.len > 1 and (m.role == .assistant or allResults(m.blocks));
    const count = if (split) m.blocks.len else 1;
    var parent = e.parent;
    for (0..count) |i| {
        const last = i + 1 == count;
        const uuid = if (last) e.uuid else ids.derive(e.uuid, @intCast(i));
        const blocks = if (split) m.blocks[i .. i + 1] else m.blocks;
        var content = json.emptyArray(a);
        for (blocks) |b| try json.push(&content, try encodeBlock(a, b));
        var message = if (m.role == .user) try json.object(a, .{ .role = "user", .content = content }) else try json.object(a, .{
            .id = e.meta.message_id orelse "",
            .type = "message",
            .role = "assistant",
            .model = e.meta.model orelse "",
            .content = content,
        });
        if (m.role == .assistant) {
            // The last block knows how the answer ended.
            try json.put(a, &message, "stop_reason", if (last and e.meta.stop_reason != null) .{ .string = @tagName(e.meta.stop_reason.?) } else .null);
            try json.put(a, &message, "stop_sequence", .null);
            if (last) if (e.meta.usage) |u| try json.put(a, &message, "usage", try json.object(a, .{
                .input_tokens = u.input,
                .output_tokens = u.output,
                .cache_read_input_tokens = u.cache_read,
                .cache_creation_input_tokens = u.cache_write,
            }));
        }
        var v = try json.object(a, .{ .type = @as([]const u8, @tagName(m.role)), .message = message });
        if (e.meta.request_id) |id| if (m.role == .assistant) try json.put(a, &v, "requestId", .{ .string = id });
        if (m.provider) |id| if (id.len > 0) {
            try json.put(a, &v, "modelSource", .{ .string = "custom" });
            try json.put(a, &v, "customProviderId", .{ .string = id });
        };
        if (e.meta.synthetic) try json.put(a, &v, "isMeta", .{ .bool = true });
        if (e.meta.kind == .compact_summary) {
            try json.put(a, &v, "isCompactSummary", .{ .bool = true });
            try json.put(a, &v, "isVisibleInTranscriptOnly", .{ .bool = true });
        }
        if (blocks.len > 0 and blocks[0] == .tool_result) {
            if (e.parent) |p| try json.put(a, &v, "sourceToolAssistantUUID", .{ .string = try h.nameOf(a, p) });
            if (i < e.meta.structured.len) if (e.meta.structured[i]) |s| try json.put(a, &v, "toolUseResult", s);
        }
        if (forked_from) |f| try json.put(a, &v, "forkedFrom", try json.object(a, .{ .sessionId = f.session_id, .messageUuid = try h.nameOf(a, f.uuid) }));
        try line(a, h, e, &v, uuid, parent, out);
        parent = uuid;
    }
}

pub fn allResults(blocks: []const types.Block) bool {
    for (blocks) |b| if (b != .tool_result) return false;
    return true;
}

fn line(a: Allocator, h: Header, e: c.Entry, v: *Value, uuid: Uuid, parent: ?Uuid, out: *std.ArrayList(u8)) Allocator.Error!void {
    try json.put(a, v, "uuid", .{ .string = try h.nameOf(a, uuid) });
    try json.put(a, v, "parentUuid", if (parent) |p| .{ .string = try h.nameOf(a, p) } else .null);
    if (e.meta.kind == .compact_boundary) if (e.meta.boundary) |b| if (json.get(b, "logicalParentUuid")) |p| try json.put(a, v, "logicalParentUuid", p);
    try json.put(a, v, "timestamp", .{ .string = try time.iso(a, e.timestamp_ms) });
    try json.put(a, v, "isSidechain", .{ .bool = h.agent_id != null });
    if (h.agent_id) |id| try json.put(a, v, "agentId", .{ .string = id });
    try json.put(a, v, "cwd", .{ .string = h.cwd });
    try json.put(a, v, "sessionId", .{ .string = h.session_id });
    try json.put(a, v, "userType", .{ .string = "external" });
    try json.put(a, v, "entrypoint", .{ .string = "cli" });
    try json.put(a, v, "version", .{ .string = h.version });
    if (h.git_branch) |b| try json.put(a, v, "gitBranch", .{ .string = b });
    try record(a, v.*, out);
}

/// Appends any record as one line.
pub fn record(a: Allocator, v: Value, out: *std.ArrayList(u8)) Allocator.Error!void {
    try out.appendSlice(a, try json.stringifyOpts(a, v, .{ .sort_keys = false }));
    try out.append(a, '\n');
}

fn encodeBlock(a: Allocator, b: types.Block) Allocator.Error!Value {
    return switch (b) {
        .text => |t| json.object(a, .{ .type = "text", .text = t.text }),
        .image => |img| img.toJson(a),
        .thinking => |t| json.object(a, .{ .type = "thinking", .thinking = t.text, .signature = t.signature, ._qz_replay = t.replay }),
        .redacted_thinking => |t| json.object(a, .{ .type = "redacted_thinking", .data = t.data, ._qz_replay = t.replay }),
        .tool_use => |t| json.object(a, .{ .type = "tool_use", .id = t.id, .name = t.name, .input = t.input, ._qz_raw_input = t.raw_input, ._qz_replay = t.replay }),
        .tool_result => |t| json.object(a, .{ .type = "tool_result", .tool_use_id = t.tool_use_id, .content = t.content, .is_error = @as(?bool, if (t.is_error) true else null) }),
    };
}

fn optional(v: Value, key: []const u8) ?[]const u8 {
    return json.asStr(json.get(v, key) orelse return null);
}

/// null for blocks this program does not know.
fn decodeBlock(v: Value) ?types.Block {
    const Kind = enum { text, image, thinking, redacted_thinking, tool_use, tool_result };
    const replay = json.get(v, "_qz_replay");
    return switch (std.meta.stringToEnum(Kind, json.str(v, "type")) orelse return null) {
        .text => .{ .text = .{ .text = json.str(v, "text") } },
        .image => blk: {
            const source = json.get(v, "source") orelse return null;
            const kind = json.str(source, "type");
            if (std.mem.eql(u8, kind, "base64")) {
                const raw_media = optional(source, "media_type") orelse optional(source, "mediaType") orelse return null;
                const data = optional(source, "data") orelse return null;
                if (raw_media.len == 0 or data.len == 0) return null;
                const media = image_mod.canonicalMediaType(raw_media) orelse raw_media;
                break :blk .{ .image = .{ .base64 = .{ .media_type = media, .data = data } } };
            }
            if (std.mem.eql(u8, kind, "url")) {
                const url = optional(source, "url") orelse return null;
                if (url.len == 0) return null;
                break :blk .{ .image = .{ .url = url } };
            }
            return null;
        },
        .thinking => .{ .thinking = .{ .text = json.str(v, "thinking"), .signature = optional(v, "signature"), .replay = replay } },
        .redacted_thinking => .{ .redacted_thinking = .{ .data = json.str(v, "data"), .replay = replay } },
        .tool_use => blk: {
            const input = json.get(v, "input") orelse json.emptyObject();
            if (json.str(v, "id").len == 0) return null;
            break :blk .{ .tool_use = .{
                .id = json.str(v, "id"),
                .name = json.str(v, "name"),
                .input = if (input == .object) input else json.emptyObject(),
                .raw_input = optional(v, "_qz_raw_input"),
                .replay = replay,
            } };
        },
        .tool_result => blk: {
            const content = json.get(v, "content") orelse Value{ .string = "" };
            break :blk .{ .tool_result = .{
                .tool_use_id = json.str(v, "tool_use_id"),
                .content = if (content == .string or content == .array) content else .{ .string = "" },
                .is_error = json.boolean(v, "is_error"),
            } };
        },
    };
}

pub const PlanAttachment = struct {
    kind: enum { exit, active, reentry },
    plan_file_path: []const u8 = "",
};

pub const UltraEffortAttachment = enum { enter, exit };

pub const LanguageAttachment = struct {
    language: ?[]const u8 = null,
    supersedes_previous: bool = false,
};

pub const RawType = enum { user, assistant, attachment, system, progress, other };

/// Exact synthetic prompt strings matching QC `SYNTHETIC_MESSAGES`
/// (`protocol/transcript/message-utils.ts`).
pub fn isSyntheticPromptText(raw: []const u8) bool {
    const trimmed = util.trimSpace(raw);
    const messages = [_][]const u8{
        "[Request interrupted by user]",
        "[Request interrupted by user for tool use]",
        "The user doesn't want to take this action right now. STOP what you are doing and wait for the user to tell you how to proceed.",
        "The user doesn't want to proceed with this tool use. The tool use was rejected (eg. if it was a file edit, the new_string was NOT written to the file). Do not repeat this call; take a different approach, or if you cannot proceed without it, tell the user what you were trying to do and why you need it.",
        "No response requested.",
    };
    for (messages) |m| if (std.mem.eql(u8, trimmed, m)) return true;
    return false;
}

/// One line that is part of the conversation.
pub const Record = struct {
    uuid: Uuid,
    /// Original `"uuid"` string from JSONL (may be an opaque non-UUID id).
    raw_uuid: []const u8 = "",
    parent: ?Uuid,
    /// Top-level `"logicalParentUuid"` on `compact_boundary` records.
    logical_parent: ?Uuid = null,
    entry: c.Entry,
    /// Original JSONL `"type"`.
    raw_type: RawType = .other,
    /// For `type == "attachment"`, the `"attachment.type"` discriminator.
    attachment_type: ?[]const u8 = null,
    /// For `type == "user"`, the `"origin.kind"` string when present.
    origin_kind: ?[]const u8 = null,
    is_meta: bool = false,
    is_compact_summary: bool = false,
    is_tool_result_carrier: bool = false,
    is_synthetic_user_prompt: bool = false,
    /// Of an answer; its other blocks share both.
    message_id: []const u8 = "",
    request_id: []const u8 = "",
    sidechain: bool = false,
    /// True when the transcript record carries `forkedFrom`.
    forked: bool = false,
    /// Plan lifecycle attachment from a QC transcript (never re-sent to the model).
    plan_attachment: ?PlanAttachment = null,
    /// UltraCode session lifecycle attachment from a QC transcript.
    ultra_effort_attachment: ?UltraEffortAttachment = null,
    /// Reply-language preference attachment from a QC transcript.
    language_attachment: ?LanguageAttachment = null,
    /// Something of QC between two messages: only its place counts.
    link: bool = false,
};

/// null for records that hold no message. Strings point into `v`.
pub fn decode(a: Allocator, v: Value) Allocator.Error!?Record {
    const kind = json.str(v, "type");
    const raw_type: RawType = if (std.mem.eql(u8, kind, "user"))
        .user
    else if (std.mem.eql(u8, kind, "assistant"))
        .assistant
    else if (std.mem.eql(u8, kind, "attachment"))
        .attachment
    else if (std.mem.eql(u8, kind, "system"))
        .system
    else if (std.mem.eql(u8, kind, "progress"))
        .progress
    else
        .other;
    const boundary = raw_type == .system and std.mem.eql(u8, json.str(v, "subtype"), "compact_boundary");
    const assistant = raw_type == .assistant;
    // What the user wrote while an answer was on its way.
    const queued = if (raw_type == .attachment) json.get(v, "attachment") else null;
    const att_type = if (queued) |q| optional(q, "type") else null;
    const prompt = if (queued) |q| (if (att_type != null and std.mem.eql(u8, att_type.?, "queued_command")) json.get(q, "prompt") else null) else null;
    // QC shows a failed request as an answer, but never sends it.
    const problem = assistant and json.boolean(v, "isApiErrorMessage");
    const link = problem or (!boundary and !assistant and prompt == null and raw_type != .user);
    if (link and !problem and raw_type != .attachment and raw_type != .system and raw_type != .progress) return null;
    const raw_uuid = optional(v, "uuid") orelse return null;
    const uuid = toUuid(raw_uuid) orelse return null;
    const parent = toUuid(optional(v, "parentUuid"));
    const logical_parent = toUuid(optional(v, "logicalParentUuid"));
    const forked = json.get(v, "forkedFrom") != null;
    const is_meta = json.boolean(v, "isMeta");
    const is_compact_summary = json.boolean(v, "isCompactSummary");
    const origin_kind = if (raw_type == .user) blk: {
        const orig = json.get(v, "origin") orelse break :blk null;
        break :blk optional(orig, "kind");
    } else null;
    const plan_attachment: ?PlanAttachment = if (queued) |q| blk: {
        const at = att_type orelse break :blk null;
        if (std.mem.eql(u8, at, "plan_mode_exit")) break :blk .{ .kind = .exit };
        if (std.mem.eql(u8, at, "plan_mode_reentry")) break :blk .{ .kind = .reentry, .plan_file_path = json.str(q, "planFilePath") };
        if (std.mem.eql(u8, at, "plan_mode") and !json.boolean(q, "isSubAgent")) {
            break :blk .{ .kind = .active, .plan_file_path = json.str(q, "planFilePath") };
        }
        break :blk null;
    } else null;
    const ultra_effort_attachment: ?UltraEffortAttachment = if (queued != null) blk: {
        const at = att_type orelse break :blk null;
        if (std.mem.eql(u8, at, "ultra_effort_enter")) break :blk .enter;
        if (std.mem.eql(u8, at, "ultra_effort_exit")) break :blk .exit;
        break :blk null;
    } else null;
    const language_attachment: ?LanguageAttachment = if (queued) |q| blk: {
        if (!std.mem.eql(u8, json.str(q, "type"), "language")) break :blk null;
        break :blk .{
            .language = optional(q, "language"),
            .supersedes_previous = json.boolean(q, "supersedesPrevious"),
        };
    } else null;
    if (link) return .{
        .uuid = uuid,
        .raw_uuid = raw_uuid,
        .parent = parent,
        .logical_parent = logical_parent,
        .entry = .{ .uuid = uuid, .parent = parent, .timestamp_ms = 0, .message = .{ .role = .user, .blocks = &.{} } },
        .raw_type = raw_type,
        .attachment_type = att_type,
        .origin_kind = origin_kind,
        .is_meta = is_meta,
        .is_compact_summary = is_compact_summary,
        .forked = forked,
        .plan_attachment = plan_attachment,
        .ultra_effort_attachment = ultra_effort_attachment,
        .language_attachment = language_attachment,
        .link = true,
    };
    const message = json.get(v, "message") orelse .null;
    const raw_content = prompt orelse json.get(message, "content");
    var is_tool_result_carrier = false;
    var is_synthetic_user_prompt = false;
    if (raw_type == .user) {
        if (raw_content) |content| switch (content) {
            .string => |s| is_synthetic_user_prompt = isSyntheticPromptText(s),
            .array => |list| {
                if (list.items.len > 0) {
                    var all_tr = true;
                    for (list.items) |item| {
                        if (!std.mem.eql(u8, json.str(item, "type"), "tool_result")) {
                            all_tr = false;
                            break;
                        }
                    }
                    is_tool_result_carrier = all_tr;
                    if (list.items.len == 1 and std.mem.eql(u8, json.str(list.items[0], "type"), "text")) {
                        is_synthetic_user_prompt = isSyntheticPromptText(json.str(list.items[0], "text"));
                    }
                }
            },
            else => {},
        };
    }
    var blocks: std.ArrayList(types.Block) = .empty;
    if (raw_content) |content| switch (content) {
        .string => |s| try blocks.append(a, .{ .text = .{ .text = s } }),
        .array => |list| for (list.items) |x| if (x == .string) {
            try blocks.append(a, .{ .text = .{ .text = x.string } });
        } else if (decodeBlock(x)) |b| try blocks.append(a, b),
        else => {},
    };
    var meta: c.Entry.Meta = .{
        .synthetic = is_meta or (prompt != null and json.boolean(queued.?, "isMeta")),
        .forked = forked,
    };
    if (boundary) {
        meta.kind = .compact_boundary;
        meta.boundary = json.get(v, "compactMetadata");
    } else if (is_compact_summary) meta.kind = .compact_summary;
    if (assistant) {
        meta.message_id = json.str(message, "id");
        meta.request_id = optional(v, "requestId");
        meta.model = optional(message, "model");
        meta.stop_reason = std.meta.stringToEnum(types.StopReason, json.str(message, "stop_reason"));
        if (json.get(message, "usage")) |u| meta.usage = .{
            .input = @intCast(@max(json.int(u, "input_tokens"), 0)),
            .output = @intCast(@max(json.int(u, "output_tokens"), 0)),
            .cache_read = @intCast(@max(json.int(u, "cache_read_input_tokens"), 0)),
            .cache_write = @intCast(@max(json.int(u, "cache_creation_input_tokens"), 0)),
        };
    }
    if (json.get(v, "toolUseResult")) |r| {
        const list = try a.alloc(?Value, 1);
        list[0] = r;
        meta.structured = list;
    }
    return .{
        .uuid = uuid,
        .raw_uuid = raw_uuid,
        .parent = parent,
        .logical_parent = logical_parent,
        .entry = .{
            .uuid = uuid,
            .parent = parent,
            .timestamp_ms = time.parseIso(json.str(v, "timestamp")),
            .message = .{
                .role = if (assistant) .assistant else .user,
                .blocks = blocks.items,
                // Without one it was a model of a Qoder account: "" is nobody
                // here, so its signatures are not sent to anyone.
                .provider = if (assistant) optional(v, "customProviderId") orelse "" else null,
            },
            .meta = meta,
        },
        .raw_type = raw_type,
        .attachment_type = att_type,
        .origin_kind = origin_kind,
        .is_meta = is_meta,
        .is_compact_summary = is_compact_summary,
        .is_tool_result_carrier = is_tool_result_carrier,
        .is_synthetic_user_prompt = is_synthetic_user_prompt,
        .message_id = meta.message_id orelse "",
        .request_id = meta.request_id orelse "",
        .sidechain = json.boolean(v, "isSidechain"),
        .forked = forked,
    };
}

test "transcript: a round trip keeps everything a provider needs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h: Header = .{ .session_id = "S", .cwd = "/w", .version = "0.2.0", .git_branch = "main" };
    const uuid = ids.newUuid(std.testing.io);
    const parent = ids.newUuid(std.testing.io);
    const replay = try json.parse(a, "{\"encrypted_content\":\"e\"}");
    var out: std.ArrayList(u8) = .empty;
    try encode(a, h, .{ .uuid = uuid, .parent = parent, .timestamp_ms = 1767323045678, .message = .{ .role = .assistant, .blocks = &.{
        .{ .thinking = .{ .text = "hm", .signature = "sig", .replay = replay } },
        .{ .tool_use = .{ .id = "t", .name = "Read", .input = try json.parse(a, "{\"a\":1}"), .raw_input = "{a", .replay = .{ .string = "g" } } },
    }, .provider = "p" }, .meta = .{ .request_id = "r", .message_id = "m", .model = "x", .usage = .{ .input = 5, .output = 2 }, .stop_reason = .tool_use } }, null, &out);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.items, "\n"), '\n');
    const first = (try decode(a, try json.parse(a, lines.next().?))).?;
    const second = (try decode(a, try json.parse(a, lines.next().?))).?;
    try std.testing.expect(lines.next() == null);
    try std.testing.expectEqualStrings(&parent, &first.parent.?);
    try std.testing.expectEqualStrings(&first.uuid, &second.parent.?);
    try std.testing.expectEqualStrings(&uuid, &second.uuid);
    const t = first.entry.message.blocks[0].thinking;
    try std.testing.expect(std.mem.eql(u8, t.signature.?, "sig") and std.mem.eql(u8, json.str(t.replay.?, "encrypted_content"), "e"));
    const u = second.entry.message.blocks[0].tool_use;
    try std.testing.expect(std.mem.eql(u8, u.raw_input.?, "{a") and std.mem.eql(u8, u.replay.?.string, "g") and json.int(u.input, "a") == 1);
    try std.testing.expect(first.entry.meta.usage == null and second.entry.meta.usage.?.input == 5 and second.entry.meta.stop_reason == .tool_use);
    try std.testing.expectEqual(1767323045678, second.entry.timestamp_ms);
    for ([_]Record{ first, second }) |r| try std.testing.expectEqualStrings("p", r.entry.message.provider.?);

    out = .empty;
    try encode(a, h, .{ .uuid = uuid, .parent = parent, .timestamp_ms = 0, .message = .{ .role = .user, .blocks = &.{
        .{ .tool_result = .{ .tool_use_id = "1", .content = .{ .string = "x" } } },
        .{ .tool_result = .{ .tool_use_id = "2", .content = .{ .string = "y" }, .is_error = true } },
    } }, .meta = .{ .structured = &.{ replay, null } } }, null, &out);
    try std.testing.expectEqual(2, std.mem.count(u8, out.items, "\n"));
    try std.testing.expectEqual(2, std.mem.count(u8, out.items, "sourceToolAssistantUUID"));
    try std.testing.expectEqual(1, std.mem.count(u8, out.items, "\"toolUseResult\":{\"encrypted_content\""));

    // User image blocks survive a transcript round trip.
    out = .empty;
    try encode(a, h, .{ .uuid = uuid, .parent = parent, .timestamp_ms = 1, .message = .{ .role = .user, .blocks = &.{
        .{ .text = .{ .text = "see" } },
        .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "iVBORw0KGgo=" } } },
        .{ .image = .{ .url = "https://example.com/a.png" } },
    } } }, null, &out);
    const img_rec = (try decode(a, try json.parse(a, std.mem.trimEnd(u8, out.items, "\n")))).?;
    try std.testing.expectEqual(3, img_rec.entry.message.blocks.len);
    try std.testing.expectEqualStrings("image/png", img_rec.entry.message.blocks[1].image.base64.media_type);
    try std.testing.expectEqualStrings("iVBORw0KGgo=", img_rec.entry.message.blocks[1].image.base64.data);
    try std.testing.expectEqualStrings("https://example.com/a.png", img_rec.entry.message.blocks[2].image.url);

    // Non-canonical image/jpg media_type is normalized to image/jpeg on decode.
    const jpg_line = try json.parse(a, "{\"type\":\"user\",\"uuid\":\"11111111-1111-1111-1111-111111111111\",\"parentUuid\":null,\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"mediaType\":\"IMAGE/JPG\",\"data\":\"/9j/4A==\"}}]}}");
    const jpg_rec = (try decode(a, jpg_line)).?;
    try std.testing.expectEqualStrings("image/jpeg", jpg_rec.entry.message.blocks[0].image.base64.media_type);
}

test "fuzz transcript" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, s: *std.testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var buf: [1024]u8 = undefined;
            const v = json.parseOrNull(arena.allocator(), buf[0..s.slice(&buf)]) orelse return;
            _ = try decode(arena.allocator(), v);
        }
    }.one, .{ .corpus = &.{"{\"type\":\"assistant\",\"uuid\":\"11111111-2222-4333-8444-555555555555\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"a\",\"input\":1}],\"usage\":{\"input_tokens\":-1}}}"} });
}
