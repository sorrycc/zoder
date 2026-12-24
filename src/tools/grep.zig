//! The Grep tool: ripgrep's behavior and QC's output (`tools/ripGrep.ts`)
//! without running `rg`. Results are in path order, which `rg` leaves open.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const regex = @import("../base/regex.zig");
const c = @import("../runtime/contracts.zig");
const Engine = @import("../permission/Engine.zig");
const Host = @import("Host.zig");
const walk = @import("search/walk.zig");
const lines = @import("search/lines.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const timeout_ms = 20_000;
const default_head_limit = 250;
const max_result_chars = 20_000;
const max_file_bytes = 128 << 20;
/// Enough for every page a model asks for; keeps a broad pattern bounded.
const max_collected_bytes = 64 << 20;
const max_line_chars = 500;
const rejected = "Search failed — ripgrep rejected the pattern, glob, or file type without searching:\nrg: ";

/// Version control data, never searched.
pub const vcs_dirs = [_][]const u8{ ".git", ".svn", ".hg", ".bzr", ".jj", ".sl" };

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .permission_target = permissionTarget,
    .run = run,
};

pub fn tool(arena: Allocator, host: *Host) Allocator.Error!c.Tool {
    return .{ .ptr = host, .spec = try Host.spec(arena, "Grep"), .vtable = &vtable, .max_result_chars = max_result_chars };
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = true, .concurrency_safe = true };
}

fn validate(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    for (call.input.object.keys(), call.input.object.values()) |key, v| {
        if (v == .string and std.mem.findScalar(u8, v.string, 0) != null)
            return std.fmt.allocPrint(call.arena, "{s} cannot contain null bytes.", .{key}) catch "A parameter contains null bytes.";
    }
    for ([_][]const u8{ "head_limit", "offset" }) |key| {
        const v = json.get(call.input, key) orelse continue;
        if (v != .integer or v.integer < 0) return std.fmt.allocPrint(call.arena, "{s} must be a whole number of 0 or more.{s}", .{
            key, if (std.mem.eql(u8, key, "head_limit")) " Pass 0 for unlimited." else "",
        }) catch "A parameter must be a whole number.";
    }
    return null;
}

fn permissionTarget(ptr: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    const host: *Host = @ptrCast(@alignCast(ptr));
    const path = json.str(call.input, "path");
    return .{ .tool = "Grep", .kind = .{ .read_path = host.absoluteNormalized(call.arena, call.scope.cwd, if (path.len > 0) path else ".") catch path } };
}

pub const Mode = enum { content, files_with_matches, count };

pub const Params = struct {
    pattern: []const u8,
    root: []const u8,
    glob: []const u8 = "",
    type: []const u8 = "",
    mode: Mode = .files_with_matches,
    before: usize = 0,
    after: usize = 0,
    numbers: bool = true,
    ignore_case: bool = false,
    only_matching: bool = false,
    multiline: bool = false,
    /// 0 is unlimited.
    head_limit: usize = default_head_limit,
    offset: usize = 0,

    fn from(call: *const c.ToolCall, root: []const u8) error{BadContext}!Params {
        const v = call.input;
        var p: Params = .{
            .pattern = json.str(v, "pattern"),
            .root = root,
            .glob = json.str(v, "glob"),
            .type = json.str(v, "type"),
            .mode = std.meta.stringToEnum(Mode, json.str(v, "output_mode")) orelse .files_with_matches,
            .numbers = json.boolOr(v, "-n", true),
            .ignore_case = json.boolean(v, "-i"),
            .only_matching = json.boolean(v, "-o"),
            .multiline = json.boolean(v, "multiline"),
            .head_limit = @intCast(json.intOr(v, "head_limit", default_head_limit)),
            .offset = @intCast(json.int(v, "offset")),
        };
        if (p.mode != .content) return p;
        const both = json.get(v, "context") orelse json.get(v, "-C");
        p.before = try lineCount(both orelse json.get(v, "-B"));
        p.after = try lineCount(both orelse json.get(v, "-A"));
        return p;
    }

    fn lineCount(v: ?json.Value) error{BadContext}!usize {
        const x = v orelse return 0;
        if (x != .integer or x.integer < 0) return error.BadContext;
        return @intCast(@min(x.integer, 1_000_000));
    }
};

const State = struct { host: *Host, call: *c.ToolCall, access: Engine.Access };

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const host: *Host = @ptrCast(@alignCast(ptr));
    Host.background(call, cont, State{ .host = host, .call = call, .access = .init(host.engine, call.scope) }, work, null);
}

fn work(s: *State, a: Allocator) Allocator.Error!?c.ToolResult {
    defer s.access.deinit();
    const path = json.str(s.call.input, "path");
    const root = try s.host.absoluteNormalized(a, s.call.scope.cwd, if (path.len > 0) path else ".");
    const p = Params.from(s.call, root) catch
        return Host.failure(a, "Error during grep search operation: Search failed: ripgrep rejected the search input.\nrg: error parsing the number of context lines: value is not a valid number", false);
    var problem: []const u8 = "";
    const io = s.host.rt.io;
    const env = s.host.rt.env;
    const found = search(a, s.host.rt.gpa, io, p, .{
        .config_dir_name = s.host.config_dir_name,
        .home = s.host.home,
        .xdg_config = util.getenv(env, "XDG_CONFIG_HOME"),
        .cancel = s.call.cancel,
        .access = if (s.access.filters()) s.access else null,
    }, &problem) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Rejected => Host.failure(a, try std.mem.concat(a, u8, &.{ rejected, problem }), false),
        error.NoSuchPath => try Host.failed(a, false, "Path does not exist: {s}", .{root}),
        error.Unreadable => try Host.failed(a, false, "Error during grep search operation: {s}: {s}", .{ root, problem }),
    };
    if (found.outcome == .timed_out and found.files.len == 0) return Host.failure(a, "Search timed out. The search did not finish within 20 seconds. Use a narrower path, glob or type.", false);
    return try format(a, s.call.scope, p, found);
}

