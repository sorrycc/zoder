//! Git worktrees for agents that work apart from their parent: create, open
//! again, look for changes, remove, and clean up after a crash. Location, names
//! and the owner marker follow QC `services/worktreeService.ts`.
//!
//! What must hold: a worktree with changes, or one that cannot be checked, is
//! never deleted. Nothing outside of the own index is touched, `git worktree
//! prune` never runs, and neither the configuration nor the ignore files of the
//! user change. `--force` is only for a checkout that no agent has seen.
//!
//! Everything blocks on git: call it from jobs only. Allocators must be arenas.

const std = @import("std");
const id_gen = @import("../base/ids.zig");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const git = @import("../base/git.zig");
const platform = @import("../base/platform.zig");
const Cancel = @import("../runtime/Cancel.zig");
const paths = @import("../permission/paths.zig");
const replace = @import("task_record.zig").replace;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

const command_ms = 5_000;
const fetch_ms = 5_000;
const review_fetch_ms = 30_000;
const add_ms = 10 * 60_000;
const repo_lock_ms = 30_000;
/// Another agent may be checking out a large repository meanwhile.
const create_lock_ms = add_ms;
const lock_step_ms = 100;
const max_lock_retries = 3;
const max_slug = 256;
const max_error_bytes = 2_000;
const max_record_bytes = 4 << 20;
const max_included_files = 10_000;
const max_included_bytes = 1 << 30;
/// In one command; far below the limit for arguments.
const max_checked_paths = 200;
const day_ms = 24 * 60 * 60_000;
const stale_ms = day_ms;
const forget_ms = 30 * day_ms;

const marker_name = "qoder-worktree.json";
const base_name = "QODER_BASE";
const branch_file_name = "QODER_BRANCH";
const included_file_name = "QODER_INCLUDED";
const writes_file_name = "QODER_WRITES";
const max_nested_scan_depth = 64;
const max_nested_scan_dirs = 100_000;
const max_metadata_bytes = 8 << 20;

/// Cleaning up goes on after the agent was canceled.
const never: Cancel = .{};

pub const Host = struct {
    io: Io,
    /// Finds git; `base/git.zig` cleans it.
    env: *const Environ.Map,
    /// `~/.qoder`
    data_root: []const u8,
    /// Usually `.qoder`.
    config_dir_name: []const u8,
};

/// `worktree` in the settings.
pub const Settings = struct {
    base_ref: enum { fresh, head } = .fresh,
    sparse_paths: []const []const u8 = &.{},
    symlink_directories: []const []const u8 = &.{},

    /// Values that make no sense count as absent, as in QC.
    pub fn from(a: Allocator, v: json.Value) Allocator.Error!Settings {
        return .{
            .base_ref = if (std.mem.eql(u8, json.str(v, "baseRef"), "head")) .head else .fresh,
            .sparse_paths = try strings(a, v, "sparsePaths"),
            .symlink_directories = try strings(a, v, "symlinkDirectories"),
        };
    }
};

pub const CreateOptions = struct {
    agent_id: []const u8,
    agent_type: []const u8,
    session_id: []const u8,
    /// Of the parent; absolute.
    cwd: []const u8,
    /// `Workspace.project_root` of the parent.
    project_root: []const u8,
    settings: Settings = .{},
};

const State = enum { creating, ready, removed_clean };

/// `<index>/<slug>.json`
const Record = struct {
    state: State = .creating,
    agent_id: []const u8,
    agent_type: []const u8,
    session_id: []const u8,
    path: []const u8,
    branch: []const u8,
    /// "" until it is known.
    base: []const u8 = "",
    common_dir: []const u8,
    main_root: []const u8,
    source_root: []const u8,
    /// Where the parent was, below `source_root`.
    subdir: []const u8,
    created_ms: i64,
    ended_ms: ?i64 = null,
    writes: []const []const u8 = &.{},
    links: []const []const u8 = &.{},
    sparse: bool = false,
    /// A run has written files that are not in `writes` yet. After a crash
    /// nobody knows them.
    unrecorded: bool = false,

    fn save(r: *const Record, a: Allocator, io: Io, file: []const u8) !void {
        const v = try json.object(a, .{
            .version = 1,
            .state = @as([]const u8, @tagName(r.state)),
            .agent_id = r.agent_id,
            .agent_type = r.agent_type,
            .session_id = r.session_id,
            .path = r.path,
            .branch = r.branch,
            .base = r.base,
            .common_dir = r.common_dir,
            .main_root = r.main_root,
            .source_root = r.source_root,
            .subdir = r.subdir,
            .created_ms = r.created_ms,
            .ended_ms = r.ended_ms,
            .writes = r.writes,
            .links = r.links,
            .sparse = r.sparse,
            .unrecorded = r.unrecorded,
        });
        try replace(a, io, file, try json.stringifyOpts(a, v, .{ .sort_keys = false }));
    }

    /// null for a file that is missing, damaged or from another version.
    fn load(a: Allocator, io: Io, file: []const u8) Allocator.Error!?Record {
        const text = Io.Dir.cwd().readFileAlloc(io, file, a, .limited(max_record_bytes)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
        const v = json.parseOrNull(a, text) orelse return null;
        if (json.int(v, "version") != 1) return null;
        const r: Record = .{
            .state = std.meta.stringToEnum(State, json.str(v, "state")) orelse return null,
            .agent_id = json.str(v, "agent_id"),
            .agent_type = json.str(v, "agent_type"),
            .session_id = json.str(v, "session_id"),
            .path = json.str(v, "path"),
            .branch = json.str(v, "branch"),
            .base = json.str(v, "base"),
            .common_dir = json.str(v, "common_dir"),
            .main_root = json.str(v, "main_root"),
            .source_root = json.str(v, "source_root"),
            .subdir = json.str(v, "subdir"),
            .created_ms = json.int(v, "created_ms"),
            .ended_ms = if (json.get(v, "ended_ms")) |x| (if (x == .integer) x.integer else null) else null,
            .writes = try strings(a, v, "writes"),
            .links = try strings(a, v, "links"),
            .sparse = json.boolean(v, "sparse"),
            .unrecorded = json.boolean(v, "unrecorded"),
        };
        // Git gets these as arguments.
        for ([_][]const u8{ r.path, r.common_dir, r.main_root, r.source_root }) |p| if (p.len == 0 or p[0] != '/') return null;
        if (r.session_id.len == 0 or !std.mem.startsWith(u8, r.branch, "worktree-agent-")) return null;
        if (r.base.len > 0 and !isCommit(r.base)) return null;
        return r;
    }

    /// A git command about the whole repository runs here.
    fn home(r: *const Record, a: Allocator, io: Io) Allocator.Error![]const u8 {
        // Next to a bare repository there is no checkout.
        return if (util.exists(io, try join(a, r.main_root, ".git"))) r.main_root else r.common_dir;
    }
};

pub const Worktree = struct {
    /// Real path.
    root: []const u8,
    /// Where the agent starts.
    cwd: []const u8,
    /// Set before `removeIfUnchanged` and `close`: files that Write and Edit
    /// wrote. Absolute.
    writes: []const []const u8 = &.{},
    /// False when some are missing in `writes`.
    writes_known: bool = true,
    /// Further checkouts that must stay closed to the agent, besides the main
    /// one and that of its parent.
    more_roots: []const []const u8 = &.{},
    /// What the base is called: `origin/main`, `HEAD`.
    base_ref: []const u8 = "",
    /// The parent has changes, or another commit, that are missing here.
    differs: bool = false,
    /// The directory of the parent does not exist in the base commit.
    subdir_missing: bool = false,
    has_submodules: bool = false,
    /// Git does not ignore the directory of worktrees.
    unignored: bool = false,
    /// For stderr.
    warnings: []const []const u8 = &.{},

    rec: Record,
    /// Of `rec`.
    file: []const u8,
    /// Held until `close`; ends with the process.
    lock: Io.File,

    pub fn branch(w: *const Worktree) []const u8 {
        return w.rec.branch;
    }
    pub fn base(w: *const Worktree) []const u8 {
        return w.rec.base;
    }
    /// The main checkout; a real path, like `sourceRoot`.
    pub fn mainRoot(w: *const Worktree) []const u8 {
        return w.rec.main_root;
    }
    /// The checkout of the parent; can be the main one.
    pub fn sourceRoot(w: *const Worktree) []const u8 {
        return w.rec.source_root;
    }
    /// Directories that are the same as in the main checkout.
    pub fn links(w: *const Worktree) []const []const u8 {
        return w.rec.links;
    }
};

pub const CreateError = error{ NotARepository, BareRepository, NoCommits, Busy, Canceled, AlreadyExists, UnsafeLocation, GitFailed, OutOfMemory };
/// `Gone`: the directory is not there any more, or not what it was.
pub const ReopenError = CreateError || error{Gone};

pub const Reason = enum { files, commits, other_branch, operation, hidden_files, ignored_files, submodules };
pub const Verdict = union(enum) { unchanged, changed: Reason, unknown: []const u8 };

// ---- small things -----------------------------------------------------------

fn strings(a: Allocator, v: json.Value, key: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (json.arr(v, key)) |x| if (x == .string) try out.append(a, x.string);
    return out.items;
}

fn join(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ dir, name });
}

fn isCommit(s: []const u8) bool {
    if (s.len != 40 and s.len != 64) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return false;
    return true;
}

fn realPath(a: Allocator, io: Io, path: []const u8) Allocator.Error!?[]const u8 {
    return Io.Dir.cwd().realPathFileAlloc(io, path, a) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else null;
}

/// Something is there, a broken link included. Trouble counts as yes.
fn occupied(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |e| return e != error.FileNotFound and e != error.NotDir;
    return true;
}

fn kindOf(io: Io, path: []const u8) ?Io.File.Kind {
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    return st.kind;
}

fn nowMs(io: Io) i64 {
    return Io.Clock.real.now(io).toMilliseconds();
}

/// Below the repository, without tricks. Without a slash at the end; null for
/// a path that is not acceptable.
fn relativePath(raw: []const u8) ?[]const u8 {
    const p = std.mem.trimEnd(u8, util.trimSpace(raw), "/");
    if (p.len == 0 or p[0] == '/' or std.mem.findScalar(u8, p, 0) != null) return null;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return null;
    return p;
}

/// `agent-<type>-<end of the id>`, as in QC.
pub fn slugOf(a: Allocator, agent_type: []const u8, agent_id: []const u8, long: bool) Allocator.Error![]const u8 {
    var name: std.ArrayList(u8) = .empty;
    for (util.trimSpace(agent_type)) |ch| {
        const c: u8 = if (std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-') ch else '-';
        if (c == '-' and name.items.len > 0 and name.items[name.items.len - 1] == '-') continue;
        try name.append(a, c);
    }
    const suffix = agent_id[agent_id.len -| @as(usize, if (long) 16 else 8)..];
    var clean = std.mem.trim(u8, name.items, "._-");
    const room = max_slug - "agent-".len - 1 - suffix.len;
    if (clean.len > room) clean = std.mem.trimEnd(u8, clean[0..room], "._-");
    return std.fmt.allocPrint(a, "agent-{s}-{s}", .{ if (clean.len > 0) clean else "agent", suffix });
}

/// Where the records of a repository are.
fn indexDir(a: Allocator, h: Host, common_dir: []const u8, main_root: []const u8) Allocator.Error![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(common_dir, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    var name: std.ArrayList(u8) = .empty;
    for (std.fs.path.basename(main_root)) |ch| if (std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-') try name.append(a, ch);
    const shown = name.items[0..@min(name.items.len, 40)];
    return std.fmt.allocPrint(a, "{s}/worktree-index/{s}-{s}", .{ h.data_root, if (shown.len > 0) shown else "repo", hex[0..12] });
}

// ---- locks ------------------------------------------------------------------

/// Ends with the process. Unlike the lock of a session, a file system without
/// locks is a failure: nothing could be deleted safely there.
fn takeLock(io: Io, path: []const u8) error{ Busy, Failed }!Io.File {
    for (0..100) |_| {
        const file = Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .permissions = .fromMode(0o600) }) catch return error.Failed;
        const locked = file.tryLock(io, .exclusive) catch {
            file.close(io);
            return error.Failed;
        };
        if (!locked) {
            file.close(io);
            return error.Busy;
        }
        // `sweep` deletes lock files: this one could be a deleted file.
        const mine = file.stat(io) catch null;
        const named = Io.Dir.cwd().statFile(io, path, .{}) catch null;
        if (mine != null and named != null and mine.?.inode == named.?.inode) return file;
        file.close(io);
    }
    return error.Failed;
}

/// Always after the lock of a worktree, never before.
fn repoLock(a: Allocator, io: Io, index: []const u8, wait_ms: i64, cancel: *const Cancel, diag: *[]const u8) CreateError!Io.File {
    const path = try join(a, index, "repo.lock");
    var left = wait_ms;
    while (true) : (left -= lock_step_ms) {
        return takeLock(io, path) catch |e| {
            if (e == error.Failed) {
                diag.* = try std.fmt.allocPrint(a, "Failed to create worktree: cannot lock {s}", .{path});
                return error.GitFailed;
            }
            if (left <= 0) {
                diag.* = "Failed to create worktree: other worktrees of this repository are being created for too long.";
                return error.Busy;
            }
            try cancel.sleep(io, lock_step_ms);
            continue;
        };
    }
}

// ---- git --------------------------------------------------------------------

const Git = struct {
    a: Allocator,
    h: Host,
    dir: []const u8,
    cancel: *const Cancel = &never,

    fn run(g: Git, args: []const []const u8, timeout_ms: u32) git.Error!git.Output {
        return git.run(g.a, g.h.io, g.h.env, args, .{ .dir = g.dir, .timeout_ms = timeout_ms }, g.cancel);
    }

    /// The output without its last line break; null for a failed command.
    fn read(g: Git, args: []const []const u8) git.Error!?[]const u8 {
        const o = try g.run(args, command_ms);
        if (o.code != 0) return null;
        return if (std.mem.endsWith(u8, o.stdout, "\n")) o.stdout[0 .. o.stdout.len - 1] else o.stdout;
    }

    /// null when `ref` names no commit.
    fn commit(g: Git, ref: []const u8) git.Error!?[]const u8 {
        const id = try g.read(&.{ "rev-parse", "--verify", "--quiet", try std.mem.concat(g.a, u8, &.{ ref, "^{commit}" }) }) orelse return null;
        return if (isCommit(id)) id else null;
    }

    fn hasRef(g: Git, ref: []const u8) git.Error!bool {
        return (try g.run(&.{ "show-ref", "--verify", "--quiet", ref }, command_ms)).code == 0;
    }
};

fn gitError(a: Allocator, e: git.Error, diag: *[]const u8) CreateError {
    switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {},
    }
    diag.* = std.fmt.allocPrint(a, "Failed to create worktree: {s}", .{switch (e) {
        error.NotFound => "git was not found.",
        error.Timeout => "git took too long.",
        error.OutputTooLarge => "git wrote too much.",
        else => "git could not be started.",
    }}) catch return error.OutOfMemory;
    return error.GitFailed;
}

fn gitFailed(a: Allocator, stderr: []const u8, diag: *[]const u8) CreateError {
    diag.* = std.fmt.allocPrint(a, "Failed to create worktree: {s}", .{util.cutUtf8(util.trimSpace(stderr), max_error_bytes)}) catch return error.OutOfMemory;
    return error.GitFailed;
}

fn unsupported(a: Allocator, diag: *[]const u8, what: []const u8, e: CreateError) CreateError {
    diag.* = std.fmt.allocPrint(a, "Cannot create an isolated worktree: {s}. Retry with isolation: \"default\" to share the current directory.", .{what}) catch return error.OutOfMemory;
    return e;
}

/// Another git process was faster.
fn isLocked(stderr: []const u8) bool {
    for ([_][]const u8{ ".lock': File exists", "cannot lock ref", "could not lock" }) |s| if (std.mem.find(u8, stderr, s) != null) return true;
    return false;
}

const Repo = struct {
    source_root: []const u8,
    main_root: []const u8,
    common_dir: []const u8,
    subdir: []const u8,
};

fn findRepo(a: Allocator, h: Host, dir: []const u8, cancel: *const Cancel, diag: *[]const u8) CreateError!Repo {
    const g: Git = .{ .a = a, .h = h, .dir = dir, .cancel = cancel };
    const none = try std.fmt.allocPrint(a, "{s} is not inside a Git repository", .{dir});
    // Not `--path-format`: git before 2.31 does not know it.
    const o = g.run(&.{ "rev-parse", "--show-toplevel", "--git-common-dir", "--git-dir", "--show-prefix" }, command_ms) catch |e| return if (e == error.NotFound) unsupported(a, diag, none, error.NotARepository) else gitError(a, e, diag);
    if (o.code != 0) {
        const bare = g.read(&.{ "rev-parse", "--is-bare-repository" }) catch |e| return gitError(a, e, diag);
        if (bare != null and std.mem.eql(u8, bare.?, "true")) return unsupported(a, diag, try std.fmt.allocPrint(a, "{s} is a bare repository", .{dir}), error.BareRepository);
        return unsupported(a, diag, none, error.NotARepository);
    }
    var lines: [4][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, o.stdout[0..o.stdout.len -| 1], '\n');
    while (it.next()) |line| : (n += 1) {
        if (n == lines.len) break;
        lines[n] = line;
    }
    if (n != lines.len or it.next() != null) {
        diag.* = "Failed to create worktree: the path of the repository contains a line break.";
        return error.UnsafeLocation;
    }
    var real: [3][]const u8 = undefined;
    for (&real, lines[0..3]) |*r, p| r.* = try realPath(a, h.io, try std.fs.path.resolve(a, &.{ dir, p })) orelse return unsupported(a, diag, none, error.NotARepository);
    const source, const common, const private = real;
    return .{
        .source_root = source,
        .common_dir = common,
        .subdir = std.mem.trimEnd(u8, lines[3], "/"),
        .main_root = blk: {
            // Also right for a submodule, whose repository is somewhere else.
            if (std.mem.eql(u8, common, private)) break :blk source;
            const parent = util.dirname(common);
            if (std.mem.eql(u8, std.fs.path.basename(common), ".git")) break :blk parent;
            // A worktree of a submodule.
            const of: Git = .{ .a = a, .h = h, .dir = common, .cancel = cancel };
            const file = try join(a, common, "config");
            const tree = (of.read(&.{ "config", "--file", file, "core.worktree" }) catch |e| return gitError(a, e, diag)) orelse break :blk parent;
            break :blk try realPath(a, h.io, try std.fs.path.resolve(a, &.{ common, tree })) orelse parent;
        },
    };
}

/// What git knows about a checkout.
const Checkout = struct { root: []const u8, common_dir: []const u8, private: []const u8 };

/// null unless `dir` is the top of a linked worktree. Git would go on looking
/// in the parent directories, and find the main checkout.
fn checkoutAt(a: Allocator, h: Host, dir: []const u8) git.Error!?Checkout {
    const g: Git = .{ .a = a, .h = h, .dir = dir };
    const text = try g.read(&.{ "rev-parse", "--show-toplevel", "--git-common-dir", "--git-dir" }) orelse return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    var real: [3][]const u8 = undefined;
    for (&real) |*r| r.* = try realPath(a, h.io, try std.fs.path.resolve(a, &.{ dir, it.next() orelse return null })) orelse return null;
    const own = try realPath(a, h.io, dir) orelse return null;
    if (it.next() != null or !paths.same(real[0], own) or std.mem.eql(u8, real[1], real[2])) return null;
    return .{ .root = real[0], .common_dir = real[1], .private = real[2] };
}

// ---- owner marker -----------------------------------------------------------

fn markerText(a: Allocator, session_id: []const u8, pid: i64) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{{\n  \"version\": 1,\n  \"ownerSessionId\": {f},\n  \"ownerPid\": {d}\n}}\n", .{ json.fmtString(session_id), pid });
}

/// The session that QC and this program regard as the owner; null for none.
fn ownerOf(a: Allocator, io: Io, private: []const u8) Allocator.Error!?[]const u8 {
    const text = util.readFile(a, io, try join(a, private, marker_name), 64 << 10) orelse return null;
    const v = json.parseOrNull(a, text) orelse return null;
    const id = json.str(v, "ownerSessionId");
    return if (json.int(v, "version") == 1 and id.len > 0) id else null;
}

fn writeNew(io: Io, path: []const u8, text: []const u8) !void {
    const file = try Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    try file.writeStreamingAll(io, text);
}

// ---- create -----------------------------------------------------------------

/// The caller explains a failure with `diag`, which is never empty then, and
/// must not go on in the shared directory. Run `sweep` once before the first.
pub fn create(a: Allocator, h: Host, o: CreateOptions, cancel: *const Cancel, diag: *[]const u8) CreateError!Worktree {
    diag.* = "Failed to create worktree.";
    const repo = try findRepo(a, h, o.cwd, cancel, diag);
    var more: []const []const u8 = &.{};
    if (paths.below(repo.source_root, o.project_root) == null) {
        // The parent moved to another repository; its project stays closed, too.
        var ignored: []const u8 = "";
        if (findRepo(a, h, o.project_root, cancel, &ignored)) |x| {
            more = try a.dupe([]const u8, &.{ x.source_root, x.main_root });
        } else |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            // Without a repository the directory itself is all there is.
            else => more = try a.dupe([]const u8, &.{try realPath(a, h.io, o.project_root) orelse o.project_root}),
        }
    }
    var w = createAs(a, h, o, repo, try slugOf(a, o.agent_type, o.agent_id, false), cancel, diag) catch |e| switch (e) {
        error.AlreadyExists => try createAs(a, h, o, repo, try slugOf(a, o.agent_type, o.agent_id, true), cancel, diag),
        else => return e,
    };
    w.more_roots = more;
    return w;
}

