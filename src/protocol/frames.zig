//! Encodes output frames as JSON values. Shapes follow QC
//! `engine/headless-projection.ts` and were checked against captured output.

const std = @import("std");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const time = @import("../base/time.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

const protocol_version = "1.5.0";
const synthetic_model = "<synthetic>";
const max_turns_code = 47902;
const refusal_code = 406;

pub const Encoder = struct {
    arena: Allocator,
    io: std.Io,
    scope: *const c.Scope,
    /// Show token counts where they are hidden by default.
    expose_usage: bool = false,

    /// Appends the frames that `f` turns into; one for all but stream events.
    pub fn encode(e: Encoder, f: c.Frame, out: *std.ArrayList(Value)) Allocator.Error!void {
        switch (f) {
            .init => |i| try out.append(e.arena, try e.initFrame(i)),
            .assistant => |a| try out.append(e.arena, try e.assistant(a)),
            .synthetic => |text| try out.append(e.arena, try e.synthetic(text)),
            .user => |u| try out.append(e.arena, try e.user(u)),
            .user_replay => |u| try out.append(e.arena, try json.object(e.arena, .{
                .type = "user",
                .message = .{ .role = "user", .content = u.content },
                .session_id = e.scope.session_id,
                .parent_tool_use_id = null,
                .uuid = try e.arena.dupe(u8, u.uuid),
                .timestamp = u.timestamp,
                .isReplay = true,
            })),
            .stream_event => |s| try e.streamEvents(s.event, s.request_id, out),
            .api_retry => |r| {
                var v = try json.object(e.arena, .{
                    .type = "system",
                    .subtype = "api_retry",
                    .attempt = r.attempt,
                    .max_retries = r.max_retries,
                    .retry_delay_ms = r.delay_ms,
                    .@"error" = if (r.rate_limited) "rate_limit" else "server_error",
                });
                try json.put(e.arena, &v, "error_status", if (r.status) |s| .{ .integer = s } else .null);
                try out.append(e.arena, try e.identify(v));
            },
            .result => |r| try out.append(e.arena, try e.result(r.*)),
            .system => |v| try out.append(e.arena, try e.identify(try json.shallowCopy(e.arena, v))),
            .raw => |v| try out.append(e.arena, v),
        }
    }

    /// Adds a fresh uuid and the session id.
    fn identify(e: Encoder, v: Value) Allocator.Error!Value {
        var o = v;
        const uuid = ids.newUuid(e.io);
        try json.put(e.arena, &o, "uuid", .{ .string = try e.arena.dupe(u8, &uuid) });
        try json.put(e.arena, &o, "session_id", .{ .string = e.scope.session_id });
        return o;
    }

    fn originOf(e: Encoder, kind: c.InputKind) Allocator.Error!Value {
        return switch (kind) {
            .@"task-notification" => json.object(e.arena, .{ .kind = "task-notification" }),
            .peer => |p| json.object(e.arena, .{ .kind = "peer", .from = p.name, .senderTaskId = p.task_id, .name = p.name, .body = p.body }),
        };
    }

    fn parent(e: Encoder) Value {
        return if (e.scope.parent_tool_use_id) |id| .{ .string = id } else .null;
    }

    fn initFrame(e: Encoder, i: c.InitInfo) Allocator.Error!Value {
        var servers = json.emptyArray(e.arena);
        for (i.mcp_servers) |s| try json.push(&servers, try json.object(e.arena, .{ .name = s.name, .status = s.status }));
        return e.identify(try json.object(e.arena, .{
            .type = "system",
            .subtype = "init",
            .apiKeySource = "none",
            .protocol_version = protocol_version,
            .cwd = i.cwd,
            .tools = i.tools,
            .mcp_servers = servers,
            .model = i.model_display,
            .permissionMode = i.permission_mode.wireName(),
            .slash_commands = i.slash_commands,
            .output_style = i.output_style,
            .agents = i.agents,
            .skills = i.skills,
            .plugins = json.emptyArray(e.arena),
            .capabilities = i.capabilities,
            .fast_mode_state = "off",
        }));
    }

    // ---- messages -----------------------------------------------------------

    const UsageOptions = struct { request_id: []const u8 = "", ratio: ?f64 = null, hidden: bool = false };

    fn usage(e: Encoder, u: types.Usage, o: UsageOptions) Allocator.Error!Value {
        const shown: types.Usage = if (o.hidden and !e.expose_usage) .{} else u;
        return json.object(e.arena, .{
            .input_tokens = shown.input,
            .cache_creation_input_tokens = shown.cache_write,
            .cache_read_input_tokens = shown.cache_read,
            .output_tokens = shown.output,
            .server_tool_use = .{ .web_search_requests = 0, .web_fetch_requests = 0 },
            .service_tier = "standard",
            .cache_creation = .{ .ephemeral_1h_input_tokens = 0, .ephemeral_5m_input_tokens = 0 },
            .inference_geo = "",
            .iterations = json.emptyArray(e.arena),
            .speed = "standard",
            .request_id = @as(?[]const u8, if (o.request_id.len > 0) o.request_id else null),
            .context_usage_ratio = o.ratio,
        });
    }

    fn message(e: Encoder, id: []const u8, model: []const u8, stop: ?types.StopReason, usage_value: Value, content: []const Value) Allocator.Error!Value {
        var list = json.emptyArray(e.arena);
        for (content) |x| try json.push(&list, x);
        return json.object(e.arena, .{
            .id = id,
            .type = "message",
            .role = "assistant",
            .model = model,
            .stop_reason = stopValue(stop),
            .stop_sequence = null,
            .container = null,
            .context_management = null,
            .usage = usage_value,
            .content = list,
        });
    }

    fn assistant(e: Encoder, a: c.Frame.Assistant) Allocator.Error!Value {
        const m = a.message;
        const usage_value = if (a.partial)
            try e.usage(m.usage, .{ .request_id = m.request_id, .hidden = true })
        else if (a.final)
            try e.usage(m.usage, .{ .request_id = m.request_id, .ratio = m.context_usage_ratio })
        else
            try e.usage(.{}, .{});
        const stop = if (a.final and !a.partial) m.stop_reason else null;
        const content = try e.block(m.blocks[a.block_index]);
        return json.object(e.arena, .{
            .type = "assistant",
            .message = try e.message(m.id, m.model, stop, usage_value, &.{content}),
            .parent_tool_use_id = e.parent(),
            .aborted = @as(?bool, if (a.aborted) true else null),
            .uuid = @as([]const u8, try e.arena.dupe(u8, &a.uuid)),
            .session_id = e.scope.session_id,
        });
    }

    fn synthetic(e: Encoder, text: []const u8) Allocator.Error!Value {
        const id = ids.newUuid(e.io);
        const content = try json.object(e.arena, .{ .type = "text", .text = text, .citations = null });
        return e.identify(try json.object(e.arena, .{
            .type = "assistant",
            .message = try e.message(try e.arena.dupe(u8, &id), synthetic_model, null, try e.usage(.{}, .{}), &.{content}),
            .parent_tool_use_id = e.parent(),
        }));
    }

    fn block(e: Encoder, b: types.Block) Allocator.Error!Value {
        return switch (b) {
            .text => |t| json.object(e.arena, .{ .type = "text", .text = t.text, .citations = null }),
            .image => |img| img.toJson(e.arena),
            .thinking => |t| json.object(e.arena, .{ .type = "thinking", .thinking = t.text, .signature = t.signature orelse "", .reasoning_item = t.replay }),
            .redacted_thinking => |t| json.object(e.arena, .{ .type = "redacted_thinking", .data = t.data, .reasoning_item = t.replay }),
            .tool_use => |t| json.object(e.arena, .{ .type = "tool_use", .id = t.id, .name = t.name, .input = t.input, .thoughtSignature = t.replay }),
            .tool_result => |t| json.object(e.arena, .{
                .type = "tool_result",
                .tool_use_id = t.tool_use_id,
                .is_error = @as(?bool, if (t.is_error) true else null),
                .content = t.content,
            }),
        };
    }

    fn user(e: Encoder, u: c.Frame.User) Allocator.Error!Value {
        const content = if (u.block == .text)
            try json.object(e.arena, .{ .type = "text", .text = u.block.text.text })
        else
            try e.block(u.block);
        const origin: ?Value = if (u.origin) |kind| try e.originOf(kind) else null;
        var meta: ?Value = null;
        if (u.denial_kind) |kind| if (u.block == .tool_result) {
            meta = json.emptyArray(e.arena);
            try json.push(&meta.?, try json.object(e.arena, .{ .id = u.block.tool_result.tool_use_id, .non_execution_kind = kind }));
        };
        return json.object(e.arena, .{
            .type = "user",
            .hook_event = u.hook_event,
            .display_reason = u.display_reason,
            .approval = u.approval,
            .origin = origin,
            .tool_result_meta = meta,
            .message = .{ .role = "user", .content = .{content} },
            .parent_tool_use_id = e.parent(),
            .session_id = e.scope.session_id,
            .uuid = @as([]const u8, try e.arena.dupe(u8, &u.uuid)),
            .timestamp = try time.iso(e.arena, u.timestamp_ms),
            .isSynthetic = u.synthetic,
            .isReplay = @as(?bool, if (u.replay) true else null),
            .tool_use_result = u.structured,
        });
    }

    // ---- stream events ------------------------------------------------------

    fn streamEvents(e: Encoder, event: types.Event, request_id: []const u8, out: *std.ArrayList(Value)) Allocator.Error!void {
        const a = e.arena;
        switch (event) {
            .message_start => |m| try e.streamEvent(out, .{
                .type = "message_start",
                .message = try e.message(m.id, m.model, null, try e.usage(m.usage, .{ .request_id = request_id, .hidden = true }), &.{}),
            }),
            .block_start => |b| {
                try e.streamEvent(out, .{ .type = "content_block_start", .index = b.index, .content_block = try e.block(b.block) });
            },
            .block_delta => |d| {
                const delta = switch (d.delta) {
                    .text => |s| try json.object(a, .{ .type = "text_delta", .text = s }),
                    .thinking => |s| try json.object(a, .{ .type = "thinking_delta", .thinking = s }),
                    .signature => |s| try json.object(a, .{ .type = "signature_delta", .signature = s }),
                    .input_json => |s| try json.object(a, .{ .type = "input_json_delta", .partial_json = s }),
                };
                try e.streamEvent(out, .{ .type = "content_block_delta", .index = d.index, .delta = delta });
            },
            .block_complete => |b| try e.streamEvent(out, .{
                .type = "content_block_stop",
                .index = b.index,
                .reasoning_item = @as(?Value, if (b.block == .thinking) b.block.thinking.replay else null),
            }),
            .message_complete => |r| {
                try e.streamEvent(out, .{
                    .type = "message_delta",
                    .context_management = null,
                    .delta = .{ .stop_reason = stopValue(r.stop_reason), .stop_sequence = null, .container = null },
                    .usage = try e.usage(r.usage, .{ .request_id = request_id, .ratio = r.context_usage_ratio, .hidden = true }),
                });
                try e.streamEvent(out, .{ .type = "message_stop" });
            },
            .failed => {},
        }
    }

    fn streamEvent(e: Encoder, out: *std.ArrayList(Value), fields: anytype) Allocator.Error!void {
        try out.append(e.arena, try e.identify(try json.object(e.arena, .{
            .type = "stream_event",
            .event = try json.object(e.arena, fields),
            .parent_tool_use_id = e.parent(),
        })));
    }

    // ---- result -------------------------------------------------------------

    fn result(e: Encoder, r: c.TurnResult) Allocator.Error!Value {
        const a = e.arena;
        const ok = r.outcome == .end_turn;
        var by_model = json.emptyObject();
        var used: types.UsageByModel = .{};
        for ([_]types.UsageByModel{ r.usage, r.agent_usage }) |list| for (list.entries.items) |m| try used.add(a, m.model, m.usage);
        for (used.entries.items) |m| {
            const u: types.Usage = if (e.expose_usage) m.usage else .{};
            try json.put(a, &by_model, m.model, try json.object(a, .{
                .inputTokens = u.input,
                .outputTokens = u.output,
                .cacheReadInputTokens = u.cache_read,
                .cacheCreationInputTokens = u.cache_write,
                .webSearchRequests = 0,
                .costUSD = 0,
                .contextWindow = 0,
                .maxOutputTokens = 0,
            }));
        }
        var v = try json.object(a, .{
            .type = "result",
            .subtype = @as([]const u8, if (ok) "success" else if (r.outcome == .max_turns) "error_max_turns" else "error_during_execution"),
            .duration_ms = r.duration_ms,
            .duration_api_ms = r.api_ms,
            .is_error = !ok,
            .num_turns = r.num_turns,
            .result = @as(?[]const u8, if (ok) r.text else null),
            .stop_reason = stopValue(r.stop_reason),
            .total_cost_usd = 0,
            .total_credits = 0,
            .usage = if (r.shown_usage) |u| try e.usage(u, .{}) else try e.usage(r.usage.total(), .{ .request_id = r.last_request_id, .ratio = r.context_usage_ratio, .hidden = true }),
            .modelUsage = by_model,
            .permission_denials = r.denials,
        });
        if (!ok) {
            var errors = json.emptyArray(a);
            try json.push(&errors, .{ .string = try errorText(a, r) });
            try json.put(a, &v, "errors", errors);
        }
        const terminal: ?[]const u8 = r.terminal orelse if (r.outcome == .max_turns)
            "max_turns"
        else if (r.aborted_while) |w| switch (w) {
            .streaming => "aborted_streaming",
            .tools => "aborted_tools",
        } else null;
        if (terminal) |t| try json.put(a, &v, "terminal_reason", .{ .string = t });
        const number: ?u32 = r.numeric_code orelse switch (r.outcome) {
            .max_turns => max_turns_code,
            .refusal => refusal_code,
            else => null,
        };
        if (number) |n| {
            try json.put(a, &v, "error_code", .{ .integer = n });
        } else if (r.err) |err| {
            if (err.code) |code| try json.put(a, &v, "error_code", .{ .string = code });
            if (err.provider_message) |m| try json.put(a, &v, "error_message", .{ .string = m });
        }
        if (!r.not_started or r.refused) try json.put(a, &v, "fast_mode_state", .{ .string = "off" });
        if (r.origin) |kind| try json.put(a, &v, "origin", try e.originOf(kind));
        if (r.hook_event) |he| try json.put(a, &v, "hook_event", .{ .string = he });
        if (r.display_reason) |dr| if (dr.len > 0) try json.put(a, &v, "display_reason", .{ .string = dr });
        return e.identify(v);
    }
};

/// Why a Turn failed, for the user.
pub fn errorText(arena: Allocator, r: c.TurnResult) Allocator.Error![]const u8 {
    return switch (r.outcome) {
        .end_turn => "",
        .max_turns => std.fmt.allocPrint(arena, "Reached maximum number of turns ({d})", .{r.max_turns}),
        .aborted => "Operation aborted",
        .refusal, .err => if (r.err) |e| e.message else "Unknown error",
    };
}

/// null becomes an explicit JSON null.
fn stopValue(s: ?types.StopReason) Value {
    return if (s) |x| .{ .string = @tagName(x) } else .null;
}

// ---- tests ------------------------------------------------------------------

const TestFrames = struct {
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    scope: c.Scope = undefined,
    expose: bool = false,

    fn init(t: *TestFrames) void {
        t.scope.session_id = "SID";
        t.scope.parent_tool_use_id = null;
    }

    /// Encodes `f` with every generated uuid replaced.
    fn expect(t: *TestFrames, f: c.Frame, want: []const []const u8) !void {
        const a = t.arena.allocator();
        var out: std.ArrayList(Value) = .empty;
        try (Encoder{ .arena = a, .io = std.testing.io, .scope = &t.scope, .expose_usage = t.expose }).encode(f, &out);
        try std.testing.expectEqual(want.len, out.items.len);
        for (out.items, want) |got, w| {
            const text = try json.stringifyOpts(a, got, .{ .sort_keys = false });
            var i: usize = 0;
            while (i + 36 <= text.len) : (i += 1) if (ids.isUuid(text[i..][0..36])) @memcpy(text[i..][0..36], "00000000-0000-0000-0000-000000000000");
            const clean = try std.mem.replaceOwned(u8, a, text, "00000000-0000-0000-0000-000000000000", "U");
            try std.testing.expectEqualStrings(w, clean);
        }
    }
};

const usage_tail = "\"server_tool_use\":{\"web_search_requests\":0,\"web_fetch_requests\":0},\"service_tier\":\"standard\",\"cache_creation\":{\"ephemeral_1h_input_tokens\":0,\"ephemeral_5m_input_tokens\":0},\"inference_geo\":\"\",\"iterations\":[],\"speed\":\"standard\"";
const zero_usage = "{\"input_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":0," ++ usage_tail;

test "frames: assistant blocks, only the last with usage" {
    var t: TestFrames = .{};
    defer t.arena.deinit();
    t.init();
    const r: types.Response = .{
        .id = "m1",
        .model = "x",
        .blocks = &.{ .{ .thinking = .{ .text = "hmm" } }, .{ .text = .{ .text = "a\u{2028}b" } } },
        .stop_reason = .end_turn,
        .usage = .{ .input = 10, .output = 2, .cache_read = 4 },
        .request_id = "RID",
        .context_usage_ratio = 0.5,
    };
    const uuid = ids.newUuid(std.testing.io);
    const head = "{\"type\":\"assistant\",\"message\":{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"x\",\"stop_reason\":";
    const mid = ",\"stop_sequence\":null,\"container\":null,\"context_management\":null,\"usage\":";
    const tail = "},\"parent_tool_use_id\":null,\"uuid\":\"U\",\"session_id\":\"SID\"}";
    try t.expect(.{ .assistant = .{ .message = &r, .block_index = 0, .uuid = uuid, .final = false } }, &.{
        head ++ "null" ++ mid ++ zero_usage ++ "},\"content\":[{\"type\":\"thinking\",\"thinking\":\"hmm\",\"signature\":\"\"}]" ++ tail,
    });
    try t.expect(.{ .assistant = .{ .message = &r, .block_index = 1, .uuid = uuid, .final = true } }, &.{
        head ++ "\"end_turn\"" ++ mid ++ "{\"input_tokens\":10,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":4,\"output_tokens\":2," ++ usage_tail ++ ",\"request_id\":\"RID\",\"context_usage_ratio\":0.5},\"content\":[{\"type\":\"text\",\"text\":\"a\\u2028b\",\"citations\":null}]" ++ tail,
    });
    // While streaming the counts are hidden, unless exposed.
    try t.expect(.{ .assistant = .{ .message = &r, .block_index = 1, .uuid = uuid, .final = false, .partial = true } }, &.{
        head ++ "null" ++ mid ++ zero_usage ++ ",\"request_id\":\"RID\"},\"content\":[{\"type\":\"text\",\"text\":\"a\\u2028b\",\"citations\":null}]" ++ tail,
    });
}

test "frames: results" {
    var t: TestFrames = .{};
    defer t.arena.deinit();
    t.init();
    const a = t.arena.allocator();
    var r: c.TurnResult = .{ .outcome = .end_turn, .text = "hi", .stop_reason = .end_turn, .num_turns = 1, .last_request_id = "RID" };
    try r.usage.add(a, "x", .{ .input = 5 });
    const model_zero = "\"modelUsage\":{\"x\":{\"inputTokens\":0,\"outputTokens\":0,\"cacheReadInputTokens\":0,\"cacheCreationInputTokens\":0,\"webSearchRequests\":0,\"costUSD\":0,\"contextWindow\":0,\"maxOutputTokens\":0}}";
    try t.expect(.{ .result = &r }, &.{
        "{\"type\":\"result\",\"subtype\":\"success\",\"duration_ms\":0,\"duration_api_ms\":0,\"is_error\":false,\"num_turns\":1,\"result\":\"hi\",\"stop_reason\":\"end_turn\",\"total_cost_usd\":0,\"total_credits\":0,\"usage\":" ++ zero_usage ++ ",\"request_id\":\"RID\"}," ++ model_zero ++ ",\"permission_denials\":[],\"fast_mode_state\":\"off\",\"uuid\":\"U\",\"session_id\":\"SID\"}",
    });
    var bad: c.TurnResult = .{ .outcome = .err, .not_started = true, .err = .{ .kind = .unknown, .message = "no", .code = "weird", .provider_message = "pm" } };
    const fail_head = "{\"type\":\"result\",\"subtype\":\"error_during_execution\",\"duration_ms\":0,\"duration_api_ms\":0,\"is_error\":true,\"num_turns\":0,\"stop_reason\":null,\"total_cost_usd\":0,\"total_credits\":0,\"usage\":" ++ zero_usage ++ "},\"modelUsage\":{},\"permission_denials\":[],";
    try t.expect(.{ .result = &bad }, &.{fail_head ++ "\"errors\":[\"no\"],\"error_code\":\"weird\",\"error_message\":\"pm\",\"uuid\":\"U\",\"session_id\":\"SID\"}"});
    bad = .{ .outcome = .aborted, .aborted_while = .streaming };
    try t.expect(.{ .result = &bad }, &.{fail_head ++ "\"errors\":[\"Operation aborted\"],\"terminal_reason\":\"aborted_streaming\",\"fast_mode_state\":\"off\",\"uuid\":\"U\",\"session_id\":\"SID\"}"});
}

test "frames: exposed usage, tool results and stream events" {
    var t: TestFrames = .{ .expose = true };
    defer t.arena.deinit();
    t.init();
    t.scope.parent_tool_use_id = "P";
    const uuid = ids.newUuid(std.testing.io);
    try t.expect(.{ .user = .{
        .block = .{ .tool_result = .{ .tool_use_id = "c", .content = .{ .string = "out" } } },
        .uuid = uuid,
        .timestamp_ms = 1767323045678,
        .structured = json.emptyObject(),
    } }, &.{"{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"c\",\"content\":\"out\"}]},\"parent_tool_use_id\":\"P\",\"session_id\":\"SID\",\"uuid\":\"U\",\"timestamp\":\"2026-01-02T03:04:05.678Z\",\"isSynthetic\":false,\"tool_use_result\":{}}"});
    const done: types.Response = .{ .id = "", .model = "", .blocks = &.{}, .stop_reason = .tool_use, .usage = .{ .input = 3 }, .request_id = "RID", .context_usage_ratio = 0.25 };
    const tail = ",\"parent_tool_use_id\":\"P\",\"uuid\":\"U\",\"session_id\":\"SID\"}";
    try t.expect(.{ .stream_event = .{ .event = .{ .message_complete = done }, .request_id = "RID" } }, &.{
        "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_delta\",\"context_management\":null,\"delta\":{\"stop_reason\":\"tool_use\",\"stop_sequence\":null,\"container\":null},\"usage\":{\"input_tokens\":3,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":0," ++ usage_tail ++ ",\"request_id\":\"RID\",\"context_usage_ratio\":0.25}}" ++ tail,
        "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_stop\"}" ++ tail,
    });
}

test "frames: init carries output_style" {
    var t: TestFrames = .{};
    defer t.arena.deinit();
    t.init();
    const a = t.arena.allocator();
    var out: std.ArrayList(Value) = .empty;
    try (Encoder{ .arena = a, .io = std.testing.io, .scope = &t.scope }).encode(.{ .init = .{
        .cwd = "/w",
        .model_display = "m",
        .permission_mode = .default,
        .output_style = "pirate",
    } }, &out);
    try std.testing.expectEqual(1, out.items.len);
    try std.testing.expectEqualStrings("pirate", json.str(out.items[0], "output_style"));
}
