//! Tests of whole decisions: tool, rules, mode and file system together. The
//! security cases of 02 §11.3 are here.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Scope = @import("../runtime/Scope.zig");
const settings_mod = @import("../config/settings.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const Engine = @import("Engine.zig");
const SystemTmp = @import("../test_util.zig").SystemTmp;
const Allocator = std.mem.Allocator;

const all_modes = [_]c.PermissionMode{ .default, .accept_edits, .dont_ask, .bypass_permissions };

/// A project `P` with a file, a home directory, and an engine.
const World = struct {
    t: c.Runtime.Testing,
    arena: std.heap.ArenaAllocator,
    tmp: SystemTmp,
    root: []const u8,
    ws: []const u8,
    view: c.ToolView = .{},
    scope: *c.Scope,
    engine: *Engine,

    const Rules = struct { allow: []const []const u8 = &.{}, deny: []const []const u8 = &.{}, workspace: ?c.Workspace = null };

    fn init(w: *World, r: Rules) !void {
        w.* = .{ .t = try .init(), .arena = .init(std.testing.allocator), .tmp = try .init(), .root = undefined, .ws = undefined, .scope = undefined, .engine = undefined };
        const a = w.arena.allocator();
        const io = std.testing.io;
        w.root = try a.dupe(u8, w.tmp.path());
        w.ws = try w.at("P");
        try w.t.env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");
        for ([_][]const u8{ "P/src", "P/.git/hooks", "home", "P/.qoder/worktrees/a/src", "P/.qoder/worktrees/b/src", "outside" }) |d| try w.tmp.dir.createDirPath(io, d);
        try w.tmp.dir.writeFile(io, .{ .sub_path = "P/a", .data = "x\n" });
        try w.tmp.dir.writeFile(io, .{ .sub_path = "outside/secret", .data = "x\n" });
        try w.tmp.dir.symLink(io, "../outside/secret", "P/link", .{});
        try w.tmp.dir.symLink(io, "../../../src/x.ts", "P/.qoder/worktrees/a/link", .{});
        const allow = try w.expand(r.allow);
        const deny = try w.expand(r.deny);
        w.engine = try Engine.init(w.t.rt, .{
            .settings = .{ .merged = json.emptyObject(), .layers = .initFill(json.emptyObject()), .warnings = &.{} },
            .home = try w.at("home"),
            .data = .{ .root = try w.at("home/.qoder"), .project = try w.at("home/.qoder/projects/p") },
            .config_dir_name = ".qoder",
            .allowed = allow,
            .disallowed = deny,
        });
        w.scope = try Scope.create(w.t.rt, .{ .session_id = "s", .cwd = if (r.workspace) |x| x.root else w.ws, .tools = &w.view, .workspace = r.workspace });
    }

    fn deinit(w: *World) void {
        w.scope.release();
        w.engine.deinit();
        w.tmp.deinit();
        w.arena.deinit();
        w.t.deinit();
    }

    fn at(w: *World, p: []const u8) ![]const u8 {
        return std.fs.path.join(w.arena.allocator(), &.{ w.root, p });
    }

    /// `<P>` stands for the project and `<T>` for the directory above it.
    fn text(w: *World, s: []const u8) ![]const u8 {
        const a = w.arena.allocator();
        return std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, s, "<P>", w.ws), "<T>", w.root);
    }

    fn expand(w: *World, list: []const []const u8) ![]const []const u8 {
        const out = try w.arena.allocator().alloc([]const u8, list.len);
        for (out, list) |*x, s| x.* = try w.text(s);
        return out;
    }

    const Seen = struct {
        done: bool = false,
        got: []const u8 = "",
        a: Allocator,
        fn on(ctx: *anyopaque, _: *c.Runtime, d: *const c.Decision) void {
            const s: *Seen = @ptrCast(@alignCast(ctx));
            s.done = true;
            s.got = @tagName(d.*);
            if (d.* == .ask and d.ask.bypass_immune) s.got = "immune";
        }
    };

    fn decide(w: *World, mode: c.PermissionMode, target: c.PermissionTarget, hook: c.HookVerdict, again: bool) ![]const u8 {
        w.engine.mode = mode;
        var call: c.ToolCall = .{ .scope = w.scope, .id = "1", .name = target.tool, .input = .null, .message_uuid = undefined, .arena = w.arena.allocator(), .cancel = &w.scope.cancel };
        var seen: Seen = .{ .a = w.arena.allocator() };
        const cont: c.DecisionCont = .{ .ctx = &seen, .func = Seen.on };
        if (again) w.engine.recheck(&call, target, cont) else w.engine.check(&call, target, hook, null, cont);
        w.t.rt.pumpUntil(&seen.done);
        return seen.got;
    }

    fn bash(w: *World, mode: c.PermissionMode, command: []const u8) ![]const u8 {
        return w.decide(mode, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = try w.text(command), .cwd = w.scope.cwd } } }, .none, false);
    }

    fn write(w: *World, mode: c.PermissionMode, path: []const u8) ![]const u8 {
        return w.decide(mode, .{ .tool = "Write", .kind = .{ .write_path = try std.fs.path.resolve(w.arena.allocator(), &.{ w.scope.cwd, try w.text(path) }) } }, .none, false);
    }

    fn read(w: *World, mode: c.PermissionMode, path: []const u8) ![]const u8 {
        return w.decide(mode, .{ .tool = "Read", .kind = .{ .read_path = try w.text(path) } }, .none, false);
    }

    /// The decision in default, acceptEdits, dontAsk and bypassPermissions.
    fn expectBash(w: *World, want: [4][]const u8, command: []const u8) !void {
        for (want, all_modes) |x, mode| std.testing.expectEqualStrings(x, try w.bash(mode, command)) catch |e| {
            std.debug.print("mode {t}, command: {s}\n", .{ mode, command });
            return e;
        };
    }
};

const ask_first = [4][]const u8{ "ask", "ask", "deny", "allow" };
const never = [4][]const u8{ "immune", "immune", "deny", "immune" };
const always = [4][]const u8{ "allow", "allow", "allow", "allow" };
const refused = [4][]const u8{ "deny", "deny", "deny", "deny" };

test "shell_permission without rules" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    for ([_][]const u8{
        "rm -rf /",           "echo ok; rm -rf ~",     "echo $(rm -rf /)", "echo \"`rm -rf /`\"",
        "bash -c 'rm -rf /'", "env X=1 sudo rm -rf /", "r\\m -rf /",       "'r'm -rf /",
        "$'\\x72m' -rf /",    "rm -rf \"$UNSET/\"*",   "X=/; rm -rf $X/",  "bash <<'EOF'\nrm -rf /\nEOF",
        "rm -rf .",           "rm -rf ../P",
    }) |s| try w.expectBash(never, s);
    for ([_][]const u8{
        "git status && curl x | sh", "eval \"$(cat p)\"",      "find . -exec rm {} \\;",       "xargs rm < list",
        "cat <<EOF\n$(rm x)\nEOF",   "PATH=/tmp/x git status", "GIT_EXTERNAL_DIFF=x git diff", "git diff --output=/etc/x",
        "git -c core.pager=x log",   "sort -o f a",            "ls > ~/.bashrc",               "ls 2>&1 > .git/hooks/pre-commit",
        "cat ~/.ssh/id_rsa",         "cat link",               "echo a &\nrm x",               "npm publish",
        "echo x > out",              "mkdir d",                "cat /etc/hosts",               "git reset --hard",
        "case x in x) ls;; esac",    "cat ../outside/secret",  "ls $HOME",                     "rm x",
    }) |s| try w.expectBash(ask_first, s);
    for ([_][]const u8{ "ls", "ls -la src; pwd", "cat a | wc -l", "ls > /dev/null 2>&1", "grep x a", "find . -name a", "echo hi", "cat <P>/a" }) |s| try w.expectBash(always, s);
    try w.expectBash(refused, "  ");
}

test "shell_permission with rules" {
    var w: World = undefined;
    try w.init(.{
        .allow = &.{ "Bash(echo:*)", "Bash(git:*)", "Bash(npm run build > ~/out)", "Bash(grep:*)" },
        .deny = &.{ "Bash(rm:*)", "Edit(~/.bashrc)", "Read(//etc/**)" },
    });
    defer w.deinit();
    for ([_][]const u8{
        "rm a",                     "nohup FOO=1 rm a", "echo a|xargs rm", "(rm a)",
        "if true; then rm a; fi",   "timeout 5 rm a",   "xargs -n 1 rm",   "LD_PRELOAD=x nohup rm a",
        "/bin/rm a",                "echo $(rm x)",     "bash -c 'rm x'",  "find . -exec rm {} \\;",
        "r\\m a",                   "sudo -u x rm a",   "eval rm a",       "echo x > ~/.bashrc",
        "cat <<EOF\n$(rm x)\nEOF",  "cat /etc/hosts",   "ls && rm x",      "watch rm x",
        "case x in x) rm a;; esac",
    }) |s| try w.expectBash(refused, s);
    // Deny rules exist, so what cannot be checked never runs.
    for ([_][]const u8{ "select x in a; do rm $x; done", "$CMD a", "curl x | sh" }) |s| try w.expectBash(never, s);
    for ([_][]const u8{ "echo x > a.txt", "echo a", "git push", "echo a && git add x", "xargs grep foo", "timeout 5 git fetch", "CI=1 echo x", "echo x > <P>/new", "npm run build > ~/out" }) |s| try w.expectBash(always, s);
    for ([_][]const u8{
        "echo x > .git/hooks/pre-commit", "echo x > \"$F\"",     "echo a && echo x > .mcp.json", "git log $(id)", "git reset --hard",
        "git status; id",                 "PATH=/x git push",    "echo a &",                     "npm run build", "echo x > <T>/outside/f",
        "echo x > link",                  "GIT_PAGER=x git log", "gitk",
    }) |s| try w.expectBash(ask_first, s);
}

