//! An MCP server behind a URL. Streamable HTTP sends every message as a POST
//! and reads the answer from its response, as JSON or as a stream of events.
//! The older protocol answers on one long stream instead, and says there where
//! to post. Requests run in jobs; the main thread owns the state.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const fetch = @import("../model/fetch.zig");
const sse = @import("../model/sse.zig");
const transport = @import("transport.zig");
const url_mod = @import("url.zig");
const Server = @import("config.zig").Server;
const Allocator = std.mem.Allocator;
const Failure = transport.Failure;

const max_redirects = 5;
const max_error_text = 2000;
/// The stream for what servers say without being asked is nice to have.
const max_listen_attempts = 3;

/// Bearer tokens. Called in jobs, from several threads.
pub const Auth = struct {
    ptr: *anyopaque,
    /// `refused`: the server did not accept this one, so another is needed.
    get: *const fn (*anyopaque, Allocator, refused: ?[]const u8, *const c.Cancel) Bearer,
};
pub const Bearer = union(enum) { none, token: []const u8, failed: []const u8 };

const Http = @This();

rt: *c.Runtime,
arena: std.heap.ArenaAllocator,
client: *fetch.HttpClient,
sink: transport.Sink,
auth: ?Auth,
name: []const u8,
url: []const u8,
headers: []const fetch.Header,
/// The configuration has an `Authorization` header.
static_auth: bool,
/// The older protocol.
legacy: bool,

cancel: c.Cancel,
shut: bool = false,
/// Jobs and events that still point here.
users: usize = 0,
active: std.ArrayList(*Job) = .empty,
/// In `rt.gpa`.
session_id: []const u8 = "",
version: []const u8 = "",
/// Where to post, once the older protocol said so.
endpoint: []const u8 = "",
/// `notifications/initialized`, until the server has it. Jobs run side by
/// side, and servers refuse requests that overtake it.
gate: ?*Job = null,
/// What waits for either.
waiting: std.ArrayList(*Job) = .empty,

pub const Options = struct {
    client: *fetch.HttpClient,
    server: *const Server,
    /// Use the older protocol.
    legacy: bool,
    auth: ?Auth = null,
};

pub fn open(rt: *c.Runtime, o: Options, sink: transport.Sink) Allocator.Error!transport.Transport {
    const h = try rt.gpa.create(Http);
    errdefer rt.gpa.destroy(h);
    h.* = .{
        .rt = rt,
        .arena = .init(rt.gpa),
        .client = o.client,
        .sink = sink,
        .auth = null,
        .name = "",
        .url = "",
        .headers = &.{},
        .static_auth = o.server.header("authorization") != null,
        .legacy = o.legacy,
        .cancel = .{ .parent = &rt.root_cancel },
    };
    errdefer h.arena.deinit();
    const a = h.arena.allocator();
    if (!h.static_auth) h.auth = o.auth;
    h.name = try a.dupe(u8, o.server.name);
    h.url = try a.dupe(u8, o.server.url);
    var headers: std.ArrayList(fetch.Header) = .empty;
    for (o.server.headers) |x| {
        const name = try fetch.cleanHeader(a, x[0]);
        if (name.len == 0 or std.mem.findAny(u8, name, " :\t") != null) continue;
        try headers.append(a, .{ .name = try a.dupe(u8, name), .value = try a.dupe(u8, try fetch.cleanHeader(a, x[1])) });
    }
    h.headers = headers.items;
    if (o.legacy) try h.startListening();
    return .{ .ptr = h, .vtable = &.{ .send = send, .abort = abort, .listen = listen, .close = close } };
}

fn from(ptr: *anyopaque) *Http {
    return @ptrCast(@alignCast(ptr));
}

fn close(ptr: *anyopaque) void {
    const h = from(ptr);
    h.shut = true;
    h.cancel.set();
    for (h.waiting.items) |j| j.destroy();
    h.waiting.clearRetainingCapacity();
    h.users += 1; // so that `release` runs at least once
    h.rt.complete(.{ .ctx = h, .func = struct {
        fn on(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
            from(ctx.?).release();
        }
    }.on }, .{});
}

