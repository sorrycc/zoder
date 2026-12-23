//! On-demand (JIT) instruction loading: takes an accessed file path, discovers
//! newly applicable instructions (conditional `.qoder/rules` files now, and
//! subdirectory `AGENTS.md` files in C3), deduplicates them across the session,
//! respects Read deny rules and byte budgets, and reconciles them across
//! compaction and `--resume`.
//!
//! Follows QC `tools/jit-context.ts`, `utils/memoryDiscovery.ts`,
//! `attachments/generators/memory-generators.ts` and
//! `attachments/models/memory-attachments.ts`.

const std = @import("std");
const builtin = @import("builtin");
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
    /// Reserved for C3 (subdirectory AGENTS.md).
    agents_md,
};

pub const Candidate = struct {
    /// Display path shown in `Memory: <path>:`.
    path: []const u8,
    kind: Kind,
};

pub const Options = struct {
    user_root: []const u8,
    /// Name of the project configuration directory (usually `.qoder`).
    config_dir_name: []const u8 = ".qoder",
    user: bool = true,
    project: bool = true,
    /// Optional permission engine and scope for Read-deny checks.
    engine: ?*Engine = null,
    scope: ?*c.Scope = null,
};

const LoadedItem = struct {
    path: []const u8,
    real_path: []const u8,
    kind: Kind,
};

const memory_prefix = "Memory: ";
const reminder_open = "<system-reminder>";
const reminder_close = "</system-reminder>";

