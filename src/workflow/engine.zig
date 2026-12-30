//! Thin Zig wrapper over quickjs-ng.
//!
//! This is the only file in zoder that imports `quickjs.h`. Each workflow
//! script execution gets its own `JSRuntime` and `JSContext` with memory and
//! stack limits, an interrupt handler for cancellation and synchronous slice
//! timeouts, no `eval`/`Function`/`import()`, and JSON <-> JS conversion.

const std = @import("std");
const builtin = @import("builtin");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const Cancel = @import("../runtime/Cancel.zig");

const c = @import("quickjs_c");

const Allocator = std.mem.Allocator;

fn jsMkVal(tag: c_int, val: i32) c.JSValue {
    if (@typeInfo(c.JSValue) == .@"struct") {
        return .{ .u = .{ .uint64 = @as(u32, @bitCast(val)) }, .tag = tag };
    } else {
        return (@as(u64, @bitCast(@as(i64, tag))) << 32) | @as(u32, @bitCast(val));
    }
}

const js_null = jsMkVal(c.JS_TAG_NULL, 0);
const js_undefined = jsMkVal(c.JS_TAG_UNDEFINED, 0);
const js_exception = jsMkVal(c.JS_TAG_EXCEPTION, 0);

fn jsBool(b: bool) c.JSValue {
    return jsMkVal(c.JS_TAG_BOOL, @intFromBool(b));
}

pub const Engine = @This();

/// Default synchronous JS slice limit: 2 seconds (well below QC's 30 s) so a
/// runaway loop cannot block zoder's single main thread for long.
pub const default_sync_timeout_ms: u64 = 2_000;
pub const default_memory_limit_bytes: usize = 64 * 1024 * 1024;
pub const default_stack_limit_bytes: usize = 1 * 1024 * 1024;

const max_convert_depth: usize = 256;
const max_convert_nodes: usize = 262_144;

pub const ClockFn = *const fn (ctx: ?*anyopaque) i64;

pub const Config = struct {
    memory_limit_bytes: usize = default_memory_limit_bytes,
    stack_limit_bytes: usize = default_stack_limit_bytes,
    sync_timeout_ms: u64 = default_sync_timeout_ms,
    cancel: ?*const Cancel = null,
    now_ms: ?ClockFn = null,
    now_ctx: ?*anyopaque = null,
    io: ?std.Io = null,
    abort_on_leaks: bool = builtin.is_test,
};

/// Opaque wrapper over a QuickJS value handle. Owned values must be freed with
/// `Engine.freeVal` before `Engine.deinit`.
pub const Val = struct {
    raw: c.JSValue,
};

/// Resolving capability of a JS Promise. Call `resolvePromise`, `rejectPromise`,
/// or `freePromise` exactly once before `Engine.deinit`.
pub const Promise = struct {
    resolve: Val,
    reject: Val,
    settled: bool = false,
};

pub const PromisePair = struct {
    promise: Val,
    handle: Promise,
};

pub const JsonValue = union(enum) {
    undefined,
    value: json.Value,
};

pub const ErrorKind = enum {
    @"error",
    type_error,
    range_error,
    syntax_error,
    eval_error,
};

pub const HostError = struct {
    kind: ErrorKind = .@"error",
    name: ?[]const u8 = null,
    message: []const u8,
};

pub const HostResult = union(enum) {
    ok: Val,
    err: HostError,
};

pub const HostCallback = *const fn (
    engine: *Engine,
    ctx: ?*anyopaque,
    args: []const Val,
) HostResult;

pub const ErrorDetail = struct {
    name: []const u8,
    message: []const u8,
    code: ?[]const u8 = null,
    /// 1-based line number when extracted from a stack or syntax error.
    line: ?usize = null,
    /// 0-based column offset when extracted from a stack or syntax error.
    column: ?usize = null,
    is_oom: bool = false,
    is_canceled: bool = false,
    is_sync_timeout: bool = false,
};

pub const EvalOutcome = union(enum) {
    ok: Val,
    err: ErrorDetail,
};

const InterruptReason = enum {
    none,
    canceled,
    sync_timeout,
};

const ClosureRecord = struct {
    engine: *Engine,
    cb: HostCallback,
    ctx: ?*anyopaque,
};

const AllocHeader = struct {
    size: usize,
    _pad: usize = 0,
};

comptime {
    std.debug.assert(@sizeOf(AllocHeader) == 16);
    std.debug.assert(@alignOf(AllocHeader) <= 16);
}

gpa: Allocator,
rt: *c.JSRuntime,
ctx: *c.JSContext,
cancel: ?*const Cancel,
sync_timeout_ms: u64,
now_ms_fn: ?ClockFn,
now_ctx: ?*anyopaque,
io: ?std.Io,
slice_active: bool = false,
slice_start_ms: i64 = 0,
interrupted_by: InterruptReason = .none,
/// Stays set: the rejection of a script is only seen in a later slice.
oom_hit: bool = false,
/// Checked here and not by JS_SetMemoryLimit, which does not tell `oom_hit`:
/// without memory for an Error object, scripts fail with a plain `null`.
memory_limit: usize = 0,
allocated: usize = 0,
aborted: bool = false,

const malloc_funcs: c.JSMallocFunctions = .{
    .js_calloc = jsCalloc,
    .js_malloc = jsMalloc,
    .js_free = jsFree,
    .js_realloc = jsRealloc,
    .js_malloc_usable_size = jsMallocUsableSize,
};

const dynamic_code_hooks: c.JSDynamicCodeHooks = .{
    .get_code_for_eval = null,
    .ensure_can_compile = ensureCanCompile,
};

pub fn init(gpa: Allocator, cfg: Config) error{ OutOfMemory, InitFailed }!*Engine {
    const e = try gpa.create(Engine);
    errdefer gpa.destroy(e);
    e.* = .{
        .gpa = gpa,
        .rt = undefined,
        .ctx = undefined,
        .cancel = cfg.cancel,
        .sync_timeout_ms = cfg.sync_timeout_ms,
        .now_ms_fn = cfg.now_ms,
        .now_ctx = cfg.now_ctx,
        .io = cfg.io,
    };

    const rt = c.JS_NewRuntime2(&malloc_funcs, e) orelse return error.OutOfMemory;
    errdefer c.JS_FreeRuntime(rt);
    e.rt = rt;

    if (cfg.abort_on_leaks) {
        c.JS_SetDumpFlags(rt, c.JS_ABORT_ON_LEAKS);
    }
    e.memory_limit = cfg.memory_limit_bytes;
    if (cfg.stack_limit_bytes > 0) {
        c.JS_SetMaxStackSize(rt, cfg.stack_limit_bytes);
    }
    c.JS_SetCanBlock(rt, false);
    c.JS_SetRuntimeOpaque(rt, e);
    c.JS_SetInterruptHandler(rt, interruptHandler, e);
    c.JS_SetDynamicCodeHooks(rt, &dynamic_code_hooks, e);
    c.JS_SetDynamicImportFunc(rt, rejectDynamicImport, e);

    const ctx = c.JS_NewContextRaw(rt) orelse return error.OutOfMemory;
    errdefer c.JS_FreeContext(ctx);
    e.ctx = ctx;
    c.JS_SetContextOpaque(ctx, e);

    // Install standard ECMAScript intrinsics without `performance` (no extra clock)
    // and without any quickjs-libc host APIs.
    if (c.JS_AddIntrinsicBaseObjects(ctx) != 0 or
        c.JS_AddIntrinsicDate(ctx) != 0 or
        c.JS_AddIntrinsicEval(ctx) != 0 or
        c.JS_AddIntrinsicRegExp(ctx) != 0 or
        c.JS_AddIntrinsicJSON(ctx) != 0 or
        c.JS_AddIntrinsicProxy(ctx) != 0 or
        c.JS_AddIntrinsicMapSet(ctx) != 0 or
        c.JS_AddIntrinsicTypedArrays(ctx) != 0 or
        c.JS_AddIntrinsicPromise(ctx) != 0 or
        c.JS_AddIntrinsicWeakRef(ctx) != 0 or
        c.JS_AddIntrinsicAToB(ctx) != 0)
    {
        return error.InitFailed;
    }

    return e;
}

