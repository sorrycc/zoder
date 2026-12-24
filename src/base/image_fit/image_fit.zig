//! Taken from fx (commit 53bbfeb1c4), `src/core/images/image_fit/image_fit.zig`.
//! Copyright 2025 Vercel, Inc. Licensed under the Apache License, Version 2.0.
//! Changes: export `Fitted` and decoder limits, try JPEG qualities 85/65/45
//! before halving so tight byte budgets preserve resolution, adapt tests to
//! local `no_resize` allocator and inline fuzz seeds, and add
//! checksum/decompression-bomb/transparency tests.
//!
//! Makes a copy of a PNG image that a model takes: a baseline JPEG at most
//! `Limits.max_side` pixels per side and `Limits.max_bytes` long. Outside code
//! imports only this file, and the module imports only `std`.

const std = @import("std");
const png_decode = @import("png_decode.zig");
const jpeg_encode = @import("jpeg_encode.zig");
const RgbImage = @import("rgb_image.zig").RgbImage;
const Allocator = std.mem.Allocator;

pub const max_source_side = png_decode.max_source_side;
pub const max_source_pixels = png_decode.max_source_pixels;

pub const Limits = struct {
    max_side: u32,
    max_bytes: usize,
};

pub const Fitted = struct {
    /// Owned by the allocator passed to `fitPng`.
    jpeg: []u8,
    width: u32,
    height: u32,
};

pub const Error = Allocator.Error || error{
    /// The bytes are not a well-formed PNG.
    InvalidPng,
    /// A well-formed PNG this decoder does not read: interlaced, or larger
    /// than 8000 by 8000 pixels (or 16384 per side).
    UnsupportedPng,
    /// Even a one-pixel copy is longer than `Limits.max_bytes`.
    CannotFit,
};

/// Quality 85 is sharp for screenshot text and fits normal 3.75 MiB limits on
/// the first try; lower qualities preserve pixel resolution under tight byte
/// budgets (such as MCP's 150 KB cap) before halving dimensions.
const jpeg_qualities = [_]u8{ 85, 65, 45 };

/// Returns a JPEG copy of `png` within `limits`. It keeps the aspect ratio
/// and is as large as `limits.max_side` allows; when that copy is still too
/// long, it tries lower JPEG quality and then halves both sides.
pub fn fitPng(alloc: Allocator, png: []const u8, limits: Limits) Error!Fitted {
    std.debug.assert(limits.max_side > 0);
    var image = try png_decode.decodeScaled(alloc, png, @min(limits.max_side, jpeg_encode.max_side));
    defer image.deinit(alloc);
    while (true) {
        for (jpeg_qualities) |quality| {
            const jpeg = try jpeg_encode.encode(alloc, image, quality);
            if (jpeg.len <= limits.max_bytes) return .{ .jpeg = jpeg, .width = image.width, .height = image.height };
            alloc.free(jpeg);
        }
        if (image.width == 1 and image.height == 1) return error.CannotFit;
        const smaller = try image.halved(alloc);
        image.deinit(alloc);
        image = smaller;
    }
}

/// Whether `bytes` start like a PNG, the only format `fitPng` reads.
pub fn isPng(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, png_decode.png_signature);
}

// Tests

const test_jpeg = @import("jpeg_test_decode.zig");

/// `std.testing.allocator` without in-place resizing, so
/// `std.testing.checkAllAllocationFailures` sees a repeatable sequence.
const no_resize_allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = noResizeAlloc,
        .resize = Allocator.noResize,
        .remap = Allocator.noRemap,
        .free = noResizeFree,
    },
};

fn noResizeAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
}

fn noResizeFree(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    std.testing.allocator.rawFree(memory, alignment, ret_addr);
}

const TestColorType = enum(u8) { gray = 0, rgb = 2, palette = 3, gray_alpha = 4, rgba = 6 };

fn testWriteChunk(writer: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try writer.writeInt(u32, @intCast(data.len), .big);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    try writer.writeInt(u32, crc.final(), .big);
}

