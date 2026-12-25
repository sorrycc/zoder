//! The Skill tool: puts the text of a skill into the conversation. Follows QC
//! `core/tools/activate-skill.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const HookEngine = @import("../hooks/Engine.zig");
const Engine = @import("../permission/Engine.zig");
const ToolHost = @import("../tools/Host.zig");
const model_errors = @import("../tools/model_errors.zig");
const body = @import("body.zig");
const listing = @import("listing.zig");
const loop_skill = @import("loop.zig");
const workflow_builtins = @import("../workflow/builtins.zig");
const Catalog = @import("Catalog.zig");
const Skill = Catalog.Skill;
const Allocator = std.mem.Allocator;

/// Runs a skill in an agent of its own. The continuation gets the result.
pub const ForkRunner = struct {
    ptr: *anyopaque,
    run: *const fn (*anyopaque, *c.ToolCall, *const Skill, text: []const u8, c.ToolCont) void,
};

pub const SkillTool = struct {
    catalog: *Catalog,
    body: *const body.Host,
    hooks: *HookEngine,
    /// null only in tests: such skills are refused then.
    fork: ?ForkRunner = null,

    pub fn tool(s: *SkillTool, arena: Allocator) Allocator.Error!c.Tool {
        return .{ .ptr = s, .spec = try ToolHost.spec(arena, "Skill"), .vtable = &vtable };
    }

    /// The text reached the conversation of `agent`, null for the main one: from
    /// now on its hooks count, and it is told again after a compaction.
    pub fn consumed(s: *SkillTool, agent: ?[]const u8, skill: *const Skill, text: []const u8) void {
        var buf: [512]u8 = undefined;
        const owner = std.fmt.bufPrint(&buf, "skill:{s}", .{util.cutUtf8(skill.name, 500)}) catch return;
        if (skill.hooks == .object) s.hooks.registerScoped(owner, skill.hooks, .skill) catch {} else s.hooks.clearScoped(owner);
        s.catalog.activated(agent, skill, text) catch {};
    }

    /// What the skill changes for the rest of the turn.
    pub fn overlay(skill: *const Skill) ?c.QueryOverlay {
        if (skill.allowed_tools.len == 0 and skill.model == null and skill.effort == null) return null;
        return .{ .allowed_tools = skill.allowed_tools, .model_key = skill.model, .effort = skill.effort };
    }
};

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .preflight = preflight,
    .permission_target = target,
    .run = run,
};

fn of(ptr: *anyopaque) *SkillTool {
    return @ptrCast(@alignCast(ptr));
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = false };
}

fn validate(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    return if (util.trimSpace(json.str(call.input, "skill")).len == 0) "skill must be a non-empty string" else null;
}

fn isMain(call: *const c.ToolCall) bool {
    return call.scope.agent_id == null;
}

pub fn failure(call: *c.ToolCall, text: []const u8, hard: bool) c.ToolResult {
    return model_errors.xmlFailure(call.arena, text, text, hard) catch .{
        .content = .{ .string = text },
        .is_error = true,
        .error_message = text,
        .structured = json.object(call.arena, .{ .isHardFailure = hard }) catch null,
    };
}

pub fn plainFailure(call: *c.ToolCall, text: []const u8, hard: bool) c.ToolResult {
    var r = ToolHost.failure(call.arena, text, hard);
    r.error_message = text;
    return r;
}

pub fn noFork(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "Skill \"{s}\" requires subagent support, which is not available in this build.", .{name});
}

fn preflight(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const rt = call.scope.rt;
    const problem = check(of(ptr), call) catch {
        const res = failure(call, "Out of memory", false);
        return cont.func(cont.ctx, rt, &res);
    };
    if (problem) |res| return cont.func(cont.ctx, rt, &res);
    cont.func(cont.ctx, rt, null);
}

