//! On-demand (JIT) instruction loading: takes an accessed file path, discovers
//! newly applicable instructions (conditional `.qoder/rules` files and
//! subdirectory `AGENTS.md` / `AGENTS.local.md` files with their `@path`
//! imports), deduplicates them across the session, respects workspace/symlink
//! boundaries, Read deny rules and byte budgets, and reconciles them across
//! compaction and `--resume`/`--continue`.
//!
//! Follows QC `tools/jit-context.ts`, `utils/memoryDiscovery.ts`,
//! `attachments/generators/memory-generators.ts` and
//! `attachments/models/memory-attachments.ts`.

const std = @import("std");
const builtin = @import("builtin");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const Engine = @import("../permission/Engine.zig");
const permission_paths = @import("../permission/paths.zig");
const instructions = @import("instructions.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const fs_path = std.fs.path;

pub const Kind = enum {
    rule,
    agents_md,
    agents_local_md,
};

pub const Candidate = struct {
    /// Display path shown in `Memory: <path>:`.
    path: []const u8,
    kind: Kind,
    memory_type: []const u8 = "Project",
    globs: []const []const u8 = &.{},
};

pub const LoadedEvent = struct {
    file_path: []const u8,
    memory_type: []const u8,
    load_reason: []const u8,
    globs: []const []const u8 = &.{},
    trigger_file_path: []const u8,
    parent_file_path: ?[]const u8 = null,
};

pub const OnLoaded = struct {
    ptr: *anyopaque,
    func: *const fn (*anyopaque, LoadedEvent) void,
};

pub const Options = struct {
    user_root: []const u8,
    /// Name of the project configuration directory (usually `.qoder`).
    config_dir_name: []const u8 = ".qoder",
    user: bool = true,
    project: bool = true,
    /// Glob patterns or absolute paths excluded via `agentsMdExcludes`.
    agents_md_excludes: []const []const u8 = &.{},
    /// Optional permission engine and scope for Read-deny checks.
    engine: ?*Engine = null,
    scope: ?*c.Scope = null,
    /// Optional observer notified when JIT discovers new instructions or `@import`s.
    on_loaded: ?OnLoaded = null,
};

const LoadedItem = struct {
    path: []const u8,
    real_path: []const u8,
    kind: Kind,
};

const Budgets = struct {
    rule_bytes: *usize,
    rule_omitted: *usize,
    agents_md_bytes: *usize,
    agents_md_omitted: *usize,
};

const memory_prefix = "Memory: ";
const reminder_open = "<system-reminder>";
const reminder_close = "</system-reminder>";
/// Prefix that identifies a JIT memory reminder block so compaction skips it
/// from startup `contextBlocks` and reconciles it through `reconcileAfterCompact`.
pub const memory_reminder_prefix = reminder_open ++ "\n" ++ memory_prefix;
const max_omitted_hints_per_kind: usize = 8;

/// Per-agent delivery and budget state over a session-shared `Tracker`.
/// Main session embeds one inside `Tracker`; each subagent owns its own so
/// JIT discovery is shared across the session while delivery, dedup, workspace
/// containment, Read-deny checks, and byte budgets are tracked per agent.
pub const Cursor = struct {
    gpa: Allocator,
    /// Owns canonical path strings stored in `delivered_set` (reset on compaction).
    delivered_arena: std.heap.ArenaAllocator,
    /// Owns path strings stored in `restored` for the cursor's lifetime.
    restored_arena: std.heap.ArenaAllocator,
    /// Target scope for workspace/symlink containment and Read-deny checks.
    /// Null falls back to `Tracker.opts.scope`.
    scope: ?*c.Scope = null,
    /// True for agents that omit startup AGENTS.md (`bare`, `context: fork`):
    /// startup paths are still deduped via `Tracker.startup_seen`, while byte
    /// budgets start at 0 rather than deducting startup consumption.
    omit_startup_budget: bool = false,
    /// Canonical paths already delivered to (or restored for) this agent.
    delivered_set: std.StringHashMapUnmanaged(void) = .empty,
    /// Items restored from this agent's own resumed sidechain transcript that
    /// may not be present in `Tracker.loaded` (e.g. subagent resumed in a new process).
    restored: std.ArrayList(LoadedItem) = .empty,
    /// Current bytes consumed from `instructions.rule_total_budget`.
    rule_bytes_used: usize = 0,
    /// Number of rule omission hints emitted so far (capped at `max_omitted_hints_per_kind`).
    rule_omitted_hints: usize = 0,
    /// Current bytes consumed from `instructions.project_total_budget`.
    agents_md_bytes_used: usize = 0,
    /// Number of AGENTS.md omission hints emitted so far (capped at `max_omitted_hints_per_kind`).
    agents_md_omitted_hints: usize = 0,

    pub fn init(gpa: Allocator, t: *const Tracker, scope: ?*c.Scope, omit_startup_budget: bool) Cursor {
        return .{
            .gpa = gpa,
            .delivered_arena = .init(gpa),
            .restored_arena = .init(gpa),
            .scope = scope,
            .omit_startup_budget = omit_startup_budget,
            .rule_bytes_used = if (omit_startup_budget) 0 else t.startup_rule_bytes,
            .agents_md_bytes_used = if (omit_startup_budget) 0 else t.startup_agents_md_bytes,
        };
    }

    pub fn deinit(cur: *Cursor) void {
        cur.delivered_set.deinit(cur.gpa);
        cur.restored.deinit(cur.gpa);
        cur.delivered_arena.deinit();
        cur.restored_arena.deinit();
    }

    fn effectiveScope(cur: *const Cursor, t: *const Tracker) ?*c.Scope {
        return cur.scope orelse t.opts.scope;
    }

    fn markDelivered(cur: *Cursor, real_path: []const u8) Allocator.Error!void {
        if (cur.delivered_set.contains(real_path)) return;
        const owned = try cur.delivered_arena.allocator().dupe(u8, real_path);
        try cur.delivered_set.put(cur.gpa, owned, {});
    }

    /// Returns a `<system-reminder>` block containing newly discovered
    /// session instructions not yet delivered to this agent, or null when none apply.
    pub fn drain(cur: *Cursor, a: Allocator, t: *const Tracker) Allocator.Error!?[]const u8 {
        if (t.loaded.items.len == 0) return null;
        const scope = cur.effectiveScope(t);
        const expanded_excludes = if (t.opts.agents_md_excludes.len > 0)
            try instructions.resolveExcludePatterns(a, t.io, t.opts.agents_md_excludes)
        else
            &.{};
        const budgets: Budgets = .{
            .rule_bytes = &cur.rule_bytes_used,
            .rule_omitted = &cur.rule_omitted_hints,
            .agents_md_bytes = &cur.agents_md_bytes_used,
            .agents_md_omitted = &cur.agents_md_omitted_hints,
        };
        var sections: std.ArrayList([]const u8) = .empty;
        for (t.loaded.items) |item| {
            if (t.startup_seen.contains(item.real_path)) continue;
            if (cur.delivered_set.contains(item.real_path)) continue;
            if (try t.isReadDeniedFor(a, scope, item.path)) continue;
            if (item.kind != .rule and !try t.isWithinScopeWorkspace(a, scope, item.path)) continue;
            try cur.markDelivered(item.real_path);
            if (try t.renderItemBody(a, item, expanded_excludes, budgets)) |section| {
                try sections.append(a, section);
            }
        }
        return wrapReminder(a, sections.items);
    }

    /// Restores previously disclosed on-demand `Memory:` entries from a resumed
    /// subagent's sidechain transcript so they are neither repeated nor lost on
    /// compaction, and preserves their budget consumption.
    pub fn restoreFromEntries(cur: *Cursor, t: *const Tracker, entries: []const c.Entry) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(cur.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        var paths: std.ArrayList([]const u8) = .empty;
        for (entries) |e| {
            if (e.message.role != .user) continue;
            try extractMemoryPathsFromMessage(a, e.message, &paths);
        }
        for (paths.items) |p| {
            const real = Io.Dir.cwd().realPathFileAlloc(t.io, p, a) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => p,
            };
            if (cur.delivered_set.contains(real)) continue;
            const kind = classifyPath(t.opts, p);
            const owned_real = try cur.restored_arena.allocator().dupe(u8, real);
            const owned_path = try cur.restored_arena.allocator().dupe(u8, p);
            try cur.markDelivered(owned_real);
            try cur.restored.append(cur.gpa, .{ .path = owned_path, .real_path = owned_real, .kind = kind });
            if (!t.startup_seen.contains(real)) if (readUtf8(a, t.io, p)) |raw| {
                switch (kind) {
                    .rule => {
                        const body = instructions.stripRuleFrontmatter(raw);
                        cur.rule_bytes_used = @min(instructions.rule_total_budget, cur.rule_bytes_used + @min(body.len, instructions.rule_file_budget));
                    },
                    .agents_md => {
                        cur.agents_md_bytes_used = @min(instructions.project_total_budget, cur.agents_md_bytes_used + @min(raw.len, instructions.project_file_budget));
                    },
                    .agents_local_md => {},
                }
            } else |_| {};
        }
    }

    /// Reconciles loaded on-demand instructions against `surviving` post-compact
    /// messages for this agent. Items still present in the preserved tail are
    /// skipped; items summarized away are re-read and returned in one reminder.
    pub fn reconcileAfterCompact(cur: *Cursor, a: Allocator, t: *const Tracker, surviving: []const types.Message) Allocator.Error!?[]const u8 {
        var items: std.ArrayList(LoadedItem) = .empty;
        for (cur.restored.items) |item| {
            if (!t.loaded_set.contains(item.real_path)) try items.append(a, item);
        }
        try items.appendSlice(a, t.loaded.items);
        if (items.items.len == 0) return null;

        var surviving_paths: std.ArrayList([]const u8) = .empty;
        for (surviving) |m| {
            if (m.role != .user) continue;
            try extractMemoryPathsFromMessage(a, m, &surviving_paths);
        }

        var surviving_set: std.StringHashMapUnmanaged(void) = .empty;
        for (surviving_paths.items) |p| {
            const real = Io.Dir.cwd().realPathFileAlloc(t.io, p, a) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => p,
            };
            try surviving_set.put(a, real, {});
        }

        // Recompute rule and AGENTS.md bytes against the surviving + re-emitted set.
        var used_rules = if (cur.omit_startup_budget) 0 else t.startup_rule_bytes;
        var used_agents_md = if (cur.omit_startup_budget) 0 else t.startup_agents_md_bytes;
        for (items.items) |item| {
            if (t.startup_seen.contains(item.real_path)) continue;
            if (!surviving_set.contains(item.real_path)) continue;
            switch (item.kind) {
                .rule => {
                    const raw = readUtf8(a, t.io, item.path) catch continue;
                    const body = instructions.stripRuleFrontmatter(raw);
                    used_rules += @min(body.len, instructions.rule_file_budget);
                },
                .agents_md => {
                    const raw = readUtf8(a, t.io, item.path) catch continue;
                    used_agents_md += @min(raw.len, instructions.project_file_budget);
                },
                .agents_local_md => {},
            }
        }
        if (used_rules > instructions.rule_total_budget) used_rules = instructions.rule_total_budget;
        if (used_agents_md > instructions.project_total_budget) used_agents_md = instructions.project_total_budget;

        var omitted_rules: usize = 0;
        var omitted_agents_md: usize = 0;
        const budgets: Budgets = .{
            .rule_bytes = &used_rules,
            .rule_omitted = &omitted_rules,
            .agents_md_bytes = &used_agents_md,
            .agents_md_omitted = &omitted_agents_md,
        };

        const scope = cur.effectiveScope(t);
        const expanded_excludes = if (t.opts.agents_md_excludes.len > 0)
            try instructions.resolveExcludePatterns(a, t.io, t.opts.agents_md_excludes)
        else
            &.{};
        cur.delivered_set.clearRetainingCapacity();
        _ = cur.delivered_arena.reset(.retain_capacity);

        var sections: std.ArrayList([]const u8) = .empty;
        for (items.items) |item| {
            if (t.startup_seen.contains(item.real_path)) continue;
            if (surviving_set.contains(item.real_path)) {
                try cur.markDelivered(item.real_path);
                continue;
            }
            if (try t.isReadDeniedFor(a, scope, item.path)) continue;
            if (item.kind != .rule and !try t.isWithinScopeWorkspace(a, scope, item.path)) continue;
            try cur.markDelivered(item.real_path);
            if (try t.renderItemBody(a, item, expanded_excludes, budgets)) |section| {
                try sections.append(a, section);
            }
        }
        cur.rule_bytes_used = used_rules;
        cur.rule_omitted_hints = omitted_rules;
        cur.agents_md_bytes_used = used_agents_md;
        cur.agents_md_omitted_hints = omitted_agents_md;
        return wrapReminder(a, sections.items);
    }
};

