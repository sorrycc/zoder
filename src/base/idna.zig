//! Internationalized Domain Names (UTS #46 non-transitional ToASCII + RFC 3492
//! Punycode). Reuses `unicode_nfc.zig` and compact tables generated in
//! `idna_data.zig` by `tests/parity/generate.ts`.

const std = @import("std");
const data = @import("idna_data.zig");
const nfc = @import("unicode_nfc.zig");
const Allocator = std.mem.Allocator;

const base: u32 = 36;
const tmin: u32 = 1;
const tmax: u32 = 26;
const skew: u32 = 38;
const damp: u32 = 700;
const initial_bias: u32 = 72;
const initial_n: u32 = 128;

/// Forbidden domain code points per WHATWG URL Standard (ASCII <= 0x20, 0x7f,
/// and URL structural/host-breaking delimiters).
pub fn isForbiddenAscii(b: u8) bool {
    if (b <= 0x20 or b == 0x7f) return true;
    return switch (b) {
        '#', '%', '/', ':', '<', '>', '?', '@', '[', '\\', ']', '^', '|' => true,
        else => false,
    };
}

/// Converts a UTF-8 domain name to its normalized ASCII/punycode form per
/// non-transitional UTS #46. Returns `null` on invalid UTF-8, disallowed or
/// forbidden characters, or malformed `xn--` labels.
pub fn toAscii(a: Allocator, host: []const u8) Allocator.Error!?[]const u8 {
    if (host.len == 0) return null;

    // Fast path: pure ASCII without any `xn--` label.
    if (nfc.isAscii(host) and !hasAcePrefix(host)) {
        var needs_lower = false;
        for (host) |b| {
            if (isForbiddenAscii(b)) return null;
            if (b >= 'A' and b <= 'Z') needs_lower = true;
        }
        return if (needs_lower) try std.ascii.allocLowerString(a, host) else host;
    }

    // Step 1: UTS #46 mapping (and ASCII lowercasing / disallowed rejection).
    var mapped: std.ArrayList(u8) = .empty;
    defer mapped.deinit(a);
    try mapped.ensureTotalCapacity(a, host.len);
    var i: usize = 0;
    while (i < host.len) {
        const b = host[i];
        if (b < 0x80) {
            if (isForbiddenAscii(b)) return null;
            try mapped.append(a, std.ascii.toLower(b));
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return null;
        if (i + seq_len > host.len) return null;
        const cp = std.unicode.utf8Decode(host[i .. i + seq_len]) catch return null;
        i += seq_len;

        if (isDisallowed(cp)) return null;
        if (isIgnored(cp)) continue;
        if (mapSingle(cp)) |dst| {
            if (dst < 0x80 and isForbiddenAscii(@intCast(dst))) return null;
            try appendUtf8(a, &mapped, dst);
        } else if (mapMulti(cp)) |slice| {
            for (slice) |dst_raw| {
                const dst: u21 = @intCast(dst_raw);
                if (dst < 0x80 and isForbiddenAscii(@intCast(dst))) return null;
                try appendUtf8(a, &mapped, dst);
            }
        } else {
            try appendUtf8(a, &mapped, cp);
        }
    }

    // Step 2: Unicode NFC normalization.
    const normalized = try nfc.normalize(a, mapped.items);
    defer if (normalized.ptr != mapped.items.ptr) a.free(normalized);
    if (normalized.len == 0) return null;

    // Step 3 & 4: Split on '.' and validate/convert each label.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var first = true;
    var it = std.mem.splitScalar(u8, normalized, '.');
    while (it.next()) |label| {
        if (!first) try out.append(a, '.');
        first = false;
        if (label.len == 0) continue;

        if (nfc.isAscii(label)) {
            for (label) |b| if (isForbiddenAscii(b)) return null;
            if (std.mem.startsWith(u8, label, "xn--")) {
                if (!try validateAceLabel(a, label)) return null;
            }
            try out.appendSlice(a, label);
        } else {
            if (std.mem.startsWith(u8, label, "xn--")) return null;
            const cps = try decodeUtf8Codepoints(a, label) orelse return null;
            defer a.free(cps);
            for (cps) |cp| if (cp < 0x80 and isForbiddenAscii(@intCast(cp))) return null;
            const encoded = try punycodeEncode(a, cps) orelse return null;
            defer a.free(encoded);
            try out.appendSlice(a, "xn--");
            try out.appendSlice(a, encoded);
        }
    }
    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(a);
}

fn hasAcePrefix(s: []const u8) bool {
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |label| {
        if (label.len >= 4 and std.ascii.startsWithIgnoreCase(label, "xn--")) return true;
    }
    return false;
}

/// Validates an existing `xn--` label by decoding it, ensuring every code point
/// is already UTS #46 canonical/NFC and valid, and confirming it round-trips.
fn validateAceLabel(a: Allocator, label: []const u8) Allocator.Error!bool {
    const body = label[4..];
    if (body.len == 0) return false;
    const cps = try punycodeDecode(a, body) orelse return false;
    defer a.free(cps);

    var has_non_ascii = false;
    var utf8: std.ArrayList(u8) = .empty;
    defer utf8.deinit(a);
    for (cps) |cp| {
        if (cp < 0x80) {
            const b: u8 = @intCast(cp);
            if (b == '.' or isForbiddenAscii(b) or (b >= 'A' and b <= 'Z')) return false;
        } else {
            has_non_ascii = true;
            if (isDisallowed(cp) or isIgnored(cp) or mapSingle(cp) != null or mapMulti(cp) != null) return false;
        }
        try appendUtf8(a, &utf8, cp);
    }
    if (!has_non_ascii) return false;

    const norm = try nfc.normalize(a, utf8.items);
    defer if (norm.ptr != utf8.items.ptr) a.free(norm);
    if (!std.mem.eql(u8, norm, utf8.items)) return false;
    if (std.mem.startsWith(u8, norm, "xn--")) return false;

    const reencoded = try punycodeEncode(a, cps) orelse return false;
    defer a.free(reencoded);
    return std.mem.eql(u8, reencoded, body);
}

fn decodeUtf8Codepoints(a: Allocator, s: []const u8) Allocator.Error!?[]u21 {
    var out: std.ArrayList(u21) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch return null;
        if (i + len > s.len) return null;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch return null;
        try out.append(a, cp);
        i += len;
    }
    return try out.toOwnedSlice(a);
}

