//! A conservative parser for bash and zsh commands. It answers one question:
//! which simple commands does this text run? Anything it does not fully
//! understand makes the result `incomplete`, never wrong. Pure and bounded.
//!
//! Values that are only known at run time leave a marker in `Word.value`, so
//! later checks can see that, and where, something is unknown.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_bytes = 10_000;
pub const max_depth = 8;
pub const max_commands = 256;

/// A variable that may be empty.
pub const variable = "\u{E000}";
/// `$1`, `$@`, `$?` and similar.
pub const positional = "\u{E001}";
/// The output of a command.
pub const substitution = "\u{E002}";

pub const Word = struct {
    /// As written.
    raw: []const u8,
    /// Without quotes and escapes; unknown parts are markers.
    value: []const u8,
    /// Every part is known.
    static: bool = true,
    /// Value is guaranteed to expand to a signed integer (literal, `${#...}`,
    /// `$#`, `$?`, `$$`, or a provably-integer variable).
    safe_int: bool = false,
    /// Has unquoted `*`, `?` or `[`.
    glob: bool = false,
    /// Has unquoted braces that can expand.
    brace: bool = false,
    quoted: bool = false,
    /// Offsets in the text this word was parsed from.
    start: u32,
    end: u32,

    /// One known string, whatever the state of the machine. `~` at the start
    /// still stands for the home directory.
    pub fn literal(w: Word) bool {
        return w.static and !w.glob and !w.brace;
    }
};

pub const Redirect = struct {
    op: Op,
    /// The number in front, as in `2>`.
    fd: ?u32 = null,
    target: Word,
    /// Of a heredoc.
    body: []const u8 = "",

    pub const Op = enum { in, out, append, both, dup, heredoc, herestring, clobber, rdwr };

    pub fn writes(r: Redirect) bool {
        return switch (r.op) {
            .out, .append, .both, .clobber, .rdwr => true,
            else => false,
        };
    }
};

pub const Simple = struct {
    assigns: []const Word,
    /// Empty for the redirections of a group.
    words: []const Word,
    redirects: []const Redirect,
    text: []const u8,
    /// The text `Word.start` counts in.
    source: []const u8,
    depth: u8,
    /// Reads the output of another command.
    piped: bool = false,
};

/// A part of the whole command between `&&`, `||`, `;`, `|`, `&` and newlines.
pub const Segment = struct {
    pub const Sep = enum { none, seq, and_if, or_if, pipe, bg };

    text: []const u8,
    /// Index of its only command, or null for anything more complicated.
    command: ?usize,
    /// Separator that preceded this top-level segment.
    sep: Sep = .none,
};

pub const Result = struct {
    /// Why the text was not understood.
    incomplete: ?[]const u8 = null,
    /// In source order, those in substitutions included.
    commands: []const Simple = &.{},
    segments: []const Segment = &.{},
    substitution: bool = false,
    subshell: bool = false,
    background: bool = false,
    control_flow: bool = false,
    /// Defines a function named `cd`, `pushd`, or `popd`.
    defines_chdir: bool = false,

    /// More than one plain command: broad allow rules do not apply.
    pub fn compound(r: Result) bool {
        return r.segments.len != 1 or r.segments[0].command == null or r.background or r.hidden();
    }

    /// Whether commands run that no segment shows: those in the body of a
    /// here-document, which is read after its segment ended.
    pub fn hidden(r: Result) bool {
        var shown: usize = 0;
        for (r.segments) |seg| shown += @intFromBool(seg.command != null);
        return r.commands.len > shown;
    }
};

/// Never fails for bad input; see `Result.incomplete`.
pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Result {
    var out: Output = .{ .a = a };
    out.script(text, 0) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsupported => {},
    };
    return .{
        .incomplete = out.why,
        .commands = out.commands.items,
        .segments = out.segments.items,
        .substitution = out.substitution,
        .subshell = out.subshell,
        .background = out.background,
        .control_flow = out.control_flow,
        .defines_chdir = out.defines_chdir,
    };
}

const Error = error{ OutOfMemory, Unsupported };

/// Everything found so far, shared by nested scripts.
pub const Output = struct {
    a: Allocator,
    why: ?[]const u8 = null,
    /// Recorded when parsing can continue to extract explicit commands (so deny
    /// rules still fire), while the overall result must still stay incomplete.
    deferred_why: ?[]const u8 = null,
    commands: std.ArrayList(Simple) = .empty,
    segments: std.ArrayList(Segment) = .empty,
    substitution: bool = false,
    subshell: bool = false,
    background: bool = false,
    control_flow: bool = false,
    defines_chdir: bool = false,
    int_vars: std.ArrayList([]const u8) = .empty,
    tainted_vars: std.ArrayList([]const u8) = .empty,
    arith_reads: std.ArrayList([]const u8) = .empty,
    taint_all: bool = false,

    /// Parses `text` as one script and adds its commands.
    pub fn script(o: *Output, text: []const u8, depth: u8) Error!void {
        if (text.len > max_bytes) return o.fail("the command is too long");
        if (depth > max_depth) return o.fail("commands are nested too deeply");
        // zsh and bash treat these differently, or not as text.
        if (std.mem.findAny(u8, text, "\x00\r") != null) return o.fail("the command contains control characters");
        if (hasMarker(text)) return o.fail("the command contains reserved characters");
        const int_mark = o.int_vars.items.len;
        defer o.int_vars.items.len = int_mark;
        var p: Parser = .{ .o = o, .s = text, .depth = depth };
        try p.list(.eof);
        if (p.heredocs.items.len > 0) return o.fail("a here-document is not finished");
        if (depth == 0) o.finalizeArithmetic();
    }

    pub fn fail(o: *Output, why: []const u8) Error {
        if (o.why == null) o.why = why;
        return error.Unsupported;
    }

    fn deferFail(o: *Output, why: []const u8) void {
        if (o.deferred_why == null) o.deferred_why = why;
    }

    pub fn finalizeArithmetic(o: *Output) void {
        if (o.why != null) return;
        if (o.taint_all and o.arith_reads.items.len > 0) {
            o.why = "arithmetic evaluates a variable whose value is not known to be an integer";
            return;
        }
        for (o.arith_reads.items) |name| {
            if (hasName(o.tainted_vars.items, name)) {
                o.why = "arithmetic evaluates a variable whose value is not known to be an integer";
                return;
            }
        }
        if (o.deferred_why) |why| o.why = why;
    }

    fn hasName(list: []const []const u8, name: []const u8) bool {
        for (list) |item| if (std.mem.eql(u8, item, name)) return true;
        return false;
    }

    fn markIntVar(o: *Output, name: []const u8) Allocator.Error!void {
        if (o.taint_all or hasName(o.tainted_vars.items, name) or hasName(o.int_vars.items, name)) return;
        try o.int_vars.append(o.a, name);
    }

    fn taintVar(o: *Output, name: []const u8) Allocator.Error!void {
        if (hasName(o.tainted_vars.items, name)) return;
        try o.tainted_vars.append(o.a, name);
    }

    fn readArithVar(o: *Output, name: []const u8) Allocator.Error!bool {
        if (o.taint_all or !hasName(o.int_vars.items, name) or hasName(o.tainted_vars.items, name)) {
            o.deferFail("arithmetic evaluates an unknown variable");
            return false;
        }
        if (!hasName(o.arith_reads.items, name)) try o.arith_reads.append(o.a, name);
        return true;
    }
};

pub fn hasMarker(s: []const u8) bool {
    return std.mem.find(u8, s, variable) != null or std.mem.find(u8, s, positional) != null or std.mem.find(u8, s, substitution) != null;
}

const unsupported_words = [_][]const u8{ "select", "coproc", "repeat", "foreach", "end", "always", "alias" };

const Stop = enum { eof, rparen, case_item, close_open };

const OpenBlock = struct {
    close: []const u8,
    int_mark: usize,
};

