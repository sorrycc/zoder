//! Chooses the model of a request from the configured providers. Pure; the
//! asynchronous part is in `Provider.select`.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const types = @import("types.zig");
const providers = @import("../config/providers.zig");
const settings = @import("../config/settings.zig");
const json = @import("../base/json.zig");
const Allocator = std.mem.Allocator;

pub const Selector = struct {
    catalog: providers.Catalog,
    settings: ?settings.Settings = null,
    /// Command-line parameters. They apply to the main conversation, and to
    /// what works for it with the same model.
    overrides: providers.Overrides = .{},

    pub fn choose(s: *const Selector, arena: Allocator, ctx: c.SelectContext) c.SelectError!c.Selection {
        if (ctx.requested_key) |key| {
            const ref = s.catalog.find(key) orelse return error.ModelNotFound;
            return s.selection(arena, ref, ctx);
        }
        if (inherits(ctx.purpose)) if (ctx.parent) |parent| {
            const target = routed(parent.provider.routing, ctx.purpose) orelse return parent;
            const model = parent.provider.findModel(target) orelse return parent;
            return s.selection(arena, .{ .provider = parent.provider, .model = model }, ctx);
        };
        if (ctx.main_key.len == 0) return error.NoModelConfigured;
        const main = s.catalog.find(ctx.main_key) orelse return error.ModelNotFound;
        const target = routed(main.provider.routing, ctx.purpose) orelse return s.selection(arena, main, ctx);
        const model = main.provider.findModel(target) orelse main.model;
        return s.selection(arena, .{ .provider = main.provider, .model = model }, ctx);
    }

    /// How much context the main conversation has with the model `key`.
    pub fn window(s: *const Selector, arena: Allocator, key: []const u8) Allocator.Error!?u32 {
        const x = s.choose(arena, .{ .purpose = .main, .session_id = "", .agent_id = null, .turn_index = 0, .main_key = key }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return x.params.context_window;
    }

    fn selection(s: *const Selector, arena: Allocator, ref: providers.Ref, ctx: c.SelectContext) Allocator.Error!c.Selection {
        var prefs: providers.Preferences = if (s.settings) |st| try providers.preferencesFor(arena, st, ref.model.key) else .{};
        if (ctx.purpose == .main or (inherits(ctx.purpose) and std.mem.eql(u8, ref.model.key, ctx.main_key))) {
            if (s.overrides.reset_effort) prefs.effort = null;
            if (s.overrides.reset_thinking) prefs.thinking = null;
            prefs = prefs.merge(s.overrides.preferences);
        }
        if (ctx.effort) |text| if (std.meta.stringToEnum(providers.Effort, text)) |e| {
            prefs = prefs.merge(.{ .effort = e });
        };
        return .{ .provider = ref.provider, .model = ref.model, .params = providers.resolveParams(ref.model, prefs) };
    }
};

fn inherits(purpose: types.Purpose) bool {
    return purpose == .compact or purpose == .subagent;
}

fn routed(r: providers.Routing, purpose: types.Purpose) ?[]const u8 {
    return switch (purpose) {
        .main => null,
        .compact => r.compact,
        .subagent => r.subagent,
        .title => r.session_title orelse r.utility,
        .web_fetch, .hook_prompt => r.utility,
    };
}

/// What to print when no usable main model is configured.
pub fn invalidModelText(arena: Allocator, catalog: providers.Catalog, key: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "Invalid model \"{s}\".\nAvailable models:\n", .{if (key.len > 0) key else "auto"});
    for (catalog.providers) |p| for (p.models) |m| try out.print(arena, "  - {s}\n", .{m.display_name});
    try out.appendSlice(arena, "Use -m <provider>/<model> to choose one.\n");
    return out.items;
}

test "providers select: main, routing, parents and overrides" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var warnings: std.ArrayList([]const u8) = .empty;
    const list = try providers.parse(a, try json.parse(a,
        \\{"p":{"baseUrl":"http://h","apiKey":"","models":[{"model":"big"},{"model":"small"},{"model":"sub"}],
        \\ "routing":{"utility":"small","subagent":"sub"}}}
    ), &warnings);
    const s: Selector = .{ .catalog = .{ .providers = list }, .overrides = .{ .preferences = .{ .max_output_tokens = 5 } } };
    const base: c.SelectContext = .{ .purpose = .main, .session_id = "s", .agent_id = null, .turn_index = 0, .main_key = "p/big" };
    const main = try s.choose(a, base);
    try std.testing.expectEqualStrings("big", main.model.id);
    try std.testing.expectEqual(5, main.params.max_output_tokens);
    try std.testing.expectEqual(128_000, (try s.window(a, "p/big")).?);
    const narrow: Selector = .{ .catalog = s.catalog, .overrides = .{ .preferences = .{ .context_window = 4000 } } };
    try std.testing.expectEqual(4000, (try narrow.window(a, "p/big")).?);
    try std.testing.expect(try s.window(a, "p/none") == null);

    const Case = struct { purpose: types.Purpose, want: []const u8, with_parent: bool = true };
    for ([_]Case{
        .{ .purpose = .title, .want = "small" },                        .{ .purpose = .web_fetch, .want = "small" },
        .{ .purpose = .subagent, .want = "sub" },                       .{ .purpose = .compact, .want = "big" },
        .{ .purpose = .subagent, .want = "sub", .with_parent = false },
    }) |case| {
        var ctx = base;
        ctx.purpose = case.purpose;
        if (case.with_parent) ctx.parent = main;
        try std.testing.expectEqualStrings(case.want, (try s.choose(a, ctx)).model.id);
    }
    // Without a parent, compaction and subagents keep the parameters of the
    // main model, but not for another one.
    for ([_]types.Purpose{ .compact, .subagent, .title }, [_]u32{ 5, 32_000, 32_000 }) |purpose, want| {
        var ctx = base;
        ctx.purpose = purpose;
        try std.testing.expectEqual(want, (try s.choose(a, ctx)).params.max_output_tokens);
    }
    var ctx = base;
    ctx.requested_key = "p/none";
    try std.testing.expectError(error.ModelNotFound, s.choose(a, ctx));
    ctx = base;
    ctx.main_key = "";
    try std.testing.expectError(error.NoModelConfigured, s.choose(a, ctx));
    try std.testing.expectEqualStrings(
        "Invalid model \"auto\".\nAvailable models:\n  - big\n  - small\n  - sub\nUse -m <provider>/<model> to choose one.\n",
        try invalidModelText(a, s.catalog, ""),
    );
}