fn appendUtf8(a: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buf) catch return;
    try out.appendSlice(a, buf[0..len]);
}

// ---- Table lookups ----------------------------------------------------------

fn inRanges(ranges: []const data.Range, cp: u21) bool {
    const key: u24 = cp;
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (key < r.start) {
            hi = mid;
        } else if (key > r.end) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

fn isDisallowed(cp: u21) bool {
    return inRanges(&data.disallowed_ranges, cp);
}

fn isIgnored(cp: u21) bool {
    return inRanges(&data.ignored_ranges, cp);
}

fn mapSingle(cp: u21) ?u21 {
    const key: u24 = cp;
    var lo: usize = 0;
    var hi: usize = data.single_runs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = data.single_runs[mid];
        const end: u24 = r.start + @as(u24, r.len) - 1;
        if (key < r.start) {
            hi = mid;
        } else if (key > end) {
            lo = mid + 1;
        } else {
            const dst: i32 = @as(i32, key) + @as(i32, r.delta);
            return @intCast(dst);
        }
    }
    return null;
}

fn mapMulti(cp: u21) ?[]const u24 {
    const key: u24 = cp;
    var lo: usize = 0;
    var hi: usize = data.multi_maps.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const m = data.multi_maps[mid];
        if (key < m.cp) {
            hi = mid;
        } else if (key > m.cp) {
            lo = mid + 1;
        } else {
            return data.multi_pool[m.off .. m.off + m.len];
        }
    }
    return null;
}

