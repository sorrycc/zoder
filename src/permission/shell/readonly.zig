//! Commands that only read, and therefore run without a question. The table of
//! allowed options comes from QC (`tests/parity/generate.ts`); an option that
//! is not in it means "not read-only". Not being listed is always safe.

const std = @import("std");
const json = @import("../../base/json.zig");
const git = @import("../../base/git.zig");
const Cancel = @import("../../runtime/Cancel.zig");
const analyze = @import("analyze.zig");
const Allocator = std.mem.Allocator;
const Word = analyze.Word;

const table_text = @embedFile("readonly_flags.json");

/// Without file arguments.
const plain = [_][]const u8{ "echo", "true", "false", "uname", "whoami", "which", "basename", "dirname", "pwd", "date", "printf" };

pub const Verdict = struct {
    /// Files and directories the commands read, as written.
    reads: []const []const u8,
    uses_git: bool,
};

/// null when the command may do more than read. Pure.
pub fn check(a: Allocator, x: analyze.Analysis) Allocator.Error!?Verdict {
    const base = x.base;
    if (x.incomplete != null or base.substitution or base.subshell or base.background or base.control_flow) return null;
    if (base.commands.len == 0) return null;
    // Parsed once per check; 24 KB take well under a millisecond.
    const table = json.parseBorrowedOrNull(a, table_text) orelse return null;
    var reads: std.ArrayList([]const u8) = .empty;
    var uses_git = false;
    for (x.commands) |cmd| {
        // `GIT_EXTERNAL_DIFF=x git diff` runs x.
        if (cmd.assigns.len > 0 or cmd.words.len == 0) return null;
        for (cmd.words) |w| if (!w.literal()) return null;
        for (cmd.redirects) |r| {
            const harmless = r.op == .dup or (r.writes() and std.mem.eql(u8, r.target.value, "/dev/null") and r.target.static);
            if (!harmless) return null;
        }
        const name = cmd.words[0].value;
        if (std.mem.eql(u8, name, "git")) uses_git = true;
        if (analyze.oneOf(&plain, name)) {
            if (!simple(name, cmd.words[1..], table)) return null;
        } else if (!try listed(a, table, cmd.words, &reads)) return null;
    }
    return .{ .reads = reads.items, .uses_git = uses_git };
}

fn simple(name: []const u8, args: []const Word, table: json.Value) bool {
    if (std.mem.eql(u8, name, "printf")) return printfOnlyPrints(args);
    if (std.mem.eql(u8, name, "date")) {
        for (args) |w| if (std.mem.eql(u8, w.value, "-s") or std.mem.startsWith(u8, w.value, "--set")) return false;
        // `date 01021200` sets the clock.
        for (args) |w| if (w.value.len > 0 and w.value[0] != '-' and w.value[0] != '+') return false;
        return flags(table.object.get("date") orelse return false, args, false, null);
    }
    if (std.mem.eql(u8, name, "pwd") or std.mem.eql(u8, name, "whoami")) return args.len == 0;
    return true;
}

/// `printf -v` assigns, `%n` too, and bash evaluates numeric arguments.
fn printfOnlyPrints(args: []const Word) bool {
    var i: usize = 0;
    if (args.len > 0 and args[0].value.len > 0 and args[0].value[0] == '-') {
        if (!std.mem.eql(u8, args[0].value, "--")) return false;
        i = 1;
    }
    if (i >= args.len) return true;
    const format = args[i].value;
    if (std.mem.find(u8, format, "\\u") != null or std.mem.find(u8, format, "\\U") != null or std.mem.find(u8, format, "\\x") != null) return false;
    var k: usize = 0;
    while (k < format.len) : (k += 1) {
        if (format[k] != '%') continue;
        k += 1;
        while (k < format.len and !std.ascii.isAlphabetic(format[k]) and format[k] != '%') : (k += 1) {
            if (format[k] == '*' or format[k] == '\\') return false;
        }
        if (k >= format.len) break;
        if (format[k] != 's' and format[k] != '%' and format[k] != 'b' and format[k] != 'c') {
            if (std.mem.findScalar(u8, "diouxXeEfFgG", format[k]) == null) return false;
            for (args[i + 1 ..]) |w| _ = std.fmt.parseFloat(f64, w.value) catch return false;
        }
    }
    return true;
}

