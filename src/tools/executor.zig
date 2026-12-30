//! Runs the tool calls of one assistant message. Every call, whatever its
//! source, takes the same path: view, validate, PreToolUse hook, preflight,
//! permission, run, PostToolUse hook, truncation. Nothing may go around it.
//!
//! Neighboring calls that are safe to run together do, up to a limit; any
//! other call runs alone. Results keep the order of the calls.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const Aggregator = @import("../model/Aggregator.zig");
const Engine = @import("../permission/Engine.zig");
const update_json = @import("../permission/update_json.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const schema = @import("schema.zig");
const model_errors = @import("model_errors.zig");
const spill = @import("spill.zig");
const text_file = @import("text_file.zig");
const hook_merge = @import("../hooks/merge.zig");
const hook_output = @import("../hooks/output.zig");
const Allocator = std.mem.Allocator;

pub const canceled_text = "[Request interrupted by user for tool use]";
const max_parallel = 10;
/// Of all results of one message.
const max_batch_chars = 200_000;

const no_surface_text = "Tool use was denied: this call requires approval, but this session has no approval surface (nobody can answer a permission prompt), so it was denied automatically. The action was NOT performed and nothing was changed; do not claim it succeeded. Do not retry this call: it, and any other action that requires approval, will be denied the same way for the rest of this session. Continue with the parts of the task that do not require approval.";
const repeated_text = "Repeated tool call requires confirmation, but no interactive prompt is available.";
pub const repeated_stop_text = "Repeated tool execution was stopped. Change your prompt and continue.";
const default_repeat_limit = 5;
const withdrawn_text = "Permission request was cancelled";
const unstable_text = "Permissions kept changing while this call was checked, so it was not run.";
/// Rules can change while an approved call is checked again.
const max_rechecks = 3;

pub const Executor = struct {
    registry: *c.Registry,
    hooks: c.Hooks,
    output: ?c.Output = null,
    /// Without an engine only read-only tools run.
    engine: ?*Engine = null,
    /// Looked up at every use, because the channel can close.
    asker: ?c.Asker = null,
    data: ?DataPaths = null,
    /// Identical calls in a row that end the Turn; 0 never does.
    repeat_limit: u32 = default_repeat_limit,
    /// Of the main agent. Hash of the last call and how often it came in a row.
    last_call: u64 = 0,
    repeats: u32 = 0,
    /// Calls whose question is open.
    asking: ?*CallRun = null,
    /// Emit `hook_event`, `display_reason`, and `approval` on permission/tool frames.
    include_hook_events: bool = false,

    /// The rules or the mode changed: open questions may have an answer now.
    pub fn reconsider(e: *Executor) void {
        var next = e.asking;
        while (next) |x| {
            next = x.next_asking;
            x.review();
        }
    }

    pub fn runner(e: *Executor) c.ToolRunner {
        return .{ .ptr = e, .runBatch = runBatch };
    }

    fn runBatch(ptr: *anyopaque, rt: *c.Runtime, batch: *c.Batch, done: c.BatchDone) void {
        const e: *Executor = @ptrCast(@alignCast(ptr));
        const run = batch.arena.create(BatchRun) catch @panic("out of memory"); // the Turn would wait forever
        run.* = .{ .e = e, .rt = rt, .batch = batch, .done = done, .calls = batch.arena.alloc(CallRun, batch.calls.len) catch @panic("out of memory") };
        for (run.calls, batch.calls, 0..) |*x, call, i| {
            // Tools replace fields; the stored message must not change with them.
            call.input = json.shallowCopy(call.arena, call.input) catch @panic("out of memory");
            x.* = .{ .run = run, .call = call, .index = i };
        }
        // Not synchronously: the caller may still be setting up.
        rt.complete(.{ .ctx = run, .func = BatchRun.begin }, .{});
    }
};

/// `QODER_REPEATED_TOOL_CALL_THRESHOLD`
pub fn repeatLimit(env: *const std.process.Environ.Map) u32 {
    const n = std.fmt.parseInt(u32, util.trimSpace(util.getenv(env, "QODER_REPEATED_TOOL_CALL_THRESHOLD")), 10) catch return default_repeat_limit;
    return if (n > 0) n else default_repeat_limit;
}

const BatchRun = struct {
    e: *Executor,
    rt: *c.Runtime,
    batch: *c.Batch,
    done: c.BatchDone,
    calls: []CallRun,
    next: usize = 0,
    active: usize = 0,
    /// A call ended the Turn; the rest do not run.
    stopped: bool = false,

    fn begin(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const run: *BatchRun = @ptrCast(@alignCast(ctx.?));
        run.advance();
    }

    /// Starts the next group once the previous one finished.
    fn advance(run: *BatchRun) void {
        if (run.active > 0) return;
        if (run.next == run.calls.len) return run.limitTotal();
        const first = run.next;
        run.next += 1;
        if (run.concurrent(first)) {
            var counted: usize = @intFromBool(!run.unlimited(first));
            while (run.next < run.calls.len and run.concurrent(run.next)) : (run.next += 1) if (!run.unlimited(run.next)) {
                if (counted == max_parallel) break;
                counted += 1;
            };
        }
        // Count the group before starting it: a call may finish at once.
        run.active = run.next - first;
        const end = run.next;
        for (run.calls[first..end]) |*x| x.start();
    }

    /// Results that are fine alone can be too much together.
    fn limitTotal(run: *BatchRun) void {
        var total: usize = 0;
        for (run.batch.results) |r| total += resultChars(r);
        if (total > max_batch_chars) if (run.rt.spawn(.{ .ctx = run, .func = totalLimited }, limitJob, run)) |_| return else |_| {};
        run.finishBatch();
    }

    fn isTextBlock(v: json.Value) bool {
        return std.mem.eql(u8, json.str(v, "type"), "text");
    }

    /// Character count of the model-visible text in a tool result, matching QC
    /// `stringifyToolResultContent(content).length` (UTF-16 code units; images
    /// and other non-text blocks contribute 0).
    fn resultChars(r: ?c.ToolResult) usize {
        const content = (r orelse return 0).content;
        return switch (content) {
            .string => |s| util.utf16Len(s),
            .array => |arr| blk: {
                var chars: usize = 0;
                var texts: usize = 0;
                for (arr.items) |part| {
                    if (!isTextBlock(part)) continue;
                    if (texts > 0) chars += 1;
                    texts += 1;
                    chars += util.utf16Len(json.str(part, "text"));
                }
                break :blk chars;
            },
            else => 0,
        };
    }

    fn isPersistedPreview(text: []const u8) bool {
        return std.mem.startsWith(u8, text, spill.persisted_start) or
            (std.mem.find(u8, text, "[OUTPUT TRUNCATED - MCP tool") != null and
                std.mem.find(u8, text, "Full output has been saved to: ") != null);
    }

    /// Already a preview: its file holds the full text and must stay.
    fn savedBefore(r: ?c.ToolResult) bool {
        const content = (r orelse return false).content;
        return switch (content) {
            .string => |s| isPersistedPreview(s),
            .array => |arr| blk: {
                var first_text: ?[]const u8 = null;
                for (arr.items) |part| {
                    if (!isTextBlock(part)) continue;
                    if (first_text != null) break :blk false;
                    first_text = json.str(part, "text");
                }
                const text = first_text orelse break :blk false;
                break :blk isPersistedPreview(text);
            },
            else => false,
        };
    }

    /// Joins text blocks of a tool result with `\n`, matching QC
    /// `stringifyToolResultContent`. Non-text blocks (such as images) are omitted.
    fn spillText(a: Allocator, content: json.Value) Allocator.Error![]const u8 {
        return switch (content) {
            .string => |s| s,
            .array => |arr| blk: {
                var out: std.ArrayList(u8) = .empty;
                var texts: usize = 0;
                for (arr.items) |part| {
                    if (!isTextBlock(part)) continue;
                    if (texts > 0) try out.append(a, '\n');
                    texts += 1;
                    try out.appendSlice(a, json.str(part, "text"));
                }
                break :blk out.items;
            },
            else => "",
        };
    }

    /// Replaces text parts of `content` with `short` while preserving images
    /// and extra fields on the first text block (such as `cache_control`),
    /// matching QC `replaceTextParts`.
    fn replaceContent(a: Allocator, content: json.Value, short: []const u8) Allocator.Error!json.Value {
        if (content != .array) return .{ .string = short };
        var list = json.emptyArray(a);
        var inserted = false;
        for (content.array.items) |part| {
            if (isTextBlock(part)) {
                if (!inserted) {
                    var copy = try json.shallowCopy(a, part);
                    try json.put(a, &copy, "text", .{ .string = short });
                    try json.push(&list, copy);
                    inserted = true;
                }
                continue;
            }
            try json.push(&list, part);
        }
        if (!inserted) try list.array.insert(0, try json.object(a, .{ .type = "text", .text = short }));
        return list;
    }

    /// Saves the largest results to files until the rest fits.
    fn limitJob(scratch: Allocator, run: *BatchRun) c.Runtime.Result {
        const data = run.e.data orelse return .{};
        const results = run.batch.results;
        const skipped = scratch.alloc(bool, results.len) catch return .{};
        @memset(skipped, false);
        var total: usize = 0;
        for (results) |r| total += resultChars(r);
        while (total > max_batch_chars) {
            var largest: ?usize = null;
            var largest_size: usize = 0;
            for (results, 0..) |r, i| {
                if (skipped[i] or savedBefore(r)) continue;
                const sz = resultChars(r);
                if (sz == 0) continue;
                if (largest == null or sz > largest_size or
                    (sz == largest_size and std.mem.order(u8, run.batch.calls[i].id, run.batch.calls[largest.?].id) == .lt))
                {
                    largest = i;
                    largest_size = sz;
                }
            }
            const at = largest orelse break;
            if (largest_size <= spill.preview_chars) break;
            const call = run.batch.calls[at];
            const original = spillText(scratch, results[at].?.content) catch {
                skipped[at] = true;
                continue;
            };
            const short = spill.replace(run.batch.arena, run.rt.io, data, call.scope.session_id, call.name, call.id, original) orelse {
                skipped[at] = true;
                continue;
            };
            const now = util.utf16Len(short);
            if (now >= largest_size) {
                skipped[at] = true;
                continue;
            }
            const updated = replaceContent(run.batch.arena, results[at].?.content, short) catch {
                skipped[at] = true;
                continue;
            };
            results[at].?.content = updated;
            total = total - largest_size + now;
        }
        return .{};
    }

    fn totalLimited(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const run: *BatchRun = @ptrCast(@alignCast(ctx.?));
        run.finishBatch();
    }

    /// Emits `permission_denied` frames in call order after the batch settles,
    /// matching QC `event-bus/conversation/tools-settled.ts`.
    fn finishBatch(run: *BatchRun) void {
        if (run.e.output) |out| {
            for (run.calls) |*x| {
                if (x.denial_frame) |frame| out.emit(out.ptr, x.call.scope, .{ .system = frame });
            }
        }
        run.done.func(run.done.ctx, run.rt, run.batch);
    }

    fn concurrent(run: *BatchRun, i: usize) bool {
        const x = &run.calls[i];
        x.tool = run.findTool(x.call.scope, x.call.name) orelse return true; // fails immediately
        if (x.problem() != null) return true; // so does this
        return x.tool.?.vtable.traits(x.tool.?.ptr, x.call).concurrency_safe;
    }

    /// After `concurrent`. QC has no limit at all; for agents that shows,
    /// because they take long.
    fn unlimited(run: *BatchRun, i: usize) bool {
        const x = &run.calls[i];
        const tool = x.tool orelse return false;
        return tool.vtable.traits(tool.ptr, x.call).unlimited;
    }

    fn findTool(run: *BatchRun, scope: *const c.Scope, name: []const u8) ?*const c.Tool {
        const canonical = c.Registry.canonicalName(name);
        if (!run.batch.view.contains(canonical)) return null;
        for (scope.extra_tools) |et| {
            if (std.mem.eql(u8, et.spec.name, canonical)) {
                const own = run.batch.arena.create(c.Tool) catch return null;
                own.* = et;
                return own;
            }
        }
        // A copy: MCP servers come and go while calls run.
        const found = run.e.registry.find(canonical) orelse return null;
        if (found.vtable.available) |avail| if (!avail(found.ptr)) return null;
        const own = run.batch.arena.create(c.Tool) catch return null;
        own.* = found.*;
        return own;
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
    tool: ?*const c.Tool = null,
    result: c.ToolResult = undefined,
    verdict: c.HookVerdict = .none,
    /// The question that hooks or the asker are answering.
    pending: c.Decision = undefined,
    /// A person or a hook approved; only deny rules can still stop the call.
    approved: bool = false,
    /// The approval came through the asker, which must still be there.
    by_asker: bool = false,
    /// Who answered PermissionRequest / ask prompt (for `approval` frame field).
    approval_source: enum { none, hook, host } = .none,
    /// Optional `approval` metadata to emit on the tool_result `user` frame.
    approval: ?json.Value = null,
    /// Deferred `system/permission_denied` frame emitted in call order when the batch settles.
    denial_frame: ?json.Value = null,
    /// The question is open; an answer after that is ignored.
    asked: bool = false,
    next_asking: ?*CallRun = null,
    reviewing: bool = false,
    review_again: bool = false,
    /// `Engine.changes` when the last check began.
    changes: u64 = 0,
    rechecks: u8 = 0,
    /// What hooks tell the model; follows the result.
    reminders: std.ArrayList([]const u8) = .empty,
    /// A hook answered `continue: false`.
    hook_stop: bool = false,
    /// Changes the mode after this call, not during it.
    late_updates: []const c.PermissionUpdate = &.{},
    /// It may run, but an earlier `ordered` call has not begun.
    waits: bool = false,
    /// The tool runs, or never will.
    begun: bool = false,
    /// A hook gave another result.
    replaced: bool = false,
    /// What a hook left of the file that the call wrote; null: nothing readable.
    file_now: ?c.FileState.State = null,

    fn start(x: *CallRun) void {
        const call = x.call;
        if (call.cancel.requested() or x.run.stopped) return x.fail(canceled_text);
        if (x.repeated()) return x.stopTurn();
        x.tool = x.run.findTool(call.scope, call.name) orelse return x.notFound();
        if (x.problem()) |p| return x.failProblem(p);
        const h = x.run.e.hooks;
        h.fire(h.ptr, call.scope, .PreToolUse, x.hookInput(.{}), .{ .ctx = x, .func = afterPreHook });
    }

    /// The part of a hook's input that describes the call.
    fn hookInput(x: *CallRun, more: anytype) json.Value {
        const a = x.call.arena;
        var v = json.object(a, .{ .tool_use_id = x.call.id, .tool_name = x.call.name, .tool_input = x.call.input }) catch return .null;
        if (x.tool.?.vtable.hook_context) |f| if (f(x.tool.?.ptr, x.call) catch null) |context| json.put(a, &v, "mcp_context", context) catch return v;
        const extra = json.object(a, more) catch return v;
        for (extra.object.keys(), extra.object.values()) |key, value| json.put(a, &v, key, value) catch return v;
        return v;
    }

    const Problem = union(enum) {
        prefixed: []const u8,
        raw: []const u8,
    };

    /// What is wrong with the input, ready to show.
    fn problem(x: *CallRun) ?Problem {
        const tool = x.tool.?;
        const call = x.call;
        if (Aggregator.toolInputProblem(call.input)) |p| return .{ .prefixed = p };
        if (tool.vtable.normalize) |f| f(tool.ptr, call);
        const active_schema = tool.validation_schema orelse tool.spec.input_schema;
        const schema_issue = schema.validateDetailed(call.arena, active_schema, &call.input) catch return .{ .prefixed = "Out of memory" };
        const text = (if (schema_issue) |se| (if (tool.vtable.steer) |sf| sf(tool.ptr, call) orelse se.message else se.message) else null) orelse
            tool.vtable.validate(tool.ptr, call) orelse {
            if (tool.vtable.refuse) |f| {
                if (f(tool.ptr, call)) |refusal| {
                    if (std.mem.startsWith(u8, refusal, "\x00")) return .{ .raw = refusal[1..] };
                    return .{ .prefixed = refusal };
                }
            }
            return null;
        };
        if (tool.align_model_validation_errors) {
            const detail: c.ValidationDetail = .{
                .message = text,
                .issue = schema_issue,
                .required = schema.requiredKeys(call.arena, active_schema) catch &.{},
            };
            const formatted = if (tool.vtable.format_validation_error) |fmt_fn|
                fmt_fn(tool.ptr, call, detail) catch null
            else
                model_errors.formatSchemaValidationError(call.arena, tool.spec.name, call.input, detail) catch null;
            if (formatted) |m| return .{ .raw = m };
        }
        // QC shows these tools under other names.
        const name = displayNameForValidation(tool);
        return .{ .prefixed = std.fmt.allocPrint(call.arena, "{s} tool parameter validation failed: {s}", .{ name, text }) catch text };
    }

    fn failProblem(x: *CallRun, p: Problem) void {
        switch (p) {
            .prefixed => |text| x.failError(text),
            .raw => |text| x.finish(.{
                .content = .{ .string = text },
                .is_error = true,
                .structured = softFailure(x.call.arena),
            }),
        }
    }

    fn displayNameForValidation(tool: *const c.Tool) []const u8 {
        const n = tool.spec.name;
        if (std.mem.eql(u8, n, "EnterWorktree")) return "Enter Worktree";
        if (std.mem.eql(u8, n, "ExitWorktree")) return "Exit Worktree";
        if (std.mem.eql(u8, n, "CreateGoal")) return "Create Goal";
        if (std.mem.eql(u8, n, "GetGoal")) return "Get Goal";
        if (std.mem.eql(u8, n, "UpdateGoal")) return "Update Goal";
        if (std.mem.eql(u8, n, "TaskStop")) return "Stop Task";
        if (std.mem.eql(u8, n, "TaskCreate")) return "Create Task";
        if (std.mem.eql(u8, n, "TaskGet")) return "Get Task";
        if (std.mem.eql(u8, n, "TaskUpdate")) return "Update Task";
        if (std.mem.eql(u8, n, "TaskList")) return "List Tasks";
        if (std.mem.eql(u8, n, "Skill")) return "Activate Skill";
        if (std.mem.startsWith(u8, n, "mcp_") or tool.vtable.hook_context != null) return tool.title orelse n;
        return n;
    }

    // ---- identical calls ----------------------------------------------------

    /// Whether the agent asked for the same call too often in a row.
    fn repeated(x: *CallRun) bool {
        const e = x.run.e;
        if (e.repeat_limit == 0 or x.call.scope.agent_id != null) return false;
        const key = json.hashValue(x.call.input, std.hash.Wyhash.hash(1, x.call.name)) | 1; // never 0
        const count = if (key == e.last_call) e.repeats + 1 else 1;
        if (count >= e.repeat_limit) return true;
        e.last_call = key;
        e.repeats = count;
        return false;
    }

    fn stopTurn(x: *CallRun) void {
        x.run.stopped = true;
        const e = x.run.e;
        const text = std.fmt.allocPrint(x.call.arena, "Repeated tool call detected: {s} was requested {d} recent times with identical input.", .{ x.call.name, e.repeat_limit }) catch repeated_text;
        e.last_call = 0;
        e.repeats = 0;
        x.denied(repeated_text, "repeatedToolCall", text, null, repeated_stop_text);
    }

    // ---- permission ---------------------------------------------------------

    fn afterPreHook(ctx: ?*anyopaque, _: *c.Runtime, o: *const c.HookOutcome) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx.?));
        if (x.call.cancel.requested()) return x.fail(canceled_text);
        x.hook_stop = o.stop;
        if (o.decision == .deny or o.stop) {
            const reason = (if (o.stop)
                std.fmt.allocPrint(x.call.arena, "Agent execution stopped by hook: {s}", .{if (o.stop_reason.len > 0) o.stop_reason else if (o.reason.len > 0) o.reason else "No reason provided"})
            else
                o.blockedBy(x.call.arena)) catch return x.fail("Out of memory");
            const e = x.run.e;
            const hook_event: ?[]const u8 = if (e.include_hook_events) "PreToolUse" else null;
            const display_reason: ?[]const u8 = if (e.include_hook_events and o.display_reason.len > 0)
                (x.call.arena.dupe(u8, o.display_reason) catch null)
            else
                null;
            return x.deniedWithHook(reason, null, reason, null, null, hook_event, display_reason);
        }
        x.remind(o) catch return x.fail("Out of memory");
        x.verdict = switch (o.decision) {
            .allow => .allow,
            .ask => .ask,
            else => .none,
        };
        if (o.updated_input) |v| {
            x.replaceInput(v) catch return x.fail("Out of memory");
            x.call.input_modified_by_hook = true;
            if (x.problem()) |p| return x.failProblem(p);
        }
        if (x.tool.?.vtable.available) |avail| if (!avail(x.tool.?.ptr)) return x.notFound();
        x.preflight();
    }

    fn replaceInput(x: *CallRun, v: json.Value) Allocator.Error!void {
        x.call.input = try json.clone(x.call.arena, v);
    }

    fn preflight(x: *CallRun) void {
        const f = x.tool.?.vtable.preflight orelse return x.authorize();
        f(x.tool.?.ptr, x.call, .{ .ctx = x, .func = afterPreflight });
    }

    fn afterPreflight(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx));
        if (r) |result| return x.finish(result.*);
        x.authorize();
    }

    fn authorize(x: *CallRun) void {
        const call = x.call;
        const tool = x.tool.?;
        if (call.cancel.requested()) return x.fail(canceled_text);
        if (tool.vtable.available) |avail| if (!avail(tool.ptr)) return x.notFound();
        const engine = x.run.e.engine orelse {
            if (tool.vtable.traits(tool.ptr, call).read_only) return x.execute();
            return x.denied(no_surface_text, "other", no_surface_text, null, null);
        };
        const target = tool.vtable.permission_target(tool.ptr, call);
        x.changes = engine.changes;
        if (x.approved) return engine.recheck(call, target, .{ .ctx = x, .func = afterRecheck });
        engine.check(call, target, x.verdict, x.run.batch.overlay, .{ .ctx = x, .func = afterCheck });
    }

    fn afterCheck(ctx: *anyopaque, _: *c.Runtime, d: *const c.Decision) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx));
        if (x.call.cancel.requested()) return x.fail(canceled_text);
        switch (d.*) {
            .allow => x.execute(),
            .deny => |r| x.denyFor(r),
            .ask => |q| {
                // The decision lives only during this call.
                x.pending = .{ .ask = q };
                x.pending.ask.reason.message = x.call.arena.dupe(u8, q.reason.message) catch return x.fail("Out of memory");
                x.pending.ask.blocked_path = if (q.blocked_path) |p| x.call.arena.dupe(u8, p) catch return x.fail("Out of memory") else null;
                x.pending.ask.suggestions = c.PermissionUpdate.cloneAll(x.call.arena, q.suggestions) catch return x.fail("Out of memory");
                const h = x.run.e.hooks;
                const a = x.call.arena;
                const input = json.object(a, .{
                    .tool_name = x.call.name,
                    .tool_input = x.call.input,
                    .permission_suggestions = @as(?json.Value, if (x.pending.ask.suggestions.len > 0) update_json.encodeAs(a, x.pending.ask.suggestions, false) catch null else null),
                }) catch return x.fail("Out of memory");
                h.fire(h.ptr, x.call.scope, .PermissionRequest, input, .{ .ctx = x, .func = afterRequestHook });
            },
        }
    }

    fn afterRequestHook(ctx: ?*anyopaque, _: *c.Runtime, o: *const c.HookOutcome) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx.?));
        if (x.call.cancel.requested()) return x.fail(canceled_text);
        switch (o.decision) {
            .allow => {
                x.approval_source = .hook;
                x.applyUpdates(o.permission.updates) catch return x.fail("Out of memory");
                return x.approve(o.updated_input, true);
            },
            .deny => {
                const reason = x.call.arena.dupe(u8, o.reason) catch return x.fail("Out of memory");
                if (x.run.e.include_hook_events) {
                    const dr: ?[]const u8 = if (!o.suppress_output)
                        (hook_output.formatDecisionReason(x.call.arena, reason) catch null)
                    else
                        null;
                    x.approval = json.object(x.call.arena, .{
                        .decision = "deny",
                        .source = "hook",
                        .display_reason = dr,
                    }) catch null;
                }
                if (o.permission.interrupt) x.interrupt(reason);
                return x.denied(reason, "hook", reason, "permission-rule", null);
            },
            .none, .ask => {},
        }
        const asker = x.run.e.asker orelse return x.denied(no_surface_text, x.pending.ask.reason.wireName(), no_surface_text, null, null);
        const e = x.run.e;
        x.notify();
        x.asked = true;
        x.next_asking = e.asking;
        e.asking = x;
        asker.ask(asker.ptr, x.call, &x.pending, .{ .ctx = x, .func = afterAnswer });
    }

    /// Tells hooks that somebody is asked. Nobody waits for them.
    fn notify(x: *CallRun) void {
        const h = x.run.e.hooks;
        const a = x.call.arena;
        const input = json.object(a, .{
            .notification_type = "permission_prompt",
            .message = std.fmt.allocPrint(a, "Agent needs your permission to use {s}", .{x.call.name}) catch return,
            .details = .{ .tool_name = x.call.name, .tool_input = x.call.input },
            .title = "Permission needed",
        }) catch return;
        h.fire(h.ptr, x.call.scope, .Notification, input, .{ .ctx = null, .func = struct {
            fn on(_: ?*anyopaque, _: *c.Runtime, _: *const c.HookOutcome) void {}
        }.on });
    }

    /// Stops the agent that made the call.
    fn interrupt(x: *CallRun, why: []const u8) void {
        const scope = x.call.scope;
        scope.cancel.set();
        if (scope.agent_id != null and scope.refusal == null and why.len > 0) scope.refusal = scope.arena.allocator().dupe(u8, why) catch null;
        if (x.run.e.asker) |asker| asker.withdrawScope(asker.ptr, scope);
    }

    fn applyUpdates(x: *CallRun, list: []const c.PermissionUpdate) Allocator.Error!void {
        const updates = try c.PermissionUpdate.cloneAll(x.call.arena, list);
        const engine = x.run.e.engine orelse return;
        const before = engine.changes;
        if (updates.len > 0) x.late_updates = engine.applyNow(x.call.arena, updates);
        if (engine.changes != before) x.run.e.reconsider();
    }

    /// Closes the question; whatever is still said about it does not count.
    fn settleQuestion(x: *CallRun) void {
        x.asked = false;
        var at = &x.run.e.asking;
        while (at.*) |y| : (at = &y.next_asking) if (y == x) {
            at.* = x.next_asking;
            return;
        };
    }

    /// Decides again while the question is open. Counts as a running call, so
    /// that the batch waits for the check even when the answer comes first.
    fn review(x: *CallRun) void {
        if (x.reviewing) {
            x.review_again = true;
            return;
        }
        const engine = x.run.e.engine orelse return;
        const tool = x.tool.?;
        x.reviewing = true;
        x.review_again = false;
        x.run.active += 1;
        engine.check(x.call, tool.vtable.permission_target(tool.ptr, x.call), x.verdict, x.run.batch.overlay, .{ .ctx = x, .func = afterReview });
    }

    fn afterReview(ctx: *anyopaque, _: *c.Runtime, d: *const c.Decision) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx));
        const run = x.run;
        x.reviewing = false;
        if (x.asked) {
            if (x.review_again) x.review() else if (d.* != .ask) {
                x.settleQuestion();
                if (run.e.asker) |asker| asker.withdraw(asker.ptr, x.call.scope, x.call.id);
                if (x.call.cancel.requested()) x.fail(canceled_text) else switch (d.*) {
                    .allow => x.execute(),
                    .deny => |r| x.denyFor(r),
                    .ask => unreachable, // excluded above
                }
            }
        }
        run.settled();
    }

    fn afterAnswer(ctx: *anyopaque, _: *c.Runtime, o: *const c.AskOutcome) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx));
        if (!x.asked) return; // decided by a rule in the meantime
        x.settleQuestion();
        if (x.call.cancel.requested()) return x.fail(canceled_text);
        switch (o.*) {
            .withdrawn => x.failError(withdrawn_text),
            .deny => |d| {
                const message = x.call.arena.dupe(u8, d.message) catch return x.fail("Out of memory");
                if (x.run.e.include_hook_events) {
                    x.approval = json.object(x.call.arena, .{
                        .decision = "deny",
                        .source = "host",
                    }) catch null;
                }
                if (d.interrupt) x.interrupt(message);
                x.denied(message, x.pending.ask.reason.wireName(), message, "user-rejected", null);
            },
            .allow => |a| {
                x.approval_source = .host;
                x.applyUpdates(a.updates) catch return x.fail("Out of memory");
                x.by_asker = true;
                x.approve(a.updated_input, false);
            },
        }
    }

    /// Checks again what must hold even for an approved call.
    fn approve(x: *CallRun, updated: ?json.Value, by_hook: bool) void {
        x.approved = true;
        if (!by_hook) x.call.approved_by_host = true;
        const v = updated orelse return x.authorize();
        x.replaceInput(v) catch return x.fail("Out of memory");
        x.call.input_modified_by_permission = true;
        if (by_hook) x.call.input_modified_by_hook = true;
        if (x.problem()) |p| return x.failProblem(p);
        if (x.tool.?.vtable.available) |avail| if (!avail(x.tool.?.ptr)) return x.notFound();
        x.preflight();
    }

    fn afterRecheck(ctx: *anyopaque, _: *c.Runtime, d: *const c.Decision) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx));
        if (x.call.cancel.requested()) return x.fail(canceled_text);
        // Without the channel nobody stands behind the approval any more.
        if (x.by_asker and x.run.e.asker == null) return x.failError(withdrawn_text);
        if (d.* == .deny) {
            if (x.run.e.include_hook_events and x.approval_source != .none) {
                const dr = hook_output.formatDecisionReason(x.call.arena, d.deny.message) catch null;
                x.approval = json.object(x.call.arena, .{
                    .decision = "deny",
                    .source = "recheck",
                    .approved_by = @as([]const u8, if (x.approval_source == .hook) "hook" else "host"),
                    .display_reason = dr,
                }) catch null;
            }
            return x.denyFor(d.deny);
        }
        if (x.run.e.engine) |engine| if (engine.changes != x.changes) {
            x.rechecks += 1;
            if (x.rechecks >= max_rechecks) return x.denied(unstable_text, "other", unstable_text, null, null);
            return x.authorize();
        };
        if (x.run.e.include_hook_events and x.approval_source != .none) {
            x.approval = json.object(x.call.arena, .{
                .decision = "allow",
                .source = @as([]const u8, if (x.approval_source == .hook) "hook" else "host"),
            }) catch null;
        }
        x.execute();
    }

    fn denyFor(x: *CallRun, r: c.Reason) void {
        const message = x.call.arena.dupe(u8, r.message) catch return x.fail("Out of memory");
        x.denied(message, r.wireName(), message, "permission-rule", null);
    }

    /// Reports a refused call to the model, the frame stream and `result`.
    /// Without a type, the message is all there is to say.
    fn denied(x: *CallRun, message: []const u8, reason_type: ?[]const u8, why: []const u8, kind: ?[]const u8, stop: ?[]const u8) void {
        x.deniedWithHook(message, reason_type, why, kind, stop, null, null);
    }

    fn deniedWithHook(x: *CallRun, message: []const u8, reason_type: ?[]const u8, why: []const u8, kind: ?[]const u8, stop: ?[]const u8, hook_event: ?[]const u8, display_reason: ?[]const u8) void {
        const a = x.call.arena;
        const e = x.run.e;
        const reason: ?[]const u8 = if (reason_type != null) why else null;
        const denial = json.object(a, .{
            .tool_name = x.call.name,
            .tool_use_id = x.call.id,
            .tool_input = x.call.input,
            .message = message,
            .decision_reason_type = reason_type,
            .decision_reason = reason,
            .tool_denial_kind = kind,
        }) catch return x.fail(message);
        // As in QC, only the agent itself hears about its calls; emit in call order when the batch settles.
        if (x.call.scope.agent_id == null and e.output != null) if (json.object(a, .{
            .type = "system",
            .subtype = "permission_denied",
            .tool_name = x.call.name,
            .tool_use_id = x.call.id,
            .message = message,
            .decision_reason_type = reason_type,
            .decision_reason = reason,
            .tool_denial_kind = kind,
            .hook_event = hook_event,
            .display_reason = display_reason,
        })) |frame| {
            x.denial_frame = frame;
        } else |_| {};
        x.finish(.{
            .content = .{ .string = std.fmt.allocPrint(a, "Error: {s}", .{message}) catch message },
            .is_error = true,
            .structured = softFailure(a),
            .denial = denial,
            .stop = stop,
        });
    }

    // ---- run ----------------------------------------------------------------

    fn execute(x: *CallRun) void {
        if (x.call.cancel.requested()) return x.fail(canceled_text);
        if (x.tool.?.vtable.available) |avail| if (!avail(x.tool.?.ptr)) return x.notFound();
        if (x.ordered() and x.follows()) {
            x.waits = true;
            return;
        }
        x.begun = true;
        x.tool.?.vtable.run(x.tool.?.ptr, x.call, .{ .ctx = x, .func = afterRun });
        // One that waits still counts as active, so the batch has not ended.
        if (x.ordered()) x.wakeNext();
    }

    fn ordered(x: *const CallRun) bool {
        const tool = x.tool orelse return false;
        return tool.vtable.traits(tool.ptr, x.call).ordered;
    }

    /// Whether an earlier call has to begin first.
    fn follows(x: *const CallRun) bool {
        for (x.run.calls[0..x.index]) |*y| if (!y.begun and y.ordered()) return true;
        return false;
    }

    fn wakeNext(x: *CallRun) void {
        for (x.run.calls[x.index + 1 ..]) |*y| if (!y.begun and y.ordered()) {
            if (!y.waits or y.follows()) return;
            y.waits = false;
            return y.execute();
        };
    }

    fn afterRun(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx));
        const result = r orelse return x.failError("Tool returned no result");
        x.keep(result) catch return x.failError("Out of memory");
        // What a finished call did stays in the history, but starts nothing new.
        if (x.call.cancel.requested()) return if (x.result.is_error) x.fail(canceled_text) else x.shorten();
        const h = x.run.e.hooks;
        const event: c.HookEvent = if (x.result.is_error) .PostToolUseFailure else .PostToolUse;
        const kind = json.str(x.result.structured orelse .null, "errorType");
        const raw_err_full = x.result.error_message orelse blk: {
            const text = if (x.result.is_error) types.resultText(x.call.arena, x.result.content, "\n") catch "" else "";
            break :blk if (std.mem.startsWith(u8, text, "Error: ")) text["Error: ".len..] else text;
        };
        const raw_err = if (x.result.is_error) (hook_merge.truncateFailureInput(x.call.arena, raw_err_full) catch raw_err_full) else raw_err_full;
        const payload = if (x.result.is_error)
            x.hookInput(.{
                .@"error" = raw_err,
                .error_type = @as(?[]const u8, if (kind.len > 0) kind else null),
            })
        else
            x.hookInput(.{ .tool_response = x.result.structured orelse x.result.content });
        h.fire(h.ptr, x.call.scope, event, payload, .{ .ctx = x, .func = afterPostHook });
    }

    /// The tool's own result is gone when its continuation returns.
    fn keep(x: *CallRun, r: *const c.ToolResult) Allocator.Error!void {
        const a = x.call.arena;
        x.result = r.*;
        x.result.content = try json.clone(a, r.content);
        if (r.error_message) |m| x.result.error_message = try a.dupe(u8, m);
        if (r.structured) |v| x.result.structured = try json.clone(a, v);
        if (r.followup.len > 0) {
            const messages = try a.alloc(types.Message, r.followup.len);
            for (messages, r.followup) |*m, f| m.* = try f.clone(a);
            x.result.followup = messages;
        }
        if (r.query_overlay) |o| x.result.query_overlay = try o.clone(a);
        if (x.result.is_error and x.result.structured == null) x.result.structured = softFailure(a);
    }

    /// The tool has run, so even a hook that blocks can only tell the model.
    fn afterPostHook(ctx: ?*anyopaque, _: *c.Runtime, o: *const c.HookOutcome) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx.?));
        x.remind(o) catch {};
        if (o.stop) {
            x.hook_stop = true;
            // For the next Turn, which would not know why this one ended.
            x.feedback("stopped continuation", if (o.stop_reason.len > 0) o.stop_reason else o.reason) catch {};
        }
        if (o.decision == .deny) x.blocked(o) catch {};
        const replacement = o.updated_output orelse if (x.tool.?.vtable.hook_context != null) o.updated_mcp_output else null;
        if (replacement) |v| if (!x.result.is_error) x.replaceOutput(v) catch {};
        if (o.ran and !x.result.is_error and x.written() != null)
            if (x.run.rt.spawn(.{ .ctx = x, .func = lookedAgain }, lookAgain, x)) |_| return else |_| {};
        x.conclude();
    }

    fn conclude(x: *CallRun) void {
        if (x.call.input_modified_by_hook) x.addNotice("[System] Tool input parameters were modified by a hook before execution.") catch {};
        x.shorten();
    }

    /// Puts `text` behind what the tool said, in front of its pictures. As in
    /// QC, the answer of an MCP server is a block of its own.
    fn addNotice(x: *CallRun, text: []const u8) Allocator.Error!void {
        const a = x.call.arena;
        const content = &x.result.content;
        if (content.* == .string) {
            const old = content.string;
            content.* = .{ .string = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ old, if (old.len == 0) "" else if (x.tool.?.vtable.hook_context != null and !x.replaced) "\n\n\n" else "\n\n", text }) };
        } else if (content.* == .array) {
            var list = json.emptyArray(a);
            const last = for (0..content.array.items.len) |i| {
                const at = content.array.items.len - 1 - i;
                if (std.mem.eql(u8, json.str(content.array.items[at], "type"), "text")) break at;
            } else null;
            if (last == null) try json.push(&list, try json.object(a, .{ .type = "text", .text = try std.mem.concat(a, u8, &.{ "\n\n", text }) }));
            for (content.array.items, 0..) |b, i| try json.push(&list, if (last == i)
                try json.object(a, .{ .type = "text", .text = try std.fmt.allocPrint(a, "{s}\n\n\n{s}", .{ json.str(b, "text"), text }) })
            else
                b);
            content.* = list;
        }
    }

    // ---- files that hooks change --------------------------------------------

    /// The path written by an Edit, Write, or NotebookEdit call.
    fn writtenPath(x: *CallRun) ?[]const u8 {
        const name = x.tool.?.spec.name;
        if (std.mem.eql(u8, name, "Edit") or std.mem.eql(u8, name, "Write")) return json.str(x.call.input, "file_path");
        if (std.mem.eql(u8, name, "NotebookEdit")) return json.str(x.call.input, "notebook_path");
        return null;
    }

    /// The state of the file that an Edit, Write, or NotebookEdit call has just written.
    fn written(x: *CallRun) ?c.FileState.State {
        const path = x.writtenPath() orelse return null;
        return x.call.scope.read_state.get(path);
    }

    /// Formatters run as PostToolUse hooks. Without another look the agent
    /// would be told that it knows the file, and its next Write be refused.
    fn lookAgain(_: Allocator, x: *CallRun) c.Runtime.Result {
        const path = x.writtenPath() orelse return .{};
        const t = text_file.read(x.call.arena, x.call.scope.rt.io, path) catch return .{};
        if (t.not_text == null) x.file_now = .{ .hash = text_file.hash(t.content), .mtime_ms = t.mtime_ms, .full = true };
        return .{};
    }

    fn lookedAgain(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx.?));
        x.refreshFile() catch {};
        x.conclude();
    }

    fn refreshFile(x: *CallRun) Allocator.Error!void {
        const known = &x.call.scope.read_state;
        const file = x.writtenPath() orelse return;
        const old = x.written() orelse return;
        const now = x.file_now orelse {
            known.remove(file);
            return x.dropHint();
        };
        var state = old;
        state.mtime_ms = now.mtime_ms;
        const changed = !std.mem.eql(u8, &old.hash, &now.hash);
        if (changed) {
            state = now;
            state.not_in_context = true;
        }
        known.put(file, state) catch known.remove(file);
        if (!changed) return;
        x.dropHint();
        if (x.result.content != .string) return;
        x.result.content = .{ .string = try std.fmt.allocPrint(x.call.arena, "{s}\nA PostToolUse hook changed the file after your edit. The current file baseline was refreshed; read it before relying on surrounding contents.", .{x.result.content.string}) };
    }

    fn dropHint(x: *CallRun) void {
        if (x.result.content != .string) return;
        const text = x.result.content.string;
        if (std.mem.endsWith(u8, text, text_file.current_hint)) x.result.content = .{ .string = text[0 .. text.len - text_file.current_hint.len] };
    }

    fn blocked(x: *CallRun, o: *const c.HookOutcome) Allocator.Error!void {
        const text = try o.blockedBy(x.call.arena);
        if (o.hook_command.len == 0) return x.feedback("blocking error", text);
        const what = try std.fmt.allocPrint(x.call.arena, "blocking error from command: \"{s}\"", .{o.hook_command});
        try x.feedback(what, text);
    }

    /// The model sees `v` instead of what the tool said.
    fn replaceOutput(x: *CallRun, v: json.Value) Allocator.Error!void {
        const a = x.call.arena;
        const own = try json.clone(a, v);
        const blocks = own == .array and for (own.array.items) |b| {
            if (json.str(b, "type").len == 0) break false;
        } else own == .array;
        x.result.content = if (own == .string or blocks) own else .{ .string = try json.stringifyOpts(a, own, .{ .sort_keys = false }) };
        x.result.structured = own;
        x.replaced = true;
        // The agent has not seen the file after all.
        const file = json.str(x.call.input, "file_path");
        if (std.mem.eql(u8, x.tool.?.spec.name, "Read")) if (x.call.scope.read_state.get(file)) |s| {
            var state = s;
            state.not_in_context = true;
            try x.call.scope.read_state.put(file, state);
        };
    }

    fn feedback(x: *CallRun, what: []const u8, reason: []const u8) Allocator.Error!void {
        const a = x.call.arena;
        const event = if (x.result.is_error) "PostToolUseFailure" else "PostToolUse";
        try x.reminders.append(a, try std.fmt.allocPrint(a, "<system-reminder>\n{s}:{s} hook {s}: {s}\n</system-reminder>\n", .{ event, x.call.name, what, reason }));
    }

    /// The outcome is gone when the continuation returns.
    fn remind(x: *CallRun, o: *const c.HookOutcome) Allocator.Error!void {
        const a = x.call.arena;
        for (o.reminders) |r| try x.reminders.append(a, try a.dupe(u8, r));
    }

    /// `old` and what the hooks said.
    fn withReminders(x: *CallRun, old: []const types.Message) Allocator.Error![]const types.Message {
        const a = x.call.arena;
        const out = try a.alloc(types.Message, old.len + x.reminders.items.len);
        @memcpy(out[0..old.len], old);
        for (out[old.len..], x.reminders.items) |*m, text| {
            const blocks = try a.alloc(types.Block, 1);
            blocks[0] = .{ .text = .{ .text = text } };
            m.* = .{ .role = .user, .blocks = blocks };
        }
        return out;
    }

    fn shorten(x: *CallRun) void {
        const r = &x.result;
        if (r.is_error or r.content != .string) return x.finish(r.*);
        const text = r.content.string;
        if (text.len == 0) {
            r.content = .{ .string = std.fmt.allocPrint(x.call.arena, "({s} completed with no output)", .{x.tool.?.spec.name}) catch "(no output)" };
            return x.finish(r.*);
        }
        const limit = x.tool.?.max_result_chars;
        if (text.len <= limit or util.utf16Len(text) <= limit) return x.finish(r.*);
        x.run.rt.spawn(.{ .ctx = x, .func = afterSpill }, spillJob, x) catch return x.finish(r.*);
    }

    fn spillJob(_: Allocator, x: *CallRun) c.Runtime.Result {
        const text = x.result.content.string;
        const limit = x.tool.?.max_result_chars;
        const scope = x.call.scope;
        const short = spill.shorten(x.call.arena, scope.rt.io, x.run.e.data, scope.session_id, x.call.name, x.call.id, text, limit) catch
            util.truncateUtf16(text, limit);
        return .{ .text = short };
    }

    fn afterSpill(ctx: ?*anyopaque, _: *c.Runtime, r: c.Runtime.Result) void {
        const x: *CallRun = @ptrCast(@alignCast(ctx.?));
        x.result.content = .{ .string = r.text };
        x.finish(x.result);
    }

    // ---- results ------------------------------------------------------------

    fn notFound(x: *CallRun) void {
        const a = x.call.arena;
        x.approval = null;
        var names: [3][]const u8 = undefined;
        const near = x.run.e.registry.suggestWithExtra(x.run.batch.view, x.call.scope.extra_tools, x.call.name, &names);
        var out: std.ArrayList(u8) = .empty;
        write(a, &out, x.call.name, near) catch return x.fail("Error: Tool not found.");
        x.finish(.{ .content = .{ .string = out.items }, .is_error = true, .structured = softFailure(a) });
    }

    fn write(a: Allocator, out: *std.ArrayList(u8), name: []const u8, near: []const []const u8) Allocator.Error!void {
        try out.print(a, "Error: Tool \"{s}\" not found.", .{name});
        for (near, 0..) |n, i| try out.print(a, "{s}\"{s}\"", .{ if (i > 0) ", " else if (near.len > 1) " Did you mean one of: " else " Did you mean ", n });
        if (near.len > 0) try out.append(a, '?');
    }

    fn fail(x: *CallRun, text: []const u8) void {
        x.finish(.{ .content = .{ .string = text }, .is_error = true });
    }

    fn failError(x: *CallRun, text: []const u8) void {
        const a = x.call.arena;
        x.finish(.{
            .content = .{ .string = std.fmt.allocPrint(a, "Error: {s}", .{text}) catch text },
            .is_error = true,
            .structured = softFailure(a),
        });
    }

    fn finish(x: *CallRun, result: c.ToolResult) void {
        // A mode change belongs to a call that went through.
        if (x.late_updates.len > 0 and !x.call.cancel.requested()) if (x.run.e.engine) |engine| {
            engine.applyUpdates(x.late_updates) catch {};
            x.run.e.reconsider();
        };
        var final = result;
        final.hook_stop = x.hook_stop;
        if (final.ends_turn) x.run.stopped = true;
        if (x.approval) |ap| final.approval = ap;
        if (x.reminders.items.len > 0 and !x.call.cancel.requested()) final.followup = x.withReminders(result.followup) catch result.followup;
        x.run.batch.results[x.index] = final;
        if (!x.begun) {
            x.begun = true;
            if (x.ordered()) x.wakeNext();
        }
        x.run.settled();
    }
};

