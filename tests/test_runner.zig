//! Runs a part of the unit tests, so that `zig build test` compiles them once
//! and runs the parts at the same time, each in a process of its own.
//!
//! `--shard=<i>/<n>` takes every n-th test from the i-th on; the parts together
//! are all tests. Speaks the protocol of the build system like the runner of
//! the standard library (`lib/zig/compiler/test_runner.zig`), which this
//! follows. That one still runs the fuzz targets: `zig build fuzz --fuzz=...`.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const panic = std.debug.panic;

comptime {
    if (builtin.fuzz) @compileError("use `zig build fuzz --fuzz=...`");
}

pub const std_options: std.Options = .{ .logFn = log };

const Status = std.zig.Server.Message.TestResults.Status;

var log_err_count: usize = 0;
var is_fuzz_test = false;
var args_buffer: [8192]u8 = undefined;
var stdin_buffer: [4096]u8 = undefined;
var stdout_buffer: [4096]u8 = undefined;
const runner_io: Io = Io.Threaded.global_single_threaded.io();

const Shard = struct {
    index: usize = 0,
    of: usize = 1,

    fn parse(text: []const u8) ?Shard {
        const slash = std.mem.findScalar(u8, text, '/') orelse return null;
        const s: Shard = .{
            .index = std.fmt.parseUnsigned(usize, text[0..slash], 10) catch return null,
            .of = std.fmt.parseUnsigned(usize, text[slash + 1 ..], 10) catch return null,
        };
        return if (s.index < s.of) s else null;
    }
    fn len(s: Shard) usize {
        const all = builtin.test_functions.len;
        return if (all <= s.index) 0 else (all - s.index - 1) / s.of + 1;
    }
    /// The i-th test of this part.
    fn at(s: Shard, i: usize) std.builtin.TestFn {
        return builtin.test_functions[s.index + i * s.of];
    }
};

pub fn main(init: std.process.Init.Minimal) void {
    var fba: std.heap.FixedBufferAllocator = .init(&args_buffer);
    const args = init.args.toSlice(fba.allocator()) catch |e| panic("cannot read the arguments: {t}", .{e});
    var shard: Shard = .{};
    var listen = false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--listen=-")) {
            listen = true;
        } else if (std.mem.startsWith(u8, arg, "--shard=")) {
            shard = Shard.parse(arg["--shard=".len..]) orelse panic("bad argument: {s}", .{arg});
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            testing.random_seed = std.fmt.parseUnsigned(u32, arg["--seed=".len..], 0) catch panic("bad argument: {s}", .{arg});
        } else if (!std.mem.startsWith(u8, arg, "--cache-dir=")) {
            panic("unknown argument: {s}", .{arg});
        }
    }
    if (listen) serve(init, shard) catch |e| panic("the test runner failed: {t}", .{e}) else terminal(init, shard);
}

const Result = struct { status: Status, leaks: usize };

fn runOne(init: std.process.Init.Minimal, test_fn: std.builtin.TestFn) Result {
    testing.environ = init.environ;
    testing.log_level = .warn;
    testing.allocator_instance = .init(std.heap.page_allocator, .{ .canary = 0xc3a701ba, .check_write_after_free = true });
    testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
    log_err_count = 0;
    is_fuzz_test = false;
    const status: Status = if (test_fn.func()) |_| .pass else |e| switch (e) {
        error.SkipZigTest => .skip,
        else => failed: {
            std.debug.print("failed with error.{t}\n", .{e});
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            break :failed .fail;
        },
    };
    testing.io_instance.deinit();
    return .{ .status = status, .leaks = testing.allocator_instance.deinit() };
}

fn serve(init: std.process.Init.Minimal, shard: Shard) !void {
    var in: Io.File.Reader = .initStreaming(.stdin(), runner_io, &stdin_buffer);
    var out: Io.File.Writer = .initStreaming(.stdout(), runner_io, &stdout_buffer);
    var server: std.zig.Server = .{ .in = &in.interface, .out = &out.interface };
    try server.serveStringMessage(.zig_version, builtin.zig_version_string);
    while (true) {
        const hdr = try server.receiveMessage();
        switch (hdr.tag) {
            .exit => std.process.exit(0),
            .query_test_metadata => {
                var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
                defer arena.deinit();
                const a = arena.allocator();
                var text: std.ArrayList(u8) = .empty;
                try text.append(a, 0); // 0 means null
                const names = try a.alloc(u32, shard.len());
                const panics = try a.alloc(u32, names.len);
                @memset(panics, 0);
                for (names, 0..) |*name, i| {
                    name.* = @intCast(text.items.len);
                    try text.appendSlice(a, shard.at(i).name);
                    try text.append(a, 0);
                }
                try server.serveTestMetadata(.{ .names = names, .expected_panic_msgs = panics, .string_bytes = text.items });
            },
            .run_test => {
                const index = try server.receiveBody_u32();
                try server.serveStringMessage(.test_started, &.{});
                const r = runOne(init, shard.at(index));
                const Flags = std.zig.Server.Message.TestResults.Flags;
                try server.serveTestResults(.{ .index = index, .flags = .{
                    .status = r.status,
                    .fuzz = is_fuzz_test,
                    .log_err_count = std.math.lossyCast(@FieldType(Flags, "log_err_count"), log_err_count),
                    .leak_count = std.math.lossyCast(@FieldType(Flags, "leak_count"), r.leaks),
                } });
            },
            else => panic("unsupported message: {x}", .{@backingInt(hdr.tag)}),
        }
    }
}

/// Without the build system, for a debugger: names and how long each took.
fn terminal(init: std.process.Init.Minimal, shard: Shard) void {
    var bad: usize = 0;
    for (0..shard.len()) |i| {
        const test_fn = shard.at(i);
        const start = Io.Clock.awake.now(runner_io);
        const r = runOne(init, test_fn);
        const ms = start.durationTo(Io.Clock.awake.now(runner_io)).toMilliseconds();
        const good = r.status != .fail and r.leaks == 0 and log_err_count == 0;
        if (!good) bad += 1;
        std.debug.print("{s} {d}ms {s}\n", .{ if (!good) "FAIL" else if (r.status == .skip) "skip" else "ok  ", ms, test_fn.name });
    }
    std.debug.print("{d} tests, {d} failed\n", .{ shard.len(), bad });
    if (bad != 0) std.process.exit(1);
}

pub fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@backingInt(level) <= @backingInt(std.log.Level.err)) log_err_count +|= 1;
    if (@backingInt(level) <= @backingInt(testing.log_level))
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
}

/// `std.testing.fuzz` comes here. Runs the examples of the target, or an empty
/// input when it has none.
pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    is_fuzz_test = true;
    for (options.corpus) |input| {
        var smith: testing.Smith = .{ .in = input };
        try testOne(context, &smith);
    }
    var smith: testing.Smith = .{ .in = "" };
    try testOne(context, &smith);
}
