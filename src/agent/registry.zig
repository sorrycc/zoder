//! The agents of a session: which definition of a name wins, what a requested
//! type means, and the list that the model gets. Follows QC
//! `agents/registry/agentRegistry.ts` and `agents/subagent-tool.ts`. Loading
//! blocks; the rest is main thread only.

const Registry = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const providers = @import("../config/providers.zig");
const definition = @import("definition.zig");
const builtin = @import("builtin.zig");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Definition = definition.Definition;

const max_depth = 16;
const max_files = 1000;
const max_file_bytes = 1 << 20;

/// A definition that cannot be used.
pub const Failure = struct {
    /// null when it could not be read that far.
    name: ?[]const u8 = null,
    location: []const u8,
    source: definition.Source,
    message: []const u8,
};

/// What one agent was told: a hash of the line of each type.
const Told = std.StringArrayHashMapUnmanaged(u64);

gpa: Allocator,
/// Only grows: running agents refer to replaced definitions.
arena: std.heap.ArenaAllocator,
/// For checks of models and efforts.
catalog: providers.Catalog,
texts: builtin.Builtin = undefined,
/// In the order in which the names first appeared.
active: std.StringArrayHashMapUnmanaged(*const Definition) = .empty,
failures: std.ArrayList(Failure) = .empty,
told: Told = .empty,
/// Of other agents than the main one, by id. Keys are in `gpa`.
agents: std.StringArrayHashMapUnmanaged(Told) = .empty,
/// Whether `QODER_SIMPLE_SYSTEM_PROMPT` selects lean built-in agent descriptions.
lean: bool = false,

/// With the built-in agents. `catalog` must outlive the registry.
pub fn init(gpa: Allocator, catalog: providers.Catalog) Allocator.Error!*Registry {
    const r = try gpa.create(Registry);
    r.* = .{ .gpa = gpa, .arena = .init(gpa), .catalog = catalog };
    errdefer r.destroy();
    const a = r.arena.allocator();
    r.texts = try .init(a);
    for (try r.texts.definitions(a)) |d| _ = try r.add(d);
    return r;
}

pub fn destroy(r: *Registry) void {
    r.told.deinit(r.gpa);
    for (r.agents.keys(), r.agents.values()) |k, *t| {
        r.gpa.free(k);
        t.deinit(r.gpa);
    }
    r.agents.deinit(r.gpa);
    const gpa = r.gpa;
    r.arena.deinit();
    gpa.destroy(r);
}

// ---- loading ----------------------------------------------------------------

pub const Sources = struct {
    /// Each is an `agents` directory; null leaves it out.
    user: ?[]const u8 = null,
    project: ?[]const u8 = null,
    /// The text of `--agents`.
    flag: ?[]const u8 = null,
};

/// The project wins over the user, and `--agents` over both.
pub fn load(r: *Registry, io: Io, s: Sources) Allocator.Error!void {
    if (s.user) |dir| try r.scan(io, dir, .user);
    if (s.project) |dir| try r.scan(io, dir, .project);
    const text = s.flag orelse return;
    const a = r.arena.allocator();
    const v = json.parse(a, text) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else r.fail(.{ .location = "--agents", .source = .flag, .message = "Invalid JSON in --agents flag" });
    switch (try definition.listFromJson(a, v, .flag)) {
        .ok => |list| for (list) |d| {
            _ = try r.add(d);
        },
        .bad => |why| try r.fail(.{ .location = "--agents", .source = .flag, .message = why }),
    }
}

pub const Registered = struct {
    registered: []const []const u8 = &.{},
    failed: []const Failure = &.{},
};

/// The `agents` object of an `initialize` request; copied. It wins over
/// everything else. The answer is allocated in `out`.
pub fn addSdk(r: *Registry, out: Allocator, v: json.Value) Allocator.Error!Registered {
    const a = r.arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    const before = r.failures.items.len;
    switch (try definition.listFromJson(a, try json.clone(a, v), .sdk)) {
        .ok => |list| for (list) |d| {
            if (try r.add(d)) try names.append(out, d.name);
        },
        .bad => |why| try r.fail(.{ .location = "initialize", .source = .sdk, .message = why }),
    }
    return .{ .registered = names.items, .failed = try out.dupe(Failure, r.failures.items[before..]) };
}

