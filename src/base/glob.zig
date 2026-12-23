// Copied from oi dafb92a, MIT (see THIRD_PARTY_NOTICES.md).
//! Glob matching, .gitignore rules and a gitignore-aware directory walker.
//!
//! - `match` / `matchOpts`: shell-style globs on '/'-separated relative paths
//!   (`*`, `?`, `**`, `[...]`, `{a,b}`, `\` escapes).
//! - `IgnoreFile`: one parsed .gitignore, evaluated per gitignore(5).
//! - `Walker`: depth-first, name-sorted file discovery under a root that
//!   honours .gitignore files (including those of ancestor directories up to
//!   the repository root) and `.git/info/exclude`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const fs_path = std.fs.path;

// ---- glob matching ----------------------------------------------------------

pub const MatchOptions = struct {
    /// Fold ASCII letters when comparing.
    case_insensitive: bool = false,
    /// Treat `{a,b}` as alternation. Disabled for gitignore patterns, where
    /// braces are literal.
    braces: bool = true,
};

/// Shell/gitignore-style glob match on '/'-separated relative paths.
/// `*` any run except '/', `?` one char except '/', `**` any number of path
/// segments (`**/x`, `a/**/b`, `a/**`; only when it forms a whole segment,
/// otherwise it acts like `*`), `[abc]`, `[!a-z]`/`[^a-z]`, `{a,b,c}`
/// alternation (nestable; `{a}` is the same as `a`, as in ripgrep), `\`
/// escapes. Matching is byte-wise.
pub fn match(pattern: []const u8, path: []const u8) bool {
    return matchOpts(pattern, path, .{});
}

/// `match` with options; `opts.case_insensitive` folds ASCII.
pub fn matchOpts(pattern: []const u8, path: []const u8, opts: MatchOptions) bool {
    const seg: Seg = .{ .s = pattern, .next = null };
    var memo: Memo = .{ .pattern = pattern };
    return matchFrom(norm(.{ .seg = &seg, .i = 0 }), path, 0, opts, &memo);
}

/// True when the pattern contains glob metacharacters, i.e. when it may match
/// something other than its own literal text.
pub fn hasMeta(pattern: []const u8) bool {
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) switch (pattern[i]) {
        '*', '?', '\\' => return true,
        '[' => if (classEnd(pattern, i) != null) return true,
        '{' => if (braceEnd(pattern, i) != null) return true,
        else => {},
    };
    return false;
}

/// The pattern is a chain of slices so brace alternatives can be spliced in
/// front of the remainder without allocating.
const Seg = struct { s: []const u8, next: ?*const Seg };
const Cur = struct { seg: ?*const Seg, i: usize };

/// Skips exhausted slices so `c.seg` is null or `c.i < c.seg.s.len`.
fn norm(c: Cur) Cur {
    var cur = c;
    while (cur.seg) |seg| {
        if (cur.i < seg.s.len) break;
        cur = .{ .seg = seg.next, .i = 0 };
    }
    return cur;
}

fn peek(c: Cur) ?u8 {
    const seg = c.seg orelse return null;
    return seg.s[c.i];
}

fn advance(c: Cur, n: usize) Cur {
    return norm(.{ .seg = c.seg, .i = c.i + n });
}

fn eqlByte(a: u8, b: u8, opts: MatchOptions) bool {
    if (a == b) return true;
    return opts.case_insensitive and std.ascii.toLower(a) == std.ascii.toLower(b);
}

/// Remembers from where matching failed, or several `*` would try every way to
/// split the path between them. An entry may be overwritten by another one,
/// which only costs time. Unused, and not even cleared, by ordinary patterns.
const Memo = struct {
    pattern: []const u8,
    calls: usize = 0,
    failed: [4096]u64 = undefined,

    const free_calls = 512;

    /// Never 0. The rest of the pattern follows from the offset alone.
    fn key(m: *const Memo, c: Cur, si: usize) u64 {
        const offset = if (c.seg) |seg| @intFromPtr(seg.s.ptr) + c.i - @intFromPtr(m.pattern.ptr) else m.pattern.len;
        return (@as(u64, offset) << 32 | @as(u32, @truncate(si))) + 1;
    }

    fn slot(m: *Memo, k: u64) *u64 {
        return &m.failed[@intCast((k *% 0x9E3779B97F4A7C15) >> 52)];
    }
};

fn matchFrom(c: Cur, path: []const u8, si: usize, opts: MatchOptions, memo: *Memo) bool {
    memo.calls += 1;
    if (memo.calls < Memo.free_calls or path.len >= std.math.maxInt(u32)) return matchSteps(c, path, si, opts, memo);
    if (memo.calls == Memo.free_calls) @memset(&memo.failed, 0);
    const k = memo.key(c, si);
    if (memo.slot(k).* == k) return false;
    if (matchSteps(c, path, si, opts, memo)) return true;
    memo.slot(k).* = k;
    return false;
}

fn matchSteps(start: Cur, path: []const u8, start_si: usize, opts: MatchOptions, memo: *Memo) bool {
    var c = start;
    var si = start_si;
    while (true) {
        const seg = c.seg orelse return si == path.len;
        const s = seg.s;
        switch (s[c.i]) {
            '*' => {
                var j = c.i;
                while (j < s.len and s[j] == '*') j += 1;
                const after = norm(.{ .seg = seg, .i = j });
                const segment_start = si == 0 or path[si - 1] == '/';
                if (j - c.i >= 2 and segment_start) {
                    const nx = peek(after);
                    if (nx == null) return true; // trailing `**`: everything below
                    if (nx.? == '/') {
                        // `**/`: zero or more whole segments.
                        const rest = advance(after, 1);
                        if (matchFrom(rest, path, si, opts, memo)) return true;
                        var k = si;
                        while (k < path.len) : (k += 1) {
                            if (path[k] == '/' and matchFrom(rest, path, k + 1, opts, memo)) return true;
                        }
                        return false;
                    }
                }
                if (after.seg == null) return std.mem.findScalar(u8, path[si..], '/') == null;
                var k = si;
                while (true) : (k += 1) {
                    if (matchFrom(after, path, k, opts, memo)) return true;
                    if (k == path.len or path[k] == '/') return false;
                }
            },
            '?' => {
                if (si == path.len or path[si] == '/') return false;
                si += 1;
                c = advance(c, 1);
            },
            '[' => if (classEnd(s, c.i)) |end| {
                if (si == path.len or path[si] == '/') return false;
                if (!classMatch(s[c.i + 1 .. end], path[si], opts)) return false;
                si += 1;
                c = norm(.{ .seg = seg, .i = end + 1 });
            } else {
                if (si == path.len or !eqlByte('[', path[si], opts)) return false;
                si += 1;
                c = advance(c, 1);
            },
            '{' => {
                if (if (opts.braces) braceEnd(s, c.i) else null) |end| {
                    const rest: Seg = .{ .s = s[end + 1 ..], .next = seg.next };
                    var alts = AltIterator{ .body = s[c.i + 1 .. end] };
                    while (alts.next()) |alt| {
                        const alt_seg: Seg = .{ .s = alt, .next = &rest };
                        if (matchFrom(norm(.{ .seg = &alt_seg, .i = 0 }), path, si, opts, memo)) return true;
                    }
                    return false;
                }
                if (si == path.len or !eqlByte('{', path[si], opts)) return false;
                si += 1;
                c = advance(c, 1);
            },
            '\\' => {
                const lit, const n: usize = if (c.i + 1 < s.len) .{ s[c.i + 1], 2 } else .{ '\\', 1 };
                if (si == path.len or !eqlByte(lit, path[si], opts)) return false;
                si += 1;
                c = advance(c, n);
            },
            else => |ch| {
                if (si == path.len or !eqlByte(ch, path[si], opts)) return false;
                si += 1;
                c = advance(c, 1);
            },
        }
    }
}

