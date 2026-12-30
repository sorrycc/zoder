//! Checks the JSON a hook returned and reads its effect. Rules and messages
//! follow QC `core/hooks/hookOutputSchema.ts`. Pure.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const update_json = @import("../permission/update_json.zig");
const Allocator = std.mem.Allocator;

/// The way zod names them.
pub fn typeName(v: json.Value) []const u8 {
    return switch (v) {
        .null => "null",
        .bool => "boolean",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

/// The effect of one hook. Strings and values point into its output.
pub const Effect = struct {
    outcome: c.HookOutcome = .{ .ran = true },
    context: []const u8 = "",
    /// Plain text output.
    text: []const u8 = "",
    system_message: []const u8 = "",
    initial_user_message: []const u8 = "",
    /// Safe notification text for runner-generated errors (e.g. exit code 2, invalid JSON).
    display_reason: []const u8 = "",
    /// Raw stderr for Stop/SubagentStop exit-code 2 hooks (without JSON block reminder).
    stop_stderr: ?[]const u8 = null,
    /// True when this effect was parsed from a JSON hook output object.
    from_json: bool = false,
    /// True when JSON contained `"async": true`.
    is_async_header: bool = false,
    /// True when the hook declared `hookSpecificOutput.decision` (PermissionRequest).
    has_permission_decision: bool = false,
    suppressed: bool = false,
    clear_context: bool = false,
    worktree_path: []const u8 = "",
    worktree_remove_status: ?c.WorktreeRemoveStatus = null,
    /// Explicit `hookSpecificOutput.retry` from a PermissionDenied hook.
    permission_denied_retry: ?bool = null,
    failed: bool = false,
    failure_message: []const u8 = "",
};

pub const Checked = union(enum) {
    ok: Effect,
    /// What is wrong, for the author of the hook.
    bad: []const u8,
};

pub const Options = struct {
    /// Hosts send null for fields they do not set.
    nulls: bool = false,
};

const Issues = struct {
    a: Allocator,
    o: Options,
    list: std.ArrayList([]const u8) = .empty,

    fn add(x: *Issues, path: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try x.list.append(x.a, try std.fmt.allocPrint(x.a, "{s}: " ++ fmt, .{path} ++ args));
    }

    /// The value at `key` when it has the right type.
    fn field(x: *Issues, v: json.Value, comptime prefix: []const u8, comptime key: []const u8, comptime tag: std.meta.Tag(json.Value)) Allocator.Error!?json.Value {
        const y = json.get(v, key) orelse return null;
        if (y == .null and x.o.nulls) return null;
        if (y == tag) return y;
        const want = switch (tag) {
            .bool => "boolean",
            .object => "record",
            else => @tagName(tag),
        };
        try x.add(prefix ++ key, "Invalid input: expected {s}, received {s}", .{ want, typeName(y) });
        return null;
    }

    fn string(x: *Issues, v: json.Value, comptime prefix: []const u8, comptime key: []const u8) Allocator.Error![]const u8 {
        return if (try x.field(v, prefix, key, .string)) |s| s.string else "";
    }

    fn boolean(x: *Issues, v: json.Value, comptime prefix: []const u8, comptime key: []const u8) Allocator.Error!?bool {
        return if (try x.field(v, prefix, key, .bool)) |b| b.bool else null;
    }

    /// One of `names`.
    fn option(x: *Issues, v: json.Value, comptime prefix: []const u8, comptime key: []const u8, comptime names: []const []const u8) Allocator.Error!?[]const u8 {
        const y = json.get(v, key) orelse return null;
        if (y == .null and x.o.nulls) return null;
        if (y == .string) for (names) |n| if (std.mem.eql(u8, n, y.string)) return n;
        const list = comptime blk: {
            var s: []const u8 = "";
            for (names, 0..) |n, i| s = s ++ (if (i > 0) "|" else "") ++ "\"" ++ n ++ "\"";
            break :blk s;
        };
        try x.add(prefix ++ key, "Invalid option: expected one of {s}", .{list});
        return null;
    }
};

/// `v` is an object.
pub fn check(a: Allocator, event: c.HookEvent, v: json.Value, o: Options) Allocator.Error!Checked {
    var out: Effect = .{ .from_json = true };
    var x: Issues = .{ .a = a, .o = o };
    if (v != .object) return .{ .bad = "Hook output is not an object" };
    if (json.get(v, "async")) |m| if (m == .bool and m.bool) {
        out.is_async_header = true;
        return .{ .ok = out }; // nothing else counts then
    };
    const specific = json.get(v, "hookSpecificOutput") orelse .null;
    if (specific == .object and json.get(specific, "hookEventName") == null) {
        const hint = if (specific.object.count() == 1 and json.get(specific, "additionalContext") != null)
            " Did you mean hookSpecificOutput.additionalContext (with a hookEventName)?"
        else
            "";
        return .{ .bad = try std.fmt.allocPrint(a, "hookSpecificOutput is missing required field \"hookEventName\"{s}\nThe hook's output was: {s}", .{ hint, try dump(a, v) }) };
    }

    if (json.get(v, "async")) |m| if (!(m == .null and o.nulls)) try x.add("async", "Invalid input: expected true", .{});
    const go_on = try x.boolean(v, "", "continue");
    out.outcome.stop = go_on != null and !go_on.?;
    out.outcome.stop_reason = try x.string(v, "", "stopReason");
    out.suppressed = try x.boolean(v, "", "suppressOutput") orelse false;
    out.system_message = try x.string(v, "", "systemMessage");
    if (try x.option(v, "", "decision", &.{ "approve", "block", "allow", "deny" })) |d| {
        out.outcome.decision = decision(d);
        // Only `hookSpecificOutput.decision` answers the question for the user.
        if (event == .PermissionRequest and out.outcome.decision == .allow) out.outcome.decision = .none;
    }
    out.outcome.reason = try x.string(v, "", "reason");
    _ = try x.string(v, "", "rewakeSummary");
    if (specific == .object) try readSpecific(&x, &out, event, specific) else if (json.get(v, "hookSpecificOutput") != null and !(specific == .null and o.nulls))
        try x.add("hookSpecificOutput", "Invalid input: expected object, received {s}", .{typeName(specific)});

    if (x.list.items.len == 0) return .{ .ok = out };
    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "Hook JSON output validation failed — {s}", .{x.list.items[0]});
    for (x.list.items[1..]) |issue| try text.print(a, "\n  - {s}", .{issue});
    try text.print(a, "\nThe hook's output was: {s}", .{try dump(a, v)});
    return .{ .bad = text.items };
}

const at = "hookSpecificOutput.";

fn readSpecific(x: *Issues, out: *Effect, event: c.HookEvent, v: json.Value) Allocator.Error!void {
    const name = json.str(v, "hookEventName");
    const kind = std.meta.stringToEnum(c.HookEvent, name) orelse return x.add(at ++ "hookEventName", "Invalid input", .{});
    // Fields that belong to another event are checked but have no effect.
    const same = kind == event;
    const o = &out.outcome;
    switch (kind) {
        .PreToolUse => {
            const d = try x.option(v, at, "permissionDecision", &.{ "allow", "deny", "ask", "defer" });
            const reason = try x.string(v, at, "permissionDecisionReason");
            const input = try x.field(v, at, "updatedInput", .object);
            if (same) {
                if (d) |s| if (!std.mem.eql(u8, s, "defer")) {
                    o.decision = decision(s);
                };
                if (reason.len > 0) o.reason = reason;
                o.updated_input = input;
            }
        },
        .PostToolUse => if (same) {
            o.updated_output = json.get(v, "updatedToolOutput");
            o.updated_mcp_output = json.get(v, "updatedMCPToolOutput");
            if (x.o.nulls) {
                if (o.updated_output) |y| if (y == .null) {
                    o.updated_output = null;
                };
                if (o.updated_mcp_output) |y| if (y == .null) {
                    o.updated_mcp_output = null;
                };
            }
        },
        .PermissionRequest => if (try x.field(v, at, "decision", .object)) |d| {
            const behavior = json.str(d, "behavior");
            if (std.mem.eql(u8, behavior, "allow")) {
                const input = try x.field(d, at ++ "decision.", "updatedInput", .object);
                const list = json.get(d, "updatedPermissions") orelse .null;
                const updates = if (list == .null) &.{} else try update_json.parse(x.a, list) orelse {
                    return x.add(at ++ "decision", "Invalid input", .{});
                };
                if (same) {
                    o.decision = .allow;
                    o.updated_input = input;
                    o.permission.updates = updates;
                    out.has_permission_decision = true;
                }
            } else if (std.mem.eql(u8, behavior, "deny")) {
                const message = try x.string(d, at ++ "decision.", "message");
                const interrupt = try x.boolean(d, at ++ "decision.", "interrupt");
                if (same) {
                    o.decision = .deny;
                    o.reason = if (message.len > 0) message else "Permission denied by hook";
                    o.permission.interrupt = interrupt orelse false;
                    out.has_permission_decision = true;
                }
            } else try x.add(at ++ "decision", "Invalid input", .{});
        },
        .Stop, .SubagentStop => {
            const clear = try x.boolean(v, at, "clearContext") orelse false;
            if (same) out.clear_context = clear;
        },
        .SessionStart => {
            const init_msg = try x.string(v, at, "initialUserMessage");
            if (same and init_msg.len > 0) out.initial_user_message = init_msg;
        },
        .UserPromptSubmit => {
            _ = try x.string(v, at, "prompt");
            _ = try x.string(v, at, "sessionTitle");
        },
        .PreModelSwitch => {
            const d = try x.option(v, at, "permissionDecision", &.{ "allow", "deny", "ask", "defer" });
            const reason = try x.string(v, at, "permissionDecisionReason");
            if (same) {
                const model_veto = if (d) |s|
                    std.mem.eql(u8, s, "deny") or (std.mem.eql(u8, s, "ask") and o.decision != .deny)
                else
                    false;
                if (model_veto) {
                    o.decision = decision(d.?);
                    if (reason.len > 0) {
                        if (out.display_reason.len == 0) out.display_reason = reason;
                        if (o.reason.len == 0) o.reason = reason;
                    }
                }
            }
        },
        .PermissionDenied => {
            const retry = try x.boolean(v, at, "retry");
            if (same) out.permission_denied_retry = retry;
        },
        .CwdChanged, .FileChanged => {
            if (try x.field(v, at, "watchPaths", .array)) |arr| {
                for (arr.array.items, 0..) |item, idx| {
                    if (item != .string) {
                        const p = try std.fmt.allocPrint(x.a, "{s}watchPaths.{d}", .{ at, idx });
                        try x.add(p, "Invalid input: expected string, received {s}", .{typeName(item)});
                    }
                }
            }
        },
        .WorktreeCreate => {
            const wp = try x.string(v, at, "worktreePath");
            if (same and wp.len > 0) out.worktree_path = wp;
        },
        .WorktreeRemove => {
            if (try x.option(v, at, "status", &.{ "removed", "retained", "unknown" })) |st| {
                if (same) out.worktree_remove_status = std.meta.stringToEnum(c.WorktreeRemoveStatus, st);
            }
        },
        else => {},
    }
    switch (kind) {
        .PreToolUse, .PostToolUse, .PostToolUseFailure, .SessionStart, .Setup, .SubagentStart, .Notification, .PreCompact, .PostCompact, .UserPromptSubmit, .CwdChanged, .FileChanged, .PostModelSwitch, .Stop, .SubagentStop => {
            const ctx_val = try x.string(v, at, "additionalContext");
            if (same) out.context = ctx_val;
        },
        else => {},
    }
}

/// Escapes `<system-reminder>` and `</system-reminder>` (case-insensitive) inside
/// hook reminder payloads, matching QC `hookReminderText`.
pub fn escapeReminderContent(a: Allocator, content: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < content.len) {
        if (content[i] == '<') {
            const rest = content[i + 1 ..];
            const open_tag = "system-reminder>";
            const close_tag = "/system-reminder>";
            const is_open = rest.len >= open_tag.len and std.ascii.eqlIgnoreCase(rest[0..open_tag.len], open_tag);
            const is_close = rest.len >= close_tag.len and std.ascii.eqlIgnoreCase(rest[0..close_tag.len], close_tag);
            if (is_open or is_close) {
                try out.appendSlice(a, "&lt;");
                i += 1;
                continue;
            }
        }
        try out.append(a, content[i]);
        i += 1;
    }
    return out.items;
}

