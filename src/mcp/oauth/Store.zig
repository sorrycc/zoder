//! Credentials for MCP servers: one file each, readable only by the user, with
//! a lock beside it. A credential belongs to the name, address and headers of
//! a server, so that a changed address never gets an old token. Blocking.

const Store = @This();

const std = @import("std");
const json = @import("../../base/json.zig");
const util = @import("../../base/util.zig");
const url_mod = @import("../url.zig");
const names = @import("../names.zig");
const Server = @import("../config.zig").Server;
const Cancel = @import("../../runtime/Cancel.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const version = 1;
const max_file_bytes = 256 << 10;
pub const lock_wait_ms = 8_000;

io: Io,
/// `<data root>/mcp-oauth`
dir: []const u8,

pub const Credential = struct {
    server_name: []const u8 = "",
    server_url: []const u8 = "",
    issuer: []const u8 = "",
    token_url: []const u8 = "",
    client_id: []const u8 = "",
    client_secret: []const u8 = "",
    /// `none`, `post` or `basic`.
    auth_method: []const u8 = "none",
    resource: []const u8 = "",
    scope: []const u8 = "",
    /// Rights that a call was missing; asked for at the next sign-in.
    pending_scope: []const u8 = "",
    access_token: []const u8 = "",
    refresh_token: []const u8 = "",
    token_type: []const u8 = "Bearer",
    /// Milliseconds since 1970; 0 when it is not known.
    expires_at: i64 = 0,
    updated_at: i64 = 0,

    pub fn refreshable(c: *const Credential) bool {
        return c.refresh_token.len > 0 and c.issuer.len > 0 and c.token_url.len > 0 and c.client_id.len > 0;
    }

    pub fn expired(c: *const Credential, now_ms: i64) bool {
        return c.expires_at > 0 and now_ms >= c.expires_at;
    }

    pub fn clone(c: *const Credential, a: Allocator) Allocator.Error!Credential {
        var out = c.*;
        inline for (@typeInfo(Credential).@"struct".field_names) |f| {
            if (@TypeOf(@field(out, f)) == []const u8) @field(out, f) = try a.dupe(u8, @field(c, f));
        }
        return out;
    }
};

/// Names the files of a server: something to recognize, and a hash that
/// depends on what identifies it.
pub fn key(a: Allocator, s: *const Server) Allocator.Error![]const u8 {
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    const url = try normalized(a, s.url);
    const headers = try a.dupe([2][]const u8, s.headers);
    std.mem.sort([2][]const u8, headers, {}, struct {
        fn less(_: void, x: [2][]const u8, y: [2][]const u8) bool {
            return std.mem.lessThan(u8, x[0], y[0]);
        }
    }.less);
    var parts: std.ArrayList([]const u8) = .empty;
    // An older server may be found behind the same address later.
    try parts.appendSlice(a, &.{ s.name, if (s.kind == .sse and !s.guessed) "sse" else "http", url });
    for (headers) |x| try parts.appendSlice(a, &x);
    for (parts.items) |p| {
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, p.len, .little);
        h.update(&len);
        h.update(p);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.allocPrint(a, "{s}-{x}", .{ try slug(a, s.name), digest[0..8] });
}

fn slug(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const s = try names.segment(a, name);
    return if (s.len == 0) "u" else s[0..@min(s.len, 64)];
}

fn normalized(a: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const p = try url_mod.parse(a, url) orelse return url;
    const path = std.mem.trimEnd(u8, p.path, "/");
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ try p.origin(a), if (path.len == 0) "/" else path, p.query });
}

fn fileOf(s: *const Store, a: Allocator, k: []const u8) Allocator.Error![:0]const u8 {
    return std.fmt.allocPrintSentinel(a, "{s}/{s}.json", .{ s.dir, k }, 0);
}

pub const Loaded = union(enum) {
    none,
    ok: Credential,
    /// Why the file is not used; for stderr.
    refused: []const u8,
};

