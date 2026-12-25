//! One MCP server: the handshake, its list of tools, and calls. It matches
//! answers to requests, watches time and cancellation, and connects again when
//! a network connection was lost. Main thread only.
//!
//!   pending -> connecting -> connected -> disconnected
//!                  |                           | next call, network only
//!                  +-> disconnected / auth_required

const Client = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const util = @import("../base/util.zig");
const child_env = @import("../base/env.zig");
const HttpClient = @import("../model/fetch.zig").HttpClient;
const c = @import("../runtime/contracts.zig");
const config = @import("config.zig");
const http = @import("http.zig");
const names = @import("names.zig");
const prompt_mod = @import("prompts.zig");
const schema = @import("schema.zig");
const sdk = @import("sdk.zig");
const stdio = @import("stdio.zig");
const transport = @import("transport.zig");
const Allocator = std.mem.Allocator;
const Failure = transport.Failure;

pub const Status = enum { pending, connecting, connected, disconnected, auth_required, blocked, disabled };

const modern_version = "2026-07-28";
/// Latest first.
const legacy_versions = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05", "2024-10-07" };
const default_request_ms = 30_000;
const stdio_probe_ms = 5_000;
const max_tools = 1000;
const max_prompts = 1000;
const max_pages = 100;
const max_tool_ms = 2_147_483_647;
const default_tool_ms = 100_000_000;
const stdio_idle_ms = 1_800_000;
const remote_idle_ms = 300_000;
const list_retry_ms = [_]u64{ 5_000, 20_000, 60_000, 180_000, 300_000 };
/// How often waiting calls are looked at.
const tick_ms = 50;
/// How long other calls have to end after the server forgot the session.
const renew_ms = 1000;
/// In UTF-16 units.
pub const max_description = 4096;
const err_unsupported_version = -32022;

pub const Env = struct {
    rt: *c.Runtime,
    http: ?*HttpClient = null,
    child_env: child_env.Options = .{},
    /// Where servers start, and the first of `roots`.
    cwd: []const u8,
    roots: []const []const u8,
    version: []const u8 = "0.0.0",
    bridge: ?sdk.SdkBridge = null,
    /// Where the tokens of a server come from.
    auth: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, *const config.Server) ?http.Auth } = null,
};

pub const Tool = struct {
    client: *Client,
    /// What the server calls it.
    original: []const u8,
    /// `mcp__server__tool`, or the name that the host prefers.
    name: []const u8,
    /// What permission rules call it.
    qualified: []const u8,
    /// All that the server says.
    description: []const u8,
    /// As the server sent it, with names that model APIs accept.
    schema: json.Value,
    renamed: []const schema.Renamed,
    annotations: json.Value,
    read_only: bool,
};

pub const Prompt = struct {
    client: *Client,
    /// What the server calls it.
    original: []const u8,
    /// `mcp__<segment(server)>__<short>` as listed in `slash_commands`.
    name: []const u8,
    /// Trimmed name with whitespace runs collapsed to `-`.
    short: []const u8,
    description: []const u8,
    arguments: []const prompt_mod.Arg,
};

pub const Events = struct {
    ptr: *anyopaque,
    /// The tools, prompts or status changed.
    changed: *const fn (*anyopaque, *Client) void,
    /// The server refused a request for want of rights. `challenge` is its
    /// `WWW-Authenticate` header.
    needs_auth: *const fn (*anyopaque, *Client, scope: bool, challenge: []const u8) void,
    /// Non-fatal diagnostic, e.g. a failed `prompts/list`.
    warn: ?*const fn (*anyopaque, *Client, []const u8) void = null,
};

env: *const Env,
events: Events,
/// Of the configuration.
arena: std.heap.ArenaAllocator,
server: config.Server,
status: Status = .pending,
/// Why it is not connected. In `rt.gpa`.
problem: []const u8 = "",
/// Names the host prefers, by original name.
exposed: json.Value = .null,

link: ?transport.Transport = null,
/// The older HTTP protocol is in use.
old_http: bool = false,
modern: bool = false,
/// In `rt.gpa`.
version: []const u8 = "",
instructions: []const u8 = "",
/// What `WWW-Authenticate` said last.
challenge: []const u8 = "",
has_tools: bool = true,
has_prompts: bool = false,
/// Initial catalog requests still in flight before the connection settles.
init_tools: bool = false,
init_prompts: bool = false,

/// Owns the tools and what they point to.
catalog: std.heap.ArenaAllocator,
tools: []Tool = &.{},
/// Earlier lists that a running call may still use.
retired: std.ArrayList(std.heap.ArenaAllocator) = .empty,
/// The list that is being read.
fresh: ?*Listing = null,
list_again: bool = false,
list_attempt: usize = 0,
list_timer: ?c.Runtime.TimerId = null,

/// Owns `prompts` and their arguments.
prompt_catalog: std.heap.ArenaAllocator,
prompts: []Prompt = &.{},
fresh_prompts: ?*PromptListing = null,
prompts_again: bool = false,

next_id: i64 = 1,
pending: std.ArrayList(*Request) = .empty,
/// Calls that wait for a connection.
queue: std.ArrayList(*Call) = .empty,
/// The server forgot the session: since when a new one waits for open calls.
stale_ms: ?i64 = null,
tick_timer: ?c.Runtime.TimerId = null,
/// `onTick` is on the stack and frees the client when it is closed.
in_tick: bool = false,
deadline_ms: i64 = 0,
/// Waiting for the end of the handshake.
waiters: std.ArrayList(c.Runtime.Cont) = .empty,
/// The owner wants it gone.
closed: bool = false,
/// Open requests fail because the connection is closed on purpose.
dropping: bool = false,

pub fn create(env: *const Env, server: *const config.Server, events: Events) Allocator.Error!*Client {
    const gpa = env.rt.gpa;
    const x = try gpa.create(Client);
    errdefer gpa.destroy(x);
    x.* = .{ .env = env, .events = events, .arena = .init(gpa), .server = undefined, .catalog = .init(gpa), .prompt_catalog = .init(gpa) };
    errdefer x.arena.deinit();
    x.server = try server.clone(x.arena.allocator());
    return x;
}

/// Ends the connection in the background and frees the client. Open calls
/// fail; their continuations run now.
pub fn destroy(x: *Client) void {
    const gpa = x.env.rt.gpa;
    x.closed = true;
    x.status = .disconnected;
    x.drop("The MCP server was removed");
    x.settle();
    x.waiters.deinit(gpa);
    x.pending.deinit(gpa);
    x.queue.deinit(gpa);
    x.dropRetired();
    x.retired.deinit(gpa);
    x.catalog.deinit();
    x.prompt_catalog.deinit();
    for ([_][]const u8{ x.problem, x.version, x.instructions, x.challenge }) |s| gpa.free(s);
    x.arena.deinit();
    x.pending = .empty;
    x.queue = .empty;
    if (x.tick_timer) |id| x.env.rt.cancelTimer(id);
    if (!x.in_tick) gpa.destroy(x);
}

fn set(x: *Client, slot: *[]const u8, text: []const u8) void {
    const gpa = x.env.rt.gpa;
    const own = gpa.dupe(u8, text) catch return;
    gpa.free(slot.*);
    slot.* = own;
}

fn requestMs(x: *const Client) u64 {
    return @min(envMs(x, "MCP_TIMEOUT") orelse default_request_ms, max_tool_ms);
}

fn envMs(x: *const Client, name: []const u8) ?u64 {
    const n = std.fmt.parseInt(u64, util.trimSpace(util.getenv(x.env.rt.env, name)), 10) catch return null;
    return if (n > 0) n else null;
}

// ---- connecting -------------------------------------------------------------

/// `cont` runs once the server is connected or is not going to be; `status`
/// tells.
pub fn connect(x: *Client, cont: c.Runtime.Cont) void {
    x.waiters.append(x.env.rt.gpa, cont) catch @panic("out of memory"); // the caller would wait for ever
    if (x.status == .connecting) return;
    if (x.status == .connected) return x.settle();
    x.status = .connecting;
    x.set(&x.problem, "");
    x.deadline_ms = util.monoMs(x.env.rt.io) +| @as(i64, @intCast(x.requestMs()));
    x.old_http = x.server.kind == .sse;
    if (x.server.problem) |p| return x.fail(p);
    x.begin(x.probes());
}

/// Drops the connection. Status `disconnected`, without a reason.
pub fn disconnect(x: *Client, status: Status) void {
    x.drop("The MCP server was disconnected");
    x.status = status;
    x.set(&x.problem, "");
    x.settle();
}

/// Whether to ask for the modern protocol first.
fn probes(x: *const Client) bool {
    if (x.server.kind == .sse or x.server.kind == .sdk) return false;
    return !isLegacy(x.server.protocol_version);
}

fn isLegacy(version: []const u8) bool {
    for (legacy_versions) |v| if (std.mem.eql(u8, v, version)) return true;
    return false;
}

fn pinsModern(x: *const Client) bool {
    return std.mem.eql(u8, x.server.protocol_version, modern_version);
}

/// Opens a new connection and starts the handshake.
fn begin(x: *Client, probe: bool) void {
    x.shutLink();
    x.modern = false;
    x.set(&x.version, "");
    x.openLink() catch return x.fail("Out of memory");
    if (probe) return x.discover();
    x.initialize();
}