/// A PNG of raw scanlines, each already prefixed with its filter byte.
fn testPng(alloc: Allocator, width: u32, height: u32, color_type: TestColorType, bit_depth: u8, scanlines: []const u8, extra_chunks: []const [2][]const u8) ![]u8 {
    return testPngWithInterlace(alloc, width, height, color_type, bit_depth, 0, scanlines, extra_chunks);
}

fn testPngWithInterlace(alloc: Allocator, width: u32, height: u32, color_type: TestColorType, bit_depth: u8, interlace: u8, scanlines: []const u8, extra_chunks: []const [2][]const u8) ![]u8 {
    var idat = try std.Io.Writer.Allocating.initCapacity(alloc, 1024);
    defer idat.deinit();
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(window);
    const compress = try alloc.create(std.compress.flate.Compress);
    defer alloc.destroy(compress);
    compress.* = try std.compress.flate.Compress.init(&idat.writer, window, .zlib, .fastest);
    try compress.writer.writeAll(scanlines);
    try compress.finish();

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = bit_depth;
    ihdr[9] = @backingInt(color_type);
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = interlace;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(png_decode.png_signature);
    try testWriteChunk(&out.writer, "IHDR", &ihdr);
    for (extra_chunks) |chunk| try testWriteChunk(&out.writer, chunk[0][0..4], chunk[1]);
    try testWriteChunk(&out.writer, "IDAT", idat.written());
    try testWriteChunk(&out.writer, "IEND", "");
    return out.toOwnedSlice();
}

/// Unfiltered RGB scanlines whose pixels come from `color(x, y)`.
fn testRgbScanlines(alloc: Allocator, width: u32, height: u32, color: *const fn (u32, u32) [3]u8) ![]u8 {
    const row_len = 1 + @as(usize, width) * 3;
    const scanlines = try alloc.alloc(u8, row_len * height);
    for (0..height) |y| {
        const row = scanlines[y * row_len ..][0..row_len];
        row[0] = 0;
        for (0..width) |x| row[1 + x * 3 ..][0..3].* = color(@intCast(x), @intCast(y));
    }
    return scanlines;
}

fn testGradient(x: u32, y: u32) [3]u8 {
    return .{ @intCast(x * 255 / 639 % 256), @intCast(y * 255 / 479 % 256), @intCast((x + y) % 256) };
}

fn testNoise(x: u32, y: u32) [3]u8 {
    var hash = std.hash.Wyhash.init(0x5eed);
    hash.update(std.mem.asBytes(&x));
    hash.update(std.mem.asBytes(&y));
    const value = hash.final();
    return .{ @truncate(value), @truncate(value >> 8), @truncate(value >> 16) };
}

/// The peak signal-to-noise ratio of `actual` against `expected`, in dB.
fn testPsnr(expected: []const u8, actual: []const u8) f64 {
    var squared: f64 = 0;
    for (expected, actual) |a, b| {
        const difference: f64 = @as(f64, @floatFromInt(a)) - @as(f64, @floatFromInt(b));
        squared += difference * difference;
    }
    const mean = squared / @as(f64, @floatFromInt(expected.len));
    if (mean == 0) return std.math.inf(f64);
    return 10 * std.math.log10(255 * 255 / mean);
}

test "fitPng keeps a small PNG's size and its pixels survive the JPEG" {
    const alloc = std.testing.allocator;
    const scanlines = try testRgbScanlines(alloc, 640, 480, testGradient);
    defer alloc.free(scanlines);
    const png = try testPng(alloc, 640, 480, .rgb, 8, scanlines, &.{});
    defer alloc.free(png);

    const fitted = try fitPng(alloc, png, .{ .max_side = 2000, .max_bytes = 1 << 20 });
    defer alloc.free(fitted.jpeg);
    try std.testing.expectEqual(@as(u32, 640), fitted.width);
    try std.testing.expectEqual(@as(u32, 480), fitted.height);

    const decoded = try test_jpeg.decode(alloc, fitted.jpeg);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 640), decoded.width);
    var expected = try RgbImage.init(alloc, 640, 480);
    defer expected.deinit(alloc);
    for (0..480) |y| for (0..640) |x| {
        expected.pixels[(y * 640 + x) * 3 ..][0..3].* = testGradient(@intCast(x), @intCast(y));
    };
    try std.testing.expect(testPsnr(expected.pixels, decoded.pixels) > 35);
}

