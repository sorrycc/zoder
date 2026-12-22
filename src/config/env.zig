//! `.env` loading and `$NAME` expansion for configuration values.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

const max_file_bytes = 1 << 20;

/// Variables a `.env` file must never supply: they identify the host.
const process_only = [_][]const u8{ "QODER_INTEGRATION_ID", "QODER_AGENT_SDK_ENTRYPOINT" };

/// Reads `<project_dir>/.env`, or `<user_root>/.env` when the project has
/// none, and adds the variables that `env` lacks. Unreadable files are ignored.
pub fn loadDotEnv(arena: Allocator, io: Io, env: *Environ.Map, project_dir: []const u8, user_root: []const u8) Allocator.Error!void {
    const project = try std.fs.path.join(arena, &.{ project_dir, ".env" });
    const file = if (util.exists(io, project)) project else try std.fs.path.join(arena, &.{ user_root, ".env" });
    const text = util.readFile(arena, io, file, max_file_bytes) orelse return;
    try applyDotEnv(arena, env, text);
}

fn applyDotEnv(arena: Allocator, env: *Environ.Map, text: []const u8) Allocator.Error!void {
    var parsed: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    try parseDotEnv(arena, text, &parsed);
    var it = parsed.iterator();
    entries: while (it.next()) |e| {
        for (process_only) |name| if (std.mem.eql(u8, name, e.key_ptr.*)) continue :entries;
        if (env.get(e.key_ptr.*) == null) try env.put(e.key_ptr.*, e.value_ptr.*);
    }
}

/// The dotenv grammar: `export`, `#` comments, quoted values that may span
/// lines, and `\n` escapes inside double quotes. The last assignment wins.
fn parseDotEnv(arena: Allocator, text: []const u8, out: *std.StringArrayHashMapUnmanaged([]const u8)) Allocator.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const line_end = std.mem.findScalarPos(u8, text, i, '\n') orelse text.len;
        var line = std.mem.trimStart(u8, text[i..line_end], " \t\r");
        if (std.mem.startsWith(u8, line, "export ")) line = std.mem.trimStart(u8, line[7..], " \t");
        const eq = std.mem.findScalar(u8, line, '=') orelse {
            i = line_end + 1;
            continue;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const raw = std.mem.trimStart(u8, line[eq + 1 ..], " \t");
        i = line_end + 1;
        if (!validKey(key)) continue;
        if (raw.len > 0 and (raw[0] == '"' or raw[0] == '\'' or raw[0] == '`')) {
            const start = @intFromPtr(raw.ptr) - @intFromPtr(text.ptr) + 1;
            if (closingQuote(text, start, raw[0])) |end| {
                const body = text[start..end];
                try out.put(arena, key, if (raw[0] == '"') try unescape(arena, body) else body);
                i = (std.mem.findScalarPos(u8, text, end, '\n') orelse text.len) + 1;
                continue;
            }
        }
        const value = raw[0 .. std.mem.findScalar(u8, raw, '#') orelse raw.len];
        try out.put(arena, key, std.mem.trim(u8, value, " \t\r"));
    }
}

fn validKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.' and c != '-') return false;
    return true;
}

fn closingQuote(text: []const u8, start: usize, quote: u8) ?usize {
    var i = start;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') i += 1 else if (text[i] == quote) return i;
    }
    return null;
}

fn unescape(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const nl = try std.mem.replaceOwned(u8, arena, s, "\\n", "\n");
    return std.mem.replaceOwned(u8, arena, nl, "\\r", "\r");
}

/// Expands `$NAME`, `${NAME}` and `${NAME:-default}`. An undefined variable
/// without a default is left as written.
pub fn expand(arena: Allocator, env: *const Environ.Map, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, s, '$') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '$') {
            if (reference(s[i..])) |ref| {
                const value = env.get(ref.name) orelse ref.default;
                try out.appendSlice(arena, value orelse s[i..][0..ref.len]);
                i += ref.len;
                continue;
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

const Reference = struct { name: []const u8, default: ?[]const u8 = null, len: usize };

/// Parses the reference at the start of `s`, which begins with `$`.
fn reference(s: []const u8) ?Reference {
    const braced = s.len > 1 and s[1] == '{';
    const start: usize = if (braced) 2 else 1;
    var end = start;
    while (end < s.len and (s[end] == '_' or std.ascii.isAlphanumeric(s[end]))) end += 1;
    if (end == start) return null;
    const name = s[start..end];
    if (!braced) return .{ .name = name, .len = end };
    if (end >= s.len) return null;
    if (s[end] == '}') return .{ .name = name, .len = end + 1 };
    if (!std.mem.startsWith(u8, s[end..], ":-")) return null;
    const close = std.mem.findScalarPos(u8, s, end, '}') orelse return null;
    return .{ .name = name, .default = s[end + 2 .. close], .len = close + 1 };
}

/// A copy of `v` with every string expanded.
pub fn expandValue(arena: Allocator, env: *const Environ.Map, v: json.Value) Allocator.Error!json.Value {
    switch (v) {
        .string => |s| return .{ .string = try expand(arena, env, s) },
        .array => |xs| {
            var out = try json.Array.initCapacity(arena, xs.items.len);
            for (xs.items) |x| out.appendAssumeCapacity(try expandValue(arena, env, x));
            return .{ .array = out };
        },
        .object => |o| {
            var out: json.ObjectMap = .empty;
            var it = o.iterator();
            while (it.next()) |e| try out.put(arena, e.key_ptr.*, try expandValue(arena, env, e.value_ptr.*));
            return .{ .object = out };
        },
        else => return v,
    }
}

test "settings env: expansion" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Environ.Map.init(a);
    try env.put("KEY", "v");
    const cases = [_][2][]const u8{
        .{ "a$KEY-b", "av-b" },   .{ "${KEY}", "v" },          .{ "${KEY:-d}", "v" },
        .{ "${NO:-d e}", "d e" }, .{ "${NO:-}", "" },          .{ "${NO}", "${NO}" },
        .{ "$NO", "$NO" },        .{ "$", "$" },               .{ "${", "${" },
        .{ "$$KEY", "$v" },       .{ "${KEY:x}", "${KEY:x}" }, .{ "plain", "plain" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], try expand(a, &env, c[0]));
}

test "settings env: dotenv only fills gaps" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Environ.Map.init(a);
    try env.put("SET", "host");
    try applyDotEnv(a, &env,
        \\# comment
        \\SET=file
        \\export A = one # tail
        \\B="two\nlines # kept"
        \\C='raw\n'
        \\D="spans
        \\lines"
        \\bad line
        \\QODER_INTEGRATION_ID=x
        \\E=1
        \\E=2
    );
    try std.testing.expectEqualStrings("host", env.get("SET").?);
    try std.testing.expectEqualStrings("one", env.get("A").?);
    try std.testing.expectEqualStrings("two\nlines # kept", env.get("B").?);
    try std.testing.expectEqualStrings("raw\\n", env.get("C").?);
    try std.testing.expectEqualStrings("spans\nlines", env.get("D").?);
    try std.testing.expectEqualStrings("2", env.get("E").?);
    try std.testing.expect(env.get("QODER_INTEGRATION_ID") == null);
}