// ---- search -----------------------------------------------------------------

pub const Context = struct {
    config_dir_name: []const u8,
    home: []const u8,
    xdg_config: []const u8 = "",
    cancel: *const c.Cancel,
    access: ?Engine.Access = null,
};

pub const FileHits = struct {
    /// Below the root, or the name of the root when it is a file.
    rel: []const u8,
    abs: []const u8,
    /// Matching lines, or matches in multi-line mode.
    count: usize = 0,
    mtime_ns: i96 = 0,
    /// Without file names; see `Line`.
    lines: []const Line = &.{},
    /// Offset of the first NUL byte in a file that was named directly.
    binary_at: ?usize = null,

    pub const Line = struct { number: usize, text: []const u8, kind: enum { match, context, separator } };
};

pub const Found = struct {
    files: []const FileHits,
    outcome: walk.Outcome,
    single: bool,
    /// Files over `max_file_bytes`, which were not searched.
    too_large: usize = 0,
};

pub const Error = error{ OutOfMemory, Rejected, NoSuchPath, Unreadable };

const Search = struct {
    a: Allocator,
    gpa: Allocator,
    io: Io,
    p: Params,
    x: Context,
    re: regex.Regex,
    mutex: Io.Mutex = .init,
    out: std.ArrayList(FileHits) = .empty,
    idle: std.ArrayList(*regex.Matcher) = .empty,
    collected: std.atomic.Value(usize) = .init(0),
    too_large: std.atomic.Value(usize) = .init(0),
    /// Why the file that was named directly could not be read.
    unreadable: ?[]const u8 = null,

    fn matcher(s: *Search) Allocator.Error!*regex.Matcher {
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            if (s.idle.pop()) |m| return m;
        }
        const m = try s.a.create(regex.Matcher);
        m.* = try s.re.matcher(s.a);
        return m;
    }

    fn file(ctx: *anyopaque, a: Allocator, dir: Io.Dir, name: []const u8, rel: []const u8) Allocator.Error!void {
        const s: *Search = @ptrCast(@alignCast(ctx));
        const abs = try std.fs.path.join(a, &.{ s.p.root, rel });
        if (s.x.access) |x| if (try x.hides(a, abs)) return;
        try s.one(dir, name, rel, abs, false);
    }

    fn one(s: *Search, dir: Io.Dir, name: []const u8, rel: []const u8, abs: []const u8, explicit: bool) Allocator.Error!void {
        if (s.collected.load(.monotonic) > max_collected_bytes) return;
        var raw = dir.readFileAlloc(s.io, name, s.gpa, .limited(max_file_bytes)) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            if (e == error.StreamTooLong) _ = s.too_large.fetchAdd(1, .monotonic);
            if (explicit) s.unreadable = switch (e) {
                error.StreamTooLong => std.fmt.comptimePrint("the file is larger than {d} MB, so it was not searched", .{max_file_bytes >> 20}),
                error.AccessDenied, error.PermissionDenied => "permission denied",
                else => @errorName(e),
            };
            return;
        };
        defer s.gpa.free(raw);
        if (try fromUtf16(s.gpa, raw)) |converted| {
            s.gpa.free(raw);
            raw = converted;
        }
        var text: []const u8 = raw;
        var hits: FileHits = .{ .rel = rel, .abs = abs };
        if (std.mem.findScalar(u8, raw, 0)) |at| {
            // Binary files are skipped, unless the caller named this one.
            if (!explicit) return;
            hits.binary_at = at;
            std.mem.replaceScalar(u8, raw, 0, '\n');
        }
        if (std.mem.startsWith(u8, raw, "\u{FEFF}")) text = raw[3..];

        const m = try s.matcher();
        defer {
            s.mutex.lockUncancelable(s.io);
            s.idle.append(s.a, m) catch {}; // only costs building another one
            s.mutex.unlock(s.io);
        }
        var scan: lines.Scanner = .{ .matcher = m, .text = text, .multiline = s.p.multiline };
        switch (s.p.mode) {
            .files_with_matches => hits.count = @intFromBool(scan.hit() != null),
            .count => while (scan.hit()) |_| {
                hits.count += 1;
            },
            .content => try s.content(&scan, &hits),
        }
        if (hits.count == 0) return;
        if (s.p.mode == .files_with_matches) {
            const st = dir.statFile(s.io, name, .{}) catch return;
            hits.mtime_ns = st.mtime.toNanoseconds();
        }
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        try s.out.append(s.a, hits);
    }

    fn content(s: *Search, scan: *lines.Scanner, hits: *FileHits) Allocator.Error!void {
        var out: std.ArrayList(FileHits.Line) = .empty;
        const text = scan.text;
        if (s.p.only_matching) {
            while (scan.part()) |x| {
                var it = std.mem.splitScalar(u8, x.text, '\n');
                var n = x.line;
                while (it.next()) |t| : (n += 1) if (t.len > 0) try s.add(&out, n, t, .match);
                hits.count += 1;
                if (s.collected.load(.monotonic) > max_collected_bytes) break;
            }
            hits.lines = out.items;
            return;
        }
        const context = s.p.before > 0 or s.p.after > 0;
        // Lines up to this one are printed.
        var printed: usize = 0;
        // Where the line after the last match starts, and how many may follow.
        var tail: usize = 0;
        var tail_line: usize = 0;
        var after: usize = 0;
        while (scan.hit()) |h| {
            hits.count += 1;
            // Context behind the previous match, up to this one.
            while (after > 0 and tail_line < h.first and tail < text.len) : (after -= 1) {
                const l = lines.lineFrom(text, tail);
                try s.add(&out, tail_line, l.text, .context);
                printed = tail_line;
                tail = l.next;
                tail_line += 1;
            }
            var first = h.first;
            var start = h.start;
            while (first > printed + 1 and h.first - first < s.p.before and start > 0) {
                start = if (std.mem.findScalarLast(u8, text[0 .. start - 1], '\n')) |i| i + 1 else 0;
                first -= 1;
            }
            if (context and printed > 0 and first > printed + 1) try out.append(s.a, .{ .number = 0, .text = "--", .kind = .separator });
            while (first < h.first) : (first += 1) {
                const l = lines.lineFrom(text, start);
                try s.add(&out, first, l.text, .context);
                start = l.next;
            }
            var it = std.mem.splitScalar(u8, text[h.start..h.end], '\n');
            var n = h.first;
            while (it.next()) |t| : (n += 1) if (n > printed) try s.add(&out, n, t, .match);
            printed = h.last;
            tail = h.end + 1;
            tail_line = h.last + 1;
            after = s.p.after;
            if (s.collected.load(.monotonic) > max_collected_bytes) break;
        }
        while (after > 0 and tail < text.len) : (after -= 1) {
            const l = lines.lineFrom(text, tail);
            try s.add(&out, tail_line, l.text, .context);
            tail = l.next;
            tail_line += 1;
        }
        hits.lines = out.items;
    }

    fn add(s: *Search, out: *std.ArrayList(FileHits.Line), number: usize, raw: []const u8, kind: @FieldType(FileHits.Line, "kind")) Allocator.Error!void {
        const text = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        const long = text.len > max_line_chars and util.utf16Len(text) > max_line_chars;
        const shown = if (!long) try s.a.dupe(u8, text) else if (kind == .match) "[Omitted long matching line]" else "[Omitted long context line]";
        _ = s.collected.fetchAdd(@max(shown.len, @sizeOf(FileHits.Line)), .monotonic);
        try out.append(s.a, .{ .number = number, .text = shown, .kind = kind });
    }
};

