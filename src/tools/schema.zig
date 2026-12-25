//! Checks tool input against the part of JSON Schema that tools use: `type`,
//! `required`, `properties`, `additionalProperties`, `items`, `enum`,
//! `minimum`, `maximum`. Like QC's validator it converts simple values to the
//! declared type and reports only the first problem, with the same wording.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

const max_depth = 32;

/// Converts values of `input` in place. Returns the problem, or null.
pub fn validate(arena: Allocator, schema: Value, input: *Value) Allocator.Error!?[]const u8 {
    return if (try validateDetailed(arena, schema, input)) |issue| issue.message else null;
}

/// Converts values of `input` in place. Returns structured failure info, or null.
pub fn validateDetailed(arena: Allocator, schema: Value, input: *Value) Allocator.Error!?c.SchemaIssue {
    var segs: std.ArrayList(c.SchemaPathSegment) = .empty;
    return check(arena, schema, input, "params", &segs, 0);
}

/// Extracts top-level `required` property names from a JSON schema.
pub fn requiredKeys(arena: Allocator, schema: Value) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (json.arr(schema, "required")) |name| {
        if (name == .string) try out.append(arena, name.string);
    }
    return out.items;
}

fn check(a: Allocator, schema: Value, v: *Value, path: []const u8, segs: *std.ArrayList(c.SchemaPathSegment), depth: usize) Allocator.Error!?c.SchemaIssue {
    if (depth > max_depth) return .{ .keyword = .other, .path = try a.dupe(c.SchemaPathSegment, segs.items), .message = try std.fmt.allocPrint(a, "{s} is nested too deeply", .{path}) };
    const want = json.str(schema, "type");
    if (want.len > 0 and !try coerce(a, want, v)) return .{
        .keyword = .type,
        .path = try a.dupe(c.SchemaPathSegment, segs.items),
        .message = try std.fmt.allocPrint(a, "{s} must be {s}", .{ path, want }),
        .expected_type = want,
    };

    if (json.get(schema, "minimum")) |min| if (number(v.*)) |n| if (n < number(min) orelse n)
        return .{ .keyword = .other, .path = try a.dupe(c.SchemaPathSegment, segs.items), .message = try std.fmt.allocPrint(a, "{s} must be >= {s}", .{ path, try json.stringify(a, min) }) };
    if (json.get(schema, "maximum")) |max| if (number(v.*)) |n| if (n > number(max) orelse n)
        return .{ .keyword = .other, .path = try a.dupe(c.SchemaPathSegment, segs.items), .message = try std.fmt.allocPrint(a, "{s} must be <= {s}", .{ path, try json.stringify(a, max) }) };
    if (json.get(schema, "enum")) |list| {
        const found = for (json.items(list)) |x| {
            if (std.meta.activeTag(x) == .string and v.* == .string and std.mem.eql(u8, x.string, v.string)) break true;
        } else false;
        if (!found) return .{
            .keyword = .@"enum",
            .path = try a.dupe(c.SchemaPathSegment, segs.items),
            .message = try std.fmt.allocPrint(a, "{s} must be equal to one of the allowed values", .{path}),
            .allowed_values = list,
        };
    }
    if (v.* == .array) if (json.get(schema, "items")) |item| {
        for (v.array.items, 0..) |*x, i| {
            try segs.append(a, .{ .index = i });
            defer _ = segs.pop();
            if (try check(a, item, x, try std.fmt.allocPrint(a, "{s}/{d}", .{ path, i }), segs, depth + 1)) |p| return p;
        }
    };
    if (v.* != .object) return null;

    for (json.arr(schema, "required")) |name| {
        if (name == .string and v.object.get(name.string) == null)
            return .{
                .keyword = .required,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must have required property '{s}'", .{ path, name.string }),
                .missing_property = name.string,
            };
    }
    const properties = json.get(schema, "properties") orelse return null;
    if (properties != .object) return null;
    if (!json.boolOr(schema, "additionalProperties", true)) {
        for (v.object.keys()) |key| if (properties.object.get(key) == null) {
            const prefix = if (path.len > "params/".len) path["params/".len..] else "";
            return .{
                .keyword = .additionalProperties,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "An unexpected parameter `{s}{s}{s}` was provided", .{ prefix, if (prefix.len > 0) "." else "", key }),
            };
        };
    }
    for (properties.object.keys(), properties.object.values()) |key, sub| {
        const x = v.object.getPtr(key) orelse continue;
        try segs.append(a, .{ .key = key });
        defer _ = segs.pop();
        if (try check(a, sub, x, try std.fmt.allocPrint(a, "{s}/{s}", .{ path, key }), segs, depth + 1)) |p| return p;
    }
    return null;
}

