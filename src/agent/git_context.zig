//! The git status block of the first user message. Follows QC
//! `context/system-context.ts` and `utils/gitStatus.ts`.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const git = @import("../base/git.zig");
const util = @import("../base/util.zig");
const instructions = @import("instructions.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

const max_status_chars = 2000;
const total_timeout_ms = 6_000;
const command_timeout_ms = 5_000;

const truncated_note = "\n... (truncated because it exceeds 2k characters. If you need more information, run \"git status\" using the available shell tool)";

/// Runs on a worker. null means "leave the block out"; never an error for the
/// caller. Takes at most six seconds.
pub fn collect(arena: Allocator, io: Io, env: *const Environ.Map, cwd: []const u8, cancel: *const c.Cancel) ?[]const u8 {
    const root = instructions.gitRoot(arena, io, cwd) catch return null;
    if (root == null) return null;
    var q: Query = .{ .arena = arena, .io = io, .env = env, .cwd = cwd, .cancel = cancel, .deadline = util.monoMs(io) + total_timeout_ms };

    // Independent questions, asked at the same time.
    var branch: ?[]const u8 = null;
    var main: ?[]const u8 = null;
    var user: ?[]const u8 = null;
    var log: ?[]const u8 = null;
    var status: Status = .failed;
    var group: Io.Group = .init;
    group.async(io, Query.ask, .{ &q, &branch, @as([]const []const u8, &.{ "symbolic-ref", "--quiet", "--short", "HEAD" }) });
    group.async(io, Query.mainBranch, .{ &q, &main });
    group.async(io, Query.ask, .{ &q, &user, @as([]const []const u8, &.{ "config", "user.name" }) });
    group.async(io, Query.ask, .{ &q, &log, @as([]const []const u8, &.{ "--no-optional-locks", "log", "--oneline", "-n", "5" }) });
    group.async(io, Query.readStatus, .{ &q, &status });
    group.await(io) catch return null;
    if (cancel.requested()) return null;
    if (q.timed_out.load(.acquire) and util.monoMs(io) >= q.deadline) return null;

    const shown = switch (status) {
        .failed => return null,
        .skipped => |why| std.fmt.allocPrint(arena, "({s}; working-tree cleanliness is unknown)", .{why}) catch return null,
        .text => |s| if (s.len == 0) "(clean)" else truncate(arena, s) catch return null,
    };
    return render(arena, branch orelse "HEAD", main orelse "main", user orelse "", shown, log orelse "") catch null;
}

fn render(arena: Allocator, branch: []const u8, main: []const u8, user: []const u8, status: []const u8, log: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena,
        \\<system-reminder>
        \\As you answer the user's questions, you can use the following context:
        \\# gitStatus
        \\This is the git status at the start of the conversation. Note that this status is a snapshot in time, and will not update during the conversation.
        \\
        \\Current branch: {s}
        \\
        \\Main branch (you will usually use this for PRs): {s}
        \\
        \\
    , .{ branch, main });
    if (user.len > 0) try out.print(arena, "Git user: {s}\n\n", .{user});
    try out.print(arena,
        \\Status:
        \\{s}
        \\
        \\Recent commits:
        \\{s}
        \\
        \\This context was attached automatically; it is not part of the user's message. It describes the user's workspace, so it does not need to be reported back.
        \\</system-reminder>
        \\
    , .{ status, log });
    return out.items;
}

/// Counts UTF-16 units like QC, but never splits a character.
fn truncate(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var units: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        units += if (n == 4) 2 else 1;
        if (units > max_status_chars) return std.mem.concat(arena, u8, &.{ s[0..i], truncated_note });
        i = @min(i + n, s.len);
    }
    return s;
}

const Status = union(enum) { failed, skipped: []const u8, text: []const u8 };