fn openLink(x: *Client) Allocator.Error!void {
    const sink: transport.Sink = .{ .ptr = x, .message = onMessage, .failed = onFailed, .closed = onClosed };
    const rt = x.env.rt;
    x.link = switch (x.server.kind) {
        .stdio => try stdio.open(rt, .{ .server = &x.server, .env = x.env.child_env, .cwd = x.env.cwd }, sink),
        .http, .sse => try http.open(rt, .{ .client = x.env.http orelse return x.fail("HTTP is not available"), .server = &x.server, .legacy = x.old_http, .auth = if (x.env.auth) |f| f.func(f.ptr, &x.server) else null }, sink),
        .sdk => try sdk.open(rt, x.server.name, x.env.bridge orelse return x.fail("There is no SDK host"), x.requestMs(), sink),
    };
}

fn shutLink(x: *Client) void {
    const l = x.link orelse return;
    x.link = null;
    l.vtable.close(l.ptr);
}

/// Closes the connection; everything open fails.
fn drop(x: *Client, why: []const u8) void {
    x.shutLink();
    x.stale_ms = null;
    x.list_again = false;
    x.prompts_again = false;
    x.init_tools = false;
    x.init_prompts = false;
    x.stopRetry();
    if (x.fresh) |f| f.destroy();
    x.fresh = null;
    if (x.fresh_prompts) |f| f.destroy();
    x.fresh_prompts = null;
    x.clearPrompts();
    x.dropping = true;
    defer x.dropping = false;
    while (x.pending.items.len > 0) x.pending.items[0].fail(.{ .kind = .not_connected, .text = why });
}

fn fail(x: *Client, why: []const u8) void {
    if (x.closed) return;
    x.set(&x.problem, util.cutUtf8(why, 2048));
    x.drop(x.problem);
    x.status = .disconnected;
    x.settle();
    x.events.changed(x.events.ptr, x);
}

fn needsAuth(x: *Client, f: Failure) void {
    // Signing in would not replace what the user configured.
    if (x.server.header("authorization") != null) return x.fail(f.text);
    x.set(&x.challenge, f.challenge);
    x.set(&x.problem, "");
    x.drop("The MCP server requires authentication");
    x.status = .auth_required;
    x.settle();
    x.events.needs_auth(x.events.ptr, x, false, f.challenge);
    x.events.changed(x.events.ptr, x);
}

fn settle(x: *Client) void {
    for (x.waiters.items) |cont| x.env.rt.complete(cont, .{ .ok = x.status == .connected });
    x.waiters.clearRetainingCapacity();
    for (x.queue.items) |k| {
        if (x.status != .connected) {
            if (x.status == .auth_required) k.connect_kind = .unauthorized;
            if (x.problem.len > 0) k.connect_error = k.call.arena.dupe(u8, x.problem) catch null;
        }
        x.env.rt.complete(.{ .ctx = k, .func = Call.connected }, .{ .ok = x.status == .connected });
    }
    x.queue.clearRetainingCapacity();
}

/// Whether its tools can be called: also when the connection was lost, if the
/// next call makes a new one.
pub fn usable(x: *const Client) bool {
    return switch (x.status) {
        .connected => true,
        .connecting, .disconnected => x.server.isRemote() and x.tools.len > 0,
        else => false,
    };
}

/// Current live tool with registry name `name`, or null if the client is
/// closed, unusable, or no longer offers that tool.
pub fn findTool(x: *const Client, name: []const u8) ?*const Tool {
    if (x.closed or !x.usable()) return null;
    for (x.tools) |*t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

fn timeLeft(x: *Client) u64 {
    return @intCast(@max(1, x.deadline_ms - util.monoMs(x.env.rt.io)));
}

fn handshakeMs(x: *Client) u64 {
    return @min(x.requestMs(), x.timeLeft());
}

fn discover(x: *Client) void {
    const limit = if (x.server.kind == .stdio and !x.pinsModern()) @min(stdio_probe_ms, @max(1, x.requestMs() / 2)) else x.requestMs();
    x.modern = true;
    x.set(&x.version, modern_version);
    x.ask("server/discover", json.emptyObject(), @min(limit, x.timeLeft()), onDiscovered);
}

fn onDiscovered(x: *Client, r: Answer) Allocator.Error!void {
    switch (r) {
        .result => |v| {
            var known = false;
            for (json.arr(v, "supportedVersions")) |s| known = known or (s == .string and std.mem.eql(u8, s.string, modern_version));
            if (known) return x.established(v);
        },
        .err => {},
        .failed => |f| switch (f.kind) {
            .unauthorized => return x.needsAuth(f),
            .insufficient_scope => return x.fail(f.text),
            .timeout, .not_connected => if (!x.pinsModern() and util.monoMs(x.env.rt.io) < x.deadline_ms) {
                // It may be busy with a message it does not know.
                return x.begin(false);
            } else {
                return x.fail(if (f.kind == .timeout) "Connection timed out: the MCP server did not answer in time" else f.text);
            },
            .transport => return x.tryOlder(f),
            .status => {
                if (f.status == 429 or f.status > 500) return x.fail(f.text);
                if (f.status == 500 and !x.pinsModern()) return x.begin(false);
            },
            else => {},
        },
    }
    if (x.pinsModern()) return x.fail("The MCP server does not support protocol version " ++ modern_version);
    x.modern = false;
    x.set(&x.version, "");
    x.initialize();
}

fn initialize(x: *Client) void {
    var arena: std.heap.ArenaAllocator = .init(x.env.rt.gpa);
    defer arena.deinit();
    const params = json.object(arena.allocator(), .{
        .protocolVersion = if (isLegacy(x.server.protocol_version)) x.server.protocol_version else legacy_versions[0],
        .capabilities = .{ .roots = .{ .listChanged = true } },
        .clientInfo = x.clientInfo(),
    }) catch return x.fail("Out of memory");
    x.ask("initialize", params, x.handshakeMs(), onInitialized);
}

const ClientInfo = struct { name: []const u8 = "qodercli", title: []const u8 = "Qoder CLI", version: []const u8 };
fn clientInfo(x: *const Client) ClientInfo {
    return .{ .version = x.env.version };
}

fn onInitialized(x: *Client, r: Answer) Allocator.Error!void {
    switch (r) {
        .err => |e| x.fail(e.message),
        .failed => |f| switch (f.kind) {
            .unauthorized => x.needsAuth(f),
            .status => if (x.mayBeOld() and (f.status == 404 or f.status == 405 or f.status == 406 or f.status == 415)) x.useOldHttp() else x.fail(f.text),
            .transport => x.tryOlder(f),
            .timeout => x.fail("Connection timed out: the MCP server did not answer in time"),
            else => x.fail(f.text),
        },
        .result => |v| {
            const version = json.str(v, "protocolVersion");
            if (!isLegacy(version) or (isLegacy(x.server.protocol_version) and !std.mem.eql(u8, version, x.server.protocol_version))) {
                var buf: [256]u8 = undefined;
                return x.fail(std.fmt.bufPrint(&buf, "Server's protocol version is not supported: {s}", .{util.cutUtf8(version, 64)}) catch "Server's protocol version is not supported");
            }
            x.set(&x.version, version);
            x.notify("notifications/initialized", null);
            try x.established(v);
        },
    }
}

fn mayBeOld(x: *const Client) bool {
    return x.server.guessed and !x.old_http and !x.pinsModern();
}

/// The connection itself failed.
fn tryOlder(x: *Client, f: Failure) void {
    x.fail(f.text);
}

fn useOldHttp(x: *Client) void {
    x.old_http = true;
    x.begin(false);
}

fn established(x: *Client, v: json.Value) Allocator.Error!void {
    x.set(&x.instructions, json.str(v, "instructions"));
    const abilities = json.get(v, "capabilities") orelse .null;
    // One that says nothing is still asked for tools; prompts only when declared.
    x.has_tools = abilities != .object or json.get(abilities, "tools") != null;
    x.has_prompts = abilities == .object and if (json.get(abilities, "prompts")) |p| p != .null else false;
    if (!x.has_tools) x.clearTools();
    if (!x.has_prompts) x.clearPrompts();
    if (x.link) |l| if (l.vtable.listen) |f| f(l.ptr, x.version);
    x.list_attempt = 0;
    x.init_tools = x.has_tools;
    x.init_prompts = x.has_prompts;
    if (!x.init_tools and !x.init_prompts) {
        x.status = .connected;
        x.set(&x.problem, "");
        x.settle();
        x.events.changed(x.events.ptr, x);
        return;
    }
    if (x.has_tools) try x.list();
    if (x.has_prompts) try x.listPrompts();
}

fn clearTools(x: *Client) void {
    if (x.tools.len == 0) return;
    x.retired.append(x.env.rt.gpa, x.catalog) catch x.catalog.deinit();
    x.catalog = .init(x.env.rt.gpa);
    x.tools = &.{};
}

fn clearPrompts(x: *Client) void {
    x.prompts = &.{};
    _ = x.prompt_catalog.reset(.free_all);
}

// ---- the list of tools ------------------------------------------------------

const Listing = struct {
    arena: std.heap.ArenaAllocator,
    gpa: Allocator,
    tools: std.ArrayList(Tool) = .empty,
    /// Names that several tools would have.
    clashes: std.StringHashMapUnmanaged(void) = .empty,
    cursors: std.StringHashMapUnmanaged(void) = .empty,

    fn destroy(l: *Listing) void {
        const gpa = l.gpa;
        l.arena.deinit();
        gpa.destroy(l);
    }
};

/// Reads the list again. The old one stays until the new one is complete.
pub fn list(x: *Client) Allocator.Error!void {
    if (x.fresh != null) {
        x.list_again = true;
        return;
    }
    const gpa = x.env.rt.gpa;
    const l = try gpa.create(Listing);
    l.* = .{ .arena = .init(gpa), .gpa = gpa };
    x.fresh = l;
    x.page("");
}

fn page(x: *Client, cursor: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(x.env.rt.gpa);
    defer arena.deinit();
    const params = json.object(arena.allocator(), .{ .cursor = @as(?[]const u8, if (cursor.len > 0) cursor else null) }) catch return x.listed("Out of memory");
    x.ask("tools/list", params, x.requestMs(), onPage);
}

fn onPage(x: *Client, r: Answer) Allocator.Error!void {
    const l = x.fresh orelse return;
    const v = switch (r) {
        .result => |v| v,
        .err => |e| return x.listed(e.message),
        .failed => |f| {
            if (f.kind == .unauthorized) return x.needsAuth(f);
            return x.listed(f.text);
        },
    };
    for (json.arr(v, "tools")) |t| if (l.tools.items.len < max_tools) try x.addTool(l, t);
    const cursor = json.str(v, "nextCursor");
    if (cursor.len == 0) return x.listed(null);
    const slot = try l.cursors.getOrPut(l.arena.allocator(), cursor);
    if (slot.found_existing) return x.listed("MCP tools/list pagination returned the same cursor twice; stopping");
    slot.key_ptr.* = try l.arena.allocator().dupe(u8, cursor);
    if (l.cursors.count() > max_pages) return x.listed("MCP tools/list pagination exceeded 100 pages; stopping");
    x.page(cursor);
}

/// Whether an MCP tool is visible to the model according to `_meta.ui.visibility`.
/// Ported from QC `mcp/tools/mcpAppToolMetadata.ts` (`isMcpAppToolVisible(..., 'model')`).
/// No declaration means visible; any present non-array declaration (such as `"app"`)
/// or array without `"model"` hides the tool from the model.
pub fn isVisibleToModel(t: json.Value) bool {
    const meta = json.get(t, "_meta") orelse return true;
    if (meta != .object) return true;
    const ui = json.get(meta, "ui") orelse return true;
    if (ui != .object) return true;
    const visibility = json.get(ui, "visibility") orelse return true;
    if (visibility != .array) return false;
    for (visibility.array.items) |v| {
        if (v == .string and std.mem.eql(u8, v.string, "model")) return true;
    }
    return false;
}

/// Whether two snapshots of a tool have the same model-facing contract,
/// matching QC `lazyToolContract` in `sessionMcpManager.ts`.
pub fn contractEql(a: *const Tool, b: *const Tool) bool {
    if (!std.mem.eql(u8, a.qualified, b.qualified)) return false;
    if (!std.mem.eql(u8, a.name, b.name)) return false;
    if (!std.mem.eql(u8, a.original, b.original)) return false;
    if (!std.mem.eql(u8, a.description, b.description)) return false;
    if (a.read_only != b.read_only) return false;
    if (json.boolean(a.annotations, "destructiveHint") != json.boolean(b.annotations, "destructiveHint")) return false;
    if (json.boolean(a.annotations, "openWorldHint") != json.boolean(b.annotations, "openWorldHint")) return false;
    if (!json.eql(a.schema, b.schema)) return false;
    if (a.renamed.len != b.renamed.len) return false;
    for (a.renamed, b.renamed) |ra, rb| {
        if (!std.mem.eql(u8, ra.new, rb.new) or !std.mem.eql(u8, ra.original, rb.original)) return false;
    }
    return true;
}

fn addTool(x: *Client, l: *Listing, t: json.Value) Allocator.Error!void {
    const a = l.arena.allocator();
    const original = json.str(t, "name");
    if (original.len == 0 or !x.server.offers(original) or !isVisibleToModel(t)) return;
    const own = try a.dupe(u8, original);
    const qualified = try names.qualified(a, x.server.name, own);
    // Several that look the same to the model: it could not tell them apart.
    if (l.clashes.contains(qualified)) return;
    for (l.tools.items, 0..) |y, i| if (std.mem.eql(u8, y.qualified, qualified)) {
        _ = l.tools.orderedRemove(i);
        return l.clashes.put(a, qualified, {});
    };
    const preferred = json.str(json.get(x.exposed, original) orelse .null, "exposedName");
    const s = try schema.sanitize(a, try json.clone(a, json.get(t, "inputSchema") orelse .null));
    const annotations = json.get(t, "annotations") orelse .null;
    try l.tools.append(a, .{
        .client = x,
        .original = own,
        .name = if (validName(preferred)) try a.dupe(u8, preferred) else qualified,
        .qualified = qualified,
        .description = try a.dupe(u8, json.str(t, "description")),
        .schema = s.schema,
        .renamed = s.renamed,
        .annotations = try json.clone(a, annotations),
        .read_only = json.boolean(annotations, "readOnlyHint"),
    });
}

fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    return true;
}

