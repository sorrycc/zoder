//! What an agent may do: its tools, its permission mode and how many agents
//! there can be. Follows QC `agents/agent-setup.ts`, `agents/run-subagent.ts`
//! and `agents/subagent-limits.ts`.

const std = @import("std");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const mcp_names = @import("../mcp/names.zig");
const mcp_tools = @import("../mcp/tools.zig");
const Definition = @import("definition.zig").Definition;
const builtin = @import("builtin.zig");
const names = @import("tool_names.zig");
const Allocator = std.mem.Allocator;

// ---- limits -----------------------------------------------------------------

pub const Limits = struct {
    /// Of nesting; agents at this depth cannot start others.
    depth: u32 = 1,
    /// Of agents that the Agent tool started.
    concurrent: u32 = 20,

    pub const depth_env = "QODER_CLI_MAX_SUBAGENT_SPAWN_DEPTH";
    pub const concurrent_env = "QODER_CLI_MAX_CONCURRENT_SUBAGENTS";

    pub fn fromEnv(env: *const std.process.Environ.Map) Limits {
        const default: Limits = .{};
        return .{ .depth = positive(env, depth_env) orelse default.depth, .concurrent = positive(env, concurrent_env) orelse default.concurrent };
    }

    fn positive(env: *const std.process.Environ.Map, name: []const u8) ?u32 {
        const n = std.fmt.parseInt(u53, util.trimSpace(util.getenv(env, name)), 10) catch return null;
        return if (n == 0) null else std.math.cast(u32, n) orelse std.math.maxInt(u32);
    }
};

// ---- tools ------------------------------------------------------------------

pub const Options = struct {
    definition: *const Definition,
    /// What the parent sees now, not everything there is.
    parent: *const c.ToolView,
    registry: *const c.Registry,
    /// Of the new agent; the main conversation has 0.
    depth: u32,
    max_depth: u32,
    background: bool,
    /// Tools of its own MCP servers: `Acquired.tool_names`.
    private: []const []const u8 = &.{},
    /// Keys of servers of the session that it names or shares. Their tools
    /// come on top of the listed ones.
    servers: []const []const u8 = &.{},
    /// Extra per-scope tool names (not in the shared Registry) to include.
    extra_names: []const []const u8 = &.{},
    /// Additional execution-local disallowed tool patterns (e.g. workflow agent constraints).
    extra_disallowed: []const []const u8 = &.{},
};

pub const Built = union(enum) {
    ok: struct {
        view: *c.ToolView,
        /// Entries of `disallowedTools` that restrict nothing, for a warning.
        ignored: []const []const u8,
    },
    /// Why the agent cannot start; for the model.
    bad: []const u8,
};

/// `view` is immutable: call this again when `Registry.generation` or the tools
/// of the parent changed.
pub fn build(a: Allocator, options: Options) error{ OutOfMemory, NotPrivate }!Built {
    const d = options.definition;
    var named = d.*;
    if (d.tools) |list| named.tools = try mcpRules(a, list);
    named.disallowed_tools = try mcpRules(a, d.disallowed_tools);
    var o = options;
    o.definition = &named;
    var types: std.ArrayList([]const u8) = .empty;
    var ignored: std.ArrayList([]const u8) = .empty;
    for (d.disallowed_tools) |entry| {
        if (agentTypes(entry)) |list| {
            try splitTypes(a, &types, list);
        } else if (d.source != .builtin and std.mem.findScalar(u8, entry, '(') != null) try ignored.append(a, entry);
    }

    var allow: std.ArrayList([]const u8) = .empty;
    var deny: std.ArrayList([]const u8) = .empty;
    var hidden = false; // tools that only `mcp_call` reaches
    for (o.parent.names) |name| {
        if (refuses(&o, name)) try deny.append(a, name) else if (selects(&o, name) and fits(&o, name)) {
            try allow.append(a, name);
            hidden = hidden or isHidden(&o, name);
        }
    }
    for (o.private) |name| {
        if (refuses(&o, name)) try deny.append(a, name) else hidden = hidden or isHidden(&o, name);
    }
    if (hidden) try allow.appendSlice(a, &mcp_entries);
    const view = try o.parent.derive(o.registry, a, .{ .add = o.private, .extra = o.extra_names, .allow = allow.items, .deny = deny.items, .deny_agent_types = types.items });
    if (builtin.refusal(d, view)) |text| return .{ .bad = text };
    if (view.names.len == 0) return .{ .bad = try std.fmt.allocPrint(a, "Agent type '{s}' is unavailable because its resolved tool set is empty.", .{d.name}) };
    return .{ .ok = .{ .view = view, .ignored = ignored.items } };
}

