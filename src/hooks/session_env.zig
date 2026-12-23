//! Environment that SessionStart hooks prepare for later commands: each hook
//! gets a file to write `export` lines to. The files are read in jobs and kept
//! in memory, so that asking for the script touches no file. Follows QC
//! `core/hooks/sessionEnvironment.ts`.

const std = @import("std");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_script_bytes = 1 << 20;
const max_age_ms = 7 * 24 * 60 * 60 * 1000;

const SessionEnv = @This();

gpa: Allocator,
/// `<data>/session-env`
root: []const u8,
session_id: []const u8,
/// From a program that started this one, see `QODER_ENV_FILE`.
inherited: []const u8 = "",
/// By the number of the hook.
scripts: std.AutoArrayHashMapUnmanaged(usize, []const u8) = .empty,
joined: ?[]const u8 = null,

pub fn deinit(s: *SessionEnv) void {
    for (s.scripts.values()) |x| s.gpa.free(x);
    s.scripts.deinit(s.gpa);
    if (s.joined) |x| s.gpa.free(x);
}

/// Main thread. What every command runs first, or null.
pub fn script(s: *SessionEnv, session_id: []const u8) ?[]const u8 {
    if (!std.mem.eql(u8, session_id, s.session_id)) return null;
    if (s.joined == null) s.joined = s.join() catch return null;
    return if (s.joined.?.len > 0) s.joined else null;
}

fn join(s: *SessionEnv) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(s.gpa);
    const inherited = util.trimSpace(s.inherited);
    if (inherited.len > 0) try out.print(s.gpa, "{s}\n", .{inherited});
    s.scripts.sort(struct {
        keys: []const usize,
        pub fn lessThan(ctx: @This(), x: usize, y: usize) bool {
            return ctx.keys[x] < ctx.keys[y];
        }
    }{ .keys = s.scripts.keys() });
    for (s.scripts.values()) |x| {
        const text = util.trimSpace(x);
        if (text.len > 0) try out.print(s.gpa, "{s}\n", .{text});
    }
    return out.toOwnedSlice(s.gpa);
}

/// Main thread. Remembers what hook number `index` wrote.
pub fn set(s: *SessionEnv, index: usize, text: []const u8) Allocator.Error!void {
    const own = try s.gpa.dupe(u8, text);
    errdefer s.gpa.free(own);
    const slot = try s.scripts.getOrPut(s.gpa, index);
    if (slot.found_existing) s.gpa.free(slot.value_ptr.*);
    slot.value_ptr.* = own;
    if (s.joined) |x| s.gpa.free(x);
    s.joined = null;
}

pub fn path(s: *const SessionEnv, a: Allocator, index: usize) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}/{s}/sessionstart-hook-{d}.sh", .{ s.root, s.session_id, index });
}

// ---- in jobs ----------------------------------------------------------------

/// Creates the empty file, readable only by the user.
pub fn create(io: Io, file: []const u8) !void {
    const dir = util.dirname(file);
    Io.Dir.cwd().createDirPath(io, util.dirname(dir)) catch {};
    Io.Dir.cwd().createDir(io, dir, .fromMode(0o700)) catch |e| if (e != error.PathAlreadyExists) return e;
    const f = try Io.Dir.cwd().createFile(io, file, .{ .truncate = true, .permissions = .fromMode(0o600) });
    f.close(io);
}

/// What a hook wrote. A hook that failed leaves nothing.
pub fn take(a: Allocator, io: Io, file: []const u8, ok: bool) []const u8 {
    if (ok) return util.readFile(a, io, file, max_script_bytes) orelse "";
    const f = Io.Dir.cwd().createFile(io, file, .{ .truncate = true, .permissions = .fromMode(0o600) }) catch return "";
    f.close(io);
    return "";
}

/// Removes the files of this session and of sessions that never ended.
pub fn cleanUp(io: Io, a: Allocator, root: []const u8, session_id: ?[]const u8) void {
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    if (session_id) |id| dir.deleteTree(io, id) catch {};
    var old: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory) continue;
        const st = dir.statFile(io, e.name, .{}) catch continue;
        const age = @divTrunc(util.nowNs(io) - @as(i64, @intCast(st.mtime.nanoseconds)), std.time.ns_per_ms);
        if (age > max_age_ms) old.append(a, a.dupe(u8, e.name) catch return) catch return;
    }
    for (old.items) |name| dir.deleteTree(io, name) catch {};
}

test "hooks session env" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, "{s}/session-env", .{try tmp.dir.realPathFileAlloc(io, ".", a)});
    var s: SessionEnv = .{ .gpa = std.testing.allocator, .root = root, .session_id = "S" };
    defer s.deinit();
    try std.testing.expect(s.script("S") == null);
    const file = try s.path(a, 1);
    try create(io, file);
    try util.writeFile(io, file, "export B=2\n");
    try s.set(1, take(a, io, file, true));
    try s.set(0, " export A=1 ");
    try std.testing.expectEqualStrings("export A=1\nexport B=2\n", s.script("S").?);
    try std.testing.expect(s.script("other") == null);
    try std.testing.expectEqualStrings("", take(a, io, file, false));
    cleanUp(io, a, root, "S");
    try std.testing.expect(!util.exists(io, file));
}
