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
    // Parsed once per check; small embedded JSON table takes well under a millisecond.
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
        return flags(table.object.get("date") orelse return false, "date", args, null);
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

fn lookup(a: Allocator, table: json.Value, first: []const u8, words: []const Word) Allocator.Error!?struct { key: []const u8, used: usize } {
    var n = @min(words.len, 3);
    while (n > 0) : (n -= 1) {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(a, first);
        var ok = true;
        for (words[1..n]) |w| {
            if (!w.literal()) {
                ok = false;
                break;
            }
            try buf.append(a, ' ');
            try buf.appendSlice(a, w.value);
        }
        if (!ok) continue;
        if (table.object.get(buf.items) != null) return .{ .key = buf.items, .used = n };
    }
    return null;
}

fn listed(a: Allocator, table: json.Value, words: []const Word, reads: *std.ArrayList([]const u8)) Allocator.Error!bool {
    const match = (try lookup(a, table, words[0].value, words)) orelse return false;
    const key = match.key;
    const args = words[match.used..];
    var found: std.ArrayList(Argument) = .empty;
    if (!flags(table.object.get(key).?, key, args, .{ .a = a, .list = &found })) return false;
    if (!extra(key, args, found.items)) return false;
    try collect(a, key, args, found.items, reads);
    return true;
}

/// Parses the embedded read-only command table, propagating `OutOfMemory`
/// so deny checks fail closed on allocation failure.
pub fn parseTable(a: Allocator) Allocator.Error!json.Value {
    return json.parseBorrowed(a, table_text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // embedded readonly_flags.json is valid JSON
    };
}

/// Extracts literal file paths read by one command, for `Read(...)` deny checks.
/// Uses the program's basename so `/bin/cat` and `/usr/bin/sed` are checked too,
/// and recognizes unsafe flags such as `sed -i`, `sed -f`, `jq -f`/`--rawfile`,
/// `tail -f`, `sort -o`, `sha*sum -c`, and `wc --files0-from`.
pub fn readTargets(a: Allocator, table: json.Value, words: []const Word, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (words.len == 0 or !words[0].literal()) return;
    const base = analyze.baseName(words[0].value);
    const match = (try lookup(a, table, base, words)) orelse return;
    const key = match.key;
    if (skipDenyTargets(key)) return;
    const args = words[match.used..];
    var found: std.ArrayList(Argument) = .empty;
    try scanDenyArgs(table.object.get(key).?, key, args, .{ .a = a, .list = &found });
    try collect(a, key, args, found.items, out);
}

/// Commands in `readonly_flags.json` whose positionals are not file paths.
fn skipDenyTargets(key: []const u8) bool {
    return analyze.oneOf(&.{
        "df",          "git status",      "git branch",        "git tag",      "git remote",
        "git describe", "git shortlog",   "git merge-base",    "git rev-list", "git cat-file",
        "git stash list", "git stash show", "git worktree list",
    }, key);
}

/// A word that is not an option: a positional or the value of an option.
const Argument = struct { value: []const u8, option: []const u8 = "", literal: bool = true };
const Sink = struct { a: Allocator, list: *std.ArrayList(Argument) };