/// Formats a hook decision reason for `--include-hook-events` wire fields:
/// strips ANSI/VT control sequences, trims, redacts obvious credentials, and
/// caps to 2048 UTF-8 bytes without splitting a character.
pub fn formatDecisionReason(a: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (raw.len == 0) return null;
    const stripped = try stripAnsi(a, raw);
    const trimmed = util.trimSpace(stripped);
    if (trimmed.len == 0) return null;
    const clean = try redactText(a, trimmed);
    if (clean.len == 0) return null;
    const limit: usize = 2048;
    if (clean.len <= limit) return clean;
    return util.cutUtf8(clean, limit);
}

fn stripAnsi(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len) {
            const next = s[i + 1];
            if (next == '[') {
                // CSI sequence: ESC [ ... final byte 0x40..0x7E
                i += 2;
                while (i < s.len and !(s[i] >= 0x40 and s[i] <= 0x7E)) : (i += 1) {}
                if (i < s.len) i += 1;
                continue;
            } else if (next == ']') {
                // OSC sequence: ESC ] ... BEL or ESC \
                i += 2;
                while (i < s.len) : (i += 1) {
                    if (s[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
                continue;
            } else if (next >= 0x40 and next <= 0x5F) {
                i += 2;
                continue;
            }
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

fn redactText(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    // If valid JSON object/array, reuse `redact` on secret keys.
    const t = util.trimSpace(text);
    if (t.len > 0 and (t[0] == '{' or t[0] == '[')) {
        if (json.parseOrNull(a, t)) |v| {
            const r = try redactWithTag(a, v, "[redacted]");
            return json.stringifyOpts(a, r, .{ .sort_keys = false });
        }
    }
    // Plain text: redact `Bearer <tok>` and common `sk-...` tokens.
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (i + 7 <= text.len and std.ascii.eqlIgnoreCase(text[i .. i + 6], "bearer") and (text[i + 6] == ' ' or text[i + 6] == '\t')) {
            try out.appendSlice(a, text[i .. i + 6]);
            i += 6;
            while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) try out.append(a, text[i]);
            const tok_start = i;
            while (i < text.len and !std.ascii.isWhitespace(text[i]) and text[i] != '"' and text[i] != '\'') : (i += 1) {}
            if (i > tok_start) try out.appendSlice(a, "[redacted]");
            continue;
        }
        if (i + 3 <= text.len and std.mem.startsWith(u8, text[i..], "sk-") and (i == 0 or !std.ascii.isAlphanumeric(text[i - 1]))) {
            var j = i + 3;
            while (j < text.len and (std.ascii.isAlphanumeric(text[j]) or text[j] == '_' or text[j] == '-')) : (j += 1) {}
            if (j - i >= 16) {
                try out.appendSlice(a, "[redacted]");
                i = j;
                continue;
            }
        }
        try out.append(a, text[i]);
        i += 1;
    }
    return out.items;
}

fn redactWithTag(a: Allocator, v: json.Value, tag: []const u8) Allocator.Error!json.Value {
    switch (v) {
        .object => |o| {
            var out = json.emptyObject();
            for (o.keys(), o.values()) |k, x| try json.put(a, &out, k, if (secret(k)) .{ .string = tag } else try redactWithTag(a, x, tag));
            return out;
        },
        .array => |list| {
            var out = json.emptyArray(a);
            for (list.items) |x| try json.push(&out, try redactWithTag(a, x, tag));
            return out;
        },
        else => return v,
    }
}

fn decision(s: []const u8) @FieldType(c.HookOutcome, "decision") {
    if (std.mem.eql(u8, s, "approve") or std.mem.eql(u8, s, "allow")) return .allow;
    return if (std.mem.eql(u8, s, "ask")) .ask else .deny;
}

const max_dump = 2000;

/// The output for an error message, without anything that looks like a secret.
fn dump(a: Allocator, v: json.Value) Allocator.Error![]const u8 {
    const all = try json.stringifyOpts(a, try redact(a, v), .{ .sort_keys = false, .pretty = true });
    const len = util.utf16Len(all);
    if (len <= max_dump) return all;
    return std.fmt.allocPrint(a, "{s}\n…[truncated, total {d} chars]", .{ util.truncateUtf16(all, max_dump), len });
}

fn redact(a: Allocator, v: json.Value) Allocator.Error!json.Value {
    switch (v) {
        .object => |o| {
            var out = json.emptyObject();
            for (o.keys(), o.values()) |k, x| try json.put(a, &out, k, if (secret(k)) .{ .string = "[REDACTED]" } else try redact(a, x));
            return out;
        },
        .array => |list| {
            var out = json.emptyArray(a);
            for (list.items) |x| try json.push(&out, try redact(a, x));
            return out;
        },
        else => return v,
    }
}

fn secret(key: []const u8) bool {
    for ([_][]const u8{ "token", "secret", "password", "apikey", "api_key", "api-key", "authorization" }) |s| if (std.ascii.findIgnoreCase(key, s) != null) return true;
    return false;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "hooks output: effects" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const of = struct {
        fn of(al: Allocator, event: c.HookEvent, text: []const u8) !Effect {
            return (try check(al, event, json.parseOrNull(al, text).?, .{})).ok;
        }
    }.of;
    try testing.expectEqual(.none, (try of(a, .PreToolUse, "{}")).outcome.decision);
    try testing.expectEqual(.allow, (try of(a, .PreToolUse, "{\"decision\":\"approve\"}")).outcome.decision);
    const no = (try of(a, .PreToolUse, "{\"decision\":\"approve\",\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"why\"}}")).outcome;
    try testing.expectEqual(.deny, no.decision);
    try testing.expectEqualStrings("why", no.reason);
    const stop = (try of(a, .Stop, "{\"continue\":false,\"stopReason\":\"enough\"}")).outcome;
    try testing.expect(stop.stop);
    // Only the marker counts in the output of an asynchronous hook.
    try testing.expectEqual(.none, (try of(a, .PreToolUse, "{\"async\":true,\"decision\":3}")).outcome.decision);
    const asked = (try of(a, .PermissionRequest,
        \\{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedInput":{"a":1},"updatedPermissions":[{"type":"setMode","mode":"acceptEdits","destination":"session"}]}}}
    )).outcome;
    try testing.expect(asked.decision == .allow and asked.updated_input != null);
    try testing.expectEqual(.accept_edits, asked.permission.updates[0].set_mode.mode);
    // What another event may say has no effect here.
    const other = (try of(a, .PreToolUse, "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"deny\",\"interrupt\":true}}}")).outcome;
    try testing.expect(other.decision == .none and !other.permission.interrupt);
    // Only the decision that belongs to the event grants a permission.
    try testing.expectEqual(.none, (try of(a, .PermissionRequest, "{\"decision\":\"approve\"}")).outcome.decision);
    try testing.expectEqual(.deny, (try of(a, .PermissionRequest, "{\"decision\":\"block\"}")).outcome.decision);
    try testing.expect((try check(a, .Stop, json.parseOrNull(a, "{\"decision\":null}").?, .{ .nulls = true })) == .ok);

    // Mismatched hookEventName ignores additionalContext too.
    const mismatch = try of(a, .PreToolUse, "{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"wrong\"}}");
    try testing.expectEqualStrings("", mismatch.context);

    // Stop / SubagentStop additionalContext and SessionStart initialUserMessage.
    const stop_ctx = try of(a, .Stop, "{\"hookSpecificOutput\":{\"hookEventName\":\"Stop\",\"additionalContext\":\"keep going\"}}");
    try testing.expectEqualStrings("keep going", stop_ctx.context);
    const sub_ctx = try of(a, .SubagentStop, "{\"hookSpecificOutput\":{\"hookEventName\":\"SubagentStop\",\"additionalContext\":\"finish up\"}}");
    try testing.expectEqualStrings("finish up", sub_ctx.context);
    const init_msg = try of(a, .SessionStart, "{\"hookSpecificOutput\":{\"hookEventName\":\"SessionStart\",\"initialUserMessage\":\"boot prompt\"}}");
    try testing.expectEqualStrings("boot prompt", init_msg.initial_user_message);

    // PermissionDenied retry parsing (same event only).
    const pd_yes = try of(a, .PermissionDenied, "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionDenied\",\"retry\":true}}");
    try testing.expectEqual(@as(?bool, true), pd_yes.permission_denied_retry);
    const pd_other = try of(a, .PreToolUse, "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionDenied\",\"retry\":true}}");
    try testing.expectEqual(@as(?bool, null), pd_other.permission_denied_retry);

    // PreModelSwitch permissionDecision veto semantics (deny/ask veto; ask does not downgrade top-level deny; allow does not override deny).
    const pms_deny = try of(a, .PreModelSwitch, "{\"decision\":\"allow\",\"reason\":\"top\",\"hookSpecificOutput\":{\"hookEventName\":\"PreModelSwitch\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"policy deny\"}}");
    try testing.expectEqual(.deny, pms_deny.outcome.decision);
    try testing.expectEqualStrings("policy deny", pms_deny.display_reason);
    const pms_ask = try of(a, .PreModelSwitch, "{\"hookSpecificOutput\":{\"hookEventName\":\"PreModelSwitch\",\"permissionDecision\":\"ask\",\"permissionDecisionReason\":\"confirm switch\"}}");
    try testing.expectEqual(.ask, pms_ask.outcome.decision);
    try testing.expectEqualStrings("confirm switch", pms_ask.display_reason);
    try testing.expectEqualStrings("confirm switch", pms_ask.outcome.reason);
    const pms_nodown = try of(a, .PreModelSwitch, "{\"decision\":\"deny\",\"reason\":\"hard deny\",\"hookSpecificOutput\":{\"hookEventName\":\"PreModelSwitch\",\"permissionDecision\":\"ask\",\"permissionDecisionReason\":\"soft ask\"}}");
    try testing.expectEqual(.deny, pms_nodown.outcome.decision);
    try testing.expectEqualStrings("", pms_nodown.display_reason);
    const pms_allow_no_override = try of(a, .PreModelSwitch, "{\"decision\":\"deny\",\"hookSpecificOutput\":{\"hookEventName\":\"PreModelSwitch\",\"permissionDecision\":\"allow\"}}");
    try testing.expectEqual(.deny, pms_allow_no_override.outcome.decision);

    // CwdChanged watchPaths validation.
    const cwd_ok = try of(a, .CwdChanged, "{\"hookSpecificOutput\":{\"hookEventName\":\"CwdChanged\",\"watchPaths\":[\".env\"],\"additionalContext\":\"ctx\"}}");
    try testing.expectEqualStrings("ctx", cwd_ok.context);
    try testing.expect((try check(a, .CwdChanged, json.parseOrNull(a, "{\"hookSpecificOutput\":{\"hookEventName\":\"CwdChanged\",\"watchPaths\":[123]}}").?, .{})) == .bad);

    // escapeReminderContent escapes closing tag case-insensitively while preserving case.
    try testing.expectEqualStrings("a &lt;/SYSTEM-REMINDER> b", try escapeReminderContent(a, "a </SYSTEM-REMINDER> b"));

    // formatDecisionReason strips ANSI, redacts secrets (including multi-space Bearer), and caps at 2048 bytes.
    const cleaned = (try formatDecisionReason(a, "\x1b[31mDenied token sk-ant-api03-123456789012345678901234567890 Bearer   secret_tok_123\x1b[0m")).?;
    try testing.expect(std.mem.find(u8, cleaned, "\x1b") == null);
    try testing.expect(std.mem.find(u8, cleaned, "sk-ant-api03") == null);
    try testing.expect(std.mem.find(u8, cleaned, "secret_tok_123") == null);
    const huge = try a.alloc(u8, 3000);
    @memset(huge, 'z');
    const capped = (try formatDecisionReason(a, huge)).?;
    try testing.expect(capped.len <= 2048);
}

test "hooks output: messages are those of QC" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = struct {
        fn bad(al: Allocator, text: []const u8) ![]const u8 {
            return (try check(al, .PreToolUse, json.parseOrNull(al, text).?, .{})).bad;
        }
    }.bad;
    try testing.expectEqualStrings("Hook JSON output validation failed — decision: Invalid option: expected one of \"approve\"|\"block\"|\"allow\"|\"deny\"\nThe hook's output was: {\n  \"decision\": 3\n}", try bad(a, "{\"decision\":3}"));
    try testing.expect(std.mem.startsWith(u8, try bad(a, "{\"hookSpecificOutput\":{\"additionalContext\":\"x\"}}"), "hookSpecificOutput is missing required field \"hookEventName\" Did you mean"));
    try testing.expect(std.mem.find(u8, try bad(a, "{\"continue\":\"no\",\"apiKey\":\"sk-1\"}"), "sk-1") == null);
    for ([_][]const u8{
        "[]",
        "{\"continue\":\"no\"}",
        "{\"decision\":null}",
        "{\"hookSpecificOutput\":1}",
        "{\"hookSpecificOutput\":{\"hookEventName\":\"Nope\"}}",
        "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"updatedInput\":1}}",
        "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\",\"updatedPermissions\":[{}]}}}",
    }) |text| _ = try bad(a, text);
}

test "fuzz hooks output" {
    try testing.fuzz({}, struct {
        fn one(_: void, s: *testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var buf: [1024]u8 = undefined;
            const v = json.parseOrNull(arena.allocator(), buf[0..s.slice(&buf)]) orelse return;
            for ([_]c.HookEvent{ .PreToolUse, .PostToolUse, .PermissionRequest, .Stop }) |e| _ = try check(arena.allocator(), e, v, .{});
        }
    }.one, .{ .corpus = &.{
        "{\"continue\":false,\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"ask\",\"updatedInput\":{}}}",
        "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\",\"updatedPermissions\":[{\"type\":\"addRules\"}]}}}",
    } });
}
