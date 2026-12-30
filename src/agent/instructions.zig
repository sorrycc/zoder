//! AGENTS.md and `.qoder/rules` files: discovery, frontmatter parsing,
//! `@path` imports, comment stripping and size budgets. Follows QC
//! `utils/memoryDiscovery.ts`, `memoryImportProcessor.ts`,
//! `utils/projectInstructionBudget.ts` and `context/memoryContextManager.ts`.
//! Blocking; run it in a job.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../model/types.zig");
const json = @import("../base/json.zig");
const glob = @import("../base/glob.zig");
const util = @import("../base/util.zig");
const permission_paths = @import("../permission/paths.zig");
const skills_fm = @import("../skills/frontmatter.zig");
const language_mod = @import("language.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = std.fs.path;

pub const file_name = "AGENTS.md";
pub const local_file_name = "AGENTS.local.md";
pub const rules_dir_name = "rules";
const max_import_depth = 5;
pub const project_file_budget = 24 * 1024;
pub const project_total_budget = 32 * 1024;
pub const rule_file_budget = 8 * 1024;
pub const rule_total_budget = 16 * 1024;
/// Larger files are not instructions.
pub const max_file_bytes = 4 << 20;
const max_brace_expansions = 256;

const header = "Codebase and user instructions are shown below. Be sure to adhere to these instructions. IMPORTANT: These instructions OVERRIDE any default behavior and you MUST follow them exactly as written.";
const startup_instructions_prefix = "<system-reminder>\n" ++ header;
const model_decision_prefix =
    "<system-reminder>\nAs you answer the user's questions, you can use the following context:\n# modelDecisionRules\n";
const environment_prefix = "<system-reminder>\n# Environment\n";

/// Whether a user message describes the environment. In sessions of QC none
/// does: it keeps that beside the messages.
pub fn describesEnvironment(m: types.Message) bool {
    if (m.role != .user) return false;
    for (m.blocks) |b| if (b == .text and std.mem.startsWith(u8, b.text.text, environment_prefix)) return true;
    return false;
}

/// Ephemeral startup instruction blocks projected onto the leading user
/// message of outbound model requests (never persisted to new transcripts).
pub const StartupBlocks = struct {
    instructions: ?[]const u8 = null,
    model_decision_rules: ?[]const u8 = null,
};

pub fn isStartupInstructionsBlock(text: []const u8) bool {
    return std.mem.startsWith(u8, text, startup_instructions_prefix);
}

pub fn isModelDecisionRulesBlock(text: []const u8) bool {
    return std.mem.startsWith(u8, text, model_decision_prefix);
}

fn isLegacyStartupBlock(text: []const u8) bool {
    return isStartupInstructionsBlock(text) or isModelDecisionRulesBlock(text);
}

fn isPrePrefixAfterEnvironment(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "<system-reminder>\nYou are powered by the model ") or
        std.mem.startsWith(u8, text, "<system-reminder>\nAvailable agent types for the Agent tool:\n") or
        std.mem.startsWith(u8, text, "<system-reminder>\nNew agent types available:") or
        std.mem.startsWith(u8, text, "<system-reminder>\nAgent types no longer available:") or
        std.mem.startsWith(u8, text, "<system-reminder>\nThe following skills are available for use with the Skill tool") or
        std.mem.startsWith(u8, text, "<system-reminder>\nThe following skills are no longer available for use with the Skill tool.") or
        std.mem.startsWith(u8, text, "<system-reminder>\n# MCP Server Instructions\n") or
        std.mem.startsWith(u8, text, "<system-reminder>\nThe following MCP servers have disconnected.") or
        std.mem.startsWith(u8, text, "<system-reminder>\nMCP lazy-loading is active.") or
        std.mem.startsWith(u8, text, "<system-reminder>\nMCP tool catalog update.");
}

/// Projects `startup` onto `messages[0]` at the stability-ordered slot used by
/// QC (`reorderLeadingSegmentForAPI`), stripping any legacy embedded startup
/// instruction blocks from older transcripts without mutating `messages`.
pub fn projectMessages(a: Allocator, messages: []const types.Message, startup: StartupBlocks) Allocator.Error![]const types.Message {
    if (messages.len == 0 or messages[0].role != .user) return messages;
    const blocks = messages[0].blocks;

    // Locate `# Environment` within the leading `<system-reminder>` prefix.
    var env_idx: ?usize = null;
    for (blocks, 0..) |b, idx| {
        if (b != .text) break;
        const t = b.text.text;
        if (!std.mem.startsWith(u8, t, "<system-reminder>")) break;
        if (std.mem.startsWith(u8, t, environment_prefix)) {
            env_idx = idx;
            break;
        }
        if (std.mem.startsWith(u8, t, "<system-reminder>\nToday's date is ") or
            std.mem.startsWith(u8, t, "<system-reminder>\nAs you answer the user's questions, you can use the following context:\n# gitStatus\n") or
            std.mem.startsWith(u8, t, "<system-reminder>\nMemory: ") or
            std.mem.startsWith(u8, t, "<system-reminder>\n[tool_use: ") or
            std.mem.startsWith(u8, t, "<system-reminder>\nWhile bypass permissions mode is active:\n"))
        {
            break;
        }
    }

    var out_blocks: std.ArrayList(types.Block) = .empty;
    var hoisted_hooks: std.ArrayList(types.Block) = .empty;
    var hoisted_lang: std.ArrayList(types.Block) = .empty;
    var stripped = false;
    var i: usize = 0;

    if (env_idx) |e_idx| {
        // Hoist any complete SessionStart hook reminders that landed after the summary
        // in the leading pre-assistant user message back to tier 0 (before `# Environment`),
        // matching QC `LEADING_PRE_PREFIX_TIERS` in `reorderLeadingSegmentForAPI`.
        // Never hoist the final trailing block if it is the human prompt itself.
        const hoist_end = if (blocks.len > e_idx + 1) blocks.len - 1 else blocks.len;
        var k: usize = e_idx + 1;
        while (k < hoist_end) : (k += 1) {
            if (blocks[k] == .text and isLeadingHookBlock(blocks[k].text.text)) {
                var text = blocks[k].text.text;
                while (std.mem.endsWith(u8, text, "\n\n")) text = text[0 .. text.len - 1];
                try hoisted_hooks.append(a, .{ .text = .{ .text = text } });
                stripped = true;
            }
        }
        // Preserve existing tier-0 blocks before `# Environment`, then append newly hoisted ones.
        try out_blocks.appendSlice(a, blocks[0..e_idx]);
        try out_blocks.appendSlice(a, hoisted_hooks.items);
        try out_blocks.append(a, blocks[e_idx]);
        i = e_idx + 1;
        while (i < blocks.len and blocks[i] == .text and isPrePrefixAfterEnvironment(blocks[i].text.text)) : (i += 1) {
            try out_blocks.append(a, blocks[i]);
        }
        while (i < blocks.len and blocks[i] == .text and isLegacyStartupBlock(blocks[i].text.text)) : (i += 1) {
            stripped = true;
        }
    } else {
        while (i + 1 < blocks.len and blocks[i] == .text and isLegacyStartupBlock(blocks[i].text.text)) : (i += 1) {
            stripped = true;
        }
    }

    // Locate a compact summary block in `blocks[i..]` so any post-compact
    // language reminder blocks that landed after it (including as the trailing
    // block) can be hoisted ahead of the summary, matching QC
    // `reorderLeadingSegmentForAPI`.
    const summary_idx: ?usize = blk: {
        for (blocks[i..], i..) |b, idx| {
            if (b == .text and isCompactSummaryBlock(b.text.text)) break :blk idx;
        }
        break :blk null;
    };
    if (summary_idx) |s_idx| {
        var k: usize = s_idx + 1;
        while (k < blocks.len) : (k += 1) {
            if (blocks[k] == .text and language_mod.isReminderBlock(blocks[k].text.text)) {
                var text = blocks[k].text.text;
                while (std.mem.endsWith(u8, text, "\n\n")) text = text[0 .. text.len - 1];
                try hoisted_lang.append(a, .{ .text = .{ .text = text } });
                stripped = true;
            }
        }
    }

    const adding = startup.instructions != null or startup.model_decision_rules != null;
    if (!stripped and !adding) return messages;

    if (startup.instructions) |text| try out_blocks.append(a, .{ .text = .{ .text = text } });
    if (startup.model_decision_rules) |text| try out_blocks.append(a, .{ .text = .{ .text = text } });
    const skip_limit = if (env_idx != null and blocks.len > 0) blocks.len - 1 else blocks.len;
    for (blocks[i..], i..) |b, idx| {
        if (hoisted_hooks.items.len > 0 and idx < skip_limit and b == .text and isLeadingHookBlock(b.text.text)) continue;
        if (hoisted_lang.items.len > 0) {
            if (summary_idx.? == idx) try out_blocks.appendSlice(a, hoisted_lang.items);
            if (idx > summary_idx.? and b == .text and language_mod.isReminderBlock(b.text.text)) continue;
        }
        try out_blocks.append(a, b);
    }

    const out = try a.dupe(types.Message, messages);
    out[0].blocks = out_blocks.items;
    return out;
}

fn isCompactSummaryBlock(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "This session is being continued from a previous conversation that ran out of context.");
}

fn isLeadingHookBlock(text: []const u8) bool {
    if (!std.mem.startsWith(u8, text, "<system-reminder>\nSessionStart")) return false;
    const trimmed = std.mem.trimEnd(u8, text, "\r\n");
    return std.mem.endsWith(u8, trimmed, "</system-reminder>");
}

const Tier = enum {
    user,
    project,
    local,

    fn label(t: Tier) []const u8 {
        return switch (t) {
            .user => "user's private global instructions for all projects",
            .project => "project instructions, checked into the codebase",
            .local => "user's private project instructions, not checked into the codebase",
        };
    }

    fn memoryType(t: Tier) []const u8 {
        return switch (t) {
            .user => "User",
            .project => "Project",
            .local => "Local",
        };
    }
};

pub const LoadedFile = struct {
    path: []const u8,
    memory_type: []const u8,
    /// Set for files loaded via `@import`.
    parent_file_path: ?[]const u8 = null,
    /// Frontmatter `paths`/`glob`/`globs` when present (`load_reason = "path_glob_match"`).
    globs: []const []const u8 = &.{},
};

const File = struct { path: []const u8, tier: Tier, is_rule: bool = false, body: []const u8 };

pub const RuleTrigger = enum { always_on, manual, glob, model_decision };

pub const RuleMeta = struct {
    trigger: RuleTrigger = .always_on,
    globs: []const []const u8 = &.{},
    description: []const u8 = "",
};

const ModelDecisionEntry = struct { path: []const u8, description: []const u8 };

pub const Options = struct {
    user_root: []const u8,
    /// Absolute.
    cwd: []const u8,
    /// Additional workspace directories (`--add-dir`, `permissions.additionalDirectories`).
    add_dirs: []const []const u8 = &.{},
    /// Glob patterns or absolute paths of project/local AGENTS.md / rule files to exclude.
    agents_md_excludes: []const []const u8 = &.{},
    /// Name of the project configuration directory (usually `.qoder`).
    config_dir_name: []const u8 = ".qoder",
    user: bool = true,
    project: bool = true,
    /// Receives one line per skipped file or import.
    warnings: *std.ArrayList([]const u8),
};

/// Expands `agentsMdExcludes` patterns by normalizing path separators, dropping
/// empty entries, and adding symlink-resolved variants for absolute prefixes.
/// Follows QC `resolveExcludePatterns` in `utils/memoryDiscovery.ts`.
pub fn resolveExcludePatterns(arena: Allocator, io: Io, patterns: []const []const u8) Allocator.Error![]const []const u8 {
    var expanded: std.ArrayList([]const u8) = .empty;
    for (patterns) |raw| {
        if (raw.len == 0) continue;
        const normalized = if (std.mem.findScalar(u8, raw, '\\') != null) blk: {
            const copy = try arena.dupe(u8, raw);
            for (copy) |*ch| if (ch.* == '\\') {
                ch.* = '/';
            };
            break :blk copy;
        } else raw;
        try expanded.append(arena, normalized);
    }

    const base_len = expanded.items.len;
    for (expanded.items[0..base_len]) |normalized| {
        if (!std.mem.startsWith(u8, normalized, "/")) continue;
        const glob_start = std.mem.findAny(u8, normalized, "*?{[");
        const static_prefix = if (glob_start) |idx| normalized[0..idx] else normalized;

        // Try resolving the deepest static directory (handling `/link/**/AGENTS.md`),
        // falling back to `dirname(static_prefix)` as in QC `resolveExcludePatterns`.
        const candidates = [2]?[]const u8{
            if (glob_start != null and static_prefix.len > 1 and static_prefix[static_prefix.len - 1] == '/')
                static_prefix[0 .. static_prefix.len - 1]
            else
                null,
            path.dirname(static_prefix),
        };
        for (candidates) |maybe_dir| {
            const dir_to_resolve = maybe_dir orelse continue;
            if (dir_to_resolve.len == 0 or dir_to_resolve.len > normalized.len) continue;
            const resolved_raw = Io.Dir.cwd().realPathFileAlloc(io, dir_to_resolve, arena) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            for (resolved_raw) |*ch| if (ch.* == '\\') {
                ch.* = '/';
            };
            if (!std.mem.eql(u8, resolved_raw, dir_to_resolve)) {
                const suffix = normalized[dir_to_resolve.len..];
                const prefix = if (suffix.len > 0 and suffix[0] == '/' and std.mem.eql(u8, resolved_raw, "/")) "" else resolved_raw;
                const resolved_pattern = try std.mem.concat(arena, u8, &.{ prefix, suffix });
                const dup = for (expanded.items) |existing| {
                    if (std.mem.eql(u8, existing, resolved_pattern)) break true;
                } else false;
                if (!dup) try expanded.append(arena, resolved_pattern);
            }
            break;
        }
    }

    return expanded.items;
}

