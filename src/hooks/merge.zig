//! Turns what several hooks said into one outcome. Follows QC
//! `core/hooks/hookAggregator.ts` and `attachments/models/hook-attachments.ts`.
//! Pure.

const std = @import("std");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Effect = @import("output.zig").Effect;
const Allocator = std.mem.Allocator;

/// For each text that hooks give the model. In UTF-16 units.
pub const max_text = 10_000;

/// Text that was cut and has to be saved.
pub const Overflow = struct { path: []const u8, text: []const u8 };

pub const Merged = struct {
    outcome: c.HookOutcome = .{},
    /// For the user, not for the model.
    system_message: []const u8 = "",
    overflow: []const Overflow = &.{},
};

pub const Files = struct {
    /// Where cut text goes; null when nothing can be saved.
    ptr: *anyopaque,
    newPath: *const fn (*anyopaque, Allocator) Allocator.Error!?[]const u8,
};

/// `list` is in the order the hooks were declared.
pub fn merge(a: Allocator, event: c.HookEvent, tool_name: []const u8, list: []const Effect, files: Files) Allocator.Error!Merged {
    var out: c.HookOutcome = .{};
    var reasons: std.ArrayList([]const u8) = .empty;
    var injections: std.ArrayList([]const u8) = .empty;
    var stops: std.ArrayList([]const u8) = .empty;
    var contexts: std.ArrayList([]const u8) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    var messages: std.ArrayList([]const u8) = .empty;
    var wt_errors: std.ArrayList([]const u8) = .empty;
    var wt_path: []const u8 = "";
    var wt_stdout_path: []const u8 = "";
    var wt_status_set: std.EnumSet(c.WorktreeRemoveStatus) = .empty;
    var wt_succeeded: usize = 0;
    var quiet = false;
    for (list) |e| {
        if (e.failed) {
            if (e.failure_message.len > 0) try wt_errors.append(a, e.failure_message);
            continue;
        }
        const x = &e.outcome;
        if (!x.ran) continue;
        out.ran = true;
        wt_succeeded += 1;
        if (e.worktree_path.len > 0 and wt_path.len == 0) wt_path = e.worktree_path;
        if (event == .WorktreeCreate and wt_stdout_path.len == 0) {
            const trimmed = util.trimSpace(e.text);
            if (trimmed.len > 0) wt_stdout_path = trimmed;
        }
        if (e.worktree_remove_status) |st| wt_status_set.insert(st);
        // deny > ask > allow > none. Of several refusals the last one is named.
        const higher = @backingInt(x.decision) > @backingInt(out.decision);
        if (higher or (x.decision == out.decision and x.decision != .none and x.decision != .allow)) {
            out.decision = x.decision;
            out.hook_name = x.hook_name;
            out.hook_command = x.hook_command;
        }
        if (x.decision == .deny) out.permission.interrupt = out.permission.interrupt or x.permission.interrupt;
        if (x.permission.updates.len > 0) out.permission.updates = x.permission.updates;
        if (x.reason.len > 0) try reasons.append(a, x.reason);
        if (x.model_injection.len > 0) try injections.append(a, x.model_injection);
        if (x.goal_continuation) out.goal_continuation = true;
        if (x.stop) {
            out.stop = true;
            if (x.stop_reason.len > 0) try stops.append(a, x.stop_reason);
        }
        if (x.unsupported_agent) out.unsupported_agent = true;
        if (x.updated_input) |v| out.updated_input = v;
        if (x.updated_output) |v| out.updated_output = v;
        if (x.updated_mcp_output) |v| out.updated_mcp_output = v;
        if (e.context.len > 0) try contexts.append(a, e.context);
        if (e.suppressed) quiet = true;
        if (e.text.len > 0 and !e.suppressed) try texts.append(a, e.text);
        if (e.system_message.len > 0 and !e.suppressed) try messages.append(a, e.system_message);
    }
    out.reason = try std.mem.join(a, "\n", reasons.items);
    out.model_injection = try std.mem.join(a, "\n", injections.items);
    out.stop_reason = try std.mem.join(a, "\n", stops.items);
    if (wt_errors.items.len > 0) out.hook_errors = try std.mem.join(a, "; ", wt_errors.items);
    if (event == .WorktreeCreate) {
        out.worktree_path = if (wt_path.len > 0) wt_path else wt_stdout_path;
    } else if (event == .WorktreeRemove) {
        const count = wt_status_set.count();
        if (count > 1) {
            out.worktree_remove_status = .unknown;
        } else if (count == 1) {
            var it = wt_status_set.iterator();
            out.worktree_remove_status = it.next().?;
        } else if (wt_succeeded > 0) {
            out.worktree_remove_status = .removed;
        } else {
            out.worktree_remove_status = if (wt_errors.items.len > 0) .unknown else .retained;
        }
    }

    var overflow: std.ArrayList(Overflow) = .empty;
    var reminders: std.ArrayList([]const u8) = .empty;
    const context = try shorten(a, try std.mem.join(a, "\n", contexts.items), files, &overflow);
    const text = if (event == .SessionStart or (event == .UserPromptSubmit))
        try shorten(a, util.trimSpace(try std.mem.join(a, "\n", texts.items)), files, &overflow)
    else
        "";
    const first = event == .SessionStart; // the order QC puts them in
    if (first) try addContext(a, &reminders, event, tool_name, context);
    if (text.len > 0 and !quiet) try reminders.append(a, try remind(a, " hook success: {s}", .{text}));
    if (!first) try addContext(a, &reminders, event, tool_name, context);
    out.reminders = reminders.items;
    return .{ .outcome = out, .system_message = try std.mem.join(a, "\n", messages.items), .overflow = overflow.items };
}

