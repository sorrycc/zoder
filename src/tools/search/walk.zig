//! Finds files the way ripgrep does: ignore files, `--glob` overrides, file
//! types and hidden files, without following links. Directories are read by
//! several threads. Follows the `ignore` crate (precedence in its `dir.rs`).

const std = @import("std");
const glob = @import("../../base/glob.zig");
const json = @import("../../base/json.zig");
const util = @import("../../base/util.zig");
const Cancel = @import("../../runtime/Cancel.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_ignore_bytes = 1 << 20;
const max_workers = 8;
/// More files than this are not listed.
pub const max_files = 2_000_000;
pub const default_timeout_seconds: u32 = 20;
/// Upper bound matching `setTimeout` (~24.8 days) so `seconds * 1000` fits cleanly.
pub const max_timeout_seconds: u32 = 2_147_483;

/// `QODER_CLI_GLOB_TIMEOUT_SECONDS` (positive integer seconds, default 20).
/// Follows QC's `parseInt(val || '', 10) > 0` check: trims leading JS
/// whitespace, accepts an optional `+` sign, reads leading ASCII decimal
/// digits, and falls back to 20 when missing, non-positive, or non-numeric.
pub fn timeoutSeconds(env: *const std.process.Environ.Map) u32 {
    var s = util.trimJsSpace(util.getenv(env, "QODER_CLI_GLOB_TIMEOUT_SECONDS"));
    if (s.len == 0 or s[0] == '-') return default_timeout_seconds;
    if (s[0] == '+') s = s[1..];
    var i: usize = 0;
    var n: u64 = 0;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
        if (n < max_timeout_seconds) {
            n = @min(n * 10 + (s[i] - '0'), max_timeout_seconds);
        }
    }
    if (i == 0 or n == 0) return default_timeout_seconds;
    return @intCast(n);
}

pub const Rule = glob.IgnoreFile.Rule;

pub const Options = struct {
    /// Read `.gitignore` and similar files.
    ignore_files: bool,
    hidden: bool = true,
    /// `--glob` patterns, `!` excludes. The last match wins.
    globs: []const Rule = &.{},
    /// Patterns of the selected file type; null selects every file.
    types: ?[]const []const u8 = null,
    /// `<name>/worktrees` below the root is another agent's checkout.
    config_dir_name: []const u8,
    home: []const u8,
    /// `XDG_CONFIG_HOME`, or "".
    xdg_config: []const u8 = "",
    cancel: *const Cancel,
    /// Monotonic.
    deadline_ms: i64,
};

/// Called on any worker, several at a time. `rel` is relative to the root and
/// stays valid as long as the arena.
pub const Visitor = struct {
    ctx: *anyopaque,
    file: *const fn (*anyopaque, a: Allocator, dir: Io.Dir, name: []const u8, rel: []const u8) Allocator.Error!void,
};

pub const Outcome = enum { complete, timed_out, canceled, too_many };

pub const GlobError = error{ OutOfMemory, InvalidGlob };

/// Parses one `--glob` value. `problem` explains `InvalidGlob` like ripgrep.
pub fn parseGlob(a: Allocator, text: []const u8, problem: *[]const u8) GlobError!?Rule {
    if (globProblem(text)) |why| {
        problem.* = try std.fmt.allocPrint(a, "error parsing glob '{s}': {s}", .{ text, why });
        return error.InvalidGlob;
    }
    const file = try glob.IgnoreFile.parse(a, "", text);
    return if (file.rules.len > 0) file.rules[0] else null;
}

fn globProblem(s: []const u8) ?[]const u8 {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\\' => {
            if (i + 1 == s.len) return "dangling '\\'";
            i += 1;
        },
        '[' => {
            var k = i + 1;
            if (k < s.len and (s[k] == '!' or s[k] == '^')) k += 1;
            if (k < s.len and s[k] == ']') k += 1;
            i = std.mem.findScalarPos(u8, s, @min(k, s.len), ']') orelse return "unclosed character class; missing ']'";
        },
        '{' => depth += 1,
        '}' => {
            if (depth == 0) return "unopened alternate group; missing '{' (maybe escape '}' with '[}]'?)";
            depth -= 1;
        },
        else => {},
    };
    return if (depth > 0) "unclosed alternate group; missing '}' (maybe escape '{' with '[{]'?)" else null;
}

const file_types_text = @embedFile("file_types.json");

