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
    // Decoded labels are kept briefly when needed so RFC 5893 CheckBidi can
    // validate every label across a Bidi domain (including plain ASCII and
    // decoded `xn--` labels).
    const DecodedLabel = union(enum) {
        ascii: []const u8,
        owned_cps: []u21,
    };
    var labels: std.ArrayList(DecodedLabel) = .empty;
    defer {
        for (labels.items) |lbl| switch (lbl) {
            .owned_cps => |cps| a.free(cps),
            .ascii => {},
        };
        labels.deinit(a);
    }

    var is_bidi = false;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var first = true;
    var it = std.mem.splitScalar(u8, normalized, '.');
    while (it.next()) |label| {
        if (!first) try out.append(a, '.');
        first = false;
        if (label.len == 0) continue;

        if (nfc.isAscii(label)) {
            for (label) |b| if (isForbiddenAscii(b)) return null;
            if (std.mem.startsWith(u8, label, "xn--")) {
                const cps = try decodeAndValidateAceLabel(a, label) orelse return null;
                errdefer a.free(cps);
                if (!validateLabelContext(cps)) {
                    a.free(cps);
                    return null;
                }
                if (hasBidiTrigger(cps)) is_bidi = true;
                try labels.append(a, .{ .owned_cps = cps });
            } else {
                try labels.append(a, .{ .ascii = label });
            }
            try out.appendSlice(a, label);
        } else {
            if (std.mem.startsWith(u8, label, "xn--")) return null;
            const cps = try decodeUtf8Codepoints(a, label) orelse return null;
            errdefer a.free(cps);
            for (cps) |cp| if (cp < 0x80 and isForbiddenAscii(@intCast(cp))) {
                a.free(cps);
                return null;
            };
            if (!validateLabelContext(cps)) {
                a.free(cps);
                return null;
            }
            if (hasBidiTrigger(cps)) is_bidi = true;
            const encoded = try punycodeEncode(a, cps) orelse {
                a.free(cps);
                return null;
            };
            defer a.free(encoded);
            try labels.append(a, .{ .owned_cps = cps });
            try out.appendSlice(a, "xn--");
            try out.appendSlice(a, encoded);
        }
    }
    if (out.items.len == 0) return null;

    if (is_bidi) {
        for (labels.items) |lbl| {
            const ok = switch (lbl) {
                .ascii => |s| checkBidiAscii(s),
                .owned_cps => |cps| checkBidiCps(cps),
            };
            if (!ok) return null;
        }
    }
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
/// Returns the owned decoded code points on success.
fn decodeAndValidateAceLabel(a: Allocator, label: []const u8) Allocator.Error!?[]u21 {
    const body = label[4..];
    if (body.len == 0) return null;
    const cps = try punycodeDecode(a, body) orelse return null;
    errdefer a.free(cps);

    var has_non_ascii = false;
    var utf8: std.ArrayList(u8) = .empty;
    defer utf8.deinit(a);
    for (cps) |cp| {
        if (cp < 0x80) {
            const b: u8 = @intCast(cp);
            if (b == '.' or isForbiddenAscii(b) or (b >= 'A' and b <= 'Z')) {
                a.free(cps);
                return null;
            }
        } else {
            has_non_ascii = true;
            if (isDisallowed(cp) or isIgnored(cp) or mapSingle(cp) != null or mapMulti(cp) != null) {
                a.free(cps);
                return null;
            }
        }
        try appendUtf8(a, &utf8, cp);
    }
    if (!has_non_ascii) {
        a.free(cps);
        return null;
    }

    const norm = try nfc.normalize(a, utf8.items);
    defer if (norm.ptr != utf8.items.ptr) a.free(norm);
    if (!std.mem.eql(u8, norm, utf8.items) or std.mem.startsWith(u8, norm, "xn--")) {
        a.free(cps);
        return null;
    }

    const reencoded = try punycodeEncode(a, cps) orelse {
        a.free(cps);
        return null;
    };
    defer a.free(reencoded);
    if (!std.mem.eql(u8, reencoded, body)) {
        a.free(cps);
        return null;
    }
    return cps;
}

/// UTS #46 Validity Criterion #6 (no leading combining mark) and RFC 5892
/// CheckJoiners (CONTEXTJ rules for U+200C ZWNJ and U+200D ZWJ).
fn validateLabelContext(cps: []const u21) bool {
    if (cps.len == 0) return true;
    if (isMark(cps[0])) return false;

    for (cps, 0..) |cp, idx| {
        if (cp == 0x200C) {
            // RFC 5892 A.1: preceded by Virama, OR `(L|D) T* ZWNJ T* (R|D)`.
            if (idx > 0 and isVirama(cps[idx - 1])) continue;
            var left = idx;
            var ok_left = false;
            while (left > 0) {
                left -= 1;
                const jt = joinType(cps[left]);
                if (jt == .T) continue;
                ok_left = (jt == .L or jt == .D);
                break;
            }
            if (!ok_left) return false;
            var right = idx + 1;
            var ok_right = false;
            while (right < cps.len) : (right += 1) {
                const jt = joinType(cps[right]);
                if (jt == .T) continue;
                ok_right = (jt == .R or jt == .D);
                break;
            }
            if (!ok_right) return false;
        } else if (cp == 0x200D) {
            // RFC 5892 A.2: must be immediately preceded by a Virama.
            if (idx == 0 or !isVirama(cps[idx - 1])) return false;
        }
    }
    return true;
}

