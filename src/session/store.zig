//! A session log that also goes to disk. The conversation stays in memory;
//! lines are encoded on the main thread and written, in order, by one job at a
//! time. When the disk fails the session goes on in memory only.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const MemoryLog = @import("memory.zig").MemoryLog;
const transcript = @import("transcript.zig");
const repairPairs = @import("resume.zig").repairPairs;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const batch_bytes = 1 << 20;
const batch_ms = 100;

/// Serializes writes to one file. Main thread, except for the job.
const Writer = struct {
    rt: *c.Runtime,
    path: []const u8,
    lock_path: ?[]const u8,
    /// Fail when the file exists already.
    exclusive: bool,
    file: ?Io.File = null,
    lock: ?Io.File = null,
    pending: std.ArrayList(u8) = .empty,
    writing: std.ArrayList(u8) = .empty,
    busy: bool = false,
    timer: ?c.Runtime.TimerId = null,
    /// Bytes appended and written since the start.
    appended: u64 = 0,
    written: u64 = 0,
    waiting: std.ArrayList(struct { until: u64, cont: c.Runtime.Cont }) = .empty,
    broken: ?[]const u8 = null,
    problem: []const u8 = "",
    /// Told once about the first failure.
    on_broken: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, reason: []const u8) void } = null,
    failed_name: []const u8 = "",

    fn append(w: *Writer, bytes: []const u8) error{OutOfMemory}!void {
        if (w.broken != null) return;
        try w.pending.appendSlice(w.rt.gpa, bytes);
        w.appended += bytes.len;
        if (w.pending.items.len >= batch_bytes) return w.flush();
        if (w.timer == null and !w.busy) w.timer = try w.rt.after(batch_ms, .{ .ctx = w, .func = onTimer });
    }

    fn onTimer(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const w: *Writer = @ptrCast(@alignCast(ctx.?));
        w.timer = null;
        w.flush();
    }

    /// `cont` runs once everything appended so far is written.
    fn barrier(w: *Writer, cont: c.Runtime.Cont) void {
        if (w.broken != null) return w.rt.complete(cont, .{ .ok = false });
        if (w.written == w.appended) return w.rt.complete(cont, .{});
        w.waiting.append(w.rt.gpa, .{ .until = w.appended, .cont = cont }) catch return w.rt.complete(cont, .{ .ok = false });
        w.flush();
    }

    fn flush(w: *Writer) void {
        if (w.busy or w.pending.items.len == 0) return;
        if (w.timer) |t| w.rt.cancelTimer(t);
        w.timer = null;
        std.mem.swap(std.ArrayList(u8), &w.pending, &w.writing);
        w.busy = true;
        w.rt.spawn(.{ .ctx = w, .func = done }, job, w) catch {
            w.busy = false;
            w.fail("OutOfMemory");
        };
    }

    fn job(_: Allocator, w: *Writer) c.Runtime.Result {
        w.write() catch |e| return .{ .ok = false, .text = @errorName(e) };
        return .{};
    }

    fn write(w: *Writer) !void {
        const io = w.rt.io;
        if (w.file == null) try w.open();
        try w.file.?.writeStreamingAll(io, w.writing.items);
    }

    fn open(w: *Writer) !void {
        const io = w.rt.io;
        const cwd = Io.Dir.cwd();
        _ = try cwd.createDirPathStatus(io, util.dirname(w.path), .fromMode(0o700));
        if (w.lock_path) |p| if (w.lock == null) {
            w.lock = try takeLock(io, p);
        };
        const file = try cwd.createFile(io, w.path, .{ .exclusive = w.exclusive, .truncate = false, .read = true, .permissions = .fromMode(0o600) });
        errdefer file.close(io);
        // Always at the end, also behind another program's bytes.
        const O_APPEND: c_int = @bitCast(@as(std.posix.O, .{ .APPEND = true }));
        _ = std.c.fcntl(file.handle, std.c.F.SETFL, O_APPEND);
        const size = try file.length(io);
        if (size > 0) {
            // The last line of a killed process may be cut off.
            var last: [1]u8 = undefined;
            if (try file.readPositionalAll(io, &last, size - 1) == 1 and last[0] != '\n') try file.writeStreamingAll(io, "\n");
        }
        w.file = file;
    }

    fn done(ctx: ?*anyopaque, _: *c.Runtime, r: c.Runtime.Result) void {
        const w: *Writer = @ptrCast(@alignCast(ctx.?));
        w.busy = false;
        w.written += w.writing.items.len;
        w.writing.clearRetainingCapacity();
        if (w.writing.capacity > batch_bytes) w.writing.clearAndFree(w.rt.gpa);
        if (!r.ok) return w.fail(r.text);
        var kept: usize = 0;
        for (w.waiting.items) |x| {
            if (x.until <= w.written) {
                w.rt.complete(x.cont, .{});
            } else {
                w.waiting.items[kept] = x;
                kept += 1;
            }
        }
        w.waiting.shrinkRetainingCapacity(kept);
        if (kept > 0 or w.pending.items.len >= batch_bytes) {
            w.flush();
        } else if (w.pending.items.len > 0 and w.timer == null) {
            w.timer = w.rt.after(batch_ms, .{ .ctx = w, .func = onTimer }) catch return w.flush();
        }
    }

    /// Nobody waits for the disk any more.
    fn fail(w: *Writer, reason: []const u8) void {
        if (w.broken == null) {
            w.broken = "";
            if (w.on_broken) |x| x.func(x.ctx, reason);
        }
        w.pending.clearRetainingCapacity();
        for (w.waiting.items) |x| w.rt.complete(x.cont, .{ .ok = false });
        w.waiting.clearRetainingCapacity();
    }

    fn deinit(w: *Writer) void {
        std.debug.assert(!w.busy);
        if (w.timer) |t| w.rt.cancelTimer(t);
        // Bytes that no barrier asked for.
        if (w.broken == null and w.pending.items.len > 0) {
            std.mem.swap(std.ArrayList(u8), &w.pending, &w.writing);
            w.write() catch {};
        }
        if (w.file) |f| f.close(w.rt.io);
        if (w.lock) |f| f.close(w.rt.io);
        w.pending.deinit(w.rt.gpa);
        w.writing.deinit(w.rt.gpa);
        w.waiting.deinit(w.rt.gpa);
    }
};

