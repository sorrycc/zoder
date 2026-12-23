//! The `---` block at the start of a skill file, as JSON values. Knows the
//! part of YAML that people use there: block and flow collections, quoted,
//! plain and block scalars, comments. No anchors, tags or several documents.
//! The repair of common mistakes is that of QC `skills/yamlRepair.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

const max_depth = 32;

pub const Error = error{ OutOfMemory, Invalid };

pub const Parts = struct {
    /// Between the two fences; null without them.
    front: ?[]const u8,
    /// Trimmed.
    body: []const u8,
};

pub fn split(text_: []const u8) Parts {
    const text = if (std.mem.startsWith(u8, text_, "\u{feff}")) text_[3..] else text_;
    const none: Parts = .{ .front = null, .body = util.trimSpace(text) };
    const start = fence(text, 0) orelse return none;
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, text[0..start], "\r\n"), "---")) return none;
    var at = start;
    while (at < text.len) {
        const next = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, text[at..next], "\r"), "---")) return .{
            .front = std.mem.trimEnd(u8, text[start..@max(start, at -| 1)], "\r"),
            .body = util.trimSpace(text[@min(next + 1, text.len)..]),
        };
        at = next + 1;
    }
    return none;
}

fn fence(text: []const u8, from: usize) ?usize {
    return (std.mem.findScalarPos(u8, text, from, '\n') orelse return null) + 1;
}

/// The mapping in `text`. Strings may point into it.
pub fn parse(a: Allocator, text: []const u8) Error!Value {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, std.mem.trimEnd(u8, l, "\r"));
    var p: Parser = .{ .a = a, .lines = lines.items };
    const v = try p.node(-1, 0);
    if (try p.peek() != null) return error.Invalid;
    return if (v == .object) v else error.Invalid;
}

const Line = struct { indent: isize, text: []const u8 };

