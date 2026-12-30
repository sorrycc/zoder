//! Decides which session a run uses, from `--session-id`, `--continue`,
//! `--resume` and `--fork-session`. Blocking; runs before the session starts.

const std = @import("std");
const ids = @import("../base/ids.zig");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const resume_mod = @import("resume.zig");
const store = @import("store.zig");
const worktree_discovery = @import("worktree_discovery.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

pub const Options = struct {
    session_id: ?[]const u8 = null,
    latest: bool = false,
    /// An id or a number from the list; "" when the flag had no value.
    wanted: ?[]const u8 = null,
    /// Optional target message UUID/id to truncate the resumed chain through.
    resume_session_at: ?[]const u8 = null,
    /// Optional guard UUID ensuring only the declared turn is discarded.
    resume_drops_turn: ?[]const u8 = null,
    fork: bool = false,
    /// Whether this run writes the session.
    persist: bool = true,
    /// When set, searches sibling Git worktree buckets in addition to `data.project`.
    env: ?*const Environ.Map = null,
};

pub const Choice = struct {
    id: []const u8,
    /// The conversation so far; null for a new session.
    loaded: ?resume_mod.Loaded = null,
    /// Where `loaded` comes from when it is copied to a new session.
    source: ?[]const u8 = null,
    /// Held when an existing file is continued.
    lock: ?Io.File = null,
    /// Project bucket where the session transcript lives (may be a sibling worktree's bucket).
    project_dir: ?[]const u8 = null,
    /// Working directory corresponding to `project_dir`.
    project_cwd: ?[]const u8 = null,
    /// Project bucket where `source` lives when forking across worktrees.
    source_project_dir: ?[]const u8 = null,
};

pub const Result = union(enum) {
    ok: Choice,
    /// Text for stderr.
    fail: []const u8,
};

pub fn choose(a: Allocator, io: Io, data: DataPaths, cwd: []const u8, o: Options) Allocator.Error!Result {
    const resuming = o.latest or o.wanted != null;
    if (o.resume_session_at != null and o.wanted == null) return .{ .fail = "--resume-session-at must be used with --resume." };
    if (o.resume_drops_turn != null and o.resume_session_at == null) return .{ .fail = "--resume-drops-turn must be used with --resume-session-at." };
    if (o.fork and !resuming) return .{ .fail = "--fork-session must be used with --continue or --resume." };
    const bucket_list = try worktree_discovery.buckets(a, io, o.env, data, cwd);
    if (o.session_id) |id| {
        if (resuming and !o.fork) return .{ .fail = "--session-id can only be used with --continue or --resume when --fork-session is also specified." };
        if (!ids.isUuid(id)) return .{ .fail = "Invalid session ID. Must be a valid UUID." };
        for (bucket_list) |b| {
            var b_data = data;
            b_data.project = b.project_dir;
            if (util.exists(io, try b_data.transcript(a, id))) return .{ .fail = try std.fmt.allocPrint(a, "Session ID {s} is already in use.", .{id}) };
        }
    }
    const fresh = o.session_id orelse blk: {
        const id = ids.newUuid(io);
        break :blk try a.dupe(u8, &id);
    };
    if (!resuming) return .{ .ok = .{ .id = fresh } };

    const chosen: resume_mod.Session = if (o.latest) blk: {
        const sessions = try resume_mod.listBuckets(a, io, bucket_list);
        if (sessions.len == 0) return .{ .fail = "No conversation found to continue" };
        break :blk sessions[0];
    } else blk: {
        if (util.trimSpace(o.wanted.?).len == 0) return .{ .fail = "Error resuming session: --resume requires a session identifier outside interactive mode." };
        break :blk try resume_mod.findInBuckets(a, io, bucket_list, util.trimSpace(o.wanted.?)) orelse return unknown(a, bucket_list, o.wanted.?);
    };
    var target_data = data;
    if (chosen.project_dir.len > 0) target_data.project = chosen.project_dir;
    const id = chosen.id;
    // A copy only reads, so another process may go on with the original.
    const lock = if (o.fork or !o.persist) null else store.takeLock(io, try target_data.lock(a, id)) catch |e| switch (e) {
        error.Busy => return .{ .fail = try std.fmt.allocPrint(a, "Session {s} is in use by another zoder process.", .{id}) },
        error.Failed => null,
    };
    const loaded_outcome = resume_mod.loadWithOptions(a, io, try target_data.transcript(a, id), .{
        .resume_session_at = o.resume_session_at,
        .resume_drops_turn = o.resume_drops_turn,
        .fork = o.fork,
        .session_id = id,
    }) catch |e| {
        if (lock) |f| f.close(io);
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotFound => unknown(a, bucket_list, id),
            error.TooLarge => .{ .fail = "Error resuming session: the session is larger than 512 MiB. Start a new one instead." },
        };
    };
    const loaded = switch (loaded_outcome) {
        .ok => |l| l,
        .fail => |msg| {
            if (lock) |f| f.close(io);
            return .{ .fail = msg };
        },
    };
    return .{ .ok = .{
        .id = if (o.fork) fresh else id,
        .loaded = loaded,
        .source = if (o.fork) id else null,
        .lock = lock,
        .project_dir = if (!o.fork and chosen.project_dir.len > 0) chosen.project_dir else null,
        .project_cwd = if (!o.fork and chosen.project_cwd.len > 0) chosen.project_cwd else null,
        .source_project_dir = if (o.fork and chosen.project_dir.len > 0) chosen.project_dir else null,
    } };
}