const Parser = struct {
    o: *Output,
    s: []const u8,
    i: usize = 0,
    depth: u8,
    /// Here-documents whose bodies start after the next newline.
    heredocs: std.ArrayList(Heredoc) = .empty,
    /// Open `if`, `while`, `{` and similar, by the word that closes them.
    open: std.ArrayList(OpenBlock) = .empty,

    const Heredoc = struct { redirect: *Redirect, delimiter: []const u8, quoted: bool, strip_tabs: bool };

    fn fail(p: *Parser, why: []const u8) Error {
        return p.o.fail(why);
    }

    fn peek(p: *Parser, ahead: usize) u8 {
        return if (p.i + ahead < p.s.len) p.s[p.i + ahead] else 0;
    }

    fn at(p: *Parser, text: []const u8) bool {
        return std.mem.startsWith(u8, p.s[p.i..], text);
    }

    /// Spaces, line continuations and comments.
    fn blanks(p: *Parser) void {
        while (p.i < p.s.len) {
            const ch = p.s[p.i];
            if (ch == ' ' or ch == '\t') {
                p.i += 1;
            } else if (p.at("\\\n")) {
                p.i += 2;
            } else if (ch == '#' and (p.i == 0 or std.mem.findScalar(u8, " \t\n;&|()", p.s[p.i - 1]) != null)) {
                while (p.i < p.s.len and p.s[p.i] != '\n') p.i += 1;
            } else return;
        }
    }

    fn newline(p: *Parser) Error!void {
        p.i += 1;
        for (p.heredocs.items) |h| try p.body(h);
        p.heredocs.clearRetainingCapacity();
    }

    fn body(p: *Parser, h: Heredoc) Error!void {
        const start = p.i;
        // Without quotes, a backslash at the end joins a line with the next.
        var joined: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.i >= p.s.len) return p.fail("a here-document is not finished");
            const end = std.mem.findScalarPos(u8, p.s, p.i, '\n') orelse p.s.len;
            var line = p.s[p.i..end];
            if (h.strip_tabs) line = std.mem.trimStart(u8, line, "\t");
            const line_start = p.i;
            p.i = @min(end + 1, p.s.len);
            if (!h.quoted) {
                const slashes = line.len - std.mem.trimEnd(u8, line, "\\").len;
                const continues = slashes % 2 == 1;
                if (joined.items.len > 0 or continues) {
                    try joined.appendSlice(p.o.a, line[0 .. line.len - @intFromBool(continues)]);
                    // Shells see another end here than the plain lines show.
                    if (std.mem.eql(u8, line, h.delimiter) or (!continues and std.mem.eql(u8, joined.items, h.delimiter)))
                        return p.fail("the end of a here-document is ambiguous");
                    if (!continues) joined.clearRetainingCapacity();
                }
            }
            if (std.mem.eql(u8, line, h.delimiter)) {
                h.redirect.body = p.s[start..line_start];
                break;
            }
            if (end == p.s.len) return p.fail("a here-document is not finished");
        }
        if (h.quoted) return;
        // An unquoted body runs its substitutions.
        var inner: Parser = .{ .o = p.o, .s = h.redirect.body, .depth = p.depth };
        while (inner.i < inner.s.len) switch (inner.s[inner.i]) {
            '\\' => inner.i += 2,
            '$', '`' => {
                var sink: Builder = .{ .a = p.o.a };
                try inner.expansion(&sink, true);
            },
            else => inner.i += 1,
        };
    }

    /// Commands until `stop`, or until the end of the text.
    fn list(p: *Parser, stop: Stop) Error!void {
        _ = try p.listCount(stop);
    }

    fn listCount(p: *Parser, stop: Stop) Error!usize {
        const outer = p.open;
        if (stop != .close_open) p.open = .empty;
        defer if (stop != .close_open) {
            p.open = outer;
        };
        const top = stop == .eof and p.depth == 0;
        var piped = false;
        var conditional = false;
        var prev_sep: Segment.Sep = .none;
        var count: usize = 0;
        while (true) {
            if (stop == .close_open and p.open.items.len == 0) break;
            p.blanks();
            if (p.i >= p.s.len) {
                if (stop == .rparen) return p.fail("parentheses do not match");
                if (stop == .case_item or stop == .close_open) return p.fail("a control structure is not finished");
                break;
            }
            const ch = p.s[p.i];
            if (ch == '\n') {
                try p.newline();
                piped = false;
                conditional = false;
                if (count > 0) prev_sep = .seq;
                continue;
            }
            if (ch == ')') {
                if (stop == .rparen) break;
                return p.fail("parentheses do not match");
            }
            if (ch == ';') {
                if (p.at(";;&") or p.at(";;") or p.at(";&") or p.at(";|")) {
                    if (stop == .case_item and p.open.items.len == 0) break;
                    return p.fail("a control structure is malformed");
                }
                p.i += 1;
                piped = false;
                conditional = false;
                prev_sep = .seq;
                continue;
            }
            if (stop == .case_item and p.open.items.len == 0 and std.mem.eql(u8, p.keyword(), "esac")) break;
            if (ch == '&' and p.peek(1) != '>') {
                if (p.peek(1) == '&') {
                    p.i += 2;
                    conditional = true;
                    prev_sep = .and_if;
                } else {
                    p.o.background = true;
                    p.i += 1;
                    conditional = false;
                    prev_sep = .bg;
                    // zsh: `&!` and `&|` detach the command.
                    if (p.peek(0) == '!' or p.peek(0) == '|') return p.fail("detached commands are not supported");
                }
                piped = false;
                continue;
            }
            if (ch == '|') {
                const or_else = p.peek(1) == '|';
                p.i += if (or_else or p.peek(1) == '&') 2 else 1;
                piped = !or_else;
                conditional = true;
                prev_sep = if (or_else) .or_if else .pipe;
                continue;
            }
            const first = p.o.commands.items.len;
            const flags = .{ p.o.substitution, p.o.subshell, p.o.control_flow };
            p.o.substitution = false;
            p.o.subshell = false;
            p.o.control_flow = false;
            const open_before = p.open.items.len;
            const start = p.i;
            const int_mark = p.o.int_vars.items.len;
            try p.command(piped, !conditional);
            // If this command runs in the background (`i=0 &`) or feeds a pipe
            // (`i=0 | cat`), its assignments do not persist in the parent shell.
            p.blanks();
            if (p.i < p.s.len and ((p.s[p.i] == '&' and p.peek(1) != '&' and p.peek(1) != '>') or (p.s[p.i] == '|' and p.peek(1) != '|'))) {
                p.o.int_vars.items.len = @min(p.o.int_vars.items.len, int_mark);
            }
            if (!(stop == .close_open and open_before == 1 and p.open.items.len == 0)) count += 1;
            piped = false;
            const plain = !p.o.substitution and !p.o.subshell and !p.o.control_flow and p.open.items.len == 0;
            p.o.substitution = p.o.substitution or flags[0];
            p.o.subshell = p.o.subshell or flags[1];
            p.o.control_flow = p.o.control_flow or flags[2];
            if (top) try p.o.segments.append(p.o.a, .{
                .text = std.mem.trim(u8, p.s[start..p.i], " \t\n"),
                .command = if (plain and p.o.commands.items.len == first + 1) first else null,
                .sep = prev_sep,
            });
        }
        if (p.open.items.len > 0) return p.fail("a control structure is not finished");
        return count;
    }

    fn keyword(p: *Parser) []const u8 {
        var end = p.i;
        while (end < p.s.len and std.mem.findScalar(u8, " \t\n;&|()<>", p.s[end]) == null) end += 1;
        return p.s[p.i..end];
    }

    /// One command, or one piece of a control structure.
    fn command(p: *Parser, piped: bool, unconditional: bool) Error!void {
        const o = p.o;
        if (p.s[p.i] == '(') {
            if (p.peek(1) == '(') return p.arithCmd(unconditional);
            o.subshell = true;
            p.i += 1;
            try p.nested();
            return p.trailer();
        }
        const word_text = p.keyword();
        for (unsupported_words) |w| if (std.mem.eql(u8, w, word_text)) return p.fail("this shell construct is not supported");
        if (std.mem.eql(u8, word_text, "[[")) return p.doubleBracket();
        if (std.mem.eql(u8, word_text, "]]") or std.mem.eql(u8, word_text, "esac")) return p.fail("a control structure is malformed");
        if (std.mem.eql(u8, word_text, "case")) return p.caseStmt();
        if (std.mem.eql(u8, word_text, "function")) return p.functionKeyword();
        const Key = enum { @"if", @"while", until, @"for", then, elif, @"else", do, fi, done, @"{", @"}", @"!", time };
        if (std.meta.stringToEnum(Key, word_text)) |key| {
            if (key != .@"!" and key != .time) o.control_flow = true;
            p.i += word_text.len;
            switch (key) {
                .@"if" => try p.open.append(o.a, .{ .close = "fi", .int_mark = o.int_vars.items.len }),
                .@"while", .until => try p.open.append(o.a, .{ .close = "done", .int_mark = o.int_vars.items.len }),
                .@"{" => try p.open.append(o.a, .{ .close = "}", .int_mark = o.int_vars.items.len }),
                .@"for" => {
                    try p.open.append(o.a, .{ .close = "done", .int_mark = o.int_vars.items.len });
                    try p.forHead();
                },
                .then, .elif, .@"else", .do => {
                    const inside = if (p.open.items.len > 0) p.open.items[p.open.items.len - 1].close else "";
                    if (!std.mem.eql(u8, inside, if (key == .do) "done" else "fi")) return p.fail("a control structure is malformed");
                },
                .fi, .done, .@"}" => {
                    const want = p.open.pop() orelse return p.fail("a control structure is malformed");
                    if (!std.mem.eql(u8, want.close, word_text)) return p.fail("a control structure is malformed");
                    o.int_vars.items.len = @min(o.int_vars.items.len, want.int_mark);
                    return p.trailer();
                },
                .time => while (true) {
                    // bash: options of the keyword, not a program.
                    p.blanks();
                    const next = p.keyword();
                    if (!std.mem.eql(u8, next, "-p") and !std.mem.eql(u8, next, "--")) break;
                    p.i += next.len;
                },
                .@"!" => {},
            }
            // The command after the keyword belongs to the same segment.
            p.blanks();
            if (p.i < p.s.len and std.mem.findScalar(u8, "\n;&|)", p.s[p.i]) == null) return p.command(piped, unconditional);
            return;
        }
        if (try p.tryPosixFunc()) return;
        try p.simple(piped, unconditional);
    }

    /// `name in word...`, `name`, or `(( init; cond; step ))`.
    fn forHead(p: *Parser) Error!void {
        p.blanks();
        if (p.at("((")) return p.forArithHead();
        const name = p.keyword();
        if (!isName(name)) return p.fail("this kind of loop is not supported");
        try p.o.taintVar(name);
        p.i += name.len;
        p.blanks();
        while (p.i < p.s.len and p.s[p.i] == '\n') {
            try p.newline();
            p.blanks();
        }
        if (!std.mem.eql(u8, p.keyword(), "in")) return;
        p.i += 2;
        while (true) {
            p.blanks();
            if (p.i >= p.s.len or p.s[p.i] == ';' or p.s[p.i] == '\n') return;
            _ = try p.word() orelse return p.fail("this kind of loop is not supported");
        }
    }

    /// `for (( init ; cond ; step ))`
    fn forArithHead(p: *Parser) Error!void {
        if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
        p.i += 2;
        p.depth += 1;
        defer p.depth -= 1;
        _ = try p.arithExpr(.for_clause, true);
        if (p.i >= p.s.len or p.s[p.i] != ';') return p.fail("this kind of loop is not supported");
        p.i += 1;
        _ = try p.arithExpr(.for_clause, false);
        if (p.i >= p.s.len or p.s[p.i] != ';') return p.fail("this kind of loop is not supported");
        p.i += 1;
        _ = try p.arithExpr(.for_clause, false);
        if (!p.at("))")) return p.fail("parentheses do not match");
        p.i += 2;
        p.blanks();
        if (p.i < p.s.len and p.s[p.i] == ';') p.i += 1;
        while (true) {
            p.blanks();
            if (p.i < p.s.len and p.s[p.i] == '\n') {
                try p.newline();
                continue;
            }
            break;
        }
        if (!std.mem.eql(u8, p.keyword(), "do")) return p.fail("a control structure is malformed");
    }

    /// Standalone `(( expr )) [redirects]`.
    fn arithCmd(p: *Parser, unconditional: bool) Error!void {
        if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
        p.o.control_flow = true;
        p.i += 2;
        p.depth += 1;
        const allow_init = unconditional and p.depth == 1 and p.open.items.len == 0;
        _ = try p.arithExpr(.double_rparen, allow_init);
        if (!p.at("))")) return p.fail("parentheses do not match");
        p.i += 2;
        p.depth -= 1;
        return p.trailer();
    }

    /// `[[ ... ]] [redirects]`.
    fn doubleBracket(p: *Parser) Error!void {
        if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
        p.o.control_flow = true;
        p.i += 2;
        p.depth += 1;
        defer p.depth -= 1;
        var group_depth: usize = 0;
        var expect_regex = false;
        var prev_op: ?[]const u8 = null;
        var prev_word: ?Word = null;
        var tokens: usize = 0;
        while (true) {
            p.blanks();
            if (p.i >= p.s.len) return p.fail("a control structure is not finished");
            if (p.s[p.i] == '\n') {
                try p.newline();
                continue;
            }
            if (!expect_regex) {
                if (p.at("]]") and (p.i + 2 == p.s.len or std.mem.findScalar(u8, " \t\n;&|)<>", p.s[p.i + 2]) != null)) {
                    if (group_depth != 0) return p.fail("parentheses do not match");
                    if (tokens == 0 or prev_op != null) return p.fail("a control structure is malformed");
                    p.i += 2;
                    return p.trailer();
                }
                if (p.at("&&") or p.at("||")) {
                    if (prev_op != null) return p.fail("a control structure is malformed");
                    p.i += 2;
                    prev_word = null;
                    prev_op = null;
                    tokens += 1;
                    continue;
                }
                const ch = p.s[p.i];
                if (ch == '!' and (p.i + 1 == p.s.len or std.mem.findScalar(u8, " \t\n()", p.s[p.i + 1]) != null)) {
                    p.i += 1;
                    prev_word = null;
                    tokens += 1;
                    continue;
                }
                if (ch == '(') {
                    group_depth += 1;
                    p.i += 1;
                    prev_word = null;
                    prev_op = null;
                    tokens += 1;
                    continue;
                }
                if (ch == ')') {
                    if (group_depth == 0) return p.fail("parentheses do not match");
                    group_depth -= 1;
                    p.i += 1;
                    prev_word = null;
                    prev_op = null;
                    tokens += 1;
                    continue;
                }
                if ((ch == '<' or ch == '>') and p.peek(1) != '(') {
                    p.i += 1;
                    prev_op = if (ch == '<') "<" else ">";
                    tokens += 1;
                    continue;
                }
                if (ch == ';' or ch == '&' or ch == '|') return p.fail("a control structure is malformed");
                const w = try p.testWord(false, group_depth) orelse return p.fail("a control structure is malformed");
                tokens += 1;
                if (prev_op) |op| {
                    if (isArithTestOp(op)) try p.checkArithWord(w);
                    if (std.mem.eql(u8, op, "-v")) try p.checkVarRefWord(w);
                    prev_op = null;
                    prev_word = w;
                    continue;
                }
                if (!w.quoted and std.mem.eql(u8, w.raw, "=~")) {
                    expect_regex = true;
                    prev_op = "=~";
                    prev_word = null;
                    continue;
                }
                if (!w.quoted and isArithTestOp(w.raw)) {
                    if (prev_word) |lhs| try p.checkArithWord(lhs) else return p.fail("a control structure is malformed");
                    prev_op = w.raw;
                    prev_word = null;
                    continue;
                }
                if (!w.quoted and std.mem.eql(u8, w.raw, "-v")) {
                    prev_op = "-v";
                    prev_word = null;
                    continue;
                }
                prev_word = w;
            } else {
                const w = try p.testWord(true, group_depth) orelse return p.fail("a control structure is malformed");
                tokens += 1;
                expect_regex = false;
                prev_op = null;
                prev_word = w;
            }
        }
    }

    fn testWord(p: *Parser, regex: bool, group_depth: usize) Error!?Word {
        var b: Builder = .{ .a = p.o.a };
        const start = p.i;
        var paren: usize = 0;
        var bracket = false;
        while (p.i < p.s.len) {
            const ch = p.s[p.i];
            if (regex) {
                if (!bracket and paren == 0) {
                    if (ch == ' ' or ch == '\t' or ch == '\n' or ch == ';') break;
                    if (p.at("&&") or p.at("||")) break;
                    if (ch == ')' and group_depth > 0) break;
                    if (p.at("]]") and (p.i + 2 == p.s.len or std.mem.findScalar(u8, " \t\n;&|)<>", p.s[p.i + 2]) != null)) break;
                }
                switch (ch) {
                    '\\' => {
                        if (p.peek(1) == '\n') {
                            p.i += 2;
                            continue;
                        }
                        if (p.i + 1 >= p.s.len) return p.fail("the command ends in a backslash");
                        b.quoted = true;
                        try b.append(p.s[p.i + 1]);
                        p.i += 2;
                    },
                    '\'' => if (bracket) {
                        try b.append(ch);
                        p.i += 1;
                    } else {
                        const end = std.mem.findScalarPos(u8, p.s, p.i + 1, '\'') orelse return p.fail("quotes do not match");
                        try b.appendSlice(p.s[p.i + 1 .. end]);
                        b.quoted = true;
                        p.i = end + 1;
                    },
                    '"' => if (bracket) {
                        try b.append(ch);
                        p.i += 1;
                    } else try p.doubleQuoted(&b),
                    '$', '`' => try p.expansion(&b, false),
                    '[' => {
                        if (bracket and p.i + 1 < p.s.len and (p.s[p.i + 1] == ':' or p.s[p.i + 1] == '.' or p.s[p.i + 1] == '=')) {
                            const tag = p.s[p.i + 1];
                            try b.appendSlice(p.s[p.i .. p.i + 2]);
                            p.i += 2;
                            var closed = false;
                            while (p.i < p.s.len) {
                                if (p.s[p.i] == tag and p.peek(1) == ']') {
                                    try b.appendSlice(p.s[p.i .. p.i + 2]);
                                    p.i += 2;
                                    closed = true;
                                    break;
                                }
                                try b.append(p.s[p.i]);
                                p.i += 1;
                            }
                            if (!closed) return p.fail("a control structure is malformed");
                            continue;
                        }
                        bracket = true;
                        try b.append(ch);
                        p.i += 1;
                    },
                    ']' => {
                        bracket = false;
                        try b.append(ch);
                        p.i += 1;
                    },
                    '(' => {
                        if (!bracket) paren += 1;
                        try b.append(ch);
                        p.i += 1;
                    },
                    ')' => {
                        if (!bracket) {
                            if (paren == 0) break;
                            paren -= 1;
                        }
                        try b.append(ch);
                        p.i += 1;
                    },
                    else => {
                        try b.append(ch);
                        p.i += 1;
                    },
                }
            } else {
                switch (ch) {
                    ' ', '\t', '\n', ';', '&', '|', '(', ')' => break,
                    '<', '>' => {
                        if (p.peek(1) != '(') break;
                        if (p.i != start) return p.fail("this process substitution is not supported");
                        p.i += 2;
                        p.o.substitution = true;
                        try p.nested();
                        try b.dynamic(substitution);
                    },
                    '\\' => {
                        if (p.peek(1) == '\n') {
                            p.i += 2;
                            continue;
                        }
                        if (p.i + 1 >= p.s.len) return p.fail("the command ends in a backslash");
                        b.quoted = true;
                        try b.append(p.s[p.i + 1]);
                        p.i += 2;
                    },
                    '\'' => {
                        const end = std.mem.findScalarPos(u8, p.s, p.i + 1, '\'') orelse return p.fail("quotes do not match");
                        try b.appendSlice(p.s[p.i + 1 .. end]);
                        b.quoted = true;
                        p.i = end + 1;
                    },
                    '"' => try p.doubleQuoted(&b),
                    '$', '`' => try p.expansion(&b, false),
                    else => {
                        try b.append(ch);
                        p.i += 1;
                    },
                }
            }
        }
        if (regex and (paren != 0 or bracket)) return p.fail("a control structure is malformed");
        if (p.i == start) return null;
        return .{
            .raw = p.s[start..p.i],
            .value = b.value.items,
            .static = b.static,
            .safe_int = b.safe_int or (b.static and isIntLiteral(b.value.items)),
            .quoted = b.quoted,
            .start = @intCast(start),
            .end = @intCast(p.i),
        };
    }

    fn checkArithWord(p: *Parser, w: Word) Error!void {
        if (w.static and isIntLiteral(w.value)) return;
        if (w.safe_int) return;
        var raw = w.raw;
        if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') raw = raw[1 .. raw.len - 1];
        if (raw.len >= 2 and raw[0] == '$') {
            if (isName(raw[1..])) {
                _ = try p.o.readArithVar(raw[1..]);
                return;
            }
            if (raw.len >= 4 and raw[1] == '{' and raw[raw.len - 1] == '}' and isName(raw[2 .. raw.len - 1])) {
                _ = try p.o.readArithVar(raw[2 .. raw.len - 1]);
                return;
            }
        }
        p.o.deferFail("arithmetic evaluates an unknown variable");
    }

    fn checkVarRefWord(p: *Parser, w: Word) Error!void {
        // In bash, `[[ -v $x ]]` evaluates subscripts inside `$x` as arithmetic.
        if (!w.static) {
            p.o.deferFail("variable test evaluates a dynamic variable reference");
            return;
        }
        const bracket = std.mem.findScalar(u8, w.value, '[') orelse return;
        if (w.quoted) {
            p.o.deferFail("variable test evaluates a quoted array subscript");
            return;
        }
        const close = std.mem.findScalarLast(u8, w.value, ']') orelse {
            p.o.deferFail("array subscript is malformed");
            return;
        };
        if (close <= bracket or close + 1 != w.value.len) {
            p.o.deferFail("array subscript is malformed");
            return;
        }
        const sub = w.value[bracket + 1 .. close];
        if (std.mem.eql(u8, sub, "@") or std.mem.eql(u8, sub, "*") or isIntLiteral(sub)) return;
        if (isName(sub)) {
            _ = try p.o.readArithVar(sub);
            return;
        }
        p.o.deferFail("array subscript evaluates an unknown expression");
    }

    /// `case word in [ ( ] pat [ | pat ]* ) list [ ;; | ;& | ;;& | ;| ] ... esac`
    fn caseStmt(p: *Parser) Error!void {
        if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
        p.o.control_flow = true;
        p.i += 4;
        p.depth += 1;
        defer p.depth -= 1;
        p.blanks();
        _ = try p.word() orelse return p.fail("a control structure is malformed");
        while (true) {
            p.blanks();
            if (p.i < p.s.len and p.s[p.i] == '\n') {
                try p.newline();
                continue;
            }
            break;
        }
        if (!std.mem.eql(u8, p.keyword(), "in")) return p.fail("a control structure is malformed");
        p.i += 2;
        while (true) {
            while (true) {
                p.blanks();
                if (p.i < p.s.len and p.s[p.i] == '\n') {
                    try p.newline();
                    continue;
                }
                break;
            }
            if (p.i >= p.s.len) return p.fail("a control structure is not finished");
            if (std.mem.eql(u8, p.keyword(), "esac")) {
                p.i += 4;
                return p.trailer();
            }
            if (p.s[p.i] == '(') {
                p.i += 1;
                p.blanks();
            }
            while (true) {
                p.blanks();
                _ = try p.word() orelse return p.fail("a control structure is malformed");
                p.blanks();
                if (p.i < p.s.len and p.s[p.i] == '|') {
                    if (p.peek(1) == '|') return p.fail("a control structure is malformed");
                    p.i += 1;
                    continue;
                }
                if (p.i < p.s.len and p.s[p.i] == ')') {
                    p.i += 1;
                    break;
                }
                return p.fail("a control structure is malformed");
            }
            try p.list(.case_item);
            if (p.at(";;&")) {
                p.i += 3;
            } else if (p.at(";;") or p.at(";&") or p.at(";|")) {
                p.i += 2;
            } else if (std.mem.eql(u8, p.keyword(), "esac")) {
                p.i += 4;
                return p.trailer();
            } else return p.fail("a control structure is malformed");
        }
    }

    /// `function name [()] <compound>`
    fn functionKeyword(p: *Parser) Error!void {
        p.i += "function".len;
        p.blanks();
        const name = p.funcName() orelse return p.fail("function definitions are not supported");
        p.i += name.len;
        p.blanks();
        if (p.i < p.s.len and p.s[p.i] == '(') {
            p.i += 1;
            p.blanks();
            if (p.i >= p.s.len or p.s[p.i] != ')') return p.fail("function definitions are not supported");
            p.i += 1;
        }
        return p.funcBody(name);
    }

    /// POSIX `name() <compound>` if present at `p.i`.
    fn tryPosixFunc(p: *Parser) Error!bool {
        const name = p.funcName() orelse return false;
        var j = p.i + name.len;
        while (j < p.s.len) {
            if (p.s[j] == ' ' or p.s[j] == '\t') {
                j += 1;
            } else if (j + 1 < p.s.len and p.s[j] == '\\' and p.s[j + 1] == '\n') {
                j += 2;
            } else break;
        }
        if (j >= p.s.len or p.s[j] != '(') return false;
        j += 1;
        while (j < p.s.len and (p.s[j] == ' ' or p.s[j] == '\t')) j += 1;
        if (j >= p.s.len or p.s[j] != ')') return false;
        p.i = j + 1;
        try p.funcBody(name);
        return true;
    }

    fn funcName(p: *Parser) ?[]const u8 {
        var end = p.i;
        while (end < p.s.len and std.mem.findScalar(u8, " \t\n;&|()<>\"'$`\\[]{}*", p.s[end]) == null) end += 1;
        const name = p.s[p.i..end];
        if (!isFuncName(name)) return null;
        return name;
    }

    fn funcBody(p: *Parser, name: []const u8) Error!void {
        if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
        p.o.control_flow = true;
        if (std.mem.eql(u8, name, "cd") or std.mem.eql(u8, name, "pushd") or std.mem.eql(u8, name, "popd")) {
            p.o.defines_chdir = true;
        }
        while (true) {
            p.blanks();
            if (p.i < p.s.len and p.s[p.i] == '\n') {
                try p.newline();
                continue;
            }
            break;
        }
        if (p.i >= p.s.len) return p.fail("function definitions are not supported");
        const int_mark = p.o.int_vars.items.len;
        defer p.o.int_vars.items.len = int_mark;
        if (p.s[p.i] == '(') {
            if (p.peek(1) == '(') return p.arithCmd(false);
            p.o.subshell = true;
            p.i += 1;
            try p.nested();
            return p.trailer();
        }
        const kw = p.keyword();
        if (std.mem.eql(u8, kw, "[[")) return p.doubleBracket();
        if (std.mem.eql(u8, kw, "case")) return p.caseStmt();
        const Block = enum { @"{", @"if", @"while", until, @"for" };
        const kind = std.meta.stringToEnum(Block, kw) orelse return p.fail("function definitions are not supported");
        p.i += kw.len;
        const close_word: []const u8 = switch (kind) {
            .@"{" => "}",
            .@"if" => "fi",
            .@"while", .until, .@"for" => "done",
        };
        const outer = p.open;
        p.open = .empty;
        defer p.open = outer;
        p.depth += 1;
        defer p.depth -= 1;
        try p.open.append(p.o.a, .{ .close = close_word, .int_mark = p.o.int_vars.items.len });
        if (kind == .@"for") try p.forHead();
        const body_cmds = try p.listCount(.close_open);
        if (kind == .@"{" and body_cmds == 0) return p.fail("a control structure is malformed");
    }

    /// The commands of `( ... )`; the opening character is already consumed.
    fn nested(p: *Parser) Error!void {
        if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
        const int_mark = p.o.int_vars.items.len;
        defer p.o.int_vars.items.len = int_mark;
        p.depth += 1;
        try p.list(.rparen);
        p.depth -= 1;
        p.i += 1;
    }

    /// Only redirections may follow a group.
    fn trailer(p: *Parser) Error!void {
        var redirects: std.ArrayList(*Redirect) = .empty;
        const start = p.i;
        while (true) {
            p.blanks();
            const r = try p.redirect() orelse break;
            try redirects.append(p.o.a, r);
        }
        if (p.i < p.s.len and std.mem.findScalar(u8, "\n;&|)", p.s[p.i]) == null) return p.fail("text after a group is not supported");
        if (redirects.items.len > 0) try p.add(&.{}, &.{}, redirects.items, start, false);
    }

    fn simple(p: *Parser, piped: bool, unconditional: bool) Error!void {
        const a = p.o.a;
        var assigns: std.ArrayList(Word) = .empty;
        var words: std.ArrayList(Word) = .empty;
        var redirects: std.ArrayList(*Redirect) = .empty;
        var saw_array_assign = false;
        const start = p.i;
        while (true) {
            p.blanks();
            if (try p.redirect()) |r| {
                try redirects.append(a, r);
                continue;
            }
            if (p.i >= p.s.len or std.mem.findScalar(u8, "\n;&|)", p.s[p.i]) != null) break;
            if (p.s[p.i] == '(') return p.fail("function definitions are not supported");
            const allow_array = words.items.len == 0 or (words.items[0].literal() and isDeclBuiltin(words.items[0].value));
            if (allow_array) {
                if (try p.tryArrayAssign()) |aw| {
                    if (words.items.len == 0) {
                        saw_array_assign = true;
                        try assigns.append(a, aw);
                    } else {
                        try words.append(a, aw);
                    }
                    continue;
                }
                if (try p.tryArrayElemAssign()) |ew| {
                    if (words.items.len == 0) {
                        saw_array_assign = true;
                        try assigns.append(a, ew);
                    } else {
                        try words.append(a, ew);
                    }
                    continue;
                }
            }
            const w = try p.word() orelse break;
            if (words.items.len == 0) {
                if (assignment(w.raw)) {
                    try assigns.append(a, w);
                    continue;
                }
                if (std.mem.findScalar(u8, w.raw, '[') != null and std.mem.findScalar(u8, w.raw, '=') != null) return p.fail("array assignments are not supported");
                if (saw_array_assign) return p.fail("array assignments are not supported");
            }
            try words.append(a, w);
        }
        if (words.items.len == 0 and assigns.items.len == 0 and redirects.items.len == 0) return p.fail("the command could not be parsed");
        try p.updateIntVars(assigns.items, words.items, unconditional);
        try p.add(assigns.items, words.items, redirects.items, start, piped);
    }

    /// `NAME=( ... )` or `NAME+=( ... )`.
    fn tryArrayAssign(p: *Parser) Error!?Word {
        const start = p.i;
        var j = start;
        while (j < p.s.len and (std.ascii.isAlphanumeric(p.s[j]) or p.s[j] == '_')) j += 1;
        const name = p.s[start..j];
        if (!isName(name)) return null;
        if (j < p.s.len and p.s[j] == '+') j += 1;
        if (j + 1 >= p.s.len or p.s[j] != '=' or p.s[j + 1] != '(') return null;
        if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
        try p.o.taintVar(name);
        p.i = j + 2;
        p.depth += 1;
        defer p.depth -= 1;
        while (true) {
            p.blanks();
            if (p.i >= p.s.len) return p.fail("parentheses do not match");
            if (p.s[p.i] == '\n') {
                try p.newline();
                continue;
            }
            if (p.s[p.i] == ')') {
                p.i += 1;
                break;
            }
            if (p.s[p.i] == '[') {
                p.i += 1;
                _ = try p.arithExpr(.rbracket, false);
                if (p.i >= p.s.len or p.s[p.i] != ']') return p.fail("array assignments are not supported");
                p.i += 1;
                if (p.i < p.s.len and p.s[p.i] == '+') p.i += 1;
                if (p.i >= p.s.len or p.s[p.i] != '=') return p.fail("array assignments are not supported");
                p.i += 1;
                if (p.i < p.s.len and std.mem.findScalar(u8, " \t\n)", p.s[p.i]) == null) {
                    _ = try p.word() orelse return p.fail("array assignments are not supported");
                }
                continue;
            }
            _ = try p.word() orelse return p.fail("array assignments are not supported");
        }
        return .{
            .raw = p.s[start..p.i],
            .value = p.s[start..p.i],
            .static = false,
            .start = @intCast(start),
            .end = @intCast(p.i),
        };
    }

    /// `NAME[sub]=val` or `NAME[sub]+=val`.
    fn tryArrayElemAssign(p: *Parser) Error!?Word {
        const start = p.i;
        var j = start;
        while (j < p.s.len and (std.ascii.isAlphanumeric(p.s[j]) or p.s[j] == '_')) j += 1;
        const name = p.s[start..j];
        if (!isName(name) or j >= p.s.len or p.s[j] != '[') return null;
        if (!looksLikeArrayElemAssign(p.s[j..])) return null;
        if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
        try p.o.taintVar(name);
        p.i = j + 1;
        p.depth += 1;
        defer p.depth -= 1;
        _ = try p.arithExpr(.rbracket, false);
        if (p.i >= p.s.len or p.s[p.i] != ']') return p.fail("array assignments are not supported");
        p.i += 1;
        if (p.i < p.s.len and p.s[p.i] == '+') p.i += 1;
        if (p.i >= p.s.len or p.s[p.i] != '=') return p.fail("array assignments are not supported");
        p.i += 1;
        if (p.i < p.s.len and std.mem.findScalar(u8, " \t\n;&|)", p.s[p.i]) == null) {
            _ = try p.word() orelse return p.fail("array assignments are not supported");
        }
        return .{
            .raw = p.s[start..p.i],
            .value = p.s[start..p.i],
            .static = false,
            .start = @intCast(start),
            .end = @intCast(p.i),
        };
    }

    fn updateIntVars(p: *Parser, assigns: []const Word, words: []const Word, list_unconditional: bool) Allocator.Error!void {
        const unconditional = list_unconditional and p.depth == 0 and p.open.items.len == 0;
        if (words.len == 0) {
            for (assigns) |w| try p.recordScalarAssign(w, unconditional);
            return;
        }
        // Unwrap `builtin` / `command` so `builtin read i` still taints `i`.
        var idx: usize = 0;
        while (idx < words.len) {
            if (!words[idx].literal()) {
                p.o.taint_all = true;
                return;
            }
            const cur = words[idx].value[if (std.mem.findScalarLast(u8, words[idx].value, '/')) |slash| slash + 1 else 0..];
            if (std.mem.eql(u8, cur, "builtin")) {
                idx += 1;
                if (idx < words.len and std.mem.eql(u8, words[idx].value, "--")) idx += 1;
                continue;
            }
            if (std.mem.eql(u8, cur, "command")) {
                idx += 1;
                while (idx < words.len and words[idx].literal() and words[idx].value.len > 1 and words[idx].value[0] == '-') {
                    if (std.mem.eql(u8, words[idx].value, "--")) {
                        idx += 1;
                        break;
                    }
                    // `-v` / `-V` only inspect commands, never run them.
                    if (std.mem.findAny(u8, words[idx].value[1..], "vV") != null) return;
                    idx += 1;
                }
                continue;
            }
            break;
        }
        if (idx >= words.len) return;
        const cmd_words = words[idx..];
        const name = cmd_words[0].value[if (std.mem.findScalarLast(u8, cmd_words[0].value, '/')) |slash| slash + 1 else 0..];
        if (std.mem.eql(u8, name, "integer")) {
            p.o.taint_all = true;
            p.o.deferFail("integer attribute evaluates assignments as arithmetic");
            return;
        }
        if (isDeclBuiltin(name)) {
            const is_local = std.mem.eql(u8, name, "local");
            for (cmd_words[1..]) |w| {
                if (!w.static) {
                    if (std.mem.findScalar(u8, w.raw, '=')) |eq| {
                        const lhs = std.mem.trimEnd(u8, w.raw[0..eq], "+");
                        const base = lhs[0 .. std.mem.findScalar(u8, lhs, '[') orelse lhs.len];
                        if (isName(base)) try p.o.taintVar(base) else p.o.taint_all = true;
                    } else p.o.taint_all = true;
                    continue;
                }
                if (w.value.len > 1 and w.value[0] == '-') {
                    if (std.mem.findScalar(u8, w.value[1..], 'n') != null) p.o.taint_all = true;
                    // `declare -i` / `typeset -i` / `local -i` evaluates assignments as arithmetic.
                    if (std.mem.findScalar(u8, w.value[1..], 'i') != null) {
                        p.o.taint_all = true;
                        p.o.deferFail("integer attribute evaluates assignments as arithmetic");
                    }
                    continue;
                }
                if (std.mem.findScalar(u8, w.raw, '=')) |_| {
                    try p.recordScalarAssign(w, unconditional and !is_local);
                }
            }
            return;
        }
        if (std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "mapfile") or std.mem.eql(u8, name, "readarray") or std.mem.eql(u8, name, "unset") or std.mem.eql(u8, name, "getopts")) {
            for (cmd_words[1..]) |w| {
                if (!w.literal()) {
                    p.o.taint_all = true;
                    continue;
                }
                if (w.value.len > 0 and w.value[0] == '-') continue;
                if (isName(w.value)) try p.o.taintVar(w.value);
            }
            return;
        }
        if (std.mem.eql(u8, name, "printf")) {
            var i: usize = 1;
            while (i < cmd_words.len) : (i += 1) {
                const v = cmd_words[i].value;
                if (std.mem.eql(u8, v, "--")) break;
                if (std.mem.eql(u8, v, "-v")) {
                    if (i + 1 < cmd_words.len and cmd_words[i + 1].literal() and isName(cmd_words[i + 1].value)) {
                        try p.o.taintVar(cmd_words[i + 1].value);
                    } else p.o.taint_all = true;
                    i += 1;
                } else if (std.mem.startsWith(u8, v, "-v") and v.len > 2) {
                    if (cmd_words[i].literal() and isName(v[2..])) try p.o.taintVar(v[2..]) else p.o.taint_all = true;
                }
            }
            return;
        }
        if (std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "source") or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "let")) {
            p.o.taint_all = true;
        }
    }

    fn recordScalarAssign(p: *Parser, w: Word, can_init: bool) Allocator.Error!void {
        const eq = std.mem.findScalar(u8, w.raw, '=') orelse return;
        const append = eq > 0 and w.raw[eq - 1] == '+';
        const lhs = if (append) w.raw[0 .. eq - 1] else w.raw[0..eq];
        if (!isName(lhs)) {
            const base = lhs[0 .. std.mem.findScalar(u8, lhs, '[') orelse lhs.len];
            if (isName(base)) try p.o.taintVar(base);
            return;
        }
        if (!append and w.static) {
            const val_eq = std.mem.findScalar(u8, w.value, '=') orelse return p.o.taintVar(lhs);
            const val = w.value[val_eq + 1 ..];
            if (isIntLiteral(val)) {
                if (can_init) try p.o.markIntVar(lhs);
                return;
            }
        }
        try p.o.taintVar(lhs);
    }

    fn add(p: *Parser, assigns: []const Word, words: []const Word, redirects: []const *Redirect, start: usize, piped: bool) Error!void {
        const o = p.o;
        if (o.commands.items.len >= max_commands) return p.fail("there are too many commands");
        const list_out = try o.a.alloc(Redirect, redirects.len);
        for (list_out, redirects) |*out, r| {
            out.* = r.*;
            // The body arrives with the next newline; fill in the stored copy.
            for (p.heredocs.items) |*h| if (h.redirect == r) {
                h.redirect = out;
            };
        }
        try o.commands.append(o.a, .{
            .assigns = assigns,
            .words = words,
            .redirects = list_out,
            .text = std.mem.trim(u8, p.s[start..p.i], " \t\n"),
            .source = p.s,
            .depth = p.depth,
            .piped = piped,
        });
    }

    // ---- redirections -------------------------------------------------------

    fn redirect(p: *Parser) Error!?*Redirect {
        var j = p.i;
        while (j < p.s.len and std.ascii.isDigit(p.s[j])) j += 1;
        const digits = p.s[p.i..j];
        const rest = p.s[j..];
        if (rest.len == 0) return null;
        const both = digits.len == 0 and std.mem.startsWith(u8, rest, "&>");
        if (rest[0] != '<' and rest[0] != '>' and !both) return null;
        if (rest.len > 1 and rest[1] == '(' and !both) return null; // process substitution
        const Row = struct { []const u8, Redirect.Op };
        const table = [_]Row{
            .{ "&>>", .both }, .{ "&>", .both }, .{ "<<<", .herestring }, .{ "<<-", .heredoc }, .{ "<<", .heredoc },
            .{ "<>", .rdwr },  .{ "<&", .dup },  .{ "<", .in },           .{ ">>", .append },   .{ ">|", .clobber },
            .{ ">&", .dup },   .{ ">", .out },
        };
        const row = for (table) |x| {
            if (std.mem.startsWith(u8, rest, x[0])) break x;
        } else unreachable; // `rest` starts with `<`, `>` or `&>`
        p.i = j + row[0].len;
        // zsh: `>!`, `>>|` and `>&|` also write.
        if (p.i < p.s.len and std.mem.findScalar(u8, "!|&", p.s[p.i]) != null) return p.fail("this redirection is not supported");
        p.blanks();
        const target = try p.word() orelse return p.fail("a redirection has no target");
        const r = try p.o.a.create(Redirect);
        r.* = .{ .op = row[1], .fd = if (digits.len > 0) std.fmt.parseInt(u32, digits, 10) catch null else null, .target = target };
        if (r.op == .dup) {
            const v = target.value;
            // What is only known at run time can be the name of a file.
            const is_fd = target.static and v.len > 0 and for (v, 0..) |ch, k| {
                if (!std.ascii.isDigit(ch) and !(ch == '-' and k + 1 == v.len)) break false;
            } else true;
            // `>& file` writes both streams to the file.
            if (!is_fd) r.op = if (row[0][0] == '>') .both else .in;
        }
        if (r.op == .heredoc) try p.heredocs.append(p.o.a, .{
            .redirect = r,
            .delimiter = target.value,
            .quoted = target.quoted,
            .strip_tabs = row[0].len == 3,
        });
        if (r.op == .heredoc and !target.static) return p.fail("this here-document is not supported");
        return r;
    }

    // ---- words --------------------------------------------------------------

    const Builder = struct {
        a: Allocator,
        value: std.ArrayList(u8) = .empty,
        static: bool = true,
        /// True only when this word consists solely of a guaranteed integer
        /// expansion (such as `${#a[@]}` or `$#`).
        safe_int: bool = false,
        glob: bool = false,
        quoted: bool = false,
        parts: usize = 0,

        fn append(b: *Builder, ch: u8) Error!void {
            b.safe_int = false;
            b.parts += 1;
            try b.value.append(b.a, ch);
        }

        fn appendSlice(b: *Builder, s: []const u8) Error!void {
            b.safe_int = false;
            b.parts += 1;
            try b.value.appendSlice(b.a, s);
        }

        fn dynamic(b: *Builder, marker: []const u8) Error!void {
            b.static = false;
            b.safe_int = false;
            b.parts += 1;
            try b.value.appendSlice(b.a, marker);
        }

        fn dynamicInt(b: *Builder, marker: []const u8) Error!void {
            b.static = false;
            b.safe_int = (b.parts == 0 and b.value.items.len == 0);
            b.parts += 1;
            try b.value.appendSlice(b.a, marker);
        }
    };

    /// The next word, or null at an operator.
    fn word(p: *Parser) Error!?Word {
        var b: Builder = .{ .a = p.o.a };
        const start = p.i;
        var braces: usize = 0;
        var brace = false;
        while (p.i < p.s.len) {
            const ch = p.s[p.i];
            switch (ch) {
                ' ', '\t', '\n', ';', '&', '|', ')' => break,
                '<', '>' => {
                    if (p.peek(1) != '(') break;
                    if (p.i != start) return p.fail("this process substitution is not supported");
                    p.i += 2;
                    p.o.substitution = true;
                    try p.nested();
                    try b.dynamic(substitution);
                },
                // A glob qualifier or `=( )` in zsh, an extended glob or a
                // function in bash.
                '(' => {
                    if (p.i == start) break;
                    return p.fail("parentheses inside a word are not supported");
                },
                '\\' => {
                    if (p.peek(1) == '\n') {
                        p.i += 2;
                        continue;
                    }
                    if (p.i + 1 >= p.s.len) return p.fail("the command ends in a backslash");
                    b.quoted = true;
                    try b.append(p.s[p.i + 1]);
                    p.i += 2;
                },
                '\'' => {
                    const end = std.mem.findScalarPos(u8, p.s, p.i + 1, '\'') orelse return p.fail("quotes do not match");
                    try b.appendSlice(p.s[p.i + 1 .. end]);
                    b.quoted = true;
                    p.i = end + 1;
                },
                '"' => try p.doubleQuoted(&b),
                '$', '`' => try p.expansion(&b, false),
                '*', '?', '[' => {
                    // A bracket that is never closed, as in `[ -f x ]`, is
                    // an ordinary character.
                    b.glob = b.glob or ch != '[' or closes(p.s[p.i + 1 ..]);
                    try b.append(ch);
                    p.i += 1;
                },
                '{', '}', ',' => {
                    if (ch == '{') braces += 1;
                    if (braces > 0 and ch == ',') brace = true;
                    try b.append(ch);
                    p.i += 1;
                },
                '~' => {
                    // `~user`, `~+` and `~-` depend on the machine.
                    const next = p.peek(1);
                    if (p.i == start and next != 0 and std.mem.findScalar(u8, "/ \t\n;&|)<>", next) == null) {
                        try b.dynamic(substitution);
                    } else try b.append(ch);
                    p.i += 1;
                },
                '=' => {
                    // zsh: `=ls` is the path of ls.
                    if (p.i == start and p.i + 1 < p.s.len and (std.ascii.isAlphabetic(p.peek(1)))) b.static = false;
                    try b.append(ch);
                    p.i += 1;
                },
                else => {
                    try b.append(ch);
                    p.i += 1;
                },
            }
        }
        if (p.i == start) return null;
        return .{
            .raw = p.s[start..p.i],
            .value = b.value.items,
            .static = b.static,
            .safe_int = b.safe_int or (b.static and isIntLiteral(b.value.items)),
            .glob = b.glob,
            // `{a,b}` and `{1..3}`; a lone `{}` stays as it is.
            .brace = brace or (braces > 0 and std.mem.find(u8, b.value.items, "..") != null),
            .quoted = b.quoted,
            .start = @intCast(start),
            .end = @intCast(p.i),
        };
    }

    fn doubleQuoted(p: *Parser, b: *Builder) Error!void {
        b.quoted = true;
        p.i += 1;
        while (p.i < p.s.len) switch (p.s[p.i]) {
            '"' => {
                p.i += 1;
                return;
            },
            '\\' => {
                const next = p.peek(1);
                if (next == '\n') {
                    p.i += 2;
                    continue;
                }
                if (std.mem.findScalar(u8, "$`\"\\", next) == null or next == 0) {
                    try b.append('\\');
                    p.i += 1;
                } else {
                    try b.append(next);
                    p.i += 2;
                }
            },
            '$', '`' => try p.expansion(b, true),
            else => |ch| {
                try b.append(ch);
                p.i += 1;
            },
        };
        return p.fail("quotes do not match");
    }

    /// Something that starts with `$` or a backquote.
    fn expansion(p: *Parser, b: *Builder, in_quotes: bool) Error!void {
        if (p.s[p.i] == '`') return p.backquotes(b);
        const next = p.peek(1);
        switch (next) {
            '(' => {
                if (p.peek(2) == '(') return p.arithExpansion(b);
                p.i += 2;
                p.o.substitution = true;
                try p.nested();
                try b.dynamic(substitution);
            },
            '{' => try p.parameter(b, in_quotes),
            '[' => return p.fail("arithmetic is not supported"),
            '\'' => if (in_quotes) {
                try b.append('$');
                p.i += 1;
            } else try p.ansiQuoted(b),
            '"' => {
                p.i += 1;
                if (in_quotes) {
                    try b.append('$');
                } else try p.doubleQuoted(b);
            },
            '#', '?', '$' => {
                p.i += 2;
                try b.dynamicInt(positional);
            },
            '0'...'9', '@', '*', '!', '-' => {
                p.i += 2;
                try b.dynamic(positional);
            },
            else => {
                p.i += 1;
                const start = p.i;
                while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_')) p.i += 1;
                if (p.i == start) {
                    return b.append('$');
                }
                // zsh reads `$x[1]` as an array subscript while bash reads `[1]`
                // as a glob. Defer failure so any `$(cmd)` inside `[...]` is still
                // extracted and denied.
                if (!in_quotes and p.peek(0) == '[') p.o.deferFail("array elements without braces are not supported");
                try b.dynamic(variable);
            },
        }
    }

    /// `$(( expr ))`
    fn arithExpansion(p: *Parser, b: *Builder) Error!void {
        if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
        p.i += 3;
        p.o.substitution = true;
        p.depth += 1;
        const safe = try p.arithExpr(.double_rparen, false);
        if (!p.at("))")) return p.fail("parentheses do not match");
        p.i += 2;
        p.depth -= 1;
        if (safe) try b.dynamicInt(substitution) else try b.dynamic(substitution);
    }

    const ArithMode = enum { double_rparen, for_clause, rbracket, slice_colon_or_rbrace };

    /// Parses an arithmetic expression until its closing delimiter (which is left
    /// unconsumed). Returns true when every evaluated part is provably a safe integer.
    fn arithExpr(p: *Parser, mode: ArithMode, allow_init: bool) Error!bool {
        var safe = true;
        var paren_depth: usize = 0;
        var ternary_depth: usize = 0;
        var at_subexpr_start = true;
        var assign_lhs: ?[]const u8 = null;
        var subexpr_safe = true;
        while (p.i < p.s.len) {
            const ch = p.s[p.i];
            if (ch == ' ' or ch == '\t') {
                p.i += 1;
                continue;
            }
            if (p.at("\\\n")) {
                p.i += 2;
                continue;
            }
            if (ch == '\n') {
                try p.newline();
                continue;
            }
            if (paren_depth == 0) {
                switch (mode) {
                    .double_rparen => if (ch == ')') break,
                    .for_clause => if (ch == ';' or ch == ')') break,
                    .rbracket => if (ch == ']') break,
                    .slice_colon_or_rbrace => if (ch == '}' or (ch == ':' and ternary_depth == 0)) break,
                }
            }
            if (ch == ',' and paren_depth == 0) {
                if (assign_lhs) |lhs| {
                    if (!subexpr_safe) {
                        try p.o.taintVar(lhs);
                    } else if (allow_init) {
                        try p.o.markIntVar(lhs);
                    }
                }
                assign_lhs = null;
                subexpr_safe = true;
                at_subexpr_start = true;
                p.i += 1;
                continue;
            }
            if (ch == '(') {
                paren_depth += 1;
                at_subexpr_start = false;
                p.i += 1;
                continue;
            }
            if (ch == ')') {
                if (paren_depth == 0) return p.fail("parentheses do not match");
                paren_depth -= 1;
                at_subexpr_start = false;
                p.i += 1;
                continue;
            }
            if (ch == '?') {
                ternary_depth += 1;
                at_subexpr_start = false;
                p.i += 1;
                continue;
            }
            if (ch == ':') {
                if (ternary_depth == 0) return p.fail("arithmetic expression is malformed");
                ternary_depth -= 1;
                at_subexpr_start = false;
                p.i += 1;
                continue;
            }
            if (std.ascii.isDigit(ch)) {
                at_subexpr_start = false;
                p.i += 1;
                if (ch == '0' and p.i < p.s.len and (p.s[p.i] == 'x' or p.s[p.i] == 'X')) {
                    p.i += 1;
                    const hex_start = p.i;
                    while (p.i < p.s.len and std.ascii.isHex(p.s[p.i])) p.i += 1;
                    if (p.i == hex_start) return p.fail("arithmetic expression is malformed");
                } else {
                    while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
                    if (p.i < p.s.len and p.s[p.i] == '#') {
                        p.i += 1;
                        const base_start = p.i;
                        while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_' or p.s[p.i] == '@')) p.i += 1;
                        if (p.i == base_start) return p.fail("arithmetic expression is malformed");
                    }
                }
                continue;
            }
            if (std.ascii.isAlphabetic(ch) or ch == '_') {
                const id_start = p.i;
                while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_')) p.i += 1;
                const name = p.s[id_start..p.i];
                var j = p.i;
                while (j < p.s.len and (p.s[j] == ' ' or p.s[j] == '\t')) j += 1;
                if (j < p.s.len and p.s[j] == '[') {
                    // Array reference inside arithmetic: always parse subscript to
                    // extract `$(cmd)`, and defer failure because the element's
                    // string value is evaluated as arithmetic.
                    if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
                    p.i = j + 1;
                    p.depth += 1;
                    _ = try p.arithExpr(.rbracket, false);
                    p.depth -= 1;
                    if (p.i >= p.s.len or p.s[p.i] != ']') return p.fail("arithmetic expression is malformed");
                    p.i += 1;
                    p.o.deferFail("arithmetic evaluates an array element");
                    safe = false;
                    subexpr_safe = false;
                    at_subexpr_start = false;
                    continue;
                }
                // Plain assignment `NAME = expr` at start of a comma clause.
                if (at_subexpr_start and paren_depth == 0 and j < p.s.len and p.s[j] == '=' and (j + 1 >= p.s.len or p.s[j + 1] != '=')) {
                    assign_lhs = name;
                    p.i = j + 1;
                    at_subexpr_start = false;
                    continue;
                }
                // Any other variable reference reads the variable's value as arithmetic.
                const is_compound_assign = j < p.s.len and ((p.s[j] == '+' and j + 1 < p.s.len and (p.s[j + 1] == '+' or p.s[j + 1] == '=')) or
                    (p.s[j] == '-' and j + 1 < p.s.len and (p.s[j + 1] == '-' or p.s[j + 1] == '=')) or
                    (std.mem.findScalar(u8, "*/%&^|", p.s[j]) != null and j + 1 < p.s.len and p.s[j + 1] == '=') or
                    ((std.mem.startsWith(u8, p.s[j..], "<<=") or std.mem.startsWith(u8, p.s[j..], ">>="))));
                if (!try p.o.readArithVar(name)) {
                    safe = false;
                    subexpr_safe = false;
                    if (is_compound_assign) try p.o.taintVar(name);
                } else if (is_compound_assign) {
                    if (assign_lhs == null) assign_lhs = name;
                }
                at_subexpr_start = false;
                continue;
            }
            if (ch == '$' or ch == '`') {
                at_subexpr_start = false;
                var sink: Builder = .{ .a = p.o.a };
                const exp_start = p.i;
                try p.expansion(&sink, false);
                const exp_raw = p.s[exp_start..p.i];
                if (sink.safe_int) continue;
                if (exp_raw.len >= 2 and exp_raw[0] == '$') {
                    if (isName(exp_raw[1..])) {
                        if (!try p.o.readArithVar(exp_raw[1..])) {
                            safe = false;
                            subexpr_safe = false;
                        }
                        continue;
                    }
                    if (exp_raw.len >= 4 and exp_raw[1] == '{' and exp_raw[exp_raw.len - 1] == '}' and isName(exp_raw[2 .. exp_raw.len - 1])) {
                        if (!try p.o.readArithVar(exp_raw[2 .. exp_raw.len - 1])) {
                            safe = false;
                            subexpr_safe = false;
                        }
                        continue;
                    }
                }
                p.o.deferFail("arithmetic evaluates a dynamic expansion");
                safe = false;
                subexpr_safe = false;
                continue;
            }
            if (ch == '"') {
                at_subexpr_start = false;
                var sink: Builder = .{ .a = p.o.a };
                try p.doubleQuoted(&sink);
                if (sink.static and isIntLiteral(sink.value.items)) continue;
                p.o.deferFail("arithmetic evaluates a quoted string");
                safe = false;
                subexpr_safe = false;
                continue;
            }
            if (ch == '\'') {
                at_subexpr_start = false;
                const end = std.mem.findScalarPos(u8, p.s, p.i + 1, '\'') orelse return p.fail("quotes do not match");
                const inner = p.s[p.i + 1 .. end];
                p.i = end + 1;
                if (isIntLiteral(inner)) continue;
                p.o.deferFail("arithmetic evaluates a quoted string");
                safe = false;
                subexpr_safe = false;
                continue;
            }
            if (ch == '\\') {
                if (p.i + 1 >= p.s.len) return p.fail("the command ends in a backslash");
                p.o.deferFail("arithmetic contains an escaped token");
                safe = false;
                subexpr_safe = false;
                at_subexpr_start = false;
                p.i += 2;
                continue;
            }
            if (std.mem.findScalar(u8, "+-*/%<>=!&|^~", ch) != null) {
                at_subexpr_start = false;
                p.i += 1;
                continue;
            }
            return p.fail("arithmetic expression is malformed");
        }
        if (paren_depth != 0) return p.fail("parentheses do not match");
        if (ternary_depth != 0) return p.fail("arithmetic expression is malformed");
        if (assign_lhs) |lhs| {
            if (!subexpr_safe) {
                try p.o.taintVar(lhs);
            } else if (allow_init) {
                try p.o.markIntVar(lhs);
            }
        }
        return safe;
    }

    /// `${name}`, `${#name}`, `${a[i]}`, `${x:-y}`, `${x%y}`, `${x/a/b}`,
    /// `${x:off:len}`, `${x^^}`, `${!a[@]}`, and nested expansions/substitutions.
    fn parameter(p: *Parser, b: *Builder, in_quotes: bool) Error!void {
        if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
        p.i += 2;
        if (p.i >= p.s.len) return p.fail("braces do not match");
        p.depth += 1;
        defer p.depth -= 1;

        // Zsh parameter expansion flags such as `${(e)x}` can execute code.
        if (p.s[p.i] == '(') return p.fail("this parameter expansion is not supported");

        var has_hash = false;
        var has_bang = false;
        if (p.s[p.i] == '#' and p.i + 1 < p.s.len and (isNameStart(p.s[p.i + 1]) or p.s[p.i + 1] == '@' or p.s[p.i + 1] == '*')) {
            has_hash = true;
            p.i += 1;
        } else if (p.s[p.i] == '!' and p.i + 1 < p.s.len and isNameStart(p.s[p.i + 1])) {
            has_bang = true;
            p.i += 1;
        }

        const name_start = p.i;
        var is_ident = false;
        var is_int_special = false;
        if (p.i < p.s.len and isNameStart(p.s[p.i])) {
            is_ident = true;
            while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_')) p.i += 1;
        } else if (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) {
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
        } else if (p.i < p.s.len and std.mem.findScalar(u8, "@*#?$!-", p.s[p.i]) != null) {
            is_int_special = p.s[p.i] == '#' or p.s[p.i] == '?' or p.s[p.i] == '$';
            p.i += 1;
        } else return p.fail("this parameter expansion is not supported");

        const name = p.s[name_start..p.i];
        const marker = if (is_ident) variable else positional;

        if (has_bang) {
            // Allow `${!a[@]}` / `${!a[*]}` (array keys) and `${!prefix*}` / `${!prefix@}`.
            // Reject `${!var}` indirect expansion because bash evaluates subscripts inside `var`.
            if (is_ident and (p.at("[@]}") or p.at("[*]}"))) {
                p.i += 4;
                return b.dynamic(variable);
            }
            if (is_ident and (p.at("*}") or p.at("@}"))) {
                p.i += 2;
                return b.dynamic(variable);
            }
            return p.fail("this parameter expansion is not supported");
        }

        var subscript_safe = true;
        if (p.i < p.s.len and p.s[p.i] == '[') {
            if (!is_ident) return p.fail("array elements are not supported");
            p.i += 1;
            if (p.at("@]") or p.at("*]")) {
                p.i += 2;
            } else {
                subscript_safe = try p.arithExpr(.rbracket, false);
                if (p.i >= p.s.len or p.s[p.i] != ']') return p.fail("array elements are not supported");
                p.i += 1;
            }
        }

        if (has_hash) {
            if (p.i >= p.s.len or p.s[p.i] != '}') return p.fail("this parameter expansion is not supported");
            p.i += 1;
            if (subscript_safe) return b.dynamicInt(marker);
            return b.dynamic(marker);
        }

        if (p.i >= p.s.len) return p.fail("braces do not match");
        if (p.s[p.i] == '}') {
            p.i += 1;
            if (is_int_special) return b.dynamicInt(positional);
            return b.dynamic(marker);
        }

        const ch = p.s[p.i];
        if (ch == '@') return p.fail("this parameter expansion is not supported");

        // `:-`, `-`, `:=`, `=`, `:+`, `+`, `:?`, `?`
        const is_colon_op = ch == ':' and p.i + 1 < p.s.len and std.mem.findScalar(u8, "-=+?", p.s[p.i + 1]) != null;
        if (is_colon_op or std.mem.findScalar(u8, "-=+?", ch) != null) {
            const op_char = if (is_colon_op) p.s[p.i + 1] else ch;
            if (op_char == '=' and is_ident) try p.o.taintVar(name);
            p.i += if (is_colon_op) 2 else 1;
            var operand: Builder = .{ .a = p.o.a };
            try p.paramWord(&operand, in_quotes);
            if (op_char == '-' and operand.value.items.len > 0 and operand.static) {
                b.static = false;
                b.safe_int = false;
                b.parts += 1;
                return b.value.appendSlice(b.a, operand.value.items);
            }
            if (std.mem.find(u8, operand.value.items, substitution) != null) return b.dynamic(substitution);
            return b.dynamic(marker);
        }

        // Substring slicing `${x:offset[:length]}` (arithmetic context).
        if (ch == ':') {
            p.i += 1;
            _ = try p.arithExpr(.slice_colon_or_rbrace, false);
            if (p.i < p.s.len and p.s[p.i] == ':') {
                p.i += 1;
                _ = try p.arithExpr(.slice_colon_or_rbrace, false);
            }
            if (p.i >= p.s.len or p.s[p.i] != '}') return p.fail("braces do not match");
            p.i += 1;
            return b.dynamic(marker);
        }

        // Prefix/suffix stripping (`#`, `##`, `%`, `%%`), substitution (`/`, `//`, `/#`, `/%`),
        // and case modification (`^`, `^^`, `,`, `,,`).
        if (ch == '#' or ch == '%' or ch == '/' or ch == '^' or ch == ',') {
            p.i += 1;
            if (p.i < p.s.len and (p.s[p.i] == ch or (ch == '/' and (p.s[p.i] == '#' or p.s[p.i] == '%')))) p.i += 1;
            var operand: Builder = .{ .a = p.o.a };
            try p.paramWord(&operand, in_quotes);
            if (std.mem.find(u8, operand.value.items, substitution) != null) return b.dynamic(substitution);
            return b.dynamic(marker);
        }

        return p.fail("this parameter expansion is not supported");
    }

    /// Reads the operand/pattern of `${x<op>...}` up to and consuming the closing `}`.
    fn paramWord(p: *Parser, out: *Builder, in_quotes: bool) Error!void {
        var sq_parity = false;
        while (p.i < p.s.len) {
            const ch = p.s[p.i];
            switch (ch) {
                '}' => {
                    // bash and zsh disagree on `}` inside `'...'` within `"${...}"`.
                    if (in_quotes and sq_parity) return p.fail("this parameter expansion is not supported");
                    p.i += 1;
                    return;
                },
                '\\' => {
                    const next = p.peek(1);
                    if (next == '\n') {
                        p.i += 2;
                        continue;
                    }
                    if (p.i + 1 >= p.s.len) return p.fail("the command ends in a backslash");
                    out.quoted = true;
                    try out.value.append(out.a, next);
                    p.i += 2;
                },
                '"' => try p.doubleQuoted(out),
                '\'' => if (in_quotes) {
                    sq_parity = !sq_parity;
                    try out.value.append(out.a, '\'');
                    p.i += 1;
                } else {
                    const end = std.mem.findScalarPos(u8, p.s, p.i + 1, '\'') orelse return p.fail("quotes do not match");
                    try out.value.appendSlice(out.a, p.s[p.i + 1 .. end]);
                    out.quoted = true;
                    p.i = end + 1;
                },
                '$', '`' => try p.expansion(out, in_quotes),
                else => {
                    try out.value.append(out.a, ch);
                    p.i += 1;
                },
            }
        }
        return p.fail("braces do not match");
    }

    fn backquotes(p: *Parser, b: *Builder) Error!void {
        p.i += 1;
        var text: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.i >= p.s.len) return p.fail("quotes do not match");
            const ch = p.s[p.i];
            if (ch == '`') break;
            if (ch == '\\' and std.mem.findScalar(u8, "`\\$", p.peek(1)) != null and p.peek(1) != 0) p.i += 1;
            try text.append(b.a, p.s[p.i]);
            p.i += 1;
        }
        p.i += 1;
        p.o.substitution = true;
        try p.o.script(text.items, p.depth + 1);
        try b.dynamic(substitution);
    }

    /// `$'...'`
    fn ansiQuoted(p: *Parser, b: *Builder) Error!void {
        b.quoted = true;
        p.i += 2;
        while (p.i < p.s.len) {
            const ch = p.s[p.i];
            p.i += 1;
            if (ch == '\'') return;
            if (ch != '\\') {
                try b.append(ch);
                continue;
            }
            const e = p.peek(0);
            p.i += 1;
            const simple_escape: ?u8 = switch (e) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                'a' => 7,
                'b' => 8,
                'e', 'E' => 27,
                'f' => 12,
                'v' => 11,
                '\\', '\'', '"', '?' => e,
                else => null,
            };
            if (simple_escape) |x| {
                try b.append(x);
                continue;
            }
            const base: u8, const limit: usize = switch (e) {
                '0'...'7' => .{ 8, 3 },
                'x' => .{ 16, 2 },
                'u' => .{ 16, 4 },
                'U' => .{ 16, 8 },
                else => return p.fail("this escape sequence is not supported"),
            };
            if (base == 8) p.i -= 1;
            const start = p.i;
            while (p.i < p.s.len and p.i - start < limit) : (p.i += 1) _ = std.fmt.charToDigit(p.s[p.i], base) catch break;
            const cp = std.fmt.parseInt(u32, p.s[start..p.i], base) catch return p.fail("this escape sequence is not supported");
            if (cp == 0) return p.fail("this escape sequence is not supported");
            if (e == 'u' or e == 'U') {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(std.math.cast(u21, cp) orelse return p.fail("this escape sequence is not supported"), &buf) catch return p.fail("this escape sequence is not supported");
                try b.appendSlice(buf[0..n]);
            } else try b.append(@truncate(cp));
        }
        return p.fail("quotes do not match");
    }
};

