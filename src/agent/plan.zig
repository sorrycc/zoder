//! Session-scoped plan mode state, plan file slug management, and reminder
//! generation. Follows QC `plan/planStateManager.ts`, `plan/words.ts`,
//! `attachments/generators/plan-generators.ts`, and
//! `attachments/models/plan-attachments.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const paths = @import("../permission/paths.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Message = types.Message;

pub const turns_between_attachments: usize = 5;
pub const full_reminder_every_n: usize = 5;
pub const verify_reminder_interval: u32 = 10;
const max_slug_retries: usize = 10;

/// Markers embedded inside rendered `<system-reminder>` blocks so history scans
/// survive `--resume` and compaction without separate on-disk counters.
pub const plan_mode_marker = "Plan mode is active";
pub const plan_reentry_marker = "## Re-entering Plan Mode";
pub const plan_exit_marker = "## Exited Plan Mode";

pub const Phase4Variant = enum {
    control,
    trim,
    cut,
    cap,

    pub fn fromEnv(env: *const std.process.Environ.Map) Phase4Variant {
        const raw = util.trimSpace(util.getenv(env, "QODER_PLAN_PHASE4_VARIANT"));
        if (std.mem.eql(u8, raw, "trim")) return .trim;
        if (std.mem.eql(u8, raw, "cut")) return .cut;
        if (std.mem.eql(u8, raw, "cap")) return .cap;
        return .control;
    }
};

pub const ReminderOptions = struct {
    /// True for a human user prompt; false for tool continuations.
    is_human_turn: bool = true,
    /// True when EnterPlanMode/ExitPlanMode are registered (SDK or prompt tool).
    has_plan_tools: bool = false,
    /// True when the Agent tool can spawn Explore/Plan subagents in plan mode.
    agent_available: bool = false,
};

/// Single source of truth for session plan lifecycle and plan file naming.
pub const PlanState = struct {
    gpa: Allocator,
    plans_dir: []u8,
    active: bool = false,
    has_exited: bool = false,
    needs_exit_attachment: bool = false,
    reentry_pending: bool = false,
    turns_since_exit: u32 = 0,
    phase4_variant: Phase4Variant = .control,
    slug: ?[]u8 = null,
    approved_plan_path: ?[]u8 = null,
    /// Random state seeded on first slug generation.
    rng: ?std.Random.DefaultPrng = null,

    pub fn init(gpa: Allocator, plans_dir: []const u8, phase4_variant: Phase4Variant) Allocator.Error!PlanState {
        return .{
            .gpa = gpa,
            .plans_dir = try gpa.dupe(u8, plans_dir),
            .phase4_variant = phase4_variant,
        };
    }

    pub fn deinit(p: *PlanState) void {
        if (p.slug) |s| p.gpa.free(s);
        if (p.approved_plan_path) |s| p.gpa.free(s);
        p.gpa.free(p.plans_dir);
    }

    pub fn enter(p: *PlanState) void {
        p.active = true;
        // Rapid exit -> enter cancels a pending exit notice.
        p.needs_exit_attachment = false;
        if (p.has_exited) p.reentry_pending = true;
    }

    /// Marks an already-active resumed plan iteration active without triggering
    /// a spurious re-entry reminder when an earlier plan iteration had exited.
    pub fn resumeActive(p: *PlanState) void {
        p.active = true;
        p.needs_exit_attachment = false;
    }

    pub fn exit(p: *PlanState) void {
        p.active = false;
        p.needs_exit_attachment = true;
        p.has_exited = true;
        p.turns_since_exit = 0;
    }

    pub fn setApprovedPlanPath(p: *PlanState, path: []const u8) Allocator.Error!void {
        const copy = try p.gpa.dupe(u8, path);
        if (p.approved_plan_path) |old| p.gpa.free(old);
        p.approved_plan_path = copy;
    }

    /// Allocates a fresh slug when entering a new plan iteration after a prior exit.
    pub fn beginNewPlanIteration(p: *PlanState, io: Io) Allocator.Error!bool {
        if (!p.has_exited) return false;
        const next = try p.uniqueSlug(io);
        const changed = if (p.slug) |old| !std.mem.eql(u8, old, next) else true;
        if (p.slug) |old| p.gpa.free(old);
        p.slug = next;
        return changed;
    }

    /// Lazily generates and caches `{adjective}-{noun}-{animal}`.
    pub fn getSlug(p: *PlanState, io: Io) Allocator.Error![]const u8 {
        if (p.slug) |s| return s;
        p.slug = try p.uniqueSlug(io);
        return p.slug.?;
    }

    pub fn setSlug(p: *PlanState, slug: []const u8) Allocator.Error!void {
        const copy = try p.gpa.dupe(u8, slug);
        if (p.slug) |old| p.gpa.free(old);
        p.slug = copy;
    }

    /// Absolute path `{plans_dir}/{slug}.md`.
    pub fn planFilePath(p: *PlanState, a: Allocator, io: Io) Allocator.Error![]const u8 {
        const slug = try p.getSlug(io);
        return std.fs.path.join(a, &.{ p.plans_dir, try std.fmt.allocPrint(a, "{s}.md", .{slug}) });
    }

    pub fn consumeExitFlag(p: *PlanState) bool {
        const val = p.needs_exit_attachment;
        p.needs_exit_attachment = false;
        return val;
    }

    pub fn consumeReentryFlag(p: *PlanState) bool {
        const val = p.reentry_pending;
        p.reentry_pending = false;
        return val;
    }

    /// Recovers the plan slug from a resumed transcript (from EnterPlanMode's
    /// structured payload or from an earlier plan reminder's path under
    /// `plans_dir`). For non-forked resumes, follows QC
    /// `extractActivePlanSlugFromMessages`: ignores forked-in history and stops
    /// when an approved main-agent ExitPlanMode or plan_mode_exit record is
    /// newer than the last plan entry so an approved plan file is not reused.
    /// When `forked` is true, copies any existing plan content into a freshly
    /// allocated slug file so the fork does not overwrite the source session's
    /// plan file.
    pub fn restoreFromEntries(p: *PlanState, a: Allocator, io: Io, entries: []const c.Entry, forked: bool) Allocator.Error!void {
        return p.restoreFromEntriesWithEvents(a, io, entries, &.{}, forked);
    }

    pub fn restoreFromEntriesWithEvents(
        p: *PlanState,
        a: Allocator,
        io: Io,
        entries: []const c.Entry,
        plan_events: []const c.PlanAttachmentEvent,
        forked: bool,
    ) Allocator.Error!void {
        if (hasExitedPlanModeInHistory(a, entries, plan_events)) {
            p.has_exited = true;
        }
        if (!forked) {
            const active = try extractActivePlanSlugFromEntries(a, io, entries, plan_events, p.plans_dir) orelse return;
            try p.setSlug(active);
            return;
        }
        const recovered = try extractPlanSlugFromEntries(a, io, entries, p.plans_dir) orelse return;
        const source_path = try std.fs.path.join(a, &.{ p.plans_dir, try std.fmt.allocPrint(a, "{s}.md", .{recovered}) });
        const content = util.readFile(a, io, source_path, 4 << 20) orelse return;
        if (util.trimSpace(content).len == 0) return;
        const target_path = try p.planFilePath(a, io);
        Io.Dir.cwd().createDirPath(io, p.plans_dir) catch return;
        util.writeFile(io, target_path, content) catch {};
    }

    /// Collects any plan reminders due right now (reentry + periodic plan_mode,
    /// or exit + 10-turn verify reminder).
    pub fn reminders(p: *PlanState, a: Allocator, io: Io, messages: []const Message, opts: ReminderOptions) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (p.active) {
            // Discard any stale exit flag while active.
            _ = p.consumeExitFlag();
            const plan_path = try p.planFilePath(a, io);
            const hist = scanHistory(messages);
            const same_plan_path = if (hist.last_plan_file_path) |last|
                last.len > 0 and paths.same(last, plan_path)
            else
                false;
            if (!hist.found_plan_attachment or !same_plan_path or hist.turn_count >= turns_between_attachments) {
                const count = countPlanAttachmentsSinceLastExit(messages) + 1;
                const full = !same_plan_path or (count % full_reminder_every_n) == 1;
                const exists = util.exists(io, plan_path);
                const is_reentry = p.consumeReentryFlag();
                if (is_reentry and exists) {
                    try out.append(a, try formatReentry(a, plan_path, opts.has_plan_tools));
                }
                try out.append(a, try formatPlanReminder(a, .{
                    .full = full,
                    .plan_file_path = plan_path,
                    .plan_exists = exists,
                    .has_plan_tools = opts.has_plan_tools,
                    .agent_available = opts.agent_available,
                    .phase4_variant = p.phase4_variant,
                }));
            }
            return out.items;
        }

        // Not active: emit one-shot exit reminder when exiting after at least
        // one turn has occurred, or when the resumed transcript still ends with
        // an active plan reminder.
        const exit_pending = p.consumeExitFlag();
        if (messages.len > 0) {
            const from_history = scanHistory(messages).found_plan_attachment;
            if (exit_pending or from_history) {
                if (from_history and !p.has_exited) {
                    p.has_exited = true;
                    p.turns_since_exit = 0;
                }
                const plan_path: []const u8 = if (p.slug != null) try p.planFilePath(a, io) else "";
                const exists = plan_path.len > 0 and util.exists(io, plan_path);
                try out.append(a, try formatExit(a, plan_path, exists));
            }
        } else if (exit_pending) {
            // Mode left plan before any turn ran (e.g. initialize overriding CLI
            // flag); do not treat this as a completed plan cycle.
            p.has_exited = false;
            p.turns_since_exit = 0;
        }

        // Post-exit verification reminder: every 10 human turns after exit.
        if (opts.is_human_turn and p.has_exited) {
            p.turns_since_exit += 1;
            if (p.turns_since_exit > 0 and p.turns_since_exit % verify_reminder_interval == 0) {
                try out.append(a, try formatVerifyReminder(a));
            }
        }
        return out.items;
    }

    /// Re-injection directly after compaction (`post-compact-finalize.ts`).
    pub fn postCompactReminder(p: *PlanState, a: Allocator, io: Io, opts: ReminderOptions) Allocator.Error!?[]const u8 {
        if (!p.active) return null;
        const plan_path = try p.planFilePath(a, io);
        const exists = util.exists(io, plan_path);
        return try formatPlanReminder(a, .{
            .full = true,
            .plan_file_path = plan_path,
            .plan_exists = exists,
            .has_plan_tools = opts.has_plan_tools,
            .agent_available = opts.agent_available,
            .phase4_variant = p.phase4_variant,
        });
    }

    fn uniqueSlug(p: *PlanState, io: Io) Allocator.Error![]u8 {
        var scratch: std.heap.ArenaAllocator = .init(p.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var slug = try p.randomSlug(io);
        for (0..max_slug_retries) |_| {
            const candidate = try std.fs.path.join(a, &.{ p.plans_dir, try std.fmt.allocPrint(a, "{s}.md", .{slug}) });
            if (!util.exists(io, candidate)) return slug;
            p.gpa.free(slug);
            slug = try p.randomSlug(io);
        }
        return slug;
    }

    fn randomSlug(p: *PlanState, io: Io) Allocator.Error![]u8 {
        if (p.rng == null) {
            var seed: u64 = 0;
            io.random(std.mem.asBytes(&seed));
            p.rng = std.Random.DefaultPrng.init(seed);
        }
        const r = p.rng.?.random();
        const adj = adjectives[r.uintLessThan(usize, adjectives.len)];
        const noun = nouns[r.uintLessThan(usize, nouns.len)];
        const animal = animals[r.uintLessThan(usize, animals.len)];
        return std.fmt.allocPrint(p.gpa, "{s}-{s}-{s}", .{ adj, noun, animal });
    }
};

