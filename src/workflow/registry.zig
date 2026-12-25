//! Named workflow registry: discovers, validates, orders, and resolves project,
//! user, plugin (placeholder), and built-in workflows.
//!
//! Follows qodercli's `workflows/workflow-registry.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const types = @import("types.zig");
const parser = @import("parser.zig");
const storage = @import("storage.zig");
const cache_mod = @import("cache.zig");
const builtins = @import("builtins.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Source = enum {
    project,
    user,
    plugin,
    @"built-in",

    pub fn wireName(self: Source) []const u8 {
        return switch (self) {
            .project => "project",
            .user => "user",
            .plugin => "plugin",
            .@"built-in" => "built-in",
        };
    }

    pub fn toScriptSource(self: Source) storage.ScriptSource {
        return switch (self) {
            .project => .project,
            .user => .user,
            .plugin => .plugin,
            .@"built-in" => .@"built-in",
        };
    }
};

pub const DiagnosticKind = enum {
    invalid,
    shadowed,
};

pub const Diagnostic = struct {
    source: Source,
    kind: DiagnosticKind,
    script_path: ?[]const u8 = null,
    name: ?[]const u8 = null,
    message: []const u8,
};

pub const Entry = struct {
    name: []const u8,
    disable_model_invocation: bool = false,
    source: Source,
    script_path: ?[]const u8 = null,
    script_length: usize = 0,
    description: []const u8,
    title: ?[]const u8 = null,
    when_to_use: ?[]const u8 = null,
    phases: []const types.PhaseSeed = &.{},
    input_schema: ?json.Value = null,
    plugin_name: ?[]const u8 = null,
};

/// Reserved extension point for plugin-contributed workflows. zoder does not
/// load plugins yet; callers leave `plugin_workflows` empty until plugin
/// support is built.
pub const PluginSource = struct {
    plugin_name: []const u8,
    workflows: []const builtins.InlineDefinition = &.{},
    workflow_paths: []const []const u8 = &.{},
};

pub const Options = struct {
    /// Original project root (matches QC `getSessionArtifactProjectRoot()`).
    project_root: []const u8,
    /// Usually `.qoder`.
    config_dir_name: []const u8 = ".qoder",
    /// User configuration root (e.g. `~/.qoder` or `QODER_CONFIG_DIR`).
    user_root: []const u8,
    /// Controlled by `--setting-sources`.
    allow_project: bool = true,
    /// Controlled by `--setting-sources`.
    allow_user: bool = true,
    /// Built-in `deep-research` is only offered when `WebSearch` is available.
    web_search_available: bool = false,
    /// Reserved slot for future plugin workflows (empty today).
    plugin_workflows: []const PluginSource = &.{},
    /// Optional explicit built-in list (used by tests); null uses `builtins.built_in_workflows`
    /// gated by `web_search_available`.
    built_in_workflows: ?[]const builtins.InlineDefinition = null,
    /// Optional shared cache for file reads and `meta` parses.
    cache: ?*cache_mod.Cache = null,
};

pub const Resolved = struct {
    script: []const u8,
    source: Source,
    script_path: ?[]const u8 = null,
};

pub const ResolveResult = union(enum) {
    ok: Resolved,
    err: []const u8,
};

pub const ListResult = struct {
    entries: []const Entry,
    diagnostics: []const Diagnostic,
};

const Candidate = struct {
    entry: Entry,
    script: []const u8,
    script_path: ?[]const u8 = null,
};

pub const invalid_name_msg =
    "Workflow name may only contain letters, numbers, dot, underscore, dash, and colon";

pub fn projectWorkflowsDir(a: Allocator, project_root: []const u8, config_dir_name: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ project_root, config_dir_name, "workflows" });
}

pub fn userWorkflowsDir(a: Allocator, user_root: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ user_root, "workflows" });
}

/// Matches QC `/^[a-zA-Z0-9._:-]+$/`.
pub fn isValidWorkflowName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == ':' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

/// Lists all active workflows in precedence order (`project` > `user` > `plugin` > `built-in`)
/// along with any `invalid` or `shadowed` diagnostics.
pub fn listAvailable(gpa: Allocator, a: Allocator, io: Io, opts: Options) Allocator.Error!ListResult {
    const loaded = try loadCandidates(gpa, a, io, opts);
    const entries = try a.alloc(Entry, loaded.candidates.len);
    for (entries, loaded.candidates) |*dst, cand| dst.* = cand.entry;
    return .{
        .entries = entries,
        .diagnostics = loaded.diagnostics,
    };
}

