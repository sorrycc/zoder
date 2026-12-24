//! PDF text extraction via Poppler (`pdfinfo` and `pdftotext`). Follows QC
//! `utils/pdf.ts`, `utils/pdfNative.ts`, `utils/pdfContent.ts`, and
//! `utils/pdfUtils.ts`. Streams page text over stdout with no temporary files.

const std = @import("std");
const child = @import("../base/child.zig");
const util = @import("../base/util.zig");
const tokens = @import("../model/tokens.zig");
const Cancel = @import("../runtime/Cancel.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;

pub const max_file_bytes: u64 = 100 * 1024 * 1024;
pub const inline_page_threshold: u32 = 10;
pub const max_pages_per_read: u32 = 20;
pub const max_output_bytes: usize = 256 * 1024;
pub const max_output_tokens: u64 = 25_000;
pub const default_timeout_ms: i64 = 120_000;

const probe_timeout_ms: i64 = 5_000;
const pdfinfo_max_stdout: usize = 1024 * 1024;
const max_stderr_bytes: usize = 64 * 1024;
const probe_max_bytes: usize = 64 * 1024;

pub const unavailable_message =
    "Required Poppler tools are not available. Install poppler-utils (e.g. `brew install poppler` or `apt-get install poppler-utils`) to enable PDF reading.";

pub const Range = struct {
    first: u32,
    /// null means open-ended ("N-").
    last: ?u32,
};

pub const Options = struct {
    range: ?Range = null,
    max_tokens: u64 = max_output_tokens,
    timeout_ms: i64 = default_timeout_ms,
    cancel: *const Cancel,
};

pub const TextResult = struct {
    content: []const u8,
    page_count: u32,
    first_page: u32,
    last_page: u32,
    last_complete_page: ?u32,
    truncated: bool,
    partial_page: ?u32,
    next_page: ?u32,
    original_size: u64,
    mtime_ms: i64,
};

pub const Reference = struct {
    page_count: u32,
    original_size: u64,
    mtime_ms: i64,
};

pub const ErrorKind = enum {
    unavailable,
    empty,
    not_file,
    too_large,
    range,
    password_protected,
    corrupted,
    timed_out,
    unknown,
};

pub const ReadError = struct {
    kind: ErrorKind,
    message: []const u8,
};

pub const Outcome = union(enum) {
    text: TextResult,
    reference: Reference,
    not_found,
    not_directory,
    access_denied,
    stat_failed,
    canceled,
    err: ReadError,
};

pub fn isExtension(ext: []const u8) bool {
    const bare = if (ext.len > 0 and ext[0] == '.') ext[1..] else ext;
    return std.ascii.eqlIgnoreCase(bare, "pdf");
}

/// Parses `"5"`, `"1-10"`, or `"3-"` (1-indexed). Returns null on invalid input.
pub fn parsePageRange(pages: []const u8) ?Range {
    const trimmed = util.trimSpace(pages);
    if (trimmed.len == 0) return null;
    if (trimmed[trimmed.len - 1] == '-') {
        const first = parsePositiveInt(trimmed[0 .. trimmed.len - 1]) orelse return null;
        return .{ .first = first, .last = null };
    }
    const dash = std.mem.findScalar(u8, trimmed, '-') orelse {
        const page = parsePositiveInt(trimmed) orelse return null;
        return .{ .first = page, .last = page };
    };
    const first = parsePositiveInt(trimmed[0..dash]) orelse return null;
    const last = parsePositiveInt(trimmed[dash + 1 ..]) orelse return null;
    if (last < first) return null;
    return .{ .first = first, .last = last };
}

fn parsePositiveInt(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    const n = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (n >= 1) n else null;
}

pub const ResolvedRange = union(enum) {
    reference,
    pages: struct { first: u32, last: u32 },
    err: ReadError,
};

pub fn resolveRange(a: Allocator, page_count: u32, range: ?Range) Allocator.Error!ResolvedRange {
    if (page_count < 1) {
        return .{ .err = .{ .kind = .corrupted, .message = "PDF page count could not be determined." } };
    }
    if (range == null and page_count > inline_page_threshold) return .reference;
    const first: u32 = if (range) |r| r.first else 1;
    const last: u32 = if (range) |r| (r.last orelse page_count) else page_count;
    if (first < 1 or last < first or last > page_count) {
        return .{ .err = .{
            .kind = .range,
            .message = try std.fmt.allocPrint(a, "Invalid PDF page range {d}-{d}; document has {d} pages.", .{ first, last, page_count }),
        } };
    }
    if (last - first >= max_pages_per_read) {
        return .{ .err = .{
            .kind = .range,
            .message = try std.fmt.allocPrint(a, "Read at most {d} PDF pages per request.", .{max_pages_per_read}),
        } };
    }
    return .{ .pages = .{ .first = first, .last = last } };
}

pub const TextCollector = struct {
    body: std.ArrayList(u8) = .empty,
    body_quarters: tokens.Quarters = 0,
    max_tokens: u64,
    first_page: u32,
    last_page: u32,
    last_complete_page: ?u32 = null,
    truncated: bool = false,
    partial_page: ?u32 = null,
    next_page: ?u32 = null,

    pub fn init(first_page: u32, last_page: u32, max_tokens: u64) TextCollector {
        return .{
            .max_tokens = @min(max_tokens, max_output_tokens),
            .first_page = first_page,
            .last_page = last_page,
        };
    }

    fn byteReserve() usize {
        return max_output_bytes - 1024;
    }

    fn quarterReserve(self: *const TextCollector) tokens.Quarters {
        return (if (self.max_tokens > 512) self.max_tokens - 512 else 0) * 4;
    }

    /// Adds one page of valid UTF-8 text. Returns false once the budget is hit.
    pub fn add(self: *TextCollector, a: Allocator, page: u32, text: []const u8, complete: bool) Allocator.Error!bool {
        const section = try std.fmt.allocPrint(a, "\n--- Page {d} ---\n{s}\n", .{ page, text });
        const sec_q = tokens.quarters(section);
        if (complete and self.body.items.len + section.len <= byteReserve() and self.body_quarters + sec_q <= self.quarterReserve()) {
            try self.body.appendSlice(a, section);
            self.body_quarters += sec_q;
            self.last_complete_page = page;
            return true;
        }
        self.truncated = true;
        if (self.last_complete_page != null) {
            self.next_page = page;
            return false;
        }
        self.partial_page = page;
        const header = try std.fmt.allocPrint(a, "\n--- Page {d} (partial) ---\n", .{page});
        const header_q = tokens.quarters(header);
        const max_bytes = byteReserve();
        const max_q = self.quarterReserve();
        var used_bytes = header.len + 1; // trailing '\n'
        var used_q = header_q + 1;
        var cut: usize = 0;
        if (used_bytes <= max_bytes and used_q <= max_q) {
            var i: usize = 0;
            while (i < text.len) {
                const cp_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
                if (i + cp_len > text.len) break;
                const cp_q: tokens.Quarters = if (text[i] < 0x80) 1 else if (cp_len == 4) 8 else 4;
                if (used_bytes + cp_len > max_bytes or used_q + cp_q > max_q) break;
                used_bytes += cp_len;
                used_q += cp_q;
                i += cp_len;
                cut = i;
            }
        }
        self.body.clearRetainingCapacity();
        try self.body.appendSlice(a, header);
        try self.body.appendSlice(a, text[0..cut]);
        try self.body.append(a, '\n');
        self.body_quarters = used_q;
        return false;
    }

    pub const Finished = union(enum) {
        ok: struct {
            content: []const u8,
            first_page: u32,
            last_page: u32,
            last_complete_page: ?u32,
            truncated: bool,
            partial_page: ?u32,
            next_page: ?u32,
        },
        budget_too_small,
    };

    pub fn finish(self: *TextCollector, a: Allocator, page_count: u32, no_text: bool) Allocator.Error!Finished {
        if (!self.truncated) {
            self.next_page = if (self.last_page < page_count) self.last_page + 1 else null;
        }
        var out: std.ArrayList(u8) = .empty;
        if (no_text) {
            try out.appendSlice(a, "No text was extracted from this PDF. It may contain scanned pages without a text layer.\n");
        }
        try out.appendSlice(a, self.body.items);
        if (self.last_complete_page) |p| {
            try out.print(a, "\n[PDF requested pages {d}-{d}; last complete page: {d}.]", .{ self.first_page, self.last_page, p });
        } else {
            try out.print(a, "\n[PDF requested pages {d}-{d}; last complete page: none.]", .{ self.first_page, self.last_page });
        }
        if (self.partial_page) |p| {
            try out.print(a, "\n[Page {d} is only partially included. The pages parameter cannot resume within this page; do not skip to the next page.]", .{p});
        } else if (self.truncated) {
            try out.print(a, "\n[Text truncated. Continue with pages: \"{d}-{d}\".]", .{ self.next_page.?, self.last_page });
        } else if (self.next_page) |next| {
            try out.print(a, "\n[Next unread page: {d}.]", .{next});
        }
        if (tokens.quarters(out.items) > self.max_tokens * 4) return .budget_too_small;
        return .{ .ok = .{
            .content = out.items,
            .first_page = self.first_page,
            .last_page = self.last_page,
            .last_complete_page = self.last_complete_page,
            .truncated = self.truncated,
            .partial_page = self.partial_page,
            .next_page = self.next_page,
        } };
    }
};

/// Reads text pages from `path` using `pdfinfo` and `pdftotext`. Blocking; run
/// on a worker thread.
pub fn read(a: Allocator, io: Io, env: *const Environ.Map, path: []const u8, opts: Options) Allocator.Error!Outcome {
    if (opts.cancel.requested()) return .canceled;
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch |e| return switch (e) {
        error.FileNotFound => .not_found,
        error.NotDir => .not_directory,
        error.AccessDenied, error.PermissionDenied => .access_denied,
        else => .stat_failed,
    };
    if (st.kind != .file) return .{ .err = .{ .kind = .not_file, .message = "PDF path is not a file." } };
    if (st.size == 0) return .{ .err = .{ .kind = .empty, .message = "PDF file is empty." } };
    if (st.size > max_file_bytes) return .{ .err = .{ .kind = .too_large, .message = "PDF exceeds the 100 MiB file limit." } };

    const mtime_ms = st.mtime.toMilliseconds();
    const deadline_ms = util.monoMs(io) + @max(opts.timeout_ms, 1);

    const pdfinfo_path = try findTool(a, io, env, "pdfinfo") orelse
        return .{ .err = .{ .kind = .unavailable, .message = unavailable_message } };
    const pdftotext_path = try findTool(a, io, env, "pdftotext") orelse
        return .{ .err = .{ .kind = .unavailable, .message = unavailable_message } };

    const clean_env = try sanitizedEnv(a, env);
    switch (try probeTool(a, io, &clean_env, pdfinfo_path, deadline_ms, opts.cancel)) {
        .available => {},
        .unavailable => return .{ .err = .{ .kind = .unavailable, .message = unavailable_message } },
        .canceled => return .canceled,
        .timed_out => return .{ .err = .{ .kind = .timed_out, .message = "PDF processing timed out." } },
    }
    switch (try probeTool(a, io, &clean_env, pdftotext_path, deadline_ms, opts.cancel)) {
        .available => {},
        .unavailable => return .{ .err = .{ .kind = .unavailable, .message = unavailable_message } },
        .canceled => return .canceled,
        .timed_out => return .{ .err = .{ .kind = .timed_out, .message = "PDF processing timed out." } },
    }

    const info_res = try runCommand(a, io, &clean_env, &.{ pdfinfo_path, "--", path }, .{
        .deadline_ms = deadline_ms,
        .stdout_limit = pdfinfo_max_stdout,
        .truncate_stdout = false,
        .cancel = opts.cancel,
    });
    const info = switch (info_res) {
        .exited => |x| x,
        .canceled => return .canceled,
        .timed_out => return .{ .err = .{ .kind = .timed_out, .message = "PDF processing timed out." } },
        .output_too_large => return .{ .err = .{ .kind = .corrupted, .message = "pdfinfo output exceeded the 1 MiB limit." } },
        .spawn_failed => return .{ .err = .{ .kind = .unavailable, .message = unavailable_message } },
    };
    if (info.code != 0) return .{ .err = try commandError(a, "pdfinfo", info) };

    const page_count = parsePageCount(info.stdout) orelse 0;
    const pages = switch (try resolveRange(a, page_count, opts.range)) {
        .reference => return .{ .reference = .{ .page_count = page_count, .original_size = st.size, .mtime_ms = mtime_ms } },
        .err => |e| return .{ .err = e },
        .pages => |p| p,
    };

    var collector = TextCollector.init(pages.first, pages.last, opts.max_tokens);
    var has_text = false;
    const total_pages: u32 = pages.last - pages.first + 1;
    for (0..total_pages) |offset| {
        const page: u32 = pages.first + @as(u32, @intCast(offset));
        var page_buf: [16]u8 = undefined;
        const page_str = std.fmt.bufPrint(&page_buf, "{d}", .{page}) catch unreachable;
        const page_res = try runCommand(a, io, &clean_env, &.{ pdftotext_path, "-enc", "UTF-8", "-f", page_str, "-l", page_str, "--", path, "-" }, .{
            .deadline_ms = deadline_ms,
            .stdout_limit = max_output_bytes,
            .truncate_stdout = true,
            .cancel = opts.cancel,
        });
        const out = switch (page_res) {
            .exited => |x| x,
            .canceled => return .canceled,
            .timed_out => return .{ .err = .{ .kind = .timed_out, .message = "PDF processing timed out." } },
            .output_too_large => unreachable, // truncate_stdout is true
            .spawn_failed => return .{ .err = .{ .kind = .unavailable, .message = unavailable_message } },
        };
        if (!out.stdout_truncated and out.code != 0) {
            return .{ .err = try commandError(a, "pdftotext", out) };
        }
        const raw = if (out.stdout_truncated) trimIncompleteUtf8Tail(out.stdout) else out.stdout;
        const decoded = if (std.unicode.utf8ValidateSlice(raw))
            raw
        else
            try std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(raw)});
        const text = stripTrailingFormFeed(decoded);
        if (std.mem.trim(u8, text, " \t\r\n\x0b\x0c").len > 0) has_text = true;
        if (!try collector.add(a, page, text, !out.stdout_truncated)) break;
    }

    return switch (try collector.finish(a, page_count, !has_text)) {
        .budget_too_small => .{ .err = .{
            .kind = .too_large,
            .message = "PDF text budget is too small to include page and truncation information.",
        } },
        .ok => |r| .{ .text = .{
            .content = r.content,
            .page_count = page_count,
            .first_page = r.first_page,
            .last_page = r.last_page,
            .last_complete_page = r.last_complete_page,
            .truncated = r.truncated,
            .partial_page = r.partial_page,
            .next_page = r.next_page,
            .original_size = st.size,
            .mtime_ms = mtime_ms,
        } },
    };
}

