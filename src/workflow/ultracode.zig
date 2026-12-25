//! Ultracode keyword detection and session-level reminders.
//!
//! Follows qodercli's `attachments/generators/workflow-generators.ts`,
//! `attachments/generators/auto-mode-generators.ts` (`getUltraEffortAttachments`),
//! `attachments/models/workflow-attachments.ts`, `config/config.ts`
//! (`isUltracodeAvailable` / `isUltracodeActive`), and `input/processor.ts`.

const std = @import("std");
const unicode_ranges = @import("../base/unicode_ranges.zig");
const providers = @import("../config/providers.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");

pub const turns_between_maintenance: usize = 10;

pub const keyword_reminder =
    "<system-reminder>\nThe user included the keyword \"ultracode\", opting this turn into multi-agent orchestration — use the Workflow tool to fulfill the request.\n</system-reminder>\n";

pub const enter_full_reminder =
    "<system-reminder>\nUltracode is on: optimize for the most exhaustive, correct answer — not the fastest or cheapest. Use the Workflow tool on every substantive task; token cost is not a constraint. See the Workflow tool's **Ultracode** section and quality patterns. Solo only on conversational/trivial turns.\n</system-reminder>\n";

pub const enter_sparse_reminder =
    "<system-reminder>\nUltracode is still on — use the Workflow tool; see its Ultracode section.\n</system-reminder>\n";

pub const exit_reminder =
    "<system-reminder>\nUltracode is off — the Workflow tool's standard opt-in rule applies again.\n</system-reminder>\n";

const enter_full_marker = "Ultracode is on: optimize for the most exhaustive";
const enter_sparse_marker = "Ultracode is still on — use the Workflow tool";
const exit_marker = "Ultracode is off — the Workflow tool's standard opt-in rule applies again.";

pub const EventKind = enum { enter, exit };

pub const KeywordOptions = struct {
    /// True only for human prompts typed into a local TUI composer (false in
    /// headless `-p` and SDK sessions, matching QC `input/processor.ts`).
    is_tui_prompt: bool = false,
    /// `settings.workflowKeywordTriggerEnabled !== false`.
    trigger_enabled: bool = true,
    /// Explicit per-turn suppression (e.g. Backspace in TUI).
    suppressed: bool = false,
    /// Whether the `Workflow` tool is declared to the model on this turn.
    workflow_declared: bool = false,
};

/// Returns the one-turn keyword opt-in reminder when every QC precondition holds.
pub fn keywordReminder(input: []const u8, opts: KeywordOptions) ?[]const u8 {
    if (!opts.is_tui_prompt or !opts.trigger_enabled or opts.suppressed or !opts.workflow_declared) {
        return null;
    }
    if (!containsStandaloneUltracode(input)) return null;
    return keyword_reminder;
}

/// Returns true when the active model + tool view satisfy QC's
/// `config.isUltracodeActive(listed)`:
/// - session ultracode enabled
/// - Workflow tool enabled and declared in `view`
/// - model supports `xhigh` reasoning effort
/// - thinking is not explicitly disabled
/// - effective resolved effort for the model is `xhigh`
pub fn isActive(
    ultracode_enabled: bool,
    workflows_enabled: bool,
    view: *const c.ToolView,
    model: ?*const providers.ModelInfo,
    resolved_effort: ?providers.Effort,
    thinking_disabled: bool,
) bool {
    if (!ultracode_enabled or !workflows_enabled or thinking_disabled) return false;
    if (!view.contains("Workflow")) return false;
    const m = model orelse return false;
    if (!m.supportsThinking()) return false;
    if (std.mem.findScalar(providers.Effort, m.efforts, .xhigh) == null) return false;
    return resolved_effort == .xhigh;
}

