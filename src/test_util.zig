//! Helpers for tests only.

const std = @import("std");
const util = @import("base/util.zig");
const Io = std.Io;

/// `s` written `n` times.
pub fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const done = out;
        break :blk &done;
    };
}

/// A temporary directory outside this repository, for tests that look for
/// `.git` in parent directories.
pub const SystemTmp = struct {
    dir: Io.Dir,
    buf: [std.fs.max_path_bytes]u8,
    len: usize,

    pub fn init() !SystemTmp {
        const io = std.testing.io;
        const a = std.testing.allocator;
        var env = try std.testing.environ.createMap(a);
        defer env.deinit();
        var random: [8]u8 = undefined;
        io.random(&random);
        const name = try std.fmt.allocPrint(a, "{s}/qodercli-zig-test-{x}", .{ std.mem.trimEnd(u8, util.tempDir(&env), "/"), random });
        defer a.free(name);
        try Io.Dir.cwd().createDirPath(io, name);
        var t: SystemTmp = .{ .dir = try Io.Dir.cwd().openDir(io, name, .{}), .buf = undefined, .len = 0 };
        t.len = try t.dir.realPath(io, &t.buf);
        return t;
    }

    /// Absolute, without symbolic links.
    pub fn path(t: *const SystemTmp) []const u8 {
        return t.buf[0..t.len];
    }

    pub fn deinit(t: *SystemTmp) void {
        const io = std.testing.io;
        t.dir.close(io);
        Io.Dir.cwd().deleteTree(io, t.path()) catch {};
    }
};
