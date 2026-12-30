//! Unit tests for `src/workflow/runtime.zig`, ported from qodercli's
//! `workflows/workflow-runtime.test.ts` plus async fake tests (late, out of
//! order, failing, never-answering, and abort leak checks).

const std = @import("std");
const json = @import("../base/json.zig");
const Cancel = @import("../runtime/Cancel.zig");
const Runtime = @import("../runtime/Runtime.zig");
const Engine = @import("engine.zig");
const types = @import("types.zig");
const WorkflowRun = @import("runtime.zig");

const Allocator = std.mem.Allocator;

// ---- test helpers: virtual clock & synchronous runner -----------------------

const FakeClock = struct {
    const Entry = struct {
        id: WorkflowRun.TimerHandle,
        due_ms: i64,
        cb: WorkflowRun.TimerCallback,
        cb_ctx: ?*anyopaque,
    };

    gpa: Allocator,
    now: i64 = 1_000,
    next_id: WorkflowRun.TimerHandle = 1,
    timers: std.ArrayList(Entry) = .empty,

    fn init(gpa: Allocator) FakeClock {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *FakeClock) void {
        self.timers.deinit(self.gpa);
    }

    fn scheduler(self: *FakeClock) WorkflowRun.Scheduler {
        return .{
            .ctx = self,
            .mono_ms = monoMs,
            .wall_ms = wallMs,
            .after = after,
            .cancel = cancel,
        };
    }

    fn monoMs(ctx: ?*anyopaque) i64 {
        const self: *FakeClock = @ptrCast(@alignCast(ctx.?));
        return self.now;
    }

    fn wallMs(ctx: ?*anyopaque) i64 {
        const self: *FakeClock = @ptrCast(@alignCast(ctx.?));
        return self.now;
    }

    fn after(ctx: ?*anyopaque, ms: u64, cb: WorkflowRun.TimerCallback, cb_ctx: ?*anyopaque) error{OutOfMemory}!WorkflowRun.TimerHandle {
        const self: *FakeClock = @ptrCast(@alignCast(ctx.?));
        const id = self.next_id;
        self.next_id += 1;
        try self.timers.append(self.gpa, .{
            .id = id,
            .due_ms = self.now + @as(i64, @intCast(ms)),
            .cb = cb,
            .cb_ctx = cb_ctx,
        });
        return id;
    }

    fn cancel(ctx: ?*anyopaque, id: WorkflowRun.TimerHandle) void {
        const self: *FakeClock = @ptrCast(@alignCast(ctx.?));
        for (self.timers.items, 0..) |t, i| {
            if (t.id == id) {
                _ = self.timers.orderedRemove(i);
                return;
            }
        }
    }

    fn advance(self: *FakeClock, delta_ms: i64) void {
        const target = self.now + delta_ms;
        while (true) {
            var best_idx: ?usize = null;
            for (self.timers.items, 0..) |t, i| {
                if (t.due_ms > target) continue;
                if (best_idx == null or t.due_ms < self.timers.items[best_idx.?].due_ms) {
                    best_idx = i;
                }
            }
            const idx = best_idx orelse break;
            const entry = self.timers.orderedRemove(idx);
            self.now = @max(self.now, entry.due_ms);
            entry.cb(entry.cb_ctx);
        }
        self.now = target;
    }
};

const DoneCapture = struct {
    done: bool = false,
    result: types.RuntimeResult = .{},

    fn callback(self: *DoneCapture) WorkflowRun.DoneCallback {
        return .{ .ctx = self, .func = onDone };
    }

    fn onDone(ctx: ?*anyopaque, _: *WorkflowRun, res: types.RuntimeResult) void {
        const self: *DoneCapture = @ptrCast(@alignCast(ctx.?));
        self.result = res;
        self.done = true;
    }
};

fn runSync(rt: *Runtime, opts: WorkflowRun.Options) !*WorkflowRun {
    var cap: DoneCapture = .{};
    const run = try WorkflowRun.start(rt, opts, cap.callback());
    rt.pumpUntil(&cap.done);
    return run;
}

// ---- tests ------------------------------------------------------------------

test "workflow runtime: basic script with args, phase, log, console, and progress" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Tracker = struct {
        saw_phase: bool = false,
        saw_log: bool = false,
        fn onProgress(ctx: ?*anyopaque, item: types.ProgressItem) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (item) {
                .workflow_phase => self.saw_phase = true,
                .workflow_log => self.saw_log = true,
                .workflow_agent => {},
            }
        }
    };
    var tracker: Tracker = .{};
    const args_val = try json.parse(arena, "{\"value\":2}");

    const run = try runSync(t.rt, .{
        .args = .{ .value = args_val },
        .script_body =
        \\phase('Start');
        \\log('hello');
        \\console.warn('careful');
        \\console.error('oops');
        \\return args.value + 1;
        ,
        .on_progress = .{ .ctx = &tracker, .func = Tracker.onProgress },
    });
    defer run.deinit();

    try std.testing.expect(run.result.error_message == null);
    try std.testing.expect(run.result.result == .value);
    try std.testing.expectEqual(@as(i64, 3), run.result.result.value.integer);
    try std.testing.expectEqual(@as(usize, 1), run.result.phase_count);
    try std.testing.expectEqual(@as(usize, 3), run.result.logs.len);
    try std.testing.expectEqualStrings("hello", run.result.logs[0]);
    try std.testing.expectEqualStrings("[warn] careful", run.result.logs[1]);
    try std.testing.expectEqualStrings("[error] oops", run.result.logs[2]);
    try std.testing.expect(tracker.saw_phase);
    try std.testing.expect(tracker.saw_log);
}

test "workflow runtime: passes JSON-encoded string args verbatim" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    const run = try runSync(t.rt, .{
        .args = .{ .value = .{ .string = "{\"value\":\"ok\"}" } },
        .script_body = "return { type: typeof args, value: args.value === undefined ? null : args.value };",
    });
    defer run.deinit();

    try std.testing.expect(run.result.error_message == null);
    const obj = run.result.result.value;
    try std.testing.expectEqualStrings("string", json.str(obj, "type"));
    try std.testing.expect(json.get(obj, "value").? == .null);
}