fn createAs(a: Allocator, h: Host, o: CreateOptions, repo: Repo, slug: []const u8, cancel: *const Cancel, diag: *[]const u8) CreateError!Worktree {
    const io = h.io;
    const index = try indexDir(a, h, repo.common_dir, repo.main_root);
    _ = Io.Dir.cwd().createDirPathStatus(io, index, .fromMode(0o700)) catch |e| return cannotWrite(a, index, e, diag);
    const parent = try std.fs.path.join(a, &.{ repo.main_root, h.config_dir_name, "worktrees" });
    var rec: Record = .{
        .agent_id = o.agent_id,
        .agent_type = o.agent_type,
        .session_id = o.session_id,
        .path = try join(a, parent, slug),
        .branch = try std.fmt.allocPrint(a, "worktree-{s}", .{slug}),
        .common_dir = repo.common_dir,
        .main_root = repo.main_root,
        .source_root = repo.source_root,
        .subdir = repo.subdir,
        .created_ms = nowMs(io),
    };
    const file = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ index, slug });
    const lock_path = try std.fmt.allocPrint(a, "{s}/{s}.lock", .{ index, slug });
    diag.* = try std.fmt.allocPrint(a, "Failed to create worktree: {s} or its branch exists already.", .{rec.path});
    const lock = takeLock(io, lock_path) catch |e| {
        if (e == error.Busy) return error.AlreadyExists;
        diag.* = try std.fmt.allocPrint(a, "Failed to create worktree: cannot lock {s}", .{lock_path});
        return error.GitFailed;
    };
    errdefer lock.close(io);
    if (occupied(io, file)) return error.AlreadyExists;
    const g: Git = .{ .a = a, .h = h, .dir = try rec.home(a, io), .cancel = cancel };
    if (try taken(g, &rec, slug, diag)) return error.AlreadyExists;
    errdefer Io.Dir.cwd().deleteFile(io, lock_path) catch {};

    // The repository can contain a link that leads somewhere else.
    const facts = try paths.resolve(a, io, parent);
    if (facts.real == null or paths.below(repo.main_root, facts.real.?) == null) {
        diag.* = try std.fmt.allocPrint(a, "Failed to create worktree: {s} leads outside of the repository.", .{parent});
        return error.UnsafeLocation;
    }
    if ((g.commit("HEAD") catch |e| return gitError(a, e, diag)) == null and ((Git{ .a = a, .h = h, .dir = repo.source_root, .cancel = cancel }).commit("HEAD") catch |e| return gitError(a, e, diag)) == null)
        return unsupported(a, diag, "the repository has no commits", error.NoCommits);

    rec.save(a, io, file) catch |e| return cannotWrite(a, file, e, diag);
    var touched = false;
    errdefer undo(a, h, &rec, file, touched);
    Io.Dir.cwd().createDirPath(io, parent) catch |e| return cannotWrite(a, parent, e, diag);

    var w: Worktree = .{ .root = rec.path, .cwd = rec.path, .rec = rec, .file = file, .lock = lock };
    var warnings: std.ArrayList([]const u8) = .empty;
    const wanted = try sparsePaths(a, o.settings.sparse_paths, diag);
    var private: []const u8 = undefined;
    {
        const repo_lock = try repoLock(a, io, index, create_lock_ms, cancel, diag);
        defer repo_lock.close(io);
        const start = try findBase(a, h, g, repo, o.settings, diag);
        rec.base = start.id;
        w.base_ref = start.ref;
        w.differs = start.differs;
        if (wanted.len > 0) {
            const on = g.read(&.{ "config", "--type=bool", "extensions.worktreeConfig" }) catch |e| return gitError(a, e, diag);
            rec.sparse = on != null and std.mem.eql(u8, on.?, "true");
            // Git would switch it on in `.git/config`, which belongs to the user.
            if (!rec.sparse) try warnings.append(a, "worktree.sparsePaths needs extensions.worktreeConfig in the Git configuration of the repository; checking out all files.");
        }
        rec.save(a, io, file) catch |e| return cannotWrite(a, file, e, diag);
        // Another program could have been faster.
        if (try taken(g, &rec, slug, diag)) return error.AlreadyExists;
        touched = true;
        try addTree(a, h, g, &rec, wanted, diag);
        private = try claim(a, h, &rec, diag);
    }
    w.root = try realPath(a, io, rec.path) orelse rec.path;

    try include(a, h, &rec, w.root, cancel, &warnings, null);
    try link(a, h, &rec, w.root, file, o.settings.symlink_directories, &warnings);
    if (cancel.requested()) return error.Canceled;
    if (rec.subdir.len > 0) {
        const dir = try join(a, w.root, rec.subdir);
        const real = try realPath(a, io, dir);
        if (kindOf(io, dir) == .directory and real != null and paths.below(w.root, real.?) != null) w.cwd = dir else w.subdir_missing = true;
    }
    w.has_submodules = util.exists(io, try join(a, w.root, ".gitmodules"));
    // Only in a checkout; next to a bare repository nothing can be added.
    if (g.dir.ptr == rec.main_root.ptr) if (g.run(&.{ "check-ignore", "-q", "--", rec.path }, command_ms)) |r| {
        w.unignored = r.code == 1;
    } else |_| {};
    rec.state = .ready;
    rec.save(a, io, file) catch |e| return cannotWrite(a, file, e, diag);
    w.rec = rec;
    w.warnings = warnings.items;
    return w;
}

fn cannotWrite(a: Allocator, path: []const u8, e: anyerror, diag: *[]const u8) CreateError {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    diag.* = std.fmt.allocPrint(a, "Failed to create worktree: cannot write {s}: {t}", .{ path, e }) catch return error.OutOfMemory;
    return error.GitFailed;
}

/// The directory, its registration or the branch exists. They can belong to
/// QC, the user or another process, so they are neither reused nor reset.
fn taken(g: Git, rec: *const Record, slug: []const u8, diag: *[]const u8) CreateError!bool {
    if (occupied(g.h.io, rec.path)) return true;
    if (occupied(g.h.io, try std.fs.path.join(g.a, &.{ rec.common_dir, "worktrees", slug }))) return true;
    return g.hasRef(try refOf(g.a, rec)) catch |e| gitError(g.a, e, diag);
}

fn refOf(a: Allocator, rec: *const Record) Allocator.Error![]const u8 {
    return std.mem.concat(a, u8, &.{ "refs/heads/", rec.branch });
}

fn sparsePaths(a: Allocator, list: []const []const u8, diag: *[]const u8) CreateError![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*x, raw| x.* = relativePath(raw) orelse {
        diag.* = try std.fmt.allocPrint(a, "Failed to create worktree: Invalid worktree sparsePaths entry {f}: expected a repository-relative path without \".\", \"..\", or empty segments.", .{json.fmtString(raw)});
        return error.GitFailed;
    };
    return out;
}

const Base = struct { id: []const u8, ref: []const u8, differs: bool };

fn findBase(a: Allocator, h: Host, g: Git, repo: Repo, s: Settings, diag: *[]const u8) CreateError!Base {
    const source: Git = .{ .a = a, .h = h, .dir = repo.source_root, .cancel = g.cancel };
    const fail = struct {
        fn fail(x: Git, d: *[]const u8, e: git.Error) CreateError {
            return gitError(x.a, e, d);
        }
    }.fail;
    const head = source.commit("HEAD") catch |e| return fail(g, diag, e);
    var id: ?[]const u8 = null;
    var ref: []const u8 = "HEAD";
    if (s.base_ref == .head) {
        id = head;
    } else if (defaultBranch(g) catch |e| return fail(g, diag, e)) |branch| {
        ref = try std.mem.concat(a, u8, &.{ "origin/", branch });
        const full = try std.mem.concat(a, u8, &.{ "refs/remotes/", ref });
        const fetched = Io.Dir.cwd().statFile(h.io, try join(a, repo.common_dir, "FETCH_HEAD"), .{}) catch null;
        if (fetched == null or nowMs(h.io) - fetched.?.mtime.toMilliseconds() > stale_ms) {
            // What is there already is good enough when this fails.
            _ = g.run(&.{ "fetch", "--no-recurse-submodules", "origin", branch }, fetch_ms) catch |e| switch (e) {
                error.OutOfMemory, error.Canceled => return fail(g, diag, e),
                else => {},
            };
        }
        id = g.commit(full) catch |e| return fail(g, diag, e);
    } else id = (g.commit("HEAD") catch |e| return fail(g, diag, e)) orelse head;
    const start = id orelse {
        diag.* = try std.fmt.allocPrint(a, "Failed to create worktree: cannot resolve {s}.", .{ref});
        return error.GitFailed;
    };
    const same = head != null and std.mem.eql(u8, head.?, start);
    return .{ .id = start, .ref = ref, .differs = !same or try hasChanges(source, h.config_dir_name) };
}

/// Of `origin`; null without any remote branch to start from.
fn defaultBranch(g: Git) git.Error!?[]const u8 {
    if (try g.read(&.{ "symbolic-ref", "--short", "refs/remotes/origin/HEAD" })) |text| if (std.mem.startsWith(u8, text, "origin/")) {
        const name = text["origin/".len..];
        if (name.len > 0 and name[0] != '-' and try g.hasRef(try std.mem.concat(g.a, u8, &.{ "refs/remotes/origin/", name }))) return name;
    };
    for ([_][]const u8{ "main", "master" }) |name| if (try g.hasRef(try std.mem.concat(g.a, u8, &.{ "refs/remotes/origin/", name }))) return name;
    return null;
}

/// Of the parent, apart from worktrees. When in doubt, yes: it is only a note.
fn hasChanges(g: Git, config_dir_name: []const u8) Allocator.Error!bool {
    const o = g.run(&.{ "status", "--porcelain=v1", "-z", "--untracked-files=all" }, command_ms) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else true;
    if (o.code != 0) return true;
    const own = try std.mem.concat(g.a, u8, &.{ config_dir_name, "/worktrees/" });
    var it = std.mem.tokenizeScalar(u8, o.stdout, 0);
    while (it.next()) |x| if (!(std.mem.startsWith(u8, x, "?? ") and std.mem.startsWith(u8, x[3..], own))) return true;
    return false;
}

/// Sets `rec.sparse` also when the worktree takes that over from the checkout
/// of the user: git copies the setting, and leaves files out.
fn addTree(a: Allocator, h: Host, g: Git, rec: *Record, sparse: []const []const u8, diag: *[]const u8) CreateError!void {
    var args: std.ArrayList([]const u8) = .empty;
    // Even where the user has no reflogs: without one nobody can tell whether
    // the agent left commits that no branch has.
    try args.appendSlice(a, &.{ "-c", "core.logAllRefUpdates=true", "worktree", "add", "--no-track" });
    if (rec.sparse) try args.append(a, "--no-checkout");
    try args.appendSlice(a, &.{ "-b", rec.branch, rec.path, rec.base });
    var tries: usize = 0;
    while (true) : (tries += 1) {
        const o = g.run(args.items, add_ms) catch |e| return gitError(a, e, diag);
        if (o.code == 0) break;
        if (tries == max_lock_retries or !isLocked(o.stderr)) return gitFailed(a, o.stderr, diag);
        _ = try discard(a, h, rec);
        try g.cancel.sleep(h.io, lock_step_ms);
    }
    const inside: Git = .{ .a = a, .h = h, .dir = rec.path, .cancel = g.cancel };
    if (!rec.sparse) {
        const on = inside.read(&.{ "config", "--type=bool", "core.sparseCheckout" }) catch |e| return gitError(a, e, diag);
        rec.sparse = on != null and std.mem.eql(u8, on.?, "true");
        return;
    }
    const set = try std.mem.concat(a, []const u8, &.{ &.{ "sparse-checkout", "set", "--cone", "--" }, sparse });
    for ([_][]const []const u8{ set, &.{"checkout"} }) |cmd| {
        const o = inside.run(cmd, add_ms) catch |e| return gitError(a, e, diag);
        if (o.code != 0) return gitFailed(a, o.stderr, diag);
    }
}

/// Writes where the worktree started, and whose it is: QC cleans up old
/// worktrees with such names, but leaves those that have an owner.
fn claim(a: Allocator, h: Host, rec: *const Record, diag: *[]const u8) CreateError![]const u8 {
    const c = (checkoutAt(a, h, rec.path) catch |e| return gitError(a, e, diag)) orelse {
        diag.* = "Failed to create worktree: git does not recognize it.";
        return error.GitFailed;
    };
    const base = try std.mem.concat(a, u8, &.{ rec.base, "\n" });
    for ([_][2][]const u8{ .{ base_name, base }, .{ marker_name, try markerText(a, rec.session_id, platform.pid()) } }) |x| {
        const path = try join(a, c.private, x[0]);
        writeNew(h.io, path, x[1]) catch |e| return cannotWrite(a, path, e, diag);
    }
    return c.private;
}

/// After a failure: the agent has never seen this checkout.
fn undo(a: Allocator, h: Host, rec: *const Record, file: []const u8, touched: bool) void {
    if (touched) {
        var ignored: []const u8 = "";
        const lock = repoLock(a, h.io, util.dirname(file), repo_lock_ms, &never, &ignored) catch return;
        defer lock.close(h.io);
        // Otherwise the record stays, for `sweep`.
        if (!(discard(a, h, rec) catch return)) return;
    }
    Io.Dir.cwd().deleteFile(h.io, file) catch {};
}

/// Removes what `git worktree add` left behind. Only for a checkout that was
/// never given to an agent. True when nothing is left.
fn discard(a: Allocator, h: Host, rec: *const Record) Allocator.Error!bool {
    const g: Git = .{ .a = a, .h = h, .dir = try rec.home(a, h.io) };
    // Twice: git locks a worktree while it creates it.
    _ = g.run(&.{ "worktree", "remove", "--force", "--force", rec.path }, add_ms) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    Io.Dir.cwd().deleteDir(h.io, rec.path) catch {}; // only when it is empty
    if (occupied(h.io, rec.path)) return false;
    return dropBranch(g, rec);
}

/// Deletes the branch unless it moved. True when it is gone.
fn dropBranch(g: Git, rec: *const Record) Allocator.Error!bool {
    const ref = try refOf(g.a, rec);
    if (rec.base.len > 0) _ = g.run(&.{ "update-ref", "-d", ref, rec.base }, command_ms) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    return !(g.hasRef(ref) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else true);
}

// ---- files that git does not bring along ------------------------------------

const IncludedFile = struct {
    path: []const u8,
    size: u64,
    sha256: [64]u8,
};

const FileHash = struct {
    size: u64,
    sha256: [64]u8,
};

fn hashRegularFile(io: Io, path: []const u8) !?FileHash {
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |e| return if (e == error.FileNotFound or e == error.NotDir) null else e;
    if (st.kind != .file) return null;
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [16384]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (n == 0) break;
        hasher.update(buf[0..n]);
        total += n;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return .{ .size = total, .sha256 = std.fmt.bytesToHex(digest, .lower) };
}

/// Copies ignored files that `.worktreeinclude` lists. Failures are only told.
fn include(
    a: Allocator,
    h: Host,
    rec: *const Record,
    root: []const u8,
    cancel: *const Cancel,
    warnings: *std.ArrayList([]const u8),
    copied_out: ?*std.ArrayList(IncludedFile),
) CreateError!void {
    const io = h.io;
    if (!util.exists(io, try join(a, rec.main_root, ".worktreeinclude"))) return;
    const g: Git = .{ .a = a, .h = h, .dir = rec.main_root, .cancel = cancel };
    var lists: [2][]const u8 = undefined;
    for (&lists, [_][]const u8{ "--exclude-standard", "--exclude-from=.worktreeinclude" }) |*list, which| {
        const o = g.run(&.{ "ls-files", "-z", "--others", "--ignored", which }, command_ms) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            else => return warnings.append(a, "The files in .worktreeinclude were not copied: git could not list them."),
        };
        if (o.code != 0) return warnings.append(a, "The files in .worktreeinclude were not copied: git could not list them.");
        list.* = o.stdout;
    }
    var ignored: std.StringHashMapUnmanaged(void) = .empty;
    var it = std.mem.tokenizeScalar(u8, lists[0], 0);
    while (it.next()) |p| try ignored.put(a, p, {});
    const own = try std.mem.concat(a, u8, &.{ h.config_dir_name, "/worktrees/" });
    var wanted: std.ArrayList([]const u8) = .empty;
    it = std.mem.tokenizeScalar(u8, lists[1], 0);
    while (it.next()) |raw| {
        const p = relativePath(raw) orelse continue;
        if (!ignored.contains(raw) or !std.mem.eql(u8, p, raw) or std.ascii.startsWithIgnoreCase(p, own)) continue;
        if (try mayCreate(a, io, root, try join(a, root, p))) try wanted.append(a, p);
    }
    const kept = try ignoredThere(.{ .a = a, .h = h, .dir = root, .cancel = cancel }, wanted.items);
    var files: usize = 0;
    var bytes: u64 = 0;
    for (wanted.items) |p| {
        if (cancel.requested()) return error.Canceled;
        // It would count as a change, and `git add` would take a secret along.
        if (!kept.contains(p)) {
            try warnings.append(a, try std.fmt.allocPrint(a, "{s} was not copied to the worktree: Git does not ignore it there.", .{p}));
            continue;
        }
        const from = try join(a, rec.main_root, p);
        const st = Io.Dir.cwd().statFile(io, from, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file) continue;
        files += 1;
        bytes += st.size;
        if (files > max_included_files or bytes > max_included_bytes) return warnings.append(a, "Too many files match .worktreeinclude; the rest was not copied.");
        const to = try join(a, root, p);
        if (!try mayCreate(a, io, root, to)) continue;
        Io.Dir.cwd().copyFile(from, Io.Dir.cwd(), to, io, .{ .make_path = true, .replace = false }) catch |e| {
            try warnings.append(a, try std.fmt.allocPrint(a, "{s} was not copied to the worktree: {t}", .{ p, e }));
            continue;
        };
        if (copied_out) |out| {
            if (hashRegularFile(io, to) catch null) |fh| {
                try out.append(a, .{ .path = p, .size = fh.size, .sha256 = fh.sha256 });
            }
        }
    }
}

fn isQuoted(path: []const u8) bool {
    for (path) |ch| if (std.ascii.isControl(ch) or ch == '"' or ch == '\\') return true;
    return false;
}

/// Those of `list` that the rules of the worktree ignore. Its commit can have
/// other ignore files than the main checkout. When in doubt, none.
fn ignoredThere(g: Git, list: []const []const u8) error{ OutOfMemory, Canceled }!std.StringHashMapUnmanaged(void) {
    var out: std.StringHashMapUnmanaged(void) = .empty;
    var rest = list;
    while (rest.len > 0) {
        const part = rest[0..@min(rest.len, max_checked_paths)];
        rest = rest[part.len..];
        // `-z` only works with a list on stdin.
        const args = try std.mem.concat(g.a, []const u8, &.{ &.{ "-c", "core.quotePath=false", "check-ignore", "--" }, part });
        const o = g.run(args, command_ms) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            else => continue,
        };
        if (o.code != 0) continue; // 1: none of them
        var it = std.mem.tokenizeScalar(u8, o.stdout, '\n');
        while (it.next()) |p| try out.put(g.a, p, {});
        // Git still quotes these names, so ask for each.
        for (part) |p| if (isQuoted(p)) {
            const one = g.run(&.{ "check-ignore", "-q", "--", p }, command_ms) catch |e| switch (e) {
                error.OutOfMemory, error.Canceled => |x| return x,
                else => continue,
            };
            if (one.code == 0) try out.put(g.a, p, {});
        };
    }
    return out;
}

/// Nothing is there yet, and no link leads out of the worktree.
fn mayCreate(a: Allocator, io: Io, root: []const u8, path: []const u8) Allocator.Error!bool {
    if (occupied(io, path)) return false;
    const facts = try paths.resolve(a, io, util.dirname(path));
    return facts.real != null and paths.below(root, facts.real.?) != null;
}

/// Links directories that are too large to have twice.
fn link(a: Allocator, h: Host, rec: *Record, root: []const u8, file: []const u8, wanted: []const []const u8, warnings: *std.ArrayList([]const u8)) CreateError!void {
    const io = h.io;
    var made: std.ArrayList([]const u8) = .empty;
    for (wanted) |raw| {
        const dir = relativePath(raw) orelse {
            try warnings.append(a, try std.fmt.allocPrint(a, "worktree.symlinkDirectories: \"{s}\" is not a path below the repository.", .{raw}));
            continue;
        };
        const from = try join(a, rec.main_root, dir);
        const kind = kindOf(io, from) orelse continue; // not there, so nothing to share
        const real = try realPath(a, io, from);
        // A link somewhere in the path would have another real path.
        if (kind != .directory or real == null or !paths.same(real.?, from)) {
            try warnings.append(a, try std.fmt.allocPrint(a, "worktree.symlinkDirectories: \"{s}\" is not a real directory.", .{dir}));
            continue;
        }
        const to = try join(a, root, dir);
        if (!try mayCreate(a, io, root, to)) continue;
        // Before it exists: a link that nobody knows would count as a change.
        try made.append(a, dir);
        rec.links = made.items;
        rec.save(a, io, file) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        Io.Dir.cwd().createDirPath(io, util.dirname(to)) catch {};
        Io.Dir.cwd().symLink(io, from, to, .{ .is_directory = true }) catch |e| {
            _ = made.pop();
            rec.links = made.items;
            try warnings.append(a, try std.fmt.allocPrint(a, "worktree.symlinkDirectories: \"{s}\" was not linked: {t}", .{ dir, e }));
        };
    }
}

fn isOwnLink(a: Allocator, io: Io, rec: *const Record, path: []const u8) Allocator.Error!bool {
    for (rec.links) |l| if (std.mem.eql(u8, l, path)) {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().readLink(io, try join(a, rec.path, l), &buf) catch return false;
        return std.mem.eql(u8, buf[0..n], try join(a, rec.main_root, l));
    };
    return false;
}

// ---- inspect ----------------------------------------------------------------

/// Whether an agent left anything in the worktree that would be lost with it.
pub fn inspect(a: Allocator, h: Host, w: *const Worktree) Verdict {
    var why: []const u8 = "";
    const reason = look(a, h, w, &why) catch |e| return .{ .unknown = if (e == error.Unknown) why else @errorName(e) };
    return if (reason) |r| .{ .changed = r } else .unchanged;
}