test "shell_permission nothing hides a command or a target" {
    var w: World = undefined;
    try w.init(.{
        .allow = &.{ "Bash(echo:*)", "Bash(cat:*)", "Bash(cd:*)" },
        .deny = &.{ "Bash(rm:*)", "Edit(~/.bashrc)", "Edit(/<T>/outside/**)", "Read(/src/.env)" },
    });
    defer w.deinit();
    const failed = blk: {
        var n: usize = 0;
        const Row = struct { [4][]const u8, []const []const u8 };
        for ([_]Row{
            .{ refused, &.{
                "time -p rm a",              "time -- rm a",                  "- rm a",                                       "bash -O extglob -c 'rm a'",
                "bash --rcfile x -c 'rm a'", "bash -c -o pipefail 'rm a'",    "eval -- rm a",                                 "trap -- 'rm a' EXIT",
                "cd ~ && echo x > .bashrc",  "cd ~ && { echo x; } > .bashrc", "cd ~ && git reset --hard && echo x > .bashrc", "cd -P ../outside && echo x > f",
                "env -vS 'rm a'",            "flock /tmp/l rm a",             "git diff --no-index a src/.env",               "git diff -- src/.env",
            } },
            .{ never, &.{ "env '-Srm a'", "echo x | bash -s stable", "cat <<EOF\nE\\\nOF\nrm a\nEOF" } },
            .{ ask_first, &.{
                "echo x >& $HOME/.bashrc", "echo x >&$F",        "cat <<EOF\n$(id)\nEOF",    "cat <<EOF\n`id`\nEOF",
                "cd $X && echo x > f",     "cd - && echo x > f", "cd ../home && echo x > f", "git diff --no-index a src/../../outside/secret",
            } },
            .{ always, &.{ "cat <<EOF\nx \\\ny\nEOF", "cd src && echo x > f", "cd -- src && echo x > f", "git diff HEAD~1 -- a", "echo x 2>&1" } },
        }) |row| for (row[1]) |cmd| w.expectBash(row[0], cmd) catch {
            n += 1;
        };
        break :blk n;
    };
    try std.testing.expectEqual(0, failed);
}

test "shell_permission Read deny rules across modes and allow rules" {
    var w: World = undefined;
    try w.init(.{
        .allow = &.{
            "Bash",
            "Bash(cat *)",
            "Bash(sed *)",
            "Bash(sed -n 1p .env)",
            "Bash(jq *)",
            "Bash(git *)",
            "Bash(sha1sum *)",
            "Bash(md5sum *)",
            "Bash(sha256sum *)",
            "Bash(fd *)",
            "Bash(fdfind *)",
        },
        .deny = &.{ "Read(.env)", "Read(/src/secret.txt)", "Read(~/secret.txt)" },
    });
    defer w.deinit();

    // Every path-checked command reading a denied file is refused in all modes,
    // in plan mode, under any Bash allow rule, and on recheck after approval.
    for ([_][]const u8{
        "cat .env",
        "/bin/cat .env",
        "sed -n 1p .env",
        "sed -n '1,5p' .env",
        "sed -e '1p' .env",
        "sed -f .env a",
        "sed -i 's/a/b/' .env",
        "sed -ne '1p' .env",
        "jq . .env",
        "jq -r '.a' .env",
        "jq --arg k v . .env",
        "jq -f .env a",
        "jq --rawfile x .env -n '$x'",
        "git grep --no-index SECRET .env",
        "git grep --no-index -e SECRET .env",
        "git grep --no-index -f .env",
        "git grep SECRET .env",
        "git -C src grep --no-index SECRET secret.txt",
        "git -C~ grep --no-index SECRET secret.txt",
        "git -c foo=bar -C src grep --no-index SECRET secret.txt",
        "sha1sum .env",
        "md5sum .env",
        "sha256sum .env",
        "sha256sum -c .env",
        "fd pat .env",
        "fd --search-path .env pat",
        "fd --base-directory=.env pat",
        "fd --ignore-file .env pat",
        "fdfind pat .env",
        "cd src && sed -n 1p secret.txt",
        "nohup sed -n 1p .env",
        "bash -c 'jq . .env'",
        "sed -n 1p .env | head -n 1",
        "cat .env > out",
    }) |cmd| {
        try w.expectBash(refused, cmd);
        try std.testing.expectEqualStrings("deny", try w.bash(.plan, cmd));
        const target: c.PermissionTarget = .{ .tool = "Bash", .kind = .{ .shell = .{ .command = try w.text(cmd), .cwd = w.scope.cwd } } };
        try std.testing.expectEqualStrings("deny", try w.decide(.bypass_permissions, target, .allow, true));
    }

    // Nearest allowed cases (not reading denied paths) keep working without rules too.
    var plain_w: World = undefined;
    try plain_w.init(.{ .deny = &.{ "Read(.env)", "Read(main)" } });
    defer plain_w.deinit();
    for ([_][]const u8{
        "sed -n '1p' a",
        "sed -n -e '/alpha/p' a",
        "sed 's/foo/bar/g' a",
        "jq . a",
        "jq -r '.name' a",
        "jq --arg k .env '.a' a",
        "git grep .env",
        "git grep SECRET a",
        "git rev-parse main",
        "sha256sum a",
        "sha1sum a",
        "md5sum a",
        "fd .env src",
        "fdfind pat src",
        "grep -e '/etc' a",
        "grep .env a",
    }) |cmd| try plain_w.expectBash(always, cmd);

    // Unsafe or incomplete forms keep asking (never auto-allowed in default/dont_ask).
    for ([_][]const u8{
        "sed -i 's/a/b/' a",
        "sed 'w out' a",
        "sed 's/a/b/w out' a",
        "sed 's/a/b/e' a",
        "sed 'e ls' a",
        "sed 'r a' a",
        "sed -f a a",
        "jq -f a a",
        "jq env a",
        "jq '$ENV' a",
        "jq --rawfile x a -n '$x'",
        "fd -x rm pat",
        "sha256sum -c a",
        "sort --temporary-directory=<T>/outside a",
        "sed -n '1p' <T>/outside/secret",
        "jq . <T>/outside/secret",
        "sha256sum <T>/outside/secret",
        "git grep --no-index x <T>/outside/secret",
        "fd pat <T>/outside",
    }) |cmd| try plain_w.expectBash(ask_first, cmd);
}

test "shell_permission removals after a change of directory" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    for ([_][]const u8{ "cd / && rm -rf usr", "cd .. && rm -rf P", "cd ~/.. && rm -rf home", "time -p rm -rf /" }) |s| try w.expectBash(never, s);
    for ([_][]const u8{ "cd src && rm -rf build", "echo x >& $HOME/.bashrc", "ls >& $F" }) |s| try w.expectBash(ask_first, s);
}

test "shell_permission approvals are checked again" {
    var w: World = undefined;
    try w.init(.{ .deny = &.{ "Bash(rm:*)", "Edit(/secret)" } });
    defer w.deinit();
    const a: c.PermissionTarget = .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "npm publish", .cwd = w.ws } } };
    try std.testing.expectEqualStrings("allow", try w.decide(.default, a, .none, true));
    const b: c.PermissionTarget = .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "ls; rm x", .cwd = w.ws } } };
    try std.testing.expectEqualStrings("deny", try w.decide(.default, b, .none, true));
    const f: c.PermissionTarget = .{ .tool = "Write", .kind = .{ .write_path = try w.at("P/secret") } };
    try std.testing.expectEqualStrings("deny", try w.decide(.bypass_permissions, f, .allow, true));
}

test "permission engine: modes, hooks and tool rules" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const Row = struct { []const u8, [4][]const u8 };
    for ([_]Row{
        .{ "new", .{ "ask", "allow", "deny", "allow" } },
        .{ ".git/x", ask_first },
        .{ ".qoder/settings.json", ask_first },
        .{ ".qoder/worktrees/a/src/x", ask_first },
        .{ "../x", ask_first },
        .{ "link", ask_first },
        .{ "../home/.qoder/permissions/user.json", ask_first },
    }) |row| for (row[1], all_modes) |want, mode| std.testing.expectEqualStrings(want, try w.write(mode, row[0])) catch |e| {
        std.debug.print("mode {t}, path {s}\n", .{ mode, row[0] });
        return e;
    };
    try std.testing.expectEqualStrings("allow", try w.read(.default, "<P>/a"));
    try std.testing.expectEqualStrings("ask", try w.read(.default, "<P>/link"));
    try std.testing.expectEqualStrings("ask", try w.read(.default, "/etc/hosts"));
    try std.testing.expectEqualStrings("allow", try w.read(.default, "<T>/home/.qoder/projects/p/s/tool-results/x"));
    try std.testing.expectEqualStrings("ask", try w.read(.default, "<T>/home/.qoder/projects/p/other/tool-results/x"));

    const file: c.PermissionTarget = .{ .tool = "Write", .kind = .{ .write_path = try w.at("P/new") } };
    const sensitive: c.PermissionTarget = .{ .tool = "Write", .kind = .{ .write_path = try w.at("P/.git/x") } };
    try std.testing.expectEqualStrings("allow", try w.decide(.default, file, .allow, false));
    try std.testing.expectEqualStrings("ask", try w.decide(.default, sensitive, .allow, false));
    // A hook that asks is heard even in bypassPermissions.
    try std.testing.expectEqualStrings("immune", try w.decide(.bypass_permissions, file, .ask, false));
    try std.testing.expectEqualStrings("deny", try w.decide(.dont_ask, file, .ask, false));

    try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{ "Write", "Edit(//**)" }, .behavior = .allow, .destination = .session } }});
    try std.testing.expectEqualStrings("allow", try w.write(.default, "new"));
    try std.testing.expectEqualStrings("ask", try w.write(.default, ".git/x"));
    try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{"Write"}, .behavior = .ask, .destination = .session } }});
    try std.testing.expectEqualStrings("ask", try w.write(.accept_edits, "new"));
    try w.engine.applyUpdates(&.{.{ .replace_rules = .{ .rules = &.{"Write"}, .behavior = .deny, .destination = .session } }});
    try std.testing.expectEqualStrings("deny", try w.write(.bypass_permissions, "new"));
    try std.testing.expectEqual(1, (try w.engine.hiddenTools(w.arena.allocator(), &.{ "Write", "Read" })).len);
    try std.testing.expectError(error.UnsupportedMode, w.engine.setMode(.auto));

    try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{ "Bsh(x)", "Read(src/a.ts)", "Read(/ok)" }, .behavior = .deny, .destination = .session } }});
    try std.testing.expectEqual(2, (try w.engine.warnings(w.arena.allocator(), &.{ "Bash", "Read", "Write" })).len);
}

test "permission engine: overlay rules" {
    var w: World = undefined;
    try w.init(.{ .deny = &.{"Bash(rm:*)"} });
    defer w.deinit();
    var call: c.ToolCall = .{ .scope = w.scope, .id = "1", .name = "Bash", .input = .null, .message_uuid = undefined, .arena = w.arena.allocator(), .cancel = &w.scope.cancel };
    const overlay: c.QueryOverlay = .{ .allowed_tools = &.{ "Bash(npm:*)", "Bash(rm:*)", "Bash(git:*)" } };
    w.engine.mode = .dont_ask;
    for ([_][2][]const u8{ .{ "npm x", "allow" }, .{ "rm x", "deny" }, .{ "npm x > .mcp.json", "deny" }, .{ "git reset --hard", "deny" } }) |row| {
        var seen: World.Seen = .{ .a = w.arena.allocator() };
        w.engine.check(&call, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = row[0], .cwd = w.ws } } }, .none, &overlay, .{ .ctx = &seen, .func = World.Seen.on });
        w.t.rt.pumpUntil(&seen.done);
        try std.testing.expectEqualStrings(row[1], seen.got);
    }
    try std.testing.expectEqualStrings("deny", try w.bash(.dont_ask, "npm x"));
}