/// Looks up `name` in absolute entries of `PATH` only (never the cwd).
pub fn findTool(a: Allocator, io: Io, env: *const Environ.Map, name: []const u8) Allocator.Error!?[]const u8 {
    var dirs = std.mem.splitScalar(u8, util.getenv(env, "PATH"), ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        const file = try std.fs.path.join(a, &.{ dir, name });
        const st = Io.Dir.cwd().statFile(io, file, .{}) catch continue;
        if (st.kind != .file) continue;
        Io.Dir.cwd().access(io, file, .{ .execute = true }) catch continue;
        return file;
    }
    return null;
}

const allowed_env_vars = [_][]const u8{
    "PATH",
    "HOME",
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "TMPDIR",
    "TEMP",
    "TMP",
    "XDG_DATA_DIRS",
    "FONTCONFIG_FILE",
    "FONTCONFIG_PATH",
    "POPPLER_DATADIR",
    "LD_LIBRARY_PATH",
    "DYLD_LIBRARY_PATH",
    "DYLD_FALLBACK_LIBRARY_PATH",
};

fn sanitizedEnv(a: Allocator, env: *const Environ.Map) Allocator.Error!Environ.Map {
    var out: Environ.Map = .init(a);
    for (allowed_env_vars) |name| {
        if (env.get(name)) |val| try out.put(name, val);
    }
    return out;
}

