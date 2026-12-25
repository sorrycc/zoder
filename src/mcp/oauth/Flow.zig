//! Signing in to MCP servers. One `SignIn` belongs to a session: it hands out
//! the tokens of all servers and runs at most one flow for each. A flow ends
//! with a token in the store and the server connected, whoever started it: the
//! SDK host, the model or `mcp login`. Main thread only; what waits for the
//! network runs in jobs.
//!
//!   checking -> preparing -> waiting -> exchanging -> done

const std = @import("std");
const json = @import("../../base/json.zig");
const util = @import("../../base/util.zig");
const c = @import("../../runtime/contracts.zig");
const fetch = @import("../../model/fetch.zig");
const url_mod = @import("../url.zig");
const auth = @import("../auth.zig");
const names = @import("../names.zig");
const http = @import("../http.zig");
const Client = @import("../Client.zig");
const Manager = @import("../Manager.zig");
const Server = @import("../config.zig").Server;
const challenge = @import("challenge.zig");
const discovery = @import("discovery.zig");
const net = @import("net.zig");
const token = @import("token.zig");
const Loopback = @import("Loopback.zig");
const Store = @import("Store.zig");
const TokenSource = @import("TokenSource.zig");
const Allocator = std.mem.Allocator;
const Runtime = c.Runtime;

/// How long a person may take.
const user_ms = 5 * 60_000;
/// For everything before that.
const prepare_ms = 45_000;
/// How long a saved token waits for its server.
const reconnect_ms = 20_000;
const watch_ms = 50;