// ---- history scanning -------------------------------------------------------

const HistoryScan = struct {
    turn_count: usize = 0,
    found_plan_attachment: bool = false,
    last_plan_file_path: ?[]const u8 = null,
};

fn isSystemReminder(text: []const u8) bool {
    return std.mem.startsWith(u8, util.trimSpace(text), "<system-reminder>");
}

fn containsMarker(m: Message, marker: []const u8) bool {
    if (m.role != .user) return false;
    for (m.blocks) |b| if (b == .text) {
        if (isSystemReminder(b.text.text) and std.mem.find(u8, b.text.text, marker) != null) return true;
    };
    return false;
}

fn extractBetween(text: []const u8, prefix: []const u8, suffix: []const u8) ?[]const u8 {
    const start_at = std.mem.find(u8, text, prefix) orelse return null;
    const rest = text[start_at + prefix.len ..];
    const end_at = std.mem.find(u8, rest, suffix) orelse return null;
    const candidate = util.trimSpace(rest[0..end_at]);
    return if (candidate.len > 0) candidate else null;
}

/// Extracts the plan file path embedded in a rendered `plan_mode` or
/// `plan_mode_reentry` reminder block, or null if the reminder carries none.
fn extractReminderPlanPath(text: []const u8) ?[]const u8 {
    const patterns = [_][2][]const u8{
        .{ "Read-only except plan file (", ")." },
        .{ "If you write a plan file, only ", " is writable." },
        .{ "A plan file already exists at ", ". You can read" },
        .{ "You should create your plan at ", " using the Write tool." },
        .{ "A plan file exists at ", " from your previous planning session." },
    };
    for (patterns) |pat| {
        if (extractBetween(text, pat[0], pat[1])) |path| return path;
    }
    return null;
}

fn isToolResultMessage(m: Message) bool {
    if (m.role != .user) return false;
    for (m.blocks) |b| if (b == .tool_result) return true;
    return false;
}

fn isHumanPromptMessage(m: Message) bool {
    if (m.role != .user or isToolResultMessage(m)) return false;
    for (m.blocks) |b| switch (b) {
        .text => |t| if (!isSystemReminder(t.text) and util.trimSpace(t.text).len > 0) return true,
        .image => return true,
        else => {},
    };
    return false;
}