/// Tracks on-demand instructions discovered during a session.
pub const Tracker = struct {
    gpa: Allocator,
    io: Io,
    /// Owns stored path strings for on-demand items for the session.
    arena: std.heap.ArenaAllocator,
    /// Owns canonical path strings for `startup_seen`, reset on `replaceStartup`.
    startup_arena: std.heap.ArenaAllocator,
    opts: Options,
    /// True once startup instructions have been seeded via `seedStartup` or `replaceStartup`.
    startup_seeded: bool = false,
    /// Canonical paths loaded at startup (AGENTS.md, always-on rules, @imports).
    startup_seen: std.StringHashMapUnmanaged(void) = .empty,
    /// All on-demand items discovered in this session, in discovery order.
    loaded: std.ArrayList(LoadedItem) = .empty,
    /// Canonical paths already in `loaded` (or skipped as empty).
    loaded_set: std.StringHashMapUnmanaged(void) = .empty,
    /// Bytes consumed from `instructions.rule_total_budget` at startup.
    startup_rule_bytes: usize = 0,
    /// Bytes consumed from `instructions.project_total_budget` at startup.
    startup_agents_md_bytes: usize = 0,
    /// Main-session delivery cursor over this shared tracker.
    main: Cursor,

    pub fn init(gpa: Allocator, io: Io, opts: Options) Tracker {
        return .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .startup_arena = .init(gpa),
            .opts = opts,
            .main = .{
                .gpa = gpa,
                .delivered_arena = .init(gpa),
                .restored_arena = .init(gpa),
            },
        };
    }

    pub fn deinit(t: *Tracker) void {
        t.main.deinit();
        t.startup_seen.deinit(t.gpa);
        t.loaded.deinit(t.gpa);
        t.loaded_set.deinit(t.gpa);
        t.startup_arena.deinit();
        t.arena.deinit();
    }

    /// Creates a per-agent delivery cursor bound to this shared tracker.
    pub fn cursor(t: *const Tracker, scope: ?*c.Scope, omit_startup_budget: bool) Cursor {
        return .init(t.gpa, t, scope, omit_startup_budget);
    }

    /// Seeds startup-loaded canonical paths and startup instruction budgets so
    /// JIT never duplicates startup files and shares the remaining pools.
    pub fn seedStartup(
        t: *Tracker,
        loaded_paths: []const []const u8,
        rule_bytes_used: usize,
        agents_md_bytes_used: usize,
    ) Allocator.Error!void {
        const a = t.startup_arena.allocator();
        for (loaded_paths) |p| {
            const owned = try a.dupe(u8, p);
            try t.startup_seen.put(t.gpa, owned, {});
        }
        t.startup_seeded = true;
        t.startup_rule_bytes = @min(rule_bytes_used, instructions.rule_total_budget);
        t.main.rule_bytes_used = t.startup_rule_bytes;
        t.startup_agents_md_bytes = @min(agents_md_bytes_used, instructions.project_total_budget);
        t.main.agents_md_bytes_used = t.startup_agents_md_bytes;
    }

    /// Replaces startup-loaded canonical paths and startup instruction budgets
    /// with the current on-disk startup set (on startup, resume, and after
    /// compaction), recomputing used bytes across delivered non-startup items.
    pub fn replaceStartup(
        t: *Tracker,
        loaded_paths: []const []const u8,
        rule_bytes_used: usize,
        agents_md_bytes_used: usize,
    ) Allocator.Error!void {
        t.startup_seen.clearRetainingCapacity();
        _ = t.startup_arena.reset(.retain_capacity);
        const a = t.startup_arena.allocator();
        for (loaded_paths) |p| {
            const owned = try a.dupe(u8, p);
            try t.startup_seen.put(t.gpa, owned, {});
        }
        t.startup_seeded = true;
        t.startup_rule_bytes = @min(rule_bytes_used, instructions.rule_total_budget);
        t.startup_agents_md_bytes = @min(agents_md_bytes_used, instructions.project_total_budget);

        var used_rules = t.startup_rule_bytes;
        var used_agents_md = t.startup_agents_md_bytes;
        if (t.loaded.items.len > 0) {
            var scratch: std.heap.ArenaAllocator = .init(t.gpa);
            defer scratch.deinit();
            const sa = scratch.allocator();
            for (t.loaded.items) |item| {
                if (t.startup_seen.contains(item.real_path)) continue;
                if (!t.main.delivered_set.contains(item.real_path)) continue;
                const raw = readUtf8(sa, t.io, item.path) catch continue;
                switch (item.kind) {
                    .rule => {
                        const body = instructions.stripRuleFrontmatter(raw);
                        used_rules = @min(instructions.rule_total_budget, used_rules + @min(body.len, instructions.rule_file_budget));
                    },
                    .agents_md => {
                        used_agents_md = @min(instructions.project_total_budget, used_agents_md + @min(raw.len, instructions.project_file_budget));
                    },
                    .agents_local_md => {},
                }
            }
        }
        t.main.rule_bytes_used = used_rules;
        t.main.agents_md_bytes_used = used_agents_md;
    }

    /// Inspects `accessed_path` (absolute) within `workspace_roots` using the
    /// tracker's default scope and records any newly matching on-demand instructions.
    pub fn noteAccess(t: *Tracker, accessed_path: []const u8, workspace_roots: []const []const u8) Allocator.Error!void {
        return t.noteAccessFor(t.opts.scope, accessed_path, workspace_roots);
    }

    /// Inspects `accessed_path` (absolute) within `workspace_roots` for `scope`
    /// (main session or subagent) and records any newly matching on-demand
    /// instructions into the session-shared discovery list.
    pub fn noteAccessFor(
        t: *Tracker,
        scope: ?*c.Scope,
        accessed_path: []const u8,
        workspace_roots: []const []const u8,
    ) Allocator.Error!void {
        if (accessed_path.len == 0 or !fs_path.isAbsolute(accessed_path)) return;
        var scratch: std.heap.ArenaAllocator = .init(t.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        const allowed_roots = try expandAllowedRoots(a, t.io, workspace_roots);
        const best_root = findBestRoot(accessed_path, allowed_roots) orelse return;
        const ceiling = try instructions.gitRootBefore(a, t.io, best_root, t.opts.user_root) orelse best_root;

        // Match QC's candidate order:
        // 1. Project rules at ceiling (always_on for added dirs whose ceiling
        //    differs from primary cwd's ceiling, then conditional glob rules)
        // 2. Subdirectory AGENTS.md (shallowest -> deepest)
        // 3. Subdirectory AGENTS.local.md (shallowest -> deepest)
        // 4. User conditional rules
        var candidates: std.ArrayList(Candidate) = .empty;
        if (t.opts.project and !permission_paths.same(best_root, t.opts.user_root)) {
            const proj_rules_dir = try fs_path.join(a, &.{ ceiling, t.opts.config_dir_name, instructions.rules_dir_name });
            const project_root: ?[]const u8 = if (scope) |sc| (if (sc.workspace.project_root.len > 0) sc.workspace.project_root else null) else null;
            const include_always_on = try isDifferentCeiling(a, t.io, workspace_roots, project_root, ceiling, t.opts.user_root);
            try collectRulesFromDir(a, t.io, proj_rules_dir, ceiling, accessed_path, include_always_on, "Project", &candidates);
            try t.collectSubdirAgentsMd(a, accessed_path, best_root, ceiling, &candidates);
        }
        if (t.opts.user) {
            const user_rules_dir = try fs_path.join(a, &.{ t.opts.user_root, instructions.rules_dir_name });
            try collectRulesFromDir(a, t.io, user_rules_dir, best_root, accessed_path, false, "User", &candidates);
        }

        const ImportGate = struct {
            tracker: *const Tracker,
            scope: ?*c.Scope,
            allowed: []const []const u8,

            fn allow(ctx: *const anyopaque, alloc: Allocator, file_path: []const u8) Allocator.Error!bool {
                const self: *const @This() = @ptrCast(@alignCast(ctx));
                if (!try self.tracker.isWithinWorkspace(alloc, file_path, self.allowed)) return false;
                if (try self.tracker.isReadDeniedFor(alloc, self.scope, file_path)) return false;
                return true;
            }
        };
        const gate: ImportGate = .{ .tracker = t, .scope = scope, .allowed = allowed_roots };
        const import_filter: instructions.ImportFilter = .{ .ctx = &gate, .allow = ImportGate.allow };

        const expanded_excludes = if (t.opts.agents_md_excludes.len > 0)
            try instructions.resolveExcludePatterns(a, t.io, t.opts.agents_md_excludes)
        else
            &.{};

        const DiscoveredImport = struct { path: []const u8, parent: []const u8 };
        var discovered_imports: std.ArrayList(DiscoveredImport) = .empty;

        for (candidates.items) |cand| {
            if (instructions.isAgentsMdExcluded(cand.path, expanded_excludes)) continue;
            var real: []const u8 = undefined;
            if (cand.kind != .rule) {
                const facts = try permission_paths.resolve(a, t.io, cand.path);
                if (!factsWithinRoots(facts, allowed_roots)) continue;
                real = facts.real.?;
            } else {
                real = Io.Dir.cwd().realPathFileAlloc(t.io, cand.path, a) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => cand.path,
                };
            }
            if (t.startup_seen.contains(real) or t.loaded_set.contains(real)) continue;
            if (try t.isReadDeniedFor(a, scope, cand.path)) continue;

            const raw = readUtf8(a, t.io, cand.path) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const body = if (cand.kind == .rule) instructions.stripRuleFrontmatter(raw) else raw;
            const owned_real = try t.arena.allocator().dupe(u8, real);
            try t.loaded_set.put(t.gpa, owned_real, {});

            // Discover transitive @import targets (matching QC loadJitSubdirectoryMemory).
            const dir = fs_path.dirname(cand.path) orelse "/";
            const imp_root = try instructions.gitRootBefore(a, t.io, dir, t.opts.user_root) orelse dir;
            const imports = try instructions.collectImportEdges(a, t.io, cand.path, body, imp_root, import_filter);
            for (imports) |imp| try discovered_imports.append(a, .{ .path = imp.path, .parent = imp.parent });

            if (util.trimSpace(body).len == 0) continue;

            const owned_path = try t.arena.allocator().dupe(u8, cand.path);
            try t.loaded.append(t.gpa, .{ .path = owned_path, .real_path = owned_real, .kind = cand.kind });
            if (t.opts.on_loaded) |cb| {
                const reason: []const u8 = if (cand.globs.len > 0) "path_glob_match" else "nested_traversal";
                cb.func(cb.ptr, .{
                    .file_path = cand.path,
                    .memory_type = cand.memory_type,
                    .load_reason = reason,
                    .globs = cand.globs,
                    .trigger_file_path = accessed_path,
                });
            }
        }

        // Emit newly discovered @import children after their parent files,
        // matching QC's `loadedPaths` insertion order.
        for (discovered_imports.items) |imp| {
            const imp_path = imp.path;
            const facts = try permission_paths.resolve(a, t.io, imp_path);
            if (!factsWithinRoots(facts, allowed_roots)) continue;
            const real = facts.real.?;
            if (t.startup_seen.contains(real) or t.loaded_set.contains(real)) continue;
            if (try t.isReadDeniedFor(a, scope, imp_path)) continue;

            const raw = readUtf8(a, t.io, imp_path) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const imp_kind: Kind = if (classifyPath(t.opts, imp_path) == .rule) .rule else .agents_md;
            const body = if (imp_kind == .rule) instructions.stripRuleFrontmatter(raw) else raw;
            const owned_real = try t.arena.allocator().dupe(u8, real);
            try t.loaded_set.put(t.gpa, owned_real, {});
            if (util.trimSpace(body).len == 0) continue;

            const owned_path = try t.arena.allocator().dupe(u8, imp_path);
            try t.loaded.append(t.gpa, .{ .path = owned_path, .real_path = owned_real, .kind = imp_kind });
            if (t.opts.on_loaded) |cb| {
                cb.func(cb.ptr, .{
                    .file_path = imp_path,
                    .memory_type = "Project",
                    .load_reason = "include",
                    .trigger_file_path = accessed_path,
                    .parent_file_path = imp.parent,
                });
            }
        }
    }

    /// Returns a `<system-reminder>` block containing newly discovered
    /// instructions since the previous drain for the main session, or null when none.
    pub fn drain(t: *Tracker, a: Allocator) Allocator.Error!?[]const u8 {
        return t.main.drain(a, t);
    }

    /// Restores previously disclosed startup and on-demand instruction paths
    /// from a resumed session's active transcript entries so they are neither
    /// repeated nor forgotten if a later compaction runs, and startup + JIT
    /// budget consumption is preserved.
    pub fn restoreFromEntries(t: *Tracker, entries: []const c.Entry) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(t.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        // Seed startup paths, startup omitted paths, startup @import children,
        // and startup budgets from the leading context block.
        if (entries.len > 0 and entries[0].message.role == .user) {
            var startup_sections: std.ArrayList(StartupSection) = .empty;
            var startup_omitted: std.ArrayList([]const u8) = .empty;
            try extractStartupSectionsFromMessage(a, entries[0].message, &startup_sections, &startup_omitted);
            var startup_rule_bytes: usize = 0;
            var startup_agents_md_bytes: usize = 0;
            for (startup_sections.items) |sec| {
                const real = Io.Dir.cwd().realPathFileAlloc(t.io, sec.path, a) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => sec.path,
                };
                if (!t.startup_seen.contains(real)) {
                    const owned_real = try t.startup_arena.allocator().dupe(u8, real);
                    try t.startup_seen.put(t.gpa, owned_real, {});
                    const kind = classifyPath(t.opts, sec.path);
                    if (kind == .rule) {
                        startup_rule_bytes += @min(sec.body_bytes, instructions.rule_file_budget);
                    } else if (sec.tier == .project) {
                        startup_agents_md_bytes += @min(sec.body_bytes, instructions.project_file_budget);
                    }
                    // Also seed startup @import children so a startup-imported
                    // subdirectory AGENTS.md is not re-emitted on resume.
                    if (readUtf8(a, t.io, sec.path)) |raw| {
                        const text = if (kind == .rule) instructions.stripRuleFrontmatter(raw) else raw;
                        const dir = fs_path.dirname(sec.path) orelse "/";
                        const imp_root: ?[]const u8 = if (sec.tier == .user) null else (try instructions.gitRoot(a, t.io, dir) orelse dir);
                        for (try instructions.collectImportPaths(a, t.io, sec.path, text, imp_root, null)) |imp| {
                            const imp_real = Io.Dir.cwd().realPathFileAlloc(t.io, imp, a) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                else => imp,
                            };
                            if (!t.startup_seen.contains(imp_real)) {
                                const owned_imp = try t.startup_arena.allocator().dupe(u8, imp_real);
                                try t.startup_seen.put(t.gpa, owned_imp, {});
                            }
                        }
                    } else |_| {}
                }
            }
            for (startup_omitted.items) |omitted_path| {
                const real = Io.Dir.cwd().realPathFileAlloc(t.io, omitted_path, a) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => omitted_path,
                };
                if (!t.startup_seen.contains(real)) {
                    const owned_real = try t.startup_arena.allocator().dupe(u8, real);
                    try t.startup_seen.put(t.gpa, owned_real, {});
                }
            }
            if (startup_rule_bytes > instructions.rule_total_budget) startup_rule_bytes = instructions.rule_total_budget;
            if (startup_rule_bytes > t.startup_rule_bytes) {
                t.startup_rule_bytes = startup_rule_bytes;
                if (t.main.rule_bytes_used < startup_rule_bytes) t.main.rule_bytes_used = startup_rule_bytes;
            }
            if (startup_agents_md_bytes > instructions.project_total_budget) startup_agents_md_bytes = instructions.project_total_budget;
            if (startup_agents_md_bytes > t.startup_agents_md_bytes) {
                t.startup_agents_md_bytes = startup_agents_md_bytes;
                if (t.main.agents_md_bytes_used < startup_agents_md_bytes) t.main.agents_md_bytes_used = startup_agents_md_bytes;
            }
        }

        var paths: std.ArrayList([]const u8) = .empty;
        for (entries) |e| {
            if (e.message.role != .user) continue;
            try extractMemoryPathsFromMessage(a, e.message, &paths);
        }
        for (paths.items) |p| {
            const real = Io.Dir.cwd().realPathFileAlloc(t.io, p, a) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => p,
            };
            if (t.loaded_set.contains(real)) {
                try t.main.markDelivered(real);
                continue;
            }
            const kind = classifyPath(t.opts, p);
            const owned_real = try t.arena.allocator().dupe(u8, real);
            const owned_path = try t.arena.allocator().dupe(u8, p);
            try t.loaded_set.put(t.gpa, owned_real, {});
            try t.loaded.append(t.gpa, .{ .path = owned_path, .real_path = owned_real, .kind = kind });
            try t.main.markDelivered(owned_real);
            if (!t.startup_seen.contains(real)) if (readUtf8(a, t.io, p)) |raw| {
                switch (kind) {
                    .rule => {
                        const body = instructions.stripRuleFrontmatter(raw);
                        t.main.rule_bytes_used = @min(instructions.rule_total_budget, t.main.rule_bytes_used + @min(body.len, instructions.rule_file_budget));
                    },
                    .agents_md => {
                        t.main.agents_md_bytes_used = @min(instructions.project_total_budget, t.main.agents_md_bytes_used + @min(raw.len, instructions.project_file_budget));
                    },
                    .agents_local_md => {},
                }
            } else |_| {};
        }
    }

    /// Reconciles loaded on-demand instructions against `surviving` post-compact
    /// messages for the main session.
    pub fn reconcileAfterCompact(t: *Tracker, a: Allocator, surviving: []const types.Message) Allocator.Error!?[]const u8 {
        return t.main.reconcileAfterCompact(a, t, surviving);
    }

    // ---- collectors ---------------------------------------------------------

    /// Walks upward from the accessed directory to `ceiling`, then appends
    /// `AGENTS.md` (shallowest to deepest) followed by `AGENTS.local.md`
    /// (shallowest to deepest), matching QC `findUpwardMemoryFiles`.
    fn collectSubdirAgentsMd(
        t: *const Tracker,
        a: Allocator,
        accessed_path: []const u8,
        best_root: []const u8,
        ceiling: []const u8,
        out: *std.ArrayList(Candidate),
    ) Allocator.Error!void {
        const start_dir: []const u8 = blk: {
            if (Io.Dir.cwd().statFile(t.io, accessed_path, .{})) |st| {
                if (st.kind == .directory) break :blk accessed_path;
            } else |_| {}
            break :blk fs_path.dirname(accessed_path) orelse best_root;
        };

        var dirs: std.ArrayList([]const u8) = .empty;
        var dir: []const u8 = start_dir;
        while (!permission_paths.same(dir, t.opts.user_root)) {
            try dirs.append(a, dir);
            if (permission_paths.same(dir, ceiling)) break;
            const parent = fs_path.dirname(dir) orelse break;
            if (permission_paths.same(parent, dir)) break;
            dir = parent;
        }
        std.mem.reverse([]const u8, dirs.items);

        for (dirs.items) |d| {
            const candidate = try fs_path.join(a, &.{ d, instructions.file_name });
            if (isRegularFile(t.io, candidate)) try out.append(a, .{ .path = candidate, .kind = .agents_md, .memory_type = "Project" });
        }
        for (dirs.items) |d| {
            const candidate = try fs_path.join(a, &.{ d, instructions.local_file_name });
            if (isRegularFile(t.io, candidate)) try out.append(a, .{ .path = candidate, .kind = .agents_local_md, .memory_type = "Local" });
        }
    }

    fn isWithinScopeWorkspace(t: *const Tracker, a: Allocator, scope_opt: ?*c.Scope, file_path: []const u8) Allocator.Error!bool {
        const scope = scope_opt orelse return true;
        const access = Engine.Access.init(t.opts.engine, scope);
        defer access.deinit();
        const roots = try access.readRoots(a);
        var all_roots: std.ArrayList([]const u8) = .empty;
        try all_roots.appendSlice(a, roots);
        // Under main-session EnterWorktree, Session.onRead maps worktree paths back to
        // `original_cwd` (`scope.workspace.project_root`), which is outside `read_roots`.
        if (scope.workspace.clean_git_env and scope.workspace.project_root.len > 0 and !permission_paths.same(scope.workspace.project_root, scope.workspace.root)) {
            try all_roots.append(a, scope.workspace.project_root);
        }
        const allowed = try expandAllowedRoots(a, t.io, all_roots.items);
        const facts = try permission_paths.resolve(a, t.io, file_path);
        if (!factsWithinRoots(facts, allowed)) return false;
        if (try t.isForeignWorktreePath(a, scope, facts.lexical, facts.real.?)) return false;
        return true;
    }

    /// Prevents an isolated subagent worktree's `AGENTS.md` (under `<repo>/<config>/worktrees/<name>/`)
    /// from leaking into the main session or a different worktree agent.
    fn isForeignWorktreePath(t: *const Tracker, a: Allocator, scope: *const c.Scope, lexical: []const u8, real: []const u8) Allocator.Error!bool {
        var marker_buf: [300]u8 = undefined;
        const marker = std.fmt.bufPrint(&marker_buf, "/{s}/worktrees/", .{t.opts.config_dir_name}) catch return false;
        if (std.mem.find(u8, lexical, marker) == null and std.mem.find(u8, real, marker) == null) return false;
        const scope_root = scope.workspace.root;
        const scope_real = Io.Dir.cwd().realPathFileAlloc(t.io, scope_root, a) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => scope_root,
        };
        const scope_in_wt = std.mem.find(u8, scope_root, marker) != null or std.mem.find(u8, scope_real, marker) != null;
        if (!scope_in_wt) return true;
        const under_own = permission_paths.below(scope_root, lexical) != null or
            permission_paths.below(scope_real, lexical) != null or
            permission_paths.below(scope_root, real) != null or
            permission_paths.below(scope_real, real) != null;
        return !under_own;
    }

    fn renderItemBody(t: *const Tracker, a: Allocator, item: LoadedItem, expanded_excludes: []const []const u8, budgets: Budgets) Allocator.Error!?[]const u8 {
        if (expanded_excludes.len > 0 and instructions.isAgentsMdExcluded(item.path, expanded_excludes)) return null;
        const raw = readUtf8(a, t.io, item.path) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const content = if (item.kind == .rule) instructions.stripRuleFrontmatter(raw) else raw;
        if (util.trimSpace(content).len == 0) return null;

        const body = switch (item.kind) {
            .rule => try applyBudget(
                a,
                item.path,
                content,
                instructions.rule_file_budget,
                instructions.rule_total_budget,
                budgets.rule_bytes,
                budgets.rule_omitted,
            ),
            .agents_md => try applyBudget(
                a,
                item.path,
                content,
                instructions.project_file_budget,
                instructions.project_total_budget,
                budgets.agents_md_bytes,
                budgets.agents_md_omitted,
            ),
            .agents_local_md => content,
        };
        if (body.len == 0) return null;

        return try std.fmt.allocPrint(a, "{s}{s}:\n\n{s}", .{ memory_prefix, item.path, body });
    }

    fn isWithinWorkspace(t: *const Tracker, a: Allocator, file_path: []const u8, allowed_roots: []const []const u8) Allocator.Error!bool {
        const facts = try permission_paths.resolve(a, t.io, file_path);
        return factsWithinRoots(facts, allowed_roots);
    }

    fn isReadDeniedFor(t: *const Tracker, a: Allocator, scope_opt: ?*c.Scope, file_path: []const u8) Allocator.Error!bool {
        const engine = t.opts.engine orelse return false;
        const scope = scope_opt orelse return false;
        const access = Engine.Access.init(engine, scope);
        defer access.deinit();
        const facts = try permission_paths.resolve(a, t.io, file_path);
        return (try access.read(a, facts)) == .denied;
    }
};

