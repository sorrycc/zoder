//! Finds earlier sessions and reads them back, whatever state a crash left
//! them in. Blocking; used before the session starts, or on a worker.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const ids = @import("../base/ids.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const providers = @import("../config/providers.zig");
const transcript = @import("transcript.zig");
const text_file = @import("../tools/text_file.zig");
const worktree_discovery = @import("worktree_discovery.zig");
const permission_paths = @import("../permission/paths.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_file_bytes = 512 << 20;
const probe_bytes = 64 << 10;
const missing_text = "[The start of this session could not be read.]";
const interrupted_text = "Error: tool execution was interrupted (stream truncated)";
const synthetic_model = "<synthetic>";

pub const WorktreeLifecycle = enum { owner, attached };

/// Persisted `worktree-state` payload matching QC `TranscriptWorktreeSession`.
pub const WorktreeState = struct {
    original_cwd: []const u8,
    worktree_path: []const u8,
    worktree_cwd: []const u8,
    worktree_name: []const u8,
    worktree_branch: ?[]const u8 = null,
    original_branch: ?[]const u8 = null,
    original_head_commit: ?[]const u8 = null,
    session_id: []const u8 = "",
    lifecycle: WorktreeLifecycle = .owner,
    hook_based: bool = false,
    entered_existing: bool = false,
};

pub const PlanEvent = c.PlanAttachmentEvent;
pub const UltraEffortEvent = c.UltraEffortAttachmentEvent;
pub const LanguageEvent = c.LanguageAttachmentEvent;

pub const Loaded = struct {
    /// Oldest first; each is the parent of the next.
    entries: []const c.Entry = &.{},
    /// Non-forked QC plan attachments along the active chain, oldest first.
    plan_events: []const PlanEvent = &.{},
    /// Non-forked QC ultra_effort attachments along the active chain, oldest first.
    ultra_effort_events: []const UltraEffortEvent = &.{},
    /// Non-forked QC language attachments along the active chain, oldest first.
    language_events: []const LanguageEvent = &.{},
    /// Of the last `runtime-config` record, or the last real assistant message
    /// when `runtime-config` has no `model`.
    model: ?[]const u8 = null,
    /// Non-null when `model` came from a custom-provider assistant message's
    /// `customProviderId` fallback.
    model_provider: ?[]const u8 = null,
    /// Full payload of the last `runtime-config` record.
    runtime_config: providers.RuntimeConfig = .{},
    /// Of the last `custom-title` record.
    custom_title: ?[]const u8 = null,
    /// Lines that could not be read.
    bad_lines: usize = 0,
    /// The chain ended at a missing or repeated message.
    broken_chain: bool = false,
    /// Persisted request-recovery watermarks active on the loaded chain.
    recovery: c.RequestRecovery = .{},
    /// Last active `worktree-state` entry, or null if not in a worktree.
    worktree_session: ?WorktreeState = null,
    /// True if the last `worktree-state` had `pendingExit: true` (inside or beside `worktreeSession`).
    worktree_pending_exit: bool = false,
    /// Worktree state from an interrupted exit (`worktreeSession: { ..., pendingExit: true }`)
    /// so resume can settle ownership and return to `original_cwd` without re-entering the worktree.
    worktree_pending_exit_state: ?WorktreeState = null,
    /// For whoever adds to the file.
    names: []const transcript.Name = &.{},
    /// Retained transcript leaf UUID when `--resume-session-at` truncated the chain.
    retained_leaf: ?c.Uuid = null,
};

pub const ParseOptions = struct {
    /// Truncate the historical lineage through this raw entry UUID/id (inclusive).
    resume_session_at: ?[]const u8 = null,
    /// Guard UUID ensuring the discarded suffix drops only the declared turn.
    resume_drops_turn: ?[]const u8 = null,
    fork: bool = false,
    session_id: ?[]const u8 = null,
};

pub const ParseOutcome = union(enum) {
    ok: Loaded,
    fail: []const u8,
};

pub const LoadError = error{ OutOfMemory, NotFound, TooLarge };

pub fn load(a: Allocator, io: Io, path: []const u8) LoadError!Loaded {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_bytes)) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => error.NotFound,
    };
    return parse(a, text);
}

pub fn loadWithOptions(a: Allocator, io: Io, path: []const u8, o: ParseOptions) LoadError!ParseOutcome {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_bytes)) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => error.NotFound,
    };
    return parseWithOptions(a, text, o);
}

pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Loaded {
    return switch (try parseWithOptions(a, text, .{})) {
        .ok => |loaded| loaded,
        .fail => unreachable, // without resume_session_at/resume_drops_turn, parse never fails
    };
}

pub fn parseWithOptions(a: Allocator, text: []const u8, o: ParseOptions) Allocator.Error!ParseOutcome {
    var out: Loaded = .{};
    var records: std.ArrayList(transcript.Record) = .empty;
    var by_uuid: std.AutoHashMapUnmanaged(c.Uuid, usize) = .empty;
    var names: std.ArrayList(transcript.Name) = .empty;
    // The last explicit end of the conversation, and what came after it.
    var leaf: ?c.Uuid = null;
    var after_leaf: usize = 0;
    // The whole conversation was taken back when there were so many records.
    var cleared: ?usize = null;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (util.trimSpace(line).len == 0) continue;
        const v = json.parseBorrowed(a, line) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            // Without a line break it is the write a crash interrupted.
            if (lines.index != null) out.bad_lines += 1;
            continue;
        };
        const kind = json.str(v, "type");
        if (std.mem.eql(u8, kind, "active-leaf")) {
            if (transcript.toUuid(json.str(v, "leafUuid"))) |id| {
                if (by_uuid.contains(id)) {
                    leaf = id;
                    after_leaf = records.items.len;
                    cleared = null;
                }
            } else if (json.get(v, "leafUuid")) |x| if (x == .null) {
                leaf = null;
                cleared = records.items.len;
            };
            continue;
        }
        if (std.mem.eql(u8, kind, "runtime-config")) {
            out.runtime_config = providers.parseRuntimeConfig(v);
            out.model = out.runtime_config.model;
            continue;
        }
        if (std.mem.eql(u8, kind, "custom-title")) {
            const t = util.trimSpace(json.str(v, "customTitle"));
            if (t.len > 0) out.custom_title = t;
            continue;
        }
        if (std.mem.eql(u8, kind, "_qz_recovery")) {
            const rec_kind = json.str(v, "kind");
            const id = json.str(v, "throughUuid");
            if (std.mem.eql(u8, rec_kind, "strip_images") and ids.isUuid(id)) {
                out.recovery.strip_images_through = id[0..36].*;
            }
            continue;
        }
        if (std.mem.eql(u8, kind, "worktree-state")) {
            const ws_val = json.get(v, "worktreeSession") orelse .null;
            const outer_pending = json.boolean(v, "pendingExit");
            if (ws_val == .null) {
                out.worktree_session = null;
                out.worktree_pending_exit = outer_pending;
                out.worktree_pending_exit_state = null;
            } else if (ws_val == .object) {
                const is_pending = outer_pending or json.boolean(ws_val, "pendingExit");
                const parsed = parseWorktreeState(ws_val, json.str(v, "sessionId"));
                if (is_pending) {
                    out.worktree_session = null;
                    out.worktree_pending_exit = true;
                    out.worktree_pending_exit_state = parsed;
                } else if (parsed) |st| {
                    out.worktree_session = st;
                    out.worktree_pending_exit = false;
                    out.worktree_pending_exit_state = null;
                }
            }
            continue;
        }
        const r = try transcript.decode(a, v) orelse continue;
        const slot = try by_uuid.getOrPut(a, r.uuid);
        if (slot.found_existing) continue; // the first one counts
        slot.value_ptr.* = records.items.len;
        try records.append(a, r);
        const id = json.str(v, "uuid");
        if (!std.mem.eql(u8, id, &r.uuid)) try names.append(a, .{ .uuid = r.uuid, .text = id });
    }
    out.names = names.items;
    if (records.items.len == 0 or cleared == records.items.len) {
        if (o.resume_session_at) |target| return .{ .fail = try missingResumePointError(a, target, o) };
        return .{ .ok = out };
    }
    const historical = o.resume_session_at != null;
    try relink(a, records.items, &by_uuid, historical);

    var tip = leaf orelse records.items[records.items.len - 1].uuid;
    if (leaf != null) for (records.items[after_leaf..]) |r| if (r.parent) |p| if (std.mem.eql(u8, &p, &tip)) {
        tip = r.uuid;
    };

    var chain: std.ArrayList(transcript.Record) = .empty;
    var full_chain: std.ArrayList(transcript.Record) = .empty;
    var seen: std.AutoHashMapUnmanaged(c.Uuid, void) = .empty;
    var next: ?c.Uuid = tip;
    while (next) |id| {
        const at = by_uuid.get(id) orelse {
            out.broken_chain = true;
            break;
        };
        if ((try seen.getOrPut(a, id)).found_existing) {
            out.broken_chain = true;
            break;
        }
        const rec = records.items[at];
        try full_chain.append(a, rec);
        if (!rec.link) try chain.append(a, rec);
        next = if (historical and rec.entry.meta.kind == .compact_boundary)
            rec.logical_parent orelse rec.parent
        else
            rec.parent;
    }
    std.mem.reverse(transcript.Record, chain.items);
    std.mem.reverse(transcript.Record, full_chain.items);

    var active_full: []const transcript.Record = full_chain.items;
    var active_chain: []const transcript.Record = &.{};
    if (o.resume_session_at) |target_raw| {
        const full_with_siblings = try withSiblings(a, records.items, full_chain.items, &seen);
        const target_idx = blk: {
            var idx = full_with_siblings.len;
            while (idx > 0) {
                idx -= 1;
                if (std.mem.eql(u8, full_with_siblings[idx].raw_uuid, target_raw)) break :blk idx;
            }
            break :blk null;
        } orelse return .{ .fail = try missingResumePointError(a, target_raw, o) };

        const retained_full = full_with_siblings[0 .. target_idx + 1];
        const discarded_full = full_with_siblings[target_idx + 1 ..];
        if (o.resume_drops_turn) |declared_turn| {
            if (try validateResumeDropsTurn(a, discarded_full, declared_turn)) |reason| {
                return .{ .fail = try std.fmt.allocPrint(a, "Error resuming session: Resume rejected by --resume-drops-turn: {s}", .{reason}) };
            }
        }
        out.retained_leaf = retained_full[retained_full.len - 1].uuid;
        // Project runtime view from the last compact boundary inside the retained chain.
        const cb_idx: ?usize = blk: {
            var idx = retained_full.len;
            while (idx > 0) {
                idx -= 1;
                if (retained_full[idx].entry.meta.kind == .compact_boundary) break :blk idx;
            }
            break :blk null;
        };
        active_full = if (cb_idx) |idx| blk: {
            // Post-compaction runtime chain is self-contained from the boundary onward.
            out.broken_chain = false;
            break :blk retained_full[idx..];
        } else retained_full;
        var retained_non_link: std.ArrayList(transcript.Record) = .empty;
        for (active_full) |r| if (!r.link) try retained_non_link.append(a, r);
        active_chain = retained_non_link.items;
    } else {
        active_chain = try withSiblings(a, records.items, chain.items, &seen);
    }

    var plan_events: std.ArrayList(PlanEvent) = .empty;
    var ultra_effort_events: std.ArrayList(UltraEffortEvent) = .empty;
    var language_events: std.ArrayList(LanguageEvent) = .empty;
    var last_entry_uuid: ?c.Uuid = null;
    for (active_full) |r| {
        if (!r.link) {
            last_entry_uuid = r.uuid;
        } else if (!r.forked) {
            if (r.plan_attachment) |att| {
                try plan_events.append(a, .{
                    .kind = switch (att.kind) {
                        .exit => .exit,
                        .active => .active,
                        .reentry => .reentry,
                    },
                    .plan_file_path = att.plan_file_path,
                    .after_uuid = last_entry_uuid,
                });
            }
            if (r.ultra_effort_attachment) |ue| {
                try ultra_effort_events.append(a, .{
                    .kind = switch (ue) {
                        .enter => .enter,
                        .exit => .exit,
                    },
                    .after_uuid = last_entry_uuid,
                });
            }
            if (r.language_attachment) |la| {
                try language_events.append(a, .{
                    .language = la.language,
                    .supersedes_previous = la.supersedes_previous,
                    .after_uuid = last_entry_uuid,
                });
            }
        }
    }
    out.plan_events = plan_events.items;
    out.ultra_effort_events = ultra_effort_events.items;
    out.language_events = language_events.items;
    out.entries = try join(a, active_chain);
    if (historical) {
        out.entries = try filterUnresolvedToolUses(a, out.entries);
    }
    if (out.broken_chain and out.entries.len > 0 and out.entries[0].message.role == .assistant and active_chain.len > 0) {
        if (active_chain[0].parent) |p| out.entries = try addStart(a, out.entries, p);
    }
    if (out.model == null) if (extractLastAssistantModel(out.entries)) |found| {
        out.model = found.model;
        out.model_provider = found.provider;
    };
    if (out.recovery.strip_images_through) |through| {
        const present = for (out.entries) |e| {
            if (std.mem.eql(u8, &e.uuid, &through)) break true;
        } else false;
        if (!present) out.recovery.strip_images_through = null;
    }
    return .{ .ok = out };
}