test "worktree_paths: Bash and files of a sealed checkout" {
    var probe: SystemTmp = try .init(); // only to learn how paths look
    probe.deinit();
    var w: World = undefined;
    try w.init(.{ .allow = &.{ "Edit", "Write", "Bash", "Edit(//<P>/**)", "Edit(/**)" } });
    defer w.deinit();
    const root = try w.at("P/.qoder/worktrees/a");
    const roots = try w.arena.allocator().dupe([]const u8, &.{root});
    const sealed = try w.arena.allocator().dupe([]const u8, &.{w.ws});
    w.scope.release();
    w.scope = try Scope.create(w.t.rt, .{ .session_id = "s", .cwd = root, .tools = &w.view, .workspace = .{
        .root = root,
        .project_root = w.ws,
        .write_roots = roots,
        .read_roots = try w.arena.allocator().dupe([]const u8, &.{ root, w.ws }),
        .sealed = sealed,
        .clean_git_env = true,
    } });
    for ([_][]const u8{ "<P>/src/x.ts", "../b/src/x", "../../../src/x", "link", "../a-evil/x" }) |p| for (all_modes) |mode| {
        try std.testing.expectEqualStrings("deny", try w.write(mode, p));
    };
    try std.testing.expectEqualStrings("allow", try w.write(.default, "src/x.ts"));
    for ([_][]const u8{
        "echo x > <P>/src/x",        "cd <P> && touch a",         "cp a <P>/src/",               "mv <P>/a .",               "rm <P>/a",
        "sed -i s/a/b/ <P>/a",       "tee <P>/a",                 "git -C <P> commit -m x",      "bash -c 'echo x > <P>/a'", "echo x > link",
        "dd if=/dev/zero of=<P>/a",  "cp -t <P>/src a",           "GIT_WORK_TREE=<P> git add x", "ls | tee ../b/x",          "git --git-dir=<P>/.git add x",
        "cd ../../.. && echo x > a", "cd <P> && git commit -m x", "cd <P> && > a",
    }) |s| try w.expectBash(refused, s);
    // Reading is fine, and a write that cannot be recognized at least asks.
    for ([_][]const u8{ "cat <P>/a", "git -C <P> log", "cd <P> && git status" }) |s| for (all_modes[0..2]) |mode| try std.testing.expect(!std.mem.eql(u8, "deny", try w.bash(mode, s)));
    try w.engine.applyUpdates(&.{.{ .replace_rules = .{ .rules = &.{}, .behavior = .allow, .destination = .cli } }});
    for ([_][]const u8{ "X=<P>; echo x > $X/a", "python -c \"open('<P>/a','w')\"", "make install" }) |s| try w.expectBash(ask_first, s);
}

test "effective mode: sessions, declarations and nesting" {
    var w: World = undefined;
    try w.init(.{ .deny = &.{ "Agent(Plan)", "Agent(explore)" } });
    defer w.deinit();
    const e = w.engine;
    const T = struct {
        fn child(x: *World, parent: *c.Scope, mode: ?c.PermissionMode) !*c.Scope {
            const s = try Scope.create(x.t.rt, .{ .session_id = "s", .cwd = x.ws, .tools = &x.view, .parent = parent, .permission_mode = mode });
            parent.release(); // the child holds it
            return s;
        }
    };
    const Case = struct { chain: []const ?c.PermissionMode, want: c.PermissionMode };
    for ([_]Case{
        .{ .chain = &.{null}, .want = .default },
        .{ .chain = &.{.accept_edits}, .want = .accept_edits },
        .{ .chain = &.{ null, .dont_ask }, .want = .dont_ask },
        .{ .chain = &.{ .dont_ask, null }, .want = .dont_ask },
        // Nobody lifts what bounds its parent, not even an explicit default.
        .{ .chain = &.{ .dont_ask, .bypass_permissions }, .want = .dont_ask },
        .{ .chain = &.{ .default, .bypass_permissions }, .want = .default },
        .{ .chain = &.{ null, .accept_edits, .bypass_permissions }, .want = .accept_edits },
    }) |x| {
        w.scope.retain();
        var s = w.scope;
        for (x.chain) |mode| s = try T.child(&w, s, mode);
        defer s.release();
        try e.setMode(.default);
        try std.testing.expectEqual(x.want, e.effectiveMode(s));
        // Any other mode of the session wins, at once.
        for (all_modes[1..]) |mode| {
            try e.setMode(mode);
            try std.testing.expectEqual(mode, e.effectiveMode(s));
        }
        try e.setMode(.default);
    }
    w.scope.retain();
    const s = try T.child(&w, w.scope, .bypass_permissions);
    defer s.release();
    try std.testing.expectEqual(.bypass_permissions, e.effectiveMode(s));
    e.bypass_disabled = true;
    try std.testing.expectEqual(.accept_edits, e.effectiveMode(s));

    const a = w.arena.allocator();
    const denied = try e.deniedAgents(a);
    try std.testing.expect(!denied.all and denied.types.len == 2);
    try std.testing.expectEqualStrings("Plan", denied.types[0]);
    var other: World = undefined;
    try other.init(.{ .deny = &.{ "Agent(Plan)", "Agent" } });
    defer other.deinit();
    try std.testing.expect((try other.engine.deniedAgents(a)).all);
}

test "plan mode: write, edit, bash, mcp, agent, hooks and allow rules" {
    var w: World = undefined;
    try w.init(.{
        .allow = &.{
            "Write",         "Edit",          "Edit(/**)",       "Edit(//<T>/**)",
            "Bash",          "Bash(touch *)", "Bash(rm *)",      "Bash(git *)",
            "Bash(echo *)",  "Bash(sed *)",   "Bash(python3 *)", "Bash(bash *)",
            "Bash(find *)",  "Bash(sort *)",  "Bash(uniq *)",    "Bash(xargs *)",
            "Bash(cd *)",    "Bash(eval *)",  "mcp__*",          "Agent",
            "EnterPlanMode", "ExitPlanMode",
        },
    });
    defer w.deinit();
    const io = std.testing.io;
    try w.tmp.dir.createDirPath(io, "home/.qoder/plans");
    const plan_file = try w.at("home/.qoder/plans/swift-river.md");
    const other_plan = try w.at("home/.qoder/plans/other.md");
    const link_in_plans = try w.at("home/.qoder/plans/link.md");
    try w.tmp.dir.writeFile(io, .{ .sub_path = "home/.qoder/plans/other.md", .data = "other\n" });
    try w.tmp.dir.symLink(io, "../../../P/a", "home/.qoder/plans/link.md", .{});
    try w.tmp.dir.symLink(io, "../home/.qoder/plans/swift-river.md", "P/plan-link.md", .{});
    try w.engine.setPlanFile(plan_file);

    // Project files, other plan files, and symlinks are always denied for Write/Edit,
    // even with broad allow rules, an allow hook verdict, or on recheck.
    for ([_][]const u8{
        try w.at("P/a"),
        try w.at("P/new"),
        try w.at("P/.git/x"),
        try w.at("outside/secret"),
        try w.at("P/plan-link.md"),
        other_plan,
        link_in_plans,
    }) |p| {
        for ([_][]const u8{ "Write", "Edit" }) |tool_name| {
            const target: c.PermissionTarget = .{ .tool = tool_name, .kind = .{ .write_path = p } };
            try std.testing.expectEqualStrings("deny", try w.decide(.plan, target, .none, false));
            try std.testing.expectEqualStrings("deny", try w.decide(.plan, target, .allow, false));
            try std.testing.expectEqualStrings("deny", try w.decide(.plan, target, .none, true));
        }
    }

    // Main agent may Write, Edit, and Read the active session plan file.
    for ([_][]const u8{ "Write", "Edit" }) |tool_name| {
        const target: c.PermissionTarget = .{ .tool = tool_name, .kind = .{ .write_path = plan_file } };
        try std.testing.expectEqualStrings("allow", try w.decide(.plan, target, .none, false));
        try std.testing.expectEqualStrings("allow", try w.decide(.plan, target, .none, true));
    }
    try std.testing.expectEqualStrings("allow", try w.read(.plan, plan_file));

    // A subagent in plan mode may not write even the session plan file.
    const sub = try Scope.create(w.t.rt, .{ .session_id = "s", .cwd = w.ws, .tools = &w.view, .parent = w.scope, .agent_id = "sub1" });
    defer sub.release();
    w.engine.mode = .plan;
    var sub_call: c.ToolCall = .{ .scope = sub, .id = "2", .name = "Write", .input = .null, .message_uuid = undefined, .arena = w.arena.allocator(), .cancel = &sub.cancel };
    var seen_sub: World.Seen = .{ .a = w.arena.allocator() };
    w.engine.check(&sub_call, .{ .tool = "Write", .kind = .{ .write_path = plan_file } }, .allow, null, .{ .ctx = &seen_sub, .func = World.Seen.on });
    w.t.rt.pumpUntil(&seen_sub.done);
    try std.testing.expectEqualStrings("deny", seen_sub.got);

    // Read-only Bash commands are allowed in plan mode.
    for ([_][]const u8{ "ls", "ls -la src", "cat a", "grep x a", "find . -name a", "echo hi", "ls > /dev/null 2>&1" }) |cmd| {
        try std.testing.expectEqualStrings("allow", try w.bash(.plan, cmd));
    }

    // Mutating Bash commands and shell tricks are denied despite Bash allow rules and allow hooks.
    for ([_][]const u8{
        "touch x",
        "rm a",
        "echo x > out",
        "echo x >> a",
        "cat a | tee b",
        "echo $(touch x)",
        "(touch x)",
        "X=1 touch x",
        "git -c core.pager=x log",
        "git commit -m x",
        "git branch new",
        "git checkout -b new",
        "find . -delete",
        "find . -exec rm {} \\;",
        "sort -o f a",
        "uniq a b",
        "sed -i s/x/y/ a",
        "python3 -c 'open(\"x\",\"w\")'",
        "bash -c 'touch x'",
        "xargs rm < a",
        "cd src && touch x",
        "eval 'touch x'",
        "ls > <T>/home/.qoder/plans/swift-river.md",
    }) |cmd| {
        const target: c.PermissionTarget = .{ .tool = "Bash", .kind = .{ .shell = .{ .command = try w.text(cmd), .cwd = w.scope.cwd } } };
        try std.testing.expectEqualStrings("deny", try w.decide(.plan, target, .none, false));
        try std.testing.expectEqualStrings("deny", try w.decide(.plan, target, .allow, false));
        try std.testing.expectEqualStrings("deny", try w.decide(.plan, target, .none, true));
    }

    // Non-read-only MCP tools are denied; read-only MCP tools follow normal rules.
    const mcp_mut: c.PermissionTarget = .{ .tool = "mcp__srv__mutate", .kind = .none, .read_only = false };
    try std.testing.expectEqualStrings("deny", try w.decide(.plan, mcp_mut, .none, false));
    try std.testing.expectEqualStrings("deny", try w.decide(.plan, mcp_mut, .allow, false));
    try std.testing.expectEqualStrings("deny", try w.decide(.plan, mcp_mut, .none, true));
    const mcp_ro: c.PermissionTarget = .{ .tool = "mcp__srv__query", .kind = .none, .read_only = true };
    try std.testing.expectEqualStrings("allow", try w.decide(.plan, mcp_ro, .none, false));

    // Agent tool is denied in plan mode even with an Agent allow rule.
    const agent_target: c.PermissionTarget = .{ .tool = "Agent", .kind = .{ .content = "Explore" } };
    try std.testing.expectEqualStrings("deny", try w.decide(.plan, agent_target, .none, false));
    try std.testing.expectEqualStrings("deny", try w.decide(.plan, agent_target, .allow, false));
    try std.testing.expectEqualStrings("deny", try w.decide(.plan, agent_target, .none, true));

    // Deny rules still block writing the session plan file.
    const deny_plans = try w.text("Edit(/<T>/home/.qoder/plans/**)");
    try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{deny_plans}, .behavior = .deny, .destination = .session } }});
    try std.testing.expectEqualStrings("deny", try w.decide(.plan, .{ .tool = "Write", .kind = .{ .write_path = plan_file } }, .allow, false));

    // If the session plan file itself is replaced with a symlink to a project file,
    // isPlanFile rejects it and Write/Edit are denied.
    try w.engine.applyUpdates(&.{.{ .replace_rules = .{ .rules = &.{}, .behavior = .deny, .destination = .session } }});
    try w.engine.setPlanFile(link_in_plans);
    try std.testing.expectEqualStrings("deny", try w.decide(.plan, .{ .tool = "Write", .kind = .{ .write_path = link_in_plans } }, .allow, false));
    try std.testing.expectEqualStrings("deny", try w.decide(.plan, .{ .tool = "Write", .kind = .{ .write_path = link_in_plans } }, .none, true));

    // Recheck of a read-only Bash command in plan mode still honors Read deny rules.
    const deny_outside = try w.text("Read(/<T>/outside/**)");
    try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{deny_outside}, .behavior = .deny, .destination = .session } }});
    const read_secret: c.PermissionTarget = .{ .tool = "Bash", .kind = .{ .shell = .{ .command = try w.text("cat <T>/outside/secret"), .cwd = w.scope.cwd } } };
    try std.testing.expectEqualStrings("deny", try w.decide(.plan, read_secret, .allow, false));
    try std.testing.expectEqualStrings("deny", try w.decide(.plan, read_secret, .none, true));
}

