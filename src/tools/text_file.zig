//! Text files as the tools see them: LF line ends, UTF-8, no byte-order mark.
//! Writing restores what the file had. Worker threads only.

const builtin = @import("builtin");
const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const ids = @import("../base/ids.zig");
const diff = @import("../base/diff.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Larger files are refused; they would not fit into the conversation anyway.
pub const max_bytes = 256 << 20;
const nul_scan_bytes = 8000;
const bom = "\u{FEFF}";

pub const Encoding = enum { utf8, utf16le };

/// Why the tools cannot write a file back unchanged.
pub const NotText = enum {
    not_utf8,
    nul,
    utf16be,

    pub fn describe(n: NotText) []const u8 {
        return switch (n) {
            .not_utf8 => "is not valid UTF-8: it uses a legacy encoding such as Windows-1252, Shift-JIS or GBK, or it is binary",
            .nul => "has NUL bytes in its first 8 KB: binary data, UTF-16/UTF-32 without a byte-order mark, or text with embedded NULs",
            .utf16be => "is UTF-16 big-endian (it starts FE FF), which these tools cannot write",
        };
    }

    pub fn refusal(n: NotText, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "File {s}. These tools write UTF-8 (or UTF-16LE behind its byte-order mark) and never convert a file's encoding on their own, so nothing was written. If the file is text, make the change with a shell command that reads and writes it in its own encoding (iconv, or PowerShell Get-Content/Set-Content -Encoding), or ask the user whether to convert it to UTF-8 first. To replace the whole file with new UTF-8 text anyway, delete it first, then Write it.", .{n.describe()});
    }

    pub fn readNote(n: NotText, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "[This file {s}.{s} Edit and Write will refuse it: change it with a shell command that keeps its encoding, or ask the user whether to convert it to UTF-8.]", .{
            n.describe(), if (n == .not_utf8) " Its undecodable bytes show above as U+FFFD." else "",
        });
    }
};

/// What Edit and Write add when the agent knows the whole file.
pub const current_hint = " The file state is current in your context; no need to read it back.";

pub const Text = struct {
    /// LF, without byte-order mark.
    content: []const u8,
    bytes: u64,
    encoding: Encoding = .utf8,
    has_bom: bool = false,
    crlf: bool = false,
    not_text: ?NotText = null,
    mtime_ms: i64,
    mode: std.posix.mode_t,
};

pub const OpenError = error{ OutOfMemory, NotFound, IsDirectory, NotRegular, TooLarge, AccessDenied, NotDirectory, Failed };

/// Opens without blocking on pipes and devices.
pub fn read(a: Allocator, io: Io, path: []const u8) OpenError!Text {
    // Look before opening: opening a FIFO for reading waits for a writer.
    const st = statFile(io, path) catch |e| return openError(e);
    switch (st.kind) {
        .file => {},
        .directory => return error.IsDirectory,
        else => return error.NotRegular,
    }
    if (st.size > max_bytes) return error.TooLarge;
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_bytes + 1)) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => openError(e),
    };
    var t = try decode(a, raw);
    t.mtime_ms = st.mtime.toMilliseconds();
    t.mode = st.permissions.toMode() & 0o7777;
    return t;
}

fn openError(e: anyerror) OpenError {
    return switch (e) {
        error.FileNotFound => error.NotFound,
        error.NotDir => error.NotDirectory,
        error.IsDir => error.IsDirectory,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        else => error.Failed,
    };
}

