//! Recovers Anthropic Messages requests when a provider rejects historical
//! thinking or redacted_thinking signatures (HTTP 400 or stream
//! `invalid_request_error`), remembering committed removals per
//! `(session_id, model.key)` in memory guarded by SHA-256 prefix digests.
//! Follows QC `provider/impl/messagesThinkingRecovery.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const types = @import("types.zig");
const messages_wire = @import("wire/messages.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

const max_scopes: usize = 256;
const max_strips_per_scope: usize = 32;
const max_partial_retries: u8 = 2;

pub const Reason = enum { integrity, binding, signature };

pub const ErrorInfo = struct {
    kind: types.ErrorKind,
    status: ?u16 = null,
    code: ?[]const u8 = null,
    /// Raw HTTP response body or SSE error frame JSON, if present.
    body: ?[]const u8 = null,
    /// Fallback error text when `body` is absent.
    message: []const u8 = "",
    /// `anthropic-thinking-prefix-mismatch` header from HTTP 400.
    thinking_prefix_mismatch: ?[]const u8 = null,
};

pub const Rejection = struct {
    reason: Reason,
    location: ?[]const u8 = null,
    requires_target: bool = false,
};

/// [start, end) counted over all thinking/redacted_thinking blocks in the
/// unfiltered `original` prompt (including unsigned/empty ones), guarded by
/// the SHA-256 prefix digest at `message_count`.
pub const Strip = struct {
    start: usize,
    end: usize,
    message_count: usize,
    digest: [32]u8,
};

/// Per-`CustomProvider` in-memory LRU cache of committed thinking strips.
/// Thread-safe: concurrent worker threads (main, subagents, compaction) share
/// one `CustomProvider`.
pub const Cache = struct {
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    clock: u64 = 0,
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        key: []u8,
        last_used: u64,
        strips: std.ArrayList(Strip) = .empty,
    };

    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *Cache) void {
        for (c.entries.items) |*e| {
            c.gpa.free(e.key);
            e.strips.deinit(c.gpa);
        }
        c.entries.deinit(c.gpa);
    }

    /// Returns a snapshot of strips for `key` with `message_count <= limit`.
    pub fn snapshot(c: *Cache, io: Io, arena: Allocator, key: []const u8, limit: usize) Allocator.Error![]const Strip {
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        const entry = c.find(key) orelse return &.{};
        c.clock +|= 1;
        entry.last_used = c.clock;
        var out: std.ArrayList(Strip) = .empty;
        for (entry.strips.items) |s| {
            if (s.message_count <= limit) try out.append(arena, s);
        }
        return out.items;
    }

    /// Commits one strip under `key`, evicting the least-recently-used scope
    /// when `max_scopes` is reached and keeping the latest `max_strips_per_scope`.
    pub fn commit(c: *Cache, io: Io, key: []const u8, strip: Strip) Allocator.Error!void {
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        c.clock +|= 1;
        if (c.find(key)) |entry| {
            entry.last_used = c.clock;
            if (entry.strips.items.len >= max_strips_per_scope) {
                const drop = entry.strips.items.len - max_strips_per_scope + 1;
                std.mem.copyForwards(Strip, entry.strips.items[0 .. entry.strips.items.len - drop], entry.strips.items[drop..]);
                entry.strips.items.len -= drop;
            }
            try entry.strips.append(c.gpa, strip);
            return;
        }
        const owned = try c.gpa.dupe(u8, key);
        errdefer c.gpa.free(owned);
        var strips: std.ArrayList(Strip) = .empty;
        errdefer strips.deinit(c.gpa);
        try strips.append(c.gpa, strip);
        if (c.entries.items.len < max_scopes) {
            try c.entries.ensureUnusedCapacity(c.gpa, 1);
        } else {
            var victim: usize = 0;
            for (c.entries.items, 0..) |e, i| {
                if (e.last_used < c.entries.items[victim].last_used) victim = i;
            }
            c.gpa.free(c.entries.items[victim].key);
            c.entries.items[victim].strips.deinit(c.gpa);
            _ = c.entries.swapRemove(victim);
        }
        c.entries.appendAssumeCapacity(.{ .key = owned, .last_used = c.clock, .strips = strips });
    }

    fn find(c: *Cache, key: []const u8) ?*Entry {
        for (c.entries.items) |*e| {
            if (std.mem.eql(u8, e.key, key)) return e;
        }
        return null;
    }
};

