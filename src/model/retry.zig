//! Decides whether a failed model request is sent again. Pure: no I/O, no
//! clock. Follows QC `provider/impl/customModelInference.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const types = @import("types.zig");

pub const default_max_attempts: u64 = 5;
pub const max_attempts: u64 = default_max_attempts;
/// JavaScript's largest exact integer; matches QC `normalizeMaxAttempts`.
pub const max_safe_integer: u64 = (1 << 53) - 1;
const max_reasoning_retries = 2;
const max_empty_retries = 2;
const base_delay_ms = 500;
const max_delay_ms = 32_000;

pub const AttemptState = struct {
    /// From 1.
    attempt: u64 = 1,
    /// Total attempts allowed, including the initial request (1 = no retries).
    max_attempts: u64 = default_max_attempts,
    /// Any thinking, text or tool output arrived.
    had_payload: bool = false,
    /// Text or tool output arrived; repeating would duplicate it.
    unsafe_payload: bool = false,
    delivered_tool: bool = false,
    stop_reason: ?types.StopReason = null,
    reasoning_retries: u8 = 0,
    empty_retries: u8 = 0,
};

pub const Decision = union(enum) { retry_after_ms: u64, give_up };

/// Parses `--max-model-request-retries <count>` like QC `parseModelRequestRetries`
/// + `modelMaxAttemptsFromRetries`, returning the normalized retry count in
/// `[0, max_safe_integer - 1]` or null for non-finite / empty input.
pub fn parseRetries(raw: []const u8) ?u64 {
    const f = parseJsNumber(raw) orelse return null;
    if (!std.math.isFinite(f)) return null;
    if (f <= 0) return 0;
    const t = @trunc(f);
    const cap: f64 = @floatFromInt(max_safe_integer - 1);
    if (t >= cap) return max_safe_integer - 1;
    return @intFromFloat(t);
}

/// Normalizes `settings.general.maxAttempts` like QC `normalizeMaxAttempts`.
/// Non-finite or absent values fall back to `default_max_attempts`; finite
/// values <= 1 become 1 (no retries).
pub fn normalizeMaxAttempts(v: ?json.Value) u64 {
    const f: f64 = switch (v orelse return default_max_attempts) {
        .integer => |n| @floatFromInt(n),
        .float => |x| x,
        else => return default_max_attempts,
    };
    if (!std.math.isFinite(f)) return default_max_attempts;
    if (f <= 1) return 1;
    const t = @trunc(f);
    const cap: f64 = @floatFromInt(max_safe_integer);
    if (t >= cap) return max_safe_integer;
    return @intFromFloat(t);
}

fn parseJsNumber(raw: []const u8) ?f64 {
    const s = util.trimSpace(raw);
    if (s.len == 0) return null;
    // Reject Zig numeric separators and hex-float exponents that JS Number() rejects.
    for (s) |ch| if (ch == '_') return null;
    if (s.len >= 2 and s[0] == '0') {
        const base: ?u8 = switch (s[1]) {
            'x', 'X' => 16,
            'b', 'B' => 2,
            'o', 'O' => 8,
            else => null,
        };
        if (base) |b| {
            const digits = s[2..];
            if (digits.len == 0) return null;
            var acc: f64 = 0;
            const bf: f64 = @floatFromInt(b);
            for (digits) |ch| {
                const d = std.fmt.charToDigit(ch, b) catch return null;
                acc = acc * bf + @as(f64, @floatFromInt(d));
            }
            return if (std.math.isFinite(acc)) acc else null;
        }
    }
    // Reject signed hex/binary/octal prefixes such as "-0x1".
    if (s.len >= 3 and (s[0] == '+' or s[0] == '-') and s[1] == '0') {
        switch (s[2]) {
            'x', 'X', 'b', 'B', 'o', 'O' => return null,
            else => {},
        }
    }
    // Only ASCII decimal float syntax (digits, ., +, -, e, E).
    for (s) |ch| {
        if (!std.ascii.isDigit(ch) and ch != '.' and ch != '+' and ch != '-' and ch != 'e' and ch != 'E') return null;
    }
    const f = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(f)) f else null;
}

/// `permanent` marks a connection problem that repeating cannot fix, such as
/// an invalid certificate. `jitter` is in [0, 1).
pub fn decide(state: AttemptState, kind: types.ErrorKind, permanent: bool, jitter: f64) Decision {
    if (state.attempt >= state.max_attempts or state.delivered_tool) return .give_up;
    if (state.stop_reason) |s| if (s == .refusal or s == .max_tokens) return .give_up;
    const replay_safe = if (kind == .empty_completion)
        state.empty_retries < max_empty_retries
    else
        !state.had_payload or (!state.unsafe_payload and state.reasoning_retries < max_reasoning_retries);
    if (!replay_safe) return .give_up;
    const retryable = switch (kind) {
        .server, .rate_limited, .empty_completion => true,
        .network => !permanent,
        .prompt_too_long, .quota_exhausted, .auth, .model_not_found, .invalid_request, .protocol, .unknown => false,
    };
    return if (retryable) .{ .retry_after_ms = backoffMs(state.attempt, jitter) } else .give_up;
}

/// 500 ms doubling up to 32 s, times a factor in [1, 1.25). The server's
/// `Retry-After` header is not used, like in QC.
pub fn backoffMs(attempt: u64, jitter: f64) u64 {
    const shift: u6 = @intCast(@min(attempt -| 1, 20));
    const base: f64 = @floatFromInt(@min(@as(u64, base_delay_ms) << shift, max_delay_ms));
    return @intFromFloat(base * (1 + 0.25 * std.math.clamp(jitter, 0, 1)));
}

