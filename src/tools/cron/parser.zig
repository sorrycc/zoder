//! 5-field cron expression parsing, local-timezone next-run calculation,
//! human-readable descriptions, and deterministic fire-time jitter.
//! Follows QC `cron/cron-parser.ts` and `cron/cron-tasks.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const CronFields = struct {
    /// Bits 0..59.
    minute: u64,
    /// Bits 0..23.
    hour: u32,
    /// Bits 1..31.
    day_of_month: u32,
    /// Bits 1..12.
    month: u16,
    /// Bits 0..6 (0 = Sunday).
    day_of_week: u8,

    pub fn hasMinute(f: CronFields, m: u8) bool {
        return m < 60 and (f.minute & (@as(u64, 1) << @intCast(m))) != 0;
    }

    pub fn hasHour(f: CronFields, h: u8) bool {
        return h < 24 and (f.hour & (@as(u32, 1) << @intCast(h))) != 0;
    }

    pub fn hasDayOfMonth(f: CronFields, d: u8) bool {
        return d >= 1 and d <= 31 and (f.day_of_month & (@as(u32, 1) << @intCast(d))) != 0;
    }

    pub fn hasMonth(f: CronFields, m: u8) bool {
        return m >= 1 and m <= 12 and (f.month & (@as(u16, 1) << @intCast(m))) != 0;
    }

    pub fn hasDayOfWeek(f: CronFields, d: u8) bool {
        return d < 7 and (f.day_of_week & (@as(u8, 1) << @intCast(d))) != 0;
    }

    pub fn domWild(f: CronFields) bool {
        return @popCount(f.day_of_month) == 31;
    }

    pub fn dowWild(f: CronFields) bool {
        return @popCount(f.day_of_week) == 7;
    }
};

const FieldRange = struct { min: u8, max: u8, is_dow: bool = false };

const field_ranges = [5]FieldRange{
    .{ .min = 0, .max = 59 },
    .{ .min = 0, .max = 23 },
    .{ .min = 1, .max = 31 },
    .{ .min = 1, .max = 12 },
    .{ .min = 0, .max = 6, .is_dow = true },
};