const ProbeStatus = enum { available, unavailable, canceled, timed_out };

fn probeTool(a: Allocator, io: Io, env: *const Environ.Map, program: []const u8, op_deadline_ms: i64, cancel: *const Cancel) Allocator.Error!ProbeStatus {
    const now = util.monoMs(io);
    if (now >= op_deadline_ms) return .timed_out;
    const probe_deadline = @min(op_deadline_ms, now + probe_timeout_ms);
    const res = try runCommand(a, io, env, &.{ program, "-v" }, .{
        .deadline_ms = probe_deadline,
        .stdout_limit = probe_max_bytes,
        .truncate_stdout = false,
        .cancel = cancel,
    });
    return switch (res) {
        .canceled => .canceled,
        .timed_out => if (util.monoMs(io) >= op_deadline_ms) .timed_out else .unavailable,
        .output_too_large, .spawn_failed => .unavailable,
        .exited => |x| blk: {
            if (x.code == 0) break :blk .available;
            if (x.code == 99 and hasPopplerVersion(x.stderr)) break :blk .available;
            break :blk .unavailable;
        },
    };
}

fn hasPopplerVersion(stderr: []const u8) bool {
    var rest = stderr;
    while (std.ascii.findIgnoreCase(rest, "version")) |idx| {
        var i = idx + "version".len;
        if (i < rest.len and isAsciiSpace(rest[i])) {
            while (i < rest.len and isAsciiSpace(rest[i])) i += 1;
            if (i < rest.len and std.ascii.isDigit(rest[i])) return true;
        }
        rest = rest[idx + 1 ..];
    }
    return false;
}