fn release(h: *Http) void {
    h.users -= 1;
    if (h.users > 0 or !h.shut) return;
    const gpa = h.rt.gpa;
    h.active.deinit(gpa);
    h.waiting.deinit(gpa);
    gpa.free(h.session_id);
    gpa.free(h.version);
    gpa.free(h.endpoint);
    h.arena.deinit();
    gpa.destroy(h);
}

fn keep(h: *Http, slot: *[]const u8, text: []const u8) void {
    const own = h.rt.gpa.dupe(u8, text) catch return;
    h.rt.gpa.free(slot.*);
    slot.* = own;
}

fn abort(ptr: *anyopaque, id: i64) void {
    const h = from(ptr);
    for (h.active.items) |j| if (j.id == id) {
        j.dropped = true;
        j.cancel.set();
    };
    for (h.waiting.items, 0..) |j, i| if (j.id == id) {
        _ = h.waiting.orderedRemove(i);
        j.destroy();
        return;
    };
}

fn listen(ptr: *anyopaque, version: []const u8) void {
    const h = from(ptr);
    h.keep(&h.version, version);
    if (!h.legacy) h.startListening() catch {};
}

// ---- one message ------------------------------------------------------------

const Job = struct {
    h: *Http,
    arena: std.heap.ArenaAllocator,
    id: ?i64,
    url: []const u8,
    body: []const u8,
    headers: []const fetch.Header,
    had_session: bool,
    cancel: c.Cancel,
    /// Nobody wants to hear about it any more.
    dropped: bool = false,
    /// It is the `gate`.
    first: bool = false,

    // Set by the job.
    answered: bool = false,
    session: ?[]const u8 = null,
    failure: ?Failure = null,
    parser: ?sse.Parser = null,
    parse_failed: bool = false,

    fn destroy(j: *Job) void {
        const gpa = j.h.rt.gpa;
        j.arena.deinit();
        gpa.destroy(j);
    }

    fn work(_: Allocator, j: *Job) c.Runtime.Result {
        j.run() catch {
            j.failure = .{ .kind = .transport, .text = "Out of memory" };
        };
        return .{};
    }

    fn run(j: *Job) Allocator.Error!void {
        const h = j.h;
        const a = j.arena.allocator();
        var refused: ?[]const u8 = null;
        while (true) {
            const bearer: Bearer = if (h.auth) |x| x.get(x.ptr, a, refused, &j.cancel) else .none;
            // Without another token the first refusal stands.
            if (refused != null and bearer == .none) return;
            const token = switch (bearer) {
                .none => null,
                .token => |t| t,
                .failed => |why| {
                    j.failure = .{ .kind = .transport, .text = why };
                    return;
                },
            };
            j.failure = null;
            const o = try request(h, a, .{
                .method = .POST,
                .url = j.url,
                .headers = j.headers,
                .body = j.body,
                .max_body = transport.max_message_bytes,
                .sink = .{ .ctx = j, .head = onHead, .chunk = onChunk },
            }, token, &j.cancel);
            if (j.parser) |*p| {
                if (o == .ok and !j.answered and !j.parse_failed) p.finish() catch {};
                p.deinit();
                j.parser = null;
            }
            try j.read(o);
            const f = j.failure orelse return;
            if (f.kind != .unauthorized or refused != null or h.auth == null) return;
            // The request did not run, so it can be sent again.
            refused = token orelse "";
        }
    }

    fn onHead(ctx: *anyopaque, head: *const fetch.Head) bool {
        const j: *Job = @ptrCast(@alignCast(ctx));
        if (!head.ok()) return false;
        // The body may never end.
        if (j.first) Event.opened(j.h) catch {};
        if (head.get("mcp-session-id")) |s| j.session = s;
        const kind = head.get("content-type") orelse "";
        if (std.ascii.findIgnoreCase(kind, "text/event-stream") == null) return false;
        j.parser = .init(j.h.rt.gpa, .{ .ctx = j, .func = onEvent });
        return true;
    }

    fn onChunk(ctx: *anyopaque, bytes: []const u8) bool {
        const j: *Job = @ptrCast(@alignCast(ctx));
        j.parser.?.feed(bytes) catch |e| {
            j.parse_failed = e != error.HandlerStopped;
            return false;
        };
        return true;
    }

    fn onEvent(ctx: *anyopaque, _: []const u8, data: []const u8) bool {
        const j: *Job = @ptrCast(@alignCast(ctx));
        Event.message(j.h, data, j) catch {};
        return !j.answered;
    }

    fn read(j: *Job, o: fetch.Outcome) Allocator.Error!void {
        const a = j.arena.allocator();
        switch (o) {
            .canceled => j.failure = .{ .kind = .canceled, .text = "The request was cancelled" },
            .timeout => j.failure = .{ .kind = .timeout, .text = "The request timed out" },
            .failed => |f| j.failure = .{ .kind = .transport, .text = try std.fmt.allocPrint(a, "{s}{s}", .{ if (f.refused) "ECONNREFUSED: Unable to connect. " else "", f.detail }) },
            .ok => |r| {
                if (!r.head.ok()) {
                    j.failure = try j.refusal(r);
                    return;
                }
                const body = util.trimSpace(r.body);
                if (body.len > 0) {
                    const v = json.parse(a, body) catch |e| {
                        if (e == error.OutOfMemory) return error.OutOfMemory;
                        // The answer to a notification does not matter.
                        if (j.id != null and !j.h.legacy) j.failure = .{ .kind = .status, .text = "The server sent something other than MCP", .status = 415 };
                        return;
                    };
                    for (if (v == .array) v.array.items else @as([]const json.Value, &.{v})) |m| try Event.value(j.h, m, j);
                }
                if (j.id != null and !j.answered and !j.h.legacy) j.failure = .{ .kind = .transport, .text = "The server closed the connection without an answer" };
            },
        }
    }

    fn refusal(j: *Job, r: fetch.Response) Allocator.Error!Failure {
        const a = j.arena.allocator();
        const status = r.head.status;
        const challenge = r.head.get("www-authenticate") orelse "";
        const text = try std.fmt.allocPrint(a, "Error POSTing to endpoint (HTTP {d}): {s}", .{ status, util.cutUtf8(util.trimSpace(r.body), max_error_text) });
        if (status == 401) return .{ .kind = .unauthorized, .text = if (j.h.static_auth)
            try std.fmt.allocPrint(a, "MCP server '{s}' rejected its static Authorization header; OAuth is not used for a server that sets one.", .{j.h.name})
        else
            text, .status = status, .challenge = challenge };
        if (status == 403 and std.mem.find(u8, challenge, "insufficient_scope") != null) return .{ .kind = .insufficient_scope, .text = text, .status = status, .challenge = challenge };
        const lost = (status == 404 and j.had_session) or (status == 400 and (std.mem.find(u8, r.body, "No active SSE session for sessionId=") != null or
            std.mem.find(u8, r.body, "Server not initialized") != null or std.mem.find(u8, r.body, "-32002") != null));
        // An error with an id is an answer like any other.
        if (!lost) if (json.parseOrNull(a, r.body)) |v| if (transport.errorText(v) != null) if (json.get(v, "id")) |id| if (j.id != null and id == .integer and id.integer == j.id.?) {
            try Event.value(j.h, v, j);
            return .{ .kind = .status, .text = "", .status = status };
        };
        return .{ .kind = if (lost) .session_lost else .status, .text = text, .status = status };
    }

    fn done(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const j: *Job = @ptrCast(@alignCast(ctx.?));
        const h = j.h;
        for (h.active.items, 0..) |x, i| if (x == j) {
            _ = h.active.swapRemove(i);
            break;
        };
        if (!h.shut and !j.dropped) {
            if (j.session) |s| if (h.session_id.len == 0) h.keep(&h.session_id, s);
            if (j.failure) |f| if (!j.answered) if (j.id) |id| h.sink.failed(h.sink.ptr, id, f);
        }
        if (h.gate == j) h.passed();
        j.destroy();
        h.release();
    }
};

