// Copied from oi dafb92a, MIT (see THIRD_PARTY_NOTICES.md).
//! Linear-time regular expressions for the native `grep` tool.
//!
//! A pattern is parsed into a small AST, compiled to a Thompson NFA and run
//! by a Pike VM, so a search costs O(program size × haystack length) and
//! never backtracks. Semantics follow RE2 and Rust's `regex` crate:
//! leftmost-first alternation (Perl priority), greedy and lazy quantifiers,
//! and `$` without multi-line mode matching only at the end of the haystack.
//!
//! Matching works on UTF-8 code points: `.` and classes consume one whole
//! scalar value. A byte that does not start a valid UTF-8 sequence is a
//! single unit that only `.` and negated classes match. `\d`, `\w`, `\s` and
//! `\b` follow Unicode, the POSIX classes are ASCII-only; case-insensitive matching
//! folds ASCII, Latin-1, Latin Extended-A, Greek and Cyrillic letters. Classes
//! nest and combine with `&&`, `--` and `~~`; if that leaves one unclosed, as
//! in `[^[]`, each `[` in it is an ordinary member, as in other engines.
//!
//! A compiled `Regex` is immutable and can be shared between threads; each
//! thread searches through its own `Matcher`, which owns all scratch memory
//! so a search never allocates.

const std = @import("std");
const unicode_ranges = @import("unicode_ranges.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Fold case (ASCII plus common European letters); `(?i)` inline.
    case_insensitive: bool = false,
    /// `^` and `$` also match next to `\n`; `(?m)` inline.
    multiline: bool = false,
    /// `.` also matches `\n`; `(?s)` inline.
    dot_all: bool = false,
    /// With `multiline`: a line can also end in `\r\n` or `\r`. Without
    /// `dot_all`, `.` does not match `\r` either.
    crlf: bool = false,
    /// Reject patterns that require matching `\n` (and `\r` when `crlf` is
    /// also set), and strip them from character classes and `.` (matching
    /// ripgrep's single-line mode).
    forbid_newline: bool = false,
};

pub const CompileError = error{ OutOfMemory, InvalidPattern };

/// Byte offsets of a match: `haystack[start..end]`.
pub const Match = struct { start: usize, end: usize };

/// Why a pattern was rejected.
pub const Diagnostic = struct {
    /// Static description of the problem.
    msg: []const u8 = "",
    /// Byte offset in the pattern where the problem was found.
    pos: usize = 0,
    /// The pattern requires matching `\n` while `forbid_newline` is set.
    newline_not_allowed: bool = false,
    /// The pattern requires matching `\r` while `forbid_newline` and `crlf` are set.
    cr_not_allowed: bool = false,
};

/// Program size cap; counted repetition is expanded, so this bounds both
/// memory and per-byte matching cost.
const max_insts = 100_000;
/// Group nesting cap, which bounds parser and compiler recursion.
const max_depth = 200;
/// Largest number accepted in `{n,m}`.
const max_count = 100_000;

/// Haystack units are Unicode scalar values, plus `raw_base + b` for a byte
/// `b` that is not part of a valid UTF-8 sequence.
const raw_base: u32 = 0x110000;
const max_unit: u32 = raw_base + 0xFF;

/// Inclusive range of units.
const Range = struct { lo: u32, hi: u32 };

fn r(lo: u32, hi: u32) Range {
    return .{ .lo = lo, .hi = hi };
}

/// A character class: sorted, disjoint ranges plus an ASCII bitmap.
const Class = struct { ascii: u128, off: u32, len: u32 };

const Assert = enum { text_start, text_end, line_start, line_end, crlf_start, crlf_end, word, not_word, word_start, word_end, word_start_half, word_end_half };

const Inst = union(enum) {
    /// Consume exactly this unit.
    char: u32,
    /// Consume a unit in `Regex.classes[k]`.
    class: u32,
    /// Consume any unit.
    any,
    /// Consume any unit except `\n`.
    any_nonl,
    /// Fork: `x` has priority over `y`.
    split: struct { x: u32, y: u32 },
    jmp: u32,
    assert: Assert,
    match,
};

pub const Regex = struct {
    prog: []const Inst,
    classes: []const Class,
    ranges: []const Range,
    /// Literal every match starts with (after leading assertions), or empty.
    prefix: []const u8,
    /// `prefix` compares ASCII case-insensitively.
    prefix_ci: bool,
    /// The whole pattern is `prefix`.
    pure_literal: bool,
    /// Every match starts at offset 0 (`\A`, or `^` without multi-line).
    anchored: bool,
    /// When set, a match can only start at a byte in `first`.
    has_first: bool,
    first: [4]u64,
    /// When 1..=3 bytes are set in `first`, stored here for SIMD scanning.
    first_small: [3]u8 = .{ 0, 0, 0 },
    first_small_len: u8 = 0,
    /// Whether ripgrep's `-U` mode runs the multiline searcher for this pattern
    /// (pattern can match `\n` or contains line/text anchors `^`, `$`, `\A`, `\z`).
    needs_multiline: bool = false,

    /// Parses and compiles `pattern`.
    pub fn compile(gpa: Allocator, pattern: []const u8, opts: Options) CompileError!Regex {
        var diag: Diagnostic = .{};
        return compileDiag(gpa, pattern, opts, &diag);
    }

    /// Like `compile`, but describes an `InvalidPattern` error in `diag`.
    pub fn compileDiag(gpa: Allocator, pattern: []const u8, opts: Options, diag: *Diagnostic) CompileError!Regex {
        diag.* = .{};
        var p: Parser = .{
            .gpa = gpa,
            .src = pattern,
            .diag = diag,
            .flags = .{ .i = opts.case_insensitive, .m = opts.multiline, .s = opts.dot_all, .crlf = opts.crlf },
        };
        defer p.deinit();
        const root = try p.parseAlt();
        if (p.pos < pattern.len) return p.fail("unmatched ')'", p.pos);
        if (opts.forbid_newline) try p.stripNewline(root, opts.crlf);

        var c: Compiler = .{ .gpa = gpa, .nodes = p.nodes.items, .kids = p.kids.items, .diag = diag };
        defer c.prog.deinit(gpa);
        try c.node(root);
        _ = try c.emit(.match);

        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(gpa);
        const lit = try literalPrefix(gpa, p.nodes.items, p.kids.items, root, &prefix);

        var re: Regex = .{
            .prog = &.{},
            .classes = &.{},
            .ranges = &.{},
            .prefix = &.{},
            .prefix_ci = lit.ci,
            .pure_literal = lit.pure,
            .anchored = isAnchored(p.nodes.items, p.kids.items, root),
            .has_first = false,
            .first = @splat(0),
            .needs_multiline = needsMultiline(p.nodes.items, p.kids.items, p.classes.items, root),
        };
        if (!lit.pure and prefix.items.len == 0) {
            re.has_first = try firstBytes(gpa, c.prog.items, p.classes.items, p.ranges.items, &re.first);
            if (re.has_first) {
                var cnt: u32 = 0;
                for (re.first) |w| cnt += @popCount(w);
                if (cnt >= 1 and cnt <= 3) {
                    var idx: u8 = 0;
                    for (re.first, 0..) |w_in, wi| {
                        var w = w_in;
                        while (w != 0) {
                            const bit: u6 = @intCast(@ctz(w));
                            re.first_small[idx] = @intCast(wi * 64 + bit);
                            idx += 1;
                            w &= w - 1;
                        }
                    }
                    re.first_small_len = idx;
                }
            }
        }

        re.prog = try c.prog.toOwnedSlice(gpa);
        errdefer gpa.free(re.prog);
        re.classes = try p.classes.toOwnedSlice(gpa);
        errdefer gpa.free(re.classes);
        re.ranges = try p.ranges.toOwnedSlice(gpa);
        errdefer gpa.free(re.ranges);
        re.prefix = try prefix.toOwnedSlice(gpa);
        return re;
    }

    pub fn deinit(re: *Regex, gpa: Allocator) void {
        gpa.free(re.prog);
        gpa.free(re.classes);
        gpa.free(re.ranges);
        gpa.free(re.prefix);
        re.* = undefined;
    }

    /// Per-thread matching state with reusable buffers. The matcher keeps a
    /// shallow copy of `re`, so `re` must stay alive (not deinit'ed) while
    /// the matcher is used, but may be moved.
    pub fn matcher(re: *const Regex, a: Allocator) error{OutOfMemory}!Matcher {
        const n = re.prog.len;
        const words = try a.alloc(u32, 7 * n + 1);
        errdefer a.free(words);
        const starts = try a.alloc(usize, 2 * n);
        @memset(words, 0);
        var m: Matcher = .{ .re = re.*, .gpa = a, .words = words, .starts = starts, .stack = words[6 * n ..], .lists = undefined };
        for (&m.lists, 0..) |*l, i| {
            const w = words[i * 3 * n ..][0 .. 3 * n];
            l.* = .{ .pcs = w[0..n], .sparse = w[n .. 2 * n], .dense = w[2 * n ..], .starts = starts[i * n ..][0..n] };
        }
        return m;
    }

    /// The pattern is a plain literal (after parsing escapes and groups), so
    /// callers may use a fast substring search. When `literalIgnoresCase()`
    /// is true the bytes must be compared ASCII case-insensitively
    /// (`std.ascii.findIgnoreCase`).
    pub fn literal(re: *const Regex) ?[]const u8 {
        return if (re.pure_literal) re.prefix else null;
    }

    /// Whether the bytes from `literal()` compare ASCII case-insensitively.
    pub fn literalIgnoresCase(re: *const Regex) bool {
        return re.pure_literal and re.prefix_ci;
    }

    fn findPrefix(re: *const Regex, hay: []const u8, from: usize) ?usize {
        if (re.prefix_ci) return std.ascii.findIgnoreCasePos(hay, from, re.prefix);
        return std.mem.findPos(u8, hay, from, re.prefix);
    }

    fn isFirst(re: *const Regex, b: u8) bool {
        return re.first[b >> 6] & (@as(u64, 1) << @intCast(b & 63)) != 0;
    }

    fn classHas(re: *const Regex, k: u32, u: u32) bool {
        const c = re.classes[k];
        if (u < 128) return (c.ascii >> @intCast(u)) & 1 != 0;
        const rs = re.ranges[c.off..][0..c.len];
        var lo: usize = 0;
        var hi = rs.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (u < rs[mid].lo) {
                hi = mid;
            } else if (u > rs[mid].hi) {
                lo = mid + 1;
            } else return true;
        }
        return false;
    }
};

