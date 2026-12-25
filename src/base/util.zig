// Copied from oi dafb92a, MIT (see THIRD_PARTY_NOTICES.md).
//! Small helpers shared across the kernel: ids, time, text shaping, paths.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = std.Io.Dir.path;

/// Nanoseconds since the Unix epoch.
pub fn nowNs(io: Io) i64 {
    return @intCast(Io.Clock.real.now(io).toNanoseconds());
}

/// Milliseconds on a monotonic clock (for deadlines).
pub fn monoMs(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

/// Time-ordered id: prefix + 16 hex digits of the ns timestamp + 8 hex
/// digits of randomness. Lexicographic order is creation order, which keeps
/// `ORDER BY id` meaningful.
pub fn newId(a: Allocator, io: Io, prefix: []const u8) Allocator.Error![]u8 {
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const ts: u64 = @bitCast(nowNs(io));
    return std.fmt.allocPrint(a, "{s}{x:0>16}{x}", .{ prefix, ts, rnd });
}

/// Keeps head and tail of an oversized output so the model sees both the
/// command echo and the final error lines.
pub fn truncateMiddle(a: Allocator, s: []const u8, max_bytes: usize) Allocator.Error![]const u8 {
    if (s.len <= max_bytes) return s;
    var head = max_bytes * 2 / 3;
    const tail = max_bytes - head;
    while (head > 0 and isContinuation(s[head])) head -= 1;
    var start_tail = s.len - tail;
    while (start_tail < s.len and isContinuation(s[start_tail])) start_tail += 1;
    return std.fmt.allocPrint(a, "{s}\n\n[... {d} bytes elided ...]\n\n{s}", .{ s[0..head], start_tail - head, s[start_tail..] });
}

pub fn isContinuation(b: u8) bool {
    return b & 0xC0 == 0x80;
}

/// The first line of `s`, cut to at most `max` bytes on a UTF-8 boundary.
pub fn firstLine(s: []const u8, max: usize) []const u8 {
    const line = if (std.mem.findScalar(u8, s, '\n')) |i| s[0..i] else s;
    return cutUtf8(line, max);
}

/// `s` cut to at most `max` bytes without splitting a UTF-8 sequence.
pub fn cutUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var cut = max;
    while (cut > 0 and isContinuation(s[cut])) cut -= 1;
    return s[0..cut];
}

/// Longest prefix of `s` that is valid UTF-8, contains no NUL or `/`, and fits
/// in `max_bytes` bytes.
pub fn validUtf8Prefix(s: []const u8, max_bytes: usize) []const u8 {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0 or s[i] == '/') break;
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch break;
        if (i + n > s.len or i + n > max_bytes) break;
        _ = std.unicode.utf8Decode(s[i..][0..n]) catch break;
        i += n;
    }
    return s[0..i];
}

/// Sibling temporary file path for `target`. Always valid UTF-8 and at most
/// 142 bytes (and 142 codepoints) for the filename, even when the target name
/// is 255 bytes or contains multibyte or invalid UTF-8 bytes.
pub fn tempPath(a: Allocator, target: []const u8, id: []const u8) Allocator.Error![]u8 {
    const dir = dirname(target);
    const prefix = validUtf8Prefix(basename(target), 100);
    const sep = if (dir.len > 0 and dir[dir.len - 1] == '/') "" else "/";
    const tag = if (id.len > 0) id[0..@min(id.len, 36)] else "0";
    if (prefix.len == 0) {
        return std.fmt.allocPrint(a, "{s}{s}.{s}.tmp", .{ dir, sep, tag });
    }
    return std.fmt.allocPrint(a, "{s}{s}.{s}.{s}.tmp", .{ dir, sep, prefix, tag });
}

/// Length in UTF-16 units, which is what QC calls characters. An invalid byte
/// counts as one.
pub fn utf16Len(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| n += if (isContinuation(b)) 0 else if (b >= 0xf0) 2 else 1;
    return n;
}

/// The start of `s` with at most `max` UTF-16 units, never half a character.
pub fn truncateUtf16(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n: usize = 0;
    for (s, 0..) |b, i| {
        if (isContinuation(b)) continue;
        n += if (b >= 0xf0) 2 else 1;
        if (n > max) return s[0..i];
    }
    return s;
}

