//! Reads user input: all of stdin as text, or stream-json lines one by one.

const std = @import("std");
const image_mod = @import("../base/image.zig");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_text_bytes = 8 << 20;
pub const max_line_bytes = 32 << 20;

/// How long to wait for the first byte of stdin when there is a prompt.
pub const silence_ms = 3_000;

/// Reads `file` to its end. With `patience`, gives up when nothing at all
/// arrives in that many milliseconds: a pipe inherited from a program that
/// neither writes to it nor closes it would block for ever.
pub fn readText(arena: Allocator, io: Io, file: Io.File, patience: ?u31) error{ OutOfMemory, TooLong, ReadFailed, Silent }![]const u8 {
    if (patience) |ms| {
        var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, ms) catch 1; // then the read decides
        if (ready == 0) return error.Silent;
    }
    var buf: [64 * 1024]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |e| switch (e) {
            error.EndOfStream => return out.items,
            else => return error.ReadFailed,
        };
        if (out.items.len + n > max_text_bytes) return error.TooLong;
        try out.appendSlice(arena, buf[0..n]);
    }
}

// ---- stream-json lines ------------------------------------------------------

pub const UserBlocks = struct {
    blocks: []const types.Block,
    /// Coordinate-scale annotations for any resized images (emitted as a
    /// trailing synthetic user message, matching QC `addImageMetadataMessage`).
    image_metadata: []const []const u8 = &.{},
};

pub const Line = union(enum) {
    /// Nothing to submit.
    skip,
    /// Blocks of a user message, at least one of them non-empty text or image.
    user: UserBlocks,
    /// Not JSON.
    malformed,
    /// An image block could not be validated (e.g. corrupt or > max_raw_bytes).
    image_error: []const u8,
    /// A message this program cannot process.
    rejected: []const u8,
};

const block_text = "Invalid stream-json user content block";

pub const Content = union(enum) {
    /// Empty or not a message.
    skip,
    user: UserBlocks,
    /// The type of a block that cannot be processed.
    unsupported: []const u8,
    /// An image block could not be validated (e.g. corrupt or > max_raw_bytes).
    image_error: []const u8,
};

const ParsedImage = union(enum) {
    ok: struct {
        source: types.ImageSource,
        metadata: ?[]const u8 = null,
    },
    problem: []const u8,
};

fn decodeImageBlock(arena: Allocator, scratch: ?Allocator, data: []const u8) Allocator.Error!ParsedImage {
    return switch (try image_mod.fromBase64WithOptions(arena, data, .{ .scratch = scratch })) {
        .ok => |img| .{ .ok = .{
            .source = .{ .base64 = .{ .media_type = img.media_type, .data = img.base64 } },
            .metadata = if (img.dimensions) |d| try image_mod.createImageMetadataText(arena, d, null) else null,
        } },
        .invalid_base64 => .{ .problem = "Unable to attach image: invalid base64 image data." },
        .not_an_image => .{ .problem = "Unable to attach image: unsupported or corrupt image (expected PNG, JPEG, GIF, or WebP)." },
        .corrupt => |why| .{ .problem = try std.fmt.allocPrint(arena, "Unable to attach image because it could not be decoded completely or read from its source. Export the original image as a new JPEG or PNG file and try again. Image processing error: Unable to read image: {s}. Use a valid image file before retrying.", .{why}) },
        .too_large => |info| .{ .problem = try std.fmt.allocPrint(arena, "Unable to attach image: {s}", .{try image_mod.tooLargeDetail(arena, info)}) },
    };
}

