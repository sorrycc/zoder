//! Finds tools by words: Okapi BM25 over the names, descriptions and
//! parameters of tools and what is known about their servers. Ported from QC
//! `core/codemode/tool-search.ts`. Pure.

const std = @import("std");
const json = @import("../base/json.zig");
const regex = @import("../base/regex.zig");
const util = @import("../base/util.zig");
const ranges = @import("../base/unicode_ranges.zig");
const names = @import("names.zig");
const Allocator = std.mem.Allocator;

pub const default_limit = 8;
const k1 = 1.2;
const b = 0.75;
const instruction_chars = 2000;
const schema_chars = 4000;
const schema_depth = 6;
/// Longer texts are cut before they are indexed.
const max_field_bytes = 64 << 10;

pub const Server = struct { name: []const u8, description: []const u8 = "", instructions: []const u8 = "" };

pub const Item = struct {
    /// `mcp__server__tool`
    name: []const u8,
    /// The configured name of the server.
    server: []const u8,
    description: []const u8 = "",
    schema: json.Value = .null,
};

const stop_words = [_][]const u8{
    "a", "an", "and", "are", "as", "at", "be", "by", "for", "from", "in", "is", "it", "of", "on", "or", "that", "the", "this", "to", "with",
};

fn inTable(table: []const [2]u32, cp: u21) bool {
    var low: usize = 0;
    var high = table.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (cp < table[mid][0]) high = mid else if (cp > table[mid][1]) low = mid + 1 else return true;
    }
    return false;
}

/// Scripts without spaces between words.
fn isCjk(cp: u21) bool {
    return switch (cp) {
        0x1100...0x11ff, 0x2e80...0x2fd5, 0x3005, 0x3007, 0x3021...0x3029, 0x3038...0x303b, 0x3041...0x3096, 0x309d...0x309f, 0x30a1...0x30fa, 0x30fd...0x30ff, 0x3131...0x318e, 0x31f0...0x31ff, 0x3400...0x4dbf, 0x4e00...0x9fff, 0xa960...0xa97c, 0xac00...0xd7a3, 0xf900...0xfad9, 0xff66...0xff9d, 0x20000...0x323af => true,
        else => false,
    };
}

fn isWord(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp));
    return inTable(&ranges.word, cp);
}

fn stem(a: Allocator, term: []const u8) Allocator.Error![]const u8 {
    if (term.len > 4 and std.mem.endsWith(u8, term, "ies")) return std.mem.concat(a, u8, &.{ term[0 .. term.len - 3], "y" });
    if (term.len > 4) for ([_][]const u8{ "ches", "shes", "sses", "xes", "zes" }) |e| if (std.mem.endsWith(u8, term, e)) return term[0 .. term.len - 2];
    if (term.len > 3 and term[term.len - 1] == 's' and term[term.len - 2] != 's') return term[0 .. term.len - 1];
    return term;
}

const Terms = std.ArrayList([]const u8);

/// Words split where their case changes and at punctuation; scripts without
/// spaces become pairs of characters.
pub fn tokenize(a: Allocator, text_in: []const u8) Allocator.Error![]const []const u8 {
    const text = util.cutUtf8(text_in, max_field_bytes);
    var out: Terms = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const cp, const n = decode(text[i..]);
        if (isCjk(cp)) {
            var last = i;
            i += n;
            var pairs: usize = 0;
            while (i < text.len) {
                const next, const m = decode(text[i..]);
                if (!isCjk(next)) break;
                try out.append(a, text[last .. i + m]);
                pairs += 1;
                last = i;
                i += m;
            }
            if (pairs == 0) try out.append(a, text[last..i]);
        } else if (isWord(cp)) {
            const start = i;
            i += n;
            while (i < text.len) {
                const next, const m = decode(text[i..]);
                if (!isWord(next) or isCjk(next) or breaks(text, start, i)) break;
                i += m;
            }
            try word(a, &out, text[start..i]);
        } else i += n;
    }
    return out.items;
}

/// Whether a new word begins at `i`: `getUser`, `HTTPServer`.
fn breaks(text: []const u8, start: usize, i: usize) bool {
    if (!std.ascii.isUpper(text[i])) return false;
    const before = text[i - 1];
    if (std.ascii.isLower(before) or std.ascii.isDigit(before)) return true;
    return i > start and std.ascii.isUpper(before) and i + 1 < text.len and std.ascii.isLower(text[i + 1]);
}

fn allocLower(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const ascii = for (raw) |ch| {
        if (ch >= 0x80) break false;
    } else true;
    if (ascii) return std.ascii.allocLowerString(a, raw);
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        const cp, const n = decode(raw[i..]);
        i += n;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(regex.toLower(cp), &buf) catch continue;
        try out.appendSlice(a, buf[0..len]);
    }
    return out.items;
}

