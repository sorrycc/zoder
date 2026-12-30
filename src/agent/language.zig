//! Reply-language preference reminders (`settings.language`).
//!
//! Follows QC `attachments/models/language-attachment.ts`,
//! `attachments/generators/language-generators.ts`, `config/config.ts`
//! (`normalizeLanguage`), and `compression-v2/post-compact-finalize.ts`
//! (`getPostCompactLanguageAttachments`).

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

pub const turns_between_reminders: usize = 10;

const reminder_open = "<system-reminder>\n";
const reminder_close = "\n</system-reminder>";
const supersedes_prefix = "This reply-language preference supersedes earlier reply-language reminders.\n";
const instruction_prefix = "Always respond in ";
const instruction_mid = ". Use ";
const instruction_tail_marker = " for all explanations, comments, and communications with the user. Technical terms and code identifiers should remain in their original form.\nMaintain full orthographic correctness for ";
const instruction_end_marker = ", including all required diacritical marks, accents, and special characters. Never substitute accented characters with their ASCII equivalents (e.g., never write \"nao\" for \"não\", \"fur\" for \"für\", or \"loeschen\" for \"löschen\").";
const clear_body = "The previous reply-language preference has been cleared. Use the default reply language.";

pub const clear_reminder = reminder_open ++ clear_body ++ reminder_close ++ "\n";

pub const Parsed = struct {
    /// Unescaped language name, or null when the block clears the preference.
    language: ?[]const u8 = null,
    supersedes_previous: bool = false,
};

/// Normalizes a raw `settings.language` string, matching QC `normalizeLanguage`:
/// collapses runs of ASCII control characters (`0x00..0x1f`, `0x7f`) into a
/// single space, trims surrounding whitespace, and maps empty strings to null.
pub fn normalize(a: Allocator, raw: ?[]const u8) Allocator.Error!?[]const u8 {
    const s = raw orelse return null;
    var buf: std.ArrayList(u8) = .empty;
    var in_ctrl = false;
    for (s) |ch| {
        if (ch <= 0x1f or ch == 0x7f) {
            if (!in_ctrl) {
                try buf.append(a, ' ');
                in_ctrl = true;
            }
        } else {
            in_ctrl = false;
            try buf.append(a, ch);
        }
    }
    const trimmed = util.trimSpace(buf.items);
    if (trimmed.len == 0) return null;
    return trimmed;
}

/// Escapes `&`, `<`, and `>` for XML text content, matching QC `escapeXml`.
pub fn escapeXml(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, s.len);
    for (s) |ch| switch (ch) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        else => try out.append(a, ch),
    };
    return out.items;
}

/// Reverses `escapeXml`, matching QC `unescapeXml`.
pub fn unescapeXml(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, s.len);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            if (std.mem.startsWith(u8, s[i..], "&lt;")) {
                try out.append(a, '<');
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, s[i..], "&gt;")) {
                try out.append(a, '>');
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, s[i..], "&amp;")) {
                try out.append(a, '&');
                i += 5;
                continue;
            }
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

/// Renders a `<system-reminder>` block matching QC `LanguageAttachment.toUserMessages()`.
pub fn render(a: Allocator, language: ?[]const u8, supersedes_previous: bool) Allocator.Error![]const u8 {
    const lang = language orelse return clear_reminder;
    const escaped = try escapeXml(a, lang);
    const prefix = if (supersedes_previous) supersedes_prefix else "";
    return std.fmt.allocPrint(
        a,
        "{s}{s}Always respond in {s}. Use {s} for all explanations, comments, and communications with the user. Technical terms and code identifiers should remain in their original form.\nMaintain full orthographic correctness for {s}, including all required diacritical marks, accents, and special characters. Never substitute accented characters with their ASCII equivalents (e.g., never write \"nao\" for \"não\", \"fur\" for \"für\", or \"loeschen\" for \"löschen\").{s}\n",
        .{ reminder_open, prefix, escaped, escaped, escaped, reminder_close },
    );
}

/// True when `text` is a rendered reply-language `<system-reminder>` block.
pub fn isReminderBlock(text: []const u8) bool {
    return parseBlockBody(text) != null;
}

const RawParsed = struct {
    escaped_language: ?[]const u8 = null,
    supersedes_previous: bool = false,
};

