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
    /// Session-scoped runtime-config restored from a resumed transcript,
    /// applied only when selecting `resumed_model_key` (above `settings`,
    /// below CLI `overrides`).
    resumed_model_key: ?[]const u8 = null,
    resumed: providers.RuntimeConfig = .{},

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

    /// Effective main-conversation preferences for `key` (settings overlaid
    /// with any restored session `runtime-config` and CLI `overrides`), used
    /// both for request selection and for writing `runtime-config` records.
    pub fn effectivePreferences(s: *const Selector, arena: Allocator, key: []const u8) Allocator.Error!providers.Preferences {
        const model: ?*const providers.ModelInfo = if (s.catalog.find(key)) |ref| ref.model else null;
        return s.mainPreferences(arena, key, model);
    }

    fn mainPreferences(s: *const Selector, arena: Allocator, key: []const u8, model: ?*const providers.ModelInfo) Allocator.Error!providers.Preferences {
        var prefs: providers.Preferences = if (s.settings) |st| try providers.preferencesFor(arena, st, key) else .{};
        if (s.resumed_model_key) |rk| if (std.mem.eql(u8, rk, key) and s.resumed.hasAnyOverride()) {
            applyRuntimeConfig(&prefs, s.resumed, s.overrides, model);
        };
        if (s.overrides.reset_effort) prefs.effort = null;
        if (s.overrides.reset_thinking) prefs.thinking = null;
        return prefs.merge(s.overrides.preferences);
    }

    fn selection(s: *const Selector, arena: Allocator, ref: providers.Ref, ctx: c.SelectContext) Allocator.Error!c.Selection {
        const for_main = ctx.agent_id == null and (ctx.purpose == .main or (inherits(ctx.purpose) and std.mem.eql(u8, ref.model.key, ctx.main_key)));
        var prefs: providers.Preferences = if (for_main)
            try s.mainPreferences(arena, ref.model.key, ref.model)
        else if (s.settings) |st|
            try providers.preferencesFor(arena, st, ref.model.key)
        else
            .{};
        if (ctx.effort) |text| if (providers.effortOrBudget(text)) |e| {
            prefs = prefs.merge(.{ .effort = e });
        };
        if (ctx.temperature) |t| prefs.temperature = t;
        return .{ .provider = ref.provider, .model = ref.model, .params = providers.resolveParams(ref.model, prefs) };
    }
};

/// Applies resumed `runtime-config` fields in QC order (`generation`, then
/// `reasoningEffort`, then `contextWindow`), respecting CLI overrides and
/// skipping values unsupported by `model`.
fn applyRuntimeConfig(
    prefs: *providers.Preferences,
    rc: providers.RuntimeConfig,
    cli: providers.Overrides,
    model: ?*const providers.ModelInfo,
) void {
    const cli_reasoning = cli.hasReasoningOverride();
    switch (rc.generation) {
        .absent => {},
        .cleared => {
            prefs.temperature = null;
            prefs.top_p = null;
            prefs.top_k = null;
            prefs.max_output_tokens = null;
            if (!cli_reasoning) {
                prefs.effort = null;
                prefs.thinking = null;
                prefs.preserve = null;
            }
        },
        .set => |g| {
            prefs.temperature = g.temperature;
            prefs.top_p = g.top_p;
            prefs.top_k = if (g.top_k) |k| @floatFromInt(k) else null;
            prefs.max_output_tokens = g.max_output_tokens;
            if (!cli_reasoning) {
                prefs.preserve = g.preserve;
                const supports_thinking = model == null or model.?.supportsThinking();
                prefs.thinking = if (g.thinking) |t|
                    (if (t == .disabled or supports_thinking) t else null)
                else if (g.reasoning_enabled == false)
                    .disabled
                else
                    null;
                const g_effort: ?providers.Effort = if (g.effort) |e|
                    e
                else if (g.reasoning_enabled == false or (prefs.thinking != null and prefs.thinking.? == .disabled))
                    .none
                else
                    null;
                if (g_effort) |e| {
                    if (effortSupported(model, e)) prefs.effort = e;
                } else {
                    prefs.effort = null;
                }
            }
        },
    }
    if (!cli_reasoning) switch (rc.reasoning_effort) {
        .absent => {},
        .cleared => prefs.effort = null,
        .set => |e| if (effortSupported(model, e)) {
            prefs.effort = e;
        },
    };
    if (cli.preferences.context_window == null) switch (rc.context_window) {
        .absent => {},
        .cleared => prefs.context_window = null,
        .set => |w| if (model == null or w <= model.?.context_window) {
            prefs.context_window = w;
        },
    };
}