pub const RecoveryStep = struct {
    messages: []const types.Message,
    partial: bool,
    reason: Reason,
    count: usize,
};

/// Recovery state for one logical Anthropic Messages inference call.
pub const Session = struct {
    cache: *Cache,
    io: Io,
    scope_key: ?[]const u8,
    original: types.Request,
    removed: std.AutoHashMapUnmanaged(usize, void) = .empty,
    pending: ?Strip = null,
    partial_retries: u8 = 0,
    initial_messages: []const types.Message,

    pub fn begin(
        cache: *Cache,
        io: Io,
        arena: Allocator,
        sel: types.Selection,
        req: types.Request,
    ) Allocator.Error!Session {
        const scope_key = if (req.session_id.len > 0)
            try formatScopeKey(arena, req.session_id, sel.model.key)
        else
            null;
        var s: Session = .{
            .cache = cache,
            .io = io,
            .scope_key = scope_key,
            .original = req,
            .initial_messages = req.messages,
        };
        if (scope_key) |key| {
            const strips = try cache.snapshot(io, arena, key, req.messages.len);
            if (strips.len > 0) {
                var boundaries: std.AutoHashMapUnmanaged(usize, [32]u8) = .empty;
                for (strips) |st| try boundaries.put(arena, st.message_count, undefined);
                try computePrefixDigests(arena, req, &boundaries);
                for (strips) |st| {
                    const got = boundaries.get(st.message_count) orelse continue;
                    if (!std.mem.eql(u8, &got, &st.digest)) continue;
                    for (st.start..st.end) |idx| try s.removed.put(arena, idx, {});
                }
            }
        }
        if (s.removed.count() > 0) {
            s.initial_messages = try filterBySet(arena, req.messages, &s.removed);
        }
        return s;
    }

    pub fn recover(
        s: *Session,
        arena: Allocator,
        sel: types.Selection,
        current_req: types.Request,
        info: ErrorInfo,
    ) Allocator.Error!?RecoveryStep {
        const rej = try thinkingRejection(arena, info) orelse return null;
        const target: ?usize = if (rej.reason != .integrity and rej.location != null and s.partial_retries < max_partial_retries)
            try messages_wire.findRejectedThinkingIndex(arena, sel, current_req, rej.location.?)
        else
            null;
        if (rej.requires_target and target == null) return null;

        var next_removed = try s.removed.clone(arena);
        var start: ?usize = if (target == null) 0 else null;
        var emitted: usize = 0;
        var count: usize = 0;
        var end: usize = 0;
        var think_index: usize = 0;
        var changed = false;

        var out_msgs = try arena.alloc(types.Message, s.original.messages.len);
        for (s.original.messages, 0..) |m, mi| {
            if (m.role != .assistant) {
                out_msgs[mi] = m;
                continue;
            }
            var kept: std.ArrayList(types.Block) = .empty;
            for (m.blocks) |b| {
                if (b != .thinking and b != .redacted_thinking) {
                    try kept.append(arena, b);
                    continue;
                }
                const idx = think_index;
                think_index += 1;
                end = idx + 1;
                if (s.removed.contains(idx)) continue;
                const sent = messages_wire.hasThinkingPayload(b);
                if (sent) {
                    if (target != null and emitted == target.?) start = idx;
                    emitted += 1;
                }
                if (start == null) {
                    try kept.append(arena, b);
                    continue;
                }
                try next_removed.put(arena, idx, {});
                if (sent) count += 1;
            }
            if (kept.items.len == m.blocks.len) {
                out_msgs[mi] = m;
            } else {
                changed = true;
                var copy = m;
                copy.blocks = kept.items;
                out_msgs[mi] = copy;
            }
        }

        if (count == 0 or start == null) return null;
        s.removed = next_removed;
        if (s.scope_key != null) {
            const digest = if (s.pending) |p| p.digest else try fullDigest(arena, s.original);
            s.pending = .{
                .start = start.?,
                .end = end,
                .message_count = s.original.messages.len,
                .digest = digest,
            };
        }
        if (target != null) s.partial_retries += 1;
        return .{
            .messages = if (changed) out_msgs else s.original.messages,
            .partial = target != null,
            .reason = rej.reason,
            .count = count,
        };
    }

    pub fn commit(s: *Session) Allocator.Error!void {
        const key = s.scope_key orelse return;
        const pending = s.pending orelse return;
        try s.cache.commit(s.io, key, pending);
    }
};

