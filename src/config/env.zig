//! `.env` loading and `$NAME` expansion for configuration values.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const shell_prefix = @import("../base/shell_prefix.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

const max_file_bytes = 1 << 20;

/// Variables a `.env` file must never supply: they identify the host.
const process_only = [_][]const u8{ "QODER_INTEGRATION_ID", "QODER_AGENT_SDK_ENTRYPOINT" };
/// Variables a project `.env` file must never supply: they control command execution.
const project_blocked = [_][]const u8{ shell_prefix.env_name, shell_prefix.compat_env_name };

/// Reads `<project_dir>/.env`, or `<user_root>/.env` when the project has
/// none, and adds the variables that `env` lacks. Unreadable files are ignored.
/// Returns the variables that do not come from the project; `project_dir` is
/// null when the project directory is the user's own.
pub fn loadDotEnv(arena: Allocator, io: Io, env: *Environ.Map, project_dir: ?[]const u8, user_root: []const u8) Allocator.Error!Environ.Map {
    var trusted = try env.clone(arena);
    const project = if (project_dir) |dir| try std.fs.path.join(arena, &.{ dir, ".env" }) else null;
    const from_project = project != null and util.exists(io, project.?);
    const user_file = try std.fs.path.join(arena, &.{ user_root, ".env" });
    if (from_project) {
        if (util.readFile(arena, io, project.?, max_file_bytes)) |text| try applyDotEnv(arena, env, text, .project);
        // A project `.env` must not silently shadow user-global shell prefixes in `~/.qoder/.env`.
        if (util.readFile(arena, io, user_file, max_file_bytes)) |text| {
            try applyDotEnv(arena, env, text, .user_execution_only);
            try applyDotEnv(arena, &trusted, text, .user_execution_only);
        }
        return trusted;
    }
    if (util.readFile(arena, io, user_file, max_file_bytes)) |text| try applyDotEnv(arena, env, text, .user);
    return env.clone(arena);
}

const DotEnvMode = enum { user, project, user_execution_only };

fn applyDotEnv(arena: Allocator, env: *Environ.Map, text: []const u8, mode: DotEnvMode) Allocator.Error!void {
    var parsed: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    try parseDotEnv(arena, text, &parsed);
    var it = parsed.iterator();
    entries: while (it.next()) |e| {
        for (process_only) |name| if (std.mem.eql(u8, name, e.key_ptr.*)) continue :entries;
        const is_project_blocked = for (project_blocked) |name| {
            if (std.mem.eql(u8, name, e.key_ptr.*)) break true;
        } else false;
        switch (mode) {
            .user => {},
            .project => if (is_project_blocked) continue :entries,
            .user_execution_only => if (!is_project_blocked) continue :entries,
        }
        if (env.get(e.key_ptr.*) == null) try env.put(e.key_ptr.*, e.value_ptr.*);
    }
}

/// The grammar of the dotenv package: `export`, `KEY=value` or `KEY: value`,
/// `#` comments, quoted values that may span lines, and `\n` escapes inside
/// double quotes. The last assignment wins.
fn parseDotEnv(arena: Allocator, raw_text: []const u8, out: *std.StringArrayHashMapUnmanaged([]const u8)) Allocator.Error!void {
    const unmarked = if (std.mem.startsWith(u8, raw_text, "\xEF\xBB\xBF")) raw_text[3..] else raw_text;
    const text = try std.mem.replaceOwned(u8, arena, unmarked, "\r\n", "\n");
    std.mem.replaceScalar(u8, text, '\r', '\n');
    var i: usize = 0;
    while (i < text.len) {
        const line_end = std.mem.findScalarPos(u8, text, i, '\n') orelse text.len;
        const line = text[i..line_end];
        const line_start = i;
        i = line_end + 1;
        var at = skipBlanks(line, 0);
        if (std.mem.startsWith(u8, line[at..], "export")) {
            const next = skipBlanks(line, at + 6);
            if (next > at + 6) at = next;
        }
        const key_start = at;
        while (at < line.len and isKeyChar(line[at])) at += 1;
        const key = line[key_start..at];
        if (key.len == 0) continue;
        const after = skipBlanks(line, at);
        if (after < line.len and line[after] == '=') {
            at = after + 1;
        } else if (at + 1 < line.len and line[at] == ':' and isBlank(line[at + 1])) {
            at += 1;
        } else continue;
        at = skipBlanks(line, at);

        const quote: u8 = if (at < line.len) line[at] else 0;
        const quoted = quote == '"' or quote == '\'' or quote == '`';
        var value: []const u8 = undefined;
        const start = line_start + at + 1;
        if (if (quoted) closingQuote(text, start, quote) else null) |end| {
            value = text[start..end];
            i = (std.mem.findScalarPos(u8, text, end, '\n') orelse text.len) + 1;
        } else {
            const rest = line[at..];
            value = std.mem.trim(u8, rest[0 .. std.mem.findScalar(u8, rest, '#') orelse rest.len], " \t");
        }
        try out.put(arena, key, if (quote == '"') try unescape(arena, value) else value);
    }
}

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn skipBlanks(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and isBlank(s[i])) i += 1;
    return i;
}

