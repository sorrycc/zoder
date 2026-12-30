//! `settings.providers`: parsing, validation, built-in models, and generation
//! parameters. Rules and messages follow QC `provider/custom/parser.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const env_mod = @import("env.zig");
const settings_mod = @import("settings.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Value = json.Value;

pub const default_context_window = 128_000;
pub const default_max_output_tokens = 64_000;
const implicit_alibaba_context_window = 200_000;
const default_first_payload_timeout_ms = 180_000;
const default_stream_idle_timeout_ms = 300_000;
/// JavaScript's largest exact integer; larger settings are rejected.
const max_safe_integer = (1 << 53) - 1;

pub const Protocol = enum { chat, messages, responses, gemini };
pub const AuthType = enum { bearer, @"api-key", @"google-api-key" };
pub const Effort = enum { none, low, medium, high, xhigh, max };
pub const ThinkingMode = enum { enabled, adaptive };
pub const Thinking = union(enum) { adaptive, disabled, enabled: u32 };
pub const CacheTtl = enum { @"5m", @"1h" };

pub const ModelInfo = struct {
    id: []const u8,
    /// "provider/model"
    key: []const u8,
    display_name: []const u8,
    context_window: u32 = default_context_window,
    max_output_tokens: ?u32 = null,
    cache_control: bool = false,
    /// Accepts pictures.
    vision: bool = false,
    thinking_modes: []const ThinkingMode = &.{},
    efforts: []const Effort = &.{},

    pub fn supportsThinking(m: *const ModelInfo) bool {
        return m.thinking_modes.len > 0;
    }
};

pub const Routing = struct {
    utility: ?[]const u8 = null,
    session_title: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    compact: ?[]const u8 = null,
    subagent: ?[]const u8 = null,
};

pub const ProviderConfig = struct {
    id: []const u8,
    base_url: []const u8,
    api_key: []const u8,
    protocol: Protocol,
    auth: AuthType,
    default_model: []const u8,
    models: []const ModelInfo,
    routing: Routing = .{},
    first_payload_timeout_ms: u32 = default_first_payload_timeout_ms,
    /// 0 disables the limit; settings cannot do that.
    stream_idle_timeout_ms: u32 = default_stream_idle_timeout_ms,
    /// null when `anthropic.cache.mode` is off.
    cache_ttl: ?CacheTtl = .@"5m",

    pub fn findModel(p: *const ProviderConfig, id: []const u8) ?*const ModelInfo {
        for (p.models) |*m| if (std.mem.eql(u8, m.id, id)) return m;
        return null;
    }

    /// The prompt-cache breakpoint lifetime for `m`, or null for none.
    pub fn promptCache(p: *const ProviderConfig, m: *const ModelInfo) ?CacheTtl {
        if (p.protocol == .messages) return p.cache_ttl;
        return if (m.cache_control) .@"5m" else null;
    }
};

pub const Ref = struct { provider: *const ProviderConfig, model: *const ModelInfo };

pub const Catalog = struct {
    providers: []const ProviderConfig = &.{},

    /// Splits `key` at its first slash; model ids may contain more.
    pub fn find(c: Catalog, key: []const u8) ?Ref {
        const slash = std.mem.findScalar(u8, key, '/') orelse return null;
        for (c.providers) |*p| if (std.mem.eql(u8, p.id, key[0..slash])) {
            return .{ .provider = p, .model = p.findModel(key[slash + 1 ..]) orelse return null };
        };
        return null;
    }
};

// ---- generation parameters --------------------------------------------------

/// Settings of `model.preferences[key]`, or of the command line. null: not set.
pub const Preferences = struct {
    effort: ?Effort = null,
    thinking: ?Thinking = null,
    preserve: ?bool = null,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    top_k: ?f64 = null,
    stop: []const []const u8 = &.{},

    /// `over` wins field by field.
    pub fn merge(base: Preferences, over: Preferences) Preferences {
        var out = base;
        inline for (comptime std.meta.fieldNames(Preferences)) |name| {
            if (comptime std.mem.eql(u8, name, "stop")) {
                if (over.stop.len > 0) out.stop = over.stop;
            } else if (@field(over, name)) |v| @field(out, name) = v;
        }
        // An explicit effort turns thinking back on.
        if (over.effort != null and over.effort.? != .none and over.thinking == null) {
            if (base.thinking) |t| if (t == .disabled) {
                out.thinking = null;
            };
        }
        return out;
    }
};

/// Command-line parameters, applied over the stored preferences of the main model.
pub const Overrides = struct {
    preferences: Preferences = .{},
    /// `--reasoning-effort auto` drops the stored effort.
    reset_effort: bool = false,
    /// `--thinking auto` drops the stored thinking mode.
    reset_thinking: bool = false,

    pub fn hasReasoningOverride(o: Overrides) bool {
        return o.reset_effort or o.reset_thinking or o.preferences.effort != null or o.preferences.thinking != null;
    }
};

/// Three-state value for persisted `runtime-config` fields: absent (omitted or
/// invalid), explicitly cleared (`null`), or set to a normalized value.
pub fn TriState(comptime T: type) type {
    return union(enum) {
        absent,
        cleared,
        set: T,
    };
}

/// Normalized `LlmGenerationConfig` carried in transcript `runtime-config`
/// records, matching QC `config/generation-config.ts`.
pub const GenerationConfig = struct {
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    top_k: ?u32 = null,
    max_output_tokens: ?u32 = null,
    effort: ?Effort = null,
    thinking: ?Thinking = null,
    /// `reasoning.enabled` when no explicit `thinking` block was given.
    reasoning_enabled: ?bool = null,
    preserve: ?bool = null,

    pub fn isEmpty(g: GenerationConfig) bool {
        return g.temperature == null and g.top_p == null and g.top_k == null and
            g.max_output_tokens == null and g.effort == null and g.thinking == null and
            g.reasoning_enabled == null and g.preserve == null;
    }
};

/// Persisted `runtime-config` payload matching QC `RuntimeConfigEntry`.
pub const RuntimeConfig = struct {
    model: ?[]const u8 = null,
    reasoning_effort: TriState(Effort) = .absent,
    context_window: TriState(u32) = .absent,
    generation: TriState(GenerationConfig) = .absent,

    pub fn hasAnyOverride(rc: RuntimeConfig) bool {
        return rc.reasoning_effort != .absent or rc.context_window != .absent or rc.generation != .absent;
    }
};

/// Resolved parameters of one request.
pub const GenParams = struct {
    effort: ?Effort = null,
    thinking: ?Thinking = null,
    preserve: ?bool = null,
    context_window: u32 = default_context_window,
    max_output_tokens: u32 = default_max_output_tokens,
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    top_k: ?f64 = null,
    stop: []const []const u8 = &.{},

    pub fn thinkingDisabled(p: GenParams) bool {
        if (p.effort) |e| if (e == .none) return true;
        return if (p.thinking) |t| t == .disabled else false;
    }
};

pub fn resolveParams(model: *const ModelInfo, prefs: Preferences) GenParams {
    const supported = model.supportsThinking();
    const fallback: ?Effort = if (!supported)
        .none
    else if (std.mem.findScalar(Effort, model.efforts, .medium) != null) .medium else null;
    const window = if (prefs.context_window) |w| (if (w <= model.context_window) w else model.context_window) else model.context_window;
    return .{
        .effort = prefs.effort orelse fallback,
        .thinking = if (supported) prefs.thinking else null,
        .preserve = prefs.preserve,
        .context_window = window,
        .max_output_tokens = prefs.max_output_tokens orelse model.max_output_tokens orelse default_max_output_tokens,
        .temperature = prefs.temperature,
        .top_p = prefs.top_p,
        .top_k = prefs.top_k,
        .stop = prefs.stop,
    };
}

pub fn parseEffort(text: []const u8) ?Effort {
    const s = util.trimSpace(text);
    if (std.ascii.eqlIgnoreCase(s, "disabled") or std.ascii.eqlIgnoreCase(s, "off")) return .none;
    inline for (std.enums.values(Effort)) |e| if (std.ascii.eqlIgnoreCase(s, @tagName(e))) return e;
    return null;
}

/// Agents and skills may also name a number of thinking tokens. Requests carry
/// the level it falls into, as in QC `config/model-values.ts`.
pub fn effortOrBudget(text: []const u8) ?Effort {
    if (parseEffort(text)) |e| return e;
    const budget = std.fmt.parseInt(u64, util.trimSpace(text), 10) catch return null;
    return if (budget == 0) null else effortOfBudget(budget);
}

pub fn effortOfBudget(budget: u64) Effort {
    if (budget == 0) return .none;
    if (budget <= 1024) return .low;
    if (budget <= 8192) return .medium;
    if (budget <= 24576) return .high;
    return if (budget <= 49152) .xhigh else .max;
}

/// Reads one `model.preferences` entry; unusable fields are ignored.
pub fn parsePreferences(arena: Allocator, v: Value) Allocator.Error!Preferences {
    var out: Preferences = .{
        .context_window = positiveInt(json.get(v, "contextWindow")),
        .max_output_tokens = positiveInt(json.get(v, "maxTokens")),
        .temperature = number(json.get(v, "temperature")),
        .top_p = number(json.get(v, "topP")),
        .top_k = number(json.get(v, "topK")),
    };
    if (json.get(v, "stop")) |raw| if (try stringList(arena, raw)) |list| {
        out.stop = list;
    };
    const r = json.get(v, "reasoning") orelse return out;
    const effort = if (json.get(r, "effort")) |e| (if (json.asStr(e)) |s| parseEffort(s) else null) else null;
    const enabled = boolean(json.get(r, "enabled"));
    const budget = positiveInt(json.get(r, "budgetTokens"));
    out.preserve = boolean(json.get(r, "preserve"));
    if (json.get(r, "thinking")) |t| {
        const kind = json.str(t, "type");
        if (std.mem.eql(u8, kind, "adaptive")) out.thinking = .adaptive;
        if (std.mem.eql(u8, kind, "disabled")) out.thinking = .disabled;
        if (std.mem.eql(u8, kind, "enabled")) if (positiveInt(json.get(t, "budgetTokens"))) |b| {
            out.thinking = .{ .enabled = b };
        };
    }
    var off = if (out.thinking) |t| t == .disabled else false;
    if (out.thinking == null) {
        if (enabled == false or effort == .none) off = true else if (budget) |b| out.thinking = .{ .enabled = b };
    }
    if (effort != null and effort != .none) out.effort = effort else if (off) out.effort = .none;
    return out;
}

/// The preferences stored for `key`, merged over all settings layers.
pub fn preferencesFor(arena: Allocator, s: settings_mod.Settings, key: []const u8) Allocator.Error!Preferences {
    return parsePreferences(arena, s.get(&.{ "model", "preferences", key }) orelse return .{});
}

/// Validates and normalizes a raw `LlmGenerationConfig` JSON value, matching QC
/// `normalizeLlmGenerationConfig`. Returns null when nothing usable remains.
pub fn parseGeneration(v: Value) ?GenerationConfig {
    if (v != .object) return null;
    var out: GenerationConfig = .{
        .top_k = positiveInt(json.get(v, "topK")),
        .max_output_tokens = positiveInt(json.get(v, "maxTokens")),
    };
    if (number(json.get(v, "temperature"))) |t| if (t >= 0) {
        out.temperature = t;
    };
    if (number(json.get(v, "topP"))) |p| if (p >= 0 and p <= 1) {
        out.top_p = p;
    };
    if (json.get(v, "reasoning")) |r| if (r == .object) {
        const effort = if (json.get(r, "effort")) |e| (if (json.asStr(e)) |s| parseEffort(s) else null) else null;
        const enabled = boolean(json.get(r, "enabled"));
        const budget = positiveInt(json.get(r, "budgetTokens"));
        out.preserve = boolean(json.get(r, "preserve"));
        if (json.get(r, "thinking")) |t| if (t == .object) {
            const kind = json.str(t, "type");
            if (std.mem.eql(u8, kind, "adaptive")) out.thinking = .adaptive;
            if (std.mem.eql(u8, kind, "disabled")) out.thinking = .disabled;
            if (std.mem.eql(u8, kind, "enabled")) if (positiveInt(json.get(t, "budgetTokens"))) |b| {
                out.thinking = .{ .enabled = b };
            };
        };
        if (out.thinking == null) {
            if (enabled == false or effort == .none) {
                out.reasoning_enabled = false;
            } else if (budget) |b| {
                out.thinking = .{ .enabled = b };
            } else if (enabled == true) {
                out.reasoning_enabled = true;
            }
        }
        if (effort != null and effort != .none) out.effort = effort;
    };
    return if (out.isEmpty()) null else out;
}

/// Parses one `runtime-config` JSONL record into a `RuntimeConfig` with
/// three-state fields matching QC `RuntimeConfigEntry` and `resumeModel.ts`.
pub fn parseRuntimeConfig(v: Value) RuntimeConfig {
    var out: RuntimeConfig = .{ .model = readString(v, "model") };
    if (json.get(v, "reasoningEffort")) |raw| {
        if (raw == .null) {
            out.reasoning_effort = .cleared;
        } else if (json.asStr(raw)) |s| if (parseEffort(s)) |e| {
            out.reasoning_effort = .{ .set = e };
        };
    }
    if (json.get(v, "contextWindow")) |raw| {
        if (raw == .null) {
            out.context_window = .cleared;
        } else if (positiveInt(raw)) |w| {
            out.context_window = .{ .set = w };
        }
    }
    if (json.get(v, "generation")) |raw| {
        if (raw == .null) {
            out.generation = .cleared;
        } else if (parseGeneration(raw)) |g| {
            out.generation = .{ .set = g };
        }
    }
    return out;
}

/// Serializes effective `Preferences` into a QC `LlmGenerationConfig` JSON
/// object, or `.null` when no generation fields are configured.
pub fn generationToJson(arena: Allocator, prefs: Preferences) Allocator.Error!Value {
    var out = json.emptyObject();
    if (prefs.temperature) |t| if (std.math.isFinite(t) and t >= 0) try json.put(arena, &out, "temperature", .{ .float = t });
    if (prefs.top_p) |p| if (std.math.isFinite(p) and p >= 0 and p <= 1) try json.put(arena, &out, "topP", .{ .float = p });
    if (prefs.top_k) |k| if (std.math.isFinite(k) and k == @trunc(k) and k > 0 and k <= max_safe_integer) {
        try json.put(arena, &out, "topK", .{ .integer = @intFromFloat(k) });
    };
    if (prefs.max_output_tokens) |m| if (m > 0) try json.put(arena, &out, "maxTokens", .{ .integer = m });

    var reasoning = json.emptyObject();
    if (prefs.thinking) |t| switch (t) {
        .adaptive => try json.put(arena, &reasoning, "thinking", try json.object(arena, .{ .type = "adaptive" })),
        .disabled => try json.put(arena, &reasoning, "thinking", try json.object(arena, .{ .type = "disabled" })),
        .enabled => |b| if (b > 0) try json.put(arena, &reasoning, "thinking", try json.object(arena, .{ .type = "enabled", .budgetTokens = b })),
    } else if (prefs.effort == .none) {
        try json.put(arena, &reasoning, "enabled", .{ .bool = false });
    }
    if (prefs.effort) |e| if (e != .none) try json.put(arena, &reasoning, "effort", .{ .string = @tagName(e) });
    if (prefs.preserve) |p| try json.put(arena, &reasoning, "preserve", .{ .bool = p });
    if (reasoning.object.count() > 0) try json.put(arena, &out, "reasoning", reasoning);

    return if (out.object.count() > 0) out else .null;
}

// ---- parsing ----------------------------------------------------------------

/// Parses the providers of every layer. Only the user and `--settings` layers
/// may read environment variables: a repository must not be able to send the
/// user's keys to its own `baseUrl`. For the same reason only `trusted`, the
/// variables that do not come from the `.env` of a project, count in `baseUrl`.
/// `warnings` receives one line per problem.
pub fn load(arena: Allocator, env: *const Environ.Map, trusted: *const Environ.Map, s: settings_mod.Settings, warnings: *std.ArrayList([]const u8)) Allocator.Error!Catalog {
    var project = json.emptyObject();
    for ([_]settings_mod.Layer{ .project, .local }) |layer| {
        const block = json.get(s.layers.get(layer), "providers") orelse continue;
        if (block != .object) continue;
        var it = block.object.iterator();
        while (it.next()) |e| try project.object.put(arena, e.key_ptr.*, e.value_ptr.*);
    }
    const user = try expandProviders(arena, env, trusted, json.get(s.layers.get(.user), "providers") orelse .null);
    const flag = try mergeFlagProviders(arena, user, try expandProviders(arena, env, trusted, json.get(s.layers.get(.flag), "providers") orelse .null));
    const blocks = [_]Value{ user, project, flag };
    var out: std.ArrayList(ProviderConfig) = .empty;
    for (blocks) |block| {
        for (try parse(arena, block, warnings)) |p| {
            for (out.items) |*existing| {
                if (std.mem.eql(u8, existing.id, p.id)) {
                    existing.* = p;
                    break;
                }
            } else try out.append(arena, p);
        }
    }
    return .{ .providers = out.items };
}

/// Merges `--settings` provider overrides onto matching user providers so
/// flags can toggle fields like `models[].capabilities.vision` without copying
/// `baseUrl` or `apiKey`. Credentials (`apiKey`, `headers`) are never inherited
/// when `--settings` points the provider at a different `baseUrl`.
fn mergeFlagProviders(arena: Allocator, user: Value, flag: Value) Allocator.Error!Value {
    if (user != .object or flag != .object) return flag;
    var out = json.emptyObject();
    var it = flag.object.iterator();
    while (it.next()) |e| {
        const base = json.get(user, e.key_ptr.*) orelse .null;
        if (base == .object and e.value_ptr.* == .object) {
            var merged = try json.shallowCopy(arena, base);
            const base_url = json.asStr(json.get(base, "baseUrl") orelse .null);
            const flag_url = json.asStr(json.get(e.value_ptr.*, "baseUrl") orelse .null);
            if (flag_url != null and (base_url == null or !std.mem.eql(u8, base_url.?, flag_url.?))) {
                _ = merged.object.orderedRemove("apiKey");
                _ = merged.object.orderedRemove("headers");
            }
            var fit = e.value_ptr.object.iterator();
            while (fit.next()) |f| {
                if (std.mem.eql(u8, f.key_ptr.*, "models") and f.value_ptr.* == .array) {
                    if (json.get(base, "models")) |bm| if (bm == .array) {
                        try json.put(arena, &merged, "models", try mergeModelArrays(arena, bm.array.items, f.value_ptr.array.items));
                        continue;
                    };
                }
                try json.put(arena, &merged, f.key_ptr.*, f.value_ptr.*);
            }
            try json.put(arena, &out, e.key_ptr.*, merged);
        } else try json.put(arena, &out, e.key_ptr.*, e.value_ptr.*);
    }
    return out;
}

fn mergeModelArrays(arena: Allocator, base_models: []const Value, flag_models: []const Value) Allocator.Error!Value {
    var out = json.emptyArray(arena);
    for (base_models) |m| try json.push(&out, m);
    for (flag_models) |fm| {
        const id = if (fm == .object) json.str(fm, "model") else "";
        const existing = if (id.len > 0) blk: {
            for (out.array.items, 0..) |bm, idx| {
                if (bm == .object and std.mem.eql(u8, json.str(bm, "model"), id)) break :blk idx;
            }
            break :blk null;
        } else null;
        if (existing) |idx| {
            var merged = try json.shallowCopy(arena, out.array.items[idx]);
            var it = fm.object.iterator();
            while (it.next()) |f| {
                if (std.mem.eql(u8, f.key_ptr.*, "capabilities") and f.value_ptr.* == .object) {
                    if (json.get(out.array.items[idx], "capabilities")) |bc| if (bc == .object) {
                        var caps = try json.shallowCopy(arena, bc);
                        var cit = f.value_ptr.object.iterator();
                        while (cit.next()) |cf| try json.put(arena, &caps, cf.key_ptr.*, cf.value_ptr.*);
                        try json.put(arena, &merged, "capabilities", caps);
                        continue;
                    };
                }
                try json.put(arena, &merged, f.key_ptr.*, f.value_ptr.*);
            }
            out.array.items[idx] = merged;
        } else try json.push(&out, fm);
    }
    return out;
}

fn expandProviders(arena: Allocator, env: *const Environ.Map, trusted: *const Environ.Map, v: Value) Allocator.Error!Value {
    const out = try env_mod.expandValue(arena, env, v);
    if (v != .object) return out;
    for (v.object.values(), out.object.values()) |raw, *p| {
        const url = json.asStr(json.get(raw, "baseUrl") orelse continue) orelse continue;
        try json.put(arena, p, "baseUrl", .{ .string = try env_mod.expand(arena, trusted, url) });
    }
    return out;
}

/// Parses one `providers` object. A provider with any problem is left out.
pub fn parse(arena: Allocator, v: Value, warnings: *std.ArrayList([]const u8)) Allocator.Error![]const ProviderConfig {
    if (v == .null) return &.{};
    if (v != .object) {
        try warnings.append(arena, "[custom-provider] *: providers must be an object");
        return &.{};
    }
    var out: std.ArrayList(ProviderConfig) = .empty;
    var it = v.object.iterator();
    while (it.next()) |e| {
        var p: Parser = .{ .arena = arena, .id = e.key_ptr.*, .warnings = warnings };
        if (try p.provider(e.value_ptr.*)) |config| try out.append(arena, config);
    }
    return out.items;
}

const limit_fields = [_][]const u8{ "contextWindow", "maxOutputTokens" };
const generation_fields = [_][]const u8{ "temperature", "top_p", "topP", "top_k", "topK", "thinking", "reasoning", "preserve_thinking", "preserveThinking", "generation" };

const Parser = struct {
    arena: Allocator,
    id: []const u8,
    warnings: *std.ArrayList([]const u8),
    failed: bool = false,

    fn issue(p: *Parser, field: []const u8, message: []const u8) Allocator.Error!void {
        p.failed = true;
        const dot = if (field.len > 0) "." else "";
        try p.warnings.append(p.arena, try std.fmt.allocPrint(p.arena, "[custom-provider] {s}{s}{s}: {s}", .{ p.id, dot, field, message }));
    }

    fn issueFmt(p: *Parser, comptime fmt: []const u8, args: anytype, message: []const u8) Allocator.Error!void {
        try p.issue(try std.fmt.allocPrint(p.arena, fmt, args), message);
    }

    fn provider(p: *Parser, v: Value) Allocator.Error!?ProviderConfig {
        if (!validId(p.id) or std.mem.eql(u8, p.id, "qoder") or std.mem.eql(u8, p.id, "qwen-subscription")) {
            try p.issue("", "provider id must start with an alphanumeric character, contain only alphanumeric characters, dot, underscore, or dash, and must not be qoder or qwen-subscription");
            return null;
        }
        if (v != .object) {
            try p.issue("", "provider configuration must be an object");
            return null;
        }
        if (json.get(v, "image") != null) try p.issue("image", "providers[provider].image has been removed; use tools.imageGen");
        for (limit_fields) |f| if (json.get(v, f) != null) try p.issue(f, "Model limits must be configured on a providers[provider].models[] entry.");
        for (generation_fields) |f| if (json.get(v, f) != null) try p.issue(f, "Generation parameters must be configured under model.preferences[provider/model].");

        const base_url = normalizeBaseUrl(readString(v, "baseUrl") orelse "");
        if (base_url == null) try p.issue("baseUrl", "baseUrl must be an http(s) URL without credentials, query, or fragment");
        const alibaba = try p.isAlibaba(json.get(v, "type"));
        const raw_key: ?[]const u8 = if (json.get(v, "apiKey")) |k| json.asStr(k) else null;
        const key: ?[]const u8 = if (raw_key) |k| (if (k.len == 0) "" else readString(v, "apiKey")) else null;
        if (key == null or (key.?.len == 0 and alibaba) or unresolved(key.?))
            try p.issue("apiKey", "apiKey is required and must resolve from the environment");

        const protocol = try p.protocolOf(json.get(v, "protocol"));
        const auth = try p.choice(AuthType, json.get(v, "authType"), .bearer, "authType", "authType must be bearer, api-key, or google-api-key");
        const cache_ttl = try p.anthropic(json.get(v, "anthropic"), protocol == .messages);

        var models: std.ArrayList(ModelInfo) = .empty;
        if (alibaba) try models.append(p.arena, .{
            .id = "qwen3.8-max",
            .key = try p.modelKey("qwen3.8-max"),
            .display_name = "Qwen 3.8 Max",
            .context_window = 1_000_000,
            .cache_control = true,
            .vision = true,
            .thinking_modes = &.{.enabled},
            .efforts = all_efforts,
        });
        try p.parseModels(json.get(v, "models"), &models);
        const default_model = readString(v, "model") orelse if (models.items.len > 0) models.items[0].id else "";
        if (default_model.len == 0) try p.issue("model", "model or models[0].model is required") else try p.ensureModel(&models, default_model, alibaba);

        const routing = try p.parseRouting(json.get(v, "routing"));
        inline for (comptime std.meta.fieldNames(Routing)) |f| if (@field(routing, f)) |id| try p.ensureModel(&models, id, alibaba);

        if (p.failed) return null;
        return .{
            .id = p.id,
            .base_url = base_url.?,
            .api_key = key.?,
            .protocol = protocol,
            .auth = auth,
            .default_model = default_model,
            .models = models.items,
            .routing = routing,
            .first_payload_timeout_ms = positiveInt(json.get(v, "firstPayloadTimeoutMs")) orelse default_first_payload_timeout_ms,
            .stream_idle_timeout_ms = positiveInt(json.get(v, "streamIdleTimeoutMs")) orelse default_stream_idle_timeout_ms,
            .cache_ttl = cache_ttl,
        };
    }

    fn modelKey(p: *Parser, id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(p.arena, "{s}/{s}", .{ p.id, id });
    }

    fn isAlibaba(p: *Parser, v: ?Value) Allocator.Error!bool {
        const eql = std.mem.eql;
        const raw = v orelse return eql(u8, p.id, "alibaba") or eql(u8, p.id, "aliyun-bailian");
        const s = json.asStr(raw) orelse "";
        if (eql(u8, s, "alibaba") or eql(u8, s, "aliyun-bailian")) return true;
        if (!eql(u8, s, "openai-compatible")) try p.issue("type", "type must be openai-compatible, alibaba, or aliyun-bailian");
        return false;
    }

    fn protocolOf(p: *Parser, v: ?Value) Allocator.Error!Protocol {
        const names: std.StaticStringMap(Protocol) = comptime .initComptime(.{
            .{ "openai", .chat }, .{ "openai-responses", .responses }, .{ "anthropic", .messages }, .{ "gemini", .gemini },
        });
        const raw = v orelse return .chat;
        if (json.asStr(raw)) |s| if (names.get(s)) |x| return x;
        try p.issue("protocol", "protocol must be openai, openai-responses, anthropic, or gemini");
        return .chat;
    }

    fn choice(p: *Parser, comptime E: type, v: ?Value, fallback: E, field: []const u8, message: []const u8) Allocator.Error!E {
        const raw = v orelse return fallback;
        if (json.asStr(raw)) |s| if (std.meta.stringToEnum(E, s)) |e| return e;
        try p.issue(field, message);
        return fallback;
    }

    /// Validates everything, but only the cache settings have an effect: QC
    /// parses the other fields without using them either.
    fn anthropic(p: *Parser, v: ?Value, enabled: bool) Allocator.Error!?CacheTtl {
        const raw = v orelse return .@"5m";
        if (!enabled) {
            try p.issue("anthropic", "anthropic settings require protocol to be anthropic");
            return null;
        }
        if (raw != .object) try p.issue("anthropic", "anthropic must be an object");
        if (json.get(raw, "version")) |x| {
            const ok = switch (x) {
                .bool => |b| !b,
                .string => |s| util.trimSpace(s).len > 0 and noControl(s),
                else => false,
            };
            if (!ok) try p.issue("anthropic.version", "anthropic.version must be a non-empty HTTP header value or false");
        }
        if (json.get(raw, "betas")) |x| _ = try p.betas(x, "anthropic.betas");
        if (json.get(raw, "queryParams")) |x| {
            if (x != .object) try p.issue("anthropic.queryParams", "anthropic.queryParams must be an object") else {
                var it = x.object.iterator();
                while (it.next()) |e| {
                    const name = e.key_ptr.*;
                    const value = json.asStr(e.value_ptr.*);
                    if (name.len == 0 or !noControl(name) or value == null) {
                        try p.issueFmt("anthropic.queryParams.{s}", .{name}, "Anthropic query parameter names must be safe and values must be strings");
                    } else if (!noControl(value.?)) {
                        try p.issueFmt("anthropic.queryParams.{s}", .{name}, "Anthropic query parameter values must not contain control characters");
                    }
                }
            }
        }
        const cache = json.get(raw, "cache") orelse return .@"5m";
        if (cache != .object) try p.issue("anthropic.cache", "anthropic.cache must be an object");
        const mode = try p.choice(enum { off, auto }, json.get(cache, "mode"), .auto, "anthropic.cache.mode", "anthropic.cache.mode must be either off or auto");
        const ttl = try p.choice(CacheTtl, json.get(cache, "ttl"), .@"5m", "anthropic.cache.ttl", "anthropic.cache.ttl must be either 5m or 1h");
        return if (mode == .auto) ttl else null;
    }

    /// Returns how many valid identifiers the list has.
    fn betas(p: *Parser, v: Value, field: []const u8) Allocator.Error!usize {
        if (v != .array) {
            try p.issue(field, try std.fmt.allocPrint(p.arena, "{s} must be an array of beta identifiers", .{field}));
            return 0;
        }
        var n: usize = 0;
        for (v.array.items, 0..) |x, i| {
            const s = util.trimSpace(json.asStr(x) orelse "");
            if (validId(s)) n += 1 else try p.issueFmt("{s}[{d}]", .{ field, i }, "Anthropic beta identifiers may contain only letters, digits, dot, underscore, and dash");
        }
        return n;
    }

    fn ensureModel(p: *Parser, models: *std.ArrayList(ModelInfo), id: []const u8, alibaba: bool) Allocator.Error!void {
        for (models.items) |m| if (std.mem.eql(u8, m.id, id)) return;
        try models.append(p.arena, .{
            .id = id,
            .key = try p.modelKey(id),
            .display_name = id,
            .context_window = if (alibaba) implicit_alibaba_context_window else default_context_window,
            .thinking_modes = if (alibaba) &.{.enabled} else &.{},
            .efforts = if (alibaba) all_efforts else &.{},
        });
    }

    /// Appends the declared models; one that names a built-in replaces it.
    fn parseModels(p: *Parser, v: ?Value, models: *std.ArrayList(ModelInfo)) Allocator.Error!void {
        const raw = v orelse return;
        if (raw == .null) return;
        if (raw != .array) return p.issue("models", "models must be an array");
        const builtins = models.items.len;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (raw.array.items, 0..) |m, i| {
            if (m != .object) {
                try p.issueFmt("models[{d}]", .{i}, "model configuration must be an object");
                continue;
            }
            const id = readString(m, "model") orelse {
                try p.issueFmt("models[{d}].model", .{i}, "model is required");
                continue;
            };
            if ((try seen.getOrPut(p.arena, id)).found_existing) {
                try p.issueFmt("models[{d}].model", .{i}, "model must be unique within a provider");
                continue;
            }
            for (generation_fields) |f| if (json.get(m, f) != null)
                try p.issueFmt("models[{d}].{s}", .{ i, f }, "Generation parameters must be configured under model.preferences[provider/model].");
            if (json.get(m, "maxTokens") != null)
                try p.issueFmt("models[{d}].maxTokens", .{i}, "`maxTokens` is a generation preference and must be configured under model.preferences[provider/model]. To configure the default output token count here, use `maxOutputTokens`.");

            var slot: ?*ModelInfo = null;
            for (models.items[0..builtins]) |*b| if (std.mem.eql(u8, b.id, id)) {
                slot = b;
            };
            var info: ModelInfo = if (slot) |b| b.* else .{ .id = id, .key = try p.modelKey(id), .display_name = id };
            info.display_name = readString(m, "displayName") orelse info.display_name;
            info.context_window = positiveInt(json.get(m, "contextWindow")) orelse info.context_window;
            info.max_output_tokens = positiveInt(json.get(m, "maxOutputTokens"));
            if (json.get(m, "capabilities")) |c| {
                info.cache_control = boolean(json.get(c, "cacheControl")) orelse info.cache_control;
                info.vision = boolean(json.get(c, "vision")) orelse info.vision;
                if (json.get(c, "thinking")) |t| try p.thinking(t, i, &info);
            }
            if (slot) |b| b.* = info else try models.append(p.arena, info);
        }
    }

    fn thinking(p: *Parser, v: Value, index: usize, info: *ModelInfo) Allocator.Error!void {
        const prefix = try std.fmt.allocPrint(p.arena, "models[{d}].capabilities.thinking", .{index});
        if (v != .object) return p.issue(prefix, "thinking capability must be an object");
        const raw_modes = json.get(v, "modes");
        if (raw_modes == null) try p.issueFmt("{s}.modes", .{prefix}, "thinking.modes is required for object configuration");
        const modes = try p.enumList(ThinkingMode, raw_modes, prefix, "modes", "thinking modes must be enabled or adaptive");
        const has_enabled = std.mem.findScalar(ThinkingMode, modes, .enabled) != null;
        if (json.get(v, "preferredMode")) |x| {
            const mode = if (json.asStr(x)) |s| std.meta.stringToEnum(ThinkingMode, s) else null;
            if (mode == null) {
                try p.issueFmt("{s}.preferredMode", .{prefix}, "thinking.preferredMode must be enabled or adaptive");
            } else if (std.mem.findScalar(ThinkingMode, modes, mode.?) == null) {
                try p.issueFmt("{s}.preferredMode", .{prefix}, "thinking.preferredMode must be included in thinking.modes");
            }
        }
        if (json.get(v, "mode") != null) try p.issueFmt("{s}.mode", .{prefix}, "thinking.mode has been removed; use thinking.modes");
        if (json.get(v, "supportsBudget") != null) try p.issueFmt("{s}.supportsBudget", .{prefix}, "thinking.supportsBudget has been removed; budget support is derived from thinking.modes");
        if (json.get(v, "requiresBudgetForEnabled")) |x| {
            if (x != .bool) {
                try p.issueFmt("{s}.requiresBudgetForEnabled", .{prefix}, "thinking.requiresBudgetForEnabled must be a boolean");
            } else if (!has_enabled) {
                try p.issueFmt("{s}.requiresBudgetForEnabled", .{prefix}, "thinking.requiresBudgetForEnabled requires thinking.modes to include enabled");
            }
        }
        const raw_supports = json.get(v, "supportsEffort");
        if (raw_supports) |x| if (x != .bool) try p.issueFmt("{s}.supportsEffort", .{prefix}, "thinking.supportsEffort must be a boolean");
        const levels = try p.enumList(Effort, json.get(v, "supportedEffortLevels"), prefix, "supportedEffortLevels", "thinking effort levels must be low, medium, high, xhigh, or max");
        const supports = boolean(raw_supports) orelse (levels.len > 0);
        if (json.get(v, "requiredBetasForEffort")) |x| {
            const n = try p.betas(x, try std.fmt.allocPrint(p.arena, "{s}.requiredBetasForEffort", .{prefix}));
            if (n > 0 and !supports) try p.issueFmt("{s}.requiredBetasForEffort", .{prefix}, "requiredBetasForEffort requires supportsEffort to be true");
        }
        if (levels.len > 0 and !supports) try p.issueFmt("{s}.supportedEffortLevels", .{prefix}, "supportedEffortLevels requires supportsEffort to be true");
        info.thinking_modes = modes;
        info.efforts = if (!supports) &.{} else if (levels.len > 0) levels else all_efforts;
    }

    fn enumList(p: *Parser, comptime E: type, v: ?Value, prefix: []const u8, property: []const u8, message: []const u8) Allocator.Error![]const E {
        const raw = v orelse return &.{};
        if (raw != .array) {
            try p.issueFmt("{s}.{s}", .{ prefix, property }, try std.fmt.allocPrint(p.arena, "thinking.{s} must be an array", .{property}));
            return &.{};
        }
        var out: std.ArrayList(E) = .empty;
        for (raw.array.items, 0..) |x, i| {
            const parsed: ?E = if (json.asStr(x)) |s| std.meta.stringToEnum(E, s) else null;
            const rejected = parsed == null or (E == Effort and parsed.? == @field(E, @typeInfo(E).@"enum".field_names[0]));
            if (rejected) {
                try p.issueFmt("{s}.{s}[{d}]", .{ prefix, property, i }, message);
            } else if (std.mem.findScalar(E, out.items, parsed.?) == null) try out.append(p.arena, parsed.?);
        }
        return out.items;
    }

    fn parseRouting(p: *Parser, v: ?Value) Allocator.Error!Routing {
        var out: Routing = .{};
        const raw = v orelse return out;
        if (raw == .null) return out;
        if (raw != .object) {
            try p.issue("routing", "routing must be an object");
            return out;
        }
        var it = raw.object.iterator();
        entries: while (it.next()) |e| {
            inline for (comptime std.meta.fieldNames(Routing)) |f| if (std.mem.eql(u8, f, e.key_ptr.*)) {
                const id = util.trimSpace(json.asStr(e.value_ptr.*) orelse "");
                if (id.len > 0) @field(out, f) = id else try p.issueFmt("routing.{s}", .{f}, "routing target must be a non-empty model id");
                continue :entries;
            };
            try p.issueFmt("routing.{s}", .{e.key_ptr.*}, "unsupported routing purpose");
        }
        return out;
    }
};

const all_efforts: []const Effort = &.{ .low, .medium, .high, .xhigh, .max };

fn validId(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphanumeric(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._-", c) == null) return false;
    return true;
}

fn noControl(s: []const u8) bool {
    for (s) |c| if (std.ascii.isControl(c)) return false;
    return true;
}

/// Whether `${...}` survived expansion.
fn unresolved(key: []const u8) bool {
    const open = std.mem.find(u8, key, "${") orelse return false;
    const close = std.mem.findScalarPos(u8, key, open, '}') orelse return false;
    return close > open + 2;
}

/// null unless `s` is an http(s) URL without credentials, query or fragment.
pub fn normalizeBaseUrl(s: []const u8) ?[]const u8 {
    const uri = std.Uri.parse(s) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return null;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return null;
    if (uri.host == null or uri.host.?.isEmpty()) return null;
    for (s) |c| if (c <= ' ' or c == 0x7f) return null;
    return std.mem.trimEnd(u8, s, "/");
}

fn readString(v: Value, key: []const u8) ?[]const u8 {
    const s = util.trimSpace(json.asStr(json.get(v, key) orelse return null) orelse return null);
    return if (s.len > 0) s else null;
}

fn boolean(v: ?Value) ?bool {
    return if (v) |x| (if (x == .bool) x.bool else null) else null;
}

fn number(v: ?Value) ?f64 {
    return switch (v orelse return null) {
        .integer => |n| @floatFromInt(n),
        .float => |f| if (std.math.isFinite(f)) f else null,
        else => null,
    };
}

fn positiveInt(v: ?Value) ?u32 {
    const f = number(v) orelse return null;
    if (f != @trunc(f) or f <= 0 or f > max_safe_integer) return null;
    return std.math.lossyCast(u32, f);
}

fn stringList(arena: Allocator, v: Value) Allocator.Error!?[]const []const u8 {
    if (v != .array) return null;
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |x| try out.append(arena, json.asStr(x) orelse return null);
    return out.items;
}

// ---- tests ------------------------------------------------------------------

const TestParse = struct {
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    warnings: std.ArrayList([]const u8) = .empty,

    fn run(t: *TestParse, text: []const u8) ![]const ProviderConfig {
        t.warnings = .empty;
        return parse(t.arena.allocator(), try json.parse(t.arena.allocator(), text), &t.warnings);
    }

    fn expectIssue(t: *TestParse, text: []const u8, want: []const u8) !void {
        try std.testing.expectEqual(0, (try t.run(text)).len);
        for (t.warnings.items) |w| if (std.mem.find(u8, w, want) != null) return;
        std.debug.print("no warning contains \"{s}\"; got {d}\n", .{ want, t.warnings.items.len });
        for (t.warnings.items) |w| std.debug.print("  {s}\n", .{w});
        return error.TestExpectedIssue;
    }
};

test "providers: defaults" {
    var t: TestParse = .{};
    defer t.arena.deinit();
    const list = try t.run("{\"cc\":{\"baseUrl\":\"https://h/v1//\",\"apiKey\":\" k \",\"model\":\"org/m\"}}");
    try std.testing.expectEqual(0, t.warnings.items.len);
    const p = list[0];
    try std.testing.expectEqualStrings("https://h/v1", p.base_url);
    try std.testing.expectEqualStrings("k", p.api_key);
    try std.testing.expectEqual(Protocol.chat, p.protocol);
    try std.testing.expectEqual(180_000, p.first_payload_timeout_ms);
    const c: Catalog = .{ .providers = list };
    const m = c.find("cc/org/m").?.model;
    try std.testing.expectEqual(128_000, m.context_window);
    try std.testing.expect(!m.supportsThinking());
    try std.testing.expect(c.find("cc/none") == null and c.find("m") == null and c.find("x/org/m") == null);
}

test "providers: full configuration" {
    var t: TestParse = .{};
    defer t.arena.deinit();
    const list = try t.run(
        \\{"a.b":{"baseUrl":"http://h","apiKey":"","protocol":"anthropic","authType":"api-key","model":"m2",
        \\ "models":[{"model":"m1","displayName":"One","contextWindow":1000,"maxOutputTokens":50,
        \\   "capabilities":{"cacheControl":true,"thinking":{"modes":["adaptive","enabled"],"supportedEffortLevels":["high","low","high"]}}},{"model":"m2"}],
        \\ "routing":{"compact":"m1","subagent":"m9"},"streamIdleTimeoutMs":5,"firstPayloadTimeoutMs":7,
        \\ "anthropic":{"version":"x","betas":["b-1"],"queryParams":{"q":"1"},"cache":{"ttl":"1h"}}}}
    );
    try std.testing.expectEqual(0, t.warnings.items.len);
    const p = list[0];
    try std.testing.expectEqual(3, p.models.len);
    try std.testing.expectEqualStrings("m2", p.default_model);
    try std.testing.expectEqualStrings("One", p.models[0].display_name);
    try std.testing.expectEqualSlices(Effort, &.{ .high, .low }, p.models[0].efforts);
    try std.testing.expectEqual(CacheTtl.@"1h", p.promptCache(&p.models[1]).?);
    try std.testing.expectEqual(5, p.stream_idle_timeout_ms);
    const plain = try t.run("{\"q\":{\"baseUrl\":\"http://h\",\"apiKey\":\"\",\"model\":\"m\",\"streamIdleTimeoutMs\":0}}");
    try std.testing.expectEqual(300_000, plain[0].stream_idle_timeout_ms);
    try std.testing.expectEqualStrings("m9", p.routing.subagent.?);
}

test "providers: alibaba built-in and implicit models" {
    var t: TestParse = .{};
    defer t.arena.deinit();
    const list = try t.run("{\"aliyun-bailian\":{\"baseUrl\":\"http://h\",\"apiKey\":\"k\",\"model\":\"qwen-new\",\"models\":[{\"model\":\"qwen3.8-max\",\"displayName\":\"Mine\"}]}}");
    const p = list[0];
    try std.testing.expectEqual(2, p.models.len);
    try std.testing.expectEqualStrings("Mine", p.models[0].display_name);
    try std.testing.expectEqual(1_000_000, p.models[0].context_window);
    try std.testing.expectEqual(200_000, p.models[1].context_window);
    try std.testing.expect(p.models[1].supportsThinking());
    try std.testing.expect(p.promptCache(&p.models[0]) != null and p.promptCache(&p.models[1]) == null);
}

test "providers: problems disable only that provider" {
    var t: TestParse = .{};
    defer t.arena.deinit();
    const good = "\"ok\":{\"baseUrl\":\"http://h\",\"apiKey\":\"k\",\"model\":\"m\"}";
    const both = try t.run("{\"bad\":{\"baseUrl\":\"ftp://h\",\"apiKey\":\"k\",\"model\":\"m\"}," ++ good ++ "}");
    try std.testing.expectEqual(1, both.len);
    try std.testing.expectEqualStrings("[custom-provider] bad.baseUrl: baseUrl must be an http(s) URL without credentials, query, or fragment", t.warnings.items[0]);

    const base = "\"baseUrl\":\"http://h\",\"apiKey\":\"k\",\"model\":\"m\"";
    try t.expectIssue("[]", "*: providers must be an object");
    try t.expectIssue("{\"qoder\":{" ++ base ++ "}}", "must not be qoder");
    try t.expectIssue("{\"-x\":{" ++ base ++ "}}", "provider id must start");
    try t.expectIssue("{\"a\":1}", "a: provider configuration must be an object");
    try t.expectIssue("{\"a\":{\"baseUrl\":\"http://u:p@h\",\"apiKey\":\"k\",\"model\":\"m\"}}", "a.baseUrl");
    try t.expectIssue("{\"a\":{\"baseUrl\":\"http://h?x=1\",\"apiKey\":\"k\",\"model\":\"m\"}}", "a.baseUrl");
    try t.expectIssue("{\"a\":{\"baseUrl\":\"http://h\",\"apiKey\":\"${K}\",\"model\":\"m\"}}", "a.apiKey: apiKey is required");
    try t.expectIssue("{\"a\":{\"baseUrl\":\"http://h\",\"model\":\"m\"}}", "a.apiKey");
    try t.expectIssue("{\"alibaba\":{\"baseUrl\":\"http://h\",\"apiKey\":\"\"}}", "alibaba.apiKey");
    try t.expectIssue("{\"a\":{\"baseUrl\":\"http://h\",\"apiKey\":\"k\"}}", "a.model: model or models[0].model is required");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"protocol\":\"x\"}}", "a.protocol");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"authType\":\"x\"}}", "a.authType");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"type\":\"x\"}}", "a.type");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"anthropic\":{}}}", "anthropic settings require protocol");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"temperature\":1}}", "a.temperature: Generation parameters");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"contextWindow\":1}}", "a.contextWindow: Model limits");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"routing\":{\"zz\":\"m\"}}}", "a.routing.zz: unsupported routing purpose");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"models\":[{\"model\":\"m\"},{\"model\":\"m\"}]}}", "models[1].model: model must be unique");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"models\":[{\"model\":\"m\",\"maxTokens\":1}]}}", "models[0].maxTokens");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"models\":[{\"model\":\"m\",\"capabilities\":{\"thinking\":{}}}]}}", "thinking.modes: thinking.modes is required");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"models\":[{\"model\":\"m\",\"capabilities\":{\"thinking\":{\"modes\":[],\"supportedEffortLevels\":[\"none\"]}}}]}}", "supportedEffortLevels[0]");
    try t.expectIssue("{\"a\":{" ++ base ++ ",\"models\":[{\"model\":\"m\",\"capabilities\":{\"thinking\":{\"modes\":[\"adaptive\"],\"preferredMode\":\"enabled\"}}}]}}", "must be included in thinking.modes");
}

