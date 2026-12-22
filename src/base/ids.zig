//! UUIDs as fixed-size lower-case text.

const std = @import("std");
const Io = std.Io;

pub const Uuid = [36]u8;

/// A random version 4 UUID.
pub fn newUuid(io: Io) Uuid {
    var b: [16]u8 = undefined;
    io.random(&b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    var out: Uuid = undefined;
    _ = std.fmt.bufPrint(&out, "{x}-{x}-{x}-{x}-{x}", .{ b[0..4], b[4..6], b[6..8], b[8..10], b[10..16] }) catch unreachable; // exactly 36 bytes
    return out;
}

/// The UUID of block `index` of a message: the last group becomes the index.
pub fn derive(base: Uuid, index: u32) Uuid {
    var out = base;
    _ = std.fmt.bufPrint(out[24..], "{x:0>12}", .{index}) catch unreachable; // exactly 12 bytes
    return out;
}

/// Whether `s` has the 8-4-4-4-12 hexadecimal shape.
pub fn isUuid(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return false,
        else => if (!std.ascii.isHex(c)) return false,
    };
    return true;
}

test "ids" {
    const a = newUuid(std.testing.io);
    const b = newUuid(std.testing.io);
    try std.testing.expect(isUuid(&a) and !std.mem.eql(u8, &a, &b));
    try std.testing.expectEqual('4', a[14]);
    const d = derive(a, 10);
    try std.testing.expectEqualStrings(a[0..24], d[0..24]);
    try std.testing.expectEqualStrings("00000000000a", d[24..]);
    try std.testing.expect(!isUuid("nope"));
}