/// `tool_use_result` of a failure the model can work around.
fn softFailure(a: Allocator) ?json.Value {
    return json.object(a, .{ .isHardFailure = false }) catch null;
}

// ---- tests ------------------------------------------------------------------

const BatchTestHarness = struct {
    const MockTool = struct {
        results: []const c.ToolResult,
        fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
            return .{ .read_only = true, .concurrency_safe = true };
        }
        fn validate(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
            return null;
        }
        fn target(_: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
            return .{ .tool = call.name, .kind = .none, .default = .allow, .read_only = true };
        }
        fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const idx: usize = @intCast(json.intOr(call.input, "idx", 0));
            const r = self.results[idx];
            cont.func(cont.ctx, call.scope.rt, &r);
        }
    };

    fn noopHooks() c.Hooks {
        const State = struct {
            var dummy: u8 = 0;
        };
        return .{
            .ptr = &State.dummy,
            .fire = struct {
                fn f(_: *anyopaque, _: *c.Scope, _: c.HookEvent, _: json.Value, cont: c.HookCont) void {
                    const empty: c.HookOutcome = .{};
                    cont.func(cont.ctx, undefined, &empty);
                }
            }.f,
        };
    }

    fn runBatch(
        a: Allocator,
        rt: *c.Runtime,
        data: DataPaths,
        call_ids: []const []const u8,
        tool_results: []const c.ToolResult,
    ) ![]?c.ToolResult {
        var reg: c.Registry = .init(std.testing.allocator);
        defer reg.deinit();
        var mock: MockTool = .{ .results = tool_results };
        const vtable: c.Tool.VTable = .{
            .traits = MockTool.traits,
            .validate = MockTool.validate,
            .permission_target = MockTool.target,
            .run = MockTool.run,
        };
        try reg.setOwned(.builtin, &.{.{
            .ptr = &mock,
            .vtable = &vtable,
            .spec = .{
                .name = "MockMulti",
                .description = "test",
                .input_schema = try json.parse(a, "{\"type\":\"object\",\"properties\":{\"idx\":{\"type\":\"integer\"}}}"),
            },
            .max_result_chars = std.math.maxInt(u32),
        }});
        const view = try c.ToolView.mainView(a, &reg, .{});
        const scope = try @import("../runtime/Scope.zig").create(rt, .{
            .session_id = "s-budget",
            .model_key = "m",
            .cwd = "/",
            .tools = view,
            .workspace = .{ .root = "/", .project_root = "/", .write_roots = &.{"/"}, .read_roots = &.{"/"} },
        });
        defer scope.release();

        var exec: Executor = .{ .registry = &reg, .hooks = noopHooks(), .data = data };
        const runner = exec.runner();
        const calls = try a.alloc(*c.ToolCall, call_ids.len);
        for (calls, call_ids, 0..) |*slot, id, i| {
            const call = try a.create(c.ToolCall);
            call.* = .{
                .id = id,
                .name = "MockMulti",
                .input = try json.object(a, .{ .idx = @as(i64, @intCast(i)) }),
                .arena = a,
                .scope = scope,
                .cancel = &scope.cancel,
                .message_uuid = @splat('0'),
            };
            slot.* = call;
        }
        const results = try a.alloc(?c.ToolResult, call_ids.len);
        @memset(results, null);
        var batch: c.Batch = .{ .calls = calls, .results = results, .view = view, .arena = a };
        var done = false;
        runner.runBatch(runner.ptr, rt, &batch, .{
            .ctx = &done,
            .func = struct {
                fn f(ctx: *anyopaque, _: *c.Runtime, _: *c.Batch) void {
                    @as(*bool, @ptrCast(@alignCast(ctx))).* = true;
                }
            }.f,
        });
        rt.pumpUntil(&done);
        return results;
    }

    fn makeImageBlock(a: Allocator, b64: []const u8) !json.Value {
        return json.object(a, .{
            .type = "image",
            .source = .{ .type = "base64", .media_type = "image/png", .data = b64 },
        });
    }

    fn makeTextBlock(a: Allocator, text: []const u8) !json.Value {
        return json.object(a, .{ .type = "text", .text = text });
    }
};