test "retry: decision table" {
    const Row = struct { s: AttemptState = .{}, kind: types.ErrorKind, permanent: bool = false, retry: bool };
    const rows = [_]Row{
        .{ .kind = .server, .retry = true },
        .{ .kind = .rate_limited, .retry = true },
        .{ .kind = .network, .retry = true },
        .{ .kind = .network, .permanent = true, .retry = false },
        .{ .kind = .empty_completion, .retry = true },
        .{ .kind = .auth, .retry = false },
        .{ .kind = .invalid_request, .retry = false },
        .{ .kind = .quota_exhausted, .retry = false },
        .{ .kind = .model_not_found, .retry = false },
        .{ .kind = .prompt_too_long, .retry = false },
        .{ .kind = .protocol, .retry = false },
        .{ .kind = .unknown, .retry = false },
        .{ .s = .{ .attempt = 4 }, .kind = .server, .retry = true },
        .{ .s = .{ .attempt = 5 }, .kind = .server, .retry = false },
        .{ .s = .{ .attempt = 1, .max_attempts = 1 }, .kind = .server, .retry = false },
        .{ .s = .{ .attempt = 1, .max_attempts = 1 }, .kind = .empty_completion, .retry = false },
        .{ .s = .{ .attempt = 1, .max_attempts = 2 }, .kind = .server, .retry = true },
        .{ .s = .{ .attempt = 2, .max_attempts = 2 }, .kind = .server, .retry = false },
        .{ .s = .{ .attempt = 300, .max_attempts = 301 }, .kind = .server, .retry = true },
        .{ .s = .{ .had_payload = true, .unsafe_payload = true }, .kind = .network, .retry = false },
        .{ .s = .{ .had_payload = true, .reasoning_retries = 1 }, .kind = .network, .retry = true },
        .{ .s = .{ .had_payload = true, .reasoning_retries = 2 }, .kind = .network, .retry = false },
        .{ .s = .{ .had_payload = true, .empty_retries = 1 }, .kind = .empty_completion, .retry = true },
        .{ .s = .{ .empty_retries = 2 }, .kind = .empty_completion, .retry = false },
        .{ .s = .{ .delivered_tool = true }, .kind = .network, .retry = false },
        .{ .s = .{ .stop_reason = .refusal }, .kind = .network, .retry = false },
        .{ .s = .{ .stop_reason = .max_tokens }, .kind = .network, .retry = false },
        .{ .s = .{ .stop_reason = .end_turn }, .kind = .network, .retry = true },
    };
    for (rows, 0..) |r, i| {
        const got = decide(r.s, r.kind, r.permanent, 0);
        if ((got != .give_up) != r.retry) {
            std.debug.print("row {d}\n", .{i});
            return error.TestUnexpectedResult;
        }
    }
}

test "retry: parseRetries and normalizeMaxAttempts" {
    try std.testing.expectEqual(@as(?u64, 0), parseRetries("0"));
    try std.testing.expectEqual(@as(?u64, 0), parseRetries("-3"));
    try std.testing.expectEqual(@as(?u64, 2), parseRetries(" 2.9 "));
    try std.testing.expectEqual(@as(?u64, 7), parseRetries("+7"));
    try std.testing.expectEqual(@as(?u64, 100), parseRetries("1e2"));
    try std.testing.expectEqual(@as(?u64, 16), parseRetries("0x10"));
    try std.testing.expectEqual(@as(?u64, max_safe_integer - 1), parseRetries("1e30"));
    var big_hex: [302]u8 = @splat('f');
    big_hex[0] = '0';
    big_hex[1] = 'x';
    try std.testing.expect(parseJsNumber(&big_hex) == null);
    for ([_][]const u8{ "", "   ", "abc", "NaN", "Infinity", "-Infinity", "1_000", "-0x1", "0x1p2", "2x" }) |bad| {
        try std.testing.expect(parseRetries(bad) == null);
    }

    try std.testing.expectEqual(default_max_attempts, normalizeMaxAttempts(null));
    try std.testing.expectEqual(default_max_attempts, normalizeMaxAttempts(.null));
    try std.testing.expectEqual(default_max_attempts, normalizeMaxAttempts(.{ .string = "3" }));
    try std.testing.expectEqual(default_max_attempts, normalizeMaxAttempts(.{ .float = std.math.inf(f64) }));
    try std.testing.expectEqual(@as(u64, 1), normalizeMaxAttempts(.{ .integer = 0 }));
    try std.testing.expectEqual(@as(u64, 1), normalizeMaxAttempts(.{ .integer = -5 }));
    try std.testing.expectEqual(@as(u64, 1), normalizeMaxAttempts(.{ .float = 0.9 }));
    try std.testing.expectEqual(@as(u64, 4), normalizeMaxAttempts(.{ .integer = 4 }));
    try std.testing.expectEqual(@as(u64, 4), normalizeMaxAttempts(.{ .float = 4.8 }));
    try std.testing.expectEqual(max_safe_integer, normalizeMaxAttempts(.{ .float = 1e30 }));
}

test "retry: backoff" {
    try std.testing.expectEqual(500, backoffMs(1, 0));
    try std.testing.expectEqual(1000, backoffMs(2, 0));
    try std.testing.expectEqual(4500, backoffMs(4, 0.5));
    try std.testing.expectEqual(32_000, backoffMs(7, 0));
    try std.testing.expectEqual(32_000, backoffMs(1000, 0));
}