fn missingResumePointError(a: Allocator, target: []const u8, o: ParseOptions) Allocator.Error![]const u8 {
    if (o.fork) if (o.session_id) |sid| {
        return std.fmt.allocPrint(a, "Error resuming session: Resume point \"{s}\" was not found in session \"{s}\".", .{ target, sid });
    };
    return std.fmt.allocPrint(a, "Error resuming session: Resume point \"{s}\" was not found.", .{target});
}

/// Validates that a truncating resume only drops the caller-declared turn,
/// matching QC `services/resumeSessionAt.ts` (`assertResumeDropsTurn`).
/// Returns null when valid, or an error reason string when rejected.
pub fn validateResumeDropsTurn(a: Allocator, entries: []const transcript.Record, declared_turn_id: []const u8) Allocator.Error!?[]const u8 {
    if (!ids.isUuid(declared_turn_id)) {
        return try std.fmt.allocPrint(a, "declared turn id is not a UUID: {s}", .{declared_turn_id});
    }
    var first_index: usize = 0;
    while (first_index < entries.len and isSkippableBeforeDeclaredTurn(entries[first_index])) {
        first_index += 1;
    }
    if (first_index == entries.len) return null;

    const first = entries[first_index];
    if (first.raw_type != .user or !std.mem.eql(u8, first.raw_uuid, declared_turn_id)) {
        return try std.fmt.allocPrint(a, "range does not start with the declared turn prompt; first discarded {s}", .{try describeRecord(a, first, first_index)});
    }
    if (first.is_meta or first.is_compact_summary or first.is_synthetic_user_prompt or first.is_tool_result_carrier) {
        return try std.fmt.allocPrint(a, "declared turn id names a non-prompt user entry; {s}", .{try describeRecord(a, first, first_index)});
    }
    if (!isLocallySourcedUser(first)) {
        return try std.fmt.allocPrint(a, "declared turn id names an externally-sourced entry; {s}", .{try describeRecord(a, first, first_index)});
    }

    for (entries[first_index + 1 ..], first_index + 1..) |entry, idx| {
        switch (entry.raw_type) {
            .assistant, .progress, .system => continue,
            .attachment => {
                if (entry.attachment_type) |at| {
                    if (std.mem.eql(u8, at, "queued_command")) {
                        return try std.fmt.allocPrint(a, "range contains absorbed queued content; {s}", .{try describeRecord(a, entry, idx)});
                    }
                    if (isFurnitureAttachment(at)) continue;
                }
                return try std.fmt.allocPrint(a, "range contains a non-furniture attachment; {s}", .{try describeRecord(a, entry, idx)});
            },
            .user => {
                if (std.mem.eql(u8, entry.raw_uuid, declared_turn_id)) continue;
                if (entry.is_compact_summary) {
                    return try std.fmt.allocPrint(a, "range contains a compaction summary; {s}", .{try describeRecord(a, entry, idx)});
                }
                if (!isLocallySourcedUser(entry)) {
                    return try std.fmt.allocPrint(a, "range contains an externally-sourced user entry; {s}", .{try describeRecord(a, entry, idx)});
                }
                if (entry.is_synthetic_user_prompt or entry.is_tool_result_carrier or entry.is_meta) continue;
                return try std.fmt.allocPrint(a, "range contains a user entry not attributable to the declared turn; {s}", .{try describeRecord(a, entry, idx)});
            },
            .other => {
                return try std.fmt.allocPrint(a, "range contains an unrecognized entry; {s}", .{try describeRecord(a, entry, idx)});
            },
        }
    }
    return null;
}

fn isFurnitureAttachment(att_type: ?[]const u8) bool {
    const at = att_type orelse return false;
    return std.mem.eql(u8, at, "task_reminder") or
        std.mem.eql(u8, at, "skill_listing") or
        std.mem.eql(u8, at, "agent_listing_delta") or
        std.mem.eql(u8, at, "mcp_lazy_tools_delta");
}

fn isLocallySourcedUser(r: transcript.Record) bool {
    const kind = r.origin_kind orelse return true;
    return std.mem.eql(u8, kind, "human") or std.mem.eql(u8, kind, "auto-continuation");
}

fn isSkippableBeforeDeclaredTurn(r: transcript.Record) bool {
    return switch (r.raw_type) {
        .user => isLocallySourcedUser(r) and !r.is_compact_summary and (r.is_synthetic_user_prompt or r.is_tool_result_carrier or r.is_meta),
        .assistant => r.is_meta,
        .system, .progress => true,
        .attachment => isFurnitureAttachment(r.attachment_type),
        .other => false,
    };
}

fn describeRecord(a: Allocator, r: transcript.Record, index: usize) Allocator.Error![]const u8 {
    if (r.raw_type == .attachment) if (r.attachment_type) |at| {
        return std.fmt.allocPrint(a, "entry {d} [type=attachment ({s}), uuid={s}]", .{ index, at, r.raw_uuid });
    };
    return std.fmt.allocPrint(a, "entry {d} [type={s}, uuid={s}]", .{ index, @tagName(r.raw_type), r.raw_uuid });
}

/// Drops unresolved `tool_use` blocks (whose matching `tool_result` was cut off
/// by `--resume-session-at`), removing assistant entries that become empty and
/// re-linking parent pointers, matching QC `filterUnresolvedToolUses`.
fn filterUnresolvedToolUses(a: Allocator, entries: []const c.Entry) Allocator.Error![]const c.Entry {
    var tool_uses: std.StringHashMapUnmanaged(void) = .empty;
    var tool_results: std.StringHashMapUnmanaged(void) = .empty;
    for (entries) |e| {
        if (e.message.role == .assistant) {
            for (e.message.blocks) |b| if (b == .tool_use) try tool_uses.put(a, b.tool_use.id, {});
        } else {
            for (e.message.blocks) |b| if (b == .tool_result) try tool_results.put(a, b.tool_result.tool_use_id, {});
        }
    }
    var unresolved: std.StringHashMapUnmanaged(void) = .empty;
    var it = tool_uses.keyIterator();
    while (it.next()) |k| {
        if (!tool_results.contains(k.*)) try unresolved.put(a, k.*, {});
    }
    if (unresolved.count() == 0) return entries;

    var out: std.ArrayList(c.Entry) = .empty;
    var parent: ?c.Uuid = null;
    for (entries) |e| {
        if (e.message.role != .assistant) {
            var copy = e;
            copy.parent = parent;
            parent = copy.uuid;
            try out.append(a, copy);
            continue;
        }
        var kept: std.ArrayList(types.Block) = .empty;
        for (e.message.blocks) |b| {
            if (b == .tool_use and unresolved.contains(b.tool_use.id)) continue;
            try kept.append(a, b);
        }
        if (kept.items.len == 0) continue;
        var copy = e;
        copy.message.blocks = kept.items;
        copy.parent = parent;
        parent = copy.uuid;
        try out.append(a, copy);
    }
    return out.items;
}

pub const AssistantModel = struct {
    model: []const u8,
    /// Non-null when the assistant message carried a non-empty `customProviderId`.
    provider: ?[]const u8 = null,
};

/// Matches QC `extractLastAssistantModelFromTranscript`: returns the trimmed
/// model (and optional `customProviderId`) of the last real assistant response,
/// skipping meta, compact summary, empty, and `<synthetic>` entries
/// (`isApiErrorMessage` is excluded on decode).
pub fn extractLastAssistantModel(entries: []const c.Entry) ?AssistantModel {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const e = entries[i];
        if (e.message.role != .assistant) continue;
        if (e.meta.synthetic or e.meta.kind == .compact_summary) continue;
        const model = util.trimSpace(e.meta.model orelse continue);
        if (model.len == 0 or std.mem.eql(u8, model, synthetic_model)) continue;
        const prov = if (e.message.provider) |p| (if (p.len > 0) p else null) else null;
        return .{ .model = model, .provider = prov };
    }
    return null;
}

