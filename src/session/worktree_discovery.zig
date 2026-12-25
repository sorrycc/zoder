//! Cross-worktree session bucket discovery. Follows QC
//! `services/worktree-discovery.ts`: discovers sessions saved in sibling
//! worktree buckets of the same Git repository so `--resume`, `--continue`,
//! `--list-sessions`, and `--delete-session` work from both the main checkout
//! and any linked worktree.

const std = @import("std");
const git = @import("../base/git.zig");
const paths = @import("../config/paths.zig");
const permission_paths = @import("../permission/paths.zig");
const Cancel = @import("../runtime/Cancel.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const DataPaths = paths.DataPaths;

const never: Cancel = .{};
const command_ms = 5_000;

pub const Bucket = struct {
    /// `<data.root>/projects/<encoded>`
    project_dir: []const u8,
    /// Working directory corresponding to this bucket.
    cwd: []const u8,
    /// True for the startup working directory's own bucket.
    is_current: bool,
};

/// Returns the current project's bucket first, followed by sibling worktree
/// buckets in the same Git repository (deduplicated by bucket directory).
pub fn buckets(
    a: Allocator,
    io: Io,
    env: ?*const Environ.Map,
    data: DataPaths,
    cwd: []const u8,
) Allocator.Error![]const Bucket {
    var out: std.ArrayList(Bucket) = .empty;
    try out.append(a, .{ .project_dir = data.project, .cwd = cwd, .is_current = true });
    const env_map = env orelse return out.items;
    const roots = try listWorktreeRoots(a, io, env_map, cwd);
    if (roots.len <= 1) return out.items;
    const subdir = (try repoSubdir(a, io, env_map, cwd)) orelse "";

    for (roots) |root| {
        // Prefer matching relative subdirectory when invoked from inside a subdir,
        // and also consider the worktree root itself.
        if (subdir.len > 0) {
            const sub = try std.fs.path.join(a, &.{ root, subdir });
            const canon = Io.Dir.cwd().realPathFileAlloc(io, sub, a) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => sub,
            };
            try addBucket(a, data.root, &out, canon);
        }
        try addBucket(a, data.root, &out, root);
    }
    return out.items;
}

fn listWorktreeRoots(a: Allocator, io: Io, env: *const Environ.Map, dir: []const u8) Allocator.Error![]const []const u8 {
    const o = git.run(a, io, env, &.{ "worktree", "list", "--porcelain" }, .{ .dir = dir, .timeout_ms = command_ms }, &never) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else &.{};
    if (o.code != 0) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, o.stdout, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (!std.mem.startsWith(u8, trimmed, "worktree ")) continue;
        const raw = trimmed["worktree ".len..];
        if (raw.len == 0) continue;
        const real = Io.Dir.cwd().realPathFileAlloc(io, raw, a) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => raw,
        };
        const dup = for (out.items) |x| {
            if (permission_paths.same(x, real)) break true;
        } else false;
        if (!dup) try out.append(a, real);
    }
    return out.items;
}

fn repoSubdir(a: Allocator, io: Io, env: *const Environ.Map, dir: []const u8) Allocator.Error!?[]const u8 {
    const o = git.run(a, io, env, &.{ "rev-parse", "--show-prefix" }, .{ .dir = dir, .timeout_ms = command_ms }, &never) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    if (o.code != 0) return null;
    const raw = std.mem.trimEnd(u8, o.stdout, "\r\n");
    return std.mem.trimEnd(u8, raw, "/");
}

fn addBucket(a: Allocator, data_root: []const u8, out: *std.ArrayList(Bucket), cand_cwd: []const u8) Allocator.Error!void {
    const encoded = try paths.encodeProject(a, cand_cwd);
    const project_dir = try std.fs.path.join(a, &.{ data_root, "projects", encoded });
    for (out.items) |existing| {
        if (permission_paths.same(existing.project_dir, project_dir) or permission_paths.same(existing.cwd, cand_cwd)) return;
    }
    try out.append(a, .{ .project_dir = project_dir, .cwd = cand_cwd, .is_current = false });
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "worktree discovery: finds sibling worktree buckets in both directions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp: @import("../test_util.zig").SystemTmp = try .init();
    defer tmp.deinit();
    var env = try testing.environ.createMap(a);
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");

    const repo = try std.fs.path.join(a, &.{ tmp.path(), "repo" });
    const wt = try std.fs.path.join(a, &.{ tmp.path(), "repo", ".qoder", "worktrees", "feat" });
    try tmp.dir.createDirPath(io, "repo/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/f", .data = "1\n" });
    for ([_][]const []const u8{
        &.{ "init", "-q" },
        &.{ "add", "." },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "init" },
        &.{ "worktree", "add", "-q", "-b", "worktree-feat", wt },
    }) |argv| {
        const res = try git.run(a, io, &env, argv, .{ .dir = repo, .timeout_ms = 5_000 }, &never);
        try testing.expectEqual(0, res.code);
    }

    const data_root = try std.fs.path.join(a, &.{ tmp.path(), "data" });
    const main_data: DataPaths = .{ .root = data_root, .project = try std.fs.path.join(a, &.{ data_root, "projects", try paths.encodeProject(a, repo) }) };
    const from_main = try buckets(a, io, &env, main_data, repo);
    try testing.expectEqual(@as(usize, 2), from_main.len);
    try testing.expect(from_main[0].is_current and permission_paths.same(from_main[0].cwd, repo));
    try testing.expect(!from_main[1].is_current and permission_paths.same(from_main[1].cwd, wt));

    const wt_data: DataPaths = .{ .root = data_root, .project = try std.fs.path.join(a, &.{ data_root, "projects", try paths.encodeProject(a, wt) }) };
    const from_wt = try buckets(a, io, &env, wt_data, wt);
    try testing.expectEqual(@as(usize, 2), from_wt.len);
    try testing.expect(from_wt[0].is_current and permission_paths.same(from_wt[0].cwd, wt));
    try testing.expect(!from_wt[1].is_current and permission_paths.same(from_wt[1].cwd, repo));

    // From a subdirectory inside the worktree, finds the matching subdirectory in main.
    const wt_sub = try std.fs.path.join(a, &.{ wt, "sub" });
    const main_sub = try std.fs.path.join(a, &.{ repo, "sub" });
    const wt_sub_data: DataPaths = .{ .root = data_root, .project = try std.fs.path.join(a, &.{ data_root, "projects", try paths.encodeProject(a, wt_sub) }) };
    const from_sub = try buckets(a, io, &env, wt_sub_data, wt_sub);
    var saw_main_sub = false;
    for (from_sub) |b| if (permission_paths.same(b.cwd, main_sub)) {
        saw_main_sub = true;
    };
    try testing.expect(saw_main_sub);
}