pub fn decode(a: Allocator, raw: []const u8) Allocator.Error!Text {
    var t: Text = .{ .content = "", .bytes = raw.len, .mtime_ms = 0, .mode = 0o644 };
    var text = raw;
    if (std.mem.startsWith(u8, raw, "\xff\xfe")) {
        t.encoding = .utf16le;
        t.has_bom = true;
        const units = try a.alloc(u16, (raw.len - 2) / 2);
        for (units, 0..) |*u, i| u.* = std.mem.readInt(u16, raw[2 + 2 * i ..][0..2], .little);
        text = try std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf16Le(units)});
    } else {
        if (std.mem.startsWith(u8, raw, "\xfe\xff")) {
            t.not_text = .utf16be;
        } else if (std.mem.findScalar(u8, raw[0..@min(raw.len, nul_scan_bytes)], 0) != null) {
            t.not_text = .nul;
        } else if (!std.unicode.utf8ValidateSlice(raw)) t.not_text = .not_utf8;
        if (std.mem.startsWith(u8, raw, bom)) {
            t.has_bom = true;
            text = raw[bom.len..];
        }
        if (!std.unicode.utf8ValidateSlice(text)) text = try std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(text)});
    }
    if (std.mem.findScalar(u8, text, '\r') != null) {
        // The start decides about the line ends, as in QC.
        const head = text[0..@min(text.len, 4096)];
        const crlf = std.mem.count(u8, head, "\r\n");
        t.crlf = crlf > std.mem.count(u8, head, "\n") - crlf;
        text = try std.mem.replaceOwned(u8, a, text, "\r\n", "\n");
    }
    t.content = text;
    return t;
}

/// On Linux, `Dir.statFile` of Zig 0.17.1 takes ENAMETOOLONG for a bug of the
/// caller: it panics in debug builds and returns `error.Unexpected` in others.
fn statFile(io: Io, path: []const u8) Io.Dir.StatFileError!Io.File.Stat {
    if (builtin.os.tag == .linux) {
        var names = std.mem.tokenizeScalar(u8, path, '/');
        while (names.next()) |name| if (name.len > std.os.linux.NAME_MAX) return error.NameTooLong;
    }
    return Io.Dir.cwd().statFile(io, path, .{});
}

/// SHA-256 of `content` after removing what `decode` removes.
pub fn hash(content: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &out, .{});
    return out;
}

/// SHA-256 of raw UTF-8 `content` normalized the same way `decode` normalizes
/// text read from disk: leading UTF-8 BOM stripped and `\r\n` treated as `\n`.
/// Matches QC `normalizeFileStateContent`.
pub fn hashNormalized(content: []const u8) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const s = if (std.mem.startsWith(u8, content, bom)) content[bom.len..] else content;
    var i: usize = 0;
    while (std.mem.findPos(u8, s, i, "\r\n")) |cr| {
        h.update(s[i..cr]);
        h.update("\n");
        i = cr + 2;
    }
    h.update(s[i..]);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// Prepends a UTF-8 BOM when the original file had one, `content` is non-empty,
/// and `content` does not already begin with a BOM. Matches QC `preserveBOM`.
pub fn preserveBom(a: Allocator, has_bom: bool, content: []const u8) Allocator.Error![]const u8 {
    if (has_bom and content.len > 0 and !std.mem.startsWith(u8, content, bom)) {
        return std.mem.concat(a, u8, &.{ bom, content });
    }
    return content;
}

/// `content` (LF or raw model text) in the format of `like`.
/// When `like.crlf` is true, normalizes `\r\n` to `\n` before expanding to
/// `\r\n` so CRLF in `content` never becomes `\r\r\n`. When `like.crlf` is
/// false, leaves `content` line endings verbatim (matching QC `writeTextContent`).
pub fn encode(a: Allocator, content: []const u8, like: Text) Allocator.Error![]const u8 {
    const text = if (like.crlf) blk: {
        const lf = if (std.mem.find(u8, content, "\r\n") != null)
            try std.mem.replaceOwned(u8, a, content, "\r\n", "\n")
        else
            content;
        break :blk try std.mem.replaceOwned(u8, a, lf, "\n", "\r\n");
    } else content;
    if (like.encoding == .utf16le) {
        const body = if (std.mem.startsWith(u8, text, bom)) text[bom.len..] else text;
        const units = std.unicode.utf8ToUtf16LeAlloc(a, body) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return text, // decoded input is always valid
        };
        return std.mem.concat(a, u8, &.{ "\xff\xfe", std.mem.sliceAsBytes(units) });
    }
    return preserveBom(a, like.has_bom, text);
}

