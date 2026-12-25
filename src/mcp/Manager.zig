//! All MCP servers of a session. Starts them side by side, keeps the tool
//! registry in step with what they offer, and tells the model about changes.
//! Servers can also belong to single agents, which share a connection when
//! they want the same. Main thread only.

const Manager = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const auth = @import("auth.zig");
const Client = @import("Client.zig");
const config = @import("config.zig");
const lazy = @import("lazy.zig");
const names = @import("names.zig");
const tools = @import("tools.zig");
const Allocator = std.mem.Allocator;
const Runtime = c.Runtime;

pub const default_budget_ms = 5_000;

pub const Options = struct {
    registry: *c.Registry,
    client: Client.Env,
    host: tools.Host,
    selection: config.Selection = .{},
    /// Tools are looked up instead of declared, unless they say otherwise.
    lazy: bool = true,
    /// For stderr.
    say: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void } = null,
    /// Servers that need a sign-in get a tool for it.
    sign_in_tool: ?*const fn (*anyopaque, Allocator, server: []const u8) Allocator.Error!c.Tool = null,
    sign_in_ptr: ?*anyopaque = null,
};

const Entry = struct {
    /// Owns `key`, `identity` and the tools in the registry.
    arena: std.heap.ArenaAllocator,
    /// The name as part of tool names.
    key: []const u8,
    identity: []const u8,
    client: *Client,
    /// The session has it, not only agents.
    session: bool,
    /// Agents that have it.
    owners: std.ArrayList([]const u8) = .empty,
    /// The registry does not know the current tools yet.
    dirty: bool = true,
    /// Why it is `blocked`, or `disabled` when empty.
    refusal: []const u8 = "",
    /// Its tools, in an arena of their own.
    listed: std.heap.ArenaAllocator,

    fn name(e: *const Entry) []const u8 {
        return e.client.server.name;
    }

    fn used(e: *const Entry) bool {
        return e.session or e.owners.items.len > 0;
    }
};

/// What one agent was told. No agent sees what others were told.
const Told = struct {
    tools: std.StringArrayHashMapUnmanaged(void) = .empty,
    servers: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn forget(t: *Told, gpa: Allocator) void {
        clearSet(gpa, &t.tools);
        clearSet(gpa, &t.servers);
    }

    fn deinit(t: *Told, gpa: Allocator) void {
        t.forget(gpa);
        t.tools.deinit(gpa);
        t.servers.deinit(gpa);
    }
};

rt: *Runtime,
o: Options,
entries: std.ArrayList(*Entry) = .empty,
/// Removed while a call may still use them.
graveyard: std.ArrayList(*Entry) = .empty,
meta_arena: std.heap.ArenaAllocator,
meta_shown: bool = false,
/// What the main conversation was told.
told: Told = .{},
/// What other agents were told, by id. Keys are in `rt.gpa`.
agents: std.StringArrayHashMapUnmanaged(Told) = .empty,
needs_auth: ?auth.NeedsAuthCallback = null,
/// Told about missing rights; false when nobody should hear about it.
on_scope: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, *Client, []const u8) bool } = null,
acquiring: std.ArrayList(*Acquire) = .empty,
closed: bool = false,
/// Agents in the background, which run while the main conversation brings the
/// registry up to date, and those with servers of their own. What they may use
/// must not be freed.
holds: usize = 0,
/// Tools that were replaced in the meantime.
replaced: std.ArrayList(std.heap.ArenaAllocator) = .empty,
/// True when the registry changed outside `sync` (for example an immediate
/// publish for a shared server or a server removal) so the next `sync` still
/// reports a change to the session.
changed_since_sync: bool = false,

/// Until `letGo`, nothing that the registry had is freed.
pub fn hold(m: *Manager) void {
    m.holds += 1;
}

pub fn letGo(m: *Manager) void {
    m.holds -= 1;
}

fn holdPtr(ptr: *anyopaque) void {
    @as(*Manager, @ptrCast(@alignCast(ptr))).hold();
}

fn letGoPtr(ptr: *anyopaque) void {
    @as(*Manager, @ptrCast(@alignCast(ptr))).letGo();
}

pub fn init(rt: *Runtime, o: Options) Allocator.Error!*Manager {
    const m = try rt.gpa.create(Manager);
    m.* = .{ .rt = rt, .o = o, .meta_arena = .init(rt.gpa) };
    if (m.o.host.hold == null) m.o.host.hold = .{ .ptr = m, .acquire = holdPtr, .release = letGoPtr };
    return m;
}

/// Ends all servers in the background; `rt` must go on for up to four seconds.
pub fn close(m: *Manager) void {
    if (m.closed) return;
    m.closed = true;
    for (m.entries.items) |e| e.client.disconnect(.disabled);
}

