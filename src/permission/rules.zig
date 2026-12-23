//! Permission rules: `Tool` or `Tool(content)`. Parsing, tool names and the
//! three forms of command patterns. Pure functions.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const mcp_names = @import("../mcp/names.zig");
const Allocator = std.mem.Allocator;

pub const Rule = struct {
    tool: []const u8,
    /// null: the whole tool.
    content: ?[]const u8 = null,
    source: c.RuleSource = .session,
    /// As written.
    text: []const u8 = "",
};

/// Never fails: text that is not `Tool(content)` becomes a tool name, which
/// then matches nothing.
pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Rule {
    const whole: Rule = .{ .tool = try mcp_names.rule(a, c.Registry.canonicalName(text)), .text = text };
    const open = firstUnescaped(text, '(') orelse return whole;
    const close = lastUnescaped(text, ')') orelse return whole;
    if (open == 0 or close <= open or close != text.len - 1) return whole;
    const tool = try mcp_names.rule(a, c.Registry.canonicalName(text[0..open]));
    const raw = text[open + 1 .. close];
    if (raw.len == 0 or std.mem.eql(u8, raw, "*")) return .{ .tool = tool, .text = text };
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len and std.mem.findScalar(u8, "()\\", raw[i + 1]) != null) i += 1;
        try out.append(a, raw[i]);
    }
    return .{ .tool = tool, .content = out.items, .text = text };
}

fn escaped(s: []const u8, at: usize) bool {
    var n: usize = 0;
    while (n < at and s[at - 1 - n] == '\\') n += 1;
    return n % 2 == 1;
}

fn firstUnescaped(s: []const u8, ch: u8) ?usize {
    for (s, 0..) |x, i| if (x == ch and !escaped(s, i)) return i;
    return null;
}

fn lastUnescaped(s: []const u8, ch: u8) ?usize {
    var i = s.len;
    while (i > 0) {
        i -= 1;
        if (s[i] == ch and !escaped(s, i)) return i;
    }
    return null;
}

const mcp_prefix = "mcp__";

/// Whether a rule for `rule_tool` covers `tool`. `*` covers everything;
/// `mcp__server`, `mcp__server__*` and `mcp__*` cover groups of MCP tools.
pub fn toolMatches(rule_tool: []const u8, tool: []const u8) bool {
    if (std.mem.eql(u8, rule_tool, "*") or std.mem.eql(u8, rule_tool, tool)) return true;
    if (!std.mem.startsWith(u8, tool, mcp_prefix) or !std.mem.startsWith(u8, rule_tool, mcp_prefix)) return false;
    const rest = rule_tool[mcp_prefix.len..];
    if (std.mem.eql(u8, rest, "*")) return true;
    const name = tool[mcp_prefix.len..];
    const server = name[0 .. std.mem.find(u8, name, "__") orelse name.len];
    if (std.mem.find(u8, rest, "__")) |at| return std.mem.eql(u8, rest[at + 2 ..], "*") and std.mem.eql(u8, rest[0..at], server);
    return std.mem.eql(u8, rest, server);
}

pub const Kind = enum { exact, prefix, wildcard };

pub fn kind(pattern: []const u8) Kind {
    if (pattern.len > 2 and std.mem.endsWith(u8, pattern, ":*")) return .prefix;
    return if (firstUnescaped(pattern, '*') != null) .wildcard else .exact;
}

/// `npm:*` matches `npm` and `npm run`; `git * -x` has wildcards; anything
/// else must be equal.
pub fn matchContent(pattern: []const u8, value: []const u8, opts: struct { question_mark: bool = false }) bool {
    switch (kind(pattern)) {
        .exact => return if (opts.question_mark) wildcard(pattern, value, true) else std.mem.eql(u8, pattern, value),
        .prefix => {
            const prefix = pattern[0 .. pattern.len - 2];
            return std.mem.startsWith(u8, value, prefix) and (value.len == prefix.len or value[prefix.len] == ' ');
        },
        .wildcard => {
            const p = std.mem.trim(u8, pattern, " \t\r\n");
            // `git *` also means `git` alone.
            if (std.mem.endsWith(u8, p, " *") and firstUnescaped(p, '*').? == p.len - 1) {
                if (wildcard(p[0 .. p.len - 2], value, opts.question_mark)) return true;
            }
            return wildcard(p, value, opts.question_mark);
        },
    }
}

