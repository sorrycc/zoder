//! `zoder mcp login | logout | status`: signing in to MCP servers from
//! a terminal. Uses the same flow as a session. Starts no program and talks
//! to no server but the one that is named.

const std = @import("std");
const builtin = @import("builtin");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const args_mod = @import("args.zig");
const exit_code = @import("exit_code.zig");
const signals = @import("signals.zig");
const auth = @import("../mcp/auth.zig");
const url_mod = @import("../mcp/url.zig");
const net = @import("../mcp/oauth/net.zig");
const Manager = @import("../mcp/Manager.zig");
const Server = @import("../mcp/config.zig").Server;
const SignIn = @import("../mcp/oauth/Flow.zig").SignIn;
const Store = @import("../mcp/oauth/Store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Runtime = c.Runtime;

pub const usage =
    \\Usage: zoder mcp login <name> [--no-browser] [--scope <scope>]...
    \\       zoder mcp logout <name> [--all]
    \\       zoder mcp status [--json]
    \\
    \\Servers come from the same places as in a session: settings files, .mcp.json,
    \\--settings and --mcp-config.
    \\
;

pub const Options = struct {
    action: args_mod.McpAction,
    no_browser: bool = false,
    /// Separated by spaces.
    scope: []const u8 = "",
    all: bool = false,
    json: bool = false,
    /// For the general parser; the name of the server is its prompt.
    rest: []const []const u8 = &.{},
};

/// Takes out what only these commands know. Text: what is wrong.
pub fn parse(a: Allocator, cmd: args_mod.McpCommand) Allocator.Error!union(enum) { ok: Options, fail: []const u8 } {
    var o: Options = .{ .action = cmd.action };
    var rest: std.ArrayList([]const u8) = .empty;
    var scopes: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < cmd.argv.len) : (i += 1) {
        const x = cmd.argv[i];
        const known: ?struct { *bool, args_mod.McpAction } = if (std.mem.eql(u8, x, "--no-browser")) .{ &o.no_browser, .login } else if (std.mem.eql(u8, x, "--all")) .{ &o.all, .logout } else if (std.mem.eql(u8, x, "--json")) .{ &o.json, .status } else null;
        if (known) |k| {
            if (k[1] != cmd.action) return .{ .fail = try std.fmt.allocPrint(a, "error: unknown option '{s}'", .{x}) };
            k[0].* = true;
        } else if (cmd.action == .login and std.mem.startsWith(u8, x, "--scope=")) {
            try scopes.append(a, x["--scope=".len..]);
        } else if (cmd.action == .login and std.mem.eql(u8, x, "--scope")) {
            i += 1;
            if (i == cmd.argv.len) return .{ .fail = "error: option '--scope <scope>' argument missing" };
            try scopes.append(a, cmd.argv[i]);
        } else try rest.append(a, x);
    }
    o.scope = try std.mem.join(a, " ", scopes.items);
    o.rest = rest.items;
    return .{ .ok = o };
}

pub const Context = struct {
    rt: *Runtime,
    a: Allocator,
    env: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    o: Options,
    name: ?[]const u8,
    servers: []const Server,
    manager: *Manager,
    sign_in: *SignIn,

    fn say(x: *Context, comptime fmt: []const u8, args: anytype) void {
        x.stderr.print(fmt ++ "\n", args) catch {};
        x.stderr.flush() catch {};
    }

    fn nobody(x: *Context, name: []const u8) void {
        x.say("Error: cannot authorize \"{s}\" without a browser or a terminal; run this command on a machine with one", .{name});
    }

    fn find(x: *Context, name: []const u8) ?*const Server {
        for (x.servers) |*s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }
};

/// Returns the exit code.
pub fn run(x: *Context) Allocator.Error!u8 {
    if (x.o.action == .status) return status(x);
    const name = x.name orelse {
        x.say("Error: the name of an MCP server is missing.\n{s}", .{std.mem.trimEnd(u8, usage, "\n")});
        return exit_code.failure;
    };
    return if (x.o.action == .login) login(x, name) else logout(x, name);
}

// ---- logout and status ------------------------------------------------------

