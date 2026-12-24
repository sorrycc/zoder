//! Removals that would be a catastrophe: the file system root, the home
//! directory, the workspace, or a target nobody can know in advance. Every
//! mode asks about them. Follows QC `dangerousRemoval.ts`.

const std = @import("std");
const analyze = @import("analyze.zig");
const parse = @import("parse.zig");
const paths = @import("../paths.zig");
const Allocator = std.mem.Allocator;

const max_substitutions = 64;

pub const Context = struct {
    io: std.Io,
    cwd: []const u8,
    home: []const u8,
    /// Neither these nor their parents may disappear.
    workspace: []const []const u8,
};

/// Why the command needs a person, or null.
pub fn check(a: Allocator, x: analyze.Analysis, ctx: Context) Allocator.Error!?[]const u8 {
    var changes_directory = false;
    var removes = false;
    for (x.execs) |e| {
        if (analyze.oneOf(&.{ "cd", "pushd", "popd" }, e.name)) changes_directory = true;
        if (analyze.oneOf(&.{ "rm", "rmdir" }, e.name)) removes = true;
    }
    if (!removes) return null;
    var count: usize = 0;
    for (x.commands) |cmd| for (cmd.words) |w| {
        count += std.mem.count(u8, w.value, parse.substitution);
    };
    if (count > max_substitutions) return try std.fmt.allocPrint(a, "This command contains {d} command substitutions — too many to analyze for catastrophic removals. This requires explicit approval and cannot be auto-allowed by permission rules.", .{count});
    for (x.execs) |e| {
        if (!analyze.oneOf(&.{ "rm", "rmdir" }, e.name)) continue;
        // `cd / && rm -rf usr` removes /usr.
        var here = ctx;
        here.cwd = (try analyze.directory(a, x, e.command, ctx.cwd, ctx.home)).path;
        if (try judge(a, e, here, changes_directory)) |why| return why;
    }
    return null;
}

fn detected(a: Allocator, name: []const u8, shown: []const u8, why: []const u8) Allocator.Error!?[]const u8 {
    return try std.fmt.allocPrint(a, "Dangerous {s} operation detected: '{s}'\n\n{s} This requires explicit approval and cannot be auto-allowed by permission rules.", .{ name, shown, why });
}

const unresolvable = "This command's removal target cannot be statically resolved to a directory.";

fn judge(a: Allocator, e: analyze.Exec, ctx: Context, changes_directory: bool) Allocator.Error!?[]const u8 {
    var parents = false;
    if (std.mem.eql(u8, e.name, "rmdir")) for (e.args()) |w| {
        if (std.mem.eql(u8, w.value, "--parents") or (w.value.len > 1 and w.value[0] == '-' and w.value[1] != '-' and std.mem.findScalar(u8, w.value, 'p') != null)) parents = true;
    };
    var targets = false;
    for (e.args()) |w| {
        if (!targets) {
            if (std.mem.eql(u8, w.value, "--")) {
                targets = true;
                continue;
            }
            if (w.value.len > 1 and w.value[0] == '-') continue;
            targets = true;
        }
        if (w.value.len == 0) continue;
        if (try target(a, e.name, w, ctx, changes_directory, parents)) |why| return why;
    }
    return null;
}

fn without(a: Allocator, s: []const u8, by: [3][]const u8) Allocator.Error![]const u8 {
    var out = s;
    for ([_][]const u8{ parse.variable, parse.positional, parse.substitution }, by) |marker, x| out = try std.mem.replaceOwned(u8, a, out, marker, x);
    return out;
}