/// What a definition leaves of the tools when the main conversation is an agent
/// of its type. Everything is in `a`.
pub const MainLimits = struct {
    deny: []const []const u8 = &.{},
    deny_types: []const []const u8 = &.{},
    /// From `Agent(a, b)` in its tools; null for all.
    allow_types: ?[]const []const u8 = null,
};

pub fn mainLimits(a: Allocator, d: *const Definition, registry: *const c.Registry) Allocator.Error!MainLimits {
    var named = d.*;
    if (d.tools) |list| named.tools = try mcpRules(a, list);
    named.disallowed_tools = try mcpRules(a, d.disallowed_tools);
    const o: Options = .{ .definition = &named, .parent = &.{}, .registry = registry, .depth = 0, .max_depth = 1, .background = false };
    var deny: std.ArrayList([]const u8) = .empty;
    var hidden = false;
    for (registry.entries.items) |*e| {
        const name = e.tool.spec.name;
        if (takenAway(&o, name) or !selects(&o, name)) try deny.append(a, name) else hidden = hidden or e.tool.deferred;
    }
    if (hidden) {
        // Without these nothing could be done with the others.
        var kept: usize = 0;
        for (deny.items) |name| if (!listed(&mcp_entries, name) or takenAway(&o, name)) {
            deny.items[kept] = name;
            kept += 1;
        };
        deny.shrinkRetainingCapacity(kept);
    }
    var only: std.ArrayList([]const u8) = .empty;
    if (d.tools) |list| for (list) |entry| if (agentTypes(entry)) |types| try splitTypes(a, &only, types);
    var without: std.ArrayList([]const u8) = .empty;
    for (d.disallowed_tools) |entry| if (agentTypes(entry)) |types| try splitTypes(a, &without, types);
    return .{ .deny = deny.items, .deny_types = without.items, .allow_types = if (only.items.len > 0) only.items else null };
}

fn splitTypes(a: Allocator, out: *std.ArrayList([]const u8), list: []const u8) Allocator.Error!void {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |t| if (util.trimSpace(t).len > 0) try out.append(a, util.trimSpace(t));
}

/// The entries with the names of MCP tools as the registry spells them.
fn mcpRules(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*x, entry| x.* = try mcp_names.rule(a, entry);
    return out;
}

/// They look up, describe and call tools that are not declared.
const mcp_entries = [_][]const u8{ "mcp_list", "mcp_get", "mcp_call" };

fn isHidden(o: *const Options, name: []const u8) bool {
    return if (o.registry.find(name)) |t| t.deferred else false;
}

/// `a, b` of `Agent(a, b)`.
fn agentTypes(entry: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, entry, "Agent(") or entry[entry.len - 1] != ')') return null;
    const list = entry["Agent(".len .. entry.len - 1];
    return if (list.len == 0 or std.mem.findScalar(u8, list, ')') != null) null else list;
}

/// Whether the definition asks for the tool `name`.
fn selects(o: *const Options, name: []const u8) bool {
    const list = o.definition.tools orelse return true;
    for (list) |entry| {
        if (std.mem.eql(u8, entry, "*") or matches(o, entry, name)) return true;
        // The types only bind the main conversation.
        if (agentTypes(entry) != null and std.mem.eql(u8, name, "Agent")) return true;
    }
    for (o.servers) |key| if (ofServer(mcpName(o, name) orelse return false, key)) return true;
    return false;
}

/// What no agent may have, or this one must not have.
fn refuses(o: *const Options, name: []const u8) bool {
    if (listed(&names.never, name)) return true;
    if (std.mem.eql(u8, name, "Agent") and o.depth >= o.max_depth) return true;
    return takenAway(o, name);
}

/// By `disallowedTools`.
fn takenAway(o: *const Options, name: []const u8) bool {
    for (o.definition.disallowed_tools) |entry| {
        if (std.mem.eql(u8, entry, "*") or matches(o, entry, name)) return true;
        // Every type, as in permission rules.
        if (std.mem.eql(u8, name, "Agent")) if (agentTypes(entry)) |list| {
            var it = std.mem.splitScalar(u8, list, ',');
            while (it.next()) |t| if (std.mem.eql(u8, util.trimSpace(t), "*")) return true;
        };
    }
    for (o.extra_disallowed) |entry| {
        const open = std.mem.findScalar(u8, entry, '(');
        const tool_only = if (open != null and std.mem.endsWith(u8, entry, ")")) entry[0..open.?] else entry;
        if (std.mem.eql(u8, tool_only, "*") or matches(o, tool_only, name)) return true;
    }
    return false;
}