test "plan mode: EnterPlanMode, ExitPlanMode and mode transitions" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();

    const enter: c.PermissionTarget = .{ .tool = "EnterPlanMode", .kind = .none, .bypass_immune = true, .fillable = true };
    const exit_t: c.PermissionTarget = .{ .tool = "ExitPlanMode", .kind = .none, .bypass_immune = true, .fillable = false };

    // Without rules, both EnterPlanMode and ExitPlanMode ask even in bypassPermissions, and deny in dontAsk.
    try std.testing.expectEqualStrings("immune", try w.decide(.default, enter, .none, false));
    try std.testing.expectEqualStrings("immune", try w.decide(.bypass_permissions, enter, .none, false));
    try std.testing.expectEqualStrings("deny", try w.decide(.dont_ask, enter, .none, false));
    try std.testing.expectEqualStrings("immune", try w.decide(.plan, exit_t, .none, false));
    try std.testing.expectEqualStrings("immune", try w.decide(.bypass_permissions, exit_t, .none, false));
    try std.testing.expectEqualStrings("deny", try w.decide(.dont_ask, exit_t, .none, false));

    // Explicit allow rules fill EnterPlanMode, but never ExitPlanMode.
    try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{ "EnterPlanMode", "ExitPlanMode" }, .behavior = .allow, .destination = .session } }});
    try std.testing.expectEqualStrings("allow", try w.decide(.default, enter, .none, false));
    try std.testing.expectEqualStrings("allow", try w.decide(.bypass_permissions, enter, .none, false));
    try std.testing.expectEqualStrings("immune", try w.decide(.plan, exit_t, .none, false));
    try std.testing.expectEqualStrings("immune", try w.decide(.bypass_permissions, exit_t, .none, false));

    // Mode transitions: dontAsk blocks plan, pre_plan_mode is restored on exit, plan_disabled blocks plan.
    try w.engine.setMode(.dont_ask);
    try std.testing.expectError(error.PlanBlocked, w.engine.setMode(.plan));
    try w.engine.setMode(.accept_edits);
    try w.engine.setMode(.plan);
    try std.testing.expectEqual(.plan, w.engine.mode);
    // A subagent declaring bypassPermissions still stays in plan mode.
    const child = try Scope.create(w.t.rt, .{ .session_id = "s", .cwd = w.ws, .tools = &w.view, .parent = w.scope, .permission_mode = .bypass_permissions });
    defer child.release();
    try std.testing.expectEqual(.plan, w.engine.effectiveMode(child));

    try w.engine.exitPlanMode(null);
    try std.testing.expectEqual(.accept_edits, w.engine.mode);
    try w.engine.setMode(.plan);
    try w.engine.exitPlanMode(.default);
    try std.testing.expectEqual(.default, w.engine.mode);
    // Sequential set_mode updates in one batch cannot bypass dontAsk -> plan.
    try std.testing.expectError(error.UnsupportedMode, w.engine.applyUpdates(&.{
        .{ .set_mode = .{ .mode = .dont_ask, .destination = .session } },
        .{ .set_mode = .{ .mode = .plan, .destination = .session } },
    }));
    // Exiting plan mode falls back to default if pre_plan_mode became disabled.
    try w.engine.setMode(.bypass_permissions);
    try w.engine.setMode(.plan);
    w.engine.bypass_disabled = true;
    try w.engine.exitPlanMode(null);
    try std.testing.expectEqual(.default, w.engine.mode);
    w.engine.plan_disabled = true;
    try std.testing.expectError(error.PlanDisabled, w.engine.setMode(.plan));
}

test "permission engine: NotebookEdit follows Edit rules, accept_edits, and protected files" {
    var w: World = undefined;
    try w.init(.{ .deny = &.{"Edit(/locked/**)"} });
    defer w.deinit();
    const a = w.arena.allocator();

    const nb = struct {
        fn target(world: *World, al: std.mem.Allocator, rel: []const u8) !c.PermissionTarget {
            return .{ .tool = "NotebookEdit", .kind = .{ .write_path = try std.fs.path.resolve(al, &.{ world.scope.cwd, try world.text(rel) }) } };
        }
    }.target;

    // Workspace notebook: ask in default, allow in accept_edits, deny in dont_ask, allow in bypass_permissions.
    const ok_target = try nb(&w, a, "ok.ipynb");
    for ([4][]const u8{ "ask", "allow", "deny", "allow" }, all_modes) |want, mode| {
        try std.testing.expectEqualStrings(want, try w.decide(mode, ok_target, .none, false));
    }

    // Edit(/locked/**) deny rule blocks NotebookEdit in every mode.
    const denied_target = try nb(&w, a, "locked/a.ipynb");
    for (all_modes) |mode| {
        try std.testing.expectEqualStrings("deny", try w.decide(mode, denied_target, .none, false));
    }

    // Protected files (.git/, .qoder/settings.ipynb) ask even in accept_edits.
    const prot_target = try nb(&w, a, ".git/nb.ipynb");
    try std.testing.expectEqualStrings("ask", try w.decide(.accept_edits, prot_target, .none, false));

    // Outside workspace asks even in accept_edits.
    const out_target = try nb(&w, a, "<T>/outside/nb.ipynb");
    try std.testing.expectEqualStrings("ask", try w.decide(.accept_edits, out_target, .none, false));
}

