//! SIGINT and SIGTERM: the first one cancels everything that runs, the second
//! one ends the process at once.

const std = @import("std");
const Runtime = @import("../runtime/contracts.zig").Runtime;
const exit_code = @import("exit_code.zig");

var runtime: std.atomic.Value(?*Runtime) = .init(null);
var code: std.atomic.Value(u8) = .init(0);

pub fn install(rt: *Runtime) void {
    code.store(0, .release);
    runtime.store(rt, .release);
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = handle }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

pub fn remove() void {
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
    runtime.store(null, .release);
}

fn handle(sig: std.posix.SIG) callconv(.c) void {
    const value: u8 = if (sig == .TERM) exit_code.terminated else exit_code.canceled;
    if (code.swap(value, .acq_rel) != 0) std.c._exit(value);
    const rt = runtime.load(.acquire) orelse return;
    rt.root_cancel.set();
    rt.wake();
}

/// The exit code that belongs to the signal.
pub fn received() ?u8 {
    const v = code.load(.acquire);
    return if (v == 0) null else v;
}
