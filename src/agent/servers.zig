//! The `mcpServers` of an agent definition: names of servers that the session
//! has, and servers of its own. `mcp/Manager.zig` runs the latter and shows
//! them to nobody else.

const std = @import("std");
const json = @import("../base/json.zig");
const config = @import("../mcp/config.zig");
const names = @import("../mcp/names.zig");
const Definition = @import("definition.zig").Definition;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

/// Fills in variables. The files of a project do not get the keys of providers.
pub const Env = struct { all: *const Environ.Map, project: *const Environ.Map };

pub const Wanted = struct {
    /// Servers of the session, by the names in the definition.
    named: []const []const u8 = &.{},
    own: []const config.Server = &.{},
    /// For stderr.
    warnings: []const []const u8 = &.{},
};

/// Whether an agent of this type has servers that only it can see.
pub fn hasOwn(d: *const Definition) bool {
    for (json.items(d.mcp_servers)) |x| if (x == .object and x.object.count() > 0) return true;
    return false;
}

/// Strings can point into the definition.
pub fn read(a: Allocator, d: *const Definition, env: Env) Allocator.Error!Wanted {
    var named: std.ArrayList([]const u8) = .empty;
    var own: std.ArrayList(config.Server) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
    const source = try std.fmt.allocPrint(a, "agent {s}", .{d.name});
    for (json.items(d.mcp_servers)) |entry| switch (entry) {
        .string => |s| try named.append(a, s),
        .object => |o| for (o.keys(), o.values()) |name, v| {
            const parsed = try config.parse(a, name, try renamed(a, v), if (d.source == .project) env.project else env.all, .dynamic, source, &warnings);
            switch (parsed) {
                .bad => |why| try warnings.append(a, try std.fmt.allocPrint(a, "Agent type '{s}': MCP server \"{s}\": {s}", .{ d.name, name, why })),
                .ok => |server| if (server.kind == .sdk)
                    try warnings.append(a, try std.fmt.allocPrint(a, "Agent type '{s}': MCP server \"{s}\" runs in the SDK host; name it instead of defining it.", .{ d.name, name }))
                else
                    try own.append(a, server),
            }
        },
        else => {},
    };
    return .{ .named = named.items, .own = own.items, .warnings = warnings.items };
}

/// Agent files have some keys in another spelling.
fn renamed(a: Allocator, v: json.Value) Allocator.Error!json.Value {
    if (v != .object) return v;
    var out = json.emptyObject();
    for (v.object.keys(), v.object.values()) |key, x| {
        const name = for ([_][2][]const u8{ .{ "http_url", "httpUrl" }, .{ "include_tools", "includeTools" }, .{ "exclude_tools", "excludeTools" } }) |pair| {
            if (std.mem.eql(u8, pair[0], key)) break pair[1];
        } else key;
        try json.put(a, &out, name, x);
    }
    return out;
}

/// The names as they are in the names of tools.
pub fn keys(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*x, s| x.* = try names.segment(a, s);
    return out;
}

test "agent servers: names, definitions and what is wrong with them" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var all: Environ.Map = .init(a);
    try all.put("KEY", "secret");
    const project: Environ.Map = .init(a);
    var d: Definition = .{ .name = "x", .description = "", .prompt = "", .source = .project, .location = "", .mcp_servers = try json.parse(a,
        \\["known", {"one": {"command": "run", "env": {"K": "${KEY}"}, "include_tools": ["t"]}, "two": {"http_url": "http://h"}}, {"bad": {}, "host": {"type": "sdk"}}]
    ) };
    try testing.expect(hasOwn(&d));
    const got = try read(a, &d, .{ .all = &all, .project = &project });
    try testing.expect(got.named.len == 1 and got.own.len == 2 and got.warnings.len == 2);
    try testing.expectEqualStrings("${KEY}", got.own[0].env[0][1]);
    try testing.expectEqualStrings("t", got.own[0].include.?[0]);
    try testing.expect(got.own[1].kind == .http and std.mem.eql(u8, got.own[1].url, "http://h"));
    d.source = .user;
    try testing.expectEqualStrings("secret", (try read(a, &d, .{ .all = &all, .project = &project })).own[0].env[0][1]);
    d.mcp_servers = try json.parse(a, "[\"known\"]");
    try testing.expect(!hasOwn(&d));
}
