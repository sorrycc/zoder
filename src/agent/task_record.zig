//! What the disk knows about agents besides their transcripts: the kind of each
//! agent, `agent-<id>.meta.json`, and the state of each run,
//! `task-<task id>.json`. Follows QC `agents/agent-task-runtime.ts` and
//! `services/subagent-transcript.ts`. A later process resumes agents with it.

const std = @import("std");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const store = @import("../session/store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_file_bytes = 8 << 20;
/// Of a result in a record; the transcript has all of it.
const max_result_bytes = 1 << 20;

/// `cancelled` is `killed` in the task table. `interrupted`: the process that
/// ran it is gone.
pub const Status = enum { running, completed, failed, cancelled, interrupted };

pub const Record = struct {
    task_id: []const u8,
    session_id: []const u8,
    agent_id: []const u8,
    agent_type: []const u8,
    /// The key of the model it runs with; resuming keeps it.
    model: ?[]const u8 = null,
    description: []const u8,
    tool_use_id: ?[]const u8 = null,
    output_path: []const u8 = "",
    transcript_path: []const u8 = "",
    worktree_path: ?[]const u8 = null,
    status: Status = .running,
    summary: ?[]const u8 = null,
    result: ?[]const u8 = null,
    created_ms: i64,
    updated_ms: i64,
    completed_ms: ?i64 = null,

    fn encode(r: *const Record, a: Allocator) Allocator.Error![]const u8 {
        return json.stringifyOpts(a, try json.object(a, .{
            .taskId = r.task_id,
            .sessionId = r.session_id,
            .agentId = r.agent_id,
            .agentType = r.agent_type,
            .resolvedModel = r.model,
            .description = r.description,
            .parentToolUseId = r.tool_use_id,
            .outputPath = r.output_path,
            .transcriptPath = r.transcript_path,
            .worktreePath = r.worktree_path,
            .status = @as([]const u8, @tagName(r.status)),
            .summary = r.summary,
            .result = if (r.result) |s| @as(?[]const u8, util.cutUtf8(s, max_result_bytes)) else null,
            .createdAt = r.created_ms,
            .updatedAt = r.updated_ms,
            .completedAt = r.completed_ms,
        }), .{ .sort_keys = false });
    }
};

pub const Meta = struct {
    agent_type: []const u8,
    tool_use_id: ?[]const u8 = null,
    description: ?[]const u8 = null,
    isolation: ?[]const u8 = null,
    worktree_path: ?[]const u8 = null,
    worktree_branch: ?[]const u8 = null,

    fn encode(m: *const Meta, a: Allocator) Allocator.Error![]const u8 {
        return json.stringifyOpts(a, try json.object(a, .{
            .agentType = m.agent_type,
            .toolUseId = m.tool_use_id,
            .description = m.description,
            .isolation = m.isolation,
            .worktreePath = m.worktree_path,
            .worktreeBranch = m.worktree_branch,
        }), .{ .sort_keys = false });
    }
};

// ---- files; blocking --------------------------------------------------------

/// The ids are safe in file names; see `store.validAgentId`.
fn recordPath(a: Allocator, data: DataPaths, session_id: []const u8, task_id: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}/task-{s}.json", .{ try data.subagents(a, session_id), task_id });
}

fn metaPath(a: Allocator, data: DataPaths, session_id: []const u8, agent_id: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}/agent-{s}.meta.json", .{ try data.subagents(a, session_id), agent_id });
}