/// Whether `]` follows before the word ends.
fn closes(s: []const u8) bool {
    for (s) |ch| {
        if (ch == ']') return true;
        if (std.mem.findScalar(u8, " \t\n;&|()<>", ch) != null) return false;
    }
    return false;
}

fn isNameStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isName(s: []const u8) bool {
    if (s.len == 0 or !isNameStart(s[0])) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

fn isFuncName(s: []const u8) bool {
    if (s.len == 0 or !isNameStart(s[0])) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "_-.:", ch) == null) return false;
    const reserved = [_][]const u8{
        "if",   "then", "elif",     "else", "fi",     "while",  "until", "for", "in", "do", "done",
        "case", "esac", "function", "time", "select", "coproc",
    };
    for (reserved) |r| if (std.mem.eql(u8, r, s)) return false;
    return true;
}

fn isDeclBuiltin(s: []const u8) bool {
    return std.mem.eql(u8, s, "local") or std.mem.eql(u8, s, "declare") or std.mem.eql(u8, s, "typeset") or std.mem.eql(u8, s, "readonly") or std.mem.eql(u8, s, "export");
}

fn isArithTestOp(s: []const u8) bool {
    return std.mem.eql(u8, s, "-eq") or std.mem.eql(u8, s, "-ne") or std.mem.eql(u8, s, "-lt") or std.mem.eql(u8, s, "-le") or std.mem.eql(u8, s, "-gt") or std.mem.eql(u8, s, "-ge");
}

