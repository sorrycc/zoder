//! Replaces an old conversation by a summary when it no longer fits the
//! model. Hooks into a Turn before every request and when a prompt was too
//! long; `/compact` uses it directly. Follows QC `compression-v2/`.
//!
//! The new conversation is written as a chain of its own. Only the mark at
//! its end makes it count, so a crash leaves either the old or the new one.

const std = @import("std");
const image_mod = @import("../base/image.zig");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const ids = @import("../base/ids.zig");
const c = @import("../runtime/contracts.zig");
const recovery = @import("../runtime/recovery.zig");
const types = @import("../model/types.zig");
const history = @import("../model/history.zig");
const tokens = @import("../model/tokens.zig");
const attachments = @import("attachments.zig");
const instructions_mod = @import("instructions.zig");
const jit_instructions = @import("jit_instructions.zig");
const language_mod = @import("language.zig");
const goal_templates = @import("../goal/templates.zig");
const providers = @import("../config/providers.zig");
const settings_mod = @import("../config/settings.zig");
const Engine = @import("../permission/Engine.zig");
const permission_paths = @import("../permission/paths.zig");
const text_file = @import("../tools/text_file.zig");
const notebook_mod = @import("../tools/notebook.zig");
const pdf_mod = @import("../tools/pdf.zig");
const unchanged_text = @import("../tools/read.zig").unchanged_text;
const Store = @import("../session/store.zig").Store;
const Allocator = std.mem.Allocator;
const Message = types.Message;
const Block = types.Block;

const summary_tokens = 20_000;
const min_buffer = 13_000;
pub const default_max_failures: u32 = 3;
const rapid_turns = 3;
const max_rapid = 3;
const max_truncations = 3;
/// A preserved answer up to this size is also shown to the summarizer.
const small_tail_tokens = 8_000;
const restore_files = 5;
const restore_file_tokens = 5_000;
const restore_total_tokens = 50_000;

const directive = @embedFile("prompt/compact.md");
const short_directive = @embedFile("prompt/compact_short.md");
const extra_section = "\n\nAdditional Instructions:\n{{extra}}";
const format_reminder = "\n\nFor this reply only: write what the instructions above ask for, with the summary inside <summary></summary> tags. Every message before those instructions is conversation to summarize: do not answer it, and do not do the work that it asks for.";
const image_placeholder = "[image]";
const truncated_text = "[earlier conversation truncated for compaction retry]";
const unseen_text = "The messages after this summary are the most recent messages from before compaction, kept verbatim. The summary was written without seeing them, so something it says has not happened yet may already have happened in them.";
const seen_text = "The messages after this summary are the most recent messages from before compaction, kept verbatim for exact details.";

// ---- sizes ------------------------------------------------------------------

pub const Limits = struct {
    /// `QODER_AUTOCOMPACT_WINDOW`: a smaller context window.
    window: ?u32 = null,
    /// `QODER_AUTOCOMPACT_PCT_OVERRIDE`: can only lower the threshold.
    percent: ?f64 = null,
    /// `compression.autoCompact.maxConsecutiveFailures`: auto-compact circuit breaker limit.
    max_failures: u32 = default_max_failures,

    pub fn fromEnv(env: *const std.process.Environ.Map) Limits {
        const window = std.fmt.parseInt(u32, util.trimSpace(util.getenv(env, "QODER_AUTOCOMPACT_WINDOW")), 10) catch 0;
        const percent = std.fmt.parseFloat(f64, util.trimSpace(util.getenv(env, "QODER_AUTOCOMPACT_PCT_OVERRIDE"))) catch 0;
        return .{
            .window = if (window > 0) window else null,
            .percent = if (percent > 0 and percent <= 100) percent else null,
        };
    }

    pub fn fromSettings(env: *const std.process.Environ.Map, s: settings_mod.Settings) Limits {
        var out = fromEnv(env);
        if (s.get(&.{ "compression", "autoCompact", "maxConsecutiveFailures" })) |v| {
            out.max_failures = parseMaxFailures(v) orelse default_max_failures;
        }
        return out;
    }

    fn parseMaxFailures(v: json.Value) ?u32 {
        return switch (v) {
            .integer => |n| if (n <= 0) 0 else @intCast(@min(n, std.math.maxInt(u32))),
            .float => |f| floatToMaxFailures(f),
            .number_string => |s| floatToMaxFailures(std.fmt.parseFloat(f64, s) catch return null),
            else => null,
        };
    }

    fn floatToMaxFailures(f: f64) ?u32 {
        if (!std.math.isFinite(f)) return null;
        if (f <= 0) return 0;
        const ceiled = @ceil(f);
        if (ceiled >= @as(f64, @floatFromInt(std.math.maxInt(u32)))) return std.math.maxInt(u32);
        return @intFromFloat(ceiled);
    }

    /// The prompt size at which a conversation is compacted.
    pub fn threshold(l: Limits, window: u32, max_output: u32) u64 {
        const size = @min(window, l.window orelse window);
        // In a small window both reserves are only a part of it. In full they
        // could leave nothing, and every request would be compacted.
        const effective = size - @min(max_output, summary_tokens, size / 2);
        const normal = effective - @max(@min(min_buffer, effective / 4), effective / 20);
        const p = l.percent orelse return normal;
        const lowered: u32 = @trunc(@as(f64, @floatFromInt(effective)) * p / 100);
        return @min(lowered, normal);
    }
};

// ---- splitting a conversation -----------------------------------------------

fn lastAnswer(messages: []const Message) ?usize {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].role == .assistant) return i;
    }
    return null;
}

fn hasResult(m: Message) bool {
    for (m.blocks) |b| if (b == .tool_result) return true;
    return false;
}

fn isGoalReminderMessage(m: Message) bool {
    if (m.role != .user or m.blocks.len == 0) return false;
    var has_goal = false;
    for (m.blocks) |b| {
        if (b != .text or !std.mem.startsWith(u8, b.text.text, "<system-reminder>")) return false;
        if (std.mem.startsWith(u8, b.text.text, goal_templates.goal_state_reminder_prefix)) has_goal = true;
    }
    return has_goal;
}

const Split = struct {
    /// Goes into the summary.
    old: []const Message,
    /// The last answer with its tool results.
    tail: []const Message,
    /// Input that nobody answered yet.
    unanswered: []const Message,
};

fn split(messages: []const Message, trigger: Trigger) Split {
    const last = lastAnswer(messages) orelse return .{ .old = messages, .tail = &.{}, .unanswered = &.{} };
    var cut = messages.len;
    if (trigger != .manual) {
        cut = last + 1;
        while (cut < messages.len and (hasResult(messages[cut]) or isGoalReminderMessage(messages[cut]))) cut += 1;
    }
    // Without an earlier answer everything is summarized.
    const start = if (lastAnswer(messages[0..last]) != null) last else cut;
    return .{ .old = messages[0..start], .tail = messages[start..cut], .unanswered = messages[cut..] };
}

/// Where each round starts: an answer and what follows it.
fn rounds(a: Allocator, messages: []const Message) Allocator.Error![]const usize {
    var out: std.ArrayList(usize) = .empty;
    for (messages, 0..) |m, i| if (i == 0 or m.role == .assistant) try out.append(a, i);
    return out.items;
}

/// How many of the oldest rounds to leave out, or 0 when that is impossible.
fn roundsToDrop(messages: []const Message, starts: []const usize, gap: ?u64) usize {
    return roundsToDropExcluding(messages, starts, gap, 0);
}

fn roundsToDropExcluding(messages: []const Message, starts: []const usize, gap: ?u64, preserved_round0_tokens: u64) usize {
    if (starts.len < 2) return 0;
    const most = starts.len - 1;
    const missing = gap orelse return @min(most, @max(1, starts.len / 5));
    var sum: u64 = 0;
    for (1..most + 1) |n| {
        const round_tokens = tokens.messages(messages[starts[n - 1]..starts[n]]);
        sum += if (n == 1) round_tokens -| preserved_round0_tokens else round_tokens;
        if (sum >= missing) return n;
    }
    return most;
}