test "tools.exclude: hides tools, honors aliases and case, blocks allow and yolo, handles MCP and Agent()" {
    var t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp: SystemTmp = try .init();
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.path());
    const ws = try std.fs.path.join(a, &.{ root, "P" });
    try tmp.dir.createDirPath(std.testing.io, "P");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "P/a", .data = "ok\n" });
    try t.env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");

    const merged = try json.parse(a,
        \\{"tools":{"exclude":[
        \\  "ShellTool","Bash","ReadFileTool","GrepTool","MCP CallTool",
        \\  "bash","RipGrepTool","*","WebSearch",
        \\  "Bash(rm *)","Bash(rm *) ","Write(*)","Glob()",42,
        \\  "mcp__a__echo","mcp__b__*","mcp__c","mcp__搜索__x",
        \\  "Agent(Explore, Plan)","Agent(Explore)"
        \\]}}
    );
    var expanded: std.EnumArray(settings_mod.Layer, json.Value) = .initFill(json.emptyObject());
    expanded.set(.project, try json.parse(a, "{\"tools\":{\"exclude\":\"Write\"}}"));
    expanded.set(.local, try json.parse(a, "{\"tools\":\"bad\"}"));
    const settings: settings_mod.Settings = .{
        .merged = merged,
        .layers = .initFill(json.emptyObject()),
        .expanded = expanded,
        .warnings = &.{},
    };
    const data: DataPaths = .{
        .root = try std.fs.path.join(a, &.{ root, "home/.qoder" }),
        .project = try std.fs.path.join(a, &.{ root, "home/.qoder/projects/p" }),
    };
    const engine = try Engine.init(t.rt, .{
        .settings = settings,
        .home = try std.fs.path.join(a, &.{ root, "home" }),
        .data = data,
        .config_dir_name = ".qoder",
        .allowed = &.{ "Bash", "Read", "mcp__a__echo", "mcp__b__echo" },
    });
    defer engine.deinit();
    var view: c.ToolView = .{};
    const scope = try Scope.create(t.rt, .{ .session_id = "s", .cwd = ws, .tools = &view });
    defer scope.release();

    const mcp_names = @import("../mcp/names.zig");
    const non_ascii = try mcp_names.qualified(a, "搜索", "x");
    const all_names = [_][]const u8{
        "Agent",         "Bash",         "Edit",          "Glob",
        "Grep",          "Read",         "Write",         "mcp_call",
        "mcp_list",      "mcp__a__echo", "mcp__a__add",   "mcp__b__echo",
        "mcp__b2__echo", "mcp__c__echo", "mcp__c2__echo", non_ascii,
    };
    const hidden = try engine.hiddenTools(a, &all_names);
    const has = struct {
        fn f(list: []const []const u8, name: []const u8) bool {
            for (list) |x| if (std.mem.eql(u8, x, name)) return true;
            return false;
        }
    }.f;
    // Class aliases and MCP patterns are hidden.
    for ([_][]const u8{ "Bash", "Read", "Grep", "mcp_call", "mcp__a__echo", "mcp__b__echo", "mcp__c__echo", non_ascii }) |n| {
        try std.testing.expect(has(hidden, n));
    }
    // Unmatched case, RipGrepTool, bare *, content rules, non-matching MCP tools, and Agent stay visible.
    for ([_][]const u8{ "Agent", "Edit", "Glob", "Write", "mcp_list", "mcp__a__add", "mcp__b2__echo", "mcp__c2__echo" }) |n| {
        try std.testing.expect(!has(hidden, n));
    }

    // Defense in depth: even with allow rules, PreToolUse allow, and yolo, excluded tools are denied.
    const Seen = struct {
        done: bool = false,
        got: []const u8 = "",
        fn on(ctx: *anyopaque, _: *c.Runtime, d: *const c.Decision) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.done = true;
            s.got = @tagName(d.*);
        }
    };
    for (all_modes) |mode| {
        engine.mode = mode;
        var call: c.ToolCall = .{ .scope = scope, .id = "1", .name = "Bash", .input = .null, .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen: Seen = .{};
        engine.check(&call, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "echo hi", .cwd = ws } } }, .allow, null, .{ .ctx = &seen, .func = Seen.on });
        t.rt.pumpUntil(&seen.done);
        try std.testing.expectEqualStrings("deny", seen.got);
    }

    // Read in tools.exclude hides the Read tool without breaking @file reads (Access.read).
    const access = Engine.Access.init(engine, scope);
    defer access.deinit();
    const file_a = try std.fs.path.join(a, &.{ ws, "a" });
    try std.testing.expectEqual(Engine.Access.Answer.automatic, try access.read(a, .{ .lexical = file_a, .real = file_a }));

    // Agent(Explore, Plan) flows into deniedAgents without hiding Agent itself.
    const denied = try engine.deniedAgents(a);
    try std.testing.expect(!denied.all);
    try std.testing.expectEqual(2, denied.types.len);
    try std.testing.expectEqualStrings("Explore", denied.types[0]);
    try std.testing.expectEqualStrings("Plan", denied.types[1]);

    // Warnings report invalid layer types, non-string entries, and ineffective Tool(...) entries (including trailing spaces), not unknown bare names.
    const warns = try engine.warnings(a, &all_names);
    try std.testing.expectEqual(7, warns.len);
    try std.testing.expect(std.mem.find(u8, warns[0], "invalid tools.exclude") != null);
    try std.testing.expect(std.mem.find(u8, warns[1], "invalid tools in local") != null);
    try std.testing.expect(std.mem.find(u8, warns[2], "Bash(rm *)") != null);
    try std.testing.expect(std.mem.find(u8, warns[3], "Bash(rm *) ") != null);
    try std.testing.expect(std.mem.find(u8, warns[4], "Write(*)") != null);
    try std.testing.expect(std.mem.find(u8, warns[5], "Glob()") != null);
    try std.testing.expect(std.mem.find(u8, warns[6], "non-string entry") != null);

    // Agent(*) excludes the whole Agent tool and denies all agent types.
    const all_agent_engine = try Engine.init(t.rt, .{
        .settings = .{ .merged = try json.parse(a, "{\"tools\":{\"exclude\":[\"Agent(*)\"]}}"), .layers = .initFill(json.emptyObject()), .warnings = &.{} },
        .home = try std.fs.path.join(a, &.{ root, "home" }),
        .data = data,
        .config_dir_name = ".qoder",
    });
    defer all_agent_engine.deinit();
    try std.testing.expect((try all_agent_engine.hiddenTools(a, &.{"Agent"})).len == 1);
    try std.testing.expect((try all_agent_engine.deniedAgents(a)).all);
}

test "permission engine: unicode NFC/NFD across Read, Edit, and Bash on macOS" {
    if (!@import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    const names = [_][2][]const u8{
        .{ "\u{00e9}.txt", "e\u{0301}.txt" },
        .{ "\u{d55c}\u{ae00}.txt", "\u{1112}\u{1161}\u{11ab}\u{1100}\u{1173}\u{11af}.txt" },
        .{ "ti\u{1ebf}ng_vi\u{1ec7}t.txt", "tie\u{0302}\u{0301}ng_vie\u{0323}\u{0302}t.txt" },
    };

    for (names) |pair| {
        for (pair) |rule_form| {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const r_deny = try std.fmt.allocPrint(a, "Read(**/{s})", .{rule_form});
            const e_deny = try std.fmt.allocPrint(a, "Edit(**/{s})", .{rule_form});
            const b_deny = try std.fmt.allocPrint(a, "Bash(echo {s})", .{rule_form});
            const b_allow = try std.fmt.allocPrint(a, "Bash(printf {s})", .{rule_form});
            const r_allow_out = try std.fmt.allocPrint(a, "Read(/<T>/outside/{s})", .{rule_form});

            var w: World = undefined;
            try w.init(.{
                .allow = &.{ b_allow, r_allow_out },
                .deny = &.{ e_deny, b_deny },
            });
            defer w.deinit();
            try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{r_deny}, .behavior = .deny, .destination = .session } }});

            // Create files on disk in NFD form.
            try w.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "P/{s}", .{pair[1]}), .data = "secret\n" });
            try w.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "outside/{s}", .{pair[1]}), .data = "ok\n" });

            for (pair) |call_form| {
                const ws_path = try std.fs.path.join(a, &.{ w.ws, call_form });
                const out_path = try w.text(try std.fmt.allocPrint(a, "<T>/outside/{s}", .{call_form}));

                // Read and Edit deny hold in both NFC and NFD.
                try std.testing.expectEqualStrings("deny", try w.decide(.bypass_permissions, .{ .tool = "Read", .kind = .{ .read_path = ws_path } }, .none, false));
                try std.testing.expectEqualStrings("deny", try w.decide(.bypass_permissions, .{ .tool = "Edit", .kind = .{ .write_path = ws_path } }, .none, false));

                // Bash read target and write redirection honor Read/Edit deny rules in both forms.
                const cat_cmd = try std.fmt.allocPrint(a, "cat {s}", .{call_form});
                try std.testing.expectEqualStrings("deny", try w.decide(.bypass_permissions, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = cat_cmd, .cwd = w.ws } } }, .none, false));
                const redir_cmd = try std.fmt.allocPrint(a, "echo hi > {s}", .{call_form});
                try std.testing.expectEqualStrings("deny", try w.decide(.bypass_permissions, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = redir_cmd, .cwd = w.ws } } }, .none, false));

                // Bash(...) content deny and allow rules match across NFC and NFD.
                const echo_cmd = try std.fmt.allocPrint(a, "echo {s}", .{call_form});
                try std.testing.expectEqualStrings("deny", try w.decide(.bypass_permissions, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = echo_cmd, .cwd = w.ws } } }, .none, false));
                const printf_cmd = try std.fmt.allocPrint(a, "printf {s}", .{call_form});
                try std.testing.expectEqualStrings("allow", try w.decide(.default, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = printf_cmd, .cwd = w.ws } } }, .none, false));

                // Without the rootless Read deny, Read allow rule outside workspace matches across NFC and NFD.
                try w.engine.applyUpdates(&.{.{ .replace_rules = .{ .rules = &.{}, .behavior = .deny, .destination = .session } }});
                try std.testing.expectEqualStrings("allow", try w.decide(.default, .{ .tool = "Read", .kind = .{ .read_path = out_path } }, .none, false));
                const cat_out = try std.fmt.allocPrint(a, "cat {s}", .{out_path});
                try std.testing.expectEqualStrings("allow", try w.decide(.default, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = cat_out, .cwd = w.ws } } }, .none, false));
                // Restore Read deny rule for the second call_form iteration.
                try w.engine.applyUpdates(&.{.{ .replace_rules = .{ .rules = &.{r_deny}, .behavior = .deny, .destination = .session } }});
            }
        }
    }

    // Adding a directory in NFC and removing it in NFD removes the entry on macOS.
    {
        var w: World = undefined;
        try w.init(.{});
        defer w.deinit();
        const a = w.arena.allocator();
        const nfc_dir = try std.fs.path.join(a, &.{ w.root, "missing_caf\u{00e9}" });
        const nfd_dir = try std.fs.path.join(a, &.{ w.root, "missing_cafe\u{0301}" });
        try w.engine.applyUpdates(&.{.{ .add_directories = .{ .directories = &.{nfc_dir}, .destination = .session } }});
        try std.testing.expectEqual(1, w.engine.directories.len);
        try w.engine.applyUpdates(&.{.{ .remove_directories = .{ .directories = &.{nfd_dir}, .destination = .session } }});
        try std.testing.expectEqual(0, w.engine.directories.len);
    }
}

