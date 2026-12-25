//! The scheduling tools: CronCreate, CronDelete, CronList, and ScheduleWakeup.
//! Follows QC `tools/cron-create.ts`, `cron-delete.ts`, `cron-list.ts`, and
//! `schedule-wakeup.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const parser = @import("cron/parser.zig");
const Manager = @import("cron/manager.zig").Manager;
const manager_mod = @import("cron/manager.zig");
const Allocator = std.mem.Allocator;

const create_validation_schema_json =
    \\{"type":"object","properties":{"cron":{"type":"string"},"prompt":{"type":"string"},"recurring":{"type":"boolean"},"durable":{"type":"boolean"},"permanent":{"type":"boolean"},"expiresDays":{"type":"number"},"maxTurns":{"type":"number"},"maxCredits":{"type":"number"}},"required":["cron","prompt"],"additionalProperties":true}
;

const wakeup_validation_schema_json =
    \\{"type":"object","properties":{"delaySeconds":{"type":"number"},"reason":{"type":"string"},"maxTurns":{"type":"number"},"maxCredits":{"type":"number"},"prompt":{"type":"string"},"stop":{"type":"boolean"}},"required":[],"additionalProperties":true}
;

pub const CronTools = struct {
    manager: *Manager,

    pub fn createTool(t: *CronTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{
            .ptr = t,
            .spec = try Host.spec(arena, "CronCreate"),
            .validation_schema = json.parseBorrowedOrNull(arena, create_validation_schema_json) orelse return error.OutOfMemory,
            .vtable = &create_vtable,
        };
    }

    pub fn deleteTool(t: *CronTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{ .ptr = t, .spec = try Host.spec(arena, "CronDelete"), .vtable = &delete_vtable };
    }

    pub fn listTool(t: *CronTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{ .ptr = t, .spec = try Host.spec(arena, "CronList"), .vtable = &list_vtable };
    }

    pub fn wakeupTool(t: *CronTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{
            .ptr = t,
            .spec = try Host.spec(arena, "ScheduleWakeup"),
            .validation_schema = json.parseBorrowedOrNull(arena, wakeup_validation_schema_json) orelse return error.OutOfMemory,
            .vtable = &wakeup_vtable,
        };
    }
};

fn from(ptr: *anyopaque) *CronTools {
    return @ptrCast(@alignCast(ptr));
}

fn noValidate(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
    return null;
}

// ---- vtables ----------------------------------------------------------------

const create_vtable: c.Tool.VTable = .{
    .traits = mutatingTraits,
    .validate = validateCreate,
    .format_validation_error = formatCreateValidationError,
    .permission_target = createPermission,
    .run = runCreate,
};

const delete_vtable: c.Tool.VTable = .{
    .traits = mutatingTraits,
    .validate = validateDelete,
    .format_validation_error = formatDeleteValidationError,
    .permission_target = deletePermission,
    .run = runDelete,
};

const list_vtable: c.Tool.VTable = .{
    .traits = readTraits,
    .validate = noValidate,
    .permission_target = listPermission,
    .run = runList,
};

const wakeup_vtable: c.Tool.VTable = .{
    .traits = mutatingTraits,
    .validate = validateWakeup,
    .format_validation_error = formatWakeupValidationError,
    .permission_target = wakeupPermission,
    .run = runWakeup,
};

fn mutatingTraits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = false };
}

fn readTraits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = true, .concurrency_safe = true };
}

fn createPermission(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "CronCreate", .kind = .none, .default = .allow };
}

fn deletePermission(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "CronDelete", .kind = .none, .default = .allow };
}

fn listPermission(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "CronList", .kind = .none, .default = .allow };
}

fn wakeupPermission(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "ScheduleWakeup", .kind = .none, .default = .allow };
}

// ---- helpers ----------------------------------------------------------------

fn numberVal(v: ?json.Value) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

