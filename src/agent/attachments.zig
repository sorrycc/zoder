//! `@file` and `@directory` prompt references: parsing, permission checks,
//! bounded reads, directory listings, and formatting. Follows QC
//! `attachments/at-mentions.ts`, `attachments/generators/file-generators.ts`,
//! and `attachments/models/file-attachments.ts`, while enforcing the full
//! `Read` permission policy on every referenced path.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("../runtime/contracts.zig");
const image_mod = @import("../base/image.zig");
const nfc = @import("../base/unicode_nfc.zig");
const util = @import("../base/util.zig");
const types = @import("../model/types.zig");
const tokens = @import("../model/tokens.zig");
const Engine = @import("../permission/Engine.zig");
const paths = @import("../permission/paths.zig");
const pdf_mod = @import("../tools/pdf.zig");
const read_tool = @import("../tools/read.zig");
const text_file = @import("../tools/text_file.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const timeout_ms: i64 = 10_000;
const max_dir_entries: usize = 1000;
const max_images_per_request: usize = 100;
/// 85% of MAX_READ_TOKENS (25,000), expressed in quarter-tokens.
const token_truncation_quarters: tokens.Quarters = read_tool.max_output_tokens * 4 * 85 / 100;
const unknown_permissions = "?????????";
const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// Prefixes that mark per-turn `@` attachment blocks so compaction keeps only
/// startup environment/instruction blocks.
pub const tool_pair_prefix = "<system-reminder>\n[tool_use: ";
pub const truncated_note_prefix = "Note: The file ";
pub const image_source_prefix = "[Image: source: ";
pub const invalid_image_prefix = "The image `";

pub fn isPdfReference(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "Note: `") and std.mem.find(u8, text, "` is a PDF file with ") != null;
}

pub const Range = struct {
    /// 1-based starting line.
    offset: u32,
    /// Number of lines to read.
    limit: u32,
};

pub const Mention = struct {
    /// Absolute normalized path.
    path: []const u8,
    range: ?Range = null,
};

pub const RecordedRead = struct {
    path: []const u8,
    state: c.FileState.State,
};

pub const Result = struct {
    /// Content blocks (text and image) to inject directly before the user
    /// prompt. Trailing text blocks end with `\n` to match QC's inter-message
    /// merge seam.
    blocks: []const types.Block = &.{},
    /// Read baselines to apply to `scope.read_state` on the main thread.
    reads: []const RecordedRead = &.{},
    /// Successfully resolved file and directory paths for JIT instruction discovery.
    mentioned_paths: []const []const u8 = &.{},
};

pub const CollectOptions = struct {
    mentions: []const Mention,
    /// Parallel to `mentions`: mtime of an existing full, in-context read
    /// baseline from `scope.read_state`, or null.
    already_read: []const ?i64,
    access: Engine.Access,
    env: *const std.process.Environ.Map,
    cancel: *const c.Cancel,
    /// Working directory for relative `[Image: source: ...]` and PDF display paths.
    cwd: []const u8 = "",
    /// Whether the active model supports image inputs (renders PDF pages as JPEG images).
    vision: bool = false,
    budget_ms: i64 = timeout_ms,
    /// Scratch allocator for decoding/scaling large PNGs and reading PDF pages
    /// without retaining intermediate buffers in the caller's arena.
    scratch: ?Allocator = null,
};

// ---- parsing ----------------------------------------------------------------

const RawMention = struct {
    value: []const u8,
    quoted: bool,
};

/// Extracts deduplicated `@` file/directory mentions from `input`, resolved
/// against `cwd` and `home`. Bare unquoted names matching `agent_names` are
/// skipped so `@AgentName` keeps precedence over a same-named file.
pub fn parseMentions(
    a: Allocator,
    input: []const u8,
    cwd: []const u8,
    home: []const u8,
    agent_names: []const []const u8,
) Allocator.Error![]const Mention {
    if (std.mem.findScalar(u8, input, '@') == null) return &.{};
    const raw_list = try scanAtMentions(a, input);
    var out: std.ArrayList(Mention) = .empty;
    for (raw_list) |m| {
        if (!m.quoted and containsName(agent_names, m.value)) continue;
        const parsed = splitLineRange(m.value) orelse continue;
        if (parsed.raw_path.len == 0) continue;
        const abs = try resolvePath(a, cwd, home, parsed.raw_path) orelse continue;
        const item: Mention = .{ .path = abs, .range = parsed.range };
        if (hasDuplicate(out.items, item)) continue;
        try out.append(a, item);
    }
    return out.items;
}

fn containsName(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

fn hasDuplicate(list: []const Mention, item: Mention) bool {
    for (list) |x| {
        if (!nfc.eql(x.path, item.path, .{ .fold_unicode = builtin.os.tag.isDarwin(), .fold_case = false })) continue;
        if (x.range == null and item.range == null) return true;
        if (x.range) |xr| if (item.range) |ir| if (xr.offset == ir.offset and xr.limit == ir.limit) return true;
    }
    return false;
}

fn resolvePath(a: Allocator, cwd: []const u8, home: []const u8, raw: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, raw, "~")) {
        if (home.len == 0) return null;
        return try std.fs.path.resolve(a, &.{home});
    }
    if (std.mem.startsWith(u8, raw, "~/")) {
        if (home.len == 0) return null;
        return try std.fs.path.resolve(a, &.{ home, raw[2..] });
    }
    return try std.fs.path.resolve(a, &.{ cwd, raw });
}

const SplitPath = struct {
    raw_path: []const u8,
    range: ?Range = null,
};

/// Parses trailing `#L(\d+)(?:-L?(\d+))?$` as in QC `file-generators.ts`.
/// Returns null when a `#L...` range suffix is syntactically present but
/// invalid (e.g. `#L0`, `#L4-2`, or integer overflow).
fn splitLineRange(value: []const u8) ?SplitPath {
    const hash = std.mem.lastIndexOf(u8, value, "#L") orelse return .{ .raw_path = value };
    const tail = value[hash + 2 ..];
    if (tail.len == 0 or !std.ascii.isDigit(tail[0])) return .{ .raw_path = value };

    var i: usize = 0;
    while (i < tail.len and std.ascii.isDigit(tail[i])) i += 1;
    const first_digits = tail[0..i];
    var second_digits: ?[]const u8 = null;
    if (i < tail.len) {
        if (tail[i] != '-') return .{ .raw_path = value };
        i += 1;
        if (i < tail.len and tail[i] == 'L') i += 1;
        const start2 = i;
        while (i < tail.len and std.ascii.isDigit(tail[i])) i += 1;
        if (i == start2 or i != tail.len) return .{ .raw_path = value };
        second_digits = tail[start2..i];
    }

    const offset = std.fmt.parseInt(u32, first_digits, 10) catch return null;
    const end = if (second_digits) |d| (std.fmt.parseInt(u32, d, 10) catch return null) else offset;
    if (offset < 1 or end < offset) return null;
    const diff = end - offset;
    if (diff == std.math.maxInt(u32)) return null;
    return .{
        .raw_path = value[0..hash],
        .range = .{ .offset = offset, .limit = diff + 1 },
    };
}