/// The text behind a UTF-16 byte-order mark as UTF-8, like ripgrep, or null.
fn fromUtf16(gpa: Allocator, raw: []const u8) Allocator.Error!?[]u8 {
    const endian: std.builtin.Endian = if (std.mem.startsWith(u8, raw, "\xff\xfe")) .little else if (std.mem.startsWith(u8, raw, "\xfe\xff")) .big else return null;
    const units = try gpa.alloc(u16, (raw.len - 2) / 2);
    defer gpa.free(units);
    for (units, 0..) |*u, i| u.* = std.mem.nativeToLittle(u16, std.mem.readInt(u16, raw[2 + 2 * i ..][0..2], endian));
    return try std.fmt.allocPrint(gpa, "{f}", .{std.unicode.fmtUtf16Le(units)});
}

/// `a` must be a thread-safe arena; `gpa` holds file contents for a moment.
pub fn search(a: Allocator, gpa: Allocator, io: Io, p: Params, x: Context, problem: *[]const u8) Error!Found {
    var s: Search = .{
        .a = a,
        .gpa = gpa,
        .io = io,
        .p = p,
        .x = x,
        .re = try compilePattern(a, p, problem),
    };

    var globs: std.ArrayList(walk.Rule) = .empty;
    for (vcs_dirs) |d| try globs.append(a, .{ .pattern = d, .negate = true, .dir_only = false, .anchored = false });
    var parts = std.mem.tokenizeAny(u8, p.glob, " \t\r\n");
    while (parts.next()) |part| {
        const whole = std.mem.findScalar(u8, part, '{') != null and std.mem.findScalar(u8, part, '}') != null;
        var pieces = std.mem.splitScalar(u8, part, if (whole) 0 else ',');
        while (pieces.next()) |g| if (g.len > 0) {
            const rule = walk.parseGlob(a, g, problem) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Rejected;
            if (rule) |r| try globs.append(a, r);
        };
    }
    const types = if (p.type.len > 0) try walk.typePatterns(a, p.type) orelse {
        problem.* = try std.fmt.allocPrint(a, "unrecognized file type: {s}", .{p.type});
        return error.Rejected;
    } else null;

    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(io, p.root, .{}) catch return error.NoSuchPath;
    if (st.kind != .directory) {
        const hidden = if (x.access) |access| try access.hides(a, p.root) else false;
        if (st.kind == .file and !hidden) try s.one(cwd, p.root, std.fs.path.basename(p.root), p.root, true);
        if (s.unreadable) |why| {
            problem.* = why;
            return error.Unreadable;
        }
        return .{ .files = s.out.items, .outcome = .complete, .single = true };
    }
    const outcome = try walk.walk(a, io, p.root, .{
        .ignore_files = true,
        .globs = globs.items,
        .types = types,
        .config_dir_name = x.config_dir_name,
        .home = x.home,
        .xdg_config = x.xdg_config,
        .cancel = x.cancel,
        .deadline_ms = util.monoMs(io) + timeout_ms,
    }, .{ .ctx = &s, .file = Search.file });
    std.mem.sort(FileHits, s.out.items, p.mode == .files_with_matches, struct {
        fn lt(newest_first: bool, l: FileHits, r: FileHits) bool {
            if (newest_first and l.mtime_ns != r.mtime_ns) return l.mtime_ns > r.mtime_ns;
            return std.mem.lessThan(u8, l.rel, r.rel);
        }
    }.lt);
    const full = s.collected.load(.monotonic) > max_collected_bytes;
    return .{ .files = s.out.items, .outcome = if (full and outcome == .complete) .too_many else outcome, .single = false, .too_large = s.too_large.load(.monotonic) };
}