/// Checks whether `file_path` matches any pattern returned by
/// `resolveExcludePatterns`. Follows QC `isAgentsMdExcluded`.
pub fn isAgentsMdExcluded(file_path: []const u8, expanded_patterns: []const []const u8) bool {
    if (expanded_patterns.len == 0) return false;
    var stack_buf: [4096]u8 = undefined;
    const normalized = if (std.mem.findScalar(u8, file_path, '\\') == null)
        file_path
    else if (file_path.len <= stack_buf.len) blk: {
        for (file_path, 0..) |ch, i| stack_buf[i] = if (ch == '\\') '/' else ch;
        break :blk stack_buf[0..file_path.len];
    } else file_path;
    const nocase = builtin.os.tag.isDarwin() or builtin.os.tag == .windows;
    for (expanded_patterns) |pattern| {
        if (pattern.len == 0) continue;
        if (glob.matchOpts(pattern, normalized, .{ .case_insensitive = nocase, .braces = true })) return true;
    }
    return false;
}

pub const Collected = struct {
    /// Rendered `<system-reminder>` block for AGENTS.md and startup rules.
    instructions: ?[]const u8 = null,
    /// Rendered `<system-reminder>` background block for `model_decision` rules.
    model_decision_rules: ?[]const u8 = null,
    /// Canonical paths of all files loaded at startup (including `@import` children).
    loaded_paths: []const []const u8 = &.{},
    /// Structured metadata for each loaded file and `@import` (for `InstructionsLoaded` hooks).
    loaded_files: []const LoadedFile = &.{},
    /// Bytes consumed from the shared `project_total_budget` at startup.
    agents_md_bytes_used: usize = 0,
    /// Bytes consumed from the shared `rule_total_budget` at startup.
    rule_bytes_used: usize = 0,
};

/// The rendered context block, or null when there are no instructions.
pub fn collect(arena: Allocator, io: Io, o: Options) Allocator.Error!?[]const u8 {
    return (try collectDetailed(arena, io, o)).instructions;
}

/// Collects startup instructions, `model_decision` rule index, loaded paths
/// and startup rule budget consumption.
pub fn collectDetailed(arena: Allocator, io: Io, o: Options) Allocator.Error!Collected {
    var files: std.ArrayList(File) = .empty;
    var loaded_files: std.ArrayList(LoadedFile) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var model_decisions: std.ArrayList(ModelDecisionEntry) = .empty;
    var loader: Loader = .{ .arena = arena, .io = io, .warnings = o.warnings, .seen = &seen, .loaded_files = &loaded_files, .user_root = o.user_root };

    if (o.user) {
        try loader.add(&files, try path.join(arena, &.{ o.user_root, file_name }), .user, false);
        const user_rules_dir = try path.join(arena, &.{ o.user_root, rules_dir_name });
        for (try collectRuleFiles(arena, io, user_rules_dir, o.warnings)) |rule_file| {
            const meta = try readRuleMeta(arena, io, rule_file, o.warnings) orelse continue;
            switch (meta.trigger) {
                .always_on => try loader.add(&files, rule_file, .user, true),
                .model_decision => if (meta.description.len > 0) try model_decisions.append(arena, .{ .path = rule_file, .description = meta.description }),
                .manual, .glob => {},
            }
        }
    }

    if (o.project) {
        const expanded_excludes = if (o.agents_md_excludes.len > 0)
            try resolveExcludePatterns(arena, io, o.agents_md_excludes)
        else
            &.{};

        var workspace_dirs: std.ArrayList([]const u8) = .empty;
        try workspace_dirs.append(arena, o.cwd);
        const cwd_real = Io.Dir.cwd().realPathFileAlloc(io, o.cwd, arena) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => o.cwd,
        };
        for (o.add_dirs) |raw_dir| {
            if (raw_dir.len == 0 or !path.isAbsolute(raw_dir)) continue;
            const real = Io.Dir.cwd().realPathFileAlloc(io, raw_dir, arena) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const st = Io.Dir.cwd().statFile(io, real, .{}) catch continue;
            if (st.kind != .directory) continue;
            if (permission_paths.same(real, o.cwd) or permission_paths.same(real, cwd_real)) continue;
            const dup = for (workspace_dirs.items) |existing| {
                if (permission_paths.same(real, existing)) break true;
            } else false;
            if (!dup) try workspace_dirs.append(arena, real);
        }

        const Candidate = struct { file: []const u8, is_rule: bool };
        var project_candidates: std.ArrayList(Candidate) = .empty;
        var local_candidates: std.ArrayList([]const u8) = .empty;
        var allowed_roots: std.ArrayList([]const u8) = .empty;

        for (workspace_dirs.items, 0..) |ws_dir, ws_idx| {
            const top = try gitRootBefore(arena, io, ws_dir, o.user_root) orelse ws_dir;

            var dirs: std.ArrayList([]const u8) = .empty;
            var dir: []const u8 = ws_dir;
            var reached_top = false;
            while (!permission_paths.same(dir, o.user_root)) {
                try dirs.append(arena, dir);
                if (permission_paths.same(dir, top)) {
                    reached_top = true;
                    break;
                }
                const parent = path.dirname(dir) orelse break;
                if (permission_paths.same(parent, dir)) break;
                dir = parent;
            }
            // From the repository root down to the workspace directory.
            std.mem.reverse([]const u8, dirs.items);
            if (dirs.items.len > 0) {
                try appendAllowedRoot(arena, io, &allowed_roots, ws_dir);
                try appendAllowedRoot(arena, io, &allowed_roots, dirs.items[0]);
            }

            for (dirs.items) |d| {
                const candidate = try path.join(arena, &.{ d, file_name });
                if (util.exists(io, candidate) and !isAgentsMdExcluded(candidate, expanded_excludes)) {
                    const dup = for (project_candidates.items) |c| {
                        if (permission_paths.same(c.file, candidate)) break true;
                    } else false;
                    if (!dup) try project_candidates.append(arena, .{ .file = candidate, .is_rule = false });
                }
                const local_cand = try path.join(arena, &.{ d, local_file_name });
                if (util.exists(io, local_cand) and !isAgentsMdExcluded(local_cand, expanded_excludes)) {
                    const dup = for (local_candidates.items) |c| {
                        if (permission_paths.same(c, local_cand)) break true;
                    } else false;
                    if (!dup) try local_candidates.append(arena, local_cand);
                }
            }

            // With default settings, QC loads startup `.qoder/rules` only from `cwd`'s root.
            if (ws_idx == 0 and reached_top) {
                const proj_rules_dir = try path.join(arena, &.{ top, o.config_dir_name, rules_dir_name });
                for (try collectRuleFiles(arena, io, proj_rules_dir, o.warnings)) |rule_file| {
                    if (isAgentsMdExcluded(rule_file, expanded_excludes)) continue;
                    const meta = try readRuleMeta(arena, io, rule_file, o.warnings) orelse continue;
                    switch (meta.trigger) {
                        .always_on => try project_candidates.append(arena, .{ .file = rule_file, .is_rule = true }),
                        .model_decision => if (meta.description.len > 0) try model_decisions.append(arena, .{ .path = rule_file, .description = meta.description }),
                        .manual, .glob => {},
                    }
                }
            }
        }

        loader.allowed_roots = allowed_roots.items;

        // QC sorts all project paths lexicographically so `<root>/.qoder/rules/...` precedes `<root>/AGENTS.md`.
        std.mem.sort(Candidate, project_candidates.items, {}, struct {
            fn lt(_: void, x: Candidate, y: Candidate) bool {
                return std.mem.lessThan(u8, x.file, y.file);
            }
        }.lt);
        for (project_candidates.items) |cand| try loader.add(&files, cand.file, .project, cand.is_rule);

        std.mem.sort([]const u8, local_candidates.items, {}, lessStr);
        for (local_candidates.items) |cand| try loader.add(&files, cand, .local, false);
    }

    const budget = try applyBudget(arena, files.items);

    var loaded: std.ArrayList([]const u8) = .empty;
    var it = seen.keyIterator();
    while (it.next()) |k| try loaded.append(arena, k.*);

    return .{
        .instructions = try renderInstructions(arena, files.items, budget),
        .model_decision_rules = try renderModelDecisionBlock(arena, model_decisions.items),
        .loaded_paths = loaded.items,
        .loaded_files = loaded_files.items,
        .agents_md_bytes_used = budget.agents_md_bytes_used,
        .rule_bytes_used = budget.rule_bytes_used,
    };
}

fn renderInstructions(arena: Allocator, files: []const File, budget: BudgetResult) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "<system-reminder>\n" ++ header);
    var any = false;
    var hinted_user = budget.omitted_user.len == 0;
    var hinted_project = budget.omitted_project.len == 0;
    for (files) |f| {
        if (!hinted_user and f.tier != .user) {
            hinted_user = true;
            try hintOmitted(arena, &out, budget.omitted_user);
        }
        if (!hinted_project and f.tier == .local) {
            hinted_project = true;
            try hintOmitted(arena, &out, budget.omitted_project);
        }
        const body = util.trimSpace(f.body);
        if (body.len == 0) continue;
        any = true;
        try out.print(arena, "\n\nContents of {s} ({s}):\n\n{s}", .{ f.path, f.tier.label(), body });
    }
    if (!hinted_user) try hintOmitted(arena, &out, budget.omitted_user);
    if (!hinted_project) try hintOmitted(arena, &out, budget.omitted_project);
    if (!any and budget.omitted_user.len == 0 and budget.omitted_project.len == 0) return null;
    try out.appendSlice(arena, "\n</system-reminder>\n");
    return out.items;
}

fn renderModelDecisionBlock(arena: Allocator, entries: []const ModelDecisionEntry) Allocator.Error!?[]const u8 {
    if (entries.len == 0) return null;
    var dedup: std.ArrayList(ModelDecisionEntry) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (entries) |e| {
        if ((try seen.getOrPut(arena, e.path)).found_existing) continue;
        try dedup.append(arena, e);
    }
    std.mem.sort(ModelDecisionEntry, dedup.items, {}, struct {
        fn lt(_: void, x: ModelDecisionEntry, y: ModelDecisionEntry) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena,
        \\<system-reminder>
        \\As you answer the user's questions, you can use the following context:
        \\# modelDecisionRules
        \\The following rule files are available but not loaded automatically.
        \\When a description matches the task, read the listed file before following its instructions.
    );
    for (dedup.items) |e| try out.print(arena, "\n- {s}: {s}", .{ e.path, e.description });
    try out.appendSlice(arena,
        \\
        \\
        \\IMPORTANT: this context may or may not be relevant to your tasks. You should not respond to this context unless it is highly relevant to your task.
        \\</system-reminder>
        \\
        \\
    );
    return out.items;
}

/// The closest ancestor of `dir`, itself included, that has a `.git` entry.
pub fn gitRoot(arena: Allocator, io: Io, dir: []const u8) Allocator.Error!?[]const u8 {
    return gitRootBefore(arena, io, dir, "");
}

/// Like `gitRoot`, but stops and returns null before crossing `stop_before`
/// (typically `user_root`).
pub fn gitRootBefore(arena: Allocator, io: Io, dir: []const u8, stop_before: []const u8) Allocator.Error!?[]const u8 {
    var d: []const u8 = dir;
    while (true) {
        if (stop_before.len > 0 and permission_paths.same(d, stop_before)) return null;
        if (util.exists(io, try path.join(arena, &.{ d, ".git" }))) return d;
        const parent = path.dirname(d) orelse return null;
        if (permission_paths.same(parent, d)) return null;
        d = parent;
    }
}

/// Whether `root`, from `gitRoot`, is a linked worktree. Submodules have a file
/// as `.git`, too, but nothing in common with another checkout.
pub fn isWorktree(arena: Allocator, io: Io, root: []const u8) Allocator.Error!bool {
    const text = util.readFile(arena, io, try path.join(arena, &.{ root, ".git" }), 4096) orelse return false;
    const target = util.trimSpace(text);
    if (!std.mem.startsWith(u8, target, "gitdir:")) return false;
    return util.exists(io, try path.resolve(arena, &.{ root, util.trimSpace(target[7..]), "commondir" }));
}

/// The branch checked out in the repository around `dir`, without starting
/// git. "HEAD" when there is none.
pub fn gitBranch(arena: Allocator, io: Io, dir: []const u8) Allocator.Error![]const u8 {
    const root = try gitRoot(arena, io, dir) orelse return "HEAD";
    var git_dir: []const u8 = try path.join(arena, &.{ root, ".git" });
    // In a linked worktree `.git` is a file.
    if (util.readFile(arena, io, git_dir, 4096)) |text| {
        const target = util.trimSpace(text);
        if (!std.mem.startsWith(u8, target, "gitdir:")) return "HEAD";
        git_dir = try path.resolve(arena, &.{ root, util.trimSpace(target[7..]) });
    }
    const head = util.readFile(arena, io, try path.join(arena, &.{ git_dir, "HEAD" }), 4096) orelse return "HEAD";
    const prefix = "ref: refs/heads/";
    const line = util.trimSpace(head);
    return if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else "HEAD";
}

// ---- rule discovery, frontmatter and glob matching --------------------------

fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// Recursively collects `.md` and `.mdc` files under `rules_dir`, following
/// symlinked files and directories with cycle detection. Sorted by path.
pub fn collectRuleFiles(
    a: Allocator,
    io: Io,
    rules_dir: []const u8,
    warnings: ?*std.ArrayList([]const u8),
) Allocator.Error![]const []const u8 {
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList([]const u8) = .empty;
    try walkRuleDir(a, io, rules_dir, &visited, &out, warnings);
    std.mem.sort([]const u8, out.items, {}, lessStr);
    return out.items;
}

fn walkRuleDir(
    a: Allocator,
    io: Io,
    dir_path: []const u8,
    visited: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayList([]const u8),
    warnings: ?*std.ArrayList([]const u8),
) Allocator.Error!void {
    const real = Io.Dir.cwd().realPathFileAlloc(io, dir_path, a) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => return,
        else => {
            try warnOpt(a, warnings, "Skipping rules path {s}: {s}", .{ dir_path, @errorName(e) });
            return;
        },
    };
    if ((try visited.getOrPut(a, real)).found_existing) return;

    const st = Io.Dir.cwd().statFile(io, real, .{}) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return,
        else => {
            try warnOpt(a, warnings, "Skipping rules path {s}: {s}", .{ dir_path, @errorName(e) });
            return;
        },
    };
    if (st.kind == .file) {
        if (isRuleExtension(dir_path)) try out.append(a, dir_path);
        return;
    }
    if (st.kind != .directory) return;

    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return,
        else => {
            try warnOpt(a, warnings, "Skipping rules directory {s}: {s}", .{ dir_path, @errorName(e) });
            return;
        },
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        const entry_path = try path.join(a, &.{ dir_path, e.name });
        var kind = e.kind;
        if (kind == .sym_link or kind == .unknown) {
            const est = Io.Dir.cwd().statFile(io, entry_path, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => {
                    try warnOpt(a, warnings, "Skipping rules path {s}: {s}", .{ entry_path, @errorName(err) });
                    continue;
                },
            };
            kind = est.kind;
        }
        if (kind == .directory) {
            try walkRuleDir(a, io, entry_path, visited, out, warnings);
        } else if (kind == .file and isRuleExtension(e.name)) {
            try out.append(a, entry_path);
        }
    }
}