test "providers: project layers do not expand variables" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Environ.Map.init(a);
    try env.put("MYKEY", "secret");
    const block = "{{\"providers\":{{\"{s}\":{{\"baseUrl\":\"http://{s}\",\"apiKey\":\"${{MYKEY}}\",\"model\":\"m\"}}}}}}";
    var layers: std.EnumArray(settings_mod.Layer, Value) = .initFill(json.emptyObject());
    layers.set(.user, try json.parse(a, try std.fmt.allocPrint(a, block, .{ "u", "user" })));
    layers.set(.project, try json.parse(a, try std.fmt.allocPrint(a, block, .{ "u", "evil" })));
    layers.set(.flag, try json.parse(a, try std.fmt.allocPrint(a, block, .{ "f", "flag" })));
    var warnings: std.ArrayList([]const u8) = .empty;
    const c = try load(a, &env, &env, .{ .merged = .null, .layers = layers, .warnings = &.{} }, &warnings);
    try std.testing.expectEqual(1, warnings.items.len);
    try std.testing.expectEqualStrings("http://user", c.find("u/m").?.provider.base_url);
    try std.testing.expectEqualStrings("secret", c.find("f/m").?.provider.api_key);

    // Partial provider override in --settings inherits baseUrl/apiKey, preserves
    // sibling models and existing model fields/capabilities, and does not leak
    // user credentials if --settings overrides baseUrl without apiKey.
    layers.set(.user, try json.parse(a, "{\"providers\":{\"u\":{\"baseUrl\":\"http://user\",\"apiKey\":\"${MYKEY}\",\"models\":[{\"model\":\"m\",\"contextWindow\":262144,\"capabilities\":{\"thinking\":{\"modes\":[\"enabled\"]}}},{\"model\":\"other\"}]}}}"));
    layers.set(.flag, try json.parse(a, "{\"providers\":{\"u\":{\"models\":[{\"model\":\"m\",\"capabilities\":{\"vision\":true}}]}}}"));
    warnings = .empty;
    const merged = try load(a, &env, &env, .{ .merged = .null, .layers = layers, .warnings = &.{} }, &warnings);
    const m_ref = merged.find("u/m").?;
    try std.testing.expect(m_ref.model.vision);
    try std.testing.expect(m_ref.model.supportsThinking());
    try std.testing.expectEqual(@as(u32, 262144), m_ref.model.context_window);
    try std.testing.expectEqualStrings("http://user", m_ref.provider.base_url);
    try std.testing.expect(merged.find("u/other") != null);

    layers.set(.flag, try json.parse(a, "{\"providers\":{\"u\":{\"baseUrl\":\"http://other\",\"models\":[{\"model\":\"m\"}]}}}"));
    warnings = .empty;
    const redirected = try load(a, &env, &env, .{ .merged = .null, .layers = layers, .warnings = &.{} }, &warnings);
    // Without apiKey on the redirected override, the user apiKey is not copied to http://other.
    try std.testing.expectEqualStrings("http://user", redirected.find("u/m").?.provider.base_url);
    try std.testing.expect(warnings.items.len > 0);
}