/// Resolves a named workflow through the registry with QC's name rules and error wording.
pub fn resolve(gpa: Allocator, a: Allocator, io: Io, opts: Options, name: []const u8) Allocator.Error!ResolveResult {
    if (!isValidWorkflowName(name)) {
        return .{ .err = invalid_name_msg };
    }
    const loaded = try loadCandidates(gpa, a, io, opts);
    for (loaded.candidates) |cand| {
        if (std.mem.eql(u8, cand.entry.name, name)) {
            return .{ .ok = .{
                .script = cand.script,
                .source = cand.entry.source,
                .script_path = cand.script_path,
            } };
        }
    }

    // Built-in `deep-research` is withheld when WebSearch is unavailable; explain why
    // instead of reporting a generic not-found error.
    if (!opts.web_search_available and opts.built_in_workflows == null and
        std.mem.eql(u8, name, builtins.deep_research_name))
    {
        return .{ .err = builtins.deep_research_no_websearch_msg };
    }

    const proj_dir = try projectWorkflowsDir(a, opts.project_root, opts.config_dir_name);
    const usr_dir = try userWorkflowsDir(a, opts.user_root);
    if (loaded.diagnostics.len == 0) {
        return .{ .err = try std.fmt.allocPrint(a, "Workflow \"{s}\" not found in {s}, {s}.", .{ name, proj_dir, usr_dir }) };
    }
    var diag_parts: std.ArrayList([]const u8) = .empty;
    for (loaded.diagnostics) |d| {
        const label = d.script_path orelse d.name orelse d.source.wireName();
        try diag_parts.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ label, d.message }));
    }
    return .{ .err = try std.fmt.allocPrint(
        a,
        "Workflow \"{s}\" not found in {s}, {s}. Invalid workflow diagnostics: {s}",
        .{ name, proj_dir, usr_dir, try std.mem.join(a, "; ", diag_parts.items) },
    ) };
}

pub fn cloneEntry(a: Allocator, entry: Entry) Allocator.Error!Entry {
    const phases = try a.alloc(types.PhaseSeed, entry.phases.len);
    for (phases, entry.phases) |*dst, src| {
        dst.* = .{
            .title = try a.dupe(u8, src.title),
            .detail = if (src.detail) |d| try a.dupe(u8, d) else null,
            .model = if (src.model) |m| try a.dupe(u8, m) else null,
        };
    }
    return .{
        .name = try a.dupe(u8, entry.name),
        .disable_model_invocation = entry.disable_model_invocation,
        .source = entry.source,
        .script_path = if (entry.script_path) |p| try a.dupe(u8, p) else null,
        .script_length = entry.script_length,
        .description = try a.dupe(u8, entry.description),
        .title = if (entry.title) |t| try a.dupe(u8, t) else null,
        .when_to_use = if (entry.when_to_use) |w| try a.dupe(u8, w) else null,
        .phases = phases,
        .input_schema = if (entry.input_schema) |s| try json.clone(a, s) else null,
        .plugin_name = if (entry.plugin_name) |pn| try a.dupe(u8, pn) else null,
    };
}

// ---- internal loading -------------------------------------------------------

const LoadedCandidates = struct {
    candidates: []const Candidate,
    diagnostics: []const Diagnostic,
};

