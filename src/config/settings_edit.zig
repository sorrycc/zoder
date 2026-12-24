//! Changes the permission rules in the text of a settings file. Everything
//! else stays as the user wrote it, with comments and indentation. Pure.

const std = @import("std");
const json = @import("../base/json.zig");
const jsonc = @import("../base/jsonc.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

/// `Unreadable`: not a file that can be changed without losing something.
pub const Error = error{ OutOfMemory, Unreadable };

/// `text` with `rules` in `permissions.<list>`, or without them. The same
/// slice when there is nothing to do.
pub fn change(a: Allocator, text: []const u8, list: []const u8, rules: []const []const u8, how: enum { add, remove }) Error![]const u8 {
    var now = text;
    if (util.trimSpace(text).len == 0) {
        if (how == .remove) return text;
        now = "{}\n";
    }
    var want: std.ArrayList([]const u8) = .empty;
    for (try current(a, now, list)) |r| if (how == .add or !has(rules, r)) try want.append(a, r);
    const before = now;
    for (rules) |r| switch (how) {
        .add => if (!has(want.items, r)) {
            try want.append(a, r);
            now = try insert(a, now, list, r);
        },
        .remove => while (try indexOf(a, now, list, r)) |i| {
            now = try drop(a, now, list, i);
        },
    };
    if (now.ptr == before.ptr) return text;
    // Whatever the scanner below took for something else ends here.
    const got = try current(a, now, list);
    if (got.len != want.items.len) return error.Unreadable;
    for (got, want.items) |x, y| if (!std.mem.eql(u8, x, y)) return error.Unreadable;
    return now;
}

fn has(list: []const []const u8, r: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, r)) return true;
    return false;
}