pub fn deinit(e: *Engine) void {
    const gpa = e.gpa;
    c.JS_FreeContext(e.ctx);
    c.JS_FreeRuntime(e.rt);
    gpa.destroy(e);
}

pub fn markAborted(e: *Engine) void {
    e.aborted = true;
}

fn nowMs(e: *const Engine) i64 {
    if (e.now_ms_fn) |f| return f(e.now_ctx);
    if (e.io) |io| return util.monoMs(io);
    return 0;
}

fn beginSlice(e: *Engine) void {
    e.interrupted_by = .none;
    e.slice_start_ms = e.nowMs();
    e.slice_active = true;
}

fn endSlice(e: *Engine) void {
    e.slice_active = false;
}

fn dupeZ(arena: Allocator, s: []const u8) Allocator.Error![:0]u8 {
    const buf = try arena.alloc(u8, s.len + 1);
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

/// Evaluates `code` in the global scope. On `.ok`, caller owns the returned `Val`.
pub fn evalScript(e: *Engine, arena: Allocator, code: []const u8, filename: [:0]const u8, strict: bool) Allocator.Error!EvalOutcome {
    const z = try dupeZ(arena, code);
    e.beginSlice();
    defer e.endSlice();
    var flags: c_int = c.JS_EVAL_TYPE_GLOBAL;
    if (strict) flags |= c.JS_EVAL_FLAG_STRICT;
    const val = c.JS_Eval(e.ctx, z.ptr, code.len, filename.ptr, flags);
    if (c.JS_IsException(val)) {
        return .{ .err = try e.takeException(arena, filename) };
    }
    return .{ .ok = .{ .raw = val } };
}

/// Compiles `code` without executing it and returns null if syntactically valid.
pub fn checkSyntax(e: *Engine, arena: Allocator, code: []const u8, filename: [:0]const u8, strict: bool) Allocator.Error!?ErrorDetail {
    const z = try dupeZ(arena, code);
    e.beginSlice();
    defer e.endSlice();
    var flags: c_int = c.JS_EVAL_TYPE_GLOBAL | c.JS_EVAL_FLAG_COMPILE_ONLY;
    if (strict) flags |= c.JS_EVAL_FLAG_STRICT;
    const val = c.JS_Eval(e.ctx, z.ptr, code.len, filename.ptr, flags);
    if (c.JS_IsException(val)) {
        return try e.takeException(arena, filename);
    }
    c.JS_FreeValue(e.ctx, val);
    return null;
}

/// Executes all queued microtasks (Promise reactions, etc.) until empty or error.
pub fn drainJobs(e: *Engine, arena: Allocator) Allocator.Error!?ErrorDetail {
    e.beginSlice();
    defer e.endSlice();
    while (c.JS_IsJobPending(e.rt)) {
        if (e.aborted or (e.cancel != null and e.cancel.?.requested())) {
            e.interrupted_by = .canceled;
            return try e.takeException(arena, "workflow.js");
        }
        if (e.sync_timeout_ms > 0 and e.nowMs() - e.slice_start_ms >= @as(i64, @intCast(e.sync_timeout_ms))) {
            e.interrupted_by = .sync_timeout;
            return try e.takeException(arena, "workflow.js");
        }
        var pctx: ?*c.JSContext = null;
        const rc = c.JS_ExecutePendingJob(e.rt, &pctx);
        if (rc < 0) {
            return try e.takeException(arena, "workflow.js");
        }
        if (rc == 0) break;
    }
    return null;
}

pub fn hasPendingJobs(e: *const Engine) bool {
    return c.JS_IsJobPending(e.rt);
}

/// Calls a JS function with `args` and `undefined` as `this`. Caller owns return `Val` on `.ok`.
pub fn callFn(e: *Engine, arena: Allocator, func: Val, args: []const Val) Allocator.Error!EvalOutcome {
    e.beginSlice();
    defer e.endSlice();
    const raw_args = try arena.alloc(c.JSValue, args.len);
    for (args, 0..) |a, i| raw_args[i] = a.raw;
    const res = c.JS_Call(
        e.ctx,
        func.raw,
        js_undefined,
        @intCast(raw_args.len),
        if (raw_args.len > 0) raw_args.ptr else null,
    );
    if (c.JS_IsException(res)) {
        return .{ .err = try e.takeException(arena, "workflow.js") };
    }
    return .{ .ok = .{ .raw = res } };
}

/// Calls a JS function without managing the slice clock (for re-entrant calls from host code).
pub fn callFnNested(e: *Engine, arena: Allocator, func: Val, args: []const Val) Allocator.Error!EvalOutcome {
    const raw_args = try arena.alloc(c.JSValue, args.len);
    for (args, 0..) |a, i| raw_args[i] = a.raw;
    const res = c.JS_Call(
        e.ctx,
        func.raw,
        js_undefined,
        @intCast(raw_args.len),
        if (raw_args.len > 0) raw_args.ptr else null,
    );
    if (c.JS_IsException(res)) {
        return .{ .err = try e.takeException(arena, "workflow.js") };
    }
    return .{ .ok = .{ .raw = res } };
}

/// Attaches `.then(on_fulfill, on_reject)` to a JS Promise value.
pub fn attachPromiseHandlers(
    e: *Engine,
    promise: Val,
    on_fulfill: HostCallback,
    on_reject: HostCallback,
    ctx: ?*anyopaque,
) error{ OutOfMemory, Failed }!void {
    const f_val = try e.newHostFn("__onFulfill", on_fulfill, ctx);
    defer e.freeVal(f_val);
    const r_val = try e.newHostFn("__onReject", on_reject, ctx);
    defer e.freeVal(r_val);
    const chained = c.JS_PromiseThen(e.ctx, promise.raw, f_val.raw, r_val.raw);
    if (c.JS_IsException(chained)) {
        const exc = c.JS_GetException(e.ctx);
        c.JS_FreeValue(e.ctx, exc);
        return error.Failed;
    }
    c.JS_PromiseMarkAsHandled(e.ctx, chained);
    c.JS_FreeValue(e.ctx, chained);
}

pub fn newPromise(e: *Engine) error{OutOfMemory}!PromisePair {
    var funcs: [2]c.JSValue = .{ js_undefined, js_undefined };
    const promise = c.JS_NewPromiseCapability(e.ctx, &funcs);
    if (c.JS_IsException(promise)) {
        const exc = c.JS_GetException(e.ctx);
        c.JS_FreeValue(e.ctx, exc);
        return error.OutOfMemory;
    }
    return .{
        .promise = .{ .raw = promise },
        .handle = .{
            .resolve = .{ .raw = funcs[0] },
            .reject = .{ .raw = funcs[1] },
        },
    };
}

/// Returns a Promise that will never settle and leaks no host references.
pub fn newUnsettledPromise(e: *Engine) error{OutOfMemory}!Val {
    var pair = try e.newPromise();
    e.freePromise(&pair.handle);
    return pair.promise;
}

pub fn resolvePromise(e: *Engine, arena: Allocator, p: *Promise, val: Val) Allocator.Error!?ErrorDetail {
    return e.resolvePromiseInner(arena, p, val, false);
}

pub fn resolvePromiseNested(e: *Engine, arena: Allocator, p: *Promise, val: Val) Allocator.Error!?ErrorDetail {
    return e.resolvePromiseInner(arena, p, val, true);
}

fn resolvePromiseInner(e: *Engine, arena: Allocator, p: *Promise, val: Val, nested: bool) Allocator.Error!?ErrorDetail {
    if (p.settled) return null;
    p.settled = true;
    defer {
        e.freeVal(p.resolve);
        e.freeVal(p.reject);
        p.resolve = e.newUndefined();
        p.reject = e.newUndefined();
    }
    var arg = [_]Val{val};
    const outcome = if (nested) try e.callFnNested(arena, p.resolve, &arg) else try e.callFn(arena, p.resolve, &arg);
    switch (outcome) {
        .ok => |v| {
            e.freeVal(v);
            return null;
        },
        .err => |err| return err,
    }
}

pub fn rejectPromise(e: *Engine, arena: Allocator, p: *Promise, err: HostError) Allocator.Error!?ErrorDetail {
    return e.rejectPromiseInner(arena, p, err, false);
}

pub fn rejectPromiseNested(e: *Engine, arena: Allocator, p: *Promise, err: HostError) Allocator.Error!?ErrorDetail {
    return e.rejectPromiseInner(arena, p, err, true);
}

fn rejectPromiseInner(e: *Engine, arena: Allocator, p: *Promise, err: HostError, nested: bool) Allocator.Error!?ErrorDetail {
    if (p.settled) return null;
    p.settled = true;
    defer {
        e.freeVal(p.resolve);
        e.freeVal(p.reject);
        p.resolve = e.newUndefined();
        p.reject = e.newUndefined();
    }
    const err_val = e.makeErrorVal(err);
    defer e.freeVal(err_val);
    var arg = [_]Val{err_val};
    const outcome = if (nested) try e.callFnNested(arena, p.reject, &arg) else try e.callFn(arena, p.reject, &arg);
    switch (outcome) {
        .ok => |v| {
            e.freeVal(v);
            return null;
        },
        .err => |call_err| return call_err,
    }
}

pub fn freePromise(e: *Engine, p: *Promise) void {
    if (p.settled) return;
    p.settled = true;
    e.freeVal(p.resolve);
    e.freeVal(p.reject);
    p.resolve = e.newUndefined();
    p.reject = e.newUndefined();
}

pub fn newHostFn(e: *Engine, name: [:0]const u8, cb: HostCallback, ctx: ?*anyopaque) error{OutOfMemory}!Val {
    const rec = try e.gpa.create(ClosureRecord);
    rec.* = .{ .engine = e, .cb = cb, .ctx = ctx };
    const fn_val = c.JS_NewCClosure(e.ctx, hostTrampoline, name.ptr, finalizeClosure, 0, 0, rec);
    if (c.JS_IsException(fn_val)) {
        e.gpa.destroy(rec);
        const exc = c.JS_GetException(e.ctx);
        c.JS_FreeValue(e.ctx, exc);
        return error.OutOfMemory;
    }
    return .{ .raw = fn_val };
}

pub fn setGlobal(e: *Engine, name: [:0]const u8, val: Val) error{OutOfMemory}!void {
    const global = c.JS_GetGlobalObject(e.ctx);
    defer c.JS_FreeValue(e.ctx, global);
    const dup = c.JS_DupValue(e.ctx, val.raw);
    if (c.JS_SetPropertyStr(e.ctx, global, name.ptr, dup) < 0) {
        const exc = c.JS_GetException(e.ctx);
        c.JS_FreeValue(e.ctx, exc);
        return error.OutOfMemory;
    }
}

pub fn setGlobalFn(e: *Engine, name: [:0]const u8, cb: HostCallback, ctx: ?*anyopaque) error{OutOfMemory}!void {
    const fn_val = try e.newHostFn(name, cb, ctx);
    defer e.freeVal(fn_val);
    try e.setGlobal(name, fn_val);
}

pub fn deleteGlobal(e: *Engine, name: [:0]const u8) void {
    const global = c.JS_GetGlobalObject(e.ctx);
    defer c.JS_FreeValue(e.ctx, global);
    const atom = c.JS_NewAtom(e.ctx, name.ptr);
    defer c.JS_FreeAtom(e.ctx, atom);
    _ = c.JS_DeleteProperty(e.ctx, global, atom, 0);
}

// ---- value helpers ----------------------------------------------------------

pub fn freeVal(e: *Engine, v: Val) void {
    c.JS_FreeValue(e.ctx, v.raw);
}

pub fn dupVal(e: *Engine, v: Val) Val {
    return .{ .raw = c.JS_DupValue(e.ctx, v.raw) };
}

pub fn newUndefined(_: *const Engine) Val {
    return .{ .raw = js_undefined };
}

pub fn newNull(_: *const Engine) Val {
    return .{ .raw = js_null };
}

pub fn newBool(_: *const Engine, b: bool) Val {
    return .{ .raw = jsBool(b) };
}

pub fn newInt(e: *Engine, n: i64) Val {
    return .{ .raw = c.JS_NewInt64(e.ctx, n) };
}

pub fn newFloat(e: *Engine, f: f64) Val {
    return .{ .raw = c.JS_NewFloat64(e.ctx, f) };
}

pub fn newString(e: *Engine, s: []const u8) Val {
    return .{ .raw = c.JS_NewStringLen(e.ctx, s.ptr, s.len) };
}

pub fn isUndefined(_: *const Engine, v: Val) bool {
    return c.JS_IsUndefined(v.raw);
}

pub fn isNull(_: *const Engine, v: Val) bool {
    return c.JS_IsNull(v.raw);
}

pub fn isNullOrUndefined(_: *const Engine, v: Val) bool {
    return c.JS_IsNull(v.raw) or c.JS_IsUndefined(v.raw);
}

pub fn isBool(_: *const Engine, v: Val) bool {
    return c.JS_IsBool(v.raw);
}

pub fn isNumber(_: *const Engine, v: Val) bool {
    return c.JS_IsNumber(v.raw);
}

pub fn isString(_: *const Engine, v: Val) bool {
    return c.JS_IsString(v.raw);
}

pub fn isArray(_: *const Engine, v: Val) bool {
    return c.JS_IsArray(v.raw);
}

pub fn isObject(_: *const Engine, v: Val) bool {
    return c.JS_IsObject(v.raw);
}

pub fn isFunction(e: *Engine, v: Val) bool {
    return c.JS_IsFunction(e.ctx, v.raw);
}

pub fn toBool(e: *Engine, v: Val) bool {
    return c.JS_ToBool(e.ctx, v.raw) > 0;
}

pub fn toFloat64(e: *Engine, v: Val) ?f64 {
    var d: f64 = 0;
    if (c.JS_ToFloat64(e.ctx, &d, v.raw) != 0) {
        const exc = c.JS_GetException(e.ctx);
        c.JS_FreeValue(e.ctx, exc);
        return null;
    }
    return d;
}

/// Converts any JS value to string via JS `String(val)` semantics.
pub fn toOwnedString(e: *Engine, arena: Allocator, v: Val) Allocator.Error![]const u8 {
    var len: usize = 0;
    const ptr = c.JS_ToCStringLen(e.ctx, &len, v.raw);
    if (ptr == null) {
        const exc = c.JS_GetException(e.ctx);
        c.JS_FreeValue(e.ctx, exc);
        return "";
    }
    defer c.JS_FreeCString(e.ctx, ptr);
    return arena.dupe(u8, ptr[0..len]);
}

/// Reads an exact JS string value without coercing non-strings.
pub fn toStringExact(e: *Engine, arena: Allocator, v: Val) Allocator.Error!?[]const u8 {
    if (!c.JS_IsString(v.raw)) return null;
    return try e.toOwnedString(arena, v);
}

/// Gets a property on an object. Caller owns returned `Val`.
pub fn getProp(e: *Engine, obj: Val, name: [:0]const u8) Val {
    const v = c.JS_GetPropertyStr(e.ctx, obj.raw, name.ptr);
    if (c.JS_IsException(v)) {
        const exc = c.JS_GetException(e.ctx);
        c.JS_FreeValue(e.ctx, exc);
        return .{ .raw = js_undefined };
    }
    return .{ .raw = v };
}

pub fn arrayLen(e: *Engine, arr: Val) usize {
    if (!c.JS_IsArray(arr.raw)) return 0;
    var len: i64 = 0;
    if (c.JS_GetLength(e.ctx, arr.raw, &len) != 0 or len < 0) {
        const exc = c.JS_GetException(e.ctx);
        c.JS_FreeValue(e.ctx, exc);
        return 0;
    }
    return @intCast(len);
}

pub fn getIndex(e: *Engine, arr: Val, idx: u32) Val {
    const v = c.JS_GetPropertyUint32(e.ctx, arr.raw, idx);
    if (c.JS_IsException(v)) {
        const exc = c.JS_GetException(e.ctx);
        c.JS_FreeValue(e.ctx, exc);
        return .{ .raw = js_undefined };
    }
    return .{ .raw = v };
}

/// Extracts ErrorDetail from an arbitrary JS value (e.g. a Promise rejection reason).
pub fn extractError(e: *Engine, arena: Allocator, val: Val, filename: []const u8) Allocator.Error!ErrorDetail {
    if (e.interrupted_by == .canceled) {
        return .{ .name = "Error", .message = "Workflow aborted", .is_canceled = true };
    }
    if (e.interrupted_by == .sync_timeout) {
        return .{
            .name = "Error",
            .message = try std.fmt.allocPrint(arena, "Script execution timed out after {d}ms", .{e.sync_timeout_ms}),
            .is_sync_timeout = true,
        };
    }
    if (c.JS_IsNull(val.raw) or c.JS_IsUndefined(val.raw)) {
        if (e.oom_hit) {
            return .{ .name = "InternalError", .message = "Script out of memory", .is_oom = true };
        }
        return .{
            .name = "Error",
            .message = if (c.JS_IsNull(val.raw)) "null" else "undefined",
        };
    }

    var name: []const u8 = "Error";
    var message: []const u8 = "";
    var code: ?[]const u8 = null;
    var line: ?usize = null;
    var column: ?usize = null;

    if (c.JS_IsObject(val.raw)) {
        const name_val = c.JS_GetPropertyStr(e.ctx, val.raw, "name");
        defer c.JS_FreeValue(e.ctx, name_val);
        if (c.JS_IsString(name_val)) {
            const s = try e.toOwnedString(arena, .{ .raw = name_val });
            if (s.len > 0) name = s;
        }

        const msg_val = c.JS_GetPropertyStr(e.ctx, val.raw, "message");
        defer c.JS_FreeValue(e.ctx, msg_val);
        if (!c.JS_IsUndefined(msg_val) and !c.JS_IsException(msg_val)) {
            message = try e.toOwnedString(arena, .{ .raw = msg_val });
        } else {
            message = try e.toOwnedString(arena, val);
        }

        const code_val = c.JS_GetPropertyStr(e.ctx, val.raw, "code");
        defer c.JS_FreeValue(e.ctx, code_val);
        if (c.JS_IsString(code_val)) {
            const s = try e.toOwnedString(arena, .{ .raw = code_val });
            if (s.len > 0) code = s;
        }

        const stack_val = c.JS_GetPropertyStr(e.ctx, val.raw, "stack");
        defer c.JS_FreeValue(e.ctx, stack_val);
        if (c.JS_IsString(stack_val)) {
            const stack = try e.toOwnedString(arena, .{ .raw = stack_val });
            const loc = parseStackLocation(stack, filename);
            line = loc.line;
            column = loc.column;
        }
    } else {
        message = try e.toOwnedString(arena, val);
    }

    const is_oom = e.oom_hit or std.mem.eql(u8, message, "out of memory");
    if (is_oom and message.len == 0) {
        message = "Script out of memory";
    }
    return .{
        .name = name,
        .message = message,
        .code = code,
        .line = line,
        .column = column,
        .is_oom = is_oom,
    };
}

// ---- JSON <-> JS conversion -------------------------------------------------

pub fn fromJsonOrUndefined(e: *Engine, v: JsonValue) error{ OutOfMemory, TooDeep }!Val {
    return switch (v) {
        .undefined => e.newUndefined(),
        .value => |jv| e.fromJson(jv),
    };
}

pub fn fromJson(e: *Engine, v: json.Value) error{ OutOfMemory, TooDeep }!Val {
    return e.fromJsonDepth(v, 0);
}

fn fromJsonDepth(e: *Engine, v: json.Value, depth: usize) error{ OutOfMemory, TooDeep }!Val {
    if (depth > max_convert_depth) return error.TooDeep;
    switch (v) {
        .null => return .{ .raw = js_null },
        .bool => |b| return .{ .raw = jsBool(b) },
        .integer => |n| return .{ .raw = c.JS_NewInt64(e.ctx, n) },
        .float => |f| return .{ .raw = c.JS_NewFloat64(e.ctx, f) },
        .number_string => |s| {
            const f = std.fmt.parseFloat(f64, s) catch 0;
            return .{ .raw = c.JS_NewFloat64(e.ctx, f) };
        },
        .string => |s| {
            const js_s = c.JS_NewStringLen(e.ctx, s.ptr, s.len);
            if (c.JS_IsException(js_s)) {
                const exc = c.JS_GetException(e.ctx);
                c.JS_FreeValue(e.ctx, exc);
                return error.OutOfMemory;
            }
            return .{ .raw = js_s };
        },
        .array => |arr| {
            const js_arr = c.JS_NewArray(e.ctx);
            if (c.JS_IsException(js_arr)) {
                const exc = c.JS_GetException(e.ctx);
                c.JS_FreeValue(e.ctx, exc);
                return error.OutOfMemory;
            }
            errdefer c.JS_FreeValue(e.ctx, js_arr);
            for (arr.items, 0..) |item, i| {
                const elem = try e.fromJsonDepth(item, depth + 1);
                if (c.JS_DefinePropertyValueUint32(e.ctx, js_arr, @intCast(i), elem.raw, c.JS_PROP_C_W_E) < 0) {
                    const exc = c.JS_GetException(e.ctx);
                    c.JS_FreeValue(e.ctx, exc);
                    return error.OutOfMemory;
                }
            }
            return .{ .raw = js_arr };
        },
        .object => |obj| {
            const js_obj = c.JS_NewObject(e.ctx);
            if (c.JS_IsException(js_obj)) {
                const exc = c.JS_GetException(e.ctx);
                c.JS_FreeValue(e.ctx, exc);
                return error.OutOfMemory;
            }
            errdefer c.JS_FreeValue(e.ctx, js_obj);
            var it = obj.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                const val = try e.fromJsonDepth(entry.value_ptr.*, depth + 1);
                const atom = c.JS_NewAtomLen(e.ctx, k.ptr, k.len);
                if (atom == c.JS_ATOM_NULL) {
                    c.JS_FreeValue(e.ctx, val.raw);
                    return error.OutOfMemory;
                }
                const rc = c.JS_DefinePropertyValue(e.ctx, js_obj, atom, val.raw, c.JS_PROP_C_W_E);
                c.JS_FreeAtom(e.ctx, atom);
                if (rc < 0) {
                    const exc = c.JS_GetException(e.ctx);
                    c.JS_FreeValue(e.ctx, exc);
                    return error.OutOfMemory;
                }
            }
            return .{ .raw = js_obj };
        },
    }
}