fn compilePattern(a: Allocator, p: Params, problem: *[]const u8) error{ OutOfMemory, Rejected }!regex.Regex {
    var diag: regex.Diagnostic = .{};
    const base: regex.Options = .{
        .case_insensitive = p.ignore_case,
        .multiline = true,
        .dot_all = p.multiline,
        .crlf = true,
        .forbid_newline = !p.multiline,
    };
    return regex.Regex.compileDiag(a, p.pattern, base, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPattern => {
            // Mirror QC's retry without `--crlf` when a single-line pattern needs a literal CR.
            if (!p.multiline and diag.cr_not_allowed) {
                var retry = base;
                retry.crlf = false;
                return regex.Regex.compileDiag(a, p.pattern, retry, &diag) catch |e2| switch (e2) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidPattern => {
                        problem.* = try rejectPattern(a, p.pattern, diag);
                        return error.Rejected;
                    },
                };
            }
            problem.* = try rejectPattern(a, p.pattern, diag);
            return error.Rejected;
        },
    };
}

fn rejectPattern(a: Allocator, pattern: []const u8, diag: regex.Diagnostic) Allocator.Error![]const u8 {
    return if (diag.newline_not_allowed)
        "the literal \"\\n\" is not allowed in a regex\n\nSet multiline: true to match across lines."
    else
        try patternProblem(a, pattern, diag);
}

fn patternProblem(a: Allocator, pattern: []const u8, diag: regex.Diagnostic) Allocator.Error![]const u8 {
    for ([_][]const u8{ "(?=", "(?!", "(?<=", "(?<!" }) |look| if (std.mem.find(u8, pattern, look)) |at| {
        const spaces = try a.alloc(u8, at);
        @memset(spaces, ' ');
        return std.fmt.allocPrint(a, "regex parse error:\n    (?:{s})\n       {s}{s}\nerror: look-around, including look-ahead and look-behind, is not supported\n\nPCRE2 cannot be turned on here: write the pattern without backreferences and look-around.", .{
            pattern, spaces, "^^^^"[0..look.len],
        });
    };
    const spaces = try a.alloc(u8, @min(diag.pos, pattern.len));
    @memset(spaces, ' ');
    return std.fmt.allocPrint(a, "regex parse error:\n    (?:{s})\n       {s}^\nerror: {s}", .{ pattern, spaces, diag.msg });
}

// ---- output -----------------------------------------------------------------

fn format(a: Allocator, scope: *const c.Scope, p: Params, found: Found) Allocator.Error!c.ToolResult {
    var r = switch (p.mode) {
        .files_with_matches => try formatFiles(a, scope, p, found),
        .content => try formatContent(a, scope, p, found),
        .count => try formatCount(a, scope, p, found),
    };
    const note: ?[]const u8 = switch (found.outcome) {
        .complete, .canceled => null,
        .timed_out => "\n\n(The search stopped after 20 seconds, so results are incomplete. Use a narrower path, glob or type.)",
        .too_many => "\n\n(There are too many results to collect them all. Use a narrower pattern, path, glob or type.)",
    };
    if (note) |n| r.content = .{ .string = try std.mem.concat(a, u8, &.{ r.content.string, n }) };
    if (found.too_large > 0) r.content = .{ .string = try std.fmt.allocPrint(a, "{s}\n\n({d} file{s} larger than {d} MB {s} not searched.)", .{
        r.content.string, found.too_large, if (found.too_large == 1) "" else "s", max_file_bytes >> 20, if (found.too_large == 1) "was" else "were",
    }) };
    return r;
}

const Page = struct { from: usize, to: usize, limit: ?usize, offset: ?usize };

fn page(p: Params, total: usize) Page {
    const from = @min(p.offset, total);
    const to = if (p.head_limit == 0) total else @min(from + p.head_limit, total);
    return .{ .from = from, .to = to, .limit = if (to < total) p.head_limit else null, .offset = if (p.offset > 0) p.offset else null };
}