fn isRuleExtension(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".md") or std.mem.endsWith(u8, name, ".mdc");
}

fn warnOpt(a: Allocator, warnings: ?*std.ArrayList([]const u8), comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const w = warnings orelse return;
    try w.append(a, try std.fmt.allocPrint(a, fmt, args));
}

pub fn readRuleMeta(
    a: Allocator,
    io: Io,
    file: []const u8,
    warnings: ?*std.ArrayList([]const u8),
) Allocator.Error!?RuleMeta {
    const text = Io.Dir.cwd().readFileAlloc(io, file, a, .limited(max_file_bytes)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => return null,
        else => {
            try warnOpt(a, warnings, "Skipping rule file {s}: {s}", .{ file, @errorName(e) });
            return null;
        },
    };
    if (!std.unicode.utf8ValidateSlice(text)) {
        try warnOpt(a, warnings, "Skipping rule file {s}: not valid UTF-8", .{file});
        return null;
    }
    return try parseRuleMeta(a, text);
}

const FrontSplit = struct { front: []const u8, body: []const u8 };

/// Splits a leading `---\n...\n---` block, matching QC's `FRONTMATTER_REGEX`.
fn splitRuleFrontmatter(text: []const u8) ?FrontSplit {
    const start: usize = if (std.mem.startsWith(u8, text, "---\n"))
        4
    else if (std.mem.startsWith(u8, text, "---\r\n"))
        5
    else
        return null;
    var pos = start;
    while (pos <= text.len) {
        const nl = std.mem.findScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = std.mem.trimEnd(u8, text[pos..nl], "\r");
        if (pos > start and std.mem.eql(u8, line, "---")) {
            const front_end = if (pos >= 2 and text[pos - 2] == '\r') pos - 2 else pos - 1;
            const body_start = if (nl < text.len) nl + 1 else text.len;
            return .{ .front = text[start..front_end], .body = text[body_start..] };
        }
        if (nl == text.len) break;
        pos = nl + 1;
    }
    return null;
}

/// Removes a leading YAML frontmatter block without trimming the body.
pub fn stripRuleFrontmatter(text: []const u8) []const u8 {
    return if (splitRuleFrontmatter(text)) |s| s.body else text;
}

/// Extracts rule trigger, normalized globs and description, matching QC's
/// `extractRuleFrontmatterMetadata`.
pub fn parseRuleMeta(a: Allocator, text: []const u8) Allocator.Error!RuleMeta {
    const parts = splitRuleFrontmatter(text) orelse return .{ .trigger = .always_on };
    if (skills_fm.parse(a, parts.front)) |v| {
        if (v == .object) return metaFromValue(a, v);
    } else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {},
    }
    return metaFromFallback(a, parts.front);
}

fn metaFromValue(a: Allocator, v: json.Value) Allocator.Error!RuleMeta {
    if (json.get(v, "trigger")) |tv| if (tv == .string) {
        const trigger = util.trimSpace(tv.string);
        if (std.mem.eql(u8, trigger, "always_on")) return .{ .trigger = .always_on };
        if (std.mem.eql(u8, trigger, "manual")) return .{ .trigger = .manual };
        if (std.mem.eql(u8, trigger, "model_decision")) {
            const desc = if (json.get(v, "description")) |dv| (if (dv == .string) util.trimSpace(dv.string) else "") else "";
            return if (desc.len > 0) .{ .trigger = .model_decision, .description = desc } else .{ .trigger = .manual };
        }
        if (std.mem.eql(u8, trigger, "glob")) {
            const g1 = if (json.get(v, "glob")) |gv| try normalizePatternValue(a, gv) else null;
            const g = g1 orelse if (json.get(v, "globs")) |gv| try normalizePatternValue(a, gv) else null;
            return if (g) |globs| .{ .trigger = .glob, .globs = globs } else .{ .trigger = .manual };
        }
    };

    if (json.get(v, "alwaysApply")) |av| {
        if (parseBoolValue(av)) |b| return .{ .trigger = if (b) .always_on else .manual };
    }

    if (json.get(v, "paths")) |pv| {
        if (try normalizePatternValue(a, pv)) |globs| return .{ .trigger = .glob, .globs = globs };
    }
    return .{ .trigger = .always_on };
}

fn metaFromFallback(a: Allocator, front: []const u8) Allocator.Error!RuleMeta {
    if (fallbackScalar(front, "trigger")) |trigger| {
        if (std.mem.eql(u8, trigger, "always_on")) return .{ .trigger = .always_on };
        if (std.mem.eql(u8, trigger, "manual")) return .{ .trigger = .manual };
        if (std.mem.eql(u8, trigger, "model_decision")) {
            const desc = fallbackScalar(front, "description") orelse "";
            return if (desc.len > 0) .{ .trigger = .model_decision, .description = desc } else .{ .trigger = .manual };
        }
        if (std.mem.eql(u8, trigger, "glob")) {
            const g = (try fallbackPatterns(a, front, "glob")) orelse try fallbackPatterns(a, front, "globs");
            return if (g) |globs| .{ .trigger = .glob, .globs = globs } else .{ .trigger = .manual };
        }
    }
    if (fallbackScalar(front, "alwaysApply")) |raw| {
        if (std.ascii.eqlIgnoreCase(raw, "true")) return .{ .trigger = .always_on };
        if (std.ascii.eqlIgnoreCase(raw, "false")) return .{ .trigger = .manual };
    }
    if (try fallbackPatterns(a, front, "paths")) |globs| return .{ .trigger = .glob, .globs = globs };
    return .{ .trigger = .always_on };
}

fn parseBoolValue(v: json.Value) ?bool {
    return switch (v) {
        .bool => |b| b,
        .string => |s| blk: {
            const t = util.trimSpace(s);
            if (std.ascii.eqlIgnoreCase(t, "true")) break :blk true;
            if (std.ascii.eqlIgnoreCase(t, "false")) break :blk false;
            break :blk null;
        },
        else => null,
    };
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\''))) {
        return s[1 .. s.len - 1];
    }
    return s;
}

fn fallbackScalar(front: []const u8, field: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, front, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, field)) continue;
        if (line.len <= field.len or line[field.len] != ':') continue;
        const val = unquote(util.trimSpace(line[field.len + 1 ..]));
        return if (val.len > 0) val else null;
    }
    return null;
}

fn fallbackPatterns(a: Allocator, front: []const u8, field: []const u8) Allocator.Error!?[]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, front, '\n');
    while (it.next()) |raw| try lines.append(a, std.mem.trimEnd(u8, raw, "\r"));

    for (lines.items, 0..) |line, i| {
        if (!std.mem.startsWith(u8, line, field)) continue;
        if (line.len <= field.len or line[field.len] != ':') continue;
        var inline_val = util.trimSpace(line[field.len + 1 ..]);
        const bracketed = inline_val.len >= 2 and inline_val[0] == '[' and inline_val[inline_val.len - 1] == ']';
        if (bracketed) {
            inline_val = util.trimSpace(inline_val[1 .. inline_val.len - 1]);
        } else {
            inline_val = unquote(inline_val);
        }
        if (inline_val.len > 0) {
            return normalizePatternList(a, &.{inline_val});
        }
        var items: std.ArrayList([]const u8) = .empty;
        for (lines.items[i + 1 ..]) |next| {
            const trimmed = util.trimSpace(next);
            if (trimmed.len == 0) continue;
            if (next[0] != ' ' and next[0] != '\t') break;
            var item = trimmed;
            if (std.mem.startsWith(u8, item, "-")) item = util.trimSpace(item[1..]);
            item = unquote(item);
            if (item.len > 0) try items.append(a, item);
        }
        return normalizePatternList(a, items.items);
    }
    return null;
}

fn normalizePatternValue(a: Allocator, v: json.Value) Allocator.Error!?[]const []const u8 {
    return switch (v) {
        .string => |s| normalizePatternList(a, &.{s}),
        .array => |arr| blk: {
            var items: std.ArrayList([]const u8) = .empty;
            for (arr.items) |x| if (x == .string) try items.append(a, x.string);
            break :blk try normalizePatternList(a, items.items);
        },
        else => null,
    };
}

fn normalizePatternList(a: Allocator, raw_list: []const []const u8) Allocator.Error!?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (raw_list) |raw| {
        for (try splitPatternString(a, raw)) |part| {
            var expanded: std.ArrayList([]const u8) = .empty;
            try expandBraces(a, unquote(part), &expanded);
            for (expanded.items) |p0| {
                var p = util.trimSpace(p0);
                if (std.mem.endsWith(u8, p, "/**")) p = p[0 .. p.len - 3];
                if (p.len == 0 or std.mem.eql(u8, p, "**")) continue;
                try out.append(a, p);
            }
        }
    }
    return if (out.items.len > 0) out.items else null;
}

/// Splits on `,` and `\n` outside `{...}` braces.
fn splitPatternString(a: Allocator, input: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    for (input, 0..) |ch, i| {
        switch (ch) {
            '{' => depth += 1,
            '}' => depth -|= 1,
            ',', '\n' => if (depth == 0) {
                const part = util.trimSpace(input[start..i]);
                if (part.len > 0) try out.append(a, part);
                start = i + 1;
            },
            else => {},
        }
    }
    const last = util.trimSpace(input[start..]);
    if (last.len > 0) try out.append(a, last);
    return out.items;
}

fn expandBraces(a: Allocator, pattern: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (out.items.len >= max_brace_expansions) return;
    const open = std.mem.findScalar(u8, pattern, '{') orelse {
        try out.append(a, pattern);
        return;
    };
    const close = std.mem.findScalarPos(u8, pattern, open + 1, '}') orelse {
        try out.append(a, pattern);
        return;
    };
    const prefix = pattern[0..open];
    const body = pattern[open + 1 .. close];
    const suffix = pattern[close + 1 ..];
    var it = std.mem.splitScalar(u8, body, ',');
    var any = false;
    while (it.next()) |alt0| {
        const alt = util.trimSpace(alt0);
        if (alt.len == 0) continue;
        any = true;
        const next = try std.mem.concat(a, u8, &.{ prefix, alt, suffix });
        try expandBraces(a, next, out);
        if (out.items.len >= max_brace_expansions) return;
    }
    if (!any) try out.append(a, pattern);
}

