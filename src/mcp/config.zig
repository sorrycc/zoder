//! Which MCP servers a session has. Collects them from the settings,
//! `.mcp.json`, the environment and the arguments; later sources replace
//! earlier ones server by server. Follows QC `cli/config/config.ts`,
//! `projectMcpServers.ts` and `core/mcp/mcpServerPolicy.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const jsonc = @import("../base/jsonc.zig");
const util = @import("../base/util.zig");
const names = @import("names.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const max_file_bytes = 4 << 20;
const max_servers = 500;
/// `Server.source` of those on the command line.
pub const argument_source = "--mcp-config";

pub const Kind = enum { stdio, http, sse, sdk };
pub const Scope = enum { user, project, local, flag, dynamic };

pub const Server = struct {
    name: []const u8,
    scope: Scope,
    /// Where it was found, for people.
    source: []const u8,
    kind: Kind = .stdio,
    /// Only `url` was given, so an older server may be behind it.
    guessed: bool = false,

    command: []const u8 = "",
    args: []const []const u8 = &.{},
    /// Added to the filtered environment.
    env: []const [2][]const u8 = &.{},
    cwd: ?[]const u8 = null,

    url: []const u8 = "",
    headers: []const [2][]const u8 = &.{},

    timeout_ms: ?u64 = null,
    include: ?[]const []const u8 = null,
    exclude: []const []const u8 = &.{},
    disabled: bool = false,
    always_load: bool = false,
    deferred: ?bool = null,
    /// `toolOverrides`: by original tool name.
    overrides: json.Value = .null,
    protocol_version: []const u8 = "",
    /// The `oauth` object, expanded.
    oauth: json.Value = .null,
    always_allow: []const []const u8 = &.{},
    /// As written, before variables were filled in; safe to show to hooks.
    raw: json.Value = .null,
    /// Why it cannot be used at all.
    problem: ?[]const u8 = null,

    pub fn isRemote(s: *const Server) bool {
        return s.kind == .http or s.kind == .sse;
    }

    /// The value of a header, whatever its case.
    pub fn header(s: *const Server, name: []const u8) ?[]const u8 {
        for (s.headers) |h| if (std.ascii.eqlIgnoreCase(h[0], name)) return h[1];
        return null;
    }

    /// Whether the server offers `tool` to the model.
    pub fn offers(s: *const Server, tool: []const u8) bool {
        for (s.exclude) |x| if (std.mem.eql(u8, x, tool)) return false;
        for (s.include orelse return true) |x| {
            // `name(...)` counts too.
            const end = std.mem.findScalar(u8, x, '(') orelse x.len;
            if (std.mem.eql(u8, x[0..end], tool)) return true;
        }
        return false;
    }

    /// Whether the model learns about `tool` only when it looks for it.
    pub fn isDeferred(s: *const Server, tool: []const u8, lazy: bool) bool {
        const own = json.get(s.overrides, tool) orelse .null;
        if (json.get(own, "alwaysLoad")) |v| if (v == .bool) return !v.bool and (lazy or json.boolean(own, "deferred") or (s.deferred orelse false));
        if (json.get(own, "deferred")) |v| if (v == .bool and v.bool) return true;
        if (s.always_load) return false;
        return lazy or (s.deferred orelse false);
    }

    pub fn clone(s: *const Server, a: Allocator) Allocator.Error!Server {
        var x = s.*;
        x.name = try a.dupe(u8, s.name);
        x.source = try a.dupe(u8, s.source);
        x.command = try a.dupe(u8, s.command);
        x.args = try dupeList(a, s.args);
        x.env = try dupePairs(a, s.env);
        x.cwd = if (s.cwd) |y| try a.dupe(u8, y) else null;
        x.url = try a.dupe(u8, s.url);
        x.headers = try dupePairs(a, s.headers);
        x.include = if (s.include) |y| try dupeList(a, y) else null;
        x.exclude = try dupeList(a, s.exclude);
        x.overrides = try json.clone(a, s.overrides);
        x.protocol_version = try a.dupe(u8, s.protocol_version);
        x.oauth = try json.clone(a, s.oauth);
        x.always_allow = try dupeList(a, s.always_allow);
        x.raw = try json.clone(a, s.raw);
        x.problem = if (s.problem) |y| try a.dupe(u8, y) else null;
        return x;
    }

    /// Equal for servers that can share a connection.
    pub fn identity(s: *const Server, a: Allocator) Allocator.Error![]const u8 {
        const v = try json.object(a, .{
            .name = try names.segment(a, s.name),
            .kind = @as([]const u8, @tagName(s.kind)),
            .guessed = s.guessed,
            .command = s.command,
            .args = s.args,
            .env = try pairs(a, s.env),
            .cwd = s.cwd,
            .url = s.url,
            .headers = try pairs(a, s.headers),
            .timeout = s.timeout_ms,
            .include = s.include,
            .exclude = s.exclude,
            .overrides = s.overrides,
            .disabled = s.disabled,
            .always_load = s.always_load,
            .deferred = s.deferred,
            .protocol = s.protocol_version,
            .oauth = s.oauth,
        });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(try json.stringify(a, v), &digest, .{});
        return std.fmt.allocPrint(a, "{x}", .{&digest});
    }
};

fn dupeList(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*x, s| x.* = try a.dupe(u8, s);
    return out;
}

fn dupePairs(a: Allocator, list: []const [2][]const u8) Allocator.Error![]const [2][]const u8 {
    const out = try a.alloc([2][]const u8, list.len);
    for (out, list) |*x, s| x.* = .{ try a.dupe(u8, s[0]), try a.dupe(u8, s[1]) };
    return out;
}

fn pairs(a: Allocator, list: []const [2][]const u8) Allocator.Error!json.Value {
    var out = json.emptyObject();
    for (list) |x| try json.put(a, &out, x[0], .{ .string = x[1] });
    return out;
}

// ---- one server -------------------------------------------------------------

/// Reads one entry of `mcpServers`. Strings may point into `v`. An entry that
/// makes no sense gives a problem text instead.
pub fn parse(a: Allocator, name: []const u8, v: json.Value, env: *const Environ.Map, scope: Scope, source: []const u8, warnings: *std.ArrayList([]const u8)) Allocator.Error!union(enum) { ok: Server, bad: []const u8 } {
    if (v != .object) return .{ .bad = "config must be an object." };
    if (name.len == 0) return .{ .bad = "config_key must be a non-empty string." };
    for ([_][]const u8{ "command", "url", "httpUrl", "type", "cwd", "description", "protocolVersion" }) |key| {
        if (json.get(v, key)) |x| if (x != .string) return .{ .bad = try std.fmt.allocPrint(a, "{s}: Invalid input: expected string, received {s}", .{ key, @tagName(x) }) };
    }
    var s: Server = .{ .name = name, .scope = scope, .source = source, .raw = v };
    var kind = json.str(v, "type");
    if (std.mem.eql(u8, kind, "streamable-http")) kind = "http";
    if (std.mem.eql(u8, kind, "stdio")) kind = "";
    const http_url = json.str(v, "httpUrl");
    const url = json.str(v, "url");
    const command = json.str(v, "command");
    if (std.mem.eql(u8, kind, "sdk")) {
        s.kind = .sdk;
    } else if (kind.len > 0 and (std.mem.eql(u8, kind, "http") or std.mem.eql(u8, kind, "sse")) or http_url.len > 0 or url.len > 0) {
        s.kind = if (std.mem.eql(u8, kind, "sse")) .sse else .http;
        s.guessed = kind.len == 0 and http_url.len == 0;
        s.url = try expand(a, env, if (http_url.len > 0) http_url else url);
        if (s.url.len == 0) return .{ .bad = "config needs a command (stdio) or a url." };
    } else if (std.mem.eql(u8, kind, "ws")) {
        s.problem = "WebSocket servers are not supported by headless qodercli";
    } else if (command.len > 0) {
        s.command = try expand(a, env, command);
        s.args = try strings(a, v, "args");
        if (std.mem.eql(u8, s.command, "xcrun")) for (s.args) |x| if (std.mem.eql(u8, x, "mcpbridge")) {
            s.problem = "The Xcode bridge is not supported by headless qodercli";
        };
    } else if (json.get(v, "tcp") != null) {
        s.problem = "WebSocket servers are not supported by headless qodercli";
    } else return .{ .bad = "config needs a command (stdio) or a url." };
    if (std.mem.eql(u8, kind, "ws")) s.problem = "WebSocket servers are not supported by headless qodercli";
    if (json.get(v, "headersHelper") != null) s.problem = "`headersHelper` is not supported by headless qodercli";
    if (json.get(v, "tcp") != null) s.problem = "`tcp` is not supported by headless qodercli";

    if (s.kind == .stdio) s.env = try expandedPairs(a, env, json.get(v, "env") orelse .null);
    if (s.isRemote()) s.headers = try expandedPairs(a, env, json.get(v, "headers") orelse .null);
    const cwd = json.str(v, "cwd");
    if (cwd.len > 0) s.cwd = cwd;
    const timeout = json.float(v, "timeout");
    if (timeout >= 1000 and timeout < 1e15) s.timeout_ms = @intFromFloat(timeout);
    if (json.get(v, "includeTools")) |x| if (x == .array) {
        s.include = try strings(a, v, "includeTools");
    };
    s.exclude = try strings(a, v, "excludeTools");
    s.disabled = json.boolean(v, "disabled");
    s.always_load = json.boolean(v, "alwaysLoad");
    if (json.get(v, "deferred")) |x| if (x == .bool) {
        s.deferred = x.bool;
    };
    s.overrides = json.get(v, "toolOverrides") orelse .null;
    s.protocol_version = util.trimSpace(json.str(v, "protocolVersion"));
    s.always_allow = try strings(a, v, "alwaysAllow");
    s.oauth = try expandAll(a, env, json.get(v, "oauth") orelse .null);

    if (json.get(v, "authProviderType") != null) try warnings.append(a, try std.fmt.allocPrint(a, "MCP server \"{s}\": `authProviderType` is not supported and was ignored.", .{name}));
    if (s.overrides == .object) for (s.overrides.object.values()) |x| if (json.get(x, "exposedName") != null) {
        try warnings.append(a, try std.fmt.allocPrint(a, "MCP server \"{s}\": `exposedName` is not supported and was ignored.", .{name}));
        break;
    };
    return .{ .ok = s };
}

fn strings(a: Allocator, v: json.Value, key: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (json.arr(v, key)) |x| if (x == .string) try out.append(a, x.string);
    return out.items;
}

fn expandedPairs(a: Allocator, env: *const Environ.Map, v: json.Value) Allocator.Error![]const [2][]const u8 {
    if (v != .object) return &.{};
    var out: std.ArrayList([2][]const u8) = .empty;
    for (v.object.keys(), v.object.values()) |k, x| switch (x) {
        .string => |s| try out.append(a, .{ k, try expand(a, env, s) }),
        .integer, .float, .bool, .number_string => try out.append(a, .{ k, try json.stringify(a, x) }),
        else => {},
    };
    return out.items;
}

fn expandAll(a: Allocator, env: *const Environ.Map, v: json.Value) Allocator.Error!json.Value {
    switch (v) {
        .string => |s| return .{ .string = try expand(a, env, s) },
        .object => |o| {
            var out = json.emptyObject();
            for (o.keys(), o.values()) |k, x| try json.put(a, &out, k, try expandAll(a, env, x));
            return out;
        },
        .array => |list| {
            var out = json.emptyArray(a);
            for (list.items) |x| try json.push(&out, try expandAll(a, env, x));
            return out;
        },
        else => return v,
    }
}

/// Fills in `${NAME}` and `${NAME:-default}`. What is not set stays as it is.
pub fn expand(a: Allocator, env: *const Environ.Map, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.find(u8, text, "${") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], "${")) if (std.mem.findScalarPos(u8, text, i + 2, '}')) |end| if (end > i + 2) {
            const inner = text[i + 2 .. end];
            const sep = std.mem.find(u8, inner, ":-");
            const known = env.get(inner[0 .. sep orelse inner.len]);
            try out.appendSlice(a, known orelse if (sep) |at| inner[at + 2 ..] else text[i .. end + 1]);
            i = end + 1;
            continue;
        };
        try out.append(a, text[i]);
        i += 1;
    }
    return out.items;
}