fn parseBlockBody(text: []const u8) ?RawParsed {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, reminder_open)) return null;
    if (!std.mem.endsWith(u8, trimmed, reminder_close)) return null;
    var body = trimmed[reminder_open.len .. trimmed.len - reminder_close.len];
    if (std.mem.eql(u8, body, clear_body)) {
        return .{ .escaped_language = null, .supersedes_previous = false };
    }
    var supersedes = false;
    if (std.mem.startsWith(u8, body, supersedes_prefix)) {
        supersedes = true;
        body = body[supersedes_prefix.len..];
    }
    if (!std.mem.startsWith(u8, body, instruction_prefix)) return null;
    if (!std.mem.endsWith(u8, body, instruction_end_marker)) return null;
    const inner = body[instruction_prefix.len .. body.len - instruction_end_marker.len];
    const tail_pos = std.mem.find(u8, inner, instruction_tail_marker) orelse return null;
    const before_tail = inner[0..tail_pos];
    const after_tail = inner[tail_pos + instruction_tail_marker.len ..];
    if (after_tail.len == 0) return null;
    // `before_tail` must equal `after_tail ++ ". Use " ++ after_tail`.
    if (before_tail.len != after_tail.len * 2 + instruction_mid.len) return null;
    if (!std.mem.startsWith(u8, before_tail, after_tail)) return null;
    if (!std.mem.startsWith(u8, before_tail[after_tail.len..], instruction_mid)) return null;
    if (!std.mem.eql(u8, before_tail[after_tail.len + instruction_mid.len ..], after_tail)) return null;
    return .{ .escaped_language = after_tail, .supersedes_previous = supersedes };
}

