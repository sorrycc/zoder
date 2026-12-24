//! Image validation, magic-byte detection, header dimension probing, PNG
//! scaling/JPEG conversion (via `image_fit`), oversized animated first-frame
//! extraction (via `still_image`), and base64 encoding shared by Read, `@`,
//! `--attachment`, MCP results, stream-json input, and notebook outputs.

const std = @import("std");
const image_fit = @import("image_fit/image_fit.zig");
const still_image = @import("still_image.zig");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Maximum raw image size sent to providers (3,932,160 = 3.75 MiB), derived
/// from QC's 5 MiB (5,242,880-character) base64 payload limit:
/// `(5 << 20) * 3 / 4` (`API_IMAGE_MAX_BASE64_SIZE` / `IMAGE_TARGET_RAW_SIZE`).
pub const max_raw_bytes: usize = (5 << 20) * 3 / 4;

/// Maximum pixel side before PNG scaling kicks in, matching QC
/// `IMAGE_MAX_WIDTH` / `IMAGE_MAX_HEIGHT`.
pub const max_dimension: u32 = 2000;

/// Maximum raw source image size read into memory for PNG scaling or
/// oversized animated first-frame extraction (64 MiB, matching fx
/// `max_source_image_bytes`). Bounds raw file + IDAT memory while covering
/// high-resolution Retina screenshots and photos.
pub const max_source_bytes: usize = 64 << 20;

comptime {
    std.debug.assert(max_raw_bytes == 3_932_160);
    std.debug.assert(std.base64.standard.Encoder.calcSize(max_raw_bytes) == 5 << 20);
    std.debug.assert(std.base64.standard.Encoder.calcSize(max_raw_bytes + 1) > 5 << 20);
}

pub const Dimensions = struct { width: u32, height: u32 };

pub const ImageDimensions = struct {
    original_width: u32,
    original_height: u32,
    display_width: u32,
    display_height: u32,

    pub fn unchanged(d: Dimensions) ImageDimensions {
        return .{
            .original_width = d.width,
            .original_height = d.height,
            .display_width = d.width,
            .display_height = d.height,
        };
    }

    pub fn wasResized(self: ImageDimensions) bool {
        return self.original_width != self.display_width or self.original_height != self.display_height;
    }
};

pub const Options = struct {
    max_side: u32 = max_dimension,
    max_bytes: usize = max_raw_bytes,
    /// Temporary working allocator for raw file reads, PNG decoding, and JPEG
    /// encoding so intermediate buffers are freed immediately rather than
    /// pinned in a caller's long-lived arena. Defaults to the output allocator.
    scratch: ?Allocator = null,
};

pub const TooLarge = struct {
    size_bytes: ?u64 = null,
    limit_bytes: usize = max_raw_bytes,
    reason: ?[]const u8 = null,
};

pub const Image = struct {
    /// Output format: image/png, image/jpeg, image/gif or image/webp.
    media_type: []const u8,
    /// Canonical standard base64 of the output bytes.
    base64: []const u8,
    /// Output raw byte length (after any scaling/conversion).
    bytes: usize,
    /// Original raw byte length before scaling/conversion (QC `originalSize`).
    original_bytes: usize,
    mtime_ms: i64 = 0,
    dimensions: ?ImageDimensions = null,
};

pub const Validated = union(enum) {
    ok: Image,
    invalid_base64,
    not_an_image,
    /// Recognized image signature whose container or pixel stream is corrupt.
    corrupt: []const u8,
    /// Image exceeds the applicable byte limit and could not be shrunk.
    too_large: TooLarge,
};