pub const Matcher = struct {
    re: Regex,
    gpa: Allocator,
    words: []u32,
    starts: []usize,
    stack: []u32,
    lists: [2]Threads,

    /// Ordered thread list for one haystack position, plus the set of
    /// program counters already visited while building it.
    const Threads = struct {
        pcs: []u32,
        starts: []usize,
        sparse: []u32,
        dense: []u32,
        len: u32 = 0,
        visited: u32 = 0,

        fn clear(t: *Threads) void {
            t.len = 0;
            t.visited = 0;
        }

        /// Marks `pc` visited; false if it already was.
        fn visit(t: *Threads, pc: u32) bool {
            const i = t.sparse[pc];
            if (i < t.visited and t.dense[i] == pc) return false;
            t.sparse[pc] = t.visited;
            t.dense[t.visited] = pc;
            t.visited += 1;
            return true;
        }
    };

    pub fn deinit(m: *Matcher) void {
        m.gpa.free(m.words);
        m.gpa.free(m.starts);
        m.* = undefined;
    }

    /// Leftmost-first match starting at or after `start`. Assertions see the
    /// whole haystack, so `^` and `\b` at `start` look at `haystack[start-1]`.
    pub fn find(m: *Matcher, haystack: []const u8, start: usize) ?Match {
        return m.run(haystack, start, false, true);
    }

    /// Whether the pattern matches anywhere; stops at the first match found.
    pub fn isMatch(m: *Matcher, haystack: []const u8) bool {
        return m.run(haystack, 0, true, true) != null;
    }

    /// Iterates over successive non-overlapping matches. An empty match is
    /// skipped when it ends where the previous match ended, and the search
    /// then advances by one code point (the rule Rust's `find_iter` uses).
    pub fn iterator(m: *Matcher, haystack: []const u8) Iterator {
        return .{ .m = m, .hay = haystack };
    }

    pub const Iterator = struct {
        m: *Matcher,
        hay: []const u8,
        pos: usize = 0,
        last_end: ?usize = null,

        pub fn next(it: *Iterator) ?Match {
            while (it.pos <= it.hay.len) {
                const mt = it.m.find(it.hay, it.pos) orelse break;
                if (mt.start == mt.end and it.last_end == mt.end) {
                    it.pos = after(it.hay, mt.end);
                    continue;
                }
                it.pos = mt.end;
                it.last_end = mt.end;
                return mt;
            }
            it.pos = it.hay.len + 1;
            return null;
        }
    };

    fn run(m: *Matcher, hay: []const u8, start: usize, earliest: bool, accel: bool) ?Match {
        const re = &m.re;
        if (start > hay.len) return null;
        if (accel and re.pure_literal) {
            if (re.prefix.len == 0) return .{ .start = start, .end = start };
            const at = re.findPrefix(hay, start) orelse return null;
            return .{ .start = at, .end = at + re.prefix.len };
        }

        var cur = &m.lists[0];
        var nxt = &m.lists[1];
        cur.clear();
        var matched: ?Match = null;
        var pos = start;
        while (true) {
            if (matched == null and !(re.anchored and pos != 0)) {
                if (cur.len == 0) {
                    // Nothing alive: jump to the next position a match can start.
                    if (accel and re.prefix.len != 0) {
                        pos = re.findPrefix(hay, pos) orelse break;
                    } else if (accel and re.has_first) {
                        if (re.first_small_len == 1) {
                            pos = std.mem.findScalarPos(u8, hay, pos, re.first_small[0]) orelse break;
                        } else if (re.first_small_len > 1) {
                            pos = std.mem.findAnyPos(u8, hay, pos, re.first_small[0..re.first_small_len]) orelse break;
                        } else {
                            while (pos < hay.len and !re.isFirst(hay[pos])) pos += 1;
                            if (pos == hay.len) break;
                        }
                    }
                    // Drop closure state left from an earlier position.
                    cur.clear();
                }
                m.addThread(cur, 0, pos, hay, pos);
            }
            if (cur.len == 0) {
                // The seed died on an assertion: try the next unit.
                if (matched != null or re.anchored or pos >= hay.len) break;
                pos += decode(hay, pos).len;
                continue;
            }

            const u: Unit = if (pos < hay.len) decode(hay, pos) else .{ .cp = 0, .len = 0 };
            const next_pos = pos + u.len;
            nxt.clear();
            for (cur.pcs[0..cur.len], cur.starts[0..cur.len]) |pc, s| {
                const ok = switch (re.prog[pc]) {
                    .match => {
                        matched = .{ .start = s, .end = pos };
                        if (earliest) return matched;
                        // Lower-priority threads lose to this match.
                        break;
                    },
                    .char => |c| u.len != 0 and u.cp == c,
                    .class => |k| u.len != 0 and re.classHas(k, u.cp),
                    .any => u.len != 0,
                    .any_nonl => u.len != 0 and u.cp != '\n',
                    .split, .jmp, .assert => unreachable,
                };
                if (ok) m.addThread(nxt, pc + 1, s, hay, next_pos);
            }
            if (pos >= hay.len) break;
            std.mem.swap(*Threads, &cur, &nxt);
            pos = next_pos;
        }
        return matched;
    }

    /// Adds the epsilon closure of `pc0` to `t` in priority order;
    /// assertions are evaluated at `pos`.
    fn addThread(m: *Matcher, t: *Threads, pc0: u32, start: usize, hay: []const u8, pos: usize) void {
        const prog = m.re.prog;
        var sp: usize = 1;
        m.stack[0] = pc0;
        while (sp > 0) {
            sp -= 1;
            var pc = m.stack[sp];
            while (t.visit(pc)) {
                switch (prog[pc]) {
                    .jmp => |to| pc = to,
                    .split => |s| {
                        m.stack[sp] = s.y;
                        sp += 1;
                        pc = s.x;
                    },
                    .assert => |a| {
                        if (!check(a, hay, pos)) break;
                        pc += 1;
                    },
                    else => {
                        t.pcs[t.len] = pc;
                        t.starts[t.len] = start;
                        t.len += 1;
                        break;
                    },
                }
            }
        }
    }
};

/// Where to search again after an empty match at `pos`: behind the next
/// character, never inside it.
pub fn after(hay: []const u8, pos: usize) usize {
    return pos + if (pos < hay.len) decode(hay, pos).len else 1;
}

/// Whether the character that starts at `pos` belongs to `\w`.
fn wordAt(hay: []const u8, pos: usize) bool {
    if (hay[pos] < 0x80) return std.ascii.isAlphanumeric(hay[pos]) or hay[pos] == '_';
    const cp = decode(hay, pos).cp;
    var lo: usize = 0;
    var hi: usize = word_unicode.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp > word_unicode[mid].hi) lo = mid + 1 else hi = mid;
    }
    return lo < word_unicode.len and cp >= word_unicode[lo].lo;
}

fn wordBefore(hay: []const u8, pos: usize) bool {
    var start = pos - 1;
    while (start > 0 and pos - start < 4 and isCont(hay[start])) start -= 1;
    // A stray continuation byte is not part of a character.
    if (hay[start] >= 0x80 and start + decode(hay, start).len != pos) return false;
    return wordAt(hay, start);
}

fn check(a: Assert, hay: []const u8, pos: usize) bool {
    return switch (a) {
        .text_start => pos == 0,
        .text_end => pos == hay.len,
        .line_start => pos == 0 or hay[pos - 1] == '\n',
        .line_end => pos == hay.len or hay[pos] == '\n',
        // Never between `\r` and `\n`.
        .crlf_start => pos == 0 or hay[pos - 1] == '\n' or (hay[pos - 1] == '\r' and (pos == hay.len or hay[pos] != '\n')),
        .crlf_end => pos == hay.len or hay[pos] == '\r' or (hay[pos] == '\n' and (pos == 0 or hay[pos - 1] != '\r')),
        .word, .not_word, .word_start, .word_end, .word_start_half, .word_end_half => {
            const left = pos > 0 and wordBefore(hay, pos);
            const right = pos < hay.len and wordAt(hay, pos);
            return switch (a) {
                .word => left != right,
                .not_word => left == right,
                .word_start => !left and right,
                .word_end => left and !right,
                .word_start_half => !left,
                .word_end_half => !right,
                else => unreachable,
            };
        },
    };
}

// ── UTF-8 and case folding ──────────────────────────────────────────────

const Unit = struct { cp: u32, len: u32 };

fn isCont(b: u8) bool {
    return b & 0xC0 == 0x80;
}

/// Decodes the unit at `s[i]`: a scalar value, or `raw_base + byte` when
/// `s[i]` does not start a valid, shortest-form UTF-8 sequence.
fn decode(s: []const u8, i: usize) Unit {
    const b0 = s[i];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const raw: Unit = .{ .cp = raw_base + b0, .len = 1 };
    const rest = s.len - i;
    if (b0 < 0xC2) return raw;
    if (b0 < 0xE0) {
        if (rest < 2 or !isCont(s[i + 1])) return raw;
        return .{ .cp = (@as(u32, b0 & 0x1F) << 6) | (s[i + 1] & 0x3F), .len = 2 };
    }
    if (b0 < 0xF0) {
        if (rest < 3 or !isCont(s[i + 1]) or !isCont(s[i + 2])) return raw;
        const cp = (@as(u32, b0 & 0x0F) << 12) | (@as(u32, s[i + 1] & 0x3F) << 6) | (s[i + 2] & 0x3F);
        if (cp < 0x800 or (cp >= 0xD800 and cp <= 0xDFFF)) return raw;
        return .{ .cp = cp, .len = 3 };
    }
    if (b0 < 0xF5) {
        if (rest < 4 or !isCont(s[i + 1]) or !isCont(s[i + 2]) or !isCont(s[i + 3])) return raw;
        const cp = (@as(u32, b0 & 0x07) << 18) | (@as(u32, s[i + 1] & 0x3F) << 12) |
            (@as(u32, s[i + 2] & 0x3F) << 6) | (s[i + 3] & 0x3F);
        if (cp < 0x10000 or cp > 0x10FFFF) return raw;
        return .{ .cp = cp, .len = 4 };
    }
    return raw;
}

fn appendUnit(gpa: Allocator, out: *std.ArrayList(u8), cp: u32) Allocator.Error!void {
    if (cp >= raw_base) return out.append(gpa, @intCast(cp - raw_base));
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(@intCast(cp), &buf) catch unreachable;
    try out.appendSlice(gpa, buf[0..n]);
}

/// Highest code point `otherCase` maps.
const fold_max: u32 = 0x45F;

/// Lowercase mapping for ASCII, Latin-1, Latin Extended-A, Greek, and Cyrillic,
/// covering the same scripts folded by `otherCase`.
pub fn toLower(cp: u21) u21 {
    return switch (cp) {
        'A'...'Z', 0xC0...0xD6, 0xD8...0xDE, 0x391...0x3A1, 0x3A3...0x3A9, 0x3AA, 0x3AB, 0x410...0x42F => cp + 32,
        0x400...0x40F => cp + 80,
        0x178 => 0xFF,
        0x100...0x12E, 0x132...0x136, 0x14A...0x176 => if (cp & 1 == 0) cp + 1 else cp,
        0x139...0x147, 0x179...0x17D => if (cp & 1 == 1) cp + 1 else cp,
        0x386 => 0x3AC,
        0x388...0x38A => cp + 37,
        0x38C => 0x3CC,
        0x38E, 0x38F => cp + 63,
        else => cp,
    };
}

/// The simple other-case partner of `cp`; see `appendFolds` for a third form.
fn otherCase(cp: u32) ?u32 {
    return switch (cp) {
        'A'...'Z', 0xC0...0xD6, 0xD8...0xDE, 0x391...0x3A1, 0x3A3...0x3A9, 0x410...0x42F => cp + 32,
        'a'...'z', 0xE0...0xF6, 0xF8...0xFE, 0x3B1...0x3C1, 0x3C3...0x3C9, 0x430...0x44F => cp - 32,
        0x400...0x40F => cp + 80,
        0x450...0x45F => cp - 80,
        0xFF => 0x178,
        0x178 => 0xFF,
        0x100...0x12F, 0x132...0x137, 0x14A...0x177 => cp ^ 1,
        0x139...0x148, 0x179...0x17E => if (cp & 1 == 1) cp + 1 else cp - 1,
        // Greek letters with accents, and final sigma.
        0x386 => 0x3AC,
        0x3AC => 0x386,
        0x388...0x38A => cp + 37,
        0x3AD...0x3AF => cp - 37,
        0x38C => 0x3CC,
        0x3CC => 0x38C,
        0x38E, 0x38F => cp + 63,
        0x3CD, 0x3CE => cp - 63,
        0x3AA, 0x3AB => cp + 32,
        0x3CA, 0x3CB => cp - 32,
        0x3C2 => 0x3A3,
        else => null,
    };
}

/// Appends the other forms of `cp` when case does not matter.
fn appendFolds(gpa: Allocator, out: *std.ArrayList(Range), cp: u32) Allocator.Error!void {
    const o = otherCase(cp) orelse return;
    try out.append(gpa, r(o, o));
    // Sigma is the one letter here with two lowercase forms.
    const third: u32 = switch (cp) {
        0x3A3, 0x3C3 => 0x3C2,
        0x3C2 => 0x3C3,
        else => return,
    };
    try out.append(gpa, r(third, third));
}

// ── Built-in classes ────────────────────────────────────────────────────

const digit_ranges = [_]Range{r('0', '9')};
const word_ranges = [_]Range{ r('0', '9'), r('A', 'Z'), r('_', '_'), r('a', 'z') };
const space_ranges = [_]Range{ r('\t', '\r'), r(' ', ' ') };

// `\d`, `\w` and `\s`; the POSIX classes above stay ASCII.
const digit_unicode = fromTable(&unicode_ranges.digit);
const word_unicode = fromTable(&unicode_ranges.word);
const space_unicode = fromTable(&unicode_ranges.space);

fn fromTable(comptime table: []const [2]u32) [table.len]Range {
    @setEvalBranchQuota(10_000);
    var out: [table.len]Range = undefined;
    for (&out, table) |*x, row| x.* = r(row[0], row[1]);
    return out;
}

const posix_classes = [_]struct { name: []const u8, ranges: []const Range }{
    .{ .name = "alnum", .ranges = &.{ r('0', '9'), r('A', 'Z'), r('a', 'z') } },
    .{ .name = "alpha", .ranges = &.{ r('A', 'Z'), r('a', 'z') } },
    .{ .name = "ascii", .ranges = &.{r(0, 0x7F)} },
    .{ .name = "blank", .ranges = &.{ r('\t', '\t'), r(' ', ' ') } },
    .{ .name = "cntrl", .ranges = &.{ r(0, 0x1F), r(0x7F, 0x7F) } },
    .{ .name = "digit", .ranges = &digit_ranges },
    .{ .name = "graph", .ranges = &.{r('!', '~')} },
    .{ .name = "lower", .ranges = &.{r('a', 'z')} },
    .{ .name = "print", .ranges = &.{r(' ', '~')} },
    .{ .name = "punct", .ranges = &.{ r('!', '/'), r(':', '@'), r('[', '`'), r('{', '~') } },
    .{ .name = "space", .ranges = &space_ranges },
    .{ .name = "upper", .ranges = &.{r('A', 'Z')} },
    .{ .name = "word", .ranges = &word_ranges },
    .{ .name = "xdigit", .ranges = &.{ r('0', '9'), r('A', 'F'), r('a', 'f') } },
};