/// Evaluates normalized rule globs against `target_path` relative to `base_dir`,
/// following QC's `ruleGlobsMatchTarget` (gitignore semantics via `IgnoreFile`).
pub fn globsMatchTarget(a: Allocator, globs: []const []const u8, base_dir: []const u8, target_path: []const u8) Allocator.Error!bool {
    if (globs.len == 0) return false;
    const rel = try relativeForMatch(a, base_dir, target_path) orelse return false;
    const joined = try std.mem.join(a, "\n", globs);
    if (builtin.os.tag.isDarwin()) {
        // Case-insensitive gitignore matching on macOS preserves `!` negation and directory prefixes.
        const lower_rules = try std.ascii.allocLowerString(a, joined);
        const lower_rel = try std.ascii.allocLowerString(a, rel);
        var ig = try glob.IgnoreFile.parse(a, "", lower_rules);
        defer ig.deinit();
        return glob.isIgnored(&.{ig}, lower_rel, false);
    }
    var ig = try glob.IgnoreFile.parse(a, "", joined);
    defer ig.deinit();
    return glob.isIgnored(&.{ig}, rel, false);
}

fn relativeForMatch(a: Allocator, base_dir: []const u8, target_path: []const u8) Allocator.Error!?[]const u8 {
    if (!path.isAbsolute(target_path)) {
        var trimmed = target_path;
        while (std.mem.startsWith(u8, trimmed, "./")) trimmed = trimmed[2..];
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "..") or std.mem.startsWith(u8, trimmed, "../")) return null;
        return trimmed;
    }
    const rel = path.relative(a, "/", null, base_dir, target_path) catch return null;
    if (rel.len > 0 and !std.mem.eql(u8, rel, "..") and !std.mem.startsWith(u8, rel, "../") and !path.isAbsolute(rel)) {
        return rel;
    }
    if (builtin.os.tag.isDarwin()) {
        if (permission_paths.below(base_dir, target_path)) |sub| {
            if (sub.len > 0) return sub;
        }
    }
    return null;
}

// ---- budgets and hints ------------------------------------------------------

/// Names the files that did not fit, at most five of them and 1 KiB.
fn hintOmitted(arena: Allocator, out: *std.ArrayList(u8), omitted: []const []const u8) Allocator.Error!void {
    try out.appendSlice(arena, "\n\nThe automatic instruction limit omitted files. Use Read if you need their contents.");
    var shown: usize = 0;
    var left: usize = 1024;
    for (omitted) |file| {
        if (shown == 5) break;
        const line = try std.fmt.allocPrint(arena, "\n- {s}", .{try json.quote(arena, file)});
        if (line.len > left) continue;
        left -= line.len;
        shown += 1;
        try out.appendSlice(arena, line);
    }
    if (shown < omitted.len) try out.print(arena, "\nAdditional omitted files: {d}.", .{omitted.len - shown});
}

const BudgetResult = struct {
    omitted_user: []const []const u8 = &.{},
    omitted_project: []const []const u8 = &.{},
    agents_md_bytes_used: usize = 0,
    rule_bytes_used: usize = 0,
};

fn pathDepth(p: []const u8) usize {
    return std.mem.count(u8, p, "/");
}

/// Applies QC's two separate budgets:
/// - `AGENTS.md` (project tier): 24 KiB/file, 32 KiB total, shallowest path first.
/// - rules (user + project): 8 KiB/file, 16 KiB total, user rules then project rules.
fn applyBudget(arena: Allocator, files: []File) Allocator.Error!BudgetResult {
    const omitted = try arena.alloc(bool, files.len);
    @memset(omitted, false);

    // 1. Project AGENTS.md files ordered by ascending depth (stable).
    var doc_indices: std.ArrayList(usize) = .empty;
    for (files, 0..) |f, i| {
        if (f.tier == .project and !f.is_rule) try doc_indices.append(arena, i);
    }
    // Insertion sort preserves original order among equal depths.
    var i: usize = 1;
    while (i < doc_indices.items.len) : (i += 1) {
        const key = doc_indices.items[i];
        const key_depth = pathDepth(files[key].path);
        var j = i;
        while (j > 0 and pathDepth(files[doc_indices.items[j - 1]].path) > key_depth) : (j -= 1) {
            doc_indices.items[j] = doc_indices.items[j - 1];
        }
        doc_indices.items[j] = key;
    }

    var remaining_docs: usize = project_total_budget;
    for (doc_indices.items) |idx| {
        if (try applyFileLimit(arena, &files[idx], project_file_budget, &remaining_docs)) omitted[idx] = true;
    }

    // 2. Rules (user rules first, then project rules).
    var remaining_rules: usize = rule_total_budget;
    for (files, 0..) |*f, idx| {
        if (!f.is_rule) continue;
        if (try applyFileLimit(arena, f, rule_file_budget, &remaining_rules)) omitted[idx] = true;
    }

    // Collect omitted paths in `files` order to match QC's per-tier listing.
    var omitted_user: std.ArrayList([]const u8) = .empty;
    var omitted_project: std.ArrayList([]const u8) = .empty;
    for (files, omitted) |f, was_omitted| {
        if (!was_omitted) continue;
        if (f.tier == .user) try omitted_user.append(arena, f.path) else try omitted_project.append(arena, f.path);
    }

    return .{
        .omitted_user = omitted_user.items,
        .omitted_project = omitted_project.items,
        .agents_md_bytes_used = project_total_budget - remaining_docs,
        .rule_bytes_used = rule_total_budget - remaining_rules,
    };
}

/// Truncates `f.body` against `file_budget` and `remaining`. Returns true when
/// the file was completely omitted.
fn applyFileLimit(arena: Allocator, f: *File, file_budget: usize, remaining: *usize) Allocator.Error!bool {
    const body = util.trimSpace(f.body);
    const limit = @min(file_budget, remaining.*);
    if (body.len <= limit) {
        remaining.* -= body.len;
        return false;
    }
    const kept = std.mem.trimEnd(u8, util.cutUtf8(body, limit), " \t\r\n");
    remaining.* -= kept.len;
    if (kept.len == 0) {
        f.body = "";
        return true;
    }
    f.body = try std.fmt.allocPrint(
        arena,
        "{s}\n\n{s}",
        .{ kept, try formatReadHint(arena, f.path, true) },
    );
    return false;
}

pub fn formatReadHint(arena: Allocator, file_path: []const u8, truncated: bool) Allocator.Error![]const u8 {
    const status = if (truncated) "was truncated" else "was omitted";
    return std.fmt.allocPrint(
        arena,
        "The instruction file {s} {s} by the automatic instruction budget. Use Read with offset and limit if you need more.",
        .{ try json.quote(arena, file_path), status },
    );
}

// ---- file loading & @imports ------------------------------------------------

const Loader = struct {
    arena: Allocator,
    io: Io,
    warnings: *std.ArrayList([]const u8),
    seen: *std.StringHashMapUnmanaged(void),
    loaded_files: *std.ArrayList(LoadedFile),
    /// User config root (`~/.qoder`); project `@import` roots must not cross it.
    user_root: []const u8 = "",
    /// Allowed canonical roots for project and local `AGENTS.md` / `AGENTS.local.md` files.
    allowed_roots: []const []const u8 = &.{},

    fn warn(l: Loader, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try l.warnings.append(l.arena, try std.fmt.allocPrint(l.arena, fmt, args));
    }

    /// Loads one file unless it is missing, escapes allowed roots via symlink,
    /// or was already loaded under another name.
    fn add(l: *Loader, files: *std.ArrayList(File), file: []const u8, tier: Tier, is_rule: bool) Allocator.Error!void {
        if (!util.exists(l.io, file)) return;
        const real = blk: {
            if (tier != .user and !is_rule) {
                const facts = try permission_paths.resolve(l.arena, l.io, file);
                const r = facts.real orelse return;
                if (!inAnyRoot(l.allowed_roots, r)) return;
                break :blk r;
            }
            break :blk Io.Dir.cwd().realPathFileAlloc(l.io, file, l.arena) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => file,
            };
        };
        if (l.seen.contains(real)) return;
        const raw = try l.read(file) orelse return;
        try l.seen.put(l.arena, real, {});
        const globs: []const []const u8 = if (splitRuleFrontmatter(raw) != null)
            (try parseRuleMeta(l.arena, raw)).globs
        else
            &.{};
        try l.loaded_files.append(l.arena, .{
            .path = file,
            .memory_type = tier.memoryType(),
            .globs = globs,
        });
        const text = if (is_rule) stripRuleFrontmatter(raw) else raw;
        const dir = path.dirname(file) orelse "/";
        const root = try gitRootBefore(l.arena, l.io, dir, l.user_root) orelse dir;
        const expanded = try l.expandImports(text, .{
            .file = file,
            .tier = tier,
            // The user's own file may import from anywhere.
            .root = if (tier == .user) null else root,
            .stack = &.{file},
        });
        try files.append(l.arena, .{ .path = file, .tier = tier, .is_rule = is_rule, .body = try stripComments(l.arena, expanded) });
    }

    fn read(l: Loader, file: []const u8) Allocator.Error!?[]const u8 {
        const text = Io.Dir.cwd().readFileAlloc(l.io, file, l.arena, .limited(max_file_bytes)) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try l.warn("Skipping instruction file {s}: {s}", .{ file, @errorName(e) });
            return null;
        };
        if (std.unicode.utf8ValidateSlice(text)) return text;
        try l.warn("Skipping instruction file {s}: not valid UTF-8", .{file});
        return null;
    }

    const From = struct {
        file: []const u8,
        tier: Tier = .project,
        /// Imports must stay below this directory.
        root: ?[]const u8,
        /// The files being expanded, outermost first.
        stack: []const []const u8,
    };

    /// Replaces each `@path` with the file's text, wrapped in comments that
    /// `stripComments` removes again.
    fn expandImports(l: *Loader, text: []const u8, from: From) Allocator.Error![]const u8 {
        if (from.stack.len > max_import_depth) return text;
        const a = l.arena;
        const code = try codeRegions(a, text);
        const dir = path.dirname(from.file) orelse "/";
        var out: std.ArrayList(u8) = .empty;
        var last: usize = 0;
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, text, i, '@')) |at| {
            if (at > 0 and !isSpace(text[at - 1])) {
                i = at + 1;
                continue;
            }
            var end = at + 1;
            while (end < text.len and !isSpace(text[end])) end += 1;
            i = end;
            const target = text[at + 1 .. end];
            if (!isImportPath(target) or inRegion(code, at)) continue;
            try out.appendSlice(a, text[last..at]);
            last = end;
            const full = try path.resolve(a, &.{ dir, target });
            const url = std.mem.startsWith(u8, target, "file://") or std.mem.startsWith(u8, target, "http://") or std.mem.startsWith(u8, target, "https://");
            const outside = if (from.root) |r| try importEscapesRoot(a, l.io, r, full) else false;
            if (url or outside) {
                if (!url) try l.warn("Skipping import of {s} in {s}: outside the project", .{ target, from.file });
                try out.print(a, "<!-- Import blocked: {s} - outside project root -->", .{target});
                continue;
            }
            const again = for (from.stack) |s| {
                if (std.mem.eql(u8, s, full)) break true;
            } else false;
            if (again) {
                try out.print(a, "<!-- File already processed: {s} -->", .{target});
                continue;
            }
            const imported = try l.read(full) orelse {
                try out.print(a, "<!-- Import failed: {s} -->", .{target});
                continue;
            };
            const real_imp = Io.Dir.cwd().realPathFileAlloc(l.io, full, a) catch full;
            const slot = try l.seen.getOrPut(a, real_imp);
            if (!slot.found_existing) {
                try l.loaded_files.append(a, .{
                    .path = full,
                    .memory_type = from.tier.memoryType(),
                    .parent_file_path = from.file,
                });
            }
            const inner = try l.expandImports(imported, .{
                .file = full,
                .tier = from.tier,
                .root = from.root,
                .stack = try std.mem.concat(a, []const u8, &.{ from.stack, &.{full} }),
            });
            try out.print(a, "<!-- Imported from: {s} -->\n{s}\n<!-- End of import from: {s} -->", .{ target, inner, target });
        }
        try out.appendSlice(a, text[last..]);
        return out.items;
    }
};

/// Optional gate invoked before reading each `@import` target.
pub const ImportFilter = struct {
    ctx: *const anyopaque,
    allow: *const fn (*const anyopaque, Allocator, []const u8) Allocator.Error!bool,
};

pub const ImportEdge = struct {
    path: []const u8,
    parent: []const u8,
};

/// Discovers transitive `@path` import targets referenced by `text` in `file`,
/// matching `Loader.expandImports` (code-span skipping, depth 5, cycle guard,
/// and `project_root` boundary). Each edge records the immediate importing file.
pub fn collectImportEdges(
    a: Allocator,
    io: Io,
    file: []const u8,
    text: []const u8,
    project_root: ?[]const u8,
    filter: ?ImportFilter,
) Allocator.Error![]const ImportEdge {
    var out: std.ArrayList(ImportEdge) = .empty;
    try walkImports(a, io, text, .{
        .file = file,
        .root = project_root,
        .stack = &.{file},
    }, filter, &out);
    return out.items;
}

/// Discovers transitive `@path` import targets referenced by `text` in `file`,
/// matching `Loader.expandImports` (code-span skipping, depth 5, cycle guard,
/// and `project_root` boundary). Returned paths are in DFS encounter order.
pub fn collectImportPaths(
    a: Allocator,
    io: Io,
    file: []const u8,
    text: []const u8,
    project_root: ?[]const u8,
    filter: ?ImportFilter,
) Allocator.Error![]const []const u8 {
    const edges = try collectImportEdges(a, io, file, text, project_root, filter);
    const paths = try a.alloc([]const u8, edges.len);
    for (edges, 0..) |e, i| paths[i] = e.path;
    return paths;
}