pub const ReplaceError = error{
    OutOfMemory,
    Changed,
    NotRegular,
    AccessDenied,
    PermissionDenied,
    ReadOnlyFileSystem,
    NoSpaceLeft,
    DiskQuota,
    IsDir,
    NotDir,
    NameTooLong,
    BadPathName,
    SymLinkLoop,
    FileTooBig,
    FileBusy,
    DeviceBusy,
    PathAlreadyExists,
    FileNotFound,
    InputOutput,
    NotSameFileSystem,
    LinkQuotaExceeded,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    InvalidArgument,
    Failed,
};

/// Writes `data` to `real`, a path without links, so that readers see the old
/// or the new file. `expected` is the text the caller based its change on, or
/// null for a file that must not exist. Hold `Host.write_lock`.
pub fn replace(a: Allocator, io: Io, real: []const u8, data: []const u8, expected: ?Text) ReplaceError!i64 {
    const cwd = Io.Dir.cwd();
    // Another program may have written in the meantime.
    if (statFile(io, real)) |st| {
        switch (st.kind) {
            .file => {},
            .directory => return error.IsDir,
            else => return error.NotRegular,
        }
        const before = expected orelse return error.Changed;
        if (st.size > max_bytes) return error.FileTooBig;
        const raw = cwd.readFileAlloc(io, real, a, .limited(max_bytes + 1)) catch |e| switch (e) {
            error.FileNotFound, error.NotDir => return error.Changed,
            else => return writeError(e),
        };
        const now = try decode(a, raw);
        if (!std.mem.eql(u8, now.content, before.content)) return error.Changed;
    } else |e| switch (e) {
        error.FileNotFound, error.NotDir => if (expected != null) return error.Changed,
        else => return writeError(e),
    }
    const dir = util.dirname(real);
    cwd.createDirPath(io, dir) catch |e| return writeError(e);
    const id = ids.newUuid(io);
    const temporary = try util.tempPath(a, real, &id);
    var created = false;
    defer if (created) cwd.deleteFile(io, temporary) catch {};
    {
        // Private until it has the mode of the old file, which others may not read.
        const permissions: Io.File.Permissions = if (expected != null) .fromMode(0o600) else .default_file;
        const file = cwd.createFile(io, temporary, .{ .exclusive = true, .permissions = permissions }) catch |e| return writeError(e);
        created = true;
        defer file.close(io);
        file.writeStreamingAll(io, data) catch |e| return writeError(e);
        if (expected) |t| {
            // A read-only file stays read-only: the user protected it.
            if (t.mode & 0o200 == 0) return error.AccessDenied;
            file.setPermissions(io, .fromMode(t.mode)) catch |e| return writeError(e);
        }
    }
    Io.Dir.renameAbsolute(temporary, real, io) catch |e| return writeError(e);
    created = false;
    const st = cwd.statFile(io, real, .{}) catch |e| return writeError(e);
    return st.mtime.toMilliseconds();
}

fn writeError(e: anyerror) ReplaceError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.DiskQuota => error.DiskQuota,
        error.IsDir => error.IsDir,
        error.NotDir => error.NotDir,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.SymLinkLoop => error.SymLinkLoop,
        error.FileTooBig, error.StreamTooLong => error.FileTooBig,
        error.FileBusy => error.FileBusy,
        error.DeviceBusy => error.DeviceBusy,
        error.PathAlreadyExists => error.PathAlreadyExists,
        error.FileNotFound => error.FileNotFound,
        error.InputOutput => error.InputOutput,
        error.NotSameFileSystem => error.NotSameFileSystem,
        error.LinkQuotaExceeded => error.LinkQuotaExceeded,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
        error.InvalidArgument => error.InvalidArgument,
        else => error.Failed,
    };
}

pub const PosixReason = struct {
    code: []const u8,
    message: []const u8,
};