fn parseDigits(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

fn expandField(field: []const u8, range: FieldRange) ?u64 {
    if (field.len == 0) return null;
    var mask: u64 = 0;
    var parts = std.mem.splitScalar(u8, field, ',');
    while (parts.next()) |part| {
        if (part.len == 0) return null;
        if (part[0] == '*') {
            var step: u32 = 1;
            if (part.len > 1) {
                if (part[1] != '/') return null;
                step = parseDigits(part[2..]) orelse return null;
                if (step < 1) return null;
            }
            var v: u32 = range.min;
            while (true) {
                mask |= @as(u64, 1) << @intCast(v);
                if (step > range.max - v) break;
                v += step;
            }
            continue;
        }
        if (std.mem.findScalar(u8, part, '-')) |dash| {
            const lo_str = part[0..dash];
            const rest = part[dash + 1 ..];
            var hi_str = rest;
            var step: u32 = 1;
            if (std.mem.findScalar(u8, rest, '/')) |slash| {
                hi_str = rest[0..slash];
                step = parseDigits(rest[slash + 1 ..]) orelse return null;
                if (step < 1) return null;
            }
            const lo = parseDigits(lo_str) orelse return null;
            const hi = parseDigits(hi_str) orelse return null;
            const eff_max: u32 = if (range.is_dow) 7 else range.max;
            if (lo > hi or lo < range.min or hi > eff_max) return null;
            var v: u32 = lo;
            while (true) {
                const bit: u6 = @intCast(if (range.is_dow and v == 7) 0 else v);
                mask |= @as(u64, 1) << bit;
                if (step > hi - v) break;
                v += step;
            }
            continue;
        }
        var n = parseDigits(part) orelse return null;
        if (range.is_dow and n == 7) n = 0;
        if (n < range.min or n > range.max) return null;
        mask |= @as(u64, 1) << @intCast(n);
    }
    return if (mask == 0) null else mask;
}

pub fn parseCronExpression(expr: []const u8) ?CronFields {
    const trimmed = std.mem.trim(u8, expr, " \t\r\n\x0b\x0c");
    if (trimmed.len == 0) return null;
    var parts: [5][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, trimmed, " \t\r\n\x0b\x0c");
    while (it.next()) |tok| {
        if (count >= 5) return null;
        parts[count] = tok;
        count += 1;
    }
    if (count != 5) return null;
    const m = expandField(parts[0], field_ranges[0]) orelse return null;
    const h = expandField(parts[1], field_ranges[1]) orelse return null;
    const dom = expandField(parts[2], field_ranges[2]) orelse return null;
    const mon = expandField(parts[3], field_ranges[3]) orelse return null;
    const dow = expandField(parts[4], field_ranges[4]) orelse return null;
    return .{
        .minute = m,
        .hour = @intCast(h),
        .day_of_month = @intCast(dom),
        .month = @intCast(mon),
        .day_of_week = @intCast(dow),
    };
}

// ---- local timezone helpers -------------------------------------------------

pub const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(clock: *const std.c.time_t, result: *Tm) ?*Tm;
extern "c" fn mktime(tm: *Tm) std.c.time_t;

pub fn localTime(epoch_sec: i64) ?Tm {
    var t: std.c.time_t = std.math.cast(std.c.time_t, epoch_sec) orelse return null;
    var tm: Tm = undefined;
    if (localtime_r(&t, &tm) == null) return null;
    return tm;
}

/// Converts local wall-clock `(year, mon_0..11, mday_1..31, hour, min, sec)` to
/// epoch seconds, resolving spring-forward gaps forward to the next valid instant.
fn localToEpoch(year: c_int, mon: c_int, mday: c_int, hour: c_int, min: c_int, sec: c_int) ?i64 {
    var tm = std.mem.zeroes(Tm);
    tm.year = year;
    tm.mon = mon;
    tm.mday = mday;
    tm.hour = hour;
    tm.min = min;
    tm.sec = sec;
    tm.isdst = -1;
    const res = mktime(&tm);
    if (res != -1) return @intCast(res);
    // Some libc implementations return -1 for spring-forward gap times with isdst=-1.
    // Re-evaluating with isdst=0 maps the nonexistent time forward into DST.
    tm = std.mem.zeroes(Tm);
    tm.year = year;
    tm.mon = mon;
    tm.mday = mday;
    tm.hour = hour;
    tm.min = min;
    tm.sec = sec;
    tm.isdst = 0;
    const retry = mktime(&tm);
    if (retry != -1) return @intCast(retry);
    return null;
}

/// Computes the next epoch ms strictly after `from_ms` matching `fields` in the
/// process's local timezone. Bounded at 366 * 24 * 60 iterations (matches QC).
pub fn computeNextCronRun(fields: CronFields, from_ms: i64) ?i64 {
    const dom_wild = fields.domWild();
    const dow_wild = fields.dowWild();

    // Start at the next whole minute strictly after `from_ms`.
    const from_sec = @divFloor(from_ms, 1000);
    var cur_sec: i64 = @divFloor(from_sec, 60) * 60 + 60;

    const max_iter: usize = 366 * 24 * 60;
    for (0..max_iter) |_| {
        const tm = localTime(cur_sec) orelse return null;
        const month: u8 = @intCast(tm.mon + 1);
        if (!fields.hasMonth(month)) {
            const next_sec = localToEpoch(tm.year, tm.mon + 1, 1, 0, 0, 0) orelse return null;
            cur_sec = if (next_sec > cur_sec) next_sec else cur_sec + 60;
            continue;
        }

        const dom: u8 = @intCast(tm.mday);
        const dow: u8 = @intCast(tm.wday);
        const day_matches = if (dom_wild and dow_wild)
            true
        else if (dom_wild)
            fields.hasDayOfWeek(dow)
        else if (dow_wild)
            fields.hasDayOfMonth(dom)
        else
            fields.hasDayOfMonth(dom) or fields.hasDayOfWeek(dow);

        if (!day_matches) {
            const next_sec = localToEpoch(tm.year, tm.mon, tm.mday + 1, 0, 0, 0) orelse return null;
            cur_sec = if (next_sec > cur_sec) next_sec else cur_sec + 60;
            continue;
        }

        const hour: u8 = @intCast(tm.hour);
        if (!fields.hasHour(hour)) {
            cur_sec += @as(i64, 60 - tm.min) * 60;
            continue;
        }

        const minute: u8 = @intCast(tm.min);
        if (!fields.hasMinute(minute)) {
            if (tm.min < 59) {
                cur_sec += 60;
            } else {
                // Stepping from :59 to the next local hour skips a fall-back repeat
                // hour so fixed-hour crons fire once (matching vixie-cron and QC).
                const next_sec = localToEpoch(tm.year, tm.mon, tm.mday, tm.hour + 1, 0, 0) orelse return null;
                cur_sec = if (next_sec > cur_sec) next_sec else cur_sec + 60;
            }
            continue;
        }

        return cur_sec * 1000;
    }

    return null;
}

pub fn nextCronRunMs(expr: []const u8, from_ms: i64) ?i64 {
    const fields = parseCronExpression(expr) orelse return null;
    return computeNextCronRun(fields, from_ms);
}

// ---- jitter -----------------------------------------------------------------

pub const ms_per_minute: i64 = 60 * 1000;
pub const ms_per_day: i64 = 24 * 60 * ms_per_minute;

pub const JitterConfig = struct {
    recurring_frac: f64 = 0.1,
    recurring_cap_ms: i64 = 15 * ms_per_minute,
    one_shot_max_ms: i64 = 90 * 1000,
    one_shot_floor_ms: i64 = 0,
    one_shot_minute_mod: u8 = 30,
    recurring_max_age_ms: i64 = 7 * ms_per_day,
};

pub const default_jitter_config: JitterConfig = .{};

pub fn jitterFrac(task_id: []const u8) f64 {
    const slice = task_id[0..@min(task_id.len, 8)];
    // Matches JS `parseInt(taskId.slice(0, 8), 16)` (parses leading hex prefix).
    var end: usize = 0;
    while (end < slice.len and std.ascii.isHex(slice[end])) : (end += 1) {}
    if (end == 0) return 0;
    const val = std.fmt.parseInt(u64, slice[0..end], 16) catch return 0;
    return @as(f64, @floatFromInt(val)) / @as(f64, 0x1_0000_0000);
}

pub fn jitteredNextCronRunMs(expr: []const u8, from_ms: i64, task_id: []const u8, cfg: JitterConfig) ?i64 {
    const fields = parseCronExpression(expr) orelse return null;
    const t1 = computeNextCronRun(fields, from_ms) orelse return null;
    const t2 = computeNextCronRun(fields, t1) orelse return t1;
    const interval: f64 = @floatFromInt(t2 - t1);
    const raw = jitterFrac(task_id) * cfg.recurring_frac * interval;
    const cap: f64 = @floatFromInt(cfg.recurring_cap_ms);
    const jitter: i64 = @intFromFloat(@min(raw, cap));
    return t1 + jitter;
}

pub fn oneShotJitteredNextCronRunMs(expr: []const u8, from_ms: i64, task_id: []const u8, cfg: JitterConfig) ?i64 {
    const t1 = nextCronRunMs(expr, from_ms) orelse return null;
    if (cfg.one_shot_minute_mod == 0) return t1;
    const tm = localTime(@divFloor(t1, 1000)) orelse return t1;
    const minute: u8 = @intCast(tm.min);
    if (minute % cfg.one_shot_minute_mod != 0) return t1;
    const floor_f: f64 = @floatFromInt(cfg.one_shot_floor_ms);
    const max_f: f64 = @floatFromInt(cfg.one_shot_max_ms);
    const lead: i64 = @intFromFloat(floor_f + jitterFrac(task_id) * (max_f - floor_f));
    return @max(t1 - lead, from_ms);
}

// ---- formatting helpers -----------------------------------------------------

const day_names = [7][]const u8{
    "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
};

const month_names = [12][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};

const month_short = [12][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

/// Formats `(hour, minute)` as `"9:00 AM"` / `"2:30 PM"` matching JS
/// `toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' })`.
pub fn formatLocalTime(a: Allocator, minute: u32, hour: u32) Allocator.Error![]const u8 {
    const h24 = hour % 24;
    const is_pm = h24 >= 12;
    const h12: u32 = if (h24 % 12 == 0) 12 else h24 % 12;
    return std.fmt.allocPrint(a, "{d}:{d:0>2} {s}", .{ h12, minute % 60, if (is_pm) "PM" else "AM" });
}

/// Formats `epoch_ms` as `"Mar 5 at 2:07 PM"` matching QC's `withTimestamp`.
pub fn formatTimestamp(a: Allocator, epoch_ms: i64) Allocator.Error![]const u8 {
    const tm = localTime(@divFloor(epoch_ms, 1000)) orelse return "Jan 1 at 12:00 AM";
    const mon_idx: usize = @intCast(@max(0, @min(11, tm.mon)));
    const h24: u32 = @intCast(@max(0, @min(23, tm.hour)));
    const min: u32 = @intCast(@max(0, @min(59, tm.min)));
    const is_pm = h24 >= 12;
    const h12: u32 = if (h24 % 12 == 0) 12 else h24 % 12;
    return std.fmt.allocPrint(a, "{s} {d} at {d}:{d:0>2} {s}", .{
        month_short[mon_idx],
        @as(u32, @intCast(tm.mday)),
        h12,
        min,
        if (is_pm) "PM" else "AM",
    });
}

/// Formats `epoch_ms` as local `"HH:MM:SS"` matching JS `Date.toTimeString().slice(0, 8)`.
pub fn formatHms(a: Allocator, epoch_ms: i64) Allocator.Error![]const u8 {
    const tm = localTime(@divFloor(epoch_ms, 1000)) orelse return "00:00:00";
    return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(@max(0, @min(23, tm.hour)))),
        @as(u32, @intCast(@max(0, @min(59, tm.min)))),
        @as(u32, @intCast(@max(0, @min(59, tm.sec)))),
    });
}

