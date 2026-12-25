//! Workflow artifact paths and durable JSON storage.
//!
//! Follows qodercli's `workflows/workflow-storage.ts` and
//! `services/sessionArtifactRoots.ts`. Files live under
//! `<projectRoot>/<config_dir_name>/sessions/<sessionId>/workflows/` in the
//! same layout and JSON schema as QC so either program can read or resume
//! the other's runs.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const ScriptSource = enum {
    @"inline",
    path,
    @"built-in",
    plugin,
    project,
    user,

    pub fn wireName(self: ScriptSource) []const u8 {
        return switch (self) {
            .@"inline" => "inline",
            .path => "path",
            .@"built-in" => "built-in",
            .plugin => "plugin",
            .project => "project",
            .user => "user",
        };
    }

    pub fn parse(s: []const u8) ScriptSource {
        if (std.mem.eql(u8, s, "inline")) return .@"inline";
        if (std.mem.eql(u8, s, "path")) return .path;
        if (std.mem.eql(u8, s, "built-in")) return .@"built-in";
        if (std.mem.eql(u8, s, "plugin")) return .plugin;
        if (std.mem.eql(u8, s, "project")) return .project;
        if (std.mem.eql(u8, s, "user")) return .user;
        return .path;
    }
};

pub const RunStatus = enum {
    running,
    completed,
    failed,
    killed,

    pub fn wireName(self: RunStatus) []const u8 {
        return @tagName(self);
    }

    pub fn parse(s: []const u8) ?RunStatus {
        if (std.mem.eql(u8, s, "running")) return .running;
        if (std.mem.eql(u8, s, "completed")) return .completed;
        if (std.mem.eql(u8, s, "failed")) return .failed;
        if (std.mem.eql(u8, s, "killed")) return .killed;
        return null;
    }
};

pub const AgentIndex = struct {
    index: usize,
    label: []const u8,
    phase_index: ?usize = null,
    phase_title: ?[]const u8 = null,
    journal_key: ?[]const u8 = null,
    agent_id: ?[]const u8 = null,
    agent_type: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?types.AgentEffort = null,
    state: types.AgentProgressState,
    cached: ?bool = null,
    skipped: ?bool = null,
    attempts: ?u32 = null,
    output_path: ?[]const u8 = null,
    transcript_path: ?[]const u8 = null,
    attempt_transcript_paths: []const []const u8 = &.{},
    updated_at: []const u8,
};

pub const RunManifest = struct {
    run_id: []const u8,
    resumed_from_run_id: ?[]const u8 = null,
    workflow_name: []const u8,
    script_path: []const u8,
    source: ScriptSource,
    args: ?json.Value = null,
    meta: types.WorkflowMeta,
    created_at: []const u8,
    updated_at: []const u8,
    status: RunStatus,
    output_path: ?[]const u8 = null,
    agents: ?[]const AgentIndex = null,
};

pub const RunSnapshot = struct {
    session_id: []const u8,
    run_id: []const u8,
    task_id: []const u8,
    workflow_name: []const u8,
    title: ?[]const u8 = null,
    summary: []const u8,
    status: RunStatus,
    start_time: i64,
    end_time: i64,
    script_path: []const u8,
    transcript_dir: []const u8,
    output_path: ?[]const u8 = null,
    args: ?json.Value = null,
    phases: []const types.PhaseSeed = &.{},
    progress: []const types.ProgressItem = &.{},
    agent_count: usize = 0,
    total_tokens: u64 = 0,
    total_tool_calls: u64 = 0,
    logs: []const []const u8 = &.{},
    result: ?json.Value = null,
    error_message: ?[]const u8 = null,
};

// ---- paths ------------------------------------------------------------------

pub fn sessionDir(a: Allocator, project_root: []const u8, config_dir_name: []const u8, session_id: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ project_root, config_dir_name, "sessions", session_id, "workflows" });
}

pub fn transcriptDir(a: Allocator, project_root: []const u8, config_dir_name: []const u8, session_id: []const u8, run_id: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ try sessionDir(a, project_root, config_dir_name, session_id), "runs", run_id });
}

pub fn scriptsDir(a: Allocator, project_root: []const u8, config_dir_name: []const u8, session_id: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ try sessionDir(a, project_root, config_dir_name, session_id), "scripts" });
}

