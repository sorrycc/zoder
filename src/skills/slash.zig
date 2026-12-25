//! Prompts that start with a slash. Decides what they mean; running them is up
//! to the session. Follows QC `cli/utils/slashCommandToken.ts` and
//! `thread-session/turn/sessionSlashCommands.ts`.

const std = @import("std");
const util = @import("../base/util.zig");
const Catalog = @import("Catalog.zig");
const loop_skill = @import("loop.zig");
const workflow_builtins = @import("../workflow/builtins.zig");
const Skill = Catalog.Skill;
const Allocator = std.mem.Allocator;

/// Commands of this program.
pub const own = [_][]const u8{ "compact", "goal" };
const compact_names = [_][]const u8{ "compact", "compress", "summarize" };
const max_named = 40;

/// Commands of the original program that this one does not have.
const missing = [_][]const u8{
    "about",       "release-notes", "agents",  "btw",        "branch",       "subtask",        "clear", "new",      "commands", "copy",   "corgi",
    "editor",      "effort",        "export",  "help",       "shortcuts",    "hooks",          "diff",  "insights", "init",     "mcp",    "memory",
    "model",       "marketplace",   "plugins", "crontab",    "profile",      "quit",           "rewind", "continue", "rename",  "resume",
    "permissions", "usage",         "status",  "add-dir",    "context",      "theme",          "tools", "skills",   "settings", "tasks",  "workflows", "workflow-tasks",
    "vim",         "auth",          "logout",  "statusline", "output-style", "context-window",
};

pub const Command = union(enum) {
    /// Goes to the model as it is.
    none,
    /// With further instructions for the summary, or "".
    compact: []const u8,
    /// `/goal ...` with trimmed arguments (or "").
    goal: []const u8,
    skill: struct { skill: *const Skill, args: []const u8 },
    /// `/mcp__<server>__<prompt> args` (or malformed `/mcp__...`).
    mcp_prompt: struct { name: []const u8, args: []const u8 },
    /// Why nothing happens.
    rejected: []const u8,
    /// Goes to the model, with this explanation.
    unknown: []const u8,
};

pub fn parse(a: Allocator, io: std.Io, catalog: *const Catalog, prompt: []const u8) Allocator.Error!Command {
    const text = util.trimSpace(prompt);
    if (text.len < 2 or text[0] != '/') return .none;
    const end = std.mem.findAny(u8, text, " \t\r\n") orelse text.len;
    const name = text[1..end];
    const args = util.trimSpace(text[end..]);
    if (name.len == 0) return .none;
    if (std.mem.eql(u8, name, "plan")) return .{ .rejected = "Plan mode is not available in headless mode." };
    for (compact_names) |s| if (std.mem.eql(u8, s, name)) return .{ .compact = args };
    if (std.mem.eql(u8, name, "goal")) return .{ .goal = args };
    if (std.mem.startsWith(u8, name, "mcp__")) return .{ .mcp_prompt = .{ .name = name, .args = args } };
    const skills = try catalog.commands(a);
    for (skills) |x| if (std.mem.eql(u8, x.name, name)) return .{ .skill = .{ .skill = x, .args = args } };
    if (!catalog.scheduling_enabled and std.mem.eql(u8, name, loop_skill.skill_name) and catalog.get(loop_skill.skill_name) == null) {
        return .{ .rejected = loop_skill.plain_print_refusal };
    }
    if (catalog.deep_research_wanted and !catalog.web_search_available and
        std.mem.eql(u8, name, workflow_builtins.deep_research_name) and
        catalog.get(workflow_builtins.deep_research_name) == null)
    {
        return .{ .rejected = workflow_builtins.deep_research_no_websearch_msg };
    }
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "_-:", ch) == null) return .none;
    for (missing) |s| if (std.mem.eql(u8, s, name)) return .{ .rejected = try std.fmt.allocPrint(a, "/{s} is not supported by headless qodercli", .{name}) };
    // A path that somebody pasted.
    if (util.exists(io, try std.fmt.allocPrint(a, "/{s}", .{name}))) return .none;
    return .{ .unknown = try explain(a, name, skills) };
}

fn explain(a: Allocator, name: []const u8, skills: []const *const Skill) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "The user's message starts with the slash command /{s}, but no command with that name is available in this session, so it did not run. ", .{name});
    var closest: ?[]const u8 = null;
    var least: usize = 3;
    for (skills) |x| {
        const d = distance(name, x.name);
        if (d < least) {
            least = d;
            closest = x.name;
        }
    }
    if (closest) |s| try out.print(a, "The closest available command is /{s}. Ask the user before running it. ", .{s});
    const named = skills[0..@min(skills.len, max_named)];
    // Those of the program itself are only counted.
    const others = skills.len - named.len + own.len;
    if (named.len == 0) {
        try out.print(a, "This session has {d} slash {s}, but none can be named here.", .{ others, if (others == 1) "command" else "commands" });
    } else {
        try out.appendSlice(a, "Slash commands available in this session: ");
        for (named, 0..) |x, i| try out.print(a, "{s}/{s}", .{ if (i > 0) ", " else "", x.name });
        try out.print(a, ", and {d} more.", .{others});
    }
    try out.appendSlice(a, " Treat the message as a plain request and do the task with the tools you have. If the task needs that command, tell the user it is not installed in this session. The user can add it as an organization plugin or a project skill. Do not give installation steps you are not sure of. Do not say the command ran.");
    return out.items;
}