pub fn toJson(e: *Engine, arena: Allocator, v: Val) error{ OutOfMemory, TooDeep, Cyclic, TooLarge }!JsonValue {
    var stack: std.ArrayList(?*anyopaque) = .empty;
    var nodes: usize = 0;
    return e.toJsonDepth(arena, v.raw, 0, &stack, &nodes);
}

fn toJsonDepth(
    e: *Engine,
    arena: Allocator,
    val: c.JSValue,
    depth: usize,
    seen: *std.ArrayList(?*anyopaque),
    nodes: *usize,
) error{ OutOfMemory, TooDeep, Cyclic, TooLarge }!JsonValue {
    if (depth > max_convert_depth) return error.TooDeep;
    nodes.* += 1;
    if (nodes.* > max_convert_nodes) return error.TooLarge;
    if (c.JS_IsUndefined(val)) return .undefined;
    if (c.JS_IsNull(val)) return .{ .value = .null };
    if (c.JS_IsBool(val)) return .{ .value = .{ .bool = c.JS_ToBool(e.ctx, val) > 0 } };
    if (c.JS_IsString(val)) {
        return .{ .value = .{ .string = try e.toOwnedString(arena, .{ .raw = val }) } };
    }
    if (c.JS_IsNumber(val)) {
        var d: f64 = 0;
        if (c.JS_ToFloat64(e.ctx, &d, val) != 0) {
            const exc = c.JS_GetException(e.ctx);
            c.JS_FreeValue(e.ctx, exc);
            return .{ .value = .null };
        }
        if (std.math.isNan(d) or std.math.isInf(d)) return .{ .value = .null };
        const max_safe: f64 = 9007199254740991.0;
        if (@trunc(d) == d and d >= -max_safe and d <= max_safe and !(d == 0.0 and std.math.signbit(d))) {
            return .{ .value = .{ .integer = @intFromFloat(d) } };
        }
        return .{ .value = .{ .float = d } };
    }
    if (c.JS_IsBigInt(val)) {
        var n: i64 = 0;
        if (c.JS_ToBigInt64(e.ctx, &n, val) == 0) {
            return .{ .value = .{ .integer = n } };
        }
        const exc = c.JS_GetException(e.ctx);
        c.JS_FreeValue(e.ctx, exc);
        return .{ .value = .{ .string = try e.toOwnedString(arena, .{ .raw = val }) } };
    }
    if (c.JS_IsFunction(e.ctx, val) or c.JS_IsSymbol(val)) {
        return .undefined;
    }
    if (!c.JS_IsObject(val)) {
        return .undefined;
    }

    const ptr = c.JS_VALUE_GET_PTR(val);
    for (seen.items) |p| {
        if (p == ptr) return error.Cyclic;
    }
    try seen.append(arena, ptr);
    defer _ = seen.pop();

    if (c.JS_IsArray(val)) {
        var len: i64 = 0;
        if (c.JS_GetLength(e.ctx, val, &len) != 0 or len < 0) {
            const exc = c.JS_GetException(e.ctx);
            c.JS_FreeValue(e.ctx, exc);
            return .{ .value = .{ .array = json.Array.init(arena) } };
        }
        if (len > @as(i64, @intCast(max_convert_nodes)) or nodes.* + @as(usize, @intCast(len)) > max_convert_nodes) {
            return error.TooLarge;
        }
        const count: u32 = @intCast(len);
        var out = json.Array.init(arena);
        try out.ensureTotalCapacity(@min(count, 1024));
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const elem = c.JS_GetPropertyUint32(e.ctx, val, i);
            if (c.JS_IsException(elem)) {
                const exc = c.JS_GetException(e.ctx);
                c.JS_FreeValue(e.ctx, exc);
                try out.append(.null);
                continue;
            }
            defer c.JS_FreeValue(e.ctx, elem);
            const conv = try e.toJsonDepth(arena, elem, depth + 1, seen, nodes);
            try out.append(switch (conv) {
                .undefined => .null,
                .value => |jv| jv,
            });
        }
        return .{ .value = .{ .array = out } };
    }

    // Plain object (own enumerable string properties).
    var ptab: [*c]c.JSPropertyEnum = null;
    var plen: u32 = 0;
    if (c.JS_GetOwnPropertyNames(e.ctx, &ptab, &plen, val, c.JS_GPN_STRING_MASK | c.JS_GPN_ENUM_ONLY) != 0) {
        const exc = c.JS_GetException(e.ctx);
        c.JS_FreeValue(e.ctx, exc);
        return .{ .value = .{ .object = .empty } };
    }
    defer c.JS_FreePropertyEnum(e.ctx, ptab, plen);

    var map: json.ObjectMap = .empty;
    var i: u32 = 0;
    while (i < plen) : (i += 1) {
        const atom = ptab[i].atom;
        const prop = c.JS_GetProperty(e.ctx, val, atom);
        if (c.JS_IsException(prop)) {
            const exc = c.JS_GetException(e.ctx);
            c.JS_FreeValue(e.ctx, exc);
            continue;
        }
        defer c.JS_FreeValue(e.ctx, prop);
        const conv = try e.toJsonDepth(arena, prop, depth + 1, seen, nodes);
        switch (conv) {
            .undefined => continue, // JSON.stringify omits undefined/function/symbol properties
            .value => |jv| {
                const key_c = c.JS_AtomToCString(e.ctx, atom);
                if (key_c == null) continue;
                defer c.JS_FreeCString(e.ctx, key_c);
                const key = try arena.dupe(u8, std.mem.span(key_c));
                try map.put(arena, key, jv);
            },
        }
    }
    return .{ .value = .{ .object = map } };
}

