//! The persistent task list tools: TaskCreate, TaskGet, TaskList, and
//! TaskUpdate, plus periodic task_reminder generation. Follows QC
//! `tools/taskTools.ts`, `attachments/generators/task-generators.ts`, and
//! `attachments/models/task-attachments.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const task_store = @import("task_store.zig");
const TaskStore = task_store.TaskStore;
const Task = task_store.Task;
const Allocator = std.mem.Allocator;

const turns_since_update: usize = 10;
const turns_between_reminders: usize = 10;

pub const reminder_prefix = "<system-reminder>\nThe task tools haven't been used recently.";

const batch_steer =
    "TaskCreate creates ONE task per call and has no `tasks` or `todos` parameter. Call TaskCreate once per task, passing `subject` (a brief title) and `description` (what needs to be done) as top-level string parameters.";
const agent_steer =
    "This call used Agent-tool parameters (`prompt`/`subagent_type`). TaskCreate adds an item to the task list and takes `subject` and `description` string parameters. To delegate work to a subagent, use the Agent tool instead.";

pub const TaskTools = struct {
    store: *TaskStore,
    hooks: c.Hooks,

    pub fn createTool(t: *TaskTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{ .ptr = t, .spec = try Host.spec(arena, "TaskCreate"), .vtable = &create_vtable };
    }

    pub fn getTool(t: *TaskTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{ .ptr = t, .spec = try Host.spec(arena, "TaskGet"), .vtable = &get_vtable };
    }

    pub fn listTool(t: *TaskTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{ .ptr = t, .spec = try Host.spec(arena, "TaskList"), .vtable = &list_vtable };
    }

    pub fn updateTool(t: *TaskTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{ .ptr = t, .spec = try Host.spec(arena, "TaskUpdate"), .vtable = &update_vtable };
    }
};

fn from(ptr: *anyopaque) *TaskTools {
    return @ptrCast(@alignCast(ptr));
}

fn noValidate(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
    return null;
}

// ---- vtables ----------------------------------------------------------------

const create_vtable: c.Tool.VTable = .{
    .normalize = normalizeCreate,
    .traits = createTraits,
    .validate = noValidate,
    .steer = steerCreate,
    .format_validation_error = formatCreateValidationError,
    .permission_target = createPermission,
    .run = runCreate,
};

const get_vtable: c.Tool.VTable = .{
    .traits = readTraits,
    .validate = noValidate,
    .format_validation_error = formatGetValidationError,
    .permission_target = getPermission,
    .run = runGet,
};

const list_vtable: c.Tool.VTable = .{
    .traits = readTraits,
    .validate = noValidate,
    .format_validation_error = formatListValidationError,
    .permission_target = listPermission,
    .run = runList,
};

const update_vtable: c.Tool.VTable = .{
    .normalize = normalizeUpdate,
    .traits = updateTraits,
    .validate = noValidate,
    .format_validation_error = formatUpdateValidationError,
    .permission_target = updatePermission,
    .run = runUpdate,
};

fn formatCreateValidationError(ptr: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    if (steerCreate(ptr, call) != null) return try model_errors.toolUseError(call.arena, detail.message);
    return try model_errors.formatValidationWithFallback(call.arena, "TaskCreate", call.input, detail);
}

fn formatGetValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    return try model_errors.formatValidationWithFallback(call.arena, "TaskGet", call.input, detail);
}

fn formatListValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    return try model_errors.formatValidationWithFallback(call.arena, "TaskList", call.input, detail);
}

fn formatUpdateValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    return try model_errors.formatValidationWithFallback(call.arena, "TaskUpdate", call.input, detail);
}

fn createTraits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = false };
}

fn readTraits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = true, .concurrency_safe = true };
}

fn updateTraits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = true };
}

fn createPermission(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "TaskCreate", .kind = .none, .default = .allow };
}

fn getPermission(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "TaskGet", .kind = .none, .default = .allow };
}

fn listPermission(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "TaskList", .kind = .none, .default = .allow };
}

fn updatePermission(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "TaskUpdate", .kind = .none, .default = .allow };
}

// ---- input normalization & steering -----------------------------------------

fn isNonEmptyString(v: ?json.Value) bool {
    const x = v orelse return false;
    return x == .string and util.trimSpace(x.string).len > 0;
}

fn looksLikeBatchInput(v: json.Value) bool {
    if (v != .object) return false;
    return v.object.contains("tasks") or v.object.contains("todos");
}

fn hasAgentToolParams(v: json.Value) bool {
    if (v != .object) return false;
    return v.object.contains("prompt") or v.object.contains("subagent_type");
}

fn hasBothRequiredFields(v: json.Value) bool {
    if (v != .object) return false;
    return isNonEmptyString(v.object.get("subject")) and isNonEmptyString(v.object.get("description"));
}

fn truncateSubject(description: []const u8) []const u8 {
    const trimmed = util.trimSpace(description);
    var count: usize = 0;
    var cut: usize = trimmed.len;
    var i: usize = 0;
    while (i < trimmed.len) {
        const len = std.unicode.utf8ByteSequenceLength(trimmed[i]) catch 1;
        const next = @min(i + len, trimmed.len);
        count += 1;
        if (count == 80) {
            cut = next;
        } else if (count > 80) {
            break;
        }
        i = next;
    }
    if (count <= 80) return trimmed;
    const prefix = trimmed[0..cut];
    if (std.mem.findScalarLast(u8, prefix, ' ')) |last_space| {
        if (util.utf16Len(prefix[0..last_space]) > 40) return util.trimSpace(prefix[0..last_space]);
    }
    return util.trimSpace(prefix);
}

fn normalizeCreate(_: *anyopaque, call: *c.ToolCall) void {
    coerceTaskCreateInput(call.arena, &call.input) catch {};
}

