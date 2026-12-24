//! Provider-neutral conversation and model types, shaped after Anthropic
//! Messages. The four wire protocols convert to and from these.

const std = @import("std");
const json = @import("../base/json.zig");
const providers = @import("../config/providers.zig");
const Cancel = @import("../runtime/Cancel.zig");
const Allocator = std.mem.Allocator;

pub const Role = enum { user, assistant };

pub const ImageSource = union(enum) {
    base64: struct { media_type: []const u8, data: []const u8 },
    url: []const u8,

    pub fn clone(s: ImageSource, a: Allocator) Allocator.Error!ImageSource {
        return switch (s) {
            .base64 => |b| .{ .base64 = .{ .media_type = try a.dupe(u8, b.media_type), .data = try a.dupe(u8, b.data) } },
            .url => |u| .{ .url = try a.dupe(u8, u) },
        };
    }

    pub fn toJson(s: ImageSource, a: Allocator) Allocator.Error!json.Value {
        return switch (s) {
            .base64 => |b| json.object(a, .{ .type = "image", .source = .{ .type = "base64", .media_type = b.media_type, .data = b.data } }),
            .url => |u| json.object(a, .{ .type = "image", .source = .{ .type = "url", .url = u } }),
        };
    }

    pub fn dataUrl(s: ImageSource, a: Allocator) Allocator.Error![]const u8 {
        return switch (s) {
            .base64 => |b| std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ b.media_type, b.data }),
            .url => |u| a.dupe(u8, u),
        };
    }
};

pub const Block = union(enum) {
    text: struct { text: []const u8, cache: bool = false },
    image: ImageSource,
    /// `replay` is the Responses reasoning item this block came from.
    thinking: struct { text: []const u8, signature: ?[]const u8 = null, replay: ?json.Value = null },
    redacted_thinking: struct { data: []const u8, replay: ?json.Value = null },
    /// `input` is always an object. `raw_input` keeps arguments that were not.
    /// `replay` is a Gemini thought signature.
    tool_use: struct { id: []const u8, name: []const u8, input: json.Value, raw_input: ?[]const u8 = null, replay: ?json.Value = null },
    /// `content` is a string or an array of content blocks.
    tool_result: struct { tool_use_id: []const u8, content: json.Value, is_error: bool = false },

    pub fn clone(b: Block, a: Allocator) Allocator.Error!Block {
        return switch (b) {
            .text => |t| .{ .text = .{ .text = try a.dupe(u8, t.text), .cache = t.cache } },
            .image => |img| .{ .image = try img.clone(a) },
            .thinking => |t| .{ .thinking = .{
                .text = try a.dupe(u8, t.text),
                .signature = if (t.signature) |s| try a.dupe(u8, s) else null,
                .replay = if (t.replay) |r| try json.clone(a, r) else null,
            } },
            .redacted_thinking => |t| .{ .redacted_thinking = .{
                .data = try a.dupe(u8, t.data),
                .replay = if (t.replay) |r| try json.clone(a, r) else null,
            } },
            .tool_use => |t| .{ .tool_use = .{
                .id = try a.dupe(u8, t.id),
                .name = try a.dupe(u8, t.name),
                .input = try json.clone(a, t.input),
                .raw_input = if (t.raw_input) |s| try a.dupe(u8, s) else null,
                .replay = if (t.replay) |r| try json.clone(a, r) else null,
            } },
            .tool_result => |t| .{ .tool_result = .{
                .tool_use_id = try a.dupe(u8, t.tool_use_id),
                .content = try json.clone(a, t.content),
                .is_error = t.is_error,
            } },
        };
    }
};

pub const Message = struct {
    role: Role,
    blocks: []const Block,
    /// The id of the provider an answer came from, if known.
    provider: ?[]const u8 = null,

    pub fn clone(m: Message, a: Allocator) Allocator.Error!Message {
        const blocks = try a.alloc(Block, m.blocks.len);
        for (blocks, m.blocks) |*out, b| out.* = try b.clone(a);
        return .{ .role = m.role, .blocks = blocks, .provider = if (m.provider) |p| try a.dupe(u8, p) else null };
    }
};

