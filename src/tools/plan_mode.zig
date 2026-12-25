//! EnterPlanMode and ExitPlanMode tools. Follows QC `tools/enter-plan-mode.ts`
//! and `tools/exit-plan-mode.ts`. Registered only when an external approval
//! surface exists (SDK or `--permission-prompt-tool`); hidden in plain `-p`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Engine = @import("../permission/Engine.zig");
const plan_mod = @import("../agent/plan.zig");
const GoalManager = @import("../goal/Manager.zig").Manager;
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Fields injected solely by the host confirmation channel (`can_use_tool`).
/// Stripped from model input and PreToolUse hook amendments before permission check.
const confirmation_fields = [_][]const u8{
    "approved",
    "feedback",
    "planWasEdited",
    "startGoal",
    "permissionMode",
};

pub const Warn = struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void };

pub const PlanTools = struct {
    rt: *c.Runtime,
    engine: *Engine,
    plan: *plan_mod.PlanState,
    goal: ?*GoalManager = null,
    warn: ?Warn = null,
    /// Base description and dynamic metadata cached by `enterTool()`.
    enter_base: []const u8 = "",
    enter_dynamic: Host.DynamicDesc = .{},

    pub fn enterTool(t: *PlanTools, arena: Allocator) Allocator.Error!c.Tool {
        const entry = try Host.entryByName(arena, "EnterPlanMode");
        t.enter_base = entry.spec.description;
        t.enter_dynamic = entry.dynamic;
        return .{
            .ptr = t,
            .spec = entry.spec,
            .vtable = &enter_vtable,
            .title = "Enter Plan Mode",
        };
    }

    pub fn exitTool(t: *PlanTools, arena: Allocator) Allocator.Error!c.Tool {
        return .{
            .ptr = t,
            .spec = try Host.spec(arena, "ExitPlanMode"),
            .vtable = &exit_vtable,
            .title = "Ready to start implementation?",
        };
    }
};

fn of(ptr: *anyopaque) *PlanTools {
    return @ptrCast(@alignCast(ptr));
}

fn noValidate(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
    return null;
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = false };
}

// ---- EnterPlanMode ----------------------------------------------------------

const enter_vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = noValidate,
    .format_validation_error = formatEnterValidationError,
    .refuse = enterRefuse,
    .permission_target = enterTarget,
    .run = enterRun,
    .describe = enterDescribe,
};

fn enterDescribe(ptr: *anyopaque, a: Allocator, view: *const c.ToolView) Allocator.Error![]const u8 {
    const t = of(ptr);
    return Host.renderDynamic(a, t.enter_base, t.enter_dynamic, view, false);
}

fn formatEnterValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    return try model_errors.formatValidationWithFallback(call.arena, "EnterPlanMode", call.input, detail);
}

fn enterRefuse(ptr: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    if (call.scope.agent_id != null) return "EnterPlanMode is only available in the main conversation.";
    const t = of(ptr);
    if (t.engine.plan_disabled) return Engine.plan_disabled_text;
    if (t.engine.mode == .dont_ask) return Engine.plan_blocked_text;
    return null;
}

fn enterTarget(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{
        .tool = "EnterPlanMode",
        .kind = .none,
        .default = .ask,
        .bypass_immune = true,
        .fillable = true,
        .ask_message = "Allow entering plan mode?",
    };
}

fn enterRun(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const t = of(ptr);
    const res = enterExecute(t, call) catch Host.failure(call.arena, "Out of memory", true);
    cont.func(cont.ctx, t.rt, &res);
}

