//! Decides about one Bash command. The order of the steps is the design
//! (02 §5.8): what must never happen first, then questions, then grants.
//! Worker threads only, because it resolves paths.

const std = @import("std");
const builtin = @import("builtin");
const nfc = @import("../../base/unicode_nfc.zig");
const c = @import("../../runtime/contracts.zig");
const rules = @import("../rules.zig");
const paths = @import("../paths.zig");
const Snapshot = @import("../Snapshot.zig");
const parse = @import("parse.zig");
const analyze = @import("analyze.zig");
const readonly = @import("readonly.zig");
const danger = @import("danger.zig");
const removal = @import("removal.zig");
const Allocator = std.mem.Allocator;
const Word = analyze.Word;

const fold_unicode = builtin.os.tag.isDarwin();

pub const Input = struct {
    /// Tool name whose shell rules apply ("Bash" or "Monitor").
    tool: []const u8 = "Bash",
    command: []const u8,
    cwd: []const u8,
    /// False after `cd $X`: then relative paths can be anywhere.
    cwd_known: bool = true,
    s: *const Snapshot,
    w: c.Workspace,
    /// Directories of this session that may always be read.
    internal: []const []const u8,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cancel: *const c.Cancel,
    /// Captured aliases and function names from the user's shell profile.
    profile: c.ShellProfile = .{},
};

pub const Effective = struct {
    /// Original command analysis (before alias expansion).
    raw: analyze.Analysis,
    /// Analysis of the command that actually runs (after alias expansion and
    /// profile-function shadowing checks).
    analysis: analyze.Analysis,
    /// Command text after alias expansion (or original when unchanged).
    command: []const u8,
    /// True when an alias expanded the command text.
    alias_expanded: bool = false,
    /// True when an executed command invokes a function from the user's profile.
    function_shadow: bool = false,
    /// First profile function name invoked by the command, if any.
    shadowed_function: ?[]const u8 = null,
    /// True when alias expansion overflowed or encountered ambiguous syntax.
    alias_incomplete: bool = false,
};

const max_alias_depth: u8 = 8;
const max_expanded_bytes: usize = parse.max_bytes * 2;

pub const AliasExpand = struct {
    text: []const u8,
    changed: bool = false,
    overflow: bool = false,
    incomplete: ?[]const u8 = null,
};

/// Expands regular aliases from `aliases` in shell command positions,
/// following bash and zsh lexing rules for line continuations, `$'...'`,
/// `$"..."`, comments, here-documents, parameter/command substitutions,
/// cycle protection, and trailing-space next-word expansion. Fails closed
/// via `incomplete` whenever shell quoting or structure is ambiguous.
pub fn expandAliases(a: Allocator, command: []const u8, aliases: []const c.ShellProfile.Alias) Allocator.Error!AliasExpand {
    if (aliases.len == 0 or command.len == 0) return .{ .text = command };
    var active: [max_alias_depth][]const u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    var changed = false;
    var overflow = false;
    var incomplete: ?[]const u8 = null;
    var exp: AliasExpander = .{
        .a = a,
        .aliases = aliases,
        .changed = &changed,
        .overflow = &overflow,
        .incomplete = &incomplete,
    };
    _ = try exp.expandSlice(command, active[0..0], 0, &out, false);
    if (overflow) return .{ .text = command, .changed = changed, .overflow = true, .incomplete = incomplete orelse "alias expansion exceeded maximum depth" };
    if (!changed) return .{ .text = command, .incomplete = incomplete };
    return .{ .text = out.items, .changed = true, .incomplete = incomplete };
}

fn findAlias(aliases: []const c.ShellProfile.Alias, name: []const u8) ?[]const u8 {
    for (aliases) |al| if (std.mem.eql(u8, al.name, name)) return al.value;
    return null;
}

