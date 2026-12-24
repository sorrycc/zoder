//! Credentials for MCP servers, in the file that QC keeps them in: a list for
//! all servers, readable only by the user. A credential belongs to the name,
//! address and headers of a server, so that a changed address never gets an old
//! token. Locks, names and rules for older entries follow QC
//! (`mcp/oauth-token-storage.ts`, `mcp/oauthCredentialIdentity.ts`), because
//! both programs may refresh the same token. Blocking.

const Store = @This();

const std = @import("std");
const json = @import("../../base/json.zig");
const util = @import("../../base/util.zig");
const url_mod = @import("../url.zig");
const Server = @import("../config.zig").Server;
const Cancel = @import("../../runtime/Cancel.zig");
const DirLock = @import("../../runtime/DirLock.zig");
const DataPaths = @import("../../config/paths.zig").DataPaths;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_file_bytes = 16 << 20;
pub const lock_wait_ms = 8_000;
const stale_ms = 30_000;
/// Longer than a dead holder is waited for: a token that was refreshed but not
/// saved is lost for both programs.
const write_wait_ms = stale_ms + 5_000;
/// What only this program knows about a credential. QC drops it when it saves.
const own_key = "_zoder";

/// With this set to `true`, QC keeps the credentials encrypted elsewhere.
pub const encrypted_env = "QODER_FORCE_ENCRYPTED_FILE_STORAGE";
pub const encrypted_message = "the credentials of qodercli are encrypted (" ++ encrypted_env ++ "), which zoder cannot read";

io: Io,
/// `mcp-oauth-tokens.json`
file: []const u8,
/// The directory for locks of single credentials.
locks: []const u8,
encrypted: bool = false,

pub fn init(a: Allocator, io: Io, data: DataPaths, env: *const std.process.Environ.Map) Allocator.Error!Store {
    return .{ .io = io, .file = try data.oauthTokens(a), .locks = try data.oauthLocks(a), .encrypted = std.mem.eql(u8, util.getenv(env, encrypted_env), "true") };
}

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

    pub fn sameToken(c: *const Credential, other: *const Credential) bool {
        return std.mem.eql(u8, c.access_token, other.access_token) and std.mem.eql(u8, c.refresh_token, other.refresh_token);
    }
};

// ---- names ------------------------------------------------------------------

pub const Identity = struct {
    /// `<name>|<16 hex digits>`; only the name for entries of old versions.
    key: []const u8,
    name: []const u8,
    url: []const u8,

    /// Whether an entry under the bare name was made for this server.
    fn owns(id: *const Identity, a: Allocator, entry: json.Value) Allocator.Error!bool {
        if (!std.mem.eql(u8, json.str(entry, "serverName"), id.name)) return false;
        const url = json.str(entry, "mcpServerUrl");
        // Recorded as written in the configuration, with variables.
        if (url.len == 0 or hasVariable(url)) return true;
        return std.mem.eql(u8, try normalized(a, url), id.url);
    }

    fn matches(id: *const Identity, a: Allocator, entry: json.Value) Allocator.Error!bool {
        return std.mem.eql(u8, json.str(entry, "serverName"), id.key) or try id.owns(a, entry);
    }
};

fn hasVariable(s: []const u8) bool {
    for (s, 0..) |ch, i| if (ch == '$' and i + 1 < s.len and (s[i + 1] == '{' or s[i + 1] == '_' or std.ascii.isAlphanumeric(s[i + 1]))) return true;
    return false;
}