/// POSIX code and short description for a Zig I/O error, matching Node/QC wording.
pub fn posixReason(e: anyerror) ?PosixReason {
    return switch (e) {
        error.AccessDenied => .{ .code = "EACCES", .message = "permission denied" },
        error.PermissionDenied => .{ .code = "EPERM", .message = "operation not permitted" },
        error.ReadOnlyFileSystem => .{ .code = "EROFS", .message = "read-only file system" },
        error.NoSpaceLeft => .{ .code = "ENOSPC", .message = "no space left on device" },
        error.DiskQuota => .{ .code = "EDQUOT", .message = "disk quota exceeded" },
        error.IsDir => .{ .code = "EISDIR", .message = "illegal operation on a directory" },
        error.NotDir => .{ .code = "ENOTDIR", .message = "not a directory" },
        error.NameTooLong => .{ .code = "ENAMETOOLONG", .message = "name too long" },
        error.BadPathName => .{ .code = "EILSEQ", .message = "illegal byte sequence" },
        error.SymLinkLoop => .{ .code = "ELOOP", .message = "too many symbolic links encountered" },
        error.FileTooBig => .{ .code = "EFBIG", .message = "file too large" },
        error.FileBusy => .{ .code = "ETXTBSY", .message = "text file is busy" },
        error.DeviceBusy => .{ .code = "EBUSY", .message = "resource busy or locked" },
        error.PathAlreadyExists => .{ .code = "EEXIST", .message = "file already exists" },
        error.FileNotFound => .{ .code = "ENOENT", .message = "no such file or directory" },
        error.InputOutput => .{ .code = "EIO", .message = "i/o error" },
        error.NotSameFileSystem => .{ .code = "EXDEV", .message = "cross-device link not permitted" },
        error.LinkQuotaExceeded => .{ .code = "EMLINK", .message = "too many links" },
        error.SystemResources => .{ .code = "ENOMEM", .message = "not enough memory" },
        error.ProcessFdQuotaExceeded => .{ .code = "EMFILE", .message = "too many open files" },
        error.SystemFdQuotaExceeded => .{ .code = "ENFILE", .message = "file table overflow" },
        error.InvalidArgument => .{ .code = "EINVAL", .message = "invalid argument" },
        else => null,
    };
}

/// Reason to report when `paths.resolve` could not determine a real path.
pub fn resolveReason(e: ?anyerror) PosixReason {
    return posixReason(e orelse error.SymLinkLoop) orelse .{
        .code = "ELOOP",
        .message = "too many symbolic links encountered",
    };
}

/// The message QC shows for a failed write.
pub fn describeWrite(a: Allocator, path: []const u8, e: ReplaceError) Allocator.Error![]const u8 {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Changed => "File has been modified since it was last read. Read it again before attempting to write it.",
        error.NotRegular => std.fmt.allocPrint(a, "Path is not a regular file: {s}", .{path}),
        error.AccessDenied => std.fmt.allocPrint(a, "Permission denied writing to file: {s} (EACCES)", .{path}),
        error.NoSpaceLeft => std.fmt.allocPrint(a, "No space left on device: {s} (ENOSPC)", .{path}),
        error.IsDir => std.fmt.allocPrint(a, "Target is a directory, not a file: {s} (EISDIR)", .{path}),
        error.Failed => std.fmt.allocPrint(a, "Error writing to file '{s}': unexpected I/O error", .{path}),
        else => if (posixReason(e)) |r|
            std.fmt.allocPrint(a, "Error writing to file '{s}': {s}: {s} ({s})", .{ path, r.code, r.message, r.code })
        else
            std.fmt.allocPrint(a, "Error writing to file '{s}': {s}", .{ path, @errorName(e) }),
    };
}

/// `tool_use_result` of Write and Edit. `bytes` is left out for Edit.
pub fn changeResult(a: Allocator, path: []const u8, old: []const u8, new: []const u8, bytes: ?usize, with_diff: bool) Allocator.Error!json.Value {
    const u = if (with_diff) diff.unified(a, old, new, .{ .max_lines = 0 }) catch return error.OutOfMemory else diff.Unified{ .text = "", .stats = .{ .added = 0, .removed = 0 }, .truncated = false };
    return json.object(a, .{
        .success = true,
        .file_path = path,
        .bytesWritten = bytes,
        .diff = @as(?[]const u8, if (u.text.len > 0) try fullHeaders(a, u.text) else null),
        .additions = u.stats.added,
        .deletions = u.stats.removed,
    });
}

