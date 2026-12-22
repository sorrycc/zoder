// Copied from oi dafb92a, MIT (see THIRD_PARTY_NOTICES.md).
//! Line diffs for approval prompts and edit previews.
//!
//! Lines are interned to integer ids and compared with Myers' O(ND)
//! algorithm in its linear-space "middle snake" form, after trimming the
//! common prefix and suffix at every level. A shared work budget bounds
//! the search: when two inputs are too different to diff cheaply, the
//! remaining region is reported as one whole replacement instead, so a
//! pathological pair of files never stalls the caller.
//!
//! Output follows `diff -u`: `---`/`+++` headers, `@@ -l,n +l,n @@` hunk
//! headers, ' '/'-'/'+' lines and "\ No newline at end of file" markers.
//! A line keeps its terminator for comparison, so "\r\n" endings and a
//! missing final newline both count as differences.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Unchanged lines shown around each change; hunks closer than
    /// `2 * context` lines apart are merged, as `diff -u` does.
    context: usize = 3,
    /// Cap on output lines (headers included); 0 means no cap.
    max_lines: usize = 400,
    /// File name for the `--- a/<path>` / `+++ b/<path>` header; no header when empty.
    path: []const u8 = "",
    /// False when the file is being created: the old header becomes `/dev/null`.
    old_exists: bool = true,
    /// False when the file is being deleted: the new header becomes `/dev/null`.
    new_exists: bool = true,
};

pub const Stats = struct { added: usize, removed: usize };

pub const Unified = struct {
    text: []const u8,
    stats: Stats,
    truncated: bool,

    pub fn deinit(self: Unified, a: Allocator) void {
        a.free(self.text);
    }
};

/// Work units (diagonal probes plus snake steps) a single diff may spend
/// before the unresolved region falls back to a whole replacement. Enough
/// for thousands of scattered edits in a 10k-line file.
const work_budget: usize = 40_000_000;

/// Unified diff of `old` -> `new`. Identical inputs give text "" and zero
/// stats. The caller owns `text` (free with `deinit`).
pub fn unified(a: Allocator, old: []const u8, new: []const u8, opts: Options) !Unified {
    if (std.mem.eql(u8, old, new)) return .{ .text = try a.dupe(u8, ""), .stats = .{ .added = 0, .removed = 0 }, .truncated = false };
    var script = try Script.compute(a, old, new);
    defer script.deinit(a);
    const st = script.stats();
    if (st.added == 0 and st.removed == 0) return .{ .text = try a.dupe(u8, ""), .stats = st, .truncated = false };

    var out: Output = .{ .max_lines = opts.max_lines };
    errdefer out.buf.deinit(a);
    if (opts.path.len > 0) {
        if (opts.old_exists) try out.line(a, "--- a/{s}", .{opts.path}) else try out.line(a, "--- /dev/null", .{});
        if (opts.new_exists) try out.line(a, "+++ b/{s}", .{opts.path}) else try out.line(a, "+++ /dev/null", .{});
    }
    try writeHunks(a, &out, &script, opts.context);
    const truncated = out.dropped > 0;
    if (truncated) try out.buf.print(a, "… {d} more lines\n", .{out.dropped});
    return .{ .text = try out.buf.toOwnedSlice(a), .stats = st, .truncated = truncated };
}

/// Added/removed line counts of `old` -> `new`, without formatting.
pub fn stats(a: Allocator, old: []const u8, new: []const u8) !Stats {
    if (std.mem.eql(u8, old, new)) return .{ .added = 0, .removed = 0 };
    var script = try Script.compute(a, old, new);
    defer script.deinit(a);
    return script.stats();
}

// ---- edit script ------------------------------------------------------------