/// Scans `messages` backward up to the last `plan_mode_exit` or `plan_mode`
/// reminder, counting human prompts since that reminder and recording the
/// last reminded plan file path. Mirrors QC `planHistory()` in
/// `plan-generators.ts`.
fn scanHistory(messages: []const Message) HistoryScan {
    var turn_count: usize = 0;
    var found_reentry = false;
    var last_path: ?[]const u8 = null;
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        const m = messages[i];
        if (m.role != .user) continue;
        // Check reminders inside user messages (they may be combined into a
        // user prompt message or live in a synthetic user message).
        var saw_exit = false;
        var saw_plan = false;
        var saw_reentry = false;
        var plan_path: ?[]const u8 = null;
        var reentry_path: ?[]const u8 = null;
        for (m.blocks) |b| if (b == .text and isSystemReminder(b.text.text)) {
            if (std.mem.find(u8, b.text.text, plan_exit_marker) != null) saw_exit = true;
            if (std.mem.find(u8, b.text.text, plan_mode_marker) != null) {
                saw_plan = true;
                plan_path = extractReminderPlanPath(b.text.text);
            }
            if (std.mem.find(u8, b.text.text, plan_reentry_marker) != null) {
                saw_reentry = true;
                reentry_path = extractReminderPlanPath(b.text.text);
            }
        };
        if (saw_exit) break;
        if (saw_plan) {
            return .{
                .turn_count = turn_count,
                .found_plan_attachment = true,
                .last_plan_file_path = last_path orelse plan_path,
            };
        }
        if (saw_reentry) {
            found_reentry = true;
            if (last_path == null) last_path = reentry_path;
        }
        if (!found_reentry and isHumanPromptMessage(m)) turn_count += 1;
    }
    return .{
        .turn_count = turn_count,
        .found_plan_attachment = found_reentry,
        .last_plan_file_path = last_path,
    };
}

fn countPlanAttachmentsSinceLastExit(messages: []const Message) usize {
    var count: usize = 0;
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        const m = messages[i];
        if (m.role != .user) continue;
        var saw_exit = false;
        for (m.blocks) |b| if (b == .text and isSystemReminder(b.text.text)) {
            if (std.mem.find(u8, b.text.text, plan_exit_marker) != null) saw_exit = true;
            if (std.mem.find(u8, b.text.text, plan_mode_marker) != null) count += 1;
        };
        if (saw_exit) break;
    }
    return count;
}

const PlanToolKind = enum { enter, exit };

/// Resolves the `toolUseResult` entry for `block_idx`, handling both zoder's
/// per-block `structured` slice and QC's single-line multi-result JSON array.
fn structuredAt(structured: []const ?json.Value, block_idx: usize) ?json.Value {
    if (structured.len == 1) if (structured[0]) |only| if (only == .array) {
        return if (block_idx < only.array.items.len) only.array.items[block_idx] else null;
    };
    return if (block_idx < structured.len) structured[block_idx] else null;
}

fn isApprovedMainExitResult(v: json.Value) bool {
    if (v != .object) return false;
    if (json.boolean(v, "isAgent")) return false;
    return std.mem.eql(u8, json.str(v, "status"), "approved");
}

fn hasExitedPlanModeInHistory(a: Allocator, entries: []const c.Entry, plan_events: []const c.PlanAttachmentEvent) bool {
    for (plan_events) |ev| {
        if (ev.kind == .exit) return true;
    }
    var exit_ids: std.StringHashMapUnmanaged(void) = .empty;
    for (entries) |e| {
        if (e.meta.forked) continue;
        if (e.message.role == .user and containsMarker(e.message, plan_exit_marker)) return true;
        if (e.message.role == .assistant) {
            for (e.message.blocks) |b| if (b == .tool_use and std.mem.eql(u8, b.tool_use.name, "ExitPlanMode")) {
                exit_ids.put(a, b.tool_use.id, {}) catch {};
            };
        }
    }
    if (exit_ids.count() == 0) return false;
    for (entries) |e| {
        if (e.meta.forked or e.message.role != .user) continue;
        for (e.message.blocks, 0..) |b, idx| {
            if (b == .tool_result and !b.tool_result.is_error and exit_ids.contains(b.tool_result.tool_use_id)) {
                if (structuredAt(e.meta.structured, idx)) |st| {
                    if (isApprovedMainExitResult(st)) return true;
                }
            }
        }
    }
    return false;
}

fn latestPlanEventFor(
    a: Allocator,
    io: Io,
    real_plans: []const u8,
    plan_events: []const c.PlanAttachmentEvent,
    after_uuid: ?c.Uuid,
) Allocator.Error!?struct { slug: ?[]const u8 } {
    var j = plan_events.len;
    while (j > 0) {
        j -= 1;
        const ev = plan_events[j];
        const matches = if (after_uuid) |u|
            (ev.after_uuid != null and std.mem.eql(u8, &ev.after_uuid.?, &u))
        else
            ev.after_uuid == null;
        if (!matches) continue;
        if (ev.kind == .exit) return .{ .slug = null };
        return .{ .slug = try slugIfInsidePlansDir(a, io, real_plans, ev.plan_file_path) };
    }
    return null;
}

/// Finds the plan draft still active on the main thread of the current session.
/// Mirrors QC `extractActivePlanSlugFromMessages` in `planStateManager.ts`:
/// forked-in history is ignored, a `plan_mode_exit` attachment/reminder or an
/// approved main-agent ExitPlanMode result means no draft is active, and the
/// most recent plan record decides on its own without falling back to older
/// records.
fn extractActivePlanSlugFromEntries(
    a: Allocator,
    io: Io,
    entries: []const c.Entry,
    plan_events: []const c.PlanAttachmentEvent,
    plans_dir: []const u8,
) Allocator.Error!?[]const u8 {
    const plans_facts = try paths.resolve(a, io, plans_dir);
    const real_plans = plans_facts.real orelse plans_facts.lexical;

    var plan_tool_kinds: std.StringHashMapUnmanaged(PlanToolKind) = .empty;
    for (entries) |e| {
        if (e.meta.forked or e.message.role != .assistant) continue;
        for (e.message.blocks) |b| if (b == .tool_use) {
            if (std.mem.eql(u8, b.tool_use.name, "EnterPlanMode")) {
                try plan_tool_kinds.put(a, b.tool_use.id, .enter);
            } else if (std.mem.eql(u8, b.tool_use.name, "ExitPlanMode")) {
                try plan_tool_kinds.put(a, b.tool_use.id, .exit);
            }
        };
    }

    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const e = entries[i];

        // Check QC plan attachments recorded chronologically after `entries[i]`.
        if (try latestPlanEventFor(a, io, real_plans, plan_events, e.uuid)) |decided| {
            return decided.slug;
        }

        if (e.meta.forked or e.message.role != .user) continue;

        // Check plan reminders embedded in this user entry (newest block wins).
        var bi = e.message.blocks.len;
        while (bi > 0) {
            bi -= 1;
            const b = e.message.blocks[bi];
            switch (b) {
                .text => |t| {
                    if (!isSystemReminder(t.text)) continue;
                    if (std.mem.find(u8, t.text, plan_exit_marker) != null) return null;
                    if (std.mem.find(u8, t.text, plan_reentry_marker) != null or std.mem.find(u8, t.text, plan_mode_marker) != null) {
                        const candidate = extractReminderPlanPath(t.text) orelse
                            extractPrefixedPlanPath(a, t.text, plans_dir) orelse
                            return null;
                        return try slugIfInsidePlansDir(a, io, real_plans, candidate);
                    }
                },
                .tool_result => |tr| {
                    if (tr.is_error) continue;
                    const kind = plan_tool_kinds.get(tr.tool_use_id) orelse continue;
                    const st = structuredAt(e.meta.structured, bi);
                    switch (kind) {
                        .exit => {
                            if (st) |v| if (isApprovedMainExitResult(v)) return null;
                            continue;
                        },
                        .enter => {
                            const payload = if (st) |v| json.str(v, "payload") else "";
                            return try slugIfInsidePlansDir(a, io, real_plans, payload);
                        },
                    }
                },
                else => {},
            }
        }
    }

    if (try latestPlanEventFor(a, io, real_plans, plan_events, null)) |decided| {
        return decided.slug;
    }
    return null;
}