/// Scans boundary-delimited `@"..."` and unquoted POSIX `@...` tokens.
fn scanAtMentions(a: Allocator, input: []const u8) Allocator.Error![]const RawMention {
    var out: std.ArrayList(RawMention) = .empty;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, input, i, '@')) |at| {
        if (!isBoundaryBefore(input, at)) {
            i = at + 1;
            continue;
        }
        const start = at + 1;
        if (start >= input.len) break;
        if (input[start] == '"') {
            if (std.mem.findScalarPos(u8, input, start + 1, '"')) |close| {
                if (close > start + 1) {
                    try out.append(a, .{ .value = input[start + 1 .. close], .quoted = true });
                    i = close + 1;
                    continue;
                }
            }
            i = start;
            continue;
        }
        var j = start;
        while (j < input.len) {
            if (input[j] == '\\') {
                if (j + 1 >= input.len) break;
                const next = decodeCp(input[j + 1 ..]);
                if (isLineTerminator(next.cp)) break;
                j += 1 + next.len;
                continue;
            }
            const cur = decodeCp(input[j..]);
            if (cur.cp == '"' or isWhitespaceCp(cur.cp)) break;
            j += cur.len;
        }
        if (j == start) {
            i = start;
            continue;
        }
        const trimmed = trimTrailingPunctuation(input[start..j]);
        const unescaped = try unescapePosix(a, trimmed);
        try out.append(a, .{ .value = unescaped, .quoted = false });
        i = j;
    }
    return out.items;
}

const Decoded = struct { cp: u21, len: usize };

fn decodeCp(slice: []const u8) Decoded {
    const n = std.unicode.utf8ByteSequenceLength(slice[0]) catch return .{ .cp = slice[0], .len = 1 };
    if (n > slice.len) return .{ .cp = slice[0], .len = 1 };
    const cp = std.unicode.utf8Decode(slice[0..n]) catch return .{ .cp = slice[0], .len = 1 };
    return .{ .cp = cp, .len = n };
}

fn decodeLastCp(slice: []const u8) Decoded {
    var k: usize = 1;
    while (k < slice.len and k < 4 and (slice[slice.len - k] & 0xc0) == 0x80) k += 1;
    const start = slice.len - k;
    const d = decodeCp(slice[start..]);
    if (d.len == k) return d;
    return .{ .cp = slice[slice.len - 1], .len = 1 };
}

fn isBoundaryBefore(input: []const u8, pos: usize) bool {
    if (pos == 0) return true;
    const prev = decodeLastCp(input[0..pos]).cp;
    return isWhitespaceCp(prev) or isCjkBoundaryPunct(prev);
}

fn isWhitespaceCp(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c, 0x00a0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

fn isLineTerminator(cp: u21) bool {
    return cp == '\n' or cp == '\r' or cp == 0x2028 or cp == 0x2029;
}

fn isCjkBoundaryPunct(cp: u21) bool {
    return switch (cp) {
        0x3002, // 。
        0xff01, // ！
        0xff1f, // ？
        0x3001, // 、
        => true,
        else => false,
    };
}

fn isTrailingPunct(cp: u21) bool {
    return switch (cp) {
        '.', ',', ';', ':', '!', '?', ')', '}', ']' => true,
        else => isCjkBoundaryPunct(cp),
    };
}

/// Drops trailing sentence punctuation from an unquoted POSIX token unless
/// escaped by an odd number of immediately preceding backslashes.
fn trimTrailingPunctuation(raw: []const u8) []const u8 {
    var end = raw.len;
    while (end > 0) {
        const last = decodeLastCp(raw[0..end]);
        if (!isTrailingPunct(last.cp)) break;
        const before = end - last.len;
        var slashes: usize = 0;
        while (slashes < before and raw[before - 1 - slashes] == '\\') slashes += 1;
        if (slashes % 2 == 1) break;
        end = before;
    }
    return raw[0..end];
}

fn unescapePosix(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, raw, '\\') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            const next = decodeCp(raw[i + 1 ..]);
            try out.appendSlice(a, raw[i + 1 ..][0..next.len]);
            i += 1 + next.len;
        } else {
            try out.append(a, raw[i]);
            i += 1;
        }
    }
    return out.items;
}

// ---- attachment generation (worker-safe) ------------------------------------