/// QC does not write again what a compaction keeps word for word. The last
/// boundary says which messages follow its summary.
fn relink(a: Allocator, records: []transcript.Record, by_uuid: *const std.AutoHashMapUnmanaged(c.Uuid, usize), historical: bool) Allocator.Error!void {
    var last = records.len;
    while (last > 0) {
        last -= 1;
        if (records[last].entry.meta.kind == .compact_boundary) break;
    } else return;
    const segment = json.get(records[last].entry.meta.boundary orelse return, "preservedSegment") orelse return;
    const head = by_uuid.get(transcript.toUuid(json.str(segment, "headUuid")) orelse return) orelse return;
    const tail = by_uuid.get(transcript.toUuid(json.str(segment, "tailUuid")) orelse return) orelse return;
    const anchor = transcript.toUuid(json.str(segment, "anchorUuid")) orelse return;
    if (!by_uuid.contains(anchor)) return;

    // Checked first: a segment that is damaged changes nothing.
    var kept: std.ArrayList(usize) = .empty;
    var known: std.AutoHashMapUnmanaged(usize, void) = .empty;
    if (json.get(segment, "messageUuids")) |uuids| {
        if (uuids != .array) return;
        for (uuids.array.items) |x| {
            const at = by_uuid.get(transcript.toUuid(if (x == .string) x.string else null) orelse return) orelse return;
            if ((try known.getOrPut(a, at)).found_existing or std.mem.eql(u8, &records[at].uuid, &anchor)) return;
            try kept.append(a, at);
        }
        if (kept.items.len == 0 or kept.items[0] != head or kept.items[kept.items.len - 1] != tail) return;
    } else {
        var at = tail;
        while (at != head) {
            if ((try known.getOrPut(a, at)).found_existing) return;
            at = by_uuid.get(records[at].parent orelse return) orelse return;
        }
        try kept.append(a, head);
    }
    const summarized_parent = records[head].parent;
    // What came after the summary comes after the messages that were kept.
    for (records) |*r| if (r.parent) |p| if (std.mem.eql(u8, &p, &anchor)) {
        r.parent = records[tail].uuid;
    };
    var parent = anchor;
    for (kept.items) |at| {
        records[at].parent = parent;
        parent = records[at].uuid;
    }
    if (historical) {
        const points_to_anchor = summarized_parent != null and std.mem.eql(u8, &summarized_parent.?, &anchor);
        if (!points_to_anchor) records[last].logical_parent = summarized_parent;
    }
}

/// `chain` with the other results of tools that ran at the same time. In files
/// of QC each has the block with its call as parent, so only one is on the way
/// from the last message to the first.
fn withSiblings(a: Allocator, records: []const transcript.Record, chain: []const transcript.Record, on_chain: *const std.AutoHashMapUnmanaged(c.Uuid, void)) Allocator.Error![]const transcript.Record {
    var children: std.AutoHashMapUnmanaged(c.Uuid, std.ArrayList(usize)) = .empty;
    for (records, 0..) |r, i| {
        if (r.link or on_chain.contains(r.uuid)) continue;
        const m = r.entry.message;
        if (m.role == .user and (m.blocks.len == 0 or !transcript.allResults(m.blocks))) continue;
        const slot = try children.getOrPut(a, r.parent orelse continue);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(a, i);
    }
    if (children.count() == 0) return chain;

    var out: std.ArrayList(transcript.Record) = .empty;
    var i: usize = 0;
    while (i < chain.len) {
        const first = chain[i];
        const from = out.items.len;
        try out.append(a, first);
        i += 1;
        if (first.entry.message.role != .assistant) continue;
        while (i < chain.len and sameAnswer(first, chain[i])) : (i += 1) try out.append(a, chain[i]);
        // More blocks of the answer, then all results.
        var at = from;
        while (at < out.items.len) : (at += 1) {
            for (if (children.get(out.items[at].uuid)) |l| l.items else &.{}) |k| if (sameAnswer(first, records[k])) try out.append(a, records[k]);
        }
        const blocks = out.items.len;
        var results: std.ArrayList(usize) = .empty;
        for (out.items[from..blocks]) |r| {
            for (if (children.get(r.uuid)) |l| l.items else &.{}) |k| if (records[k].entry.message.role == .user) try results.append(a, k);
        }
        std.mem.sort(usize, results.items, {}, std.sort.asc(usize));
        for (results.items) |k| try out.append(a, records[k]);
    }
    return out.items;
}

fn sameAnswer(x: transcript.Record, y: transcript.Record) bool {
    return x.message_id.len > 0 and y.entry.message.role == .assistant and
        std.mem.eql(u8, x.message_id, y.message_id) and std.mem.eql(u8, x.request_id, y.request_id);
}

/// Stands in for the lost message `uuid`: a request has to start with the user.
fn addStart(a: Allocator, entries: []const c.Entry, uuid: c.Uuid) Allocator.Error![]const c.Entry {
    const out = try a.alloc(c.Entry, entries.len + 1);
    @memcpy(out[1..], entries);
    out[0] = .{
        .uuid = uuid,
        .parent = null,
        .timestamp_ms = entries[0].timestamp_ms,
        .message = .{ .role = .user, .blocks = try a.dupe(types.Block, &.{.{ .text = .{ .text = missing_text } }}) },
        .meta = .{ .synthetic = true },
    };
    out[1].parent = uuid;
    return out;
}

/// Puts the blocks of one answer back into one message.
fn join(a: Allocator, chain: []const transcript.Record) Allocator.Error![]const c.Entry {
    var out: std.ArrayList(c.Entry) = .empty;
    var i: usize = 0;
    var parent: ?c.Uuid = null;
    while (i < chain.len) {
        const first = chain[i];
        var e = first.entry;
        var n: usize = 1;
        if (e.message.role == .assistant) {
            while (i + n < chain.len and chain[i + n].entry.message.role == .assistant and
                std.mem.eql(u8, chain[i + n].message_id, first.message_id) and std.mem.eql(u8, chain[i + n].request_id, first.request_id)) n += 1;
            if (n > 1) {
                var blocks: std.ArrayList(types.Block) = .empty;
                for (chain[i..][0..n]) |r| try blocks.appendSlice(a, r.entry.message.blocks);
                e = chain[i + n - 1].entry;
                e.message.blocks = blocks.items;
            }
        }
        i += n;
        e.parent = parent;
        parent = e.uuid;
        try out.append(a, e);
    }
    return out.items;
}

/// Gives every tool call exactly one result, right after it. Calls without
/// one were interrupted; they are never run again.
pub fn repairPairs(a: Allocator, messages: []const c.Message) Allocator.Error![]const c.Message {
    var out: std.ArrayList(c.Message) = .empty;
    var i: usize = 0;
    while (i < messages.len) : (i += 1) {
        const m = messages[i];
        if (m.role == .user) {
            // Results that belong to a call are taken by the call below.
            var blocks: std.ArrayList(types.Block) = .empty;
            for (m.blocks) |b| if (b != .tool_result) try blocks.append(a, b);
            if (blocks.items.len > 0 or m.blocks.len == 0) try out.append(a, .{ .role = .user, .blocks = blocks.items });
            continue;
        }
        try out.append(a, m);
        var results: std.ArrayList(types.Block) = .empty;
        for (m.blocks) |b| if (b == .tool_use) {
            const id = b.tool_use.id;
            const found = blk: {
                var k = i + 1;
                while (k < messages.len and messages[k].role == .user) : (k += 1) for (messages[k].blocks) |r| {
                    if (r == .tool_result and std.mem.eql(u8, r.tool_result.tool_use_id, id)) break :blk r;
                };
                break :blk null;
            };
            try results.append(a, found orelse .{ .tool_result = .{ .tool_use_id = id, .content = .{ .string = interrupted_text }, .is_error = true } });
        };
        if (results.items.len > 0) try out.append(a, .{ .role = .user, .blocks = results.items });
    }
    return out.items;
}

/// Restores what the agent knows about files from the calls it made.
pub fn restoreFiles(state: *c.FileState, entries: []const c.Entry) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(state.gpa);
    defer arena.deinit();
    for (entries, 0..) |e, i| {
        if (e.message.role != .assistant) continue;
        for (e.message.blocks) |b| if (b == .tool_use) {
            const t = b.tool_use;
            const Kind = enum { Read, Write, Edit, NotebookEdit };
            const kind = std.meta.stringToEnum(Kind, t.name) orelse continue;
            const path = json.str(t.input, if (kind == .NotebookEdit) "notebook_path" else "file_path");
            if (path.len == 0 or path[0] != '/') continue;
            const r = resultOf(entries[i + 1 ..], t.id) orelse continue;
            if (r.block.is_error) continue;
            var content: []const u8 = json.str(t.input, "content");
            if (kind == .Edit or kind == .NotebookEdit) {
                // The new text is not in the history.
                state.remove(path);
                continue;
            }
            if (kind == .Read) {
                const structured = r.structured orelse continue;
                const file = json.get(structured, "file") orelse continue;
                if (std.mem.eql(u8, json.str(structured, "type"), "notebook")) {
                    // Notebooks are always read in full; raw JSON bytes are not stored in the transcript.
                    try state.put(path, .{ .hash = text_file.hash(""), .mtime_ms = r.time_ms, .full = true, .from_transcript = true });
                    continue;
                }
                const whole = json.int(file, "startLine") == 1 and json.int(file, "numLines") == json.int(file, "totalLines");
                if (!whole) continue;
                content = json.str(file, "content");
            }
            // Hashed the way the file will be read back, as Write does.
            if (kind == .Write) content = (try text_file.decode(arena.allocator(), content)).content;
            // The time of the message, because the time of the file is unknown.
            try state.put(path, .{ .hash = text_file.hash(content), .mtime_ms = r.time_ms, .full = true });
        };
    }
}

fn resultOf(entries: []const c.Entry, id: []const u8) ?struct { block: @FieldType(types.Block, "tool_result"), structured: ?json.Value, time_ms: i64 } {
    for (entries) |e| {
        if (e.message.role == .assistant) return null;
        for (e.message.blocks, 0..) |b, i| if (b == .tool_result and std.mem.eql(u8, b.tool_result.tool_use_id, id)) return .{
            .block = b.tool_result,
            .structured = if (i < e.meta.structured.len) e.meta.structured[i] else null,
            .time_ms = e.timestamp_ms,
        };
    }
    return null;
}

// ---- finding sessions -------------------------------------------------------