// ---- all servers ------------------------------------------------------------

pub const Sources = struct {
    /// `mcpServers` of the settings files, null when a source is left out.
    user: json.Value = .null,
    project: json.Value = .null,
    local: json.Value = .null,
    flag: json.Value = .null,
    /// The same before the settings filled in variables, for `Server.raw`.
    written: struct { user: json.Value = .null, project: json.Value = .null, local: json.Value = .null, flag: json.Value = .null } = .{},
    /// Absolute path of `.mcp.json`; null when project settings are left out.
    project_file: ?[]const u8 = null,
    /// `QODER_MCP_CONFIG` and `--mcp-config`: JSON or files.
    environment: []const u8 = "",
    arguments: []const []const u8 = &.{},
    cwd: []const u8,
    /// Only the environment and the arguments count.
    strict: bool = false,
    env: *const Environ.Map,
    /// For the files of a project: without the keys of providers.
    project_env: *const Environ.Map,
};

pub const Selection = struct {
    /// `--allowed-mcp-server-names`; replaces both lists of the settings.
    only: ?[]const []const u8 = null,
    allowed: ?[]const []const u8 = null,
    excluded: []const []const u8 = &.{},
    /// Servers of a project that the user turned down.
    rejected: []const []const u8 = &.{},

    /// Why the server must not run, or null.
    pub fn refusal(x: Selection, a: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        const allowed = if (x.only) |l| l else x.allowed orelse &.{};
        if (allowed.len > 0 and !holds(allowed, name))
            return try std.fmt.allocPrint(a, "Server '{s}' is not in mcp.allowed list. Add it to settings.json mcp.allowed array to enable.", .{name});
        if (x.only == null and holds(x.excluded, name))
            return try std.fmt.allocPrint(a, "Server '{s}' is blocked by mcp.excluded. Remove it from settings.json mcp.excluded array to enable.", .{name});
        return null;
    }

    fn holds(list: []const []const u8, name: []const u8) bool {
        for (list) |x| if (std.ascii.eqlIgnoreCase(util.trimSpace(x), util.trimSpace(name))) return true;
        return false;
    }
};