fn loadCandidates(gpa: Allocator, a: Allocator, io: Io, opts: Options) Allocator.Error!LoadedCandidates {
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    var groups: std.ArrayList([]const Candidate) = .empty;

    // 1. Project workflows (.qoder/workflows)
    var scanned_project_dir: ?[]const u8 = null;
    if (opts.allow_project and opts.project_root.len > 0) {
        const dir = try projectWorkflowsDir(a, opts.project_root, opts.config_dir_name);
        scanned_project_dir = std.fs.path.resolve(a, &.{dir}) catch dir;
        try groups.append(a, try loadFilesystemSource(gpa, a, io, opts, dir, .project, null, &diagnostics));
    }

    // 2. User workflows (~/.qoder/workflows) — skip if same directory as project (e.g. cwd == $HOME).
    if (opts.allow_user and opts.user_root.len > 0) {
        const dir = try userWorkflowsDir(a, opts.user_root);
        const resolved_user = std.fs.path.resolve(a, &.{dir}) catch dir;
        const same_as_project = if (scanned_project_dir) |pd| std.mem.eql(u8, pd, resolved_user) else false;
        if (!same_as_project) {
            try groups.append(a, try loadFilesystemSource(gpa, a, io, opts, dir, .user, null, &diagnostics));
        }
    }

    // 3. Plugin workflows (placeholder; empty until plugin loading exists)
    try loadPluginSources(gpa, a, io, opts, &groups, &diagnostics);

    // 4. Built-in workflows (`deep-research` only when WebSearch is available)
    try groups.append(a, try loadBuiltInSource(gpa, a, io, opts, &diagnostics));

    var candidates: std.ArrayList(Candidate) = .empty;
    var seen: std.StringHashMapUnmanaged(Entry) = .empty;
    for (groups.items) |group| {
        for (group) |cand| {
            if (seen.get(cand.entry.name)) |existing| {
                const cand_loc = try formatWorkflowLocation(a, cand.entry);
                const existing_loc = try formatWorkflowLocation(a, existing);
                try diagnostics.append(a, .{
                    .source = cand.entry.source,
                    .kind = .shadowed,
                    .script_path = cand.entry.script_path,
                    .name = cand.entry.name,
                    .message = try std.fmt.allocPrint(
                        a,
                        "Workflow \"{s}\" from {s} is shadowed by {s}.",
                        .{ cand.entry.name, cand_loc, existing_loc },
                    ),
                });
                continue;
            }
            try seen.put(a, cand.entry.name, cand.entry);
            try candidates.append(a, cand);
        }
    }
    return .{
        .candidates = candidates.items,
        .diagnostics = diagnostics.items,
    };
}

fn loadFilesystemSource(
    gpa: Allocator,
    a: Allocator,
    io: Io,
    opts: Options,
    workflows_dir: []const u8,
    source: Source,
    plugin_name: ?[]const u8,
    diagnostics: *std.ArrayList(Diagnostic),
) Allocator.Error![]const Candidate {
    var dir = Io.Dir.cwd().openDir(io, workflows_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => {
            try diagnostics.append(a, .{
                .source = source,
                .kind = .invalid,
                .script_path = workflows_dir,
                .name = plugin_name,
                .message = @errorName(err),
            });
            return &.{};
        },
    };
    defer dir.close(io);

    const DirItem = struct { name: []const u8, kind: Io.File.Kind };
    var items: std.ArrayList(DirItem) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const name_copy = try a.dupe(u8, entry.name);
        var kind = entry.kind;
        if (kind == .unknown) {
            const full = try std.fs.path.join(a, &.{ workflows_dir, name_copy });
            kind = (Io.Dir.cwd().statFile(io, full, .{}) catch continue).kind;
        }
        try items.append(a, .{ .name = name_copy, .kind = kind });
    }
    std.mem.sort(DirItem, items.items, {}, struct {
        fn less(_: void, x: DirItem, y: DirItem) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.less);

    var script_paths: std.ArrayList([]const u8) = .empty;
    for (items.items) |item| {
        const full = try std.fs.path.join(a, &.{ workflows_dir, item.name });
        if (item.kind == .file) {
            if (std.mem.endsWith(u8, item.name, ".js")) {
                try script_paths.append(a, full);
            }
        } else if (item.kind == .directory) {
            try script_paths.append(a, try std.fs.path.join(a, &.{ full, "workflow.js" }));
            try script_paths.append(a, try std.fs.path.join(a, &.{ full, "index.js" }));
        }
    }

    var candidates: std.ArrayList(Candidate) = .empty;
    for (script_paths.items) |sp| {
        const loaded = readScript(a, io, opts, sp) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => continue,
            error.ScriptTooLarge => {
                try diagnostics.append(a, .{
                    .source = source,
                    .kind = .invalid,
                    .script_path = sp,
                    .name = plugin_name,
                    .message = try std.fmt.allocPrint(a, "Script exceeds {d} bytes", .{types.max_script_bytes}),
                });
                continue;
            },
            else => {
                try diagnostics.append(a, .{
                    .source = source,
                    .kind = .invalid,
                    .script_path = sp,
                    .name = plugin_name,
                    .message = @errorName(err),
                });
                continue;
            },
        };
        if (try parseCandidate(gpa, a, io, opts, .{
            .source = source,
            .script = loaded.script,
            .script_path = loaded.script_path,
            .plugin_name = plugin_name,
        }, diagnostics)) |cand| {
            try candidates.append(a, cand);
        }
    }
    return candidates.items;
}