// ---- internal C callbacks and error helpers ---------------------------------

fn takeException(e: *Engine, arena: Allocator, filename: []const u8) Allocator.Error!ErrorDetail {
    const exc = c.JS_GetException(e.ctx);
    defer c.JS_FreeValue(e.ctx, exc);
    if (e.interrupted_by == .canceled) {
        return .{ .name = "Error", .message = "Workflow aborted", .is_canceled = true };
    }
    if (e.interrupted_by == .sync_timeout) {
        return .{
            .name = "Error",
            .message = try std.fmt.allocPrint(arena, "Script execution timed out after {d}ms", .{e.sync_timeout_ms}),
            .is_sync_timeout = true,
        };
    }
    if (c.JS_IsNull(exc) or c.JS_IsUndefined(exc)) {
        return .{ .name = "InternalError", .message = "Script out of memory", .is_oom = true };
    }
    return e.extractError(arena, .{ .raw = exc }, filename);
}

fn makeErrorVal(e: *Engine, err: HostError) Val {
    const msg = err.message;
    const raw = switch (err.kind) {
        .type_error => blk: {
            _ = c.JS_ThrowTypeError(e.ctx, "%.*s", @as(c_int, @intCast(msg.len)), msg.ptr);
            break :blk c.JS_GetException(e.ctx);
        },
        .range_error => blk: {
            _ = c.JS_ThrowRangeError(e.ctx, "%.*s", @as(c_int, @intCast(msg.len)), msg.ptr);
            break :blk c.JS_GetException(e.ctx);
        },
        .syntax_error => blk: {
            _ = c.JS_ThrowSyntaxError(e.ctx, "%.*s", @as(c_int, @intCast(msg.len)), msg.ptr);
            break :blk c.JS_GetException(e.ctx);
        },
        .eval_error, .@"error" => blk: {
            const obj = c.JS_NewError(e.ctx);
            if (!c.JS_IsException(obj)) {
                const msg_v = c.JS_NewStringLen(e.ctx, msg.ptr, msg.len);
                _ = c.JS_DefinePropertyValueStr(e.ctx, obj, "message", msg_v, c.JS_PROP_WRITABLE | c.JS_PROP_CONFIGURABLE);
                const err_name: ?[]const u8 = err.name orelse if (err.kind == .eval_error) "EvalError" else null;
                if (err_name) |n| {
                    const name_v = c.JS_NewStringLen(e.ctx, n.ptr, n.len);
                    _ = c.JS_DefinePropertyValueStr(e.ctx, obj, "name", name_v, c.JS_PROP_WRITABLE | c.JS_PROP_CONFIGURABLE);
                }
            }
            break :blk obj;
        },
    };
    if (err.name) |n| {
        if (err.kind != .@"error" and err.kind != .eval_error and c.JS_IsObject(raw)) {
            const name_v = c.JS_NewStringLen(e.ctx, n.ptr, n.len);
            _ = c.JS_DefinePropertyValueStr(e.ctx, raw, "name", name_v, c.JS_PROP_WRITABLE | c.JS_PROP_CONFIGURABLE);
        }
    }
    return .{ .raw = raw };
}

