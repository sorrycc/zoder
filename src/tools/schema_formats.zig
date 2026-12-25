//! JSON Schema `format` validators matching QC's `ajv-formats` 3.0.1 (`full` mode).
//!
//! Follows `ajv-formats/dist/formats.js` as configured by QC's
//! `packages/core/src/utils/schemaValidator.ts`. Unknown format names are ignored
//! (accepted), matching AJV with `strictSchema: false`.

const std = @import("std");
const json = @import("../base/json.zig");
const Engine = @import("../workflow/engine.zig");

const Value = json.Value;

pub const FormatOutcome = enum {
    valid,
    invalid,
    unknown_format,
    regex_timeout,
};

pub const RegexCache = struct {
    runner: ?Engine.RegExpRunner = null,

    pub fn deinit(self: *RegexCache) void {
        if (self.runner) |*r| r.deinit();
        self.runner = null;
    }

    pub fn get(self: *RegexCache) ?*Engine.RegExpRunner {
        if (self.runner == null) {
            self.runner = Engine.RegExpRunner.init(Engine.RegExpRunner.default_max_polls) catch return null;
        }
        return &self.runner.?;
    }
};

/// Validates `val` against the `ajv-formats` full format `name`.
/// Matches `ajv-formats` type scoping: string formats apply only to strings,
/// numeric formats (`int32`, `int64`, `float`, `double`) apply only to numbers.
pub fn checkFormat(name: []const u8, val: Value, re_cache: *RegexCache) FormatOutcome {
    const Format = enum {
        date,
        time,
        @"date-time",
        @"iso-time",
        @"iso-date-time",
        duration,
        uri,
        @"uri-reference",
        @"uri-template",
        url,
        email,
        hostname,
        ipv4,
        ipv6,
        regex,
        uuid,
        @"json-pointer",
        @"json-pointer-uri-fragment",
        @"relative-json-pointer",
        byte,
        int32,
        int64,
        float,
        double,
        password,
        binary,
    };

    const fmt = std.meta.stringToEnum(Format, name) orelse return .unknown_format;
    switch (fmt) {
        .int32 => return checkInt32(val),
        .int64 => return checkInt64(val),
        .float, .double => return checkNumberFormat(val),
        else => {},
    }

    // String formats apply only to JSON strings.
    const s = switch (val) {
        .string => |str| str,
        else => return .valid,
    };

    return switch (fmt) {
        .date => if (isDate(s)) .valid else .invalid,
        .time => if (isTime(s, true)) .valid else .invalid,
        .@"date-time" => if (isDateTime(s, true)) .valid else .invalid,
        .@"iso-time" => if (isTime(s, false)) .valid else .invalid,
        .@"iso-date-time" => if (isDateTime(s, false)) .valid else .invalid,
        .duration => if (isDuration(s)) .valid else .invalid,
        .uri => checkUri(s, re_cache),
        .@"uri-reference" => checkRegex(uri_reference_re, "i", s, re_cache),
        .@"uri-template" => checkRegex(uri_template_re, "i", s, re_cache),
        .url => checkRegex(url_re, "iu", s, re_cache),
        .email => if (isEmail(s)) .valid else .invalid,
        .hostname => if (isHostname(s)) .valid else .invalid,
        .ipv4 => if (isIpv4(s)) .valid else .invalid,
        .ipv6 => if (isIpv6(s)) .valid else .invalid,
        .regex => checkRegexFormat(s, re_cache),
        .uuid => if (isUuid(s)) .valid else .invalid,
        .@"json-pointer" => if (isJsonPointer(s)) .valid else .invalid,
        .@"json-pointer-uri-fragment" => if (isJsonPointerUriFragment(s)) .valid else .invalid,
        .@"relative-json-pointer" => if (isRelativeJsonPointer(s)) .valid else .invalid,
        .byte => if (isByte(s)) .valid else .invalid,
        .password, .binary => .valid,
        .int32, .int64, .float, .double => unreachable,
    };
}