/// Whether a server that was started has not ended yet.
pub fn running(m: *const Manager) bool {
    return m.rt.inflight > 0;
}

/// Nothing may use the tools any more.
pub fn deinit(m: *Manager) void {
    const gpa = m.rt.gpa;
    m.close();
    for (m.acquiring.items) |x| x.destroy();
    m.acquiring.deinit(gpa);
    for ([_]*std.ArrayList(*Entry){ &m.entries, &m.graveyard }) |list| {
        for (list.items) |e| m.destroyEntry(e);
        list.deinit(gpa);
    }
    for (m.replaced.items) |*x| x.deinit();
    m.replaced.deinit(gpa);
    m.told.deinit(gpa);
    for (m.agents.keys(), m.agents.values()) |k, *t| {
        gpa.free(k);
        t.deinit(gpa);
    }
    m.agents.deinit(gpa);
    m.meta_arena.deinit();
    gpa.destroy(m);
}

fn destroyEntry(m: *Manager, e: *Entry) void {
    const gpa = m.rt.gpa;
    e.client.destroy();
    e.owners.deinit(gpa);
    e.listed.deinit();
    e.arena.deinit();
    gpa.destroy(e);
}

fn clearSet(gpa: Allocator, set: *std.StringArrayHashMapUnmanaged(void)) void {
    for (set.keys()) |k| gpa.free(k);
    set.clearRetainingCapacity();
}

fn tell(m: *Manager, comptime fmt: []const u8, args: anytype) void {
    const s = m.o.say orelse return;
    const text = std.fmt.allocPrint(m.rt.gpa, fmt, args) catch return;
    defer m.rt.gpa.free(text);
    s.func(s.ptr, text);
}

// ---- servers ----------------------------------------------------------------

pub fn find(m: *const Manager, name: []const u8) ?*Entry {
    for (m.entries.items) |e| if (e.session and std.mem.eql(u8, e.name(), name)) return e;
    return null;
}

fn byKey(m: *const Manager, key: []const u8) ?*Entry {
    for (m.entries.items) |e| if (std.mem.eql(u8, e.key, key)) return e;
    return null;
}

fn add(m: *Manager, server: *const config.Server) Allocator.Error!*Entry {
    const gpa = m.rt.gpa;
    const e = try gpa.create(Entry);
    errdefer gpa.destroy(e);
    e.* = .{ .arena = .init(gpa), .listed = .init(gpa), .key = "", .identity = "", .client = undefined, .session = false };
    errdefer e.arena.deinit();
    const a = e.arena.allocator();
    e.key = try names.segment(a, try a.dupe(u8, server.name));
    e.identity = try server.identity(a);
    try m.entries.ensureUnusedCapacity(gpa, 1);
    e.client = try .create(&m.o.client, server, .{ .ptr = m, .changed = onChanged, .needs_auth = onNeedsAuth, .warn = onWarn });
    m.entries.appendAssumeCapacity(e);
    if (try m.o.selection.refusal(a, server.name)) |why| {
        e.refusal = why;
        e.client.status = .blocked;
    } else if (server.disabled) e.client.status = .disabled else if (server.scope == .project or server.scope == .local) {
        for (m.o.selection.rejected) |x| if (std.mem.eql(u8, x, server.name)) {
            e.refusal = "The user turned this server down";
            e.client.status = .blocked;
        };
    }
    return e;
}

/// Adds servers of the session. One that cannot be used is only reported.
pub fn configure(m: *Manager, servers: []const config.Server) Allocator.Error!void {
    for (servers) |*s| {
        if (s.kind == .sdk) continue; // the host announces those
        if (m.byKey(try names.segment(m.scratch(), s.name))) |old| {
            m.tell("[mcp] \"{s}\" is ignored: \"{s}\" would give its tools the same names", .{ s.name, old.name() });
            continue;
        }
        const e = try m.add(s);
        e.session = true;
        if (e.client.status == .pending and s.kind == .stdio and (s.scope == .project or s.scope == .local))
            m.tell("[mcp] starting project server \"{s}\" from {s}", .{ s.name, s.source });
    }
}

/// For a few small things that live as long as the manager.
fn scratch(m: *Manager) Allocator {
    return m.meta_arena.allocator();
}

/// Adds a server inside the SDK host. False when the name is taken.
pub fn addSdk(m: *Manager, name: []const u8, exposed: json.Value) Allocator.Error!bool {
    if (name.len == 0 or m.byKey(try names.segment(m.scratch(), name)) != null) return false;
    const e = try m.add(&.{ .name = name, .scope = .dynamic, .source = "the SDK host", .kind = .sdk });
    // The host decides about its own servers.
    e.refusal = "";
    e.client.status = .pending;
    e.client.exposed = try json.clone(e.client.arena.allocator(), exposed);
    e.session = true;
    return true;
}