// ---- RFC 3492 Punycode ------------------------------------------------------

fn adapt(delta_in: u32, numpoints: u32, firsttime: bool) u32 {
    var delta = if (firsttime) delta_in / damp else delta_in >> 1;
    delta += delta / numpoints;
    var k: u32 = 0;
    while (delta > ((base - tmin) * tmax) / 2) : (k += base) {
        delta /= (base - tmin);
    }
    return k + ((base - tmin + 1) * delta) / (delta + skew);
}

fn encodeDigit(d: u32) u8 {
    return if (d < 26) @intCast('a' + d) else @intCast('0' + (d - 26));
}

fn decodeDigit(b: u8) ?u32 {
    if (b >= 'a' and b <= 'z') return b - 'a';
    if (b >= 'A' and b <= 'Z') return b - 'A';
    if (b >= '0' and b <= '9') return (b - '0') + 26;
    return null;
}

pub fn punycodeEncode(a: Allocator, input: []const u21) Allocator.Error!?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    var basic: usize = 0;
    for (input) |cp| {
        if (cp < 0x80) {
            try out.append(a, @intCast(cp));
            basic += 1;
        }
    }
    if (basic > 0) try out.append(a, '-');

    var h: usize = basic;
    var n: u32 = initial_n;
    var delta: u64 = 0;
    var bias: u32 = initial_bias;

    while (h < input.len) {
        var m: u32 = std.math.maxInt(u32);
        for (input) |cp| {
            if (cp >= n and cp < m) m = cp;
        }
        const diff: u64 = m - n;
        const step = std.math.mul(u64, diff, h + 1) catch return null;
        delta = std.math.add(u64, delta, step) catch return null;
        if (delta > std.math.maxInt(u32)) return null;
        n = m;

        for (input) |cp| {
            if (cp < n) {
                delta += 1;
                if (delta > std.math.maxInt(u32)) return null;
            } else if (cp == n) {
                var q: u32 = @intCast(delta);
                var k: u32 = base;
                while (true) : (k += base) {
                    const t: u32 = if (k <= bias) tmin else if (k >= bias + tmax) tmax else k - bias;
                    if (q < t) break;
                    try out.append(a, encodeDigit(t + (q - t) % (base - t)));
                    q = (q - t) / (base - t);
                }
                try out.append(a, encodeDigit(q));
                bias = adapt(@intCast(delta), @intCast(h + 1), h == basic);
                delta = 0;
                h += 1;
            }
        }
        delta += 1;
        n += 1;
    }
    return try out.toOwnedSlice(a);
}

