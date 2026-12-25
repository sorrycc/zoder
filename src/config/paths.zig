//! Where configuration lives: the user configuration root and the name of the
//! project configuration directory.

const std = @import("std");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const path = std.fs.path;

pub const default_dir_name = ".qoder";
const max_dir_name_chars = 64;

pub const Paths = struct {
    /// User configuration root, absolute.
    user_root: []const u8,
    /// Name of the configuration directory inside a project.
    dir_name: []const u8,
    home: []const u8,

    pub fn projectDir(p: Paths, arena: Allocator, cwd: []const u8) Allocator.Error![]const u8 {
        return path.join(arena, &.{ cwd, p.dir_name });
    }
};

pub const Error = error{ OutOfMemory, InvalidDirName };

/// `--config-dir`, then `QODER_CONFIG_DIR`, then `<home>/<name>`. Relative
/// paths resolve against `process_cwd`.
pub fn resolve(arena: Allocator, env: *const Environ.Map, config_dir: ?[]const u8, process_cwd: []const u8) Error!Paths {
    const dir_name = try dirName(env);
    const home = blk: {
        const cli_home = util.getenv(env, "QODER_CLI_HOME");
        break :blk if (cli_home.len > 0) cli_home else util.homeDir(env);
    };
    const explicit: []const u8 = config_dir orelse util.getenv(env, "QODER_CONFIG_DIR");
    const root = if (explicit.len > 0)
        try path.resolve(arena, &.{ process_cwd, explicit })
    else
        try path.resolve(arena, &.{ process_cwd, home, dir_name });
    return .{ .user_root = root, .dir_name = dir_name, .home = try path.resolve(arena, &.{ process_cwd, home }) };
}

fn dirName(env: *const Environ.Map) error{InvalidDirName}![]const u8 {
    const raw = util.getenv(env, "QODER_CONFIG_DIR_NAME");
    if (raw.len == 0) return default_dir_name;
    if (!validDirName(raw)) return error.InvalidDirName;
    return raw;
}

pub const invalid_dir_name_message = "QODER_CONFIG_DIR_NAME must be a valid directory name: 1-64 characters using letters, numbers, \".\", \"_\", \"-\", or internal spaces; it must not start or end with a space, end with \".\", or use a reserved or protected name";

const protected = [_][]const u8{ ".git", ".svn", ".hg", ".vscode", ".idea", ".husky", ".github", "node_modules", "bower_components" };