/// Whether a block of a tool result is a picture.
pub fn isImage(v: json.Value) bool {
    return std.mem.eql(u8, json.str(v, "type"), "image");
}

/// The text of a tool result's content, blocks joined with `sep`.
pub fn resultText(a: Allocator, content: json.Value, sep: []const u8) Allocator.Error![]const u8 {
    switch (content) {
        .string => |s| return s,
        .array => |xs| {
            var out: std.ArrayList(u8) = .empty;
            for (xs.items, 0..) |x, i| {
                if (i > 0) try out.appendSlice(a, sep);
                try out.appendSlice(a, if (isImage(x)) "[image result omitted]" else json.str(x, "text"));
            }
            return out.items;
        },
        else => return "",
    }
}

/// `input` is the complete prompt size; the two cache counters are subsets.
pub const Usage = struct {
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,

    pub fn add(u: *Usage, other: Usage) void {
        u.input +|= other.input;
        u.output +|= other.output;
        u.cache_read +|= other.cache_read;
        u.cache_write +|= other.cache_write;
    }
};

/// Usage totals keyed by the model name the server reported.
pub const UsageByModel = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub const Entry = struct { model: []const u8, usage: Usage };

    /// Copies `model` when it is new.
    pub fn add(u: *UsageByModel, a: Allocator, model: []const u8, usage: Usage) Allocator.Error!void {
        for (u.entries.items) |*e| if (std.mem.eql(u8, e.model, model)) return e.usage.add(usage);
        try u.entries.append(a, .{ .model = try a.dupe(u8, model), .usage = usage });
    }

    pub fn total(u: UsageByModel) Usage {
        var sum: Usage = .{};
        for (u.entries.items) |e| sum.add(e.usage);
        return sum;
    }
};

pub const StopReason = enum { end_turn, tool_use, max_tokens, refusal };
pub const Purpose = enum { main, compact, subagent, web_fetch, hook_prompt, title };

pub const ToolSpec = struct { name: []const u8, description: []const u8, input_schema: json.Value };

/// The model and parameters of one request.
pub const Selection = struct {
    provider: *const providers.ProviderConfig,
    model: *const providers.ModelInfo,
    params: providers.GenParams,

    /// Independent of where the host's policy or a request keeps it.
    pub fn clone(s: Selection, a: Allocator) Allocator.Error!Selection {
        const p = try a.create(providers.ProviderConfig);
        p.* = s.provider.*;
        inline for (.{ "id", "base_url", "api_key", "default_model" }) |name| @field(p, name) = try a.dupe(u8, @field(p, name));
        inline for (comptime std.meta.fieldNames(providers.Routing)) |name| {
            if (@field(p.routing, name)) |text| @field(p.routing, name) = try a.dupe(u8, text);
        }
        const models = try a.alloc(providers.ModelInfo, p.models.len);
        for (models, p.models) |*out, *m| out.* = try cloneModel(m, a);
        p.models = models;
        const own = for (models) |*m| {
            if (std.mem.eql(u8, m.key, s.model.key)) break m;
        } else blk: {
            const m = try a.create(providers.ModelInfo);
            m.* = try cloneModel(s.model, a);
            break :blk m;
        };
        var params = s.params;
        const stop = try a.alloc([]const u8, params.stop.len);
        for (stop, params.stop) |*x, text| x.* = try a.dupe(u8, text);
        params.stop = stop;
        return .{ .provider = p, .model = own, .params = params };
    }

    fn cloneModel(m: *const providers.ModelInfo, a: Allocator) Allocator.Error!providers.ModelInfo {
        var out = m.*;
        inline for (.{ "id", "key", "display_name" }) |name| @field(out, name) = try a.dupe(u8, @field(out, name));
        out.thinking_modes = try a.dupe(providers.ThinkingMode, m.thinking_modes);
        out.efforts = try a.dupe(providers.Effort, m.efforts);
        return out;
    }
};