fn number(v: Value) ?f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// Makes `v` a value of the JSON type `want` when that loses nothing.
fn coerce(a: Allocator, want: []const u8, v: *Value) Allocator.Error!bool {
    const Kind = enum { string, number, integer, boolean, array, object, null };
    switch (std.meta.stringToEnum(Kind, want) orelse return true) {
        .string => switch (v.*) {
            .string => {},
            .integer, .float, .number_string, .bool => {
                // Not in one expression: `v` would be half written when read.
                const text = try json.stringify(a, v.*);
                v.* = .{ .string = text };
            },
            .null => v.* = .{ .string = "" },
            else => return false,
        },
        .number, .integer => |kind| {
            const parsed: Value = switch (v.*) {
                .integer => v.*,
                .float => |f| .{ .float = f },
                .number_string => |s| .{ .float = std.fmt.parseFloat(f64, s) catch return false },
                .string => |s| parseNumber(s) orelse return false,
                .bool => |b| .{ .integer = @intFromBool(b) },
                .null => .{ .integer = 0 },
                else => return false,
            };
            // 2.0 is an integer in JSON Schema.
            if (parsed == .float and parsed.float == @trunc(parsed.float) and @abs(parsed.float) < 1e15) {
                v.* = .{ .integer = @intFromFloat(parsed.float) };
            } else {
                if (kind == .integer and parsed == .float) return false;
                v.* = parsed;
            }
        },
        .boolean => switch (v.*) {
            .bool => {},
            .string => |s| v.* = .{ .bool = if (std.mem.eql(u8, s, "true")) true else if (std.mem.eql(u8, s, "false")) false else return false },
            .integer => |n| v.* = .{ .bool = if (n == 1) true else if (n == 0) false else return false },
            .null => v.* = .{ .bool = false },
            else => return false,
        },
        .array => return v.* == .array,
        .object => return v.* == .object,
        .null => return v.* == .null,
    }
    return true;
}

fn parseNumber(s: []const u8) ?Value {
    // `parseInt` and `parseFloat` accept more than JSON does.
    if (s.len == 0 or s.len > 64) return null;
    for (s) |ch| if (!std.ascii.isDigit(ch) and std.mem.findScalar(u8, "+-.eE", ch) == null) return null;
    if (std.fmt.parseInt(i64, s, 10)) |n| return .{ .integer = n } else |_| {}
    const f = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(f)) .{ .float = f } else null;
}

test "executor schema: messages and conversions match QC" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try json.parse(a,
        \\{"type":"object","required":["p"],"additionalProperties":false,"properties":{
        \\"p":{"type":"string"},"n":{"type":"integer","minimum":0,"maximum":10},"x":{"type":"number"},
        \\"b":{"type":"boolean"},"m":{"type":"string","enum":["a","b"]},"l":{"type":"array","items":{"type":"integer"}}}}
    );
    const cases = [_][2][]const u8{
        .{ "{}", "params must have required property 'p'" },
        .{ "{\"p\":\"\",\"z\":1}", "An unexpected parameter `z` was provided" },
        .{ "{\"p\":[]}", "params/p must be string" },
        .{ "{\"p\":\"\",\"n\":\"x\"}", "params/n must be integer" },
        .{ "{\"p\":\"\",\"n\":1.5}", "params/n must be integer" },
        .{ "{\"p\":\"\",\"n\":-1}", "params/n must be >= 0" },
        .{ "{\"p\":\"\",\"n\":11}", "params/n must be <= 10" },
        .{ "{\"p\":\"\",\"x\":\"\"}", "params/x must be number" },
        .{ "{\"p\":\"\",\"b\":\"zz\"}", "params/b must be boolean" },
        .{ "{\"p\":\"\",\"m\":\"c\"}", "params/m must be equal to one of the allowed values" },
        .{ "{\"p\":\"\",\"l\":[1,\"q\"]}", "params/l/1 must be integer" },
        .{ "[]", "params must be object" },
    };
    for (cases) |row| {
        var v = try json.parse(a, row[0]);
        try std.testing.expectEqualStrings(row[1], (try validate(a, schema, &v)).?);
    }
    var v = try json.parse(a, "{\"p\":1,\"n\":\"2\",\"x\":\"2.5\",\"b\":\"true\"}");
    try std.testing.expect(try validate(a, schema, &v) == null);
    try std.testing.expectEqualStrings("{\"b\":true,\"n\":2,\"p\":\"1\",\"x\":2.5}", try json.stringify(a, v));
}

test "fuzz schema" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, s: *std.testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            const text = buf[0..s.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const cut = std.mem.findScalar(u8, text, 0) orelse text.len / 2;
            const schema = json.parseOrNull(a, text[0..cut]) orelse return;
            var v = json.parseOrNull(a, text[cut..]) orelse return;
            _ = try validate(a, schema, &v);
        }
    }.run, .{ .corpus = &.{"{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"integer\"}}}\x00{\"a\":\"1\"}"} });
}