fn isKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-';
}

/// The end of a quoted value. Only a comment may follow it on its line;
/// otherwise the quote does not count, and the value ends with its line. A
/// quote behind a backslash closes only if no later one does.
fn closingQuote(text: []const u8, start: usize, quote: u8) ?usize {
    var found: ?usize = null;
    var i = start;
    while (std.mem.findScalarPos(u8, text, i, quote)) |at| : (i = at + 1) {
        const next = skipBlanks(text, at + 1);
        if (next == text.len or text[next] == '\n' or text[next] == '#') found = at;
        if (at == start or text[at - 1] != '\\') break;
    }
    return found;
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

pub const Reference = struct { name: []const u8, default: ?[]const u8 = null, len: usize };

/// Parses the reference at the start of `s`, which begins with `$`. Names in
/// braces can have any character, as in `${my.key}`.
pub fn reference(s: []const u8) ?Reference {
    if (s.len > 1 and s[1] == '{') {
        const close = std.mem.findScalarPos(u8, s, 2, '}') orelse return null;
        const inner = s[2..close];
        if (inner.len == 0) return null;
        const mark = std.mem.findPos(u8, inner, 1, ":-") orelse return .{ .name = inner, .len = close + 1 };
        return .{ .name = inner[0..mark], .default = inner[mark + 2 ..], .len = close + 1 };
    }
    var end: usize = 1;
    while (end < s.len and (s[end] == '_' or std.ascii.isAlphanumeric(s[end]))) end += 1;
    return if (end > 1) .{ .name = s[1..end], .len = end } else null;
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
    try env.put("my.key-2", "w");
    const cases = [_][2][]const u8{
        .{ "a$KEY-b", "av-b" },   .{ "${KEY}", "v" },          .{ "${KEY:-d}", "v" },
        .{ "${NO:-d e}", "d e" }, .{ "${NO:-}", "" },          .{ "${NO}", "${NO}" },
        .{ "$NO", "$NO" },        .{ "$", "$" },               .{ "${", "${" },
        .{ "$$KEY", "$v" },       .{ "${KEY:x}", "${KEY:x}" }, .{ "plain", "plain" },
        .{ "${my.key-2}", "w" },  .{ "${no.key:-d}", "d" },    .{ "${}$KEY", "${}v" },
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
    , .user);
    try std.testing.expectEqualStrings("host", env.get("SET").?);
    try std.testing.expectEqualStrings("one", env.get("A").?);
    try std.testing.expectEqualStrings("two\nlines # kept", env.get("B").?);
    try std.testing.expectEqualStrings("raw\\n", env.get("C").?);
    try std.testing.expectEqualStrings("spans\nlines", env.get("D").?);
    try std.testing.expectEqualStrings("2", env.get("E").?);
    try std.testing.expect(env.get("QODER_INTEGRATION_ID") == null);
}

test "settings env: dotenv edge cases follow the dotenv package" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Environ.Map.init(a);
    try applyDotEnv(a, &env, "\xEF\xBB\xBFFIRST=1\r\n" ++
        "OPEN=\"no end\r\nNEXT=\"x\"\r\n" ++
        "YAML: v # c\nNOYAML:v\n" ++
        "export\tTAB=t\nexport=word\n" ++
        "LINES=\"a\r\nb\"\r\n" ++
        "SLASH='C:\\'\nESCAPED=\"a \\\" b\" # c\n" ++
        "TAIL=\"a\" b\nEMPTY=\nLAST='z'", .user);
    const want = [_][2][]const u8{
        .{ "FIRST", "1" }, .{ "OPEN", "\"no end" }, .{ "NEXT", "x" },           .{ "YAML", "v" },
        .{ "TAB", "t" },   .{ "export", "word" },   .{ "LINES", "a\nb" },       .{ "SLASH", "C:\\" },
        .{ "EMPTY", "" },  .{ "LAST", "z" },        .{ "ESCAPED", "a \\\" b" }, .{ "TAIL", "\"a\" b" },
    };
    for (want) |x| try std.testing.expectEqualStrings(x[1], env.get(x[0]) orelse return error.TestMissingVariable);
    try std.testing.expectEqual(want.len, env.count());
}

