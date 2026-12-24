//! `get_model_policy`: the host may choose the model of every request. When it
//! cannot be asked or answers badly the request fails; falling back to the
//! default model could use the wrong key or cost money nobody agreed to.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const providers = @import("../config/providers.zig");
const Selector = @import("../model/select.zig").Selector;
const Control = @import("Control.zig");
const Pending = @import("Pending.zig");
const Allocator = std.mem.Allocator;

const timeout_ms = 10_000;
const max_detail_bytes = 2048;
const invalid_text = "The model policy response is not valid.";

pub const Parameters = struct { context_window: ?u32 = null, effort: ?providers.Effort = null };
pub const CustomModel = struct {
    provider: ?[]const u8,
    url: ?[]const u8,
    api_key: []const u8,
    style: []const u8,
};
pub const Reply = union(enum) {
    /// Keep the model that was found here.
    keep: Parameters,
    model: struct { key: []const u8, parameters: Parameters, custom: ?CustomModel },
    invalid: []const u8,
};

/// Pure; the reply points into `v`.
pub fn decode(v: ?json.Value) Reply {
    const x = v orelse return .{ .keep = .{} };
    if (x == .null) return .{ .keep = .{} };
    if (x != .object) return .{ .invalid = invalid_text };
    var parameters: Parameters = .{};
    if (present(x, "parameters")) |p| {
        if (p != .object) return .{ .invalid = invalid_text };
        if (present(p, "outerProvider") != null) return .{ .invalid = "outerProvider is not supported by headless qodercli" };
        const window = json.int(p, "contextWindow");
        if (window > 0) parameters.context_window = std.math.lossyCast(u32, window);
        parameters.effort = providers.parseEffort(json.str(p, "reasoningEffort"));
    }
    const custom: ?CustomModel = if (present(x, "custom_model")) |m| blk: {
        if (m != .object) return .{ .invalid = invalid_text };
        for ([_][]const u8{ "api_key", "provider", "url", "style" }) |key| if (json.get(m, key)) |f| if (f != .string and f != .null) return .{ .invalid = invalid_text };
        const key = util.trimSpace(json.str(m, "api_key"));
        const provider = util.trimSpace(json.str(m, "provider"));
        const url = util.trimSpace(json.str(m, "url"));
        if (key.len == 0 or (provider.len == 0 and url.len == 0)) return .{ .invalid = invalid_text };
        break :blk .{
            .api_key = key,
            .provider = if (provider.len > 0) provider else null,
            .url = if (url.len > 0) url else null,
            .style = json.strOr(m, "style", "openai"),
        };
    } else null;
    const model = present(x, "model") orelse return if (custom != null) .{ .invalid = invalid_text } else .{ .keep = parameters };
    if (model != .string) return .{ .invalid = invalid_text };
    if (model.string.len == 0) return if (custom != null) .{ .invalid = invalid_text } else .{ .keep = parameters };
    return .{ .model = .{ .key = model.string, .parameters = parameters, .custom = custom } };
}

fn present(v: json.Value, key: []const u8) ?json.Value {
    const x = json.get(v, key) orelse return null;
    return if (x == .null) null else x;
}