fn look(a: Allocator, h: Host, w: *const Worktree, why: *[]const u8) (git.Error || error{Unknown})!?Reason {
    const io = h.io;
    const rec = &w.rec;
    const c = try checkoutAt(a, h, rec.path) orelse return unknown(why, "It is not a worktree any more.");
    if (!paths.same(c.common_dir, rec.common_dir)) return unknown(why, "It belongs to another repository.");
    const owner = try ownerOf(a, io, c.private) orelse return unknown(why, "It has no owner.");
    if (!std.mem.eql(u8, owner, rec.session_id)) return unknown(why, "It belongs to another session.");
    if (rec.base.len == 0) return unknown(why, "Where it started is not known.");
    const g: Git = .{ .a = a, .h = h, .dir = c.root };

    const status = try g.run(&.{ "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none" }, command_ms);
    if (status.code != 0) return unknown(why, "git status failed.");
    var it = std.mem.tokenizeScalar(u8, status.stdout, 0);
    while (it.next()) |x| {
        // An ignore rule for a directory does not cover a link to one.
        if (!std.mem.startsWith(u8, x, "?? ") or !try isOwnLink(a, io, rec, x[3..])) return .files;
    }

    const ref = try refOf(a, rec);
    const on = try g.read(&.{ "symbolic-ref", "-q", "HEAD" }) orelse return .other_branch;
    if (!std.mem.eql(u8, on, ref)) return .other_branch;
    for ([_][]const u8{ "HEAD", ref }) |name| {
        const id = try g.commit(name) orelse return unknown(why, "A reference is broken.");
        if (!std.mem.eql(u8, id, rec.base)) return .commits;
    }

    // Commits without a branch would be gone with the worktree.
    const log = util.readFile(a, io, try std.fs.path.join(a, &.{ c.private, "logs", "HEAD" }), 32 << 20) orelse return unknown(why, "It has no reflog.");
    var moves: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    while (lines.next()) |line| : (moves += 1) {
        var ids = std.mem.tokenizeScalar(u8, line, ' ');
        for (0..2) |_| {
            const id = ids.next() orelse return unknown(why, "Its reflog is damaged.");
            if (!std.mem.eql(u8, id, rec.base) and !std.mem.allEqual(u8, id, '0')) return .commits;
        }
    }
    if (moves == 0) return unknown(why, "Its reflog is empty.");

    for ([_][]const u8{ "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "rebase-merge", "rebase-apply", "sequencer", "refs/worktree" }) |name|
        if (occupied(io, try join(a, c.private, name))) return .operation;
    if (occupied(io, try join(a, c.private, "modules"))) return .submodules;

    const files = try g.run(&.{ "ls-files", "-v", "-s", "-z" }, command_ms);
    if (files.code != 0) return unknown(why, "git ls-files failed.");
    it = std.mem.tokenizeScalar(u8, files.stdout, 0);
    while (it.next()) |x| {
        const tab = std.mem.findScalar(u8, x, '\t') orelse return unknown(why, "git ls-files said something unexpected.");
        const path = try join(a, c.root, x[tab + 1 ..]);
        // Flags that hide changes from `git status`: assume-unchanged and
        // skip-worktree. The latter is normal for files that are not there.
        if (std.ascii.isLower(x[0])) return .hidden_files;
        if (x[0] == 'S' and (!rec.sparse or occupied(io, path))) return .hidden_files;
        if (std.mem.startsWith(u8, x[2..], "160000 ") and occupied(io, try join(a, path, ".git"))) return .submodules;
    }

    for (w.writes) |path| {
        if (!occupied(io, path) or paths.below(c.root, path) == null) continue;
        const r = try g.run(&.{ "check-ignore", "-q", "--", path }, command_ms);
        switch (r.code) {
            0 => return .ignored_files,
            1 => {}, // then `git status` would have shown it
            else => return unknown(why, "git check-ignore failed."),
        }
    }

    // Protect nested git repositories with commits or uncommitted work below ignored directories.
    const ign = try g.run(&.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "--no-empty-directory", "-z" }, command_ms);
    if (ign.code != 0) return unknown(why, "git ls-files --ignored failed.");
    var iit = std.mem.tokenizeScalar(u8, ign.stdout, 0);
    while (iit.next()) |entry| {
        if (!std.mem.endsWith(u8, entry, "/")) continue;
        var nested: std.StringArrayHashMapUnmanaged(void) = .empty;
        var found_self = false;
        const ok = try scanNestedRepos(a, h, c.root, entry[0 .. entry.len - 1], &nested, null, &found_self);
        if (!ok) return unknown(why, "Could not inspect ignored directory for nested repositories.");
        if (nested.count() > 0) return .ignored_files;
    }
    return null;
}

fn unknown(why: *[]const u8, text: []const u8) error{Unknown} {
    why.* = text;
    return error.Unknown;
}

// ---- remove -----------------------------------------------------------------

/// Looks again while no other process changes the repository. True only when
/// the directory is gone; `close` still has to follow.
pub fn removeIfUnchanged(a: Allocator, h: Host, w: *Worktree) bool {
    return remove(a, h, w) catch false;
}

fn remove(a: Allocator, h: Host, w: *Worktree) CreateError!bool {
    const io = h.io;
    var ignored: []const u8 = "";
    const lock = try repoLock(a, io, util.dirname(w.file), repo_lock_ms, &never, &ignored);
    defer lock.close(io);
    if (inspect(a, h, w) != .unchanged) return false;
    const g: Git = .{ .a = a, .h = h, .dir = try w.rec.home(a, io) };
    // Git refuses a worktree with files that it does not know.
    var cut: std.ArrayList([]const u8) = .empty;
    for (w.rec.links) |l| if (try isOwnLink(a, io, &w.rec, l)) {
        Io.Dir.cwd().deleteFile(io, try join(a, w.rec.path, l)) catch continue;
        try cut.append(a, l);
    };
    // Without --force: git looks once more.
    _ = g.run(&.{ "worktree", "remove", w.rec.path }, add_ms) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    if (occupied(io, w.rec.path)) {
        for (cut.items) |l| Io.Dir.cwd().symLink(io, try join(a, w.rec.main_root, l), try join(a, w.rec.path, l), .{ .is_directory = true }) catch {};
        return false;
    }
    _ = try dropBranch(g, &w.rec);
    w.rec.state = .removed_clean;
    w.rec.unrecorded = false;
    w.rec.links = &.{};
    w.rec.ended_ms = nowMs(io);
    w.rec.save(a, io, w.file) catch {};
    return true;
}

/// The run is about to write its first file. Until `close` the record says that
/// `writes` is not complete.
pub fn expectWrites(a: Allocator, h: Host, w: *Worktree) void {
    if (w.rec.unrecorded) return;
    w.rec.unrecorded = true;
    w.rec.save(a, h.io, w.file) catch {};
}

/// The run is over: from now on others may use the worktree. It keeps its
/// owner, so that QC does not clean it up.
pub fn close(a: Allocator, h: Host, w: *Worktree) void {
    release(a, h, w) catch {};
    w.lock.close(h.io);
}

fn release(a: Allocator, h: Host, w: *Worktree) !void {
    if (w.rec.state == .removed_clean) return;
    w.rec.ended_ms = nowMs(h.io);
    w.rec.writes = w.writes;
    w.rec.unrecorded = !w.writes_known;
    try w.rec.save(a, h.io, w.file);
    try mark(a, h, &w.rec, 0);
}

/// Changes the process in the owner marker, when it is ours. False when not.
fn setOwner(a: Allocator, h: Host, rec: *const Record, pid: i64) !bool {
    const c = try checkoutAt(a, h, rec.path) orelse return false;
    if (!paths.same(c.common_dir, rec.common_dir)) return false;
    const owner = try ownerOf(a, h.io, c.private) orelse return false;
    if (!std.mem.eql(u8, owner, rec.session_id)) return false;
    try replace(a, h.io, try join(a, c.private, marker_name), try markerText(a, rec.session_id, pid));
    return true;
}

fn mark(a: Allocator, h: Host, rec: *const Record, pid: i64) !void {
    _ = try setOwner(a, h, rec, pid);
}

// ---- reopen -----------------------------------------------------------------

/// What the metadata of an agent says about its worktree.
pub const Meta = struct { path: []const u8, session_id: []const u8 };

/// For an agent that goes on: takes its worktree again, or makes a new one of
/// the same commit at the same path when it was removed without changes.
pub fn reopen(a: Allocator, h: Host, m: Meta, cancel: *const Cancel, diag: *[]const u8) ReopenError!Worktree {
    const io = h.io;
    diag.* = try std.fmt.allocPrint(a, "its worktree {s} no longer exists.", .{m.path});
    const file = try recordFor(a, h, m.path) orelse return error.Gone;
    const stem = file[0 .. file.len - ".json".len];
    const lock = takeLock(io, try std.mem.concat(a, u8, &.{ stem, ".lock" })) catch |e| {
        if (e == error.Failed) return error.GitFailed;
        diag.* = "its worktree is in use by another process.";
        return error.Busy;
    };
    errdefer lock.close(io);
    // It can have changed before the lock was free.
    var rec = try Record.load(a, io, file) orelse return error.Gone;
    if (!std.mem.eql(u8, rec.session_id, m.session_id) or !std.mem.eql(u8, rec.path, m.path)) return error.Gone;
    switch (rec.state) {
        .creating => return error.Gone,
        .ready => {
            const mine = setOwner(a, h, &rec, platform.pid()) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => false,
            };
            if (!mine) return error.Gone;
        },
        .removed_clean => {
            if (occupied(io, rec.path)) return error.Gone;
            const g: Git = .{ .a = a, .h = h, .dir = try rec.home(a, io), .cancel = cancel };
            const parent = util.dirname(rec.path);
            const facts = try paths.resolve(a, io, parent);
            if (facts.real == null or paths.below(rec.main_root, facts.real.?) == null) return error.UnsafeLocation;
            Io.Dir.cwd().createDirPath(io, parent) catch |e| return cannotWrite(a, parent, e, diag);
            const repo_lock = try repoLock(a, io, util.dirname(file), create_lock_ms, cancel, diag);
            defer repo_lock.close(io);
            if (try taken(g, &rec, std.fs.path.basename(rec.path), diag)) return error.AlreadyExists;
            // The files of a sparse checkout are not recorded, so all come back.
            rec.sparse = false;
            rec.state = .creating;
            rec.save(a, io, file) catch |e| return cannotWrite(a, file, e, diag);
            errdefer {
                rec.state = .removed_clean;
                if (discard(a, h, &rec) catch false) rec.save(a, io, file) catch {};
            }
            try addTree(a, h, g, &rec, &.{}, diag);
            _ = try claim(a, h, &rec, diag);
        },
    }
    rec.state = .ready;
    rec.ended_ms = null;
    rec.save(a, io, file) catch |e| return cannotWrite(a, file, e, diag);
    const root = try realPath(a, io, rec.path) orelse return error.Gone;
    const dir = try join(a, root, rec.subdir);
    const inside = rec.subdir.len > 0 and kindOf(io, dir) == .directory;
    return .{
        .root = root,
        .cwd = if (inside) dir else root,
        .subdir_missing = rec.subdir.len > 0 and !inside,
        .has_submodules = util.exists(io, try join(a, root, ".gitmodules")),
        .writes = rec.writes,
        .rec = rec,
        .file = file,
        .lock = lock,
    };
}

/// The repository may have moved, so every index is searched.
fn recordFor(a: Allocator, h: Host, path: []const u8) Allocator.Error!?[]const u8 {
    const root = try join(a, h.data_root, "worktree-index");
    var dir = Io.Dir.cwd().openDir(h.io, root, .{ .iterate = true }) catch return null;
    defer dir.close(h.io);
    var it = dir.iterate();
    while (it.next(h.io) catch null) |e| {
        const file = try std.fmt.allocPrint(a, "{s}/{s}/{s}.json", .{ root, e.name, std.fs.path.basename(path) });
        const rec = try Record.load(a, h.io, file) orelse continue;
        if (std.mem.eql(u8, rec.path, path)) return file;
    }
    return null;
}

// ---- sweep ------------------------------------------------------------------

/// Cleans up after earlier processes in the repository of `cwd`. Goes through
/// the index only, never through directories, and skips what is in use.
pub fn sweep(a: Allocator, h: Host, cwd: []const u8, now_ms: i64) void {
    var ignored: []const u8 = "";
    const repo = findRepo(a, h, cwd, &never, &ignored) catch return;
    const index = indexDir(a, h, repo.common_dir, repo.main_root) catch return;
    var dir = Io.Dir.cwd().openDir(h.io, index, .{ .iterate = true }) catch return;
    defer dir.close(h.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(h.io) catch null) |e| if (std.mem.endsWith(u8, e.name, ".json")) names.append(a, a.dupe(u8, e.name) catch return) catch return;
    for (names.items) |name| {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        sweepOne(arena.allocator(), h, index, name, now_ms) catch {};
    }
}

fn sweepOne(a: Allocator, h: Host, index: []const u8, name: []const u8, now_ms: i64) !void {
    const io = h.io;
    const file = try join(a, index, name);
    const lock_path = try std.mem.concat(a, u8, &.{ file[0 .. file.len - ".json".len], ".lock" });
    const lock = takeLock(io, lock_path) catch return;
    defer lock.close(io);
    const rec = try Record.load(a, io, file) orelse return;
    const age = now_ms - (rec.ended_ms orelse rec.created_ms);
    const there = occupied(io, rec.path);
    switch (rec.state) {
        .removed_clean => if (age <= forget_ms) return,
        .ready => if (!there and age <= forget_ms) return,
        // The process died in the middle.
        .creating => if (!there) {
            var ignored: []const u8 = "";
            const repo_lock = try repoLock(a, io, index, repo_lock_ms, &never, &ignored);
            defer repo_lock.close(io);
            if (rec.base.len > 0 and !try discard(a, h, &rec)) return;
        },
    }
    if (there and rec.state != .removed_clean) {
        if (age <= stale_ms or rec.unrecorded) return;
        var w: Worktree = .{ .root = rec.path, .cwd = rec.path, .writes = rec.writes, .rec = rec, .file = file, .lock = lock };
        _ = removeIfUnchanged(a, h, &w); // its record stays for resuming
        return;
    }
    Io.Dir.cwd().deleteFile(io, file) catch return;
    Io.Dir.cwd().deleteFile(io, lock_path) catch {};
}

// ---- main-session worktree helpers (shared with EnterWorktree/ExitWorktree) --

pub const max_main_slug = 256;

/// Validates a worktree slug per QC `services/worktree/naming.ts`.
/// Returns an error message on failure, or null when valid.
pub fn slugProblem(a: Allocator, slug: []const u8) Allocator.Error!?[]const u8 {
    if (slug.len > max_main_slug) {
        return try std.fmt.allocPrint(a, "Invalid worktree name: must be {d} characters or fewer (got {d})", .{ max_main_slug, slug.len });
    }
    var it = std.mem.splitScalar(u8, slug, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return try std.fmt.allocPrint(a, "Invalid worktree name \"{s}\": must not contain \".\" or \"..\" path segments", .{slug});
        }
        if (seg.len == 0 or !validSlugSegment(seg)) {
            return try std.fmt.allocPrint(a, "Invalid worktree name \"{s}\": each \"/\"-separated segment must be non-empty and contain only letters, digits, dots, underscores, and dashes", .{slug});
        }
    }
    return null;
}

fn validSlugSegment(seg: []const u8) bool {
    for (seg) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-')) return false;
    }
    return true;
}

/// Flattens nested slugs (`user/feature` -> `user+feature`) for branch and dir names.
pub fn flattenSlug(a: Allocator, slug: []const u8) Allocator.Error![]const u8 {
    const out = try a.dupe(u8, slug);
    for (out) |*ch| if (ch.* == '/') {
        ch.* = '+';
    };
    return out;
}

/// Parses a PR/MR reference (`#N`, GitHub PR URL, or GitLab MR URL), matching
/// QC `services/worktree/naming.ts` `parsePRReference`.
pub fn parsePRReference(input: []const u8) ?u64 {
    if (input.len >= 2 and input[0] == '#') {
        return parseAllDigits(input[1..]);
    }
    const after_scheme = blk: {
        if (input.len > 8 and std.ascii.eqlIgnoreCase(input[0..8], "https://")) break :blk input[8..];
        if (input.len > 7 and std.ascii.eqlIgnoreCase(input[0..7], "http://")) break :blk input[7..];
        return null;
    };
    const host_end = std.mem.findScalar(u8, after_scheme, '/') orelse return null;
    if (host_end == 0) return null;
    const raw_path = after_scheme[host_end + 1 ..];
    const query_or_frag = std.mem.findAny(u8, raw_path, "?#") orelse raw_path.len;
    const clean_path = std.mem.trimEnd(u8, raw_path[0..query_or_frag], "/");

    // GitHub: <owner>/<repo>/pull/<N>
    if (parseGithubPullPath(clean_path)) |n| return n;
    // GitLab: <group...>/<repo>/-/merge_requests/<N>
    if (parseGitlabMrPath(clean_path)) |n| return n;
    return null;
}

fn parseAllDigits(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u64, s, 10) catch null;
}

fn parseGithubPullPath(path: []const u8) ?u64 {
    var it = std.mem.splitScalar(u8, path, '/');
    const owner = it.next() orelse return null;
    const repo = it.next() orelse return null;
    const pull = it.next() orelse return null;
    const num = it.next() orelse return null;
    if (it.next() != null) return null;
    if (owner.len == 0 or repo.len == 0 or !std.ascii.eqlIgnoreCase(pull, "pull")) return null;
    return parseAllDigits(num);
}

fn parseGitlabMrPath(path: []const u8) ?u64 {
    // Expect non-empty prefix before "/-/merge_requests/<N>" (case-insensitive).
    const marker = "/-/merge_requests/";
    if (path.len <= marker.len) return null;
    var found: ?usize = null;
    var i: usize = 0;
    while (i + marker.len <= path.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(path[i .. i + marker.len], marker)) {
            found = i;
            break;
        }
    }
    const pos = found orelse return null;
    if (pos == 0) return null;
    return parseAllDigits(path[pos + marker.len ..]);
}

/// Generates a random QC-style slug (`<adj>-<noun>-<4chars>`).
pub fn randomSlug(a: Allocator, io: Io) Allocator.Error![]const u8 {
    const adjs = [_][]const u8{ "swift", "bright", "calm", "keen", "bold" };
    const nouns = [_][]const u8{ "fox", "owl", "elm", "oak", "ray" };
    const alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    const adj = adjs[rnd[0] % adjs.len];
    const noun = nouns[rnd[1] % nouns.len];
    var suffix: [4]u8 = undefined;
    for (&suffix, rnd[2..6]) |*ch, b| ch.* = alphabet[b % alphabet.len];
    return std.fmt.allocPrint(a, "{s}-{s}-{s}", .{ adj, noun, suffix });
}

pub const Lifecycle = enum { owner, attached };

pub const OwnerState = struct {
    owner_session_id: []const u8,
    owner_pid: ?i64 = null,
    owner_claim_id: ?[]const u8 = null,
    original_cwd: ?[]const u8 = null,
};

/// Returns true only when `pid` is provably dead (POSIX `kill(pid, 0)` returns `ESRCH`).
/// Any other error (`EPERM`, invalid/out-of-range PID, etc.) fails closed as not provably dead.
pub fn isPidProvablyDead(pid: i64) bool {
    if (pid <= 0) return false;
    const p: std.c.pid_t = std.math.cast(std.c.pid_t, pid) orelse return false;
    const r = std.c.kill(p, @fromBackingInt(@intCast(0)));
    if (r == 0) return false;
    return std.c.errno(r) == .SRCH;
}

pub fn isPidAlive(pid: i64) bool {
    if (pid <= 0) return false;
    return !isPidProvablyDead(pid);
}

fn mainLockFile(a: Allocator, h: Host, worktree_path: []const u8, cancel: *const Cancel) error{ OutOfMemory, Busy, Canceled, Failed }!Io.File {
    const facts = try paths.resolve(a, h.io, worktree_path);
    const canon = facts.real orelse worktree_path;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(canon, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const dir = try join(a, h.data_root, "worktree-locks");
    _ = Io.Dir.cwd().createDirPathStatus(h.io, dir, .fromMode(0o700)) catch return error.Failed;
    const lock_path = try std.fmt.allocPrint(a, "{s}/{s}.lock", .{ dir, hex[0..16] });
    var left: i64 = repo_lock_ms;
    while (true) : (left -= lock_step_ms) {
        return takeLock(h.io, lock_path) catch |e| {
            if (e == error.Failed) return error.Failed;
            if (left <= 0) return error.Busy;
            try cancel.sleep(h.io, lock_step_ms);
            continue;
        };
    }
}

const OwnerFileRead = union(enum) {
    present: OwnerState,
    missing,
    unavailable,
};

fn readOwnerFileDetailed(a: Allocator, io: Io, path: []const u8) Allocator.Error!OwnerFileRead {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 10)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .missing,
        else => return .unavailable,
    };
    const v = json.parseOrNull(a, text) orelse return .unavailable;
    if (json.int(v, "version") != 1) return .unavailable;
    const id = json.str(v, "ownerSessionId");
    if (id.len == 0) return .unavailable;
    var pid: ?i64 = null;
    if (json.get(v, "ownerPid")) |pv| {
        if (pv != .integer or pv.integer < 0) return .unavailable;
        pid = pv.integer;
    }
    var claim_id: ?[]const u8 = null;
    if (json.get(v, "ownerClaimId")) |cv| {
        if (cv != .string or cv.string.len == 0 or pid == null) return .unavailable;
        claim_id = cv.string;
    }
    const orig = json.str(v, "originalCwd");
    return .{ .present = .{
        .owner_session_id = id,
        .owner_pid = pid,
        .owner_claim_id = claim_id,
        .original_cwd = if (orig.len > 0 and orig[0] == '/') orig else null,
    } };
}

fn readOwnerFile(a: Allocator, io: Io, path: []const u8) Allocator.Error!?OwnerState {
    return switch (try readOwnerFileDetailed(a, io, path)) {
        .present => |st| st,
        .missing, .unavailable => null,
    };
}

/// Entry ownership decision for `EnterWorktree({ name })`, following QC
/// `getWorktreeEntryOwnership` (`services/worktree-owner-state.ts`).
const EntryOwnership = enum { claim, attached, unavailable };