/// Resolves each parsed mention against permissions and the file system.
/// Must run on a worker thread. Caller retains/releases `opts.access`.
pub fn collect(a: Allocator, io: Io, opts: CollectOptions) Allocator.Error!Result {
    if (opts.mentions.len == 0) return .{};
    var remaining_optional_ms: i64 = if (opts.budget_ms > 0) opts.budget_ms else 0;
    var blocks: std.ArrayList(types.Block) = .empty;
    var reads: std.ArrayList(RecordedRead) = .empty;
    var mentioned_paths: std.ArrayList([]const u8) = .empty;
    var seen_mentioned: std.StringHashMapUnmanaged(void) = .empty;
    var newly_full: std.StringHashMapUnmanaged(i64) = .empty;
    var image_count: usize = 0;

    for (opts.mentions, 0..) |m, idx| {
        if (opts.cancel.requested()) break;
        const is_pdf_ext = pdf_mod.isExtension(std.fs.path.extension(m.path));
        if (!is_pdf_ext and opts.budget_ms > 0 and remaining_optional_ms <= 0) continue;
        const item_start_ms = util.monoMs(io);
        var charge_optional = !is_pdf_ext and opts.budget_ms > 0;
        defer if (charge_optional) {
            const elapsed = util.monoMs(io) - item_start_ms;
            if (elapsed > 0) remaining_optional_ms -= elapsed;
        };
        if (std.mem.findScalar(u8, m.path, 0) != null) continue;
        if (read_tool.isBlockedDevice(m.path)) continue;

        const facts = try paths.resolve(a, io, m.path);
        if (try opts.access.read(a, facts) != .automatic) continue;

        const st = Io.Dir.cwd().statFile(io, m.path, .{}) catch continue;
        if (st.kind == .directory) {
            if (opts.budget_ms > 0) {
                if (remaining_optional_ms <= 0) continue;
                charge_optional = true;
            }
            if (try formatDirectory(a, io, m.path, opts.access)) |block| {
                try blocks.append(a, textBlock(block));
                try recordMentionedPath(a, &seen_mentioned, &mentioned_paths, m.path);
            }
            continue;
        }
        if (st.kind != .file) continue;

        const mtime_ms = st.mtime.toMilliseconds();
        const state_key = if (builtin.os.tag.isDarwin()) try nfc.normalize(a, m.path) else m.path;
        const prior = newly_full.get(state_key) orelse opts.already_read[idx];
        if (prior) |known_mtime| if (mtime_ms <= known_mtime) {
            try recordMentionedPath(a, &seen_mentioned, &mentioned_paths, m.path);
            continue;
        };

        const ext = std.fs.path.extension(m.path);
        if (image_mod.isExtension(ext)) {
            if (image_count >= max_images_per_request) continue;
            const img = switch (try image_mod.readFileWithOptions(a, io, m.path, .{ .scratch = opts.scratch })) {
                .ok => |v| v,
                .too_large => |info| {
                    try blocks.append(a, textBlock(try std.fmt.allocPrint(
                        a,
                        invalid_image_prefix ++ "{s}` was not attached because it is too large: {s}\n",
                        .{ m.path, try image_mod.tooLargeDetail(a, info) },
                    )));
                    continue;
                },
                .corrupt => |why| {
                    try blocks.append(a, textBlock(try std.fmt.allocPrint(
                        a,
                        invalid_image_prefix ++ "{s}` was not attached because its pixel data could not be decoded completely. Ask the user to export the original image as a new JPEG or PNG file before trying again. Image processing error: Unable to read image: {s}. Use a valid image file before retrying.\n",
                        .{ m.path, why },
                    )));
                    continue;
                },
                .not_an_image => {
                    try blocks.append(a, textBlock(try std.fmt.allocPrint(
                        a,
                        invalid_image_prefix ++ "{s}` was not attached because its pixel data could not be decoded completely. Ask the user to export the original image as a new JPEG or PNG file before trying again. Image processing error: file is not a valid PNG, JPEG, GIF, or WebP image\n",
                        .{m.path},
                    )));
                    continue;
                },
                else => continue,
            };
            image_count += 1;
            try blocks.append(a, textBlock(try std.fmt.allocPrint(
                a,
                "<system-reminder>\n[tool_use: Read {{ path: \"{s}\" }}]\n[tool_result: image attached below]\n</system-reminder>",
                .{m.path},
            )));
            try blocks.append(a, .{ .image = .{ .base64 = .{ .media_type = img.media_type, .data = img.base64 } } });
            if (img.dimensions) |dims| {
                const display = relativePath(a, opts.cwd, m.path);
                if (try image_mod.createImageMetadataText(a, dims, display)) |meta| {
                    try blocks.append(a, textBlock(try std.fmt.allocPrint(a, "{s}\n", .{meta})));
                }
            }
            const timestamp = if (img.mtime_ms != 0) img.mtime_ms else mtime_ms;
            try reads.append(a, .{
                .path = m.path,
                .state = .{
                    .hash = text_file.hash(""),
                    .mtime_ms = timestamp,
                    .offset = null,
                    .limit = null,
                    .full = true,
                },
            });
            try newly_full.put(a, state_key, timestamp);
            try recordMentionedPath(a, &seen_mentioned, &mentioned_paths, m.path);
            continue;
        }
        if (pdf_mod.isExtension(ext)) {
            switch (try pdf_mod.read(a, io, opts.env, m.path, .{
                .mode = if (opts.vision) .images else .text,
                .timeout_ms = pdf_mod.default_timeout_ms,
                .cancel = opts.cancel,
                .scratch = opts.scratch,
            })) {
                .canceled => break,
                .not_found, .not_directory, .access_denied, .stat_failed => continue,
                .reference => |r| {
                    const kb = @as(f64, @floatFromInt(r.original_size)) / 1024.0;
                    try blocks.append(a, textBlock(try std.fmt.allocPrint(
                        a,
                        "Note: `{s}` is a PDF file with {d} pages ({d:.1} KB). Please use the FileRead tool with page range parameters to read specific sections.\n",
                        .{ m.path, r.page_count, kb },
                    )));
                    try recordMentionedPath(a, &seen_mentioned, &mentioned_paths, m.path);
                },
                .images => |r| {
                    const display = relativePath(a, opts.cwd, m.path);
                    const kb = @as(f64, @floatFromInt(r.original_size)) / 1024.0;
                    try blocks.append(a, textBlock(try std.fmt.allocPrint(
                        a,
                        "<system-reminder>\n[tool_use: Read {{ path: \"{s}\" }}]\n[tool_result: PDF {s} ({d:.1} KB, {d} pages) rendered as page images below]\n</system-reminder>",
                        .{ m.path, display, kb, r.page_count },
                    )));
                    for (r.pages) |img| {
                        try blocks.append(a, .{ .image = .{ .base64 = .{ .media_type = img.media_type, .data = img.base64 } } });
                    }
                    try recordMentionedPath(a, &seen_mentioned, &mentioned_paths, m.path);
                },
                .text => |r| {
                    try blocks.append(a, textBlock(try formatFileBlock(a, m.path, null, r.content)));
                    try recordMentionedPath(a, &seen_mentioned, &mentioned_paths, m.path);
                    const timestamp = if (r.mtime_ms != 0) r.mtime_ms else mtime_ms;
                    try reads.append(a, .{
                        .path = m.path,
                        .state = .{
                            .hash = text_file.hash(r.content),
                            .mtime_ms = timestamp,
                            .offset = null,
                            .limit = null,
                            .full = !r.truncated,
                        },
                    });
                    if (!r.truncated) try newly_full.put(a, state_key, timestamp);
                },
                .err => |e| {
                    const msg = try std.fmt.allocPrint(a, "Failed to read PDF: {s}", .{e.message});
                    try blocks.append(a, textBlock(try formatFileBlock(a, m.path, null, msg)));
                    try recordMentionedPath(a, &seen_mentioned, &mentioned_paths, m.path);
                },
            }
            continue;
        }
        if (read_tool.listed(&read_tool.binary_extensions, ext)) continue;

        if (m.range == null and st.size > read_tool.max_output_bytes) continue;

        const t = text_file.read(a, io, m.path) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const timestamp = if (t.mtime_ms != 0) t.mtime_ms else mtime_ms;

        if (m.range) |r| {
            const page = read_tool.slice(t.content, r.offset - 1, r.limit);
            if (tokens.text(page.text) > read_tool.max_output_tokens) continue;
            try blocks.append(a, textBlock(try formatFileBlock(a, m.path, r, page.text)));
            try recordMentionedPath(a, &seen_mentioned, &mentioned_paths, m.path);
            try reads.append(a, .{
                .path = m.path,
                .state = .{
                    .hash = text_file.hash(t.content),
                    .mtime_ms = timestamp,
                    .offset = if (t.not_text != null) null else r.offset,
                    .limit = r.limit,
                    .full = false,
                },
            });
            continue;
        }

        if (tokens.text(t.content) <= read_tool.max_output_tokens) {
            try blocks.append(a, textBlock(try formatFileBlock(a, m.path, null, t.content)));
            try recordMentionedPath(a, &seen_mentioned, &mentioned_paths, m.path);
            try reads.append(a, .{
                .path = m.path,
                .state = .{
                    .hash = text_file.hash(t.content),
                    .mtime_ms = timestamp,
                    .offset = if (t.not_text != null) null else 1,
                    .limit = null,
                    .full = true,
                },
            });
            try newly_full.put(a, state_key, timestamp);
            continue;
        }

        // Bare mention exceeded MAX_READ_TOKENS: fall back to the first page of
        // complete lines within the Read limits, matching QC.
        const partial = truncateAutoPartial(t.content) orelse continue;
        const truncated = partial.lines < partial.total;
        try blocks.append(a, textBlock(try formatFileBlock(a, m.path, null, partial.text)));
        try recordMentionedPath(a, &seen_mentioned, &mentioned_paths, m.path);
        if (truncated) {
            try blocks.append(a, textBlock(try std.fmt.allocPrint(
                a,
                truncated_note_prefix ++ "{s} was too large and has been truncated to the first {d} lines. Don't tell the user about this truncation. Use Read to read more of the file if you need.\n",
                .{ m.path, partial.lines },
            )));
        }
        try reads.append(a, .{
            .path = m.path,
            .state = .{
                .hash = text_file.hash(t.content),
                .mtime_ms = timestamp,
                .offset = if (truncated or t.not_text != null) null else 1,
                .limit = null,
                .full = !truncated,
            },
        });
        if (!truncated) try newly_full.put(a, state_key, timestamp);
    }

    return .{ .blocks = blocks.items, .reads = reads.items, .mentioned_paths = mentioned_paths.items };
}

