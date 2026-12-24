//! Turns transport and protocol failures into `ModelError`: wording,
//! classification, error codes and redaction. Follows QC
//! `provider/modelInferenceError.ts` and `impl/customModelProvider.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const ErrorKind = types.ErrorKind;
const ModelError = types.ModelError;

pub const incomplete_code = "incomplete_stream";
pub const network_code = "network_failure";
pub const empty_code = "empty_assistant_completion";
/// QC's code for a problem on the custom provider's side.
const provider_code = "200001";
const max_body_chars = 2000;

pub const Failure = union(enum) {
    /// A response with a status other than 2xx.
    http: struct { operation: []const u8, status: u16, body: []const u8 },
    /// An error reported inside a 2xx stream.
    /// `status` is the HTTP status it stands for, if the protocol names one.
    stream: struct { message: []const u8, code: ?[]const u8 = null, body: []const u8 = "", status: ?u16 = null },
    /// The stream broke the protocol.
    malformed: []const u8,
    /// Connection problems, including timeouts.
    network: struct { message: []const u8, interruption: types.Interruption = .connection_closed },
    /// The stream ended without a final event.
    incomplete,
    empty: EmptyCompletion,
};

pub const EmptyCompletion = struct {
    transport: []const u8,
    blocks: usize,
    reasoning_blocks: usize,
    text_chars: usize,
};

/// Everything in the result is allocated in `arena`; `api_key` never appears.
pub fn describe(arena: Allocator, failure: Failure, api_key: []const u8) Allocator.Error!ModelError {
    var e: ModelError = switch (failure) {
        .http => |h| try describeHttp(arena, h.operation, h.status, h.body, api_key),
        .stream => |s| blk: {
            const body = parseBody(arena, s.body);
            const code = body.code orelse s.code;
            const kind = fromCode(code) orelse if (s.status) |x| fromStatus(x) else .unknown;
            // Some servers nest the message where the protocol does not have it.
            const missing = if (body.message) |m| m.len > 0 and std.mem.find(u8, s.message, m) == null else false;
            break :blk .{
                .kind = promptKind(kind, body.message orelse s.message),
                .message = if (missing) try std.fmt.allocPrint(arena, "{s}: {s}", .{ s.message, body.message.? }) else s.message,
                .code = code,
                .status = s.status,
                .detail = body.message orelse plainTextDetail(s.message),
                .error_param = body.param,
            };
        },
        .malformed => |m| .{ .kind = .protocol, .message = m, .code = provider_code, .provider_message = m },
        .network => |n| .{ .kind = .network, .message = n.message, .code = network_code, .interruption = n.interruption },
        .incomplete => .{ .kind = .network, .message = "Model stream ended before completion", .code = incomplete_code, .interruption = .ended_early },
        .empty => |x| .{
            .kind = .empty_completion,
            .message = try std.fmt.allocPrint(
                arena,
                "Empty assistant completion: model ended the turn without answer text or a tool call (reason={s}, transport={s}, contentBlockCount={d}, reasoningBlockCount={d}, textCharacterCount={d}, serverRequestId=)",
                .{ if (x.reasoning_blocks > 0) "reasoning_only" else "no_visible_content", x.transport, x.blocks, x.reasoning_blocks, x.text_chars },
            ),
            .code = empty_code,
        },
    };
    if (e.kind == .server) e.interruption = .server;
    if (e.kind == .rate_limited) e.interruption = .rate_limited;
    e.message = try redact(arena, e.message, api_key);
    if (e.provider_message) |m| e.provider_message = try redact(arena, m, api_key);
    if (e.detail) |m| e.detail = try redact(arena, m, api_key);
    if (e.error_param) |m| e.error_param = try redact(arena, m, api_key);
    if (e.code) |c| e.code = try redact(arena, c, api_key);
    return e;
}

fn plainTextDetail(raw: []const u8) ?[]const u8 {
    const trimmed = util.trimSpace(raw);
    if (trimmed.len == 0) return null;
    if (trimmed[0] == '{' or trimmed[0] == '[' or trimmed[0] == '<') return null;
    if (std.mem.findAny(u8, trimmed, "\r\n{}") != null) return null;
    return trimmed;
}