/// Readers see the old file or the new one, never a part. `path` must be
/// absolute; missing directories are created.
pub fn replace(a: Allocator, io: Io, path: []const u8, text: []const u8) !void {
    const cwd = Io.Dir.cwd();
    _ = try cwd.createDirPathStatus(io, util.dirname(path), .fromMode(0o700));
    const id = ids.newUuid(io);
    const temporary = try util.tempPath(a, path, &id);
    var created = false;
    defer if (created) cwd.deleteFile(io, temporary) catch {};
    {
        const file = try cwd.createFile(io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        created = true;
        defer file.close(io);
        try file.writeStreamingAll(io, text);
    }
    try Io.Dir.renameAbsolute(temporary, path, io);
    created = false;
}

const gone_result = "The process that owned this subagent task is no longer running.";

/// The record of a run that the task table does not know, so an earlier
/// process ran it. One that never ended counts as interrupted. null when there
/// is none, or none that can be read. `task_id` may come from the model.
pub fn read(a: Allocator, io: Io, data: DataPaths, session_id: []const u8, task_id: []const u8) Allocator.Error!?Record {
    if (!store.validAgentId(task_id)) return null;
    const v = try readFile(a, io, try recordPath(a, data, session_id, task_id)) orelse return null;
    var r = decode(v) orelse return null;
    if (!std.mem.eql(u8, r.task_id, task_id)) return null;
    if (r.status == .running) {
        r.status = .interrupted;
        r.summary = r.summary orelse try std.fmt.allocPrint(a, "Agent task \"{s}\" stopped before it could finish.", .{r.description});
        r.result = r.result orelse gone_result;
    }
    return r;
}

/// Finds a persisted subagent record by `task_id` or unique `agent_id` for a
/// task not present in memory, reconciling any stale `running` status to
/// `interrupted` on disk (best-effort), matching QC `resolvePersistedNonRunningTask`.
pub fn findPersisted(a: Allocator, io: Io, data: DataPaths, session_id: []const u8, id: []const u8) Allocator.Error!?Record {
    if (id.len == 0) return null;
    if (store.validAgentId(id)) {
        const path = try recordPath(a, data, session_id, id);
        if (try readFile(a, io, path)) |v| {
            if (decode(v)) |raw| if (std.mem.eql(u8, raw.task_id, id)) {
                return try reconcileOnDisk(a, io, path, raw);
            };
        }
    }
    const dir_path = try data.subagents(a, session_id);
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var matched_record: ?Record = null;
    var matched_path: ?[]const u8 = null;
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .unknown) continue;
        if (!std.mem.startsWith(u8, entry.name, "task-") or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const full = try std.fs.path.join(a, &.{ dir_path, entry.name });
        const v = try readFile(a, io, full) orelse continue;
        const rec = decode(v) orelse continue;
        if (!std.mem.eql(u8, rec.task_id, id) and !std.mem.eql(u8, rec.agent_id, id)) continue;
        if (matched_record != null) return null; // ambiguous
        matched_record = rec;
        matched_path = full;
    }
    const rec = matched_record orelse return null;
    return try reconcileOnDisk(a, io, matched_path.?, rec);
}

fn reconcileOnDisk(a: Allocator, io: Io, path: []const u8, raw: Record) Allocator.Error!Record {
    var r = raw;
    if (r.status == .running) {
        r.status = .interrupted;
        r.summary = r.summary orelse try std.fmt.allocPrint(a, "Agent task \"{s}\" stopped before it could finish.", .{r.description});
        r.result = r.result orelse gone_result;
        const now = Io.Clock.real.now(io).toMilliseconds();
        r.updated_ms = now;
        r.completed_ms = r.completed_ms orelse now;
        const encoded = try r.encode(a);
        replace(a, io, path, encoded) catch {};
    }
    return r;
}

pub fn readMeta(a: Allocator, io: Io, data: DataPaths, session_id: []const u8, agent_id: []const u8) Allocator.Error!?Meta {
    if (!store.validAgentId(agent_id)) return null;
    return decodeMeta(try readFile(a, io, try metaPath(a, data, session_id, agent_id)) orelse return null);
}

fn readFile(a: Allocator, io: Io, path: []const u8) Allocator.Error!?json.Value {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_bytes)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    return json.parseOrNull(a, text);
}

fn text_(v: json.Value, key: []const u8) ?[]const u8 {
    const s = json.str(v, key);
    return if (s.len > 0) s else null;
}

