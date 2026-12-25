//! What the built-in tools share: configuration, and helpers to run blocking
//! work on a worker and to shape results.

const Host = @This();

const std = @import("std");
const builtin = @import("builtin");
const json = @import("../base/json.zig");
const nfc = @import("../base/unicode_nfc.zig");
const c = @import("../runtime/contracts.zig");
const Engine = @import("../permission/Engine.zig");
const paths = @import("../permission/paths.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const Allocator = std.mem.Allocator;

rt: *c.Runtime,
engine: ?*Engine = null,
data: DataPaths,
home: []const u8,
/// Usually `.qoder`.
config_dir_name: []const u8,
/// Held while a file is compared and replaced, so that two agents cannot
/// overwrite each other's change.
write_lock: std.Io.Mutex = .init,
/// Overall timeout for a Read tool call (default 60 s, matching QC).
read_timeout_ms: u64 = 60_000,
/// Read workers still blocked in kernel I/O after their timeout fired.
abandoned_reads: std.atomic.Value(usize) = .init(0),
/// Tells skills which files the agent touched.
touched: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, path: []const u8) void } = null,
/// Tells on-demand instructions which file a successful Read accessed.
read_ok: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, path: []const u8) void } = null,
/// Fires `FileChanged` hooks after `Write`, `Edit`, or `NotebookEdit` updates a file.
file_changed: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, scope: *c.Scope, path: []const u8, event: []const u8) void } = null,

const definitions_text = @embedFile("definitions.json");

/// The name, description and schema that QC sends for `name`.
pub fn spec(arena: Allocator, comptime name: []const u8) Allocator.Error!@FieldType(c.Tool, "spec") {
    const list = json.parseBorrowedOrNull(arena, definitions_text) orelse return error.OutOfMemory; // the file is valid
    for (json.items(list)) |t| if (std.mem.eql(u8, json.str(t, "name"), name)) return .{
        .name = name,
        .description = json.str(t, "description"),
        .input_schema = json.get(t, "input_schema").?,
    };
    unreachable; // checked by a test
}

/// `~` and relative paths become absolute. "" stays "".
pub fn absolute(h: *const Host, a: Allocator, cwd: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (path.len == 0) return path;
    if (path[0] == '~' and (path.len == 1 or path[1] == '/')) return std.fs.path.resolve(a, &.{ h.home, std.mem.trimStart(u8, path[1..], "/") });
    return std.fs.path.resolve(a, &.{ cwd, path });
}

/// Like `absolute`, and normalizes to Unicode NFC on macOS (matching QC
/// `expandPath` for Read, Edit, Glob and Grep while keeping Linux paths
/// byte-exact so NFD files on normalization-sensitive file systems still open).
pub fn absoluteNormalized(h: *const Host, a: Allocator, cwd: []const u8, path: []const u8) Allocator.Error![]const u8 {
    const full = try h.absolute(a, cwd, path);
    return if (builtin.os.tag.isDarwin()) nfc.normalize(a, full) else full;
}

/// Writes the absolute form of `key` back into the input, so that permission
/// checks and the tool see the same file.
pub fn pinPath(h: *const Host, call: *c.ToolCall, key: []const u8) void {
    const path = json.str(call.input, key);
    const full = h.absolute(call.arena, call.scope.cwd, path) catch return;
    json.put(call.arena, &call.input, key, .{ .string = full }) catch {};
}

/// Like `pinPath`, normalizing to NFC on macOS.
pub fn pinPathNormalized(h: *const Host, call: *c.ToolCall, key: []const u8) void {
    const path = json.str(call.input, key);
    const full = h.absoluteNormalized(call.arena, call.scope.cwd, path) catch return;
    json.put(call.arena, &call.input, key, .{ .string = full }) catch {};
}

/// Relative to the workspace, with `..` for files outside.
pub fn relative(a: Allocator, scope: *const c.Scope, path: []const u8) Allocator.Error![]const u8 {
    return relativeTo(a, scope.workspace.root, path);
}

/// Relative to `workspace_root`, with `..` for files outside.
pub fn relativeTo(a: Allocator, workspace_root: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (builtin.os.tag.isDarwin()) {
        if (paths.below(workspace_root, path)) |rel| {
            return if (rel.len == 0) "." else rel;
        }
        const norm_root = try nfc.normalize(a, workspace_root);
        const norm_path = try nfc.normalize(a, path);
        const out = std.fs.path.relative(a, "/", null, norm_root, norm_path) catch return path;
        return if (out.len == 0) "." else out;
    }
    const out = std.fs.path.relative(a, "/", null, workspace_root, path) catch return path;
    return if (out.len == 0) "." else out;
}

