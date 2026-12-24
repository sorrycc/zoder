//! Runs a hook that is an HTTP endpoint. Follows QC `core/hooks/hookRunner.ts`
//! and `httpHookPolicy.ts`, except that redirects are not followed: they would
//! lead around the list of allowed URLs.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const rules = @import("../permission/rules.zig");
const c = @import("../runtime/contracts.zig");
const fetch = @import("../model/fetch.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;

const max_body_bytes = 4 << 20;

pub const Options = struct {
    client: *fetch.HttpClient,
    http: types.Http,
    event: c.HookEvent,
    input: json.Value,
    timeout_ms: u64,
    cancel: *const c.Cancel,
    env: *const std.process.Environ.Map,
};

const Job = struct {
    client: *fetch.HttpClient,
    url: []const u8,
    headers: []const fetch.Header,
    body: []const u8,
    event: c.HookEvent,
    timeout_ms: u64,
    cancel: *const c.Cancel,
    cont: types.EndedCont,
    arena: std.heap.ArenaAllocator,
    ended: types.Ended = .{},

    fn work(_: Allocator, j: *Job) c.Runtime.Result {
        j.ended = j.run() catch .{ .failure = "Out of memory" };
        return .{};
    }

    fn run(j: *Job) Allocator.Error!types.Ended {
        const a = j.arena.allocator();
        const deadline: std.atomic.Value(i64) = .init(util.monoMs(j.client.io) +| std.math.lossyCast(i64, j.timeout_ms));
        const o = fetch.fetch(j.client, a, .{ .url = j.url, .headers = j.headers, .body = j.body, .deadline_ms = &deadline, .max_body = max_body_bytes }, j.cancel);
        switch (o) {
            .canceled, .timeout => {
                const text = if (o == .timeout) try std.fmt.allocPrint(a, "HTTP hook timed out after {d}s", .{@as(f64, @floatFromInt(j.timeout_ms)) / 1000}) else "Hook cancelled";
                return .{ .failure = text, .response = .{ .output = "Hook cancelled", .outcome = .cancelled } };
            },
            .failed => |f| return failure(try std.fmt.allocPrint(a, "HTTP hook request failed: {s}", .{f.detail}), "", null),
            .ok => |r| {
                if (!r.head.ok()) return failure(try std.fmt.allocPrint(a, "HTTP hook returned {d}: {s}", .{ r.head.status, util.truncateUtf16(r.body, 5000) }), "", r.head.status);
                const reader: types.Reader = .{ .event = j.event, .http = true };
                switch (try reader.read(a, r.body)) {
                    .effect => |x| return .{ .effect = x, .response = .{ .stdout = r.body, .output = r.body } },
                    .bad => |why| return failure(why, r.body, r.head.status),
                }
            },
        }
    }

    fn failure(text: []const u8, body: []const u8, status: ?u16) types.Ended {
        return .{ .failure = text, .response = .{
            .stdout = body,
            .stderr = text,
            .output = if (body.len > 0) body else text,
            .exit_code = if (status) |s| s else null,
            .outcome = .@"error",
        } };
    }

    fn done(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const j: *Job = @ptrCast(@alignCast(ctx.?));
        j.cont.func(j.cont.ctx, rt, &j.ended);
        j.arena.deinit();
        rt.gpa.destroy(j);
    }
};

/// Main thread. `cont` runs exactly once, never from inside this call.
pub fn start(rt: *c.Runtime, o: Options, cont: types.EndedCont) Allocator.Error!void {
    const j = try rt.gpa.create(Job);
    errdefer rt.gpa.destroy(j);
    j.* = .{ .client = o.client, .url = "", .headers = &.{}, .body = "", .event = o.event, .timeout_ms = o.timeout_ms, .cancel = o.cancel, .cont = cont, .arena = .init(rt.gpa) };
    errdefer j.arena.deinit();
    const a = j.arena.allocator();
    j.url = try a.dupe(u8, o.http.url);
    var headers: std.ArrayList(fetch.Header) = .empty;
    for ([_][2][]const u8{ .{ "Content-Type", "application/json" }, .{ "Accept", "application/json" } }) |x| {
        for (o.http.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h[0], x[0])) break;
        } else try headers.append(a, .{ .name = x[0], .value = x[1] });
    }
    for (o.http.headers) |h| {
        const name = try fetch.cleanHeader(a, h[0]);
        if (!validName(name)) continue;
        try headers.append(a, .{ .name = try a.dupe(u8, name), .value = try fetch.cleanHeader(a, try expand(a, o.env, h[1], o.http.allowed_env)) });
    }
    j.headers = headers.items;
    var body = try json.object(a, .{ .event = @as([]const u8, @tagName(o.event)) });
    if (o.input == .object) for (o.input.object.keys(), o.input.object.values()) |k, v| try json.put(a, &body, k, v);
    j.body = try json.stringifyOpts(a, body, .{ .sort_keys = false });
    try rt.spawn(.{ .ctx = j, .func = Job.done }, Job.work, j);
}

