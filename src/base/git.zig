//! Runs git for the program itself: fixed safe options, a clean environment,
//! no shell, a timeout and an output limit. Later phases extend this file; no
//! other code may start git.

const std = @import("std");
const util = @import("util.zig");
const Cancel = @import("../runtime/Cancel.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

pub const Options = struct {
    dir: []const u8,
    timeout_ms: u32 = 5_000,
    max_output: usize = 32 << 20,
};
pub const Output = struct { code: u8, stdout: []const u8, stderr: []const u8 };
pub const Error = error{ OutOfMemory, NotFound, Timeout, OutputTooLarge, Canceled, SpawnFailed };

/// Repository configuration must not make git run other programs.
const safe_options = [_][]const u8{
    "-c", "core.fsmonitor=false",
    "-c", "gc.auto=0",
    "-c", "maintenance.auto=false",
    "-c", "core.hooksPath=/dev/null",
    "-c", "protocol.ext.allow=never",
    // Would run `gpg.program` for every signed commit in a log.
    "-c", "log.showSignature=false",
};

/// Variables that point git at a particular repository. A process started from
/// a git hook inherits them.
pub const selector_vars: []const []const u8 = &.{
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_NAMESPACE",
    "GIT_PREFIX",
    "GIT_CEILING_DIRECTORIES",
    "GIT_DISCOVERY_ACROSS_FILESYSTEM",
};

pub fn cleanEnv(arena: Allocator, env: *const Environ.Map) error{OutOfMemory}!Environ.Map {
    var out = try env.clone(arena);
    for (selector_vars) |name| _ = out.swapRemove(name);
    try out.put("GIT_OPTIONAL_LOCKS", "0");
    try out.put("GIT_TERMINAL_PROMPT", "0");
    try out.put("GIT_ASKPASS", "");
    return out;
}

/// Blocking: call from a worker. stdin is closed. Kills the process group on
/// timeout and cancel. A non-zero exit is not an error.
pub fn run(arena: Allocator, io: Io, env: *const Environ.Map, args: []const []const u8, opts: Options, cancel: *const Cancel) Error!Output {
    const git_env = try cleanEnv(arena, env);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, try findGit(arena, io, env));
    try argv.appendSlice(arena, &safe_options);
    try argv.appendSlice(arena, &.{ "-C", opts.dir });
    try argv.appendSlice(arena, args);

    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = &git_env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0, // its own group, so helpers it starts die with it
    }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound, error.AccessDenied, error.PermissionDenied => error.NotFound,
        error.Canceled => error.Canceled,
        else => error.SpawnFailed,
    };
    const pid = child.id.?; // set until `wait`
    var finished = false;
    defer if (!finished) {
        _ = std.c.kill(-pid, .KILL);
        child.kill(io);
    };

    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(arena, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    const deadline = util.monoMs(io) + opts.timeout_ms;
    while (true) {
        if (cancel.requested()) return error.Canceled;
        const left = deadline - util.monoMs(io);
        if (left <= 0) return error.Timeout;
        streams.fill(4096, .{ .duration = .{ .raw = .fromMilliseconds(@min(left, 50)), .clock = .awake } }) catch |e| switch (e) {
            error.Timeout => continue,
            error.EndOfStream => break,
            error.Canceled => return error.Canceled,
            error.ConcurrencyUnavailable => return error.SpawnFailed,
        };
        if (streams.reader(0).buffered().len + streams.reader(1).buffered().len > opts.max_output) return error.OutputTooLarge;
    }
    streams.checkAnyError() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.SpawnFailed;
    // Both pipes are closed, so the process is ending.
    const term = child.wait(io) catch return error.SpawnFailed;
    finished = true;
    return .{
        .code = switch (term) {
            .exited => |code| code,
            else => 255,
        },
        .stdout = try arena.dupe(u8, streams.reader(0).buffered()),
        .stderr = try arena.dupe(u8, streams.reader(1).buffered()),
    };
}

/// Looks through the `PATH` of `env`; `std` would use the one this process
/// was started with.
fn findGit(arena: Allocator, io: Io, env: *const Environ.Map) Error![]const u8 {
    var dirs = std.mem.splitScalar(u8, util.getenv(env, "PATH"), ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue; // never from the working directory
        const file = try std.fs.path.join(arena, &.{ dir, "git" });
        const st = Io.Dir.cwd().statFile(io, file, .{}) catch continue;
        if (st.kind != .file) continue; // a directory passes the next check
        Io.Dir.cwd().access(io, file, .{ .execute = true }) catch continue;
        return file;
    }
    return error.NotFound;
}

// ---- tests ------------------------------------------------------------------

