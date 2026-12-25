//! What an agent is doing, in a few words, for `task_progress` frames: one line
//! per tool call. Follows `getDescription` of the tools of QC, and
//! `utils/paths.ts` for the way paths are shown.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const schema = @import("../tools/schema.zig");
const web_url = @import("../base/web_url.zig");
const Catalog = @import("../skills/Catalog.zig");
const Allocator = std.mem.Allocator;

const max_path_chars = 35;
const max_description_chars = 200;

pub const Options = struct {
    home: []const u8,
    skills: ?*const Catalog = null,
};

/// null when the call is not valid, or nothing is known about the tool.
pub fn describe(a: Allocator, o: Options, scope: *const c.Scope, tool: *const c.Tool, given: json.Value) Allocator.Error!?[]const u8 {
    if (given != .object) return null;
    var in = try json.clone(a, given);
    if (try schema.validate(a, tool.validation_schema orelse tool.spec.input_schema, &in) != null) return null;
    if (tool.vtable.hook_context != null) return if (std.mem.startsWith(u8, tool.spec.name, "mcp__")) try json.stringifyOpts(a, in, .{ .sort_keys = false }) else null;
    const Known = enum { Read, Write, Edit, NotebookEdit, Bash, Monitor, Glob, Grep, Skill, TaskCreate, TaskGet, TaskList, TaskStop, TaskUpdate, GetGoal, CreateGoal, UpdateGoal, Agent, SendMessage, WebFetch, CronCreate, CronDelete, CronList, ScheduleWakeup };
    const root = scope.workspace.root;
    switch (std.meta.stringToEnum(Known, tool.spec.name) orelse return null) {
        .Read, .Write => return try shorten(a, try relative(a, root, try absolute(a, o, scope, json.str(in, "file_path")))),
        .Edit => {
            const path = try absolute(a, o, scope, json.str(in, "file_path"));
            const rel = try relative(a, root, path);
            if (!std.mem.eql(u8, rel, "..") and !std.mem.startsWith(u8, rel, "../")) return try shorten(a, rel);
            if (std.mem.eql(u8, path, o.home)) return "~";
            if (std.mem.startsWith(u8, path, o.home) and path[o.home.len] == '/') return try shorten(a, try std.mem.concat(a, u8, &.{ "~", path[o.home.len..] }));
            return try shorten(a, path);
        },
        .NotebookEdit => {
            const path = try absolute(a, o, scope, json.str(in, "notebook_path"));
            const name = util.basename(path);
            const cid = json.str(in, "cell_id");
            return if (cid.len > 0) try std.fmt.allocPrint(a, "{s}@{s}", .{ name, cid }) else name;
        },
        .Bash => {
            const text = json.str(in, "description");
            return if (util.trimSpace(text).len > 0) text else json.str(in, "command");
        },
        .Monitor => return json.str(in, "description"),
        .Glob, .Grep => {
            const path = util.trimSpace(json.str(in, "path"));
            const dir = try absolute(a, o, scope, if (path.len > 0) path else scope.cwd);
            const glob = if (std.mem.eql(u8, tool.spec.name, "Grep")) json.str(in, "glob") else "";
            return try std.fmt.allocPrint(a, "'{s}'{s}{s} within {s}", .{
                json.str(in, "pattern"),
                if (glob.len > 0) " in " else "",
                glob,
                if (std.mem.eql(u8, dir, root)) "./" else try shorten(a, try relative(a, root, dir)),
            });
        },
        .Skill => {
            const name = json.str(in, "skill");
            const skill = (o.skills orelse return null).get(name) orelse return try std.fmt.allocPrint(a, "\"{s}\" (?) unknown skill", .{name});
            return try std.fmt.allocPrint(a, "\"{s}\": {s}", .{ name, skill.description });
        },
        .TaskCreate => return try std.fmt.allocPrint(a, "Creating task: {s}", .{json.str(in, "subject")}),
        .TaskGet => return try std.fmt.allocPrint(a, "Retrieving task {s}", .{json.str(in, "taskId")}),
        .TaskList => return "Listing tasks",
        .TaskStop => return "",
        .TaskUpdate => return try std.fmt.allocPrint(a, "Updating task {s}", .{json.str(in, "taskId")}),
        .GetGoal => return "Retrieving current goal.",
        .CreateGoal => return try std.fmt.allocPrint(a, "Creating goal: {s}", .{json.str(in, "objective")}),
        .UpdateGoal => return "Updating goal status.",
        .SendMessage => return try std.fmt.allocPrint(a, "Send message to {s}", .{json.str(in, "to")}),
        .Agent => return util.truncateUtf16(json.str(in, "description"), max_description_chars),
        .WebFetch => {
            if (try web_url.parse(a, json.str(in, "url"))) |p| return try std.fmt.allocPrint(a, "Fetching content from {s}", .{p.host});
            return "Fetching content from URL";
        },
        .CronCreate => return try std.fmt.allocPrint(a, "Scheduling cron job: \"{s}\" — {s}", .{ json.str(in, "cron"), json.str(in, "prompt") }),
        .CronDelete => return try std.fmt.allocPrint(a, "Cancelling cron job: {s}", .{json.str(in, "id")}),
        .CronList => return "Listing all scheduled cron jobs",
        .ScheduleWakeup => {
            if (json.boolean(in, "stop")) return "Stopping the loop";
            const delay = json.get(in, "delaySeconds") orelse .null;
            const secs = switch (delay) {
                .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
                .float => |f| try std.fmt.allocPrint(a, "{d}", .{f}),
                else => "undefined",
            };
            return try std.fmt.allocPrint(a, "Scheduling wakeup in {s}s: {s}", .{ secs, json.str(in, "reason") });
        },
    }
}