fn parseImageBlock(arena: Allocator, scratch: ?Allocator, x: json.Value) Allocator.Error!ParsedImage {
    const source = json.get(x, "source") orelse return .{ .problem = "Invalid image block: missing source" };
    if (source != .object) return .{ .problem = "Invalid image block: source must be an object" };
    const stype = json.str(source, "type");
    if (std.mem.eql(u8, stype, "base64")) {
        const data = json.asStr(json.get(source, "data") orelse .null) orelse return .{ .problem = "Invalid image block: missing base64 data" };
        return decodeImageBlock(arena, scratch, data);
    }
    if (std.mem.eql(u8, stype, "url")) {
        const raw = util.trimSpace(json.asStr(json.get(source, "url") orelse .null) orelse "");
        if (raw.len == 0) return .{ .problem = "Invalid image block: missing url" };
        if (std.ascii.startsWithIgnoreCase(raw, "data:")) {
            const comma = std.mem.findScalar(u8, raw, ',') orelse return .{ .problem = "Unable to attach image: unsupported data URL." };
            const header = raw[0..comma];
            if (!std.ascii.endsWithIgnoreCase(header, ";base64")) return .{ .problem = "Unable to attach image: unsupported data URL." };
            return decodeImageBlock(arena, scratch, raw[comma + 1 ..]);
        }
        if (!std.ascii.startsWithIgnoreCase(raw, "http://") and !std.ascii.startsWithIgnoreCase(raw, "https://")) {
            return .{ .problem = "Invalid image block: url must use http(s) or data: URI" };
        }
        return .{ .ok = .{ .source = .{ .url = raw } } };
    }
    return .{ .problem = "Invalid image block: source.type must be \"base64\" or \"url\"" };
}

/// The content of one user message from an SDK.
pub fn parseContent(arena: Allocator, content: json.Value) Allocator.Error!Content {
    return parseContentWithScratch(arena, null, content);
}

pub fn parseContentWithScratch(arena: Allocator, scratch: ?Allocator, content: json.Value) Allocator.Error!Content {
    var blocks: std.ArrayList(types.Block) = .empty;
    var image_metadata: std.ArrayList([]const u8) = .empty;
    var spoke = false;
    switch (content) {
        .string => |s| {
            spoke = s.len > 0;
            try blocks.append(arena, .{ .text = .{ .text = s } });
        },
        .array => |xs| for (xs.items) |x| {
            if (json.asStr(x)) |text| {
                spoke = spoke or text.len > 0;
                try blocks.append(arena, .{ .text = .{ .text = text } });
                continue;
            }
            const kind = json.strOr(x, "type", "unknown");
            if (std.mem.eql(u8, kind, "text")) {
                const text = json.get(x, "text") orelse .null;
                if (text != .string) return .{ .unsupported = kind };
                spoke = spoke or text.string.len > 0;
                try blocks.append(arena, .{ .text = .{ .text = text.string } });
            } else if (std.mem.eql(u8, kind, "image")) {
                switch (try parseImageBlock(arena, scratch, x)) {
                    .ok => |img| {
                        spoke = true;
                        try blocks.append(arena, .{ .image = img.source });
                        if (img.metadata) |meta| try image_metadata.append(arena, meta);
                    },
                    .problem => |why| return .{ .image_error = why },
                }
            } else return .{ .unsupported = kind };
        },
        else => {},
    }
    return if (spoke) .{ .user = .{ .blocks = blocks.items, .image_metadata = image_metadata.items } } else .skip;
}

/// Total: any input yields one of the cases.
pub fn parseLine(arena: Allocator, raw: []const u8) Allocator.Error!Line {
    return parseLineWithScratch(arena, null, raw);
}

pub fn parseLineWithScratch(arena: Allocator, scratch: ?Allocator, raw: []const u8) Allocator.Error!Line {
    const line = util.trimSpace(raw);
    if (line.len == 0) return .skip;
    const v = json.parse(arena, line) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .malformed;
    if (!std.mem.eql(u8, json.str(v, "type"), "user")) return .skip;
    const content = json.get(json.get(v, "message") orelse .null, "content") orelse return .skip;
    var blocks: std.ArrayList(types.Block) = .empty;
    var image_metadata: std.ArrayList([]const u8) = .empty;
    var spoke = false;
    switch (content) {
        .string => |s| {
            spoke = s.len > 0;
            try blocks.append(arena, .{ .text = .{ .text = s } });
        },
        .array => |xs| for (xs.items) |x| {
            if (json.asStr(x)) |text| {
                spoke = spoke or text.len > 0;
                try blocks.append(arena, .{ .text = .{ .text = text } });
                continue;
            }
            const kind = json.str(x, "type");
            if (std.mem.eql(u8, kind, "image")) {
                switch (try parseImageBlock(arena, scratch, x)) {
                    .ok => |img| {
                        spoke = true;
                        try blocks.append(arena, .{ .image = img.source });
                        if (img.metadata) |meta| try image_metadata.append(arena, meta);
                    },
                    .problem => |why| return .{ .image_error = why },
                }
            } else if (std.mem.eql(u8, kind, "text")) {
                const text = json.get(x, "text") orelse .null;
                if (text != .string) return .{ .rejected = block_text };
                spoke = spoke or text.string.len > 0;
                try blocks.append(arena, .{ .text = .{ .text = text.string } });
            } else return .{ .rejected = block_text };
        },
        else => return .skip,
    }
    return if (spoke) .{ .user = .{ .blocks = blocks.items, .image_metadata = image_metadata.items } } else .skip;
}