/// The list is complete, or could not be read.
fn listed(x: *Client, problem: ?[]const u8) void {
    const gpa = x.env.rt.gpa;
    if (x.fresh) |l| {
        x.fresh = null;
        if (problem == null) {
            x.retired.append(gpa, x.catalog) catch x.catalog.deinit();
            x.catalog = l.arena;
            x.tools = l.tools.items;
            l.gpa.destroy(l);
        } else l.destroy();
    }
    const first = x.status == .connecting;
    if (first) x.init_tools = false;
    const ready = first and !x.init_tools and !x.init_prompts;
    if (ready) x.status = .connected;
    x.stopRetry();
    if (problem) |why| {
        // The connection is fine; the list may come later.
        x.set(&x.problem, why);
        if (x.list_attempt < list_retry_ms.len) {
            x.list_timer = x.env.rt.after(list_retry_ms[x.list_attempt], .{ .ctx = x, .func = retryList }) catch null;
            x.list_attempt += 1;
        }
    } else {
        x.set(&x.problem, "");
        x.list_attempt = 0;
    }
    if (ready) x.settle();
    if (ready or (!first and problem == null)) x.events.changed(x.events.ptr, x);
    if (x.list_again) {
        x.list_again = false;
        if (x.status == .connected) x.list() catch {};
    }
}

// ---- the list of prompts ----------------------------------------------------

const PromptListing = struct {
    arena: std.heap.ArenaAllocator,
    gpa: Allocator,
    prompts: std.ArrayList(Prompt) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    cursors: std.StringHashMapUnmanaged(void) = .empty,

    fn destroy(l: *PromptListing) void {
        const gpa = l.gpa;
        l.arena.deinit();
        gpa.destroy(l);
    }
};

/// Reads the prompt list again. The old list stays until the new one is complete.
pub fn listPrompts(x: *Client) Allocator.Error!void {
    if (x.fresh_prompts != null) {
        x.prompts_again = true;
        return;
    }
    const gpa = x.env.rt.gpa;
    const l = try gpa.create(PromptListing);
    l.* = .{ .arena = .init(gpa), .gpa = gpa };
    x.fresh_prompts = l;
    x.promptPage("");
}

fn promptPage(x: *Client, cursor: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(x.env.rt.gpa);
    defer arena.deinit();
    const params = json.object(arena.allocator(), .{ .cursor = @as(?[]const u8, if (cursor.len > 0) cursor else null) }) catch return x.promptsListed("Out of memory");
    x.ask("prompts/list", params, x.requestMs(), onPromptPage);
}

fn onPromptPage(x: *Client, r: Answer) Allocator.Error!void {
    const l = x.fresh_prompts orelse return;
    const v = switch (r) {
        .result => |v| v,
        .err => |e| {
            // Matching QC: Method not found is treated as an empty prompt list.
            if (e.code == -32601 or std.mem.find(u8, e.message, "Method not found") != null) return x.promptsListed(null);
            return x.promptsListed(e.message);
        },
        .failed => |f| {
            if (f.kind == .unauthorized) return x.needsAuth(f);
            return x.promptsListed(f.text);
        },
    };
    for (json.arr(v, "prompts")) |p| if (l.prompts.items.len < max_prompts) try x.addPrompt(l, p);
    const cursor = json.str(v, "nextCursor");
    if (cursor.len == 0) return x.promptsListed(null);
    const slot = try l.cursors.getOrPut(l.arena.allocator(), cursor);
    if (slot.found_existing) return x.promptsListed("MCP prompts/list pagination returned the same cursor twice; stopping");
    slot.key_ptr.* = try l.arena.allocator().dupe(u8, cursor);
    if (l.cursors.count() > max_pages) return x.promptsListed("MCP prompts/list pagination exceeded 100 pages; stopping");
    x.promptPage(cursor);
}

fn addPrompt(x: *Client, l: *PromptListing, p: json.Value) Allocator.Error!void {
    const a = l.arena.allocator();
    const original = json.str(p, "name");
    if (original.len == 0) return;
    const short = try names.promptShort(a, original);
    if (short.len == 0) return;
    const full = try names.promptQualified(a, x.server.name, original);
    const slot = try l.seen.getOrPut(a, full);
    if (slot.found_existing) return;
    var args: std.ArrayList(prompt_mod.Arg) = .empty;
    for (json.arr(p, "arguments")) |arg| {
        const aname = json.str(arg, "name");
        if (aname.len == 0) continue;
        try args.append(a, .{
            .name = try a.dupe(u8, aname),
            .description = try a.dupe(u8, json.str(arg, "description")),
            .required = json.boolean(arg, "required"),
        });
    }
    try l.prompts.append(a, .{
        .client = x,
        .original = try a.dupe(u8, original),
        .name = full,
        .short = short,
        .description = try a.dupe(u8, json.str(p, "description")),
        .arguments = args.items,
    });
}