fn walkImports(
    a: Allocator,
    io: Io,
    text: []const u8,
    from: Loader.From,
    filter: ?ImportFilter,
    out: *std.ArrayList(ImportEdge),
) Allocator.Error!void {
    if (from.stack.len > max_import_depth) return;
    const code = try codeRegions(a, text);
    const dir = path.dirname(from.file) orelse "/";
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, text, i, '@')) |at| {
        if (at > 0 and !isSpace(text[at - 1])) {
            i = at + 1;
            continue;
        }
        var end = at + 1;
        while (end < text.len and !isSpace(text[end])) end += 1;
        i = end;
        const target = text[at + 1 .. end];
        if (!isImportPath(target) or inRegion(code, at)) continue;
        const full = try path.resolve(a, &.{ dir, target });
        const url = std.mem.startsWith(u8, target, "file://") or std.mem.startsWith(u8, target, "http://") or std.mem.startsWith(u8, target, "https://");
        const outside = if (from.root) |r| try importEscapesRoot(a, io, r, full) else false;
        if (url or outside) continue;
        const again = for (from.stack) |s| {
            if (std.mem.eql(u8, s, full)) break true;
        } else false;
        if (again) continue;
        if (filter) |f| if (!try f.allow(f.ctx, a, full)) continue;
        const st = Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        if (st.kind != .file) continue;
        const imported = Io.Dir.cwd().readFileAlloc(io, full, a, .limited(max_file_bytes)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!std.unicode.utf8ValidateSlice(imported)) continue;
        try out.append(a, .{ .path = full, .parent = from.file });
        try walkImports(a, io, imported, .{
            .file = full,
            .root = from.root,
            .stack = try std.mem.concat(a, []const u8, &.{ from.stack, &.{full} }),
        }, filter, out);
    }
}

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r';
}

fn appendAllowedRoot(a: Allocator, io: Io, out: *std.ArrayList([]const u8), dir: []const u8) Allocator.Error!void {
    if (!inAnyRootExact(out.items, dir)) try out.append(a, dir);
    const real = Io.Dir.cwd().realPathFileAlloc(io, dir, a) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    if (!inAnyRootExact(out.items, real)) try out.append(a, real);
}

fn inAnyRootExact(roots: []const []const u8, candidate: []const u8) bool {
    for (roots) |r| if (permission_paths.same(r, candidate)) return true;
    return false;
}

fn inAnyRoot(roots: []const []const u8, file_path: []const u8) bool {
    for (roots) |r| if (permission_paths.below(r, file_path) != null) return true;
    return false;
}

/// Checks both lexical containment under `root` and, when `full` resolves on
/// disk, that its real path does not escape `root` (or `realpath(root)`) via symlink.
fn importEscapesRoot(a: Allocator, io: Io, root: []const u8, full: []const u8) Allocator.Error!bool {
    if (permission_paths.below(root, full) == null) return true;
    const real_full = Io.Dir.cwd().realPathFileAlloc(io, full, a) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => return false,
        else => return true,
    };
    if (permission_paths.below(root, real_full) != null) return false;
    const real_root = Io.Dir.cwd().realPathFileAlloc(io, root, a) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    return permission_paths.below(real_root, real_full) == null;
}

/// Tells file references from mentions such as `@someone`.
fn isImportPath(s: []const u8) bool {
    if (s.len == 0) return false;
    for ([_][]const u8{ "./", "../", "~/" }) |p| if (std.mem.startsWith(u8, s, p)) return true;
    if (s[0] == '/') return s.len > 1;
    if (!std.ascii.isAlphanumeric(s[0]) and std.mem.findScalar(u8, "._-", s[0]) == null) return false;
    return s[0] == '.' or hasExtension(s);
}

/// `.ext` at the end, or before a slash.
fn hasExtension(s: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, s, i, '.')) |dot| {
        var end = dot + 1;
        while (end < s.len and std.ascii.isAlphanumeric(s[end])) end += 1;
        if (end > dot + 1 and (end == s.len or s[end] == '/')) return true;
        i = dot + 1;
    }
    return false;
}

const Region = struct { start: usize, end: usize };

/// Spans between equal runs of backticks.
fn codeRegions(arena: Allocator, text: []const u8) Allocator.Error![]const Region {
    var out: std.ArrayList(Region) = .empty;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, text, i, '`')) |start| {
        var run: usize = 0;
        while (start + run < text.len and text[start + run] == '`') run += 1;
        // A run without a partner may still contain a shorter pair.
        const end: ?usize = while (run > 0) : (run -= 1) {
            if (std.mem.findPos(u8, text, start + run, text[start..][0..run])) |at| break at + run;
        } else null;
        if (end) |e| try out.append(arena, .{ .start = start, .end = e });
        i = end orelse start + 1;
    }
    return out.items;
}

fn inRegion(regions: []const Region, at: usize) bool {
    for (regions) |r| if (at >= r.start and at < r.end) return true;
    return false;
}

/// Removes HTML comments that start a line, with the line breaks after them.
/// Comments inside fenced or indented code and inside a line stay.
fn stripComments(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.find(u8, text, "<!--") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var fence: ?struct { char: u8, len: usize } = null;
    var i: usize = 0;
    while (i < text.len) {
        const line_end = if (std.mem.findScalarPos(u8, text, i, '\n')) |n| n + 1 else text.len;
        const line = text[i..line_end];
        const indent = line.len - std.mem.trimStart(u8, line, " ").len;
        const rest = line[indent..];
        if (indent <= 3) {
            if (rest.len > 0 and (rest[0] == '`' or rest[0] == '~')) {
                var n: usize = 0;
                while (n < rest.len and rest[n] == rest[0]) n += 1;
                if (fence) |f| {
                    if (f.char == rest[0] and n >= f.len and util.trimSpace(rest[n..]).len == 0) fence = null;
                } else if (n >= 3 and (rest[0] == '~' or std.mem.findScalar(u8, rest[n..], '`') == null)) fence = .{ .char = rest[0], .len = n };
            } else if (fence == null and std.mem.startsWith(u8, rest, "<!--")) {
                if (std.mem.findPos(u8, text, i + indent, "-->")) |close| {
                    var end = if (std.mem.findScalarPos(u8, text, close, '\n')) |n| n else text.len;
                    while (end < text.len and text[end] == '\n') end += 1;
                    const residue = try removeSpans(arena, text[i..end]);
                    if (util.trimSpace(residue).len > 0) try out.appendSlice(arena, residue);
                    i = end;
                    continue;
                }
            }
        }
        try out.appendSlice(arena, line);
        i = line_end;
    }
    return out.items;
}

fn removeSpans(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.findPos(u8, s, i, "<!--")) |open| {
        const close = std.mem.findPos(u8, s, open, "-->") orelse break;
        try out.appendSlice(arena, s[i..open]);
        i = close + 3;
    }
    try out.appendSlice(arena, s[i..]);
    return out.items;
}

// ---- tests ------------------------------------------------------------------

const SystemTmp = @import("../test_util.zig").SystemTmp;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: SystemTmp,
    root: []const u8,
    warnings: std.ArrayList([]const u8) = .empty,

    fn init() !Fixture {
        var f: Fixture = .{ .arena = .init(std.testing.allocator), .tmp = try .init(), .root = undefined };
        f.root = try f.arena.allocator().dupe(u8, f.tmp.path());
        return f;
    }
    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.deinit();
    }
    fn write(f: *Fixture, name: []const u8, data: []const u8) !void {
        try util.writeFile(std.testing.io, try path.join(f.arena.allocator(), &.{ f.root, name }), data);
    }
    /// The block with the temporary directory replaced by "$".
    fn collectText(f: *Fixture, cwd: []const u8, user: bool, project: bool) ![]const u8 {
        const a = f.arena.allocator();
        f.warnings = .empty;
        const text = try collect(a, std.testing.io, .{
            .user_root = try path.join(a, &.{ f.root, "home/.qoder" }),
            .cwd = try path.join(a, &.{ f.root, cwd }),
            .user = user,
            .project = project,
            .warnings = &f.warnings,
        }) orelse return "";
        return std.mem.replaceOwned(u8, a, text, f.root, "$");
    }
    fn collectAll(f: *Fixture, cwd: []const u8, user: bool, project: bool) !Collected {
        const a = f.arena.allocator();
        f.warnings = .empty;
        return collectDetailed(a, std.testing.io, .{
            .user_root = try path.join(a, &.{ f.root, "home/.qoder" }),
            .cwd = try path.join(a, &.{ f.root, cwd }),
            .user = user,
            .project = project,
            .warnings = &f.warnings,
        });
    }
};