pub const SignIn = struct {
    rt: *Runtime,
    manager: *Manager,
    store: Store,
    client: *fetch.HttpClient,
    warn: ?TokenSource.Warn = null,
    /// `OAUTH_CALLBACK_PORT`
    callback_port: ?u16 = null,
    /// The process ends with its answer, so nobody could come back.
    one_shot: bool = false,
    sources: std.ArrayList(*TokenSource) = .empty,
    flows: std.ArrayList(*Flow) = .empty,
    /// Servers whose missing rights were reported.
    told: std.StringHashMapUnmanaged(void) = .empty,

    /// The manager and all of its connections must be gone.
    pub fn deinit(s: *SignIn) void {
        const gpa = s.rt.gpa;
        for (s.sources.items) |x| x.destroy();
        s.sources.deinit(gpa);
        s.flows.deinit(gpa);
        var it = s.told.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        s.told.deinit(gpa);
    }

    /// Ends all flows.
    pub fn close(s: *SignIn) void {
        while (s.flows.items.len > 0) s.flows.items[0].end("Session ended");
    }

    fn from(ptr: *anyopaque) *SignIn {
        return @ptrCast(@alignCast(ptr));
    }

    /// The tokens for a server; null when it never uses any.
    pub fn sourceFor(ptr: *anyopaque, server: *const Server) ?http.Auth {
        const s = from(ptr);
        if (!server.isRemote() or server.header("authorization") != null) return null;
        return (s.source(server) catch return null).auth();
    }

    fn source(s: *SignIn, server: *const Server) Allocator.Error!*TokenSource {
        const gpa = s.rt.gpa;
        const x = try TokenSource.create(gpa, &s.store, s.client, server);
        for (s.sources.items) |old| if (std.mem.eql(u8, old.key, x.key)) {
            x.destroy();
            return old;
        };
        errdefer x.destroy();
        x.warn = s.warn;
        try s.sources.append(gpa, x);
        return x;
    }

    /// All tokens so far, so that nothing repeats them.
    pub fn secrets(ptr: *anyopaque, a: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (from(ptr).sources.items) |x| try x.secrets(a, &out);
        return out.items;
    }

    fn flowOf(s: *SignIn, name: []const u8) ?*Flow {
        for (s.flows.items) |f| if (std.mem.eql(u8, f.server.name, name)) return f;
        return null;
    }

    pub fn vtable(s: *SignIn) auth.Manager {
        return .{ .ptr = s, .vtable = &.{
            .authStart = authStart,
            .authComplete = authComplete,
            .authCancel = authCancel,
            .authClear = authClear,
            .injectToken = injectToken,
            .onNeedsAuth = onNeedsAuth,
            .reconnect = reconnect,
            .setEnabled = setEnabled,
            .statuses = statuses,
        } };
    }

    // ---- answers ------------------------------------------------------------

    /// Delivers a failure later, never from inside a call.
    const Later = struct {
        arena: std.heap.ArenaAllocator,
        text: []const u8,
        to: union(enum) { start: auth.AuthStartCont, done: auth.AuthDoneCont },

        fn deliver(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
            const x: *Later = @ptrCast(@alignCast(ctx.?));
            switch (x.to) {
                .start => |k| k.func(k.ctx, rt, .{ .failed = x.text }),
                .done => |k| k.func(k.ctx, rt, .{ .failed = x.text }),
            }
            var arena = x.arena; // holds `x` itself
            arena.deinit();
        }
    };

    fn refuse(s: *SignIn, to: @FieldType(Later, "to"), text: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        const x = arena.allocator().create(Later) catch @panic("out of memory"); // somebody would wait for ever
        const own = arena.allocator().dupe(u8, text) catch "Out of memory";
        x.* = .{ .arena = arena, .text = own, .to = to };
        s.rt.complete(.{ .ctx = x, .func = Later.deliver }, .{});
    }

    /// Why there can be no sign-in for this server, or null.
    fn problem(s: *SignIn, a: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        const e = s.manager.find(name) orelse return try auth.unknownServer(a, name);
        const server = &e.client.server;
        if (!server.isRemote()) return try auth.noOAuth(a, name);
        if (e.refusal.len > 0) return try a.dupe(u8, e.refusal);
        if (server.header("authorization") != null) return try std.fmt.allocPrint(a, "MCP server '{s}' rejected its static Authorization header; OAuth is not used for a server that sets one.", .{name});
        if (s.store.encrypted) return try std.fmt.allocPrint(a, "Cannot sign in to MCP server \"{s}\": {s}", .{ name, Store.encrypted_message });
        return null;
    }

    fn check(s: *SignIn, name: []const u8, to: @FieldType(Later, "to")) bool {
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const text = (s.problem(arena.allocator(), name) catch "Out of memory") orelse return true;
        s.refuse(to, text);
        return false;
    }

    // ---- requests -----------------------------------------------------------

    fn authStart(ptr: *anyopaque, name: []const u8, redirect_uri: ?[]const u8, cancel: *const c.Cancel, cont: auth.AuthStartCont) void {
        from(ptr).start(name, .{ .redirect_uri = redirect_uri }, cancel, cont);
    }

    pub const StartOptions = struct {
        /// The host waits there for the browser itself.
        redirect_uri: ?[]const u8 = null,
        /// Also when there is a token that works.
        anew: bool = false,
        /// To ask for in addition.
        scope: []const u8 = "",
        /// Told about the end, whoever completes the flow.
        finished: ?auth.AuthDoneCont = null,
    };

    pub fn start(s: *SignIn, name: []const u8, o: StartOptions, cancel: *const c.Cancel, cont: auth.AuthStartCont) void {
        if (!s.check(name, .{ .start = cont })) return;
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (s.flowOf(name) != null) return s.refuse(.{ .start = cont }, auth.alreadyInProgress(a, name) catch "Out of memory");
        if (o.redirect_uri) |u| if (!usableRedirect(u)) return s.refuse(.{ .start = cont }, "The redirect URI is not allowed");
        Flow.create(s, name, o, cancel, cont) catch s.refuse(.{ .start = cont }, "Out of memory");
    }

    fn authComplete(ptr: *anyopaque, name: []const u8, how: auth.AuthCompletion, cancel: *const c.Cancel, cont: auth.AuthDoneCont) void {
        const s = from(ptr);
        if (how == .token) return injectToken(ptr, name, how.token, cont);
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const f = s.flowOf(name);
        if (f == null or f.?.phase != .waiting) return s.refuse(.{ .done = cont }, auth.notInProgress(a, name) catch "Out of memory");
        const answer: token.Callback = switch (how) {
            .callback_url => |u| token.Callback.fromUrl(a, u) catch return s.refuse(.{ .done = cont }, "Out of memory"),
            // Without a state it still came through the private pipe of the host.
            .code => |x| .{ .code = x.code, .state = x.state orelse f.?.state },
            .token => unreachable, // handled above
        };
        f.?.receive(answer, .{ .cancel = cancel, .cont = cont });
    }

    fn authCancel(ptr: *anyopaque, name: []const u8) bool {
        const f = from(ptr).flowOf(name) orelse return false;
        f.end("The sign-in was cancelled");
        return true;
    }

    fn authClear(ptr: *anyopaque, name: []const u8, cont: auth.AuthDoneCont) void {
        const s = from(ptr);
        _ = authCancel(ptr, name);
        const e = s.manager.find(name);
        const remote = e != null and e.?.client.server.isRemote() and e.?.client.server.header("authorization") == null;
        Change.begin(s, name, if (remote) s.source(&e.?.client.server) catch null else null, .{ .clear = {} }, cont) catch s.refuse(.{ .done = cont }, "Out of memory");
    }

    fn injectToken(ptr: *anyopaque, name: []const u8, t: auth.OAuthToken, cont: auth.AuthDoneCont) void {
        const s = from(ptr);
        if (!s.check(name, .{ .done = cont })) return;
        _ = authCancel(ptr, name);
        const x = s.source(&s.manager.find(name).?.client.server) catch return s.refuse(.{ .done = cont }, "Out of memory");
        Change.begin(s, name, x, .{ .token = t }, cont) catch s.refuse(.{ .done = cont }, "Out of memory");
    }

    fn onNeedsAuth(ptr: *anyopaque, cb: ?auth.NeedsAuthCallback) void {
        from(ptr).manager.needs_auth = cb;
    }

    fn known(s: *SignIn, name: []const u8, cont: auth.AuthDoneCont) bool {
        if (s.manager.find(name) != null) return true;
        var arena: std.heap.ArenaAllocator = .init(s.rt.gpa);
        defer arena.deinit();
        s.refuse(.{ .done = cont }, auth.unknownServer(arena.allocator(), name) catch "Out of memory");
        return false;
    }

    fn reconnect(ptr: *anyopaque, name: []const u8, _: *const c.Cancel, cont: auth.AuthDoneCont) void {
        const s = from(ptr);
        if (!s.known(name, cont)) return;
        s.manager.reconnect(name, cont) catch s.refuse(.{ .done = cont }, "Out of memory");
    }

    fn setEnabled(ptr: *anyopaque, name: []const u8, enabled: bool, cont: auth.AuthDoneCont) void {
        const s = from(ptr);
        if (!s.known(name, cont)) return;
        if (!enabled) _ = authCancel(ptr, name);
        s.manager.setEnabled(name, enabled, cont) catch s.refuse(.{ .done = cont }, "Out of memory");
    }

    fn statuses(ptr: *anyopaque, a: Allocator) Allocator.Error![]const auth.ServerStatus {
        return from(ptr).manager.statuses(a);
    }

    // ---- missing rights -----------------------------------------------------

    /// A call was refused for want of rights. Remembers what to ask for. False
    /// when that was said before, or nothing can be done about it.
    pub fn missingRights(ptr: *anyopaque, client: *Client, header: []const u8) bool {
        const s = from(ptr);
        const server = &client.server;
        if (!server.isRemote() or server.header("authorization") != null) return false;
        const gpa = s.rt.gpa;
        const x = s.source(server) catch return false;
        const slot = s.told.getOrPut(gpa, x.key) catch return false;
        if (slot.found_existing) return false;
        slot.key_ptr.* = gpa.dupe(u8, x.key) catch {
            _ = s.told.remove(x.key);
            return false;
        };
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const wanted = challenge.param(arena.allocator(), header, "scope") catch null orelse "";
        Change.begin(s, server.name, x, .{ .rights = wanted }, null) catch {};
        return true;
    }
};

