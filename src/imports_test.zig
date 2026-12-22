//! Checks the file-level dependency rules by scanning `@import` lines.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// `file` may import only files whose path starts with one of `allowed`.
const Rule = struct { file: []const u8, allowed: []const []const u8 };
const rules = [_]Rule{
    .{ .file = "runtime/Cancel.zig", .allowed = &.{} },
    .{ .file = "runtime/Runtime.zig", .allowed = &.{ "base/", "runtime/Cancel.zig" } },
    .{ .file = "model/types.zig", .allowed = &.{ "base/", "config/", "runtime/Cancel.zig" } },
    .{ .file = "runtime/registry.zig", .allowed = &.{"model/types.zig"} },
    .{ .file = "runtime/contracts.zig", .allowed = &.{ "base/", "config/", "model/types.zig", "runtime/" } },
    .{ .file = "runtime/Turn.zig", .allowed = &.{ "base/", "model/types.zig", "model/history.zig", "model/tokens.zig", "runtime/" } },
};

const Graph = std.StringArrayHashMapUnmanaged([]const []const u8);

fn load(arena: Allocator, io: Io) !Graph {
    var graph: Graph = .empty;
    var dir = try Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    while (try walker.next(io)) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.basename, ".zig")) continue;
        const file = try arena.dupe(u8, e.path);
        const text = try dir.readFileAlloc(io, file, arena, .limited(4 << 20));
        var deps: std.ArrayList([]const u8) = .empty;
        var rest: []const u8 = text;
        while (std.mem.find(u8, rest, "@import(\"")) |at| {
            rest = rest[at + 9 ..];
            const end = std.mem.findScalar(u8, rest, '"') orelse break;
            if (!std.mem.endsWith(u8, rest[0..end], ".zig")) continue;
            const parent = std.fs.path.dirname(file) orelse "";
            const full = try std.fs.path.resolve(arena, &.{ "/", parent, rest[0..end] });
            try deps.append(arena, full[1..]);
        }
        try graph.put(arena, file, deps.items);
    }
    return graph;
}

fn findCycle(arena: Allocator, graph: Graph, file: []const u8, done: *std.StringHashMapUnmanaged(void), stack: *std.ArrayList([]const u8)) !bool {
    for (stack.items) |s| if (std.mem.eql(u8, s, file)) {
        try stack.append(arena, file);
        return true;
    };
    if (done.contains(file)) return false;
    try stack.append(arena, file);
    for (graph.get(file) orelse &.{}) |dep| if (try findCycle(arena, graph, dep, done, stack)) return true;
    _ = stack.pop();
    try done.put(arena, file, {});
    return false;
}

test "imports: no file cycles and layering rules hold" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const graph = try load(arena, std.testing.io);
    try std.testing.expect(graph.count() > 10);

    var done: std.StringHashMapUnmanaged(void) = .empty;
    var failed = false;
    for (graph.keys()) |file| {
        var stack: std.ArrayList([]const u8) = .empty;
        if (try findCycle(arena, graph, file, &done, &stack)) {
            std.debug.print("import cycle: {s}\n", .{try std.mem.join(arena, " -> ", stack.items)});
            return error.ImportCycle;
        }
    }
    for (rules) |rule| {
        for (graph.get(rule.file) orelse continue) |dep| {
            const ok = for (rule.allowed) |prefix| {
                if (std.mem.startsWith(u8, dep, prefix)) break true;
            } else false;
            if (!ok) {
                std.debug.print("{s} must not import {s}\n", .{ rule.file, dep });
                failed = true;
            }
        }
    }
    // base/git.zig is the only file in base that knows about cancellation.
    for (graph.keys(), graph.values()) |file, deps| {
        if (!std.mem.startsWith(u8, file, "base/")) continue;
        for (deps) |dep| {
            const cancel_from_git = std.mem.eql(u8, file, "base/git.zig") and std.mem.eql(u8, dep, "runtime/Cancel.zig");
            if (!std.mem.startsWith(u8, dep, "base/") and !cancel_from_git) {
                std.debug.print("{s} must not import {s}\n", .{ file, dep });
                failed = true;
            }
        }
    }
    try std.testing.expect(!failed);
}