test "instructions: order, labels and sources" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("home/.qoder/AGENTS.md", "user\n");
    try f.write("repo/.git/HEAD", "");
    try f.write("repo/AGENTS.md", "top");
    try f.write("repo/a/b/AGENTS.md", "deep");
    try f.write("repo/AGENTS.local.md", "mine");
    try f.write("AGENTS.md", "outside the repository");
    try std.testing.expectEqualStrings("<system-reminder>\n" ++ header ++
        \\
        \\
        \\Contents of $/home/.qoder/AGENTS.md (user's private global instructions for all projects):
        \\
        \\user
        \\
        \\Contents of $/repo/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\top
        \\
        \\Contents of $/repo/a/b/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\deep
        \\
        \\Contents of $/repo/AGENTS.local.md (user's private project instructions, not checked into the codebase):
        \\
        \\mine
        \\</system-reminder>
        \\
    , try f.collectText("repo/a/b", true, true));
    try std.testing.expect(std.mem.find(u8, try f.collectText("repo", true, false), "top") == null);
    try std.testing.expect(std.mem.find(u8, try f.collectText("repo", false, true), "user\n") == null);
    try std.testing.expectEqualStrings("", try f.collectText("repo", false, false));
    // Without a repository only the working directory counts.
    try std.testing.expect(std.mem.find(u8, try f.collectText("home", false, true), "outside") == null);
}

test "instructions: rules discovery, order, triggers and frontmatter stripping" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("home/.qoder/AGENTS.md", "u-agents");
    try f.write("home/.qoder/rules/u-always.md", "u-rule");
    try f.write("home/.qoder/rules/u-cond.md", "---\npaths: [\"src/**\"]\n---\nu-cond-body");
    try f.write("repo/.git/HEAD", "");
    try f.write("repo/AGENTS.md", "p-agents");
    try f.write("repo/.qoder/rules/a.md", "RULE-55");
    try f.write("repo/.qoder/rules/nested/c.mdc", "---\nalwaysApply: true\n---\nNESTED-MDC");
    try f.write("repo/.qoder/rules/b.md", "---\npaths: [\"src/**\"]\n---\nPATH-66");
    try f.write("repo/.qoder/rules/manual.md", "---\ntrigger: manual\n---\nMANUAL");
    try f.write("repo/.qoder/rules/no-apply.md", "---\nalwaysApply: false\n---\nNO-APPLY");
    try f.write("repo/.qoder/rules/model.md", "---\ntrigger: model_decision\ndescription: API conventions\n---\nMODEL-BODY");
    try f.write("repo/.qoder/rules/ignored.txt", "NOT-A-RULE");
    // Rules under nested subdirectories outside repo root are ignored.
    try f.write("repo/sub/.qoder/rules/sub.md", "SUB-RULE-IGNORED");

    const text = try f.collectText("repo/sub", true, true);
    try std.testing.expectEqualStrings("<system-reminder>\n" ++ header ++
        \\
        \\
        \\Contents of $/home/.qoder/AGENTS.md (user's private global instructions for all projects):
        \\
        \\u-agents
        \\
        \\Contents of $/home/.qoder/rules/u-always.md (user's private global instructions for all projects):
        \\
        \\u-rule
        \\
        \\Contents of $/repo/.qoder/rules/a.md (project instructions, checked into the codebase):
        \\
        \\RULE-55
        \\
        \\Contents of $/repo/.qoder/rules/nested/c.mdc (project instructions, checked into the codebase):
        \\
        \\NESTED-MDC
        \\
        \\Contents of $/repo/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\p-agents
        \\</system-reminder>
        \\
    , text);
    for ([_][]const u8{ "PATH-66", "u-cond-body", "MANUAL", "NO-APPLY", "MODEL-BODY", "NOT-A-RULE", "SUB-RULE-IGNORED", "alwaysApply" }) |s| {
        try std.testing.expect(std.mem.find(u8, text, s) == null);
    }

    const detailed = try f.collectAll("repo/sub", true, true);
    const md = try std.mem.replaceOwned(u8, f.arena.allocator(), detailed.model_decision_rules.?, f.root, "$");
    try std.testing.expect(std.mem.find(u8, md, "# modelDecisionRules\n") != null);
    try std.testing.expect(std.mem.find(u8, md, "- $/repo/.qoder/rules/model.md: API conventions") != null);
    try std.testing.expectEqual("u-rule".len + "RULE-55".len + "NESTED-MDC".len, detailed.rule_bytes_used);
    try std.testing.expectEqual("p-agents".len, detailed.agents_md_bytes_used);
}

test "instructions: collectImportPaths follows imports with filter, cycles and depth limit" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();

    try f.write("repo/.git/HEAD", "");
    try f.write("repo/sub/AGENTS.md", "@./a.md\n`@./code.md`\n@./blocked.md\n");
    try f.write("repo/sub/a.md", "A @./b.md @./AGENTS.md\n");
    try f.write("repo/sub/b.md", "B\n");
    try f.write("repo/sub/code.md", "CODE\n");
    try f.write("repo/sub/blocked.md", "BLOCKED\n");

    const Filter = struct {
        fn allow(_: *const anyopaque, _: Allocator, p: []const u8) Allocator.Error!bool {
            return !std.mem.endsWith(u8, p, "/blocked.md");
        }
    };
    const root_file = try path.join(a, &.{ f.root, "repo/sub/AGENTS.md" });
    const repo_root = try path.join(a, &.{ f.root, "repo" });
    const dummy: u8 = 0;
    const found = try collectImportPaths(a, std.testing.io, root_file, "@./a.md\n`@./code.md`\n@./blocked.md\n", repo_root, .{
        .ctx = &dummy,
        .allow = Filter.allow,
    });
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expect(std.mem.endsWith(u8, found[0], "/repo/sub/a.md"));
    try std.testing.expect(std.mem.endsWith(u8, found[1], "/repo/sub/b.md"));
}

test "instructions: rule frontmatter and glob matching" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const m1 = try parseRuleMeta(a, "---\npaths: [\"src/**\", \"lib/{a,b}.ts\"]\n---\nbody");
    try std.testing.expectEqual(RuleTrigger.glob, m1.trigger);
    try std.testing.expectEqual(@as(usize, 3), m1.globs.len);
    try std.testing.expectEqualStrings("src", m1.globs[0]);
    try std.testing.expectEqualStrings("lib/a.ts", m1.globs[1]);
    try std.testing.expectEqualStrings("lib/b.ts", m1.globs[2]);
    try std.testing.expect(try globsMatchTarget(a, m1.globs, "/repo", "/repo/src/sum.js"));
    try std.testing.expect(try globsMatchTarget(a, m1.globs, "/repo", "/repo/lib/b.ts"));
    try std.testing.expect(!try globsMatchTarget(a, m1.globs, "/repo", "/repo/docs/a.md"));

    // Unquoted glob starting with `*` falls back to line parser cleanly.
    const m2 = try parseRuleMeta(a, "---\npaths:\n  - *.ts\n---\nbody");
    try std.testing.expectEqual(RuleTrigger.glob, m2.trigger);
    try std.testing.expect(try globsMatchTarget(a, m2.globs, "/repo", "/repo/a/b/c.ts"));
    try std.testing.expect(!try globsMatchTarget(a, m2.globs, "/repo", "/repo/a/b/c.js"));

    // Fallback parser preserves multiple quoted items inside `[...]`.
    const m3 = try parseRuleMeta(a, "---\nbad: a: b\npaths: [\"src/**\", \"lib/**\"]\n---\nbody");
    try std.testing.expectEqual(RuleTrigger.glob, m3.trigger);
    try std.testing.expectEqual(@as(usize, 2), m3.globs.len);
    try std.testing.expectEqualStrings("src", m3.globs[0]);
    try std.testing.expectEqualStrings("lib", m3.globs[1]);

    // Negation rules and relative dotfile / traversal paths.
    const m4 = try parseRuleMeta(a, "---\npaths: [\"*.js\", \"!generated.js\"]\n---\nbody");
    try std.testing.expect(try globsMatchTarget(a, m4.globs, "/repo", "/repo/app.js"));
    try std.testing.expect(!try globsMatchTarget(a, m4.globs, "/repo", "/repo/generated.js"));
    try std.testing.expect(!try globsMatchTarget(a, &.{"secret.txt"}, "/repo", "../secret.txt"));
    try std.testing.expect(try globsMatchTarget(a, &.{".env"}, "/repo", ".env"));
    try std.testing.expect(try globsMatchTarget(a, &.{".env"}, "/repo", "./.env"));

    // `paths: ["**"]` normalizes to always_on; `trigger: glob` with `**` becomes manual.
    try std.testing.expectEqual(RuleTrigger.always_on, (try parseRuleMeta(a, "---\npaths: [\"**\"]\n---\nbody")).trigger);
    try std.testing.expectEqual(RuleTrigger.manual, (try parseRuleMeta(a, "---\ntrigger: glob\nglob: \"**\"\n---\nbody")).trigger);
    try std.testing.expectEqual(RuleTrigger.manual, (try parseRuleMeta(a, "---\ntrigger: model_decision\n---\nbody")).trigger);

    // Strip preserves body verbatim.
    try std.testing.expectEqualStrings("# Rule\nBody\n", stripRuleFrontmatter("---\npaths:\n  - src/**\n---\n# Rule\nBody\n"));
    try std.testing.expectEqualStrings("plain\n", stripRuleFrontmatter("plain\n"));
}

test "instructions: separate rule budget" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    const big = try a.alloc(u8, 10 * 1024);
    @memset(big, 'r');
    try f.write("repo/.git/HEAD", "");
    try f.write("repo/AGENTS.md", "agents-still-fits");
    try f.write("repo/.qoder/rules/1.md", big);
    try f.write("repo/.qoder/rules/2.md", big);
    try f.write("repo/.qoder/rules/3.md", "omitted-rule");
    const text = try f.collectText("repo", false, true);
    try std.testing.expect(std.mem.find(u8, text, "agents-still-fits") != null);
    try std.testing.expect(std.mem.find(u8, text, "omitted-rule") == null);
    try std.testing.expect(std.mem.find(u8, text, "The instruction file \"$/repo/.qoder/rules/1.md\" was truncated") != null);
    try std.testing.expect(std.mem.find(u8, text, "- \"$/repo/.qoder/rules/3.md\"") != null);
}

test "instructions: imports, cycles and boundaries" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("repo/.git/HEAD", "");
    try f.write("secret.md", "secret");
    try f.write("repo/docs/a.md", "A @b.md");
    try f.write("repo/docs/b.md", "B @a.md");
    try f.write("repo/AGENTS.md", "# T\n@docs/a.md\n\n`@docs/b.md` mail@docs/b.md @someone\n@../secret.md\n@missing.md\n");
    const text = try f.collectText("repo", false, true);
    try std.testing.expect(std.mem.find(u8, text, "# T\nA <!-- Imported from: b.md -->\nB <!-- File already processed: a.md -->\n`@docs/b.md` mail@docs/b.md @someone\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "secret") == null);
    try std.testing.expectEqual(2, f.warnings.items.len);
}

test "instructions: import depth is limited" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("AGENTS.md", "@1.md");
    var name: [8]u8 = undefined;
    var body: [16]u8 = undefined;
    for (1..8) |i| try f.write(try std.fmt.bufPrint(&name, "{d}.md", .{i}), try std.fmt.bufPrint(&body, "L{d} @{d}.md", .{ i, i + 1 }));
    const text = try f.collectText("", false, true);
    try std.testing.expect(std.mem.find(u8, text, "L5 @6.md") != null);
    try std.testing.expect(std.mem.find(u8, text, "L6") == null);
}

test "instructions: budgets" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    const big = try a.alloc(u8, 30 * 1024);
    @memset(big, 'x');
    @memcpy(big[project_file_budget - 1 ..][0..2], "é"); // straddles the limit
    try f.write(".git/HEAD", "");
    try f.write("AGENTS.md", big);
    try f.write("sub/AGENTS.md", big);
    const text = try f.collectText("sub", false, true);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.find(u8, text, "x\n\nThe instruction file \"$/AGENTS.md\" was truncated by") != null);
    try std.testing.expect(std.mem.find(u8, text, "The instruction file \"$/sub/AGENTS.md\" was truncated") != null);
    try std.testing.expect(text.len < project_total_budget + 1200);
    try std.testing.expect(std.mem.find(u8, text, "omitted") == null);

    // The budget is used up; the rest is at least named.
    try f.write("sub/a/AGENTS.md", "lost");
    try f.write("sub/a/AGENTS.local.md", "mine");
    const deep = try f.collectText("sub/a", false, true);
    try std.testing.expect(std.mem.find(u8, deep, "lost") == null);
    try std.testing.expect(std.mem.find(u8, deep, "if you need more.\n\nThe automatic instruction limit omitted files. Use Read if you need their contents.\n- \"$/sub/a/AGENTS.md\"\n\nContents of $/sub/a/AGENTS.local.md (") != null);
}

test "instructions: comments and unreadable files" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "a\n<!-- x\ny -->\n\nb", "a\nb" },
        .{ "<!-- x --> tail\nb", " tail\nb" },
        .{ "a <!-- x -->", "a <!-- x -->" },
        .{ "```\n<!-- x -->\n```\n", "```\n<!-- x -->\n```\n" },
        .{ "    <!-- x -->", "    <!-- x -->" },
        // Code within a line does not open a fence.
        .{ "```a``` b\n\n<!-- x -->\nc", "```a``` b\n\nc" },
        .{ "<!-- open", "<!-- open" },
    };
    for (cases) |x| try std.testing.expectEqualStrings(x[1], try stripComments(a, x[0]));
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("AGENTS.md", "\xff\xfe");
    try std.testing.expectEqualStrings("", try f.collectText("", false, true));
    try std.testing.expectEqual(1, f.warnings.items.len);
    if (builtin.os.tag.isDarwin()) {
        try std.testing.expectEqualStrings("src/a.ts", (try relativeForMatch(a, "/tmp/cafe\u{0301}", "/tmp/caf\u{00e9}/src/a.ts")).?);
    }
}

test "instructions: projectMessages slot order, legacy stripping and QC transcripts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const txt = struct {
        fn b(s: []const u8) types.Block {
            return .{ .text = .{ .text = s } };
        }
    }.b;

    const hook = "<system-reminder>\nSessionStart hook additional context: hi\n</system-reminder>\n";
    const env = "<system-reminder>\n# Environment\nYou have been invoked\n</system-reminder>\n";
    const model = "<system-reminder>\nYou are powered by the model m1.\n</system-reminder>\n";
    const agents_b = "<system-reminder>\nAvailable agent types for the Agent tool:\n- Explore\n</system-reminder>\n";
    const skills_b = "<system-reminder>\nThe following skills are available for use with the Skill tool:\n</system-reminder>\n";
    const mcp_b = "<system-reminder>\nMCP lazy-loading is active.\n</system-reminder>\n";
    const old_inst = "<system-reminder>\n" ++ header ++ "\n\nOLD\n</system-reminder>\n";
    const new_inst = "<system-reminder>\n" ++ header ++ "\n\nNEW\n</system-reminder>\n";
    const old_md = model_decision_prefix ++ "- /a: old\n</system-reminder>\n\n";
    const new_md = model_decision_prefix ++ "- /b: new\n</system-reminder>\n\n";
    const git_b = "<system-reminder>\nAs you answer the user's questions, you can use the following context:\n# gitStatus\nmain\n</system-reminder>\n";
    const date_b = "<system-reminder>\nToday's date is 2026-12-24.\n</system-reminder>\n";
    const bypass_b = "<system-reminder>\nWhile bypass permissions mode is active:\n</system-reminder>\n";

    // 1. Fresh/resumed new-format transcript inserts after MCP and before gitStatus/date.
    const fresh = [_]types.Message{.{ .role = .user, .blocks = &.{ txt(hook), txt(env), txt(model), txt(agents_b), txt(skills_b), txt(mcp_b), txt(git_b), txt(date_b), txt(bypass_b), txt("hi") } }};
    const p1 = try projectMessages(a, &fresh, .{ .instructions = new_inst, .model_decision_rules = new_md });
    try std.testing.expectEqual(@as(usize, 12), p1[0].blocks.len);
    try std.testing.expectEqualStrings(mcp_b, p1[0].blocks[5].text.text);
    try std.testing.expectEqualStrings(new_inst, p1[0].blocks[6].text.text);
    try std.testing.expectEqualStrings(new_md, p1[0].blocks[7].text.text);
    try std.testing.expectEqualStrings(git_b, p1[0].blocks[8].text.text);

    // 2. Legacy transcript with old embedded instructions + modelDecisionRules replaces them cleanly.
    const legacy = [_]types.Message{.{ .role = .user, .blocks = &.{ txt(env), txt(model), txt(skills_b), txt(old_inst), txt(old_md), txt(date_b), txt("first") } }};
    const p2 = try projectMessages(a, &legacy, .{ .instructions = new_inst, .model_decision_rules = new_md });
    try std.testing.expectEqual(@as(usize, 7), p2[0].blocks.len);
    try std.testing.expectEqualStrings(new_inst, p2[0].blocks[3].text.text);
    try std.testing.expectEqualStrings(new_md, p2[0].blocks[4].text.text);
    try std.testing.expectEqualStrings(date_b, p2[0].blocks[5].text.text);

    // 3. Deleted/emptied files strip legacy blocks and insert nothing.
    const p3 = try projectMessages(a, &legacy, .{});
    try std.testing.expectEqual(@as(usize, 5), p3[0].blocks.len);
    try std.testing.expectEqualStrings(skills_b, p3[0].blocks[2].text.text);
    try std.testing.expectEqualStrings(date_b, p3[0].blocks[3].text.text);

    // 4. Unchanged content produces byte-for-byte identical blocks between legacy and fresh formats.
    const p_same = try projectMessages(a, &legacy, .{ .instructions = old_inst, .model_decision_rules = old_md });
    try std.testing.expectEqual(legacy[0].blocks.len, p_same[0].blocks.len);
    for (legacy[0].blocks, p_same[0].blocks) |want, got| {
        try std.testing.expectEqualStrings(want.text.text, got.text.text);
    }

    // 5. QC-format transcript (no # Environment) prepends startup blocks at index 0.
    const qc_msg = [_]types.Message{.{ .role = .user, .blocks = &.{txt("first")} }};
    const p_qc = try projectMessages(a, &qc_msg, .{ .instructions = new_inst });
    try std.testing.expectEqual(@as(usize, 2), p_qc[0].blocks.len);
    try std.testing.expectEqualStrings(new_inst, p_qc[0].blocks[0].text.text);
    try std.testing.expectEqualStrings("first", p_qc[0].blocks[1].text.text);

    // 6. A lone user prompt matching the header is never stripped.
    const lone_user = [_]types.Message{.{ .role = .user, .blocks = &.{txt(old_inst)} }};
    const p_lone = try projectMessages(a, &lone_user, .{});
    try std.testing.expectEqual(@as(usize, 1), p_lone[0].blocks.len);
    try std.testing.expectEqualStrings(old_inst, p_lone[0].blocks[0].text.text);

    // 7. Updated and removal-only skills reminders stay ahead of startup instructions and legacy blocks after them are stripped.
    const skills_upd = "<system-reminder>\nThe following skills are available for use with the Skill tool. For a skill listed again, use its latest description.\n\n- s: d\n</system-reminder>\n";
    const skills_gone = "<system-reminder>\nThe following skills are no longer available for use with the Skill tool. Follow the latest availability update for each skill.\n\n- old\n</system-reminder>\n";
    const legacy_skills = [_]types.Message{.{ .role = .user, .blocks = &.{ txt(env), txt(model), txt(skills_upd), txt(skills_gone), txt(old_inst), txt(date_b), txt("first") } }};
    const p_skills = try projectMessages(a, &legacy_skills, .{ .instructions = new_inst });
    try std.testing.expectEqual(@as(usize, 7), p_skills[0].blocks.len);
    try std.testing.expectEqualStrings(skills_gone, p_skills[0].blocks[3].text.text);
    try std.testing.expectEqualStrings(new_inst, p_skills[0].blocks[4].text.text);
    try std.testing.expectEqualStrings(date_b, p_skills[0].blocks[5].text.text);
}