/// Appends `rs` (sorted, disjoint), or its complement over all units.
fn appendSet(gpa: Allocator, out: *std.ArrayList(Range), rs: []const Range, negate: bool) Allocator.Error!void {
    if (!negate) return out.appendSlice(gpa, rs);
    var next: u32 = 0;
    for (rs) |x| {
        if (x.lo > next) try out.append(gpa, r(next, x.lo - 1));
        next = x.hi + 1;
    }
    if (next <= max_unit) try out.append(gpa, r(next, max_unit));
}

fn rangeLess(_: void, a: Range, b: Range) bool {
    return a.lo < b.lo;
}

/// Sorts and merges overlapping or adjacent ranges in place.
fn normalize(set: *std.ArrayList(Range)) void {
    const items = set.items;
    if (items.len == 0) return;
    std.mem.sort(Range, items, {}, rangeLess);
    var w: usize = 0;
    for (items[1..]) |x| {
        if (x.lo <= items[w].hi +| 1) {
            items[w].hi = @max(items[w].hi, x.hi);
        } else {
            w += 1;
            items[w] = x;
        }
    }
    set.shrinkRetainingCapacity(w + 1);
}

const SetOp = enum { intersection, difference, symmetric_difference };

/// `a op b` into the empty `out`; all three normalized.
fn combine(gpa: Allocator, out: *std.ArrayList(Range), a: []const Range, op: SetOp, b: []const Range) Allocator.Error!void {
    var not_b: std.ArrayList(Range) = .empty;
    defer not_b.deinit(gpa);
    if (op != .intersection) try appendSet(gpa, &not_b, b, true);
    try intersect(gpa, out, a, if (op == .intersection) b else not_b.items);
    if (op != .symmetric_difference) return;
    var not_a: std.ArrayList(Range) = .empty;
    defer not_a.deinit(gpa);
    try appendSet(gpa, &not_a, a, true);
    try intersect(gpa, out, b, not_a.items);
    normalize(out);
}

fn intersect(gpa: Allocator, out: *std.ArrayList(Range), a: []const Range, b: []const Range) Allocator.Error!void {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const lo = @max(a[i].lo, b[j].lo);
        const hi = @min(a[i].hi, b[j].hi);
        if (lo <= hi) try out.append(gpa, r(lo, hi));
        if (a[i].hi < b[j].hi) i += 1 else j += 1;
    }
}

// ── Parser ──────────────────────────────────────────────────────────────

const Span = struct { off: u32, len: u32 };

const Node = union(enum) {
    empty,
    /// `class` is the case-folded set when the literal matches several units.
    lit: struct { cp: u32, class: ?u32 },
    class: u32,
    /// Payload: also matches `\n`.
    dot: bool,
    assert: Assert,
    concat: Span,
    alt: Span,
    repeat: struct { sub: u32, min: u32, max: ?u32, greedy: bool },
};

const Flags = struct { i: bool, m: bool, s: bool, crlf: bool = false };

const Perl = enum { digit, not_digit, word, not_word, space, not_space };

const Escape = union(enum) { cp: u32, assert: Assert, perl: Perl };

