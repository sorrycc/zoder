// Adapted from oi dafb92a, MIT (see THIRD_PARTY_NOTICES.md). Changes: the last of
// several equal object keys wins, as in JavaScript; nesting has a limit.
//! JSON helpers over `std.json.Value`.
//!
//! oi keeps provider-neutral history as dynamic JSON trees: canonical
//! (Anthropic-shaped) messages, tool inputs and wire bodies. Accessors here
//! are total: a missing key or a value of the wrong type yields the default,
//! which is what every caller wants when reading model or client input.
//! Values are allocated in arenas; nothing here frees.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = std.json.Value;
pub const ObjectMap = std.json.ObjectMap;
pub const Array = std.json.Array;

/// Much of the code that reads values is recursive. Nothing real comes close.
const max_depth = 512;

/// Text can come from anywhere, and a few megabytes of `[` would use up the
/// stack later on.
fn checkDepth(text: []const u8) error{TooDeep}!void {
    var depth: usize = 0;
    var quoted = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '\\' => i += @intFromBool(quoted),
        '"' => quoted = !quoted,
        '[', '{' => if (!quoted) {
            depth += 1;
            if (depth > max_depth) return error.TooDeep;
        },
        ']', '}' => if (!quoted) {
            depth -|= 1;
        },
        else => {},
    };
}

pub fn parse(arena: Allocator, text: []const u8) !Value {
    return parseTolerant(arena, text, .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last });
}

/// Like `parse`, keeping every JSON number as `.number_string` so serialization
/// preserves original spelling (e.g. `1.0`, `1e-5`).
pub fn parsePreserveNumbers(arena: Allocator, text: []const u8) !Value {
    return parseTolerant(arena, text, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .use_last,
        .parse_numbers = false,
    });
}

/// Zero-copy parse: unescaped string values and keys borrow directly from
/// `text`, which must outlive the returned Value (e.g. both live in the same arena).
pub fn parseBorrowed(arena: Allocator, text: []const u8) !Value {
    return parseTolerant(arena, text, .{ .allocate = .alloc_if_needed, .duplicate_field_behavior = .use_last });
}

/// Like `parse`, but preserves lone UTF-16 surrogate escapes (`\uD800`..`\uDFFF`)
/// in string values as 3-byte WTF-8 sequences (`ED A0 80`..`ED BF BF`) so a
/// streaming consumer can join halves split across events. Object keys always
/// remain valid UTF-8 (lone surrogates become U+FFFD).
pub fn parsePreservingSurrogates(arena: Allocator, text: []const u8) !Value {
    try checkDepth(text);
    const opts: std.json.ParseOptions = .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last };
    return std.json.parseFromSliceLeaky(Value, arena, text, opts) catch |e| {
        if (e != error.SyntaxError) return e;
        const rewritten = (try rewriteLoneSurrogates(arena, text, .stuff_nul)) orelse return e;
        var v = try std.json.parseFromSliceLeaky(Value, arena, rewritten, opts);
        try unstuffValue(arena, &v);
        return v;
    };
}

fn parseTolerant(arena: Allocator, text: []const u8, opts: std.json.ParseOptions) !Value {
    try checkDepth(text);
    return std.json.parseFromSliceLeaky(Value, arena, text, opts) catch |e| {
        if (e != error.SyntaxError) return e;
        const fixed = (try rewriteLoneSurrogates(arena, text, .replace_fffd)) orelse return e;
        return std.json.parseFromSliceLeaky(Value, arena, fixed, opts);
    };
}

const RewriteMode = enum { replace_fffd, stuff_nul };

fn parseHex4(s: []const u8) ?u16 {
    if (s.len < 4) return null;
    var v: u16 = 0;
    inline for (0..4) |k| {
        const d: u16 = switch (s[k]) {
            '0'...'9' => s[k] - '0',
            'a'...'f' => s[k] - 'a' + 10,
            'A'...'F' => s[k] - 'A' + 10,
            else => return null,
        };
        v = (v << 4) | d;
    }
    return v;
}

fn isValidSurrogatePairAt(text: []const u8, i: usize, code1: u16) bool {
    if (!std.unicode.utf16IsHighSurrogate(code1)) return false;
    if (i + 12 > text.len or text[i + 6] != '\\' or text[i + 7] != 'u') return false;
    const code2 = parseHex4(text[i + 8 ..]) orelse return false;
    return std.unicode.utf16IsLowSurrogate(code2);
}