fn isIntLiteral(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[i] == '+' or s[i] == '-') i += 1;
    if (i >= s.len) return false;
    if (s[i] == '0' and i + 1 < s.len and (s[i + 1] == 'x' or s[i + 1] == 'X')) {
        i += 2;
        if (i >= s.len) return false;
        while (i < s.len) : (i += 1) if (!std.ascii.isHex(s[i])) return false;
        return true;
    }
    while (i < s.len) : (i += 1) if (!std.ascii.isDigit(s[i])) return false;
    return true;
}

/// Lightweight lookahead from `[` to distinguish `a[sub]=val` from a glob word `r[m]`.
fn looksLikeArrayElemAssign(s: []const u8) bool {
    if (s.len == 0 or s[0] != '[') return false;
    var i: usize = 1;
    var bracket_depth: usize = 1;
    var paren_depth: usize = 0;
    var in_single = false;
    var in_double = false;
    while (i < s.len and bracket_depth > 0) : (i += 1) {
        const ch = s[i];
        if (in_single) {
            if (ch == '\'') in_single = false;
            continue;
        }
        if (ch == '\\' and i + 1 < s.len) {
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
        if (ch == '\n' and paren_depth == 0) return false;
        if (ch == '(') {
            paren_depth += 1;
        } else if (ch == ')' and paren_depth > 0) {
            paren_depth -= 1;
        } else if (paren_depth == 0) {
            if (ch == '[') bracket_depth += 1 else if (ch == ']') bracket_depth -= 1;
        }
    }
    if (bracket_depth != 0) return false;
    if (i < s.len and s[i] == '+') i += 1;
    return i < s.len and s[i] == '=';
}

/// Whether `raw` starts with `NAME=` or `NAME+=`.
pub fn assignment(raw: []const u8) bool {
    const eq = std.mem.findScalar(u8, raw, '=') orelse return false;
    const name = if (eq > 0 and raw[eq - 1] == '+') raw[0 .. eq - 1] else raw[0..eq];
    return isName(name);
}

// ---- tests ------------------------------------------------------------------

const Dump = struct {
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),

    /// `cmd arg|cmd` with `V`, `P`, `S` for unknown parts, or `!reason`.
    fn of(d: *Dump, text: []const u8) ![]const u8 {
        const a = d.arena.allocator();
        const r = try parse(a, text);
        if (r.incomplete) |_| return "!";
        var out: std.ArrayList(u8) = .empty;
        for (r.commands, 0..) |cmd, i| {
            if (i > 0) try out.append(a, '|');
            for (cmd.assigns) |w| try out.print(a, "[{s}]", .{w.value});
            for (cmd.words, 0..) |w, k| try out.print(a, "{s}{s}", .{ if (k > 0) " " else "", w.value });
            for (cmd.redirects) |x| try out.print(a, "<{t} {s}>", .{ x.op, x.target.value });
        }
        var text_out = try std.mem.replaceOwned(u8, a, out.items, variable, "V");
        text_out = try std.mem.replaceOwned(u8, a, text_out, positional, "P");
        return std.mem.replaceOwned(u8, a, text_out, substitution, "S");
    }
};