test "fitPng scales the longer side to the limit and keeps the aspect ratio" {
    const alloc = std.testing.allocator;
    const scanlines = try testRgbScanlines(alloc, 3420, 2224, testGradient);
    defer alloc.free(scanlines);
    const png = try testPng(alloc, 3420, 2224, .rgb, 8, scanlines, &.{});
    defer alloc.free(png);

    const fitted = try fitPng(alloc, png, .{ .max_side = 2000, .max_bytes = 5 << 20 });
    defer alloc.free(fitted.jpeg);
    try std.testing.expectEqual(@as(u32, 2000), fitted.width);
    try std.testing.expectEqual(@as(u32, 1301), fitted.height);
    const decoded = try test_jpeg.decode(alloc, fitted.jpeg);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 1301), decoded.height);
}

test "fitPng lowers quality and halves until it fits the byte limit" {
    const alloc = std.testing.allocator;
    const scanlines = try testRgbScanlines(alloc, 512, 512, testNoise);
    defer alloc.free(scanlines);
    const png = try testPng(alloc, 512, 512, .rgb, 8, scanlines, &.{});
    defer alloc.free(png);

    const max_bytes = 64 * 1024;
    const fitted = try fitPng(alloc, png, .{ .max_side = 2000, .max_bytes = max_bytes });
    defer alloc.free(fitted.jpeg);
    try std.testing.expect(fitted.jpeg.len <= max_bytes);
    try std.testing.expect(fitted.width < 512);
    try std.testing.expectEqual(fitted.width, fitted.height);

    try std.testing.expectError(error.CannotFit, fitPng(alloc, png, .{ .max_side = 2000, .max_bytes = 16 }));
}

test "fitPng lays transparency over white and reads palette, gray, and 16-bit PNGs" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { png: []const u8, expected: [3]u8 }{
        // RGBA red at alpha 0: white.
        .{ .png = try testPng(alloc, 1, 1, .rgba, 8, &.{ 0, 255, 0, 0, 0 }, &.{}), .expected = .{ 255, 255, 255 } },
        // 16-bit RGBA red at alpha 0: white.
        .{ .png = try testPng(alloc, 1, 1, .rgba, 16, &.{ 0, 0xff, 0xff, 0, 0, 0, 0, 0, 0 }, &.{}), .expected = .{ 255, 255, 255 } },
        // Gray 0 at alpha 128: mid gray.
        .{ .png = try testPng(alloc, 1, 1, .gray_alpha, 8, &.{ 0, 0, 128 }, &.{}), .expected = .{ 127, 127, 127 } },
        // A 2-bit palette entry 1, opaque green.
        .{ .png = try testPng(alloc, 1, 1, .palette, 2, &.{ 0, 0b01_000000 }, &.{.{ "PLTE", "\xff\x00\x00\x00\xff\x00" }}), .expected = .{ 0, 255, 0 } },
        // Palette entry 0 with tRNS alpha 0: white.
        .{ .png = try testPng(alloc, 1, 1, .palette, 8, &.{ 0, 0 }, &.{ .{ "PLTE", "\x00\x00\xff" }, .{ "tRNS", "\x00" } }), .expected = .{ 255, 255, 255 } },
        // RGB transparent color key via tRNS: white.
        .{ .png = try testPng(alloc, 1, 1, .rgb, 8, &.{ 0, 1, 2, 3 }, &.{.{ "tRNS", "\x00\x01\x00\x02\x00\x03" }}), .expected = .{ 255, 255, 255 } },
        // Grayscale transparent color key via tRNS: white.
        .{ .png = try testPng(alloc, 1, 1, .gray, 8, &.{ 0, 42 }, &.{.{ "tRNS", "\x00\x2a" }}), .expected = .{ 255, 255, 255 } },
        // 16-bit RGB keeps the high bytes.
        .{ .png = try testPng(alloc, 1, 1, .rgb, 16, &.{ 0, 0x12, 0x34, 0xab, 0xcd, 0xfe, 0xdc }, &.{}), .expected = .{ 0x12, 0xab, 0xfe } },
        // 4-bit gray 15 is white.
        .{ .png = try testPng(alloc, 1, 1, .gray, 4, &.{ 0, 0xf0 }, &.{}), .expected = .{ 255, 255, 255 } },
    };
    defer for (cases) |case| alloc.free(case.png);
    for (cases) |case| {
        const image = try png_decode.decodeScaled(alloc, case.png, 8);
        defer image.deinit(alloc);
        try std.testing.expectEqualSlices(u8, &case.expected, image.pixel(0, 0));
    }
}