/// QC always writes both numbers, and starts at line 1 even for no lines.
fn fullHeaders(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "@@ -")) {
            var it = std.mem.tokenizeScalar(u8, line[3..], ' ');
            try out.appendSlice(a, "@@");
            for (0..2) |_| {
                const part = it.next() orelse break;
                const comma = std.mem.findScalar(u8, part, ',');
                const start = part[1 .. comma orelse part.len];
                try out.print(a, " {c}{s},{s}", .{ part[0], if (std.mem.eql(u8, start, "0")) "1" else start, if (comma) |i| part[i + 1 ..] else "1" });
            }
            try out.appendSlice(a, " @@");
        } else try out.appendSlice(a, line);
        if (lines.index != null) try out.append(a, '\n');
    }
    return out.items;
}

// ---- suggestions ------------------------------------------------------------

/// "File does not exist..." with a guess at what was meant.
pub fn missing(a: Allocator, io: Io, cwd: []const u8, path: []const u8) Allocator.Error![]const u8 {
    const guess = try underCwd(a, io, cwd, path) orelse try similar(a, io, path);
    return std.fmt.allocPrint(a, "File does not exist. Note: your current working directory is {s}.{s}{s}{s}", .{
        cwd, if (guess != null) " Did you mean " else "", guess orelse "", if (guess != null) "?" else "",
    });
}

/// A file with the same name and another extension.
fn similar(a: Allocator, io: Io, path: []const u8) Allocator.Error!?[]const u8 {
    var dir = Io.Dir.cwd().openDir(io, util.dirname(path), .{ .iterate = true }) catch return null;
    defer dir.close(io);
    const stem = std.fs.path.stem(path);
    var best: ?[]const u8 = null;
    var it = dir.iterate();
    var seen: usize = 0;
    while (it.next(io) catch null) |e| {
        seen += 1;
        if (seen > 10_000) break;
        if (!std.mem.eql(u8, std.fs.path.stem(e.name), stem) or std.mem.eql(u8, e.name, util.basename(path))) continue;
        if (best == null or std.mem.lessThan(u8, e.name, best.?)) best = try a.dupe(u8, e.name);
    }
    return best;
}

/// `/src/repo/x` when the model wrote `/src/x`.
fn underCwd(a: Allocator, io: Io, cwd: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
    const parent = std.fs.path.dirname(cwd) orelse return null;
    const inside = struct {
        fn inside(dir: []const u8, p: []const u8) bool {
            return std.mem.startsWith(u8, p, dir) and (p.len == dir.len or dir[dir.len - 1] == '/' or p[dir.len] == '/');
        }
    }.inside;
    if (!inside(parent, path) or inside(cwd, path)) return null;
    const candidate = try std.fs.path.join(a, &.{ cwd, std.mem.trimStart(u8, path[parent.len..], "/") });
    return if (util.exists(io, candidate)) candidate else null;
}