/// A thread that reads stdin line by line and hands each line to the main
/// thread. It waits for `next` before it reads on, so unread input stays in
/// the pipe. Not a runtime job: a blocked read cannot be interrupted.
pub const LineReader = struct {
    rt: *c.Runtime,
    file: Io.File,
    /// Main thread. The line is valid until `next` is called.
    on_line: *const fn (*LineReader, Received) void,
    limit: usize = max_line_bytes,
    node: c.Runtime.Node = undefined,
    received: Received = .end,
    ready: Io.Semaphore = .{},
    thread: ?std.Thread = null,
    /// The thread has exited or is about to.
    ended: bool = false,

    pub const Received = union(enum) { line: []const u8, too_long, end };

    pub fn start(r: *LineReader) std.Thread.SpawnError!void {
        r.thread = try std.Thread.spawn(.{}, loop, .{r});
    }

    pub fn next(r: *LineReader) void {
        r.ready.post(r.rt.io);
    }

    /// Only after `end` or `too_long` was received.
    pub fn join(r: *LineReader) void {
        if (r.thread) |t| t.join();
        r.thread = null;
    }

    fn loop(r: *LineReader) void {
        const io = r.rt.io;
        const gpa = r.rt.gpa;
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(gpa);
        var start_at: usize = 0;
        var scanned: usize = 0; // no line break before this
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            if (std.mem.findScalarPos(u8, pending.items, scanned, '\n')) |end| {
                r.deliver(.{ .line = std.mem.trimEnd(u8, pending.items[start_at..end], "\r") });
                r.ready.waitUncancelable(io);
                start_at = end + 1;
                scanned = start_at;
                continue;
            }
            pending.replaceRangeAssumeCapacity(0, start_at, &.{});
            start_at = 0;
            scanned = pending.items.len;
            if (pending.items.len > r.limit) return r.deliver(.too_long);
            const n = r.file.readStreaming(io, &.{&buf}) catch break;
            pending.appendSlice(gpa, buf[0..n]) catch return r.deliver(.too_long);
        }
        if (pending.items.len > 0) {
            r.deliver(.{ .line = std.mem.trimEnd(u8, pending.items, "\r") });
            r.ready.waitUncancelable(io);
        }
        r.deliver(.end);
    }

    fn deliver(r: *LineReader, x: Received) void {
        r.received = x;
        r.node = .{ .cont = .{ .ctx = r, .func = onMain } };
        r.rt.post(&r.node);
    }

    fn onMain(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const r: *LineReader = @ptrCast(@alignCast(ctx.?));
        if (r.received != .line) r.ended = true;
        r.on_line(r, r.received);
    }
};

// ---- tests ------------------------------------------------------------------