fn hasLoneSurrogateEscape(text: []const u8) bool {
    var in_string = false;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (!in_string) {
            if (c == '"') in_string = true;
            i += 1;
            continue;
        }
        if (c == '"') {
            in_string = false;
            i += 1;
            continue;
        }
        if (c != '\\') {
            i += 1;
            continue;
        }
        if (i + 1 >= text.len) return false;
        if (text[i + 1] != 'u') {
            i += 2;
            continue;
        }
        const code1 = parseHex4(text[i + 2 ..]) orelse {
            i += 2;
            continue;
        };
        if (std.unicode.utf16IsHighSurrogate(code1)) {
            if (isValidSurrogatePairAt(text, i, code1)) {
                i += 12;
                continue;
            }
            return true;
        }
        if (std.unicode.utf16IsLowSurrogate(code1)) return true;
        i += 6;
    }
    return false;
}

/// Rewrites unpaired `\uD800`..`\uDFFF` escapes inside JSON string literals.
/// Returns `null` without allocating if `text` contains no unpaired surrogate escapes.
fn rewriteLoneSurrogates(arena: Allocator, text: []const u8, comptime mode: RewriteMode) Allocator.Error!?[]const u8 {
    if (!hasLoneSurrogateEscape(text)) return null;
    const cap = if (mode == .replace_fffd) text.len else text.len + 16;
    var out: std.ArrayList(u8) = try .initCapacity(arena, cap);
    var in_string = false;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (!in_string) {
            if (c == '"') in_string = true;
            try out.append(arena, c);
            i += 1;
            continue;
        }
        if (c == '"') {
            in_string = false;
            try out.append(arena, c);
            i += 1;
            continue;
        }
        if (c != '\\') {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        if (i + 1 >= text.len) {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        if (text[i + 1] != 'u') {
            try out.appendSlice(arena, text[i .. i + 2]);
            i += 2;
            continue;
        }
        const code1 = parseHex4(text[i + 2 ..]) orelse {
            try out.appendSlice(arena, text[i .. i + 2]);
            i += 2;
            continue;
        };
        if (mode == .stuff_nul and code1 == 0) {
            try out.appendSlice(arena, "\\u00000");
            i += 6;
            continue;
        }
        if (std.unicode.utf16IsHighSurrogate(code1)) {
            if (isValidSurrogatePairAt(text, i, code1)) {
                try out.appendSlice(arena, text[i .. i + 12]);
                i += 12;
                continue;
            }
            if (mode == .replace_fffd) {
                try out.appendSlice(arena, "\\ufffd");
            } else {
                var buf: [10]u8 = undefined;
                const tag = std.fmt.bufPrint(&buf, "\\u0000{x:0>4}", .{code1}) catch unreachable;
                try out.appendSlice(arena, tag);
            }
            i += 6;
            continue;
        }
        if (std.unicode.utf16IsLowSurrogate(code1)) {
            if (mode == .replace_fffd) {
                try out.appendSlice(arena, "\\ufffd");
            } else {
                var buf: [10]u8 = undefined;
                const tag = std.fmt.bufPrint(&buf, "\\u0000{x:0>4}", .{code1}) catch unreachable;
                try out.appendSlice(arena, tag);
            }
            i += 6;
            continue;
        }
        try out.appendSlice(arena, text[i .. i + 6]);
        i += 6;
    }
    return out.items;
}

/// Encodes a UTF-16 surrogate code unit (`0xD800`..`0xDFFF`) as 3-byte WTF-8.
pub fn encodeWtf8Surrogate(unit: u16) [3]u8 {
    std.debug.assert(unit >= 0xD800 and unit <= 0xDFFF);
    return .{
        0xED,
        @intCast(0x80 | ((unit >> 6) & 0x3F)),
        @intCast(0x80 | (unit & 0x3F)),
    };
}

/// Decodes a 3-byte WTF-8 surrogate at the start of `s`, or null.
pub fn decodeWtf8Surrogate(s: []const u8) ?u16 {
    if (s.len < 3 or s[0] != 0xED) return null;
    if (s[1] < 0xA0 or s[1] > 0xBF) return null;
    if (s[2] < 0x80 or s[2] > 0xBF) return null;
    return (@as(u16, 0xD) << 12) | (@as(u16, s[1] & 0x3F) << 6) | @as(u16, s[2] & 0x3F);
}

/// Whether `s` contains any 3-byte WTF-8 lone surrogate sequence.
pub fn hasWtf8Surrogate(s: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, s, i, 0xED)) |pos| {
        if (decodeWtf8Surrogate(s[pos..]) != null) return true;
        i = pos + 1;
    }
    return false;
}