fn send(ptr: *anyopaque, m: transport.Outgoing) void {
    const h = from(ptr);
    h.post(m) catch if (m.id) |id| {
        // Not from inside `send`.
        const Late = struct { h: *Http, id: i64 };
        const late = h.rt.gpa.create(Late) catch return;
        late.* = .{ .h = h, .id = id };
        h.users += 1;
        h.rt.complete(.{ .ctx = late, .func = struct {
            fn on(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
                const x: *Late = @ptrCast(@alignCast(ctx.?));
                if (!x.h.shut) x.h.sink.failed(x.h.sink.ptr, x.id, .{ .kind = .transport, .text = "Out of memory" });
                x.h.release();
                rt.gpa.destroy(x);
            }
        }.on }, .{});
    };
}

fn post(h: *Http, m: transport.Outgoing) Allocator.Error!void {
    const gpa = h.rt.gpa;
    const j = try gpa.create(Job);
    errdefer gpa.destroy(j);
    j.* = .{ .h = h, .arena = .init(gpa), .id = m.id, .url = h.url, .body = "", .headers = &.{}, .had_session = h.session_id.len > 0, .cancel = .{ .parent = &h.cancel } };
    errdefer j.arena.deinit();
    const a = j.arena.allocator();
    j.body = try json.stringifyOpts(a, m.message, .{ .sort_keys = false });
    var list: std.ArrayList(fetch.Header) = .empty;
    try list.append(a, .{ .name = "Content-Type", .value = "application/json" });
    try list.append(a, .{ .name = "Accept", .value = "application/json, text/event-stream" });
    if (m.version.len > 0) try list.append(a, .{ .name = "MCP-Protocol-Version", .value = try a.dupe(u8, m.version) });
    if (m.modern) {
        if (m.method.len > 0) try list.append(a, .{ .name = "Mcp-Method", .value = try a.dupe(u8, m.method) });
        if (m.target.len > 0) try list.append(a, .{ .name = "Mcp-Name", .value = try encodeValue(a, m.target) });
    }
    if (h.session_id.len > 0) try list.append(a, .{ .name = "Mcp-Session-Id", .value = try a.dupe(u8, h.session_id) });
    try overlay(a, &list, h.headers);
    j.headers = list.items;
    if (h.gate != null or (h.legacy and h.endpoint.len == 0)) return h.waiting.append(gpa, j);
    j.first = std.mem.eql(u8, m.method, "notifications/initialized");
    try h.startJob(j);
    if (j.first) h.gate = j;
}