/// Code in any of these would run in the browser, or stay on the disk.
fn usableRedirect(u: []const u8) bool {
    const colon = std.mem.findScalar(u8, u, ':') orelse return false;
    if (colon == 0) return false;
    for (u) |ch| if (ch <= ' ' or ch == 0x7f) return false;
    for (u[0..colon]) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "+-.", ch) == null) return false;
    for ([_][]const u8{ "javascript", "data", "file", "vbscript", "blob", "about" }) |s| if (std.ascii.eqlIgnoreCase(u[0..colon], s)) return false;
    return true;
}

// ---- changes without a flow -------------------------------------------------

/// Removes a credential, puts one in place, or notes missing rights.
const Change = struct {
    s: *SignIn,
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    /// null: a server that is not configured.
    source: ?*TokenSource,
    config: discovery.Config = .{},
    url: []const u8 = "",
    what: What,
    cont: ?auth.AuthDoneCont,
    timer: ?Runtime.TimerId = null,
    answered: bool = false,

    const What = union(enum) { clear, token: auth.OAuthToken, rights: []const u8 };

    fn begin(s: *SignIn, name: []const u8, source: ?*TokenSource, what: What, cont: ?auth.AuthDoneCont) Allocator.Error!void {
        const gpa = s.rt.gpa;
        const x = try gpa.create(Change);
        errdefer gpa.destroy(x);
        x.* = .{ .s = s, .arena = .init(gpa), .name = "", .source = source, .what = what, .cont = cont };
        errdefer x.arena.deinit();
        const a = x.arena.allocator();
        x.name = try a.dupe(u8, name);
        switch (x.what) {
            .clear => {},
            .rights => |*r| r.* = try a.dupe(u8, r.*),
            .token => |*t| {
                t.access_token = try a.dupe(u8, t.access_token);
                t.token_type = try a.dupe(u8, t.token_type);
                if (t.refresh_token) |r| t.refresh_token = try a.dupe(u8, r);
                if (t.scope) |r| t.scope = try a.dupe(u8, r);
            },
        }
        if (s.manager.find(name)) |e| {
            x.config = try .read(a, try json.clone(a, e.client.server.oauth));
            x.url = try a.dupe(u8, e.client.server.url);
        }
        try s.rt.spawn(.{ .ctx = x, .func = applied }, apply, x);
    }

    fn apply(_: Allocator, x: *Change) Runtime.Result {
        return .{ .ok = if (x.work()) |_| true else |_| false };
    }

    fn work(x: *Change) Allocator.Error!void {
        const a = x.arena.allocator();
        const store = &x.s.store;
        const never: c.Cancel = .{ .parent = &x.s.rt.root_cancel };
        const source = x.source orelse {
            for (try store.list(a, x.name)) |*id| {
                const l = try store.lock(a, id, Store.lock_wait_ms, &never);
                defer if (l) |y| y.release();
                _ = try store.remove(a, id, null);
            }
            return;
        };
        const held = try source.hold(a, &never);
        defer held.release();
        var next: Store.Credential = try held.current(a) orelse .{};
        switch (x.what) {
            .clear => return held.remove(a),
            .rights => |wanted| next.pending_scope = try token.unite(a, try token.unite(a, next.scope, next.pending_scope), wanted),
            .token => |t| {
                const conf = &x.config;
                if (conf.client_id.len > 0) {
                    next.client_id = conf.client_id;
                    next.client_secret = conf.client_secret;
                    next.auth_method = if (conf.client_secret.len > 0) "post" else "none";
                }
                if (conf.token_url.len > 0) next.token_url = conf.token_url;
                if (conf.issuer.len > 0) next.issuer = conf.issuer;
                next.resource = try token.resourceOf(a, x.url);
                next.access_token = t.access_token;
                next.refresh_token = t.refresh_token orelse "";
                next.token_type = t.token_type;
                next.scope = t.scope orelse "";
                next.pending_scope = "";
                next.expires_at = t.expires_at_ms orelse 0;
            },
        }
        next.server_name = x.name;
        next.server_url = x.url;
        // Rights are noted with a token, or not at all.
        if (next.access_token.len > 0) _ = try held.put(a, &next, null);
    }

    fn applied(ctx: ?*anyopaque, rt: *Runtime, r: Runtime.Result) void {
        const x: *Change = @ptrCast(@alignCast(ctx.?));
        const cont = x.cont orelse return x.destroy();
        if (!r.ok) {
            cont.func(cont.ctx, rt, .{ .failed = "Out of memory" });
            return x.destroy();
        }
        // What was saved stays, however the server takes it.
        const e = x.s.manager.find(x.name) orelse return x.answer();
        if (e.client.status == .disabled or e.client.status == .blocked or x.source == null) return x.answer();
        x.timer = rt.after(reconnect_ms, .{ .ctx = x, .func = late }) catch null;
        x.s.manager.reconnect(x.name, .{ .ctx = x, .func = connected }) catch x.answer();
    }

    fn late(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
        const x: *Change = @ptrCast(@alignCast(ctx.?));
        x.timer = null;
        x.answered = true;
        x.cont.?.func(x.cont.?.ctx, rt, .ok);
    }

    fn connected(ctx: *anyopaque, _: *Runtime, _: auth.AuthDone) void {
        answer(@ptrCast(@alignCast(ctx)));
    }

    fn answer(x: *Change) void {
        const rt = x.s.rt;
        if (x.timer) |id| rt.cancelTimer(id);
        if (!x.answered) x.cont.?.func(x.cont.?.ctx, rt, .ok);
        x.destroy();
    }

    fn destroy(x: *Change) void {
        const gpa = x.s.rt.gpa;
        x.arena.deinit();
        gpa.destroy(x);
    }
};