/// Agents in the background keep only some of the built-in tools.
fn fits(o: *const Options, name: []const u8) bool {
    return !o.background or listed(&names.background, name) or listed(&mcp_entries, name) or mcpName(o, name) != null;
}

/// A name, `mcp__*`, `mcp__<server>__*` or `mcp__<server>`, as in permission rules.
fn matches(o: *const Options, entry: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, c.Registry.canonicalName(entry), name)) return true;
    const full = mcpName(o, name) orelse return false;
    if (std.mem.eql(u8, entry, full) or std.mem.eql(u8, entry, "mcp__*")) return true;
    if (!std.mem.startsWith(u8, entry, "mcp__")) return false;
    const rest = entry["mcp__".len..];
    return ofServer(full, if (std.mem.endsWith(u8, rest, "__*")) rest[0 .. rest.len - "__*".len] else rest);
}

/// `mcp__<server>__<tool>`, also when the host gave the tool another name.
fn mcpName(o: *const Options, name: []const u8) ?[]const u8 {
    if (o.registry.find(name)) |t| if (mcp_tools.bound(t)) |x| return x.qualified;
    return if (std.mem.startsWith(u8, name, "mcp__")) name else null;
}

fn ofServer(full: []const u8, key: []const u8) bool {
    const rest = full["mcp__".len..];
    return key.len > 0 and std.mem.startsWith(u8, rest, key) and std.mem.startsWith(u8, rest[key.len..], "__");
}