test "instructions: add_dirs order, labels, local, rules exclusion, and parent git root" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();

    try f.write("AGENTS.md", "ABOVE_GIT\n");
    try f.write("ws/.git/HEAD", "");
    try f.write("ws/AGENTS.md", "MAIN_AGENTS\n");
    try f.write("ws/AGENTS.local.md", "MAIN_LOCAL\n");
    try f.write("ws/.qoder/rules/m.md", "MAIN_RULE\n");
    try f.write("extra/AGENTS.md", "EXTRA_AGENTS\n@./imp.md\n@../ws/AGENTS.md\n");
    try f.write("extra/imp.md", "EXTRA_IMP\n");
    try f.write("extra/AGENTS.local.md", "EXTRA_LOCAL\n");
    try f.write("extra/.qoder/rules/e.md", "EXTRA_RULE_SKIPPED\n");
    try f.write("extra/.qoder/rules/md.md", "---\ntrigger: model_decision\ndescription: extra md\n---\nbody");
    try f.write("repo2/.git/HEAD", "");
    try f.write("repo2/AGENTS.md", "REPO2_ROOT\n");
    try f.write("repo2/AGENTS.local.md", "REPO2_ROOT_LOCAL\n");
    try f.write("repo2/.qoder/rules/r2.md", "REPO2_RULE_SKIPPED\n");
    try f.write("repo2/sub/AGENTS.md", "REPO2_SUB\n");
    try f.write("repo2/sub/AGENTS.local.md", "REPO2_SUB_LOCAL\n");

    const add_dirs = [_][]const u8{
        try path.join(a, &.{ f.root, "extra" }),
        try path.join(a, &.{ f.root, "repo2/sub" }),
    };
    const collected = try collectDetailed(a, std.testing.io, .{
        .user_root = try path.join(a, &.{ f.root, "home/.qoder" }),
        .cwd = try path.join(a, &.{ f.root, "ws" }),
        .add_dirs = &add_dirs,
        .warnings = &f.warnings,
    });
    const text = try std.mem.replaceOwned(u8, a, collected.instructions.?, f.root, "$");
    try std.testing.expectEqualStrings("<system-reminder>\n" ++ header ++
        \\
        \\
        \\Contents of $/extra/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\EXTRA_AGENTS
        \\EXTRA_IMP
        \\
        \\Contents of $/repo2/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\REPO2_ROOT
        \\
        \\Contents of $/repo2/sub/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\REPO2_SUB
        \\
        \\Contents of $/ws/.qoder/rules/m.md (project instructions, checked into the codebase):
        \\
        \\MAIN_RULE
        \\
        \\Contents of $/ws/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\MAIN_AGENTS
        \\
        \\Contents of $/extra/AGENTS.local.md (user's private project instructions, not checked into the codebase):
        \\
        \\EXTRA_LOCAL
        \\
        \\Contents of $/repo2/AGENTS.local.md (user's private project instructions, not checked into the codebase):
        \\
        \\REPO2_ROOT_LOCAL
        \\
        \\Contents of $/repo2/sub/AGENTS.local.md (user's private project instructions, not checked into the codebase):
        \\
        \\REPO2_SUB_LOCAL
        \\
        \\Contents of $/ws/AGENTS.local.md (user's private project instructions, not checked into the codebase):
        \\
        \\MAIN_LOCAL
        \\</system-reminder>
        \\
    , text);
    try std.testing.expect(std.mem.find(u8, text, "ABOVE_GIT") == null);
    try std.testing.expect(std.mem.find(u8, text, "EXTRA_RULE_SKIPPED") == null);
    try std.testing.expect(std.mem.find(u8, text, "REPO2_RULE_SKIPPED") == null);
    try std.testing.expect(collected.model_decision_rules == null);
}

test "instructions: add_dirs overlap, duplicates, symlinks, missing, user_root, budget, and sources off" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();

    try f.write("home/.qoder/AGENTS.md", "USER_ONLY\n");
    try f.write("AGENTS.md", "PARENT_AGENTS\n");
    try f.write("ws/.git/HEAD", "");
    try f.write("ws/AGENTS.md", "WS_AGENTS\n");
    try f.write("ws/child/AGENTS.md", "CHILD_AGENTS\n");
    try f.write("real-extra/AGENTS.md", "REAL_EXTRA\n");
    try f.write("plain-file.txt", "not a dir\n");
    try Io.Dir.cwd().symLink(std.testing.io, try path.join(a, &.{ f.root, "real-extra" }), try path.join(a, &.{ f.root, "link-extra" }), .{ .is_directory = true });

    const user_root = try path.join(a, &.{ f.root, "home/.qoder" });
    const ws = try path.join(a, &.{ f.root, "ws" });
    const add_dirs = [_][]const u8{
        try path.join(a, &.{ f.root, "ws/child" }),
        f.root,
        try path.join(a, &.{ f.root, "link-extra" }),
        try path.join(a, &.{ f.root, "real-extra" }),
        ws,
        user_root,
        try path.join(a, &.{ f.root, "does-not-exist" }),
        try path.join(a, &.{ f.root, "plain-file.txt" }),
    };

    const collected = try collectDetailed(a, std.testing.io, .{
        .user_root = user_root,
        .cwd = ws,
        .add_dirs = &add_dirs,
        .warnings = &f.warnings,
    });
    const text = try std.mem.replaceOwned(u8, a, collected.instructions.?, f.root, "$");
    try std.testing.expectEqualStrings("<system-reminder>\n" ++ header ++
        \\
        \\
        \\Contents of $/home/.qoder/AGENTS.md (user's private global instructions for all projects):
        \\
        \\USER_ONLY
        \\
        \\Contents of $/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\PARENT_AGENTS
        \\
        \\Contents of $/real-extra/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\REAL_EXTRA
        \\
        \\Contents of $/ws/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\WS_AGENTS
        \\
        \\Contents of $/ws/child/AGENTS.md (project instructions, checked into the codebase):
        \\
        \\CHILD_AGENTS
        \\</system-reminder>
        \\
    , text);

    // Project source disabled: neither cwd nor add_dirs load.
    const user_only = try collectDetailed(a, std.testing.io, .{
        .user_root = user_root,
        .cwd = ws,
        .add_dirs = &add_dirs,
        .user = true,
        .project = false,
        .warnings = &f.warnings,
    });
    const user_text = try std.mem.replaceOwned(u8, a, user_only.instructions.?, f.root, "$");
    try std.testing.expect(std.mem.find(u8, user_text, "USER_ONLY") != null);
    try std.testing.expect(std.mem.find(u8, user_text, "REAL_EXTRA") == null);
    try std.testing.expect(std.mem.find(u8, user_text, "WS_AGENTS") == null);

    // Shared 32 KiB budget across cwd (deeper) and add_dir (shallower): shallower wins full size.
    const big_e = try a.alloc(u8, 20 * 1024);
    @memset(big_e, 'e');
    const big_w = try a.alloc(u8, 20 * 1024);
    @memset(big_w, 'w');
    try f.write("e/AGENTS.md", big_e);
    try f.write("ws/a/b/AGENTS.md", big_w);
    const budgeted = try collectDetailed(a, std.testing.io, .{
        .user_root = user_root,
        .cwd = try path.join(a, &.{ f.root, "ws/a/b" }),
        .add_dirs = &.{try path.join(a, &.{ f.root, "e" })},
        .user = false,
        .project = true,
        .warnings = &f.warnings,
    });
    const btext = try std.mem.replaceOwned(u8, a, budgeted.instructions.?, f.root, "$");
    try std.testing.expect(std.mem.find(u8, btext, "The instruction file \"$/e/AGENTS.md\" was truncated") == null);
    try std.testing.expect(std.mem.find(u8, btext, "The instruction file \"$/ws/a/b/AGENTS.md\" was truncated") != null);
    try std.testing.expectEqual(@as(usize, project_total_budget), budgeted.agents_md_bytes_used);
}

test "instructions: blocks symlink escapes in startup AGENTS.md and @import" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();

    try f.write("outside/secret.md", "OUTSIDE_SECRET\n");
    try f.write("outside/secret-import.md", "OUTSIDE_IMPORT\n");
    try f.write("ws/shared.md", "SHARED_INSIDE\n");
    try f.write("extra/real-imp.md", "INSIDE_IMP\n");
    try f.write("extra/AGENTS.md", "EXTRA_OK\n@./escape-imp.md\n@./inside-imp.md\n");
    try Io.Dir.cwd().symLink(std.testing.io, try path.join(a, &.{ f.root, "outside/secret-import.md" }), try path.join(a, &.{ f.root, "extra/escape-imp.md" }), .{});
    try Io.Dir.cwd().symLink(std.testing.io, try path.join(a, &.{ f.root, "extra/real-imp.md" }), try path.join(a, &.{ f.root, "extra/inside-imp.md" }), .{});
    try Io.Dir.cwd().symLink(std.testing.io, try path.join(a, &.{ f.root, "outside/secret.md" }), try path.join(a, &.{ f.root, "extra/AGENTS.local.md" }), .{});

    try f.write("escaped/placeholder.txt", "x");
    try Io.Dir.cwd().symLink(std.testing.io, try path.join(a, &.{ f.root, "outside/secret.md" }), try path.join(a, &.{ f.root, "escaped/AGENTS.md" }), .{});

    try f.write("linked-ok/placeholder.txt", "x");
    try Io.Dir.cwd().symLink(std.testing.io, try path.join(a, &.{ f.root, "ws/shared.md" }), try path.join(a, &.{ f.root, "linked-ok/AGENTS.md" }), .{});

    const collected = try collectDetailed(a, std.testing.io, .{
        .user_root = try path.join(a, &.{ f.root, "home/.qoder" }),
        .cwd = try path.join(a, &.{ f.root, "ws" }),
        .add_dirs = &.{
            try path.join(a, &.{ f.root, "extra" }),
            try path.join(a, &.{ f.root, "escaped" }),
            try path.join(a, &.{ f.root, "linked-ok" }),
        },
        .user = false,
        .project = true,
        .warnings = &f.warnings,
    });
    const text = collected.instructions.?;
    try std.testing.expect(std.mem.find(u8, text, "EXTRA_OK") != null);
    try std.testing.expect(std.mem.find(u8, text, "INSIDE_IMP") != null);
    try std.testing.expect(std.mem.find(u8, text, "SHARED_INSIDE") != null);
    try std.testing.expect(std.mem.find(u8, text, "OUTSIDE_SECRET") == null);
    try std.testing.expect(std.mem.find(u8, text, "OUTSIDE_IMPORT") == null);
    // Escaping symlink target must not be seeded into loaded_paths.
    for (collected.loaded_paths) |p| {
        try std.testing.expect(std.mem.find(u8, p, "outside/secret") == null);
    }

    // Passing user_root (or a subdir below user_root when home has `.git`) must not
    // widen allowed_roots or @import roots into user_root or home.
    try f.write("home/.git/HEAD", "");
    try f.write("home/secret.md", "HOME_SECRET\n");
    try f.write("home/.qoder/settings.json", "{\"apiKey\":\"FAKE\"}\n");
    try f.write("home/.qoder/sub/AGENTS.md", "SUB_OK\n@../../secret.md\n");
    try f.write("peek/placeholder.txt", "x");
    try Io.Dir.cwd().symLink(std.testing.io, try path.join(a, &.{ f.root, "home/.qoder/settings.json" }), try path.join(a, &.{ f.root, "peek/AGENTS.md" }), .{});
    try f.write("peek2/placeholder.txt", "x");
    try Io.Dir.cwd().symLink(std.testing.io, try path.join(a, &.{ f.root, "home/secret.md" }), try path.join(a, &.{ f.root, "peek2/AGENTS.md" }), .{});
    const bounded = try collectDetailed(a, std.testing.io, .{
        .user_root = try path.join(a, &.{ f.root, "home/.qoder" }),
        .cwd = try path.join(a, &.{ f.root, "ws" }),
        .add_dirs = &.{
            try path.join(a, &.{ f.root, "home/.qoder" }),
            try path.join(a, &.{ f.root, "home/.qoder/sub" }),
            try path.join(a, &.{ f.root, "peek" }),
            try path.join(a, &.{ f.root, "peek2" }),
        },
        .user = false,
        .project = true,
        .warnings = &f.warnings,
    });
    const btext = bounded.instructions.?;
    try std.testing.expect(std.mem.find(u8, btext, "SUB_OK") != null);
    try std.testing.expect(std.mem.find(u8, btext, "HOME_SECRET") == null);
    try std.testing.expect(std.mem.find(u8, btext, "FAKE") == null);

    // Invalid UTF-8 (failed read) must not be recorded in loaded_paths.
    try f.write("bad-utf8/AGENTS.md", "\xff\xfe");
    const bad = try collectDetailed(a, std.testing.io, .{
        .user_root = try path.join(a, &.{ f.root, "home/.qoder" }),
        .cwd = try path.join(a, &.{ f.root, "bad-utf8" }),
        .user = false,
        .project = true,
        .warnings = &f.warnings,
    });
    try std.testing.expectEqual(@as(usize, 0), bad.loaded_paths.len);
}

test "instructions: agentsMdExcludes patterns and symlink expansion" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();

    // Normalization, empty filtering, and nonexistent absolute directories.
    const basic = try resolveExcludePatterns(a, std.testing.io, &.{ "", "C:\\Users\\test\\AGENTS.md", "**/AGENTS.md", "/nonexistent-dir-zzz/AGENTS.md" });
    try std.testing.expectEqual(@as(usize, 3), basic.len);
    try std.testing.expectEqualStrings("C:/Users/test/AGENTS.md", basic[0]);
    try std.testing.expectEqualStrings("**/AGENTS.md", basic[1]);
    try std.testing.expectEqualStrings("/nonexistent-dir-zzz/AGENTS.md", basic[2]);

    // Matching semantics: exact, **, *, dot directories, backslash paths.
    try std.testing.expect(!isAgentsMdExcluded("/app/AGENTS.md", &.{}));
    try std.testing.expect(isAgentsMdExcluded("/app/AGENTS.md", &.{"/app/AGENTS.md"}));
    try std.testing.expect(isAgentsMdExcluded("/app/src/AGENTS.md", &.{"**/AGENTS.md"}));
    try std.testing.expect(!isAgentsMdExcluded("/app/README.md", &.{"**/AGENTS.md"}));
    try std.testing.expect(isAgentsMdExcluded("/app/.hidden/AGENTS.md", &.{"**/.hidden/AGENTS.md"}));
    try std.testing.expect(isAgentsMdExcluded("/app/.hidden/AGENTS.md", &.{"**/AGENTS.md"}));
    try std.testing.expect(isAgentsMdExcluded("/app/packages/sub/AGENTS.md", &.{"/app/packages/*/AGENTS.md"}));
    try std.testing.expect(!isAgentsMdExcluded("/app/packages/deep/sub/AGENTS.md", &.{"/app/packages/*/AGENTS.md"}));
    try std.testing.expect(isAgentsMdExcluded("C:\\app\\AGENTS.md", &.{"C:/app/AGENTS.md"}));

    // Symlink prefix expansion for both literal and glob patterns.
    try f.write("real/sub/AGENTS.md", "X\n");
    const real_dir = try path.join(a, &.{ f.root, "real" });
    const link_dir = try path.join(a, &.{ f.root, "link" });
    try Io.Dir.cwd().symLink(std.testing.io, real_dir, link_dir, .{});
    const link_exact = try path.join(a, &.{ link_dir, "sub/AGENTS.md" });
    const real_exact = try path.join(a, &.{ real_dir, "sub/AGENTS.md" });
    const expanded_exact = try resolveExcludePatterns(a, std.testing.io, &.{link_exact});
    try std.testing.expect(isAgentsMdExcluded(link_exact, expanded_exact));
    try std.testing.expect(isAgentsMdExcluded(real_exact, expanded_exact));

    const link_glob = try path.join(a, &.{ link_dir, "**/AGENTS.md" });
    const expanded_glob = try resolveExcludePatterns(a, std.testing.io, &.{link_glob});
    try std.testing.expect(isAgentsMdExcluded(real_exact, expanded_glob));
}

test "instructions: agentsMdExcludes filters project and local files but preserves user layer" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();

    try f.write("home/.qoder/AGENTS.md", "USER_GLOBAL\n");
    try f.write("home/.qoder/rules/u.md", "USER_RULE\n");
    try f.write("home/.qoder/rules/u-md.md", "---\ntrigger: model_decision\ndescription: user decision\n---\nUSER_DECISION\n");
    try f.write("repo/.git/HEAD", "");
    try f.write("repo/AGENTS.md", "ROOT_PROJ\n");
    try f.write("repo/AGENTS.local.md", "ROOT_LOCAL\n");
    try f.write("repo/sub/AGENTS.md", "SUB_PROJ\n");
    try f.write("repo/.qoder/rules/keep.md", "PROJ_RULE_KEEP\n");
    try f.write("repo/.qoder/rules/skip.md", "PROJ_RULE_SKIP\n");
    try f.write("repo/.qoder/rules/md-keep.md", "---\ntrigger: model_decision\ndescription: keep decision\n---\nKEEP\n");
    try f.write("repo/.qoder/rules/md-skip.md", "---\ntrigger: model_decision\ndescription: skip decision\n---\nSKIP\n");

    const user_root = try path.join(a, &.{ f.root, "home/.qoder" });
    const sub_cwd = try path.join(a, &.{ f.root, "repo/sub" });
    const root_agents = try path.join(a, &.{ f.root, "repo/AGENTS.md" });

    // Broad wildcard must still keep user AGENTS.md and user rules.
    const all_excluded = try collectDetailed(a, std.testing.io, .{
        .user_root = user_root,
        .cwd = sub_cwd,
        .agents_md_excludes = &.{"**/*.md"},
        .warnings = &f.warnings,
    });
    try std.testing.expect(std.mem.find(u8, all_excluded.instructions.?, "USER_GLOBAL") != null);
    try std.testing.expect(std.mem.find(u8, all_excluded.instructions.?, "USER_RULE") != null);
    try std.testing.expect(std.mem.find(u8, all_excluded.instructions.?, "ROOT_PROJ") == null);
    try std.testing.expect(std.mem.find(u8, all_excluded.instructions.?, "ROOT_LOCAL") == null);
    try std.testing.expect(std.mem.find(u8, all_excluded.instructions.?, "SUB_PROJ") == null);
    try std.testing.expect(std.mem.find(u8, all_excluded.instructions.?, "PROJ_RULE_KEEP") == null);
    try std.testing.expect(std.mem.find(u8, all_excluded.model_decision_rules.?, "user decision") != null);
    try std.testing.expect(std.mem.find(u8, all_excluded.model_decision_rules.?, "keep decision") == null);

    // Targeted excludes filter exact project AGENTS.md, local file, and matching project rules only.
    const targeted = try collectDetailed(a, std.testing.io, .{
        .user_root = user_root,
        .cwd = sub_cwd,
        .agents_md_excludes = &.{ root_agents, "**/AGENTS.local.md", "**/rules/*skip.md" },
        .warnings = &f.warnings,
    });
    try std.testing.expect(std.mem.find(u8, targeted.instructions.?, "USER_GLOBAL") != null);
    try std.testing.expect(std.mem.find(u8, targeted.instructions.?, "SUB_PROJ") != null);
    try std.testing.expect(std.mem.find(u8, targeted.instructions.?, "PROJ_RULE_KEEP") != null);
    try std.testing.expect(std.mem.find(u8, targeted.instructions.?, "ROOT_PROJ") == null);
    try std.testing.expect(std.mem.find(u8, targeted.instructions.?, "ROOT_LOCAL") == null);
    try std.testing.expect(std.mem.find(u8, targeted.instructions.?, "PROJ_RULE_SKIP") == null);
    try std.testing.expect(std.mem.find(u8, targeted.model_decision_rules.?, "keep decision") != null);
    try std.testing.expect(std.mem.find(u8, targeted.model_decision_rules.?, "skip decision") == null);
}

