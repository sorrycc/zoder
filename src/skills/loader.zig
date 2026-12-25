//! Finds and reads skill files: `<dir>/<name>/SKILL.md`, also below category
//! directories, and the older `commands/**/*.md`. Rules follow QC
//! `resource/kinds/skills/skillLoader.ts`. Blocking.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const providers = @import("../config/providers.zig");
const frontmatter = @import("frontmatter.zig");
const workflow_registry = @import("../workflow/registry.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_depth = 4;
const max_directories = 1000;
const max_entries = 20_000;
const max_skills = 500;
const max_file_bytes = 1 << 20;

pub const Source = enum { builtin, project, user };

pub const DynamicKind = enum { loop, workflow_authoring, workflow };

pub const Skill = struct {
    /// Of its directory; what everybody calls it.
    name: []const u8,
    description: []const u8,
    when_to_use: []const u8 = "",
    argument_hint: []const u8 = "",
    /// Names of the declared arguments, in order.
    arguments: []const []const u8 = &.{},
    allowed_tools: []const []const u8 = &.{},
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    /// Only the user may start it.
    disable_model_invocation: bool = false,
    user_invocable: bool = true,
    /// Runs in an agent of its own, of this type.
    fork: bool = false,
    agent: ?[]const u8 = null,
    /// A `hooks` object as in the settings.
    hooks: json.Value = .null,
    /// As written; "" when it is not.
    shell: []const u8 = "",
    /// Hidden until a file that matches one of these was touched.
    paths: []const []const u8 = &.{},
    body: []const u8,
    location: []const u8,
    /// The directory of the file; "" for built-in ones.
    root: []const u8,
    real_path: []const u8,
    source: Source,
    /// Programmatic built-in skill whose body is generated per invocation.
    dynamic: ?DynamicKind = null,
    /// Backing workflow metadata when `dynamic == .workflow`.
    workflow: ?workflow_registry.Entry = null,
};

pub const Scan = struct {
    a: Allocator,
    io: Io,
    skills: std.ArrayList(Skill) = .empty,
    /// For stderr.
    warnings: std.ArrayList([]const u8) = .empty,

    fn warn(s: *Scan, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try s.warnings.append(s.a, try std.fmt.allocPrint(s.a, fmt, args));
    }
};

/// Of one directory tree.
const State = struct {
    s: *Scan,
    source: Source,
    visited: std.StringHashMapUnmanaged(void) = .empty,
    directories: usize = 0,
    entries: usize = 0,
    found: usize = 0,
    limited: bool = false,

    /// False when it was there before, or is not there.
    fn enter(x: *State, dir: []const u8) Allocator.Error!bool {
        const real = Io.Dir.cwd().realPathFileAlloc(x.s.io, dir, x.s.a) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
        const slot = try x.visited.getOrPut(x.s.a, real);
        return !slot.found_existing;
    }

    const Entry = struct { name: []const u8, kind: Io.File.Kind };

    fn list(x: *State, dir_path: []const u8) Allocator.Error![]const Entry {
        const a = x.s.a;
        var out: std.ArrayList(Entry) = .empty;
        var dir = Io.Dir.cwd().openDir(x.s.io, dir_path, .{ .iterate = true }) catch return &.{};
        defer dir.close(x.s.io);
        var it = dir.iterate();
        while (it.next(x.s.io) catch null) |e| {
            if (x.entries >= max_entries) {
                x.limited = true;
                break;
            }
            x.entries += 1;
            // Deleted skills are kept in `.trash`.
            if (std.mem.eql(u8, e.name, "node_modules") or std.mem.eql(u8, e.name, ".git") or std.mem.eql(u8, e.name, ".trash")) continue;
            const name = try a.dupe(u8, e.name);
            var kind = e.kind;
            if (kind == .sym_link or kind == .unknown) kind = (Io.Dir.cwd().statFile(x.s.io, try std.fs.path.join(a, &.{ dir_path, name }), .{}) catch continue).kind;
            try out.append(a, .{ .name = name, .kind = kind });
        }
        std.mem.sort(Entry, out.items, {}, struct {
            fn less(_: void, p: Entry, q: Entry) bool {
                return std.mem.lessThan(u8, p.name, q.name);
            }
        }.less);
        return out.items;
    }
};

pub fn scanSkills(s: *Scan, dir: []const u8, source: Source) Allocator.Error!void {
    var x: State = .{ .s = s, .source = source };
    if (!try x.enter(dir)) return;
    if (isFile(s.io, try std.fs.path.join(s.a, &.{ dir, "SKILL.md" })))
        try s.warn("Ignoring SKILL.md at the root of skills directory {s}. Skills must live in subdirectories (<skills>/<name>/SKILL.md).", .{dir});
    try container(&x, dir, 1);
    if (x.limited) try s.warn("Skill discovery from {s} reached a limit; the rest was skipped.", .{dir});
}

fn isFile(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

fn container(x: *State, dir: []const u8, depth: usize) Allocator.Error!void {
    const a = x.s.a;
    for (try x.list(dir)) |e| {
        if (e.kind != .directory) continue;
        if (x.directories >= max_directories) {
            x.limited = true;
            return;
        }
        x.directories += 1;
        const sub = try std.fs.path.join(a, &.{ dir, e.name });
        if (!try x.enter(sub)) continue;
        const file = try std.fs.path.join(a, &.{ sub, "SKILL.md" });
        if (isFile(x.s.io, file)) {
            if (x.found >= max_skills) {
                x.limited = true;
                return;
            }
            x.found += 1;
            try load(x.s, file, e.name, x.source);
        } else if (depth >= max_depth) {
            x.limited = true;
        } else try container(x, sub, depth + 1);
    }
}

/// Files are named after their path below `dir`, with `:` between the parts.
pub fn scanCommands(s: *Scan, dir: []const u8, source: Source) Allocator.Error!void {
    var x: State = .{ .s = s, .source = source };
    try commands(&x, dir, "", 0);
    if (x.limited) try s.warn("Command discovery from {s} reached a limit; the rest was skipped.", .{dir});
}

fn commands(x: *State, dir: []const u8, prefix: []const u8, depth: usize) Allocator.Error!void {
    const a = x.s.a;
    if (!try x.enter(dir)) return;
    if (depth > 32 or x.directories >= max_directories) {
        x.limited = true;
        return;
    }
    x.directories += 1;
    const entries = try x.list(dir);
    // A SKILL.md stands for its directory, and hides the files beside it.
    const own = for (entries) |e| {
        if (e.kind == .file and std.ascii.eqlIgnoreCase(e.name, "SKILL.md")) break e.name;
    } else null;
    if (own != null and prefix.len > 0) try add(x, try std.fs.path.join(a, &.{ dir, own.? }), prefix);
    for (entries) |e| {
        const file = try std.fs.path.join(a, &.{ dir, e.name });
        const colon = if (prefix.len > 0) ":" else "";
        if (e.kind == .directory) {
            try commands(x, file, try std.fmt.allocPrint(a, "{s}{s}{s}", .{ prefix, colon, e.name }), depth + 1);
        } else if (own == null and e.kind == .file and e.name.len > 3 and std.ascii.endsWithIgnoreCase(e.name, ".md")) {
            const leaf = if (std.mem.endsWith(u8, e.name, ".md")) e.name[0 .. e.name.len - 3] else e.name;
            try add(x, file, try std.fmt.allocPrint(a, "{s}{s}{s}", .{ prefix, colon, leaf }));
        }
    }
}

fn add(x: *State, file: []const u8, name: []const u8) Allocator.Error!void {
    if (x.found >= max_skills) {
        x.limited = true;
        return;
    }
    x.found += 1;
    try load(x.s, file, name, x.source);
}

fn load(s: *Scan, file: []const u8, name: []const u8, source: Source) Allocator.Error!void {
    const text = Io.Dir.cwd().readFileAlloc(s.io, file, s.a, .limited(max_file_bytes)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return s.warn("Ignoring skill {s}: it is larger than 1 MiB.", .{file}),
        else => return s.warn("Cannot read skill {s}: {t}", .{ file, e }),
    };
    if (!std.unicode.utf8ValidateSlice(text)) return s.warn("Ignoring skill {s}: it is not UTF-8.", .{file});
    var skill = try parse(s, text, file) orelse return;
    skill.name = name;
    skill.source = source;
    skill.real_path = Io.Dir.cwd().realPathFileAlloc(s.io, file, s.a) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else file;
    try s.skills.append(s.a, skill);
}

/// Fields that take rights away or run something. Losing them to a syntax
/// error must not go unnoticed.
const guarded = [_][]const u8{ "allowed-tools", "allowed_tools", "hooks", "disable-model-invocation", "disable_model_invocation", "context" };

/// null for a file that is empty or not safe to use. The name is left out.
pub fn parse(s: *Scan, text: []const u8, file: []const u8) Allocator.Error!?Skill {
    const a = s.a;
    const p = frontmatter.split(text);
    var out: Skill = .{ .name = "", .description = "", .body = p.body, .location = file, .root = util.dirname(file), .real_path = file, .source = .project };
    var described = false;
    if (p.front) |front| {
        const v = frontmatter.parse(a, front) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else frontmatter.parse(a, try frontmatter.repair(a, front)) catch |e2| switch (e2) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                if (frontmatter.mentions(front, &guarded)) {
                    try s.warn("Ignoring skill {s}: its frontmatter is not valid YAML, and it restricts the skill.", .{file});
                    return null;
                }
                if (util.trimSpace(front).len > 0) try s.warn("The frontmatter of skill {s} is not valid YAML; only its description is used.", .{file});
                const x = try frontmatter.simple(a, front);
                if (x.description) |d| {
                    out.description = d;
                    described = d.len > 0;
                }
                if (!described and p.body.len == 0) return null;
                if (!described) out.description = try fromBody(a, p.body);
                return out;
            },
        };
        try fields(a, &out, v);
        described = out.description.len > 0;
    } else if (p.body.len == 0) return null;
    if (!described) out.description = try fromBody(a, p.body);
    return out;
}