const RunOptions = struct {
    deadline_ms: i64,
    stdout_limit: usize,
    truncate_stdout: bool,
    cancel: *const Cancel,
};

const Exited = struct {
    code: i32,
    signal: ?u8,
    stdout: []const u8,
    stderr: []const u8,
    stdout_truncated: bool = false,
};

const RunResult = union(enum) {
    exited: Exited,
    canceled,
    timed_out,
    output_too_large,
    spawn_failed,
};

fn runCommand(a: Allocator, io: Io, env: *const Environ.Map, argv: []const []const u8, opts: RunOptions) Allocator.Error!RunResult {
    if (opts.cancel.requested()) return .canceled;
    if (util.monoMs(io) >= opts.deadline_ms) return .timed_out;

    var ch = child.start(a, .{ .argv = argv, .env = env, .cwd = "/" }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SpawnFailed => return .spawn_failed,
    };
    var reaped = false;
    defer {
        if (!reaped) {
            child.killGroup(io, ch.pid, 0);
            _ = child.reap(ch.pid);
        }
        ch.closeAll();
    }
    child.closeFd(&ch.stdin);

    var stdout: std.ArrayList(u8) = .empty;
    var stderr: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;

    while (ch.stdout >= 0 or ch.stderr >= 0) {
        if (opts.cancel.requested()) return .canceled;
        const left = opts.deadline_ms - util.monoMs(io);
        if (left <= 0) return .timed_out;
        const wait_ms: c_int = @intCast(@min(left, 50));
        const ready = child.wait(&ch, false, wait_ms);

        if (ready.stdout) {
            var reads: usize = 0;
            while (ch.stdout >= 0 and reads < 16) : (reads += 1) {
                switch (child.read(ch.stdout, &buf)) {
                    .bytes => |n| {
                        const room = (opts.stdout_limit + 1) -| stdout.items.len;
                        const take = @min(n, room);
                        if (take > 0) try stdout.appendSlice(a, buf[0..take]);
                        if (stdout.items.len > opts.stdout_limit) {
                            if (opts.truncate_stdout) {
                                child.killGroup(io, ch.pid, 0);
                                _ = child.reap(ch.pid);
                                reaped = true;
                                return .{ .exited = .{
                                    .code = 0,
                                    .signal = null,
                                    .stdout = stdout.items[0..opts.stdout_limit],
                                    .stderr = stderr.items,
                                    .stdout_truncated = true,
                                } };
                            }
                            return .output_too_large;
                        }
                    },
                    .again => break,
                    .closed => child.closeFd(&ch.stdout),
                }
            }
        }
        if (ready.stderr) {
            var reads: usize = 0;
            while (ch.stderr >= 0 and reads < 16) : (reads += 1) {
                switch (child.read(ch.stderr, &buf)) {
                    .bytes => |n| {
                        if (stderr.items.len < max_stderr_bytes) {
                            const take = @min(n, max_stderr_bytes - stderr.items.len);
                            try stderr.appendSlice(a, buf[0..take]);
                        }
                    },
                    .again => break,
                    .closed => child.closeFd(&ch.stderr),
                }
            }
        }
    }

    while (!child.leaderGone(ch.pid)) {
        if (opts.cancel.requested()) return .canceled;
        if (util.monoMs(io) >= opts.deadline_ms) return .timed_out;
        Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    // Terminate any lingering helpers in the child's process group before reaping releases the PGID.
    _ = std.c.kill(-ch.pid, .KILL);
    const status = child.reap(ch.pid);
    reaped = true;
    return .{ .exited = .{
        .code = status.code,
        .signal = status.signal,
        .stdout = stdout.items,
        .stderr = stderr.items,
    } };
}

fn commandError(a: Allocator, command: []const u8, res: Exited) Allocator.Error!ReadError {
    const trimmed = util.trimSpace(res.stderr);
    const detail = if (trimmed.len > 0)
        trimmed
    else if (res.signal) |sig|
        try std.fmt.allocPrint(a, "terminated by signal {d}", .{sig})
    else
        "process exited with an error";
    const kind: ErrorKind = if (std.ascii.findIgnoreCase(detail, "password") != null)
        .password_protected
    else if (std.ascii.findIgnoreCase(detail, "damaged") != null or
        std.ascii.findIgnoreCase(detail, "corrupt") != null or
        std.ascii.findIgnoreCase(detail, "invalid") != null or
        std.ascii.findIgnoreCase(detail, "xref") != null)
        .corrupted
    else
        .unknown;
    return .{
        .kind = kind,
        .message = try std.fmt.allocPrint(a, "{s} failed ({d}): {s}", .{ command, res.code, detail }),
    };
}

fn parsePageCount(stdout: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "Pages:")) continue;
        const after = line["Pages:".len..];
        if (after.len == 0 or (after[0] != ' ' and after[0] != '\t')) continue;
        const rest = util.trimSpace(after);
        var end: usize = 0;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        if (end == 0) continue;
        return std.fmt.parseInt(u32, rest[0..end], 10) catch continue;
    }
    return null;
}