test "fitPng refuses malformed, bad-checksum, decompression-bomb, and unsupported PNGs" {
    const alloc = std.testing.allocator;
    const png = try testPng(alloc, 4, 1, .gray, 8, &.{ 0, 1, 2, 3, 4 }, &.{});
    defer alloc.free(png);
    const limits: Limits = .{ .max_side = 2000, .max_bytes = 1 << 20 };

    try std.testing.expectError(error.InvalidPng, fitPng(alloc, "not a png", limits));
    try std.testing.expectError(error.InvalidPng, fitPng(alloc, png[0 .. png.len - 13], limits));

    // Wrong CRC-32 checksum in IHDR and in IDAT.
    const bad_ihdr_crc = try alloc.dupe(u8, png);
    defer alloc.free(bad_ihdr_crc);
    bad_ihdr_crc[png_decode.png_signature.len + 8 + 13] ^= 1;
    try std.testing.expectError(error.InvalidPng, fitPng(alloc, bad_ihdr_crc, limits));

    const bad_idat_crc = try alloc.dupe(u8, png);
    defer alloc.free(bad_idat_crc);
    bad_idat_crc[bad_idat_crc.len - 13] ^= 1;
    try std.testing.expectError(error.InvalidPng, fitPng(alloc, bad_idat_crc, limits));

    // Bad filter byte and truncated scanline data.
    const bad_filter = try testPng(alloc, 4, 1, .gray, 8, &.{ 9, 1, 2, 3, 4 }, &.{});
    defer alloc.free(bad_filter);
    try std.testing.expectError(error.InvalidPng, fitPng(alloc, bad_filter, limits));
    const short_data = try testPng(alloc, 4, 2, .gray, 8, &.{ 0, 1, 2, 3, 4 }, &.{});
    defer alloc.free(short_data);
    try std.testing.expectError(error.InvalidPng, fitPng(alloc, short_data, limits));

    // Decompression bomb: extra uncompressed data beyond header height is rejected without inflating unboundedly.
    const bomb_scanlines = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(bomb_scanlines);
    @memset(bomb_scanlines, 0);
    const bomb = try testPng(alloc, 1, 1, .gray, 8, bomb_scanlines, &.{});
    defer alloc.free(bomb);
    try std.testing.expectError(error.InvalidPng, fitPng(alloc, bomb, limits));

    // Interlaced and oversized dimensions return UnsupportedPng (with valid CRCs).
    const interlaced = try testPngWithInterlace(alloc, 4, 1, .gray, 8, 1, &.{ 0, 1, 2, 3, 4 }, &.{});
    defer alloc.free(interlaced);
    try std.testing.expectError(error.UnsupportedPng, fitPng(alloc, interlaced, limits));

    const huge = try testPng(alloc, 9000, 9000, .gray, 8, &.{ 0, 1, 2, 3, 4 }, &.{});
    defer alloc.free(huge);
    try std.testing.expectError(error.UnsupportedPng, fitPng(alloc, huge, limits));

    const wide = try testPng(alloc, 20000, 1, .gray, 8, &.{ 0, 1, 2, 3, 4 }, &.{});
    defer alloc.free(wide);
    try std.testing.expectError(error.UnsupportedPng, fitPng(alloc, wide, limits));
}

