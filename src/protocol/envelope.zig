//! Control envelopes of the stdio protocol: parses the lines the host sends
//! and builds the ones it receives. Pure; any input yields one of the cases.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

pub const Request = struct {
    id: []const u8,
    /// `request.subtype`, or `request.type` when there is none.
    name: []const u8,
    body: json.Value,
};

pub const Response = struct {
    id: []const u8,
    result: union(enum) {
        /// The object in `response.response`, or null when it is missing.
        success: ?json.Value,
        failure: struct { message: []const u8, code: ?[]const u8 },
    },
};

pub const Line = union(enum) {
    /// Empty, a heartbeat, or something this program does not know. The text
    /// is for the debug log and never quotes the line.
    skip: []const u8,
    /// Not JSON; ends the session.
    malformed,
    /// The whole message; its content is checked later.
    user: json.Value,
    request: Request,
    /// A request without a usable body, but with an id to answer.
    bad_request: []const u8,
    response: Response,
    /// The host takes back the request with this id.
    cancel: []const u8,
};

/// The kind of a line, for the reader's back pressure.
pub const Kind = enum { ordinary, reply };

pub fn parse(arena: Allocator, raw: []const u8) Allocator.Error!Line {
    const line = util.trimSpace(raw);
    if (line.len == 0) return .{ .skip = "" };
    const v = json.parse(arena, line) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .malformed;
    if (v != .object) return .{ .skip = "stream-json line is not an object" };
    const kind = json.str(v, "type");
    if (kind.len == 0) return .{ .skip = "stream-json line has no type" };
    if (is(kind, "user")) return .{ .user = v };
    if (is(kind, "keep_alive")) return .{ .skip = "" };
    if (is(kind, "control_request")) return parseRequest(v);
    if (is(kind, "control_response")) return parseResponse(v);
    if (isCancel(kind)) return if (requestId(v)) |id| .{ .cancel = id } else .{ .skip = "control cancel without request_id" };
    return .{ .skip = "unknown stream-json message type" };
}

/// Looks at the type only. Replies must reach the main thread even while other
/// lines wait, or a question could never be answered.
pub fn classify(arena: Allocator, line: []const u8) Kind {
    // Ordinary lines can be large, so rule most of them out without parsing.
    if (std.mem.find(u8, line, "\"control_") == null) return .ordinary;
    const v = json.parseBorrowedOrNull(arena, util.trimSpace(line)) orelse return .ordinary;
    const kind = json.str(v, "type");
    return if (is(kind, "control_response") or isCancel(kind)) .reply else .ordinary;
}

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isCancel(kind: []const u8) bool {
    return is(kind, "control_cancel_request") or is(kind, "control_cancel");
}

fn text(v: json.Value, key: []const u8) ?[]const u8 {
    const s = json.asStr(json.get(v, key) orelse return null) orelse return null;
    return if (util.trimSpace(s).len > 0) s else null;
}

fn requestId(v: json.Value) ?[]const u8 {
    return text(v, "request_id") orelse text(v, "requestId");
}

fn parseRequest(v: json.Value) Line {
    const id = requestId(v) orelse return .{ .skip = "control request without request_id" };
    if (json.get(v, "request")) |body| {
        if (body != .object) return .{ .bad_request = id };
        const name = text(body, "subtype") orelse text(body, "type") orelse return .{ .bad_request = id };
        return .{ .request = .{ .id = id, .name = name, .body = body } };
    }
    if (text(v, "subtype")) |name| return .{ .request = .{ .id = id, .name = name, .body = v } };
    return .{ .bad_request = id };
}

fn parseResponse(v: json.Value) Line {
    const body = json.get(v, "response") orelse return .{ .skip = "control response without a body" };
    const id = requestId(body) orelse return .{ .skip = "control response without request_id" };
    const kind = json.str(body, "subtype");
    if (is(kind, "success")) {
        const data = json.get(body, "response") orelse .null;
        return .{ .response = .{ .id = id, .result = .{ .success = if (data == .null) null else data } } };
    }
    // Any other shape still settles the request: waiting for a better answer
    // would hang it.
    return .{ .response = .{ .id = id, .result = .{ .failure = .{
        .message = text(body, "error") orelse "Unknown error",
        .code = text(body, "code"),
    } } } };
}