fn isRegularFile(io: Io, file_path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, file_path, .{}) catch return false;
    return st.kind == .file;
}

fn expandAllowedRoots(a: Allocator, io: Io, workspace_roots: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (workspace_roots) |root| {
        try out.append(a, root);
        const real = Io.Dir.cwd().realPathFileAlloc(io, root, a) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!permission_paths.same(real, root)) try out.append(a, real);
    }
    return out.items;
}

fn factsWithinRoots(facts: permission_paths.Facts, roots: []const []const u8) bool {
    const real = facts.real orelse return false;
    return inAnyRoot(roots, facts.lexical) and inAnyRoot(roots, real);
}

fn inAnyRoot(roots: []const []const u8, file_path: []const u8) bool {
    for (roots) |r| if (permission_paths.below(r, file_path) != null) return true;
    return false;
}

fn matchesCeiling(a: Allocator, io: Io, root: []const u8, ceiling: []const u8, real_ceiling: []const u8, user_root: []const u8) Allocator.Error!bool {
    const primary = try instructions.gitRootBefore(a, io, root, user_root) orelse root;
    if (permission_paths.same(ceiling, primary)) return true;
    const real_primary = Io.Dir.cwd().realPathFileAlloc(io, primary, a) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => primary,
    };
    return permission_paths.same(real_ceiling, real_primary);
}