const Parser = struct {
    a: Allocator,
    lines: [][]const u8,
    at: usize = 0,

    /// The next line that is not blank or a comment.
    fn peek(p: *Parser) Error!?Line {
        while (p.at < p.lines.len) : (p.at += 1) {
            const raw = p.lines[p.at];
            const text = std.mem.trimStart(u8, raw, " ");
            if (text.len == 0 or text[0] == '#' or util.trimSpace(text).len == 0) continue;
            if (text[0] == '\t') return error.Invalid;
            return .{ .indent = @intCast(raw.len - text.len), .text = std.mem.trimEnd(u8, text, " \t") };
        }
        return null;
    }

    /// Whatever stands further to the right than `parent`; null for nothing.
    fn node(p: *Parser, parent: isize, depth: usize) Error!Value {
        if (depth > max_depth) return error.Invalid;
        const l = try p.peek() orelse return .null;
        if (l.indent <= parent) return .null;
        if (isItem(l.text)) return p.sequence(l.indent, depth);
        if (try keyEnd(l.text) != null) return p.mapping(l.indent, depth);
        return p.scalar(l.text, parent, depth);
    }

    fn mapping(p: *Parser, indent: isize, depth: usize) Error!Value {
        var out = json.emptyObject();
        while (try p.peek()) |l| {
            if (l.indent < indent) break;
            if (l.indent > indent or isItem(l.text)) return error.Invalid;
            const end = try keyEnd(l.text) orelse return error.Invalid;
            const key = try p.keyText(util.trimSpace(l.text[0..end]));
            if (out.object.contains(key)) return error.Invalid;
            const rest = util.trimSpace(l.text[end + 1 ..]);
            const v = if (rest.len == 0 or rest[0] == '#') blk: {
                p.at += 1;
                // A list may stand right below its key.
                const next = try p.peek() orelse break :blk Value.null;
                if (next.indent == indent and isItem(next.text)) break :blk try p.sequence(indent, depth + 1);
                break :blk try p.node(indent, depth + 1);
            } else if (isItem(rest)) return error.Invalid else try p.scalar(rest, indent, depth + 1);
            try json.put(p.a, &out, key, v);
        }
        return out;
    }

    fn sequence(p: *Parser, indent: isize, depth: usize) Error!Value {
        var out = json.emptyArray(p.a);
        while (try p.peek()) |l| {
            if (l.indent < indent or !isItem(l.text)) {
                if (l.indent > indent) return error.Invalid;
                break;
            }
            if (l.indent > indent) return error.Invalid;
            const rest = std.mem.trimStart(u8, l.text[1..], " ");
            if (rest.len == 0 or rest[0] == '#') {
                p.at += 1;
            } else {
                // Without its dash, the item is a node like any other.
                const line = try p.a.dupe(u8, p.lines[p.at]);
                line[@intCast(indent)] = ' ';
                p.lines[p.at] = line;
            }
            try json.push(&out, try p.node(indent, depth + 1));
        }
        return out;
    }

    fn keyText(p: *Parser, raw: []const u8) Error![]const u8 {
        if (raw.len == 0) return error.Invalid;
        if (raw[0] == '"' or raw[0] == '\'') {
            var c: Cursor = .{ .a = p.a, .s = raw };
            const s = c.quoted() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Invalid;
            return if (c.at == raw.len) s else error.Invalid;
        }
        return if (isIndicator(raw)) error.Invalid else raw;
    }

    /// `text` starts on the current line; what belongs to it stands further to
    /// the right than `parent`.
    fn scalar(p: *Parser, text: []const u8, parent: isize, depth: usize) Error!Value {
        switch (text[0]) {
            '|', '>' => return .{ .string = try p.block(text, parent) },
            '"', '\'', '[', '{' => {
                // Join lines until it is complete.
                var all: std.ArrayList(u8) = .empty;
                try all.appendSlice(p.a, text);
                while (true) {
                    p.at += 1;
                    var c: Cursor = .{ .a = p.a, .s = all.items };
                    const v = c.value(depth) catch |e| switch (e) {
                        error.OutOfMemory, error.Invalid => |x| return x,
                        error.Incomplete => {
                            if (p.at >= p.lines.len) return error.Invalid;
                            const more = util.trimSpace(p.lines[p.at]);
                            const blank = all.items[all.items.len - 1] == '\n';
                            if (more.len == 0) {
                                try all.append(p.a, '\n');
                            } else {
                                if (!blank) try all.append(p.a, ' ');
                                try all.appendSlice(p.a, more);
                            }
                            continue;
                        },
                    };
                    const rest = c.s[c.at..];
                    const after = util.trimSpace(rest);
                    if (after.len > 0 and (after[0] != '#' or after.ptr == rest.ptr)) return error.Invalid;
                    return v;
                }
            },
            else => {},
        }
        if (isIndicator(text)) return error.Invalid;
        var out: std.ArrayList(u8) = .empty;
        var part = text;
        while (true) {
            const kept = uncomment(part);
            if (try keyEnd(kept) != null) return error.Invalid;
            try out.appendSlice(p.a, kept);
            p.at += 1;
            if (kept.len < part.len) break; // a comment ends it
            var blanks: usize = 0;
            while (p.at < p.lines.len and util.trimSpace(p.lines[p.at]).len == 0) : (p.at += 1) blanks += 1;
            const l = try p.peekRaw() orelse break;
            if (l.indent <= parent or l.text[0] == '#') break;
            if (blanks == 0) try out.append(p.a, ' ') else try out.appendNTimes(p.a, '\n', blanks);
            part = l.text;
        }
        return resolve(p.a, out.items);
    }

    /// Like `peek`, but stops at comments.
    fn peekRaw(p: *Parser) Error!?Line {
        if (p.at >= p.lines.len) return null;
        const raw = p.lines[p.at];
        const text = std.mem.trimStart(u8, raw, " ");
        if (text.len == 0) return null;
        if (text[0] == '\t') return error.Invalid;
        return .{ .indent = @intCast(raw.len - text.len), .text = std.mem.trimEnd(u8, text, " \t") };
    }

    fn block(p: *Parser, header_: []const u8, parent: isize) Error![]const u8 {
        const header = uncomment(header_);
        const folded = header[0] == '>';
        var keep = false;
        var strip = false;
        var given: ?usize = null;
        for (header[1..]) |ch| switch (ch) {
            '+' => keep = true,
            '-' => strip = true,
            '1'...'9' => given = ch - '0',
            else => return error.Invalid,
        };
        p.at += 1;
        var indent: usize = if (given) |n| @as(usize, @intCast(@max(parent, 0))) + n else 0;
        var out: std.ArrayList(u8) = .empty;
        var blanks: usize = 0;
        // Lines that are indented further are not folded.
        var last_deeper = false;
        var first = true;
        while (p.at < p.lines.len) : (p.at += 1) {
            const raw = p.lines[p.at];
            const text = std.mem.trimStart(u8, raw, " ");
            const have = raw.len - text.len;
            if (text.len == 0 and (indent == 0 or have <= indent)) {
                blanks += 1;
                continue;
            }
            if (indent == 0) {
                if (@as(isize, @intCast(have)) <= parent) break;
                indent = have;
            }
            if (have < indent) break;
            const line = raw[indent..];
            const deeper = line.len > 0 and (line[0] == ' ' or line[0] == '\t');
            if (first) {
                try out.appendNTimes(p.a, '\n', blanks);
            } else if (folded and !deeper and !last_deeper) {
                if (blanks == 0) try out.append(p.a, ' ') else try out.appendNTimes(p.a, '\n', blanks);
            } else try out.appendNTimes(p.a, '\n', blanks + 1);
            try out.appendSlice(p.a, line);
            blanks = 0;
            first = false;
            last_deeper = deeper;
        }
        if (!first and !strip) try out.append(p.a, '\n');
        if (keep) try out.appendNTimes(p.a, '\n', blanks);
        return out.items;
    }
};

