//! Reads `WWW-Authenticate` (RFC 9110). Pure.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The value of a parameter of the `Bearer` challenge, or null. A header can
/// hold several challenges; parameters of other schemes do not count.
pub fn param(a: Allocator, header: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    var in_bearer = false;
    var i: usize = 0;
    while (i < header.len) {
        while (i < header.len and (header[i] == ' ' or header[i] == '\t' or header[i] == ',')) i += 1;
        const start = i;
        while (i < header.len and isToken(header[i])) i += 1;
        const word = header[start..i];
        if (word.len == 0) {
            i += 1; // not something this grammar has
            continue;
        }
        var j = i;
        while (j < header.len and (header[j] == ' ' or header[j] == '\t')) j += 1;
        if (j >= header.len or header[j] != '=') {
            in_bearer = std.ascii.eqlIgnoreCase(word, "bearer");
            continue;
        }
        j += 1;
        while (j < header.len and (header[j] == ' ' or header[j] == '\t')) j += 1;
        var value: std.ArrayList(u8) = .empty;
        if (j < header.len and header[j] == '"') {
            j += 1;
            while (j < header.len and header[j] != '"') : (j += 1) {
                if (header[j] == '\\' and j + 1 < header.len) j += 1;
                try value.append(a, header[j]);
            }
            j = @min(j + 1, header.len);
        } else while (j < header.len and header[j] != ',' and header[j] != ' ' and header[j] != '\t') : (j += 1) try value.append(a, header[j]);
        i = j;
        if (in_bearer and std.ascii.eqlIgnoreCase(word, name)) return value.items;
    }
    return null;
}

fn isToken(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", ch) != null;
}

test "oauth challenge" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = "Basic realm=\"x\", scope=\"no\", Bearer error=\"insufficient_scope\", scope=\"a \\\"b\\\"\" , resource_metadata=https://h/.well-known/x";
    try std.testing.expectEqualStrings("a \"b\"", (try param(a, h, "scope")).?);
    try std.testing.expectEqualStrings("https://h/.well-known/x", (try param(a, h, "Resource_Metadata")).?);
    try std.testing.expect(try param(a, h, "realm") == null);
    for ([_][]const u8{ "", "Bearer", "=\"", "Bearer x=", "Bearer x=\"\\" }) |s| _ = try param(a, s, "scope");
}

test "fuzz oauth challenge" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, s: *std.testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var buf: [512]u8 = undefined;
            _ = try param(arena.allocator(), buf[0..s.slice(&buf)], "scope");
        }
    }.one, .{ .corpus = &.{"Bearer error=\"invalid_token\", scope=\"a b\""} });
}