/// Joins split UTF-16 surrogate halves across chunks and converts any unpaired
/// surrogate into U+FFFD so emitted slices are always valid UTF-8.
pub const SurrogateJoiner = struct {
    pending_high: ?u16 = null,

    pub fn push(j: *SurrogateJoiner, arena: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
        if (s.len == 0) return;
        if (j.pending_high == null and !hasWtf8Surrogate(s)) {
            try out.appendSlice(arena, s);
            return;
        }
        var i: usize = 0;
        if (j.pending_high) |hi| {
            j.pending_high = null;
            if (decodeWtf8Surrogate(s)) |u| {
                if (std.unicode.utf16IsLowSurrogate(u)) {
                    var buf: [4]u8 = undefined;
                    const cp = std.unicode.utf16DecodeSurrogatePair(&.{ hi, u }) catch unreachable;
                    const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                    try out.appendSlice(arena, buf[0..n]);
                    i = 3;
                } else {
                    try out.appendSlice(arena, "\u{FFFD}");
                }
            } else {
                try out.appendSlice(arena, "\u{FFFD}");
            }
        }
        while (i < s.len) {
            const pos = std.mem.findScalarPos(u8, s, i, 0xED) orelse {
                try out.appendSlice(arena, s[i..]);
                return;
            };
            const u = decodeWtf8Surrogate(s[pos..]) orelse {
                try out.appendSlice(arena, s[i .. pos + 1]);
                i = pos + 1;
                continue;
            };
            if (pos > i) try out.appendSlice(arena, s[i..pos]);
            i = pos + 3;
            if (std.unicode.utf16IsHighSurrogate(u)) {
                if (i == s.len) {
                    j.pending_high = u;
                    return;
                }
                if (decodeWtf8Surrogate(s[i..])) |lo| {
                    if (std.unicode.utf16IsLowSurrogate(lo)) {
                        var buf: [4]u8 = undefined;
                        const cp = std.unicode.utf16DecodeSurrogatePair(&.{ u, lo }) catch unreachable;
                        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                        try out.appendSlice(arena, buf[0..n]);
                        i += 3;
                        continue;
                    }
                }
                try out.appendSlice(arena, "\u{FFFD}");
            } else {
                try out.appendSlice(arena, "\u{FFFD}");
            }
        }
    }

    pub fn flush(j: *SurrogateJoiner, arena: Allocator, out: *std.ArrayList(u8)) Allocator.Error!bool {
        if (j.pending_high == null) return false;
        j.pending_high = null;
        try out.appendSlice(arena, "\u{FFFD}");
        return true;
    }
};

/// Collapses any adjacent WTF-8 surrogate pairs in `s` into valid UTF-8 and
/// replaces any remaining lone surrogate with U+FFFD. Returns `s` untouched
/// without allocating when it contains no WTF-8 surrogates.
pub fn sanitizeWtf8(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (!hasWtf8Surrogate(s)) return s;
    var j: SurrogateJoiner = .{};
    var out: std.ArrayList(u8) = try .initCapacity(arena, s.len);
    try j.push(arena, &out, s);
    _ = try j.flush(arena, &out);
    return out.items;
}

/// Recursively sanitizes any WTF-8 surrogates inside `v` into valid UTF-8.
pub fn sanitizeValue(arena: Allocator, v: Value) Allocator.Error!Value {
    if (!valueHasWtf8(v)) return v;
    return sanitizeValueInner(arena, v);
}

fn sanitizeValueInner(arena: Allocator, v: Value) Allocator.Error!Value {
    return switch (v) {
        .string => |s| .{ .string = try sanitizeWtf8(arena, s) },
        .array => |xs| blk: {
            var out = try Array.initCapacity(arena, xs.items.len);
            for (xs.items) |x| out.appendAssumeCapacity(try sanitizeValueInner(arena, x));
            break :blk .{ .array = out };
        },
        .object => |o| blk: {
            var out: ObjectMap = .empty;
            try out.ensureTotalCapacity(arena, o.count());
            for (o.keys(), o.values()) |k, val| {
                try out.put(arena, try sanitizeWtf8(arena, k), try sanitizeValueInner(arena, val));
            }
            break :blk .{ .object = out };
        },
        else => v,
    };
}