test truncateUtf16 {
    try std.testing.expectEqual(4, utf16Len("aé😀"));
    try std.testing.expectEqualStrings("aé", truncateUtf16("aé😀", 3));
    try std.testing.expectEqualStrings("aé😀", truncateUtf16("aé😀", 4));
}

pub fn approxTokens(n_bytes: usize) i64 {
    return @intCast(n_bytes / 4);
}

pub fn trimSpace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

pub fn isJsSpace(cp: u21) bool {
    return switch (cp) {
        0x0009...0x000D,
        0x0020,
        0x00A0,
        0x1680,
        0x2000...0x200A,
        0x2028,
        0x2029,
        0x202F,
        0x205F,
        0x3000,
        0xFEFF,
        => true,
        else => false,
    };
}

/// Trims leading and trailing ECMAScript `String.prototype.trim()` whitespace
/// (`WhiteSpace` + `LineTerminator`). Stops cleanly at invalid UTF-8 bytes.
pub fn trimJsSpace(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[start]) catch break;
        if (start + n > s.len) break;
        const cp = std.unicode.utf8Decode(s[start..][0..n]) catch break;
        if (!isJsSpace(cp)) break;
        start += n;
    }
    var end: usize = s.len;
    while (end > start) {
        var prev = end - 1;
        var steps: usize = 0;
        while (prev > start and isContinuation(s[prev]) and steps < 3) : (steps += 1) prev -= 1;
        const n = std.unicode.utf8ByteSequenceLength(s[prev]) catch break;
        if (prev + n != end) break;
        const cp = std.unicode.utf8Decode(s[prev..end]) catch break;
        if (!isJsSpace(cp)) break;
        end = prev;
    }
    return s[start..end];
}

test "util: trimJsSpace matches ECMAScript String.prototype.trim" {
    try std.testing.expectEqualStrings("", trimJsSpace(""));
    try std.testing.expectEqualStrings("src", trimJsSpace(" \t\r\n\x0b\x0csrc\x0b\x0c "));
    try std.testing.expectEqualStrings("src", trimJsSpace("\u{00A0}\u{1680}\u{2000}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}src\u{3000}\u{00A0}"));
    try std.testing.expectEqualStrings("", trimJsSpace("\u{00A0}\u{3000}\u{FEFF}"));
    // Characters JS trim() does not remove.
    try std.testing.expectEqualStrings("\u{200B}src\u{200B}", trimJsSpace("\u{200B}src\u{200B}"));
    try std.testing.expectEqualStrings("\u{180E}src", trimJsSpace("\u{180E}src"));
    try std.testing.expectEqualStrings("😀", trimJsSpace("\u{00A0}😀\u{3000}"));
    // Invalid UTF-8 bytes are left intact without panicking.
    try std.testing.expectEqualStrings("\xffsrc\x80", trimJsSpace("\u{00A0}\xffsrc\x80\u{3000}"));
}

/// Replaces every occurrence of `needle`.
pub fn replaceAll(a: Allocator, s: []const u8, needle: []const u8, repl: []const u8) Allocator.Error![]const u8 {
    if (needle.len == 0 or std.mem.find(u8, s, needle) == null) return s;
    return std.mem.replaceOwned(u8, a, s, needle, repl);
}

/// Human-readable token count: 950, 4.0k, 1.2M.
pub fn humanTokens(buf: []u8, n: i64) []const u8 {
    const f: f64 = @floatFromInt(n);
    return (if (n >= 1_000_000)
        std.fmt.bufPrint(buf, "{d:.1}M", .{f / 1e6})
    else if (n >= 1000)
        std.fmt.bufPrint(buf, "{d:.1}k", .{f / 1e3})
    else
        std.fmt.bufPrint(buf, "{d}", .{n})) catch "?";
}