pub const Request = struct {
    purpose: Purpose = .main,
    session_id: []const u8,
    /// Stays the same when the provider repeats the request.
    request_id: []const u8,
    system: []const Block,
    messages: []const Message,
    tools: []const ToolSpec,
    /// Overrides the selection's limit.
    max_output_tokens: ?u32 = null,
    cancel: *const Cancel,
    /// For hooks that run before the request.
    selection: ?*const Selection = null,
    /// For what those hooks add; lives as long as the request.
    arena: ?Allocator = null,
    /// True while retrying with an uncommitted recovery projection (I1/N3);
    /// before_request compaction must not run on this retry.
    recovering: bool = false,
};

pub const Delta = union(enum) {
    text: []const u8,
    thinking: []const u8,
    signature: []const u8,
    input_json: []const u8,
};

/// Delivered on the main thread in stream order. `message_complete` or
/// `failed` is always the last event.
pub const Event = union(enum) {
    message_start: struct { id: []const u8, model: []const u8, usage: Usage },
    block_start: struct { index: u32, block: Block },
    block_delta: struct { index: u32, delta: Delta },
    block_complete: struct { index: u32, block: Block },
    message_complete: Response,
    failed: ModelError,
};

pub const CutTool = struct { id: []const u8, name: []const u8 };

pub const Response = struct {
    id: []const u8,
    model: []const u8,
    blocks: []const Block,
    /// null only inside `ModelError.partial`.
    stop_reason: ?StopReason,
    usage: Usage,
    /// Tool calls whose arguments were cut off.
    abandoned_tools: []const CutTool = &.{},
    /// Client-generated, one per logical request.
    request_id: []const u8,
    /// Input tokens over the context window; null while incomplete.
    context_usage_ratio: ?f64 = null,
};

pub const ErrorKind = enum {
    prompt_too_long,
    quota_exhausted,
    auth,
    rate_limited,
    model_not_found,
    invalid_request,
    server,
    network,
    protocol,
    empty_completion,
    unknown,
};

pub const ModelError = struct {
    kind: ErrorKind,
    /// Already redacted.
    message: []const u8,
    /// Copied to `result.error_code`.
    code: ?[]const u8 = null,
    status: ?u16 = null,
    /// Copied to `result.error_message`.
    provider_message: ?[]const u8 = null,
    /// Parsed provider error text (from JSON `error.message` or plain-text body),
    /// kept separate from `provider_message` so recovery classifiers never scan
    /// raw JSON debug payloads.
    detail: ?[]const u8 = null,
    /// Parsed `error.param` from provider JSON error envelopes, when present.
    error_param: ?[]const u8 = null,
    /// Why a stream stopped, for the reminder sent with the next request.
    interruption: Interruption = .other,
    /// Set when output was already delivered.
    partial: ?Response = null,

    /// What a result says about it, without the output.
    pub fn clone(e: *const ModelError, a: Allocator) Allocator.Error!ModelError {
        return .{
            .kind = e.kind,
            .message = try a.dupe(u8, e.message),
            .code = if (e.code) |s| try a.dupe(u8, s) else null,
            .status = e.status,
            .provider_message = if (e.provider_message) |s| try a.dupe(u8, s) else null,
            .detail = if (e.detail) |s| try a.dupe(u8, s) else null,
            .error_param = if (e.error_param) |s| try a.dupe(u8, s) else null,
        };
    }
};

pub const Interruption = enum {
    ended_early,
    read_timeout,
    connection_closed,
    server,
    rate_limited,
    other,

    pub fn describe(i: Interruption) []const u8 {
        return switch (i) {
            .ended_early => "the response stream ended before completion",
            .read_timeout => "the response read timed out",
            .connection_closed => "the upstream connection was closed",
            .server => "the upstream service was temporarily unavailable",
            .rate_limited => "the upstream service was temporarily rate limited",
            .other => "a transient request failure occurred",
        };
    }
};

test "types: usage totals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var u: UsageByModel = .{};
    try u.add(arena.allocator(), "a", .{ .input = 1 });
    try u.add(arena.allocator(), "b", .{ .output = 2 });
    try u.add(arena.allocator(), "a", .{ .input = 3, .cache_read = 1 });
    try std.testing.expectEqual(2, u.entries.items.len);
    try std.testing.expectEqual(Usage{ .input = 4, .output = 2, .cache_read = 1 }, u.total());
}