pub fn punycodeDecode(a: Allocator, input: []const u8) Allocator.Error!?[]u21 {
    var out: std.ArrayList(u21) = .empty;
    errdefer out.deinit(a);

    const last_dash = std.mem.findScalarLast(u8, input, '-');
    var idx: usize = 0;
    if (last_dash) |pos| {
        for (input[0..pos]) |b| {
            if (b >= 0x80) return null;
            try out.append(a, b);
        }
        idx = pos + 1;
    }

    var n: u32 = initial_n;
    var i: u64 = 0;
    var bias: u32 = initial_bias;

    while (idx < input.len) {
        const old_i = i;
        var w: u64 = 1;
        var k: u32 = base;
        while (true) : (k += base) {
            if (idx >= input.len) return null;
            const digit = decodeDigit(input[idx]) orelse return null;
            idx += 1;
            const add = std.math.mul(u64, digit, w) catch return null;
            i = std.math.add(u64, i, add) catch return null;
            if (i > std.math.maxInt(u32)) return null;
            const t: u32 = if (k <= bias) tmin else if (k >= bias + tmax) tmax else k - bias;
            if (digit < t) break;
            w = std.math.mul(u64, w, base - t) catch return null;
        }
        const next_len: u64 = out.items.len + 1;
        bias = adapt(@intCast(i - old_i), @intCast(next_len), old_i == 0);
        const n_inc = i / next_len;
        if (n_inc > 0x10FFFF) return null;
        n += @intCast(n_inc);
        if (n > 0x10FFFF or (n >= 0xD800 and n <= 0xDFFF)) return null;
        i %= next_len;
        try out.insert(a, @intCast(i), @intCast(n));
        i += 1;
    }

    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(a);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "idna: punycode and UTS #46 normalization" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "example.com", "example.com" },
        .{ "Example.COM", "example.com" },
        .{ "例え.jp", "xn--r8jz45g.jp" },
        .{ "www.例え.jp", "www.xn--r8jz45g.jp" },
        .{ "中文.example.com", "xn--fiq228c.example.com" },
        .{ "bücher.example", "xn--bcher-kva.example" },
        .{ "bu\u{0308}cher.example", "xn--bcher-kva.example" }, // NFD == NFC
        .{ "MÜLLER.de", "xn--mller-kva.de" },
        .{ "straße.de", "xn--strae-oqa.de" }, // non-transitional UTS #46
        .{ "XN--R8JZ45G.JP", "xn--r8jz45g.jp" },
        .{ "xn--bcher-kva.example", "xn--bcher-kva.example" },
        // Label separators and compatibility look-alikes fold to canonical ASCII.
        .{ "127\u{3002}0\u{3002}0\u{3002}1", "127.0.0.1" },
        .{ "example\u{FF0E}com", "example.com" },
        .{ "example\u{FF61}com", "example.com" },
        .{ "localhost\u{3002}", "localhost." },
        .{ "\u{FF11}\u{FF12}\u{FF17}.\u{FF10}.\u{FF10}.\u{FF11}", "127.0.0.1" },
        .{ "\u{24DB}\u{24DE}\u{24D2}\u{24D0}\u{24DB}\u{24D7}\u{24DE}\u{24E2}\u{24E3}", "localhost" },
        .{ "local\u{00AD}host", "localhost" },
        .{ "\u{FF24}\u{FF2F}\u{FF23}\u{FF33}.python.org", "docs.python.org" },
        .{ "docs.python.org\u{200B}", "docs.python.org" },
        // Cyrillic homograph 'е' (U+0435) stays distinct from ASCII 'e'.
        .{ "\u{0435}xample.com", "xn--xample-2of.com" },
    }) |tc| {
        const got = (try toAscii(a, tc[0])) orelse return error.TestUnexpectedNull;
        try testing.expectEqualStrings(tc[1], got);
    }

    // Rejected inputs: forbidden ASCII, disallowed Unicode, malformed or smuggling xn-- labels.
    for ([_][]const u8{
        "",
        "ex ample.com",
        "a/b.com",
        "a@b.com",
        "a%20b.com",
        "127\u{2024}0\u{2024}0\u{2024}1", // U+2024 ONE DOT LEADER (disallowed)
        "a\u{FF0F}b.com", // fullwidth slash (disallowed)
        "a\u{FF20}b.com", // fullwidth @ (disallowed)
        "xn--",
        "xn--a",
        "xn--localhost",
        "xn--127001-",
        "xn--b\u{00FC}cher.example",
        "xn--xn--tda.example", // decoded label starts with xn--
        "xn--a-0ea.example",
        "\xFF\xFE.com", // invalid UTF-8
    }) |bad| {
        try testing.expect((try toAscii(a, bad)) == null);
    }

    // Verify no intermediate allocations leak when called with a non-arena allocator.
    const gpa = testing.allocator;
    const owned = (try toAscii(gpa, "bu\u{0308}cher.example")).?;
    defer gpa.free(owned);
    try testing.expectEqualStrings("xn--bcher-kva.example", owned);
    const owned_ace = (try toAscii(gpa, "XN--BCHER-KVA.EXAMPLE")).?;
    defer gpa.free(owned_ace);
    try testing.expectEqualStrings("xn--bcher-kva.example", owned_ace);
}