fn target(a: Allocator, name: []const u8, w: analyze.Word, ctx: Context, changes_directory: bool, parents: bool) Allocator.Error!?[]const u8 {
    const shown = try without(a, w.value, .{ "$VAR", "$N", "$(...)" });
    if (std.mem.find(u8, w.value, parse.substitution) != null) return detected(a, name, shown, unresolvable);
    if (w.brace) return detected(a, name, shown, unresolvable);

    // With every variable empty, is it the root? `$X/*` is `/*` then.
    if (std.mem.find(u8, w.value, parse.variable) != null) {
        const emptied = try without(a, w.value, .{ "", "", "" });
        if (emptied.len > 0) {
            const base = (try stripGlobs(a, emptied, ctx)).base;
            if (std.mem.eql(u8, base, "/")) return detected(a, name, shown, "This target is a shell variable expansion that points at the filesystem root when the variable is unset or empty — e.g. `rm -rf $UNSET/*` becomes `rm -rf /*`.");
        }
    }

    // Otherwise a variable is some name, and the literal part decides.
    const text = try without(a, w.value, .{ "__var__", "__positional__", "" });
    if (text[0] == '~' and text.len > 1 and text[1] != '/') return detected(a, name, shown, unresolvable);
    const absolute = text[0] == '/' or text[0] == '~';
    const stripped = try stripGlobs(a, text, ctx);
    if (stripped.levels > 0) {
        if (changes_directory and !absolute) return detected(a, name, shown, "This command changes directories before the removal, so the relative glob target cannot be statically resolved.");
        if (parents or std.mem.endsWith(u8, text, "*/") or (!absolute and hasDotDot(text))) return detected(a, name, shown, unresolvable);
    }
    var wild: usize = 0;
    var segments = std.mem.tokenizeScalar(u8, stripped.base, '/');
    while (segments.next()) |s| wild += @intFromBool(std.mem.findAny(u8, s, "*?[") != null);
    if (wild == 0) {
        const facts = try paths.resolve(a, ctx.io, stripped.base);
        for ([_]?[]const u8{ facts.lexical, facts.real }) |candidate| {
            var p = candidate orelse continue;
            while (true) {
                if (critical(p, ctx.home)) return detected(a, name, shown, "This command would remove a critical system directory.");
                for (ctx.workspace) |dir| if (paths.below(p, dir) != null)
                    return detected(a, name, shown, "This command would remove a workspace directory (the working directory, an additional working directory, or one of their parent directories).");
                if (!parents) break;
                p = std.fs.path.dirname(p) orelse break;
                if (p.len == 1) break;
            }
        }
    }
    if (stripped.levels > 0 and stripped.levels + wild > 1)
        return detected(a, name, shown, "This command's glob pattern traverses directories that cannot be statically enumerated.");
    return null;
}

fn hasDotDot(text: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, text, '/');
    while (it.next()) |s| if (std.mem.eql(u8, s, "..")) return true;
    return false;
}

/// The absolute path without `/*` at the end, and how many of them there were.
fn stripGlobs(a: Allocator, text: []const u8, ctx: Context) Allocator.Error!struct { base: []const u8, levels: usize } {
    const full = if (text.len > 0 and text[0] == '~') try std.mem.concat(a, u8, &.{ ctx.home, text[1..] }) else text;
    var base: []const u8 = try std.fs.path.resolve(a, &.{ ctx.cwd, full });
    var levels: usize = 0;
    while (true) {
        const slash = std.mem.findScalarLast(u8, base, '/') orelse break;
        const last = base[slash + 1 ..];
        if (last.len == 0 or std.mem.trim(u8, last, "*").len > 0) break;
        base = if (slash == 0) "/" else base[0..slash];
        levels += 1;
    }
    return .{ .base = base, .levels = levels };
}

/// The root, a directory directly below it, or the home directory.
fn critical(p: []const u8, home: []const u8) bool {
    if (paths.same(p, home)) return true;
    const rest = paths.below("/", p) orelse return false;
    if (std.mem.findScalar(u8, rest, '/') == null) return true;
    // /private/etc is /etc on macOS.
    return std.mem.startsWith(u8, p, "/private/") and std.mem.count(u8, p, "/") == 2;
}

/// Fallback for commands `parse.zig` could not finish: returns true when `rm`
/// or `rmdir` appears as a word (including inside quoted nested scripts or with
/// backslash/quote obfuscation like `r\m` or `'r'm`).
pub fn maybeUnparsedRemoval(command: []const u8) bool {
    // 1. Word-bounded ASCII case-insensitive `rm` / `rmdir` anywhere, so nested
    // scripts like `bash -c 'rm -rf /'` are also caught.
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        if (isWordChar(command[i])) continue;
        if (matchesRemovalWord(command, i + 1)) return true;
    }
    if (matchesRemovalWord(command, 0)) return true;

    // 2. Quote- or backslash-split tokens outside single quotes (e.g., `r\m`,
    // `'r'm`, `"r"m`, `/bin/r\m`).
    var start: usize = 0;
    while (start < command.len) {
        while (start < command.len and isTokenDelim(command[start])) start += 1;
        var end = start;
        while (end < command.len and !isTokenDelim(command[end])) end += 1;
        if (end > start and obfuscatedRemovalToken(command[start..end])) return true;
        start = end;
    }
    return false;
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn isTokenDelim(ch: u8) bool {
    return std.mem.findScalar(u8, " \t\r\n;&|()<>`{}!", ch) != null;
}