const Start = struct {
    rt: *Runtime,
    open: usize,
    cont: Runtime.Cont,
    timer: ?Runtime.TimerId = null,
    told: bool = false,

    fn settled(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const s: *Start = @ptrCast(@alignCast(ctx.?));
        s.open -= 1;
        if (s.open == 0) {
            if (s.timer) |id| s.rt.cancelTimer(id);
            s.report();
            s.rt.gpa.destroy(s);
        }
    }

    fn timeUp(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const s: *Start = @ptrCast(@alignCast(ctx.?));
        s.timer = null;
        s.report();
    }

    fn report(s: *Start) void {
        if (s.told) return;
        s.told = true;
        s.rt.complete(s.cont, .{ .ok = s.open == 0 });
    }
};

/// Connects every server that is waiting for it. `cont` runs once all of them
/// settled or the time is up; the others go on.
pub fn start(m: *Manager, budget_ms: u64, cont: Runtime.Cont) Allocator.Error!void {
    const s = try m.rt.gpa.create(Start);
    s.* = .{ .rt = m.rt, .open = 1, .cont = cont };
    for (m.entries.items) |e| if (e.client.status == .pending) {
        s.open += 1;
        e.client.connect(.{ .ctx = s, .func = Start.settled });
    };
    if (s.open > 1) {
        if (budget_ms == 0) s.report() else s.timer = m.rt.after(budget_ms, .{ .ctx = s, .func = Start.timeUp }) catch null;
    }
    m.rt.complete(.{ .ctx = s, .func = Start.settled }, .{});
}

/// Names of the servers that are still being connected.
pub fn unsettled(m: *Manager, a: Allocator) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (m.entries.items) |e| if (e.client.status == .connecting) try out.append(a, e.name());
    return out.items;
}

fn onChanged(ptr: *anyopaque, x: *Client) void {
    const m: *Manager = @ptrCast(@alignCast(ptr));
    for (m.entries.items) |e| if (e.client == x) {
        const failed = x.status == .disconnected and x.problem.len > 0;
        if (failed and !m.closed) m.tell("[mcp] \"{s}\" failed: {s}", .{ e.name(), x.problem });
        e.dirty = true;
        // Agents wait for their own servers, not for the next request.
        if (e.owners.items.len > 0) {
            m.publish(e, true) catch {};
            m.changed_since_sync = true;
        }
    };
}

fn onWarn(ptr: *anyopaque, x: *Client, message: []const u8) void {
    const m: *Manager = @ptrCast(@alignCast(ptr));
    if (m.closed) return;
    for (m.entries.items) |e| if (e.client == x) {
        m.tell("[mcp] \"{s}\": {s}", .{ e.name(), message });
        return;
    };
}

fn onNeedsAuth(ptr: *anyopaque, x: *Client, scope: bool, challenge: []const u8) void {
    const m: *Manager = @ptrCast(@alignCast(ptr));
    for (m.entries.items) |e| if (e.client == x) {
        if (scope) if (m.on_scope) |f| if (!f.func(f.ptr, e.client, challenge)) return;
        if (!e.session) return; // the agent reports it
        if (!scope and !m.closed) m.tell("[mcp] \"{s}\" requires authentication; run: zoder mcp login {s}", .{ e.name(), e.name() });
        if (m.needs_auth) |cb| cb.func(cb.ctx, m.rt, e.name(), if (scope) .insufficient_scope else .unauthorized);
    };
}

// ---- the registry -----------------------------------------------------------

/// Brings the registry up to date. Only while no call is running in the main
/// conversation. True when something changed.
pub fn sync(m: *Manager) Allocator.Error!bool {
    var changed = m.changed_since_sync;
    m.changed_since_sync = false;
    for (m.entries.items) |e| if (e.dirty) {
        try m.publish(e, false);
        changed = true;
    };
    m.reclaim();

    var any = false;
    for (m.o.registry.entries.items) |*x| any = any or (x.tool.deferred and tools.bound(&x.tool) != null);
    if (any != m.meta_shown) {
        m.meta_shown = any;
        changed = true;
        // No server has a key like this one.
        const list = if (any) try tools.meta(m.scratch(), &m.o.host) else &.{};
        m.o.registry.setOwned(.{ .mcp = "\x00meta" }, list) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Conflict => m.tell("[mcp] another tool is called mcp_list, mcp_get or mcp_call", .{}),
        };
    }
    return changed;
}

