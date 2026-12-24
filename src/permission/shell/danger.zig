//! Commands that destroy work and always need a question, whatever the allow
//! rules say. Follows QC `dangerousCommandDetection.ts`, but looks at parsed
//! arguments instead of text.

const std = @import("std");
const analyze = @import("analyze.zig");
const Exec = analyze.Exec;

/// What could go wrong, or null.
pub fn check(x: analyze.Analysis) ?[]const u8 {
    for (x.execs) |e| if (one(e)) |warning| return warning;
    return null;
}

fn is(e: Exec, i: usize, s: []const u8) bool {
    return i < e.words.len and std.mem.eql(u8, e.words[i].value, s);
}

fn has(e: Exec, list: []const []const u8) bool {
    for (e.args()) |w| if (analyze.oneOf(list, w.value)) return true;
    return false;
}

/// Whether a group of short options such as `-rf` contains one of `letters`.
fn short(e: Exec, letters: []const u8) bool {
    for (e.args()) |w| {
        const v = w.value;
        if (std.mem.eql(u8, v, "--")) return false;
        if (v.len > 1 and v[0] == '-' and v[1] != '-' and std.mem.findAny(u8, v[1..], letters) != null) return true;
    }
    return false;
}

fn one(e: Exec) ?[]const u8 {
    const Kind = enum { git, rm, kubectl, terraform, mysql, mariadb, psql, sqlite3, sqlcmd, python, python3, node, ruby, perl, php };
    switch (std.meta.stringToEnum(Kind, e.name) orelse return null) {
        .git => return git(e),
        .rm => {
            const recursive = short(e, "rR") or has(e, &.{"--recursive"});
            const force = short(e, "f") or has(e, &.{"--force"});
            if (recursive and force) return "may recursively force-remove files";
            if (recursive) return "may recursively remove files";
            if (force) return "may force-remove files";
        },
        .kubectl => if (has(e, &.{"delete"})) return "may delete Kubernetes resources",
        .terraform => if (has(e, &.{ "destroy", "-destroy" })) return "may destroy Terraform infrastructure",
        else => for (e.args()) |w| if (sql(w.value)) |warning| return warning,
    }
    return null;
}

/// Options in front of the git subcommand that take the next word.
const git_value_options = [_][]const u8{ "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env" };

/// The index of the subcommand.
pub fn gitCommand(e: Exec) usize {
    var i: usize = 1;
    while (i < e.words.len and e.words[i].value.len > 0 and e.words[i].value[0] == '-') : (i += 1) {
        if (analyze.oneOf(&git_value_options, e.words[i].value)) i += 1;
    }
    return i;
}

fn git(e_full: Exec) ?[]const u8 {
    const at = gitCommand(e_full);
    if (at >= e_full.words.len) return null;
    var e = e_full;
    e.words = e_full.words[at..];
    const Sub = enum { reset, push, clean, checkout, restore, stash, branch, commit, merge };
    switch (std.meta.stringToEnum(Sub, e.words[0].value) orelse return null) {
        .reset => if (has(e, &.{"--hard"})) return "may discard uncommitted changes",
        .push => {
            if (short(e, "f") or prefixed(e, "--force")) return "may overwrite remote history";
            if (has(e, &.{"--no-verify"})) return "may skip safety hooks";
        },
        .clean => if ((short(e, "f") or has(e, &.{"--force"})) and !short(e, "n") and !has(e, &.{"--dry-run"})) return "may permanently delete untracked files",
        .checkout, .restore => {
            const last = e.words[e.words.len - 1].value;
            if (e.words.len > 1 and (std.mem.eql(u8, last, ".") or std.mem.eql(u8, last, ":/"))) return "may discard all working tree changes";
        },
        .stash => if (is(e, 1, "drop") or is(e, 1, "clear")) return "may permanently remove stashed changes",
        .branch => if (short(e, "D") or (has(e, &.{ "--delete", "-d" }) and has(e, &.{ "--force", "-f" }))) return "may force-delete a branch",
        .commit => {
            if (option(e, "--no-verify")) return "may skip safety hooks";
            if (option(e, "--amend")) return "may rewrite the last commit";
        },
        .merge => if (has(e, &.{"--no-verify"})) return "may skip safety hooks",
    }
    return null;
}

fn prefixed(e: Exec, prefix: []const u8) bool {
    for (e.args()) |w| if (std.mem.startsWith(u8, w.value, prefix)) return true;
    return false;
}