/// Counts rounds to drop from `all` starting at `dropped`, excluding context
/// blocks from round 0 that `dropRounds` preserves verbatim.
fn roundsToDropAfterPreserved(a: Allocator, all: []const Message, dropped: usize, gap: ?u64) Allocator.Error!usize {
    const starts = try rounds(a, all);
    if (dropped >= starts.len) return 0;
    const rest = all[starts[dropped]..];
    const preserved: u64 = if (dropped == 0) blk: {
        const ctx = try contextBlocks(a, all, true);
        break :blk if (ctx.len > 0) tokens.messages(&.{.{ .role = .user, .blocks = ctx }}) else 0;
    } else 0;
    return roundsToDropExcluding(rest, try rounds(a, rest), gap, preserved);
}

/// `messages` without its first `n` rounds, starting with a user message.
fn dropRounds(a: Allocator, messages: []const Message, n: usize) Allocator.Error![]const Message {
    const starts = try rounds(a, messages);
    if (n == 0 or starts.len < 2) return messages;
    const from = starts[@min(n, starts.len - 1)];
    const rest = messages[from..];
    // The agent still has to know where it is.
    const first = try std.mem.concat(a, Block, &.{ try keptContext(a, messages, from, true), &.{.{ .text = .{ .text = truncated_text } }} });
    return std.mem.concat(a, Message, &.{ &.{.{ .role = .user, .blocks = first }}, rest });
}

/// How far a prompt was over the limit, from the text of the error.
fn tokenGap(message: []const u8) ?u64 {
    var numbers: [8]struct { value: u64, start: usize, end: usize } = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < message.len and n < numbers.len) {
        if (!std.ascii.isDigit(message[i])) {
            i += 1;
            continue;
        }
        const start = i;
        var value: u64 = 0;
        while (i < message.len and (std.ascii.isDigit(message[i]) or message[i] == ',')) : (i += 1) if (message[i] != ',') {
            value = value *| 10 +| (message[i] - '0');
        };
        numbers[n] = .{ .value = value, .start = start, .end = i };
        n += 1;
    }
    const isTokens = struct {
        fn f(rest: []const u8) bool {
            return std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, rest, " "), "token");
        }
    }.f;
    const has = struct {
        fn f(s: []const u8, words: []const []const u8) bool {
            for (words) |w| if (std.ascii.findIgnoreCase(s, w) != null) return true;
            return false;
        }
    }.f;
    // "N tokens ... limit M", then "limit of M tokens ... resulted in N tokens".
    for (numbers[0..n], 0..) |x, k| for (numbers[k + 1 .. n]) |y| {
        if (!isTokens(message[x.end..])) continue;
        const between = message[x.end..y.start];
        if (x.value > y.value and has(between, &.{ "limit", "maximum", ">" })) return x.value - y.value;
        if (y.value > x.value and isTokens(message[y.end..]) and has(message[0..x.start], &.{"limit"}) and has(between, &.{ "result", "contain", "used" })) return y.value - x.value;
    };
    return null;
}

/// The files whose content a Read in `tail` returned. An answer that only
/// refers to an earlier Read does not count: the summary replaces that one.
fn shownFiles(a: Allocator, tail: []const Message, cwd: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (tail) |m| for (m.blocks) |b| if (b == .tool_use and std.mem.eql(u8, b.tool_use.name, "Read")) {
        const path = json.str(b.tool_use.input, "file_path");
        if (path.len > 0 and hasContent(tail, b.tool_use.id)) try out.append(a, try std.fs.path.resolve(a, &.{ cwd, path }));
    };
    return out.items;
}

fn hasContent(tail: []const Message, id: []const u8) bool {
    for (tail) |m| for (m.blocks) |b| if (b == .tool_result and std.mem.eql(u8, b.tool_result.tool_use_id, id)) {
        const r = b.tool_result;
        return !r.is_error and !(r.content == .string and std.mem.startsWith(u8, r.content.string, unchanged_text));
    };
    return false;
}

fn listed(list: []const []const u8, path: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, path)) return true;
    return false;
}

// ---- texts ------------------------------------------------------------------

/// Qwen models write the summary without a draft.
fn usesShortDirective(model: []const u8) bool {
    var rest = model;
    while (rest.len > 0) {
        for ([_][]const u8{ "qwen", "qmodel", "qfmodel" }) |name| if (std.ascii.startsWithIgnoreCase(rest, name)) {
            const next = if (rest.len > name.len) rest[name.len] else return true;
            if (next == '_' and name.len > 4) return true;
            if (name.len == 4 and (std.ascii.isDigit(next) or std.ascii.isWhitespace(next) or next == '.' or next == '-')) return true;
        };
        const at = std.mem.findAny(u8, rest, " \t/:") orelse return false;
        rest = rest[at + 1 ..];
    }
    return false;
}

fn directiveText(a: Allocator, model: []const u8, extra: []const u8, retry: bool) Allocator.Error![]const u8 {
    const template = std.mem.trimEnd(u8, if (usesShortDirective(model)) short_directive else directive, "\n");
    const wanted = util.trimSpace(extra);
    const text = if (wanted.len == 0)
        try util.replaceAll(a, template, extra_section, "")
    else
        try util.replaceAll(a, template, "{{extra}}", wanted);
    return if (retry) std.mem.concat(a, u8, &.{ text, format_reminder }) else text;
}

/// The summary in an answer, ready for the conversation; null when empty.
fn parseSummary(a: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (util.trimSpace(raw).len == 0) return null;
    var text = raw;
    const draft = "<analysis>";
    const open = "<summary>";
    const close = "</summary>";
    const lead = std.mem.trimStart(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, lead, draft)) {
        if (std.mem.find(u8, lead, "</analysis>")) |at| {
            text = lead[at + "</analysis>".len ..];
        } else if (std.mem.find(u8, lead, open)) |at| {
            if (std.mem.find(u8, lead[at..], close) != null) text = lead[at..];
        }
    }
    if (std.mem.find(u8, text, open)) |from| {
        const body = from + open.len;
        if (std.mem.findPos(u8, text, body, close)) |to|
            text = try std.fmt.allocPrint(a, "{s}Summary:\n{s}{s}", .{ text[0..from], util.trimSpace(text[body..to]), text[to + close.len ..] });
    }
    // At most one empty line in a row.
    var out: std.ArrayList(u8) = .empty;
    var breaks: usize = 0;
    for (util.trimSpace(text)) |ch| {
        breaks = if (ch == '\n') breaks + 1 else 0;
        if (breaks <= 2) try out.append(a, ch);
    }
    return out.items;
}

fn summaryMessage(a: Allocator, summary: []const u8, transcript: ?[]const u8, go_on: bool) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "This session is being continued from a previous conversation that ran out of context.\nThe summary below covers the earlier portion of the conversation.\n\n{s}", .{summary});
    if (transcript) |p| try out.print(a, "\n\nIf you need specific details from before compaction (like exact code snippets, error messages, or content you generated), read the full transcript at: {s}", .{p});
    if (go_on) try out.appendSlice(a,
        \\
        \\
        \\Continue the conversation from where it left off without asking the user any further questions.
        \\Resume directly — do not acknowledge the summary, do not recap what was happening, do not preface with "I'll continue" or similar.
        \\Pick up the last task as if the break never happened.
    );
    return out.items;
}