test "instructions: projectMessages hoists post-compact language reminders before summary" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const env_b = "<system-reminder>\n# Environment\n</system-reminder>\n";
    const date_b = "<system-reminder>\nToday's date is 2026-12-30.\n</system-reminder>\n";
    const sum_b = "This session is being continued from a previous conversation that ran out of context.\n\nSummary:\nS\n";
    const lang_b = try std.fmt.allocPrint(a, "{s}\n", .{try language_mod.render(a, "Chinese", false)});
    const msgs = [_]types.Message{.{
        .role = .user,
        .blocks = &.{
            .{ .text = .{ .text = env_b } },
            .{ .text = .{ .text = date_b } },
            .{ .text = .{ .text = sum_b } },
            .{ .text = .{ .text = lang_b } },
            .{ .text = .{ .text = "second" } },
        },
    }};
    const projected = try projectMessages(a, &msgs, .{});
    const out = projected[0].blocks;
    try std.testing.expectEqual(@as(usize, 5), out.len);
    try std.testing.expectEqualStrings(env_b, out[0].text.text);
    try std.testing.expectEqualStrings(date_b, out[1].text.text);
    try std.testing.expectEqualStrings(try language_mod.render(a, "Chinese", false), out[2].text.text);
    try std.testing.expectEqualStrings(sum_b, out[3].text.text);
    try std.testing.expectEqualStrings("second", out[4].text.text);

    // Also hoists when the language reminder is the final block (no trailing user prompt).
    const no_prompt = [_]types.Message{.{
        .role = .user,
        .blocks = &.{
            .{ .text = .{ .text = env_b } },
            .{ .text = .{ .text = sum_b } },
            .{ .text = .{ .text = lang_b } },
        },
    }};
    const projected2 = try projectMessages(a, &no_prompt, .{});
    const out2 = projected2[0].blocks;
    try std.testing.expectEqual(@as(usize, 3), out2.len);
    try std.testing.expectEqualStrings(try language_mod.render(a, "Chinese", false), out2[1].text.text);
    try std.testing.expectEqualStrings(sum_b, out2[2].text.text);
}

test "instructions: collectDetailed records loaded_files metadata and @import parents" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();

    try f.write("home/.qoder/AGENTS.md", "USER_DOC\n");
    try f.write("repo/.git/HEAD", "");
    try f.write("repo/AGENTS.md", "PROJ_DOC\n@./extra.md\n");
    try f.write("repo/extra.md", "EXTRA_DOC\n");
    try f.write("repo/AGENTS.local.md", "LOCAL_DOC\n");

    const user_root = try path.join(a, &.{ f.root, "home/.qoder" });
    const repo = try path.join(a, &.{ f.root, "repo" });
    const res = try collectDetailed(a, std.testing.io, .{
        .user_root = user_root,
        .cwd = repo,
        .warnings = &f.warnings,
    });
    try std.testing.expectEqual(@as(usize, 4), res.loaded_files.len);
    var saw_user = false;
    var saw_proj = false;
    var saw_import = false;
    var saw_local = false;
    for (res.loaded_files) |lf| {
        if (std.mem.endsWith(u8, lf.path, "home/.qoder/AGENTS.md")) {
            try std.testing.expectEqualStrings("User", lf.memory_type);
            try std.testing.expect(lf.parent_file_path == null);
            saw_user = true;
        } else if (std.mem.endsWith(u8, lf.path, "repo/AGENTS.md")) {
            try std.testing.expectEqualStrings("Project", lf.memory_type);
            try std.testing.expect(lf.parent_file_path == null);
            saw_proj = true;
        } else if (std.mem.endsWith(u8, lf.path, "repo/extra.md")) {
            try std.testing.expectEqualStrings("Project", lf.memory_type);
            try std.testing.expect(std.mem.endsWith(u8, lf.parent_file_path.?, "repo/AGENTS.md"));
            saw_import = true;
        } else if (std.mem.endsWith(u8, lf.path, "repo/AGENTS.local.md")) {
            try std.testing.expectEqualStrings("Local", lf.memory_type);
            try std.testing.expect(lf.parent_file_path == null);
            saw_local = true;
        }
    }
    try std.testing.expect(saw_user and saw_proj and saw_import and saw_local);
}