/// Extracts the latest language reminder from a single user message, if any.
fn parseMessage(a: Allocator, m: types.Message) Allocator.Error!?Parsed {
    if (m.role != .user) return null;
    var found: ?RawParsed = null;
    for (m.blocks) |b| {
        switch (b) {
            .text => |t| {
                if (parseBlockBody(t.text)) |p| found = p;
            },
            .tool_result => |tr| {
                // `history.normalize` folds synthetic `<system-reminder>` blocks
                // following a tool result into the trailing tool_result content.
                switch (tr.content) {
                    .string => |s| {
                        if (findLastReminderInText(s)) |p| found = p;
                    },
                    .array => |arr| {
                        for (arr.items) |item| {
                            if (item == .object) {
                                if (item.object.get("text")) |tv| if (tv == .string) {
                                    if (findLastReminderInText(tv.string)) |p| found = p;
                                };
                            }
                        }
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
    const raw = found orelse return null;
    return .{
        .language = if (raw.escaped_language) |el| try unescapeXml(a, el) else null,
        .supersedes_previous = raw.supersedes_previous,
    };
}

fn findLastReminderInText(text: []const u8) ?RawParsed {
    var found: ?RawParsed = null;
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, reminder_open)) |start| {
        const end_rel = std.mem.findPos(u8, text, start + reminder_open.len, reminder_close) orelse break;
        const end = end_rel + reminder_close.len;
        if (parseBlockBody(text[start..end])) |p| found = p;
        pos = end;
    }
    return found;
}

/// True when an assistant message contains only thinking blocks, matching QC
/// `isThinkingOnlyMessage` (empty content arrays return false).
fn isThinkingOnlyAssistant(m: types.Message) bool {
    if (m.role != .assistant or m.blocks.len == 0) return false;
    for (m.blocks) |b| switch (b) {
        .thinking, .redacted_thinking => {},
        else => return false,
    };
    return true;
}

/// Persistent session state across turns (including resumed QC transcripts).
pub const SessionState = struct {
    /// Latest language attachment recovered from a QC transcript's `attachment`
    /// records (when no zoder language reminder block appeared after it).
    resumed_present: bool = false,
    resumed_language: ?[]const u8 = null,
    resumed_supersedes: bool = false,
    /// Number of non-thinking-only assistant messages in the loaded transcript
    /// after `resumed_language` was recorded.
    resumed_assistant_after: usize = 0,
    /// Number of non-thinking-only assistant messages in the loaded transcript
    /// as a whole, used to compute additional live assistant turns since resume.
    resumed_total_assistant: usize = 0,
    /// Interval between repeated reminders (defaults to QC's 10; adjustable in tests).
    turns_between: usize = turns_between_reminders,

    /// Seeds baseline state from a resumed transcript's entries + QC `language`
    /// attachment events.
    pub fn restoreFromEntries(
        self: *SessionState,
        entries: []const c.Entry,
        events: []const c.LanguageAttachmentEvent,
    ) void {
        self.resumed_present = false;
        self.resumed_language = null;
        self.resumed_supersedes = false;
        self.resumed_assistant_after = 0;
        self.resumed_total_assistant = 0;

        for (events) |ev| {
            if (ev.after_uuid == null) {
                self.resumed_present = true;
                self.resumed_language = ev.language;
                self.resumed_supersedes = ev.supersedes_previous;
                self.resumed_assistant_after = 0;
            }
        }
        for (entries) |e| {
            if (e.meta.kind == .compact_boundary) {
                self.resumed_present = false;
                self.resumed_language = null;
                self.resumed_supersedes = false;
                self.resumed_assistant_after = 0;
                self.resumed_total_assistant = 0;
            } else if (e.message.role == .user) {
                if (hasReminderInMessage(e.message)) {
                    // A zoder-rendered reminder in `entries` supersedes any
                    // earlier QC attachment record and will be read directly
                    // from live history.
                    self.resumed_present = false;
                    self.resumed_language = null;
                    self.resumed_supersedes = false;
                    self.resumed_assistant_after = 0;
                }
            } else if (e.message.role == .assistant and !isThinkingOnlyAssistant(e.message)) {
                self.resumed_total_assistant += 1;
                if (self.resumed_present) self.resumed_assistant_after += 1;
            }
            for (events) |ev| {
                if (ev.after_uuid) |uid| if (std.mem.eql(u8, &uid, &e.uuid)) {
                    self.resumed_present = true;
                    self.resumed_language = ev.language;
                    self.resumed_supersedes = ev.supersedes_previous;
                    self.resumed_assistant_after = 0;
                };
            }
        }
    }

    /// Clears resumed QC attachment state after compaction replaces history.
    pub fn onCompact(self: *SessionState) void {
        self.resumed_present = false;
        self.resumed_language = null;
        self.resumed_supersedes = false;
        self.resumed_assistant_after = 0;
        self.resumed_total_assistant = 0;
    }

    /// Computes the reply-language reminder to emit for the upcoming turn,
    /// matching QC `getLanguageAttachments`.
    pub fn reminder(
        self: *const SessionState,
        a: Allocator,
        configured_language: ?[]const u8,
        messages: []const types.Message,
    ) Allocator.Error!?[]const u8 {
        var previous: ?Parsed = null;
        var messages_since_reminder: usize = 0;
        var total_assistant: usize = 0;

        var i = messages.len;
        while (i > 0) {
            i -= 1;
            const m = messages[i];
            if (m.role == .user) {
                if (try parseMessage(a, m)) |p| {
                    previous = p;
                    break;
                }
            } else if (m.role == .assistant and !isThinkingOnlyAssistant(m)) {
                messages_since_reminder += 1;
                total_assistant += 1;
            }
        }

        if (previous == null and self.resumed_present) {
            previous = .{
                .language = self.resumed_language,
                .supersedes_previous = self.resumed_supersedes,
            };
            const extra_after_resume = total_assistant -| self.resumed_total_assistant;
            messages_since_reminder = self.resumed_assistant_after + extra_after_resume;
        }

        const lang = configured_language orelse {
            if (previous) |prev| {
                if (prev.language != null) return clear_reminder;
            }
            return null;
        };

        const changed = if (previous) |prev|
            if (prev.language) |prev_lang| !std.mem.eql(u8, prev_lang, lang) else true
        else
            false;

        if (previous == null or changed or messages_since_reminder >= self.turns_between) {
            return try render(a, lang, changed);
        }
        return null;
    }

    /// Replays the latest historical language reminder after compaction,
    /// including a cleared preference, matching QC `getPostCompactLanguageAttachments`.
    pub fn postCompactReminder(
        self: *const SessionState,
        a: Allocator,
        pre_compact_messages: []const types.Message,
    ) Allocator.Error!?[]const u8 {
        var i = pre_compact_messages.len;
        while (i > 0) {
            i -= 1;
            if (try parseMessage(a, pre_compact_messages[i])) |p| {
                return try render(a, p.language, p.supersedes_previous);
            }
        }
        if (self.resumed_present) {
            return try render(a, self.resumed_language, self.resumed_supersedes);
        }
        return null;
    }
};

fn hasReminderInMessage(m: types.Message) bool {
    if (m.role != .user) return false;
    for (m.blocks) |b| switch (b) {
        .text => |t| if (parseBlockBody(t.text) != null) return true,
        .tool_result => |tr| switch (tr.content) {
            .string => |s| if (findLastReminderInText(s) != null) return true,
            .array => |arr| for (arr.items) |item| {
                if (item == .object) if (item.object.get("text")) |tv| if (tv == .string) {
                    if (findLastReminderInText(tv.string) != null) return true;
                };
            },
            else => {},
        },
        else => {},
    };
    return false;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn userText(a: Allocator, text: []const u8) Allocator.Error!types.Message {
    return .{ .role = .user, .blocks = try a.dupe(types.Block, &.{.{ .text = .{ .text = text } }}) };
}

fn assistantText() types.Message {
    return .{ .role = .assistant, .blocks = &.{.{ .text = .{ .text = "ok" } }} };
}

fn assistantThinking() types.Message {
    return .{ .role = .assistant, .blocks = &.{.{ .thinking = .{ .text = "hmm" } }} };
}

fn assistantToolUse() types.Message {
    return .{ .role = .assistant, .blocks = &.{.{ .tool_use = .{ .id = "t1", .name = "Read", .input = .{ .null = {} } } }} };
}

test "language: normalize strips control chars and whitespace" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect((try normalize(a, null)) == null);
    try testing.expect((try normalize(a, "")) == null);
    try testing.expect((try normalize(a, "  \t\r\n\x00\x7f  ")) == null);
    try testing.expectEqualStrings("Chinese", (try normalize(a, "  Chinese \n")).?);
    try testing.expectEqualStrings("Simplified Chinese", (try normalize(a, "Simplified\r\n\tChinese")).?);
}

test "language: render escapes XML and round-trips through parseMessage" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rem = try render(a, "C & <Rust>", false);
    try testing.expect(std.mem.find(u8, rem, "Always respond in C &amp; &lt;Rust&gt;.") != null);
    try testing.expect(std.mem.find(u8, rem, "supersedes earlier") == null);
    try testing.expect(isReminderBlock(rem));

    const parsed = (try parseMessage(a, try userText(a, rem))).?;
    try testing.expectEqualStrings("C & <Rust>", parsed.language.?);
    try testing.expect(!parsed.supersedes_previous);

    const sup = try render(a, "French", true);
    try testing.expect(std.mem.find(u8, sup, supersedes_prefix) != null);
    const parsed_sup = (try parseMessage(a, try userText(a, sup))).?;
    try testing.expectEqualStrings("French", parsed_sup.language.?);
    try testing.expect(parsed_sup.supersedes_previous);

    const clr = try render(a, null, false);
    try testing.expectEqualStrings(clear_reminder, clr);
    const parsed_clr = (try parseMessage(a, try userText(a, clr))).?;
    try testing.expect(parsed_clr.language == null);

    // Language containing ". Use " must still round-trip cleanly.
    const tricky = try render(a, "English. Use short sentences", false);
    try testing.expect(isReminderBlock(tricky));
    const parsed_tricky = (try parseMessage(a, try userText(a, tricky))).?;
    try testing.expectEqualStrings("English. Use short sentences", parsed_tricky.language.?);

    // Empty assistant message is not thinking-only (matches QC isThinkingOnlyMessage).
    const empty_assistant: types.Message = .{ .role = .assistant, .blocks = &.{} };
    try testing.expect(!isThinkingOnlyAssistant(empty_assistant));
    try testing.expect(isThinkingOnlyAssistant(assistantThinking()));
}

test "language: cadence skips thinking-only assistant turns and refreshes at 10" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const st: SessionState = .{};
    try testing.expect((try st.reminder(a, null, &.{})) == null);

    const first = (try st.reminder(a, "French", &.{})).?;
    try testing.expect(std.mem.find(u8, first, "Always respond in French.") != null);

    var history: std.ArrayList(types.Message) = .empty;
    try history.append(a, try userText(a, first));
    for (0..9) |_| try history.append(a, assistantText());
    try testing.expect((try st.reminder(a, "French", history.items)) == null);

    // Thinking-only assistant message does not advance the counter.
    try history.append(a, assistantThinking());
    try testing.expect((try st.reminder(a, "French", history.items)) == null);

    // Tool-use assistant message reaches 10 -> re-emit without supersedesPrevious.
    try history.append(a, assistantToolUse());
    const refreshed = (try st.reminder(a, "French", history.items)).?;
    try testing.expect(std.mem.find(u8, refreshed, "Always respond in French.") != null);
    try testing.expect(std.mem.find(u8, refreshed, supersedes_prefix) == null);
}

test "language: supersedes on change, clears once, and replays after compact" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const st: SessionState = .{};
    const first = (try st.reminder(a, "Chinese", &.{})).?;
    var history: std.ArrayList(types.Message) = .empty;
    try history.append(a, try userText(a, first));

    // Switch language -> supersedesPrevious = true.
    const changed = (try st.reminder(a, "French", history.items)).?;
    try testing.expect(std.mem.find(u8, changed, supersedes_prefix) != null);
    try testing.expect(std.mem.find(u8, changed, "Always respond in French.") != null);
    try history.append(a, try userText(a, changed));

    // Post-compact replays the latest reminder (with supersedesPrevious preserved).
    const replayed_changed = (try st.postCompactReminder(a, history.items)).?;
    try testing.expectEqualStrings(changed, replayed_changed);

    // Clear preference -> emit clear reminder once.
    const cleared = (try st.reminder(a, null, history.items)).?;
    try testing.expectEqualStrings(clear_reminder, cleared);
    try history.append(a, try userText(a, cleared));

    // Second check with unset preference emits nothing.
    try testing.expect((try st.reminder(a, null, history.items)) == null);

    // Post-compact after clear replays the clear reminder too.
    const replayed_clear = (try st.postCompactReminder(a, history.items)).?;
    try testing.expectEqualStrings(clear_reminder, replayed_clear);

    // Setting a language again after clear marks supersedesPrevious = true.
    const re_set = (try st.reminder(a, "Japanese", history.items)).?;
    try testing.expect(std.mem.find(u8, re_set, supersedes_prefix) != null);
    try testing.expect(std.mem.find(u8, re_set, "Always respond in Japanese.") != null);
}