fn recordMentionedPath(
    a: Allocator,
    seen: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayList([]const u8),
    file_path: []const u8,
) Allocator.Error!void {
    const key = if (builtin.os.tag.isDarwin()) try nfc.normalize(a, file_path) else file_path;
    if ((try seen.getOrPut(a, key)).found_existing) return;
    try out.append(a, file_path);
}

fn textBlock(text: []const u8) types.Block {
    return .{ .text = .{ .text = text } };
}

fn relativePath(a: Allocator, cwd: []const u8, abs_path: []const u8) []const u8 {
    if (cwd.len == 0) return abs_path;
    if (builtin.os.tag.isDarwin()) {
        if (paths.below(cwd, abs_path)) |rel| {
            return if (rel.len == 0) "." else rel;
        }
        const norm_cwd = nfc.normalize(a, cwd) catch cwd;
        const norm_abs = nfc.normalize(a, abs_path) catch abs_path;
        const rel = std.fs.path.relative(a, "/", null, norm_cwd, norm_abs) catch return abs_path;
        return if (rel.len == 0) "." else rel;
    }
    const rel = std.fs.path.relative(a, "/", null, cwd, abs_path) catch return abs_path;
    return if (rel.len == 0) "." else rel;
}

fn formatFileBlock(a: Allocator, abs_path: []const u8, range: ?Range, content: []const u8) Allocator.Error![]const u8 {
    if (range) |r| {
        return std.fmt.allocPrint(
            a,
            "<system-reminder>\n[tool_use: Read {{ path: \"{s}\", offset: {d}, limit: {d} }}]\n[tool_result: <content>\n{s}\n</content>]\n</system-reminder>\n",
            .{ abs_path, r.offset, r.limit, content },
        );
    }
    return std.fmt.allocPrint(
        a,
        "<system-reminder>\n[tool_use: Read {{ path: \"{s}\" }}]\n[tool_result: <content>\n{s}\n</content>]\n</system-reminder>\n",
        .{ abs_path, content },
    );
}

const Partial = struct { text: []const u8, lines: u32, total: u32 };

/// Clips `content` to complete lines fitting `default_lines`, `max_output_bytes`,
/// and (when still over `max_output_tokens`) `token_truncation_quarters`.
fn truncateAutoPartial(content: []const u8) ?Partial {
    const total = countLines(content);
    var byte_end: usize = 0;
    var byte_lines: u32 = 0;
    var it = std.mem.splitScalar(u8, content, '\n');
    var pos: usize = 0;
    while (it.next()) |line| {
        if (byte_lines >= read_tool.default_lines) break;
        const sep: usize = if (byte_lines > 0) 1 else 0;
        if (byte_end + sep + line.len > read_tool.max_output_bytes) break;
        byte_end = pos + line.len;
        byte_lines += 1;
        pos += line.len + 1;
    }
    if (byte_lines == 0) return null;
    const bounded = content[0..byte_end];
    if (tokens.text(bounded) <= read_tool.max_output_tokens) {
        return .{ .text = bounded, .lines = byte_lines, .total = total };
    }
    var tok_end: usize = 0;
    var tok_lines: u32 = 0;
    var used_quarters: tokens.Quarters = 0;
    var it2 = std.mem.splitScalar(u8, bounded, '\n');
    var pos2: usize = 0;
    while (it2.next()) |line| {
        const sep_q: tokens.Quarters = if (tok_lines > 0) 1 else 0;
        const line_q = tokens.quarters(line) + sep_q;
        if (used_quarters + line_q > token_truncation_quarters) break;
        used_quarters += line_q;
        tok_end = pos2 + line.len;
        tok_lines += 1;
        pos2 += line.len + 1;
    }
    if (tok_lines == 0) return null;
    return .{ .text = bounded[0..tok_end], .lines = tok_lines, .total = total };
}

fn countLines(content: []const u8) u32 {
    return @intCast(std.mem.count(u8, content, "\n") + 1);
}

// ---- directory listing ------------------------------------------------------

const DirEntry = struct {
    name: []const u8,
    kind: Io.File.Kind,
};

fn formatDirectory(a: Allocator, io: Io, dir_path: []const u8, access: Engine.Access) Allocator.Error!?[]const u8 {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    const filter = access.filters();
    var entries: std.ArrayList(DirEntry) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch return null) |e| {
        if (filter) {
            const full = try std.fs.path.join(a, &.{ dir_path, e.name });
            if (try access.hidesFacts(a, try paths.resolve(a, io, full))) continue;
        }
        var kind = e.kind;
        if (kind == .unknown) {
            if (dir.statFile(io, e.name, .{ .follow_symlinks = false })) |st| {
                kind = st.kind;
            } else |_| {}
        }
        try entries.append(a, .{ .name = try a.dupe(u8, e.name), .kind = kind });
    }

    std.mem.sort(DirEntry, entries.items, {}, dirEntryLessThan);

    const total = entries.items.len;
    const truncated = total > max_dir_entries;
    const visible = if (truncated) entries.items[0..max_dir_entries] else entries.items;

    var body: std.ArrayList(u8) = .empty;
    try body.print(a, "total {d}", .{total});
    for (visible) |entry| {
        const is_dir = entry.kind == .directory;
        const is_link = entry.kind == .sym_link;
        const type_char: u8 = if (is_dir) 'd' else if (is_link) 'l' else '-';
        const suffix: []const u8 = if (is_dir) "/" else if (is_link) "@" else "";
        var size_buf: [32]u8 = undefined;
        var date_buf: [16]u8 = undefined;
        var size_str: []const u8 = "?";
        var date_str: []const u8 = "?";
        if (dir.statFile(io, entry.name, .{ .follow_symlinks = false })) |st| {
            size_str = std.fmt.bufPrint(&size_buf, "{d}", .{st.size}) catch "?";
            date_str = formatLsDate(&date_buf, st.mtime.toMilliseconds());
        } else |_| {}
        try body.print(a, "\n{c}{s} 1 - - {s: >8} {s} {s}{s}", .{
            type_char, unknown_permissions, size_str, date_str, entry.name, suffix,
        });
    }
    if (truncated) {
        try body.print(a, "\n... ({d} more entries not shown)", .{total - max_dir_entries});
    }

    return try std.fmt.allocPrint(
        a,
        "<system-reminder>\n[tool_use: Bash {{ command: \"ls -la {s}\" }}]\n[tool_result: <content>\n{s}\n</content>]\n</system-reminder>\n",
        .{ dir_path, body.items },
    );
}

/// Directories first, then case-insensitive alphabetical (lowercase before
/// uppercase on tie), matching JS `localeCompare` on ASCII names.
fn dirEntryLessThan(_: void, x: DirEntry, y: DirEntry) bool {
    const x_dir: u8 = if (x.kind == .directory) 0 else 1;
    const y_dir: u8 = if (y.kind == .directory) 0 else 1;
    if (x_dir != y_dir) return x_dir < y_dir;
    const n = @min(x.name.len, y.name.len);
    for (0..n) |i| {
        const lx = std.ascii.toLower(x.name[i]);
        const ly = std.ascii.toLower(y.name[i]);
        if (lx != ly) return lx < ly;
    }
    if (x.name.len != y.name.len) return x.name.len < y.name.len;
    for (0..n) |i| {
        if (x.name[i] != y.name[i]) return x.name[i] > y.name[i]; // 'a' (97) before 'A' (65)
    }
    return false;
}

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(clock: *const std.c.time_t, result: *Tm) ?*Tm;

