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