// Exact regexes from `ajv-formats/dist/formats.js` (fullFormats).
const uri_re =
    "^(?:[a-z][a-z0-9+\\-.]*:)(?:\\/?\\/(?:(?:[a-z0-9\\-._~!$&'()*+,;=:]|%[0-9a-f]{2})*@)?(?:\\[(?:(?:(?:(?:[0-9a-f]{1,4}:){6}|::(?:[0-9a-f]{1,4}:){5}|(?:[0-9a-f]{1,4})?::(?:[0-9a-f]{1,4}:){4}|(?:(?:[0-9a-f]{1,4}:){0,1}[0-9a-f]{1,4})?::(?:[0-9a-f]{1,4}:){3}|(?:(?:[0-9a-f]{1,4}:){0,2}[0-9a-f]{1,4})?::(?:[0-9a-f]{1,4}:){2}|(?:(?:[0-9a-f]{1,4}:){0,3}[0-9a-f]{1,4})?::[0-9a-f]{1,4}:|(?:(?:[0-9a-f]{1,4}:){0,4}[0-9a-f]{1,4})?::)(?:[0-9a-f]{1,4}:[0-9a-f]{1,4}|(?:(?:25[0-5]|2[0-4]\\d|[01]?\\d\\d?)\\.){3}(?:25[0-5]|2[0-4]\\d|[01]?\\d\\d?))|(?:(?:[0-9a-f]{1,4}:){0,5}[0-9a-f]{1,4})?::[0-9a-f]{1,4}|(?:(?:[0-9a-f]{1,4}:){0,6}[0-9a-f]{1,4})?::)|[Vv][0-9a-f]+\\.[a-z0-9\\-._~!$&'()*+,;=:]+)\\]|(?:(?:25[0-5]|2[0-4]\\d|[01]?\\d\\d?)\\.){3}(?:25[0-5]|2[0-4]\\d|[01]?\\d\\d?)|(?:[a-z0-9\\-._~!$&'()*+,;=]|%[0-9a-f]{2})*)(?::\\d*)?(?:\\/(?:[a-z0-9\\-._~!$&'()*+,;=:@]|%[0-9a-f]{2})*)*|\\/(?:(?:[a-z0-9\\-._~!$&'()*+,;=:@]|%[0-9a-f]{2})+(?:\\/(?:[a-z0-9\\-._~!$&'()*+,;=:@]|%[0-9a-f]{2})*)*)?|(?:[a-z0-9\\-._~!$&'()*+,;=:@]|%[0-9a-f]{2})+(?:\\/(?:[a-z0-9\\-._~!$&'()*+,;=:@]|%[0-9a-f]{2})*)*)(?:\\?(?:[a-z0-9\\-._~!$&'()*+,;=:@/?]|%[0-9a-f]{2})*)?(?:#(?:[a-z0-9\\-._~!$&'()*+,;=:@/?]|%[0-9a-f]{2})*)?$";

const uri_reference_re =
    "^(?:[a-z][a-z0-9+\\-.]*:)?(?:\\/?\\/(?:(?:[a-z0-9\\-._~!$&'()*+,;=:]|%[0-9a-f]{2})*@)?(?:\\[(?:(?:(?:(?:[0-9a-f]{1,4}:){6}|::(?:[0-9a-f]{1,4}:){5}|(?:[0-9a-f]{1,4})?::(?:[0-9a-f]{1,4}:){4}|(?:(?:[0-9a-f]{1,4}:){0,1}[0-9a-f]{1,4})?::(?:[0-9a-f]{1,4}:){3}|(?:(?:[0-9a-f]{1,4}:){0,2}[0-9a-f]{1,4})?::(?:[0-9a-f]{1,4}:){2}|(?:(?:[0-9a-f]{1,4}:){0,3}[0-9a-f]{1,4})?::[0-9a-f]{1,4}:|(?:(?:[0-9a-f]{1,4}:){0,4}[0-9a-f]{1,4})?::)(?:[0-9a-f]{1,4}:[0-9a-f]{1,4}|(?:(?:25[0-5]|2[0-4]\\d|[01]?\\d\\d?)\\.){3}(?:25[0-5]|2[0-4]\\d|[01]?\\d\\d?))|(?:(?:[0-9a-f]{1,4}:){0,5}[0-9a-f]{1,4})?::[0-9a-f]{1,4}|(?:(?:[0-9a-f]{1,4}:){0,6}[0-9a-f]{1,4})?::)|[Vv][0-9a-f]+\\.[a-z0-9\\-._~!$&'()*+,;=:]+)\\]|(?:(?:25[0-5]|2[0-4]\\d|[01]?\\d\\d?)\\.){3}(?:25[0-5]|2[0-4]\\d|[01]?\\d\\d?)|(?:[a-z0-9\\-._~!$&'\"()*+,;=]|%[0-9a-f]{2})*)(?::\\d*)?(?:\\/(?:[a-z0-9\\-._~!$&'\"()*+,;=:@]|%[0-9a-f]{2})*)*|\\/(?:(?:[a-z0-9\\-._~!$&'\"()*+,;=:@]|%[0-9a-f]{2})+(?:\\/(?:[a-z0-9\\-._~!$&'\"()*+,;=:@]|%[0-9a-f]{2})*)*)?|(?:[a-z0-9\\-._~!$&'\"()*+,;=:@]|%[0-9a-f]{2})+(?:\\/(?:[a-z0-9\\-._~!$&'\"()*+,;=:@]|%[0-9a-f]{2})*)*)?(?:\\?(?:[a-z0-9\\-._~!$&'\"()*+,;=:@/?]|%[0-9a-f]{2})*)?(?:#(?:[a-z0-9\\-._~!$&'\"()*+,;=:@/?]|%[0-9a-f]{2})*)?$";

