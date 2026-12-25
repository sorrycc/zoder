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
/// Matches ripgrep's `grep-searcher` default line buffer size (`64 * 1024`).
const binary_chunk_bytes = 64 * 1024;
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
    return .{ .ptr = host, .spec = try Host.specForBundle(arena, "Grep", "Grep lean", Host.isLeanPrompt(host.rt.env)), .vtable = &vtable, .max_result_chars = max_result_chars, .align_model_validation_errors = false };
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

fn searchRoot(host: *const Host, a: Allocator, call: *const c.ToolCall) Allocator.Error![]const u8 {
    const path = util.trimJsSpace(json.str(call.input, "path"));
    return host.absoluteNormalized(a, call.scope.cwd, if (path.len > 0) path else ".");
}

fn permissionTarget(ptr: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    const host: *Host = @ptrCast(@alignCast(ptr));
    const path = util.trimJsSpace(json.str(call.input, "path"));
    const fallback = if (path.len > 0) path else ".";
    const root = searchRoot(host, call.arena, call) catch fallback;
    return .{ .tool = "Grep", .kind = .{ .read_path = root } };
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
    const root = try searchRoot(s.host, a, s.call);
    const p = Params.from(s.call, root) catch
        return Host.failure(a, "Error during grep search operation: Search failed: ripgrep rejected the search input.\nrg: error parsing the number of context lines: value is not a valid number", false);
    var problem: []const u8 = "";
    const io = s.host.rt.io;
    const env = s.host.rt.env;
    const timeout_s = walk.timeoutSeconds(env);
    const found = search(a, s.host.rt.gpa, io, p, .{
        .config_dir_name = s.host.config_dir_name,
        .home = s.host.home,
        .xdg_config = util.getenv(env, "XDG_CONFIG_HOME"),
        .cancel = s.call.cancel,
        .access = if (s.access.filters()) s.access else null,
        .timeout_ms = @as(i64, timeout_s) * 1000,
    }, &problem) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Rejected => Host.failure(a, try std.mem.concat(a, u8, &.{ rejected, problem }), false),
        error.NoSuchPath => try Host.failed(a, false, "Path does not exist: {s}", .{root}),
        error.Unreadable => try Host.failed(a, false, "Error during grep search operation: {s}: {s}", .{ root, problem }),
    };
    if (found.outcome == .timed_out and found.files.len == 0) return try Host.failed(a, false, "Search timed out. The search did not finish within {d} seconds. Use a narrower path, glob or type.", .{timeout_s});
    return try format(a, s.call.scope, p, found, timeout_s);
}

// ---- search -----------------------------------------------------------------

