//! Chooses the model of a request from the configured providers. Pure; the
//! asynchronous part is in `Provider.select`.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const types = @import("types.zig");
const providers = @import("../config/providers.zig");
const settings = @import("../config/settings.zig");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

pub const Selector = struct {
    catalog: providers.Catalog,
    settings: ?settings.Settings = null,
    /// Command-line parameters. They apply to the main conversation, and to
    /// what works for it with the same model.
    overrides: providers.Overrides = .{},

    pub fn choose(s: *const Selector, arena: Allocator, ctx: c.SelectContext) c.SelectError!c.Selection {
        if (ctx.purpose == .subagent) if (ctx.parent) |parent| return s.forAgent(arena, ctx, parent);
        if (ctx.requested_key) |key| {
            const ref = s.catalog.find(key) orelse return error.ModelNotFound;
            return s.selection(arena, ref, ctx);
        }
        if (ctx.purpose == .compact) if (ctx.parent) |parent| {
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

    /// An agent with the model of its parent has all its parameters. With
    /// another one it only keeps the effort. `routing.subagent` has no effect,
    /// as in QC.
    fn forAgent(s: *const Selector, arena: Allocator, ctx: c.SelectContext, parent: c.Selection) c.SelectError!c.Selection {
        const key = ctx.requested_key orelse parent.model.key;
        const own: providers.Preferences = .{ .effort = if (ctx.effort) |text| providers.effortOrBudget(text) else null, .temperature = ctx.temperature };
        if (std.mem.eql(u8, key, parent.model.key)) {
            var out = parent;
            if (own.effort) |e| {
                out.params.effort = e;
                if (e != .none) if (out.params.thinking) |t| if (t == .disabled) {
                    out.params.thinking = null;
                };
            }
            if (own.temperature) |t| out.params.temperature = t;
            return out;
        }
        const ref = s.catalog.find(key) orelse return error.ModelNotFound;
        const stored: providers.Preferences = if (s.settings) |st| try providers.preferencesFor(arena, st, key) else .{};
        const inherited: providers.Preferences = .{
            .max_output_tokens = stored.max_output_tokens,
            .effort = if (ref.model.supportsThinking()) parent.params.effort else null,
        };
        return .{ .provider = ref.provider, .model = ref.model, .params = providers.resolveParams(ref.model, inherited.merge(own)) };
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
        const for_main = ctx.agent_id == null and (ctx.purpose == .main or (inherits(ctx.purpose) and std.mem.eql(u8, ref.model.key, ctx.main_key)));
        if (for_main) {
            if (s.overrides.reset_effort) prefs.effort = null;
            if (s.overrides.reset_thinking) prefs.thinking = null;
            prefs = prefs.merge(s.overrides.preferences);
        }
        if (ctx.effort) |text| if (providers.effortOrBudget(text)) |e| {
            prefs = prefs.merge(.{ .effort = e });
        };
        if (ctx.temperature) |t| prefs.temperature = t;
        return .{ .provider = ref.provider, .model = ref.model, .params = providers.resolveParams(ref.model, prefs) };
    }
};

fn inherits(purpose: types.Purpose) bool {
    return purpose == .compact or purpose == .subagent;
}

fn routed(r: providers.Routing, purpose: types.Purpose) ?[]const u8 {
    return switch (purpose) {
        .main, .subagent => null,
        .compact => r.compact,
        .title => r.session_title orelse r.utility,
        .web_fetch, .hook_prompt => r.utility,
    };
}

const max_list_key_width = 40;

/// What `--list-models` prints, matching QC `cli/src/utils/modelList.ts`.
/// Returns null when no models are configured.
pub fn modelListText(arena: Allocator, catalog: providers.Catalog) Allocator.Error!?[]const u8 {
    var count: usize = 0;
    for (catalog.providers) |p| count += p.models.len;
    if (count == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "MODEL\n");
    for (catalog.providers) |p| for (p.models) |m| {
        const name = if (m.display_name.len > 0) m.display_name else m.key;
        if (std.mem.eql(u8, name, m.key)) {
            try out.print(arena, "{s}\n", .{name});
        } else if (util.utf16Len(m.key) <= max_list_key_width) {
            try out.print(arena, "{s} ({s})\n", .{ name, m.key });
        } else {
            try out.print(arena, "{s} ({s}…)\n", .{ name, util.truncateUtf16(m.key, max_list_key_width - 1) });
        }
    };
    return out.items;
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
        .{ .purpose = .subagent, .want = "big" },                       .{ .purpose = .compact, .want = "big" },
        .{ .purpose = .subagent, .want = "big", .with_parent = false },
    }) |case| {
        var ctx = base;
        ctx.purpose = case.purpose;
        if (case.with_parent) ctx.parent = main;
        try std.testing.expectEqualStrings(case.want, (try s.choose(a, ctx)).model.id);
    }
    // Without a parent, compaction and subagents keep the parameters of the
    // main model, but not for another one.
    for ([_]types.Purpose{ .compact, .subagent, .title }, [_]u32{ 5, 5, 32_000 }) |purpose, want| {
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

test "providers select: subagent parameters" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const thinks = .{ .thinking_modes = &.{providers.ThinkingMode.enabled}, .efforts = &.{ .low, .medium, .high } };
    const models = [_]providers.ModelInfo{
        .{ .id = "big", .key = "p/big", .display_name = "Big", .thinking_modes = thinks.thinking_modes, .efforts = thinks.efforts },
        .{ .id = "other", .key = "p/other", .display_name = "Other", .thinking_modes = thinks.thinking_modes, .efforts = thinks.efforts },
        .{ .id = "plain", .key = "p/plain", .display_name = "Plain" },
    };
    const list = [_]providers.ProviderConfig{.{ .id = "p", .base_url = "", .api_key = "", .protocol = .chat, .auth = .bearer, .default_model = "big", .models = &models, .routing = .{ .subagent = "plain" } }};
    // Command-line parameters reach the main conversation only.
    const s: Selector = .{ .catalog = .{ .providers = &list }, .overrides = .{ .preferences = .{ .max_output_tokens = 5, .effort = .high, .top_k = 3 } } };
    const main = try s.choose(a, .{ .purpose = .main, .session_id = "s", .agent_id = null, .turn_index = 0, .main_key = "p/big" });
    const base: c.SelectContext = .{ .purpose = .subagent, .session_id = "s", .agent_id = "a1", .turn_index = 0, .main_key = "p/big", .parent = main };
    const same = try s.choose(a, base);
    try std.testing.expectEqualStrings("p/big", same.model.key);
    try std.testing.expect(same.params.max_output_tokens == 5 and same.params.effort == .high and same.params.top_k.? == 3);

    var ctx = base;
    ctx.requested_key = "p/other";
    ctx.main_key = "p/other";
    const other = try s.choose(a, ctx);
    try std.testing.expect(other.params.max_output_tokens == 32_000 and other.params.effort == .high and other.params.top_k == null);
    ctx.purpose = .compact;
    ctx.requested_key = null;
    ctx.parent = null;
    try std.testing.expectEqual(32_000, (try s.choose(a, ctx)).params.max_output_tokens);

    const Case = struct { text: []const u8, want: providers.Effort };
    for ([_]Case{ .{ .text = "low", .want = .low }, .{ .text = "1024", .want = .low }, .{ .text = "1025", .want = .medium }, .{ .text = "8193", .want = .high }, .{ .text = "24577", .want = .xhigh }, .{ .text = "49153", .want = .max }, .{ .text = "bogus", .want = .high } }) |x| {
        ctx = base;
        ctx.effort = x.text;
        ctx.temperature = 0.5;
        const got = try s.choose(a, ctx);
        try std.testing.expect(got.params.effort == x.want and got.params.temperature.? == 0.5);
    }
    ctx = base;
    ctx.requested_key = "p/plain";
    try std.testing.expectEqual(.none, (try s.choose(a, ctx)).params.effort.?);
    ctx.requested_key = "p/none"; // never the parent's instead
    try std.testing.expectError(error.ModelNotFound, s.choose(a, ctx));

    const copy = try other.clone(a);
    try std.testing.expect(copy.model != other.model and copy.model == copy.provider.findModel("other").?);
}

test "providers select: modelListText formatting and truncation" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try modelListText(a, .{}) == null);

    const long_key = "provider/very-long-model-identifier-exceeding-40-chars";
    const models = [_]providers.ModelInfo{
        .{ .id = "qwen4-max", .key = "bailian/qwen4-max", .display_name = "qwen4-max" },
        .{ .id = "same", .key = "p/same", .display_name = "p/same" },
        .{ .id = "long", .key = long_key, .display_name = "Long Model" },
    };
    const list = [_]providers.ProviderConfig{.{
        .id = "bailian",
        .base_url = "https://example.com",
        .api_key = "k",
        .protocol = .chat,
        .auth = .bearer,
        .default_model = "qwen4-max",
        .models = &models,
    }};
    const got = (try modelListText(a, .{ .providers = &list })).?;
    try std.testing.expectEqualStrings(
        "MODEL\nqwen4-max (bailian/qwen4-max)\np/same\nLong Model (provider/very-long-model-identifier-exc…)\n",
        got,
    );
}