/// Plugin workflow loading slot (between `user` and `built-in`).
/// zoder does not load plugins yet, so `opts.plugin_workflows` is normally empty;
/// when populated programmatically or by future plugin support, each plugin is
/// sorted by `plugin_name` and its entries are namespaced as `<plugin>:<name>`.
fn loadPluginSources(
    gpa: Allocator,
    a: Allocator,
    io: Io,
    opts: Options,
    groups: *std.ArrayList([]const Candidate),
    diagnostics: *std.ArrayList(Diagnostic),
) Allocator.Error!void {
    if (opts.plugin_workflows.len == 0) return;
    const sorted = try a.dupe(PluginSource, opts.plugin_workflows);
    std.mem.sort(PluginSource, sorted, {}, struct {
        fn less(_: void, x: PluginSource, y: PluginSource) bool {
            return std.mem.order(u8, x.plugin_name, y.plugin_name) == .lt;
        }
    }.less);
    for (sorted) |plugin| {
        var candidates: std.ArrayList(Candidate) = .empty;
        for (plugin.workflows) |wf| {
            if (try parseCandidate(gpa, a, io, opts, .{
                .source = .plugin,
                .script = wf.script,
                .script_path = wf.script_path,
                .source_id = wf.source_id,
                .disable_model_invocation = wf.disable_model_invocation,
                .plugin_name = plugin.plugin_name,
            }, diagnostics)) |cand| {
                try candidates.append(a, cand);
            }
        }
        for (plugin.workflow_paths) |wp| {
            const st = Io.Dir.cwd().statFile(io, wp, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => {
                    try diagnostics.append(a, .{
                        .source = .plugin,
                        .kind = .invalid,
                        .script_path = wp,
                        .name = plugin.plugin_name,
                        .message = @errorName(err),
                    });
                    continue;
                },
            };
            if (st.kind == .directory) {
                try candidates.appendSlice(a, try loadFilesystemSource(gpa, a, io, opts, wp, .plugin, plugin.plugin_name, diagnostics));
            } else if (st.kind == .file) {
                if (!std.mem.endsWith(u8, wp, ".js")) {
                    try diagnostics.append(a, .{
                        .source = .plugin,
                        .kind = .invalid,
                        .script_path = wp,
                        .name = plugin.plugin_name,
                        .message = "Workflow file must use a .js extension",
                    });
                    continue;
                }
                const loaded = readScript(a, io, opts, wp) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ScriptTooLarge => {
                        try diagnostics.append(a, .{
                            .source = .plugin,
                            .kind = .invalid,
                            .script_path = wp,
                            .name = plugin.plugin_name,
                            .message = try std.fmt.allocPrint(a, "Script exceeds {d} bytes", .{types.max_script_bytes}),
                        });
                        continue;
                    },
                    else => {
                        try diagnostics.append(a, .{
                            .source = .plugin,
                            .kind = .invalid,
                            .script_path = wp,
                            .name = plugin.plugin_name,
                            .message = @errorName(err),
                        });
                        continue;
                    },
                };
                if (try parseCandidate(gpa, a, io, opts, .{
                    .source = .plugin,
                    .script = loaded.script,
                    .script_path = loaded.script_path,
                    .plugin_name = plugin.plugin_name,
                }, diagnostics)) |cand| {
                    try candidates.append(a, cand);
                }
            }
        }
        try groups.append(a, candidates.items);
    }
}

fn loadBuiltInSource(
    gpa: Allocator,
    a: Allocator,
    io: Io,
    opts: Options,
    diagnostics: *std.ArrayList(Diagnostic),
) Allocator.Error![]const Candidate {
    const list: []const builtins.InlineDefinition = if (opts.built_in_workflows) |explicit|
        explicit
    else if (opts.web_search_available)
        &builtins.built_in_workflows
    else
        &.{};

    var candidates: std.ArrayList(Candidate) = .empty;
    for (list) |wf| {
        if (try parseCandidate(gpa, a, io, opts, .{
            .source = .@"built-in",
            .script = wf.script,
            .script_path = wf.script_path,
            .source_id = wf.source_id,
            .disable_model_invocation = wf.disable_model_invocation,
        }, diagnostics)) |cand| {
            try candidates.append(a, cand);
        }
    }
    return candidates.items;
}