pub const Policy = struct {
    control: *Control,
    selector: *const Selector,
    /// Owns the requests of the main agent.
    scope: *c.Scope,
    /// The list that `initialize` reported, too.
    models: struct { ptr: *anyopaque, list: *const fn (*anyopaque, Allocator) Allocator.Error!json.Value },
    /// A selection must live as long as its request. Requests of one agent
    /// with one purpose follow each other, so the next one frees the last.
    kept: std.StringArrayHashMapUnmanaged(std.heap.ArenaAllocator) = .empty,

    pub fn modelPolicy(p: *Policy) c.ModelPolicy {
        return .{ .ptr = p, .apply = apply };
    }

    /// No request may be running.
    pub fn deinit(p: *Policy) void {
        const gpa = p.control.rt.gpa;
        for (p.kept.keys(), p.kept.values()) |k, *arena| {
            gpa.free(k);
            arena.deinit();
        }
        p.kept.deinit(gpa);
    }

    const Query = struct {
        p: *Policy,
        arena: std.heap.ArenaAllocator,
        ctx: c.SelectContext,
        base: ?c.Selection,
        cont: c.SelectCont,
        cancel: *const c.Cancel,
        result: c.SelectResult = undefined,
        node: c.Runtime.Node = undefined,

        fn deliver(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const q: *Query = @ptrCast(@alignCast(ctx.?));
            const canceled: c.SelectResult = .{ .fail = .{ .err = error.Canceled } };
            q.cont.func(q.cont.ctx, rt, if (q.cancel.requested()) canceled else q.result);
        }

        fn dispose(node: *c.Runtime.Node, rt: *c.Runtime) void {
            const q: *Query = @fieldParentPtr("node", node);
            q.arena.deinit();
            rt.gpa.destroy(q);
        }

        fn finish(q: *Query, r: c.SelectResult) void {
            q.result = r;
            q.node = .{ .cont = .{ .ctx = q, .func = deliver }, .dispose = dispose };
            q.p.control.rt.post(&q.node);
        }
    };

    fn apply(ptr: *anyopaque, rt: *c.Runtime, ctx: c.SelectContext, base: ?c.Selection, cancel: *const c.Cancel, cont: c.SelectCont) void {
        const p: *Policy = @ptrCast(@alignCast(ptr));
        const q = rt.gpa.create(Query) catch @panic("out of memory"); // the Turn would wait forever
        q.* = .{ .p = p, .arena = .init(rt.gpa), .ctx = ctx, .base = base, .cont = cont, .cancel = cancel };
        p.ask(q) catch |e| q.finish(.{ .fail = .{ .err = error.PolicyFailed, .detail = switch (e) {
            error.Closed => "The SDK host is gone, so it cannot choose a model.",
            else => "The model policy request could not be sent.",
        } } });
    }

    fn ask(p: *Policy, q: *Query) Pending.SendError!void {
        const a = q.arena.allocator();
        const body = try json.object(a, .{
            .subtype = "get_model_policy",
            .purpose = purposeName(q.ctx.purpose),
            .sessionId = q.ctx.session_id,
            .turnIndex = q.ctx.turn_index,
            .agentId = q.ctx.agent_id,
            .resolvedModel = @as(?[]const u8, if (q.base) |b| b.model.key else null),
            .models = try p.models.list(p.models.ptr, a),
        });
        _ = try p.control.pending.send(body, .{ .kind = .get_model_policy, .timeout_ms = timeout_ms, .owner = p.scope }, .{ .ctx = q, .func = onReply });
    }

    fn purposeName(x: types.Purpose) []const u8 {
        return switch (x) {
            .main => "main",
            .subagent => "task",
            .compact => "compact",
            .title => "title",
            .web_fetch => "web_fetch",
            .hook_prompt => "hook_prompt",
        };
    }

    fn onReply(ctx: *anyopaque, _: *c.Runtime, o: Pending.Outcome) void {
        const q: *Query = @ptrCast(@alignCast(ctx));
        const p = q.p;
        q.finish(switch (o) {
            .cancelled => |cause| switch (cause) {
                .interrupted, .withdrawn, .session_end => .{ .fail = .{ .err = error.Canceled } },
                .timeout => fail("The model policy request timed out."),
                .channel_closed => fail("The SDK host is gone, so it cannot choose a model."),
                .host_cancelled => fail("The SDK host canceled the model policy request."),
            },
            .failure => |f| .{ .fail = .{
                .err = error.PolicyFailed,
                .detail = p.withoutKeys(q.arena.allocator(), f.message) catch "",
                .code = if (f.code) |code| q.arena.allocator().dupe(u8, code) catch null else null,
            } },
            .success => |v| p.choose(q, decode(v)) catch .{ .fail = .{ .err = error.OutOfMemory } },
        });
    }

    fn fail(detail: []const u8) c.SelectResult {
        return .{ .fail = .{ .err = error.PolicyFailed, .detail = detail } };
    }

    /// Hosts put anything into an error, also what they were configured with.
    fn withoutKeys(p: *Policy, a: Allocator, text: []const u8) Allocator.Error![]const u8 {
        var out = text;
        for (p.selector.catalog.providers) |x| if (x.api_key.len > 0) {
            out = try util.replaceAll(a, out, x.api_key, "[redacted]");
        };
        return a.dupe(u8, util.cutUtf8(out, max_detail_bytes));
    }

    fn choose(p: *Policy, q: *Query, r: Reply) Allocator.Error!c.SelectResult {
        const parameters = switch (r) {
            .invalid => |text| return fail(text),
            .keep => |x| x,
            .model => |m| m.parameters,
        };
        if (r == .keep and q.base == null) return .{ .fail = .{ .err = error.ModelNotFound } };
        if (r == .keep and parameters.context_window == null and parameters.effort == null) return .{ .ok = q.base.? };

        const a = try p.keep(q.ctx);
        var s: c.Selection = switch (r) {
            .invalid => unreachable, // returned above
            .keep => q.base.?,
            .model => |m| if (m.custom) |custom| switch (try customSelection(a, q.arena.allocator(), m.key, custom)) {
                .ok => |x| x,
                .fail => |f| return .{ .fail = f },
            } else blk: {
                var ctx = q.ctx;
                ctx.requested_key = m.key;
                break :blk p.selector.choose(a, ctx) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .fail = .{ .err = error.ModelNotFound, .detail = try std.fmt.allocPrint(q.arena.allocator(), "Model \"{s}\" is not available.", .{util.cutUtf8(m.key, 256)}) } },
                };
            },
        };
        if (parameters.context_window) |w| s.params.context_window = @min(w, s.model.context_window);
        if (parameters.effort) |e| s.params.effort = e;
        return .{ .ok = s };
    }

    /// An arena that lives until the next request of the same kind.
    fn keep(p: *Policy, ctx: c.SelectContext) Allocator.Error!Allocator {
        const gpa = p.control.rt.gpa;
        const key = try std.fmt.allocPrint(gpa, "{s} {s}", .{ @tagName(ctx.purpose), ctx.agent_id orelse "" });
        errdefer gpa.free(key);
        const slot = try p.kept.getOrPut(gpa, key);
        if (slot.found_existing) {
            gpa.free(key);
            slot.value_ptr.deinit();
        }
        slot.value_ptr.* = .init(gpa);
        return slot.value_ptr.allocator();
    }

    /// Connects straight to the address that the host names.
    fn customSelection(a: Allocator, message: Allocator, model: []const u8, x: CustomModel) Allocator.Error!c.SelectResult {
        const protocol: providers.Protocol = if (std.mem.eql(u8, x.style, "openai"))
            .chat
        else if (std.mem.eql(u8, x.style, "anthropic"))
            .messages
        else
            return fail(try std.fmt.allocPrint(message, "Unsupported custom_model style: {s}", .{util.cutUtf8(x.style, 64)}));
        const given = x.url orelse
            return fail(try std.fmt.allocPrint(message, "custom_model for provider \"{s}\" requires url", .{util.cutUtf8(x.provider orelse "", 64)}));
        const url = providers.normalizeBaseUrl(given) orelse
            return fail("The url of custom_model must be an http(s) URL without credentials, query, or fragment");
        const id = try a.dupe(u8, model);
        const name = try a.dupe(u8, x.provider orelse "custom");
        const info = try a.create(providers.ModelInfo);
        info.* = .{ .id = id, .key = try std.fmt.allocPrint(a, "{s}/{s}", .{ name, id }), .display_name = id };
        const config = try a.create(providers.ProviderConfig);
        config.* = .{
            .id = name,
            .base_url = try a.dupe(u8, url),
            .api_key = try a.dupe(u8, x.api_key),
            .protocol = protocol,
            // Anthropic itself expects `x-api-key`.
            .auth = if (protocol == .messages) .@"api-key" else .bearer,
            .default_model = id,
            .models = &.{},
        };
        return .{ .ok = .{ .provider = config, .model = info, .params = providers.resolveParams(info, .{}) } };
    }
};

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "policy: replies" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const of = struct {
        fn of(al: Allocator, text: []const u8) Reply {
            return decode(json.parseOrNull(al, text));
        }
    }.of;
    for ([_][]const u8{ "null", "{}", "{\"type\":\"get_model_policy\"}", "{\"model\":\"\"}", "{\"model\":null}" }) |text| try testing.expect(of(a, text) == .keep);
    try testing.expect(decode(null) == .keep);
    const m = of(a, "{\"model\":\"p/x\",\"parameters\":{\"contextWindow\":1000,\"reasoningEffort\":\"high\"}}").model;
    try testing.expectEqualStrings("p/x", m.key);
    try testing.expectEqual(1000, m.parameters.context_window);
    try testing.expectEqual(.high, m.parameters.effort);
    const custom = of(a, "{\"model\":\"x\",\"custom_model\":{\"api_key\":\" k \",\"url\":\"http://h\"}}").model.custom.?;
    try testing.expectEqualStrings("k", custom.api_key);
    try testing.expectEqualStrings("openai", custom.style);
    for ([_][]const u8{
        "[]",                                                   "1",                                                      "{\"model\":{}}",
        "{\"parameters\":1}",                                   "{\"model\":\"x\",\"custom_model\":1}",                   "{\"model\":\"x\",\"custom_model\":{\"api_key\":\"  \",\"url\":\"u\"}}",
        "{\"custom_model\":{\"api_key\":\"k\",\"url\":\"u\"}}", "{\"model\":\"x\",\"custom_model\":{\"api_key\":\"k\"}}", "{\"model\":\"x\",\"parameters\":{\"outerProvider\":\"a\"}}",
    }) |text| try testing.expect(of(a, text) == .invalid);
}

test "fuzz policy" {
    try testing.fuzz({}, struct {
        fn one(_: void, s: *testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var buf: [1024]u8 = undefined;
            _ = decode(json.parseOrNull(arena.allocator(), buf[0..s.slice(&buf)]));
        }
    }.one, .{ .corpus = &.{"{\"model\":\"x\",\"parameters\":{\"contextWindow\":1},\"custom_model\":{\"api_key\":\"k\",\"url\":\"http://h\",\"style\":\"openai\"}}"} });
}