test "workflow runtime: result.content and result.state compatibility on real strings" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    const Fake = struct {
        fn invoke(_: ?*anyopaque, inv: types.AgentInvocation, h: types.AgentHandle) void {
            h.complete(.{ .result = .{ .content = inv.request.prompt, .state = .done } });
        }
        fn resolve(_: ?*anyopaque, _: types.ChildRequest, h: types.ResolveHandle) void {
            h.complete(.{ .ok = .{
                .meta = .{ .name = "child", .description = "Child" },
                .script_body = "const r = await agent('child'); return r.content;",
            } });
        }
    };

    const run = try runSync(t.rt, .{
        .invoke_agent = .{ .func = Fake.invoke },
        .resolve_workflow = .{ .func = Fake.resolve },
        .script_body =
        \\const direct = await agent('direct');
        \\const piped = await pipeline(
        \\  ['one'],
        \\  (_, item) => agent(item),
        \\  (review) => agent('verify:' + review.content),
        \\);
        \\const parallelResults = await parallel([
        \\  () => agent('left'),
        \\  () => agent('right'),
        \\]);
        \\const child = await workflow('child');
        \\return {
        \\  direct,
        \\  directContent: direct.content,
        \\  directState: direct.state,
        \\  strictString: direct === 'direct',
        \\  valueType: typeof direct,
        \\  upper: direct.toUpperCase(),
        \\  piped: piped.map((e) => e.content),
        \\  parallel: parallelResults.map((e) => e.content),
        \\  child,
        \\  compatEnum: Object.keys(direct).some((k) => k === 'content' || k === 'state'),
        \\};
        ,
    });
    defer run.deinit();

    try std.testing.expect(run.result.error_message == null);
    const v = run.result.result.value;
    try std.testing.expectEqualStrings("direct", json.str(v, "direct"));
    try std.testing.expectEqualStrings("direct", json.str(v, "directContent"));
    try std.testing.expectEqualStrings("done", json.str(v, "directState"));
    try std.testing.expect(json.boolean(v, "strictString"));
    try std.testing.expectEqualStrings("string", json.str(v, "valueType"));
    try std.testing.expectEqualStrings("DIRECT", json.str(v, "upper"));
    try std.testing.expectEqualStrings("verify:one", json.arr(v, "piped")[0].string);
    try std.testing.expectEqualStrings("left", json.arr(v, "parallel")[0].string);
    try std.testing.expectEqualStrings("right", json.arr(v, "parallel")[1].string);
    try std.testing.expectEqualStrings("child", json.str(v, "child"));
    try std.testing.expect(!json.boolean(v, "compatEnum"));
}

test "workflow runtime: blocks nondeterministic globals, eval, Function, import, and freezes globals" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    const ErrorCase = struct { code: []const u8, expect: []const u8 };
    const cases = [_]ErrorCase{
        .{ .code = "return Date.now();", .expect = "Date.now() is unavailable" },
        .{ .code = "return Date();", .expect = "Date() is unavailable" },
        .{ .code = "return new Date();", .expect = "new Date() is unavailable" },
        .{ .code = "return Math.random();", .expect = "Math.random() is unavailable" },
        .{ .code = "return eval('1 + 1');", .expect = "Code generation from strings disallowed" },
        .{ .code = "return new Function('return 1')();", .expect = "Code generation from strings disallowed" },
        .{ .code = "return await import('node:fs');", .expect = "dynamic import() is unavailable" },
    };
    for (cases) |tc| {
        const run = try runSync(t.rt, .{ .script_body = tc.code });
        defer run.deinit();
        try std.testing.expect(run.result.error_message != null);
        if (std.mem.find(u8, run.result.error_message.?, tc.expect) == null) {
            std.debug.print("for {s}: expected '{s}', got '{s}'\n", .{ tc.code, tc.expect, run.result.error_message.? });
            return error.TestExpectedEqual;
        }
    }

    // Deterministic Date(arg), Date.parse, Date.UTC, frozen globals, no require/WebAssembly/performance.
    const run = try runSync(t.rt, .{
        .script_body =
        \\return {
        \\  epoch: new Date(0).toISOString(),
        \\  utc: Date.UTC(2026, 0, 1),
        \\  parsed: Date.parse('2026-01-01T00:00:00.000Z'),
        \\  noRequire: typeof require === 'undefined',
        \\  noWasm: typeof WebAssembly === 'undefined',
        \\  noPerf: typeof performance === 'undefined',
        \\  arrayFrozen: Object.isFrozen(Array.prototype),
        \\  mathFrozen: Object.isFrozen(Math),
        \\  promiseFrozen: Object.isFrozen(Promise.prototype),
        \\};
        ,
    });
    defer run.deinit();
    try std.testing.expect(run.result.error_message == null);
    const v = run.result.result.value;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", json.str(v, "epoch"));
    try std.testing.expectEqual(json.int(v, "utc"), json.int(v, "parsed"));
    try std.testing.expect(json.boolean(v, "noRequire"));
    try std.testing.expect(json.boolean(v, "noWasm"));
    try std.testing.expect(json.boolean(v, "noPerf"));
    try std.testing.expect(json.boolean(v, "arrayFrozen"));
    try std.testing.expect(json.boolean(v, "mathFrozen"));
    try std.testing.expect(json.boolean(v, "promiseFrozen"));
}

test "workflow runtime: parallel and pipeline failures, null short-circuit, and maxItems" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    // Parallel slot failure becomes null.
    {
        const run = try runSync(t.rt, .{
            .script_body =
            \\return await parallel([
            \\  () => 1,
            \\  () => { throw new Error('bad slot'); },
            \\]);
            ,
        });
        defer run.deinit();
        try std.testing.expect(run.result.error_message == null);
        const arr = run.result.result.value.array.items;
        try std.testing.expectEqual(@as(usize, 2), arr.len);
        try std.testing.expectEqual(@as(i64, 1), arr[0].integer);
        try std.testing.expect(arr[1] == .null);
        try std.testing.expect(std.mem.find(u8, run.result.failures[0], "parallel[1] failed") != null);
    }

    // Pipeline short-circuits on null and records failures.
    {
        const run = try runSync(t.rt, .{
            .script_body =
            \\let stage2Calls = 0;
            \\const res = await pipeline(
            \\  ['ok', 'drop', 'boom'],
            \\  (x) => { if (x === 'drop') return null; if (x === 'boom') throw new Error('kaboom'); return x.toUpperCase(); },
            \\  (prev, orig, idx) => { stage2Calls++; return `${idx}:${orig}:${prev}`; }
            \\);
            \\return { res, stage2Calls };
            ,
        });
        defer run.deinit();
        try std.testing.expect(run.result.error_message == null);
        const obj = run.result.result.value;
        try std.testing.expectEqual(@as(i64, 1), json.int(obj, "stage2Calls"));
        const res = json.arr(obj, "res");
        try std.testing.expectEqualStrings("0:ok:OK", res[0].string);
        try std.testing.expect(res[1] == .null);
        try std.testing.expect(res[2] == .null);
        try std.testing.expect(std.mem.find(u8, run.result.failures[0], "pipeline[2] failed: kaboom") != null);
    }

    // maxItems enforcement.
    {
        const r1 = try runSync(t.rt, .{ .max_items = 1, .script_body = "return await parallel([() => 1, () => 2]);" });
        defer r1.deinit();
        try std.testing.expect(std.mem.find(u8, r1.result.error_message.?, "parallel() item limit exceeded (1)") != null);

        const r2 = try runSync(t.rt, .{ .max_items = 1, .script_body = "return await pipeline([1, 2], (v) => v);" });
        defer r2.deinit();
        try std.testing.expect(std.mem.find(u8, r2.result.error_message.?, "pipeline() item limit exceeded (1)") != null);
    }
}