test "executor batch budget: multimodal arrays are counted, spilled, and preserve images" {
    const testing = std.testing;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };

    const base_text = @import("../test_util.zig").repeat("0123456789", 4500); // 45,000 chars
    const img = try BatchTestHarness.makeImageBlock(a, "img-data-keep");
    var ids: [5][]const u8 = undefined;
    var inputs: [5]c.ToolResult = undefined;
    for (0..5) |i| {
        ids[i] = try std.fmt.allocPrint(a, "c{d}", .{i});
        var arr = json.emptyArray(a);
        try json.push(&arr, try BatchTestHarness.makeTextBlock(a, base_text[i * 10 ..]));
        try json.push(&arr, img);
        inputs[i] = .{ .content = arr };
    }

    const got = try BatchTestHarness.runBatch(a, t.rt, data, &ids, &inputs);
    // Call 0 (45,000 chars, largest) was spilled; calls 1..4 stay intact (remaining ~182K <= 200K).
    try testing.expect(got[0].?.content == .array);
    try testing.expectEqual(@as(usize, 2), got[0].?.content.array.items.len);
    const spilled_text = json.str(got[0].?.content.array.items[0], "text");
    try testing.expect(std.mem.startsWith(u8, spilled_text, spill.persisted_start));
    try testing.expectEqualStrings("image", json.str(got[0].?.content.array.items[1], "type"));
    try testing.expectEqualStrings("img-data-keep", json.str(json.get(got[0].?.content.array.items[1], "source").?, "data"));

    const saved_path = try spill.path(a, data, "s-budget", "MockMulti", "c0");
    try testing.expectEqualStrings(base_text, util.readFile(a, testing.io, saved_path, 1 << 20).?);

    for (1..5) |i| {
        try testing.expect(got[i].?.content == .array);
        try testing.expectEqualStrings(base_text[i * 10 ..], json.str(got[i].?.content.array.items[0], "text"));
        try testing.expectEqualStrings("image", json.str(got[i].?.content.array.items[1], "type"));
    }
}

