//! The environment of child processes. Bash and MCP servers use it, so that
//! neither sees this program's model keys. Filtering of other secrets follows
//! QC `services/environmentSanitization.ts` and is off unless asked for.

const std = @import("std");
const regex = @import("regex.zig");
const util = @import("util.zig");
const git = @import("git.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

pub const Options = struct {
    /// Always removed: variables that hold the keys of model providers.
    hidden: []const []const u8 = &.{},
    /// Remove everything that looks like a secret.
    redact: bool = false,
    allowed: []const []const u8 = &.{},
    blocked: []const []const u8 = &.{},
    /// Also remove what points git at a repository.
    clean_git: bool = false,
    /// Set for every child, whatever the rest says.
    extra: []const [2][]const u8 = &.{},
};

const always_allowed = [_][]const u8{
    "PATH",        "HOME",                "LANG",       "SHELL",           "TMPDIR",             "USER",             "LOGNAME",
    "TERM",        "COLORTERM",           "TEMP",       "TMP",             "ADDITIONAL_CONTEXT", "AVAILABLE_LABELS", "BRANCH_NAME",
    "DESCRIPTION", "EVENT_NAME",          "GITHUB_ENV", "IS_PULL_REQUEST", "ISSUES_TO_TRIAGE",   "ISSUE_BODY",       "ISSUE_NUMBER",
    "ISSUE_TITLE", "PULL_REQUEST_NUMBER", "REPOSITORY", "TITLE",           "TRIGGERING_ACTOR",
};
/// Credentials of a Qoder account, which an SDK passes on. Nothing here uses
/// them, and no command has any business with them.
const account_secrets = [_][]const u8{ "QODER_SDK_AUTH_PAYLOAD_FILE", "QODER_PERSONAL_ACCESS_TOKEN", "QODER_SERVICE_ACCOUNT_KEY" };
const never_allowed = [_][]const u8{
    "CLIENT_ID",          "DB_URI",       "CONNECTION_STRING",    "AWS_DEFAULT_REGION",   "AZURE_CLIENT_ID",     "AZURE_TENANT_ID", "SLACK_WEBHOOK_URL",
    "TWILIO_ACCOUNT_SID", "DATABASE_URL", "GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_ACCOUNT", "FIREBASE_PROJECT_ID",
};
const secret_names = [_][]const u8{ "TOKEN", "SECRET", "PASSWORD", "PASSWD", "KEY", "AUTH", "CREDENTIAL", "CREDS", "PRIVATE", "CERT" };
const secret_values = [_][]const u8{
    "-----BEGIN (RSA|OPENSSH|EC|PGP) PRIVATE KEY-----",
    "-----BEGIN CERTIFICATE-----",
    "(ghp|gho|ghu|ghs|ghr|github_pat)_[a-z0-9_]{36,}",
    "AIzaSy[a-z0-9_\\-]{33}",
    "AKIA[A-Z0-9]{16}",
    "eyJ[a-z0-9_\\-]*\\.[a-z0-9_\\-]*\\.[a-z0-9_\\-]*",
    "(s|r)k_(live|test)_[0-9a-z]{24}",
    "xox[abpr]-[a-z0-9\\-]+",
};
const credential_url = "(https?|ftp|smtp)://[^:\\s]{1,200}:[^@\\s]{1,200}@";
const local_url = "(https?|ftp|smtp)://[^:\\s]{1,200}:[^@\\s]{1,200}@(localhost|[^/\\s:]*\\.localhost|\\[::1\\]|127\\.)";

/// A copy of `env` for a child process.
pub fn filter(arena: Allocator, env: *const Environ.Map, o: Options) Allocator.Error!Environ.Map {
    var out: Environ.Map = .init(arena);
    const strict = util.getenv(env, "GITHUB_SHA").len > 0 or std.mem.eql(u8, util.getenv(env, "SURFACE"), "Github");
    const redact = o.redact or strict;
    var patterns: ?regex.Matcher = null;
    var urls: ?regex.Matcher = null;
    var local: ?regex.Matcher = null;
    if (redact) {
        const all = comptime blk: {
            var s: []const u8 = "";
            for (secret_values, 0..) |p, i| s = s ++ (if (i > 0) "|" else "") ++ "(" ++ p ++ ")";
            break :blk s;
        };
        patterns = try compile(arena, all);
        urls = try compile(arena, credential_url);
        local = try compile(arena, local_url);
    }
    for (env.keys(), env.values()) |key, value| {
        if (listed(o.hidden, key) or listed(&account_secrets, key)) continue;
        if (o.clean_git and listed(git.selector_vars, key)) continue;
        if (redact and !std.ascii.startsWithIgnoreCase(key, "QODER_CLI_")) {
            if (patterns.?.isMatch(value)) continue;
            if (urls.?.isMatch(value) and !local.?.isMatch(value)) continue;
            if (!std.ascii.startsWithIgnoreCase(key, "GIT_CONFIG_") and !listed(o.allowed, key)) {
                if (listed(o.blocked, key)) continue;
                if (!listed(&always_allowed, key)) {
                    if (listed(&never_allowed, key) or strict) continue;
                    const secret = for (secret_names) |n| {
                        if (std.ascii.findIgnoreCase(key, n) != null) break true;
                    } else false;
                    if (secret) continue;
                }
            }
        }
        try out.put(key, value);
    }
    for (o.extra) |x| try out.put(x[0], x[1]);
    return out;
}

fn compile(a: Allocator, pattern: []const u8) Allocator.Error!regex.Matcher {
    const re = regex.Regex.compile(a, pattern, .{ .case_insensitive = true }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPattern => unreachable, // constants, covered by the test
    };
    return re.matcher(a);
}

fn listed(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(x, s)) return true;
    return false;
}

test "bash env: filtering" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: Environ.Map = .init(a);
    for ([_][2][]const u8{
        .{ "PATH", "/bin" },                     .{ "MY_KEY", "k" },           .{ "OTHER_TOKEN", "t" }, .{ "PLAIN", "x" },
        .{ "GIT_DIR", "/g" },                    .{ "GIT_CONFIG_KEY_0", "a" }, .{ "HOOK", "xoxb-123" }, .{ "DB", "https://u:p@db.example/x" },
        .{ "RELAY", "http://u:p@127.0.0.1:1/" },
    }) |x| try env.put(x[0], x[1]);
    try std.testing.expectEqualStrings("x", (try filter(a, &env, .{ .hidden = &.{"MY_KEY"}, .extra = &.{.{ "MY_KEY", "x" }} })).get("MY_KEY").?);
    const plain = try filter(a, &env, .{ .hidden = &.{"MY_KEY"} });
    try std.testing.expect(plain.get("MY_KEY") == null and plain.get("OTHER_TOKEN") != null and plain.get("GIT_DIR") != null);
    const clean = try filter(a, &env, .{ .redact = true, .clean_git = true, .allowed = &.{"OTHER_TOKEN"} });
    for ([_][]const u8{ "MY_KEY", "GIT_DIR", "HOOK", "DB" }) |k| try std.testing.expect(clean.get(k) == null);
    for ([_][]const u8{ "PATH", "PLAIN", "OTHER_TOKEN", "GIT_CONFIG_KEY_0", "RELAY" }) |k| try std.testing.expect(clean.get(k) != null);
    try env.put("GITHUB_SHA", "x");
    const strict = try filter(a, &env, .{});
    try std.testing.expect(strict.get("PLAIN") == null and strict.get("PATH") != null);
}