fn unknown(a: Allocator, bucket_list: []const worktree_discovery.Bucket, wanted: []const u8) Allocator.Error!Result {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Error resuming session: Invalid session identifier \"{s}\".\n  Searched current project:\n    - {s}\n", .{ wanted, bucket_list[0].cwd });
    if (bucket_list.len > 1) {
        try out.appendSlice(a, "  Searched related worktrees:\n");
        for (bucket_list[1..]) |b| try out.print(a, "    - {s}\n", .{b.cwd});
    }
    try out.appendSlice(a, "  Use --list-sessions to see available sessions.");
    return .{ .fail = out.items };
}

/// What `--list-sessions` prints.
pub fn listing(a: Allocator, io: Io, data: DataPaths, cwd: []const u8) Allocator.Error![]const u8 {
    return listingWithEnv(a, io, null, data, cwd);
}

pub fn listingWithEnv(a: Allocator, io: Io, env: ?*const Environ.Map, data: DataPaths, cwd: []const u8) Allocator.Error![]const u8 {
    const bucket_list = try worktree_discovery.buckets(a, io, env, data, cwd);
    const sessions = try resume_mod.listBuckets(a, io, bucket_list);
    if (sessions.len == 0) return "No previous sessions found for this project.";
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "\nAvailable sessions for this project ({d}):\n", .{sessions.len});
    const now = Io.Clock.real.now(io).toMilliseconds();
    for (sessions, 1..) |s, i| {
        try out.print(a, "  {d}. ", .{i});
        try appendTitle(a, &out, s.title);
        try out.print(a, " ({s}) [{s}]\n", .{ try age(a, now - s.mtime_ms), s.id });
    }
    return out.items;
}

pub const DeleteResult = union(enum) {
    /// Text for stdout (`Deleted session N: <title> (<age>)`).
    deleted: []const u8,
    /// QC-compatible stderr message for empty list or unknown identifier.
    not_found: []const u8,
    /// Another process holds the session lock.
    busy: []const u8,
    /// Filesystem failure while deleting.
    failed: []const u8,
};

/// Deletes one session of `cwd` by 1-based list index or exact UUID, removing
/// everything belonging to it below `data.root` and nothing else. Refuses a
/// session currently held by another process.
pub fn deleteSession(a: Allocator, io: Io, data: DataPaths, cwd: []const u8, wanted: []const u8) Allocator.Error!DeleteResult {
    return deleteSessionWithEnv(a, io, null, data, cwd, wanted);
}