fn coerceTaskCreateInput(a: Allocator, value: *json.Value) Allocator.Error!void {
    if (value.* != .object or looksLikeBatchInput(value.*)) return;
    if (hasAgentToolParams(value.*) and !hasBothRequiredFields(value.*)) return;

    var input = try json.shallowCopy(a, value.*);
    var changed = false;

    if (!input.object.contains("subject") and !input.object.contains("description")) {
        if (input.object.get("task")) |task_val| {
            if (isNonEmptyString(task_val)) {
                _ = input.object.orderedRemove("task");
                try json.put(a, &input, "description", task_val);
                changed = true;
            } else if (task_val == .object) {
                if (looksLikeBatchInput(task_val)) return;
                if (hasAgentToolParams(task_val) and !hasBothRequiredFields(task_val)) return;
                _ = input.object.orderedRemove("task");
                for (task_val.object.keys(), task_val.object.values()) |k, v| {
                    try json.put(a, &input, k, v);
                }
                changed = true;
            } else {
                return;
            }
        }
    }

    const Alias = struct { sources: []const []const u8, target: []const u8 };
    const aliases = [_]Alias{
        .{ .sources = &.{ "title", "name" }, .target = "subject" },
        .{ .sources = &.{"content"}, .target = "description" },
        .{ .sources = &.{"active_form"}, .target = "activeForm" },
    };
    for (aliases) |al| {
        for (al.sources) |src| {
            if (input.object.contains(src) and !input.object.contains(al.target) and isNonEmptyString(input.object.get(src))) {
                const v = input.object.get(src).?;
                try json.put(a, &input, al.target, v);
                _ = input.object.orderedRemove(src);
                changed = true;
            }
        }
    }

    if (isNonEmptyString(input.object.get("subject")) and !input.object.contains("description")) {
        try json.put(a, &input, "description", input.object.get("subject").?);
        changed = true;
    } else if (isNonEmptyString(input.object.get("description")) and !input.object.contains("subject")) {
        const desc = input.object.get("description").?.string;
        try json.put(a, &input, "subject", .{ .string = truncateSubject(desc) });
        changed = true;
    }

    if (hasBothRequiredFields(input)) {
        var keep = json.emptyObject();
        for (input.object.keys(), input.object.values()) |k, v| {
            const allowed = std.mem.eql(u8, k, "subject") or
                std.mem.eql(u8, k, "description") or
                (std.mem.eql(u8, k, "activeForm") and v == .string) or
                (std.mem.eql(u8, k, "metadata") and v == .object);
            if (allowed) {
                try json.put(a, &keep, k, v);
            } else {
                changed = true;
            }
        }
        input = keep;
    }

    if (changed) value.* = input;
}

fn steerCreate(_: *anyopaque, call: *const c.ToolCall) ?[]const u8 {
    if (call.input != .object) return null;
    const wrapped = if (call.input.object.get("task")) |t| (if (t == .object) t else null) else null;
    if (looksLikeBatchInput(call.input) or (wrapped != null and looksLikeBatchInput(wrapped.?))) {
        return batch_steer;
    }
    if ((hasAgentToolParams(call.input) or (wrapped != null and hasAgentToolParams(wrapped.?))) and !hasBothRequiredFields(call.input)) {
        return agent_steer;
    }
    return null;
}

fn normalizeUpdate(_: *anyopaque, call: *c.ToolCall) void {
    coerceTaskUpdateInput(call.arena, &call.input) catch {};
}

fn coerceTaskUpdateInput(a: Allocator, value: *json.Value) Allocator.Error!void {
    if (value.* != .object) return;
    var input = try json.shallowCopy(a, value.*);
    var changed = false;
    const Alias = struct { sources: []const []const u8, target: []const u8 };
    const aliases = [_]Alias{
        .{ .sources = &.{ "id", "task_id" }, .target = "taskId" },
        .{ .sources = &.{"active_form"}, .target = "activeForm" },
    };
    for (aliases) |al| {
        for (al.sources) |src| {
            if (input.object.contains(src) and !input.object.contains(al.target) and isNonEmptyString(input.object.get(src))) {
                const v = input.object.get(src).?;
                try json.put(a, &input, al.target, v);
                _ = input.object.orderedRemove(src);
                changed = true;
            }
        }
    }
    if (changed) value.* = input;
}

// ---- TaskCreate -------------------------------------------------------------

const HookBlock = struct {
    reason: []const u8,
    stopped: bool,
};

fn hookBlockReason(o: *const c.HookOutcome) ?HookBlock {
    const reason = if (o.stop_reason.len > 0) o.stop_reason else if (o.reason.len > 0) o.reason else "No reason provided";
    if (o.stop) return .{ .reason = reason, .stopped = true };
    if (o.decision == .deny) return .{ .reason = reason, .stopped = false };
    return null;
}

fn cloneTask(a: Allocator, t: Task) Allocator.Error!Task {
    const blocks = try a.alloc([]const u8, t.blocks.len);
    for (blocks, t.blocks) |*slot, s| slot.* = try a.dupe(u8, s);
    const blocked_by = try a.alloc([]const u8, t.blocked_by.len);
    for (blocked_by, t.blocked_by) |*slot, s| slot.* = try a.dupe(u8, s);
    return .{
        .id = try a.dupe(u8, t.id),
        .subject = try a.dupe(u8, t.subject),
        .description = try a.dupe(u8, t.description),
        .active_form = if (t.active_form) |s| try a.dupe(u8, s) else null,
        .owner = if (t.owner) |s| try a.dupe(u8, s) else null,
        .status = t.status,
        .blocks = blocks,
        .blocked_by = blocked_by,
        .metadata = if (t.metadata) |m| try json.clone(a, m) else null,
        .business_info = if (t.business_info) |b| try json.clone(a, b) else null,
    };
}

fn taskFailure(a: Allocator, msg: []const u8, stopped: bool) c.ToolResult {
    if (stopped) return Host.failure(a, msg, false);
    return model_errors.xmlFailure(a, msg, msg, true) catch Host.failure(a, msg, true);
}

fn cloneToolResult(a: Allocator, r: c.ToolResult) Allocator.Error!c.ToolResult {
    var out = r;
    out.content = try json.clone(a, r.content);
    if (r.error_message) |m| out.error_message = try a.dupe(u8, m);
    if (r.structured) |st| out.structured = try json.clone(a, st);
    return out;
}