fn matchesRemovalWord(s: []const u8, at: usize) bool {
    if (at >= s.len) return false;
    if (at > 0 and isWordChar(s[at - 1])) return false;
    for ([_][]const u8{ "rmdir", "rm" }) |word| {
        if (at + word.len <= s.len and std.ascii.eqlIgnoreCase(s[at .. at + word.len], word)) {
            if (at + word.len == s.len or !isWordChar(s[at + word.len])) return true;
        }
    }
    return false;
}

fn obfuscatedRemovalToken(tok: []const u8) bool {
    // Strip quotes and backslashes, then compare the basename after `/`.
    var buf: [16]u8 = undefined;
    var n: usize = 0;
    var overflow = false;
    var k: usize = 0;
    while (k < tok.len) : (k += 1) {
        const ch = tok[k];
        if (ch == '\'' or ch == '"') continue;
        if (ch == '\\') {
            if (k + 1 < tok.len) {
                k += 1;
                if (tok[k] == '/') {
                    n = 0;
                    overflow = false;
                } else if (n < buf.len) {
                    buf[n] = tok[k];
                    n += 1;
                } else {
                    overflow = true;
                }
            }
            continue;
        }
        if (ch == '/') {
            n = 0;
            overflow = false;
            continue;
        }
        if (n < buf.len) {
            buf[n] = ch;
            n += 1;
        } else {
            overflow = true;
        }
    }
    if (overflow) return false;
    const base = buf[0..n];
    return std.ascii.eqlIgnoreCase(base, "rm") or std.ascii.eqlIgnoreCase(base, "rmdir");
}

test "shell_permission removal" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx: Context = .{ .io = std.testing.io, .cwd = "/none/ws/sub", .home = "/none/home", .workspace = &.{ "/none/ws", "/none/other" } };
    for ([_][]const u8{
        "rm -rf /",            "rm -r /usr",                "rm -rf ~",           "rm -rf ~/",          "rm -rf ..",               "rm -rf /none/ws",
        "rm -rf /none",        "rm -rf \"$X/\"*",           "rm -rf $(cat list)", "cd /x && rm -rf *",  "rm -rf a/*/*",            "rm -rf /none/other/",
        "r\\m -rf /",          "'r'm -rf /",                "$'\\x72m' -rf /",    "bash -c 'rm -rf /'", "env X=1 sudo rm -rf /",   "echo $(rm -rf /)",
        "echo \"`rm -rf /`\"", "rm -rf ~/*",                "rm -rf ${X:-/}",     "rm -rf /*",          "rmdir -p /none/ws/sub/x", "rm -rf ~bob",
        "rm -rf ./../../ws",   "find / -exec rm -rf / \\;", "rm -rf /{etc,usr}",  "rm -- /",            "X=/; rm -rf $X/",
    }) |s| std.testing.expect(try check(a, try analyze.analyze(a, s), ctx) != null) catch |e| {
        std.debug.print("command: {s}\n", .{s});
        return e;
    };
    for ([_][]const u8{
        "rm -rf build", "rm -rf ./a/b", "rm -rf $OUT/build", "rm -rf *", "rm -f /none/ws/sub/x", "echo rm -rf /", "rm -rf /none/x/*", "ls /", "rm -rf \"\"",
    }) |s| std.testing.expect(try check(a, try analyze.analyze(a, s), ctx) == null) catch |e| {
        std.debug.print("command: {s}\n", .{s});
        return e;
    };
}

test "shell_permission unparsed removal fallback" {
    for ([_][]const u8{
        "if [[ -f a ]]; then rm -rf /; fi",
        "if [[ -f a ]]; then /bin/rm -rf /; fi",
        "if [[ -f a ]]; then /directory_longer_than_sixteen/r\\m -rf /; fi",
        "if [[ -f a ]]; then echo `r\\m -rf /`; fi",
        "if [[ -f a ]]; then {r\\m -rf /;}; fi",
        "case x in x) rmdir /ws;; esac",
        "f() { bash -c 'rm -rf /'; }; f",
        "echo $((1+2)); r\\m -rf /",
        "a=(1 2); 'r'm -rf /",
        "if [[ -f a ]]; then RM -rf /; fi",
    }) |s| try std.testing.expect(maybeUnparsedRemoval(s));

    for ([_][]const u8{
        "if [[ -f a ]]; then echo yes; fi",
        "echo $((1+2))",
        "a=(one two); echo ${a[0]}",
        "case x in x) echo farm terraform confirm rm_tmp;; esac",
        "f() { echo norm_ok; }; f",
    }) |s| try std.testing.expect(!maybeUnparsedRemoval(s));
}