test "workflow runtime: per-call tool constraint normalization and validation" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    const Capture = struct {
        seen_disallowed: []const []const u8 = &.{},
        seen_clamp: []const []const u8 = &.{},
        fn invoke(ctx: ?*anyopaque, inv: types.AgentInvocation, h: types.AgentHandle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.seen_disallowed = inv.request.disallowed_tools;
            self.seen_clamp = inv.request.bash_command_clamp;
            h.complete(.{ .result = .{ .content = "ok", .state = .done } });
        }
    };
    var cap: Capture = .{};
    const r1 = try runSync(t.rt, .{
        .invoke_agent = .{ .ctx = &cap, .func = Capture.invoke },
        .script_body = "return await agent('go', { disallowedTools: ['Write', 'Bash', 'Write'], bashCommandClamp: ['Bash(git *)', 'Bash(cat *)'] });",
    });
    defer r1.deinit();
    try std.testing.expect(r1.result.error_message == null);
    try std.testing.expectEqual(@as(usize, 2), cap.seen_disallowed.len);
    try std.testing.expectEqualStrings("Bash", cap.seen_disallowed[0]);
    try std.testing.expectEqualStrings("Write", cap.seen_disallowed[1]);
    try std.testing.expectEqual(@as(usize, 2), cap.seen_clamp.len);
    try std.testing.expectEqualStrings("Bash(cat *)", cap.seen_clamp[0]);
    try std.testing.expectEqualStrings("Bash(git *)", cap.seen_clamp[1]);

    const r2 = try runSync(t.rt, .{
        .invoke_agent = .{ .ctx = &cap, .func = Capture.invoke },
        .script_body = "return await agent('go', { disallowedTools: 'Bash' });",
    });
    defer r2.deinit();
    try std.testing.expect(std.mem.find(u8, r2.result.error_message.?, "opts.disallowedTools") != null);

    const r3 = try runSync(t.rt, .{
        .invoke_agent = .{ .ctx = &cap, .func = Capture.invoke },
        .script_body = "return await agent('go', { bashCommandClamp: ['Bash( git )'] });",
    });
    defer r3.deinit();
    try std.testing.expect(std.mem.find(u8, r3.result.error_message.?, "opts.bashCommandClamp") != null);
}

test "workflow runtime: per-agent phase override, effort normalization, and live progress" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    const State = struct {
        gpa: Allocator,
        labels: std.ArrayList([]const u8) = .empty,
        phase_indices: std.ArrayList(usize) = .empty,
        efforts: std.ArrayList(?types.AgentEffort) = .empty,
        saw_progress: bool = false,

        fn invoke(ctx: ?*anyopaque, inv: types.AgentInvocation, h: types.AgentHandle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.labels.append(self.gpa, inv.label) catch {};
            self.phase_indices.append(self.gpa, inv.phase_index orelse 0) catch {};
            self.efforts.append(self.gpa, inv.request.effort) catch {};
            h.onProgress(.{
                .last_tool_name = "Read",
                .last_tool_summary = "/repo/file.ts",
                .tool_calls = 2,
                .last_progress_at = 1234,
            });
            h.complete(.{ .result = .{
                .content = inv.request.prompt,
                .state = .done,
                .tokens = 15,
                .tool_calls = 3,
            } });
        }

        fn onProgress(ctx: ?*anyopaque, item: types.ProgressItem) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (item == .workflow_agent and item.workflow_agent.state == .progress) {
                if (item.workflow_agent.last_tool_name) |n| {
                    if (std.mem.eql(u8, n, "Read")) self.saw_progress = true;
                }
            }
        }
    };

    var st: State = .{ .gpa = std.testing.allocator };
    defer st.labels.deinit(std.testing.allocator);
    defer st.phase_indices.deinit(std.testing.allocator);
    defer st.efforts.deinit(std.testing.allocator);

    const run = try runSync(t.rt, .{
        .seed_phase_titles = &.{ "Scope", "Search", "Fetch" },
        .invoke_agent = .{ .ctx = &st, .func = State.invoke },
        .on_progress = .{ .ctx = &st, .func = State.onProgress },
        .script_body =
        \\phase('Scope');
        \\const grouped = await parallel([
        \\  () => agent('search', { label: 'search', phase: 'Search', effort: 'XHIGH' }),
        \\  () => agent('fetch', { label: 'fetch', phase: 'Fetch', effort: 'low' }),
        \\]);
        \\const ungrouped = await agent('after', { label: 'after' });
        \\return [...grouped, ungrouped];
        ,
    });
    defer run.deinit();

    try std.testing.expect(run.result.error_message == null);
    try std.testing.expect(st.saw_progress);
    try std.testing.expectEqual(@as(usize, 3), st.phase_indices.items.len);
    try std.testing.expectEqual(@as(usize, 2), st.phase_indices.items[0]);
    try std.testing.expectEqual(@as(usize, 3), st.phase_indices.items[1]);
    try std.testing.expectEqual(@as(usize, 1), st.phase_indices.items[2]);
    try std.testing.expectEqual(@as(?types.AgentEffort, .xhigh), st.efforts.items[0]);
    try std.testing.expectEqual(@as(?types.AgentEffort, .low), st.efforts.items[1]);
    try std.testing.expectEqual(@as(u64, 45), run.result.total_tokens);
    try std.testing.expectEqual(@as(u64, 9), run.result.total_tool_calls);
}

test "workflow runtime: structured schema validation success and failure telemetry" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Good = struct {
        val: json.Value,
        fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, h: types.AgentHandle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            h.complete(.{ .result = .{
                .content = "{\"value\":42}",
                .state = .done,
                .structured = self.val,
            } });
        }
    };
    var good: Good = .{ .val = try json.parse(arena, "{\"value\":42}") };
    const r1 = try runSync(t.rt, .{
        .invoke_agent = .{ .ctx = &good, .func = Good.invoke },
        .script_body =
        \\const w = await agent({
        \\  prompt: 'return json',
        \\  schema: { type: 'object', properties: { value: { type: 'number' } }, required: ['value'], additionalProperties: false },
        \\});
        \\return w.value;
        ,
    });
    defer r1.deinit();
    try std.testing.expect(r1.result.error_message == null);
    try std.testing.expectEqual(@as(i64, 42), r1.result.result.value.integer);

    // Invalid structured output fails with structured_output_invalid telemetry.
    const Bad = struct {
        fn invoke(_: ?*anyopaque, _: types.AgentInvocation, h: types.AgentHandle) void {
            h.complete(.{ .result = .{ .content = "{\"value\":\"bad\"}", .state = .done } });
        }
    };
    const r2 = try runSync(t.rt, .{
        .invoke_agent = .{ .func = Bad.invoke },
        .script_body =
        \\return await agent({
        \\  name: 'structured-worker',
        \\  prompt: 'return json',
        \\  schema: { type: 'object', properties: { value: { type: 'number' } }, required: ['value'] },
        \\});
        ,
    });
    defer r2.deinit();
    try std.testing.expect(std.mem.find(u8, r2.result.error_message.?, "agent structured output does not match schema") != null);
    try std.testing.expect(std.mem.find(u8, r2.result.failures[0], "agent[1] structured-worker failed") != null);
    try std.testing.expectEqualStrings("structured_output_invalid", r2.result.error_telemetry.?.error_code);
    try std.testing.expectEqual(types.ErrorOrigin.workflow_agent, r2.result.error_telemetry.?.error_origin);

    // Default validator enforces pattern, format, and $ref on structured output.
    var bad_pat: Good = .{ .val = try json.parse(arena, "{\"email\":\"not-an-email\",\"tag\":\"BAD\"}") };
    const r3 = try runSync(t.rt, .{
        .invoke_agent = .{ .ctx = &bad_pat, .func = Good.invoke },
        .script_body =
        \\return await agent({
        \\  prompt: 'return json',
        \\  schema: {
        \\    type: 'object',
        \\    $defs: { tag: { type: 'string', pattern: '^[a-z]+$' } },
        \\    properties: { email: { type: 'string', format: 'email' }, tag: { $ref: '#/$defs/tag' } },
        \\    required: ['email', 'tag'],
        \\  },
        \\});
        ,
    });
    defer r3.deinit();
    try std.testing.expect(r3.result.error_message != null);
    try std.testing.expect(std.mem.find(u8, r3.result.error_message.?, "must match format \"email\"") != null);
}

