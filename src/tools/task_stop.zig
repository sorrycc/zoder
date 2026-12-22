//! The TaskStop tool: ends a background task by its id. Process ids are not
//! accepted.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const Host = @import("Host.zig");
const Allocator = std.mem.Allocator;

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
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

/// Only reaches what this session started, so it needs no question.
fn permissionTarget(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "TaskStop", .kind = .none, .default = .allow };
}

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const tasks: *Tasks = @ptrCast(@alignCast(ptr));
    const result = stop(tasks, call) catch Host.failure(call.arena, "Out of memory", false);
    cont.func(cont.ctx, call.scope.rt, &result);
}

fn stop(tasks: *Tasks, call: *c.ToolCall) Allocator.Error!c.ToolResult {
    const a = call.arena;
    const id = json.str(call.input, "task_id");
    const task = tasks.stop(id, call.scope.agent_id, .task_stop) catch |e| {
        const known = tasks.find(id);
        const text = switch (e) {
            error.NotFound => try std.fmt.allocPrint(a, "No task found with ID: {s}", .{id}),
            error.NotRunning => try std.fmt.allocPrint(a, "Task {s} is not running (status: {t})", .{ id, known.?.status }),
            error.NotOwner => try std.fmt.allocPrint(a, "Task {s} is owned by {s}; agent {s} cannot stop it.", .{ id, known.?.owner_agent_id orelse "main session", call.scope.agent_id.? }),
        };
        return .{ .content = .{ .string = try std.fmt.allocPrint(a, "<tool_use_error>{s}</tool_use_error>", .{text}) }, .is_error = true };
    };
    const command = if (task.kind == .local_bash) task.command else task.description;
    const v = try json.object(a, .{
        .message = try std.fmt.allocPrint(a, "Successfully stopped task: {s} ({s})", .{ task.public_id, command }),
        .task_id = try a.dupe(u8, task.public_id),
        .task_type = @as([]const u8, @tagName(task.kind)),
        .command = try a.dupe(u8, command),
    });
    return .{ .content = .{ .string = try json.stringifyOpts(a, v, .{ .sort_keys = false }) }, .structured = v };
}