fn decode(v: json.Value) ?Record {
    const agent_id = json.str(v, "agentId");
    if (!store.validAgentId(agent_id)) return null;
    const created = json.int(v, "createdAt");
    return .{
        .task_id = text_(v, "taskId") orelse return null,
        .session_id = json.str(v, "sessionId"),
        .agent_id = agent_id,
        .agent_type = text_(v, "agentType") orelse return null,
        .model = text_(v, "resolvedModel"),
        .description = json.str(v, "description"),
        .tool_use_id = text_(v, "parentToolUseId"),
        .output_path = json.str(v, "outputPath"),
        .transcript_path = json.str(v, "transcriptPath"),
        .worktree_path = text_(v, "worktreePath"),
        .status = std.meta.stringToEnum(Status, json.str(v, "status")) orelse return null,
        .summary = text_(v, "summary"),
        .result = text_(v, "result"),
        .created_ms = created,
        .updated_ms = json.intOr(v, "updatedAt", created),
        .completed_ms = if (json.get(v, "completedAt") != null) json.int(v, "completedAt") else null,
    };
}

fn decodeMeta(v: json.Value) ?Meta {
    return .{
        .agent_type = text_(v, "agentType") orelse return null,
        .tool_use_id = text_(v, "toolUseId"),
        .description = text_(v, "description"),
        .isolation = text_(v, "isolation"),
        .worktree_path = text_(v, "worktreePath"),
        .worktree_branch = text_(v, "worktreeBranch"),
    };
}

/// Makes `<tasks>/<task id>.output` point to the transcript of the agent, and
/// returns that path. Where links do not work, the transcript itself.
pub fn linkOutput(a: Allocator, io: Io, data: DataPaths, session_id: []const u8, task_id: []const u8, agent_id: []const u8) Allocator.Error![]const u8 {
    std.debug.assert(store.validAgentId(task_id));
    const target = try store.Sidechain.file(a, data, session_id, agent_id);
    const dir = try data.tasks(a, session_id);
    const link = try std.fmt.allocPrint(a, "{s}/{s}.output", .{ dir, task_id });
    const cwd = Io.Dir.cwd();
    _ = cwd.createDirPathStatus(io, dir, .fromMode(0o700)) catch return target;
    cwd.symLink(io, target, link, .{}) catch |e| {
        if (e != error.PathAlreadyExists) return target;
        // A run that goes on keeps its task id.
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = cwd.readLink(io, link, &buf) catch return target;
        if (!std.mem.eql(u8, buf[0..n], target)) return target;
    };
    return link;
}

// ---- writing in order -------------------------------------------------------