fn isAsciiSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0b or ch == 0x0c;
}

/// Drops a trailing form-feed and any trailing whitespace after it (`/\f\s*$/`).
fn stripTrailingFormFeed(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and isAsciiSpace(s[end - 1]) and s[end - 1] != '\x0c') end -= 1;
    if (end > 0 and s[end - 1] == '\x0c') return s[0 .. end - 1];
    return s;
}

/// Drops a truncated multibyte UTF-8 sequence at the end of a byte-capped slice.
fn trimIncompleteUtf8Tail(s: []const u8) []const u8 {
    if (s.len == 0) return s;
    var start = s.len;
    const min_start = s.len -| 3;
    while (start > min_start) {
        start -= 1;
        const b = s[start];
        if ((b & 0xc0) != 0x80) {
            const need = std.unicode.utf8ByteSequenceLength(b) catch return s;
            if (s.len - start < need) return s[0..start];
            return s;
        }
    }
    return s;
}

// ---- tests ------------------------------------------------------------------

const FakePoppler = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    env: Environ.Map,
    dir: []const u8,
    cancel: Cancel = .{},

    fn init(f: *FakePoppler) !void {
        f.* = .{ .arena = .init(std.testing.allocator), .tmp = std.testing.tmpDir(.{}), .env = undefined, .dir = undefined };
        const a = f.arena.allocator();
        const io = std.testing.io;
        f.dir = try f.tmp.dir.realPathFileAlloc(io, ".", a);
        try f.tmp.dir.createDirPath(io, "bin");
        f.env = .init(a);
        try f.env.put("PATH", try std.fmt.allocPrint(a, "{s}/bin:/usr/bin:/bin", .{f.dir}));
    }

    fn deinit(f: *FakePoppler) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn writeTool(f: *FakePoppler, name: []const u8, script: []const u8) !void {
        const sub = try std.fmt.allocPrint(f.arena.allocator(), "bin/{s}", .{name});
        try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub, .data = script, .flags = .{ .permissions = .executable_file } });
    }

    fn writeFile(f: *FakePoppler, name: []const u8, data: []const u8) ![]const u8 {
        try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
        return std.fs.path.join(f.arena.allocator(), &.{ f.dir, name });
    }
};