/// The blocks in front of the first prompt that describe the environment,
/// skipping any per-turn `@` attachments (text, directory, or image) interleaved
/// before `bypass_text`. When `keep_startup` is false, legacy embedded startup
/// instruction blocks are omitted because request-time projection supplies them.
fn contextBlocks(a: Allocator, messages: []const Message, keep_startup: bool) Allocator.Error![]const Block {
    if (messages.len == 0 or messages[0].role != .user) return &.{};
    const blocks = messages[0].blocks;
    var out: std.ArrayList(Block) = .empty;
    var i: usize = 0;
    while (i < blocks.len and blocks[i] == .text) : (i += 1) {
        const text = blocks[i].text.text;
        if (!keep_startup and (instructions_mod.isStartupInstructionsBlock(text) or instructions_mod.isModelDecisionRulesBlock(text))) continue;
        if (std.mem.startsWith(u8, text, attachments.tool_pair_prefix)) {
            var saw_image = false;
            while (i + 1 < blocks.len and (blocks[i + 1] == .image or (blocks[i + 1] == .text and std.mem.eql(u8, blocks[i + 1].text.text, recovery.omitted_image_placeholder)))) {
                saw_image = true;
                i += 1;
            }
            if (saw_image) {
                if (i + 1 < blocks.len and blocks[i + 1] == .text and std.mem.startsWith(u8, blocks[i + 1].text.text, attachments.image_source_prefix)) i += 1;
            } else if (i + 1 < blocks.len and blocks[i + 1] == .text and std.mem.startsWith(u8, blocks[i + 1].text.text, attachments.truncated_note_prefix)) {
                i += 1;
            }
            continue;
        }
        if (std.mem.startsWith(u8, text, jit_instructions.memory_reminder_prefix)) continue;
        if (std.mem.startsWith(u8, text, goal_templates.goal_state_reminder_prefix)) continue;
        if (language_mod.isReminderBlock(text)) continue;
        if (std.mem.startsWith(u8, text, attachments.invalid_image_prefix)) continue;
        if (std.mem.startsWith(u8, text, "<system-reminder>\nSessionStart")) continue;
        if (attachments.isPdfReference(text)) continue;
        if (!std.mem.startsWith(u8, text, "<system-reminder>")) break;
        try out.append(a, blocks[i]);
    }
    return out.items;
}

/// `contextBlocks` before the first `gone` messages are left out. A session
/// that QC began says where it is only after the first prompt that it got here.
fn keptContext(a: Allocator, messages: []const Message, gone: usize, keep_startup: bool) Allocator.Error![]const Block {
    const first = try contextBlocks(a, messages, keep_startup);
    if (messages.len == 0 or instructions_mod.describesEnvironment(messages[0])) return first;
    var i = gone;
    while (i > 1) {
        i -= 1;
        if (instructions_mod.describesEnvironment(messages[i]))
            return std.mem.concat(a, Block, &.{ first, try contextBlocks(a, messages[i..], keep_startup) });
    }
    return first;
}

/// Estimates tokens of the compacted conversation itself (summary, optional
/// preserved-tail reminder, tail, and unanswered turns), excluding retained
/// startup/environment context blocks and ephemeral startup instructions,
/// matching QC `fork-compact.ts` (`estimateBlocksTokenCount(newHistory)`).
fn postCompactTokens(a: Allocator, messages: []const Message, context_len: usize) Allocator.Error!u64 {
    if (messages.len == 0) return 0;
    const stripped = try a.dupe(Message, messages);
    stripped[0].blocks = messages[0].blocks[@min(context_len, messages[0].blocks.len)..];
    return tokens.messages(stripped);
}

/// Whether the user messages already say `text`.
pub fn mentions(messages: []const Message, text: []const u8) bool {
    const want = util.trimSpace(text);
    for (messages) |m| if (m.role == .user) for (m.blocks) |b| {
        if (b == .text and std.mem.eql(u8, util.trimSpace(b.text.text), want)) return true;
    };
    return false;
}

/// Replaces inline images with `[image]` in the compaction summary request,
/// matching QC `stripInlineDataForCompaction`.
fn stripImages(a: Allocator, messages: []const Message) Allocator.Error![]const Message {
    return history.stripImages(a, messages, image_placeholder);
}

fn textMessage(a: Allocator, text: []const u8) Allocator.Error!Message {
    return .{ .role = .user, .blocks = try a.dupe(Block, &.{.{ .text = .{ .text = text } }}) };
}

// ---- compactor --------------------------------------------------------------

pub const Trigger = enum { auto, reactive, manual };

pub const Outcome = union(enum) {
    /// Tokens before and after.
    done: struct { before: u64 = 0, after: u64 = 0 },
    /// There is no answer to summarize yet.
    nothing,
    /// A hook said no.
    blocked: []const u8,
    failed: []const u8,
    canceled,
};
/// Main thread, exactly once. Strings are valid only during the call.
pub const Cont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *c.Runtime, Outcome) void,
};

/// One per conversation.
pub const Compactor = struct {
    rt: *c.Runtime,
    svc: *const c.Services,
    log: c.SessionLog,
    /// The same as in normal requests, so that the prompt cache is used.
    system: []const Block,
    limits: Limits = .{},
    /// Whether files may be read again.
    engine: ?*Engine = null,
    /// Where the summary sends the model for details.
    store: ?*const Store = null,
    /// Ephemeral startup-instruction projection for outbound requests and counts.
    project_messages: ?c.ProjectMessages = null,
    /// What the model has to hear again, because the summary does not say it.
    /// Receives the pre-compaction message history (`j.all`).
    retell: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, Allocator, []const Message) Allocator.Error![]const []const u8 } = null,

    fn project(m: *const Compactor, a: Allocator, messages: []const Message) Allocator.Error![]const Message {
        return if (m.project_messages) |p| p.func(p.ptr, a, messages) else messages;
    }

    pub fn beforeRequest(m: *Compactor) c.BeforeRequest {
        return .{ .ptr = m, .func = check };
    }

    pub fn onOverflow(m: *Compactor) c.OnOverflow {
        return .{ .ptr = m, .func = overflowed };
    }

    /// Looks at the size of `req` and compacts when it is time.
    fn check(ptr: *anyopaque, scope: *c.Scope, req: *types.Request, cont: c.BeforeRequestCont) void {
        const m: *Compactor = @ptrCast(@alignCast(ptr));
        const rt = m.rt;
        const s = &scope.compaction;
        if (s.dropped_rounds > 0) {
            req.messages = dropRounds(req.arena.?, req.messages, s.dropped_rounds) catch
                return cont.func(cont.ctx, rt, .{ .fail = .{ .kind = .unknown, .message = "Out of memory." } });
        }
        // Do not auto-compact or double-count turns while a recovery retry is in flight.
        if (req.recovering) return cont.func(cont.ctx, rt, .proceed);
        const sel = req.selection orelse return cont.func(cont.ctx, rt, .proceed);
        const model = std.hash.Wyhash.hash(0, sel.model.key);
        if (s.fingerprint != model) {
            s.fingerprint = model;
            s.last_tokens = 0; // counted by another tokenizer
        }
        const estimate = tokens.request(req);
        const count = if (s.last_tokens > 0) (s.last_tokens + estimate) -| s.last_estimate else estimate;
        s.request_tokens = count;
        const fresh = s.fresh;
        s.fresh = false;
        if (!fresh) if (s.turns_since) |*n| {
            n.* +|= 1;
        };
        const limit = m.limits.threshold(sel.params.context_window, sel.params.max_output_tokens);
        if (fresh or count < limit or s.failures >= m.limits.max_failures or s.rapid_refills >= max_rapid or lastAnswer(req.messages) == null)
            return cont.func(cont.ctx, rt, .proceed);
        m.start(scope, .auto, "", count, .{ .request = cont });
    }

    /// The model refused the prompt as too long.
    fn overflowed(ptr: *anyopaque, scope: *c.Scope, e: types.ModelError, cont: c.BeforeRequestCont) void {
        const m: *Compactor = @ptrCast(@alignCast(ptr));
        if (scope.compaction.reactive_used) return m.truncate(scope, e, cont);
        scope.compaction.reactive_used = true;
        m.start(scope, .reactive, "", 0, .{ .overflow = .{ .cont = cont, .err = e } });
    }

    /// Leaves out more of the oldest rounds; the log keeps them.
    fn truncate(m: *Compactor, scope: *c.Scope, e: types.ModelError, cont: c.BeforeRequestCont) void {
        const s = &scope.compaction;
        var arena: std.heap.ArenaAllocator = .init(m.rt.gpa);
        defer arena.deinit();
        const n = if (s.truncations < max_truncations) m.moreRounds(arena.allocator(), scope, e) catch 0 else 0;
        if (n == 0) return cont.func(cont.ctx, m.rt, .{ .fail = e });
        s.truncations += 1;
        s.dropped_rounds += @intCast(n);
        s.last_tokens = 0;
        cont.func(cont.ctx, m.rt, .restart);
    }

    fn moreRounds(m: *Compactor, a: Allocator, scope: *const c.Scope, e: types.ModelError) Allocator.Error!usize {
        const dropped = scope.compaction.dropped_rounds;
        const provider = if (scope.selection) |s| s.provider.id else std.mem.sliceTo(scope.model_key, '/');
        const all = try m.project(a, try history.normalize(a, try m.log.messagesFor(a, null, scope.recovery), provider));
        return roundsToDropAfterPreserved(a, all, dropped, tokenGap(e.provider_message orelse e.message));
    }

    /// `/compact`. The scope must be idle.
    pub fn compactNow(m: *Compactor, scope: *c.Scope, instructions: []const u8, cont: Cont) void {
        m.start(scope, .manual, instructions, 0, .{ .manual = cont });
    }

    fn start(m: *Compactor, scope: *c.Scope, trigger: Trigger, extra: []const u8, count: u64, waiting: Waiting) void {
        const j = m.rt.gpa.create(Job) catch return answer(m, scope, waiting, .{ .failed = "Out of memory." });
        j.* = .{ .m = m, .scope = scope, .trigger = trigger, .waiting = waiting, .arena = .init(m.rt.gpa), .count = count, .started_ms = util.monoMs(m.rt.io) };
        scope.retain();
        j.begin(extra) catch j.fail("Out of memory.");
    }
};