pub fn load(s: *const Store, a: Allocator, k: []const u8) Allocator.Error!Loaded {
    const file = try s.fileOf(a, k);
    // Not through a link, and not somebody else's.
    const fd = std.c.open(file.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true });
    if (fd < 0) return switch (std.c.errno(fd)) {
        .NOENT, .NOTDIR => .none,
        else => |e| .{ .refused = try std.fmt.allocPrint(a, "{s} cannot be read ({t})", .{ file, e }) },
    };
    const f: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer f.close(s.io);
    const st = f.stat(s.io) catch return .{ .refused = try std.fmt.allocPrint(a, "{s} cannot be read", .{file}) };
    if (st.kind != .file or !owned(fd)) return .{ .refused = try std.fmt.allocPrint(a, "{s} does not belong to this user", .{file}) };
    if (st.permissions.toMode() & 0o077 != 0) return .{ .refused = try std.fmt.allocPrint(a, "{s} can be read by others; run: chmod 600 '{s}'", .{ file, file }) };
    if (st.size > max_file_bytes) return .none;
    const buf = try a.alloc(u8, @intCast(st.size));
    const n = f.readPositionalAll(s.io, buf, 0) catch return .none;
    // A damaged file is as good as none, but it is not deleted.
    const v = json.parseOrNull(a, buf[0..n]) orelse return .none;
    if (v != .object) return .none;
    var out: Credential = .{};
    inline for (@typeInfo(Credential).@"struct".field_names) |name| {
        const x = json.get(v, name) orelse json.Value.null;
        switch (@TypeOf(@field(out, name))) {
            i64 => if (x == .integer) {
                @field(out, name) = x.integer;
            },
            else => if (x == .string) {
                @field(out, name) = x.string;
            },
        }
    }
    return if (out.access_token.len > 0 or out.pending_scope.len > 0) .{ .ok = out } else .none;
}

fn owned(fd: std.c.fd_t) bool {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var x: linux.Statx = undefined;
        return linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true }, &x)) == .SUCCESS and x.mask.UID and x.uid == linux.geteuid();
    }
    var st: std.c.Stat = undefined;
    return std.c.fstat(fd, &st) == 0 and st.uid == std.c.geteuid();
}

/// Whether a later version of this program wrote the file.
fn newer(s: *const Store, a: Allocator, k: []const u8) Allocator.Error!bool {
    const text = util.readFile(a, s.io, try s.fileOf(a, k), max_file_bytes) orelse return false;
    return json.int(json.parseOrNull(a, text) orelse .null, "version") > version;
}

/// While the lock is held. False: it could not be written.
pub fn save(s: *const Store, a: Allocator, k: []const u8, c: *const Credential) Allocator.Error!bool {
    if (try s.newer(a, k)) return false;
    var v = try json.object(a, .{ .version = version });
    inline for (@typeInfo(Credential).@"struct".field_names) |name| {
        const x = @field(c, name);
        try json.put(a, &v, name, if (@TypeOf(x) == i64) .{ .integer = x } else .{ .string = x });
    }
    try json.put(a, &v, "updated_at", .{ .integer = Io.Clock.real.now(s.io).toMilliseconds() });
    const text = try json.stringifyOpts(a, v, .{ .sort_keys = false });
    s.write(a, k, text) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
    return true;
}