pub fn identity(a: Allocator, s: *const Server) Allocator.Error!Identity {
    const url = try normalized(a, s.url);
    const headers = try a.dupe([2][]const u8, s.headers);
    std.mem.sort([2][]const u8, headers, {}, struct {
        fn less(_: void, x: [2][]const u8, y: [2][]const u8) bool {
            return std.mem.lessThan(u8, x[0], y[0]);
        }
    }.less);
    // The text that QC hashes: JSON with sorted keys.
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "{\"headers\":{");
    for (headers, 0..) |x, i| try text.print(a, "{s}{s}:{s}", .{ if (i > 0) "," else "", try json.quote(a, x[0]), try json.quote(a, x[1]) });
    // A server that is only guessed to be an old one may turn out to be new.
    try text.print(a, "}},\"type\":\"{s}\",\"url\":{s}}}", .{ if (s.kind == .sse and !s.guessed) "sse" else "http", try json.quote(a, url) });
    return .{ .key = try std.fmt.allocPrint(a, "{s}|{s}", .{ s.name, &digest(text.items) }), .name = try a.dupe(u8, s.name), .url = url };
}

fn digest(text: []const u8) [16]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &out, .{});
    return std.fmt.bytesToHex(out[0..8].*, .lower);
}

/// As `new URL` writes it, without the fragment and slashes at the end.
fn normalized(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const url = util.trimSpace(raw);
    const p = try url_mod.parse(a, url) orelse return url;
    const path = std.mem.trimEnd(u8, p.path, "/");
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, try p.origin(a));
    try escape(a, &out, if (path.len == 0) "/" else path, "\"<>`{}^");
    try escape(a, &out, p.query, "\"<>'");
    return out.items;
}

fn escape(a: Allocator, out: *std.ArrayList(u8), text: []const u8, special: []const u8) Allocator.Error!void {
    for (text) |ch| if (ch < 0x80 and std.mem.findScalar(u8, special, ch) == null) try out.append(a, ch) else try out.print(a, "%{X:0>2}", .{ch});
}

// ---- the file ---------------------------------------------------------------

pub const Loaded = union(enum) {
    none,
    ok: Credential,
    /// Why the file is not used; for stderr.
    refused: []const u8,
};

const File = union(enum) { none, list: []const json.Value, damaged, refused: []const u8 };