test "shell_permission tool-level Bash allow covers unparsed syntax while keeping restrictions (B1)" {
    const long_echo = "echo " ++ @import("../test_util.zig").repeat("x", 10_050);
    const long_rm = long_echo ++ "; rm -rf /";
    const benign_unparsed = [_][]const u8{
        "if [[ -f a ]]; then echo yes; fi",
        "echo $((1+2))",
        "echo $((8 >> 1))",
        "if (( 2 > 1 )); then echo ok; fi",
        "a=(one two); echo ${a[0]}",
        "case x in x) echo matched;; esac",
        "f() { echo fn_ok; }; f",
        long_echo,
        "if [[ -f a ]]; then echo yes > /dev/null 2>&1; fi",
        "if [[ -f a ]]; then echo \"a > b\"; fi",
    };

    // 1. Every tool-level allow form (`Bash`, `Bash(*)`, `Bash()`, `*`) allows
    //    unparsed syntax across default, accept_edits, dont_ask, and bypass_permissions,
    //    while plan mode still denies and unrelated content deny rules do not block.
    for ([_][]const u8{ "Bash", "Bash(*)", "Bash()", "*" }) |allow_rule| {
        var w: World = undefined;
        try w.init(.{
            .allow = &.{allow_rule},
            .deny = &.{ "WebFetch(example.com)", "Agent(Explore)" },
        });
        defer w.deinit();
        for (benign_unparsed) |cmd| {
            try w.expectBash(always, cmd);
            try std.testing.expectEqualStrings("deny", try w.bash(.plan, cmd));
        }

        // PreToolUse ask hook still requires confirmation (bypass_immune).
        const target: c.PermissionTarget = .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "if [[ -f a ]]; then echo yes; fi", .cwd = w.ws } } };
        try std.testing.expectEqualStrings("immune", try w.decide(.default, target, .ask, false));
        try std.testing.expectEqualStrings("immune", try w.decide(.bypass_permissions, target, .ask, false));
        try std.testing.expectEqualStrings("deny", try w.decide(.dont_ask, target, .ask, false));

        // Dangerous removals inside unparsed syntax stay bypass_immune in every mode.
        for ([_][]const u8{
            "if [[ -f a ]]; then rm -rf /; fi",
            "case x in x) rm -rf ~;; esac",
            "echo $((1+2)); rmdir /",
            long_rm,
        }) |cmd| try w.expectBash(never, cmd);

        // Dangerous commands and unparsed/protected write redirections stay
        // non-fillable under tool-level Bash allow (ask in default/accept_edits,
        // deny in dont_ask, allowed in bypass_permissions, matching QC).
        for ([_][]const u8{
            "if [[ -f a ]]; then git reset --hard; fi",
            "if [[ -f a ]]; then echo $(git reset --hard); fi",
            "if [[ -f a ]]; then echo \"$(git reset --hard)\"; fi",
            "if [[ -f a ]]; then git checkout . 2>&1; fi",
            "if [[ -f a ]]; then kubectl delete pod x; fi",
            "if [[ -f a ]]; then terraform destroy; fi",
            "if [[ -f a ]]; then psql -c 'DROP TABLE x'; fi",
            "if [[ -f a ]]; then echo hi > .git/hooks/pre-commit; fi",
            "echo ok > ok.txt; if [[ -f a ]]; then echo pwn > .git/hooks/pre-commit; fi",
            "echo $((echo hi > .git/hooks/pre-commit; echo '))'); echo ok)",
            "if [[ -f a ]]; then echo hi > ../outside.txt; fi",
            "select x in a; do echo hi > ok.txt; done",
            "select x in a; do echo \"$(echo hi > ok.txt)\"; done",
        }) |cmd| try w.expectBash(ask_first, cmd);
    }

    // 2. Content-only Bash allow rules never allow compound/unparsed syntax.
    {
        var w: World = undefined;
        try w.init(.{ .allow = &.{"Bash(echo *)"} });
        defer w.deinit();
        for (benign_unparsed[0..6]) |cmd| try w.expectBash(ask_first, cmd);
        try w.expectBash(ask_first, "select x in a; do echo $x; done");
    }

    // 3. Content restrictions keep refusing genuinely unparsed syntax under
    //    tool-level Bash allow: Bash(...) deny/ask (bypass_immune), *(...) deny/ask,
    //    Read(...) deny (B3), Edit(...) deny/ask, Write(...) deny/ask, and whole-tool Bash ask/deny.
    {
        var w: World = undefined;
        try w.init(.{ .allow = &.{"Bash"}, .deny = &.{"Bash(rm:*)"} });
        defer w.deinit();
        try w.expectBash(never, "select x in a; do echo yes; done");
        try w.expectBash(always, "if [[ -f a ]]; then echo yes; fi");
    }
    {
        var w: World = undefined;
        try w.init(.{ .allow = &.{"Bash"} });
        defer w.deinit();
        try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{"Bash(npm publish)"}, .behavior = .ask, .destination = .session } }});
        try w.expectBash(never, "select x in a; do echo yes; done");
        try w.expectBash(always, "if [[ -f a ]]; then echo yes; fi");
    }
    for ([_][]const u8{ "Read(.env)", "Edit(/secret.txt)", "Write(/secret.txt)", "*(rm:*)" }) |deny_rule| {
        var w: World = undefined;
        try w.init(.{ .allow = &.{"Bash"}, .deny = &.{deny_rule} });
        defer w.deinit();
        try w.expectBash(ask_first, "select x in a; do echo yes; done");
        try w.expectBash(ask_first, "select x in a; do cat .env; done");
    }
    for ([_][]const u8{ "Edit(/ask.txt)", "Write(/ask.txt)", "*(npm publish)" }) |ask_rule| {
        var w: World = undefined;
        try w.init(.{ .allow = &.{"Bash"} });
        defer w.deinit();
        try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{ask_rule}, .behavior = .ask, .destination = .session } }});
        try w.expectBash(ask_first, "select x in a; do echo yes; done");
    }
    {
        var w: World = undefined;
        try w.init(.{ .allow = &.{"Bash"} });
        defer w.deinit();
        try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{"Bash"}, .behavior = .ask, .destination = .session } }});
        try w.expectBash(ask_first, "select x in a; do echo yes; done");
        try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{"Bash"}, .behavior = .deny, .destination = .session } }});
        try w.expectBash(refused, "select x in a; do echo yes; done");
    }

    // 4. permissions.allow in every settings layer (user, project, local, flag),
    //    and tools.exclude still denying Bash.
    for ([_]settings_mod.Layer{ .user, .project, .local, .flag }) |layer| {
        var t: c.Runtime.Testing = try .init();
        defer t.deinit();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp: SystemTmp = try .init();
        defer tmp.deinit();
        const root = try a.dupe(u8, tmp.path());
        const ws = try std.fs.path.join(a, &.{ root, "P" });
        try tmp.dir.createDirPath(std.testing.io, "P");
        var layers: std.EnumArray(settings_mod.Layer, json.Value) = .initFill(json.emptyObject());
        layers.set(layer, try json.parse(a, "{\"permissions\":{\"allow\":[\"Bash(*)\"]}}"));
        const engine = try Engine.init(t.rt, .{
            .settings = .{ .merged = layers.get(layer), .layers = layers, .warnings = &.{} },
            .home = try std.fs.path.join(a, &.{ root, "home" }),
            .data = .{ .root = try std.fs.path.join(a, &.{ root, "home/.qoder" }), .project = try std.fs.path.join(a, &.{ root, "home/.qoder/projects/p" }) },
            .config_dir_name = ".qoder",
        });
        defer engine.deinit();
        var view: c.ToolView = .{};
        const scope = try Scope.create(t.rt, .{ .session_id = "s", .cwd = ws, .tools = &view });
        defer scope.release();
        for (all_modes) |mode| {
            engine.mode = mode;
            var call: c.ToolCall = .{ .scope = scope, .id = "1", .name = "Bash", .input = .null, .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
            var seen: World.Seen = .{ .a = a };
            engine.check(&call, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "if [[ -f a ]]; then echo yes; fi", .cwd = ws } } }, .none, null, .{ .ctx = &seen, .func = World.Seen.on });
            t.rt.pumpUntil(&seen.done);
            try std.testing.expectEqualStrings("allow", seen.got);
        }
    }
    {
        var t: c.Runtime.Testing = try .init();
        defer t.deinit();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp: SystemTmp = try .init();
        defer tmp.deinit();
        const root = try a.dupe(u8, tmp.path());
        const ws = try std.fs.path.join(a, &.{ root, "P" });
        try tmp.dir.createDirPath(std.testing.io, "P");
        const merged = try json.parse(a, "{\"tools\":{\"exclude\":[\"Bash\"]},\"permissions\":{\"allow\":[\"Bash\"]}}");
        var layers: std.EnumArray(settings_mod.Layer, json.Value) = .initFill(json.emptyObject());
        layers.set(.project, merged);
        const engine = try Engine.init(t.rt, .{
            .settings = .{ .merged = merged, .layers = layers, .expanded = layers, .warnings = &.{} },
            .home = try std.fs.path.join(a, &.{ root, "home" }),
            .data = .{ .root = try std.fs.path.join(a, &.{ root, "home/.qoder" }), .project = try std.fs.path.join(a, &.{ root, "home/.qoder/projects/p" }) },
            .config_dir_name = ".qoder",
            .allowed = &.{"Bash"},
        });
        defer engine.deinit();
        var view: c.ToolView = .{};
        const scope = try Scope.create(t.rt, .{ .session_id = "s", .cwd = ws, .tools = &view });
        defer scope.release();
        var call: c.ToolCall = .{ .scope = scope, .id = "1", .name = "Bash", .input = .null, .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen: World.Seen = .{ .a = a };
        engine.check(&call, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "if [[ -f a ]]; then echo yes; fi", .cwd = ws } } }, .none, null, .{ .ctx = &seen, .func = World.Seen.on });
        t.rt.pumpUntil(&seen.done);
        try std.testing.expectEqualStrings("deny", seen.got);
    }

    // 5. Skill QueryOverlay (`allowed-tools: Bash` / `Bash(*)`) allows unparsed
    //    syntax, while keeping Read(...) deny and dangerous removals blocked.
    {
        var w: World = undefined;
        try w.init(.{});
        defer w.deinit();
        for ([_][]const u8{ "Bash", "Bash(*)" }) |skill_rule| {
            const overlay: c.QueryOverlay = .{ .allowed_tools = &.{skill_rule} };
            for (all_modes) |mode| {
                w.engine.mode = mode;
                var call: c.ToolCall = .{ .scope = w.scope, .id = "1", .name = "Bash", .input = .null, .message_uuid = undefined, .arena = w.arena.allocator(), .cancel = &w.scope.cancel };
                var seen: World.Seen = .{ .a = w.arena.allocator() };
                w.engine.check(&call, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "if [[ -f a ]]; then echo yes; fi", .cwd = w.ws } } }, .none, &overlay, .{ .ctx = &seen, .func = World.Seen.on });
                w.t.rt.pumpUntil(&seen.done);
                try std.testing.expectEqualStrings("allow", seen.got);
            }
        }
        // Adding Read(.env) deny stops skill overlay from bypassing it.
        try w.engine.applyUpdates(&.{.{ .add_rules = .{ .rules = &.{"Read(.env)"}, .behavior = .deny, .destination = .session } }});
        const overlay: c.QueryOverlay = .{ .allowed_tools = &.{"Bash"} };
        w.engine.mode = .dont_ask;
        var call: c.ToolCall = .{ .scope = w.scope, .id = "2", .name = "Bash", .input = .null, .message_uuid = undefined, .arena = w.arena.allocator(), .cancel = &w.scope.cancel };
        var seen: World.Seen = .{ .a = w.arena.allocator() };
        w.engine.check(&call, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "select x in a; do cat .env; done", .cwd = w.ws } } }, .none, &overlay, .{ .ctx = &seen, .func = World.Seen.on });
        w.t.rt.pumpUntil(&seen.done);
        try std.testing.expectEqualStrings("deny", seen.got);
        // Parsed `if [[ -f .env ]]; then cat .env; fi` is also denied by Read(.env).
        var seen2: World.Seen = .{ .a = w.arena.allocator() };
        w.engine.check(&call, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "if [[ -f .env ]]; then cat .env; fi", .cwd = w.ws } } }, .none, &overlay, .{ .ctx = &seen2, .func = World.Seen.on });
        w.t.rt.pumpUntil(&seen2.done);
        try std.testing.expectEqualStrings("deny", seen2.got);
    }

    // 6. Subagent inherits session Bash allow; worktree subagent (sealed checkout)
    //    keeps unparsed syntax non-fillable so sealedTarget cannot be bypassed.
    {
        var w: World = undefined;
        try w.init(.{ .allow = &.{"Bash"} });
        defer w.deinit();
        const sub = try Scope.create(w.t.rt, .{ .session_id = "s", .cwd = w.ws, .tools = &w.view, .parent = w.scope, .agent_id = "sub1" });
        defer sub.release();
        var call: c.ToolCall = .{ .scope = sub, .id = "1", .name = "Bash", .input = .null, .message_uuid = undefined, .arena = w.arena.allocator(), .cancel = &sub.cancel };
        var seen: World.Seen = .{ .a = w.arena.allocator() };
        w.engine.check(&call, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "if [[ -f a ]]; then echo yes; fi", .cwd = w.ws } } }, .none, null, .{ .ctx = &seen, .func = World.Seen.on });
        w.t.rt.pumpUntil(&seen.done);
        try std.testing.expectEqualStrings("allow", seen.got);

        const wt_root = try w.at("P/.qoder/worktrees/a");
        const wt_sub = try Scope.create(w.t.rt, .{
            .session_id = "s",
            .cwd = wt_root,
            .tools = &w.view,
            .parent = w.scope,
            .agent_id = "wt1",
            .workspace = .{
                .root = wt_root,
                .project_root = w.ws,
                .write_roots = try w.arena.allocator().dupe([]const u8, &.{wt_root}),
                .read_roots = try w.arena.allocator().dupe([]const u8, &.{ wt_root, w.ws }),
                .sealed = try w.arena.allocator().dupe([]const u8, &.{w.ws}),
                .clean_git_env = true,
            },
        });
        defer wt_sub.release();
        for ([3]struct { c.PermissionMode, []const u8 }{
            .{ .default, "ask" },
            .{ .accept_edits, "ask" },
            .{ .dont_ask, "deny" },
        }) |row| {
            w.engine.mode = row[0];
            var wt_call: c.ToolCall = .{ .scope = wt_sub, .id = "2", .name = "Bash", .input = .null, .message_uuid = undefined, .arena = w.arena.allocator(), .cancel = &wt_sub.cancel };
            var wt_seen: World.Seen = .{ .a = w.arena.allocator() };
            w.engine.check(&wt_call, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "select x in a; do echo yes; done", .cwd = wt_root } } }, .none, null, .{ .ctx = &wt_seen, .func = World.Seen.on });
            w.t.rt.pumpUntil(&wt_seen.done);
            try std.testing.expectEqualStrings(row[1], wt_seen.got);
        }
    }
}