/// The server has the message that the others wait for.
fn passed(h: *Http) void {
    h.gate = null;
    if (!h.shut) h.startWaiting();
}

fn startWaiting(h: *Http) void {
    var list = h.waiting;
    h.waiting = .empty;
    defer list.deinit(h.rt.gpa);
    for (list.items) |j| h.startJob(j) catch {
        const id = j.id;
        j.destroy();
        // The sink may close the transport, but only marks it.
        if (id) |x| if (!h.shut) h.sink.failed(h.sink.ptr, x, .{ .kind = .transport, .text = "Out of memory" });
    };
}

fn startJob(h: *Http, j: *Job) Allocator.Error!void {
    if (h.legacy) j.url = try j.arena.allocator().dupe(u8, h.endpoint);
    try h.active.append(h.rt.gpa, j);
    errdefer _ = h.active.pop();
    try h.rt.spawn(.{ .ctx = j, .func = Job.done }, Job.work, j);
    h.users += 1;
}

/// What the user configured replaces what this program sends by itself.
fn overlay(a: Allocator, list: *std.ArrayList(fetch.Header), more: []const fetch.Header) Allocator.Error!void {
    for (more) |x| {
        for (list.items) |*old| {
            if (std.ascii.eqlIgnoreCase(old.name, x.name)) {
                old.value = x.value;
                break;
            }
        } else try list.append(a, x);
    }
}

// Copied from oi dafb92a `plane/mcp.zig`, MIT (see THIRD_PARTY_NOTICES.md).
/// A header value for any text, the way MCP 2026-07-28 wants it.
fn encodeValue(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const plain = for (raw) |ch| {
        if (ch < 0x20 or ch > 0x7e) break false;
    } else raw.len == 0 or (raw[0] != ' ' and raw[raw.len - 1] != ' ' and !std.mem.startsWith(u8, raw, "=?base64?"));
    if (plain) return a.dupe(u8, raw);
    const buf = try a.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    return std.fmt.allocPrint(a, "=?base64?{s}?=", .{std.base64.standard.Encoder.encode(buf, raw)});
}