test "executor batch budget: multi-text multimodal result collapses text, keeps cache_control and image, and does not mutate input" {
    const testing = std.testing;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };

    const head_text = @import("../test_util.zig").repeat("A", 150_000);
    const tail_text = @import("../test_util.zig").repeat("B", 100_000);
    const first_block = try json.object(a, .{
        .type = "text",
        .text = head_text,
        .cache_control = .{ .type = "ephemeral", .ttl = "1h" },
    });
    const img = try BatchTestHarness.makeImageBlock(a, "pic-b64");
    const second_block = try BatchTestHarness.makeTextBlock(a, tail_text);
    var arr = json.emptyArray(a);
    try json.push(&arr, first_block);
    try json.push(&arr, img);
    try json.push(&arr, second_block);

    const got = try BatchTestHarness.runBatch(a, t.rt, data, &.{"m1"}, &.{.{ .content = arr }});
    const out = got[0].?.content.array.items;
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqualStrings("text", json.str(out[0], "type"));
    try testing.expect(std.mem.startsWith(u8, json.str(out[0], "text"), spill.persisted_start));
    const cc = json.get(out[0], "cache_control").?;
    try testing.expectEqualStrings("ephemeral", json.str(cc, "type"));
    try testing.expectEqualStrings("1h", json.str(cc, "ttl"));
    try testing.expectEqualStrings("image", json.str(out[1], "type"));
    try testing.expectEqualStrings("pic-b64", json.str(json.get(out[1], "source").?, "data"));

    // Original text block was not mutated.
    try testing.expectEqual(@as(usize, 150_000), json.str(first_block, "text").len);

    // Persisted file holds all text blocks joined by '\n' (no image placeholders).
    const saved_path = try spill.path(a, data, "s-budget", "MockMulti", "m1");
    const expected_file = try std.mem.concat(a, u8, &.{ head_text, "\n", tail_text });
    try testing.expectEqualStrings(expected_file, util.readFile(a, testing.io, saved_path, 1 << 20).?);
}