// ---- cronToHuman ------------------------------------------------------------

fn ordinal(a: Allocator, n: u32) Allocator.Error![]const u8 {
    const rem100 = n % 100;
    const suffix: []const u8 = if (rem100 >= 11 and rem100 <= 13)
        "th"
    else switch (n % 10) {
        1 => "st",
        2 => "nd",
        3 => "rd",
        else => "th",
    };
    return std.fmt.allocPrint(a, "{d}{s}", .{ n, suffix });
}

fn joinList(a: Allocator, items: []const []const u8) Allocator.Error![]const u8 {
    if (items.len == 0) return "";
    if (items.len == 1) return items[0];
    if (items.len == 2) return std.fmt.allocPrint(a, "{s} and {s}", .{ items[0], items[1] });
    const head = try std.mem.join(a, ", ", items[0 .. items.len - 1]);
    return std.fmt.allocPrint(a, "{s} and {s}", .{ head, items[items.len - 1] });
}

const NameKind = enum { plain, hour, ordinal, dow, month };

fn renderName(a: Allocator, kind: NameKind, n: u32) Allocator.Error![]const u8 {
    return switch (kind) {
        .plain => std.fmt.allocPrint(a, "{d}", .{n}),
        .hour => formatLocalTime(a, 0, n),
        .ordinal => ordinal(a, n),
        .dow => day_names[n % 7],
        .month => if (n >= 1 and n <= 12) month_names[n - 1] else std.fmt.allocPrint(a, "{d}", .{n}),
    };
}