fn formatNumber(a: Allocator, f: f64) Allocator.Error![]const u8 {
    if (std.math.isFinite(f) and @trunc(f) == f and @abs(f) < 9.007199254740992e15) {
        return std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(f))});
    }
    return std.fmt.allocPrint(a, "{d}", .{f});
}

fn respond(call: *c.ToolCall, cont: c.ToolCont, result: c.ToolResult) void {
    var r = result;
    cont.func(cont.ctx, call.scope.rt, &r);
}

fn positiveLimitError(a: Allocator, name: []const u8, v: f64) Allocator.Error!c.ToolResult {
    return Host.failed(a, true, "{s} must be a positive number, got {s}.", .{ name, try formatNumber(a, v) });
}

fn positiveU32(f: f64) ?u32 {
    if (!std.math.isFinite(f) or f <= 0) return null;
    if (f >= @as(f64, @floatFromInt(std.math.maxInt(u32)))) return std.math.maxInt(u32);
    return @intFromFloat(@ceil(f));
}

fn saturatingAddMs(base: i64, delta_f: f64) i64 {
    if (!std.math.isFinite(delta_f) or delta_f >= @as(f64, @floatFromInt(std.math.maxInt(i64)))) {
        return std.math.maxInt(i64);
    }
    if (delta_f <= @as(f64, @floatFromInt(std.math.minInt(i64)))) {
        return std.math.minInt(i64);
    }
    return base +| @as(i64, @intFromFloat(@round(delta_f)));
}

fn clampedDelayMs(delay_s: f64) i64 {
    const min_s: f64 = @floatFromInt(@divTrunc(manager_mod.wakeup_min_delay_ms, 1000));
    const max_s: f64 = @floatFromInt(@divTrunc(manager_mod.wakeup_max_delay_ms, 1000));
    if (delay_s < min_s) return manager_mod.wakeup_min_delay_ms - 1;
    if (delay_s > max_s) return manager_mod.wakeup_max_delay_ms + 1;
    return @intFromFloat(@round(delay_s * 1000.0));
}

// ---- CronCreate -------------------------------------------------------------

fn validateCreate(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    if (util.trimSpace(json.str(call.input, "cron")).len == 0) return "The 'cron' parameter cannot be empty.";
    if (util.trimSpace(json.str(call.input, "prompt")).len == 0) return "The 'prompt' parameter cannot be empty.";
    const permanent = json.boolean(call.input, "permanent");
    const rec_val = json.get(call.input, "recurring");
    const rec_truthy = if (rec_val) |v| (v == .bool and v.bool) else false;
    if (permanent and !rec_truthy) return "'permanent' only applies to recurring tasks.";
    if (json.get(call.input, "expiresDays")) |exp_v| {
        const exp = numberVal(exp_v) orelse return "'expiresDays' must be a positive number of days.";
        if (!std.math.isFinite(exp) or exp <= 0) return "'expiresDays' must be a positive number of days.";
        if (rec_val != null and rec_val.? == .bool and !rec_val.?.bool) return "'expiresDays' only applies to recurring tasks.";
    }
    return null;
}

fn formatCreateValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    const a = call.arena;
    if (detail.issue != null) return model_errors.formatSchemaValidationError(a, "CronCreate", call.input, detail);
    const cron = json.str(call.input, "cron");
    if (util.trimSpace(cron).len == 0) {
        return try model_errors.toolUseError(a, try std.fmt.allocPrint(a, "Invalid cron expression '{s}'. Expected 5 fields: M H DoM Mon DoW.", .{cron}));
    }
    return try model_errors.toolUseError(a, detail.message);
}

fn formatDeleteValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    const a = call.arena;
    if (detail.issue != null) return model_errors.formatSchemaValidationError(a, "CronDelete", call.input, detail);
    return try model_errors.toolUseError(a, try std.fmt.allocPrint(a, "No scheduled job with id '{s}'", .{json.str(call.input, "id")}));
}