// ---- a flow -----------------------------------------------------------------

const Flow = struct {
    s: *SignIn,
    /// Also used by jobs.
    arena: std.heap.ArenaAllocator,
    server: Server,
    identity: []const u8,
    source: *TokenSource,
    config: discovery.Config,
    /// The refusal that led here.
    challenge: []const u8,
    given_redirect: ?[]const u8,
    anew: bool,
    more_scope: []const u8,
    finished: ?auth.AuthDoneCont,

    phase: enum { checking, preparing, waiting, exchanging, over } = .checking,
    cancel: c.Cancel,
    /// Jobs that still use the flow.
    users: usize = 0,
    timer: ?Runtime.TimerId = null,
    watcher: ?Runtime.TimerId = null,
    /// Who waits for the address, and who for the end.
    starting: ?Waiting(auth.AuthStartCont) = null,
    ending: ?Waiting(auth.AuthDoneCont) = null,

    // Set by jobs.
    before: ?Store.Credential = null,
    usable: bool = false,
    problem: ?[]const u8 = null,
    meta: discovery.Metadata = .{ .authorization_url = "", .token_url = "" },
    client: token.Client = .{ .id = "" },
    scope: []const u8 = "",
    resource: []const u8 = "",
    verifier: []const u8 = "",
    state: []const u8 = "",
    redirect_uri: []const u8 = "",
    url: []const u8 = "",
    loopback: ?Loopback = null,
    /// Set once nobody has to listen any more.
    heard: c.Cancel,
    came: ?token.Callback = null,
    code: []const u8 = "",

    fn Waiting(comptime Cont: type) type {
        // `cancel` is valid until `cont` ran.
        return struct { cancel: *const c.Cancel, cont: Cont };
    }

    fn create(s: *SignIn, name: []const u8, o: SignIn.StartOptions, cancel: *const c.Cancel, cont: auth.AuthStartCont) Allocator.Error!void {
        const gpa = s.rt.gpa;
        const e = s.manager.find(name).?;
        try s.flows.ensureUnusedCapacity(gpa, 1);
        const f = try gpa.create(Flow);
        errdefer gpa.destroy(f);
        f.* = .{
            .s = s,
            .arena = .init(gpa),
            .server = undefined,
            .identity = "",
            .source = try s.source(&e.client.server),
            .config = .{},
            .challenge = "",
            .given_redirect = null,
            .anew = o.anew,
            .more_scope = "",
            .finished = o.finished,
            .cancel = .{ .parent = &s.rt.root_cancel },
            .heard = undefined,
        };
        f.heard = .{ .parent = &f.cancel };
        errdefer f.arena.deinit();
        const a = f.arena.allocator();
        f.server = try e.client.server.clone(a);
        f.identity = try a.dupe(u8, e.identity);
        f.config = try .read(a, f.server.oauth);
        f.challenge = try a.dupe(u8, e.client.challenge);
        f.more_scope = try a.dupe(u8, o.scope);
        if (o.redirect_uri) |u| f.given_redirect = try a.dupe(u8, u);
        f.watcher = try s.rt.after(watch_ms, .{ .ctx = f, .func = watch });
        errdefer s.rt.cancelTimer(f.watcher.?);
        try f.job(look, looked);
        f.starting = .{ .cancel = cancel, .cont = cont };
        s.flows.appendAssumeCapacity(f);
    }

    fn job(f: *Flow, comptime work: fn (*Flow) Allocator.Error!void, comptime then: fn (*Flow) void) Allocator.Error!void {
        const W = struct {
            fn run(_: Allocator, x: *Flow) Runtime.Result {
                work(x) catch {
                    x.problem = "Out of memory";
                };
                return .{};
            }
            fn done(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
                const x: *Flow = @ptrCast(@alignCast(ctx.?));
                x.users -= 1;
                if (x.phase == .over) return x.free();
                then(x);
            }
        };
        try f.s.rt.spawn(.{ .ctx = f, .func = W.done }, W.run, f);
        f.users += 1;
    }

    /// Sees when whoever waits gives up.
    fn watch(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
        const f: *Flow = @ptrCast(@alignCast(ctx.?));
        f.watcher = null;
        const gone = f.cancel.requested() or (if (f.starting) |w| w.cancel.requested() else false) or (if (f.ending) |w| w.cancel.requested() else false);
        if (gone) return f.end("The sign-in was cancelled");
        f.watcher = rt.after(watch_ms, .{ .ctx = f, .func = watch }) catch null;
    }

    /// Ends the flow without success. Whoever waits hears `why`.
    fn end(f: *Flow, why: []const u8) void {
        f.over(.{ .failed = why });
    }

    fn over(f: *Flow, how: auth.AuthDone) void {
        const rt = f.s.rt;
        f.phase = .over;
        f.cancel.set();
        for (f.s.flows.items, 0..) |x, i| if (x == f) {
            _ = f.s.flows.orderedRemove(i);
            break;
        };
        for ([_]*?Runtime.TimerId{ &f.timer, &f.watcher }) |t| if (t.*) |id| {
            rt.cancelTimer(id);
            t.* = null;
        };
        if (f.starting) |w| {
            f.starting = null;
            w.cont.func(w.cont.ctx, rt, if (how == .ok) .silent else .{ .failed = how.failed });
        }
        // First, so that whoever sent the last answer knows that it is over.
        if (f.finished) |k| k.func(k.ctx, rt, how);
        if (f.ending) |w| {
            f.ending = null;
            w.cont.func(w.cont.ctx, rt, how);
        }
        if (f.users == 0) f.free();
    }

    fn free(f: *Flow) void {
        if (f.users > 0) return;
        const gpa = f.s.rt.gpa;
        if (f.loopback) |l| l.close();
        f.arena.deinit();
        gpa.destroy(f);
    }

    // ---- a token that is there already --------------------------------------

    fn look(f: *Flow) Allocator.Error!void {
        const a = f.arena.allocator();
        f.before = try f.source.current(a);
        if (f.anew or f.more_scope.len > 0) return;
        if (f.before) |b| if (b.pending_scope.len > 0) return;
        const x = f.source.auth();
        f.usable = x.get(x.ptr, a, null, &f.cancel) == .token;
    }

    fn looked(f: *Flow) void {
        if (!f.usable) return f.prepareNow();
        f.users += 1;
        f.s.manager.reconnect(f.server.name, .{ .ctx = f, .func = tried }) catch {
            f.users -= 1;
            f.end("Out of memory");
        };
    }

    fn tried(ctx: *anyopaque, _: *Runtime, r: auth.AuthDone) void {
        const f: *Flow = @ptrCast(@alignCast(ctx));
        f.users -= 1;
        if (f.phase == .over) return f.free();
        if (r == .ok) return f.over(.ok);
        const e = f.s.manager.find(f.server.name) orelse return f.end("The MCP server is gone");
        // Only a refusal is a reason to sign in again.
        if (e.client.status != .auth_required) return f.end(r.failed);
        if (e.client.challenge.len > 0) f.challenge = f.arena.allocator().dupe(u8, e.client.challenge) catch f.challenge;
        f.prepareNow();
    }

    // ---- where to go --------------------------------------------------------

    fn prepareNow(f: *Flow) void {
        f.phase = .preparing;
        f.job(prepare, prepared) catch f.end("Out of memory");
    }

    fn network(f: *Flow, a: Allocator, until_ms: i64) Allocator.Error!?net.Net {
        return .{ .http = f.s.client, .cancel = &f.cancel, .server = try url_mod.parse(a, f.server.url) orelse return null, .trusted = try f.config.hosts(a), .until_ms = until_ms };
    }

    fn prepare(f: *Flow) Allocator.Error!void {
        const a = f.arena.allocator();
        const io = f.s.rt.io;
        // Trying the old token may have replaced or removed it.
        f.before = try f.source.current(a);
        const n = try f.network(a, util.monoMs(io) + prepare_ms) orelse {
            f.problem = "the URL of the server is not valid";
            return;
        };
        switch (try discovery.discover(&n, a, f.server.url, f.challenge, &f.config)) {
            .ok => |m| f.meta = m,
            .failed => |why| {
                f.problem = why;
                return;
            },
            .canceled => return,
        }
        const old: Store.Credential = f.before orelse .{};
        f.meta.scopes = try token.unite(a, try token.unite(a, f.meta.scopes, old.pending_scope), f.more_scope);
        f.scope = f.meta.scopes;
        if (f.given_redirect) |u| {
            f.redirect_uri = u;
        } else {
            const wanted = f.s.callback_port orelse f.config.callback_port orelse try redirectPort(a, f.config.redirect_uri) orelse 0;
            f.loopback = Loopback.open(wanted) catch {
                f.problem = try std.fmt.allocPrint(a, "cannot listen on port {d} for the browser", .{wanted});
                return;
            };
            f.redirect_uri = if (f.config.redirect_uri.len > 0) f.config.redirect_uri else try std.fmt.allocPrint(a, "http://localhost:{d}{s}", .{ f.loopback.?.port, Loopback.default_path });
        }
        if (f.config.client_id.len > 0) {
            f.client = .{ .id = f.config.client_id, .secret = f.config.client_secret };
        } else if (f.meta.client_id.len > 0) {
            f.client = .{ .id = f.meta.client_id };
        } else switch (try discovery.register(&n, a, &f.meta, f.server.name, f.redirect_uri)) {
            .ok => |x| f.client = .{ .id = x.id, .secret = x.secret },
            .failed => |why| {
                f.problem = why;
                return;
            },
            .canceled => return,
        }
        f.client.basic = f.meta.basic_only;
        f.resource = try token.resourceOf(a, f.server.url);
        f.verifier = try token.random(a, io, 64);
        f.state = try token.random(a, io, 32);
        f.url = try token.authorizeUrl(a, f.meta.authorization_url, .{
            .client_id = f.client.id,
            .redirect_uri = f.redirect_uri,
            .state = f.state,
            .challenge = try token.codeChallenge(a, f.verifier),
            .scope = f.scope,
            .audiences = f.config.audiences,
            .resource = f.resource,
        });
    }

    fn prepared(f: *Flow) void {
        const rt = f.s.rt;
        const a = f.arena.allocator();
        if (f.problem) |why| return f.end(std.fmt.allocPrint(a, "Cannot sign in to MCP server \"{s}\": {s}", .{ f.server.name, why }) catch "Out of memory");
        if (f.cancel.requested()) return f.end("The sign-in was cancelled");
        if (f.meta.warning.len > 0) if (f.s.warn) |w| w.func(w.ptr, std.fmt.allocPrint(a, "[mcp] \"{s}\": {s}", .{ f.server.name, f.meta.warning }) catch "");
        for (f.config.ignored) |field| if (f.s.warn) |w| w.func(w.ptr, std.fmt.allocPrint(a, "[mcp] \"{s}\": oauth.{s} is not supported and has no effect", .{ f.server.name, field }) catch "");
        f.phase = .waiting;
        f.timer = rt.after(user_ms, .{ .ctx = f, .func = tooLate }) catch return f.end("Out of memory");
        if (f.loopback != null) {
            rt.spawnThread(.{ .ctx = f, .func = cameBack }, listen, f) catch return f.end("Cannot wait for the browser");
            f.users += 1;
        }
        var scopes: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, f.scope, ' ');
        while (it.next()) |x| scopes.append(a, x) catch {};
        const w = f.starting.?;
        f.starting = null;
        w.cont.func(w.cont.ctx, rt, .{ .needs_user = .{ .server = f.server.name, .auth_url = f.url, .state = f.state, .scopes = scopes.items, .redirect_uri = f.redirect_uri } });
    }

    fn tooLate(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const f: *Flow = @ptrCast(@alignCast(ctx.?));
        f.timer = null;
        f.end("Nobody completed the sign-in in time");
    }

    // ---- back again ---------------------------------------------------------

    fn listen(_: Allocator, f: *Flow) Runtime.Result {
        const path = pathOf(f.redirect_uri);
        f.came = f.loopback.?.wait(f.arena.allocator(), f.s.rt.io, path, f.state, &f.heard) catch null;
        return .{};
    }

    fn cameBack(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const f: *Flow = @ptrCast(@alignCast(ctx.?));
        f.users -= 1;
        if (f.phase == .over) return f.free();
        // A pasted address may have been faster.
        if (f.phase == .waiting) if (f.came) |x| f.receive(x, null);
    }

    /// What came with the wrong state changes nothing: the right one can still
    /// follow.
    fn receive(f: *Flow, x: token.Callback, waiting: ?Waiting(auth.AuthDoneCont)) void {
        const a = f.arena.allocator();
        if (x.state.len == 0 or !token.same(x.state, f.state)) {
            if (waiting) |w| f.s.refuse(.{ .done = w.cont }, "The OAuth state does not match this sign-in");
            return;
        }
        if (x.problem.len == 0 and x.code.len == 0) {
            if (waiting) |w| return f.s.refuse(.{ .done = w.cont }, "The callback URL has no code");
            return f.endSoon("The browser came back without a code");
        }
        f.ending = waiting;
        f.heard.set();
        if (f.timer) |id| f.s.rt.cancelTimer(id);
        f.timer = null;
        const issuer = x.issuer;
        if ((issuer.len > 0 or f.meta.names_issuer) and f.meta.issuer.len > 0 and !std.mem.eql(u8, issuer, f.meta.issuer)) return f.endSoon("The answer came from another authorization server");
        if (x.problem.len > 0) return f.endSoon(std.fmt.allocPrint(a, "The authorization was not granted{s}", .{plainCode(a, x.problem)}) catch "The authorization was not granted");
        const e = f.s.manager.find(f.server.name);
        if (e == null or !std.mem.eql(u8, e.?.identity, f.identity)) return f.endSoon("OAuth credentials changed during authorization");
        f.code = a.dupe(u8, x.code) catch return f.endSoon("Out of memory");
        f.phase = .exchanging;
        f.job(exchange, exchanged) catch f.endSoon("Out of memory");
    }

    /// Continuations never run inside the call that took them. `why` lives as
    /// long as the flow.
    fn endSoon(f: *Flow, why: []const u8) void {
        f.phase = .exchanging; // nothing else is accepted
        f.problem = why;
        f.users += 1;
        f.s.rt.complete(.{ .ctx = f, .func = struct {
            fn on(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
                const x: *Flow = @ptrCast(@alignCast(ctx.?));
                x.users -= 1;
                if (x.phase == .over) return x.free();
                x.end(x.problem.?);
            }
        }.on }, .{});
    }

    fn exchange(f: *Flow) Allocator.Error!void {
        const a = f.arena.allocator();
        const n = (try f.network(a, std.math.maxInt(i64))).?; // valid since `prepare`
        const t = switch (try token.request(&n, a, f.meta.token_url, f.client, &.{
            .{ "grant_type", "authorization_code" }, .{ "code", f.code },         .{ "redirect_uri", f.redirect_uri },
            .{ "code_verifier", f.verifier },        .{ "resource", f.resource },
        })) {
            .ok => |t| t,
            .dead, .failed => |why| {
                f.problem = why;
                return;
            },
            .canceled => return,
        };
        const held = try f.source.hold(a, &f.cancel);
        defer held.release();
        const now: Store.Credential = try held.current(a) orelse .{};
        const old: Store.Credential = f.before orelse .{};
        if (!now.sameToken(&old)) {
            f.problem = "OAuth credentials changed during authorization";
            return;
        }
        if (f.cancel.requested()) return;
        const saved = try held.put(a, &.{
            .server_name = f.server.name,
            .server_url = f.server.url,
            .issuer = f.meta.issuer,
            .token_url = f.meta.token_url,
            .client_id = f.client.id,
            .client_secret = f.client.secret,
            .auth_method = if (f.client.secret.len == 0) "none" else if (f.client.basic) "basic" else "post",
            .resource = f.resource,
            .scope = if (t.scope.len > 0) t.scope else f.scope,
            .access_token = t.access_token,
            .refresh_token = t.refresh_token,
            .token_type = t.token_type,
            .expires_at = t.expires_at,
        }, &old);
        if (!saved) f.problem = "OAuth credentials changed during authorization";
    }

    fn exchanged(f: *Flow) void {
        const rt = f.s.rt;
        const a = f.arena.allocator();
        if (f.problem) |why| return f.end(std.fmt.allocPrint(a, "Cannot sign in to MCP server \"{s}\": {s}", .{ f.server.name, why }) catch "Out of memory");
        if (f.cancel.requested()) return f.end("The sign-in was cancelled");
        if (f.s.told.fetchRemove(f.source.key)) |old| rt.gpa.free(old.key);
        // The token is saved, so this is a success whatever the server does.
        f.timer = rt.after(reconnect_ms, .{ .ctx = f, .func = waitedEnough }) catch null;
        f.users += 1;
        f.s.manager.reconnect(f.server.name, .{ .ctx = f, .func = reconnected }) catch {
            f.users -= 1;
            f.over(.ok);
        };
    }

    fn waitedEnough(ctx: ?*anyopaque, _: *Runtime, _: Runtime.Result) void {
        const f: *Flow = @ptrCast(@alignCast(ctx.?));
        f.timer = null;
        f.over(.ok);
    }

    fn reconnected(ctx: *anyopaque, _: *Runtime, _: auth.AuthDone) void {
        const f: *Flow = @ptrCast(@alignCast(ctx));
        f.users -= 1;
        if (f.phase == .over) return f.free();
        f.over(.ok);
    }
};