fn hostTrampoline(
    _: ?*c.JSContext,
    _: c.JSValueConst,
    argc: c_int,
    argv: [*c]c.JSValueConst,
    _: c_int,
    opaque_ptr: ?*anyopaque,
) callconv(.c) c.JSValue {
    const rec: *ClosureRecord = @ptrCast(@alignCast(opaque_ptr.?));
    const e = rec.engine;
    var stack_buf: [16]Val = undefined;
    const count: usize = if (argc > 0) @intCast(argc) else 0;
    var heap_args: ?[]Val = null;
    defer if (heap_args) |ha| e.gpa.free(ha);
    const args: []Val = if (count <= stack_buf.len)
        stack_buf[0..count]
    else blk: {
        heap_args = e.gpa.alloc(Val, count) catch return c.JS_ThrowOutOfMemory(e.ctx);
        break :blk heap_args.?;
    };
    for (0..count) |i| args[i] = .{ .raw = argv[i] };

    return switch (rec.cb(e, rec.ctx, args)) {
        .ok => |v| v.raw,
        .err => |err| c.JS_Throw(e.ctx, e.makeErrorVal(err).raw),
    };
}

fn finalizeClosure(opaque_ptr: ?*anyopaque) callconv(.c) void {
    const rec: *ClosureRecord = @ptrCast(@alignCast(opaque_ptr orelse return));
    rec.engine.gpa.destroy(rec);
}

