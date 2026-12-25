//! Records plain file-reading shell commands (`cat`, `head`, `tail`, `sed -n`,
//! `nl`, `bat`, single-segment `grep`/`rg`) into `FileState` so subsequent
//! `Edit` or `Write` calls do not require an extra `Read`.
//! Follows QC `recordShellFileReads` in `tools/shell.ts`.

const std = @import("std");
const util = @import("../../base/util.zig");
const c = @import("../../runtime/contracts.zig");
const parse = @import("../../permission/shell/parse.zig");
const Host = @import("../Host.zig");
const text_file = @import("../text_file.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_file_bytes: u64 = 10 * 1024 * 1024;

pub const RecordedFile = struct {
    path: []const u8,
    state: c.FileState.State,
};

const ShellFileRead = struct {
    file: []const u8,
    offset: ?u32 = null,
    limit: ?u32 = null,
    tail: bool = false,
    search: bool = false,
    numbered: bool = false,
};

/// Inspects a completed foreground Bash command and returns the files whose
/// contents were confirmed read, ready to be inserted into `scope.read_state`
/// on the main thread.
pub fn collect(
    a: Allocator,
    io: Io,
    host: *const Host,
    command: []const u8,
    cwd: []const u8,
    exit_code: i32,
    output_hidden: bool,
    stdout: []const u8,
) Allocator.Error![]const RecordedFile {
    if (std.mem.findAny(u8, command, "|<>`$") != null) return &.{};
    const parsed = try parse.parse(a, command);
    if (parsed.incomplete != null or parsed.background or parsed.substitution or parsed.subshell or parsed.control_flow or parsed.hidden()) return &.{};
    if (parsed.segments.len == 0) return &.{};

    var reads: std.ArrayList(ShellFileRead) = .empty;
    for (parsed.segments) |seg| {
        const idx = seg.command orelse return &.{};
        const cmd = parsed.commands[idx];
        if (cmd.assigns.len > 0 or cmd.redirects.len > 0 or cmd.words.len == 0) return &.{};
        for (cmd.words) |w| if (!w.literal()) return &.{};
        const name = cmd.words[0].value;
        if (std.mem.eql(u8, name, "echo") or std.mem.eql(u8, name, "printf") or std.mem.eql(u8, name, "true")) continue;
        const read = parseSegment(cmd.words, parsed.segments.len == 1 and exit_code == 0) orelse return &.{};
        try reads.append(a, read);
    }
    if (reads.items.len == 0) return &.{};

    const norm_out: ?[]const u8 = if (output_hidden) null else try normalizeCrlf(a, stdout);
    var out: std.ArrayList(RecordedFile) = .empty;
    for (reads.items) |read| {
        if (try buildRecord(a, io, host, read, cwd, norm_out)) |rec| {
            try out.append(a, rec);
        }
    }
    return out.items;
}

fn parseSegment(words: []const parse.Word, allow_search: bool) ?ShellFileRead {
    const name = words[0].value;
    const args = words[1..];
    var file: ?[]const u8 = null;
    var offset: ?u32 = null;
    var limit: ?u32 = null;
    var tail = false;
    var search = false;
    var numbered = false;

    if (std.mem.eql(u8, name, "cat") or std.mem.eql(u8, name, "nl") or std.mem.eql(u8, name, "bat") or std.mem.eql(u8, name, "batcat")) {
        numbered = std.mem.eql(u8, name, "nl");
        for (args) |w| {
            const arg = w.value;
            if (isPlainFlag(name, arg)) {
                if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--number")) numbered = true;
                continue;
            }
            if (arg.len == 0 or arg[0] == '-' or file != null) return null;
            file = arg;
        }
    } else if (std.mem.eql(u8, name, "sed")) {
        var script_idx: usize = 0;
        while (script_idx < args.len) : (script_idx += 1) {
            const arg = args[script_idx].value;
            if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "--silent")) continue;
            break;
        }
        if (script_idx < 1 or args.len != script_idx + 2) return null;
        const range = parseSedRange(args[script_idx].value) orelse return null;
        offset = range.offset;
        limit = range.limit;
        file = args[script_idx + 1].value;
    } else if (std.mem.eql(u8, name, "head") or std.mem.eql(u8, name, "tail")) {
        limit = 10;
        tail = std.mem.eql(u8, name, "tail");
        offset = 1;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i].value;
            if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--lines")) {
                if (i + 1 >= args.len) return null;
                i += 1;
                limit = parseStrictDigits(args[i].value) orelse return null;
            } else if (std.mem.startsWith(u8, arg, "--lines=")) {
                limit = parseStrictDigits(arg["--lines=".len..]) orelse return null;
            } else if (arg.len >= 2 and arg[0] == '-' and arg[1] == 'n' and arg.len > 2 and isAllDigits(arg[2..])) {
                limit = parseStrictDigits(arg[2..]) orelse return null;
            } else if (arg.len >= 2 and arg[0] == '-' and isAllDigits(arg[1..])) {
                limit = parseStrictDigits(arg[1..]) orelse return null;
            } else {
                if (arg.len == 0 or arg[0] == '-' or file != null) return null;
                file = arg;
            }
        }
    } else if (allow_search and (std.mem.eql(u8, name, "rg") or std.mem.eql(u8, name, "grep") or std.mem.eql(u8, name, "egrep") or std.mem.eql(u8, name, "fgrep"))) {
        search = true;
        var pattern: ?[]const u8 = null;
        const is_rg = std.mem.eql(u8, name, "rg");
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i].value;
            if (isContextFlag(arg)) {
                if (i + 1 >= args.len) return null;
                i += 1;
                if (!isAllDigits(args[i].value)) return null;
                continue;
            }
            if (isInlineContextFlag(arg) or isSearchShortFlags(is_rg, arg) or isSearchLongFlag(arg)) continue;
            if (arg.len > 0 and arg[0] == '-') return null;
            if (pattern == null) {
                pattern = arg;
            } else if (file == null) {
                file = arg;
            } else return null;
        }
    } else return null;

    const target = file orelse return null;
    if (target.len == 0 or std.mem.eql(u8, target, "-")) return null;
    if (std.mem.findAny(u8, target, "*?[{") != null) return null;
    if (limit) |l| if (l == 0) return null;
    if (offset) |o| if (o < 1) return null;
    return .{
        .file = target,
        .offset = offset,
        .limit = limit,
        .tail = tail,
        .search = search,
        .numbered = numbered,
    };
}