pub fn outputPath(a: Allocator, project_root: []const u8, config_dir_name: []const u8, session_id: []const u8, run_id: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ try transcriptDir(a, project_root, config_dir_name, session_id, run_id), "output.json" });
}

pub fn manifestPath(a: Allocator, project_root: []const u8, config_dir_name: []const u8, session_id: []const u8, run_id: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ try transcriptDir(a, project_root, config_dir_name, session_id, run_id), "manifest.json" });
}

pub fn snapshotPath(a: Allocator, project_root: []const u8, config_dir_name: []const u8, session_id: []const u8, run_id: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ try transcriptDir(a, project_root, config_dir_name, session_id, run_id), "snapshot.json" });
}

pub fn journalPath(a: Allocator, project_root: []const u8, config_dir_name: []const u8, session_id: []const u8, run_id: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ try transcriptDir(a, project_root, config_dir_name, session_id, run_id), "journal.jsonl" });
}

pub fn slugifyWorkflowName(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_dash = true; // trims leading dashes
    for (name) |ch| {
        const lower = std.ascii.toLower(ch);
        if (std.ascii.isAlphanumeric(lower)) {
            try out.append(a, lower);
            in_dash = false;
        } else if (!in_dash) {
            try out.append(a, '-');
            in_dash = true;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') {
        out.shrinkRetainingCapacity(out.items.len - 1);
    }
    if (out.items.len == 0) return try a.dupe(u8, "workflow");
    return out.items;
}

/// Resolves the project root where an existing workflow run lives, checking
/// `project_root` first and then any worktree roots recorded in the session's
/// transcript (matching QC `resolveWorkflowRunProjectRoot`).
pub fn resolveRunProjectRoot(
    a: Allocator,
    io: Io,
    project_root: []const u8,
    config_dir_name: []const u8,
    session_id: []const u8,
    run_id: []const u8,
    transcript_path: ?[]const u8,
) ![]const u8 {
    const primary = try transcriptDir(a, project_root, config_dir_name, session_id, run_id);
    if (try checkRunDir(io, primary)) return project_root;

    const tp = transcript_path orelse return project_root;
    const raw = Io.Dir.cwd().readFileAlloc(io, tp, a, .limited(64 << 20)) catch return project_root;
    const orig_resolved = std.fs.path.resolve(a, &.{project_root}) catch project_root;

    var candidates: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (std.mem.find(u8, line, "worktree-state") == null) continue;
        const parsed = json.parseOrNull(a, line) orelse continue;
        if (!std.mem.eql(u8, json.str(parsed, "type"), "worktree-state")) continue;
        if (!std.mem.eql(u8, json.str(parsed, "sessionId"), session_id)) continue;
        const ws = json.get(parsed, "worktreeSession") orelse continue;
        const orig = json.str(ws, "originalCwd");
        if (orig.len == 0) continue;
        const orig_p = std.fs.path.resolve(a, &.{orig}) catch continue;
        if (!std.mem.eql(u8, orig_p, orig_resolved)) continue;
        for ([_][]const u8{ "worktreeCwd", "worktreePath" }) |field| {
            const p = json.str(ws, field);
            if (p.len > 0 and std.fs.path.isAbsolute(p)) {
                const rp = std.fs.path.resolve(a, &.{p}) catch continue;
                if (!std.mem.eql(u8, rp, orig_resolved)) try candidates.append(a, rp);
            }
        }
    }

    // Check most recent worktree entries first (matching QC reverse loop).
    var i = candidates.items.len;
    while (i > 0) {
        i -= 1;
        const root = candidates.items[i];
        const dir = try transcriptDir(a, root, config_dir_name, session_id, run_id);
        if (try checkRunDir(io, dir)) return root;
    }
    return project_root;
}

fn checkRunDir(io: Io, path: []const u8) !bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    if (stat.kind != .directory) return error.NotADirectory;
    return true;
}

// ---- file I/O ---------------------------------------------------------------

pub fn persistScript(
    a: Allocator,
    io: Io,
    project_root: []const u8,
    config_dir_name: []const u8,
    session_id: []const u8,
    workflow_name: []const u8,
    run_id: []const u8,
    script: []const u8,
) ![]const u8 {
    const dir = try scriptsDir(a, project_root, config_dir_name, session_id);
    const slug = try slugifyWorkflowName(a, workflow_name);
    const file = try std.fmt.allocPrint(a, "{s}/{s}-{s}.js", .{ dir, slug, run_id });
    try atomicWriteFile(a, io, file, script);
    return file;
}