test "executor batch budget: mixed string and multimodal results share 200K limit" {
    const testing = std.testing;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };

    const img = try BatchTestHarness.makeImageBlock(a, "img");

    // Case A: multimodal 100K pushes string 120K over 200K -> larger string spills, multimodal stays intact.
    const s120 = @import("../test_util.zig").repeat("S", 120_000);
    const m100 = @import("../test_util.zig").repeat("M", 100_000);
    var arr_a = json.emptyArray(a);
    try json.push(&arr_a, try BatchTestHarness.makeTextBlock(a, m100));
    try json.push(&arr_a, img);
    const got_a = try BatchTestHarness.runBatch(a, t.rt, data, &.{ "a0", "a1" }, &.{
        .{ .content = .{ .string = s120 } },
        .{ .content = arr_a },
    });
    try testing.expect(std.mem.startsWith(u8, got_a[0].?.content.string, spill.persisted_start));
    try testing.expectEqualStrings(m100, json.str(got_a[1].?.content.array.items[0], "text"));

    // Case B: string 90K + multimodal 130K -> larger multimodal spills (keeping image), string stays intact.
    const s90 = @import("../test_util.zig").repeat("s", 90_000);
    const m130 = @import("../test_util.zig").repeat("m", 130_000);
    var arr_b = json.emptyArray(a);
    try json.push(&arr_b, try BatchTestHarness.makeTextBlock(a, m130));
    try json.push(&arr_b, img);
    const got_b = try BatchTestHarness.runBatch(a, t.rt, data, &.{ "b0", "b1" }, &.{
        .{ .content = .{ .string = s90 } },
        .{ .content = arr_b },
    });
    try testing.expectEqualStrings(s90, got_b[0].?.content.string);
    try testing.expect(std.mem.startsWith(u8, json.str(got_b[1].?.content.array.items[0], "text"), spill.persisted_start));
    try testing.expectEqualStrings("image", json.str(got_b[1].?.content.array.items[1], "type"));
}