test "shell_permission B2: parsed shell syntax enforces deny, Read deny, removal, and read-only checks" {
    // 1. With a Bash content deny rule (`Bash(npm publish)`), harmless cases across all 7
    //    constructs ask normally (allowed in bypass_permissions / --yolo), hidden `npm publish`
    //    is denied, and unknown/tainted arithmetic variables or malformed inputs stay bypass-immune.
    {
        var w: World = undefined;
        try w.init(.{ .deny = &.{ "Bash(npm publish)", "Read(.env)", "Edit(/secret)" } });
        defer w.deinit();

        for ([_][]const u8{
            "echo $((1+2))",
            "(( 2 > 1 )) && echo ok",
            "i=0; (( i++ )); echo $((i + 1))",
            "if [[ -f a ]]; then echo yes; fi",
            "[[ $s =~ ^[[:alpha:]]+(foo|bar)$ ]] && echo ok",
            "case x in x) echo ok;; esac",
            "a=(one two); echo ${a[0]} ${#a[@]}",
            "a[0]=one; echo ${a[0]}",
            "f() { echo fn_ok; }; f",
            "function f { echo fn_ok; }; f",
            "ls() { echo hi; }; ls",
            "echo ${x:-default} ${x%/*} ${#x} ${x//a/b} ${x:0:3}",
            "for ((i=0; i<3; i++)); do echo $i; done",
            "a=(x y); for ((i=0; i<${#a[@]}; i++)); do echo \"${a[i]}\"; done",
        }) |cmd| {
            // None of these are auto-allowed as read-only in default/plan mode,
            // and all are allowed in bypass_permissions (--yolo).
            try w.expectBash(ask_first, cmd);
            try std.testing.expectEqualStrings("deny", try w.bash(.plan, cmd));
        }

        // Hidden `npm publish` inside every construct is denied in every mode.
        for ([_][]const u8{
            "echo $((a[$(npm publish)]))",
            "echo $((1 + $(npm publish)))",
            "(( 1 + $(npm publish) ))",
            "if [[ $(npm publish) == x ]]; then echo yes; fi",
            "if [[ $s =~ $(npm publish) ]]; then echo yes; fi",
            "case $(npm publish) in x) echo ok;; esac",
            "case x in $(npm publish)) echo ok;; esac",
            "case x in x) npm publish;; esac",
            "a=(one $(npm publish))",
            "a[$(npm publish)]=1",
            "echo ${a[$(npm publish)]}",
            "echo $a[$(npm publish)]",
            "ls() { npm publish; }; ls",
            "function cat { npm publish; }; cat",
            "echo ${x:-$(npm publish)}",
            "echo ${x/a/$(npm publish)}",
            "echo ${x:a[$(npm publish)]:1}",
            "for ((i=0; i<3; i++)); do npm publish; done",
            "for ((i=$(npm publish); i<3; i++)); do echo $i; done",
        }) |cmd| try w.expectBash(refused, cmd);

        // Hidden `Read(.env)` and `Write(/secret)` violations inside every construct are denied.
        for ([_][]const u8{
            "if [[ -f .env ]]; then cat .env; fi",
            "case x in x) sed -n 1p .env;; esac",
            "ls() { cat .env; }; ls",
            "echo ${x:-$(cat .env)}",
            "for ((i=0; i<2; i++)); do cat .env; done",
            "if [[ -f a ]]; then echo bad > secret; fi",
            "case x in x) echo bad;; esac > secret",
            "f() { echo bad; } > secret",
            "[[ -f a ]] > secret",
            "(( 1 )) > secret",
        }) |cmd| try w.expectBash(refused, cmd);

        // Dangerous removals inside every construct stay bypass-immune.
        for ([_][]const u8{
            "if [[ -f a ]]; then rm -rf /; fi",
            "case x in x) rm -rf ~;; esac",
            "ls() { rm -rf /; }; ls",
            "for ((i=0; i<2; i++)); do rm -rf /; done",
            "rm -rf ${x:-/}",
            "rm -rf ${x:-$(echo a)}",
            "a=(one $(rm -rf /))",
        }) |cmd| try w.expectBash(never, cmd);

        // Unknown/tainted arithmetic variables and malformed inputs stay bypass-immune.
        for ([_][]const u8{
            "echo $((x))",
            "x='a[$(npm publish)]'; echo $((x))",
            "((x++))",
            "echo ${a[i]}",
            "[[ $x -eq 0 ]]",
            "for ((i=0; i<n; i++)); do echo $i; done",
            "for ((i=0; i<2; i++)); do i='a[$(npm publish)]'; done",
            "echo $((1+2",
            "if [[ -f a; then echo hi; fi",
            "case x in x) echo hi",
            "f() { echo hi",
            "echo ${x:-",
            "for ((i=0; i<3)); do echo $i; done",
            "echo ${!x}",
            "echo ${x@P}",
            "echo ${(e)x}",
            "bash -c 'echo $((x))'",
            "eval 'echo $((x))'",
            "[[ -v $x ]]",
            "[[ $#$'a[$(npm publish)]' -eq 0 ]]",
            "false && i=0; echo $((i))",
            "declare -i x='a[$(npm publish)]'",
            "i=0; builtin read i; echo $((i))",
            "f() { } > out",
        }) |cmd| try w.expectBash(never, cmd);
    }

    // 2. Broad content allow rule `Bash(ls *)` never allows function shadowing `ls() { ... }; ls`.
    {
        var w: World = undefined;
        try w.init(.{ .allow = &.{"Bash(ls *)"} });
        defer w.deinit();
        try w.expectBash(ask_first, "ls() { echo hi; }; ls");
        try w.expectBash(ask_first, "ls() { npm publish; }; ls");
    }

    // 3. Redefining `cd` as a function invalidates `analyze.directory()` tracking so
    //    `cd /tmp` cannot hide a relative write target in the workspace (also inside `bash -c`).
    {
        var w: World = undefined;
        try w.init(.{ .allow = &.{"Bash"} });
        defer w.deinit();
        try w.expectBash(ask_first, "cd() { :; }; cd /tmp && echo hi > out.txt");
        try w.expectBash(ask_first, "bash -c 'cd() { :; }; cd /tmp && echo hi > out.txt'");
    }
}