fn read(s: *const Store, a: Allocator) Allocator.Error!File {
    const file = try std.fmt.allocPrintSentinel(a, "{s}", .{s.file}, 0);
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
    if (st.size > max_file_bytes) return .damaged;
    const buf = try a.alloc(u8, @intCast(st.size));
    const n = f.readPositionalAll(s.io, buf, 0) catch return .damaged;
    const v = json.parsePreserveNumbers(a, buf[0..n]) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .damaged;
    return if (v == .array) .{ .list = v.array.items } else .damaged;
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

/// The entry for `id`: under its key, or an older one that was made for it.
fn pick(a: Allocator, list_: []const json.Value, id: *const Identity) Allocator.Error!?json.Value {
    var old: ?json.Value = null;
    var i = list_.len;
    while (i > 0) { // the last of several counts
        i -= 1;
        if (std.mem.eql(u8, json.str(list_[i], "serverName"), id.key)) return list_[i];
        if (old == null and try id.owns(a, list_[i])) old = list_[i];
    }
    return old;
}

fn fromEntry(v: json.Value) Credential {
    const t = json.get(v, "token") orelse json.Value.null;
    const own = json.get(v, own_key) orelse json.Value.null;
    const secret = json.str(own, "clientSecret");
    return .{
        .server_name = json.str(v, "serverName"),
        .server_url = json.str(v, "mcpServerUrl"),
        .issuer = json.strOr(t, "issuer", json.str(v, "issuer")),
        .token_url = json.str(v, "tokenUrl"),
        .client_id = json.str(v, "clientId"),
        .client_secret = secret,
        .auth_method = json.strOr(own, "authMethod", if (secret.len > 0) "post" else "none"),
        .resource = json.strOr(v, "resource", json.str(v, "mcpServerUrl")),
        .scope = json.str(t, "scope"),
        .pending_scope = json.str(own, "pendingScope"),
        .access_token = json.str(t, "accessToken"),
        .refresh_token = json.str(t, "refreshToken"),
        .token_type = json.strOr(t, "tokenType", "Bearer"),
        .expires_at = number(t, "expiresAt"),
        .updated_at = number(v, "updatedAt"),
    };
}

/// QC computes times, so they can have a fraction.
fn number(v: json.Value, key: []const u8) i64 {
    const x: f64 = switch (json.get(v, key) orelse return 0) {
        .integer => |n| return n,
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return 0,
        else => return 0,
    };
    return if (x >= 0 and x < 1e15) @trunc(x) else 0;
}

fn toEntry(s: *const Store, a: Allocator, id: *const Identity, c: *const Credential) Allocator.Error!json.Value {
    const text = struct {
        fn f(x: []const u8) ?[]const u8 {
            return if (x.len > 0) x else null;
        }
    }.f;
    var token = json.emptyObject();
    try json.put(a, &token, "accessToken", .{ .string = c.access_token });
    if (c.refresh_token.len > 0) try json.put(a, &token, "refreshToken", .{ .string = c.refresh_token });
    if (c.expires_at > 0) try json.put(a, &token, "expiresAt", .{ .integer = c.expires_at });
    try json.put(a, &token, "tokenType", .{ .string = c.token_type });
    if (c.scope.len > 0) try json.put(a, &token, "scope", .{ .string = c.scope });
    if (c.issuer.len > 0) try json.put(a, &token, "issuer", .{ .string = c.issuer });
    var out = json.emptyObject();
    try json.put(a, &out, "serverName", .{ .string = id.key });
    try json.put(a, &out, "token", token);
    for ([_]struct { []const u8, ?[]const u8 }{ .{ "clientId", text(c.client_id) }, .{ "tokenUrl", text(c.token_url) }, .{ "mcpServerUrl", text(id.url) }, .{ "resource", text(c.resource) }, .{ "issuer", text(c.issuer) } }) |x|
        if (x[1]) |y| try json.put(a, &out, x[0], .{ .string = y });
    try json.put(a, &out, "updatedAt", .{ .integer = Io.Clock.real.now(s.io).toMilliseconds() });
    if (c.client_secret.len > 0 or c.pending_scope.len > 0) {
        var own = json.emptyObject();
        if (c.client_secret.len > 0) try json.put(a, &own, "clientSecret", .{ .string = c.client_secret });
        if (c.client_secret.len > 0) try json.put(a, &own, "authMethod", .{ .string = c.auth_method });
        if (c.pending_scope.len > 0) try json.put(a, &own, "pendingScope", .{ .string = c.pending_scope });
        try json.put(a, &out, own_key, own);
    }
    return out;
}

// ---- one credential ---------------------------------------------------------

pub fn load(s: *const Store, a: Allocator, id: *const Identity) Allocator.Error!Loaded {
    if (s.encrypted) return .none;
    switch (try s.read(a)) {
        // A damaged file is as good as none, but it is not replaced.
        .none, .damaged => return .none,
        .refused => |why| return .{ .refused = why },
        .list => |l| {
            const c = fromEntry(try pick(a, l, id) orelse return .none);
            return if (c.access_token.len > 0) .{ .ok = c } else .none;
        },
    }
}

pub const Saved = enum {
    ok,
    /// The store has another token than expected; nothing was written.
    changed,
    /// There was nothing to remove.
    none,
    failed,
};

/// With `expected`, only when that is still what is stored; one without a
/// token stands for nothing.
pub fn save(s: *const Store, a: Allocator, id: *const Identity, c: *const Credential, expected: ?*const Credential) Allocator.Error!Saved {
    return s.replace(a, id, c, expected);
}

pub fn remove(s: *const Store, a: Allocator, id: *const Identity, expected: ?*const Credential) Allocator.Error!Saved {
    return s.replace(a, id, null, expected);
}

fn replace(s: *const Store, a: Allocator, id: *const Identity, c: ?*const Credential, expected: ?*const Credential) Allocator.Error!Saved {
    // QC would take an entry without a token for one.
    if (s.encrypted or (c != null and c.?.access_token.len == 0)) return .failed;
    if (c == null and try s.read(a) == .none) return .none; // leaves no directories behind
    const by_name = try s.lockCredential(a, "write", id.name, write_wait_ms, null) orelse return .failed;
    defer by_name.release();
    const whole = DirLock.acquire(a, s.io, s.file, .{ .stale_ms = stale_ms, .heartbeat = true }, write_wait_ms, null) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .failed;
    const lock_ = whole orelse return .failed;
    defer lock_.release();

    const old = switch (try s.read(a)) {
        .none => &.{},
        .list => |l| l,
        .damaged, .refused => return .failed,
    };
    if (expected) |x| {
        const now: Credential = if (try pick(a, old, id)) |v| fromEntry(v) else .{};
        if (!now.sameToken(x)) return .changed;
    }
    var next = json.emptyArray(a);
    for (old) |v| if (!try id.matches(a, v)) try json.push(&next, v);
    const removed = next.array.items.len < old.len;
    if (c) |x| try json.push(&next, try s.toEntry(a, id, x)) else if (!removed) return .none;
    if (!lock_.held() or !by_name.held()) return .failed;
    if (next.array.items.len == 0) {
        Io.Dir.cwd().deleteFile(s.io, s.file) catch return .failed;
        return .ok;
    }
    const text = try json.stringifyOpts(a, next, .{ .sort_keys = false, .pretty = true });
    s.write(a, text) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .failed;
    return .ok;
}

fn write(s: *const Store, a: Allocator, text: []const u8) !void {
    const temporary = try std.fmt.allocPrint(a, "{s}.{x}.tmp", .{ s.file, @as(u64, @bitCast(util.nowNs(s.io))) });
    const cwd = Io.Dir.cwd();
    const f = try cwd.createFile(s.io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer cwd.deleteFile(s.io, temporary) catch {};
    {
        defer f.close(s.io);
        try f.writeStreamingAll(s.io, text);
        try f.sync(s.io);
    }
    try cwd.rename(temporary, cwd, s.file, s.io);
}

/// Everything that was saved for servers called `name`.
pub fn list(s: *const Store, a: Allocator, name: []const u8) Allocator.Error![]const Identity {
    var out: std.ArrayList(Identity) = .empty;
    if (s.encrypted) return &.{};
    const all = switch (try s.read(a)) {
        .list => |l| l,
        else => return &.{},
    };
    for (all) |v| {
        const key = json.str(v, "serverName");
        const rest = if (std.mem.startsWith(u8, key, name)) key[name.len..] else continue;
        if (rest.len != 0 and (rest.len != 17 or rest[0] != '|')) continue;
        try out.append(a, .{ .key = key, .name = name, .url = try normalized(a, json.str(v, "mcpServerUrl")) });
    }
    return out.items;
}

// ---- locks ------------------------------------------------------------------

pub const Lock = DirLock;

/// Held while a token is refreshed or replaced. Waits for other processes.
/// null: they took too long, or nothing can be locked here.
pub fn lock(s: *const Store, a: Allocator, id: *const Identity, wait_ms: i64, cancel: *const Cancel) Allocator.Error!?Lock {
    return s.lockCredential(a, "refresh", id.key, wait_ms, cancel);
}

fn lockCredential(s: *const Store, a: Allocator, purpose: []const u8, name: []const u8, wait_ms: i64, cancel: ?*const Cancel) Allocator.Error!?Lock {
    @import("../../tools/spill.zig").createPrivateDir(s.io, s.locks) catch return null;
    const file = try std.fmt.allocPrint(a, "{s}/{s}-{s}", .{ s.locks, purpose, &digest(name) });
    return DirLock.acquire(a, s.io, file, .{ .stale_ms = stale_ms, .heartbeat = true }, wait_ms, cancel) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else null;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    threaded: Io.Threaded,
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    s: Store,

    fn init(x: *Fixture) !void {
        x.* = .{ .threaded = .init(testing.allocator, .{}), .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{}), .s = undefined };
        const a = x.arena.allocator();
        const root = try x.tmp.dir.realPathFileAlloc(testing.io, ".", a);
        x.s = .{ .io = x.threaded.io(), .file = try std.fmt.allocPrint(a, "{s}/mcp-oauth-tokens.json", .{root}), .locks = try std.fmt.allocPrint(a, "{s}/mcp-oauth-locks", .{root}) };
    }

    fn deinit(x: *Fixture) void {
        x.tmp.cleanup();
        x.arena.deinit();
        x.threaded.deinit();
    }

    fn put(x: *Fixture, text: []const u8) !void {
        try x.tmp.dir.writeFile(testing.io, .{ .sub_path = "mcp-oauth-tokens.json", .data = text, .flags = .{ .permissions = .fromMode(0o600) } });
    }
};

const test_server: Server = .{ .name = "My server", .scope = .user, .source = "", .kind = .http, .url = "https://H.example/mcp/", .headers = &.{ .{ "b", "2" }, .{ "a", "1" } } };

test "oauth store: names are those of QC" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Computed with QC's mcpOAuthCredentialIdentity.
    const id = try identity(a, &test_server);
    try testing.expectEqualStrings("My server|" ++ qc_digest, id.key);
    try testing.expectEqualStrings("https://h.example/mcp", id.url);
    var other = test_server;
    other.url = " https://h.example:443/mcp#x ";
    other.headers = &.{ .{ "a", "1" }, .{ "b", "2" } };
    try testing.expectEqualStrings(id.key, (try identity(a, &other)).key);
    other.headers = &.{.{ "a", "1" }};
    try testing.expect(!std.mem.eql(u8, id.key, (try identity(a, &other)).key));
    const Case = [2][]const u8;
    for ([_]Case{ .{ "https://h", "https://h/" }, .{ "https://h/?a=1", "https://h/?a=1" }, .{ "https://h//", "https://h/" }, .{ "https://h/x?", "https://h/x?" }, .{ "https://h/a^b|c`{}", "https://h/a%5Eb|c%60%7B%7D" }, .{ "http://h:8080/a/", "http://h:8080/a" }, .{ "https://h/é?q='", "https://h/%C3%A9?q=%27" }, .{ "$URL", "$URL" } }) |x|
        try testing.expectEqualStrings(x[1], try normalized(a, x[0]));
}
const qc_digest = "f428b80cb600f3e9";