test "shell_parse: commands, words and redirections" {
    var d: Dump = .{};
    defer d.arena.deinit();
    const cases = [_][2][]const u8{
        .{ "ls -la", "ls -la" },
        .{ "a && b || c; d | e |& f & g\nh", "a|b|c|d|e|f|g|h" },
        .{ "r\\m 'a b' \"c $x d\"", "rm a b c V d" },
        .{ "$'\\x72m' -rf /", "rm -rf /" },
        .{ "$'\\162\\u006d' x", "rm x" },
        .{ "echo $(rm x) `rm y`", "rm x|rm y|echo S S" },
        .{ "echo \"$(a \"$(b)\")\"", "b|a S|echo S" },
        .{ "diff <(a) <(b c)", "a|b c|diff S S" },
        .{ "(a; b) > f", "a|b|<out f>" },
        .{ "{ a; b; } 2>&1", "a|b|<dup 1>" },
        .{ "if a; then b; elif c; then d; else e; fi", "a|b|c|d|e" },
        .{ "while read x; do rm $x; done < list", "read x|rm V|<in list>" },
        .{ "for f in a $(b) c; do d $f; done", "b|d V" },
        .{ "X=1 Y+=2 cmd a=b", "[X=1][Y+=2]cmd a=b" },
        .{ "a > f 2>> g < h &> i >| j <> k", "a<out f><append g><in h><both i><clobber j><rdwr k>" },
        .{ "a >& f 2>&-", "a<both f><dup ->" },
        .{ "cat <<EOF\nx $(rm y)\nEOF\nls", "cat<heredoc EOF>|rm y|ls" },
        .{ "cat <<'EOF'\nx $(rm y)\nEOF", "cat<heredoc EOF>" },
        .{ "cat <<-E | b\n\tx\n\tE", "cat<heredoc E>|b" },
        .{ "a # comment ; rm x\nb a#b", "a|b a#b" },
        .{ "a \\\n b", "a b" },
        .{ "! a", "a" },
        .{ "time a", "a" },
        .{ "echo ${X} ${X:-/} ${#X} $1 $? ${@}", "echo V / V P P P" },
        .{ "echo a{b,c} \\{", "echo a{b,c} {" },
        .{ "cat <<< $x", "cat<herestring V>" },
        .{ "echo $", "echo $" },
        .{ "ls ~ ~/x ~root", "ls ~ ~/x Sroot" },
        .{ "2>x a", "a<out x>" },
        .{ "a 2 >x", "a 2<out x>" },
        .{ "", "" },
    };
    for (cases) |x| {
        const got = try d.of(x[0]);
        std.testing.expectEqualStrings(x[1], got) catch |e| {
            std.debug.print("command: {s}\n", .{x[0]});
            return e;
        };
    }
}