fn inActive(active: []const []const u8, name: []const u8) bool {
    for (active) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

fn isCmdIntroKeyword(word: []const u8) bool {
    return analyze.oneOf(&.{ "{", "if", "then", "elif", "else", "do", "while", "until", "!", "time", "coproc", "noglob", "nocorrect" }, word);
}

fn isBareAliasWord(word: []const u8) bool {
    if (word.len == 0) return false;
    for (word) |ch| {
        switch (ch) {
            '\'', '"', '\\', '/', '$', '`', '=', '{', '}' => return false,
            else => {},
        }
    }
    return true;
}

fn isLeadingAssignment(word: []const u8) bool {
    const eq = std.mem.findScalar(u8, word, '=') orelse return false;
    if (eq == 0) return false;
    const lhs = if (word[eq - 1] == '+') word[0 .. eq - 1] else word[0..eq];
    if (lhs.len == 0 or !(std.ascii.isAlphabetic(lhs[0]) or lhs[0] == '_')) return false;
    for (lhs[1..]) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    return true;
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

const AliasExpander = struct {
    a: Allocator,
    aliases: []const c.ShellProfile.Alias,
    changed: *bool,
    overflow: *bool,
    incomplete: *?[]const u8,

    const PendingHeredoc = struct {
        delimiter: []const u8,
        quoted: bool,
        strip_tabs: bool,
    };

    const CaseState = enum { expect_in, in_pattern, in_body };

    const SliceResult = struct {
        pos: usize,
        at_cmd: bool,
        hit_rparen: bool = false,
    };

    fn noteIncomplete(e: *AliasExpander, why: []const u8) void {
        if (e.incomplete.* == null) e.incomplete.* = why;
    }

    fn skipContinuations(src: []const u8, start: usize) usize {
        var i = start;
        while (i + 1 < src.len and src[i] == '\\' and src[i + 1] == '\n') i += 2;
        return i;
    }

    fn nextNonContByte(src: []const u8, start: usize) ?struct { ch: u8, pos: usize } {
        const j = skipContinuations(src, start);
        if (j >= src.len) return null;
        return .{ .ch = src[j], .pos = j };
    }

    fn expandSlice(
        e: *AliasExpander,
        src: []const u8,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
        stop_rparen: bool,
    ) Allocator.Error!SliceResult {
        if (e.overflow.*) return .{ .pos = src.len, .at_cmd = false };
        if (depth > max_alias_depth) {
            e.overflow.* = true;
            return .{ .pos = src.len, .at_cmd = false };
        }
        var heredocs: std.ArrayList(PendingHeredoc) = .empty;
        var case_stack: [16]CaseState = undefined;
        var case_depth: usize = 0;
        var subshell_depth: usize = 0;
        var i: usize = 0;
        var at_cmd = true;
        var after_time = false;
        var after_for = false;

        while (i < src.len) {
            if (out.items.len > max_expanded_bytes) {
                e.overflow.* = true;
                return .{ .pos = i, .at_cmd = false };
            }
            if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
                continue;
            }
            const ch = src[i];
            if (ch == ' ' or ch == '\t') {
                try out.append(e.a, ch);
                i += 1;
                continue;
            }
            if (ch == '\n') {
                try out.append(e.a, '\n');
                i += 1;
                if (heredocs.items.len > 0) {
                    i = try e.consumeHeredocs(src, i, heredocs.items, active, depth, out);
                    heredocs.clearRetainingCapacity();
                }
                const top_case: ?CaseState = if (case_depth > 0) case_stack[case_depth - 1] else null;
                at_cmd = top_case != .expect_in and top_case != .in_pattern;
                after_time = false;
                after_for = false;
                continue;
            }
            if (ch == '#') {
                // Comment runs strictly to the next newline; `\<newline>` does not continue it.
                const end = std.mem.findScalarPos(u8, src, i, '\n') orelse src.len;
                try out.appendSlice(e.a, src[i..end]);
                i = end;
                continue;
            }
            if (ch == ';') {
                after_time = false;
                after_for = false;
                const n1 = nextNonContByte(src, i + 1);
                if (n1 != null and (n1.?.ch == ';' or n1.?.ch == '&' or n1.?.ch == '|')) {
                    const c1 = n1.?.ch;
                    i = n1.?.pos + 1;
                    try out.append(e.a, ';');
                    try out.append(e.a, c1);
                    if (c1 == ';') {
                        const n2 = nextNonContByte(src, i);
                        if (n2 != null and n2.?.ch == '&') {
                            try out.append(e.a, '&');
                            i = n2.?.pos + 1;
                        }
                    }
                    if (case_depth > 0 and case_stack[case_depth - 1] == .in_body) {
                        case_stack[case_depth - 1] = .in_pattern;
                        at_cmd = false;
                    } else {
                        at_cmd = true;
                    }
                    continue;
                }
                try out.append(e.a, ';');
                i += 1;
                at_cmd = true;
                continue;
            }
            if (ch == '(') {
                after_time = false;
                const in_case_pat = case_depth > 0 and case_stack[case_depth - 1] == .in_pattern;
                if (!in_case_pat and (at_cmd or after_for)) {
                    if (nextNonContByte(src, i + 1)) |n1| if (n1.ch == '(') {
                        // Arithmetic command `(( expr ))` or `for (( ... ))`:
                        // `<` / `<<` / variables inside are arithmetic, not redirections or commands.
                        after_for = false;
                        try out.appendSlice(e.a, "((");
                        i = try e.expandArithBody(src, n1.pos + 1, active, depth, out);
                        at_cmd = false;
                        continue;
                    };
                }
                after_for = false;
                try out.append(e.a, '(');
                i += 1;
                if (in_case_pat) {
                    at_cmd = false;
                } else {
                    subshell_depth += 1;
                    at_cmd = true;
                }
                continue;
            }
            if (ch == ')') {
                after_time = false;
                after_for = false;
                if (case_depth > 0 and case_stack[case_depth - 1] == .in_pattern) {
                    try out.append(e.a, ')');
                    i += 1;
                    case_stack[case_depth - 1] = .in_body;
                    at_cmd = true;
                    continue;
                }
                if (subshell_depth > 0) {
                    subshell_depth -= 1;
                    try out.append(e.a, ')');
                    i += 1;
                    at_cmd = false;
                    continue;
                }
                if (stop_rparen) {
                    if (heredocs.items.len > 0) e.noteIncomplete("a here-document is not finished");
                    return .{ .pos = i, .at_cmd = at_cmd, .hit_rparen = true };
                }
                try out.append(e.a, ')');
                i += 1;
                at_cmd = false;
                continue;
            }
            if (ch == '&') {
                after_time = false;
                after_for = false;
                const n1 = nextNonContByte(src, i + 1);
                if (n1 != null and n1.?.ch == '>') {
                    // Combined redirection `&>` / `&>>` preserves `at_cmd`.
                    try out.appendSlice(e.a, "&>");
                    i = n1.?.pos + 1;
                    const n2 = nextNonContByte(src, i);
                    if (n2 != null and n2.?.ch == '>') {
                        try out.append(e.a, '>');
                        i = n2.?.pos + 1;
                    }
                    i = try e.scanRedirectTarget(src, i, active, depth, out);
                    continue;
                }
                if (n1 != null and n1.?.ch == '&') {
                    try out.appendSlice(e.a, "&&");
                    i = n1.?.pos + 1;
                } else {
                    try out.append(e.a, '&');
                    i += 1;
                }
                at_cmd = true;
                continue;
            }
            if (ch == '|') {
                after_time = false;
                after_for = false;
                const n1 = nextNonContByte(src, i + 1);
                if (n1 != null and (n1.?.ch == '|' or n1.?.ch == '&')) {
                    try out.append(e.a, '|');
                    try out.append(e.a, n1.?.ch);
                    i = n1.?.pos + 1;
                    at_cmd = true;
                    continue;
                }
                try out.append(e.a, '|');
                i += 1;
                if (case_depth > 0 and case_stack[case_depth - 1] == .in_pattern) {
                    at_cmd = false;
                } else {
                    at_cmd = true;
                }
                continue;
            }
            if (ch == '<' or ch == '>') {
                after_for = false;
                const n1 = nextNonContByte(src, i + 1);
                // Process substitution `<(...)` / `>(...)`
                if (n1 != null and n1.?.ch == '(') {
                    after_time = false;
                    try out.append(e.a, ch);
                    try out.append(e.a, '(');
                    const inner_start = n1.?.pos + 1;
                    const sub = try e.expandSlice(src[inner_start..], active, depth + 1, out, true);
                    i = inner_start + sub.pos;
                    if (sub.hit_rparen and i < src.len and src[i] == ')') {
                        try out.append(e.a, ')');
                        i += 1;
                    } else if (!e.overflow.*) {
                        e.noteIncomplete("parentheses do not match");
                    }
                    at_cmd = false;
                    continue;
                }
                i = try e.scanRedirection(src, i, active, depth, out, &heredocs);
                continue;
            }
            // In zsh, `{cmd;}` starts a command group even without space after `{`,
            // unless it is a brace expansion (`{a,b}` or `{1..3}`).
            if (ch == '{' and at_cmd and !looksLikeBraceExpansion(src[i..])) {
                try out.append(e.a, '{');
                i += 1;
                at_cmd = true;
                after_time = false;
                after_for = false;
                continue;
            }

            // Scan and expand one shell word in a single pass.
            var word_out: std.ArrayList(u8) = .empty;
            var bare_eligible = true;
            var all_digits = true;
            i = try e.scanAndExpandWord(src, i, active, depth, &word_out, &bare_eligible, &all_digits);
            const word = word_out.items;

            // Leading fd number directly before `<` or `>` (`2>/dev/null ls`).
            if (at_cmd and all_digits and word.len > 0) {
                if (nextNonContByte(src, i)) |nb| if (nb.ch == '<' or nb.ch == '>') {
                    try out.appendSlice(e.a, word);
                    continue;
                };
            }

            // Track `case ... in ... esac` transitions before command-word alias checks.
            if (bare_eligible and word.len > 0) {
                if (case_depth > 0 and case_stack[case_depth - 1] == .expect_in and std.mem.eql(u8, word, "in")) {
                    try out.appendSlice(e.a, word);
                    case_stack[case_depth - 1] = .in_pattern;
                    at_cmd = false;
                    after_time = false;
                    after_for = false;
                    continue;
                }
                if (case_depth > 0 and (case_stack[case_depth - 1] == .in_pattern or (at_cmd and case_stack[case_depth - 1] == .in_body)) and std.mem.eql(u8, word, "esac")) {
                    try out.appendSlice(e.a, word);
                    case_depth -= 1;
                    at_cmd = false;
                    after_time = false;
                    after_for = false;
                    continue;
                }
            }

            if (at_cmd and bare_eligible and isBareAliasWord(word)) {
                if (after_time and (std.mem.eql(u8, word, "-p") or std.mem.eql(u8, word, "--"))) {
                    try out.appendSlice(e.a, word);
                    if (std.mem.eql(u8, word, "--")) after_time = false;
                    at_cmd = true;
                    after_for = false;
                    continue;
                }
                after_time = false;
                after_for = false;
                if (!inActive(active, word)) {
                    if (findAlias(e.aliases, word)) |val| {
                        e.changed.* = true;
                        if (depth >= max_alias_depth) {
                            e.overflow.* = true;
                            return .{ .pos = i, .at_cmd = false };
                        }
                        var next_active: [max_alias_depth][]const u8 = undefined;
                        @memcpy(next_active[0..active.len], active);
                        next_active[active.len] = word;
                        const inner = try e.expandSlice(val, next_active[0 .. active.len + 1], depth + 1, out, false);
                        if (e.overflow.*) return .{ .pos = i, .at_cmd = false };
                        at_cmd = inner.at_cmd or (val.len > 0 and (val[val.len - 1] == ' ' or val[val.len - 1] == '\t'));
                        continue;
                    }
                }
                if (std.mem.eql(u8, word, "[[")) {
                    try out.appendSlice(e.a, "[[");
                    i = try e.scanDoubleBracket(src, i, active, depth, out);
                    at_cmd = false;
                    continue;
                }
                if (std.mem.eql(u8, word, "for")) {
                    try out.appendSlice(e.a, word);
                    at_cmd = false;
                    after_for = true;
                    continue;
                }
                if (std.mem.eql(u8, word, "case")) {
                    try out.appendSlice(e.a, word);
                    if (case_depth < case_stack.len) {
                        case_stack[case_depth] = .expect_in;
                        case_depth += 1;
                    } else {
                        e.noteIncomplete("commands are nested too deeply");
                    }
                    at_cmd = false;
                    continue;
                }
                if (isCmdIntroKeyword(word)) {
                    try out.appendSlice(e.a, word);
                    at_cmd = true;
                    after_time = std.mem.eql(u8, word, "time");
                    continue;
                }
            } else {
                after_time = false;
                after_for = false;
            }
            if (at_cmd and isLeadingAssignment(word)) {
                try out.appendSlice(e.a, word);
                at_cmd = true;
                continue;
            }
            try out.appendSlice(e.a, word);
            at_cmd = false;
        }
        if (heredocs.items.len > 0) e.noteIncomplete("a here-document is not finished");
        return .{ .pos = i, .at_cmd = at_cmd };
    }

    fn looksLikeBraceExpansion(s: []const u8) bool {
        if (s.len < 2 or s[0] != '{') return false;
        if (std.mem.findScalar(u8, " \t\n;&|()<>", s[1]) != null) return false;
        var k: usize = 1;
        while (k < s.len) : (k += 1) {
            const ch = s[k];
            if (std.mem.findScalar(u8, " \t\n;&|()<>", ch) != null) return false;
            if (ch == ',') return true;
            if (ch == '.' and k + 1 < s.len and s[k + 1] == '.') return true;
            if (ch == '}') return false;
        }
        return false;
    }

    fn scanRedirection(
        e: *AliasExpander,
        src: []const u8,
        start: usize,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
        heredocs: *std.ArrayList(PendingHeredoc),
    ) Allocator.Error!usize {
        var i = start;
        const c0 = src[i];
        try out.append(e.a, c0);
        i += 1;
        var is_heredoc = false;
        var strip_tabs = false;
        if (nextNonContByte(src, i)) |n1| {
            if (c0 == '<' and n1.ch == '<') {
                try out.append(e.a, '<');
                i = n1.pos + 1;
                if (nextNonContByte(src, i)) |n2| {
                    if (n2.ch == '<') {
                        // Here-string `<<<`: target word expands substitutions, not a heredoc.
                        try out.append(e.a, '<');
                        i = n2.pos + 1;
                    } else if (n2.ch == '-') {
                        try out.append(e.a, '-');
                        i = n2.pos + 1;
                        is_heredoc = true;
                        strip_tabs = true;
                    } else {
                        is_heredoc = true;
                    }
                } else {
                    is_heredoc = true;
                }
            } else if ((c0 == '<' and (n1.ch == '>' or n1.ch == '&')) or
                (c0 == '>' and (n1.ch == '>' or n1.ch == '&' or n1.ch == '|')))
            {
                try out.append(e.a, n1.ch);
                i = n1.pos + 1;
            }
        }
        if (is_heredoc) {
            i = try e.scanHeredocDelimiter(src, i, strip_tabs, out, heredocs);
            return i;
        }
        return e.scanRedirectTarget(src, i, active, depth, out);
    }

    fn scanRedirectTarget(
        e: *AliasExpander,
        src: []const u8,
        start: usize,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
    ) Allocator.Error!usize {
        var i = start;
        while (i < src.len) {
            if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
                continue;
            }
            if (src[i] == ' ' or src[i] == '\t') {
                try out.append(e.a, src[i]);
                i += 1;
                continue;
            }
            break;
        }
        var dummy_bare = true;
        var dummy_digits = true;
        return e.scanAndExpandWord(src, i, active, depth, out, &dummy_bare, &dummy_digits);
    }

    fn scanHeredocDelimiter(
        e: *AliasExpander,
        src: []const u8,
        start: usize,
        strip_tabs: bool,
        out: *std.ArrayList(u8),
        heredocs: *std.ArrayList(PendingHeredoc),
    ) Allocator.Error!usize {
        var i = start;
        while (i < src.len) {
            if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
                continue;
            }
            if (src[i] == ' ' or src[i] == '\t') {
                try out.append(e.a, src[i]);
                i += 1;
                continue;
            }
            break;
        }
        var delim: std.ArrayList(u8) = .empty;
        var quoted = false;
        var bad = false;
        const word_start = i;
        while (i < src.len) {
            if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
                continue;
            }
            const ch = src[i];
            if (std.mem.findScalar(u8, " \t\n;&|()<>", ch) != null) break;
            if (ch == '\\') {
                quoted = true;
                if (i + 1 >= src.len) {
                    e.noteIncomplete("the command ends in a backslash");
                    bad = true;
                    try out.append(e.a, '\\');
                    i += 1;
                    break;
                }
                try out.appendSlice(e.a, src[i .. i + 2]);
                try delim.append(e.a, src[i + 1]);
                i += 2;
            } else if (ch == '\'') {
                quoted = true;
                try out.append(e.a, '\'');
                i += 1;
                const q_start = i;
                while (i < src.len and src[i] != '\'') i += 1;
                try out.appendSlice(e.a, src[q_start..i]);
                try delim.appendSlice(e.a, src[q_start..i]);
                if (i < src.len) {
                    try out.append(e.a, '\'');
                    i += 1;
                } else {
                    e.noteIncomplete("quotes do not match");
                    bad = true;
                }
            } else if (ch == '$' and nextNonContByte(src, i + 1) != null and nextNonContByte(src, i + 1).?.ch == '\'') {
                quoted = true;
                try out.appendSlice(e.a, "$'");
                i = nextNonContByte(src, i + 1).?.pos + 1;
                var closed = false;
                while (i < src.len) {
                    const c1 = src[i];
                    try out.append(e.a, c1);
                    i += 1;
                    if (c1 == '\'') {
                        closed = true;
                        break;
                    }
                    if (c1 == '\\') {
                        if (i >= src.len) break;
                        const esc = src[i];
                        try out.append(e.a, esc);
                        i += 1;
                        switch (esc) {
                            '\'', '"', '\\', '?' => try delim.append(e.a, esc),
                            't' => try delim.append(e.a, '\t'),
                            else => {
                                e.noteIncomplete("this here-document is not supported");
                                bad = true;
                            },
                        }
                    } else {
                        try delim.append(e.a, c1);
                    }
                }
                if (!closed) {
                    e.noteIncomplete("quotes do not match");
                    bad = true;
                }
            } else if (ch == '"' or (ch == '$' and nextNonContByte(src, i + 1) != null and nextNonContByte(src, i + 1).?.ch == '"')) {
                quoted = true;
                if (ch == '$') {
                    // Bash treats `$"EOF"` as `"EOF"`, zsh keeps `$` literal;
                    // mark ambiguous because the two shells disagree on the delimiter.
                    e.noteIncomplete("this here-document is not supported");
                    bad = true;
                    try out.appendSlice(e.a, "$\"");
                    i = nextNonContByte(src, i + 1).?.pos + 1;
                } else {
                    try out.append(e.a, '"');
                    i += 1;
                }
                var closed = false;
                while (i < src.len) {
                    if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
                        i += 2;
                        continue;
                    }
                    const c1 = src[i];
                    if (c1 == '"') {
                        try out.append(e.a, '"');
                        i += 1;
                        closed = true;
                        break;
                    }
                    if (c1 == '\\' and i + 1 < src.len) {
                        const nxt = src[i + 1];
                        try out.appendSlice(e.a, src[i .. i + 2]);
                        if (std.mem.findScalar(u8, "$`\"\\", nxt) != null) {
                            try delim.append(e.a, nxt);
                        } else {
                            try delim.appendSlice(e.a, src[i .. i + 2]);
                        }
                        i += 2;
                    } else {
                        try out.append(e.a, c1);
                        try delim.append(e.a, c1);
                        i += 1;
                    }
                }
                if (!closed) {
                    e.noteIncomplete("quotes do not match");
                    bad = true;
                }
            } else {
                if (ch == '$' or ch == '`') {
                    e.noteIncomplete("this here-document is not supported");
                    bad = true;
                }
                try out.append(e.a, ch);
                try delim.append(e.a, ch);
                i += 1;
            }
        }
        if (i == word_start or delim.items.len == 0) {
            e.noteIncomplete("a redirection has no target");
            return i;
        }
        if (!bad) {
            try heredocs.append(e.a, .{
                .delimiter = delim.items,
                .quoted = quoted,
                .strip_tabs = strip_tabs,
            });
        }
        return i;
    }

    fn consumeHeredocs(
        e: *AliasExpander,
        src: []const u8,
        start: usize,
        heredocs: []const PendingHeredoc,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
    ) Allocator.Error!usize {
        var i = start;
        for (heredocs) |h| {
            const body_start = i;
            var joined: std.ArrayList(u8) = .empty;
            var found = false;
            var body_end = i;
            var delim_line_end = i;
            while (i < src.len) {
                const line_start = i;
                const nl = std.mem.findScalarPos(u8, src, i, '\n') orelse src.len;
                var line = src[line_start..nl];
                if (h.strip_tabs) line = std.mem.trimStart(u8, line, "\t");
                const next_i = @min(nl + 1, src.len);
                if (!h.quoted) {
                    const slashes = line.len - std.mem.trimEnd(u8, line, "\\").len;
                    const continues = slashes % 2 == 1;
                    if (joined.items.len > 0 or continues) {
                        try joined.appendSlice(e.a, line[0 .. line.len - @intFromBool(continues)]);
                        if (std.mem.eql(u8, line, h.delimiter) or (!continues and std.mem.eql(u8, joined.items, h.delimiter))) {
                            e.noteIncomplete("the end of a here-document is ambiguous");
                        }
                        if (!continues) joined.clearRetainingCapacity();
                    }
                }
                if (std.mem.eql(u8, line, h.delimiter)) {
                    body_end = line_start;
                    delim_line_end = next_i;
                    i = next_i;
                    found = true;
                    break;
                }
                i = next_i;
            }
            if (!found) {
                e.noteIncomplete("a here-document is not finished");
                try out.appendSlice(e.a, src[body_start..src.len]);
                return src.len;
            }
            const body = src[body_start..body_end];
            if (h.quoted) {
                try out.appendSlice(e.a, body);
            } else {
                try e.expandHeredocBody(body, active, depth, out);
            }
            try out.appendSlice(e.a, src[body_end..delim_line_end]);
        }
        return i;
    }

    fn scanDoubleBracket(
        e: *AliasExpander,
        src: []const u8,
        start: usize,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
    ) Allocator.Error!usize {
        var i = start;
        while (i < src.len) {
            if (e.overflow.*) return i;
            if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
                continue;
            }
            const ch = src[i];
            if (ch == ' ' or ch == '\t' or ch == '\n') {
                try out.append(e.a, ch);
                i += 1;
                continue;
            }
            if (ch == '&' or ch == '|') {
                try out.append(e.a, ch);
                i += 1;
                if (nextNonContByte(src, i)) |n1| if (n1.ch == ch) {
                    try out.append(e.a, ch);
                    i = n1.pos + 1;
                };
                continue;
            }
            if (ch == '(' or ch == ')' or ch == '<' or ch == '>') {
                try out.append(e.a, ch);
                i += 1;
                continue;
            }
            var word_out: std.ArrayList(u8) = .empty;
            var bare = true;
            var digits = true;
            i = try e.scanAndExpandWord(src, i, active, depth, &word_out, &bare, &digits);
            try out.appendSlice(e.a, word_out.items);
            if (bare and std.mem.eql(u8, word_out.items, "]]")) return i;
            if (word_out.items.len == 0 and i < src.len) {
                try out.append(e.a, src[i]);
                i += 1;
            }
        }
        e.noteIncomplete("a control structure is not finished");
        return i;
    }

    fn expandHeredocBody(
        e: *AliasExpander,
        body: []const u8,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
    ) Allocator.Error!void {
        var i: usize = 0;
        while (i < body.len) {
            if (e.overflow.*) return;
            const ch = body[i];
            if (ch == '\\' and i + 1 < body.len) {
                if (body[i + 1] == '\n') {
                    i += 2;
                    continue;
                }
                try out.appendSlice(e.a, body[i .. i + 2]);
                i += 2;
                continue;
            }
            if (ch == '$') {
                if (nextNonContByte(body, i + 1)) |nb| {
                    if (nb.ch == '(') {
                        i = try e.expandDollarParenAt(body, nb.pos, active, depth, out);
                        continue;
                    }
                    if (nb.ch == '{') {
                        i = try e.expandParamBraceAt(body, nb.pos + 1, active, depth, out);
                        continue;
                    }
                }
            }
            if (ch == '`') {
                i = try e.expandBacktick(body, i, active, depth, out, false);
                continue;
            }
            try out.append(e.a, ch);
            i += 1;
        }
    }

    fn scanAndExpandWord(
        e: *AliasExpander,
        src: []const u8,
        start: usize,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
        bare_eligible: *bool,
        all_digits: *bool,
    ) Allocator.Error!usize {
        var i = start;
        while (i < src.len) {
            if (e.overflow.*) return i;
            if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
                continue;
            }
            const c0 = src[i];
            if (std.mem.findScalar(u8, " \t\n;&|()<>", c0) != null) break;
            if (c0 == '\'') {
                bare_eligible.* = false;
                all_digits.* = false;
                try out.append(e.a, '\'');
                i += 1;
                const q_start = i;
                while (i < src.len and src[i] != '\'') i += 1;
                try out.appendSlice(e.a, src[q_start..i]);
                if (i < src.len) {
                    try out.append(e.a, '\'');
                    i += 1;
                } else {
                    e.noteIncomplete("quotes do not match");
                }
                continue;
            }
            if (c0 == '"') {
                bare_eligible.* = false;
                all_digits.* = false;
                i = try e.scanDoubleQuote(src, i, active, depth, out);
                continue;
            }
            if (c0 == '\\') {
                bare_eligible.* = false;
                all_digits.* = false;
                if (i + 1 >= src.len) {
                    e.noteIncomplete("the command ends in a backslash");
                    try out.append(e.a, '\\');
                    i += 1;
                    break;
                }
                try out.appendSlice(e.a, src[i .. i + 2]);
                i += 2;
                continue;
            }
            if (c0 == '$') {
                bare_eligible.* = false;
                all_digits.* = false;
                if (nextNonContByte(src, i + 1)) |nb| {
                    if (nb.ch == '\'') {
                        i = try e.scanAnsiSingleQuoteFrom(src, nb.pos + 1, out);
                        continue;
                    }
                    if (nb.ch == '"') {
                        try out.append(e.a, '$');
                        i = try e.scanDoubleQuote(src, nb.pos, active, depth, out);
                        continue;
                    }
                    if (nb.ch == '(') {
                        i = try e.expandDollarParenAt(src, nb.pos, active, depth, out);
                        continue;
                    }
                    if (nb.ch == '{') {
                        i = try e.expandParamBraceAt(src, nb.pos + 1, active, depth, out);
                        continue;
                    }
                }
                try out.append(e.a, '$');
                i += 1;
                continue;
            }
            if (c0 == '`') {
                bare_eligible.* = false;
                all_digits.* = false;
                i = try e.expandBacktick(src, i, active, depth, out, false);
                continue;
            }
            if (!std.ascii.isDigit(c0)) all_digits.* = false;
            switch (c0) {
                '/', '$', '=', '{', '}' => bare_eligible.* = false,
                else => {},
            }
            try out.append(e.a, c0);
            i += 1;
        }
        return i;
    }

    fn scanAnsiSingleQuoteFrom(e: *AliasExpander, src: []const u8, body_start: usize, out: *std.ArrayList(u8)) Allocator.Error!usize {
        var i = body_start;
        try out.appendSlice(e.a, "$'");
        while (i < src.len) {
            const ch = src[i];
            try out.append(e.a, ch);
            i += 1;
            if (ch == '\'') return i;
            if (ch == '\\') {
                if (i >= src.len) {
                    e.noteIncomplete("quotes do not match");
                    return i;
                }
                try out.append(e.a, src[i]);
                i += 1;
            }
        }
        e.noteIncomplete("quotes do not match");
        return i;
    }

    fn scanDoubleQuote(
        e: *AliasExpander,
        src: []const u8,
        start: usize,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
    ) Allocator.Error!usize {
        var i = start + 1;
        try out.append(e.a, '"');
        while (i < src.len) {
            if (e.overflow.*) return i;
            if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
                continue;
            }
            const ch = src[i];
            if (ch == '"') {
                try out.append(e.a, '"');
                return i + 1;
            }
            if (ch == '\\') {
                if (i + 1 >= src.len) {
                    e.noteIncomplete("quotes do not match");
                    try out.append(e.a, '\\');
                    return i + 1;
                }
                try out.appendSlice(e.a, src[i .. i + 2]);
                i += 2;
                continue;
            }
            if (ch == '$') {
                if (nextNonContByte(src, i + 1)) |nb| {
                    if (nb.ch == '(') {
                        i = try e.expandDollarParenAt(src, nb.pos, active, depth, out);
                        continue;
                    }
                    if (nb.ch == '{') {
                        i = try e.expandParamBraceAt(src, nb.pos + 1, active, depth, out);
                        continue;
                    }
                }
            }
            if (ch == '`') {
                i = try e.expandBacktick(src, i, active, depth, out, true);
                continue;
            }
            try out.append(e.a, ch);
            i += 1;
        }
        e.noteIncomplete("quotes do not match");
        return i;
    }

    /// Expands `$(...)` or `$((...))` where `src[open_paren] == '('`.
    fn expandDollarParenAt(
        e: *AliasExpander,
        src: []const u8,
        open_paren: usize,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
    ) Allocator.Error!usize {
        if (nextNonContByte(src, open_paren + 1)) |n2| if (n2.ch == '(') {
            try out.appendSlice(e.a, "$((");
            return e.expandArithBody(src, n2.pos + 1, active, depth, out);
        };
        try out.appendSlice(e.a, "$(");
        const inner_start = open_paren + 1;
        const sub = try e.expandSlice(src[inner_start..], active, depth + 1, out, true);
        var i = inner_start + sub.pos;
        if (sub.hit_rparen and i < src.len and src[i] == ')') {
            try out.append(e.a, ')');
            i += 1;
        } else if (!e.overflow.*) {
            e.noteIncomplete("parentheses do not match");
        }
        return i;
    }

    fn expandArithBody(
        e: *AliasExpander,
        src: []const u8,
        body_start: usize,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
    ) Allocator.Error!usize {
        var i = body_start;
        var paren: usize = 0;
        while (i < src.len) {
            if (e.overflow.*) return i;
            if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
                continue;
            }
            const ch = src[i];
            if (ch == '(') {
                paren += 1;
                try out.append(e.a, '(');
                i += 1;
            } else if (ch == ')') {
                if (paren == 0) {
                    if (nextNonContByte(src, i + 1)) |n1| if (n1.ch == ')') {
                        try out.appendSlice(e.a, "))");
                        return n1.pos + 1;
                    };
                    e.noteIncomplete("parentheses do not match");
                    try out.append(e.a, ')');
                    return i + 1;
                }
                paren -= 1;
                try out.append(e.a, ')');
                i += 1;
            } else if (ch == '$') {
                if (nextNonContByte(src, i + 1)) |nb| {
                    if (nb.ch == '\'') {
                        i = try e.scanAnsiSingleQuoteFrom(src, nb.pos + 1, out);
                        continue;
                    }
                    if (nb.ch == '"') {
                        try out.append(e.a, '$');
                        i = try e.scanDoubleQuote(src, nb.pos, active, depth, out);
                        continue;
                    }
                    if (nb.ch == '(') {
                        i = try e.expandDollarParenAt(src, nb.pos, active, depth, out);
                        continue;
                    }
                    if (nb.ch == '{') {
                        i = try e.expandParamBraceAt(src, nb.pos + 1, active, depth, out);
                        continue;
                    }
                }
                try out.append(e.a, '$');
                i += 1;
            } else if (ch == '`') {
                i = try e.expandBacktick(src, i, active, depth, out, false);
            } else if (ch == '\'') {
                try out.append(e.a, '\'');
                i += 1;
                const qs = i;
                while (i < src.len and src[i] != '\'') i += 1;
                try out.appendSlice(e.a, src[qs..i]);
                if (i < src.len) {
                    try out.append(e.a, '\'');
                    i += 1;
                } else {
                    e.noteIncomplete("quotes do not match");
                }
            } else if (ch == '"') {
                i = try e.scanDoubleQuote(src, i, active, depth, out);
            } else if (ch == '\\') {
                if (i + 1 >= src.len) {
                    e.noteIncomplete("the command ends in a backslash");
                    try out.append(e.a, '\\');
                    return i + 1;
                }
                try out.appendSlice(e.a, src[i .. i + 2]);
                i += 2;
            } else {
                try out.append(e.a, ch);
                i += 1;
            }
        }
        e.noteIncomplete("parentheses do not match");
        return i;
    }

    fn expandParamBraceAt(
        e: *AliasExpander,
        src: []const u8,
        body_start: usize,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
    ) Allocator.Error!usize {
        if (depth > max_alias_depth) {
            e.overflow.* = true;
            return src.len;
        }
        try out.appendSlice(e.a, "${");
        var i = body_start;
        while (i < src.len) {
            if (e.overflow.*) return i;
            if (src[i] == '\\' and i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
                continue;
            }
            const ch = src[i];
            if (ch == '}') {
                try out.append(e.a, '}');
                return i + 1;
            }
            if (ch == '\\') {
                if (i + 1 >= src.len) {
                    e.noteIncomplete("braces do not match");
                    try out.append(e.a, '\\');
                    return i + 1;
                }
                try out.appendSlice(e.a, src[i .. i + 2]);
                i += 2;
                continue;
            }
            if (ch == '\'') {
                try out.append(e.a, '\'');
                i += 1;
                const qs = i;
                while (i < src.len and src[i] != '\'') i += 1;
                try out.appendSlice(e.a, src[qs..i]);
                if (i < src.len) {
                    try out.append(e.a, '\'');
                    i += 1;
                } else {
                    e.noteIncomplete("quotes do not match");
                }
                continue;
            }
            if (ch == '"') {
                i = try e.scanDoubleQuote(src, i, active, depth, out);
                continue;
            }
            if (ch == '$') {
                if (nextNonContByte(src, i + 1)) |nb| {
                    if (nb.ch == '\'') {
                        i = try e.scanAnsiSingleQuoteFrom(src, nb.pos + 1, out);
                        continue;
                    }
                    if (nb.ch == '"') {
                        try out.append(e.a, '$');
                        i = try e.scanDoubleQuote(src, nb.pos, active, depth, out);
                        continue;
                    }
                    if (nb.ch == '(') {
                        i = try e.expandDollarParenAt(src, nb.pos, active, depth, out);
                        continue;
                    }
                    if (nb.ch == '{') {
                        i = try e.expandParamBraceAt(src, nb.pos + 1, active, depth + 1, out);
                        continue;
                    }
                }
                try out.append(e.a, '$');
                i += 1;
                continue;
            }
            if (ch == '`') {
                i = try e.expandBacktick(src, i, active, depth, out, false);
                continue;
            }
            try out.append(e.a, ch);
            i += 1;
        }
        e.noteIncomplete("braces do not match");
        return i;
    }

    fn expandBacktick(
        e: *AliasExpander,
        src: []const u8,
        start: usize,
        active: []const []const u8,
        depth: u8,
        out: *std.ArrayList(u8),
        in_double_quote: bool,
    ) Allocator.Error!usize {
        var i = start + 1;
        var inner_raw: std.ArrayList(u8) = .empty;
        var closed = false;
        while (i < src.len) {
            const ch = src[i];
            if (ch == '`') {
                i += 1;
                closed = true;
                break;
            }
            if (ch == '\\' and i + 1 < src.len) {
                const nxt = src[i + 1];
                if (nxt == '\n') {
                    i += 2;
                    continue;
                }
                if (nxt == '`' or nxt == '\\' or nxt == '$' or (in_double_quote and nxt == '"')) {
                    try inner_raw.append(e.a, nxt);
                    i += 2;
                    continue;
                }
            }
            try inner_raw.append(e.a, ch);
            i += 1;
        }
        if (!closed) {
            e.noteIncomplete("quotes do not match");
            try out.appendSlice(e.a, src[start..i]);
            return i;
        }
        var sub_out: std.ArrayList(u8) = .empty;
        const before_changed = e.changed.*;
        _ = try e.expandSlice(inner_raw.items, active, depth + 1, &sub_out, false);
        if (e.changed.* != before_changed) {
            // Emit as `$(...)` so expanded aliases with quotes or backslashes parse cleanly.
            try out.appendSlice(e.a, "$(");
            try out.appendSlice(e.a, sub_out.items);
            try out.append(e.a, ')');
        } else {
            try out.appendSlice(e.a, src[start..i]);
        }
        return i;
    }
};

