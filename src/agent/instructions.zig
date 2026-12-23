//! AGENTS.md files: discovery, `@path` imports, comment stripping and size
//! budgets. Follows QC `utils/memoryDiscovery.ts`, `memoryImportProcessor.ts`
//! and `context/memoryContextManager.ts`. Blocking; run it in a job.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = std.fs.path;

const file_name = "AGENTS.md";
const local_file_name = "AGENTS.local.md";
const max_import_depth = 5;
const project_file_budget = 24 * 1024;
const project_total_budget = 32 * 1024;
/// Larger files are not instructions.
const max_file_bytes = 4 << 20;

const header = "Codebase and user instructions are shown below. Be sure to adhere to these instructions. IMPORTANT: These instructions OVERRIDE any default behavior and you MUST follow them exactly as written.";

const Tier = enum {
    user,
    project,
    local,

    fn label(t: Tier) []const u8 {
        return switch (t) {
            .user => "user's private global instructions for all projects",
            .project => "project instructions, checked into the codebase",
            .local => "user's private project instructions, not checked into the codebase",
        };
    }
};

const File = struct { path: []const u8, tier: Tier, body: []const u8 };

pub const Options = struct {
    user_root: []const u8,
    /// Absolute.
    cwd: []const u8,
    user: bool = true,
    project: bool = true,
    /// Receives one line per skipped file or import.
    warnings: *std.ArrayList([]const u8),
};

/// The rendered context block, or null when there are no instructions.
pub fn collect(arena: Allocator, io: Io, o: Options) Allocator.Error!?[]const u8 {
    var files: std.ArrayList(File) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const loader: Loader = .{ .arena = arena, .io = io, .warnings = o.warnings };
    if (o.user) try loader.add(&files, &seen, try path.join(arena, &.{ o.user_root, file_name }), .user);
    if (o.project) {
        const top = try gitRoot(arena, io, o.cwd) orelse o.cwd;
        var dirs: std.ArrayList([]const u8) = .empty;
        var dir: []const u8 = o.cwd;
        while (!std.mem.eql(u8, dir, o.user_root)) {
            try dirs.append(arena, dir);
            if (std.mem.eql(u8, dir, top)) break;
            dir = path.dirname(dir) orelse break;
        }
        // From the repository root down to the working directory.
        std.mem.reverse([]const u8, dirs.items);
        for (dirs.items) |d| try loader.add(&files, &seen, try path.join(arena, &.{ d, file_name }), .project);
        for (dirs.items) |d| try loader.add(&files, &seen, try path.join(arena, &.{ d, local_file_name }), .local);
    }
    const omitted = try applyBudget(arena, files.items);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "<system-reminder>\n" ++ header);
    var any = false;
    var hinted = omitted.len == 0;
    for (files.items) |f| {
        // Directly after the project files.
        if (!hinted and f.tier == .local) {
            hinted = true;
            try hintOmitted(arena, &out, omitted);
        }
        const body = util.trimSpace(f.body);
        if (body.len == 0) continue;
        any = true;
        try out.print(arena, "\n\nContents of {s} ({s}):\n\n{s}", .{ f.path, f.tier.label(), body });
    }
    if (!hinted) try hintOmitted(arena, &out, omitted);
    if (!any) return null; // files are only omitted after others used the budget
    try out.appendSlice(arena, "\n</system-reminder>\n");
    return out.items;
}

/// The closest ancestor of `dir`, itself included, that has a `.git` entry.
pub fn gitRoot(arena: Allocator, io: Io, dir: []const u8) Allocator.Error!?[]const u8 {
    var d: []const u8 = dir;
    while (true) {
        if (util.exists(io, try path.join(arena, &.{ d, ".git" }))) return d;
        d = path.dirname(d) orelse return null;
    }
}

