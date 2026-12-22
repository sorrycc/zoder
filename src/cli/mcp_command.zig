//! `qodercli-zig mcp login | logout | status`. A stub until phase 4 forwards
//! to the OAuth implementation.

const std = @import("std");
const args = @import("args.zig");
const exit_code = @import("exit_code.zig");

pub const Context = struct { stderr: *std.Io.Writer };

/// Runs the command and returns the exit code.
pub fn run(ctx: Context, cmd: args.McpCommand) u8 {
    ctx.stderr.print("Error: mcp {t} is not implemented yet.\n", .{cmd.action}) catch {};
    return exit_code.failure;
}

test "args: mcp stub fails" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(1, run(.{ .stderr = &w }, .{ .action = .login, .argv = &.{"x"} }));
    try std.testing.expectEqualStrings("Error: mcp login is not implemented yet.\n", w.buffered());
}
