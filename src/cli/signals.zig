//! SIGHUP, SIGINT and SIGTERM: the first one cancels everything that runs, the
//! second one ends the process at once. If SIGHUP is already ignored (for
//! example under `nohup`), it stays ignored.

const std = @import("std");
const Runtime = @import("../runtime/contracts.zig").Runtime;
const exit_code = @import("exit_code.zig");

var runtime: std.atomic.Value(?*Runtime) = .init(null);
var code: std.atomic.Value(u8) = .init(0);
var installed: bool = false;
var hup_installed: bool = false;

pub fn install(rt: *Runtime) void {
    code.store(0, .release);
    runtime.store(rt, .release);
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = handle }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
    installed = true;
    var old_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, null, &old_hup);
    if (isIgnored(old_hup)) {
        hup_installed = false;
    } else {
        std.posix.sigaction(.HUP, &act, null);
        hup_installed = true;
    }
}

pub fn remove() void {
    if (installed) {
        const act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.INT, &act, null);
        std.posix.sigaction(.TERM, &act, null);
        if (hup_installed) {
            std.posix.sigaction(.HUP, &act, null);
            hup_installed = false;
        }
        installed = false;
    }
    runtime.store(null, .release);
    code.store(0, .release);
}

fn isIgnored(act: std.posix.Sigaction) bool {
    return (act.flags & std.posix.SA.SIGINFO) == 0 and act.handler.handler == std.posix.SIG.IGN;
}

fn handle(sig: std.posix.SIG) callconv(.c) void {
    const value: u8 = switch (sig) {
        .HUP => exit_code.hangup,
        .TERM => exit_code.terminated,
        else => exit_code.canceled,
    };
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

// ---- tests ------------------------------------------------------------------

test "signals: SIGHUP sets cancel and exit code 129" {
    var prev_int: std.posix.Sigaction = undefined;
    var prev_term: std.posix.Sigaction = undefined;
    var prev_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &prev_int);
    std.posix.sigaction(.TERM, null, &prev_term);
    std.posix.sigaction(.HUP, null, &prev_hup);
    defer {
        std.posix.sigaction(.INT, &prev_int, null);
        std.posix.sigaction(.TERM, &prev_term, null);
        std.posix.sigaction(.HUP, &prev_hup, null);
    }

    // Ensure SIGHUP starts from default disposition even if the test runner ignored it.
    const dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.HUP, &dfl, null);

    const t: Runtime.Testing = try .init();
    defer t.deinit();
    install(t.rt);

    try std.testing.expect(hup_installed);
    try std.testing.expectEqual(@as(?u8, null), received());
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(std.c.getpid(), .HUP));
    try std.testing.expectEqual(@as(?u8, exit_code.hangup), received());
    try std.testing.expect(t.rt.root_cancel.requested());

    remove();
    try std.testing.expectEqual(@as(?u8, null), received());
}

test "signals: SIGHUP stays ignored under nohup" {
    var prev_int: std.posix.Sigaction = undefined;
    var prev_term: std.posix.Sigaction = undefined;
    var prev_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &prev_int);
    std.posix.sigaction(.TERM, null, &prev_term);
    std.posix.sigaction(.HUP, null, &prev_hup);
    defer {
        std.posix.sigaction(.INT, &prev_int, null);
        std.posix.sigaction(.TERM, &prev_term, null);
        std.posix.sigaction(.HUP, &prev_hup, null);
    }

    const ign: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.HUP, &ign, null);

    const t: Runtime.Testing = try .init();
    defer t.deinit();
    install(t.rt);

    try std.testing.expect(!hup_installed);
    var cur: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, null, &cur);
    try std.testing.expect(isIgnored(cur));
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(std.c.getpid(), .HUP));
    try std.testing.expectEqual(@as(?u8, null), received());
    try std.testing.expect(!t.rt.root_cancel.requested());

    remove();
    std.posix.sigaction(.HUP, null, &cur);
    try std.testing.expect(isIgnored(cur));
}

test "signals: remove without install leaves SIGHUP untouched" {
    var prev_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, null, &prev_hup);
    defer std.posix.sigaction(.HUP, &prev_hup, null);

    const ign: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.HUP, &ign, null);

    remove();
    var cur: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, null, &cur);
    try std.testing.expect(isIgnored(cur));
}
