//! A lock that qodercli understands: the directory `<file>.lock`, made and
//! removed as `proper-lockfile` does. Its time of change says that the holder
//! is alive; one that was not touched for `stale_ms` may be taken over.
//! Blocking. Works between processes and between threads.

const DirLock = @This();

const std = @import("std");
const util = @import("../base/util.zig");
const Cancel = @import("Cancel.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Options = struct {
    /// Both sides must agree on it.
    stale_ms: i64,
    /// For work that may take longer than half of `stale_ms`.
    heartbeat: bool = false,
};

pub const Error = error{ OutOfMemory, Failed };

const max_pause_ms = 100;

a: Allocator,
io: Io,
dir: []const u8,
/// The time of the directory when it was last ours.
mtime: i96,
beat: ?*Beat = null,

const Beat = struct {
    io: Io,
    dir: []const u8,
    every_ms: i64,
    stop: Io.Event = .unset,
    /// Of the thread until it is joined.
    mtime: i96,
    lost: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn run(b: *Beat) void {
        while (true) {
            if (b.stop.waitTimeout(b.io, .{ .duration = .{ .raw = .fromMilliseconds(b.every_ms), .clock = .awake } })) |_| return else |e| if (e != error.Timeout) return;
            const now = timeOf(b.io, b.dir) orelse return b.lost.store(true, .release);
            if (now != b.mtime) return b.lost.store(true, .release);
            Io.Dir.cwd().setTimestamps(b.io, b.dir, .{ .modify_timestamp = .now }) catch continue;
            b.mtime = timeOf(b.io, b.dir) orelse return b.lost.store(true, .release);
        }
    }
};

fn timeOf(io: Io, dir: []const u8) ?i96 {
    return (Io.Dir.cwd().statFile(io, dir, .{}) catch return null).mtime.nanoseconds;
}

/// One attempt. null: somebody else has it. The directory of `file` must
/// exist. `a` is used again by `release`.
pub fn tryAcquire(a: Allocator, io: Io, file: []const u8, o: Options) Error!?DirLock {
    const dir = try std.fmt.allocPrint(a, "{s}.lock", .{file});
    errdefer a.free(dir);
    if (!try make(io, dir, o.stale_ms)) {
        a.free(dir);
        return null;
    }
    errdefer Io.Dir.cwd().deleteDir(io, dir) catch {};
    var out: DirLock = .{ .a = a, .io = io, .dir = dir, .mtime = timeOf(io, dir) orelse return error.Failed };
    if (o.heartbeat) {
        const b = try a.create(Beat);
        errdefer a.destroy(b);
        b.* = .{ .io = io, .dir = dir, .every_ms = @divTrunc(o.stale_ms, 2), .mtime = out.mtime };
        b.thread = std.Thread.spawn(.{}, Beat.run, .{b}) catch return error.Failed;
        out.beat = b;
    }
    return out;
}

/// Waits for others, like qodercli with pauses that grow. null: they took too
/// long, or `cancel` was set.
pub fn acquire(a: Allocator, io: Io, file: []const u8, o: Options, wait_ms: i64, cancel: ?*const Cancel) Error!?DirLock {
    const until = util.monoMs(io) + wait_ms;
    var pause: u64 = 5;
    const never: Cancel = .{};
    while (true) {
        if (try tryAcquire(a, io, file, o)) |l| return l;
        if (util.monoMs(io) >= until) return null;
        (cancel orelse &never).sleep(io, pause) catch return null;
        pause = @min(pause * 2, max_pause_ms);
    }
}

fn make(io: Io, dir: []const u8, stale_ms: i64) Error!bool {
    if (try create(io, dir)) return true;
    // Gone in the meantime: one more attempt.
    const then = timeOf(io, dir) orelse return create(io, dir);
    const age = @divTrunc(@as(i96, util.nowNs(io)) - then, std.time.ns_per_ms);
    if (age <= stale_ms) return false;
    Io.Dir.cwd().deleteDir(io, dir) catch |e| if (e != error.FileNotFound) return error.Failed;
    return create(io, dir);
}

fn create(io: Io, dir: []const u8) Error!bool {
    Io.Dir.cwd().createDir(io, dir, .default_dir) catch |e| return if (e == error.PathAlreadyExists) false else error.Failed;
    return true;
}

/// Whether nobody took it over. Ask before something is replaced.
pub fn held(l: *const DirLock) bool {
    if (l.beat) |b| return !b.lost.load(.acquire);
    return timeOf(l.io, l.dir) == l.mtime;
}

pub fn release(l: *const DirLock) void {
    var mtime = l.mtime;
    if (l.beat) |b| {
        b.stop.set(l.io);
        b.thread.join();
        mtime = b.mtime;
        l.a.destroy(b);
    }
    // Otherwise it belongs to somebody else now.
    if (timeOf(l.io, l.dir) == mtime) Io.Dir.cwd().deleteDir(l.io, l.dir) catch {};
    l.a.free(l.dir);
}

test "dir lock: one holder, stale ones are replaced, live ones are not" {
    const t = std.testing;
    var threaded: Io.Threaded = .init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(arena.allocator(), "{s}/x", .{try tmp.dir.realPathFileAlloc(io, ".", arena.allocator())});
    const dir = try std.fmt.allocPrint(arena.allocator(), "{s}.lock", .{file});

    const one = (try tryAcquire(t.allocator, io, file, .{ .stale_ms = 10_000 })).?;
    try t.expect(one.held());
    try t.expect(try tryAcquire(t.allocator, io, file, .{ .stale_ms = 10_000 }) == null);
    try t.expect(try acquire(t.allocator, io, file, .{ .stale_ms = 10_000 }, 30, null) == null);
    one.release();
    try t.expect(!util.exists(io, dir));

    // The holder died long ago.
    const dead = (try tryAcquire(t.allocator, io, file, .{ .stale_ms = 10_000 })).?;
    try Io.Dir.cwd().setTimestamps(io, dir, .{ .modify_timestamp = .init(.{ .nanoseconds = 5 * std.time.ns_per_s }) });
    const next = (try tryAcquire(t.allocator, io, file, .{ .stale_ms = 10_000 })).?;
    try t.expect(!dead.held() and next.held());
    dead.release(); // must leave the new one alone
    try t.expect(next.held());
    next.release();

    // Longer than `stale_ms`, but alive.
    const long = (try tryAcquire(t.allocator, io, file, .{ .stale_ms = 200, .heartbeat = true })).?;
    try t.expect(try acquire(t.allocator, io, file, .{ .stale_ms = 200 }, 500, null) == null);
    try t.expect(long.held());
    long.release();
    try t.expect(!util.exists(io, dir));
}