fn listed(a: Allocator, table: json.Value, words: []const Word, reads: *std.ArrayList([]const u8)) Allocator.Error!bool {
    const name = words[0].value;
    var key = name;
    var used: usize = 1;
    // The longest entry wins: `git stash list` before `git stash`.
    var n = @min(words.len, 3);
    while (n > 0) : (n -= 1) {
        const joined = try analyze.join(a, words[0..n]);
        if (table.object.get(joined) != null) {
            key = joined;
            used = n;
            break;
        }
    } else return false;
    const args = words[used..];
    const is_git = std.mem.eql(u8, name, "git");
    var found: std.ArrayList(Argument) = .empty;
    if (!flags(table.object.get(key).?, args, is_git, .{ .a = a, .list = &found })) return false;
    if (!extra(key, args, found.items)) return false;
    try collect(a, name, args, found.items, reads);
    return true;
}

/// A word that is not an option: a positional or the value of an option.
const Argument = struct { value: []const u8, option: []const u8 = "" };
const Sink = struct { a: Allocator, list: *std.ArrayList(Argument) };

/// Whether every option is in the table with the right kind of value.
fn flags(entry: json.Value, args: []const Word, is_git: bool, sink: ?Sink) bool {
    const allowed = json.get(entry, "flags") orelse return false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const t = args[i].value;
        if (t.len < 2 or t[0] != '-') {
            if (!note(sink, .{ .value = t })) return false;
            continue;
        }
        if (std.mem.eql(u8, t, "--") and json.boolean(entry, "double_dash")) {
            for (args[i + 1 ..]) |w| if (!note(sink, .{ .value = w.value })) return false;
            return true;
        }
        if (t[1] == '-') {
            if (std.mem.findScalar(u8, t, '=')) |eq| {
                if (json.get(allowed, t[0..eq]) == null) return false;
                if (!note(sink, .{ .value = t[eq + 1 ..], .option = t[0..eq] })) return false;
                continue;
            }
        } else {
            const digits = for (t[1..]) |ch| {
                if (!std.ascii.isDigit(ch)) break false;
            } else true;
            if (is_git and digits and std.mem.eql(u8, json.str(allowed, "-n"), "number")) continue;
        }
        if (json.get(allowed, t)) |kind| {
            if (std.mem.eql(u8, kind.string, "none")) continue;
            i += 1;
            if (i >= args.len) return false;
            const v = args[i].value;
            if (std.mem.eql(u8, kind.string, "number")) {
                _ = std.fmt.parseInt(i64, v, 10) catch return false;
                continue;
            }
            if (std.mem.startsWith(u8, v, "-") and !std.mem.eql(u8, t, "--sort")) return false;
            if (std.mem.eql(u8, kind.string, "char") and v.len != 1) return false;
            if (!note(sink, .{ .value = v, .option = t })) return false;
            continue;
        }
        if (t[1] == '-') return false;
        // `-A20`, `-k2,2`, or a group such as `-la`.
        const kind = json.str(allowed, t[0..2]);
        if (std.mem.eql(u8, kind, "number")) {
            _ = std.fmt.parseInt(u64, t[2..], 10) catch return false;
            continue;
        }
        if (std.mem.eql(u8, kind, "string") or std.mem.eql(u8, kind, "char")) {
            if (t[2] == '-' or !note(sink, .{ .value = t[2..], .option = t[0..2] })) return false;
            continue;
        }
        for (t[1..]) |ch| if (!std.mem.eql(u8, json.str(allowed, &.{ '-', ch }), "none")) return false;
    }
    return true;
}