fn absolute(a: Allocator, o: Options, scope: *const c.Scope, path: []const u8) Allocator.Error![]const u8 {
    if (path.len > 0 and path[0] == '~' and (path.len == 1 or path[1] == '/')) return std.fs.path.resolve(a, &.{ o.home, std.mem.trimStart(u8, path[1..], "/") });
    return std.fs.path.resolve(a, &.{ scope.cwd, path });
}

fn relative(a: Allocator, root: []const u8, path: []const u8) Allocator.Error![]const u8 {
    const out = std.fs.path.relative(a, "/", null, root, path) catch return path;
    return if (out.len == 0) "." else out;
}

// ---- short paths ------------------------------------------------------------

/// Keeps the first directory and the end of a long path. Counts characters.
fn shorten(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (path.len <= max_path_chars) return path;
    var chars: std.ArrayList(u21) = .empty;
    var it = (std.unicode.Utf8View.init(path) catch return path).iterator();
    while (it.nextCodepoint()) |ch| try chars.append(a, ch);
    if (chars.items.len <= max_path_chars) return path;
    const short = try shortenChars(a, chars.items);
    var out: std.ArrayList(u8) = .empty;
    for (short) |ch| {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(ch, &buf) catch continue; // it was decoded above
        try out.appendSlice(a, buf[0..n]);
    }
    return out.items;
}

const dots = [_]u21{ '.', '.', '.' };
const slash = [_]u21{'/'};

fn cat(a: Allocator, parts: []const []const u21) Allocator.Error![]const u21 {
    return std.mem.concat(a, u21, parts);
}

fn shortenChars(a: Allocator, path: []const u21) Allocator.Error![]const u21 {
    const root: []const u21 = if (path[0] == '/') path[0..1] else &.{};
    var segments: std.ArrayList([]const u21) = .empty;
    var it = std.mem.tokenizeScalar(u21, path, '/');
    while (it.next()) |s| try segments.append(a, s);
    const list = segments.items;
    if (list.len <= 1) return ends(a, path);

    // As many directories at the end as fit.
    var from = list.len - 1;
    var tail = list[from].len;
    while (from > 1) : (from -= 1) {
        if (root.len + list[0].len + 1 + 3 + 1 + tail + 1 + list[from - 1].len > max_path_chars) break;
        tail += 1 + list[from - 1].len;
    }
    const parts = try a.alloc([]const u21, 1 + list.len - from);
    parts[0] = list[0];
    @memcpy(parts[1..], list[from..]);
    const last = parts.len - 1;

    const fixed = root.len + parts.len + 3;
    if (fixed >= max_path_chars) return onlyLast(a, path, root, parts[last]);
    const room = max_path_chars - fixed;
    const sizes = try a.alloc(usize, parts.len);
    var total: usize = 0;
    var least: usize = 0;
    for (sizes, parts, 0..) |*n, p, i| {
        n.* = p.len;
        total += p.len;
        least += if (i == last) p.len else @min(p.len, 1);
    }
    if (room < least) return onlyLast(a, path, root, parts[last]);
    while (total > room) : (total -= 1) {
        // The longest directory gives; the name of the file stays whole.
        var best: ?usize = null;
        for (sizes[0..last], 0..) |n, i| if (n > 1 and (best == null or n > sizes[best.?])) {
            best = i;
        };
        sizes[best orelse return onlyLast(a, path, root, parts[last])] -= 1;
    }
    var out: std.ArrayList(u21) = .empty;
    try out.appendSlice(a, root);
    for (parts, sizes, 0..) |p, n, i| {
        if (i > 0) try out.append(a, '/');
        if (i == 1) try out.appendSlice(a, &(dots ++ slash));
        try out.appendSlice(a, try component(a, p, n, i == 0));
    }
    return if (out.items.len > max_path_chars) onlyLast(a, path, root, parts[last]) else out.items;
}