/// Tracks on-demand instructions discovered during a session.
pub const Tracker = struct {
    gpa: Allocator,
    io: Io,
    /// Owns stored path strings for the session.
    arena: std.heap.ArenaAllocator,
    opts: Options,
    /// Canonical paths loaded at startup (AGENTS.md, always-on rules, @imports).
    startup_seen: std.StringHashMapUnmanaged(void) = .empty,
    /// All on-demand items discovered in this session, in discovery order.
    loaded: std.ArrayList(LoadedItem) = .empty,
    /// Canonical paths already in `loaded` (or skipped as empty).
    loaded_set: std.StringHashMapUnmanaged(void) = .empty,
    /// Indices into `loaded` waiting to be emitted by `drain`.
    pending: std.ArrayList(usize) = .empty,
    /// Bytes consumed from `instructions.rule_total_budget` at startup.
    startup_rule_bytes: usize = 0,
    /// Current bytes consumed from `instructions.rule_total_budget`.
    rule_bytes_used: usize = 0,

    pub fn init(gpa: Allocator, io: Io, opts: Options) Tracker {
        return .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .opts = opts,
        };
    }

    pub fn deinit(t: *Tracker) void {
        t.startup_seen.deinit(t.gpa);
        t.loaded.deinit(t.gpa);
        t.loaded_set.deinit(t.gpa);
        t.pending.deinit(t.gpa);
        t.arena.deinit();
    }

    /// Seeds startup-loaded canonical paths and rule bytes so JIT never
    /// duplicates startup files and shares the remaining rule budget.
    pub fn seedStartup(t: *Tracker, loaded_paths: []const []const u8, rule_bytes_used: usize) Allocator.Error!void {
        const a = t.arena.allocator();
        for (loaded_paths) |p| {
            const owned = try a.dupe(u8, p);
            try t.startup_seen.put(t.gpa, owned, {});
        }
        t.startup_rule_bytes = rule_bytes_used;
        t.rule_bytes_used = rule_bytes_used;
    }

    /// Inspects `accessed_path` (absolute) within `workspace_roots` and queues
    /// any newly matching on-demand instructions for the next `drain` call.
    pub fn noteAccess(t: *Tracker, accessed_path: []const u8, workspace_roots: []const []const u8) Allocator.Error!void {
        if (accessed_path.len == 0 or !fs_path.isAbsolute(accessed_path)) return;
        var scratch: std.heap.ArenaAllocator = .init(t.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        const best_root = findBestRoot(accessed_path, workspace_roots) orelse return;
        var candidates: std.ArrayList(Candidate) = .empty;
        try t.collectMatchingRules(a, accessed_path, best_root, &candidates);
        // C3 hooks subdirectory AGENTS.md collection here into `candidates`.

        for (candidates.items) |cand| {
            const real = Io.Dir.cwd().realPathFileAlloc(t.io, cand.path, a) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => cand.path,
            };
            if (t.startup_seen.contains(real) or t.loaded_set.contains(real)) continue;
            if (try t.isReadDenied(a, cand.path)) continue;

            const raw = readUtf8(a, t.io, cand.path) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const body = if (cand.kind == .rule) instructions.stripRuleFrontmatter(raw) else raw;
            const owned_real = try t.arena.allocator().dupe(u8, real);
            try t.loaded_set.put(t.gpa, owned_real, {});
            if (util.trimSpace(body).len == 0) continue;

            const owned_path = try t.arena.allocator().dupe(u8, cand.path);
            const idx = t.loaded.items.len;
            try t.loaded.append(t.gpa, .{ .path = owned_path, .real_path = owned_real, .kind = cand.kind });
            try t.pending.append(t.gpa, idx);
        }
    }

    /// Returns a `<system-reminder>` block containing newly discovered
    /// instructions since the previous drain, or null when there are none.
    pub fn drain(t: *Tracker, a: Allocator) Allocator.Error!?[]const u8 {
        if (t.pending.items.len == 0) return null;
        defer t.pending.clearRetainingCapacity();

        var sections: std.ArrayList([]const u8) = .empty;
        for (t.pending.items) |idx| {
            const item = t.loaded.items[idx];
            if (try t.renderItem(a, item, &t.rule_bytes_used)) |section| {
                try sections.append(a, section);
            }
        }
        return wrapReminder(a, sections.items);
    }

    /// Restores previously disclosed startup and on-demand instruction paths
    /// from a resumed session's active transcript entries so they are neither
    /// repeated nor forgotten if a later compaction runs, and startup rule
    /// budget consumption is preserved.
    pub fn restoreFromEntries(t: *Tracker, entries: []const c.Entry) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(t.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        // Seed startup paths and startup rule bytes from the leading context block.
        if (entries.len > 0 and entries[0].message.role == .user) {
            var startup_paths: std.ArrayList([]const u8) = .empty;
            try extractStartupPathsFromMessage(a, entries[0].message, &startup_paths);
            var startup_bytes: usize = 0;
            for (startup_paths.items) |p| {
                const real = Io.Dir.cwd().realPathFileAlloc(t.io, p, a) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => p,
                };
                if (!t.startup_seen.contains(real)) {
                    const owned_real = try t.arena.allocator().dupe(u8, real);
                    try t.startup_seen.put(t.gpa, owned_real, {});
                    if (classifyPath(t.opts, p) == .rule) {
                        const raw = readUtf8(a, t.io, p) catch continue;
                        const body = util.trimSpace(instructions.stripRuleFrontmatter(raw));
                        startup_bytes += @min(body.len, instructions.rule_file_budget);
                    }
                }
            }
            if (startup_bytes > instructions.rule_total_budget) startup_bytes = instructions.rule_total_budget;
            if (startup_bytes > t.startup_rule_bytes) {
                t.startup_rule_bytes = startup_bytes;
                if (t.rule_bytes_used < startup_bytes) t.rule_bytes_used = startup_bytes;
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
            if (t.startup_seen.contains(real) or t.loaded_set.contains(real)) continue;
            const owned_real = try t.arena.allocator().dupe(u8, real);
            const owned_path = try t.arena.allocator().dupe(u8, p);
            try t.loaded_set.put(t.gpa, owned_real, {});
            try t.loaded.append(t.gpa, .{ .path = owned_path, .real_path = owned_real, .kind = classifyPath(t.opts, p) });
        }
    }

    /// Reconciles loaded on-demand instructions against `surviving` post-compact
    /// messages. Rules still present in the preserved tail are skipped; rules
    /// summarized away are re-read and returned in one `<system-reminder>` block.
    pub fn reconcileAfterCompact(t: *Tracker, a: Allocator, surviving: []const types.Message) Allocator.Error!?[]const u8 {
        // Any pending items are reconciled directly below against `surviving`.
        t.pending.clearRetainingCapacity();
        if (t.loaded.items.len == 0) return null;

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

        // Recompute rule bytes against the surviving + re-emitted set.
        var used = t.startup_rule_bytes;
        for (t.loaded.items) |item| {
            if (item.kind == .rule and surviving_set.contains(item.real_path)) {
                const raw = readUtf8(a, t.io, item.path) catch continue;
                const body = instructions.stripRuleFrontmatter(raw);
                used += @min(body.len, instructions.rule_file_budget);
            }
        }
        if (used > instructions.rule_total_budget) used = instructions.rule_total_budget;

        var sections: std.ArrayList([]const u8) = .empty;
        for (t.loaded.items) |item| {
            if (surviving_set.contains(item.real_path)) continue;
            if (try t.isReadDenied(a, item.path)) continue;
            if (try t.renderItem(a, item, &used)) |section| {
                try sections.append(a, section);
            }
        }
        t.rule_bytes_used = used;
        return wrapReminder(a, sections.items);
    }

    // ---- collectors ---------------------------------------------------------

    fn collectMatchingRules(
        t: *const Tracker,
        a: Allocator,
        accessed_path: []const u8,
        best_root: []const u8,
        out: *std.ArrayList(Candidate),
    ) Allocator.Error!void {
        if (t.opts.project) {
            const ceiling = try instructions.gitRoot(a, t.io, best_root) orelse best_root;
            const proj_rules_dir = try fs_path.join(a, &.{ ceiling, t.opts.config_dir_name, instructions.rules_dir_name });
            try collectConditionalRulesFromDir(a, t.io, proj_rules_dir, ceiling, accessed_path, out);
        }
        if (t.opts.user) {
            const user_rules_dir = try fs_path.join(a, &.{ t.opts.user_root, instructions.rules_dir_name });
            try collectConditionalRulesFromDir(a, t.io, user_rules_dir, best_root, accessed_path, out);
        }
    }

    fn renderItem(t: *const Tracker, a: Allocator, item: LoadedItem, rule_bytes_used: *usize) Allocator.Error!?[]const u8 {
        const raw = readUtf8(a, t.io, item.path) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const content = if (item.kind == .rule) instructions.stripRuleFrontmatter(raw) else raw;
        if (util.trimSpace(content).len == 0) return null;

        const body = if (item.kind == .rule)
            try applyRuleBudget(a, item.path, content, rule_bytes_used)
        else
            content;
        if (body.len == 0) return null;

        return try std.fmt.allocPrint(a, "{s}{s}:\n\n{s}", .{ memory_prefix, item.path, body });
    }

    fn isReadDenied(t: *const Tracker, a: Allocator, file_path: []const u8) Allocator.Error!bool {
        const engine = t.opts.engine orelse return false;
        const scope = t.opts.scope orelse return false;
        const access = Engine.Access.init(engine, scope);
        defer access.deinit();
        const facts = try permission_paths.resolve(a, t.io, file_path);
        return (try access.read(a, facts)) == .denied;
    }
};