fn listed(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

// ---- permission mode --------------------------------------------------------

pub const Mode = union(enum) {
    ok: struct {
        /// null follows the parent.
        mode: ?c.PermissionMode,
        /// For stderr.
        warning: ?[]const u8 = null,
    },
    /// Why the agent cannot start; for the model.
    bad: []const u8,
};

/// What the definition declares, for `Scope.declared_permission_mode`. Case and
/// separators in the name do not count.
pub fn permissionMode(a: Allocator, d: *const Definition, bypass_disabled: bool) Allocator.Error!Mode {
    const raw = d.permission_mode orelse return .{ .ok = .{ .mode = null } };
    var key: std.ArrayList(u8) = .empty;
    for (raw) |ch| if (std.ascii.isAlphanumeric(ch)) try key.append(a, std.ascii.toLower(ch));
    const Known = enum { default, acceptedits, dontask, bypasspermissions, yolo, auto, plan };
    const known = std.meta.stringToEnum(Known, key.items) orelse {
        if (key.items.len == 0) return .{ .ok = .{ .mode = null } };
        return .{ .ok = .{ .mode = null, .warning = try std.fmt.allocPrint(a, "Agent type '{s}' has the unknown permissionMode \"{s}\"; it is ignored.", .{ d.name, util.cutUtf8(raw, 64) }) } };
    };
    return switch (known) {
        .default => .{ .ok = .{ .mode = .default } },
        .acceptedits => .{ .ok = .{ .mode = .accept_edits } },
        .dontask => .{ .ok = .{ .mode = .dont_ask } },
        .bypasspermissions, .yolo => if (bypass_disabled)
            .{ .ok = .{ .mode = .accept_edits, .warning = try std.fmt.allocPrint(a, "Agent type '{s}' asks for bypassPermissions, which the settings disable; it uses acceptEdits.", .{d.name}) } }
        else
            .{ .ok = .{ .mode = .bypass_permissions } },
        .auto => .{ .ok = .{ .mode = null, .warning = try std.fmt.allocPrint(a, "Agent type '{s}' asks for the permission mode auto, which is not supported; it is ignored.", .{d.name}) } },
        .plan => .{ .bad = try std.fmt.allocPrint(a, "Agent type '{s}' requires plan mode, which is not supported.", .{d.name}) },
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const World = struct {
    arena: std.heap.ArenaAllocator,
    registry: c.Registry,
    parent: *c.ToolView = undefined,

    fn init(w: *World) !void {
        w.* = .{ .arena = .init(testing.allocator), .registry = .init(testing.allocator) };
        try w.registry.setOwned(.builtin, &.{ tool("Agent"), tool("AskUserQuestion"), tool("Bash"), tool("Cron"), tool("Edit"), tool("Glob"), tool("Grep"), tool("Read"), tool("Skill"), tool("Write") });
        var far = tool("mcp__far__c");
        far.deferred = true;
        var own = tool("mcp__own__d");
        own.private = true;
        try w.registry.setOwned(.{ .mcp = "db" }, &.{ tool("mcp__db__a"), tool("mcp__db2__b"), far, own, tool("mcp_list"), tool("mcp_get"), tool("mcp_call") });
        w.parent = try .mainView(w.arena.allocator(), &w.registry, .{ .deny = &.{"Glob"} });
    }

    fn deinit(w: *World) void {
        w.registry.deinit();
        w.arena.deinit();
    }

    fn tool(name: []const u8) c.Tool {
        const none: *const c.Tool.VTable = &.{ .traits = undefined, .validate = undefined, .permission_target = undefined, .run = undefined };
        return .{ .ptr = undefined, .spec = .{ .name = name, .description = "", .input_schema = .null }, .vtable = none };
    }

    const Case = struct {
        tools: ?[]const []const u8 = null,
        without: []const []const u8 = &.{},
        background: bool = false,
        max_depth: u32 = 1,
        private: []const []const u8 = &.{},
        servers: []const []const u8 = &.{},
        want: []const u8,
    };

    fn built(w: *World, x: Case) !Built {
        const d = try w.arena.allocator().create(Definition);
        d.* = .{ .name = "x", .description = "", .prompt = "", .tools = x.tools, .disallowed_tools = x.without, .source = .user, .location = "" };
        return build(w.arena.allocator(), .{ .definition = d, .parent = w.parent, .registry = &w.registry, .depth = 1, .max_depth = x.max_depth, .background = x.background, .private = x.private, .servers = x.servers });
    }
};

test "subagent toolset: what an agent gets" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const mcp = " mcp__db2__b mcp__db__a mcp__far__c mcp_call mcp_get mcp_list";
    for ([_]World.Case{
        // Never more than the parent has, and no questions to the user.
        .{ .want = "Bash Cron Edit Grep Read Skill Write" ++ mcp },
        .{ .tools = &.{"*"}, .max_depth = 2, .want = "Agent Bash Cron Edit Grep Read Skill Write" ++ mcp },
        .{ .background = true, .want = "Bash Edit Grep Read Skill Write" ++ mcp },
        .{ .tools = &.{ "Read", "Glob", "Nope", "AskUserQuestion", "Bash(git *)" }, .want = "Read" },
        .{ .tools = &.{ "Read", "Agent(Explore, Plan)" }, .max_depth = 2, .want = "Agent Read" },
        .{ .tools = &.{ "Read", "Agent" }, .want = "Read" },
        .{ .tools = &.{ "Read", "Agent" }, .without = &.{"Agent(*)"}, .max_depth = 2, .want = "Read" },
        .{ .tools = &.{"mcp__db__*"}, .want = "mcp__db__a" },
        .{ .tools = &.{"mcp__db__a"}, .background = true, .want = "mcp__db__a" },
        // Without the entries nobody could call a tool that is not declared.
        .{ .tools = &.{"mcp__far__*"}, .want = "mcp__far__c mcp_call mcp_get mcp_list" },
        .{ .tools = &.{"mcp__*"}, .without = &.{"mcp_get"}, .want = "mcp__db2__b mcp__db__a mcp__far__c mcp_call mcp_list" },
        .{ .tools = &.{"Read"}, .servers = &.{"db"}, .want = "Read mcp__db__a" },
        .{ .tools = &.{"Read"}, .private = &.{"mcp__own__d"}, .background = true, .want = "Read mcp__own__d" },
        .{ .tools = &.{"Read"}, .private = &.{"mcp__own__d"}, .without = &.{"mcp__own__d"}, .want = "Read" },
        .{ .without = &.{ "mcp__*", "Bash", "Write", "Edit" }, .want = "Cron Grep Read Skill mcp_call mcp_get mcp_list" },
        .{ .tools = &.{ "Read", "mcp__db__a", "mcp__db2__b" }, .without = &.{"mcp__db__*"}, .want = "Read mcp__db2__b" },
        .{ .tools = &.{ "Read", "mcp__db__a", "mcp__db2__b" }, .without = &.{"mcp__db"}, .want = "Read mcp__db2__b" },
    }) |x| {
        const got = (try w.built(x)).ok;
        try testing.expectEqualStrings(x.want, try std.mem.join(w.arena.allocator(), " ", got.view.names));
    }
}

test "subagent toolset: types, refusals and entries without effect" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const got = (try w.built(.{ .without = &.{ "Agent(Plan, x y)", "Bash(rm *)", "Edit" }, .max_depth = 5, .want = "" })).ok;
    try testing.expect(got.view.contains("Agent") and got.view.contains("Bash") and !got.view.contains("Edit"));
    try testing.expectEqualStrings("Plan|x y", try std.mem.join(a, "|", got.view.denied_agent_types));
    try testing.expectEqualStrings("Bash(rm *)", try std.mem.join(a, "|", got.ignored));
    for ([_]World.Case{ .{ .tools = &.{"Nope"}, .want = "" }, .{ .without = &.{"*"}, .want = "" } }) |x|
        try testing.expectEqualStrings("Agent type 'x' is unavailable because its resolved tool set is empty.", (try w.built(x)).bad);
    try testing.expectError(error.NotPrivate, w.built(.{ .private = &.{"Bash"}, .want = "" }));

    const texts: builtin.Builtin = try .init(a);
    const list = try texts.definitions(a);
    const base: Options = .{ .definition = &list[1], .parent = w.parent, .registry = &w.registry, .depth = 1, .max_depth = 5, .background = true };
    const explore = (try build(a, base)).ok;
    try testing.expectEqualStrings("Bash Grep Read Skill mcp__db2__b mcp__db__a mcp__far__c mcp_call mcp_get mcp_list", try std.mem.join(a, " ", explore.view.names));
    try testing.expectEqual(0, explore.ignored.len);
    var o = base;
    o.parent = &.{ .names = &.{"Skill"} };
    try testing.expectEqualStrings("Agent type 'Explore' is unavailable because no usable exploration tools are available to it.", (try build(a, o)).bad);
}

test "subagent toolset: limits" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(Limits{ .depth = 1, .concurrent = 20 }, Limits.fromEnv(&env));
    for ([_]struct { []const u8, u32 }{ .{ "3", 3 }, .{ " 7 ", 7 }, .{ "0", 20 }, .{ "-1", 20 }, .{ "x", 20 }, .{ "1.5", 20 }, .{ "99999999999", std.math.maxInt(u32) } }) |x| {
        try env.put(Limits.concurrent_env, x[0]);
        try testing.expectEqual(x[1], Limits.fromEnv(&env).concurrent);
    }
}