test "fitPng frees every allocation when one fails" {
    const alloc = std.testing.allocator;
    const scanlines = try testRgbScanlines(alloc, 24, 16, testNoise);
    defer alloc.free(scanlines);
    const png = try testPng(alloc, 24, 16, .rgb, 8, scanlines, &.{});
    defer alloc.free(png);
    try std.testing.checkAllAllocationFailures(
        no_resize_allocator,
        testFitAndFree,
        .{png},
    );
}

fn testFitAndFree(alloc: Allocator, png: []const u8) !void {
    const fitted = try fitPng(alloc, png, .{ .max_side = 8, .max_bytes = 900 });
    alloc.free(fitted.jpeg);
}

const fuzz_buffer_bytes = 2048;

fn checkFuzzInput(bytes: []const u8) !void {
    const limits: Limits = .{ .max_side = 4, .max_bytes = 4096 };
    const fitted = fitPng(std.testing.allocator, bytes, limits) catch |err| switch (err) {
        error.InvalidPng, error.UnsupportedPng, error.CannotFit => return,
        error.OutOfMemory => return err,
    };
    defer std.testing.allocator.free(fitted.jpeg);
    try std.testing.expect(fitted.width <= limits.max_side and fitted.height <= limits.max_side);
    try std.testing.expect(fitted.jpeg.len <= limits.max_bytes);
    const decoded = try test_jpeg.decode(std.testing.allocator, fitted.jpeg);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(fitted.width, decoded.width);
    try std.testing.expectEqual(fitted.height, decoded.height);
}

fn fuzzFit(_: void, smith: *std.testing.Smith) !void {
    var bytes: [fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&bytes));
    try checkFuzzInput(bytes[0..len]);
}

const fuzz_seed_valid_1x1 =
    png_decode.png_signature ++
    "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x00\x00\x00\x00\x3a\x7e\x9b\x55" ++
    "\x00\x00\x00\x0aIDAT\x78\x01\x63\x60\x00\x00\x00\x02\x00\x01\x73\x75\x01\x18" ++
    "\x00\x00\x00\x00IEND\xae\x42\x60\x82";

test "fuzz image_fit" {
    try std.testing.fuzz({}, fuzzFit, .{
        .corpus = &.{
            fuzz_seed_valid_1x1,
            png_decode.png_signature ++ "\x00\x00\x00\x0dIHDR\x00\x00\x00\x02\x00\x00\x00\x02\x08\x06\x00\x00\x00\x00\x00\x00\x00" ++
                "\x00\x00\x00\x05IDAT\x78\x01\x63\x60",
            png_decode.png_signature ++ "\xff\xff\xff\xffIHDR",
        },
    });
}

test "fitPng stays bounded on deterministic mutations and truncations" {
    var prng: std.Random.DefaultPrng = .init(20261224);
    const rand = prng.random();
    var buf: [256]u8 = undefined;
    for (0..fuzz_seed_valid_1x1.len) |cut| {
        try checkFuzzInput(fuzz_seed_valid_1x1[0..cut]);
    }
    for (0..250) |_| {
        const len = rand.uintAtMost(usize, buf.len);
        if (rand.boolean() and len >= fuzz_seed_valid_1x1.len) {
            @memcpy(buf[0..fuzz_seed_valid_1x1.len], fuzz_seed_valid_1x1);
            rand.bytes(buf[fuzz_seed_valid_1x1.len..len]);
            for (0..4) |_| buf[rand.uintLessThan(usize, len)] ^= rand.int(u8);
        } else {
            rand.bytes(buf[0..len]);
        }
        try checkFuzzInput(buf[0..len]);
    }
}

test {
    _ = @import("rgb_image.zig");
    _ = @import("jpeg_encode.zig");
}