/// The diff as two change maps: `del[i]` marks old line i removed and
/// `ins[j]` marks new line j inserted; everything else is matched in order.
const Script = struct {
    old: []const []const u8,
    new: []const []const u8,
    del: []bool,
    ins: []bool,

    fn compute(a: Allocator, old_text: []const u8, new_text: []const u8) !Script {
        const old = try splitLines(a, old_text);
        errdefer a.free(old);
        const new = try splitLines(a, new_text);
        errdefer a.free(new);
        const del = try a.alloc(bool, old.len);
        errdefer a.free(del);
        @memset(del, false);
        const ins = try a.alloc(bool, new.len);
        errdefer a.free(ins);
        @memset(ins, false);

        // Trim common prefix and suffix lines before interning or sizing Myers buffers.
        var pre: usize = 0;
        const min_len = @min(old.len, new.len);
        while (pre < min_len and std.mem.eql(u8, old[pre], new[pre])) pre += 1;
        var suf: usize = 0;
        while (pre + suf < min_len and std.mem.eql(u8, old[old.len - 1 - suf], new[new.len - 1 - suf])) suf += 1;

        const old_mid = old[pre .. old.len - suf];
        const new_mid = new[pre .. new.len - suf];
        if (old_mid.len == 0 and new_mid.len == 0) {
            return .{ .old = old, .new = new, .del = del, .ins = ins };
        }
        if (old_mid.len == 0) {
            @memset(ins[pre .. pre + new_mid.len], true);
            return .{ .old = old, .new = new, .del = del, .ins = ins };
        }
        if (new_mid.len == 0) {
            @memset(del[pre .. pre + old_mid.len], true);
            return .{ .old = old, .new = new, .del = del, .ins = ins };
        }

        // Intern only the changed middle span so localized edits in huge files are O(changed).
        var ids: std.StringHashMapUnmanaged(u32) = .empty;
        defer ids.deinit(a);
        const old_ids = try a.alloc(u32, old_mid.len);
        defer a.free(old_ids);
        const new_ids = try a.alloc(u32, new_mid.len);
        defer a.free(new_ids);
        for (old_mid, old_ids) |l, *id| id.* = try intern(a, &ids, l);
        for (new_mid, new_ids) |l, *id| id.* = try intern(a, &ids, l);

        var m: Myers = .{
            .a = old_ids,
            .b = new_ids,
            .del = del[pre .. pre + old_mid.len],
            .ins = ins[pre .. pre + new_mid.len],
            .budget = work_budget,
        };
        const max_d = (old_mid.len + new_mid.len + 1) / 2 + 1;
        m.v1 = try a.alloc(isize, 2 * max_d + 2);
        defer a.free(m.v1);
        m.v2 = try a.alloc(isize, 2 * max_d + 2);
        defer a.free(m.v2);
        m.diff(0, old_mid.len, 0, new_mid.len);
        return .{ .old = old, .new = new, .del = del, .ins = ins };
    }

    fn deinit(s: *Script, a: Allocator) void {
        a.free(s.old);
        a.free(s.new);
        a.free(s.del);
        a.free(s.ins);
    }

    fn stats(s: *const Script) Stats {
        return .{ .added = std.mem.count(bool, s.ins, &.{true}), .removed = std.mem.count(bool, s.del, &.{true}) };
    }
};

fn intern(a: Allocator, ids: *std.StringHashMapUnmanaged(u32), line: []const u8) !u32 {
    const gop = try ids.getOrPut(a, line);
    if (!gop.found_existing) gop.value_ptr.* = @intCast(ids.count() - 1);
    return gop.value_ptr.*;
}

/// Lines of `s`, each keeping its '\n'; the last one may lack it.
fn splitLines(a: Allocator, s: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(a);
    try lines.ensureTotalCapacity(a, std.mem.countScalar(u8, s, '\n') + 1);
    var start: usize = 0;
    while (start < s.len) {
        const end = if (std.mem.findScalarPos(u8, s, start, '\n')) |i| i + 1 else s.len;
        lines.appendAssumeCapacity(s[start..end]);
        start = end;
    }
    return lines.toOwnedSlice(a);
}