fn interruptHandler(_: ?*c.JSContext, opaque_ptr: ?*anyopaque) callconv(.c) c_int {
    const e: *Engine = @ptrCast(@alignCast(opaque_ptr orelse return 0));
    if (e.aborted or (e.cancel != null and e.cancel.?.requested())) {
        e.interrupted_by = .canceled;
        return 1;
    }
    if (e.slice_active and e.sync_timeout_ms > 0) {
        const elapsed = e.nowMs() - e.slice_start_ms;
        if (elapsed >= @as(i64, @intCast(e.sync_timeout_ms))) {
            e.interrupted_by = .sync_timeout;
            return 1;
        }
    }
    return 0;
}

fn ensureCanCompile(
    ctx: ?*c.JSContext,
    _: [*c]const c.JSCompileInfo,
    opaque_ptr: ?*anyopaque,
) callconv(.c) c_int {
    const e: *Engine = @ptrCast(@alignCast(opaque_ptr.?));
    const err_val = e.makeErrorVal(.{
        .kind = .eval_error,
        .name = "EvalError",
        .message = "Code generation from strings disallowed for this context",
    });
    _ = c.JS_Throw(ctx, err_val.raw);
    return -1;
}

fn rejectDynamicImport(
    ctx: ?*c.JSContext,
    _: [*c]const u8,
    _: [*c]const u8,
    token: c.JSValue,
    _: c.JSValueConst,
    opaque_ptr: ?*anyopaque,
) callconv(.c) void {
    const e: *Engine = @ptrCast(@alignCast(opaque_ptr.?));
    const err_val = e.makeErrorVal(.{
        .kind = .@"error",
        .message = "dynamic import() is unavailable in workflow scripts",
    });
    _ = c.JS_FinishDynamicImport(ctx, token, js_exception, err_val.raw);
}

const StackLoc = struct { line: ?usize = null, column: ?usize = null };

fn parseStackLocation(stack: []const u8, filename: []const u8) StackLoc {
    var it = std.mem.splitScalar(u8, stack, '\n');
    while (it.next()) |raw_line| {
        const idx = std.mem.find(u8, raw_line, filename) orelse continue;
        const after = raw_line[idx + filename.len ..];
        if (after.len < 2 or after[0] != ':') continue;
        const rest = after[1..];
        const colon = std.mem.findScalar(u8, rest, ':');
        const line_str = if (colon) |pos| rest[0..pos] else std.mem.trimEnd(u8, rest, " )\r");
        const line_num = std.fmt.parseInt(usize, line_str, 10) catch continue;
        var col_num: ?usize = null;
        if (colon) |pos| {
            var end = pos + 1;
            while (end < rest.len and std.ascii.isDigit(rest[end])) : (end += 1) {}
            if (end > pos + 1) {
                const raw_col = std.fmt.parseInt(usize, rest[pos + 1 .. end], 10) catch 0;
                col_num = if (raw_col > 0) raw_col - 1 else 0;
            }
        }
        return .{ .line = line_num, .column = col_num };
    }
    return .{};
}

// ---- JSMallocFunctions backed by Zig Allocator ------------------------------

fn jsMalloc(opaque_ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    const e: *Engine = @ptrCast(@alignCast(opaque_ptr.?));
    if (size == 0) return null;
    if (size > std.math.maxInt(usize) - @sizeOf(AllocHeader)) {
        e.oom_hit = true;
        return null;
    }
    const total = @sizeOf(AllocHeader) + size;
    if (e.memory_limit > 0 and total > e.memory_limit -| e.allocated) {
        e.oom_hit = true;
        return null;
    }
    const raw = e.gpa.alignedAlloc(u8, .@"16", total) catch {
        e.oom_hit = true;
        return null;
    };
    const hdr: *AllocHeader = @ptrCast(@alignCast(raw.ptr));
    hdr.* = .{ .size = size };
    e.allocated += total;
    return raw.ptr + @sizeOf(AllocHeader);
}

fn jsCalloc(opaque_ptr: ?*anyopaque, count: usize, size: usize) callconv(.c) ?*anyopaque {
    const e: *Engine = @ptrCast(@alignCast(opaque_ptr.?));
    if (count == 0 or size == 0) return null;
    const len = std.math.mul(usize, count, size) catch {
        e.oom_hit = true;
        return null;
    };
    const ptr = jsMalloc(opaque_ptr, len) orelse return null;
    const bytes: [*]u8 = @ptrCast(ptr);
    @memset(bytes[0..len], 0);
    return ptr;
}

fn jsFree(opaque_ptr: ?*anyopaque, ptr: ?*anyopaque) callconv(.c) void {
    const p = ptr orelse return;
    const e: *Engine = @ptrCast(@alignCast(opaque_ptr.?));
    const base: [*]align(16) u8 = @ptrCast(@alignCast(@as([*]u8, @ptrCast(p)) - @sizeOf(AllocHeader)));
    const hdr: *const AllocHeader = @ptrCast(base);
    const total = @sizeOf(AllocHeader) + hdr.size;
    e.allocated -= total;
    e.gpa.free(base[0..total]);
}