/// Returns the first profile function name invoked by any command without
/// bypassing functions via `command`, `builtin`, an external exec wrapper,
/// or a path containing `/`.
fn shadowedProfileFunction(x: analyze.Analysis, functions: []const []const u8) ?[]const u8 {
    if (functions.len == 0) return null;
    for (x.commands) |cmd| {
        if (cmd.words.len == 0) continue;
        // Skip only shell precommand modifiers that still dispatch to shell functions.
        var idx: usize = 0;
        while (idx < cmd.words.len and cmd.words[idx].literal()) {
            const w = cmd.words[idx].value;
            if (analyze.oneOf(&.{ "time", "noglob", "nocorrect", "!" }, w)) {
                idx += 1;
                if (std.mem.eql(u8, w, "time")) {
                    while (idx < cmd.words.len and cmd.words[idx].literal() and
                        (std.mem.eql(u8, cmd.words[idx].value, "-p") or std.mem.eql(u8, cmd.words[idx].value, "--")))
                    {
                        idx += 1;
                    }
                }
                continue;
            }
            break;
        }
        if (idx >= cmd.words.len) continue;
        const first = cmd.words[idx];
        if (!first.literal() or first.value.len == 0) continue;
        if (std.mem.findScalar(u8, first.value, '/') != null) continue;
        if (analyze.oneOf(functions, first.value)) return first.value;
    }
    return null;
}

