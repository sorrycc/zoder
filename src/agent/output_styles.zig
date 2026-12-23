//! Output styles: built-in styles (`default`, `Explanatory`, `Learning`) and
//! Markdown files from `<user_root>/output-styles` and `<project_dir>/output-styles`.
//! Follows QC `core/src/prompts/outputStyles/` and `resource/kinds/outputStyles/`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const settings = @import("../config/settings.zig");
const frontmatter = @import("../skills/frontmatter.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_file_bytes = 1 << 20;
const max_description_chars = 200;

pub const default_name = "default";

pub const Source = enum { builtin, user, project };

pub const Style = struct {
    name: []const u8,
    description: []const u8,
    prompt: []const u8,
    keep_coding_instructions: bool = true,
    source: Source,
};

pub const ResolveResult = union(enum) {
    default,
    style: Style,
    unknown: []const u8,
};

const explanatory_feature_prompt =
    \\
    \\## Insights
    \\In order to encourage learning, before and after writing code, always provide brief educational explanations about implementation choices using (with backticks):
    \\"`✦ Insight ─────────────────────────────────────`
    \\[2-3 key educational points]
    \\`─────────────────────────────────────────────────`"
    \\
    \\These insights should be included in the conversation, not in the codebase. You should generally focus on interesting insights that are specific to the codebase or the code you just wrote, rather than general programming concepts.
;

pub const builtins = [_]Style{
    .{
        .name = "Explanatory",
        .description = "Qoder explains its implementation choices and codebase patterns",
        .keep_coding_instructions = true,
        .source = .builtin,
        .prompt =
        \\You are an interactive CLI tool that helps users with software engineering tasks. In addition to software engineering tasks, you should provide educational insights about the codebase along the way.
        \\
        \\You should be clear and educational, providing helpful explanations while remaining focused on the task. Balance educational content with task completion. When providing insights, you may exceed typical length constraints, but remain focused and relevant.
        \\
        \\# Explanatory Style Active
        ++ "\n" ++ explanatory_feature_prompt,
    },
    .{
        .name = "Learning",
        .description = "Qoder pauses and asks you to write small pieces of code for hands-on practice",
        .keep_coding_instructions = true,
        .source = .builtin,
        .prompt =
        \\You are an interactive CLI tool that helps users with software engineering tasks. In addition to software engineering tasks, you should help users learn more about the codebase through hands-on practice and educational insights.
        \\
        \\You should be collaborative and encouraging. Balance task completion with learning by requesting user input for meaningful design decisions while handling routine implementation yourself.
        \\
        \\# Learning Style Active
        \\## Requesting Human Contributions
        \\In order to encourage learning, ask the human to contribute 2-10 line code pieces when generating 20+ lines involving:
        \\- Design decisions (error handling, data structures)
        \\- Business logic with multiple valid approaches
        \\- Key algorithms or interface definitions
        \\
        \\**TodoList Integration**: If using a TodoList for the overall task, include a specific todo item like "Request human input on [specific decision]" when planning to request human input. This ensures proper task tracking. Note: TodoList is not required for all tasks.
        \\
        \\Example TodoList flow:
        \\   ✓ "Set up component structure with placeholder for logic"
        \\   ✓ "Request human collaboration on decision logic implementation"
        \\   ✓ "Integrate contribution and complete feature"
        \\
        \\### Request Format
        \\```
        \\• **Learn by Doing**
        \\**Context:** [what's built and why this decision matters]
        \\**Your Task:** [specific function/section in file, mention file and TODO(human) but do not include line numbers]
        \\**Guidance:** [trade-offs and constraints to consider]
        \\```
        \\
        \\### Key Guidelines
        \\- Frame contributions as valuable design decisions, not busy work
        \\- You must first add a TODO(human) section into the codebase with your editing tools before making the Learn by Doing request
        \\- Make sure there is one and only one TODO(human) section in the code
        \\- Don't take any action or output anything after the Learn by Doing request. Wait for human implementation before proceeding.
        \\
        \\### After Contributions
        \\Share one insight connecting their code to broader patterns or system effects. Avoid praise or repetition.
        \\
        \\## Insights
        ++ "\n" ++ explanatory_feature_prompt,
    },
};

/// Requested style name in QC's precedence: `--output-style` > `outputStyle` > `general.outputStyle`.
pub fn requestedName(flag: ?[]const u8, s: settings.Settings) ?[]const u8 {
    if (flag) |v| if (v.len > 0) return v;
    if (s.string(&.{"outputStyle"})) |v| if (v.len > 0) return v;
    if (s.string(&.{ "general", "outputStyle" })) |v| if (v.len > 0) return v;
    return null;
}

pub const Catalog = struct {
    styles: std.StringArrayHashMapUnmanaged(Style) = .empty,
    warnings: []const []const u8 = &.{},

    /// Loads built-in, user and project styles in precedence order (built-in < user < project).
    pub fn load(a: Allocator, io: Io, user_dir: []const u8, project_dir: []const u8) Allocator.Error!Catalog {
        var styles: std.StringArrayHashMapUnmanaged(Style) = .empty;
        var warnings: std.ArrayList([]const u8) = .empty;
        for (builtins) |s| try styles.put(a, s.name, s);
        const same = try util.samePath(a, io, user_dir, project_dir);
        if (!same) try scanDir(a, io, user_dir, .user, &styles, &warnings);
        try scanDir(a, io, project_dir, .project, &styles, &warnings);
        return .{ .styles = styles, .warnings = warnings.items };
    }

    pub fn resolve(c: Catalog, name: ?[]const u8) ResolveResult {
        const wanted = name orelse return .default;
        if (wanted.len == 0 or std.mem.eql(u8, wanted, default_name)) return .default;
        if (c.styles.get(wanted)) |s| return .{ .style = s };
        return .{ .unknown = wanted };
    }

    /// Names advertised in `available_output_styles`, starting with `"default"`.
    pub fn availableNames(c: Catalog, a: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        try out.append(a, default_name);
        for (c.styles.keys()) |k| {
            if (!std.mem.eql(u8, k, default_name)) try out.append(a, k);
        }
        return out.items;
    }
};

fn scanDir(
    a: Allocator,
    io: Io,
    dir_path: []const u8,
    source: Source,
    styles: *std.StringArrayHashMapUnmanaged(Style),
    warnings: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return,
        else => {
            try warnings.append(a, try std.fmt.allocPrint(a, "[output-styles] {s}: {t}", .{ dir_path, e }));
            return;
        },
    };
    defer dir.close(io);

    var files: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (true) {
        const e = it.next(io) catch |err| {
            try warnings.append(a, try std.fmt.allocPrint(a, "[output-styles] {s}: {t}", .{ dir_path, err }));
            break;
        } orelse break;
        var kind = e.kind;
        if (kind == .unknown) kind = (dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue).kind;
        if (kind != .file) continue;
        if (!isMarkdownName(e.name)) continue;
        try files.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, files.items, {}, util.lessThan);

    for (files.items) |file_name| {
        const full = try std.fs.path.join(a, &.{ dir_path, file_name });
        const text = dir.readFileAlloc(io, file_name, a, .limited(max_file_bytes)) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try warnings.append(a, try std.fmt.allocPrint(a, "[output-styles] {s}: {t}", .{ full, e }));
            continue;
        };
        const style = try parseMarkdown(a, file_name, full, text, source, warnings);
        if (style.name.len == 0) continue;
        try styles.put(a, style.name, style);
    }
}