pub const Collected = union(enum) {
    ok: struct { servers: []const Server, warnings: []const []const u8 },
    /// For stderr; the program must not start.
    fail: []const u8,
};

pub fn collect(a: Allocator, io: std.Io, s: Sources) Allocator.Error!Collected {
    var out: std.ArrayList(Server) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
    if (!s.strict) {
        try add(a, &out, s.user, s.written.user, s.env, .user, "user settings", &warnings);
        try add(a, &out, s.project, s.written.project, s.project_env, .project, "project settings", &warnings);
        if (s.project_file) |file| if (util.readFile(a, io, file, max_file_bytes)) |text| {
            const v = json.parseOrNull(a, try jsonc.strip(a, text)) orelse .null;
            if (v != .object) try warnings.append(a, try std.fmt.allocPrint(a, "Ignoring {s}: it is not a JSON object.", .{file}));
            try add(a, &out, json.get(v, "mcpServers") orelse .null, .null, s.project_env, .project, ".mcp.json", &warnings);
        };
        try add(a, &out, s.local, s.written.local, s.project_env, .local, "local settings", &warnings);
        try add(a, &out, s.flag, s.written.flag, s.env, .flag, "--settings", &warnings);
    }
    if (util.trimSpace(s.environment).len > 0) switch (try entry(a, io, s.cwd, s.environment, "QODER_MCP_CONFIG")) {
        .ok => |v| try add(a, &out, v, .null, s.env, .flag, "QODER_MCP_CONFIG", &warnings),
        .fail => |text| return .{ .fail = text },
    };
    for (s.arguments) |x| switch (try entry(a, io, s.cwd, x, argument_source)) {
        .ok => |v| try add(a, &out, v, .null, s.env, .flag, argument_source, &warnings),
        .fail => |text| return .{ .fail = text },
    };
    return .{ .ok = .{ .servers = out.items, .warnings = warnings.items } };
}