fn formatWakeupValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    const a = call.arena;
    if (detail.issue != null) return model_errors.formatSchemaValidationError(a, "ScheduleWakeup", call.input, detail);
    if (json.get(call.input, "delaySeconds") == null or util.trimSpace(json.str(call.input, "reason")).len == 0) {
        return "`delaySeconds` and `reason` are required when `stop` is not true.";
    }
    return detail.message;
}

fn runCreate(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const a = call.arena;
    const result = execCreate(from(ptr), a, call.input) catch Host.failure(a, "Out of memory", false);
    respond(call, cont, result);
}

fn execCreate(t: *CronTools, a: Allocator, in: json.Value) Allocator.Error!c.ToolResult {
    const cron = json.str(in, "cron");
    const prompt = json.str(in, "prompt");
    const recurring = json.boolOr(in, "recurring", true);
    const durable = json.boolean(in, "durable");
    const permanent = json.boolean(in, "permanent");
    const expires_days = numberVal(json.get(in, "expiresDays"));
    const max_turns_f = numberVal(json.get(in, "maxTurns"));
    const max_credits_f = numberVal(json.get(in, "maxCredits"));

    if (max_turns_f) |v| {
        if (!std.math.isFinite(v) or v <= 0) return positiveLimitError(a, "maxTurns", v);
    }
    if (max_credits_f) |v| {
        if (!std.math.isFinite(v) or v <= 0) return positiveLimitError(a, "maxCredits", v);
        return Host.failure(a, "maxCredits is not supported because custom providers do not meter credits. Use maxTurns to cap the number of fires, or omit maxCredits.", true);
    }
    if (durable) {
        return Host.failure(a, "durable: true is not supported because qodercli writes .qoder/scheduled_tasks.json without a cross-process file lock, so concurrent writes cannot be made safe. Omit durable (or set durable: false) for a session-only job.", true);
    }

    if (parser.parseCronExpression(cron) == null) {
        const msg = try std.fmt.allocPrint(a, "Invalid cron expression '{s}'.", .{cron});
        const guidance = try std.fmt.allocPrint(a, "{s} Expected 5 fields: M H DoM Mon DoW.", .{msg});
        return try model_errors.xmlFailure(a, guidance, msg, true);
    }
    const now = t.manager.nowMs();
    if (parser.nextCronRunMs(cron, now) == null) {
        return Host.failed(a, true, "Cron expression '{s}' does not match any calendar date in the next year.", .{cron});
    }

    if (t.manager.listTasks().len >= manager_mod.max_jobs) {
        return Host.failed(a, true, "Too many scheduled jobs (max {d}). Cancel one first.", .{manager_mod.max_jobs});
    }

    if (!t.manager.can_fire_timers) {
        return Host.failure(a, "Cannot schedule a session-only cron job in plain -p mode: this process exits as soon as the turn finishes, so the timer cannot fire. Use --input-format stream-json for a session that stays open.", true);
    }

    const expires_at: ?i64 = if (expires_days) |days|
        (if (!permanent) saturatingAddMs(now, days * @as(f64, @floatFromInt(parser.ms_per_day))) else null)
    else
        null;

    const id = try t.manager.addTask(cron, prompt, .{
        .recurring = recurring,
        .permanent = permanent,
        .expires_at = expires_at,
        .max_turns = if (max_turns_f) |v| positiveU32(v) else null,
    });
    const human = try parser.cronToHuman(a, cron);

    const msg = if (recurring) blk: {
        const expiry_note = if (permanent)
            "Permanent — will NOT auto-expire."
        else if (expires_days) |days|
            try std.fmt.allocPrint(a, "Auto-expires after {s} days.", .{try formatNumber(a, days)})
        else
            try std.fmt.allocPrint(a, "Auto-expires after {d} days.", .{manager_mod.default_max_age_days});
        const limit_note = if (max_turns_f) |mt|
            try std.fmt.allocPrint(a, " Stops after {s} turns.", .{try formatNumber(a, mt)})
        else
            "";
        break :blk try std.fmt.allocPrint(
            a,
            "Scheduled recurring job {s} ({s}). Session-only (dies when this session ends). {s}{s} Use CronDelete to cancel.",
            .{ &id, human, expiry_note, limit_note },
        );
    } else try std.fmt.allocPrint(
        a,
        "Scheduled one-shot task {s} ({s}). Session-only (dies when this session ends). It will fire once then auto-delete.",
        .{ &id, human },
    );

    return .{ .content = .{ .string = msg } };
}

