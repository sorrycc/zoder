//! Which model an agent uses, and what the names in definitions mean. Follows
//! QC `agents/run-agent.ts` (`resolveAgentModel`) and `agents/agentModelConfig.ts`.

const std = @import("std");
const util = @import("../base/util.zig");
const providers = @import("../config/providers.zig");
const Definition = @import("definition.zig").Definition;
const Allocator = std.mem.Allocator;

pub const env_name = "QODER_SUBAGENT_MODEL";

pub const Resolved = union(enum) {
    found: *const providers.ModelInfo,
    missing,
    /// For people: which keys to use instead.
    ambiguous: []const u8,
};

/// A key first, then keys in any case, then display names in any case. Only
/// when nothing fits, the key inside of `[name](key)` counts.
pub fn resolve(a: Allocator, catalog: providers.Catalog, name: []const u8) Allocator.Error!Resolved {
    const direct = try lookup(a, catalog, name, name);
    if (direct != .missing) return direct;
    return lookup(a, catalog, linked(name) orelse return .missing, name);
}

fn lookup(a: Allocator, catalog: providers.Catalog, name: []const u8, shown: []const u8) Allocator.Error!Resolved {
    if (catalog.find(name)) |ref| return .{ .found = ref.model };
    for ([_][]const u8{ "key", "display_name" }) |field| {
        var hits: std.ArrayList(*const providers.ModelInfo) = .empty;
        for (catalog.providers) |*p| for (p.models) |*m| {
            const value = if (std.mem.eql(u8, field, "key")) m.key else m.display_name;
            if (std.ascii.eqlIgnoreCase(value, name)) try hits.append(a, m);
        };
        if (hits.items.len == 1) return .{ .found = hits.items[0] };
        if (hits.items.len == 0) continue;
        const keys = try a.alloc([]const u8, hits.items.len);
        for (keys, hits.items) |*k, m| k.* = m.key;
        const detail = if (std.mem.eql(u8, name, shown)) "" else try std.fmt.allocPrint(a, " (resolved ID \"{s}\")", .{name});
        return .{ .ambiguous = try std.fmt.allocPrint(a, "configured model \"{s}\"{s} is ambiguous. Use a model ID: {s}.", .{ shown, detail, try std.mem.join(a, ", ", keys) }) };
    }
    return .missing;
}

/// The part in parentheses of `[name](key)`. It may contain pairs of
/// parentheses, but no nested ones.
fn linked(name: []const u8) ?[]const u8 {
    if (name.len < 5 or name[0] != '[' or name[name.len - 1] != ')') return null;
    const close = std.mem.findAny(u8, name[1..], "[]") orelse return null;
    if (close == 0 or !std.mem.startsWith(u8, name[1 + close ..], "](")) return null;
    const key = name[close + 3 .. name.len - 1];
    var open = false;
    for (key) |ch| switch (ch) {
        '(' => if (open) return null else {
            open = true;
        },
        ')' => if (!open) return null else {
            open = false;
        },
        else => {},
    };
    const text = util.trimSpace(key);
    return if (open or text.len == 0) null else text;
}

pub const Choice = union(enum) {
    /// The parent decides: it is the model its running request uses.
    inherit,
    /// Known, or else the name as it was given. The selection then fails with
    /// it; another model is never used instead.
    key: []const u8,
    bad: []const u8,
};

/// `env`: the value of `QODER_SUBAGENT_MODEL`. `wanted`: what the caller asks
/// for, such as the recorded model of a resumed agent.
pub fn choose(a: Allocator, catalog: providers.Catalog, env: []const u8, wanted: ?[]const u8, d: *const Definition) Allocator.Error!Choice {
    const from_env = util.trimSpace(env);
    const from_caller = util.trimSpace(wanted orelse "");
    const name = if (from_env.len > 0 and !inherits(from_env)) from_env else if (from_caller.len > 0) from_caller else d.model orelse return .inherit;
    if (inherits(name)) return .inherit;
    return switch (try resolve(a, catalog, name)) {
        .found => |m| .{ .key = m.key },
        .missing => .{ .key = name },
        .ambiguous => |why| .{ .bad = why },
    };
}

/// The main conversation cannot be an agent whose model does not exist.
pub fn notApplied(a: Allocator, name: []const u8, agent: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "Could not apply model \"{s}\" for session agent \"{s}\".", .{ name, agent });
}

fn inherits(name: []const u8) bool {
    return std.mem.eql(u8, name, "inherit");
}

