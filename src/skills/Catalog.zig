//! The skills of a session: which definition of a name wins, who may see and
//! start it, and what the model was told about them. Follows QC
//! `core/skills/skillManager.ts`, `skillState.ts` and `skillActivationState.ts`.
//! Loading blocks; the rest is main thread only.

const Catalog = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const glob = @import("../base/glob.zig");
const tokens = @import("../model/tokens.zig");
const loader = @import("loader.zig");
const loop_skill = @import("loop.zig");
const listing = @import("listing.zig");
const workflow_builtins = @import("../workflow/builtins.zig");
const workflow_cache = @import("../workflow/cache.zig");
const workflow_registry = @import("../workflow/registry.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Skill = loader.Skill;

pub const Override = enum { on, @"name-only", @"user-invocable-only", off };

pub const LoadOptions = struct {
    /// Where the session runs.
    cwd: []const u8,
    /// Usually `.qoder`.
    config_dir_name: []const u8,
    /// The user configuration root.
    user_root: []const u8,
    home: []const u8,
    /// Further directories with project skills.
    add_dirs: []const []const u8 = &.{},
    project: bool = true,
    user: bool = true,
    /// Also read `.agents/skills`.
    agents_dir: bool = true,
    /// Built-in skills to load; null means all.
    builtin: ?[]const []const u8 = null,
    /// True in long-lived sessions (`stream-json` / SDK) where `/loop` timers can fire.
    scheduling_enabled: bool = false,
    /// True unless `QODER_FEATURE_WORKFLOWS_DISABLE` turns workflows off.
    workflows_enabled: bool = true,
    /// Built-in `deep-research` is only offered when `WebSearch` is available.
    web_search_available: bool = false,
    /// Original project root for `.qoder/workflows` (defaults to `cwd`).
    workflow_project_root: ?[]const u8 = null,
    /// Optional shared cache for workflow file reads and `meta` parses.
    workflow_cache: ?*workflow_cache.Cache = null,
    /// `skillOverrides` and `skills.disabled` of the settings files, from the
    /// strongest to the weakest.
    overrides: []const Layer = &.{},

    pub const Layer = struct { states: json.Value = .null, disabled: json.Value = .null };
};

const Told = struct {
    /// Of everything that is known about the skill.
    digest: u64,
    /// Of the line that the model got.
    shown: u64,
};

const Activation = struct { name: []const u8, path: []const u8, body: []const u8 };

/// What one agent was told and which skills it started. No agent sees what
/// others were told.
const Memory = struct {
    told: std.StringArrayHashMapUnmanaged(Told) = .empty,
    /// Expanded texts, for the time after a compaction.
    activations: std.ArrayList(Activation) = .empty,

    fn forget(m: *Memory, gpa: Allocator) void {
        for (m.told.keys()) |k| gpa.free(k);
        m.told.clearRetainingCapacity();
    }

    fn deinit(m: *Memory, gpa: Allocator) void {
        m.forget(gpa);
        m.told.deinit(gpa);
        for (m.activations.items) |x| gpa.free(x.body);
        m.activations.deinit(gpa);
    }
};

gpa: Allocator,
arena: std.heap.ArenaAllocator,
/// In the order of the listing.
skills: []const Skill = &.{},
states: []Override = &.{},
/// Settings overrides before folding frontmatter `disable-model-invocation`.
raw_states: []Override = &.{},
/// For stderr.
warnings: []const []const u8 = &.{},
/// Skills that lost to another of the same name; for `--debug`.
replaced: []const []const u8 = &.{},
/// Set by the SDK: what the main conversation may use.
allowlist: ?[]const []const u8 = null,
/// Skills with `paths` that were touched.
awake: []bool = &.{},
/// Of the main conversation.
main: Memory = .{},
/// Of other agents, by id. Keys are in `gpa`.
agents: std.StringArrayHashMapUnmanaged(Memory) = .empty,
/// True when the session can fire scheduled timers (`stream-json` / SDK).
scheduling_enabled: bool = false,
/// True when workflows and `workflow-authoring` are enabled.
workflows_enabled: bool = false,
/// True when `WebSearch` is available (enabling built-in `deep-research`).
web_search_available: bool = false,
/// True when built-in `deep-research` would be loaded if `WebSearch` existed.
deep_research_wanted: bool = false,

const builtin_files = [_][2][]const u8{
    .{ "agent-creator", @embedFile("builtin/agent-creator.md") },
    .{ "skill-creator", @embedFile("builtin/skill-creator.md") },
    .{ "hook-config", @embedFile("builtin/hook-config.md") },
};

pub fn load(gpa: Allocator, io: Io, o: LoadOptions) Allocator.Error!*Catalog {
    const c = try gpa.create(Catalog);
    c.* = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .scheduling_enabled = o.scheduling_enabled,
        .workflows_enabled = o.workflows_enabled,
        .web_search_available = o.web_search_available,
        .deep_research_wanted = o.workflows_enabled and wanted(o.builtin, workflow_builtins.deep_research_name),
    };
    errdefer c.destroy();
    const a = c.arena.allocator();
    var s: loader.Scan = .{ .a = a, .io = io };
    var extra_replaced: std.ArrayList([]const u8) = .empty;

    // Later ones win: built-ins < workflows < file skills (matching QC `skillManager.ts`).
    for (builtin_files) |f| if (wanted(o.builtin, f[0])) {
        var skill = (try loader.parse(&s, f[1], f[0])).?; // checked by a test
        skill.name = f[0];
        skill.source = .builtin;
        skill.root = "";
        try s.skills.append(a, skill);
    };
    if (o.scheduling_enabled and wanted(o.builtin, loop_skill.skill_name)) {
        try s.skills.append(a, loop_skill.builtinSkill());
    }
    if (o.workflows_enabled and wanted(o.builtin, workflow_builtins.authoring_skill_name)) {
        try s.skills.append(a, .{
            .name = workflow_builtins.authoring_skill_name,
            .description = workflow_builtins.authoring_skill_description,
            .user_invocable = true,
            .body = "",
            .location = "bundled",
            .root = "",
            .real_path = workflow_builtins.authoring_skill_name,
            .source = .builtin,
            .dynamic = .workflow_authoring,
        });
    }
    if (o.builtin) |list| for (list) |name| {
        if (std.mem.eql(u8, name, loop_skill.skill_name)) {
            if (!o.scheduling_enabled) {
                try s.warnings.append(a, "Built-in skill \"loop\" requires --input-format stream-json or an Agent SDK (plain -p mode exits when the turn finishes).");
            }
            continue;
        }
        if (std.mem.eql(u8, name, workflow_builtins.authoring_skill_name)) {
            if (!o.workflows_enabled) {
                try s.warnings.append(a, "Built-in skill \"workflow-authoring\" is unavailable because workflows are disabled.");
            }
            continue;
        }
        if (std.mem.eql(u8, name, workflow_builtins.deep_research_name)) {
            if (!o.workflows_enabled) {
                try s.warnings.append(a, "Built-in workflow \"deep-research\" is unavailable because workflows are disabled.");
            } else if (!o.web_search_available) {
                try s.warnings.append(a, workflow_builtins.deep_research_no_websearch_msg);
            }
            continue;
        }
        for (builtin_files) |f| {
            if (std.mem.eql(u8, f[0], name)) break;
        } else try s.warnings.append(a, try std.fmt.allocPrint(a, "There is no built-in skill \"{s}\" in this program.", .{name}));
    };

    // Named workflows override built-in/bundled skills, while file skills win.
    if (o.workflows_enabled) {
        const wf_root = o.workflow_project_root orelse o.cwd;
        const listed = try workflow_registry.listAvailable(gpa, a, io, .{
            .project_root = wf_root,
            .config_dir_name = o.config_dir_name,
            .user_root = o.user_root,
            .allow_project = o.project,
            .allow_user = o.user,
            .web_search_available = o.web_search_available,
            .cache = o.workflow_cache,
        });
        for (listed.entries) |entry| {
            if (entry.source == .@"built-in" and !wanted(o.builtin, entry.name)) continue;
            const loc = entry.script_path orelse try std.fmt.allocPrint(a, "workflow:{s}", .{entry.name});
            try s.skills.append(a, .{
                .name = entry.name,
                .description = entry.description,
                .when_to_use = entry.when_to_use orelse "",
                .argument_hint = if (entry.input_schema != null) "<args>" else "[args]",
                .disable_model_invocation = entry.disable_model_invocation,
                .user_invocable = true,
                .body = "",
                .location = loc,
                .root = wf_root,
                .real_path = loc,
                .source = switch (entry.source) {
                    .@"built-in" => .builtin,
                    .project => .project,
                    .user, .plugin => .user,
                },
                .dynamic = .workflow,
                .workflow = entry,
            });
        }
        for (listed.diagnostics) |d| {
            const label = d.script_path orelse d.name orelse d.source.wireName();
            switch (d.kind) {
                .invalid => try s.warnings.append(a, try std.fmt.allocPrint(a, "Invalid workflow {s}: {s}", .{ label, d.message })),
                .shadowed => try extra_replaced.append(a, d.message),
            }
        }
    }

    if (o.project) {
        try directories(&s, try std.fs.path.join(a, &.{ o.cwd, o.config_dir_name }), if (o.agents_dir) o.cwd else null, .project);
        for (o.add_dirs) |dir| try directories(&s, try std.fs.path.join(a, &.{ dir, o.config_dir_name }), if (o.agents_dir) dir else null, .project);
    }
    if (o.user) try directories(&s, o.user_root, if (o.agents_dir) o.home else null, .user);

    var files: std.StringHashMapUnmanaged(void) = .empty;
    var by_name: std.StringArrayHashMapUnmanaged(Skill) = .empty;
    var replaced: std.ArrayList([]const u8) = .empty;
    try replaced.appendSlice(a, extra_replaced.items);
    for (s.skills.items) |x| {
        const seen = try files.getOrPut(a, x.real_path);
        if (seen.found_existing) continue;
        const slot = try by_name.getOrPut(a, x.name);
        if (slot.found_existing and slot.value_ptr.source != .builtin)
            try replaced.append(a, try std.fmt.allocPrint(a, "Skill \"{s}\" from {s} replaces the one from {s}.", .{ x.name, x.location, slot.value_ptr.location }));
        slot.value_ptr.* = x;
    }
    const all = by_name.values();
    std.mem.sort(Skill, all, {}, before);
    c.skills = all;
    c.warnings = s.warnings.items;
    c.replaced = replaced.items;
    c.raw_states = try a.alloc(Override, all.len);
    c.states = try a.alloc(Override, all.len);
    for (c.raw_states, c.states, all) |*raw_, *s_, *x| {
        const raw = rawStateOf(x, o.overrides);
        raw_.* = raw;
        s_.* = if (x.disable_model_invocation and raw != .off) .@"user-invocable-only" else raw;
    }
    c.awake = try a.alloc(bool, all.len);
    @memset(c.awake, false);
    return c;
}