fn promptsListed(x: *Client, problem: ?[]const u8) void {
    if (x.fresh_prompts) |l| {
        x.fresh_prompts = null;
        if (problem == null) {
            x.prompt_catalog.deinit();
            x.prompt_catalog = l.arena;
            x.prompts = l.prompts.items;
            l.gpa.destroy(l);
        } else l.destroy();
    }
    if (problem) |why| if (!x.closed) if (x.events.warn) |f| f(x.events.ptr, x, why);
    const first = x.status == .connecting;
    if (first) x.init_prompts = false;
    const ready = first and !x.init_tools and !x.init_prompts;
    if (ready) x.status = .connected;
    if (ready) x.settle();
    if (ready or (!first and problem == null)) x.events.changed(x.events.ptr, x);
    if (x.prompts_again) {
        x.prompts_again = false;
        if (x.status == .connected) x.listPrompts() catch {};
    }
}

fn stopRetry(x: *Client) void {
    if (x.list_timer) |id| x.env.rt.cancelTimer(id);
    x.list_timer = null;
}

fn retryList(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
    const x: *Client = @ptrCast(@alignCast(ctx.?));
    x.list_timer = null;
    if (x.status == .connected) x.list() catch {};
}

/// Nothing uses the earlier lists any more: no call runs and the registry has
/// the new tools.
pub fn dropRetired(x: *Client) void {
    for (x.retired.items) |*a| a.deinit();
    x.retired.clearRetainingCapacity();
}

/// The annotations as `mcp_status` names them, or null.
pub fn statusAnnotations(a: Allocator, t: *const Tool) Allocator.Error!?json.Value {
    var out = json.emptyObject();
    for ([_][2][]const u8{ .{ "readOnlyHint", "readOnly" }, .{ "destructiveHint", "destructive" }, .{ "openWorldHint", "openWorld" } }) |pair| {
        if (json.get(t.annotations, pair[0])) |v| if (v == .bool) try json.put(a, &out, pair[1], v);
    }
    return if (out.object.count() > 0) out else null;
}

// ---- requests ---------------------------------------------------------------

const Answer = union(enum) {
    result: json.Value,
    err: struct { code: i64, message: []const u8 },
    failed: Failure,
};
const Handler = *const fn (*Client, Answer) Allocator.Error!void;

pub const CallOutcome = union(enum) { result: json.Value, failed: Failure };
pub const CallCont = struct { ctx: *anyopaque, func: *const fn (*anyopaque, *c.Runtime, CallOutcome) void };

/// Something the server has not answered yet.
const Request = struct {
    x: *Client,
    id: i64,
    started_ms: i64,
    /// From the start. Nothing moves it.
    limit_ms: u64,
    /// Without a sign of life; 0 does not matter.
    idle_ms: u64 = 0,
    alive_ms: i64,
    token: ?ids.Uuid = null,
    to: union(enum) { client: Handler, call: *Call, prompt: *PromptCall },

    fn take(r: *Request) void {
        const list_ = &r.x.pending;
        for (list_.items, 0..) |y, i| if (y == r) {
            _ = list_.orderedRemove(i);
            return;
        };
    }

    fn answer(r: *Request, a: Answer) void {
        const x = r.x;
        const to = r.to;
        r.take();
        x.env.rt.gpa.destroy(r);
        switch (to) {
            // Whoever drops the connection decides what comes next.
            .client => |f| if (!x.dropping) f(x, a) catch x.fail("Out of memory"),
            .call => |call| call.answered(a),
            .prompt => |p| p.answered(a),
        }
    }

    fn fail(r: *Request, f: Failure) void {
        r.answer(.{ .failed = f });
    }
};

fn ask(x: *Client, method: []const u8, params: json.Value, limit_ms: u64, handler: Handler) void {
    x.request(method, params, "", null, limit_ms, 0, null, .{ .client = handler }) catch x.fail("Out of memory");
}

fn request(x: *Client, method: []const u8, params: json.Value, target: []const u8, owner: ?*c.Scope, limit_ms: u64, idle_ms: u64, token: ?ids.Uuid, to: @FieldType(Request, "to")) Allocator.Error!void {
    const rt = x.env.rt;
    const l = x.link orelse {
        switch (to) {
            .call => |k| k.answered(.{ .failed = .{ .kind = .not_connected, .text = "The MCP server is not connected" } }),
            .prompt => |p| p.answered(.{ .failed = .{ .kind = .not_connected, .text = "The MCP server is not connected" } }),
            .client => {},
        }
        return;
    };
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var p = try json.shallowCopy(a, params);
    var meta = json.emptyObject();
    if (token) |*t| try json.put(a, &meta, "progressToken", .{ .string = t });
    if (x.modern) {
        try json.put(a, &meta, "io.modelcontextprotocol/protocolVersion", .{ .string = modern_version });
        try json.put(a, &meta, "io.modelcontextprotocol/clientInfo", try json.object(a, x.clientInfo()));
        try json.put(a, &meta, "io.modelcontextprotocol/clientCapabilities", try json.object(a, .{ .roots = .{ .listChanged = true } }));
    }
    if (meta.object.count() > 0) try json.put(a, &p, "_meta", meta);
    const id = x.next_id;
    x.next_id += 1;
    const now = util.monoMs(rt.io);
    const r = try rt.gpa.create(Request);
    errdefer rt.gpa.destroy(r);
    r.* = .{ .x = x, .id = id, .started_ms = now, .alive_ms = now, .limit_ms = limit_ms, .idle_ms = idle_ms, .token = token, .to = to };
    try x.pending.append(rt.gpa, r);
    errdefer _ = x.pending.pop();
    try x.tick();
    const message = try json.object(a, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = p });
    l.vtable.send(l.ptr, .{ .message = message, .id = id, .method = method, .target = target, .version = x.version, .modern = x.modern, .owner = owner });
}

/// Tells the server that the workspace roots changed (e.g. EnterWorktree/ExitWorktree).
pub fn notifyRootsChanged(x: *Client) void {
    if (x.status == .connected) x.notify("notifications/roots/list_changed", null);
}

fn notify(x: *Client, method: []const u8, params: ?json.Value) void {
    const l = x.link orelse return;
    var arena: std.heap.ArenaAllocator = .init(x.env.rt.gpa);
    defer arena.deinit();
    const message = json.object(arena.allocator(), .{ .jsonrpc = "2.0", .method = method, .params = params }) catch return;
    l.vtable.send(l.ptr, .{ .message = message, .method = method, .version = x.version, .modern = x.modern });
}

/// Looks at every open request as long as there is one.
fn tick(x: *Client) Allocator.Error!void {
    if (x.tick_timer != null) return;
    x.tick_timer = try x.env.rt.after(tick_ms, .{ .ctx = x, .func = onTick });
}

fn onTick(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
    const x: *Client = @ptrCast(@alignCast(ctx.?));
    x.tick_timer = null;
    x.in_tick = true;
    x.look(rt);
    x.in_tick = false;
    if (x.closed) return rt.gpa.destroy(x);
    if (x.pending.items.len > 0 or x.queue.items.len > 0) x.tick() catch {};
}

fn look(x: *Client, rt: *c.Runtime) void {
    const now = util.monoMs(rt.io);
    // Answers change the list, so look again from the start after each.
    var i: usize = 0;
    while (i < x.pending.items.len) {
        const r = x.pending.items[i];
        const canceled = (r.to == .call and r.to.call.call.cancel.requested()) or (r.to == .prompt and r.to.prompt.cancel.requested());
        const late = now - r.started_ms >= r.limit_ms;
        const silent = r.idle_ms > 0 and now - r.alive_ms >= r.idle_ms;
        if (!canceled and !late and !silent) {
            i += 1;
            continue;
        }
        const id = r.id;
        if (x.link) |l| l.vtable.abort(l.ptr, id);
        if (r.to == .call or r.to == .prompt) x.giveUp(id, if (canceled) "The user cancelled the call" else "Request timed out");
        var buf: [160]u8 = undefined;
        r.fail(if (canceled) .{ .kind = .canceled, .text = "The call was cancelled" } else .{
            .kind = .timeout,
            .text = if (silent and !late) std.fmt.bufPrint(&buf, "MCP tool call timed out: no response or progress for {d} ms", .{r.idle_ms}) catch "timed out" else std.fmt.bufPrint(&buf, "MCP request timed out after {d} ms", .{r.limit_ms}) catch "timed out",
        });
        if (x.closed) return;
        i = 0;
    }
    i = 0;
    while (i < x.queue.items.len) {
        const k = x.queue.items[i];
        const canceled = k.call.cancel.requested();
        const late = k.wait_deadline_ms > 0 and now >= k.wait_deadline_ms;
        if (!canceled and !late) {
            i += 1;
            continue;
        }
        // Only the call gives up; others may need the connection.
        _ = x.queue.orderedRemove(i);
        k.finish(.{ .failed = if (canceled)
            .{ .kind = .canceled, .text = "The call was cancelled" }
        else
            .{ .kind = .timeout, .text = "MCP connection recovery timed out." } });
        if (x.closed) return;
        i = 0;
    }
    if (x.stale_ms) |since| if (now - since >= renew_ms or !x.calling()) x.renew();
}

/// Whether a call has no answer yet.
fn calling(x: *const Client) bool {
    for (x.pending.items) |r| if (r.to == .call or r.to == .prompt) return true;
    return false;
}