/// Greedy matching with one point of return, so it takes at most
/// `pattern.len * value.len` steps.
fn wildcard(pattern: []const u8, value: []const u8, question_mark: bool) bool {
    var p: usize = 0;
    var v: usize = 0;
    var star: ?usize = null;
    var resume_at: usize = 0;
    while (v < value.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            resume_at = v;
            continue;
        }
        const literal: usize = @intFromBool(p + 1 < pattern.len and pattern[p] == '\\' and (pattern[p + 1] == '*' or pattern[p + 1] == '\\'));
        if (p < pattern.len and (pattern[p + literal] == value[v] or (question_mark and literal == 0 and pattern[p] == '?'))) {
            p += 1 + literal;
            v += 1;
        } else if (star) |s| {
            p = s + 1;
            resume_at += 1;
            v = resume_at;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

test "permission rules: parsing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "Bash", "Bash", null },
        .{ "Bash()", "Bash", null },
        .{ "Bash(*)", "Bash", null },
        .{ "Bash(npm:*)", "Bash", "npm:*" },
        .{ "Bash(a \\(b\\) \\\\)", "Bash", "a (b) \\" },
        .{ "Bash(a", "Bash(a", null },
        .{ "Bash(a) x", "Bash(a) x", null },
        .{ "(a)", "(a)", null },
        .{ "Bash(a(b))", "Bash", "a(b)" },
    };
    for (cases) |x| {
        const r = try parse(a, x[0]);
        try std.testing.expectEqualStrings(x[1], r.tool);
        if (x[2]) |want| try std.testing.expectEqualStrings(want, r.content.?) else try std.testing.expect(r.content == null);
    }
    // All forms of a rule mean the tool as it is registered.
    const name = try mcp_names.qualified(a, "搜索", "x");
    for ([_][]const u8{ "mcp__搜索__x", "mcp__搜索__x()", "mcp__搜索__x(*)" }) |text| try std.testing.expectEqualStrings(name, (try parse(a, text)).tool);
}

test "permission rules: tool names" {
    const yes = [_][2][]const u8{ .{ "*", "Bash" }, .{ "Bash", "Bash" }, .{ "mcp__s", "mcp__s__t" }, .{ "mcp__s__*", "mcp__s__t" }, .{ "mcp__*", "mcp__s__t" }, .{ "mcp__s__t", "mcp__s__t" } };
    for (yes) |x| try std.testing.expect(toolMatches(x[0], x[1]));
    const no = [_][2][]const u8{ .{ "Bash", "Read" }, .{ "mcp__s", "mcp__s2__t" }, .{ "mcp__s__u", "mcp__s__t" }, .{ "mcp__*", "Bash" }, .{ "mcp", "mcp__s__t" } };
    for (no) |x| try std.testing.expect(!toolMatches(x[0], x[1]));
}

test "permission rules: command patterns" {
    const Case = struct { []const u8, []const u8, bool };
    for ([_]Case{
        .{ "npm:*", "npm", true },
        .{ "npm:*", "npm run x", true },
        .{ "npm:*", "npmx", false },
        .{ "git * --stat", "git log\n--stat --stat", true },
        .{ "git * --stat", "git --stat", false },
        .{ "git *", "git", true },
        .{ "git *", "git add", true },
        .{ "git *", "gitk", false },
        .{ "* run *", "npm run", false },
        .{ "* run *", "npm run x", true },
        .{ "echo \\* *", "echo * x", true },
        .{ "echo \\* *", "echo y x", false },
        // Without a wildcard QC compares the text as written.
        .{ "echo \\*", "echo *", false },
        .{ "ls -la", "ls -la", true },
        .{ "ls -la", "ls -la x", false },
        .{ "a*b*c", "aXbYbZc", true },
        .{ "a*b*c", "aXbYbZ", false },
    }) |x| try std.testing.expectEqual(x[2], matchContent(x[0], x[1], .{}));
    try std.testing.expect(matchContent("a?c*", "abcd", .{ .question_mark = true }));
    // Would take forever with backtracking.
    const long = @import("../test_util.zig").repeat("a", 5000);
    try std.testing.expect(!matchContent("*a*a*a*a*a*a*a*a*b", long, .{}));
}

test "fuzz permission rules" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, s: *std.testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var buf: [256]u8 = undefined;
            const text = buf[0..s.slice(&buf)];
            const r = try parse(arena.allocator(), text);
            if (r.content) |p| _ = matchContent(p, text, .{});
        }
    }.one, .{ .corpus = &.{ "Bash(git *:*)", "Edit(/a\\(b/**)" } });
}