fn runCreate(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const tools = from(ptr);
    const State = struct {
        tools: *TaskTools,
        call: *c.ToolCall,
        cont: c.ToolCont,
        input: task_store.CreateInput,
        task: ?Task = null,
        err_msg: ?[]const u8 = null,
        block: ?HookBlock = null,

        fn createJob(job_arena: Allocator, s: *@This()) c.Runtime.Result {
            s.task = s.tools.store.createTask(job_arena, s.input) catch |err| {
                s.err_msg = storeErrorMessage(err);
                return .{};
            };
            return .{};
        }

        fn afterCreate(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            const a = s.call.arena;
            if (s.err_msg) |msg| {
                const res = taskFailure(a, msg, false);
                return s.cont.func(s.cont.ctx, rt, &res);
            }
            // Copy task from job_arena into call.arena before job_arena is freed.
            const task = cloneTask(a, s.task.?) catch {
                const res = Host.failure(a, "Out of memory", true);
                return s.cont.func(s.cont.ctx, rt, &res);
            };
            s.task = task;
            if (s.call.cancel.requested()) return s.rollback(rt, "Operation cancelled", true);
            const payload = json.object(a, .{
                .task_id = task.id,
                .task_subject = task.subject,
                .task_description = task.description,
            }) catch {
                return s.rollback(rt, "Out of memory", false);
            };
            const h = s.tools.hooks;
            h.fire(h.ptr, s.call.scope, .TaskCreated, payload, .{ .ctx = s, .func = afterHook });
        }

        fn afterHook(ctx: ?*anyopaque, rt: *c.Runtime, o: *const c.HookOutcome) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            const a = s.call.arena;
            if (hookBlockReason(o)) |b| {
                return s.rollback(rt, a.dupe(u8, b.reason) catch b.reason, b.stopped);
            }
            if (s.call.cancel.requested()) return s.rollback(rt, "Operation cancelled", true);
            const task = s.task.?;
            const res = buildCreateSuccess(a, task) catch Host.failure(a, "Out of memory", true);
            s.cont.func(s.cont.ctx, rt, &res);
        }

        fn rollback(s: *@This(), rt: *c.Runtime, reason: []const u8, stopped: bool) void {
            s.block = .{ .reason = reason, .stopped = stopped };
            rt.spawn(.{ .ctx = s, .func = afterRollback }, rollbackJob, s) catch {
                const res = Host.failure(s.call.arena, reason, !stopped);
                s.cont.func(s.cont.ctx, rt, &res);
            };
        }

        fn rollbackJob(job_arena: Allocator, s: *@This()) c.Runtime.Result {
            _ = s.tools.store.deleteTask(job_arena, s.task.?.id, null) catch {};
            return .{};
        }

        fn afterRollback(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            const b = s.block.?;
            const res = taskFailure(s.call.arena, b.reason, b.stopped);
            s.cont.func(s.cont.ctx, rt, &res);
        }
    };
    const in = call.input;
    const af = if (json.get(in, "activeForm")) |v| (if (v == .string) v.string else null) else null;
    const meta = if (json.get(in, "metadata")) |v| (if (v == .object) v else null) else null;
    const state = call.arena.create(State) catch @panic("out of memory");
    state.* = .{
        .tools = tools,
        .call = call,
        .cont = cont,
        .input = .{
            .subject = json.str(in, "subject"),
            .description = json.str(in, "description"),
            .active_form = af,
            .metadata = meta,
        },
    };
    call.scope.rt.spawn(.{ .ctx = state, .func = State.afterCreate }, State.createJob, state) catch @panic("out of memory");
}

fn buildCreateSuccess(a: Allocator, task: Task) Allocator.Error!c.ToolResult {
    return .{
        .content = .{ .string = try std.fmt.allocPrint(a, "Task #{s} created successfully: {s}", .{ task.id, task.subject }) },
        .structured = try json.object(a, .{
            .task = .{ .id = task.id, .subject = task.subject },
        }),
    };
}

// ---- TaskGet ----------------------------------------------------------------

fn runGet(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const tools = from(ptr);
    const State = struct {
        store: *TaskStore,
        call: *c.ToolCall,
        cont: c.ToolCont,
        task_id: []const u8,
        result: ?c.ToolResult = null,

        fn work(job_arena: Allocator, s: *@This()) c.Runtime.Result {
            s.result = getJob(s.store, job_arena, s.task_id) catch Host.failure(job_arena, "Out of memory", true);
            return .{};
        }

        fn done(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            const res = cloneToolResult(s.call.arena, s.result.?) catch Host.failure(s.call.arena, "Out of memory", true);
            s.cont.func(s.cont.ctx, rt, &res);
        }
    };
    const state = call.arena.create(State) catch @panic("out of memory");
    state.* = .{
        .store = tools.store,
        .call = call,
        .cont = cont,
        .task_id = json.str(call.input, "taskId"),
    };
    call.scope.rt.spawn(.{ .ctx = state, .func = State.done }, State.work, state) catch @panic("out of memory");
}

fn getJob(store: *TaskStore, a: Allocator, task_id: []const u8) Allocator.Error!c.ToolResult {
    const maybe = store.getTask(a, task_id) catch |err| return taskFailure(a, storeErrorMessage(err), false);
    if (maybe == null or maybe.?.isInternal()) {
        return .{
            .content = .{ .string = "Task not found" },
            .structured = try json.object(a, .{ .task = @as(json.Value, .null) }),
        };
    }
    const task = maybe.?;
    return .{
        .content = .{ .string = try formatTaskDetails(a, task) },
        .structured = try buildTaskGetOutput(a, task),
    };
}

fn formatTaskDetails(a: Allocator, task: Task) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Task #{s}: {s}\nStatus: {s}\nDescription: {s}", .{ task.id, task.subject, @tagName(task.status), task.description });
    if (task.blocked_by.len > 0) {
        try out.appendSlice(a, "\nBlocked by: ");
        for (task.blocked_by, 0..) |id, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try out.print(a, "#{s}", .{id});
        }
    }
    if (task.blocks.len > 0) {
        try out.appendSlice(a, "\nBlocks: ");
        for (task.blocks, 0..) |id, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try out.print(a, "#{s}", .{id});
        }
    }
    return out.items;
}

