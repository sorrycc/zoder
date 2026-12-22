//! The tool registry and the immutable views agents see it through. Generic
//! over the tool type so that this file does not depend on `contracts.zig`,
//! which instantiates it.

const std = @import("std");
const types = @import("../model/types.zig");
const Allocator = std.mem.Allocator;

pub const Owner = union(enum) {
    builtin,
    mcp: []const u8,
    skill,
    agent,

    fn eql(a: Owner, b: Owner) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return if (a == .mcp) std.mem.eql(u8, a.mcp, b.mcp) else true;
    }
};

/// Old name, current name. Neither tool exists here; hooks match both names.
const alias_table = [_][2][]const u8{
    .{ "RunWorkflow", "Workflow" },
    .{ "ListPeers", "ListAgents" },
};

/// `Tool` needs the fields `spec: ToolSpec`, `deferred: bool`, `private: bool`.
pub fn Registry(comptime Tool: type) type {
    return struct {
        const Self = @This();
        const Entry = struct { owner: Owner, tool: Tool };

        gpa: Allocator,
        entries: std.ArrayList(Entry) = .empty,
        changes: u64 = 0,

        pub fn init(gpa: Allocator) Self {
            return .{ .gpa = gpa };
        }

        pub fn deinit(r: *Self) void {
            r.entries.deinit(r.gpa);
        }

        /// Replaces all tools of `owner`. On an error nothing changes. The
        /// specs must outlive the registry entry.
        pub fn setOwned(r: *Self, owner: Owner, tools: []const Tool) error{ OutOfMemory, Conflict }!void {
            for (tools, 0..) |t, i| {
                for (r.entries.items) |e| {
                    if (!e.owner.eql(owner) and std.mem.eql(u8, e.tool.spec.name, t.spec.name)) return error.Conflict;
                }
                for (tools[0..i]) |other| if (std.mem.eql(u8, other.spec.name, t.spec.name)) return error.Conflict;
            }
            try r.entries.ensureUnusedCapacity(r.gpa, tools.len);
            var kept: usize = 0;
            for (r.entries.items) |e| {
                if (e.owner.eql(owner)) continue;
                r.entries.items[kept] = e;
                kept += 1;
            }
            r.entries.shrinkRetainingCapacity(kept);
            for (tools) |t| r.entries.appendAssumeCapacity(.{ .owner = owner, .tool = t });
            r.changes += 1;
        }

        /// Resolves aliases. The pointer is valid until the next `setOwned`.
        pub fn find(r: *const Self, name: []const u8) ?*const Tool {
            const canonical = canonicalName(name);
            for (r.entries.items) |*e| if (std.mem.eql(u8, e.tool.spec.name, canonical)) return &e.tool;
            return null;
        }

        pub fn canonicalName(name: []const u8) []const u8 {
            for (alias_table) |row| if (std.mem.eql(u8, row[0], name)) return row[1];
            return name;
        }

        /// Other names of the tool `name`.
        pub fn aliases(name: []const u8, out: *[4][]const u8) [][]const u8 {
            var n: usize = 0;
            for (alias_table) |row| if (std.mem.eql(u8, row[1], canonicalName(name))) {
                out[n] = row[0];
                n += 1;
            };
            return out[0..n];
        }

        /// Up to three visible tools to offer for an unknown name.
        pub fn suggest(r: *const Self, view: *const ToolView, name: []const u8, out: *[3][]const u8) [][]const u8 {
            _ = r;
            _ = name; // phase 2 ranks by similarity
            const n = @min(view.names.len, out.len);
            @memcpy(out[0..n], view.names[0..n]);
            return out[0..n];
        }

        /// Changes with every `setOwned`.
        pub fn generation(r: *const Self) u64 {
            return r.changes;
        }
    };
}

/// Names are canonical. `allow = null` keeps everything.
pub const ViewFilter = struct {
    /// Private tools granted to this agent; not limited by the parent.
    add: []const []const u8 = &.{},
    allow: ?[]const []const u8 = null,
    deny: []const []const u8 = &.{},
    deny_agent_types: []const []const u8 = &.{},
};

/// Immutable. `names` is in byte order, which keeps request prefixes stable.
pub const ToolView = struct {
    names: []const []const u8 = &.{},
    denied_agent_types: []const []const u8 = &.{},

    pub fn contains(v: *const ToolView, canonical: []const u8) bool {
        for (v.names) |n| if (std.mem.eql(u8, n, canonical)) return true;
        return false;
    }

    /// Every tool of `registry` that is not private and passes the filter.
    pub fn mainView(arena: Allocator, registry: anytype, f: ViewFilter) error{OutOfMemory}!*ToolView {
        var names: std.ArrayList([]const u8) = .empty;
        for (registry.entries.items) |e| {
            const name = e.tool.spec.name;
            if (e.tool.private or listed(f.deny, name)) continue;
            if (f.allow) |allow| if (!listed(allow, name)) continue;
            try names.append(arena, name);
        }
        std.mem.sort([]const u8, names.items, {}, lessThan);
        const v = try arena.create(ToolView);
        v.* = .{ .names = names.items, .denied_agent_types = f.deny_agent_types };
        return v;
    }

    /// The declarations sent to the model; deferred tools are left out.
    pub fn specs(v: *const ToolView, registry: anytype, arena: Allocator) error{OutOfMemory}![]const types.ToolSpec {
        var out: std.ArrayList(types.ToolSpec) = .empty;
        for (v.names) |name| {
            const t = registry.find(name) orelse continue;
            if (!t.deferred) try out.append(arena, t.spec);
        }
        return out.items;
    }
};

fn listed(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "runtime registry: ownership, views and order" {
    const T = struct { spec: types.ToolSpec, deferred: bool = false, private: bool = false };
    const R = Registry(T);
    const tool = struct {
        fn make(name: []const u8) T {
            return .{ .spec = .{ .name = name, .description = "", .input_schema = .null } };
        }
    }.make;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: R = .init(std.testing.allocator);
    defer r.deinit();
    var hidden = tool("Hidden");
    hidden.private = true;
    var late = tool("Late");
    late.deferred = true;
    try r.setOwned(.builtin, &.{ tool("Write"), tool("Bash"), hidden, late });
    try std.testing.expectError(error.Conflict, r.setOwned(.{ .mcp = "s" }, &.{tool("Bash")}));
    try r.setOwned(.{ .mcp = "s" }, &.{tool("mcp__s__x")});
    try std.testing.expectEqual(2, r.generation());

    const v = try ToolView.mainView(a, &r, .{});
    try std.testing.expectEqual(4, v.names.len);
    try std.testing.expectEqualStrings("Bash", v.names[0]);
    try std.testing.expect(!v.contains("Hidden"));
    const specs = try v.specs(&r, a);
    try std.testing.expectEqual(3, specs.len);
    const some = try ToolView.mainView(a, &r, .{ .allow = &.{ "Bash", "Write" }, .deny = &.{"Bash"} });
    try std.testing.expectEqual(1, some.names.len);

    try r.setOwned(.{ .mcp = "s" }, &.{});
    try std.testing.expect(r.find("mcp__s__x") == null and r.find("Bash") != null);
    var buf: [4][]const u8 = undefined;
    try std.testing.expectEqualStrings("RunWorkflow", R.aliases("Workflow", &buf)[0]);
    try std.testing.expectEqualStrings("Workflow", R.canonicalName("RunWorkflow"));
    var three: [3][]const u8 = undefined;
    try std.testing.expectEqual(3, r.suggest(v, "Nope", &three).len);
}