fn entryOwnership(a: Allocator, io: Io, owner_file: []const u8, session_id: []const u8) Allocator.Error!EntryOwnership {
    return switch (try readOwnerFileDetailed(a, io, owner_file)) {
        .unavailable => .unavailable,
        .missing => .claim,
        .present => |st| blk: {
            if (st.owner_pid == null) {
                // Legacy record without PID: only the original session may reclaim.
                break :blk if (std.mem.eql(u8, st.owner_session_id, session_id)) .claim else .attached;
            }
            const pid = st.owner_pid.?;
            if (pid == 0) break :blk .claim;
            if (pid == platform.pid() and std.mem.eql(u8, st.owner_session_id, session_id)) break :blk .claim;
            break :blk if (isPidProvablyDead(pid)) .claim else .attached;
        },
    };
}

fn formatOwnerState(a: Allocator, st: OwnerState) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\n  \"version\": 1,\n  \"ownerSessionId\": {f}", .{json.fmtString(st.owner_session_id)});
    if (st.owner_pid) |p| try out.print(a, ",\n  \"ownerPid\": {d}", .{p});
    if (st.owner_claim_id) |cid| try out.print(a, ",\n  \"ownerClaimId\": {f}", .{json.fmtString(cid)});
    if (st.original_cwd) |oc| try out.print(a, ",\n  \"originalCwd\": {f}", .{json.fmtString(oc)});
    try out.appendSlice(a, "\n}\n");
    return out.items;
}

fn ownerFilePath(a: Allocator, h: Host, worktree_path: []const u8, hook_based: bool) Allocator.Error!?[]const u8 {
    if (checkoutAt(a, h, worktree_path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null) |ck| {
        return try join(a, ck.private, marker_name);
    }
    if (!hook_based) return null;
    const canon = try realPath(a, h.io, worktree_path) orelse return null;
    return try join(a, canon, "." ++ marker_name);
}

fn readMainBase(a: Allocator, io: Io, private_dir: []const u8) Allocator.Error!?[]const u8 {
    const raw = util.readFile(a, io, try join(a, private_dir, base_name), 128) orelse return null;
    const trimmed = util.trimSpace(raw);
    return if (isCommit(trimmed)) trimmed else null;
}

fn readManagedBranch(a: Allocator, io: Io, private_dir: []const u8, expected_branch: ?[]const u8) Allocator.Error!?[]const u8 {
    if (util.readFile(a, io, try join(a, private_dir, branch_file_name), 512)) |raw| {
        const trimmed = util.trimSpace(raw);
        if (trimmed.len > 0 and std.mem.startsWith(u8, trimmed, "worktree-")) return trimmed;
        return null;
    }
    // Compatibility with QC-created or older zoder worktrees that wrote QODER_BASE
    // without QODER_BRANCH: only the managed `worktree-<flat>` name is eligible.
    if (try readMainBase(a, io, private_dir) != null) {
        if (expected_branch) |exp| {
            if (exp.len > 0 and std.mem.startsWith(u8, exp, "worktree-")) return exp;
        }
    }
    return null;
}

/// Reads the recorded base commit (`QODER_BASE`) for a linked worktree, or null when missing/invalid.
pub fn readWorktreeBase(a: Allocator, h: Host, worktree_path: []const u8) Allocator.Error!?[]const u8 {
    const ck = (checkoutAt(a, h, worktree_path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null) orelse return null;
    return readMainBase(a, h.io, ck.private);
}

/// Reads the private git metadata directory (`.git/worktrees/<id>`) for `worktree_path`.
pub fn readWorktreePrivateDir(a: Allocator, h: Host, worktree_path: []const u8) Allocator.Error!?[]const u8 {
    const ck = (checkoutAt(a, h, worktree_path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null) orelse return null;
    return ck.private;
}

/// Appends one JSON-encoded written path to `<private_dir>/QODER_WRITES` so
/// ignored files written by Write/Edit/NotebookEdit stay protected across resume.
pub fn recordMainWrite(a: Allocator, h: Host, private_dir: []const u8, path: []const u8) bool {
    const file_path = join(a, private_dir, writes_file_name) catch return false;
    const line = std.fmt.allocPrint(a, "{f}\n", .{json.fmtString(path)}) catch return false;
    return appendPrivateLine(h.io, file_path, line);
}

/// Records that write tracking overflowed or failed, causing inspection to fail closed.
pub fn recordMainWritesLost(a: Allocator, h: Host, private_dir: []const u8) void {
    const file_path = join(a, private_dir, writes_file_name) catch return;
    _ = appendPrivateLine(h.io, file_path, "{\"lost\":true}\n");
}

fn appendPrivateLine(io: Io, path: []const u8, line: []const u8) bool {
    const file = Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .permissions = .fromMode(0o600) }) catch return false;
    defer file.close(io);
    const flags = std.c.fcntl(file.handle, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return false;
    const O_APPEND: c_int = @bitCast(@as(std.posix.O, .{ .APPEND = true }));
    if (std.c.fcntl(file.handle, std.c.F.SETFL, flags | O_APPEND) < 0) return false;
    file.writeStreamingAll(io, line) catch return false;
    return true;
}

fn saveIncludedBaseline(a: Allocator, io: Io, private_dir: []const u8, files: []const IncludedFile) !void {
    var arr = json.emptyArray(a);
    for (files) |*f| {
        try json.push(&arr, try json.object(a, .{
            .path = f.path,
            .size = @as(i64, @intCast(f.size)),
            .sha256 = @as([]const u8, &f.sha256),
        }));
    }
    const obj = try json.object(a, .{
        .version = 1,
        .files = arr,
    });
    const text = try json.stringifyOpts(a, obj, .{ .sort_keys = false });
    try replace(a, io, try join(a, private_dir, included_file_name), text);
}

const IncludedBaseline = union(enum) {
    ok: std.StringHashMapUnmanaged(FileHash),
    missing,
    invalid,
};

fn loadIncludedBaseline(a: Allocator, io: Io, private_dir: []const u8) Allocator.Error!IncludedBaseline {
    const path = try join(a, private_dir, included_file_name);
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_metadata_bytes)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .missing,
        else => return .invalid,
    };
    const v = json.parseOrNull(a, text) orelse return .invalid;
    if (json.int(v, "version") != 1) return .invalid;
    const arr_v = json.get(v, "files") orelse return .invalid;
    if (arr_v != .array) return .invalid;
    var map: std.StringHashMapUnmanaged(FileHash) = .empty;
    for (arr_v.array.items) |item| {
        if (item != .object) return .invalid;
        const p = json.str(item, "path");
        const sz_v = json.get(item, "size") orelse return .invalid;
        const sha = json.str(item, "sha256");
        if (p.len == 0 or sz_v != .integer or sz_v.integer < 0 or sha.len != 64) return .invalid;
        var hash_buf: [64]u8 = undefined;
        @memcpy(&hash_buf, sha);
        try map.put(a, p, .{ .size = @intCast(sz_v.integer), .sha256 = hash_buf });
    }
    return .{ .ok = map };
}

const BaselineMatch = enum { unchanged, changed, unreadable };

fn fileMatchesBaseline(io: Io, full_path: []const u8, expected: FileHash) BaselineMatch {
    const fh = (hashRegularFile(io, full_path) catch return .unreadable) orelse return .changed;
    if (fh.size != expected.size) return .changed;
    if (!std.mem.eql(u8, &fh.sha256, &expected.sha256)) return .changed;
    return .unchanged;
}

const LoadedWrites = union(enum) {
    ok: []const []const u8,
    lost,
    invalid,
};

fn loadMainWrites(a: Allocator, io: Io, private_dir: []const u8) Allocator.Error!LoadedWrites {
    const path = try join(a, private_dir, writes_file_name);
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_metadata_bytes)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .{ .ok = &.{} },
        else => return .invalid,
    };
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = util.trimSpace(raw);
        if (line.len == 0) continue;
        const v = json.parseOrNull(a, line) orelse return .invalid;
        switch (v) {
            .string => |s| if (s.len > 0) try out.append(a, s),
            .object => {
                if (json.boolean(v, "lost")) return .lost;
                return .invalid;
            },
            else => return .invalid,
        }
    }
    return .{ .ok = out.items };
}

/// True for a standard machine-generated build, dependency, or tool-cache directory name.
/// Applied only to directories that git itself collapsed as ignored.
fn isDisposableBuildDirName(dir_rel: []const u8) bool {
    const name = std.fs.path.basename(dir_rel);
    const exact = [_][]const u8{
        "node_modules",    ".npm",             ".pnpm-store",     ".yarn",
        ".pnp",            "dist",             "build",           ".next",
        ".nuxt",           ".svelte-kit",      ".astro",          ".output",
        ".turbo",          ".vite",            ".parcel-cache",   ".webpack",
        ".angular",        ".expo",            ".docusaurus",     ".rollup.cache",
        ".esbuild",        ".swc",             "storybook-static", "coverage",
        ".nyc_output",     ".zig-cache",       "zig-out",         "target",
        "CMakeFiles",      ".cmake",           ".build",          "DerivedData",
        "Pods",            ".swiftpm",         "__pycache__",     ".pytest_cache",
        ".mypy_cache",     ".ruff_cache",      ".hypothesis",     ".tox",
        ".nox",            ".venv",            "venv",            "htmlcov",
        ".eggs",           ".gradle",          ".dart_tool",      "_build",
        ".elixir_ls",      ".stack-work",      "dist-newstyle",   "elm-stuff",
        "obj",             ".sass-cache",      ".cache",          ".eslintcache",
        ".stylelintcache",
    };
    for (exact) |e| if (std.mem.eql(u8, name, e)) return true;
    return std.mem.endsWith(u8, name, ".egg-info") or std.mem.endsWith(u8, name, ".dSYM");
}

/// True for machine-generated compiled objects or tool cache files (never `.env`, logs,
/// keys, databases, or source/data files). Overridden when written by Write/Edit/NotebookEdit.
fn isDisposableIgnoredFile(rel_path: []const u8) bool {
    const name = std.fs.path.basename(rel_path);
    const exact = [_][]const u8{
        ".DS_Store",       "Thumbs.db",       ".eslintcache",    ".stylelintcache",
        ".pnp.cjs",        ".pnp.loader.mjs", ".coverage",
    };
    for (exact) |e| if (std.mem.eql(u8, name, e)) return true;
    const suffixes = [_][]const u8{
        ".tsbuildinfo", ".pyc",   ".pyo",    ".pyd",
        ".o",           ".obj",   ".a",      ".lo",
        ".la",          ".so",    ".dylib",  ".dll",
        ".pdb",         ".class", ".beam",   ".hi",
        ".dyn_hi",      ".dyn_o", ".d",      ".gcno",
        ".gcda",        ".profraw", ".profdata",
    };
    for (suffixes) |s| if (std.mem.endsWith(u8, name, s)) return true;
    return false;
}

const NestedRepoState = enum { empty, has_work, unknown };

fn nestedRepoHasWork(a: Allocator, h: Host, repo_dir: []const u8) Allocator.Error!NestedRepoState {
    const g: Git = .{ .a = a, .h = h, .dir = repo_dir };
    // Verify `repo_dir` itself is the repository root so a stray empty `.git`
    // directory (e.g. a test fixture) cannot walk up to the enclosing worktree.
    const top_out = g.run(&.{ "rev-parse", "--show-toplevel" }, command_ms) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .unknown;
    if (top_out.code != 0) return .unknown;
    const top_raw = util.trimSpace(top_out.stdout);
    const top_real = (try realPath(a, h.io, top_raw)) orelse return .unknown;
    const dir_real = (try realPath(a, h.io, repo_dir)) orelse return .unknown;
    if (!paths.same(top_real, dir_real)) return .empty;

    // Any commit on HEAD means the nested repository has committed history that would be lost.
    const head_out = g.run(&.{ "rev-parse", "--verify", "--quiet", "HEAD^{commit}" }, command_ms) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .unknown;
    if (head_out.code == 0 and isCommit(util.trimSpace(head_out.stdout))) return .has_work;
    // Also check any local branch/tag ref in case HEAD is unborn or detached.
    const refs_out = g.run(&.{ "for-each-ref", "--count=1", "--format=%(objectname)" }, command_ms) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .unknown;
    if (refs_out.code != 0) return .unknown;
    if (util.trimSpace(refs_out.stdout).len > 0) return .has_work;
    // Also check uncommitted or untracked files inside the nested repo.
    const status = g.run(&.{ "status", "--porcelain=v1", "-z", "--untracked-files=all" }, command_ms) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .unknown;
    if (status.code != 0) return .unknown;
    if (status.stdout.len > 0) return .has_work;
    return .empty;
}

/// Walks real subdirectories below `<root>/<dir_rel>` (never following symlinks)
/// to find nested Git repositories with commits or uncommitted work.
/// Returns false when traversal fails or exceeds safety bounds (fail-closed).
fn scanNestedRepos(
    a: Allocator,
    h: Host,
    root: []const u8,
    dir_rel: []const u8,
    protected: *std.StringArrayHashMapUnmanaged(void),
    nested_prefixes: ?*std.ArrayList([]const u8),
    found_self: *bool,
) Allocator.Error!bool {
    const io = h.io;
    const Item = struct { rel: []const u8, depth: usize };
    var stack: std.ArrayList(Item) = .empty;
    try stack.append(a, .{ .rel = dir_rel, .depth = 0 });
    var visited: usize = 0;

    while (stack.pop()) |cur| {
        if (cur.depth > max_nested_scan_depth or visited >= max_nested_scan_dirs) return false;
        visited += 1;
        const full = try join(a, root, cur.rel);
        const st = Io.Dir.cwd().statFile(io, full, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound, error.NotDir => continue,
            else => return false,
        };
        if (st.kind != .directory) continue;
        var dir = Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch return false;
        defer dir.close(io);
        var has_dot_git = false;
        var subdirs: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (true) {
            const ent = (it.next(io) catch return false) orelse break;
            if (std.mem.eql(u8, ent.name, ".git")) {
                has_dot_git = true;
                continue;
            }
            const is_dir = switch (ent.kind) {
                .directory => true,
                .sym_link => false,
                .unknown => kindOf(io, try join(a, full, ent.name)) == .directory,
                else => false,
            };
            if (is_dir) {
                try subdirs.append(a, try join(a, cur.rel, ent.name));
            }
        }
        if (has_dot_git) {
            switch (try nestedRepoHasWork(a, h, full)) {
                .has_work => {
                    if (std.mem.eql(u8, cur.rel, dir_rel)) found_self.* = true;
                    const label = try std.fmt.allocPrint(a, "{s} (nested git repository)", .{cur.rel});
                    try protected.put(a, label, {});
                    if (nested_prefixes) |np| try np.append(a, try std.mem.concat(a, u8, &.{ cur.rel, "/" }));
                    // Already protecting this entire nested repository; no need to descend into it.
                    continue;
                },
                .unknown => return false,
                .empty => {},
            }
        }
        for (subdirs.items) |sub| {
            try stack.append(a, .{ .rel = sub, .depth = cur.depth + 1 });
        }
    }
    return true;
}