/// ` (access_denied)`, or "" when it is not a plain code.
fn plainCode(a: Allocator, code: []const u8) []const u8 {
    if (code.len > 64) return "";
    for (code) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return "";
    return std.fmt.allocPrint(a, " ({s})", .{code}) catch "";
}

/// The port that the configuration names, if the address is on this machine.
fn redirectPort(a: Allocator, uri: []const u8) Allocator.Error!?u16 {
    const p = try url_mod.parse(a, uri) orelse return null;
    return if (net.isLocalName(p.hostName()) and !p.secure()) p.port else null;
}

fn pathOf(uri: []const u8) []const u8 {
    const start = (std.mem.find(u8, uri, "://") orelse return Loopback.default_path) + 3;
    const slash = std.mem.findScalarPos(u8, uri, start, '/') orelse return "/";
    return uri[slash .. std.mem.findAnyPos(u8, uri, slash, "?#") orelse uri.len];
}

// ---- the tool for the model -------------------------------------------------

const ToolState = struct { s: *SignIn, server: []const u8, qualified: []const u8 };

/// Stands in for the tools of a server that needs a sign-in.
pub fn signInTool(ptr: *anyopaque, a: Allocator, server: []const u8) Allocator.Error!c.Tool {
    const s: *SignIn = @ptrCast(@alignCast(ptr));
    const x = try a.create(ToolState);
    const name = try names.qualified(a, server, "authenticate");
    x.* = .{ .s = s, .server = try a.dupe(u8, server), .qualified = name };
    const e = s.manager.find(server);
    const raw = if (e) |y| y.client.server.raw else json.Value.null;
    const place = json.strOr(raw, "httpUrl", json.str(raw, "url"));
    const kind: []const u8 = if (json.str(raw, "httpUrl").len > 0) "HTTP" else if (place.len > 0) "SSE" else "remote";
    const description = if (s.one_shot)
        try std.fmt.allocPrint(a, "The `{s}` MCP server ({s} at {s}) is installed but requires authentication. In single-prompt mode this session cannot wait for a browser OAuth callback; calling this tool returns instructions telling the user to run `zoder mcp login {s}` in a terminal and then re-run. Do not call any other `{s}` tools until authentication is complete.", .{ server, kind, place, server, server })
    else
        try std.fmt.allocPrint(a, "The `{s}` MCP server ({s} at {s}) is installed but requires authentication. Call this tool to start the OAuth flow — you'll receive an authorization URL to complete in your browser. Once authentication is complete, the server's real tools will become available automatically. IMPORTANT: Call this tool ALONE — do not call any other `{s}` tools in the same turn. Its tools will only be available after this authentication completes and the next turn begins.", .{ server, kind, place, server });
    return .{
        .ptr = x,
        .vtable = &.{ .traits = toolTraits, .validate = toolValid, .permission_target = toolTarget, .run = toolRun },
        .title = try std.fmt.allocPrint(a, "{s} - authenticate (MCP)", .{server}),
        .spec = .{
            .name = name,
            .description = description,
            .input_schema = try json.object(a, .{ .type = "object", .properties = json.emptyObject() }),
        },
    };
}