fn word(a: Allocator, out: *Terms, raw: []const u8) Allocator.Error!void {
    const w = try allocLower(a, raw);
    for (stop_words) |s| if (std.mem.eql(u8, s, w)) return;
    const plain = for (w) |ch| {
        if (ch >= 0x80) break false;
    } else true;
    try out.append(a, if (plain) try stem(a, w) else w);
}

fn decode(s: []const u8) struct { u21, usize } {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ 0xfffd, 1 };
    if (n > s.len) return .{ 0xfffd, s.len };
    return .{ std.unicode.utf8Decode(s[0..n]) catch 0xfffd, n };
}

/// Names and descriptions of the properties, also of nested objects.
fn schemaText(a: Allocator, v: json.Value) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try visit(a, &out, v, 0);
    return util.truncateUtf16(out.items, schema_chars);
}

fn visit(a: Allocator, out: *std.ArrayList(u8), v: json.Value, depth: usize) Allocator.Error!void {
    if (v != .object or depth > schema_depth or out.items.len > schema_chars) return;
    const properties = json.get(v, "properties") orelse .null;
    if (properties == .object) for (properties.object.keys(), properties.object.values()) |k, x| {
        if (out.items.len > 0) try out.append(a, ' ');
        try out.print(a, "{s} {s}", .{ k, json.str(x, "description") });
        try visit(a, out, x, depth + 1);
    };
    try visit(a, out, json.get(v, "items") orelse .null, depth + 1);
    for ([_][]const u8{ "anyOf", "oneOf", "allOf" }) |key| for (json.arr(v, key)) |x| try visit(a, out, x, depth + 1);
}

const Counts = std.StringHashMapUnmanaged(f64);
const Doc = struct { counts: Counts = .empty, length: usize = 0, server: *const Shared };
const Shared = struct { name: []const u8, terms: std.StringHashMapUnmanaged(void) = .empty };

fn index(a: Allocator, d: *Doc, text: []const u8, weight: f64) Allocator.Error!void {
    const terms = try tokenize(a, text);
    d.length += terms.len;
    for (terms) |t| {
        const slot = try d.counts.getOrPutValue(a, t, 0);
        slot.value_ptr.* += weight;
    }
}

/// The configured name of the server that `wanted` means: exactly, with the
/// prefix `mcp__`, or with `-` and `_` swapped when only one fits.
pub fn resolveServer(servers: []const Server, wanted: []const u8) ?[]const u8 {
    for (servers) |s| if (std.mem.eql(u8, s.name, wanted)) return s.name;
    const bare = if (std.mem.startsWith(u8, wanted, "mcp__")) wanted[5..] else wanted;
    for (servers) |s| if (std.mem.eql(u8, s.name, bare)) return s.name;
    var match: ?[]const u8 = null;
    for (servers) |s| if (sameKey(if (std.mem.startsWith(u8, s.name, "mcp__")) s.name[5..] else s.name, bare)) {
        if (match != null) return null;
        match = s.name;
    };
    return match;
}

fn sameKey(x: []const u8, y: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len and j < y.len) {
        const cx, const nx = decode(x[i..]);
        const cy, const ny = decode(y[j..]);
        i += nx;
        j += ny;
        const l: u21 = if (cx == '-') '_' else regex.toLower(cx);
        const r: u21 = if (cy == '-') '_' else regex.toLower(cy);
        if (l != r) return false;
    }
    return i == x.len and j == y.len;
}