fn first(v: json.Value, keys: []const []const u8) ?json.Value {
    for (keys) |k| if (json.get(v, k)) |x| if (x != .null) return x;
    return null;
}

fn fields(a: Allocator, out: *Skill, v: json.Value) Allocator.Error!void {
    out.description = json.str(v, "description");
    if (first(v, &.{ "when-to-use", "when_to_use", "whenToUse" })) |x| if (x == .string) {
        out.when_to_use = x.string;
    };
    if (first(v, &.{ "argument-hint", "argument_hint", "argumentHint" })) |x| out.argument_hint = if (x == .string) x.string else try json.stringify(a, x);
    var names: std.ArrayList([]const u8) = .empty;
    for (json.arr(v, "arguments")) |x| {
        const name = json.str(x, "name");
        if (name.len > 0) try names.append(a, name);
    }
    out.arguments = names.items;
    if (first(v, &.{ "allowed-tools", "allowed_tools" })) |x| out.allowed_tools = try toolList(a, x);
    if (json.str(v, "model").len > 0) out.model = json.str(v, "model");
    if (json.get(v, "effort")) |x| out.effort = effort(x);
    if (first(v, &.{ "disable-model-invocation", "disable_model_invocation" })) |x| out.disable_model_invocation = isTrue(x);
    if (first(v, &.{ "user-invocable", "user_invocable", "userInvocable" })) |x| out.user_invocable = isTrue(x);
    out.fork = std.mem.eql(u8, json.str(v, "context"), "fork");
    if (json.str(v, "agent").len > 0) out.agent = json.str(v, "agent");
    if (json.get(v, "hooks")) |x| if (x == .object and x.object.count() > 0) {
        out.hooks = x;
    };
    if (json.get(v, "shell")) |x| if (x == .string) {
        const name = try std.ascii.allocLowerString(a, util.trimSpace(x.string));
        if (std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "powershell")) out.shell = name;
    };
    if (json.get(v, "paths")) |x| out.paths = try patterns(a, x);
}