fn isDifferentCeiling(
    a: Allocator,
    io: Io,
    workspace_roots: []const []const u8,
    project_root: ?[]const u8,
    ceiling: []const u8,
    user_root: []const u8,
) Allocator.Error!bool {
    if (workspace_roots.len == 0 and project_root == null) return false;
    const real_ceiling = Io.Dir.cwd().realPathFileAlloc(io, ceiling, a) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => ceiling,
    };
    if (workspace_roots.len > 0 and try matchesCeiling(a, io, workspace_roots[0], ceiling, real_ceiling, user_root)) return false;
    if (project_root) |pr| if (try matchesCeiling(a, io, pr, ceiling, real_ceiling, user_root)) return false;
    return true;
}

fn collectRulesFromDir(
    a: Allocator,
    io: Io,
    rules_dir: []const u8,
    glob_base_dir: []const u8,
    accessed_path: []const u8,
    include_always_on: bool,
    memory_type: []const u8,
    out: *std.ArrayList(Candidate),
) Allocator.Error!void {
    var conditional: std.ArrayList(Candidate) = .empty;
    for (try instructions.collectRuleFiles(a, io, rules_dir, null)) |rule_file| {
        const meta = try instructions.readRuleMeta(a, io, rule_file, null) orelse continue;
        switch (meta.trigger) {
            .always_on => if (include_always_on) try out.append(a, .{ .path = rule_file, .kind = .rule, .memory_type = memory_type }),
            .glob => if (meta.globs.len > 0 and try instructions.globsMatchTarget(a, meta.globs, glob_base_dir, accessed_path)) {
                try conditional.append(a, .{ .path = rule_file, .kind = .rule, .memory_type = memory_type, .globs = meta.globs });
            },
            .manual, .model_decision => {},
        }
    }
    try out.appendSlice(a, conditional.items);
}

fn applyBudget(
    a: Allocator,
    file_path: []const u8,
    content: []const u8,
    file_budget: usize,
    total_budget: usize,
    used: *usize,
    omitted_hints: *usize,
) Allocator.Error![]const u8 {
    const remaining = total_budget -| used.*;
    const limit = @min(file_budget, remaining);
    if (content.len <= limit) {
        used.* += content.len;
        return content;
    }
    const kept = util.cutUtf8(content, limit);
    used.* += kept.len;
    if (kept.len == 0) {
        if (omitted_hints.* >= max_omitted_hints_per_kind) return "";
        omitted_hints.* += 1;
        return instructions.formatReadHint(a, file_path, false);
    }
    return std.fmt.allocPrint(a, "{s}\n\n{s}", .{ kept, try instructions.formatReadHint(a, file_path, true) });
}

fn wrapReminder(a: Allocator, sections: []const []const u8) Allocator.Error!?[]const u8 {
    if (sections.len == 0) return null;
    const joined = try std.mem.join(a, "\n\n", sections);
    return try std.fmt.allocPrint(a, "{s}\n{s}\n{s}", .{ reminder_open, joined, reminder_close });
}

fn readUtf8(a: Allocator, io: Io, file_path: []const u8) ![]const u8 {
    const st = try Io.Dir.cwd().statFile(io, file_path, .{});
    if (st.kind != .file) return error.NotFile;
    const text = try Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(instructions.max_file_bytes));
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    return text;
}

/// Deepest root in `roots` that contains `target` (or equals it).
fn findBestRoot(target: []const u8, roots: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (roots) |root| {
        if (permission_paths.below(root, target) == null) continue;
        if (best == null or root.len > best.?.len) best = root;
    }
    return best;
}

fn classifyPath(opts: Options, file_path: []const u8) Kind {
    const ext = fs_path.extension(file_path);
    if (std.mem.eql(u8, ext, ".md") or std.mem.eql(u8, ext, ".mdc")) {
        if (permission_paths.below(opts.user_root, file_path)) |rel| {
            if (std.mem.startsWith(u8, rel, instructions.rules_dir_name ++ "/")) return .rule;
        }
        // 64 Unicode codepoints (max config_dir_name) can take up to 256 UTF-8 bytes.
        var marker_buf: [300]u8 = undefined;
        if (std.fmt.bufPrint(&marker_buf, "/{s}/{s}/", .{ opts.config_dir_name, instructions.rules_dir_name })) |marker| {
            if (std.mem.find(u8, file_path, marker) != null) return .rule;
        } else |_| {}
    }
    const base = fs_path.basename(file_path);
    const is_local = if (builtin.os.tag.isDarwin())
        std.ascii.eqlIgnoreCase(base, instructions.local_file_name)
    else
        std.mem.eql(u8, base, instructions.local_file_name);
    return if (is_local) .agents_local_md else .agents_md;
}

const StartupTier = enum { user, project, local };
const StartupSection = struct {
    path: []const u8,
    tier: StartupTier,
    body_bytes: usize,
};

const contents_prefix = "Contents of ";
const user_tier_suffix = " (user's private global instructions for all projects):";
const project_tier_suffix = " (project instructions, checked into the codebase):";
const local_tier_suffix = " (user's private project instructions, not checked into the codebase):";
const omitted_list_marker = "\n\nThe automatic instruction limit omitted files.";
const truncated_hint_marker = "\n\nThe instruction file ";

fn parseStartupHeader(line: []const u8) ?struct { path: []const u8, tier: StartupTier } {
    if (!std.mem.startsWith(u8, line, contents_prefix)) return null;
    const rest = line[contents_prefix.len..];
    const tiers = [_]struct { suffix: []const u8, tier: StartupTier }{
        .{ .suffix = user_tier_suffix, .tier = .user },
        .{ .suffix = project_tier_suffix, .tier = .project },
        .{ .suffix = local_tier_suffix, .tier = .local },
    };
    for (tiers) |entry| {
        if (std.mem.endsWith(u8, rest, entry.suffix)) {
            const candidate = rest[0 .. rest.len - entry.suffix.len];
            if (candidate.len > 0 and candidate[0] == '/') return .{ .path = candidate, .tier = entry.tier };
        }
    }
    return null;
}

fn measureStartupBodyBytes(raw_section: []const u8) usize {
    var body = util.trimSpace(raw_section);
    if (std.mem.find(u8, body, omitted_list_marker)) |at| {
        body = util.trimSpace(body[0..at]);
    }
    if (std.mem.lastIndexOf(u8, body, truncated_hint_marker)) |at| {
        const tail = body[at..];
        if (std.mem.find(u8, tail, "was truncated by the automatic instruction budget.") != null) {
            body = std.mem.trimEnd(u8, body[0..at], " \t\r\n");
        }
    }
    return body.len;
}

fn extractStartupSectionsFromMessage(
    a: Allocator,
    m: types.Message,
    out: *std.ArrayList(StartupSection),
    omitted_out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const omitted_header = "The automatic instruction limit omitted files.";
    for (m.blocks) |b| if (b == .text) {
        const text = b.text.text;
        var pos: usize = 0;
        while (std.mem.findPos(u8, text, pos, reminder_open)) |open| {
            const inner_start = open + reminder_open.len;
            const close = std.mem.findPos(u8, text, inner_start, reminder_close) orelse break;
            const inner = text[inner_start..close];
            pos = close + reminder_close.len;

            var cur_path: ?[]const u8 = null;
            var cur_tier: StartupTier = .project;
            var body_start: usize = 0;
            var in_omitted = false;
            var i: usize = 0;
            while (i < inner.len) {
                const nl = std.mem.findScalarPos(u8, inner, i, '\n') orelse inner.len;
                const line = std.mem.trimEnd(u8, inner[i..nl], "\r");
                if (parseStartupHeader(line)) |hdr| {
                    in_omitted = false;
                    if (cur_path) |p| {
                        try out.append(a, .{
                            .path = p,
                            .tier = cur_tier,
                            .body_bytes = measureStartupBodyBytes(inner[body_start..i]),
                        });
                    }
                    cur_path = hdr.path;
                    cur_tier = hdr.tier;
                    body_start = if (nl < inner.len) nl + 1 else inner.len;
                } else if (std.mem.startsWith(u8, line, omitted_header)) {
                    in_omitted = true;
                } else if (in_omitted) {
                    if (std.mem.startsWith(u8, line, "- \"")) {
                        if (json.parse(a, line[2..]) catch null) |v| if (v == .string and v.string.len > 0 and v.string[0] == '/') {
                            try omitted_out.append(a, v.string);
                        };
                    } else if (!std.mem.startsWith(u8, line, "Additional omitted files:")) {
                        in_omitted = false;
                    }
                }
                if (nl == inner.len) break;
                i = nl + 1;
            }
            if (cur_path) |p| {
                try out.append(a, .{
                    .path = p,
                    .tier = cur_tier,
                    .body_bytes = measureStartupBodyBytes(inner[body_start..]),
                });
            }
        }
    };
}

fn extractMemoryPathsFromMessage(a: Allocator, m: types.Message, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    for (m.blocks) |b| switch (b) {
        .text => |t| try extractMemoryPathsFromText(a, t.text, out),
        .tool_result => |r| switch (r.content) {
            .string => |s| try extractMemoryPathsFromText(a, s, out),
            .array => |arr| for (arr.items) |x| if (x == .object) {
                if (x.object.get("text")) |tv| if (tv == .string) try extractMemoryPathsFromText(a, tv.string, out);
            },
            else => {},
        },
        else => {},
    };
}

/// Scans `<system-reminder>...</system-reminder>` blocks in `text` for
/// `Memory: <abs_path>:\n\n` headers emitted by `wrapReminder`.
pub fn extractMemoryPathsFromText(a: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, reminder_open)) |open| {
        const inner_start = open + reminder_open.len;
        const close = std.mem.findPos(u8, text, inner_start, reminder_close) orelse break;
        const inner = text[inner_start..close];
        pos = close + reminder_close.len;

        var i: usize = 0;
        while (i < inner.len) {
            const nl = std.mem.findScalarPos(u8, inner, i, '\n') orelse inner.len;
            const line = std.mem.trimEnd(u8, inner[i..nl], "\r");
            const prev_blank = i == 0 or (i == 1 and inner[0] == '\n') or (i >= 2 and inner[i - 1] == '\n' and inner[i - 2] == '\n');
            if (prev_blank and std.mem.startsWith(u8, line, memory_prefix) and line.len > memory_prefix.len + 1 and line[line.len - 1] == ':') {
                const candidate = line[memory_prefix.len .. line.len - 1];
                // Must be followed by a blank line (`\n\n` or `\r\n\r\n`).
                const after_nl = if (nl < inner.len) nl + 1 else inner.len;
                const next_blank = after_nl < inner.len and (inner[after_nl] == '\n' or (inner[after_nl] == '\r' and after_nl + 1 < inner.len and inner[after_nl + 1] == '\n'));
                if (candidate.len > 0 and candidate[0] == '/' and next_blank) {
                    try out.append(a, candidate);
                }
            }
            if (nl == inner.len) break;
            i = nl + 1;
        }
    }
}

// ---- tests ------------------------------------------------------------------

const SystemTmp = @import("../test_util.zig").SystemTmp;

const TestEnv = struct {
    arena: std.heap.ArenaAllocator,
    tmp: SystemTmp,
    root: []const u8,

    fn init() !TestEnv {
        var e: TestEnv = .{ .arena = .init(std.testing.allocator), .tmp = try .init(), .root = undefined };
        e.root = try e.arena.allocator().dupe(u8, e.tmp.path());
        return e;
    }
    fn deinit(e: *TestEnv) void {
        e.arena.deinit();
        e.tmp.deinit();
    }
    fn pathOf(e: *TestEnv, rel: []const u8) ![]const u8 {
        return fs_path.join(e.arena.allocator(), &.{ e.root, rel });
    }
    fn write(e: *TestEnv, rel: []const u8, data: []const u8) !void {
        try util.writeFile(std.testing.io, try e.pathOf(rel), data);
    }
};

test "jit_instructions: conditional rules load once on matching access" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    try e.write("repo/.qoder/rules/a.md", "RULE-55");
    try e.write("repo/.qoder/rules/b.md", "---\npaths: [\"src/**\"]\n---\nSay PATH-66.\n");
    try e.write("home/.qoder/rules/u.md", "---\npaths: [\"src/**\"]\n---\nUSER-PATH-77\n");
    try e.write("repo/src/sum.js", "export const sum = (a, b) => a + b;\n");
    try e.write("repo/docs/readme.md", "hi\n");

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const roots = [_][]const u8{repo};

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker.deinit();

    // Non-matching path produces nothing.
    try tracker.noteAccess(try e.pathOf("repo/docs/readme.md"), &roots);
    try std.testing.expect((try tracker.drain(a)) == null);

    // Matching path loads both project and user conditional rules, stripping frontmatter.
    try tracker.noteAccess(try e.pathOf("repo/src/sum.js"), &roots);
    const first = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, first, "Memory: ") != null);
    try std.testing.expect(std.mem.find(u8, first, "Say PATH-66.") != null);
    try std.testing.expect(std.mem.find(u8, first, "USER-PATH-77") != null);
    try std.testing.expect(std.mem.find(u8, first, "paths:") == null);
    try std.testing.expect(std.mem.find(u8, first, "RULE-55") == null);

    // Second access to src/ does not repeat already-loaded rules.
    try tracker.noteAccess(try e.pathOf("repo/src/sum.js"), &roots);
    try std.testing.expect((try tracker.drain(a)) == null);
}