/// The branch checked out in the repository around `dir`, without starting
/// git. "HEAD" when there is none.
pub fn gitBranch(arena: Allocator, io: Io, dir: []const u8) Allocator.Error![]const u8 {
    const root = try gitRoot(arena, io, dir) orelse return "HEAD";
    var git_dir: []const u8 = try path.join(arena, &.{ root, ".git" });
    // In a linked worktree `.git` is a file.
    if (util.readFile(arena, io, git_dir, 4096)) |text| {
        const target = util.trimSpace(text);
        if (!std.mem.startsWith(u8, target, "gitdir:")) return "HEAD";
        git_dir = try path.resolve(arena, &.{ root, util.trimSpace(target[7..]) });
    }
    const head = util.readFile(arena, io, try path.join(arena, &.{ git_dir, "HEAD" }), 4096) orelse return "HEAD";
    const prefix = "ref: refs/heads/";
    const line = util.trimSpace(head);
    return if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else "HEAD";
}

/// Names the files that did not fit, at most five of them and 1 KiB.
fn hintOmitted(arena: Allocator, out: *std.ArrayList(u8), omitted: []const []const u8) Allocator.Error!void {
    try out.appendSlice(arena, "\n\nThe automatic instruction limit omitted files. Use Read if you need their contents.");
    var shown: usize = 0;
    var left: usize = 1024;
    for (omitted) |file| {
        if (shown == 5) break;
        const line = try std.fmt.allocPrint(arena, "\n- {s}", .{try json.quote(arena, file)});
        if (line.len > left) continue;
        left -= line.len;
        shown += 1;
        try out.appendSlice(arena, line);
    }
    if (shown < omitted.len) try out.print(arena, "\nAdditional omitted files: {d}.", .{omitted.len - shown});
}

/// Files closer to the root get their share first. Returns the paths of those
/// that got nothing.
fn applyBudget(arena: Allocator, files: []File) Allocator.Error![]const []const u8 {
    var omitted: std.ArrayList([]const u8) = .empty;
    var remaining: usize = project_total_budget;
    for (files) |*f| {
        if (f.tier != .project) continue;
        const body = util.trimSpace(f.body);
        const limit = @min(project_file_budget, remaining);
        if (body.len <= limit) {
            remaining -= body.len;
            continue;
        }
        const kept = std.mem.trimEnd(u8, util.cutUtf8(body, limit), " \t\r\n");
        remaining -= kept.len;
        if (kept.len == 0) {
            try omitted.append(arena, f.path);
            f.body = "";
        } else f.body = try std.fmt.allocPrint(
            arena,
            "{s}\n\nThe instruction file {s} was truncated by the automatic instruction budget. Use Read with offset and limit if you need more.",
            .{ kept, try json.quote(arena, f.path) },
        );
    }
    return omitted.items;
}