/// Follows redirects as far as that is safe. The token and the configured
/// `Authorization` stay with the origin of the server.
fn request(h: *Http, a: Allocator, first: fetch.Request, token: ?[]const u8, cancel: *const c.Cancel) Allocator.Error!fetch.Outcome {
    var r = first;
    const home = try url_mod.parse(a, h.url) orelse return .{ .failed = .{ .detail = "The URL of the server is not valid" } };
    var hops: usize = 0;
    while (true) : (hops += 1) {
        const at = try url_mod.parse(a, r.url) orelse return .{ .failed = .{ .detail = "The server redirects to a URL that is not valid" } };
        var headers: std.ArrayList(fetch.Header) = .empty;
        for (first.headers) |x| if (at.sameOrigin(home) or !std.ascii.eqlIgnoreCase(x.name, "authorization")) try headers.append(a, x);
        if (token) |t| if (at.sameOrigin(home)) try headers.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{t}) });
        r.headers = headers.items;
        const o = fetch.fetch(h.client, a, r, cancel);
        if (o != .ok) return o;
        const status = o.ok.head.status;
        const moved = status == 307 or status == 308 or (r.method == .GET and (status == 301 or status == 302 or status == 303));
        if (!moved) return o;
        if (hops == max_redirects) return .{ .failed = .{ .detail = "The server redirects too often" } };
        r.url = try url_mod.resolve(a, r.url, o.ok.head.get("location") orelse "") orelse return .{ .failed = .{ .detail = "The server redirects to a URL that is not valid" } };
        const next = (try url_mod.parse(a, r.url)).?;
        if (home.secure() and !next.secure()) return .{ .failed = .{ .detail = "The server redirects to a connection that is not encrypted" } };
    }
}

// ---- events for the main thread ---------------------------------------------

const Event = struct {
    h: *Http,
    arena: std.heap.ArenaAllocator,
    what: union(enum) { message: json.Value, endpoint: []const u8, closed: []const u8, opened },
    /// The request whose response this came with.
    job: ?*Job = null,

    fn create(h: *Http) Allocator.Error!*Event {
        const e = try h.rt.gpa.create(Event);
        e.* = .{ .h = h, .arena = .init(h.rt.gpa), .what = .{ .closed = "" } };
        return e;
    }

    fn drop(e: *Event) void {
        const gpa = e.h.rt.gpa;
        e.arena.deinit();
        gpa.destroy(e);
    }

    /// In a job, whose reference keeps the transport alive until the event ran:
    /// the end of the job is queued behind it.
    fn post(e: *Event) void {
        e.h.rt.complete(.{ .ctx = e, .func = deliver }, .{});
    }

    fn message(h: *Http, raw: []const u8, job: ?*Job) Allocator.Error!void {
        const e = try create(h);
        errdefer e.drop();
        const v = json.parse(e.arena.allocator(), raw) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return e.drop();
        };
        // Some servers put several messages into one event.
        if (v == .array) {
            for (v.array.items) |x| try value(h, x, job);
            return e.drop();
        }
        e.what = .{ .message = v };
        e.job = job;
        if (job) |j| note(j, v);
        e.post();
    }

    fn value(h: *Http, v: json.Value, job: ?*Job) Allocator.Error!void {
        const e = try create(h);
        errdefer e.drop();
        e.what = .{ .message = try json.clone(e.arena.allocator(), v) };
        e.job = job;
        if (job) |j| note(j, v);
        e.post();
    }

    fn note(j: *Job, v: json.Value) void {
        const id = json.get(v, "id") orelse return;
        if (j.id != null and id == .integer and id.integer == j.id.? and json.get(v, "method") == null) j.answered = true;
    }

    fn opened(h: *Http) Allocator.Error!void {
        const e = try create(h);
        e.what = .opened;
        e.post();
    }

    fn text(h: *Http, comptime tag: enum { endpoint, closed }, s: []const u8) Allocator.Error!void {
        const e = try create(h);
        errdefer e.drop();
        const own = try e.arena.allocator().dupe(u8, s);
        e.what = switch (tag) {
            .endpoint => .{ .endpoint = own },
            .closed => .{ .closed = own },
        };
        e.post();
    }

    fn deliver(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
        const e: *Event = @ptrCast(@alignCast(ctx.?));
        const h = e.h;
        // What the message leads to already belongs to the session. The end of
        // the job is queued behind this, so it still exists.
        if (e.job) |j| if (j.session) |s| if (h.session_id.len == 0) h.keep(&h.session_id, s);
        if (!h.shut) switch (e.what) {
            .message => |v| h.sink.message(h.sink.ptr, v),
            .closed => |why| h.sink.closed(h.sink.ptr, why),
            .endpoint => |u| {
                h.keep(&h.endpoint, u);
                if (h.gate == null) h.startWaiting();
            },
            .opened => if (h.gate != null) h.passed(),
        };
        e.drop();
    }
};