/// The rules as they are read, without what is not a rule.
fn current(a: Allocator, text: []const u8, list: []const u8) Error![]const []const u8 {
    const root = json.parse(a, try jsonc.strip(a, text)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Unreadable;
    if (root != .object) return error.Unreadable;
    const section = json.get(root, "permissions") orelse return &.{};
    if (section != .object) return error.Unreadable;
    const v = json.get(section, list) orelse return &.{};
    if (v != .array) return error.Unreadable;
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |x| if (x == .string) try out.append(a, util.trimSpace(x.string));
    return out.items;
}

// ---- places in the text -----------------------------------------------------

/// The text with spaces for comments; valid JSON. `skip` is the length of the
/// mark at the start of the file, which `plain` does not have.
const Source = struct {
    plain: []const u8,
    skip: usize,

    fn init(a: Allocator, text: []const u8) Error!Source {
        const plain = try jsonc.strip(a, text);
        return .{ .plain = plain, .skip = text.len - plain.len };
    }

    fn space(s: Source, from: usize) usize {
        var i = from;
        while (i < s.plain.len and std.ascii.isWhitespace(s.plain[i])) i += 1;
        return i;
    }

    /// The end of the value that starts at `from`.
    fn end(s: Source, from: usize) usize {
        var i = from;
        var depth: usize = 0;
        while (i < s.plain.len) {
            switch (s.plain[i]) {
                '"' => {
                    i += 1;
                    while (i < s.plain.len and s.plain[i] != '"') i += if (s.plain[i] == '\\') 2 else 1;
                    i += 1;
                    if (depth == 0) return @min(i, s.plain.len);
                    continue;
                },
                '{', '[' => depth += 1,
                '}', ']' => {
                    if (depth == 0) return i; // the end of what is around it
                    depth -= 1;
                    if (depth == 0) return i + 1;
                },
                ',', ' ', '\t', '\r', '\n' => if (depth == 0) return i,
                else => {},
            }
            i += 1;
        }
        return i;
    }

    /// Where the value of `key` starts in the object at `object`. The last of
    /// several counts, as for everybody who reads the file.
    fn member(s: Source, object: usize, key: []const u8) ?usize {
        var found: ?usize = null;
        var i = s.space(object + 1);
        while (i < s.plain.len and s.plain[i] == '"') {
            const key_end = s.end(i);
            const value = s.space(s.space(key_end) + 1); // after the colon
            if (std.mem.eql(u8, s.plain[i + 1 .. key_end - 1], key)) found = value;
            i = s.space(s.end(value));
            if (i >= s.plain.len or s.plain[i] != ',') break;
            i = s.space(i + 1);
        }
        return found;
    }

    fn elements(s: Source, a: Allocator, array: usize) Allocator.Error![]const [2]usize {
        var out: std.ArrayList([2]usize) = .empty;
        var i = s.space(array + 1);
        while (i < s.plain.len and s.plain[i] != ']') {
            const stop = s.end(i);
            try out.append(a, .{ i, stop });
            i = s.space(stop);
            if (i >= s.plain.len or s.plain[i] != ',') break;
            i = s.space(i + 1);
        }
        return out.items;
    }

    /// The line break and indentation before `at`, if only that is there.
    fn lead(s: Source, at: usize) ?[]const u8 {
        var i = at;
        while (i > 0 and (s.plain[i - 1] == ' ' or s.plain[i - 1] == '\t')) i -= 1;
        if (i == 0 or s.plain[i - 1] != '\n') return null;
        i -= 1;
        if (i > 0 and s.plain[i - 1] == '\r') i -= 1;
        return s.plain[i..at];
    }
};

fn listAt(s: Source, list: []const u8) ?usize {
    const section = s.member(s.space(0), "permissions") orelse return null;
    return s.member(section, list);
}

fn indexOf(a: Allocator, text: []const u8, list: []const u8, rule: []const u8) Error!?usize {
    const s: Source = try .init(a, text);
    for (try s.elements(a, listAt(s, list) orelse return null), 0..) |x, i| {
        const v = json.parseOrNull(a, s.plain[x[0]..x[1]]) orelse return error.Unreadable;
        if (v == .string and std.mem.eql(u8, util.trimSpace(v.string), rule)) return i;
    }
    return null;
}

/// Puts `middle` in place of `from..to`, which are places in `s.plain`.
fn splice(a: Allocator, s: Source, text: []const u8, from: usize, to: usize, middle: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(a, u8, &.{ text[0 .. from + s.skip], middle, text[to + s.skip ..] });
}

fn insert(a: Allocator, text: []const u8, list: []const u8, rule: []const u8) Error![]const u8 {
    const s: Source = try .init(a, text);
    const quoted = try json.quote(a, rule);
    const root = s.space(0);
    const section = s.member(root, "permissions") orelse
        return addMember(a, s, text, root, 1, "permissions", try std.fmt.allocPrint(a, "{{\n    {s}: [\n      {s}\n    ]\n  }}", .{ try json.quote(a, list), quoted }));
    const array = s.member(section, list) orelse
        return addMember(a, s, text, section, 2, list, try std.fmt.allocPrint(a, "[\n      {s}\n    ]", .{quoted}));
    const all = try s.elements(a, array);
    if (all.len == 0) return splice(a, s, text, array + 1, array + 1, quoted);
    const last = all[all.len - 1];
    return splice(a, s, text, last[1], last[1], try std.fmt.allocPrint(a, ",{s}{s}", .{ s.lead(last[0]) orelse " ", quoted }));
}

/// As the first one, where no comma of the others has to change.
fn addMember(a: Allocator, s: Source, text: []const u8, object: usize, depth: usize, key: []const u8, value: []const u8) Allocator.Error![]const u8 {
    const first = s.space(object + 1);
    const empty = s.plain[first] == '}';
    const indent = "\n    "[0 .. 1 + 2 * depth];
    const lead = if (empty) indent else s.lead(first) orelse indent;
    const after: []const u8 = if (empty) indent[0 .. indent.len - 2] else if (s.lead(first) == null) indent else "";
    return splice(a, s, text, object + 1, object + 1, try std.fmt.allocPrint(a, "{s}{s}: {s}{s}{s}", .{ lead, try json.quote(a, key), value, if (empty) "" else ",", after }));
}

fn drop(a: Allocator, text: []const u8, list: []const u8, index: usize) Error![]const u8 {
    const s: Source = try .init(a, text);
    const array = listAt(s, list).?; // `indexOf` found it
    const all = try s.elements(a, array);
    if (all.len == 1) return splice(a, s, text, array, s.end(array), "[]");
    if (index + 1 < all.len) return splice(a, s, text, all[index][0], all[index + 1][0], "");
    return splice(a, s, text, all[index - 1][1], all[index][1], "");
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn expectChange(how: @EnumLiteral(), text: []const u8, rules: []const []const u8, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(want, try change(arena.allocator(), text, "allow", rules, how));
}

test "settings edit: a new list" {
    const want = "{\n  \"permissions\": {\n    \"allow\": [\n      \"A\",\n      \"B(x \\\"y\\\")\"\n    ]\n  }\n}";
    try expectChange(.add, "", &.{ "A", "B(x \"y\")" }, want ++ "\n");
    try expectChange(.add, "{}", &.{ "A", "B(x \"y\")" }, want);
    try expectChange(.add, "{ // mine\n  \"a\": 1, // one\n}\n", &.{"A"}, "{\n  \"permissions\": {\n    \"allow\": [\n      \"A\"\n    ]\n  }, // mine\n  \"a\": 1, // one\n}\n");
    try expectChange(.add, "{\"a\":1}", &.{"A"}, "{\n  \"permissions\": {\n    \"allow\": [\n      \"A\"\n    ]\n  },\n  \"a\":1}");
    try expectChange(.add, "{\n  \"permissions\": {\n    \"deny\": [\"D\"]\n  }\n}", &.{"A"}, "{\n  \"permissions\": {\n    \"allow\": [\n      \"A\"\n    ],\n    \"deny\": [\"D\"]\n  }\n}");
    try expectChange(.add, "{\"permissions\":{}}", &.{"A"}, "{\"permissions\":{\n    \"allow\": [\n      \"A\"\n    ]\n  }}");
}

test "settings edit: a list that is there" {
    try expectChange(.add, "\xEF\xBB\xBF{\"permissions\":{\"allow\":[\"A\",/* two */\"B\",]}}", &.{ "B", "C", "C" }, "\xEF\xBB\xBF{\"permissions\":{\"allow\":[\"A\",/* two */\"B\", \"C\",]}}");
    try expectChange(.add, "{\"permissions\":{\"allow\":[\r\n\t\t\"A\" // ]\r\n\t]}}", &.{"C"}, "{\"permissions\":{\"allow\":[\r\n\t\t\"A\",\r\n\t\t\"C\" // ]\r\n\t]}}");
    try expectChange(.add, "{\"permissions\":{\"allow\":[]}}", &.{"C"}, "{\"permissions\":{\"allow\":[\"C\"]}}");
    // A key of the same name elsewhere, and one that counts more.
    try expectChange(.add, "{\"x\":{\"permissions\":{\"allow\":[\"N\"]}},\"permissions\":{\"allow\":[\"old\"]},\"permissions\":{\"allow\":[\"A\"]}}", &.{"C"}, "{\"x\":{\"permissions\":{\"allow\":[\"N\"]}},\"permissions\":{\"allow\":[\"old\"]},\"permissions\":{\"allow\":[\"A\", \"C\"]}}");
}

test "settings edit: removing" {
    const text = "{\"permissions\":{\"allow\":[\"A\", 5, \"B\", \"A\",]}}";
    try expectChange(.remove, text, &.{"A"}, "{\"permissions\":{\"allow\":[5, \"B\",]}}");
    try expectChange(.remove, text, &.{"Z"}, text);
    try expectChange(.remove, "", &.{"Z"}, "");
    try expectChange(.remove, "{\"permissions\":{\"allow\":[\"A\",]}}", &.{"A"}, "{\"permissions\":{\"allow\":[]}}");
}

test "settings edit: what cannot be changed is left alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "{bad", "[]", "// only this", "{\"permissions\":1}", "{\"permissions\":{\"allow\":\"A\"}}", "{\"perm\\u0069ssions\":{\"allow\":[\"A\"]}}" }) |text|
        try testing.expectError(error.Unreadable, change(arena.allocator(), text, "allow", &.{"C"}, .add));
}