fn enterExecute(t: *PlanTools, call: *c.ToolCall) Allocator.Error!c.ToolResult {
    const a = call.arena;
    if (t.plan.active) {
        return .{
            .content = .{ .string = "Already in plan mode." },
            .structured = try json.object(a, .{
                .summary = "Already in plan mode.",
                .payload = "",
            }),
        };
    }

    if (t.engine.plan_disabled) return Host.failure(a, Engine.plan_disabled_text, true);
    if (t.engine.mode == .dont_ask) return Host.failure(a, Engine.plan_blocked_text, true);

    Io.Dir.cwd().createDirPath(t.rt.io, t.plan.plans_dir) catch {};
    _ = try t.plan.beginNewPlanIteration(t.rt.io);
    t.plan.enter();
    const plan_path = try t.plan.planFilePath(a, t.rt.io);
    try t.engine.setPlanFile(plan_path);
    t.engine.setMode(.plan) catch unreachable;

    const reason = util.trimSpace(json.str(call.input, "reason"));
    const display = if (reason.len > 0)
        try std.fmt.allocPrint(a, "Switching to Plan mode: {s}", .{reason})
    else
        "Switching to Plan mode";
    const reason_suffix = if (reason.len > 0)
        try std.fmt.allocPrint(a, "\n\nReason: {s}", .{reason})
    else
        "";

    const llm_content = try std.fmt.allocPrint(
        a,
        "Entered plan mode.{s}\n\n" ++
            "You should now focus on exploring the codebase and designing an implementation approach.\n\n" ++
            "In plan mode, you should:\n" ++
            "1. Thoroughly explore the codebase to understand existing patterns\n" ++
            "2. Identify similar features and architectural approaches\n" ++
            "3. Consider multiple approaches and their trade-offs\n" ++
            "4. Design a concrete implementation strategy\n" ++
            "5. When ready, use ExitPlanMode to present your plan for approval\n\n" ++
            "**Plan file**: Write your plan to {s}\n" ++
            "This file is scoped to the current plan iteration. Write only the current plan; do not append or preserve earlier plans.\n\n" ++
            "Remember: DO NOT write or edit any files yet. This is a read-only exploration and planning phase.",
        .{ reason_suffix, plan_path },
    );

    return .{
        .content = .{ .string = llm_content },
        .structured = try json.object(a, .{
            .summary = display,
            .payload = plan_path,
        }),
    };
}

// ---- ExitPlanMode -----------------------------------------------------------

const exit_vtable: c.Tool.VTable = .{
    .normalize = exitNormalize,
    .traits = traits,
    .validate = noValidate,
    .format_validation_error = formatExitValidationError,
    .refuse = exitRefuse,
    .permission_target = exitTarget,
    .run = exitRun,
};

fn formatExitValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    return try model_errors.formatValidationWithFallback(call.arena, "ExitPlanMode", call.input, detail);
}

fn exitNormalize(_: *anyopaque, call: *c.ToolCall) void {
    // Strip confirmation-only fields from model input and PreToolUse hook edits;
    // preserve them when supplied by the external approval surface (`can_use_tool`).
    if (call.approved_by_host) return;
    if (call.input != .object) return;
    for (confirmation_fields) |field| {
        _ = call.input.object.swapRemove(field);
    }
}

fn exitRefuse(ptr: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    if (call.scope.agent_id != null) return "ExitPlanMode is only available in the main conversation.";
    const t = of(ptr);
    if (!t.plan.active) {
        return "You are not in plan mode. This tool is only for exiting plan mode after writing a plan. If your plan was already approved, continue with implementation.";
    }
    return null;
}

fn exitTarget(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{
        .tool = "ExitPlanMode",
        .kind = .none,
        .default = .ask,
        .bypass_immune = true,
        .fillable = false,
        .no_suggestions = true,
        .ask_message = "Review the plan before leaving plan mode.",
    };
}

fn exitRun(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const t = of(ptr);
    const res = exitExecute(t, call) catch Host.failure(call.arena, "Out of memory", true);
    cont.func(cont.ctx, t.rt, &res);
}

fn parseRequestedMode(raw: []const u8) ?c.PermissionMode {
    if (raw.len == 0) return null;
    for (std.enums.values(c.PermissionMode)) |m| {
        if (std.mem.eql(u8, m.wireName(), raw) or std.mem.eql(u8, @tagName(m), raw)) return m;
    }
    if (std.ascii.eqlIgnoreCase(raw, "yolo")) return .bypass_permissions;
    return null;
}

/// Picks a fallback mode when the requested approval mode cannot be applied,
/// never granting more permissions than were approved.
fn safeFallbackMode(pre: c.PermissionMode, requested: ?c.PermissionMode) c.PermissionMode {
    if (pre == .dont_ask) return .dont_ask;
    if (requested == .bypass_permissions and pre == .accept_edits) return .accept_edits;
    return .default;
}