pub const ReadResult = union(enum) {
    ok: Image,
    not_found,
    is_directory,
    not_regular,
    access_denied,
    not_directory,
    not_an_image,
    /// Recognized image signature whose container or pixel stream is corrupt.
    corrupt: []const u8,
    /// Image exceeds the applicable byte limit and could not be shrunk.
    too_large: TooLarge,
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

/// Shared explanation for images that exceed a byte limit and could not be
/// shrunk, naming the image's size, the limit, the reason, and how to shrink it.
pub fn tooLargeDetail(a: Allocator, info: TooLarge) Allocator.Error![]const u8 {
    const limit_desc = if (info.limit_bytes == max_raw_bytes)
        "the 3.75 MiB (3,932,160 raw bytes, 5 MiB base64) limit"
    else if (info.limit_bytes == max_source_bytes)
        "the 64.00 MiB (67,108,864 bytes) source read limit"
    else
        try std.fmt.allocPrint(a, "the {s} limit", .{try formatBytes(a, info.limit_bytes)});
    const why = info.reason orelse "only PNG images within 8000x8000 are scaled here";
    if (info.size_bytes) |n| {
        return std.fmt.allocPrint(
            a,
            "size is {s}, exceeding {s} ({s}). " ++ resize_hint,
            .{ try formatBytes(a, n), limit_desc, why },
        );
    }
    return std.fmt.allocPrint(
        a,
        "size exceeds {s} ({s}). " ++ resize_hint,
        .{ limit_desc, why },
    );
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
pub fn decodeBase64(a: Allocator, data: []const u8) Allocator.Error!?[]u8 {
    var text: std.ArrayList(u8) = try .initCapacity(a, data.len);
    defer text.deinit(a);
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
    decoder.decode(out, bare) catch {
        a.free(out);
        return null;
    };
    return out;
}

pub fn encodeBase64(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try a.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}

/// Validates raw image bytes structurally, scales/converts oversized PNGs via
/// `image_fit`, extracts the first frame of oversized animated GIF/WebP/APNG,
/// and encodes the result as canonical base64.
pub fn fromBytes(a: Allocator, bytes: []const u8) Allocator.Error!Validated {
    return fromBytesWithOptions(a, bytes, .{});
}

pub fn fromBytesWithOptions(a: Allocator, bytes: []const u8, opts: Options) Allocator.Error!Validated {
    const scratch = opts.scratch orelse a;
    const kind = detect(bytes) orelse return .not_an_image;
    const max_side: u32 = if (opts.max_side == 0) max_dimension else opts.max_side;
    const max_bytes: usize = if (opts.max_bytes == 0) max_raw_bytes else @min(opts.max_bytes, max_raw_bytes);

    if (std.mem.eql(u8, kind, "image/png")) {
        const res = try validatePng(a, bytes);
        const ok = switch (res) {
            .ok => |v| v,
            .corrupt => |why| return .{ .corrupt = why },
        };
        if (ok.bytes.len > max_source_bytes) {
            return .{ .too_large = .{
                .size_bytes = ok.bytes.len,
                .limit_bytes = max_source_bytes,
                .reason = "PNG exceeds the 64 MiB maximum source size",
            } };
        }
        const within_pixels = ok.dims.width <= max_side and ok.dims.height <= max_side;
        if (within_pixels and ok.bytes.len <= max_bytes) {
            return .{ .ok = .{
                .media_type = "image/png",
                .base64 = try encodeBase64(a, ok.bytes),
                .bytes = ok.bytes.len,
                .original_bytes = ok.bytes.len,
                .dimensions = ImageDimensions.unchanged(ok.dims),
            } };
        }
        // An oversized APNG whose default frame already fits pixel and byte
        // limits becomes a lossless still PNG, matching QC's sharp behavior.
        if (within_pixels and ok.bytes.len > max_bytes) {
            switch (try still_image.pngFirstFrame(scratch, ok.bytes)) {
                .already_still => {},
                .unreadable => return .{ .corrupt = "invalid APNG structure (incomplete default image)" },
                .first_frame => |still_png| {
                    defer scratch.free(still_png);
                    if (still_png.len <= max_bytes) {
                        return .{ .ok = .{
                            .media_type = "image/png",
                            .base64 = try encodeBase64(a, still_png),
                            .bytes = still_png.len,
                            .original_bytes = ok.bytes.len,
                            .dimensions = ImageDimensions.unchanged(ok.dims),
                        } };
                    }
                },
            }
        }
        const fitted = fitPngWithFallback(scratch, ok.bytes, max_side, max_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPng => return .{ .corrupt = "invalid PNG image data (corrupt or truncated pixel stream)" },
            error.UnsupportedPng => {
                if (ok.bytes.len <= max_raw_bytes) {
                    return .{ .ok = .{
                        .media_type = "image/png",
                        .base64 = try encodeBase64(a, ok.bytes),
                        .bytes = ok.bytes.len,
                        .original_bytes = ok.bytes.len,
                        .dimensions = ImageDimensions.unchanged(ok.dims),
                    } };
                }
                const reason = if (ok.interlaced)
                    "interlaced PNGs cannot be scaled here"
                else if (ok.dims.width > image_fit.max_source_side or ok.dims.height > image_fit.max_source_side)
                    try std.fmt.allocPrint(a, "PNG dimensions {d}x{d} exceed the {d}px per-side built-in scaler limit", .{ ok.dims.width, ok.dims.height, image_fit.max_source_side })
                else
                    try std.fmt.allocPrint(a, "PNG dimensions {d}x{d} exceed the 8000x8000 pixel built-in scaler limit", .{ ok.dims.width, ok.dims.height });
                return .{ .too_large = .{
                    .size_bytes = ok.bytes.len,
                    .limit_bytes = max_raw_bytes,
                    .reason = reason,
                } };
            },
            error.CannotFit => {
                if (ok.bytes.len <= max_raw_bytes) {
                    return .{ .ok = .{
                        .media_type = "image/png",
                        .base64 = try encodeBase64(a, ok.bytes),
                        .bytes = ok.bytes.len,
                        .original_bytes = ok.bytes.len,
                        .dimensions = ImageDimensions.unchanged(ok.dims),
                    } };
                }
                return .{ .too_large = .{
                    .size_bytes = ok.bytes.len,
                    .limit_bytes = max_bytes,
                    .reason = "PNG could not be compressed within the byte limit",
                } };
            },
        };
        defer scratch.free(fitted.jpeg);
        return .{ .ok = .{
            .media_type = "image/jpeg",
            .base64 = try encodeBase64(a, fitted.jpeg),
            .bytes = fitted.jpeg.len,
            .original_bytes = ok.bytes.len,
            .dimensions = .{
                .original_width = ok.dims.width,
                .original_height = ok.dims.height,
                .display_width = fitted.width,
                .display_height = fitted.height,
            },
        } };
    }

    if (std.mem.eql(u8, kind, "image/jpeg")) {
        if (bytes.len > max_raw_bytes) {
            return .{ .too_large = .{
                .size_bytes = bytes.len,
                .limit_bytes = max_raw_bytes,
                .reason = "JPEG images cannot be scaled here",
            } };
        }
        const ok = switch (validateJpeg(bytes)) {
            .ok => |v| v,
            .corrupt => |why| return .{ .corrupt = why },
        };
        return .{ .ok = .{
            .media_type = kind,
            .base64 = try encodeBase64(a, ok.bytes),
            .bytes = ok.bytes.len,
            .original_bytes = ok.bytes.len,
            .dimensions = ImageDimensions.unchanged(ok.dims),
        } };
    }

    if (std.mem.eql(u8, kind, "image/gif") or std.mem.eql(u8, kind, "image/webp")) {
        const is_gif = std.mem.eql(u8, kind, "image/gif");
        if (bytes.len > max_raw_bytes) {
            if (bytes.len > max_source_bytes) {
                return .{ .too_large = .{
                    .size_bytes = bytes.len,
                    .limit_bytes = max_source_bytes,
                    .reason = if (is_gif) "GIF exceeds the 64 MiB maximum source size" else "WebP exceeds the 64 MiB maximum source size",
                } };
            }
            // Oversized animated GIF/WebP: extract the first frame (matching
            // QC's sharp behavior without `{ animated: true }`). Small animated
            // images stay untouched below, also matching QC.
            const still = if (is_gif) try still_image.gifFirstFrame(scratch, bytes) else try still_image.webpFirstFrame(scratch, bytes);
            switch (still) {
                .first_frame => |frame| {
                    defer scratch.free(frame);
                    if (frame.len <= max_raw_bytes) {
                        const res = if (is_gif) validateGif(frame) else validateWebp(frame);
                        const ok = switch (res) {
                            .ok => |v| v,
                            .corrupt => |why| return .{ .corrupt = why },
                        };
                        return .{ .ok = .{
                            .media_type = kind,
                            .base64 = try encodeBase64(a, ok.bytes),
                            .bytes = ok.bytes.len,
                            .original_bytes = bytes.len,
                            .dimensions = ImageDimensions.unchanged(ok.dims),
                        } };
                    }
                },
                .unreadable => return .{ .corrupt = if (is_gif) "incomplete animated GIF image (unreadable first frame)" else "incomplete animated WebP image (unreadable first frame)" },
                .already_still => {},
            }
            return .{ .too_large = .{
                .size_bytes = bytes.len,
                .limit_bytes = max_raw_bytes,
                .reason = if (is_gif) "GIF images cannot be scaled here" else "WebP images cannot be scaled here",
            } };
        }
        const res = if (is_gif) validateGif(bytes) else validateWebp(bytes);
        const ok = switch (res) {
            .ok => |v| v,
            .corrupt => |why| return .{ .corrupt = why },
        };
        return .{ .ok = .{
            .media_type = kind,
            .base64 = try encodeBase64(a, ok.bytes),
            .bytes = ok.bytes.len,
            .original_bytes = ok.bytes.len,
            .dimensions = ImageDimensions.unchanged(ok.dims),
        } };
    }

    return .not_an_image;
}

/// Fits `png` within `max_side` and `max_bytes`; if a tight custom budget
/// (such as a very small MCP token cap) returns `CannotFit`, falls back once
/// to media-limit fitting (`max_raw_bytes`) like QC `processImageBufferWithTokenBudget`.
fn fitPngWithFallback(scratch: Allocator, png: []const u8, max_side: u32, max_bytes: usize) image_fit.Error!image_fit.Fitted {
    return image_fit.fitPng(scratch, png, .{
        .max_side = max_side,
        .max_bytes = max_bytes,
    }) catch |err| switch (err) {
        error.CannotFit => if (max_bytes < max_raw_bytes)
            image_fit.fitPng(scratch, png, .{ .max_side = max_side, .max_bytes = max_raw_bytes })
        else
            error.CannotFit,
        else => err,
    };
}

const ContainerResult = union(enum) {
    ok: struct { bytes: []const u8, dims: Dimensions, interlaced: bool = false },
    corrupt: []const u8,
};

fn validPngIhdr(meta: *const [5]u8) bool {
    const bit_depth = meta[0];
    const color_type = meta[1];
    const compression = meta[2];
    const filter = meta[3];
    const interlace = meta[4];
    if (compression != 0 or filter != 0 or interlace > 1) return false;
    return switch (color_type) {
        0 => bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8 or bit_depth == 16,
        2, 4, 6 => bit_depth == 8 or bit_depth == 16,
        3 => bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8,
        else => false,
    };
}

/// Validates PNG chunks, CRC-32, IHDR, IDAT, and IEND like QC
/// `pngValidation.ts`, trimming any trailing bytes after IEND.
fn validatePng(a: Allocator, bytes: []const u8) Allocator.Error!ContainerResult {
    var offset: usize = 8;
    var has_ihdr = false;
    var has_idat = false;
    var idat_bytes: u64 = 0;
    var interlaced = false;
    var dims: Dimensions = .{ .width = 0, .height = 0 };
    while (offset + 12 <= bytes.len) {
        const len: u64 = std.mem.readInt(u32, bytes[offset..][0..4], .big);
        const chunk_type = bytes[offset + 4 .. offset + 8];
        for (chunk_type) |ch| if (!std.ascii.isAlphabetic(ch)) {
            return .{ .corrupt = "invalid PNG structure (invalid chunk type)" };
        };
        const end_u64 = @as(u64, offset) + len + 12;
        if (len > 0x7fff_ffff or end_u64 > bytes.len) {
            return .{ .corrupt = try std.fmt.allocPrint(a, "invalid PNG structure (incomplete {s} chunk)", .{chunk_type}) };
        }
        const end: usize = @intCast(end_u64);
        if (!has_ihdr and !std.mem.eql(u8, chunk_type, "IHDR")) {
            return .{ .corrupt = "invalid PNG structure (missing initial IHDR chunk)" };
        }
        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            if (has_ihdr or len != 13) return .{ .corrupt = "invalid PNG structure (invalid IHDR chunk)" };
            const ihdr = bytes[offset + 8 .. offset + 21];
            const w = std.mem.readInt(u32, ihdr[0..4], .big);
            const h = std.mem.readInt(u32, ihdr[4..8], .big);
            if (w == 0 or h == 0 or w > 0x7fff_ffff or h > 0x7fff_ffff or !validPngIhdr(ihdr[8..13])) {
                return .{ .corrupt = "invalid PNG structure (invalid IHDR chunk)" };
            }
            dims = .{ .width = w, .height = h };
            interlaced = ihdr[12] == 1;
            has_ihdr = true;
        }
        const expected_crc = std.mem.readInt(u32, bytes[end - 4 ..][0..4], .big);
        const actual_crc = std.hash.Crc32.hash(bytes[offset + 4 .. end - 4]);
        if (actual_crc != expected_crc) {
            return .{ .corrupt = try std.fmt.allocPrint(a, "invalid PNG structure (CRC mismatch in {s} chunk)", .{chunk_type}) };
        }
        if (std.mem.eql(u8, chunk_type, "IDAT")) {
            has_idat = true;
            idat_bytes += len;
        }
        if (std.mem.eql(u8, chunk_type, "IEND")) {
            if (len != 0) return .{ .corrupt = "invalid PNG structure (invalid IEND chunk)" };
            if (!has_idat or idat_bytes == 0) return .{ .corrupt = "invalid PNG structure (missing IDAT chunk)" };
            return .{ .ok = .{ .bytes = bytes[0..end], .dims = dims, .interlaced = interlaced } };
        }
        offset = end;
    }
    return .{ .corrupt = if (has_ihdr) "invalid PNG structure (missing IEND chunk)" else "invalid PNG structure (missing initial IHDR chunk)" };
}

/// Validates JPEG marker segments, SOF dimensions, SOS scan(s) with byte
/// stuffing, and EOI terminator. Allows valid trailing data after EOI (such as
/// phone Motion Photo / MPF metadata or zero padding).
fn validateJpeg(bytes: []const u8) ContainerResult {
    var i: usize = 2;
    var dims: ?Dimensions = null;
    var has_sos = false;
    while (i < bytes.len) {
        if (bytes[i] != 0xff) return .{ .corrupt = "invalid JPEG structure (expected marker)" };
        while (i < bytes.len and bytes[i] == 0xff) i += 1;
        if (i >= bytes.len) return .{ .corrupt = "incomplete JPEG image (truncated marker)" };
        var marker = bytes[i];
        i += 1;
        while (true) {
            if (marker == 0x00 or marker == 0xd8) {
                return .{ .corrupt = "invalid JPEG structure (unexpected marker)" };
            }
            if (marker == 0xd9) {
                const d = dims orelse return .{ .corrupt = "invalid JPEG structure (missing SOF header)" };
                if (!has_sos) return .{ .corrupt = "invalid JPEG structure (missing SOS scan data)" };
                return .{ .ok = .{ .bytes = bytes, .dims = d } };
            }
            if (marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) break;
            if (i + 2 > bytes.len) return .{ .corrupt = "incomplete JPEG image (truncated segment length)" };
            const seg_len = std.mem.readInt(u16, bytes[i..][0..2], .big);
            if (seg_len < 2 or @as(u64, i) + seg_len > bytes.len) {
                return .{ .corrupt = "incomplete JPEG image (truncated segment)" };
            }
            const is_sof = (marker >= 0xc0 and marker <= 0xc3) or
                (marker >= 0xc5 and marker <= 0xc7) or
                (marker >= 0xc9 and marker <= 0xcb) or
                (marker >= 0xcd and marker <= 0xcf);
            if (is_sof) {
                if (seg_len < 8) return .{ .corrupt = "invalid JPEG structure (invalid SOF segment)" };
                const precision = bytes[i + 2];
                const h = std.mem.readInt(u16, bytes[i + 3 ..][0..2], .big);
                const w = std.mem.readInt(u16, bytes[i + 5 ..][0..2], .big);
                const components = bytes[i + 7];
                if (w == 0 or h == 0 or precision == 0 or components == 0 or seg_len < 8 + @as(u16, components) * 3) {
                    return .{ .corrupt = "invalid JPEG structure (invalid SOF dimensions)" };
                }
                if (dims == null) dims = .{ .width = w, .height = h };
            } else if (marker == 0xda) {
                if (seg_len < 6) return .{ .corrupt = "invalid JPEG structure (invalid SOS segment)" };
                const ns = bytes[i + 2];
                if (ns == 0 or seg_len != 6 + @as(u16, ns) * 2) {
                    return .{ .corrupt = "invalid JPEG structure (invalid SOS segment)" };
                }
                has_sos = true;
                i += seg_len;
                const scan_start = i;
                var next_marker: ?u8 = null;
                while (i < bytes.len) {
                    const ff = std.mem.findScalarPos(u8, bytes, i, 0xff) orelse break;
                    i = ff;
                    while (i < bytes.len and bytes[i] == 0xff) i += 1;
                    if (i >= bytes.len) break;
                    const b = bytes[i];
                    i += 1;
                    if (b == 0x00 or (b >= 0xd0 and b <= 0xd7)) continue;
                    if (ff == scan_start) return .{ .corrupt = "invalid JPEG structure (empty SOS scan data)" };
                    next_marker = b;
                    break;
                }
                marker = next_marker orelse return .{ .corrupt = "incomplete JPEG image (missing EOI marker)" };
                continue;
            }
            i += seg_len;
            break;
        }
    }
    return .{ .corrupt = "incomplete JPEG image (missing EOI marker)" };
}

fn skipGifSubBlocks(bytes: []const u8, i: *usize) bool {
    while (true) {
        if (i.* >= bytes.len) return false;
        const size = bytes[i.*];
        i.* += 1;
        if (size == 0) return true;
        if (i.* + size > bytes.len) return false;
        i.* += size;
    }
}

/// Validates GIF87a/GIF89a header, Logical Screen Descriptor, color tables,
/// image/extension blocks, and trailer (0x3B). Allows trailing bytes after 0x3B.
fn validateGif(bytes: []const u8) ContainerResult {
    if (bytes.len < 13) return .{ .corrupt = "incomplete GIF image (truncated header)" };
    const w = std.mem.readInt(u16, bytes[6..8], .little);
    const h = std.mem.readInt(u16, bytes[8..10], .little);
    if (w == 0 or h == 0) return .{ .corrupt = "invalid GIF structure (zero dimensions)" };
    const packed_lsd = bytes[10];
    var i: usize = 13;
    if ((packed_lsd & 0x80) != 0) {
        const gct_bytes: usize = @as(usize, 3) * (@as(usize, 1) << @as(u4, @intCast((packed_lsd & 0x07) + 1)));
        if (i + gct_bytes > bytes.len) return .{ .corrupt = "incomplete GIF image (truncated global color table)" };
        i += gct_bytes;
    }
    var has_image = false;
    while (i < bytes.len) {
        const intro = bytes[i];
        i += 1;
        switch (intro) {
            0x3b => {
                if (!has_image) return .{ .corrupt = "invalid GIF structure (missing image block)" };
                return .{ .ok = .{ .bytes = bytes, .dims = .{ .width = w, .height = h } } };
            },
            0x2c => {
                if (i + 9 > bytes.len) return .{ .corrupt = "incomplete GIF image (truncated image descriptor)" };
                const img_w = std.mem.readInt(u16, bytes[i + 4 ..][0..2], .little);
                const img_h = std.mem.readInt(u16, bytes[i + 6 ..][0..2], .little);
                const packed_img = bytes[i + 8];
                if (img_w == 0 or img_h == 0) return .{ .corrupt = "invalid GIF structure (zero frame dimensions)" };
                i += 9;
                if ((packed_img & 0x80) != 0) {
                    const lct_bytes: usize = @as(usize, 3) * (@as(usize, 1) << @as(u4, @intCast((packed_img & 0x07) + 1)));
                    if (i + lct_bytes > bytes.len) return .{ .corrupt = "incomplete GIF image (truncated local color table)" };
                    i += lct_bytes;
                }
                if (i >= bytes.len) return .{ .corrupt = "incomplete GIF image (missing LZW data)" };
                const min_code = bytes[i];
                if (min_code < 2 or min_code > 12) return .{ .corrupt = "invalid GIF structure (invalid LZW code size)" };
                i += 1;
                if (!skipGifSubBlocks(bytes, &i)) return .{ .corrupt = "incomplete GIF image (truncated image data)" };
                has_image = true;
            },
            0x21 => {
                if (i >= bytes.len) return .{ .corrupt = "incomplete GIF image (truncated extension)" };
                i += 1;
                if (!skipGifSubBlocks(bytes, &i)) return .{ .corrupt = "incomplete GIF image (truncated extension data)" };
            },
            else => return .{ .corrupt = "invalid GIF structure (unexpected block)" },
        }
    }
    return .{ .corrupt = "incomplete GIF image (missing trailer)" };
}

fn validateVp8Payload(data: []const u8) ?Dimensions {
    if (data.len < 10 or (data[0] & 1) != 0 or data[3] != 0x9d or data[4] != 0x01 or data[5] != 0x2a) return null;
    const part0: u32 = (@as(u32, data[0]) >> 5) | (@as(u32, data[1]) << 3) | (@as(u32, data[2]) << 11);
    if (@as(u64, 10) + part0 > data.len) return null;
    const w = std.mem.readInt(u16, data[6..8], .little) & 0x3fff;
    const h = std.mem.readInt(u16, data[8..10], .little) & 0x3fff;
    return if (w > 0 and h > 0) .{ .width = w, .height = h } else null;
}

fn validateVp8lPayload(data: []const u8) ?Dimensions {
    if (data.len < 5 or data[0] != 0x2f) return null;
    const bits = std.mem.readInt(u32, data[1..5], .little);
    const w = 1 + (bits & 0x3fff);
    const h = 1 + ((bits >> 14) & 0x3fff);
    return if (w > 0 and h > 0) .{ .width = w, .height = h } else null;
}

fn validateAnmfPayload(data: []const u8) bool {
    // ANMF has a 16-byte frame header followed by sub-chunks (ALPH/VP8 /VP8L).
    if (data.len < 16 + 8) return false;
    var off: usize = 16;
    var has_frame = false;
    while (off < data.len) {
        if (off + 8 > data.len) return false;
        const fourcc = data[off .. off + 4];
        const sz: u64 = std.mem.readInt(u32, data[off + 4 ..][0..4], .little);
        const end_u64 = @as(u64, off + 8) + sz;
        if (end_u64 > data.len) return false;
        const end: usize = @intCast(end_u64);
        const sub = data[off + 8 .. end];
        if (std.mem.eql(u8, fourcc, "VP8 ")) {
            if (validateVp8Payload(sub) == null) return false;
            has_frame = true;
        } else if (std.mem.eql(u8, fourcc, "VP8L")) {
            if (validateVp8lPayload(sub) == null) return false;
            has_frame = true;
        }
        off = @min(data.len, end + @as(usize, @intCast(sz & 1)));
    }
    return has_frame;
}

/// Validates RIFF/WebP container length, chunk framing, VP8/VP8L/VP8X headers,
/// and non-zero dimensions. Allows trailing bytes after the RIFF payload.
fn validateWebp(bytes: []const u8) ContainerResult {
    if (bytes.len < 20) return .{ .corrupt = "incomplete WebP image (truncated header)" };
    const riff_size: u64 = std.mem.readInt(u32, bytes[4..8], .little);
    if (riff_size < 12) return .{ .corrupt = "invalid WebP structure (invalid RIFF size)" };
    const container_end_u64 = riff_size + 8;
    if (container_end_u64 > bytes.len) return .{ .corrupt = "incomplete WebP image (truncated RIFF container)" };
    const container_end: usize = @intCast(container_end_u64);

    var offset: usize = 12;
    var first = true;
    var need_bitstream = false;
    var has_bitstream = false;
    var dims: Dimensions = .{ .width = 0, .height = 0 };

    while (offset < container_end) {
        if (offset + 8 > container_end) return .{ .corrupt = "incomplete WebP image (truncated chunk header)" };
        const fourcc = bytes[offset .. offset + 4];
        const chunk_size: u64 = std.mem.readInt(u32, bytes[offset + 4 ..][0..4], .little);
        const data_start = offset + 8;
        const data_end_u64 = @as(u64, data_start) + chunk_size;
        if (data_end_u64 > container_end) return .{ .corrupt = "incomplete WebP image (truncated chunk payload)" };
        const data_end: usize = @intCast(data_end_u64);
        const data = bytes[data_start..data_end];

        if (first) {
            first = false;
            if (std.mem.eql(u8, fourcc, "VP8 ")) {
                dims = validateVp8Payload(data) orelse return .{ .corrupt = "invalid WebP structure (invalid VP8 frame header)" };
                has_bitstream = true;
            } else if (std.mem.eql(u8, fourcc, "VP8L")) {
                dims = validateVp8lPayload(data) orelse return .{ .corrupt = "invalid WebP structure (invalid VP8L header)" };
                has_bitstream = true;
            } else if (std.mem.eql(u8, fourcc, "VP8X")) {
                if (data.len != 10) return .{ .corrupt = "invalid WebP structure (invalid VP8X chunk)" };
                dims = .{
                    .width = 1 + (@as(u32, data[4]) | (@as(u32, data[5]) << 8) | (@as(u32, data[6]) << 16)),
                    .height = 1 + (@as(u32, data[7]) | (@as(u32, data[8]) << 8) | (@as(u32, data[9]) << 16)),
                };
                need_bitstream = true;
            } else {
                return .{ .corrupt = "invalid WebP structure (unexpected first chunk)" };
            }
            if (dims.width == 0 or dims.height == 0) {
                return .{ .corrupt = "invalid WebP structure (zero dimensions)" };
            }
        } else if (std.mem.eql(u8, fourcc, "VP8 ")) {
            if (validateVp8Payload(data) == null) return .{ .corrupt = "invalid WebP structure (invalid VP8 frame header)" };
            has_bitstream = true;
        } else if (std.mem.eql(u8, fourcc, "VP8L")) {
            if (validateVp8lPayload(data) == null) return .{ .corrupt = "invalid WebP structure (invalid VP8L header)" };
            has_bitstream = true;
        } else if (std.mem.eql(u8, fourcc, "ANMF")) {
            if (!validateAnmfPayload(data)) return .{ .corrupt = "invalid WebP structure (invalid ANMF frame)" };
            has_bitstream = true;
        }

        const pad: usize = @intCast(chunk_size & 1);
        offset = @min(container_end, data_end + pad);
    }

    if (first or (need_bitstream and !has_bitstream)) {
        return .{ .corrupt = "invalid WebP structure (missing image bitstream)" };
    }
    return .{ .ok = .{ .bytes = bytes, .dims = dims } };
}

/// Inspects `data` in O(1) memory to validate base64 syntax and reject
/// non-shrinkable or > `max_source_bytes` payloads before allocating a full
/// decoded buffer.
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
    const kind = detect(&head_raw) orelse return .not_an_image;
    if (std.mem.eql(u8, kind, "image/jpeg")) {
        return .{ .too_large = .{
            .size_bytes = decoded_len,
            .limit_bytes = max_raw_bytes,
            .reason = "JPEG images cannot be scaled here",
        } };
    }
    if (decoded_len > max_source_bytes) {
        return .{ .too_large = .{
            .size_bytes = decoded_len,
            .limit_bytes = max_source_bytes,
            .reason = "exceeds the 64 MiB maximum source size",
        } };
    }
    // PNG, GIF, and WebP within max_source_bytes proceed to decoding so PNGs
    // can be fitted and oversized animated GIF/WebP can yield their first frame.
    return null;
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

/// Decodes, validates, and (when needed) shrinks a base64 image payload.
pub fn fromBase64(a: Allocator, data: []const u8) Allocator.Error!Validated {
    return fromBase64WithOptions(a, data, .{});
}

pub fn fromBase64WithOptions(a: Allocator, data: []const u8, opts: Options) Allocator.Error!Validated {
    if (inspectOversizedBase64(data)) |early| return early;
    const scratch = opts.scratch orelse a;
    const bytes = try decodeBase64(scratch, data) orelse return .invalid_base64;
    defer scratch.free(bytes);
    if (bytes.len == 0) return .invalid_base64;
    return fromBytesWithOptions(a, bytes, opts);
}

/// Reads, validates, and (when needed) shrinks an image file without blocking
/// on pipes or devices and without writing to the user's file.
pub fn readFile(a: Allocator, io: Io, path: []const u8) Allocator.Error!ReadResult {
    return readFileWithOptions(a, io, path, .{});
}

fn readAllFromFile(alloc: Allocator, io: Io, file: Io.File, prefix: []const u8, limit: usize) error{ OutOfMemory, StreamTooLong, ReadFailed }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, prefix);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |e| switch (e) {
            error.EndOfStream => return out.toOwnedSlice(alloc),
            else => return error.ReadFailed,
        };
        if (n == 0) return out.toOwnedSlice(alloc);
        if (out.items.len + n > limit) return error.StreamTooLong;
        try out.appendSlice(alloc, buf[0..n]);
    }
}

