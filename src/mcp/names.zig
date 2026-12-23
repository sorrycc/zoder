//! Qualified names of MCP tools: `mcp__<server>__<tool>`. Rules follow QC
//! `core/mcp/tools/mcp-names.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn qualified(a: Allocator, server: []const u8, tool: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ try segment(a, server), try segment(a, tool) });
}

/// Qualified slash name of an MCP prompt: `mcp__<segment(server)>__<short>`.
/// Follows QC `cli/services/McpPromptLoader.ts`: only the server segment is
/// normalized; the prompt name trims outer whitespace and turns whitespace
/// runs into `-`.
pub fn promptQualified(a: Allocator, server: []const u8, prompt: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ try segment(a, server), try promptShort(a, prompt) });
}

/// Prompt name sanitized for slash commands: trimmed, whitespace runs -> `-`.
pub fn promptShort(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
    var out: std.ArrayList(u8) = .empty;
    var in_space = false;
    for (trimmed) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            if (!in_space) {
                try out.append(a, '-');
                in_space = true;
            }
        } else {
            in_space = false;
            try out.append(a, ch);
        }
    }
    return out.items;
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

/// The server part of a qualified name.
pub fn serverOf(name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, "mcp__")) return null;
    const end = std.mem.find(u8, name[5..], "__") orelse return null;
    return if (end > 0) name[5..][0..end] else null;
}

/// The same mapping for names that people write in permission rules.
pub fn rule(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, name, "mcp__")) return name;
    for (name) |ch| {
        if (ch >= 0x80) break;
    } else return name;
    const rest = name[5..];
    const at = std.mem.find(u8, rest, "__") orelse return std.fmt.allocPrint(a, "mcp__{s}", .{try segment(a, rest)});
    const tool = rest[at + 2 ..];
    return std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ try segment(a, rest[0..at]), if (std.mem.eql(u8, tool, "*")) tool else try segment(a, tool) });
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
    try std.testing.expectEqualStrings(try qualified(a, "搜索", "x"), try rule(a, "mcp__搜索__x"));
    try std.testing.expectEqualStrings("mcp__a.b__*", try rule(a, "mcp__a.b__*"));
    try std.testing.expectEqualStrings("a_b", serverOf("mcp__a_b__c").?);
    try std.testing.expect(serverOf("mcp__a") == null and serverOf("Bash") == null);
    try std.testing.expectEqualStrings("mcp__test-server__test-prompt", try promptQualified(a, "test-server", "test-prompt"));
    try std.testing.expectEqualStrings("mcp__test-server__Prompt-Name", try promptQualified(a, "test-server", "  Prompt   Name  "));
    try std.testing.expectEqualStrings("mcp__my_server_x__test-prompt", try promptQualified(a, "my server__x", "test-prompt"));
}