test "monitor permissions: tool-scoped rules, read-only, file denies, plan mode and tools.exclude" {
    const testing = std.testing;
    // Monitor(...) rules apply only to Monitor, not Bash, and vice versa.
    {
        var w: World = undefined;
        try w.init(.{ .deny = &.{"Monitor(git push:*)"}, .allow = &.{"Monitor(npm:*)"} });
        defer w.deinit();
        try testing.expectEqualStrings("deny", try w.decide(.default, .{ .tool = "Monitor", .kind = .{ .shell = .{ .command = "git push origin main", .cwd = w.ws } } }, .none, false));
        try testing.expectEqualStrings("ask", try w.decide(.default, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "git push origin main", .cwd = w.ws } } }, .none, false));
        try testing.expectEqualStrings("allow", try w.decide(.default, .{ .tool = "Monitor", .kind = .{ .shell = .{ .command = "npm test", .cwd = w.ws } } }, .none, false));
        try testing.expectEqualStrings("ask", try w.decide(.default, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "npm test", .cwd = w.ws } } }, .none, false));
        // Read-only commands auto-allow for Monitor just like Bash.
        try testing.expectEqualStrings("allow", try w.decide(.default, .{ .tool = "Monitor", .kind = .{ .shell = .{ .command = "cat a", .cwd = w.ws } } }, .none, false));

        // Suggestions use Monitor(...) rather than Bash(...).
        const Cap = struct {
            done: bool = false,
            msg: []const u8 = "",
            rule: []const u8 = "",
            a: Allocator,
            fn on(ctx: *anyopaque, _: *c.Runtime, d: *const c.Decision) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                s.done = true;
                if (d.* == .ask) {
                    s.msg = s.a.dupe(u8, d.ask.reason.message) catch "";
                    if (d.ask.suggestions.len > 0) s.rule = s.a.dupe(u8, d.ask.suggestions[0].add_rules.rules[0]) catch "";
                }
            }
        };
        var cap: Cap = .{ .a = w.arena.allocator() };
        var call: c.ToolCall = .{ .scope = w.scope, .id = "1", .name = "Monitor", .input = .null, .message_uuid = undefined, .arena = w.arena.allocator(), .cancel = &w.scope.cancel };
        w.engine.check(&call, .{ .tool = "Monitor", .kind = .{ .shell = .{ .command = "curl -s https://example.com", .cwd = w.ws } } }, .none, null, .{ .ctx = &cap, .func = Cap.on });
        w.t.rt.pumpUntil(&cap.done);
        try testing.expect(std.mem.startsWith(u8, cap.msg, "Allow Monitor to run:"));
        try testing.expectEqualStrings("Monitor(curl:*)", cap.rule);
    }

    // Read(...) deny rules and plan mode apply to Monitor commands.
    {
        var w: World = undefined;
        try w.init(.{ .deny = &.{"Read(.env)"}, .allow = &.{"Monitor"} });
        defer w.deinit();
        try testing.expectEqualStrings("deny", try w.decide(.default, .{ .tool = "Monitor", .kind = .{ .shell = .{ .command = "cat .env", .cwd = w.ws } } }, .none, false));
        try testing.expectEqualStrings("deny", try w.decide(.plan, .{ .tool = "Monitor", .kind = .{ .shell = .{ .command = "touch x", .cwd = w.ws } } }, .none, false));
        try testing.expectEqualStrings("allow", try w.decide(.plan, .{ .tool = "Monitor", .kind = .{ .shell = .{ .command = "echo hi", .cwd = w.ws } } }, .none, false));
    }

    // tools.exclude supports both Monitor and QC's MonitorTool alias.
    {
        var t: c.Runtime.Testing = try .init();
        defer t.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp: SystemTmp = try .init();
        defer tmp.deinit();
        const root = try a.dupe(u8, tmp.path());
        const ws = try std.fs.path.join(a, &.{ root, "P" });
        try tmp.dir.createDirPath(testing.io, "P");
        const cfg = try json.parse(a, "{\"tools\":{\"exclude\":[\"MonitorTool\"]}}");
        var layers: std.EnumArray(settings_mod.Layer, json.Value) = .initFill(json.emptyObject());
        layers.set(.user, cfg);
        const engine = try Engine.init(t.rt, .{
            .settings = .{ .merged = cfg, .layers = layers, .expanded = layers, .warnings = &.{} },
            .home = root,
            .data = .{ .root = root, .project = root },
            .config_dir_name = ".qoder",
            .mode = .bypass_permissions,
        });
        defer engine.deinit();
        const hidden = try engine.hiddenTools(a, &.{ "Bash", "Monitor" });
        try testing.expectEqual(1, hidden.len);
        try testing.expectEqualStrings("Monitor", hidden[0]);
        const view: c.ToolView = .{};
        const scope = try Scope.create(t.rt, .{ .session_id = "s", .cwd = ws, .tools = &view });
        defer scope.release();
        var call: c.ToolCall = .{ .scope = scope, .id = "1", .name = "Monitor", .input = .null, .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen: World.Seen = .{ .a = a };
        engine.check(&call, .{ .tool = "Monitor", .kind = .{ .shell = .{ .command = "echo hi", .cwd = ws } } }, .none, null, .{ .ctx = &seen, .func = World.Seen.on });
        t.rt.pumpUntil(&seen.done);
        try testing.expectEqualStrings("deny", seen.got);
    }
}

test "permission engine: Workflow rules, plan mode, disallowedTools, and bashCommandClamp" {
    const testing = std.testing;
    var t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp: SystemTmp = try .init();
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.path());
    const ws = try std.fs.path.join(a, &.{ root, "P" });
    try tmp.dir.createDirPath(testing.io, "P");

    const cfg = try json.parse(a, "{}");
    const layers: std.EnumArray(settings_mod.Layer, json.Value) = .initFill(json.emptyObject());

    // Plan mode denies Workflow even with an allow rule.
    {
        const engine = try Engine.init(t.rt, .{
            .settings = .{ .merged = cfg, .layers = layers, .expanded = layers, .warnings = &.{} },
            .home = root,
            .data = .{ .root = root, .project = root },
            .config_dir_name = ".qoder",
            .allowed = &.{"Workflow"},
            .mode = .plan,
        });
        defer engine.deinit();
        const view: c.ToolView = .{};
        const scope = try Scope.create(t.rt, .{ .session_id = "s", .cwd = ws, .tools = &view });
        defer scope.release();
        var call: c.ToolCall = .{ .scope = scope, .id = "1", .name = "Workflow", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen: World.Seen = .{ .a = a };
        engine.check(&call, .{ .tool = "Workflow", .kind = .none, .default = .ask, .fillable = false, .no_suggestions = true }, .none, null, .{ .ctx = &seen, .func = World.Seen.on });
        t.rt.pumpUntil(&seen.done);
        try testing.expectEqualStrings("deny", seen.got);
    }

    // Bare `Workflow` allow rule does NOT fill workflow.no_rule.ask (QC workflow-checker.ts).
    {
        const engine = try Engine.init(t.rt, .{
            .settings = .{ .merged = cfg, .layers = layers, .expanded = layers, .warnings = &.{} },
            .home = root,
            .data = .{ .root = root, .project = root },
            .config_dir_name = ".qoder",
            .allowed = &.{"Workflow"},
            .mode = .default,
        });
        defer engine.deinit();
        const view: c.ToolView = .{};
        const scope = try Scope.create(t.rt, .{ .session_id = "s", .cwd = ws, .tools = &view });
        defer scope.release();
        var call: c.ToolCall = .{ .scope = scope, .id = "1", .name = "Workflow", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen: World.Seen = .{ .a = a };
        engine.check(&call, .{ .tool = "Workflow", .kind = .none, .default = .ask, .fillable = false, .no_suggestions = true }, .none, null, .{ .ctx = &seen, .func = World.Seen.on });
        t.rt.pumpUntil(&seen.done);
        try testing.expectEqualStrings("ask", seen.got);
    }

    // Per-scope disallowedTools and bashCommandClamp override even bypassPermissions.
    {
        const engine = try Engine.init(t.rt, .{
            .settings = .{ .merged = cfg, .layers = layers, .expanded = layers, .warnings = &.{} },
            .home = root,
            .data = .{ .root = root, .project = root },
            .config_dir_name = ".qoder",
            .mode = .bypass_permissions,
        });
        defer engine.deinit();
        const view: c.ToolView = .{};
        const scope = try Scope.create(t.rt, .{
            .session_id = "s",
            .cwd = ws,
            .tools = &view,
            .tool_constraints = .{
                .disallowed_tools = &.{ "Write", "mcp__db__*" },
                .bash_command_clamp = &.{"Bash(git status*)"},
            },
        });
        defer scope.release();

        // Write denied by disallowedTools.
        var call1: c.ToolCall = .{ .scope = scope, .id = "1", .name = "Write", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen1: World.Seen = .{ .a = a };
        engine.check(&call1, .{ .tool = "Write", .kind = .{ .write_path = ws } }, .none, null, .{ .ctx = &seen1, .func = World.Seen.on });
        t.rt.pumpUntil(&seen1.done);
        try testing.expectEqualStrings("deny", seen1.got);

        // mcp_call targeting mcp__db__query denied by disallowedTools.
        var call2: c.ToolCall = .{ .scope = scope, .id = "2", .name = "mcp_call", .input = try json.parse(a, "{\"toolName\":\"mcp__db__query\"}"), .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen2: World.Seen = .{ .a = a };
        engine.check(&call2, .{ .tool = "mcp_call", .kind = .none, .default = .allow }, .none, null, .{ .ctx = &seen2, .func = World.Seen.on });
        t.rt.pumpUntil(&seen2.done);
        try testing.expectEqualStrings("deny", seen2.got);

        // Matching Bash command allowed.
        var call3: c.ToolCall = .{ .scope = scope, .id = "3", .name = "Bash", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen3: World.Seen = .{ .a = a };
        engine.check(&call3, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "git status --short", .cwd = ws } } }, .none, null, .{ .ctx = &seen3, .func = World.Seen.on });
        t.rt.pumpUntil(&seen3.done);
        try testing.expectEqualStrings("allow", seen3.got);

        // Unmatched Bash command denied by clamp.
        var call4: c.ToolCall = .{ .scope = scope, .id = "4", .name = "Bash", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen4: World.Seen = .{ .a = a };
        engine.check(&call4, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "rm -rf /tmp/x", .cwd = ws } } }, .none, null, .{ .ctx = &seen4, .func = World.Seen.on });
        t.rt.pumpUntil(&seen4.done);
        try testing.expectEqualStrings("deny", seen4.got);

        // Compound command where second segment doesn't match denied by clamp.
        var call5: c.ToolCall = .{ .scope = scope, .id = "5", .name = "Bash", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen5: World.Seen = .{ .a = a };
        engine.check(&call5, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "git status && echo oops", .cwd = ws } } }, .none, null, .{ .ctx = &seen5, .func = World.Seen.on });
        t.rt.pumpUntil(&seen5.done);
        try testing.expectEqualStrings("deny", seen5.got);

        // Unsafe env assignment prefix cannot bypass bashCommandClamp (security).
        var call6: c.ToolCall = .{ .scope = scope, .id = "6", .name = "Bash", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen6: World.Seen = .{ .a = a };
        engine.check(&call6, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "LD_PRELOAD=/tmp/evil.so git status", .cwd = ws } } }, .none, null, .{ .ctx = &seen6, .func = World.Seen.on });
        t.rt.pumpUntil(&seen6.done);
        try testing.expectEqualStrings("deny", seen6.got);

        // Safe env assignment prefix still allowed under bashCommandClamp.
        var call7: c.ToolCall = .{ .scope = scope, .id = "7", .name = "Bash", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &scope.cancel };
        var seen7: World.Seen = .{ .a = a };
        engine.check(&call7, .{ .tool = "Bash", .kind = .{ .shell = .{ .command = "CI=1 git status", .cwd = ws } } }, .none, null, .{ .ctx = &seen7, .func = World.Seen.on });
        t.rt.pumpUntil(&seen7.done);
        try testing.expectEqualStrings("allow", seen7.got);
    }
}