/// Recovers the latest plan slug from a source session for `--fork-session`.
/// Mirrors QC `extractPlanSlugFromMessages` in `planStateManager.ts`.
fn extractPlanSlugFromEntries(a: Allocator, io: Io, entries: []const c.Entry, plans_dir: []const u8) Allocator.Error!?[]const u8 {
    const plans_facts = try paths.resolve(a, io, plans_dir);
    const real_plans = plans_facts.real orelse plans_facts.lexical;

    var enter_ids: std.StringHashMapUnmanaged(void) = .empty;
    for (entries) |e| if (e.message.role == .assistant) {
        for (e.message.blocks) |b| if (b == .tool_use and std.mem.eql(u8, b.tool_use.name, "EnterPlanMode")) {
            try enter_ids.put(a, b.tool_use.id, {});
        };
    };

    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const e = entries[i];
        if (e.message.role != .user) continue;
        for (e.message.blocks, 0..) |b, idx| {
            if (b == .tool_result and !b.tool_result.is_error and enter_ids.contains(b.tool_result.tool_use_id)) {
                if (structuredAt(e.meta.structured, idx)) |st| {
                    const payload = json.str(st, "payload");
                    if (try slugIfInsidePlansDir(a, io, real_plans, payload)) |slug| return slug;
                }
            }
        }
    }

    i = entries.len;
    while (i > 0) {
        i -= 1;
        const e = entries[i];
        if (e.message.role != .user) continue;
        for (e.message.blocks) |b| if (b == .text and isSystemReminder(b.text.text)) {
            if (std.mem.find(u8, b.text.text, plan_mode_marker) == null) continue;
            if (extractPrefixedPlanPath(a, b.text.text, plans_dir)) |candidate| {
                if (try slugIfInsidePlansDir(a, io, real_plans, candidate)) |slug| return slug;
            }
        };
    }
    return null;
}

fn extractPrefixedPlanPath(a: Allocator, text: []const u8, plans_dir: []const u8) ?[]const u8 {
    const prefix = std.fmt.allocPrint(a, "{s}/", .{std.mem.trimEnd(u8, plans_dir, "/")}) catch return null;
    const at = std.mem.find(u8, text, prefix) orelse return null;
    const rest = text[at..];
    const end = std.mem.find(u8, rest, ".md") orelse return null;
    return rest[0 .. end + 3];
}

fn slugIfInsidePlansDir(a: Allocator, io: Io, real_plans: []const u8, candidate: []const u8) Allocator.Error!?[]const u8 {
    if (candidate.len == 0 or !std.fs.path.isAbsolute(candidate)) return null;
    const facts = try paths.resolve(a, io, candidate);
    const real = facts.real orelse return null;
    const rel = paths.below(real_plans, real) orelse return null;
    if (rel.len == 0 or std.mem.findScalar(u8, rel, '/') != null) return null;
    if (!std.mem.endsWith(u8, rel, ".md")) return null;
    const slug = rel[0 .. rel.len - 3];
    return if (slug.len > 0) slug else null;
}

// ---- reminder formatting ----------------------------------------------------

const FormatOptions = struct {
    full: bool,
    plan_file_path: []const u8,
    plan_exists: bool,
    has_plan_tools: bool,
    agent_available: bool,
    phase4_variant: Phase4Variant,
};

fn formatPlanReminder(a: Allocator, o: FormatOptions) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<system-reminder>\n");
    if (!o.full) {
        if (o.has_plan_tools) {
            try out.print(
                a,
                "Plan mode is active (a work state — NOT a permission mode). " ++
                    "Read-only except plan file ({s}). " ++
                    "To exit plan mode: call ExitPlanMode (works at any time, a completed plan is NOT required). " ++
                    "Follow 5-phase workflow. " ++
                    "End turns with ExitPlanMode (for plan approval). " ++
                    "Never ask about plan approval via text.",
                .{o.plan_file_path},
            );
        } else {
            try out.print(
                a,
                "Plan mode is active. Read-only mode: do not modify project files, run non-read-only commands, or change system state. " ++
                    "If you write a plan file, only {s} is writable. " ++
                    "Explore the codebase and reply with your implementation plan.",
                .{o.plan_file_path},
            );
        }
        try out.appendSlice(a, "\n</system-reminder>\n");
        return out.items;
    }

    const plan_file_info = if (o.plan_exists)
        try std.fmt.allocPrint(a, "A plan file already exists at {s}. You can read it and make incremental edits using the Edit tool.", .{o.plan_file_path})
    else
        try std.fmt.allocPrint(a, "No plan file exists yet. You should create your plan at {s} using the Write tool.", .{o.plan_file_path});

    if (o.has_plan_tools) {
        try out.print(
            a,
            "Plan mode is active (a work state — NOT a permission mode). " ++
                "The user indicated that they do not want you to execute yet — you MUST NOT make any edits " ++
                "(with the exception of the plan file mentioned below), run any non-readonly tools " ++
                "(including changing configs or making commits), or otherwise make any changes to the system. " ++
                "This supercedes any other instructions you have received.\n\n" ++
                "**Exit:** Call ExitPlanMode at any time to exit plan mode. " ++
                "A completed plan is NOT required.\n\n" ++
                "## Plan File Info:\n{s}\n" ++
                "You should build your plan incrementally by writing to or editing this file. " ++
                "NOTE that this is the only file you are allowed to edit — other than this you are only allowed to take READ-ONLY actions.\n\n" ++
                "## Plan Workflow\n\n" ++
                "{s}\n\n" ++
                "{s}\n\n" ++
                "### Phase 3: Review\n" ++
                "Goal: Review the plan(s) from Phase 2 and ensure alignment with the user's intentions.\n" ++
                "1. Read the critical files you identified during exploration to deepen your understanding\n" ++
                "2. Ensure that the plans align with the user's original request\n\n" ++
                "{s}\n\n" ++
                "### Phase 5: Call ExitPlanMode\n" ++
                "At the very end of your turn, once you are happy with your final plan file - " ++
                "you should always call ExitPlanMode to indicate to the user that you are done planning.\n" ++
                "Do NOT ask about plan approval in text — use ExitPlanMode to request plan approval.",
            .{
                plan_file_info,
                phase1Instructions(o.agent_available),
                phase2Instructions(o.agent_available),
                phase4Instructions(o.phase4_variant),
            },
        );
    } else {
        try out.print(
            a,
            "Plan mode is active. " ++
                "The user indicated that they do not want you to execute yet — you MUST NOT make any edits to the project " ++
                "(only the session plan file mentioned below may be written), run any non-readonly tools " ++
                "(including changing configs or making commits), or otherwise make any changes to the system. " ++
                "This supercedes any other instructions you have received.\n\n" ++
                "## Plan File Info:\n{s}\n" ++
                "NOTE that this is the only file you are allowed to edit — other than this you are only allowed to take READ-ONLY actions.\n\n" ++
                "## Plan Workflow\n\n" ++
                "{s}\n\n" ++
                "{s}\n\n" ++
                "### Phase 3: Review\n" ++
                "Goal: Review your plan and ensure alignment with the user's intentions.\n" ++
                "1. Read the critical files you identified during exploration to deepen your understanding\n" ++
                "2. Ensure that the plan aligns with the user's original request\n\n" ++
                "{s}\n\n" ++
                "Present your final implementation plan clearly in your response.",
            .{
                plan_file_info,
                phase1Instructions(false),
                phase2Instructions(false),
                phase4Instructions(o.phase4_variant),
            },
        );
    }
    try out.appendSlice(a, "\n</system-reminder>\n");
    return out.items;
}