test "pdf: parsePageRange and resolveRange" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqual(Range{ .first = 5, .last = 5 }, parsePageRange("5").?);
    try std.testing.expectEqual(Range{ .first = 3, .last = 3 }, parsePageRange("  3  ").?);
    try std.testing.expectEqual(Range{ .first = 1, .last = 10 }, parsePageRange("1-10").?);
    try std.testing.expectEqual(Range{ .first = 3, .last = null }, parsePageRange("3-").?);
    for ([_][]const u8{ "", "   ", "0", "-1", "10-5", "abc", "1-2-3", "1a", "1-0" }) |bad| {
        try std.testing.expect(parsePageRange(bad) == null);
    }

    try std.testing.expectEqual(ResolvedRange.reference, try resolveRange(a, 30, null));
    const open = try resolveRange(a, 30, .{ .first = 11, .last = null });
    try std.testing.expectEqual(@as(u32, 11), open.pages.first);
    try std.testing.expectEqual(@as(u32, 30), open.pages.last);
    try std.testing.expectEqual(ErrorKind.range, (try resolveRange(a, 30, .{ .first = 10, .last = null })).err.kind);
    try std.testing.expectEqual(ErrorKind.range, (try resolveRange(a, 2, .{ .first = 3, .last = 3 })).err.kind);
    try std.testing.expectEqual(ErrorKind.corrupted, (try resolveRange(a, 0, null)).err.kind);
}

test "pdf: TextCollector budgets, truncation and partial page" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Complete range with unread pages remaining.
    var c1 = TextCollector.init(3, 5, max_output_tokens);
    for ([_]u32{ 3, 4, 5 }) |p| try std.testing.expect(try c1.add(a, p, "page", true));
    const r1 = (try c1.finish(a, 10, false)).ok;
    try std.testing.expectEqual(@as(?u32, 5), r1.last_complete_page);
    try std.testing.expectEqual(@as(?u32, 6), r1.next_page);
    try std.testing.expect(!r1.truncated);
    try std.testing.expect(std.mem.find(u8, r1.content, "[Next unread page: 6.]") != null);

    // Keeps complete page 3 and stops before oversized page 4.
    var c2 = TextCollector.init(3, 5, 1000);
    try std.testing.expect(try c2.add(a, 3, "完整的一页", true));
    const big_cjk = try a.alloc(u8, 2000 * 3);
    for (0..2000) |i| @memcpy(big_cjk[i * 3 ..][0..3], "大");
    try std.testing.expect(!try c2.add(a, 4, big_cjk, true));
    const r2 = (try c2.finish(a, 5, false)).ok;
    try std.testing.expectEqual(@as(?u32, 3), r2.last_complete_page);
    try std.testing.expectEqual(@as(?u32, 4), r2.next_page);
    try std.testing.expect(r2.truncated);
    try std.testing.expect(std.mem.find(u8, r2.content, "大") == null);
    try std.testing.expect(std.mem.find(u8, r2.content, "[Text truncated. Continue with pages: \"4-5\".]") != null);

    // Oversized first page produces valid UTF-8 partial output without skipping.
    var c3 = TextCollector.init(3, 5, 1000);
    const pattern = "𠮷中文";
    const huge = try a.alloc(u8, pattern.len * 1000);
    for (0..1000) |i| @memcpy(huge[i * pattern.len ..][0..pattern.len], pattern);
    try std.testing.expect(!try c3.add(a, 3, huge, true));
    const r3 = (try c3.finish(a, 5, false)).ok;
    try std.testing.expectEqual(@as(?u32, 3), r3.partial_page);
    try std.testing.expect(r3.last_complete_page == null);
    try std.testing.expect(r3.next_page == null);
    try std.testing.expect(r3.truncated);
    try std.testing.expect(std.unicode.utf8ValidateSlice(r3.content));
    try std.testing.expect(tokens.text(r3.content) <= 1000);
    try std.testing.expect(std.mem.find(u8, r3.content, "cannot resume within this page") != null);

    // Tiny token budget fails when even the no-text notice does not fit.
    var c4 = TextCollector.init(1, 1, 10);
    _ = try c4.add(a, 1, "", true);
    try std.testing.expectEqual(TextCollector.Finished.budget_too_small, try c4.finish(a, 1, true));
}