/// Whether every option is in the table with the right kind of value.
fn flags(entry: json.Value, key: []const u8, args: []const Word, sink: ?Sink) bool {
    const allowed = json.get(entry, "flags") orelse return false;
    const is_git = std.mem.startsWith(u8, key, "git ");
    const is_jq = std.mem.eql(u8, key, "jq");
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
                const opt = t[0..eq];
                if (is_jq and (std.mem.eql(u8, opt, "--arg") or std.mem.eql(u8, opt, "--argjson"))) return false;
                if (json.get(allowed, opt) == null) return false;
                if (!note(sink, .{ .value = t[eq + 1 ..], .option = opt })) return false;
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
            if (is_jq and (std.mem.eql(u8, t, "--arg") or std.mem.eql(u8, t, "--argjson"))) {
                // `--arg name value` and `--argjson name value` consume two tokens.
                if (i + 2 >= args.len) return false;
                if (std.mem.startsWith(u8, args[i + 1].value, "-")) return false;
                i += 2;
                continue;
            }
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

/// Extra flag arities recognized only during `Read` deny extraction (never auto-allowed).
const DenyFlagArity = enum { none, one, two_second_is_path };

fn extraDenyFlag(key: []const u8, opt: []const u8) ?DenyFlagArity {
    const Kind = enum { sed, jq, tail, sha256sum, sha1sum, md5sum, sort, wc, tree, fd, fdfind };
    return switch (std.meta.stringToEnum(Kind, key) orelse return null) {
        .sed => if (std.mem.eql(u8, opt, "-i") or std.mem.eql(u8, opt, "--in-place")) .none else null,
        .jq => if (analyze.oneOf(&.{ "-f", "--from-file", "-L", "--library-path" }, opt))
            .one
        else if (analyze.oneOf(&.{ "--rawfile", "--slurpfile" }, opt))
            .two_second_is_path
        else if (std.mem.eql(u8, opt, "--run-tests"))
            .none
        else
            null,
        .tail => if (analyze.oneOf(&.{ "-f", "-F", "--follow" }, opt)) .none else null,
        .sha256sum, .sha1sum, .md5sum => if (analyze.oneOf(&.{ "-c", "--check" }, opt)) .none else null,
        .sort => if (analyze.oneOf(&.{ "-o", "--output" }, opt)) .one else null,
        .wc => if (std.mem.eql(u8, opt, "--files0-from")) .one else null,
        .tree => if (analyze.oneOf(&.{ "-o", "--output", "--fromfile" }, opt)) .one else null,
        .fd, .fdfind => if (analyze.oneOf(&.{ "-l", "--list-details" }, opt)) .none else null,
    };
}

/// Flag kind for `scanDenyArgs`: checks `safeFlags` plus `extraDenyFlag`.
fn denyFlagArity(allowed: json.Value, key: []const u8, opt: []const u8) ?DenyFlagArity {
    if (std.mem.eql(u8, key, "jq") and (std.mem.eql(u8, opt, "--arg") or std.mem.eql(u8, opt, "--argjson"))) return .two_second_is_path;
    if (json.get(allowed, opt)) |kind| {
        return if (std.mem.eql(u8, kind.string, "none")) .none else .one;
    }
    return extraDenyFlag(key, opt);
}

fn appendArg(s: Sink, x: Argument) Allocator.Error!void {
    const opt = if (x.option.len > 0) try s.a.dupe(u8, x.option) else "";
    try s.list.append(s.a, .{ .value = x.value, .option = opt, .literal = x.literal });
}

/// Best-effort argument scanner for `Read` deny extraction. Unlike `flags()`,
/// it tolerates unknown flags, non-literal words, and bundled short flags that
/// end in a value-taking option (such as `sed -ne` or `grep -ie`).
fn scanDenyArgs(entry: json.Value, key: []const u8, args: []const Word, sink: Sink) Allocator.Error!void {
    const allowed = json.get(entry, "flags") orelse return;
    const is_git = std.mem.startsWith(u8, key, "git ");
    const is_jq = std.mem.eql(u8, key, "jq");
    const is_sed = std.mem.eql(u8, key, "sed");
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const w = args[i];
        const t = w.value;
        if (!w.literal() or t.len < 2 or t[0] != '-') {
            try appendArg(sink, .{ .value = t, .literal = w.literal() });
            continue;
        }
        if (std.mem.eql(u8, t, "--") and json.boolean(entry, "double_dash")) {
            for (args[i + 1 ..]) |rest| try appendArg(sink, .{ .value = rest.value, .literal = rest.literal() });
            return;
        }
        if (t[1] == '-') {
            if (std.mem.findScalar(u8, t, '=')) |eq| {
                const opt = t[0..eq];
                if (denyFlagArity(allowed, key, opt) != null) {
                    try appendArg(sink, .{ .value = t[eq + 1 ..], .option = opt, .literal = true });
                }
                continue;
            }
            if (denyFlagArity(allowed, key, t)) |arity| switch (arity) {
                .none => continue,
                .one => {
                    if (i + 1 < args.len) {
                        i += 1;
                        try appendArg(sink, .{ .value = args[i].value, .option = t, .literal = args[i].literal() });
                    }
                    continue;
                },
                .two_second_is_path => {
                    if (i + 2 < args.len) {
                        if (!(is_jq and (std.mem.eql(u8, t, "--arg") or std.mem.eql(u8, t, "--argjson")))) {
                            try appendArg(sink, .{ .value = args[i + 2].value, .option = t, .literal = args[i + 2].literal() });
                        }
                        i += 2;
                    } else if (i + 1 < args.len) {
                        i += 1;
                    }
                    continue;
                },
            };
            continue;
        }
        if (is_sed and std.mem.startsWith(u8, t, "-i")) continue;
        if (is_git and std.mem.eql(u8, json.str(allowed, "-n"), "number")) {
            const digits = for (t[1..]) |ch| {
                if (!std.ascii.isDigit(ch)) break false;
            } else true;
            if (digits) continue;
        }
        if (denyFlagArity(allowed, key, t)) |arity| {
            if (arity == .one and i + 1 < args.len) {
                i += 1;
                try appendArg(sink, .{ .value = args[i].value, .option = t, .literal = args[i].literal() });
            }
            continue;
        }
        // Scan a short-flag cluster (e.g. `-la`, `-e1p`, `-ne '1p'`, `-if .env`).
        var j: usize = 1;
        while (j < t.len) : (j += 1) {
            const short_opt = [2]u8{ '-', t[j] };
            const arity = denyFlagArity(allowed, key, &short_opt) orelse break;
            if (arity == .none) continue;
            if (j + 1 < t.len) {
                try appendArg(sink, .{ .value = t[j + 1 ..], .option = &short_opt, .literal = true });
            } else if (i + 1 < args.len) {
                i += 1;
                try appendArg(sink, .{ .value = args[i].value, .option = &short_opt, .literal = args[i].literal() });
            }
            break;
        }
    }
}