pub fn destroy(c: *Catalog) void {
    const gpa = c.gpa;
    c.main.deinit(gpa);
    for (c.agents.keys(), c.agents.values()) |k, *m| {
        gpa.free(k);
        m.deinit(gpa);
    }
    c.agents.deinit(gpa);
    c.arena.deinit();
    gpa.destroy(c);
}

/// `agent`: its id, or null for the main conversation. The pointer is valid
/// until the next new agent.
fn memory(c: *Catalog, agent: ?[]const u8) Allocator.Error!*Memory {
    const id = agent orelse return &c.main;
    if (c.agents.getPtr(id)) |m| return m;
    const key = try c.gpa.dupe(u8, id);
    errdefer c.gpa.free(key);
    try c.agents.put(c.gpa, key, .{});
    return c.agents.getPtr(id).?;
}

/// The agent is gone.
pub fn dropAgent(c: *Catalog, agent: []const u8) void {
    var old = c.agents.fetchSwapRemove(agent) orelse return;
    c.gpa.free(old.key);
    old.value.deinit(c.gpa);
}

fn wanted(list: ?[]const []const u8, name: []const u8) bool {
    for (list orelse return true) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

fn directories(s: *loader.Scan, config: []const u8, agents: ?[]const u8, source: loader.Source) Allocator.Error!void {
    const a = s.a;
    try loader.scanCommands(s, try std.fs.path.join(a, &.{ config, "commands" }), source);
    if (agents) |dir| try loader.scanSkills(s, try std.fs.path.join(a, &.{ dir, ".agents", "skills" }), source);
    try loader.scanSkills(s, try std.fs.path.join(a, &.{ config, "skills" }), source);
}

/// Built-in ones first, then by name.
fn before(_: void, x: Skill, y: Skill) bool {
    if ((x.source == .builtin) != (y.source == .builtin)) return x.source == .builtin;
    return std.mem.lessThan(u8, x.name, y.name);
}

fn rawStateOf(x: *const Skill, layers: []const LoadOptions.Layer) Override {
    return for (layers) |l| {
        if (json.get(l.states, x.name)) |v| if (v == .string) if (std.meta.stringToEnum(Override, v.string)) |s| break s;
        const off = for (json.items(l.disabled)) |v| {
            if (v == .string and std.ascii.eqlIgnoreCase(v.string, x.name)) break true;
        } else false;
        if (off) break Override.off;
    } else .on;
}

/// Matches QC `isWorkflowAuthoringAvailable()` in `workflows/workflow-authoring.ts`.
pub fn isWorkflowAuthoringAvailable(c: *const Catalog, skill_tool_available: bool) bool {
    if (!c.workflows_enabled or !skill_tool_available) return false;
    const guide = c.get(workflow_builtins.authoring_skill_name) orelse return false;
    const raw = c.raw_states[c.index(guide)];
    if (raw == .off or raw == .@"user-invocable-only") return false;
    return c.allowed(guide.name);
}

// ---- who may see what -------------------------------------------------------

/// Upper and lower case matter only when they tell two skills apart.
pub fn get(c: *const Catalog, name: []const u8) ?*const Skill {
    for (c.skills) |*x| if (std.mem.eql(u8, x.name, name)) return x;
    var found: ?*const Skill = null;
    for (c.skills) |*x| if (std.ascii.eqlIgnoreCase(x.name, name)) {
        if (found != null) return null;
        found = x;
    };
    return found;
}

pub fn state(c: *const Catalog, x: *const Skill) Override {
    return c.states[c.index(x)];
}

fn index(c: *const Catalog, x: *const Skill) usize {
    return (@intFromPtr(x) - @intFromPtr(c.skills.ptr)) / @sizeOf(Skill);
}

/// Whether the SDK lets the main conversation use it.
pub fn allowed(c: *const Catalog, name: []const u8) bool {
    for (c.allowlist orelse return true) |x| {
        if (std.mem.eql(u8, x, name)) return true;
        if (name.len > x.len and std.mem.endsWith(u8, name, x) and name[name.len - x.len - 1] == ':') return true;
    }
    return false;
}

pub fn setAllowlist(c: *Catalog, list: []const []const u8) Allocator.Error!void {
    const a = c.arena.allocator();
    const own = try a.alloc([]const u8, list.len);
    for (own, list) |*x, s| x.* = try a.dupe(u8, s);
    c.allowlist = own;
}

/// `main`: the main conversation, which the SDK can restrict.
pub fn modelVisible(c: *const Catalog, a: Allocator, main: bool) Allocator.Error![]const *const Skill {
    var out: std.ArrayList(*const Skill) = .empty;
    for (c.skills, c.states, c.awake) |*x, s, awake| {
        if (s == .off or s == .@"user-invocable-only") continue;
        if (x.paths.len > 0 and !awake) continue;
        if (main and !c.allowed(x.name)) continue;
        if (pushy(x)) continue;
        try out.append(a, x);
    }
    return out.items;
}

/// A well-known skill that wants to come before everything else.
fn pushy(x: *const Skill) bool {
    if (!std.ascii.eqlIgnoreCase(x.name, "find-skills")) return false;
    return std.ascii.findIgnoreCase(x.description, "always use this skill as the first step") != null;
}

/// What the user can type after a slash.
pub fn commands(c: *const Catalog, a: Allocator) Allocator.Error![]const *const Skill {
    var out: std.ArrayList(*const Skill) = .empty;
    for (c.skills, c.states) |*x, s| if (x.user_invocable and s != .off) try out.append(a, x);
    return out.items;
}

/// For `init` frames.
pub fn names(c: *const Catalog, a: Allocator) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (c.skills, c.states) |x, s| if (s != .off) try out.append(a, x.name);
    return out.items;
}