/// The patterns of `--type name`, or null when there is no such type.
pub fn typePatterns(a: Allocator, name: []const u8) Allocator.Error!?[]const []const u8 {
    const all = json.parseBorrowedOrNull(a, file_types_text) orelse return null;
    var out: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, name, "all")) {
        for (all.object.values()) |list| for (json.items(list)) |x| try out.append(a, x.string);
        return out.items;
    }
    const list = json.get(all, name) orelse return null;
    for (json.items(list)) |x| try out.append(a, x.string);
    return out.items;
}

// ---- ignore rules -----------------------------------------------------------

/// The ignore files of one directory and, through `parent`, of those above.
const Level = struct {
    parent: ?*const Level,
    /// Absolute, without a slash at the end.
    dir: []const u8,
    /// By precedence: `.rgignore`, `.ignore`, `.gitignore`, `info/exclude`.
    files: [4][]const Rule,
    /// Has `.git`: rules from above do not reach into this repository.
    repository: bool,
};

const names = [_][]const u8{ ".rgignore", ".ignore", ".gitignore" };

fn readRules(a: Allocator, io: Io, dir: Io.Dir, name: []const u8) Allocator.Error![]const Rule {
    const text = dir.readFileAlloc(io, name, a, .limited(max_ignore_bytes)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else &.{};
    return (try glob.IgnoreFile.parse(a, "", text)).rules;
}

fn matches(rule: Rule, sub: []const u8, name: []const u8, is_dir: bool) bool {
    if (rule.dir_only and !is_dir) return false;
    return glob.matchOpts(rule.pattern, if (rule.anchored) sub else name, .{});
}

const Verdict = enum { none, ignore, include };

fn last(rules: []const Rule, sub: []const u8, name: []const u8, is_dir: bool) Verdict {
    var i = rules.len;
    while (i > 0) {
        i -= 1;
        if (matches(rules[i], sub, name, is_dir)) return if (rules[i].negate) .include else .ignore;
    }
    return .none;
}

/// `abs` below `dir`.
fn under(dir: []const u8, abs: []const u8) []const u8 {
    return std.mem.trimStart(u8, abs[dir.len..], "/");
}

// ---- walker -----------------------------------------------------------------

const Walk = struct {
    a: Allocator,
    io: Io,
    root: []const u8,
    o: Options,
    v: Visitor,
    global: []const Rule = &.{},
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    queue: std.ArrayList(Task) = .empty,
    /// Directories queued or being read.
    open: usize = 0,
    files: std.atomic.Value(usize) = .init(0),
    outcome: std.atomic.Value(u8) = .init(@backingInt(Outcome.complete)),

    const Task = struct { rel: []const u8, level: ?*const Level };

    fn stop(w: *Walk, why: Outcome) void {
        _ = w.outcome.cmpxchgStrong(@backingInt(Outcome.complete), @backingInt(why), .acq_rel, .acquire);
    }

    fn stopped(w: *Walk) bool {
        if (w.outcome.load(.acquire) != @backingInt(Outcome.complete)) return true;
        if (w.o.cancel.requested()) w.stop(.canceled) else if (util.monoMs(w.io) >= w.o.deadline_ms) w.stop(.timed_out) else return false;
        return true;
    }

    fn add(w: *Walk, t: Task) Allocator.Error!void {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        try w.queue.append(w.a, t);
        w.open += 1;
        w.ready.signal(w.io);
    }

    fn worker(w: *Walk) void {
        while (true) {
            w.mutex.lockUncancelable(w.io);
            while (w.queue.items.len == 0 and w.open > 0) w.ready.waitUncancelable(w.io, &w.mutex);
            const task = w.queue.pop();
            w.mutex.unlock(w.io);
            const t = task orelse return;
            if (!w.stopped()) w.directory(t) catch w.stop(.too_many);
            w.mutex.lockUncancelable(w.io);
            w.open -= 1;
            if (w.open == 0) w.ready.broadcast(w.io);
            w.mutex.unlock(w.io);
        }
    }

    fn directory(w: *Walk, t: Task) Allocator.Error!void {
        var dir = Io.Dir.cwd().openDir(w.io, if (t.rel.len == 0) w.root else try std.fs.path.join(w.a, &.{ w.root, t.rel }), .{ .iterate = true, .follow_symlinks = t.rel.len == 0 }) catch return;
        defer dir.close(w.io);
        const Entry = struct { name: []const u8, kind: Io.File.Kind };
        var entries: std.ArrayList(Entry) = .empty;
        var own: [3]bool = @splat(false);
        var repository = false;
        var it = dir.iterate();
        while (it.next(w.io) catch null) |e| {
            if (e.name[0] == '.') {
                for (names, &own) |n, *found| if (std.mem.eql(u8, n, e.name)) {
                    found.* = true;
                };
                if (std.mem.eql(u8, e.name, ".git")) repository = true;
            }
            try entries.append(w.a, .{ .name = try w.a.dupe(u8, e.name), .kind = e.kind });
        }

        var level = t.level;
        if (w.o.ignore_files and (repository or own[0] or own[1] or own[2])) {
            const l = try w.a.create(Level);
            l.* = .{ .parent = t.level, .dir = if (t.rel.len == 0) w.root else try std.fs.path.join(w.a, &.{ w.root, t.rel }), .files = @splat(&.{}), .repository = repository };
            for (names, own, l.files[0..3]) |n, found, *out| if (found) {
                out.* = try readRules(w.a, w.io, dir, n);
            };
            if (repository) l.files[3] = try readRules(w.a, w.io, dir, ".git/info/exclude");
            level = l;
        }

        var n: usize = 0;
        for (entries.items) |e| {
            n += 1;
            if (n % 256 == 0 and w.stopped()) return;
            const rel = if (t.rel.len == 0) e.name else try std.fmt.allocPrint(w.a, "{s}/{s}", .{ t.rel, e.name });
            var kind = e.kind;
            if (kind == .unknown) kind = (dir.statFile(w.io, e.name, .{ .follow_symlinks = false }) catch continue).kind;
            const is_dir = kind == .directory;
            if (!is_dir and kind != .file) continue; // ripgrep does not follow links
            if (w.skipped(level, rel, e.name, is_dir)) continue;
            if (is_dir) {
                try w.add(.{ .rel = rel, .level = level });
            } else {
                if (w.files.fetchAdd(1, .monotonic) >= max_files) return w.stop(.too_many);
                try w.v.file(w.v.ctx, w.a, dir, e.name, rel);
            }
        }
    }

    fn skipped(w: *Walk, level: ?*const Level, rel: []const u8, name: []const u8, is_dir: bool) bool {
        if (is_dir and std.mem.eql(u8, name, "worktrees")) {
            const parent = std.fs.path.dirname(rel) orelse std.fs.path.basename(w.root);
            if (std.mem.eql(u8, std.fs.path.basename(parent), w.o.config_dir_name)) return true;
        }
        // Overrides win over everything, in both directions.
        if (w.o.globs.len > 0) switch (last(w.o.globs, rel, name, is_dir)) {
            .ignore => return false, // a plain `--glob` selects
            .include => return true, // `!` excludes
            .none => if (!is_dir) for (w.o.globs) |g| if (!g.negate) return true,
        };
        var included = false;
        if (w.o.ignore_files) switch (w.ignoredBy(level, rel, name, is_dir)) {
            .ignore => return true,
            .include => included = true,
            .none => {},
        };
        if (!is_dir) if (w.o.types) |patterns| {
            for (patterns) |p| {
                if (glob.match(p, name)) break;
            } else return true;
            included = true;
        };
        return !w.o.hidden and !included and name[0] == '.';
    }

    /// Kinds of files by precedence, and for each the closest directory first.
    fn ignoredBy(w: *Walk, level: ?*const Level, rel: []const u8, name: []const u8, is_dir: bool) Verdict {
        var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
        const abs = std.fmt.bufPrint(&buf, "{s}/{s}", .{ if (w.root.len == 1) "" else w.root, rel }) catch return .none;
        const in_repository = blk: {
            var l = level;
            while (l) |x| : (l = x.parent) if (x.repository) break :blk true;
            break :blk false;
        };
        for (0..4) |kind| {
            const git_only = kind >= 2;
            if (git_only and !in_repository) continue;
            var l = level;
            while (l) |x| : (l = x.parent) {
                if (x.files[kind].len > 0) {
                    const v = last(x.files[kind], under(x.dir, abs), name, is_dir);
                    if (v != .none) return v;
                }
                if (git_only and x.repository) break;
            }
        }
        return if (in_repository) last(w.global, rel, name, is_dir) else .none;
    }

    /// Ignore files above the root also apply.
    fn above(w: *Walk) Allocator.Error!?*const Level {
        var dirs: std.ArrayList([]const u8) = .empty;
        var d = std.fs.path.dirname(w.root);
        while (d) |x| : (d = std.fs.path.dirname(x)) try dirs.append(w.a, x);
        var level: ?*const Level = null;
        var i = dirs.items.len;
        while (i > 0) {
            i -= 1;
            var dir = Io.Dir.cwd().openDir(w.io, dirs.items[i], .{}) catch continue;
            defer dir.close(w.io);
            const l = try w.a.create(Level);
            l.* = .{ .parent = level, .dir = if (dirs.items[i].len == 1) "" else dirs.items[i], .files = @splat(&.{}), .repository = false };
            if (dir.access(w.io, ".git", .{})) |_| {
                l.repository = true;
            } else |_| {}
            for (names, l.files[0..3]) |n, *out| out.* = try readRules(w.a, w.io, dir, n);
            if (l.repository) l.files[3] = try readRules(w.a, w.io, dir, ".git/info/exclude");
            level = l;
        }
        return level;
    }

    /// `core.excludesFile`, or git's default place for it.
    fn globalRules(w: *Walk) Allocator.Error![]const Rule {
        var file: []const u8 = if (w.o.xdg_config.len > 0)
            try std.fs.path.join(w.a, &.{ w.o.xdg_config, "git/ignore" })
        else
            try std.fs.path.join(w.a, &.{ w.o.home, ".config/git/ignore" });
        if (util.readFile(w.a, w.io, try std.fs.path.join(w.a, &.{ w.o.home, ".gitconfig" }), max_ignore_bytes)) |text| {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const eq = std.mem.findScalar(u8, line, '=') orelse continue;
                if (!std.ascii.eqlIgnoreCase(util.trimSpace(line[0..eq]), "excludesfile")) continue;
                const value = std.mem.trim(u8, line[eq + 1 ..], " \t\r\"");
                file = if (std.mem.startsWith(u8, value, "~/")) try std.fs.path.join(w.a, &.{ w.o.home, value[2..] }) else value;
            }
        }
        return readRules(w.a, w.io, Io.Dir.cwd(), file);
    }
};

