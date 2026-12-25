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

        /// Whether anybody but `owner` has a tool with this name.
        pub fn takenFrom(r: *const Self, owner: Owner, name: []const u8) bool {
            for (r.entries.items) |e| if (!e.owner.eql(owner) and std.mem.eql(u8, e.tool.spec.name, name)) return true;
            return false;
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

        /// Up to three visible tools to offer for an unknown name, the most
        /// similar first.
        pub fn suggest(r: *const Self, view: *const ToolView, name: []const u8, out: *[3][]const u8) [][]const u8 {
            const Empty: []const struct { spec: types.ToolSpec } = &.{};
            return r.suggestWithExtra(view, Empty, name, out);
        }

        pub fn suggestWithExtra(r: *const Self, view: *const ToolView, extra_tools: anytype, name: []const u8, out: *[3][]const u8) [][]const u8 {
            var distances: [3]usize = undefined;
            var n: usize = 0;
            for (view.names) |candidate| {
                if (r.find(candidate)) |t| {
                    if (!isAvailable(t)) continue;
                } else if (r.entries.items.len > 0) {
                    const in_extra = for (extra_tools) |*et| {
                        if (std.mem.eql(u8, et.spec.name, candidate) and isAvailable(et)) break true;
                    } else false;
                    if (!in_extra) continue;
                }
                const d = editDistance(name, candidate);
                var at = n;
                while (at > 0 and distances[at - 1] > d) at -= 1;
                if (at == out.len) continue;
                if (n < out.len) n += 1;
                var i = n - 1;
                while (i > at) : (i -= 1) {
                    out[i] = out[i - 1];
                    distances[i] = distances[i - 1];
                }
                out[at] = candidate;
                distances[at] = d;
            }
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
    /// Per-scope extra tool names not in the shared Registry (e.g. `StructuredOutput`).
    extra: []const []const u8 = &.{},
    allow: ?[]const []const u8 = null,
    deny: []const []const u8 = &.{},
    deny_agent_types: []const []const u8 = &.{},
    /// Of the main view only; null allows all.
    allow_agent_types: ?[]const []const u8 = null,
};

/// Immutable. `names` is in byte order, which keeps request prefixes stable.
pub const ToolView = struct {
    names: []const []const u8 = &.{},
    denied_agent_types: []const []const u8 = &.{},
    /// null allows all. Child agents have the limit of their parent, too.
    allowed_agent_types: ?[]const []const u8 = null,
    /// True for the main conversation, false for subagent views derived from it.
    is_main: bool = true,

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
        v.* = .{ .names = names.items, .denied_agent_types = f.deny_agent_types, .allowed_agent_types = f.allow_agent_types, .is_main = true };
        return v;
    }

    /// The view of a child agent: what the parent has, narrowed by `allow`,
    /// plus the private tools in `add`, minus `deny`.
    pub fn derive(parent: *const ToolView, registry: anytype, arena: Allocator, f: ViewFilter) error{ OutOfMemory, NotPrivate }!*ToolView {
        var names: std.ArrayList([]const u8) = .empty;
        for (parent.names) |name| {
            if (f.allow) |allow| if (!listed(allow, name)) continue;
            if (!listed(f.deny, name)) try names.append(arena, name);
        }
        for (f.add) |name| {
            // Anything else would give back a tool the parent was denied.
            const t = registry.find(name) orelse return error.NotPrivate;
            if (!t.private) return error.NotPrivate;
            if (!listed(f.deny, name) and !listed(names.items, name)) try names.append(arena, t.spec.name);
        }
        for (f.extra) |name| {
            if (!listed(f.deny, name) and !listed(names.items, name)) try names.append(arena, name);
        }
        std.mem.sort([]const u8, names.items, {}, lessThan);
        const v = try arena.create(ToolView);
        v.* = .{
            .names = names.items,
            .denied_agent_types = try std.mem.concat(arena, []const u8, &.{ parent.denied_agent_types, f.deny_agent_types }),
            .allowed_agent_types = parent.allowed_agent_types,
            .is_main = false,
        };
        return v;
    }

    /// A copy that depends on nothing else.
    pub fn clone(v: *const ToolView, a: Allocator) error{OutOfMemory}!*ToolView {
        const out = try a.create(ToolView);
        out.* = .{
            .names = try dupeList(a, v.names),
            .denied_agent_types = try dupeList(a, v.denied_agent_types),
            .allowed_agent_types = if (v.allowed_agent_types) |list| try dupeList(a, list) else null,
            .is_main = v.is_main,
        };
        return out;
    }

    fn dupeList(a: Allocator, list: []const []const u8) error{OutOfMemory}![]const []const u8 {
        const out = try a.alloc([]const u8, list.len);
        for (out, list) |*x, s| x.* = try a.dupe(u8, s);
        return out;
    }

    /// The declarations sent to the model; deferred tools are left out.
    pub fn specs(v: *const ToolView, registry: anytype, arena: Allocator) error{OutOfMemory}![]const types.ToolSpec {
        const Empty: []const struct { spec: types.ToolSpec, deferred: bool = false } = &.{};
        return v.specsWithExtra(registry, Empty, arena);
    }

    /// Like `specs`, also resolving per-scope `extra_tools` not stored in `registry`.
    pub fn specsWithExtra(v: *const ToolView, registry: anytype, extra_tools: anytype, arena: Allocator) error{OutOfMemory}![]const types.ToolSpec {
        var declared_names: std.ArrayList([]const u8) = .empty;
        for (v.names) |name| {
            if (registry.find(name)) |t| {
                if (!t.deferred and isAvailable(t)) try declared_names.append(arena, name);
                continue;
            }
            for (extra_tools) |*et| {
                if (std.mem.eql(u8, et.spec.name, name)) {
                    if (!et.deferred and isAvailable(et)) try declared_names.append(arena, name);
                    break;
                }
            }
        }
        const declared_view: ToolView = .{
            .names = declared_names.items,
            .denied_agent_types = v.denied_agent_types,
            .allowed_agent_types = v.allowed_agent_types,
            .is_main = v.is_main,
        };
        var out: std.ArrayList(types.ToolSpec) = .empty;
        for (declared_names.items) |name| {
            if (registry.find(name)) |t| {
                var spec = t.spec;
                if (@hasField(@TypeOf(t.*), "vtable")) {
                    if (t.vtable.describe) |desc| {
                        spec.description = try desc(t.ptr, arena, &declared_view);
                    }
                }
                try out.append(arena, spec);
                continue;
            }
            for (extra_tools) |*et| {
                if (std.mem.eql(u8, et.spec.name, name)) {
                    var spec = et.spec;
                    if (@hasField(@TypeOf(et.*), "vtable")) {
                        if (et.vtable.describe) |desc| {
                            spec.description = try desc(et.ptr, arena, &declared_view);
                        }
                    }
                    try out.append(arena, spec);
                    break;
                }
            }
        }
        return out.items;
    }
};

