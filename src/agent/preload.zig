//! Skills that an agent starts with. Each goes through the hooks of a call of
//! the Skill tool, and all of them have to work: otherwise the agent does not
//! start. Follows QC `agents/run-agent.ts` and `skills/skillCallLifecycle.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const ids = @import("../base/ids.zig");
const c = @import("../runtime/contracts.zig");
const Catalog = @import("../skills/Catalog.zig");
const body = @import("../skills/body.zig");
const Allocator = std.mem.Allocator;
const Runtime = c.Runtime;

pub const Options = struct {
    /// As the definition names them. Those that do not exist are left out.
    names: []const []const u8,
    catalog: *const Catalog,
    body: *const body.Host,
    hooks: c.Hooks,
    /// Of the agent: commands in the skills run where it works, with what it
    /// may do.
    scope: *c.Scope,
};

/// `ok`: one text for each skill, in the order of the definition.
pub const Result = union(enum) { ok: []const []const u8, failed: []const u8 };
/// Main thread, exactly once, never from inside `start`.
pub const Cont = struct { ctx: *anyopaque, func: *const fn (*anyopaque, *Runtime, Result) void };

/// Everything is allocated in `a`, an arena that outlives the continuation and
/// that only the main thread uses.
pub fn start(rt: *Runtime, a: Allocator, o: Options, cont: Cont) Allocator.Error!void {
    const p = try a.create(Preload);
    var calls: std.ArrayList(Call) = .empty;
    for (o.names) |name| {
        const skill = o.catalog.get(name) orelse continue;
        if (o.catalog.state(skill) == .off) continue;
        try calls.append(a, .{
            .p = p,
            .id = try std.fmt.allocPrint(a, "skill-{s}", .{ids.newUuid(rt.io)}),
            .input = try json.object(a, .{ .skill = name, .args = "" }),
        });
    }
    p.* = .{ .rt = rt, .a = a, .o = o, .cont = cont, .calls = calls.items };
    p.open = 1;
    for (p.calls) |*x| {
        p.open += 1;
        x.begin();
    }
    rt.complete(.{ .ctx = p, .func = Preload.begun }, .{});
}

const Call = struct {
    p: *Preload,
    id: []const u8,
    input: json.Value,
    text: []const u8 = "",
    /// Its hooks know how it ended.
    told: bool = false,

    fn begin(x: *Call) void {
        x.fire(.PreToolUse, .{}, afterPre);
    }

    fn fire(x: *Call, event: c.HookEvent, more: anytype, comptime next: fn (*Call, *const c.HookOutcome) Allocator.Error!void) void {
        const p = x.p;
        const h = p.o.hooks;
        const input = x.describe(more) catch return p.fail("Out of memory");
        h.fire(h.ptr, p.o.scope, event, input, .{ .ctx = x, .func = struct {
            fn on(ctx: ?*anyopaque, _: *Runtime, o: *const c.HookOutcome) void {
                const y: *Call = @ptrCast(@alignCast(ctx.?));
                next(y, o) catch y.p.fail("Out of memory");
            }
        }.on });
    }

    fn describe(x: *Call, more: anytype) Allocator.Error!json.Value {
        const a = x.p.a;
        var v = try json.object(a, .{ .tool_use_id = x.id, .tool_name = "Skill", .tool_input = x.input });
        const extra = try json.object(a, more);
        for (extra.object.keys(), extra.object.values()) |k, y| try json.put(a, &v, k, y);
        return v;
    }

    fn afterPre(x: *Call, o: *const c.HookOutcome) Allocator.Error!void {
        const p = x.p;
        const a = p.a;
        if (o.stop or o.decision == .deny or o.decision == .ask) {
            x.told = true;
            const why = if (o.stop_reason.len > 0) o.stop_reason else o.reason;
            return p.fail(if (why.len > 0) try a.dupe(u8, why) else "Skill call blocked by PreToolUse hook.");
        }
        if (o.updated_input) |v| if (v == .object) for (v.object.keys(), v.object.values()) |k, y|
            try json.put(a, &x.input, try a.dupe(u8, k), try json.clone(a, y));
        const args = json.get(x.input, "args") orelse json.Value{ .string = "" };
        const name = json.str(x.input, "skill");
        if (util.trimSpace(name).len == 0 or args != .string) return p.fail("Invalid Skill input after PreToolUse hook.");
        if (p.failed != null or p.o.scope.cancel.requested()) return p.settled();
        const skill = p.o.catalog.get(name) orelse return p.fail(try std.fmt.allocPrint(a, "Skill \"{s}\" is unavailable.", .{name}));
        if (try p.o.catalog.refusal(a, skill, false, false)) |r| return p.fail(r.text);
        x.input = try json.object(a, .{ .skill = skill.name, .args = args.string });
        try body.render(p.o.body, p.o.scope, skill, args.string, &p.o.scope.cancel, .{ .ctx = x, .func = rendered });
    }

    fn rendered(ctx: *anyopaque, _: *Runtime, r: body.Rendered) void {
        const x: *Call = @ptrCast(@alignCast(ctx));
        const p = x.p;
        switch (r) {
            .failed => |why| p.fail(p.a.dupe(u8, why) catch "Out of memory"),
            .ok => |text| {
                const name = json.str(x.input, "skill");
                x.text = std.fmt.allocPrint(p.a, "<command-message>{s}</command-message>\n<command-name>{s}</command-name>\n<skill-format>true</skill-format>\n\n{s}\n", .{ name, name, text }) catch return p.fail("Out of memory");
                p.settled();
            },
        }
    }

    fn afterEnd(x: *Call, _: *const c.HookOutcome) Allocator.Error!void {
        x.p.next();
    }
};

const Preload = struct {
    rt: *Runtime,
    a: Allocator,
    o: Options,
    cont: Cont,
    calls: []Call,
    open: usize = 0,
    /// The first problem.
    failed: ?[]const u8 = null,
    /// All texts are there, or one is missing; now the hooks hear about it.
    ending: bool = false,
    at: usize = 0,

    fn begun(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        settled(@ptrCast(@alignCast(ctx.?)));
    }

    fn fail(p: *Preload, why: []const u8) void {
        if (p.failed == null) p.failed = why;
        if (p.ending) p.next() else p.settled();
    }

    fn settled(p: *Preload) void {
        p.open -= 1;
        if (p.open > 0) return;
        if (p.failed == null and p.o.scope.cancel.requested()) p.failed = "Operation cancelled.";
        p.ending = true;
        p.next();
    }

    /// Tells the hooks of one skill after the other how it went.
    fn next(p: *Preload) void {
        if (p.failed == null and p.o.scope.cancel.requested()) p.failed = "Operation cancelled.";
        while (p.at < p.calls.len) {
            const x = &p.calls[p.at];
            p.at += 1;
            if (x.told) continue;
            x.told = true;
            if (p.failed) |why| return x.fire(.PostToolUseFailure, .{ .@"error" = why }, Call.afterEnd);
            return x.fire(.PostToolUse, .{ .tool_response = .{ .success = true, .commandName = json.str(x.input, "skill"), .status = "inline" } }, Call.afterEnd);
        }
        if (p.failed) |why| return p.cont.func(p.cont.ctx, p.rt, .{ .failed = why });
        const out = p.a.alloc([]const u8, p.calls.len) catch return p.cont.func(p.cont.ctx, p.rt, .{ .failed = "Out of memory" });
        for (out, p.calls) |*to, *x| to.* = x.text;
        p.cont.func(p.cont.ctx, p.rt, .{ .ok = out });
    }
};