test "jit_instructions: resume restore and post-compact reconciliation" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    try e.write("repo/.qoder/rules/b.md", "---\npaths: [\"src/**\"]\n---\nPATH-66");
    try e.write("repo/src/sum.js", "1");

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const rule_path = try e.pathOf("repo/.qoder/rules/b.md");
    const roots = [_][]const u8{repo};

    // Simulate a resumed transcript that already disclosed b.md.
    const emitted = try std.fmt.allocPrint(a, "<system-reminder>\nMemory: {s}:\n\nPATH-66\n</system-reminder>", .{rule_path});
    const entry: c.Entry = .{
        .uuid = "11111111-2222-4333-8444-555555555555".*,
        .parent = null,
        .timestamp_ms = 1,
        .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = emitted } }} },
        .meta = .{ .synthetic = true },
    };

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker.deinit();
    try tracker.restoreFromEntries(&.{entry});

    // Accessing src/sum.js again must NOT repeat b.md.
    try tracker.noteAccess(try e.pathOf("repo/src/sum.js"), &roots);
    try std.testing.expect((try tracker.drain(a)) == null);

    // If b.md survived compaction in the preserved tail, do not repeat it.
    const surviving_with = [_]types.Message{entry.message};
    try std.testing.expect((try tracker.reconcileAfterCompact(a, &surviving_with)) == null);

    // If compaction summarized away b.md, reconcile re-emits it.
    const surviving_without = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = .{ .text = "Summary" } }} }};
    const reemitted = (try tracker.reconcileAfterCompact(a, &surviving_without)).?;
    try std.testing.expectEqualStrings(emitted, reemitted);
}

test "jit_instructions: respects rule byte budget and Read deny rules" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    const big = try a.alloc(u8, 10 * 1024);
    @memset(big, 'z');
    try e.write("repo/.qoder/rules/big.md", try std.fmt.allocPrint(a, "---\npaths: [\"src/**\"]\n---\n{s}", .{big}));
    try e.write("repo/.qoder/rules/denied.md", "---\npaths: [\"src/**\"]\n---\nSECRET-DENIED");
    try e.write("repo/src/sum.js", "1");

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const roots = [_][]const u8{repo};

    // Permission engine denying Read on denied.md.
    const rt_t: c.Runtime.Testing = try .init();
    defer rt_t.deinit();
    const view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(rt_t.rt, .{ .session_id = "s", .cwd = repo, .tools = &view });
    defer scope.release();
    const engine = try Engine.init(rt_t.rt, .{
        .settings = .{ .merged = json.emptyObject(), .layers = .initFill(json.emptyObject()), .warnings = &.{} },
        .home = e.root,
        .data = .{ .root = e.root, .project = e.root },
        .config_dir_name = ".qoder",
        .disallowed = &.{"Read(//**/denied.md)"},
    });
    defer engine.deinit();

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{
        .user_root = user_root,
        .engine = engine,
        .scope = scope,
    });
    defer tracker.deinit();
    // Pretend startup already used 10 KiB of the 16 KiB rule pool -> 6 KiB left.
    try tracker.seedStartup(&.{}, 10 * 1024, 0);

    try tracker.noteAccess(try e.pathOf("repo/src/sum.js"), &roots);
    const out = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out, "SECRET-DENIED") == null);
    try std.testing.expect(std.mem.find(u8, out, "was truncated by the automatic instruction budget") != null);
    try std.testing.expect(out.len < 7 * 1024);
}

test "jit_instructions: restoreFromEntries seeds startup rule bytes and paths" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    const big = try a.alloc(u8, 8 * 1024);
    @memset(big, 'a');
    try e.write("repo/.qoder/rules/start1.md", big);
    try e.write("repo/.qoder/rules/start2.md", big);
    try e.write("repo/.qoder/rules/cond.md", "---\npaths: [\"src/**\"]\n---\nCOND-BODY");
    try e.write("repo/src/sum.js", "1");

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const p1 = try e.pathOf("repo/.qoder/rules/start1.md");
    const p2 = try e.pathOf("repo/.qoder/rules/start2.md");
    const roots = [_][]const u8{repo};

    const startup_block = try std.fmt.allocPrint(
        a,
        "<system-reminder>\nContents of {s} (project instructions, checked into the codebase):\n\n{s}\n\nContents of {s} (project instructions, checked into the codebase):\n\n{s}\n</system-reminder>\n",
        .{ p1, big, p2, big },
    );
    const entry: c.Entry = .{
        .uuid = "11111111-2222-4333-8444-555555555555".*,
        .parent = null,
        .timestamp_ms = 1,
        .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = startup_block } }} },
        .meta = .{},
    };

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker.deinit();
    try tracker.restoreFromEntries(&.{entry});

    // Startup rules already filled the 16 KiB pool, so cond.md gets an omitted hint.
    try tracker.noteAccess(try e.pathOf("repo/src/sum.js"), &roots);
    const out = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out, "was omitted by the automatic instruction budget") != null);
    try std.testing.expect(std.mem.find(u8, out, "COND-BODY") == null);
}

test "jit_instructions: subdirectory AGENTS.md, multi-level order and AGENTS.local.md" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    try e.write("repo/AGENTS.md", "ROOT-AGENTS\n");
    try e.write("repo/.qoder/rules/r.md", "---\npaths: [\"a/**\"]\n---\nPROJ-RULE\n");
    try e.write("repo/a/AGENTS.md", "LEVEL-A\n");
    try e.write("repo/a/AGENTS.local.md", "LOCAL-A\n");
    try e.write("repo/a/b/AGENTS.md", "LEVEL-B\n");
    try e.write("repo/a/b/AGENTS.local.md", "LOCAL-B\n");
    try e.write("repo/a/b/file.txt", "hi\n");
    try e.write("home/.qoder/rules/u.md", "---\npaths: [\"a/**\"]\n---\nUSER-RULE\n");

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const roots = [_][]const u8{repo};

    var warnings: std.ArrayList([]const u8) = .empty;
    const startup = try instructions.collectDetailed(a, std.testing.io, .{
        .user_root = user_root,
        .cwd = repo,
        .warnings = &warnings,
    });

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker.deinit();
    try tracker.seedStartup(startup.loaded_paths, startup.rule_bytes_used, startup.agents_md_bytes_used);

    // Accessing a file under a/b emits in QC order: project rule -> AGENTS.md shallow-to-deep -> AGENTS.local.md shallow-to-deep -> user rule.
    try tracker.noteAccess(try e.pathOf("repo/a/b/file.txt"), &roots);
    const out = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out, "ROOT-AGENTS") == null);

    const i_proj_rule = std.mem.find(u8, out, "PROJ-RULE").?;
    const i_a = std.mem.find(u8, out, "LEVEL-A").?;
    const i_b = std.mem.find(u8, out, "LEVEL-B").?;
    const i_la = std.mem.find(u8, out, "LOCAL-A").?;
    const i_lb = std.mem.find(u8, out, "LOCAL-B").?;
    const i_user_rule = std.mem.find(u8, out, "USER-RULE").?;
    try std.testing.expect(i_proj_rule < i_a and i_a < i_b and i_b < i_la and i_la < i_lb and i_lb < i_user_rule);

    // Second access to the same directory does not repeat anything.
    try tracker.noteAccess(try e.pathOf("repo/a/b/file.txt"), &roots);
    try std.testing.expect((try tracker.drain(a)) == null);

    // Accessing a directory directly also triggers its AGENTS.md.
    try e.write("repo/c/AGENTS.md", "DIR-C\n");
    try tracker.noteAccess(try e.pathOf("repo/c"), &roots);
    const out_dir = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out_dir, "DIR-C") != null);
}

test "jit_instructions: @path imports in subdirectory AGENTS.md" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("outside.md", "OUTSIDE-SECRET\n");
    try e.write("repo/.git/HEAD", "");
    try e.write("repo/AGENTS.md", "ROOT @shared.md\n");
    try e.write("repo/shared.md", "ALREADY-AT-STARTUP\n");
    try e.write("repo/sub/AGENTS.md", "SUB-HEAD\n@./extra.md\n@../shared.md\n`@./ignored.md`\n@../../outside.md\n@./cycle.md\n");
    try e.write("repo/sub/extra.md", "EXTRA-99\n");
    try e.write("repo/sub/ignored.md", "IN-BACKTICKS\n");
    try e.write("repo/sub/cycle.md", "CYCLE-OK @./AGENTS.md\n");
    try e.write("repo/sub/file.txt", "x\n");

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const roots = [_][]const u8{repo};

    var warnings: std.ArrayList([]const u8) = .empty;
    const startup = try instructions.collectDetailed(a, std.testing.io, .{
        .user_root = user_root,
        .cwd = repo,
        .warnings = &warnings,
    });

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker.deinit();
    try tracker.seedStartup(startup.loaded_paths, startup.rule_bytes_used, startup.agents_md_bytes_used);

    try tracker.noteAccess(try e.pathOf("repo/sub/file.txt"), &roots);
    const out = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out, "SUB-HEAD") != null);
    try std.testing.expect(std.mem.find(u8, out, "EXTRA-99") != null);
    try std.testing.expect(std.mem.find(u8, out, "CYCLE-OK") != null);
    try std.testing.expect(std.mem.find(u8, out, "ALREADY-AT-STARTUP") == null);
    try std.testing.expect(std.mem.find(u8, out, "IN-BACKTICKS") == null);
    try std.testing.expect(std.mem.find(u8, out, "OUTSIDE-SECRET") == null);
    // Parent file precedes imported children.
    try std.testing.expect(std.mem.find(u8, out, "SUB-HEAD").? < std.mem.find(u8, out, "EXTRA-99").?);
}

test "jit_instructions: AGENTS.md budget shared with startup while AGENTS.local.md is unbudgeted" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    const big_sub = try a.alloc(u8, 10 * 1024);
    @memset(big_sub, 's');
    const big_local = try a.alloc(u8, 30 * 1024);
    @memset(big_local, 'l');
    try e.write("repo/sub/AGENTS.md", big_sub);
    try e.write("repo/sub/AGENTS.local.md", big_local);
    try e.write("repo/sub/file.txt", "1");
    try e.write("repo/sub2/AGENTS.md", "SUB2-OMITTED");
    try e.write("repo/sub2/file.txt", "2");

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const roots = [_][]const u8{repo};

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker.deinit();
    // 28 KiB already consumed at startup -> 4 KiB left for project AGENTS.md.
    try tracker.seedStartup(&.{}, 0, 28 * 1024);

    try tracker.noteAccess(try e.pathOf("repo/sub/file.txt"), &roots);
    const out1 = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out1, "was truncated by the automatic instruction budget") != null);
    // Full 30 KiB AGENTS.local.md must be emitted unbudgeted.
    try std.testing.expect(std.mem.find(u8, out1, big_local) != null);

    // Budget is now 0 -> sub2/AGENTS.md is omitted with hint.
    try tracker.noteAccess(try e.pathOf("repo/sub2/file.txt"), &roots);
    const out2 = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out2, "was omitted by the automatic instruction budget") != null);
    try std.testing.expect(std.mem.find(u8, out2, "SUB2-OMITTED") == null);
}

