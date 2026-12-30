//! Decides which hooks an event concerns: `matcher` and `if`. Follows QC
//! `core/hooks/hookPlanner.ts`. Pure.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const Regex = @import("../base/regex.zig").Regex;
const c = @import("../runtime/contracts.zig");
const analyze = @import("../permission/shell/analyze.zig");
const rules = @import("../permission/rules.zig");
const Allocator = std.mem.Allocator;

pub fn isToolEvent(event: c.HookEvent) bool {
    return switch (event) {
        .PreToolUse, .PostToolUse, .PostToolUseFailure, .PermissionRequest, .PermissionDenied => true,
        else => false,
    };
}

/// What the matcher looks at; null when the event has nothing to match.
pub fn subject(event: c.HookEvent, input: json.Value) ?[]const u8 {
    if (event == .FileChanged) {
        const p = json.str(input, "file_path");
        return if (p.len > 0) util.basename(p) else null;
    }
    const key: []const u8 = switch (event) {
        .PreToolUse, .PostToolUse, .PostToolUseFailure, .PermissionRequest, .PermissionDenied => "tool_name",
        .SessionStart => "source",
        .SessionEnd => "reason",
        .QueryEnd => "reason",
        .InstructionsLoaded => "load_reason",
        .PreModelSwitch, .PostModelSwitch => "to_model",
        .StopFailure => "error",
        .PreCompact, .PostCompact => "trigger",
        .Notification => "notification_type",
        .SubagentStart, .SubagentStop => "agent_type",
        else => return null,
    };
    const text = json.str(input, key);
    return if (text.len > 0) text else null;
}

pub const Match = struct {
    yes: bool,
    /// The pattern works in QC but not here, so the hook runs every time.
    unsupported: bool = false,
};

pub fn matches(a: Allocator, event: c.HookEvent, matcher: ?[]const u8, value: ?[]const u8) Allocator.Error!Match {
    const pattern = std.mem.trim(u8, matcher orelse return .{ .yes = true }, " \t\r\n");
    const text = value orelse return .{ .yes = true };
    if (pattern.len == 0 or std.mem.eql(u8, pattern, "*")) return .{ .yes = true };
    if (event == .FileChanged) return regex(a, pattern, text, false);
    const tool = isToolEvent(event);
    if (!tool and std.mem.findAny(u8, pattern, "\\^$.*+?()[]{}") == null) {
        var it = std.mem.splitScalar(u8, pattern, '|');
        while (it.next()) |x| if (std.mem.eql(u8, std.mem.trim(u8, x, " \t"), text)) return .{ .yes = true };
        return .{ .yes = false };
    }
    return regex(a, pattern, text, tool);
}

fn regex(a: Allocator, pattern: []const u8, text: []const u8, tool: bool) Allocator.Error!Match {
    var names: [5][]const u8 = undefined;
    names[0] = text;
    const more = if (tool) c.Registry.aliases(text, names[1..]).len else 0;
    const all = names[0 .. 1 + more];
    var re = Regex.compile(a, pattern, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // A hook often guards something: running it too often is safer.
        if (needsBacktracking(pattern)) return .{ .yes = true, .unsupported = true };
        for (all) |n| if (std.mem.eql(u8, n, pattern)) return .{ .yes = true };
        return .{ .yes = false };
    };
    var m = try re.matcher(a);
    for (all) |n| if (m.isMatch(n)) return .{ .yes = true };
    return .{ .yes = false };
}

/// Valid in JavaScript, but not in this engine.
pub fn needsBacktracking(pattern: []const u8) bool {
    for ([_][]const u8{ "(?=", "(?!", "(?<=", "(?<!", "\\k<" }) |s| if (std.mem.find(u8, pattern, s) != null) return true;
    for (pattern, 0..) |ch, i| if (ch == '\\' and i + 1 < pattern.len and pattern[i + 1] >= '1' and pattern[i + 1] <= '9') return true;
    return false;
}

// ---- if ---------------------------------------------------------------------

const primary_keys = [_][]const u8{ "command", "file_path", "filePath", "path", "url", "query", "pattern" };

/// `Tool` or `Tool(pattern)`, compared with the main argument of the call.
pub fn holds(a: Allocator, condition: ?[]const u8, input: json.Value) Allocator.Error!bool {
    const text = condition orelse return true;
    const tool_name = json.str(input, "tool_name");
    if (tool_name.len == 0) return false;
    const open = std.mem.findScalar(u8, text, '(') orelse text.len;
    const m = try regex(a, std.mem.trim(u8, text[0..open], " \t\r\n"), tool_name, true);
    if (!m.yes) return false;
    if (open == text.len) return true;
    var pattern = std.mem.trim(u8, text[open + 1 ..], " \t\r\n");
    if (std.mem.endsWith(u8, pattern, ")")) pattern = std.mem.trim(u8, pattern[0 .. pattern.len - 1], " \t\r\n");
    const args = json.get(input, "tool_input") orelse return true;
    if (pattern.len == 0 or args != .object) return true;
    const value = primary(args) orelse return false;
    if (json.get(args, "command") != null) {
        const x = try analyze.analyze(a, value);
        if (x.incomplete == null and x.commands.len > 0) {
            for (x.commands) |cmd| if (rules.matchContent(pattern, try analyze.join(a, cmd.words), .{ .question_mark = true })) return true;
            for (x.execs) |e| if (rules.matchContent(pattern, try analyze.join(a, e.words), .{ .question_mark = true })) return true;
            return false;
        }
    }
    return rules.matchContent(pattern, value, .{ .question_mark = true });
}

