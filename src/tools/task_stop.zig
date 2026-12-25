//! The TaskStop tool: ends a background task by its id. Process ids are not
//! accepted.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const task_record = @import("../agent/task_record.zig");
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const Allocator = std.mem.Allocator;

const missing_task_id = "Missing required parameter: task_id";

const Context = struct {
    tasks: *Tasks,
    /// Non-null when session persistence is enabled, used to inspect persisted
    /// subagent records left over from an earlier process.
    data: ?DataPaths = null,
};

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .format_validation_error = formatValidationError,
    .permission_target = permissionTarget,
    .run = run,
};

pub fn tool(arena: Allocator, tasks: *Tasks) Allocator.Error!c.Tool {
    return toolWithData(arena, tasks, null);
}

pub fn toolWithData(arena: Allocator, tasks: *Tasks, data: ?DataPaths) Allocator.Error!c.Tool {
    const ctx = try arena.create(Context);
    ctx.* = .{ .tasks = tasks, .data = data };
    return .{ .ptr = ctx, .spec = try Host.spec(arena, "TaskStop"), .vtable = &vtable };
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = true, .concurrency_safe = true };
}

fn validate(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
    return null;
}

fn formatValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    if (detail.issue) |iss| if (iss.keyword == .required) return try model_errors.toolUseError(call.arena, missing_task_id);
    return model_errors.formatSchemaValidationError(call.arena, "TaskStop", call.input, detail);
}

/// Only reaches what this session started, so it needs no question.
fn permissionTarget(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "TaskStop", .kind = .none, .default = .allow };
}

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const ctx: *Context = @ptrCast(@alignCast(ptr));
    const tasks = ctx.tasks;
    const id = json.str(call.input, "task_id");
    var stopped: ?*Tasks.Task = null;
    const result = stop(tasks, call, &stopped) catch |e| switch (e) {
        error.OutOfMemory => Host.failure(call.arena, "Out of memory", false),
    };
    if (stopped) |x| {
        if (Waiting.create(tasks, call, x, result, cont) catch null) |w| return w.look();
        return cont.func(cont.ctx, call.scope.rt, &result);
    }
    if (result.is_error and id.len > 0 and ctx.data != null and tasks.find(id) == null) {
        const Lookup = struct {
            data: DataPaths,
            session_id: []const u8,
            id: []const u8,
            fallback: c.ToolResult,
            io: std.Io,

            fn work(s: *@This(), a: Allocator) Allocator.Error!?c.ToolResult {
                const rec = try task_record.findPersisted(a, s.io, s.data, s.session_id, s.id) orelse return s.fallback;
                const detail = if (rec.status == .interrupted)
                    try std.fmt.allocPrint(a, "Task {s} is not running (status: interrupted). The process that owned this subagent task is no longer running.", .{rec.task_id})
                else
                    try std.fmt.allocPrint(a, "Task {s} is not running (status: {t}).", .{ rec.task_id, rec.status });
                return try model_errors.xmlFailure(a, detail, detail, false);
            }
        };
        return Host.background(call, cont, Lookup{
            .data = ctx.data.?,
            .session_id = call.scope.session_id,
            .id = id,
            .fallback = result,
            .io = call.scope.rt.io,
        }, Lookup.work, null);
    }
    cont.func(cont.ctx, call.scope.rt, &result);
}

const stop_wait_limit_ms = 10_000;
const poll_ms = 20;

/// Agents can still change files while winding down, and shells need to finish
/// exiting and writing `[killed]` before the tool answers.
const Waiting = struct {
    tasks: *Tasks,
    call: *c.ToolCall,
    key: []const u8,
    run: u64,
    result: c.ToolResult,
    cont: c.ToolCont,
    until: i64,

    fn create(tasks: *Tasks, call: *c.ToolCall, x: *const Tasks.Task, result: c.ToolResult, cont: c.ToolCont) Allocator.Error!*Waiting {
        const w = try call.arena.create(Waiting);
        w.* = .{ .tasks = tasks, .call = call, .key = try call.arena.dupe(u8, x.key), .run = x.run, .result = result, .cont = cont, .until = util.monoMs(call.scope.rt.io) + stop_wait_limit_ms };
        return w;
    }

    fn look(w: *Waiting) void {
        const rt = w.call.scope.rt;
        if (w.tasks.ending(w.key, w.run) and !w.call.cancel.requested() and util.monoMs(rt.io) < w.until) {
            if (rt.after(poll_ms, .{ .ctx = w, .func = again })) |_| return else |_| {}
        }
        w.cont.func(w.cont.ctx, rt, &w.result);
    }

    fn again(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const w: *Waiting = @ptrCast(@alignCast(ctx.?));
        w.look();
    }
};