/// Human-readable elapsed duration: 450ms, 1.2s, 14s, 2m 15s, 1h 5m.
pub fn humanDuration(buf: []u8, ms_in: i64) []const u8 {
    const ms = @max(ms_in, 0);
    if (ms < 1000) return std.fmt.bufPrint(buf, "{d}ms", .{ms}) catch "?";
    if (ms < 10_000) {
        const secs: f64 = @as(f64, @floatFromInt(ms)) / 1000.0;
        return std.fmt.bufPrint(buf, "{d:.1}s", .{secs}) catch "?";
    }
    if (ms < 60_000) return std.fmt.bufPrint(buf, "{d}s", .{@divTrunc(ms, 1000)}) catch "?";
    if (ms < 3_600_000) {
        const mins = @divTrunc(ms, 60_000);
        const secs = @divTrunc(@mod(ms, 60_000), 1000);
        return (if (secs == 0)
            std.fmt.bufPrint(buf, "{d}m", .{mins})
        else
            std.fmt.bufPrint(buf, "{d}m {d}s", .{ mins, secs })) catch "?";
    }
    const hrs = @divTrunc(ms, 3_600_000);
    const mins = @divTrunc(@mod(ms, 3_600_000), 60_000);
    return (if (mins == 0)
        std.fmt.bufPrint(buf, "{d}h", .{hrs})
    else
        std.fmt.bufPrint(buf, "{d}h {d}m", .{ hrs, mins })) catch "?";
}

// ---- paths ------------------------------------------------------------------

pub fn join(a: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    return path.join(a, parts);
}

pub fn dirname(p: []const u8) []const u8 {
    return path.dirname(p) orelse ".";
}

pub fn basename(p: []const u8) []const u8 {
    return path.basename(p);
}

/// $HOME, or the user profile directory on Windows. Without it, the home
/// directory in the user database, or "/". Never "", which callers would
/// resolve to the working directory and so trust the files of a project.
pub fn homeDir(env: *const std.process.Environ.Map) []const u8 {
    if (builtin.os.tag == .windows) {
        if (env.get("USERPROFILE")) |h| return h;
    }
    if (env.get("HOME")) |h| if (h.len > 0) return h;
    if (builtin.os.tag != .windows) if (std.c.getpwuid(std.c.getuid())) |user| if (user.dir) |dir| {
        const h = std.mem.span(dir);
        if (h.len > 0) return h;
    };
    return "/";
}

test homeDir {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect(path.isAbsolute(homeDir(&env)));
    try env.put("HOME", "");
    try std.testing.expect(path.isAbsolute(homeDir(&env)));
    try env.put("HOME", "/h");
    try std.testing.expectEqualStrings("/h", homeDir(&env));
}

/// The value of an environment variable, "" when unset.
pub fn getenv(env: *const std.process.Environ.Map, name: []const u8) []const u8 {
    return env.get(name) orelse "";
}

/// $XDG_CONFIG_HOME/oi, else ~/.config/oi.
pub fn configHome(a: Allocator, env: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (env.get("XDG_CONFIG_HOME")) |x| if (x.len > 0) return join(a, &.{ x, "oi" });
    return join(a, &.{ homeDir(env), ".config", "oi" });
}

/// $XDG_CACHE_HOME/oi, else ~/.cache/oi.
pub fn cacheHome(a: Allocator, env: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (env.get("XDG_CACHE_HOME")) |x| if (x.len > 0) return join(a, &.{ x, "oi" });
    return join(a, &.{ homeDir(env), ".cache", "oi" });
}

/// The system temporary directory.
pub fn tempDir(env: *const std.process.Environ.Map) []const u8 {
    if (builtin.os.tag == .windows) {
        if (env.get("TEMP")) |t| return t;
        if (env.get("TMP")) |t| return t;
        return "C:\\Windows\\Temp";
    }
    if (env.get("TMPDIR")) |t| if (t.len > 0) return t;
    return "/tmp";
}

/// Reads a whole file relative to the cwd (or absolute); null when it cannot be read.
pub fn readFile(a: Allocator, io: Io, p: []const u8, limit: usize) ?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, p, a, .limited(limit)) catch null;
}

/// Writes a whole file, creating parent directories.
pub fn writeFile(io: Io, p: []const u8, data: []const u8) !void {
    const dir = dirname(p);
    if (dir.len > 0) Io.Dir.cwd().createDirPath(io, dir) catch {};
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = data });
}

