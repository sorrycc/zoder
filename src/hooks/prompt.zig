//! Runs a hook that asks a model: one request without tools, answered with
//! `{"ok": bool, "reason"?: string}`. Follows QC `core/hooks/hookRunner.ts`.
//! Main thread only.

const std = @import("std");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const c = @import("../runtime/contracts.zig");
const model = @import("../model/types.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;

/// Answers that are not a decision are asked for again.
const max_attempts = 5;
const first_wait_ms = 500;

const system_text =
    \\You are a hook evaluator. Analyze the following hook event and respond with a JSON object.
    \\The JSON must have an "ok" field (boolean). Set "ok" to true if the event should proceed, false if it should be blocked.
    \\Optionally include a "reason" field explaining your decision when ok is false.
    \\
    \\Return only a JSON object that conforms to this JSON Schema.
    \\Do not wrap the JSON in Markdown.
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "ok": {
    \\      "type": "boolean"
    \\    },
    \\    "reason": {
    \\      "type": "string"
    \\    }
    \\  },
    \\  "required": [
    \\    "ok"
    \\  ]
    \\}
;

pub const Options = struct {
    provider: c.Provider,
    prompt: types.Prompt,
    event: c.HookEvent,
    input: json.Value,
    session_id: []const u8,
    agent_id: ?[]const u8,
    main_key: []const u8,
    timeout_ms: u64,
    cancel: *const c.Cancel,
};

const Job = struct {
    rt: *c.Runtime,
    /// Workers allocate in it too.
    arena: std.heap.ArenaAllocator,
    o: Options,
    cont: types.EndedCont,
    /// Also set when the time is up.
    cancel: c.Cancel,
    timer: ?c.Runtime.TimerId = null,
    timed_out: bool = false,
    attempt: u32 = 0,
    selection: c.Selection = undefined,
    request: model.Request = undefined,

    fn select(j: *Job) Allocator.Error!void {
        const p = j.o.provider;
        try p.vtable.select(p.ptr, j.rt, j.arena.allocator(), .{
            .purpose = .hook_prompt,
            .session_id = j.o.session_id,
            .agent_id = j.o.agent_id,
            .turn_index = 0,
            .requested_key = j.o.prompt.model,
            .main_key = j.o.main_key,
        }, &j.cancel, .{ .ctx = j, .func = onSelect });
    }

    fn onSelect(ctx: *anyopaque, _: *c.Runtime, r: c.SelectResult) void {
        const j: *Job = @ptrCast(@alignCast(ctx));
        switch (r) {
            .ok => |s| {
                j.selection = s;
                j.ask() catch j.fail("Out of memory");
            },
            .fail => |f| j.fail(if (f.detail.len > 0) f.detail else @errorName(f.err)),
        }
    }

    fn ask(j: *Job) Allocator.Error!void {
        const a = j.arena.allocator();
        j.attempt += 1;
        const id = ids.newUuid(j.rt.io);
        const text = try std.fmt.allocPrint(a, "User-defined instruction:\n{s}\n\nHook event: {t}\nHook event data:\n{s}", .{
            j.o.prompt.prompt, j.o.event, try json.stringifyOpts(a, j.o.input, .{ .sort_keys = false, .pretty = true }),
        });
        j.request = .{
            .purpose = .hook_prompt,
            .session_id = j.o.session_id,
            .request_id = try a.dupe(u8, &id),
            .system = try a.dupe(c.Block, &.{.{ .text = .{ .text = system_text } }}),
            .messages = try a.dupe(c.Message, &.{.{ .role = .user, .blocks = try a.dupe(c.Block, &.{.{ .text = .{ .text = text } }}) }}),
            .tools = &.{},
            .cancel = &j.cancel,
            .selection = &j.selection,
            .arena = a,
        };
        const p = j.o.provider;
        try p.vtable.inference(p.ptr, j.rt, a, j.selection, &j.request, .{ .ctx = j, .func = onEvent });
    }

    fn onEvent(ctx: *anyopaque, _: *c.Runtime, e: model.Event) void {
        const j: *Job = @ptrCast(@alignCast(ctx));
        switch (e) {
            .message_complete => |r| j.answered(r) catch j.fail("Out of memory"),
            .failed => |f| j.fail(f.message),
            else => {},
        }
    }

    fn answered(j: *Job, r: model.Response) Allocator.Error!void {
        const a = j.arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        for (r.blocks) |b| if (b == .text) try text.appendSlice(a, b.text.text);
        if (try decision(a, text.items)) |d| {
            const effect: @import("output.zig").Effect = if (d.ok)
                // It may object to a permission, but not grant it.
                .{ .outcome = .{ .ran = true, .decision = if (j.o.event == .PermissionRequest) .none else .allow } }
            else
                types.blocking(if (d.reason.len > 0) d.reason else "Prompt hook rejected");
            return j.finish(&.{ .effect = effect });
        }
        if (j.attempt >= max_attempts or j.cancel.requested()) return j.fail("Prompt hook returned an invalid decision.");
        try j.rt.spawn(.{ .ctx = j, .func = again }, wait, .{ .io = j.rt.io, .cancel = &j.cancel, .ms = @as(u64, first_wait_ms) << @intCast(j.attempt - 1) });
    }

    const Wait = struct { io: std.Io, cancel: *const c.Cancel, ms: u64 };
    fn wait(_: Allocator, w: Wait) c.Runtime.Result {
        w.cancel.sleep(w.io, w.ms) catch {};
        return .{};
    }

    fn again(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const j: *Job = @ptrCast(@alignCast(ctx.?));
        if (j.cancel.requested()) return j.fail("Hook cancelled");
        j.ask() catch j.fail("Out of memory");
    }

    fn timeUp(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const j: *Job = @ptrCast(@alignCast(ctx.?));
        j.timer = null;
        j.timed_out = true;
        j.cancel.set(); // the request ends and reports it
    }

    fn fail(j: *Job, why: []const u8) void {
        var buf: [64]u8 = undefined;
        const late = std.fmt.bufPrint(&buf, "Prompt hook timed out after {d}ms", .{j.o.timeout_ms}) catch why;
        j.finish(&.{ .failure = if (j.timed_out) late else why });
    }

    fn finish(j: *Job, ended: *const types.Ended) void {
        if (j.timer) |id| j.rt.cancelTimer(id);
        j.cont.func(j.cont.ctx, j.rt, ended);
        // The caller may still be inside the arena.
        j.rt.complete(.{ .ctx = j, .func = destroy }, .{});
    }

    fn destroy(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const j: *Job = @ptrCast(@alignCast(ctx.?));
        j.arena.deinit();
        rt.gpa.destroy(j);
    }
};