fn note(sink: ?Sink, x: Argument) bool {
    const s = sink orelse return true;
    const opt = if (x.option.len > 0) (s.a.dupe(u8, x.option) catch return false) else "";
    s.list.append(s.a, .{ .value = x.value, .option = opt, .literal = x.literal }) catch return false;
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
    const Kind = enum { @"git branch", @"git tag", @"git remote", df, uniq, tree, find, sort, rg, fd, fdfind, sed, jq };
    switch (std.meta.stringToEnum(Kind, key) orelse return true) {
        // A bare name creates a branch or a tag, unless a listing was asked for.
        .@"git branch" => {
            for (args) |w| if (w.value.len > 1 and w.value[0] == '-' and w.value[1] != '-' and std.mem.findAny(u8, w.value, "dDmMcCfu") != null) return false;
            return positionals(found) == 0 or any(args, &.{ "--list", "-l", "-a", "--all", "-r", "--remotes", "--show-current" });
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
        .sort => {
            for (args) |w| {
                const v = w.value;
                if (analyze.oneOf(&.{ "-o", "--output", "--compress-program", "-T", "--temporary-directory" }, v) or
                    std.mem.startsWith(u8, v, "-T") or
                    std.mem.startsWith(u8, v, "--output=") or
                    std.mem.startsWith(u8, v, "--compress-program=") or
                    std.mem.startsWith(u8, v, "--temporary-directory="))
                    return false;
            }
            return true;
        },
        .rg => return !any(args, &.{ "--pre", "--hostname-bin", "-z", "--search-zip" }),
        .fd, .fdfind => return !any(args, &.{ "-x", "--exec", "-X", "--exec-batch", "-l", "--list-details" }),
        .sed => return sedSafe(args),
        .jq => return jqSafe(args, found),
    }
}

fn sedSafe(args: []const Word) bool {
    var has_script = false;
    var has_operand = false;
    var options_ended = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i].value;
        if (!options_ended and std.mem.eql(u8, arg, "--")) {
            options_ended = true;
            continue;
        }
        if (!options_ended and arg.len > 1 and arg[0] == '-') {
            // GNU and BSD can assign different roles when flags follow operands.
            if (has_operand) return false;
            if (std.mem.startsWith(u8, arg, "-f") or std.mem.eql(u8, arg, "--file") or std.mem.startsWith(u8, arg, "--file=")) return false;
            const script: []const u8 = if (std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--expression")) blk: {
                i += 1;
                if (i >= args.len) return false;
                break :blk args[i].value;
            } else if (std.mem.startsWith(u8, arg, "--expression="))
                arg["--expression=".len..]
            else if (std.mem.startsWith(u8, arg, "-e"))
                arg[2..]
            else {
                // All other accepted options take no value.
                if (std.mem.findScalar(u8, arg, '=') != null) return false;
                continue;
            };
            if (script.len == 0 or !isReadOnlySedScript(script)) return false;
            has_script = true;
            continue;
        }
        if (!has_script) {
            if (!isReadOnlySedScript(arg)) return false;
            has_script = true;
        }
        has_operand = true;
    }
    return has_script;
}