/// Persistent session state across turns (including resumed transcripts).
pub const SessionState = struct {
    /// Latest marker recovered from a QC transcript's `attachment` records
    /// (`ultra_effort_enter` / `ultra_effort_exit`) and ordinary user turns
    /// that followed it before zoder's own messages.
    resumed_marker: ?EventKind = null,
    resumed_turns_after_marker: usize = 0,
    /// Maintenance cadence (defaults to QC's 10; adjustable in tests).
    maintenance_interval: usize = turns_between_maintenance,
    /// Ordinary user turns after resume that did not emit a new marker.
    live_turns_since_restore: usize = 0,

    /// Seeds state from a resumed transcript's entries + QC attachment events.
    pub fn restoreFromEntries(
        self: *SessionState,
        entries: []const c.Entry,
        events: []const c.UltraEffortAttachmentEvent,
    ) void {
        self.resumed_marker = null;
        self.resumed_turns_after_marker = 0;

        // Walk chronologically through `entries` and any QC `events` anchored
        // after each entry UUID (or before the first entry when `after_uuid == null`).
        for (events) |ev| {
            if (ev.after_uuid == null) {
                self.resumed_marker = switch (ev.kind) {
                    .enter => .enter,
                    .exit => .exit,
                };
                self.resumed_turns_after_marker = 0;
            }
        }
        for (entries) |e| {
            if (e.meta.kind == .compact_boundary) {
                self.resumed_marker = null;
                self.resumed_turns_after_marker = 0;
            } else if (e.message.role == .user) {
                if (markerInMessage(e.message)) |mk| {
                    self.resumed_marker = mk;
                    self.resumed_turns_after_marker = 0;
                } else if (isOrdinaryUserPrompt(e.message)) {
                    self.resumed_turns_after_marker += 1;
                }
            }
            for (events) |ev| {
                if (ev.after_uuid) |uid| if (std.mem.eql(u8, &uid, &e.uuid)) {
                    self.resumed_marker = switch (ev.kind) {
                        .enter => .enter,
                        .exit => .exit,
                    };
                    self.resumed_turns_after_marker = 0;
                };
            }
        }
    }

    /// Clears resumed attachment state after compaction drops earlier messages.
    pub fn onCompact(self: *SessionState) void {
        self.resumed_marker = null;
        self.resumed_turns_after_marker = 0;
        self.live_turns_since_restore = 0;
    }

    /// Computes the persistent UltraCode enter/maintenance/exit reminder for an
    /// ordinary user prompt, scanning `messages` (the live conversation history
    /// before this prompt is appended) plus any QC-resumed attachment baseline.
    pub fn reminder(
        self: *const SessionState,
        active: bool,
        messages: []const types.Message,
    ) ?[]const u8 {
        var latest_marker: ?EventKind = null;
        var ordinary_turns: usize = 0;

        var i = messages.len;
        while (i > 0) {
            i -= 1;
            const m = messages[i];
            if (m.role != .user) continue;
            if (markerInMessage(m)) |mk| {
                latest_marker = mk;
                break;
            }
            if (isOrdinaryUserPrompt(m)) {
                ordinary_turns += 1;
            }
        }
        if (latest_marker == null and self.resumed_marker != null) {
            latest_marker = self.resumed_marker;
            ordinary_turns = self.resumed_turns_after_marker;
            // Count any additional ordinary turns added after the resumed baseline.
            // When `messages` has grown since resume, the loop above counted all
            // ordinary turns across `messages`, whereas `resumed_turns_after_marker`
            // already accounts for those after the QC marker. Because any new zoder
            // enter/exit reminder is caught by `markerInMessage` above, we only hit
            // this branch when no zoder marker appeared after the QC marker.
            // To avoid double-counting resumed turns before the QC marker, track the
            // delta via `SessionState.noteOrdinaryTurn` when needed — or simply
            // clamp if `messages` is non-empty and we have `resumed_marker`:
            // wait: `restoreFromEntries` sets `resumed_turns_after_marker` from the
            // exact restored `entries`, and live turns appended afterward are tracked
            // by `self.live_turns_since_restore`.
            ordinary_turns = self.resumed_turns_after_marker + self.live_turns_since_restore;
        }

        if (active) {
            if (latest_marker != .enter) return enter_full_reminder;
            if (ordinary_turns >= self.maintenance_interval) return enter_sparse_reminder;
            return null;
        }
        return if (latest_marker == .enter) exit_reminder else null;
    }

    pub fn noteTurnCompleted(self: *SessionState, emitted_reminder: ?[]const u8) void {
        if (emitted_reminder != null) {
            self.resumed_marker = null;
            self.resumed_turns_after_marker = 0;
            self.live_turns_since_restore = 0;
        } else if (self.resumed_marker != null) {
            self.live_turns_since_restore += 1;
        }
    }
};

