//! The `StructuredOutput` tool injected into workflow subagents when `agent()`
//! is called with `{ schema }`.
//!
//! Follows qodercli's `workflows/workflow-structured-output-tool.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const schema_validator = @import("../tools/schema.zig");
const Allocator = std.mem.Allocator;

pub const tool_name = "StructuredOutput";
pub const default_max_retries: u32 = 5;
pub const max_retries_env = "MAX_STRUCTURED_OUTPUT_RETRIES";

pub const description =
    "Return the structured output requested by the workflow. You MUST call this tool exactly once successfully. If validation fails, read the error and call this tool again with a corrected shape.";

pub fn resolveMaxRetries(env: *const std.process.Environ.Map) u32 {
    const raw = util.trimSpace(util.getenv(env, max_retries_env));
    if (raw.len == 0) return default_max_retries;
    const parsed = std.fmt.parseInt(u53, raw, 10) catch return default_max_retries;
    if (parsed == 0) return default_max_retries;
    return std.math.cast(u32, parsed) orelse default_max_retries;
}

pub const Holder = struct {
    arena: Allocator,
    max_retries: u32,
    result: ?json.Value = null,
    attempt_count: u32 = 0,
    failed_call_count: u32 = 0,
    last_input: ?json.Value = null,
    retry_cap_exceeded: bool = false,

    pub fn retryCapMessage(self: *const Holder, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(
            a,
            "agent({{schema}}): StructuredOutput retry cap ({d}) exceeded — {d} failed calls with no valid output",
            .{ self.max_retries, self.failed_call_count },
        );
    }
};

pub const ToolOptions = struct {
    description: []const u8 = description,
    /// When true (workflow mode), enforce `Holder.max_retries` and end the turn
    /// once the retry cap is exceeded. When false (agent hook mode), validation
    /// errors return normally so the model can retry within `maxTurns`.
    enforce_retry_cap: bool = true,
};

const Context = struct {
    holder: *Holder,
    schema: json.Value,
    enforce_retry_cap: bool,
};

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .permission_target = permissionTarget,
    .run = run,
};

pub fn tool(arena: Allocator, holder: *Holder, schema: json.Value) Allocator.Error!c.Tool {
    return toolWithOptions(arena, holder, schema, .{});
}

pub fn toolWithOptions(arena: Allocator, holder: *Holder, schema: json.Value, opts: ToolOptions) Allocator.Error!c.Tool {
    const ctx = try arena.create(Context);
    ctx.* = .{
        .holder = holder,
        .schema = try json.clone(arena, schema),
        .enforce_retry_cap = opts.enforce_retry_cap,
    };
    return .{
        .ptr = ctx,
        .spec = .{
            .name = tool_name,
            .description = opts.description,
            .input_schema = ctx.schema,
        },
        // Skip generic executor parameter validation so `run` can count retries
        // and enforce `max_retries` (matching QC `validateToolParams() { return null }`).
        .validation_schema = .null,
        .vtable = &vtable,
    };
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = true, .concurrency_safe = false };
}

fn validate(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
    return null;
}

fn permissionTarget(_: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = tool_name, .kind = .none, .default = .allow };
}

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const ctx: *Context = @ptrCast(@alignCast(ptr));
    const res: c.ToolResult = execute(ctx, call) catch .{
        .content = .{ .string = "Error: Out of memory" },
        .is_error = true,
    };
    cont.func(cont.ctx, call.scope.rt, &res);
}

fn execute(ctx: *Context, call: *c.ToolCall) Allocator.Error!c.ToolResult {
    const h = ctx.holder;
    const a = call.arena;
    if (ctx.enforce_retry_cap and h.retry_cap_exceeded) {
        return retryCapResult(a, h, null);
    }

    h.attempt_count += 1;
    var input = try json.clone(a, call.input);
    h.last_input = try json.clone(h.arena, input);

    if (try schema_validator.validate(a, ctx.schema, &input)) |val_err| {
        h.failed_call_count += 1;
        if (ctx.enforce_retry_cap and h.result == null and h.failed_call_count >= h.max_retries) {
            h.retry_cap_exceeded = true;
            return retryCapResult(a, h, val_err);
        }
        const message = try std.fmt.allocPrint(a, "Structured output validation failed: {s}", .{val_err});
        const content = try std.fmt.allocPrint(a, "Error: {s}", .{message});
        return .{
            .content = .{ .string = content },
            .is_error = true,
            .error_message = message,
            .structured = try json.object(a, .{ .validationError = val_err }),
        };
    }

    h.result = try json.clone(h.arena, input);
    return .{
        .content = .{ .string = "Structured output recorded successfully." },
        .structured = input,
        .ends_turn = true,
    };
}

fn retryCapResult(a: Allocator, h: *const Holder, val_err: ?[]const u8) Allocator.Error!c.ToolResult {
    const message = try h.retryCapMessage(a);
    const content = try std.fmt.allocPrint(a, "Error: {s}", .{message});
    var st = json.emptyObject();
    if (val_err) |ve| try json.put(a, &st, "validationError", .{ .string = ve });
    try json.put(a, &st, "retryCapExceeded", .{ .bool = true });
    try json.put(a, &st, "failedCallCount", .{ .integer = @intCast(h.failed_call_count) });
    return .{
        .content = .{ .string = content },
        .is_error = true,
        .error_message = message,
        .structured = st,
        .ends_turn = true,
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "workflow structured output: validation, retries, cap, and success" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(@as(u32, 5), resolveMaxRetries(&env));
    try env.put(max_retries_env, "2");
    try testing.expectEqual(@as(u32, 2), resolveMaxRetries(&env));
    try env.put(max_retries_env, "0");
    try testing.expectEqual(@as(u32, 5), resolveMaxRetries(&env));

    const schema = try json.parse(a, "{\"type\":\"object\",\"required\":[\"ok\"],\"properties\":{\"ok\":{\"type\":\"boolean\"}}}");
    var holder: Holder = .{ .arena = a, .max_retries = 2 };
    const t = try tool(a, &holder, schema);
    const ctx: *Context = @ptrCast(@alignCast(t.ptr));

    var call1: c.ToolCall = .{ .scope = undefined, .id = "1", .name = tool_name, .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = undefined };
    const r1 = try execute(ctx, &call1);
    try testing.expect(r1.is_error and !r1.ends_turn);
    try testing.expectEqual(@as(u32, 1), holder.failed_call_count);

    var call2: c.ToolCall = .{ .scope = undefined, .id = "2", .name = tool_name, .input = try json.parse(a, "{\"ok\":true}"), .message_uuid = undefined, .arena = a, .cancel = undefined };
    const r2 = try execute(ctx, &call2);
    try testing.expect(!r2.is_error and r2.ends_turn);
    try testing.expect(holder.result != null);
    try testing.expect(json.boolean(holder.result.?, "ok"));

    // Exceeding retry cap sets ends_turn = true.
    var holder2: Holder = .{ .arena = a, .max_retries = 2 };
    const t2 = try tool(a, &holder2, schema);
    const ctx2: *Context = @ptrCast(@alignCast(t2.ptr));
    const f1 = try execute(ctx2, &call1);
    try testing.expect(f1.is_error and !f1.ends_turn);
    const f2 = try execute(ctx2, &call1);
    try testing.expect(f2.is_error and f2.ends_turn);
    try testing.expect(holder2.retry_cap_exceeded);
}