fn buildTaskGetOutput(a: Allocator, task: Task) Allocator.Error!json.Value {
    var blocks = json.emptyArray(a);
    for (task.blocks) |id| try json.push(&blocks, .{ .string = id });
    var blocked_by = json.emptyArray(a);
    for (task.blocked_by) |id| try json.push(&blocked_by, .{ .string = id });
    return json.object(a, .{
        .task = .{
            .id = task.id,
            .subject = task.subject,
            .description = task.description,
            .status = @as([]const u8, @tagName(task.status)),
            .blocks = blocks,
            .blockedBy = blocked_by,
        },
    });
}

// ---- TaskList ---------------------------------------------------------------

fn runList(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const tools = from(ptr);
    const State = struct {
        store: *TaskStore,
        call: *c.ToolCall,
        cont: c.ToolCont,
        result: ?c.ToolResult = null,

        fn work(job_arena: Allocator, s: *@This()) c.Runtime.Result {
            s.result = listJob(s.store, job_arena) catch Host.failure(job_arena, "Out of memory", true);
            return .{};
        }

        fn done(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            const res = cloneToolResult(s.call.arena, s.result.?) catch Host.failure(s.call.arena, "Out of memory", true);
            s.cont.func(s.cont.ctx, rt, &res);
        }
    };
    const state = call.arena.create(State) catch @panic("out of memory");
    state.* = .{ .store = tools.store, .call = call, .cont = cont };
    call.scope.rt.spawn(.{ .ctx = state, .func = State.done }, State.work, state) catch @panic("out of memory");
}

fn listJob(store: *TaskStore, a: Allocator) Allocator.Error!c.ToolResult {
    const tasks = store.listTasks(a) catch |err| return taskFailure(a, storeErrorMessage(err), false);
    const built = try buildTaskList(a, tasks);
    return .{
        .content = .{ .string = built.text },
        .structured = built.structured,
    };
}

const BuiltList = struct {
    text: []const u8,
    structured: json.Value,
};

fn buildTaskList(a: Allocator, tasks: []const Task) Allocator.Error!BuiltList {
    var completed: std.StringHashMapUnmanaged(void) = .empty;
    for (tasks) |t| if (t.status == .completed) try completed.put(a, t.id, {});

    var arr = json.emptyArray(a);
    var text: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (tasks) |t| {
        if (t.isInternal()) continue;
        var open_blockers: std.ArrayList([]const u8) = .empty;
        for (t.blocked_by) |id| if (!completed.contains(id)) try open_blockers.append(a, id);

        if (count > 0) try text.append(a, '\n');
        count += 1;
        try text.print(a, "#{s} [{s}] {s}", .{ t.id, @tagName(t.status), t.subject });
        if (t.owner) |own| if (own.len > 0) try text.print(a, " ({s})", .{own});
        if (open_blockers.items.len > 0) {
            try text.appendSlice(a, " [blocked by ");
            for (open_blockers.items, 0..) |id, i| {
                if (i > 0) try text.appendSlice(a, ", ");
                try text.print(a, "#{s}", .{id});
            }
            try text.append(a, ']');
        }

        var blocked_arr = json.emptyArray(a);
        for (open_blockers.items) |id| try json.push(&blocked_arr, .{ .string = id });
        var item = json.emptyObject();
        try json.put(a, &item, "id", .{ .string = t.id });
        try json.put(a, &item, "subject", .{ .string = t.subject });
        try json.put(a, &item, "status", .{ .string = @tagName(t.status) });
        if (t.owner) |own| if (own.len > 0) try json.put(a, &item, "owner", .{ .string = own });
        try json.put(a, &item, "blockedBy", blocked_arr);
        try json.push(&arr, item);
    }

    return .{
        .text = if (count == 0) "No tasks found" else text.items,
        .structured = try json.object(a, .{ .tasks = arr }),
    };
}

// ---- TaskUpdate -------------------------------------------------------------

fn parseUpdateInput(a: Allocator, in: json.Value) Allocator.Error!task_store.UpdateInput {
    var out: task_store.UpdateInput = .{};
    if (json.get(in, "subject")) |v| if (v == .string) {
        out.subject = v.string;
    };
    if (json.get(in, "description")) |v| if (v == .string) {
        out.description = v.string;
    };
    if (json.get(in, "activeForm")) |v| if (v == .string) {
        out.active_form = v.string;
    };
    if (json.get(in, "status")) |v| if (v == .string) {
        out.status = std.meta.stringToEnum(task_store.UpdateStatus, v.string);
    };
    if (json.get(in, "owner")) |v| if (v == .string) {
        out.owner = .{ .set = v.string };
    };
    if (json.get(in, "metadata")) |v| if (v == .object) {
        out.metadata = v;
    };
    if (json.get(in, "addBlocks")) |v| if (v == .array) {
        var list: std.ArrayList([]const u8) = .empty;
        for (v.array.items) |item| if (item == .string) try list.append(a, item.string);
        out.add_blocks = list.items;
    };
    if (json.get(in, "addBlockedBy")) |v| if (v == .array) {
        var list: std.ArrayList([]const u8) = .empty;
        for (v.array.items) |item| if (item == .string) try list.append(a, item.string);
        out.add_blocked_by = list.items;
    };
    return out;
}

fn containsString(list: []const []const u8, needle: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s, needle)) return true;
    return false;
}

fn optStringEql(x: ?[]const u8, y: []const u8) bool {
    const s = x orelse return false;
    return std.mem.eql(u8, s, y);
}