pub fn readFileWithOptions(a: Allocator, io: Io, path: []const u8, opts: Options) Allocator.Error!ReadResult {
    const scratch = opts.scratch orelse a;
    // Check file kind before openFile so FIFOs and devices do not block on open.
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch |e| return openError(e);
    switch (st.kind) {
        .file => {},
        .directory => return .is_directory,
        else => return .not_regular,
    }
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |e| return openError(e);
    defer file.close(io);
    const fst = file.stat(io) catch |e| return openError(e);
    switch (fst.kind) {
        .file => {},
        .directory => return .is_directory,
        else => return .not_regular,
    }
    var head_buf: [12]u8 = undefined;
    const head = readHeader(io, file, &head_buf) catch |e| return openError(e);
    const kind = detect(head) orelse return .not_an_image;
    if (fst.size > max_raw_bytes) {
        if (std.mem.eql(u8, kind, "image/jpeg")) {
            return .{ .too_large = .{
                .size_bytes = fst.size,
                .limit_bytes = max_raw_bytes,
                .reason = "JPEG images cannot be scaled here",
            } };
        }
        if (fst.size > max_source_bytes) {
            return .{ .too_large = .{
                .size_bytes = fst.size,
                .limit_bytes = max_source_bytes,
                .reason = "exceeds the 64 MiB maximum source size",
            } };
        }
    }
    const read_limit = if (std.mem.eql(u8, kind, "image/jpeg")) max_raw_bytes else max_source_bytes;
    const raw = readAllFromFile(scratch, io, file, head, read_limit) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => blk: {
            const latest = file.stat(io) catch fst;
            if (std.mem.eql(u8, kind, "image/jpeg")) {
                break :blk .{ .too_large = .{
                    .size_bytes = if (latest.size > max_raw_bytes) latest.size else null,
                    .limit_bytes = max_raw_bytes,
                    .reason = "JPEG images cannot be scaled here",
                } };
            }
            break :blk .{ .too_large = .{
                .size_bytes = if (latest.size > max_source_bytes) latest.size else null,
                .limit_bytes = max_source_bytes,
                .reason = "exceeds the 64 MiB maximum source size",
            } };
        },
        error.ReadFailed => .failed,
    };
    defer scratch.free(raw);
    var img = switch (try fromBytesWithOptions(a, raw, opts)) {
        .ok => |v| v,
        .too_large => |info| return .{ .too_large = info },
        .corrupt => |why| return .{ .corrupt = why },
        .not_an_image, .invalid_base64 => return .not_an_image,
    };
    img.mtime_ms = fst.mtime.toMilliseconds();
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