fn isPlainFlag(name: []const u8, arg: []const u8) bool {
    if (std.mem.eql(u8, name, "nl")) return false;
    if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--number")) return true;
    if (std.mem.eql(u8, name, "bat") or std.mem.eql(u8, name, "batcat")) {
        return std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--plain");
    }
    return false;
}

fn parseSedRange(script: []const u8) ?struct { offset: u32, limit: u32 } {
    if (script.len < 2 or script[script.len - 1] != 'p') return null;
    const body = script[0 .. script.len - 1];
    if (std.mem.findScalar(u8, body, ',')) |comma| {
        const start = parseStrictDigits(body[0..comma]) orelse return null;
        const end = parseStrictDigits(body[comma + 1 ..]) orelse return null;
        if (start < 1 or end < start) return null;
        return .{ .offset = start, .limit = end - start + 1 };
    }
    const line = parseStrictDigits(body) orelse return null;
    if (line < 1) return null;
    return .{ .offset = line, .limit = 1 };
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn parseStrictDigits(s: []const u8) ?u32 {
    if (!isAllDigits(s)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

fn isContextFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-A") or std.mem.eql(u8, arg, "-B") or std.mem.eql(u8, arg, "-C") or
        std.mem.eql(u8, arg, "--after-context") or std.mem.eql(u8, arg, "--before-context") or std.mem.eql(u8, arg, "--context");
}

fn isInlineContextFlag(arg: []const u8) bool {
    if (arg.len >= 3 and arg[0] == '-' and (arg[1] == 'A' or arg[1] == 'B' or arg[1] == 'C')) {
        return isAllDigits(arg[2..]);
    }
    for ([_][]const u8{ "--after-context=", "--before-context=", "--context=" }) |pfx| {
        if (std.mem.startsWith(u8, arg, pfx)) return isAllDigits(arg[pfx.len..]);
    }
    return false;
}

fn isSearchShortFlags(is_rg: bool, arg: []const u8) bool {
    if (arg.len < 2 or arg[0] != '-' or arg[1] == '-') return false;
    const allowed = if (is_rg) "iSswxFnNHUP" else "niwxEFGPHh";
    for (arg[1..]) |ch| if (std.mem.findScalar(u8, allowed, ch) == null) return false;
    return true;
}

fn isSearchLongFlag(arg: []const u8) bool {
    const allowed = [_][]const u8{
        "--line-number",     "--no-line-number", "--ignore-case", "--smart-case",
        "--case-sensitive",  "--word-regexp",    "--line-regexp", "--fixed-strings",
        "--with-filename",   "--no-filename",    "--multiline",   "--pcre2",
        "--extended-regexp", "--basic-regexp",   "--perl-regexp", "--color=never",
        "--color=auto",
    };
    for (allowed) |f| if (std.mem.eql(u8, arg, f)) return true;
    return false;
}

fn buildRecord(
    a: Allocator,
    io: Io,
    host: *const Host,
    read: ShellFileRead,
    cwd: []const u8,
    norm_out: ?[]const u8,
) Allocator.Error!?RecordedFile {
    const file_path = try host.absoluteNormalized(a, cwd, read.file);
    const st = Io.Dir.cwd().statFile(io, file_path, .{}) catch return null;
    if (st.kind != .file or st.size > max_file_bytes) return null;
    const txt = text_file.read(a, io, file_path) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    if (txt.not_text != null) return null;

    var offset = read.offset;
    var limit = read.limit;
    var content = txt.content;

    if (limit) |lim| {
        var lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, txt.content, '\n');
        while (it.next()) |line| try lines.append(a, line);
        if (read.tail) {
            if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) {
                _ = lines.pop();
            }
            if (lines.items.len == 0) return null;
            const actual_lim: u32 = @intCast(@min(@as(usize, lim), lines.items.len));
            limit = actual_lim;
            offset = @intCast(lines.items.len - actual_lim + 1);
        }
        const start_one: usize = @intCast(offset orelse 1);
        if (start_one > lines.items.len) return null;
        const start_idx = start_one - 1;
        const end_idx = @min(start_idx + @as(usize, limit.?), lines.items.len);
        content = try std.mem.join(a, "\n", lines.items[start_idx..end_idx]);
    }

    if (util.trimSpace(content).len == 0 and util.trimSpace(txt.content).len > 0) return null;

    if (norm_out) |output| if (!read.search) {
        const shown = trimDisplayed(content);
        if (std.mem.find(u8, output, shown) == null) {
            if (!read.numbered) return null;
            const unnumbered = try stripLineNumbers(a, output);
            if (std.mem.find(u8, unnumbered, shown) == null) return null;
        }
    };

    return .{
        .path = file_path,
        .state = .{
            .hash = text_file.hash(txt.content),
            .mtime_ms = txt.mtime_ms,
            .offset = offset,
            .limit = limit,
            .full = offset == null and limit == null,
            .not_in_context = read.search or norm_out == null,
        },
    };
}