/// Frees retired client catalogs, removed servers, and replaced registry
/// entries when nothing holds references to them.
pub fn reclaim(m: *Manager) void {
    if (m.holds != 0) return;
    for (m.entries.items) |e| if (e.owners.items.len == 0) e.client.dropRetired();
    for (m.graveyard.items) |e| m.destroyEntry(e);
    m.graveyard.clearRetainingCapacity();
    for (m.replaced.items) |*x| x.deinit();
    m.replaced.clearRetainingCapacity();
}

/// Puts the tools of one server into the registry. When `retain_old` is true,
/// the previous arena is kept in `replaced` until `reclaim` runs with no holds.
fn publish(m: *Manager, e: *Entry, retain_old: bool) Allocator.Error!void {
    e.dirty = false;
    const x = e.client;
    try m.replaced.ensureUnusedCapacity(m.rt.gpa, 1);
    var fresh: std.heap.ArenaAllocator = .init(m.rt.gpa);
    errdefer fresh.deinit();
    const a = fresh.allocator();
    var list: std.ArrayList(c.Tool) = .empty;
    if (x.status == .auth_required and e.session) {
        if (m.o.sign_in_tool) |f| try list.append(a, try f(m.o.sign_in_ptr.?, a, e.name()));
    } else if (x.usable()) for (x.tools) |*t| {
        // Those of the SDK host were always declared, and an agent has its own
        // servers because it needs them.
        const deferred = e.session and x.server.isDeferred(t.original, m.o.lazy and x.server.kind != .sdk);
        const taken = m.o.registry.takenFrom(.{ .mcp = e.key }, t.name) or for (list.items) |other| {
            if (std.mem.eql(u8, other.spec.name, t.name)) break true;
        } else false;
        if (taken) {
            m.tell("[mcp] the tool \"{s}\" of \"{s}\" is hidden: another tool is called \"{s}\"", .{ t.original, e.name(), t.name });
            continue;
        }
        try list.append(a, try tools.entry(a, &m.o.host, t, deferred, !e.session));
    };
    m.o.registry.setOwned(.{ .mcp = e.key }, list.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Conflict => {
            m.tell("[mcp] the tools of \"{s}\" are not available: another tool already has one of the names", .{e.name()});
            fresh.deinit();
            m.o.registry.setOwned(.{ .mcp = e.key }, &.{}) catch return error.OutOfMemory;
            return;
        },
    };
    if (m.holds > 0 or retain_old) m.replaced.appendAssumeCapacity(e.listed) else e.listed.deinit();
    e.listed = fresh;
}

/// Takes a server out of the session or away from its last agent.
fn remove(m: *Manager, e: *Entry) Allocator.Error!void {
    if (e.used()) {
        e.dirty = true;
        return;
    }
    try m.graveyard.ensureUnusedCapacity(m.rt.gpa, 1);
    m.o.registry.setOwned(.{ .mcp = e.key }, &.{}) catch return error.OutOfMemory;
    m.changed_since_sync = true;
    for (m.entries.items, 0..) |x, i| if (x == e) {
        _ = m.entries.orderedRemove(i);
        break;
    };
    e.client.disconnect(.disabled);
    m.graveyard.appendAssumeCapacity(e);
}

// ---- servers that the host sets ---------------------------------------------

pub const SetServers = struct {
    added: []const []const u8,
    removed: []const []const u8,
    /// Name and reason.
    errors: []const [2][]const u8,
};
pub const SetServersCont = struct { ctx: *anyopaque, func: *const fn (*anyopaque, *Runtime, *const SetServers) void };

const Setting = struct {
    m: *Manager,
    arena: std.heap.ArenaAllocator,
    cont: SetServersCont,
    names: std.ArrayList([]const u8) = .empty,
    removed: std.ArrayList([]const u8) = .empty,
    errors: std.ArrayList([2][]const u8) = .empty,

    fn done(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
        const s: *Setting = @ptrCast(@alignCast(ctx.?));
        s.report() catch {};
        s.arena.deinit();
        rt.gpa.destroy(s);
    }

    fn report(s: *Setting) Allocator.Error!void {
        const a = s.arena.allocator();
        var added: std.ArrayList([]const u8) = .empty;
        for (s.names.items) |n| {
            const e = s.m.find(n) orelse continue;
            if (e.client.status == .connected or e.client.status == .auth_required) try added.append(a, n) else try s.errors.append(a, .{ n, if (e.client.problem.len > 0) e.client.problem else "Connection failed" });
        }
        const out: SetServers = .{ .added = added.items, .removed = s.removed.items, .errors = s.errors.items };
        s.cont.func(s.cont.ctx, s.m.rt, &out);
    }
};