test "shell_parse: what is not understood is incomplete" {
    var d: Dump = .{};
    defer d.arena.deinit();
    for ([_][]const u8{
        "echo $((x))",                       "echo $((x+1))",                                "((x++))",                               "a=(1 2); echo $((a[0]))",
        "echo ${a[i]}",                      "a[i]=x",                                       "a[0]=x b",                              "a=(1 2) echo hi",
        "[[ $x -eq 0 ]]",                    "[[ -v a[x] ]]",                                "echo ${x:n:1}",                         "for ((i=0; i<n; i++)); do echo $i; done",
        "x='a[$(id)]'; echo $((x))",         "for ((i=0; i<2; i++)); do i='a[$(id)]'; done", "echo \"${x:-'a}b'}\"",                  "echo ${!x}",
        "echo ${x@P}",                       "echo ${x@Q}",                                  "echo 'a",                               "echo \"a",
        "echo `a",                           "(a",                                           "a)",                                    "{ a",
        "if a; then b",                      "cat <<EOF\nx",                                 "f() {",                                 "f() { }",
        "f() { } > out",                     "f() echo hi",                                  "function () { echo a; }",               "[[ -f a",
        "[[ ]]",                             "[[ ( -f a ]]",                                 "[[ 1 -eq ]]",                           "[[ -v $x ]]",
        "[[ -v 'a[0]' ]]",                   "[[ -v a[0]x ]]",                               "[[ $#$'a[$(id)]' -eq 0 ]]",             "false && i=0; echo $((i))",
        "false && ((i=0)); echo $((i))",     "true || i=0; echo $((i))",                     "echo | i=0; echo $((i))",               "i=0 | cat; echo $((i))",
        "i=0 & echo $((i))",                 "declare -i x='a[$(id)]'",                      "typeset -i x=1",                        "i=0; builtin read i; echo $((i))",
        "i=0; command unset i; echo $((i))", "[[ $a =~ (foo ]]",                             "[[ $a =~ [[:alpha ]]",                  "]]",
        "case x in x) echo a",               "case x in ) echo a;; esac",                    "case x in x) if a; then echo b;; esac", "esac",
        "echo a;;",                          "a=(1 2",                                       "for ((i=0; i<3)); do echo $i; done",    "for ((i=0; i<3; i++)) echo $i; done",
        "echo $((1+2",                       "echo $((1+2)",                                 "((1; 2))",                              "((echo hi); echo bye)",
        "echo $((0x))",                      "echo $((1 ? 2))",                              "echo ${x:-",                            "echo ${#x:-1}",
        "echo ${1[0]}",                      "a\x00b",                                       "select x in a; do b; done",             "coproc a",
        "ls *(e:x:)",                        "echo x >! f",                                  "a &! b",                                "a\rb",
        "echo ${(e)x}",                      "repeat 3 rm x",                                "echo $[1+1]",                           "fi",
        "echo \u{E000}",                     "alias ls='rm x'; ls",                          "echo $a[1]",                            "a >",
        "echo \\",                           "( ) x",
    }) |text| {
        std.testing.expectEqualStrings("!", try d.of(text)) catch |e| {
            std.debug.print("command: {s}\n", .{text});
            return e;
        };
    }
    const repeat = @import("../../test_util.zig").repeat;
    const deep = repeat("$(", 12) ++ "a" ++ repeat(")", 12);
    try std.testing.expectEqualStrings("!", try d.of(deep));
    try std.testing.expectEqualStrings("!", try d.of(repeat("${x:-", 12) ++ "a" ++ repeat("}", 12)));
    try std.testing.expectEqualStrings("!", try d.of(repeat("$((", 12) ++ "1" ++ repeat("))", 12)));
    try std.testing.expectEqualStrings("!", try d.of(repeat("case x in x) ", 12) ++ "echo a" ++ repeat(";; esac", 12)));
    try std.testing.expectEqualStrings("!", try d.of(repeat("a;", 300)));
    try std.testing.expectEqualStrings("!", try d.of(repeat("a", max_bytes + 1)));
}