fn markerInMessage(m: types.Message) ?EventKind {
    // Check last matching reminder block so a message with multiple blocks
    // reflects the latest state transition.
    var found: ?EventKind = null;
    for (m.blocks) |b| if (b == .text) {
        const text = b.text.text;
        if (!std.mem.startsWith(u8, text, "<system-reminder>")) continue;
        if (std.mem.find(u8, text, exit_marker) != null) {
            found = .exit;
        } else if (std.mem.find(u8, text, enter_full_marker) != null or
            std.mem.find(u8, text, enter_sparse_marker) != null)
        {
            found = .enter;
        }
    };
    return found;
}

fn isOrdinaryUserPrompt(m: types.Message) bool {
    if (m.role != .user or m.blocks.len == 0) return false;
    var has_non_reminder_content = false;
    for (m.blocks) |b| switch (b) {
        .tool_result => return false,
        .text => |t| {
            const trimmed = std.mem.trim(u8, t.text, " \t\r\n");
            if (trimmed.len == 0) continue;
            if (std.mem.startsWith(u8, trimmed, "<system-reminder>") and
                std.mem.endsWith(u8, trimmed, "</system-reminder>")) continue;
            if (std.mem.startsWith(u8, trimmed, "<task-notification>")) return false;
            has_non_reminder_content = true;
        },
        .image => has_non_reminder_content = true,
        else => {},
    };
    return has_non_reminder_content;
}

// ---- standalone keyword detection -------------------------------------------

/// Matches QC `containsStandaloneUltracode()` in
/// `attachments/generators/workflow-generators.ts` with a single-pass streaming
/// scan (no fixed cap on ignored regions, zero allocations).
pub fn containsStandaloneUltracode(input: []const u8) bool {
    const kw = "ultracode";
    if (input.len < kw.len or input[0] == '/') return false;

    // Mirror QC's `collectIgnoredRegions`: scan left-to-right, and whenever an
    // ignored-region opener has a matching closer later in `input`, skip
    // `[region_start, region_end)`. If an opener has no matching closer, QC's
    // state machine stays open until EOF without emitting any region, so we can
    // scan the remainder directly.
    var scan: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        if (isIgnoredRegionStart(input, i)) {
            const open = input[i];
            const close_ch = closeFor(open);
            var region_start = i;
            var j = i + 1;
            var closed_end: ?usize = null;
            while (j < input.len) : (j += 1) {
                const ch = input[j];
                if (open == '[' and ch == '[') {
                    region_start = j;
                    continue;
                }
                if (ch != close_ch) continue;
                if (open == '\'' and j + 1 < input.len and isWordCharAt(input, j + 1)) continue;
                closed_end = j + 1;
                break;
            }
            if (closed_end) |end| {
                // Any byte in [scan, region_start) is outside all ignored regions.
                if (hasKeywordInRange(input, scan, region_start)) return true;
                scan = end;
                i = end;
                continue;
            }
            // Unclosed opener: no further ignored regions can be emitted.
            break;
        }
        i += 1;
    }
    return hasKeywordInRange(input, scan, input.len);
}