/// `limit: 250, offset: 10`, or "".
fn pagination(a: Allocator, x: Page) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (x.limit) |n| try out.print(a, "limit: {d}", .{n});
    if (x.offset) |n| try out.print(a, "{s}offset: {d}", .{ if (out.items.len > 0) ", " else "", n });
    return out.items;
}

fn formatFiles(a: Allocator, scope: *const c.Scope, p: Params, found: Found) Allocator.Error!c.ToolResult {
    const total = found.files.len;
    const x = page(p, total);
    var names: std.ArrayList([]const u8) = .empty;
    for (found.files[x.from..x.to]) |f| try names.append(a, try Host.relative(a, scope, f.abs));
    const note = try pagination(a, x);
    const text = if (total == 0)
        "No files found"
    else if (names.items.len == 0)
        try std.fmt.allocPrint(a, "No entries at this offset. [Showing results with pagination = {s}]", .{note})
    else
        try std.fmt.allocPrint(a, "Found {d} file{s}{s}{s}\n{s}", .{
            names.items.len, if (names.items.len == 1) "" else "s", if (note.len > 0) " " else "", note, try std.mem.join(a, "\n", names.items),
        });
    var shown: []const []const u8 = names.items;
    var bytes: usize = 0;
    for (names.items, 0..) |n, i| {
        bytes += n.len + 3;
        if (bytes > max_result_chars - 300) {
            shown = names.items[0..i];
            break;
        }
    }
    return .{ .content = .{ .string = text }, .structured = try json.object(a, .{
        .mode = "files_with_matches",
        .filenames = shown,
        .numFiles = names.items.len,
        .totalFiles = @as(?usize, if (total > 0) total else null),
        .appliedLimit = x.limit,
        .appliedOffset = if (total > 0) x.offset else null,
        .truncated = x.limit != null or (x.offset != null and total > 0) or shown.len < names.items.len or found.outcome != .complete,
    }) };
}

fn formatContent(a: Allocator, scope: *const c.Scope, p: Params, found: Found) Allocator.Error!c.ToolResult {
    var total: usize = 0;
    const context = p.before > 0 or p.after > 0;
    for (found.files, 0..) |f, i| {
        total += f.lines.len + @intFromBool(f.binary_at != null);
        if (context and i > 0) total += 1; // the separator between files
    }
    const x = page(p, total);
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (found.files, 0..) |f, i| {
        const name = if (found.single) "" else try Host.relative(a, scope, f.abs);
        if (context and i > 0) {
            if (n >= x.from and n < x.to) try line(a, &out, "--", .{});
            n += 1;
        }
        for (f.lines) |l| {
            defer n += 1;
            if (n < x.from or n >= x.to) continue;
            if (l.kind == .separator) {
                try line(a, &out, "--", .{});
                continue;
            }
            const mark: u8 = if (l.kind == .match) ':' else '-';
            if (out.items.len > 0) try out.append(a, '\n');
            if (name.len > 0) try out.print(a, "{s}{c}", .{ name, mark });
            if (p.numbers) try out.print(a, "{d}{c}", .{ l.number, mark });
            try out.appendSlice(a, l.text);
        }
        if (f.binary_at) |at| {
            if (n >= x.from and n < x.to) try line(a, &out, "binary file matches (found \"\\0\" byte around offset {d})", .{at});
            n += 1;
        }
    }
    const body = out.items;
    const note = try pagination(a, x);
    const text = if (total == 0)
        "No matches found"
    else if (note.len == 0)
        body
    else
        try std.fmt.allocPrint(a, "{s}\n\n[Showing results with pagination = {s}]", .{ if (x.to == x.from) "No entries at this offset" else body, note });
    const short = bounded(body);
    return .{ .content = .{ .string = text }, .structured = try json.object(a, .{
        .mode = "content",
        .numFiles = 0,
        .filenames = json.emptyArray(a),
        .content = short,
        .numLines = x.to - x.from,
        .totalLines = @as(?usize, if (total > 0) total else null),
        .appliedLimit = x.limit,
        .appliedOffset = if (total > 0) x.offset else null,
        .truncated = x.limit != null or (x.offset != null and total > 0) or short.len < body.len or found.outcome != .complete,
    }) };
}

fn line(a: Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    if (out.items.len > 0) try out.append(a, '\n');
    try out.print(a, fmt, args);
}

/// Whole lines that fit into the structured result.
fn bounded(s: []const u8) []const u8 {
    if (s.len <= max_result_chars - 400) return s;
    const cut = util.cutUtf8(s, max_result_chars - 400);
    return cut[0 .. std.mem.findScalarLast(u8, cut, '\n') orelse cut.len];
}

