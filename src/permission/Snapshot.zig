//! The rules at one moment. Immutable and reference counted, so that a worker
//! can decide while the main thread changes the rules.

const Snapshot = @This();

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const rules = @import("rules.zig");
const Allocator = std.mem.Allocator;

arena: std.heap.ArenaAllocator,
refs: std.atomic.Value(u32) = .init(1),
allow: []const rules.Rule = &.{},
deny: []const rules.Rule = &.{},
ask: []const rules.Rule = &.{},
/// Canonicalized entries from `tools.exclude`. Owned by `Engine.arena`.
excluded_tools: []const []const u8 = &.{},
home: []const u8,
/// This program's own directory; always protected.
data_root: []const u8,
/// Usually `.qoder`.
config_dir_name: []const u8,
/// Current session plan file below `<data_root>/plans`, when in plan mode.
plan_file: ?[]const u8 = null,
/// Added while the session runs; they count like `--add-dir`.
directories: []const []const u8 = &.{},

/// `w` with the added directories.
pub fn workspace(s: *const Snapshot, a: Allocator, w: c.Workspace) Allocator.Error!c.Workspace {
    if (s.directories.len == 0) return w;
    var out = w;
    out.read_roots = try std.mem.concat(a, []const u8, &.{ w.read_roots, s.directories });
    out.write_roots = try std.mem.concat(a, []const u8, &.{ w.write_roots, s.directories });
    return out;
}

pub fn create(gpa: Allocator, base: struct { home: []const u8, data_root: []const u8, config_dir_name: []const u8 }) error{OutOfMemory}!*Snapshot {
    const s = try gpa.create(Snapshot);
    s.* = .{ .arena = .init(gpa), .home = base.home, .data_root = base.data_root, .config_dir_name = base.config_dir_name };
    return s;
}

pub fn retain(s: *Snapshot) *Snapshot {
    _ = s.refs.fetchAdd(1, .monotonic);
    return s;
}

/// Any thread.
pub fn release(s: *Snapshot) void {
    if (s.refs.fetchSub(1, .acq_rel) > 1) return;
    const gpa = s.arena.child_allocator;
    s.arena.deinit();
    gpa.destroy(s);
}

pub fn list(s: *const Snapshot, behavior: c.RuleBehavior) []const rules.Rule {
    return switch (behavior) {
        .allow => s.allow,
        .deny => s.deny,
        .ask => s.ask,
    };
}

/// A rule for the whole tool.
pub fn toolRule(s: *const Snapshot, behavior: c.RuleBehavior, tool: []const u8) ?rules.Rule {
    for (s.list(behavior)) |r| if (r.content == null and rules.toolMatches(r.tool, tool)) return r;
    return null;
}

/// Whether `tool` is excluded by `tools.exclude` settings.
pub fn isExcluded(s: *const Snapshot, tool: []const u8) bool {
    const canonical = c.Registry.canonicalName(tool);
    for (s.excluded_tools) |entry| {
        if (std.mem.startsWith(u8, entry, "mcp__")) {
            if (rules.toolMatches(entry, canonical)) return true;
        } else if (std.mem.eql(u8, entry, canonical)) {
            return true;
        }
    }
    return false;
}

pub fn hasContentRule(s: *const Snapshot, behavior: c.RuleBehavior, tool: []const u8) bool {
    for (s.list(behavior)) |r| if (r.content != null and std.mem.eql(u8, r.tool, tool)) return true;
    return false;
}