/// Writes records and metadata of one session, one after the other, so that an
/// older state never replaces a newer one. Main thread, except for the job.
pub const Recorder = struct {
    rt: *c.Runtime,
    /// null keeps nothing: `--no-session-persistence`.
    data: ?DataPaths,
    session_id: []const u8,
    /// Told once when nothing may be written there.
    warn: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void } = null,
    warned: bool = false,
    queue: std.ArrayList(*Job) = .empty,
    busy: bool = false,
    waiting: std.ArrayList(c.Runtime.Cont) = .empty,

    const Job = struct {
        arena: std.heap.ArenaAllocator,
        w: *Recorder,
        path: []const u8,
        text: []const u8,
        cont: c.Runtime.Cont,
    };

    /// Wait for `barrier` first.
    pub fn deinit(w: *Recorder) void {
        std.debug.assert(!w.busy);
        for (w.queue.items) |j| w.free(j);
        w.queue.deinit(w.rt.gpa);
        w.waiting.deinit(w.rt.gpa);
    }

    fn free(w: *Recorder, j: *Job) void {
        var arena = j.arena; // holds `j` itself
        _ = w;
        arena.deinit();
    }

    /// `cont` runs once it is on disk. `ok` is false for a disk that fails, and
    /// `text` the name of the error; the agent should fail then. Where nothing
    /// may be written at all, that is only told once.
    pub fn save(w: *Recorder, r: *const Record, cont: c.Runtime.Cont) error{OutOfMemory}!void {
        std.debug.assert(store.validAgentId(r.task_id) and store.validAgentId(r.agent_id));
        return w.push(recordPath, r.task_id, r, cont);
    }

    pub fn saveMeta(w: *Recorder, agent_id: []const u8, m: *const Meta, cont: c.Runtime.Cont) error{OutOfMemory}!void {
        std.debug.assert(store.validAgentId(agent_id));
        return w.push(metaPath, agent_id, m, cont);
    }

    fn push(w: *Recorder, comptime pathOf: anytype, id: []const u8, value: anytype, cont: c.Runtime.Cont) error{OutOfMemory}!void {
        const data = w.data orelse return w.rt.complete(cont, .{});
        try w.queue.ensureUnusedCapacity(w.rt.gpa, 1);
        var arena: std.heap.ArenaAllocator = .init(w.rt.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const j = try a.create(Job);
        const path = try pathOf(a, data, w.session_id, id);
        const encoded = try value.encode(a);
        j.* = .{ .arena = arena, .w = w, .path = path, .text = encoded, .cont = cont };
        w.queue.appendAssumeCapacity(j);
        w.next();
    }

    /// `cont` runs once everything saved so far is on disk, or failed.
    pub fn barrier(w: *Recorder, cont: c.Runtime.Cont) error{OutOfMemory}!void {
        try w.waiting.append(w.rt.gpa, cont);
        w.next();
    }

    fn next(w: *Recorder) void {
        if (w.busy) return;
        if (w.queue.items.len == 0) {
            for (w.waiting.items) |cont| w.rt.complete(cont, .{});
            w.waiting.clearRetainingCapacity();
            return;
        }
        w.busy = true;
        const j = w.queue.items[0];
        w.rt.spawn(.{ .ctx = j, .func = done }, work, j) catch w.finish(j, .{ .ok = false, .text = "OutOfMemory" });
    }

    fn work(_: Allocator, j: *Job) c.Runtime.Result {
        replace(j.arena.allocator(), j.w.rt.io, j.path, j.text) catch |e| return .{ .ok = false, .text = @errorName(e) };
        return .{};
    }

    fn done(ctx: ?*anyopaque, _: *c.Runtime, r: c.Runtime.Result) void {
        const j: *Job = @ptrCast(@alignCast(ctx.?));
        j.w.finish(j, r);
    }

    fn finish(w: *Recorder, j: *Job, r: c.Runtime.Result) void {
        var result = r;
        if (!r.ok and store.isDenied(r.text)) {
            result = .{};
            if (!w.warned) if (w.warn) |x| {
                w.warned = true;
                x.func(x.ptr, "Warning: the state of agents cannot be saved. They go on, but cannot be resumed later.");
            };
        }
        w.busy = false;
        _ = w.queue.orderedRemove(0);
        w.rt.complete(j.cont, result);
        w.free(j);
        w.next();
    }
};

// ---- without a disk ---------------------------------------------------------

const max_kept_messages = 200;
/// In UTF-16 units of the JSON text, roughly.
const max_kept_chars = 2_000_000;
const cut_text = "[The start of this conversation was not kept.]";

/// The end of a conversation that is kept in memory to resume it. Starts with a
/// message of the user that is no lost tool result, or with a note. Not a copy.
pub fn keepLatest(a: Allocator, messages: []const c.Message) Allocator.Error![]const c.Message {
    var start = messages.len -| max_kept_messages;
    var chars: usize = 0;
    var i = messages.len;
    while (i > start) {
        i -= 1;
        const n = size(&messages[i]);
        // The latest message stays, however long it is.
        if (i + 1 < messages.len and chars + n > max_kept_chars) {
            start = i + 1;
            break;
        }
        chars += n;
    }
    while (start < messages.len and hasResult(&messages[start])) start += 1;
    if (start == messages.len and start > 0) {
        // Only results would stay: they need the call in front of them.
        start -= 1;
        while (start > 0 and hasResult(&messages[start])) start -= 1;
    }
    const kept = messages[start..];
    if (start == 0 or kept.len == 0 or kept[0].role == .user) return kept;
    const first: c.Message = .{ .role = .user, .blocks = try a.dupe(c.Block, &.{.{ .text = .{ .text = cut_text } }}) };
    return std.mem.concat(a, c.Message, &.{ &.{first}, kept });
}