fn readSedDelimitedField(script: []const u8, start: usize, delim: u8, pattern: bool) ?usize {
    var idx = start;
    while (idx < script.len) : (idx += 1) {
        const ch = script[idx];
        if (ch == delim) return idx + 1;
        // Character classes and continued lines need a dialect-aware parser.
        if (ch == '\n' or (pattern and ch == '[')) return null;
        if (ch == '\\') {
            if (idx + 1 >= script.len or script[idx + 1] == '\n') return null;
            idx += 1;
        }
    }
    return null;
}

fn sedAddressEnd(script: []const u8, start: usize) ?usize {
    if (start >= script.len) return start;
    if (script[start] == '/') return readSedDelimitedField(script, start + 1, '/', true);
    if (script[start] == '$') return start + 1;
    var idx = start;
    while (idx < script.len and std.ascii.isDigit(script[idx])) : (idx += 1) {}
    return idx;
}

/// Accept only complete, inline sed commands with no external effects.
/// Mirrors QC `isReadOnlySedScript`.
fn isReadOnlySedScript(script: []const u8) bool {
    for (script) |ch| {
        if (ch <= 0x08 or (ch >= 0x0b and ch <= 0x1f) or ch == 0x7f) return false;
    }
    var idx: usize = 0;
    var commands: usize = 0;
    var blocks: [32]usize = undefined;
    var depth: usize = 0;
    while (idx < script.len) {
        while (idx < script.len and (script[idx] == ' ' or script[idx] == '\t')) : (idx += 1) {}
        if (idx == script.len) break;
        if (script[idx] == ';' or script[idx] == '\n') {
            idx += 1;
            continue;
        }
        if (script[idx] == '}') {
            if (depth == 0) return false;
            depth -= 1;
            if (commands == blocks[depth]) return false;
            idx += 1;
            while (idx < script.len and (script[idx] == ' ' or script[idx] == '\t')) : (idx += 1) {}
            if (idx < script.len and script[idx] != ';' and script[idx] != '\n' and script[idx] != '}') return false;
            continue;
        }
        const addr = sedAddressEnd(script, idx) orelse return false;
        if (addr != idx) {
            idx = addr;
            while (idx < script.len and (script[idx] == ' ' or script[idx] == '\t')) : (idx += 1) {}
            if (idx < script.len and script[idx] == ',') {
                idx += 1;
                while (idx < script.len and (script[idx] == ' ' or script[idx] == '\t')) : (idx += 1) {}
                const end = sedAddressEnd(script, idx) orelse return false;
                if (end <= idx) return false;
                idx = end;
                while (idx < script.len and (script[idx] == ' ' or script[idx] == '\t')) : (idx += 1) {}
            }
            if (idx < script.len and script[idx] == '!') {
                idx += 1;
                while (idx < script.len and (script[idx] == ' ' or script[idx] == '\t')) : (idx += 1) {}
            }
        }
        if (idx >= script.len) return false;
        const cmd = script[idx];
        idx += 1;
        if (cmd == '{') {
            if (depth >= blocks.len) return false;
            blocks[depth] = commands;
            depth += 1;
            continue;
        }
        if (cmd == 's') {
            if (depth > 0 or idx >= script.len) return false;
            const delim = script[idx];
            idx += 1;
            if (std.mem.findScalar(u8, "/|#:;@,%=~", delim) == null) return false;
            idx = readSedDelimitedField(script, idx, delim, true) orelse return false;
            idx = readSedDelimitedField(script, idx, delim, false) orelse return false;
            while (idx < script.len and (script[idx] == 'g' or script[idx] == 'p' or std.ascii.isDigit(script[idx]))) : (idx += 1) {}
        } else if (cmd != 'p' and cmd != 'd') {
            return false;
        }
        commands += 1;
        while (idx < script.len and (script[idx] == ' ' or script[idx] == '\t')) : (idx += 1) {}
        if (idx == script.len) break;
        if (script[idx] == '}' and depth > 0) continue;
        if (script[idx] != ';' and script[idx] != '\n') return false;
        idx += 1;
    }
    return commands > 0 and depth == 0;
}