/// Makes `servers` the dynamic servers of the session: new ones are connected,
/// those that are missing are removed. Others are not touched. Copies them.
pub fn setDynamic(m: *Manager, servers: []const config.Server, problems: []const [2][]const u8, cont: SetServersCont) Allocator.Error!void {
    const s = try m.rt.gpa.create(Setting);
    errdefer m.rt.gpa.destroy(s);
    s.* = .{ .m = m, .arena = .init(m.rt.gpa), .cont = cont };
    errdefer s.arena.deinit();
    const a = s.arena.allocator();
    for (problems) |p| try s.errors.append(a, .{ try a.dupe(u8, p[0]), try a.dupe(u8, p[1]) });
    var i = m.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = m.entries.items[i];
        if (!e.session or e.client.server.scope != .dynamic or e.client.server.kind == .sdk) continue;
        const kept = for (servers) |*x| {
            if (std.mem.eql(u8, x.name, e.name()) and std.mem.eql(u8, try x.identity(a), e.identity)) break true;
        } else false;
        if (kept) continue;
        try s.removed.append(a, try a.dupe(u8, e.name()));
        e.session = false;
        try m.remove(e);
    }
    for (servers) |*x| {
        const key = try names.segment(a, x.name);
        const identity = try x.identity(a);
        if (m.byKey(key)) |e| {
            if (std.mem.eql(u8, e.identity, identity)) {
                if (!e.session) {
                    e.session = true;
                    e.dirty = true;
                    try s.names.append(a, try a.dupe(u8, x.name));
                }
                continue;
            }
            try s.errors.append(a, .{ try a.dupe(u8, x.name), try conflict(a, x.name) });
            continue;
        }
        const e = try m.add(x);
        e.session = true;
        if (e.refusal.len > 0) {
            try s.errors.append(a, .{ try a.dupe(u8, x.name), try a.dupe(u8, e.refusal) });
            continue;
        }
        try s.names.append(a, try a.dupe(u8, x.name));
    }
    try m.start(60_000, .{ .ctx = s, .func = Setting.done });
}

fn conflict(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "MCP server name \"{s}\" is already used with a different configuration", .{name});
}

// ---- servers of one agent ---------------------------------------------------

pub const Failure = struct { server: []const u8, message: []const u8 };
/// Valid during the continuation.
pub const Acquired = struct {
    /// Private tools only.
    tool_names: []const []const u8 = &.{},
    /// Keys of servers that the session has as well.
    session_servers: []const []const u8 = &.{},
    failures: []const Failure = &.{},
};
pub const AcquireCont = struct { ctx: ?*anyopaque, func: *const fn (?*anyopaque, *Runtime, Acquired) void };

const Acquire = struct {
    m: *Manager,
    arena: std.heap.ArenaAllocator,
    owner: []const u8,
    cont: AcquireCont,
    wanted: std.ArrayList(*Entry) = .empty,
    failures: std.ArrayList(Failure) = .empty,
    open: usize = 1,
    /// `release` came first.
    canceled: bool = false,
    reported: bool = false,

    fn destroy(x: *Acquire) void {
        const gpa = x.m.rt.gpa;
        x.arena.deinit();
        gpa.destroy(x);
    }

    fn settled(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
        const x: *Acquire = @ptrCast(@alignCast(ctx.?));
        x.open -= 1;
        if (!x.reported and (x.open == 0 or x.canceled)) {
            x.reported = true;
            x.report(rt) catch x.cont.func(x.cont.ctx, rt, .{});
        }
        if (x.open > 0) return;
        for (x.m.acquiring.items, 0..) |y, i| if (y == x) {
            _ = x.m.acquiring.orderedRemove(i);
            break;
        };
        x.destroy();
    }

    fn report(x: *Acquire, rt: *Runtime) Allocator.Error!void {
        const a = x.arena.allocator();
        if (x.canceled) return x.cont.func(x.cont.ctx, rt, .{ .failures = x.failures.items });
        var i: usize = 0;
        while (i < x.wanted.items.len) {
            const e = x.wanted.items[i];
            const why: []const u8 = switch (e.client.status) {
                .connected => {
                    if (e.dirty) {
                        try x.m.publish(e, true);
                        x.m.changed_since_sync = true;
                    }
                    i += 1;
                    continue;
                },
                .auth_required => try std.fmt.allocPrint(a, "MCP server \"{s}\" requires authentication; add it to settings.json and run: zoder mcp login {s}", .{ e.name(), e.name() }),
                .blocked => e.refusal,
                .disabled => "The MCP server is disabled",
                else => if (e.client.problem.len > 0) e.client.problem else "Connection failed",
            };
            try x.failures.append(a, .{ .server = try a.dupe(u8, e.name()), .message = try a.dupe(u8, why) });
            _ = x.wanted.orderedRemove(i);
            x.m.disown(e, x.owner);
            try x.m.remove(e);
        }
        var out = try x.m.acquired(x.owner, a);
        out.failures = x.failures.items;
        x.cont.func(x.cont.ctx, rt, out);
    }
};