/// Resolves the managed branch created for `worktree_path`, never returning an arbitrary switched-to HEAD branch.
pub fn readWorktreeManagedBranch(a: Allocator, h: Host, worktree_path: []const u8, worktree_name: []const u8) Allocator.Error!?[]const u8 {
    const ck = (checkoutAt(a, h, worktree_path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null) orelse return null;
    const expected: ?[]const u8 = if (worktree_name.len > 0) blk: {
        const flat = try flattenSlug(a, worktree_name);
        break :blk try std.fmt.allocPrint(a, "worktree-{s}", .{flat});
    } else null;
    return readManagedBranch(a, h.io, ck.private, expected);
}

pub const ClaimResult = enum { owned, owned_by_another, unavailable };

/// Claims ownership of a newly created worktree (such as a hook-based worktree),
/// or reclaims when still owned by `session_id`.
pub fn claimMainOwner(a: Allocator, h: Host, worktree_path: []const u8, session_id: []const u8, hook_based: bool, original_cwd: ?[]const u8) Allocator.Error!ClaimResult {
    const lock = mainLockFile(a, h, worktree_path, &never) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .unavailable;
    defer lock.close(h.io);
    const owner_file = try ownerFilePath(a, h, worktree_path, hook_based) orelse return .unavailable;
    const self_pid = platform.pid();
    switch (try readOwnerFileDetailed(a, h.io, owner_file)) {
        .unavailable => return .unavailable,
        .present => |existing| {
            if (!std.mem.eql(u8, existing.owner_session_id, session_id)) return .owned_by_another;
            if (existing.owner_pid) |p| {
                if (p > 0 and p != self_pid and isPidAlive(p)) return .owned_by_another;
            }
            const next: OwnerState = .{
                .owner_session_id = session_id,
                .owner_pid = self_pid,
                .original_cwd = existing.original_cwd orelse original_cwd,
            };
            replace(a, h.io, owner_file, try formatOwnerState(a, next)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .unavailable;
            return .owned;
        },
        .missing => {
            const next: OwnerState = .{
                .owner_session_id = session_id,
                .owner_pid = self_pid,
                .original_cwd = original_cwd,
            };
            writeNew(h.io, owner_file, try formatOwnerState(a, next)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .unavailable;
            return .owned;
        },
    }
}

/// Reclaims ownership on `--resume` ONLY when `qoder-worktree.json` still exists
/// and names `session_id`. A missing owner file (e.g., another session took over
/// and released via `ExitWorktree(keep)`) fails closed as `.unavailable` so resume
/// falls back to `attached` mode, matching QC `restore`.
pub fn reclaimMainOwner(a: Allocator, h: Host, worktree_path: []const u8, session_id: []const u8, hook_based: bool, original_cwd: ?[]const u8) Allocator.Error!ClaimResult {
    const lock = mainLockFile(a, h, worktree_path, &never) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .unavailable;
    defer lock.close(h.io);
    const owner_file = try ownerFilePath(a, h, worktree_path, hook_based) orelse return .unavailable;
    const self_pid = platform.pid();
    switch (try readOwnerFileDetailed(a, h.io, owner_file)) {
        .unavailable, .missing => return .unavailable,
        .present => |existing| {
            if (!std.mem.eql(u8, existing.owner_session_id, session_id)) return .owned_by_another;
            if (existing.owner_pid) |p| {
                if (p > 0 and p != self_pid and isPidAlive(p)) return .owned_by_another;
            }
            const next: OwnerState = .{
                .owner_session_id = session_id,
                .owner_pid = self_pid,
                .original_cwd = existing.original_cwd orelse original_cwd,
            };
            replace(a, h.io, owner_file, try formatOwnerState(a, next)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .unavailable;
            return .owned;
        },
    }
}

/// Restores `qoder-worktree.json` after a failed takeover/resume enter attempt
/// (deleting it if none existed before, or writing `previous` back) only when
/// the file currently belongs to this process and `session_id`.
pub fn rollbackMainOwner(a: Allocator, h: Host, worktree_path: []const u8, session_id: []const u8, previous: ?OwnerState) void {
    const lock = mainLockFile(a, h, worktree_path, &never) catch return;
    defer lock.close(h.io);
    const owner_file = (ownerFilePath(a, h, worktree_path, false) catch return) orelse return;
    const current = (readOwnerFile(a, h.io, owner_file) catch return) orelse return;
    if (!std.mem.eql(u8, current.owner_session_id, session_id)) return;
    if (current.owner_pid != platform.pid()) return;
    if (previous) |prev| {
        const text = formatOwnerState(a, prev) catch return;
        replace(a, h.io, owner_file, text) catch {};
    } else {
        Io.Dir.cwd().deleteFile(h.io, owner_file) catch {};
    }
}

/// Deactivates live PID ownership (`ownerPid: 0`) on process shutdown so the
/// session can resume later while allowing explicit takeover by name.
pub fn deactivateMainOwner(a: Allocator, h: Host, worktree_path: []const u8, session_id: []const u8, hook_based: bool) void {
    const lock = mainLockFile(a, h, worktree_path, &never) catch return;
    defer lock.close(h.io);
    const owner_file = (ownerFilePath(a, h, worktree_path, hook_based) catch return) orelse return;
    const existing = (readOwnerFile(a, h.io, owner_file) catch return) orelse return;
    if (!std.mem.eql(u8, existing.owner_session_id, session_id)) return;
    if (existing.owner_pid) |p| {
        if (p > 0 and p != platform.pid() and isPidAlive(p)) return;
    }
    const next: OwnerState = .{
        .owner_session_id = session_id,
        .owner_pid = 0,
        .original_cwd = existing.original_cwd,
    };
    const text = formatOwnerState(a, next) catch return;
    replace(a, h.io, owner_file, text) catch {};
}

/// Releases ownership by deleting `qoder-worktree.json` when explicitly leaving
/// (`ExitWorktree(keep)`), switching to another worktree, or settling `pendingExit`.
/// Matches QC `releaseWorktreeOwnership` (`services/worktree-owner-state.ts`).
pub fn releaseMainOwner(a: Allocator, h: Host, worktree_path: []const u8, session_id: []const u8, hook_based: bool) void {
    const lock = mainLockFile(a, h, worktree_path, &never) catch return;
    defer lock.close(h.io);
    const owner_file = (ownerFilePath(a, h, worktree_path, hook_based) catch return) orelse return;
    const existing = (readOwnerFile(a, h.io, owner_file) catch return) orelse return;
    if (!std.mem.eql(u8, existing.owner_session_id, session_id)) return;
    if (existing.owner_pid) |p| {
        if (p > 0 and p != platform.pid() and isPidAlive(p)) return;
    }
    Io.Dir.cwd().deleteFile(h.io, owner_file) catch {};
}

/// True when `worktree_path` is a valid linked Git worktree root.
pub fn isLinkedWorktree(a: Allocator, h: Host, worktree_path: []const u8) Allocator.Error!bool {
    const ck = checkoutAt(a, h, worktree_path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
    return ck != null;
}

/// Checks whether `session_id` currently owns `worktree_path`. Fail-closed.
pub fn verifyMainOwner(a: Allocator, h: Host, worktree_path: []const u8, session_id: []const u8, hook_based: bool) Allocator.Error!ClaimResult {
    const owner_file = try ownerFilePath(a, h, worktree_path, hook_based) orelse return .unavailable;
    const existing = switch (try readOwnerFileDetailed(a, h.io, owner_file)) {
        .present => |st| st,
        .missing, .unavailable => return .unavailable,
    };
    if (!std.mem.eql(u8, existing.owner_session_id, session_id)) return .owned_by_another;
    if (existing.owner_pid) |p| {
        if (p > 0 and p != platform.pid() and isPidAlive(p)) return .owned_by_another;
    }
    return .owned;
}

pub const MainCreateOptions = struct {
    slug: []const u8,
    session_id: []const u8,
    /// Stable original working directory of the session.
    original_cwd: []const u8,
    settings: Settings = .{},
    /// Optional GitHub PR / GitLab MR number to fetch as the worktree base commit.
    pr_number: ?u64 = null,
};

pub const MainWorktreeInfo = struct {
    name: []const u8,
    path: []const u8,
    worktree_cwd: []const u8,
    original_cwd: []const u8,
    worktree_branch: ?[]const u8 = null,
    /// Managed branch created for this worktree; only this branch may be deleted on ExitWorktree(remove).
    created_branch: ?[]const u8 = null,
    /// True when creation reused a pre-existing branch already pointing at `original_head_commit`.
    branch_existed: bool = false,
    /// Previous owner metadata before an existing worktree was reclaimed/taken over (for rollback on persist failure).
    previous_owner: ?OwnerState = null,
    /// True when an existing worktree's owner file was written by this call.
    reclaimed_owner: bool = false,
    original_branch: ?[]const u8 = null,
    original_head_commit: ?[]const u8 = null,
    /// Private git metadata directory (`.git/worktrees/<id>`) for persisting session write logs.
    private_dir: ?[]const u8 = null,
    lifecycle: Lifecycle = .owner,
    created: bool = false,
    entered_existing: bool = false,
    hook_based: bool = false,
    warnings: []const []const u8 = &.{},
};

fn addMainTree(a: Allocator, h: Host, g: Git, rec: *Record, sparse: []const []const u8, branch_existed: bool, diag: *[]const u8) CreateError!void {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ "-c", "core.logAllRefUpdates=true", "worktree", "add", "--no-track" });
    if (rec.sparse) try args.append(a, "--no-checkout");
    try args.appendSlice(a, &.{ if (branch_existed) "-B" else "-b", rec.branch, rec.path, rec.base });
    var tries: usize = 0;
    while (true) : (tries += 1) {
        const o = g.run(args.items, add_ms) catch |e| return gitError(a, e, diag);
        if (o.code == 0) break;
        if (tries == max_lock_retries or !isLocked(o.stderr)) return gitFailed(a, o.stderr, diag);
        _ = try discardMain(a, h, rec, branch_existed);
        try g.cancel.sleep(h.io, lock_step_ms);
    }
    const inside: Git = .{ .a = a, .h = h, .dir = rec.path, .cancel = g.cancel };
    if (!rec.sparse) {
        const on = inside.read(&.{ "config", "--type=bool", "core.sparseCheckout" }) catch |e| return gitError(a, e, diag);
        rec.sparse = on != null and std.mem.eql(u8, on.?, "true");
        return;
    }
    const set = try std.mem.concat(a, []const u8, &.{ &.{ "sparse-checkout", "set", "--cone", "--" }, sparse });
    for ([_][]const []const u8{ set, &.{"checkout"} }) |cmd| {
        const o = inside.run(cmd, add_ms) catch |e| return gitError(a, e, diag);
        if (o.code != 0) return gitFailed(a, o.stderr, diag);
    }
}

/// Removes a half-created main worktree on failure; never deletes a pre-existing branch.
fn discardMain(a: Allocator, h: Host, rec: *const Record, branch_existed: bool) Allocator.Error!bool {
    const g: Git = .{ .a = a, .h = h, .dir = try rec.home(a, h.io) };
    _ = g.run(&.{ "worktree", "remove", "--force", "--force", rec.path }, add_ms) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    Io.Dir.cwd().deleteDir(h.io, rec.path) catch {};
    if (occupied(h.io, rec.path)) return false;
    if (branch_existed) return true;
    return dropBranch(g, rec);
}

/// Creates (or resumes/takes over) a main-session git worktree.
pub fn createMain(a: Allocator, h: Host, o: MainCreateOptions, cancel: *const Cancel, diag: *[]const u8) CreateError!MainWorktreeInfo {
    const io = h.io;
    diag.* = "Failed to create worktree.";
    const repo = findRepo(a, h, o.original_cwd, cancel, diag) catch |e| switch (e) {
        error.NotARepository => {
            diag.* = try std.fmt.allocPrint(a, "Cannot create a worktree: \"{s}\" is not inside a Git repository.", .{o.original_cwd});
            return e;
        },
        else => return e,
    };
    const flat = try flattenSlug(a, o.slug);
    const parent = try std.fs.path.join(a, &.{ repo.main_root, h.config_dir_name, "worktrees" });
    const facts = try paths.resolve(a, io, parent);
    if (facts.real == null or paths.below(repo.main_root, facts.real.?) == null) {
        diag.* = try std.fmt.allocPrint(a, "Failed to create worktree: {s} leads outside of the repository.", .{parent});
        return error.UnsafeLocation;
    }
    const wt_path = try join(a, parent, flat);
    const branch = try std.fmt.allocPrint(a, "worktree-{s}", .{flat});
    const index = try indexDir(a, h, repo.common_dir, repo.main_root);
    _ = Io.Dir.cwd().createDirPathStatus(io, index, .fromMode(0o700)) catch |e| return cannotWrite(a, index, e, diag);

    const wt_lock = mainLockFile(a, h, wt_path, cancel) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        error.Busy => {
            diag.* = try std.fmt.allocPrint(a, "Worktree at {s} is busy.", .{wt_path});
            return error.Busy;
        },
        error.Failed => {
            diag.* = try std.fmt.allocPrint(a, "Failed to lock worktree {s}.", .{wt_path});
            return error.GitFailed;
        },
    };
    defer wt_lock.close(io);

    const g_src: Git = .{ .a = a, .h = h, .dir = repo.source_root, .cancel = cancel };
    const orig_branch = g_src.read(&.{ "symbolic-ref", "--short", "HEAD" }) catch null;

    // Resume or take over an already-existing worktree at `.qoder/worktrees/<flat>`.
    if (occupied(io, wt_path)) {
        const ck = (checkoutAt(a, h, wt_path) catch |e| return gitError(a, e, diag)) orelse {
            diag.* = try std.fmt.allocPrint(a, "Worktree path {s} already exists and is not a Git worktree.", .{wt_path});
            return error.AlreadyExists;
        };
        if (!paths.same(ck.common_dir, repo.common_dir)) {
            diag.* = try std.fmt.allocPrint(a, "Worktree at {s} belongs to a different Git repository.", .{wt_path});
            return error.AlreadyExists;
        }
        const owner_file = try join(a, ck.private, marker_name);
        const owner_before = try readOwnerFileDetailed(a, io, owner_file);
        const ownership = try entryOwnership(a, io, owner_file, o.session_id);
        // Validate worktree subdirectory BEFORE mutating owner metadata so a failed
        // entry never leaves the worktree pinned to this process's live PID.
        const wt_cwd = try resolveWorktreeSubdir(a, io, ck.root, repo.subdir, diag);
        var lifecycle: Lifecycle = .attached;
        var prev_owner: ?OwnerState = null;
        var reclaimed = false;
        switch (ownership) {
            .unavailable => {
                diag.* = "Cannot verify worktree ownership; existing checkout left unchanged.";
                return error.GitFailed;
            },
            .attached => {
                // Owner may still be alive or lacks a PID to prove exit: attach only, never take over.
                lifecycle = .attached;
            },
            .claim => {
                const same_sess_orig: ?[]const u8 = switch (owner_before) {
                    .present => |st| blk: {
                        prev_owner = st;
                        break :blk if (std.mem.eql(u8, st.owner_session_id, o.session_id)) st.original_cwd else null;
                    },
                    else => null,
                };
                const next: OwnerState = .{
                    .owner_session_id = o.session_id,
                    .owner_pid = platform.pid(),
                    .original_cwd = same_sess_orig orelse o.original_cwd,
                };
                replace(a, io, owner_file, try formatOwnerState(a, next)) catch |e| return cannotWrite(a, owner_file, e, diag);
                lifecycle = .owner;
                reclaimed = true;
            },
        }
        const g_wt: Git = .{ .a = a, .h = h, .dir = ck.root, .cancel = cancel };
        const wt_branch = g_wt.read(&.{ "symbolic-ref", "--short", "HEAD" }) catch null;
        // Never fabricate a baseline from HEAD when QODER_BASE is missing.
        const base_sha = try readMainBase(a, io, ck.private);
        const managed_branch = if (lifecycle == .owner) try readManagedBranch(a, io, ck.private, branch) else null;
        return .{
            .name = o.slug,
            .path = ck.root,
            .worktree_cwd = wt_cwd,
            .original_cwd = o.original_cwd,
            .worktree_branch = wt_branch,
            .created_branch = managed_branch,
            .previous_owner = prev_owner,
            .reclaimed_owner = reclaimed,
            .original_branch = orig_branch,
            .original_head_commit = base_sha,
            .private_dir = ck.private,
            .lifecycle = lifecycle,
            .created = false,
            .entered_existing = false,
        };
    }

    var rec: Record = .{
        .agent_id = "",
        .agent_type = "main",
        .session_id = o.session_id,
        .path = wt_path,
        .branch = branch,
        .common_dir = repo.common_dir,
        .main_root = repo.main_root,
        .source_root = repo.source_root,
        .subdir = repo.subdir,
        .created_ms = nowMs(io),
    };
    const g: Git = .{ .a = a, .h = h, .dir = try rec.home(a, io), .cancel = cancel };
    if ((g.commit("HEAD") catch |e| return gitError(a, e, diag)) == null and (g_src.commit("HEAD") catch |e| return gitError(a, e, diag)) == null) {
        diag.* = "Cannot create a worktree: the repository has no commits.";
        return error.NoCommits;
    }
    const wt_reg_dir = try std.fs.path.join(a, &.{ rec.common_dir, "worktrees", flat });
    if (occupied(io, wt_reg_dir)) {
        diag.* = try std.fmt.allocPrint(a, "Failed to create worktree: registration for {s} already exists.", .{wt_path});
        return error.AlreadyExists;
    }

    Io.Dir.cwd().createDirPath(io, parent) catch |e| return cannotWrite(a, parent, e, diag);
    var warnings: std.ArrayList([]const u8) = .empty;
    const wanted = try sparsePaths(a, o.settings.sparse_paths, diag);
    var touched = false;
    var branch_existed = false;
    var wt_private: []const u8 = "";
    errdefer if (touched) {
        _ = discardMain(a, h, &rec, branch_existed) catch {};
    };
    {
        const rlock = try repoLock(a, io, index, create_lock_ms, cancel, diag);
        defer rlock.close(io);
        const start = if (o.pr_number) |pr|
            if (pr > 0)
                Base{ .id = try fetchReviewHead(a, h, g, pr, diag), .ref = "FETCH_HEAD", .differs = true }
            else
                try findBase(a, h, g, repo, o.settings, diag)
        else
            try findBase(a, h, g, repo, o.settings, diag);
        rec.base = start.id;
        if (wanted.len > 0) {
            const on = g.read(&.{ "config", "--type=bool", "extensions.worktreeConfig" }) catch |e| return gitError(a, e, diag);
            rec.sparse = on != null and std.mem.eql(u8, on.?, "true");
            if (!rec.sparse) try warnings.append(a, "worktree.sparsePaths needs extensions.worktreeConfig in the Git configuration of the repository; checking out all files.");
        }
        if (occupied(io, rec.path) or occupied(io, wt_reg_dir)) {
            diag.* = try std.fmt.allocPrint(a, "Failed to create worktree: {s} already exists.", .{wt_path});
            return error.AlreadyExists;
        }
        const ref = try refOf(a, &rec);
        branch_existed = g.hasRef(ref) catch |e| return gitError(a, e, diag);
        if (branch_existed) {
            // Reusing a leftover branch is safe only when it points at the exact base commit.
            const existing_sha = g.commit(ref) catch |e| return gitError(a, e, diag);
            if (existing_sha == null or !std.mem.eql(u8, existing_sha.?, rec.base)) {
                diag.* = try std.fmt.allocPrint(a, "Refusing to reset existing worktree branch \"{s}\" from {s} to {s}; remove or rename the branch after preserving its commits.", .{ branch, existing_sha orelse "unknown", rec.base });
                return error.AlreadyExists;
            }
        }
        touched = true;
        try addMainTree(a, h, g, &rec, wanted, branch_existed, diag);
        const ck = (checkoutAt(a, h, rec.path) catch |e| return gitError(a, e, diag)) orelse {
            diag.* = "Failed to create worktree: git does not recognize it.";
            return error.GitFailed;
        };
        wt_private = ck.private;
        const base_line = try std.mem.concat(a, u8, &.{ rec.base, "\n" });
        // Only record a managed branch when this session created it. Writing an
        // empty QODER_BRANCH for a reused pre-existing branch marks "none" so
        // readManagedBranch does not fall back to `worktree-<flat>` on resume.
        const branch_line: []const u8 = if (branch_existed) "" else try std.mem.concat(a, u8, &.{ branch, "\n" });
        const owner_json = try formatOwnerState(a, .{ .owner_session_id = o.session_id, .owner_pid = platform.pid(), .original_cwd = o.original_cwd });
        for ([_][2][]const u8{ .{ base_name, base_line }, .{ branch_file_name, branch_line }, .{ marker_name, owner_json } }) |x| {
            const p = try join(a, ck.private, x[0]);
            writeNew(io, p, x[1]) catch |e| return cannotWrite(a, p, e, diag);
        }
    }
    const wt_root = try realPath(a, io, rec.path) orelse rec.path;
    var included_files: std.ArrayList(IncludedFile) = .empty;
    try include(a, h, &rec, wt_root, cancel, &warnings, &included_files);
    saveIncludedBaseline(a, io, wt_private, included_files.items) catch |e| return cannotWrite(a, try join(a, wt_private, included_file_name), e, diag);
    try linkMainDirs(a, h, &rec, wt_root, o.settings.symlink_directories, &warnings);
    if (cancel.requested()) return error.Canceled;
    const wt_cwd = try resolveWorktreeSubdir(a, io, wt_root, repo.subdir, diag);
    return .{
        .name = o.slug,
        .path = wt_root,
        .worktree_cwd = wt_cwd,
        .original_cwd = o.original_cwd,
        .worktree_branch = branch,
        .created_branch = if (branch_existed) null else branch,
        .branch_existed = branch_existed,
        .original_branch = orig_branch,
        .original_head_commit = rec.base,
        .private_dir = wt_private,
        .lifecycle = .owner,
        .created = true,
        .entered_existing = false,
        .warnings = warnings.items,
    };
}

fn fetchReviewHead(a: Allocator, h: Host, g: Git, pr_number: u64, diag: *[]const u8) CreateError![]const u8 {
    const ReviewProvider = enum { github, gitlab, other };
    const provider: ReviewProvider = blk: {
        const remote = g.read(&.{ "remote", "get-url", "origin" }) catch |e| return gitError(a, e, diag);
        const raw = remote orelse break :blk .other;
        const lower = try std.ascii.allocLowerString(a, util.trimSpace(raw));
        if (std.mem.find(u8, lower, "gitlab") != null) break :blk .gitlab;
        if (std.mem.find(u8, lower, "github") != null) break :blk .github;
        break :blk .other;
    };
    const gh_ref = try std.fmt.allocPrint(a, "pull/{d}/head", .{pr_number});
    const gl_ref = try std.fmt.allocPrint(a, "merge-requests/{d}/head", .{pr_number});
    const refs: []const []const u8 = switch (provider) {
        .github => &.{gh_ref},
        .gitlab => &.{gl_ref},
        .other => &.{ gh_ref, gl_ref },
    };
    const uuid = id_gen.newUuid(h.io);
    const temp_ref = try std.fmt.allocPrint(a, "refs/qoder/worktree-fetch/{s}", .{&uuid});
    defer {
        const clean_git: Git = .{ .a = a, .h = h, .dir = g.dir, .cancel = &never };
        _ = clean_git.run(&.{ "update-ref", "-d", temp_ref }, command_ms) catch {};
    }
    var first_err: []const u8 = "";
    for (refs) |review_ref| {
        const refspec = try std.fmt.allocPrint(a, "{s}:{s}", .{ review_ref, temp_ref });
        const o = g.run(&.{ "fetch", "origin", refspec }, review_fetch_ms) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => return gitError(a, e, diag),
            else => {
                if (first_err.len == 0) first_err = "fetch failed or timed out";
                continue;
            },
        };
        if (o.code != 0) {
            if (first_err.len == 0) first_err = util.trimSpace(o.stderr);
            continue;
        }
        const sha = (g.commit(temp_ref) catch |e| return gitError(a, e, diag)) orelse {
            diag.* = try std.fmt.allocPrint(a, "Failed to resolve the fetched commit for PR/MR #{d}.", .{pr_number});
            return error.GitFailed;
        };
        return sha;
    }
    const reason = if (first_err.len > 0)
        util.cutUtf8(first_err, max_error_bytes)
    else
        "it may not exist, the fetch may have timed out, or the repository may not have a remote named \"origin\"";
    diag.* = try std.fmt.allocPrint(a, "Failed to fetch PR/MR #{d}: {s}", .{ pr_number, reason });
    return error.GitFailed;
}

fn linkMainDirs(a: Allocator, h: Host, rec: *const Record, root: []const u8, wanted: []const []const u8, warnings: *std.ArrayList([]const u8)) CreateError!void {
    const io = h.io;
    for (wanted) |raw| {
        const dir = relativePath(raw) orelse {
            try warnings.append(a, try std.fmt.allocPrint(a, "worktree.symlinkDirectories: \"{s}\" is not a path below the repository.", .{raw}));
            continue;
        };
        const from = try join(a, rec.main_root, dir);
        const kind = kindOf(io, from) orelse continue;
        const real = try realPath(a, io, from);
        if (kind != .directory or real == null or !paths.same(real.?, from)) {
            try warnings.append(a, try std.fmt.allocPrint(a, "worktree.symlinkDirectories: \"{s}\" is not a real directory.", .{dir}));
            continue;
        }
        const to = try join(a, root, dir);
        if (!try mayCreate(a, io, root, to)) continue;
        Io.Dir.cwd().createDirPath(io, util.dirname(to)) catch {};
        Io.Dir.cwd().symLink(io, from, to, .{ .is_directory = true }) catch |e| {
            try warnings.append(a, try std.fmt.allocPrint(a, "worktree.symlinkDirectories: \"{s}\" was not linked: {t}", .{ dir, e }));
        };
    }
}

fn resolveWorktreeSubdir(a: Allocator, io: Io, wt_root: []const u8, subdir: []const u8, diag: *[]const u8) CreateError![]const u8 {
    if (subdir.len == 0) return wt_root;
    const candidate = try join(a, wt_root, subdir);
    if (kindOf(io, candidate) != .directory) {
        diag.* = try std.fmt.allocPrint(a, "Cannot prepare worktree: {s} does not exist as a directory.", .{candidate});
        return error.UnsafeLocation;
    }
    const canon = try realPath(a, io, candidate) orelse {
        diag.* = try std.fmt.allocPrint(a, "Cannot prepare worktree: {s} does not exist as a directory.", .{candidate});
        return error.UnsafeLocation;
    };
    if (paths.below(wt_root, canon) == null) {
        diag.* = try std.fmt.allocPrint(a, "Cannot prepare worktree: {s} resolves outside the worktree.", .{candidate});
        return error.UnsafeLocation;
    }
    return canon;
}

pub const MainAttachOptions = struct {
    target_path: []const u8,
    current_cwd: []const u8,
    original_cwd: []const u8,
    session_id: []const u8,
    active_worktree_path: ?[]const u8 = null,
};

const RegisteredEntry = struct {
    path: []const u8,
    locked: bool = false,
    prunable: bool = false,
};

fn listRegisteredEntries(a: Allocator, h: Host, dir: []const u8, cancel: *const Cancel) Allocator.Error![]const RegisteredEntry {
    const g: Git = .{ .a = a, .h = h, .dir = dir, .cancel = cancel };
    const o = g.run(&.{ "worktree", "list", "--porcelain" }, command_ms) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else &.{};
    if (o.code != 0) return &.{};
    var out: std.ArrayList(RegisteredEntry) = .empty;
    var cur: ?RegisteredEntry = null;
    var lines = std.mem.splitScalar(u8, o.stdout, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len == 0) {
            if (cur) |e| try out.append(a, e);
            cur = null;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "worktree ")) {
            if (cur) |e| try out.append(a, e);
            const raw = trimmed["worktree ".len..];
            const real = if (raw.len > 0) (try realPath(a, h.io, raw) orelse raw) else raw;
            cur = .{ .path = real };
        } else if (cur) |*e| {
            if (std.mem.eql(u8, trimmed, "locked") or std.mem.startsWith(u8, trimmed, "locked ")) {
                e.locked = true;
            } else if (std.mem.eql(u8, trimmed, "prunable") or std.mem.startsWith(u8, trimmed, "prunable ")) {
                e.prunable = true;
            }
        }
    }
    if (cur) |e| try out.append(a, e);
    return out.items;
}

fn findRegisteredEntry(a: Allocator, h: Host, repo_dir: []const u8, wt_root: []const u8, cancel: *const Cancel) Allocator.Error!?RegisteredEntry {
    for (try listRegisteredEntries(a, h, repo_dir, cancel)) |e| {
        if (paths.same(e.path, wt_root)) return e;
    }
    return null;
}

