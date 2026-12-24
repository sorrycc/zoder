//! Finds every program a command runs, including those behind wrappers such
//! as `sudo` and `xargs`, inside `sh -c`, `eval` and `find -exec`, and in
//! scripts fed to a shell. Follows QC `shellExecutionAnalysis.ts`.

const std = @import("std");
const parse_mod = @import("parse.zig");
const Allocator = std.mem.Allocator;

pub const Word = parse_mod.Word;
pub const Simple = parse_mod.Simple;
pub const Redirect = parse_mod.Redirect;

/// A program and its arguments, after wrappers.
pub const Exec = struct {
    command: *const Simple,
    /// The words of `command` from the program name on.
    words: []const Word,
    /// Base name of the program.
    name: []const u8,

    pub fn args(e: Exec) []const Word {
        return e.words[1..];
    }
};

pub const Analysis = struct {
    base: parse_mod.Result,
    /// Why not everything could be found.
    incomplete: ?[]const u8,
    /// Commands of `base` and of all nested scripts.
    commands: []const Simple,
    execs: []const Exec,

    pub fn compound(x: Analysis) bool {
        return x.incomplete != null or x.base.compound();
    }
};

/// Run their arguments as a command. Some options take a value.
const wrappers = [_][]const u8{
    "env",   "sudo",   "doas",   "nohup",  "nice", "timeout",  "time",       "stdbuf", "command",   "builtin",
    "exec",  "xargs",  "setsid", "ionice", "chrt", "unbuffer", "caffeinate", "noglob", "nocorrect", "chronic",
    "flock", "strace", "pkexec",
    // zsh: a precommand modifier.
    "-",
};
const shells = [_][]const u8{ "sh", "bash", "zsh", "dash", "ksh", "fish" };
/// Join their arguments and run them as a script.
const script_wrappers = [_][]const u8{ "eval", "watch", "parallel" };
const find_exec = [_][]const u8{ "-exec", "-execdir", "-ok", "-okdir" };

pub fn oneOf(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

pub fn isWrapper(name: []const u8) bool {
    return oneOf(&wrappers, name);
}

pub fn baseName(s: []const u8) []const u8 {
    return s[if (std.mem.findScalarLast(u8, s, '/')) |i| i + 1 else 0..];
}

/// Never fails for bad input.
pub fn analyze(a: Allocator, command: []const u8) Allocator.Error!Analysis {
    var base = try parse_mod.parse(a, command);
    var out: parse_mod.Output = .{ .a = a, .why = base.incomplete };
    try out.commands.appendSlice(a, base.commands);
    var execs: std.ArrayList(Exec) = .empty;
    var incomplete = base.incomplete;
    var i: usize = 0;
    // Nested scripts append to the list while it is read.
    while (i < out.commands.items.len) : (i += 1) {
        const cmd = try a.create(Simple);
        cmd.* = out.commands.items[i];
        if (cmd.words.len == 0) continue;
        expand(&out, &execs, cmd) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unsupported => incomplete = incomplete orelse out.why,
        };
    }
    out.finalizeArithmetic();
    base.defines_chdir = base.defines_chdir or out.defines_chdir;
    return .{ .base = base, .incomplete = incomplete orelse out.why, .commands = out.commands.items, .execs = execs.items };
}