fn isItem(text: []const u8) bool {
    return text[0] == '-' and (text.len == 1 or text[1] == ' ');
}

/// Characters that mean something else at the start of a plain scalar.
fn isIndicator(text: []const u8) bool {
    return switch (text[0]) {
        '&', '*', '!', '%', '@', '`', '|', '>', '\'', '"', '[', ']', '{', '}', '#', ',' => true,
        '?', '-', ':' => text.len == 1 or text[1] == ' ',
        else => false,
    };
}

/// Where the colon of `key: value` is. A quoted key may contain others.
fn keyEnd(text: []const u8) Error!?usize {
    var i: usize = 0;
    if (text.len > 0 and (text[0] == '"' or text[0] == '\'')) {
        const q = text[0];
        i = 1;
        while (i < text.len and text[i] != q) : (i += 1) if (q == '"' and text[i] == '\\') {
            i += 1;
        };
        i += 1;
        while (i < text.len and text[i] == ' ') i += 1;
        return if (i < text.len and text[i] == ':' and (i + 1 == text.len or text[i + 1] == ' ')) i else null;
    }
    if (text.len > 0 and (text[0] == '[' or text[0] == '{')) return null;
    while (i < text.len) : (i += 1) switch (text[i]) {
        ':' => if (i + 1 == text.len or text[i + 1] == ' ' or text[i + 1] == '\t') return i,
        '#' => if (i > 0 and text[i - 1] == ' ') return null,
        else => {},
    };
    return null;
}

fn uncomment(text: []const u8) []const u8 {
    var from: usize = 1;
    while (std.mem.findScalarPos(u8, text, from, '#')) |i| : (from = i + 1)
        if (text[i - 1] == ' ' or text[i - 1] == '\t') return std.mem.trimEnd(u8, text[0..i], " \t");
    return text;
}

/// What a plain scalar stands for.
fn resolve(a: Allocator, s: []const u8) Error!Value {
    const Word = struct { []const u8, Value };
    for ([_]Word{ .{ "~", .null }, .{ "null", .null }, .{ "true", .{ .bool = true } }, .{ "false", .{ .bool = false } } }) |w| {
        if (std.mem.eql(u8, s, w[0])) return w[1];
        // Only all lower, all upper and capitalized count.
        if (std.ascii.eqlIgnoreCase(s, w[0]) and std.ascii.isUpper(s[0])) {
            const rest = s[1..];
            const same = std.mem.eql(u8, rest, w[0][1..]);
            const upper = for (rest) |ch| {
                if (!std.ascii.isUpper(ch)) break false;
            } else true;
            if (same or upper) return w[1];
        }
    }
    if (s.len == 0) return .null;
    const digits = std.mem.trimStart(u8, s, "+-");
    if (digits.len == 0 or s.len - digits.len > 1 or !(std.ascii.isDigit(digits[0]) or digits[0] == '.')) return .{ .string = s };
    if (std.fmt.parseInt(i64, s, if (std.mem.startsWith(u8, digits, "0x") or std.mem.startsWith(u8, digits, "0o")) 0 else 10)) |n| {
        if (std.mem.findScalar(u8, s, '_') == null) return .{ .integer = n };
    } else |_| {}
    for (digits) |ch| if (!std.ascii.isDigit(ch) and std.mem.findScalar(u8, ".eE+-", ch) == null) return .{ .string = s };
    if (std.fmt.parseFloat(f64, s)) |f| {
        if (std.math.isFinite(f)) return .{ .float = f };
    } else |_| {}
    return .{ .string = try a.dupe(u8, s) };
}