fn logout(x: *Context, name: []const u8) Allocator.Error!u8 {
    const store = &x.sign_in.store;
    const own = if (x.find(name)) |s| (if (s.isRemote()) s else null) else null;
    if (store.encrypted) {
        x.say("Error: cannot sign out of \"{s}\": {s}.", .{ name, Store.encrypted_message });
        return exit_code.failure;
    }
    var saved: []const Store.Identity = if (own != null and !x.o.all) &.{} else try store.list(x.a, name);
    // Also when nothing is listed: that can mean that the file is not readable.
    if (saved.len == 0) if (own) |srv| {
        saved = try x.a.dupe(Store.Identity, &.{try Store.identity(x.a, srv)});
    };
    var removed: usize = 0;
    const never: c.Cancel = .{};
    for (saved) |*k| {
        const l = try store.lock(x.a, k, Store.lock_wait_ms, &never) orelse {
            x.say("Error: the credentials of \"{s}\" are in use by another process.", .{name});
            return exit_code.failure;
        };
        defer l.release();
        switch (try store.remove(x.a, k, null)) {
            .ok => removed += 1,
            .none => {},
            .changed, .failed => {
                const why = switch (try store.load(x.a, k)) {
                    .refused => |why| why,
                    else => try std.fmt.allocPrint(x.a, "{s} cannot be changed", .{store.file}),
                };
                x.say("Error: cannot sign out of \"{s}\": {s}.", .{ name, why });
                return exit_code.failure;
            },
        }
    }
    if (removed > 0) {
        x.say("Signed out of \"{s}\".", .{name});
    } else if (own == null and x.find(name) == null) {
        x.say("Error: {s}, and there are no credentials for it.", .{try auth.unknownServer(x.a, name)});
        return exit_code.failure;
    } else x.say("There are no credentials for \"{s}\".", .{name});
    return exit_code.success;
}

fn status(x: *Context) Allocator.Error!u8 {
    const now = Io.Clock.real.now(x.rt.io).toMilliseconds();
    if (x.sign_in.store.encrypted) x.say("Warning: {s}.", .{Store.encrypted_message});
    var list = json.emptyArray(x.a);
    var out: std.ArrayList(u8) = .empty;
    for (x.servers) |*s| {
        if (!s.isRemote()) continue;
        const parts = try url_mod.parse(x.a, s.url);
        const origin = if (parts) |p| try p.origin(x.a) else "(not valid)";
        var state: []const u8 = "not signed in";
        var saved: ?Store.Credential = null;
        if (s.header("authorization") != null) {
            state = "uses a header from the configuration";
        } else switch (try x.sign_in.store.load(x.a, &try Store.identity(x.a, s))) {
            .none => {},
            .refused => |why| x.say("Warning: {s}", .{why}),
            .ok => |v| if (v.access_token.len > 0) {
                saved = v;
                state = if (!v.expired(now)) "signed in" else if (v.refreshable()) "signed in, the token will be refreshed" else "the token has expired";
            },
        }
        try out.print(x.a, "{s} ({s}): {s}\n", .{ s.name, origin, state });
        if (saved) |v| if (v.pending_scope.len > 0) try out.print(x.a, "  needs more permissions; run: zoder mcp login {s}\n", .{s.name});
        try json.push(&list, try json.object(x.a, .{
            .name = s.name,
            .origin = origin,
            .scope = @as([]const u8, @tagName(s.scope)),
            .static_header = s.header("authorization") != null,
            .signed_in = saved != null,
            .expires_at = @as(?i64, if (saved) |v| (if (v.expires_at > 0) v.expires_at else null) else null),
            .refreshable = if (saved) |v| v.refreshable() else false,
            .granted_scope = @as(?[]const u8, if (saved) |v| v.scope else null),
            .pending_scope = @as(?[]const u8, if (saved) |v| (if (v.pending_scope.len > 0) v.pending_scope else null) else null),
        }));
    }
    if (x.o.json) x.stdout.print("{s}\n", .{try json.stringifyOpts(x.a, list, .{ .sort_keys = false })}) catch {} else x.stdout.writeAll(if (out.items.len > 0) out.items else "No remote MCP servers are configured.\n") catch {};
    return exit_code.success;
}

// ---- login ------------------------------------------------------------------