pub fn deleteSessionWithEnv(a: Allocator, io: Io, env: ?*const Environ.Map, data: DataPaths, cwd: []const u8, wanted: []const u8) Allocator.Error!DeleteResult {
    const trimmed = util.trimSpace(wanted);
    const bucket_list = try worktree_discovery.buckets(a, io, env, data, cwd);
    const sessions = try resume_mod.listBuckets(a, io, bucket_list);
    if (sessions.len == 0) return .{ .not_found = "No previous sessions found for this project." };

    var target: ?resume_mod.Session = null;
    var index: usize = 0;
    for (sessions, 1..) |s, i| {
        if (std.ascii.eqlIgnoreCase(s.id, trimmed)) {
            target = s;
            index = i;
            break;
        }
    }
    if (target == null) {
        if (parseStrictPositiveIndex(trimmed)) |n| {
            if (n <= sessions.len) {
                target = sessions[n - 1];
                index = n;
            }
        }
    }
    const chosen = target orelse return .{ .not_found = try std.fmt.allocPrint(
        a,
        "Invalid session identifier \"{s}\".\n  Searched for sessions in {s}.\n  Use --list-sessions to see available sessions, then use --continue to load the most recent conversation saved under the current project directory, or use --resume {{number}} / --resume {{uuid}} to load a specific conversation.",
        .{ trimmed, cwd },
    ) };

    var target_data = data;
    if (chosen.project_dir.len > 0) target_data.project = chosen.project_dir;

    if (!ids.isUuid(chosen.id) or !withinRoot(target_data.project, target_data.root)) {
        return .{ .failed = try std.fmt.allocPrint(a, "Failed to delete session: invalid session path for {s}", .{chosen.id}) };
    }

    const lock_path = try target_data.lock(a, chosen.id);
    // Refuse a symlinked lock file so takeLock never opens or creates a target outside data.root.
    var lock_link_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (Io.Dir.cwd().readLink(io, lock_path, &lock_link_buf)) |_| {
        return .{ .failed = try std.fmt.allocPrint(a, "Failed to delete session: invalid lock path for {s}", .{chosen.id}) };
    } else |_| {}
    if (try openElsewhere(a, io, target_data, chosen.id)) return .{ .busy = try std.fmt.allocPrint(a, "Session {s} is in use by another qodercli process.", .{chosen.id}) };
    // QC does not lock its sessions, and only some of them are registered.
    if (!util.exists(io, lock_path) and Io.Clock.real.now(io).toMilliseconds() - chosen.mtime_ms < settled_ms) return .{ .busy = try std.fmt.allocPrint(
        a,
        "Session {s} changed less than {d} minutes ago and may still be open in qodercli. Try again later.",
        .{ chosen.id, settled_ms / 60_000 },
    ) };
    const lock_file = store.takeLock(io, lock_path) catch |e| switch (e) {
        error.Busy => return .{ .busy = try std.fmt.allocPrint(a, "Session {s} is in use by another zoder process.", .{chosen.id}) },
        error.Failed => return .{ .failed = try std.fmt.allocPrint(a, "Failed to delete session: could not lock session {s}", .{chosen.id}) },
    };
    defer lock_file.close(io);

    const transcript_path = try target_data.transcript(a, chosen.id);
    if (try ownsWorktree(a, io, transcript_path)) {
        return .{ .failed = try std.fmt.allocPrint(a, "Failed to delete session: {s} still has a worktree of qodercli. Delete it with qodercli, which releases the worktree.", .{chosen.id}) };
    }
    Io.Dir.cwd().deleteFile(io, transcript_path) catch |e| switch (e) {
        error.FileNotFound => {
            // Another process already deleted this session between list() and takeLock().
            Io.Dir.cwd().deleteFile(io, lock_path) catch {};
            return .{ .not_found = try std.fmt.allocPrint(
                a,
                "Invalid session identifier \"{s}\".\n  Searched for sessions in {s}.\n  Use --list-sessions to see available sessions, then use --continue to load the most recent conversation saved under the current project directory, or use --resume {{number}} / --resume {{uuid}} to load a specific conversation.",
                .{ trimmed, cwd },
            ) };
        },
        else => return .{ .failed = try std.fmt.allocPrint(a, "Failed to delete session: {t}", .{e}) },
    };

    const extra_paths = [_][]const u8{
        try target_data.sessionDir(a, chosen.id),
        try target_data.tmpDir(a, chosen.id),
        try target_data.sessionEnvDir(a, chosen.id),
        try target_data.goalFile(a, chosen.id),
    };
    var first_err: ?anyerror = null;
    for (extra_paths) |p| {
        removeOwnedPath(io, p) catch |e| {
            if (first_err == null) first_err = e;
        };
    }

    // Remove the lock file while still holding it, after the transcript is gone.
    Io.Dir.cwd().deleteFile(io, lock_path) catch {};
    if (first_err) |e| return .{ .failed = try std.fmt.allocPrint(a, "Failed to delete session: {t}", .{e}) };

    var out: std.ArrayList(u8) = .empty;
    const now = Io.Clock.real.now(io).toMilliseconds();
    try out.print(a, "Deleted session {d}: ", .{index});
    try appendTitle(a, &out, chosen.title);
    try out.print(a, " ({s})", .{try age(a, now - chosen.mtime_ms)});
    return .{ .deleted = out.items };
}