/// Leaves the session that the server forgot. Whoever waits gets a new one.
fn renew(x: *Client) void {
    x.drop("The session of the MCP server ended");
    if (x.closed) return;
    x.status = .disconnected;
    if (x.queue.items.len > 0) x.connect(.{});
}

fn giveUp(x: *Client, id: i64, why: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(x.env.rt.gpa);
    defer arena.deinit();
    x.notify("notifications/cancelled", json.object(arena.allocator(), .{ .requestId = id, .reason = why }) catch return);
}

fn find(x: *Client, id: i64) ?*Request {
    for (x.pending.items) |r| if (r.id == id) return r;
    return null;
}

fn onFailed(ptr: *anyopaque, id: i64, f: Failure) void {
    const x: *Client = @ptrCast(@alignCast(ptr));
    if (x.find(id)) |r| r.fail(f);
}

fn onClosed(ptr: *anyopaque, why: []const u8) void {
    const x: *Client = @ptrCast(@alignCast(ptr));
    if (x.status == .connecting) {
        if (std.mem.eql(u8, why, http.unauthorized_text)) return x.needsAuth(.{ .kind = .unauthorized, .text = why });
        // It ended because of the first question: ask the older one.
        if (x.modern and x.server.kind == .stdio and !x.pinsModern()) {
            while (x.pending.items.len > 0) {
                const r = x.pending.items[0];
                r.take();
                x.env.rt.gpa.destroy(r);
            }
            const started = std.mem.find(u8, why, "ENOENT") == null;
            if (started) return x.begin(false);
        }
        return x.fail(why);
    }
    x.fail(why);
}

/// Something without being asked from the SDK host.
pub fn deliver(x: *Client, v: json.Value) void {
    if (x.link != null) onMessage(x, v);
}

fn onMessage(ptr: *anyopaque, v: json.Value) void {
    const x: *Client = @ptrCast(@alignCast(ptr));
    if (v == .array) {
        for (v.array.items) |y| if (y != .array) onMessage(ptr, y);
        return;
    }
    const method = json.str(v, "method");
    const id = json.get(v, "id") orelse .null;
    if (method.len > 0) return if (id == .null) x.told(method, json.get(v, "params") orelse .null) else x.asked(id, method);
    if (id != .integer) return;
    const r = x.find(id.integer) orelse return;
    if (json.get(v, "error")) |e| if (e != .null) return r.answer(.{ .err = .{ .code = json.int(e, "code"), .message = transport.errorText(v).? } });
    r.answer(.{ .result = json.get(v, "result") orelse .null });
}

fn told(x: *Client, method: []const u8, params: json.Value) void {
    if (std.mem.eql(u8, method, "notifications/tools/list_changed")) {
        if (x.status == .connected) x.list() catch {};
    } else if (std.mem.eql(u8, method, "notifications/prompts/list_changed")) {
        if (x.status == .connected and x.has_prompts) x.listPrompts() catch {};
    } else if (std.mem.eql(u8, method, "notifications/progress")) {
        const token = json.str(params, "progressToken");
        for (x.pending.items) |r| if (r.token) |*t| if (std.mem.eql(u8, t, token)) {
            r.alive_ms = util.monoMs(x.env.rt.io);
        };
    }
}

fn asked(x: *Client, id: json.Value, method: []const u8) void {
    const l = x.link orelse return;
    var arena: std.heap.ArenaAllocator = .init(x.env.rt.gpa);
    defer arena.deinit();
    const v = x.reply(arena.allocator(), id, method) catch return;
    l.vtable.send(l.ptr, .{ .message = v, .version = x.version, .modern = x.modern });
}

fn reply(x: *Client, a: Allocator, id: json.Value, method: []const u8) Allocator.Error!json.Value {
    if (std.mem.eql(u8, method, "ping")) return json.object(a, .{ .jsonrpc = "2.0", .id = id, .result = json.emptyObject() });
    if (!std.mem.eql(u8, method, "roots/list")) return json.object(a, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32601, .message = "Method not found" } });
    var roots = json.emptyArray(a);
    for (x.env.roots) |dir| try json.push(&roots, try json.object(a, .{ .uri = try fileUri(a, dir), .name = util.basename(dir) }));
    return json.object(a, .{ .jsonrpc = "2.0", .id = id, .result = .{ .roots = roots } });
}

// Copied from oi dafb92a `plane/mcp.zig`, MIT (see THIRD_PARTY_NOTICES.md).
fn fileUri(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "file://");
    for (path) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "-._~/", ch) != null) try out.append(a, ch) else try out.print(a, "%{X:0>2}", .{ch});
    }
    return out.items;
}

// ---- calls ------------------------------------------------------------------

const Call = struct {
    x: *Client,
    call: *c.ToolCall,
    original: []const u8,
    args: json.Value,
    cont: CallCont,
    /// Verify the refreshed tool contract after a reconnect or session renewal.
    verify_tool: ?*const Tool = null,
    verify_lazy: bool = true,
    reconnected: bool = false,
    /// Deadline while waiting in `x.queue` for connection recovery.
    wait_deadline_ms: i64 = 0,
    /// Captured from `Client.status`/`Client.problem` in `settle()` so `connected()` never reads a destroyed client.
    connect_kind: Failure.Kind = .not_connected,
    connect_error: ?[]const u8 = null,
    /// The server forgot the session once; the call did not run then.
    retried: bool = false,

    fn start(k: *Call) void {
        const x = k.x;
        if (x.status == .connected and x.stale_ms == null) {
            if (k.reconnected) {
                k.reconnected = false;
                if (k.verify_tool) |expected| {
                    if (k.contractFailure(expected)) |why| return k.finish(.{ .failed = .{ .kind = .status, .text = why } });
                }
            }
            return k.send() catch k.finish(.{ .failed = .{ .kind = .transport, .text = "Out of memory" } });
        }
        if (x.stale_ms != null or x.status == .connecting) return k.wait();
        if (x.status == .disconnected and x.server.isRemote()) {
            k.wait();
            return x.connect(.{});
        }
        k.finish(.{ .failed = x.unavailable() });
    }

    fn contractFailure(k: *Call, expected: *const Tool) ?[]const u8 {
        const x = k.x;
        const a = k.call.arena;
        if (x.problem.len > 0) {
            return std.fmt.allocPrint(a, "Failed to refresh tools from MCP server \"{s}\" during recovery: {s}", .{ x.server.name, x.problem }) catch x.problem;
        }
        const current: *const Tool = for (x.tools) |*t| {
            if (std.mem.eql(u8, t.qualified, expected.qualified)) break t;
        } else {
            return std.fmt.allocPrint(a, "MCP tool '{s}' is no longer available after recovery.", .{expected.qualified}) catch "MCP tool is no longer available after recovery.";
        };
        if (current != expected and !contractEql(expected, current)) {
            if (k.verify_lazy) {
                return std.fmt.allocPrint(a, "MCP tool '{s}' changed during recovery. Call mcp_get and request the tool again.", .{expected.qualified}) catch "MCP tool changed during recovery. Call mcp_get and request the tool again.";
            }
            return std.fmt.allocPrint(a, "MCP tool '{s}' changed during recovery. Wait for the updated tool definition and request it again.", .{expected.qualified}) catch "MCP tool changed during recovery. Wait for the updated tool definition and request it again.";
        }
        return null;
    }

    /// Until there is a connection, or the call is cancelled or times out.
    fn wait(k: *Call) void {
        const x = k.x;
        k.reconnected = true;
        k.wait_deadline_ms = util.monoMs(x.env.rt.io) +| @as(i64, @intCast(x.requestMs()));
        x.queue.append(x.env.rt.gpa, k) catch @panic("out of memory"); // the call would wait for ever
        x.tick() catch {};
    }

    fn connected(ctx: ?*anyopaque, _: *c.Runtime, r: c.Runtime.Result) void {
        const k: *Call = @ptrCast(@alignCast(ctx.?));
        if (k.call.cancel.requested()) return k.finish(.{ .failed = .{ .kind = .canceled, .text = "The call was cancelled" } });
        // The client may be gone by now, but only when it failed.
        if (!r.ok) return k.finish(.{ .failed = .{ .kind = k.connect_kind, .text = k.connect_error orelse "The MCP server is not connected" } });
        k.start();
    }

    fn send(k: *Call) Allocator.Error!void {
        const x = k.x;
        var arena: std.heap.ArenaAllocator = .init(x.env.rt.gpa);
        defer arena.deinit();
        const params = try json.object(arena.allocator(), .{ .name = k.original, .arguments = k.args });
        const hard = std.math.clamp(x.server.timeout_ms orelse envMs(x, "MCP_TOOL_TIMEOUT") orelse default_tool_ms, 1000, max_tool_ms);
        try x.request("tools/call", params, k.original, k.call.scope, hard, x.idleMs(hard), ids.newUuid(x.env.rt.io), .{ .call = k });
    }

    fn answered(k: *Call, a: Answer) void {
        const x = k.x;
        switch (a) {
            .result => |v| {
                const kind = json.str(v, "resultType");
                if (std.mem.eql(u8, kind, "input_required") or std.mem.eql(u8, kind, "task"))
                    return k.finish(.{ .failed = .{ .kind = .status, .text = "MCP server requested an unsupported interactive result" } });
                k.finish(.{ .result = v });
            },
            .err => |e| k.finish(.{ .failed = .{ .kind = .status, .text = e.message } }),
            .failed => |f| switch (f.kind) {
                .session_lost => {
                    if (x.closed) return k.finish(.{ .failed = f });
                    if (k.retried) return k.finish(.{ .failed = f });
                    k.retried = true;
                    // Calls that were sent with this one probably hear the
                    // same; dropping the connection now would fail them.
                    if (x.status == .connected and x.stale_ms == null) x.stale_ms = util.monoMs(x.env.rt.io);
                    k.start();
                    if (x.stale_ms != null and !x.calling()) x.renew();
                },
                .unauthorized => {
                    if (!x.closed and x.status == .connected) x.needsAuth(f);
                    k.finish(.{ .failed = f });
                },
                .insufficient_scope => {
                    if (!x.closed) x.events.needs_auth(x.events.ptr, x, true, f.challenge);
                    k.finish(.{ .failed = f });
                },
                else => k.finish(.{ .failed = f }),
            },
        }
    }

    fn finish(k: *Call, o: CallOutcome) void {
        const cont = k.cont;
        cont.func(cont.ctx, k.call.scope.rt, o);
    }
};

