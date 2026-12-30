//! Environment that SessionStart hooks prepare for later commands: each hook
//! gets a file to write `export` lines to. The files are read in jobs and kept
//! in memory, so that asking for the script touches no file. Follows QC
//! `core/hooks/sessionEnvironment.ts`.

const std = @import("std");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_script_bytes = 1 << 20;
const max_age_ms = 7 * 24 * 60 * 60 * 1000;

const SessionEnv = @This();

pub const Key = struct {
    priority: u8,
    index: usize,
};

gpa: Allocator,
/// `<data>/session-env`
root: []const u8,
session_id: []const u8,
/// From a program that started this one, see `QODER_ENV_FILE`.
inherited: []const u8 = "",
/// By event priority and hook number (SessionStart before FileChanged, matching QC).
scripts: std.AutoArrayHashMapUnmanaged(Key, []const u8) = .empty,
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
        keys: []const Key,
        pub fn lessThan(ctx: @This(), x: usize, y: usize) bool {
            const a = ctx.keys[x];
            const b = ctx.keys[y];
            return if (a.priority != b.priority) a.priority < b.priority else a.index < b.index;
        }
    }{ .keys = s.scripts.keys() });
    for (s.scripts.values()) |x| {
        const text = util.trimSpace(x);
        if (text.len > 0) try out.print(s.gpa, "{s}\n", .{text});
    }
    return out.toOwnedSlice(s.gpa);
}

fn eventPriority(event: c.HookEvent) u8 {
    return switch (event) {
        .Setup => 0,
        .SessionStart => 1,
        .CwdChanged => 2,
        .FileChanged => 3,
        else => 99,
    };
}

fn eventPrefix(event: c.HookEvent) []const u8 {
    return switch (event) {
        .Setup => "setup",
        .SessionStart => "sessionstart",
        .CwdChanged => "cwdchanged",
        .FileChanged => "filechanged",
        else => "hook",
    };
}

/// Main thread. Remembers what SessionStart hook number `index` wrote.
pub fn set(s: *SessionEnv, index: usize, text: []const u8) Allocator.Error!void {
    return s.setFor(.SessionStart, index, text);
}

/// Main thread. Remembers what hook `index` of `event` wrote.
pub fn setFor(s: *SessionEnv, event: c.HookEvent, index: usize, text: []const u8) Allocator.Error!void {
    const own = try s.gpa.dupe(u8, text);
    errdefer s.gpa.free(own);
    const slot = try s.scripts.getOrPut(s.gpa, .{ .priority = eventPriority(event), .index = index });
    if (slot.found_existing) s.gpa.free(slot.value_ptr.*);
    slot.value_ptr.* = own;
    if (s.joined) |x| s.gpa.free(x);
    s.joined = null;
}

pub fn path(s: *const SessionEnv, a: Allocator, index: usize) Allocator.Error![]const u8 {
    return s.pathFor(a, .SessionStart, index);
}

pub fn pathFor(s: *const SessionEnv, a: Allocator, event: c.HookEvent, index: usize) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}/{s}/{s}-hook-{d}.sh", .{ s.root, s.session_id, eventPrefix(event), index });
}

/// Unique per-call path for concurrent events (such as fire-and-forget `CwdChanged` / `FileChanged`).
pub fn pathForCall(s: *const SessionEnv, a: Allocator, event: c.HookEvent, index: usize, call_id: ?[]const u8) Allocator.Error![]const u8 {
    if (event == .FileChanged or event == .CwdChanged) if (call_id) |id| {
        return std.fmt.allocPrint(a, "{s}/{s}/{s}-hook-{d}-{s}.sh", .{ s.root, s.session_id, eventPrefix(event), index, id });
    };
    return s.pathFor(a, event, index);
}

/// Main thread. Clears `CwdChanged` and `FileChanged` environment entries when
/// the working directory changes, preserving `Setup` and `SessionStart` exports.
/// Matches QC `clearCwdEnvFiles`.
pub fn clearCwd(s: *SessionEnv, io: Io) void {
    const cwd_prio = eventPriority(.CwdChanged);
    const file_prio = eventPriority(.FileChanged);
    var i: usize = s.scripts.count();
    while (i > 0) {
        i -= 1;
        const k = s.scripts.keys()[i];
        if (k.priority == cwd_prio or k.priority == file_prio) {
            s.gpa.free(s.scripts.values()[i]);
            s.scripts.swapRemoveAt(i);
        }
    }
    if (s.joined) |x| {
        s.gpa.free(x);
        s.joined = null;
    }
    const dir_path = std.fs.path.join(s.gpa, &.{ s.root, s.session_id }) catch return;
    defer s.gpa.free(dir_path);
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, ".sh")) continue;
        if (std.mem.startsWith(u8, e.name, "cwdchanged-hook-") or std.mem.startsWith(u8, e.name, "filechanged-hook-")) {
            dir.deleteFile(io, e.name) catch {};
        }
    }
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
    const base = util.basename(file);
    const is_per_call = std.mem.startsWith(u8, base, "filechanged-hook-") or std.mem.startsWith(u8, base, "cwdchanged-hook-");
    defer if (is_per_call) Io.Dir.cwd().deleteFile(io, file) catch {};
    if (ok) return util.readFile(a, io, file, max_script_bytes) orelse "";
    if (!is_per_call) {
        const f = Io.Dir.cwd().createFile(io, file, .{ .truncate = true, .permissions = .fromMode(0o600) }) catch return "";
        f.close(io);
    }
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
    try s.setFor(.CwdChanged, 0, "export C=3");
    try s.setFor(.FileChanged, 0, "export D=4");
    try std.testing.expectEqualStrings("export A=1\nexport B=2\nexport C=3\nexport D=4\n", s.script("S").?);
    s.clearCwd(io);
    try std.testing.expectEqualStrings("export A=1\nexport B=2\n", s.script("S").?);
    try std.testing.expect(s.script("other") == null);
    try std.testing.expectEqualStrings("", take(a, io, file, false));
    cleanUp(io, a, root, "S");
    try std.testing.expect(!util.exists(io, file));
}
