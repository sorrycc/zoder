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
    const days = civilDays(number(s[0..4]), number(s[5..7]), number(s[8..10]));
    const ms: i64 = if (s.len >= 24 and s[19] == '.') number(s[20..23]) else 0;
    return ((days * 24 + number(s[11..13])) * 60 + number(s[14..16])) * 60_000 + number(s[17..19]) * 1000 + ms;
}

/// Days since 1970-01-01 (Howard Hinnant).
fn civilDays(year_in: i64, month: i64, day: i64) i64 {
    const year = year_in - @intFromBool(month <= 2);
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const doy = @divTrunc(153 * (month + (if (month > 2) @as(i64, -3) else 9)) + 2, 5) + day - 1;
    return era * 146_097 + yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy - 719_468;
}

/// Parses an RFC 9110 §5.6.7 HTTP-date (IMF-fixdate, RFC 850, or asctime) into
/// milliseconds since the Unix epoch, or `null` when invalid.
pub fn parseHttpDate(raw: []const u8) ?i64 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;

    var tokens: [8][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, s, " \t");
    while (it.next()) |tok| {
        if (count >= tokens.len) return null;
        tokens[count] = tok;
        count += 1;
    }

    if (count == 6 and std.mem.endsWith(u8, tokens[0], ",")) {
        // IMF-fixdate: Sun, 06 Nov 1994 08:49:37 GMT
        if (!isWeekdayShort(tokens[0][0 .. tokens[0].len - 1])) return null;
        const day = parseUnsignedRange(tokens[1], 1, 2) orelse return null;
        const month = parseMonth(tokens[2]) orelse return null;
        const year = parseUnsignedRange(tokens[3], 4, 4) orelse return null;
        const hms = parseHms(tokens[4]) orelse return null;
        const tz_sec = parseTimezoneSeconds(tokens[5]) orelse return null;
        return toEpochMs(year, month, day, hms.h, hms.m, hms.s, tz_sec);
    }

    if (count == 4 and std.mem.endsWith(u8, tokens[0], ",")) {
        // Obsolete RFC 850: Sunday, 06-Nov-94 08:49:37 GMT
        if (!isWeekdayLong(tokens[0][0 .. tokens[0].len - 1])) return null;
        var dit = std.mem.splitScalar(u8, tokens[1], '-');
        const d_tok = dit.next() orelse return null;
        const m_tok = dit.next() orelse return null;
        const y_tok = dit.next() orelse return null;
        if (dit.next() != null) return null;
        const day = parseUnsignedRange(d_tok, 1, 2) orelse return null;
        const month = parseMonth(m_tok) orelse return null;
        const year_raw = parseUnsignedRange(y_tok, 2, 4) orelse return null;
        const year: i64 = if (y_tok.len == 2)
            (if (year_raw < 50) 2000 + year_raw else 1900 + year_raw)
        else if (y_tok.len == 4)
            year_raw
        else
            return null;
        const hms = parseHms(tokens[2]) orelse return null;
        const tz_sec = parseTimezoneSeconds(tokens[3]) orelse return null;
        return toEpochMs(year, month, day, hms.h, hms.m, hms.s, tz_sec);
    }

    if (count == 5 and !std.mem.endsWith(u8, tokens[0], ",")) {
        // ANSI C asctime(): Sun Nov  6 08:49:37 1994
        if (!isWeekdayShort(tokens[0])) return null;
        const month = parseMonth(tokens[1]) orelse return null;
        const day = parseUnsignedRange(tokens[2], 1, 2) orelse return null;
        const hms = parseHms(tokens[3]) orelse return null;
        const year = parseUnsignedRange(tokens[4], 4, 4) orelse return null;
        return toEpochMs(year, month, day, hms.h, hms.m, hms.s, 0);
    }

    return null;
}

fn isWeekdayShort(s: []const u8) bool {
    for ([_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }) |w| {
        if (std.ascii.eqlIgnoreCase(s, w)) return true;
    }
    return false;
}