fn expand(out: *parse_mod.Output, execs: *std.ArrayList(Exec), cmd: *const Simple) error{ OutOfMemory, Unsupported }!void {
    const a = out.a;
    const at = head(cmd.words) orelse cmd.words.len;
    // Also reached behind `env`, whose own words were skipped. The script can
    // be a part of the option, as in `-S'rm x'`.
    var env = false;
    for (cmd.words[0..at]) |w| {
        const v = w.value;
        if (std.mem.eql(u8, baseName(v), "env")) env = true;
        if (std.mem.eql(u8, v, "-S") or std.mem.startsWith(u8, v, "--split-string") or
            (env and v.len > 1 and v[0] == '-' and v[1] != '-' and std.mem.findScalar(u8, v, 'S') != null))
            return out.fail("env -S is not supported");
    }
    if (at == cmd.words.len) return;
    const words = cmd.words[at..];
    if (!words[0].literal() or words[0].value.len == 0) return out.fail("the name of a command is not literal");
    if (words[0].value[0] == '-') return out.fail("an option is in the place of a command");
    const name = baseName(words[0].value);
    try execs.append(a, .{ .command = cmd, .words = words, .name = name });
    var rest = words[1..];
    // `eval -- x` and `trap -- x EXIT`
    if ((std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "trap")) and rest.len > 0 and std.mem.eql(u8, rest[0].value, "--")) rest = rest[1..];

    if (oneOf(&script_wrappers, name)) {
        var text: std.ArrayList(u8) = .empty;
        for (rest) |w| {
            if (!w.static) return out.fail("a script is only known at run time");
            if (text.items.len > 0) try text.append(a, ' ');
            try text.appendSlice(a, w.value);
        }
        // Options such as `watch -n 5` are skipped like those of wrappers.
        if (!std.mem.eql(u8, name, "eval")) {
            const from = skipOptions(rest, 0);
            text = .empty;
            for (rest[from..], 0..) |w, k| {
                if (k > 0) try text.append(a, ' ');
                try text.appendSlice(a, w.value);
            }
        }
        return out.script(text.items, cmd.depth + 1);
    }
    if (std.mem.eql(u8, name, "trap") and rest.len > 1) {
        if (!rest[0].static) return out.fail("a script is only known at run time");
        if (std.mem.eql(u8, rest[0].value, "-p") or std.mem.eql(u8, rest[0].value, "-l")) return; // only lists
        return out.script(rest[0].value, cmd.depth + 1);
    }
    if (std.mem.eql(u8, name, "find")) {
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (!oneOf(&find_exec, rest[i].value)) continue;
            const from = i + 1;
            i = from;
            while (i < rest.len and !std.mem.eql(u8, rest[i].value, ";") and !std.mem.eql(u8, rest[i].value, "+")) i += 1;
            if (i == from) continue;
            const nested = try a.create(Simple);
            nested.* = cmd.*;
            nested.words = rest[from..i];
            nested.assigns = &.{};
            nested.text = try join(a, nested.words);
            try expand(out, execs, nested);
        }
        return;
    }
    if (oneOf(&shells, name)) return shellScript(out, cmd, rest);
}

/// How many words an option of a shell takes, itself included; null when that
/// is not certain.
fn shellOption(v: []const u8) ?usize {
    if (std.mem.startsWith(u8, v, "--")) return if (oneOf(&.{ "--rcfile", "--init-file" }, v)) 2 else 1;
    // `-o option` and `-O option`, also as the last of a group.
    const at = std.mem.findAny(u8, v, "oO") orelse return 1;
    return if (at == v.len - 1) 2 else null;
}

/// The script a shell gets from `-c`, a here-document or a pipe.
fn shellScript(out: *parse_mod.Output, cmd: *const Simple, args: []const Word) error{ OutOfMemory, Unsupported }!void {
    var i: usize = 0;
    var from_input = false;
    while (i < args.len) {
        const v = args[i].value;
        if (!args[i].static) return out.fail("the arguments of a shell are only known at run time");
        if (v.len < 2 or (v[0] != '-' and v[0] != '+')) break;
        const has_c = std.mem.eql(u8, v, "--command") or (v[1] != '-' and std.mem.findScalar(u8, v, 'c') != null);
        if (has_c) {
            // `-c` may be followed by more options.
            var k = i;
            while (k < args.len and (k == i or (args[k].value.len > 1 and (args[k].value[0] == '-' or args[k].value[0] == '+'))))
                k += shellOption(args[k].value) orelse return out.fail("the options of a shell are not supported");
            if (k >= args.len) return;
            if (!args[k].static) return out.fail("a script is only known at run time");
            return out.script(args[k].value, cmd.depth + 1);
        }
        // With `-s`, what follows are arguments and not a script file.
        if (v[0] == '-' and v[1] != '-' and std.mem.findScalar(u8, v, 's') != null) from_input = true;
        i += shellOption(v) orelse return out.fail("the options of a shell are not supported");
    }
    if (!from_input and i < args.len and !oneOf(&.{ "-", "/dev/stdin" }, args[i].value)) return; // a script file
    for (cmd.redirects) |r| switch (r.op) {
        .heredoc => {
            if (!r.target.quoted and std.mem.findAny(u8, r.body, "$`\\") != null) return out.fail("a script is only known at run time");
            return out.script(r.body, cmd.depth + 1);
        },
        .herestring => {
            if (!r.target.static) return out.fail("a script is only known at run time");
            return out.script(r.target.value, cmd.depth + 1);
        },
        else => {},
    };
    if (args.len == 1 and std.mem.eql(u8, args[0].value, "--version")) return;
    return out.fail("a shell reads its script from its input");
}