const uri_template_re =
    "^(?:(?:[^\\x00-\\x20\"'<>%\\\\^`{|}]|%[0-9a-f]{2})|\\{[+#./;?&=,!@|]?(?:[a-z0-9_]|%[0-9a-f]{2})+(?::[1-9][0-9]{0,3}|\\*)?(?:,(?:[a-z0-9_]|%[0-9a-f]{2})+(?::[1-9][0-9]{0,3}|\\*)?)*\\})*$";

const url_re =
    "^(?:https?|ftp):\\/\\/(?:\\S+(?::\\S*)?@)?(?:(?!(?:10|127)(?:\\.\\d{1,3}){3})(?!(?:169\\.254|192\\.168)(?:\\.\\d{1,3}){2})(?!172\\.(?:1[6-9]|2\\d|3[0-1])(?:\\.\\d{1,3}){2})(?:[1-9]\\d?|1\\d\\d|2[01]\\d|22[0-3])(?:\\.(?:1?\\d{1,2}|2[0-4]\\d|25[0-5])){2}(?:\\.(?:[1-9]\\d?|1\\d\\d|2[0-4]\\d|25[0-4]))|(?:(?:[a-z0-9\\u{00a1}-\\u{ffff}]+-)*[a-z0-9\\u{00a1}-\\u{ffff}]+)(?:\\.(?:[a-z0-9\\u{00a1}-\\u{ffff}]+-)*[a-z0-9\\u{00a1}-\\u{ffff}]+)*(?:\\.(?:[a-z\\u{00a1}-\\u{ffff}]{2,})))(?::\\d{2,5})?(?:\\/[^\\s]*)?$";

fn checkRegex(pattern: []const u8, flags: []const u8, input: []const u8, re_cache: *RegexCache) FormatOutcome {
    const runner = re_cache.get() orelse return .invalid;
    return switch (runner.testMatch(pattern, flags, input)) {
        .matched => .valid,
        .no_match, .invalid_pattern, .@"error" => .invalid,
        .timeout => .regex_timeout,
    };
}

fn checkUri(s: []const u8, re_cache: *RegexCache) FormatOutcome {
    // Matches `ajv-formats`: NOT_URI_FRAGMENT = /\/|:/
    if (std.mem.findAny(u8, s, "/:") == null) return .invalid;
    return checkRegex(uri_re, "i", s, re_cache);
}

fn checkRegexFormat(s: []const u8, re_cache: *RegexCache) FormatOutcome {
    // Matches `ajv-formats`: Z_ANCHOR = /[^\\]\\Z/
    var i: usize = 0;
    while (i + 2 < s.len) : (i += 1) {
        if (s[i] != '\\' and s[i + 1] == '\\' and s[i + 2] == 'Z') return .invalid;
    }
    const runner = re_cache.get() orelse return .invalid;
    return if (runner.isValidPattern(s, "")) .valid else .invalid;
}

// ---- numeric formats --------------------------------------------------------

fn asFiniteF64(val: Value) ?f64 {
    return switch (val) {
        .integer => |n| @floatFromInt(n),
        .float => |f| if (std.math.isFinite(f)) f else null,
        .number_string => |s| blk: {
            const f = std.fmt.parseFloat(f64, s) catch break :blk null;
            break :blk if (std.math.isFinite(f)) f else null;
        },
        else => null,
    };
}