/// Why the model that `d` names cannot work with the effort it names, or null.
/// Without known models nothing can be said.
pub fn effortProblem(a: Allocator, catalog: providers.Catalog, d: *const Definition) Allocator.Error!?[]const u8 {
    const effort = d.effort orelse return null;
    const name = d.model orelse return null;
    const m = switch (try resolve(a, catalog, name)) {
        .found => |m| m,
        .ambiguous => |why| return why,
        .missing => {
            for (catalog.providers) |p| {
                if (p.models.len > 0) break;
            } else return null;
            return try std.fmt.allocPrint(a, "configured model \"{s}\" was not found in the current model list.", .{name});
        },
    };
    if (!m.supportsThinking() or m.efforts.len == 0) return try std.fmt.allocPrint(a, "configured model \"{s}\" does not support configurable reasoning effort.", .{name});
    if (std.mem.findScalar(providers.Effort, m.efforts, effort) != null) return null;
    var list: std.ArrayList(u8) = .empty;
    for (m.efforts, 0..) |e, i| try list.print(a, "{s}{t}", .{ if (i > 0) ", " else "", e });
    return try std.fmt.allocPrint(a, "configured model \"{s}\" does not support effort \"{t}\". Supported efforts: {s}.", .{ name, effort, list.items });
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const test_models = [_]providers.ModelInfo{
    .{ .id = "one", .key = "p/one", .display_name = "First", .thinking_modes = &.{.enabled}, .efforts = &.{ .low, .high } },
    .{ .id = "two(x)", .key = "p/two(x)", .display_name = "Same" },
    .{ .id = "THREE", .key = "p/THREE", .display_name = "same" },
    .{ .id = "three", .key = "p/three", .display_name = "p/one" },
};
const test_providers = [_]providers.ProviderConfig{.{ .id = "p", .base_url = "", .api_key = "", .protocol = .chat, .auth = .bearer, .default_model = "one", .models = &test_models }};
/// For the tests of other files, too.
pub const test_catalog: providers.Catalog = .{ .providers = &test_providers };

test "subagent toolset: names of models" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "p/one", "p/one" },              .{ "P/ONE", "p/one" },       .{ "first", "p/one" },
        .{ "p/three", "p/three" },          .{ "p/THREE", "p/THREE" },   .{ "[x](p/one)", "p/one" },
        .{ "[x]( p/two(x) )", "p/two(x)" }, .{ "p/two(x)", "p/two(x)" },
    }) |x| try testing.expectEqualStrings(x[1], (try resolve(a, test_catalog, x[0])).found.key);
    for ([_][]const u8{ "", "none", "p/", "[x](none)", "[](p/one)", "[x](p/one", "[x]()", "[x](a((b)))", "[a[b](p/one)" }) |x|
        try testing.expect(try resolve(a, test_catalog, x) == .missing);
    try testing.expectEqualStrings("configured model \"SAME\" is ambiguous. Use a model ID: p/two(x), p/THREE.", (try resolve(a, test_catalog, "SAME")).ambiguous);
    try testing.expectEqualStrings("configured model \"[x](P/Three)\" (resolved ID \"P/Three\") is ambiguous. Use a model ID: p/THREE, p/three.", (try resolve(a, test_catalog, "[x](P/Three)")).ambiguous);
}

test "subagent toolset: which model wins" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { env: []const u8 = "", wanted: ?[]const u8 = null, own: ?[]const u8 = null, want: ?[]const u8 };
    for ([_]Case{
        .{ .want = null },
        .{ .own = "first", .want = "p/one" },
        .{ .own = "first", .wanted = "p/three", .want = "p/three" },
        .{ .own = "first", .wanted = " ", .want = "p/one" },
        .{ .own = "first", .wanted = "inherit", .want = null },
        .{ .own = "first", .wanted = "p/three", .env = " p/THREE ", .want = "p/THREE" },
        .{ .own = "first", .env = "inherit", .want = "p/one" },
        .{ .own = "gone", .want = "gone" },
    }) |x| {
        const d: Definition = .{ .name = "x", .description = "", .prompt = "", .model = x.own, .source = .user, .location = "" };
        const got = try choose(a, test_catalog, x.env, x.wanted, &d);
        if (x.want) |key| try testing.expectEqualStrings(key, got.key) else try testing.expect(got == .inherit);
    }
    const d: Definition = .{ .name = "x", .description = "", .prompt = "", .model = "same", .source = .user, .location = "" };
    try testing.expect(try choose(a, test_catalog, "", null, &d) == .bad);
}

test "subagent toolset: effort that the model does not have" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { model: ?[]const u8, effort: ?providers.Effort, want: ?[]const u8 };
    for ([_]Case{
        .{ .model = "p/one", .effort = .high, .want = null },
        .{ .model = null, .effort = .max, .want = null },
        .{ .model = "p/three", .effort = null, .want = null },
        .{ .model = "p/one", .effort = .max, .want = "configured model \"p/one\" does not support effort \"max\". Supported efforts: low, high." },
        .{ .model = "p/three", .effort = .low, .want = "configured model \"p/three\" does not support configurable reasoning effort." },
        .{ .model = "gone", .effort = .low, .want = "configured model \"gone\" was not found in the current model list." },
    }) |x| {
        const d: Definition = .{ .name = "x", .description = "", .prompt = "", .model = x.model, .effort = x.effort, .source = .user, .location = "" };
        const got = try effortProblem(a, test_catalog, &d);
        if (x.want) |text| try testing.expectEqualStrings(text, got.?) else try testing.expect(got == null);
    }
    const d: Definition = .{ .name = "x", .description = "", .prompt = "", .model = "gone", .effort = .low, .source = .user, .location = "" };
    try testing.expect(try effortProblem(a, .{}, &d) == null);
}