test "language: restores QC transcript attachment events across resume and compact" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const id1: c.Uuid = "11111111-1111-4111-8111-111111111111".*;
    const id2: c.Uuid = "22222222-2222-4222-8222-222222222222".*;
    const entries = [_]c.Entry{
        .{ .uuid = id1, .parent = null, .timestamp_ms = 1, .message = try userText(a, "hi") },
        .{ .uuid = id2, .parent = id1, .timestamp_ms = 2, .message = assistantText() },
    };
    const events = [_]c.LanguageAttachmentEvent{
        .{ .language = "Chinese", .supersedes_previous = false, .after_uuid = id1 },
    };

    var st: SessionState = .{};
    st.restoreFromEntries(&entries, &events);

    const live = [_]types.Message{ entries[0].message, entries[1].message };
    // Same language with only 1 assistant turn -> no duplicate reminder.
    try testing.expect((try st.reminder(a, "Chinese", &live)) == null);

    // Switching language after resume -> supersedesPrevious = true.
    const switched = (try st.reminder(a, "German", &live)).?;
    try testing.expect(std.mem.find(u8, switched, supersedes_prefix) != null);
    try testing.expect(std.mem.find(u8, switched, "Always respond in German.") != null);

    // Clearing language after resume -> emits clear reminder.
    try testing.expectEqualStrings(clear_reminder, (try st.reminder(a, null, &live)).?);

    // Post-compact before any zoder reminder replays the QC baseline.
    const replayed = (try st.postCompactReminder(a, &live)).?;
    try testing.expect(std.mem.find(u8, replayed, "Always respond in Chinese.") != null);
    try testing.expect(std.mem.find(u8, replayed, supersedes_prefix) == null);
}