test "oauth store" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    const a = x.arena.allocator();
    const io = x.s.io;
    const s = &x.s;
    const id = try identity(a, &test_server);
    const never: Cancel = .{};
    try testing.expect(try s.load(a, &id) == .none and try s.remove(a, &id, null) == .none);
    const l = (try s.lock(a, &id, 0, &never)).?;
    try testing.expect(try s.lock(a, &id, 60, &never) == null);
    try testing.expectEqual(.ok, try s.save(a, &id, &.{ .access_token = "secret", .refresh_token = "r", .expires_at = 5, .client_secret = "c", .auth_method = "basic", .pending_scope = "more", .issuer = "i" }, null));
    l.release();
    (try s.lock(a, &id, 0, &never)).?.release();
    const c = (try s.load(a, &id)).ok;
    try testing.expect(std.mem.eql(u8, c.access_token, "secret") and c.expires_at == 5 and c.updated_at > 0 and c.expired(5) and !c.expired(4));
    try testing.expect(std.mem.eql(u8, c.client_secret, "c") and std.mem.eql(u8, c.auth_method, "basic") and std.mem.eql(u8, c.pending_scope, "more") and std.mem.eql(u8, c.issuer, "i"));
    const cwd = Io.Dir.cwd();
    try testing.expectEqual(0o600, (try cwd.statFile(io, s.file, .{})).permissions.toMode() & 0o777);
    try testing.expectEqual(0o700, (try cwd.statFile(io, s.locks, .{})).permissions.toMode() & 0o777);
    try testing.expectEqual(1, (try s.list(a, "My server")).len);
    try testing.expectEqual(0, (try s.list(a, "My")).len);

    // Somebody else was faster.
    try testing.expectEqual(.changed, try s.save(a, &id, &.{ .access_token = "late" }, &.{ .access_token = "older" }));
    try testing.expect(try s.remove(a, &id, &.{ .access_token = "older" }) == .changed);
    try testing.expectEqual(.ok, try s.save(a, &id, &.{ .access_token = "new" }, &c));

    const z = try std.fmt.allocPrintSentinel(a, "{s}", .{s.file}, 0);
    try testing.expectEqual(0, std.c.chmod(z.ptr, 0o644));
    try testing.expect(std.mem.find(u8, (try s.load(a, &id)).refused, "chmod 600") != null);
    try testing.expectEqual(.failed, try s.save(a, &id, &c, null));
    try testing.expectEqual(.failed, try s.remove(a, &id, null)); // still there
    try testing.expectEqual(0, std.c.chmod(z.ptr, 0o600));
    try testing.expect(try s.remove(a, &id, null) == .ok and try s.remove(a, &id, null) == .none);
    try testing.expect(!util.exists(io, s.file)); // the last one
    try cwd.symLink(io, "target", s.file, .{});
    try testing.expect(try s.load(a, &id) == .refused);
    try cwd.deleteFile(io, s.file);
    try x.put("[{\"serv");
    try testing.expect(try s.load(a, &id) == .none);
    try testing.expectEqual(.failed, try s.save(a, &id, &c, null));
    s.encrypted = true;
    try testing.expectEqual(.failed, try s.save(a, &id, &c, null));
}