const Login = struct {
    x: *Context,
    name: []const u8,
    tty: bool,
    browser: bool,
    /// Ends what the commands of the host would end.
    cancel: c.Cancel,
    /// Set by the last word on the matter.
    done: bool = false,
    code: u8 = exit_code.failure,
    /// The person gets an address.
    open: bool = false,
    line: ?[]const u8 = null,
    /// Why there is no flow at all.
    refused: ?[]const u8 = null,

    fn started(ctx: *anyopaque, _: *Runtime, r: auth.AuthStarted) void {
        const l: *Login = @ptrCast(@alignCast(ctx));
        switch (r) {
            // `finished` follows at once, unless there was no flow.
            .silent => {},
            .failed => |why| l.refused = l.x.a.dupe(u8, why) catch "Out of memory",
            .needs_user => |y| {
                if (l.tty or l.browser) return l.show(y) catch l.cancel.set();
                // There was a token, but it is of no use any more.
                l.done = true;
                l.x.nobody(l.name);
            },
        }
    }

    fn show(l: *Login, y: auth.AuthStart) Allocator.Error!void {
        const x = l.x;
        l.open = true;
        x.say("Open this URL to authorize \"{s}\":\n\n  {s}\n", .{ l.name, y.auth_url });
        if (l.browser and !openBrowser(x, y.auth_url)) x.say("The browser cannot be opened.", .{});
        if (!l.tty) return;
        x.say("If the browser runs on another machine, paste the address it ends up at here.", .{});
        x.rt.spawnThread(.{ .ctx = l, .func = typed }, readLine, l) catch {};
    }

    fn finished(ctx: *anyopaque, _: *Runtime, r: auth.AuthDone) void {
        const l: *Login = @ptrCast(@alignCast(ctx));
        const x = l.x;
        if (l.done) return;
        l.done = true;
        if (r == .failed) return x.say("Error: {s}", .{r.failed});
        if (!l.saved()) return x.say("Error: signed in to \"{s}\", but the credentials could not be saved, so they are lost.", .{l.name});
        const e = x.manager.find(l.name).?;
        if (e.client.status != .connected) {
            return x.say("Signed in to \"{s}\", but the server cannot be used: {s}", .{ l.name, if (e.client.problem.len > 0) e.client.problem else "it did not connect" });
        }
        const n = e.client.tools.len;
        x.say("{s} \"{s}\"; {d} tool{s} available.", .{ if (l.open) "Signed in to" else "Already signed in to", l.name, n, if (n == 1) " is" else "s are" });
        l.code = exit_code.success;
    }

    /// Whether a session will find the token.
    fn saved(l: *Login) bool {
        const x = l.x;
        const id = Store.identity(x.a, x.find(l.name).?) catch return false;
        const got = x.sign_in.store.load(x.a, &id) catch return false;
        return got == .ok and got.ok.access_token.len > 0;
    }

    // ---- an address from the terminal ---------------------------------------

    fn readLine(a: Allocator, l: *Login) Runtime.Result {
        var line: std.ArrayList(u8) = .empty;
        while (!l.cancel.requested()) {
            var fds = [_]std.c.pollfd{.{ .fd = 0, .events = std.c.POLL.IN, .revents = 0 }};
            if (std.c.poll(&fds, 1, 100) <= 0) continue;
            var buf: [1024]u8 = undefined;
            const n = std.c.read(0, &buf, buf.len);
            if (n <= 0) return .{ .ok = false };
            line.appendSlice(a, buf[0..@intCast(n)]) catch return .{ .ok = false };
            if (line.items.len > 64 << 10) return .{ .ok = false };
            const end = std.mem.findScalar(u8, line.items, '\n') orelse continue;
            l.line = l.x.a.dupe(u8, util.trimSpace(line.items[0..end])) catch null;
            return .{};
        }
        return .{ .ok = false };
    }

    fn typed(ctx: ?*anyopaque, rt: *Runtime, r: Runtime.Result) void {
        const l: *Login = @ptrCast(@alignCast(ctx.?));
        if (!r.ok or l.done) return;
        const text = l.line orelse "";
        if (text.len > 0) {
            const m = l.x.sign_in.vtable();
            return m.vtable.authComplete(m.ptr, l.name, .{ .callback_url = text }, &l.cancel, .{ .ctx = l, .func = pasted });
        }
        rt.spawnThread(.{ .ctx = l, .func = typed }, readLine, l) catch {};
    }

    fn pasted(ctx: *anyopaque, rt: *Runtime, r: auth.AuthDone) void {
        const l: *Login = @ptrCast(@alignCast(ctx));
        // A mistake can be corrected as long as the flow goes on.
        if (r == .ok or l.done) return;
        l.x.say("{s}. Try again:", .{r.failed});
        rt.spawnThread(.{ .ctx = l, .func = typed }, readLine, l) catch {};
    }
};