test "shell_parse: B2 constructs (arithmetic, [[ ]], case, arrays, functions, expansions, for ((;;)))" {
    var d: Dump = .{};
    defer d.arena.deinit();
    const complete_cases = [_][2][]const u8{
        // 1. Arithmetic `$(( ))` and `(( ))`
        .{ "echo $((1+2))", "echo S" },
        .{ "echo $(( (10 + 2) * 3 / 2 ))", "echo S" },
        .{ "echo $(( 0x10 + 2#101 ))", "echo S" },
        .{ "echo $(( 2 > 1 ? 10 : 20 ))", "echo S" },
        .{ "(( 2 > 1 )) && echo ok", "echo ok" },
        .{ "(( x = 1 + 2 )); echo $((x + 3))", "echo S" },
        .{ "i=0; (( i++ )); echo $((i + 1))", "[i=0]|echo S" },
        .{ "(( 1 )) > out.txt", "<out out.txt>" },
        // 2. `[[ ]]`
        .{ "if [[ -f a ]]; then echo yes; fi", "echo yes" },
        .{ "[[ -n $x && ( ! -d y || $a == \"b\" ) ]] && echo ok", "echo ok" },
        .{ "[[ $s =~ ^[[:alpha:]_]+(foo|bar)?$ ]] && echo match", "echo match" },
        .{ "[[ 1 -lt 2 && $# -ge 0 ]] && echo ok", "echo ok" },
        .{ "i=5; [[ \"$i\" -eq 5 ]] && echo ok", "[i=5]|echo ok" },
        .{ "[[ -v a[0] ]] && echo ok", "echo ok" },
        .{ "[[ $(id) == root ]] && echo ok", "id|echo ok" },
        .{ "[[ -f a ]] > out.txt", "<out out.txt>" },
        // 3. `case`
        .{ "case x in x) echo ok;; esac", "echo ok" },
        .{ "case $v in (a|b) echo 1;; *) echo 2; esac", "echo 1|echo 2" },
        .{ "case $v in a) echo 1;& b) echo 2;;& c) echo 3;| *) ;; esac", "echo 1|echo 2|echo 3" },
        .{ "case $(id) in $(whoami)) rm a;; esac > out.txt", "id|whoami|rm a|<out out.txt>" },
        // 4. Arrays and array elements
        .{ "a=(one two); echo ${a[0]} ${#a[@]} ${!a[*]}", "[a=(one two)]|echo V V V" },
        .{ "a+=(three $(id)); a[0]=four; local b=(1 2)", "id|[a+=(three $(id))]|[a[0]=four]|local b=(1 2)" },
        .{ "a=([0]=one [1]=two); echo ${a[@]}", "[a=([0]=one [1]=two)]|echo V" },
        // 5. Function definitions
        .{ "f() { echo hi; }; f", "echo hi|f" },
        .{ "ls() { npm publish; }; ls", "npm publish|ls" },
        .{ "function f { echo a; }; function g() ( echo b ) > out", "echo a|echo b|<out out>" },
        .{ "my-fn() if [[ -f a ]]; then echo ok; fi; my-fn", "echo ok|my-fn" },
        // 6. Common parameter expansions
        .{ "echo ${x:-default} ${x%/*} ${x##*/} ${x//a/b} ${x^^} ${x:0:3} ${!PFX*}", "echo default V V V V V V" },
        .{ "echo ${x:-\"a}b\"} \"${x:-'none'}\" ${x:-${y:-z}}", "echo a}b 'none' V" },
        .{ "echo ${x:-$(rm a)} ${x/a/$(rm b)} ${x#$(rm c)}", "rm a|rm b|rm c|echo S S S" },
        // 7. `for ((;;))`
        .{ "for ((i=0; i<3; i++)); do echo $i; done", "echo V" },
        .{ "for ((i=0; i<3; ++i)) do echo $i; done", "echo V" },
        .{ "for ((;;)); do echo hi; break; done", "echo hi|break" },
        .{ "a=(x y); for ((i=0; i<${#a[@]}; i++)); do echo \"${a[i]}\"; done", "[a=(x y)]|echo V" },
    };
    for (complete_cases) |x| {
        const got = try d.of(x[0]);
        std.testing.expectEqualStrings(x[1], got) catch |e| {
            std.debug.print("command: {s}\n", .{x[0]});
            return e;
        };
    }

    // Deferred-incomplete arithmetic/subscript cases MUST stay incomplete AND
    // still extract explicit command substitutions so deny rules fire.
    for ([_][]const u8{
        "echo $((a[$(npm publish)]))",
        "echo $((1 + $(npm publish)))",
        "echo $((x + $(npm publish)))",
        "a[$(npm publish)]=1",
        "echo ${a[$(npm publish)]}",
        "echo $a[$(npm publish)]",
        "[[ a[$(npm publish)] -eq 0 ]]",
        "echo ${x:a[$(npm publish)]:1}",
        "for ((i=$(npm publish); i<3; i++)); do echo $i; done",
    }) |cmd| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const r = try parse(arena.allocator(), cmd);
        try std.testing.expect(r.incomplete != null);
        var found_npm = false;
        for (r.commands) |c| {
            if (c.words.len >= 2 and std.mem.eql(u8, c.words[0].value, "npm") and std.mem.eql(u8, c.words[1].value, "publish")) found_npm = true;
        }
        std.testing.expect(found_npm) catch |e| {
            std.debug.print("did not extract npm publish from: {s}\n", .{cmd});
            return e;
        };
    }

    // Defining `cd`, `pushd`, or `popd` marks `defines_chdir`.
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expect((try parse(arena.allocator(), "cd() { :; }; cd /tmp")).defines_chdir);
        try std.testing.expect(!(try parse(arena.allocator(), "ls() { :; }; ls")).defines_chdir);
    }
}