const Loader = struct {
    arena: Allocator,
    io: Io,
    warnings: *std.ArrayList([]const u8),

    fn warn(l: Loader, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try l.warnings.append(l.arena, try std.fmt.allocPrint(l.arena, fmt, args));
    }

    /// Loads one file unless it is missing or was loaded under another name.
    fn add(l: Loader, files: *std.ArrayList(File), seen: *std.StringHashMapUnmanaged(void), file: []const u8, tier: Tier) Allocator.Error!void {
        if (!util.exists(l.io, file)) return;
        const real = Io.Dir.cwd().realPathFileAlloc(l.io, file, l.arena) catch file;
        if ((try seen.getOrPut(l.arena, real)).found_existing) return;
        const text = try l.read(file) orelse return;
        const dir = path.dirname(file) orelse "/";
        const root = try gitRoot(l.arena, l.io, dir) orelse dir;
        const expanded = try l.expandImports(text, .{
            .file = file,
            // The user's own file may import from anywhere.
            .root = if (tier == .user) null else root,
            .stack = &.{file},
        });
        try files.append(l.arena, .{ .path = file, .tier = tier, .body = try stripComments(l.arena, expanded) });
    }

    fn read(l: Loader, file: []const u8) Allocator.Error!?[]const u8 {
        const text = Io.Dir.cwd().readFileAlloc(l.io, file, l.arena, .limited(max_file_bytes)) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try l.warn("Skipping instruction file {s}: {s}", .{ file, @errorName(e) });
            return null;
        };
        if (std.unicode.utf8ValidateSlice(text)) return text;
        try l.warn("Skipping instruction file {s}: not valid UTF-8", .{file});
        return null;
    }

    const From = struct {
        file: []const u8,
        /// Imports must stay below this directory.
        root: ?[]const u8,
        /// The files being expanded, outermost first.
        stack: []const []const u8,
    };

    /// Replaces each `@path` with the file's text, wrapped in comments that
    /// `stripComments` removes again.
    fn expandImports(l: Loader, text: []const u8, from: From) Allocator.Error![]const u8 {
        if (from.stack.len > max_import_depth) return text;
        const a = l.arena;
        const code = try codeRegions(a, text);
        const dir = path.dirname(from.file) orelse "/";
        var out: std.ArrayList(u8) = .empty;
        var last: usize = 0;
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, text, i, '@')) |at| {
            if (at > 0 and !isSpace(text[at - 1])) {
                i = at + 1;
                continue;
            }
            var end = at + 1;
            while (end < text.len and !isSpace(text[end])) end += 1;
            i = end;
            const target = text[at + 1 .. end];
            if (!isImportPath(target) or inRegion(code, at)) continue;
            try out.appendSlice(a, text[last..at]);
            last = end;
            const full = try path.resolve(a, &.{ dir, target });
            const url = std.mem.startsWith(u8, target, "file://") or std.mem.startsWith(u8, target, "http://") or std.mem.startsWith(u8, target, "https://");
            const outside = if (from.root) |r| !isBelow(r, full) else false;
            if (url or outside) {
                if (!url) try l.warn("Skipping import of {s} in {s}: outside the project", .{ target, from.file });
                try out.print(a, "<!-- Import blocked: {s} - outside project root -->", .{target});
                continue;
            }
            const again = for (from.stack) |s| {
                if (std.mem.eql(u8, s, full)) break true;
            } else false;
            if (again) {
                try out.print(a, "<!-- File already processed: {s} -->", .{target});
                continue;
            }
            const imported = try l.read(full) orelse {
                try out.print(a, "<!-- Import failed: {s} -->", .{target});
                continue;
            };
            const inner = try l.expandImports(imported, .{
                .file = full,
                .root = from.root,
                .stack = try std.mem.concat(a, []const u8, &.{ from.stack, &.{full} }),
            });
            try out.print(a, "<!-- Imported from: {s} -->\n{s}\n<!-- End of import from: {s} -->", .{ target, inner, target });
        }
        try out.appendSlice(a, text[last..]);
        return out.items;
    }
};

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r';
}

fn isBelow(root: []const u8, file: []const u8) bool {
    if (!std.mem.startsWith(u8, file, root)) return false;
    return file.len == root.len or std.mem.endsWith(u8, root, "/") or file[root.len] == '/';
}

/// Tells file references from mentions such as `@someone`.
fn isImportPath(s: []const u8) bool {
    if (s.len == 0) return false;
    for ([_][]const u8{ "./", "../", "~/" }) |p| if (std.mem.startsWith(u8, s, p)) return true;
    if (s[0] == '/') return s.len > 1;
    if (!std.ascii.isAlphanumeric(s[0]) and std.mem.findScalar(u8, "._-", s[0]) == null) return false;
    return s[0] == '.' or hasExtension(s);
}

/// `.ext` at the end, or before a slash.
fn hasExtension(s: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, s, i, '.')) |dot| {
        var end = dot + 1;
        while (end < s.len and std.ascii.isAlphanumeric(s[end])) end += 1;
        if (end > dot + 1 and (end == s.len or s[end] == '/')) return true;
        i = dot + 1;
    }
    return false;
}

const Region = struct { start: usize, end: usize };

/// Spans between equal runs of backticks.
fn codeRegions(arena: Allocator, text: []const u8) Allocator.Error![]const Region {
    var out: std.ArrayList(Region) = .empty;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, text, i, '`')) |start| {
        var run: usize = 0;
        while (start + run < text.len and text[start + run] == '`') run += 1;
        // A run without a partner may still contain a shorter pair.
        const end: ?usize = while (run > 0) : (run -= 1) {
            if (std.mem.findPos(u8, text, start + run, text[start..][0..run])) |at| break at + run;
        } else null;
        if (end) |e| try out.append(arena, .{ .start = start, .end = e });
        i = end orelse start + 1;
    }
    return out.items;
}

fn inRegion(regions: []const Region, at: usize) bool {
    for (regions) |r| if (at >= r.start and at < r.end) return true;
    return false;
}