/// Runs `work(state)` on a worker, then `after(state, result)` on the main
/// thread, then reports the result. `work` allocates in `call.arena`.
pub fn background(
    call: *c.ToolCall,
    cont: c.ToolCont,
    state: anytype,
    comptime work: fn (*@TypeOf(state), Allocator) Allocator.Error!?c.ToolResult,
    comptime after: ?fn (*@TypeOf(state), *c.ToolResult) void,
) void {
    const Job = struct {
        state: @TypeOf(state),
        call: *c.ToolCall,
        cont: c.ToolCont,
        result: ?c.ToolResult = null,

        fn run(_: Allocator, j: *@This()) c.Runtime.Result {
            j.result = work(&j.state, j.call.arena) catch failure(j.call.arena, "Out of memory", false);
            return .{};
        }
        fn finished(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const j: *@This() = @ptrCast(@alignCast(ctx.?));
            if (after) |f| if (j.result) |*r| if (!r.is_error) f(&j.state, r);
            j.cont.func(j.cont.ctx, rt, if (j.result) |*r| r else null);
        }
    };
    const j = call.arena.create(Job) catch @panic("out of memory"); // a lost result would hang the batch
    j.* = .{ .state = state, .call = call, .cont = cont };
    call.scope.rt.spawn(.{ .ctx = j, .func = Job.finished }, Job.run, j) catch @panic("out of memory");
}

/// A failed call. `hard` marks problems the model cannot solve by trying
/// something else.
pub fn failure(a: Allocator, message: []const u8, hard: bool) c.ToolResult {
    return .{
        .content = .{ .string = std.fmt.allocPrint(a, "Error: {s}", .{message}) catch message },
        .is_error = true,
        .hard_failure = hard,
        .structured = json.object(a, .{ .isHardFailure = hard }) catch null,
    };
}

pub fn failed(a: Allocator, hard: bool, comptime fmt: []const u8, args: anytype) Allocator.Error!c.ToolResult {
    return failure(a, try std.fmt.allocPrint(a, fmt, args), hard);
}

test "tools: every definition is complete" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ "Bash", "CreateGoal", "CronCreate", "CronDelete", "CronList", "Edit", "EnterPlanMode", "ExitPlanMode", "GetGoal", "Glob", "Grep", "Monitor", "Monitor stream", "NotebookEdit", "Read", "ScheduleWakeup", "TaskCreate", "TaskGet", "TaskList", "TaskStop", "TaskUpdate", "UpdateGoal", "WebFetch", "Write" }) |name| {
        const s = try spec(a, name);
        try std.testing.expect(s.description.len > 50 and json.get(s.input_schema, "properties") != null);
        // These features do not exist here.
        for ([_][]const u8{ "agent-team", "**ws source**", "AskUserQuestion" }) |word| try std.testing.expect(std.mem.find(u8, s.description, word) == null);
        if (std.mem.eql(u8, name, "TaskStop")) {
            const task_id_desc = json.str(json.get(json.get(s.input_schema, "properties").?, "task_id").?, "description");
            try std.testing.expect(std.ascii.findIgnoreCase(task_id_desc, "teammate") == null);
        }
    }
    const cron_props = json.get((try spec(a, "CronCreate")).input_schema, "properties").?;
    try std.testing.expect(json.get(cron_props, "durable") == null);
    try std.testing.expect(json.get(cron_props, "maxCredits") == null);
    const wakeup_props = json.get((try spec(a, "ScheduleWakeup")).input_schema, "properties").?;
    try std.testing.expect(json.get(wakeup_props, "maxCredits") == null);
}

test "Host.relative: matches NFD workspace root against NFC paths on macOS" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scope: c.Scope = undefined;
    scope.workspace = .{
        .root = "/tmp/cafe\u{0301}",
        .project_root = "/tmp/cafe\u{0301}",
        .write_roots = &.{"/tmp/cafe\u{0301}"},
        .read_roots = &.{"/tmp/cafe\u{0301}"},
    };
    try std.testing.expectEqualStrings("a.txt", try relative(a, &scope, "/tmp/caf\u{00e9}/a.txt"));
    try std.testing.expectEqualStrings("sub/e\u{0301}.txt", try relative(a, &scope, "/tmp/caf\u{00e9}/sub/e\u{0301}.txt"));
    try std.testing.expectEqualStrings(".", try relative(a, &scope, "/tmp/caf\u{00e9}"));
    try std.testing.expectEqualStrings("../other.txt", try relative(a, &scope, "/tmp/other.txt"));
}