fn formatCount(a: Allocator, scope: *const c.Scope, p: Params, found: Found) Allocator.Error!c.ToolResult {
    const total = found.files.len;
    const x = page(p, total);
    var matches: usize = 0;
    for (found.files) |f| matches += f.count;
    var out: std.ArrayList(u8) = .empty;
    for (found.files[x.from..x.to]) |f| try line(a, &out, "{s}:{d}", .{ try Host.relative(a, scope, f.abs), f.count });
    const note = try pagination(a, x);
    const text = if (total == 0) "No matches found" else try std.fmt.allocPrint(a, "{s}\n\nFound {d} total occurrence{s} across {d} file{s}.{s}{s}", .{
        if (x.to == x.from) "No entries at this offset" else out.items,
        matches,
        if (matches == 1) "" else "s",
        total,
        if (total == 1) "" else "s",
        if (note.len > 0) " with pagination = " else "",
        note,
    });
    const short = bounded(out.items);
    return .{ .content = .{ .string = text }, .structured = try json.object(a, .{
        .mode = "count",
        .numFiles = total,
        .filenames = json.emptyArray(a),
        .content = short,
        .numMatches = matches,
        .appliedLimit = x.limit,
        .appliedOffset = if (total > 0) x.offset else null,
        .truncated = x.limit != null or (x.offset != null and total > 0) or short.len < out.items.len or found.outcome != .complete,
    }) };
}

test "grep: UTF-16 is searched, and a file that cannot be read is an error" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "le", .data = "\xff\xfea\x00\n\x00h\x00i\x00\n\x00" });
    try tmp.dir.writeFile(io, .{ .sub_path = "be", .data = "\xfe\xff\x00h\x00i" });
    {
        const big = try tmp.dir.createFile(io, "big", .{});
        defer big.close(io);
        try big.setLength(io, max_file_bytes + 1); // sparse
    }
    const cancel: c.Cancel = .{};
    const x: Context = .{ .config_dir_name = ".qoder", .home = "/none", .cancel = &cancel };
    var problem: []const u8 = "";
    const found = try search(a, std.testing.allocator, io, .{ .pattern = "^hi$", .root = root, .mode = .content }, x, &problem);
    try std.testing.expectEqual(2, found.files.len);
    try std.testing.expectEqualStrings("be", found.files[0].rel);
    try std.testing.expectEqual(2, found.files[1].lines[0].number);
    try std.testing.expectEqual(1, found.too_large);
    const big = try std.fs.path.join(a, &.{ root, "big" });
    try std.testing.expectError(error.Unreadable, search(a, std.testing.allocator, io, .{ .pattern = "hi", .root = big }, x, &problem));
}

