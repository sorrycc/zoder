//! Image validation, magic-byte detection, header dimension probing and base64
//! encoding shared by Read, MCP results, stream-json input and --attachment.
//! Pure and dependency-free: images are never scaled.

const std = @import("std");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Maximum raw image size in bytes (3,932,160 = 3.75 MiB), derived from QC's
/// 5 MiB (5,242,880-character) base64 payload limit: `(5 << 20) * 3 / 4`
/// (`API_IMAGE_MAX_BASE64_SIZE` / `IMAGE_TARGET_RAW_SIZE`).
pub const max_raw_bytes: usize = (5 << 20) * 3 / 4;

comptime {
    std.debug.assert(max_raw_bytes == 3_932_160);
    std.debug.assert(std.base64.standard.Encoder.calcSize(max_raw_bytes) == 5 << 20);
    std.debug.assert(std.base64.standard.Encoder.calcSize(max_raw_bytes + 1) > 5 << 20);
}

pub const Dimensions = struct { width: u32, height: u32 };

pub const Image = struct {
    /// Detected from the bytes: image/png, image/jpeg, image/gif or image/webp.
    media_type: []const u8,
    /// Canonical standard base64.
    base64: []const u8,
    bytes: usize,
    mtime_ms: i64 = 0,
    dimensions: ?Dimensions = null,
};

pub const Validated = union(enum) {
    ok: Image,
    invalid_base64,
    not_an_image,
    /// Raw image byte size that exceeded `max_raw_bytes`.
    too_large: u64,
};

pub const ReadResult = union(enum) {
    ok: Image,
    not_found,
    is_directory,
    not_regular,
    access_denied,
    not_directory,
    not_an_image,
    /// Raw file size in bytes that exceeded `max_raw_bytes`, or null if the
    /// file grew past the limit while reading and its size could not be read.
    too_large: ?u64,
    failed,
};

pub const resize_hint = "Resize or compress it first (for example, `sips -Z 2000 <file>` on macOS or ImageMagick `magick <file> -resize 2000x2000\\> <out>`).";

/// Formats a byte count with MiB and exact grouped bytes, e.g.
/// `4.51 MiB (4,727,753 bytes)`.
pub fn formatBytes(a: Allocator, n: u64) Allocator.Error![]const u8 {
    const mib = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(@as(u64, 1 << 20)));
    const digits = try std.fmt.allocPrint(a, "{d}", .{n});
    var grouped: std.ArrayList(u8) = try .initCapacity(a, digits.len + digits.len / 3);
    for (digits, 0..) |ch, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) grouped.appendAssumeCapacity(',');
        grouped.appendAssumeCapacity(ch);
    }
    return std.fmt.allocPrint(a, "{d:.2} MiB ({s} bytes)", .{ mib, grouped.items });
}

/// Shared explanation for images that exceed `max_raw_bytes`, naming the
/// image's size, the limit (3.75 MiB raw / 5 MiB base64), and how to shrink it.
pub fn tooLargeDetail(a: Allocator, size_bytes: ?u64) Allocator.Error![]const u8 {
    if (size_bytes) |n| {
        return std.fmt.allocPrint(
            a,
            "size is {s}, exceeding the 3.75 MiB (3,932,160 raw bytes, 5 MiB base64) limit; images are not scaled here. " ++ resize_hint,
            .{try formatBytes(a, n)},
        );
    }
    return "size exceeds the 3.75 MiB (3,932,160 raw bytes, 5 MiB base64) limit; images are not scaled here. " ++ resize_hint;
}

const extensions = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp" };

/// Whether `ext` (with leading dot, as returned by `std.fs.path.extension`) is
/// a supported image extension.
pub fn isExtension(ext: []const u8) bool {
    for (extensions) |x| if (std.ascii.eqlIgnoreCase(x, ext)) return true;
    return false;
}