/// Reads quoted scalars and flow collections.
const Cursor = struct {
    a: Allocator,
    s: []const u8,
    at: usize = 0,

    const E = Error || error{Incomplete};

    fn skip(c: *Cursor) void {
        while (c.at < c.s.len and std.mem.findScalar(u8, " \t\n", c.s[c.at]) != null) c.at += 1;
    }

    fn next(c: *Cursor) E!u8 {
        c.skip();
        return if (c.at < c.s.len) c.s[c.at] else error.Incomplete;
    }

    fn value(c: *Cursor, depth: usize) E!Value {
        if (depth > max_depth) return error.Invalid;
        switch (try c.next()) {
            '"', '\'' => return .{ .string = try c.quoted() },
            '[' => {
                c.at += 1;
                var out = json.emptyArray(c.a);
                while (true) {
                    if (try c.next() == ']') break;
                    try json.push(&out, try c.value(depth + 1));
                    switch (try c.next()) {
                        ',' => c.at += 1,
                        ']' => break,
                        else => return error.Invalid,
                    }
                }
                c.at += 1;
                return out;
            },
            '{' => {
                c.at += 1;
                var out = json.emptyObject();
                while (true) {
                    if (try c.next() == '}') break;
                    const key = switch (c.s[c.at]) {
                        '"', '\'' => try c.quoted(),
                        else => try c.plain(),
                    };
                    var v: Value = .null;
                    if (try c.next() == ':') {
                        c.at += 1;
                        const ch = try c.next();
                        if (ch != ',' and ch != '}') v = try c.value(depth + 1);
                    }
                    if (key.len == 0 or out.object.contains(key)) return error.Invalid;
                    try json.put(c.a, &out, key, v);
                    switch (try c.next()) {
                        ',' => c.at += 1,
                        '}' => break,
                        else => return error.Invalid,
                    }
                }
                c.at += 1;
                return out;
            },
            else => return resolve(c.a, try c.plain()),
        }
    }

    fn plain(c: *Cursor) E![]const u8 {
        const start = c.at;
        if (isIndicator(c.s[start..])) return error.Invalid;
        while (c.at < c.s.len) : (c.at += 1) switch (c.s[c.at]) {
            ',', '[', ']', '{', '}' => break,
            ':' => if (c.at + 1 < c.s.len and std.mem.findScalar(u8, " \t\n,]}", c.s[c.at + 1]) != null) break,
            '#' => if (c.s[c.at - 1] == ' ') return error.Invalid, // comments inside are too rare to matter
            else => {},
        };
        if (c.at == c.s.len) return error.Incomplete;
        return util.trimSpace(c.s[start..c.at]);
    }

    fn quoted(c: *Cursor) E![]const u8 {
        const q = c.s[c.at];
        c.at += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (c.at >= c.s.len) return error.Incomplete;
            const ch = c.s[c.at];
            c.at += 1;
            if (ch == q) {
                if (q == '"' or c.at >= c.s.len or c.s[c.at] != '\'') return out.items;
                c.at += 1;
                try out.append(c.a, '\'');
            } else if (q == '"' and ch == '\\') {
                if (c.at >= c.s.len) return error.Incomplete;
                try c.escape(&out);
            } else try out.append(c.a, ch);
        }
    }

    fn escape(c: *Cursor, out: *std.ArrayList(u8)) E!void {
        const ch = c.s[c.at];
        c.at += 1;
        const single: ?u8 = switch (ch) {
            '0' => 0,
            'a' => 7,
            'b' => 8,
            't', '\t' => '\t',
            'n' => '\n',
            'v' => 11,
            'f' => 12,
            'r' => '\r',
            'e' => 27,
            ' ', '"', '/', '\\' => ch,
            else => null,
        };
        if (single) |x| return out.append(c.a, x);
        const n: usize = switch (ch) {
            'x' => 2,
            'u' => 4,
            'U' => 8,
            else => return error.Invalid,
        };
        if (c.at + n > c.s.len) return error.Incomplete;
        const cp = std.fmt.parseInt(u21, c.s[c.at..][0..n], 16) catch return error.Invalid;
        c.at += n;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return error.Invalid;
        try out.appendSlice(c.a, buf[0..len]);
    }
};

// ---- broken files -----------------------------------------------------------