const Query = struct {
    arena: Allocator,
    io: Io,
    env: *const Environ.Map,
    cwd: []const u8,
    cancel: *const c.Cancel,
    deadline: i64,
    timed_out: std.atomic.Value(bool) = .init(false),

    fn run(q: *Query, args: []const []const u8) git.Error!git.Output {
        const left = q.deadline - util.monoMs(q.io);
        const timeout: u32 = @intCast(std.math.clamp(left, 1, command_timeout_ms));
        return git.run(q.arena, q.io, q.env, args, .{ .dir = q.cwd, .timeout_ms = timeout }, q.cancel) catch |e| {
            if (e == error.Timeout) q.timed_out.store(true, .release);
            return e;
        };
    }

    /// Stores the trimmed output of a successful, non-empty answer.
    fn ask(q: *Query, out: *?[]const u8, args: []const []const u8) void {
        const r = q.run(args) catch return;
        const text = util.trimSpace(r.stdout);
        if (r.code == 0 and text.len > 0) out.* = text;
    }

    fn mainBranch(q: *Query, out: *?[]const u8) void {
        var ref: ?[]const u8 = null;
        q.ask(&ref, &.{ "symbolic-ref", "refs/remotes/origin/HEAD", "--short" });
        if (ref) |r| {
            out.* = if (std.mem.startsWith(u8, r, "origin/")) r[7..] else r;
            return;
        }
        var main: ?[]const u8 = null;
        var master: ?[]const u8 = null;
        q.ask(&main, &.{ "rev-parse", "--verify", "refs/heads/main" });
        if (main == null) q.ask(&master, &.{ "rev-parse", "--verify", "refs/heads/master" });
        out.* = if (master != null) "master" else "main";
    }

    /// `git status` runs content filters from the configuration, which can be
    /// any command. With a filter configured it is not run at all.
    fn readStatus(q: *Query, out: *Status) void {
        const unverified = "not collected: Git filter configuration could not be verified";
        const config = q.run(&.{ "config", "--includes", "--null", "--name-only", "--list" }) catch |e| {
            if (e != error.NotFound) out.* = .{ .skipped = unverified };
            return;
        };
        const complete = config.stdout.len == 0 or config.stdout[config.stdout.len - 1] == 0;
        if (config.code != 0 or !complete) {
            out.* = .{ .skipped = unverified };
            return;
        }
        var keys = std.mem.splitScalar(u8, config.stdout, 0);
        while (keys.next()) |key| if (isFilterKey(key)) {
            out.* = .{ .skipped = "not collected: Git content filters are configured" };
            return;
        };
        const r = q.run(&.{ "--no-optional-locks", "status", "--short" }) catch return;
        if (r.code == 0) out.* = .{ .text = util.trimSpace(r.stdout) };
    }
};

fn isFilterKey(key: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(key, "filter.")) return false;
    return std.ascii.endsWithIgnoreCase(key[7..], ".clean") or std.ascii.endsWithIgnoreCase(key[7..], ".process");
}

// ---- tests ------------------------------------------------------------------

const SystemTmp = @import("../test_util.zig").SystemTmp;

const Repo = struct {
    arena: std.heap.ArenaAllocator,
    tmp: SystemTmp,
    env: Environ.Map,
    dir: []const u8,
    cancel: c.Cancel = .{},

    fn init(r: *Repo) !void {
        r.* = .{ .arena = .init(std.testing.allocator), .tmp = try .init(), .env = undefined, .dir = undefined };
        const a = r.arena.allocator();
        r.env = try std.testing.environ.createMap(a);
        r.dir = try a.dupe(u8, r.tmp.path());
        // The user's own configuration must not affect the tests.
        try r.env.put("HOME", r.dir);
        try r.env.put("GIT_CONFIG_NOSYSTEM", "1");
        _ = r.env.swapRemove("XDG_CONFIG_HOME");
    }
    fn deinit(r: *Repo) void {
        r.arena.deinit();
        r.tmp.deinit();
    }
    /// Runs a script in the repository.
    fn sh(r: *Repo, script: []const u8) !void {
        const res = try std.process.run(r.arena.allocator(), std.testing.io, .{ .argv = &.{ "/bin/sh", "-ec", script }, .cwd = .{ .path = r.dir }, .environ_map = &r.env });
        if (!res.term.success()) {
            std.debug.print("{s}\n", .{res.stderr});
            return error.ScriptFailed;
        }
    }
    fn status(r: *Repo, sub: []const u8) !?[]const u8 {
        const a = r.arena.allocator();
        return collect(a, std.testing.io, &r.env, try std.fs.path.join(a, &.{ r.dir, sub }), &r.cancel);
    }
    fn expectHas(r: *Repo, sub: []const u8, wants: []const []const u8) !void {
        const text = try r.status(sub) orelse return error.TestExpectedStatus;
        for (wants) |w| if (std.mem.find(u8, text, w) == null) {
            std.debug.print("missing {s} in:\n{s}\n", .{ w, text });
            return error.TestExpectedText;
        };
    }
};