fn valueHasWtf8(v: Value) bool {
    return switch (v) {
        .string => |s| hasWtf8Surrogate(s),
        .array => |xs| blk: {
            for (xs.items) |x| if (valueHasWtf8(x)) break :blk true;
            break :blk false;
        },
        .object => |o| blk: {
            for (o.keys(), o.values()) |k, val| {
                if (hasWtf8Surrogate(k) or valueHasWtf8(val)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn unstuffString(arena: Allocator, s: []const u8, comptime preserve_surrogates: bool) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, s, 0) == null) return s;
    var out: std.ArrayList(u8) = try .initCapacity(arena, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const pos = std.mem.findScalarPos(u8, s, i, 0) orelse {
            try out.appendSlice(arena, s[i..]);
            break;
        };
        if (pos > i) try out.appendSlice(arena, s[i..pos]);
        if (pos + 1 < s.len and s[pos + 1] == '0') {
            try out.append(arena, 0);
            i = pos + 2;
        } else if (pos + 5 <= s.len) {
            if (parseHex4(s[pos + 1 .. pos + 5])) |u| {
                if (u >= 0xD800 and u <= 0xDFFF) {
                    if (preserve_surrogates) {
                        const bytes = encodeWtf8Surrogate(u);
                        try out.appendSlice(arena, &bytes);
                    } else {
                        try out.appendSlice(arena, "\u{FFFD}");
                    }
                    i = pos + 5;
                    continue;
                }
            }
            try out.append(arena, 0);
            i = pos + 1;
        } else {
            try out.append(arena, 0);
            i = pos + 1;
        }
    }
    return out.items;
}

fn unstuffValue(arena: Allocator, v: *Value) Allocator.Error!void {
    switch (v.*) {
        .string => |*s| s.* = try unstuffString(arena, s.*, true),
        .array => |*a| for (a.items) |*x| try unstuffValue(arena, x),
        .object => |*o| {
            var key_needs_unstuff = false;
            for (o.keys()) |k| if (std.mem.findScalar(u8, k, 0) != null) {
                key_needs_unstuff = true;
                break;
            };
            if (!key_needs_unstuff) {
                for (o.values()) |*val| try unstuffValue(arena, val);
                return;
            }
            var rebuilt: ObjectMap = .empty;
            try rebuilt.ensureTotalCapacity(arena, o.count());
            for (o.keys(), o.values()) |k, val| {
                var next_val = val;
                try unstuffValue(arena, &next_val);
                try rebuilt.put(arena, try unstuffString(arena, k, false), next_val);
            }
            o.* = rebuilt;
        },
        else => {},
    }
}

pub fn parseBorrowedOrNull(arena: Allocator, text: []const u8) ?Value {
    return parseBorrowed(arena, text) catch null;
}

/// Like `parse`, but an unparsable document is `null`.
pub fn parseOrNull(arena: Allocator, text: []const u8) ?Value {
    return parse(arena, text) catch null;
}

pub fn get(v: Value, key: []const u8) ?Value {
    return switch (v) {
        .object => |o| o.get(key),
        else => null,
    };
}

pub fn str(v: Value, key: []const u8) []const u8 {
    return strOr(v, key, "");
}

pub fn strOr(v: Value, key: []const u8, default: []const u8) []const u8 {
    const x = get(v, key) orelse return default;
    return switch (x) {
        .string => |s| s,
        else => default,
    };
}

pub fn int(v: Value, key: []const u8) i64 {
    return intOr(v, key, 0);
}

pub fn intOr(v: Value, key: []const u8, default: i64) i64 {
    const x = get(v, key) orelse return default;
    return switch (x) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f)) @intFromFloat(std.math.clamp(f, -9e18, 9e18)) else default,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch default,
        else => default,
    };
}

pub fn float(v: Value, key: []const u8) f64 {
    const x = get(v, key) orelse return 0;
    return switch (x) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}

pub fn boolean(v: Value, key: []const u8) bool {
    return boolOr(v, key, false);
}

pub fn boolOr(v: Value, key: []const u8, default: bool) bool {
    const x = get(v, key) orelse return default;
    return switch (x) {
        .bool => |b| b,
        else => default,
    };
}

/// The array at `key`, or an empty slice.
pub fn arr(v: Value, key: []const u8) []Value {
    const x = get(v, key) orelse return &.{};
    return switch (x) {
        .array => |a| a.items,
        else => &.{},
    };
}

pub fn isObject(v: Value) bool {
    return v == .object;
}

pub fn asStr(v: Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn items(v: Value) []Value {
    return switch (v) {
        .array => |a| a.items,
        else => &.{},
    };
}

// ---- construction -----------------------------------------------------------

pub fn emptyObject() Value {
    return .{ .object = .empty };
}

pub fn emptyArray(arena: Allocator) Value {
    return .{ .array = Array.init(arena) };
}

/// Builds an object from an anonymous struct literal, e.g.
/// `object(a, .{ .type = "text", .text = s })`. Field values may be strings,
/// integers, floats, bools, `Value`s, nested anonymous structs, or tuples
/// (`.{ "a", "b" }`, which become arrays). Optional
/// fields that are `null` are skipped.
pub fn object(arena: Allocator, fields: anytype) Allocator.Error!Value {
    var o: ObjectMap = .empty;
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        const fv = @field(fields, name);
        if (@typeInfo(@TypeOf(fv)) == .optional) {
            if (fv) |x| try o.put(arena, name, try from(arena, x));
        } else {
            try o.put(arena, name, try from(arena, fv));
        }
    }
    return .{ .object = o };
}