pub const Context = struct {
    config_dir_name: []const u8,
    home: []const u8,
    xdg_config: []const u8 = "",
    cancel: *const c.Cancel,
    access: ?Engine.Access = null,
    timeout_ms: i64 = timeout_ms,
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
    /// Post-BOM offset of the first NUL byte encountered, when reported.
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
        const f = dir.openFile(s.io, name, .{}) catch |e| {
            if (explicit) s.unreadable = unreadableReason(e);
            return;
        };
        defer f.close(s.io);
        const fst = f.stat(s.io) catch |e| {
            if (explicit) s.unreadable = unreadableReason(e);
            return;
        };
        if (fst.size > max_file_bytes) {
            _ = s.too_large.fetchAdd(1, .monotonic);
            if (explicit) s.unreadable = unreadableReason(error.StreamTooLong);
            return;
        }

        // Read up to 64 KiB + 3 bytes (UTF-8 BOM) first so real binary files are
        // rejected after one read without loading the rest of the file.
        const max_probe = binary_chunk_bytes + 3;
        var probe_buf: []u8 = &.{};
        defer if (probe_buf.len > 0) s.gpa.free(probe_buf);
        var init_len: usize = 0;
        var init_eof: bool = false;
        if (fst.kind == .file and fst.size == 0) {
            var tiny: [1]u8 = undefined;
            const n = readSome(s.io, f, &tiny) catch |e| {
                if (explicit) s.unreadable = unreadableReason(e);
                return;
            };
            if (n == 0) return;
            probe_buf = try s.gpa.alloc(u8, max_probe);
            probe_buf[0] = tiny[0];
            const more = readSome(s.io, f, probe_buf[1..]) catch |e| {
                if (explicit) s.unreadable = unreadableReason(e);
                return;
            };
            init_len = 1 + more;
            init_eof = init_len < probe_buf.len;
        } else {
            const probe_cap: usize = if (fst.kind == .file and fst.size < max_probe)
                @intCast(fst.size + 1)
            else
                max_probe;
            probe_buf = try s.gpa.alloc(u8, probe_cap);
            init_len = readSome(s.io, f, probe_buf) catch |e| {
                if (explicit) s.unreadable = unreadableReason(e);
                return;
            };
            init_eof = init_len < probe_buf.len;
            // If the file grew past `fst.size` before our read, top up to a full
            // 64 KiB + BOM probe before BOM/NUL classification.
            if (!init_eof and probe_buf.len < max_probe) {
                const full = try s.gpa.alloc(u8, max_probe);
                @memcpy(full[0..init_len], probe_buf[0..init_len]);
                s.gpa.free(probe_buf);
                probe_buf = full;
                const more = readSome(s.io, f, probe_buf[init_len..]) catch |e| {
                    if (explicit) s.unreadable = unreadableReason(e);
                    return;
                };
                init_len += more;
                init_eof = init_len < probe_buf.len;
            }
        }
        const init_buf = probe_buf;

        var hits: FileHits = .{ .rel = rel, .abs = abs };
        const multiline_search = s.p.multiline and s.re.needs_multiline;

        // UTF-16 files carry NUL bytes in normal ASCII text; decode first, then
        // apply the same post-BOM binary rules to the UTF-8 text.
        if (isUtf16Bom(init_buf[0..init_len])) {
            const raw = switch (try readRemainder(s.gpa, s.io, f, init_buf[0..init_len], init_eof, init_len)) {
                .ok => |v| v,
                .err => |why| {
                    if (why == error.StreamTooLong) _ = s.too_large.fetchAdd(1, .monotonic);
                    if (explicit) s.unreadable = unreadableReason(why);
                    return;
                },
            };
            defer s.gpa.free(raw);
            const utf8 = (try fromUtf16(s.gpa, raw)) orelse return;
            defer s.gpa.free(utf8);
            try s.searchMemory(utf8, explicit, multiline_search, &hits);
        } else {
            const has_bom = std.mem.startsWith(u8, init_buf[0..init_len], "\u{FEFF}");
            const start_off: usize = if (has_bom) 3 else 0;
            const c0_end: usize = @min(init_len, start_off + binary_chunk_bytes);
            const chunk0 = init_buf[start_off..c0_end];
            const carry = init_buf[c0_end..init_len];

            // Walked files with a NUL in the first 64 KiB (post-BOM) quit immediately.
            if (!explicit and std.mem.findScalar(u8, chunk0, 0) != null) return;

            if (init_eof and carry.len == 0) {
                try s.searchMemory(chunk0, explicit, multiline_search, &hits);
            } else if (!explicit and !multiline_search) {
                try s.searchWalkStream(f, chunk0, carry, init_eof, init_len, &hits);
            } else {
                const body = switch (try readRemainder(s.gpa, s.io, f, init_buf[start_off..init_len], init_eof, init_len)) {
                    .ok => |v| v,
                    .err => |why| {
                        if (why == error.StreamTooLong) _ = s.too_large.fetchAdd(1, .monotonic);
                        if (explicit) s.unreadable = unreadableReason(why);
                        return;
                    },
                };
                defer s.gpa.free(body);
                try s.searchMemory(body, explicit, multiline_search, &hits);
            }
        }

        if (hits.count == 0) return;
        if (s.p.mode == .files_with_matches) hits.mtime_ns = fst.mtime.toNanoseconds();
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        try s.out.append(s.a, hits);
    }

    /// Searches a walked file in single-line mode using ripgrep's rolling 64 KiB
    /// line buffer: quits before searching the chunk that contains a NUL byte,
    /// stops on the first clean chunk match in `files_with_matches`, and drops
    /// the file on any NUL in `count`.
    fn searchWalkStream(
        s: *Search,
        f: Io.File,
        chunk0: []const u8,
        carry: []const u8,
        init_eof: bool,
        init_raw_len: usize,
        hits: *FileHits,
    ) Allocator.Error!void {
        const m = try s.matcher();
        defer s.releaseMatcher(m);

        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(s.gpa);
        try data.appendSlice(s.gpa, chunk0);

        var line_end: usize = 0;
        var buf_cap: usize = binary_chunk_bytes;
        if (std.mem.findScalarLast(u8, data.items, '\n')) |nl| {
            line_end = nl + 1;
            if (s.p.mode == .files_with_matches) {
                var scan: lines.Scanner = .{ .matcher = m, .text = data.items[0..line_end], .multiline = false };
                if (scan.hit() != null) {
                    hits.count = 1;
                    return;
                }
            }
        }

        var carry_pos: usize = 0;
        var total_raw: usize = init_raw_len;
        var eof = init_eof;

        while (true) {
            const rem = data.items.len - line_end;
            while (rem >= buf_cap) buf_cap *= 2;
            const want = buf_cap - rem;
            const old_len = data.items.len;
            var got: usize = 0;

            if (carry_pos < carry.len) {
                const take = @min(want, carry.len - carry_pos);
                try data.appendSlice(s.gpa, carry[carry_pos .. carry_pos + take]);
                carry_pos += take;
                got += take;
                if (std.mem.findScalar(u8, data.items[old_len .. old_len + got], 0)) |rel_nul| {
                    hits.binary_at = old_len + rel_nul;
                    if (s.p.mode == .files_with_matches or s.p.mode == .count) return;
                    break;
                }
            }
            if (got < want and !eof) {
                const need = want - got;
                const room = max_file_bytes - total_raw;
                const to_read = @min(need, room + 1);
                try data.ensureUnusedCapacity(s.gpa, to_read);
                const dest = data.unusedCapacitySlice()[0..to_read];
                const n = readSome(s.io, f, dest) catch return;
                data.items.len += n;
                total_raw += n;
                got += n;
                if (total_raw > max_file_bytes) {
                    _ = s.too_large.fetchAdd(1, .monotonic);
                    return;
                }
                if (n < to_read) eof = true;
            }

            if (got == 0) {
                const prev_end = line_end;
                line_end = data.items.len;
                if (s.p.mode == .files_with_matches and line_end > prev_end) {
                    var scan: lines.Scanner = .{ .matcher = m, .text = data.items[0..line_end], .multiline = false, .at = prev_end };
                    if (scan.hit() != null) hits.count = 1;
                }
                break;
            }

            if (std.mem.findScalar(u8, data.items[old_len .. old_len + got], 0)) |rel_nul| {
                hits.binary_at = old_len + rel_nul;
                if (s.p.mode == .files_with_matches or s.p.mode == .count) return;
                break;
            }

            if (got < want) {
                const prev_end = line_end;
                line_end = data.items.len;
                if (s.p.mode == .files_with_matches and line_end > prev_end) {
                    var scan: lines.Scanner = .{ .matcher = m, .text = data.items[0..line_end], .multiline = false, .at = prev_end };
                    if (scan.hit() != null) hits.count = 1;
                }
                break;
            }

            if (std.mem.findScalarLast(u8, data.items[line_end..], '\n')) |rel_nl| {
                const prev_end = line_end;
                line_end += rel_nl + 1;
                if (s.p.mode == .files_with_matches) {
                    var scan: lines.Scanner = .{ .matcher = m, .text = data.items[0..line_end], .multiline = false, .at = prev_end };
                    if (scan.hit() != null) {
                        hits.count = 1;
                        return;
                    }
                }
            }
        }

        if (s.p.mode == .files_with_matches) return;
        var scan: lines.Scanner = .{ .matcher = m, .text = data.items[0..line_end], .multiline = false };
        switch (s.p.mode) {
            .files_with_matches => unreachable,
            .count => while (scan.hit()) |_| {
                hits.count += 1;
            },
            .content => try s.content(&scan, hits, false, false),
        }
    }

    fn searchMemory(s: *Search, text_mut: []u8, explicit: bool, multiline_search: bool, hits: *FileHits) Allocator.Error!void {
        const m = try s.matcher();
        defer s.releaseMatcher(m);

        if (!multiline_search) {
            var text: []const u8 = text_mut;
            if (explicit) {
                if (std.mem.findScalar(u8, text_mut, 0)) |at| {
                    hits.binary_at = at;
                    std.mem.replaceScalar(u8, text_mut, 0, '\n');
                }
            } else {
                const cut = chunkedWalkCutoff(text_mut);
                if (cut.binary_at != null and s.p.mode == .count) return;
                hits.binary_at = cut.binary_at;
                text = text_mut[0..cut.end];
            }
            var scan: lines.Scanner = .{ .matcher = m, .text = text, .multiline = false };
            switch (s.p.mode) {
                .files_with_matches => hits.count = @intFromBool(scan.hit() != null),
                .count => while (scan.hit()) |_| {
                    hits.count += 1;
                },
                .content => try s.content(&scan, hits, false, explicit),
            }
            return;
        }

        // True multiline search: inspect initial 64 KiB prefix, keep NUL intact,
        // and check matched/context line spans for NUL during scanning.
        if (std.mem.findScalar(u8, text_mut[0..@min(text_mut.len, binary_chunk_bytes)], 0)) |at| {
            if (!explicit) return;
            hits.binary_at = at;
        }
        var scan: lines.Scanner = .{
            .matcher = m,
            .text = text_mut,
            .multiline = true,
            .coalesce_nl = s.p.mode != .count,
        };
        switch (s.p.mode) {
            .files_with_matches => while (scan.hit()) |h| {
                if (std.mem.findScalar(u8, text_mut[h.start..h.end], 0)) |rel_nul| {
                    if (!explicit) return;
                    if (hits.binary_at == null) hits.binary_at = h.start + rel_nul;
                }
                hits.count = 1;
                break;
            },
            .count => while (scan.hit()) |h| {
                if (std.mem.findScalar(u8, text_mut[h.start..h.end], 0)) |rel_nul| {
                    if (!explicit) {
                        hits.count = 0;
                        return;
                    }
                    if (hits.binary_at == null) hits.binary_at = h.start + rel_nul;
                }
                hits.count += 1;
            },
            .content => try s.content(&scan, hits, true, explicit),
        }
    }

    fn releaseMatcher(s: *Search, m: *regex.Matcher) void {
        s.mutex.lockUncancelable(s.io);
        s.idle.append(s.a, m) catch {}; // only costs building another one
        s.mutex.unlock(s.io);
    }

    fn content(s: *Search, scan: *lines.Scanner, hits: *FileHits, check_nul: bool, explicit: bool) Allocator.Error!void {
        var out: std.ArrayList(FileHits.Line) = .empty;
        const text = scan.text;
        if (s.p.only_matching) {
            if (check_nul) {
                while (scan.hit()) |h| {
                    if (std.mem.findScalar(u8, text[h.start..h.end], 0)) |rel_nul| {
                        if (hits.binary_at == null) hits.binary_at = h.start + rel_nul;
                        if (!explicit) break;
                    }
                    const slice_end = @min(h.end + 1, text.len);
                    var part_scan: lines.Scanner = .{
                        .matcher = scan.matcher,
                        .text = text[0..slice_end],
                        .multiline = true,
                        .at = h.start,
                        .line = h.first,
                        .counted = h.start,
                    };
                    var matched_any = false;
                    while (part_scan.part()) |x| {
                        if (x.line_start > h.end) break;
                        var it = std.mem.splitScalar(u8, x.text, '\n');
                        var n = x.line;
                        while (it.next()) |t| : (n += 1) {
                            if (t.len == 0) continue;
                            if (std.mem.findScalar(u8, t, 0) != null) {
                                matched_any = true;
                                continue;
                            }
                            try s.add(&out, n, t, .match);
                            matched_any = true;
                        }
                        if (s.collected.load(.monotonic) > max_collected_bytes) break;
                    }
                    if (matched_any) hits.count += 1;
                    if (s.collected.load(.monotonic) > max_collected_bytes) break;
                }
                hits.lines = out.items;
                return;
            }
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
            // Context behind the previous match, up to this one.
            while (after > 0 and tail_line < h.first and tail < text.len) : (after -= 1) {
                const l = lines.lineFrom(text, tail);
                if (check_nul) {
                    if (std.mem.findScalar(u8, l.text, 0)) |rel_nul| {
                        if (hits.binary_at == null) hits.binary_at = tail + rel_nul;
                        if (!explicit) {
                            hits.lines = out.items;
                            return;
                        }
                        printed = tail_line;
                        tail = l.next;
                        tail_line += 1;
                        continue;
                    }
                }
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
                if (check_nul) {
                    if (std.mem.findScalar(u8, l.text, 0)) |rel_nul| {
                        if (hits.binary_at == null) hits.binary_at = start + rel_nul;
                        if (!explicit) {
                            if (out.items.len > 0 and out.items[out.items.len - 1].kind == .separator) _ = out.pop();
                            hits.lines = out.items;
                            return;
                        }
                        start = l.next;
                        continue;
                    }
                }
                try s.add(&out, first, l.text, .context);
                start = l.next;
            }
            if (check_nul) {
                if (std.mem.findScalar(u8, text[h.start..h.end], 0)) |rel_nul| {
                    if (hits.binary_at == null) hits.binary_at = h.start + rel_nul;
                    if (!explicit) {
                        if (out.items.len > 0 and out.items[out.items.len - 1].kind == .separator) _ = out.pop();
                        hits.lines = out.items;
                        return;
                    }
                }
            }
            hits.count += 1;
            var it = std.mem.splitScalar(u8, text[h.start..h.end], '\n');
            var n = h.first;
            while (it.next()) |t| : (n += 1) {
                if (n <= printed) continue;
                if (check_nul and std.mem.findScalar(u8, t, 0) != null) continue;
                try s.add(&out, n, t, .match);
            }
            printed = h.last;
            tail = h.end + 1;
            tail_line = h.last + 1;
            after = s.p.after;
            if (s.collected.load(.monotonic) > max_collected_bytes) break;
        }
        while (after > 0 and tail < text.len) : (after -= 1) {
            const l = lines.lineFrom(text, tail);
            if (check_nul) {
                if (std.mem.findScalar(u8, l.text, 0)) |rel_nul| {
                    if (hits.binary_at == null) hits.binary_at = tail + rel_nul;
                    if (!explicit) {
                        hits.lines = out.items;
                        return;
                    }
                    tail = l.next;
                    tail_line += 1;
                    continue;
                }
            }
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

fn isUtf16Bom(raw: []const u8) bool {
    return std.mem.startsWith(u8, raw, "\xff\xfe") or std.mem.startsWith(u8, raw, "\xfe\xff");
}

fn unreadableReason(e: anyerror) []const u8 {
    return switch (e) {
        error.StreamTooLong => std.fmt.comptimePrint("the file is larger than {d} MB, so it was not searched", .{max_file_bytes >> 20}),
        error.AccessDenied, error.PermissionDenied => "permission denied",
        else => @errorName(e),
    };
}

fn readSome(io: Io, f: Io.File, dst: []u8) anyerror!usize {
    var got: usize = 0;
    while (got < dst.len) {
        const n = f.readStreaming(io, &.{dst[got..]}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (n == 0) break;
        got += n;
    }
    return got;
}

const ReadResult = union(enum) { ok: []u8, err: anyerror };

fn readRemainder(gpa: Allocator, io: Io, f: Io.File, prefix: []const u8, eof: bool, init_raw_len: usize) Allocator.Error!ReadResult {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, prefix);
    if (eof) return .{ .ok = try out.toOwnedSlice(gpa) };

    var total_raw: usize = init_raw_len;
    while (true) {
        const room = max_file_bytes - total_raw;
        const step: usize = @min(binary_chunk_bytes, room + 1);
        try out.ensureUnusedCapacity(gpa, step);
        const dest = out.unusedCapacitySlice()[0..step];
        const n = readSome(io, f, dest) catch |e| {
            out.deinit(gpa);
            return .{ .err = e };
        };
        out.items.len += n;
        total_raw += n;
        if (total_raw > max_file_bytes) {
            out.deinit(gpa);
            return .{ .err = error.StreamTooLong };
        }
        if (n < step) break;
    }
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

const WalkCutoff = struct { end: usize, binary_at: ?usize };

/// Simulates ripgrep's rolling 64 KiB `LineBuffer` over in-memory UTF-8 text.
fn chunkedWalkCutoff(text: []const u8) WalkCutoff {
    var line_end: usize = 0;
    var pos: usize = 0;
    var buf_cap: usize = binary_chunk_bytes;
    while (pos < text.len) {
        const rem = pos - line_end;
        while (rem >= buf_cap) buf_cap *= 2;
        const want = buf_cap - rem;
        const next_pos = @min(pos + want, text.len);
        if (std.mem.findScalar(u8, text[pos..next_pos], 0)) |rel| {
            return .{ .end = line_end, .binary_at = pos + rel };
        }
        pos = next_pos;
        if (pos == text.len) return .{ .end = text.len, .binary_at = null };
        if (std.mem.findScalarLast(u8, text[line_end..pos], '\n')) |nl| {
            line_end += nl + 1;
        }
    }
    return .{ .end = text.len, .binary_at = null };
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
        .deadline_ms = util.monoMs(io) + x.timeout_ms,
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

fn format(a: Allocator, scope: *const c.Scope, p: Params, found: Found, timeout_s: u32) Allocator.Error!c.ToolResult {
    var r = switch (p.mode) {
        .files_with_matches => try formatFiles(a, scope, p, found),
        .content => try formatContent(a, scope, p, found),
        .count => try formatCount(a, scope, p, found),
    };
    const note: ?[]const u8 = switch (found.outcome) {
        .complete, .canceled => null,
        .timed_out => try std.fmt.allocPrint(a, "\n\n(The search stopped after {d} seconds, so results are incomplete. Use a narrower path, glob or type.)", .{timeout_s}),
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
            if (n >= x.from and n < x.to) {
                if (name.len > 0)
                    try line(a, &out, "{s}:binary file matches (found \"\\0\" byte around offset {d})", .{ name, at })
                else
                    try line(a, &out, "binary file matches (found \"\\0\" byte around offset {d})", .{at});
            }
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

fn makeNulFile(a: Allocator, prefix: []const u8, nul_pos: usize, suffix: []const u8) ![]u8 {
    var buf = try a.alloc(u8, nul_pos + 1 + suffix.len);
    @memcpy(buf[0..prefix.len], prefix);
    var p = prefix.len;
    while (p < nul_pos) {
        const rem = nul_pos - p;
        if (rem >= 80) {
            @memset(buf[p .. p + 79], 'a');
            buf[p + 79] = '\n';
            p += 80;
        } else {
            @memset(buf[p..nul_pos], 'a');
            p = nul_pos;
        }
    }
    buf[nul_pos] = 0;
    @memcpy(buf[nul_pos + 1 ..], suffix);
    return buf;
}

test "grep: NUL 64 KiB boundary, EOF, BOM, and walked vs explicit across modes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    // NUL just before (65535), at (65536), and after (65537) the 64 KiB boundary.
    try tmp.dir.writeFile(io, .{ .sub_path = "before.txt", .data = try makeNulFile(a, "needle\n", 65535, "\nneedle_after\n") });
    try tmp.dir.writeFile(io, .{ .sub_path = "at.txt", .data = try makeNulFile(a, "needle\n", 65536, "\nneedle_after\n") });
    try tmp.dir.writeFile(io, .{ .sub_path = "after.txt", .data = try makeNulFile(a, "needle\n", 65537, "\nneedle_after\n") });

    // NUL at the very end of the file (EOF) before, at, and past the boundary.
    try tmp.dir.writeFile(io, .{ .sub_path = "eof_before.txt", .data = try makeNulFile(a, "needle\n", 65535, "") });
    try tmp.dir.writeFile(io, .{ .sub_path = "eof_at.txt", .data = try makeNulFile(a, "needle\n", 65536, "") });
    try tmp.dir.writeFile(io, .{ .sub_path = "eof_late.txt", .data = try makeNulFile(a, "needle\n", 70000, "") });

    // Single line > 64 KiB with no newline before NUL at 65536 -> skipped walked.
    const long_line = try a.alloc(u8, 65538);
    @memcpy(long_line[0..6], "needle");
    @memset(long_line[6..65536], 'a');
    long_line[65536] = 0;
    long_line[65537] = '\n';
    try tmp.dir.writeFile(io, .{ .sub_path = "long_line.txt", .data = long_line });

    // UTF-8 BOM shifts the 64 KiB window and binary_offset by 3 bytes.
    const bom_before = try std.mem.concat(a, u8, &.{ "\u{FEFF}", try makeNulFile(a, "needle\n", 65535, "\nneedle_after\n") });
    const bom_at = try std.mem.concat(a, u8, &.{ "\u{FEFF}", try makeNulFile(a, "needle\n", 65536, "\nneedle_after\n") });
    try tmp.dir.writeFile(io, .{ .sub_path = "bom_before.txt", .data = bom_before });
    try tmp.dir.writeFile(io, .{ .sub_path = "bom_at.txt", .data = bom_at });

    // Exact chunk-1/chunk-2 rolling boundary (80-byte lines: chunk 0 = 65520, leftover 16, chunk 1 reads 65520 -> 131056).
    var c1_in = try a.alloc(u8, 160000);
    for (0..2000) |i| {
        @memset(c1_in[i * 80 .. i * 80 + 79], 'a');
        c1_in[i * 80 + 79] = '\n';
    }
    @memcpy(c1_in[820 * 80 .. 820 * 80 + 13], "chunk1_needle");
    const c1_out = try a.dupe(u8, c1_in);
    c1_in[131055] = 0;
    c1_out[131056] = 0;
    try tmp.dir.writeFile(io, .{ .sub_path = "chunk1_in.txt", .data = c1_in });
    try tmp.dir.writeFile(io, .{ .sub_path = "chunk1_out.txt", .data = c1_out });

    const cancel: c.Cancel = .{};
    const x: Context = .{ .config_dir_name = ".qoder", .home = "/none", .cancel = &cancel };
    var problem: []const u8 = "";

    // Walked `content`: only files whose first NUL is >= 65536 after BOM and after a newline appear.
    const walked_content = try search(a, std.testing.allocator, io, .{ .pattern = "needle", .root = root, .mode = .content }, x, &problem);
    const want_walked = [_]struct { []const u8, usize }{
        .{ "after.txt", 65537 },
        .{ "at.txt", 65536 },
        .{ "bom_at.txt", 65536 },
        .{ "chunk1_out.txt", 131056 },
        .{ "eof_at.txt", 65536 },
        .{ "eof_late.txt", 70000 },
    };
    try std.testing.expectEqual(want_walked.len, walked_content.files.len);
    for (want_walked, walked_content.files) |want, got| {
        try std.testing.expectEqualStrings(want[0], got.rel);
        try std.testing.expectEqual(1, got.lines.len);
        try std.testing.expectEqual(want[1], got.binary_at.?);
    }

    // Walked `files_with_matches` matches the exact same 6 files.
    const walked_files = try search(a, std.testing.allocator, io, .{ .pattern = "needle", .root = root, .mode = .files_with_matches }, x, &problem);
    try std.testing.expectEqual(want_walked.len, walked_files.files.len);

    // Walked `count` drops every file where ripgrep's Quit binary detection fires.
    const walked_count = try search(a, std.testing.allocator, io, .{ .pattern = "needle", .root = root, .mode = .count }, x, &problem);
    try std.testing.expectEqual(0, walked_count.files.len);

    // Formatted walked `content` prefixes `<rel>:` before the binary note (even with `-n: false`).
    var scope: c.Scope = undefined;
    scope.workspace.root = root;
    const one_at = try search(a, std.testing.allocator, io, .{ .pattern = "needle", .root = root, .glob = "at.txt", .mode = .content }, x, &problem);
    const fmt_n = try format(a, &scope, .{ .pattern = "needle", .root = root, .mode = .content, .numbers = true }, one_at, walk.default_timeout_seconds);
    try std.testing.expectEqualStrings("at.txt:1:needle\nat.txt:binary file matches (found \"\\0\" byte around offset 65536)", fmt_n.content.string);
    const fmt_no_n = try format(a, &scope, .{ .pattern = "needle", .root = root, .mode = .content, .numbers = false }, one_at, walk.default_timeout_seconds);
    try std.testing.expectEqualStrings("at.txt:needle\nat.txt:binary file matches (found \"\\0\" byte around offset 65536)", fmt_no_n.content.string);

    // Explicit file with NUL before 64 KiB and UTF-8 BOM still searches the whole file and reports post-BOM offset.
    const exp_path = try std.fs.path.join(a, &.{ root, "bom_before.txt" });
    const exp_content = try search(a, std.testing.allocator, io, .{ .pattern = "needle", .root = exp_path, .mode = .content }, x, &problem);
    try std.testing.expectEqual(1, exp_content.files.len);
    try std.testing.expectEqual(2, exp_content.files[0].lines.len);
    try std.testing.expectEqual(65535, exp_content.files[0].binary_at.?);
    const fmt_exp = try format(a, &scope, .{ .pattern = "needle", .root = exp_path, .mode = .content }, exp_content, walk.default_timeout_seconds);
    try std.testing.expect(std.mem.endsWith(u8, fmt_exp.content.string, "\nbinary file matches (found \"\\0\" byte around offset 65535)"));
    try std.testing.expect(std.mem.find(u8, fmt_exp.content.string, "bom_before.txt:") == null);

    const exp_count = try search(a, std.testing.allocator, io, .{ .pattern = "needle", .root = exp_path, .mode = .count }, x, &problem);
    try std.testing.expectEqual(1, exp_count.files.len);
    try std.testing.expectEqual(2, exp_count.files[0].count);
}

test "grep: multiline NUL handling across walked, explicit, context, and -o" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    // File with NUL at 100000: clean matches before & after, plus a match/context touching NUL.
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a, "START\nEND\n");
    for (0..999) |_| {
        try buf.appendNTimes(a, 'a', 99);
        try buf.append(a, '\n');
    }
    try buf.appendSlice(a, "PRE_NUL\n");
    try buf.appendNTimes(a, 'x', 100000 - buf.items.len);
    try buf.appendSlice(a, "\x00ON_NUL\nAFTER1\nAFTER2\n");
    try std.testing.expectEqual(0, buf.items[100000]);
    try tmp.dir.writeFile(io, .{ .sub_path = "late.txt", .data = buf.items });
    try tmp.dir.writeFile(io, .{ .sub_path = "early.txt", .data = "START\nEND\n\x00LATE\nHIT\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "exp.txt", .data = "aaa\x00bbb\nccc\nddd\n" });

    const cancel: c.Cancel = .{};
    const x: Context = .{ .config_dir_name = ".qoder", .home = "/none", .cancel = &cancel };
    var problem: []const u8 = "";

    // Walked `multiline` with early NUL (< 64 KiB) is always skipped.
    const ml_early = try search(a, std.testing.allocator, io, .{ .pattern = "START\\nEND", .root = root, .glob = "early.txt", .mode = .content, .multiline = true }, x, &problem);
    try std.testing.expectEqual(0, ml_early.files.len);

    // Walked `multiline` with single-line pattern (`START`) uses ReadByLine: emits START + binary_at=100000, drops in count.
    const ml_single_pat = try search(a, std.testing.allocator, io, .{ .pattern = "START", .root = root, .glob = "late.txt", .mode = .content, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, ml_single_pat.files.len);
    try std.testing.expectEqual(100000, ml_single_pat.files[0].binary_at.?);
    const ml_single_cnt = try search(a, std.testing.allocator, io, .{ .pattern = "START", .root = root, .glob = "late.txt", .mode = .count, .multiline = true }, x, &problem);
    try std.testing.expectEqual(0, ml_single_cnt.files.len);

    // Walked `multiline` with newline-matching pattern that avoids NUL matches cleanly (even after NUL) with no binary_at!
    const ml_clean = try search(a, std.testing.allocator, io, .{ .pattern = "START\\nEND|AFTER1\\nAFTER2", .root = root, .glob = "late.txt", .mode = .content, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, ml_clean.files.len);
    try std.testing.expectEqual(null, ml_clean.files[0].binary_at);
    try std.testing.expectEqual(4, ml_clean.files[0].lines.len);
    const ml_clean_cnt = try search(a, std.testing.allocator, io, .{ .pattern = "START\\nEND|AFTER1\\nAFTER2", .root = root, .glob = "late.txt", .mode = .count, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, ml_clean_cnt.files.len);
    try std.testing.expectEqual(2, ml_clean_cnt.files[0].count);

    // Walked `multiline` hitting a NUL line stops and emits earlier matches + binary note, and drops in count.
    const ml_hit_nul = try search(a, std.testing.allocator, io, .{ .pattern = "START\\nEND|ON_NUL\\nAFTER1", .root = root, .glob = "late.txt", .mode = .content, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, ml_hit_nul.files.len);
    try std.testing.expectEqual(2, ml_hit_nul.files[0].lines.len);
    try std.testing.expectEqual(100000, ml_hit_nul.files[0].binary_at.?);
    const ml_hit_nul_cnt = try search(a, std.testing.allocator, io, .{ .pattern = "START\\nEND|ON_NUL\\nAFTER1", .root = root, .glob = "late.txt", .mode = .count, .multiline = true }, x, &problem);
    try std.testing.expectEqual(0, ml_hit_nul_cnt.files.len);

    // Walked `multiline` `-A 2` stops before the NUL context line and emits binary_at.
    const ml_after = try search(a, std.testing.allocator, io, .{ .pattern = "PRE_NUL\\n", .root = root, .glob = "late.txt", .mode = .content, .after = 2, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, ml_after.files.len);
    try std.testing.expectEqual(1, ml_after.files[0].lines.len);
    try std.testing.expectEqualStrings("PRE_NUL", ml_after.files[0].lines[0].text);
    try std.testing.expectEqual(100000, ml_after.files[0].binary_at.?);

    // Walked `multiline` `-B 2` hitting NUL with no prior match emits nothing (matching rg exit 1 / QC).
    const ml_before_none = try search(a, std.testing.allocator, io, .{ .pattern = "AFTER1\\nAFTER2", .root = root, .glob = "late.txt", .mode = .content, .before = 2, .multiline = true }, x, &problem);
    try std.testing.expectEqual(0, ml_before_none.files.len);

    // Walked `multiline` `-B 2` with a prior match emits the prior match, clean context before NUL, and binary_at.
    const ml_before = try search(a, std.testing.allocator, io, .{ .pattern = "START\\nEND|AFTER1\\nAFTER2", .root = root, .glob = "late.txt", .mode = .content, .before = 2, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, ml_before.files.len);
    try std.testing.expectEqual(4, ml_before.files[0].lines.len); // START, END, --, PRE_NUL
    try std.testing.expectEqualStrings("PRE_NUL", ml_before.files[0].lines[3].text);
    try std.testing.expectEqual(.context, ml_before.files[0].lines[3].kind);
    try std.testing.expectEqual(100000, ml_before.files[0].binary_at.?);

    // Explicit `multiline` keeps `\0` intact (line numbers don't shift), omits NUL lines, keeps clean lines & binary note.
    const exp_path = try std.fs.path.join(a, &.{ root, "exp.txt" });
    const exp_ccc = try search(a, std.testing.allocator, io, .{ .pattern = "ccc\\nddd", .root = exp_path, .mode = .content, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, exp_ccc.files.len);
    try std.testing.expectEqual(2, exp_ccc.files[0].lines[0].number);
    try std.testing.expectEqual(3, exp_ccc.files[0].binary_at.?);

    const exp_span = try search(a, std.testing.allocator, io, .{ .pattern = "bbb\\nccc", .root = exp_path, .mode = .content, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, exp_span.files.len);
    try std.testing.expectEqual(1, exp_span.files[0].lines.len);
    try std.testing.expectEqualStrings("ccc", exp_span.files[0].lines[0].text);
    try std.testing.expectEqual(3, exp_span.files[0].binary_at.?);

    const exp_only_nul = try search(a, std.testing.allocator, io, .{ .pattern = "aaa.*bbb", .root = exp_path, .mode = .content, .only_matching = true, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, exp_only_nul.files.len);
    try std.testing.expectEqual(0, exp_only_nul.files[0].lines.len);
    try std.testing.expectEqual(3, exp_only_nul.files[0].binary_at.?);
    var scope: c.Scope = undefined;
    scope.workspace.root = root;
    const fmt_only_nul = try format(a, &scope, .{ .pattern = "aaa.*bbb", .root = exp_path, .mode = .content, .only_matching = true, .multiline = true }, exp_only_nul, walk.default_timeout_seconds);
    try std.testing.expectEqualStrings("binary file matches (found \"\\0\" byte around offset 3)", fmt_only_nul.content.string);

    const exp_o_clean = try search(a, std.testing.allocator, io, .{ .pattern = "bbb\\nccc", .root = exp_path, .mode = .content, .only_matching = true, .multiline = true }, x, &problem);
    try std.testing.expectEqual(1, exp_o_clean.files.len);
    try std.testing.expectEqual(2, exp_o_clean.files[0].lines.len);
    try std.testing.expectEqualStrings("bbb", exp_o_clean.files[0].lines[0].text);
    try std.testing.expectEqualStrings("ccc", exp_o_clean.files[0].lines[1].text);
    try std.testing.expectEqual(3, exp_o_clean.files[0].binary_at.?);

    // Walked `multiline` + `-o` coalesces adjacent `\n`-terminated matches before NUL check.
    var coal = try a.alloc(u8, 65542);
    @memcpy(coal[0..4], "end\n");
    @memset(coal[4..65536], 'a');
    @memcpy(coal[65536..65542], "\x00\nend\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "coal.bin", .data = coal });
    for ([_][]const u8{ "[\\x09-\\x0b]", "end\\n|\\n" }) |pat| {
        const res = try search(a, std.testing.allocator, io, .{ .pattern = pat, .root = root, .glob = "coal.bin", .mode = .content, .only_matching = true, .multiline = true }, x, &problem);
        try std.testing.expectEqual(0, res.files.len);
    }
}

test "grep: UTF-16 large files keep working, embedded U+0000 and real binary trees" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    // Large UTF-16 LE (> 64 KiB raw, full of zero high bytes) and UTF-16 BE both match cleanly.
    const le_plain = try a.alloc(u8, 2 + 2 * 40000);
    le_plain[0] = 0xff;
    le_plain[1] = 0xfe;
    const head = "needle\n";
    for (head, 0..) |ch, i| {
        le_plain[2 + 2 * i] = ch;
        le_plain[2 + 2 * i + 1] = 0;
    }
    for (head.len..40000) |i| {
        le_plain[2 + 2 * i] = if (i % 80 == 79) '\n' else 'a';
        le_plain[2 + 2 * i + 1] = 0;
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "utf16_le.txt", .data = le_plain });
    try tmp.dir.writeFile(io, .{ .sub_path = "utf16_be.txt", .data = "\xfe\xff\x00n\x00e\x00e\x00d\x00l\x00e\x00\n" });

    // UTF-16 LE with an embedded U+0000 late (at UTF-8 offset 70000) matches before NUL with binary_at=70000.
    const le_late = try a.alloc(u8, 2 + 2 * 70002);
    le_late[0] = 0xff;
    le_late[1] = 0xfe;
    for (head, 0..) |ch, i| {
        le_late[2 + 2 * i] = ch;
        le_late[2 + 2 * i + 1] = 0;
    }
    for (head.len..70000) |i| {
        le_late[2 + 2 * i] = if (i % 80 == 79) '\n' else 'a';
        le_late[2 + 2 * i + 1] = 0;
    }
    le_late[2 + 2 * 70000] = 0;
    le_late[2 + 2 * 70000 + 1] = 0;
    le_late[2 + 2 * 70001] = '\n';
    le_late[2 + 2 * 70001 + 1] = 0;
    try tmp.dir.writeFile(io, .{ .sub_path = "utf16_late_nul.txt", .data = le_late });

    // Many large real binary files (early NUL) stay excluded without reading past 64 KiB.
    const bin_data = try a.alloc(u8, 512 * 1024);
    @memset(bin_data, 'a');
    @memcpy(bin_data[0..7], "needle\n");
    bin_data[16] = 0;
    for (0..24) |i| {
        const sub = try std.fmt.allocPrint(a, "bin_{d:02}.dat", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = bin_data });
    }

    const cancel: c.Cancel = .{};
    const x: Context = .{ .config_dir_name = ".qoder", .home = "/none", .cancel = &cancel };
    var problem: []const u8 = "";

    const found_content = try search(a, std.testing.allocator, io, .{ .pattern = "needle", .root = root, .mode = .content }, x, &problem);
    try std.testing.expectEqual(3, found_content.files.len);
    try std.testing.expectEqualStrings("utf16_be.txt", found_content.files[0].rel);
    try std.testing.expectEqual(null, found_content.files[0].binary_at);
    try std.testing.expectEqualStrings("utf16_late_nul.txt", found_content.files[1].rel);
    try std.testing.expectEqual(70000, found_content.files[1].binary_at.?);
    try std.testing.expectEqualStrings("utf16_le.txt", found_content.files[2].rel);
    try std.testing.expectEqual(null, found_content.files[2].binary_at);

    const found_count = try search(a, std.testing.allocator, io, .{ .pattern = "needle", .root = root, .mode = .count }, x, &problem);
    try std.testing.expectEqual(2, found_count.files.len);
    try std.testing.expectEqualStrings("utf16_be.txt", found_count.files[0].rel);
    try std.testing.expectEqualStrings("utf16_le.txt", found_count.files[1].rel);
}

test "grep: trimmed path matches permission target and reports configured timeout seconds" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;

    var tmp = try @import("../test_util.zig").SystemTmp.init();
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.path());
    try tmp.dir.createDirPath(io, "src/tools");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tools/a.ts", .data = "const needle = 1;\n" });

    var view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(t.rt, .{ .session_id = "s", .cwd = root, .tools = &view });
    defer scope.release();
    var host: Host = .{ .rt = t.rt, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };

    // 1. Trimmed directory and file paths align permissionTarget and work.
    const expected_dir = try std.fs.path.join(a, &.{ root, "src/tools" });
    var call: c.ToolCall = .{
        .scope = scope,
        .id = "1",
        .name = "Grep",
        .input = try json.object(a, .{ .pattern = "needle", .path = "  src/tools  " }),
        .message_uuid = undefined,
        .arena = a,
        .cancel = &scope.cancel,
    };
    try std.testing.expectEqualStrings(expected_dir, permissionTarget(&host, &call).kind.read_path);
    var st: State = .{ .host = &host, .call = &call, .access = .init(null, scope) };
    const dir_res = (try work(&st, a)).?;
    try std.testing.expect(!dir_res.is_error);
    try std.testing.expect(std.mem.find(u8, dir_res.content.string, "src/tools/a.ts") != null);

    // 2. Whitespace-only path defaults to cwd in both permissionTarget and work.
    var ws_call = call;
    ws_call.input = try json.object(a, .{ .pattern = "needle", .path = "   \t" });
    try std.testing.expectEqualStrings(root, permissionTarget(&host, &ws_call).kind.read_path);
    var ws_st: State = .{ .host = &host, .call = &ws_call, .access = .init(null, scope) };
    const ws_res = (try work(&ws_st, a)).?;
    try std.testing.expect(!ws_res.is_error);
    try std.testing.expect(std.mem.find(u8, ws_res.content.string, "src/tools/a.ts") != null);

    // 2b. JS Unicode whitespace (NBSP, ideographic space, etc.) is trimmed in both permissionTarget and work; ZWSP is not.
    for ([_][]const u8{
        "\u{00A0}src/tools\u{00A0}",
        "\u{3000}src/tools\u{3000}",
        "\u{FEFF}\x0b\x0c\u{202F}src/tools\u{2028}\u{2029}",
    }) |padded| {
        var ucall = call;
        ucall.input = try json.object(a, .{ .pattern = "needle", .path = padded });
        try std.testing.expectEqualStrings(expected_dir, permissionTarget(&host, &ucall).kind.read_path);
        var ust: State = .{ .host = &host, .call = &ucall, .access = .init(null, scope) };
        const ures = (try work(&ust, a)).?;
        try std.testing.expect(!ures.is_error);
        try std.testing.expect(std.mem.find(u8, ures.content.string, "src/tools/a.ts") != null);
    }
    {
        var uws = call;
        uws.input = try json.object(a, .{ .pattern = "needle", .path = "\u{00A0}\u{3000}\u{2003}" });
        try std.testing.expectEqualStrings(root, permissionTarget(&host, &uws).kind.read_path);
        var uws_st: State = .{ .host = &host, .call = &uws, .access = .init(null, scope) };
        const uws_res = (try work(&uws_st, a)).?;
        try std.testing.expect(!uws_res.is_error);
        try std.testing.expect(std.mem.find(u8, uws_res.content.string, "src/tools/a.ts") != null);

        var zwsp = call;
        zwsp.input = try json.object(a, .{ .pattern = "needle", .path = "\u{200B}src/tools" });
        const expected_zwsp = try std.fs.path.join(a, &.{ root, "\u{200B}src/tools" });
        try std.testing.expectEqualStrings(expected_zwsp, permissionTarget(&host, &zwsp).kind.read_path);
        var zwsp_st: State = .{ .host = &host, .call = &zwsp, .access = .init(null, scope) };
        const zwsp_res = (try work(&zwsp_st, a)).?;
        try std.testing.expect(zwsp_res.is_error);
    }

    // 3. Partial-result timeout note uses the configured seconds value (including parseInt suffixes like "30s").
    var env_map: std.process.Environ.Map = .init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put("QODER_CLI_GLOB_TIMEOUT_SECONDS", "30s");
    const parsed_s = walk.timeoutSeconds(&env_map);
    try std.testing.expectEqual(@as(u32, 30), parsed_s);
    const partial_res = try format(a, scope, .{ .pattern = "needle", .root = root, .mode = .files_with_matches }, .{
        .files = &.{.{ .rel = "src/tools/a.ts", .abs = try std.fs.path.join(a, &.{ root, "src/tools/a.ts" }) }},
        .outcome = .timed_out,
        .single = false,
    }, parsed_s);
    try std.testing.expect(std.mem.find(u8, partial_res.content.string, "stopped after 30 seconds") != null);

    // 4. Zero-result timeout immediately stops when deadline already passed.
    var problem: []const u8 = "";
    const cancel: c.Cancel = .{};
    const timed = try search(a, std.testing.allocator, io, .{ .pattern = "needle", .root = root, .mode = .files_with_matches }, .{
        .config_dir_name = ".qoder",
        .home = root,
        .cancel = &cancel,
        .timeout_ms = -1000,
    }, &problem);
    try std.testing.expectEqual(walk.Outcome.timed_out, timed.outcome);
    try std.testing.expectEqual(@as(usize, 0), timed.files.len);
}