test "headless input: lines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "",                                                 "  ",                                                   "[]",
        "1",                                                "null",                                                 "{\"type\":\"x\"}",
        "{\"type\":\"user\"}",                              "{\"type\":\"user\",\"message\":{}}",                   "{\"type\":\"user\",\"message\":{\"content\":\"\"}}",
        "{\"type\":\"user\",\"message\":{\"content\":[]}}", "{\"type\":\"user\",\"message\":{\"content\":[\"\"]}}", "{\"type\":\"user\",\"message\":{\"content\":null}}",
    }) |s| try std.testing.expect(try parseLine(a, s) == .skip);
    for ([_][]const u8{ "{", "x", "{}}", "\xff" }) |s| try std.testing.expect(try parseLine(a, s) == .malformed);
    const two = (try parseLine(a, " {\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"a\"},\"b\"]}} ")).user.blocks;
    try std.testing.expectEqualStrings("b", two[1].text.text);
    const png_line = "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/jpeg\",\"data\":\"" ++ image_mod.test_png_b64 ++ "\"}}]}}";
    const img_blocks = (try parseLine(a, png_line)).user;
    try std.testing.expectEqualStrings("image/png", img_blocks.blocks[0].image.base64.media_type);
    try std.testing.expectEqualStrings(image_mod.test_png_b64, img_blocks.blocks[0].image.base64.data);
    try std.testing.expectEqual(@as(usize, 0), img_blocks.image_metadata.len);
    try std.testing.expect((try parseLine(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"image\"}]}}")) == .image_error);
    try std.testing.expect((try parseLine(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"aGVsbG8=\"}}]}}")) == .image_error);
    try std.testing.expect((try parseLine(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"iVBORw0KGgo=\"}}]}}")) == .image_error);
    const data_url_upper = (try parseLine(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"url\",\"url\":\"DATA:image/png;BASE64," ++ image_mod.test_png_b64 ++ "\"}}]}}")).user.blocks;
    try std.testing.expectEqualStrings("image/png", data_url_upper[0].image.base64.media_type);
    try std.testing.expect((try parseLine(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"url\",\"url\":\"data:text/plain,foo;base64,iVBORw0KGgo=\"}}]}}")) == .image_error);
    try std.testing.expect((try parseLine(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"url\",\"url\":\"file:///etc/passwd\"}}]}}")) == .image_error);
    const https_url = (try parseLine(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"url\",\"url\":\"https://example.com/a.png\"}}]}}")).user.blocks;
    try std.testing.expectEqualStrings("https://example.com/a.png", https_url[0].image.url);
    try std.testing.expectEqualStrings(block_text, (try parseLine(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"text\"}]}}")).rejected);
    try std.testing.expectEqualStrings(block_text, (try parseLine(a, "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"audio\"}]}}")).rejected);
}

test "headless input: PNG scaling, oversized PNG conversion, and JPEG size limit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const b64_below = try image_mod.encodeBase64(a, try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes - 1));
    const b64_exact = try image_mod.encodeBase64(a, try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes));
    const b64_over_png = try image_mod.encodeBase64(a, try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes + 1));
    const b64_wide_png = try image_mod.encodeBase64(a, try image_mod.makeSolidTestPng(a, 3456, 2234, .{ 220, 220, 220 }));
    const b64_over_jpg = try image_mod.encodeBase64(a, try image_mod.makeSizedTestJpeg(a, image_mod.max_raw_bytes + 1));

    // Base64 PNG within limit stays unchanged PNG.
    for ([_][]const u8{ b64_below, b64_exact }) |d| {
        const line = try std.fmt.allocPrint(a, "{{\"type\":\"user\",\"message\":{{\"content\":[{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"{s}\"}}}}]}}}}", .{d});
        try std.testing.expectEqual(@as(usize, 5 << 20), (try parseLineWithScratch(a, std.testing.allocator, line)).user.blocks[0].image.base64.data.len);
        const content = json.get(json.get(try json.parse(a, line), "message").?, "content").?;
        try std.testing.expectEqual(@as(usize, 5 << 20), (try parseContentWithScratch(a, std.testing.allocator, content)).user.blocks[0].image.base64.data.len);
    }

    // Oversized PNG shrinks to JPEG; wide PNG also emits coordinate metadata.
    const over_png_line = try std.fmt.allocPrint(a, "{{\"type\":\"user\",\"message\":{{\"content\":[{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"{s}\"}}}}]}}}}", .{b64_over_png});
    const over_png_res = (try parseLineWithScratch(a, std.testing.allocator, over_png_line)).user;
    try std.testing.expectEqualStrings("image/jpeg", over_png_res.blocks[0].image.base64.media_type);
    try std.testing.expectEqual(@as(usize, 0), over_png_res.image_metadata.len);

    const wide_png_line = try std.fmt.allocPrint(a, "{{\"type\":\"user\",\"message\":{{\"content\":[{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"{s}\"}}}}]}}}}", .{b64_wide_png});
    const wide_png_res = (try parseLineWithScratch(a, std.testing.allocator, wide_png_line)).user;
    try std.testing.expectEqualStrings("image/jpeg", wide_png_res.blocks[0].image.base64.media_type);
    try std.testing.expectEqual(@as(usize, 1), wide_png_res.image_metadata.len);
    try std.testing.expectEqualStrings(
        "[Image: original 3456x2234, displayed at 2000x1293. Multiply coordinates by 1.73 to map to original image.]",
        wide_png_res.image_metadata[0],
    );

    // Oversized JPEG fails with size, limit, and resize hint through both base64 and data URL.
    const over_jpg_line = try std.fmt.allocPrint(a, "{{\"type\":\"user\",\"message\":{{\"content\":[{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"image/jpeg\",\"data\":\"{s}\"}}}}]}}}}", .{b64_over_jpg});
    const over_msg = (try parseLine(a, over_jpg_line)).image_error;
    try std.testing.expect(std.mem.find(u8, over_msg, "3,932,161 bytes") != null);
    try std.testing.expect(std.mem.find(u8, over_msg, "3,932,160 raw bytes") != null);
    try std.testing.expect(std.mem.find(u8, over_msg, "sips -Z 2000") != null);
    try std.testing.expect(std.mem.find(u8, over_msg, "ImageMagick") != null);
    const over_content = json.get(json.get(try json.parse(a, over_jpg_line), "message").?, "content").?;
    try std.testing.expectEqualStrings(over_msg, (try parseContent(a, over_content)).image_error);

    for ([_][]const u8{ b64_below, b64_exact }) |d| {
        const ok_url = try std.fmt.allocPrint(a, "{{\"type\":\"user\",\"message\":{{\"content\":[{{\"type\":\"image\",\"source\":{{\"type\":\"url\",\"url\":\"data:image/png;base64,{s}\"}}}}]}}}}", .{d});
        try std.testing.expectEqual(@as(usize, 5 << 20), (try parseLine(a, ok_url)).user.blocks[0].image.base64.data.len);
        const content = json.get(json.get(try json.parse(a, ok_url), "message").?, "content").?;
        try std.testing.expectEqual(@as(usize, 5 << 20), (try parseContent(a, content)).user.blocks[0].image.base64.data.len);
    }
    const over_url = try std.fmt.allocPrint(a, "{{\"type\":\"user\",\"message\":{{\"content\":[{{\"type\":\"image\",\"source\":{{\"type\":\"url\",\"url\":\"data:image/jpeg;base64,{s}\"}}}}]}}}}", .{b64_over_jpg});
    try std.testing.expectEqualStrings(over_msg, (try parseLine(a, over_url)).image_error);
    const over_url_content = json.get(json.get(try json.parse(a, over_url), "message").?, "content").?;
    try std.testing.expectEqualStrings(over_msg, (try parseContent(a, over_url_content)).image_error);
}