/// Whether the last `worktree-state` says that the session has a checkout of
/// QC, or is about to hand one over. Only the session's file says so.
fn ownsWorktree(a: Allocator, io: Io, path: []const u8) Allocator.Error!bool {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(resume_mod.max_file_bytes)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
    var lines = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "\"worktree-state\"") == null) continue;
        const v = json.parseOrNull(a, line) orelse continue;
        if (!std.mem.eql(u8, json.str(v, "type"), "worktree-state")) continue;
        const state = json.get(v, "worktreeSession") orelse return false;
        return state == .object and (std.mem.eql(u8, json.str(state, "lifecycle"), "owner") or json.str(state, "pendingOwnerReleasePath").len > 0);
    }
    return false;
}

const settled_ms = 5 * 60_000;

/// Whether a live process of QC says in `sessions/<pid>.json` that it has `id`.
fn openElsewhere(a: Allocator, io: Io, data: DataPaths, id: []const u8) Allocator.Error!bool {
    var dir = Io.Dir.cwd().openDir(io, try std.fs.path.join(a, &.{ data.root, "sessions" }), .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (!std.mem.endsWith(u8, e.name, ".json")) continue;
        const pid = std.fmt.parseInt(std.c.pid_t, e.name[0 .. e.name.len - ".json".len], 10) catch continue;
        if (pid <= 0) continue;
        const text = dir.readFileAlloc(io, e.name, a, .limited(256 << 10)) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
        if (!std.ascii.eqlIgnoreCase(json.str(json.parseOrNull(a, text) orelse continue, "sessionId"), id)) continue;
        const r = std.c.kill(pid, @fromBackingInt(@intCast(0)));
        if (r == 0 or std.c.errno(r) == .PERM) return true;
    }
    return false;
}

fn withinRoot(path: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    if (std.mem.eql(u8, path, root)) return true;
    if (root[root.len - 1] == '/') return std.mem.startsWith(u8, path, root);
    return std.mem.startsWith(u8, path, root) and path[root.len] == '/';
}

fn parseStrictPositiveIndex(s: []const u8) ?usize {
    if (s.len == 0 or s[0] == '0') return null;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(usize, s, 10) catch null;
}

/// Deletes a session-owned file or directory without following a top-level symlink.
fn removeOwnedPath(io: Io, path: []const u8) !void {
    const dir = Io.Dir.cwd();
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (dir.readLink(io, path, &link_buf)) |_| {
        dir.deleteFile(io, path) catch |e| switch (e) {
            error.FileNotFound => {},
            else => return e,
        };
        return;
    } else |_| {}
    dir.deleteTree(io, path) catch |e| switch (e) {
        error.NotDir => dir.deleteFile(io, path) catch |e2| switch (e2) {
            error.FileNotFound => {},
            else => return e2,
        },
        else => return e,
    };
}