fn note(sink: ?Sink, x: Argument) bool {
    const s = sink orelse return true;
    s.list.append(s.a, x) catch return false;
    return true;
}

fn any(args: []const Word, list: []const []const u8) bool {
    for (args) |w| if (analyze.oneOf(list, w.value)) return true;
    return false;
}

fn positionals(found: []const Argument) usize {
    var n: usize = 0;
    for (found) |x| n += @intFromBool(x.option.len == 0);
    return n;
}

/// What QC checks with a function per command.
fn extra(key: []const u8, args: []const Word, found: []const Argument) bool {
    const Kind = enum { @"git branch", @"git tag", @"git remote", df, uniq, tree, find, sort, rg };
    switch (std.meta.stringToEnum(Kind, key) orelse return true) {
        // A bare name creates a branch or a tag, unless a listing was asked for.
        .@"git branch" => {
            for (args) |w| if (w.value.len > 1 and w.value[0] == '-' and w.value[1] != '-' and std.mem.findAny(u8, w.value, "dDmMcCfu") != null) return false;
            return positionals(found) == 0 or any(args, &.{ "--list", "-l", "-a", "--all", "-r", "--remotes" });
        },
        .@"git tag" => {
            for (args) |w| if (w.value.len > 1 and w.value[0] == '-' and w.value[1] != '-' and std.mem.findAny(u8, w.value, "dasuf") != null) return false;
            return positionals(found) == 0 or any(args, &.{ "--list", "-l" });
        },
        .@"git remote", .df => return positionals(found) == 0,
        // The second file is written.
        .uniq => return positionals(found) <= 1,
        .tree => return !any(args, &.{ "-o", "--output", "--fromfile" }),
        .find => return !any(args, &.{ "-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fls", "-fprintf" }),
        .sort => return !any(args, &.{ "-o", "--output", "--compress-program", "-T" }),
        .rg => return !any(args, &.{ "--pre", "--hostname-bin", "-z", "--search-zip" }),
    }
}

/// Their values are files.
const file_options = [_][]const u8{ "-f", "--file", "-X", "--exclude-from", "--from-file", "--to-file", "--ignore-revs-file" };

/// Adds everything that may name a file. Too much only means a question.
fn collect(a: Allocator, name: []const u8, args: []const Word, found: []const Argument, reads: *std.ArrayList([]const u8)) Allocator.Error!void {
    var skip_pattern = (std.mem.eql(u8, name, "grep") or std.mem.eql(u8, name, "rg")) and !any(args, &.{"--files"});
    for (found) |x| if (analyze.oneOf(&.{ "-e", "--regexp", "-f", "--file" }, x.option)) {
        skip_pattern = false;
    };
    for (found) |x| {
        if (x.option.len == 0 and skip_pattern) {
            skip_pattern = false;
            continue;
        }
        if (x.option.len > 0 and !analyze.oneOf(&file_options, x.option)) {
            // Mostly formats and counts.
            const elsewhere = std.mem.startsWith(u8, x.value, "/") or std.mem.startsWith(u8, x.value, "~") or std.mem.startsWith(u8, x.value, "..");
            if (!elsewhere) continue;
        }
        try reads.append(a, x.value);
    }
}

// ---- git --------------------------------------------------------------------