fn isTrue(v: json.Value) bool {
    return switch (v) {
        .bool => |b| b,
        .string => |s| std.ascii.eqlIgnoreCase(util.trimSpace(s), "true"),
        else => false,
    };
}

/// A level, or a number of thinking tokens as the level it falls into.
fn effort(v: json.Value) ?[]const u8 {
    if (v == .integer) return if (v.integer > 0) @tagName(providers.effortOfBudget(@intCast(v.integer))) else null;
    if (v != .string) return null;
    const s = util.trimSpace(v.string);
    if (std.fmt.parseInt(u63, s, 10)) |n| return if (n > 0) @tagName(providers.effortOfBudget(n)) else null else |_| {}
    for ([_][]const u8{ "none", "low", "medium", "high", "xhigh", "max" }) |x| if (std.ascii.eqlIgnoreCase(x, s)) return x;
    return if (std.ascii.eqlIgnoreCase(s, "off") or std.ascii.eqlIgnoreCase(s, "disabled")) "none" else null;
}

/// Commas and spaces inside parentheses do not separate.
pub fn toolList(a: Allocator, v: json.Value) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const one = [_]json.Value{v};
    for (if (v == .array) v.array.items else &one) |x| {
        if (x != .string) continue;
        var depth: usize = 0;
        var start: usize = 0;
        for (x.string, 0..) |ch, i| switch (ch) {
            '(' => depth += 1,
            ')' => depth -|= 1,
            ',', ' ', '\n' => if (depth == 0) {
                if (i > start) try out.append(a, x.string[start..i]);
                start = i + 1;
            },
            else => {},
        };
        if (start < x.string.len) try out.append(a, x.string[start..]);
    }
    return out.items;
}