fn parseWorktreeState(v: json.Value, outer_session_id: []const u8) ?WorktreeState {
    const orig = json.str(v, "originalCwd");
    const wt_path = json.str(v, "worktreePath");
    if (orig.len == 0 or orig[0] != '/' or wt_path.len == 0 or wt_path[0] != '/') return null;
    const raw_cwd = json.str(v, "worktreeCwd");
    const wt_cwd = if (raw_cwd.len > 0 and raw_cwd[0] == '/') raw_cwd else wt_path;
    const wt_name = json.str(v, "worktreeName");
    const wt_branch = json.str(v, "worktreeBranch");
    const orig_branch = json.str(v, "originalBranch");
    const head = json.str(v, "originalHeadCommit");
    const sid = json.str(v, "sessionId");
    const lc_str = json.str(v, "lifecycle");
    const lifecycle: WorktreeLifecycle = if (std.mem.eql(u8, lc_str, "attached")) .attached else .owner;
    return .{
        .original_cwd = orig,
        .worktree_path = wt_path,
        .worktree_cwd = wt_cwd,
        .worktree_name = if (wt_name.len > 0) wt_name else std.fs.path.basename(wt_path),
        .worktree_branch = if (wt_branch.len > 0) wt_branch else null,
        .original_branch = if (orig_branch.len > 0) orig_branch else null,
        .original_head_commit = if (head.len > 0) head else null,
        .session_id = if (sid.len > 0) sid else outer_session_id,
        .lifecycle = lifecycle,
        .hook_based = json.boolean(v, "hookBased"),
        .entered_existing = json.boolean(v, "enteredExisting"),
    };
}

pub const Session = struct {
    id: []const u8,
    title: []const u8,
    mtime_ms: i64,
    /// Project bucket directory where `<id>.jsonl` lives.
    project_dir: []const u8 = "",
    /// Project working directory corresponding to `project_dir`.
    project_cwd: []const u8 = "",
};

/// The sessions of this working directory that can be resumed, newest first.
/// Reads only the start and the end of each file.
pub fn list(a: Allocator, io: Io, data: DataPaths, cwd: []const u8) Allocator.Error![]const Session {
    const single = [_]worktree_discovery.Bucket{.{ .project_dir = data.project, .cwd = cwd, .is_current = true }};
    return listBuckets(a, io, &single);
}

/// Lists sessions across the current project bucket and any sibling worktree
/// buckets in the same repository, deduplicated by session id, newest first.
pub fn listBuckets(a: Allocator, io: Io, bucket_list: []const worktree_discovery.Bucket) Allocator.Error![]const Session {
    var out: std.ArrayList(Session) = .empty;
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    for (bucket_list) |b| {
        var dir = Io.Dir.cwd().openDir(io, b.project_dir, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".jsonl")) continue;
            const id = e.name[0 .. e.name.len - ".jsonl".len];
            if (!ids.isUuid(id)) continue;
            const file = dir.openFile(io, e.name, .{}) catch continue;
            defer file.close(io);
            const st = file.stat(io) catch continue;
            const title = try titleOf(a, io, file, st.size, b.cwd, id) orelse continue;
            const mtime_ms = st.mtime.toMilliseconds();
            const entry: Session = .{
                .id = try a.dupe(u8, id),
                .title = title,
                .mtime_ms = mtime_ms,
                .project_dir = try a.dupe(u8, b.project_dir),
                .project_cwd = try a.dupe(u8, b.cwd),
            };
            if (seen.get(id)) |idx| {
                if (mtime_ms > out.items[idx].mtime_ms) out.items[idx] = entry;
            } else {
                try seen.put(a, entry.id, out.items.len);
                try out.append(a, entry);
            }
        }
    }
    std.mem.sort(Session, out.items, {}, struct {
        fn lt(_: void, x: Session, y: Session) bool {
            if (x.mtime_ms != y.mtime_ms) return x.mtime_ms > y.mtime_ms;
            return std.mem.lessThan(u8, x.id, y.id);
        }
    }.lt);
    return out.items;
}

/// The custom title, the one QC made up, or the last prompt; null when the session is empty or of another directory.
fn titleOf(a: Allocator, io: Io, file: Io.File, size: u64, cwd: []const u8, session_id: []const u8) Allocator.Error!?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const buf = try arena.allocator().alloc(u8, probe_bytes);
    var custom_title: ?[]const u8 = null;
    var ai_title: ?[]const u8 = null;
    var last_prompt: ?[]const u8 = null;
    var usable = false;
    var placed = false;
    var matched_cwd = false;
    for ([_]u64{ 0, size -| probe_bytes }, 0..) |from, round| {
        if (round == 1 and from == 0) break; // seen already
        const n = file.readPositionalAll(io, buf, from) catch return null;
        var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
        while (lines.next()) |line| {
            const v = json.parseBorrowedOrNull(arena.allocator(), line) orelse {
                // A first message can be longer than the probe.
                if (round == 0 and std.mem.startsWith(u8, line, "{\"type\":\"user\"")) usable = true;
                continue;
            };
            const kind = json.str(v, "type");
            if (std.mem.eql(u8, kind, "custom-title")) {
                const sid = json.str(v, "sessionId");
                if (sid.len == 0 or std.mem.eql(u8, sid, session_id)) {
                    if (try normalizeLabel(a, json.str(v, "customTitle"))) |label| custom_title = label;
                }
                continue;
            }
            if (std.mem.eql(u8, kind, "ai-title")) {
                if (try normalizeLabel(a, json.str(v, "aiTitle"))) |label| ai_title = label;
                continue;
            }
            if (std.mem.eql(u8, kind, "last-prompt")) {
                last_prompt = try a.dupe(u8, json.str(v, "lastPrompt"));
                continue;
            }
            if (std.mem.eql(u8, kind, "worktree-state")) {
                if (json.get(v, "worktreeSession")) |ws| if (ws == .object) {
                    const orig = json.str(ws, "originalCwd");
                    const wt_cwd = json.str(ws, "worktreeCwd");
                    const wt_path = json.str(ws, "worktreePath");
                    if ((orig.len > 0 and permission_paths.same(orig, cwd)) or
                        (wt_cwd.len > 0 and permission_paths.same(wt_cwd, cwd)) or
                        (wt_path.len > 0 and permission_paths.same(wt_path, cwd)))
                    {
                        matched_cwd = true;
                    }
                };
                continue;
            }
            if (!std.mem.eql(u8, kind, "user") and !std.mem.eql(u8, kind, "assistant")) continue;
            // Names of directories can collide, so the file has the last word.
            // The first one: QC records where a command went to later.
            if (json.boolean(v, "isSidechain")) return null;
            if (!placed) {
                placed = true;
                if (permission_paths.same(json.str(v, "cwd"), cwd)) matched_cwd = true;
            }
            if (!json.boolean(v, "isMeta")) usable = true;
        }
    }
    if (!usable or (placed and !matched_cwd)) return null;
    return custom_title orelse ai_title orelse last_prompt orelse "(no prompt)";
}

const max_label_codepoints = 400;

/// Collapses runs of whitespace, trims ends, and caps at 400 code points like
/// QC `normalizeCatalogLabel`.
fn normalizeLabel(a: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    var collapsed: std.ArrayList(u8) = .empty;
    var in_space = true;
    var codepoints: usize = 0;
    var truncated = false;
    var i: usize = 0;
    while (i < raw.len) {
        const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch 1;
        const end = @min(i + len, raw.len);
        const slice = raw[i..end];
        i = end;
        const is_ws = slice.len == 1 and std.ascii.isWhitespace(slice[0]);
        if (is_ws) {
            if (!in_space) in_space = true;
            continue;
        }
        if (in_space and collapsed.items.len > 0) {
            if (codepoints >= max_label_codepoints) {
                truncated = true;
                break;
            }
            try collapsed.append(a, ' ');
            codepoints += 1;
        }
        in_space = false;
        if (codepoints >= max_label_codepoints) {
            truncated = true;
            break;
        }
        try collapsed.appendSlice(a, slice);
        codepoints += 1;
    }
    if (collapsed.items.len == 0) return null;
    if (truncated) try collapsed.appendSlice(a, "…");
    return collapsed.items;
}

/// A session id, or a number from the list.
pub fn find(a: Allocator, io: Io, data: DataPaths, cwd: []const u8, wanted: []const u8) Allocator.Error!?[]const u8 {
    const single = [_]worktree_discovery.Bucket{.{ .project_dir = data.project, .cwd = cwd, .is_current = true }};
    return if (try findInBuckets(a, io, &single, wanted)) |s| s.id else null;
}

/// Finds a session by 1-based index or UUID across `bucket_list`.
pub fn findInBuckets(a: Allocator, io: Io, bucket_list: []const worktree_discovery.Bucket, wanted: []const u8) Allocator.Error!?Session {
    const sessions = try listBuckets(a, io, bucket_list);
    if (std.fmt.parseInt(usize, wanted, 10)) |n| return if (n > 0 and n <= sessions.len) sessions[n - 1] else null else |_| {}
    for (sessions) |s| if (std.ascii.eqlIgnoreCase(s.id, wanted)) return s;
    return null;
}

// ---- tests ------------------------------------------------------------------

const Builder = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    header: transcript.Header = .{ .session_id = "s", .cwd = "/w", .version = "0" },
    tip: ?c.Uuid = null,

    fn add(b: *Builder, role: types.Role, blocks: []const types.Block, structured: []const ?json.Value) !void {
        const uuid = ids.newUuid(std.testing.io);
        try transcript.encode(b.a, b.header, .{ .uuid = uuid, .parent = b.tip, .timestamp_ms = 5, .message = .{ .role = role, .blocks = blocks }, .meta = .{ .structured = structured, .message_id = "m", .request_id = &uuid } }, null, &b.out);
        b.tip = uuid;
    }
    fn say(b: *Builder, role: types.Role, text: []const u8) !void {
        try b.add(role, &.{.{ .text = .{ .text = text } }}, &.{});
    }
    fn mark(b: *Builder) !void {
        try transcript.record(b.a, try json.object(b.a, .{ .type = "active-leaf", .leafUuid = @as([]const u8, &b.tip.?) }), &b.out);
    }
    fn texts(b: *Builder, text: []const u8) ![]const u8 {
        const l = try parse(b.a, text);
        var out: std.ArrayList(u8) = .empty;
        for (l.entries) |e| for (e.message.blocks) |x| try out.print(b.a, "{s} ", .{switch (x) {
            .text => |t| t.text,
            .image => "[img]",
            .tool_use => |t| t.id,
            .tool_result => |t| t.tool_use_id,
            else => "?",
        }});
        return std.mem.trimEnd(u8, out.items, " ");
    }
};