fn phase1Instructions(agent_available: bool) []const u8 {
    if (!agent_available) {
        return "### Phase 1: Initial Understanding\n" ++
            "Goal: Gain a comprehensive understanding of the user's request by reading through code.\n\n" ++
            "1. Focus on understanding the user's request and the code associated with their request. Actively search for existing functions, utilities, and patterns that can be reused — avoid proposing new code when suitable implementations already exist.\n\n" ++
            "2. Read and explore the relevant files directly to efficiently understand the codebase.";
    }
    return "### Phase 1: Initial Understanding\n" ++
        "Goal: Gain a comprehensive understanding of the user's request by reading through code. Critical: In this phase you should only use the Explore subagent type.\n\n" ++
        "1. Focus on understanding the user's request and the code associated with their request. Actively search for existing functions, utilities, and patterns that can be reused — avoid proposing new code when suitable implementations already exist.\n\n" ++
        "2. Launch up to 3 Explore agents in parallel to efficiently explore the codebase.";
}

fn phase2Instructions(agent_available: bool) []const u8 {
    if (!agent_available) {
        return "### Phase 2: Design\n" ++
            "Goal: Design an implementation approach based on the user's intent and your exploration results from Phase 1.\n\n" ++
            "- Provide comprehensive background context from Phase 1 exploration including filenames and code path traces\n" ++
            "- Describe requirements and constraints\n" ++
            "- Produce a detailed implementation plan";
    }
    return "### Phase 2: Design\n" ++
        "Goal: Design an implementation approach.\n\n" ++
        "Launch a `Plan` agent to design the implementation based on the user's intent and your exploration results from Phase 1.";
}

fn phase4Instructions(variant: Phase4Variant) []const u8 {
    return switch (variant) {
        .trim => "### Phase 4: Final Plan\n" ++
            "Goal: Write a concise final plan to the plan file.\n" ++
            "- One-line **Context**: what this change does and why\n" ++
            "- List of files to modify (paths only)\n" ++
            "- Reusable functions/utilities found (with file paths)\n" ++
            "- Verification: single command to test end-to-end",
        .cut => "### Phase 4: Final Plan\n" ++
            "Goal: Write a minimal plan to the plan file. NO Context or Background section.\n" ++
            "- One line per file change (path: what changes)\n" ++
            "- Single verification command\n" ++
            "- Good plans are under 40 lines — be ruthlessly concise",
        .cap => "### Phase 4: Final Plan\n" ++
            "Goal: Write an ultra-minimal plan to the plan file. NO Context. NO prose.\n" ++
            "- One bullet per file in `file:line` format\n" ++
            "- Single verification command\n" ++
            "- **Hard limit: 40 lines total** — every word must earn its place",
        .control => "### Phase 4: Final Plan\n" ++
            "Goal: Write your final plan to the plan file (the only file you can edit).\n" ++
            "- Begin with a **Context** section: explain why this change is being made — the problem or need it addresses, what prompted it, and the intended outcome\n" ++
            "- Include only your recommended approach, not all alternatives\n" ++
            "- Ensure that the plan file is concise enough to scan quickly, but detailed enough to execute effectively\n" ++
            "- Include the paths of critical files to be modified\n" ++
            "- Reference existing functions and utilities you found that should be reused, with their file paths\n" ++
            "- Include a verification section describing how to test the changes end-to-end",
    };
}

fn formatReentry(a: Allocator, plan_file_path: []const u8, has_plan_tools: bool) Allocator.Error![]const u8 {
    const ending = if (has_plan_tools)
        "4. Continue on with the plan process and most importantly you should always edit the plan file one way or the other before calling ExitPlanMode.\n\n"
    else
        "4. Continue on with the plan process and update the plan file before presenting your final plan.\n\n";
    return std.fmt.allocPrint(
        a,
        "<system-reminder>\n## Re-entering Plan Mode\n\n" ++
            "You are returning to plan mode after having previously exited it. " ++
            "A plan file exists at {s} from your previous planning session.\n\n" ++
            "**Before proceeding with any new planning, you should:**\n" ++
            "1. Read the existing plan file to understand what was previously planned\n" ++
            "2. Evaluate the user's current request against that plan\n" ++
            "3. Decide how to proceed:\n" ++
            "   - **Different task**: If the user's request is for a different task — even if it's similar or related — start fresh by overwriting the existing plan\n" ++
            "   - **Same task, continuing**: If this is explicitly a continuation or refinement of the exact same task, modify the existing plan while cleaning up outdated or irrelevant sections\n" ++
            "{s}" ++
            "Treat this as a fresh planning session. Do not assume the existing plan is relevant without evaluating it first.\n</system-reminder>\n",
        .{ plan_file_path, ending },
    );
}

fn formatExit(a: Allocator, plan_file_path: []const u8, plan_exists: bool) Allocator.Error![]const u8 {
    if (plan_exists and plan_file_path.len > 0) {
        return std.fmt.allocPrint(
            a,
            "<system-reminder>\n## Exited Plan Mode\n\n" ++
                "You have exited plan mode. You can now make edits, run tools, and take actions.\n" ++
                "The plan file is at {s} — refer to it during implementation.\n</system-reminder>\n",
            .{plan_file_path},
        );
    }
    return a.dupe(
        u8,
        "<system-reminder>\n## Exited Plan Mode\n\n" ++
            "You have exited plan mode. You can now make edits, run tools, and take actions.\n</system-reminder>\n",
    );
}

fn formatVerifyReminder(a: Allocator) Allocator.Error![]const u8 {
    return a.dupe(
        u8,
        "<system-reminder>\nPlease verify the current plan before proceeding with implementation. " ++
            "Check that the plan is still accurate and complete.\n</system-reminder>\n",
    );
}

// ---- word lists (from QC packages/core/src/plan/words.ts) -------------------

// zig fmt: off
const adjectives = [_][]const u8{
    "amber", "ancient", "ardent", "azure", "bold", "brave", "bright", "calm",
    "clever", "coastal", "copper", "coral", "crisp", "daring", "dawn", "deep",
    "distant", "dusky", "eager", "early", "earnest", "elegant", "ember", "empty",
    "endless", "faint", "fierce", "final", "fluid", "flying", "fond", "forest",
    "fresh", "frosty", "gentle", "glacial", "gleaming", "golden", "graceful", "grand",
    "grassy", "grounded", "hollow", "humble", "hushed", "infinite", "inland", "inner",
    "iron", "jade", "jagged", "keen", "kindled", "lively", "lone", "lucid",
    "lunar", "mellow", "misty", "mossy", "mountain", "nimble", "noble", "northern",
    "ocean", "open", "pale", "patient", "peaceful", "peregrine", "plain", "polished",
    "proud", "quiet", "rapid", "rare", "remote", "rising", "rolling", "rosy",
    "rough", "rugged", "russet", "serene", "sharp", "shining", "silent", "silver",
    "sleek", "slim", "slow", "snowy", "soft", "solemn", "steady", "still",
    "stoic", "sturdy", "subtle", "swift", "tall", "tender", "tidal", "timeless",
    "tough", "tranquil", "verdant", "vivid", "wandering", "warm", "wild", "windy",
    "winter", "wise", "wistful",
};