/// Converts a Zig value to a `Value` (see `object`).
pub fn from(arena: Allocator, x: anytype) Allocator.Error!Value {
    const T = @TypeOf(x);
    if (T == Value) return x;
    switch (@typeInfo(T)) {
        .bool => return .{ .bool = x },
        .int, .comptime_int => return .{ .integer = @intCast(x) },
        .float, .comptime_float => return .{ .float = @floatCast(x) },
        .null => return .null,
        .optional => return if (x) |y| from(arena, y) else .null,
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) return .{ .string = x };
            if (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8)
                return .{ .string = x };
            if (p.size == .slice) {
                var a = try Array.initCapacity(arena, x.len);
                for (x) |e| a.appendAssumeCapacity(try from(arena, e));
                return .{ .array = a };
            }
            @compileError("json.from: unsupported pointer type " ++ @typeName(T));
        },
        .@"struct" => |s| {
            if (!s.is_tuple) return object(arena, x);
            // `.{ "a", "b" }` is a JSON array, not {"0":"a","1":"b"}.
            var a = try Array.initCapacity(arena, s.field_names.len);
            inline for (s.field_names) |name| a.appendAssumeCapacity(try from(arena, @field(x, name)));
            return .{ .array = a };
        },
        else => @compileError("json.from: unsupported type " ++ @typeName(T)),
    }
}

/// Sets `key` on an object value in place.
pub fn put(arena: Allocator, o: *Value, key: []const u8, x: Value) Allocator.Error!void {
    try o.object.put(arena, key, x);
}

/// Appends to an array value in place.
pub fn push(a: *Value, x: Value) Allocator.Error!void {
    try a.array.append(x);
}

/// Shallow copy of an object without oi's private `_`-prefixed annotations.
pub fn withoutPrivate(arena: Allocator, v: Value) Allocator.Error!Value {
    const o = switch (v) {
        .object => |o| o,
        else => return v,
    };
    var out: ObjectMap = .empty;
    var it = o.iterator();
    while (it.next()) |e| {
        if (!std.mem.startsWith(u8, e.key_ptr.*, "_")) try out.put(arena, e.key_ptr.*, e.value_ptr.*);
    }
    return .{ .object = out };
}

/// Shallow copy of an object (so callers can add keys without touching the original).
pub fn shallowCopy(arena: Allocator, v: Value) Allocator.Error!Value {
    return switch (v) {
        .object => |o| .{ .object = try o.clone(arena) },
        else => v,
    };
}

pub fn hasPrivate(v: Value) bool {
    const o = switch (v) {
        .object => |o| o,
        else => return false,
    };
    for (o.keys()) |k| if (std.mem.startsWith(u8, k, "_")) return true;
    return false;
}

/// Deep copy into `gpa`-or-arena memory (strings included).
pub fn clone(a: Allocator, v: Value) Allocator.Error!Value {
    return switch (v) {
        .null, .bool, .integer, .float => v,
        .number_string => |s| .{ .number_string = try a.dupe(u8, s) },
        .string => |s| .{ .string = try a.dupe(u8, s) },
        .array => |xs| blk: {
            var out = try Array.initCapacity(a, xs.items.len);
            for (xs.items) |x| out.appendAssumeCapacity(try clone(a, x));
            break :blk .{ .array = out };
        },
        .object => |o| blk: {
            var out: ObjectMap = .empty;
            try out.ensureTotalCapacity(a, o.count());
            var it = o.iterator();
            while (it.next()) |e| out.putAssumeCapacity(try a.dupe(u8, e.key_ptr.*), try clone(a, e.value_ptr.*));
            break :blk .{ .object = out };
        },
    };
}

// ---- serialization ----------------------------------------------------------

pub const WriteOptions = struct {
    /// Object keys in byte order. Keeps request prefixes byte-stable no
    /// matter how an object was assembled (prompt caching).
    sort_keys: bool = true,
    /// Pretty-print with `indent` per nesting level (config files, notebooks).
    pretty: bool = false,
    /// Indentation unit per nesting level when `pretty` is true.
    indent: []const u8 = "  ",
};

pub fn write(w: *std.Io.Writer, v: Value, opts: WriteOptions) std.Io.Writer.Error!void {
    return writeIndented(w, v, opts, 0);
}

fn writeIndented(w: *std.Io.Writer, v: Value, opts: WriteOptions, depth: usize) std.Io.Writer.Error!void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| try writeFloat(w, f),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try writeString(w, s),
        .array => |a| {
            if (a.items.len == 0) return w.writeAll("[]");
            try w.writeByte('[');
            for (a.items, 0..) |x, i| {
                if (i > 0) try w.writeByte(',');
                try newline(w, opts, depth + 1);
                try writeIndented(w, x, opts, depth + 1);
            }
            try newline(w, opts, depth);
            try w.writeByte(']');
        },
        .object => |o| {
            if (o.count() == 0) return w.writeAll("{}");
            try w.writeByte('{');
            var order_buf: [256]usize = undefined;
            var heap_order: ?[]usize = null;
            defer if (heap_order) |h| std.heap.page_allocator.free(h);
            const order: []usize = if (o.count() <= order_buf.len) order_buf[0..o.count()] else blk: {
                heap_order = std.heap.page_allocator.alloc(usize, o.count()) catch return error.WriteFailed;
                break :blk heap_order.?;
            };
            for (order, 0..) |*x, i| x.* = i;
            if (opts.sort_keys) {
                const keys = o.keys();
                std.mem.sortUnstable(usize, order, keys, struct {
                    fn lt(ks: [][]const u8, a: usize, b: usize) bool {
                        return std.mem.lessThan(u8, ks[a], ks[b]);
                    }
                }.lt);
            }
            for (order, 0..) |idx, i| {
                if (i > 0) try w.writeByte(',');
                try newline(w, opts, depth + 1);
                try writeString(w, o.keys()[idx]);
                try w.writeAll(if (opts.pretty) ": " else ":");
                try writeIndented(w, o.values()[idx], opts, depth + 1);
            }
            try newline(w, opts, depth);
            try w.writeByte('}');
        },
    }
}