fn appendTitle(a: Allocator, out: *std.ArrayList(u8), raw: []const u8) Allocator.Error!void {
    const title = if (util.utf16Len(raw) > max_title) try std.fmt.allocPrint(a, "{s}...", .{util.truncateUtf16(raw, max_title - 3)}) else raw;
    // One line per session.
    for (title) |ch| try out.append(a, if (ch < ' ') ' ' else ch);
}

const max_title = 100;

fn age(a: Allocator, ms: i64) Allocator.Error![]const u8 {
    const minutes = @divTrunc(ms, 60_000);
    inline for (.{ .{ "day", 1440 }, .{ "hour", 60 }, .{ "minute", 1 } }) |unit| {
        const n = @divTrunc(minutes, unit[1]);
        if (n > 0) return std.fmt.allocPrint(a, "{d} {s}{s} ago", .{ n, unit[0], if (n == 1) "" else "s" });
    }
    return "Just now";
}

test "resume: choosing a session" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };
    const id = "11111111-2222-4333-8444-555555555555";
    const new = "21111111-2222-4333-8444-555555555555";
    const fails = struct {
        fn fails(r: Result, want: []const u8) !void {
            try std.testing.expect(std.mem.startsWith(u8, r.fail, want));
        }
    }.fails;
    try fails(try choose(a, io, data, "/w", .{ .latest = true }), "No conversation found to continue");
    try std.testing.expectEqualStrings("No previous sessions found for this project.", try listing(a, io, data, "/w"));
    try tmp.dir.writeFile(io, .{ .sub_path = id ++ ".jsonl", .data = "{\"type\":\"user\",\"uuid\":\"31111111-2222-4333-8444-555555555555\",\"cwd\":\"/w\",\"message\":{\"content\":\"hi\"}}\n{\"type\":\"last-prompt\",\"lastPrompt\":\"hi\\nyou\"}\n" });
    try std.testing.expectEqualStrings("\nAvailable sessions for this project (1):\n  1. hi you (Just now) [" ++ id ++ "]\n", try listing(a, io, data, "/w"));

    try fails(try choose(a, io, data, "/w", .{ .fork = true }), "--fork-session must");
    try fails(try choose(a, io, data, "/w", .{ .resume_session_at = id }), "--resume-session-at must be used with --resume.");
    try fails(try choose(a, io, data, "/w", .{ .latest = true, .resume_session_at = id }), "--resume-session-at must be used with --resume.");
    try fails(try choose(a, io, data, "/w", .{ .wanted = id, .resume_drops_turn = new }), "--resume-drops-turn must be used with --resume-session-at.");
    try fails(try choose(a, io, data, "/w", .{ .session_id = "../x" }), "Invalid session ID.");
    try fails(try choose(a, io, data, "/w", .{ .session_id = id }), "Session ID " ++ id ++ " is already in use.");
    try fails(try choose(a, io, data, "/w", .{ .session_id = new, .latest = true }), "--session-id can only");
    try fails(try choose(a, io, data, "/w", .{ .wanted = "" }), "Error resuming session: --resume requires");
    try fails(try choose(a, io, data, "/w", .{ .wanted = "7" }), "Error resuming session: Invalid session identifier \"7\".\n  Searched current project:\n    - /w\n");

    const same = (try choose(a, io, data, "/w", .{ .latest = true })).ok;
    try std.testing.expect(std.mem.eql(u8, same.id, id) and same.loaded.?.entries.len == 1 and same.source == null);
    try fails(try choose(a, io, data, "/w", .{ .wanted = id }), "Session " ++ id ++ " is in use by another");
    const copy = (try choose(a, io, data, "/w", .{ .wanted = "1", .fork = true, .session_id = new })).ok;
    try std.testing.expect(std.mem.eql(u8, copy.id, new) and std.mem.eql(u8, copy.source.?, id) and copy.lock == null);
    same.lock.?.close(io);
}