pub const LockError = error{ Busy, Failed };

/// The lock ends with the process, however it ends. The file stays: deleting
/// it would race with others that open it.
pub fn takeLock(io: Io, path: []const u8) LockError!Io.File {
    const file = Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .permissions = .fromMode(0o600) }) catch return error.Failed;
    const locked = file.tryLock(io, .exclusive) catch return file; // the file system has no locks
    if (!locked) {
        file.close(io);
        return error.Busy;
    }
    return file;
}

pub const Options = struct {
    header: transcript.Header,
    /// null keeps the conversation in memory only.
    path: ?[]const u8 = null,
    lock_path: ?[]const u8 = null,
    /// Already taken, for a session that is resumed.
    lock: ?Io.File = null,
    /// Continue an existing file.
    existing: bool = false,
};

pub const Store = struct {
    rt: *c.Runtime,
    memory: MemoryLog,
    header: transcript.Header,
    writer: ?Writer = null,
    /// While a fork is copied: where its messages came from.
    copying_from: ?[]const u8 = null,

    /// Strings in `o` must outlive the store.
    pub fn init(s: *Store, rt: *c.Runtime, o: Options) void {
        s.* = .{ .rt = rt, .memory = .init(rt), .header = o.header };
        if (o.path) |p| s.writer = .{ .rt = rt, .path = p, .lock_path = o.lock_path, .lock = o.lock, .exclusive = !o.existing };
    }

    /// No write may be running: wait for a barrier first.
    pub fn deinit(s: *Store) void {
        if (s.writer) |*w| w.deinit();
        s.memory.deinit();
    }

    pub fn onBroken(s: *Store, ctx: *anyopaque, func: *const fn (*anyopaque, []const u8) void) void {
        if (s.writer) |*w| w.on_broken = .{ .ctx = ctx, .func = func };
    }

    pub fn log(s: *Store) c.SessionLog {
        return .{ .ptr = s, .vtable = &.{ .append = append, .barrier = barrier, .messages = messages, .tip = tip, .mark = mark } };
    }

    fn cast(ptr: *anyopaque) *Store {
        return @ptrCast(@alignCast(ptr));
    }

    fn append(ptr: *anyopaque, e: c.Entry) c.SessionLog.Error!void {
        const s = cast(ptr);
        try s.memory.log().vtable.append(&s.memory, e);
        try s.write(e, null);
    }

    fn write(s: *Store, e: c.Entry, source: ?c.Uuid) error{OutOfMemory}!void {
        const w = if (s.writer) |*w| w else return;
        if (w.broken != null) return;
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        var out: std.ArrayList(u8) = .empty;
        try transcript.encode(arena.allocator(), s.header, e, if (source) |u| .{ .session_id = s.copying_from.?, .uuid = u } else null, &out);
        try w.append(out.items);
    }

    /// Adds a message that is on disk already.
    pub fn restore(s: *Store, e: c.Entry) error{OutOfMemory}!void {
        try s.memory.log().vtable.append(&s.memory, e);
    }

    /// Adds a message of another session under a new uuid.
    pub fn copy(s: *Store, e: c.Entry, source: c.Uuid) error{OutOfMemory}!void {
        try s.memory.log().vtable.append(&s.memory, e);
        try s.write(e, source);
    }

    /// Writes a record that is not a message.
    pub fn note(s: *Store, fields: anytype) error{OutOfMemory}!void {
        const w = if (s.writer) |*w| w else return;
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        var out: std.ArrayList(u8) = .empty;
        try transcript.record(arena.allocator(), try json.object(arena.allocator(), fields), &out);
        try w.append(out.items);
    }

    fn barrier(ptr: *anyopaque, cont: c.Runtime.Cont) void {
        const s = cast(ptr);
        if (s.writer) |*w| w.barrier(cont) else s.rt.complete(cont, .{});
    }

    fn messages(ptr: *anyopaque, a: Allocator, leaf: ?c.Uuid) c.SessionLog.Error![]const c.Message {
        const m = &cast(ptr).memory;
        // Calls that a crash interrupted have no result.
        return repairPairs(a, try m.log().vtable.messages(m, a, leaf));
    }

    fn tip(ptr: *anyopaque) ?c.Uuid {
        const m = &cast(ptr).memory;
        return m.log().vtable.tip(m);
    }

    /// Records which message the conversation ends with. Until then a new
    /// chain, as after compaction, does not count.
    fn mark(ptr: *anyopaque, boundary: ?c.Uuid) c.SessionLog.Error!void {
        const s = cast(ptr);
        const leaf = tip(ptr) orelse return;
        try s.note(.{
            .type = "active-leaf",
            .sessionId = s.header.session_id,
            .leafUuid = @as([]const u8, &leaf),
            .explicit = true,
            .compactBoundaryUuid = @as(?[]const u8, if (boundary) |*b| b else null),
            .timestamp = std.Io.Clock.real.now(s.rt.io).toMilliseconds(),
        });
    }

    /// The file with the conversation, when there is one.
    pub fn path(s: *const Store) ?[]const u8 {
        const w = s.writer orelse return null;
        return if (w.broken == null) w.path else null;
    }
};