fn formatScopeKey(arena: Allocator, session_id: []const u8, model_key: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{d}:{s}:{s}", .{ session_id.len, session_id, model_key });
}

fn filterBySet(
    arena: Allocator,
    messages: []const types.Message,
    removed: *const std.AutoHashMapUnmanaged(usize, void),
) Allocator.Error![]const types.Message {
    var changed = false;
    var think_index: usize = 0;
    var out = try arena.alloc(types.Message, messages.len);
    for (messages, 0..) |m, mi| {
        if (m.role != .assistant) {
            out[mi] = m;
            continue;
        }
        var kept: std.ArrayList(types.Block) = .empty;
        for (m.blocks) |b| {
            if (b != .thinking and b != .redacted_thinking) {
                try kept.append(arena, b);
                continue;
            }
            const idx = think_index;
            think_index += 1;
            if (!removed.contains(idx)) try kept.append(arena, b);
        }
        if (kept.items.len == m.blocks.len) {
            out[mi] = m;
        } else {
            changed = true;
            var copy = m;
            copy.blocks = kept.items;
            out[mi] = copy;
        }
    }
    return if (changed) out else messages;
}

// ---- error classification ---------------------------------------------------

/// Classifies an Anthropic Messages failure as a thinking-signature rejection.
/// Mirrors QC `thinkingRejection` + `rejectionReason`.
pub fn thinkingRejection(arena: Allocator, info: ErrorInfo) Allocator.Error!?Rejection {
    if (info.kind != .invalid_request) return null;
    const stream_error = info.status == null and info.code != null and std.mem.eql(u8, info.code.?, "invalid_request_error");
    if (info.status != 400 and !stream_error) return null;

    const structured = parseStructuredMessage(arena, info.body);
    const raw = util.trimSpace(structured orelse (info.body orelse info.message));
    if (raw.len == 0) return null;

    // Plain-text responses must be single-line and never JSON/HTML/quoted JSON.
    if (structured == null) {
        if (raw[0] == '[' or raw[0] == '"' or raw[0] == '<') return null;
        if (std.mem.findAny(u8, raw, "\r\n{}") != null) return null;
    }

    var pos_coord: ?[]const u8 = null;
    var after_pos = raw;
    if (std.mem.findScalar(u8, raw, ':')) |colon| {
        const prefix = raw[0..colon];
        if (messages_wire.parseMessagesContentCoord(prefix) != null) {
            pos_coord = prefix;
            after_pos = std.mem.trimStart(u8, raw[colon + 1 ..], " \t\r\n\x0b\x0c");
        }
    }

    const message = try stripQuotes(arena, after_pos);
    if (structured == null and !matchesPlainTextPrefix(message)) return null;

    const header: ?[]const u8 = if (info.thinking_prefix_mismatch) |h| (if (h.len > 0) h else null) else null;
    const location: ?[]const u8 = header orelse if (structured != null and pos_coord != null)
        try std.fmt.allocPrint(arena, "block={s}", .{pos_coord.?})
    else
        null;

    if (rejectionReason(message)) |reason| {
        return .{ .reason = reason, .location = location };
    }
    // Short binding message without block type requires a mismatch header and
    // a uniquely resolvable target block.
    if (header != null and isShortBindingMessage(message)) {
        return .{ .reason = .binding, .location = header, .requires_target = true };
    }
    return null;
}

