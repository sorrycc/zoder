//! `--mcp-config`: JSON or a file with `mcpServers`. Only servers inside the
//! SDK exist so far; naming any other fails, or their tools would silently be
//! missing.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

const max_file_bytes = 4 << 20;

pub const Result = union(enum) {
    /// Names of servers with type "sdk".
    ok: []const []const u8,
    /// For stderr.
    fail: []const u8,
};

pub fn load(a: Allocator, io: std.Io, cwd: []const u8, values: []const []const u8) Allocator.Error!Result {
    var out: std.ArrayList([]const u8) = .empty;
    for (values) |raw| {
        const value = util.trimSpace(raw);
        const text = if (std.mem.startsWith(u8, value, "{")) value else blk: {
            const path = try std.fs.path.resolve(a, &.{ cwd, value });
            break :blk util.readFile(a, io, path, max_file_bytes) orelse return .{ .fail = try std.fmt.allocPrint(a, "Error: cannot read MCP config file {s}", .{path}) };
        };
        const v = json.parseOrNull(a, text) orelse return .{ .fail = "Error: --mcp-config is not valid JSON" };
        const servers = json.get(v, "mcpServers") orelse return .{ .fail = "Error: --mcp-config needs an \"mcpServers\" object" };
        if (servers != .object) return .{ .fail = "Error: --mcp-config needs an \"mcpServers\" object" };
        for (servers.object.keys(), servers.object.values()) |name, config| {
            if (!std.mem.eql(u8, json.str(config, "type"), "sdk"))
                return .{ .fail = try std.fmt.allocPrint(a, "Error: MCP server \"{s}\" is not supported yet by qodercli-zig; only servers of type \"sdk\" are.", .{util.cutUtf8(name, 128)}) };
            try out.append(a, name);
        }
    }
    return .{ .ok = out.items };
}

test "mcp config" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const ok = (try load(a, io, "/", &.{ "{\"mcpServers\":{\"a\":{\"type\":\"sdk\"}}}", "{\"mcpServers\":{}}" })).ok;
    try std.testing.expectEqual(1, ok.len);
    for ([_][]const u8{ "{", "{}", "{\"mcpServers\":[]}", "{\"mcpServers\":{\"a\":{\"command\":\"x\"}}}", "/no/such/file", "" }) |x|
        try std.testing.expect(try load(a, io, "/", &.{x}) == .fail);
}
