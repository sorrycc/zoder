const std = @import("std");

/// The Python SDK warns about CLIs older than this.
const min_version: std.SemanticVersion = .{ .major = 0, .minor = 2, .patch = 0 };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version printed by --version, X.Y.Z (default: 0.2.0)") orelse "0.2.0";
    const strip = b.option(bool, "strip", "Strip debug info (default: on for release builds)") orelse (optimize != .debug);
    const filters = b.option([]const []const u8, "test-filter", "Only run tests whose name contains this text") orelse &.{};
    checkVersion(version);

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const lib = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });
    lib.addOptions("build_options", options);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });
    exe_mod.addImport("qodercli", lib);
    const exe = b.addExecutable(.{ .name = "qodercli-zig", .root_module = exe_mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    b.step("run", "Run qodercli-zig").dependOn(&run.step);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lib, .filters = filters })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe_mod, .filters = filters })).step);

    // Compares this build with QC run from source; QC_DIR points at its checkout.
    const parity = b.addSystemCommand(&.{ "bun", "tests/parity/run.ts" });
    parity.addArtifactArg(exe);
    parity.has_side_effects = true;
    b.step("parity", "Compare with qodercli against a mock provider").dependOn(&parity.step);
}

fn checkVersion(version: []const u8) void {
    const v = std.SemanticVersion.parse(version) catch
        std.debug.panic("-Dversion must be X.Y.Z, got \"{s}\"", .{version});
    if (v.pre != null or v.build != null) std.debug.panic("-Dversion must be plain X.Y.Z, got \"{s}\"", .{version});
    if (v.order(min_version) == .lt) std.debug.panic("-Dversion must be at least 0.2.0, got \"{s}\"", .{version});
}