/// Shortens a directory: the first at its end, others in the middle.
fn component(a: Allocator, p: []const u21, n: usize, first: bool) Allocator.Error![]const u21 {
    if (p.len <= n) return p;
    if (n <= 3) return p[0..n];
    if (first) return cat(a, &.{ p[0 .. n - 3], &dots });
    const front = (n - 3 + 1) / 2;
    return cat(a, &.{ p[0..front], &dots, p[p.len - (n - 3 - front) ..] });
}

fn onlyLast(a: Allocator, path: []const u21, root: []const u21, last: []const u21) Allocator.Error![]const u21 {
    if (4 + last.len <= max_path_chars) return cat(a, &.{ &dots, &slash, last });
    if (root.len > 0 and root.len + last.len <= max_path_chars) return cat(a, &.{ root, last });
    return if (last.len <= max_path_chars) last else ends(a, path);
}

fn ends(a: Allocator, path: []const u21) Allocator.Error![]const u21 {
    const keep = (max_path_chars - 3) / 2;
    return cat(a, &.{ path[0..keep], &dots, path[path.len - keep ..] });
}

// ---- tests ------------------------------------------------------------------

test "subagent activity: short paths match QC" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Computed with QC's shortenPath.
    for ([_][2][]const u8{
        .{ "src/a.ts", "src/a.ts" },
        .{ "packages/core/src/agents/builtin/explore-agent.ts", "packages/.../explore-agent.ts" },
        .{ "a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r.ts", "a/.../f/g/h/i/j/k/l/m/n/o/p/q/r.ts" },
        .{ "/usr/local/share/something/long/enough/file.txt", "/usr/.../long/enough/file.txt" },
        .{ "a-file-with-a-very-long-name-that-does-not-fit.txt", "a-file-with-a-ve...does-not-fit.txt" },
        .{ "averyveryverylongdirectoryname/x/a-rather-long-file-name.ts", "a.../.../a-rather-long-file-name.ts" },
        .{ "dir/another/a-file-with-a-very-long-name-that-does-not-fit.txt", "dir/another/a-fi...does-not-fit.txt" },
        .{ "../../outside/of/the/workspace/some/file.ts", "../.../the/workspace/some/file.ts" },
        .{ "dir/sub/this-name-has-thirty-chars-.ts", ".../this-name-has-thirty-chars-.ts" },
    }) |x| try std.testing.expectEqualStrings(x[1], try shorten(a, x[0]));
}

test "subagent activity: what calls are about" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Host = @import("../tools/Host.zig");
    var scope: c.Scope = undefined;
    scope.cwd = "/w/sub";
    scope.workspace = .{ .root = "/w", .project_root = "/w", .write_roots = &.{}, .read_roots = &.{} };
    inline for (.{
        .{ "Read", "{\"file_path\":\"a.ts\"}", "sub/a.ts" },
        .{ "Write", "{\"file_path\":\"/x/a.ts\",\"content\":\"\"}", "../x/a.ts" },
        .{ "Edit", "{\"file_path\":\"/x/a.ts\",\"old_string\":\"a\",\"new_string\":\"b\"}", "/x/a.ts" },
        .{ "Edit", "{\"file_path\":\"/h/u/a.ts\",\"old_string\":\"a\",\"new_string\":\"b\"}", "~/a.ts" },
        .{ "Edit", "{\"file_path\":\"/w/a.ts\",\"old_string\":\"a\",\"new_string\":\"b\"}", "a.ts" },
        .{ "Bash", "{\"command\":\"ls\",\"description\":\" \"}", "ls" },
        .{ "Bash", "{\"command\":\"ls\",\"description\":\"List\"}", "List" },
        .{ "Glob", "{\"pattern\":\"*.ts\",\"path\":\"/w\"}", "'*.ts' within ./" },
        .{ "Glob", "{\"pattern\":\"*.ts\"}", "'*.ts' within sub" },
        .{ "Grep", "{\"pattern\":\"x\",\"glob\":\"*.c\",\"path\":\"/w/y\"}", "'x' in *.c within y" },
        .{ "TaskStop", "{\"task_id\":\"b\"}", "" },
        .{ "Read", "{\"path\":\"a.ts\"}", null },
    }) |x| {
        const tool: c.Tool = .{ .ptr = undefined, .spec = try Host.spec(a, x[0]), .vtable = &.{ .traits = undefined, .validate = undefined, .permission_target = undefined, .run = undefined } };
        const got = try describe(a, .{ .home = "/h/u" }, &scope, &tool, try json.parse(a, x[1]));
        if (@as(?[]const u8, x[2])) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expect(got == null);
    }
}