fn jqSafe(args: []const Word, found: []const Argument) bool {
    for (args) |w| {
        const a = w.value;
        if (analyze.oneOf(&.{ "-f", "--from-file", "--rawfile", "--slurpfile", "-L", "--library-path", "--run-tests" }, a) or
            std.mem.startsWith(u8, a, "--from-file=") or
            std.mem.startsWith(u8, a, "-L") or
            std.mem.startsWith(u8, a, "--library-path=") or
            std.mem.startsWith(u8, a, "--run-tests="))
            return false;
    }
    for (found) |x| {
        if (x.option.len == 0) return !jqFilterReadsEnv(x.value);
    }
    return true;
}

fn isWordByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn jqFilterReadsEnv(filter: []const u8) bool {
    var i: usize = 0;
    while (i < filter.len) : (i += 1) {
        if (std.mem.startsWith(u8, filter[i..], "env")) {
            const before_ok = i == 0 or !isWordByte(filter[i - 1]);
            const after_ok = i + 3 >= filter.len or !isWordByte(filter[i + 3]);
            if (before_ok and after_ok) return true;
        }
        if (std.mem.startsWith(u8, filter[i..], "$ENV")) {
            const after_ok = i + 4 >= filter.len or !isWordByte(filter[i + 4]);
            if (after_ok) return true;
        }
    }
    return false;
}

/// Option names whose values are file paths, per command.
fn pathOptions(key: []const u8) []const []const u8 {
    const Kind = enum { grep, rg, @"git grep", @"git diff", @"git blame", @"git ls-files", @"git rev-parse", diff, fd, fdfind, sed, find, realpath, date, jq, wc, tree };
    return switch (std.meta.stringToEnum(Kind, key) orelse return &.{}) {
        .grep => &.{ "-f", "--file", "--exclude-from" },
        .rg, .@"git grep", .sed => &.{ "-f", "--file" },
        .@"git diff" => &.{ "-O", "--relative" },
        .@"git blame" => &.{"--ignore-revs-file"},
        .@"git ls-files" => &.{ "-X", "--exclude-from" },
        .@"git rev-parse" => &.{"--resolve-git-dir"},
        .diff => &.{ "-X", "--exclude-from", "--from-file", "--to-file" },
        .fd, .fdfind => &.{ "--search-path", "--base-directory", "--ignore-file", "--newer", "--older" },
        .find => &.{ "-newer", "-samefile" },
        .realpath => &.{ "--relative-to", "--relative-base" },
        .date => &.{ "-r", "--reference" },
        .jq => &.{ "-f", "--from-file", "--rawfile", "--slurpfile" },
        .wc => &.{"--files0-from"},
        .tree => &.{"--fromfile"},
    };
}