test "resume: chains, leaves and damage" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Builder = .{ .a = a };
    try b.say(.user, "a");
    try b.add(.assistant, &.{ .{ .text = .{ .text = "b" } }, .{ .tool_use = .{ .id = "t1", .name = "Read", .input = json.emptyObject() } } }, &.{});
    try b.add(.user, &.{.{ .tool_result = .{ .tool_use_id = "t1", .content = .{ .string = "x" } } }}, &.{});
    try b.mark();
    try b.say(.user, "c");
    try std.testing.expectEqualStrings("a b t1 t1 c", try b.texts(b.out.items));
    const l = try parse(a, b.out.items);
    try std.testing.expectEqual(4, l.entries.len); // the answer is one message again
    try std.testing.expectEqualStrings(&l.entries[1].uuid, &l.entries[2].parent.?);

    // A half-written new chain does not replace the old one.
    const old = b.tip.?;
    try transcript.record(a, try json.object(a, .{ .type = "active-leaf", .leafUuid = @as([]const u8, &old) }), &b.out);
    b.tip = null;
    try b.say(.user, "summary");
    try std.testing.expectEqualStrings("a b t1 t1 c", try b.texts(b.out.items));
    try b.mark();
    try std.testing.expectEqualStrings("summary", try b.texts(b.out.items));

    // Every cut leaves something readable.
    var single: Builder = .{ .a = a };
    try single.say(.user, "one");
    const whole = single.out.items.len;
    try single.say(.user, "two");
    for (whole..single.out.items.len) |n| {
        const got = try single.texts(single.out.items[0..n]);
        try std.testing.expectEqualStrings(if (n + 1 < single.out.items.len) "one" else "one two", got);
        try std.testing.expectEqual(0, (try parse(a, single.out.items[0..n])).bad_lines);
    }
    const damaged = try std.mem.concat(a, u8, &.{ "garbage\n{\"type\":\"new-kind\"}\n", single.out.items });
    try std.testing.expectEqual(1, (try parse(a, damaged)).bad_lines);
    // The parent is missing.
    const lost = try parse(a, single.out.items[whole..]);
    try std.testing.expect(lost.broken_chain and lost.entries.len == 1);
    // What is left starts with an answer.
    var headless: Builder = .{ .a = a };
    try headless.say(.user, "gone");
    const cut = headless.out.items.len;
    try headless.say(.assistant, "b");
    const rest = try parse(a, headless.out.items[cut..]);
    try std.testing.expect(rest.broken_chain and rest.entries.len == 2 and rest.entries[0].message.role == .user);
    try std.testing.expectEqualStrings(&rest.entries[0].uuid, &rest.entries[1].parent.?);
}

test "resume: calls and results are paired" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const use = struct {
        fn use(id: []const u8) types.Block {
            return .{ .tool_use = .{ .id = id, .name = "x", .input = json.emptyObject() } };
        }
        fn result(id: []const u8, s: []const u8) types.Block {
            return .{ .tool_result = .{ .tool_use_id = id, .content = .{ .string = s } } };
        }
    };
    const got = try repairPairs(a, &.{
        .{ .role = .user, .blocks = &.{ use.result("orphan", "0"), .{ .text = .{ .text = "hi" } } } },
        .{ .role = .assistant, .blocks = &.{ use.use("1"), use.use("2") } },
        .{ .role = .user, .blocks = &.{use.result("2", "two")} },
        .{ .role = .user, .blocks = &.{use.result("2", "again")} },
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "next" } }} },
        .{ .role = .assistant, .blocks = &.{use.use("3")} },
    });
    try std.testing.expectEqual(6, got.len);
    try std.testing.expectEqual(1, got[0].blocks.len);
    try std.testing.expectEqualStrings(interrupted_text, got[2].blocks[0].tool_result.content.string);
    try std.testing.expectEqualStrings("two", got[2].blocks[1].tool_result.content.string);
    try std.testing.expectEqualStrings("next", got[3].blocks[0].text.text);
    try std.testing.expect(got[5].blocks[0].tool_result.is_error);
}

test "resume: file knowledge" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Builder = .{ .a = a };
    const call = struct {
        fn call(al: Allocator, id: []const u8, name: []const u8, input: []const u8) !types.Block {
            return .{ .tool_use = .{ .id = id, .name = name, .input = try json.parse(al, input) } };
        }
    }.call;
    try b.add(.assistant, &.{
        try call(a, "1", "Read", "{\"file_path\":\"/a\"}"),                            try call(a, "2", "Read", "{\"file_path\":\"/part\"}"),
        try call(a, "3", "Write", "{\"file_path\":\"/w\",\"content\":\"new\\r\\n\"}"), try call(a, "4", "Write", "{\"file_path\":\"/bad\",\"content\":\"\"}"),
    }, &.{});
    const whole = try json.parse(a, "{\"type\":\"text\",\"file\":{\"content\":\"x\\n\",\"startLine\":1,\"numLines\":2,\"totalLines\":2}}");
    const page = try json.parse(a, "{\"type\":\"text\",\"file\":{\"content\":\"x\",\"startLine\":1,\"numLines\":1,\"totalLines\":2}}");
    try b.add(.user, &.{
        .{ .tool_result = .{ .tool_use_id = "1", .content = .{ .string = "" } } }, .{ .tool_result = .{ .tool_use_id = "2", .content = .{ .string = "" } } },
        .{ .tool_result = .{ .tool_use_id = "3", .content = .{ .string = "" } } }, .{ .tool_result = .{ .tool_use_id = "4", .content = .{ .string = "" }, .is_error = true } },
    }, &.{ whole, page, null, null });
    var state: c.FileState = .init(std.testing.allocator);
    defer state.deinit();
    try restoreFiles(&state, (try parse(a, b.out.items)).entries);
    var want: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("x\n", &want, .{});
    try std.testing.expectEqualSlices(u8, &want, &state.get("/a").?.hash);
    try std.testing.expectEqual(5, state.get("/w").?.mtime_ms);
    try std.testing.expectEqualSlices(u8, &text_file.hash("new\n"), &state.get("/w").?.hash);
    try std.testing.expect(state.get("/part") == null and state.get("/bad") == null);
}

test "resume: listing sessions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };
    const one = "11111111-2222-4333-8444-555555555555";
    const two = "21111111-2222-4333-8444-555555555555";
    const other = "31111111-2222-4333-8444-555555555555";
    for ([_][2][]const u8{ .{ one, "/w" }, .{ two, "/w" }, .{ other, "/elsewhere" } }, 0..) |x, i| {
        var b: Builder = .{ .a = a, .header = .{ .session_id = x[0], .cwd = x[1], .version = "0" } };
        // Longer than what is probed at once.
        try b.say(.user, @import("../test_util.zig").repeat("long ", 30_000));
        try transcript.record(a, try json.object(a, .{ .type = "last-prompt", .lastPrompt = x[0][0..3] }), &b.out);
        try b.say(.assistant, "ok");
        const name = try std.fmt.allocPrint(a, "{s}.jsonl", .{x[0]});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = b.out.items });
        try tmp.dir.setTimestamps(io, name, .{ .modify_timestamp = .init(.{ .nanoseconds = @intCast((i + 1) * std.time.ns_per_s) }) });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "41111111-2222-4333-8444-555555555555.jsonl", .data = "{\"type\":\"runtime-config\"}\n" });
    const got = try list(a, io, data, "/w");
    try std.testing.expectEqual(2, got.len);
    try std.testing.expectEqualStrings(two, got[0].id);
    try std.testing.expectEqualStrings("211", got[0].title);
    try std.testing.expectEqualStrings(one, (try find(a, io, data, "/w", "2")).?);
    try std.testing.expectEqualStrings(one, (try find(a, io, data, "/w", one)).?);
    for ([_][]const u8{ "0", "3", "../../x", other, "" }) |s| try std.testing.expect(try find(a, io, data, "/w", s) == null);

    // custom-title wins over last-prompt, preserves latest on rename, and allows duplicate names.
    var named: Builder = .{ .a = a, .header = .{ .session_id = one, .cwd = "/w", .version = "0" } };
    try transcript.record(a, try json.object(a, .{ .type = "custom-title", .sessionId = one, .customTitle = "  First\tName  " }), &named.out);
    try named.say(.user, "prompt");
    try transcript.record(a, try json.object(a, .{ .type = "last-prompt", .sessionId = one, .lastPrompt = "prompt" }), &named.out);
    try transcript.record(a, try json.object(a, .{ .type = "custom-title", .sessionId = one, .customTitle = "Shared\nName" }), &named.out);
    try tmp.dir.writeFile(io, .{ .sub_path = one ++ ".jsonl", .data = named.out.items });
    try tmp.dir.setTimestamps(io, one ++ ".jsonl", .{ .modify_timestamp = .init(.{ .nanoseconds = 10 * std.time.ns_per_s }) });

    const loaded = try load(a, io, try data.transcript(a, one));
    try std.testing.expectEqualStrings("Shared\nName", loaded.custom_title.?);
    const listed = try list(a, io, data, "/w");
    try std.testing.expectEqualStrings("Shared Name", listed[0].title);
    // Names are not accepted by find (--resume matches only UUID or list index).
    try std.testing.expect(try find(a, io, data, "/w", "Shared Name") == null);
}