const Waiting = union(enum) {
    request: c.BeforeRequestCont,
    overflow: struct { cont: c.BeforeRequestCont, err: types.ModelError },
    manual: Cont,
};

/// Tells the caller how it ended.
fn answer(m: *Compactor, scope: *c.Scope, waiting: Waiting, o: Outcome) void {
    const s = &scope.compaction;
    switch (waiting) {
        .manual => |x| x.func(x.ctx, m.rt, o),
        .request => |x| {
            // A failure is not fatal: the request may still fit.
            if (o == .failed or o == .blocked) s.failures +|= 1;
            x.func(x.ctx, m.rt, if (o == .done) .restart else .proceed);
        },
        .overflow => |x| switch (o) {
            .done => x.cont.func(x.cont.ctx, m.rt, .restart),
            .blocked, .canceled => x.cont.func(x.cont.ctx, m.rt, .{ .fail = x.err }),
            .nothing, .failed => m.truncate(scope, x.err, x.cont),
        },
    }
}

/// One compaction, from the first hook to the last.
const Job = struct {
    m: *Compactor,
    scope: *c.Scope,
    trigger: Trigger,
    waiting: Waiting,
    arena: std.heap.ArenaAllocator,
    node: c.Runtime.Node = undefined,
    outcome: Outcome = .canceled,
    announced: bool = false,
    started_ms: i64,
    /// Tokens before.
    count: u64,
    extra: []const u8 = "",
    all: []const Message = &.{},
    parts: Split = undefined,

    // The summary request.
    selection: types.Selection = undefined,
    request: types.Request = undefined,
    with_tail: bool = false,
    strip_images: bool = false,
    retried: bool = false,
    truncations: u8 = 0,
    dropped: usize = 0,
    response: ?types.Response = null,
    failure: ?types.ModelError = null,

    // The new conversation.
    summary: []const u8 = "",
    messages: std.ArrayList(Message) = .empty,
    /// How many blocks of the first message were kept.
    context_len: usize = 0,
    note: ?[]const u8 = null,
    files: []File = &.{},
    /// Files whose content the preserved messages show.
    shown: []const []const u8 = &.{},
    access: ?Engine.Access = null,
    boundary: c.Uuid = undefined,
    after: u64 = 0,

    const File = struct { path: []const u8, text: ?[]const u8 = null, state: c.FileState.State = undefined };

    fn begin(j: *Job, extra: []const u8) Allocator.Error!void {
        const a = j.arena.allocator();
        j.extra = try a.dupe(u8, extra);
        const log = j.m.log;
        j.all = try log.messagesFor(a, null, j.scope.recovery);
        const nothing = lastAnswer(j.all) == null;
        j.announce(!nothing or j.trigger == .manual);
        if (nothing) return j.finish(.nothing);
        if (j.trigger == .reactive) j.count = j.scope.compaction.request_tokens;
        if (j.trigger == .manual) {
            const tools = try j.scope.tools.specs(j.m.svc.registry, a);
            const provider = if (j.scope.selection) |s| s.provider.id else std.mem.sliceTo(j.scope.model_key, '/');
            const norm = try history.normalizeWithTools(a, j.all, provider, tools);
            j.count = tokens.request(&.{
                .session_id = "",
                .request_id = "",
                .system = j.m.system,
                .messages = try j.m.project(a, norm),
                .tools = tools,
                .cancel = &j.scope.cancel,
            });
        }
        j.parts = split(j.all, j.trigger);
        const input = try json.object(a, .{ .trigger = j.triggerName(), .custom_instructions = j.extra });
        j.fire(.PreCompact, input, afterPreHook);
    }

    /// QC knows only these two.
    fn triggerName(j: *const Job) []const u8 {
        return if (j.trigger == .auto) "auto" else "manual";
    }

    fn fire(j: *Job, event: c.HookEvent, input: json.Value, comptime next: fn (*Job, *const c.HookOutcome) Allocator.Error!void) void {
        const h = j.m.svc.hooks;
        h.fire(h.ptr, j.scope, event, input, .{ .ctx = j, .func = struct {
            fn on(ctx: ?*anyopaque, _: *c.Runtime, o: *const c.HookOutcome) void {
                const x: *Job = @ptrCast(@alignCast(ctx.?));
                next(x, o) catch x.fail("Out of memory.");
            }
        }.on });
    }

    /// The status frames of the main conversation.
    fn announce(j: *Job, on: bool) void {
        if (j.scope.agent_id != null or j.announced == on) return;
        j.announced = on;
        var v = json.object(j.arena.allocator(), .{ .type = "system", .subtype = "status" }) catch return;
        json.put(j.arena.allocator(), &v, "status", if (on) .{ .string = "compacting" } else .null) catch return;
        j.emit(.{ .system = v });
    }

    fn emit(j: *Job, f: c.Frame) void {
        const o = j.m.svc.output;
        o.emit(o.ptr, j.scope, f);
    }

    fn canceled(j: *Job) bool {
        return j.scope.cancel.requested();
    }

    fn afterPreHook(j: *Job, o: *const c.HookOutcome) Allocator.Error!void {
        if (j.canceled()) return j.finish(.canceled);
        const a = j.arena.allocator();
        if (o.stop or o.decision == .deny) return j.finish(.{ .blocked = try a.dupe(u8, if (o.stop) o.stop_reason else o.reason) });
        for (o.reminders) |r| j.extra = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ j.extra, if (j.extra.len > 0) "\n" else "", r });
        const p = j.m.svc.provider;
        try p.vtable.select(p.ptr, j.m.rt, a, .{
            .purpose = .compact,
            .session_id = j.scope.session_id,
            .agent_id = j.scope.agent_id,
            .turn_index = 0,
            .main_key = j.scope.modelKey(),
            // The model of an agent does not follow from the settings alone.
            // Between Turns, `main_key` names one of its own.
            .parent = if (j.scope.agent_id == null) null else if (j.scope.selection) |s| s.* else if (j.scope.model_key.len > 0) null else j.scope.inherited,
        }, &j.scope.cancel, .{ .ctx = j, .func = onSelect });
    }

    fn onSelect(ctx: *anyopaque, _: *c.Runtime, r: c.SelectResult) void {
        const j: *Job = @ptrCast(@alignCast(ctx));
        switch (r) {
            .ok => |s| {
                j.selection = s;
                j.with_tail = j.trigger != .reactive and j.parts.tail.len > 0 and tokens.messages(j.parts.tail) <= small_tail_tokens;
                j.ask() catch j.fail("Out of memory.");
            },
            .fail => |f| j.fail(if (f.detail.len > 0) f.detail else @errorName(f.err)),
        }
    }

    // ---- the summary --------------------------------------------------------

    fn ask(j: *Job) Allocator.Error!void {
        if (j.canceled()) return j.finish(.canceled);
        const a = j.arena.allocator();
        const base = j.all[0 .. j.parts.old.len + if (j.with_tail) j.parts.tail.len else 0];
        const provider = j.selection.provider.id;
        const tools = try j.scope.tools.specs(j.m.svc.registry, a);
        const base_norm = try j.m.project(a, try history.normalizeWithTools(a, base, provider, tools));
        const base_kept = try dropRounds(a, base_norm, j.dropped);
        const kept = if (j.strip_images) try stripImages(a, base_kept) else base_kept;
        const request_id = ids.newUuid(j.m.rt.io);
        const last = try textMessage(a, try directiveText(a, j.selection.model.id, j.extra, j.retried));
        j.request = .{
            .purpose = .compact,
            .session_id = j.scope.session_id,
            .request_id = try a.dupe(u8, &request_id),
            .system = j.m.system,
            .messages = try history.normalizeWithTools(a, try std.mem.concat(a, Message, &.{ kept, &.{last} }), provider, tools),
            .tools = tools,
            .cancel = &j.scope.cancel,
            .selection = &j.selection,
        };
        j.response = null;
        j.failure = null;
        const p = j.m.svc.provider;
        try p.vtable.inference(p.ptr, j.m.rt, a, j.selection, &j.request, .{ .ctx = j, .func = onEvent });
    }

    fn onEvent(ctx: *anyopaque, _: *c.Runtime, e: types.Event) void {
        const j: *Job = @ptrCast(@alignCast(ctx));
        switch (e) {
            .message_complete => |r| j.response = r,
            .failed => |f| j.failure = f,
            else => return,
        }
        j.later(answered);
    }

    /// Continues from the event loop.
    fn later(j: *Job, comptime f: fn (*Job) Allocator.Error!void) void {
        j.node = .{ .cont = j.cont(f) };
        j.m.rt.post(&j.node);
    }

    fn cont(j: *Job, comptime f: fn (*Job) Allocator.Error!void) c.Runtime.Cont {
        return .{ .ctx = j, .func = struct {
            fn on(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
                const x: *Job = @ptrCast(@alignCast(ctx.?));
                f(x) catch x.fail("Out of memory.");
            }
        }.on };
    }

    fn answered(j: *Job) Allocator.Error!void {
        if (j.canceled()) return j.finish(.canceled);
        const a = j.arena.allocator();
        if (j.failure) |e| {
            if (!j.strip_images and (e.kind == .prompt_too_long or recovery.isImageRefusalError(e)) and history.hasImages(j.request.messages)) {
                j.strip_images = true;
                return j.ask();
            }
            if (e.kind != .prompt_too_long) return j.fail(e.message);
            if (j.with_tail) {
                j.with_tail = false;
                return j.ask();
            }
            if (j.truncations == max_truncations) return j.fail(e.message);
            j.truncations += 1;
            const all = try j.m.project(a, try history.normalize(a, j.parts.old, j.selection.provider.id));
            const n = try roundsToDropAfterPreserved(a, all, j.dropped, tokenGap(e.provider_message orelse e.message));
            if (n == 0) return j.fail(e.message);
            j.dropped += n;
            return j.ask();
        }
        // Tool calls are ignored; nothing runs during a compaction.
        var text: std.ArrayList(u8) = .empty;
        const r = j.response.?;
        // The history must not be replaced by an apology.
        if (r.stop_reason == .refusal) return j.fail("The model refused to write a summary.");
        for (r.blocks) |b| if (b == .text) try text.appendSlice(a, b.text.text);
        // Cut off before the summary began: there is only a draft.
        const only_draft = r.stop_reason == .max_tokens and std.mem.find(u8, text.items, "<summary>") == null;
        j.summary = (if (only_draft) null else try parseSummary(a, text.items)) orelse {
            if (j.retried) return j.fail(if (only_draft) "The summary was cut off by the output limit." else "The model returned an empty summary.");
            j.retried = true;
            return j.ask();
        };
        try j.assemble();
    }

    // ---- the new conversation -----------------------------------------------

    fn assemble(j: *Job) Allocator.Error!void {
        const a = j.arena.allocator();
        const transcript = if (j.m.store) |s| s.path() else null;
        var first: std.ArrayList(Block) = .empty;
        const keep_startup = j.m.project_messages == null;
        try first.appendSlice(a, try keptContext(a, j.all, j.parts.old.len, keep_startup));
        j.context_len = first.items.len;
        if (first.items.len > 0) {
            const last = &first.items[first.items.len - 1];
            if (last.* == .text and std.mem.endsWith(u8, last.text.text, "\n</system-reminder>")) {
                last.text.text = try std.mem.concat(a, u8, &.{ last.text.text, "\n" });
            }
        }
        try first.append(a, .{ .text = .{ .text = try summaryMessage(a, j.summary, transcript, j.parts.unanswered.len == 0) } });
        if (j.parts.tail.len > 0) {
            j.note = if (j.with_tail) seen_text else unseen_text;
            try first.append(a, .{ .text = .{ .text = j.note.? } });
        }
        try j.messages.append(a, .{ .role = .user, .blocks = first.items });
        try j.messages.appendSlice(a, j.parts.tail);
        try j.messages.appendSlice(a, j.parts.unanswered);
        j.after = try postCompactTokens(a, j.messages.items, j.context_len);
        if (j.after >= j.count) return j.fail("The summary is not shorter than the conversation.");

        // Files that the agent used last come back, unless it still sees them.
        j.shown = try shownFiles(a, j.parts.tail, j.scope.cwd);
        var buf: [restore_files * 4][]const u8 = undefined;
        var files: std.ArrayList(File) = .empty;
        // As in QC, only for the main conversation.
        if (j.scope.agent_id == null) for (j.scope.read_state.recent(&buf)) |path| {
            if (files.items.len == restore_files) break;
            if (!listed(j.shown, path)) try files.append(a, .{ .path = try a.dupe(u8, path) });
        };
        j.files = files.items;
        j.access = .init(j.m.engine, j.scope);
        try j.m.rt.spawn(j.cont(commit), readFiles, j);
    }

    fn readFiles(_: Allocator, j: *Job) c.Runtime.Result {
        const a = j.arena.allocator();
        for (j.files) |*f| j.readFile(a, f) catch {};
        return .{};
    }

    fn readFile(j: *Job, a: Allocator, f: *File) !void {
        const ext = std.fs.path.extension(f.path);
        if (image_mod.isExtension(ext) or pdf_mod.isExtension(ext)) return;
        const io = j.m.rt.io;
        const facts = try permission_paths.resolve(a, io, f.path);
        if (try j.access.?.read(a, facts) != .automatic) return;
        const t = try text_file.read(a, io, f.path);
        if (t.not_text != null) return;
        if (notebook_mod.isExtension(ext)) {
            const cells = notebook_mod.parseForRead(a, t.content) catch return;
            const rendered = try notebook_mod.renderPlainText(a, cells);
            if (tokens.text(rendered) > restore_file_tokens) return;
            f.text = rendered;
            f.state = .{ .hash = text_file.hash(t.content), .mtime_ms = t.mtime_ms, .full = true };
            return;
        }
        var out: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, t.content, '\n');
        var n: u32 = 1;
        var used: u64 = 0;
        var whole = true;
        while (lines.next()) |line| : (n += 1) {
            used += tokens.text(line) + 2;
            if (used > restore_file_tokens) {
                whole = false;
                break;
            }
            try out.print(a, "{s}{d}\t{s}", .{ if (n > 1) "\n" else "", n, line });
        }
        if (n == 1) return; // not even the first line fits
        if (!whole) try out.print(a, "\n\n[Only the first {d} lines are shown. Use the Read tool for the rest.]", .{n - 1});
        f.text = out.items;
        f.state = .{ .hash = text_file.hash(t.content), .mtime_ms = t.mtime_ms, .full = whole, .not_in_context = !whole };
    }

    fn commit(j: *Job) Allocator.Error!void {
        const a = j.arena.allocator();
        if (j.canceled()) return j.finish(.canceled);
        var restored: std.ArrayList(Block) = .empty;
        var restored_tokens: u64 = 0;
        for (j.files) |*f| if (f.text) |text| {
            const input = try json.object(a, .{ .file_path = f.path });
            const pair = [2]Block{
                .{ .text = .{ .text = try std.fmt.allocPrint(a, "<system-reminder>\nCalled the Read tool with the following input: {s}\n</system-reminder>", .{try json.stringify(a, input)}) } },
                .{ .text = .{ .text = try std.fmt.allocPrint(a, "<system-reminder>\nResult of calling the Read tool:\n{s}\n</system-reminder>", .{text}) } },
            };
            const cost = tokens.blocks(&pair);
            if (restored_tokens + cost > restore_total_tokens) {
                f.text = null;
                continue;
            }
            restored_tokens += cost;
            try restored.appendSlice(a, &pair);
        };
        if (restored.items.len > 0) {
            try j.messages.append(a, .{ .role = .user, .blocks = restored.items });
        }

        const log = j.m.log;
        const old_tip = log.vtable.tip(log.ptr);
        // What follows counts only after the second mark.
        if (log.vtable.mark) |mark| try mark(log.ptr, null);
        const now = std.Io.Clock.real.now(j.m.rt.io).toMilliseconds();
        const uuids = try a.alloc(c.Uuid, j.messages.items.len);
        for (uuids) |*u| u.* = ids.newUuid(j.m.rt.io);
        j.boundary = ids.newUuid(j.m.rt.io);
        const after = j.after;
        const summarized = j.parts.old.len + if (j.with_tail) j.parts.tail.len else 0;
        const kept = j.parts.tail.len + j.parts.unanswered.len;
        const duration = util.monoMs(j.m.rt.io) - j.started_ms;
        try log.vtable.append(log.ptr, .{
            .uuid = j.boundary,
            .parent = null,
            .timestamp_ms = now,
            .message = .{ .role = .user, .blocks = &.{} },
            .meta = .{ .kind = .compact_boundary, .boundary = try json.object(a, .{
                .trigger = j.triggerName(),
                .preTokens = j.count,
                .postTokens = after,
                .messagesSummarized = summarized,
                .durationMs = duration,
                .logicalParentUuid = @as(?[]const u8, if (old_tip) |*u| u else null),
            }) },
        });
        var parent = j.boundary;
        for (j.messages.items, uuids, 0..) |x, uuid, i| {
            try log.vtable.append(log.ptr, .{
                .uuid = uuid,
                .parent = parent,
                .timestamp_ms = now,
                .message = x,
                .meta = .{ .kind = if (i == 0) .compact_summary else .message, .synthetic = i > kept },
            });
            parent = uuid;
        }
        if (log.vtable.mark) |mark| try mark(log.ptr, j.boundary);

        const s = &j.scope.compaction;
        s.last_tokens = 0;
        s.last_estimate = 0;
        s.dropped_rounds = 0;
        s.failures = 0;
        if (j.trigger == .auto) {
            s.rapid_refills = if (s.turns_since != null and s.turns_since.? < rapid_turns) s.rapid_refills + 1 else 0;
            s.turns_since = 0;
        } else {
            s.rapid_refills = 0;
            s.turns_since = null;
        }
        s.fresh = true;
        try j.rememberFiles();

        j.announce(false);
        if (j.scope.agent_id == null) {
            var meta = try json.object(a, .{
                .trigger = j.triggerName(),
                .pre_tokens = j.count,
                .post_tokens = after,
                .messages_summarized = summarized,
                .duration_ms = duration,
            });
            if (kept > 0) try json.put(a, &meta, "preserved_segment", try json.object(a, .{
                .head_uuid = @as([]const u8, &uuids[1]),
                .anchor_uuid = @as([]const u8, &uuids[0]),
                .tail_uuid = @as([]const u8, &uuids[kept]),
            }));
            const r = j.response.?;
            j.emit(.{ .system = try json.object(a, .{
                .type = "system",
                .subtype = "compact_boundary",
                .compact_metadata = meta,
                .usage = .{ .context_usage_ratio = r.context_usage_ratio },
                .modelRequestIds = .{r.request_id},
            }) });
        }
        const first = j.messages.items[0].blocks;
        for (first[j.context_len..], 0..) |b, i| j.emit(.{ .user = .{ .block = b, .uuid = ids.derive(uuids[0], @intCast(i)), .timestamp_ms = now, .synthetic = true } });
        log.vtable.barrier(log.ptr, j.cont(written));
    }

    /// The agent only knows files that are still in the conversation.
    fn rememberFiles(j: *Job) Allocator.Error!void {
        const a = j.arena.allocator();
        const known = &j.scope.read_state;
        const Kept = struct { path: []const u8, state: c.FileState.State };
        var kept: std.ArrayList(Kept) = .empty;
        var it = known.map.iterator();
        while (it.next()) |e| if (listed(j.shown, e.key_ptr.*)) try kept.append(a, .{ .path = try a.dupe(u8, e.key_ptr.*), .state = e.value_ptr.state });
        known.clear();
        // The latest goes in last, so that the order of use survives.
        var i = j.files.len;
        while (i > 0) {
            i -= 1;
            const f = j.files[i];
            if (f.text != null) try known.put(f.path, f.state);
        }
        for (kept.items) |k| try known.put(k.path, k.state);
    }

    fn written(j: *Job) Allocator.Error!void {
        const a = j.arena.allocator();
        j.fire(.PostCompact, try json.object(a, .{ .trigger = j.triggerName(), .compact_summary = j.summary }), afterPostHook);
    }

    fn afterPostHook(j: *Job, o: *const c.HookOutcome) Allocator.Error!void {
        try j.remind(o);
        j.fire(.SessionStart, try json.object(j.arena.allocator(), .{ .source = "compact" }), afterStartHook);
    }

    fn afterStartHook(j: *Job, o: *const c.HookOutcome) Allocator.Error!void {
        try j.remind(o);
        if (j.m.retell) |x| try j.add(try x.func(x.ptr, j.arena.allocator(), j.all));
        j.finish(.{ .done = .{ .before = j.count, .after = j.after } });
    }

    fn remind(j: *Job, o: *const c.HookOutcome) Allocator.Error!void {
        return j.add(o.reminders);
    }

    /// Puts texts behind the summary.
    fn add(j: *Job, list: []const []const u8) Allocator.Error!void {
        const log = j.m.log;
        const before = try log.vtable.messages(log.ptr, j.arena.allocator(), null);
        for (list) |r| if (!mentions(before, r)) try log.vtable.append(log.ptr, .{
            .uuid = ids.newUuid(j.m.rt.io),
            .parent = log.vtable.tip(log.ptr),
            .timestamp_ms = std.Io.Clock.real.now(j.m.rt.io).toMilliseconds(),
            .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = r } }} },
            .meta = .{ .synthetic = true },
        });
    }

    // ---- end ----------------------------------------------------------------

    fn fail(j: *Job, message: []const u8) void {
        if (j.canceled()) return j.finish(.canceled);
        j.finish(.{ .failed = message });
    }

    fn finish(j: *Job, o: Outcome) void {
        j.outcome = o;
        j.announce(false);
        if (j.access) |x| x.deinit();
        // The provider may still be inside this job's arena.
        j.node = .{ .cont = .{ .ctx = j, .func = end } };
        j.m.rt.post(&j.node);
    }

    fn end(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const j: *Job = @ptrCast(@alignCast(ctx.?));
        answer(j.m, j.scope, j.waiting, j.outcome);
        j.scope.release();
        j.arena.deinit();
        rt.gpa.destroy(j);
    }
};