/// Removes HTML comments that start a line, with the line breaks after them.
/// Comments inside fenced or indented code and inside a line stay.
fn stripComments(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.find(u8, text, "<!--") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var fence: ?struct { char: u8, len: usize } = null;
    var i: usize = 0;
    while (i < text.len) {
        const line_end = if (std.mem.findScalarPos(u8, text, i, '\n')) |n| n + 1 else text.len;
        const line = text[i..line_end];
        const indent = line.len - std.mem.trimStart(u8, line, " ").len;
        const rest = line[indent..];
        if (indent <= 3) {
            if (rest.len > 0 and (rest[0] == '`' or rest[0] == '~')) {
                var n: usize = 0;
                while (n < rest.len and rest[n] == rest[0]) n += 1;
                if (fence) |f| {
                    if (f.char == rest[0] and n >= f.len and util.trimSpace(rest[n..]).len == 0) fence = null;
                } else if (n >= 3 and (rest[0] == '~' or std.mem.findScalar(u8, rest[n..], '`') == null)) fence = .{ .char = rest[0], .len = n };
            } else if (fence == null and std.mem.startsWith(u8, rest, "<!--")) {
                if (std.mem.findPos(u8, text, i + indent, "-->")) |close| {
                    var end = if (std.mem.findScalarPos(u8, text, close, '\n')) |n| n else text.len;
                    while (end < text.len and text[end] == '\n') end += 1;
                    const residue = try removeSpans(arena, text[i..end]);
                    if (util.trimSpace(residue).len > 0) try out.appendSlice(arena, residue);
                    i = end;
                    continue;
                }
            }
        }
        try out.appendSlice(arena, line);
        i = line_end;
    }
    return out.items;
}

fn removeSpans(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.findPos(u8, s, i, "<!--")) |open| {
        const close = std.mem.findPos(u8, s, open, "-->") orelse break;
        try out.appendSlice(arena, s[i..open]);
        i = close + 3;
    }
    try out.appendSlice(arena, s[i..]);
    return out.items;
}

// ---- tests ------------------------------------------------------------------

const SystemTmp = @import("../test_util.zig").SystemTmp;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: SystemTmp,
    root: []const u8,
    warnings: std.ArrayList([]const u8) = .empty,

    fn init() !Fixture {
        var f: Fixture = .{ .arena = .init(std.testing.allocator), .tmp = try .init(), .root = undefined };
        f.root = try f.arena.allocator().dupe(u8, f.tmp.path());
        return f;
    }
    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.deinit();
    }
    fn write(f: *Fixture, name: []const u8, data: []const u8) !void {
        try util.writeFile(std.testing.io, try path.join(f.arena.allocator(), &.{ f.root, name }), data);
    }
    /// The block with the temporary directory replaced by "$".
    fn collectText(f: *Fixture, cwd: []const u8, user: bool, project: bool) ![]const u8 {
        const a = f.arena.allocator();
        f.warnings = .empty;
        const text = try collect(a, std.testing.io, .{
            .user_root = try path.join(a, &.{ f.root, "home/.qoder" }),
            .cwd = try path.join(a, &.{ f.root, cwd }),
            .user = user,
            .project = project,
            .warnings = &f.warnings,
        }) orelse return "";
        return std.mem.replaceOwned(u8, a, text, f.root, "$");
    }
};

