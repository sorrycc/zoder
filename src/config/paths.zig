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

test "settings paths: directory names" {
    for ([_][]const u8{ ".qoder", "abc", "a b", "配置" }) |s| try std.testing.expect(validDirName(s));
    for ([_][]const u8{ "", ".", "..", "a/b", " a", "a ", "a.", ".Git", "node_modules", "nul", "COM1.x", "a\x00b" }) |s|
        try std.testing.expect(!validDirName(s));
}
