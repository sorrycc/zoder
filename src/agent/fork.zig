//! Skills with `context: fork`: an agent gets the text of the skill as its
//! task, and the caller only its answer. Follows QC `tools/activate-skill.ts`
//! (`runForkedSkillCore`).

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Catalog = @import("../skills/Catalog.zig");
const skill_tool = @import("../skills/tool.zig");
const builtin = @import("builtin.zig");
const model = @import("model.zig");
const Definition = @import("definition.zig").Definition;
const subagent = @import("subagent.zig");
const Agents = subagent.Agents;
const Skill = Catalog.Skill;
const Allocator = std.mem.Allocator;
const Runtime = c.Runtime;

pub const Result = union(enum) {
    /// What the agent said last, or null when it said nothing.
    ok: ?[]const u8,
    failed: []const u8,
    /// It was stopped, alone or with its caller.
    stopped,
};

/// Valid only during the call.
pub fn resultOf(o: *const subagent.Outcome) Result {
    return switch (o.terminate) {
        .goal, .max_turns => .{ .ok = o.final_text },
        .aborted => .stopped,
        .timeout, .failed, .not_started => .{ .failed = o.error_text orelse "Unknown error" },
    };
}

/// The type that the skill names, or else the one for everything.
fn typeOf(s: *Agents, skill: *const Skill) ?*const Definition {
    if (skill.agent) |name| if (s.registry.get(name)) |d| return d;
    if (s.registry.get(builtin.general_purpose)) |d| return d;
    const all = s.registry.active.values();
    return if (all.len > 0) all[0] else null;
}

/// `text` is the skill, filled in. Without an error `done` runs once, maybe
/// before this returns. Null, or why the skill cannot run; allocated in `a`.
pub fn start(s: *Agents, a: Allocator, parent: *c.Scope, tool_use_id: ?[]const u8, skill: *const Skill, args: []const u8, text: []const u8, done: subagent.OutcomeCont) Allocator.Error!?[]const u8 {
    const d = typeOf(s, skill) orelse return "There is no agent that could run it.";
    const key = switch (try model.choose(a, s.catalog, "", skill.model, d)) {
        .inherit => "",
        .key => |k| k,
        .bad => |why| return why,
    };
    const what = try std.fmt.allocPrint(a, "/{s} {s}", .{ skill.name, args });
    try subagent.launch(s, .{
        .parent = parent,
        .definition = d,
        .prompt = text,
        .description = std.mem.trim(u8, what, " \t\r\n"),
        .tool_use_id = tool_use_id,
        .model_key = key,
        .fork = .{ .tools = skill.allowed_tools, .effort = skill.effort, .hooks = skill.hooks },
    }, done);
    return null;
}

pub fn runner(s: *Agents) skill_tool.ForkRunner {
    return .{ .ptr = s, .run = run };
}

const Run = struct { call: *c.ToolCall, skill: *const Skill, cont: c.ToolCont };

fn run(ptr: *anyopaque, call: *c.ToolCall, skill: *const Skill, text: []const u8, cont: c.ToolCont) void {
    begin(@ptrCast(@alignCast(ptr)), call, skill, text, cont) catch
        cont.func(cont.ctx, call.scope.rt, &skill_tool.failure(call, "Out of memory", true));
}

fn begin(s: *Agents, call: *c.ToolCall, skill: *const Skill, text: []const u8, cont: c.ToolCont) Allocator.Error!void {
    const x = try call.arena.create(Run);
    x.* = .{ .call = call, .skill = skill, .cont = cont };
    if (try start(s, call.arena, call.scope, call.id, skill, json.str(call.input, "args"), text, .{ .ctx = x, .func = finished })) |why| {
        const result = try report(x, .{ .failed = why });
        cont.func(cont.ctx, s.rt, &result);
    }
}

fn finished(ctx: *anyopaque, rt: *Runtime, o: *const subagent.Outcome) void {
    const x: *Run = @ptrCast(@alignCast(ctx));
    const result = report(x, resultOf(o)) catch skill_tool.failure(x.call, "Out of memory", true);
    x.cont.func(x.cont.ctx, rt, &result);
}

fn report(x: *Run, r: Result) Allocator.Error!c.ToolResult {
    const a = x.call.arena;
    const name = x.skill.name;
    switch (r) {
        .failed => |why| return skill_tool.plainFailure(x.call, try std.fmt.allocPrint(a, "Failed to execute forked skill \"{s}\": {s}", .{ name, why }), true),
        .stopped => return skill_tool.plainFailure(x.call, try std.fmt.allocPrint(a, "Forked skill \"{s}\" was stopped.", .{name}), true),
        .ok => |text| {
            const said = std.mem.trim(u8, text orelse "", " \t\r\n");
            const answer = if (said.len > 0) try a.dupe(u8, said) else "Skill execution completed";
            return .{
                .content = .{ .string = try std.fmt.allocPrint(a, "Skill \"{s}\" completed (forked execution).\n\nResult:\n{s}", .{ name, answer }) },
                .structured = try json.object(a, .{ .success = true, .commandName = name, .status = "forked", .result = answer }),
            };
        },
    }
}