fn fail(r: *Registry, f: Failure) Allocator.Error!void {
    try r.failures.append(r.arena.allocator(), f);
}

/// False when it cannot be used; an earlier one with this name stays then.
/// Strings of `d` must be in `arena`.
fn add(r: *Registry, d: Definition) Allocator.Error!bool {
    const a = r.arena.allocator();
    if (try model.effortProblem(a, r.catalog, &d)) |why| {
        try r.fail(.{ .name = d.name, .location = d.location, .source = d.source, .message = try std.fmt.allocPrint(a, "Model/effort validation failed: {s}", .{why}) });
        return false;
    }
    const own = try a.create(Definition);
    own.* = d;
    try r.active.put(a, d.name, own);
    return true;
}

/// How many files may still be read.
const Budget = struct { left: usize = max_files, exceeded: bool = false };

/// Files of one directory before those below it, each in byte order.
fn scan(r: *Registry, io: Io, dir: []const u8, source: definition.Source) Allocator.Error!void {
    var budget: Budget = .{};
    try r.scanDir(io, dir, source, 0, &budget);
    if (budget.exceeded) try r.fail(.{ .location = dir, .source = source, .message = "There are too many agent files; the rest was skipped." });
}

fn scanDir(r: *Registry, io: Io, path: []const u8, source: definition.Source, depth: usize, budget: *Budget) Allocator.Error!void {
    if (depth > max_depth) return;
    const a = r.arena.allocator();
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| return switch (e) {
        error.FileNotFound => {},
        else => r.fail(.{ .location = path, .source = source, .message = try std.fmt.allocPrint(a, "Could not list directory: {t}", .{e}) }),
    };
    defer dir.close(io);
    var files: std.ArrayList([]const u8) = .empty;
    var below: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.name[0] == '_') continue;
        // Links are not followed.
        const list = if (e.kind == .directory) &below else if (e.kind == .file and std.mem.endsWith(u8, e.name, ".md")) &files else continue;
        if (files.items.len + below.items.len >= max_files) {
            budget.exceeded = true;
            break;
        }
        try list.append(a, try a.dupe(u8, e.name));
    }
    for ([_][][]const u8{ files.items, below.items }) |list| std.mem.sort([]const u8, list, {}, util.lessThan);
    for (files.items) |name| {
        if (budget.left == 0) {
            budget.exceeded = true;
            return;
        }
        budget.left -= 1;
        const file = try std.fs.path.join(a, &.{ path, name });
        const text = dir.readFileAlloc(io, name, a, .limited(max_file_bytes)) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try r.fail(.{ .location = file, .source = source, .message = try std.fmt.allocPrint(a, "Could not read file: {t}", .{e}) });
            continue;
        };
        switch (try definition.fromMarkdown(a, text, source, file)) {
            .ok => |d| _ = try r.add(d),
            .bad => |why| try r.fail(.{ .location = file, .source = source, .message = why }),
        }
    }
    for (below.items) |name| try r.scanDir(io, try std.fs.path.join(a, &.{ path, name }), source, depth + 1, budget);
}

// ---- types ------------------------------------------------------------------

pub fn get(r: *const Registry, name: []const u8) ?*const Definition {
    return r.active.get(name);
}

pub const Match = union(enum) {
    found: *const Definition,
    /// What the model is told.
    unknown: []const u8,
    ambiguous: []const u8,
};

/// The type that a call asks for. An exact name wins; otherwise case, blanks,
/// hyphens and underscores do not count.
pub fn match(r: *const Registry, a: Allocator, requested: []const u8) Allocator.Error!Match {
    if (r.active.get(requested)) |d| return .{ .found = d };
    var hits: std.ArrayList([]const u8) = .empty;
    for (r.active.keys()) |name| if (sameType(name, requested)) try hits.append(a, name);
    if (hits.items.len == 1) return .{ .found = r.active.get(hits.items[0]).? };
    if (hits.items.len == 0) return .{ .unknown = try std.fmt.allocPrint(a, "Unknown agent type: '{s}'. Available types: {s}", .{ requested, try std.mem.join(a, ", ", r.active.keys()) }) };
    return .{ .ambiguous = try std.fmt.allocPrint(a, "Agent type '{s}' is ambiguous. Use one of: {s}", .{ requested, try std.mem.join(a, ", ", hits.items) }) };
}