fn primary(args: json.Value) ?[]const u8 {
    for (primary_keys) |k| if (json.get(args, k)) |v| if (v == .string) return nonEmpty(v.string);
    for (args.object.values()) |v| if (v == .string) return nonEmpty(v.string);
    return null;
}

fn nonEmpty(s: []const u8) ?[]const u8 {
    return if (s.len > 0) s else null;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "hooks matcher: names and triggers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { c.HookEvent, ?[]const u8, ?[]const u8, bool };
    for ([_]Case{
        .{ .PreToolUse, null, "Bash", true },                  .{ .PreToolUse, "*", "Bash", true },
        .{ .PreToolUse, "Edit", "NotebookEdit", true },        .{ .PreToolUse, "Edit|Write", "Write", true },
        .{ .PreToolUse, "^Edit$", "NotebookEdit", false },     .{ .PreToolUse, "Bash", "Read", false },
        .{ .PreToolUse, "*bash", "Bash", false },              .{ .PreToolUse, "^(?!Read)", "Read", true },
        .{ .PreToolUse, "mcp__a__.*", "mcp__a__b", true },     .{ .SessionStart, "startup", "startup", true },
        .{ .SessionStart, "start", "startup", false },         .{ .SessionStart, "resume | startup", "startup", true },
        .{ .SessionStart, "resume|startup", "startup", true }, .{ .SessionStart, "start.*", "startup", true },
        .{ .QueryEnd, "end_turn|max_turns", "max_turns", true }, .{ .QueryEnd, "abort", "end_turn", false },
        .{ .InstructionsLoaded, "session_start|compact", "compact", true }, .{ .InstructionsLoaded, "include", "nested_traversal", false },
        .{ .PreModelSwitch, "Sonnet 4", "Sonnet 4", true }, .{ .PostModelSwitch, "Opus.*", "Opus 4", true },
        .{ .CwdChanged, "anything", null, true },
        .{ .Stop, "anything", null, true },
    }) |x| testing.expectEqual(x[3], (try matches(a, x[0], x[1], x[2])).yes) catch |err| {
        std.debug.print("{t} {?s} {?s}\n", .{ x[0], x[1], x[2] });
        return err;
    };
    try testing.expectEqualStrings("end_turn", subject(.QueryEnd, json.parseOrNull(a, "{\"reason\":\"end_turn\"}").?).?);
    try testing.expectEqualStrings("path_glob_match", subject(.InstructionsLoaded, json.parseOrNull(a, "{\"load_reason\":\"path_glob_match\"}").?).?);
    try testing.expectEqualStrings("Model B", subject(.PreModelSwitch, json.parseOrNull(a, "{\"to_model\":\"Model B\"}").?).?);
    try testing.expectEqualStrings("Model B", subject(.PostModelSwitch, json.parseOrNull(a, "{\"to_model\":\"Model B\"}").?).?);
    try testing.expect(subject(.CwdChanged, json.parseOrNull(a, "{\"old_cwd\":\"/a\",\"new_cwd\":\"/b\"}").?) == null);
    try testing.expect((try matches(a, .PreToolUse, "^(?!Read)", "Read")).unsupported);
}

test "hooks matcher: conditions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const u8, []const u8, []const u8, bool };
    for ([_]Case{
        .{ "Bash", "Bash", "command", "ls", true },                           .{ "Bash(git push *)", "Bash", "command", "git push origin", true },
        .{ "Bash(git push *)", "Bash", "command", "git pull", false },        .{ "Bash(git push *)", "Bash", "command", "ls && git push x", true },
        .{ "Bash(git push *)", "Bash", "command", "A=1 git push x", true },   .{ "Read(*.ts)", "Read", "file_path", "/a/b.ts", true },
        .{ "Read(*.ts)", "Edit", "file_path", "/a/b.ts", false },             .{ "Bash(npm:*)", "Bash", "command", "npm run x", true },
        .{ "Bash(git push *)", "Bash", "command", "echo 'git push'", false }, .{ "Grep(x?z)", "Grep", "pattern", "xyz", true },
        .{ "Bash()", "Bash", "command", "ls", true },
    }) |x| {
        const input = try json.object(a, .{ .tool_name = x[1], .tool_input = try argument(a, x[2], x[3]) });
        testing.expectEqual(x[4], try holds(a, x[0], input)) catch |err| {
            std.debug.print("{s} {s}\n", .{ x[0], x[3] });
            return err;
        };
    }
    try testing.expect(!try holds(a, "Bash", try json.object(a, .{ .source = "startup" })));
}

fn argument(a: Allocator, key: []const u8, value: []const u8) Allocator.Error!json.Value {
    var v = json.emptyObject();
    try json.put(a, &v, key, .{ .string = value });
    return v;
}

test "fuzz hooks matcher" {
    try testing.fuzz({}, struct {
        fn one(_: void, s: *testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [256]u8 = undefined;
            const text = buf[0..s.slice(&buf)];
            const half = text.len / 2;
            _ = try matches(a, .PreToolUse, text[0..half], text[half..]);
            _ = try matches(a, .SessionStart, text[0..half], text[half..]);
            const input = try json.object(a, .{ .tool_name = "Bash", .tool_input = try argument(a, "command", text[half..]) });
            _ = try holds(a, text[0..half], input);
        }
    }.one, .{ .corpus = &.{ "Edit|Write", "Bash(git *)git push" } });
}