/// Connects servers that only `owner`, an agent id, may see. `cont` runs
/// exactly once, through the completion queue. One acquisition per owner.
pub fn acquire(m: *Manager, owner: []const u8, servers: []const config.Server, cont: AcquireCont) Allocator.Error!void {
    const gpa = m.rt.gpa;
    const x = try gpa.create(Acquire);
    errdefer gpa.destroy(x);
    x.* = .{ .m = m, .arena = .init(gpa), .owner = "", .cont = cont };
    errdefer x.arena.deinit();
    const a = x.arena.allocator();
    x.owner = try a.dupe(u8, owner);
    try m.acquiring.append(gpa, x);
    for (servers) |*s| {
        const key = try names.segment(a, s.name);
        const e = if (m.byKey(key)) |e| blk: {
            if (std.mem.eql(u8, e.identity, try s.identity(a))) break :blk e;
            try x.failures.append(a, .{ .server = try a.dupe(u8, s.name), .message = try conflict(a, s.name) });
            continue;
        } else try m.add(s);
        // Listed twice: `release` gives it up once.
        if (std.mem.findScalar(*Entry, x.wanted.items, e) != null) continue;
        const own = try e.arena.allocator().dupe(u8, owner);
        try e.owners.append(gpa, own);
        try x.wanted.append(a, e);
        if (e.client.status == .blocked or e.client.status == .disabled or e.client.status == .connected) continue;
        x.open += 1;
        e.client.connect(.{ .ctx = x, .func = Acquire.settled });
    }
    m.rt.complete(.{ .ctx = x, .func = Acquire.settled }, .{});
}

fn disown(_: *Manager, e: *Entry, owner: []const u8) void {
    for (e.owners.items, 0..) |o, i| if (std.mem.eql(u8, o, owner)) {
        _ = e.owners.orderedRemove(i);
        return;
    };
}

/// Gives up the servers of `owner`. Those that nobody else has are ended in
/// the background. Unknown owners are fine.
pub fn release(m: *Manager, owner: []const u8) void {
    for (m.acquiring.items) |x| if (std.mem.eql(u8, x.owner, owner) and !x.reported and !x.canceled) {
        x.canceled = true;
        const a = x.arena.allocator();
        for (x.wanted.items) |e| x.failures.append(a, .{ .server = a.dupe(u8, e.name()) catch continue, .message = "cancelled" }) catch {};
        x.wanted.clearRetainingCapacity();
        x.open += 1;
        m.rt.complete(.{ .ctx = x, .func = Acquire.settled }, .{});
    };
    var i = m.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = m.entries.items[i];
        const before = e.owners.items.len;
        m.disown(e, owner);
        if (e.owners.items.len < before) m.remove(e) catch {};
    }
}

/// What `owner` has now.
pub fn acquired(m: *const Manager, owner: []const u8, a: Allocator) Allocator.Error!Acquired {
    var own: std.ArrayList([]const u8) = .empty;
    var shared: std.ArrayList([]const u8) = .empty;
    for (m.entries.items) |e| for (e.owners.items) |o| if (std.mem.eql(u8, o, owner)) {
        if (e.session) {
            try shared.append(a, e.key);
        } else for (e.client.tools) |t| try own.append(a, t.name);
        break;
    };
    return .{ .tool_names = own.items, .session_servers = shared.items };
}

// ---- what the model is told -------------------------------------------------

/// The pointer is valid until the next new agent.
fn toldOf(m: *Manager, agent: ?[]const u8) Allocator.Error!*Told {
    const id = agent orelse return &m.told;
    if (m.agents.getPtr(id)) |t| return t;
    const key = try m.rt.gpa.dupe(u8, id);
    errdefer m.rt.gpa.free(key);
    try m.agents.put(m.rt.gpa, key, .{});
    return m.agents.getPtr(id).?;
}

/// An agent hears about its own servers, and about others whose tools it has.
fn concerns(m: *const Manager, e: *const Entry, agent: ?[]const u8, view: *const c.ToolView) bool {
    const id = agent orelse return e.session;
    for (e.owners.items) |o| if (std.mem.eql(u8, o, id)) return true;
    for (e.client.tools) |t| if (view.contains(t.name) and m.o.registry.find(t.name) != null) return true;
    return false;
}