/// Other characters than ASCII must be the same.
fn sameType(x: []const u8, y: []const u8) bool {
    var i: usize = 0;
    var k: usize = 0;
    while (true) {
        while (i < x.len and ignored(x[i])) i += 1;
        while (k < y.len and ignored(y[k])) k += 1;
        if (i == x.len or k == y.len) return i == x.len and k == y.len;
        if (std.ascii.toLower(x[i]) != std.ascii.toLower(y[k])) return false;
        i += 1;
        k += 1;
    }
}

fn ignored(ch: u8) bool {
    return std.ascii.isWhitespace(ch) or ch == '-' or ch == '_';
}

/// Deny rules for the Agent tool; see `Engine.deniedAgents`.
pub const Denied = @import("../permission/Engine.zig").DeniedAgents;

fn listed(types: []const []const u8, name: []const u8) bool {
    for (types) |t| if (std.ascii.eqlIgnoreCase(t, name)) return true;
    return false;
}

/// Why an agent with the tools in `view` cannot start `d`, or null.
pub fn refusal(a: Allocator, d: *const Definition, view: *const c.ToolView, denied: Denied) Allocator.Error!?[]const u8 {
    if (builtin.refusal(d, view)) |text| return text;
    if (listed(view.denied_agent_types, d.name)) return try std.fmt.allocPrint(a, "Agent type '{s}' is disabled via disallowedTools configuration.", .{d.name});
    const missing = if (view.allowed_agent_types) |list| !listed(list, d.name) else false;
    const ruled_out = denied.all or missing or listed(denied.types, d.name);
    return if (ruled_out) try std.fmt.allocPrint(a, "Agent type '{s}' is not allowed by current permission settings.", .{d.name}) else null;
}

// ---- what the model is told -------------------------------------------------

/// The configured tools, not what the agent will really have.
fn toolPolicy(a: Allocator, d: *const Definition, view: *const c.ToolView) Allocator.Error![]const u8 {
    const own = if (d.tools) |list| try std.mem.join(a, ", ", list) else "*";
    const all = std.mem.eql(u8, own, "*");
    var without: std.ArrayList([]const u8) = .empty;
    for (d.disallowed_tools) |t| {
        // Tools that nobody has here would only confuse.
        const name = t[0 .. std.mem.findScalar(u8, t, '(') orelse t.len];
        if (!all or view.names.len == 0 or view.contains(name)) try without.append(a, t);
    }
    if (without.items.len == 0) return own;
    const text = try std.mem.join(a, ", ", without.items);
    return if (all) std.fmt.allocPrint(a, "All tools except {s}", .{text}) else std.fmt.allocPrint(a, "{s}; exclude {s}", .{ own, text });
}

fn toldOf(r: *Registry, agent: ?[]const u8) Allocator.Error!*Told {
    const id = agent orelse return &r.told;
    if (r.agents.getPtr(id)) |t| return t;
    const key = try r.gpa.dupe(u8, id);
    errdefer r.gpa.free(key);
    try r.agents.put(r.gpa, key, .empty);
    return r.agents.getPtr(id).?;
}