fn runUpdate(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const tools = from(ptr);
    const State = struct {
        tools: *TaskTools,
        call: *c.ToolCall,
        cont: c.ToolCont,
        task_id: []const u8,
        updates: task_store.UpdateInput = .{},
        lease: ?TaskStore.Lease = null,
        current: ?Task = null,
        err_msg: ?[]const u8 = null,
        err_hard: bool = true,
        not_found: bool = false,
        result: ?c.ToolResult = null,

        fn releaseLease(s: *@This()) void {
            if (s.lease) |*l| {
                l.release();
                s.lease = null;
            }
        }

        fn failWith(s: *@This(), rt: *c.Runtime, msg: []const u8, hard: bool) void {
            s.releaseLease();
            const a = s.call.arena;
            const res = buildUpdateFailure(a, s.task_id, msg, hard) catch Host.failure(a, msg, hard);
            s.cont.func(s.cont.ctx, rt, &res);
        }

        fn acquireAndRead(job_arena: Allocator, s: *@This()) c.Runtime.Result {
            s.lease = s.tools.store.acquireTaskLease(s.task_id, s.call.cancel) catch |err| {
                s.err_msg = storeErrorMessage(err);
                s.err_hard = err != error.Canceled;
                return .{};
            };
            const cur = s.tools.store.getTask(job_arena, s.task_id) catch |err| {
                s.releaseLease();
                s.err_msg = storeErrorMessage(err);
                return .{};
            };
            if (cur == null or cur.?.isInternal()) {
                s.releaseLease();
                s.not_found = true;
                return .{};
            }
            s.current = cur;
            return .{};
        }

        fn afterRead(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            const a = s.call.arena;
            if (s.err_msg) |msg| return s.failWith(rt, msg, s.err_hard);
            if (s.not_found) {
                const res = buildUpdateNotFound(a, s.task_id) catch Host.failure(a, "Out of memory", true);
                return s.cont.func(s.cont.ctx, rt, &res);
            }
            const cur = cloneTask(a, s.current.?) catch return s.failWith(rt, "Out of memory", true);
            s.current = cur;
            if (s.call.cancel.requested()) return s.failWith(rt, "Operation cancelled", false);
            if (s.updates.status == .completed and cur.status != .completed) {
                const payload = json.object(a, .{
                    .task_id = cur.id,
                    .task_subject = cur.subject,
                    .task_description = cur.description,
                }) catch return s.failWith(rt, "Out of memory", true);
                const h = s.tools.hooks;
                return h.fire(h.ptr, s.call.scope, .TaskCompleted, payload, .{ .ctx = s, .func = afterHook });
            }
            s.startApply(rt);
        }

        fn afterHook(ctx: ?*anyopaque, rt: *c.Runtime, o: *const c.HookOutcome) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            if (hookBlockReason(o)) |b| {
                const reason = s.call.arena.dupe(u8, b.reason) catch b.reason;
                return s.failWith(rt, reason, !b.stopped);
            }
            if (s.call.cancel.requested()) return s.failWith(rt, "Operation cancelled", false);
            s.startApply(rt);
        }

        fn startApply(s: *@This(), rt: *c.Runtime) void {
            rt.spawn(.{ .ctx = s, .func = afterApply }, applyJob, s) catch s.failWith(rt, "Out of memory", true);
        }

        fn applyJob(job_arena: Allocator, s: *@This()) c.Runtime.Result {
            defer s.releaseLease();
            const cur = s.current.?;
            const u = s.updates;

            var fields: std.ArrayList([]const u8) = .empty;
            if (u.subject) |v| if (!std.mem.eql(u8, v, cur.subject)) {
                fields.append(job_arena, "subject") catch return oomResult(s);
            };
            if (u.description) |v| if (!std.mem.eql(u8, v, cur.description)) {
                fields.append(job_arena, "description") catch return oomResult(s);
            };
            if (u.active_form) |v| if (!optStringEql(cur.active_form, v)) {
                fields.append(job_arena, "activeForm") catch return oomResult(s);
            };
            if (u.owner == .set and !optStringEql(cur.owner, u.owner.set)) {
                fields.append(job_arena, "owner") catch return oomResult(s);
            }
            if (u.metadata != null) {
                fields.append(job_arena, "metadata") catch return oomResult(s);
            }
            if (u.status) |st| if (st != .deleted and !std.mem.eql(u8, @tagName(st), @tagName(cur.status))) {
                fields.append(job_arena, "status") catch return oomResult(s);
            };
            if (u.add_blocks) |list| {
                for (list) |id| if (!containsString(cur.blocks, id)) {
                    fields.append(job_arena, "blocks") catch return oomResult(s);
                    break;
                };
            }
            if (u.add_blocked_by) |list| {
                for (list) |id| if (!containsString(cur.blocked_by, id)) {
                    fields.append(job_arena, "blockedBy") catch return oomResult(s);
                    break;
                };
            }

            const updated = s.tools.store.updateTaskWithinLease(job_arena, s.task_id, u) catch |err| {
                s.err_msg = storeErrorMessage(err);
                return .{};
            };
            if (updated == null) {
                fields.clearRetainingCapacity();
                fields.append(job_arena, "deleted") catch return oomResult(s);
            }
            s.result = buildUpdateSuccess(job_arena, s.task_id, cur.status, if (updated) |t| t.status else null, fields.items) catch {
                s.err_msg = "Out of memory";
                return .{};
            };
            return .{};
        }

        fn oomResult(s: *@This()) c.Runtime.Result {
            s.err_msg = "Out of memory";
            return .{};
        }

        fn afterApply(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            if (s.err_msg) |msg| return s.failWith(rt, msg, true);
            const res = cloneToolResult(s.call.arena, s.result.?) catch return s.failWith(rt, "Out of memory", true);
            s.cont.func(s.cont.ctx, rt, &res);
        }
    };

    const state = call.arena.create(State) catch @panic("out of memory");
    state.* = .{
        .tools = tools,
        .call = call,
        .cont = cont,
        .task_id = json.str(call.input, "taskId"),
        .updates = parseUpdateInput(call.arena, call.input) catch @panic("out of memory"),
    };
    call.scope.rt.spawn(.{ .ctx = state, .func = State.afterRead }, State.acquireAndRead, state) catch @panic("out of memory");
}

fn buildUpdateNotFound(a: Allocator, task_id: []const u8) Allocator.Error!c.ToolResult {
    return .{
        .content = .{ .string = "Task not found" },
        .structured = try json.object(a, .{
            .success = false,
            .taskId = task_id,
            .updatedFields = json.emptyArray(a),
            .@"error" = "Task not found",
        }),
    };
}

fn buildUpdateFailure(a: Allocator, task_id: []const u8, msg: []const u8, hard: bool) Allocator.Error!c.ToolResult {
    return .{
        .content = .{ .string = if (hard) try model_errors.toolUseError(a, msg) else try std.fmt.allocPrint(a, "Error: {s}", .{msg}) },
        .is_error = true,
        .hard_failure = hard,
        .error_message = msg,
        .structured = try json.object(a, .{
            .success = false,
            .taskId = task_id,
            .updatedFields = json.emptyArray(a),
            .@"error" = msg,
            .isHardFailure = hard,
        }),
    };
}