/// News about servers since the last call, ready to append. `agent` is null for
/// the main conversation, and `view` is what it sees.
pub fn reminders(m: *Manager, a: Allocator, agent: ?[]const u8, view: *const c.ToolView) Allocator.Error![]const []const u8 {
    const told = try m.toldOf(agent);
    var out: std.ArrayList([]const u8) = .empty;
    var servers: std.ArrayList(lazy.Server) = .empty;
    var current: std.StringArrayHashMapUnmanaged(void) = .empty;
    var declared: std.ArrayList([]const u8) = .empty;
    var live: std.ArrayList(lazy.Server) = .empty;
    for (m.entries.items) |e| {
        if (!e.client.usable() or !m.concerns(e, agent, view)) continue;
        const x = e.client;
        const about = json.str(x.server.raw, "description");
        try live.append(a, .{ .name = e.name(), .instructions = x.instructions, .tools = &.{} });
        var list: std.ArrayList([]const u8) = .empty;
        for (x.tools) |t| {
            if (!view.contains(t.name)) continue;
            const r = m.o.registry.find(t.name) orelse continue;
            if (!r.deferred) {
                try declared.append(a, t.name);
                continue;
            }
            try list.append(a, t.name);
            try current.put(a, t.name, {});
        }
        if (list.items.len > 0) try servers.append(a, .{ .name = e.name(), .description = about, .instructions = x.instructions, .tools = list.items });
    }
    if (try m.instructionNews(a, told, live.items)) |text| try out.append(a, text);
    if (try m.catalogNews(a, told, servers.items, &current, declared.items)) |text| try out.append(a, text);
    for (out.items) |*x| x.* = try std.fmt.allocPrint(a, "<system-reminder>\n{s}\n</system-reminder>\n", .{x.*});
    return out.items;
}

fn catalogNews(m: *Manager, a: Allocator, told: *Told, servers: []const lazy.Server, current: *const std.StringArrayHashMapUnmanaged(void), declared: []const []const u8) Allocator.Error!?[]const u8 {
    var added: std.ArrayList([]const u8) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    for (current.keys()) |k| if (!told.tools.contains(k)) try added.append(a, k);
    for (told.tools.keys()) |k| if (!current.contains(k)) try removed.append(a, try a.dupe(u8, k));
    if (added.items.len == 0 and removed.items.len == 0) return null;
    const whole = try lazy.catalog(a, servers);
    const change = if (told.tools.count() > 0) try lazy.changes(a, servers, added.items, removed.items, declared) else null;
    const text = if (whole != null and (change == null or util.utf16Len(whole.?) <= util.utf16Len(change.?))) whole else change;
    clearSet(m.rt.gpa, &told.tools);
    for (current.keys()) |k| try remember(m.rt.gpa, &told.tools, k);
    return text;
}

fn instructionNews(m: *Manager, a: Allocator, told: *Told, live: []const lazy.Server) Allocator.Error!?[]const u8 {
    var new: std.ArrayList(lazy.Server) = .empty;
    var gone: std.ArrayList([]const u8) = .empty;
    for (live) |s| if (!told.servers.contains(s.name)) try new.append(a, s);
    for (told.servers.keys()) |k| {
        for (live) |s| {
            if (std.mem.eql(u8, s.name, k)) break;
        } else try gone.append(a, try a.dupe(u8, k));
    }
    const news = try lazy.instructions(a, new.items, gone.items, m.o.host.max_description orelse 4096) orelse return null;
    for (gone.items) |k| if (told.servers.fetchSwapRemove(k)) |old| m.rt.gpa.free(old.key);
    for (news.told) |k| try remember(m.rt.gpa, &told.servers, k);
    return news.text;
}

fn remember(gpa: Allocator, set: *std.StringArrayHashMapUnmanaged(void), key: []const u8) Allocator.Error!void {
    const own = try gpa.dupe(u8, key);
    errdefer gpa.free(own);
    try set.put(gpa, own, {});
}

/// The conversation of `agent`, null for the main one, was summarized: it does
/// not know any more what it was told.
pub fn forget(m: *Manager, agent: ?[]const u8) void {
    const t = if (agent) |id| m.agents.getPtr(id) orelse return else &m.told;
    t.forget(m.rt.gpa);
}

/// The agent is gone. Its servers are given up with `release`.
pub fn dropAgent(m: *Manager, agent: []const u8) void {
    var old = m.agents.fetchSwapRemove(agent) orelse return;
    m.rt.gpa.free(old.key);
    old.value.deinit(m.rt.gpa);
}

// ---- prompts ----------------------------------------------------------------

/// All prompts from connected session servers (excluding agent-private servers).
pub fn sessionPrompts(m: *const Manager, a: Allocator) Allocator.Error![]const *const Client.Prompt {
    var out: std.ArrayList(*const Client.Prompt) = .empty;
    for (m.entries.items) |e| {
        if (!e.session or e.client.status != .connected) continue;
        for (e.client.prompts) |*p| try out.append(a, p);
    }
    return out.items;
}