fn stop(tasks: *Tasks, call: *c.ToolCall, stopped: *?*Tasks.Task) Allocator.Error!c.ToolResult {
    const a = call.arena;
    const id = json.str(call.input, "task_id");
    const task = tasks.stop(id, call.scope.agent_id, .task_stop) catch |e| {
        const known = tasks.find(id);
        const text = switch (e) {
            error.NotFound => try std.fmt.allocPrint(a, "No task found with ID: {s}", .{id}),
            error.NotRunning => try std.fmt.allocPrint(a, "Task {s} is not running (status: {t})", .{ known.?.public_id, known.?.status }),
            error.NotOwner => try std.fmt.allocPrint(a, "Task {s} is owned by {s}; agent {s} cannot stop it.", .{ known.?.public_id, known.?.owner_agent_id orelse "main session", call.scope.agent_id.? }),
        };
        const model_msg = if (e == error.NotFound and id.len == 0) missing_task_id else text;
        return try model_errors.xmlFailure(a, model_msg, text, false);
    };
    stopped.* = task;
    const command = if (task.kind == .local_bash) task.command else task.description;
    const v = try json.object(a, .{
        .message = try std.fmt.allocPrint(a, "Successfully stopped task: {s} ({s})", .{ task.public_id, command }),
        .task_id = try a.dupe(u8, task.public_id),
        .task_type = @as([]const u8, @tagName(task.kind)),
        .command = try a.dupe(u8, command),
    });
    return .{ .content = .{ .string = try json.stringifyOpts(a, v, .{ .sort_keys = false }) }, .structured = v };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "task_stop: persisted interrupted agent fallback and XML escaping" {
    const Inbox = @import("../runtime/inbox.zig");
    const Scope = @import("../runtime/Scope.zig");
    const io = testing.io;

    var env = try c.Runtime.Testing.init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{ .root = root, .project = try std.fs.path.join(a, &.{ root, "projects", "p" }) };

    // Write a stale `running` subagent record left over from an earlier process,
    // plus a completed record.
    const sub_dir = try data.subagents(a, "sess1");
    const running_rec: task_record.Record = .{
        .task_id = "a1111111111111111",
        .session_id = "sess1",
        .agent_id = "a2222222222222222",
        .agent_type = "Explore",
        .description = "stale worker",
        .status = .running,
        .created_ms = 1000,
        .updated_ms = 1000,
    };
    const running_path = try std.fmt.allocPrint(a, "{s}/task-{s}.json", .{ sub_dir, running_rec.task_id });
    try task_record.replace(a, io, running_path, try json.stringifyOpts(a, try json.object(a, .{
        .taskId = running_rec.task_id,
        .sessionId = running_rec.session_id,
        .agentId = running_rec.agent_id,
        .agentType = running_rec.agent_type,
        .description = running_rec.description,
        .status = "running",
        .createdAt = running_rec.created_ms,
        .updatedAt = running_rec.updated_ms,
    }), .{ .sort_keys = false }));

    const done_path = try std.fmt.allocPrint(a, "{s}/task-a3333333333333333.json", .{sub_dir});
    try task_record.replace(a, io, done_path, try json.stringifyOpts(a, try json.object(a, .{
        .taskId = "a3333333333333333",
        .sessionId = "sess1",
        .agentId = "a4444444444444444",
        .agentType = "Explore",
        .description = "done worker",
        .status = "completed",
        .createdAt = 1000,
        .updatedAt = 2000,
    }), .{ .sort_keys = false }));

    var inbox: Inbox = .init(testing.allocator);
    defer inbox.deinit();
    const Ctx = struct {
        done: bool = false,
        res: c.ToolResult = .{ .content = .{ .string = "" } },
        fn ignoreFrame(_: *anyopaque, _: *const c.Scope, _: c.Frame) void {}
        fn onRes(ctx: *anyopaque, _: *c.Runtime, res: ?*const c.ToolResult) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (res) |r| s.res = r.*;
            s.done = true;
        }
    };
    var ctx: Ctx = .{};
    var tasks: Tasks = .{ .rt = env.rt, .output = .{ .ptr = &ctx, .emit = Ctx.ignoreFrame }, .inbox = &inbox };
    defer tasks.deinit();
    const view: c.ToolView = .{};
    const scope = try Scope.create(env.rt, .{ .session_id = "sess1", .cwd = root, .tools = &view });
    defer scope.release();
    const stop_tool = try toolWithData(a, &tasks, data);

    const callStop = struct {
        fn go(rt: *c.Runtime, s: *Ctx, sc: *c.Scope, t: c.Tool, alloc: Allocator, tid: []const u8) !c.ToolResult {
            var cancel: c.Cancel = .{};
            var tc: c.ToolCall = .{
                .id = "ts1",
                .name = "TaskStop",
                .input = try json.object(alloc, .{ .task_id = tid }),
                .message_uuid = @splat('0'),
                .scope = sc,
                .arena = alloc,
                .cancel = &cancel,
            };
            s.done = false;
            t.vtable.run(t.ptr, &tc, .{ .ctx = s, .func = Ctx.onRes });
            rt.pumpUntil(&s.done);
            return s.res;
        }
    }.go;

    // 1. Stale `running` record is reported as interrupted (not "No task found") and reconciled on disk.
    const r_int = try callStop(env.rt, &ctx, scope, stop_tool, a, "a1111111111111111");
    try testing.expect(r_int.is_error);
    try testing.expectEqualStrings(
        "<tool_use_error>Task a1111111111111111 is not running (status: interrupted). The process that owned this subagent task is no longer running.</tool_use_error>",
        r_int.content.string,
    );
    const on_disk = util.readFile(a, io, running_path, 4096).?;
    try testing.expect(std.mem.find(u8, on_disk, "\"status\":\"interrupted\"") != null);

    // 2. Lookup by unique agent_id finds the completed persisted record.
    const r_done = try callStop(env.rt, &ctx, scope, stop_tool, a, "a4444444444444444");
    try testing.expect(r_done.is_error);
    try testing.expectEqualStrings(
        "<tool_use_error>Task a3333333333333333 is not running (status: completed).</tool_use_error>",
        r_done.content.string,
    );

    // 3. Unknown task_id escapes XML characters inside <tool_use_error>.
    const r_xml = try callStop(env.rt, &ctx, scope, stop_tool, a, "a<b>&c");
    try testing.expect(r_xml.is_error);
    try testing.expectEqualStrings(
        "<tool_use_error>No task found with ID: a&lt;b&gt;&amp;c</tool_use_error>",
        r_xml.content.string,
    );
}
