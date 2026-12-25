//! The tools through which the model reaches MCP servers: one per tool of a
//! server, and three to look up and call those that are not declared. Texts
//! are those of QC `core/tools/mcp-lazy`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const c = @import("../runtime/contracts.zig");
const spill = @import("../tools/spill.zig");
const args_schema = @import("../tools/schema.zig");
const Client = @import("Client.zig");
const lazy = @import("lazy.zig");
const names = @import("names.zig");
const result = @import("result.zig");
const schema = @import("schema.zig");
const search = @import("search.zig");
const Allocator = std.mem.Allocator;

/// What a call needs beside its client.
pub const Host = struct {
    registry: *const c.Registry,
    data: ?DataPaths = null,
    /// `QODER_CLI_MAX_MCP_OUTPUT_TOKENS`
    max_tokens: ?usize = null,
    /// `QODER_MAX_MCP_DESCRIPTION_LENGTH`
    max_description: ?usize = null,
    /// Tokens that must not reach the model. In `a`.
    secrets: ?struct { ptr: *anyopaque, get: *const fn (*anyopaque, Allocator) Allocator.Error![]const []const u8 } = null,
    /// Live check for tools hidden by a deny rule or `tools.exclude`, so
    /// pre-permission argument validation tells nothing about a denied tool
    /// even when a deny rule was added mid-turn.
    is_hidden: ?struct { ptr: *anyopaque, check: *const fn (*anyopaque, []const u8) bool } = null,
};

pub const Bound = struct { host: *const Host, tool: *const Client.Tool };

const vtable: c.Tool.VTable = .{
    .normalize = normalize,
    .traits = traits,
    .validate = valid,
    .permission_target = target,
    .run = run,
    .hook_context = hookContext,
};

/// The registry entry of a tool. `a` must live as long as the entry.
pub fn entry(a: Allocator, host: *const Host, t: *const Client.Tool, deferred: bool, private: bool) Allocator.Error!c.Tool {
    const b = try a.create(Bound);
    b.* = .{ .host = host, .tool = t };
    return .{
        .ptr = b,
        .vtable = &vtable,
        .spec = .{ .name = t.name, .description = try describe(a, host, t, Client.max_description), .input_schema = t.schema },
        .title = try title(a, t),
        .deferred = deferred,
        .private = private,
        .align_model_validation_errors = false,
    };
}

/// What people call a tool.
fn title(a: Allocator, t: *const Client.Tool) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s} ({s} MCP Server)", .{ t.original, t.client.server.name });
}

/// The MCP tool behind a registry entry, or null.
pub fn bound(t: *const c.Tool) ?*const Client.Tool {
    if (t.vtable != &vtable) return null;
    return of(t.ptr).tool;
}

fn of(ptr: *anyopaque) *const Bound {
    return @ptrCast(@alignCast(ptr));
}

fn fullDescription(a: Allocator, t: *const Client.Tool) Allocator.Error![]const u8 {
    const plain = for (t.original) |ch| {
        if (ch >= 0x80) break false;
    } else true;
    return if (plain) t.description else std.fmt.allocPrint(a, "Original tool name: {s}\n{s}", .{ t.original, t.description });
}

fn describe(a: Allocator, host: *const Host, t: *const Client.Tool, default: usize) Allocator.Error![]const u8 {
    return lazy.cut(a, try fullDescription(a, t), host.max_description orelse default);
}

fn normalize(ptr: *anyopaque, call: *c.ToolCall) void {
    call.input = schema.coerce(call.arena, call.input, of(ptr).tool.schema) catch return;
}

fn traits(ptr: *anyopaque, _: *const c.ToolCall) c.Traits {
    const t = of(ptr).tool;
    return .{ .read_only = t.read_only, .concurrency_safe = t.read_only };
}

fn valid(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
    return null; // the schema says it all
}

/// What a server says about its own tools does not grant anything.
fn target(ptr: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    const t = of(ptr).tool;
    return .{ .tool = t.qualified, .kind = .none, .default = .ask, .read_only = t.read_only };
}

fn hookContext(ptr: *anyopaque, call: *const c.ToolCall) Allocator.Error!?json.Value {
    return try context(call.arena, of(ptr).tool);
}