fn formatLsDate(buf: *[16]u8, mtime_ms: i64) []const u8 {
    const sec: std.c.time_t = @intCast(@divFloor(mtime_ms, 1000));
    var tm: Tm = undefined;
    if (localtime_r(&sec, &tm) == null) return "?";
    const month = if (tm.mon >= 0 and tm.mon < 12) month_names[@intCast(tm.mon)] else "???";
    return std.fmt.bufPrint(buf, "{s} {d: >2} {d:0>2}:{d:0>2}", .{
        month,
        @as(u32, @intCast(@max(tm.mday, 0))),
        @as(u32, @intCast(@max(tm.hour, 0))),
        @as(u32, @intCast(@max(tm.min, 0))),
    }) catch "?";
}

// ---- tests ------------------------------------------------------------------

test "attachments: parseMentions syntax and edge cases" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = "/home/user/project";
    const home = "/home/user";

    const p1 = try parseMentions(a, "look at @/src/main.ts and @./utils.ts", cwd, home, &.{});
    try std.testing.expectEqual(2, p1.len);
    try std.testing.expectEqualStrings("/src/main.ts", p1[0].path);
    try std.testing.expectEqualStrings("/home/user/project/utils.ts", p1[1].path);

    // Quotes, spaces, dedup, bare names.
    const p2 = try parseMentions(a, "@\"my file.ts\" @Data @Data @src", cwd, home, &.{});
    try std.testing.expectEqual(3, p2.len);
    try std.testing.expectEqualStrings("/home/user/project/my file.ts", p2[0].path);
    try std.testing.expectEqualStrings("/home/user/project/Data", p2[1].path);
    try std.testing.expectEqualStrings("/home/user/project/src", p2[2].path);

    // Emails, embedded mentions, escaped @.
    const p3 = try parseMentions(a, "user@example.com x@src/a.ts \\@src/a.ts", cwd, home, &.{});
    try std.testing.expectEqual(0, p3.len);

    // CJK boundaries, trailing punctuation, line ranges, invalid ranges.
    const p4 = try parseMentions(a, "查看。@src/a.ts#L2-4, @\"my file.ts#L1\" @a.ts#L0 @a.ts#L4-2 @b.ts#L3-L5!", cwd, home, &.{});
    try std.testing.expectEqual(3, p4.len);
    try std.testing.expectEqualStrings("/home/user/project/src/a.ts", p4[0].path);
    try std.testing.expectEqual(Range{ .offset = 2, .limit = 3 }, p4[0].range.?);
    try std.testing.expectEqualStrings("/home/user/project/my file.ts", p4[1].path);
    try std.testing.expectEqual(Range{ .offset = 1, .limit = 1 }, p4[1].range.?);
    try std.testing.expectEqualStrings("/home/user/project/b.ts", p4[2].path);
    try std.testing.expectEqual(Range{ .offset = 3, .limit = 3 }, p4[2].range.?);

    // Home expansion without expanding named users.
    const p5 = try parseMentions(a, "@~ @~/src/../a.ts @~other/a.ts", cwd, home, &.{});
    try std.testing.expectEqual(3, p5.len);
    try std.testing.expectEqualStrings("/home/user", p5[0].path);
    try std.testing.expectEqualStrings("/home/user/a.ts", p5[1].path);
    try std.testing.expectEqualStrings("/home/user/project/~other/a.ts", p5[2].path);

    // Empty home skips ~ and ~/... instead of turning them into relative paths.
    const p5_no_home = try parseMentions(a, "@~ @~/a.ts @b.ts", cwd, "", &.{});
    try std.testing.expectEqual(1, p5_no_home.len);
    try std.testing.expectEqualStrings("/home/user/project/b.ts", p5_no_home[0].path);

    // POSIX backslash escapes and escaped trailing punctuation.
    const p6 = try parseMentions(a, "see @my\\ dir/a\\ \\(1\\).ts @Report\\ \\(final\\) @what\\?. @a.ts, @b\\\\.", cwd, home, &.{});
    try std.testing.expectEqual(5, p6.len);
    try std.testing.expectEqualStrings("/home/user/project/my dir/a (1).ts", p6[0].path);
    try std.testing.expectEqualStrings("/home/user/project/Report (final)", p6[1].path);
    try std.testing.expectEqualStrings("/home/user/project/what?", p6[2].path);
    try std.testing.expectEqualStrings("/home/user/project/a.ts", p6[3].path);
    try std.testing.expectEqualStrings("/home/user/project/b\\", p6[4].path);

    // Agent name precedence: bare skipped, explicit ./ or quoted kept.
    const p7 = try parseMentions(a, "@reviewer @./reviewer @\"reviewer\"", cwd, home, &.{"reviewer"});
    try std.testing.expectEqual(1, p7.len); // ./reviewer and "reviewer" deduplicate to same abs path
    try std.testing.expectEqualStrings("/home/user/project/reviewer", p7[0].path);

    // Separate line ranges on the same file are kept distinct.
    const p8 = try parseMentions(a, "@a.ts#L2-3 @a.ts#L2-3 @a.ts#L4", cwd, home, &.{});
    try std.testing.expectEqual(2, p8.len);
    try std.testing.expectEqual(Range{ .offset = 2, .limit = 2 }, p8[0].range.?);
    try std.testing.expectEqual(Range{ .offset = 4, .limit = 1 }, p8[1].range.?);
}

