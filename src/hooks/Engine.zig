//! The hook engine without any hooks. Outcomes still arrive through the
//! completion queue, so callers are asynchronous from the start; phases 3 and
//! 4 fill it in without changing them.

const Engine = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");

rt: *c.Runtime,

pub fn hooks(e: *Engine) c.Hooks {
    return .{ .ptr = e, .fire = fire };
}

const Pending = struct {
    node: c.Runtime.Node,
    cont: c.HookCont,

    fn deliver(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const p: *Pending = @ptrCast(@alignCast(ctx.?));
        p.cont.func(p.cont.ctx, rt, &.{});
    }
    fn dispose(node: *c.Runtime.Node, rt: *c.Runtime) void {
        rt.gpa.destroy(@as(*Pending, @fieldParentPtr("node", node)));
    }
};

fn fire(ptr: *anyopaque, _: *c.Scope, _: c.HookEvent, _: json.Value, cont: c.HookCont) void {
    const e: *Engine = @ptrCast(@alignCast(ptr));
    const p = e.rt.gpa.create(Pending) catch @panic("out of memory"); // a lost outcome would hang the caller
    p.* = .{ .node = .{ .cont = .{ .ctx = p, .func = Pending.deliver }, .dispose = Pending.dispose }, .cont = cont };
    e.rt.post(&p.node);
}

test "turn hooks: the empty engine answers later" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var e: Engine = .{ .rt = t.rt };
    var scope: c.Scope = undefined;
    var done = false;
    const h = e.hooks();
    h.fire(h.ptr, &scope, .PreToolUse, .null, .{ .ctx = &done, .func = struct {
        fn on(ctx: ?*anyopaque, _: *c.Runtime, o: *const c.HookOutcome) void {
            @as(*bool, @ptrCast(ctx.?)).* = !o.ran;
        }
    }.on });
    try std.testing.expect(!done);
    t.rt.pumpUntil(&done);
}