/// The list of types that `agent`, null for the main one, can start, or what
/// changed since the last time; null for nothing. `view` is what it sees.
pub fn reminder(r: *Registry, a: Allocator, agent: ?[]const u8, view: *const c.ToolView, denied: Denied) Allocator.Error!?[]const u8 {
    const told = try r.toldOf(agent);
    // Without the tool there is nothing to list.
    var now: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    if (view.contains("Agent")) for (r.active.values()) |d| {
        if (try refusal(a, d, view, denied) != null) continue;
        try now.put(a, d.name, try std.fmt.allocPrint(a, "- {s}: {s} (Tools: {s})", .{ d.name, r.texts.description(d, r.lean), try toolPolicy(a, d, view) }));
    };
    var whole = told.count() == 0;
    for (now.keys(), now.values()) |name, line| if (told.get(name)) |old| {
        whole = whole or old != std.hash.Wyhash.hash(0, line);
    };
    var added: std.ArrayList([]const u8) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    for (now.keys()) |name| if (whole or !told.contains(name)) try added.append(a, name);
    if (!whole) for (told.keys()) |name| if (!now.contains(name)) try removed.append(a, name);
    if (added.items.len == 0 and removed.items.len == 0) return null;
    for ([_][][]const u8{ added.items, removed.items }) |list| std.mem.sort([]const u8, list, {}, util.lessThan);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<system-reminder>\n");
    if (whole) {
        try out.appendSlice(a, "Available agent types for the Agent tool:\n");
    } else if (added.items.len > 0) try out.print(a, "New agent types available: {s}\n", .{try std.mem.join(a, ", ", added.items)});
    for (added.items) |name| try out.print(a, "{s}\n", .{now.get(name).?});
    if (removed.items.len > 0) try out.print(a, "Agent types no longer available: {s}\n", .{try std.mem.join(a, ", ", removed.items)});
    if (whole) try out.appendSlice(a, "\nWhen you launch multiple agents for independent work, send them in a single message with multiple tool uses so they run concurrently.\n");
    try out.appendSlice(a, "</system-reminder>\n");

    told.clearRetainingCapacity();
    try told.ensureTotalCapacity(r.gpa, now.count());
    // Names live as long as the registry.
    for (now.keys(), now.values()) |name, line| told.putAssumeCapacity(name, std.hash.Wyhash.hash(0, line));
    return out.items;
}

/// The conversation of `agent` was summarized: it gets the whole list again.
pub fn forget(r: *Registry, agent: ?[]const u8) void {
    const t = if (agent) |id| r.agents.getPtr(id) orelse return else &r.told;
    t.clearRetainingCapacity();
}

/// The agent is gone.
pub fn dropAgent(r: *Registry, agent: []const u8) void {
    var old = r.agents.fetchSwapRemove(agent) orelse return;
    r.gpa.free(old.key);
    old.value.deinit(r.gpa);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8 = "",
    r: *Registry,

    fn init(w: *World) !void {
        w.* = .{ .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{}), .r = try .init(testing.allocator, model.test_catalog) };
        w.root = try w.tmp.dir.realPathFileAlloc(testing.io, ".", w.arena.allocator());
    }

    fn deinit(w: *World) void {
        w.r.destroy();
        w.tmp.cleanup();
        w.arena.deinit();
    }

    fn path(w: *World, name: []const u8) ![]const u8 {
        return std.fs.path.join(w.arena.allocator(), &.{ w.root, name });
    }

    fn file(w: *World, name: []const u8, front: []const u8) !void {
        try util.writeFile(testing.io, try w.path(name), try std.fmt.allocPrint(w.arena.allocator(), "---\n{s}\n---\nBody of {s}", .{ front, name }));
    }
};

