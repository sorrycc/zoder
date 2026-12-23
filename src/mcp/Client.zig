//! One MCP server inside the SDK host: the handshake, its tools, and calls to
//! them. Phase 4 adds other transports and everything else of the protocol.
//! Main thread only.

const Client = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const names = @import("names.zig");
const sdk = @import("sdk.zig");
const Allocator = std.mem.Allocator;

pub const Status = enum { pending, connecting, connected, disconnected, auth_required, blocked, disabled };

const protocol_version = "2025-06-18";
const connect_timeout_ms = 30_000;
const max_tools = 1000;
/// In UTF-16 units.
const max_description = 4096;

pub const ToolInfo = struct {
    client: *Client,
    /// What the server calls it.
    original: []const u8,
    /// What the model calls it.
    name: []const u8,
    /// What permission rules call it, whatever name the host prefers.
    qualified: []const u8,
    description: []const u8,
    schema: json.Value,
    annotations: json.Value,
    read_only: bool,
};

rt: *c.Runtime,
/// Owns everything below.
arena: std.heap.ArenaAllocator,
name: []const u8,
bridge: sdk.SdkBridge,
status: Status = .pending,
/// Why it is not connected.
problem: []const u8 = "",
tools: []ToolInfo = &.{},
/// Names the host prefers, by original name.
overrides: json.Value = .null,
next_id: i64 = 1,
deadline_ms: i64 = 0,
on_connected: c.Runtime.Cont = .{},

pub fn create(rt: *c.Runtime, name: []const u8, bridge: sdk.SdkBridge) Allocator.Error!*Client {
    const x = try rt.gpa.create(Client);
    errdefer rt.gpa.destroy(x);
    x.* = .{ .rt = rt, .arena = .init(rt.gpa), .name = "", .bridge = bridge };
    errdefer x.arena.deinit();
    x.name = try x.arena.allocator().dupe(u8, name);
    return x;
}

/// No request may be open.
pub fn destroy(x: *Client) void {
    x.arena.deinit();
    x.rt.gpa.destroy(x);
}

/// Runs the handshake and reads the tools. `cont` runs once, whether it worked
/// or not; `status` tells.
pub fn connect(x: *Client, cont: c.Runtime.Cont) void {
    x.status = .connecting;
    x.on_connected = cont;
    x.deadline_ms = util.monoMs(x.rt.io) + connect_timeout_ms;
    x.step("initialize", .{
        .protocolVersion = protocol_version,
        .capabilities = json.emptyObject(),
        .clientInfo = .{ .name = "qodercli-zig", .version = "1.0.0" },
    }, onInitialized);
}

fn finish(x: *Client, problem: ?[]const u8) void {
    x.status = if (problem == null) .connected else .disconnected;
    if (problem) |p| x.problem = x.arena.allocator().dupe(u8, util.cutUtf8(p, 2048)) catch "Out of memory";
    x.rt.complete(x.on_connected, .{ .ok = problem == null });
}

const Handler = fn (*Client, json.Value) Allocator.Error!void;

/// One request of the handshake.
fn step(x: *Client, method: []const u8, params: anytype, comptime next: Handler) void {
    var arena: std.heap.ArenaAllocator = .init(x.rt.gpa);
    defer arena.deinit();
    const id = x.next_id;
    x.next_id += 1;
    const message = json.object(arena.allocator(), .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }) catch return x.finish("Out of memory");
    x.bridge.request(x.bridge.ptr, x.name, message, null, x.timeLeft(), .{ .ctx = x, .func = struct {
        fn on(ctx: *anyopaque, _: *c.Runtime, r: sdk.Reply) void {
            const client: *Client = @ptrCast(@alignCast(ctx));
            var result: json.Value = .null;
            if (failure(r, &result)) |text| return client.finish(text);
            next(client, result) catch client.finish("Out of memory");
        }
    }.on });
}

fn timeLeft(x: *Client) u64 {
    return @intCast(@max(1, x.deadline_ms - util.monoMs(x.rt.io)));
}