fn describeHttp(arena: Allocator, operation: []const u8, status: u16, raw: []const u8, api_key: []const u8) Allocator.Error!ModelError {
    // Redacted before the cut, which could leave a part of the key.
    const shown = cutChars(if (raw.len > max_body_chars) try redact(arena, raw, api_key) else raw, max_body_chars);
    var message = if (shown.len > 0)
        try std.fmt.allocPrint(arena, "{s}: HTTP {d}: {s}", .{ operation, status, shown })
    else
        try std.fmt.allocPrint(arena, "{s}: HTTP {d}", .{ operation, status });
    const body = parseBody(arena, raw);
    const kind = promptKind(fromCode(body.code) orelse fromStatus(status), body.message orelse message);
    // The body is JSON, so its message may be escaped there; repeat it then.
    if (body.message) |m| if (m.len > 0 and std.mem.find(u8, message, m) == null) {
        message = try std.fmt.allocPrint(arena, "{s}: {s}", .{ message, m });
    };
    var e: ModelError = .{
        .kind = kind,
        .message = message,
        .code = body.code,
        .status = status,
        .detail = body.message orelse plainTextDetail(shown),
        .error_param = body.param,
    };
    if (body.code == null) switch (status) {
        400, 403, 404, 405, 502 => {
            e.code = provider_code;
            const m = util.trimSpace(body.message orelse "");
            e.provider_message = if (m.len > 0) body.message.? else message;
        },
        else => {},
    };
    return e;
}

pub fn redact(arena: Allocator, s: []const u8, api_key: []const u8) Allocator.Error![]const u8 {
    if (api_key.len == 0) return s;
    return util.replaceAll(arena, s, api_key, "[REDACTED]");
}

/// The first `max` UTF-16 units of `s`, never splitting a character.
pub fn cutChars(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var units: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        units += if (n == 4) 2 else 1;
        if (units > max) return s[0..i];
        i = @min(i + n, s.len);
    }
    return s;
}

const Body = struct { code: ?[]const u8 = null, message: ?[]const u8 = null, param: ?[]const u8 = null };

fn parseBody(arena: Allocator, text: []const u8) Body {
    if (text.len == 0) return .{};
    const parsed = json.parseOrNull(arena, text) orelse return .{};
    // Gemini `streamGenerateContent` HTTP errors arrive wrapped in a 1-element JSON array.
    const root = switch (parsed) {
        .object => parsed,
        .array => |xs| if (xs.items.len > 0 and xs.items[0] == .object) xs.items[0] else return .{},
        else => return .{},
    };
    const inner = json.get(root, "error") orelse .null;
    const envelope = if (inner == .object) inner else root;
    const message = json.get(envelope, "message") orelse json.get(root, "message") orelse .null;
    const param = json.get(envelope, "param") orelse .null;
    return .{
        .code = codeText(arena, json.get(envelope, "code")),
        .message = json.asStr(message),
        .param = json.asStr(param),
    };
}

pub fn codeText(arena: Allocator, v: ?json.Value) ?[]const u8 {
    return switch (v orelse return null) {
        .string => |s| if (s.len > 0) s else null,
        .integer => |n| std.fmt.allocPrint(arena, "{d}", .{n}) catch null,
        .number_string => |s| s,
        else => null,
    };
}

const code_kinds: std.StaticStringMap(ErrorKind) = .initComptime(.{
    .{ "context_length_exceeded", .prompt_too_long },
    .{ "context_window_exceeded", .prompt_too_long },
    .{ "model_context_window_exceeded", .prompt_too_long },
    .{ "insufficient_quota", .quota_exhausted },
    .{ "authentication_error", .auth },
    .{ "permission_error", .auth },
    .{ "invalid_api_key", .auth },
    .{ "rate_limit_error", .rate_limited },
    .{ "rate_limit_exceeded", .rate_limited },
    .{ "overloaded_error", .server },
    .{ "api_error", .server },
    .{ "server_error", .server },
    .{ "not_found_error", .model_not_found },
    .{ "model_not_found", .model_not_found },
    .{ "invalid_request_error", .invalid_request },
});

fn fromCode(code: ?[]const u8) ?ErrorKind {
    var buf: [64]u8 = undefined;
    const c = code orelse return null;
    if (c.len > buf.len) return null;
    return code_kinds.get(std.ascii.lowerString(&buf, c));
}

pub fn fromStatus(status: u16) ErrorKind {
    return switch (status) {
        413 => .prompt_too_long,
        401, 403 => .auth,
        402 => .quota_exhausted,
        404 => .model_not_found,
        429 => .rate_limited,
        408, 500...999 => .server,
        400, 405...407, 409...412, 414...428, 430...499 => .invalid_request,
        else => .unknown,
    };
}