pub fn dimensionsJson(a: Allocator, d: ImageDimensions) Allocator.Error!json.Value {
    return json.object(a, .{
        .originalWidth = d.original_width,
        .originalHeight = d.original_height,
        .displayWidth = d.display_width,
        .displayHeight = d.display_height,
    });
}

/// Exact match of QC `createImageMetadataText` in
/// `packages/core/src/utils/imageReader.ts`.
pub fn createImageMetadataText(a: Allocator, d: ImageDimensions, source_path: ?[]const u8) Allocator.Error!?[]const u8 {
    if (d.original_width == 0 or d.original_height == 0 or d.display_width == 0 or d.display_height == 0) {
        if (source_path) |p| return try std.fmt.allocPrint(a, "[Image source: {s}]", .{p});
        return null;
    }
    const resized = d.wasResized();
    if (!resized and source_path == null) return null;
    if (source_path) |p| {
        if (!resized) return try std.fmt.allocPrint(a, "[Image: source: {s}]", .{p});
        const hundredths = scaleHundredths(d.original_width, d.display_width);
        return try std.fmt.allocPrint(
            a,
            "[Image: source: {s}, original {d}x{d}, displayed at {d}x{d}. Multiply coordinates by {d}.{d:0>2} to map to original image.]",
            .{ p, d.original_width, d.original_height, d.display_width, d.display_height, hundredths / 100, hundredths % 100 },
        );
    }
    const hundredths = scaleHundredths(d.original_width, d.display_width);
    return try std.fmt.allocPrint(
        a,
        "[Image: original {d}x{d}, displayed at {d}x{d}. Multiply coordinates by {d}.{d:0>2} to map to original image.]",
        .{ d.original_width, d.original_height, d.display_width, d.display_height, hundredths / 100, hundredths % 100 },
    );
}