const Decision = struct { ok: bool, reason: []const u8 };

/// The first JSON object in `text` that is a decision.
fn decision(a: Allocator, text: []const u8) Allocator.Error!?Decision {
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, text, at, '{')) |i| : (at = i + 1) {
        const end = objectEnd(text[i..]) orelse return null;
        const v = json.parse(a, text[i..][0..end]) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else continue;
        const ok = json.get(v, "ok") orelse continue;
        const reason = json.get(v, "reason");
        if (ok != .bool or (reason != null and reason.? != .string)) continue;
        return .{ .ok = ok.bool, .reason = if (reason) |r| r.string else "" };
    }
    return null;
}

fn objectEnd(text: []const u8) ?usize {
    var depth: usize = 0;
    var quoted = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '\\' => if (quoted) {
            i += 1;
        },
        '"' => quoted = !quoted,
        '{' => if (!quoted) {
            depth += 1;
        },
        '}' => if (!quoted) {
            depth -= 1;
            if (depth == 0) return i + 1;
        },
        else => {},
    };
    return null;
}

/// `cont` runs exactly once, never from inside this call. What the options
/// point to is copied, except for the provider and `cancel`.
pub fn start(rt: *c.Runtime, o: Options, cont: types.EndedCont) Allocator.Error!void {
    const j = try rt.gpa.create(Job);
    errdefer rt.gpa.destroy(j);
    j.* = .{ .rt = rt, .arena = .init(rt.gpa), .o = o, .cont = cont, .cancel = .{ .parent = o.cancel } };
    errdefer j.arena.deinit();
    const a = j.arena.allocator();
    j.o.prompt = .{ .prompt = try a.dupe(u8, o.prompt.prompt), .model = if (o.prompt.model) |m| try a.dupe(u8, m) else null };
    j.o.input = try json.clone(a, o.input);
    j.o.session_id = try a.dupe(u8, o.session_id);
    j.o.agent_id = if (o.agent_id) |x| try a.dupe(u8, x) else null;
    j.o.main_key = try a.dupe(u8, o.main_key);
    j.timer = try rt.after(o.timeout_ms, .{ .ctx = j, .func = Job.timeUp });
    errdefer if (j.timer) |id| rt.cancelTimer(id);
    try j.select();
}

test "hooks prompt: decisions in text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try decision(a, "Sure:\n```json\n{\"ok\": true}\n```")).?.ok);
    try std.testing.expectEqualStrings("a } b", (try decision(a, "{x} {\"ok\":false,\"reason\":\"a } b\"}")).?.reason);
    for ([_][]const u8{ "", "yes", "{\"ok\":1}", "{\"ok\":true,\"reason\":1}", "{\"ok\":true" }) |t| try std.testing.expect(try decision(a, t) == null);
}