fn toolTraits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = false };
}

fn toolValid(_: *anyopaque, _: *c.ToolCall) ?[]const u8 {
    return null;
}

fn toolTarget(ptr: *anyopaque, _: *const c.ToolCall) c.PermissionTarget {
    const x: *ToolState = @ptrCast(@alignCast(ptr));
    return .{ .tool = x.qualified, .kind = .none, .default = .ask };
}

const ToolRun = struct {
    server: []const u8,
    call: *c.ToolCall,
    cont: c.ToolCont,

    fn started(ctx: *anyopaque, _: *Runtime, r: auth.AuthStarted) void {
        const x: *ToolRun = @ptrCast(@alignCast(ctx));
        switch (r) {
            .silent => x.say(std.fmt.allocPrint(x.call.arena, "Successfully authenticated with MCP server \"{s}\". Use the server's tools in your next response.", .{x.server}) catch "Authenticated", null),
            .needs_user => |y| x.offer(y.auth_url),
            .failed => |why| x.fail(std.fmt.allocPrint(x.call.arena, "Failed to start OAuth flow for MCP server \"{s}\": {s}. Ask the user to verify the server is reachable and exposes an OAuth discovery endpoint.", .{ x.server, why }) catch why),
        }
    }

    fn offer(x: *ToolRun, url: []const u8) void {
        const a = x.call.arena;
        const text = std.fmt.allocPrint(a, "MCP server \"{s}\" requires OAuth authentication. Ask the user to open this URL in their browser to authorize:\n\n{s}\n\nOnce authorization completes, the server's tools will become available automatically on the next turn. Do not call any other \"{s}\" tools until the user confirms they have completed the flow.", .{ x.server, url, x.server }) catch "Out of memory";
        const own = a.dupe(u8, url) catch "";
        x.say(text, json.object(a, .{ .summary = std.fmt.allocPrint(a, "Authorize **{s}** at {s}", .{ x.server, own }) catch "", .payload = own }) catch null);
    }

    fn say(x: *ToolRun, text: []const u8, structured: ?json.Value) void {
        x.cont.func(x.cont.ctx, x.call.scope.rt, &.{ .content = .{ .string = text }, .structured = structured });
    }

    fn fail(x: *ToolRun, text: []const u8) void {
        x.cont.func(x.cont.ctx, x.call.scope.rt, &.{ .content = .{ .string = text }, .is_error = true, .structured = json.object(x.call.arena, .{ .isHardFailure = false }) catch null });
    }
};