fn describeField(a: Allocator, field: []const u8, kind: NameKind, unit: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, field, ',') != null) {
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, field, ',');
        while (it.next()) |p| try out.append(a, try describeField(a, p, kind, unit));
        return joinList(a, out.items);
    }
    if (std.mem.findScalarLast(u8, field, '/')) |slash| {
        if (slash > 0) if (parseDigits(field[slash + 1 ..])) |n| {
            const base = field[0..slash];
            const every_n = if (n == 1)
                try std.fmt.allocPrint(a, "every {s}", .{unit})
            else
                try std.fmt.allocPrint(a, "every {s} {s}", .{ try ordinal(a, n), unit });
            if (std.mem.eql(u8, base, "*")) return every_n;
            return std.fmt.allocPrint(a, "{s} from {s}", .{ every_n, try describeField(a, base, kind, unit) });
        };
    }
    if (std.mem.findScalar(u8, field, '-')) |dash| {
        if (parseDigits(field[0..dash])) |lo| if (parseDigits(field[dash + 1 ..])) |hi| {
            return std.fmt.allocPrint(a, "{s} through {s}", .{ try renderName(a, kind, lo), try renderName(a, kind, hi) });
        };
    }
    if (std.mem.eql(u8, field, "*")) return std.fmt.allocPrint(a, "every {s}", .{unit});
    if (parseDigits(field)) |n| return renderName(a, kind, n);
    return field;
}

fn parseStarStep(field: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, field, "*/")) return null;
    return parseDigits(field[2..]);
}