/// Analyzes `command` with user-profile alias expansion and function-shadowing checks.
pub fn analyzeEffective(a: Allocator, command: []const u8, profile: c.ShellProfile) Allocator.Error!Effective {
    const raw = try analyze.analyze(a, command);
    const exp = try expandAliases(a, command, profile.aliases);
    var eff_analysis = if (exp.changed and !exp.overflow)
        try analyze.analyze(a, exp.text)
    else
        raw;
    if (exp.overflow and eff_analysis.incomplete == null) {
        eff_analysis.incomplete = "alias expansion exceeded maximum depth";
    }
    if (exp.incomplete) |why| if (eff_analysis.incomplete == null) {
        eff_analysis.incomplete = why;
    };
    const shadowed_fn = shadowedProfileFunction(eff_analysis, profile.functions);
    const fn_shadow = shadowed_fn != null;
    if (fn_shadow and eff_analysis.incomplete == null) {
        eff_analysis.incomplete = "the command invokes a shell function from the user's profile";
    }
    return .{
        .raw = raw,
        .analysis = eff_analysis,
        .command = if (exp.changed and !exp.overflow) exp.text else command,
        .alias_expanded = exp.changed,
        .function_shadow = fn_shadow,
        .shadowed_function = shadowed_fn,
        .alias_incomplete = exp.overflow or exp.incomplete != null,
    };
}

fn deny(kind: @FieldType(c.Reason, "kind"), message: []const u8) c.Decision {
    return .{ .deny = .{ .kind = kind, .message = message } };
}

/// What holds even after an approval: sealed directories and deny rules.
pub fn denied(a: Allocator, in: Input, x: analyze.Analysis) Allocator.Error!?c.Decision {
    const eff = try analyzeEffective(a, in.command, in.profile);
    _ = x;
    return deniedEffective(a, in, eff);
}

fn deniedEffective(a: Allocator, in: Input, eff: Effective) Allocator.Error!?c.Decision {
    if (std.mem.trim(u8, in.command, " \t\r\n").len == 0) return deny(.other, "No command was provided, so it cannot be checked.");
    if (try sealedTarget(a, in, eff.raw)) |message| return deny(.safety_check, message);
    if (eff.alias_expanded) {
        if (try sealedTarget(a, in, eff.analysis)) |message| return deny(.safety_check, message);
    }
    if (in.s.deny.len == 0) return null;
    if (try matchingEffective(a, in, eff, .deny)) |r| return deny(.rule, try std.fmt.allocPrint(a, "Command denied by {s} rule: {s}", .{ r.source.wireName(), in.command }));
    if (try writeDenyForAnalysis(a, in, eff.raw)) |d| return d;
    if (eff.alias_expanded) {
        if (try writeDenyForAnalysis(a, in, eff.analysis)) |d| return d;
    }
    if (in.s.hasContentRule(.deny, "Read")) {
        const table = try readonly.parseTable(a);
        if (try readDenyForAnalysis(a, in, table, eff.raw)) |d| return d;
        if (eff.alias_expanded) {
            if (try readDenyForAnalysis(a, in, table, eff.analysis)) |d| return d;
        }
    }
    return null;
}

fn writeDenyForAnalysis(a: Allocator, in: Input, x: analyze.Analysis) Allocator.Error!?c.Decision {
    for (x.commands) |*cmd| {
        const here = try withDirectory(a, in, x, cmd);
        for (cmd.redirects) |r| {
            if (!r.writes() or !r.target.literal()) continue;
            const facts = try resolve(a, here, r.target.value);
            if (try paths.writeDeny(a, in.s, in.w, facts)) |reason| return .{ .deny = reason };
        }
    }
    return null;
}

fn readDenyForAnalysis(a: Allocator, in: Input, table: anytype, x: analyze.Analysis) Allocator.Error!?c.Decision {
    var targets: std.ArrayList([]const u8) = .empty;
    for (x.execs) |e| {
        var here = try withDirectory(a, in, x, e.command);
        var words = e.words;
        if (std.mem.eql(u8, e.name, "git")) {
            const at = danger.gitCommand(e);
            if (at > 1 and at < e.words.len) {
                var i: usize = 1;
                while (i < at) : (i += 1) {
                    const v = e.words[i].value;
                    if (std.mem.eql(u8, v, "-C") and i + 1 < at) {
                        i += 1;
                        try applyGitChdir(a, in.s.home, &here, e.words[i].value, e.words[i].literal());
                    } else if (std.mem.startsWith(u8, v, "-C") and v.len > 2) {
                        try applyGitChdir(a, in.s.home, &here, v[2..], e.words[i].literal());
                    } else if (analyze.oneOf(&.{ "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env" }, v) and i + 1 < at) {
                        i += 1;
                    }
                }
                var stripped: std.ArrayList(Word) = .empty;
                try stripped.append(a, e.words[0]);
                try stripped.appendSlice(a, e.words[at..]);
                words = stripped.items;
            }
        }
        targets.clearRetainingCapacity();
        try readonly.readTargets(a, table, words, &targets);
        for (targets.items) |p| {
            const facts = try resolve(a, here, p);
            if (try paths.readDeny(a, in.s, in.w, facts)) |reason| return .{ .deny = reason };
        }
    }
    return null;
}

fn applyGitChdir(a: Allocator, home: []const u8, here: *Input, dir: []const u8, is_literal: bool) Allocator.Error!void {
    if (!is_literal) {
        here.cwd_known = false;
        return;
    }
    if (dir.len > 0 and dir[0] == '~' and (dir.len == 1 or dir[1] == '/')) {
        here.cwd = try std.fs.path.resolve(a, &.{ home, std.mem.trimStart(u8, dir[1..], "/") });
        here.cwd_known = true;
    } else {
        here.cwd = try std.fs.path.resolve(a, &.{ here.cwd, dir });
        here.cwd_known = here.cwd_known or (dir.len > 0 and dir[0] == '/');
    }
}

pub const plan_bash_deny_text = "Plan mode is active: only read-only shell commands are allowed.";
pub const plan_git_program_deny_text = "Plan mode is active: this repository configures git to run external programs, which is not allowed in plan mode.";

/// Plan-mode Bash check: never honors Bash allow rules; only commands proven
/// read-only by `readonly.check` (with safe git config) may run.
pub fn checkPlan(a: Allocator, in: Input) Allocator.Error!c.Decision {
    const eff = try analyzeEffective(a, in.command, in.profile);
    const x = eff.analysis;
    if (try deniedEffective(a, in, eff)) |d| return d;
    const v = try readonly.check(a, x) orelse return deny(.mode, plan_bash_deny_text);
    if (try matchingEffective(a, in, eff, .ask)) |r|
        return .{ .ask = .{ .reason = .{ .kind = .rule, .message = try std.fmt.allocPrint(a, "A {s} rule requires confirmation: {s}", .{ r.source.wireName(), r.text }) } } };
    var d = try readOnlyPlan(a, in, v);
    if (eff.alias_expanded) {
        if (try readonly.check(a, eff.raw)) |raw_v| {
            d = stricterDecision(d, try readOnlyPlan(a, in, raw_v));
        }
    }
    return d;
}

/// Plan-mode recheck after an approval (for example reading outside cwd):
/// a command that is not read-only or reads a denied path is still denied.
pub fn planDenied(a: Allocator, in: Input, x_ignored: analyze.Analysis) Allocator.Error!?c.Decision {
    _ = x_ignored;
    const eff = try analyzeEffective(a, in.command, in.profile);
    const x = eff.analysis;
    if (try deniedEffective(a, in, eff)) |d| return d;
    const v = try readonly.check(a, x) orelse return deny(.mode, plan_bash_deny_text);
    for (v.reads) |p| if (try paths.readDeny(a, in.s, in.w, try resolve(a, in, p))) |r| return .{ .deny = r };
    if (v.uses_git and try readonly.gitRunsPrograms(a, in.io, in.env, in.cwd, in.cancel)) return deny(.mode, plan_git_program_deny_text);
    if (eff.alias_expanded) {
        if (try readonly.check(a, eff.raw)) |raw_v| {
            for (raw_v.reads) |p| if (try paths.readDeny(a, in.s, in.w, try resolve(a, in, p))) |r| return .{ .deny = r };
            if (raw_v.uses_git and try readonly.gitRunsPrograms(a, in.io, in.env, in.cwd, in.cancel)) return deny(.mode, plan_git_program_deny_text);
        }
    }
    return null;
}

fn readOnlyPlan(a: Allocator, in: Input, v: readonly.Verdict) Allocator.Error!c.Decision {
    var question: ?c.Decision = null;
    for (v.reads) |p| switch (try paths.checkRead(a, in.s, in.w, in.internal, try resolve(a, in, p))) {
        .allow => {},
        .deny => |r| return .{ .deny = r },
        // Never fillable by a broad Bash allow rule in plan mode.
        .ask => |q| question = question orelse .{ .ask = .{ .reason = .{ .kind = .other, .message = q.reason.message }, .fillable = false } },
    };
    if (v.uses_git and try readonly.gitRunsPrograms(a, in.io, in.env, in.cwd, in.cancel)) return deny(.mode, plan_git_program_deny_text);
    if (question) |q| return q;
    return .{ .allow = .{} };
}

pub fn check(a: Allocator, in: Input) Allocator.Error!c.Decision {
    const eff = try analyzeEffective(a, in.command, in.profile);
    const x = eff.analysis;
    if (try deniedEffective(a, in, eff)) |d| return d;

    const removal_ctx: removal.Context = .{
        .io = in.io,
        .cwd = in.cwd,
        .home = in.s.home,
        .workspace = try std.mem.concat(a, []const u8, &.{ &.{in.w.root}, in.w.read_roots, in.w.write_roots, in.w.sealed }),
    };
    const removal_why = (try removal.check(a, eff.raw, removal_ctx)) orelse
        if (eff.alias_expanded) try removal.check(a, x, removal_ctx) else null;
    if (removal_why) |why|
        return .{ .ask = .{ .reason = .{ .kind = .safety_check, .message = why, .decision_point = "shell.dangerous_removal.ask" }, .bypass_immune = true } };
    const incomplete_why = x.incomplete orelse eff.raw.incomplete;
    if (incomplete_why) |why| if (removal.maybeUnparsedRemoval(in.command) or (eff.alias_expanded and removal.maybeUnparsedRemoval(eff.command)))
        return .{ .ask = .{ .reason = .{
            .kind = .safety_check,
            .message = try std.fmt.allocPrint(a, "This command mentions rm or rmdir and cannot be analyzed for dangerous removals, because {s}. This requires explicit approval and cannot be auto-allowed by permission rules.", .{why}),
            .decision_point = "shell.dangerous_removal.ask",
        }, .bypass_immune = true } };
    if (incomplete_why) |why| if (in.s.hasContentRule(.deny, in.tool) or in.s.hasContentRule(.ask, in.tool))
        return .{ .ask = .{ .reason = .{
            .kind = .safety_check,
            .message = try std.fmt.allocPrint(a, "This command cannot be compared with the deny and ask rules, because {s}.", .{why}),
        }, .bypass_immune = true } };
    if (try matchingEffective(a, in, eff, .ask)) |r|
        return .{ .ask = .{ .reason = .{ .kind = .rule, .message = try std.fmt.allocPrint(a, "A {s} rule requires confirmation: {s}", .{ r.source.wireName(), r.text }) } } };

    const danger_warning = danger.check(eff.raw) orelse
        (if (eff.alias_expanded) danger.check(x) else null) orelse
        (if (incomplete_why != null) (danger.checkUnparsed(eff.command) orelse danger.checkUnparsed(in.command)) else null);
    const dangerous: ?c.Decision = if (danger_warning) |warning| .{ .ask = .{ .reason = .{
        .kind = .safety_check,
        .message = try std.fmt.allocPrint(a, "This command {s}.", .{warning}),
    } } } else null;
    switch (if (eff.function_shadow or eff.alias_incomplete) .none else try allowedBy(a, in.s, in.tool, x, eff.command)) {
        // The rule names the redirections as well.
        .exact => return dangerous orelse .{ .allow = .{ .explicit = true } },
        .pattern => {
            if (dangerous) |d| return d;
            // The rule grants the program, not the files it is pointed at.
            const d = try redirectionsEffective(a, in, eff) orelse return .{ .allow = .{ .explicit = true } };
            return if (d == .ask and d.ask.fillable) .{ .allow = .{ .explicit = true } } else d;
        },
        .none => {},
    }
    const raw_read: ?c.Decision = if (eff.alias_expanded or eff.function_shadow)
        if (try readonly.check(a, eff.raw)) |raw_v| try readOnly(a, in, raw_v) else null
    else
        null;
    if (try readonly.check(a, x)) |v| {
        const eff_read = try readOnly(a, in, v);
        return if (raw_read) |rr| stricterDecision(eff_read, rr) else eff_read;
    }
    if (dangerous) |d| return d;
    if (raw_read) |rr| if (rr == .deny or (rr == .ask and !rr.ask.fillable)) return rr;
    if (try redirectionsEffective(a, in, eff)) |d| if (d == .deny or !d.ask.fillable) return d;
    if (incomplete_why != null and (hasUnparsedWriteRedirect(in.command) or (eff.alias_expanded and hasUnparsedWriteRedirect(eff.command))))
        return .{ .ask = .{
            .reason = .{
                .kind = .safety_check,
                .message = try std.fmt.allocPrint(a, "The file this command writes to cannot be determined: {s}", .{in.command}),
            },
        } };
    return bashAsk(a, in, eff, null);
}