fn toolRun(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const t: *ToolState = @ptrCast(@alignCast(ptr));
    const x = call.arena.create(ToolRun) catch @panic("out of memory"); // the batch would wait for ever
    // The entry may go away while the flow is prepared.
    x.* = .{ .server = call.arena.dupe(u8, t.server) catch "", .call = call, .cont = cont };
    if (t.s.one_shot) return x.fail(std.fmt.allocPrint(call.arena, "MCP server \"{s}\" requires OAuth authentication. Ask the user to run: zoder mcp login {s}", .{ x.server, x.server }) catch "Out of memory");
    if (t.s.flowOf(x.server)) |f| if (f.phase == .waiting) return x.offer(f.url);
    t.s.start(x.server, .{}, call.cancel, .{ .ctx = x, .func = ToolRun.started });
}

test "oauth flow: redirect addresses" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "https://x/cb", "http://localhost:1/cb", "my-app://cb", "com.example:/cb" }) |u| try testing.expect(usableRedirect(u));
    for ([_][]const u8{ "", "x", "://x", "JavaScript:alert(1)", "data:text/html,x", "file:///x", "http://x/ y", "a b:c" }) |u| try testing.expect(!usableRedirect(u));
    try testing.expectEqual(1234, (try redirectPort(a, "http://127.0.0.1:1234/x")).?);
    try testing.expect(try redirectPort(a, "https://app.example/x") == null);
    try testing.expectEqualStrings("/x/y", pathOf("http://localhost:1/x/y?z"));
    try testing.expectEqualStrings("/", pathOf("http://localhost:1"));
    try testing.expectEqualStrings(" (access_denied)", plainCode(a, "access_denied"));
    try testing.expectEqualStrings("", plainCode(a, "<b>"));
}

