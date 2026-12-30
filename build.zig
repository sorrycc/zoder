const std = @import("std");

const default_version: []const u8 = @import("build.zig.zon").version;

/// The Python SDK warns about CLIs older than this.
const min_version: std.SemanticVersion = .{ .major = 0, .minor = 2, .patch = 0 };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version printed by --version, X.Y.Z (default: " ++ default_version ++ ")") orelse default_version;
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
    attachQuickJs(b, lib);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });
    exe_mod.addImport("qodercli", lib);
    const exe = b.addExecutable(.{ .name = "zoder", .root_module = exe_mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    b.step("run", "Run zoder").dependOn(&run.step);

    const test_step = b.step("test", "Run unit tests");
    // Compiled once, run in parts at the same time: most tests wait, for
    // processes or timeouts.
    const shards = b.option(usize, "test-shards", "Processes that share the unit tests (default: half the CPUs, at most 6)") orelse
        std.math.clamp((std.Thread.getCpuCount() catch 2) / 2, 1, 6);
    if (shards == 0) std.debug.panic("-Dtest-shards must be at least 1", .{});
    const lib_test = b.addTest(.{
        .root_module = lib,
        .filters = filters,
        .test_runner = .{ .path = b.path("tests/test_runner.zig"), .mode = .server },
    });
    for (0..shards) |i| {
        const part = b.addRunArtifact(lib_test);
        part.addArg(b.fmt("--shard={d}/{d}", .{ i, shards }));
        part.setName(b.fmt("run test {d}/{d}", .{ i + 1, shards }));
        test_step.dependOn(&part.step);
    }
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe_mod, .filters = filters })).step);

    // Fuzzing needs the test runner of the standard library.
    b.step("fuzz", "Run fuzz targets: --fuzz=300K -Dtest-filter=\"fuzz ...\"")
        .dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lib, .filters = if (filters.len > 0) filters else &.{"fuzz "} })).step);

    // Compares this build with the QC of tests/parity/QC_COMMIT, run from source.
    const parity = b.addSystemCommand(&.{ "bun", "tests/parity/run.ts" });
    parity.addArtifactArg(exe);
    parity.has_side_effects = true;
    b.step("parity", "Compare with qodercli against a mock provider").dependOn(&parity.step);

    // Both programs in one configuration directory.
    const shared = b.addSystemCommand(&.{ "bun", "tests/parity/shared.ts" });
    shared.addArtifactArg(exe);
    shared.has_side_effects = true;
    b.step("shared", "Share sessions, tasks and credentials with qodercli").dependOn(&shared.step);

    // Differential tests against ripgrep and tree-sitter-bash.
    const probe_mod = b.createModule(.{
        .root_source_file = b.path("tests/diff/main.zig"),
        .target = target,
        // A debug build would say nothing useful about speed.
        .optimize = .fast,
        .link_libc = true,
    });
    const fast_lib = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .fast,
        .link_libc = true,
    });
    fast_lib.addOptions("build_options", options);
    attachQuickJs(b, fast_lib);
    probe_mod.addImport("qodercli", fast_lib);
    const probe = b.addExecutable(.{ .name = "diff-probe", .root_module = probe_mod });
    for ([_][2][]const u8{
        .{ "rg-diff", "tests/diff/rg.ts" },
        .{ "shell-diff", "tests/diff/shell.ts" },
        .{ "schema-diff", "tests/diff/schema.ts" },
        .{ "url-diff", "tests/diff/url.ts" },
    }) |x| {
        const step = b.addSystemCommand(&.{ "bun", x[1] });
        step.addArtifactArg(probe);
        step.has_side_effects = true;
        b.step(x[0], "Compare with ripgrep, tree-sitter-bash, QC SchemaValidator, or WHATWG URL").dependOn(&step.step);
    }
    // Talks to the program like an SDK does.
    const control = b.addSystemCommand(&.{ "python3", "tests/sdk/control_test.py" });
    control.setEnvironmentVariable("PYTHONDONTWRITEBYTECODE", "1");
    control.addPrefixedArtifactArg("--binary=", exe);
    control.has_side_effects = true;
    b.step("control", "Test the control protocol of the Agent SDKs").dependOn(&control.step);

    // Fake MCP and OAuth servers.
    const protocol = b.addSystemCommand(&.{ "python3", "tests/protocol/run.py" });
    protocol.setEnvironmentVariable("PYTHONDONTWRITEBYTECODE", "1");
    protocol.addPrefixedArtifactArg("--binary=", exe);
    protocol.has_side_effects = true;
    b.step("protocol", "Test MCP servers and signing in to them").dependOn(&protocol.step);

    // The transcript must survive a kill at any moment.
    const crash = b.addSystemCommand(&.{ "bun", "tests/crash/kill9.ts" });
    crash.addArtifactArg(exe);
    crash.has_side_effects = true;
    b.step("crash", "Kill sessions at random moments and resume them").dependOn(&crash.step);

    // Many agents at once: in one process with an allocator that finds leaks,
    // then in the program while a host reads and asks.
    const stress = b.step("stress-subagents", "Run hundreds of agents and look for what they leave behind");
    const stress_test = b.addRunArtifact(b.addTest(.{ .root_module = lib, .filters = &.{"stress: "} }));
    stress_test.setEnvironmentVariable("ZODER_STRESS", "1");
    stress_test.has_side_effects = true;
    stress.dependOn(&stress_test.step);
    const streams = b.addSystemCommand(&.{ "python3", "tests/sdk/stress_agents.py" });
    streams.setEnvironmentVariable("PYTHONDONTWRITEBYTECODE", "1");
    streams.addPrefixedArtifactArg("--binary=", exe);
    streams.has_side_effects = true;
    streams.step.dependOn(&stress_test.step); // it measures time
    stress.dependOn(&streams.step);

    // Worktrees of agents, with a program that calls the module.
    const worktree_mod = b.createModule(.{
        .root_source_file = b.path("tests/worktree/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    worktree_mod.addImport("qodercli", lib);
    const worktree_probe = b.addExecutable(.{ .name = "worktree-probe", .root_module = worktree_mod });
    b.step("worktree-probe", "Build what tests/worktree/run.sh calls").dependOn(&b.addInstallArtifact(worktree_probe, .{}).step);
}

fn attachQuickJs(b: *std.Build, mod: *std.Build.Module) void {
    const qjs_c = b.addTranslateC(.{
        .root_source_file = b.path("vendor/quickjs-ng/quickjs.h"),
        .target = mod.resolved_target.?,
        .optimize = mod.optimize.?,
    });
    qjs_c.addIncludePath(b.path("vendor/quickjs-ng"));
    mod.addImport("quickjs_c", qjs_c.createModule());
    mod.addIncludePath(b.path("vendor/quickjs-ng"));
    mod.addCSourceFiles(.{
        .root = b.path("vendor/quickjs-ng"),
        .files = &.{
            "quickjs.c",
            "libregexp.c",
            "libunicode.c",
            "dtoa.c",
        },
        .flags = &.{
            "-std=gnu11",
            "-D_GNU_SOURCE",
            "-DQUICKJS_NG_BUILD",
            "-funsigned-char",
            "-fno-sanitize=undefined",
            "-Wno-implicit-fallthrough",
            "-Wno-sign-compare",
            "-Wno-missing-field-initializers",
            "-Wno-unused-parameter",
            "-Wno-unused-but-set-variable",
            "-Wno-unused-result",
            "-Wno-array-bounds",
        },
    });
    if (mod.resolved_target) |rt| {
        if (rt.result.os.tag == .linux) {
            mod.linkSystemLibrary("m", .{});
        }
    }
}

fn checkVersion(version: []const u8) void {
    const v = std.SemanticVersion.parse(version) catch
        std.debug.panic("-Dversion must be X.Y.Z, got \"{s}\"", .{version});
    if (v.pre != null or v.build != null) std.debug.panic("-Dversion must be plain X.Y.Z, got \"{s}\"", .{version});
    if (v.order(min_version) == .lt) std.debug.panic("-Dversion must be at least 0.2.0, got \"{s}\"", .{version});
}