fn scaleHundredths(original_width: u32, display_width: u32) u64 {
    const ratio = @as(f64, @floatFromInt(original_width)) / @as(f64, @floatFromInt(display_width));
    return @intFromFloat(@floor(ratio * 100.0 + 0.5));
}

/// Test helper: builds a valid CRC-checked 16x16 PNG padded to exact `size`
/// bytes via a `tEXt` chunk (minimum size: 101 bytes).
pub fn makeSizedTestPng(a: Allocator, size: usize) Allocator.Error![]u8 {
    const base_b64 = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAGUlEQVR42mP4z8CAFeEQ/s8wqmFUw/DVAACR6v8BNLV1nQAAAABJRU5ErkJggg==";
    const base = (try decodeBase64(a, base_b64)).?;
    if (size <= base.len) return base;
    std.debug.assert(size >= base.len + 14);
    const pad = size - base.len - 14;
    const body = try a.alloc(u8, 6 + pad);
    @memcpy(body[0..4], "tEXt");
    body[4] = 'k';
    body[5] = 0;
    @memset(body[6..], 'A');
    const out = try a.alloc(u8, size);
    const pre = base.len - 12;
    @memcpy(out[0..pre], base[0..pre]);
    std.mem.writeInt(u32, out[pre..][0..4], @intCast(body.len - 4), .big);
    @memcpy(out[pre + 4 ..][0..body.len], body);
    std.mem.writeInt(u32, out[pre + 4 + body.len ..][0..4], std.hash.Crc32.hash(body), .big);
    @memcpy(out[pre + 8 + body.len ..][0..12], base[pre..]);
    return out;
}

/// Test helper: builds a valid 11x11 JPEG padded to exact `size` bytes via
/// `COM` (0xFF 0xFE) comment segments inserted right after SOI.
pub fn makeSizedTestJpeg(a: Allocator, size: usize) Allocator.Error![]u8 {
    const base = (try decodeBase64(a, test_jpeg_b64)).?;
    if (size <= base.len) return base;
    var extra = size - base.len;
    std.debug.assert(extra >= 4);
    var out: std.ArrayList(u8) = try .initCapacity(a, size);
    out.appendSliceAssumeCapacity(base[0..2]); // SOI
    while (extra > 0) {
        // Each COM segment is 2-byte marker + 2-byte length + payload (total 4..65537).
        var seg_total: usize = @min(extra, 65537);
        // Avoid leaving a 1..3-byte remainder that cannot form a COM segment.
        if (extra > seg_total and extra - seg_total < 4) seg_total = extra - 4;
        const seg_len: u16 = @intCast(seg_total - 2);
        out.appendSliceAssumeCapacity(&.{ 0xff, 0xfe, @intCast(seg_len >> 8), @intCast(seg_len & 0xff) });
        const payload_len = seg_total - 4;
        const start = out.items.len;
        out.items.len += payload_len;
        @memset(out.items[start..], 'A');
        extra -= seg_total;
    }
    out.appendSliceAssumeCapacity(base[2..]);
    std.debug.assert(out.items.len == size);
    return out.items;
}