fn parseStructuredMessage(arena: Allocator, body: ?[]const u8) ?[]const u8 {
    const text = body orelse return null;
    if (text.len == 0) return null;
    const parsed = json.parseOrNull(arena, text) orelse return null;
    if (parsed != .object) return null;
    const inner = json.get(parsed, "error") orelse .null;
    const envelope = if (inner == .object) inner else parsed;
    if (json.get(envelope, "message")) |m| {
        if (json.asStr(m)) |s| return s;
    }
    if (json.get(parsed, "message")) |m| {
        if (json.asStr(m)) |s| return s;
    }
    return null;
}

fn stripQuotes(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, s.len);
    for (s) |ch| {
        if (ch == '`' or ch == '\'' or ch == '"') continue;
        out.appendAssumeCapacity(ch);
    }
    return out.items;
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn startsWithWordIgnoreCase(haystack: []const u8, word: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(haystack, word)) return false;
    return haystack.len == word.len or !isWordChar(haystack[word.len]);
}

/// Mirrors `/^(?:invalid (?:signature|data) in |(?:the )?(?:redacted_)?thinking\b|the block )/i`.
fn matchesPlainTextPrefix(message: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(message, "invalid signature in ")) return true;
    if (std.ascii.startsWithIgnoreCase(message, "invalid data in ")) return true;
    if (std.ascii.startsWithIgnoreCase(message, "the block ")) return true;
    var rest = message;
    if (std.ascii.startsWithIgnoreCase(rest, "the ")) rest = rest["the ".len..];
    if (std.ascii.startsWithIgnoreCase(rest, "redacted_")) rest = rest["redacted_".len..];
    return startsWithWordIgnoreCase(rest, "thinking");
}

/// Mirrors QC `rejectionReason`.
fn rejectionReason(message: []const u8) ?Reason {
    if (isIntegrityMessage(message)) return .integrity;
    if (std.ascii.findIgnoreCase(message, "thinking block") != null and
        (std.ascii.findIgnoreCase(message, "bound to a different conversation") != null or
            std.ascii.findIgnoreCase(message, "not created in this conversation") != null))
    {
        return .binding;
    }
    if (std.ascii.findIgnoreCase(message, "invalid signature in thinking block") != null or
        std.ascii.findIgnoreCase(message, "invalid data in redacted_thinking block") != null)
    {
        return .signature;
    }
    return null;
}

/// Mirrors `/\b(?:redacted_)?thinking blocks?(?: in the (?:latest|last) assistant message)? cannot be modified\b/i`.
fn isIntegrityMessage(message: []const u8) bool {
    const needle = "thinking block";
    var pos: usize = 0;
    while (pos < message.len) {
        const rel = std.ascii.findIgnoreCase(message[pos..], needle) orelse return false;
        const start = pos + rel;
        pos = start + 1;

        // Left boundary: either `\bthinking block` or `\bredacted_thinking block`.
        const left_ok = if (start == 0 or !isWordChar(message[start - 1]))
            true
        else if (start >= "redacted_".len and std.ascii.eqlIgnoreCase(message[start - "redacted_".len .. start], "redacted_"))
            (start == "redacted_".len or !isWordChar(message[start - "redacted_".len - 1]))
        else
            false;
        if (!left_ok) continue;

        var rest = message[start + needle.len ..];
        if (rest.len > 0 and (rest[0] == 's' or rest[0] == 'S')) rest = rest[1..];
        if (std.ascii.startsWithIgnoreCase(rest, " in the latest assistant message")) {
            rest = rest[" in the latest assistant message".len..];
        } else if (std.ascii.startsWithIgnoreCase(rest, " in the last assistant message")) {
            rest = rest[" in the last assistant message".len..];
        }
        if (startsWithWordIgnoreCase(rest, " cannot be modified")) return true;
    }
    return false;
}

/// Mirrors `/^the block (?:is bound to a different conversation|was not created in this conversation)\.?$/i`.
fn isShortBindingMessage(message: []const u8) bool {
    const body = if (message.len > 0 and message[message.len - 1] == '.') message[0 .. message.len - 1] else message;
    return std.ascii.eqlIgnoreCase(body, "the block is bound to a different conversation") or
        std.ascii.eqlIgnoreCase(body, "the block was not created in this conversation");
}

// ---- prefix digests ---------------------------------------------------------

