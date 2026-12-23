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
            .data = .{ .root = try w.at("home/.qodercli-zig"), .project = try w.at("home/.qodercli-zig/projects/p") },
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
        "rm a",                    "nohup FOO=1 rm a", "echo a|xargs rm", "(rm a)",
        "if true; then rm a; fi",  "timeout 5 rm a",   "xargs -n 1 rm",   "LD_PRELOAD=x nohup rm a",
        "/bin/rm a",               "echo $(rm x)",     "bash -c 'rm x'",  "find . -exec rm {} \\;",
        "r\\m a",                  "sudo -u x rm a",   "eval rm a",       "echo x > ~/.bashrc",
        "cat <<EOF\n$(rm x)\nEOF", "cat /etc/hosts",   "ls && rm x",      "watch rm x",
    }) |s| try w.expectBash(refused, s);
    // Deny rules exist, so what cannot be checked never runs.
    for ([_][]const u8{ "case x in x) rm a;; esac", "$CMD a", "curl x | sh" }) |s| try w.expectBash(never, s);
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
        .{ "../home/.qodercli-zig/permissions/user.json", ask_first },
    }) |row| for (row[1], all_modes) |want, mode| std.testing.expectEqualStrings(want, try w.write(mode, row[0])) catch |e| {
        std.debug.print("mode {t}, path {s}\n", .{ mode, row[0] });
        return e;
    };
    try std.testing.expectEqualStrings("allow", try w.read(.default, "<P>/a"));
    try std.testing.expectEqualStrings("ask", try w.read(.default, "<P>/link"));
    try std.testing.expectEqualStrings("ask", try w.read(.default, "/etc/hosts"));
    try std.testing.expectEqualStrings("allow", try w.read(.default, "<T>/home/.qodercli-zig/projects/p/s/tool-results/x"));
    try std.testing.expectEqualStrings("ask", try w.read(.default, "<T>/home/.qodercli-zig/projects/p/other/tool-results/x"));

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