test "workflow runtime: retries, transcript preservation, skip, user retry, and API error null" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    // Retry once, preserving attemptTranscriptPaths across attempts.
    const RetryCtx = struct {
        calls: u32 = 0,
        saw_two_paths: bool = false,
        fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, h: types.AgentHandle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (self.calls == 1) {
                h.complete(.{ .result = .{ .content = "bad", .state = .@"error", .transcript_path = "/tmp/a1.jsonl" } });
            } else {
                h.complete(.{ .result = .{ .content = "ok", .state = .done, .transcript_path = "/tmp/a2.jsonl" } });
            }
        }
        fn onProgress(ctx: ?*anyopaque, item: types.ProgressItem) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (item == .workflow_agent and item.workflow_agent.state == .done) {
                if (item.workflow_agent.attempt_transcript_paths.len == 2) self.saw_two_paths = true;
            }
        }
    };
    var rc: RetryCtx = .{};
    const r1 = try runSync(t.rt, .{
        .invoke_agent = .{ .ctx = &rc, .func = RetryCtx.invoke },
        .on_progress = .{ .ctx = &rc, .func = RetryCtx.onProgress },
        .script_body = "return await agent({ name: 'unstable', prompt: 'go', retries: 1 });",
    });
    defer r1.deinit();
    try std.testing.expect(r1.result.error_message == null);
    try std.testing.expectEqual(@as(u32, 2), rc.calls);
    try std.testing.expect(rc.saw_two_paths);
    try std.testing.expectEqualStrings("ok", r1.result.result.value.string);

    // Explicit skip, live skip, user retry, and API failure degrading to null.
    const MultiCtx = struct {
        user_retry_calls: u32 = 0,
        api_calls: u32 = 0,
        fn invoke(ctx: ?*anyopaque, inv: types.AgentInvocation, h: types.AgentHandle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, inv.request.prompt, "live-skip")) {
                h.complete(.skipped);
            } else if (std.mem.eql(u8, inv.request.prompt, "user-retry")) {
                self.user_retry_calls += 1;
                if (self.user_retry_calls == 1) {
                    h.complete(.user_retry);
                } else {
                    h.complete(.{ .result = .{ .content = "retried", .state = .done } });
                }
            } else if (std.mem.eql(u8, inv.request.prompt, "api-fail")) {
                self.api_calls += 1;
                h.complete(.{ .result = .{ .content = "provider down", .state = .@"error", .api_error = "provider down" } });
            } else {
                h.complete(.{ .result = .{ .content = "unexpected", .state = .done } });
            }
        }
    };
    var mc: MultiCtx = .{};
    const r2 = try runSync(t.rt, .{
        .invoke_agent = .{ .ctx = &mc, .func = MultiCtx.invoke },
        .script_body =
        \\const a = await agent({ prompt: 'never', skip: true, skipReason: 'covered' });
        \\const b = await agent({ prompt: 'live-skip' });
        \\const c = await agent({ prompt: 'user-retry' });
        \\const d = await agent({ name: 'api-w', prompt: 'api-fail', retries: 1 });
        \\return { a, b, c, d };
        ,
    });
    defer r2.deinit();
    try std.testing.expect(r2.result.error_message == null);
    try std.testing.expect(json.get(r2.result.result.value, "a").? == .null);
    try std.testing.expect(json.get(r2.result.result.value, "b").? == .null);
    try std.testing.expectEqualStrings("retried", json.str(r2.result.result.value, "c"));
    try std.testing.expect(json.get(r2.result.result.value, "d").? == .null);
    try std.testing.expectEqual(@as(u32, 2), mc.user_retry_calls);
    try std.testing.expectEqual(@as(u32, 2), mc.api_calls);
    try std.testing.expect(std.mem.find(u8, r2.result.failures[0], "agent[4] api-w failed: provider down") != null);
}