fn readScript(a: Allocator, io: Io, opts: Options, script_path: []const u8) !storage.ScriptFile {
    if (opts.cache) |cache| {
        return cache.readScriptFileCached(a, io, script_path, opts.project_root);
    }
    return storage.readScriptFile(a, io, script_path, opts.project_root);
}

const ParseParams = struct {
    source: Source,
    script: []const u8,
    script_path: ?[]const u8 = null,
    source_id: ?[]const u8 = null,
    disable_model_invocation: bool = false,
    plugin_name: ?[]const u8 = null,
};

fn parseCandidate(
    gpa: Allocator,
    a: Allocator,
    io: Io,
    opts: Options,
    params: ParseParams,
    diagnostics: *std.ArrayList(Diagnostic),
) Allocator.Error!?Candidate {
    const meta: types.WorkflowMeta = if (opts.cache) |cache|
        switch (try cache.parseMetaCached(gpa, a, io, params.script)) {
            .ok => |m| m,
            .err => |msg| {
                try diagnostics.append(a, .{
                    .source = params.source,
                    .kind = .invalid,
                    .script_path = params.script_path orelse params.source_id,
                    .name = params.plugin_name,
                    .message = msg,
                });
                return null;
            },
        }
    else switch (try parser.parseWorkflowScript(gpa, a, params.script, .{
        .include_source_context = false,
        .validate_schema = cache_mod.schemaValidateDef(),
        .io = io,
    })) {
        .ok => |p| p.meta,
        .err => |msg| {
            try diagnostics.append(a, .{
                .source = params.source,
                .kind = .invalid,
                .script_path = params.script_path orelse params.source_id,
                .name = params.plugin_name,
                .message = msg,
            });
            return null;
        },
    };

    const name = if (params.source == .plugin and params.plugin_name != null)
        try std.fmt.allocPrint(a, "{s}:{s}", .{ params.plugin_name.?, meta.name })
    else
        meta.name;

    return .{
        .script = params.script,
        .script_path = params.script_path,
        .entry = .{
            .name = name,
            .disable_model_invocation = params.disable_model_invocation,
            .source = params.source,
            .script_path = params.script_path,
            .script_length = params.script.len,
            .description = meta.description,
            .title = meta.title,
            .when_to_use = meta.when_to_use,
            .phases = meta.phases,
            .input_schema = meta.input_schema,
            .plugin_name = params.plugin_name,
        },
    };
}

fn formatWorkflowLocation(a: Allocator, entry: Entry) Allocator.Error![]const u8 {
    const src = if (entry.source == .plugin and entry.plugin_name != null)
        try std.fmt.allocPrint(a, "plugin:{s}", .{entry.plugin_name.?})
    else
        entry.source.wireName();
    if (entry.script_path) |sp| {
        return std.fmt.allocPrint(a, "{s} ({s})", .{ src, sp });
    }
    return src;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn writeTestFile(a: Allocator, root: []const u8, rel: []const u8, data: []const u8) !void {
    const full = try std.fs.path.join(a, &.{ root, rel });
    if (std.fs.path.dirname(full)) |parent| {
        try Io.Dir.cwd().createDirPath(testing.io, parent);
    }
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = full, .data = data });
}

