//! Shared `QODER_SHELL_PREFIX` / `CLAUDE_CODE_SHELL_PREFIX` resolution and
//! command wrapping. Mirrors QC `packages/core/src/utils/shell/shellPrefix.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

pub const env_name = "QODER_SHELL_PREFIX";
pub const compat_env_name = "CLAUDE_CODE_SHELL_PREFIX";

/// Used instead of a shell-specific extglob disable command when a prefix
/// owns the execution shell.
pub const agnostic_extglob_guard =
    "{ shopt -u extglob || setopt NO_EXTENDED_GLOB NO_BARE_GLOB_QUAL; } >/dev/null 2>&1 || true";

pub const StdioLaunch = struct {
    command: []const u8,
    arg: []const u8,
};

/// Resolves the active shell prefix from `env`.
///
/// An explicitly present `QODER_SHELL_PREFIX` always wins, including an empty
/// string which disables the `CLAUDE_CODE_SHELL_PREFIX` fallback. Values are
/// not trimmed: whitespace-only prefixes remain enabled.
pub fn resolve(env: *const Environ.Map) ?[]const u8 {
    if (env.get(env_name)) |v| return if (v.len > 0) v else null;
    if (env.get(compat_env_name)) |v| return if (v.len > 0) v else null;
    return null;
}

/// Quotes one argument so a POSIX shell passes its bytes through unchanged.
/// Only `[A-Za-z0-9_./:=@+,-]+` is left unquoted; `!` and `~` are quoted.
pub fn quoteArg(a: Allocator, value: []const u8) Allocator.Error![]const u8 {
    if (value.len == 0) return "''";
    var safe = true;
    for (value) |ch| {
        if (!isSafeArgByte(ch)) {
            safe = false;
            break;
        }
    }
    if (safe) return value;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, value.len + 2);
    try out.append(a, '\'');
    for (value) |ch| {
        if (ch == '\'') try out.appendSlice(a, "'\"'\"'") else try out.append(a, ch);
    }
    try out.append(a, '\'');
    return out.items;
}

/// Quotes each argument with `quoteArg` and joins them with a single space.
pub fn quoteArgs(a: Allocator, values: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (values, 0..) |v, i| {
        if (i > 0) try out.append(a, ' ');
        try out.appendSlice(a, try quoteArg(a, v));
    }
    return out.items;
}

/// Wraps an assembled POSIX shell command with a prefix executable.
///
/// The final `" -"` at index > 0 separates a single executable token from an
/// option suffix. The suffix is kept verbatim; both the executable and the
/// complete command are independently shell-quoted.
pub fn wrapPosixCommand(a: Allocator, command: []const u8, prefix: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findLast(u8, prefix, " -")) |split_at| if (split_at > 0) {
        const executable = prefix[0..split_at];
        const option_suffix = prefix[split_at + 1 ..];
        return std.fmt.allocPrint(a, "{s} {s} {s}", .{
            try quoteArg(a, executable),
            option_suffix,
            try quoteArg(a, command),
        });
    };
    return std.fmt.allocPrint(a, "{s} {s}", .{
        try quoteArg(a, prefix),
        try quoteArg(a, command),
    });
}

/// Applies the stdio MCP launch transformation.
///
/// Unlike `wrapPosixCommand`, the entire prefix is the spawned executable and
/// the original command plus argv are encoded as one quoted argument.
pub fn applyStdio(a: Allocator, command: []const u8, args: []const []const u8, prefix: []const u8) Allocator.Error!StdioLaunch {
    var all = try a.alloc([]const u8, args.len + 1);
    all[0] = command;
    @memcpy(all[1..], args);
    return .{
        .command = prefix,
        .arg = try quoteArgs(a, all),
    };
}