// ---- building ---------------------------------------------------------------

pub fn request(arena: Allocator, id: []const u8, body: json.Value) Allocator.Error!json.Value {
    return json.object(arena, .{ .type = "control_request", .request_id = id, .request = body });
}

pub fn cancel(arena: Allocator, id: []const u8) Allocator.Error!json.Value {
    return json.object(arena, .{ .type = "control_cancel_request", .request_id = id });
}

/// Without data the field is left out; the SDK reads that as `{}`.
pub fn success(arena: Allocator, id: []const u8, data: ?json.Value) Allocator.Error!json.Value {
    return json.object(arena, .{ .type = "control_response", .response = try json.object(arena, .{
        .subtype = "success",
        .request_id = id,
        .response = data,
    }) });
}

pub fn failure(arena: Allocator, id: []const u8, message: []const u8, code: ?[]const u8) Allocator.Error!json.Value {
    return failureCoded(arena, id, message, code, null);
}

pub fn failureCoded(arena: Allocator, id: []const u8, message: []const u8, code: ?[]const u8, error_code: ?[]const u8) Allocator.Error!json.Value {
    return json.object(arena, .{ .type = "control_response", .response = try json.object(arena, .{
        .subtype = "error",
        .request_id = id,
        .@"error" = message,
        .code = code,
        .error_code = error_code,
    }) });
}

const max_name_bytes = 128;

pub fn unsupportedText(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const shown = util.cutUtf8(name, max_name_bytes);
    return std.fmt.allocPrint(arena, "Unsupported control request type: {f}", .{json.fmtString(shown)});
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "envelope: requests, aliases and names" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = (try parse(a, " {\"type\":\"control_request\",\"request_id\":\"1\",\"request\":{\"subtype\":\"interrupt\",\"type\":\"x\"}} ")).request;
    try testing.expectEqualStrings("1", r.id);
    try testing.expectEqualStrings("interrupt", r.name);
    const old = (try parse(a, "{\"type\":\"control_request\",\"requestId\":\"2\",\"request\":{\"type\":\"set_model\"}}")).request;
    try testing.expectEqualStrings("2", old.id);
    try testing.expectEqualStrings("set_model", old.name);
    const flat = (try parse(a, "{\"type\":\"control_request\",\"request_id\":\"4\",\"subtype\":\"interrupt\",\"cancel_queued\":true}")).request;
    try testing.expectEqualStrings("4", flat.id);
    try testing.expectEqualStrings("interrupt", flat.name);
    try testing.expect(json.boolean(flat.body, "cancel_queued"));
    for ([_][]const u8{
        "{\"type\":\"control_request\",\"request_id\":\"3\"}",
        "{\"type\":\"control_request\",\"request_id\":\"3\",\"request\":[]}",
        "{\"type\":\"control_request\",\"request_id\":\"3\",\"request\":{\"subtype\":7}}",
    }) |s| try testing.expectEqualStrings("3", (try parse(a, s)).bad_request);
    try testing.expect(try parse(a, "{\"type\":\"control_request\",\"request\":{\"subtype\":\"x\"}}") == .skip);
}

test "envelope: replies and cancels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = (try parse(a, "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"requestId\":\"1\",\"response\":{\"a\":1}}}")).response;
    try testing.expectEqualStrings("1", ok.id);
    try testing.expectEqual(1, json.int(ok.result.success.?, "a"));
    const empty = (try parse(a, "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"1\"}}")).response;
    try testing.expect(empty.result.success == null);
    const bad = (try parse(a, "{\"type\":\"control_response\",\"response\":{\"subtype\":\"error\",\"request_id\":\"1\",\"error\":\"no\",\"code\":\"c\"}}")).response;
    try testing.expectEqualStrings("no", bad.result.failure.message);
    try testing.expectEqualStrings("c", bad.result.failure.code.?);
    const odd = (try parse(a, "{\"type\":\"control_response\",\"response\":{\"request_id\":\"1\"}}")).response;
    try testing.expect(odd.result == .failure);
    for ([_][]const u8{ "control_cancel_request", "control_cancel" }) |kind| {
        const line = try std.fmt.allocPrint(a, "{{\"type\":\"{s}\",\"request_id\":\"9\"}}", .{kind});
        try testing.expectEqualStrings("9", (try parse(a, line)).cancel);
        try testing.expectEqual(.reply, classify(a, line));
    }
}