/// Without filling in variables: they may hold keys.
fn context(a: Allocator, t: *const Client.Tool) Allocator.Error!json.Value {
    const raw = t.client.server.raw;
    const url = json.strOr(raw, "url", json.str(raw, "httpUrl"));
    return json.object(a, .{
        .server_name = t.client.server.name,
        .tool_name = t.original,
        .command = json.get(raw, "command"),
        .args = json.get(raw, "args"),
        .cwd = json.get(raw, "cwd"),
        .url = @as(?[]const u8, if (url.len > 0) url else null),
    });
}

// ---- a call -----------------------------------------------------------------

const Run = struct {
    host: *const Host,
    tool: *const Client.Tool,
    call: *c.ToolCall,
    cont: c.ToolCont,
    outcome: json.Value = .null,
    secrets: []const []const u8 = &.{},
    result: c.ToolResult = undefined,

    fn answered(ctx: *anyopaque, rt: *c.Runtime, o: Client.CallOutcome) void {
        const r: *Run = @ptrCast(@alignCast(ctx));
        switch (o) {
            .failed => |f| r.fail(r.explain(f) catch f.text),
            .result => |v| {
                r.outcome = json.clone(r.call.arena, v) catch return r.fail("Out of memory");
                if (r.host.secrets) |s| r.secrets = s.get(s.ptr, r.call.arena) catch &.{};
                rt.spawn(.{ .ctx = r, .func = converted }, convert, r) catch r.fail("Out of memory");
            },
        }
    }

    fn explain(r: *Run, f: @FieldType(Client.CallOutcome, "failed")) Allocator.Error![]const u8 {
        const a = r.call.arena;
        const name = r.tool.client.server.name;
        return switch (f.kind) {
            .unauthorized => if (r.tool.client.server.header("authorization") != null) f.text else std.fmt.allocPrint(a, "MCP server \"{s}\" requires OAuth authentication. Ask the user to run: zoder mcp login {s}", .{ name, name }),
            .insufficient_scope => std.fmt.allocPrint(a, "MCP server \"{s}\" needs additional permissions: {s}", .{ name, @import("oauth/challenge.zig").param(a, f.challenge, "scope") catch null orelse "unknown" }),
            else => f.text,
        };
    }

    fn convert(_: Allocator, r: *Run) c.Runtime.Result {
        const a = r.call.arena;
        r.result = r.toResult(a) catch .{ .content = .{ .string = "Out of memory" }, .is_error = true };
        return .{};
    }

    fn toResult(r: *Run, a: Allocator) Allocator.Error!c.ToolResult {
        const scope = r.call.scope;
        const file = if (r.host.data) |d| blk: {
            const path = try spill.path(a, d, scope.session_id, r.tool.name, r.call.id);
            break :blk path[0 .. path.len - ".txt".len];
        } else null;
        var o: result.Options = .{ .server = r.tool.client.server.name, .tool = r.tool.original, .file = file, .secrets = r.secrets, .scratch = scope.rt.gpa };
        if (r.host.max_tokens) |n| o.max_tokens = n;
        return result.convert(a, scope.rt.io, o, r.outcome);
    }

    fn converted(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const r: *Run = @ptrCast(@alignCast(ctx.?));
        r.cont.func(r.cont.ctx, rt, &r.result);
    }

    fn fail(r: *Run, text: []const u8) void {
        const own = std.fmt.allocPrint(r.call.arena, "Error: {s}", .{text}) catch text;
        const x: c.ToolResult = .{ .content = .{ .string = own }, .is_error = true, .structured = json.object(r.call.arena, .{ .isHardFailure = true }) catch null };
        r.cont.func(r.cont.ctx, r.call.scope.rt, &x);
    }
};

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    start(of(ptr).host, of(ptr).tool, call, call.input, false, cont);
}

fn start(host: *const Host, t: *const Client.Tool, call: *c.ToolCall, input: json.Value, verify_reconnect: bool, cont: c.ToolCont) void {
    const r = call.arena.create(Run) catch @panic("out of memory"); // the batch would wait for ever
    r.* = .{ .host = host, .tool = t, .call = call, .cont = cont };
    const args = schema.restore(call.arena, input, t.renamed) catch return r.fail("Out of memory");
    const cb: Client.CallCont = .{ .ctx = r, .func = Run.answered };
    if (verify_reconnect)
        t.client.callToolVerified(call, t, args, cb)
    else
        t.client.callTool(call, t.original, args, cb);
}