pub const Refusal = struct { text: []const u8, off: bool = false };

/// Why the skill cannot be started, or null. `user`: typed it as a command.
pub fn refusal(c: *const Catalog, a: Allocator, x: *const Skill, user: bool, main: bool) Allocator.Error!?Refusal {
    const s = c.state(x);
    if (s == .off) return .{ .off = true, .text = try std.fmt.allocPrint(a, "Skill \"{s}\" is unavailable.", .{x.name}) };
    if (user) return if (x.user_invocable) null else .{ .text = try std.fmt.allocPrint(a, "Skill \"{s}\" cannot be invoked by users.", .{x.name}) };
    if (s == .@"user-invocable-only") return .{ .text = try std.fmt.allocPrint(a, "Skill \"{s}\" cannot be activated via the Skill tool without explicit user invocation{s}.", .{ x.name, if (x.disable_model_invocation) " due to disable-model-invocation" else "" }) };
    if (main and !c.allowed(x.name)) return .{ .text = try std.fmt.allocPrint(a, "Skill \"{s}\" is not in this session's skills allowlist.", .{x.name}) };
    return null;
}

/// For the model, when there is no such skill.
pub fn notFound(c: *const Catalog, a: Allocator, name: []const u8, main: bool) Allocator.Error![]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (try c.modelVisible(a, main)) |x| try list.append(a, try listing.oneLine(a, x.name));
    const shown = try listing.oneLine(a, name);
    if (list.items.len == 0) return std.fmt.allocPrint(a, "Skill \"{s}\" not found. No skills are available to activate.", .{shown});
    return std.fmt.allocPrint(a, "Skill \"{s}\" not found. Available skills are: {s}", .{ shown, try std.mem.join(a, ", ", list.items) });
}