/// Quotes values that YAML would misread, such as those with `: ` in them.
/// Unlike QC it leaves the others alone: as text, `true # why` would not be
/// true any more, and a list of hooks no list.
pub fn repair(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // A block scalar becomes one quoted line.
    var key: ?[]const u8 = null;
    var key_indent: usize = 0;
    var content: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, try util.replaceAll(a, raw, "\t", "  "), " \r");
        const trimmed = std.mem.trimStart(u8, line, " ");
        const indent = line.len - trimmed.len;
        if (trimmed.len == 0) {
            if (key != null) try content.append(a, ' ') else try out.append(a, '\n');
            continue;
        }
        if (key != null and trimmed[0] != '#' and indent > key_indent) {
            if (content.items.len > 0) try content.append(a, ' ');
            try content.appendSlice(a, trimmed);
            continue;
        }
        if (key) |k| {
            try flush(a, &out, k, content.items);
            key = null;
            content.clearRetainingCapacity();
        }
        const at = if (trimmed[0] == '#') null else separator(trimmed);
        if (at) |i| {
            const v = util.trimSpace(trimmed[i + 1 ..]);
            if (isBlockHeader(v)) {
                key = line[0 .. indent + i];
                key_indent = indent;
                continue;
            }
            if (needsQuotes(v) and (isProse(trimmed[0..i]) or !try readable(a, v))) {
                try out.print(a, "{s}: ", .{line[0 .. indent + i]});
                try quote(a, &out, v);
                try out.append(a, '\n');
                continue;
            }
        }
        try out.print(a, "{s}\n", .{line});
    }
    if (key) |k| try flush(a, &out, k, content.items);
    return out.items;
}

/// Fields that people read. A `#` or a bracket is part of the text there.
fn isProse(key: []const u8) bool {
    for ([_][]const u8{ "name", "description", "when-to-use", "when_to_use", "whenToUse", "argument-hint", "argument_hint", "argumentHint" }) |s| if (std.mem.eql(u8, s, key)) return true;
    return false;
}

fn readable(a: Allocator, value: []const u8) Allocator.Error!bool {
    _ = parse(a, try std.fmt.allocPrint(a, "x: {s}", .{value})) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return false,
    };
    return true;
}

fn flush(a: Allocator, out: *std.ArrayList(u8), key: []const u8, content: []const u8) Allocator.Error!void {
    try out.print(a, "{s}: ", .{key});
    try quote(a, out, util.trimSpace(content));
    try out.append(a, '\n');
}

fn quote(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(a, '"');
    for (s) |ch| {
        if (ch == '"' or ch == '\\') try out.append(a, '\\');
        try out.append(a, ch);
    }
    try out.append(a, '"');
}

fn separator(text: []const u8) ?usize {
    var q: u8 = 0;
    for (text, 0..) |ch, i| {
        if ((ch == '\'' or ch == '"') and (q == 0 or q == ch)) q = if (q == 0) ch else 0;
        if (ch == ':' and q == 0 and (i + 1 == text.len or text[i + 1] == ' ')) return i;
    }
    return null;
}

fn isBlockHeader(v: []const u8) bool {
    for ([_][]const u8{ "|", ">", "|+", ">+", "|-", ">-", "|2", ">2" }) |s| if (std.mem.eql(u8, s, v)) return true;
    return false;
}

fn needsQuotes(v: []const u8) bool {
    if (v.len == 0) return false;
    if (v.len >= 2 and (v[0] == '"' or v[0] == '\'') and v[v.len - 1] == v[0]) return false;
    if (std.mem.findScalar(u8, v, '#') != null or std.mem.find(u8, v, ": ") != null or v[v.len - 1] == ':') return true;
    return std.mem.findScalar(u8, "&*!?[{|>%@`'\"", v[0]) != null;
}

pub const Simple = struct { name: ?[]const u8 = null, description: ?[]const u8 = null };

/// The last resort: only these two, however the rest looks.
pub fn simple(a: Allocator, text: []const u8) Allocator.Error!Simple {
    var out: Simple = .{};
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = util.trimSpace(raw);
        if (std.mem.startsWith(u8, line, "name:")) out.name = util.trimSpace(line[5..]);
        if (!std.mem.startsWith(u8, line, "description:")) continue;
        var all: std.ArrayList(u8) = .empty;
        try all.appendSlice(a, util.trimSpace(line["description:".len..]));
        while (it.peek()) |next| {
            const more = util.trimSpace(next);
            if (more.len == 0 or (next[0] != ' ' and next[0] != '\t')) break;
            if (all.items.len > 0) try all.append(a, ' ');
            try all.appendSlice(a, more);
            _ = it.next();
        }
        out.description = all.items;
    }
    return out;
}