test "workflow runtime: stall timeout default 180s, heartbeat, UI-progress non-heartbeat, and tool-use pause" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    // 1. Default 180_000 ms stall retries 5 times (6 total attempts) using virtual clock.
    {
        var clock = FakeClock.init(std.testing.allocator);
        defer clock.deinit();
        const NeverCtx = struct {
            calls: u32 = 0,
            canceled_count: u32 = 0,
            last_cancel: ?*const Cancel = null,
            fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, h: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                if (self.last_cancel) |prev| {
                    if (prev.requested()) self.canceled_count += 1;
                }
                self.calls += 1;
                self.last_cancel = h.cancel;
                // Intentionally never answers!
            }
        };
        var nc: NeverCtx = .{};
        var cap: DoneCapture = .{};
        const run = try WorkflowRun.start(t.rt, .{
            .scheduler = clock.scheduler(),
            .invoke_agent = .{ .ctx = &nc, .func = NeverCtx.invoke },
            .script_body = "return await agent({ name: 'stall-worker', prompt: 'hang' });",
        }, cap.callback());
        defer run.deinit();

        for (0..6) |_| clock.advance(180_000);
        try std.testing.expect(cap.done);
        try std.testing.expectEqual(@as(u32, 6), nc.calls);
        try std.testing.expect(nc.last_cancel.?.requested());
        try std.testing.expect(std.mem.find(u8, cap.result.error_message.?, "workflow agent stalled after 180000ms") != null);
        try std.testing.expectEqualStrings("agent_stalled", cap.result.error_telemetry.?.error_code);
    }

    // 2. stallMs: 0 disables stall timeout.
    {
        var clock = FakeClock.init(std.testing.allocator);
        defer clock.deinit();
        const SlowCtx = struct {
            clock: *FakeClock,
            handle: ?types.AgentHandle = null,
            fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, h: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.handle = h;
                _ = FakeClock.after(self.clock, 500_000, onFinish, self) catch {};
            }
            fn onFinish(ctx: ?*anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.handle.?.complete(.{ .result = .{ .content = "slow-ok", .state = .done } });
            }
        };
        var sc: SlowCtx = .{ .clock = &clock };
        var cap: DoneCapture = .{};
        const run = try WorkflowRun.start(t.rt, .{
            .scheduler = clock.scheduler(),
            .invoke_agent = .{ .ctx = &sc, .func = SlowCtx.invoke },
            .script_body = "return await agent({ prompt: 'wait', stallMs: 0 });",
        }, cap.callback());
        defer run.deinit();

        clock.advance(500_000);
        try std.testing.expect(cap.done);
        try std.testing.expect(cap.result.error_message == null);
        try std.testing.expectEqualStrings("slow-ok", cap.result.result.value.string);
    }

    // 3. Query events keep stall timer alive, while UI onProgress does NOT.
    {
        var clock = FakeClock.init(std.testing.allocator);
        defer clock.deinit();
        const ActiveCtx = struct {
            handle: ?types.AgentHandle = null,
            fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, h: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.handle = h;
            }
        };
        var ac: ActiveCtx = .{};
        var cap: DoneCapture = .{};
        const run = try WorkflowRun.start(t.rt, .{
            .scheduler = clock.scheduler(),
            .invoke_agent = .{ .ctx = &ac, .func = ActiveCtx.invoke },
            .script_body = "return await agent({ prompt: 'stream', stallMs: 20 });",
        }, cap.callback());
        defer run.deinit();

        // Advance 15ms x 3 with query activity each time: should NOT stall.
        for (0..3) |_| {
            clock.advance(15);
            try std.testing.expect(!ac.handle.?.cancel.requested());
            ac.handle.?.onQueryEvent(.activity);
        }
        ac.handle.?.complete(.{ .result = .{ .content = "active", .state = .done } });
        try std.testing.expect(cap.done);
        try std.testing.expectEqualStrings("active", cap.result.result.value.string);
    }

    // 4. UI onProgress does NOT prevent stall.
    {
        var clock = FakeClock.init(std.testing.allocator);
        defer clock.deinit();
        const UiOnlyCtx = struct {
            calls: u32 = 0,
            handle: ?types.AgentHandle = null,
            fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, h: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.calls += 1;
                if (self.calls > 1) {
                    h.complete(.{ .result = .{ .content = "recovered", .state = .done } });
                } else {
                    self.handle = h;
                }
            }
        };
        var uc: UiOnlyCtx = .{};
        var cap: DoneCapture = .{};
        const run = try WorkflowRun.start(t.rt, .{
            .scheduler = clock.scheduler(),
            .invoke_agent = .{ .ctx = &uc, .func = UiOnlyCtx.invoke },
            .script_body = "return await agent({ prompt: 'ui', stallMs: 20 });",
        }, cap.callback());
        defer run.deinit();

        for (0..5) |_| {
            clock.advance(5);
            if (uc.calls == 1) uc.handle.?.onProgress(.{ .last_tool_name = "Read" });
        }
        try std.testing.expect(cap.done);
        try std.testing.expectEqual(@as(u32, 2), uc.calls);
        try std.testing.expectEqualStrings("recovered", cap.result.result.value.string);
    }

    // 5. Parallel tool_use pauses stall timer until ALL tool_results arrive.
    {
        var clock = FakeClock.init(std.testing.allocator);
        defer clock.deinit();
        const ToolCtx = struct {
            calls: u32 = 0,
            handle: ?types.AgentHandle = null,
            fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, h: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.calls += 1;
                if (self.calls > 1) {
                    h.complete(.{ .result = .{ .content = "recovered-after-tools", .state = .done } });
                } else {
                    self.handle = h;
                }
            }
        };
        var tc: ToolCtx = .{};
        var cap: DoneCapture = .{};
        const run = try WorkflowRun.start(t.rt, .{
            .scheduler = clock.scheduler(),
            .invoke_agent = .{ .ctx = &tc, .func = ToolCtx.invoke },
            .script_body = "return await agent({ prompt: 'tools', stallMs: 20 });",
        }, cap.callback());
        defer run.deinit();

        clock.advance(1);
        tc.handle.?.onQueryEvent(.{ .assistant_tool_uses = &.{"tool-a"} });
        tc.handle.?.onQueryEvent(.{ .assistant_tool_uses = &.{"tool-b"} });
        // Advance far beyond stallMs while both tools run.
        clock.advance(50);
        try std.testing.expectEqual(@as(u32, 1), tc.calls);

        // Finish tool-a only: timer must stay paused because tool-b is still in flight.
        tc.handle.?.onQueryEvent(.{ .user_tool_results = &.{"tool-a"} });
        clock.advance(50);
        try std.testing.expectEqual(@as(u32, 1), tc.calls);

        // Finish tool-b: timer resumes and stalls after 20ms of silence -> retry succeeds.
        tc.handle.?.onQueryEvent(.{ .user_tool_results = &.{"tool-b"} });
        clock.advance(25);
        try std.testing.expect(cap.done);
        try std.testing.expectEqual(@as(u32, 2), tc.calls);
        try std.testing.expectEqualStrings("recovered-after-tools", cap.result.result.value.string);
    }
}