/// Index of the `]` closing the class that opens at `s[i] == '['`, or null
/// when there is none (then `[` is literal). A `]` right after `[`, `[!` or
/// `[^` is a member, not the terminator.
fn classEnd(s: []const u8, i: usize) ?usize {
    var j = i + 1;
    if (j < s.len and (s[j] == '!' or s[j] == '^')) j += 1;
    if (j < s.len and s[j] == ']') j += 1;
    while (j < s.len) : (j += 1) switch (s[j]) {
        '\\' => j += 1,
        ']' => return j,
        else => {},
    };
    return null;
}

/// `body` is the text between `[` and `]`.
fn classMatch(body: []const u8, ch: u8, opts: MatchOptions) bool {
    var k: usize = 0;
    const negated = body.len > 0 and (body[0] == '!' or body[0] == '^');
    if (negated) k = 1;
    var hit = false;
    while (k < body.len) {
        var lo = body[k];
        if (lo == '\\' and k + 1 < body.len) {
            k += 1;
            lo = body[k];
        }
        k += 1;
        var hi = lo;
        if (k + 1 < body.len and body[k] == '-') {
            k += 1;
            hi = body[k];
            if (hi == '\\' and k + 1 < body.len) {
                k += 1;
                hi = body[k];
            }
            k += 1;
        }
        if (inRange(ch, lo, hi) or (opts.case_insensitive and
            (inRange(std.ascii.toLower(ch), lo, hi) or inRange(std.ascii.toUpper(ch), lo, hi))))
        {
            hit = true;
        }
    }
    return hit != negated;
}

fn inRange(ch: u8, lo: u8, hi: u8) bool {
    return lo <= ch and ch <= hi;
}

/// The matching `}` for the `{` at `s[i]`, skipping escapes and classes.
fn braceEnd(s: []const u8, i: usize) ?usize {
    var depth: usize = 1;
    var j = i + 1;
    while (j < s.len) : (j += 1) switch (s[j]) {
        '\\' => j += 1,
        '[' => if (classEnd(s, j)) |e| {
            j = e;
        },
        '{' => depth += 1,
        '}' => {
            depth -= 1;
            if (depth == 0) return j;
        },
        else => {},
    };
    return null;
}

/// Splits a brace body at its top-level commas.
const AltIterator = struct {
    body: []const u8,
    pos: usize = 0,
    done: bool = false,

    fn next(it: *AltIterator) ?[]const u8 {
        if (it.done) return null;
        const s = it.body;
        var depth: usize = 0;
        var j = it.pos;
        while (j < s.len) : (j += 1) switch (s[j]) {
            '\\' => j += 1,
            '[' => if (classEnd(s, j)) |e| {
                j = e;
            },
            '{' => depth += 1,
            '}' => depth -|= 1,
            ',' => if (depth == 0) {
                const alt = s[it.pos..j];
                it.pos = j + 1;
                return alt;
            },
            else => {},
        };
        it.done = true;
        return s[it.pos..];
    }
};

// ---- gitignore --------------------------------------------------------------