const max_distance_len = 64;

fn distance(x: []const u8, y: []const u8) usize {
    if (x.len > max_distance_len or y.len > max_distance_len) return max_distance_len;
    var row: [max_distance_len + 1]usize = undefined;
    for (row[0 .. y.len + 1], 0..) |*n, i| n.* = i;
    for (x, 1..) |cx, i| {
        var diagonal = row[0];
        row[0] = i;
        for (y, 1..) |cy, j| {
            const above = row[j];
            row[j] = @min(@min(above, row[j - 1]) + 1, diagonal + @intFromBool(std.ascii.toLower(cx) != std.ascii.toLower(cy)));
            diagonal = above;
        }
    }
    return row[y.len];
}

/// How the conversation shows that the user started a skill.
pub fn metadata(a: Allocator, name: []const u8, args: []const u8) Allocator.Error![]const u8 {
    const start = try std.fmt.allocPrint(a, "<command-message>{s}</command-message>\n<command-name>/{s}</command-name>", .{ name, name });
    return if (args.len == 0) start else std.fmt.allocPrint(a, "{s}\n<command-args>{s}</command-args>", .{ start, args });
}

test "skills slash" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const catalog = try Catalog.load(testing.allocator, io, .{ .cwd = "/no", .config_dir_name = ".q", .user_root = "/no", .home = "/no", .project = false, .user = false });
    defer catalog.destroy();
    for ([_][]const u8{ "hi", "/", "/ x", "/usr/bin", "/tmp", "// x", "/a.b", "/*x" }) |s| try testing.expect(try parse(a, io, catalog, s) == .none);
    try testing.expectEqualStrings("be short", (try parse(a, io, catalog, " /compress  be short ")).compact);
    try testing.expectEqualStrings("resume", (try parse(a, io, catalog, " /goal  resume ")).goal);
    try testing.expectEqualStrings("", (try parse(a, io, catalog, "/goal")).goal);
    const x = (try parse(a, io, catalog, "/skill-creator make\nit")).skill;
    try testing.expectEqualStrings("make\nit", x.args);
    try testing.expectEqualStrings("/clear is not supported by headless qodercli", (try parse(a, io, catalog, "/clear")).rejected);
    try testing.expectEqualStrings("/workflows is not supported by headless qodercli", (try parse(a, io, catalog, "/workflows")).rejected);
    try testing.expectEqualStrings("/workflow-tasks is not supported by headless qodercli", (try parse(a, io, catalog, "/workflow-tasks")).rejected);
    try testing.expectEqualStrings(workflow_builtins.deep_research_no_websearch_msg, (try parse(a, io, catalog, "/deep-research ai")).rejected);
    const text = (try parse(a, io, catalog, "/skil-creator x")).unknown;
    try testing.expect(std.mem.find(u8, text, "The closest available command is /skill-creator. Ask the user before running it. Slash commands available in this session: /agent-creator, /hook-config, /skill-creator, /workflow-authoring, and 2 more. Treat") != null);
    try testing.expectEqualStrings("<command-message>a</command-message>\n<command-name>/a</command-name>\n<command-args>b</command-args>", try metadata(a, "a", "b"));
    const mp = (try parse(a, io, catalog, "/mcp__t__hi --x=\"1 2\"")).mcp_prompt;
    try testing.expectEqualStrings("mcp__t__hi", mp.name);
    try testing.expectEqualStrings("--x=\"1 2\"", mp.args);
    const mp_dot = (try parse(a, io, catalog, "/mcp__t__v1.0 arg")).mcp_prompt;
    try testing.expectEqualStrings("mcp__t__v1.0", mp_dot.name);

    // /loop is rejected clearly in plain -p (scheduling disabled) and matched as a skill when enabled.
    try testing.expectEqualStrings(loop_skill.plain_print_refusal, (try parse(a, io, catalog, "/loop 5m check")).rejected);
    const sched_catalog = try Catalog.load(testing.allocator, io, .{ .cwd = "/no", .config_dir_name = ".q", .user_root = "/no", .home = "/no", .project = false, .user = false, .scheduling_enabled = true });
    defer sched_catalog.destroy();
    const lp = (try parse(a, io, sched_catalog, "/loop 5m check")).skill;
    try testing.expectEqualStrings("loop", lp.skill.name);
    try testing.expectEqualStrings("5m check", lp.args);
}