/// Myers' bisection (linear space), recursing on both halves of the
/// middle snake. `v1`/`v2` are sized for the top-level problem and reused
/// by every sub-problem, which runs strictly after its parent's search.
const Myers = struct {
    a: []const u32,
    b: []const u32,
    del: []bool,
    ins: []bool,
    v1: []isize = &.{},
    v2: []isize = &.{},
    budget: usize,

    fn diff(m: *Myers, a_lo0: usize, a_hi0: usize, b_lo0: usize, b_hi0: usize) void {
        var a_lo = a_lo0;
        var a_hi = a_hi0;
        var b_lo = b_lo0;
        var b_hi = b_hi0;
        while (a_lo < a_hi and b_lo < b_hi and m.a[a_lo] == m.b[b_lo]) : ({
            a_lo += 1;
            b_lo += 1;
        }) {}
        while (a_lo < a_hi and b_lo < b_hi and m.a[a_hi - 1] == m.b[b_hi - 1]) : ({
            a_hi -= 1;
            b_hi -= 1;
        }) {}
        if (a_lo == a_hi or b_lo == b_hi) return m.replace(a_lo, a_hi, b_lo, b_hi);

        const split = m.bisect(a_lo, a_hi, b_lo, b_hi) orelse return m.replace(a_lo, a_hi, b_lo, b_hi);
        // A split that does not shrink the problem would recurse forever.
        if ((split.x == a_lo and split.y == b_lo) or (split.x == a_hi and split.y == b_hi))
            return m.replace(a_lo, a_hi, b_lo, b_hi);
        m.diff(a_lo, split.x, b_lo, split.y);
        m.diff(split.x, a_hi, split.y, b_hi);
    }

    fn replace(m: *Myers, a_lo: usize, a_hi: usize, b_lo: usize, b_hi: usize) void {
        @memset(m.del[a_lo..a_hi], true);
        @memset(m.ins[b_lo..b_hi], true);
    }

    fn spend(m: *Myers, n: usize) bool {
        if (m.budget < n) {
            m.budget = 0;
            return false;
        }
        m.budget -= n;
        return true;
    }

    /// The point where a forward and a backward D-path meet, or null when
    /// the work budget runs out (or, defensively, no overlap is found).
    fn bisect(m: *Myers, a_lo: usize, a_hi: usize, b_lo: usize, b_hi: usize) ?struct { x: usize, y: usize } {
        const a = m.a[a_lo..a_hi];
        const b = m.b[b_lo..b_hi];
        const n: isize = @intCast(a.len);
        const mm: isize = @intCast(b.len);
        const max_d: isize = @divTrunc(n + mm + 1, 2);
        const off = max_d;
        const v_len = 2 * max_d;
        const v1 = m.v1[0..@intCast(v_len + 2)];
        const v2 = m.v2[0..@intCast(v_len + 2)];
        @memset(v1, -1);
        @memset(v2, -1);
        v1[@intCast(off + 1)] = 0;
        v2[@intCast(off + 1)] = 0;
        const delta = n - mm;
        const front = @mod(delta, 2) != 0;
        // Diagonals that ran off the grid are trimmed from later passes.
        var k1start: isize = 0;
        var k1end: isize = 0;
        var k2start: isize = 0;
        var k2end: isize = 0;

        var d: isize = 0;
        while (d < max_d) : (d += 1) {
            if (!m.spend(@intCast(2 * d + 2))) return null;
            var k1 = -d + k1start;
            while (k1 <= d - k1end) : (k1 += 2) {
                const k1o: usize = @intCast(off + k1);
                var x1: isize = if (k1 == -d or (k1 != d and v1[k1o - 1] < v1[k1o + 1])) v1[k1o + 1] else v1[k1o - 1] + 1;
                var y1 = x1 - k1;
                const x_start = x1;
                while (x1 < n and y1 < mm and a[@intCast(x1)] == b[@intCast(y1)]) {
                    x1 += 1;
                    y1 += 1;
                }
                if (!m.spend(@intCast(x1 - x_start))) return null;
                v1[k1o] = x1;
                if (x1 > n) {
                    k1end += 2;
                } else if (y1 > mm) {
                    k1start += 2;
                } else if (front) {
                    const k2o = off + delta - k1;
                    if (k2o >= 0 and k2o < v_len and v2[@intCast(k2o)] != -1) {
                        const x2 = n - v2[@intCast(k2o)];
                        if (x1 >= x2) return .{ .x = a_lo + @as(usize, @intCast(x1)), .y = b_lo + @as(usize, @intCast(y1)) };
                    }
                }
            }
            var k2 = -d + k2start;
            while (k2 <= d - k2end) : (k2 += 2) {
                const k2o: usize = @intCast(off + k2);
                var x2: isize = if (k2 == -d or (k2 != d and v2[k2o - 1] < v2[k2o + 1])) v2[k2o + 1] else v2[k2o - 1] + 1;
                var y2 = x2 - k2;
                const x_start = x2;
                while (x2 < n and y2 < mm and a[@intCast(n - x2 - 1)] == b[@intCast(mm - y2 - 1)]) {
                    x2 += 1;
                    y2 += 1;
                }
                if (!m.spend(@intCast(x2 - x_start))) return null;
                v2[k2o] = x2;
                if (x2 > n) {
                    k2end += 2;
                } else if (y2 > mm) {
                    k2start += 2;
                } else if (!front) {
                    const k1o = off + delta - k2;
                    if (k1o >= 0 and k1o < v_len and v1[@intCast(k1o)] != -1) {
                        const x1 = v1[@intCast(k1o)];
                        const y1 = off + x1 - k1o;
                        if (x1 >= n - x2) return .{ .x = a_lo + @as(usize, @intCast(x1)), .y = b_lo + @as(usize, @intCast(y1)) };
                    }
                }
            }
        }
        return null;
    }
};