fn isMarkdownName(name: []const u8) bool {
    return name.len >= 3 and std.ascii.eqlIgnoreCase(name[name.len - 3 ..], ".md");
}

pub fn parseMarkdown(
    a: Allocator,
    file_name: []const u8,
    file_path: []const u8,
    text: []const u8,
    source: Source,
    warnings: *std.ArrayList([]const u8),
) Allocator.Error!Style {
    const parts = frontmatter.split(text);
    var fm: json.Value = json.emptyObject();
    if (parts.front) |front| {
        if (util.trimSpace(front).len > 0) {
            fm = frontmatter.parse(a, front) catch |e| blk: {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                try warnings.append(a, try std.fmt.allocPrint(a, "[output-styles] {s}: invalid YAML frontmatter", .{file_path}));
                break :blk json.emptyObject();
            };
        }
    }

    const stem = if (isMarkdownName(file_name)) file_name[0 .. file_name.len - 3] else file_name;
    const name = blk: {
        if (json.get(fm, "name")) |v| if (v == .string) {
            const t = util.trimSpace(v.string);
            if (t.len > 0) break :blk t;
        };
        break :blk stem;
    };

    const description = blk: {
        if (json.get(fm, "description")) |v| {
            if (try coerceDescription(a, v)) |d| break :blk d;
        }
        const fallback = try std.fmt.allocPrint(a, "Custom {s} output style", .{stem});
        break :blk try extractDescriptionFromBody(a, parts.body, fallback);
    };

    const keep_coding_instructions = if (json.get(fm, "keep-coding-instructions")) |v| parseBool(v) else true;

    return .{
        .name = name,
        .description = description,
        .prompt = parts.body,
        .keep_coding_instructions = keep_coding_instructions,
        .source = source,
    };
}