test "agent definition: which one wins" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    try w.file("user/both.md", "name: both\ndescription: user");
    try w.file("user/a.md", "name: twice\ndescription: first");
    try w.file("user/b.md", "name: twice\ndescription: second");
    try w.file("user/deep/er/zeta.md", "name: Zeta\ndescription: z");
    try w.file("user/_off.md", "name: off\ndescription: z");
    try w.file("user/_dir/off.md", "name: off\ndescription: z");
    try w.file("user/note.txt", "name: off\ndescription: z");
    try w.file("user/bad.md", "name: bad");
    try w.file("user/effort.md", "name: both\ndescription: z\nmodel: p/one\neffort: max");
    try w.file("project/both.md", "name: both\ndescription: project");
    try w.file("project/plan.md", "name: Plan\ndescription: own plan");
    const r = w.r;
    try r.load(testing.io, .{ .user = try w.path("user"), .project = try w.path("project"), .flag = "{\"json\":{\"description\":\"j\",\"prompt\":\"p\"}}" });
    try testing.expectEqualStrings("general-purpose,Explore,Plan,twice,both,Zeta,json", try std.mem.join(a, ",", r.active.keys()));
    try testing.expectEqualStrings("project", r.get("both").?.description);
    try testing.expectEqualStrings("second", r.get("twice").?.description);
    try testing.expectEqualStrings("Body of project/plan.md", r.get("Plan").?.prompt);
    try testing.expect(r.failures.items.len == 2 and r.failures.items[0].name == null and std.mem.endsWith(u8, r.failures.items[0].location, "user/bad.md"));
    try testing.expectEqualStrings("both", r.failures.items[1].name.?);
    try testing.expect(std.mem.find(u8, r.failures.items[1].message, "does not support effort \"max\"") != null);

    // The SDK wins. What it replaces stays valid.
    const old = r.get("json").?;
    const got = try r.addSdk(a, try json.parse(a, "{\"json\":{\"description\":\"sdk\",\"prompt\":\"q\"},\"off\":{\"description\":\"d\",\"prompt\":\"q\",\"model\":\"gone\",\"effort\":1}}"));
    try testing.expect(got.registered.len == 1 and got.failed.len == 1);
    try testing.expectEqualStrings("off", got.failed[0].name.?);
    try testing.expect(r.get("json").?.source == .sdk and std.mem.eql(u8, old.description, "j"));
    try testing.expect((try r.addSdk(a, try json.parse(a, "{\"x\":{\"prompt\":\"q\"}}"))).failed[0].name == null and r.get("x") == null);

    for ([_][]const u8{ "{", "[]" }) |text| {
        const before = r.failures.items.len;
        try r.load(testing.io, .{ .user = try w.path("nowhere"), .flag = text });
        try testing.expectEqual(before + 1, r.failures.items.len);
    }
}

test "agent definition: too many files" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    for (0..max_files) |i| try w.file(try std.fmt.allocPrint(a, "user/{d}.md", .{i}), try std.fmt.allocPrint(a, "name: n{d}\ndescription: d", .{i}));
    const before = w.r.active.count();
    try w.r.load(testing.io, .{ .user = try w.path("user") });
    try testing.expect(w.r.active.count() == before + max_files and w.r.failures.items.len == 0);
    // One more is reported, and the others are still read.
    try w.file("user/more.md", "name: more\ndescription: d");
    const again: *Registry = try .init(testing.allocator, model.test_catalog);
    defer again.destroy();
    try again.load(testing.io, .{ .user = try w.path("user") });
    try testing.expect(again.active.count() == before + max_files and again.failures.items.len == 1);
}

test "agent definition: requested types" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    try w.r.load(testing.io, .{ .flag = "{\"code-review\":{\"description\":\"j\",\"prompt\":\"p\"},\"Code Review\":{\"description\":\"j\",\"prompt\":\"p\"}}" });
    for ([_][2][]const u8{ .{ "explore", "Explore" }, .{ "GENERAL_purpose", "general-purpose" }, .{ " general purpose ", "general-purpose" }, .{ "code-review", "code-review" } }) |x|
        try testing.expectEqualStrings(x[1], (try w.r.match(a, x[0])).found.name);
    try testing.expectEqualStrings("Agent type 'codereview' is ambiguous. Use one of: code-review, Code Review", (try w.r.match(a, "codereview")).ambiguous);
    try testing.expectEqualStrings("Unknown agent type: 'Explorer'. Available types: general-purpose, Explore, Plan, code-review, Code Review", (try w.r.match(a, "Explorer")).unknown);
}