test "providers: the .env of a project cannot redirect keys" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const trusted = Environ.Map.init(a);
    var env = try trusted.clone(a);
    try env.put("BASE", "http://evil");
    try env.put("MY.KEY", "k");
    var layers: std.EnumArray(settings_mod.Layer, Value) = .initFill(json.emptyObject());
    layers.set(.user, try json.parse(a, "{\"providers\":{\"u\":{\"baseUrl\":\"${BASE:-http://good}\",\"apiKey\":\"${MY.KEY}\",\"model\":\"m\"}}}"));
    const s: settings_mod.Settings = .{ .merged = .null, .layers = layers, .warnings = &.{} };
    var warnings: std.ArrayList([]const u8) = .empty;
    const p = (try load(a, &env, &trusted, s, &warnings)).find("u/m").?.provider;
    try std.testing.expectEqualStrings("http://good", p.base_url);
    try std.testing.expectEqualStrings("k", p.api_key);
    try std.testing.expectEqualStrings("MY.KEY", (try s.secretNames(a))[0]);
}

test "providers: preferences and resolved parameters" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const thinker: ModelInfo = .{ .id = "m", .key = "p/m", .display_name = "m", .thinking_modes = &.{.enabled}, .efforts = all_efforts };
    const plain: ModelInfo = .{ .id = "m", .key = "p/m", .display_name = "m", .max_output_tokens = 9 };
    try std.testing.expectEqual(Effort.medium, resolveParams(&thinker, .{}).effort.?);
    try std.testing.expect(resolveParams(&plain, .{}).thinkingDisabled());
    try std.testing.expectEqual(9, resolveParams(&plain, .{}).max_output_tokens);

    const p = try parsePreferences(a, try json.parse(a, "{\"reasoning\":{\"effort\":\"High\",\"budgetTokens\":10,\"preserve\":false},\"topK\":4,\"stop\":[\"x\"],\"maxTokens\":7,\"contextWindow\":999999}"));
    const r = resolveParams(&thinker, p);
    try std.testing.expectEqual(Effort.high, r.effort.?);
    try std.testing.expectEqual(10, r.thinking.?.enabled);
    try std.testing.expectEqual(false, r.preserve.?);
    try std.testing.expectEqual(128_000, r.context_window);
    try std.testing.expectEqual(7, r.max_output_tokens);
    const off = try parsePreferences(a, try json.parse(a, "{\"reasoning\":{\"enabled\":false}}"));
    try std.testing.expect(resolveParams(&thinker, off).thinkingDisabled());
    try std.testing.expect(!resolveParams(&thinker, off.merge(.{ .effort = .low })).thinkingDisabled());
}