/// Validates and attaches to an existing registered linked Git worktree.
/// Rules match QC `resolveExistingWorktreeForSession` (`services/worktreeService.ts`):
/// - First entry accepts registered linked worktrees of the current repo or a repo nested under `original_cwd`.
/// - Switching while already in a worktree is restricted to managed worktrees under `<repo>/<config_dir>/worktrees`.
/// - Refuses prunable, locked, other-session-owned, or unreadable-owner worktrees.
pub fn attachMain(a: Allocator, h: Host, o: MainAttachOptions, cancel: *const Cancel, diag: *[]const u8) CreateError!MainWorktreeInfo {
    const io = h.io;
    diag.* = "Failed to enter worktree.";
    const resolved = try std.fs.path.resolve(a, &.{ o.current_cwd, o.target_path });
    const target_real = try realPath(a, io, resolved) orelse {
        diag.* = try std.fmt.allocPrint(a, "Worktree path does not exist: {s}", .{o.target_path});
        return error.GitFailed;
    };
    if (kindOf(io, target_real) != .directory) {
        diag.* = try std.fmt.allocPrint(a, "Worktree path is not a directory: {s}", .{o.target_path});
        return error.GitFailed;
    }
    const curr_real = try realPath(a, io, o.current_cwd) orelse o.current_cwd;
    if (paths.same(target_real, curr_real)) {
        diag.* = try std.fmt.allocPrint(a, "Cannot enter worktree: {s} is the current working directory.", .{o.target_path});
        return error.GitFailed;
    }

    var orig_ignored: []const u8 = "";
    const orig_repo: ?Repo = findRepo(a, h, o.original_cwd, cancel, &orig_ignored) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => null,
    };

    const g_target: Git = .{ .a = a, .h = h, .dir = target_real, .cancel = cancel };
    const text = (g_target.read(&.{ "rev-parse", "--show-toplevel", "--git-common-dir", "--git-dir" }) catch |e| return gitError(a, e, diag)) orelse {
        if (orig_repo == null) {
            diag.* = "Cannot enter a worktree: the current project is not inside a Git repository.";
            return error.NotARepository;
        }
        diag.* = try std.fmt.allocPrint(a, "Path \"{s}\" is not a registered Git worktree.", .{o.target_path});
        return error.GitFailed;
    };
    var it = std.mem.splitScalar(u8, text, '\n');
    var real_parts: [3][]const u8 = undefined;
    for (&real_parts) |*r| {
        const part = it.next() orelse {
            diag.* = try std.fmt.allocPrint(a, "Path \"{s}\" is not a registered Git worktree.", .{o.target_path});
            return error.GitFailed;
        };
        r.* = try realPath(a, io, try std.fs.path.resolve(a, &.{ target_real, part })) orelse {
            diag.* = try std.fmt.allocPrint(a, "Path \"{s}\" is not a registered Git worktree.", .{o.target_path});
            return error.GitFailed;
        };
    }
    const wt_root, const common_dir, const private_dir = real_parts;
    if (paths.same(common_dir, private_dir) and paths.same(target_real, wt_root)) {
        diag.* = try std.fmt.allocPrint(a, "Cannot enter the main checkout as a worktree: {s}. Use ExitWorktree to return to the main checkout.", .{wt_root});
        return error.GitFailed;
    }
    var target_ignored: []const u8 = "";
    const target_repo = findRepo(a, h, wt_root, cancel, &target_ignored) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => {
            diag.* = try std.fmt.allocPrint(a, "Path \"{s}\" is not a registered Git worktree.", .{o.target_path});
            return error.GitFailed;
        },
    };
    const orig_real = try realPath(a, io, o.original_cwd) orelse o.original_cwd;
    var same_as_orig = false;
    if (o.active_worktree_path) |active| {
        if (paths.same(active, target_real)) {
            diag.* = try std.fmt.allocPrint(a, "Already in worktree at {s}.", .{wt_root});
            return error.AlreadyExists;
        }
        var curr_ignored: []const u8 = "";
        const curr_repo: ?Repo = findRepo(a, h, curr_real, cancel, &curr_ignored) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            else => null,
        };
        const same_curr = curr_repo != null and paths.same(curr_repo.?.common_dir, common_dir);
        const managed_root = try std.fs.path.join(a, &.{ target_repo.main_root, h.config_dir_name, "worktrees" });
        const managed_real = try realPath(a, io, managed_root) orelse managed_root;
        const in_managed = paths.below(target_repo.main_root, managed_real) != null and paths.below(managed_real, wt_root) != null;
        if (!same_curr or !in_managed) {
            diag.* = try std.fmt.allocPrint(a, "Cannot enter worktree: {s} is not a Qoder-managed worktree of the current repository.", .{o.target_path});
            return error.GitFailed;
        }
        same_as_orig = orig_repo != null and paths.same(orig_repo.?.common_dir, common_dir);
    } else {
        same_as_orig = orig_repo != null and paths.same(orig_repo.?.common_dir, common_dir);
        const nested_repo = paths.below(orig_real, target_repo.main_root) != null;
        if (!same_as_orig and !nested_repo) {
            diag.* = try std.fmt.allocPrint(a, "Cannot enter worktree: {s} belongs to a repository outside {s}.", .{ o.target_path, orig_real });
            return error.GitFailed;
        }
    }

    // Verify the exact path (root, not a subdirectory or main checkout) is registered in `git worktree list`, not prunable, and not locked.
    const repo_home = if (util.exists(io, try join(a, target_repo.main_root, ".git"))) target_repo.main_root else common_dir;
    if (paths.same(common_dir, private_dir) or !paths.same(target_real, wt_root)) {
        diag.* = try std.fmt.allocPrint(a, "Cannot enter worktree: {s} is not registered by git. Run \"git -C {s} worktree list\" to inspect registered worktrees.", .{ o.target_path, target_repo.main_root });
        return error.GitFailed;
    }
    const reg = try findRegisteredEntry(a, h, repo_home, target_real, cancel) orelse {
        diag.* = try std.fmt.allocPrint(a, "Cannot enter worktree: {s} is not registered by git. Run \"git -C {s} worktree list\" to inspect registered worktrees.", .{ o.target_path, target_repo.main_root });
        return error.GitFailed;
    };
    if (reg.prunable) {
        diag.* = try std.fmt.allocPrint(a, "Cannot enter worktree: {s} is marked prunable by git.", .{o.target_path});
        return error.GitFailed;
    }
    if (reg.locked or occupied(io, try join(a, private_dir, "locked"))) {
        diag.* = try std.fmt.allocPrint(a, "Cannot enter locked worktree at {s}.", .{wt_root});
        return error.Busy;
    }

    // Fail closed on corrupt owner metadata; refuse if owned by another session (matching QC).
    switch (try readOwnerFileDetailed(a, io, try join(a, private_dir, marker_name))) {
        .unavailable => {
            diag.* = "Cannot verify worktree ownership; runtime state was left unchanged.";
            return error.GitFailed;
        },
        .present => |st| {
            if (!std.mem.eql(u8, st.owner_session_id, o.session_id)) {
                diag.* = try std.fmt.allocPrint(a, "Cannot enter worktree: {s} is owned by another active Qoder session.", .{o.target_path});
                return error.Busy;
            }
        },
        .missing => {},
    }

    const wt_cwd = if (same_as_orig and orig_repo != null)
        try resolveWorktreeSubdir(a, io, wt_root, orig_repo.?.subdir, diag)
    else
        wt_root;

    const orig_branch = if (orig_repo) |r|
        ((Git{ .a = a, .h = h, .dir = r.source_root, .cancel = cancel }).read(&.{ "symbolic-ref", "--short", "HEAD" }) catch null)
    else
        null;
    const wt_branch = g_target.read(&.{ "symbolic-ref", "--short", "HEAD" }) catch null;
    const head_commit = g_target.commit("HEAD") catch null;
    return .{
        .name = std.fs.path.basename(wt_root),
        .path = wt_root,
        .worktree_cwd = wt_cwd,
        .original_cwd = o.original_cwd,
        .worktree_branch = wt_branch,
        .created_branch = null,
        .original_branch = orig_branch,
        .original_head_commit = head_commit,
        .private_dir = private_dir,
        .lifecycle = .attached,
        .created = false,
        .entered_existing = true,
    };
}

fn isRegisteredWorktree(a: Allocator, h: Host, repo_dir: []const u8, wt_root: []const u8, cancel: *const Cancel) Allocator.Error!bool {
    return (try findRegisteredEntry(a, h, repo_dir, wt_root, cancel)) != null;
}

/// Lists canonical paths of the main checkout and all registered linked worktrees.
pub fn listWorktreeRoots(a: Allocator, h: Host, dir: []const u8, cancel: *const Cancel) Allocator.Error![]const []const u8 {
    const entries = try listRegisteredEntries(a, h, dir, cancel);
    var out: std.ArrayList([]const u8) = .empty;
    for (entries) |e| {
        if (e.path.len == 0) continue;
        const dup = for (out.items) |x| {
            if (paths.same(x, e.path)) break true;
        } else false;
        if (!dup) try out.append(a, e.path);
    }
    return out.items;
}

/// Returns git repository relative subdir ("" at repo root) if `dir` is inside a git repo.
pub fn repoSubdir(a: Allocator, h: Host, dir: []const u8) Allocator.Error!?[]const u8 {
    var ignored: []const u8 = "";
    const repo = findRepo(a, h, dir, &never, &ignored) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    return repo.subdir;
}

pub const MainWrites = struct {
    paths: []const []const u8 = &.{},
    lost: bool = false,
};

pub const MainInspection = struct {
    changed_files: ?usize = null,
    commits: ?usize = null,
    /// Protected ignored files/directories (and nested git repos) created or changed
    /// during the session. Null when verification failed (fail-closed).
    ignored_files: ?[]const []const u8 = null,
};

fn isOwnMainSymlink(a: Allocator, io: Io, wt_root: []const u8, main_root: []const u8, symlink_dirs: []const []const u8, rel_path: []const u8) Allocator.Error!bool {
    for (symlink_dirs) |raw| {
        const dir = relativePath(raw) orelse continue;
        if (!std.mem.eql(u8, dir, rel_path)) continue;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().readLink(io, try join(a, wt_root, dir), &buf) catch return false;
        return paths.same(buf[0..n], try join(a, main_root, dir));
    }
    return false;
}

fn dirHasPrefixMember(dir_prefix: []const u8, included: *const std.StringHashMapUnmanaged(FileHash), symlink_dirs: []const []const u8) bool {
    var it = included.keyIterator();
    while (it.next()) |k| {
        if (std.mem.startsWith(u8, k.*, dir_prefix)) return true;
    }
    for (symlink_dirs) |raw| {
        const d = relativePath(raw) orelse continue;
        if (std.mem.startsWith(u8, d, dir_prefix)) return true;
    }
    return false;
}

fn hasDisposableDirSegment(sub_path: []const u8) bool {
    var segs = std.mem.splitScalar(u8, sub_path, '/');
    // Check directory segments only (exclude the final filename).
    var prev: ?[]const u8 = null;
    while (segs.next()) |seg| {
        if (prev) |dir_seg| {
            if (isDisposableBuildDirName(dir_seg)) return true;
        }
        prev = seg;
    }
    return false;
}

fn hasAnyPrefix(path: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| if (std.mem.startsWith(u8, path, p)) return true;
    return false;
}

/// Formats up to 20 ignored file paths for refusal/error messages.
pub fn formatIgnoredSummary(a: Allocator, list: []const []const u8) Allocator.Error![]const u8 {
    const max_listed = 20;
    var out: std.ArrayList(u8) = .empty;
    const shown = @min(list.len, max_listed);
    for (list[0..shown], 0..) |item, idx| {
        if (idx > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, item);
    }
    if (list.len > shown) {
        try out.print(a, ", and {d} more", .{list.len - shown});
    }
    return out.items;
}

/// Inspects ignored files in a main-session worktree.
/// Returns sorted list of protected ignored paths/items, or null on any verification
/// error (fail-closed).
fn inspectIgnoredMain(
    a: Allocator,
    h: Host,
    ck: Checkout,
    main_root_opt: ?[]const u8,
    symlink_dirs: []const []const u8,
    writes: MainWrites,
) Allocator.Error!?[]const []const u8 {
    if (writes.lost) return null;
    const io = h.io;
    const g: Git = .{ .a = a, .h = h, .dir = ck.root };

    const persisted_writes = switch (try loadMainWrites(a, io, ck.private)) {
        .ok => |list| list,
        .lost, .invalid => return null,
    };

    var included: std.StringHashMapUnmanaged(FileHash) = switch (try loadIncludedBaseline(a, io, ck.private)) {
        .ok => |m| m,
        .missing => .empty,
        .invalid => return null,
    };

    var protected: std.StringArrayHashMapUnmanaged(void) = .empty;

    // A. Explicit session writes (Write, Edit, NotebookEdit), including inside build dirs.
    for ([_][]const []const u8{ persisted_writes, writes.paths }) |list| {
        for (list) |raw_path| {
            if (!occupied(io, raw_path)) continue;
            const resolved = (try realPath(a, io, raw_path)) orelse blk: {
                const p_real = (try realPath(a, io, util.dirname(raw_path))) orelse break :blk raw_path;
                break :blk try join(a, p_real, std.fs.path.basename(raw_path));
            };
            const rel = paths.below(ck.root, resolved) orelse continue;
            if (rel.len == 0) continue;
            const r = g.run(&.{ "check-ignore", "-q", "--", rel }, command_ms) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
            switch (r.code) {
                0 => {
                    if (included.get(rel)) |expected| {
                        switch (fileMatchesBaseline(io, try join(a, ck.root, rel), expected)) {
                            .unchanged => continue,
                            .changed => try protected.put(a, rel, {}),
                            .unreadable => return null,
                        }
                    } else {
                        try protected.put(a, rel, {});
                    }
                },
                1 => {}, // not ignored; git status covers it
                else => return null,
            }
        }
    }

    // B. Modified .worktreeinclude copies (including edits made via Bash).
    var inc_it = included.iterator();
    while (inc_it.next()) |ent| {
        const rel = ent.key_ptr.*;
        const full = try join(a, ck.root, rel);
        if (!occupied(io, full)) continue;
        switch (fileMatchesBaseline(io, full, ent.value_ptr.*)) {
            .unchanged => {},
            .changed => try protected.put(a, rel, {}),
            .unreadable => return null,
        }
    }

    // C. Ignored entries on disk (e.g. Bash outputs, nested repos, new ignored dirs/files).
    const ls = g.run(&.{ "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "--no-empty-directory", "-z" }, command_ms) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    if (ls.code != 0) return null;
    var it = std.mem.tokenizeScalar(u8, ls.stdout, 0);
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        if (std.mem.endsWith(u8, entry, "/")) {
            const dir_rel = entry[0 .. entry.len - 1];
            // Always scan ignored directories (including build/dependency dirs) for nested git repos.
            var found_self = false;
            var nested_prefixes: std.ArrayList([]const u8) = .empty;
            if (!try scanNestedRepos(a, h, ck.root, dir_rel, &protected, &nested_prefixes, &found_self)) return null;

            if (isDisposableBuildDirName(dir_rel)) {
                // Disposable build/dependency dir (e.g. node_modules/, build/, target/):
                // Write/Edit/NotebookEdit writes (A), modified .worktreeinclude copies (B),
                // and nested git repos (above) are already protected.
                continue;
            }
            if (found_self) continue;

            if (dirHasPrefixMember(entry, &included, symlink_dirs)) {
                const literal_spec = try std.mem.concat(a, u8, &.{ ":(literal)", entry });
                const exp = g.run(&.{ "ls-files", "--others", "--ignored", "--exclude-standard", "-z", "--", literal_spec }, command_ms) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
                if (exp.code != 0) return null;
                var eit = std.mem.tokenizeScalar(u8, exp.stdout, 0);
                while (eit.next()) |f| {
                    if (f.len == 0) continue;
                    if (main_root_opt) |mr| {
                        if (try isOwnMainSymlink(a, io, ck.root, mr, symlink_dirs, f)) continue;
                    }
                    if (included.contains(f)) continue; // checked in step B
                    if (hasAnyPrefix(f, nested_prefixes.items)) continue; // already reported as nested git repo
                    if (std.mem.startsWith(u8, f, entry) and hasDisposableDirSegment(f[entry.len..])) continue;
                    if (isDisposableIgnoredFile(f)) continue;
                    try protected.put(a, f, {});
                }
            } else {
                try protected.put(a, entry, {});
            }
        } else {
            if (main_root_opt) |mr| {
                if (try isOwnMainSymlink(a, io, ck.root, mr, symlink_dirs, entry)) continue;
            }
            if (included.contains(entry)) continue; // checked in step B
            if (isDisposableIgnoredFile(entry)) continue;
            try protected.put(a, entry, {});
        }
    }

    const keys = try a.dupe([]const u8, protected.keys());
    std.mem.sort([]const u8, keys, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.lessThan);
    return keys;
}

/// Inspects a main-session git worktree for uncommitted files, commits, and
/// session-created/modified ignored files that would be lost on removal.
/// Fail-closed: returns null fields when verification fails or no base commit is known.
pub fn inspectMain(
    a: Allocator,
    h: Host,
    worktree_path: []const u8,
    base_sha_opt: ?[]const u8,
    created_branch: ?[]const u8,
    symlink_dirs: []const []const u8,
    writes: MainWrites,
) Allocator.Error!MainInspection {
    const io = h.io;
    const ck = (checkoutAt(a, h, worktree_path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{}) orelse return .{};
    const g: Git = .{ .a = a, .h = h, .dir = ck.root };
    var ignored_diag: []const u8 = "";
    const main_root_opt: ?[]const u8 = if (symlink_dirs.len > 0)
        (if (findRepo(a, h, ck.root, &never, &ignored_diag)) |r| r.main_root else |_| null)
    else
        null;

    // 1. Uncommitted / untracked files.
    const status = g.run(&.{ "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none" }, command_ms) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{};
    if (status.code != 0) return .{};
    var changed_files: usize = 0;
    var it = std.mem.tokenizeScalar(u8, status.stdout, 0);
    while (it.next()) |entry| {
        if (entry.len < 3) continue;
        // Rename/copy entries in `-z` format carry a second NUL-terminated path.
        const is_rename = entry[0] == 'R' or entry[0] == 'C' or entry[1] == 'R' or entry[1] == 'C';
        if (is_rename) _ = it.next();
        if (std.mem.startsWith(u8, entry, "?? ")) {
            if (main_root_opt) |mr| {
                if (try isOwnMainSymlink(a, io, ck.root, mr, symlink_dirs, entry[3..])) continue;
            }
        }
        changed_files += 1;
    }

    // Ongoing git operations, hidden files, or initialized submodules also count as work that would be lost.
    for ([_][]const u8{ "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "rebase-merge", "rebase-apply", "sequencer", "refs/worktree" }) |name| {
        if (occupied(io, try join(a, ck.private, name))) changed_files += 1;
    }
    if (occupied(io, try join(a, ck.private, "modules"))) changed_files += 1;
    const files = g.run(&.{ "ls-files", "-v", "-s", "-z" }, command_ms) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{};
    if (files.code != 0) return .{};
    var fit = std.mem.tokenizeScalar(u8, files.stdout, 0);
    const sparse_on = blk: {
        const s = g.read(&.{ "config", "--type=bool", "core.sparseCheckout" }) catch null;
        break :blk s != null and std.mem.eql(u8, s.?, "true");
    };
    while (fit.next()) |x| {
        const tab = std.mem.findScalar(u8, x, '\t') orelse return .{};
        const path = try join(a, ck.root, x[tab + 1 ..]);
        if (std.ascii.isLower(x[0])) changed_files += 1;
        if (x[0] == 'S' and (!sparse_on or occupied(io, path))) changed_files += 1;
        if (std.mem.startsWith(u8, x[2..], "160000 ") and occupied(io, try join(a, path, ".git"))) changed_files += 1;
    }

    // 2. Commits unique to this worktree / ahead of recorded base SHA.
    // Prefer on-disk QODER_BASE; fail closed if no recorded base exists.
    const base_sha: []const u8 = (try readMainBase(a, io, ck.private)) orelse blk: {
        if (base_sha_opt) |b| if (isCommit(b)) break :blk b;
        return .{};
    };
    const sym_head = g.read(&.{ "symbolic-ref", "-q", "HEAD" }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{};
    var commits: usize = 0;
    {
        const range = try std.fmt.allocPrint(a, "{s}..HEAD", .{base_sha});
        const cnt_str = (g.read(&.{ "rev-list", "--count", range }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{}) orelse return .{};
        const cnt = std.fmt.parseInt(usize, util.trimSpace(cnt_str), 10) catch return .{};
        commits = @max(commits, cnt);
    }
    // If someone switched away from the session's created branch, still count commits on it.
    if (try readManagedBranch(a, io, ck.private, created_branch)) |br| {
        const br_ref = try std.mem.concat(a, u8, &.{ "refs/heads/", br });
        const has_br = g.hasRef(br_ref) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{};
        if (has_br) {
            const br_range = try std.fmt.allocPrint(a, "{s}..{s}", .{ base_sha, br_ref });
            const br_cnt_str = (g.read(&.{ "rev-list", "--count", br_range }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{}) orelse return .{};
            const br_cnt = std.fmt.parseInt(usize, util.trimSpace(br_cnt_str), 10) catch return .{};
            commits = @max(commits, br_cnt);
        }
    }
    // Also count commits reachable from HEAD that no other ref has (catches detached commits & unmerged branches).
    const excl_arg = if (sym_head) |ref| try std.fmt.allocPrint(a, "--exclude={s}", .{ref}) else "--exclude=HEAD";
    const uniq_str = (g.read(&.{ "rev-list", "--count", "HEAD", "--not", excl_arg, "--all" }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{}) orelse return .{};
    const uniq = std.fmt.parseInt(usize, util.trimSpace(uniq_str), 10) catch return .{};
    commits = @max(commits, uniq);

    // Check reflog for any detached commits not reachable from other refs.
    if (util.readFile(a, io, try std.fs.path.join(a, &.{ ck.private, "logs", "HEAD" }), 32 << 20)) |log| {
        var lines = std.mem.tokenizeScalar(u8, log, '\n');
        while (lines.next()) |line| {
            var ids = std.mem.tokenizeScalar(u8, line, ' ');
            for (0..2) |_| {
                const id = ids.next() orelse break;
                if (!isCommit(id) or std.mem.allEqual(u8, id, '0')) continue;
                if (std.mem.eql(u8, id, base_sha)) continue;
                const unreach = g.read(&.{ "rev-list", "--count", id, "--not", excl_arg, "--all" }) catch null;
                if (unreach) |u_s| {
                    if ((std.fmt.parseInt(usize, util.trimSpace(u_s), 10) catch 0) > 0) commits = @max(commits, 1);
                }
            }
        }
    }

    const ignored_files = try inspectIgnoredMain(a, h, ck, main_root_opt, symlink_dirs, writes);
    return .{ .changed_files = changed_files, .commits = commits, .ignored_files = ignored_files };
}

pub const MainRemoveResult = union(enum) {
    removed,
    not_owner,
    /// Removal failed while the worktree is still valid; caller stays in worktree and returns an error.
    failed: []const u8,
    /// Checkout was removed or invalidated; caller exits to original_cwd with partial status.
    partial: struct {
        message: []const u8,
        checkout_removed: bool,
        kept_branch: ?[]const u8 = null,
    },
};

fn isStillValidWorktree(a: Allocator, h: Host, home_dir: []const u8, worktree_path: []const u8, expected_common_dir: []const u8) Allocator.Error!bool {
    if (!occupied(h.io, worktree_path)) return false;
    const ck = (checkoutAt(a, h, worktree_path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false) orelse return false;
    if (!paths.same(ck.common_dir, expected_common_dir)) return false;
    return isRegisteredWorktree(a, h, home_dir, ck.root, &never);
}

/// Counts commits on `ref` beyond `base_sha`. Returns null if `base_sha` or `ref`
/// cannot be verified as commits or if `git rev-list` fails.
fn commitsBeyondBase(g: Git, base_sha: []const u8, ref: []const u8) Allocator.Error!?usize {
    if (!isCommit(base_sha)) return null;
    const base_ok = (g.commit(base_sha) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null) orelse return null;
    const tip = (g.commit(ref) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null) orelse return null;
    const range = try std.fmt.allocPrint(g.a, "{s}..{s}", .{ base_ok, tip });
    const cnt_str = (g.read(&.{ "rev-list", "--count", range }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null) orelse return null;
    return std.fmt.parseInt(usize, util.trimSpace(cnt_str), 10) catch null;
}

/// Removes an owned main-session git worktree and only the branch created for it.
/// When `force == false`, uses `git branch -D` only after directly re-verifying that
/// the created branch has zero commits beyond the recorded base; otherwise keeps it.
/// When `git worktree remove` fails and the worktree is still valid, returns `.failed`
/// so the session remains in the worktree and can retry.
pub fn removeMain(
    a: Allocator,
    h: Host,
    worktree_path: []const u8,
    created_branch: ?[]const u8,
    base_sha_opt: ?[]const u8,
    original_cwd: []const u8,
    session_id: []const u8,
    force: bool,
    symlink_dirs: []const []const u8,
    writes: MainWrites,
) Allocator.Error!MainRemoveResult {
    const io = h.io;
    const wt_lock = mainLockFile(a, h, worktree_path, &never) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => if (try isLinkedWorktree(a, h, worktree_path))
            .{ .failed = "Could not acquire worktree lock." }
        else
            .{ .partial = .{ .message = "Could not acquire worktree lock.", .checkout_removed = !occupied(io, worktree_path) } },
    };
    defer wt_lock.close(io);

    switch (try verifyMainOwner(a, h, worktree_path, session_id, false)) {
        .owned => {},
        .owned_by_another, .unavailable => return .not_owner,
    }
    const ck = (checkoutAt(a, h, worktree_path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) orelse return .{ .partial = .{
        .message = "Worktree is no longer a valid Git worktree.",
        .checkout_removed = !occupied(io, worktree_path),
    } };

    // Read base commit and created branch while the worktree private dir still exists.
    const recorded_base: ?[]const u8 = (try readMainBase(a, io, ck.private)) orelse blk: {
        if (base_sha_opt) |b| if (isCommit(b)) break :blk b;
        break :blk null;
    };
    const branch_to_delete: ?[]const u8 = try readManagedBranch(a, io, ck.private, created_branch);

    var ignored: []const u8 = "";
    const repo = findRepo(a, h, ck.root, &never, &ignored) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => findRepo(a, h, original_cwd, &never, &ignored) catch |e2| switch (e2) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .failed = "Could not resolve parent Git repository." },
        },
    };
    const index = try indexDir(a, h, repo.common_dir, repo.main_root);
    _ = Io.Dir.cwd().createDirPathStatus(io, index, .fromMode(0o700)) catch {};
    const rlock = repoLock(a, io, index, repo_lock_ms, &never, &ignored) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = "Could not acquire repository lock." },
    };
    defer rlock.close(io);

    // Re-check protected ignored files under locks before `git worktree remove` when not forced,
    // because `git worktree remove` deletes gitignored files without prompting.
    if (!force) {
        const ign = try inspectIgnoredMain(a, h, ck, repo.main_root, symlink_dirs, writes);
        if (ign == null) {
            return .{ .failed = "Could not verify ignored files in worktree before removal." };
        }
        if (ign.?.len > 0) {
            const listed = try formatIgnoredSummary(a, ign.?);
            return .{ .failed = try std.fmt.allocPrint(a, "Worktree has {d} ignored file(s) created or modified during the session: {s}.", .{ ign.?.len, listed }) };
        }
    }

    // Unlink configured symlinkDirectories before `git worktree remove` (without --force
    // git refuses untracked symlinks); restore them if removal fails.
    var cut_links: std.ArrayList([]const u8) = .empty;
    for (symlink_dirs) |raw| {
        const dir = relativePath(raw) orelse continue;
        if (try isOwnMainSymlink(a, io, worktree_path, repo.main_root, symlink_dirs, dir)) {
            Io.Dir.cwd().deleteFile(io, try join(a, worktree_path, dir)) catch continue;
            try cut_links.append(a, dir);
        }
    }

    const home_dir = if (util.exists(io, try join(a, repo.main_root, ".git"))) repo.main_root else repo.common_dir;
    const g: Git = .{ .a = a, .h = h, .dir = home_dir };
    const args: []const []const u8 = if (force)
        &.{ "worktree", "remove", "--force", worktree_path }
    else
        &.{ "worktree", "remove", worktree_path };
    const rm_out = g.run(args, add_ms) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            for (cut_links.items) |l| Io.Dir.cwd().symLink(io, try join(a, repo.main_root, l), try join(a, worktree_path, l), .{ .is_directory = true }) catch {};
            // If git itself failed to start or timed out, a second git call would fail too;
            // keep the session in the worktree whenever the checkout and its `.git` file are still present.
            if (occupied(io, worktree_path) and occupied(io, try join(a, worktree_path, ".git"))) {
                return .{ .failed = "git worktree remove failed." };
            }
            if (try isStillValidWorktree(a, h, home_dir, worktree_path, ck.common_dir)) {
                return .{ .failed = "git worktree remove failed." };
            }
            return .{ .partial = .{ .message = "git worktree remove failed.", .checkout_removed = !occupied(io, worktree_path) } };
        },
    };
    if (rm_out.code != 0) {
        for (cut_links.items) |l| Io.Dir.cwd().symLink(io, try join(a, repo.main_root, l), try join(a, worktree_path, l), .{ .is_directory = true }) catch {};
        const err_msg = util.cutUtf8(util.trimSpace(rm_out.stderr), max_error_bytes);
        const msg = if (err_msg.len > 0)
            try std.fmt.allocPrint(a, "git worktree remove failed: {s}", .{err_msg})
        else
            "git worktree remove failed.";
        if (try isStillValidWorktree(a, h, home_dir, worktree_path, ck.common_dir)) {
            return .{ .failed = msg };
        }
        return .{ .partial = .{ .message = msg, .checkout_removed = !occupied(io, worktree_path) } };
    }

    // Worktree checkout is gone. Only delete the branch created for this worktree.
    if (branch_to_delete) |br| if (br.len > 0) {
        const ref = try std.mem.concat(a, u8, &.{ "refs/heads/", br });
        const exists = g.hasRef(ref) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => true,
        };
        if (!exists) return .removed;

        if (!force) {
            // Re-check directly before deleting: prove the branch has no commit beyond the recorded base.
            const base = recorded_base orelse return .{ .partial = .{
                .message = try std.fmt.allocPrint(a, "Branch {s} was kept because the worktree's recorded base commit could not be verified.", .{br}),
                .checkout_removed = true,
                .kept_branch = br,
            } };
            const ahead = try commitsBeyondBase(g, base, ref) orelse return .{ .partial = .{
                .message = try std.fmt.allocPrint(a, "Branch {s} was kept because it could not be verified to have no commits beyond the recorded base.", .{br}),
                .checkout_removed = true,
                .kept_branch = br,
            } };
            if (ahead > 0) {
                return .{ .partial = .{
                    .message = try std.fmt.allocPrint(a, "Branch {s} was kept because it has {d} commit(s) beyond the recorded base.", .{ br, ahead }),
                    .checkout_removed = true,
                    .kept_branch = br,
                } };
            }
        }

        // Either force was authorized or the branch is proven to have 0 commits beyond base
        // (including when local main is behind origin/main).
        const br_out = g.run(&.{ "branch", "-D", br }, command_ms) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .partial = .{
                .message = try std.fmt.allocPrint(a, "Branch {s} could not be deleted.", .{br}),
                .checkout_removed = true,
                .kept_branch = br,
            } },
        };
        if (br_out.code != 0) {
            const still_there = g.hasRef(ref) catch true;
            if (still_there) {
                const err_msg = util.cutUtf8(util.trimSpace(br_out.stderr), max_error_bytes);
                return .{ .partial = .{
                    .message = if (err_msg.len > 0) err_msg else try std.fmt.allocPrint(a, "Branch {s} could not be deleted.", .{br}),
                    .checkout_removed = true,
                    .kept_branch = br,
                } };
            }
        }
    };
    return .removed;
}

