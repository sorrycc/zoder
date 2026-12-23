//! Input schemas of MCP tools: names of properties that model APIs refuse are
//! replaced for the model and put back for the server, and arguments of the
//! wrong type are repaired. Follows QC `core/mcp/mcp-schema-sanitizer.ts` and
//! `core/utils/coerceArgs.ts`. Pure.

const std = @import("std");
const json = @import("../base/json.zig");
const Allocator = std.mem.Allocator;

const max_key = 64;
/// A schema from a server can be nested without end.
const max_depth = 64;

pub const Renamed = struct { new: []const u8, original: []const u8 };
pub const Sanitized = struct {
    schema: json.Value,
    /// Only the names that changed.
    renamed: []const Renamed = &.{},
};

fn validKey(s: []const u8) bool {
    if (s.len == 0 or s.len > max_key) return false;
    for (s) |ch| if (!keyChar(ch)) return false;
    return true;
}

fn keyChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.' or ch == '-';
}

/// `schema` is what the server sent. The result is a new object where it
/// changed, and shares the rest.
pub fn sanitize(a: Allocator, schema: json.Value) Allocator.Error!Sanitized {
    if (schema != .object) return .{ .schema = try json.object(a, .{ .type = "object", .properties = json.emptyObject() }) };
    const properties = json.get(schema, "properties") orelse .null;
    if (properties != .object) {
        if (!std.mem.eql(u8, json.str(schema, "type"), "object")) return .{ .schema = schema };
        return .{ .schema = try prune(a, schema, json.emptyObject()) };
    }
    var used: std.StringHashMapUnmanaged(void) = .empty;
    for (properties.object.keys()) |k| if (validKey(k)) try used.put(a, k, {});
    if (used.count() == properties.object.count()) return .{ .schema = try prune(a, schema, properties) };

    var renamed: std.ArrayList(Renamed) = .empty;
    var fresh = json.emptyObject();
    for (properties.object.keys(), properties.object.values()) |k, v| {
        const name = if (validKey(k)) k else try unused(a, &used, k);
        if (name.ptr != k.ptr) try renamed.append(a, .{ .new = name, .original = k });
        try json.put(a, &fresh, name, v);
    }
    var out = try json.shallowCopy(a, schema);
    try json.put(a, &out, "properties", fresh);
    const required = json.get(schema, "required") orelse .null;
    if (required == .array) {
        var list = json.emptyArray(a);
        for (required.array.items) |r| try json.push(&list, if (r == .string) .{ .string = newName(renamed.items, r.string) } else r);
        try json.put(a, &out, "required", list);
    }
    return .{ .schema = try prune(a, out, fresh), .renamed = renamed.items };
}

fn newName(renamed: []const Renamed, original: []const u8) []const u8 {
    for (renamed) |r| if (std.mem.eql(u8, r.original, original)) return r.new;
    return original;
}

/// A valid name for `key` that no other property has.
fn unused(a: Allocator, used: *std.StringHashMapUnmanaged(void), key: []const u8) Allocator.Error![]const u8 {
    var base: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < key.len and base.items.len < max_key) {
        const n = std.unicode.utf8ByteSequenceLength(key[i]) catch 1;
        try base.append(a, if (n == 1 and keyChar(key[i])) key[i] else '_');
        // Characters outside the basic plane count twice in JavaScript, but
        // its loop sees them once.
        i += n;
    }
    if (base.items.len == 0) try base.append(a, '_');
    var name: []const u8 = base.items;
    var n: usize = 1;
    while (used.contains(name)) : (n += 1) {
        const suffix = try std.fmt.allocPrint(a, "_{d}", .{n});
        name = try std.mem.concat(a, u8, &.{ base.items[0..@min(base.items.len, max_key - suffix.len)], suffix });
    }
    try used.put(a, name, {});
    return name;
}

/// Drops names from `required` that are no properties; some APIs refuse them.
fn prune(a: Allocator, schema: json.Value, properties: json.Value) Allocator.Error!json.Value {
    const required = json.get(schema, "required") orelse return schema;
    if (required != .array) return schema;
    var list = json.emptyArray(a);
    for (required.array.items) |r| if (r != .string or json.get(properties, r.string) != null) try json.push(&list, r);
    if (list.array.items.len == required.array.items.len) return schema;
    var out = try json.shallowCopy(a, schema);
    try json.put(a, &out, "required", list);
    return out;
}

/// The arguments with the names that the server knows.
pub fn restore(a: Allocator, args: json.Value, renamed: []const Renamed) Allocator.Error!json.Value {
    if (args != .object or renamed.len == 0) return args;
    var out = json.emptyObject();
    for (args.object.keys(), args.object.values()) |k, v| {
        const name = for (renamed) |r| {
            if (std.mem.eql(u8, r.new, k)) break r.original;
        } else k;
        try json.put(a, &out, name, v);
    }
    return out;
}