test "effective mode: what definitions declare" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { text: ?[]const u8, want: ?c.PermissionMode, off: bool = false, warns: bool = false };
    for ([_]Case{
        .{ .text = null, .want = null },
        .{ .text = "", .want = null },
        .{ .text = "Default", .want = .default },
        .{ .text = "accept_edits", .want = .accept_edits },
        .{ .text = "acceptEdits", .want = .accept_edits },
        .{ .text = "DONT-ASK", .want = .dont_ask },
        .{ .text = "yolo", .want = .bypass_permissions },
        .{ .text = "bypass permissions", .want = .bypass_permissions },
        .{ .text = "bypassPermissions", .want = .accept_edits, .off = true, .warns = true },
        .{ .text = "auto", .want = null, .warns = true },
        .{ .text = "whatever", .want = null, .warns = true },
    }) |x| {
        const d: Definition = .{ .name = "x", .description = "", .prompt = "", .permission_mode = x.text, .source = .user, .location = "" };
        const got = (try permissionMode(a, &d, x.off)).ok;
        try testing.expectEqual(x.want, got.mode);
        try testing.expectEqual(x.warns, got.warning != null);
    }
    const d: Definition = .{ .name = "x", .description = "", .prompt = "", .permission_mode = "Plan", .source = .user, .location = "" };
    try testing.expectEqualStrings("Agent type 'x' requires plan mode, which is not supported.", (try permissionMode(a, &d, false)).bad);
}

test "subagent toolset: servers whose names are not ASCII" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const name = try mcp_names.qualified(a, "搜索", "find");
    try w.registry.setOwned(.{ .mcp = "search" }, &.{World.tool(name)});
    w.parent = try .mainView(a, &w.registry, .{ .allow = &.{ "Read", name } });
    for ([_][]const u8{ "mcp__搜索", "mcp__搜索__*", "mcp__搜索__find" }) |entry| {
        const without = (try w.built(.{ .without = &.{entry}, .want = "" })).ok;
        try testing.expect(without.view.contains("Read") and !without.view.contains(name));
        const only = (try w.built(.{ .tools = &.{entry}, .want = "" })).ok;
        try testing.expect(!only.view.contains("Read") and only.view.contains(name));
    }
}