test "read text_file: encodings survive a round trip" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "a\nb\n", "a\nb\n" },
        .{ "a\r\nb\r\n", "a\nb\n" },
        .{ "\xEF\xBB\xBFa\n", "a\n" },
        .{ "\xff\xfeh\x00\xe9\x00\r\x00\n\x00", "hé\n" },
    };
    for (cases) |x| {
        const t = try decode(a, x[0]);
        try std.testing.expectEqualStrings(x[1], t.content);
        try std.testing.expect(t.not_text == null);
        try std.testing.expectEqualStrings(x[0], try encode(a, t.content, t));
    }
    try std.testing.expectEqual(NotText.not_utf8, (try decode(a, "A\xe9")).not_text.?);
    try std.testing.expectEqualStrings("A\u{FFFD}B", (try decode(a, "A\xe9B")).content);
    try std.testing.expectEqual(NotText.nul, (try decode(a, "A\x00")).not_text.?);
    try std.testing.expectEqual(NotText.utf16be, (try decode(a, "\xfe\xff\x00a")).not_text.?);

    // LF template preserves CRLF in model content; CRLF template avoids \r\r\n.
    const lf_like = try decode(a, "old\nline\n");
    try std.testing.expectEqualStrings("a\r\nb\r\n", try encode(a, "a\r\nb\r\n", lf_like));
    const crlf_like = try decode(a, "old\r\nline\r\n");
    try std.testing.expectEqualStrings("a\r\nb\r\nc\r\n", try encode(a, "a\nb\r\nc\n", crlf_like));

    // UTF-8 BOM is not doubled when input already has one; UTF-16LE does not emit double BOM.
    const bom_like = try decode(a, "\xEF\xBB\xBFold\n");
    try std.testing.expectEqualStrings("\xEF\xBB\xBFa\r\n", try encode(a, "a\r\n", bom_like));
    try std.testing.expectEqualStrings("\xEF\xBB\xBFa\r\n", try encode(a, "\xEF\xBB\xBFa\r\n", bom_like));
    const utf16_like = try decode(a, "\xff\xfeh\x00\n\x00");
    try std.testing.expectEqualStrings("\xff\xfea\x00\r\x00\n\x00", try encode(a, "\xEF\xBB\xBFa\r\n", utf16_like));

    // hashNormalized matches decode + hash across BOM, CRLF, and bare CR.
    try std.testing.expectEqualSlices(u8, &hash("a\nb\rc\n"), &hashNormalized("\xEF\xBB\xBFa\r\nb\rc\r\n"));
    try std.testing.expectEqualSlices(u8, &hash("a\nb\n"), &hashNormalized("a\r\nb\n"));
}

test "read text_file: replace" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const file = try std.fs.path.join(a, &.{ root, "d/e/f" });
    _ = try replace(a, io, file, "one\n", null);
    try std.testing.expectError(error.Changed, replace(a, io, file, "x", null));
    const t = try read(a, io, file);
    try tmp.dir.setFilePermissions(io, "d/e/f", .fromMode(0o755), .{});
    var with_mode = try read(a, io, file);
    try std.testing.expectEqual(0o755, with_mode.mode);
    _ = try replace(a, io, file, "two\n", with_mode);
    try std.testing.expectEqual(0o755, (try read(a, io, file)).mode);
    try std.testing.expectError(error.Changed, replace(a, io, file, "three\n", t));
    try tmp.dir.setFilePermissions(io, "d/e/f", .fromMode(0o444), .{});
    with_mode = try read(a, io, file);
    try std.testing.expectError(error.AccessDenied, replace(a, io, file, "x", with_mode));
    // Nothing temporary is left behind.
    var dir = try tmp.dir.openDir(io, "d/e", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    try std.testing.expectEqual(1, n);
    try std.testing.expectError(error.IsDirectory, read(a, io, root));
    try std.testing.expectError(error.NotRegular, read(a, io, "/dev/null"));
}

test "read text_file: results and suggestions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const v = try changeResult(a, "/f", "", "new", null, true);
    try std.testing.expectEqualStrings("@@ -1,0 +1,1 @@\n+new\n\\ No newline at end of file\n", json.str(v, "diff"));
    const w = try changeResult(a, "/f", "l1\nl2\nl3\n", "l1\nL2\nl3\n", 9, true);
    try std.testing.expectEqualStrings("@@ -1,3 +1,3 @@\n l1\n-l2\n+L2\n l3\n", json.str(w, "diff"));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/foo.js", .data = "" });
    const cwd = try std.fs.path.join(a, &.{ root, "repo" });
    try std.testing.expect(std.mem.endsWith(u8, try missing(a, io, cwd, try std.fs.path.join(a, &.{ cwd, "foo.ts" })), " Did you mean foo.js?"));
    try std.testing.expect(std.mem.endsWith(u8, try missing(a, io, cwd, try std.fs.path.join(a, &.{ root, "foo.js" })), "/repo/foo.js?"));
    try std.testing.expect(std.mem.endsWith(u8, try missing(a, io, cwd, "/none/x"), "/repo."));
}