fn hasResult(m: *const c.Message) bool {
    if (m.role == .user) for (m.blocks) |b| if (b == .tool_result) return true;
    return false;
}

fn size(m: *const c.Message) usize {
    var n: usize = 0;
    for (m.blocks) |b| n += 50 + switch (b) {
        .text => |x| util.utf16Len(x.text),
        .image => |x| switch (x) {
            .base64 => |i| i.media_type.len + i.data.len,
            .url => |u| u.len,
        },
        .thinking => |x| util.utf16Len(x.text) + (if (x.signature) |s| s.len else 0) + (if (x.replay) |v| json.encodedLen(v) else 0),
        .redacted_thinking => |x| x.data.len + (if (x.replay) |v| json.encodedLen(v) else 0),
        .tool_use => |x| x.id.len + x.name.len + json.encodedLen(x.input) + (if (x.replay) |v| json.encodedLen(v) else 0),
        .tool_result => |x| x.tool_use_id.len + json.encodedLen(x.content),
    };
    return n;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;
const agent_a = "a0123456789abcdef";
const task_a = "a00000000000000ff";

const World = struct {
    t: c.Runtime.Testing,
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    data: DataPaths = undefined,
    warnings: usize = 0,

    fn init(w: *World) !void {
        w.* = .{ .t = try .init(), .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{}) };
        const a = w.arena.allocator();
        const root = try w.tmp.dir.realPathFileAlloc(testing.io, ".", a);
        w.data = .{ .root = root, .project = try std.fs.path.join(a, &.{ root, "projects/p" }) };
    }

    fn deinit(w: *World) void {
        w.tmp.cleanup();
        w.arena.deinit();
        w.t.deinit();
    }

    fn warn(ptr: *anyopaque, _: []const u8) void {
        const w: *World = @ptrCast(@alignCast(ptr));
        w.warnings += 1;
    }

    fn recorder(w: *World, data: ?DataPaths) Recorder {
        return .{ .rt = w.t.rt, .data = data, .session_id = "s", .warn = .{ .ptr = w, .func = warn } };
    }

    const Done = struct {
        times: usize = 0,
        done: bool = false,
        ok: bool = false,
        fn cont(d: *Done) c.Runtime.Cont {
            return .{ .ctx = d, .func = on };
        }
        fn on(ctx: ?*anyopaque, _: *c.Runtime, r: c.Runtime.Result) void {
            const d: *Done = @ptrCast(@alignCast(ctx.?));
            d.* = .{ .times = d.times + 1, .done = true, .ok = r.ok };
        }
    };

    fn flush(w: *World, r: *Recorder) !void {
        var d: Done = .{};
        try r.barrier(d.cont());
        w.t.rt.pumpUntil(&d.done);
    }
};

const test_record: Record = .{ .task_id = task_a, .session_id = "s", .agent_id = agent_a, .agent_type = "Explore", .model = "p/m", .description = "Find \"it\"", .tool_use_id = "c1", .output_path = "/o", .transcript_path = "/t", .created_ms = 5, .updated_ms = 5 };