fn check(s: *SkillTool, call: *c.ToolCall) Allocator.Error!?c.ToolResult {
    const a = call.arena;
    const name = json.str(call.input, "skill");
    const skill = s.catalog.get(name) orelse {
        const trimmed = std.mem.trimStart(u8, util.trimSpace(name), "/");
        if (!s.catalog.scheduling_enabled and std.ascii.eqlIgnoreCase(trimmed, loop_skill.skill_name)) {
            return failure(call, loop_skill.plain_print_refusal, false);
        }
        if (s.catalog.deep_research_wanted and !s.catalog.web_search_available and std.ascii.eqlIgnoreCase(trimmed, workflow_builtins.deep_research_name)) {
            return failure(call, workflow_builtins.deep_research_no_websearch_msg, false);
        }
        const raw = try s.catalog.notFound(a, name, isMain(call));
        const requested = try listing.oneLine(a, util.trimSpace(name));
        const model_msg = try std.fmt.allocPrint(a, "Unknown skill: {s}", .{requested});
        return try model_errors.xmlFailure(a, model_msg, raw, false);
    };
    // One that is switched off is refused by the permission check.
    if (try s.catalog.refusal(a, skill, false, isMain(call))) |r| return if (r.off) null else failure(call, r.text, false);
    return if (skill.fork and s.fork == null) failure(call, try noFork(a, skill.name), false) else null;
}

/// A skill that brings rights, hooks or a shell with it needs consent.
fn target(ptr: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    const s = of(ptr);
    const name = std.mem.trimStart(u8, json.str(call.input, "skill"), "/");
    const skill = s.catalog.get(name) orelse return .{ .tool = "Skill", .kind = .{ .content = name }, .default = .ask };
    const plain = skill.allowed_tools.len == 0 and skill.hooks == .null and skill.shell.len == 0 and (!skill.fork or skill.source == .builtin);
    const refusal = s.catalog.refusal(call.arena, skill, false, isMain(call)) catch null;
    const plan_fork_refusal: ?[]const u8 = if (skill.fork) blk: {
        if (s.body.engine) |e| if (e.effectiveMode(call.scope) == .plan) break :blk Engine.plan_agent_deny_text;
        break :blk null;
    } else null;
    return .{
        .tool = "Skill",
        .kind = .{ .content = skill.name },
        .default = if (plain) .allow else .ask,
        .refusal = plan_fork_refusal orelse if (refusal) |r| r.text else null,
    };
}

const Run = struct {
    s: *SkillTool,
    call: *c.ToolCall,
    skill: *const Skill,
    cont: c.ToolCont,

    fn rendered(ctx: *anyopaque, rt: *c.Runtime, r: body.Rendered) void {
        const x: *Run = @ptrCast(@alignCast(ctx));
        switch (r) {
            .failed => |why| x.cont.func(x.cont.ctx, rt, &plainFailure(x.call, why, true)),
            .ok => |text| {
                if (x.skill.fork) return x.s.fork.?.run(x.s.fork.?.ptr, x.call, x.skill, text, x.cont);
                const result = x.done(text) catch plainFailure(x.call, "Out of memory", true);
                x.cont.func(x.cont.ctx, rt, &result);
            },
        }
    }

    fn done(x: *Run, text_: []const u8) Allocator.Error!c.ToolResult {
        const a = x.call.arena;
        const skill = x.skill;
        const text = try a.dupe(u8, text_);
        x.s.consumed(x.call.scope.agent_id, skill, text);
        const blocks = try a.dupe(c.Block, &.{.{ .text = .{ .text = text } }});
        return .{
            .content = .{ .string = try std.fmt.allocPrint(a, "Launching skill: {s}", .{skill.name}) },
            .structured = try json.object(a, .{
                .success = true,
                .commandName = skill.name,
                .allowedTools = @as(?[]const []const u8, if (skill.allowed_tools.len > 0) skill.allowed_tools else null),
                .model = skill.model,
                .status = "inline",
            }),
            .followup = try a.dupe(c.Message, &.{.{ .role = .user, .blocks = blocks }}),
            .followup_shown = 1,
            .query_overlay = SkillTool.overlay(skill),
        };
    }
};

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const s = of(ptr);
    const rt = call.scope.rt;
    // Hooks can have changed the input since the last look.
    const skill = s.catalog.get(json.str(call.input, "skill")) orelse
        return cont.func(cont.ctx, rt, &failure(call, "The skill is gone", false));
    const x = call.arena.create(Run) catch return cont.func(cont.ctx, rt, &failure(call, "Out of memory", true));
    x.* = .{ .s = s, .call = call, .skill = skill, .cont = cont };
    const args = json.str(call.input, "args");
    body.render(s.body, call.scope, skill, args, call.cancel, .{ .ctx = x, .func = Run.rendered }) catch
        cont.func(cont.ctx, rt, &failure(call, "Out of memory", true));
}