fn checkInt32(val: Value) FormatOutcome {
    return switch (val) {
        .integer => |n| if (n >= std.math.minInt(i32) and n <= std.math.maxInt(i32)) .valid else .invalid,
        .float, .number_string => blk: {
            const f = asFiniteF64(val) orelse break :blk .invalid;
            if (@trunc(f) != f) break :blk .invalid;
            break :blk if (f >= -2147483648.0 and f <= 2147483647.0) .valid else .invalid;
        },
        else => .valid,
    };
}

fn checkInt64(val: Value) FormatOutcome {
    return switch (val) {
        .integer => .valid,
        .float, .number_string => blk: {
            const f = asFiniteF64(val) orelse break :blk .invalid;
            break :blk if (@trunc(f) == f) .valid else .invalid;
        },
        else => .valid,
    };
}

fn checkNumberFormat(val: Value) FormatOutcome {
    return switch (val) {
        .integer, .float, .number_string => .valid,
        else => .valid,
    };
}

// ---- date / time / date-time / duration -------------------------------------

fn isLeapYear(year: u32) bool {
    return year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
}

fn parseDigits(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    var acc: u32 = 0;
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
        acc = acc * 10 + (ch - '0');
    }
    return acc;
}

pub fn isDate(s: []const u8) bool {
    if (s.len != 10) return false;
    if (s[4] != '-' or s[7] != '-') return false;
    const year = parseDigits(s[0..4]) orelse return false;
    const month = parseDigits(s[5..7]) orelse return false;
    const day = parseDigits(s[8..10]) orelse return false;
    if (month < 1 or month > 12) return false;
    const days = [_]u32{ 0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    const max_day: u32 = if (month == 2 and isLeapYear(year)) 29 else days[month];
    return day >= 1 and day <= max_day;
}

pub fn isTime(s: []const u8, strict_tz: bool) bool {
    // Matches `ajv-formats` TIME: /^(\d\d):(\d\d):(\d\d(?:\.\d+)?)(z|([+-])(\d\d)(?::?(\d\d))?)?$/i
    if (s.len < 8) return false;
    if (s[2] != ':' or s[5] != ':') return false;
    const hr: i32 = @intCast(parseDigits(s[0..2]) orelse return false);
    const min: i32 = @intCast(parseDigits(s[3..5]) orelse return false);
    const sec_int: i32 = @intCast(parseDigits(s[6..8]) orelse return false);
    var pos: usize = 8;
    if (pos < s.len and s[pos] == '.') {
        pos += 1;
        const frac_start = pos;
        while (pos < s.len and std.ascii.isDigit(s[pos])) : (pos += 1) {}
        if (pos == frac_start) return false;
    }

    var has_tz = false;
    var tz_sign: i32 = 1;
    var tz_h: i32 = 0;
    var tz_m: i32 = 0;

    if (pos < s.len) {
        has_tz = true;
        if (s[pos] == 'Z' or s[pos] == 'z') {
            pos += 1;
        } else if (s[pos] == '+' or s[pos] == '-') {
            tz_sign = if (s[pos] == '-') -1 else 1;
            pos += 1;
            if (pos + 2 > s.len) return false;
            tz_h = @intCast(parseDigits(s[pos .. pos + 2]) orelse return false);
            pos += 2;
            if (pos < s.len) {
                if (s[pos] == ':') pos += 1;
                if (pos + 2 > s.len) return false;
                tz_m = @intCast(parseDigits(s[pos .. pos + 2]) orelse return false);
                pos += 2;
            }
        } else {
            return false;
        }
    }
    if (pos != s.len) return false;
    if (tz_h > 23 or tz_m > 59 or (strict_tz and !has_tz)) return false;

    if (hr <= 23 and min <= 59 and sec_int < 60) return true;
    // Leap second check matching `ajv-formats` exactly:
    // sec < 61 means sec_int <= 60 (including 60.xxx).
    const utc_min = min - tz_m * tz_sign;
    const utc_hr = hr - tz_h * tz_sign - @as(i32, if (utc_min < 0) 1 else 0);
    return (utc_hr == 23 or utc_hr == -1) and (utc_min == 59 or utc_min == -1) and sec_int < 61;
}

fn isDateTimeSep(ch: u8) bool {
    return ch == 'T' or ch == 't' or ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0B or ch == 0x0C;
}

pub fn isDateTime(s: []const u8, strict_tz: bool) bool {
    // Matches `str.split(/t|\s/i)` having length 2 and valid date + time.
    var sep_pos: ?usize = null;
    for (s, 0..) |ch, i| {
        if (isDateTimeSep(ch)) {
            if (sep_pos != null) return false;
            sep_pos = i;
        }
    }
    const pos = sep_pos orelse return false;
    return isDate(s[0..pos]) and isTime(s[pos + 1 ..], strict_tz);
}

pub fn isDuration(s: []const u8) bool {
    // Matches /^P(?!$)((\d+Y)?(\d+M)?(\d+D)?(T(?=\d)(\d+H)?(\d+M)?(\d+S)?)?|(\d+W)?)$/
    if (s.len < 2 or s[0] != 'P') return false;
    var pos: usize = 1;

    // Check weeks-only form: \d+W
    {
        var w = pos;
        while (w < s.len and std.ascii.isDigit(s[w])) : (w += 1) {}
        if (w > pos and w + 1 == s.len and s[w] == 'W') return true;
    }

    // Date part: optional Y, M, D in order.
    var stage: u8 = 0; // 0: start, 1: after Y, 2: after M, 3: after D
    while (pos < s.len and s[pos] != 'T') {
        const start = pos;
        while (pos < s.len and std.ascii.isDigit(s[pos])) : (pos += 1) {}
        if (pos == start or pos >= s.len) return false;
        const unit = s[pos];
        pos += 1;
        const next_stage: u8 = switch (unit) {
            'Y' => 1,
            'M' => 2,
            'D' => 3,
            else => return false,
        };
        if (next_stage <= stage) return false;
        stage = next_stage;
    }

    if (pos == s.len) return true;
    // Time part: T followed by at least one digit and H, M, S in order.
    if (s[pos] != 'T') return false;
    pos += 1;
    if (pos >= s.len or !std.ascii.isDigit(s[pos])) return false;

    var tstage: u8 = 0; // 0: start, 1: after H, 2: after M, 3: after S
    while (pos < s.len) {
        const start = pos;
        while (pos < s.len and std.ascii.isDigit(s[pos])) : (pos += 1) {}
        if (pos == start or pos >= s.len) return false;
        const unit = s[pos];
        pos += 1;
        const next_stage: u8 = switch (unit) {
            'H' => 1,
            'M' => 2,
            'S' => 3,
            else => return false,
        };
        if (next_stage <= tstage) return false;
        tstage = next_stage;
    }
    return true;
}

// ---- email / hostname / ipv4 / ipv6 / uuid ----------------------------------

fn isEmailLocalChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or
        std.mem.findScalar(u8, "!#$%&'*+/=?^_`{|}~-", ch) != null;
}

