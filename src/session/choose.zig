//! Decides which session a run uses, from `--session-id`, `--continue`,
//! `--resume` and `--fork-session`. Blocking; runs before the session starts.

const std = @import("std");
const ids = @import("../base/ids.zig");
const util = @import("../base/util.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const resume_mod = @import("resume.zig");
const store = @import("store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Options = struct {
    session_id: ?[]const u8 = null,
    latest: bool = false,
    /// An id or a number from the list; "" when the flag had no value.
    wanted: ?[]const u8 = null,
    fork: bool = false,
    /// Whether this run writes the session.
    persist: bool = true,
};

pub const Choice = struct {
    id: []const u8,
    /// The conversation so far; null for a new session.
    loaded: ?resume_mod.Loaded = null,
    /// Where `loaded` comes from when it is copied to a new session.
    source: ?[]const u8 = null,
    /// Held when an existing file is continued.
    lock: ?Io.File = null,
};

pub const Result = union(enum) {
    ok: Choice,
    /// Text for stderr.
    fail: []const u8,
};

pub fn choose(a: Allocator, io: Io, data: DataPaths, cwd: []const u8, o: Options) Allocator.Error!Result {
    const resuming = o.latest or o.wanted != null;
    if (o.fork and !resuming) return .{ .fail = "--fork-session must be used with --continue or --resume." };
    if (o.session_id) |id| {
        if (resuming and !o.fork) return .{ .fail = "--session-id can only be used with --continue or --resume when --fork-session is also specified." };
        if (!ids.isUuid(id)) return .{ .fail = "Invalid session ID. Must be a valid UUID." };
        if (util.exists(io, try data.transcript(a, id))) return .{ .fail = try std.fmt.allocPrint(a, "Session ID {s} is already in use.", .{id}) };
    }
    const fresh = o.session_id orelse blk: {
        const id = ids.newUuid(io);
        break :blk try a.dupe(u8, &id);
    };
    if (!resuming) return .{ .ok = .{ .id = fresh } };

    const id = if (o.latest) blk: {
        const sessions = try resume_mod.list(a, io, data, cwd);
        if (sessions.len == 0) return .{ .fail = "No conversation found to continue" };
        break :blk sessions[0].id;
    } else blk: {
        if (util.trimSpace(o.wanted.?).len == 0) return .{ .fail = "Error resuming session: --resume requires a session identifier outside interactive mode." };
        break :blk try resume_mod.find(a, io, data, cwd, util.trimSpace(o.wanted.?)) orelse return unknown(a, cwd, o.wanted.?);
    };
    // A copy only reads, so another process may go on with the original.
    const lock = if (o.fork or !o.persist) null else store.takeLock(io, try data.lock(a, id)) catch |e| switch (e) {
        error.Busy => return .{ .fail = try std.fmt.allocPrint(a, "Session {s} is in use by another qodercli-zig process.", .{id}) },
        error.Failed => null,
    };
    const loaded = resume_mod.load(a, io, try data.transcript(a, id)) catch |e| {
        if (lock) |f| f.close(io);
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotFound => unknown(a, cwd, id),
            error.TooLarge => .{ .fail = "Error resuming session: the session is larger than 512 MiB. Start a new one instead." },
        };
    };
    return .{ .ok = .{ .id = if (o.fork) fresh else id, .loaded = loaded, .source = if (o.fork) id else null, .lock = lock } };
}

fn unknown(a: Allocator, cwd: []const u8, wanted: []const u8) Allocator.Error!Result {
    return .{ .fail = try std.fmt.allocPrint(a, "Error resuming session: Invalid session identifier \"{s}\".\n  Searched current project:\n    - {s}\n  Use --list-sessions to see available sessions.", .{ wanted, cwd }) };
}

/// What `--list-sessions` prints.
pub fn listing(a: Allocator, io: Io, data: DataPaths, cwd: []const u8) Allocator.Error![]const u8 {
    const sessions = try resume_mod.list(a, io, data, cwd);
    if (sessions.len == 0) return "No previous sessions found for this project.";
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "\nAvailable sessions for this project ({d}):\n", .{sessions.len});
    const now = Io.Clock.real.now(io).toMilliseconds();
    for (sessions, 1..) |s, i| {
        const title = if (util.utf16Len(s.title) > max_title) try std.fmt.allocPrint(a, "{s}...", .{util.truncateUtf16(s.title, max_title - 3)}) else s.title;
        try out.print(a, "  {d}. ", .{i});
        // One line per session.
        for (title) |ch| try out.append(a, if (ch < ' ') ' ' else ch);
        try out.print(a, " ({s}) [{s}]\n", .{ try age(a, now - s.mtime_ms), s.id });
    }
    return out.items;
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