const Parser = struct {
    gpa: Allocator,
    src: []const u8,
    pos: usize = 0,
    flags: Flags,
    depth: u32 = 0,
    diag: *Diagnostic,
    nodes: std.ArrayList(Node) = .empty,
    kids: std.ArrayList(u32) = .empty,
    classes: std.ArrayList(Class) = .empty,
    ranges: std.ArrayList(Range) = .empty,
    /// The class under construction.
    set: std.ArrayList(Range) = .empty,
    /// `[` opens a class inside a class, too.
    nesting: bool = true,
    unclosed_class: bool = false,

    const Error = CompileError;

    fn deinit(p: *Parser) void {
        p.nodes.deinit(p.gpa);
        p.kids.deinit(p.gpa);
        p.classes.deinit(p.gpa);
        p.ranges.deinit(p.gpa);
        p.set.deinit(p.gpa);
    }

    fn fail(p: *Parser, msg: []const u8, where: usize) Error {
        p.diag.* = .{ .msg = msg, .pos = where };
        return error.InvalidPattern;
    }

    fn peek(p: *const Parser) ?u8 {
        return p.at(p.pos);
    }

    fn at(p: *const Parser, i: usize) ?u8 {
        return if (i < p.src.len) p.src[i] else null;
    }

    fn eat(p: *Parser, c: u8) bool {
        if (p.peek() != c) return false;
        p.pos += 1;
        return true;
    }

    fn add(p: *Parser, n: Node) Error!u32 {
        try p.nodes.append(p.gpa, n);
        return @intCast(p.nodes.items.len - 1);
    }

    fn span(p: *Parser, items: []const u32) Error!Span {
        const off: u32 = @intCast(p.kids.items.len);
        try p.kids.appendSlice(p.gpa, items);
        return .{ .off = off, .len = @intCast(items.len) };
    }

    /// alternation := concat ('|' concat)*
    fn parseAlt(p: *Parser) Error!u32 {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > max_depth) return p.fail("pattern nested too deeply", p.pos);
        var branches: std.ArrayList(u32) = .empty;
        defer branches.deinit(p.gpa);
        try branches.append(p.gpa, try p.parseConcat());
        while (p.eat('|')) try branches.append(p.gpa, try p.parseConcat());
        if (branches.items.len == 1) return branches.items[0];
        return p.add(.{ .alt = try p.span(branches.items) });
    }

    /// concat := (atom quantifier?)*
    fn parseConcat(p: *Parser) Error!u32 {
        var items: std.ArrayList(u32) = .empty;
        defer items.deinit(p.gpa);
        while (p.peek()) |c| {
            if (c == '|' or c == ')') break;
            const atom = (try p.parseAtom()) orelse continue;
            const n = try p.parseQuantifier(atom);
            switch (p.nodes.items[n]) {
                .empty => {},
                // Splice unquantified groups so literal runs stay visible.
                .concat => |s| try items.appendSlice(p.gpa, p.kids.items[s.off..][0..s.len]),
                else => try items.append(p.gpa, n),
            }
        }
        return switch (items.items.len) {
            0 => p.add(.empty),
            1 => items.items[0],
            else => p.add(.{ .concat = try p.span(items.items) }),
        };
    }

    /// One atom, or null for a bare flag group like `(?i)`.
    fn parseAtom(p: *Parser) Error!?u32 {
        const start = p.pos;
        switch (p.src[p.pos]) {
            '(' => return p.parseGroup(),
            '[' => return try p.parseClass(),
            '.' => {
                p.pos += 1;
                if (p.flags.crlf and !p.flags.s) {
                    p.set.clearRetainingCapacity();
                    try p.set.appendSlice(p.gpa, &.{ r('\n', '\n'), r('\r', '\r') });
                    return try p.finishClass(true);
                }
                return try p.add(.{ .dot = p.flags.s });
            },
            '^' => {
                p.pos += 1;
                return try p.add(.{ .assert = if (!p.flags.m) .text_start else if (p.flags.crlf) .crlf_start else .line_start });
            },
            '$' => {
                p.pos += 1;
                return try p.add(.{ .assert = if (!p.flags.m) .text_end else if (p.flags.crlf) .crlf_end else .line_end });
            },
            '\\' => return switch (try p.parseEscape(false)) {
                .cp => |cp| try p.literal(cp),
                .assert => |a| try p.add(.{ .assert = a }),
                .perl => |k| {
                    p.set.clearRetainingCapacity();
                    try p.addPerl(k);
                    return try p.finishClass(false);
                },
            },
            '*', '+', '?' => return p.fail("repetition operator missing expression", start),
            '{' => if (try p.counted() != null) return p.fail("repetition operator missing expression", start),
            else => {},
        }
        // A literal code point; `{` that does not start a repetition is literal too.
        const u = decode(p.src, p.pos);
        p.pos += u.len;
        return try p.literal(u.cp);
    }

    const Counted = struct { min: u32, max: ?u32, len: usize };

    /// Parses `{n}`, `{n,}` or `{n,m}` at `p.pos` without consuming it.
    fn counted(p: *Parser) Error!?Counted {
        // Blanks around the numbers are allowed, as in Rust's `regex`.
        var i = p.pos + 1;
        const lo = (try p.number(&i)) orelse return null;
        var hi: ?u32 = lo;
        if (p.at(i) == ',') {
            i += 1;
            hi = try p.number(&i);
        }
        if (p.at(i) != '}') return null;
        return .{ .min = lo, .max = hi, .len = i + 1 - p.pos };
    }

    fn number(p: *Parser, i: *usize) Error!?u32 {
        while (p.at(i.*) == ' ') i.* += 1;
        const start = i.*;
        var v: u32 = 0;
        while (p.at(i.*)) |c| {
            if (!std.ascii.isDigit(c)) break;
            v = v * 10 + (c - '0');
            if (v > max_count) return p.fail("repetition count too large", start);
            i.* += 1;
        }
        if (i.* == start) return null;
        while (p.at(i.*) == ' ') i.* += 1;
        return v;
    }

    fn parseQuantifier(p: *Parser, atom: u32) Error!u32 {
        const start = p.pos;
        var min: u32 = 0;
        var max: ?u32 = null;
        switch (p.peek() orelse return atom) {
            '*' => p.pos += 1,
            '+' => {
                min = 1;
                p.pos += 1;
            },
            '?' => {
                max = 1;
                p.pos += 1;
            },
            '{' => {
                const q = (try p.counted()) orelse return atom;
                p.pos += q.len;
                min = q.min;
                max = q.max;
            },
            else => return atom,
        }
        if (max) |m| if (m < min) return p.fail("invalid repetition range", start);
        const greedy = !p.eat('?');
        if (p.peek()) |c| {
            if (c == '+') return p.fail("possessive quantifiers are not supported", p.pos);
            if (c == '*' or c == '?' or (c == '{' and try p.counted() != null))
                return p.fail("nested quantifier; wrap the operand in a group", p.pos);
        }
        return p.add(.{ .repeat = .{ .sub = atom, .min = min, .max = max, .greedy = greedy } });
    }

    fn parseGroup(p: *Parser) Error!?u32 {
        const open = p.pos;
        p.pos += 1;
        const saved = p.flags;
        if (p.eat('?')) {
            const c = p.peek() orelse return p.fail("unclosed group", open);
            switch (c) {
                '=', '!' => return p.fail("look-around is not supported", open),
                '<' => {
                    const d = p.at(p.pos + 1);
                    if (d == '=' or d == '!') return p.fail("look-around is not supported", open);
                    p.pos += 1;
                    try p.groupName('>');
                },
                '\'' => {
                    p.pos += 1;
                    try p.groupName('\'');
                },
                'P' => {
                    p.pos += 1;
                    switch (p.peek() orelse 0) {
                        '<' => {
                            p.pos += 1;
                            try p.groupName('>');
                        },
                        '=' => return p.fail("backreferences are not supported", open),
                        '>' => return p.fail("recursion is not supported", open),
                        else => return p.fail("invalid group", open),
                    }
                },
                '>' => return p.fail("atomic groups are not supported", open),
                else => if (try p.parseFlags(open)) return null,
            }
        }
        const inner = try p.parseAlt();
        if (!p.eat(')')) return p.fail("unclosed group", open);
        p.flags = saved;
        return inner;
    }

    /// Parses `ims-ims` then `)` (sets flags for the rest of the enclosing
    /// group; returns true) or `:` (scoped group follows; returns false).
    fn parseFlags(p: *Parser, open: usize) Error!bool {
        var f = p.flags;
        var negate = false;
        var dangling = false;
        var any = false;
        while (true) {
            const c = p.peek() orelse return p.fail("unclosed group", open);
            p.pos += 1;
            switch (c) {
                'i', 'm', 's' => {
                    switch (c) {
                        'i' => f.i = !negate,
                        'm' => f.m = !negate,
                        else => f.s = !negate,
                    }
                    any = true;
                    dangling = false;
                },
                '-' => {
                    if (negate) return p.fail("repeated '-' in flags", p.pos - 1);
                    negate = true;
                    dangling = true;
                },
                ':', ')' => {
                    if (dangling) return p.fail("missing flag after '-'", p.pos - 1);
                    if (c == ')' and !any) return p.fail("empty flag group", open);
                    p.flags = f;
                    return c == ')';
                },
                else => return p.fail("unsupported group flag", p.pos - 1),
            }
        }
    }

    /// Group names are accepted and ignored: every group is just a group.
    fn groupName(p: *Parser, term: u8) Error!void {
        const start = p.pos;
        while (p.peek()) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '_')) break;
            p.pos += 1;
        }
        if (p.pos == start or std.ascii.isDigit(p.src[start])) return p.fail("invalid group name", start);
        if (!p.eat(term)) return p.fail("invalid group name", start);
    }

    fn parseEscape(p: *Parser, in_class: bool) Error!Escape {
        const start = p.pos;
        p.pos += 1;
        const c = p.peek() orelse return p.fail("trailing backslash", start);
        p.pos += 1;
        return switch (c) {
            'd' => .{ .perl = .digit },
            'D' => .{ .perl = .not_digit },
            'w' => .{ .perl = .word },
            'W' => .{ .perl = .not_word },
            's' => .{ .perl = .space },
            'S' => .{ .perl = .not_space },
            'b', 'B', 'A', 'z' => {
                if (in_class) return p.fail("assertions are not allowed in a class", start);
                if (c == 'b') for ([_]struct { []const u8, Assert }{
                    .{ "{start}", .word_start },           .{ "{end}", .word_end },
                    .{ "{start-half}", .word_start_half }, .{ "{end-half}", .word_end_half },
                }) |x| if (std.mem.startsWith(u8, p.src[p.pos..], x[0])) {
                    p.pos += x[0].len;
                    return .{ .assert = x[1] };
                };
                return .{ .assert = switch (c) {
                    'b' => .word,
                    'B' => .not_word,
                    'A' => .text_start,
                    else => .text_end,
                } };
            },
            '<', '>' => if (in_class) .{ .cp = c } else .{ .assert = if (c == '<') .word_start else .word_end },
            'n' => .{ .cp = '\n' },
            't' => .{ .cp = '\t' },
            'r' => .{ .cp = '\r' },
            'f' => .{ .cp = 0x0C },
            'v' => .{ .cp = 0x0B },
            'a' => .{ .cp = 0x07 },
            'e' => .{ .cp = 0x1B },
            'x' => .{ .cp = try p.hexEscape(2, start) },
            'u' => .{ .cp = try p.hexEscape(4, start) },
            'U' => .{ .cp = try p.hexEscape(8, start) },
            '1'...'9', 'k', 'g' => p.fail("backreferences are not supported", start),
            '0' => p.fail("octal escapes are not supported; use \\x00", start),
            'p', 'P' => p.fail("Unicode property classes are not supported", start),
            else => if (c < 0x80 and !std.ascii.isAlphanumeric(c))
                .{ .cp = c }
            else
                p.fail("unrecognized escape", start),
        };
    }

    /// `\xHH`, `\uHHHH`, `\UHHHHHHHH` with exactly `digits` hex digits, or
    /// a braced form `\x{H...}` of one to eight digits.
    fn hexEscape(p: *Parser, digits: usize, start: usize) Error!u32 {
        var v: u32 = 0;
        if (p.eat('{')) {
            var n: usize = 0;
            while (p.peek()) |c| : (n += 1) {
                if (c == '}') break;
                const h = std.fmt.charToDigit(c, 16) catch return p.fail("invalid hex escape", start);
                if (n == 8) return p.fail("invalid hex escape", start);
                v = v * 16 + h;
                p.pos += 1;
            }
            if (n == 0 or !p.eat('}')) return p.fail("invalid hex escape", start);
        } else {
            for (0..digits) |_| {
                const c = p.peek() orelse return p.fail("invalid hex escape", start);
                const h = std.fmt.charToDigit(c, 16) catch return p.fail("invalid hex escape", start);
                v = v * 16 + h;
                p.pos += 1;
            }
        }
        if (v > 0x10FFFF or (v >= 0xD800 and v <= 0xDFFF)) return p.fail("invalid Unicode code point", start);
        return v;
    }

    fn literal(p: *Parser, cp: u32) Error!u32 {
        var class: ?u32 = null;
        if (p.flags.i and otherCase(cp) != null) {
            p.set.clearRetainingCapacity();
            try p.set.append(p.gpa, r(cp, cp));
            try appendFolds(p.gpa, &p.set, cp);
            normalize(&p.set);
            class = try p.storeClass(false);
        }
        return p.add(.{ .lit = .{ .cp = cp, .class = class } });
    }

    fn addPerl(p: *Parser, k: Perl) Error!void {
        const rs: []const Range, const negate = switch (k) {
            .digit => .{ &digit_unicode, false },
            .not_digit => .{ &digit_unicode, true },
            .word => .{ &word_unicode, false },
            .not_word => .{ &word_unicode, true },
            .space => .{ &space_unicode, false },
            .not_space => .{ &space_unicode, true },
        };
        try appendSet(p.gpa, &p.set, rs, negate);
    }

    fn parseClass(p: *Parser) Error!u32 {
        const open = p.pos;
        p.nesting = true;
        p.unclosed_class = false;
        const negate = p.classSet() catch |e| retry: {
            if (e != error.InvalidPattern or !p.unclosed_class) return e;
            p.pos = open;
            p.nesting = false;
            break :retry try p.classSet();
        };
        p.diag.* = .{};
        return p.finishClass(negate);
    }

    /// Reads the class at `p.pos` into `p.set`; returns whether it is negated.
    fn classSet(p: *Parser) Error!bool {
        const open = p.pos;
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > max_depth) return p.fail("pattern nested too deeply", open);
        p.pos += 1;
        const negate = p.eat('^');
        p.set.clearRetainingCapacity();
        // What stands before the last operator, already combined.
        var left: std.ArrayList(Range) = .empty;
        defer left.deinit(p.gpa);
        var pending: ?SetOp = null;
        var first = true;
        while (true) : (first = false) {
            const c = p.peek() orelse {
                p.unclosed_class = true;
                return p.fail("unclosed character class", open);
            };
            if (c == ']' and !first) {
                p.pos += 1;
                break;
            }
            if (c == '[' and p.at(p.pos + 1) == ':' and try p.posixClass()) continue;
            if (c == '[' and p.nesting) {
                var outer = p.set;
                p.set = .empty;
                defer {
                    p.set.deinit(p.gpa);
                    p.set = outer;
                }
                const negated = try p.classSet();
                try p.foldSet();
                try appendSet(p.gpa, &outer, p.set.items, negated);
                continue;
            }
            if (p.setOp(first)) |op| {
                p.pos += 2;
                try p.applyOp(&left, pending);
                std.mem.swap(std.ArrayList(Range), &left, &p.set);
                p.set.clearRetainingCapacity();
                pending = op;
                continue;
            }
            const lo_at = p.pos;
            const lo = (try p.classAtom()) orelse continue;
            const d = p.at(p.pos + 1);
            if (p.peek() == '-' and d != null and d != ']' and p.setOp(false) == null) {
                p.pos += 1;
                const hi_at = p.pos;
                if (p.peek() == '[' and p.at(p.pos + 1) == ':') return p.fail("invalid range in character class", hi_at);
                const hi = (try p.classAtom()) orelse return p.fail("invalid range in character class", hi_at);
                if (hi < lo) return p.fail("invalid range in character class", lo_at);
                try p.set.append(p.gpa, r(lo, hi));
            } else {
                try p.set.append(p.gpa, r(lo, lo));
            }
        }
        try p.applyOp(&left, pending);
        return negate;
    }

    /// The set operator at `p.pos`. A class can start with an ordinary `-`.
    fn setOp(p: *const Parser, first: bool) ?SetOp {
        const c = p.peek() orelse return null;
        if (p.at(p.pos + 1) != c) return null;
        return switch (c) {
            '&' => .intersection,
            '-' => if (first) null else .difference,
            '~' => .symmetric_difference,
            else => null,
        };
    }

    /// Folds and normalizes `p.set`, then makes it `left op p.set`.
    fn applyOp(p: *Parser, left: *const std.ArrayList(Range), op: ?SetOp) Error!void {
        try p.foldSet();
        var out: std.ArrayList(Range) = .empty;
        defer out.deinit(p.gpa);
        try combine(p.gpa, &out, left.items, op orelse return, p.set.items);
        std.mem.swap(std.ArrayList(Range), &out, &p.set);
    }

    /// One class member: a code point, or null after adding a `\d`-style set.
    fn classAtom(p: *Parser) Error!?u32 {
        if (p.src[p.pos] == '\\') {
            switch (try p.parseEscape(true)) {
                .cp => |cp| return cp,
                .perl => |k| {
                    try p.addPerl(k);
                    return null;
                },
                .assert => unreachable,
            }
        }
        const u = decode(p.src, p.pos);
        p.pos += u.len;
        return u.cp;
    }

    /// `[:name:]` or `[:^name:]` at `p.pos`; false if this is not that form
    /// (the `[` is then an ordinary member).
    fn posixClass(p: *Parser) Error!bool {
        const start = p.pos + 2;
        const end = std.mem.findPos(u8, p.src, start, ":]") orelse return false;
        var name = p.src[start..end];
        const negate = name.len > 0 and name[0] == '^';
        if (negate) name = name[1..];
        for (name) |c| if (!std.ascii.isLower(c)) return false;
        for (posix_classes) |pc| {
            if (std.mem.eql(u8, pc.name, name)) {
                try appendSet(p.gpa, &p.set, pc.ranges, negate);
                p.pos = end + 2;
                return true;
            }
        }
        return p.fail("unknown POSIX class", p.pos);
    }

    fn finishClass(p: *Parser, negate: bool) Error!u32 {
        try p.foldSet();
        return p.add(.{ .class = try p.storeClass(negate) });
    }

    /// Adds the other case when it does not matter, and normalizes `p.set`.
    fn foldSet(p: *Parser) Error!void {
        if (p.flags.i) {
            const n = p.set.items.len;
            for (0..n) |i| {
                const x = p.set.items[i];
                var cp = x.lo;
                while (cp <= @min(x.hi, fold_max)) : (cp += 1) try appendFolds(p.gpa, &p.set, cp);
            }
        }
        normalize(&p.set);
    }

    /// Stores the normalized `p.set` (or its complement) as a class.
    fn storeClass(p: *Parser, negate: bool) Error!u32 {
        const off = p.ranges.items.len;
        try appendSet(p.gpa, &p.ranges, p.set.items, negate);
        const rs = p.ranges.items[off..];
        var ascii: u128 = 0;
        for (rs) |x| {
            if (x.lo >= 128) break;
            var c = x.lo;
            while (c <= @min(x.hi, 127)) : (c += 1) ascii |= @as(u128, 1) << @intCast(c);
        }
        try p.classes.append(p.gpa, .{ .ascii = ascii, .off = @intCast(off), .len = @intCast(rs.len) });
        return @intCast(p.classes.items.len - 1);
    }

    /// Enforces `forbid_newline` on the parsed AST: when `crlf` is set, runs a
    /// `\r`-stripping pass before the `\n`-stripping pass (mirroring ripgrep's
    /// `strip_from_match`), so patterns such as `[\r\n]\r` fail with
    /// `cr_not_allowed` while `[\r\n]` empties on the `\n` pass and fails with
    /// `newline_not_allowed`.
    fn stripNewline(p: *Parser, root: u32, crlf: bool) Error!void {
        if (crlf) try p.stripTerminator(root, '\r');
        try p.stripTerminator(root, '\n');
    }

    fn stripTerminator(p: *Parser, id: u32, ch: u7) Error!void {
        switch (p.nodes.items[id]) {
            .empty, .assert => {},
            .lit => |l| if (l.cp == ch) return p.failTerminator(ch),
            .dot => |*nl| {
                if (ch == '\r') {
                    p.set.clearRetainingCapacity();
                    try p.set.appendSlice(p.gpa, &.{ r('\n', '\n'), r('\r', '\r') });
                    p.nodes.items[id] = .{ .class = try p.storeClass(true) };
                } else {
                    nl.* = false;
                }
            },
            .class => |k| try p.stripClassChar(k, ch),
            .concat => |s| for (p.kids.items[s.off..][0..s.len]) |child| try p.stripTerminator(child, ch),
            .alt => |s| for (p.kids.items[s.off..][0..s.len]) |child| try p.stripTerminator(child, ch),
            .repeat => |q| if (q.max != 0) try p.stripTerminator(q.sub, ch),
        }
    }

    fn failTerminator(p: *Parser, ch: u7) Error {
        p.diag.* = if (ch == '\r')
            .{ .msg = "the literal \"\\r\" is not allowed in a regex", .pos = 0, .cr_not_allowed = true }
        else
            .{ .msg = "the literal \"\\n\" is not allowed in a regex", .pos = 0, .newline_not_allowed = true };
        return error.InvalidPattern;
    }

    fn stripClassChar(p: *Parser, k: u32, ch: u7) Error!void {
        const bit: u128 = @as(u128, 1) << ch;
        const c = &p.classes.items[k];
        if (c.ascii & bit == 0) return;

        const old_off = c.off;
        const old_len = c.len;
        var other_scalar = (c.ascii & ~bit) != 0;
        var hit: usize = 0;
        for (p.ranges.items[old_off..][0..old_len], 0..) |x, i| {
            if (x.lo <= ch and ch <= x.hi) hit = i;
            if (!other_scalar and ((x.lo <= 0xD7FF and x.hi >= 128) or (x.lo <= 0x10FFFF and x.hi >= 0xE000))) {
                other_scalar = true;
            }
        }
        if (!other_scalar) return p.failTerminator(ch);

        c.ascii &= ~bit;
        const x = p.ranges.items[old_off + hit];
        if (x.lo == ch and x.hi == ch) {
            const slice = p.ranges.items[old_off..][0..old_len];
            std.mem.copyForwards(Range, slice[hit .. old_len - 1], slice[hit + 1 .. old_len]);
            c.len = old_len - 1;
            if (old_off + old_len == p.ranges.items.len) p.ranges.items.len -= 1;
            return;
        }
        if (x.lo == ch) {
            p.ranges.items[old_off + hit].lo = ch + 1;
            return;
        }
        if (x.hi == ch) {
            p.ranges.items[old_off + hit].hi = ch - 1;
            return;
        }
        if (old_off + old_len == p.ranges.items.len) {
            try p.ranges.append(p.gpa, undefined);
            const tail = p.ranges.items[old_off..][0 .. old_len + 1];
            std.mem.copyBackwards(Range, tail[hit + 2 .. old_len + 1], tail[hit + 1 .. old_len]);
            tail[hit] = r(x.lo, ch - 1);
            tail[hit + 1] = r(ch + 1, x.hi);
            c.len = old_len + 1;
            return;
        }
        // Append the stripped range list so no later class's offsets move.
        const new_off: u32 = @intCast(p.ranges.items.len);
        try p.ranges.ensureUnusedCapacity(p.gpa, old_len + 1);
        for (0..old_len) |i| {
            const cur = p.ranges.items[old_off + i];
            if (i == hit) {
                p.ranges.appendAssumeCapacity(r(cur.lo, ch - 1));
                p.ranges.appendAssumeCapacity(r(ch + 1, cur.hi));
            } else {
                p.ranges.appendAssumeCapacity(cur);
            }
        }
        c.off = new_off;
        c.len = old_len + 1;
    }
};