/// Test helper: builds a valid solid-color 8-bit RGB PNG of `width` x `height`.
pub fn makeSolidTestPng(a: Allocator, width: u32, height: u32, rgb: [3]u8) Allocator.Error![]u8 {
    const row_len = 1 + @as(usize, width) * 3;
    const scanlines = try a.alloc(u8, row_len * height);
    defer a.free(scanlines);
    for (0..height) |y| {
        const row = scanlines[y * row_len ..][0..row_len];
        row[0] = 0;
        for (0..width) |x| row[1 + x * 3 ..][0..3].* = rgb;
    }
    var idat = try std.Io.Writer.Allocating.initCapacity(a, 1024);
    defer idat.deinit();
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(window);
    const compress = try a.create(std.compress.flate.Compress);
    defer a.destroy(compress);
    compress.* = std.compress.flate.Compress.init(&idat.writer, window, .zlib, .fastest) catch return error.OutOfMemory;
    compress.writer.writeAll(scanlines) catch return error.OutOfMemory;
    compress.finish() catch return error.OutOfMemory;

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = 2;
    @memset(ihdr[10..13], 0);

    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    out.writer.writeAll("\x89PNG\r\n\x1a\n") catch return error.OutOfMemory;
    writeTestPngChunk(&out.writer, "IHDR", &ihdr) catch return error.OutOfMemory;
    writeTestPngChunk(&out.writer, "IDAT", idat.written()) catch return error.OutOfMemory;
    writeTestPngChunk(&out.writer, "IEND", "") catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeTestPngChunk(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(kind);
    try w.writeAll(data);
    try w.writeInt(u32, crc.final(), .big);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

/// Valid 11x11 test fixtures matching QC's `imageReader.noSharpBuild.test.ts`.
pub const test_png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAsAAAALCAYAAACprHcmAAAACXBIWXMAAAPoAAAD6AG1e1JrAAAAFklEQVR4nGO4oyHyn1jMMKpYY2iHBgB1vfzgoM5voQAAAABJRU5ErkJggg==";
pub const test_jpeg_b64 = "/9j/2wBDAAYEBQYFBAYGBQYHBwYIChAKCgkJChQODwwQFxQYGBcUFhYaHSUfGhsjHBYWICwgIyYnKSopGR8tMC0oMCUoKSj/2wBDAQcHBwoIChMKChMoGhYaKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCj/wAARCAALAAsDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAb/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFQEBAQAAAAAAAAAAAAAAAAAABgf/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwCPAEVpf//Z";
pub const test_gif_b64 = "R0lGODlhCwALAIAAAExpcdwoFCH5BAUAAAAALAAAAAALAAsAAAIKjI+py+0Po5yhAAA7";
pub const test_webp_b64 = "UklGRjwAAABXRUJQVlA4IDAAAADQAQCdASoLAAsAAUAmJaACdLoB+AADsAD+7/3D/zBK/INzr/+/aXvtL32l/qEAAAA=";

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

    const vp8l = "RIFF\x11\x00\x00\x00WEBPVP8L\x05\x00\x00\x00\x2f\x03\x80\x00\x00";
    const vp8l_dims = probeDimensions(vp8l, "image/webp").?;
    try testing.expectEqual(@as(u32, 4), vp8l_dims.width);
    try testing.expectEqual(@as(u32, 3), vp8l_dims.height);

    try testing.expect(detect("not an image") == null);
    try testing.expect(detect("<svg></svg>") == null);
    try testing.expect(isExtension(".PNG") and isExtension(".jpeg") and isExtension(".webp") and !isExtension(".svg") and !isExtension(".pdf"));
}

test "image: container validation for PNG, JPEG, GIF, WebP and trailing data" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const png_bytes = (try decodeBase64(a, test_png_b64)).?;
    const jpeg_bytes = (try decodeBase64(a, test_jpeg_b64)).?;
    const gif_bytes = (try decodeBase64(a, test_gif_b64)).?;
    const webp_bytes = (try decodeBase64(a, test_webp_b64)).?;

    for ([_]struct { []const u8, []const u8 }{
        .{ png_bytes, "image/png" },
        .{ jpeg_bytes, "image/jpeg" },
        .{ gif_bytes, "image/gif" },
        .{ webp_bytes, "image/webp" },
    }) |case| {
        const ok = (try fromBytesWithOptions(a, case[0], .{ .scratch = testing.allocator })).ok;
        try testing.expectEqualStrings(case[1], ok.media_type);
        try testing.expectEqual(@as(u32, 11), ok.dimensions.?.original_width);
        try testing.expectEqual(@as(u32, 11), ok.dimensions.?.display_width);
        try testing.expectEqual(@as(u32, 11), ok.dimensions.?.original_height);
        try testing.expectEqual(@as(u32, 11), ok.dimensions.?.display_height);
    }

    // Valid trailing data is accepted; PNG trims trailing bytes like QC.
    const png_trailing = try std.mem.concat(a, u8, &.{ png_bytes, "clipboard footer" });
    const png_trimmed = (try fromBytes(a, png_trailing)).ok;
    try testing.expectEqual(png_bytes.len, png_trimmed.bytes);
    try testing.expectEqualStrings(test_png_b64, png_trimmed.base64);

    // Oversized footer on a valid PNG in memory trims down and passes unchanged.
    const big_footer = try a.alloc(u8, max_raw_bytes + 1);
    @memset(big_footer, 0);
    const png_big_footer = try std.mem.concat(a, u8, &.{ png_bytes, big_footer });
    try testing.expectEqual(png_bytes.len, (try fromBytes(a, png_big_footer)).ok.bytes);

    // Camera/phone trailing bytes after JPEG EOI, GIF trailer, and WebP RIFF container pass.
    const jpeg_trailing = try std.mem.concat(a, u8, &.{ jpeg_bytes, "\x00\x00ftypmp42CAMERA_TRAILER" });
    try testing.expectEqualStrings("image/jpeg", (try fromBytes(a, jpeg_trailing)).ok.media_type);
    const gif_trailing = try std.mem.concat(a, u8, &.{ gif_bytes, "trailing" });
    try testing.expectEqualStrings("image/gif", (try fromBytes(a, gif_trailing)).ok.media_type);
    const webp_trailing = try std.mem.concat(a, u8, &.{ webp_bytes, "trailing" });
    try testing.expectEqualStrings("image/webp", (try fromBytes(a, webp_trailing)).ok.media_type);

    // Valid VP8L and VP8X+VP8L WebP pass; VP8X without any bitstream chunk fails.
    const vp8l = "RIFF\x11\x00\x00\x00WEBPVP8L\x05\x00\x00\x00\x2f\x03\x80\x00\x00";
    try testing.expectEqual(@as(u32, 4), (try fromBytes(a, vp8l)).ok.dimensions.?.original_width);
    const vp8x_only = "RIFF\x16\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\x09\x00\x00\x04\x00\x00";
    try testing.expect((try fromBytes(a, vp8x_only)) == .corrupt);
    const vp8x_with_vp8l = "RIFF\x24\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\x09\x00\x00\x04\x00\x00VP8L\x05\x00\x00\x00\x2f\x03\x80\x00\x00\x00";
    try testing.expectEqual(@as(u32, 10), (try fromBytes(a, vp8x_with_vp8l)).ok.dimensions.?.original_width);

    // JPEG with embedded EXIF thumbnail before main SOF/SOS/EOI passes.
    const app1_thumb = "\xff\xe1\x00\x0aEXIF\xff\xd8\xff\xd9";
    const jpeg_with_app1 = try std.mem.concat(a, u8, &.{ jpeg_bytes[0..2], app1_thumb, jpeg_bytes[2..] });
    try testing.expectEqual(@as(u32, 11), (try fromBytes(a, jpeg_with_app1)).ok.dimensions.?.original_width);

    const bad_crc_png = try a.dupe(u8, png_bytes);
    bad_crc_png[29] ^= 1;
    const bad_cases = [_]struct { []const u8, []const u8 }{
        .{ "\x89PNG\r\n\x1a\n", "missing initial IHDR chunk" },
        .{ png_bytes[0 .. png_bytes.len - 12], "missing IEND chunk" },
        .{ png_bytes[0 .. png_bytes.len - 20], "incomplete" },
        .{ bad_crc_png, "CRC mismatch in IHDR chunk" },
        .{ "\xff\xd8\xff\xe0", "truncated" },
        .{ jpeg_bytes[0 .. jpeg_bytes.len - 2], "missing EOI marker" },
        .{ jpeg_bytes[0 .. jpeg_bytes.len / 2], "truncated" },
        .{ "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x06\x00\x0c\x01\x01\x11\x00\xff\xd9", "missing SOS scan data" },
        .{ "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x06\x00\x0c\x01\x01\x11\x00\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\xff\xd9", "empty SOS scan data" },
        .{ "GIF89a\x04\x00\x03\x00", "truncated header" },
        .{ gif_bytes[0 .. gif_bytes.len - 1], "missing trailer" },
        .{ gif_bytes[0 .. gif_bytes.len - 8], "truncated" },
        .{ "RIFF\x10\x00\x00\x00WEBP", "truncated header" },
        .{ webp_bytes[0 .. webp_bytes.len - 4], "truncated RIFF container" },
        .{ "RIFF\x1e\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\x09\x00\x00\x04\x00\x00VP8 \x00\x00\x00\x00", "invalid VP8 frame header" },
        .{ "RIFF\x1e\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\x09\x00\x00\x04\x00\x00ANMF\x00\x00\x00\x00", "invalid ANMF frame" },
    };
    for (bad_cases) |case| {
        const res = try fromBytes(a, case[0]);
        try testing.expect(res == .corrupt);
        try testing.expect(std.mem.find(u8, res.corrupt, case[1]) != null);
    }
}