/// A bad entry does not hide a good one with the same name from below.
/// `written` is `v` as it is in the file, when that is something else.
fn add(a: Allocator, out: *std.ArrayList(Server), v: json.Value, written: json.Value, env: *const Environ.Map, scope: Scope, source: []const u8, warnings: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (v != .object) return;
    for (v.object.keys(), v.object.values()) |name, config| switch (try parse(a, name, config, env, scope, source, warnings)) {
        .bad => |why| try warnings.append(a, try std.fmt.allocPrint(a, "Skipped invalid MCP server \"{s}\" from {s}: {s}", .{ util.cutUtf8(name, 128), source, why })),
        .ok => |parsed| {
            var x = parsed;
            if (json.get(written, name)) |raw| x.raw = raw;
            for (out.items) |*old| if (std.mem.eql(u8, old.name, name)) {
                old.* = x;
                break;
            } else {} else if (out.items.len < max_servers) try out.append(a, x);
        },
    };
}

/// One value of `--mcp-config`.
fn entry(a: Allocator, io: std.Io, cwd: []const u8, value: []const u8, label: []const u8) Allocator.Error!union(enum) { ok: json.Value, fail: []const u8 } {
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, value, " \t\r\n"), "{")) {
        // QC repeats the text, but it may hold keys.
        const v = json.get(json.parseOrNull(a, value) orelse .null, "mcpServers") orelse .null;
        if (v == .object) return .{ .ok = v };
        return .{ .fail = try std.fmt.allocPrint(a, "[mcp-config] Invalid inline JSON for {s}: expected {{\"mcpServers\": {{...}}}}: <redacted>", .{label}) };
    }
    const file = try std.fs.path.resolve(a, &.{ cwd, value });
    const text = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(max_file_bytes)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .{ .fail = try std.fmt.allocPrint(a, "[mcp-config] Failed to load {s}: ENOENT: no such file or directory, open '{s}'", .{ file, file }) },
        else => return .{ .fail = try std.fmt.allocPrint(a, "[mcp-config] Failed to load {s}: {t}", .{ file, e }) },
    };
    const root = json.parse(a, text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .fail = try std.fmt.allocPrint(a, "[mcp-config] Failed to load {s}: {t}", .{ file, e }) },
    };
    const v = json.get(root, "mcpServers") orelse .null;
    if (v == .object) return .{ .ok = v };
    return .{ .fail = try std.fmt.allocPrint(a, "[mcp-config] Invalid format in {s}: expected {{\"mcpServers\": {{...}}}}", .{file}) };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn testParse(a: Allocator, env: *const Environ.Map, text: []const u8) !Server {
    var warnings: std.ArrayList([]const u8) = .empty;
    return (try parse(a, "x", json.parseOrNull(a, text).?, env, .user, "test", &warnings)).ok;
}