fn needsMultiline(nodes: []const Node, kids: []const u32, classes: []const Class, id: u32) bool {
    return switch (nodes[id]) {
        .empty => false,
        .assert => |a| switch (a) {
            .text_start, .text_end, .line_start, .line_end, .crlf_start, .crlf_end => true,
            .word, .not_word, .word_start, .word_end, .word_start_half, .word_end_half => false,
        },
        .lit => |l| l.cp == '\n',
        .dot => |nl| nl,
        .class => |k| (classes[k].ascii & (@as(u128, 1) << '\n')) != 0,
        .concat, .alt => |s| for (kids[s.off..][0..s.len]) |child| {
            if (needsMultiline(nodes, kids, classes, child)) break true;
        } else false,
        .repeat => |q| q.max != 0 and needsMultiline(nodes, kids, classes, q.sub),
    };
}

// ── Compiler ────────────────────────────────────────────────────────────

const Compiler = struct {
    gpa: Allocator,
    nodes: []const Node,
    kids: []const u32,
    diag: *Diagnostic,
    prog: std.ArrayList(Inst) = .empty,

    const Error = CompileError;

    fn pc(c: *const Compiler) u32 {
        return @intCast(c.prog.items.len);
    }

    fn emit(c: *Compiler, inst: Inst) Error!u32 {
        if (c.prog.items.len >= max_insts) {
            c.diag.* = .{ .msg = "pattern too large", .pos = 0 };
            return error.InvalidPattern;
        }
        try c.prog.append(c.gpa, inst);
        return c.pc() - 1;
    }

    /// Points the split at `at` to `body` and `out`, preferring `body`
    /// when greedy.
    fn setSplit(c: *Compiler, at: u32, body: u32, out: u32, greedy: bool) void {
        c.prog.items[at] = .{ .split = if (greedy) .{ .x = body, .y = out } else .{ .x = out, .y = body } };
    }

    fn node(c: *Compiler, id: u32) Error!void {
        switch (c.nodes[id]) {
            .empty => {},
            .lit => |l| _ = try c.emit(if (l.class) |k| .{ .class = k } else .{ .char = l.cp }),
            .class => |k| _ = try c.emit(.{ .class = k }),
            .dot => |nl| _ = try c.emit(if (nl) .any else .any_nonl),
            .assert => |a| _ = try c.emit(.{ .assert = a }),
            .concat => |s| for (c.kids[s.off..][0..s.len]) |k| try c.node(k),
            .alt => |s| try c.alt(c.kids[s.off..][0..s.len]),
            .repeat => |q| try c.repeat(q.sub, q.min, q.max, q.greedy),
        }
    }

    fn alt(c: *Compiler, branches: []const u32) Error!void {
        // Pending exit jumps form a linked list through their targets.
        const none = std.math.maxInt(u32);
        var chain: u32 = none;
        for (branches[0 .. branches.len - 1]) |b| {
            const s = try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
            try c.node(b);
            chain = try c.emit(.{ .jmp = chain });
            c.setSplit(s, s + 1, c.pc(), true);
        }
        try c.node(branches[branches.len - 1]);
        const end = c.pc();
        while (chain != none) {
            const next = c.prog.items[chain].jmp;
            c.prog.items[chain].jmp = end;
            chain = next;
        }
    }

    fn star(c: *Compiler, sub: u32, greedy: bool) Error!void {
        const s = try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
        if (c.canMatchEmpty(sub)) {
            // `x*` as `(?:x+)?`: with a loop back to the first split, an
            // empty iteration would die on the visited split and let a
            // consuming iteration outrank the exit (rust-lang/regex#779).
            const body = c.pc();
            try c.node(sub);
            const again = try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
            c.setSplit(again, body, again + 1, greedy);
            c.setSplit(s, body, again + 1, greedy);
            return;
        }
        try c.node(sub);
        _ = try c.emit(.{ .jmp = s });
        c.setSplit(s, s + 1, c.pc(), greedy);
    }

    fn canMatchEmpty(c: *const Compiler, id: u32) bool {
        return switch (c.nodes[id]) {
            .empty, .assert => true,
            .lit, .class, .dot => false,
            .concat => |s| for (c.kids[s.off..][0..s.len]) |k| {
                if (!c.canMatchEmpty(k)) break false;
            } else true,
            .alt => |s| for (c.kids[s.off..][0..s.len]) |k| {
                if (c.canMatchEmpty(k)) break true;
            } else false,
            .repeat => |q| q.min == 0 or c.canMatchEmpty(q.sub),
        };
    }

    fn repeat(c: *Compiler, sub: u32, min: u32, max: ?u32, greedy: bool) Error!void {
        if (max == 0) return;
        if (min == 0 and max == null) return c.star(sub, greedy);

        // An operand that compiles to nothing makes the whole repetition empty;
        // checking once keeps `(){100000}{100000}` from looping for nothing.
        var copies: u32 = 0;
        const mandatory = if (max == null) min - 1 else min;
        if (mandatory > 0) {
            const before = c.pc();
            try c.node(sub);
            if (c.pc() == before) return;
            copies = 1;
        }
        while (copies < mandatory) : (copies += 1) try c.node(sub);

        if (max) |m| {
            // x{n,m}: (m - n) nested optionals, all exiting to one place.
            var splits: std.ArrayList(u32) = .empty;
            defer splits.deinit(c.gpa);
            for (min..m) |_| {
                try splits.append(c.gpa, try c.emit(.{ .split = .{ .x = 0, .y = 0 } }));
                try c.node(sub);
            }
            const end = c.pc();
            for (splits.items) |s| c.setSplit(s, s + 1, end, greedy);
        } else {
            // x{n,}: n - 1 copies, then x+.
            const body = c.pc();
            try c.node(sub);
            const s = try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
            c.setSplit(s, body, s + 1, greedy);
        }
    }
};

// ── Analysis ────────────────────────────────────────────────────────────

const LitInfo = struct { ci: bool = false, pure: bool = false };

/// Finds the literal every match starts with (after leading zero-width
/// assertions), writes its bytes to `out`, and reports whether the whole
/// pattern is that literal.
fn literalPrefix(gpa: Allocator, nodes: []const Node, kids: []const u32, root: u32, out: *std.ArrayList(u8)) Allocator.Error!LitInfo {
    const one = [1]u32{root};
    const items: []const u32 = switch (nodes[root]) {
        .empty => return .{ .pure = true },
        .concat => |s| kids[s.off..][0..s.len],
        else => &one,
    };
    var lead: usize = 0;
    while (lead < items.len and nodes[items[lead]] == .assert) lead += 1;
    const rest = items[lead..];

    // Exact run: literals without case variants. Raw bytes are excluded so
    // byte search agrees with unit decoding.
    var exact: usize = 0;
    while (exact < rest.len) : (exact += 1) {
        const l = asLit(nodes[rest[exact]]) orelse break;
        if (l.class != null or l.cp >= raw_base) break;
    }
    // ASCII-insensitive run: folded ASCII letters plus caseless characters.
    var ci: usize = 0;
    var folds = false;
    while (ci < rest.len) : (ci += 1) {
        const l = asLit(nodes[rest[ci]]) orelse break;
        if (l.cp >= raw_base) break;
        if (l.class != null) {
            if (l.cp >= 0x80) break;
            folds = true;
        } else if (l.cp < 0x80 and std.ascii.isAlphabetic(@intCast(l.cp))) break;
    }
    const use_ci = folds and ci > exact;
    const n = if (use_ci) ci else exact;
    if (n == 0) return .{};
    for (rest[0..n]) |id| try appendUnit(gpa, out, nodes[id].lit.cp);
    return .{ .ci = use_ci, .pure = lead == 0 and n == items.len };
}

fn asLit(n: Node) ?@FieldType(Node, "lit") {
    return switch (n) {
        .lit => |l| l,
        else => null,
    };
}

fn isAnchored(nodes: []const Node, kids: []const u32, root: u32) bool {
    const first = switch (nodes[root]) {
        .concat => |s| kids[s.off],
        else => root,
    };
    return switch (nodes[first]) {
        .assert => |a| a == .text_start,
        else => false,
    };
}

/// Computes the bytes a match can start with. Returns false when the set
/// is not useful: the pattern can match empty, starts with `.`, or can
/// start on a UTF-8 continuation byte (which would break unit alignment).
fn firstBytes(gpa: Allocator, prog: []const Inst, classes: []const Class, ranges: []const Range, out: *[4]u64) Allocator.Error!bool {
    const seen = try gpa.alloc(bool, prog.len);
    defer gpa.free(seen);
    @memset(seen, false);
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(gpa);
    try stack.append(gpa, 0);
    out.* = @splat(0);
    while (stack.pop()) |pc| {
        if (seen[pc]) continue;
        seen[pc] = true;
        switch (prog[pc]) {
            .match, .any, .any_nonl => return false,
            .char => |cp| addLeadBytes(out, cp, cp),
            .class => |k| for (ranges[classes[k].off..][0..classes[k].len]) |x| addLeadBytes(out, x.lo, x.hi),
            .jmp => |to| try stack.append(gpa, to),
            .split => |s| try stack.appendSlice(gpa, &.{ s.y, s.x }),
            .assert => try stack.append(gpa, pc + 1),
        }
    }
    // Continuation bytes 0x80..0xBF.
    return out[2] == 0;
}

/// Marks the first bytes of the UTF-8 encodings of units `lo..hi`.
fn addLeadBytes(out: *[4]u64, lo: u32, hi: u32) void {
    const segs = [_]struct { lo: u32, hi: u32, shift: u5, tag: u32 }{
        .{ .lo = 0, .hi = 0x7F, .shift = 0, .tag = 0 },
        .{ .lo = 0x80, .hi = 0x7FF, .shift = 6, .tag = 0xC0 },
        .{ .lo = 0x800, .hi = 0xFFFF, .shift = 12, .tag = 0xE0 },
        .{ .lo = 0x10000, .hi = 0x10FFFF, .shift = 18, .tag = 0xF0 },
        .{ .lo = raw_base, .hi = max_unit, .shift = 0, .tag = 0 },
    };
    for (segs) |s| {
        const a = @max(lo, s.lo);
        const b = @min(hi, s.hi);
        if (a > b) continue;
        const base: u32 = if (s.lo == raw_base) raw_base else 0;
        var byte = ((a - base) >> s.shift) | s.tag;
        const last = ((b - base) >> s.shift) | s.tag;
        while (byte <= last) : (byte += 1) out[byte >> 6] |= @as(u64, 1) << @intCast(byte & 63);
    }
}

// ── Tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

