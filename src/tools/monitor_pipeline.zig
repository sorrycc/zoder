//! Converts Monitor stdout chunks into bounded line batches and applies
//! Monitor's event-rate policy before delivering them to the owning agent.
//! Follows QC `services/monitorEventPipeline.ts`. Main thread only.

const Pipeline = @This();

const std = @import("std");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

pub const default_token_capacity: u32 = 10;
pub const default_token_refill_ms: i64 = 2_000;
pub const default_overload_stop_ms: i64 = 30_000;
pub const max_event_line_chars: usize = 500;
pub const max_event_batch_chars: usize = 3_000;
pub const default_batch_window_ms: u64 = 200;
pub const max_incomplete_line_chars: usize = 1_048_576;

pub const Callbacks = struct {
    ctx: *anyopaque,
    emit_event: *const fn (*anyopaque, event: []const u8) void,
    emit_housekeeping: *const fn (*anyopaque, event: []const u8) void,
    stop_for_overload: *const fn (*anyopaque) void,
    now_ms: *const fn (*anyopaque) i64,
    schedule_flush: *const fn (*anyopaque, delay_ms: u64) void,
    cancel_flush: *const fn (*anyopaque) void,
};

pub const Config = struct {
    token_capacity: u32 = default_token_capacity,
    token_refill_ms: i64 = default_token_refill_ms,
    overload_stop_ms: i64 = default_overload_stop_ms,
    batch_window_ms: u64 = default_batch_window_ms,
};

gpa: Allocator,
cb: Callbacks,
cfg: Config,
incomplete: std.ArrayList(u8) = .empty,
pending: std.ArrayList([]u8) = .empty,
flush_scheduled: bool = false,
tokens: u32,
last_refill_ms: i64,
suppressed_events: u64 = 0,
overload_started_ms: ?i64 = null,
last_suppressed_ms: ?i64 = null,
stopped: bool = false,

pub fn init(gpa: Allocator, cb: Callbacks, cfg: Config) Pipeline {
    return .{
        .gpa = gpa,
        .cb = cb,
        .cfg = cfg,
        .tokens = cfg.token_capacity,
        .last_refill_ms = cb.now_ms(cb.ctx),
    };
}

pub fn deinit(p: *Pipeline) void {
    p.dispose();
    p.incomplete.deinit(p.gpa);
    p.pending.deinit(p.gpa);
}

pub fn isClosed(p: *const Pipeline) bool {
    return p.stopped;
}

pub fn onData(p: *Pipeline, chunk: []const u8) Allocator.Error!void {
    if (p.stopped or chunk.len == 0) return;

    try p.incomplete.appendSlice(p.gpa, chunk);
    p.capIncomplete();

    if (std.mem.findScalar(u8, p.incomplete.items, '\n') != null) {
        var start: usize = 0;
        while (std.mem.findScalarPos(u8, p.incomplete.items, start, '\n')) |nl| {
            const trimmed = trimJsWhitespace(p.incomplete.items[start..nl]);
            if (trimmed.len > 0) {
                const line = try truncateEventLine(p.gpa, trimmed);
                errdefer p.gpa.free(line);
                try p.pending.append(p.gpa, line);
            }
            start = nl + 1;
        }
        const rest = p.incomplete.items[start..];
        std.mem.copyForwards(u8, p.incomplete.items[0..rest.len], rest);
        p.incomplete.shrinkRetainingCapacity(rest.len);
    }

    if (p.pending.items.len > 0 and !p.flush_scheduled) {
        p.flush_scheduled = true;
        p.cb.schedule_flush(p.cb.ctx, p.cfg.batch_window_ms);
    }
}

/// Called when the batch timer fires.
pub fn onFlushTimer(p: *Pipeline) Allocator.Error!void {
    p.flush_scheduled = false;
    try p.flush(false, null);
}