pub fn exists(io: Io, p: []const u8) bool {
    Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

/// Whether both paths lead to the same place, also through symbolic links.
pub fn samePath(a: Allocator, io: Io, x: []const u8, y: []const u8) Allocator.Error!bool {
    if (std.mem.eql(u8, x, y)) return true;
    var real: [2][]const u8 = undefined;
    for (&real, [_][]const u8{ x, y }) |*r, p| r.* = Io.Dir.cwd().realPathFileAlloc(io, p, a) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return std.mem.eql(u8, real[0], real[1]);
}

test truncateMiddle {
    const a = std.testing.allocator;
    const s: [100]u8 = @splat('a');
    const t = try truncateMiddle(a, &s, 30);
    defer a.free(t);
    try std.testing.expect(std.mem.find(u8, t, "bytes elided") != null);
    try std.testing.expectEqualStrings("héllo", firstLine("héllo\nworld", 10));
    try std.testing.expectEqualStrings("h", firstLine("héllo", 2));
}

test humanDuration {
    const t = std.testing;
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("0ms", humanDuration(&buf, -5));
    try t.expectEqualStrings("450ms", humanDuration(&buf, 450));
    try t.expectEqualStrings("1.2s", humanDuration(&buf, 1200));
    try t.expectEqualStrings("14s", humanDuration(&buf, 14_900));
    try t.expectEqualStrings("2m", humanDuration(&buf, 120_000));
    try t.expectEqualStrings("2m 15s", humanDuration(&buf, 135_000));
    try t.expectEqualStrings("1h", humanDuration(&buf, 3_600_000));
    try t.expectEqualStrings("1h 5m", humanDuration(&buf, 3_900_000));
}

/// Byte-order comparison for `std.mem.sort` over strings.
pub fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

test "util: tempPath and validUtf8Prefix" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rep = struct {
        fn rep(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
            return comptime blk: {
                var buf: [s.len * n]u8 = undefined;
                for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
                const out = buf;
                break :blk &out;
            };
        }
    }.rep;
    const id = "12345678-1234-4321-8765-123456789abc";

    const names = [_][]const u8{
        rep("汉", 33) ++ ".txt",
        rep("汉", 34) ++ ".txt",
        rep("汉", 85),
        rep("a", 251) ++ ".txt",
        rep("a", 96) ++ "😀.txt",
        rep("a", 97) ++ "😀.txt",
        rep("a", 98) ++ "😀.txt",
        rep("a", 99) ++ "😀.txt",
        rep("a", 95) ++ "👨\u{200d}👩\u{200d}👧\u{200d}👦.txt",
        rep("a", 97) ++ "👨\u{200d}👩\u{200d}👧\u{200d}👦.txt",
        rep("a", 98) ++ "e\u{0301}.txt",
        rep("a", 99) ++ "e\u{0301}.txt",
        rep("e\u{0301}", 34) ++ ".txt",
        "\xff\xfe.txt",
        "abc\x80def.txt",
    };
    for (names) |name| {
        const target = try std.fs.path.join(a, &.{ "/dir", name });
        const tmp = try tempPath(a, target, id);
        const base = basename(tmp);
        try std.testing.expect(std.unicode.utf8ValidateSlice(tmp));
        try std.testing.expect(base.len <= 142);
        try std.testing.expect(std.mem.startsWith(u8, base, "."));
        try std.testing.expect(std.mem.endsWith(u8, base, ".tmp"));
        try std.testing.expect(std.mem.startsWith(u8, tmp, "/dir/."));
    }
    // Leading invalid UTF-8 falls back cleanly to `.{id}.tmp` without `..`.
    try std.testing.expectEqualStrings("/dir/.12345678-1234-4321-8765-123456789abc.tmp", try tempPath(a, "/dir/\xff\xfe", id));
    // Root directory does not double the leading slash.
    try std.testing.expectEqualStrings("/.a.txt.12345678-1234-4321-8765-123456789abc.tmp", try tempPath(a, "/a.txt", id));
}