// ---- formatting -------------------------------------------------------------

const Output = struct {
    buf: std.ArrayList(u8) = .empty,
    max_lines: usize,
    lines: usize = 0,
    /// Lines counted but not written because of `max_lines`.
    dropped: usize = 0,

    fn room(o: *Output) bool {
        if (o.max_lines > 0 and o.lines >= o.max_lines) {
            o.dropped += 1;
            return false;
        }
        o.lines += 1;
        return true;
    }

    fn line(o: *Output, a: Allocator, comptime fmt: []const u8, args: anytype) !void {
        if (!o.room()) return;
        try o.buf.print(a, fmt ++ "\n", args);
    }

    /// A diff body line; an unterminated source line gets the marker line.
    fn body(o: *Output, a: Allocator, prefix: u8, text: []const u8) !void {
        const terminated = text.len > 0 and text[text.len - 1] == '\n';
        if (o.room()) {
            try o.buf.append(a, prefix);
            try o.buf.appendSlice(a, text);
            if (!terminated) try o.buf.append(a, '\n');
        }
        if (!terminated) try o.line(a, "\\ No newline at end of file", .{});
    }
};

const Kind = enum(u8) { same = ' ', del = '-', ins = '+' };
const Entry = struct { kind: Kind, i: usize, j: usize };

fn writeHunks(a: Allocator, out: *Output, s: *const Script, context: usize) !void {
    // Flatten into one sequence with deletions before insertions in each
    // change block, the order `diff -u` prints them in.
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(a);
    try entries.ensureTotalCapacity(a, s.old.len + s.new.len);
    var i: usize = 0;
    var j: usize = 0;
    while (i < s.old.len or j < s.new.len) {
        if (i < s.old.len and s.del[i]) {
            entries.appendAssumeCapacity(.{ .kind = .del, .i = i, .j = j });
            i += 1;
        } else if (j < s.new.len and s.ins[j]) {
            entries.appendAssumeCapacity(.{ .kind = .ins, .i = i, .j = j });
            j += 1;
        } else {
            entries.appendAssumeCapacity(.{ .kind = .same, .i = i, .j = j });
            i += 1;
            j += 1;
        }
    }
    const es = entries.items;

    var pos: usize = 0;
    while (nextChange(es, pos)) |first| {
        // Extend the hunk while the next change is within 2*context lines.
        var last = first;
        while (nextChange(es, last + 1)) |c| {
            if (c - last - 1 > 2 * context) break;
            last = c;
        }
        const start = first -| context;
        const end = @min(es.len, last + 1 + context);
        var old_n: usize = 0;
        var new_n: usize = 0;
        for (es[start..end]) |e| switch (e.kind) {
            .same => {
                old_n += 1;
                new_n += 1;
            },
            .del => old_n += 1,
            .ins => new_n += 1,
        };
        // An empty side is numbered by the line before it, as in `diff -u`.
        const old_l = es[start].i + @intFromBool(old_n > 0);
        const new_l = es[start].j + @intFromBool(new_n > 0);
        try out.line(a, "@@ -{f} +{f} @@", .{ range(old_l, old_n), range(new_l, new_n) });
        for (es[start..end]) |e| switch (e.kind) {
            .same, .del => try out.body(a, @backingInt(e.kind), s.old[e.i]),
            .ins => try out.body(a, '+', s.new[e.j]),
        };
        pos = end;
    }
}