/// Compensates a newly created git worktree whose state could not be persisted.
pub fn compensateMain(a: Allocator, h: Host, worktree_path: []const u8, worktree_branch: ?[]const u8, original_cwd: []const u8) void {
    var ignored: []const u8 = "";
    const repo = findRepo(a, h, original_cwd, &never, &ignored) catch return;
    const home_dir = if (util.exists(h.io, join(a, repo.main_root, ".git") catch return)) repo.main_root else repo.common_dir;
    const g: Git = .{ .a = a, .h = h, .dir = home_dir };
    _ = g.run(&.{ "worktree", "remove", "--force", "--force", worktree_path }, add_ms) catch {};
    if (worktree_branch) |br| if (br.len > 0) {
        _ = g.run(&.{ "branch", "-D", br }, command_ms) catch {};
    };
}

// ---- tests ------------------------------------------------------------------
// Everything about repositories is in `tests/worktree/run.sh`; here is what
// needs none, and one way through all of it.

const testing = std.testing;

test "worktree: names follow QC" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "a0123456789abcdef";
    for ([_][2][]const u8{
        .{ "general-purpose", "agent-general-purpose-89abcdef" },
        .{ " my agent / x ", "agent-my-agent-x-89abcdef" },
        .{ "..", "agent-agent-89abcdef" },
        .{ "检查", "agent-agent-89abcdef" },
        .{ "a--b._", "agent-a-b-89abcdef" },
    }) |x| try testing.expectEqualStrings(x[1], try slugOf(a, x[0], id, false));
    try testing.expectEqualStrings("agent-x-0123456789abcdef", try slugOf(a, "x", id, true));
    const long = try slugOf(a, @import("../test_util.zig").repeat("abc.", 100), id, false);
    try testing.expect(long.len <= max_slug and std.mem.endsWith(u8, long, "a-89abcdef"));
}

test "worktree: settings and paths from the repository" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s: Settings = try .from(a, try json.parse(a, "{\"baseRef\":\"head\",\"sparsePaths\":[\"a\",1],\"symlinkDirectories\":\"x\"}"));
    try testing.expect(s.base_ref == .head and s.sparse_paths.len == 1 and s.symlink_directories.len == 0);
    try testing.expect((try Settings.from(a, .null)).base_ref == .fresh);
    for ([_][]const u8{ "", "/", "/a", "..", "a/../b", "a//b", "./a", "a\x00b" }) |p| try testing.expect(relativePath(p) == null);
    try testing.expectEqualStrings("a/b", relativePath(" a/b/ ").?);
}

test "worktree: damaged records are not used" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try join(a, try tmp.dir.realPathFileAlloc(io, ".", a), "r.json");
    const good: Record = .{ .agent_id = "a", .agent_type = "t", .session_id = "s", .path = "/p", .branch = "worktree-agent-x", .base = "0123456789012345678901234567890123456789", .common_dir = "/c", .main_root = "/m", .source_root = "/m", .subdir = "", .created_ms = 5, .links = &.{"l"} };
    try good.save(a, io, file);
    const back = (try Record.load(a, io, file)).?;
    try testing.expect(back.created_ms == 5 and back.ended_ms == null and back.links.len == 1 and back.state == .creating);
    const text = util.readFile(a, io, file, 1 << 20).?;
    for ([_][2][]const u8{ .{ "\"/p\"", "\"p\"" }, .{ "\"version\":1", "\"version\":2" }, .{ "\"creating\"", "\"new\"" }, .{ "\"01234", "\"--all" }, .{ "worktree-agent-x", "main" }, .{ "}", "" } }) |x| {
        try util.writeFile(io, file, try util.replaceAll(a, text, x[0], x[1]));
        try testing.expect(try Record.load(a, io, file) == null);
    }
}

test "worktree: create, change, keep, remove, reopen" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp: @import("../test_util.zig").SystemTmp = try .init();
    defer tmp.deinit();
    var env = try testing.environ.createMap(a);
    for ([_][2][]const u8{ .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_NOSYSTEM", "1" } }) |x| try env.put(x[0], x[1]);
    const repo = try join(a, tmp.path(), "repo");
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/f", .data = "1\n" });
    const h: Host = .{ .io = io, .env = &env, .data_root = try join(a, tmp.path(), "data"), .config_dir_name = ".qoder" };
    const g: Git = .{ .a = a, .h = h, .dir = repo };
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "add", "." }, &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "c" } }) |args| {
        const o = try g.run(args, command_ms);
        if (o.code != 0) std.debug.print("{s}\n", .{o.stderr});
        try testing.expectEqual(0, o.code);
    }
    var diag: []const u8 = "";
    const o: CreateOptions = .{ .agent_id = "a0123456789abcdef", .agent_type = "x", .session_id = "s", .cwd = repo, .project_root = repo };
    var w = create(a, h, o, &never, &diag) catch |e| {
        std.debug.print("{s}\n", .{diag});
        return e;
    };
    try testing.expect(inspect(a, h, &w) == .unchanged and w.unignored and !w.differs);
    try testing.expectError(error.Busy, reopen(a, h, .{ .path = w.rec.path, .session_id = "s" }, &never, &diag));
    const file = try join(a, w.root, "new");
    try util.writeFile(io, file, "x");
    try testing.expect(inspect(a, h, &w).changed == .files and !removeIfUnchanged(a, h, &w) and util.exists(io, file));
    close(a, h, &w);
    try testing.expectError(error.Gone, reopen(a, h, .{ .path = w.rec.path, .session_id = "other" }, &never, &diag));
    w = try reopen(a, h, .{ .path = w.rec.path, .session_id = "s" }, &never, &diag);
    try Io.Dir.cwd().deleteFile(io, file);
    try testing.expect(removeIfUnchanged(a, h, &w) and !util.exists(io, w.root));
    close(a, h, &w);
    // The same path and commit again.
    const old = w.root;
    w = try reopen(a, h, .{ .path = w.rec.path, .session_id = "s" }, &never, &diag);
    try testing.expectEqualStrings(old, w.root);
    try testing.expect(inspect(a, h, &w) == .unchanged);
    // Canceled at once: nothing is left behind.
    var canceled: Cancel = .{};
    canceled.set();
    try testing.expectError(error.Canceled, create(a, h, o, &canceled, &diag));
    close(a, h, &w);
}

test "worktree: main-session slug, create, attach, inspect, ownership, remove" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp: @import("../test_util.zig").SystemTmp = try .init();
    defer tmp.deinit();
    var env = try testing.environ.createMap(a);
    for ([_][2][]const u8{ .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_NOSYSTEM", "1" } }) |x| try env.put(x[0], x[1]);

    // Slug validation and flattening.
    try testing.expect(try slugProblem(a, "feat/sub-1.0_a") == null);
    try testing.expectEqualStrings("feat+sub-1.0_a", try flattenSlug(a, "feat/sub-1.0_a"));
    try testing.expect(try slugProblem(a, "../bad") != null);
    try testing.expect(try slugProblem(a, "a//b") != null);
    try testing.expect(try slugProblem(a, "bad name") != null);
    const rnd = try randomSlug(a, io);
    try testing.expect(try slugProblem(a, rnd) == null);

    const repo = try join(a, tmp.path(), "repo");
    try tmp.dir.createDirPath(io, "repo/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/f", .data = "1\n" });
    const h: Host = .{ .io = io, .env = &env, .data_root = try join(a, tmp.path(), "data"), .config_dir_name = ".qoder" };
    const g: Git = .{ .a = a, .h = h, .dir = repo };
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "add", "." }, &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "init" } }) |args| {
        try testing.expectEqual(0, (try g.run(args, command_ms)).code);
    }

    var diag: []const u8 = "";
    const repo_sub = try join(a, repo, "sub");
    const created = try createMain(a, h, .{
        .slug = "team/feat-1",
        .session_id = "sess-a",
        .original_cwd = repo_sub,
    }, &never, &diag);
    try testing.expect(created.created and created.lifecycle == .owner);
    try testing.expectEqualStrings("worktree-team+feat-1", created.worktree_branch.?);
    try testing.expect(std.mem.endsWith(u8, created.worktree_cwd, "/team+feat-1/sub"));

    // Clean inspection reports 0 files, 0 commits, 0 ignored files.
    const clean = try inspectMain(a, h, created.path, created.original_head_commit, created.created_branch, &.{}, .{});
    try testing.expectEqual(@as(?usize, 0), clean.changed_files);
    try testing.expectEqual(@as(?usize, 0), clean.commits);
    try testing.expectEqual(@as(usize, 0), clean.ignored_files.?.len);

    // Uncommitted file + unpushed commit detected.
    try util.writeFile(io, try join(a, created.path, "dirty.txt"), "hi");
    const dirty = try inspectMain(a, h, created.path, created.original_head_commit, created.created_branch, &.{}, .{});
    try testing.expectEqual(@as(?usize, 1), dirty.changed_files);
    const g_wt: Git = .{ .a = a, .h = h, .dir = created.path };
    for ([_][]const []const u8{ &.{ "add", "dirty.txt" }, &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "wt-commit" } }) |args| {
        try testing.expectEqual(0, (try g_wt.run(args, command_ms)).code);
    }
    const committed = try inspectMain(a, h, created.path, created.original_head_commit, created.created_branch, &.{}, .{});
    try testing.expectEqual(@as(?usize, 0), committed.changed_files);
    try testing.expectEqual(@as(?usize, 1), committed.commits);

    // Ownership: another session cannot claim or remove it.
    try testing.expectEqual(ClaimResult.owned_by_another, try verifyMainOwner(a, h, created.path, "sess-b", false));
    try testing.expectEqual(MainRemoveResult.not_owner, try removeMain(a, h, created.path, created.created_branch, created.original_head_commit, repo_sub, "sess-b", true, &.{}, .{}));
    try testing.expect(util.exists(io, created.path));

    // Deactivate PID (shutdown) -> still owned by sess-a; path attach by sess-b is refused (matching QC).
    deactivateMainOwner(a, h, created.path, "sess-a", false);
    try testing.expectEqual(ClaimResult.owned_by_another, try claimMainOwner(a, h, created.path, "sess-b", false, repo_sub));
    try testing.expectError(error.Busy, attachMain(a, h, .{
        .target_path = created.path,
        .current_cwd = repo_sub,
        .original_cwd = repo_sub,
        .session_id = "sess-b",
    }, &never, &diag));

    // Release ownership (ExitWorktree keep) -> owner file removed, so sess-b can attach via path.
    releaseMainOwner(a, h, created.path, "sess-a", false);
    const attached = try attachMain(a, h, .{
        .target_path = created.path,
        .current_cwd = repo_sub,
        .original_cwd = repo_sub,
        .session_id = "sess-b",
    }, &never, &diag);
    try testing.expect(attached.entered_existing and attached.lifecycle == .attached);

    // Attaching to the main checkout is refused.
    try testing.expectError(error.GitFailed, attachMain(a, h, .{
        .target_path = repo,
        .current_cwd = repo,
        .original_cwd = repo,
        .session_id = "sess-b",
    }, &never, &diag));

    // Owner sess-a cannot reclaim via reclaimMainOwner once released (prevents resume hijack),
    // while claimMainOwner can claim unowned worktrees and force remove succeeds.
    try testing.expectEqual(ClaimResult.unavailable, try reclaimMainOwner(a, h, created.path, "sess-a", false, repo_sub));
    try testing.expectEqual(ClaimResult.owned, try claimMainOwner(a, h, created.path, "sess-a", false, repo_sub));
    rollbackMainOwner(a, h, created.path, "sess-a", null);
    try testing.expectEqual(ClaimResult.unavailable, try verifyMainOwner(a, h, created.path, "sess-a", false));
    try testing.expectEqual(ClaimResult.owned, try claimMainOwner(a, h, created.path, "sess-a", false, repo_sub));
    try testing.expectEqual(MainRemoveResult.removed, try removeMain(a, h, created.path, created.created_branch, created.original_head_commit, repo_sub, "sess-a", true, &.{}, .{}));
    try testing.expect(!util.exists(io, created.path));
}