const nouns = [_][]const u8{
    "alcove", "arch", "bay", "beacon", "bluff", "boulder", "brook", "canyon",
    "cave", "cliff", "cloud", "coast", "crest", "cove", "creek", "dale",
    "delta", "dune", "fjord", "flint", "forest", "glade", "glen", "gorge",
    "grove", "gulf", "harbor", "haven", "heath", "hill", "hollow", "horizon",
    "inlet", "island", "islet", "jungle", "lagoon", "lake", "ledge", "marsh",
    "meadow", "mesa", "mist", "moor", "mountain", "narrows", "oasis", "pebble",
    "peak", "pine", "plain", "plateau", "pool", "prairie", "quarry", "rapids",
    "ravine", "reef", "ridge", "river", "rock", "sea", "shoal", "shore",
    "slope", "spring", "stone", "storm", "stream", "summit", "swamp", "tide",
    "timber", "tor", "trail", "vale", "valley", "vault", "vent", "vista",
    "wave", "wilderness", "wood",
};

const animals = [_][]const u8{
    "asp", "bass", "bear", "bison", "bream", "buck", "bull", "carp",
    "char", "chub", "clam", "cod", "colt", "crane", "crow", "dace",
    "darter", "deer", "dory", "dove", "drake", "drum", "eagle", "eel",
    "egret", "elk", "erne", "falcon", "finch", "frog", "gannet", "grouse",
    "gudgeon", "gull", "hare", "hawk", "heron", "ibis", "karp", "kite",
    "lamprey", "lark", "linnet", "loach", "lynx", "marten", "merlin", "mink",
    "mole", "moorhen", "moose", "moth", "mullet", "muskrat", "newt", "osprey",
    "otter", "owl", "perch", "pigeon", "pike", "pintail", "plover", "puffin",
    "quail", "rail", "raven", "roach", "robin", "rudd", "salmon", "sandpiper",
    "shrew", "skua", "smew", "snipe", "sparrow", "sprat", "stag", "starling",
    "stickleback", "stoat", "stork", "swallow", "swan", "swift", "teal", "tench",
    "tern", "thrush", "trout", "vole", "wagtail", "warbler", "weasel", "widgeon",
    "wolf", "wren",
};
// zig fmt: on

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "plan: slug generation, iteration rotation, and resume recovery" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const plans_dir = try std.fs.path.join(a, &.{ root, "plans" });
    try Io.Dir.cwd().createDirPath(io, plans_dir);

    var state = try PlanState.init(testing.allocator, plans_dir, .control);
    defer state.deinit();
    const p1 = try state.planFilePath(a, io);
    try testing.expect(std.mem.startsWith(u8, p1, plans_dir));
    try testing.expect(std.mem.endsWith(u8, p1, ".md"));
    try testing.expectEqualStrings(p1, try state.planFilePath(a, io));

    // Rotating before exit is a no-op; after exit it allocates a slug.
    try testing.expect(!try state.beginNewPlanIteration(io));
    state.enter();
    state.exit();
    try testing.expect(state.has_exited);
    _ = try state.beginNewPlanIteration(io);

    // Resume recovery from EnterPlanMode structured payload.
    const saved_slug = "calm-river-otter";
    const saved_path = try std.fs.path.join(a, &.{ plans_dir, "calm-river-otter.md" });
    try util.writeFile(io, saved_path, "# My Plan\n");

    const assistant_blocks = [_]types.Block{.{ .tool_use = .{ .id = "call_1", .name = "EnterPlanMode", .input = json.emptyObject() } }};
    const user_blocks = [_]types.Block{.{ .tool_result = .{ .tool_use_id = "call_1", .content = .{ .string = "Entered plan mode." } } }};
    const structured = [_]?json.Value{try json.object(a, .{ .summary = "Switching to Plan mode", .payload = saved_path })};
    const entries = [_]c.Entry{
        .{ .uuid = undefined, .parent = null, .timestamp_ms = 1, .message = .{ .role = .assistant, .blocks = &assistant_blocks } },
        .{ .uuid = undefined, .parent = null, .timestamp_ms = 2, .message = .{ .role = .user, .blocks = &user_blocks }, .meta = .{ .structured = &structured } },
    };

    var resumed = try PlanState.init(testing.allocator, plans_dir, .control);
    defer resumed.deinit();
    try resumed.restoreFromEntries(a, io, &entries, false);
    try testing.expectEqualStrings(saved_slug, try resumed.getSlug(io));

    // Path traversal outside plans_dir is rejected.
    const bad_structured = [_]?json.Value{try json.object(a, .{ .summary = "x", .payload = "/etc/passwd" })};
    const bad_entries = [_]c.Entry{
        .{ .uuid = undefined, .parent = null, .timestamp_ms = 1, .message = .{ .role = .assistant, .blocks = &assistant_blocks } },
        .{ .uuid = undefined, .parent = null, .timestamp_ms = 2, .message = .{ .role = .user, .blocks = &user_blocks }, .meta = .{ .structured = &bad_structured } },
    };
    var bad = try PlanState.init(testing.allocator, plans_dir, .control);
    defer bad.deinit();
    try bad.restoreFromEntries(a, io, &bad_entries, false);
    try testing.expect(bad.slug == null);

    // Fork copies plan content to a new slug file.
    var forked = try PlanState.init(testing.allocator, plans_dir, .control);
    defer forked.deinit();
    try forked.restoreFromEntries(a, io, &entries, true);
    const forked_path = try forked.planFilePath(a, io);
    try testing.expect(!std.mem.eql(u8, saved_path, forked_path));
    try testing.expectEqualStrings("# My Plan\n", util.readFile(a, io, forked_path, 4096).?);
}