// ---- looking tools up -------------------------------------------------------

const list_text =
    \\List MCP tools across all connected MCP servers.
    \\
    \\Use this to discover which MCP tools are available before calling one. Each entry has a fully-qualified `name` of the form `mcp__<server>__<tool>`.
    \\
    \\Parameters:
    \\- keyword (optional): search words matched against tool names, descriptions, parameters and server metadata; the best matches are returned in ranked order. Omit it to list every tool.
    \\- server (optional): only tools of this MCP server; without a keyword, lists all of them.
    \\- limit (optional, default 8): maximum number of ranked matches for a keyword.
    \\- includeDescription (optional, default false): when true, each entry includes the tool's description.
    \\
    \\After locating the tool you want, call `mcp_get({ toolName })` to get its input schema, then `mcp_call({ toolName, arguments })` to invoke it.
;
const list_schema =
    \\{"type":"object","properties":{"keyword":{"type":"string","description":"Optional search words; matches are ranked by relevance to tool names, descriptions, parameters and server metadata."},"server":{"type":"string","description":"Optional MCP server name; restricts results to its tools. Without a keyword, lists every tool of the server."},"limit":{"type":"integer","minimum":1,"description":"Maximum ranked matches for a keyword. Default 8."},"includeDescription":{"type":"boolean","description":"When true, each entry includes the description. Default false to save tokens."}},"additionalProperties":false}
;
const get_text =
    \\Get full metadata for a single MCP tool by its fully-qualified name.
    \\
    \\Returns `{ name, description, inputSchema, serverName, originalName }`.
    \\Call this before `mcp_call` unless an earlier result for the same tool is still in your context; do not guess arguments.
;
const get_schema =
    \\{"type":"object","properties":{"toolName":{"type":"string","description":"The fully-qualified MCP tool name, e.g. `mcp__weather__forecast`."}},"required":["toolName"],"additionalProperties":false}
;
const call_text =
    \\Invoke an MCP tool by its fully-qualified name with the given arguments.
    \\
    \\Use `mcp_list` to discover available tools and `mcp_get` to inspect the input schema before calling. The `arguments` object must match the schema returned by `mcp_get`.
    \\
    \\Errors from the MCP server are returned in the response and do NOT throw.
;
const call_schema =
    \\{"type":"object","properties":{"toolName":{"type":"string","description":"The fully-qualified MCP tool name, e.g. `mcp__weather__forecast`."},"arguments":{"type":"object","description":"Arguments object matching the tool input schema. May be omitted when the schema has no required properties.","additionalProperties":true}},"required":["toolName"],"additionalProperties":false}
;

/// `mcp_list`, `mcp_get` and `mcp_call`. `a` must live as long as they do.
pub fn meta(a: Allocator, host: *Host) Allocator.Error![]const c.Tool {
    const table = [_]struct { []const u8, []const u8, []const u8, []const u8, *const c.Tool.VTable }{
        .{ "mcp_list", "MCP List", list_text, list_schema, &.{ .traits = quiet, .validate = valid, .permission_target = free, .run = runList } },
        .{ "mcp_get", "MCP Get", get_text, get_schema, &.{ .traits = quiet, .validate = validName, .permission_target = free, .run = runGet } },
        .{ "mcp_call", "MCP Call", call_text, call_schema, &.{ .traits = callTraits, .validate = validName, .preflight = known, .permission_target = callTarget, .run = runCall, .hook_context = callContext } },
    };
    const out = try a.alloc(c.Tool, table.len);
    for (out, table) |*t, row| t.* = .{
        .ptr = host,
        .vtable = row[4],
        .title = row[1],
        .spec = .{ .name = row[0], .description = row[2], .input_schema = json.parse(a, row[3]) catch return error.OutOfMemory },
    };
    return out;
}

fn hostOf(ptr: *anyopaque) *const Host {
    return @ptrCast(@alignCast(ptr));
}

fn quiet(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = true, .concurrency_safe = true };
}