/// Like `has`, but not inside a commit message.
fn option(e: Exec, name: []const u8) bool {
    var i: usize = 1;
    while (i < e.words.len) : (i += 1) {
        if (std.mem.eql(u8, e.words[i].value, name)) return true;
        if (analyze.oneOf(&.{ "-m", "--message", "-F", "--file", "--author", "--date" }, e.words[i].value)) i += 1;
    }
    return false;
}

fn sql(text: []const u8) ?[]const u8 {
    var previous: [2][]const u8 = .{ "", "" };
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n\"'`();");
    while (it.next()) |w| {
        const object = for ([_][]const u8{ "table", "database", "schema" }) |x| {
            if (std.ascii.eqlIgnoreCase(x, w)) break true;
        } else false;
        if (object and (std.ascii.eqlIgnoreCase(previous[1], "drop") or std.ascii.eqlIgnoreCase(previous[1], "truncate")))
            return "may drop or truncate database objects";
        if (std.ascii.eqlIgnoreCase(previous[0], "delete") and std.ascii.eqlIgnoreCase(previous[1], "from")) {
            const next = std.mem.trimStart(u8, text[it.index..], " \t");
            if (next.len == 0 or std.mem.findScalar(u8, ";\"'\n)", next[0]) != null) return "may delete all rows from a database table";
        }
        previous = .{ previous[1], w };
    }
    return null;
}

/// Fallback for commands `parse.zig` could not finish. Scans raw clauses for the
/// same destructive command shapes as `check` so unparsed syntax cannot bypass
/// dangerous-command confirmation under a broad Bash allow rule.
pub fn checkUnparsed(command: []const u8) ?[]const u8 {
    var has_sql_host = false;
    if (checkUnparsedDepth(command, 0, &has_sql_host)) |warning| return warning;
    if (has_sql_host) if (sql(command)) |warning| return warning;
    return null;
}

fn checkUnparsedDepth(command: []const u8, depth: u8, has_sql_host: *bool) ?[]const u8 {
    if (depth > 8) return null;
    var i: usize = 0;
    while (i < command.len) {
        const clause_start = i;
        var in_single = false;
        var in_double = false;
        while (i < command.len) : (i += 1) {
            const ch = command[i];
            if (ch == '\\' and !in_single and i + 1 < command.len) {
                i += 1;
                continue;
            }
            if (ch == '\'' and !in_double) {
                in_single = !in_single;
                continue;
            }
            if (ch == '"' and !in_single) {
                in_double = !in_double;
                continue;
            }
            if (!in_single and !in_double and (ch == ';' or ch == '\n' or ch == '|' or ch == '&')) break;
        }
        const clause = command[clause_start..i];
        if (scanClause(clause, depth, has_sql_host)) |warning| return warning;
        if (i < command.len) i += 1;
    }
    return null;
}

const sql_hosts = [_][]const u8{ "mysql", "mariadb", "psql", "sqlite3", "sqlcmd", "python", "python3", "node", "ruby", "perl", "php" };

const script_runners = [_][]const u8{ "sh", "bash", "zsh", "dash", "ksh", "fish", "eval", "watch", "parallel", "trap", "xargs" };

fn clauseToken(clause: []const u8, pos: *usize) ?struct { text: []const u8, quoted: u8 } {
    var i = pos.*;
    while (i < clause.len) {
        const ch = clause[i];
        if (std.mem.findScalar(u8, " \t\r(){}!`", ch) != null) {
            i += 1;
            continue;
        }
        if (ch == '$' and i + 1 < clause.len and clause[i + 1] == '(') {
            i += 2;
            continue;
        }
        if (ch == '#') {
            pos.* = clause.len;
            return null;
        }
        break;
    }
    if (i >= clause.len) {
        pos.* = clause.len;
        return null;
    }
    const ch = clause[i];
    if (ch == '\'' or ch == '"') {
        const q = ch;
        const start = i + 1;
        i += 1;
        while (i < clause.len) : (i += 1) {
            if (q == '"' and clause[i] == '\\' and i + 1 < clause.len) {
                i += 1;
                continue;
            }
            if (clause[i] == q) break;
        }
        const inner = clause[start..i];
        if (i < clause.len) i += 1;
        pos.* = i;
        return .{ .text = inner, .quoted = q };
    }
    const start = i;
    while (i < clause.len and std.mem.findScalar(u8, " \t\r(){}!`$'\"", clause[i]) == null) : (i += 1) {
        if (clause[i] == '\\' and i + 1 < clause.len) i += 1;
    }
    if (i == start) {
        // Standalone `$` not followed by `(`.
        i += 1;
        while (i < clause.len and std.mem.findScalar(u8, " \t\r(){}!`'\"", clause[i]) == null) : (i += 1) {
            if (clause[i] == '\\' and i + 1 < clause.len) i += 1;
        }
    }
    pos.* = i;
    return .{ .text = clause[start..i], .quoted = 0 };
}