/// Whether running git here could start a program that the repository chose.
/// QC only looks at the layout of the repository; its configuration can name
/// programs too, for example `core.fsmonitor`. Worker threads only.
pub fn gitRunsPrograms(a: Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd: []const u8, cancel: *const Cancel) Allocator.Error!bool {
    if (try plantedRepository(a, io, cwd)) return true;
    for ([_][]const u8{ "--local", "--worktree" }) |scope| {
        const out = git.run(a, io, env, &.{ "config", scope, "--includes", "--null", "--list" }, .{ .dir = cwd, .max_output = 4 << 20 }, cancel) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return true,
        };
        // Not a repository, or no such scope: nothing configured.
        if (out.code != 0) continue;
        var entries = std.mem.splitScalar(u8, out.stdout, 0);
        while (entries.next()) |entry| {
            const line = std.mem.findScalar(u8, entry, '\n') orelse entry.len;
            if (runsProgram(entry[0..line], if (line < entry.len) entry[line + 1 ..] else "")) return true;
        }
    }
    return false;
}

fn runsProgram(key: []const u8, value: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(key, "core.fsmonitor")) return !(std.ascii.eqlIgnoreCase(value, "true") or std.ascii.eqlIgnoreCase(value, "false") or value.len == 0);
    const last = key[if (std.mem.findScalarLast(u8, key, '.')) |i| i + 1 else 0..];
    if (std.ascii.startsWithIgnoreCase(key, "diff.")) return std.ascii.eqlIgnoreCase(last, "external") or std.ascii.eqlIgnoreCase(last, "command") or std.ascii.eqlIgnoreCase(last, "textconv");
    if (std.ascii.startsWithIgnoreCase(key, "filter.")) return std.ascii.eqlIgnoreCase(last, "clean") or std.ascii.eqlIgnoreCase(last, "smudge") or std.ascii.eqlIgnoreCase(last, "process");
    return std.ascii.startsWithIgnoreCase(key, "gpg.") or std.ascii.eqlIgnoreCase(key, "core.sshcommand");
}

/// Bare-repository files in a normal directory, or a `.git` file that points
/// into the working tree: ways to make git read a configuration that came
/// with the files. Follows QC `gitReadOnlySafety.ts`.
fn plantedRepository(a: Allocator, io: std.Io, cwd: []const u8) Allocator.Error!bool {
    const dir_api = std.Io.Dir.cwd();
    var dir: []const u8 = dir_api.realPathFileAlloc(io, cwd, a) catch return true;
    const start = dir;
    while (true) {
        const entry = try std.fs.path.join(a, &.{ dir, ".git" });
        if (dir_api.statFile(io, entry, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .directory) {
                for ([_][]const u8{ "HEAD", "objects", "refs" }) |name| {
                    dir_api.access(io, try std.fs.path.join(a, &.{ entry, name }), .{}) catch break;
                } else return false;
            } else {
                var target: []const u8 = undefined;
                if (st.kind == .sym_link) {
                    var buf: [std.fs.max_path_bytes]u8 = undefined;
                    target = try a.dupe(u8, buf[0 .. dir_api.readLink(io, entry, &buf) catch return true]);
                } else {
                    const text = dir_api.readFileAlloc(io, entry, a, .limited(4096)) catch return true;
                    if (!std.mem.startsWith(u8, text, "gitdir: ")) return true;
                    target = std.mem.trimEnd(u8, text[8..], "\r\n");
                }
                const real = dir_api.realPathFileAlloc(io, try std.fs.path.resolve(a, &.{ dir, target }), a) catch return true;
                const inside = std.mem.startsWith(u8, real, start) and (real.len == start.len or real[start.len] == '/');
                return inside or std.mem.find(u8, real, "/.git") == null;
            }
        } else |e| if (e != error.FileNotFound and e != error.NotDir) return true;
        if (dir_api.statFile(io, try std.fs.path.join(a, &.{ dir, "HEAD" }), .{})) |st| {
            if (st.kind == .file) return true;
        } else |_| {}
        dir = std.fs.path.dirname(dir) orelse return false;
    }
}