/// Indexes into `items`, the best first. Equal ones keep their order.
pub fn search(a: Allocator, items: []const Item, servers: []const Server, query: []const u8, server: ?[]const u8, limit: usize) Allocator.Error![]const usize {
    const wanted: ?[]const u8 = if (server) |s| resolveServer(servers, s) orelse return &.{} else null;
    const exact = util.trimSpace(query);
    var terms: Terms = .empty;
    for (try tokenize(a, exact)) |t| {
        for (terms.items) |x| {
            if (std.mem.eql(u8, x, t)) break;
        } else try terms.append(a, t);
    }
    var out: std.ArrayList(usize) = .empty;
    if (terms.items.len == 0) {
        for (items, 0..) |x, i| if (exact.len > 0 and std.mem.eql(u8, x.name, exact) and inside(x, wanted)) {
            try out.append(a, i);
            return out.items[0..@min(1, limit)];
        };
        for (items, 0..) |x, i| if (out.items.len < limit and inside(x, wanted)) try out.append(a, i);
        return out.items;
    }

    const shared = try a.alloc(Shared, servers.len);
    for (shared, servers) |*s, x| {
        s.* = .{ .name = x.name };
        const text = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ x.name, x.description, util.truncateUtf16(x.instructions, instruction_chars) });
        for (try tokenize(a, text)) |t| try s.terms.put(a, t, {});
    }
    var none: Shared = .{ .name = "" };
    const docs = try a.alloc(Doc, items.len);
    var total: usize = 0;
    for (docs, items) |*d, x| {
        d.* = .{ .server = for (shared) |*s| {
            if (std.mem.eql(u8, s.name, x.server)) break s;
        } else &none };
        const at = std.mem.findPos(u8, x.name, @min(5, x.name.len), "__");
        try index(a, d, if (at) |i| x.name[i + 2 ..] else x.name, 5);
        try index(a, d, x.description, 2);
        try index(a, d, try schemaText(a, x.schema), 1);
        total += d.length;
    }
    const average = if (total == 0) 1 else @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(docs.len));

    var n: f64 = 0;
    const idf = try a.alloc(f64, terms.items.len);
    @memset(idf, 0);
    for (docs, items) |*d, x| if (inside(x, wanted)) {
        n += 1;
        for (idf, terms.items) |*f, t| if (d.counts.contains(t) or d.server.terms.contains(t)) {
            f.* += 1;
        };
    };
    for (idf) |*f| f.* = @log(1 + (n - f.* + 0.5) / (f.* + 0.5));

    const Match = struct { at: usize, score: f64 };
    var matches: std.ArrayList(Match) = .empty;
    for (docs, items, 0..) |*d, x, i| {
        if (!inside(x, wanted)) continue;
        var score: f64 = 0;
        const norm = k1 * (1 - b + (b * @as(f64, @floatFromInt(d.length))) / average);
        for (terms.items, idf) |t, f| {
            if (d.counts.get(t)) |count| score += f * ((count * (k1 + 1)) / (count + norm)) else if (d.server.terms.contains(t)) score += f * 0.15;
        }
        if (std.mem.eql(u8, x.name, exact)) score = std.math.inf(f64);
        if (score > 0) try matches.append(a, .{ .at = i, .score = score });
    }
    std.mem.sort(Match, matches.items, {}, struct {
        fn before(_: void, x: Match, y: Match) bool {
            return if (x.score != y.score) x.score > y.score else x.at < y.at;
        }
    }.before);
    for (matches.items[0..@min(limit, matches.items.len)]) |m| try out.append(a, m.at);
    return out.items;
}

fn inside(x: Item, wanted: ?[]const u8) bool {
    return if (wanted) |w| std.mem.eql(u8, x.server, w) else true;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "mcp search: words" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "getUserHTTPServer_v2", "get|user|http|server|v2" },       .{ "List the Issues of a repository", "list|issue|repository" },
        .{ "queries boxes classes pass is", "query|box|class|pass" },
        .{ "搜索文件 x", "搜索|索文|文件|x" },
        .{ "搜", "搜" },
        .{ "CAFÉ ÜBER ŁÓDŹ ΑΛΦΑ ПРИВЕТ", "café|über|łódź|αλφα|привет" },
        .{ "", "" },
    }) |x| try testing.expectEqualStrings(x[1], try std.mem.join(a, "|", try tokenize(a, x[0])));
}

test "mcp search: non-ASCII case folding in queries and server names" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]Item{
        .{ .name = "mcp__café-api__résumé_lookup", .server = "café-api", .description = "Überblick über Łódź и Привет Άλφα" },
    };
    const servers = [_]Server{.{ .name = "café-api", .description = "Café services" }};
    for ([_][]const u8{ "RÉSUMÉ", "résumé", "ÜBERBLICK", "ŁÓDŹ", "ПРИВЕТ", "ΆΛΦΑ" }) |q| {
        try testing.expectEqualSlices(usize, &.{0}, try search(a, &items, &servers, q, "CAFÉ_API", 8));
    }
    try testing.expectEqualStrings("café-api", resolveServer(&servers, "CAFÉ_API").?);
}

test "mcp search: ranking" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]Item{
        .{ .name = "mcp__tracker__list_issues", .server = "tracker", .description = "Lists issues" },
        .{ .name = "mcp__tracker__create_issue", .server = "tracker", .description = "Creates one issue", .schema = json.parseOrNull(a, "{\"properties\":{\"title\":{\"description\":\"Heading\"}}}").? },
        .{ .name = "mcp__weather-api__forecast", .server = "weather-api", .description = "The weather of tomorrow" },
    };
    const servers = [_]Server{ .{ .name = "tracker", .description = "bugs" }, .{ .name = "weather-api" } };
    const Case = struct { []const u8, ?[]const u8, []const usize };
    for ([_]Case{
        .{ "create issue", null, &.{ 1, 0 } },              .{ "heading", null, &.{1} },          .{ "bugs", null, &.{ 0, 1 } },
        .{ "mcp__tracker__list_issues", null, &.{ 0, 1 } }, .{ "weather", "weather_api", &.{2} }, .{ "weather", "tracker", &.{} },
        .{ "nothing", null, &.{} },                         .{ "the", null, &.{ 0, 1, 2 } },      .{ "issue", "nope", &.{} },
    }) |x| testing.expectEqualSlices(usize, x[2], try search(a, &items, &servers, x[0], x[1], 8)) catch |e| {
        std.debug.print("{s}\n", .{x[0]});
        return e;
    };
    try testing.expectEqual(1, (try search(a, &items, &servers, "issue", null, 1)).len);
}