fn fullDigest(arena: Allocator, req: types.Request) Allocator.Error![32]u8 {
    var boundaries: std.AutoHashMapUnmanaged(usize, [32]u8) = .empty;
    try boundaries.put(arena, req.messages.len, undefined);
    try computePrefixDigests(arena, req, &boundaries);
    return boundaries.get(req.messages.len).?;
}

fn computePrefixDigests(
    arena: Allocator,
    req: types.Request,
    boundaries: *std.AutoHashMapUnmanaged(usize, [32]u8),
) Allocator.Error!void {
    var h: Sha256 = .init(.{});

    // System blocks (stable text only; cache markers ignored).
    hashU64(&h, req.system.len);
    for (req.system) |b| try hashBlock(arena, &h, b);

    // Tool declarations (name, description, canonical schema JSON).
    hashU64(&h, req.tools.len);
    for (req.tools) |t| {
        hashBytes(&h, t.name);
        hashBytes(&h, t.description);
        hashBytes(&h, try json.stringify(arena, t.input_schema));
    }

    var remaining = boundaries.count();
    if (boundaries.getPtr(0)) |slot| {
        var snap = h;
        snap.final(slot);
        remaining -= 1;
        if (remaining == 0) return;
    }

    for (req.messages, 0..) |m, i| {
        hashU8(&h, @intFromEnum(m.role));
        hashU64(&h, m.blocks.len);
        for (m.blocks) |b| try hashBlock(arena, &h, b);
        if (boundaries.getPtr(i + 1)) |slot| {
            var snap = h;
            snap.final(slot);
            remaining -= 1;
            if (remaining == 0) return;
        }
    }
}

fn hashBlock(arena: Allocator, h: *Sha256, b: types.Block) Allocator.Error!void {
    hashU8(h, @intFromEnum(b));
    switch (b) {
        .text => |t| hashBytes(h, t.text),
        .thinking => |t| {
            hashBytes(h, t.text);
            hashOptBytes(h, t.signature);
        },
        .redacted_thinking => |t| hashBytes(h, t.data),
        .image => |img| switch (img) {
            .url => |u| {
                hashU8(h, 0);
                hashBytes(h, u);
            },
            .base64 => |x| {
                hashU8(h, 1);
                hashBytes(h, x.media_type);
                var d: [32]u8 = undefined;
                Sha256.hash(x.data, &d, .{});
                h.update(&d);
            },
        },
        .tool_use => |t| {
            hashBytes(h, t.id);
            hashBytes(h, t.name);
            hashOptBytes(h, t.raw_input);
            hashBytes(h, try json.stringify(arena, t.input));
        },
        .tool_result => |r| {
            hashBytes(h, r.tool_use_id);
            hashU8(h, @intFromBool(r.is_error));
            try hashToolResultContent(arena, h, r.content);
        },
    }
}

fn hashToolResultContent(arena: Allocator, h: *Sha256, v: json.Value) Allocator.Error!void {
    switch (v) {
        .string => |s| {
            hashU8(h, 1);
            hashBytes(h, s);
        },
        .array => |xs| {
            hashU8(h, 2);
            hashU64(h, xs.items.len);
            for (xs.items) |item| {
                if (types.isImage(item)) {
                    hashU8(h, 1);
                    const src = json.get(item, "source") orelse .null;
                    const kind = json.str(src, "type");
                    hashBytes(h, kind);
                    if (std.mem.eql(u8, kind, "url")) {
                        hashBytes(h, json.str(src, "url"));
                    } else {
                        hashBytes(h, json.str(src, "media_type"));
                        var d: [32]u8 = undefined;
                        Sha256.hash(json.str(src, "data"), &d, .{});
                        h.update(&d);
                    }
                } else {
                    hashU8(h, 0);
                    hashBytes(h, try json.stringify(arena, item));
                }
            }
        },
        else => {
            hashU8(h, 0);
            hashBytes(h, try json.stringify(arena, v));
        },
    }
}

fn hashU8(h: *Sha256, x: u8) void {
    h.update(&.{x});
}

fn hashU64(h: *Sha256, x: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, x, .little);
    h.update(&buf);
}