fn collectConditionalRulesFromDir(
    a: Allocator,
    io: Io,
    rules_dir: []const u8,
    glob_base_dir: []const u8,
    accessed_path: []const u8,
    out: *std.ArrayList(Candidate),
) Allocator.Error!void {
    for (try instructions.collectRuleFiles(a, io, rules_dir, null)) |rule_file| {
        const meta = try instructions.readRuleMeta(a, io, rule_file, null) orelse continue;
        if (meta.trigger != .glob or meta.globs.len == 0) continue;
        if (try instructions.globsMatchTarget(a, meta.globs, glob_base_dir, accessed_path)) {
            try out.append(a, .{ .path = rule_file, .kind = .rule });
        }
    }
}

fn applyRuleBudget(a: Allocator, file_path: []const u8, content: []const u8, used: *usize) Allocator.Error![]const u8 {
    const remaining = instructions.rule_total_budget -| used.*;
    const limit = @min(instructions.rule_file_budget, remaining);
    if (content.len <= limit) {
        used.* += content.len;
        return content;
    }
    const kept = std.mem.trimEnd(u8, util.cutUtf8(content, limit), " \t\r\n");
    used.* += kept.len;
    if (kept.len == 0) return instructions.formatReadHint(a, file_path, false);
    return std.fmt.allocPrint(a, "{s}\n\n{s}", .{ kept, try instructions.formatReadHint(a, file_path, true) });
}