const setup = "git init -q -b main repo; cd repo; git config user.name U; git config user.email u@e; ";

test "git context: changes, subdirectories and inherited GIT_DIR" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.sh(setup ++ "echo 1 > a; mkdir sub; git add a; git commit -qm one; git checkout -qb feat/x; echo 2 >> a; echo n > new");
    try r.env.put("GIT_DIR", "/nonexistent");
    try r.expectHas("repo", &.{ "Current branch: feat/x\n", "(you will usually use this for PRs): main\n", "Git user: U\n", "Status:\nM a\n?? new\n\nRecent commits:\n", " one\n\nThis context" });
    try r.expectHas("repo/sub", &.{"M ../a\n"});
}

test "git context: no commits, detached, only master" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.sh(setup);
    try r.expectHas("repo", &.{ "Current branch: main\n", "Status:\n(clean)\n\nRecent commits:\n\n\nThis" });
    try r.sh("cd repo; git config --unset user.name; git -c user.name=x commit -q --allow-empty -m one; git branch -m master; git checkout -q --detach");
    try r.expectHas("repo", &.{ "Current branch: HEAD\n", "PRs): master\n\nStatus:" });
}

test "git context: content filters never run" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.sh(setup ++ "echo 1 > a; git add a; git commit -qm one; git config filter.x.clean 'touch ran; cat'; echo '* filter=x' > .gitattributes; echo 2 > a");
    try r.expectHas("repo", &.{"Status:\n(not collected: Git content filters are configured; working-tree cleanliness is unknown)\n"});
    try std.testing.expect(!util.exists(std.testing.io, try std.fs.path.join(r.arena.allocator(), &.{ r.dir, "repo/ran" })));
    try std.testing.expect(isFilterKey("FILTER.lfs.Process") and !isFilterKey("filter.clean") and !isFilterKey("filter.x.smudge"));
}

test "git context: long status is truncated" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.sh(setup ++ "i=0; while [ $i -lt 150 ]; do echo > file-with-a-long-name-$i; i=$((i+1)); done");
    try r.expectHas("repo", &.{truncated_note ++ "\n\nRecent commits:"});
}

test "git context: left out without a repository, git, or time" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    const io = std.testing.io;
    try r.tmp.dir.createDirPath(io, "empty/.git");
    try std.testing.expect(try r.status("empty") == null);
    try r.sh(setup);
    try r.env.put("PATH", "/nonexistent");
    try std.testing.expect(try r.status("repo") == null);
    // A git that never answers; cancel instead of waiting out the limit.
    try r.tmp.dir.createDirPath(io, "bin");
    try r.tmp.dir.writeFile(io, .{ .sub_path = "bin/git", .data = "#!/bin/sh\nexec sleep 60\n", .flags = .{ .permissions = .executable_file } });
    try r.env.put("PATH", try std.fmt.allocPrint(r.arena.allocator(), "{s}/bin:/bin:/usr/bin", .{r.dir}));
    var watcher = try io.concurrent(struct {
        fn run(i: Io, cancel: *c.Cancel) void {
            Io.sleep(i, .fromMilliseconds(100), .awake) catch {};
            cancel.set();
        }
    }.run, .{ io, &r.cancel });
    defer watcher.await(io);
    const start = util.monoMs(io);
    try std.testing.expect(try r.status("repo") == null);
    try std.testing.expect(util.monoMs(io) - start < 2000);
}