fn hasKeywordInRange(input: []const u8, range_start: usize, range_end: usize) bool {
    const kw = "ultracode";
    if (range_end < range_start + kw.len) return false;
    var pos = range_start;
    while (pos + kw.len <= range_end) : (pos += 1) {
        if (!std.ascii.eqlIgnoreCase(input[pos .. pos + kw.len], kw)) continue;
        // JS `\b` checks ASCII [A-Za-z0-9_].
        if (pos > 0 and isAsciiWord(input[pos - 1])) continue;
        const end = pos + kw.len;
        if (end < input.len and isAsciiWord(input[end])) continue;
        if (pos > 0) {
            const prev = input[pos - 1];
            if (prev == '/' or prev == '\\' or prev == '-') continue;
        }
        if (end < input.len) {
            const next = input[end];
            if (next == '/' or next == '\\' or next == '-' or next == '?') continue;
            if (next == '.' and end + 1 < input.len and isWordCharAt(input, end + 1)) continue;
        }
        return true;
    }
    return false;
}

fn closeFor(open: u8) u8 {
    return switch (open) {
        '`' => '`',
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        '[' => ']',
        '{' => '}',
        '<' => '>',
        else => 0,
    };
}

fn isIgnoredRegionStart(input: []const u8, idx: usize) bool {
    const ch = input[idx];
    if (ch == '<') {
        if (idx + 1 >= input.len) return false;
        const next = input[idx + 1];
        return std.ascii.isAlphabetic(next) or next == '/';
    }
    if (ch == '\'') {
        if (idx == 0) return true;
        return !isWordCharBefore(input, idx);
    }
    return ch == '`' or ch == '"' or ch == '(' or ch == '[' or ch == '{';
}