fn patterns(a: Allocator, v: json.Value) Allocator.Error![]const []const u8 {
    var raw: std.ArrayList([]const u8) = .empty;
    if (v == .string) {
        var it = std.mem.tokenizeAny(u8, v.string, ",\n");
        while (it.next()) |s| try raw.append(a, util.trimSpace(s));
    } else for (json.items(v)) |x| if (x == .string) try raw.append(a, util.trimSpace(x.string));
    var out: std.ArrayList([]const u8) = .empty;
    for (raw.items) |s| try braces(a, &out, s, 0);
    var special = false;
    for (out.items) |*s| {
        if (std.mem.endsWith(u8, s.*, "/**")) s.* = s.*[0 .. s.len - 3];
        special = special or (s.len > 0 and !std.mem.eql(u8, s.*, "**"));
    }
    // One that matches everything restricts nothing.
    return if (special) out.items else &.{};
}

const max_patterns = 1000;

fn braces(a: Allocator, out: *std.ArrayList([]const u8), s: []const u8, depth: usize) Allocator.Error!void {
    if (out.items.len >= max_patterns) return;
    const open = std.mem.findScalar(u8, s, '{');
    const close = if (open) |o| std.mem.findScalarPos(u8, s, o, '}') else null;
    if (close == null or close.? == open.? + 1 or depth > 16) {
        if (s.len > 0) try out.append(a, s);
        return;
    }
    var it = std.mem.splitScalar(u8, s[open.? + 1 .. close.?], ',');
    while (it.next()) |x| try braces(a, out, try std.mem.concat(a, u8, &.{ s[0..open.?], util.trimSpace(x), s[close.? + 1 ..] }), depth + 1);
}