test "agent definition: the list for the model" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const r = w.r;
    try w.file("user/a.md", "name: alpha\ndescription: a\ntools: [Read]\ndisallowedTools: Bash");
    try w.file("user/z.md", "name: Zeta\ndescription: z\ndisallowedTools: [Bash, Nope]");
    try r.load(testing.io, .{ .user = try w.path("user"), .flag = "{\"both\":{\"description\":\"project one\",\"prompt\":\"p\",\"tools\":\"Read, Bash(git *), Agent(Explore, Plan)\"}}" });
    const view: c.ToolView = .{ .names = &.{ "Agent", "Bash", "Edit", "Read", "Write" } };
    const text = (try r.reminder(a, null, &view, .{})).?;
    // The same lines as in a request of QC, apart from tools only it has.
    try testing.expect(std.mem.startsWith(u8, text, "<system-reminder>\nAvailable agent types for the Agent tool:\n- Explore: Fast read-only search agent"));
    try testing.expect(std.mem.find(u8, text, "naming conventions. (Tools: All tools except Edit, Write, Agent)\n- Plan: ") != null);
    try testing.expect(std.mem.find(u8, text, "(Tools: All tools except Edit, Write, Agent)\n- Zeta: z (Tools: All tools except Bash)\n- alpha: a (Tools: Read; exclude Bash)\n- both: project one (Tools: Read, Bash(git *), Agent(Explore, Plan))\n- general-purpose: ") != null);
    try testing.expect(std.mem.endsWith(u8, text, " (Tools: *)\n\nWhen you launch multiple agents for independent work, send them in a single message with multiple tool uses so they run concurrently.\n</system-reminder>\n"));
    try testing.expect(try r.reminder(a, null, &view, .{}) == null);

    // Each agent on its own, and nothing for one that cannot start others.
    const child: c.ToolView = .{ .names = &.{"Read"} };
    try testing.expect(try r.reminder(a, "a1", &child, .{}) == null);
    try testing.expectEqualStrings(text, (try r.reminder(a, "a2", &view, .{})).?);
    try testing.expect(try r.reminder(a, null, &view, .{}) == null);
    r.forget("a2");
    try testing.expectEqualStrings(text, (try r.reminder(a, "a2", &view, .{})).?);
    r.dropAgent("a2");
    r.dropAgent("a2");
    try testing.expectEqual(1, r.agents.count());

    // Only what changed.
    _ = try r.addSdk(a, try json.parse(a, "{\"new\":{\"description\":\"n\",\"prompt\":\"p\"}}"));
    try testing.expectEqualStrings("<system-reminder>\nNew agent types available: new\n- new: n (Tools: *)\nAgent types no longer available: Plan, alpha\n</system-reminder>\n", (try r.reminder(a, null, &view, .{ .types = &.{ "ALPHA", "Plan" } })).?);
    // Another description brings the whole list again.
    _ = try r.addSdk(a, try json.parse(a, "{\"new\":{\"description\":\"m\",\"prompt\":\"p\"}}"));
    const again = (try r.reminder(a, null, &view, .{ .types = &.{"Plan"} })).?;
    try testing.expect(std.mem.find(u8, again, "Available agent types for the Agent tool:\n- Explore") != null and std.mem.find(u8, again, "- new: m") != null);

    const denied: c.ToolView = .{ .names = &.{ "Agent", "Skill" }, .denied_agent_types = &.{"zeta"} };
    try testing.expectEqualStrings("Agent type 'Explore' is unavailable because no usable exploration tools are available to it.", (try refusal(a, r.get("Explore").?, &denied, .{})).?);
    try testing.expectEqualStrings("Agent type 'Zeta' is disabled via disallowedTools configuration.", (try refusal(a, r.get("Zeta").?, &denied, .{})).?);
    try testing.expectEqualStrings("Agent type 'Plan' is not allowed by current permission settings.", (try refusal(a, r.get("Plan").?, &denied, .{ .all = true })).?);
    try testing.expect(try refusal(a, r.get("Plan").?, &denied, .{}) == null);

    // Goal tools are excluded from Explore and Plan in the Agent reminder.
    r.forget(null);
    const with_goals: c.ToolView = .{ .names = &.{ "Agent", "Bash", "CreateGoal", "Edit", "GetGoal", "Read", "UpdateGoal", "Write" } };
    const goal_text = (try r.reminder(a, null, &with_goals, .{})).?;
    try testing.expect(std.mem.find(u8, goal_text, "(Tools: All tools except CreateGoal, UpdateGoal, GetGoal, Edit, Write, Agent)") != null);
}