// ---- child agents -----------------------------------------------------------

/// `a` and 16 hexadecimal digits; safe in a file name.
pub fn validAgentId(id: []const u8) bool {
    if (id.len != 17 or id[0] != 'a') return false;
    for (id[1..]) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return false;
    return true;
}

/// The transcript of a child agent, next to that of its session.
pub const Sidechain = struct {
    store: Store,
    arena: std.heap.ArenaAllocator,
    closed: bool = false,
    on_closed: c.Runtime.Cont = .{},

    pub fn file(a: Allocator, data: DataPaths, session_id: []const u8, agent_id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/agent-{s}.jsonl", .{ try data.subagents(a, session_id), agent_id });
    }

    /// Creates the file with its first message, or continues it. `data` null
    /// keeps everything in memory.
    pub fn open(rt: *c.Runtime, data: ?DataPaths, header: transcript.Header, agent_id: []const u8) error{ OutOfMemory, InvalidId }!*Sidechain {
        if (!validAgentId(agent_id)) return error.InvalidId;
        const s = try rt.gpa.create(Sidechain);
        errdefer rt.gpa.destroy(s);
        s.* = .{ .store = undefined, .arena = .init(rt.gpa) };
        errdefer s.arena.deinit();
        const a = s.arena.allocator();
        s.store.init(rt, .{
            .header = .{
                .session_id = try a.dupe(u8, header.session_id),
                .cwd = try a.dupe(u8, header.cwd),
                .version = header.version,
                .git_branch = if (header.git_branch) |b| try a.dupe(u8, b) else null,
                .agent_id = try a.dupe(u8, agent_id),
            },
            .path = if (data) |d| try file(a, d, header.session_id, agent_id) else null,
            .existing = true,
        });
        return s;
    }

    pub fn log(s: *Sidechain) c.SessionLog {
        return s.store.log();
    }

    /// Writes what is left, closes the file and frees the object. `cont` runs
    /// once, however often this is called.
    pub fn close(s: *Sidechain, cont: c.Runtime.Cont) void {
        if (s.closed) return;
        s.closed = true;
        s.on_closed = cont;
        const l = s.log();
        l.vtable.barrier(l.ptr, .{ .ctx = s, .func = finish });
    }

    fn finish(ctx: ?*anyopaque, rt: *c.Runtime, r: c.Runtime.Result) void {
        const s: *Sidechain = @ptrCast(@alignCast(ctx.?));
        const cont = s.on_closed;
        s.store.deinit();
        s.arena.deinit();
        rt.gpa.destroy(s);
        rt.complete(cont, .{ .ok = r.ok });
    }
};

// ---- tests ------------------------------------------------------------------

const ids = @import("../base/ids.zig");