const TestGit = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    env: Environ.Map,
    dir: []const u8,
    cancel: Cancel = .{},

    fn init(t: *TestGit) !void {
        t.* = .{ .arena = .init(std.testing.allocator), .tmp = std.testing.tmpDir(.{}), .env = undefined, .dir = undefined };
        const a = t.arena.allocator();
        t.env = try std.testing.environ.createMap(a);
        t.dir = try t.tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    }
    fn deinit(t: *TestGit) void {
        t.arena.deinit();
        t.tmp.cleanup();
    }
    fn git(t: *TestGit, args: []const []const u8, opts: struct { timeout_ms: u32 = 5000, max_output: usize = 1 << 20 }) Error!Output {
        return run(t.arena.allocator(), std.testing.io, &t.env, args, .{ .dir = t.dir, .timeout_ms = opts.timeout_ms, .max_output = opts.max_output }, &t.cancel);
    }
    /// Puts an executable named git first in PATH.
    fn fakeGit(t: *TestGit, script: []const u8) !void {
        const io = std.testing.io;
        try t.tmp.dir.createDirPath(io, "bin");
        try t.tmp.dir.writeFile(io, .{ .sub_path = "bin/git", .data = script, .flags = .{ .permissions = .executable_file } });
        try t.env.put("PATH", try std.fmt.allocPrint(t.arena.allocator(), "{s}/bin:/usr/bin:/bin", .{t.dir}));
    }
};

test "git: runs, reports exit codes and ignores inherited selectors" {
    var t: TestGit = undefined;
    try t.init();
    defer t.deinit();
    try t.env.put("GIT_DIR", "/nonexistent");
    try std.testing.expectEqual(0, (try t.git(&.{ "init", "-q", "-b", "main", "." }, .{})).code);
    const branch = try t.git(&.{ "symbolic-ref", "--short", "HEAD" }, .{});
    try std.testing.expectEqualStrings("main\n", branch.stdout);
    const bad = try t.git(&.{ "rev-parse", "--verify", "refs/heads/nope" }, .{});
    try std.testing.expect(bad.code != 0 and bad.stderr.len > 0);
}

test "git: timeout, cancel, size limit and missing program" {
    var t: TestGit = undefined;
    try t.init();
    defer t.deinit();
    try t.fakeGit("#!/bin/sh\nsleep 30 & sleep 30\n");
    const start = util.monoMs(std.testing.io);
    try std.testing.expectError(error.Timeout, t.git(&.{"x"}, .{ .timeout_ms = 100 }));
    try std.testing.expect(util.monoMs(std.testing.io) - start < 2000);
    t.cancel.set();
    try std.testing.expectError(error.Canceled, t.git(&.{"x"}, .{}));
    t.cancel = .{};
    try t.fakeGit("#!/bin/sh\nexec yes\n");
    try std.testing.expectError(error.OutputTooLarge, t.git(&.{"x"}, .{ .max_output = 10_000 }));
    try t.env.put("PATH", "/nonexistent:bin");
    try std.testing.expectError(error.NotFound, t.git(&.{"x"}, .{}));
}

test "git: a directory named git in PATH is skipped" {
    var t: TestGit = undefined;
    try t.init();
    defer t.deinit();
    try t.fakeGit("#!/bin/sh\necho found\n");
    try t.tmp.dir.createDirPath(std.testing.io, "src/git");
    try t.env.put("PATH", try std.fmt.allocPrint(t.arena.allocator(), "{s}/src:{s}/bin", .{ t.dir, t.dir }));
    try std.testing.expectEqualStrings("found\n", (try t.git(&.{"x"}, .{})).stdout);
}

test "git: a log never runs the signature program of the repository" {
    var t: TestGit = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const io = std.testing.io;
    for ([_][]const []const u8{ &.{ "init", "-q", "." }, &.{ "config", "log.showSignature", "true" } }) |args|
        try std.testing.expectEqual(0, (try t.git(args, .{})).code);
    try t.tmp.dir.writeFile(io, .{ .sub_path = "gpg", .data = "#!/bin/sh\ntouch \"${0%/*}/ran\"\n", .flags = .{ .permissions = .executable_file } });
    _ = try t.git(&.{ "config", "gpg.program", try std.fs.path.join(a, &.{ t.dir, "gpg" }) }, .{});
    const tree = std.mem.trimEnd(u8, (try t.git(&.{"write-tree"}, .{})).stdout, "\n");
    const who = "a <a@b> 1700000000 +0000";
    const commit = try std.fmt.allocPrint(a, "tree {s}\nauthor {s}\ncommitter {s}\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n aaaa\n -----END PGP SIGNATURE-----\n\nsigned\n", .{ tree, who, who });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "commit", .data = commit });
    const id = std.mem.trimEnd(u8, (try t.git(&.{ "hash-object", "-t", "commit", "-w", "commit" }, .{})).stdout, "\n");
    try std.testing.expectEqual(0, (try t.git(&.{ "update-ref", "HEAD", id }, .{})).code);
    const log = try t.git(&.{ "log", "--oneline" }, .{});
    try std.testing.expect(std.mem.endsWith(u8, log.stdout, " signed\n"));
    try std.testing.expect(!util.exists(io, try std.fs.path.join(a, &.{ t.dir, "ran" })));
}