test "resume: a session of QC" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const u = "1111111-1111-4111-8111-111111111111\"";
    // Records of its own are between the messages, and between parts of one.
    const text = "{\"type\":\"attachment\",\"uuid\":\"1" ++ u ++ ",\"parentUuid\":null,\"cwd\":\"/w\",\"attachment\":{\"type\":\"environment\"}}\n" ++
        "{\"type\":\"user\",\"uuid\":\"2" ++ u ++ ",\"parentUuid\":\"1" ++ u ++ ",\"cwd\":\"/w\",\"message\":{\"content\":\"hi\"}}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"3" ++ u ++ ",\"parentUuid\":\"2" ++ u ++ ",\"cwd\":\"/w\",\"message\":{\"id\":\"m\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"hm\",\"signature\":\"s\"}]}}\n" ++
        "{\"type\":\"system\",\"subtype\":\"informational\",\"uuid\":\"4" ++ u ++ ",\"parentUuid\":\"3" ++ u ++ ",\"cwd\":\"/w\"}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"5" ++ u ++ ",\"parentUuid\":\"4" ++ u ++ ",\"cwd\":\"/w/sub\",\"message\":{\"id\":\"m\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}\n" ++
        "{\"type\":\"active-leaf\",\"leafUuid\":\"5" ++ u ++ "}\n{\"type\":\"last-prompt\",\"lastPrompt\":\"hi\"}\n{\"type\":\"ai-title\",\"aiTitle\":\"Greeting\"}\n";
    const loaded = try parse(a, text);
    try std.testing.expect(!loaded.broken_chain and loaded.bad_lines == 0);
    try std.testing.expectEqual(2, loaded.entries.len);
    const answer = loaded.entries[1];
    try std.testing.expectEqual(2, answer.message.blocks.len);
    try std.testing.expectEqualStrings(&loaded.entries[0].uuid, &answer.parent.?);
    // Signatures of a Qoder model are of no use to another provider.
    const sent = try @import("../model/history.zig").normalize(a, &.{ loaded.entries[0].message, answer.message }, "p");
    try std.testing.expectEqualStrings("hm", sent[1].blocks[0].text.text);
    var out: std.ArrayList(u8) = .empty;
    try transcript.encode(a, .{ .session_id = "s", .cwd = "/w", .version = "0" }, answer, null, &out);
    try std.testing.expect(std.mem.find(u8, out.items, "customProviderId") == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "11111111-2222-4333-8444-555555555555.jsonl", .data = text });
    const listed = try list(a, io, .{ .root = root, .project = root }, "/w");
    try std.testing.expectEqual(1, listed.len);
    try std.testing.expectEqualStrings("Greeting", listed[0].title);
    // Ids that are not UUIDs are kept for whoever goes on in the file.
    const odd = try parse(a, "{\"type\":\"user\",\"uuid\":\"usr:x\",\"parentUuid\":null,\"message\":{\"content\":\"one\"}}\n" ++
        "{\"type\":\"attachment\",\"uuid\":\"2" ++ u ++ ",\"parentUuid\":\"usr:x\"}\n" ++
        "{\"type\":\"user\",\"uuid\":\"my turn\",\"parentUuid\":\"2" ++ u ++ ",\"message\":{\"content\":\"two\"}}\n{\"type\":\"active-leaf\",\"leafUuid\":\"my turn\"}\n");
    try std.testing.expect(!odd.broken_chain and odd.entries.len == 2 and odd.names.len == 2);
    out = .empty;
    try transcript.encode(a, .{ .session_id = "s", .cwd = "/w", .version = "0", .names = odd.names }, .{
        .uuid = ids.newUuid(io),
        .parent = odd.entries[1].uuid,
        .timestamp_ms = 0,
        .message = .{ .role = .user, .blocks = &.{} },
    }, null, &out);
    try std.testing.expect(std.mem.find(u8, out.items, "\"parentUuid\":\"my turn\"") != null);
    // Nothing but such records, with the start missing.
    const links = try parse(a, "{\"type\":\"attachment\",\"uuid\":\"2" ++ u ++ ",\"parentUuid\":\"1" ++ u ++ "}\n");
    try std.testing.expect(links.broken_chain and links.entries.len == 0);
}

test "resume: what QC does not keep in a single line of parents" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two tools at once: each result belongs to the block with its call.
    const both = "{\"type\":\"user\",\"uuid\":\"u1\",\"parentUuid\":null,\"message\":{\"content\":\"go\"}}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"a1\",\"parentUuid\":\"u1\",\"message\":{\"id\":\"m\",\"content\":[{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"Bash\",\"input\":{}}]}}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"a2\",\"parentUuid\":\"a1\",\"message\":{\"id\":\"m\",\"content\":[{\"type\":\"tool_use\",\"id\":\"c2\",\"name\":\"Bash\",\"input\":{}}]}}\n";
    const r1 = "{\"type\":\"user\",\"uuid\":\"r1\",\"parentUuid\":\"a1\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"c1\",\"content\":\"one\"}]}}\n";
    const r2 = "{\"type\":\"user\",\"uuid\":\"r2\",\"parentUuid\":\"a2\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"c2\",\"content\":\"two\"}]}}\n";
    for ([_][]const u8{ both ++ r1 ++ r2, both ++ r2 ++ r1 }, [_][]const u8{ "r2", "r1" }) |text, end| {
        const queued = try std.fmt.allocPrint(a, "{s}{{\"type\":\"attachment\",\"uuid\":\"q\",\"parentUuid\":\"{s}\",\"attachment\":{{\"type\":\"queued_command\",\"prompt\":\"and this\"}}}}\n", .{ text, end });
        const x = try parse(a, queued);
        try std.testing.expectEqual(5, x.entries.len);
        try std.testing.expectEqual(2, x.entries[1].message.blocks.len);
        var messages: [5]c.Message = undefined;
        for (&messages, x.entries) |*m, e| m.* = e.message;
        const paired = try repairPairs(a, &messages);
        try std.testing.expectEqualStrings("one", paired[2].blocks[0].tool_result.content.string);
        try std.testing.expectEqualStrings("two", paired[2].blocks[1].tool_result.content.string);
        // Written while the tools ran.
        try std.testing.expectEqualStrings("and this", paired[3].blocks[0].text.text);
        // Taken back.
        try std.testing.expectEqual(0, (try parse(a, try std.fmt.allocPrint(a, "{s}{{\"type\":\"active-leaf\",\"leafUuid\":null}}\n", .{queued}))).entries.len);
    }

    // A request that failed is not an answer.
    const failed = try parse(a, "{\"type\":\"user\",\"uuid\":\"f1\",\"parentUuid\":null,\"message\":{\"content\":\"go\"}}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"f2\",\"parentUuid\":\"f1\",\"isApiErrorMessage\":true,\"message\":{\"id\":\"e\",\"content\":[{\"type\":\"text\",\"text\":\"HTTP 400\"}]}}\n" ++
        "{\"type\":\"user\",\"uuid\":\"f3\",\"parentUuid\":\"f2\",\"message\":{\"content\":\"again\"}}\n");
    try std.testing.expect(!failed.broken_chain and failed.entries.len == 2 and failed.entries[1].message.role == .user);

    // The end of the conversation was kept by a compaction.
    const compacted = "{\"type\":\"user\",\"uuid\":\"old\",\"parentUuid\":null,\"message\":{\"content\":\"old\"}}\n" ++
        "{\"type\":\"user\",\"uuid\":\"k1\",\"parentUuid\":\"old\",\"message\":{\"content\":\"k1\"}}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"k2\",\"parentUuid\":\"k1\",\"message\":{\"id\":\"n\",\"content\":[{\"type\":\"text\",\"text\":\"k2\"}]}}\n" ++
        "{\"type\":\"system\",\"subtype\":\"compact_boundary\",\"uuid\":\"b\",\"parentUuid\":null,\"compactMetadata\":{\"preservedSegment\":{\"headUuid\":\"k1\",\"anchorUuid\":\"s\",\"tailUuid\":\"k2\"MORE}}}\n" ++
        "{\"type\":\"user\",\"uuid\":\"s\",\"parentUuid\":\"b\",\"isCompactSummary\":true,\"message\":{\"content\":\"summary\"}}\n";
    for ([_][]const u8{ "", ",\"messageUuids\":[\"k1\",\"k2\"]" }) |more| for ([_][]const u8{ "k2", "s" }) |parent| {
        const text = try std.mem.replaceOwned(u8, a, compacted, "MORE", more);
        const x = try parse(a, try std.fmt.allocPrint(a, "{s}{{\"type\":\"user\",\"uuid\":\"n\",\"parentUuid\":\"{s}\",\"message\":{{\"content\":\"new\"}}}}\n", .{ text, parent }));
        try std.testing.expectEqual(5, x.entries.len);
        for (x.entries[1..], [_][]const u8{ "summary", "k1", "k2", "new" }) |e, want| try std.testing.expectEqualStrings(want, e.message.blocks[0].text.text);
    };
}

test "resume: session line with lone surrogate loads with U+FFFD" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const line =
        "{\"type\":\"user\",\"uuid\":\"11111111-1111-4111-8111-111111111111\",\"parentUuid\":null,\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"message\":{\"role\":\"user\",\"content\":\"hi \\ud83d\"}}\n";
    const loaded = try parse(arena.allocator(), line);
    try std.testing.expectEqual(@as(usize, 0), loaded.bad_lines);
    try std.testing.expectEqual(@as(usize, 1), loaded.entries.len);
    try std.testing.expectEqualStrings("hi \u{FFFD}", loaded.entries[0].message.blocks[0].text.text);
}