fn isSafeArgByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or switch (ch) {
        '_', '.', '/', ':', '=', '@', '+', ',', '-' => true,
        else => false,
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "shell prefix: resolve precedence, empty override and whitespace" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env: Environ.Map = .init(a);
    try testing.expect(resolve(&env) == null);

    try env.put(compat_env_name, "/bin/compat");
    try testing.expectEqualStrings("/bin/compat", resolve(&env).?);

    try env.put(env_name, "/bin/branded");
    try testing.expectEqualStrings("/bin/branded", resolve(&env).?);

    // Explicitly empty branded variable disables the compatibility fallback.
    try env.put(env_name, "");
    try testing.expect(resolve(&env) == null);

    _ = env.swapRemove(env_name);
    try env.put(compat_env_name, "");
    try testing.expect(resolve(&env) == null);

    // Whitespace-only values are not trimmed.
    try env.put(env_name, "   ");
    try testing.expectEqualStrings("   ", resolve(&env).?);
}

test "shell prefix: wrapPosixCommand matches QC" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings(
        "/opt/tools/logger 'printf \"hello\" && cat file | wc -l > result'",
        try wrapPosixCommand(a, "printf \"hello\" && cat file | wc -l > result", "/opt/tools/logger"),
    );
    try testing.expectEqualStrings(
        "'/Applications/My Logger/logger' 'echo ok'",
        try wrapPosixCommand(a, "echo ok", "/Applications/My Logger/logger"),
    );
    try testing.expectEqualStrings(
        "'/opt/O'\"'\"'Reilly/logger' 'printf '\"'\"'%s\\n'\"'\"' \"it'\"'\"'s $HOME\"'",
        try wrapPosixCommand(a, "printf '%s\\n' \"it's $HOME\"", "/opt/O'Reilly/logger"),
    );
    try testing.expectEqualStrings(
        "/bin/bash -c 'echo \"$HOME\" && pwd'",
        try wrapPosixCommand(a, "echo \"$HOME\" && pwd", "/bin/bash -c"),
    );
    try testing.expectEqualStrings(
        "'/opt/wrapper -x' -c 'echo ok'",
        try wrapPosixCommand(a, "echo ok", "/opt/wrapper -x -c"),
    );
    try testing.expectEqualStrings(
        "' -c' 'echo ok'",
        try wrapPosixCommand(a, "echo ok", " -c"),
    );
    try testing.expectEqualStrings(
        "/bin/bash -c 'cat <<'\"'\"'EOF'\"'\"'\n$HOME `pwd` && | >\nEOF'",
        try wrapPosixCommand(a, "cat <<'EOF'\n$HOME `pwd` && | >\nEOF", "/bin/bash -c"),
    );
    try testing.expectEqualStrings(
        "'~/wrapper' 'printf \"hello!\"'",
        try wrapPosixCommand(a, "printf \"hello!\"", "~/wrapper"),
    );
}

test "shell prefix: applyStdio matches QC" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const one = try applyStdio(
        a,
        "/usr/local/bin/mcp server",
        &.{ "--flag", "value with spaces", "it's-safe", "$HOME" },
        "/Applications/My MCP Wrapper/wrapper",
    );
    try testing.expectEqualStrings("/Applications/My MCP Wrapper/wrapper", one.command);
    try testing.expectEqualStrings(
        "'/usr/local/bin/mcp server' --flag 'value with spaces' 'it'\"'\"'s-safe' '$HOME'",
        one.arg,
    );

    // Does not split option-like text in the prefix.
    const two = try applyStdio(a, "node", &.{"server.js"}, "/bin/bash -c");
    try testing.expectEqualStrings("/bin/bash -c", two.command);
    try testing.expectEqualStrings("node server.js", two.arg);

    const three = try applyStdio(a, "server", &.{}, "/wrapper");
    try testing.expectEqualStrings("/wrapper", three.command);
    try testing.expectEqualStrings("server", three.arg);

    const four = try applyStdio(a, "", &.{ "hello!", "~/resource" }, "/wrapper");
    try testing.expectEqualStrings("/wrapper", four.command);
    try testing.expectEqualStrings("'' 'hello!' '~/resource'", four.arg);
}