test "task_record: states are written in order and read back" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const io = testing.io;
    try testing.expect(try read(a, io, w.data, "s", task_a) == null);
    var r = w.recorder(w.data);
    defer r.deinit();
    var x = test_record;
    try r.save(&x, .{});
    try w.flush(&r);
    // Nobody in this process runs it, so its process is gone.
    const lost = (try read(a, io, w.data, "s", task_a)).?;
    try testing.expect(lost.status == .interrupted and lost.completed_ms == null and lost.created_ms == 5);
    try testing.expectEqualStrings("Agent task \"Find \"it\"\" stopped before it could finish.", lost.summary.?);
    try testing.expectEqualStrings(gone_result, lost.result.?);
    inline for (.{ "task_id", "session_id", "agent_id", "agent_type", "description", "output_path", "transcript_path" }) |name|
        try testing.expectEqualStrings(@field(x, name), @field(lost, name));
    try testing.expect(std.mem.eql(u8, lost.model.?, "p/m") and std.mem.eql(u8, lost.tool_use_id.?, "c1") and lost.worktree_path == null);

    // Many states at once: the last one stays.
    for (0..20) |i| {
        x.updated_ms = @intCast(i);
        try r.save(&x, .{});
    }
    x.status = .cancelled;
    x.completed_ms = 99;
    x.result = "R";
    var d: World.Done = .{};
    try r.save(&x, d.cont());
    w.t.rt.pumpUntil(&d.done);
    try testing.expect(d.ok and d.times == 1);
    const last = (try read(a, io, w.data, "s", task_a)).?;
    try testing.expect(last.status == .cancelled and last.completed_ms.? == 99 and std.mem.eql(u8, last.result.?, "R") and last.summary == null);

    const meta: Meta = .{ .agent_type = "Plan", .description = "D", .isolation = "worktree", .worktree_path = "/w", .worktree_branch = "b" };
    try r.saveMeta(agent_a, &meta, .{});
    try w.flush(&r);
    const got = (try readMeta(a, io, w.data, "s", agent_a)).?;
    try testing.expect(std.mem.eql(u8, got.agent_type, "Plan") and std.mem.eql(u8, got.worktree_branch.?, "b") and got.tool_use_id == null);
    // Private, and no temporary files are left.
    var dir = try Io.Dir.cwd().openDir(io, try w.data.subagents(a, "s"), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |e| : (n += 1) try testing.expectEqual(0o600, (try dir.statFile(io, e.name, .{})).permissions.toMode() & 0o777);
    try testing.expectEqual(2, n);
}

test "task_record: ids from the model and damaged files" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const io = testing.io;
    const path = try recordPath(a, w.data, "s", task_a);
    for ([_][]const u8{ "", "{", "[]", "{\"taskId\":\"" ++ task_a ++ "\"}", "{\"taskId\":\"" ++ task_a ++ "\",\"agentId\":\"../x\",\"agentType\":\"E\",\"status\":\"failed\"}", "{\"taskId\":\"" ++ agent_a ++ "\",\"agentId\":\"" ++ agent_a ++ "\",\"agentType\":\"E\",\"status\":\"failed\"}" }) |text| {
        try util.writeFile(io, path, text);
        try testing.expect(try read(a, io, w.data, "s", task_a) == null);
    }
    for ([_][]const u8{ "", "../../secret", "a0", "b0123456789abcdef" }) |id| {
        try testing.expect(try read(a, io, w.data, "s", id) == null);
        try testing.expect(try readMeta(a, io, w.data, "s", id) == null);
    }
}

test "task_record: no persistence, and a disk that refuses" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var off = w.recorder(null);
    defer off.deinit();
    var d: World.Done = .{};
    try off.save(&test_record, d.cont());
    w.t.rt.pumpUntil(&d.done);
    try testing.expect(d.ok);

    // A file where a directory should be is an error of its own kind.
    var bad = w.recorder(.{ .root = "/dev/null", .project = "/dev/null/p" });
    defer bad.deinit();
    d = .{};
    try bad.save(&test_record, d.cont());
    w.t.rt.pumpUntil(&d.done);
    try testing.expect(!d.ok and w.warnings == 0);

    if (std.c.geteuid() == 0) return; // root may write everywhere
    const a = w.arena.allocator();
    const io = testing.io;
    const locked = try std.fs.path.join(a, &.{ w.data.root, "locked" });
    try Io.Dir.cwd().createDirPath(io, locked);
    try Io.Dir.cwd().setFilePermissions(io, locked, .fromMode(0o500), .{});
    defer Io.Dir.cwd().setFilePermissions(io, locked, .fromMode(0o700), .{}) catch {};
    var denied = w.recorder(.{ .root = locked, .project = try std.fs.path.join(a, &.{ locked, "p" }) });
    defer denied.deinit();
    for (0..2) |_| {
        d = .{};
        try denied.save(&test_record, d.cont());
        w.t.rt.pumpUntil(&d.done);
        try testing.expect(d.ok);
    }
    try testing.expectEqual(1, w.warnings);
}

