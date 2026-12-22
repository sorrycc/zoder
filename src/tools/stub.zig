//! `StubEcho`, a tool for tests: returns its text after an optional delay.
//! Registered only when `QODERCLI_ZIG_TEST_TOOLS=1`.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Allocator = std.mem.Allocator;

const schema =
    \\{"type":"object","properties":{"text":{"type":"string"},"delay_ms":{"type":"integer","minimum":0},"fail":{"type":"boolean"}},"required":["text"]}
;
const max_delay_ms = 60_000;

/// The schema is allocated in `arena`, which must outlive the tool.
pub fn tool(arena: Allocator) Allocator.Error!c.Tool {
    return .{
        .ptr = @constCast(&vtable), // stateless
        .spec = .{
            .name = "StubEcho",
            .description = "Returns its input text. For tests only.",
            .input_schema = json.parseOrNull(arena, schema) orelse return error.OutOfMemory,
        },
        .vtable = &vtable,
    };
}

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .permission_target = permissionTarget,
    .run = run,
};

/// Calls that fail run alone, which lets tests cover both kinds.
fn traits(_: *anyopaque, call: *const c.ToolCall) c.Traits {
    return .{ .read_only = true, .concurrency_safe = !json.boolean(call.input, "fail") };
}

fn validate(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    const text = json.get(call.input, "text") orelse return "text is required";
    if (text != .string) return "text must be a string";
    const delay = json.int(call.input, "delay_ms");
    if (delay < 0 or delay > max_delay_ms) return "delay_ms is out of range";
    return null;
}

fn permissionTarget(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "StubEcho", .kind = .none, .default = .allow };
}

const Job = struct { call: *c.ToolCall, cont: c.ToolCont };

fn run(_: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const rt = call.scope.rt;
    const job = call.arena.create(Job) catch @panic("out of memory"); // a lost result would hang the batch
    job.* = .{ .call = call, .cont = cont };
    rt.spawn(.{ .ctx = job, .func = finished }, work, job) catch @panic("out of memory");
}

fn work(_: Allocator, job: *Job) c.Runtime.Result {
    const delay: u64 = @intCast(json.int(job.call.input, "delay_ms"));
    job.call.cancel.sleep(job.call.scope.rt.io, delay) catch return .{ .ok = false, .text = "canceled" };
    return .{ .ok = !json.boolean(job.call.input, "fail") };
}

fn finished(ctx: ?*anyopaque, rt: *c.Runtime, r: c.Runtime.Result) void {
    const job: *Job = @ptrCast(@alignCast(ctx.?));
    const text = json.str(job.call.input, "text");
    const result: c.ToolResult = .{ .content = .{ .string = if (r.text.len > 0) r.text else text }, .is_error = !r.ok };
    job.cont.func(job.cont.ctx, rt, &result);
}