/// One .gitignore file's rules, parsed per gitignore(5): blank lines and `#`
/// comments, `\#`/`\!` escapes, trailing-blank trimming (unless escaped), `!`
/// negation, trailing `/` = directories only, a pattern containing a
/// non-trailing `/` is anchored to the .gitignore's directory, otherwise it
/// matches the basename at any depth; `**` semantics as in git. Matching is
/// case-sensitive and braces are literal, as in git.
pub const IgnoreFile = struct {
    arena: std.heap.ArenaAllocator,
    /// Directory holding the .gitignore, relative to the namespace of the
    /// paths passed to `check` ("" for the top).
    base: []const u8,
    rules: []const Rule,

    pub const Rule = struct {
        pattern: []const u8,
        negate: bool,
        dir_only: bool,
        anchored: bool,
    };

    pub const Verdict = enum { none, ignore, include };

    /// Parses `text`. `base_rel_dir` is the directory of the .gitignore
    /// relative to the paths later given to `check` ("" or "." for the top).
    pub fn parse(a: Allocator, base_rel_dir: []const u8, text: []const u8) Allocator.Error!IgnoreFile {
        var arena: std.heap.ArenaAllocator = .init(a);
        errdefer arena.deinit();
        const aa = arena.allocator();

        var base = std.mem.trim(u8, base_rel_dir, "/");
        if (std.mem.eql(u8, base, ".")) base = "";

        var rules: std.ArrayList(Rule) = .empty;
        // Like git, not part of the first rule.
        const bom = "\u{FEFF}";
        var lines = std.mem.splitScalar(u8, if (std.mem.startsWith(u8, text, bom)) text[bom.len..] else text, '\n');
        while (lines.next()) |raw| {
            if (parseLine(raw)) |r| try rules.append(aa, .{
                .pattern = try aa.dupe(u8, r.pattern),
                .negate = r.negate,
                .dir_only = r.dir_only,
                .anchored = r.anchored,
            });
        }
        const owned_base = try aa.dupe(u8, base);
        const owned_rules = try rules.toOwnedSlice(aa);
        // Moved only after its last allocation.
        return .{ .arena = arena, .base = owned_base, .rules = owned_rules };
    }

    pub fn deinit(f: *IgnoreFile) void {
        f.arena.deinit();
        f.* = undefined;
    }

    /// The verdict of the last rule matching `path` ('/'-separated, in the
    /// same namespace as `base`), considering only the path itself and not
    /// its parent directories (see `isIgnored` for that).
    pub fn check(f: *const IgnoreFile, path: []const u8, is_dir: bool) Verdict {
        const sub = if (f.base.len == 0)
            path
        else if (path.len > f.base.len and path[f.base.len] == '/' and std.mem.startsWith(u8, path, f.base))
            path[f.base.len + 1 ..]
        else
            return .none;
        if (sub.len == 0) return .none;
        const name = if (std.mem.findScalarLast(u8, sub, '/')) |i| sub[i + 1 ..] else sub;
        var i = f.rules.len;
        while (i > 0) {
            i -= 1;
            const r = f.rules[i];
            if (r.dir_only and !is_dir) continue;
            if (matchOpts(r.pattern, if (r.anchored) sub else name, .{ .braces = false })) {
                return if (r.negate) .include else .ignore;
            }
        }
        return .none;
    }

    fn parseLine(raw: []const u8) ?Rule {
        var line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') return null;
        // Trailing blanks go unless the last one is backslash-escaped. Git
        // keeps tabs, but ripgrep and the `ignore` package do not.
        while (line.len > 0 and (line[line.len - 1] == ' ' or line[line.len - 1] == '\t')) {
            var bs: usize = 0;
            while (bs + 1 < line.len and line[line.len - 2 - bs] == '\\') bs += 1;
            if (bs % 2 == 1) break;
            line = line[0 .. line.len - 1];
        }
        var r: Rule = .{ .pattern = "", .negate = false, .dir_only = false, .anchored = false };
        if (line.len > 0 and line[0] == '!') {
            r.negate = true;
            line = line[1..];
        }
        if (line.len > 0 and line[line.len - 1] == '/') {
            r.dir_only = true;
            line = line[0 .. line.len - 1];
        }
        r.anchored = std.mem.findScalar(u8, line, '/') != null;
        if (line.len > 0 and line[0] == '/') line = line[1..];
        if (line.len == 0) return null;
        r.pattern = line;
        return r;
    }
};

/// Whether `path` is ignored by a stack of ignore files ordered from lowest
/// to highest precedence (e.g. info/exclude, then the root .gitignore, then
/// deeper ones). Like git, a path inside an ignored directory is ignored
/// regardless of negations, so each parent directory is checked first.
pub fn isIgnored(files: []const IgnoreFile, path: []const u8, is_dir: bool) bool {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, path, i, '/')) |slash| : (i = slash + 1) {
        if (slash > 0 and verdict(files, path[0..slash], true) == .ignore) return true;
    }
    return verdict(files, path, is_dir) == .ignore;
}

/// The highest-precedence non-`none` verdict for `path` itself.
fn verdict(files: []const IgnoreFile, path: []const u8, is_dir: bool) IgnoreFile.Verdict {
    var i = files.len;
    while (i > 0) {
        i -= 1;
        const v = files[i].check(path, is_dir);
        if (v != .none) return v;
    }
    return .none;
}

// ---- walker -----------------------------------------------------------------