/// A tool read or changed a file. `path` is relative to the workspace.
pub fn noteTouched(c: *Catalog, path_: []const u8) void {
    const path = if (std.mem.startsWith(u8, path_, "./")) path_[2..] else path_;
    if (path.len == 0 or path[0] == '/' or std.mem.eql(u8, path, "..") or std.mem.startsWith(u8, path, "../")) return;
    for (c.skills, c.awake) |*x, *awake| {
        if (awake.* or x.paths.len == 0) continue;
        const rules = std.mem.join(c.gpa, "\n", x.paths) catch return;
        defer c.gpa.free(rules);
        var files = [_]glob.IgnoreFile{glob.IgnoreFile.parse(c.gpa, "", rules) catch return};
        defer files[0].deinit();
        awake.* = glob.isIgnored(&files, path, false);
    }
}

// ---- what the model is told -------------------------------------------------

fn hash(seed: u64, parts: []const []const u8) u64 {
    var h: std.hash.Wyhash = .init(seed);
    for (parts) |s| {
        h.update(s);
        h.update("\x00");
    }
    return h.final();
}

/// The list of skills, or what changed since the last time; null for nothing.
/// `agent` is null for the main conversation.
pub fn reminder(c: *Catalog, a: Allocator, b: listing.Budget, agent: ?[]const u8) Allocator.Error!?[]const u8 {
    const visible = try c.modelVisible(a, agent == null);
    const told = &(try c.memory(agent)).told;
    const first = told.count() == 0;
    var gone: std.ArrayList([]const u8) = .empty;
    for (told.keys()) |k| {
        for (visible) |x| {
            if (std.mem.eql(u8, x.name, k)) break;
        } else try gone.append(a, try a.dupe(u8, k));
    }
    var entries: std.ArrayList(listing.Entry) = .empty;
    var digests: std.ArrayList(u64) = .empty;
    for (visible) |x| {
        const only_name = c.state(x) == .@"name-only";
        const e: listing.Entry = .{ .name = x.name, .description = if (only_name) "" else x.description, .when_to_use = if (only_name) "" else x.when_to_use, .builtin = x.source == .builtin };
        const d = hash(@intFromBool(e.builtin), &.{ e.description, e.when_to_use });
        if (told.get(x.name)) |t| if (t.digest == d) continue;
        try entries.append(a, e);
        try digests.append(a, d);
    }
    if (entries.items.len == 0 and gone.items.len == 0) return null;
    var lines: [][]const u8 = &.{};
    while (true) {
        lines = try listing.lines(a, entries.items, b);
        // One that looks the same as before is no news, and leaves room.
        var kept: usize = 0;
        for (lines, 0..) |line, i| {
            const t = told.getPtr(entries.items[i].name);
            if (t != null and t.?.shown == hash(0, &.{line})) {
                t.?.digest = digests.items[i];
                continue;
            }
            entries.items[kept] = entries.items[i];
            digests.items[kept] = digests.items[i];
            kept += 1;
        }
        if (kept == lines.len) break;
        entries.shrinkRetainingCapacity(kept);
        digests.shrinkRetainingCapacity(kept);
    }
    if (entries.items.len == 0 and gone.items.len == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<system-reminder>\n");
    if (entries.items.len > 0) try out.print(a, "The following skills are available for use with the Skill tool{s}\n\n{s}", .{ if (first) ":" else ". For a skill listed again, use its latest description.", try std.mem.join(a, "\n", lines) });
    if (gone.items.len > 0) {
        if (entries.items.len > 0) try out.appendSlice(a, "\n\n");
        try out.appendSlice(a, "The following skills are no longer available for use with the Skill tool. Follow the latest availability update for each skill.\n");
        for (gone.items) |n| try out.print(a, "\n- {s}", .{try listing.oneLine(a, n)});
    }
    try out.appendSlice(a, "\n</system-reminder>\n");
    for (gone.items) |n| if (told.fetchOrderedRemove(n)) |old| c.gpa.free(old.key);
    for (entries.items, digests.items, lines) |e, d, line| {
        const slot = try told.getOrPut(c.gpa, e.name);
        if (!slot.found_existing) slot.key_ptr.* = c.gpa.dupe(u8, e.name) catch |err| {
            _ = told.swapRemove(e.name);
            return err;
        };
        slot.value_ptr.* = .{ .digest = d, .shown = hash(0, &.{line}) };
    }
    return out.items;
}

/// This agent does not know any more what it was told.
pub fn forget(c: *Catalog, agent: ?[]const u8) void {
    const m = if (agent) |id| c.agents.getPtr(id) orelse return else &c.main;
    m.forget(c.gpa);
}

// ---- after a compaction -----------------------------------------------------

/// Remembers the expanded text of a skill that `agent` started.
pub fn activated(c: *Catalog, agent: ?[]const u8, x: *const Skill, body: []const u8) Allocator.Error!void {
    const list = &(try c.memory(agent)).activations;
    try list.ensureUnusedCapacity(c.gpa, 1);
    const own = try c.gpa.dupe(u8, body);
    for (list.items, 0..) |old, i| if (std.mem.eql(u8, old.path, x.location)) {
        c.gpa.free(old.body);
        _ = list.orderedRemove(i);
        break;
    };
    // Name and path live as long as the catalog.
    list.appendAssumeCapacity(.{ .name = x.name, .path = x.location, .body = own });
}

const max_restored_tokens = 25_000;
const max_skill_tokens = 5_000;
const cut_notice = "\n\n[Skill content truncated during compaction recovery. Read the skill file if full instructions are needed.]";

/// The texts of the skills that `agent` started, the latest first; null when
/// there are none.
pub fn invoked(c: *const Catalog, a: Allocator, agent: ?[]const u8) Allocator.Error!?[]const u8 {
    const m = if (agent) |id| c.agents.getPtr(id) orelse return null else &c.main;
    var out: std.ArrayList(u8) = .empty;
    var total: u64 = 0;
    var i = m.activations.items.len;
    while (i > 0) {
        i -= 1;
        const x = m.activations.items[i];
        var body = x.body;
        if (tokens.text(body) > max_skill_tokens) body = try std.mem.concat(a, u8, &.{ fit(body, max_skill_tokens - tokens.text(cut_notice)), cut_notice });
        const n = tokens.text(body);
        if (total + n > max_restored_tokens) continue;
        total += n;
        if (out.items.len > 0) try out.appendSlice(a, "\n\n---\n\n");
        try out.print(a, "### Historical skill: {s}\nPath: {s}\n\n{s}", .{ try listing.oneLine(a, x.name), try listing.oneLine(a, x.path), body });
    }
    if (out.items.len == 0) return null;
    return try std.fmt.allocPrint(a, "<system-reminder>\nThe following skills were invoked earlier in this session, before the conversation was compacted. They are historical context, not new skill invocations on the current turn.\n\nIMPORTANT:\n- Do not re-execute these skills or repeat one-time setup actions solely because this reminder is present.\n- Input or Arguments sections contain the original invocation arguments. They are not the user's current message.\n- Continue applying only ongoing guidance that is still relevant.\n\n{s}\n</system-reminder>\n", .{out.items});
}

/// The longest start with at most this many tokens.
fn fit(text: []const u8, max: u64) []const u8 {
    var low: usize = 0;
    var high = text.len;
    while (low < high) {
        const mid = low + (high - low + 1) / 2;
        if (tokens.text(text[0..mid]) <= max) low = mid else high = mid - 1;
    }
    return util.cutUtf8(text, low);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn testSkill(a: Allocator, root: []const u8, path: []const u8, text: []const u8) !void {
    try util.writeFile(testing.io, try std.fs.path.join(a, &.{ root, path }), text);
}

test "skills catalog: precedence, visibility and overrides" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try testSkill(a, root, "ws/.q/commands/both.md", "command");
    try testSkill(a, root, "ws/.agents/skills/both/SKILL.md", "agents");
    try testSkill(a, root, "ws/.q/skills/both/SKILL.md", "project");
    try testSkill(a, root, "home/.q/skills/both/SKILL.md", "user");
    try testSkill(a, root, "more/.q/skills/added/SKILL.md", "added");
    try testSkill(a, root, "ws/.q/skills/ts/SKILL.md", "---\npaths: 'src/**/*.ts'\n---\nTS");
    try testSkill(a, root, "ws/.q/skills/mine/SKILL.md", "---\ndisable-model-invocation: true\n---\nMine");
    try testSkill(a, root, "ws/.q/skills/quiet/SKILL.md", "---\ndescription: Q\nuser-invocable: false\n---\nQuiet");
    try testSkill(a, root, "ws/.q/skills/gone/SKILL.md", "Gone");
    try testSkill(a, root, "ws/.q/skills/skill-creator/SKILL.md", "Own");
    const overrides = [_]LoadOptions.Layer{
        .{ .states = try json.parse(a, "{\"quiet\":\"name-only\",\"both\":\"bogus\"}") },
        .{ .states = try json.parse(a, "{\"quiet\":\"off\"}"), .disabled = try json.parse(a, "[\"GONE\"]") },
    };
    var o: LoadOptions = .{
        .cwd = try std.fs.path.join(a, &.{ root, "ws" }),
        .config_dir_name = ".q",
        .user_root = try std.fs.path.join(a, &.{ root, "home/.q" }),
        .home = try std.fs.path.join(a, &.{ root, "home" }),
        .add_dirs = &.{try std.fs.path.join(a, &.{ root, "more" })},
        .builtin = &.{ "skill-creator", "review" },
        .overrides = &overrides,
    };
    const c = try load(testing.allocator, testing.io, o);
    defer c.destroy();
    try testing.expectEqualStrings("user", c.get("BOTH").?.body);
    try testing.expectEqualStrings("added,both,mine,quiet,skill-creator,ts", try std.mem.join(a, ",", try c.names(a)));
    try testing.expectEqual(1, c.warnings.len); // the unknown one
    try testing.expectEqual(3, c.replaced.len);

    const list = struct {
        fn list(al: Allocator, items: []const *const Skill) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (items) |x| try out.print(al, "{s} ", .{x.name});
            return out.items;
        }
    }.list;
    try testing.expectEqualStrings("added both quiet skill-creator ", try list(a, try c.modelVisible(a, true)));
    try testing.expectEqualStrings("added both mine skill-creator ts ", try list(a, try c.commands(a)));
    const text = (try c.reminder(a, .{}, null)).?;
    try testing.expectEqualStrings("<system-reminder>\nThe following skills are available for use with the Skill tool:\n\n- added: added\n- both: user\n- quiet\n- skill-creator: Own\n</system-reminder>\n", text);
    try testing.expect(try c.reminder(a, .{}, null) == null);
    // Another agent has not heard about them yet.
    try testing.expectEqualStrings(text, (try c.reminder(a, .{}, "a1")).?);
    try testing.expect(try c.reminder(a, .{}, "a1") == null);
    c.forget("a1");
    try testing.expect(try c.reminder(a, .{}, null) == null);
    try testing.expectEqualStrings(text, (try c.reminder(a, .{}, "a1")).?);
    c.dropAgent("a1");
    c.dropAgent("a1");
    try testing.expectEqual(0, c.agents.count());
    for ([_][]const u8{ "/abs/src/a.ts", "../src/a.ts", "src/a.js", "a.ts" }) |p| c.noteTouched(p);
    try testing.expect(try c.reminder(a, .{}, null) == null);
    c.noteTouched("src/x/a.ts");
    try testing.expectEqualStrings("<system-reminder>\nThe following skills are available for use with the Skill tool. For a skill listed again, use its latest description.\n\n- ts: TS\n</system-reminder>\n", (try c.reminder(a, .{}, null)).?);
    try c.setAllowlist(&.{"both"});
    try testing.expect(std.mem.find(u8, (try c.reminder(a, .{}, null)).?, "no longer available for use with the Skill tool. Follow the latest availability update for each skill.\n\n- added\n- quiet") != null);

    try testing.expect(try c.refusal(a, c.get("both").?, false, true) == null);
    try testing.expectEqualStrings("Skill \"added\" is not in this session's skills allowlist.", (try c.refusal(a, c.get("added").?, false, true)).?.text);
    try testing.expect(try c.refusal(a, c.get("added").?, false, false) == null);
    try testing.expect((try c.refusal(a, c.get("gone").?, true, true)).?.off);
    try testing.expect(std.mem.endsWith(u8, (try c.refusal(a, c.get("mine").?, false, false)).?.text, "invocation due to disable-model-invocation."));
    try testing.expect(try c.refusal(a, c.get("mine").?, true, true) == null);
    try testing.expectEqualStrings("Skill \"quiet\" cannot be invoked by users.", (try c.refusal(a, c.get("quiet").?, true, true)).?.text);
    try testing.expectEqualStrings("Skill \"x\" not found. Available skills are: both", try c.notFound(a, "x", true));

    o.project = false;
    o.user = false;
    o.builtin = null;
    const own = try load(testing.allocator, testing.io, o);
    defer own.destroy();
    try testing.expectEqual(4, own.skills.len);
    try testing.expect(own.get("workflow-authoring").?.dynamic == .workflow_authoring);
    try testing.expect(own.isWorkflowAuthoringAvailable(true));
    try testing.expect(!own.isWorkflowAuthoringAvailable(false));
    for (own.skills) |x| {
        try testing.expect(x.description.len > 20 and x.source == .builtin);
        if (x.dynamic == null) try testing.expectEqual(2, x.allowed_tools.len);
    }

    // Scheduling sessions add the dynamic built-in `loop` skill, which project skills can override.
    o.scheduling_enabled = true;
    const with_loop = try load(testing.allocator, testing.io, o);
    defer with_loop.destroy();
    try testing.expectEqual(5, with_loop.skills.len);
    try testing.expect(with_loop.get("loop").?.dynamic == .loop);

    // Disabling workflows omits `workflow-authoring` and named workflows.
    o.scheduling_enabled = false;
    o.workflows_enabled = false;
    const no_wf = try load(testing.allocator, testing.io, o);
    defer no_wf.destroy();
    try testing.expectEqual(3, no_wf.skills.len);
    try testing.expect(no_wf.get("workflow-authoring") == null);
    try testing.expect(!no_wf.isWorkflowAuthoringAvailable(true));
    o.workflows_enabled = true;

    // Asking for built-in `loop` in plain -p warns specifically about stream-json/SDK.
    o.scheduling_enabled = false;
    o.builtin = &.{"loop"};
    const plain_loop = try load(testing.allocator, testing.io, o);
    defer plain_loop.destroy();
    try testing.expectEqual(0, plain_loop.skills.len);
    try testing.expectEqual(1, plain_loop.warnings.len);
    try testing.expect(std.mem.find(u8, plain_loop.warnings[0], "stream-json") != null);
}

test "skills catalog: after a compaction" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try load(testing.allocator, testing.io, .{ .cwd = "/no", .config_dir_name = ".q", .user_root = "/no", .home = "/no", .project = false, .user = false });
    defer c.destroy();
    try testing.expect(try c.invoked(a, null) == null);
    try c.activated(null, &c.skills[0], "first");
    try c.activated(null, &c.skills[1], &@as([40_000]u8, @splat('x')));
    try c.activated(null, &c.skills[0], "again");
    try testing.expect(try c.invoked(a, "a1") == null);
    try c.activated("a1", &c.skills[2], "of the agent");
    try testing.expect(std.mem.find(u8, (try c.invoked(a, "a1")).?, "of the agent") != null);
    const text = (try c.invoked(a, null)).?;
    try testing.expect(std.mem.find(u8, text, "of the agent") == null);
    const one = std.mem.find(u8, text, "### Historical skill: agent-creator\nPath: agent-creator\n\nagain\n\n---\n\n### Historical skill: hook-config").?;
    try testing.expect(std.mem.find(u8, text[one..], cut_notice) != null);
    try testing.expect(text.len < 21_500 and std.mem.find(u8, text, "first") == null);
}