fn describeMinuteClause(a: Allocator, minute: []const u8) Allocator.Error![]const u8 {
    if (parseStarStep(minute)) |n| {
        return if (n == 1) "Every minute" else std.fmt.allocPrint(a, "Every {s} minute", .{try ordinal(a, n)});
    }
    return std.fmt.allocPrint(a, "At minute {s}", .{try describeField(a, minute, .plain, "minute")});
}

fn describeDayOfMonth(a: Allocator, dom: []const u8) Allocator.Error![]const u8 {
    if (parseStarStep(dom)) |n| {
        return if (n == 1) "every day" else std.fmt.allocPrint(a, "every {s} day", .{try ordinal(a, n)});
    }
    return std.fmt.allocPrint(a, "the {s}", .{try describeField(a, dom, .ordinal, "day")});
}

fn describeGeneric(a: Allocator, minute: []const u8, hour: []const u8, dom: []const u8, month: []const u8, dow: []const u8) Allocator.Error![]const u8 {
    const min_single = parseDigits(minute);
    const hour_single = parseDigits(hour);

    var time_spans_day = false;
    const time_str: []const u8 = if (min_single != null and hour_single != null)
        try std.fmt.allocPrint(a, "At {s}", .{try formatLocalTime(a, min_single.?, hour_single.?)})
    else if (std.mem.eql(u8, minute, "*") and std.mem.eql(u8, hour, "*")) blk: {
        time_spans_day = true;
        break :blk "Every minute";
    } else if (std.mem.eql(u8, minute, "*")) blk: {
        time_spans_day = true;
        break :blk try std.fmt.allocPrint(a, "Every minute of {s}", .{try describeField(a, hour, .hour, "hour")});
    } else if (std.mem.eql(u8, hour, "*")) blk: {
        time_spans_day = true;
        break :blk try std.fmt.allocPrint(a, "{s} of every hour", .{try describeMinuteClause(a, minute)});
    } else blk: {
        time_spans_day = true;
        const hours_text = try describeField(a, hour, .hour, "hour");
        break :blk if (std.mem.eql(u8, minute, "0"))
            try std.fmt.allocPrint(a, "At {s}", .{hours_text})
        else
            try std.fmt.allocPrint(a, "{s} of {s}", .{ try describeMinuteClause(a, minute), hours_text });
    };

    var clauses: std.ArrayList([]const u8) = .empty;
    if (!std.mem.eql(u8, dom, "*")) try clauses.append(a, try std.fmt.allocPrint(a, "on {s}", .{try describeDayOfMonth(a, dom)}));
    if (!std.mem.eql(u8, dow, "*")) try clauses.append(a, try std.fmt.allocPrint(a, "on {s}", .{try describeField(a, dow, .dow, "day")}));
    if (!std.mem.eql(u8, month, "*")) try clauses.append(a, try std.fmt.allocPrint(a, "in {s}", .{try describeField(a, month, .month, "month")}));
    if (clauses.items.len == 0 and !time_spans_day) try clauses.append(a, "every day");

    if (clauses.items.len == 0) return time_str;
    return std.fmt.allocPrint(a, "{s} {s}", .{ time_str, try std.mem.join(a, " ", clauses.items) });
}