pub const ScriptFile = struct {
    script: []const u8,
    script_path: []const u8,
};

pub const ReadScriptError = error{
    FileNotFound,
    ScriptTooLarge,
    OutOfMemory,
} || Io.File.OpenError || Io.File.Reader.Error;

pub fn readScriptFile(a: Allocator, io: Io, script_path: []const u8, cwd: []const u8) !ScriptFile {
    const resolved = if (std.fs.path.isAbsolute(script_path))
        try a.dupe(u8, script_path)
    else
        try std.fs.path.resolve(a, &.{ cwd, script_path });
    const bytes = Io.Dir.cwd().readFileAlloc(io, resolved, a, .limited(types.max_script_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.ScriptTooLarge,
        else => return err,
    };
    if (bytes.len > types.max_script_bytes) return error.ScriptTooLarge;
    return .{ .script = bytes, .script_path = resolved };
}

pub fn writeManifest(
    a: Allocator,
    io: Io,
    project_root: []const u8,
    config_dir_name: []const u8,
    session_id: []const u8,
    manifest: RunManifest,
) ![]const u8 {
    const path = try manifestPath(a, project_root, config_dir_name, session_id, manifest.run_id);
    const val = try manifestToJson(a, manifest);
    const text = try json.stringifyOpts(a, val, .{ .sort_keys = false, .pretty = true });
    try atomicWriteFile(a, io, path, text);
    return path;
}

pub fn readManifest(
    a: Allocator,
    io: Io,
    project_root: []const u8,
    config_dir_name: []const u8,
    session_id: []const u8,
    run_id: []const u8,
) !RunManifest {
    const path = try manifestPath(a, project_root, config_dir_name, session_id, run_id);
    const raw = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20));
    const parsed = try json.parse(a, raw);
    if (parsed != .object) return error.MalformedManifest;
    const script_path = json.str(parsed, "scriptPath");
    const workflow_name = json.str(parsed, "workflowName");
    if (script_path.len == 0 or workflow_name.len == 0) return error.MalformedManifest;

    const meta_val = json.get(parsed, "meta") orelse json.emptyObject();
    const meta = try parseMetaJson(a, meta_val, workflow_name);
    const raw_resumed = json.str(parsed, "resumedFromRunId");
    const raw_output = json.str(parsed, "outputPath");
    return .{
        .run_id = blk: {
            const r = json.str(parsed, "runId");
            break :blk if (r.len > 0) r else try a.dupe(u8, run_id);
        },
        .resumed_from_run_id = if (raw_resumed.len > 0) raw_resumed else null,
        .workflow_name = workflow_name,
        .script_path = script_path,
        .source = ScriptSource.parse(json.str(parsed, "source")),
        .args = json.get(parsed, "args"),
        .meta = meta,
        .created_at = json.str(parsed, "createdAt"),
        .updated_at = json.str(parsed, "updatedAt"),
        .status = RunStatus.parse(json.str(parsed, "status")) orelse .running,
        .output_path = if (raw_output.len > 0) raw_output else null,
    };
}

pub fn writeOutput(
    a: Allocator,
    io: Io,
    project_root: []const u8,
    config_dir_name: []const u8,
    session_id: []const u8,
    run_id: []const u8,
    value: json.Value,
) ![]const u8 {
    const path = try outputPath(a, project_root, config_dir_name, session_id, run_id);
    const text = try json.stringifyOpts(a, value, .{ .sort_keys = false, .pretty = true });
    try atomicWriteFile(a, io, path, text);
    return path;
}

pub fn writeSnapshot(
    a: Allocator,
    io: Io,
    project_root: []const u8,
    config_dir_name: []const u8,
    session_id: []const u8,
    snapshot: RunSnapshot,
) ![]const u8 {
    const path = try snapshotPath(a, project_root, config_dir_name, session_id, snapshot.run_id);
    const val = try snapshotToJson(a, snapshot);
    const text = try json.stringifyOpts(a, val, .{ .sort_keys = false, .pretty = true });
    try atomicWriteFile(a, io, path, text);
    return path;
}

