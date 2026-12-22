//! Timestamps as JavaScript writes them.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// 2026-01-02T03:04:05.678Z
pub fn iso(a: Allocator, ms: i64) Allocator.Error![]const u8 {
    const t: u64 = @intCast(@max(ms, 0));
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = t / 1000 };
    const year_day = seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = seconds.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,         month_day.month.numeric(), month_day.day_index + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(),  day.getSecondsIntoMinute(),
        t % 1000,
    });
}

fn number(s: []const u8) i64 {
    return std.fmt.parseInt(u32, s, 10) catch 0;
}

/// The inverse of `iso`; 0 when `s` is something else.
pub fn parseIso(s: []const u8) i64 {
    if (s.len < 20 or s[10] != 'T') return 0;
    // Days since 1970, counting years from March (Howard Hinnant).
    const month = number(s[5..7]);
    const year = number(s[0..4]) - @intFromBool(month <= 2);
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const doy = @divTrunc(153 * (month + (if (month > 2) @as(i64, -3) else 9)) + 2, 5) + number(s[8..10]) - 1;
    const days = era * 146_097 + yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy - 719_468;
    const ms: i64 = if (s.len >= 24 and s[19] == '.') number(s[20..23]) else 0;
    return ((days * 24 + number(s[11..13])) * 60 + number(s[14..16])) * 60_000 + number(s[17..19]) * 1000 + ms;
}

test "transcript times" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]i64{ 0, 951_782_400_000, 1_709_210_096_789, 1_797_954_244_575, 4_102_444_799_999 }) |ms|
        try std.testing.expectEqual(ms, parseIso(try iso(arena.allocator(), ms)));
    try std.testing.expectEqualStrings("2026-01-02T03:04:05.678Z", try iso(arena.allocator(), 1767323045678));
    try std.testing.expectEqual(0, parseIso("nonsense, and longer"));
}