fn validName(s: []const u8) bool {
    for (s) |ch| if (ch <= ' ' or ch >= 0x7f or ch == ':') return false;
    return s.len > 0;
}

/// Replaces `${NAME}` and `$NAME`, upper case only. Names that are not allowed
/// become empty.
fn expand(a: Allocator, env: *const std.process.Environ.Map, text: []const u8, allowed: ?[]const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '$') {
            try out.append(a, text[i]);
            i += 1;
            continue;
        }
        const braced = i + 1 < text.len and text[i + 1] == '{';
        const start_at = i + 1 + @intFromBool(braced);
        var end = start_at;
        while (end < text.len and (std.ascii.isUpper(text[end]) or text[end] == '_' or (end > start_at and std.ascii.isDigit(text[end])))) end += 1;
        if (end == start_at or (braced and (end == text.len or text[end] != '}'))) {
            try out.append(a, '$');
            i += 1;
            continue;
        }
        const name = text[start_at..end];
        const ok = if (allowed) |list| for (list) |x| {
            if (std.mem.eql(u8, x, name)) break true;
        } else false else true;
        if (ok) try out.appendSlice(a, env.get(name) orelse "");
        i = end + @intFromBool(braced);
    }
    return out.items;
}

// ---- which URLs -------------------------------------------------------------

/// Why the hook must not run, or null.
pub fn problem(a: Allocator, url: []const u8, allowed: ?[]const []const u8) Allocator.Error!?[]const u8 {
    const uri = std.Uri.parse(url) catch return try std.fmt.allocPrint(a, "Invalid HTTP hook URL: {s}", .{url});
    if (uri.host == null) return try std.fmt.allocPrint(a, "Invalid HTTP hook URL: {s}", .{url});
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https"))
        return try std.fmt.allocPrint(a, "HTTP hook URL must use http or https protocol, got: {s}:", .{uri.scheme});
    const list = allowed orelse return null;
    for (list) |pattern| if (try urlMatches(a, url, pattern)) return null;
    return try std.fmt.allocPrint(a, "HTTP hook blocked: {s} does not match any pattern in allowedHttpHookUrls", .{url});
}

const Parts = struct {
    scheme: []const u8,
    host: []const u8,
    port: []const u8,
    /// Path and query. Empty when there is only an origin.
    rest: []const u8,

    /// `*` may stand anywhere, so `std.Uri` is of no use.
    fn of(a: Allocator, url: []const u8) Allocator.Error!?Parts {
        const colon = std.mem.find(u8, url, "://") orelse return null;
        const scheme = try std.ascii.allocLowerString(a, url[0..colon]);
        const after = url[colon + 3 ..];
        const end = std.mem.findAny(u8, after, "/?#") orelse after.len;
        var authority = after[0..end];
        if (std.mem.findScalarLast(u8, authority, '@')) |at| authority = authority[at + 1 ..];
        const bracket = std.mem.findScalarLast(u8, authority, ']') orelse 0;
        const port_at = std.mem.findScalarPos(u8, authority, bracket, ':') orelse authority.len;
        var port = if (port_at < authority.len) authority[port_at + 1 ..] else "";
        if (std.mem.eql(u8, port, if (std.mem.eql(u8, scheme, "https")) "443" else "80")) port = "";
        const host = std.mem.trimEnd(u8, authority[0..port_at], ".");
        const hash = std.mem.findScalar(u8, after, '#') orelse after.len;
        const rest = after[end..@max(end, hash)];
        return .{ .scheme = scheme, .host = try std.ascii.allocLowerString(a, host), .port = port, .rest = try resolved(a, rest) };
    }

    /// Without `.` and `..`, as the server will read the path. Otherwise
    /// `/hooks/../admin` would count as below `/hooks/`.
    fn resolved(a: Allocator, rest: []const u8) Allocator.Error![]const u8 {
        const query = std.mem.findScalar(u8, rest, '?') orelse rest.len;
        if (query == 0) return rest;
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitAny(u8, rest[1..query], "/\\");
        while (it.next()) |x| {
            const dots = dotCount(x);
            if (dots == 2) _ = parts.pop();
            if (dots == 0) try parts.append(a, x) else if (it.peek() == null) try parts.append(a, "");
        }
        return std.fmt.allocPrint(a, "/{s}{s}", .{ try std.mem.join(a, "/", parts.items), rest[query..] });
    }

    /// 1 for `.`, 2 for `..`, 0 for any other name. A dot can be written `%2e`.
    fn dotCount(name: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < name.len) : (n += 1) {
            if (name[i] == '.') i += 1 else if (std.ascii.startsWithIgnoreCase(name[i..], "%2e")) i += 3 else return 0;
        }
        return if (n <= 2) n else 0;
    }
};