test "resume: ages" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const T = struct { i64, []const u8 };
    for ([_]T{ .{ -5, "Just now" }, .{ 59_999, "Just now" }, .{ 60_000, "1 minute ago" }, .{ 7_200_000, "2 hours ago" }, .{ 90_000_000, "1 day ago" } }) |x|
        try std.testing.expectEqualStrings(x[1], try age(arena.allocator(), x[0]));
}

test "delete-session: removes only the target session and refuses open sessions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{
        .root = try std.fs.path.join(a, &.{ root, "zig-home" }),
        .project = try std.fs.path.join(a, &.{ root, "zig-home", "projects", "-w" }),
    };
    const one = "11111111-2222-4333-8444-555555555555";
    const two = "21111111-2222-4333-8444-555555555555";
    const three = "31111111-2222-4333-8444-555555555555";

    // Empty project.
    try std.testing.expectEqualStrings("No previous sessions found for this project.", (try deleteSession(a, io, data, "/w", "1")).not_found);

    // Populate three sessions with transcripts, tool-results, subagents, tmp tasks, hook overflow, session-env, plus shared files.
    const specs = [_]struct { id: []const u8, title: []const u8, mtime_s: i96 }{
        .{ .id = one, .title = "older", .mtime_s = 100 },
        .{ .id = two, .title = "middle", .mtime_s = 200 },
        .{ .id = three, .title = "newest", .mtime_s = 300 },
    };
    for (specs) |sp| {
        const line = try std.fmt.allocPrint(a, "{{\"type\":\"user\",\"uuid\":\"41111111-2222-4333-8444-555555555555\",\"cwd\":\"/w\",\"message\":{{\"content\":\"{s}\"}}}}\n{{\"type\":\"custom-title\",\"sessionId\":\"{s}\",\"customTitle\":\"{s}\"}}\n", .{ sp.title, sp.id, sp.title });
        const tr = try data.transcript(a, sp.id);
        try util.writeFile(io, tr, line);
        try Io.Dir.cwd().setTimestamps(io, tr, .{ .modify_timestamp = .init(.{ .nanoseconds = sp.mtime_s * std.time.ns_per_s }) });
        try util.writeFile(io, try std.fmt.allocPrint(a, "{s}/out.txt", .{try data.toolResults(a, sp.id)}), "res");
        try util.writeFile(io, try std.fmt.allocPrint(a, "{s}/agent-a0123456789abcdef.jsonl", .{try data.subagents(a, sp.id)}), "sub");
        try util.writeFile(io, try std.fmt.allocPrint(a, "{s}/b1.output", .{try data.tasks(a, sp.id)}), "task");
        try util.writeFile(io, try std.fmt.allocPrint(a, "{s}/hook.txt", .{try data.tmpDir(a, sp.id)}), "hook");
        try util.writeFile(io, try std.fmt.allocPrint(a, "{s}/sessionstart-hook-0.sh", .{try data.sessionEnvDir(a, sp.id)}), "export A=1\n");
    }
    const shared_perm = (try data.settingsFile(a, .user)).?;
    try util.writeFile(io, shared_perm, "{}");
    const qoder_file = try std.fs.path.join(a, &.{ root, ".qoder", "settings.json" });
    try util.writeFile(io, qoder_file, "{}");

    // Wrong numbers and unknown identifiers leave everything untouched.
    for ([_][]const u8{ "0", "01", "4", "-1", "newest", "not-a-uuid" }) |bad| {
        const r = try deleteSession(a, io, data, "/w", bad);
        try std.testing.expect(std.mem.startsWith(u8, r.not_found, "Invalid session identifier \""));
    }

    // Refuse a session that another process has open (lock held).
    {
        const held = try store.takeLock(io, try data.lock(a, three));
        defer held.close(io);
        const busy = try deleteSession(a, io, data, "/w", "1");
        try std.testing.expectEqualStrings("Session " ++ three ++ " is in use by another zoder process.", busy.busy);
        try std.testing.expect(util.exists(io, try data.transcript(a, three)));
        try std.testing.expect(util.exists(io, try data.toolResults(a, three)));
    }

    // Refuse one that QC has open: this process stands in for it.
    {
        const entry = try std.fmt.allocPrint(a, "{s}/sessions/{d}.json", .{ data.root, std.c.getpid() });
        try util.writeFile(io, entry, "{\"sessionId\":\"" ++ two ++ "\"}");
        try std.testing.expectEqualStrings("Session " ++ two ++ " is in use by another qodercli process.", (try deleteSession(a, io, data, "/w", "2")).busy);
        try util.writeFile(io, entry, "{\"sessionId\":\"" ++ one ++ "\"}");
        // A dead process, and one that only just wrote.
        try util.writeFile(io, try std.fmt.allocPrint(a, "{s}/sessions/99999999.json", .{data.root}), "{\"sessionId\":\"" ++ two ++ "\"}");
        const tr = try data.transcript(a, two);
        try Io.Dir.cwd().setTimestamps(io, tr, .{ .modify_timestamp = .now });
        try std.testing.expect(std.mem.find(u8, (try deleteSession(a, io, data, "/w", two)).busy, "changed less than 5 minutes ago") != null);
        try std.testing.expect(util.exists(io, tr) and !util.exists(io, try data.lock(a, two)));
        try Io.Dir.cwd().setTimestamps(io, tr, .{ .modify_timestamp = .init(.{ .nanoseconds = 200 * std.time.ns_per_s }) });
        try Io.Dir.cwd().deleteFile(io, entry);
    }

    // Refuse one that has a worktree of QC, until that is over.
    {
        const tr = try data.transcript(a, two);
        const before = util.readFile(a, io, tr, 1 << 20).?;
        const owner = "{\"type\":\"worktree-state\",\"worktreeSession\":{\"lifecycle\":\"owner\"}}\n";
        for ([_][]const u8{ owner, owner ++ "{\"type\":\"worktree-state\",\"worktreeSession\":null}\n" }, [_]bool{ true, false }) |more, want| {
            try util.writeFile(io, tr, try std.mem.concat(a, u8, &.{ before, more }));
            try std.testing.expectEqual(want, try ownsWorktree(a, io, tr));
            try Io.Dir.cwd().setTimestamps(io, tr, .{ .modify_timestamp = .init(.{ .nanoseconds = 200 * std.time.ns_per_s }) });
            if (want) try std.testing.expect(std.mem.find(u8, (try deleteSession(a, io, data, "/w", "2")).failed, "still has a worktree") != null);
        }
        try std.testing.expect(util.exists(io, tr));
    }

    // Delete session #2 ("middle") by index.
    const del_idx = (try deleteSession(a, io, data, "/w", "2")).deleted;
    try std.testing.expect(std.mem.startsWith(u8, del_idx, "Deleted session 2: middle ("));
    try std.testing.expect(!util.exists(io, try data.transcript(a, two)));
    try std.testing.expect(!util.exists(io, try data.lock(a, two)));
    try std.testing.expect(!util.exists(io, try data.sessionDir(a, two)));
    try std.testing.expect(!util.exists(io, try data.tmpDir(a, two)));
    try std.testing.expect(!util.exists(io, try data.sessionEnvDir(a, two)));

    // Other sessions and shared files are completely untouched.
    for ([_][]const u8{ one, three }) |keep| {
        try std.testing.expect(util.exists(io, try data.transcript(a, keep)));
        try std.testing.expect(util.exists(io, try std.fmt.allocPrint(a, "{s}/out.txt", .{try data.toolResults(a, keep)})));
        try std.testing.expect(util.exists(io, try std.fmt.allocPrint(a, "{s}/agent-a0123456789abcdef.jsonl", .{try data.subagents(a, keep)})));
        try std.testing.expect(util.exists(io, try std.fmt.allocPrint(a, "{s}/b1.output", .{try data.tasks(a, keep)})));
        try std.testing.expect(util.exists(io, try std.fmt.allocPrint(a, "{s}/hook.txt", .{try data.tmpDir(a, keep)})));
        try std.testing.expect(util.exists(io, try std.fmt.allocPrint(a, "{s}/sessionstart-hook-0.sh", .{try data.sessionEnvDir(a, keep)})));
    }
    try std.testing.expect(util.exists(io, shared_perm));
    try std.testing.expect(util.exists(io, qoder_file));

    // Delete session "one" by UUID (now index 2 after "two" was deleted).
    const del_uuid = (try deleteSession(a, io, data, "/w", one)).deleted;
    try std.testing.expect(std.mem.startsWith(u8, del_uuid, "Deleted session 2: older ("));
    try std.testing.expect(!util.exists(io, try data.transcript(a, one)));
    try std.testing.expect(util.exists(io, try data.transcript(a, three)));

    // Symlink guard on lock file: refuses deletion without touching the external target.
    const external = try std.fs.path.join(a, &.{ root, "outside" });
    const sentinel = try std.fs.path.join(a, &.{ external, "keep.txt" });
    try util.writeFile(io, sentinel, "precious");
    Io.Dir.cwd().deleteFile(io, try data.lock(a, three)) catch {};
    try Io.Dir.cwd().symLink(io, sentinel, try data.lock(a, three), .{});
    const bad_lock = try deleteSession(a, io, data, "/w", "1");
    try std.testing.expect(std.mem.startsWith(u8, bad_lock.failed, "Failed to delete session: invalid lock path"));
    try std.testing.expect(util.exists(io, try data.transcript(a, three)));
    try Io.Dir.cwd().deleteFile(io, try data.lock(a, three));

    // Symlink guard: a symlinked tmp dir inside zig-home never deletes the external target.
    try Io.Dir.cwd().deleteTree(io, try data.tmpDir(a, three));
    try Io.Dir.cwd().symLink(io, external, try data.tmpDir(a, three), .{});
    const del_sym = (try deleteSession(a, io, data, "/w", "1")).deleted;
    try std.testing.expect(std.mem.startsWith(u8, del_sym, "Deleted session 1: newest ("));
    try std.testing.expect(util.exists(io, sentinel));
    try std.testing.expect(!util.exists(io, try data.transcript(a, three)));

    // withinRoot handles root "/" and trailing slashes.
    try std.testing.expect(withinRoot("/projects/-w", "/"));
    try std.testing.expect(withinRoot("/a/b", "/a/"));
    try std.testing.expect(!withinRoot("/ab/c", "/a"));
}