fn isEmailHostLabel(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphanumeric(s[0]) or !std.ascii.isAlphanumeric(s[s.len - 1])) return false;
    for (s) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    }
    return true;
}

pub fn isEmail(s: []const u8) bool {
    // Matches `ajv-formats` fullFormats.email:
    // /^[a-z0-9!#$%&'*+/=?^_`{|}~-]+(?:\.[a-z0-9!#$%&'*+/=?^_`{|}~-]+)*@(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/i
    const at = std.mem.findScalar(u8, s, '@') orelse return false;
    const local = s[0..at];
    const domain = s[at + 1 ..];
    if (local.len == 0 or domain.len == 0) return false;
    if (std.mem.findScalar(u8, domain, '@') != null) return false;

    var local_it = std.mem.splitScalar(u8, local, '.');
    while (local_it.next()) |part| {
        if (part.len == 0) return false;
        for (part) |ch| if (!isEmailLocalChar(ch)) return false;
    }

    var label_count: usize = 0;
    var dom_it = std.mem.splitScalar(u8, domain, '.');
    while (dom_it.next()) |label| {
        if (!isEmailHostLabel(label)) return false;
        label_count += 1;
    }
    return label_count >= 2;
}

pub fn isHostname(s: []const u8) bool {
    // Matches `ajv-formats` fullFormats.hostname:
    // /^(?=.{1,253}\.?$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[-0-9a-z]{0,61}[0-9a-z])?)*\.?$/i
    if (s.len == 0) return false;
    const body = if (s[s.len - 1] == '.') s[0 .. s.len - 1] else s;
    if (body.len == 0 or body.len > 253) return false;
    var it = std.mem.splitScalar(u8, body, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (!isEmailHostLabel(label)) return false;
    }
    return true;
}