test "jit_instructions: blocks files outside workspace, ancestor above add-dir, and symlink escapes" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("outside/AGENTS.md", "OUTSIDE-AGENTS\n");
    try e.write("outside/secret.md", "OUTSIDE-IMPORT\n");
    try e.write("outside/file.txt", "x\n");
    try e.write("repo/.git/HEAD", "");
    try e.write("repo/shared.md", "INSIDE-SHARED\n");
    try e.write("repo/sub/file.txt", "1\n");
    try e.write("repo/ok/AGENTS.md", "OK-AGENTS\n@./escape.md\n@./inside.md\n");
    try e.write("repo/ok/file.txt", "2\n");
    try e.write("extra_repo/.git/HEAD", "");
    try e.write("extra_repo/AGENTS.md", "EXTRA-PARENT-FORBIDDEN\n");
    try e.write("extra_repo/pkg/AGENTS.md", "EXTRA-PKG-OK\n");
    try e.write("extra_repo/pkg/file.txt", "3\n");

    // Symlink sub/AGENTS.md -> outside/AGENTS.md (escape)
    try Io.Dir.cwd().symLink(std.testing.io, try e.pathOf("outside/AGENTS.md"), try e.pathOf("repo/sub/AGENTS.md"), .{});
    // Symlink repo/linkdir -> outside (escape)
    try Io.Dir.cwd().symLink(std.testing.io, try e.pathOf("outside"), try e.pathOf("repo/linkdir"), .{ .is_directory = true });
    // Symlink repo/ok/escape.md -> outside/secret.md (escape)
    try Io.Dir.cwd().symLink(std.testing.io, try e.pathOf("outside/secret.md"), try e.pathOf("repo/ok/escape.md"), .{});
    // Symlink repo/ok/inside.md -> repo/shared.md (within workspace -> allowed)
    try Io.Dir.cwd().symLink(std.testing.io, try e.pathOf("repo/shared.md"), try e.pathOf("repo/ok/inside.md"), .{});

    const repo = try e.pathOf("repo");
    const extra_pkg = try e.pathOf("extra_repo/pkg");
    const user_root = try e.pathOf("home/.qoder");
    const roots = [_][]const u8{ repo, extra_pkg };

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker.deinit();

    // Outside file directly.
    try tracker.noteAccess(try e.pathOf("outside/file.txt"), &roots);
    try std.testing.expect((try tracker.drain(a)) == null);

    // Symlinked AGENTS.md pointing outside workspace.
    try tracker.noteAccess(try e.pathOf("repo/sub/file.txt"), &roots);
    try std.testing.expect((try tracker.drain(a)) == null);

    // Symlinked directory pointing outside workspace.
    try tracker.noteAccess(try e.pathOf("repo/linkdir/file.txt"), &roots);
    try std.testing.expect((try tracker.drain(a)) == null);

    // Symlink @import escaping outside is blocked; intra-workspace symlink @import succeeds.
    try tracker.noteAccess(try e.pathOf("repo/ok/file.txt"), &roots);
    const out_ok = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out_ok, "OK-AGENTS") != null);
    try std.testing.expect(std.mem.find(u8, out_ok, "INSIDE-SHARED") != null);
    try std.testing.expect(std.mem.find(u8, out_ok, "OUTSIDE-IMPORT") == null);

    // Additional directory loads its own AGENTS.md but never an ancestor outside it.
    try tracker.noteAccess(try e.pathOf("extra_repo/pkg/file.txt"), &roots);
    const out_extra = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out_extra, "EXTRA-PKG-OK") != null);
    try std.testing.expect(std.mem.find(u8, out_extra, "EXTRA-PARENT-FORBIDDEN") == null);
}

test "jit_instructions: subdir AGENTS.md resume, startup @import dedup, and compaction" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    const big_startup = try a.alloc(u8, 24 * 1024);
    @memset(big_startup, 'x');
    try e.write("repo/AGENTS.md", try std.fmt.allocPrint(a, "{s}\n@inlined/AGENTS.md\n", .{big_startup}));
    try e.write("repo/inlined/AGENTS.md", "INLINED-AT-START\n");
    try e.write("repo/inlined/f.txt", "1");
    try e.write("repo/sub/AGENTS.md", "SUB-99\n");
    try e.write("repo/sub/AGENTS.local.md", "SUB-LOCAL-99\n");
    try e.write("repo/sub/f.txt", "2");

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const root_agents = try e.pathOf("repo/AGENTS.md");
    const sub_agents = try e.pathOf("repo/sub/AGENTS.md");
    const sub_local = try e.pathOf("repo/sub/AGENTS.local.md");
    const roots = [_][]const u8{repo};

    const startup_block = try std.fmt.allocPrint(
        a,
        "<system-reminder>\nContents of {s} (project instructions, checked into the codebase):\n\n{s}\n</system-reminder>\n",
        .{ root_agents, big_startup },
    );
    const emitted = try std.fmt.allocPrint(
        a,
        "<system-reminder>\nMemory: {s}:\n\nSUB-99\n\n\nMemory: {s}:\n\nSUB-LOCAL-99\n\n</system-reminder>",
        .{ sub_agents, sub_local },
    );
    const e0: c.Entry = .{
        .uuid = "11111111-2222-4333-8444-555555555551".*,
        .parent = null,
        .timestamp_ms = 1,
        .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = startup_block } }} },
        .meta = .{},
    };
    const e1: c.Entry = .{
        .uuid = "11111111-2222-4333-8444-555555555552".*,
        .parent = null,
        .timestamp_ms = 2,
        .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = emitted } }} },
        .meta = .{ .synthetic = true },
    };

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker.deinit();
    try tracker.restoreFromEntries(&.{ e0, e1 });

    // Startup @import child inlined/AGENTS.md is NOT re-emitted after resume.
    try tracker.noteAccess(try e.pathOf("repo/inlined/f.txt"), &roots);
    try std.testing.expect((try tracker.drain(a)) == null);

    // Already-disclosed sub/AGENTS.md and sub/AGENTS.local.md are NOT repeated after resume.
    try tracker.noteAccess(try e.pathOf("repo/sub/f.txt"), &roots);
    try std.testing.expect((try tracker.drain(a)) == null);

    // Startup agents_md_bytes_used was restored (24 KiB -> 8 KiB left).
    try std.testing.expectEqual(@as(usize, 24 * 1024), tracker.startup_agents_md_bytes);

    // Compaction dropping e1 re-emits both sub/AGENTS.md and sub/AGENTS.local.md.
    const summary_only = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = .{ .text = "Summary" } }} }};
    const reemitted = (try tracker.reconcileAfterCompact(a, &summary_only)).?;
    try std.testing.expect(std.mem.find(u8, reemitted, "SUB-99") != null);
    try std.testing.expect(std.mem.find(u8, reemitted, "SUB-LOCAL-99") != null);
}

test "jit_instructions: review hardening (classifyPath aliases, omitted startup dedup, post-compact symlink swap, runtime add_directories)" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    // 1. classifyPath handles /private/var <-> /var alias safely without slicing panic.
    const alias_opts: Options = .{ .user_root = "/private/var/folders/x/.qoder" };
    if (builtin.os.tag.isDarwin()) {
        try std.testing.expectEqual(Kind.rule, classifyPath(alias_opts, "/var/folders/x/.qoder/rules/u.md"));
        try std.testing.expectEqual(Kind.agents_md, classifyPath(alias_opts, "/var/folders/x/.qoder"));
    }

    // 2. Startup omitted files listed under the omission hint are seeded into startup_seen on resume.
    try e.write("repo/.git/HEAD", "");
    try e.write("repo/sub/AGENTS.md", "OMITTED-AT-START\n");
    try e.write("repo/sub/f.txt", "1\n");
    const repo = try e.pathOf("repo");
    const sub_agents = try e.pathOf("repo/sub/AGENTS.md");
    const user_root = try e.pathOf("home/.qoder");
    const omitted_block = try std.fmt.allocPrint(
        a,
        "<system-reminder>\nThe automatic instruction limit omitted files. Use Read if you need their contents.\n- {s}\n</system-reminder>\n",
        .{try json.quote(a, sub_agents)},
    );
    const e_omitted: c.Entry = .{
        .uuid = "11111111-2222-4333-8444-555555555559".*,
        .parent = null,
        .timestamp_ms = 1,
        .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = omitted_block } }} },
        .meta = .{},
    };
    var t_omitted: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer t_omitted.deinit();
    try t_omitted.restoreFromEntries(&.{e_omitted});
    try t_omitted.noteAccess(try e.pathOf("repo/sub/f.txt"), &.{repo});
    try std.testing.expect((try t_omitted.drain(a)) == null);

    // 3. Re-reading on compaction blocks symlink swaps outside workspace and out-of-workspace transcript entries,
    //    and respects runtime add_directories via Engine.Access.workspaceRoots.
    try e.write("outside/secret.md", "SECRET-ESCAPE\n");
    try e.write("extra/pkg/AGENTS.md", "RUNTIME-EXTRA\n");
    try e.write("extra/pkg/f.txt", "1\n");
    try e.write("repo/swap/AGENTS.md", "INITIAL-OK\n");
    try e.write("repo/swap/f.txt", "1\n");

    const rt_t: c.Runtime.Testing = try .init();
    defer rt_t.deinit();
    const view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(rt_t.rt, .{ .session_id = "s", .cwd = repo, .tools = &view });
    defer scope.release();
    const engine = try Engine.init(rt_t.rt, .{
        .settings = .{ .merged = json.emptyObject(), .layers = .initFill(json.emptyObject()), .warnings = &.{} },
        .home = e.root,
        .data = .{ .root = e.root, .project = e.root },
        .config_dir_name = ".qoder",
    });
    defer engine.deinit();

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{
        .user_root = user_root,
        .engine = engine,
        .scope = scope,
    });
    defer tracker.deinit();

    // Load swap/AGENTS.md while it is a legitimate file inside repo.
    try tracker.noteAccess(try e.pathOf("repo/swap/f.txt"), &.{repo});
    const first = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, first, "INITIAL-OK") != null);

    // Replace swap/AGENTS.md with a symlink pointing outside workspace before compaction.
    try Io.Dir.cwd().deleteFile(std.testing.io, try e.pathOf("repo/swap/AGENTS.md"));
    try Io.Dir.cwd().symLink(std.testing.io, try e.pathOf("outside/secret.md"), try e.pathOf("repo/swap/AGENTS.md"), .{});
    const summary_only = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = .{ .text = "Summary" } }} }};
    try std.testing.expect((try tracker.reconcileAfterCompact(a, &summary_only)) == null);

    // Runtime add_directories allows loading from the newly added directory.
    const extra_dir = try e.pathOf("extra");
    try engine.applyUpdates(&.{.{ .add_directories = .{ .directories = &.{extra_dir}, .destination = .session } }});
    const access = Engine.Access.init(engine, scope);
    defer access.deinit();
    const eff_roots = try access.workspaceRoots(a);
    try tracker.noteAccess(try e.pathOf("extra/pkg/f.txt"), eff_roots);
    const out_extra = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out_extra, "RUNTIME-EXTRA") != null);
}

test "jit_instructions: replaceStartup updates startup set and prevents losing or doubling subdir instructions" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    try e.write("repo/AGENTS.md", "ROOT-OLD\n");
    try e.write("repo/sub/AGENTS.md", "SUB-99\n");
    try e.write("repo/sub/a.txt", "a\n");
    try e.write("repo/sub/b.txt", "b\n");
    try e.write("repo/other/AGENTS.md", "OTHER-77\n");
    try e.write("repo/other/f.txt", "f\n");

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const sub_agents = try e.pathOf("repo/sub/AGENTS.md");
    const other_agents = try e.pathOf("repo/other/AGENTS.md");

    // Simulate resuming a session where sub/AGENTS.md was previously loaded on demand
    // and repo/AGENTS.md previously imported other/AGENTS.md at startup.
    const old_startup_block = try std.fmt.allocPrint(
        a,
        "<system-reminder>\nContents of {s} (project instructions, checked into the codebase):\n\nROOT-OLD\n\nContents of {s} (project instructions, checked into the codebase):\n\nOTHER-77\n</system-reminder>\n",
        .{ try e.pathOf("repo/AGENTS.md"), other_agents },
    );
    const sub_mem = try std.fmt.allocPrint(a, "<system-reminder>\nMemory: {s}:\n\nSUB-99\n</system-reminder>", .{sub_agents});
    const entries = [_]c.Entry{
        .{ .uuid = "11111111-2222-4333-8444-555555555551".*, .parent = null, .timestamp_ms = 1, .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = old_startup_block } }} } },
        .{ .uuid = "11111111-2222-4333-8444-555555555552".*, .parent = "11111111-2222-4333-8444-555555555551".*, .timestamp_ms = 2, .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = sub_mem } }} }, .meta = .{ .synthetic = true } },
    };

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker.deinit();
    try tracker.restoreFromEntries(&entries);

    // Now replaceStartup with current startup set where other/AGENTS.md is no longer imported.
    var warnings: std.ArrayList([]const u8) = .empty;
    const current = try instructions.collectDetailed(a, std.testing.io, .{ .user_root = user_root, .cwd = repo, .warnings = &warnings });
    try tracker.replaceStartup(current.loaded_paths, current.rule_bytes_used, current.agents_md_bytes_used);

    // Accessing sub/b.txt does NOT double sub/AGENTS.md (still tracked in loaded_set).
    try tracker.noteAccess(try e.pathOf("repo/sub/b.txt"), &.{repo});
    try std.testing.expect((try tracker.drain(a)) == null);

    // Accessing other/f.txt NOW loads other/AGENTS.md because old startup_seen was replaced.
    try tracker.noteAccess(try e.pathOf("repo/other/f.txt"), &.{repo});
    const loaded_other = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, loaded_other, "OTHER-77") != null);

    // Now root AGENTS.md adds @sub/AGENTS.md before compaction: replaceStartup + reconcileAfterCompact
    // must skip sub/AGENTS.md (not double it) while still re-emitting other/AGENTS.md.
    try e.write("repo/AGENTS.md", "ROOT-NEW\n@sub/AGENTS.md\n");
    const post = try instructions.collectDetailed(a, std.testing.io, .{ .user_root = user_root, .cwd = repo, .warnings = &warnings });
    try tracker.replaceStartup(post.loaded_paths, post.rule_bytes_used, post.agents_md_bytes_used);
    const summary_only = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = .{ .text = "Summary" } }} }};
    const reemitted = (try tracker.reconcileAfterCompact(a, &summary_only)).?;
    try std.testing.expect(std.mem.find(u8, reemitted, "SUB-99") == null);
    try std.testing.expect(std.mem.find(u8, reemitted, "OTHER-77") != null);

    // If a legacy transcript had the same path in both entries[0]'s stale startup
    // block and a later Memory: entry, and replaceStartup removes it from startup,
    // it must remain tracked in loaded_set (not doubled on access, not lost on compact).
    var tracker2: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker2.deinit();
    const other_mem = try std.fmt.allocPrint(a, "<system-reminder>\nMemory: {s}:\n\nOTHER-77\n</system-reminder>", .{other_agents});
    const overlap_entries = [_]c.Entry{
        entries[0],
        .{ .uuid = "11111111-2222-4333-8444-555555555553".*, .parent = entries[0].uuid, .timestamp_ms = 2, .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = other_mem } }} }, .meta = .{ .synthetic = true } },
    };
    try tracker2.restoreFromEntries(&overlap_entries);
    try tracker2.replaceStartup(current.loaded_paths, current.rule_bytes_used, current.agents_md_bytes_used);
    try tracker2.noteAccess(try e.pathOf("repo/other/f.txt"), &.{repo});
    try std.testing.expect((try tracker2.drain(a)) == null);
    const reemitted2 = (try tracker2.reconcileAfterCompact(a, &summary_only)).?;
    try std.testing.expect(std.mem.find(u8, reemitted2, "OTHER-77") != null);
}