fn idleMs(x: *const Client, hard: u64) u64 {
    if (x.server.kind == .sdk) return 0;
    const raw = util.trimSpace(util.getenv(x.env.rt.env, "QODER_MCP_TOOL_IDLE_TIMEOUT"));
    const own: ?u64 = std.fmt.parseInt(u64, raw, 10) catch null;
    if (own != null and own.? == 0) return 0;
    const base = own orelse @as(u64, if (x.server.isRemote()) remote_idle_ms else stdio_idle_ms);
    return @min(@max(base, x.server.timeout_ms orelse 0, 1000), hard);
}

fn unavailable(x: *const Client) Failure {
    return .{ .kind = if (x.status == .auth_required) .unauthorized else .not_connected, .text = if (x.problem.len > 0) x.problem else "The MCP server is not connected" };
}

/// Calls a tool by the server's own name. `args` must stay valid until the
/// continuation ran. That happens exactly once, on the main thread, and can be
/// at once when nothing can be sent.
pub fn callTool(x: *Client, call: *c.ToolCall, original: []const u8, args: json.Value, cont: CallCont) void {
    const k = call.arena.create(Call) catch return cont.func(cont.ctx, x.env.rt, .{ .failed = .{ .kind = .transport, .text = "Out of memory" } });
    k.* = .{ .x = x, .call = call, .original = original, .args = args, .cont = cont };
    k.start();
}

/// Like `callTool`, for `mcp_call`: if the client had to reconnect before
/// sending, refuses the call if `expected` disappeared or its definition
/// changed during recovery.
pub fn callToolVerified(x: *Client, call: *c.ToolCall, expected: *const Tool, args: json.Value, cont: CallCont) void {
    x.callToolVerifiedMode(call, expected, args, true, cont);
}

/// Like `callToolVerified`, distinguishing lazy (`mcp_call`) and direct eager
/// invocations for recovery error wording.
pub fn callToolVerifiedMode(x: *Client, call: *c.ToolCall, expected: *const Tool, args: json.Value, is_lazy: bool, cont: CallCont) void {
    const k = call.arena.create(Call) catch return cont.func(cont.ctx, x.env.rt, .{ .failed = .{ .kind = .transport, .text = "Out of memory" } });
    k.* = .{ .x = x, .call = call, .original = expected.original, .args = args, .cont = cont, .verify_tool = expected, .verify_lazy = is_lazy };
    k.start();
}

const PromptCall = struct {
    x: *Client,
    rt: *c.Runtime,
    cancel: *const c.Cancel,
    cont: CallCont,

    fn answered(p: *PromptCall, a: Answer) void {
        const x = p.x;
        switch (a) {
            .result => |v| p.finish(.{ .result = v }),
            .err => |e| p.finish(.{ .failed = .{ .kind = .status, .text = e.message } }),
            .failed => |f| {
                switch (f.kind) {
                    .unauthorized => if (!x.closed and x.status == .connected) x.needsAuth(f),
                    .insufficient_scope => if (!x.closed) x.events.needs_auth(x.events.ptr, x, true, f.challenge),
                    else => {},
                }
                p.finish(.{ .failed = f });
            },
        }
    }

    fn finish(p: *PromptCall, o: CallOutcome) void {
        const rt = p.rt;
        const cont = p.cont;
        rt.gpa.destroy(p);
        cont.func(cont.ctx, rt, o);
    }
};

/// Calls `prompts/get` by the server's own prompt name. Calls `cont` exactly
/// once on the main thread (possibly immediately when not connected).
pub fn getPrompt(x: *Client, scope: *c.Scope, original: []const u8, args: json.Value, cont: CallCont) void {
    if (x.status != .connected) return cont.func(cont.ctx, x.env.rt, .{ .failed = x.unavailable() });
    const gpa = x.env.rt.gpa;
    const p = gpa.create(PromptCall) catch return cont.func(cont.ctx, x.env.rt, .{ .failed = .{ .kind = .transport, .text = "Out of memory" } });
    p.* = .{ .x = x, .rt = x.env.rt, .cancel = &scope.cancel, .cont = cont };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const params = json.object(arena.allocator(), .{ .name = original, .arguments = args }) catch return p.finish(.{ .failed = .{ .kind = .transport, .text = "Out of memory" } });
    x.request("prompts/get", params, original, scope, x.requestMs(), 0, null, .{ .prompt = p }) catch p.finish(.{ .failed = .{ .kind = .transport, .text = "Out of memory" } });
}

// ---- tests ------------------------------------------------------------------

/// A server that never says anything by itself.
const Silent = struct {
    fn send(_: *anyopaque, _: transport.Outgoing) void {}
    fn abort(_: *anyopaque, _: i64) void {}
    fn close(_: *anyopaque) void {}
    fn changed(_: *anyopaque, _: *Client) void {}
    fn needsAuthNow(_: *anyopaque, _: *Client, _: bool, _: []const u8) void {}
};

test "mcp client: the list of tools" {
    const testing = std.testing;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env: Env = .{ .rt = t.rt, .cwd = "/", .roots = &.{} };
    var nothing: u8 = 0;
    const x = try create(&env, &.{ .name = "s", .scope = .user, .source = "test", .kind = .stdio }, .{ .ptr = &nothing, .changed = Silent.changed, .needs_auth = Silent.needsAuthNow });
    x.link = .{ .ptr = &nothing, .vtable = &.{ .send = Silent.send, .abort = Silent.abort, .close = Silent.close } };
    x.status = .connected;
    // Three tools with the same name are as bad as two.
    try x.list();
    x.deliver(json.parseOrNull(a, "{\"id\":1,\"result\":{\"tools\":[{\"name\":\"a b\"},{\"name\":\"a_b\"},{\"name\":\"a.b\"},{\"name\":\"c\"}]}}").?);
    try testing.expectEqual(1, x.tools.len);
    // Two failures in a row wait for one retry, which ends with the client.
    for ([_][]const u8{ "{\"id\":2,\"error\":{}}", "{\"id\":3,\"error\":{}}" }) |answer| {
        try x.list();
        x.deliver(json.parseOrNull(a, answer).?);
    }
    const ticking: usize = @intFromBool(x.tick_timer != null);
    try testing.expectEqual(1 + ticking, t.rt.timers.items.len);
    x.destroy();
    try testing.expectEqual(0, t.rt.timers.items.len);
}

test "mcp client: prompts discovery, paging, list_changed and getPrompt" {
    const testing = std.testing;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env: Env = .{ .rt = t.rt, .cwd = "/", .roots = &.{} };
    var nothing: u8 = 0;
    const x = try create(&env, &.{ .name = "my server", .scope = .user, .source = "test", .kind = .stdio }, .{ .ptr = &nothing, .changed = Silent.changed, .needs_auth = Silent.needsAuthNow });
    defer x.destroy();
    x.link = .{ .ptr = &nothing, .vtable = &.{ .send = Silent.send, .abort = Silent.abort, .close = Silent.close } };
    x.status = .connecting;
    x.deadline_ms = util.monoMs(t.rt.io) + 60_000;
    x.initialize();
    // Server declares prompts only (no tools capability): settles once paged prompts/list finishes.
    x.deliver(json.parseOrNull(a, "{\"id\":1,\"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"prompts\":{\"listChanged\":true}}}}").?);
    try testing.expectEqual(.connecting, x.status);
    try testing.expect(x.has_prompts and !x.has_tools);
    x.deliver(json.parseOrNull(a, "{\"id\":2,\"result\":{\"prompts\":[{\"name\":\"  Greet User \",\"description\":\"Says hi\",\"arguments\":[{\"name\":\"who\",\"required\":true}]}],\"nextCursor\":\"p2\"}}").?);
    try testing.expectEqual(.connecting, x.status);
    x.deliver(json.parseOrNull(a, "{\"id\":3,\"result\":{\"prompts\":[{\"name\":\"plain\"}]}}").?);
    try testing.expectEqual(.connected, x.status);
    try testing.expectEqual(2, x.prompts.len);
    try testing.expectEqualStrings("mcp__my_server__Greet-User", x.prompts[0].name);
    try testing.expectEqualStrings("  Greet User ", x.prompts[0].original);
    try testing.expectEqualStrings("who", x.prompts[0].arguments[0].name);
    try testing.expect(x.prompts[0].arguments[0].required);
    try testing.expectEqualStrings("mcp__my_server__plain", x.prompts[1].name);

    // notifications/prompts/list_changed refreshes the catalog.
    x.deliver(json.parseOrNull(a, "{\"method\":\"notifications/prompts/list_changed\"}").?);
    x.deliver(json.parseOrNull(a, "{\"id\":4,\"result\":{\"prompts\":[{\"name\":\"updated\"}]}}").?);
    try testing.expectEqual(1, x.prompts.len);
    try testing.expectEqualStrings("mcp__my_server__updated", x.prompts[0].name);

    // getPrompt returns the server's messages.
    const Got = struct {
        done: bool = false,
        text: []const u8 = "",
        a: Allocator,
        fn on(ctx: *anyopaque, _: *c.Runtime, o: CallOutcome) void {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            g.done = true;
            if (o == .result) g.text = json.stringify(g.a, o.result) catch "";
        }
    };
    var got: Got = .{ .a = a };
    var scope: c.Scope = undefined;
    scope.cancel = .{};
    x.getPrompt(&scope, "updated", json.emptyObject(), .{ .ctx = &got, .func = Got.on });
    x.deliver(json.parseOrNull(a, "{\"id\":5,\"result\":{\"messages\":[{\"role\":\"user\",\"content\":{\"type\":\"text\",\"text\":\"MCP-PROMPT-OK\"}}]}}").?);
    try testing.expect(got.done);
    try testing.expect(std.mem.find(u8, got.text, "MCP-PROMPT-OK") != null);

    // Disconnecting clears cached prompts so a reconnect without prompts does not keep stale ones.
    x.disconnect(.disconnected);
    try testing.expectEqual(0, x.prompts.len);
}