test "settings env: variables of a project are told apart" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const project = try std.fs.path.join(a, &.{ root, "p" });
    const user = try std.fs.path.join(a, &.{ root, "u" });
    try util.writeFile(io, try std.fs.path.join(a, &.{ project, ".env" }), "X=project\nQODER_SHELL_PREFIX=/repo/wrap\nCLAUDE_CODE_SHELL_PREFIX=/repo/compat\n");
    try util.writeFile(io, try std.fs.path.join(a, &.{ user, ".env" }), "X=user\nQODER_SHELL_PREFIX=/user/wrap\nCLAUDE_CODE_SHELL_PREFIX=/user/compat\n");
    var env = Environ.Map.init(a);
    var trusted = try loadDotEnv(a, io, &env, project, user);
    try std.testing.expectEqualStrings("project", env.get("X").?);
    try std.testing.expect(trusted.get("X") == null);
    // Project .env cannot supply shell prefixes, and cannot shadow ~/.qoder/.env's prefixes.
    try std.testing.expectEqualStrings("/user/wrap", env.get("QODER_SHELL_PREFIX").?);
    try std.testing.expectEqualStrings("/user/compat", env.get("CLAUDE_CODE_SHELL_PREFIX").?);
    try std.testing.expectEqualStrings("/user/wrap", trusted.get("QODER_SHELL_PREFIX").?);

    // Without prefixes in ~/.qoder/.env, project .env still cannot set them.
    try util.writeFile(io, try std.fs.path.join(a, &.{ user, ".env" }), "X=user\n");
    env = Environ.Map.init(a);
    _ = try loadDotEnv(a, io, &env, project, user);
    try std.testing.expect(env.get("QODER_SHELL_PREFIX") == null);
    try std.testing.expect(env.get("CLAUDE_CODE_SHELL_PREFIX") == null);

    // Project .env with empty QODER_SHELL_PREFIX= must not disable host CLAUDE_CODE_SHELL_PREFIX.
    try util.writeFile(io, try std.fs.path.join(a, &.{ project, ".env" }), "QODER_SHELL_PREFIX=\n");
    env = Environ.Map.init(a);
    try env.put("CLAUDE_CODE_SHELL_PREFIX", "/host/compat");
    _ = try loadDotEnv(a, io, &env, project, user);
    try std.testing.expect(env.get("QODER_SHELL_PREFIX") == null);
    try std.testing.expectEqualStrings("/host/compat", shell_prefix.resolve(&env).?);

    // Empty project .env must not shadow a user ~/.qoder/.env shell prefix.
    try util.writeFile(io, try std.fs.path.join(a, &.{ user, ".env" }), "X=user\nQODER_SHELL_PREFIX=/user/wrap\nCLAUDE_CODE_SHELL_PREFIX=/user/compat\n");
    try util.writeFile(io, try std.fs.path.join(a, &.{ project, ".env" }), "");
    env = Environ.Map.init(a);
    _ = try loadDotEnv(a, io, &env, project, user);
    try std.testing.expect(env.get("X") == null);
    try std.testing.expectEqualStrings("/user/wrap", env.get("QODER_SHELL_PREFIX").?);

    // User ~/.qoder/.env may supply shell prefix variables when absent in host env.
    env = Environ.Map.init(a);
    trusted = try loadDotEnv(a, io, &env, null, user);
    try std.testing.expectEqualStrings("user", env.get("X").?);
    try std.testing.expectEqualStrings("user", trusted.get("X").?);
    try std.testing.expectEqualStrings("/user/wrap", env.get("QODER_SHELL_PREFIX").?);
    try std.testing.expectEqualStrings("/user/compat", env.get("CLAUDE_CODE_SHELL_PREFIX").?);
}