test "instructions: order, labels and sources" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("home/.qoder/AGENTS.md", "user\n");
    try f.write("repo/.git/HEAD", "");
    try f.write("repo/AGENTS.md", "top");
    try f.write("repo/a/b/AGENTS.md", "deep");
    try f.write("repo/AGENTS.local.md", "mine");
    try f.write("AGENTS.md", "outside the repository");
    try std.testing.expectEqualStrings("<system-reminder>\n" ++ header ++
        \\
        \\
        \\Contents of $/home/.qoder/AGENTS.md (user's private global instructions for all projects):
        \\
        \\user
        \\
        \\Contents of $/repo/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\top
        \\
        \\Contents of $/repo/a/b/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\deep
        \\
        \\Contents of $/repo/AGENTS.local.md (user's private project instructions, not checked into the codebase):
        \\
        \\mine
        \\</system-reminder>
        \\
    , try f.collectText("repo/a/b", true, true));
    try std.testing.expect(std.mem.find(u8, try f.collectText("repo", true, false), "top") == null);
    try std.testing.expect(std.mem.find(u8, try f.collectText("repo", false, true), "user\n") == null);
    try std.testing.expectEqualStrings("", try f.collectText("repo", false, false));
    // Without a repository only the working directory counts.
    try std.testing.expect(std.mem.find(u8, try f.collectText("home", false, true), "outside") == null);
}

test "instructions: imports, cycles and boundaries" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("repo/.git/HEAD", "");
    try f.write("secret.md", "secret");
    try f.write("repo/docs/a.md", "A @b.md");
    try f.write("repo/docs/b.md", "B @a.md");
    try f.write("repo/AGENTS.md", "# T\n@docs/a.md\n\n`@docs/b.md` mail@docs/b.md @someone\n@../secret.md\n@missing.md\n");
    const text = try f.collectText("repo", false, true);
    try std.testing.expect(std.mem.find(u8, text, "# T\nA <!-- Imported from: b.md -->\nB <!-- File already processed: a.md -->\n`@docs/b.md` mail@docs/b.md @someone\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "secret") == null);
    try std.testing.expectEqual(2, f.warnings.items.len);
}

test "instructions: import depth is limited" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("AGENTS.md", "@1.md");
    var name: [8]u8 = undefined;
    var body: [16]u8 = undefined;
    for (1..8) |i| try f.write(try std.fmt.bufPrint(&name, "{d}.md", .{i}), try std.fmt.bufPrint(&body, "L{d} @{d}.md", .{ i, i + 1 }));
    const text = try f.collectText("", false, true);
    try std.testing.expect(std.mem.find(u8, text, "L5 @6.md") != null);
    try std.testing.expect(std.mem.find(u8, text, "L6") == null);
}

test "instructions: budgets" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    const big = try a.alloc(u8, 30 * 1024);
    @memset(big, 'x');
    @memcpy(big[project_file_budget - 1 ..][0..2], "é"); // straddles the limit
    try f.write(".git/HEAD", "");
    try f.write("AGENTS.md", big);
    try f.write("sub/AGENTS.md", big);
    const text = try f.collectText("sub", false, true);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.find(u8, text, "x\n\nThe instruction file \"$/AGENTS.md\" was truncated by") != null);
    try std.testing.expect(std.mem.find(u8, text, "The instruction file \"$/sub/AGENTS.md\" was truncated") != null);
    try std.testing.expect(text.len < project_total_budget + 1200);
    try std.testing.expect(std.mem.find(u8, text, "omitted") == null);

    // The budget is used up; the rest is at least named.
    try f.write("sub/a/AGENTS.md", "lost");
    try f.write("sub/a/AGENTS.local.md", "mine");
    const deep = try f.collectText("sub/a", false, true);
    try std.testing.expect(std.mem.find(u8, deep, "lost") == null);
    try std.testing.expect(std.mem.find(u8, deep, "if you need more.\n\nThe automatic instruction limit omitted files. Use Read if you need their contents.\n- \"$/sub/a/AGENTS.md\"\n\nContents of $/sub/a/AGENTS.local.md (") != null);
}

test "instructions: comments and unreadable files" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "a\n<!-- x\ny -->\n\nb", "a\nb" },
        .{ "<!-- x --> tail\nb", " tail\nb" },
        .{ "a <!-- x -->", "a <!-- x -->" },
        .{ "```\n<!-- x -->\n```\n", "```\n<!-- x -->\n```\n" },
        .{ "    <!-- x -->", "    <!-- x -->" },
        // Code within a line does not open a fence.
        .{ "```a``` b\n\n<!-- x -->\nc", "```a``` b\n\nc" },
        .{ "<!-- open", "<!-- open" },
    };
    for (cases) |x| try std.testing.expectEqualStrings(x[1], try stripComments(a, x[0]));
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("AGENTS.md", "\xff\xfe");
    try std.testing.expectEqualStrings("", try f.collectText("", false, true));
    try std.testing.expectEqual(1, f.warnings.items.len);
}