/// Compares part by part, so that `*` in the host cannot reach into the path.
fn urlMatches(a: Allocator, url: []const u8, pattern: []const u8) Allocator.Error!bool {
    if (std.mem.eql(u8, pattern, "*")) return true;
    const u = try Parts.of(a, url) orelse return false;
    const p = try Parts.of(a, pattern) orelse return false;
    if (std.mem.findScalar(u8, u.host, '/') != null) return false;
    if (!std.mem.eql(u8, p.scheme, "*") and !std.mem.eql(u8, p.scheme, u.scheme)) return false;
    if (!star(p.host, u.host)) return false;
    if (!std.mem.eql(u8, p.port, "*") and !std.mem.eql(u8, p.port, u.port)) return false;
    // An origin alone covers every path on it.
    if (p.rest.len == 0) return true;
    return star(p.rest, if (u.rest.len == 0) "/" else u.rest);
}

fn star(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var back: ?struct { p: usize, t: usize } = null;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            back = .{ .p = p, .t = t };
            p += 1;
        } else if (p < pattern.len and pattern[p] == text[t]) {
            p += 1;
            t += 1;
        } else if (back) |*b| {
            b.t += 1;
            t = b.t;
            p = b.p + 1;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "hooks http: allowed URLs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const u8, bool };
    for ([_]Case{
        .{ "https://hooks.example.com/post", "https://hooks.example.com", true },
        .{ "https://hooks.example.com/post", "https://hooks.example.com/", false },
        .{ "https://hooks.example.com/post", "https://*.example.com/*", true },
        .{ "https://evil.com/.example.com/x", "https://*.example.com/*", false },
        .{ "https://hooks.example.com@evil.com/", "https://hooks.example.com", false },
        .{ "https://HOOKS.example.com:443/a", "https://hooks.example.com/a", true },
        .{ "http://localhost:8080/a", "http://localhost:*/a", true },
        .{ "http://localhost:8080/a", "http://localhost/a", false },
        .{ "http://hooks.example.com/post", "https://hooks.example.com", false },
        .{ "https://x.com/a?b=c#d", "https://x.com/a?b=*", true },
        .{ "https://x.com/", "*", true },
        .{ "https://x.com/hooks/../admin", "https://x.com/hooks/*", false },
        .{ "https://x.com/hooks/%2E%2e/admin", "https://x.com/hooks/*", false },
        .{ "https://x.com/hooks\\..\\admin", "https://x.com/hooks/*", false },
        .{ "https://x.com/hooks/a/..", "https://x.com/hooks/*", true },
        .{ "https://x.com/../hooks/./a?b=/../c", "https://x.com/hooks/a?b=/../c", true },
        .{ "https://x.com/hooks/...", "https://x.com/hooks/*", true },
    }) |x| testing.expectEqual(x[2], try urlMatches(a, x[0], x[1])) catch |err| {
        std.debug.print("{s} {s}\n", .{ x[0], x[1] });
        return err;
    };
    try testing.expect(try problem(a, "https://x.com", null) == null);
    for ([_][]const u8{ "file:///etc/passwd", "nope", "http://" }) |u| try testing.expect(try problem(a, u, null) != null);
    try testing.expect(try problem(a, "https://x.com", &.{}) != null);
}

test "hooks http: headers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("KEY", "k");
    try env.put("OTHER", "o");
    try testing.expectEqualStrings("k k o $low ${low} $", try expand(a, &env, "$KEY ${KEY} $OTHER $low ${low} $", null));
    try testing.expectEqualStrings("k ", try expand(a, &env, "$KEY $OTHER", &.{"KEY"}));
}