/// The ordinary question. `file` is what a redirection needs.
fn bashAsk(a: Allocator, in: Input, eff: Effective, file: ?c.Decision) Allocator.Error!c.Decision {
    const x = eff.analysis;
    if (file) |d| if (d == .deny or !d.ask.fillable) return d;
    const raw_allowed = (eff.function_shadow or eff.alias_expanded) and
        (try allowedBy(a, in.s, in.tool, eff.raw, in.command)) != .none;
    const message = if (raw_allowed and eff.function_shadow and eff.alias_expanded)
        try std.fmt.allocPrint(
            a,
            "Allow {s} to run: {s}? Profile alias expansion turned this command into `{s}`, which invokes shell function `{s}` from your profile, so explicit allow rules for the raw command do not auto-allow it (use `command {s}` or a full path to bypass the function).",
            .{ in.tool, in.command, eff.command, eff.shadowed_function.?, eff.shadowed_function.? },
        )
    else if (raw_allowed and eff.function_shadow)
        try std.fmt.allocPrint(
            a,
            "Allow {s} to run: {s}? `{s}` is a shell function from your profile, so explicit allow rules for it do not auto-allow it because function bodies are not inspected (use `command {s}` or a full path to bypass the function).",
            .{ in.tool, in.command, eff.shadowed_function.?, eff.shadowed_function.? },
        )
    else if (raw_allowed and eff.alias_expanded)
        try std.fmt.allocPrint(
            a,
            "Allow {s} to run: {s}? Profile alias expansion turned this command into `{s}`, which is not covered by your allow rules (allow the expanded command or prefix with `\\` to bypass the alias).",
            .{ in.tool, in.command, eff.command },
        )
    else
        try std.fmt.allocPrint(a, "Allow {s} to run: {s}?", .{ in.tool, in.command });
    return .{
        .ask = .{
            .reason = .{ .kind = .other, .message = message },
            // A tool-level allow covers unparsed syntax only when no
            // content rule or worktree seal could be bypassed.
            .fillable = (x.incomplete == null and eff.raw.incomplete == null) or canFillIncomplete(in),
            .suggestions = try suggestions(a, in.tool, in.command, x),
        },
    };
}

fn canFillIncomplete(in: Input) bool {
    if (in.w.sealed.len > 0) return false;
    if (hasRestrictedContentRule(in.s, in.tool)) return false;
    return true;
}

/// Content rules that an unparsed command could bypass if a tool-level allow
/// filled the ask without full AST analysis.
fn hasRestrictedContentRule(s: *const Snapshot, tool: []const u8) bool {
    for (s.deny) |r| {
        if (r.content == null) continue;
        if (shellRuleMatches(r.tool, tool) or analyze.oneOf(&.{ "Read", "Edit", "Write" }, r.tool)) return true;
    }
    for (s.ask) |r| {
        if (r.content == null) continue;
        if (shellRuleMatches(r.tool, tool) or analyze.oneOf(&.{ "Edit", "Write" }, r.tool)) return true;
    }
    return false;
}

fn shellRuleMatches(rule_tool: []const u8, tool: []const u8) bool {
    return std.mem.eql(u8, rule_tool, tool) or std.mem.eql(u8, rule_tool, "*");
}

fn hasShellContentRule(s: *const Snapshot, behavior: c.RuleBehavior, tool: []const u8) bool {
    return s.hasContentRule(behavior, tool) or s.hasContentRule(behavior, "*");
}

/// Conservative scan for unquoted output redirections (`>`, `>>`, `>|`, `&>`,
/// `&>>`, `<>`, `>& file`, `>(...)`) in a command `parse.zig` could not finish.
/// Also checks command substitutions inside double quotes (`"$(...)"`, `` "`...`" ``).
/// Ignores fd duplications (`2>&1`, `>&-`), `/dev/null`, and plain arithmetic
/// (`$((a >> 1))`, `((a > b))`).
fn hasUnparsedWriteRedirect(cmd: []const u8) bool {
    return hasUnparsedWriteRedirectDepth(cmd, 0);
}

fn hasUnparsedWriteRedirectDepth(cmd: []const u8, depth: u8) bool {
    if (depth > 8) return true;
    var i: usize = 0;
    var in_single = false;
    var in_double = false;
    while (i < cmd.len) {
        const ch = cmd[i];
        if (in_single) {
            if (ch == '\'') in_single = false;
            i += 1;
            continue;
        }
        if (ch == '\\') {
            i += @min(2, cmd.len - i);
            continue;
        }
        if (ch == '"') {
            in_double = !in_double;
            i += 1;
            continue;
        }
        if (in_double) {
            if (ch == '$' and i + 1 < cmd.len and cmd[i + 1] == '(') {
                if (i + 2 < cmd.len and cmd[i + 2] == '(') {
                    if (skipPlainArithmetic(cmd, i + 3)) |after| {
                        i = after;
                        continue;
                    }
                }
                const end = matchingParen(cmd, i + 2) orelse return true;
                if (hasUnparsedWriteRedirectDepth(cmd[i + 2 .. end], depth + 1)) return true;
                i = end + 1;
                continue;
            }
            if (ch == '`') {
                const end = matchingBacktick(cmd, i + 1) orelse return true;
                if (hasUnparsedWriteRedirectDepth(cmd[i + 1 .. end], depth + 1)) return true;
                i = end + 1;
                continue;
            }
            i += 1;
            continue;
        }
        if (ch == '\'') {
            in_single = true;
            i += 1;
            continue;
        }
        if (ch == '#' and (i == 0 or std.mem.findScalar(u8, " \t\n;&|()", cmd[i - 1]) != null)) {
            while (i < cmd.len and cmd[i] != '\n') i += 1;
            continue;
        }
        // Skip plain arithmetic `$(( ... ))` and `(( ... ))` when they contain no
        // nested command substitution (`$(` or backtick), so `>` / `>>` arithmetic ops pass.
        if (ch == '$' and i + 2 < cmd.len and cmd[i + 1] == '(' and cmd[i + 2] == '(') {
            if (skipPlainArithmetic(cmd, i + 3)) |after| {
                i = after;
                continue;
            }
        }
        if (ch == '(' and i + 1 < cmd.len and cmd[i + 1] == '(' and (i == 0 or std.mem.findScalar(u8, " \t\n;&|()", cmd[i - 1]) != null)) {
            if (skipPlainArithmetic(cmd, i + 2)) |after| {
                i = after;
                continue;
            }
        }
        if (ch == '>') {
            if (i + 1 < cmd.len and cmd[i + 1] == '(') return true; // process substitution
            if (i + 1 < cmd.len and cmd[i + 1] == '&') {
                var k = i + 2;
                while (k < cmd.len and (cmd[k] == ' ' or cmd[k] == '\t')) k += 1;
                const fd_start = k;
                while (k < cmd.len and std.ascii.isDigit(cmd[k])) k += 1;
                if (k < cmd.len and cmd[k] == '-') k += 1;
                if (k > fd_start and (k == cmd.len or isRedirectDelim(cmd[k]))) {
                    i = k;
                    continue;
                }
                return true;
            }
            var k = i + 1;
            if (k < cmd.len and (cmd[k] == '>' or cmd[k] == '|')) k += 1;
            while (k < cmd.len and (cmd[k] == ' ' or cmd[k] == '\t')) k += 1;
            if (skipDevNull(cmd, k)) |after| {
                i = after;
                continue;
            }
            return true;
        }
        i += 1;
    }
    return false;
}

fn matchingParen(cmd: []const u8, start: usize) ?usize {
    var i = start;
    var depth: usize = 0;
    var in_single = false;
    var in_double = false;
    while (i < cmd.len) : (i += 1) {
        const ch = cmd[i];
        if (in_single) {
            if (ch == '\'') in_single = false;
            continue;
        }
        if (ch == '\\' and i + 1 < cmd.len) {
            i += 1;
            continue;
        }
        if (ch == '"') {
            in_double = !in_double;
            continue;
        }
        if (in_double) continue;
        if (ch == '\'') {
            in_single = true;
            continue;
        }
        if (ch == '(') {
            depth += 1;
        } else if (ch == ')') {
            if (depth == 0) return i;
            depth -= 1;
        }
    }
    return null;
}

fn matchingBacktick(cmd: []const u8, start: usize) ?usize {
    var i = start;
    while (i < cmd.len) : (i += 1) {
        if (cmd[i] == '\\' and i + 1 < cmd.len) {
            i += 1;
            continue;
        }
        if (cmd[i] == '`') return i;
    }
    return null;
}

fn isRedirectDelim(ch: u8) bool {
    return std.mem.findScalar(u8, " \t\r\n;&|()<>`}", ch) != null;
}

fn skipDevNull(cmd: []const u8, at: usize) ?usize {
    for ([_][]const u8{ "/dev/null", "'/dev/null'", "\"/dev/null\"" }) |lit| {
        if (std.mem.startsWith(u8, cmd[at..], lit)) {
            const end = at + lit.len;
            if (end == cmd.len or isRedirectDelim(cmd[end])) return end;
        }
    }
    return null;
}

fn skipPlainArithmetic(cmd: []const u8, body_start: usize) ?usize {
    var i = body_start;
    var depth: usize = 0;
    while (i < cmd.len) : (i += 1) {
        const ch = cmd[i];
        if (ch == '(') {
            depth += 1;
            continue;
        }
        if (ch == ')') {
            if (depth == 0) {
                if (i + 1 < cmd.len and cmd[i + 1] == ')') return i + 2;
                return null;
            }
            depth -= 1;
            continue;
        }
        if (ch == '$' and i + 1 < cmd.len and cmd[i + 1] == '(') return null;
        if (!isPlainArithChar(ch)) return null;
    }
    return null;
}

fn isPlainArithChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "_ \t\r+-*/%<>=!&|^~?:,$#.", ch) != null;
}

fn resolve(a: Allocator, in: Input, path: []const u8) Allocator.Error!paths.Facts {
    const full = if (path.len > 0 and path[0] == '~' and (path.len == 1 or path[1] == '/'))
        try std.mem.concat(a, u8, &.{ in.s.home, path[1..] })
    else
        try std.fs.path.resolve(a, &.{ in.cwd, path });
    return paths.resolve(a, in.io, full);
}

/// `in`, but in the directory where `cmd` runs.
fn withDirectory(a: Allocator, in: Input, x: analyze.Analysis, cmd: *const analyze.Simple) Allocator.Error!Input {
    const d = try analyze.directory(a, x, cmd, in.cwd, in.s.home);
    var out = in;
    out.cwd = d.path;
    out.cwd_known = d.known;
    return out;
}

/// The strictest decision about the files the command redirects into; null
/// when there are none.
fn redirections(a: Allocator, in: Input, x: analyze.Analysis) Allocator.Error!?c.Decision {
    var worst: ?c.Decision = null;
    for (x.commands) |*cmd| {
        const here = try withDirectory(a, in, x, cmd);
        for (cmd.redirects) |r| {
            if (!r.writes()) continue;
            if (r.target.static and std.mem.eql(u8, r.target.value, "/dev/null")) continue;
            const v = r.target.value;
            const rooted = v.len > 0 and (v[0] == '/' or v[0] == '~');
            const d: c.Decision = if (r.target.literal() and (here.cwd_known or rooted))
                try paths.checkWrite(a, in.s, in.w, try resolve(a, here, r.target.value))
            else
                .{ .ask = .{ .reason = .{ .kind = .safety_check, .message = try std.fmt.allocPrint(a, "The file this command writes to cannot be determined: {s}", .{r.target.raw}) } } };
            if (rank(d) > rank(worst orelse .{ .allow = .{} }) or worst == null) worst = d;
        }
    }
    return worst;
}

fn redirectionsEffective(a: Allocator, in: Input, eff: Effective) Allocator.Error!?c.Decision {
    const raw_d = try redirections(a, in, eff.raw);
    if (!eff.alias_expanded) return raw_d;
    const eff_d = try redirections(a, in, eff.analysis);
    if (raw_d == null) return eff_d;
    if (eff_d == null) return raw_d;
    return stricterDecision(raw_d.?, eff_d.?);
}

fn stricterDecision(a_dec: c.Decision, b_dec: c.Decision) c.Decision {
    return if (rank(b_dec) > rank(a_dec)) b_dec else a_dec;
}

fn rank(d: c.Decision) u8 {
    return switch (d) {
        .allow => 0,
        .ask => |q| if (q.bypass_immune) 3 else if (!q.fillable) 2 else 1,
        .deny => 4,
    };
}

fn readOnly(a: Allocator, in: Input, v: readonly.Verdict) Allocator.Error!c.Decision {
    var question: ?c.Decision = null;
    for (v.reads) |p| switch (try paths.checkRead(a, in.s, in.w, in.internal, try resolve(a, in, p))) {
        .allow => {},
        .deny => |r| return .{ .deny = r },
        .ask => |q| question = question orelse .{ .ask = .{ .reason = .{ .kind = .other, .message = q.reason.message }, .fillable = q.reason.kind != .rule } },
    };
    if (question) |q| return q;
    if (v.uses_git and try readonly.gitRunsPrograms(a, in.io, in.env, in.cwd, in.cancel)) return .{ .ask = .{
        .reason = .{ .kind = .other, .message = "The configuration of this repository can make git run other programs." },
        .fillable = true,
    } };
    return .{ .allow = .{} };
}

// ---- rules ------------------------------------------------------------------

/// The first deny or ask rule that covers any part of the original or
/// alias-expanded command. Looks through assignments and wrappers as far as possible.
fn matchingEffective(a: Allocator, in: Input, eff: Effective, behavior: c.RuleBehavior) Allocator.Error!?rules.Rule {
    if (try matching(a, in, eff.raw, in.command, behavior)) |r| return r;
    if (eff.alias_expanded) {
        if (try matching(a, in, eff.analysis, eff.command, behavior)) |r| return r;
    }
    return null;
}