/// Directory walker: yields files under `root` (absolute or cwd-relative
/// path), depth-first, as paths relative to `root` with '/' separators (also
/// on Windows), in a deterministic order (entries sorted by name, byte-wise,
/// within a directory). Directories excluded by an ignore rule are not
/// entered; unreadable directories are skipped silently.
pub const Walker = struct {
    a: Allocator,
    io: Io,
    opts: Options,
    /// Canonical absolute root.
    root: []u8,
    /// `root` relative to the repository root ('/'-separated, "" when root is
    /// the repository root or no repository was found). Ignore rules see
    /// paths in this namespace.
    prefix: []const u8 = "",
    ignores: std.ArrayList(IgnoreFile) = .empty,
    stack: std.ArrayList(Frame) = .empty,
    rel_buf: std.ArrayList(u8) = .empty,
    abs_buf: std.ArrayList(u8) = .empty,
    key_buf: std.ArrayList(u8) = .empty,

    pub const Options = struct {
        /// Honour .gitignore in every directory, the .gitignore files of
        /// ancestors up to the repository root, and `.git/info/exclude`.
        respect_gitignore: bool = true,
        /// Include dotfiles; `.git` entries are always skipped.
        hidden: bool = true,
        /// Files deeper than this many levels below root are not yielded
        /// (1 = only root's direct children).
        max_depth: u32 = 64,
        /// Enter symlinked directories (with cycle detection). Symlinked
        /// files are always yielded.
        follow_symlinks: bool = false,
        /// Called for every directory before entering it (absolute path,
        /// root included); return false to skip it.
        skip_dir_ctx: ?*anyopaque = null,
        skip_dir: ?*const fn (ctx: ?*anyopaque, abs_path: []const u8) bool = null,
    };

    /// `kind` is `.file`, or `.sym_link` for a symlink to a file. The slices
    /// stay valid until the next `next` call.
    pub const Entry = struct { rel: []const u8, abs: []const u8, kind: Io.File.Kind };

    const DirEntry = struct { name: []const u8, kind: Io.File.Kind };

    const Frame = struct {
        arena: std.heap.ArenaAllocator,
        /// Path relative to root ("" for root).
        rel: []const u8,
        /// Canonical absolute path, for symlink cycle detection.
        real: []const u8,
        entries: []const DirEntry,
        idx: usize = 0,
        depth: u32,
        pushed_ignore: bool,
    };

    pub fn init(a: Allocator, io: Io, root: []const u8, opts: Options) !Walker {
        const real = try Io.Dir.cwd().realPathFileAlloc(io, root, a);
        defer a.free(real);
        // Fail on a root that is not a readable directory.
        var probe = try Io.Dir.cwd().openDir(io, real, .{ .iterate = true });
        probe.close(io);
        const root_abs = try a.dupe(u8, real);

        // Owns `root_abs` from here on.
        var w: Walker = .{ .a = a, .io = io, .opts = opts, .root = root_abs };
        errdefer w.deinit();
        if (opts.respect_gitignore) try w.loadRepoIgnores();
        if (w.allowDir(root_abs)) try w.enter("", root_abs, root_abs, 0);
        return w;
    }

    pub fn deinit(w: *Walker) void {
        for (w.stack.items) |*f| f.arena.deinit();
        w.stack.deinit(w.a);
        for (w.ignores.items) |*f| f.deinit();
        w.ignores.deinit(w.a);
        w.rel_buf.deinit(w.a);
        w.abs_buf.deinit(w.a);
        w.key_buf.deinit(w.a);
        w.a.free(w.prefix);
        w.a.free(w.root);
        w.* = undefined;
    }

    /// The next file, or null when the walk is done.
    pub fn next(w: *Walker) Allocator.Error!?Entry {
        while (w.stack.items.len > 0) {
            const top = &w.stack.items[w.stack.items.len - 1];
            if (top.idx == top.entries.len) {
                w.pop();
                continue;
            }
            const e = top.entries[top.idx];
            top.idx += 1;
            if (std.mem.eql(u8, e.name, ".git")) continue;
            if (!w.opts.hidden and e.name[0] == '.') continue;
            const depth = top.depth + 1;
            if (depth > w.opts.max_depth) continue;

            w.rel_buf.clearRetainingCapacity();
            if (top.rel.len > 0) {
                try w.rel_buf.appendSlice(w.a, top.rel);
                try w.rel_buf.append(w.a, '/');
            }
            try w.rel_buf.appendSlice(w.a, e.name);
            try w.buildAbs(w.rel_buf.items);
            const abs = w.abs_buf.items;

            var kind = e.kind;
            if (kind == .unknown) {
                kind = (Io.Dir.cwd().statFile(w.io, abs, .{ .follow_symlinks = false }) catch continue).kind;
            }
            var is_dir = kind == .directory;
            var via_link = false;
            if (kind == .sym_link) {
                const st = Io.Dir.cwd().statFile(w.io, abs, .{}) catch continue; // dangling
                switch (st.kind) {
                    .file => {},
                    .directory => {
                        if (!w.opts.follow_symlinks) continue;
                        is_dir = true;
                        via_link = true;
                    },
                    else => continue,
                }
            } else if (kind != .file and kind != .directory) continue;

            if (w.ignored(w.rel_buf.items, is_dir)) continue;

            if (!is_dir) return .{ .rel = w.rel_buf.items, .abs = abs, .kind = kind };

            if (depth >= w.opts.max_depth) continue; // nothing inside could be yielded
            if (!w.allowDir(abs)) continue;
            if (via_link) {
                const target = Io.Dir.cwd().realPathFileAlloc(w.io, abs, w.a) catch continue;
                defer w.a.free(target);
                if (w.isCycle(target)) continue;
                try w.enter(w.rel_buf.items, abs, target, depth);
            } else {
                var real: std.ArrayList(u8) = .empty;
                defer real.deinit(w.a);
                try real.appendSlice(w.a, top.real);
                try real.append(w.a, fs_path.sep);
                try real.appendSlice(w.a, e.name);
                try w.enter(w.rel_buf.items, abs, real.items, depth);
            }
        }
        return null;
    }

    fn allowDir(w: *Walker, abs: []const u8) bool {
        const f = w.opts.skip_dir orelse return true;
        return f(w.opts.skip_dir_ctx, abs);
    }

    /// True when `target` is a directory already being walked or one of its
    /// ancestors, so entering it would loop.
    fn isCycle(w: *const Walker, target: []const u8) bool {
        for (w.stack.items) |f| {
            if (std.mem.startsWith(u8, f.real, target) and
                (f.real.len == target.len or f.real[target.len] == fs_path.sep)) return true;
        }
        return false;
    }

    /// Sets `abs_buf` to root + `rel` with native separators.
    fn buildAbs(w: *Walker, rel: []const u8) Allocator.Error!void {
        w.abs_buf.clearRetainingCapacity();
        try w.abs_buf.appendSlice(w.a, w.root);
        if (rel.len == 0) return;
        if (!fs_path.isSep(w.root[w.root.len - 1])) try w.abs_buf.append(w.a, fs_path.sep);
        const start = w.abs_buf.items.len;
        try w.abs_buf.appendSlice(w.a, rel);
        if (fs_path.sep != '/') std.mem.replaceScalar(u8, w.abs_buf.items[start..], '/', fs_path.sep);
    }

    /// Ignore-rule key for a root-relative path: `prefix/rel`.
    fn ignoreKey(w: *Walker, rel: []const u8) Allocator.Error![]const u8 {
        if (w.prefix.len == 0) return rel;
        w.key_buf.clearRetainingCapacity();
        try w.key_buf.appendSlice(w.a, w.prefix);
        if (rel.len > 0) {
            try w.key_buf.append(w.a, '/');
            try w.key_buf.appendSlice(w.a, rel);
        }
        return w.key_buf.items;
    }

    fn ignored(w: *Walker, rel: []const u8, is_dir: bool) bool {
        if (!w.opts.respect_gitignore or w.ignores.items.len == 0) return false;
        const key = w.ignoreKey(rel) catch return false;
        // Parents were vetted when they were entered.
        return verdict(w.ignores.items, key, is_dir) == .ignore;
    }

    /// Reads and sorts a directory and pushes it; unreadable ones are skipped.
    fn enter(w: *Walker, rel: []const u8, abs: []const u8, real: []const u8, depth: u32) Allocator.Error!void {
        var arena: std.heap.ArenaAllocator = .init(w.a);
        errdefer arena.deinit();
        const aa = arena.allocator();

        var dir = Io.Dir.cwd().openDir(w.io, abs, .{ .iterate = true }) catch {
            arena.deinit();
            return;
        };
        var entries: std.ArrayList(DirEntry) = .empty;
        var has_gitignore = false;
        {
            defer dir.close(w.io);
            var it = dir.iterate();
            while (it.next(w.io) catch null) |e| {
                if (std.mem.eql(u8, e.name, ".gitignore")) has_gitignore = true;
                if (std.mem.eql(u8, e.name, ".git")) continue;
                if (!w.opts.hidden and e.name.len > 0 and e.name[0] == '.') continue;
                try entries.append(aa, .{ .name = try aa.dupe(u8, e.name), .kind = e.kind });
            }
        }
        std.mem.sort(DirEntry, entries.items, {}, struct {
            fn lt(_: void, x: DirEntry, y: DirEntry) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);

        var pushed = false;
        if (w.opts.respect_gitignore and has_gitignore) {
            const gi = try fs_path.join(aa, &.{ abs, ".gitignore" });
            if (Io.Dir.cwd().readFileAlloc(w.io, gi, aa, .limited(1 << 20))) |text| {
                const base = try aa.dupe(u8, try w.ignoreKey(rel));
                try w.pushIgnore(base, text);
                pushed = true;
            } else |_| {}
        }
        errdefer if (pushed) {
            var f = w.ignores.pop().?;
            f.deinit();
        };

        // Allocate before copying the arena's state into the frame.
        const rel_owned = try aa.dupe(u8, rel);
        const real_owned = try aa.dupe(u8, real);
        try w.stack.append(w.a, .{
            .arena = arena,
            .rel = rel_owned,
            .real = real_owned,
            .entries = entries.items,
            .depth = depth,
            .pushed_ignore = pushed,
        });
    }

    fn pop(w: *Walker) void {
        var f = w.stack.pop().?;
        if (f.pushed_ignore) {
            var ig = w.ignores.pop().?;
            ig.deinit();
        }
        f.arena.deinit();
    }

    fn pushIgnore(w: *Walker, base: []const u8, text: []const u8) Allocator.Error!void {
        var f = try IgnoreFile.parse(w.a, base, text);
        errdefer f.deinit();
        try w.ignores.append(w.a, f);
    }

    /// Finds the enclosing repository and loads `.git/info/exclude` plus the
    /// .gitignore files of root's ancestors up to the repository root. These
    /// stay at the bottom of the ignore stack for the whole walk.
    fn loadRepoIgnores(w: *Walker) !void {
        var arena: std.heap.ArenaAllocator = .init(w.a);
        defer arena.deinit();
        const aa = arena.allocator();

        var repo: []const u8 = w.root;
        while (true) {
            const dot_git = try fs_path.join(aa, &.{ repo, ".git" });
            if (Io.Dir.cwd().access(w.io, dot_git, .{})) |_| break else |_| {}
            repo = fs_path.dirname(repo) orelse return; // not in a repository
        }

        var prefix: []const u8 = w.root[repo.len..];
        while (prefix.len > 0 and fs_path.isSep(prefix[0])) prefix = prefix[1..];
        const owned = try w.a.dupe(u8, prefix);
        if (fs_path.sep != '/') std.mem.replaceScalar(u8, owned, fs_path.sep, '/');
        w.prefix = owned;

        if (try gitCommonDir(aa, w.io, repo)) |common| {
            const p = try fs_path.join(aa, &.{ common, "info", "exclude" });
            if (Io.Dir.cwd().readFileAlloc(w.io, p, aa, .limited(1 << 20))) |text| {
                try w.pushIgnore("", text);
            } else |_| {}
        }

        // Ancestors from the repository root down to root's parent; root's
        // own .gitignore is loaded when it is entered.
        var end: usize = 0;
        while (end < w.prefix.len) {
            const base = w.prefix[0..end];
            const dir = try fs_path.join(aa, &.{ repo, base, ".gitignore" });
            if (fs_path.sep != '/') std.mem.replaceScalar(u8, dir, '/', fs_path.sep);
            if (Io.Dir.cwd().readFileAlloc(w.io, dir, aa, .limited(1 << 20))) |text| {
                try w.pushIgnore(base, text);
            } else |_| {}
            end = if (std.mem.findScalarPos(u8, w.prefix, end + 1, '/')) |s| s else w.prefix.len;
        }
    }
};

/// The git common directory of the repository at `repo`: `.git` itself, or
/// for a linked worktree (where `.git` is a `gitdir:` file) the directory
/// named by that gitdir's `commondir`.
fn gitCommonDir(a: Allocator, io: Io, repo: []const u8) !?[]const u8 {
    const dot_git = try fs_path.join(a, &.{ repo, ".git" });
    const st = Io.Dir.cwd().statFile(io, dot_git, .{}) catch return null;
    if (st.kind == .directory) return dot_git;
    const text = Io.Dir.cwd().readFileAlloc(io, dot_git, a, .limited(64 << 10)) catch return null;
    const line = std.mem.trim(u8, text, " \t\r\n");
    const tag = "gitdir:";
    if (!std.mem.startsWith(u8, line, tag)) return null;
    const gitdir = try fs_path.resolveAlloc(a, &.{ repo, std.mem.trim(u8, line[tag.len..], " \t") });
    const cd_path = try fs_path.join(a, &.{ gitdir, "commondir" });
    const cd = Io.Dir.cwd().readFileAlloc(io, cd_path, a, .limited(64 << 10)) catch return gitdir;
    return try fs_path.resolveAlloc(a, &.{ gitdir, std.mem.trim(u8, cd, " \t\r\n") });
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn expectMatch(pattern: []const u8, path: []const u8) !void {
    if (!match(pattern, path)) {
        std.debug.print("expected '{s}' to match '{s}'\n", .{ pattern, path });
        return error.TestExpectedMatch;
    }
}

fn expectNoMatch(pattern: []const u8, path: []const u8) !void {
    if (match(pattern, path)) {
        std.debug.print("expected '{s}' not to match '{s}'\n", .{ pattern, path });
        return error.TestUnexpectedMatch;
    }
}

test "match: literals, * and ?" {
    try expectMatch("", "");
    try expectNoMatch("", "a");
    try expectMatch("abc", "abc");
    try expectNoMatch("abc", "abd");
    try expectNoMatch("abc", "ab");
    try expectMatch("*", "");
    try expectMatch("*", "file.zig");
    try expectNoMatch("*", "src/file.zig");
    try expectMatch("*.zig", "main.zig");
    try expectMatch("*.zig", ".zig");
    try expectNoMatch("*.zig", "main.zigx");
    try expectNoMatch("*.zig", "src/main.zig");
    try expectMatch("src/*.zig", "src/main.zig");
    try expectNoMatch("src/*.zig", "src/sub/main.zig");
    try expectMatch("a*b*c", "aXXbYYc");
    try expectMatch("a*b*c", "abc");
    try expectNoMatch("a*b*c", "aXXbYY");
    try expectMatch("*a*", "banana");
    try expectMatch("?", "a");
    try expectNoMatch("?", "");
    try expectNoMatch("?", "/");
    try expectMatch("??.txt", "ab.txt");
    try expectNoMatch("??.txt", "a.txt");
    try expectNoMatch("a?b", "a/b");
    try expectMatch("*/*", "a/b");
    try expectNoMatch("*/*", "a/b/c");
}

test "match: **" {
    try expectMatch("**", "");
    try expectMatch("**", "a");
    try expectMatch("**", "a/b/c");
    try expectMatch("**/*.zig", "main.zig");
    try expectMatch("**/*.zig", "src/main.zig");
    try expectMatch("**/*.zig", "src/a/b/main.zig");
    try expectNoMatch("**/*.zig", "src/main.zag");
    try expectMatch("**/foo", "foo");
    try expectMatch("**/foo", "x/y/foo");
    try expectNoMatch("**/foo", "x/yfoo");
    try expectMatch("src/**", "src/a");
    try expectMatch("src/**", "src/a/b/c");
    try expectNoMatch("src/**", "src");
    try expectNoMatch("src/**", "srcx/a");
    try expectMatch("a/**/b", "a/b");
    try expectMatch("a/**/b", "a/x/b");
    try expectMatch("a/**/b", "a/x/y/z/b");
    try expectNoMatch("a/**/b", "a/xb");
    try expectNoMatch("a/**/b", "ab");
    try expectMatch("a/**/b/**/c.txt", "a/1/b/2/3/c.txt");
    try expectMatch("a/**/*.zig", "a/b/c.zig");
    // `**` not forming a whole segment acts like `*`.
    try expectMatch("a**", "abc");
    try expectNoMatch("a**", "ab/c");
    try expectMatch("**b", "ab");
    try expectNoMatch("**b", "a/b");
    try expectMatch("x/**y", "x/ay");
    try expectNoMatch("x/**y", "x/a/y");
}

test "match: classes" {
    try expectMatch("[abc]", "b");
    try expectNoMatch("[abc]", "d");
    try expectMatch("[a-c]x", "bx");
    try expectNoMatch("[a-c]x", "dx");
    try expectMatch("[!a-c]", "d");
    try expectNoMatch("[!a-c]", "a");
    try expectMatch("[^a-c]", "z");
    try expectNoMatch("[^a-c]", "c");
    try expectMatch("[]]", "]");
    try expectMatch("[!]]", "a");
    try expectNoMatch("[!]]", "]");
    try expectMatch("[a-]", "-");
    try expectMatch("[\\]]", "]");
    try expectMatch("v[0-9][0-9]", "v42");
    try expectNoMatch("[!a]", "/");
    try expectNoMatch("a[/]b", "a/b");
    // Unterminated class: `[` is literal.
    try expectMatch("[abc", "[abc");
    try expectNoMatch("[abc", "a");
}

test "match: braces" {
    try expectMatch("*.{zig,c}", "a.zig");
    try expectMatch("*.{zig,c}", "a.c");
    try expectNoMatch("*.{zig,c}", "a.h");
    try expectMatch("{src,lib}/**/*.ts", "lib/a/b.ts");
    try expectNoMatch("{src,lib}/**/*.ts", "test/b.ts");
    try expectMatch("a{,b}c", "ac");
    try expectMatch("a{,b}c", "abc");
    try expectMatch("{a,b{c,d}}e", "bde");
    try expectMatch("{a,b{c,d}}e", "ae");
    try expectNoMatch("{a,b{c,d}}e", "be");
    try expectMatch("{*.md,docs/**}", "docs/x/y");
    try expectMatch("{[ab],c}x", "bx");
    try expectMatch("{a\\,b,c}", "a,b");
    try expectNoMatch("{a\\,b,c}", "a");
    // One alternative, as in ripgrep.
    try expectMatch("*.{zig}", "a.zig");
    try expectNoMatch("*.{zig}", "a.{zig}");
    try expectMatch("{a{b}}c", "abc");
    try expectMatch("{}a", "a");
    // No closing brace: literal.
    try expectMatch("{a,b", "{a,b");
    try testing.expect(matchOpts("{a,b}", "{a,b}", .{ .braces = false }));
    try testing.expect(!matchOpts("{a,b}", "a", .{ .braces = false }));
}

fn times(comptime s: []const u8, comptime n: usize) []const u8 {
    var out: []const u8 = "";
    for (0..n) |_| out = out ++ s;
    return out;
}

test "match: many stars stay fast" {
    const path = "a/" ++ &@as([250]u8, @splat('a'));
    try expectNoMatch(comptime "a/" ++ times("*a", 12) ++ "*b", path);
    try expectMatch(comptime "a/" ++ times("*a", 12) ++ "*", path);
    try expectNoMatch(comptime "a/" ++ times("*{a,aa}", 12) ++ "*b", path);
    try expectMatch(comptime "a/" ++ times("*{b,a}", 12) ++ "*", path);
    try expectNoMatch(comptime times("**/a/", 12) ++ "b", comptime times("a/", 100) ++ "c");
    try expectMatch(comptime times("**/a/", 12) ++ "c", comptime times("a/", 100) ++ "c");
    // An alternative that fits later must not be missed.
    try expectMatch(comptime "a/" ++ times("*a", 12) ++ "*{abc,b}*c", path ++ "abc");
}

test "match: escapes and case folding" {
    try expectMatch("\\*", "*");
    try expectNoMatch("\\*", "a");
    try expectMatch("a\\?b", "a?b");
    try expectNoMatch("a\\?b", "axb");
    try expectMatch("\\[x]", "[x]");
    try expectMatch("\\{a,b}", "{a,b}");
    try expectMatch("a\\", "a\\");
    try expectNoMatch("README.md", "readme.md");
    try testing.expect(matchOpts("README.md", "readme.md", .{ .case_insensitive = true }));
    try testing.expect(matchOpts("*.ZIG", "a.zig", .{ .case_insensitive = true }));
    try testing.expect(matchOpts("[A-C]", "b", .{ .case_insensitive = true }));
    try testing.expect(matchOpts("[a-c]", "B", .{ .case_insensitive = true }));
    try testing.expect(!matchOpts("[a-c]", "D", .{ .case_insensitive = true }));
}

test hasMeta {
    try testing.expect(!hasMeta("src/main.zig"));
    try testing.expect(!hasMeta(""));
    try testing.expect(hasMeta("*.zig"));
    try testing.expect(hasMeta("a?"));
    try testing.expect(hasMeta("[ab]"));
    try testing.expect(hasMeta("{a,b}"));
    try testing.expect(hasMeta("a\\b"));
    try testing.expect(!hasMeta("[abc"));
    try testing.expect(hasMeta("{a}"));
    try testing.expect(!hasMeta("{a,b"));
}

test "IgnoreFile: parsing" {
    const text = "# a comment\n" ++
        "\n" ++
        "\\#hash\n" ++
        "\\!bang\n" ++
        "!keep.log\n" ++
        "build/\n" ++
        "/anchored\n" ++
        "doc/frotz\n" ++
        "trail   \n" ++
        "esc\\ \n" ++
        "crlf\r\n" ++
        "/\n" ++
        "!\n" ++
        "spaces  \r\n";
    var f = try IgnoreFile.parse(testing.allocator, "", text);
    defer f.deinit();
    const R = IgnoreFile.Rule;
    const want = [_]R{
        .{ .pattern = "\\#hash", .negate = false, .dir_only = false, .anchored = false },
        .{ .pattern = "\\!bang", .negate = false, .dir_only = false, .anchored = false },
        .{ .pattern = "keep.log", .negate = true, .dir_only = false, .anchored = false },
        .{ .pattern = "build", .negate = false, .dir_only = true, .anchored = false },
        .{ .pattern = "anchored", .negate = false, .dir_only = false, .anchored = true },
        .{ .pattern = "doc/frotz", .negate = false, .dir_only = false, .anchored = true },
        .{ .pattern = "trail", .negate = false, .dir_only = false, .anchored = false },
        .{ .pattern = "esc\\ ", .negate = false, .dir_only = false, .anchored = false },
        .{ .pattern = "crlf", .negate = false, .dir_only = false, .anchored = false },
        .{ .pattern = "spaces", .negate = false, .dir_only = false, .anchored = false },
    };
    try testing.expectEqual(want.len, f.rules.len);
    for (want, f.rules) |w, g| {
        try testing.expectEqualStrings(w.pattern, g.pattern);
        try testing.expectEqual(w.negate, g.negate);
        try testing.expectEqual(w.dir_only, g.dir_only);
        try testing.expectEqual(w.anchored, g.anchored);
    }
    try testing.expectEqual(.ignore, f.check("#hash", false));
    try testing.expectEqual(.ignore, f.check("x/!bang", false));
    try testing.expectEqual(.ignore, f.check("esc ", false));
    try testing.expectEqual(.none, f.check("esc", false));
}

test "IgnoreFile: byte-order mark and blanks" {
    var f = try IgnoreFile.parse(testing.allocator, "", "\u{FEFF}secret\ntab\t \r\nback\\\t\n");
    defer f.deinit();
    try testing.expectEqual(.ignore, f.check("secret", false));
    try testing.expectEqual(.ignore, f.check("tab", false));
    try testing.expectEqual(.ignore, f.check("back\t", false));
    var comment = try IgnoreFile.parse(testing.allocator, "", "\u{FEFF}# *\n");
    defer comment.deinit();
    try testing.expectEqual(0, comment.rules.len);
}

test "IgnoreFile: semantics" {
    var f = try IgnoreFile.parse(testing.allocator, "",
        \\*.log
        \\!important.log
        \\build/
        \\/root-only.txt
        \\docs/*.html
        \\**/cache
        \\out/**
        \\a/**/z
        \\{braces}
    );
    defer f.deinit();
    // Basename rules match at any depth; negation re-includes.
    try testing.expectEqual(.ignore, f.check("x.log", false));
    try testing.expectEqual(.ignore, f.check("deep/er/x.log", false));
    try testing.expectEqual(.include, f.check("deep/important.log", false));
    // Directory-only rules.
    try testing.expectEqual(.ignore, f.check("build", true));
    try testing.expectEqual(.ignore, f.check("src/build", true));
    try testing.expectEqual(.none, f.check("build", false));
    // Anchored rules.
    try testing.expectEqual(.ignore, f.check("root-only.txt", false));
    try testing.expectEqual(.none, f.check("sub/root-only.txt", false));
    try testing.expectEqual(.ignore, f.check("docs/index.html", false));
    try testing.expectEqual(.none, f.check("docs/api/index.html", false));
    try testing.expectEqual(.none, f.check("x/docs/index.html", false));
    // `**` forms.
    try testing.expectEqual(.ignore, f.check("cache", true));
    try testing.expectEqual(.ignore, f.check("a/b/cache", false));
    try testing.expectEqual(.ignore, f.check("out/a/b", false));
    try testing.expectEqual(.none, f.check("out", true));
    try testing.expectEqual(.ignore, f.check("a/z", false));
    try testing.expectEqual(.ignore, f.check("a/b/c/z", false));
    // Braces are literal in gitignore.
    try testing.expectEqual(.ignore, f.check("{braces}", false));
    try testing.expectEqual(.none, f.check("braces", false));
    try testing.expectEqual(.none, f.check("main.zig", false));
}

test "IgnoreFile: nested files and isIgnored" {
    const a = testing.allocator;
    var files = [_]IgnoreFile{
        try IgnoreFile.parse(a, "", "*.tmp\nbuild/\nsecret\n"),
        try IgnoreFile.parse(a, "src/", "!keep.tmp\n!build/\n/local\n"),
    };
    defer for (&files) |*f| f.deinit();
    try testing.expect(isIgnored(&files, "a.tmp", false));
    try testing.expect(isIgnored(&files, "lib/a.tmp", false));
    try testing.expect(!isIgnored(&files, "src/keep.tmp", false));
    try testing.expect(isIgnored(&files, "lib/keep.tmp", false));
    try testing.expect(isIgnored(&files, "src/x/secret", false));
    // A parent directory ignored by the outer file, but re-included below src/.
    try testing.expect(isIgnored(&files, "build/x.o", false));
    try testing.expect(!isIgnored(&files, "src/build/x.o", false));
    // Anchored to src/.
    try testing.expect(isIgnored(&files, "src/local", false));
    try testing.expect(!isIgnored(&files, "src/x/local", false));
    try testing.expect(!isIgnored(&files, "local", false));
    // Files under an ignored directory cannot be re-included.
    var f2 = try IgnoreFile.parse(a, "", "logs/\n!logs/keep.txt\n");
    defer f2.deinit();
    try testing.expect(isIgnored((&f2)[0..1], "logs/keep.txt", false));
}

fn writeTree(io: Io, dir: Io.Dir, files: []const [2][]const u8) !void {
    for (files) |f| {
        if (fs_path.dirname(f[0])) |d| try dir.createDirPath(io, d);
        try dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
}

/// The walk's relative paths, newline-joined.
fn collect(io: Io, root: []const u8, opts: Walker.Options) ![]u8 {
    var w = try Walker.init(testing.allocator, io, root, opts);
    defer w.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    while (try w.next()) |e| {
        try testing.expect(std.mem.endsWith(u8, e.abs, fs_path.basename(e.rel)));
        try testing.expect(fs_path.isAbsolute(e.abs));
        try out.appendSlice(testing.allocator, e.rel);
        try out.append(testing.allocator, '\n');
    }
    return out.toOwnedSlice(testing.allocator);
}

fn expectWalk(io: Io, root: []const u8, opts: Walker.Options, want: []const u8) !void {
    const got = try collect(io, root, opts);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

fn skipSrc(_: ?*anyopaque, abs: []const u8) bool {
    return !std.mem.eql(u8, fs_path.basename(abs), "src");
}

test Walker {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(io, tmp.dir, &.{
        .{ ".git/HEAD", "ref: refs/heads/main\n" },
        .{ ".git/info/exclude", "*.log\n" },
        .{ ".gitignore", "build/\n*.tmp\n!keep.tmp\n/top.txt\nsecret\n/src/anch.txt\n# comment\n" },
        .{ "top.txt", "" },
        .{ "a/top.txt", "" },
        .{ ".hidden", "" },
        .{ ".config/x.txt", "" },
        .{ "build/out.o", "" },
        .{ "debug.log", "" },
        .{ "docs/readme.md", "" },
        .{ "secret", "" },
        .{ "src/.gitignore", "!secret\ngen/\n" },
        .{ "src/build/y", "" },
        .{ "src/gen/z.zig", "" },
        .{ "src/main.zig", "" },
        .{ "src/x.tmp", "" },
        .{ "src/keep.tmp", "" },
        .{ "src/secret", "" },
        .{ "src/anch.txt", "" },
        .{ "src/sub/anch.txt", "" },
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    try expectWalk(io, root, .{},
        \\.config/x.txt
        \\.gitignore
        \\.hidden
        \\a/top.txt
        \\docs/readme.md
        \\src/.gitignore
        \\src/keep.tmp
        \\src/main.zig
        \\src/secret
        \\src/sub/anch.txt
        \\
    );
    try expectWalk(io, root, .{ .hidden = false },
        \\a/top.txt
        \\docs/readme.md
        \\src/keep.tmp
        \\src/main.zig
        \\src/secret
        \\src/sub/anch.txt
        \\
    );
    try expectWalk(io, root, .{ .respect_gitignore = false },
        \\.config/x.txt
        \\.gitignore
        \\.hidden
        \\a/top.txt
        \\build/out.o
        \\debug.log
        \\docs/readme.md
        \\secret
        \\src/.gitignore
        \\src/anch.txt
        \\src/build/y
        \\src/gen/z.zig
        \\src/keep.tmp
        \\src/main.zig
        \\src/secret
        \\src/sub/anch.txt
        \\src/x.tmp
        \\top.txt
        \\
    );
    try expectWalk(io, root, .{ .respect_gitignore = false, .hidden = false },
        \\a/top.txt
        \\build/out.o
        \\debug.log
        \\docs/readme.md
        \\secret
        \\src/anch.txt
        \\src/build/y
        \\src/gen/z.zig
        \\src/keep.tmp
        \\src/main.zig
        \\src/secret
        \\src/sub/anch.txt
        \\src/x.tmp
        \\top.txt
        \\
    );
    try expectWalk(io, root, .{ .skip_dir = skipSrc },
        \\.config/x.txt
        \\.gitignore
        \\.hidden
        \\a/top.txt
        \\docs/readme.md
        \\
    );
    try expectWalk(io, root, .{ .max_depth = 1 },
        \\.gitignore
        \\.hidden
        \\
    );

    // Root inside the repository: ancestor .gitignore rules apply, anchored
    // to the repository root, and info/exclude still applies.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/trace.log", .data = "" });
    const sub = try fs_path.join(testing.allocator, &.{ root, "src" });
    defer testing.allocator.free(sub);
    try expectWalk(io, sub, .{},
        \\.gitignore
        \\keep.tmp
        \\main.zig
        \\secret
        \\sub/anch.txt
        \\
    );

    // A cwd-relative root works too and yields the same relative paths.
    try expectWalk(io, ".", .{ .respect_gitignore = false, .max_depth = 1, .skip_dir = rejectAll }, "");
}

test "Walker: running out of memory in init" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(io, tmp.dir, &.{ .{ ".git/HEAD", "" }, .{ ".gitignore", "x\n" }, .{ "sub/a", "" } });
    const root = try tmp.dir.realPathFileAlloc(io, "sub", testing.allocator);
    defer testing.allocator.free(root);
    // The testing allocator reports leaks and double frees.
    for (0..40) |n| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = n });
        var w = Walker.init(failing.allocator(), io, root, .{}) catch continue;
        w.deinit();
    }
}

fn rejectAll(_: ?*anyopaque, _: []const u8) bool {
    return false;
}

test "Walker: symlinks" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // needs symlink privileges
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(io, tmp.dir, &.{
        .{ ".git/HEAD", "" }, // keep the enclosing checkout's .gitignore out of it
        .{ "docs/readme.md", "" },
        .{ "z.txt", "" },
    });
    try tmp.dir.symLink(io, "docs", "link_dir", .{ .is_directory = true });
    try tmp.dir.symLink(io, "z.txt", "link_file", .{});
    try tmp.dir.symLink(io, "missing", "dangling", .{});
    try tmp.dir.symLink(io, "..", "docs/loop", .{ .is_directory = true });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    try expectWalk(io, root, .{},
        \\docs/readme.md
        \\link_file
        \\z.txt
        \\
    );
    // Followed: link_dir is entered, docs/loop (an ancestor) is not.
    try expectWalk(io, root, .{ .follow_symlinks = true },
        \\docs/readme.md
        \\link_dir/readme.md
        \\link_file
        \\z.txt
        \\
    );

    var w = try Walker.init(testing.allocator, io, root, .{});
    defer w.deinit();
    while (try w.next()) |e| {
        const want: Io.File.Kind = if (std.mem.eql(u8, e.rel, "link_file")) .sym_link else .file;
        try testing.expectEqual(want, e.kind);
    }
}

test "fuzz glob ignore files" {
    try testing.fuzz({}, struct {
        fn one(_: void, s: *testing.Smith) !void {
            var buf: [256]u8 = undefined;
            var name: [64]u8 = undefined;
            var f: IgnoreFile = try .parse(testing.allocator, "sub", buf[0..s.slice(&buf)]);
            defer f.deinit();
            _ = f.check(name[0..s.slice(&name)], true);
        }
    }.one, .{ .corpus = &.{ "*.log\n!a[b-\\]c/**/x\n/\\#d \\ \n", "**/**/{a,b}*?/\n" } });
}