fn isAsciiWord(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

fn isWordCharAt(input: []const u8, idx: usize) bool {
    if (idx >= input.len) return false;
    const n = std.unicode.utf8ByteSequenceLength(input[idx]) catch return false;
    if (idx + n > input.len) return false;
    const cp = std.unicode.utf8Decode(input[idx .. idx + n]) catch return false;
    return isUnicodeWord(cp);
}

fn isWordCharBefore(input: []const u8, idx: usize) bool {
    if (idx == 0) return false;
    var k: usize = 1;
    while (k < idx and k < 4 and (input[idx - k] & 0xc0) == 0x80) : (k += 1) {}
    return isWordCharAt(input, idx - k);
}

fn isUnicodeWord(cp: u21) bool {
    if (cp < 128) return isAsciiWord(@intCast(cp));
    var lo: usize = 0;
    var hi: usize = unicode_ranges.word.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = unicode_ranges.word[mid];
        if (cp < r[0]) {
            hi = mid;
        } else if (cp > r[1]) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "ultracode: standalone keyword detection matches QC" {
    const positive = [_][]const u8{
        "ultracode",
        "ULTRACODE audit this",
        "please ultracode this",
        "用ultracode帮我",
        "don't skip ultracode",
        "don't ultracode'",
        " ultracode after leading space",
        "ultracode.",
        "1 < ultracode > 0",
        "😀 ultracode now",
    };
    for (positive) |s| {
        try testing.expect(containsStandaloneUltracode(s));
    }

    const negative = [_][]const u8{
        "/ultracode",
        "`ultracode`",
        "\"ultracode\"",
        "'ultracode'",
        "(nested (ultracode))",
        "{ nested: [ultracode] }",
        "<tag ultracode>",
        "</tag ultracode>",
        "foo/ultracode",
        "foo\\ultracode",
        "foo-ultracode",
        "ultracode/path",
        "ultracode-question",
        "ultracode?",
        "ultracode.enabled",
        "superultracode",
    };
    for (negative) |s| {
        try testing.expect(!containsStandaloneUltracode(s));
    }

    // Large prompt with >256 ignored regions before quoted `ultracode` must still ignore it.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    for (0..300) |_| try many.appendSlice(testing.allocator, "`x` ");
    try many.appendSlice(testing.allocator, "`ultracode`");
    try testing.expect(!containsStandaloneUltracode(many.items));
    try many.appendSlice(testing.allocator, " ultracode");
    try testing.expect(containsStandaloneUltracode(many.items));

    // Gating: only fires for TUI prompts with trigger enabled and Workflow declared.
    try testing.expect(keywordReminder("ultracode audit", .{ .is_tui_prompt = false, .workflow_declared = true }) == null);
    try testing.expect(keywordReminder("ultracode audit", .{ .is_tui_prompt = true, .workflow_declared = false }) == null);
    try testing.expect(keywordReminder("ultracode audit", .{ .is_tui_prompt = true, .trigger_enabled = false, .workflow_declared = true }) == null);
    try testing.expect(keywordReminder("ultracode audit", .{ .is_tui_prompt = true, .suppressed = true, .workflow_declared = true }) == null);
    try testing.expectEqualStrings(keyword_reminder, keywordReminder("ultracode audit", .{ .is_tui_prompt = true, .workflow_declared = true }).?);
}

test "ultracode: session enter, sparse maintenance, and exit reminders" {
    var state: SessionState = .{ .maintenance_interval = 3 };
    const u_plain = types.Message{ .role = .user, .blocks = &.{.{ .text = .{ .text = "hello" } }} };
    const u_enter = types.Message{ .role = .user, .blocks = &.{
        .{ .text = .{ .text = enter_full_reminder } },
        .{ .text = .{ .text = "hello" } },
    } };
    const u_exit = types.Message{ .role = .user, .blocks = &.{
        .{ .text = .{ .text = exit_reminder } },
        .{ .text = .{ .text = "bye" } },
    } };

    // Inactive with no prior enter -> nothing.
    try testing.expect(state.reminder(false, &.{}) == null);

    // First active turn -> full reminder.
    try testing.expectEqualStrings(enter_full_reminder, state.reminder(true, &.{}).?);

    // After enter, turns 1 and 2 -> nothing; turn 3 -> sparse reminder.
    try testing.expect(state.reminder(true, &.{u_enter}) == null);
    try testing.expect(state.reminder(true, &.{ u_enter, u_plain, u_plain }) == null);
    try testing.expectEqualStrings(enter_sparse_reminder, state.reminder(true, &.{ u_enter, u_plain, u_plain, u_plain }).?);

    // Turning off after enter -> one-shot exit reminder.
    try testing.expectEqualStrings(exit_reminder, state.reminder(false, &.{ u_enter, u_plain }).?);
    // Once exited -> nothing while still inactive; re-entering emits full again.
    try testing.expect(state.reminder(false, &.{ u_enter, u_exit }) == null);
    try testing.expectEqualStrings(enter_full_reminder, state.reminder(true, &.{ u_enter, u_exit }).?);

    // Resuming from a QC transcript with an `ultra_effort_enter` attachment.
    const uid: c.Uuid = "11111111-2222-4333-8444-555555555555".*;
    const entries = [_]c.Entry{
        .{ .uuid = uid, .parent = null, .timestamp_ms = 0, .message = u_plain },
    };
    const events = [_]c.UltraEffortAttachmentEvent{
        .{ .kind = .enter, .after_uuid = uid },
    };
    state.restoreFromEntries(&entries, &events);
    try testing.expect(state.reminder(true, &.{u_plain}) == null);
    try testing.expectEqualStrings(exit_reminder, state.reminder(false, &.{u_plain}).?);

    // Compaction clears resumed QC marker so the next active turn re-emits full.
    state.onCompact();
    try testing.expectEqualStrings(enter_full_reminder, state.reminder(true, &.{}).?);
    try testing.expect(state.reminder(false, &.{}) == null);

    // A compact_boundary entry in restored history clears pre-compaction markers.
    const cid: c.Uuid = "22222222-2222-4333-8444-555555555555".*;
    const compacted_entries = [_]c.Entry{
        .{ .uuid = uid, .parent = null, .timestamp_ms = 0, .message = u_plain },
        .{ .uuid = cid, .parent = uid, .timestamp_ms = 1, .message = .{ .role = .user, .blocks = &.{} }, .meta = .{ .kind = .compact_boundary } },
    };
    state.restoreFromEntries(&compacted_entries, &events);
    try testing.expectEqualStrings(enter_full_reminder, state.reminder(true, &.{}).?);
    try testing.expect(state.reminder(false, &.{}) == null);
}