fn userEntry(io: Io, parent: ?c.Uuid, comptime text: []const u8) c.Entry {
    return .{ .uuid = ids.newUuid(io), .parent = parent, .timestamp_ms = 1, .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = text } }} } };
}

const Flag = struct {
    done: bool = false,
    ok: bool = false,
    fn cont(f: *Flag) c.Runtime.Cont {
        return .{ .ctx = f, .func = on };
    }
    fn on(ctx: ?*anyopaque, _: *c.Runtime, r: c.Runtime.Result) void {
        const f: *Flag = @ptrCast(@alignCast(ctx.?));
        f.* = .{ .done = true, .ok = r.ok };
    }
};

test "transcript store: barrier, repair of the last line, lock" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "p/s.jsonl" });
    const lock = try std.fs.path.join(a, &.{ root, "p/s.lock" });
    const header: transcript.Header = .{ .session_id = "s", .cwd = "/w", .version = "0" };
    {
        var s: Store = undefined;
        s.init(t.rt, .{ .header = header, .path = path, .lock_path = lock });
        defer s.deinit();
        const l = s.log();
        try std.testing.expect(!util.exists(io, path)); // nothing yet, no file
        try l.vtable.append(l.ptr, userEntry(io, null, "a"));
        try l.vtable.append(l.ptr, userEntry(io, l.vtable.tip(l.ptr), "b"));
        var f: Flag = .{};
        l.vtable.barrier(l.ptr, f.cont());
        try std.testing.expect(!f.done);
        t.rt.pumpUntil(&f.done);
        try std.testing.expect(f.ok);
        try std.testing.expectEqual(2, std.mem.count(u8, util.readFile(a, io, path, 1 << 20).?, "\n"));
        try std.testing.expectError(error.Busy, takeLock(io, lock));
        try std.testing.expectEqual(0o600, (try Io.Dir.cwd().statFile(io, path, .{})).permissions.toMode() & 0o777);
        try l.vtable.append(l.ptr, userEntry(io, l.vtable.tip(l.ptr), "c")); // written by deinit
    }
    (try takeLock(io, lock)).close(io);
    const text = util.readFile(a, io, path, 1 << 20).?;
    try std.testing.expectEqual(3, std.mem.count(u8, text, "\n"));
    // A process died in the middle of a line.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text[0 .. text.len - 10] });
    {
        var s: Store = undefined;
        s.init(t.rt, .{ .header = header, .path = path, .existing = true });
        defer s.deinit();
        const l = s.log();
        try l.vtable.append(l.ptr, userEntry(io, null, "d"));
    }
    const repaired = util.readFile(a, io, path, 1 << 20).?;
    try std.testing.expectEqual(4, std.mem.count(u8, repaired, "\n"));
    try std.testing.expect(std.mem.startsWith(u8, repaired, text[0 .. text.len - 10]));
}

test "transcript store: a broken disk does not stop the session" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    const io = std.testing.io;
    var told: usize = 0;
    var s: Store = undefined;
    s.init(t.rt, .{ .header = .{ .session_id = "s", .cwd = "/w", .version = "0" }, .path = "/dev/null/x/s.jsonl" });
    defer s.deinit();
    s.onBroken(&told, struct {
        fn on(ctx: *anyopaque, _: []const u8) void {
            @as(*usize, @ptrCast(@alignCast(ctx))).* += 1;
        }
    }.on);
    const l = s.log();
    for (0..2) |_| {
        try l.vtable.append(l.ptr, userEntry(io, l.vtable.tip(l.ptr), "a"));
        var f: Flag = .{};
        l.vtable.barrier(l.ptr, f.cont());
        t.rt.pumpUntil(&f.done);
        try std.testing.expect(!f.ok);
    }
    try std.testing.expect(told == 1 and s.path() == null);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(2, (try l.vtable.messages(l.ptr, arena.allocator(), null)).len);
}

test "transcript sidechain" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{ .root = root, .project = try std.fs.path.join(a, &.{ root, "projects/p" }) };
    const header: transcript.Header = .{ .session_id = "s", .cwd = "/w", .version = "0" };
    for ([_][]const u8{ "../x", "a123", "b0123456789abcdef", "a0123456789abcdeF" }) |id| try std.testing.expectError(error.InvalidId, Sidechain.open(t.rt, data, header, id));
    const id = "a0123456789abcdef";
    const s = try Sidechain.open(t.rt, data, header, id);
    const l = s.log();
    try l.vtable.append(l.ptr, userEntry(io, null, "hello"));
    var f: Flag = .{};
    s.close(f.cont());
    t.rt.pumpUntil(&f.done);
    const text = util.readFile(a, io, try Sidechain.file(a, data, "s", id), 1 << 20).?;
    try std.testing.expect(std.mem.find(u8, text, "\"isSidechain\":true,\"agentId\":\"a0123456789abcdef\"") != null);
}