pub const PromptLookup = union(enum) {
    found: *const Client.Prompt,
    server_unavailable: struct { server: []const u8, status: Client.Status, reason: []const u8 },
    unknown_prompt: struct { server: []const u8, prompt: []const u8 },
    unknown_server: []const u8,
};

/// Resolves a qualified MCP prompt name `mcp__<server>__<prompt>` against
/// session servers.
pub fn lookupPrompt(m: *const Manager, full_name: []const u8) PromptLookup {
    const seg = names.serverOf(full_name) orelse return .{ .unknown_server = full_name };
    const prefix_len = 5 + seg.len + 2;
    const short = if (prefix_len <= full_name.len) full_name[prefix_len..] else "";
    const e = for (m.entries.items) |entry| {
        if (entry.session and std.mem.eql(u8, entry.key, seg)) break entry;
    } else return .{ .unknown_server = seg };
    if (e.client.status != .connected) {
        const reason = if (e.refusal.len > 0) e.refusal else e.client.problem;
        return .{ .server_unavailable = .{ .server = e.name(), .status = e.client.status, .reason = reason } };
    }
    for (e.client.prompts) |*p| if (std.mem.eql(u8, p.name, full_name)) return .{ .found = p };
    return .{ .unknown_prompt = .{ .server = e.name(), .prompt = short } };
}

// ---- status and control -----------------------------------------------------

pub fn statuses(m: *Manager, a: Allocator) Allocator.Error![]const auth.ServerStatus {
    var out: std.ArrayList(auth.ServerStatus) = .empty;
    for (m.entries.items) |e| if (e.session) try out.append(a, .{
        .name = e.name(),
        .status = e.client.status,
        .kind = @tagName(e.client.server.kind),
        .problem = if (e.refusal.len > 0) e.refusal else e.client.problem,
        .scope = @tagName(e.client.server.scope),
        .command = json.str(e.client.server.raw, "command"),
        .tools = e.client.tools,
    });
    return out.items;
}

const Waiting = struct {
    m: *Manager,
    name: []const u8,
    cont: auth.AuthDoneCont,

    fn done(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
        const w: *Waiting = @ptrCast(@alignCast(ctx.?));
        var buf: [2200]u8 = undefined;
        const answer: auth.AuthDone = if (w.m.find(w.name)) |e| switch (e.client.status) {
            .connected, .disabled => .ok,
            .auth_required => .{ .failed = std.fmt.bufPrint(&buf, "MCP server \"{s}\" requires authentication", .{w.name}) catch "The MCP server requires authentication" },
            else => .{ .failed = if (e.refusal.len > 0) e.refusal else if (e.client.problem.len > 0) e.client.problem else "Connection failed" },
        } else .{ .failed = "The MCP server is gone" };
        w.cont.func(w.cont.ctx, rt, answer);
        rt.gpa.free(w.name);
        rt.gpa.destroy(w);
    }
};

fn answerLater(m: *Manager, name: []const u8, cont: auth.AuthDoneCont) Allocator.Error!Runtime.Cont {
    const w = try m.rt.gpa.create(Waiting);
    errdefer m.rt.gpa.destroy(w);
    w.* = .{ .m = m, .name = try m.rt.gpa.dupe(u8, name), .cont = cont };
    return .{ .ctx = w, .func = Waiting.done };
}

/// Connects a server again and waits for the end of that. `name` is known.
pub fn reconnect(m: *Manager, name: []const u8, cont: auth.AuthDoneCont) Allocator.Error!void {
    const e = m.find(name).?;
    const later = try m.answerLater(name, cont);
    // Whoever asks cannot lift what the settings forbid.
    if (e.refusal.len > 0) {
        e.client.status = .blocked;
        return m.rt.complete(later, .{});
    }
    e.client.disconnect(.pending);
    e.dirty = true;
    e.client.connect(later);
}

/// Only for this session. `name` is known.
pub fn setEnabled(m: *Manager, name: []const u8, enabled: bool, cont: auth.AuthDoneCont) Allocator.Error!void {
    const e = m.find(name).?;
    if (enabled and e.client.status != .disabled) return m.rt.complete(try m.answerLater(name, cont), .{});
    if (enabled) return m.reconnect(name, cont);
    const later = try m.answerLater(name, cont);
    e.client.disconnect(.disabled);
    e.dirty = true;
    m.rt.complete(later, .{});
}

/// Updates workspace roots and cwd (e.g. after EnterWorktree/ExitWorktree) and
/// notifies all connected servers via `notifications/roots/list_changed`.
pub fn setRoots(m: *Manager, roots: []const []const u8, cwd: []const u8) void {
    m.o.client.roots = roots;
    m.o.client.cwd = cwd;
    for (m.entries.items) |e| e.client.notifyRootsChanged();
}
