//! A cancellation token chained to its parent: canceling a parent cancels
//! every descendant, canceling a child leaves the parent alone. Safe to read
//! from any thread. Depends on std only.

const std = @import("std");
const Io = std.Io;
const Cancel = @This();

flag: std.atomic.Value(bool) = .init(false),
parent: ?*const Cancel = null,

/// How often a sleeping worker looks at its token.
const poll_ms = 25;

pub fn requested(c: *const Cancel) bool {
    var x: ?*const Cancel = c;
    while (x) |y| : (x = y.parent) {
        if (y.flag.load(.acquire)) return true;
    }
    return false;
}

/// Async-signal-safe.
pub fn set(c: *Cancel) void {
    c.flag.store(true, .release);
}

/// Makes the token usable for the next turn of the same agent. Only while no
/// job looks at it. A canceled parent still counts.
pub fn reset(c: *Cancel) void {
    c.flag.store(false, .release);
}

/// Worker threads only. Returns `error.Canceled` as soon as the token is set.
pub fn sleep(c: *const Cancel, io: Io, ms: u64) error{Canceled}!void {
    var left = ms;
    while (left > 0) {
        if (c.requested()) return error.Canceled;
        const step = @min(left, poll_ms);
        Io.sleep(io, .fromMilliseconds(@intCast(step)), .awake) catch return error.Canceled;
        left -= step;
    }
    if (c.requested()) return error.Canceled;
}

test "runtime: cancel propagates down only" {
    var root: Cancel = .{};
    var child: Cancel = .{ .parent = &root };
    const grandchild: Cancel = .{ .parent = &child };
    child.set();
    try std.testing.expect(grandchild.requested() and !root.requested());
    var other: Cancel = .{ .parent = &root };
    try std.testing.expect(!other.requested());
    root.set();
    try std.testing.expect(other.requested());
    try std.testing.expectError(error.Canceled, other.sleep(std.testing.io, 10_000));
}