test "jit_instructions: add_dirs startup files are not doubled and extra rules load on demand" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    try e.write("repo/AGENTS.md", "MAIN_ROOT\n");
    try e.write("extra/AGENTS.md", "EXTRA_ROOT\n@./inlined.md\n");
    try e.write("extra/inlined.md", "EXTRA_INLINED\n");
    try e.write("extra/AGENTS.local.md", "EXTRA_LOCAL\n");
    try e.write("extra/.qoder/rules/always.md", "EXTRA_ALWAYS\n");
    try e.write("extra/.qoder/rules/cond.md", "---\npaths: [\"sub/**\"]\n---\nEXTRA_COND\n");
    try e.write("extra/sub/AGENTS.md", "EXTRA_SUB\n");
    try e.write("extra/sub/file.txt", "hi\n");

    const repo = try e.pathOf("repo");
    const extra = try e.pathOf("extra");
    const user_root = try e.pathOf("home/.qoder");
    const roots = [_][]const u8{ repo, extra };

    var warnings: std.ArrayList([]const u8) = .empty;
    const startup = try instructions.collectDetailed(a, std.testing.io, .{
        .user_root = user_root,
        .cwd = repo,
        .add_dirs = &.{extra},
        .warnings = &warnings,
    });
    try std.testing.expect(std.mem.find(u8, startup.instructions.?, "EXTRA_ROOT") != null);
    try std.testing.expect(std.mem.find(u8, startup.instructions.?, "EXTRA_LOCAL") != null);
    try std.testing.expect(std.mem.find(u8, startup.instructions.?, "EXTRA_ALWAYS") == null);

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker.deinit();
    try tracker.replaceStartup(startup.loaded_paths, startup.rule_bytes_used, startup.agents_md_bytes_used);

    // Accessing extra/sub/file.txt loads extra/.qoder/rules/always.md, cond.md, and sub/AGENTS.md
    // in QC order, without doubling extra/AGENTS.md or extra/AGENTS.local.md.
    try tracker.noteAccess(try e.pathOf("extra/sub/file.txt"), &roots);
    const out = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out, "EXTRA_ROOT") == null);
    try std.testing.expect(std.mem.find(u8, out, "EXTRA_LOCAL") == null);
    try std.testing.expect(std.mem.find(u8, out, "EXTRA_INLINED") == null);
    const idx_always = std.mem.find(u8, out, "EXTRA_ALWAYS").?;
    const idx_cond = std.mem.find(u8, out, "EXTRA_COND").?;
    const idx_sub = std.mem.find(u8, out, "EXTRA_SUB").?;
    try std.testing.expect(idx_always < idx_cond and idx_cond < idx_sub);

    // Second access produces nothing.
    try tracker.noteAccess(try e.pathOf("extra/sub/file.txt"), &roots);
    try std.testing.expect((try tracker.drain(a)) == null);

    // Added dir below user_root when home has `.git` must not load user rules as project rules when user=false.
    try e.write("home/.git/HEAD", "");
    try e.write("home/.qoder/rules/u-always.md", "USER_ALWAYS_SECRET\n");
    try e.write("home/.qoder/sub/f.txt", "x\n");
    const sub_in_user = try e.pathOf("home/.qoder/sub");
    var proj_only: Tracker = .init(std.testing.allocator, std.testing.io, .{
        .user_root = user_root,
        .user = false,
        .project = true,
    });
    defer proj_only.deinit();
    try proj_only.noteAccess(try e.pathOf("home/.qoder/sub/f.txt"), &.{ repo, sub_in_user });
    try std.testing.expect((try proj_only.drain(a)) == null);
}

test "jit_instructions: agentsMdExcludes skips matching subdir files, imports, and rules" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    try e.write("repo/.qoder/rules/skip.md", "---\npaths: [\"sub/**\"]\n---\nSKIP_RULE\n");
    try e.write("repo/.qoder/rules/keep.md", "---\npaths: [\"sub/**\"]\n---\nKEEP_RULE\n");
    try e.write("repo/sub/AGENTS.md", "SUB_EXCLUDED\n@./extra.md\n");
    try e.write("repo/sub/extra.md", "IMPORT_OF_EXCLUDED\n");
    try e.write("repo/sub/AGENTS.local.md", "SUB_LOCAL_KEPT\n");
    try e.write("repo/sub/nested/AGENTS.md", "NESTED_KEPT\n");
    try e.write("repo/sub/nested/file.txt", "hi\n");

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const sub_agents = try e.pathOf("repo/sub/AGENTS.md");
    const roots = [_][]const u8{repo};

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{
        .user_root = user_root,
        .agents_md_excludes = &.{ sub_agents, "**/rules/skip.md" },
    });
    defer tracker.deinit();

    try tracker.noteAccess(try e.pathOf("repo/sub/nested/file.txt"), &roots);
    const out = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, out, "KEEP_RULE") != null);
    try std.testing.expect(std.mem.find(u8, out, "NESTED_KEPT") != null);
    try std.testing.expect(std.mem.find(u8, out, "SUB_LOCAL_KEPT") != null);
    try std.testing.expect(std.mem.find(u8, out, "SKIP_RULE") == null);
    try std.testing.expect(std.mem.find(u8, out, "SUB_EXCLUDED") == null);
    try std.testing.expect(std.mem.find(u8, out, "IMPORT_OF_EXCLUDED") == null);

    // After compaction, newly configured excludes suppress previously loaded items too.
    tracker.opts.agents_md_excludes = &.{ sub_agents, "**/rules/skip.md", "**/nested/AGENTS.md" };
    const after_compact = (try tracker.reconcileAfterCompact(a, &.{})).?;
    try std.testing.expect(std.mem.find(u8, after_compact, "KEEP_RULE") != null);
    try std.testing.expect(std.mem.find(u8, after_compact, "SUB_LOCAL_KEPT") != null);
    try std.testing.expect(std.mem.find(u8, after_compact, "NESTED_KEPT") == null);
}

test "jit_instructions: on_loaded reports path_glob_match, nested_traversal, and include with metadata" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    try e.write("repo/.qoder/rules/ts.md", "---\npaths: [\"sub/**/*.ts\"]\n---\nTS_RULE\n");
    try e.write("repo/sub/AGENTS.md", "SUB_DOC\n@./imp.md\n");
    try e.write("repo/sub/imp.md", "IMP_DOC\n@./imp2.md\n");
    try e.write("repo/sub/imp2.md", "IMP2_DOC\n");
    try e.write("repo/sub/AGENTS.local.md", "LOCAL_DOC\n");
    try e.write("repo/sub/app.ts", "export {};\n");

    const Rec = struct {
        a: Allocator,
        events: std.ArrayList(LoadedEvent) = .empty,

        fn on(ptr: *anyopaque, ev: LoadedEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const globs = self.a.alloc([]const u8, ev.globs.len) catch return;
            for (globs, ev.globs) |*dst, g| dst.* = self.a.dupe(u8, g) catch "";
            self.events.append(self.a, .{
                .file_path = self.a.dupe(u8, ev.file_path) catch "",
                .memory_type = self.a.dupe(u8, ev.memory_type) catch "",
                .load_reason = self.a.dupe(u8, ev.load_reason) catch "",
                .globs = globs,
                .trigger_file_path = self.a.dupe(u8, ev.trigger_file_path) catch "",
                .parent_file_path = if (ev.parent_file_path) |p| self.a.dupe(u8, p) catch null else null,
            }) catch {};
        }
    };

    var rec: Rec = .{ .a = a };
    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const trigger = try e.pathOf("repo/sub/app.ts");
    const roots = [_][]const u8{repo};

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{
        .user_root = user_root,
        .on_loaded = .{ .ptr = &rec, .func = Rec.on },
    });
    defer tracker.deinit();

    try tracker.noteAccess(trigger, &roots);
    try std.testing.expectEqual(@as(usize, 5), rec.events.items.len);
    // 1. Conditional rule -> path_glob_match + globs
    try std.testing.expect(std.mem.endsWith(u8, rec.events.items[0].file_path, "ts.md"));
    try std.testing.expectEqualStrings("Project", rec.events.items[0].memory_type);
    try std.testing.expectEqualStrings("path_glob_match", rec.events.items[0].load_reason);
    try std.testing.expectEqual(@as(usize, 1), rec.events.items[0].globs.len);
    try std.testing.expectEqualStrings("sub/**/*.ts", rec.events.items[0].globs[0]);
    try std.testing.expectEqualStrings(trigger, rec.events.items[0].trigger_file_path);
    // 2. Subdir AGENTS.md -> nested_traversal
    try std.testing.expect(std.mem.endsWith(u8, rec.events.items[1].file_path, "sub/AGENTS.md"));
    try std.testing.expectEqualStrings("Project", rec.events.items[1].memory_type);
    try std.testing.expectEqualStrings("nested_traversal", rec.events.items[1].load_reason);
    // 3. Subdir AGENTS.local.md -> Local + nested_traversal
    try std.testing.expect(std.mem.endsWith(u8, rec.events.items[2].file_path, "sub/AGENTS.local.md"));
    try std.testing.expectEqualStrings("Local", rec.events.items[2].memory_type);
    try std.testing.expectEqualStrings("nested_traversal", rec.events.items[2].load_reason);
    // 4. Direct @import -> include + parent_file_path = sub/AGENTS.md
    try std.testing.expect(std.mem.endsWith(u8, rec.events.items[3].file_path, "sub/imp.md"));
    try std.testing.expectEqualStrings("include", rec.events.items[3].load_reason);
    try std.testing.expect(std.mem.endsWith(u8, rec.events.items[3].parent_file_path.?, "sub/AGENTS.md"));
    try std.testing.expectEqualStrings(trigger, rec.events.items[3].trigger_file_path);
    // 5. Transitive @import -> include + parent_file_path = sub/imp.md (immediate importer)
    try std.testing.expect(std.mem.endsWith(u8, rec.events.items[4].file_path, "sub/imp2.md"));
    try std.testing.expectEqualStrings("include", rec.events.items[4].load_reason);
    try std.testing.expect(std.mem.endsWith(u8, rec.events.items[4].parent_file_path.?, "sub/imp.md"));
    try std.testing.expectEqualStrings(trigger, rec.events.items[4].trigger_file_path);
}