test "mcp config: one server" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: Environ.Map = .init(a);
    try env.put("KEY", "k");
    const s = try testParse(a, &env, "{\"command\":\"${KEY}x\",\"args\":[\"${KEY}\"],\"env\":{\"A\":\"${NO:-d}${NO}$KEY\"},\"timeout\":999,\"includeTools\":[\"a\",\"b(x)\"],\"excludeTools\":[\"a\"]}");
    try testing.expectEqualStrings("kx", s.command);
    try testing.expectEqualStrings("${KEY}", s.args[0]);
    try testing.expectEqualStrings("d${NO}$KEY", s.env[0][1]);
    try testing.expect(s.timeout_ms == null and s.kind == .stdio);
    try testing.expect(!s.offers("a") and s.offers("b") and !s.offers("c"));
    try testing.expect(!s.isDeferred("t", false) and s.isDeferred("t", true));

    const h = try testParse(a, &env, "{\"url\":\"http://h/${KEY}\",\"headers\":{\"authorization\":\"Bearer ${KEY}\"},\"alwaysLoad\":true,\"toolOverrides\":{\"t\":{\"alwaysLoad\":false},\"u\":{\"deferred\":true}}}");
    try testing.expect(h.kind == .http and h.guessed);
    try testing.expectEqualStrings("Bearer k", h.header("Authorization").?);
    try testing.expect(h.isDeferred("t", true) and !h.isDeferred("t", false) and !h.isDeferred("v", true) and h.isDeferred("u", false));
    const Case = struct { []const u8, Kind, bool };
    for ([_]Case{
        .{ "{\"type\":\"streamable-http\",\"url\":\"u\"}", .http, false },      .{ "{\"httpUrl\":\"u\"}", .http, false },
        .{ "{\"type\":\"sse\",\"url\":\"u\",\"command\":\"c\"}", .sse, false }, .{ "{\"type\":\"stdio\",\"command\":\"c\"}", .stdio, false },
        .{ "{\"type\":\"sdk\"}", .sdk, false },                                 .{ "{\"type\":\"ws\",\"url\":\"u\"}", .http, true },
        .{ "{\"tcp\":\"u\"}", .stdio, true },                                   .{ "{\"url\":\"u\",\"headersHelper\":\"x\"}", .http, true },
    }) |x| {
        const y = try testParse(a, &env, x[0]);
        try testing.expectEqual(x[1], y.kind);
        try testing.expectEqual(x[2], y.problem != null);
    }
    var warnings: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "1", "{}", "{\"command\":1}", "{\"type\":\"http\"}" }) |t| try testing.expect(try parse(a, "x", json.parseOrNull(a, t).?, &env, .user, "", &warnings) == .bad);
    try testing.expect(!std.mem.eql(u8, try s.identity(a), try h.identity(a)));
    try testing.expectEqualStrings(try s.identity(a), try (try s.clone(a)).identity(a));
    // A host that changes one of these wants it to count.
    for ([_][]const u8{ "\"disabled\":true", "\"alwaysLoad\":true", "\"deferred\":true" }) |more| {
        const y = try testParse(a, &env, try std.fmt.allocPrint(a, "{{\"command\":\"c\",{s}}}", .{more}));
        try testing.expect(!std.mem.eql(u8, try y.identity(a), try (try testParse(a, &env, "{\"command\":\"c\"}")).identity(a)));
    }
}