// ---- types ------------------------------------------------------------------

/// Gives arguments the types that `schema` asks for, where that is possible:
/// models often write numbers, lists and objects as strings.
pub fn coerce(a: Allocator, args: json.Value, schema: json.Value) Allocator.Error!json.Value {
    const properties = json.get(schema, "properties") orelse return args;
    return fields(a, args, properties, 0);
}

fn fields(a: Allocator, args: json.Value, properties: json.Value, depth: usize) Allocator.Error!json.Value {
    if (args != .object or properties != .object) return args;
    var out = json.emptyObject();
    for (args.object.keys(), args.object.values()) |k, v| {
        const p = json.get(properties, k) orelse .null;
        try json.put(a, &out, k, if (p == .object) try value(a, v, p, depth + 1) else v);
    }
    return out;
}

fn value(a: Allocator, v: json.Value, schema: json.Value, depth: usize) Allocator.Error!json.Value {
    if (v == .null or depth > max_depth) return v;
    const Type = enum { string, integer, number, boolean, array, object };
    switch (std.meta.stringToEnum(Type, typeFor(schema, v)) orelse return v) {
        .string => return switch (v) {
            .bool, .integer, .float, .number_string => .{ .string = try json.stringify(a, v) },
            else => v,
        },
        .integer => {
            if (v != .string) return v;
            const f = leadingNumber(v.string) orelse return v;
            if (@abs(f) >= 9e15) return v;
            return .{ .integer = @intFromFloat(@trunc(f)) };
        },
        .number => {
            if (v != .string) return v;
            const f = leadingNumber(v.string) orelse return v;
            return if (f == @trunc(f) and @abs(f) < 9e15) .{ .integer = @intFromFloat(f) } else .{ .float = f };
        },
        .boolean => {
            if (v != .string) return v;
            for ([_][]const u8{ "true", "1", "yes" }) |s| if (std.ascii.eqlIgnoreCase(s, v.string)) return .{ .bool = true };
            for ([_][]const u8{ "false", "0", "no" }) |s| if (std.ascii.eqlIgnoreCase(s, v.string)) return .{ .bool = false };
            return v;
        },
        .array => {
            const list = if (v == .string) try parsed(a, v.string, '[') orelse return v else v;
            if (list != .array) return v;
            const items = json.get(schema, "items") orelse .null;
            if (items != .object) return list;
            var out = json.emptyArray(a);
            for (list.array.items) |x| try json.push(&out, try value(a, x, items, depth + 1));
            return out;
        },
        .object => {
            const o = if (v == .string) try parsed(a, v.string, '{') orelse return v else v;
            if (o != .object) return v;
            const properties = json.get(schema, "properties") orelse .null;
            const rest = json.get(schema, "additionalProperties") orelse .null;
            var out = try fields(a, o, properties, depth);
            if (rest == .object) for (o.object.keys()) |k| if (json.get(properties, k) == null) {
                try json.put(a, &out, k, try value(a, json.get(out, k).?, rest, depth + 1));
            };
            return out;
        },
    }
}

/// Of several types, one that already fits, or else the first.
fn typeFor(schema: json.Value, v: json.Value) []const u8 {
    const t = json.get(schema, "type") orelse return "";
    if (t == .string) return t.string;
    if (t != .array) return "";
    for (t.array.items) |x| if (x == .string and fits(x.string, v)) return x.string;
    for (t.array.items) |x| if (x == .string and !std.mem.eql(u8, x.string, "null")) return x.string;
    return "";
}

fn fits(name: []const u8, v: json.Value) bool {
    return switch (v) {
        .string => std.mem.eql(u8, name, "string"),
        .bool => std.mem.eql(u8, name, "boolean"),
        .integer => std.mem.eql(u8, name, "number") or std.mem.eql(u8, name, "integer"),
        .float => |f| std.mem.eql(u8, name, "number") or (f == @trunc(f) and std.mem.eql(u8, name, "integer")),
        .number_string => std.mem.eql(u8, name, "number"),
        .array => std.mem.eql(u8, name, "array"),
        .object => std.mem.eql(u8, name, "object"),
        .null => false,
    };
}

/// Like `parseFloat`: what follows the number does not matter.
fn leadingNumber(text: []const u8) ?f64 {
    const s = std.mem.trimStart(u8, text, " \t\r\n");
    var i: usize = 0;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
    const digits = i;
    var dot = false;
    var some = false;
    while (i < s.len) : (i += 1) {
        if (std.ascii.isDigit(s[i])) some = true else if (s[i] == '.' and !dot) dot = true else break;
    }
    if (!some or digits == s.len) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '-' or s[j] == '+')) j += 1;
        const first = j;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        if (j > first) i = j;
    }
    const f = std.fmt.parseFloat(f64, s[0..i]) catch return null;
    return if (std.math.isFinite(f)) f else null;
}