/// Finds with and without the literal/prefix/first-byte accelerators and
/// checks both agree with `want` (and that `isMatch` agrees).
fn expectFindAt(pattern: []const u8, opts: Options, hay: []const u8, start: usize, want: ?[2]usize) !void {
    var re = try Regex.compile(testing.allocator, pattern, opts);
    defer re.deinit(testing.allocator);
    var m = try re.matcher(testing.allocator);
    defer m.deinit();
    const fast = m.find(hay, start);
    const slow = m.run(hay, start, false, false);
    for ([_]?Match{ fast, slow }) |got| {
        const ok = if (want) |w|
            got != null and got.?.start == w[0] and got.?.end == w[1]
        else
            got == null;
        if (!ok) {
            std.debug.print("pattern \"{f}\" on \"{f}\" from {d}: got {any}, want {any}\n", .{
                std.zig.fmtString(pattern), std.zig.fmtString(hay), start, got, want,
            });
            return error.TestUnexpectedResult;
        }
    }
    if (start == 0) try testing.expectEqual(want != null, m.isMatch(hay));
}

fn expectFind(pattern: []const u8, hay: []const u8, want: ?[2]usize) !void {
    return expectFindAt(pattern, .{}, hay, 0, want);
}

fn expectInvalid(pattern: []const u8, msg: []const u8) !void {
    var diag: Diagnostic = .{};
    if (Regex.compileDiag(testing.allocator, pattern, .{}, &diag)) |re| {
        var copy = re;
        copy.deinit(testing.allocator);
        std.debug.print("pattern \"{f}\" compiled, want error \"{s}\"\n", .{ std.zig.fmtString(pattern), msg });
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.InvalidPattern, err);
    try testing.expectEqualStrings(msg, diag.msg);
}

/// Collects all match spans via `Matcher.iterator`.
fn expectAll(pattern: []const u8, hay: []const u8, want: []const [2]usize) !void {
    var re = try Regex.compile(testing.allocator, pattern, .{});
    defer re.deinit(testing.allocator);
    var m = try re.matcher(testing.allocator);
    defer m.deinit();
    var it = m.iterator(hay);
    var got: std.ArrayList([2]usize) = .empty;
    defer got.deinit(testing.allocator);
    while (it.next()) |mt| try got.append(testing.allocator, .{ mt.start, mt.end });
    try testing.expectEqualSlices([2]usize, want, got.items);
}

test "literals and escapes" {
    try expectFind("abc", "xxabcxx", .{ 2, 5 });
    try expectFind("abc", "ab", null);
    try expectFind("\\.\\*\\\\\\/", "a.*\\/b", .{ 1, 5 });
    try expectFind("\\t\\n\\r\\f\\v", "x\t\n\r\x0c\x0b", .{ 1, 6 });
    try expectFind("\\x41\\x{263A}", "A\u{263A}", .{ 0, 4 });
    try expectFind("\\u0042\\u{1F600}\\U0001F601", "B\u{1F600}\u{1F601}", .{ 0, 9 });
    try expectFind("\\xFF", "\u{FF}", .{ 0, 2 });
    try expectFind("a\\-b\\ c\\#", "a-b c#", .{ 0, 6 });
    try expectFind("}]", "a}]", .{ 1, 3 });
    try expectFind("a{", "a{", .{ 0, 2 });
    try expectFind("a{,3}", "a{,3}", .{ 0, 5 });
    try expectFind("x{y}", "x{y}", .{ 0, 4 });
}

test "dot and dot_all" {
    try expectFind("a.c", "abc", .{ 0, 3 });
    try expectFind("a.c", "a\nc", null);
    try expectFindAt("a.c", .{ .dot_all = true }, "a\nc", 0, .{ 0, 3 });
    try expectFind("(?s)a.c", "a\nc", .{ 0, 3 });
    try expectFind("(?s:a.)c|a.c", "a\nc", .{ 0, 3 });
}

test "character classes" {
    try expectFind("[abc]+", "xxcabz", .{ 2, 5 });
    try expectFind("[^a-z]", "abc1", .{ 3, 4 });
    try expectFind("[a-zA-Z0-9_]+", "--Ab_9--", .{ 2, 6 });
    try expectFind("[\\d\\s]+", "ab1 2c", .{ 2, 5 });
    try expectFind("[]]", "a]", .{ 1, 2 });
    try expectFind("[^]]", "]a", .{ 1, 2 });
    try expectFind("[]a]+", "x]a]", .{ 1, 4 });
    try expectFind("[a-]+", "x-a-", .{ 1, 4 });
    try expectFind("[-a]+", "x-a-", .{ 1, 4 });
    try expectFind("[\\]\\\\]+", "x]\\", .{ 1, 3 });
    try expectFind("[\\x41-\\x43]+", "ABCD", .{ 0, 3 });
    try expectFind("[^\\s]+", "  ab ", .{ 2, 4 });
    try expectFind("[\\W]", "ab!", .{ 2, 3 });
    try expectFind("[a[]+", "x[a", .{ 1, 3 });
    try expectFind("[<>]", "a>", .{ 1, 2 });
}

test "nested classes and set operations" {
    try expectFind("[[a]b]+", "xabx", .{ 1, 3 });
    try expectFind("[x[^a-z]]+", "abx-1a", .{ 2, 5 });
    try expectFind("[a-z&&[^aeiou]]+", "aebcdi", .{ 2, 5 });
    try expectFind("[a-z&&b-y&&[^m]]+", "abmyz", .{ 1, 2 });
    try expectFind("[a-z--b]+", "bacb", .{ 1, 3 });
    try expectFind("[a-c~~b-d]+", "bcda", .{ 2, 4 });
    try expectFind("[^a-z&&[^b]]+", "ab1", .{ 1, 3 });
    try expectFind("[\\w--\\d]+", "12ab3", .{ 2, 4 });
    try expectFind("(?i)[a-z&&[B]]", "xb", .{ 1, 2 });
    try expectFind("[+--]", "+", .{ 0, 1 });
    try expectFind("[--a]+", "x-a", .{ 1, 3 });
    try expectFind("[a&]+", "x&a", .{ 1, 3 });
    // Without a `]` for each `[`, a `[` stands for itself.
    try expectFind("[^[]+", "[ab[", .{ 1, 3 });
    try expectFind("\\[[^[]+\\]", "[ab]", .{ 0, 4 });
    try expectInvalid(&@as([5000]u8, @splat('[')), "pattern nested too deeply");
}

test "POSIX classes" {
    try expectFind("[[:alpha:]]+", "12ab3", .{ 2, 4 });
    try expectFind("[[:digit:]]+", "ab123c", .{ 2, 5 });
    try expectFind("[[:alnum:]]+", "--a1--", .{ 2, 4 });
    try expectFind("[[:space:]]+", "a \t\nb", .{ 1, 4 });
    try expectFind("[[:upper:]]+", "abCDe", .{ 2, 4 });
    try expectFind("[[:lower:]]+", "ABcdE", .{ 2, 4 });
    try expectFind("[[:punct:]]+", "ab!?c", .{ 2, 4 });
    try expectFind("[[:word:]]+", "  a_1  ", .{ 2, 5 });
    try expectFind("[[:xdigit:]]+", "zz0fFg", .{ 2, 5 });
    try expectFind("[[:^digit:]]+", "12ab3", .{ 2, 4 });
    try expectFind("[x[:digit:]]+", "ax1x2b", .{ 1, 5 });
    try expectFind("[[:digit:][:space:]]+", "a1 2b", .{ 1, 4 });
}

test "shorthand classes" {
    try expectFind("\\d+", "ab123c", .{ 2, 5 });
    try expectFind("\\D+", "12ab3", .{ 2, 4 });
    try expectFind("\\w+", "  foo_1 ", .{ 2, 7 });
    try expectFind("\\W+", "ab, cd", .{ 2, 4 });
    try expectFind("\\s+", "a \t b", .{ 1, 4 });
    try expectFind("\\S+", "  ab ", .{ 2, 4 });
}

test "anchors" {
    try expectFind("^abc", "abc", .{ 0, 3 });
    try expectFind("^abc", "xabc", null);
    try expectFind("abc$", "xabc", .{ 1, 4 });
    try expectFind("abc$", "abcx", null);
    try expectFind("^b", "a\nb", null);
    try expectFind("a$", "a\nb", null);
    const m: Options = .{ .multiline = true };
    try expectFindAt("^b", m, "a\nb", 0, .{ 2, 3 });
    try expectFindAt("a$", m, "a\nb", 0, .{ 0, 1 });
    try expectFindAt("^$", m, "a\n\nb", 0, .{ 2, 2 });
    try expectFind("(?m)^b$", "a\nb\nc", .{ 2, 3 });
    try expectFindAt("\\Ab", m, "a\nb", 0, null);
    try expectFindAt("a\\z", m, "a\nb", 0, null);
    try expectFindAt("b\\z", m, "a\nb", 0, .{ 2, 3 });
    try expectFind("\\Aabc\\z", "abc", .{ 0, 3 });
    // `^` sees the byte before `start`.
    try expectFindAt("^b", .{}, "ab", 1, null);
    try expectFindAt("^b", m, "a\nb", 2, .{ 2, 3 });
    try expectFindAt("^b", m, "ab", 1, null);
    try expectFindAt("$", .{}, "ab", 2, .{ 2, 2 });
    try expectFindAt("x", .{}, "ab", 3, null);
}

test "CRLF line ends" {
    const o: Options = .{ .multiline = true, .crlf = true };
    try expectFindAt("a.*$", o, "abc\r\nx", 0, .{ 0, 3 });
    try expectFindAt("c.", o, "abc\r\nx", 0, null);
    try expectFindAt("(?s)c.", o, "abc\r\nx", 0, .{ 2, 4 });
}

test "word boundaries" {
    try expectFind("\\bfoo\\b", "foo", .{ 0, 3 });
    try expectFind("\\bfoo\\b", "a foo b", .{ 2, 5 });
    try expectFind("\\bfoo\\b", "afoo", null);
    try expectFind("\\bfoo\\b", "foob", null);
    try expectFind("\\Boo\\B", "foob", .{ 1, 3 });
    try expectFind("\\B", "ab", .{ 1, 1 });
    try expectFind("\\<foo\\>", "(foo)", .{ 1, 4 });
    try expectFind("\\<o", "foo", null);
    try expectFind("o\\>", "foo", .{ 2, 3 });
    try expectFindAt("\\bfoo", .{}, "afoo bar foo", 1, .{ 9, 12 });
    try expectFindAt("\\bbar", .{}, "foo bar", 4, .{ 4, 7 });
    try expectFindAt("\\b", .{}, "ab", 1, .{ 2, 2 });
    try expectFind("\\b{start}foo\\b{end}", "afoo foo", .{ 5, 8 });
    try expectFind("\\b{start-half}-\\b{end-half}", "a- -b --", .{ 6, 7 });
    try expectFind("\\b{1}a", "ba a", .{ 3, 4 });
}

test "groups and named groups" {
    try expectFind("(ab)+", "ababx", .{ 0, 4 });
    try expectFind("(?:ab){2}", "ababab", .{ 0, 4 });
    try expectFind("(?P<year>\\d{4})-(?<m>\\d\\d)", "on 2024-05", .{ 3, 10 });
    try expectFind("(?'x'a)b", "ab", .{ 0, 2 });
    try expectFind("()", "a", .{ 0, 0 });
    try expectFind("a()b", "ab", .{ 0, 2 });
    try expectFind("((((a))))", "a", .{ 0, 1 });
}

test "inline flags" {
    try expectFind("(?i)abc", "xABC", .{ 1, 4 });
    try expectFind("a(?i)b", "aB", .{ 0, 2 });
    try expectFind("a(?i)b", "AB", null);
    try expectFind("(?i:a)b", "Ab", .{ 0, 2 });
    try expectFind("(?i:a)b", "AB", null);
    try expectFind("(a(?i)b)c", "aBc", .{ 0, 3 });
    try expectFind("(a(?i)b)c", "aBC", null);
    try expectFind("(?i)a|b", "B", .{ 0, 1 });
    try expectFindAt("(?-i)a", .{ .case_insensitive = true }, "A", 0, null);
    try expectFindAt("(?i-s:a.)", .{ .dot_all = true }, "A\nAb", 0, .{ 2, 4 });
    try expectFind("(?ims)^A.$", "x\na\n", .{ 2, 4 });
}

test "alternation" {
    try expectFind("cat|dog", "hotdog", .{ 3, 6 });
    try expectFind("a|", "b", .{ 0, 0 });
    try expectFind("|a", "a", .{ 0, 0 });
    try expectFind("x(a|b|c)y", "xcy", .{ 0, 3 });
}