test "plan: reminder throttling, full/sparse cycling, reentry, exit, and verify" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const plans_dir = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "plans" });
    try Io.Dir.cwd().createDirPath(io, plans_dir);

    var state = try PlanState.init(testing.allocator, plans_dir, .control);
    defer state.deinit();
    try state.setSlug("amber-brook-fox");
    state.enter();

    var history: std.ArrayList(Message) = .empty;
    // 1st attachment -> full.
    const first = try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = true });
    try testing.expectEqual(1, first.len);
    try testing.expect(std.mem.find(u8, first[0], "## Plan Workflow") != null);
    try history.append(a, .{ .role = .user, .blocks = try a.dupe(types.Block, &.{ .{ .text = .{ .text = first[0] } }, .{ .text = .{ .text = "turn 1" } } }) });

    // Next 4 human turns are throttled.
    for (0..4) |_| {
        const none = try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = true });
        try testing.expectEqual(0, none.len);
        try history.append(a, .{ .role = .user, .blocks = try a.dupe(types.Block, &.{.{ .text = .{ .text = "next" } }}) });
    }
    // Tool results do not count as human turns.
    try history.append(a, .{ .role = .user, .blocks = try a.dupe(types.Block, &.{.{ .tool_result = .{ .tool_use_id = "t1", .content = .{ .string = "ok" } } }}) });
    try testing.expectEqual(0, (try state.reminders(a, io, history.items, .{ .is_human_turn = false, .has_plan_tools = true })).len);

    // 5th human turn -> 2nd attachment -> sparse.
    try history.append(a, .{ .role = .user, .blocks = try a.dupe(types.Block, &.{.{ .text = .{ .text = "turn 6" } }}) });
    const second = try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = true });
    try testing.expectEqual(1, second.len);
    try testing.expect(std.mem.find(u8, second[0], "## Plan Workflow") == null);
    try testing.expect(std.mem.find(u8, second[0], "Read-only except plan file") != null);

    // Exit emits one-shot exit reminder.
    state.exit();
    const exited = try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = true });
    try testing.expectEqual(1, exited.len);
    try testing.expect(std.mem.find(u8, exited[0], plan_exit_marker) != null);
    try history.append(a, .{ .role = .user, .blocks = try a.dupe(types.Block, &.{.{ .text = .{ .text = exited[0] } }}) });

    // 9 more human turns (total 10 since exit) -> verify reminder fires.
    for (0..8) |_| {
        try testing.expectEqual(0, (try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = true })).len);
    }
    const verify = try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = true });
    try testing.expectEqual(1, verify.len);
    try testing.expect(std.mem.find(u8, verify[0], "verify the current plan") != null);

    // Reentry with existing plan file emits reentry + full reminder.
    const plan_path = try state.planFilePath(a, io);
    try util.writeFile(io, plan_path, "# Old plan\n");
    state.enter();
    const reentry = try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = true });
    try testing.expectEqual(2, reentry.len);
    try testing.expect(std.mem.find(u8, reentry[0], plan_reentry_marker) != null);
    try testing.expect(std.mem.find(u8, reentry[1], "## Plan Workflow") != null);

    // Post-compaction always returns full reminder when active.
    const post = (try state.postCompactReminder(a, io, .{ .has_plan_tools = false })).?;
    try testing.expect(std.mem.find(u8, post, "## Plan Workflow") != null);
    try testing.expect(std.mem.find(u8, post, "ExitPlanMode") == null);

    // Exiting plan mode before any turn ran emits no exit reminder.
    var fresh = try PlanState.init(testing.allocator, plans_dir, .control);
    defer fresh.deinit();
    fresh.enter();
    fresh.exit();
    try testing.expectEqual(0, (try fresh.reminders(a, io, &.{}, .{ .is_human_turn = true })).len);
    try testing.expect(!fresh.has_exited);

    // Reentry after rotating to a non-existent slug consumes reentry_pending immediately
    // instead of firing it later once the new plan file is created.
    var rot = try PlanState.init(testing.allocator, plans_dir, .control);
    defer rot.deinit();
    rot.enter();
    rot.exit();
    _ = try rot.beginNewPlanIteration(io);
    rot.enter();
    const r1 = try rot.reminders(a, io, &.{}, .{ .is_human_turn = true });
    try testing.expectEqual(1, r1.len);
    try testing.expect(!rot.reentry_pending);
}