fn hasBidiTrigger(cps: []const u21) bool {
    for (cps) |cp| {
        const cls = bidiClass(cp);
        if (cls == .r_al or cls == .an) return true;
    }
    return false;
}

/// RFC 5893 Bidi Rule for a decoded Unicode label in a Bidi domain.
fn checkBidiCps(cps: []const u21) bool {
    if (cps.len == 0) return true;
    const first = bidiClass(cps[0]);
    if (first == .r_al) {
        var has_en = false;
        var has_an = false;
        var last_non_nsm: data.BidiClass = .r_al;
        for (cps) |cp| {
            const cls = bidiClass(cp);
            switch (cls) {
                .r_al => last_non_nsm = .r_al,
                .an => {
                    has_an = true;
                    last_non_nsm = .an;
                },
                .en => {
                    has_en = true;
                    last_non_nsm = .en;
                },
                .other => last_non_nsm = .other,
                .nsm => {},
                .l, .forbidden => return false,
            }
        }
        if (has_en and has_an) return false;
        return last_non_nsm == .r_al or last_non_nsm == .en or last_non_nsm == .an;
    } else if (first == .l) {
        var last_non_nsm: data.BidiClass = .l;
        for (cps) |cp| {
            const cls = bidiClass(cp);
            switch (cls) {
                .l => last_non_nsm = .l,
                .en => last_non_nsm = .en,
                .other => last_non_nsm = .other,
                .nsm => {},
                .r_al, .an, .forbidden => return false,
            }
        }
        return last_non_nsm == .l or last_non_nsm == .en;
    }
    return false;
}

/// RFC 5893 Bidi Rule for an ASCII-only label in a Bidi domain.
fn checkBidiAscii(s: []const u8) bool {
    if (s.len == 0) return true;
    if (asciiBidiClass(s[0]) != .l) return false;
    const last = asciiBidiClass(s[s.len - 1]);
    return last == .l or last == .en;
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

fn isMark(cp: u21) bool {
    return inRanges(&data.mark_ranges, cp);
}

fn isVirama(cp: u21) bool {
    return inRanges(&data.virama_ranges, cp);
}

fn joinType(cp: u21) data.JoinType {
    if (cp < 0x80) return .U;
    const key: u24 = cp;
    var lo: usize = 0;
    var hi: usize = data.joining_ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = data.joining_ranges[mid];
        if (key < r.start) {
            hi = mid;
        } else if (key > r.end) {
            lo = mid + 1;
        } else {
            return r.kind;
        }
    }
    return .U;
}

fn asciiBidiClass(b: u8) data.BidiClass {
    if ((b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z')) return .l;
    if (b >= '0' and b <= '9') return .en;
    return .other;
}

fn bidiClass(cp: u21) data.BidiClass {
    if (cp < 0x80) return asciiBidiClass(@intCast(cp));
    const key: u24 = cp;
    var lo: usize = 0;
    var hi: usize = data.bidi_ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = data.bidi_ranges[mid];
        if (key < r.start) {
            hi = mid;
        } else if (key > r.end) {
            lo = mid + 1;
        } else {
            return r.class;
        }
    }
    return .l;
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

test "idna: RTL scripts, joiners, Bidi rules, and leading combining marks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "ישראל.com", "xn--4dbrk0ce.com" },
        .{ "xn--4dbrk0ce.com", "xn--4dbrk0ce.com" },
        .{ "مثال.إختبار", "xn--mgbh0fb.xn--kgbechtv" },
        .{ "xn--mgbh0fb.xn--kgbechtv", "xn--mgbh0fb.xn--kgbechtv" },
        .{ "ب\u{200C}ب.com", "xn--ngba799q.com" },
        .{ "\u{0D9A}\u{0DCA}\u{200D}\u{0DBB}.com", "xn--3zc0eybz95j.com" },
        .{ "\u{0915}\u{094D}\u{200C}\u{0915}.com", "xn--11ba1ow90g.com" },
        .{ "\u{0915}\u{094D}\u{200D}\u{0915}.com", "xn--11ba1o090g.com" },
        .{ "a1.ישראל", "a1.xn--4dbrk0ce" },
        .{ "א1.com", "xn--1-zhc.com" },
        .{ "ب\u{0660}.com", "xn--ngb6i.com" },
        .{ "ب\u{06F0}.com", "xn--ngb41b.com" },
    }) |tc| {
        const got = (try toAscii(a, tc[0])) orelse return error.TestUnexpectedNull;
        try testing.expectEqualStrings(tc[1], got);
    }

    // Invalid Bidi, invalid joiners, and leading combining marks must stay rejected.
    for ([_][]const u8{
        "aישראל.com",
        "ישראלa.com",
        "1ישראל.com",
        "1a.ישראל",
        "xn--4dbrk0ce.1a",
        "xn--a-zhc.com",
        "ب\u{0660}\u{06F0}.com",
        "-א.com",
        "א-.com",
        "a\u{200C}b.com",
        "a\u{200D}b.com",
        "docs\u{200C}.python.org",
        "docs\u{200D}.python.org",
        "\u{0627}\u{200C}\u{0628}.com", // Right-joining Alef cannot precede ZWNJ
        "\u{0301}a.com",
        "a.\u{0301}b.com",
    }) |bad| {
        try testing.expect((try toAscii(a, bad)) == null);
    }
}