// ---- tests ------------------------------------------------------------------

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn say(comptime role: types.Role, comptime s: []const u8) Message {
    return .{ .role = role, .blocks = &.{.{ .text = .{ .text = s } }} };
}
fn result(comptime id: []const u8) Message {
    return .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .tool_use_id = id, .content = .{ .string = "r" } } }} };
}

test "compact: thresholds" {
    const l: Limits = .{};
    try expectEqual(167_000, l.threshold(200_000, 64_000));
    try expectEqual(95_000, l.threshold(128_000, 32_000));
    try expectEqual(43_000, l.threshold(60_000, 4_000));
    try expectEqual(21_000, l.threshold(32_000, 4_000));
    try expectEqual(12_000, l.threshold(32_000, 32_000));
    try expectEqual(7_500, l.threshold(20_000, 32_000));
    try expectEqual(0, l.threshold(0, 32_000));
    try expectEqual(931_000, l.threshold(1_000_000, 32_000));
    try expectEqual(43_000, (Limits{ .window = 60_000 }).threshold(200_000, 4_000));
    try expectEqual(90_000, (Limits{ .percent = 50 }).threshold(200_000, 64_000));
    try expectEqual(167_000, (Limits{ .percent = 99 }).threshold(200_000, 64_000));
}

test "compact: what is preserved" {
    const all = [_]Message{ say(.user, "q"), say(.assistant, "a1"), result("1"), say(.assistant, "a2"), result("2"), say(.user, "next") };
    const s = split(&all, .auto);
    try expect(s.old.len == 3 and s.tail.len == 2 and s.unanswered.len == 1);
    const manual = split(&all, .manual);
    try expect(manual.old.len == 3 and manual.tail.len == 3 and manual.unanswered.len == 0);
    const single = split(all[0..3], .auto);
    try expect(single.old.len == 3 and single.tail.len == 0 and single.unanswered.len == 0);
}