fn isWeekdayLong(s: []const u8) bool {
    for ([_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" }) |w| {
        if (std.ascii.eqlIgnoreCase(s, w)) return true;
    }
    return false;
}

fn parseMonth(s: []const u8) ?i64 {
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    for (months, 1..) |m, idx| {
        if (std.ascii.eqlIgnoreCase(s, m)) return @intCast(idx);
    }
    return null;
}

fn parseUnsignedRange(s: []const u8, min_len: usize, max_len: usize) ?i64 {
    if (s.len < min_len or s.len > max_len) return null;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

fn parseHms(s: []const u8) ?struct { h: i64, m: i64, s: i64 } {
    if (s.len != 8 or s[2] != ':' or s[5] != ':') return null;
    const h = parseUnsignedRange(s[0..2], 2, 2) orelse return null;
    const m = parseUnsignedRange(s[3..5], 2, 2) orelse return null;
    const sec = parseUnsignedRange(s[6..8], 2, 2) orelse return null;
    if (h > 23 or m > 59 or sec > 60) return null;
    return .{ .h = h, .m = m, .s = sec };
}

fn parseTimezoneSeconds(s: []const u8) ?i64 {
    if (std.ascii.eqlIgnoreCase(s, "GMT") or std.ascii.eqlIgnoreCase(s, "UTC")) return 0;
    if (s.len == 5 and (s[0] == '+' or s[0] == '-')) {
        const hh = parseUnsignedRange(s[1..3], 2, 2) orelse return null;
        const mm = parseUnsignedRange(s[3..5], 2, 2) orelse return null;
        if (hh > 23 or mm > 59) return null;
        const total = (hh * 60 + mm) * 60;
        return if (s[0] == '-') -total else total;
    }
    return null;
}

fn daysInMonth(year: i64, month: i64) i64 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if ((@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0) 29 else 28,
        else => 0,
    };
}

fn toEpochMs(year: i64, month: i64, day: i64, h: i64, m: i64, sec: i64, tz_sec: i64) ?i64 {
    if (year < 1 or month < 1 or month > 12) return null;
    if (day < 1 or day > daysInMonth(year, month)) return null;
    const days = civilDays(year, month, day);
    const total_sec = ((days * 24 + h) * 60 + m) * 60 + sec - tz_sec;
    return std.math.mul(i64, total_sec, 1000) catch null;
}

test "transcript times" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]i64{ 0, 951_782_400_000, 1_709_210_096_789, 1_797_954_244_575, 4_102_444_799_999 }) |ms|
        try std.testing.expectEqual(ms, parseIso(try iso(arena.allocator(), ms)));
    try std.testing.expectEqualStrings("2026-01-02T03:04:05.678Z", try iso(arena.allocator(), 1767323045678));
    try std.testing.expectEqual(0, parseIso("nonsense, and longer"));
}

test "http dates" {
    try std.testing.expectEqual(@as(?i64, 784_111_777_000), parseHttpDate("Sun, 06 Nov 1994 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, 784_111_777_000), parseHttpDate("Sunday, 06-Nov-94 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, 784_111_777_000), parseHttpDate("Sun Nov  6 08:49:37 1994"));
    try std.testing.expectEqual(@as(?i64, 1_445_412_480_000), parseHttpDate("Wed, 21 Oct 2015 07:28:00 GMT"));
    try std.testing.expectEqual(@as(?i64, 4_102_444_799_000), parseHttpDate("Thu, 31 Dec 2099 23:59:59 GMT"));
    try std.testing.expectEqual(@as(?i64, 1_709_164_800_000), parseHttpDate("Thu, 29 Feb 2024 00:00:00 GMT"));
    try std.testing.expectEqual(@as(?i64, 784_111_777_000), parseHttpDate("Sun, 06 Nov 1994 10:49:37 +0200"));
    try std.testing.expectEqual(@as(?i64, 784_111_777_000), parseHttpDate("Sun, 06 Nov 1994 03:49:37 -0500"));
    // Invalid dates and calendar bounds.
    for ([_][]const u8{
        "",
        "not-a-date",
        "-5",
        "120",
        "Fri, 29 Feb 2025 00:00:00 GMT", // non-leap year
        "Sun, 32 Jan 2025 00:00:00 GMT",
        "Sun, 06 Nov 1994 25:00:00 GMT",
        "Sun, 06 Nov 1994 08:60:00 GMT",
        "Foo, 06 Nov 1994 08:49:37 GMT",
        "Sun, 06 Foo 1994 08:49:37 GMT",
        "Sun, 06 Nov 1994 08:49:37 PST",
    }) |bad| {
        try std.testing.expectEqual(@as(?i64, null), parseHttpDate(bad));
    }
}