fn normalizeCrlf(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, s, '\r') == null) return s;
    return std.mem.replaceOwned(u8, a, s, "\r\n", "\n");
}

/// Strips leading blank lines (`/^(?:[ \t]*\n)+/`) and trailing whitespace.
fn trimDisplayed(s: []const u8) []const u8 {
    var rest = s;
    while (std.mem.findScalar(u8, rest, '\n')) |nl| {
        const line = rest[0..nl];
        const blank = for (line) |ch| {
            if (ch != ' ' and ch != '\t') break false;
        } else true;
        if (!blank) break;
        rest = rest[nl + 1 ..];
    }
    return std.mem.trimEnd(u8, rest, " \t\r\n");
}

/// Strips `^[ \t]*(?:\d+[ \t]|$)` from each line for `cat -n` / `nl` verification.
fn stripLineNumbers(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(a, '\n');
        first = false;
        var i: usize = 0;
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i == line.len) {
            continue;
        }
        const digits_start = i;
        while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
        if (i > digits_start and i < line.len and (line[i] == ' ' or line[i] == '\t')) {
            try out.appendSlice(a, line[i + 1 ..]);
        } else {
            try out.appendSlice(a, line);
        }
    }
    return out.items;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "shell file_reads: records cat, head, tail, sed -n, nl, bat, and single rg/grep" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "first\nsecond\nthird" });
    var host: Host = .{ .rt = undefined, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };

    // Full reads: cat, cat -n, bat -p, nl.
    for ([_][]const u8{ "cat file.txt", "cat -n file.txt", "bat -p file.txt", "nl file.txt" }) |cmd| {
        const recs = try collect(a, io, &host, cmd, root, 0, true, "");
        try testing.expectEqual(@as(usize, 1), recs.len);
        try testing.expect(recs[0].state.full);
        try testing.expect(recs[0].state.offset == null and recs[0].state.limit == null);
    }

    // Partial reads: sed -n, head, tail.
    const sed_recs = try collect(a, io, &host, "echo label && sed -n '2,3p' file.txt", root, 0, false, "label\nsecond\nthird\n");
    try testing.expectEqual(@as(usize, 1), sed_recs.len);
    try testing.expectEqual(@as(?u32, 2), sed_recs[0].state.offset);
    try testing.expectEqual(@as(?u32, 2), sed_recs[0].state.limit);
    try testing.expect(!sed_recs[0].state.full and !sed_recs[0].state.not_in_context);

    const head_recs = try collect(a, io, &host, "head -n 2 file.txt", root, 0, false, "first\nsecond\n");
    try testing.expectEqual(@as(usize, 1), head_recs.len);
    try testing.expectEqual(@as(?u32, 1), head_recs[0].state.offset);
    try testing.expectEqual(@as(?u32, 2), head_recs[0].state.limit);

    const tail_recs = try collect(a, io, &host, "tail -2 file.txt", root, 0, false, "second\nthird\n");
    try testing.expectEqual(@as(usize, 1), tail_recs.len);
    try testing.expectEqual(@as(?u32, 2), tail_recs[0].state.offset);
    try testing.expectEqual(@as(?u32, 2), tail_recs[0].state.limit);

    // Numbered output with blank lines (`nl`).
    try tmp.dir.writeFile(io, .{ .sub_path = "blank.txt", .data = "first\n\nthird\n" });
    const nl_recs = try collect(a, io, &host, "nl blank.txt", root, 0, false, "     1\tfirst\n      \t\n     2\tthird\n");
    try testing.expectEqual(@as(usize, 1), nl_recs.len);
    try testing.expect(nl_recs[0].state.full);

    // Output mismatch rejects seeding.
    const mismatch = try collect(a, io, &host, "cat file.txt", root, 0, false, "unrelated output");
    try testing.expectEqual(@as(usize, 0), mismatch.len);

    // Single-segment search requires exit code 0 and marks not_in_context.
    try testing.expectEqual(@as(usize, 0), (try collect(a, io, &host, "rg -n first file.txt", root, 1, false, "")).len);
    const rg_ok = try collect(a, io, &host, "rg -n first file.txt", root, 0, false, "1:first");
    try testing.expectEqual(@as(usize, 1), rg_ok.len);
    try testing.expect(rg_ok[0].state.not_in_context);

    // Rejected shapes: pipes, redirections, substitutions, globs, unsafe flags, non-read chains.
    for ([_][]const u8{
        "cat file.txt | head",
        "cat file.txt > out",
        "cat $FILE",
        "cd . && sed -n '1,3p' file.txt",
        "sed -n '1,3p' file.txt && grep first file.txt",
        "cat file.txt && :",
        "sed -i x file.txt",
        "sed -n -i '2,3p' file.txt",
        "cat *.txt",
    }) |bad| {
        const recs = try collect(a, io, &host, bad, root, 0, false, "first\nsecond\nthird\n");
        try testing.expectEqual(@as(usize, 0), recs.len);
    }
}