pub fn formatIso8601(a: Allocator, epoch_ms: i64) Allocator.Error![]const u8 {
    const clamped: u64 = if (epoch_ms < 0) 0 else @intCast(epoch_ms);
    const secs = clamped / 1000;
    const ms = clamped % 1000;
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(
        a,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z",
        .{
            yd.year,
            md.month.numeric(),
            @as(u8, md.day_index) + 1,
            ds.getHoursIntoDay(),
            ds.getMinutesIntoHour(),
            ds.getSecondsIntoMinute(),
            ms,
        },
    );
}

/// Ensures `dir_path` exists, applying mode 0o700 only when creating it so
/// pre-existing directories keep their permissions.
pub fn ensureDir(a: Allocator, io: Io, dir_path: []const u8) !void {
    if (Io.Dir.cwd().statFile(io, dir_path, .{})) |st| {
        if (st.kind == .directory) return;
    } else |_| {}
    try Io.Dir.cwd().createDirPath(io, dir_path);
    const z = try a.allocSentinel(u8, dir_path.len, 0);
    @memcpy(z, dir_path);
    _ = std.c.chmod(z.ptr, 0o700);
}

/// Writes `content` to `dest_path` atomically (temp file in same dir + rename, mode 0o600).
pub fn atomicWriteFile(a: Allocator, io: Io, dest_path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(dest_path)) |parent| {
        try ensureDir(a, io, parent);
    }
    var rand: [8]u8 = undefined;
    io.random(&rand);
    const hex = std.fmt.bytesToHex(rand, .lower);
    const tmp_path = try std.fmt.allocPrint(a, "{s}.tmp.{s}", .{ dest_path, &hex });
    var created = false;
    errdefer if (created) Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

    const file = try Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
    created = true;
    {
        errdefer file.close(io);
        try file.writeStreamingAll(io, content);
        try file.sync(io);
    }
    file.close(io);
    try Io.Dir.rename(Io.Dir.cwd(), tmp_path, Io.Dir.cwd(), dest_path, io);
}

// ---- JSON serialization -----------------------------------------------------

fn manifestToJson(a: Allocator, m: RunManifest) Allocator.Error!json.Value {
    var obj = json.emptyObject();
    try json.put(a, &obj, "runId", .{ .string = m.run_id });
    if (m.resumed_from_run_id) |r| try json.put(a, &obj, "resumedFromRunId", .{ .string = r });
    try json.put(a, &obj, "workflowName", .{ .string = m.workflow_name });
    try json.put(a, &obj, "scriptPath", .{ .string = m.script_path });
    try json.put(a, &obj, "source", .{ .string = m.source.wireName() });
    if (m.args) |args| try json.put(a, &obj, "args", args);
    try json.put(a, &obj, "meta", try metaToJson(a, m.meta));
    try json.put(a, &obj, "createdAt", .{ .string = m.created_at });
    try json.put(a, &obj, "updatedAt", .{ .string = m.updated_at });
    try json.put(a, &obj, "status", .{ .string = m.status.wireName() });
    if (m.output_path) |op| if (op.len > 0) try json.put(a, &obj, "outputPath", .{ .string = op });
    if (m.agents) |agents| {
        var arr = json.emptyArray(a);
        for (agents) |ag| try json.push(&arr, try agentIndexToJson(a, ag));
        try json.put(a, &obj, "agents", arr);
    }
    return obj;
}

fn metaToJson(a: Allocator, meta: types.WorkflowMeta) Allocator.Error!json.Value {
    var obj = json.emptyObject();
    try json.put(a, &obj, "name", .{ .string = meta.name });
    try json.put(a, &obj, "description", .{ .string = meta.description });
    if (meta.title) |t| try json.put(a, &obj, "title", .{ .string = t });
    if (meta.when_to_use) |w| try json.put(a, &obj, "whenToUse", .{ .string = w });
    if (meta.phases.len > 0) {
        try json.put(a, &obj, "phases", try phasesToJson(a, meta.phases));
    }
    if (meta.input_schema) |s| try json.put(a, &obj, "inputSchema", s);
    return obj;
}

fn phasesToJson(a: Allocator, phases: []const types.PhaseSeed) Allocator.Error!json.Value {
    var arr = json.emptyArray(a);
    for (phases) |p| {
        var po = json.emptyObject();
        try json.put(a, &po, "title", .{ .string = p.title });
        if (p.detail) |d| try json.put(a, &po, "detail", .{ .string = d });
        if (p.model) |m| try json.put(a, &po, "model", .{ .string = m });
        try json.push(&arr, po);
    }
    return arr;
}