fn newline(w: *std.Io.Writer, opts: WriteOptions, depth: usize) !void {
    if (!opts.pretty) return;
    try w.writeByte('\n');
    for (0..depth) |_| try w.writeAll(opts.indent);
}

fn writeFloat(w: *std.Io.Writer, f: f64) !void {
    if (!std.math.isFinite(f)) return w.writeAll("null");
    if (f == @trunc(f) and @abs(f) < 1e15) return w.print("{d}.0", .{@as(i64, @intFromFloat(f))});
    try w.print("{d}", .{f});
}

/// Writes `s` as a JSON string literal. Invalid UTF-8 becomes U+FFFD, and
/// U+2028/U+2029 are escaped so the output is also a valid JS literal.
pub fn writeString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        // Fast-path contiguous safe printable ASCII runs (100% of base64 & most keys/text).
        const run_start = i;
        while (i < s.len) {
            const ch = s[i];
            if (ch >= 0x20 and ch <= 0x7e and ch != '"' and ch != '\\') {
                i += 1;
            } else break;
        }
        if (i > run_start) {
            try w.writeAll(s[run_start..i]);
            if (i >= s.len) break;
        }
        const c = s[i];
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{c}),
            else => {
                if (decodeWtf8Surrogate(s[i..]) != null) {
                    try w.writeAll("\u{FFFD}");
                    i += 3;
                    continue;
                }
                const n = std.unicode.utf8ByteSequenceLength(c) catch {
                    try w.writeAll("\u{FFFD}");
                    i += 1;
                    continue;
                };
                if (i + n > s.len) {
                    try w.writeAll("\u{FFFD}");
                    i += 1;
                    continue;
                }
                const cp = std.unicode.utf8Decode(s[i..][0..n]) catch {
                    try w.writeAll("\u{FFFD}");
                    i += 1;
                    continue;
                };
                if (cp == 0x2028 or cp == 0x2029) {
                    try w.print("\\u{x:0>4}", .{cp});
                } else {
                    try w.writeAll(s[i..][0..n]);
                }
                i += n;
                continue;
            },
        }
        i += 1;
    }
    try w.writeByte('"');
}