test "pdf: stand-in poppler covers success, ranges, errors, security, timeout, and cancel" {
    var f: FakePoppler = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const io = std.testing.io;

    try f.writeTool("pdfinfo",
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && { printf 'pdfinfo version 26.0.0\n' >&2; exit 0; }
        \\[ "$1" = "--" ] && shift
        \\case "$1" in
        \\  *enc.pdf) printf 'Command Line Error: Incorrect password\n' >&2; exit 1 ;;
        \\  *bad.pdf) printf 'Syntax Error: Couldn'\''t read xref table\n' >&2; exit 1 ;;
        \\  *many.pdf) printf 'Pages:          12\n' ;;
        \\  *multi.pdf) printf 'Pages:          3\n' ;;
        \\  *) printf 'Pages:          1\n' ;;
        \\esac
        \\
    );
    try f.writeTool("pdftotext",
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && { printf 'pdftotext version 26.0.0\n' >&2; exit 99; }
        \\p=1
        \\while [ $# -gt 0 ]; do
        \\  case "$1" in
        \\    -f) p="$2"; shift 2 ;;
        \\    -l|-enc) shift 2 ;;
        \\    --) shift; break ;;
        \\    *) break ;;
        \\  esac
        \\done
        \\in="$1"
        \\case "$in" in
        \\  *blank.pdf) printf '\f' ;;
        \\  *-dash.pdf) printf 'DASH-OK\n\f' ;;
        \\  *) printf 'PAGE-%s-TEXT\n\f' "$p" ;;
        \\esac
        \\
    );

    const one = try f.writeFile("one.pdf", "%PDF-1.4");
    const r1 = (try read(a, io, &f.env, one, .{ .cancel = &f.cancel })).text;
    try std.testing.expectEqualStrings("\n--- Page 1 ---\nPAGE-1-TEXT\n\n\n[PDF requested pages 1-1; last complete page: 1.]", r1.content);

    // Multi-page with range and next unread page notice.
    const multi = try f.writeFile("multi.pdf", "%PDF-1.4");
    const r2 = (try read(a, io, &f.env, multi, .{ .range = .{ .first = 1, .last = 2 }, .cancel = &f.cancel })).text;
    try std.testing.expect(std.mem.find(u8, r2.content, "--- Page 1 ---\nPAGE-1-TEXT") != null);
    try std.testing.expect(std.mem.find(u8, r2.content, "--- Page 2 ---\nPAGE-2-TEXT") != null);
    try std.testing.expect(std.mem.find(u8, r2.content, "[Next unread page: 3.]") != null);

    // >10 pages without range returns reference.
    const many = try f.writeFile("many.pdf", "%PDF-1.4");
    const r3 = (try read(a, io, &f.env, many, .{ .cancel = &f.cancel })).reference;
    try std.testing.expectEqual(@as(u32, 12), r3.page_count);

    // Leading dash in filename is passed after `--`.
    const dash = try f.writeFile("-dash.pdf", "%PDF-1.4");
    const r4 = (try read(a, io, &f.env, dash, .{ .cancel = &f.cancel })).text;
    try std.testing.expect(std.mem.find(u8, r4.content, "DASH-OK") != null);

    // Scanned/blank PDF emits no-text notice.
    const blank = try f.writeFile("blank.pdf", "%PDF-1.4");
    const r5 = (try read(a, io, &f.env, blank, .{ .cancel = &f.cancel })).text;
    try std.testing.expect(std.mem.startsWith(u8, r5.content, "No text was extracted from this PDF."));

    // Empty, directory, encrypted, corrupt.
    const empty = try f.writeFile("empty.pdf", "");
    try std.testing.expectEqual(ErrorKind.empty, (try read(a, io, &f.env, empty, .{ .cancel = &f.cancel })).err.kind);
    try std.testing.expectEqual(ErrorKind.not_file, (try read(a, io, &f.env, f.dir, .{ .cancel = &f.cancel })).err.kind);
    const enc = try f.writeFile("enc.pdf", "%PDF-1.4");
    const enc_err = (try read(a, io, &f.env, enc, .{ .cancel = &f.cancel })).err;
    try std.testing.expectEqual(ErrorKind.password_protected, enc_err.kind);
    try std.testing.expect(std.mem.find(u8, enc_err.message, "Incorrect password") != null);
    const bad = try f.writeFile("bad.pdf", "not a pdf");
    try std.testing.expectEqual(ErrorKind.corrupted, (try read(a, io, &f.env, bad, .{ .cancel = &f.cancel })).err.kind);

    // Output bomb is capped cleanly as a partial page.
    try f.writeTool("pdftotext",
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\exec yes "0123456789abcdef"
        \\
    );
    const bomb = (try read(a, io, &f.env, one, .{ .cancel = &f.cancel })).text;
    try std.testing.expect(bomb.truncated);
    try std.testing.expectEqual(@as(?u32, 1), bomb.partial_page);
    try std.testing.expect(bomb.content.len <= max_output_bytes);

    // Hanging tool respects timeout and kills its process group promptly.
    try f.writeTool("pdftotext",
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\sleep 30 &
        \\wait
        \\
    );
    const t0 = util.monoMs(io);
    const to = (try read(a, io, &f.env, one, .{ .timeout_ms = 120, .cancel = &f.cancel })).err;
    try std.testing.expectEqual(ErrorKind.timed_out, to.kind);
    try std.testing.expect(util.monoMs(io) - t0 < 2000);

    // Cancellation interrupts immediately.
    f.cancel.set();
    try std.testing.expectEqual(Outcome.canceled, try read(a, io, &f.env, one, .{ .cancel = &f.cancel }));
    f.cancel = .{};

    // Missing Poppler returns clear install instructions.
    var empty_env: Environ.Map = .init(a);
    try empty_env.put("PATH", "/nonexistent");
    const miss = (try read(a, io, &empty_env, one, .{ .cancel = &f.cancel })).err;
    try std.testing.expectEqual(ErrorKind.unavailable, miss.kind);
    try std.testing.expect(std.mem.find(u8, miss.message, "poppler-utils") != null);

    // Continuous stderr flood still obeys timeout instead of starving deadline checks.
    try f.writeTool("pdftotext",
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && { printf 'wrapper version info\npdftotext version 26.0.0\n' >&2; exit 99; }
        \\exec yes "Syntax Error: flood" >&2
        \\
    );
    const t_flood = util.monoMs(io);
    const flood_err = (try read(a, io, &f.env, one, .{ .timeout_ms = 120, .cancel = &f.cancel })).err;
    try std.testing.expectEqual(ErrorKind.timed_out, flood_err.kind);
    try std.testing.expect(util.monoMs(io) - t_flood < 2000);

    // Background helper spawned by pdftotext is killed when the leader exits.
    const helper_pid_file = try std.fs.path.join(a, &.{ f.dir, "helper.pid" });
    try f.writeTool("pdftotext", try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\sleep 30 </dev/null >/dev/null 2>&1 &
        \\printf '%d\n' "$!" > "{s}"
        \\printf 'OK\n\f'
        \\
    , .{helper_pid_file}));
    const with_helper = (try read(a, io, &f.env, one, .{ .cancel = &f.cancel })).text;
    try std.testing.expect(std.mem.find(u8, with_helper.content, "OK") != null);
    const pid_txt = util.trimSpace(util.readFile(a, io, helper_pid_file, 64).?);
    const helper_pid = try std.fmt.parseInt(child.Pid, pid_txt, 10);
    // Give the kernel a brief moment to deliver SIGKILL to the background helper.
    const wait_dead = util.monoMs(io) + 500;
    while (std.c.kill(helper_pid, @fromBackingInt(@intCast(0))) == 0 and util.monoMs(io) < wait_dead) {
        Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(std.c.kill(helper_pid, @fromBackingInt(@intCast(0))) != 0);

    // maxInt(u32) page number, multi-form-feed blank page, and Pages: metadata lines.
    try std.testing.expectEqual(@as(?u32, 7), parsePageCount("Pages: unknown\nPages:no-space\nPages:   7\n"));
    try std.testing.expect(hasPopplerVersion("wrapper version info\npdftotext version 24.02.0\n"));
    try f.writeTool("pdfinfo",
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\printf 'Pages: 4294967295\n'
        \\
    );
    try f.writeTool("pdftotext",
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\printf '\f\f'
        \\
    );
    const max_p = (try read(a, io, &f.env, one, .{ .range = .{ .first = std.math.maxInt(u32), .last = std.math.maxInt(u32) }, .cancel = &f.cancel })).text;
    try std.testing.expect(std.mem.startsWith(u8, max_p.content, "No text was extracted from this PDF."));
}