fn parseMetaJson(a: Allocator, v: json.Value, fallback_name: []const u8) Allocator.Error!types.WorkflowMeta {
    const name = json.str(v, "name");
    const desc = json.str(v, "description");
    const title = json.str(v, "title");
    const when = json.str(v, "whenToUse");
    var phases: std.ArrayList(types.PhaseSeed) = .empty;
    for (json.arr(v, "phases")) |pv| {
        const pt = json.str(pv, "title");
        if (pt.len == 0) continue;
        const pd = json.str(pv, "detail");
        const pm = json.str(pv, "model");
        try phases.append(a, .{
            .title = pt,
            .detail = if (pd.len > 0) pd else null,
            .model = if (pm.len > 0) pm else null,
        });
    }
    return .{
        .name = if (name.len > 0) name else fallback_name,
        .description = desc,
        .title = if (title.len > 0) title else null,
        .when_to_use = if (when.len > 0) when else null,
        .phases = phases.items,
        .input_schema = json.get(v, "inputSchema"),
    };
}

fn agentIndexToJson(a: Allocator, ag: AgentIndex) Allocator.Error!json.Value {
    var obj = json.emptyObject();
    try json.put(a, &obj, "index", .{ .integer = @intCast(ag.index) });
    try json.put(a, &obj, "label", .{ .string = ag.label });
    if (ag.phase_index) |pi| try json.put(a, &obj, "phaseIndex", .{ .integer = @intCast(pi) });
    if (ag.phase_title) |pt| try json.put(a, &obj, "phaseTitle", .{ .string = pt });
    if (ag.journal_key) |jk| try json.put(a, &obj, "journalKey", .{ .string = jk });
    if (ag.agent_id) |id| try json.put(a, &obj, "agentId", .{ .string = id });
    if (ag.agent_type) |at| try json.put(a, &obj, "agentType", .{ .string = at });
    if (ag.model) |m| try json.put(a, &obj, "model", .{ .string = m });
    if (ag.effort) |e| try json.put(a, &obj, "effort", .{ .string = e.wireName() });
    try json.put(a, &obj, "state", .{ .string = @tagName(ag.state) });
    if (ag.cached) |c_val| try json.put(a, &obj, "cached", .{ .bool = c_val });
    if (ag.skipped) |sk| try json.put(a, &obj, "skipped", .{ .bool = sk });
    if (ag.attempts) |att| try json.put(a, &obj, "attempts", .{ .integer = @intCast(att) });
    if (ag.output_path) |op| try json.put(a, &obj, "outputPath", .{ .string = op });
    if (ag.transcript_path) |tp| try json.put(a, &obj, "transcriptPath", .{ .string = tp });
    if (ag.attempt_transcript_paths.len > 0) {
        var arr = json.emptyArray(a);
        for (ag.attempt_transcript_paths) |p| try json.push(&arr, .{ .string = p });
        try json.put(a, &obj, "attemptTranscriptPaths", arr);
    }
    try json.put(a, &obj, "updatedAt", .{ .string = ag.updated_at });
    return obj;
}

fn snapshotToJson(a: Allocator, s: RunSnapshot) Allocator.Error!json.Value {
    var obj = json.emptyObject();
    try json.put(a, &obj, "version", .{ .integer = 1 });
    try json.put(a, &obj, "sessionId", .{ .string = s.session_id });
    try json.put(a, &obj, "runId", .{ .string = s.run_id });
    try json.put(a, &obj, "taskId", .{ .string = s.task_id });
    try json.put(a, &obj, "workflowName", .{ .string = s.workflow_name });
    if (s.title) |t| try json.put(a, &obj, "title", .{ .string = t });
    try json.put(a, &obj, "summary", .{ .string = s.summary });
    try json.put(a, &obj, "status", .{ .string = s.status.wireName() });
    try json.put(a, &obj, "startTime", .{ .integer = s.start_time });
    try json.put(a, &obj, "endTime", .{ .integer = s.end_time });
    try json.put(a, &obj, "scriptPath", .{ .string = s.script_path });
    try json.put(a, &obj, "transcriptDir", .{ .string = s.transcript_dir });
    if (s.output_path) |op| if (op.len > 0) try json.put(a, &obj, "outputPath", .{ .string = op });
    if (s.args) |args| try json.put(a, &obj, "args", args);
    if (s.phases.len > 0) try json.put(a, &obj, "phases", try phasesToJson(a, s.phases));
    var prog_arr = json.emptyArray(a);
    for (s.progress) |item| try json.push(&prog_arr, try progressItemToJson(a, item));
    try json.put(a, &obj, "progress", prog_arr);
    try json.put(a, &obj, "agentCount", .{ .integer = @intCast(s.agent_count) });
    try json.put(a, &obj, "totalTokens", .{ .integer = @intCast(s.total_tokens) });
    try json.put(a, &obj, "totalToolCalls", .{ .integer = @intCast(s.total_tool_calls) });
    var logs_arr = json.emptyArray(a);
    for (s.logs) |l| try json.push(&logs_arr, .{ .string = l });
    try json.put(a, &obj, "logs", logs_arr);
    if (s.result) |r| try json.put(a, &obj, "result", r);
    if (s.error_message) |e| try json.put(a, &obj, "error", .{ .string = e });
    return obj;
}