test "headless input: a silent stdin" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(0, std.c.pipe(&fds));
    const in: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const out: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer in.close(io);
    try std.testing.expectError(error.Silent, readText(gpa, io, in, 20));
    try out.writeStreamingAll(io, "data");
    out.close(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqualStrings("data", try readText(arena.allocator(), io, in, 20));
    // An end without data is not silence.
    try std.testing.expectEqualStrings("", try readText(arena.allocator(), io, in, 20));
}

test "headless input: reader keeps lines apart and ends" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.rt.io, .{ .sub_path = "in", .data = "one\r\n\ntwo\nlast" });
    const file = try tmp.dir.openFile(t.rt.io, "in", .{});
    defer file.close(t.rt.io);
    const S = struct {
        var out: std.ArrayList(u8) = .empty;
        fn on(r: *LineReader, x: LineReader.Received) void {
            switch (x) {
                .line => |l| {
                    out.print(std.testing.allocator, "[{s}]", .{l}) catch {};
                    r.next();
                },
                .too_long => out.appendSlice(std.testing.allocator, "!") catch {},
                .end => {},
            }
        }
    };
    defer S.out.deinit(std.testing.allocator);
    var r: LineReader = .{ .rt = t.rt, .file = file, .on_line = S.on };
    try r.start();
    t.rt.pumpUntil(&r.ended);
    r.join();
    try std.testing.expectEqualStrings("[one][][two][last]", S.out.items);
}

test "headless input: lone surrogate in stream-json becomes U+FFFD" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try parseLine(arena.allocator(), "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"hi \\ud83d\"}}");
    try std.testing.expect(got == .user);
    try std.testing.expectEqualStrings("hi \u{FFFD}", got.user.blocks[0].text.text);
}

test "fuzz headless input" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, s: *std.testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var buf: [1024]u8 = undefined;
            _ = try parseLine(arena.allocator(), buf[0..s.slice(&buf)]);
        }
    }.one, .{ .corpus = &.{"{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"a\"},\"b\"]}}"} });
}
