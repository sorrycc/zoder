//! The TaskStop tool: ends a background task by its id. Process ids are not
//! accepted.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const Allocator = std.mem.Allocator;

const missing_task_id = "Missing required parameter: task_id";

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .format_validation_error = formatValidationError,
    .permission_target = permissionTarget,
    .run = run,
};

pub fn tool(arena: Allocator, tasks: *Tasks) Allocator.Error!c.Tool {
    return .{ .ptr = tasks, .spec = try Host.spec(arena, "TaskStop"), .vtable = &vtable };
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
    const tasks: *Tasks = @ptrCast(@alignCast(ptr));
    var stopped: ?*Tasks.Task = null;
    const result = stop(tasks, call, &stopped) catch Host.failure(call.arena, "Out of memory", false);
    if (stopped) |x| if (Waiting.create(tasks, call, x, result, cont) catch null) |w| return w.look();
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