fn free(_: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = call.name, .kind = .none, .default = .allow };
}

fn validName(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    return if (json.str(call.input, "toolName").len == 0) "toolName must be a non-empty string" else null;
}

/// The tool that a call means, as far as the agent may see it.
fn find(ptr: *anyopaque, call: *const c.ToolCall, name: []const u8) ?*const Client.Tool {
    if (!call.scope.tools.contains(name)) return null;
    return bound(hostOf(ptr).registry.find(name) orelse return null);
}

/// All MCP tools that the agent may see, in the order of servers.
fn visible(a: Allocator, host: *const Host, scope: *const c.Scope) Allocator.Error![]const *const Client.Tool {
    var out: std.ArrayList(*const Client.Tool) = .empty;
    for (host.registry.entries.items) |*e| if (bound(&e.tool)) |t| if (scope.tools.contains(e.tool.spec.name)) try out.append(a, t);
    return out.items;
}

fn say(call: *c.ToolCall, cont: c.ToolCont, text: []const u8, failed: bool) void {
    const r: c.ToolResult = .{ .content = .{ .string = text }, .is_error = failed };
    cont.func(cont.ctx, call.scope.rt, &r);
}

fn runList(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    say(call, cont, listing(hostOf(ptr), call) catch "Out of memory", false);
}

fn listing(host: *const Host, call: *c.ToolCall) Allocator.Error![]const u8 {
    const a = call.arena;
    const tools = try visible(a, host, call.scope);
    var servers: std.ArrayList(search.Server) = .empty;
    for (tools) |t| {
        const s = &t.client.server;
        for (servers.items) |x| {
            if (std.mem.eql(u8, x.name, s.name)) break;
        } else try servers.append(a, .{ .name = s.name, .description = json.str(s.raw, "description"), .instructions = t.client.instructions });
    }
    const keyword = util.trimSpace(json.str(call.input, "keyword"));
    const server = util.trimSpace(json.str(call.input, "server"));
    var chosen: std.ArrayList(usize) = .empty;
    if (keyword.len > 0) {
        const items = try a.alloc(search.Item, tools.len);
        for (items, tools) |*x, t| x.* = .{ .name = t.name, .server = t.client.server.name, .description = try fullDescription(a, t), .schema = t.schema };
        const limit = json.intOr(call.input, "limit", search.default_limit);
        try chosen.appendSlice(a, try search.search(a, items, servers.items, keyword, if (server.len > 0) server else null, @intCast(std.math.clamp(limit, 1, 100_000))));
    } else {
        const wanted = if (server.len > 0) search.resolveServer(servers.items, server) orelse "" else null;
        for (tools, 0..) |t, i| if (wanted == null or std.mem.eql(u8, wanted.?, t.client.server.name)) try chosen.append(a, i);
    }
    var list = json.emptyArray(a);
    for (chosen.items) |i| {
        const about: ?[]const u8 = if (json.boolean(call.input, "includeDescription")) try describe(a, host, tools[i], max_dynamic) else null;
        try json.push(&list, try json.object(a, .{ .name = tools[i].name, .description = about }));
    }
    return json.stringifyOpts(a, try json.object(a, .{ .tools = list, .total = chosen.items.len }), .{ .sort_keys = false });
}

/// Of descriptions that the model asks for.
const max_dynamic = 16_384;

fn runGet(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    say(call, cont, details(ptr, call) catch "Out of memory", false);
}

fn details(ptr: *anyopaque, call: *c.ToolCall) Allocator.Error![]const u8 {
    const a = call.arena;
    const host = hostOf(ptr);
    const name = json.str(call.input, "toolName");
    if (find(ptr, call, name)) |t| return json.stringifyOpts(a, try json.object(a, .{
        .name = t.name,
        .description = try describe(a, host, t, max_dynamic),
        .inputSchema = t.schema,
        .serverName = t.client.server.name,
        .originalName = t.original,
    }), .{ .sort_keys = false });
    const last = if (std.mem.findLast(u8, name, "__")) |at| name[at + 2 ..] else name;
    var near: std.ArrayList([]const u8) = .empty;
    for (try visible(a, host, call.scope)) |t| if (near.items.len < 5 and std.mem.find(u8, t.name, last) != null) try near.append(a, t.name);
    const hint = if (near.items.len > 0) try std.fmt.allocPrint(a, "\nDid you mean: {s}?", .{try std.mem.join(a, ", ", near.items)}) else "";
    return std.fmt.allocPrint(a, "Error: MCP tool \"{s}\" not found.{s}", .{ name, hint });
}