test "plan: resume ignores approved plan, forked entries, and invalid newest record" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const plans_dir = try std.fs.path.join(a, &.{ root, "plans" });
    try Io.Dir.cwd().createDirPath(io, plans_dir);

    const slug_a_path = try std.fs.path.join(a, &.{ plans_dir, "calm-river-otter.md" });
    const slug_b_path = try std.fs.path.join(a, &.{ plans_dir, "amber-brook-fox.md" });
    try util.writeFile(io, slug_a_path, "# Plan A\n");
    try util.writeFile(io, slug_b_path, "# Plan B\n");

    const id1: c.Uuid = "11111111-1111-4111-8111-111111111111".*;
    const id2: c.Uuid = "22222222-2222-4222-8222-222222222222".*;
    const id3: c.Uuid = "33333333-3333-4333-8333-333333333333".*;
    const id4: c.Uuid = "44444444-4444-4444-8444-444444444444".*;
    const id5: c.Uuid = "55555555-5555-4555-8555-555555555555".*;
    const id6: c.Uuid = "66666666-6666-4666-8666-666666666666".*;

    const enter_a_use = [_]types.Block{.{ .tool_use = .{ .id = "enter_a", .name = "EnterPlanMode", .input = json.emptyObject() } }};
    const enter_a_res = [_]types.Block{.{ .tool_result = .{ .tool_use_id = "enter_a", .content = .{ .string = "Entered." } } }};
    const enter_a_st = [_]?json.Value{try json.object(a, .{ .summary = "s", .payload = slug_a_path })};

    const exit_use = [_]types.Block{.{ .tool_use = .{ .id = "exit_1", .name = "ExitPlanMode", .input = json.emptyObject() } }};
    const exit_res = [_]types.Block{.{ .tool_result = .{ .tool_use_id = "exit_1", .content = .{ .string = "Approved." } } }};
    const exit_approved_st = [_]?json.Value{try json.object(a, .{ .status = "approved", .isAgent = false, .filePath = slug_a_path })};
    const exit_rejected_st = [_]?json.Value{try json.object(a, .{ .status = "rejected", .isAgent = false, .filePath = slug_a_path })};
    const exit_agent_st = [_]?json.Value{try json.object(a, .{ .status = "approved", .isAgent = true, .filePath = "" })};

    // 1. Approved main ExitPlanMode before exit reminder was written: do not reuse slug A.
    const approved_entries = [_]c.Entry{
        .{ .uuid = id1, .parent = null, .timestamp_ms = 1, .message = .{ .role = .assistant, .blocks = &enter_a_use } },
        .{ .uuid = id2, .parent = id1, .timestamp_ms = 2, .message = .{ .role = .user, .blocks = &enter_a_res }, .meta = .{ .structured = &enter_a_st } },
        .{ .uuid = id3, .parent = id2, .timestamp_ms = 3, .message = .{ .role = .assistant, .blocks = &exit_use } },
        .{ .uuid = id4, .parent = id3, .timestamp_ms = 4, .message = .{ .role = .user, .blocks = &exit_res }, .meta = .{ .structured = &exit_approved_st } },
    };
    var s_approved = try PlanState.init(testing.allocator, plans_dir, .control);
    defer s_approved.deinit();
    try s_approved.restoreFromEntries(a, io, &approved_entries, false);
    try testing.expect(s_approved.slug == null);
    try testing.expect(s_approved.has_exited);

    // 2. Rejected ExitPlanMode keeps slug A active.
    const rejected_entries = [_]c.Entry{
        approved_entries[0],
        approved_entries[1],
        approved_entries[2],
        .{ .uuid = id4, .parent = id3, .timestamp_ms = 4, .message = .{ .role = .user, .blocks = &exit_res }, .meta = .{ .structured = &exit_rejected_st } },
    };
    var s_rejected = try PlanState.init(testing.allocator, plans_dir, .control);
    defer s_rejected.deinit();
    try s_rejected.restoreFromEntries(a, io, &rejected_entries, false);
    try testing.expectEqualStrings("calm-river-otter", s_rejected.slug.?);
    try testing.expect(!s_rejected.has_exited);

    // 3. Subagent approved ExitPlanMode keeps main session's slug A active.
    const agent_exit_entries = [_]c.Entry{
        approved_entries[0],
        approved_entries[1],
        approved_entries[2],
        .{ .uuid = id4, .parent = id3, .timestamp_ms = 4, .message = .{ .role = .user, .blocks = &exit_res }, .meta = .{ .structured = &exit_agent_st } },
    };
    var s_agent = try PlanState.init(testing.allocator, plans_dir, .control);
    defer s_agent.deinit();
    try s_agent.restoreFromEntries(a, io, &agent_exit_entries, false);
    try testing.expectEqualStrings("calm-river-otter", s_agent.slug.?);

    // 4. Re-entering plan mode after approval recovers the newer slug B.
    const enter_b_use = [_]types.Block{.{ .tool_use = .{ .id = "enter_b", .name = "EnterPlanMode", .input = json.emptyObject() } }};
    const enter_b_res = [_]types.Block{.{ .tool_result = .{ .tool_use_id = "enter_b", .content = .{ .string = "Entered." } } }};
    const enter_b_st = [_]?json.Value{try json.object(a, .{ .summary = "s", .payload = slug_b_path })};
    const reentered_entries = [_]c.Entry{
        approved_entries[0],
        approved_entries[1],
        approved_entries[2],
        approved_entries[3],
        .{ .uuid = id5, .parent = id4, .timestamp_ms = 5, .message = .{ .role = .assistant, .blocks = &enter_b_use } },
        .{ .uuid = id6, .parent = id5, .timestamp_ms = 6, .message = .{ .role = .user, .blocks = &enter_b_res }, .meta = .{ .structured = &enter_b_st } },
    };
    var s_reentered = try PlanState.init(testing.allocator, plans_dir, .control);
    defer s_reentered.deinit();
    try s_reentered.restoreFromEntries(a, io, &reentered_entries, false);
    try testing.expectEqualStrings("amber-brook-fox", s_reentered.slug.?);
    try testing.expect(s_reentered.has_exited);

    // 5. Invalid newest EnterPlanMode path does not fall back to older valid slug A.
    const bad_st = [_]?json.Value{try json.object(a, .{ .summary = "s", .payload = "/etc/passwd" })};
    const bad_newest = [_]c.Entry{
        approved_entries[0],
        approved_entries[1],
        .{ .uuid = id5, .parent = id2, .timestamp_ms = 5, .message = .{ .role = .assistant, .blocks = &enter_b_use } },
        .{ .uuid = id6, .parent = id5, .timestamp_ms = 6, .message = .{ .role = .user, .blocks = &enter_b_res }, .meta = .{ .structured = &bad_st } },
    };
    var s_bad = try PlanState.init(testing.allocator, plans_dir, .control);
    defer s_bad.deinit();
    try s_bad.restoreFromEntries(a, io, &bad_newest, false);
    try testing.expect(s_bad.slug == null);

    // 6. Forked-in entries are ignored on non-forked resume.
    const forked_in = [_]c.Entry{
        .{ .uuid = id1, .parent = null, .timestamp_ms = 1, .message = .{ .role = .assistant, .blocks = &enter_a_use }, .meta = .{ .forked = true } },
        .{ .uuid = id2, .parent = id1, .timestamp_ms = 2, .message = .{ .role = .user, .blocks = &enter_a_res }, .meta = .{ .forked = true, .structured = &enter_a_st } },
    };
    var s_forked_in = try PlanState.init(testing.allocator, plans_dir, .control);
    defer s_forked_in.deinit();
    try s_forked_in.restoreFromEntries(a, io, &forked_in, false);
    try testing.expect(s_forked_in.slug == null);

    // 7. QC plan_mode_exit attachment event after EnterPlanMode prevents reusing slug A.
    const events = [_]c.PlanAttachmentEvent{.{ .kind = .exit, .after_uuid = id2 }};
    var s_qc_exit = try PlanState.init(testing.allocator, plans_dir, .control);
    defer s_qc_exit.deinit();
    try s_qc_exit.restoreFromEntriesWithEvents(a, io, approved_entries[0..2], &events, false);
    try testing.expect(s_qc_exit.slug == null);
    try testing.expect(s_qc_exit.has_exited);

    // 8. Multi-result QC user line storing toolUseResult as an array still detects approved ExitPlanMode.
    const multi_use = [_]types.Block{
        .{ .tool_use = .{ .id = "read_1", .name = "Read", .input = json.emptyObject() } },
        .{ .tool_use = .{ .id = "exit_1", .name = "ExitPlanMode", .input = json.emptyObject() } },
    };
    const multi_res = [_]types.Block{
        .{ .tool_result = .{ .tool_use_id = "read_1", .content = .{ .string = "ok" } } },
        .{ .tool_result = .{ .tool_use_id = "exit_1", .content = .{ .string = "Approved." } } },
    };
    var arr = json.emptyArray(a);
    try json.push(&arr, json.emptyObject());
    try json.push(&arr, try json.object(a, .{ .status = "approved", .isAgent = false, .filePath = slug_a_path }));
    const multi_st = [_]?json.Value{arr};
    const multi_entries = [_]c.Entry{
        approved_entries[0],
        approved_entries[1],
        .{ .uuid = id3, .parent = id2, .timestamp_ms = 3, .message = .{ .role = .assistant, .blocks = &multi_use } },
        .{ .uuid = id4, .parent = id3, .timestamp_ms = 4, .message = .{ .role = .user, .blocks = &multi_res }, .meta = .{ .structured = &multi_st } },
    };
    var s_multi = try PlanState.init(testing.allocator, plans_dir, .control);
    defer s_multi.deinit();
    try s_multi.restoreFromEntries(a, io, &multi_entries, false);
    try testing.expect(s_multi.slug == null);
    try testing.expect(s_multi.has_exited);
}

test "plan: changing plan file path immediately emits a full reminder" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const plans_dir = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "plans" });
    try Io.Dir.cwd().createDirPath(io, plans_dir);

    var state = try PlanState.init(testing.allocator, plans_dir, .control);
    defer state.deinit();
    try state.setSlug("amber-brook-fox");
    state.enter();

    var history: std.ArrayList(Message) = .empty;
    const first = try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = true });
    try testing.expectEqual(1, first.len);
    try testing.expect(std.mem.find(u8, first[0], "amber-brook-fox.md") != null);
    try history.append(a, .{ .role = .user, .blocks = try a.dupe(types.Block, &.{ .{ .text = .{ .text = first[0] } }, .{ .text = .{ .text = "turn 1" } } }) });

    // Same plan path is throttled on turn 2.
    try testing.expectEqual(0, (try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = true })).len);

    // Changing slug immediately bypasses the 5-turn throttle and sends a FULL reminder.
    try state.setSlug("calm-river-otter");
    const changed = try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = true });
    try testing.expectEqual(1, changed.len);
    try testing.expect(std.mem.find(u8, changed[0], "## Plan Workflow") != null);
    try testing.expect(std.mem.find(u8, changed[0], "calm-river-otter.md") != null);
    try history.append(a, .{ .role = .user, .blocks = try a.dupe(types.Block, &.{ .{ .text = .{ .text = changed[0] } }, .{ .text = .{ .text = "turn 2" } } }) });

    // Back to throttled now that the latest reminder matches the new path.
    try testing.expectEqual(0, (try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = true })).len);

    // Sparse no-tools reminder (plain -p) extracts the exact plan path instead of matching "Read-only mode".
    const plan_path = try state.planFilePath(a, io);
    const sparse_no_tools = try formatPlanReminder(a, .{
        .full = false,
        .plan_file_path = plan_path,
        .plan_exists = false,
        .has_plan_tools = false,
        .agent_available = false,
        .phase4_variant = .control,
    });
    try testing.expectEqualStrings(plan_path, extractReminderPlanPath(sparse_no_tools).?);
    try history.append(a, .{ .role = .user, .blocks = try a.dupe(types.Block, &.{ .{ .text = .{ .text = sparse_no_tools } }, .{ .text = .{ .text = "turn 3" } } }) });
    try testing.expectEqual(0, (try state.reminders(a, io, history.items, .{ .is_human_turn = true, .has_plan_tools = false })).len);
}