fn isIpv4Octet(s: []const u8) bool {
    if (s.len == 0 or s.len > 3) return false;
    if (s.len > 1 and s[0] == '0') return false;
    const n = parseDigits(s) orelse return false;
    return n <= 255;
}

pub fn isIpv4(s: []const u8) bool {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |octet| {
        if (!isIpv4Octet(octet)) return false;
        count += 1;
    }
    return count == 4;
}

fn isHexGroup(s: []const u8) bool {
    if (s.len == 0 or s.len > 4) return false;
    for (s) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

pub fn isIpv6(s: []const u8) bool {
    // Matches `ajv-formats` fullFormats.ipv6 (standard RFC 4291 / 5952 hex groups + optional embedded IPv4).
    if (s.len < 2) return false;

    var left_groups: usize = 0;
    var right_groups: usize = 0;
    var has_double_colon = false;
    var has_ipv4 = false;

    const dbl = std.mem.find(u8, s, "::");
    if (dbl) |pos| {
        has_double_colon = true;
        // At most one "::" allowed.
        if (std.mem.findPos(u8, s, pos + 2, "::") != null) return false;
        const left = s[0..pos];
        const right = s[pos + 2 ..];
        if (left.len > 0) {
            if (left[0] == ':' or left[left.len - 1] == ':') return false;
            var it = std.mem.splitScalar(u8, left, ':');
            while (it.next()) |g| {
                if (!isHexGroup(g)) return false;
                left_groups += 1;
            }
        }
        if (right.len > 0) {
            if (right[0] == ':' or right[right.len - 1] == ':') return false;
            var it = std.mem.splitScalar(u8, right, ':');
            while (it.next()) |g| {
                if (it.peek() == null and std.mem.findScalar(u8, g, '.') != null) {
                    if (!isIpv4(g)) return false;
                    has_ipv4 = true;
                    right_groups += 2;
                } else {
                    if (!isHexGroup(g)) return false;
                    right_groups += 1;
                }
            }
        }
        const total = left_groups + right_groups;
        // `::` must compress at least one 16-bit group (note `ajv-formats` allows e.g. `1:2:3:4:5:6:7::`, total == 7, and rejects total >= 8, except `::` alone has total 0).
        if (has_ipv4) return total <= 7 and left_groups <= 5;
        return total <= 7;
    } else {
        if (s[0] == ':' or s[s.len - 1] == ':') return false;
        var it = std.mem.splitScalar(u8, s, ':');
        var total: usize = 0;
        while (it.next()) |g| {
            if (it.peek() == null and std.mem.findScalar(u8, g, '.') != null) {
                if (!isIpv4(g)) return false;
                total += 2;
            } else {
                if (!isHexGroup(g)) return false;
                total += 1;
            }
        }
        return total == 8 and !has_double_colon;
    }
}

pub fn isUuid(s: []const u8) bool {
    // Matches /^(?:urn:uuid:)?[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i
    const body = if (s.len >= 9 and std.ascii.eqlIgnoreCase(s[0..9], "urn:uuid:")) s[9..] else s;
    if (body.len != 36) return false;
    for (body, 0..) |ch, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (ch != '-') return false;
        } else {
            if (!std.ascii.isHex(ch)) return false;
        }
    }
    return true;
}

// ---- json-pointer / relative-json-pointer / byte ----------------------------

pub fn isJsonPointer(s: []const u8) bool {
    // Matches /^(?:\/(?:[^~/]|~0|~1)*)*$/
    if (s.len == 0) return true;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '/') return false;
        i += 1;
        while (i < s.len and s[i] != '/') {
            if (s[i] == '~') {
                if (i + 1 >= s.len or (s[i + 1] != '0' and s[i + 1] != '1')) return false;
                i += 2;
            } else {
                i += 1;
            }
        }
    }
    return true;
}

pub fn isJsonPointerUriFragment(s: []const u8) bool {
    // Matches /^#(?:\/(?:[a-z0-9_\-.!$&'()*+,;:=@]|%[0-9a-f]{2}|~0|~1)*)*$/i
    if (s.len == 0 or s[0] != '#') return false;
    var i: usize = 1;
    while (i < s.len) {
        if (s[i] != '/') return false;
        i += 1;
        while (i < s.len and s[i] != '/') {
            const ch = s[i];
            if (ch == '~') {
                if (i + 1 >= s.len or (s[i + 1] != '0' and s[i + 1] != '1')) return false;
                i += 2;
            } else if (ch == '%') {
                if (i + 2 >= s.len or !std.ascii.isHex(s[i + 1]) or !std.ascii.isHex(s[i + 2])) return false;
                i += 3;
            } else if (std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "_-.!$&'()*+,;:=@", ch) != null) {
                i += 1;
            } else {
                return false;
            }
        }
    }
    return true;
}