test "workflow runtime: abort never lets catch resume, stops queued work, and leaks nothing" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    // 1. Mid-run abort while agent is pending (and late answer after abort is ignored).
    {
        var cancel: Cancel = .{};
        const PendingCtx = struct {
            calls: u32 = 0,
            handle: ?types.AgentHandle = null,
            fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, h: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.calls += 1;
                self.handle = h;
            }
        };
        var pc: PendingCtx = .{};
        var cap: DoneCapture = .{};
        const run = try WorkflowRun.start(t.rt, .{
            .cancel = &cancel,
            .invoke_agent = .{ .ctx = &pc, .func = PendingCtx.invoke },
            .script_body =
            \\try {
            \\  await agent({ prompt: 'first' });
            \\} catch {}
            \\log('continued after abort');
            \\return await agent({ prompt: 'second' });
            ,
        }, cap.callback());
        defer run.deinit();

        try std.testing.expectEqual(@as(u32, 1), pc.calls);
        try std.testing.expect(!cap.done);

        cancel.set();
        run.abort();

        try std.testing.expect(cap.done);
        try std.testing.expect(pc.handle.?.cancel.requested());
        try std.testing.expectEqualStrings("Workflow aborted", cap.result.error_message.?);
        try std.testing.expectEqual(@as(usize, 0), cap.result.failures.len);
        try std.testing.expectEqual(@as(usize, 0), cap.result.logs.len);
        try std.testing.expectEqual(@as(u32, 1), pc.calls);

        // Late answer after abort must be safely ignored with no crash/leak.
        pc.handle.?.complete(.{ .result = .{ .content = "too late", .state = .done } });
        try std.testing.expectEqual(@as(u32, 1), pc.calls);
    }

    // 2. Queued agent in semaphore never starts after abort.
    {
        var cancel: Cancel = .{};
        const QueueCtx = struct {
            calls: u32 = 0,
            started_keys: u32 = 0,
            fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, _: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.calls += 1;
            }
            fn nextCached(_: ?*anyopaque, a: Allocator, input: types.JournalKeyInput) Allocator.Error!types.JournalCacheHit {
                return .{ .key = try std.fmt.allocPrint(a, "{s}-key", .{input.prompt}) };
            }
            fn appendStarted(ctx: ?*anyopaque, _: []const u8, _: ?[]const u8) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.started_keys += 1;
            }
            fn appendResult(_: ?*anyopaque, _: []const u8, _: types.AgentResult, _: ?[]const u8) void {}
        };
        var qc: QueueCtx = .{};
        var cap: DoneCapture = .{};
        const run = try WorkflowRun.start(t.rt, .{
            .cancel = &cancel,
            .max_concurrency = 1,
            .invoke_agent = .{ .ctx = &qc, .func = QueueCtx.invoke },
            .journal = .{
                .ctx = &qc,
                .next_cached_result = QueueCtx.nextCached,
                .append_started = QueueCtx.appendStarted,
                .append_result = QueueCtx.appendResult,
            },
            .script_body =
            \\return await parallel([
            \\  () => agent({ prompt: 'first' }),
            \\  () => agent({ prompt: 'queued' }),
            \\]);
            ,
        }, cap.callback());
        defer run.deinit();

        try std.testing.expectEqual(@as(u32, 1), qc.calls);
        try std.testing.expectEqual(@as(u32, 1), qc.started_keys);

        cancel.set();
        run.abort();

        try std.testing.expect(cap.done);
        try std.testing.expectEqualStrings("Workflow aborted", cap.result.error_message.?);
        try std.testing.expectEqual(@as(u32, 1), qc.calls);
        try std.testing.expectEqual(@as(u32, 1), qc.started_keys);
    }

    // 3. Pre-aborted agent, parallel, pipeline, and child workflow never invoke callbacks.
    {
        var cancel: Cancel = .{};
        cancel.set();
        const Guard = struct {
            invoked: bool = false,
            resolved: bool = false,
            fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, _: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.invoked = true;
            }
            fn resolve(ctx: ?*anyopaque, _: types.ChildRequest, _: types.ResolveHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.resolved = true;
            }
        };
        for ([_][]const u8{
            "return await agent({ prompt: 'must not start' });",
            "return await parallel([() => log('parallel continued')]);",
            "return await pipeline([1], () => log('pipeline continued'));",
            "return await workflow('must-not-resolve');",
        }) |body| {
            var g: Guard = .{};
            const run = try runSync(t.rt, .{
                .cancel = &cancel,
                .invoke_agent = .{ .ctx = &g, .func = Guard.invoke },
                .resolve_workflow = .{ .ctx = &g, .func = Guard.resolve },
                .script_body = body,
            });
            defer run.deinit();
            try std.testing.expectEqualStrings("Workflow aborted", run.result.error_message.?);
            try std.testing.expectEqual(@as(usize, 0), run.result.logs.len);
            try std.testing.expect(!g.invoked);
            try std.testing.expect(!g.resolved);
        }
    }
}

test "workflow runtime: agent cap, budget enforcement, and journal cache hit" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    // Agent cap.
    {
        const Ok = struct {
            fn invoke(_: ?*anyopaque, inv: types.AgentInvocation, h: types.AgentHandle) void {
                h.complete(.{ .result = .{ .content = inv.request.prompt, .state = .done } });
            }
        };
        const run = try runSync(t.rt, .{
            .max_agents = 1,
            .invoke_agent = .{ .func = Ok.invoke },
            .script_body = "await agent({ prompt: 'first' }); return await agent({ prompt: 'second' });",
        });
        defer run.deinit();
        try std.testing.expect(std.mem.find(u8, run.result.error_message.?, "Workflow agent limit exceeded (1)") != null);
        try std.testing.expectEqual(@as(usize, 1), run.result.agent_count);
        try std.testing.expectEqualStrings("agent_limit_exceeded", run.result.error_telemetry.?.error_code);
    }

    // Budget exhausted.
    {
        const BudgetCtx = struct {
            called: bool = false,
            fn spent(_: ?*anyopaque) f64 {
                return 10;
            }
            fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, _: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.called = true;
            }
        };
        var bc: BudgetCtx = .{};
        const run = try runSync(t.rt, .{
            .budget = .{ .total = 10, .spent = BudgetCtx.spent },
            .invoke_agent = .{ .ctx = &bc, .func = BudgetCtx.invoke },
            .script_body = "return await agent({ prompt: 'over budget' });",
        });
        defer run.deinit();
        try std.testing.expect(std.mem.find(u8, run.result.error_message.?, "Workflow budget exceeded") != null);
        try std.testing.expectEqual(@as(usize, 0), run.result.agent_count);
        try std.testing.expectEqualStrings("budget_exceeded", run.result.error_telemetry.?.error_code);
        try std.testing.expect(!bc.called);
    }

    // Journal cached hit skips live invokeAgent and appendStarted/appendResult.
    {
        const CacheCtx = struct {
            invoked: bool = false,
            appended: bool = false,
            fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, _: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.invoked = true;
            }
            fn nextCached(_: ?*anyopaque, _: Allocator, _: types.JournalKeyInput) Allocator.Error!types.JournalCacheHit {
                return .{
                    .key = "cache-key",
                    .result = .{ .content = "cached result", .state = .done, .cached = true },
                };
            }
            fn appendStarted(ctx: ?*anyopaque, _: []const u8, _: ?[]const u8) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.appended = true;
            }
            fn appendResult(ctx: ?*anyopaque, _: []const u8, _: types.AgentResult, _: ?[]const u8) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.appended = true;
            }
        };
        var cc: CacheCtx = .{};
        const run = try runSync(t.rt, .{
            .invoke_agent = .{ .ctx = &cc, .func = CacheCtx.invoke },
            .journal = .{
                .ctx = &cc,
                .next_cached_result = CacheCtx.nextCached,
                .append_started = CacheCtx.appendStarted,
                .append_result = CacheCtx.appendResult,
            },
            .script_body = "return await agent({ prompt: 'cached' });",
        });
        defer run.deinit();
        try std.testing.expect(run.result.error_message == null);
        try std.testing.expectEqualStrings("cached result", run.result.result.value.string);
        try std.testing.expect(!cc.invoked);
        try std.testing.expect(!cc.appended);
    }
}