/// Whether one of `keys` stands at the start of a line.
pub fn mentions(text: []const u8, keys: []const []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t\"'-");
        for (keys) |k| if (std.mem.startsWith(u8, line, k)) {
            const rest = std.mem.trimStart(u8, line[k.len..], " \t\"'");
            if (rest.len > 0 and rest[0] == ':') return true;
        };
    }
    return false;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn expectParsed(text: []const u8, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = parse(a, text) catch |e| {
        if (e == error.Invalid and std.mem.eql(u8, want, "invalid")) return;
        return e;
    };
    try testing.expectEqualStrings(want, try json.stringifyOpts(a, v, .{ .sort_keys = false }));
}

test "skills frontmatter: split" {
    const p = split("---\r\na: 1\r\n---\r\n\r\nbody\n");
    try testing.expectEqualStrings("a: 1", p.front.?);
    try testing.expectEqualStrings("body", p.body);
    try testing.expectEqualStrings("", split("---\n---").front.?);
    for ([_][]const u8{ "no\n---\na: 1\n---\n", "---\na: 1\n", "----\na\n---\n", "" }) |s| try testing.expect(split(s).front == null);
}

test "skills frontmatter: collections and scalars" {
    try expectParsed(
        \\# comment
        \\description:
        \\  Two lines
        \\  of text.
        \\
        \\argument-hint: "[version]" # why
        \\arguments:
        \\  - name: version
        \\    required: true
        \\  - name: 'it''s'
        \\allowed-tools: [Read, "Bash(git *)", {a: 1, b}]
        \\list:
        \\- a
        \\-
        \\  - b
        \\- - c
        \\  - d
        \\n: [1, -2.5, 0x10, ~, True, yes, 1.2.3]
        \\url: http://x/y#z
        \\empty:
    ,
        \\{"description":"Two lines of text.","argument-hint":"[version]","arguments":[{"name":"version","required":true},{"name":"it's"}],"allowed-tools":["Read","Bash(git *)",{"a":1,"b":null}],"list":["a",["b"],["c","d"]],"n":[1,-2.5,16,null,true,"yes","1.2.3"],"url":"http://x/y#z","empty":null}
    );
    try expectParsed("a: >-\n  one\n  two\n\n  three\nb: |\n  x\n    y\n\nc: |+\n  z\n\n", "{\"a\":\"one two\\nthree\",\"b\":\"x\\n  y\\n\",\"c\":\"z\\n\\n\\n\"}");
    try expectParsed("a: \"x\\n\\u00e9\n  y\"\nb: 1", "{\"a\":\"x\\né y\",\"b\":1}");
    for ([_][]const u8{ "a: b: c", "- a", "x", "a: &x 1", "a: *x", "a: !t 1", "a: 1\n  b: 2", "a: 1\na: 2", "a: [1", "a: \"x\" y", "\ta: 1", "a: - b", "a:\n  - b\n c", "a: @x" }) |s| try expectParsed(s, "invalid");
}

test "skills frontmatter: repair and the last resort" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixed = try parse(a, try repair(a, "description: use it: always\nhint: [x\nlong: |\n  a: b\n  c\nok: 'x'"));
    try testing.expectEqualStrings("{\"description\":\"use it: always\",\"hint\":\"[x\",\"long\":\"a: b c\",\"ok\":\"x\"}", try json.stringifyOpts(a, fixed, .{ .sort_keys = false }));
    const s = try simple(a, "name: n\ndescription: a: b\n  more\n[[[");
    try testing.expectEqualStrings("a: b more", s.description.?);
    try testing.expectEqualStrings("n", s.name.?);
    try testing.expect(mentions("x: 1\n  \"hooks\" : y", &.{"hooks"}));
    try testing.expect(!mentions("x: hooks: 1\nhooksy: 2", &.{"hooks"}));
}

test "fuzz skills frontmatter" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const text = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const p = split(text);
            _ = parse(a, p.front orelse text) catch |e| if (e == error.OutOfMemory) return e;
            _ = parse(a, try repair(a, text)) catch |e| if (e == error.OutOfMemory) return e;
            _ = try simple(a, text);
        }
    }.run, .{ .corpus = &.{ "---\na: [1, {b: \"c\"}]\nl:\n  - x: |\n      y\n---\nz", "a: >-\n  b\n\n c: 'd'" } });
}