test "envelope: other lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", " \r", "[]", "1", "null", "{}", "{\"type\":1}", "{\"type\":\"x\"}", "{\"type\":\"keep_alive\"}", "{\"type\":\"control_response\"}" }) |s|
        try testing.expect(try parse(a, s) == .skip);
    for ([_][]const u8{ "{", "x", "{}}", "\xff" }) |s| try testing.expect(try parse(a, s) == .malformed);
    try testing.expect(try parse(a, "{\"type\":\"user\"}") == .user);
    // A line separator inside a string is ordinary text.
    try testing.expect(try parse(a, "{\"type\":\"user\",\"x\":\"a\u{2028}b\"}") == .user);
    // Only the type counts, not text that looks like one.
    try testing.expectEqual(.ordinary, classify(a, "{\"type\":\"user\",\"x\":\"\\\"control_response\\\"\"}"));
    try testing.expectEqual(.ordinary, classify(a, "{\"type\":\"user\",\"control_response\":1}"));
}

test "envelope: built frames" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { v: json.Value, want: []const u8 };
    for ([_]Case{
        .{ .v = try success(a, "1", null), .want = "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"1\"}}" },
        .{ .v = try failure(a, "1", "missing mode", null), .want = "{\"type\":\"control_response\",\"response\":{\"subtype\":\"error\",\"request_id\":\"1\",\"error\":\"missing mode\"}}" },
        .{ .v = try failureCoded(a, "1", "unsupported", null, "unsupported_request"), .want = "{\"type\":\"control_response\",\"response\":{\"subtype\":\"error\",\"request_id\":\"1\",\"error\":\"unsupported\",\"error_code\":\"unsupported_request\"}}" },
        .{ .v = try cancel(a, "1"), .want = "{\"type\":\"control_cancel_request\",\"request_id\":\"1\"}" },
        .{ .v = try request(a, "1", try json.object(a, .{ .subtype = "x" })), .want = "{\"type\":\"control_request\",\"request_id\":\"1\",\"request\":{\"subtype\":\"x\"}}" },
    }) |case| try testing.expectEqualStrings(case.want, try json.stringifyOpts(a, case.v, .{ .sort_keys = false }));
    try testing.expectEqualStrings("Unsupported control request type: \"a\\\"b\"", try unsupportedText(a, "a\"b"));
    const name: [300]u8 = @splat('x');
    const long = try unsupportedText(a, &name);
    try testing.expectEqual("Unsupported control request type: \"\"".len + max_name_bytes, long.len);
}

test "envelope: lone surrogate in control message becomes U+FFFD" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = "{\"type\":\"control_response\",\"response\":{\"subtype\":\"error\",\"request_id\":\"1\",\"error\":\"bad \\ud83d\"}}";
    try testing.expectEqual(Kind.reply, classify(a, line));
    const got = try parse(a, line);
    try testing.expect(got == .response);
    try testing.expectEqualStrings("bad \u{FFFD}", got.response.result.failure.message);
}

test "fuzz envelope" {
    try testing.fuzz({}, struct {
        fn one(_: void, s: *testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var buf: [1024]u8 = undefined;
            const line = buf[0..s.slice(&buf)];
            _ = try parse(arena.allocator(), line);
            _ = classify(arena.allocator(), line);
        }
    }.one, .{ .corpus = &.{
        "{\"type\":\"control_request\",\"request_id\":\"1\",\"request\":{\"subtype\":\"interrupt\"}}",
        "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"1\",\"response\":{}}}",
    } });
}