/// Adds everything that may name a file.
fn collect(a: Allocator, key: []const u8, args: []const Word, found: []const Argument, reads: *std.ArrayList([]const u8)) Allocator.Error!void {
    const file_opts = pathOptions(key);
    const skip_all_positionals = std.mem.eql(u8, key, "date") or std.mem.eql(u8, key, "git rev-parse");
    const is_grep_like = std.mem.eql(u8, key, "grep") or std.mem.eql(u8, key, "rg") or std.mem.eql(u8, key, "git grep");
    const is_fd_like = std.mem.eql(u8, key, "fd") or std.mem.eql(u8, key, "fdfind");
    const is_sed = std.mem.eql(u8, key, "sed");
    const is_jq = std.mem.eql(u8, key, "jq");

    var skip_first = false;
    if (is_grep_like and !(std.mem.eql(u8, key, "rg") and any(args, &.{"--files"}))) {
        skip_first = true;
        for (found) |x| if (analyze.oneOf(&.{ "-e", "--regexp", "-f", "--file" }, x.option)) {
            skip_first = false;
            break;
        };
    } else if (is_fd_like) {
        skip_first = true;
    } else if (is_sed) {
        skip_first = true;
        for (found) |x| if (analyze.oneOf(&.{ "-e", "--expression", "-f", "--file" }, x.option)) {
            skip_first = false;
            break;
        };
    } else if (is_jq) {
        skip_first = true;
        for (found) |x| if (analyze.oneOf(&.{ "-f", "--from-file" }, x.option)) {
            skip_first = false;
            break;
        };
    }

    for (found) |x| {
        if (x.option.len == 0) {
            if (skip_all_positionals) continue;
            if (skip_first) {
                skip_first = false;
                continue;
            }
            if (x.literal and x.value.len > 0) try reads.append(a, x.value);
            continue;
        }
        if (x.literal and x.value.len > 0 and analyze.oneOf(file_opts, x.option)) {
            try reads.append(a, x.value);
        }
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
        "ls -la src",                    "git status",                       "git log --oneline -5",             "git diff HEAD~1 -- a",
        "cat a | head -n 5",             "grep -rn 'x y' src",               "ls; pwd",                          "ls > /dev/null 2>&1",
        "echo hi",                       "printf '%s\\n' a",                 "find . -name '*.ts'",              "sort -k2,2 f",
        "git branch -a",                 "git stash list",                   "wc -l f",                          "uniq f",
        "date +%Y",                      "tail -n 20 f",                     "git tag -l 'v*'",                  "git show HEAD:a",
        "which ls",                      "true",                             "git grep pattern",                 "git grep -n -i 'todo' src",
        "git grep --no-index pat a",     "sha256sum f",                      "sha1sum f",                        "md5sum -b f",
        "fd pattern src",                "fd -e ts pattern src",             "fdfind pattern src",               "sed -n '1,20p' f",
        "sed 's/foo/bar/g' f",           "sed -E 's|a\\|b|c|' f",            "sed -n -e '1p' -e '/alpha/{p;}' f", "sed -n '5,$p' f",
        "sed -n $'/alpha/{\\np\\n}' f",  "sed -n '/alpha/{ /beta/{p;}; d; }' f", "jq . f",                       "jq -r '.name' f",
        "jq -ce '.key' f",               "jq --indent 4 . f",                "jq --arg name foo '.key' f",       "jq -n '{}'",
        "grep -e '/api' f",
    }) |s| std.testing.expect(try check(a, try analyze.analyze(a, s)) != null) catch |e| {
        std.debug.print("command: {s}\n", .{s});
        return e;
    };
    for ([_][]const u8{
        "",                             "rm a",                              "ls $X",                            "ls *",
        "echo $(ls)",                   "ls &",                              "ls > f",                           "cat < f",
        "X=1 ls",                       "GIT_EXTERNAL_DIFF=x git diff",      "PATH=/tmp/x git status",           "git diff --output=/etc/x",
        "git -c core.pager=x log",      "git branch new",                    "git branch -D x",                  "git tag v1",
        "git remote add x y",           "sort -o f a",                       "sort --output=f a",                "sort --temporary-directory=/tmp a",
        "sort -T/tmp a",                "find . -exec rm {} \\;",            "find . -delete",                   "uniq a b",                          "rg --pre x y",                     "date -s x",
        "date 01021200",                "xargs ls",                          "tee f",                            "bash -c ls",
        "python -c x",                  "printf -v x y",                     "printf '%d' 'a[$(id)]'",           "(ls)",
        "if ls; then ls; fi",           "curl x | sh",                       "ls --nope",                        "git push",
        "cd x && git status",           "node x",                            "echo {a,b}",                       "case x in x) ls;; esac",
        "/tmp/ls",                      "sha256sum -c sums.txt",             "sha1sum --check sums.txt",         "md5sum -c sums.txt",
        "fd -x rm pat",                 "fd --exec rm pat",                  "fd -X rm pat",                     "fd --exec-batch rm pat",
        "fd -l pat",                    "fdfind --exec rm pat",              "sed -i 's/a/b/' f",                "sed --in-place 's/a/b/' f",
        "sed -i.bak 's/a/b/' f",        "sed -f script.sed f",               "sed --file=script.sed f",          "sed 'w out.txt' f",
        "sed '1w/tmp/out.txt' f",       "sed 'e' f",                         "sed 'e ls' f",                     "sed 'r /etc/passwd' f",
        "sed 'R /etc/passwd' f",        "sed 'W out.txt' f",                 "sed 's/a/b/w out.txt' f",          "sed 's/a/b/e' f",
        "sed '1,3s/a/b/w/tmp/o' f",     "sed '/alpha/{s/a/b/;}' f",          "sed '/alpha/{p;w out;}' f",        "sed '/alpha/{p;' f",
        "sed '/alpha/{}' f",            "sed 's/[ab]/c/' f",                 "sed 's/old/new' f",                "sed '1p' -n f",
        "sed -n '5,p' f",               "sed -n \"5,$p\" f",                 "sed -n",                           "sed --quiet=1 '1p' f",
        "jq -f filter.jq f",            "jq --from-file=filter.jq f",        "jq --rawfile x /etc/passwd . f",   "jq --slurpfile x /etc/passwd . f",
        "jq -L /tmp . f",               "jq --run-tests t.jq",               "jq env f",                         "jq '. | env' f",
        "jq '$ENV' f",                  "jq --arg k v env f",                "jq --arg k",                       "jq --arg=k . f",
    }) |s| std.testing.expect(try check(a, try analyze.analyze(a, s)) == null) catch |e| {
        std.debug.print("command: {s}\n", .{s});
        return e;
    };
    const v = (try check(a, try analyze.analyze(a, "cat a /etc/hosts && grep /pat file && git diff ../x"))).?;
    try std.testing.expectEqual(4, v.reads.len);
    try std.testing.expectEqualStrings("/etc/hosts", v.reads[1]);
    try std.testing.expectEqualStrings("file", v.reads[2]);
    try std.testing.expect(v.uses_git);

    // Non-path option values starting with '/' must not be collected as paths.
    const sed_e = (try check(a, try analyze.analyze(a, "sed -n -e '/alpha/p' ok.txt"))).?;
    try std.testing.expectEqual(1, sed_e.reads.len);
    try std.testing.expectEqualStrings("ok.txt", sed_e.reads[0]);

    const jq_arg = (try check(a, try analyze.analyze(a, "jq --arg k /etc/passwd '.a' ok.json"))).?;
    try std.testing.expectEqual(1, jq_arg.reads.len);
    try std.testing.expectEqualStrings("ok.json", jq_arg.reads[0]);

    const fd_v = (try check(a, try analyze.analyze(a, "fd --search-path /etc --ignore-file .env pat src"))).?;
    try std.testing.expectEqual(3, fd_v.reads.len);
    try std.testing.expectEqualStrings("src", fd_v.reads[2]);

    const gg = (try check(a, try analyze.analyze(a, "git grep --no-index pat .env"))).?;
    try std.testing.expectEqual(1, gg.reads.len);
    try std.testing.expectEqualStrings(".env", gg.reads[0]);
    try std.testing.expect(gg.uses_git);

    // readTargets extracts targets from unsafe flags and absolute program paths too.
    const table = try parseTable(a);
    var targets: std.ArrayList([]const u8) = .empty;
    for ([_][2][]const u8{
        .{ "/bin/cat .env", ".env" },
        .{ "sed -i 's/a/b/' .env", ".env" },
        .{ "sed -f .env ok.txt", ".env" },
        .{ "sed -ne '1p' .env", ".env" },
        .{ "jq --rawfile x .env -n '$x'", ".env" },
        .{ "jq -f .env ok.json", ".env" },
        .{ "jq -f filter.jq .env", ".env" },
        .{ "sha256sum -c .env", ".env" },
        .{ "tail -f .env", ".env" },
        .{ "wc --files0-from=.env", ".env" },
    }) |pair| {
        targets.clearRetainingCapacity();
        const x = try analyze.analyze(a, pair[0]);
        try readTargets(a, table, x.execs[0].words, &targets);
        try std.testing.expect(analyze.oneOf(targets.items, pair[1]));
    }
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