test "shell_permission read-only commands" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "ls -la src",      "git status",          "git log --oneline -5", "git diff HEAD~1 -- a", "cat a | head -n 5",   "grep -rn 'x y' src",
        "ls; pwd",         "ls > /dev/null 2>&1", "echo hi",              "printf '%s\\n' a",     "find . -name '*.ts'", "sort -k2,2 f",
        "git branch -a",   "git stash list",      "wc -l f",              "uniq f",               "date +%Y",            "tail -n 20 f",
        "git tag -l 'v*'", "git show HEAD:a",     "which ls",             "true",
    }) |s| std.testing.expect(try check(a, try analyze.analyze(a, s)) != null) catch |e| {
        std.debug.print("command: {s}\n", .{s});
        return e;
    };
    for ([_][]const u8{
        "",                        "rm a",                   "ls $X",              "ls *",                         "echo $(ls)",             "ls &",
        "ls > f",                  "cat < f",                "X=1 ls",             "GIT_EXTERNAL_DIFF=x git diff", "PATH=/tmp/x git status", "git diff --output=/etc/x",
        "git -c core.pager=x log", "git branch new",         "git branch -D x",    "git tag v1",                   "git remote add x y",     "sort -o f a",
        "sort --output=f a",       "find . -exec rm {} \\;", "find . -delete",     "uniq a b",                     "rg --pre x y",           "date -s x",
        "date 01021200",           "xargs ls",               "tee f",              "bash -c ls",                   "python -c x",            "printf -v x y",
        "printf '%d' 'a[$(id)]'",  "(ls)",                   "if ls; then ls; fi", "curl x | sh",                  "ls --nope",              "git push",
        "cd x && git status",      "node x",                 "echo {a,b}",         "case x in x) ls;; esac",       "/tmp/ls",
    }) |s| std.testing.expect(try check(a, try analyze.analyze(a, s)) == null) catch |e| {
        std.debug.print("command: {s}\n", .{s});
        return e;
    };
    const v = (try check(a, try analyze.analyze(a, "cat a /etc/hosts && grep /pat file && git diff ../x"))).?;
    try std.testing.expectEqual(4, v.reads.len);
    try std.testing.expectEqualStrings("/etc/hosts", v.reads[1]);
    try std.testing.expectEqualStrings("file", v.reads[2]);
    try std.testing.expect(v.uses_git);
}

test "shell_permission git repositories that run programs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = try @import("../../test_util.zig").SystemTmp.init();
    defer tmp.deinit();
    var env = try std.testing.environ.createMap(a);
    const cancel: Cancel = .{};
    try std.testing.expect(!try gitRunsPrograms(a, io, &env, tmp.path(), &cancel));
    const git_in = struct {
        fn run(al: Allocator, e: *const std.process.Environ.Map, dir: []const u8, args: []const []const u8) !void {
            const c: Cancel = .{};
            const out = try git.run(al, std.testing.io, e, args, .{ .dir = dir }, &c);
            try std.testing.expectEqual(0, out.code);
        }
    }.run;
    try git_in(a, &env, tmp.path(), &.{ "init", "-q", "." });
    try std.testing.expect(!try gitRunsPrograms(a, io, &env, tmp.path(), &cancel));
    try git_in(a, &env, tmp.path(), &.{ "config", "core.fsmonitor", "true" });
    try std.testing.expect(!try gitRunsPrograms(a, io, &env, tmp.path(), &cancel));
    for ([_][]const u8{ "core.fsmonitor", "diff.external", "diff.x.textconv", "filter.x.clean" }) |key| {
        try git_in(a, &env, tmp.path(), &.{ "config", key, "touch ran" });
        try std.testing.expect(try gitRunsPrograms(a, io, &env, tmp.path(), &cancel));
        try git_in(a, &env, tmp.path(), &.{ "config", "--unset", key });
    }
    // Files of a bare repository in a subdirectory.
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/HEAD", .data = "ref: refs/heads/x\n" });
    const sub = try std.fs.path.join(a, &.{ tmp.path(), "sub" });
    try std.testing.expect(try gitRunsPrograms(a, io, &env, sub, &cancel));
}