fn parsed(a: Allocator, text: []const u8, first: u8) Allocator.Error!?json.Value {
    const s = std.mem.trim(u8, text, " \t\r\n");
    if (s.len == 0 or s[0] != first) return null;
    return json.parse(a, s) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else null;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "mcp schema: names of properties" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try sanitize(a, json.parseOrNull(a,
        \\{"type":"object","properties":{"foo:bar":{"type":"string"},"foo_bar":{},"ok":{},"搜":{}},"required":["foo:bar","ok","ghost"]}
    ).?);
    try testing.expectEqualStrings("{\"type\":\"object\",\"properties\":{\"foo_bar_1\":{\"type\":\"string\"},\"foo_bar\":{},\"ok\":{},\"_\":{}},\"required\":[\"foo_bar_1\",\"ok\"]}", try json.stringifyOpts(a, s.schema, .{ .sort_keys = false }));
    const args = try restore(a, json.parseOrNull(a, "{\"foo_bar_1\":\"x\",\"foo_bar\":1}").?, s.renamed);
    try testing.expectEqualStrings("{\"foo:bar\":\"x\",\"foo_bar\":1}", try json.stringifyOpts(a, args, .{ .sort_keys = false }));
    const long = try std.fmt.allocPrint(a, "{{\"properties\":{{\"{s}\":{{}},\"{s}\":{{}}}}}}", .{ &@as([70]u8, @splat('x')), &@as([64]u8, @splat('x')) });
    const cut = try sanitize(a, json.parseOrNull(a, long).?);
    try testing.expectEqual(64, cut.renamed[0].new.len);
    try testing.expect(std.mem.endsWith(u8, cut.renamed[0].new, "_1"));
    try testing.expectEqual(0, json.arr((try sanitize(a, json.parseOrNull(a, "{\"type\":\"object\",\"required\":[\"x\"]}").?)).schema, "required").len);
    try testing.expectEqualStrings("object", json.str((try sanitize(a, .null)).schema, "type"));
}

test "mcp schema: types of arguments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = json.parseOrNull(a,
        \\{"properties":{"i":{"type":"integer"},"n":{"type":"number"},"b":{"type":"boolean"},"s":{"type":"string"},
        \\"l":{"type":"array","items":{"type":"integer"}},"o":{"type":"object","properties":{"x":{"type":"number"}},"additionalProperties":{"type":"boolean"}},
        \\"u":{"type":["null","string","number"]},"any":{}}}
    ).?;
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "{\"i\":\"5\"}", "{\"i\":5}" },                                                              .{ "{\"i\":\"5.7\"}", "{\"i\":5}" },
        .{ "{\"i\":\"x\"}", "{\"i\":\"x\"}" },                                                          .{ "{\"n\":\"1.5\"}", "{\"n\":1.5}" },
        .{ "{\"n\":\"2 apples\"}", "{\"n\":2}" },                                                       .{ "{\"b\":\"Yes\"}", "{\"b\":true}" },
        .{ "{\"b\":\"0\"}", "{\"b\":false}" },                                                          .{ "{\"b\":\"maybe\"}", "{\"b\":\"maybe\"}" },
        .{ "{\"s\":5}", "{\"s\":\"5\"}" },                                                              .{ "{\"s\":true}", "{\"s\":\"true\"}" },
        .{ "{\"l\":\"[1,\\\"2\\\"]\"}", "{\"l\":[1,2]}" },                                              .{ "{\"l\":\"1\"}", "{\"l\":\"1\"}" },
        .{ "{\"o\":\"{\\\"x\\\":\\\"1\\\",\\\"y\\\":\\\"no\\\"}\"}", "{\"o\":{\"x\":1,\"y\":false}}" }, .{ "{\"u\":5}", "{\"u\":5}" },
        .{ "{\"u\":true}", "{\"u\":\"true\"}" },                                                        .{ "{\"i\":null,\"any\":\"5\",\"z\":\"5\"}", "{\"i\":null,\"any\":\"5\",\"z\":\"5\"}" },
    }) |x| testing.expectEqualStrings(x[1], try json.stringifyOpts(a, try coerce(a, json.parseOrNull(a, x[0]).?, schema), .{ .sort_keys = false })) catch |e| {
        std.debug.print("{s}\n", .{x[0]});
        return e;
    };
}

test "fuzz mcp schema" {
    try testing.fuzz({}, struct {
        fn one(_: void, s: *testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [1024]u8 = undefined;
            const v = json.parseOrNull(a, buf[0..s.slice(&buf)]) orelse return;
            const x = try sanitize(a, v);
            _ = try restore(a, try coerce(a, v, x.schema), x.renamed);
        }
    }.one, .{ .corpus = &.{"{\"type\":\"object\",\"properties\":{\"a:b\":{\"type\":\"integer\"}},\"required\":[\"a:b\"]}"} });
}