fn buildUpdateSuccess(a: Allocator, task_id: []const u8, prev_status: task_store.Status, next_status: ?task_store.Status, fields: []const []const u8) Allocator.Error!c.ToolResult {
    const summary = if (fields.len > 0)
        try std.fmt.allocPrint(a, "Updated task #{s} {s}", .{ task_id, try std.mem.join(a, ", ", fields) })
    else
        try std.fmt.allocPrint(a, "Updated task #{s}", .{task_id});

    var fields_arr = json.emptyArray(a);
    for (fields) |f| try json.push(&fields_arr, .{ .string = f });

    var structured = try json.object(a, .{
        .success = true,
        .taskId = task_id,
        .updatedFields = fields_arr,
    });
    if (next_status) |ns| if (ns != prev_status) {
        try json.put(a, &structured, "statusChange", try json.object(a, .{
            .from = @as([]const u8, @tagName(prev_status)),
            .to = @as([]const u8, @tagName(ns)),
        }));
    };
    return .{
        .content = .{ .string = summary },
        .structured = structured,
    };
}

fn storeErrorMessage(err: task_store.Error) []const u8 {
    return switch (err) {
        error.OutOfMemory => "Out of memory",
        error.NotFound => "Task not found",
        error.Busy => "Task list is locked by another operation",
        error.Canceled => "Operation cancelled",
        error.IoFailed => "Task storage I/O error",
    };
}

// ---- periodic task reminder -------------------------------------------------

/// Produces a `<system-reminder>` for pending/in-progress tasks when `TaskUpdate`
/// has not been called (nor a reminder sent) for at least 10 non-thinking
/// assistant turns. Returns null when disabled, throttled, or all tasks are completed.
pub fn reminder(
    a: Allocator,
    store: ?*const TaskStore,
    env: *const std.process.Environ.Map,
    tools: *const c.ToolView,
    messages: []const types.Message,
) Allocator.Error!?[]const u8 {
    const s = store orelse return null;
    if (!tools.contains("TaskUpdate")) return null;
    if (messages.len == 0) return null;
    if (std.mem.eql(u8, util.getenv(env, "QODER_TASK_REMINDER_MODE"), "off")) return null;

    const counts = deriveReminderCounts(messages);
    if (counts.turns_since_update < turns_since_update or counts.turns_since_reminder < turns_between_reminders) {
        return null;
    }

    const tasks = s.listTasks(a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var has_open = false;
    for (tasks) |t| if (t.status != .completed) {
        has_open = true;
        break;
    };
    if (!has_open) return null;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a,
        \\<system-reminder>
        \\The task tools haven't been used recently. If you're working on tasks that would benefit from tracking progress, consider using TaskCreate to add new tasks and TaskUpdate to update task status (set to in_progress when starting, completed when done). Also consider cleaning up the task list if it has become stale. Only use these if relevant to the current work. This is just a gentle reminder - ignore if not applicable.
        \\
    );
    if (tasks.len > 0) {
        try out.appendSlice(a, "\n\nHere are the existing tasks:\n\n");
        for (tasks, 0..) |t, i| {
            if (i > 0) try out.append(a, '\n');
            try out.print(a, "#{s}. [{s}] {s}", .{ t.id, @tagName(t.status), t.subject });
        }
    }
    try out.appendSlice(a, "\n</system-reminder>");
    return out.items;
}

const ReminderCounts = struct {
    turns_since_update: usize,
    turns_since_reminder: usize,
};

fn deriveReminderCounts(messages: []const types.Message) ReminderCounts {
    var since_update: usize = 0;
    var since_reminder: usize = 0;
    var found_update = false;
    var found_reminder = false;

    var i = messages.len;
    while (i > 0) {
        i -= 1;
        const m = messages[i];
        switch (m.role) {
            .assistant => {
                if (isThinkingOnly(m.blocks)) continue;
                if (!found_update) {
                    if (hasTaskMutation(m.blocks)) {
                        found_update = true;
                    } else {
                        since_update += 1;
                    }
                }
                if (!found_reminder) since_reminder += 1;
            },
            .user => {
                if (!found_reminder and hasTaskReminder(m.blocks)) {
                    found_reminder = true;
                }
            },
        }
        if (found_update and found_reminder) break;
    }
    return .{ .turns_since_update = since_update, .turns_since_reminder = since_reminder };
}

fn isThinkingOnly(blocks: []const types.Block) bool {
    if (blocks.len == 0) return false;
    for (blocks) |b| switch (b) {
        .thinking, .redacted_thinking => {},
        else => return false,
    };
    return true;
}

fn hasTaskMutation(blocks: []const types.Block) bool {
    for (blocks) |b| if (b == .tool_use) {
        if (std.mem.eql(u8, b.tool_use.name, "TaskCreate") or std.mem.eql(u8, b.tool_use.name, "TaskUpdate")) return true;
    };
    return false;
}