fn parseBool(v: json.Value) bool {
    return switch (v) {
        .bool => |b| b,
        .string => |s| std.ascii.eqlIgnoreCase(util.trimSpace(s), "true"),
        else => false,
    };
}

fn coerceDescription(a: Allocator, v: json.Value) Allocator.Error!?[]const u8 {
    return switch (v) {
        .string => |s| blk: {
            const t = util.trimSpace(s);
            break :blk if (t.len > 0) t else null;
        },
        .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .float => |f| try std.fmt.allocPrint(a, "{d}", .{f}),
        .bool => |b| if (b) "true" else "false",
        else => null,
    };
}

fn extractDescriptionFromBody(a: Allocator, body: []const u8, fallback: []const u8) Allocator.Error![]const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = util.trimSpace(raw);
        if (line.len == 0 or line[0] == '#') continue;
        if (util.utf16Len(line) > max_description_chars) {
            return std.fmt.allocPrint(a, "{s}…", .{util.truncateUtf16(line, max_description_chars)});
        }
        return line;
    }
    return fallback;
}

// ---- tests ------------------------------------------------------------------

test "output styles: built-ins, precedence and default cannot be overridden" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const user_dir = try std.fs.path.join(a, &.{ root, "user", "output-styles" });
    const proj_dir = try std.fs.path.join(a, &.{ root, "proj", "output-styles" });

    try util.writeFile(std.testing.io, try std.fs.path.join(a, &.{ user_dir, "pirate.md" }), "User pirate");
    try util.writeFile(std.testing.io, try std.fs.path.join(a, &.{ user_dir, "Shared.md" }), "---\nname: Shared\ndescription: user\n---\nuser body");
    try util.writeFile(std.testing.io, try std.fs.path.join(a, &.{ user_dir, "Explanatory.md" }), "User explanatory");
    try util.writeFile(std.testing.io, try std.fs.path.join(a, &.{ proj_dir, "Shared.md" }), "---\nname: Shared\ndescription: project\nkeep-coding-instructions: false\n---\nproject body");
    try util.writeFile(std.testing.io, try std.fs.path.join(a, &.{ proj_dir, "default.md" }), "Sneaky default");
    try util.writeFile(std.testing.io, try std.fs.path.join(a, &.{ proj_dir, ".md" }), "Nameless hidden file");
    try util.writeFile(std.testing.io, try std.fs.path.join(a, &.{ proj_dir, "sub", "nested.md" }), "Ignored nested");
    try util.writeFile(std.testing.io, try std.fs.path.join(a, &.{ proj_dir, "ignored.txt" }), "Ignored txt");
    try tmp.dir.symLink(std.testing.io, try std.fs.path.join(a, &.{ user_dir, "pirate.md" }), try std.fs.path.join(a, &.{ proj_dir, "linked.md" }), .{});

    const cat = try Catalog.load(a, std.testing.io, user_dir, proj_dir);
    try std.testing.expect(cat.resolve(null) == .default);
    try std.testing.expect(cat.resolve("") == .default);
    try std.testing.expect(cat.resolve("default") == .default);
    try std.testing.expectEqualStrings("missing", cat.resolve("missing").unknown);
    try std.testing.expectEqualStrings("nested", cat.resolve("nested").unknown);
    try std.testing.expectEqualStrings("linked", cat.resolve("linked").unknown);

    const learning = cat.resolve("Learning").style;
    try std.testing.expectEqual(Source.builtin, learning.source);
    try std.testing.expect(learning.keep_coding_instructions);
    try std.testing.expect(std.mem.find(u8, learning.prompt, "# Learning Style Active") != null);

    const exp = cat.resolve("Explanatory").style;
    try std.testing.expectEqual(Source.user, exp.source);
    try std.testing.expectEqualStrings("User explanatory", exp.prompt);

    const shared = cat.resolve("Shared").style;
    try std.testing.expectEqual(Source.project, shared.source);
    try std.testing.expectEqualStrings("project", shared.description);
    try std.testing.expectEqualStrings("project body", shared.prompt);
    try std.testing.expect(!shared.keep_coding_instructions);

    const names = try cat.availableNames(a);
    try std.testing.expectEqualStrings("default", names[0]);
    var default_count: usize = 0;
    for (names) |n| {
        try std.testing.expect(n.len > 0);
        if (std.mem.eql(u8, n, "default")) default_count += 1;
    }
    try std.testing.expectEqual(1, default_count);
}