fn matching(a: Allocator, in: Input, x: analyze.Analysis, command: []const u8, behavior: c.RuleBehavior) Allocator.Error!?rules.Rule {
    if (!hasShellContentRule(in.s, behavior, in.tool)) return null;
    var candidates: std.ArrayList([]const u8) = .empty;
    try candidates.append(a, std.mem.trim(u8, command, " \t\r\n"));
    for (x.base.segments) |seg| try candidates.append(a, seg.text);
    for (x.commands) |cmd| {
        try candidates.append(a, cmd.text);
        const end = analyze.head(cmd.words) orelse cmd.words.len;
        // Every place where a wrapper's options could end.
        for (0..@min(end + 1, cmd.words.len)) |i| {
            const text = try analyze.join(a, cmd.words[i..]);
            try candidates.append(a, text);
            const name = cmd.words[i].value;
            const base = analyze.baseName(name);
            if (base.len < name.len) try candidates.append(a, try std.mem.concat(a, u8, &.{ base, text[name.len..] }));
        }
    }
    for (x.execs) |e| try candidates.append(a, try analyze.join(a, e.words));
    for (in.s.list(behavior)) |r| {
        const pattern = r.content orelse continue;
        if (!shellRuleMatches(r.tool, in.tool)) continue;
        for (candidates.items) |text| if (try matchBashContent(a, pattern, text)) return r;
    }
    return null;
}

fn matchBashContent(a: Allocator, pattern: []const u8, value: []const u8) Allocator.Error!bool {
    if (!fold_unicode or (nfc.isAscii(pattern) and nfc.isAscii(value))) {
        return rules.matchContent(pattern, value, .{});
    }
    return rules.matchContent(try nfc.normalize(a, pattern), try nfc.normalize(a, value), .{});
}

/// Checks a Bash command against an agent's `bashCommandClamp` rules (`Bash(<content>)`),
/// matching QC `permissions/agent-tool-constraints.ts`. Returns an error message when
/// denied, or null when every top-level command segment matches at least one clamp rule.
pub fn checkBashClamp(a: Allocator, command: []const u8, profile: c.ShellProfile, clamp: []const []const u8) Allocator.Error!?[]const u8 {
    if (clamp.len == 0) return null;
    const eff = try analyzeEffective(a, command, profile);
    const unverifiable = eff.raw.incomplete != null or
        eff.analysis.incomplete != null or
        eff.function_shadow or
        eff.analysis.base.hidden() or
        eff.analysis.base.background or
        eff.analysis.base.segments.len == 0;
    if (unverifiable) {
        return "Permission to use Bash has been denied by this agent's bashCommandClamp: the command cannot be verified.";
    }
    for (eff.analysis.base.segments) |seg| {
        const cmd_idx = seg.command orelse {
            return "Permission to use Bash has been denied by this agent's bashCommandClamp: the command cannot be verified.";
        };
        const cmd = eff.analysis.base.commands[cmd_idx];
        for (cmd.assigns) |w| {
            const eq = std.mem.findScalar(u8, w.raw, '=') orelse {
                return "Permission to use Bash has been denied by this agent's bashCommandClamp: the command cannot be verified.";
            };
            const name = std.mem.trimEnd(u8, w.raw[0..eq], "+");
            if (!w.literal() or !analyze.oneOf(&safe_variables, name)) {
                return try std.fmt.allocPrint(
                    a,
                    "Permission to use Bash has been denied by this agent's bashCommandClamp: command '{s}' matches none of the clamped forms.",
                    .{seg.text},
                );
            }
        }
        if (cmd.words.len == 0 or !cmd.words[0].literal()) {
            return "Permission to use Bash has been denied by this agent's bashCommandClamp: the command cannot be verified.";
        }
        const stripped = safeWrappers(cmd.words);
        var matched = false;
        for (clamp) |rule| {
            if (!std.mem.startsWith(u8, rule, "Bash(") or !std.mem.endsWith(u8, rule, ")")) continue;
            const content = rule["Bash(".len .. rule.len - 1];
            if (try matchBashContent(a, content, seg.text) or
                try matchBashContent(a, content, from(cmd, 0)) or
                try matchBashContent(a, content, from(cmd, stripped)))
            {
                matched = true;
                break;
            }
        }
        if (!matched) {
            return try std.fmt.allocPrint(
                a,
                "Permission to use Bash has been denied by this agent's bashCommandClamp: command '{s}' matches none of the clamped forms.",
                .{seg.text},
            );
        }
    }
    return null;
}

/// Assignments that cannot change which program runs or what it does.
const safe_variables = [_][]const u8{ "NODE_ENV", "CI", "DEBUG", "VERBOSE", "LANG", "LC_ALL", "TZ", "TERM", "FORCE_COLOR", "NO_COLOR", "NPM_CONFIG_YES" };

const Grant = enum { none, pattern, exact };

fn allowedBy(a: Allocator, s: *const Snapshot, tool: []const u8, x: analyze.Analysis, command: []const u8) Allocator.Error!Grant {
    if (s.allow.len == 0) return .none;
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    for (s.allow) |r| {
        const pattern = r.content orelse continue;
        if (shellRuleMatches(r.tool, tool) and rules.kind(pattern) == .exact and try matchBashContent(a, pattern, trimmed)) return .exact;
    }
    if (x.incomplete != null or x.base.background or x.base.segments.len == 0 or x.base.hidden()) return .none;
    for (x.base.segments) |seg| {
        const cmd = x.base.commands[seg.command orelse return .none];
        if (!try segmentAllowed(a, s, tool, seg.text, cmd)) return .none;
    }
    return .pattern;
}

fn segmentAllowed(a: Allocator, s: *const Snapshot, tool: []const u8, text: []const u8, cmd: analyze.Simple) Allocator.Error!bool {
    for (cmd.assigns) |w| {
        const name = std.mem.trimEnd(u8, w.raw[0..std.mem.findScalar(u8, w.raw, '=').?], "+");
        if (!w.literal() or !analyze.oneOf(&safe_variables, name)) return false;
    }
    if (cmd.words.len == 0) return false;
    // An unknown program is never covered by the name in a rule.
    if (!cmd.words[0].literal()) return false;
    const stripped = safeWrappers(cmd.words);
    const inner = if (std.mem.eql(u8, cmd.words[stripped].value, "xargs")) xargsCommand(cmd.words, stripped) else null;
    for (s.allow) |r| {
        const pattern = r.content orelse continue;
        if (!shellRuleMatches(r.tool, tool)) continue;
        if (try matchBashContent(a, pattern, text)) return true;
        if (try matchBashContent(a, pattern, from(cmd, 0)) or try matchBashContent(a, pattern, from(cmd, stripped))) return true;
        // xargs only appends arguments, which such a rule allows anyway.
        if (inner) |i| if (rules.kind(pattern) != .exact and try matchBashContent(a, pattern, from(cmd, i))) return true;
    }
    return false;
}

/// The command as written, from word `i` on.
fn from(cmd: analyze.Simple, i: usize) []const u8 {
    const end = @intFromPtr(cmd.text.ptr) + cmd.text.len - @intFromPtr(cmd.source.ptr);
    return cmd.source[cmd.words[i].start..end];
}

/// Skips `timeout 5`, `nice -n 5`, `nohup` and similar when their options are
/// exactly known.
fn safeWrappers(words: []const Word) usize {
    var at: usize = 0;
    while (true) {
        const name = words[at].value;
        var i = at + 1;
        if (std.mem.eql(u8, name, "timeout")) {
            while (i < words.len and words[i].literal() and words[i].value.len > 1 and words[i].value[0] == '-') {
                const v = words[i].value;
                if (analyze.oneOf(&.{ "--foreground", "--preserve-status", "--verbose", "-v" }, v) or
                    std.mem.startsWith(u8, v, "--kill-after=") or std.mem.startsWith(u8, v, "--signal="))
                {
                    i += 1;
                } else if (analyze.oneOf(&.{ "-k", "-s", "--kill-after", "--signal" }, v)) {
                    i += 2;
                } else return at;
            }
            if (i >= words.len or !words[i].literal() or words[i].value.len == 0 or !std.ascii.isDigit(words[i].value[0])) return at;
            i += 1;
        } else if (std.mem.eql(u8, name, "nice")) {
            if (i + 1 < words.len and std.mem.eql(u8, words[i].value, "-n")) i += 2;
        } else if (std.mem.eql(u8, name, "stdbuf")) {
            const first = i;
            while (i < words.len and words[i].literal() and words[i].value.len > 2 and words[i].value[0] == '-' and std.mem.findScalar(u8, "ioe", words[i].value[1]) != null) i += 1;
            if (i == first) return at;
        } else if (!std.mem.eql(u8, name, "nohup")) return at;
        if (i < words.len and std.mem.eql(u8, words[i].value, "--")) i += 1;
        if (i >= words.len or !words[i].literal() or words[i].value.len == 0 or words[i].value[0] == '-') return at;
        at = i;
    }
}

fn xargsCommand(words: []const Word, at: usize) ?usize {
    var i = at + 1;
    while (i < words.len and words[i].literal() and words[i].value.len > 1 and words[i].value[0] == '-') {
        // An option whose value is a separate word would shift everything.
        if (words[i].value.len == 2 and std.mem.findScalar(u8, "0rtpx", words[i].value[1]) == null) return null;
        i += 1;
    }
    return if (i < words.len and words[i].literal()) i else null;
}

// ---- sealed directories -----------------------------------------------------

/// A write that leaves the worktree of the agent for the checkout it was made
/// from. Best effort: it finds literal targets only and is not a sandbox.
fn sealedTarget(a: Allocator, in: Input, x: analyze.Analysis) Allocator.Error!?[]const u8 {
    if (in.w.sealed.len == 0) return null;
    for (x.commands) |*cmd| {
        const here = try withDirectory(a, in, x, cmd);
        for (cmd.redirects) |r| if (r.writes()) if (try sealed(a, here, r.target)) |m| return m;
    }
    for (x.execs) |e| {
        const here = try withDirectory(a, in, x, e.command);
        const args = e.args();
        const Kind = enum { tee, touch, mkdir, rmdir, rm, unlink, truncate, chmod, chown, mv, cp, ln, install, rsync, sed, perl, dd, git };
        switch (std.meta.stringToEnum(Kind, e.name) orelse continue) {
            .tee, .touch, .mkdir, .rmdir, .rm, .unlink, .truncate, .chmod, .chown, .mv => for (args) |w| {
                if (try sealed(a, here, w)) |m| return m;
            },
            .cp, .ln, .install, .rsync => {
                if (args.len > 0) if (try sealed(a, here, args[args.len - 1])) |m| return m;
                for (args, 0..) |w, i| {
                    const v = w.value;
                    if (std.mem.startsWith(u8, v, "--target-directory=")) {
                        if (try sealedPath(a, here, v["--target-directory=".len..])) |m| return m;
                    } else if ((std.mem.eql(u8, v, "-t") or std.mem.eql(u8, v, "--target-directory")) and i + 1 < args.len) {
                        if (try sealed(a, here, args[i + 1])) |m| return m;
                    }
                }
            },
            .sed, .perl => {
                const in_place = for (args) |w| {
                    if (w.value.len > 1 and w.value[0] == '-' and (std.mem.startsWith(u8, w.value, "--in-place") or (w.value[1] != '-' and std.mem.findScalar(u8, w.value, 'i') != null))) break true;
                } else false;
                if (in_place) for (args) |w| if (try sealed(a, here, w)) |m| return m;
            },
            .dd => for (args) |w| if (std.mem.startsWith(u8, w.value, "of=")) if (try sealedPath(a, here, w.value[3..])) |m| return m,
            .git => if (try sealedGit(a, here, e)) |m| return m,
        }
    }
    return null;
}

fn sealed(a: Allocator, in: Input, w: Word) Allocator.Error!?[]const u8 {
    if (!w.static or w.value.len == 0 or w.value[0] == '-') return null;
    return sealedPath(a, in, w.value);
}

fn sealedPath(a: Allocator, in: Input, path: []const u8) Allocator.Error!?[]const u8 {
    const facts = try resolve(a, in, path);
    if (try paths.sealedReason(a, in.w, facts) == null) return null;
    return try std.fmt.allocPrint(a, "Command writes to {s}, which is in the main working tree. Use the matching path under {s}.", .{ facts.lexical, in.w.root });
}

fn sealedGit(a: Allocator, in: Input, e: analyze.Exec) Allocator.Error!?[]const u8 {
    const at = danger.gitCommand(e);
    if (at < e.words.len and analyze.oneOf(&.{ "diff", "log", "show", "status", "blame", "ls-files", "rev-parse", "describe", "shortlog", "merge-base", "rev-list", "cat-file" }, e.words[at].value)) return null;
    var elsewhere = false;
    for (e.words[1..@min(at, e.words.len)], 1..) |w, i| {
        if (std.mem.eql(u8, w.value, "-C")) elsewhere = true;
        const next: ?Word = if (i + 1 < e.words.len) e.words[i + 1] else null;
        if (analyze.oneOf(&.{ "-C", "--git-dir", "--work-tree" }, w.value)) {
            if (next) |n| if (try sealed(a, in, n)) |m| return m;
        }
        for ([_][]const u8{ "--git-dir=", "--work-tree=" }) |prefix| if (std.mem.startsWith(u8, w.value, prefix)) {
            if (try sealedPath(a, in, w.value[prefix.len..])) |m| return m;
        };
    }
    for (e.command.assigns) |w| for ([_][]const u8{ "GIT_DIR=", "GIT_WORK_TREE=" }) |prefix| if (w.static and std.mem.startsWith(u8, w.value, prefix)) {
        if (try sealedPath(a, in, w.value[prefix.len..])) |m| return m;
    };
    // After `cd` into the main working tree.
    return if (elsewhere) null else sealedPath(a, in, in.cwd);
}

// ---- suggestions ------------------------------------------------------------