/// Flushes buffered lines. When `capture` is non-null, delivers the final
/// batch into `capture` (allocated with `p.gpa`) instead of `cb.emit_event`.
pub fn flush(p: *Pipeline, include_incomplete: bool, capture: ?*?[]u8) Allocator.Error!void {
    if (p.flush_scheduled) {
        p.flush_scheduled = false;
        p.cb.cancel_flush(p.cb.ctx);
    }
    if (p.stopped) return;

    if (include_incomplete) {
        const trimmed = trimJsWhitespace(p.incomplete.items);
        if (trimmed.len > 0) {
            const line = try truncateEventLine(p.gpa, trimmed);
            errdefer p.gpa.free(line);
            try p.pending.append(p.gpa, line);
        }
        p.incomplete.clearRetainingCapacity();
    }
    if (p.pending.items.len == 0) return;

    const joined = try std.mem.join(p.gpa, "\n", p.pending.items);
    defer p.gpa.free(joined);
    p.clearPending();

    var owned_event: ?[]u8 = null;
    defer if (owned_event) |ev| p.gpa.free(ev);
    const event: []const u8 = if (util.utf16Len(joined) > max_event_batch_chars) blk: {
        const prefix = util.truncateUtf16(joined, max_event_batch_chars);
        owned_event = try std.fmt.allocPrint(p.gpa, "{s}\n...(truncated)", .{prefix});
        break :blk owned_event.?;
    } else joined;

    try p.deliver(event, capture);
}

/// Flushes including any incomplete trailing line, then marks the pipeline stopped.
pub fn close(p: *Pipeline, capture: ?*?[]u8) Allocator.Error!void {
    if (p.stopped) return;
    defer p.dispose();
    try p.flush(true, capture);
}

/// Stops the pipeline without delivering buffered output.
pub fn dispose(p: *Pipeline) void {
    p.stopped = true;
    if (p.flush_scheduled) {
        p.flush_scheduled = false;
        p.cb.cancel_flush(p.cb.ctx);
    }
    p.incomplete.clearRetainingCapacity();
    p.clearPending();
}

fn clearPending(p: *Pipeline) void {
    for (p.pending.items) |line| p.gpa.free(line);
    p.pending.clearRetainingCapacity();
}

fn capIncomplete(p: *Pipeline) void {
    if (p.incomplete.items.len <= max_incomplete_line_chars) return;
    const total = util.utf16Len(p.incomplete.items);
    if (total <= max_incomplete_line_chars) return;
    var drop = total - max_incomplete_line_chars;
    var i: usize = 0;
    while (i < p.incomplete.items.len and drop > 0) {
        const b = p.incomplete.items[i];
        if (!util.isContinuation(b)) {
            const units: usize = if (b >= 0xf0) 2 else 1;
            drop -|= units;
        }
        i += 1;
    }
    while (i < p.incomplete.items.len and util.isContinuation(p.incomplete.items[i])) i += 1;
    const keep = p.incomplete.items[i..];
    std.mem.copyForwards(u8, p.incomplete.items[0..keep.len], keep);
    p.incomplete.shrinkRetainingCapacity(keep.len);
}

fn deliver(p: *Pipeline, event: []const u8, capture: ?*?[]u8) Allocator.Error!void {
    if (p.stopped) return;
    const now = p.cb.now_ms(p.cb.ctx);
    p.refillTokens(now);

    if (p.tokens > 0) {
        p.tokens -= 1;
        if (p.suppressed_events > 0) {
            var buf: [256]u8 = undefined;
            const note = std.fmt.bufPrint(
                &buf,
                "[{d} events suppressed — output rate too high. Consider using TaskStop to restart this monitor with a more selective filter.]",
                .{p.suppressed_events},
            ) catch "[events suppressed — output rate too high. Consider using TaskStop to restart this monitor with a more selective filter.]";
            p.cb.emit_housekeeping(p.cb.ctx, note);
            p.suppressed_events = 0;
            if (p.last_suppressed_ms) |last| {
                if (now - last > p.cfg.token_refill_ms *| 3) {
                    p.overload_started_ms = null;
                }
            }
        }
        if (capture) |slot| {
            slot.* = try p.gpa.dupe(u8, event);
        } else {
            p.cb.emit_event(p.cb.ctx, event);
        }
        return;
    }

    p.suppressed_events += 1;
    p.last_suppressed_ms = now;
    if (p.overload_started_ms == null) p.overload_started_ms = now;
    if (now - p.overload_started_ms.? > p.cfg.overload_stop_ms) {
        const suppressed = p.suppressed_events;
        const secs = @divTrunc(now - p.overload_started_ms.? + 500, 1000);
        p.dispose();
        var buf: [256]u8 = undefined;
        const note = std.fmt.bufPrint(
            &buf,
            "[Monitor stopped — too much output ({d} events suppressed over {d}s). Restart with a more selective source.]",
            .{ suppressed, secs },
        ) catch "[Monitor stopped — too much output. Restart with a more selective source.]";
        p.cb.emit_housekeeping(p.cb.ctx, note);
        p.cb.stop_for_overload(p.cb.ctx);
    }
}