// ---- mcp_call ---------------------------------------------------------------

fn callTraits(ptr: *anyopaque, call: *const c.ToolCall) c.Traits {
    const t = find(ptr, call, json.str(call.input, "toolName")) orelse return .{ .read_only = false, .concurrency_safe = false };
    return .{ .read_only = t.read_only, .concurrency_safe = t.read_only };
}

/// Rules are about the tool that runs.
fn callTarget(ptr: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    const name = json.str(call.input, "toolName");
    if (find(ptr, call, name)) |t| return .{ .tool = t.qualified, .kind = .none, .default = .ask, .read_only = t.read_only };
    // Nobody has to be asked about a call that cannot work.
    const why = std.fmt.allocPrint(call.arena, "No connected MCP server offers a tool named {s}.", .{name}) catch "No connected MCP server offers this tool.";
    return .{ .tool = name, .kind = .none, .refusal = why };
}

fn callContext(ptr: *anyopaque, call: *const c.ToolCall) Allocator.Error!?json.Value {
    return try context(call.arena, find(ptr, call, json.str(call.input, "toolName")) orelse return null);
}

/// Checks the arguments against the schema of the tool that is meant.
fn known(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const a = call.arena;
    // The permission check refuses unknown or denied tools without leaking their schema.
    const t = find(ptr, call, json.str(call.input, "toolName")) orelse return cont.func(cont.ctx, call.scope.rt, null);
    if (hostOf(ptr).is_hidden) |h| if (h.check(h.ptr, t.qualified)) return cont.func(cont.ctx, call.scope.rt, null);
    var input = json.get(call.input, "arguments") orelse json.emptyObject();
    input = schema.coerce(a, input, t.schema) catch input;
    if (args_schema.validate(a, t.schema, &input) catch "Out of memory") |problem| {
        const text = std.fmt.allocPrint(a, "Error: {s} tool parameter validation failed: {s}", .{ title(a, t) catch t.name, problem }) catch problem;
        const r: c.ToolResult = .{ .content = .{ .string = text }, .is_error = true, .structured = json.object(a, .{ .isHardFailure = false }) catch null };
        return cont.func(cont.ctx, call.scope.rt, &r);
    }
    json.put(a, &call.input, "arguments", input) catch return say(call, cont, "Out of memory", true);
    cont.func(cont.ctx, call.scope.rt, null);
}

fn runCall(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const t = find(ptr, call, json.str(call.input, "toolName")) orelse return say(call, cont, "Error: MCP tool not found.", true);
    start(hostOf(ptr), t, call, json.get(call.input, "arguments") orelse json.emptyObject(), true, cont);
}

// ---- tests ------------------------------------------------------------------