/// Canonical supported image media type (normalizing `image/jpg` to
/// `image/jpeg`), or null when unrecognized.
pub fn canonicalMediaType(mime: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(mime, "image/png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(mime, "image/jpeg") or std.ascii.eqlIgnoreCase(mime, "image/jpg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(mime, "image/gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(mime, "image/webp")) return "image/webp";
    return null;
}

/// Whether `mime` names one of the four supported image media types.
pub fn isKnownMediaType(mime: []const u8) bool {
    return canonicalMediaType(mime) != null;
}

/// Real image format from the leading bytes, or null when unrecognized.
pub fn detect(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return "image/jpeg";
    if (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a")) return "image/gif";
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

/// Dimensions from the container header alone, or null when unreadable.
pub fn probeDimensions(bytes: []const u8, media_type: []const u8) ?Dimensions {
    if (std.mem.eql(u8, media_type, "image/png")) return probePng(bytes);
    if (std.mem.eql(u8, media_type, "image/jpeg")) return probeJpeg(bytes);
    if (std.mem.eql(u8, media_type, "image/gif")) return probeGif(bytes);
    if (std.mem.eql(u8, media_type, "image/webp")) return probeWebp(bytes);
    return null;
}

fn probePng(bytes: []const u8) ?Dimensions {
    if (bytes.len < 24 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return null;
    const w = std.mem.readInt(u32, bytes[16..20], .big);
    const h = std.mem.readInt(u32, bytes[20..24], .big);
    return if (w > 0 and h > 0) .{ .width = w, .height = h } else null;
}

fn probeGif(bytes: []const u8) ?Dimensions {
    if (bytes.len < 10) return null;
    const w = std.mem.readInt(u16, bytes[6..8], .little);
    const h = std.mem.readInt(u16, bytes[8..10], .little);
    return if (w > 0 and h > 0) .{ .width = w, .height = h } else null;
}

fn probeJpeg(bytes: []const u8) ?Dimensions {
    var i: usize = 2;
    while (i + 3 < bytes.len) {
        if (bytes[i] != 0xff) return null;
        while (i < bytes.len and bytes[i] == 0xff) i += 1;
        if (i >= bytes.len) return null;
        const marker = bytes[i];
        i += 1;
        if (marker == 0xd9 or marker == 0xda) return null;
        if (marker == 0x01 or (marker >= 0xd0 and marker <= 0xd8)) continue;
        if (i + 1 >= bytes.len) return null;
        const len = std.mem.readInt(u16, bytes[i..][0..2], .big);
        if (len < 2 or i + len > bytes.len) return null;
        const sof = (marker >= 0xc0 and marker <= 0xc3) or
            (marker >= 0xc5 and marker <= 0xc7) or
            (marker >= 0xc9 and marker <= 0xcb) or
            (marker >= 0xcd and marker <= 0xcf);
        if (sof) {
            if (len < 7) return null;
            const h = std.mem.readInt(u16, bytes[i + 3 ..][0..2], .big);
            const w = std.mem.readInt(u16, bytes[i + 5 ..][0..2], .big);
            return if (w > 0 and h > 0) .{ .width = w, .height = h } else null;
        }
        i += len;
    }
    return null;
}

fn probeWebp(bytes: []const u8) ?Dimensions {
    if (bytes.len < 20) return null;
    const chunk = bytes[12..16];
    var w: u32 = 0;
    var h: u32 = 0;
    if (std.mem.eql(u8, chunk, "VP8X")) {
        if (bytes.len < 30) return null;
        w = 1 + (@as(u32, bytes[24]) | (@as(u32, bytes[25]) << 8) | (@as(u32, bytes[26]) << 16));
        h = 1 + (@as(u32, bytes[27]) | (@as(u32, bytes[28]) << 8) | (@as(u32, bytes[29]) << 16));
    } else if (std.mem.eql(u8, chunk, "VP8L")) {
        if (bytes.len < 25 or bytes[20] != 0x2f) return null;
        const bits = std.mem.readInt(u32, bytes[21..25], .little);
        w = 1 + (bits & 0x3fff);
        h = 1 + ((bits >> 14) & 0x3fff);
    } else if (std.mem.eql(u8, chunk, "VP8 ")) {
        if (bytes.len < 30 or bytes[23] != 0x9d or bytes[24] != 0x01 or bytes[25] != 0x2a) return null;
        w = std.mem.readInt(u16, bytes[26..28], .little) & 0x3fff;
        h = std.mem.readInt(u16, bytes[28..30], .little) & 0x3fff;
    } else return null;
    return if (w > 0 and h > 0) .{ .width = w, .height = h } else null;
}

/// Base64 as servers and SDKs write it: also with line breaks, without padding
/// or in the URL-safe alphabet. null when it is something else.
pub fn decodeBase64(a: Allocator, data: []const u8) Allocator.Error!?[]const u8 {
    var text: std.ArrayList(u8) = try .initCapacity(a, data.len);
    for (data) |ch| switch (ch) {
        ' ', '\t', '\r', '\n' => {},
        '-' => text.appendAssumeCapacity('+'),
        '_' => text.appendAssumeCapacity('/'),
        else => text.appendAssumeCapacity(ch),
    };
    const bare = std.mem.trimEnd(u8, text.items, "=");
    const pad = text.items.len - bare.len;
    if (pad > 2) return null;
    if (pad > 0 and text.items.len % 4 != 0) return null;
    const decoder = std.base64.standard_no_pad.Decoder;
    const out = try a.alloc(u8, decoder.calcSizeForSlice(bare) catch return null);
    decoder.decode(out, bare) catch return null;
    return out;
}

pub fn encodeBase64(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try a.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}

/// Validates raw image bytes and encodes them as canonical base64.
pub fn fromBytes(a: Allocator, bytes: []const u8) Allocator.Error!Validated {
    const kind = detect(bytes) orelse return .not_an_image;
    if (bytes.len > max_raw_bytes) return .{ .too_large = bytes.len };
    return .{ .ok = .{
        .media_type = kind,
        .base64 = try encodeBase64(a, bytes),
        .bytes = bytes.len,
        .dimensions = probeDimensions(bytes, kind),
    } };
}

/// Inspects `data` in O(1) memory to validate base64 syntax and reject
/// oversized payloads before allocating a full decoded buffer.
fn inspectOversizedBase64(data: []const u8) ?Validated {
    var head: [16]u8 = undefined;
    var tail: [4]u8 = undefined;
    var bare_len: usize = 0;
    var pad: usize = 0;
    for (data) |raw_ch| switch (raw_ch) {
        ' ', '\t', '\r', '\n' => {},
        '=' => {
            pad += 1;
            if (pad > 2) return .invalid_base64;
        },
        else => {
            if (pad > 0) return .invalid_base64;
            const ch: u8 = switch (raw_ch) {
                '-' => '+',
                '_' => '/',
                'A'...'Z', 'a'...'z', '0'...'9', '+', '/' => raw_ch,
                else => return .invalid_base64,
            };
            if (bare_len < head.len) head[bare_len] = ch;
            tail[bare_len & 3] = ch;
            bare_len += 1;
        },
    };
    const total = bare_len + pad;
    if (bare_len == 0) return .invalid_base64;
    if (pad > 0 and total % 4 != 0) return .invalid_base64;
    const rem = bare_len & 3;
    if (rem == 1) return .invalid_base64;
    const decoded_len: usize = (bare_len / 4) * 3 + switch (rem) {
        0 => @as(usize, 0),
        2 => 1,
        3 => 2,
        else => unreachable,
    };
    if (decoded_len <= max_raw_bytes) return null;

    const decoder = std.base64.standard_no_pad.Decoder;
    if (rem > 0) {
        var rem_buf: [2]u8 = undefined;
        decoder.decode(rem_buf[0 .. rem - 1], tail[0..rem]) catch return .invalid_base64;
    }
    var head_raw: [12]u8 = undefined;
    decoder.decode(&head_raw, &head) catch return .invalid_base64;
    if (detect(&head_raw) == null) return .not_an_image;
    return .{ .too_large = decoded_len };
}

fn readHeader(io: Io, file: Io.File, buf: *[12]u8) anyerror![]const u8 {
    var got: usize = 0;
    while (got < buf.len) {
        const n = file.readStreaming(io, &.{buf[got..]}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (n == 0) break;
        got += n;
    }
    return buf[0..got];
}

/// Decodes and validates a base64 image payload.
pub fn fromBase64(a: Allocator, data: []const u8) Allocator.Error!Validated {
    if (inspectOversizedBase64(data)) |early| return early;
    const bytes = try decodeBase64(a, data) orelse return .invalid_base64;
    if (bytes.len == 0) return .invalid_base64;
    return fromBytes(a, bytes);
}

/// Reads and validates an image file without blocking on pipes or devices.
pub fn readFile(a: Allocator, io: Io, path: []const u8) Allocator.Error!ReadResult {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch |e| return openError(e);
    switch (st.kind) {
        .file => {},
        .directory => return .is_directory,
        else => return .not_regular,
    }
    if (st.size > max_raw_bytes) {
        // Check magic bytes on the leading header without reading the whole file.
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch |e| return openError(e);
        defer file.close(io);
        const fst = file.stat(io) catch |e| return openError(e);
        switch (fst.kind) {
            .file => {},
            .directory => return .is_directory,
            else => return .not_regular,
        }
        if (fst.size > max_raw_bytes) {
            var head_buf: [12]u8 = undefined;
            const head = readHeader(io, file, &head_buf) catch |e| return openError(e);
            if (detect(head) == null) return .not_an_image;
            return .{ .too_large = fst.size };
        }
    }
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_raw_bytes + 1)) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => blk: {
            const file = Io.Dir.cwd().openFile(io, path, .{}) catch break :blk .{ .too_large = null };
            defer file.close(io);
            const fst = file.stat(io) catch break :blk .{ .too_large = null };
            if (fst.kind == .directory) break :blk .is_directory;
            if (fst.kind != .file) break :blk .not_regular;
            var head_buf: [12]u8 = undefined;
            const head = readHeader(io, file, &head_buf) catch break :blk .{ .too_large = if (fst.size > max_raw_bytes) fst.size else null };
            if (detect(head) == null) break :blk .not_an_image;
            break :blk .{ .too_large = if (fst.size > max_raw_bytes) fst.size else null };
        },
        else => openError(e),
    };
    var img = switch (try fromBytes(a, raw)) {
        .ok => |v| v,
        .too_large => |n| return .{ .too_large = n },
        .not_an_image, .invalid_base64 => return .not_an_image,
    };
    img.mtime_ms = st.mtime.toMilliseconds();
    return .{ .ok = img };
}

fn openError(e: anyerror) ReadResult {
    return switch (e) {
        error.FileNotFound => .not_found,
        error.NotDir => .not_directory,
        error.IsDir => .is_directory,
        error.AccessDenied, error.PermissionDenied => .access_denied,
        else => .failed,
    };
}

/// Anthropic-shaped image block for tool results and frames.
pub fn toJsonBlock(a: Allocator, img: Image) Allocator.Error!json.Value {
    return json.object(a, .{
        .type = "image",
        .source = .{ .type = "base64", .media_type = img.media_type, .data = img.base64 },
    });
}

pub fn dimensionsJson(a: Allocator, d: Dimensions) Allocator.Error!json.Value {
    return json.object(a, .{
        .originalWidth = d.width,
        .originalHeight = d.height,
        .displayWidth = d.width,
        .displayHeight = d.height,
    });
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "image: detect magic bytes and probe dimensions" {
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x10\x00\x00\x00\x08\x08\x02\x00\x00\x00";
    try testing.expectEqualStrings("image/png", detect(png).?);
    const png_dims = probeDimensions(png, "image/png").?;
    try testing.expectEqual(@as(u32, 16), png_dims.width);
    try testing.expectEqual(@as(u32, 8), png_dims.height);

    const gif = "GIF89a\x04\x00\x03\x00";
    try testing.expectEqualStrings("image/gif", detect(gif).?);
    const gif_dims = probeDimensions(gif, "image/gif").?;
    try testing.expectEqual(@as(u32, 4), gif_dims.width);
    try testing.expectEqual(@as(u32, 3), gif_dims.height);

    const jpeg = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x06\x00\x0c\x01\x01\x11\x00\xff\xd9";
    try testing.expectEqualStrings("image/jpeg", detect(jpeg).?);
    const jpg_dims = probeDimensions(jpeg, "image/jpeg").?;
    try testing.expectEqual(@as(u32, 12), jpg_dims.width);
    try testing.expectEqual(@as(u32, 6), jpg_dims.height);

    const webp = "RIFF\x1a\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\x09\x00\x00\x04\x00\x00";
    try testing.expectEqualStrings("image/webp", detect(webp).?);
    const webp_dims = probeDimensions(webp, "image/webp").?;
    try testing.expectEqual(@as(u32, 10), webp_dims.width);
    try testing.expectEqual(@as(u32, 5), webp_dims.height);

    // 25-byte minimal VP8L lossless WebP (width=4, height=3: bits = (3-1)<<14 | (4-1) = 0x8003).
    const vp8l = "RIFF\x11\x00\x00\x00WEBPVP8L\x05\x00\x00\x00\x2f\x03\x80\x00\x00";
    const vp8l_dims = probeDimensions(vp8l, "image/webp").?;
    try testing.expectEqual(@as(u32, 4), vp8l_dims.width);
    try testing.expectEqual(@as(u32, 3), vp8l_dims.height);

    try testing.expect(detect("not an image") == null);
    try testing.expect(detect("<svg></svg>") == null);
    try testing.expect(isExtension(".PNG") and isExtension(".jpeg") and isExtension(".webp") and !isExtension(".svg") and !isExtension(".pdf"));
}

test "image: base64 validation and size limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const img = (try fromBase64(a, "iVBORw\r\n0KGgo")).ok;
    try testing.expectEqualStrings("image/png", img.media_type);
    try testing.expectEqualStrings("iVBORw0KGgo=", img.base64);

    const jpeg = (try fromBase64(a, "_9j_4A")).ok;
    try testing.expectEqualStrings("image/jpeg", jpeg.media_type);
    try testing.expectEqualStrings("/9j/4A==", jpeg.base64);

    try testing.expect((try fromBase64(a, "")) == .invalid_base64);
    try testing.expect((try fromBase64(a, "data:image/png;base64,iVBORw0KGgo=")) == .invalid_base64);
    try testing.expect((try fromBase64(a, "aGVsbG8=")) == .not_an_image);

    // Exact boundary: max_raw_bytes - 1, max_raw_bytes, and max_raw_bytes + 1.
    const buf = try a.alloc(u8, max_raw_bytes + 1);
    @memset(buf, 0);
    @memcpy(buf[0..8], "\x89PNG\r\n\x1a\n");

    const below = (try fromBytes(a, buf[0 .. max_raw_bytes - 1])).ok;
    try testing.expectEqual(max_raw_bytes - 1, below.bytes);
    try testing.expectEqual(@as(usize, 5 << 20), below.base64.len);
    try testing.expectEqual(max_raw_bytes - 1, (try fromBase64(a, below.base64)).ok.bytes);

    const exact = (try fromBytes(a, buf[0..max_raw_bytes])).ok;
    try testing.expectEqual(max_raw_bytes, exact.bytes);
    try testing.expectEqual(@as(usize, 5 << 20), exact.base64.len);
    try testing.expectEqual(max_raw_bytes, (try fromBase64(a, exact.base64)).ok.bytes);

    const over = try fromBytes(a, buf);
    try testing.expectEqual(@as(u64, max_raw_bytes + 1), over.too_large);
    const over_b64 = try encodeBase64(a, buf);
    try testing.expect(over_b64.len > (5 << 20));
    try testing.expectEqual(@as(u64, max_raw_bytes + 1), (try fromBase64(a, over_b64)).too_large);

    // Oversized base64 fast path still distinguishes non-images and invalid base64.
    @memset(buf[0..8], 'x');
    const over_non_img = try encodeBase64(a, buf);
    try testing.expect((try fromBase64(a, over_non_img)) == .not_an_image);
    const bad_over = try std.fmt.allocPrint(a, "{s}!", .{over_b64});
    try testing.expect((try fromBase64(a, bad_over)) == .invalid_base64);

    const detail = try tooLargeDetail(a, max_raw_bytes + 1);
    try testing.expect(std.mem.find(u8, detail, "3,932,161 bytes") != null);
    try testing.expect(std.mem.find(u8, detail, "3,932,160 raw bytes") != null);
    try testing.expect(std.mem.find(u8, detail, "5 MiB base64") != null);
    try testing.expect(std.mem.find(u8, detail, "sips -Z 2000") != null);
    try testing.expect(std.mem.find(u8, detail, "ImageMagick") != null);
}

test "image: readFile checks magic bytes, type and size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    // JPEG bytes inside a .png file report image/jpeg.
    const jpeg = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00\xff\xd9";
    try tmp.dir.writeFile(io, .{ .sub_path = "spoof.png", .data = jpeg });
    const spoof = (try readFile(a, io, try std.fs.path.join(a, &.{ root, "spoof.png" }))).ok;
    try testing.expectEqualStrings("image/jpeg", spoof.media_type);
    try testing.expectEqual(@as(u32, 3), spoof.dimensions.?.width);

    try tmp.dir.writeFile(io, .{ .sub_path = "fake.png", .data = "hello" });
    try testing.expect((try readFile(a, io, try std.fs.path.join(a, &.{ root, "fake.png" }))) == .not_an_image);
    try testing.expect((try readFile(a, io, root)) == .is_directory);
    try testing.expect((try readFile(a, io, try std.fs.path.join(a, &.{ root, "missing.png" }))) == .not_found);

    // Boundary sizes on disk: max_raw_bytes - 1, max_raw_bytes, max_raw_bytes + 1, and oversized non-image.
    const buf = try a.alloc(u8, max_raw_bytes + 1);
    @memset(buf, 0);
    @memcpy(buf[0..8], "\x89PNG\r\n\x1a\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "below.png", .data = buf[0 .. max_raw_bytes - 1] });
    try tmp.dir.writeFile(io, .{ .sub_path = "exact.png", .data = buf[0..max_raw_bytes] });
    try tmp.dir.writeFile(io, .{ .sub_path = "over.png", .data = buf });
    try testing.expectEqual(max_raw_bytes - 1, (try readFile(a, io, try std.fs.path.join(a, &.{ root, "below.png" }))).ok.bytes);
    try testing.expectEqual(max_raw_bytes, (try readFile(a, io, try std.fs.path.join(a, &.{ root, "exact.png" }))).ok.bytes);
    try testing.expectEqual(@as(?u64, max_raw_bytes + 1), (try readFile(a, io, try std.fs.path.join(a, &.{ root, "over.png" }))).too_large);

    @memset(buf[0..8], 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "big_fake.png", .data = buf });
    try testing.expect((try readFile(a, io, try std.fs.path.join(a, &.{ root, "big_fake.png" }))) == .not_an_image);
}