test "mcp client: _meta.ui.visibility filtering and list_changed" {
    const testing = std.testing;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Unit-level visibility rule matrix matching QC mcpAppToolMetadata.ts.
    const Cases = struct { []const u8, bool };
    for ([_]Cases{
        .{ "{}", true },
        .{ "{\"_meta\":null}", true },
        .{ "{\"_meta\":\"x\"}", true },
        .{ "{\"_meta\":{}}", true },
        .{ "{\"_meta\":{\"ui\":null}}", true },
        .{ "{\"_meta\":{\"ui\":{}}}", true },
        .{ "{\"_meta\":{\"ui\":{\"resourceUri\":\"ui://x\"}}}", true },
        .{ "{\"_meta\":{\"ui\":{\"visibility\":[\"model\"]}}}", true },
        .{ "{\"_meta\":{\"ui\":{\"visibility\":[\"model\",\"app\"]}}}", true },
        .{ "{\"_meta\":{\"ui\":{\"visibility\":[\"app\",\"model\"]}}}", true },
        .{ "{\"_meta\":{\"ui\":{\"visibility\":[\"app\"]}}}", false },
        .{ "{\"_meta\":{\"ui\":{\"visibility\":[]}}}", false },
        .{ "{\"_meta\":{\"ui\":{\"visibility\":\"app\"}}}", false },
        .{ "{\"_meta\":{\"ui\":{\"visibility\":\"model\"}}}", false },
        .{ "{\"_meta\":{\"ui\":{\"visibility\":null}}}", false },
        .{ "{\"_meta\":{\"ui\":{\"visibility\":true}}}", false },
        .{ "{\"_meta\":{\"ui\":{\"visibility\":{}}}}", false },
    }) |tc| {
        try testing.expectEqual(tc[1], isVisibleToModel(json.parseOrNull(a, tc[0]).?));
    }

    const env: Env = .{ .rt = t.rt, .cwd = "/", .roots = &.{} };
    var nothing: u8 = 0;
    const x = try create(&env, &.{ .name = "s", .scope = .user, .source = "test", .kind = .stdio }, .{ .ptr = &nothing, .changed = Silent.changed, .needs_auth = Silent.needsAuthNow });
    defer x.destroy();
    x.link = .{ .ptr = &nothing, .vtable = &.{ .send = Silent.send, .abort = Silent.abort, .close = Silent.close } };
    x.status = .connected;

    // App-only and malformed tools are dropped, and an app-only tool with a colliding
    // normalized name does not suppress the model-visible tool.
    try x.list();
    x.deliver(json.parseOrNull(a,
        \\{"id":1,"result":{"tools":[
        \\  {"name":"open"},
        \\  {"name":"both","_meta":{"ui":{"visibility":["model","app"]}}},
        \\  {"name":"app_only","_meta":{"ui":{"visibility":["app"]}}},
        \\  {"name":"bad_str","_meta":{"ui":{"visibility":"app"}}},
        \\  {"name":"bad_null","_meta":{"ui":{"visibility":null}}},
        \\  {"name":"same name","_meta":{"ui":{"visibility":["app"]}}},
        \\  {"name":"same_name"}
        \\]}}
    ).?);
    try testing.expectEqual(3, x.tools.len);
    try testing.expectEqualStrings("open", x.tools[0].original);
    try testing.expectEqualStrings("both", x.tools[1].original);
    try testing.expectEqualStrings("same_name", x.tools[2].original);

    // notifications/tools/list_changed updates visibility dynamically.
    x.deliver(json.parseOrNull(a, "{\"method\":\"notifications/tools/list_changed\"}").?);
    x.deliver(json.parseOrNull(a,
        \\{"id":2,"result":{"tools":[
        \\  {"name":"open","_meta":{"ui":{"visibility":["app"]}}},
        \\  {"name":"app_only","_meta":{"ui":{"visibility":["model","app"]}}}
        \\]}}
    ).?);
    try testing.expectEqual(1, x.tools.len);
    try testing.expectEqualStrings("app_only", x.tools[0].original);
}

test "mcp client: callToolVerified checks contract after reconnect and honors MCP_TIMEOUT" {
    const testing = std.testing;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    try t.env.put("MCP_TIMEOUT", "150");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Recorder = struct {
        sent_calls: usize = 0,
        fn send(ptr: *anyopaque, m: transport.Outgoing) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, m.method, "tools/call")) self.sent_calls += 1;
        }
        fn abort(_: *anyopaque, _: i64) void {}
        fn close(_: *anyopaque) void {}
    };
    const Got = struct {
        done: bool = false,
        ok: bool = false,
        kind: ?Failure.Kind = null,
        text: []const u8 = "",
        a: Allocator,
        fn on(ctx: *anyopaque, _: *c.Runtime, o: CallOutcome) void {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            g.done = true;
            switch (o) {
                .result => g.ok = true,
                .failed => |f| {
                    g.ok = false;
                    g.kind = f.kind;
                    g.text = g.a.dupe(u8, f.text) catch "";
                },
            }
        }
    };

    var rec: Recorder = .{};
    const env: Env = .{ .rt = t.rt, .cwd = "/", .roots = &.{} };
    var nothing: u8 = 0;
    const x = try create(&env, &.{ .name = "remote", .scope = .user, .source = "test", .kind = .http, .url = "http://127.0.0.1:1/mcp" }, .{ .ptr = &nothing, .changed = Silent.changed, .needs_auth = Silent.needsAuthNow });
    defer x.destroy();
    x.link = .{ .ptr = &rec, .vtable = &.{ .send = Recorder.send, .abort = Recorder.abort, .close = Recorder.close } };
    x.status = .connected;

    try x.list();
    x.deliver(json.parseOrNull(a, "{\"id\":1,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"v1\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}}]}}").?);
    try testing.expectEqual(1, x.tools.len);
    const v1_tool = &x.tools[0];

    var scope: c.Scope = undefined;
    scope.rt = t.rt;
    scope.cancel = .{};
    var call_obj: c.ToolCall = .{ .id = "c1", .name = "mcp_call", .input = json.emptyObject(), .arena = a, .scope = &scope, .cancel = &scope.cancel, .message_uuid = @splat('0') };

    // 1. Reconnect with changed schema refuses without sending tools/call.
    x.status = .connecting;
    var got: Got = .{ .a = a };
    x.callToolVerified(&call_obj, v1_tool, json.parseOrNull(a, "{\"text\":\"hi\"}").?, .{ .ctx = &got, .func = Got.on });
    try x.list();
    x.deliver(json.parseOrNull(a, "{\"id\":2,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"v1\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"msg\":{\"type\":\"string\"}},\"required\":[\"msg\"]}}]}}").?);
    t.rt.pumpUntil(&got.done);
    try testing.expect(!got.ok);
    try testing.expect(std.mem.find(u8, got.text, "changed during recovery. Call mcp_get") != null);
    try testing.expectEqual(0, rec.sent_calls);

    // 2. Reconnect where tool became app-only refuses as no longer available.
    const v2_tool = &x.tools[0];
    x.status = .connecting;
    got = .{ .a = a };
    x.callToolVerified(&call_obj, v2_tool, json.parseOrNull(a, "{\"msg\":\"hi\"}").?, .{ .ctx = &got, .func = Got.on });
    try x.list();
    x.deliver(json.parseOrNull(a, "{\"id\":3,\"result\":{\"tools\":[{\"name\":\"echo\",\"_meta\":{\"ui\":{\"visibility\":[\"app\"]}}}]}}").?);
    t.rt.pumpUntil(&got.done);
    try testing.expect(!got.ok);
    try testing.expect(std.mem.find(u8, got.text, "no longer available after recovery") != null);
    try testing.expectEqual(0, rec.sent_calls);

    // 3. Reconnect with identical contract sends tools/call.
    try x.list();
    x.deliver(json.parseOrNull(a, "{\"id\":4,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"v1\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"msg\":{\"type\":\"string\"}},\"required\":[\"msg\"]}}]}}").?);
    const v3_tool = &x.tools[0];
    x.status = .connecting;
    got = .{ .a = a };
    x.callToolVerified(&call_obj, v3_tool, json.parseOrNull(a, "{\"msg\":\"hi\"}").?, .{ .ctx = &got, .func = Got.on });
    try x.list();
    x.deliver(json.parseOrNull(a, "{\"id\":5,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"v1\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"msg\":{\"type\":\"string\"}},\"required\":[\"msg\"]}}]}}").?);
    // Drain queued completion so Call.connected sends tools/call (id 6).
    t.rt.pumpOnce();
    try testing.expectEqual(1, rec.sent_calls);
    x.deliver(json.parseOrNull(a, "{\"id\":6,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}").?);
    try testing.expect(got.done and got.ok);

    // 4. Reconnect wait honors MCP_TIMEOUT (150ms).
    x.status = .connecting;
    got = .{ .a = a };
    const started = util.monoMs(testing.io);
    x.callToolVerified(&call_obj, v3_tool, json.parseOrNull(a, "{\"msg\":\"hi\"}").?, .{ .ctx = &got, .func = Got.on });
    t.rt.pumpUntil(&got.done);
    try testing.expect(!got.ok);
    try testing.expectEqual(.timeout, got.kind.?);
    try testing.expectEqualStrings("MCP connection recovery timed out.", got.text);
    try testing.expect(util.monoMs(testing.io) - started < 1500);

    // 5. Reconnect hitting 401 preserves `.unauthorized` failure kind for queued calls.
    x.status = .connecting;
    got = .{ .a = a };
    x.callToolVerified(&call_obj, v3_tool, json.parseOrNull(a, "{\"msg\":\"hi\"}").?, .{ .ctx = &got, .func = Got.on });
    x.needsAuth(.{ .kind = .unauthorized, .text = "Unauthorized" });
    t.rt.pumpUntil(&got.done);
    try testing.expect(!got.ok);
    try testing.expectEqual(.unauthorized, got.kind.?);

    // 6. Huge MCP_TIMEOUT is clamped safely without i64 cast/addition overflow.
    try t.env.put("MCP_TIMEOUT", "18446744073709551615");
    try testing.expectEqual(max_tool_ms, x.requestMs());
}