/// Converts a 5-field cron expression into a human-readable string matching QC.
pub fn cronToHuman(a: Allocator, cron: []const u8) Allocator.Error![]const u8 {
    const trimmed = std.mem.trim(u8, cron, " \t\r\n\x0b\x0c");
    var parts: [5][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, trimmed, " \t\r\n\x0b\x0c");
    while (it.next()) |tok| {
        if (count >= 5) return cron;
        parts[count] = tok;
        count += 1;
    }
    if (count != 5) return cron;

    const minute = parts[0];
    const hour = parts[1];
    const dom = parts[2];
    const month = parts[3];
    const dow = parts[4];
    const all_dates = std.mem.eql(u8, dom, "*") and std.mem.eql(u8, month, "*") and std.mem.eql(u8, dow, "*");

    if (parseStarStep(minute)) |n| if (std.mem.eql(u8, hour, "*") and all_dates) {
        return if (n == 1) "Every minute" else std.fmt.allocPrint(a, "Every {d} minutes", .{n});
    };

    if (parseDigits(minute)) |m| if (std.mem.eql(u8, hour, "*") and all_dates) {
        return if (m == 0) "Every hour" else std.fmt.allocPrint(a, "Every hour at :{d:0>2}", .{m});
    };

    if (parseDigits(minute)) |m| if (parseStarStep(hour)) |n| if (all_dates) {
        const suffix = if (m == 0) "" else try std.fmt.allocPrint(a, " at :{d:0>2}", .{m});
        return if (n == 1)
            std.fmt.allocPrint(a, "Every hour{s}", .{suffix})
        else
            std.fmt.allocPrint(a, "Every {d} hours{s}", .{ n, suffix });
    };

    const m = parseDigits(minute) orelse return describeGeneric(a, minute, hour, dom, month, dow);
    const h = parseDigits(hour) orelse return describeGeneric(a, minute, hour, dom, month, dow);

    if (all_dates) {
        return std.fmt.allocPrint(a, "Every day at {s}", .{try formatLocalTime(a, m, h)});
    }
    if (std.mem.eql(u8, dom, "*") and std.mem.eql(u8, month, "*") and dow.len == 1 and std.ascii.isDigit(dow[0])) {
        const day_name = day_names[(dow[0] - '0') % 7];
        return std.fmt.allocPrint(a, "Every {s} at {s}", .{ day_name, try formatLocalTime(a, m, h) });
    }
    if (std.mem.eql(u8, dom, "*") and std.mem.eql(u8, month, "*") and std.mem.eql(u8, dow, "1-5")) {
        return std.fmt.allocPrint(a, "Weekdays at {s}", .{try formatLocalTime(a, m, h)});
    }
    return describeGeneric(a, minute, hour, dom, month, dow);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn tzset() void;

const ScopedTz = struct {
    saved: ?[:0]u8,

    fn enter(tz: [:0]const u8) !ScopedTz {
        const old = if (getenv("TZ")) |p| try testing.allocator.dupeSentinel(u8, std.mem.sliceTo(p, 0), 0) else null;
        _ = setenv("TZ", tz.ptr, 1);
        tzset();
        return .{ .saved = old };
    }

    fn exit(self: ScopedTz) void {
        if (self.saved) |old| {
            defer testing.allocator.free(old);
            _ = setenv("TZ", old.ptr, 1);
        } else {
            _ = unsetenv("TZ");
        }
        tzset();
    }
};

test "cron parser: valid and invalid expressions" {
    const f1 = parseCronExpression("*/5 * * * *").?;
    try testing.expectEqual(@as(u7, 12), @popCount(f1.minute));
    try testing.expect(f1.hasMinute(0) and f1.hasMinute(55) and !f1.hasMinute(3));
    try testing.expectEqual(@as(u6, 24), @popCount(f1.hour));
    try testing.expect(f1.domWild() and f1.dowWild());

    const f2 = parseCronExpression("0-23/2 9 1,15 1-3 5-7").?;
    try testing.expectEqual(@as(u7, 12), @popCount(f2.minute));
    try testing.expect(f2.hasHour(9) and !f2.hasHour(10));
    try testing.expect(f2.hasDayOfMonth(1) and f2.hasDayOfMonth(15) and !f2.hasDayOfMonth(2));
    try testing.expect(f2.hasDayOfWeek(5) and f2.hasDayOfWeek(6) and f2.hasDayOfWeek(0));

    const f3 = parseCronExpression("*/100 * * * *").?;
    try testing.expectEqual(@as(u64, 1), f3.minute);

    // Huge steps near maxInt(u32) must not overflow when range.min >= 1 or lo >= 1.
    const f4 = parseCronExpression("1-5/4294967295 * */4294967295 */4294967295 *").?;
    try testing.expect(f4.hasMinute(1) and !f4.hasMinute(2));
    try testing.expect(f4.hasDayOfMonth(1) and !f4.hasDayOfMonth(2));
    try testing.expect(f4.hasMonth(1) and !f4.hasMonth(2));

    for ([_][]const u8{
        "",
        "invalid",
        "* * * *",
        "* * * * * *",
        "99 * * * *",
        "0 25 * * *",
        "0 0 32 * *",
        "0 0 0 * *",
        "0 0 1 13 *",
        "0 0 * * 8",
        "-1 * * * *",
        "1.5 * * * *",
        "*/0 * * * *",
        "5-2 * * * *",
        "1,,2 * * * *",
        "@daily",
    }) |bad| try testing.expect(parseCronExpression(bad) == null);
}

test "cron parser: boundary dates and unreachable expressions" {
    const tz = try ScopedTz.enter("UTC");
    defer tz.exit();

    // Jan 31 00:00:01 -> next "0 0 31 * *" is Mar 31 00:00:00 (Feb has no 31)
    const jan31_2025 = localToEpoch(2025 - 1900, 0, 31, 0, 0, 1).? * 1000;
    const mar31_2025 = localToEpoch(2025 - 1900, 2, 31, 0, 0, 0).? * 1000;
    try testing.expectEqual(mar31_2025, nextCronRunMs("0 0 31 * *", jan31_2025).?);

    // Year rollover: Dec 31 2025 23:59 -> Jan 1 2026 00:00
    const dec31 = localToEpoch(2025 - 1900, 11, 31, 23, 59, 0).? * 1000;
    const jan1 = localToEpoch(2026 - 1900, 0, 1, 0, 0, 0).? * 1000;
    try testing.expectEqual(jan1, nextCronRunMs("*/5 * * * *", dec31).?);

    // Leap year Feb 29: 2025 -> 2028
    const jan1_2025 = localToEpoch(2025 - 1900, 0, 1, 0, 0, 0).? * 1000;
    const feb29_2028 = localToEpoch(2028 - 1900, 1, 29, 0, 0, 0).? * 1000;
    try testing.expectEqual(feb29_2028, nextCronRunMs("0 0 29 2 *", jan1_2025).?);

    // Unreachable: Feb 30
    try testing.expect(nextCronRunMs("0 0 30 2 *", jan1_2025) == null);

    // OR semantics when both dom and dow constrained: "0 0 15 * 1" from Wed Jan 1 2025 -> Mon Jan 6 2025
    const jan6_2025 = localToEpoch(2025 - 1900, 0, 6, 0, 0, 0).? * 1000;
    try testing.expectEqual(jan6_2025, nextCronRunMs("0 0 15 * 1", jan1_2025).?);
}

test "cron parser: DST spring-forward and fall-back in America/New_York" {
    const tz = try ScopedTz.enter("America/New_York");
    defer tz.exit();

    // Spring-forward: 2026-03-08 02:00 EST -> 03:00 EDT (UTC 07:00).
    // 2026-03-08T06:00:00Z = 01:00 EST
    const sf_0100_est: i64 = 1772949600 * 1000;
    const sf_0130_est: i64 = sf_0100_est + 30 * ms_per_minute;
    const sf_0145_est: i64 = sf_0100_est + 45 * ms_per_minute;
    const sf_0300_edt: i64 = sf_0100_est + 60 * ms_per_minute; // 07:00Z
    const sf_0330_edt: i64 = sf_0300_edt + 30 * ms_per_minute; // 07:30Z
    // Next day 2026-03-09 02:30 EDT = 06:30Z (24.5h after 01:00 EST)
    const mar9_0230_edt: i64 = sf_0100_est + (24 * 60 + 30) * ms_per_minute;

    // Non-existent 02:30 skips transition day and fires Mar 9 02:30 EDT.
    try testing.expectEqual(mar9_0230_edt, nextCronRunMs("30 2 * * *", sf_0100_est).?);
    // Wildcard hour fires at 03:30 EDT after the gap.
    try testing.expectEqual(sf_0330_edt, nextCronRunMs("30 * * * *", sf_0130_est).?);
    // 03:00 fires right at 03:00 EDT (07:00Z).
    try testing.expectEqual(sf_0300_edt, nextCronRunMs("0 3 * * *", sf_0130_est).?);
    // Every 15m from 01:45 EST jumps straight across the gap to 03:00 EDT.
    try testing.expectEqual(sf_0300_edt, nextCronRunMs("*/15 * * * *", sf_0145_est).?);

    // Fall-back: 2026-11-01 01:59 EDT -> 01:00 EST (UTC 05:59 -> 06:00).
    // 2026-11-01T04:30:00Z = 00:30 EDT, 05:00:00Z = 01:00 EDT
    const fb_0030_edt: i64 = 1793507400 * 1000;
    const fb_0100_edt: i64 = 1793509200 * 1000;
    const fb_0130_edt: i64 = fb_0100_edt + 30 * ms_per_minute; // 05:30Z
    const fb_0100_est: i64 = fb_0100_edt + 60 * ms_per_minute; // 06:00Z
    const fb_0130_est: i64 = fb_0100_est + 30 * ms_per_minute; // 06:30Z
    const fb_0200_est: i64 = fb_0100_est + 60 * ms_per_minute; // 07:00Z
    // Next day 2026-11-02 01:30 EST = 06:30Z (25h after 01:30 EDT)
    const nov2_0130_est: i64 = fb_0130_edt + 25 * 60 * ms_per_minute;

    // Entering fall-back hour from 00:30 EDT hits first 01:00 EDT (never skips to 01:00 EST).
    try testing.expectEqual(fb_0100_edt, nextCronRunMs("0 1 * * *", fb_0030_edt).?);
    // Before first 01:30 -> fires at 01:30 EDT.
    try testing.expectEqual(fb_0130_edt, nextCronRunMs("30 1 * * *", fb_0100_edt).?);
    // After firing at 01:30 EDT -> skips repeated 01:30 EST, next is Nov 2 01:30 EST.
    try testing.expectEqual(nov2_0130_est, nextCronRunMs("30 1 * * *", fb_0130_edt).?);
    // Starting inside second 01:00 EST -> fires at 01:30 EST (strictly forward, never backward).
    try testing.expectEqual(fb_0130_est, nextCronRunMs("30 1 * * *", fb_0100_est).?);
    // */30 from 01:30 EDT -> skips repeated hour to 02:00 EST.
    try testing.expectEqual(fb_0200_est, nextCronRunMs("*/30 * * * *", fb_0130_edt).?);
    // 0 2 from 01:30 EDT -> 02:00 EST.
    try testing.expectEqual(fb_0200_est, nextCronRunMs("0 2 * * *", fb_0130_edt).?);
}

test "cron parser: cronToHuman and jitter" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("Every 5 minutes", try cronToHuman(a, "*/5 * * * *"));
    try testing.expectEqualStrings("Every minute", try cronToHuman(a, "*/1 * * * *"));
    try testing.expectEqualStrings("Every minute", try cronToHuman(a, "* * * * *"));
    try testing.expectEqualStrings("Every hour", try cronToHuman(a, "0 * * * *"));
    try testing.expectEqualStrings("Every hour at :30", try cronToHuman(a, "30 * * * *"));
    try testing.expectEqualStrings("Every 2 hours", try cronToHuman(a, "0 */2 * * *"));
    try testing.expectEqualStrings("Every 2 hours at :15", try cronToHuman(a, "15 */2 * * *"));
    try testing.expectEqualStrings("Every day at 9:00 AM", try cronToHuman(a, "0 9 * * *"));
    try testing.expectEqualStrings("Every day at 12:00 AM", try cronToHuman(a, "0 0 * * *"));
    try testing.expectEqualStrings("Every day at 12:00 PM", try cronToHuman(a, "0 12 * * *"));
    try testing.expectEqualStrings("Every Monday at 9:00 AM", try cronToHuman(a, "0 9 * * 1"));
    try testing.expectEqualStrings("Every Sunday at 9:00 AM", try cronToHuman(a, "0 9 * * 7"));
    try testing.expectEqualStrings("Weekdays at 9:00 AM", try cronToHuman(a, "0 9 * * 1-5"));
    try testing.expectEqualStrings("At 9:00 AM on the 1st and 15th", try cronToHuman(a, "0 9 1,15 * *"));
    try testing.expectEqualStrings("At 10:00 AM on the 15th in August", try cronToHuman(a, "0 10 15 8 *"));
    try testing.expectEqualStrings("invalid", try cronToHuman(a, "invalid"));

    const tz = try ScopedTz.enter("UTC");
    defer tz.exit();
    const from = localToEpoch(2025 - 1900, 0, 15, 10, 0, 0).? * 1000;
    const base = nextCronRunMs("*/5 * * * *", from).?;
    const j1 = jitteredNextCronRunMs("*/5 * * * *", from, "aabbccdd", default_jitter_config).?;
    const j2 = jitteredNextCronRunMs("*/5 * * * *", from, "aabbccdd", default_jitter_config).?;
    try testing.expectEqual(j1, j2);
    try testing.expect(j1 >= base and j1 <= base + default_jitter_config.recurring_cap_ms);

    const os = oneShotJitteredNextCronRunMs("0 11 * * *", from, "ffffffff", default_jitter_config).?;
    const os_base = nextCronRunMs("0 11 * * *", from).?;
    try testing.expect(os <= os_base and os >= os_base - default_jitter_config.one_shot_max_ms and os >= from);
}
