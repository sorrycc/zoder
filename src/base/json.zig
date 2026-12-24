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
    try checkDepth(text);
    return std.json.parseFromSliceLeaky(Value, arena, text, .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last });
}

/// Like `parse`, keeping every JSON number as `.number_string` so serialization
/// preserves original spelling (e.g. `1.0`, `1e-5`).
pub fn parsePreserveNumbers(arena: Allocator, text: []const u8) !Value {
    try checkDepth(text);
    return std.json.parseFromSliceLeaky(Value, arena, text, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .use_last,
        .parse_numbers = false,
    });
}

/// Zero-copy parse: unescaped string values and keys borrow directly from
/// `text`, which must outlive the returned Value (e.g. both live in the same arena).
pub fn parseBorrowed(arena: Allocator, text: []const u8) !Value {
    try checkDepth(text);
    return std.json.parseFromSliceLeaky(Value, arena, text, .{ .allocate = .alloc_if_needed, .duplicate_field_behavior = .use_last });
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
