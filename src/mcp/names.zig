//! Qualified names of MCP tools: `mcp__<server>__<tool>`. Rules follow QC
//! `core/mcp/tools/mcp-names.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn qualified(a: Allocator, server: []const u8, tool: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ try segment(a, server), try segment(a, tool) });
}

/// Other characters become `_`, runs of `_` one, and one at each end goes
/// away, so that a segment cannot contain the separator. Names that are not
/// ASCII also get a hash, or different ones would end up the same.
pub fn segment(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var ascii = true;
    for (s) |ch| {
        ascii = ascii and ch < 0x80;
        const kept = if (std.ascii.isAlphanumeric(ch) or ch == '-') ch else '_';
        if (kept == '_' and out.items.len > 0 and out.items[out.items.len - 1] == '_') continue;
        try out.append(a, kept);
    }
    const slug = std.mem.trim(u8, out.items, "_");
    if (ascii) return slug;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(s, &digest, .{});
    return std.fmt.allocPrint(a, "{s}_{x}", .{ if (slug.len > 0) slug else "u", digest[0..6] });
}

test "mcp names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("mcp__my-tools__greet", try qualified(a, "my-tools", "greet"));
    try std.testing.expectEqualStrings("mcp__a_b__c_d", try qualified(a, "a.b", "_c__d_"));
    const x = try segment(a, "搜索");
    const y = try segment(a, "搜素");
    try std.testing.expect(std.mem.startsWith(u8, x, "u_") and x.len == 14 and !std.mem.eql(u8, x, y));
}