/// The first line that says something.
fn fromBody(a: Allocator, body: []const u8) Allocator.Error![]const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = util.trimSpace(raw);
        const bare = std.mem.trimStart(u8, line, "#");
        const heading = bare.len < line.len and bare.len > 0 and (bare[0] == ' ' or bare[0] == '\t');
        const text = if (heading) util.trimSpace(bare) else line;
        if (text.len == 0) continue;
        return if (util.utf16Len(text) > 100) std.fmt.allocPrint(a, "{s}...", .{util.truncateUtf16(text, 97)}) else text;
    }
    return "Skill";
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "skills loader: fields" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Scan = .{ .a = a, .io = testing.io };
    const x = (try parse(&s,
        \\---
        \\description: Release it
        \\when_to_use: now
        \\argument-hint: [v]
        \\arguments: [{name: version}, other, {name: n}]
        \\allowed-tools: Read, Bash(git tag *, x) Edit
        \\model: p/m
        \\effort: HIGH
        \\disable-model-invocation: "true"
        \\userInvocable: false
        \\context: fork
        \\agent: Explore
        \\shell: Bash
        \\paths: ["src/{a,b}/**", "*.ts"]
        \\hooks: {Stop: [{hooks: []}]}
        \\---
        \\Body
    , "/d/x/SKILL.md")).?;
    try testing.expectEqualStrings("Release it", x.description);
    try testing.expectEqualStrings("now", x.when_to_use);
    try testing.expectEqual(2, x.arguments.len);
    try testing.expectEqualStrings("Bash(git tag *, x)", x.allowed_tools[1]);
    try testing.expectEqual(3, x.allowed_tools.len);
    try testing.expectEqualStrings("high", x.effort.?);
    for ([_][2][]const u8{ .{ "2048", "medium" }, .{ "\"1024\"", "low" } }) |e|
        try testing.expectEqualStrings(e[1], (try parse(&s, try std.fmt.allocPrint(a, "---\ndescription: d\neffort: {s}\n---\nB", .{e[0]}), "f")).?.effort.?);
    for ([_][]const u8{ "0", "-1", "1.5", "much" }) |e|
        try testing.expect((try parse(&s, try std.fmt.allocPrint(a, "---\ndescription: d\neffort: {s}\n---\nB", .{e}), "f")).?.effort == null);
    try testing.expect(x.disable_model_invocation and !x.user_invocable and x.fork and x.hooks == .object);
    try testing.expectEqualStrings("src/b", x.paths[1]);
    try testing.expectEqual(3, x.paths.len);
    try testing.expectEqualStrings("/d/x", x.root);

    try testing.expectEqualStrings("Title", (try parse(&s, "\n# Title\ntext", "f")).?.description);
    try testing.expectEqualStrings("a: b", (try parse(&s, "---\ndescription: a: b\n---\n", "f")).?.description);
    try testing.expect(try parse(&s, "---\n---\n \n", "f") == null);
    try testing.expectEqual(0, s.warnings.items.len);
    // Broken: harmless ones keep their description, others are refused.
    try testing.expectEqualStrings("d", (try parse(&s, "---\ndescription: d\nx\n---\nb", "f")).?.description);
    try testing.expect(try parse(&s, "---\ndescription: d\nx\nallowed-tools: Read\n---\nb", "f") == null);
    try testing.expectEqual(2, s.warnings.items.len);
    // One value that has to be repaired does not cost the others their meaning.
    const mended = (try parse(&s,
        \\---
        \\description: Deploy: carefully, see #5
        \\disable-model-invocation: true # only me
        \\context: fork # alone
        \\allowed-tools: [Read, "Bash(git *)"]
        \\hooks: {Stop: [{hooks: []}]}
        \\---
        \\Body
    , "f")).?;
    try testing.expectEqualStrings("Deploy: carefully, see #5", mended.description);
    try testing.expect(mended.disable_model_invocation and mended.fork and mended.hooks == .object);
    try testing.expectEqualStrings("Bash(git *)", mended.allowed_tools[1]);
    try testing.expectEqual(0, (try patterns(a, .{ .string = "**, **/**" })).len);
}

test "skills loader: directories" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_][2][]const u8{
        .{ "s/SKILL.md", "ignored" },            .{ "s/one/SKILL.md", "One" },           .{ "s/cat/two/SKILL.md", "Two" },
        .{ "s/node_modules/n/SKILL.md", "no" },  .{ "s/one/deeper/SKILL.md", "hidden" }, .{ "s/file.md", "no" },
        .{ "s/empty/SKILL.md", " \n" },          .{ "c/top.md", "Top" },                 .{ "c/git/commit.MD", "Commit" },
        .{ "c/git/push.md", "Push" },            .{ "c/pack/SKILL.md", "Pack" },         .{ "c/pack/note.md", "no" },
        .{ "s/1/2/3/4/5/SKILL.md", "too deep" }, .{ "s/.trash/old/SKILL.md", "no" },     .{ "s/cat/.trash/old/SKILL.md", "no" },
        .{ "c/.trash/old.md", "no" },
    }) |f| try util.writeFile(io, try std.fs.path.join(a, &.{ root, f[0] }), f[1]);
    try tmp.dir.symLink(io, "../s", "s/loop", .{});
    var s: Scan = .{ .a = a, .io = io };
    try scanSkills(&s, try std.fs.path.join(a, &.{ root, "s" }), .user);
    try scanCommands(&s, try std.fs.path.join(a, &.{ root, "c" }), .project);
    try scanSkills(&s, "/no/such", .user);
    var names: std.ArrayList(u8) = .empty;
    for (s.skills.items) |x| try names.print(a, "{s} ", .{x.name});
    try testing.expectEqualStrings("two one git:commit.MD git:push pack top ", names.items);
    try testing.expectEqual(2, s.warnings.items.len);
}