fn jsRealloc(opaque_ptr: ?*anyopaque, ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    const p = ptr orelse return jsMalloc(opaque_ptr, size);
    if (size == 0) {
        jsFree(opaque_ptr, p);
        return null;
    }
    const old_size = jsMallocUsableSize(p);
    if (size == old_size) return p;
    // The old block goes away, so only the difference counts.
    const e: *Engine = @ptrCast(@alignCast(opaque_ptr.?));
    const old_total = @sizeOf(AllocHeader) + old_size;
    e.allocated -= old_total;
    const new_ptr = jsMalloc(opaque_ptr, size);
    e.allocated += old_total;
    if (new_ptr == null) return null;
    const copy_len = @min(old_size, size);
    const dst: [*]u8 = @ptrCast(new_ptr.?);
    const src: [*]const u8 = @ptrCast(p);
    @memcpy(dst[0..copy_len], src[0..copy_len]);
    jsFree(opaque_ptr, p);
    return new_ptr;
}

fn jsMallocUsableSize(ptr: ?*const anyopaque) callconv(.c) usize {
    const p = ptr orelse return 0;
    const base: [*]align(16) const u8 = @ptrCast(@alignCast(@as([*]const u8, @ptrCast(p)) - @sizeOf(AllocHeader)));
    const hdr: *const AllocHeader = @ptrCast(base);
    return hdr.size;
}

// ---- bounded ECMA-262 RegExp runner (for JSON Schema pattern / format) ------

pub const RegExpTestResult = enum {
    matched,
    no_match,
    invalid_pattern,
    timeout,
    @"error",
};

/// Lightweight, bounded ECMA-262 regular expression runner backed by QuickJS
/// `libregexp`. Enforces a deterministic interrupt poll cap (each poll fires
/// every 10,000 regex VM steps in `libregexp`) plus memory and stack caps so
/// pathological patterns cannot run forever.
pub const RegExpRunner = struct {
    rt: *c.JSRuntime,
    ctx: *c.JSContext,
    regexp_ctor: c.JSValue,
    polls: u32 = 0,
    max_polls: u32 = default_max_polls,
    timed_out: bool = false,

    /// 200 polls = ~2,000,000 `libregexp` VM steps; finishes ReDoS in milliseconds
    /// without tripping on normal inputs.
    pub const default_max_polls: u32 = 200;

    pub fn init(max_polls: u32) error{ OutOfMemory, InitFailed }!RegExpRunner {
        const rt = c.JS_NewRuntime() orelse return error.OutOfMemory;
        errdefer c.JS_FreeRuntime(rt);
        if (builtin.is_test) {
            c.JS_SetDumpFlags(rt, c.JS_ABORT_ON_LEAKS);
        }
        c.JS_SetMemoryLimit(rt, 8 * 1024 * 1024);
        c.JS_SetMaxStackSize(rt, 256 * 1024);
        c.JS_SetCanBlock(rt, false);

        const ctx = c.JS_NewContextRaw(rt) orelse return error.OutOfMemory;
        errdefer c.JS_FreeContext(ctx);
        if (c.JS_AddIntrinsicBaseObjects(ctx) != 0) return error.InitFailed;
        c.JS_AddIntrinsicRegExpCompiler(ctx);
        if (c.JS_AddIntrinsicRegExp(ctx) != 0) return error.InitFailed;

        const global = c.JS_GetGlobalObject(ctx);
        defer c.JS_FreeValue(ctx, global);
        const ctor = c.JS_GetPropertyStr(ctx, global, "RegExp");
        if (c.JS_IsException(ctor) or !c.JS_IsFunction(ctx, ctor)) {
            if (c.JS_IsException(ctor)) {
                const exc = c.JS_GetException(ctx);
                c.JS_FreeValue(ctx, exc);
            } else {
                c.JS_FreeValue(ctx, ctor);
            }
            return error.InitFailed;
        }
        return .{
            .rt = rt,
            .ctx = ctx,
            .regexp_ctor = ctor,
            .max_polls = max_polls,
        };
    }

    pub fn deinit(self: *RegExpRunner) void {
        c.JS_SetInterruptHandler(self.rt, null, null);
        c.JS_FreeValue(self.ctx, self.regexp_ctor);
        c.JS_FreeContext(self.ctx);
        c.JS_FreeRuntime(self.rt);
        self.* = undefined;
    }

    fn compile(self: *RegExpRunner, pattern: []const u8, flags: []const u8) ?c.JSValue {
        self.polls = 0;
        self.timed_out = false;
        c.JS_SetInterruptHandler(self.rt, regexInterruptHandler, self);
        defer c.JS_SetInterruptHandler(self.rt, null, null);

        const pat_v = c.JS_NewStringLen(self.ctx, pattern.ptr, pattern.len);
        if (c.JS_IsException(pat_v)) {
            const exc = c.JS_GetException(self.ctx);
            c.JS_FreeValue(self.ctx, exc);
            return null;
        }
        defer c.JS_FreeValue(self.ctx, pat_v);

        const flags_v = c.JS_NewStringLen(self.ctx, flags.ptr, flags.len);
        if (c.JS_IsException(flags_v)) {
            const exc = c.JS_GetException(self.ctx);
            c.JS_FreeValue(self.ctx, exc);
            return null;
        }
        defer c.JS_FreeValue(self.ctx, flags_v);

        var argv = [_]c.JSValueConst{ pat_v, flags_v };
        const re = c.JS_CallConstructor(self.ctx, self.regexp_ctor, 2, &argv);
        if (c.JS_IsException(re)) {
            const exc = c.JS_GetException(self.ctx);
            c.JS_FreeValue(self.ctx, exc);
            return null;
        }
        return re;
    }

    pub fn isValidPattern(self: *RegExpRunner, pattern: []const u8, flags: []const u8) bool {
        const re = self.compile(pattern, flags) orelse return false;
        c.JS_FreeValue(self.ctx, re);
        return true;
    }

    pub fn testMatch(self: *RegExpRunner, pattern: []const u8, flags: []const u8, input: []const u8) RegExpTestResult {
        const re = self.compile(pattern, flags) orelse {
            return if (self.timed_out) .timeout else .invalid_pattern;
        };
        defer c.JS_FreeValue(self.ctx, re);

        self.polls = 0;
        self.timed_out = false;
        c.JS_SetInterruptHandler(self.rt, regexInterruptHandler, self);
        defer c.JS_SetInterruptHandler(self.rt, null, null);

        const test_fn = c.JS_GetPropertyStr(self.ctx, re, "test");
        if (c.JS_IsException(test_fn)) {
            const exc = c.JS_GetException(self.ctx);
            c.JS_FreeValue(self.ctx, exc);
            return .@"error";
        }
        defer c.JS_FreeValue(self.ctx, test_fn);

        const str_v = c.JS_NewStringLen(self.ctx, input.ptr, input.len);
        if (c.JS_IsException(str_v)) {
            const exc = c.JS_GetException(self.ctx);
            c.JS_FreeValue(self.ctx, exc);
            return .@"error";
        }
        defer c.JS_FreeValue(self.ctx, str_v);

        var argv = [_]c.JSValueConst{str_v};
        const res = c.JS_Call(self.ctx, test_fn, re, 1, &argv);
        if (c.JS_IsException(res)) {
            const exc = c.JS_GetException(self.ctx);
            c.JS_FreeValue(self.ctx, exc);
            return if (self.timed_out) .timeout else .@"error";
        }
        defer c.JS_FreeValue(self.ctx, res);
        return if (c.JS_ToBool(self.ctx, res) > 0) .matched else .no_match;
    }

    fn regexInterruptHandler(_: ?*c.JSContext, opaque_ptr: ?*anyopaque) callconv(.c) c_int {
        const self: *RegExpRunner = @ptrCast(@alignCast(opaque_ptr orelse return 0));
        self.polls +|= 1;
        if (self.max_polls > 0 and self.polls > self.max_polls) {
            self.timed_out = true;
            return 1;
        }
        return 0;
    }
};

// ---- tests ------------------------------------------------------------------