// ---- the long stream --------------------------------------------------------

const Listener = struct {
    h: *Http,
    arena: std.heap.ArenaAllocator,
    session: []const u8,
    version: []const u8,
    parser: ?sse.Parser = null,
    /// The older protocol told where to post.
    ready: bool = false,
    problem: []const u8 = "",
    opened: bool = false,

    fn work(_: Allocator, l: *Listener) c.Runtime.Result {
        l.run() catch {};
        return .{};
    }

    fn run(l: *Listener) Allocator.Error!void {
        const h = l.h;
        var attempt: usize = 0;
        while (attempt < max_listen_attempts) : (attempt += 1) {
            if (attempt > 0) h.cancel.sleep(h.rt.io, @as(u64, 1000) << @intCast(attempt)) catch return;
            l.opened = false;
            const again = try l.once();
            if (h.cancel.requested()) return;
            if (h.legacy) return Event.text(h, .closed, if (l.problem.len > 0) l.problem else "The event stream ended");
            if (!again) return;
            if (l.opened) attempt = 0;
        }
    }

    /// False: there is no such stream.
    fn once(l: *Listener) Allocator.Error!bool {
        const h = l.h;
        const a = l.arena.allocator();
        var list: std.ArrayList(fetch.Header) = .empty;
        try list.append(a, .{ .name = "Accept", .value = "text/event-stream" });
        if (l.version.len > 0) try list.append(a, .{ .name = "MCP-Protocol-Version", .value = l.version });
        if (l.session.len > 0) try list.append(a, .{ .name = "Mcp-Session-Id", .value = l.session });
        try overlay(a, &list, h.headers);
        var refused: ?[]const u8 = null;
        while (true) {
            const bearer: Bearer = if (h.auth) |x| x.get(x.ptr, a, refused, &h.cancel) else .none;
            if (bearer == .failed) {
                l.problem = bearer.failed;
                return false;
            }
            const token = if (bearer == .token) bearer.token else null;
            // Without another token the first refusal stands.
            if (refused != null and token == null) {
                l.problem = unauthorized_text;
                return false;
            }
            const o = try request(h, a, .{ .method = .GET, .url = h.url, .headers = list.items, .sink = .{ .ctx = l, .head = onHead, .chunk = onChunk } }, token, &h.cancel);
            if (l.parser) |*p| {
                p.deinit();
                l.parser = null;
                return true;
            }
            switch (o) {
                .ok => |r| {
                    if (r.head.status == 401 and refused == null and h.auth != null) {
                        refused = token orelse "";
                        continue;
                    }
                    l.problem = if (r.head.status == 401) unauthorized_text else if (r.head.status == 200) "SSE error: The server sent something other than a stream of events" else try std.fmt.allocPrint(a, "SSE error: Non-200 status code ({d})", .{r.head.status});
                    return false;
                },
                .failed => |f| {
                    l.problem = try std.fmt.allocPrint(a, "SSE error: {s}", .{f.detail});
                    if (f.permanent) return false;
                },
                .canceled, .timeout => {},
            }
            return true;
        }
    }

    fn onHead(ctx: *anyopaque, head: *const fetch.Head) bool {
        const l: *Listener = @ptrCast(@alignCast(ctx));
        if (head.status != 200 or std.ascii.findIgnoreCase(head.get("content-type") orelse "", "text/event-stream") == null) return false;
        l.parser = .init(l.h.rt.gpa, .{ .ctx = l, .func = onEvent });
        // Only failures count: a proxy may end a quiet stream every minute.
        l.opened = true;
        return true;
    }

    fn onChunk(ctx: *anyopaque, bytes: []const u8) bool {
        const l: *Listener = @ptrCast(@alignCast(ctx));
        l.parser.?.feed(bytes) catch return false;
        return true;
    }

    fn onEvent(ctx: *anyopaque, name: []const u8, data: []const u8) bool {
        const l: *Listener = @ptrCast(@alignCast(ctx));
        return l.handle(name, data) catch false;
    }

    fn handle(l: *Listener, name: []const u8, data: []const u8) Allocator.Error!bool {
        const h = l.h;
        if (!std.mem.eql(u8, name, "endpoint")) {
            try Event.message(h, data, null);
            return true;
        }
        if (!h.legacy) return true;
        const a = l.arena.allocator();
        const home = (try url_mod.parse(a, h.url)).?;
        const target = try url_mod.resolve(a, h.url, util.trimSpace(data)) orelse {
            l.problem = "The server named an endpoint that is not valid";
            return false;
        };
        // Tokens and messages must not go to somebody else.
        if (!(try url_mod.parse(a, target)).?.sameOrigin(home)) {
            l.problem = "The server named an endpoint on another origin";
            return false;
        }
        l.ready = true;
        try Event.text(h, .endpoint, target);
        return true;
    }

    fn done(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const l: *Listener = @ptrCast(@alignCast(ctx.?));
        const h = l.h;
        l.arena.deinit();
        rt.gpa.destroy(l);
        h.release();
    }
};