fn scanSubstitutionsInDoubleQuote(text: []const u8, depth: u8, has_sql_host: *bool) ?[]const u8 {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (ch == '\\' and i + 1 < text.len) {
            i += 1;
            continue;
        }
        if (ch == '$' and i + 1 < text.len and text[i + 1] == '(') {
            const start = i + 2;
            var p_depth: usize = 0;
            var j = start;
            while (j < text.len) : (j += 1) {
                if (text[j] == '\\' and j + 1 < text.len) {
                    j += 1;
                    continue;
                }
                if (text[j] == '(') {
                    p_depth += 1;
                } else if (text[j] == ')') {
                    if (p_depth == 0) break;
                    p_depth -= 1;
                }
            }
            if (checkUnparsedDepth(text[start..j], depth + 1, has_sql_host)) |w| return w;
            i = j;
            continue;
        }
        if (ch == '`') {
            const start = i + 1;
            var j = start;
            while (j < text.len) : (j += 1) {
                if (text[j] == '\\' and j + 1 < text.len) {
                    j += 1;
                    continue;
                }
                if (text[j] == '`') break;
            }
            if (checkUnparsedDepth(text[start..j], depth + 1, has_sql_host)) |w| return w;
            i = j;
        }
    }
    return null;
}

fn scanClause(clause: []const u8, depth: u8, has_sql_host: *bool) ?[]const u8 {
    var has_script_runner = false;
    var quoted_payloads: [16][]const u8 = undefined;
    var quoted_count: usize = 0;
    var prev_tok: []const u8 = "";
    var pos: usize = 0;
    while (clauseToken(clause, &pos)) |tok| {
        if (tok.quoted == '"') {
            if (scanSubstitutionsInDoubleQuote(tok.text, depth, has_sql_host)) |w| return w;
        }
        if (tok.quoted != 0) {
            if (!isGitMessageFlag(prev_tok) and quoted_count < quoted_payloads.len) {
                quoted_payloads[quoted_count] = tok.text;
                quoted_count += 1;
            }
        } else {
            const base = analyze.baseName(tok.text);
            if (analyze.oneOf(&sql_hosts, base)) has_sql_host.* = true;
            if (analyze.oneOf(&script_runners, base)) has_script_runner = true;
            if (isWatchedDangerousCommand(base)) {
                var rest_buf: [64][]const u8 = undefined;
                var rest_n: usize = 0;
                var look = pos;
                while (rest_n < rest_buf.len) {
                    const next = clauseToken(clause, &look) orelse break;
                    rest_buf[rest_n] = next.text;
                    rest_n += 1;
                }
                if (evalWatchedCommand(base, rest_buf[0..rest_n])) |w| return w;
            }
        }
        prev_tok = tok.text;
    }
    if (has_script_runner) {
        for (quoted_payloads[0..quoted_count]) |inner| {
            if (checkUnparsedDepth(inner, depth + 1, has_sql_host)) |w| return w;
        }
    }
    return null;
}

fn isWatchedDangerousCommand(base: []const u8) bool {
    return analyze.oneOf(&.{ "rm", "kubectl", "terraform", "git" }, base);
}

fn isGitMessageFlag(tok: []const u8) bool {
    return analyze.oneOf(&.{ "-m", "--message", "-F", "--file", "--author", "--date" }, tok);
}