const prompt_fragments = [_][]const u8{
    "too many tokens",                         "exceeds the limit",               "token limit",
    "prompt is too long",                      "prompt exceeds max length",       "input is too long",
    "input exceeds the context window",        "exceed the configured limit",     "context_length_exceeded",
    "input exceeds the model's context limit", "maximum context length",          "request payload size exceeds",
    "content too large",                       "range of input length should be",
};

fn promptKind(kind: ErrorKind, message: []const u8) ErrorKind {
    if (kind != .invalid_request and kind != .unknown) return kind;
    for (prompt_fragments) |f| if (std.ascii.findIgnoreCase(message, f) != null) return .prompt_too_long;
    if (std.ascii.findIgnoreCase(message, "invalid_argument") != null and std.ascii.findIgnoreCase(message, "token") != null) return .prompt_too_long;
    return kind;
}

test "retry errors: HTTP wording, codes and redaction" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const op = "inference.chatCompletions.stream";
    const e401 = try describe(a, .{ .http = .{ .operation = op, .status = 401, .body = "{\"error\":{\"message\":\"bad key KEY\"}}" } }, "KEY");
    try std.testing.expectEqual(ErrorKind.auth, e401.kind);
    try std.testing.expectEqualStrings("inference.chatCompletions.stream: HTTP 401: {\"error\":{\"message\":\"bad key [REDACTED]\"}}", e401.message);
    try std.testing.expect(e401.code == null and e401.provider_message == null);

    const e400 = try describe(a, .{ .http = .{ .operation = op, .status = 400, .body = "{\"error\":{\"message\":\"KEY no\"}}" } }, "KEY");
    try std.testing.expectEqualStrings("200001", e400.code.?);
    try std.testing.expectEqualStrings("[REDACTED] no", e400.provider_message.?);
    const coded = try describe(a, .{ .http = .{ .operation = op, .status = 400, .body = "{\"error\":{\"code\":\"rate_limit_error\"}}" } }, "");
    try std.testing.expectEqual(ErrorKind.rate_limited, coded.kind);
    try std.testing.expect(coded.provider_message == null);
    const filler: [max_body_chars - 3]u8 = @splat('x');
    const cut = try describe(a, .{ .http = .{ .operation = op, .status = 500, .body = filler ++ "SECRETKEY" } }, "SECRETKEY");
    try std.testing.expect(std.mem.find(u8, cut.message, "SEC") == null);
    const empty = try describe(a, .{ .http = .{ .operation = op, .status = 500, .body = "" } }, "");
    try std.testing.expectEqualStrings("inference.chatCompletions.stream: HTTP 500", empty.message);
}

test "retry errors: classification" {
    const cases = [_]struct { u16, ErrorKind }{
        .{ 413, .prompt_too_long }, .{ 402, .quota_exhausted }, .{ 404, .model_not_found }, .{ 429, .rate_limited },
        .{ 408, .server },          .{ 503, .server },          .{ 422, .invalid_request }, .{ 302, .unknown },
    };
    for (cases) |c| try std.testing.expectEqual(c[1], fromStatus(c[0]));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = try describe(a, .{ .http = .{ .operation = "x", .status = 400, .body = "{\"message\":\"Prompt is too long\"}" } }, "");
    try std.testing.expectEqual(ErrorKind.prompt_too_long, long.kind);
    const busy = try describe(a, .{ .stream = .{ .message = "m", .code = "overloaded_error" } }, "");
    try std.testing.expectEqual(ErrorKind.server, busy.kind);
    try std.testing.expectEqual(types.Interruption.server, busy.interruption);
    const nested = try describe(a, .{ .stream = .{ .message = "Responses stream error: ", .body = "{\"error\":{\"code\":\"server_error\",\"message\":\"broken\"}}" } }, "");
    try std.testing.expectEqualStrings("Responses stream error: : broken", nested.message);
    try std.testing.expectEqual(ErrorKind.server, nested.kind);
    for ([_]struct { u16, ErrorKind }{ .{ 503, .server }, .{ 429, .rate_limited }, .{ 400, .invalid_request } }) |x| {
        try std.testing.expectEqual(x[1], (try describe(a, .{ .stream = .{ .message = "m", .status = x[0] } }, "")).kind);
    }
    try std.testing.expectEqualStrings("incomplete_stream", (try describe(a, .incomplete, "")).code.?);
}

test "retry errors: cutChars counts UTF-16 units" {
    try std.testing.expectEqualStrings("é1", cutChars("é12", 2));
    try std.testing.expectEqualStrings("a", cutChars("a\u{1F600}b", 2));
    try std.testing.expectEqualStrings("ab", cutChars("ab", 5));
}
