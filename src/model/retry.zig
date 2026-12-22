//! Decides whether a failed model request is sent again. Pure: no I/O, no
//! clock. Follows QC `provider/impl/customModelInference.ts`.

const std = @import("std");
const types = @import("types.zig");

pub const max_attempts = 5;
const max_reasoning_retries = 2;
const max_empty_retries = 2;
const base_delay_ms = 500;
const max_delay_ms = 32_000;

pub const AttemptState = struct {
    /// From 1.
    attempt: u8 = 1,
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

/// `permanent` marks a connection problem that repeating cannot fix, such as
/// an invalid certificate. `jitter` is in [0, 1).
pub fn decide(state: AttemptState, kind: types.ErrorKind, permanent: bool, jitter: f64) Decision {
    if (state.attempt >= max_attempts or state.delivered_tool) return .give_up;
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
pub fn backoffMs(attempt: u32, jitter: f64) u64 {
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

test "retry: backoff" {
    try std.testing.expectEqual(500, backoffMs(1, 0));
    try std.testing.expectEqual(1000, backoffMs(2, 0));
    try std.testing.expectEqual(4500, backoffMs(4, 0.5));
    try std.testing.expectEqual(32_000, backoffMs(7, 0));
    try std.testing.expectEqual(32_000, backoffMs(1000, 0));
}