fn refillTokens(p: *Pipeline, now: i64) void {
    if (p.cfg.token_refill_ms <= 0 or now <= p.last_refill_ms) return;
    const elapsed = now - p.last_refill_ms;
    const refill_count = @divFloor(elapsed, p.cfg.token_refill_ms);
    if (refill_count <= 0) return;
    const added: u32 = @intCast(@min(refill_count, @as(i64, p.cfg.token_capacity)));
    p.tokens = @min(p.cfg.token_capacity, p.tokens + added);
    p.last_refill_ms += refill_count * p.cfg.token_refill_ms;
}

fn truncateEventLine(a: Allocator, line: []const u8) Allocator.Error![]u8 {
    if (util.utf16Len(line) <= max_event_line_chars) return a.dupe(u8, line);
    const prefix = util.truncateUtf16(line, max_event_line_chars);
    return std.fmt.allocPrint(a, "{s}...(truncated)", .{prefix});
}

/// ASCII whitespace plus common JS String.prototype.trim whitespace.
fn trimJsWhitespace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n\x0b\x0c");
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const Harness = struct {
    gpa: Allocator,
    now: i64 = 1_000,
    scheduled: bool = false,
    overloaded: bool = false,
    events: std.ArrayList([]u8) = .empty,
    housekeeping: std.ArrayList([]u8) = .empty,

    fn deinit(h: *Harness) void {
        for (h.events.items) |s| h.gpa.free(s);
        h.events.deinit(h.gpa);
        for (h.housekeeping.items) |s| h.gpa.free(s);
        h.housekeeping.deinit(h.gpa);
    }

    fn callbacks(h: *Harness) Callbacks {
        return .{
            .ctx = h,
            .emit_event = emitEvent,
            .emit_housekeeping = emitHousekeeping,
            .stop_for_overload = stopOverload,
            .now_ms = nowMs,
            .schedule_flush = scheduleFlush,
            .cancel_flush = cancelFlush,
        };
    }

    fn emitEvent(ctx: *anyopaque, ev: []const u8) void {
        const h: *Harness = @ptrCast(@alignCast(ctx));
        h.events.append(h.gpa, h.gpa.dupe(u8, ev) catch return) catch {};
    }
    fn emitHousekeeping(ctx: *anyopaque, ev: []const u8) void {
        const h: *Harness = @ptrCast(@alignCast(ctx));
        h.housekeeping.append(h.gpa, h.gpa.dupe(u8, ev) catch return) catch {};
    }
    fn stopOverload(ctx: *anyopaque) void {
        const h: *Harness = @ptrCast(@alignCast(ctx));
        h.overloaded = true;
    }
    fn nowMs(ctx: *anyopaque) i64 {
        return @as(*Harness, @ptrCast(@alignCast(ctx))).now;
    }
    fn scheduleFlush(ctx: *anyopaque, _: u64) void {
        @as(*Harness, @ptrCast(@alignCast(ctx))).scheduled = true;
    }
    fn cancelFlush(ctx: *anyopaque) void {
        @as(*Harness, @ptrCast(@alignCast(ctx))).scheduled = false;
    }
};