/// The index of the program that really runs, or null when there is none.
/// Skips wrappers, their options and what looks like an option's value.
pub fn head(words: []const Word) ?usize {
    var i: usize = 0;
    while (i < words.len) {
        if (!words[i].static or !isWrapper(baseName(words[i].value))) return i;
        const name = baseName(words[i].value);
        i = skipOptions(words, i + 1);
        // The lock file comes first.
        if (std.mem.eql(u8, name, "flock") and i + 1 < words.len and optionValue(words[i])) i += 1;
    }
    return null;
}

pub const Directory = struct {
    path: []const u8,
    /// Otherwise `path` is only the last place that was certain.
    known: bool = true,
};

/// Where `cmd` runs when the text starts in `cwd`: after `cd X &&` in X.
pub fn directory(a: Allocator, x: Analysis, cmd: *const Simple, cwd: []const u8, home: []const u8) Allocator.Error!Directory {
    var out: Directory = .{ .path = cwd };
    if (x.base.defines_chdir) out.known = false;
    const position = begin(cmd);
    for (x.commands) |*other| {
        if (other.source.ptr != cmd.source.ptr or other.words.len == 0 or begin(other) >= position) continue;
        const words = other.words[head(other.words) orelse continue ..];
        const name = words[0].value;
        if (std.mem.eql(u8, name, "popd")) out.known = false;
        if (!std.mem.eql(u8, name, "cd") and !std.mem.eql(u8, name, "pushd")) continue;
        if (x.base.defines_chdir) {
            out.known = false;
            continue;
        }
        var i: usize = 1;
        while (i < words.len and oneOf(&.{ "-P", "-L", "-e", "-q", "-s" }, words[i].value)) i += 1;
        if (i < words.len and std.mem.eql(u8, words[i].value, "--")) i += 1;
        if (i == words.len and name[0] == 'c') {
            out = .{ .path = home };
            continue;
        }
        const v = if (i + 1 == words.len and words[i].literal()) words[i].value else "";
        if (v.len == 0 or v[0] == '-' or v[0] == '+') {
            out.known = false; // `cd -`, `cd $X` and similar
        } else if (v[0] == '~' and (v.len == 1 or v[1] == '/')) {
            out = .{ .path = try std.fs.path.resolve(a, &.{ home, std.mem.trimStart(u8, v[1..], "/") }) };
        } else out = .{ .path = try std.fs.path.resolve(a, &.{ out.path, v }), .known = out.known or v[0] == '/' };
    }
    return out;
}

/// The offset of `cmd` in its source. The text of a command made from the
/// words of another one is not part of the source, but its words are.
fn begin(cmd: *const Simple) usize {
    return if (cmd.words.len > 0) cmd.words[0].start else @intFromPtr(cmd.text.ptr) - @intFromPtr(cmd.source.ptr);
}