test "resume: old session with invalid tool name preserves transcript and sanitizes outbound request" {
    const history = @import("../model/history.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var b: Builder = .{ .a = a, .header = .{ .session_id = "11111111-2222-4333-8444-555555555555", .cwd = "/w", .version = "0" } };
    try b.say(.user, "hi");
    try b.add(.assistant, &.{.{ .tool_use = .{ .id = "call_1", .name = "functions.my tool", .input = json.emptyObject() } }}, &.{});
    try b.add(.user, &.{.{ .tool_result = .{ .tool_use_id = "call_1", .content = .{ .string = "Error: Tool \"functions.my tool\" not found." }, .is_error = true } }}, &.{});
    try b.say(.assistant, "ok");

    const loaded = try parse(a, b.out.items);
    try std.testing.expectEqual(@as(usize, 4), loaded.entries.len);
    try std.testing.expectEqualStrings("functions.my tool", loaded.entries[1].message.blocks[0].tool_use.name);

    const raw = try a.alloc(types.Message, loaded.entries.len);
    for (raw, loaded.entries) |*m, e| m.* = e.message;
    const outbound = try history.normalize(a, raw, "p");
    try std.testing.expectEqualStrings("functions_my_tool_vme3lz", outbound[1].blocks[0].tool_use.name);
    // Loaded transcript entry keeps the original unsanitized name.
    try std.testing.expectEqualStrings("functions.my tool", loaded.entries[1].message.blocks[0].tool_use.name);
}

test "resume: worktree-state entries parse enter, exit, and pendingExit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entered =
        \\{"type":"user","uuid":"31111111-2222-4333-8444-555555555555","cwd":"/repo","message":{"content":"hi"}}
        \\{"type":"worktree-state","sessionId":"s1","worktreeSession":{"originalCwd":"/repo","worktreePath":"/repo/.qoder/worktrees/f","worktreeCwd":"/repo/.qoder/worktrees/f","worktreeName":"f","worktreeBranch":"worktree-f","lifecycle":"owner","hookBased":false,"enteredExisting":false},"timestamp":"2026-01-01T00:00:00.000Z"}
        \\
    ;
    const l1 = try parse(a, entered);
    try std.testing.expect(l1.worktree_session != null);
    try std.testing.expectEqualStrings("/repo", l1.worktree_session.?.original_cwd);
    try std.testing.expectEqualStrings("/repo/.qoder/worktrees/f", l1.worktree_session.?.worktree_path);
    try std.testing.expectEqual(WorktreeLifecycle.owner, l1.worktree_session.?.lifecycle);
    try std.testing.expect(!l1.worktree_pending_exit);

    const exited = entered ++ "{\"type\":\"worktree-state\",\"sessionId\":\"s1\",\"worktreeSession\":null,\"pendingExit\":true,\"timestamp\":\"2026-01-01T00:01:00.000Z\"}\n";
    const l2 = try parse(a, exited);
    try std.testing.expect(l2.worktree_session == null);
    try std.testing.expect(l2.worktree_pending_exit);
    try std.testing.expect(l2.worktree_pending_exit_state == null);

    // QC writes pendingExit inside worktreeSession when an exit is in flight.
    const qc_pending = entered ++ "{\"type\":\"worktree-state\",\"sessionId\":\"s1\",\"worktreeSession\":{\"originalCwd\":\"/repo\",\"worktreePath\":\"/repo/.qoder/worktrees/f\",\"worktreeCwd\":\"/repo/.qoder/worktrees/f\",\"worktreeName\":\"f\",\"worktreeBranch\":\"worktree-f\",\"sessionId\":\"s1\",\"lifecycle\":\"owner\",\"pendingExit\":true},\"timestamp\":\"2026-01-01T00:02:00.000Z\"}\n";
    const l3 = try parse(a, qc_pending);
    try std.testing.expect(l3.worktree_session == null);
    try std.testing.expect(l3.worktree_pending_exit);
    try std.testing.expect(l3.worktree_pending_exit_state != null);
    try std.testing.expectEqualStrings("/repo", l3.worktree_pending_exit_state.?.original_cwd);
    try std.testing.expectEqualStrings("/repo/.qoder/worktrees/f", l3.worktree_pending_exit_state.?.worktree_path);

    // Outer pendingExit beside an object worktreeSession is also accepted.
    const outer_pending = entered ++ "{\"type\":\"worktree-state\",\"sessionId\":\"s1\",\"pendingExit\":true,\"worktreeSession\":{\"originalCwd\":\"/repo\",\"worktreePath\":\"/repo/.qoder/worktrees/f\",\"worktreeCwd\":\"/repo/.qoder/worktrees/f\",\"worktreeName\":\"f\",\"sessionId\":\"s1\",\"lifecycle\":\"owner\"},\"timestamp\":\"2026-01-01T00:02:30.000Z\"}\n";
    const l4 = try parse(a, outer_pending);
    try std.testing.expect(l4.worktree_session == null);
    try std.testing.expect(l4.worktree_pending_exit);
    try std.testing.expect(l4.worktree_pending_exit_state != null);

    // Malformed worktreeSession with pendingExit: true still clears earlier active session.
    const malformed_pending = entered ++ "{\"type\":\"worktree-state\",\"sessionId\":\"s1\",\"worktreeSession\":{\"pendingExit\":true},\"timestamp\":\"2026-01-01T00:02:45.000Z\"}\n";
    const l4b = try parse(a, malformed_pending);
    try std.testing.expect(l4b.worktree_session == null);
    try std.testing.expect(l4b.worktree_pending_exit);
    try std.testing.expect(l4b.worktree_pending_exit_state == null);

    // Final null entry clears pendingExit.
    const settled = qc_pending ++ "{\"type\":\"worktree-state\",\"sessionId\":\"s1\",\"worktreeSession\":null,\"timestamp\":\"2026-01-01T00:03:00.000Z\"}\n";
    const l5 = try parse(a, settled);
    try std.testing.expect(l5.worktree_session == null);
    try std.testing.expect(!l5.worktree_pending_exit);
    try std.testing.expect(l5.worktree_pending_exit_state == null);
}

test "resume: decodes forkedFrom and QC plan attachments without re-sending them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\{"type":"user","uuid":"11111111-1111-4111-8111-111111111111","parentUuid":null,"forkedFrom":{"sessionId":"src","messageUuid":"00000000-0000-4000-8000-000000000001"},"message":{"role":"user","content":"forked"}}
        \\{"type":"user","uuid":"22222222-2222-4222-8222-222222222222","parentUuid":"11111111-1111-4111-8111-111111111111","message":{"role":"user","content":"live"}}
        \\{"type":"attachment","uuid":"33333333-3333-4333-8333-333333333333","parentUuid":"22222222-2222-4222-8222-222222222222","attachment":{"type":"plan_mode_exit"}}
        \\
    ;
    const loaded = try parse(a, raw);
    try std.testing.expectEqual(@as(usize, 2), loaded.entries.len);
    try std.testing.expect(loaded.entries[0].meta.forked);
    try std.testing.expect(!loaded.entries[1].meta.forked);
    try std.testing.expectEqual(@as(usize, 1), loaded.plan_events.len);
    try std.testing.expectEqual(@as(@TypeOf(loaded.plan_events[0].kind), .exit), loaded.plan_events[0].kind);
    try std.testing.expectEqualStrings("22222222-2222-4222-8222-222222222222", &loaded.plan_events[0].after_uuid.?);
}

test "resume: runtime-config restores full fields and falls back to last assistant model" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Last runtime-config replaces earlier ones completely (including explicit nulls).
    const multi_rc =
        \\{"type":"user","uuid":"11111111-1111-4111-8111-111111111111","parentUuid":null,"message":{"role":"user","content":"hi"}}
        \\{"type":"runtime-config","sessionId":"s","model":"p/old","reasoningEffort":"low","contextWindow":200000,"generation":{"temperature":0.2},"timestamp":1}
        \\{"type":"runtime-config","sessionId":"s","model":"p/new","reasoningEffort":"high","contextWindow":null,"generation":{"temperature":0.7,"reasoning":{"effort":"high","preserve":false}},"timestamp":2}
        \\
    ;
    const l1 = try parse(a, multi_rc);
    try std.testing.expectEqualStrings("p/new", l1.model.?);
    try std.testing.expectEqual(providers.Effort.high, l1.runtime_config.reasoning_effort.set);
    try std.testing.expectEqual(@as(@TypeOf(l1.runtime_config.context_window), .cleared), l1.runtime_config.context_window);
    try std.testing.expectEqual(@as(f64, 0.7), l1.runtime_config.generation.set.temperature.?);
    try std.testing.expectEqual(false, l1.runtime_config.generation.set.preserve.?);

    // Without runtime-config model, falls back to last real assistant message,
    // skipping compact summary, meta, <synthetic>, empty, and API error messages.
    const fallback_raw =
        \\{"type":"user","uuid":"11111111-1111-4111-8111-111111111111","parentUuid":null,"message":{"role":"user","content":"hi"}}
        \\{"type":"assistant","uuid":"22222222-2222-4222-8222-222222222222","parentUuid":"11111111-1111-4111-8111-111111111111","message":{"id":"m1","role":"assistant","model":"p/older","content":[{"type":"text","text":"one"}]}}
        \\{"type":"assistant","uuid":"33333333-3333-4333-8333-333333333333","parentUuid":"22222222-2222-4222-8222-222222222222","message":{"id":"m2","role":"assistant","model":"  p/real  ","content":[{"type":"text","text":"two"}]}}
        \\{"type":"assistant","uuid":"44444444-4444-4444-8444-444444444444","parentUuid":"33333333-3333-4333-8333-333333333333","isCompactSummary":true,"message":{"id":"m3","role":"assistant","model":"p/compact","content":[{"type":"text","text":"sum"}]}}
        \\{"type":"assistant","uuid":"55555555-5555-4555-8555-555555555555","parentUuid":"44444444-4444-4444-8444-444444444444","isMeta":true,"message":{"id":"m4","role":"assistant","model":"p/meta","content":[{"type":"text","text":"meta"}]}}
        \\{"type":"assistant","uuid":"66666666-6666-4666-8666-666666666666","parentUuid":"55555555-5555-4555-8555-555555555555","message":{"id":"m5","role":"assistant","model":"<synthetic>","content":[{"type":"text","text":"syn"}]}}
        \\{"type":"assistant","uuid":"77777777-7777-4777-8777-777777777777","parentUuid":"66666666-6666-4666-8666-666666666666","isApiErrorMessage":true,"message":{"id":"m6","role":"assistant","model":"p/err","content":[{"type":"text","text":"err"}]}}
        \\{"type":"runtime-config","sessionId":"s","reasoningEffort":"medium","timestamp":3}
        \\
    ;
    const l2 = try parse(a, fallback_raw);
    try std.testing.expectEqualStrings("p/real", l2.model.?);
    try std.testing.expect(l2.model_provider == null);
    try std.testing.expect(l2.runtime_config.model == null);
    try std.testing.expectEqual(providers.Effort.medium, l2.runtime_config.reasoning_effort.set);

    // Custom-provider assistant message preserves customProviderId for model-key lookup.
    const custom_fallback =
        \\{"type":"user","uuid":"11111111-1111-4111-8111-111111111111","parentUuid":null,"message":{"role":"user","content":"hi"}}
        \\{"type":"assistant","uuid":"22222222-2222-4222-8222-222222222222","parentUuid":"11111111-1111-4111-8111-111111111111","modelSource":"custom","customProviderId":"myprov","message":{"id":"m1","role":"assistant","model":"m2","content":[{"type":"text","text":"ok"}]}}
        \\
    ;
    const l3 = try parse(a, custom_fallback);
    try std.testing.expectEqualStrings("m2", l3.model.?);
    try std.testing.expectEqualStrings("myprov", l3.model_provider.?);
}