// ---- CronDelete -------------------------------------------------------------

fn validateDelete(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    if (util.trimSpace(json.str(call.input, "id")).len == 0) return "The 'id' parameter cannot be empty.";
    return null;
}

fn runDelete(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const a = call.arena;
    const id = json.str(call.input, "id");
    const result = if (from(ptr).manager.removeTask(id))
        c.ToolResult{ .content = .{ .string = std.fmt.allocPrint(a, "Cancelled job {s}.", .{id}) catch "Cancelled job." } }
    else blk: {
        const msg = std.fmt.allocPrint(a, "No scheduled job with id '{s}'", .{id}) catch "No scheduled job";
        const raw = std.fmt.allocPrint(a, "{s}.", .{msg}) catch msg;
        break :blk model_errors.xmlFailure(a, msg, raw, true) catch Host.failure(a, "Out of memory", false);
    };
    respond(call, cont, result);
}

// ---- CronList ---------------------------------------------------------------

fn runList(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const a = call.arena;
    const result = execList(from(ptr), a) catch Host.failure(a, "Out of memory", false);
    respond(call, cont, result);
}

fn execList(t: *CronTools, a: Allocator) Allocator.Error!c.ToolResult {
    const tasks = t.manager.listTasks();
    if (tasks.len == 0) return .{ .content = .{ .string = "No scheduled jobs." } };

    var lines: std.ArrayList([]const u8) = .empty;
    for (tasks) |task| {
        const human = try parser.cronToHuman(a, task.cron);
        const prompt_preview = if (util.utf16Len(task.prompt) > 80)
            try std.fmt.allocPrint(a, "{s}...", .{util.truncateUtf16(task.prompt, 77)})
        else
            task.prompt;
        try lines.append(a, try std.fmt.allocPrint(
            a,
            "{s} — {s}{s}{s} [session-only]: {s}",
            .{
                &task.id,
                human,
                if (task.recurring) " (recurring)" else " (one-shot)",
                if (task.permanent) " [permanent]" else "",
                prompt_preview,
            },
        ));
    }
    return .{ .content = .{ .string = try std.mem.join(a, "\n", lines.items) } };
}

// ---- ScheduleWakeup ---------------------------------------------------------

fn validateWakeup(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    if (json.boolean(call.input, "stop")) return null;
    const delay = numberVal(json.get(call.input, "delaySeconds")) orelse
        return "The 'delaySeconds' parameter must be a finite number (or pass stop: true to end the loop).";
    if (!std.math.isFinite(delay))
        return "The 'delaySeconds' parameter must be a finite number (or pass stop: true to end the loop).";
    if (util.trimSpace(json.str(call.input, "reason")).len == 0) return "The 'reason' parameter cannot be empty.";
    if (util.trimSpace(json.str(call.input, "prompt")).len == 0) return "The 'prompt' parameter cannot be empty.";
    return null;
}

fn runWakeup(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const a = call.arena;
    const result = execWakeup(from(ptr), a, call.input) catch Host.failure(a, "Out of memory", false);
    respond(call, cont, result);
}