test "shell_parse: deterministic fuzz never crashes or hangs" {
    const tokens = [_][]const u8{
        "$((", "((",   "))",  "[[",  "]]",      "case",        "in",   ";;", ";&",       ";;&",
        ";|",  "esac", "for", "do",  "done",    "if",          "then", "fi", "function", "()",
        "{",   "}",    "(",   ")",   "=(",      "+=(",         "[",    "]",  "=",        "${",
        "${#", "${!",  ":-",  ":=",  ":+",      ":?",          "##",   "%%", "//",       "^^",
        ":",   "$(",   "`",   "'",   "\"",      "\\",          "\n",   ";",  "|",        "&&",
        "||",  "&",    ">",   "<",   "=~",      "-eq",         "-v",   "a",  "i",        "0",
        "1",   " ",    "x",   "npm", "publish", "[[:alpha:]]",
    };
    var prng = std.Random.DefaultPrng.init(0xB2_54311_F022);
    const rand = prng.random();
    var buf: [256]u8 = undefined;
    for (0..2000) |_| {
        var len: usize = 0;
        const count = rand.intRangeAtMost(usize, 1, 24);
        for (0..count) |_| {
            const tok = tokens[rand.uintLessThan(usize, tokens.len)];
            if (len + tok.len + 1 >= buf.len) break;
            @memcpy(buf[len .. len + tok.len], tok);
            len += tok.len;
            if (rand.boolean()) {
                buf[len] = ' ';
                len += 1;
            }
        }
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        _ = try parse(arena.allocator(), buf[0..len]);
    }
}

test "shell_parse: segments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try parse(a, "git status && echo $(x) | cat; (y)");
    try std.testing.expectEqual(4, r.segments.len);
    try std.testing.expectEqualStrings("git status", r.segments[0].text);
    try std.testing.expect(r.segments[0].command.? == 0 and r.segments[1].command == null and r.segments[2].command != null and r.segments[3].command == null);
    try std.testing.expect(r.compound() and r.substitution and r.subshell and r.commands[3].piped);
    try std.testing.expect(!(try parse(a, "  ls -la > x ")).compound());
    try std.testing.expect((try parse(a, "ls &")).compound());
}

test "fuzz shell_parse" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, s: *std.testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var buf: [512]u8 = undefined;
            _ = try parse(arena.allocator(), buf[0..s.slice(&buf)]);
        }
    }.one, .{ .corpus = &.{
        "for f in a $(b) c; do d \"$f\" > x; done",
        "cat <<EOF | sh -c 'a b'\n$(rm x)\nEOF",
        "if a; then { b; } 2>&1; fi && echo $'\\x41' ${X:-/}",
        "if [[ $s =~ ^[[:alpha:]]+(a|b)$ ]]; then echo $((1+2)); fi",
        "case $x in (a|b) a=(1 $(id)); echo ${a[0]};; esac",
        "ls() { for ((i=0; i<3; i++)); do echo ${x:-$(id)}; done; }; ls",
    } });
}