fn addContext(a: Allocator, out: *std.ArrayList([]const u8), event: c.HookEvent, tool_name: []const u8, context: []const u8) Allocator.Error!void {
    if (util.trimSpace(context).len == 0) return;
    switch (event) {
        .SessionStart, .UserPromptSubmit, .PreToolUse, .PostToolUse, .PostToolUseFailure, .PreCompact, .PostCompact, .SubagentStart => {},
        else => return,
    }
    const suffix = if (tool_name.len > 0) try std.fmt.allocPrint(a, " (tool: {s})", .{tool_name}) else "";
    // Compaction adds the text to its own instructions.
    if (event == .PreCompact) return out.append(a, context);
    try out.append(a, try remind(a, "{t} hook additional context{s}: {s}", .{ event, suffix, context }));
}

pub fn remind(a: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "<system-reminder>\n" ++ fmt ++ "\n</system-reminder>\n", args);
}

/// Cuts text that is too long and says where the rest is.
pub fn shorten(a: Allocator, text: []const u8, files: Files, overflow: *std.ArrayList(Overflow)) Allocator.Error![]const u8 {
    if (text.len <= max_text or util.utf16Len(text) <= max_text) return text;
    const head = util.truncateUtf16(text, max_text);
    const path = try files.newPath(files.ptr, a) orelse
        return std.fmt.allocPrint(a, "{s}\n… [output truncated - exceeded {d} characters]", .{ head, max_text });
    try overflow.append(a, .{ .path = path, .text = text });
    return std.fmt.allocPrint(a, "{s}\n… [output truncated - exceeded {d} characters. Full output saved to: {s}]", .{ head, max_text, path });
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn testPath(_: *anyopaque, _: Allocator) Allocator.Error!?[]const u8 {
    return "/tmp/x";
}

test "hooks merge" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dummy: u8 = 0;
    const files: Files = .{ .ptr = &dummy, .newPath = testPath };
    const m = try merge(a, .PreToolUse, "Bash", &.{
        .{ .outcome = .{ .ran = true, .decision = .deny, .reason = "one", .hook_name = "h1", .hook_command = "c1", .updated_input = .{ .integer = 1 } }, .context = "x" },
        .{ .outcome = .{} },
        .{ .outcome = .{ .ran = true, .decision = .allow, .reason = "two", .hook_name = "h2", .updated_input = .{ .integer = 2 } }, .context = "y", .system_message = "hi" },
    }, files);
    try testing.expectEqual(.deny, m.outcome.decision);
    try testing.expectEqualStrings("h1 hook blocking error from command: \"c1\": one\ntwo", try m.outcome.blockedBy(a));
    try testing.expectEqual(2, m.outcome.updated_input.?.integer);
    try testing.expectEqualStrings("<system-reminder>\nPreToolUse hook additional context (tool: Bash): x\ny\n</system-reminder>\n", m.outcome.reminders[0]);
    try testing.expectEqualStrings("hi", m.system_message);
    try testing.expect(!(try merge(a, .Stop, "", &.{.{ .outcome = .{} }}, files)).outcome.ran);

    const start = try merge(a, .SessionStart, "", &.{ .{ .text = "said" }, .{ .context = "noted" }, .{ .text = "secret", .suppressed = true } }, files);
    try testing.expectEqual(1, start.outcome.reminders.len);
    const long = try merge(a, .UserPromptSubmit, "", &.{ .{ .text = "said" }, .{ .context = &@as([10_001]u8, @splat('x')) } }, files);
    try testing.expectEqualStrings("<system-reminder>\n hook success: said\n</system-reminder>\n", long.outcome.reminders[0]);
    try testing.expect(std.mem.endsWith(u8, long.outcome.reminders[1], "Full output saved to: /tmp/x]\n</system-reminder>\n"));
    try testing.expectEqual(1, long.overflow.len);

    const agent = try merge(a, .PreToolUse, "Bash", &.{
        .{ .outcome = .{ .ran = true, .decision = .allow } },
        .{ .outcome = .{ .ran = true, .decision = .deny, .unsupported_agent = true, .reason = "agent refused" } },
    }, files);
    try testing.expectEqual(.deny, agent.outcome.decision);
    try testing.expect(agent.outcome.unsupported_agent);
    try testing.expectEqualStrings("agent refused", try agent.outcome.blockedBy(a));

    // WorktreeCreate: hookSpecificOutput.worktreePath wins over plain stdout; stdout fallback works.
    const wc_spec = try merge(a, .WorktreeCreate, "", &.{
        .{ .outcome = .{ .ran = true }, .text = "/from/stdout" },
        .{ .outcome = .{ .ran = true }, .worktree_path = "/from/specific" },
    }, files);
    try testing.expectEqualStrings("/from/specific", wc_spec.outcome.worktree_path);
    const wc_stdout = try merge(a, .WorktreeCreate, "", &.{
        .{ .outcome = .{ .ran = true }, .text = "  /from/stdout\n" },
    }, files);
    try testing.expectEqualStrings("/from/stdout", wc_stdout.outcome.worktree_path);
    const wc_fail = try merge(a, .WorktreeCreate, "", &.{
        .{ .outcome = .{}, .failed = true, .failure_message = "boom" },
    }, files);
    try testing.expect(!wc_fail.outcome.ran);
    try testing.expectEqualStrings("boom", wc_fail.outcome.hook_errors);

    // WorktreeRemove: explicit status, conflicting statuses -> unknown, default -> removed on success.
    const wr_default = try merge(a, .WorktreeRemove, "", &.{.{ .outcome = .{ .ran = true } }}, files);
    try testing.expectEqual(c.WorktreeRemoveStatus.removed, wr_default.outcome.worktree_remove_status.?);
    const wr_retained = try merge(a, .WorktreeRemove, "", &.{.{ .outcome = .{ .ran = true }, .worktree_remove_status = .retained }}, files);
    try testing.expectEqual(c.WorktreeRemoveStatus.retained, wr_retained.outcome.worktree_remove_status.?);
    const wr_conflict = try merge(a, .WorktreeRemove, "", &.{
        .{ .outcome = .{ .ran = true }, .worktree_remove_status = .removed },
        .{ .outcome = .{ .ran = true }, .worktree_remove_status = .retained },
    }, files);
    try testing.expectEqual(c.WorktreeRemoveStatus.unknown, wr_conflict.outcome.worktree_remove_status.?);
    const wr_err = try merge(a, .WorktreeRemove, "", &.{.{ .outcome = .{}, .failed = true, .failure_message = "fail" }}, files);
    try testing.expectEqual(c.WorktreeRemoveStatus.unknown, wr_err.outcome.worktree_remove_status.?);
}