pub fn isRelativeJsonPointer(s: []const u8) bool {
    // Matches /^(?:0|[1-9][0-9]*)(?:#|(?:\/(?:[^~/]|~0|~1)*)*)$/
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[0] == '0') {
        i = 1;
    } else if (s[0] >= '1' and s[0] <= '9') {
        i = 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
    } else {
        return false;
    }
    const rest = s[i..];
    if (rest.len == 1 and rest[0] == '#') return true;
    return isJsonPointer(rest);
}

fn isBase64Line(line: []const u8) bool {
    if (line.len % 4 != 0) return false;
    if (line.len == 0) return true;
    var end = line.len;
    if (line[end - 1] == '=') {
        end -= 1;
        if (line[end - 1] == '=') end -= 1;
    }
    for (line[0..end]) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '/';
        if (!ok) return false;
    }
    return true;
}

pub fn isByte(s: []const u8) bool {
    // Matches `ajv-formats` BYTE = /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/gm
    // Because of the `m` flag, returns true if any line (split on \r or \n) matches.
    var start: usize = 0;
    var i: usize = 0;
    while (i <= s.len) : (i += 1) {
        if (i == s.len or s[i] == '\n' or s[i] == '\r') {
            if (isBase64Line(s[start..i])) return true;
            if (i < s.len and s[i] == '\r' and i + 1 < s.len and s[i + 1] == '\n') i += 1;
            start = i + 1;
        }
    }
    return false;
}

// ---- tests ------------------------------------------------------------------

test "schema formats: core ajv-formats cases" {
    var cache: RegexCache = .{};
    defer cache.deinit();

    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("date", .{ .string = "2024-02-29" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("date", .{ .string = "2025-02-29" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("time", .{ .string = "23:59:60Z" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("time", .{ .string = "12:00:00" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("iso-time", .{ .string = "12:00:00" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("date-time", .{ .string = "2025-04-08T10:20:30+08:00" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("date-time", .{ .string = "2025-04-08T10:20:30" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("iso-date-time", .{ .string = "2025-04-08 10:20:30" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("duration", .{ .string = "P1Y2M3DT4H5M6S" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("duration", .{ .string = "PT" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("email", .{ .string = "a.b+1@example.com" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("email", .{ .string = "a@localhost" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("hostname", .{ .string = "sub.example.com." }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("ipv4", .{ .string = "192.168.0.1" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("ipv4", .{ .string = "256.0.0.1" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("ipv6", .{ .string = "2001:db8::1" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("ipv6", .{ .string = "::ffff:192.0.2.128" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("ipv6", .{ .string = "1::2::3" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("uuid", .{ .string = "550e8400-e29b-41d4-a716-446655440000" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("uri", .{ .string = "https://example.com/a?b=1#c" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("uri", .{ .string = "/relative/path" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("uri-reference", .{ .string = "/relative/path" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("uri-template", .{ .string = "https://example.com/{id}{?q}" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("url", .{ .string = "https://example.com/path" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("url", .{ .string = "http://127.0.0.1/path" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("json-pointer", .{ .string = "/a~1b/c~0d" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("json-pointer", .{ .string = "/a~2b" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("json-pointer-uri-fragment", .{ .string = "#/a/b" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("relative-json-pointer", .{ .string = "1/a/b" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("byte", .{ .string = "SGVsbG8=" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("byte", .{ .string = "not-base64!" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("regex", .{ .string = "^[a-z]+$" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("regex", .{ .string = "[unclosed" }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("regex", .{ .string = "a\\Z" }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("int32", .{ .integer = 2147483647 }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("int32", .{ .integer = 2147483648 }, &cache));
    try std.testing.expectEqual(FormatOutcome.valid, checkFormat("int64", .{ .integer = 9007199254740991 }, &cache));
    try std.testing.expectEqual(FormatOutcome.invalid, checkFormat("int64", .{ .float = 1.5 }, &cache));
    try std.testing.expectEqual(FormatOutcome.unknown_format, checkFormat("google-duration", .{ .string = "10s" }, &cache));
}