test "monitor pipeline: batches lines, skips blanks, truncates long lines and batches" {
    var h: Harness = .{ .gpa = testing.allocator };
    defer h.deinit();
    var p = init(testing.allocator, h.callbacks(), .{});
    defer p.deinit();

    try p.onData("  first  \n\n  \t \nsecond\r\n");
    try testing.expect(h.scheduled);
    try p.onFlushTimer();
    try testing.expectEqual(1, h.events.items.len);
    try testing.expectEqualStrings("first\nsecond", h.events.items[0]);

    // Line truncation at 500 UTF-16 units.
    const long_line = try testing.allocator.alloc(u8, 600);
    defer testing.allocator.free(long_line);
    @memset(long_line, 'a');
    try p.onData(long_line);
    try p.onData("\n");
    try p.onFlushTimer();
    try testing.expectEqual(2, h.events.items.len);
    try testing.expect(std.mem.endsWith(u8, h.events.items[1], "...(truncated)"));
    try testing.expectEqual(500 + "...(truncated)".len, h.events.items[1].len);

    // Batch truncation at 3000 UTF-16 units.
    var line400: [401]u8 = undefined;
    @memset(line400[0..400], 'b');
    line400[400] = '\n';
    for (0..10) |_| try p.onData(&line400);
    try p.onFlushTimer();
    try testing.expectEqual(3, h.events.items.len);
    try testing.expect(std.mem.endsWith(u8, h.events.items[2], "\n...(truncated)"));
    try testing.expectEqual(3000 + "\n...(truncated)".len, h.events.items[2].len);
}

test "monitor pipeline: close captures trailing incomplete line; dispose drops it" {
    var h: Harness = .{ .gpa = testing.allocator };
    defer h.deinit();
    var p = init(testing.allocator, h.callbacks(), .{});
    defer p.deinit();

    try p.onData("tail without newline");
    var tail: ?[]u8 = null;
    defer if (tail) |t| testing.allocator.free(t);
    try p.close(&tail);
    try testing.expect(p.isClosed());
    try testing.expectEqualStrings("tail without newline", tail.?);
    try testing.expectEqual(0, h.events.items.len);

    var p2 = init(testing.allocator, h.callbacks(), .{});
    defer p2.deinit();
    try p2.onData("dropped\n");
    p2.dispose();
    try testing.expect(!h.scheduled);
    try p2.onData("ignored\n");
    try testing.expectEqual(0, h.events.items.len);
}

test "monitor pipeline: token bucket suppression, recovery and overload stop" {
    var h: Harness = .{ .gpa = testing.allocator };
    defer h.deinit();
    var p = init(testing.allocator, h.callbacks(), .{});
    defer p.deinit();

    // Burn all 10 initial tokens.
    for (0..10) |_| {
        try p.onData("ok\n");
        try p.onFlushTimer();
    }
    try testing.expectEqual(10, h.events.items.len);
    try testing.expectEqual(0, h.housekeeping.items.len);

    // Next 3 batches are suppressed (0 tokens).
    for (0..3) |_| {
        try p.onData("noisy\n");
        try p.onFlushTimer();
    }
    try testing.expectEqual(10, h.events.items.len);
    try testing.expect(!h.overloaded);

    // Refill 1 token after 2s -> emits suppression notice + event.
    h.now += 2_000;
    try p.onData("recovered\n");
    try p.onFlushTimer();
    try testing.expectEqual(11, h.events.items.len);
    try testing.expectEqual(1, h.housekeeping.items.len);
    try testing.expect(std.mem.startsWith(u8, h.housekeeping.items[0], "[3 events suppressed"));

    // Sustained overload past 30s without a >6s quiet gap stops the monitor.
    h.now += 29_000;
    // Refill caps at 10; burn all 10 immediately.
    for (0..10) |_| {
        try p.onData("burst\n");
        try p.onFlushTimer();
    }
    // Now suppress again: overload_started_ms was never reset because the gap before recovery was only 2s (<= 6s).
    try p.onData("too-much\n");
    try p.onFlushTimer();
    try testing.expect(h.overloaded);
    try testing.expect(p.isClosed());
    try testing.expectEqual(2, h.housekeeping.items.len);
    try testing.expect(std.mem.startsWith(u8, h.housekeeping.items[1], "[Monitor stopped — too much output (1 events suppressed over 31s)."));
}