test "workflow engine: evaluates js and round-trips JSON values without leaks" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const eng = try Engine.init(std.testing.allocator, .{ .io = std.testing.io });
    defer eng.deinit();

    const input = try json.parse(arena,
        \\{"name":"zoder","count":42,"ratio":3.5,"ok":true,"empty":null,"items":[1,"two",{"nested":false}]}
    );
    const js_in = try eng.fromJson(input);
    defer eng.freeVal(js_in);
    try eng.setGlobal("input", js_in);

    const out = try eng.evalScript(arena, "({ echoed: input, doubled: input.count * 2, missing: undefined })", "test.js", false);
    switch (out) {
        .err => |err| {
            std.debug.print("unexpected error: {s}\n", .{err.message});
            return error.TestUnexpectedResult;
        },
        .ok => |val| {
            defer eng.freeVal(val);
            const conv = try eng.toJson(arena, val);
            try std.testing.expect(conv == .value);
            try std.testing.expectEqual(@as(i64, 84), json.int(conv.value, "doubled"));
            try std.testing.expect(json.get(conv.value, "missing") == null);
            const echoed = json.get(conv.value, "echoed").?;
            try std.testing.expectEqualStrings("zoder", json.str(echoed, "name"));
        },
    }
}

test "workflow engine: blocks eval, Function, and dynamic import" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const eng = try Engine.init(std.testing.allocator, .{ .io = std.testing.io });
    defer eng.deinit();

    for ([_][]const u8{
        "eval('1 + 1')",
        "(0, eval)('1 + 1')",
        "new Function('return 1')()",
        "(function(){}).constructor('return 1')()",
        "(async function(){}).constructor('return 1')()",
    }) |src| {
        const res = try eng.evalScript(arena, src, "test.js", false);
        switch (res) {
            .ok => |v| {
                eng.freeVal(v);
                return error.TestUnexpectedResult;
            },
            .err => |err| {
                try std.testing.expect(std.mem.find(u8, err.message, "Code generation from strings disallowed") != null);
            },
        }
    }

    // Dynamic import() returns a rejected promise with the expected message.
    const Capture = struct {
        msg: []const u8 = "",
        arena: Allocator,
        fn onReject(e: *Engine, ctx: ?*anyopaque, args: []const Val) HostResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (args.len > 0) {
                const detail = e.extractError(self.arena, args[0], "test.js") catch return .{ .ok = e.newUndefined() };
                self.msg = detail.message;
            }
            return .{ .ok = e.newUndefined() };
        }
        fn onFulfill(e: *Engine, _: ?*anyopaque, _: []const Val) HostResult {
            return .{ .ok = e.newUndefined() };
        }
    };
    var cap: Capture = .{ .arena = arena };
    const imp = try eng.evalScript(arena, "import('node:fs')", "test.js", false);
    switch (imp) {
        .err => return error.TestUnexpectedResult,
        .ok => |p| {
            defer eng.freeVal(p);
            try eng.attachPromiseHandlers(p, Capture.onFulfill, Capture.onReject, &cap);
        },
    }
    try std.testing.expect((try eng.drainJobs(arena)) == null);
    try std.testing.expect(std.mem.find(u8, cap.msg, "dynamic import() is unavailable") != null);
}

test "workflow engine: stops endless loops on sync timeout and cancel" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Sync timeout interrupts endless loop.
    {
        const eng = try Engine.init(std.testing.allocator, .{
            .io = std.testing.io,
            .sync_timeout_ms = 25,
        });
        defer eng.deinit();
        const res = try eng.evalScript(arena, "while (true) {}", "loop.js", false);
        switch (res) {
            .ok => |v| {
                eng.freeVal(v);
                return error.TestUnexpectedResult;
            },
            .err => |err| {
                try std.testing.expect(err.is_sync_timeout);
                try std.testing.expect(std.mem.find(u8, err.message, "timed out") != null);
            },
        }
    }

    // Pre-set cancel interrupts immediately.
    {
        var cancel: Cancel = .{};
        cancel.set();
        const eng = try Engine.init(std.testing.allocator, .{
            .io = std.testing.io,
            .cancel = &cancel,
            .sync_timeout_ms = 5_000,
        });
        defer eng.deinit();
        const res = try eng.evalScript(arena, "while (true) {}", "loop.js", false);
        switch (res) {
            .ok => |v| {
                eng.freeVal(v);
                return error.TestUnexpectedResult;
            },
            .err => |err| {
                try std.testing.expect(err.is_canceled);
                try std.testing.expectEqualStrings("Workflow aborted", err.message);
            },
        }
    }
}

test "workflow engine: stops memory exhaustion with a clear error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const eng = try Engine.init(std.testing.allocator, .{
        .io = std.testing.io,
        .memory_limit_bytes = 2 * 1024 * 1024,
    });
    defer eng.deinit();

    const res = try eng.evalScript(arena, "const a = []; while (true) { a.push('x'.repeat(1024)); }", "oom.js", false);
    switch (res) {
        .ok => |v| {
            eng.freeVal(v);
            return error.TestUnexpectedResult;
        },
        .err => |err| {
            try std.testing.expect(err.is_oom);
            try std.testing.expect(err.message.len > 0);
            try std.testing.expect(!std.mem.eql(u8, err.message, "null"));
        },
    }
}

test "workflow engine: stops deep recursion with stack limit" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const eng = try Engine.init(std.testing.allocator, .{
        .io = std.testing.io,
        .stack_limit_bytes = 256 * 1024,
    });
    defer eng.deinit();

    const res = try eng.evalScript(arena, "function f() { return f(); } f();", "stack.js", false);
    switch (res) {
        .ok => |v| {
            eng.freeVal(v);
            return error.TestUnexpectedResult;
        },
        .err => |err| {
            try std.testing.expect(std.mem.find(u8, err.message, "stack") != null);
        },
    }
}

test "workflow engine: checkSyntax reports line and column" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const eng = try Engine.init(std.testing.allocator, .{ .io = std.testing.io });
    defer eng.deinit();

    const err = (try eng.checkSyntax(arena, "const ok = 1;\nconst bad: number = 2;\n", "workflow.js", true)).?;
    try std.testing.expectEqual(@as(?usize, 2), err.line);
    try std.testing.expect(err.column != null);
    try std.testing.expectEqualStrings("SyntaxError", err.name);
}

test "workflow engine: RegExpRunner supports ECMA-262 unicode regexes and stops ReDoS" {
    var runner = try RegExpRunner.init(RegExpRunner.default_max_polls);
    defer runner.deinit();

    try std.testing.expectEqual(RegExpTestResult.matched, runner.testMatch("^[a-z]+$", "u", "hello"));
    try std.testing.expectEqual(RegExpTestResult.no_match, runner.testMatch("^[a-z]+$", "u", "123"));
    try std.testing.expectEqual(RegExpTestResult.matched, runner.testMatch("^\\p{L}+$" , "u", "你好café"));
    try std.testing.expectEqual(RegExpTestResult.matched, runner.testMatch("^(?=.*\\d)[a-z\\d]+$", "u", "abc1"));
    try std.testing.expectEqual(RegExpTestResult.no_match, runner.testMatch("^\\d+$", "u", "٠١٢")); // ECMA-262 \d is ASCII
    try std.testing.expectEqual(RegExpTestResult.invalid_pattern, runner.testMatch("[unclosed", "u", "a"));
    try std.testing.expect(runner.isValidPattern("^[a-z]+$", "u"));
    try std.testing.expect(!runner.isValidPattern("[unclosed", "u"));

    // Catastrophic backtracking must terminate with .timeout instead of hanging.
    const evil_input = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa!";
    try std.testing.expectEqual(RegExpTestResult.timeout, runner.testMatch("^(a+)+$", "u", evil_input));
}