/// Skips options, their values, assignments and numbers from `start` on.
fn skipOptions(words: []const Word, start: usize) usize {
    var i = start;
    while (i < words.len) {
        const v = words[i].value;
        if (words[i].static and isWrapper(baseName(v))) break;
        if (std.mem.eql(u8, v, "--")) return i + 1;
        if (v.len > 0 and v[0] == '-') {
            i += 1;
            // Does the option take the next word? If it might be a program
            // that matters, assume that it does not.
            if (i + 1 < words.len and optionValue(words[i])) i += 1;
        } else if (parse_mod.assignment(words[i].raw) or (v.len > 0 and std.ascii.isDigit(v[0]))) {
            i += 1;
        } else break;
    }
    return i;
}

const watched = [_][]const u8{ "rm", "rmdir", "git", "eval", "find", "dd", "mv", "cp", "tee", "touch", "chmod", "chown", "kubectl", "terraform" };

fn optionValue(w: Word) bool {
    const v = w.value;
    if (v.len == 0 or v[0] == '-' or std.mem.findScalar(u8, v, '=') != null) return false;
    const name = baseName(v);
    return !oneOf(&watched, name) and !isWrapper(name) and !oneOf(&shells, name);
}

/// The values of `words` with single spaces.
pub fn join(a: Allocator, words: []const Word) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (words, 0..) |w, i| {
        if (i > 0) try out.append(a, ' ');
        try out.appendSlice(a, w.value);
    }
    return out.items;
}

test "shell_parse analyze: programs behind wrappers and scripts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "env X=1 sudo -u root rm -rf /", "rm" },
        .{ "nohup nice -n 5 timeout 5 rm a", "rm" },
        .{ "xargs -n 1 rm < list", "rm" },
        .{ "sudo -E rm x", "rm" },
        .{ "/bin/rm x", "rm" },
        .{ "bash -c 'rm -rf /; ls'", "bash rm ls" },
        .{ "sh -ec \"rm x\"", "sh rm" },
        .{ "bash -o pipefail -c 'rm x'", "bash rm" },
        .{ "eval 'rm x' y", "eval rm" },
        .{ "watch -n 5 'rm x'", "watch rm" },
        .{ "find . -name x -exec rm {} \\; -exec sh -c 'mv {} y' \\;", "find rm sh mv" },
        .{ "bash <<'EOF'\nrm x\nEOF", "bash rm" },
        .{ "bash <<< 'rm x'", "bash rm" },
        .{ "trap 'rm x' EXIT", "trap rm" },
        .{ "bash script.sh", "bash" },
        .{ "echo $(sudo rm x)", "rm echo" },
        .{ "command -v x", "x" },
        .{ "echo a|xargs rm", "echo rm" },
    };
    for (cases) |x| {
        const r = try analyze(a, x[0]);
        var got: std.ArrayList(u8) = .empty;
        for (r.execs, 0..) |e, i| try got.print(a, "{s}{s}", .{ if (i > 0) " " else "", e.name });
        std.testing.expectEqualStrings(x[1], got.items) catch |e| {
            std.debug.print("command: {s}\n", .{x[0]});
            return e;
        };
        try std.testing.expect(r.incomplete == null);
    }
    for ([_][]const u8{ "$CMD x", "curl x | sh", "eval \"$(cat p)\"", "sh -c \"$X\"", "bash", "env -S 'rm x'", "bash <<EOF\n$X\nEOF", "r{m,x} a", "/bin/r? a", "sudo $X" }) |s| {
        std.testing.expect((try analyze(a, s)).incomplete != null) catch |e| {
            std.debug.print("command: {s}\n", .{s});
            return e;
        };
    }
}

test "fuzz shell_analyze" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, s: *std.testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var buf: [512]u8 = undefined;
            _ = try analyze(arena.allocator(), buf[0..s.slice(&buf)]);
        }
    }.one, .{ .corpus = &.{
        "env -i A=1 timeout 5 sudo -u x sh -c 'rm -rf \"$X\" && {a,b}'",
        "xargs -0 -n1 bash -c \"$(cat <<E\nx\nE\n)\" < f",
        "GIT_DIR=x git -C a -c b=c log | tee >(cat) &",
    } });
}