test "task_record: the output file is a link to the transcript" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const io = testing.io;
    const target = try store.Sidechain.file(a, w.data, "s", agent_a);
    try util.writeFile(io, target, "line\n");
    const link = try linkOutput(a, io, w.data, "s", task_a, agent_a);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/{s}.output", .{ try w.data.tasks(a, "s"), task_a }), link);
    try testing.expectEqualStrings("line\n", util.readFile(a, io, link, 100).?);
    try testing.expectEqualStrings(link, try linkOutput(a, io, w.data, "s", task_a, agent_a)); // the same run goes on
    // Something else is there, or no directory can be made.
    const other = "a00000000000000aa";
    try util.writeFile(io, try std.fmt.allocPrint(a, "{s}/{s}.output", .{ try w.data.tasks(a, "s"), other }), "x");
    try testing.expectEqualStrings(target, try linkOutput(a, io, w.data, "s", other, agent_a));
    try testing.expectEqualStrings(target, try linkOutput(a, io, .{ .root = "/dev/null", .project = w.data.project }, "s", task_a, agent_a));
}

test "task_record: what is kept in memory" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct {
        fn message(al: Allocator, role: @FieldType(c.Message, "role"), b: c.Block) !c.Message {
            return .{ .role = role, .blocks = try al.dupe(c.Block, &.{b}) };
        }
    };
    const user = try T.message(a, .user, .{ .text = .{ .text = "u" } });
    const call = try T.message(a, .assistant, .{ .tool_use = .{ .id = "1", .name = "Read", .input = json.emptyObject() } });
    const result = try T.message(a, .user, .{ .tool_result = .{ .tool_use_id = "1", .content = .{ .string = "r" } } });
    try testing.expectEqual(0, (try keepLatest(a, &.{})).len);
    const few = [_]c.Message{ user, call, result };
    try testing.expectEqual(&few, (try keepLatest(a, &few)).ptr);

    // Cut behind a call: its result goes as well, and the user speaks first.
    var many: std.ArrayList(c.Message) = .empty;
    try many.append(a, user);
    for (0..150) |_| try many.appendSlice(a, &.{ call, result });
    try many.append(a, call);
    const kept = try keepLatest(a, many.items);
    try testing.expect(kept[0].role == .user and std.mem.eql(u8, kept[0].blocks[0].text.text, cut_text) and kept[1].role == .assistant);
    try testing.expect(kept.len <= max_kept_messages + 1 and kept.len > max_kept_messages - 2);

    const long = try a.alloc(u8, max_kept_chars - 120);
    @memset(long, 'x');
    const big = try T.message(a, .user, .{ .text = .{ .text = long } });
    try testing.expectEqual(2, (try keepLatest(a, &.{ user, big, user })).len);
    try testing.expectEqual(1, (try keepLatest(a, &.{ user, big, big })).len);
    // A huge result at the end stays, together with its call.
    const huge = try T.message(a, .user, .{ .tool_result = .{ .tool_use_id = "1", .content = .{ .string = long } } });
    const end = try keepLatest(a, &.{ user, call, huge });
    try testing.expect(end.len == 3 and std.mem.eql(u8, end[0].blocks[0].text.text, cut_text) and end[1].blocks[0] == .tool_use and end[2].blocks[0] == .tool_result);
}

test "fuzz task_record" {
    try testing.fuzz({}, struct {
        fn one(_: void, s: *testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var buf: [512]u8 = undefined;
            const v = json.parseOrNull(arena.allocator(), buf[0..s.slice(&buf)]) orelse return;
            if (decode(v)) |r| try testing.expect(store.validAgentId(r.agent_id) and r.agent_type.len > 0);
            _ = decodeMeta(v);
        }
    }.one, .{ .corpus = &.{"{\"taskId\":\"a00000000000000ff\",\"agentId\":\"a0123456789abcdef\",\"agentType\":\"E\",\"status\":\"running\",\"createdAt\":1.5}"} });
}