test "jit_instructions: shared discovery with per-agent Cursor delivery, bare budget, and resume/compact" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    const big_root = try a.alloc(u8, 24 * 1024);
    @memset(big_root, 'r');
    try e.write("repo/AGENTS.md", big_root);
    const big_sub = try a.alloc(u8, 10 * 1024);
    @memset(big_sub, 's');
    try e.write("repo/sub/AGENTS.md", big_sub);
    try e.write("repo/sub/file.txt", "hi\n");
    try e.write("repo/other/AGENTS.md", "OTHER-88\n");
    try e.write("repo/other/file.txt", "hi\n");

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const roots = [_][]const u8{repo};

    var warnings: std.ArrayList([]const u8) = .empty;
    const startup = try instructions.collectDetailed(a, std.testing.io, .{
        .user_root = user_root,
        .cwd = repo,
        .warnings = &warnings,
    });

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer tracker.deinit();
    try tracker.replaceStartup(startup.loaded_paths, startup.rule_bytes_used, startup.agents_md_bytes_used);

    // Normal subagent inherits startup budget (32 KiB - 24 KiB = 8 KiB left).
    var sub_normal = tracker.cursor(null, false);
    defer sub_normal.deinit();
    // Bare/fork subagent omits startup budget (full 32 KiB left), yet still dedupes root AGENTS.md.
    var sub_bare = tracker.cursor(null, true);
    defer sub_bare.deinit();

    // Subagent reads sub/file.txt -> shared discovery records sub/AGENTS.md.
    try tracker.noteAccessFor(null, try e.pathOf("repo/sub/file.txt"), &roots);

    // Normal subagent receives truncated sub/AGENTS.md (8 KiB remaining) and no root AGENTS.md.
    const normal_out = (try sub_normal.drain(a, &tracker)).?;
    try std.testing.expect(std.mem.find(u8, normal_out, "was truncated by the automatic instruction budget.") != null);
    try std.testing.expect(std.mem.find(u8, normal_out, "repo/AGENTS.md:") == null);
    try std.testing.expect((try sub_normal.drain(a, &tracker)) == null);

    // Bare subagent receives full 10 KiB sub/AGENTS.md (no truncation) and still skips root AGENTS.md.
    const bare_out = (try sub_bare.drain(a, &tracker)).?;
    try std.testing.expect(std.mem.find(u8, bare_out, "was truncated by the automatic instruction budget.") == null);
    try std.testing.expect(std.mem.find(u8, bare_out, big_sub) != null);
    try std.testing.expect(std.mem.find(u8, bare_out, "repo/AGENTS.md:") == null);
    try std.testing.expect((try sub_bare.drain(a, &tracker)) == null);

    // Main session also receives sub/AGENTS.md once via shared discovery.
    const main_out = (try tracker.drain(a)).?;
    try std.testing.expect(std.mem.find(u8, main_out, "sub/AGENTS.md:") != null);
    try std.testing.expect((try tracker.drain(a)) == null);

    // Simulated resumed subagent in a fresh process (where tracker.loaded does not have other/AGENTS.md):
    // Cursor.restoreFromEntries dedupes it and retains it for post-compact reconciliation.
    var fresh: Tracker = .init(std.testing.allocator, std.testing.io, .{ .user_root = user_root });
    defer fresh.deinit();
    try fresh.replaceStartup(startup.loaded_paths, startup.rule_bytes_used, startup.agents_md_bytes_used);

    var resumed = fresh.cursor(null, false);
    defer resumed.deinit();
    const other_agents = try e.pathOf("repo/other/AGENTS.md");
    const mem_block = try std.fmt.allocPrint(a, "<system-reminder>\nMemory: {s}:\n\nOTHER-88\n</system-reminder>", .{other_agents});
    const prev_entries = [_]c.Entry{.{
        .uuid = "11111111-2222-4333-8444-555555555561".*,
        .parent = null,
        .timestamp_ms = 1,
        .message = .{ .role = .user, .blocks = &.{.{ .text = .{ .text = mem_block } }} },
        .meta = .{ .synthetic = true },
    }};
    try resumed.restoreFromEntries(&fresh, &prev_entries);
    try fresh.noteAccessFor(null, try e.pathOf("repo/other/file.txt"), &roots);
    // Already delivered in sidechain history -> not repeated.
    try std.testing.expect((try resumed.drain(a, &fresh)) == null);
    // Summarized away by compaction -> re-emitted.
    const summary_only = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = .{ .text = "Summary" } }} }};
    const reemitted = (try resumed.reconcileAfterCompact(a, &fresh, &summary_only)).?;
    try std.testing.expect(std.mem.find(u8, reemitted, "OTHER-88") != null);
}

test "jit_instructions: subagent Cursor enforces symlink escape and Read deny rules" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("outside/secret.md", "SECRET-OUTSIDE\n");
    try e.write("repo/.git/HEAD", "");
    try e.write("repo/denied/AGENTS.md", "DENIED-BODY\n");
    try e.write("repo/denied/file.txt", "1\n");
    try e.write("repo/esc/file.txt", "1\n");
    try e.write("repo/imp/AGENTS.md", "IMP-PARENT\n@./link.md\n");
    try e.write("repo/imp/file.txt", "1\n");
    try Io.Dir.cwd().symLink(std.testing.io, try e.pathOf("outside/secret.md"), try e.pathOf("repo/esc/AGENTS.md"), .{});
    try Io.Dir.cwd().symLink(std.testing.io, try e.pathOf("outside/secret.md"), try e.pathOf("repo/imp/link.md"), .{});

    const repo = try e.pathOf("repo");
    const user_root = try e.pathOf("home/.qoder");
    const roots = [_][]const u8{repo};

    const rt_t: c.Runtime.Testing = try .init();
    defer rt_t.deinit();
    const view: c.ToolView = .{};
    const main_scope = try @import("../runtime/Scope.zig").create(rt_t.rt, .{ .session_id = "s", .cwd = repo, .tools = &view });
    defer main_scope.release();
    const sub_scope = try @import("../runtime/Scope.zig").create(rt_t.rt, .{ .session_id = "s", .cwd = repo, .tools = &view, .parent = main_scope, .agent_id = "a1" });
    defer sub_scope.release();

    const engine = try Engine.init(rt_t.rt, .{
        .settings = .{ .merged = json.emptyObject(), .layers = .initFill(json.emptyObject()), .warnings = &.{} },
        .home = e.root,
        .data = .{ .root = e.root, .project = e.root },
        .config_dir_name = ".qoder",
    });
    defer engine.deinit();
    try engine.applyUpdates(&.{.{ .add_rules = .{
        .rules = &.{"Read(/denied/AGENTS.md)"},
        .behavior = .deny,
        .destination = .session,
    } }});

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{
        .user_root = user_root,
        .engine = engine,
        .scope = main_scope,
    });
    defer tracker.deinit();
    var sub_cur = tracker.cursor(sub_scope, false);
    defer sub_cur.deinit();

    // Symlink escape on AGENTS.md is skipped; symlinked @import is skipped while parent loads.
    try tracker.noteAccessFor(sub_scope, try e.pathOf("repo/esc/file.txt"), &roots);
    try tracker.noteAccessFor(sub_scope, try e.pathOf("repo/imp/file.txt"), &roots);
    // Read-denied AGENTS.md is skipped and not permanently marked delivered.
    try tracker.noteAccessFor(sub_scope, try e.pathOf("repo/denied/file.txt"), &roots);

    const out = (try sub_cur.drain(a, &tracker)).?;
    try std.testing.expect(std.mem.find(u8, out, "IMP-PARENT") != null);
    try std.testing.expect(std.mem.find(u8, out, "SECRET-OUTSIDE") == null);
    try std.testing.expect(std.mem.find(u8, out, "DENIED-BODY") == null);

    // If the Read deny rule is removed later, the denied file can now be discovered and delivered.
    try engine.applyUpdates(&.{.{ .remove_rules = .{
        .rules = &.{"Read(/denied/AGENTS.md)"},
        .behavior = .deny,
        .destination = .session,
    } }});
    try tracker.noteAccessFor(sub_scope, try e.pathOf("repo/denied/file.txt"), &roots);
    const after_allow = (try sub_cur.drain(a, &tracker)).?;
    try std.testing.expect(std.mem.find(u8, after_allow, "DENIED-BODY") != null);
}

test "jit_instructions: isolates foreign worktree AGENTS.md, preserves EnterWorktree mapped paths, and checks project_root ceiling" {
    var e: TestEnv = try .init();
    defer e.deinit();
    const a = e.arena.allocator();

    try e.write("repo/.git/HEAD", "");
    try e.write("repo/.qoder/rules/mid-session-always.md", "PRIMARY-ALWAYS\n");
    try e.write("repo/sub/AGENTS.md", "MAIN-SUB-99\n");
    try e.write("repo/sub/file.txt", "1\n");
    try e.write("repo/.qoder/worktrees/wt1/.git", "gitdir: ../../../.git/worktrees/wt1\n");
    try e.write("repo/.qoder/worktrees/wt1/sub/AGENTS.md", "WT1-ONLY\n");
    try e.write("repo/.qoder/worktrees/wt1/sub/file.txt", "1\n");
    try e.write("repo/.qoder/worktrees/wt2/.git", "gitdir: ../../../.git/worktrees/wt2\n");

    const repo = try e.pathOf("repo");
    const wt1 = try e.pathOf("repo/.qoder/worktrees/wt1");
    const wt2 = try e.pathOf("repo/.qoder/worktrees/wt2");
    const user_root = try e.pathOf("home/.qoder");

    const rt_t: c.Runtime.Testing = try .init();
    defer rt_t.deinit();
    const view: c.ToolView = .{};
    const main_scope = try @import("../runtime/Scope.zig").create(rt_t.rt, .{ .session_id = "s", .cwd = repo, .tools = &view });
    defer main_scope.release();
    const wt1_scope = try @import("../runtime/Scope.zig").create(rt_t.rt, .{
        .session_id = "s",
        .cwd = wt1,
        .tools = &view,
        .parent = main_scope,
        .agent_id = "a-wt1",
        .workspace = .{
            .root = wt1,
            .project_root = repo,
            .write_roots = &.{wt1},
            .read_roots = &.{ wt1, repo },
            .sealed = &.{repo},
            .clean_git_env = true,
        },
    });
    defer wt1_scope.release();
    const wt2_scope = try @import("../runtime/Scope.zig").create(rt_t.rt, .{
        .session_id = "s",
        .cwd = wt2,
        .tools = &view,
        .parent = main_scope,
        .agent_id = "a-wt2",
        .workspace = .{
            .root = wt2,
            .project_root = repo,
            .write_roots = &.{wt2},
            .read_roots = &.{ wt2, repo },
            .sealed = &.{repo},
            .clean_git_env = true,
        },
    });
    defer wt2_scope.release();

    var tracker: Tracker = .init(std.testing.allocator, std.testing.io, .{
        .user_root = user_root,
        .scope = main_scope,
    });
    defer tracker.deinit();
    var cur_wt1 = tracker.cursor(wt1_scope, false);
    defer cur_wt1.deinit();
    var cur_wt2 = tracker.cursor(wt2_scope, false);
    defer cur_wt2.deinit();

    // 1. wt1 reads inside wt1 -> WT1-ONLY delivered to wt1, NOT leaked to main or wt2.
    try tracker.noteAccessFor(wt1_scope, try e.pathOf("repo/.qoder/worktrees/wt1/sub/file.txt"), &.{ wt1, repo });
    const wt1_out = (try cur_wt1.drain(a, &tracker)).?;
    try std.testing.expect(std.mem.find(u8, wt1_out, "WT1-ONLY") != null);
    try std.testing.expect((try tracker.drain(a)) == null);
    try std.testing.expect((try cur_wt2.drain(a, &tracker)) == null);

    // 2. wt1 reads inside parent repo -> primary repo is NOT misclassified as an added dir
    //    (so always_on rule in primary repo is not loaded on demand), while repo/sub/AGENTS.md is loaded.
    try tracker.noteAccessFor(wt1_scope, try e.pathOf("repo/sub/file.txt"), &.{ wt1, repo });
    const wt1_parent = (try cur_wt1.drain(a, &tracker)).?;
    try std.testing.expect(std.mem.find(u8, wt1_parent, "MAIN-SUB-99") != null);
    try std.testing.expect(std.mem.find(u8, wt1_parent, "PRIMARY-ALWAYS") == null);

    // 3. Main-session EnterWorktree scope (read_roots = [wt1], project_root = repo, clean_git_env = true)
    //    still receives mapped repo/sub/AGENTS.md.
    const enter_wt_scope = try @import("../runtime/Scope.zig").create(rt_t.rt, .{
        .session_id = "s",
        .cwd = wt1,
        .tools = &view,
        .workspace = .{
            .root = wt1,
            .project_root = repo,
            .write_roots = &.{wt1},
            .read_roots = &.{wt1},
            .clean_git_env = true,
        },
    });
    defer enter_wt_scope.release();
    var cur_enter = tracker.cursor(enter_wt_scope, false);
    defer cur_enter.deinit();
    const enter_out = (try cur_enter.drain(a, &tracker)).?;
    try std.testing.expect(std.mem.find(u8, enter_out, "MAIN-SUB-99") != null);
}