test "mcp config: sources" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var env: Environ.Map = .init(a);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = ".mcp.json", .data = "{ // comment\n\"mcpServers\":{\"a\":{\"command\":\"file\"},\"b\":{\"command\":\"file\"}}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "x.json", .data = "{\"mcpServers\":{\"d\":{\"command\":\"arg\"}}}" });
    var s: Sources = .{
        .user = json.parseOrNull(a, "{\"a\":{\"command\":\"user\"},\"c\":{\"command\":\"user\"}}").?,
        .written = .{ .user = json.parseOrNull(a, "{\"a\":{\"command\":\"$A\"},\"c\":{\"command\":\"$C\"}}").? },
        .local = json.parseOrNull(a, "{\"a\":{},\"b\":{\"command\":\"local\"}}").?,
        .project_file = try std.fmt.allocPrint(a, "{s}/.mcp.json", .{cwd}),
        .arguments = &.{"x.json"},
        .cwd = cwd,
        .env = &env,
        .project_env = &env,
    };
    const all = (try collect(a, io, s)).ok;
    try testing.expectEqual(4, all.servers.len);
    for (all.servers, [_][]const u8{ "file", "user", "local", "arg" }) |x, want| try testing.expectEqualStrings(want, x.command);
    try testing.expectEqual(1, all.warnings.len);
    for (all.servers, [_][]const u8{ "file", "$C", "local", "arg" }) |x, want| try testing.expectEqualStrings(want, json.str(x.raw, "command"));
    s.strict = true;
    try testing.expectEqual(1, (try collect(a, io, s)).ok.servers.len);
    for ([_][]const u8{ "{\"k\":\"SECRET\"}", "nope.json", ".mcp.json" }) |x| {
        s.arguments = &.{x};
        const text = (try collect(a, io, s)).fail;
        try testing.expect(std.mem.startsWith(u8, text, "[mcp-config] ") and std.mem.find(u8, text, "SECRET") == null);
    }

    const pick: Selection = .{ .allowed = &.{" A "}, .excluded = &.{"b"} };
    try testing.expect(try pick.refusal(a, "a") == null and try pick.refusal(a, "b") != null and try pick.refusal(a, "c") != null);
    const only: Selection = .{ .only = &.{"b"}, .allowed = &.{"a"}, .excluded = &.{"b"} };
    try testing.expect(try only.refusal(a, "b") == null and try only.refusal(a, "a") != null);
    try testing.expect(try (Selection{ .allowed = &.{} }).refusal(a, "a") == null);
}
