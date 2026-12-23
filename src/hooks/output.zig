//! Checks what a hook returned and merges the results of several hooks. Rules
//! follow QC `core/hooks/hookOutputSchema.ts` and `hookAggregator.ts`. Pure.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Allocator = std.mem.Allocator;

/// The effect of one hook, or null when its output is not valid. Strings and
/// values point into `v`.
pub fn parse(event: c.HookEvent, v: json.Value) ?c.HookOutcome {
    if (v != .object) return null;
    var out: c.HookOutcome = .{ .ran = true };
    if (json.get(v, "async")) |x| if (x == .bool and x.bool) return out; // nothing else counts then
    if (!typed(v, "continue", .bool) or !typed(v, "stopReason", .string) or !typed(v, "reason", .string) or
        !typed(v, "systemMessage", .string) or !typed(v, "suppressOutput", .bool) or !typed(v, "decision", .string)) return null;
    out.stop = !json.boolOr(v, "continue", true);
    out.stop_reason = json.str(v, "stopReason");
    out.reason = json.str(v, "reason");
    if (json.get(v, "decision")) |x| if (x == .string) {
        out.decision = decision(x.string) orelse return null;
    };
    const specific = json.get(v, "hookSpecificOutput") orelse return out;
    if (specific == .null) return out;
    if (specific != .object) return null;
    const name = json.str(specific, "hookEventName");
    if (std.meta.stringToEnum(c.HookEvent, name) != event) return null;
    if (!typed(specific, "additionalContext", .string)) return null;
    switch (event) {
        .PreToolUse => {
            if (!typed(specific, "permissionDecision", .string) or !typed(specific, "permissionDecisionReason", .string) or !typed(specific, "updatedInput", .object)) return null;
            if (json.get(specific, "permissionDecision")) |x| if (x == .string) {
                out.decision = if (std.mem.eql(u8, x.string, "defer")) .none else decision(x.string) orelse return null;
            };
            const reason = json.str(specific, "permissionDecisionReason");
            if (reason.len > 0) out.reason = reason;
            out.updated_input = present(specific, "updatedInput");
        },
        .PermissionRequest => if (present(specific, "decision")) |d| {
            const behavior = json.str(d, "behavior");
            if (std.mem.eql(u8, behavior, "allow")) {
                if (!typed(d, "updatedInput", .object)) return null;
                out.decision = .allow;
                out.updated_input = present(d, "updatedInput");
            } else if (std.mem.eql(u8, behavior, "deny")) {
                if (!typed(d, "message", .string)) return null;
                out.decision = .deny;
                out.reason = json.strOr(d, "message", "Permission denied by hook");
            } else return null;
        },
        .PostToolUse => {
            out.updated_output = present(specific, "updatedToolOutput");
            out.updated_mcp_output = present(specific, "updatedMCPToolOutput");
        },
        else => {},
    }
    return out;
}

/// What valid output `v` adds for the model, or null.
pub fn context(v: json.Value) ?[]const u8 {
    if (json.boolean(v, "async")) return null;
    const text = json.str(json.get(v, "hookSpecificOutput") orelse return null, "additionalContext");
    return if (text.len > 0) text else null;
}

fn decision(s: []const u8) ?@FieldType(c.HookOutcome, "decision") {
    if (std.mem.eql(u8, s, "approve") or std.mem.eql(u8, s, "allow")) return .allow;
    if (std.mem.eql(u8, s, "block") or std.mem.eql(u8, s, "deny")) return .deny;
    if (std.mem.eql(u8, s, "ask")) return .ask;
    return null;
}

fn present(v: json.Value, key: []const u8) ?json.Value {
    const x = json.get(v, key) orelse return null;
    return if (x == .null) null else x;
}

/// Missing and null are fine.
fn typed(v: json.Value, key: []const u8, comptime tag: std.meta.Tag(json.Value)) bool {
    const x = present(v, key) orelse return true;
    return x == tag;
}

/// `list` is in the order the hooks were declared.
pub fn merge(a: Allocator, list: []const c.HookOutcome) Allocator.Error!c.HookOutcome {
    var out: c.HookOutcome = .{};
    var reasons: std.ArrayList([]const u8) = .empty;
    var reminders: std.ArrayList([]const u8) = .empty;
    for (list) |x| {
        if (!x.ran) continue;
        out.ran = true;
        // deny > ask > allow > none
        if (@backingInt(x.decision) > @backingInt(out.decision)) {
            out.decision = x.decision;
            out.hook_name = x.hook_name;
        }
        if (x.reason.len > 0) try reasons.append(a, x.reason);
        try reminders.appendSlice(a, x.reminders);
        if (x.stop and !out.stop) {
            out.stop = true;
            out.stop_reason = x.stop_reason;
        }
        if (x.updated_input) |v| out.updated_input = v;
        if (x.updated_output) |v| out.updated_output = v;
        if (x.updated_mcp_output) |v| out.updated_mcp_output = v;
    }
    out.reason = try std.mem.join(a, "\n", reasons.items);
    out.reminders = reminders.items;
    return out;
}

const testing = std.testing;

test "hooks output: decisions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const of = struct {
        fn of(al: Allocator, event: c.HookEvent, text: []const u8) ?c.HookOutcome {
            return parse(event, json.parseOrNull(al, text).?);
        }
    }.of;
    try testing.expectEqual(.none, of(a, .PreToolUse, "{}").?.decision);
    try testing.expectEqual(.allow, of(a, .PreToolUse, "{\"decision\":\"approve\"}").?.decision);
    const no = of(a, .PreToolUse, "{\"decision\":\"approve\",\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"why\"}}").?;
    try testing.expectEqual(.deny, no.decision);
    try testing.expectEqualStrings("why", no.reason);
    const stop = of(a, .Stop, "{\"continue\":false,\"stopReason\":\"enough\"}").?;
    try testing.expect(stop.stop);
    // Only the marker counts in the output of an asynchronous hook.
    try testing.expectEqual(.none, of(a, .PreToolUse, "{\"async\":true,\"decision\":\"approve\"}").?.decision);
    const asked = of(a, .PermissionRequest, "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\",\"updatedInput\":{\"a\":1}}}}").?;
    try testing.expect(asked.decision == .allow and asked.updated_input != null);
    for ([_][]const u8{
        "[]",                                                                             "{\"decision\":\"maybe\"}",                              "{\"continue\":\"no\"}",
        "{\"hookSpecificOutput\":{}}",                                                    "{\"hookSpecificOutput\":{\"hookEventName\":\"Stop\"}}", "{\"hookSpecificOutput\":1}",
        "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"updatedInput\":1}}",
    }) |text| try testing.expect(of(a, .PreToolUse, text) == null);
}

test "hooks output: merging" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try merge(a, &.{
        .{ .ran = true, .decision = .deny, .reason = "one", .updated_input = .{ .integer = 1 } },
        .{},
        .{ .ran = true, .decision = .allow, .reason = "two", .updated_input = .{ .integer = 2 } },
    });
    try testing.expectEqual(.deny, out.decision);
    try testing.expectEqualStrings("one\ntwo", out.reason);
    try testing.expectEqual(2, out.updated_input.?.integer);
    try testing.expect(!(try merge(a, &.{.{}})).ran);
}