fn wrapReminder(a: Allocator, sections: []const []const u8) Allocator.Error!?[]const u8 {
    if (sections.len == 0) return null;
    const joined = try std.mem.join(a, "\n\n", sections);
    return try std.fmt.allocPrint(a, "{s}\n{s}\n{s}", .{ reminder_open, joined, reminder_close });
}

fn readUtf8(a: Allocator, io: Io, file_path: []const u8) ![]const u8 {
    const text = try Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(instructions.max_file_bytes));
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    return text;
}

/// Deepest root in `roots` that contains `target` (or equals it).
fn findBestRoot(target: []const u8, roots: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (roots) |root| {
        if (!isSubpath(root, target)) continue;
        if (best == null or root.len > best.?.len) best = root;
    }
    return best;
}

fn isSubpath(root_raw: []const u8, target: []const u8) bool {
    const root = std.mem.trimEnd(u8, root_raw, "/");
    if (root.len == 0) return target.len > 0 and target[0] == '/';
    if (target.len < root.len) return false;
    const match_prefix = if (builtin.os.tag.isDarwin())
        std.ascii.startsWithIgnoreCase(target, root)
    else
        std.mem.startsWith(u8, target, root);
    if (!match_prefix) return false;
    return target.len == root.len or target[root.len] == '/';
}

fn classifyPath(opts: Options, file_path: []const u8) Kind {
    const ext = fs_path.extension(file_path);
    if (!std.mem.eql(u8, ext, ".md") and !std.mem.eql(u8, ext, ".mdc")) return .agents_md;
    if (isSubpath(opts.user_root, file_path)) {
        const sub = file_path[std.mem.trimEnd(u8, opts.user_root, "/").len..];
        if (std.mem.startsWith(u8, sub, "/" ++ instructions.rules_dir_name ++ "/")) return .rule;
    }
    // 64 Unicode codepoints (max config_dir_name) can take up to 256 UTF-8 bytes.
    var marker_buf: [300]u8 = undefined;
    const marker = std.fmt.bufPrint(&marker_buf, "/{s}/{s}/", .{ opts.config_dir_name, instructions.rules_dir_name }) catch return .agents_md;
    if (std.mem.find(u8, file_path, marker) != null) return .rule;
    return .agents_md;
}

const contents_prefix = "Contents of ";

fn extractStartupPathsFromMessage(a: Allocator, m: types.Message, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    for (m.blocks) |b| if (b == .text) {
        const text = b.text.text;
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
                if (std.mem.startsWith(u8, line, contents_prefix)) {
                    const rest = line[contents_prefix.len..];
                    if (std.mem.find(u8, rest, " (")) |sp| {
                        const candidate = rest[0..sp];
                        if (candidate.len > 0 and candidate[0] == '/' and std.mem.endsWith(u8, line, "):")) {
                            try out.append(a, candidate);
                        }
                    }
                }
                if (nl == inner.len) break;
                i = nl + 1;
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
    const json = @import("../base/json.zig");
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
    try tracker.seedStartup(&.{}, 10 * 1024);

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