test "grep: newline in classes, escapes, alternations, and multiline" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = "foo bar\nfoo\nbar\n foo\n\\nlit\na\tb\n" });
    const cancel: c.Cancel = .{};
    const x: Context = .{ .config_dir_name = ".qoder", .home = "/none", .cancel = &cancel };
    var problem: []const u8 = "";

    const single_line_hits = [_]struct { []const u8, usize }{
        .{ "foo[^\\n]*bar", 1 },
        .{ "[\\n ]foo", 4 },
        .{ "[\\x09-\\x0b]", 6 },
        .{ "foo\\s+bar", 1 },
        .{ "foo\\W+bar", 1 },
        .{ "foo[^x]*bar", 1 },
        .{ "\\\\n", 5 },
    };
    for (single_line_hits) |tc| {
        const found = try search(a, std.testing.allocator, io, .{ .pattern = tc[0], .root = root, .mode = .content }, x, &problem);
        try std.testing.expectEqual(1, found.files.len);
        try std.testing.expectEqual(1, found.files[0].lines.len);
        try std.testing.expectEqual(tc[1], found.files[0].lines[0].number);
    }

    const empty_class = try search(a, std.testing.allocator, io, .{ .pattern = "[a&&[\\n]]", .root = root, .mode = .content }, x, &problem);
    try std.testing.expectEqual(0, empty_class.files.len);

    const alt_class = try search(a, std.testing.allocator, io, .{ .pattern = "foo|[\\n ]", .root = root, .mode = .content }, x, &problem);
    try std.testing.expectEqual(1, alt_class.files.len);
    try std.testing.expectEqual(3, alt_class.files[0].lines.len);

    const nl_msg = "the literal \"\\n\" is not allowed in a regex\n\nSet multiline: true to match across lines.";
    for ([_][]const u8{ "foo\\nbar", "\\n", "\n", "\\x0a", "\\u{a}", "\\\\\\n", "foo|\\n", "[\\n]" }) |pat| {
        problem = "";
        try std.testing.expectError(error.Rejected, search(a, std.testing.allocator, io, .{ .pattern = pat, .root = root }, x, &problem));
        try std.testing.expectEqualStrings(nl_msg, problem);
    }

    // Malformed patterns keep their regex parse error.
    problem = "";
    try std.testing.expectError(error.Rejected, search(a, std.testing.allocator, io, .{ .pattern = "[\\n", .root = root }, x, &problem));
    try std.testing.expect(std.mem.find(u8, problem, "unclosed character class") != null);

    problem = "";
    try std.testing.expectError(error.Rejected, search(a, std.testing.allocator, io, .{ .pattern = "(?=\\n)", .root = root }, x, &problem));
    try std.testing.expect(std.mem.find(u8, problem, "look-around") != null);

    // multiline: true accepts literal `\n` and `[\n]` and matches across lines.
    const ml = try search(a, std.testing.allocator, io, .{ .pattern = "foo\\nbar", .root = root, .mode = .content, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, ml.files.len);
    try std.testing.expectEqual(2, ml.files[0].lines.len);
    try std.testing.expectEqual(2, ml.files[0].lines[0].number);
    try std.testing.expectEqual(3, ml.files[0].lines[1].number);

    const ml_cls = try search(a, std.testing.allocator, io, .{ .pattern = "[\\n]bar", .root = root, .mode = .content, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, ml_cls.files.len);
    try std.testing.expectEqual(2, ml_cls.files[0].lines[0].number);
    try std.testing.expectEqual(3, ml_cls.files[0].lines[1].number);
}

test "grep: CR patterns and CRLF, LF, mixed, and lone CR files" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "one\r\nfoo\r\nbar\r\ntwo\r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lf.txt", .data = "one\nfoo\nbar\ntwo\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mixed.txt", .data = "one\nfoo\r\nbar\ntwo\r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lone_cr.txt", .data = "one\nfoo\rbar\nbaz\r" });
    try tmp.dir.writeFile(io, .{ .sub_path = "only_cr.txt", .data = "foo\rbar\r" });
    try tmp.dir.writeFile(io, .{ .sub_path = "utf16_crlf.txt", .data = "\xff\xfef\x00o\x00o\x00\r\x00\n\x00b\x00a\x00r\x00\r\x00\n\x00" });
    var exact500: [502]u8 = @splat('a');
    exact500[500] = '\r';
    exact500[501] = '\n';
    try tmp.dir.writeFile(io, .{ .sub_path = "exact500.txt", .data = &exact500 });

    const cancel: c.Cancel = .{};
    const x: Context = .{ .config_dir_name = ".qoder", .home = "/none", .cancel = &cancel };
    var problem: []const u8 = "";

    // `\r$` finds all files with CRLF or trailing lone CR, and skips LF-only files.
    const cr_end_files = try search(a, std.testing.allocator, io, .{ .pattern = "\\r$", .root = root, .mode = .count }, x, &problem);
    try std.testing.expectEqual(6, cr_end_files.files.len);
    const want_cr_end_counts = [_]struct { []const u8, usize }{
        .{ "crlf.txt", 4 },
        .{ "exact500.txt", 1 },
        .{ "lone_cr.txt", 1 },
        .{ "mixed.txt", 2 },
        .{ "only_cr.txt", 1 },
        .{ "utf16_crlf.txt", 2 },
    };
    for (want_cr_end_counts, cr_end_files.files) |want, got| {
        try std.testing.expectEqualStrings(want[0], got.rel);
        try std.testing.expectEqual(want[1], got.count);
    }

    // `[\r]` finds internal lone CR too (line 2 and line 3 of lone_cr.txt).
    const cr_cls_mixed = try search(a, std.testing.allocator, io, .{ .pattern = "[\\r]", .root = root, .glob = "lone_cr.txt", .mode = .content }, x, &problem);
    try std.testing.expectEqual(1, cr_cls_mixed.files.len);
    try std.testing.expectEqual(2, cr_cls_mixed.files[0].lines.len);
    try std.testing.expectEqual(2, cr_cls_mixed.files[0].lines[0].number);
    try std.testing.expectEqualStrings("foo\rbar", cr_cls_mixed.files[0].lines[0].text);
    try std.testing.expectEqual(3, cr_cls_mixed.files[0].lines[1].number);
    try std.testing.expectEqualStrings("baz", cr_cls_mixed.files[0].lines[1].text);

    // `-o` with `[\r]` emits empty text per CR match (trailing CR stripped) and two hits on `only_cr.txt`.
    const cr_cls_o = try search(a, std.testing.allocator, io, .{ .pattern = "[\\r]", .root = root, .glob = "only_cr.txt", .mode = .content, .only_matching = true }, x, &problem);
    try std.testing.expectEqual(1, cr_cls_o.files.len);
    try std.testing.expectEqual(2, cr_cls_o.files[0].lines.len);
    try std.testing.expectEqualStrings("", cr_cls_o.files[0].lines[0].text);
    try std.testing.expectEqualStrings("", cr_cls_o.files[0].lines[1].text);

    // `foo\r` with context lines strips trailing CR on both match and context lines, and keeps internal CR.
    const foo_cr_ctx = try search(a, std.testing.allocator, io, .{ .pattern = "foo\\r", .root = root, .glob = "crlf.txt", .mode = .content, .before = 1, .after = 1 }, x, &problem);
    try std.testing.expectEqual(1, foo_cr_ctx.files.len);
    try std.testing.expectEqual(3, foo_cr_ctx.files[0].lines.len);
    try std.testing.expectEqualStrings("one", foo_cr_ctx.files[0].lines[0].text);
    try std.testing.expectEqual(.context, foo_cr_ctx.files[0].lines[0].kind);
    try std.testing.expectEqualStrings("foo", foo_cr_ctx.files[0].lines[1].text);
    try std.testing.expectEqual(.match, foo_cr_ctx.files[0].lines[1].kind);
    try std.testing.expectEqualStrings("bar", foo_cr_ctx.files[0].lines[2].text);
    try std.testing.expectEqual(.context, foo_cr_ctx.files[0].lines[2].kind);

    // `foo\r` with `-o` strips trailing CR; `foo\rbar` with `-o` preserves internal CR.
    const foo_cr_o = try search(a, std.testing.allocator, io, .{ .pattern = "foo\\r", .root = root, .glob = "crlf.txt", .mode = .content, .only_matching = true }, x, &problem);
    try std.testing.expectEqual(1, foo_cr_o.files.len);
    try std.testing.expectEqualStrings("foo", foo_cr_o.files[0].lines[0].text);

    const foo_cr_bar_o = try search(a, std.testing.allocator, io, .{ .pattern = "foo\\rbar", .root = root, .glob = "lone_cr.txt", .mode = .content, .only_matching = true }, x, &problem);
    try std.testing.expectEqual(1, foo_cr_bar_o.files.len);
    try std.testing.expectEqualStrings("foo\rbar", foo_cr_bar_o.files[0].lines[0].text);

    // `\x0d` and `\u{d}` also trigger the non-CRLF fallback.
    for ([_][]const u8{ "\\x0d", "\\u{d}" }) |pat| {
        const hit = try search(a, std.testing.allocator, io, .{ .pattern = pat, .root = root, .glob = "crlf.txt", .mode = .count }, x, &problem);
        try std.testing.expectEqual(1, hit.files.len);
        try std.testing.expectEqual(4, hit.files[0].count);
    }

    // Patterns without CR keep working on CRLF, LF, mixed, and lone-CR files without showing CR.
    const foo_end = try search(a, std.testing.allocator, io, .{ .pattern = "foo$", .root = root, .mode = .content }, x, &problem);
    try std.testing.expectEqual(6, foo_end.files.len);
    for (foo_end.files) |f| {
        try std.testing.expectEqual(1, f.lines.len);
        if (std.mem.eql(u8, f.rel, "lone_cr.txt") or std.mem.eql(u8, f.rel, "only_cr.txt")) {
            try std.testing.expectEqualStrings("foo\rbar", f.lines[0].text);
        } else {
            try std.testing.expectEqualStrings("foo", f.lines[0].text);
        }
    }

    // Non-CR patterns like `[\r ]`, `foo\s`, `foo.`, and `(?s)foo.` do not match CR in single-line mode.
    for ([_][]const u8{ "[\\r ]", "foo\\s", "foo.", "(?s)foo." }) |pat| {
        const none = try search(a, std.testing.allocator, io, .{ .pattern = pat, .root = root, .mode = .files_with_matches }, x, &problem);
        try std.testing.expectEqual(0, none.files.len);
    }

    // A 500-char CRLF line is not omitted after trailing CR stripping.
    for ([_][]const u8{ "^a+$", "^a+\\r$" }) |pat| {
        const long_ok = try search(a, std.testing.allocator, io, .{ .pattern = pat, .root = root, .glob = "exact500.txt", .mode = .content }, x, &problem);
        try std.testing.expectEqual(1, long_ok.files.len);
        try std.testing.expectEqual(500, long_ok.files[0].lines[0].text.len);
    }

    // Single-line patterns requiring `\n` (including `[\r\n]` and `foo\r\nbar`) keep the `\n` error.
    const nl_msg = "the literal \"\\n\" is not allowed in a regex\n\nSet multiline: true to match across lines.";
    for ([_][]const u8{ "[\\r\\n]", "foo\\r\\nbar", "foo\\n\\rbar", "\\r|\\n", "\\n|\\r" }) |pat| {
        problem = "";
        try std.testing.expectError(error.Rejected, search(a, std.testing.allocator, io, .{ .pattern = pat, .root = root }, x, &problem));
        try std.testing.expectEqualStrings(nl_msg, problem);
    }

    // Multiline mode matches `\r\n` across lines and keeps `--crlf` anchors for `\r$`.
    const ml_crlf = try search(a, std.testing.allocator, io, .{ .pattern = "foo\\r\\nbar", .root = root, .mode = .content, .multiline = true }, x, &problem);
    try std.testing.expectEqual(3, ml_crlf.files.len);
    try std.testing.expectEqualStrings("crlf.txt", ml_crlf.files[0].rel);
    try std.testing.expectEqual(2, ml_crlf.files[0].lines.len);
    try std.testing.expectEqualStrings("foo", ml_crlf.files[0].lines[0].text);
    try std.testing.expectEqualStrings("bar", ml_crlf.files[0].lines[1].text);
    try std.testing.expectEqualStrings("mixed.txt", ml_crlf.files[1].rel);
    try std.testing.expectEqualStrings("utf16_crlf.txt", ml_crlf.files[2].rel);

    const ml_cr_end = try search(a, std.testing.allocator, io, .{ .pattern = "\\r$", .root = root, .mode = .count, .multiline = true }, x, &problem);
    try std.testing.expectEqual(2, ml_cr_end.files.len);
    try std.testing.expectEqualStrings("lone_cr.txt", ml_cr_end.files[0].rel);
    try std.testing.expectEqual(1, ml_cr_end.files[0].count);
    try std.testing.expectEqualStrings("only_cr.txt", ml_cr_end.files[1].rel);
    try std.testing.expectEqual(1, ml_cr_end.files[1].count);

    // `[\r\n]\r` triggers the CR retry just like `rg --crlf`, then strips `\n` to match `\r\r`.
    try tmp.dir.writeFile(io, .{ .sub_path = "two_cr.txt", .data = "a\r\rb\n" });
    const cls_cr = try search(a, std.testing.allocator, io, .{ .pattern = "[\\r\\n]\\r", .root = root, .glob = "two_cr.txt", .mode = .count }, x, &problem);
    try std.testing.expectEqual(1, cls_cr.files.len);
    try std.testing.expectEqual(1, cls_cr.files[0].count);
}