test "workflow registry: precedence, shadowing, invalid files, setting-sources, and deep-research gate" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);

    const project = try std.fs.path.join(a, &.{ root, "project" });
    const user_root = try std.fs.path.join(a, &.{ root, "home", ".qoder" });

    // Project and user both define `audit`; project wins and user is shadowed.
    try writeTestFile(a, root, "project/.qoder/workflows/audit.js",
        \\export const meta = {
        \\  name: "audit",
        \\  description: "Project audit",
        \\  inputSchema: { type: "object", required: ["scope"], properties: { scope: { type: "string" } } }
        \\};
        \\return { from: "project", args };
    );
    try writeTestFile(a, root, "home/.qoder/workflows/audit.js",
        \\export const meta = { name: "audit", description: "User audit" };
        \\return { from: "user" };
    );
    // Directory entry: workflow.js wins over index.js.
    try writeTestFile(a, root, "project/.qoder/workflows/dir-wf/workflow.js",
        \\export const meta = { name: "dir-wf", description: "From workflow.js" };
        \\return "workflow.js";
    );
    try writeTestFile(a, root, "project/.qoder/workflows/dir-wf/index.js",
        \\export const meta = { name: "dir-wf", description: "From index.js" };
        \\return "index.js";
    );
    // Invalid project file falls back to valid user file with diagnostic.
    try writeTestFile(a, root, "project/.qoder/workflows/broken.js", "const noMeta = 1;");
    try writeTestFile(a, root, "home/.qoder/workflows/user-only.js",
        \\export const meta = { name: "user-only", description: "Only in user" };
        \\return "user-only";
    );
    // Dotfile ignored.
    try writeTestFile(a, root, "project/.qoder/workflows/.hidden.js",
        \\export const meta = { name: "hidden", description: "Hidden" };
    );

    var cache = cache_mod.Cache.init(testing.allocator);
    defer cache.deinit();

    const opts: Options = .{
        .project_root = project,
        .user_root = user_root,
        .cache = &cache,
    };
    const listed = try listAvailable(testing.allocator, a, testing.io, opts);
    try testing.expectEqual(@as(usize, 3), listed.entries.len);
    try testing.expectEqualStrings("audit", listed.entries[0].name);
    try testing.expectEqual(Source.project, listed.entries[0].source);
    try testing.expect(listed.entries[0].input_schema != null);
    try testing.expectEqualStrings("dir-wf", listed.entries[1].name);
    try testing.expectEqualStrings("From workflow.js", listed.entries[1].description);
    try testing.expectEqualStrings("user-only", listed.entries[2].name);
    try testing.expectEqual(Source.user, listed.entries[2].source);

    // Expect 1 invalid (broken.js) and 2 shadowed (index.js + user audit.js).
    var invalid_count: usize = 0;
    var shadowed_count: usize = 0;
    for (listed.diagnostics) |d| switch (d.kind) {
        .invalid => invalid_count += 1,
        .shadowed => shadowed_count += 1,
    };
    try testing.expectEqual(@as(usize, 1), invalid_count);
    try testing.expectEqual(@as(usize, 2), shadowed_count);

    // Invalid name rejected.
    const bad_name = try resolve(testing.allocator, a, testing.io, opts, "bad name!");
    try testing.expectEqualStrings(invalid_name_msg, bad_name.err);

    // Not-found includes directories and diagnostics.
    const missing = try resolve(testing.allocator, a, testing.io, opts, "no-such");
    try testing.expect(std.mem.find(u8, missing.err, "Workflow \"no-such\" not found in ") != null);
    try testing.expect(std.mem.find(u8, missing.err, "Invalid workflow diagnostics:") != null);

    // `deep-research` without WebSearch explains why it is missing.
    const dr_missing = try resolve(testing.allocator, a, testing.io, opts, "deep-research");
    try testing.expectEqualStrings(builtins.deep_research_no_websearch_msg, dr_missing.err);

    // With WebSearch available, `deep-research` is listed and resolvable.
    var with_ws = opts;
    with_ws.web_search_available = true;
    const listed_ws = try listAvailable(testing.allocator, a, testing.io, with_ws);
    try testing.expectEqual(@as(usize, 4), listed_ws.entries.len);
    try testing.expectEqualStrings("deep-research", listed_ws.entries[3].name);
    try testing.expect(listed_ws.entries[3].disable_model_invocation);
    const dr_ok = try resolve(testing.allocator, a, testing.io, with_ws, "deep-research");
    try testing.expectEqual(Source.@"built-in", dr_ok.ok.source);

    // `--setting-sources user` omits project workflows so user's `audit` wins.
    var user_only = opts;
    user_only.allow_project = false;
    const resolved_user = try resolve(testing.allocator, a, testing.io, user_only, "audit");
    try testing.expectEqual(Source.user, resolved_user.ok.source);
    try testing.expect(std.mem.find(u8, resolved_user.ok.script, "User audit") != null);

    // When project and user workflows point at the same directory (e.g. cwd == $HOME),
    // do not scan it twice or emit self-shadowed diagnostics.
    const same_dir_opts: Options = .{
        .project_root = try std.fs.path.join(a, &.{ root, "home" }),
        .user_root = user_root,
        .cache = &cache,
    };
    const same_listed = try listAvailable(testing.allocator, a, testing.io, same_dir_opts);
    try testing.expectEqual(@as(usize, 2), same_listed.entries.len);
    try testing.expectEqual(@as(usize, 0), same_listed.diagnostics.len);
}