test "image: PNG scaling, oversized PNG conversion, metadata text, and JPEG limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Small PNG within both limits is sent unchanged byte for byte.
    const small_png = try makeSolidTestPng(a, 64, 32, .{ 10, 20, 30 });
    const small = (try fromBytesWithOptions(a, small_png, .{ .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/png", small.media_type);
    try testing.expectEqual(small_png.len, small.bytes);
    try testing.expectEqual(small_png.len, small.original_bytes);
    try testing.expectEqualStrings(try encodeBase64(a, small_png), small.base64);
    try testing.expect(!small.dimensions.?.wasResized());

    // PNG over 2000px is scaled to <=2000px and converted to baseline JPEG.
    const wide_png = try makeSolidTestPng(a, 3456, 2234, .{ 240, 240, 240 });
    const wide = (try fromBytesWithOptions(a, wide_png, .{ .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/jpeg", wide.media_type);
    try testing.expectEqual(wide_png.len, wide.original_bytes);
    try testing.expectEqual(@as(u32, 3456), wide.dimensions.?.original_width);
    try testing.expectEqual(@as(u32, 2234), wide.dimensions.?.original_height);
    try testing.expectEqual(@as(u32, 2000), wide.dimensions.?.display_width);
    try testing.expectEqual(@as(u32, 1293), wide.dimensions.?.display_height);
    try testing.expect(wide.dimensions.?.wasResized());
    try testing.expectEqualStrings(
        "[Image: source: shot.png, original 3456x2234, displayed at 2000x1293. Multiply coordinates by 1.73 to map to original image.]",
        (try createImageMetadataText(a, wide.dimensions.?, "shot.png")).?,
    );
    try testing.expectEqualStrings(
        "[Image: original 3456x2234, displayed at 2000x1293. Multiply coordinates by 1.73 to map to original image.]",
        (try createImageMetadataText(a, wide.dimensions.?, null)).?,
    );
    try testing.expectEqualStrings("[Image: source: small.png]", (try createImageMetadataText(a, small.dimensions.?, "small.png")).?);
    try testing.expect((try createImageMetadataText(a, small.dimensions.?, null)) == null);

    // PNG over max_raw_bytes is converted to a small JPEG and accepted.
    const over_png = try makeSizedTestPng(a, max_raw_bytes + 1);
    const shrunk = (try fromBytesWithOptions(a, over_png, .{ .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/jpeg", shrunk.media_type);
    try testing.expect(shrunk.bytes < 10_000);
    try testing.expectEqual(max_raw_bytes + 1, shrunk.original_bytes);
    try testing.expectEqual(@as(u32, 16), shrunk.dimensions.?.original_width);
    try testing.expectEqual(@as(u32, 16), shrunk.dimensions.?.display_width);

    // Base64 PNG over max_raw_bytes also shrinks cleanly.
    const over_png_b64 = try encodeBase64(a, over_png);
    const shrunk_b64 = (try fromBase64WithOptions(a, over_png_b64, .{ .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/jpeg", shrunk_b64.media_type);
    try testing.expectEqual(max_raw_bytes + 1, shrunk_b64.original_bytes);

    // JPEG boundary: exact max_raw_bytes passes unchanged; max_raw_bytes + 1 is refused.
    const exact_jpg = try makeSizedTestJpeg(a, max_raw_bytes);
    const over_jpg = try makeSizedTestJpeg(a, max_raw_bytes + 1);
    const ok_jpg = (try fromBytesWithOptions(a, exact_jpg, .{ .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/jpeg", ok_jpg.media_type);
    try testing.expectEqual(max_raw_bytes, ok_jpg.bytes);
    try testing.expectEqual(@as(usize, 5 << 20), ok_jpg.base64.len);

    const refused_jpg = try fromBytes(a, over_jpg);
    try testing.expectEqual(@as(?u64, max_raw_bytes + 1), refused_jpg.too_large.size_bytes);
    const over_jpg_b64 = try encodeBase64(a, over_jpg);
    try testing.expectEqual(@as(?u64, max_raw_bytes + 1), (try fromBase64(a, over_jpg_b64)).too_large.size_bytes);

    const detail = try tooLargeDetail(a, refused_jpg.too_large);
    try testing.expect(std.mem.find(u8, detail, "3,932,161 bytes") != null);
    try testing.expect(std.mem.find(u8, detail, "3,932,160 raw bytes") != null);
    try testing.expect(std.mem.find(u8, detail, "5 MiB base64") != null);
    try testing.expect(std.mem.find(u8, detail, "sips -Z 2000") != null);
    try testing.expect(std.mem.find(u8, detail, "ImageMagick") != null);
}

test "image: interlaced and huge PNGs send if within byte limit, refuse if over" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Build a valid CRC-checked interlaced PNG over 2000px wide (within byte limit).
    const base_small = try makeSolidTestPng(a, 16, 16, .{ 0, 0, 0 });
    var interlaced_small = try a.dupe(u8, base_small);
    // Set width=2500 and interlace=1 in IHDR and recompute CRC.
    std.mem.writeInt(u32, interlaced_small[16..20], 2500, .big);
    interlaced_small[28] = 1;
    std.mem.writeInt(u32, interlaced_small[29..33], std.hash.Crc32.hash(interlaced_small[12..29]), .big);

    const kept = (try fromBytesWithOptions(a, interlaced_small, .{ .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/png", kept.media_type);
    try testing.expectEqual(@as(u32, 2500), kept.dimensions.?.original_width);
    try testing.expectEqual(@as(u32, 2500), kept.dimensions.?.display_width);

    // Pad the interlaced PNG past max_raw_bytes -> refused with interlaced reason.
    const pad_len = max_raw_bytes + 1 - interlaced_small.len - 14;
    const body = try a.alloc(u8, 6 + pad_len);
    @memcpy(body[0..4], "tEXt");
    body[4] = 'k';
    body[5] = 0;
    @memset(body[6..], 'A');
    const pre = interlaced_small.len - 12;
    const interlaced_big = try a.alloc(u8, max_raw_bytes + 1);
    @memcpy(interlaced_big[0..pre], interlaced_small[0..pre]);
    std.mem.writeInt(u32, interlaced_big[pre..][0..4], @intCast(body.len - 4), .big);
    @memcpy(interlaced_big[pre + 4 ..][0..body.len], body);
    std.mem.writeInt(u32, interlaced_big[pre + 4 + body.len ..][0..4], std.hash.Crc32.hash(body), .big);
    @memcpy(interlaced_big[pre + 8 + body.len ..][0..12], interlaced_small[pre..]);

    const refused = (try fromBytesWithOptions(a, interlaced_big, .{ .scratch = testing.allocator })).too_large;
    try testing.expect(std.mem.find(u8, refused.reason.?, "interlaced") != null);

    // Huge 9000x9000 PNG over max_raw_bytes -> refused with 8000x8000 reason.
    var huge_big = try a.dupe(u8, interlaced_big);
    std.mem.writeInt(u32, huge_big[16..20], 9000, .big);
    std.mem.writeInt(u32, huge_big[20..24], 9000, .big);
    huge_big[28] = 0;
    std.mem.writeInt(u32, huge_big[29..33], std.hash.Crc32.hash(huge_big[12..29]), .big);
    const refused_huge = (try fromBytesWithOptions(a, huge_big, .{ .scratch = testing.allocator })).too_large;
    try testing.expect(std.mem.find(u8, refused_huge.reason.?, "9000x9000") != null);
    try testing.expect(std.mem.find(u8, refused_huge.reason.?, "8000x8000") != null);

    // Wide 20000x100 PNG (< 8000x8000 total pixels, > 16384 per side) names the 16384px per-side limit.
    var wide_big = try a.dupe(u8, huge_big);
    std.mem.writeInt(u32, wide_big[16..20], 20000, .big);
    std.mem.writeInt(u32, wide_big[20..24], 100, .big);
    std.mem.writeInt(u32, wide_big[29..33], std.hash.Crc32.hash(wide_big[12..29]), .big);
    const refused_wide = (try fromBytesWithOptions(a, wide_big, .{ .scratch = testing.allocator })).too_large;
    try testing.expect(std.mem.find(u8, refused_wide.reason.?, "20000x100") != null);
    try testing.expect(std.mem.find(u8, refused_wide.reason.?, "16384px per-side") != null);

    // Zero options fall back safely without asserting, and tiny custom max_bytes
    // falls back to media-limit fitting rather than returning an unscaled >2000px PNG.
    const wide_png = try makeSolidTestPng(a, 2400, 1200, .{ 120, 130, 140 });
    const zero_opts = (try fromBytesWithOptions(a, wide_png, .{ .max_side = 0, .max_bytes = 0, .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/jpeg", zero_opts.media_type);
    try testing.expectEqual(@as(u32, 2000), zero_opts.dimensions.?.display_width);
    const tiny_budget = (try fromBytesWithOptions(a, wide_png, .{ .max_side = 2000, .max_bytes = 16, .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/jpeg", tiny_budget.media_type);
    try testing.expectEqual(@as(u32, 2000), tiny_budget.dimensions.?.display_width);
}

test "image: animated GIF and APNG stay unchanged when small, drop to first frame when over byte limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Small 2-frame animated GIF passes through unchanged.
    const gif_screen = "GIF89a\x01\x00\x01\x00\xf0\x00\x00\xff\x00\x00\x00\x00\xff";
    const gif_loop = "\x21\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00";
    const gif_delay = "\x21\xf9\x04\x04\x32\x00\x00\x00";
    const gif_f1 = "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00";
    const gif_f2 = "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x4c\x01\x00";
    const small_anim_gif = gif_screen ++ gif_loop ++ gif_delay ++ gif_f1 ++ gif_delay ++ gif_f2 ++ "\x3b";
    const small_gif_res = (try fromBytesWithOptions(a, small_anim_gif, .{ .scratch = testing.allocator })).ok;
    try testing.expectEqual(small_anim_gif.len, small_gif_res.bytes);
    try testing.expectEqualStrings(try encodeBase64(a, small_anim_gif), small_gif_res.base64);

    // Oversized animated GIF (> max_raw_bytes) extracts its first frame and succeeds.
    var big_gif: std.ArrayList(u8) = .empty;
    try big_gif.appendSlice(a, gif_screen ++ gif_loop ++ gif_delay ++ gif_f1);
    while (big_gif.items.len <= max_raw_bytes) {
        try big_gif.appendSlice(a, gif_delay ++ gif_f2);
    }
    try big_gif.append(a, 0x3b);
    const big_gif_res = (try fromBytesWithOptions(a, big_gif.items, .{ .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/gif", big_gif_res.media_type);
    try testing.expect(big_gif_res.bytes < 100);
    try testing.expectEqual(big_gif.items.len, big_gif_res.original_bytes);
}

test "image: base64 validation and size limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const split_png = try std.fmt.allocPrint(a, "{s}\r\n{s}", .{ test_png_b64[0..12], std.mem.trimEnd(u8, test_png_b64[12..], "=") });
    const img = (try fromBase64WithOptions(a, split_png, .{ .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/png", img.media_type);
    try testing.expectEqualStrings(test_png_b64, img.base64);

    const url_safe_jpeg = try a.dupe(u8, test_jpeg_b64);
    for (url_safe_jpeg) |*ch| switch (ch.*) {
        '+' => ch.* = '-',
        '/' => ch.* = '_',
        else => {},
    };
    const jpeg = (try fromBase64WithOptions(a, std.mem.trimEnd(u8, url_safe_jpeg, "="), .{ .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/jpeg", jpeg.media_type);
    try testing.expectEqualStrings(test_jpeg_b64, jpeg.base64);

    try testing.expect((try fromBase64(a, "iVBORw\r\n0KGgo")) == .corrupt);
    try testing.expect((try fromBase64(a, "_9j_4A")) == .corrupt);
    try testing.expect((try fromBase64(a, "AB==")) == .invalid_base64);
    try testing.expect((try fromBase64(a, "")) == .invalid_base64);
    try testing.expect((try fromBase64(a, "data:image/png;base64,iVBORw0KGgo=")) == .invalid_base64);
    try testing.expect((try fromBase64(a, "aGVsbG8=")) == .not_an_image);

    const non_img_buf = try a.alloc(u8, max_raw_bytes + 1);
    @memset(non_img_buf, 'x');
    const over_non_img = try encodeBase64(a, non_img_buf);
    try testing.expect((try fromBase64(a, over_non_img)) == .not_an_image);
    const over_jpg_b64 = try encodeBase64(a, try makeSizedTestJpeg(a, max_raw_bytes + 1));
    const bad_over = try std.fmt.allocPrint(a, "{s}!", .{over_jpg_b64});
    try testing.expect((try fromBase64(a, bad_over)) == .invalid_base64);
}

test "image: readFile checks magic bytes, structure, scaling and size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    const jpeg = (try decodeBase64(a, test_jpeg_b64)).?;
    try tmp.dir.writeFile(io, .{ .sub_path = "spoof.png", .data = jpeg });
    const spoof = (try readFileWithOptions(a, io, try std.fs.path.join(a, &.{ root, "spoof.png" }), .{ .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/jpeg", spoof.media_type);
    try testing.expectEqual(@as(u32, 11), spoof.dimensions.?.original_width);

    try tmp.dir.writeFile(io, .{ .sub_path = "half.jpg", .data = jpeg[0 .. jpeg.len / 2] });
    try testing.expect((try readFile(a, io, try std.fs.path.join(a, &.{ root, "half.jpg" }))) == .corrupt);

    try tmp.dir.writeFile(io, .{ .sub_path = "fake.png", .data = "hello" });
    try testing.expect((try readFile(a, io, try std.fs.path.join(a, &.{ root, "fake.png" }))) == .not_an_image);
    try testing.expect((try readFile(a, io, root)) == .is_directory);
    try testing.expect((try readFile(a, io, try std.fs.path.join(a, &.{ root, "missing.png" }))) == .not_found);

    // Oversized PNG on disk is shrunk without modifying the source file.
    const over_png = try makeSizedTestPng(a, max_raw_bytes + 1);
    const over_png_path = try std.fs.path.join(a, &.{ root, "over.png" });
    try tmp.dir.writeFile(io, .{ .sub_path = "over.png", .data = over_png });
    const fitted = (try readFileWithOptions(a, io, over_png_path, .{ .scratch = testing.allocator })).ok;
    try testing.expectEqualStrings("image/jpeg", fitted.media_type);
    try testing.expectEqual(max_raw_bytes + 1, fitted.original_bytes);
    try testing.expect(fitted.bytes < 10_000);
    // Original file on disk is untouched.
    const disk_st = try tmp.dir.statFile(io, "over.png", .{});
    try testing.expectEqual(@as(u64, max_raw_bytes + 1), disk_st.size);

    // Oversized JPEG on disk is refused without reading the whole file.
    try tmp.dir.writeFile(io, .{ .sub_path = "exact.jpg", .data = try makeSizedTestJpeg(a, max_raw_bytes) });
    try tmp.dir.writeFile(io, .{ .sub_path = "over.jpg", .data = try makeSizedTestJpeg(a, max_raw_bytes + 1) });
    try testing.expectEqual(max_raw_bytes, (try readFile(a, io, try std.fs.path.join(a, &.{ root, "exact.jpg" }))).ok.bytes);
    try testing.expectEqual(@as(?u64, max_raw_bytes + 1), (try readFile(a, io, try std.fs.path.join(a, &.{ root, "over.jpg" }))).too_large.size_bytes);

    const big_fake = try a.alloc(u8, max_raw_bytes + 1);
    @memset(big_fake, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "big_fake.png", .data = big_fake });
    try testing.expect((try readFile(a, io, try std.fs.path.join(a, &.{ root, "big_fake.png" }))) == .not_an_image);
}