fn evalWatchedCommand(base: []const u8, rest: []const []const u8) ?[]const u8 {
    if (std.mem.eql(u8, base, "rm")) {
        var recursive = false;
        var force = false;
        for (rest) |arg| {
            if (std.mem.eql(u8, arg, "--")) break;
            if (std.mem.eql(u8, arg, "--recursive")) recursive = true;
            if (std.mem.eql(u8, arg, "--force")) force = true;
            if (arg.len > 1 and arg[0] == '-' and arg[1] != '-') {
                if (std.mem.findAny(u8, arg[1..], "rR") != null) recursive = true;
                if (std.mem.findScalar(u8, arg[1..], 'f') != null) force = true;
            }
        }
        if (recursive and force) return "may recursively force-remove files";
        if (recursive) return "may recursively remove files";
        if (force) return "may force-remove files";
    } else if (std.mem.eql(u8, base, "kubectl")) {
        for (rest) |arg| if (std.mem.eql(u8, arg, "delete")) return "may delete Kubernetes resources";
    } else if (std.mem.eql(u8, base, "terraform")) {
        for (rest) |arg| if (std.mem.eql(u8, arg, "destroy") or std.mem.eql(u8, arg, "-destroy")) return "may destroy Terraform infrastructure";
    } else if (std.mem.eql(u8, base, "git")) {
        return evalGitTokens(rest);
    }
    return null;
}

fn isRedirectToken(tok: []const u8) bool {
    if (tok.len == 0) return false;
    var i: usize = 0;
    while (i < tok.len and std.ascii.isDigit(tok[i])) i += 1;
    return i < tok.len and (tok[i] == '>' or tok[i] == '<');
}

fn isBareRedirectOp(tok: []const u8) bool {
    if (tok.len == 0) return false;
    var i: usize = 0;
    while (i < tok.len and std.ascii.isDigit(tok[i])) i += 1;
    const op = tok[i..];
    return analyze.oneOf(&.{ ">", ">>", ">|", "<", "<<", "<<-", "<<<", "<>", ">&", "<&" }, op);
}

fn evalGitTokens(args: []const []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < args.len and args[i].len > 0 and args[i][0] == '-') : (i += 1) {
        if (analyze.oneOf(&git_value_options, args[i])) i += 1;
    }
    if (i >= args.len) return null;
    const sub = args[i];
    const rest = args[i + 1 ..];
    const Sub = enum { reset, push, clean, checkout, restore, stash, branch, commit, merge };
    switch (std.meta.stringToEnum(Sub, sub) orelse return null) {
        .reset => for (rest) |w| if (std.mem.eql(u8, w, "--hard")) return "may discard uncommitted changes",
        .push => {
            for (rest) |w| {
                if (std.mem.startsWith(u8, w, "--force") or hasShortFlag(w, "f")) return "may overwrite remote history";
                if (std.mem.eql(u8, w, "--no-verify")) return "may skip safety hooks";
            }
        },
        .clean => {
            var force = false;
            var dry = false;
            for (rest) |w| {
                if (std.mem.eql(u8, w, "--")) break;
                if (std.mem.eql(u8, w, "--force") or hasShortFlag(w, "f")) force = true;
                if (std.mem.eql(u8, w, "--dry-run") or hasShortFlag(w, "n")) dry = true;
            }
            if (force and !dry) return "may permanently delete untracked files";
        },
        .checkout, .restore => {
            var last_arg: ?[]const u8 = null;
            var after_dash = false;
            var k: usize = 0;
            while (k < rest.len) : (k += 1) {
                const w = rest[k];
                if (isRedirectToken(w)) {
                    if (isBareRedirectOp(w)) k += 1;
                    continue;
                }
                if (!after_dash and std.mem.eql(u8, w, "--")) {
                    after_dash = true;
                    continue;
                }
                if (after_dash and (std.mem.eql(u8, w, ".") or std.mem.eql(u8, w, ":/")))
                    return "may discard all working tree changes";
                last_arg = w;
            }
            if (last_arg) |last| if (std.mem.eql(u8, last, ".") or std.mem.eql(u8, last, ":/"))
                return "may discard all working tree changes";
        },
        .stash => if (rest.len > 0 and (std.mem.eql(u8, rest[0], "drop") or std.mem.eql(u8, rest[0], "clear"))) return "may permanently remove stashed changes",
        .branch => {
            var del = false;
            var force = false;
            for (rest) |w| {
                if (std.mem.eql(u8, w, "--")) break;
                if (hasShortFlag(w, "D")) return "may force-delete a branch";
                if (std.mem.eql(u8, w, "--delete") or hasShortFlag(w, "d")) del = true;
                if (std.mem.eql(u8, w, "--force") or hasShortFlag(w, "f")) force = true;
            }
            if (del and force) return "may force-delete a branch";
        },
        .commit => {
            var k: usize = 0;
            while (k < rest.len) : (k += 1) {
                if (std.mem.eql(u8, rest[k], "--no-verify")) return "may skip safety hooks";
                if (std.mem.eql(u8, rest[k], "--amend")) return "may rewrite the last commit";
                if (isGitMessageFlag(rest[k])) k += 1;
            }
        },
        .merge => for (rest) |w| if (std.mem.eql(u8, w, "--no-verify")) return "may skip safety hooks",
    }
    return null;
}