test "worktree: main-session behind origin, failed remove, takeover, path rules, leftover branch, switched branch" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp: @import("../test_util.zig").SystemTmp = try .init();
    defer tmp.deinit();
    var env = try testing.environ.createMap(a);
    for ([_][2][]const u8{ .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_NOSYSTEM", "1" } }) |x| try env.put(x[0], x[1]);

    const h: Host = .{ .io = io, .env = &env, .data_root = try join(a, tmp.path(), "data"), .config_dir_name = ".qoder" };
    const repo = try join(a, tmp.path(), "repo");
    const origin = try join(a, tmp.path(), "origin.git");
    const peer = try join(a, tmp.path(), "peer");
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/f", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = ".qoder/\n" });
    const g: Git = .{ .a = a, .h = h, .dir = repo };
    for ([_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "add", "." },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "c1" },
        &.{ "clone", "-q", "--bare", ".", origin },
        &.{ "remote", "add", "origin", origin },
        &.{ "fetch", "-q", "origin" },
        &.{ "clone", "-q", origin, peer },
    }) |args| try testing.expectEqual(0, (try g.run(args, command_ms)).code);

    // Advance origin/main so local main is behind origin/main.
    try tmp.dir.writeFile(io, .{ .sub_path = "peer/f2", .data = "2\n" });
    const g_peer: Git = .{ .a = a, .h = h, .dir = peer };
    for ([_][]const []const u8{
        &.{ "add", "." },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "c2" },
        &.{ "push", "-q", "origin", "main" },
    }) |args| try testing.expectEqual(0, (try g_peer.run(args, command_ms)).code);
    try testing.expectEqual(0, (try g.run(&.{ "fetch", "-q", "origin" }, command_ms)).code);

    var diag: []const u8 = "";

    // 1. Clean remove when local main is behind origin/main deletes branch and allows reuse.
    const behind = try createMain(a, h, .{ .slug = "behind", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    try testing.expectEqual(MainRemoveResult.removed, try removeMain(a, h, behind.path, behind.created_branch, behind.original_head_commit, repo, "s1", false, &.{}, .{}));
    try testing.expect(!util.exists(io, behind.path));
    try testing.expect(!(try g.hasRef("refs/heads/worktree-behind")));
    // Name can be reused immediately.
    const behind2 = try createMain(a, h, .{ .slug = "behind", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    // 1b. If a commit lands on the branch right before removeMain(force=false) checks it, keep the branch and report checkout_removed=true.
    const g_b2: Git = .{ .a = a, .h = h, .dir = behind2.path };
    try util.writeFile(io, try join(a, behind2.path, "extra.txt"), "x\n");
    for ([_][]const []const u8{
        &.{ "add", "extra.txt" },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "extra" },
    }) |args| try testing.expectEqual(0, (try g_b2.run(args, command_ms)).code);
    // Call removeMain with force=false directly (simulating a commit racing past inspect):
    // worktree is clean (no uncommitted files) so `git worktree remove` succeeds, then branch re-check refuses -D!
    const kept_br = try removeMain(a, h, behind2.path, behind2.created_branch, behind2.original_head_commit, repo, "s1", false, &.{}, .{});
    try testing.expect(kept_br == .partial);
    try testing.expect(kept_br.partial.checkout_removed);
    try testing.expectEqualStrings("worktree-behind", kept_br.partial.kept_branch.?);
    try testing.expect(try g.hasRef("refs/heads/worktree-behind"));

    // 6. Leftover branch pointing elsewhere is refused; pointing at exact base is reused and NEVER deleted on removal.
    try testing.expectError(error.AlreadyExists, createMain(a, h, .{ .slug = "behind", .session_id = "s1", .original_cwd = repo }, &never, &diag));
    try testing.expect(std.mem.find(u8, diag, "Refusing to reset existing worktree branch") != null);
    try testing.expectEqual(0, (try g.run(&.{ "branch", "-D", "worktree-behind" }, command_ms)).code);
    try testing.expectEqual(0, (try g.run(&.{ "branch", "worktree-reuse", "origin/main" }, command_ms)).code);
    const reused = try createMain(a, h, .{ .slug = "reuse", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    try testing.expect(reused.created and reused.branch_existed and reused.created_branch == null);
    try testing.expect((try readWorktreeManagedBranch(a, h, reused.path, "reuse")) == null);
    try testing.expectEqual(MainRemoveResult.removed, try removeMain(a, h, reused.path, reused.created_branch, reused.original_head_commit, repo, "s1", false, &.{}, .{}));
    try testing.expect(try g.hasRef("refs/heads/worktree-reuse"));
    try testing.expectEqual(0, (try g.run(&.{ "branch", "-D", "worktree-reuse" }, command_ms)).code);

    // 2. Failed git worktree remove while worktree is still valid returns .failed and preserves ownership for retry.
    const lockable = try createMain(a, h, .{ .slug = "lockable", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    try testing.expectEqual(0, (try g.run(&.{ "worktree", "lock", lockable.path }, command_ms)).code);
    const fail_rm = try removeMain(a, h, lockable.path, lockable.created_branch, lockable.original_head_commit, repo, "s1", false, &.{}, .{});
    try testing.expect(fail_rm == .failed);
    try testing.expectEqual(ClaimResult.owned, try verifyMainOwner(a, h, lockable.path, "s1", false));
    try testing.expectEqual(0, (try g.run(&.{ "worktree", "unlock", lockable.path }, command_ms)).code);
    try testing.expectEqual(MainRemoveResult.removed, try removeMain(a, h, lockable.path, lockable.created_branch, lockable.original_head_commit, repo, "s1", false, &.{}, .{}));

    // 4. Takeover by name: ended owner (ownerPid=0 or dead PID) -> owner; live owner or legacy (no PID) -> attached; corrupt -> error.
    const take = try createMain(a, h, .{ .slug = "takeover", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    // Live owner (current process PID under s1) -> s2 enters as attached, never takes over.
    const as_attached = try createMain(a, h, .{ .slug = "takeover", .session_id = "s2", .original_cwd = repo }, &never, &diag);
    try testing.expect(as_attached.lifecycle == .attached and as_attached.created_branch == null);
    try testing.expectEqual(ClaimResult.owned, try verifyMainOwner(a, h, take.path, "s1", false));
    // Legacy record (no ownerPid) -> s2 enters as attached.
    const take_ck = (try checkoutAt(a, h, take.path)).?;
    const take_owner_file = try join(a, take_ck.private, marker_name);
    try util.writeFile(io, take_owner_file, "{\n  \"version\": 1,\n  \"ownerSessionId\": \"s1\"\n}\n");
    const legacy_att = try createMain(a, h, .{ .slug = "takeover", .session_id = "s2", .original_cwd = repo }, &never, &diag);
    try testing.expect(legacy_att.lifecycle == .attached);
    // Corrupt owner file -> fail closed.
    try util.writeFile(io, take_owner_file, "{broken");
    try testing.expectError(error.GitFailed, createMain(a, h, .{ .slug = "takeover", .session_id = "s2", .original_cwd = repo }, &never, &diag));
    // Deactivated owner (ownerPid=0) -> s2 takes over as owner!
    try util.writeFile(io, take_owner_file, try formatOwnerState(a, .{ .owner_session_id = "s1", .owner_pid = 0, .original_cwd = repo }));
    const taken_over = try createMain(a, h, .{ .slug = "takeover", .session_id = "s2", .original_cwd = repo }, &never, &diag);
    try testing.expect(taken_over.lifecycle == .owner);
    try testing.expectEqualStrings("worktree-takeover", taken_over.created_branch.?);
    try testing.expectEqual(MainRemoveResult.removed, try removeMain(a, h, taken_over.path, taken_over.created_branch, taken_over.original_head_commit, repo, "s2", false, &.{}, .{}));

    // 7. Switched branch inside worktree: never delete a branch the session did not create.
    try testing.expectEqual(0, (try g.run(&.{ "branch", "user-keep", "origin/main" }, command_ms)).code);
    const sw = try createMain(a, h, .{ .slug = "switched", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    const g_sw: Git = .{ .a = a, .h = h, .dir = sw.path };
    // Commit on worktree-switched, then switch to user-keep (at base): inspectMain must still see the commit!
    try util.writeFile(io, try join(a, sw.path, "c.txt"), "c\n");
    for ([_][]const []const u8{
        &.{ "add", "c.txt" },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "on-wt-branch" },
        &.{ "checkout", "-q", "user-keep" },
    }) |args| try testing.expectEqual(0, (try g_sw.run(args, command_ms)).code);
    const sw_insp = try inspectMain(a, h, sw.path, sw.original_head_commit, sw.created_branch, &.{}, .{});
    try testing.expectEqual(@as(?usize, 1), sw_insp.commits);
    // Even with force=true, only worktree-switched is deleted; user-keep MUST survive!
    try testing.expectEqual(MainRemoveResult.removed, try removeMain(a, h, sw.path, sw.created_branch, sw.original_head_commit, repo, "s1", true, &.{}, .{}));
    try testing.expect(!(try g.hasRef("refs/heads/worktree-switched")));
    try testing.expect(try g.hasRef("refs/heads/user-keep"));

    // 5. Path rules: nested repo on first entry, mid-worktree switch restricted to managed worktrees.
    const nested = try join(a, tmp.path(), "workspace/nested-repo");
    const nested_wt = try join(a, tmp.path(), "workspace/nested-repo/.qoder/worktrees/n1");
    try tmp.dir.createDirPath(io, "workspace/nested-repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/nested-repo/a", .data = "a\n" });
    const g_nested: Git = .{ .a = a, .h = h, .dir = nested };
    for ([_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "add", "." },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "init" },
        &.{ "worktree", "add", "-q", "-b", "nested-b", nested_wt },
    }) |args| try testing.expectEqual(0, (try g_nested.run(args, command_ms)).code);
    const workspace_root = try join(a, tmp.path(), "workspace");
    const attached_nested = try attachMain(a, h, .{
        .target_path = nested_wt,
        .current_cwd = workspace_root,
        .original_cwd = workspace_root,
        .session_id = "s1",
    }, &never, &diag);
    try testing.expect(attached_nested.entered_existing and paths.same(attached_nested.path, nested_wt));

    // Mid-worktree switch: external sibling worktree outside .qoder/worktrees is refused, managed worktree is allowed.
    const ext_wt = try join(a, tmp.path(), "ext-wt");
    const mgd_wt = try join(a, repo, ".qoder/worktrees/mgd-2");
    try testing.expectEqual(0, (try g.run(&.{ "worktree", "add", "-q", "-b", "ext-b", ext_wt }, command_ms)).code);
    try testing.expectEqual(0, (try g.run(&.{ "worktree", "add", "-q", "-b", "mgd-b", mgd_wt }, command_ms)).code);
    const active1 = try createMain(a, h, .{ .slug = "active1", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    try testing.expectError(error.GitFailed, attachMain(a, h, .{
        .target_path = ext_wt,
        .current_cwd = active1.path,
        .original_cwd = repo,
        .session_id = "s1",
        .active_worktree_path = active1.path,
    }, &never, &diag));
    const sw_mgd = try attachMain(a, h, .{
        .target_path = mgd_wt,
        .current_cwd = active1.path,
        .original_cwd = repo,
        .session_id = "s1",
        .active_worktree_path = active1.path,
    }, &never, &diag);
    try testing.expect(sw_mgd.entered_existing and paths.same(sw_mgd.path, mgd_wt));

    // Subdirectory of a registered worktree must be refused (QC requires the registered worktree root).
    const mgd_sub = try join(a, mgd_wt, "subdir");
    try Io.Dir.cwd().createDirPath(io, mgd_sub);
    try testing.expectError(error.GitFailed, attachMain(a, h, .{
        .target_path = mgd_sub,
        .current_cwd = repo,
        .original_cwd = repo,
        .session_id = "s1",
    }, &never, &diag));
    try testing.expect(std.mem.find(u8, diag, "not registered by git") != null);

    // Subdirectory of an out-of-workspace repository's main checkout must get the out-of-workspace error (matching QC).
    const peer_sub = try join(a, peer, "sub");
    try Io.Dir.cwd().createDirPath(io, peer_sub);
    try testing.expectError(error.GitFailed, attachMain(a, h, .{
        .target_path = peer_sub,
        .current_cwd = repo,
        .original_cwd = repo,
        .session_id = "s1",
    }, &never, &diag));
    try testing.expect(std.mem.find(u8, diag, "belongs to a repository outside") != null);

    try testing.expectEqual(MainRemoveResult.removed, try removeMain(a, h, active1.path, active1.created_branch, active1.original_head_commit, repo, "s1", true, &.{}, .{}));
}

test "worktree: main-session protects ignored files, modified .worktreeinclude, nested repos, allows build products" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp: @import("../test_util.zig").SystemTmp = try .init();
    defer tmp.deinit();
    var env = try testing.environ.createMap(a);
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");

    const h: Host = .{ .io = io, .env = &env, .data_root = try join(a, tmp.path(), "data"), .config_dir_name = ".qoder" };
    const repo = try join(a, tmp.path(), "repo");
    try tmp.dir.createDirPath(io, "repo/conf");
    try tmp.dir.createDirPath(io, "repo/conf[1]");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/f", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = ".qoder/\n*.env\nbuild/\nnode_modules/\nsecrets/\nconf/\nconf\\[1\\]/\n*.pyc\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.worktreeinclude", .data = "seed.env\nconf/two.env\nconf[1]/seed.env\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/seed.env", .data = "SEED=1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/conf/two.env", .data = "TWO=1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/conf[1]/seed.env", .data = "G=1\n" });
    const g: Git = .{ .a = a, .h = h, .dir = repo };
    for ([_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "add", "f", ".gitignore", ".worktreeinclude" },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "init" },
    }) |args| try testing.expectEqual(0, (try g.run(args, command_ms)).code);

    var diag: []const u8 = "";

    // 1. Untouched .worktreeinclude copies (including inside a wholly ignored dir `conf/` or glob-named `conf[1]/`)
    //    + disposable build products (`node_modules/`, `build/`, `*.pyc`) + stray empty `.git` fixture dir do NOT block clean removal.
    const wt_clean = try createMain(a, h, .{ .slug = "ign-clean", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    try testing.expect(util.exists(io, try join(a, wt_clean.path, "seed.env")));
    try testing.expect(util.exists(io, try join(a, wt_clean.path, "conf/two.env")));
    try testing.expect(util.exists(io, try join(a, wt_clean.path, "conf[1]/seed.env")));
    try util.writeFile(io, try join(a, wt_clean.path, "node_modules/pkg/index.js"), "module.exports={}\n");
    try util.writeFile(io, try join(a, wt_clean.path, "build/app.o"), "obj\n");
    try Io.Dir.cwd().createDirPath(io, try join(a, wt_clean.path, "build/fixture/.git"));
    try util.writeFile(io, try join(a, wt_clean.path, "conf/build/temp.o"), "obj\n");
    try util.writeFile(io, try join(a, wt_clean.path, "f.pyc"), "pyc\n");
    const insp_clean = try inspectMain(a, h, wt_clean.path, wt_clean.original_head_commit, wt_clean.created_branch, &.{}, .{});
    try testing.expectEqual(@as(?usize, 0), insp_clean.changed_files);
    try testing.expectEqual(@as(?usize, 0), insp_clean.commits);
    try testing.expectEqual(@as(usize, 0), insp_clean.ignored_files.?.len);
    try testing.expectEqual(MainRemoveResult.removed, try removeMain(a, h, wt_clean.path, wt_clean.created_branch, wt_clean.original_head_commit, repo, "s1", false, &.{}, .{}));

    // 2. Newly created ignored file (.env), modified .worktreeinclude copy, and siblings inside ignored `conf/` and `conf[1]/`.
    const wt1 = try createMain(a, h, .{ .slug = "ign-env", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    try util.writeFile(io, try join(a, wt1.path, "new.env"), "SECRET=1\n");
    try util.writeFile(io, try join(a, wt1.path, "seed.env"), "SEED=modified\n");
    try util.writeFile(io, try join(a, wt1.path, "conf/extra.env"), "EXTRA=1\n");
    try util.writeFile(io, try join(a, wt1.path, "conf[1]/extra.env"), "EXTRA2=1\n");
    const insp1 = try inspectMain(a, h, wt1.path, wt1.original_head_commit, wt1.created_branch, &.{}, .{});
    try testing.expectEqual(@as(usize, 4), insp1.ignored_files.?.len);
    try testing.expectEqualStrings("conf/extra.env", insp1.ignored_files.?[0]);
    try testing.expectEqualStrings("conf[1]/extra.env", insp1.ignored_files.?[1]);
    try testing.expectEqualStrings("new.env", insp1.ignored_files.?[2]);
    try testing.expectEqualStrings("seed.env", insp1.ignored_files.?[3]);
    const rm1 = try removeMain(a, h, wt1.path, wt1.created_branch, wt1.original_head_commit, repo, "s1", false, &.{}, .{});
    try testing.expect(rm1 == .failed);
    try testing.expect(std.mem.find(u8, rm1.failed, "new.env") != null);
    try testing.expect(util.exists(io, try join(a, wt1.path, "new.env")));
    try testing.expectEqual(MainRemoveResult.removed, try removeMain(a, h, wt1.path, wt1.created_branch, wt1.original_head_commit, repo, "s1", true, &.{}, .{}));

    // 3. Explicit Write/Edit/NotebookEdit into a disposable dir (`build/o`) is protected (and survives via QODER_WRITES).
    const wt2 = try createMain(a, h, .{ .slug = "ign-write", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    const written_build = try join(a, wt2.path, "build/o");
    try util.writeFile(io, written_build, "intentional\n");
    try testing.expect(recordMainWrite(a, h, wt2.private_dir.?, written_build));
    const insp2 = try inspectMain(a, h, wt2.path, wt2.original_head_commit, wt2.created_branch, &.{}, .{});
    try testing.expectEqual(@as(usize, 1), insp2.ignored_files.?.len);
    try testing.expectEqualStrings("build/o", insp2.ignored_files.?[0]);
    // Deleting the written file makes it clean again.
    try Io.Dir.cwd().deleteFile(io, written_build);
    const insp2_del = try inspectMain(a, h, wt2.path, wt2.original_head_commit, wt2.created_branch, &.{}, .{});
    try testing.expectEqual(@as(usize, 0), insp2_del.ignored_files.?.len);
    // Recording writes_lost fails closed.
    recordMainWritesLost(a, h, wt2.private_dir.?);
    const insp2_lost = try inspectMain(a, h, wt2.path, wt2.original_head_commit, wt2.created_branch, &.{}, .{});
    try testing.expect(insp2_lost.ignored_files == null);
    try testing.expectEqual(MainRemoveResult.removed, try removeMain(a, h, wt2.path, wt2.created_branch, wt2.original_head_commit, repo, "s1", true, &.{}, .{}));

    // 4. Nested git repository with commits below an ignored directory (even `build/` or `node_modules/`) is protected.
    const wt3 = try createMain(a, h, .{ .slug = "ign-nested", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    const subrepo = try join(a, wt3.path, "build/subrepo");
    try Io.Dir.cwd().createDirPath(io, subrepo);
    try util.writeFile(io, try join(a, subrepo, "x"), "1\n");
    const g_sub: Git = .{ .a = a, .h = h, .dir = subrepo };
    for ([_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "add", "x" },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "sub" },
    }) |args| try testing.expectEqual(0, (try g_sub.run(args, command_ms)).code);
    const insp3 = try inspectMain(a, h, wt3.path, wt3.original_head_commit, wt3.created_branch, &.{}, .{});
    try testing.expectEqual(@as(usize, 1), insp3.ignored_files.?.len);
    try testing.expectEqualStrings("build/subrepo (nested git repository)", insp3.ignored_files.?[0]);
    try testing.expect((try removeMain(a, h, wt3.path, wt3.created_branch, wt3.original_head_commit, repo, "s1", false, &.{}, .{})) == .failed);
    try testing.expectEqual(MainRemoveResult.removed, try removeMain(a, h, wt3.path, wt3.created_branch, wt3.original_head_commit, repo, "s1", true, &.{}, .{}));

    // 5. Subagent worktree inspect also protects a nested git repo with commits below an ignored directory.
    var sub_wt = try create(a, h, .{ .agent_id = "a9999999999999999", .agent_type = "t", .session_id = "s1", .cwd = repo, .project_root = repo }, &never, &diag);
    defer close(a, h, &sub_wt);
    const sub_nested = try join(a, sub_wt.root, "build/subrepo");
    try Io.Dir.cwd().createDirPath(io, sub_nested);
    try util.writeFile(io, try join(a, sub_nested, "x"), "1\n");
    const g_sub2: Git = .{ .a = a, .h = h, .dir = sub_nested };
    for ([_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "add", "x" },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "sub" },
    }) |args| try testing.expectEqual(0, (try g_sub2.run(args, command_ms)).code);
    try testing.expect(inspect(a, h, &sub_wt).changed == .ignored_files);
    try testing.expect(!removeIfUnchanged(a, h, &sub_wt));
    try testing.expect(util.exists(io, try join(a, sub_nested, "x")));
}

test "worktree: parsePRReference parses #N, GitHub PR and GitLab MR URLs" {
    try testing.expectEqual(@as(?u64, 42), parsePRReference("#42"));
    try testing.expectEqual(@as(?u64, 123), parsePRReference("https://github.com/owner/repo/pull/123"));
    try testing.expectEqual(@as(?u64, 123), parsePRReference("https://github.com/owner/repo/pull/123/"));
    try testing.expectEqual(@as(?u64, 123), parsePRReference("https://github.com/owner/repo/pull/123?w=1#discussion_r1"));
    try testing.expectEqual(@as(?u64, 7), parsePRReference("HTTP://github.example.com/a/b/PULL/7"));
    try testing.expectEqual(@as(?u64, 99), parsePRReference("https://gitlab.com/group/sub/repo/-/merge_requests/99"));
    try testing.expectEqual(@as(?u64, 99), parsePRReference("https://gitlab.com/group/repo/-/merge_requests/99/?tab=diffs"));
    try testing.expectEqual(@as(?u64, null), parsePRReference("42"));
    try testing.expectEqual(@as(?u64, null), parsePRReference("feature-branch"));
    try testing.expectEqual(@as(?u64, null), parsePRReference("#"));
    try testing.expectEqual(@as(?u64, null), parsePRReference("#12abc"));
    try testing.expectEqual(@as(?u64, null), parsePRReference("https://github.com/owner/repo/issues/123"));
    try testing.expectEqual(@as(?u64, null), parsePRReference("https://github.com/owner/repo/pull/123/files"));
}