fn isAvailable(t: anytype) bool {
    const T = @TypeOf(t.*);
    if (@hasField(T, "vtable")) {
        const V = @typeInfo(@FieldType(T, "vtable")).pointer.child;
        if (@hasField(V, "available")) {
            if (t.vtable.available) |f| return f(t.ptr);
        }
    }
    return true;
}

fn listed(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

const max_distance_len = 64;

/// Levenshtein distance; only the first bytes of long names count.
fn editDistance(a_full: []const u8, b_full: []const u8) usize {
    const a = a_full[0..@min(a_full.len, max_distance_len)];
    const b = b_full[0..@min(b_full.len, max_distance_len)];
    var row: [max_distance_len + 1]usize = undefined;
    for (row[0 .. b.len + 1], 0..) |*x, i| x.* = i;
    for (a, 1..) |ca, i| {
        var diagonal = row[0];
        row[0] = i;
        for (b, 1..) |cb, j| {
            const above = row[j];
            row[j] = @min(@min(above, row[j - 1]) + 1, diagonal + @intFromBool(ca != cb));
            diagonal = above;
        }
    }
    return row[b.len];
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

test "runtime registry: suggestions are ranked like QC" {
    const T = struct { spec: types.ToolSpec };
    const r: Registry(T) = .init(std.testing.allocator);
    const view: ToolView = .{ .names = &.{ "Agent", "Bash", "Edit", "Glob", "Grep", "Read", "Write" } };
    // Captured from QC.
    const cases = [_][4][]const u8{
        .{ "Reed", "Read", "Grep", "Agent" },
        .{ "Nope", "Bash", "Edit", "Glob" },
        .{ "Globb", "Glob", "Grep", "Agent" },
        .{ "edit", "Edit", "Write", "Agent" },
    };
    for (cases) |row| {
        var three: [3][]const u8 = undefined;
        for (r.suggest(&view, row[0], &three), row[1..]) |got, want| try std.testing.expectEqualStrings(want, got);
    }
}

test "runtime registry: a child view never exceeds its parent" {
    const T = struct { spec: types.ToolSpec, deferred: bool = false, private: bool = false };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Registry(T) = .init(std.testing.allocator);
    defer r.deinit();
    const spec = struct {
        fn spec(name: []const u8) types.ToolSpec {
            return .{ .name = name, .description = "", .input_schema = .null };
        }
    }.spec;
    try r.setOwned(.builtin, &.{ .{ .spec = spec("A") }, .{ .spec = spec("B") }, .{ .spec = spec("P"), .private = true } });
    const parent = try ToolView.mainView(a, &r, .{ .deny = &.{"B"} });
    const child = try parent.derive(&r, a, .{ .add = &.{"P"}, .allow = &.{ "A", "B" } });
    try std.testing.expect(child.contains("A") and child.contains("P") and !child.contains("B"));
    try std.testing.expectError(error.NotPrivate, parent.derive(&r, a, .{ .add = &.{"B"} }));
    const less = try child.derive(&r, a, .{ .deny = &.{"P"} });
    try std.testing.expect(!less.contains("P"));
    try std.testing.expect(parent.is_main and !child.is_main and !less.is_main);
    const cloned_child = try child.clone(a);
    try std.testing.expect(!cloned_child.is_main);
}

test "runtime registry: ToolView.specs invokes describe with declared tools only" {
    const V = struct {
        describe: ?*const fn (*anyopaque, Allocator, *const ToolView) Allocator.Error![]const u8 = null,
    };
    const T = struct {
        ptr: *anyopaque = undefined,
        spec: types.ToolSpec,
        vtable: *const V,
        deferred: bool = false,
        private: bool = false,
    };
    const Probe = struct {
        fn describe(_: *anyopaque, a: Allocator, view: *const ToolView) Allocator.Error![]const u8 {
            return std.fmt.allocPrint(a, "main={any} read={any} late={any}", .{
                view.is_main,
                view.contains("Read"),
                view.contains("Late"),
            });
        }
    };
    const probe_vt: V = .{ .describe = Probe.describe };
    const plain_vt: V = .{};
    var dummy: u8 = 0;

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Registry(T) = .init(std.testing.allocator);
    defer r.deinit();
    try r.setOwned(.builtin, &.{
        .{ .ptr = &dummy, .spec = .{ .name = "Dyn", .description = "static", .input_schema = .null }, .vtable = &probe_vt },
        .{ .ptr = &dummy, .spec = .{ .name = "Read", .description = "", .input_schema = .null }, .vtable = &plain_vt },
        .{ .ptr = &dummy, .spec = .{ .name = "Late", .description = "", .input_schema = .null }, .vtable = &plain_vt, .deferred = true },
    });

    const main_view = try ToolView.mainView(a, &r, .{});
    const main_specs = try main_view.specs(&r, a);
    try std.testing.expectEqualStrings("main=true read=true late=false", main_specs[0].description);

    const sub_view = try main_view.derive(&r, a, .{ .deny = &.{"Read"} });
    const sub_specs = try sub_view.specs(&r, a);
    try std.testing.expectEqualStrings("main=false read=false late=false", sub_specs[0].description);
}