fn execWakeup(t: *CronTools, a: Allocator, in: json.Value) Allocator.Error!c.ToolResult {
    if (json.boolean(in, "stop")) {
        const had = t.manager.cancelWakeup();
        return .{ .content = .{ .string = if (had)
            "Loop stopped — pending wakeup cancelled."
        else
            "Loop stopped — no pending wakeup to cancel." } };
    }

    const max_turns_f = numberVal(json.get(in, "maxTurns"));
    const max_credits_f = numberVal(json.get(in, "maxCredits"));
    if (max_turns_f) |v| {
        if (!std.math.isFinite(v) or v <= 0) return positiveLimitError(a, "maxTurns", v);
    }
    if (max_credits_f) |v| {
        if (!std.math.isFinite(v) or v <= 0) return positiveLimitError(a, "maxCredits", v);
        return Host.failure(a, "maxCredits is not supported because custom providers do not meter credits. Use maxTurns to cap the number of wakeups, or omit maxCredits.", true);
    }

    if (!t.manager.can_fire_timers) {
        return Host.failure(a, "Cannot schedule a wakeup in plain -p mode: this process exits as soon as the turn finishes, so the timer cannot fire. Use --input-format stream-json for a session that stays open.", true);
    }

    const delay_s = numberVal(json.get(in, "delaySeconds")).?;
    const delay_ms = clampedDelayMs(delay_s);
    const prompt = json.str(in, "prompt");
    const reason = json.str(in, "reason");

    const res = try t.manager.scheduleWakeup(
        delay_ms,
        prompt,
        if (reason.len > 0) reason else null,
        if (max_turns_f) |v| positiveU32(v) else null,
    );
    const secs: i64 = @divTrunc(res.actual_delay_ms + 500, 1000);
    const next_time = try parser.formatHms(a, res.scheduled_at);
    const clamp_note = if (res.was_clamped)
        try std.fmt.allocPrint(a, " (clamped to {d}s from your requested value)", .{secs})
    else
        "";
    const msg = try std.fmt.allocPrint(
        a,
        "Next wakeup scheduled for {s} (in {d}s{s}).",
        .{ next_time, secs, clamp_note },
    );
    return .{ .content = .{ .string = msg } };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "cron tools: create, list, delete, validation, and refusals" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var m = Manager.init(t.rt, "", ".qoder", true);
    defer m.deinit();
    var tools: CronTools = .{ .manager = &m };

    // Empty list.
    const empty = try execList(&tools, a);
    try testing.expect(!empty.is_error);
    try testing.expectEqualStrings("No scheduled jobs.", empty.content.string);

    // Reject durable: true and maxCredits.
    const dur = try execCreate(&tools, a, try json.parse(a, "{\"cron\":\"*/5 * * * *\",\"prompt\":\"x\",\"durable\":true}"));
    try testing.expect(dur.is_error and std.mem.find(u8, dur.content.string, "durable: true is not supported") != null);

    const cred = try execCreate(&tools, a, try json.parse(a, "{\"cron\":\"*/5 * * * *\",\"prompt\":\"x\",\"maxCredits\":10}"));
    try testing.expect(cred.is_error and std.mem.find(u8, cred.content.string, "maxCredits is not supported") != null);

    // Reject invalid and unreachable crons.
    const bad = try execCreate(&tools, a, try json.parse(a, "{\"cron\":\"nope\",\"prompt\":\"x\"}"));
    try testing.expect(bad.is_error and std.mem.find(u8, bad.content.string, "Invalid cron expression") != null);

    const unreach = try execCreate(&tools, a, try json.parse(a, "{\"cron\":\"0 0 30 2 *\",\"prompt\":\"x\"}"));
    try testing.expect(unreach.is_error and std.mem.find(u8, unreach.content.string, "does not match any calendar date") != null);

    // Create recurring with maxTurns, list it, then delete it.
    const ok = try execCreate(&tools, a, try json.parse(a, "{\"cron\":\"*/5 * * * *\",\"prompt\":\"ping\",\"maxTurns\":3}"));
    try testing.expect(!ok.is_error);
    try testing.expect(std.mem.find(u8, ok.content.string, "(Every 5 minutes)") != null);
    try testing.expect(std.mem.find(u8, ok.content.string, "Stops after 3 turns.") != null);

    const listed = try execList(&tools, a);
    try testing.expect(!listed.is_error);
    try testing.expect(std.mem.find(u8, listed.content.string, "Every 5 minutes (recurring) [session-only]: ping") != null);

    const id = m.listTasks()[0].id;
    try testing.expect(m.removeTask(&id));
    try testing.expectEqualStrings("No scheduled jobs.", (try execList(&tools, a)).content.string);

    // ScheduleWakeup clamping, maxCredits refusal, and stop.
    const wk_cred = try execWakeup(&tools, a, try json.parse(a, "{\"delaySeconds\":60,\"reason\":\"r\",\"prompt\":\"p\",\"maxCredits\":5}"));
    try testing.expect(wk_cred.is_error and std.mem.find(u8, wk_cred.content.string, "maxCredits is not supported") != null);

    const wk = try execWakeup(&tools, a, try json.parse(a, "{\"delaySeconds\":10,\"reason\":\"r\",\"prompt\":\"p\"}"));
    try testing.expect(!wk.is_error);
    try testing.expect(std.mem.find(u8, wk.content.string, "(in 60s (clamped to 60s from your requested value))") != null);

    const stopped = try execWakeup(&tools, a, try json.parse(a, "{\"stop\":true}"));
    try testing.expectEqualStrings("Loop stopped — pending wakeup cancelled.", stopped.content.string);
    const stopped2 = try execWakeup(&tools, a, try json.parse(a, "{\"stop\":true}"));
    try testing.expectEqualStrings("Loop stopped — no pending wakeup to cancel.", stopped2.content.string);

    // Huge finite expiresDays and delaySeconds must saturate/clamp without panicking.
    const huge_exp = try execCreate(&tools, a, try json.parse(a, "{\"cron\":\"*/5 * * * *\",\"prompt\":\"far\",\"expiresDays\":1e300}"));
    try testing.expect(!huge_exp.is_error);
    const huge_wk = try execWakeup(&tools, a, try json.parse(a, "{\"delaySeconds\":1e308,\"reason\":\"r\",\"prompt\":\"p\"}"));
    try testing.expect(!huge_wk.is_error and std.mem.find(u8, huge_wk.content.string, "clamped to 3600s") != null);
    const neg_wk = try execWakeup(&tools, a, try json.parse(a, "{\"delaySeconds\":-1e308,\"reason\":\"r\",\"prompt\":\"p\"}"));
    try testing.expect(!neg_wk.is_error and std.mem.find(u8, neg_wk.content.string, "clamped to 60s") != null);
    _ = m.cancelWakeup();

    // Plain -p mode: refuses to promise timers that cannot fire, while stop still works.
    m.can_fire_timers = false;
    const p_cron = try execCreate(&tools, a, try json.parse(a, "{\"cron\":\"*/5 * * * *\",\"prompt\":\"ping\"}"));
    try testing.expect(p_cron.is_error and std.mem.find(u8, p_cron.content.string, "plain -p mode") != null);
    const p_wk = try execWakeup(&tools, a, try json.parse(a, "{\"delaySeconds\":60,\"reason\":\"r\",\"prompt\":\"p\"}"));
    try testing.expect(p_wk.is_error and std.mem.find(u8, p_wk.content.string, "plain -p mode") != null);
    const p_stop = try execWakeup(&tools, a, try json.parse(a, "{\"stop\":true}"));
    try testing.expect(!p_stop.is_error);

    // Exceeding max_jobs reports "Cancel one first." matching QC.
    m.can_fire_timers = true;
    while (m.listTasks().len < manager_mod.max_jobs) {
        const added = try execCreate(&tools, a, try json.parse(a, "{\"cron\":\"*/5 * * * *\",\"prompt\":\"fill\"}"));
        try testing.expect(!added.is_error);
    }
    const overflow = try execCreate(&tools, a, try json.parse(a, "{\"cron\":\"*/5 * * * *\",\"prompt\":\"one too many\"}"));
    try testing.expect(overflow.is_error);
    try testing.expectEqualStrings("Error: Too many scheduled jobs (max 50). Cancel one first.", overflow.content.string);
}