/// Finds the result in a reply, or returns why there is none.
fn failure(r: sdk.Reply, result: *json.Value) ?[]const u8 {
    const m = switch (r) {
        .failed => |f| return f.text,
        .message => |m| m,
    };
    if (json.get(m, "error")) |e| if (e != .null) return json.strOr(e, "message", "The MCP server reported an error");
    result.* = json.get(m, "result") orelse return "The MCP server sent no result";
    return null;
}

fn onInitialized(x: *Client, _: json.Value) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(x.rt.gpa);
    defer arena.deinit();
    const note = try json.object(arena.allocator(), .{ .jsonrpc = "2.0", .method = "notifications/initialized" });
    // The host answers even this; the answer says nothing.
    x.bridge.request(x.bridge.ptr, x.name, note, null, x.timeLeft(), .{ .ctx = x, .func = struct {
        fn on(ctx: *anyopaque, _: *c.Runtime, r: sdk.Reply) void {
            const client: *Client = @ptrCast(@alignCast(ctx));
            if (r == .failed) return client.finish(r.failed.text);
            client.step("tools/list", json.emptyObject(), onTools);
        }
    }.on });
}

fn onTools(x: *Client, result: json.Value) Allocator.Error!void {
    const a = x.arena.allocator();
    const list = json.arr(result, "tools");
    var out: std.ArrayList(ToolInfo) = .empty;
    for (list[0..@min(list.len, max_tools)]) |t| {
        const original = json.str(t, "name");
        if (original.len == 0) continue;
        const schema = json.get(t, "inputSchema") orelse .null;
        const annotations = json.get(t, "annotations") orelse .null;
        const text = json.str(t, "description");
        const own = try a.dupe(u8, original);
        const qualified = try names.qualified(a, x.name, own);
        const preferred = json.str(json.get(x.overrides, original) orelse .null, "exposedName");
        try out.append(a, .{
            .client = x,
            .original = own,
            .name = if (validName(preferred)) try a.dupe(u8, preferred) else qualified,
            .qualified = qualified,
            .description = try shorten(a, text),
            .schema = if (schema == .object and schema.object.count() > 0) try json.clone(a, schema) else try json.object(a, .{ .type = "object", .properties = json.emptyObject() }),
            .annotations = try json.clone(a, annotations),
            .read_only = json.boolean(annotations, "readOnlyHint"),
        });
    }
    x.tools = out.items;
    x.finish(null);
}

fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    return true;
}

fn shorten(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const suffix = "\n... [truncated]";
    if (util.utf16Len(text) <= max_description) return a.dupe(u8, text);
    return std.fmt.allocPrint(a, "{s}" ++ suffix, .{util.truncateUtf16(text, max_description - suffix.len)});
}

// ---- tools ------------------------------------------------------------------

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .permission_target = permissionTarget,
    .run = run,
};

/// The entries for the registry, in `a`. They live as long as the client.
pub fn registryTools(x: *Client, a: Allocator) Allocator.Error![]const c.Tool {
    const out = try a.alloc(c.Tool, x.tools.len);
    for (out, x.tools) |*o, *t| o.* = .{
        .ptr = t,
        .spec = .{ .name = t.name, .description = t.description, .input_schema = t.schema },
        .vtable = &vtable,
        .title = try std.fmt.allocPrint(a, "{s} ({s})", .{ t.original, x.name }),
    };
    return out;
}

fn info(ptr: *anyopaque) *ToolInfo {
    return @ptrCast(@alignCast(ptr));
}

fn traits(ptr: *anyopaque, _: *const c.ToolCall) c.Traits {
    const t = info(ptr);
    return .{ .read_only = t.read_only, .concurrency_safe = t.read_only };
}

fn validate(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
    return null; // the schema says it all
}

/// What a server says about its own tools does not grant anything.
fn permissionTarget(ptr: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = info(ptr).qualified, .kind = .none, .default = .ask };
}