test "text_file: long non-ASCII, emoji, NFD, 255-byte names and error reasons" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const repeat = @import("../test_util.zig").repeat;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    const names = [_][]const u8{
        repeat("汉", 33) ++ ".txt",
        repeat("汉", 34) ++ ".txt",
        repeat("汉", 85),
        repeat("a", 251) ++ ".txt",
        repeat("a", 96) ++ "😀.txt",
        repeat("a", 97) ++ "😀.txt",
        repeat("a", 98) ++ "😀.txt",
        repeat("a", 99) ++ "😀.txt",
        repeat("a", 95) ++ "👨\u{200d}👩\u{200d}👧\u{200d}👦.txt",
        repeat("a", 97) ++ "👨\u{200d}👩\u{200d}👧\u{200d}👦.txt",
        repeat("a", 98) ++ "e\u{0301}.txt",
        repeat("a", 99) ++ "e\u{0301}.txt",
        repeat("e\u{0301}", 34) ++ ".txt",
    };

    for (names) |name| {
        const file = try std.fs.path.join(a, &.{ root, name });
        _ = try replace(a, io, file, "v1\n", null);
        const first = try read(a, io, file);
        try std.testing.expectEqualStrings("v1\n", first.content);
        _ = try replace(a, io, file, "v2\n", first);
        try std.testing.expectEqualStrings("v2\n", (try read(a, io, file)).content);
    }

    // Failure cases return specific OS reasons and leave no temporary files behind.
    const too_long = try std.fs.path.join(a, &.{ root, repeat("a", 252) ++ ".txt" });
    try std.testing.expectError(error.NameTooLong, replace(a, io, too_long, "x", null));
    try std.testing.expectError(error.NameTooLong, statFile(io, too_long));
    const not_dir_parent = try std.fs.path.join(a, &.{ root, names[0], "child.txt" });
    try std.testing.expectError(error.NotDir, replace(a, io, not_dir_parent, "x", null));
    try std.testing.expectError(error.IsDir, replace(a, io, root, "x", null));

    const ro_file = try std.fs.path.join(a, &.{ root, "ro.txt" });
    _ = try replace(a, io, ro_file, "keep\n", null);
    try tmp.dir.setFilePermissions(io, "ro.txt", .fromMode(0o444), .{});
    const ro = try read(a, io, ro_file);
    try std.testing.expectError(error.AccessDenied, replace(a, io, ro_file, "changed\n", ro));

    // Confirm zero `.tmp` files were left behind.
    var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        try std.testing.expect(!std.mem.endsWith(u8, e.name, ".tmp"));
    }

    // describeWrite includes OS reasons matching QC.
    try std.testing.expectEqualStrings("Permission denied writing to file: /p (EACCES)", try describeWrite(a, "/p", error.AccessDenied));
    try std.testing.expectEqualStrings("No space left on device: /p (ENOSPC)", try describeWrite(a, "/p", error.NoSpaceLeft));
    try std.testing.expectEqualStrings("Target is a directory, not a file: /p (EISDIR)", try describeWrite(a, "/p", error.IsDir));
    try std.testing.expectEqualStrings("Error writing to file '/p': ENAMETOOLONG: name too long (ENAMETOOLONG)", try describeWrite(a, "/p", error.NameTooLong));
    try std.testing.expectEqualStrings("Error writing to file '/p': EROFS: read-only file system (EROFS)", try describeWrite(a, "/p", error.ReadOnlyFileSystem));
    try std.testing.expectEqualStrings("Error writing to file '/p': EILSEQ: illegal byte sequence (EILSEQ)", try describeWrite(a, "/p", error.BadPathName));
    try std.testing.expectEqualStrings("Error writing to file '/p': ENOTDIR: not a directory (ENOTDIR)", try describeWrite(a, "/p", error.NotDir));
}