test "workflow runtime: async out-of-order fakes, concurrency cap, and real Runtime timers" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    const AsyncCtx = struct {
        const Self = @This();
        rt: *Runtime,
        active: usize = 0,
        max_active: usize = 0,

        const Job = struct {
            self: *Self,
            prompt: []const u8,
            handle: types.AgentHandle,
        };

        fn invoke(ctx: ?*anyopaque, inv: types.AgentInvocation, h: types.AgentHandle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.active += 1;
            self.max_active = @max(self.max_active, self.active);
            // Complete out of order: 'a' takes 25ms, 'b' takes 5ms, 'c' takes 15ms, 'd' takes 2ms.
            const delay: u64 = if (std.mem.eql(u8, inv.request.prompt, "a"))
                25
            else if (std.mem.eql(u8, inv.request.prompt, "b"))
                5
            else if (std.mem.eql(u8, inv.request.prompt, "c"))
                15
            else
                2;
            const job = self.rt.gpa.create(Job) catch return;
            job.* = .{ .self = self, .prompt = inv.request.prompt, .handle = h };
            _ = self.rt.after(delay, .{ .ctx = job, .func = onFinish }) catch {
                self.rt.gpa.destroy(job);
            };
        }

        fn onFinish(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
            const job: *Job = @ptrCast(@alignCast(ctx.?));
            defer rt.gpa.destroy(job);
            job.self.active -= 1;
            job.handle.complete(.{ .result = .{ .content = job.prompt, .state = .done } });
        }
    };

    var ac: AsyncCtx = .{ .rt = t.rt };
    const run = try runSync(t.rt, .{
        .max_concurrency = 2,
        .invoke_agent = .{ .ctx = &ac, .func = AsyncCtx.invoke },
        .script_body =
        \\const waited = await new Promise((resolve) => {
        \\  const dead = setTimeout(() => log('cancelled timer'), 5);
        \\  clearTimeout(dead);
        \\  setTimeout((a, b) => resolve(a + b), 5, 'ok', '!');
        \\});
        \\const res = await parallel([
        \\  () => agent({ prompt: 'a' }),
        \\  () => agent({ prompt: 'b' }),
        \\  () => agent({ prompt: 'c' }),
        \\  () => agent({ prompt: 'd' }),
        \\]);
        \\// Timer left behind after return must be cleared automatically.
        \\setTimeout(() => log('late timer'), 10);
        \\return { waited, res };
        ,
    });
    defer run.deinit();

    try std.testing.expect(run.result.error_message == null);
    try std.testing.expect(ac.max_active <= 2);
    try std.testing.expectEqualStrings("ok!", json.str(run.result.result.value, "waited"));
    const items = json.arr(run.result.result.value, "res");
    try std.testing.expectEqual(@as(usize, 4), items.len);
    try std.testing.expectEqualStrings("a", items[0].string);
    try std.testing.expectEqualStrings("b", items[1].string);
    try std.testing.expectEqualStrings("c", items[2].string);
    try std.testing.expectEqualStrings("d", items[3].string);
    try std.testing.expectEqual(@as(usize, 0), run.result.logs.len);
}

test "workflow runtime: child workflows, nesting limit, failure propagation, and abort during resolve" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. One child workflow inherits runtime APIs and restores parent phase.
    {
        const ChildCtx = struct {
            child_phase_seen: ?[]const u8 = null,
            after_phase_seen: ?[]const u8 = null,
            fn invoke(ctx: ?*anyopaque, inv: types.AgentInvocation, h: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                if (std.mem.eql(u8, inv.request.prompt, "inspect child")) {
                    self.child_phase_seen = inv.phase_title;
                } else {
                    self.after_phase_seen = inv.phase_title;
                }
                h.complete(.{ .result = .{ .content = inv.request.prompt, .state = .done } });
            }
            fn resolve(_: ?*anyopaque, req: types.ChildRequest, h: types.ResolveHandle) void {
                if (std.mem.eql(u8, req.name orelse "", "child-review")) {
                    h.complete(.{ .ok = .{
                        .meta = .{
                            .name = "child-review",
                            .description = "Review child",
                            .phases = &.{.{ .title = "Child phase" }},
                        },
                        .script_body = "log('child started'); return await agent({ prompt: args.prompt });",
                    } });
                } else {
                    h.complete(.{ .err = "unknown workflow" });
                }
            }
        };
        var cc: ChildCtx = .{};
        const args_val = try json.parse(arena, "{\"prompt\":\"inspect child\"}");
        const run = try runSync(t.rt, .{
            .args = .{ .value = args_val },
            .invoke_agent = .{ .ctx = &cc, .func = ChildCtx.invoke },
            .resolve_workflow = .{ .ctx = &cc, .func = ChildCtx.resolve },
            .script_body =
            \\phase('Parent');
            \\const c = await workflow('child-review', args);
            \\const after = await agent('after child');
            \\let missingErr = '';
            \\try { await workflow('missing'); } catch (e) { missingErr = e.message; }
            \\return { c, after, missingErr };
            ,
        });
        defer run.deinit();

        try std.testing.expect(run.result.error_message == null);
        try std.testing.expectEqual(@as(usize, 2), run.result.agent_count);
        try std.testing.expectEqualStrings("inspect child", json.str(run.result.result.value, "c"));
        try std.testing.expectEqualStrings("after child", json.str(run.result.result.value, "after"));
        try std.testing.expectEqualStrings("unknown workflow", json.str(run.result.result.value, "missingErr"));
        try std.testing.expectEqualStrings("child-review", cc.child_phase_seen.?);
        try std.testing.expectEqualStrings("Parent", cc.after_phase_seen.?);
        try std.testing.expectEqualStrings("child started", run.result.logs[0]);
    }

    // 2. Rejects workflow nesting beyond one child level.
    {
        const NestCtx = struct {
            fn resolve(_: ?*anyopaque, req: types.ChildRequest, h: types.ResolveHandle) void {
                h.complete(.{ .ok = .{
                    .meta = .{ .name = req.name orelse "child", .description = "Child" },
                    .script_body = "return await workflow('grandchild');",
                } });
            }
        };
        const run = try runSync(t.rt, .{
            .resolve_workflow = .{ .func = NestCtx.resolve },
            .script_body = "return await workflow('child');",
        });
        defer run.deinit();
        try std.testing.expect(std.mem.find(u8, run.result.error_message.?, "workflow() nesting is limited to one child level") != null);
        try std.testing.expectEqualStrings("nested_workflow_invalid", run.result.error_telemetry.?.error_code);
    }

    // 3. Propagates uncaught child agent failures.
    {
        const FailCtx = struct {
            fn resolve(_: ?*anyopaque, _: types.ChildRequest, h: types.ResolveHandle) void {
                h.complete(.{ .ok = .{
                    .meta = .{ .name = "child-failure", .description = "Fail" },
                    .script_body = "return await agent({ name: 'child-worker', prompt: 'fail' });",
                } });
            }
            fn invoke(_: ?*anyopaque, _: types.AgentInvocation, h: types.AgentHandle) void {
                h.complete(.{ .result = .{ .content = "child failed", .state = .@"error" } });
            }
        };
        const run = try runSync(t.rt, .{
            .resolve_workflow = .{ .func = FailCtx.resolve },
            .invoke_agent = .{ .func = FailCtx.invoke },
            .script_body = "return await workflow('child-failure');",
        });
        defer run.deinit();
        try std.testing.expect(std.mem.find(u8, run.result.error_message.?, "child failed") != null);
        try std.testing.expect(std.mem.find(u8, run.result.failures[0], "agent[1] child-worker failed") != null);
    }

    // 4. Abort while child resolveWorkflow never answers: zero leaks and late resolve ignored.
    {
        var cancel: Cancel = .{};
        const HangResolve = struct {
            handle: ?types.ResolveHandle = null,
            fn resolve(ctx: ?*anyopaque, _: types.ChildRequest, h: types.ResolveHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.handle = h;
            }
        };
        var hr: HangResolve = .{};
        var cap: DoneCapture = .{};
        const run = try WorkflowRun.start(t.rt, .{
            .cancel = &cancel,
            .resolve_workflow = .{ .ctx = &hr, .func = HangResolve.resolve },
            .script_body = "return await workflow('slow-child');",
        }, cap.callback());
        defer run.deinit();

        try std.testing.expect(hr.handle != null);
        cancel.set();
        run.abort();
        try std.testing.expect(cap.done);
        try std.testing.expectEqualStrings("Workflow aborted", cap.result.error_message.?);
        // Late resolve must be ignored safely.
        hr.handle.?.complete(.{ .err = "late resolve error" });
    }
}