test "mcp tools: mcp_call preflight reveals nothing about hidden or denied tools" {
    const testing = std.testing;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var reg: c.Registry = .init(testing.allocator);
    defer reg.deinit();
    const Deny = struct {
        target: []const u8,
        fn check(ptr: *anyopaque, name: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return std.mem.eql(u8, self.target, name);
        }
    };
    var deny: Deny = .{ .target = "mcp__s__denied" };
    var host: Host = .{ .registry = &reg, .is_hidden = .{ .ptr = &deny, .check = Deny.check } };

    const Silent = struct {
        fn send(_: *anyopaque, _: @import("transport.zig").Outgoing) void {}
        fn abort(_: *anyopaque, _: i64) void {}
        fn close(_: *anyopaque) void {}
        fn changed(_: *anyopaque, _: *Client) void {}
        fn needsAuth(_: *anyopaque, _: *Client, _: bool, _: []const u8) void {}
    };
    const env: Client.Env = .{ .rt = t.rt, .cwd = "/", .roots = &.{} };
    var nothing: u8 = 0;
    const client = try Client.create(&env, &.{ .name = "s", .scope = .user, .source = "test", .kind = .stdio }, .{ .ptr = &nothing, .changed = Silent.changed, .needs_auth = Silent.needsAuth });
    defer client.destroy();
    client.link = .{ .ptr = &nothing, .vtable = &.{ .send = Silent.send, .abort = Silent.abort, .close = Silent.close } };
    client.status = .connected;
    try client.list();
    client.deliver(json.parseOrNull(a,
        \\{"id":1,"result":{"tools":[
        \\  {"name":"open","inputSchema":{"type":"object","properties":{"x":{"type":"string"}},"required":["x"]}},
        \\  {"name":"secret","inputSchema":{"type":"object","properties":{"secretKey":{"type":"string"}},"required":["secretKey"]}},
        \\  {"name":"denied","inputSchema":{"type":"object","properties":{"token":{"type":"string"}},"required":["token"]}}
        \\]}}
    ).?);
    try testing.expectEqual(3, client.tools.len);

    var reg_tools: std.ArrayList(c.Tool) = .empty;
    for (client.tools) |*tool| try reg_tools.append(a, try entry(a, &host, tool, true, false));
    try reg.setOwned(.{ .mcp = "s" }, reg_tools.items);
    const meta_tools = try meta(a, &host);
    try reg.setOwned(.{ .mcp = "\x00meta" }, meta_tools);

    // The agent view omits `mcp__s__secret`, while `mcp__s__denied` is denied dynamically.
    const view = try c.ToolView.mainView(a, &reg, .{ .deny = &.{"mcp__s__secret"} });
    var scope: c.Scope = undefined;
    scope.rt = t.rt;
    scope.tools = view;
    scope.cancel = .{};

    const mcp_call = reg.find("mcp_call").?;
    const Capture = struct {
        result: ?c.ToolResult = null,
        fn on(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.result = if (r) |x| x.* else null;
        }
    };

    // Hidden tool: preflight passes through (no schema validation leak) and permission_target refuses as unknown.
    var hidden_call: c.ToolCall = .{
        .id = "c1",
        .name = "mcp_call",
        .input = json.parseOrNull(a, "{\"toolName\":\"mcp__s__secret\",\"arguments\":{}}").?,
        .arena = a,
        .scope = &scope,
        .cancel = &scope.cancel,
        .message_uuid = @splat('0'),
    };
    var cap: Capture = .{};
    mcp_call.vtable.preflight.?(mcp_call.ptr, &hidden_call, .{ .ctx = &cap, .func = Capture.on });
    try testing.expect(cap.result == null);
    const hidden_target = mcp_call.vtable.permission_target(mcp_call.ptr, &hidden_call);
    try testing.expectEqualStrings("No connected MCP server offers a tool named mcp__s__secret.", hidden_target.refusal.?);

    // Dynamically denied tool: preflight also skips schema validation so no parameter names leak before Engine denies.
    var denied_call: c.ToolCall = .{
        .id = "c2",
        .name = "mcp_call",
        .input = json.parseOrNull(a, "{\"toolName\":\"mcp__s__denied\",\"arguments\":{}}").?,
        .arena = a,
        .scope = &scope,
        .cancel = &scope.cancel,
        .message_uuid = @splat('0'),
    };
    cap = .{};
    mcp_call.vtable.preflight.?(mcp_call.ptr, &denied_call, .{ .ctx = &cap, .func = Capture.on });
    try testing.expect(cap.result == null);

    // Visible, non-denied tool: preflight validates arguments before the permission check.
    var open_call: c.ToolCall = .{
        .id = "c3",
        .name = "mcp_call",
        .input = json.parseOrNull(a, "{\"toolName\":\"mcp__s__open\",\"arguments\":{}}").?,
        .arena = a,
        .scope = &scope,
        .cancel = &scope.cancel,
        .message_uuid = @splat('0'),
    };
    cap = .{};
    mcp_call.vtable.preflight.?(mcp_call.ptr, &open_call, .{ .ctx = &cap, .func = Capture.on });
    try testing.expect(cap.result != null);
    try testing.expect(cap.result.?.is_error);
    try testing.expect(std.mem.find(u8, cap.result.?.content.string, "tool parameter validation failed") != null);
}