fn progressItemToJson(a: Allocator, item: types.ProgressItem) Allocator.Error!json.Value {
    var obj = json.emptyObject();
    switch (item) {
        .workflow_phase => |p| {
            try json.put(a, &obj, "type", .{ .string = "workflow_phase" });
            try json.put(a, &obj, "index", .{ .integer = @intCast(p.index) });
            try json.put(a, &obj, "title", .{ .string = p.title });
            if (p.detail) |d| try json.put(a, &obj, "detail", .{ .string = d });
            if (p.model) |m| try json.put(a, &obj, "model", .{ .string = m });
            try json.put(a, &obj, "kind", .{ .string = @tagName(p.kind) });
        },
        .workflow_agent => |ag| {
            try json.put(a, &obj, "type", .{ .string = "workflow_agent" });
            try json.put(a, &obj, "index", .{ .integer = @intCast(ag.index) });
            try json.put(a, &obj, "label", .{ .string = ag.label });
            if (ag.phase_index) |pi| try json.put(a, &obj, "phaseIndex", .{ .integer = @intCast(pi) });
            if (ag.phase_title) |pt| try json.put(a, &obj, "phaseTitle", .{ .string = pt });
            if (ag.agent_id) |id| try json.put(a, &obj, "agentId", .{ .string = id });
            if (ag.agent_type) |at| try json.put(a, &obj, "agentType", .{ .string = at });
            if (ag.model) |m| try json.put(a, &obj, "model", .{ .string = m });
            if (ag.effort) |e| try json.put(a, &obj, "effort", .{ .string = e.wireName() });
            if (ag.isolation) |iso| try json.put(a, &obj, "isolation", .{ .string = iso.wireName() });
            try json.put(a, &obj, "state", .{ .string = @tagName(ag.state) });
            if (ag.cached) try json.put(a, &obj, "cached", .{ .bool = true });
            if (ag.skipped) try json.put(a, &obj, "skipped", .{ .bool = true });
            if (ag.attempt) |att| try json.put(a, &obj, "attempt", .{ .integer = @intCast(att) });
            if (ag.max_attempts) |ma| try json.put(a, &obj, "maxAttempts", .{ .integer = @intCast(ma) });
            if (ag.prompt) |pr| try json.put(a, &obj, "prompt", .{ .string = pr });
            if (ag.journal_key) |jk| try json.put(a, &obj, "journalKey", .{ .string = jk });
            if (ag.prompt_preview) |pp| try json.put(a, &obj, "promptPreview", .{ .string = pp });
            if (ag.result_preview) |rp| try json.put(a, &obj, "resultPreview", .{ .string = rp });
            if (ag.output_path) |op| try json.put(a, &obj, "outputPath", .{ .string = op });
            if (ag.transcript_path) |tp| try json.put(a, &obj, "transcriptPath", .{ .string = tp });
            if (ag.attempt_transcript_paths.len > 0) {
                var arr = json.emptyArray(a);
                for (ag.attempt_transcript_paths) |p| try json.push(&arr, .{ .string = p });
                try json.put(a, &obj, "attemptTranscriptPaths", arr);
            }
            if (ag.error_message) |em| try json.put(a, &obj, "error", .{ .string = em });
            if (ag.tokens) |tok| try json.put(a, &obj, "tokens", .{ .integer = @intCast(tok) });
            if (ag.tool_calls) |tc| try json.put(a, &obj, "toolCalls", .{ .integer = @intCast(tc) });
            if (ag.last_tool_name) |lt| try json.put(a, &obj, "lastToolName", .{ .string = lt });
            if (ag.last_tool_summary) |ls| try json.put(a, &obj, "lastToolSummary", .{ .string = ls });
            if (ag.recent_tool_activities.len > 0) {
                var arr = json.emptyArray(a);
                for (ag.recent_tool_activities) |act| try json.push(&arr, .{ .string = act });
                try json.put(a, &obj, "recentToolActivities", arr);
            }
            if (ag.started_at) |st| try json.put(a, &obj, "startedAt", .{ .integer = st });
            if (ag.last_progress_at) |lp| try json.put(a, &obj, "lastProgressAt", .{ .integer = lp });
            if (ag.duration_ms) |dm| try json.put(a, &obj, "durationMs", .{ .integer = dm });
        },
        .workflow_log => |l| {
            try json.put(a, &obj, "type", .{ .string = "workflow_log" });
            try json.put(a, &obj, "message", .{ .string = l.message });
            try json.put(a, &obj, "timestamp", .{ .integer = l.timestamp });
        },
    }
    return obj;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "workflow storage: paths, slugify, manifest, output, and snapshot roundtrip" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;

    try testing.expectEqualStrings("find-flaky-tests", try slugifyWorkflowName(a, "Find Flaky Tests!!"));
    try testing.expectEqualStrings("workflow", try slugifyWorkflowName(a, "---"));
    try testing.expectEqualStrings("1970-01-01T00:00:00.000Z", try formatIso8601(a, 0));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    const script_path = try persistScript(a, io, root, ".qoder", "sess-1", "My Flow", "wf_abcdef123456", "export const meta = { name: 'My Flow', description: 'd' };\nreturn 1;");
    try testing.expect(std.mem.endsWith(u8, script_path, "/.qoder/sessions/sess-1/workflows/scripts/my-flow-wf_abcdef123456.js"));

    const read_back = try readScriptFile(a, io, script_path, root);
    try testing.expectEqualStrings(script_path, read_back.script_path);
    try testing.expect(std.mem.startsWith(u8, read_back.script, "export const meta"));

    const mpath = try writeManifest(a, io, root, ".qoder", "sess-1", .{
        .run_id = "wf_abcdef123456",
        .workflow_name = "My Flow",
        .script_path = script_path,
        .source = .@"inline",
        .args = try json.parse(a, "{\"k\":1}"),
        .meta = .{ .name = "My Flow", .description = "desc" },
        .created_at = "2026-01-01T00:00:00.000Z",
        .updated_at = "2026-01-01T00:00:00.000Z",
        .status = .running,
    });
    try testing.expect(std.mem.endsWith(u8, mpath, "/.qoder/sessions/sess-1/workflows/runs/wf_abcdef123456/manifest.json"));

    const loaded = try readManifest(a, io, root, ".qoder", "sess-1", "wf_abcdef123456");
    try testing.expectEqualStrings("My Flow", loaded.workflow_name);
    try testing.expectEqualStrings(script_path, loaded.script_path);
    try testing.expectEqual(ScriptSource.@"inline", loaded.source);
    try testing.expectEqual(@as(i64, 1), json.int(loaded.args.?, "k"));

    const opath = try writeOutput(a, io, root, ".qoder", "sess-1", "wf_abcdef123456", try json.object(a, .{ .status = "completed", .result = 42 }));
    try testing.expect(std.mem.endsWith(u8, opath, "/output.json"));

    const spath = try writeSnapshot(a, io, root, ".qoder", "sess-1", .{
        .session_id = "sess-1",
        .run_id = "wf_abcdef123456",
        .task_id = "wf-112233445566",
        .workflow_name = "My Flow",
        .summary = "desc",
        .status = .completed,
        .start_time = 100,
        .end_time = 200,
        .script_path = script_path,
        .transcript_dir = try transcriptDir(a, root, ".qoder", "sess-1", "wf_abcdef123456"),
        .output_path = opath,
    });
    const snap_raw = try Io.Dir.cwd().readFileAlloc(io, spath, a, .limited(1 << 20));
    const snap_val = try json.parse(a, snap_raw);
    try testing.expectEqual(@as(i64, 1), json.int(snap_val, "version"));
    try testing.expectEqualStrings("completed", json.str(snap_val, "status"));
}