fn hasShortFlag(w: []const u8, letters: []const u8) bool {
    return w.len > 1 and w[0] == '-' and w[1] != '-' and std.mem.findAny(u8, w[1..], letters) != null;
}

test "shell_permission danger" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "git reset --hard",          "git -C x reset --hard HEAD",    "git push -f",          "git push origin --force-with-lease", "git clean -fd",
        "git checkout -- .",         "git restore .",                 "git stash drop",       "git branch -D x",                    "git commit --no-verify -m x",
        "git commit --amend",        "rm -r a",                       "rm -f a",              "sudo rm -rf a",                      "echo x && rm -Rf y",
        "psql -c 'DROP TABLE x'",    "mysql -e \"delete from t;\"",   "kubectl delete pod x", "terraform destroy",                  "bash -c 'git reset --hard'",
        "find . -exec rm -f {} \\;", "git branch --delete --force x",
    }) |s| std.testing.expect(check(try analyze.analyze(a, s)) != null) catch |e| {
        std.debug.print("command: {s}\n", .{s});
        return e;
    };
    for ([_][]const u8{
        "echo \"git reset --hard\"", "git commit -m '--amend'", "rm a",                            "git clean -nfd",  "git push",
        "git checkout main",         "grep 'DROP TABLE' f",     "psql -c 'DELETE FROM t WHERE x'", "git branch -d x",
    }) |s| std.testing.expect(check(try analyze.analyze(a, s)) == null) catch |e| {
        std.debug.print("command: {s}\n", .{s});
        return e;
    };
}

test "shell_permission danger unparsed fallback" {
    for ([_][]const u8{
        "if [[ -f a ]]; then git reset --hard; fi",
        "if [[ -f a ]]; then git -C repo push --force-with-lease; fi",
        "case x in x) git clean -fd;; esac",
        "echo $((1+2)); git checkout -- .",
        "if [[ -f a ]]; then git checkout . 2>&1; fi",
        "if [[ -f a ]]; then git checkout -- . > /dev/null; fi",
        "if [[ -f a ]]; then git restore . # comment\nfi",
        "if [[ -f a ]]; then echo $(git reset --hard); fi",
        "if [[ -f a ]]; then echo `git reset --hard`; fi",
        "if [[ -f a ]]; then echo \"$(git reset --hard)\"; fi",
        "if [[ -f a ]]; then echo \"$(psql -c 'DROP TABLE x')\"; fi",
        "if [[ -f a ]]; then {git reset --hard;}; fi",
        "f() { git stash drop; }; f",
        "a=(1 2); git branch -D old",
        "if [[ -f a ]]; then git commit --amend -m x; fi",
        "if [[ -f a ]]; then git merge --no-verify main; fi",
        "if [[ -f a ]]; then kubectl delete pod x; fi",
        "if [[ -f a ]]; then terraform destroy; fi",
        "if [[ -f a ]]; then psql -c 'DROP TABLE x'; fi",
        "if [[ -f a ]]; then bash -c 'git reset --hard'; fi",
    }) |s| std.testing.expect(checkUnparsed(s) != null) catch |e| {
        std.debug.print("command: {s}\n", .{s});
        return e;
    };
    for ([_][]const u8{
        "if [[ -f a ]]; then echo yes; fi",
        "if [[ -f a ]]; then echo \"git reset --hard\"; fi",
        "if [[ -f a ]]; then git commit -m '--amend'; fi",
        "if [[ -f a ]]; then git clean -nfd; fi",
        "if [[ -f a ]]; then git status; fi",
        "if [[ -f a ]]; then echo 'DROP TABLE x'; fi",
        "echo $((1+2))",
    }) |s| std.testing.expect(checkUnparsed(s) == null) catch |e| {
        std.debug.print("command: {s}\n", .{s});
        return e;
    };
}