test "compact: files that the preserved messages show" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const read = struct {
        fn read(al: Allocator, id: []const u8, input: []const u8) !Block {
            return .{ .tool_use = .{ .id = id, .name = "Read", .input = try json.parse(al, input) } };
        }
    }.read;
    const tail = [_]Message{
        .{ .role = .assistant, .blocks = &.{
            try read(a, "1", "{\"file_path\":\"/w/a\"}"),
            try read(a, "2", "{\"file_path\":\"./sub/../b\"}"),
            try read(a, "3", "{\"file_path\":\"/w/unchanged\"}"),
            try read(a, "4", "{\"file_path\":\"/w/failed\"}"),
            try read(a, "5", "{}"),
        } },
        .{ .role = .user, .blocks = &.{
            .{ .tool_result = .{ .tool_use_id = "1", .content = .{ .string = "1\tx" } } },
            .{ .tool_result = .{ .tool_use_id = "2", .content = .{ .string = "1\ty" } } },
            .{ .tool_result = .{ .tool_use_id = "3", .content = .{ .string = unchanged_text } } },
            .{ .tool_result = .{ .tool_use_id = "4", .content = .{ .string = "no" }, .is_error = true } },
            .{ .tool_result = .{ .tool_use_id = "5", .content = .{ .string = "no" }, .is_error = true } },
        } },
    };
    const got = try shownFiles(a, &tail, "/w");
    try expectEqual(2, got.len);
    try expect(listed(got, "/w/a") and listed(got, "/w/b") and !listed(got, "/w/other/b"));
}