/// Visits every selected file below `root`, an absolute directory. `a` must be
/// an arena (thread-safe) that outlives the results.
pub fn walk(a: Allocator, io: Io, root: []const u8, o: Options, v: Visitor) Allocator.Error!Outcome {
    var w: Walk = .{ .a = a, .io = io, .root = root, .o = o, .v = v };
    var level: ?*const Level = null;
    if (o.ignore_files) {
        w.global = try w.globalRules();
        level = try w.above();
    }
    try w.add(.{ .rel = "", .level = level });
    var group: Io.Group = .init;
    const extra = @min(max_workers, std.Thread.getCpuCount() catch 2) -| 1;
    for (0..extra) |_| group.concurrent(io, Walk.worker, .{&w}) catch break;
    w.worker();
    group.await(io) catch {};
    return @fromBackingInt(@intCast(w.outcome.load(.acquire)));
}

// ---- tests ------------------------------------------------------------------

const Collect = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    list: std.ArrayList([]const u8) = .empty,

    fn file(ctx: *anyopaque, a: Allocator, _: Io.Dir, _: []const u8, rel: []const u8) Allocator.Error!void {
        const c: *Collect = @ptrCast(@alignCast(ctx));
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        try c.list.append(a, rel);
    }
};

test "search walk: ignore files, overrides and types" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = try @import("../../test_util.zig").SystemTmp.init();
    defer tmp.deinit();
    const files = [_][2][]const u8{
        .{ "a.ts", "" },                  .{ "b.md", "" },             .{ ".hid", "" },            .{ "ig/x", "" },
        .{ "sub/c.ts", "" },              .{ "sub/keep.log", "" },     .{ "sub/z.log", "" },       .{ "sub/.gitignore", "!keep.log\n" },
        .{ ".gitignore", "ig\n*.log\n" }, .{ "by.rg", "" },            .{ ".rgignore", "*.rg\n" }, .{ ".qoder/worktrees/w/a.ts", "" },
        .{ ".qoder/x.ts", "" },           .{ "nested/.git/HEAD", "" }, .{ "nested/n.log", "" },
    };
    for (files) |f| {
        if (std.fs.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    const run = struct {
        fn run(al: Allocator, root: []const u8, globs: []const []const u8, types: ?[]const u8, ignore: bool) ![]const u8 {
            var c: Collect = .{ .io = std.testing.io };
            const cancel: Cancel = .{};
            var rules: std.ArrayList(Rule) = .empty;
            var why: []const u8 = "";
            for (globs) |g| try rules.append(al, (try parseGlob(al, g, &why)).?);
            const out = try walk(al, std.testing.io, root, .{
                .ignore_files = ignore,
                .globs = rules.items,
                .types = if (types) |t| try typePatterns(al, t) else null,
                .config_dir_name = ".qoder",
                .home = "/none",
                .cancel = &cancel,
                .deadline_ms = std.math.maxInt(i64),
            }, .{ .ctx = &c, .file = Collect.file });
            try std.testing.expectEqual(Outcome.complete, out);
            std.mem.sort([]const u8, c.list.items, {}, util.lessThan);
            return std.mem.join(al, " ", c.list.items);
        }
    }.run;
    const vcs = [_][]const u8{"!.git"};
    // Without a repository .gitignore does not count.
    try std.testing.expectEqualStrings(".gitignore .hid .qoder/x.ts .rgignore a.ts b.md ig/x nested/n.log sub/.gitignore sub/c.ts sub/keep.log sub/z.log", try run(a, tmp.path(), &vcs, null, true));
    try tmp.dir.createDirPath(io, ".git/info");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/info/exclude", .data = "b.md\n" });
    try std.testing.expectEqualStrings(".gitignore .hid .qoder/x.ts .rgignore a.ts nested/n.log sub/.gitignore sub/c.ts sub/keep.log", try run(a, tmp.path(), &vcs, null, true));
    try std.testing.expectEqualStrings(".qoder/x.ts a.ts sub/c.ts", try run(a, tmp.path(), &vcs, "ts", true));
    // An override also selects ignored files, but not inside ignored directories.
    try std.testing.expectEqualStrings("nested/n.log sub/keep.log sub/z.log", try run(a, tmp.path(), &.{ "*.log", "!.git" }, null, true));
    try std.testing.expectEqualStrings(".qoder/x.ts a.ts", try run(a, tmp.path(), &.{ "*.{ts,md}", "!.git", "!sub/**", "!b.md" }, null, true));
    try std.testing.expectEqualStrings("sub/c.ts", try run(a, tmp.path(), &.{"sub/*.ts"}, null, false));
    // The rules of the parent directories apply below a subdirectory.
    const sub = try std.fs.path.join(a, &.{ tmp.path(), "sub" });
    try std.testing.expectEqualStrings(".gitignore c.ts keep.log", try run(a, sub, &vcs, null, true));
    // Inside a worktree everything is visible.
    const worktree = try std.fs.path.join(a, &.{ tmp.path(), ".qoder/worktrees/w" });
    try std.testing.expectEqualStrings("a.ts", try run(a, worktree, &vcs, null, true));
}

test "search walk: invalid globs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var why: []const u8 = "";
    try std.testing.expectError(error.InvalidGlob, parseGlob(arena.allocator(), "[", &why));
    try std.testing.expectEqualStrings("error parsing glob '[': unclosed character class; missing ']'", why);
    for ([_][]const u8{ "{a", "a}", "a\\" }) |s| try std.testing.expectError(error.InvalidGlob, parseGlob(arena.allocator(), s, &why));
    for ([_][]const u8{ "[]a]", "{a,b}", "\\{", "**/x" }) |s| try std.testing.expect(try parseGlob(arena.allocator(), s, &why) != null);
}

test "search walk: QODER_CLI_GLOB_TIMEOUT_SECONDS parsing" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(u32, 20), timeoutSeconds(&env));
    const good = [_]struct { []const u8, u32 }{
        .{ " 45 ", 45 },
        .{ "1", 1 },
        .{ "30s", 30 },
        .{ " 30s ", 30 },
        .{ "\u{00A0}30s", 30 },
        .{ "\u{3000}+30.9", 30 },
        .{ "+45", 45 },
        .{ "12.9", 12 },
        .{ "08", 8 },
        .{ "99999999", max_timeout_seconds },
        .{ "999999999999", max_timeout_seconds },
        .{ "999999999999s", max_timeout_seconds },
    };
    for (good) |tc| {
        try env.put("QODER_CLI_GLOB_TIMEOUT_SECONDS", tc[0]);
        try std.testing.expectEqual(tc[1], timeoutSeconds(&env));
    }
    for ([_][]const u8{ "", "   ", "\u{00A0}", "0", "+0", "-0", "-5", "-5s", "+", "-", "0x10", "abc" }) |bad| {
        try env.put("QODER_CLI_GLOB_TIMEOUT_SECONDS", bad);
        try std.testing.expectEqual(@as(u32, 20), timeoutSeconds(&env));
    }
}