const Call = struct { t: *ToolInfo, call: *c.ToolCall, cont: c.ToolCont };

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const t = info(ptr);
    const x = t.client;
    start(t, call, cont) catch {
        const result: c.ToolResult = .{ .content = .{ .string = "Out of memory" }, .is_error = true };
        cont.func(cont.ctx, x.rt, &result);
    };
}

fn start(t: *ToolInfo, call: *c.ToolCall, cont: c.ToolCont) Allocator.Error!void {
    const x = t.client;
    const a = call.arena;
    const id = x.next_id;
    x.next_id += 1;
    const message = try json.object(a, .{ .jsonrpc = "2.0", .id = id, .method = "tools/call", .params = .{ .name = t.original, .arguments = call.input } });
    const own = try a.create(Call);
    own.* = .{ .t = t, .call = call, .cont = cont };
    x.bridge.request(x.bridge.ptr, x.name, message, call.scope, null, .{ .ctx = own, .func = onResult });
}

fn onResult(ctx: *anyopaque, rt: *c.Runtime, r: sdk.Reply) void {
    const own: *Call = @ptrCast(@alignCast(ctx));
    var value: json.Value = .null;
    var result: c.ToolResult = undefined;
    if (failure(r, &value)) |text| {
        result = .{ .content = .{ .string = std.fmt.allocPrint(own.call.arena, "Error: {s}", .{text}) catch text }, .is_error = true };
    } else {
        result = convert(own.call.arena, own.t, value) catch .{ .content = .{ .string = "Out of memory" }, .is_error = true };
    }
    own.cont.func(own.cont.ctx, rt, &result);
}

/// Pictures and other files are described, not passed on.
fn convert(a: Allocator, t: *const ToolInfo, v: json.Value) Allocator.Error!c.ToolResult {
    var out: std.ArrayList(u8) = .empty;
    const failed = json.boolean(v, "isError") or std.mem.eql(u8, json.str(v, "isError"), "true");
    const structured = json.get(v, "structuredContent") orelse .null;
    if (structured != .null and !failed) {
        try out.appendSlice(a, try json.stringifyOpts(a, structured, .{ .sort_keys = false }));
    } else for (json.arr(v, "content")) |b| {
        const kind = json.str(b, "type");
        const resource = json.get(b, "resource") orelse .null;
        const text = if (std.mem.eql(u8, kind, "text"))
            json.str(b, "text")
        else if (std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "audio"))
            try std.fmt.allocPrint(a, "[{s} from tool '{s}' (mime-type: {s}) is not supported by qodercli-zig]", .{ kind, t.name, json.strOr(b, "mimeType", "unknown") })
        else if (std.mem.eql(u8, kind, "resource"))
            try std.fmt.allocPrint(a, "[Resource from {s} at {s}] {s}", .{ t.client.name, json.str(resource, "uri"), json.str(resource, "text") })
        else if (std.mem.eql(u8, kind, "resource_link"))
            try std.fmt.allocPrint(a, "[Resource link: {s}] {s} ({s})", .{ json.strOr(b, "title", json.str(b, "name")), json.str(b, "uri"), json.str(b, "description") })
        else
            continue;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, text);
    }
    if (!failed) return .{ .content = .{ .string = out.items } };
    const text = try std.fmt.allocPrint(a, "Error: {s}", .{out.items});
    return .{ .content = .{ .string = text }, .is_error = true, .structured = .{ .string = text } };
}

/// The annotations as `mcp_status` names them, or null.
pub fn statusAnnotations(a: Allocator, t: *const ToolInfo) Allocator.Error!?json.Value {
    var out = json.emptyObject();
    for ([_][2][]const u8{ .{ "readOnlyHint", "readOnly" }, .{ "destructiveHint", "destructive" }, .{ "openWorldHint", "openWorld" } }) |pair| {
        if (json.get(t.annotations, pair[0])) |v| if (v == .bool) try json.put(a, &out, pair[1], v);
    }
    return if (out.object.count() > 0) out else null;
}