fn hashBytes(h: *Sha256, s: []const u8) void {
    hashU64(h, s.len);
    h.update(s);
}

fn hashOptBytes(h: *Sha256, s: ?[]const u8) void {
    if (s) |x| {
        hashU8(h, 1);
        hashBytes(h, x);
    } else {
        hashU8(h, 0);
    }
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;
const common = @import("wire/common.zig");

test "thinking recovery: classifies recognised errors and ignores unrelated 400s" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Structured HTTP 400 with position prefix and backticks.
    const r1 = (try thinkingRejection(a, .{
        .kind = .invalid_request,
        .status = 400,
        .body = "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"messages.43.content.0: Invalid `signature` in `thinking` block. The block is bound to a different conversation.\"}}",
    })).?;
    try testing.expectEqual(Reason.binding, r1.reason);
    try testing.expectEqualStrings("block=messages.43.content.0", r1.location.?);
    try testing.expect(!r1.requires_target);

    // Header takes precedence over body position.
    const r2 = (try thinkingRejection(a, .{
        .kind = .invalid_request,
        .status = 400,
        .body = "{\"message\":\"messages.1.content.1: Invalid signature in thinking block.\"}",
        .thinking_prefix_mismatch = "block=messages.3.content.0",
    })).?;
    try testing.expectEqual(Reason.signature, r2.reason);
    try testing.expectEqualStrings("block=messages.3.content.0", r2.location.?);

    // Integrity variants.
    for ([_][]const u8{
        "`thinking` or `redacted_thinking` blocks in the latest assistant message cannot be modified.",
        "thinking block cannot be modified",
        "redacted_thinking blocks in the last assistant message cannot be modified",
    }) |msg| {
        const body = try std.fmt.allocPrint(a, "{{\"error\":{{\"message\":\"{s}\"}}}}", .{msg});
        const r = (try thinkingRejection(a, .{ .kind = .invalid_request, .status = 400, .body = body })).?;
        try testing.expectEqual(Reason.integrity, r.reason);
    }

    // Redacted thinking signature & binding.
    for ([_][]const u8{
        "Invalid data in redacted_thinking block.",
        "The redacted_thinking block is bound to a different conversation.",
        "The thinking block was not created in this conversation.",
    }) |msg| {
        const body = try std.fmt.allocPrint(a, "{{\"error\":{{\"message\":\"{s}\"}}}}", .{msg});
        try testing.expect((try thinkingRejection(a, .{ .kind = .invalid_request, .status = 400, .body = body })) != null);
    }

    // Stream invalid_request_error without HTTP status.
    const stream_rej = (try thinkingRejection(a, .{
        .kind = .invalid_request,
        .status = null,
        .code = "invalid_request_error",
        .body = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Invalid data in redacted_thinking block\"}}",
    })).?;
    try testing.expectEqual(Reason.signature, stream_rej.reason);

    // Short binding message requires mismatch header.
    try testing.expect((try thinkingRejection(a, .{
        .kind = .invalid_request,
        .status = 400,
        .body = "{\"message\":\"messages.1.content.1: The block is bound to a different conversation.\"}",
    })) == null);
    const short_ok = (try thinkingRejection(a, .{
        .kind = .invalid_request,
        .status = 400,
        .body = "{\"message\":\"The block is bound to a different conversation.\"}",
        .thinking_prefix_mismatch = "kind=prefix; block=messages.1.content.1",
    })).?;
    try testing.expectEqual(Reason.binding, short_ok.reason);
    try testing.expect(short_ok.requires_target);

    // Plain-text valid single-line rejection (no location from body).
    const plain_ok = (try thinkingRejection(a, .{
        .kind = .invalid_request,
        .status = 400,
        .body = "messages.1.content.1: Invalid `signature` in `thinking` block",
    })).?;
    try testing.expectEqual(Reason.signature, plain_ok.reason);
    try testing.expect(plain_ok.location == null);

    // Explicit null error.message falls back to root message; empty mismatch header is ignored.
    const fallback_msg = (try thinkingRejection(a, .{
        .kind = .invalid_request,
        .status = 400,
        .body = "{\"error\":{\"message\":null},\"message\":\"messages.1.content.0: Invalid signature in thinking block\"}",
        .thinking_prefix_mismatch = "",
    })).?;
    try testing.expectEqual(Reason.signature, fallback_msg.reason);
    try testing.expectEqualStrings("block=messages.1.content.0", fallback_msg.location.?);
    try testing.expect((try thinkingRejection(a, .{
        .kind = .invalid_request,
        .status = 400,
        .body = "{\"message\":\"The block is bound to a different conversation.\"}",
        .thinking_prefix_mismatch = "",
    })) == null);

    // Negative cases: echoed debug fields, unrelated 400s, non-400 statuses, multi-line plain text.
    const negatives = [_]ErrorInfo{
        .{ .kind = .invalid_request, .status = 400, .body = "{\"error\":{\"message\":\"Invalid tool schema\"},\"details\":{\"input\":\"Invalid signature in thinking block\"}}", .thinking_prefix_mismatch = "block=messages.1.content.1" },
        .{ .kind = .invalid_request, .status = 400, .body = "{\"details\":{\"input\":\"Invalid signature in thinking block\"}}", .thinking_prefix_mismatch = "block=messages.1.content.1" },
        .{ .kind = .invalid_request, .status = 400, .body = "Invalid signature in request headers" },
        .{ .kind = .invalid_request, .status = 400, .body = "Thinking configuration cannot be modified" },
        .{ .kind = .invalid_request, .status = 400, .body = "note: Invalid signature in thinking block" },
        .{ .kind = .invalid_request, .status = 400, .body = "Invalid signature in thinking block\nextra line" },
        .{ .kind = .server, .status = 500, .body = "{\"error\":{\"message\":\"Invalid signature in thinking block\"}}" },
        .{ .kind = .invalid_request, .status = 422, .body = "{\"error\":{\"message\":\"Invalid signature in thinking block\"}}" },
        .{ .kind = .invalid_request, .status = null, .code = "other_error", .body = "{\"error\":{\"message\":\"Invalid signature in thinking block\"}}" },
    };
    for (negatives) |neg| try testing.expect((try thinkingRejection(a, neg)) == null);
}