test "leftmost-first semantics" {
    try expectFind("a|ab", "ab", .{ 0, 1 });
    try expectFind("ab|a", "ab", .{ 0, 2 });
    try expectFind("(a+?)b", "aaab", .{ 0, 4 });
    try expectFind("b|ab", "ab", .{ 0, 2 });
    try expectFind("(a|ab)(c|bcd)", "abcd", .{ 0, 4 });
    try expectFind("(?:a|ab)c", "abc", .{ 0, 3 });
    try expectFind("samwise|sam", "samwise", .{ 0, 7 });
    try expectFind("sam|samwise", "samwise", .{ 0, 3 });
}

test "greedy and lazy quantifiers" {
    try expectFind("a*", "aaa", .{ 0, 3 });
    try expectFind("a*?", "aaa", .{ 0, 0 });
    try expectFind("a+", "baaa", .{ 1, 4 });
    try expectFind("a+?", "baaa", .{ 1, 2 });
    try expectFind("a?", "a", .{ 0, 1 });
    try expectFind("a??", "a", .{ 0, 0 });
    try expectFind("a??b", "ab", .{ 0, 2 });
    try expectFind("a{2}", "aaaa", .{ 0, 2 });
    try expectFind("a{2,}", "aaaa", .{ 0, 4 });
    try expectFind("a{2,3}", "aaaa", .{ 0, 3 });
    try expectFind("a{2,3}?", "aaaa", .{ 0, 2 });
    try expectFind("a{2,}?", "aaaa", .{ 0, 2 });
    try expectFind("a{0}b", "ab", .{ 1, 2 });
    try expectFind("a{3}", "aa", null);
    try expectFind("a{ 1, 2 }b", "aaab", .{ 1, 4 });
    try expectFind("a{ }", "a{ }", .{ 0, 4 });
    try expectFind("<.+>", "<a><b>", .{ 0, 6 });
    try expectFind("<.+?>", "<a><b>", .{ 0, 3 });
    try expectFind("<.*?>x", "<a><b>x", .{ 0, 7 });
    try expectFind("(ab)*?c", "ababc", .{ 0, 5 });
    try expectFind("\\d{1,3}?\\d", "12345", .{ 0, 2 });
}

test "case-insensitive literals and classes" {
    const ci: Options = .{ .case_insensitive = true };
    try expectFindAt("HeLLo", ci, "say hello", 0, .{ 4, 9 });
    try expectFindAt("hello", ci, "HELLO", 0, .{ 0, 5 });
    try expectFindAt("[a-c]+", ci, "xABCd", 0, .{ 1, 4 });
    try expectFindAt("[^a]", ci, "Ab", 0, .{ 1, 2 });
    try expectFindAt("[[:upper:]]+", ci, "abC1", 0, .{ 0, 3 });
    try expectFindAt("\\w+", ci, "  Zz", 0, .{ 2, 4 });
    try expectFindAt("é", ci, "É", 0, .{ 0, 2 });
    try expectFindAt("straße", ci, "STRAßE", 0, .{ 0, 7 });
    try expectFindAt("[à-å]", ci, "Ä", 0, .{ 0, 2 });
    try expectFindAt("σ", ci, "Σ", 0, .{ 0, 2 });
    for ([_][]const u8{ "σ", "ς", "Σ", "[σ]", "[Σ]", "[ς]" }) |p| for ([_][]const u8{ "σ", "ς", "Σ" }) |h| try expectFindAt(p, ci, h, 0, .{ 0, 2 });
    try expectFindAt("άέήίόύώϊϋ", ci, "ΆΈΉΊΌΎΏΪΫ", 0, .{ 0, 18 });
    try expectFindAt("ΆΈΉΊΌΎΏΪΫ", ci, "άέήίόύώϊϋ", 0, .{ 0, 18 });
    try expectFindAt("ж", ci, "Ж", 0, .{ 0, 2 });
    try expectFindAt("foo\\d", ci, "xFOO1", 0, .{ 1, 5 });
    try expectFindAt("12-ab", ci, "12-AB", 0, .{ 0, 5 });
}

test "UTF-8 units" {
    try expectFind(".", "é", .{ 0, 2 });
    try expectFind("^.$", "é", .{ 0, 2 });
    try expectFind("^..$", "é", null);
    try expectFind("a.b", "a€b", .{ 0, 5 });
    try expectFind(".", "\u{1F600}", .{ 0, 4 });
    try expectFind("[é-ë]", "aê", .{ 1, 3 });
    try expectFind("[é-ë]", "aè", null);
    try expectFind("[^a]", "é", .{ 0, 2 });
    try expectFind("é+", "ééx", .{ 0, 4 });
    try expectFind("[\\x{263A}]", "\u{263A}", .{ 0, 3 });
    // Invalid bytes are single units that `.` and negated classes match.
    try expectFind(".", "\xff", .{ 0, 1 });
    try expectFind("[^a]", "\xff", .{ 0, 1 });
    try expectFind("a.b", "a\xc3b", .{ 0, 3 });
    try expectFind("\\w", "\xc3\xa9", .{ 0, 2 });
    try expectFind("\\w+", " 中文 ", .{ 1, 7 });
    try expectFind("\\bend\\b", "éend end", .{ 6, 9 });
    try expectFind("\\W", "é\u{3002}", .{ 2, 5 });
    try expectFind("\\s", "a\u{3000}", .{ 1, 4 });
    try expectFind("\\d", "\u{0663}", .{ 0, 2 });
    try expectFind("[a-z]", "\xe2\x82a", .{ 2, 3 });
}

test "find iterates all matches" {
    try expectAll("\\d+", "a1b22c333", &.{ .{ 1, 2 }, .{ 3, 5 }, .{ 6, 9 } });
    try expectAll("foo", "foofoo foo", &.{ .{ 0, 3 }, .{ 3, 6 }, .{ 7, 10 } });
    try expectAll("x*", "aé", &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 3, 3 } });
    try expectAll("a*", "baaa", &.{ .{ 0, 0 }, .{ 1, 4 } });
    try expectAll("a*", "aab", &.{ .{ 0, 2 }, .{ 3, 3 } });
    try expectAll("", "ab", &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 } });
    try expectAll("\\b", "ab cd", &.{ .{ 0, 0 }, .{ 2, 2 }, .{ 3, 3 }, .{ 5, 5 } });
    try expectAll("(?m)^", "a\nb\n", &.{ .{ 0, 0 }, .{ 2, 2 }, .{ 4, 4 } });
    try expectAll("z", "abc", &.{});
}

test "literal detection" {
    const gpa = testing.allocator;
    const Case = struct { pattern: []const u8, opts: Options = .{}, lit: ?[]const u8, ci: bool = false };
    const cases = [_]Case{
        .{ .pattern = "hello", .lit = "hello" },
        .{ .pattern = "hello\\.world", .lit = "hello.world" },
        .{ .pattern = "(?:ab)c", .lit = "abc" },
        .{ .pattern = "héllo", .lit = "héllo" },
        .{ .pattern = "", .lit = "" },
        .{ .pattern = "a.b", .lit = null },
        .{ .pattern = "^abc", .lit = null },
        .{ .pattern = "ab|cd", .lit = null },
        .{ .pattern = "ab+", .lit = null },
        .{ .pattern = "HeLLo", .opts = .{ .case_insensitive = true }, .lit = "HeLLo", .ci = true },
        .{ .pattern = "(?i)foo-1", .lit = "foo-1", .ci = true },
        .{ .pattern = "(?i)123", .lit = "123" },
        .{ .pattern = "héllo", .opts = .{ .case_insensitive = true }, .lit = null },
        .{ .pattern = "a(?i)b", .lit = null },
    };
    for (cases) |c| {
        var re = try Regex.compile(gpa, c.pattern, c.opts);
        defer re.deinit(gpa);
        if (c.lit) |want| {
            try testing.expectEqualStrings(want, re.literal() orelse return error.TestUnexpectedResult);
            try testing.expectEqual(c.ci, re.literalIgnoresCase());
        } else try testing.expectEqual(null, re.literal());
    }
}

test "required prefix and first-byte acceleration" {
    const gpa = testing.allocator;
    {
        var re = try Regex.compile(gpa, "\\bfoo\\d+", .{});
        defer re.deinit(gpa);
        try testing.expectEqualStrings("foo", re.prefix);
        try testing.expect(!re.prefix_ci);
    }
    {
        var re = try Regex.compile(gpa, "(?i)foo\\d", .{});
        defer re.deinit(gpa);
        try testing.expectEqualStrings("foo", re.prefix);
        try testing.expect(re.prefix_ci);
    }
    {
        var re = try Regex.compile(gpa, "[xy]z|q", .{});
        defer re.deinit(gpa);
        try testing.expect(re.has_first and re.isFirst('x') and re.isFirst('q') and !re.isFirst('z'));
    }
    {
        var re = try Regex.compile(gpa, "a*", .{});
        defer re.deinit(gpa);
        try testing.expect(!re.has_first);
    }
    try expectFind("\\bfoo\\d+", "foo food foo12 x", .{ 9, 14 });
    try expectFind("fooa|foob", "fooc foob", .{ 5, 9 });
    try expectFind("[xy]z", "aaaayyz", .{ 5, 7 });
    try expectFind("[é-ë]z", "èzêz", .{ 3, 6 });
    // A long haystack with the needle at the end.
    var buf: [10_000]u8 = undefined;
    @memset(&buf, 'f');
    @memcpy(buf[buf.len - 5 ..], "foo42");
    try expectFind("foo\\d+", &buf, .{ buf.len - 5, buf.len });
    try expectFind("o4", &buf, .{ buf.len - 3, buf.len - 1 });
}

test "pathological patterns stay linear" {
    const gpa = testing.allocator;
    const hay = try gpa.alloc(u8, 30_000);
    defer gpa.free(hay);
    @memset(hay, 'a');
    try expectFind("(a*)*b", hay, null);
    try expectFind("(a|a)*c", hay, null);
    try expectFind("(a|aa)+$", hay, .{ 0, hay.len });
    try expectFind("(x+x+)+y", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", null);
    try expectFind("(?:a?){30}a{30}", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .{ 0, 30 });
    try expectFind("(a*)*", "b", .{ 0, 0 });
    try expectFind("(a?)*?b", "aab", .{ 0, 3 });
}

test "invalid patterns" {
    try expectInvalid("(abc", "unclosed group");
    try expectInvalid("abc)", "unmatched ')'");
    try expectInvalid("[abc", "unclosed character class");
    try expectInvalid("[]", "unclosed character class");
    try expectInvalid("[z-a]", "invalid range in character class");
    try expectInvalid("[a-\\d]", "invalid range in character class");
    try expectInvalid("[[:bogus:]]", "unknown POSIX class");
    try expectInvalid("(?=x)", "look-around is not supported");
    try expectInvalid("(?!x)", "look-around is not supported");
    try expectInvalid("(?<=x)", "look-around is not supported");
    try expectInvalid("(?<!x)", "look-around is not supported");
    try expectInvalid("(a)\\1", "backreferences are not supported");
    try expectInvalid("\\k<a>", "backreferences are not supported");
    try expectInvalid("(?P=a)", "backreferences are not supported");
    try expectInvalid("*a", "repetition operator missing expression");
    try expectInvalid("a|+", "repetition operator missing expression");
    try expectInvalid("{2}", "repetition operator missing expression");
    try expectInvalid("a**", "nested quantifier; wrap the operand in a group");
    try expectInvalid("a++", "possessive quantifiers are not supported");
    try expectInvalid("a{3,2}", "invalid repetition range");
    try expectInvalid("a{1000000}", "repetition count too large");
    try expectInvalid("(?:a{1000}){1000}", "pattern too large");
    try expectInvalid("\\", "trailing backslash");
    try expectInvalid("\\q", "unrecognized escape");
    try expectInvalid("\\p{L}", "Unicode property classes are not supported");
    try expectInvalid("\\x{110000}", "invalid Unicode code point");
    try expectInvalid("\\xZ1", "invalid hex escape");
    try expectInvalid("(?z)", "unsupported group flag");
    try expectInvalid("(?)", "empty flag group");
    try expectInvalid("(?i-)", "missing flag after '-'");
    try expectInvalid("(?>a)", "atomic groups are not supported");
    try expectInvalid("(?<1a>x)", "invalid group name");
    try expectInvalid("[\\b]", "assertions are not allowed in a class");
    try expectInvalid(&@as([300]u8, @splat('(')), "pattern nested too deeply");

    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidPattern, Regex.compileDiag(testing.allocator, "ab(?=c)", .{}, &diag));
    try testing.expectEqual(2, diag.pos);
}

test "empty repetitions compile to nothing" {
    try expectFind("(){100000}", "a", .{ 0, 0 });
    try expectFind("(?:(){1000}){1000}x", "ax", .{ 1, 2 });
    try expectFind("\\b+a", "a", .{ 0, 1 });
}