fn hasTaskReminder(blocks: []const types.Block) bool {
    for (blocks) |b| switch (b) {
        .text => |t| if (std.mem.find(u8, t.text, reminder_prefix) != null) return true,
        .tool_result => |r| {
            if (r.content == .string and std.mem.find(u8, r.content.string, reminder_prefix) != null) return true;
        },
        else => {},
    };
    return false;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;
const DataPaths = @import("../config/paths.zig").DataPaths;
const Scope = @import("../runtime/Scope.zig");

const StubHooks = struct {
    outcome: c.HookOutcome = .{},
    created_calls: usize = 0,
    completed_calls: usize = 0,
    last_task_id: []const u8 = "",
    last_subject: []const u8 = "",

    fn hooks(s: *StubHooks) c.Hooks {
        return .{ .ptr = s, .fire = fire };
    }

    fn fire(ptr: *anyopaque, scope: *c.Scope, event: c.HookEvent, input: json.Value, cont: c.HookCont) void {
        const s: *StubHooks = @ptrCast(@alignCast(ptr));
        if (event == .TaskCreated) s.created_calls += 1;
        if (event == .TaskCompleted) s.completed_calls += 1;
        s.last_task_id = json.str(input, "task_id");
        s.last_subject = json.str(input, "task_subject");
        cont.func(cont.ctx, scope.rt, &s.outcome);
    }
};

fn invokeTool(t: *c.Runtime.Testing, scope: *c.Scope, tool: c.Tool, raw_json: []const u8) !c.ToolResult {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var call: c.ToolCall = .{
        .scope = scope,
        .id = "call-1",
        .name = tool.spec.name,
        .input = try json.parse(a, raw_json),
        .message_uuid = @splat('0'),
        .arena = a,
        .cancel = &scope.cancel,
    };
    if (tool.vtable.normalize) |f| f(tool.ptr, &call);
    const Wait = struct {
        done: bool = false,
        res: c.ToolResult = undefined,
        gpa: Allocator,

        fn on(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
            const w: *@This() = @ptrCast(@alignCast(ctx));
            w.res = r.?.*;
            w.res.content = json.clone(w.gpa, r.?.content) catch unreachable;
            if (r.?.structured) |st| w.res.structured = json.clone(w.gpa, st) catch unreachable;
            w.done = true;
        }
    };
    var wait: Wait = .{ .gpa = scope.arena.allocator() };
    tool.vtable.run(tool.ptr, &call, .{ .ctx = &wait, .func = Wait.on });
    t.rt.pumpUntil(&wait.done);
    return wait.res;
}

test "task tools: create, get, update, list, dependencies, and deletion" {
    var t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.rt.io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };
    const store = try TaskStore.init(testing.allocator, t.rt.io, data, t.env, "sess-1");
    defer store.deinit();

    var stub_hooks: StubHooks = .{};
    var tt: TaskTools = .{ .store = store, .hooks = stub_hooks.hooks() };
    const create_tool = try tt.createTool(a);
    const get_tool = try tt.getTool(a);
    const list_tool = try tt.listTool(a);
    const update_tool = try tt.updateTool(a);

    const view: c.ToolView = .{};
    const scope = try Scope.create(t.rt, .{
        .session_id = "sess-1",
        .model_key = "m",
        .max_turns = 1,
        .cwd = root,
        .workspace = .{ .root = root, .project_root = root, .write_roots = &.{root}, .read_roots = &.{root} },
        .tools = &view,
    });
    defer scope.release();

    // Empty list and missing task.
    const empty = try invokeTool(&t, scope, list_tool, "{}");
    try testing.expectEqualStrings("No tasks found", empty.content.string);
    const missing = try invokeTool(&t, scope, get_tool, "{\"taskId\":\"99\"}");
    try testing.expect(!missing.is_error);
    try testing.expectEqualStrings("Task not found", missing.content.string);

    // Create A and B, mark A completed, list.
    const c1 = try invokeTool(&t, scope, create_tool, "{\"subject\":\"A\",\"description\":\"do A\"}");
    try testing.expectEqualStrings("Task #1 created successfully: A", c1.content.string);
    try testing.expectEqual(1, stub_hooks.created_calls);
    const c2 = try invokeTool(&t, scope, create_tool, "{\"subject\":\"B\",\"description\":\"do B\"}");
    try testing.expectEqualStrings("Task #2 created successfully: B", c2.content.string);
    try testing.expectEqual(2, stub_hooks.created_calls);

    // Add dependency B blockedBy A, check list before and after completing A.
    const dep = try invokeTool(&t, scope, update_tool, "{\"taskId\":\"2\",\"addBlockedBy\":[\"1\"]}");
    try testing.expectEqualStrings("Updated task #2 blockedBy", dep.content.string);
    const l1 = try invokeTool(&t, scope, list_tool, "{}");
    try testing.expectEqualStrings("#1 [pending] A\n#2 [pending] B [blocked by #1]", l1.content.string);

    const done_a = try invokeTool(&t, scope, update_tool, "{\"taskId\":\"1\",\"status\":\"completed\"}");
    try testing.expectEqualStrings("Updated task #1 status", done_a.content.string);
    try testing.expectEqual(1, stub_hooks.completed_calls);
    const l2 = try invokeTool(&t, scope, list_tool, "{}");
    try testing.expectEqualStrings("#1 [completed] A\n#2 [pending] B", l2.content.string);

    // Completing an already completed task does not re-fire TaskCompleted.
    const done_again = try invokeTool(&t, scope, update_tool, "{\"taskId\":\"1\",\"status\":\"completed\"}");
    try testing.expectEqualStrings("Updated task #1", done_again.content.string);
    try testing.expectEqual(1, stub_hooks.completed_calls);

    // TaskGet shows details.
    const g1 = try invokeTool(&t, scope, get_tool, "{\"taskId\":\"1\"}");
    try testing.expectEqualStrings("Task #1: A\nStatus: completed\nDescription: do A\nBlocks: #2", g1.content.string);

    // Delete B.
    const del_b = try invokeTool(&t, scope, update_tool, "{\"taskId\":\"2\",\"status\":\"deleted\"}");
    try testing.expectEqualStrings("Updated task #2 deleted", del_b.content.string);
    const l3 = try invokeTool(&t, scope, list_tool, "{}");
    try testing.expectEqualStrings("#1 [completed] A", l3.content.string);
}