test "workflow runtime: stops infinite sync loops and OOM without leaks" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    const r1 = try runSync(t.rt, .{
        .sync_timeout_ms = 25,
        .script_body = "while (true) {}",
    });
    defer r1.deinit();
    try std.testing.expect(r1.result.error_message != null);
    try std.testing.expect(std.mem.find(u8, r1.result.error_message.?, "timed out") != null);

    const r2 = try runSync(t.rt, .{
        .memory_limit_bytes = 2 * 1024 * 1024,
        .script_body = "const a = []; while (true) { a.push('x'.repeat(1024)); }",
    });
    defer r2.deinit();
    try std.testing.expect(r2.result.error_message != null);
    try std.testing.expect(r2.result.error_message.?.len > 0);
    try std.testing.expect(std.mem.find(u8, r2.result.error_message.?, "out of memory") != null);
}

test "workflow runtime: clears timers on completion and ignores late answers after stall" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    // 1. Timer left behind after script completion never fires.
    {
        var clock = FakeClock.init(std.testing.allocator);
        defer clock.deinit();
        var cap: DoneCapture = .{};
        const run = try WorkflowRun.start(t.rt, .{
            .scheduler = clock.scheduler(),
            .script_body = "setTimeout(() => log('late timer'), 10); return 'done';",
        }, cap.callback());
        defer run.deinit();

        try std.testing.expect(cap.done);
        try std.testing.expectEqualStrings("done", cap.result.result.value.string);
        clock.advance(50);
        try std.testing.expectEqual(@as(usize, 0), run.result.logs.len);
    }

    // 2. Late completion from a stalled first attempt is ignored and does not interfere with attempt 2.
    {
        var clock = FakeClock.init(std.testing.allocator);
        defer clock.deinit();
        const LateCtx = struct {
            attempt1: ?types.AgentHandle = null,
            attempt2: ?types.AgentHandle = null,
            calls: u32 = 0,
            fn invoke(ctx: ?*anyopaque, _: types.AgentInvocation, h: types.AgentHandle) void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.calls += 1;
                if (self.calls == 1) self.attempt1 = h else self.attempt2 = h;
            }
        };
        var lc: LateCtx = .{};
        var cap: DoneCapture = .{};
        const run = try WorkflowRun.start(t.rt, .{
            .scheduler = clock.scheduler(),
            .invoke_agent = .{ .ctx = &lc, .func = LateCtx.invoke },
            .script_body = "return await agent({ prompt: 'flaky', stallMs: 10 });",
        }, cap.callback());
        defer run.deinit();

        try std.testing.expectEqual(@as(u32, 1), lc.calls);
        clock.advance(10); // Attempt 1 stalls; attempt 2 starts.
        try std.testing.expectEqual(@as(u32, 2), lc.calls);
        try std.testing.expect(!cap.done);

        // Stalled attempt 1 answers late: must be ignored!
        lc.attempt1.?.complete(.{ .result = .{ .content = "stale-attempt-1", .state = .done } });
        try std.testing.expect(!cap.done);

        // Attempt 2 completes: wins!
        lc.attempt2.?.complete(.{ .result = .{ .content = "fresh-attempt-2", .state = .done } });
        try std.testing.expect(cap.done);
        try std.testing.expectEqualStrings("fresh-attempt-2", cap.result.result.value.string);
    }
}

test "workflow runtime: stops microtask spin, huge sparse arrays, non-finite clearTimeout, and timer-abort UAF" {
    const t: Runtime.Testing = try .init();
    defer t.deinit();

    // 1. Infinite microtask loop times out instead of hanging forever.
    {
        const run = try runSync(t.rt, .{
            .sync_timeout_ms = 25,
            .script_body =
            \\function spin() { return Promise.resolve().then(spin); }
            \\return await spin();
            ,
        });
        defer run.deinit();
        try std.testing.expect(run.result.error_message != null);
        try std.testing.expect(std.mem.find(u8, run.result.error_message.?, "timed out") != null);
    }

    // 2. Huge sparse array is rejected by conversion cap instead of exhausting host memory.
    {
        const run = try runSync(t.rt, .{
            .script_body = "const a = []; a.length = 1_000_000_000; return a;",
        });
        defer run.deinit();
        try std.testing.expect(run.result.error_message != null);
        try std.testing.expect(std.mem.find(u8, run.result.error_message.?, "size limit") != null);
    }

    // 3. clearTimeout with Infinity / huge numbers does not panic.
    {
        const run = try runSync(t.rt, .{
            .script_body = "clearTimeout(Infinity); clearTimeout(1e30); clearTimeout(-5); clearTimeout(NaN); return 'ok';",
        });
        defer run.deinit();
        try std.testing.expect(run.result.error_message == null);
        try std.testing.expectEqualStrings("ok", run.result.result.value.string);
    }

    // 4. Cancel observed inside a firing JS timer aborts cleanly without UAF or leaks.
    {
        var clock = FakeClock.init(std.testing.allocator);
        defer clock.deinit();
        var cancel: Cancel = .{};
        var cap: DoneCapture = .{};
        const run = try WorkflowRun.start(t.rt, .{
            .scheduler = clock.scheduler(),
            .cancel = &cancel,
            .script_body = "return await new Promise((resolve) => setTimeout(() => resolve('late'), 10));",
        }, cap.callback());
        defer run.deinit();

        cancel.set();
        clock.advance(10);
        try std.testing.expect(cap.done);
        try std.testing.expectEqualStrings("Workflow aborted", cap.result.error_message.?);
    }

    // 5. Direct runtime execution still rejects `with` via strict mode.
    {
        const run = try runSync(t.rt, .{
            .script_body = "with ({}) { return 1; }",
        });
        defer run.deinit();
        try std.testing.expect(run.result.error_message != null);
    }
}