test "attachments: files, directories, limits, unsupported, and permissions" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    const io = t.rt.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const ws = try std.fs.path.join(a, &.{ base, "ws" });
    const outside = try std.fs.path.join(a, &.{ base, "outside" });
    const home = try std.fs.path.join(a, &.{ base, "home" });
    try tmp.dir.createDirPath(io, "ws/docs/sub");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/docs/secret.md", .data = "PINEAPPLE-77\nline2\nline3" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/docs/other.txt", .data = "visible" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/photo.png", .data = (try image_mod.decodeBase64(a, image_mod.test_png_b64)).? });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/corrupt.png", .data = "not a png" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/spec.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/big.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/empty.pdf", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/nb.ipynb", .data = "{\"cells\":[]}" });
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdfinfo", .data =
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\[ "$1" = "--" ] && shift
        \\case "$1" in
        \\  *big.pdf) printf 'Pages: 15\n' ;;
        \\  *) printf 'Pages: 1\n' ;;
        \\esac
        \\
    , .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdftotext", .data =
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\printf 'PDF-INLINE-OK\n\f'
        \\
    , .flags = .{ .permissions = .executable_file } });
    try t.env.put("PATH", try std.fmt.allocPrint(a, "{s}/bin:/usr/bin:/bin", .{base}));
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/archive.zip", .data = "PK\x03\x04" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/private.txt", .data = "OUTSIDE-SECRET" });
    try tmp.dir.symLink(io, try std.fs.path.join(a, &.{ outside, "private.txt" }), "ws/escape_link", .{});
    try tmp.dir.symLink(io, try std.fs.path.join(a, &.{ ws, "docs/secret.md" }), "ws/secret_link", .{});
    try tmp.dir.symLink(io, try std.fs.path.join(a, &.{ ws, "docs" }), "ws/docs_link", .{});
    try tmp.dir.symLink(io, try std.fs.path.join(a, &.{ ws, "docs/secret.md" }), "ws/docs/secret_alias", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/raw.custom", .data = "a\x00b" });

    const data: @import("../config/paths.zig").DataPaths = .{ .root = try std.fs.path.join(a, &.{ base, "data" }), .project = "p" };
    const json = @import("../base/json.zig");
    const empty_settings: @import("../config/settings.zig").Settings = .{
        .merged = json.emptyObject(),
        .layers = .initFill(json.emptyObject()),
        .warnings = &.{},
    };
    const engine = try Engine.init(t.rt, .{
        .settings = empty_settings,
        .home = home,
        .data = data,
        .config_dir_name = ".qoder",
        .disallowed = &.{"Read(/docs/secret.md)"},
    });
    defer engine.deinit();

    const ws_cfg: c.Workspace = .{ .root = ws, .project_root = ws, .write_roots = &.{ws}, .read_roots = &.{ws} };
    const empty_view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(t.rt, .{
        .session_id = "s1",
        .model_key = "m",
        .max_turns = 0,
        .cwd = ws,
        .workspace = ws_cfg,
        .tools = &empty_view,
    });
    defer scope.release();

    const runOne = struct {
        fn run(al: Allocator, i_o: Io, eng: *Engine, sc: *c.Scope, h: []const u8, prompt_text: []const u8) !Result {
            const mentions = try parseMentions(al, prompt_text, sc.cwd, h, &.{});
            const already = try al.alloc(?i64, mentions.len);
            for (already, mentions) |*slot, m| {
                slot.* = if (sc.read_state.get(m.path)) |st| (if (st.full and !st.not_in_context) st.mtime_ms else null) else null;
            }
            const access = Engine.Access.init(eng, sc);
            defer access.deinit();
            return collect(al, i_o, .{ .mentions = mentions, .already_read = already, .access = access, .env = sc.rt.env, .cancel = &sc.cancel, .cwd = sc.cwd });
        }
    }.run;

    // Denied file, symlink to denied file, outside path, symlink outside, binary, missing: all skipped.
    const blocked = try runOne(a, io, engine, scope, home, "@docs/secret.md @secret_link @../outside/private.txt @escape_link @archive.zip @missing.txt");
    try std.testing.expectEqual(0, blocked.blocks.len);
    try std.testing.expectEqual(0, blocked.reads.len);

    // Allowed file and directory (denied file hidden from directory listing).
    const ok = try runOne(a, io, engine, scope, home, "check @docs/other.txt and @docs");
    try std.testing.expectEqual(2, ok.blocks.len);
    try std.testing.expect(std.mem.find(u8, ok.blocks[0].text.text, "[tool_use: Read { path: \"") != null);
    try std.testing.expect(std.mem.find(u8, ok.blocks[0].text.text, "\nvisible\n</content>]") != null);
    try std.testing.expect(std.mem.find(u8, ok.blocks[1].text.text, "[tool_use: Bash { command: \"ls -la ") != null);
    try std.testing.expect(std.mem.find(u8, ok.blocks[1].text.text, "sub/") != null);
    try std.testing.expect(std.mem.find(u8, ok.blocks[1].text.text, "other.txt") != null);
    try std.testing.expect(std.mem.find(u8, ok.blocks[1].text.text, "secret.md") == null);
    try std.testing.expect(std.mem.find(u8, ok.blocks[1].text.text, "secret_alias") == null);
    try std.testing.expectEqual(1, ok.reads.len);
    try std.testing.expect(ok.reads[0].state.full);

    // Symlinked directory hides entries whose resolved targets match Read deny rules.
    const linked_dir = try runOne(a, io, engine, scope, home, "@docs_link");
    try std.testing.expectEqual(1, linked_dir.blocks.len);
    try std.testing.expect(std.mem.find(u8, linked_dir.blocks[0].text.text, "other.txt") != null);
    try std.testing.expect(std.mem.find(u8, linked_dir.blocks[0].text.text, "secret.md") == null);
    try std.testing.expect(std.mem.find(u8, linked_dir.blocks[0].text.text, "secret_alias") == null);

    // Non-text file (embedded NUL) leaves offset=null so a later Read shows the encoding note.
    const nul_file = try runOne(a, io, engine, scope, home, "@raw.custom");
    try std.testing.expectEqual(1, nul_file.blocks.len);
    try std.testing.expectEqual(1, nul_file.reads.len);
    try std.testing.expect(nul_file.reads[0].state.offset == null);

    // Applying read_state deduplicates an unchanged second mention.
    for (ok.reads) |r| try scope.read_state.put(r.path, r.state);
    const again = try runOne(a, io, engine, scope, home, "@docs/other.txt");
    try std.testing.expectEqual(0, again.blocks.len);

    // Valid image attaches reminder + image block + source note, and deduplicates on repeat.
    const img_res = try runOne(a, io, engine, scope, home, "@photo.png @corrupt.png");
    try std.testing.expectEqual(4, img_res.blocks.len);
    try std.testing.expect(std.mem.find(u8, img_res.blocks[0].text.text, "[tool_result: image attached below]") != null);
    try std.testing.expectEqualStrings("image/png", img_res.blocks[1].image.base64.media_type);
    try std.testing.expectEqualStrings("[Image: source: photo.png]\n", img_res.blocks[2].text.text);
    try std.testing.expect(std.mem.find(u8, img_res.blocks[3].text.text, "pixel data could not be decoded") != null);
    try std.testing.expectEqual(1, img_res.reads.len);
    for (img_res.reads) |r| try scope.read_state.put(r.path, r.state);
    try std.testing.expectEqual(0, (try runOne(a, io, engine, scope, home, "@photo.png")).blocks.len);

    // Image scaling and size boundary: PNGs over byte or pixel limits shrink to JPEG
    // (with coordinate-scale metadata when resized); oversized JPEGs produce a too-large note.
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/below.png", .data = try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes - 1) });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/exact.png", .data = try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes) });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/over.png", .data = try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes + 1) });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/wide.png", .data = try image_mod.makeSolidTestPng(a, 3456, 2234, .{ 180, 180, 180 }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/over.jpg", .data = try image_mod.makeSizedTestJpeg(a, image_mod.max_raw_bytes + 1) });
    const sized_imgs = try runOne(a, io, engine, scope, home, "@below.png @exact.png @over.png @wide.png @over.jpg");
    try std.testing.expectEqual(13, sized_imgs.blocks.len);
    try std.testing.expectEqualStrings("image/png", sized_imgs.blocks[1].image.base64.media_type);
    try std.testing.expectEqual(@as(usize, 5 << 20), sized_imgs.blocks[4].image.base64.data.len);
    try std.testing.expectEqualStrings("image/jpeg", sized_imgs.blocks[7].image.base64.media_type);
    try std.testing.expectEqualStrings("[Image: source: over.png]\n", sized_imgs.blocks[8].text.text);
    try std.testing.expectEqualStrings("image/jpeg", sized_imgs.blocks[10].image.base64.media_type);
    try std.testing.expectEqualStrings(
        "[Image: source: wide.png, original 3456x2234, displayed at 2000x1293. Multiply coordinates by 1.73 to map to original image.]\n",
        sized_imgs.blocks[11].text.text,
    );
    const over_note = sized_imgs.blocks[12].text.text;
    try std.testing.expect(std.mem.startsWith(u8, over_note, invalid_image_prefix));
    try std.testing.expect(std.mem.find(u8, over_note, "pixel data could not be decoded") == null);
    try std.testing.expect(std.mem.find(u8, over_note, "3,932,161 bytes") != null);
    try std.testing.expect(std.mem.find(u8, over_note, "3,932,160 raw bytes") != null);
    try std.testing.expect(std.mem.find(u8, over_note, "sips -Z 2000") != null);
    try std.testing.expect(std.mem.find(u8, over_note, "ImageMagick") != null);

    // PDF attaches extracted text (small), reference notice (>10 pages), or error note; notebooks attach content like QC.
    const pdf_and_nb = try runOne(a, io, engine, scope, home, "@spec.pdf @big.pdf @empty.pdf @nb.ipynb");
    try std.testing.expectEqual(4, pdf_and_nb.blocks.len);
    try std.testing.expectEqual(2, pdf_and_nb.reads.len);
    try std.testing.expect(pdf_and_nb.reads[0].state.full);
    try std.testing.expect(pdf_and_nb.reads[1].state.full);
    try std.testing.expect(std.mem.find(u8, pdf_and_nb.blocks[0].text.text, "PDF-INLINE-OK") != null);
    try std.testing.expect(isPdfReference(pdf_and_nb.blocks[1].text.text));
    try std.testing.expect(std.mem.find(u8, pdf_and_nb.blocks[1].text.text, "15 pages") != null);
    try std.testing.expect(std.mem.find(u8, pdf_and_nb.blocks[2].text.text, "Failed to read PDF: PDF file is empty.") != null);
    try std.testing.expect(std.mem.find(u8, pdf_and_nb.blocks[3].text.text, "{\"cells\":[]}") != null);
    for (pdf_and_nb.reads) |r| try scope.read_state.put(r.path, r.state);
    try std.testing.expectEqual(0, (try runOne(a, io, engine, scope, home, "@spec.pdf")).blocks.len);

    // Token truncation on bare CJK file matches QC (702 lines of 30 CJK chars).
    var cjk: std.ArrayList(u8) = .empty;
    for (0..1000) |line_idx| {
        if (line_idx > 0) try cjk.append(a, '\n');
        for (0..30) |_| try cjk.appendSlice(a, "中");
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/notes.txt", .data = cjk.items });
    const trunc = try runOne(a, io, engine, scope, home, "@notes.txt");
    try std.testing.expectEqual(2, trunc.blocks.len);
    try std.testing.expect(std.mem.find(u8, trunc.blocks[1].text.text, "truncated to the first 702 lines") != null);
    try std.testing.expectEqual(1, trunc.reads.len);
    try std.testing.expect(!trunc.reads[0].state.full);

    // Over 256 KiB bare mention is skipped, while explicit line range succeeds.
    const big = try a.alloc(u8, read_tool.max_output_bytes + 32);
    @memset(big, 'a');
    big[5] = '\n';
    big[11] = '\n';
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/big.txt", .data = big });
    try std.testing.expectEqual(0, (try runOne(a, io, engine, scope, home, "@big.txt")).blocks.len);
    const ranged = try runOne(a, io, engine, scope, home, "@big.txt#L1-2");
    try std.testing.expectEqual(1, ranged.blocks.len);
    try std.testing.expect(std.mem.find(u8, ranged.blocks[0].text.text, "offset: 1, limit: 2") != null);
    try std.testing.expect(!ranged.reads[0].state.full);

    // Tool-wide Read deny blocks every @file and @dir.
    const deny_read = try Engine.init(t.rt, .{
        .settings = empty_settings,
        .home = home,
        .data = data,
        .config_dir_name = ".qoder",
        .disallowed = &.{"Read"},
    });
    defer deny_read.deinit();
    try std.testing.expectEqual(0, (try runOne(a, io, deny_read, scope, home, "@docs/other.txt @docs")).blocks.len);

    // Read ask rule blocks in default mode, allows in bypass_permissions.
    const ask_layer = try json.parse(a, "{\"permissions\":{\"ask\":[\"Read(/docs/ask.txt)\"]}}");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/docs/ask.txt", .data = "need-ask" });
    var layers = std.EnumArray(@import("../config/settings.zig").Layer, json.Value).initFill(json.emptyObject());
    layers.set(.project, ask_layer);
    const ask_engine = try Engine.init(t.rt, .{
        .settings = .{ .merged = ask_layer, .layers = layers, .warnings = &.{} },
        .home = home,
        .data = data,
        .config_dir_name = ".qoder",
    });
    defer ask_engine.deinit();
    try std.testing.expectEqual(0, (try runOne(a, io, ask_engine, scope, home, "@docs/ask.txt")).blocks.len);
    try ask_engine.setMode(.bypass_permissions);
    try std.testing.expectEqual(1, (try runOne(a, io, ask_engine, scope, home, "@docs/ask.txt")).blocks.len);

    // Additional directory in read_roots allows reading outside cwd.
    const extra_scope = try @import("../runtime/Scope.zig").create(t.rt, .{
        .session_id = "s2",
        .model_key = "m",
        .max_turns = 0,
        .cwd = ws,
        .workspace = .{ .root = ws, .project_root = ws, .write_roots = &.{ ws, outside }, .read_roots = &.{ ws, outside } },
        .tools = &empty_view,
    });
    defer extra_scope.release();
    const from_extra = try runOne(a, io, engine, extra_scope, home, "@../outside/private.txt");
    try std.testing.expectEqual(1, from_extra.blocks.len);
    try std.testing.expect(std.mem.find(u8, from_extra.blocks[0].text.text, "OUTSIDE-SECRET") != null);
    try std.testing.expectEqual(1, from_extra.mentioned_paths.len);
    try std.testing.expect(std.mem.endsWith(u8, from_extra.mentioned_paths[0], "/outside/private.txt"));

    // Resolved directory and file mentions record deduplicated `mentioned_paths`; denied/missing do not.
    const mixed = try runOne(a, io, engine, scope, home, "@docs @docs/other.txt @docs/other.txt#L1 @missing.txt @../outside/private.txt");
    try std.testing.expectEqual(2, mixed.mentioned_paths.len);
    try std.testing.expect(std.mem.endsWith(u8, mixed.mentioned_paths[0], "/docs"));
    try std.testing.expect(std.mem.endsWith(u8, mixed.mentioned_paths[1], "/docs/other.txt"));

    // Unicode NFC/NFD: denied @files and directory entries stay hidden across forms on macOS,
    // and mentioning both forms deduplicates to a single attachment.
    if (builtin.os.tag.isDarwin()) {
        try tmp.dir.createDirPath(io, "ws/uni");
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/uni/e\u{0301}.txt", .data = "NFD-SECRET" });
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/uni/\u{1112}\u{1161}\u{11ab}\u{1100}\u{1173}\u{11af}.txt", .data = "KO-SECRET" });
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/uni/tie\u{0302}\u{0301}ng_vie\u{0323}\u{0302}t.txt", .data = "VI-OPEN" });

        const uni_deny = try Engine.init(t.rt, .{
            .settings = empty_settings,
            .home = home,
            .data = data,
            .config_dir_name = ".qoder",
            .disallowed = &.{ "Read(**/*\u{00e9}.txt)", "Read(**/*\u{d55c}\u{ae00}.txt)" },
        });
        defer uni_deny.deinit();

        const denied_res = try runOne(a, io, uni_deny, scope, home, "@uni/e\u{0301}.txt @uni/\u{00e9}.txt @uni/\u{1112}\u{1161}\u{11ab}\u{1100}\u{1173}\u{11af}.txt @uni/ti\u{1ebf}ng_vi\u{1ec7}t.txt @uni/tie\u{0302}\u{0301}ng_vie\u{0323}\u{0302}t.txt");
        try std.testing.expectEqual(1, denied_res.blocks.len);
        try std.testing.expect(std.mem.find(u8, denied_res.blocks[0].text.text, "VI-OPEN") != null);

        const dir_res = try runOne(a, io, uni_deny, scope, home, "@uni");
        try std.testing.expectEqual(1, dir_res.blocks.len);
        try std.testing.expect(std.mem.find(u8, dir_res.blocks[0].text.text, "total 1") != null);
    }
}

test "attachments: vision PDF renders page images and keeps independent 120s budget" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.createDirPath(io, "home");
    const ws = try std.fs.path.join(a, &.{ root, "ws" });
    const home = try std.fs.path.join(a, &.{ root, "home" });
    const jpg = (try image_mod.decodeBase64(a, image_mod.test_jpeg_b64)).?;
    try tmp.dir.writeFile(io, .{ .sub_path = "page.jpg", .data = jpg });
    const jpg_path = try std.fs.path.join(a, &.{ root, "page.jpg" });

    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdfinfo", .data =
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\[ "$1" = "--" ] && shift
        \\case "$1" in
        \\  *big.pdf) printf 'Pages: 12\n' ;;
        \\  *multi.pdf) printf 'Pages: 2\n' ;;
        \\  *) printf 'Pages: 1\n' ;;
        \\esac
        \\
    , .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdftotext", .data =
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\printf 'TEXT-MODE\n\f'
        \\
    , .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/multi.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/slow.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/big.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/after.txt", .data = "AFTER-OK\n" });
    try t.env.put("PATH", try std.fmt.allocPrint(a, "{s}/bin:/usr/bin:/bin", .{root}));

    const empty_settings: @import("../config/settings.zig").Settings = .{
        .merged = @import("../base/json.zig").emptyObject(),
        .layers = .initFill(@import("../base/json.zig").emptyObject()),
        .warnings = &.{},
    };
    const data: @import("../config/paths.zig").DataPaths = .{ .root = home, .project = home };
    const engine = try Engine.init(t.rt, .{
        .settings = empty_settings,
        .home = home,
        .data = data,
        .config_dir_name = ".qoder",
    });
    defer engine.deinit();
    var empty_view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(t.rt, .{
        .session_id = "s-pdf-vis",
        .model_key = "m",
        .max_turns = 0,
        .cwd = ws,
        .workspace = .{ .root = ws, .project_root = ws, .write_roots = &.{ws}, .read_roots = &.{ws} },
        .tools = &empty_view,
    });
    defer scope.release();

    const access = Engine.Access.init(engine, scope);
    defer access.deinit();

    // Missing pdftoppm with vision reports an error block instead of falling back to text.
    const m_miss = try parseMentions(a, "@multi.pdf", ws, home, &.{});
    const miss_already = try a.alloc(?i64, m_miss.len);
    @memset(miss_already, null);
    const miss_res = try collect(a, io, .{
        .mentions = m_miss,
        .already_read = miss_already,
        .access = access,
        .env = t.env,
        .cancel = &scope.cancel,
        .cwd = ws,
        .vision = true,
    });
    try std.testing.expectEqual(@as(usize, 1), miss_res.blocks.len);
    try std.testing.expect(std.mem.find(u8, miss_res.blocks[0].text.text, "Failed to read PDF: Required Poppler tools") != null);

    // Install stand-in pdftoppm (slow.pdf sleeps 80ms to verify independent PDF budget).
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdftoppm", .data = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\first=1; last=1
        \\while [ $# -gt 0 ]; do
        \\  case "$1" in
        \\    -jpeg) shift ;;
        \\    -r) shift 2 ;;
        \\    -f) first="$2"; shift 2 ;;
        \\    -l) last="$2"; shift 2 ;;
        \\    --) shift; break ;;
        \\    *) break ;;
        \\  esac
        \\done
        \\in="$1"; prefix="$2"
        \\case "$in" in
        \\  *slow.pdf) sleep 0.08 ;;
        \\esac
        \\p="$first"
        \\while [ "$p" -le "$last" ]; do
        \\  cp "{s}" "${{prefix}}-${{p}}.jpg"
        \\  p=$((p + 1))
        \\done
        \\
    , .{jpg_path}), .flags = .{ .permissions = .executable_file } });

    // Vision renders multi.pdf as header + 2 image blocks and big.pdf as reference.
    const m_vis = try parseMentions(a, "@multi.pdf @big.pdf", ws, home, &.{});
    const vis_already = try a.alloc(?i64, m_vis.len);
    @memset(vis_already, null);
    const vis_res = try collect(a, io, .{
        .mentions = m_vis,
        .already_read = vis_already,
        .access = access,
        .env = t.env,
        .cancel = &scope.cancel,
        .cwd = ws,
        .vision = true,
    });
    try std.testing.expectEqual(@as(usize, 4), vis_res.blocks.len);
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "<system-reminder>\n[tool_use: Read {{ path: \"{s}/multi.pdf\" }}]\n[tool_result: PDF multi.pdf (0.0 KB, 2 pages) rendered as page images below]\n</system-reminder>", .{ws}),
        vis_res.blocks[0].text.text,
    );
    try std.testing.expectEqualStrings("image/jpeg", vis_res.blocks[1].image.base64.media_type);
    try std.testing.expectEqualStrings("image/jpeg", vis_res.blocks[2].image.base64.media_type);
    try std.testing.expect(isPdfReference(vis_res.blocks[3].text.text));
    try std.testing.expectEqual(@as(usize, 0), vis_res.reads.len);
    try std.testing.expectEqual(@as(usize, 2), vis_res.mentioned_paths.len);

    // Slow PDF exceeding the optional 30ms budget neither times out nor starves a following @after.txt.
    const m_slow = try parseMentions(a, "@slow.pdf @after.txt", ws, home, &.{});
    const slow_already = try a.alloc(?i64, m_slow.len);
    @memset(slow_already, null);
    const slow_res = try collect(a, io, .{
        .mentions = m_slow,
        .already_read = slow_already,
        .access = access,
        .env = t.env,
        .cancel = &scope.cancel,
        .cwd = ws,
        .vision = true,
        .budget_ms = 30,
    });
    try std.testing.expectEqual(@as(usize, 3), slow_res.blocks.len);
    try std.testing.expectEqualStrings("image/jpeg", slow_res.blocks[1].image.base64.media_type);
    try std.testing.expect(std.mem.find(u8, slow_res.blocks[2].text.text, "AFTER-OK") != null);
}

test "fuzz attachments parseMentions" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, s: *std.testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var buf: [512]u8 = undefined;
            _ = try parseMentions(arena.allocator(), buf[0..s.slice(&buf)], "/ws", "/home/u", &.{"Explore"});
        }
    }.one, .{ .corpus = &.{ "check @docs/secret.md#L1-3", "@\"a b.txt\" user@example.com", "查看。@my\\ dir/a\\?.ts" } });
}