test "executor batch budget: image-only base64 ignored, savedBefore, UTF-16, and unwritable sibling skipped" {
    const testing = std.testing;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };

    // 1. Image-only result with >200K base64 is never counted or spilled.
    const huge_b64 = @import("../test_util.zig").repeat("X", 250_000);
    var img_only = json.emptyArray(a);
    try json.push(&img_only, try BatchTestHarness.makeImageBlock(a, huge_b64));
    try testing.expectEqual(@as(usize, 0), BatchRun.resultChars(.{ .content = img_only }));
    const got_img = try BatchTestHarness.runBatch(a, t.rt, data, &.{"img0"}, &.{.{ .content = img_only }});
    try testing.expectEqual(@as(usize, 1), got_img[0].?.content.array.items.len);
    try testing.expectEqualStrings(huge_b64, json.str(json.get(got_img[0].?.content.array.items[0], "source").?, "data"));

    // 2. UTF-16 accounting for multi-text arrays (emoji = 2 UTF-16 units; '\n' separator = 1).
    var utf16_arr = json.emptyArray(a);
    try json.push(&utf16_arr, try BatchTestHarness.makeTextBlock(a, "a😀")); // 3 UTF-16 units
    try json.push(&utf16_arr, try BatchTestHarness.makeImageBlock(a, "ignored-b64"));
    try json.push(&utf16_arr, try BatchTestHarness.makeTextBlock(a, "é")); // 1 UTF-16 unit
    try testing.expectEqual(@as(usize, 5), BatchRun.resultChars(.{ .content = utf16_arr }));

    // 3. savedBefore recognizes single-text-block persisted arrays (both `<persisted-output>` and MCP previews), not arrays with extra text blocks.
    var persisted_arr = json.emptyArray(a);
    try json.push(&persisted_arr, try BatchTestHarness.makeTextBlock(a, spill.persisted_start ++ "preview"));
    try json.push(&persisted_arr, try BatchTestHarness.makeImageBlock(a, "pic"));
    try testing.expect(BatchRun.savedBefore(.{ .content = persisted_arr }));
    try json.push(&persisted_arr, try BatchTestHarness.makeTextBlock(a, "more text"));
    try testing.expect(!BatchRun.savedBefore(.{ .content = persisted_arr }));

    // Already-saved MCP multimodal output is recognized by savedBefore and its disk file is never overwritten.
    const mcp_path = try spill.path(a, data, "s-budget", "MockMulti", "mcp1");
    try spill.save(testing.io, mcp_path, "FULL-MCP-OUTPUT-MUST-SURVIVE");
    const mcp_text = try std.fmt.allocPrint(a, "preview...\n[OUTPUT TRUNCATED - MCP tool 't' from server 's' produced ~99999 tokens]\n\nFull output has been saved to: {s}", .{mcp_path});
    var mcp_arr = json.emptyArray(a);
    try json.push(&mcp_arr, try BatchTestHarness.makeTextBlock(a, mcp_text));
    try json.push(&mcp_arr, try BatchTestHarness.makeImageBlock(a, "pic"));
    try testing.expect(BatchRun.savedBefore(.{ .content = mcp_arr }));
    // Even if a sibling pushes the batch over 200K and fails to spill, mcp1 is skipped and its disk file stays intact.
    const blocked_sib = try spill.path(a, data, "s-budget", "MockMulti", "blk_sib");
    try std.Io.Dir.cwd().createDirPath(testing.io, blocked_sib);
    _ = try BatchTestHarness.runBatch(a, t.rt, data, &.{ "blk_sib", "mcp1" }, &.{
        .{ .content = .{ .string = @import("../test_util.zig").repeat("Q", 205_000) } },
        .{ .content = mcp_arr },
    });
    try testing.expectEqualStrings("FULL-MCP-OUTPUT-MUST-SURVIVE", util.readFile(a, testing.io, mcp_path, 1024).?);

    // 4. Many small results (>200K total, each <= preview_chars) leave no orphaned spill files on disk.
    var small_tmp = testing.tmpDir(.{});
    defer small_tmp.cleanup();
    const small_root = try small_tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const small_data: DataPaths = .{ .root = small_root, .project = small_root };
    const tiny2k = @import("../test_util.zig").repeat("k", 2000);
    var tiny_ids: [105][]const u8 = undefined;
    var tiny_inputs: [105]c.ToolResult = undefined;
    for (0..105) |i| {
        tiny_ids[i] = try std.fmt.allocPrint(a, "t{d}", .{i});
        tiny_inputs[i] = .{ .content = .{ .string = tiny2k } };
    }
    const got_tiny = try BatchTestHarness.runBatch(a, t.rt, small_data, &tiny_ids, &tiny_inputs);
    try testing.expectEqualStrings(tiny2k, got_tiny[0].?.content.string);
    const tiny_file0 = try spill.path(a, small_data, "s-budget", "MockMulti", "t0");
    try testing.expect(util.readFile(a, testing.io, tiny_file0, 64) == null);

    // 5. Unwritable target for one candidate preserves it while sibling multimodal candidates still spill.
    const blocked_path = try spill.path(a, data, "s-budget", "MockMulti", "a");
    try std.Io.Dir.cwd().createDirPath(testing.io, blocked_path);
    const big150 = @import("../test_util.zig").repeat("Z", 150_000);
    const small_img = try BatchTestHarness.makeImageBlock(a, "ok-img");
    var sib_inputs: [3]c.ToolResult = undefined;
    for (0..3) |i| {
        var arr = json.emptyArray(a);
        try json.push(&arr, try BatchTestHarness.makeTextBlock(a, big150));
        try json.push(&arr, small_img);
        sib_inputs[i] = .{ .content = arr };
    }
    const got_sib = try BatchTestHarness.runBatch(a, t.rt, data, &.{ "a", "b", "c" }, &sib_inputs);
    // "a" could not be written (path is a directory) -> stays intact; "b" and "c" spill (bringing total ~154K <= 200K).
    try testing.expectEqualStrings(big150, json.str(got_sib[0].?.content.array.items[0], "text"));
    try testing.expect(std.mem.startsWith(u8, json.str(got_sib[1].?.content.array.items[0], "text"), spill.persisted_start));
    try testing.expect(std.mem.startsWith(u8, json.str(got_sib[2].?.content.array.items[0], "text"), spill.persisted_start));
    const saved_b = try spill.path(a, data, "s-budget", "MockMulti", "b");
    try testing.expectEqualStrings(big150, util.readFile(a, testing.io, saved_b, 1 << 20).?);
}