fn nextChange(es: []const Entry, from: usize) ?usize {
    for (es[@min(from, es.len)..], from..) |e, idx| if (e.kind != .same) return idx;
    return null;
}

const Range = struct {
    start: usize,
    count: usize,

    pub fn format(r: Range, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (r.count == 1) return w.print("{d}", .{r.start});
        try w.print("{d},{d}", .{ r.start, r.count });
    }
};

fn range(start: usize, count: usize) Range {
    return .{ .start = start, .count = count };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn expectDiff(old: []const u8, new: []const u8, opts: Options, want: []const u8) !void {
    const u = try unified(testing.allocator, old, new, opts);
    defer u.deinit(testing.allocator);
    try testing.expectEqualStrings(want, u.text);
}

test "identical inputs" {
    const u = try unified(testing.allocator, "a\nb\n", "a\nb\n", .{ .path = "x" });
    defer u.deinit(testing.allocator);
    try testing.expectEqualStrings("", u.text);
    try testing.expectEqual(Stats{ .added = 0, .removed = 0 }, u.stats);
    try testing.expect(!u.truncated);
    try testing.expectEqual(Stats{ .added = 0, .removed = 0 }, try stats(testing.allocator, "", ""));
}

test "pure insert and delete" {
    try expectDiff("a\nb\nc\n", "a\nb\nX\nc\n", .{},
        \\@@ -1,3 +1,4 @@
        \\ a
        \\ b
        \\+X
        \\ c
        \\
    );
    try expectDiff("a\nb\nX\nc\n", "a\nb\nc\n", .{ .path = "f.txt" },
        \\--- a/f.txt
        \\+++ b/f.txt
        \\@@ -1,4 +1,3 @@
        \\ a
        \\ b
        \\-X
        \\ c
        \\
    );
}

test "middle edits merge into one hunk when contexts touch" {
    const old = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n";
    // Changes at 5 and 11: gap of 5 unchanged lines <= 6, one hunk.
    const near = "1\n2\n3\n4\nfive\n6\n7\n8\n9\n10\neleven\n12\n13\n14\n15\n16\n17\n18\n19\n20\n";
    try expectDiff(old, near, .{},
        \\@@ -2,13 +2,13 @@
        \\ 2
        \\ 3
        \\ 4
        \\-5
        \\+five
        \\ 6
        \\ 7
        \\ 8
        \\ 9
        \\ 10
        \\-11
        \\+eleven
        \\ 12
        \\ 13
        \\ 14
        \\
    );
    // Changes at 3 and 18: far apart, two hunks.
    const far = "1\n2\nthree\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\neighteen\n19\n20\n";
    const u = try unified(testing.allocator, old, far, .{});
    defer u.deinit(testing.allocator);
    try testing.expectEqualStrings(
        \\@@ -1,6 +1,6 @@
        \\ 1
        \\ 2
        \\-3
        \\+three
        \\ 4
        \\ 5
        \\ 6
        \\@@ -15,6 +15,6 @@
        \\ 15
        \\ 16
        \\ 17
        \\-18
        \\+eighteen
        \\ 19
        \\ 20
        \\
    , u.text);
    try testing.expectEqual(Stats{ .added = 2, .removed = 2 }, u.stats);
}

test "edits at start and end" {
    try expectDiff("a\nb\nc\nd\ne\n", "A\nb\nc\nd\nE\n", .{ .context = 1 },
        \\@@ -1,2 +1,2 @@
        \\-a
        \\+A
        \\ b
        \\@@ -4,2 +4,2 @@
        \\ d
        \\-e
        \\+E
        \\
    );
    try expectDiff("b\nc\n", "a\nb\nc\n", .{ .context = 0 },
        \\@@ -0,0 +1 @@
        \\+a
        \\
    );
    try expectDiff("a\nb\nc\n", "a\nb\n", .{ .context = 0 },
        \\@@ -3 +2,0 @@
        \\-c
        \\
    );
}

test "missing trailing newline" {
    try expectDiff("a\nb", "a\nb\n", .{},
        \\@@ -1,2 +1,2 @@
        \\ a
        \\-b
        \\\ No newline at end of file
        \\+b
        \\
    );
    try expectDiff("a\nb\n", "a\nc", .{},
        \\@@ -1,2 +1,2 @@
        \\ a
        \\-b
        \\+c
        \\\ No newline at end of file
        \\
    );
    try expectDiff("x\nsame", "y\nsame", .{},
        \\@@ -1,2 +1,2 @@
        \\-x
        \\+y
        \\ same
        \\\ No newline at end of file
        \\
    );
}

test "crlf endings are part of the line" {
    try expectDiff("a\r\nb\r\n", "a\r\nb\n", .{}, "@@ -1,2 +1,2 @@\n a\r\n-b\r\n+b\n");
}

test "empty old or new side" {
    try expectDiff("", "a\nb\n", .{ .path = "new.txt", .old_exists = false },
        \\--- /dev/null
        \\+++ b/new.txt
        \\@@ -0,0 +1,2 @@
        \\+a
        \\+b
        \\
    );
    try expectDiff("a\n", "", .{ .path = "gone.txt", .new_exists = false },
        \\--- a/gone.txt
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-a
        \\
    );
}

test "max_lines truncation" {
    const u = try unified(testing.allocator, "", "1\n2\n3\n4\n5\n6\n", .{ .max_lines = 4 });
    defer u.deinit(testing.allocator);
    try testing.expect(u.truncated);
    try testing.expectEqualStrings(
        \\@@ -0,0 +1,6 @@
        \\+1
        \\+2
        \\+3
        \\… 3 more lines
        \\
    , u.text);
    try testing.expectEqual(Stats{ .added = 6, .removed = 0 }, u.stats);
}

test "large file with a few edits" {
    const a = testing.allocator;
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(a);
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(a);
    for (0..5000) |n| {
        try old.print(a, "line {d}\n", .{n});
        if (n == 100) try new.appendSlice(a, "inserted\n");
        if (n == 2500) continue;
        if (n == 4000) {
            try new.appendSlice(a, "changed\n");
            continue;
        }
        try new.print(a, "line {d}\n", .{n});
    }
    const u = try unified(a, old.items, new.items, .{});
    defer u.deinit(a);
    try testing.expectEqual(Stats{ .added = 2, .removed = 2 }, u.stats);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, u.text, "@@ -"));
    try testing.expect(std.mem.find(u8, u.text, "@@ -3998,7 +3998,7 @@\n line 3997\n line 3998\n line 3999\n-line 4000\n+changed\n") != null);
}

test "unrelated large files fall back without blowing up" {
    const a = testing.allocator;
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(a);
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(a);
    for (0..10_000) |n| {
        try old.print(a, "old {d}\n", .{n * 7 % 10_007});
        try new.print(a, "new {d}\n", .{n});
    }
    const st = try stats(a, old.items, new.items);
    try testing.expectEqual(Stats{ .added = 10_000, .removed = 10_000 }, st);
}

test "interleaved edits are minimal" {
    // a b c a b b a  ->  c b a b a c  (Myers' paper example, D = 5)
    const st = try stats(testing.allocator, "a\nb\nc\na\nb\nb\na\n", "c\nb\na\nb\na\nc\n");
    try testing.expectEqual(@as(usize, 5), st.added + st.removed);
}