/// Deep structural equality matching JSON / JS `isDeepStrictEqual` semantics.
pub fn eql(a: Value, b: Value) bool {
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and x == b.bool,
        .integer => |x| switch (b) {
            .integer => |y| x == y,
            .float => |y| intFloatEql(x, y),
            else => false,
        },
        .float => |x| switch (b) {
            .float => |y| x == y,
            .integer => |y| intFloatEql(y, x),
            else => false,
        },
        .number_string => |x| b == .number_string and std.mem.eql(u8, x, b.number_string),
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (b != .array or x.items.len != b.array.items.len) break :blk false;
            for (x.items, b.array.items) |ai, bi| {
                if (!eql(ai, bi)) break :blk false;
            }
            break :blk true;
        },
        .object => |x| blk: {
            if (b != .object or x.count() != b.object.count()) break :blk false;
            for (x.keys(), x.values()) |k, av| {
                const bv = b.object.get(k) orelse break :blk false;
                if (!eql(av, bv)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn intFloatEql(i: i64, f: f64) bool {
    if (!std.math.isFinite(f) or @trunc(f) != f) return false;
    const as_f: f64 = @floatFromInt(i);
    if (as_f != f) return false;
    // Avoid false equality beyond f64's exact integer precision (2^53).
    return i >= -(1 << 53) and i <= (1 << 53);
}

/// Zero-allocation byte length of `stringify(v)`.
pub fn encodedLen(v: Value) usize {
    var discard_buf: [256]u8 = undefined;
    var disc: std.Io.Writer.Discarding = .init(&discard_buf);
    write(&disc.writer, v, .{ .sort_keys = false }) catch {};
    return @intCast(disc.fullCount());
}

/// Zero-allocation Wyhash of canonical (sorted-key) `stringify(v)`.
pub fn hashValue(v: Value, seed: u64) u64 {
    const HashWriter = struct {
        hasher: std.hash.Wyhash,
        writer: std.Io.Writer,

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("writer", w);
            if (w.end > 0) {
                self.hasher.update(w.buffer[0..w.end]);
                w.end = 0;
            }
            var n: usize = 0;
            if (data.len > 0) {
                for (data[0 .. data.len - 1]) |chunk| {
                    self.hasher.update(chunk);
                    n += chunk.len;
                }
                const last = data[data.len - 1];
                for (0..splat) |_| {
                    self.hasher.update(last);
                    n += last.len;
                }
            }
            return n;
        }
    };
    var buf: [512]u8 = undefined;
    var hw: HashWriter = .{
        .hasher = std.hash.Wyhash.init(seed),
        .writer = .{
            .vtable = &.{ .drain = HashWriter.drain },
            .buffer = &buf,
        },
    };
    write(&hw.writer, v, .{}) catch {};
    if (hw.writer.end > 0) hw.hasher.update(hw.writer.buffer[0..hw.writer.end]);
    return hw.hasher.final();
}

/// Serializes a `Value` (sorted keys).
pub fn stringify(a: Allocator, v: Value) Allocator.Error![]u8 {
    return stringifyOpts(a, v, .{});
}

pub fn stringifyOpts(a: Allocator, v: Value, opts: WriteOptions) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    write(&aw.writer, v, opts) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// `s` as a JSON string literal.
pub fn quote(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    writeString(&aw.writer, s) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// Formatter: `{f}` with `json.fmtString(s)` writes `s` as a JSON literal.
pub fn fmtString(s: []const u8) std.fmt.Alt([]const u8, formatString) {
    return .{ .data = s };
}

fn formatString(s: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    return writeString(w, s);
}

/// Formatter for a whole `Value` (sorted keys).
pub fn fmtValue(v: Value) std.fmt.Alt(Value, formatValue) {
    return .{ .data = v };
}

fn formatValue(v: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
    return write(w, v, .{});
}

test "json: eql compares nested values independent of key order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = parseOrNull(a, "{\"a\":1,\"b\":[true,null,\"hi\",{\"y\":2,\"x\":3}]}").?;
    const y = parseOrNull(a, "{\"b\":[true,null,\"hi\",{\"x\":3,\"y\":2.0}],\"a\":1}").?;
    const z = parseOrNull(a, "{\"a\":1,\"b\":[true,null,\"hi\",{\"x\":3,\"y\":4}]}").?;
    try std.testing.expect(eql(x, y));
    try std.testing.expect(!eql(x, z));
    try std.testing.expect(!eql(.{ .integer = 1 }, .{ .string = "1" }));
}

test "json: nesting has a limit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deep: [2 * max_depth + 2]u8 = @as([max_depth + 1]u8, @splat('[')) ++ @as([max_depth + 1]u8, @splat(']'));
    try std.testing.expect(parseOrNull(a, &deep) == null and parseBorrowedOrNull(a, &deep) == null);
    try std.testing.expect(parseOrNull(a, deep[1 .. deep.len - 1]) != null);
    const text = "\"[\\\"" ++ deep[0..max_depth] ++ "\"";
    try std.testing.expect(parseOrNull(a, text).? == .string);
}

test "accessors are total" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try parse(a, "{\"s\":\"x\",\"n\":3,\"f\":2.5,\"b\":true,\"a\":[1,2]}");
    try std.testing.expectEqualStrings("x", str(v, "s"));
    try std.testing.expectEqualStrings("", str(v, "n"));
    try std.testing.expectEqual(@as(i64, 3), int(v, "n"));
    try std.testing.expectEqual(@as(i64, 2), int(v, "f"));
    try std.testing.expect(boolean(v, "b"));
    try std.testing.expectEqual(@as(usize, 2), arr(v, "a").len);
    try std.testing.expectEqual(@as(usize, 0), arr(v, "missing").len);
}

test "sorted, escaped output" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try object(a, .{ .z = "a\"b\n", .a = 1, .m = .{ .k = true }, .f = 2.0 });
    try std.testing.expectEqualStrings("{\"a\":1,\"f\":2.0,\"m\":{\"k\":true},\"z\":\"a\\\"b\\n\"}", try stringify(a, v));
    try std.testing.expectEqualStrings("\"\\u2028\\u0001\"", try quote(a, "\u{2028}\x01"));
}

test "tuples become arrays" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try object(a, .{ .@"enum" = .{ "fresh", "fork" }, .required = .{"task"}, .m = .{ 1, .{ .k = true } } });
    try std.testing.expectEqualStrings("{\"enum\":[\"fresh\",\"fork\"],\"m\":[1,{\"k\":true}],\"required\":[\"task\"]}", try stringify(a, v));
}