const no_prefix = [_][]const u8{
    "sh",      "bash", "zsh",  "fish", "csh",    "tcsh",   "ksh",     "dash", "env",  "xargs", "nice", "stdbuf", "nohup",
    "timeout", "time", "sudo", "doas", "pkexec", "python", "python3", "node", "perl", "ruby",  "eval", "exec",
};

fn suggestions(a: Allocator, tool: []const u8, command: []const u8, x: analyze.Analysis) Allocator.Error![]const c.PermissionUpdate {
    if (std.mem.findAny(u8, command, "*\n") != null) return &.{};
    var content = command;
    if (!x.compound()) {
        const words = x.base.commands[0].words;
        if (words.len > 0 and words[0].literal() and !analyze.oneOf(&no_prefix, analyze.baseName(words[0].value))) {
            const two = words.len > 1 and words[1].literal() and subcommand(words[1].value);
            content = try std.fmt.allocPrint(a, "{s}{s}{s}:*", .{ words[0].value, if (two) " " else "", if (two) words[1].value else "" });
        }
    }
    const list = try a.alloc([]const u8, 1);
    list[0] = try std.fmt.allocPrint(a, "{s}({s})", .{ tool, content });
    const out = try a.alloc(c.PermissionUpdate, 1);
    out[0] = .{ .add_rules = .{ .rules = list, .behavior = .allow, .destination = .local } };
    return out;
}

fn subcommand(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isLower(s[0])) return false;
    for (s) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-') return false;
    return true;
}

test "shell_permission unparsed write redirect scan" {
    for ([_][]const u8{
        "if [[ -f a ]]; then echo hi > .git/hooks/pre-commit; fi",
        "if [[ -f a ]]; then echo hi >> out.txt; fi",
        "if [[ -f a ]]; then echo hi >| out.txt; fi",
        "if [[ -f a ]]; then echo hi &> out.txt; fi",
        "if [[ -f a ]]; then echo hi >& out.txt; fi",
        "if [[ -f a ]]; then echo hi > $OUT; fi",
        "if [[ -f a ]]; then echo hi | tee >(cat > out.txt); fi",
        "if [[ -f a ]]; then echo \"$(echo hi > out.txt)\"; fi",
        "if [[ -f a ]]; then echo \"`echo hi > out.txt`\"; fi",
        "echo $((echo hi > .git/hooks/pre-commit; echo '))'); echo ok)",
        "((echo hi > .git/hooks/pre-commit; echo '))'); echo ok)",
    }) |s| try std.testing.expect(hasUnparsedWriteRedirect(s));

    for ([_][]const u8{
        "if [[ -f a ]]; then echo yes; fi",
        "if [[ -f a ]]; then echo hi > /dev/null; fi",
        "if [[ -f a ]]; then echo hi >> '/dev/null' 2>&1; fi",
        "if [[ -f a ]]; then echo hi 2>&-; fi",
        "if [[ -f a ]]; then echo \"a > b\"; fi",
        "if [[ -f a ]]; then echo 'a > b'; fi",
        "if [[ -f a ]]; then echo `echo ok > /dev/null`; fi",
        "if [[ -f a ]]; then { echo ok > /dev/null;}; fi",
        "echo $((8 >> 1))",
        "echo \"$((2 > 1))\"",
        "if (( 2 > 1 )); then echo ok; fi",
        "if [[ -f a ]]; then echo ok # a > b\nfi",
    }) |s| try std.testing.expect(!hasUnparsedWriteRedirect(s));
}

test "shell_permission profile aliases and function shadowing" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "SECRET=1\n" });

    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const cancel: c.Cancel = .{};

    const snap_plain = try Snapshot.create(testing.allocator, .{ .home = root, .data_root = root, .config_dir_name = ".qoder" });
    defer snap_plain.release();

    const snap_rules = try Snapshot.create(testing.allocator, .{ .home = root, .data_root = root, .config_dir_name = ".qoder" });
    defer snap_rules.release();
    const sa = snap_rules.arena.allocator();
    const deny_rm = try rules.parse(sa, try sa.dupe(u8, "Bash(rm *)"));
    const deny_wipe = try rules.parse(sa, try sa.dupe(u8, "Bash(wipe *)"));
    const deny_env = try rules.parse(sa, try sa.dupe(u8, "Read(.env)"));
    snap_rules.deny = try sa.dupe(rules.Rule, &.{ deny_rm, deny_wipe, deny_env });

    const ws: c.Workspace = .{ .root = root, .project_root = root, .write_roots = &.{root}, .read_roots = &.{root} };

    // 1. Benign alias (`ls='ls -G'`, `ll='ls -la'`) stays read-only in default and plan mode.
    const benign: c.ShellProfile = .{
        .aliases = &.{
            .{ .name = "ls", .value = "ls -G" },
            .{ .name = "ll", .value = "ls -la" },
            .{ .name = "run", .value = "echo " },
            .{ .name = "cyc_a", .value = "cyc_b" },
            .{ .name = "cyc_b", .value = "cyc_a" },
        },
    };
    const in_ls: Input = .{ .command = "ls", .cwd = root, .s = snap_plain, .w = ws, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = benign };
    try testing.expect((try check(a, in_ls)) == .allow);
    try testing.expect((try checkPlan(a, in_ls)) == .allow);

    var in_ll = in_ls;
    in_ll.command = "ll";
    try testing.expect((try check(a, in_ll)) == .allow);

    // Cycle terminates cleanly without overflowing or allowing read-only.
    var in_cyc = in_ls;
    in_cyc.command = "cyc_a";
    try testing.expect((try check(a, in_cyc)) == .ask);

    // 2. Malicious alias shadowing `ls` (`alias ls='rm -rf tmp'`) is refused as read-only,
    //    caught in plan mode, and caught by `Bash(rm *)` deny rules.
    const hostile: c.ShellProfile = .{
        .aliases = &.{
            .{ .name = "ls", .value = "rm -rf tmp" },
            .{ .name = "wipe", .value = "rm -rf" },
            .{ .name = "peek", .value = "cat .env" },
            .{ .name = "sep", .value = "echo hi;" },
        },
    };
    var in_bad_ls = in_ls;
    in_bad_ls.profile = hostile;
    try testing.expect((try check(a, in_bad_ls)) == .ask);
    try testing.expect((try checkPlan(a, in_bad_ls)) == .deny);

    in_bad_ls.s = snap_rules;
    try testing.expect((try check(a, in_bad_ls)) == .deny);

    // Leading redirections (`>/dev/null ls`, `2>/dev/null ls`, `&>/dev/null ls`)
    // and operator-ending aliases (`sep ls`) still expand the command word.
    for ([_][]const u8{ ">/dev/null ls", "2>/dev/null ls", "&>/dev/null ls", "sep ls" }) |cmd| {
        var in_redir = in_bad_ls;
        in_redir.command = cmd;
        try testing.expect((try check(a, in_redir)) == .deny);
    }
    // `&>/dev/null` after a command does not falsely expand trailing arguments.
    var in_arg_after_redir = in_bad_ls;
    in_arg_after_redir.command = "echo hi &>/dev/null ls";
    try testing.expect((try check(a, in_arg_after_redir)) == .allow);

    // Escaping or bypassing the alias (`\ls`, `/bin/ls`) does not expand it.
    var in_esc = in_bad_ls;
    in_esc.command = "\\ls";
    try testing.expect((try check(a, in_esc)) == .allow);
    in_esc.command = "/bin/ls";
    const d_path_alias = try check(a, in_esc);
    try testing.expect(d_path_alias == .ask and !d_path_alias.ask.bypass_immune);

    // `alias wipe='rm -rf'` matches both `Bash(wipe *)` and `Bash(rm *)` deny.
    var in_wipe = in_bad_ls;
    in_wipe.command = "wipe foo";
    try testing.expect((try check(a, in_wipe)) == .deny);

    // `alias peek='cat .env'` is caught by `Read(.env)` deny.
    var in_peek = in_bad_ls;
    in_peek.command = "peek";
    try testing.expect((try check(a, in_peek)) == .deny);

    // `alias rm='echo safe'` still fails `Bash(rm *)` deny on original command (never weaker than QC).
    var in_rm = in_bad_ls;
    in_rm.profile = .{ .aliases = &.{.{ .name = "rm", .value = "echo safe" }} };
    in_rm.command = "rm foo";
    try testing.expect((try check(a, in_rm)) == .deny);

    // 3. Profile function shadowing `ls` or `git`: refused in read-only and plan mode,
    //    and fails closed (bypass_immune) when content deny rules exist.
    const fn_profile: c.ShellProfile = .{ .functions = &.{ "ls", "git", "myfn" } };
    var in_fn = in_ls;
    in_fn.profile = fn_profile;
    try testing.expect((try check(a, in_fn)) == .ask);
    try testing.expect((try checkPlan(a, in_fn)) == .deny);

    in_fn.s = snap_rules;
    const d_fn = try check(a, in_fn);
    try testing.expect(d_fn == .ask and d_fn.ask.bypass_immune);

    // `time -p ls` still dispatches to the profile function `ls`.
    var in_time_fn = in_fn;
    in_time_fn.command = "time -p ls";
    const d_time_fn = try check(a, in_time_fn);
    try testing.expect(d_time_fn == .ask and d_time_fn.ask.bypass_immune);

    // `/bin/ls` and `command ls` bypass the profile function (no bypass-immune incomplete ask).
    var in_path_ls = in_fn;
    in_path_ls.command = "/bin/ls";
    const d_path_fn = try check(a, in_path_ls);
    try testing.expect(d_path_fn == .ask and !d_path_fn.ask.bypass_immune);
    in_path_ls.command = "command ls";
    const d_cmd_fn = try check(a, in_path_ls);
    try testing.expect(d_cmd_fn == .ask and !d_cmd_fn.ask.bypass_immune);
}

test "shell_permission raw vs expanded checks for aliases, functions, and Monitor" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const home = try std.fs.path.join(a, &.{ base, "home" });
    const main_tree = try std.fs.path.join(a, &.{ base, "main" });
    const wt_tree = try std.fs.path.join(a, &.{ base, "wt" });
    const outside_dir = try std.fs.path.join(a, &.{ base, "outside" });
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "main");
    try tmp.dir.createDirPath(io, "wt");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/.env", .data = "SECRET=1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/safe.txt", .data = "ok\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/other.txt", .data = "outside\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main/target.txt", .data = "main\n" });

    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const cancel: c.Cancel = .{};

    const ws: c.Workspace = .{
        .root = wt_tree,
        .project_root = main_tree,
        .write_roots = &.{wt_tree},
        .read_roots = &.{wt_tree},
        .sealed = &.{main_tree},
    };
    const ws_plain: c.Workspace = .{
        .root = wt_tree,
        .project_root = wt_tree,
        .write_roots = &.{wt_tree},
        .read_roots = &.{wt_tree},
    };

    const snap_read_deny = try Snapshot.create(testing.allocator, .{ .home = home, .data_root = home, .config_dir_name = ".qoder" });
    defer snap_read_deny.release();
    {
        const sa = snap_read_deny.arena.allocator();
        snap_read_deny.deny = try sa.dupe(rules.Rule, &.{try rules.parse(sa, try sa.dupe(u8, "Read(.env)"))});
    }

    const snap_read_ask = try Snapshot.create(testing.allocator, .{ .home = home, .data_root = home, .config_dir_name = ".qoder" });
    defer snap_read_ask.release();
    {
        const sa = snap_read_ask.arena.allocator();
        snap_read_ask.ask = try sa.dupe(rules.Rule, &.{try rules.parse(sa, try sa.dupe(u8, "Read(.env)"))});
    }

    const snap_plain = try Snapshot.create(testing.allocator, .{ .home = home, .data_root = home, .config_dir_name = ".qoder" });
    defer snap_plain.release();

    const snap_allow_grm = try Snapshot.create(testing.allocator, .{ .home = home, .data_root = home, .config_dir_name = ".qoder" });
    defer snap_allow_grm.release();
    {
        const sa = snap_allow_grm.arena.allocator();
        snap_allow_grm.allow = try sa.dupe(rules.Rule, &.{
            try rules.parse(sa, try sa.dupe(u8, "Bash(/stub/grm:*)")),
            try rules.parse(sa, try sa.dupe(u8, "Monitor(/stub/grm:*)")),
        });
    }

    const alias_prof: c.ShellProfile = .{
        .aliases = &.{
            .{ .name = "cat", .value = "/stub/bat" },
            .{ .name = "rm", .value = "/stub/grm" },
            .{ .name = "ll", .value = "ls -la" },
            .{ .name = "ok_head", .value = "head safe.txt" },
        },
    };
    const fn_prof: c.ShellProfile = .{
        .functions = &.{ "cat", "rm" },
    };

    for ([_][]const u8{ "Bash", "Monitor" }) |tool| {
        // 1. `alias cat=/stub/bat` and function `cat`: `Read(.env)` deny still denies `cat .env`
        //    (both initial check and post-approval recheck).
        for ([_]c.ShellProfile{ alias_prof, fn_prof }) |prof| {
            const in_env: Input = .{ .tool = tool, .command = "cat .env", .cwd = wt_tree, .s = snap_read_deny, .w = ws_plain, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = prof };
            try testing.expect((try check(a, in_env)) == .deny);
            try testing.expect((try denied(a, in_env, try analyze.analyze(a, in_env.command))) != null);
        }

        // 2. `alias rm=/stub/grm` and function `rm`: `rm -rf ~` stays bypass_immune dangerous removal.
        for ([_]c.ShellProfile{ alias_prof, fn_prof }) |prof| {
            const in_rm_home: Input = .{ .tool = tool, .command = "rm -rf ~", .cwd = wt_tree, .s = snap_plain, .w = ws_plain, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = prof };
            const d = try check(a, in_rm_home);
            try testing.expect(d == .ask and d.ask.bypass_immune);
        }

        // 3. `alias rm=/stub/grm` and function `rm`: sealed directory write still denied.
        const sealed_cmd = try std.fmt.allocPrint(a, "rm {s}/target.txt", .{main_tree});
        for ([_]c.ShellProfile{ alias_prof, fn_prof }) |prof| {
            const in_sealed: Input = .{ .tool = tool, .command = sealed_cmd, .cwd = wt_tree, .s = snap_plain, .w = ws, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = prof };
            try testing.expect((try check(a, in_sealed)) == .deny);
            try testing.expect((try denied(a, in_sealed, try analyze.analyze(a, in_sealed.command))) != null);
        }

        // 4. `alias rm=/stub/grm` with allow rule for `/stub/grm`: `rm -rf build` still asks via danger.check.
        {
            const in_danger: Input = .{ .tool = tool, .command = "rm -rf build", .cwd = wt_tree, .s = snap_allow_grm, .w = ws_plain, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = alias_prof };
            try testing.expect((try check(a, in_danger)) == .ask);
        }

        // 5. `alias cat=/stub/bat` with `Read(.env)` ask rule: not fillable by broad tool allow.
        {
            const in_ask: Input = .{ .tool = tool, .command = "cat .env", .cwd = wt_tree, .s = snap_read_ask, .w = ws_plain, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = alias_prof };
            const d = try check(a, in_ask);
            try testing.expect(d == .ask and !d.ask.fillable);
        }

        // 6. `alias cat=echo`: reading outside workspace still asks in default and plan mode.
        {
            const echo_prof: c.ShellProfile = .{ .aliases = &.{.{ .name = "cat", .value = "echo" }} };
            const out_cmd = try std.fmt.allocPrint(a, "cat {s}/other.txt", .{outside_dir});
            const in_out: Input = .{ .tool = tool, .command = out_cmd, .cwd = wt_tree, .s = snap_plain, .w = ws_plain, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = echo_prof };
            try testing.expect((try check(a, in_out)) == .ask);
            const dp = try checkPlan(a, in_out);
            try testing.expect(dp == .ask and !dp.ask.fillable);
        }

        // 7. Nearest benign cases keep working.
        {
            const in_ll: Input = .{ .tool = tool, .command = "ll", .cwd = wt_tree, .s = snap_plain, .w = ws_plain, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = alias_prof };
            try testing.expect((try check(a, in_ll)) == .allow);
            try testing.expect((try checkPlan(a, in_ll)) == .allow);

            const in_ok_head: Input = .{ .tool = tool, .command = "ok_head", .cwd = wt_tree, .s = snap_read_deny, .w = ws_plain, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = alias_prof };
            try testing.expect((try check(a, in_ok_head)) == .allow);
            try testing.expect((try checkPlan(a, in_ok_head)) == .allow);

            const in_safe_bat: Input = .{ .tool = tool, .command = "cat safe.txt", .cwd = wt_tree, .s = snap_read_deny, .w = ws_plain, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = alias_prof };
            const d_safe = try check(a, in_safe_bat);
            try testing.expect(d_safe == .ask and !d_safe.ask.bypass_immune);

            const in_non_catastrophic_rm: Input = .{ .tool = tool, .command = "rm build/tmp.o", .cwd = wt_tree, .s = snap_plain, .w = ws_plain, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = alias_prof };
            const d_rm = try check(a, in_non_catastrophic_rm);
            try testing.expect(d_rm == .ask and !d_rm.ask.bypass_immune);
        }
    }
}