test "forbid_newline filters parsed AST" {
    const gpa = testing.allocator;
    const no_nl: Options = .{ .forbid_newline = true };

    // Negated and multi-member classes work and never match `\n`.
    try expectFindAt("foo[^\\n]*bar", no_nl, "foo\nbar\nfoo bar", 0, .{ 8, 15 });
    try expectFindAt("[\\n ]foo", no_nl, "foo\nfoo\n foo", 0, .{ 8, 12 });
    try expectFindAt("[\\x09-\\x0b]", no_nl, "a\nb\tc", 0, .{ 3, 4 });
    try expectFindAt("[\\t-\\r]", no_nl, "a\nb\rc", 0, .{ 3, 4 });
    try expectFindAt("[\\n- ]", no_nl, "a\nb c", 0, .{ 3, 4 });
    try expectFindAt("[\\t-\\n]", no_nl, "a\nb\tc", 0, .{ 3, 4 });
    try expectFindAt("[^a][^b]", no_nl, "a\nb\ncd", 0, .{ 4, 6 });
    try expectFindAt("foo\\s+bar", no_nl, "foo\nbar\nfoo bar", 0, .{ 8, 15 });
    try expectFindAt("foo\\W+bar", no_nl, "foo\nbar\nfoo bar", 0, .{ 8, 15 });
    try expectFindAt("foo[^a]*bar", no_nl, "foo\nbar\nfoo bar", 0, .{ 8, 15 });
    try expectFindAt("[[:space:]]", no_nl, "a\nb c", 0, .{ 3, 4 });
    try expectFindAt("[[\\n]a]", no_nl, "\na", 0, .{ 1, 2 });
    try expectFindAt("[a-z--[\\n]]", no_nl, "\nz", 0, .{ 1, 2 });
    try expectFindAt("[\\n\\u{00E9}]", no_nl, "\n\u{00E9}", 0, .{ 1, 3 });
    // Inline (?s) still cannot cross a line break when forbid_newline is set.
    try expectFindAt("(?s)foo.bar", no_nl, "foo\nbar\nfoo bar", 0, .{ 8, 15 });
    // Escaped backslash + n and zero-count repetitions are accepted.
    try expectFindAt("\\\\n", no_nl, "a\\nb", 0, .{ 1, 3 });
    try expectFindAt("[\\\\n]", no_nl, "x\\y", 0, .{ 1, 2 });
    try expectFindAt("foo\\n{0}bar", no_nl, "foobar", 0, .{ 0, 6 });
    try expectFindAt("foo[\\n]{0}bar", no_nl, "foobar", 0, .{ 0, 6 });
    // Already-empty classes stay accepted and match nothing.
    try expectFindAt("[a&&[\\n]]", no_nl, "a\n", 0, null);
    try expectFindAt("[\\n--\\n]", no_nl, "\n", 0, null);
    // Alternation with a multi-member class works.
    try expectFindAt("foo|[\\n ]", no_nl, "\n ", 0, .{ 1, 2 });

    // First-byte accelerator omits `\n` after stripping.
    {
        var re = try Regex.compile(gpa, "[\\n ]foo", no_nl);
        defer re.deinit(gpa);
        try testing.expect(re.has_first and re.isFirst(' ') and !re.isFirst('\n'));
    }

    // Literal `\n` (in any escape form) and newline-only classes are refused.
    for ([_][]const u8{
        "\\n",
        "\n",
        "foo\\nbar",
        "\\x0a",
        "\\x0A",
        "\\x{a}",
        "\\u000a",
        "\\u{a}",
        "\\U0000000a",
        "\\\\\\n",
        "foo|\\n",
        "foo|[\\n]",
        "(\\n)",
        "foo\\n?",
        "foo\\n*",
        "[\\n]",
        "[\\n\\n]",
        "[\\n-\\n]",
        "[\\x0a]",
        "[\\u{a}]",
        "[[\\n]]",
        "[[:space:]&&\\n]",
        "[^\\x00-\\x09\\x0b-\\U0010ffff]",
        "[^\\x00-\\x09\\x0b-\\u{D7FF}\\u{E000}-\\U0010FFFF]",
    }) |pat| {
        var diag: Diagnostic = .{};
        try testing.expectError(error.InvalidPattern, Regex.compileDiag(gpa, pat, no_nl, &diag));
        try testing.expect(diag.newline_not_allowed);
    }

    // Syntax errors take precedence over newline rejection.
    for ([_]struct { []const u8, []const u8 }{
        .{ "[\\n", "unclosed character class" },
        .{ "(\\n", "unclosed group" },
        .{ "\\n(", "unclosed group" },
        .{ "(?=\\n)", "look-around is not supported" },
    }) |tc| {
        var diag: Diagnostic = .{};
        try testing.expectError(error.InvalidPattern, Regex.compileDiag(gpa, tc[0], no_nl, &diag));
        try testing.expect(!diag.newline_not_allowed);
        try testing.expectEqualStrings(tc[1], diag.msg);
    }
}

test "forbid_newline with crlf filters CR and flags CR-only patterns" {
    const gpa = testing.allocator;
    const crlf_no_nl: Options = .{ .multiline = true, .crlf = true, .forbid_newline = true };
    const lf_no_nl: Options = .{ .multiline = true, .crlf = false, .forbid_newline = true };

    // Under crlf + forbid_newline, wider classes and `.` (even with (?s)) strip both `\n` and `\r`.
    try expectFindAt("[\\r ]", crlf_no_nl, "a\r\nb c", 0, .{ 4, 5 });
    try expectFindAt("[\\r\\n ]", crlf_no_nl, "a\r\nb c", 0, .{ 4, 5 });
    try expectFindAt("[\\t-\\r]", crlf_no_nl, "a\r\n\tb", 0, .{ 3, 4 });
    try expectFindAt("[\\x0a-\\x0d]", crlf_no_nl, "a\r\n\x0bb", 0, .{ 3, 4 });
    try expectFindAt("foo[^\\n]*", crlf_no_nl, "foo\r\nbar", 0, .{ 0, 3 });
    try expectFindAt("foo\\s", crlf_no_nl, "foo\r\nfoo\rbar", 0, null);
    try expectFindAt("foo.", crlf_no_nl, "foo\r\nfoo\rbar", 0, null);
    try expectFindAt("(?s)foo.", crlf_no_nl, "foo\r\nfoo\rbar", 0, null);
    try expectFindAt("foo$", crlf_no_nl, "foo\r\nbar", 0, .{ 0, 3 });
    try expectFindAt("foo$", crlf_no_nl, "foo\rbar\n", 0, .{ 0, 3 });
    try expectFindAt("^bar", crlf_no_nl, "foo\rbar\n", 0, .{ 4, 7 });
    // Zero-count repetitions, escaped `\r`, and already-empty classes are accepted.
    try expectFindAt("\\r{0}foo", crlf_no_nl, "foo\r\n", 0, .{ 0, 3 });
    try expectFindAt("[\\r]{0}foo", crlf_no_nl, "foo\r\n", 0, .{ 0, 3 });
    try expectFindAt("\\\\r", crlf_no_nl, "a\\rb", 0, .{ 1, 3 });
    try expectFindAt("[a&&[\\r]]", crlf_no_nl, "a\r", 0, null);
    try expectFindAt("[\\r--\\r]", crlf_no_nl, "\r", 0, null);

    // First-byte accelerator omits `\r` after stripping.
    {
        var re = try Regex.compile(gpa, "[\\r ]foo", crlf_no_nl);
        defer re.deinit(gpa);
        try testing.expect(re.has_first and re.isFirst(' ') and !re.isFirst('\r'));
    }

    // Literal `\r` and CR-only classes fail with cr_not_allowed so grep can retry without crlf.
    for ([_][]const u8{
        "\\r",
        "\r",
        "\\r$",
        "foo\\r",
        "\\x0d",
        "\\x0D",
        "\\x{d}",
        "\\u000d",
        "\\u{d}",
        "\\U0000000d",
        "\\\\\\r",
        "foo|\\r",
        "\\r?",
        "\\r*",
        "[\\r]",
        "[\\r\\r]",
        "[\\r-\\r]",
        "[\\x0d]",
        "[[\\r]]",
        "[[:space:]&&\\r]",
        "[^\\x00-\\x0c\\x0e-\\U0010ffff]",
        "[\\r\\n]\\r",
        "foo\\r[\\r\\n]",
    }) |pat| {
        var diag: Diagnostic = .{};
        try testing.expectError(error.InvalidPattern, Regex.compileDiag(gpa, pat, crlf_no_nl, &diag));
        try testing.expect(diag.cr_not_allowed);
        try testing.expect(!diag.newline_not_allowed);
    }

    // Classes with only `\n` and `\r` fail with newline_not_allowed (not retried by QC).
    for ([_][]const u8{
        "[\\r\\n]",
        "[\\n\\r]",
        "[^\\x00-\\x09\\x0b-\\x0c\\x0e-\\U0010ffff]",
    }) |pat| {
        var diag: Diagnostic = .{};
        try testing.expectError(error.InvalidPattern, Regex.compileDiag(gpa, pat, crlf_no_nl, &diag));
        try testing.expect(diag.newline_not_allowed);
        try testing.expect(!diag.cr_not_allowed);
    }

    // Syntax errors take precedence over CR rejection.
    for ([_]struct { []const u8, []const u8 }{
        .{ "[\\r", "unclosed character class" },
        .{ "(?=\\r)", "look-around is not supported" },
    }) |tc| {
        var diag: Diagnostic = .{};
        try testing.expectError(error.InvalidPattern, Regex.compileDiag(gpa, tc[0], crlf_no_nl, &diag));
        try testing.expect(!diag.cr_not_allowed and !diag.newline_not_allowed);
        try testing.expectEqualStrings(tc[1], diag.msg);
    }

    // On retry with crlf=false, `\r` is an ordinary character while `\n` stays forbidden.
    try expectFindAt("\\r$", lf_no_nl, "foo\r\nbar\n", 0, .{ 3, 4 });
    try expectFindAt("\\r$", lf_no_nl, "foo\rbar\nbaz\r", 0, .{ 11, 12 });
    try expectFindAt("foo\\r", lf_no_nl, "foo\r\n", 0, .{ 0, 4 });
    try expectFindAt("[\\r]", lf_no_nl, "foo\r\n", 0, .{ 3, 4 });
    try expectFindAt("foo\\rbar", lf_no_nl, "foo\rbar\n", 0, .{ 0, 7 });
    try expectFindAt("(?s)foo.", lf_no_nl, "foo\r\n", 0, .{ 0, 4 });
    {
        var diag: Diagnostic = .{};
        try testing.expectError(error.InvalidPattern, Regex.compileDiag(gpa, "foo\\r\\nbar", lf_no_nl, &diag));
        try testing.expect(diag.newline_not_allowed);
    }
}

test "needs_multiline tracks whether ripgrep -U uses the multiline searcher" {
    const gpa = testing.allocator;
    const single: Options = .{ .multiline = true, .crlf = true, .forbid_newline = true };
    const multi: Options = .{ .multiline = true, .dot_all = true, .crlf = true, .forbid_newline = false };

    for ([_][]const u8{ "foo", "foo.", "(?s)foo.", "[\\n ]", "[^\\r]", "\\bfoo\\b" }) |pat| {
        var re = try Regex.compile(gpa, pat, single);
        defer re.deinit(gpa);
        try testing.expect(!re.needs_multiline);
    }
    for ([_][]const u8{ "foo", "foo\\d+", "[a-z]+", "\\bfoo\\b", "(?-s)foo.bar", "foo\\r", "a\\n{0}b" }) |pat| {
        var re = try Regex.compile(gpa, pat, multi);
        defer re.deinit(gpa);
        try testing.expect(!re.needs_multiline);
    }
    for ([_][]const u8{ "foo\\nbar", "foo.bar", "foo\\sbar", "[\\x09-\\x0b]", "[^x]", "a|b\\nc", "^foo", "foo$", "\\Afoo", "foo\\z" }) |pat| {
        var re = try Regex.compile(gpa, pat, multi);
        defer re.deinit(gpa);
        try testing.expect(re.needs_multiline);
    }
}

test "matcher is shareable across threads" {
    const gpa = testing.allocator;
    var re = try Regex.compile(gpa, "(\\w+)@(\\w+)\\.com", .{});
    defer re.deinit(gpa);
    const Worker = struct {
        fn run(rx: *const Regex, ok: *bool) void {
            var m = rx.matcher(std.heap.page_allocator) catch return;
            defer m.deinit();
            var all = true;
            for (0..200) |_| {
                const got = m.find("mail bob@example.com now", 0) orelse {
                    all = false;
                    break;
                };
                all = all and got.start == 5 and got.end == 20;
            }
            ok.* = all;
        }
    };
    var oks: [4]bool = @splat(false);
    var threads: [4]std.Thread = undefined;
    for (&threads, &oks) |*t, *ok| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &re, ok });
    for (threads) |t| t.join();
    for (oks) |ok| try testing.expect(ok);
}