test "oauth flow: signInTool description matches single-prompt and multi-turn modes" {
    const testing = std.testing;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var reg: c.Registry = .init(testing.allocator);
    defer reg.deinit();
    const m = try Manager.init(t.rt, .{
        .registry = &reg,
        .client = .{ .rt = t.rt, .cwd = "/", .roots = &.{} },
        .host = .{ .registry = &reg },
    });
    defer m.deinit();
    try m.configure(&.{.{
        .name = "locked",
        .scope = .user,
        .source = "test",
        .kind = .http,
        .url = "https://locked.example/mcp",
        .raw = json.parseOrNull(a, "{\"httpUrl\":\"https://locked.example/mcp\"}").?,
    }});

    var sign_in: SignIn = .{
        .rt = t.rt,
        .manager = m,
        .store = .{ .io = t.rt.io, .file = "", .locks = "" },
        .client = undefined,
        .one_shot = true,
    };
    const one_shot_tool = try signInTool(&sign_in, a, "locked");
    try testing.expectEqualStrings("mcp__locked__authenticate", one_shot_tool.spec.name);
    try testing.expect(std.mem.find(u8, one_shot_tool.spec.description, "zoder mcp login locked") != null);
    try testing.expect(std.mem.find(u8, one_shot_tool.spec.description, "authorization URL") == null);

    sign_in.one_shot = false;
    const interactive_tool = try signInTool(&sign_in, a, "locked");
    try testing.expect(std.mem.find(u8, interactive_tool.spec.description, "authorization URL") != null);
}