test "resume: --resume-session-at truncates lineage, crosses compact boundaries, and filters unresolved tools" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const usr1 = "11111111-1111-4111-8111-111111111111";
    const a1 = "22222222-2222-4222-8222-222222222222";
    const cb = "33333333-3333-4333-8333-333333333333";
    const sm = "44444444-4444-4444-8444-444444444444";
    const usr2 = "55555555-5555-4555-8555-555555555555";
    const a2 = "66666666-6666-4666-8666-666666666666";
    const tr = "77777777-7777-4777-8777-777777777777";
    const a3 = "88888888-8888-4888-8888-888888888888";

    const raw =
        "{\"type\":\"user\",\"uuid\":\"" ++ usr1 ++ "\",\"parentUuid\":null,\"message\":{\"role\":\"user\",\"content\":\"first\"}}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"" ++ a1 ++ "\",\"parentUuid\":\"" ++ usr1 ++ "\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"reply1\"}]}}\n" ++
        "{\"type\":\"system\",\"subtype\":\"compact_boundary\",\"uuid\":\"" ++ cb ++ "\",\"parentUuid\":null,\"logicalParentUuid\":\"" ++ a1 ++ "\",\"content\":\"Conversation compacted\"}\n" ++
        "{\"type\":\"user\",\"uuid\":\"" ++ sm ++ "\",\"parentUuid\":\"" ++ cb ++ "\",\"isCompactSummary\":true,\"message\":{\"role\":\"user\",\"content\":\"Summary\"}}\n" ++
        "{\"type\":\"user\",\"uuid\":\"" ++ usr2 ++ "\",\"parentUuid\":\"" ++ sm ++ "\",\"message\":{\"role\":\"user\",\"content\":\"second\"}}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"" ++ a2 ++ "\",\"parentUuid\":\"" ++ usr2 ++ "\",\"message\":{\"id\":\"m2\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"calling\"},{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Read\",\"input\":{\"file_path\":\"/a\"}}]}}\n" ++
        "{\"type\":\"user\",\"uuid\":\"" ++ tr ++ "\",\"parentUuid\":\"" ++ a2 ++ "\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t1\",\"content\":\"ok\"}]}}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"" ++ a3 ++ "\",\"parentUuid\":\"" ++ tr ++ "\",\"message\":{\"id\":\"m3\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}}\n";

    // 1. Cut BEFORE compact_boundary restores pre-compact history!
    const pre = (try parseWithOptions(a, raw, .{ .resume_session_at = a1 })).ok;
    try std.testing.expectEqual(@as(usize, 2), pre.entries.len);
    try std.testing.expectEqualStrings("first", pre.entries[0].message.blocks[0].text.text);
    try std.testing.expectEqualStrings("reply1", pre.entries[1].message.blocks[0].text.text);
    try std.testing.expectEqualStrings(a1, &pre.retained_leaf.?);

    // 2. Cut AFTER compact_boundary keeps from compact_boundary onward and filters unresolved tool_use!
    const mid = (try parseWithOptions(a, raw, .{ .resume_session_at = a2 })).ok;
    try std.testing.expectEqual(@as(usize, 4), mid.entries.len); // cb, summary, usr2, a2 (with tool_use stripped)
    try std.testing.expect(mid.entries[0].meta.kind == .compact_boundary);
    try std.testing.expectEqualStrings("Summary", mid.entries[1].message.blocks[0].text.text);
    try std.testing.expectEqualStrings("second", mid.entries[2].message.blocks[0].text.text);
    try std.testing.expectEqual(@as(usize, 1), mid.entries[3].message.blocks.len);
    try std.testing.expectEqualStrings("calling", mid.entries[3].message.blocks[0].text.text);
    try std.testing.expectEqualStrings(a2, &mid.retained_leaf.?);

    // 3. Missing resume point fails cleanly (with session id on fork).
    const miss = (try parseWithOptions(a, raw, .{ .resume_session_at = "nope" })).fail;
    try std.testing.expectEqualStrings("Error resuming session: Resume point \"nope\" was not found.", miss);
    const miss_fork = (try parseWithOptions(a, raw, .{ .resume_session_at = "nope", .fork = true, .session_id = "sid-1" })).fail;
    try std.testing.expectEqualStrings("Error resuming session: Resume point \"nope\" was not found in session \"sid-1\".", miss_fork);
}

test "resume: --resume-drops-turn validates discarded suffix per QC" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const usr1 = "11111111-1111-4111-8111-111111111111";
    const a1 = "22222222-2222-4222-8222-222222222222";
    const usr2 = "33333333-3333-4333-8333-333333333333";
    const a2 = "44444444-4444-4444-8444-444444444444";
    const usr3 = "55555555-5555-4555-8555-555555555555";
    const att = "66666666-6666-4666-8666-666666666666";

    const base =
        "{\"type\":\"user\",\"uuid\":\"" ++ usr1 ++ "\",\"parentUuid\":null,\"message\":{\"role\":\"user\",\"content\":\"first\"}}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"" ++ a1 ++ "\",\"parentUuid\":\"" ++ usr1 ++ "\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"r1\"}]}}\n" ++
        "{\"type\":\"attachment\",\"uuid\":\"" ++ att ++ "\",\"parentUuid\":\"" ++ a1 ++ "\",\"attachment\":{\"type\":\"task_reminder\"}}\n" ++
        "{\"type\":\"user\",\"uuid\":\"" ++ usr2 ++ "\",\"parentUuid\":\"" ++ att ++ "\",\"message\":{\"role\":\"user\",\"content\":\"second\"}}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"" ++ a2 ++ "\",\"parentUuid\":\"" ++ usr2 ++ "\",\"message\":{\"id\":\"m2\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"r2\"}]}}\n";

    // Valid: drops only usr2 (+ leading furniture attachment + assistant reply).
    const ok = (try parseWithOptions(a, base, .{ .resume_session_at = a1, .resume_drops_turn = usr2 })).ok;
    try std.testing.expectEqual(@as(usize, 2), ok.entries.len);

    // Valid: cutting at leaf (nothing discarded) still succeeds when declared turn is a UUID.
    const leaf_ok = (try parseWithOptions(a, base, .{ .resume_session_at = a2, .resume_drops_turn = usr2 })).ok;
    try std.testing.expectEqual(@as(usize, 4), leaf_ok.entries.len);

    // Reject non-UUID declared turn.
    const bad_uuid = (try parseWithOptions(a, base, .{ .resume_session_at = a1, .resume_drops_turn = "not-a-uuid" })).fail;
    try std.testing.expect(std.mem.find(u8, bad_uuid, "declared turn id is not a UUID: not-a-uuid") != null);

    // Reject wrong first turn UUID.
    const wrong_turn = (try parseWithOptions(a, base, .{ .resume_session_at = a1, .resume_drops_turn = usr3 })).fail;
    try std.testing.expect(std.mem.find(u8, wrong_turn, "range does not start with the declared turn prompt") != null);

    // Reject when a second user turn arrived after usr2.
    const extra_turn = base ++ "{\"type\":\"user\",\"uuid\":\"" ++ usr3 ++ "\",\"parentUuid\":\"" ++ a2 ++ "\",\"message\":{\"role\":\"user\",\"content\":\"third\"}}\n";
    const two_turns = (try parseWithOptions(a, extra_turn, .{ .resume_session_at = a1, .resume_drops_turn = usr2 })).fail;
    try std.testing.expect(std.mem.find(u8, two_turns, "not attributable to the declared turn") != null);

    // Reject absorbed queued_command attachment.
    const queued = base ++ "{\"type\":\"attachment\",\"uuid\":\"" ++ usr3 ++ "\",\"parentUuid\":\"" ++ a2 ++ "\",\"attachment\":{\"type\":\"queued_command\",\"prompt\":\"wait\"}}\n";
    const q_err = (try parseWithOptions(a, queued, .{ .resume_session_at = a1, .resume_drops_turn = usr2 })).fail;
    try std.testing.expect(std.mem.find(u8, q_err, "range contains absorbed queued content") != null);

    // Reject externally-sourced user entry.
    const ext = base ++ "{\"type\":\"user\",\"uuid\":\"" ++ usr3 ++ "\",\"parentUuid\":\"" ++ a2 ++ "\",\"origin\":{\"kind\":\"task-notification\"},\"message\":{\"role\":\"user\",\"content\":\"done\"}}\n";
    const ext_err = (try parseWithOptions(a, ext, .{ .resume_session_at = a1, .resume_drops_turn = usr2 })).fail;
    try std.testing.expect(std.mem.find(u8, ext_err, "range contains an externally-sourced user entry") != null);
}

test "resume: decodes QC language attachments along active chain" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\{"type":"user","uuid":"11111111-1111-4111-8111-111111111111","parentUuid":null,"message":{"role":"user","content":"hi"}}
        \\{"type":"attachment","uuid":"22222222-2222-4222-8222-222222222222","parentUuid":"11111111-1111-4111-8111-111111111111","attachment":{"type":"language","language":"Chinese"}}
        \\{"type":"attachment","uuid":"33333333-3333-4333-8333-333333333333","parentUuid":"22222222-2222-4222-8222-222222222222","attachment":{"type":"language","language":"French","supersedesPrevious":true}}
        \\{"type":"attachment","uuid":"44444444-4444-4444-8444-444444444444","parentUuid":"33333333-3333-4333-8333-333333333333","attachment":{"type":"language"}}
        \\
    ;
    const loaded = try parse(a, raw);
    try std.testing.expectEqual(@as(usize, 1), loaded.entries.len);
    try std.testing.expectEqual(@as(usize, 3), loaded.language_events.len);
    try std.testing.expectEqualStrings("Chinese", loaded.language_events[0].language.?);
    try std.testing.expect(!loaded.language_events[0].supersedes_previous);
    try std.testing.expectEqualStrings("French", loaded.language_events[1].language.?);
    try std.testing.expect(loaded.language_events[1].supersedes_previous);
    try std.testing.expect(loaded.language_events[2].language == null);
    try std.testing.expectEqualStrings("11111111-1111-4111-8111-111111111111", &loaded.language_events[2].after_uuid.?);

    // Attachment after a multi-block assistant turn anchors to the merged entry's head UUID.
    const multi_block =
        \\{"type":"user","uuid":"11111111-1111-4111-8111-111111111111","parentUuid":null,"message":{"role":"user","content":"hi"}}
        \\{"type":"assistant","uuid":"22222222-2222-4222-8222-222222222222","parentUuid":"11111111-1111-4111-8111-111111111111","requestId":"r1","message":{"id":"m1","role":"assistant","content":[{"type":"thinking","thinking":"hmm"}]}}
        \\{"type":"assistant","uuid":"33333333-3333-4333-8333-333333333333","parentUuid":"22222222-2222-4222-8222-222222222222","requestId":"r1","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"ok"}]}}
        \\{"type":"attachment","uuid":"44444444-4444-4444-8444-444444444444","parentUuid":"33333333-3333-4333-8333-333333333333","attachment":{"type":"language","language":"Japanese"}}
        \\
    ;
    const loaded_multi = try parse(a, multi_block);
    try std.testing.expectEqual(@as(usize, 2), loaded_multi.entries.len);
    try std.testing.expectEqual(@as(usize, 1), loaded_multi.language_events.len);
    try std.testing.expectEqualStrings("Japanese", loaded_multi.language_events[0].language.?);
    try std.testing.expectEqualStrings(&loaded_multi.entries[1].uuid, &loaded_multi.language_events[0].after_uuid.?);
}