test "json: lone surrogates become U+FFFD in parse, parseBorrowed, and parsePreserveNumbers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Lone high, lone low, valid pair, high+high+low, uppercase, escaped backslash, Hangul 힣 (ED 9E A3).
    const doc =
        \\{"hi":"a\ud83db","lo":"c\ude00d","pair":"\ud83d\ude00","hhl":"\uD83D\uD83D\uDE00","esc":"\\ud83d","bs":"\\\ud83d","hangul":"\ud83d힣","num":1.0,"\ud83d":"key"}
    ;
    for ([_]Value{
        try parse(a, doc),
        try parseBorrowed(a, doc),
        try parsePreserveNumbers(a, doc),
    }) |v| {
        try std.testing.expectEqualStrings("a\u{FFFD}b", str(v, "hi"));
        try std.testing.expectEqualStrings("c\u{FFFD}d", str(v, "lo"));
        try std.testing.expectEqualStrings("😀", str(v, "pair"));
        try std.testing.expectEqualStrings("\u{FFFD}😀", str(v, "hhl"));
        try std.testing.expectEqualStrings("\\ud83d", str(v, "esc"));
        try std.testing.expectEqualStrings("\\\u{FFFD}", str(v, "bs"));
        try std.testing.expectEqualStrings("\u{FFFD}힣", str(v, "hangul"));
        try std.testing.expectEqualStrings("key", str(v, "\u{FFFD}"));
    }
    const preserved = try parsePreserveNumbers(a, doc);
    try std.testing.expectEqualStrings("1.0", get(preserved, "num").?.number_string);
}

test "json: parsePreservingSurrogates keeps WTF-8 halves and literal NULs distinct" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const v = try parsePreservingSurrogates(a, "{\"s\":\"\\u0000\\ud83d\\u0000d83d\\ude00\",\"\\ud83d\":\"k\"}");
    const s = str(v, "s");
    const want = "\x00" ++ encodeWtf8Surrogate(0xD83D) ++ "\x00d83d" ++ encodeWtf8Surrogate(0xDE00);
    try std.testing.expectEqualStrings(want, s);
    try std.testing.expectEqualStrings("k", str(v, "\u{FFFD}"));

    // writeString turns a 3-byte WTF-8 surrogate into one U+FFFD, not three, and keeps Hangul intact.
    const quoted = try quote(a, &encodeWtf8Surrogate(0xD83D) ++ "힣");
    try std.testing.expectEqualStrings("\"\u{FFFD}힣\"", quoted);
}

test "json: broken JSON still fails even alongside lone surrogates" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{
        "\"\\u\"",
        "\"\\ud83\"",
        "\"\\ud83g\"",
        "\"\\ud83d\\\"",
        "{\"a\":\"\\ud83d\",}",
        "{\"a\":\"\\ud83d\" \"b\":1}",
        "{\"a\":\"\\ud83d\\x\"}",
        "{\"a\":\"\\ud83d\n\"}",
        "\\ud83d",
        "{\"a\":\"\\ud83d\x00\"}",
    }) |bad| {
        try std.testing.expect(parse(a, bad) == error.SyntaxError or parse(a, bad) == error.UnexpectedEndOfInput or parse(a, bad) == error.UnexpectedToken);
        try std.testing.expect(parsePreservingSurrogates(a, bad) == error.SyntaxError or parsePreservingSurrogates(a, bad) == error.UnexpectedEndOfInput or parsePreservingSurrogates(a, bad) == error.UnexpectedToken);
    }
}

test "json: SurrogateJoiner joins across chunks and flushes lone halves" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const hi = encodeWtf8Surrogate(0xD83D);
    const lo1 = encodeWtf8Surrogate(0xDE00);
    const lo2 = encodeWtf8Surrogate(0xDE01);

    // Split pair with empty chunk, chained split, high+high+low, Hangul after pending high, trailing high.
    var j: SurrogateJoiner = .{};
    var out: std.ArrayList(u8) = .empty;
    try j.push(a, &out, "hi " ++ &hi);
    try std.testing.expectEqualStrings("hi ", out.items);
    try j.push(a, &out, "");
    try j.push(a, &out, &lo1 ++ &hi);
    try std.testing.expectEqualStrings("hi 😀", out.items);
    try j.push(a, &out, &lo2 ++ &hi);
    try std.testing.expectEqualStrings("hi 😀😁", out.items);
    try j.push(a, &out, &hi);
    try std.testing.expectEqualStrings("hi 😀😁\u{FFFD}", out.items);
    try j.push(a, &out, &lo1 ++ &hi);
    try std.testing.expectEqualStrings("hi 😀😁\u{FFFD}😀", out.items);
    try j.push(a, &out, "힣" ++ &hi);
    try std.testing.expectEqualStrings("hi 😀😁\u{FFFD}😀\u{FFFD}힣", out.items);
    try std.testing.expect(try j.flush(a, &out));
    try std.testing.expectEqualStrings("hi 😀😁\u{FFFD}😀\u{FFFD}힣\u{FFFD}", out.items);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.items));
}