/// How the older protocol reports a missing token.
pub const unauthorized_text = "SSE error: Non-200 status code (401)";

fn startListening(h: *Http) Allocator.Error!void {
    const l = try h.rt.gpa.create(Listener);
    errdefer h.rt.gpa.destroy(l);
    l.* = .{ .h = h, .arena = .init(h.rt.gpa), .session = "", .version = "" };
    errdefer l.arena.deinit();
    l.session = try l.arena.allocator().dupe(u8, h.session_id);
    l.version = try l.arena.allocator().dupe(u8, h.version);
    h.rt.spawnThread(.{ .ctx = l, .func = Listener.done }, Listener.work, l) catch return error.OutOfMemory;
    h.users += 1;
}

test "mcp http: header values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("get_x", try encodeValue(a, "get_x"));
    try std.testing.expectEqualStrings("=?base64?w6k=?=", try encodeValue(a, "é"));
    var list: std.ArrayList(fetch.Header) = .empty;
    try list.append(a, .{ .name = "Accept", .value = "x" });
    try overlay(a, &list, &.{ .{ .name = "accept", .value = "y" }, .{ .name = "z", .value = "1" } });
    try std.testing.expectEqualStrings("y", list.items[0].value);
    try std.testing.expectEqual(2, list.items.len);
}