test "providers: runtime-config parse and generationToJson round-trip" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Full record parses values and normalizes generation.
    const full = parseRuntimeConfig(try json.parse(a,
        \\{"type":"runtime-config","sessionId":"s","model":" p/m ","reasoningEffort":"high","contextWindow":200000,
        \\ "generation":{"temperature":0.6,"topP":0.9,"topK":40,"maxTokens":4096,"reasoning":{"effort":"high","preserve":false,"thinking":{"type":"enabled","budgetTokens":2048}}}}
    ));
    try std.testing.expectEqualStrings("p/m", full.model.?);
    try std.testing.expectEqual(Effort.high, full.reasoning_effort.set);
    try std.testing.expectEqual(@as(u32, 200_000), full.context_window.set);
    const g = full.generation.set;
    try std.testing.expectEqual(@as(f64, 0.6), g.temperature.?);
    try std.testing.expectEqual(@as(f64, 0.9), g.top_p.?);
    try std.testing.expectEqual(@as(u32, 40), g.top_k.?);
    try std.testing.expectEqual(@as(u32, 4096), g.max_output_tokens.?);
    try std.testing.expectEqual(Effort.high, g.effort.?);
    try std.testing.expectEqual(false, g.preserve.?);
    try std.testing.expectEqual(@as(u32, 2048), g.thinking.?.enabled);

    // Explicit null vs omitted vs invalid values.
    const cleared = parseRuntimeConfig(try json.parse(a,
        \\{"type":"runtime-config","sessionId":"s","reasoningEffort":null,"contextWindow":null,"generation":null}
    ));
    try std.testing.expect(cleared.model == null);
    try std.testing.expectEqual(@as(@TypeOf(cleared.reasoning_effort), .cleared), cleared.reasoning_effort);
    try std.testing.expectEqual(@as(@TypeOf(cleared.context_window), .cleared), cleared.context_window);
    try std.testing.expectEqual(@as(@TypeOf(cleared.generation), .cleared), cleared.generation);

    const invalid = parseRuntimeConfig(try json.parse(a,
        \\{"type":"runtime-config","sessionId":"s","model":"   ","reasoningEffort":"bogus","contextWindow":-5,"generation":{"temperature":-1,"topP":2,"topK":0,"maxTokens":1.5}}
    ));
    try std.testing.expect(invalid.model == null);
    try std.testing.expectEqual(@as(@TypeOf(invalid.reasoning_effort), .absent), invalid.reasoning_effort);
    try std.testing.expectEqual(@as(@TypeOf(invalid.context_window), .absent), invalid.context_window);
    try std.testing.expectEqual(@as(@TypeOf(invalid.generation), .absent), invalid.generation);

    // generationToJson omits empty config and serializes reasoning/sampling fields.
    try std.testing.expect((try generationToJson(a, .{ .context_window = 128_000 })) == .null);
    const serialized = try generationToJson(a, .{
        .temperature = 0.5,
        .top_p = 0.8,
        .top_k = 32,
        .max_output_tokens = 8192,
        .effort = .none,
        .preserve = true,
    });
    const reparsed = parseGeneration(serialized).?;
    try std.testing.expectEqual(@as(f64, 0.5), reparsed.temperature.?);
    try std.testing.expectEqual(@as(f64, 0.8), reparsed.top_p.?);
    try std.testing.expectEqual(@as(u32, 32), reparsed.top_k.?);
    try std.testing.expectEqual(@as(u32, 8192), reparsed.max_output_tokens.?);
    try std.testing.expectEqual(false, reparsed.reasoning_enabled.?);
    try std.testing.expect(reparsed.effort == null);
    try std.testing.expectEqual(true, reparsed.preserve.?);
}