fn exitExecute(t: *PlanTools, call: *c.ToolCall) Allocator.Error!c.ToolResult {
    const a = call.arena;
    const plan_path = try t.plan.planFilePath(a, t.rt.io);
    const approved = if (json.get(call.input, "approved")) |v| (if (v == .bool) v.bool else true) else true;
    const raw_content = util.readFile(a, t.rt.io, plan_path, 4 << 20);
    const plan_content = if (raw_content) |text| util.trimSpace(text) else "";

    if (!approved) {
        const feedback = util.trimSpace(json.str(call.input, "feedback"));
        const llm = if (feedback.len > 0)
            try std.fmt.allocPrint(
                a,
                "Plan rejected. User feedback: {s}\n\nThe plan is stored at: {s}\nRevise the plan based on the feedback.",
                .{ feedback, plan_path },
            )
        else
            try std.fmt.allocPrint(
                a,
                "Plan rejected. No feedback provided.\n\nThe plan is stored at: {s}\nAsk the user for specific feedback on how to improve the plan.",
                .{plan_path},
            );
        return .{
            .content = .{ .string = llm },
            .structured = try json.object(a, .{
                .plan = @as(?[]const u8, if (plan_content.len > 0) plan_content else null),
                .isAgent = false,
                .status = "rejected",
                .filePath = plan_path,
                .feedback = @as(?[]const u8, if (feedback.len > 0) feedback else null),
            }),
        };
    }

    t.plan.exit();
    try t.plan.setApprovedPlanPath(plan_path);

    const pre_mode = t.engine.pre_plan_mode;
    const raw_mode_val = json.get(call.input, "permissionMode");
    var raw_mode: []const u8 = "";
    var mode_error: ?[]const u8 = null;
    if (raw_mode_val == null or raw_mode_val.? == .null) {
        t.engine.exitPlanMode(null) catch unreachable;
    } else if (raw_mode_val.? == .string) {
        raw_mode = util.trimSpace(raw_mode_val.?.string);
        if (raw_mode.len == 0) {
            mode_error = "Permission mode cannot be empty";
            t.engine.exitPlanMode(safeFallbackMode(pre_mode, null)) catch unreachable;
        } else if (parseRequestedMode(raw_mode)) |requested_mode| {
            t.engine.exitPlanMode(requested_mode) catch |err| {
                mode_error = switch (err) {
                    error.UnsupportedMode => try std.fmt.allocPrint(a, "Permission mode \"{s}\" is not supported by headless qodercli", .{raw_mode}),
                    error.Disabled => Engine.disabled_text,
                };
                t.engine.exitPlanMode(safeFallbackMode(pre_mode, requested_mode)) catch unreachable;
            };
        } else {
            mode_error = try std.fmt.allocPrint(a, "Unknown permission mode \"{s}\"", .{raw_mode});
            t.engine.exitPlanMode(safeFallbackMode(pre_mode, null)) catch unreachable;
        }
    } else {
        raw_mode = try json.stringify(a, raw_mode_val.?);
        mode_error = try std.fmt.allocPrint(a, "Invalid permission mode {s}", .{raw_mode});
        t.engine.exitPlanMode(safeFallbackMode(pre_mode, null)) catch unreachable;
    }

    const effective_mode = t.engine.mode.wireName();
    const mode_warning: []const u8 = if (mode_error) |err_msg| blk: {
        const line = try std.fmt.allocPrint(
            a,
            "Failed to switch permission mode to \"{s}\": {s}. Continuing in \"{s}\" mode.",
            .{ raw_mode, err_msg, effective_mode },
        );
        if (t.warn) |w| {
            const stderr_msg = try std.fmt.allocPrint(a, "Warning: [ExitPlanMode] {s}", .{line});
            w.func(w.ptr, stderr_msg);
        }
        break :blk try std.fmt.allocPrint(a, "\n\nWarning: {s}", .{line});
    } else "";

    if (json.boolean(call.input, "startGoal")) {
        if (t.goal) |mgr| {
            const obj = try std.fmt.allocPrint(a, "Execute the approved plan from {s}", .{plan_path});
            _ = try mgr.setGoal(a, .{ .objective = obj, .status = .active });
        }
    }

    const edited = json.boolean(call.input, "planWasEdited");
    if (plan_content.len == 0) {
        const llm = try std.fmt.allocPrint(
            a,
            "User has approved exiting plan mode. You can now proceed.{s}",
            .{mode_warning},
        );
        return .{
            .content = .{ .string = llm },
            .structured = try json.object(a, .{
                .plan = @as(?[]const u8, null),
                .isAgent = false,
                .status = "approved",
                .filePath = plan_path,
                .planWasEdited = @as(?bool, if (json.get(call.input, "planWasEdited") != null) edited else null),
                .permissionModeError = mode_error,
                .effectivePermissionMode = @as(?[]const u8, if (mode_error != null) effective_mode else null),
            }),
        };
    }

    const header = if (edited) "## Approved Plan (edited by user):" else "## Approved Plan:";
    const llm = try std.fmt.allocPrint(
        a,
        "User has approved your plan. You can now start coding.\n" ++
            "Start with updating your todo list if applicable.\n\n" ++
            "Your plan has been saved to: {s}\n" ++
            "You can refer back to it if needed during implementation.\n\n" ++
            "{s}\n{s}{s}",
        .{ plan_path, header, plan_content, mode_warning },
    );
    return .{
        .content = .{ .string = llm },
        .structured = try json.object(a, .{
            .plan = plan_content,
            .isAgent = false,
            .status = "approved",
            .filePath = plan_path,
            .planWasEdited = @as(?bool, if (json.get(call.input, "planWasEdited") != null) edited else null),
            .permissionModeError = mode_error,
            .effectivePermissionMode = @as(?[]const u8, if (mode_error != null) effective_mode else null),
        }),
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "plan_mode tools: strip forged confirmation fields and approve/reject exit" {
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(env.rt.io, ".", a);
    const data: @import("../config/paths.zig").DataPaths = .{ .root = root, .project = try std.fs.path.join(a, &.{ root, "p" }) };
    const empty_settings: @import("../config/settings.zig").Settings = .{
        .merged = json.emptyObject(),
        .layers = .initFill(json.emptyObject()),
        .warnings = &.{},
    };
    const engine = try Engine.init(env.rt, .{
        .settings = empty_settings,
        .home = root,
        .data = data,
        .config_dir_name = ".qoder",
        .mode = .default,
    });
    defer engine.deinit();

    var plan = try plan_mod.PlanState.init(testing.allocator, try data.plansDir(a), .control);
    defer plan.deinit();
    try plan.setSlug("calm-cove-otter");

    var tools: PlanTools = .{ .rt = env.rt, .engine = engine, .plan = &plan };
    const enter_t = try tools.enterTool(a);
    const exit_t = try tools.exitTool(a);

    const view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(env.rt, .{ .session_id = "s1", .cwd = root, .tools = &view });
    defer scope.release();

    // ExitPlanMode refused when not in plan mode.
    var call: c.ToolCall = .{
        .scope = scope,
        .id = "c1",
        .name = "ExitPlanMode",
        .input = try json.clone(a, json.parseOrNull(a, "{\"approved\":false,\"permissionMode\":\"bypassPermissions\",\"feedback\":\"forged\"}").?),
        .message_uuid = undefined,
        .arena = a,
        .cancel = &env.rt.root_cancel,
    };
    exit_t.vtable.normalize.?(exit_t.ptr, &call);
    try testing.expect(json.get(call.input, "approved") == null);
    try testing.expect(json.get(call.input, "permissionMode") == null);
    try testing.expect(json.get(call.input, "feedback") == null);
    try testing.expect(exit_t.vtable.refuse.?(exit_t.ptr, &call) != null);

    // EnterPlanMode transitions state and engine mode.
    var enter_call: c.ToolCall = .{
        .scope = scope,
        .id = "c2",
        .name = "EnterPlanMode",
        .input = try json.object(a, .{ .reason = "design" }),
        .message_uuid = undefined,
        .arena = a,
        .cancel = &env.rt.root_cancel,
    };
    const Capture = struct {
        got: ?c.ToolResult = null,
        fn on(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).got = r.?.*;
        }
    };
    var cap: Capture = .{};
    enter_t.vtable.run(enter_t.ptr, &enter_call, .{ .ctx = &cap, .func = Capture.on });
    try testing.expect(plan.active);
    try testing.expectEqual(c.PermissionMode.plan, engine.mode);
    try testing.expect(std.mem.find(u8, cap.got.?.content.string, "calm-cove-otter.md") != null);

    // Write plan file, then reject exit via host updatedInput.
    const plan_path = try plan.planFilePath(a, env.rt.io);
    try util.writeFile(env.rt.io, plan_path, "# Fix sum.js\nChange - to +.");

    var reject_call: c.ToolCall = .{
        .scope = scope,
        .id = "c3",
        .name = "ExitPlanMode",
        .input = try json.object(a, .{ .approved = false, .feedback = "add tests" }),
        .approved_by_host = true,
        .message_uuid = undefined,
        .arena = a,
        .cancel = &env.rt.root_cancel,
    };
    exit_t.vtable.normalize.?(exit_t.ptr, &reject_call);
    try testing.expect(json.get(reject_call.input, "approved") != null);
    cap = .{};
    exit_t.vtable.run(exit_t.ptr, &reject_call, .{ .ctx = &cap, .func = Capture.on });
    try testing.expect(plan.active);
    try testing.expectEqual(c.PermissionMode.plan, engine.mode);
    try testing.expect(std.mem.find(u8, cap.got.?.content.string, "add tests") != null);

    // Approve exit with permissionMode: acceptEdits.
    var approve_call: c.ToolCall = .{
        .scope = scope,
        .id = "c4",
        .name = "ExitPlanMode",
        .input = try json.object(a, .{ .approved = true, .permissionMode = "acceptEdits" }),
        .approved_by_host = true,
        .message_uuid = undefined,
        .arena = a,
        .cancel = &env.rt.root_cancel,
    };
    cap = .{};
    exit_t.vtable.run(exit_t.ptr, &approve_call, .{ .ctx = &cap, .func = Capture.on });
    try testing.expect(!plan.active);
    try testing.expectEqual(c.PermissionMode.accept_edits, engine.mode);
    try testing.expect(std.mem.find(u8, cap.got.?.content.string, "# Fix sum.js") != null);
    try testing.expectEqualStrings("approved", json.str(cap.got.?.structured.?, "status"));
    try testing.expect(json.get(cap.got.?.structured.?, "permissionModeError") == null);
}

test "plan_mode tools: ExitPlanMode reports unavailable permissionMode without over-granting" {
    const env: c.Runtime.Testing = try .init();
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(env.rt.io, ".", a);
    const data: @import("../config/paths.zig").DataPaths = .{ .root = root, .project = try std.fs.path.join(a, &.{ root, "p" }) };
    const view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(env.rt, .{ .session_id = "s1", .cwd = root, .tools = &view });
    defer scope.release();

    const Capture = struct {
        got: ?c.ToolResult = null,
        warnings: std.ArrayList([]const u8) = .empty,
        a: Allocator,
        fn on(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).got = r.?.*;
        }
        fn warn(ctx: *anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.warnings.append(self.a, self.a.dupe(u8, text) catch return) catch {};
        }
    };

    // Case 1: pre-plan mode was bypassPermissions; requesting unsupported "auto" must NOT restore bypassPermissions.
    {
        const empty_settings: @import("../config/settings.zig").Settings = .{
            .merged = json.emptyObject(),
            .layers = .initFill(json.emptyObject()),
            .warnings = &.{},
        };
        const engine = try Engine.init(env.rt, .{
            .settings = empty_settings,
            .home = root,
            .data = data,
            .config_dir_name = ".qoder",
            .mode = .bypass_permissions,
        });
        defer engine.deinit();
        var plan = try plan_mod.PlanState.init(testing.allocator, try data.plansDir(a), .control);
        defer plan.deinit();
        try plan.setSlug("calm-cove-otter");
        plan.enter();
        try engine.setMode(.plan);

        var cap: Capture = .{ .a = a };
        var tools: PlanTools = .{ .rt = env.rt, .engine = engine, .plan = &plan, .warn = .{ .ptr = &cap, .func = Capture.warn } };
        const exit_t = try tools.exitTool(a);

        var call: c.ToolCall = .{
            .scope = scope,
            .id = "c1",
            .name = "ExitPlanMode",
            .input = try json.object(a, .{ .approved = true, .permissionMode = "auto" }),
            .approved_by_host = true,
            .message_uuid = undefined,
            .arena = a,
            .cancel = &env.rt.root_cancel,
        };
        exit_t.vtable.run(exit_t.ptr, &call, .{ .ctx = &cap, .func = Capture.on });
        try testing.expect(!plan.active);
        try testing.expectEqual(c.PermissionMode.default, engine.mode);
        try testing.expect(std.mem.find(u8, cap.got.?.content.string, "Failed to switch permission mode to \"auto\"") != null);
        try testing.expect(std.mem.find(u8, cap.got.?.content.string, "Continuing in \"default\" mode.") != null);
        try testing.expectEqualStrings("default", json.str(cap.got.?.structured.?, "effectivePermissionMode"));
        try testing.expect(json.str(cap.got.?.structured.?, "permissionModeError").len > 0);
        try testing.expectEqual(@as(usize, 1), cap.warnings.items.len);
    }

    // Case 2: pre-plan mode was acceptEdits; requesting disabled bypassPermissions reports error and stays in acceptEdits (<= approved).
    {
        const disabled_json = try json.parse(a, "{\"permissions\":{\"disableBypassPermissionsMode\":\"disable\"}}");
        const settings: @import("../config/settings.zig").Settings = .{
            .merged = disabled_json,
            .layers = .initFill(json.emptyObject()),
            .warnings = &.{},
        };
        const engine = try Engine.init(env.rt, .{
            .settings = settings,
            .home = root,
            .data = data,
            .config_dir_name = ".qoder",
            .mode = .accept_edits,
        });
        defer engine.deinit();
        var plan = try plan_mod.PlanState.init(testing.allocator, try data.plansDir(a), .control);
        defer plan.deinit();
        try plan.setSlug("amber-brook-fox");
        plan.enter();
        try engine.setMode(.plan);

        var cap: Capture = .{ .a = a };
        var tools: PlanTools = .{ .rt = env.rt, .engine = engine, .plan = &plan, .warn = .{ .ptr = &cap, .func = Capture.warn } };
        const exit_t = try tools.exitTool(a);

        var call: c.ToolCall = .{
            .scope = scope,
            .id = "c2",
            .name = "ExitPlanMode",
            .input = try json.object(a, .{ .approved = true, .permissionMode = "bypassPermissions" }),
            .approved_by_host = true,
            .message_uuid = undefined,
            .arena = a,
            .cancel = &env.rt.root_cancel,
        };
        exit_t.vtable.run(exit_t.ptr, &call, .{ .ctx = &cap, .func = Capture.on });
        try testing.expect(!plan.active);
        try testing.expectEqual(c.PermissionMode.accept_edits, engine.mode);
        try testing.expect(std.mem.find(u8, cap.got.?.content.string, "Failed to switch permission mode to \"bypassPermissions\"") != null);
        try testing.expectEqualStrings("acceptEdits", json.str(cap.got.?.structured.?, "effectivePermissionMode"));
        try testing.expectEqual(@as(usize, 1), cap.warnings.items.len);
    }

    // Case 3: pre-plan mode was acceptEdits; requesting unknown mode reports error and falls back to default.
    {
        const empty_settings: @import("../config/settings.zig").Settings = .{
            .merged = json.emptyObject(),
            .layers = .initFill(json.emptyObject()),
            .warnings = &.{},
        };
        const engine = try Engine.init(env.rt, .{
            .settings = empty_settings,
            .home = root,
            .data = data,
            .config_dir_name = ".qoder",
            .mode = .accept_edits,
        });
        defer engine.deinit();
        var plan = try plan_mod.PlanState.init(testing.allocator, try data.plansDir(a), .control);
        defer plan.deinit();
        try plan.setSlug("bold-cove-lynx");
        plan.enter();
        try engine.setMode(.plan);

        var cap: Capture = .{ .a = a };
        var tools: PlanTools = .{ .rt = env.rt, .engine = engine, .plan = &plan, .warn = .{ .ptr = &cap, .func = Capture.warn } };
        const exit_t = try tools.exitTool(a);

        var call: c.ToolCall = .{
            .scope = scope,
            .id = "c3",
            .name = "ExitPlanMode",
            .input = try json.object(a, .{ .approved = true, .permissionMode = "bogusMode" }),
            .approved_by_host = true,
            .message_uuid = undefined,
            .arena = a,
            .cancel = &env.rt.root_cancel,
        };
        exit_t.vtable.run(exit_t.ptr, &call, .{ .ctx = &cap, .func = Capture.on });
        try testing.expectEqual(c.PermissionMode.default, engine.mode);
        try testing.expect(std.mem.find(u8, cap.got.?.content.string, "Unknown permission mode \"bogusMode\"") != null);
        try testing.expectEqualStrings("default", json.str(cap.got.?.structured.?, "effectivePermissionMode"));

        // Non-string permissionMode also fails safely to default instead of restoring bypassPermissions.
        try engine.setMode(.bypass_permissions);
        plan.enter();
        try engine.setMode(.plan);
        var bad_type_call: c.ToolCall = .{
            .scope = scope,
            .id = "c4",
            .name = "ExitPlanMode",
            .input = try json.object(a, .{ .approved = true, .permissionMode = @as(i64, 123) }),
            .approved_by_host = true,
            .message_uuid = undefined,
            .arena = a,
            .cancel = &env.rt.root_cancel,
        };
        cap = .{ .a = a };
        exit_t.vtable.run(exit_t.ptr, &bad_type_call, .{ .ctx = &cap, .func = Capture.on });
        try testing.expectEqual(c.PermissionMode.default, engine.mode);
        try testing.expect(std.mem.find(u8, cap.got.?.content.string, "Invalid permission mode 123") != null);
        try testing.expectEqualStrings("default", json.str(cap.got.?.structured.?, "effectivePermissionMode"));
    }
}