test "compact: dropping rounds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = [_]Message{ say(.user, "aaaaaaaa"), say(.assistant, "bbbb"), result("1"), say(.assistant, "c"), result("2"), say(.assistant, "d") };
    const starts = try rounds(a, &all);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 3, 5 }, starts);
    try expectEqual(1, roundsToDrop(&all, starts, null));
    try expectEqual(1, roundsToDrop(&all, starts, 2));
    try expectEqual(2, roundsToDrop(&all, starts, 3));
    try expectEqual(3, roundsToDrop(&all, starts, 1000));
    try expectEqual(0, roundsToDrop(all[0..1], starts[0..1], null));
    const rest = try dropRounds(a, &all, 2);
    try expect(rest.len == 4 and rest[0].role == .user and rest[1].role == .assistant);
    try expectEqualStrings(truncated_text, rest[0].blocks[0].text.text);
}

test "compact: token gap in error messages" {
    const T = struct { []const u8, ?u64 };
    for ([_]T{
        .{ "Please reduce your prompt; it contains 137,500 tokens which exceeds the limit 135000", 2500 },
        .{ "prompt is too long: 205000 tokens > 200000 maximum", 5000 },
        .{ "Input tokens exceed the configured limit of 272,000 tokens. Your messages resulted in 280,123 tokens.", 8123 },
        .{ "This model's maximum context length is exceeded", null },
        .{ "Request payload size exceeds the limit: 1048576 bytes", null },
        .{ "10 tokens is below the limit 20", null },
    }) |x| try expectEqual(x[1], tokenGap(x[0]));
}

test "compact: reading a summary" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct { []const u8, ?[]const u8 };
    for ([_]T{
        .{ "<analysis>a</analysis>\n<summary>\nSUM\n\n\nline\n</summary>", "Summary:\nSUM\n\nline" },
        .{ "<analysis>open <summary>x</summary>", "Summary:\nx" },
        .{ "plain", "plain" },
        .{ "talk <analysis>kept</analysis>", "talk <analysis>kept</analysis>" },
        .{ "<summary>cut", "<summary>cut" },
        .{ " \n", null },
    }) |x| {
        const got = try parseSummary(a, x[0]);
        if (x[1]) |want| try expectEqualStrings(want, got.?) else try expect(got == null);
    }
}

test "compact: the request" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "qwen3-max", "p/Qwen", "x:qwen.2", "qmodel_latest" }) |m| try expect(usesShortDirective(m));
    for ([_][]const u8{ "gpt-5", "myqwen3", "qwenish", "" }) |m| try expect(!usesShortDirective(m));
    const plain = try directiveText(a, "m", "", false);
    try expect(std.mem.find(u8, plain, "{{") == null and std.mem.find(u8, plain, "Additional Instructions:") == null);
    try expect(std.mem.find(u8, plain, "\n\n\n") == null);
    const with = try directiveText(a, "qwen3", " keep names\n", true);
    try expect(std.mem.find(u8, with, "\n\nAdditional Instructions:\nkeep names\n\n") != null);
    try expect(std.mem.endsWith(u8, with, "the work that it asks for."));
}

test "compact: contextBlocks skips per-turn @ attachments and keeps bypass reminder" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const blocks = [_]Block{
        .{ .text = .{ .text = "<system-reminder>\n# Environment\n</system-reminder>\n" } },
        .{ .text = .{ .text = "<system-reminder>\nToday's date is 2026-01-02.\n</system-reminder>\n" } },
        .{ .text = .{ .text = "<system-reminder>\n[tool_use: Read { path: \"/w/a.txt\" }]\n[tool_result: <content>\nhi\n</content>]\n</system-reminder>\n" } },
        .{ .text = .{ .text = "Note: The file /w/a.txt was too large and has been truncated to the first 1 lines.\n" } },
        .{ .text = .{ .text = "<system-reminder>\n[tool_use: Read { path: \"/w/pic.png\" }]\n[tool_result: image attached below]\n</system-reminder>" } },
        .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "iVBORw0KGgo=" } } },
        .{ .text = .{ .text = "[Image: source: pic.png]\n" } },
        .{ .text = .{ .text = "<system-reminder>\n[tool_use: Read { path: \"/w/doc.pdf\" }]\n[tool_result: PDF doc.pdf (1.2 KB, 3 pages) rendered as page images below]\n</system-reminder>" } },
        .{ .image = .{ .base64 = .{ .media_type = "image/jpeg", .data = "/9j/4AAQ" } } },
        .{ .image = .{ .base64 = .{ .media_type = "image/jpeg", .data = "/9j/4AAQ" } } },
        .{ .text = .{ .text = recovery.omitted_image_placeholder } },
        .{ .text = .{ .text = "The image `/w/bad.png` was not attached because its pixel data could not be decoded completely.\n" } },
        .{ .text = .{ .text = "<system-reminder>\nWhile bypass permissions mode is active:\n</system-reminder>\n" } },
        .{ .text = .{ .text = "check @a.txt @pic.png" } },
    };
    const msgs = [_]Message{.{ .role = .user, .blocks = &blocks }};
    const kept = try contextBlocks(arena.allocator(), &msgs, false);
    try expectEqual(3, kept.len);
    try std.testing.expect(std.mem.startsWith(u8, kept[2].text.text, "<system-reminder>\nWhile bypass"));

    // Legacy startup instruction blocks are omitted when keep_startup=false and preserved when keep_startup=true.
    const with_startup = [_]Block{
        .{ .text = .{ .text = "<system-reminder>\n# Environment\n</system-reminder>\n" } },
        .{ .text = .{ .text = "<system-reminder>\nCodebase and user instructions are shown below. Be sure to adhere to these instructions. IMPORTANT: These instructions OVERRIDE any default behavior and you MUST follow them exactly as written.\n\nOLD\n</system-reminder>\n" } },
        .{ .text = .{ .text = "<system-reminder>\nAs you answer the user's questions, you can use the following context:\n# modelDecisionRules\n- /a: rule\n</system-reminder>\n\n" } },
        .{ .text = .{ .text = "<system-reminder>\nToday's date is 2026-01-02.\n</system-reminder>\n" } },
        .{ .text = .{ .text = "hi" } },
    };
    const legacy_msgs = [_]Message{.{ .role = .user, .blocks = &with_startup }};
    const without_startup = try contextBlocks(arena.allocator(), &legacy_msgs, false);
    try expectEqual(2, without_startup.len);
    try std.testing.expect(std.mem.startsWith(u8, without_startup[1].text.text, "<system-reminder>\nToday's date"));
    const with_kept = try contextBlocks(arena.allocator(), &legacy_msgs, true);
    try expectEqual(4, with_kept.len);
}