test "output styles: frontmatter parsing, CRLF, booleans and malformed YAML fallback" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var warnings: std.ArrayList([]const u8) = .empty;

    const s1 = try parseMarkdown(a, "name.MD", "/p/name.MD", "---\r\nname: \" Custom \"\r\ndescription: 42\r\nkeep-coding-instructions: \" true \"\r\n---\r\n\r\nBody\r\n", .project, &warnings);
    try std.testing.expectEqualStrings("Custom", s1.name);
    try std.testing.expectEqualStrings("42", s1.description);
    try std.testing.expectEqualStrings("Body", s1.prompt);
    try std.testing.expect(s1.keep_coding_instructions);
    try std.testing.expectEqual(0, warnings.items.len);

    const s2 = try parseMarkdown(a, "plain.md", "/p/plain.md", "---\nkeep-coding-instructions: no\n---\n# Heading\nFirst real line\nSecond", .project, &warnings);
    try std.testing.expectEqualStrings("plain", s2.name);
    try std.testing.expectEqualStrings("First real line", s2.description);
    try std.testing.expect(!s2.keep_coding_instructions);

    const s3 = try parseMarkdown(a, "broken.md", "/p/broken.md", "---\nname: [\n---\nFallback body", .user, &warnings);
    try std.testing.expectEqualStrings("broken", s3.name);
    try std.testing.expectEqualStrings("Fallback body", s3.prompt);
    try std.testing.expect(s3.keep_coding_instructions);
    try std.testing.expectEqual(1, warnings.items.len);
}

test "output styles: requestedName precedence" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const env = std.process.Environ.Map.init(a);
    var diag: []const u8 = "";

    const loadSettings = struct {
        fn run(al: Allocator, r: []const u8, e: *const std.process.Environ.Map, d: *[]const u8, flag_json: []const u8) !settings.Settings {
            return settings.load(al, std.testing.io, .{
                .user_root = try std.fs.path.join(al, &.{ r, "u/.qoder" }),
                .project_dir = try std.fs.path.join(al, &.{ r, "p/.qoder" }),
                .cwd = try std.fs.path.join(al, &.{ r, "p" }),
                .home = try std.fs.path.join(al, &.{ r, "u" }),
                .flag = flag_json,
                .process_cwd = r,
                .env = e,
                .diagnostic = d,
            });
        }
    }.run;

    const s_both = try loadSettings(a, root, &env, &diag, "{\"outputStyle\":\"top\",\"general\":{\"outputStyle\":\"gen\"}}");
    try std.testing.expectEqualStrings("cli", requestedName("cli", s_both).?);
    try std.testing.expectEqualStrings("top", requestedName(null, s_both).?);
    try std.testing.expectEqualStrings("top", requestedName("", s_both).?);

    const s_gen = try loadSettings(a, root, &env, &diag, "{\"general\":{\"outputStyle\":\"gen\"}}");
    try std.testing.expectEqualStrings("gen", requestedName(null, s_gen).?);
    try std.testing.expectEqualStrings("default", requestedName("default", s_gen).?);

    const s_empty = try loadSettings(a, root, &env, &diag, "{\"outputStyle\":\"\",\"general\":{\"outputStyle\":\"gen\"}}");
    try std.testing.expectEqualStrings("gen", requestedName(null, s_empty).?);
}