test "hooks http: requests and answers" {
    var t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var client: fetch.HttpClient = undefined;
    client.init(testing.allocator, threaded.io(), t.env);
    defer client.deinit();
    var server: fetch.TestServer = try .init(threaded.io(), &.{
        "HTTP/1.1 200 OK\r\ncontent-length: 19\r\n\r\n{\"decision\":\"deny\"}",
        "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nplain",
        "HTTP/1.1 302 Found\r\nlocation: http://evil/\r\ncontent-length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\n{bad",
    });
    defer server.deinit();
    try server.start();
    const Probe = struct {
        done: bool = false,
        decision: @FieldType(c.HookOutcome, "decision") = .none,
        failed: bool = false,
        fn on(ctx: *anyopaque, _: *c.Runtime, e: *const types.Ended) void {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            p.* = .{ .done = true, .failed = e.effect == null, .decision = if (e.effect) |x| x.outcome.decision else .none };
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cancel: c.Cancel = .{};
    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/", .{server.port()});
    for ([_]Probe{ .{ .decision = .deny }, .{}, .{ .failed = true }, .{ .decision = .deny } }) |want| {
        var p: Probe = .{};
        try start(t.rt, .{ .client = &client, .http = .{ .url = url }, .event = .PreToolUse, .input = try json.object(arena.allocator(), .{ .tool_name = "Bash" }), .timeout_ms = 5000, .cancel = &cancel, .env = t.env }, .{ .ctx = &p, .func = Probe.on });
        t.rt.pumpUntil(&p.done);
        try testing.expectEqual(want.decision, p.decision);
        try testing.expectEqual(want.failed, p.failed);
    }
    try testing.expect(std.mem.find(u8, server.seen.items, "{\"event\":\"PreToolUse\",\"tool_name\":\"Bash\"}") != null);
}

test "hooks http: unusable proxy blocks request and NO_PROXY allows bypass" {
    var t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var server: fetch.TestServer = try .init(threaded.io(), &.{"HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}"});
    defer server.deinit();
    try server.start();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/hook", .{server.port()});

    const Probe = struct {
        done: bool = false,
        failure: []const u8 = "",
        arena: Allocator,
        fn on(ctx: *anyopaque, _: *c.Runtime, e: *const types.Ended) void {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            p.done = true;
            p.failure = p.arena.dupe(u8, e.failure) catch "";
        }
    };

    try t.env.put("HTTP_PROXY", "socks5://alice:s3cr3t@127.0.0.1:1080");
    var client: fetch.HttpClient = undefined;
    client.init(testing.allocator, threaded.io(), t.env);
    defer client.deinit();

    const cancel: c.Cancel = .{};
    var p: Probe = .{ .arena = a };
    try start(t.rt, .{ .client = &client, .http = .{ .url = url }, .event = .PreToolUse, .input = try json.object(a, .{ .tool_name = "Bash" }), .timeout_ms = 5000, .cancel = &cancel, .env = t.env }, .{ .ctx = &p, .func = Probe.on });
    t.rt.pumpUntil(&p.done);
    try testing.expect(std.mem.find(u8, p.failure, "HTTP_PROXY") != null);
    try testing.expect(std.mem.find(u8, p.failure, "http://") != null);
    try testing.expect(std.mem.find(u8, p.failure, "https://") != null);
    try testing.expect(std.mem.find(u8, p.failure, "alice") == null);
    try testing.expect(std.mem.find(u8, p.failure, "s3cr3t") == null);
    try testing.expectEqual(@as(usize, 0), server.n);

    try t.env.put("NO_PROXY", "127.0.0.1");
    var bypassed: fetch.HttpClient = undefined;
    bypassed.init(testing.allocator, threaded.io(), t.env);
    defer bypassed.deinit();
    var p2: Probe = .{ .arena = a };
    try start(t.rt, .{ .client = &bypassed, .http = .{ .url = url }, .event = .PreToolUse, .input = try json.object(a, .{ .tool_name = "Bash" }), .timeout_ms = 5000, .cancel = &cancel, .env = t.env }, .{ .ctx = &p2, .func = Probe.on });
    t.rt.pumpUntil(&p2.done);
    try testing.expectEqualStrings("", p2.failure);
    try testing.expectEqual(@as(usize, 1), server.n);
}