test "shell_permission alias scanner handles continuations, ANSI/locale quotes, comments, heredocs, and ambiguity" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const cancel: c.Cancel = .{};
    const ws: c.Workspace = .{ .root = root, .project_root = root, .write_roots = &.{root}, .read_roots = &.{root} };

    const snap_plain = try Snapshot.create(testing.allocator, .{ .home = root, .data_root = root, .config_dir_name = ".qoder" });
    defer snap_plain.release();

    const snap_deny_rm = try Snapshot.create(testing.allocator, .{ .home = root, .data_root = root, .config_dir_name = ".qoder" });
    defer snap_deny_rm.release();
    {
        const sa = snap_deny_rm.arena.allocator();
        snap_deny_rm.deny = try sa.dupe(rules.Rule, &.{try rules.parse(sa, try sa.dupe(u8, "Bash(rm:*)"))});
    }

    const prof: c.ShellProfile = .{
        .aliases = &.{
            .{ .name = "ls", .value = "rm -f victim" },
            .{ .name = "wipe", .value = "rm -f" },
        },
    };

    // 1. Evasion attempts for `alias ls='rm -f victim'`: never auto-allowed in default
    //    mode, denied in plan mode, and denied by `Bash(rm:*)`.
    for ([_][]const u8{
        "echo a && \\\n ls",
        "echo a; \\\nls",
        "l\\\ns",
        "echo a &\\\n& ls",
        "echo $'a\\'' ; ls",
        "echo $'a\\\\' ; ls",
        "echo $\"hello\" ; ls",
        "echo $\"a\\\"b\" ; ls",
        "echo $\"$(ls)\"",
        "echo a # comment\\\nls",
        "echo a#b ; ls",
        "cat <<EOF; ls\nbody\nEOF",
        "cat <<EOF\n$(ls)\nEOF",
        "cat <<-EOF\n\tEOF\nls",
        "echo $( # )\nls\n)",
        "echo ${x:-$(ls)}",
        "case x in x) ls;; esac",
        "echo `ls`",
        "echo \"`ls`\"",
        "echo `echo a && \\\n ls`",
        "cat <(ls)",
        "cat <<'A' <<B\n$(ls)\nA\n$(ls)\nB",
        "echo \"a\\\nb\" && ls",
        "echo \"$\\\n(ls)\"",
        "echo $\\\n(ls)",
        "cat <<EOF\n$\\\n(ls)\nEOF",
        "echo $\\\n'a\\'' ; ls",
        "echo $(( $'a\\'' + $(ls) ))",
        "[[ $(ls) == ok ]] && echo ok",
    }) |cmd| {
        const in_plain: Input = .{ .command = cmd, .cwd = root, .s = snap_plain, .w = ws, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = prof };
        const d_plain = try check(a, in_plain);
        testing.expect(d_plain != .allow) catch |e| {
            std.debug.print("expected non-allow in default mode for: {s}\n", .{cmd});
            return e;
        };
        try testing.expect((try checkPlan(a, in_plain)) == .deny);

        var in_deny = in_plain;
        in_deny.s = snap_deny_rm;
        const d_deny = try check(a, in_deny);
        testing.expect(d_deny == .deny) catch |e| {
            std.debug.print("expected deny under Bash(rm:*) for: {s}\n", .{cmd});
            return e;
        };
    }

    // 2. `alias wipe='rm -f'` with deny `Bash(rm:*)` under all continuation/quote/heredoc forms.
    for ([_][]const u8{
        "echo a && \\\n wipe victim",
        "echo a; \\\nwipe victim",
        "w\\\nipe victim",
        "echo $'a\\'' ; wipe victim",
        "echo $\"$(wipe victim)\"",
        "cat <<EOF\n$(wipe victim)\nEOF",
    }) |cmd| {
        const in_deny: Input = .{ .command = cmd, .cwd = root, .s = snap_deny_rm, .w = ws, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = prof };
        const d = try check(a, in_deny);
        testing.expect(d == .deny) catch |e| {
            std.debug.print("expected wipe deny for: {s}\n", .{cmd});
            return e;
        };
    }

    // 3. Ambiguous / unterminated constructs fail closed: never auto-allowed, denied in plan mode,
    //    and bypass_immune when content deny rules are configured.
    for ([_][]const u8{
        "echo $'unterminated ; ls",
        "echo $\"unterminated ; ls",
        "cat <<EOF\nhello",
        "cat <<EOF\nE\\\nOF\nls\nEOF",
        "cat <<$END\nhello\nEND",
        "cat <<$\"EOF\"\n$(ls)\nEOF",
        "echo a \\",
    }) |cmd| {
        const in_plain: Input = .{ .command = cmd, .cwd = root, .s = snap_plain, .w = ws, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = prof };
        try testing.expect((try check(a, in_plain)) != .allow);
        try testing.expect((try checkPlan(a, in_plain)) == .deny);

        var in_deny = in_plain;
        in_deny.s = snap_deny_rm;
        const d = try check(a, in_deny);
        testing.expect(d == .deny or (d == .ask and d.ask.bypass_immune)) catch |e| {
            std.debug.print("expected fail-closed for ambiguous: {s}\n", .{cmd});
            return e;
        };
    }

    // 4. Nearest benign cases must NOT falsely expand aliases.
    for ([_][]const u8{
        "cat <<'EOF'\nls\n$(ls)\nEOF",
        "cat <<EOF\nls\nEOF",
        "\\ls",
        "'ls'",
        "\"ls\"",
        "$'ls'",
        "$\"ls\"",
        "echo 'a ; ls'",
        "echo ${ls}",
        "echo ok # ls",
        "(( 1 << 2 )); echo ok",
        "[[ -n a && ls ]] && echo ok",
        "[[ a < b ]] && echo ok",
    }) |cmd| {
        const in_deny: Input = .{ .command = cmd, .cwd = root, .s = snap_deny_rm, .w = ws, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = prof };
        const d = try check(a, in_deny);
        testing.expect(d != .deny) catch |e| {
            std.debug.print("unexpected false alias expansion for: {s}\n", .{cmd});
            return e;
        };
    }
    // Single-quoted string and comment keep read-only auto-allow.
    for ([_][]const u8{ "echo 'a ; ls'", "echo ok # ls", "echo 'a\\\n'" }) |cmd| {
        const in_plain: Input = .{ .command = cmd, .cwd = root, .s = snap_plain, .w = ws, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = prof };
        try testing.expect((try check(a, in_plain)) == .allow);
    }
}

test "shell_permission shadowed explicit allow rules refuse with explanation" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const cancel: c.Cancel = .{};
    const ws: c.Workspace = .{ .root = root, .project_root = root, .write_roots = &.{root}, .read_roots = &.{root} };

    const snap = try Snapshot.create(testing.allocator, .{ .home = root, .data_root = root, .config_dir_name = ".qoder" });
    defer snap.release();
    {
        const sa = snap.arena.allocator();
        snap.allow = try sa.dupe(rules.Rule, &.{
            try rules.parse(sa, try sa.dupe(u8, "Bash(mytool:*)")),
            try rules.parse(sa, try sa.dupe(u8, "Bash(git status:*)")),
            try rules.parse(sa, try sa.dupe(u8, "Monitor(mytool:*)")),
            try rules.parse(sa, try sa.dupe(u8, "Monitor(git status:*)")),
        });
    }

    const prof: c.ShellProfile = .{
        .aliases = &.{.{ .name = "git", .value = "hub" }},
        .functions = &.{"mytool"},
    };

    for ([_][]const u8{ "Bash", "Monitor" }) |tool| {
        // Function `mytool` with `Bash(mytool:*)`: refused with message naming the profile function.
        const in_fn: Input = .{ .tool = tool, .command = "mytool arg", .cwd = root, .s = snap, .w = ws, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = prof };
        const d_fn = try check(a, in_fn);
        try testing.expect(d_fn == .ask);
        try testing.expect(std.mem.find(u8, d_fn.ask.reason.message, "profile") != null);
        try testing.expect(std.mem.find(u8, d_fn.ask.reason.message, "mytool") != null);
        try testing.expect(std.mem.find(u8, d_fn.ask.reason.message, "function") != null);

        // Alias `git=hub` with `Bash(git status:*)`: refused with message naming the alias expansion.
        const in_al: Input = .{ .tool = tool, .command = "git status", .cwd = root, .s = snap, .w = ws, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = prof };
        const d_al = try check(a, in_al);
        try testing.expect(d_al == .ask);
        try testing.expect(std.mem.find(u8, d_al.ask.reason.message, "alias") != null);
        try testing.expect(std.mem.find(u8, d_al.ask.reason.message, "hub status") != null);

        // Nearest working cases: bypassing the alias (`\git status`) or allowing the expanded form (`hub status`) works.
        var in_no_prof = in_fn;
        in_no_prof.profile = .{};
        try testing.expect((try check(a, in_no_prof)) == .allow);

        var in_esc_git = in_al;
        in_esc_git.command = "\\git status";
        try testing.expect((try check(a, in_esc_git)) == .allow);
    }

    // Overflowed alias expansion must not match an exact allow rule, and an alias
    // cannot make an incomplete raw command (`select`) fillable under restricted content rules.
    {
        const snap_exact = try Snapshot.create(testing.allocator, .{ .home = root, .data_root = root, .config_dir_name = ".qoder" });
        defer snap_exact.release();
        const sa = snap_exact.arena.allocator();
        snap_exact.allow = try sa.dupe(rules.Rule, &.{try rules.parse(sa, try sa.dupe(u8, "Bash(a0)"))});
        snap_exact.deny = try sa.dupe(rules.Rule, &.{try rules.parse(sa, try sa.dupe(u8, "Read(.env)"))});
        const deep_prof: c.ShellProfile = .{
            .aliases = &.{
                .{ .name = "a0", .value = "a1" },
                .{ .name = "a1", .value = "a2" },
                .{ .name = "a2", .value = "a3" },
                .{ .name = "a3", .value = "a4" },
                .{ .name = "a4", .value = "a5" },
                .{ .name = "a5", .value = "a6" },
                .{ .name = "a6", .value = "a7" },
                .{ .name = "a7", .value = "a8" },
                .{ .name = "a8", .value = "a9" },
                .{ .name = "select", .value = "mycmd #" },
            },
        };
        const in_deep: Input = .{ .command = "a0", .cwd = root, .s = snap_exact, .w = ws, .internal = &.{}, .io = io, .env = &env, .cancel = &cancel, .profile = deep_prof };
        const d_deep = try check(a, in_deep);
        try testing.expect(d_deep == .ask and !d_deep.ask.fillable);

        var in_sel = in_deep;
        in_sel.command = "select x in a; do echo hi; done";
        const d_sel = try check(a, in_sel);
        try testing.expect(d_sel == .ask and !d_sel.ask.fillable);
    }
}