test "delete-session: UUID matching is case-insensitive" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{
        .root = try std.fs.path.join(a, &.{ root, "zig-home" }),
        .project = try std.fs.path.join(a, &.{ root, "zig-home", "projects", "-w" }),
    };
    const lower = "a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d";
    const upper = "A1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D";
    const mixed = "a1B2c3D4-e5F6-4a7B-8c9D-0e1F2a3B4c5D";

    for ([_][]const u8{ upper, mixed }) |query| {
        const line = try std.fmt.allocPrint(a, "{{\"type\":\"user\",\"uuid\":\"41111111-2222-4333-8444-555555555555\",\"cwd\":\"/w\",\"message\":{{\"content\":\"hi\"}}}}\n{{\"type\":\"custom-title\",\"sessionId\":\"{s}\",\"customTitle\":\"Case Session\"}}\n", .{lower});
        const tr = try data.transcript(a, lower);
        try util.writeFile(io, tr, line);
        try Io.Dir.cwd().setTimestamps(io, tr, .{ .modify_timestamp = .init(.{ .nanoseconds = 100 * std.time.ns_per_s }) });
        try util.writeFile(io, try std.fmt.allocPrint(a, "{s}/out.txt", .{try data.toolResults(a, lower)}), "res");

        const del = (try deleteSession(a, io, data, "/w", query)).deleted;
        try std.testing.expect(std.mem.startsWith(u8, del, "Deleted session 1: Case Session ("));
        try std.testing.expect(!util.exists(io, tr));
        try std.testing.expect(!util.exists(io, try data.sessionDir(a, lower)));
    }
}