fn write(s: *const Store, a: Allocator, k: []const u8, text: []const u8) !void {
    const file = try s.fileOf(a, k);
    const temporary = try std.fmt.allocPrint(a, "{s}/.{s}.{x}.tmp", .{ s.dir, k, @as(u64, @bitCast(util.nowNs(s.io))) });
    const cwd = Io.Dir.cwd();
    {
        const f = try cwd.createFile(s.io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        defer f.close(s.io);
        errdefer cwd.deleteFile(s.io, temporary) catch {};
        try f.writeStreamingAll(s.io, text);
        try f.sync(s.io);
    }
    errdefer cwd.deleteFile(s.io, temporary) catch {};
    try cwd.rename(temporary, cwd, file, s.io);
}

/// While the lock is held. False: there was none.
pub fn remove(s: *const Store, a: Allocator, k: []const u8) Allocator.Error!bool {
    if (Io.Dir.cwd().deleteFile(s.io, try s.fileOf(a, k))) |_| return true else |_| return false;
}

/// Keys of everything that was saved for servers called `name`.
pub fn list(s: *const Store, a: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const start = try std.fmt.allocPrint(a, "{s}-", .{try slug(a, name)});
    var dir = Io.Dir.cwd().openDir(s.io, s.dir, .{ .iterate = true }) catch return &.{};
    defer dir.close(s.io);
    var it = dir.iterate();
    while (it.next(s.io) catch null) |e| {
        if (!std.mem.startsWith(u8, e.name, start) or !std.mem.endsWith(u8, e.name, ".json")) continue;
        const k = e.name[0 .. e.name.len - ".json".len];
        if (k.len != start.len + 16) continue;
        const own = try a.dupe(u8, k);
        // Different names can look alike here.
        const same = switch (try s.load(a, own)) {
            .ok => |c| std.mem.eql(u8, c.server_name, name),
            else => true,
        };
        if (same) try out.append(a, own);
    }
    return out.items;
}

pub const Lock = struct {
    file: Io.File,
    io: Io,

    pub fn release(l: Lock) void {
        l.file.close(l.io);
    }
};

/// Waits for other processes. null: they took too long, or nothing can be
/// locked here.
pub fn lock(s: *const Store, a: Allocator, k: []const u8, wait_ms: i64, cancel: *const Cancel) Allocator.Error!?Lock {
    const locks = try std.fmt.allocPrint(a, "{s}/locks", .{s.dir});
    @import("../../tools/spill.zig").createPrivateDir(s.io, s.dir) catch return null;
    @import("../../tools/spill.zig").createPrivateDir(s.io, locks) catch return null;
    const file = Io.Dir.cwd().createFile(s.io, try std.fmt.allocPrint(a, "{s}/{s}.lock", .{ locks, k }), .{ .truncate = false, .permissions = .fromMode(0o600) }) catch return null;
    const until = util.monoMs(s.io) + wait_ms;
    while (true) {
        if (file.tryLock(s.io, .exclusive) catch true) return .{ .file = file, .io = s.io }; // or the file system has no locks
        if (util.monoMs(s.io) >= until) break;
        cancel.sleep(s.io, 50) catch break;
    }
    file.close(s.io);
    return null;
}

test "oauth store" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const s: Store = .{ .io = io, .dir = try std.fmt.allocPrint(a, "{s}/mcp-oauth", .{try tmp.dir.realPathFileAlloc(io, ".", a)}) };
    const server: Server = .{ .name = "My server", .scope = .user, .source = "", .kind = .http, .url = "https://H.example/mcp/", .headers = &.{ .{ "b", "2" }, .{ "a", "1" } } };
    const k = try key(a, &server);
    try testing.expect(std.mem.startsWith(u8, k, "My_server-") and k.len == "My_server-".len + 16);
    var other = server;
    other.url = "https://h.example:443/mcp#x";
    other.headers = &.{ .{ "a", "1" }, .{ "b", "2" } };
    try testing.expectEqualStrings(k, try key(a, &other));
    other.headers = &.{.{ "a", "1" }};
    try testing.expect(!std.mem.eql(u8, k, try key(a, &other)));

    const never: Cancel = .{};
    try testing.expect(try s.load(a, k) == .none);
    const l = (try s.lock(a, k, 0, &never)).?;
    try testing.expect(try s.lock(a, k, 60, &never) == null);
    try testing.expect(try s.save(a, k, &.{ .server_name = "My server", .access_token = "secret", .expires_at = 5 }));
    l.release();
    (try s.lock(a, k, 0, &never)).?.release();
    const c = (try s.load(a, k)).ok;
    try testing.expect(std.mem.eql(u8, c.access_token, "secret") and c.expires_at == 5 and c.updated_at > 0 and c.expired(5) and !c.expired(4));
    const file = try s.fileOf(a, k);
    const cwd = Io.Dir.cwd();
    try testing.expectEqual(0o600, (try cwd.statFile(io, file, .{})).permissions.toMode() & 0o777);
    try testing.expectEqual(0o700, (try cwd.statFile(io, s.dir, .{})).permissions.toMode() & 0o777);
    try testing.expectEqual(1, (try s.list(a, "My server")).len);
    try testing.expectEqual(0, (try s.list(a, "My.server")).len);

    try testing.expectEqual(0, std.c.chmod(file.ptr, 0o644));
    try testing.expect(std.mem.find(u8, (try s.load(a, k)).refused, "chmod 600") != null);
    try testing.expect(try s.remove(a, k) and !try s.remove(a, k));
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/target", .{s.dir}), .data = "{\"access_token\":\"x\"}", .flags = .{ .permissions = .fromMode(0o600) } });
    try cwd.symLink(io, "target", file, .{});
    try testing.expect(try s.load(a, k) == .refused);
    try testing.expect(try s.remove(a, k));
    // Written by a later version: read, but not replaced.
    try cwd.writeFile(io, .{ .sub_path = file, .data = "{\"version\":2,\"access_token\":\"x\"}", .flags = .{ .permissions = .fromMode(0o600) } });
    try testing.expectEqualStrings("x", (try s.load(a, k)).ok.access_token);
    try testing.expect(!try s.save(a, k, &.{ .access_token = "y" }));
    try cwd.writeFile(io, .{ .sub_path = file, .data = "{\"acc", .flags = .{ .permissions = .fromMode(0o600) } });
    try testing.expect(try s.load(a, k) == .none);
}