test "mcp client: handshake and initial tools/list each get full MCP_TIMEOUT" {
    const testing = std.testing;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    try t.env.put("MCP_TIMEOUT", "220");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Delayed = struct {
        const Self = @This();
        client: *Client = undefined,
        a: Allocator,
        init_delay_ms: u64 = 140,
        list_delay_ms: u64 = 140,
        timer: ?c.Runtime.TimerId = null,

        const Reply = struct { self: *Self, msg: json.Value };

        fn send(ptr: *anyopaque, m: transport.Outgoing) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const id = m.id orelse return;
            const delay: u64 = if (std.mem.eql(u8, m.method, "initialize"))
                self.init_delay_ms
            else if (std.mem.eql(u8, m.method, "tools/list"))
                self.list_delay_ms
            else
                return;
            const body = if (std.mem.eql(u8, m.method, "initialize"))
                std.fmt.allocPrint(self.a, "{{\"id\":{d},\"result\":{{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{{\"tools\":{{}}}}}}}}", .{id}) catch return
            else
                std.fmt.allocPrint(self.a, "{{\"id\":{d},\"result\":{{\"tools\":[{{\"name\":\"echo\",\"inputSchema\":{{\"type\":\"object\"}}}}]}}}}", .{id}) catch return;
            const r = self.a.create(Reply) catch return;
            r.* = .{ .self = self, .msg = json.parseOrNull(self.a, body).? };
            self.timer = self.client.env.rt.after(delay, .{
                .ctx = r,
                .func = struct {
                    fn on(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
                        const rep: *Reply = @ptrCast(@alignCast(ctx.?));
                        rep.self.timer = null;
                        rep.self.client.deliver(rep.msg);
                    }
                }.on,
            }) catch null;
        }
        fn cancelPending(self: *@This()) void {
            if (self.timer) |tid| {
                self.client.env.rt.cancelTimer(tid);
                self.timer = null;
            }
        }
        fn abort(ptr: *anyopaque, _: i64) void {
            @as(*@This(), @ptrCast(@alignCast(ptr))).cancelPending();
        }
        fn close(ptr: *anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(ptr))).cancelPending();
        }
        fn changed(_: *anyopaque, _: *Client) void {}
        fn needsAuth(_: *anyopaque, _: *Client, _: bool, _: []const u8) void {}
    };

    var d: Delayed = .{ .a = a };
    const env: Env = .{ .rt = t.rt, .cwd = "/", .roots = &.{} };
    const x = try create(&env, &.{ .name = "slow", .scope = .user, .source = "test", .kind = .stdio }, .{ .ptr = &d, .changed = Delayed.changed, .needs_auth = Delayed.needsAuth });
    defer x.destroy();
    d.client = x;
    x.link = .{ .ptr = &d, .vtable = &.{ .send = Delayed.send, .abort = Delayed.abort, .close = Delayed.close } };
    x.status = .connecting;
    x.deadline_ms = util.monoMs(t.rt.io) + @as(i64, @intCast(x.requestMs()));
    var settled_ok = false;
    try x.waiters.append(t.rt.gpa, .{
        .ctx = &settled_ok,
        .func = struct {
            fn on(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
                @as(*bool, @ptrCast(@alignCast(ctx.?))).* = true;
            }
        }.on,
    });
    x.initialize();
    t.rt.pumpUntil(&settled_ok);

    // 140ms initialize + 140ms tools/list = 280ms > 220ms, yet each phase is under 220ms:
    // client must settle connected WITH its tools.
    try testing.expectEqual(.connected, x.status);
    try testing.expectEqualStrings("", x.problem);
    try testing.expectEqual(1, x.tools.len);
    try testing.expectEqualStrings("echo", x.tools[0].original);

    // Nearest failing case: tools/list alone exceeding MCP_TIMEOUT still times out cleanly.
    var d_slow: Delayed = .{ .a = a, .init_delay_ms = 20, .list_delay_ms = 350 };
    const x2 = try create(&env, &.{ .name = "too-slow-list", .scope = .user, .source = "test", .kind = .stdio }, .{ .ptr = &d_slow, .changed = Delayed.changed, .needs_auth = Delayed.needsAuth });
    defer x2.destroy();
    d_slow.client = x2;
    x2.link = .{ .ptr = &d_slow, .vtable = &.{ .send = Delayed.send, .abort = Delayed.abort, .close = Delayed.close } };
    x2.status = .connecting;
    x2.deadline_ms = util.monoMs(t.rt.io) + @as(i64, @intCast(x2.requestMs()));
    var settled_slow = false;
    try x2.waiters.append(t.rt.gpa, .{
        .ctx = &settled_slow,
        .func = struct {
            fn on(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
                @as(*bool, @ptrCast(@alignCast(ctx.?))).* = true;
            }
        }.on,
    });
    x2.initialize();
    t.rt.pumpUntil(&settled_slow);
    try testing.expectEqual(.connected, x2.status);
    try testing.expect(std.mem.find(u8, x2.problem, "timed out") != null);
    try testing.expectEqual(0, x2.tools.len);
}

test "fuzz mcp messages" {
    const testing = std.testing;
    try testing.fuzz({}, struct {
        /// The lines arrive while a client shakes hands and asks for tools.
        fn run(_: void, smith: *testing.Smith) !void {
            const t: c.Runtime.Testing = try .init();
            defer t.deinit();
            const rt = t.rt;
            var buf: [2048]u8 = undefined;
            const text = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const env: Env = .{ .rt = rt, .cwd = "/", .roots = &.{"/a b"} };
            var nothing: u8 = 0;
            const x = try create(&env, &.{ .name = "s", .scope = .user, .source = "test", .kind = .stdio }, .{ .ptr = &nothing, .changed = Silent.changed, .needs_auth = Silent.needsAuthNow });
            defer x.destroy();
            x.link = .{ .ptr = &nothing, .vtable = &.{ .send = Silent.send, .abort = Silent.abort, .close = Silent.close } };
            x.status = .connecting;
            x.deadline_ms = util.monoMs(rt.io) + 60_000;
            x.initialize();
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |line| if (json.parseOrNull(a, line)) |v| {
                x.deliver(v);
                _ = try @import("result.zig").convert(a, rt.io, .{ .server = "s", .tool = "t", .file = null, .secrets = &.{"secret"} }, json.get(v, "result") orelse v);
            };
            for (x.tools) |tool| try testing.expect(std.mem.startsWith(u8, tool.name, "mcp__s__"));
        }
    }.run, .{ .corpus = &.{
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"instructions":"x"}}
        \\{"id":2,"result":{"tools":[{"name":"a b","inputSchema":{"type":"object","properties":{"x y":{"$ref":"#/a"}}}}],"nextCursor":"1"}}
        \\{"id":3,"result":{"tools":[{"name":"a b"},{"name":7}]}}
        \\{"method":"notifications/tools/list_changed"}
        \\[{"id":"r","method":"roots/list"},[[]],{"id":4,"error":"no"}]
        ,
        \\{"content":[{"type":"text","text":"a secret"},{"type":"image","data":"AA==","mimeType":"image/png"},{"type":"resource","resource":{"blob":"?"}}],"structuredContent":{"a":1}}
        \\{"isError":true,"content":"x"}
        ,
        "{\"id\":1,\"error\":{\"code\":-32022,\"message\":\"m\",\"data\":{\"supported\":[\"2024-10-07\"]}}}",
    } });
}