test "task tools: hooks block creation with rollback and block completion" {
    var t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.rt.io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };
    const store = try TaskStore.init(testing.allocator, t.rt.io, data, t.env, "sess-hook");
    defer store.deinit();

    var stub_hooks: StubHooks = .{ .outcome = .{ .ran = true, .decision = .deny, .reason = "policy rejected" } };
    var tt: TaskTools = .{ .store = store, .hooks = stub_hooks.hooks() };
    const create_tool = try tt.createTool(a);
    const update_tool = try tt.updateTool(a);

    const view: c.ToolView = .{};
    const scope = try Scope.create(t.rt, .{
        .session_id = "sess-hook",
        .model_key = "m",
        .max_turns = 1,
        .cwd = root,
        .workspace = .{ .root = root, .project_root = root, .write_roots = &.{root}, .read_roots = &.{root} },
        .tools = &view,
    });
    defer scope.release();

    // TaskCreated blocked rolls back task #1.
    const blocked_create = try invokeTool(&t, scope, create_tool, "{\"subject\":\"Bad\",\"description\":\"nope\"}");
    try testing.expect(blocked_create.is_error);
    try testing.expect(blocked_create.hard_failure);
    try testing.expectEqualStrings("<tool_use_error>policy rejected</tool_use_error>", blocked_create.content.string);
    try testing.expectEqual(0, (try store.listTasks(a)).len);

    // Allow creation, then block completion with continue:false (soft failure).
    stub_hooks.outcome = .{};
    _ = try invokeTool(&t, scope, create_tool, "{\"subject\":\"Work\",\"description\":\"details\"}");
    stub_hooks.outcome = .{ .ran = true, .stop = true, .stop_reason = "tests still fail" };
    const blocked_complete = try invokeTool(&t, scope, update_tool, "{\"taskId\":\"2\",\"status\":\"completed\"}");
    try testing.expect(blocked_complete.is_error);
    try testing.expect(!blocked_complete.hard_failure);
    try testing.expectEqualStrings("Error: tests still fail", blocked_complete.content.string);
    try testing.expectEqual(.pending, (try store.getTask(a, "2")).?.status);

    // Cancellation during hook rolls back creation and skips persisting completion.
    const CancelHooks = struct {
        fn hooks(s: *@This()) c.Hooks {
            return .{ .ptr = s, .fire = fire };
        }
        fn fire(_: *anyopaque, sc: *c.Scope, _: c.HookEvent, _: json.Value, cont: c.HookCont) void {
            sc.cancel.set();
            const empty_outcome: c.HookOutcome = .{};
            cont.func(cont.ctx, sc.rt, &empty_outcome);
        }
    };
    var cancel_hooks: CancelHooks = .{};
    var ctt: TaskTools = .{ .store = store, .hooks = cancel_hooks.hooks() };
    const cancel_create = try invokeTool(&t, scope, try ctt.createTool(a), "{\"subject\":\"Aborted\",\"description\":\"d\"}");
    try testing.expect(cancel_create.is_error);
    try testing.expect(!cancel_create.hard_failure);
    try testing.expect(try store.getTask(a, "3") == null);

    scope.cancel.reset();
    const cancel_complete = try invokeTool(&t, scope, try ctt.updateTool(a), "{\"taskId\":\"2\",\"status\":\"completed\"}");
    try testing.expect(cancel_complete.is_error);
    try testing.expect(!cancel_complete.hard_failure);
    try testing.expectEqual(.pending, (try store.getTask(a, "2")).?.status);
}

test "task tools: coercion, steering, and 10-turn reminder" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Wrapped aliases coerce cleanly.
    var wrapped = try json.parse(a, "{\"task\":{\"title\":\"Wrapped\",\"content\":\"Details\",\"active_form\":\"Working\",\"extra\":1}}");
    try coerceTaskCreateInput(a, &wrapped);
    try testing.expectEqualStrings("Wrapped", json.str(wrapped, "subject"));
    try testing.expectEqualStrings("Details", json.str(wrapped, "description"));
    try testing.expectEqualStrings("Working", json.str(wrapped, "activeForm"));
    try testing.expect(json.get(wrapped, "extra") == null);

    // Batch and Agent-tool inputs are not coerced and trigger steer messages.
    var batch = try json.parse(a, "{\"tasks\":[{\"subject\":\"A\"}]}");
    try coerceTaskCreateInput(a, &batch);
    var call: c.ToolCall = undefined;
    call.input = batch;
    try testing.expectEqualStrings(batch_steer, steerCreate(undefined, &call).?);

    var agent_in = try json.parse(a, "{\"prompt\":\"explore\",\"subagent_type\":\"Explore\"}");
    try coerceTaskCreateInput(a, &agent_in);
    call.input = agent_in;
    try testing.expectEqualStrings(agent_steer, steerCreate(undefined, &call).?);

    // TaskUpdate alias coercion.
    var upd = try json.parse(a, "{\"task_id\":\"3\",\"active_form\":\"Testing\"}");
    try coerceTaskUpdateInput(a, &upd);
    try testing.expectEqualStrings("3", json.str(upd, "taskId"));
    try testing.expectEqualStrings("Testing", json.str(upd, "activeForm"));

    // Reminder throttling.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };
    var env = std.process.Environ.Map.init(a);
    const store = try TaskStore.init(testing.allocator, testing.io, data, &env, "sess-rem");
    defer store.deinit();
    _ = try store.createTask(a, .{ .subject = "Open item", .description = "d" });

    const view: c.ToolView = .{ .names = &.{"TaskUpdate"} };
    var msgs: std.ArrayList(types.Message) = .empty;
    for (0..9) |_| try msgs.append(a, .{ .role = .assistant, .blocks = &.{.{ .text = .{ .text = "ok" } }} });
    try testing.expect(try reminder(a, store, &env, &view, msgs.items) == null);
    // Thinking-only message does not advance the counter.
    try msgs.append(a, .{ .role = .assistant, .blocks = &.{.{ .thinking = .{ .text = "hmm" } }} });
    try testing.expect(try reminder(a, store, &env, &view, msgs.items) == null);
    // 10th non-thinking turn triggers reminder.
    try msgs.append(a, .{ .role = .assistant, .blocks = &.{.{ .text = .{ .text = "tenth" } }} });
    const text = (try reminder(a, store, &env, &view, msgs.items)).?;
    try testing.expect(std.mem.startsWith(u8, text, reminder_prefix));
    try testing.expect(std.mem.find(u8, text, "#1. [pending] Open item") != null);

    // After emitting a reminder, throttled again for 10 turns.
    try msgs.append(a, .{ .role = .user, .blocks = &.{.{ .text = .{ .text = text } }} });
    try testing.expect(try reminder(a, store, &env, &view, msgs.items) == null);

    // QODER_TASK_REMINDER_MODE=off disables reminders.
    try env.put("QODER_TASK_REMINDER_MODE", "off");
    try testing.expect(try reminder(a, store, &env, &view, msgs.items[0 .. msgs.items.len - 1]) == null);
}