test "pdf: real poppler integration (skipped if missing)" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(a);
    const has_info = try findTool(a, io, &env, "pdfinfo");
    const has_text = try findTool(a, io, &env, "pdftotext");
    if (has_info == null or has_text == null) {
        std.debug.print("skipping real poppler test: pdfinfo/pdftotext not found in PATH\n", .{});
        return error.SkipZigTest;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sample =
        "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R 6 0 R] /Count 2 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >> endobj\n" ++
        "4 0 obj << /Length 44 >> stream\n" ++
        "BT /F1 12 Tf 10 100 Td (PDF-PAGE-ONE) Tj ET\n" ++
        "endstream endobj\n" ++
        "5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\n" ++
        "6 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Contents 7 0 R /Resources << /Font << /F1 5 0 R >> >> >> endobj\n" ++
        "7 0 obj << /Length 44 >> stream\n" ++
        "BT /F1 12 Tf 10 100 Td (PDF-PAGE-TWO) Tj ET\n" ++
        "endstream endobj\n" ++
        "xref\n" ++
        "0 8\n" ++
        "0000000000 65535 f \n" ++
        "0000000009 00000 n \n" ++
        "0000000058 00000 n \n" ++
        "0000000121 00000 n \n" ++
        "0000000247 00000 n \n" ++
        "0000000344 00000 n \n" ++
        "0000000414 00000 n \n" ++
        "0000000540 00000 n \n" ++
        "trailer << /Size 8 /Root 1 0 R >>\n" ++
        "startxref\n" ++
        "637\n" ++
        "%%EOF\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.pdf", .data = sample });
    const path = try tmp.dir.realPathFileAlloc(io, "sample.pdf", a);
    var cancel: Cancel = .{};

    const full = (try read(a, io, &env, path, .{ .cancel = &cancel })).text;
    try std.testing.expectEqual(@as(u32, 2), full.page_count);
    try std.testing.expect(std.mem.find(u8, full.content, "PDF-PAGE-ONE") != null);
    try std.testing.expect(std.mem.find(u8, full.content, "PDF-PAGE-TWO") != null);

    const p2 = (try read(a, io, &env, path, .{ .range = .{ .first = 2, .last = 2 }, .cancel = &cancel })).text;
    try std.testing.expect(std.mem.find(u8, p2.content, "PDF-PAGE-ONE") == null);
    try std.testing.expect(std.mem.find(u8, p2.content, "PDF-PAGE-TWO") != null);
}