test "mcp http: unusable proxy stops Streamable HTTP and legacy SSE without direct connection" {
    const testing = std.testing;
    var t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var server: fetch.TestServer = try .init(threaded.io(), &.{"HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 36\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}"});
    defer server.deinit();
    try server.start();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/mcp", .{server.port()});
    const srv_cfg: Server = .{ .name = "s", .scope = .user, .source = "", .kind = .http, .url = url };

    const Probe = struct {
        done: bool = false,
        got_message: bool = false,
        text: []const u8 = "",
        a: Allocator,
        fn onMessage(ctx: *anyopaque, _: json.Value) void {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            p.got_message = true;
            p.done = true;
        }
        fn onFailed(ctx: *anyopaque, _: i64, f: Failure) void {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            p.text = p.a.dupe(u8, f.text) catch "";
            p.done = true;
        }
        fn onClosed(ctx: *anyopaque, why: []const u8) void {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            p.text = p.a.dupe(u8, why) catch "";
            p.done = true;
        }
        fn sink(p: *@This()) transport.Sink {
            return .{ .ptr = p, .message = onMessage, .failed = onFailed, .closed = onClosed };
        }
    };

    // 1. Streamable HTTP fails closed without touching the direct server.
    {
        var env: std.process.Environ.Map = .init(a);
        try env.put("HTTP_PROXY", "socks5://alice:s3cr3t@127.0.0.1:1080");
        var hc: fetch.HttpClient = undefined;
        hc.init(testing.allocator, threaded.io(), &env);
        defer hc.deinit();
        var probe: Probe = .{ .a = a };
        const tr = try open(t.rt, .{ .client = &hc, .server = &srv_cfg, .legacy = false }, probe.sink());
        tr.vtable.send(tr.ptr, .{ .id = 1, .message = try json.object(a, .{ .jsonrpc = "2.0", .id = @as(i64, 1), .method = "ping" }) });
        t.rt.pumpUntil(&probe.done);
        tr.vtable.close(tr.ptr);
        while (t.rt.busy()) t.rt.pumpOnce();
        try testing.expect(!probe.got_message);
        try testing.expect(std.mem.find(u8, probe.text, "HTTP_PROXY") != null);
        try testing.expect(std.mem.find(u8, probe.text, "http://") != null);
        try testing.expect(std.mem.find(u8, probe.text, "https://") != null);
        try testing.expect(std.mem.find(u8, probe.text, "alice") == null);
        try testing.expect(std.mem.find(u8, probe.text, "s3cr3t") == null);
        try testing.expectEqual(@as(usize, 0), server.n);
    }

    // 2. Legacy SSE fails closed on the GET stream without retrying or touching the server.
    {
        var env: std.process.Environ.Map = .init(a);
        try env.put("ALL_PROXY", "ftp://bob:pw999@nope:21");
        var hc: fetch.HttpClient = undefined;
        hc.init(testing.allocator, threaded.io(), &env);
        defer hc.deinit();
        var probe: Probe = .{ .a = a };
        const start_ms = util.monoMs(threaded.io());
        const tr = try open(t.rt, .{ .client = &hc, .server = &srv_cfg, .legacy = true }, probe.sink());
        t.rt.pumpUntil(&probe.done);
        tr.vtable.close(tr.ptr);
        while (t.rt.busy()) t.rt.pumpOnce();
        try testing.expect(util.monoMs(threaded.io()) - start_ms < 1000);
        try testing.expect(std.mem.find(u8, probe.text, "ALL_PROXY") != null);
        try testing.expect(std.mem.find(u8, probe.text, "http://") != null);
        try testing.expect(std.mem.find(u8, probe.text, "https://") != null);
        try testing.expect(std.mem.find(u8, probe.text, "bob") == null);
        try testing.expect(std.mem.find(u8, probe.text, "pw999") == null);
        try testing.expectEqual(@as(usize, 0), server.n);
    }

    // 3. NO_PROXY allows direct connection.
    {
        var env: std.process.Environ.Map = .init(a);
        try env.put("HTTP_PROXY", "socks5://alice:s3cr3t@127.0.0.1:1080");
        try env.put("NO_PROXY", "127.0.0.1");
        var hc: fetch.HttpClient = undefined;
        hc.init(testing.allocator, threaded.io(), &env);
        defer hc.deinit();
        var probe: Probe = .{ .a = a };
        const tr = try open(t.rt, .{ .client = &hc, .server = &srv_cfg, .legacy = false }, probe.sink());
        tr.vtable.send(tr.ptr, .{ .id = 1, .message = try json.object(a, .{ .jsonrpc = "2.0", .id = @as(i64, 1), .method = "ping" }) });
        t.rt.pumpUntil(&probe.done);
        tr.vtable.close(tr.ptr);
        while (t.rt.busy()) t.rt.pumpOnce();
        try testing.expect(probe.got_message);
        try testing.expectEqual(@as(usize, 1), server.n);
    }
}