fn validDirName(s: []const u8) bool {
    const chars = std.unicode.utf8CountCodepoints(s) catch return false;
    if (chars == 0 or chars > max_dir_name_chars) return false;
    if (s[0] == ' ' or s[s.len - 1] == ' ' or s[s.len - 1] == '.') return false;
    // Non-ASCII characters are accepted as letters.
    for (s) |c| if (c < 0x80 and !std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._- ", c) == null) return false;
    for (protected) |p| if (std.ascii.eqlIgnoreCase(s, p)) return false;
    const stem = s[0 .. std.mem.findScalar(u8, s, '.') orelse s.len];
    for ([_][]const u8{ "con", "prn", "aux", "nul" }) |r| if (std.ascii.eqlIgnoreCase(stem, r)) return false;
    if (stem.len == 4 and stem[3] >= '1' and stem[3] <= '9') {
        if (std.ascii.eqlIgnoreCase(stem[0..3], "com") or std.ascii.eqlIgnoreCase(stem[0..3], "lpt")) return false;
    }
    return true;
}

/// Where sessions, tasks, plans and saved rules are: the user configuration
/// root, which QC uses for the same. Whatever is written there must be
/// something that QC can read, or have a name that it does not use.
pub const DataPaths = struct {
    /// Usually `~/.qoder`.
    root: []const u8,
    /// `<root>/projects/<encoded working directory>`
    project: []const u8,
    /// The configuration directory of the project; "" when there is none.
    project_config: []const u8 = "",

    /// `cwd` must be a real path.
    pub fn init(arena: Allocator, paths: Paths, cwd: []const u8) Allocator.Error!DataPaths {
        return .{
            .root = paths.user_root,
            .project = try path.join(arena, &.{ paths.user_root, "projects", try encodeProject(arena, cwd) }),
            .project_config = try paths.projectDir(arena, cwd),
        };
    }

    pub fn transcript(p: DataPaths, a: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/{s}.jsonl", .{ p.project, session_id });
    }

    pub fn lock(p: DataPaths, a: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/{s}.lock", .{ p.project, session_id });
    }

    pub fn sessionDir(p: DataPaths, a: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/{s}", .{ p.project, session_id });
    }

    pub fn toolResults(p: DataPaths, a: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/{s}/tool-results", .{ p.project, session_id });
    }

    pub fn subagents(p: DataPaths, a: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/{s}/subagents", .{ p.project, session_id });
    }

    /// Per-session temp directory (`tasks/` and hook overflow files).
    pub fn tmpDir(p: DataPaths, a: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/tmp/{s}", .{ p.root, session_id });
    }

    /// Output of background commands.
    pub fn tasks(p: DataPaths, a: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/tmp/{s}/tasks", .{ p.root, session_id });
    }

    /// Per-session hook environment scripts.
    pub fn sessionEnvDir(p: DataPaths, a: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/session-env/{s}", .{ p.root, session_id });
    }

    /// Persistent task list for TaskCreate/TaskGet/TaskList/TaskUpdate.
    pub fn taskList(p: DataPaths, a: Allocator, task_list_id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/tasks/{s}", .{ p.root, task_list_id });
    }

    /// The settings file that rules for `scope` are saved in; null when the
    /// project has no configuration directory.
    pub fn settingsFile(p: DataPaths, a: Allocator, scope: enum { user, project, local }) Allocator.Error!?[]const u8 {
        if (scope == .user) return try path.join(a, &.{ p.root, "settings.json" });
        if (p.project_config.len == 0) return null;
        return try path.join(a, &.{ p.project_config, if (scope == .local) "settings.local.json" else "settings.json" });
    }

    /// Credentials for MCP servers, of all sessions.
    pub fn oauthTokens(p: DataPaths, a: Allocator) Allocator.Error![]const u8 {
        return path.join(a, &.{ p.root, "mcp-oauth-tokens.json" });
    }

    pub fn oauthLocks(p: DataPaths, a: Allocator) Allocator.Error![]const u8 {
        return path.join(a, &.{ p.root, "mcp-oauth-locks" });
    }

    /// Global shared plans directory (`~/.qoder/plans`).
    pub fn plansDir(p: DataPaths, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/plans", .{p.root});
    }

    /// Session-scoped goal file (`<project>/goals/<sanitized_session_id>.json`).
    pub fn goalFile(p: DataPaths, a: Allocator, session_id: []const u8) Allocator.Error![]const u8 {
        const sanitized = try a.alloc(u8, session_id.len);
        for (session_id, 0..) |ch, i| {
            sanitized[i] = if (std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-') ch else '_';
        }
        return std.fmt.allocPrint(a, "{s}/goals/{s}.json", .{ p.project, sanitized });
    }
};

const max_encoded_len = 200;

/// Every UTF-16 unit that is not a letter or digit becomes `-`; long names end
/// in a hash. Different paths can share a name.
pub fn encodeProject(a: Allocator, cwd: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var hash: i64 = 5381;
    var i: usize = 0;
    while (i < cwd.len) {
        const len = std.unicode.utf8ByteSequenceLength(cwd[i]) catch 1;
        const end = @min(i + len, cwd.len);
        const cp: u21 = std.unicode.utf8Decode(cwd[i..end]) catch 0xfffd;
        i = end;
        var units: [2]u16 = undefined;
        const n = std.unicode.utf16CodepointSequenceLength(cp) catch 1;
        if (n == 1) units[0] = @intCast(cp) else units = .{ @intCast(0xd7c0 + (cp >> 10)), @intCast(0xdc00 + (cp & 0x3ff)) };
        for (units[0..n]) |unit| {
            // JavaScript: multiplies as a double, then XOR on 32 bits.
            hash = @as(i32, @truncate(hash * 33)) ^ @as(i32, unit);
            try out.append(a, if (unit < 0x80 and std.ascii.isAlphanumeric(@intCast(unit))) @intCast(unit) else '-');
        }
    }
    if (out.items.len <= max_encoded_len) return out.items;
    out.shrinkRetainingCapacity(max_encoded_len);
    try out.append(a, '-');
    var buf: [16]u8 = undefined;
    var n = @abs(hash);
    var at = buf.len;
    while (at > 0) {
        at -= 1;
        buf[at] = "0123456789abcdefghijklmnopqrstuvwxyz"[@intCast(n % 36)];
        n /= 36;
        if (n == 0) break;
    }
    try out.appendSlice(a, buf[at..]);
    return out.items;
}

test "settings paths: project names match QC" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("-Users-me-my-app", try encodeProject(a, "/Users/me/my.app"));
    try std.testing.expectEqualStrings("-a----b", try encodeProject(a, "/a/é😀b"));
    // Computed with QC's sanitizePath.
    const long = try encodeProject(a, "/p/" ++ @import("../test_util.zig").repeat("abcdé", 60));
    try std.testing.expectEqual(200, std.mem.findScalarLast(u8, long, '-').?);
    try std.testing.expectEqualStrings(long_hash, long[201..]);
}
const long_hash = "azb1qt";

test "settings paths: precedence" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Environ.Map.init(a);
    try env.put("HOME", "/home/u");
    try std.testing.expectEqualStrings("/home/u/.qoder", (try resolve(a, &env, null, "/w")).user_root);
    try env.put("QODER_CLI_HOME", "/cli");
    try env.put("QODER_CONFIG_DIR_NAME", "abc");
    const named = try resolve(a, &env, null, "/w");
    try std.testing.expectEqualStrings("/cli/abc", named.user_root);
    try std.testing.expectEqualStrings("/p/abc", try named.projectDir(a, "/p"));
    try env.put("QODER_CONFIG_DIR", "rel/dir");
    try std.testing.expectEqualStrings("/w/rel/dir", (try resolve(a, &env, null, "/w")).user_root);
    try std.testing.expectEqualStrings("/x", (try resolve(a, &env, "/x", "/w")).user_root);
}

test "settings paths: data is where QC has it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d: DataPaths = try .init(a, .{ .user_root = "/c", .dir_name = ".qoder", .home = "/h" }, "/w/x");
    try std.testing.expectEqualStrings("/c/projects/-w-x/S.jsonl", try d.transcript(a, "S"));
    try std.testing.expectEqualStrings("/c/settings.json", (try d.settingsFile(a, .user)).?);
    try std.testing.expectEqualStrings("/w/x/.qoder/settings.json", (try d.settingsFile(a, .project)).?);
    try std.testing.expectEqualStrings("/w/x/.qoder/settings.local.json", (try d.settingsFile(a, .local)).?);
    try std.testing.expectEqualStrings("/c/mcp-oauth-tokens.json", try d.oauthTokens(a));
}

test "settings paths: directory names" {
    for ([_][]const u8{ ".qoder", "abc", "a b", "配置" }) |s| try std.testing.expect(validDirName(s));
    for ([_][]const u8{ "", ".", "..", "a/b", " a", "a ", "a.", ".Git", "node_modules", "nul", "COM1.x", "a\x00b" }) |s|
        try std.testing.expect(!validDirName(s));
}