test "oauth store: an old kind of server has another name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const id = try identity(arena.allocator(), &.{ .name = "s", .scope = .user, .source = "", .kind = .sse, .url = "http://h:80/x" });
    try testing.expectEqualStrings("s|db4ccaa80b1bad64", id.key); // from QC, too
}

test "oauth store: entries of QC" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    const a = x.arena.allocator();
    const s = &x.s;
    const id = try identity(a, &test_server);
    const other = "{\"serverName\":\"other|0123456789abcdef\",\"token\":{\"accessToken\":\"o\",\"expiresAt\":1e3},\"updatedAt\":1.5,\"new\":[1]}";
    // Under the bare name, as old versions wrote it.
    try x.put("[" ++ other ++ ",{\"serverName\":\"My server\",\"mcpServerUrl\":\"https://h.example/mcp/\",\"clientId\":\"id\",\"tokenUrl\":\"T\",\"issuer\":\"I\",\"token\":{\"accessToken\":\"old\",\"refreshToken\":\"r\",\"tokenType\":\"Bearer\",\"expiresAt\":99.5,\"issuer\":\"I\"},\"updatedAt\":1}]");
    const c = (try s.load(a, &id)).ok;
    try testing.expect(c.refreshable() and c.expires_at == 99 and std.mem.eql(u8, c.auth_method, "none"));
    try testing.expectEqual(1, (try s.list(a, "My server")).len);
    try testing.expectEqual(.ok, try s.save(a, &id, &.{ .access_token = "new" }, &c));
    const text = util.readFile(a, s.io, s.file, 9999).?;
    const v = try json.parse(a, text);
    try testing.expectEqual(2, v.array.items.len);
    try testing.expectEqualStrings(id.key, json.str(v.array.items[1], "serverName"));
    try testing.expect(std.mem.find(u8, text, "1e3") != null and std.mem.find(u8, text, "\"new\"") != null);
    // One for another address is not touched.
    try x.put("[{\"serverName\":\"My server\",\"mcpServerUrl\":\"https://elsewhere/\",\"token\":{\"accessToken\":\"e\"}}]");
    try testing.expect(try s.load(a, &id) == .none and try s.remove(a, &id, null) == .none);
    try testing.expectEqual(.ok, try s.save(a, &id, &.{ .access_token = "new" }, &.{}));
    try testing.expectEqual(2, (try s.list(a, "My server")).len);
}
