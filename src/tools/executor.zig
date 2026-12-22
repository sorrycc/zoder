//! Runs the tool calls of one assistant message. Every call, whatever its
//! source, takes the same path: view, validate, PreToolUse hook, preflight,
//! permission, run, PostToolUse hook. Phase 1 has no permission rules, so that
//! step always allows.
//!
//! Neighboring calls that are safe to run together do; any other call runs
//! alone. Results keep the order of the calls.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Aggregator = @import("../model/Aggregator.zig");
const Allocator = std.mem.Allocator;

pub const canceled_text = "[Request interrupted by user for tool use]";

pub const Executor = struct {
    registry: *c.Registry,
    hooks: c.Hooks,

    pub fn runner(e: *Executor) c.ToolRunner {
        return .{ .ptr = e, .runBatch = runBatch };
    }

    fn runBatch(ptr: *anyopaque, rt: *c.Runtime, batch: *c.Batch, done: c.BatchDone) void {
        const e: *Executor = @ptrCast(@alignCast(ptr));
        const run = batch.arena.create(BatchRun) catch @panic("out of memory"); // the Turn would wait forever
        run.* = .{ .e = e, .rt = rt, .batch = batch, .done = done, .calls = batch.arena.alloc(CallRun, batch.calls.len) catch @panic("out of memory") };
        for (run.calls, batch.calls, 0..) |*x, call, i| x.* = .{ .run = run, .call = call, .index = i };
        // Not synchronously: the caller may still be setting up.
        rt.complete(.{ .ctx = run, .func = BatchRun.begin }, .{});
    }
};

const BatchRun = struct {
    e: *Executor,
    rt: *c.Runtime,
    batch: *c.Batch,
    done: c.BatchDone,
    calls: []CallRun,
    next: usize = 0,
    active: usize = 0,

    fn begin(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const run: *BatchRun = @ptrCast(@alignCast(ctx.?));
        run.advance();
    }

    /// Starts the next group once the previous one finished.
    fn advance(run: *BatchRun) void {
        if (run.active > 0) return;
        if (run.next == run.calls.len) return run.done.func(run.done.ctx, run.rt, run.batch);
        const first = run.next;
        run.next += 1;
        if (run.concurrent(first)) {
            while (run.next < run.calls.len and run.concurrent(run.next)) run.next += 1;
        }
        // Count the group before starting it: a call may finish at once.
        run.active = run.next - first;
        const end = run.next;
        for (run.calls[first..end]) |*x| x.start();
    }

    fn concurrent(run: *BatchRun, i: usize) bool {
        const call = run.calls[i].call;
        const tool = run.findTool(call.name) orelse return true; // fails immediately
        if (tool.vtable.validate(tool.ptr, call) != null) return true; // so does this
        return tool.vtable.traits(tool.ptr, call).concurrency_safe;
    }

    fn findTool(run: *BatchRun, name: []const u8) ?*const c.Tool {
        const canonical = c.Registry.canonicalName(name);
        if (!run.batch.view.contains(canonical)) return null;
        return run.e.registry.find(canonical);
    }

    fn settled(run: *BatchRun) void {
        run.active -= 1;
        if (run.active == 0) run.advance();
    }
};

const CallRun = struct {
    run: *BatchRun,
    call: *c.ToolCall,
    index: usize,
    tool: *const c.Tool = undefined,
    result: c.ToolResult = undefined,

    fn start(x: *CallRun) void {
        const call = x.call;
        if (call.cancel.requested()) return x.fail(canceled_text, false);
        x.tool = x.run.findTool(call.name) orelse return x.notFound();
        if (x.validate()) |problem| return x.fail(problem, true);
        const h = x.run.e.hooks;
        h.fire(h.ptr, call.scope, .PreToolUse, call.input, .{ .ctx = x, .func = afterPreHook });
    }

    fn validate(x: *CallRun) ?[]const u8 {
        if (Aggregator.toolInputProblem(x.call.input)) |p| return p;
        return x.tool.vtable.validate(x.tool.ptr, x.call);
    }

    fn afterPreHook(ctx: ?*anyopaque, _: *c.Runtime, o: *const c.HookOutcome) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx.?));
        if (o.decision == .deny) return x.fail(o.reason, false);
        if (o.updated_input) |v| {
            x.call.input = json.clone(x.call.arena, v) catch return x.fail("Out of memory", false);
            x.call.input_modified_by_hook = true;
            if (x.validate()) |problem| return x.fail(problem, true);
        }
        const preflight = x.tool.vtable.preflight orelse return x.execute();
        preflight(x.tool.ptr, x.call, .{ .ctx = x, .func = afterPreflight });
    }

    fn afterPreflight(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx));
        if (r) |result| return x.finish(result.*);
        // Phase 2 asks the permission engine here.
        x.execute();
    }

    fn execute(x: *CallRun) void {
        if (x.call.cancel.requested()) return x.fail(canceled_text, false);
        x.tool.vtable.run(x.tool.ptr, x.call, .{ .ctx = x, .func = afterRun });
    }

    fn afterRun(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx));
        const result = r orelse return x.fail("Tool returned no result", true);
        x.result = result.*;
        x.result.content = json.clone(x.call.arena, result.content) catch return x.fail("Out of memory", true);
        if (x.call.cancel.requested()) return x.fail(canceled_text, false);
        const h = x.run.e.hooks;
        const event: c.HookEvent = if (x.result.is_error) .PostToolUseFailure else .PostToolUse;
        h.fire(h.ptr, x.call.scope, event, x.call.input, .{ .ctx = x, .func = afterPostHook });
    }

    fn afterPostHook(ctx: ?*anyopaque, _: *c.Runtime, _: *const c.HookOutcome) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx.?));
        x.finish(x.result);
    }

    fn notFound(x: *CallRun) void {
        const a = x.call.arena;
        var names: [3][]const u8 = undefined;
        const near = x.run.e.registry.suggest(x.run.batch.view, x.call.name, &names);
        var out: std.ArrayList(u8) = .empty;
        write(a, &out, x.call.name, near) catch return x.fail("Error: Tool not found.", false);
        x.finish(.{
            .content = .{ .string = out.items },
            .is_error = true,
            .structured = json.object(a, .{ .isHardFailure = false }) catch null,
        });
    }

    fn write(a: Allocator, out: *std.ArrayList(u8), name: []const u8, near: []const []const u8) Allocator.Error!void {
        try out.print(a, "Error: Tool \"{s}\" not found.", .{name});
        for (near, 0..) |n, i| try out.print(a, "{s}\"{s}\"", .{ if (i == 0) " Did you mean one of: " else ", ", n });
        if (near.len > 0) try out.append(a, '?');
    }

    fn fail(x: *CallRun, text: []const u8, prefix: bool) void {
        const message = if (prefix) std.fmt.allocPrint(x.call.arena, "Error: {s}", .{text}) catch text else x.call.arena.dupe(u8, text) catch text;
        x.finish(.{ .content = .{ .string = message }, .is_error = true });
    }

    fn finish(x: *CallRun, result: c.ToolResult) void {
        x.run.batch.results[x.index] = result;
        x.run.settled();
    }
};