fn login(x: *Context, name: []const u8) Allocator.Error!u8 {
    const s = x.find(name) orelse {
        x.say("Error: {s}", .{try auth.unknownServer(x.a, name)});
        return exit_code.failure;
    };
    const tty = Io.File.stdin().isTty(x.rt.io) catch false;
    const browser = !x.o.no_browser and hasBrowser(x.env);
    if (!tty and !browser and s.isRemote() and s.header("authorization") == null) {
        const known = try x.sign_in.store.load(x.a, &try Store.identity(x.a, s));
        if (known != .ok or x.o.scope.len > 0) {
            x.nobody(name);
            return exit_code.failure;
        }
    }
    try x.manager.configure(&.{s.*});
    var l: Login = .{ .x = x, .name = name, .tty = tty, .browser = browser, .cancel = .{ .parent = &x.rt.root_cancel } };
    signals.install(x.rt);
    defer signals.remove();
    x.sign_in.start(name, .{ .scope = x.o.scope, .finished = .{ .ctx = &l, .func = Login.finished } }, &l.cancel, .{ .ctx = &l, .func = Login.started });
    while (!l.done and l.refused == null) x.rt.pumpOnce();
    if (!l.done) x.say("Error: {s}", .{l.refused.?});
    if (signals.received()) |code| l.code = code;
    // Threads that wait for the terminal look at this.
    l.cancel.set();
    x.sign_in.close();
    x.manager.close();
    x.rt.root_cancel.set();
    while (x.rt.busy()) x.rt.pumpOnce();
    return l.code;
}

fn hasBrowser(env: *const std.process.Environ.Map) bool {
    if (util.getenv(env, "NO_BROWSER").len > 0 or util.getenv(env, "SSH_CONNECTION").len > 0) return false;
    if (util.getenv(env, "BROWSER").len > 0 or builtin.os.tag.isDarwin()) return true;
    return util.getenv(env, "DISPLAY").len > 0 or util.getenv(env, "WAYLAND_DISPLAY").len > 0;
}

/// `BROWSER` names a program to use instead of the one of the system.
fn openBrowser(x: *Context, url: []const u8) bool {
    const p = (url_mod.parse(x.a, url) catch return false) orelse return false;
    if (!p.secure() and !net.isLocalName(p.hostName())) return false;
    const own = util.getenv(x.env, "BROWSER");
    const program = if (own.len > 0) own else if (builtin.os.tag.isDarwin()) "open" else "xdg-open";
    // Nothing waits for it: the process ends soon after the browser came back.
    _ = std.process.spawn(x.rt.io, .{ .argv = &.{ program, url }, .environ_map = x.env, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return false;
    return true;
}

test "args: mcp commands" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = (try parse(a, .{ .action = .login, .argv = &.{ "--scope", "a", "x", "--mcp-config", "f", "--no-browser", "--scope=b c" } })).ok;
    try std.testing.expectEqualStrings("a b c", o.scope);
    try std.testing.expect(o.no_browser);
    try std.testing.expectEqual(3, o.rest.len);
    try std.testing.expect((try parse(a, .{ .action = .logout, .argv = &.{ "x", "--all" } })).ok.all);
    try std.testing.expect((try parse(a, .{ .action = .status, .argv = &.{"--json"} })).ok.json);
    try std.testing.expectEqualStrings("error: unknown option '--all'", (try parse(a, .{ .action = .login, .argv = &.{"--all"} })).fail);
    try std.testing.expect(try parse(a, .{ .action = .login, .argv = &.{"--scope"} }) == .fail);
}