fn effortSupported(model: ?*const providers.ModelInfo, effort: providers.Effort) bool {
    const m = model orelse return true;
    if (effort == .none) return true;
    if (!m.supportsThinking()) return false;
    if (m.efforts.len == 0) return true;
    return std.mem.findScalar(providers.Effort, m.efforts, effort) != null;
}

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
    for ([_]types.Purpose{ .compact, .subagent, .title }, [_]u32{ 5, 5, 64_000 }) |purpose, want| {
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
    try std.testing.expect(other.params.max_output_tokens == 64_000 and other.params.effort == .high and other.params.top_k == null);
    ctx.purpose = .compact;
    ctx.requested_key = null;
    ctx.parent = null;
    try std.testing.expectEqual(64_000, (try s.choose(a, ctx)).params.max_output_tokens);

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

test "providers select: restored runtime-config precedence, clearing, and bounds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const models = [_]providers.ModelInfo{
        .{
            .id = "m1",
            .key = "p/m1",
            .display_name = "m1",
            .context_window = 200_000,
            .thinking_modes = &.{.enabled},
            .efforts = &.{ .low, .medium, .high },
        },
        .{ .id = "m2", .key = "p/m2", .display_name = "m2", .context_window = 128_000 },
    };
    const list = [_]providers.ProviderConfig{.{
        .id = "p",
        .base_url = "http://h",
        .api_key = "k",
        .protocol = .chat,
        .auth = .bearer,
        .default_model = "m1",
        .models = &models,
    }};
    const st: settings.Settings = .{
        .merged = try json.parse(a,
            \\{"model":{"preferences":{"p/m1":{"temperature":0.2,"contextWindow":128000,"reasoning":{"effort":"medium"}}}}}
        ),
        .layers = .initFill(json.emptyObject()),
        .warnings = &.{},
    };
    const base_ctx: c.SelectContext = .{ .purpose = .main, .session_id = "s", .agent_id = null, .turn_index = 0, .main_key = "p/m1" };

    // Restores generation, reasoningEffort, and contextWindow over settings.
    const restored_sel: Selector = .{
        .catalog = .{ .providers = &list },
        .settings = st,
        .resumed_model_key = "p/m1",
        .resumed = .{
            .model = "p/m1",
            .generation = .{ .set = .{ .temperature = 0.6, .top_k = 40, .max_output_tokens = 4096, .effort = .low, .preserve = false } },
            .reasoning_effort = .{ .set = .high },
            .context_window = .{ .set = 180_000 },
        },
    };
    const r1 = try restored_sel.choose(a, base_ctx);
    try std.testing.expectEqual(@as(f64, 0.6), r1.params.temperature.?);
    try std.testing.expectEqual(@as(f64, 40), r1.params.top_k.?);
    try std.testing.expectEqual(@as(u32, 4096), r1.params.max_output_tokens);
    try std.testing.expectEqual(providers.Effort.high, r1.params.effort.?);
    try std.testing.expectEqual(false, r1.params.preserve.?);
    try std.testing.expectEqual(@as(u32, 180_000), r1.params.context_window);

    // Explicit null clears settings values; generation: null leaves contextWindow untouched.
    const clear_gen_only: Selector = .{
        .catalog = .{ .providers = &list },
        .settings = st,
        .resumed_model_key = "p/m1",
        .resumed = .{ .generation = .cleared },
    };
    const p_cleared = try clear_gen_only.effectivePreferences(a, "p/m1");
    try std.testing.expect(p_cleared.temperature == null);
    try std.testing.expect(p_cleared.effort == null);
    try std.testing.expectEqual(@as(u32, 128_000), p_cleared.context_window.?);

    const clear_ctx: Selector = .{
        .catalog = .{ .providers = &list },
        .settings = st,
        .resumed_model_key = "p/m1",
        .resumed = .{ .context_window = .cleared },
    };
    try std.testing.expect((try clear_ctx.effectivePreferences(a, "p/m1")).context_window == null);
    try std.testing.expectEqual(@as(u32, 200_000), (try clear_ctx.choose(a, base_ctx)).params.context_window);

    // CLI reasoning override wins over transcript reasoning while still restoring sampling fields.
    const cli_wins: Selector = .{
        .catalog = .{ .providers = &list },
        .settings = st,
        .overrides = .{ .preferences = .{ .effort = .low } },
        .resumed_model_key = "p/m1",
        .resumed = .{
            .generation = .{ .set = .{ .temperature = 0.7, .effort = .high, .thinking = .{ .enabled = 2048 } } },
            .reasoning_effort = .{ .set = .high },
            .context_window = .{ .set = 160_000 },
        },
    };
    const p_cli = try cli_wins.effectivePreferences(a, "p/m1");
    try std.testing.expectEqual(providers.Effort.low, p_cli.effort.?);
    try std.testing.expect(p_cli.thinking == null);
    try std.testing.expectEqual(@as(f64, 0.7), p_cli.temperature.?);
    try std.testing.expectEqual(@as(u32, 160_000), p_cli.context_window.?);

    // Unsupported effort or contextWindow is skipped without failing, and
    // selecting a different model ignores resumed runtime-config.
    const out_of_bounds: Selector = .{
        .catalog = .{ .providers = &list },
        .settings = st,
        .resumed_model_key = "p/m1",
        .resumed = .{
            .reasoning_effort = .{ .set = .max },
            .context_window = .{ .set = 500_000 },
        },
    };
    const p_oob = try out_of_bounds.effectivePreferences(a, "p/m1");
    try std.testing.expectEqual(providers.Effort.medium, p_oob.effort.?);
    try std.testing.expectEqual(@as(u32, 128_000), p_oob.context_window.?);

    const other_prefs = try restored_sel.effectivePreferences(a, "p/m2");
    try std.testing.expect(other_prefs.temperature == null and other_prefs.context_window == null);

    // Restoring `thinking: disabled` alongside an effort keeps thinking disabled.
    const disabled_with_effort: Selector = .{
        .catalog = .{ .providers = &list },
        .settings = st,
        .resumed_model_key = "p/m1",
        .resumed = .{
            .generation = .{ .set = .{ .thinking = .disabled, .effort = .high } },
            .reasoning_effort = .{ .set = .high },
        },
    };
    const r_dis = try disabled_with_effort.choose(a, base_ctx);
    try std.testing.expect(r_dis.params.thinkingDisabled());
    try std.testing.expectEqual(providers.Thinking.disabled, r_dis.params.thinking.?);

    // Unsupported generation effort preserves settings effort; unsupported
    // thinking mode on a non-thinking model is not carried into effectivePreferences.
    const bad_gen_effort: Selector = .{
        .catalog = .{ .providers = &list },
        .settings = st,
        .resumed_model_key = "p/m1",
        .resumed = .{ .generation = .{ .set = .{ .effort = .max } } },
    };
    try std.testing.expectEqual(providers.Effort.medium, (try bad_gen_effort.effectivePreferences(a, "p/m1")).effort.?);

    const non_thinking_gen: Selector = .{
        .catalog = .{ .providers = &list },
        .resumed_model_key = "p/m2",
        .resumed = .{ .generation = .{ .set = .{ .thinking = .{ .enabled = 2048 } } } },
    };
    try std.testing.expect((try non_thinking_gen.effectivePreferences(a, "p/m2")).thinking == null);
}