test "compact: a session of QC still says where it is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const where = "<system-reminder>\n# Environment\n</system-reminder>\n";
    const msgs = [_]Message{
        say(.user, "from QC"),
        say(.assistant, "one"),
        .{ .role = .user, .blocks = &.{ .{ .text = .{ .text = where } }, .{ .text = .{ .text = "from here" } } } },
        say(.assistant, "two"),
        say(.user, "more"),
    };
    const kept = try keptContext(a, &msgs, 4, false);
    try expectEqual(1, kept.len);
    try expectEqualStrings(where, kept[0].text.text);
    try expectEqual(0, (try keptContext(a, &msgs, 2, false)).len); // it stays by itself
    const rest = try dropRounds(a, &msgs, 2);
    try expectEqualStrings(where, rest[0].blocks[0].text.text);
}

test "compact: roundsToDropAfterPreserved excludes preserved startup context from round 0" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big_inst = try a.alloc(u8, 8_000);
    @memset(big_inst, 'a');
    const inst_block = try std.fmt.allocPrint(a, "<system-reminder>\nCodebase and user instructions are shown below. Be sure to adhere to these instructions. IMPORTANT: These instructions OVERRIDE any default behavior and you MUST follow them exactly as written.\n\n{s}\n</system-reminder>\n", .{big_inst});
    const pad = try a.alloc(u8, 400);
    @memset(pad, 'b');
    const msgs = [_]Message{
        .{ .role = .user, .blocks = &.{
            .{ .text = .{ .text = "<system-reminder>\n# Environment\n</system-reminder>\n" } },
            .{ .text = .{ .text = inst_block } },
            .{ .text = .{ .text = "hi" } },
        } },
        .{ .role = .assistant, .blocks = &.{.{ .text = .{ .text = pad } }} },
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = pad } }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = .{ .text = pad } }} },
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = pad } }} },
    };
    // Gap is 150 tokens: round 0 alone frees only "hi" (~1 token) because
    // contextBlocks (including big_inst) is kept verbatim by dropRounds, so
    // more than 1 round must be dropped.
    try expectEqual(@as(usize, 2), try roundsToDropAfterPreserved(a, &msgs, 0, 150));
}

test "compact: inline images are stripped for the summary request" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const img_result = try json.parse(a, "[{\"type\":\"text\",\"text\":\"ok\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"iVBORw0KGgo=\"}}]");
    const got = try stripImages(a, &.{
        .{ .role = .user, .blocks = &.{ .{ .text = .{ .text = "hi" } }, .{ .image = .{ .base64 = .{ .media_type = "image/png", .data = "iVBORw0KGgo=" } } } } },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{ .tool_use_id = "1", .content = img_result } }} },
    });
    try expectEqualStrings(image_placeholder, got[0].blocks[1].text.text);
    const items = got[1].blocks[0].tool_result.content.array.items;
    try expectEqualStrings("ok", json.str(items[0], "text"));
    try expectEqualStrings(image_placeholder, json.str(items[1], "text"));
}

test "compact: split keeps combined goal_state and sibling system reminders in tail" {
    const tool_result = Message{ .role = .user, .blocks = &.{.{ .tool_result = .{ .tool_use_id = "t1", .content = .{ .string = "ok" } } }} };
    const combined_reminder = Message{ .role = .user, .blocks = &.{
        .{ .text = .{ .text = "<system-reminder>\nPlan mode is active.\n</system-reminder>\n" } },
        .{ .text = .{ .text = goal_templates.goal_state_reminder_prefix ++ " — do NOT create it again.\n</system-reminder>\n" } },
    } };
    const msgs = [_]Message{
        say(.user, "start"),
        say(.assistant, "step 1"),
        say(.user, "next"),
        say(.assistant, "calling tool"),
        tool_result,
        combined_reminder,
    };
    const parts = split(&msgs, .auto);
    try expectEqual(@as(usize, 0), parts.unanswered.len);
    try expectEqual(@as(usize, 3), parts.tail.len);

    // A genuine user message appended after the reminders still stays in unanswered.
    const msgs_with_user = [_]Message{
        say(.user, "start"),
        say(.assistant, "step 1"),
        say(.user, "next"),
        say(.assistant, "calling tool"),
        tool_result,
        combined_reminder,
        say(.user, "real follow-up"),
    };
    const parts2 = split(&msgs_with_user, .auto);
    try expectEqual(@as(usize, 1), parts2.unanswered.len);
    try expectEqual(@as(usize, 3), parts2.tail.len);
}

test "compact: postCompactTokens excludes retained startup context blocks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big_skills = try a.alloc(u8, 12_000);
    @memset(big_skills, 's');
    const msgs = [_]Message{
        .{ .role = .user, .blocks = &.{
            .{ .text = .{ .text = "<system-reminder>\n# Environment\n</system-reminder>\n" } },
            .{ .text = .{ .text = big_skills } },
            .{ .text = .{ .text = "Summary:\nshort" } },
        } },
        say(.assistant, "ok"),
    };
    const counted = try postCompactTokens(a, &msgs, 2);
    const full = tokens.messages(&msgs);
    try expect(full > 3_000);
    try expect(counted < 20);
    try expectEqual(tokens.messages(&.{ say(.user, "Summary:\nshort"), say(.assistant, "ok") }), counted);
}

test "compact: Limits.fromSettings reads compression.autoCompact.maxConsecutiveFailures" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = std.process.Environ.Map.init(a);

    const makeSettings = struct {
        fn f(alloc: Allocator, raw: []const u8) !settings_mod.Settings {
            return .{
                .merged = try json.parse(alloc, raw),
                .layers = .initFill(json.emptyObject()),
                .warnings = &.{},
            };
        }
    }.f;

    try expectEqual(@as(u32, 3), Limits.fromSettings(&env, try makeSettings(a, "{}")).max_failures);
    try expectEqual(@as(u32, 1), Limits.fromSettings(&env, try makeSettings(a, "{\"compression\":{\"autoCompact\":{\"maxConsecutiveFailures\":1}}}")).max_failures);
    try expectEqual(@as(u32, 0), Limits.fromSettings(&env, try makeSettings(a, "{\"compression\":{\"autoCompact\":{\"maxConsecutiveFailures\":0}}}")).max_failures);
    try expectEqual(@as(u32, 0), Limits.fromSettings(&env, try makeSettings(a, "{\"compression\":{\"autoCompact\":{\"maxConsecutiveFailures\":-2}}}")).max_failures);
    try expectEqual(@as(u32, 2), Limits.fromSettings(&env, try makeSettings(a, "{\"compression\":{\"autoCompact\":{\"maxConsecutiveFailures\":1.5}}}")).max_failures);
    try expectEqual(std.math.maxInt(u32), Limits.fromSettings(&env, try makeSettings(a, "{\"compression\":{\"autoCompact\":{\"maxConsecutiveFailures\":99999999999999999999}}}")).max_failures);
    try expectEqual(@as(u32, 3), Limits.fromSettings(&env, try makeSettings(a, "{\"compression\":{\"autoCompact\":{\"maxConsecutiveFailures\":\"bad\"}}}")).max_failures);
}

test "compact: contextBlocks skips reply-language reminders" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env_block = "<system-reminder>\n# Environment\n</system-reminder>\n";
    const lang_block = try language_mod.render(a, "Chinese", false);
    const msgs = [_]Message{
        .{ .role = .user, .blocks = &.{
            .{ .text = .{ .text = env_block } },
            .{ .text = .{ .text = lang_block } },
            .{ .text = .{ .text = "hi" } },
        } },
    };
    const kept = try contextBlocks(a, &msgs, false);
    try expectEqual(@as(usize, 1), kept.len);
    try expectEqualStrings(env_block, kept[0].text.text);
}