test "thinking recovery: wire coordinates, partial retries, active tool group, and cache invalidation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var t: common.TestRequest = .{};
    t.provider.protocol = .messages;
    const sel = t.selection();

    const sigBlock = struct {
        fn make(sig: []const u8) types.Block {
            return .{ .thinking = .{ .text = "t", .signature = sig } };
        }
    }.make;

    // Messages matching QC's prefix fixture:
    // wire msg 0: user "first", "merged"
    // wire msg 1: assistant [A, invalid, redacted(opaque), text("ok"), tool_use(t)]
    // wire msg 2: user [tool_result(t)]
    // wire msg 3: assistant [C, text("later")]
    // wire msg 4: user ["next"]
    const msgs = [_]types.Message{
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "first" } }} },
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "merged" } }} },
        .{ .role = .assistant, .blocks = &.{ sigBlock("A"), .{ .text = .{ .text = "" } } } },
        .{ .role = .assistant, .blocks = &.{
            sigBlock("invalid"),
            .{ .redacted_thinking = .{ .data = "opaque" } },
            .{ .text = .{ .text = "ok" } },
            .{ .tool_use = .{ .id = "t", .name = "Read", .input = json.emptyObject() } },
        } },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .tool_use_id = "t", .content = .{ .string = "out" } } }} },
        .{ .role = .assistant, .blocks = &.{ sigBlock("C"), .{ .text = .{ .text = "later" } } } },
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "next" } }} },
    };
    const req = t.request(&msgs);

    // Targeted coordinate checks.
    try testing.expectEqual(@as(?usize, 1), try messages_wire.findRejectedThinkingIndex(a, sel, req, "kind=prefix; block=messages.1.content.1"));
    try testing.expectEqual(@as(?usize, 2), try messages_wire.findRejectedThinkingIndex(a, sel, req, "block=messages.1.content.2"));
    try testing.expectEqual(@as(?usize, null), try messages_wire.findRejectedThinkingIndex(a, sel, req, "block=messages.1.content.3"));
    try testing.expectEqual(@as(?usize, null), try messages_wire.findRejectedThinkingIndex(a, sel, req, "block=messages.99.content.0"));
    try testing.expectEqual(@as(?usize, null), try messages_wire.findRejectedThinkingIndex(a, sel, req, "block=messages.1.content.1; block=messages.1.content.2"));

    // Session recovery caches committed strip and keeps earlier 'A' + later new 'N'.
    var cache: Cache = .init(testing.allocator);
    defer cache.deinit();
    var sess = try Session.begin(&cache, testing.io, a, sel, req);
    const step = (try sess.recover(a, sel, req, .{
        .kind = .invalid_request,
        .status = 400,
        .body = "{\"error\":{\"message\":\"Invalid signature in thinking block\"}}",
        .thinking_prefix_mismatch = "kind=prefix; block=messages.1.content.1",
    })).?;
    try testing.expect(step.partial);
    try testing.expectEqual(@as(usize, 3), step.count);
    // 'A' kept, tool_use kept, 'invalid'/'opaque'/'C' removed.
    try testing.expectEqual(@as(usize, 2), step.messages[2].blocks.len);
    try testing.expectEqualStrings("A", step.messages[2].blocks[0].thinking.signature.?);
    try testing.expectEqual(@as(usize, 2), step.messages[3].blocks.len);
    try testing.expectEqualStrings("t", step.messages[3].blocks[1].tool_use.id);
    try testing.expectEqual(@as(usize, 1), step.messages[5].blocks.len);
    try sess.commit();

    // Next turn appends new thinking 'N'; cached strip keeps 'A' and 'N'.
    const next_msgs = msgs ++ [_]types.Message{
        .{ .role = .assistant, .blocks = &.{sigBlock("N")} },
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "continue" } }} },
    };
    const next_sess = try Session.begin(&cache, testing.io, a, sel, t.request(&next_msgs));
    try testing.expectEqualStrings("A", next_sess.initial_messages[2].blocks[0].thinking.signature.?);
    try testing.expectEqual(@as(usize, 2), next_sess.initial_messages[3].blocks.len);
    try testing.expectEqualStrings("N", next_sess.initial_messages[7].blocks[0].thinking.signature.?);

    // Different session_id, different model key, or edited system prompt do not get the strip.
    var other_sid = req;
    other_sid.session_id = "other";
    try testing.expectEqual(@as(usize, 4), (try Session.begin(&cache, testing.io, a, sel, other_sid)).initial_messages[3].blocks.len);

    var edited_sys = req;
    edited_sys.system = &.{.{ .text = .{ .text = "changed" } }};
    try testing.expectEqual(@as(usize, 4), (try Session.begin(&cache, testing.io, a, sel, edited_sys)).initial_messages[3].blocks.len);

    // Active tool turn expands across contiguous thinking + redacted_thinking.
    const active_msgs = [_]types.Message{
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "hi" } }} },
        .{ .role = .assistant, .blocks = &.{sigBlock("A")} },
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "run" } }} },
        .{ .role = .assistant, .blocks = &.{ sigBlock("B"), .{ .text = .{ .text = "" } } } },
        .{ .role = .assistant, .blocks = &.{
            .{ .redacted_thinking = .{ .data = "C" } },
            .{ .tool_use = .{ .id = "t", .name = "Read", .input = json.emptyObject() } },
        } },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .tool_use_id = "t", .content = .{ .string = "ok" } } }} },
    };
    try testing.expectEqual(@as(?usize, 1), try messages_wire.findRejectedThinkingIndex(a, sel, t.request(&active_msgs), "block=messages.3.content.1"));

    // Duplicate signature cannot be uniquely targeted.
    const dup_msgs = [_]types.Message{
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "hi" } }} },
        .{ .role = .assistant, .blocks = &.{ sigBlock("A"), sigBlock("B"), sigBlock("B"), .{ .text = .{ .text = "ok" } } } },
    };
    try testing.expectEqual(@as(?usize, null), try messages_wire.findRejectedThinkingIndex(a, sel, t.request(&dup_msgs), "block=messages.1.content.1"));
}
