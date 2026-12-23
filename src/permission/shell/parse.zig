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
    text: []const u8,
    /// Index of its only command, or null for anything more complicated.
    command: ?usize,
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
    };
}

const Error = error{ OutOfMemory, Unsupported };

/// Everything found so far, shared by nested scripts.
pub const Output = struct {
    a: Allocator,
    why: ?[]const u8 = null,
    commands: std.ArrayList(Simple) = .empty,
    segments: std.ArrayList(Segment) = .empty,
    substitution: bool = false,
    subshell: bool = false,
    background: bool = false,
    control_flow: bool = false,

    /// Parses `text` as one script and adds its commands.
    pub fn script(o: *Output, text: []const u8, depth: u8) Error!void {
        if (text.len > max_bytes) return o.fail("the command is too long");
        if (depth > max_depth) return o.fail("commands are nested too deeply");
        // zsh and bash treat these differently, or not as text.
        if (std.mem.findAny(u8, text, "\x00\r") != null) return o.fail("the command contains control characters");
        if (hasMarker(text)) return o.fail("the command contains reserved characters");
        var p: Parser = .{ .o = o, .s = text, .depth = depth };
        try p.list(null);
        if (p.heredocs.items.len > 0) return o.fail("a here-document is not finished");
    }

    pub fn fail(o: *Output, why: []const u8) Error {
        if (o.why == null) o.why = why;
        return error.Unsupported;
    }
};

pub fn hasMarker(s: []const u8) bool {
    return std.mem.find(u8, s, variable) != null or std.mem.find(u8, s, positional) != null or std.mem.find(u8, s, substitution) != null;
}

const unsupported_words = [_][]const u8{ "case", "select", "coproc", "function", "[[", "repeat", "foreach", "end", "always", "esac", "alias" };

const Parser = struct {
    o: *Output,
    s: []const u8,
    i: usize = 0,
    depth: u8,
    /// Here-documents whose bodies start after the next newline.
    heredocs: std.ArrayList(Heredoc) = .empty,
    /// Open `if`, `while`, `{` and similar, by the word that closes them.
    open: std.ArrayList([]const u8) = .empty,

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

    /// Commands until `close`, or until the end of the text.
    fn list(p: *Parser, close: ?u8) Error!void {
        const outer = p.open;
        p.open = .empty;
        const top = close == null and p.depth == 0;
        var piped = false;
        while (true) {
            p.blanks();
            if (p.i >= p.s.len) {
                if (close != null) return p.fail("parentheses do not match");
                break;
            }
            const ch = p.s[p.i];
            if (ch == '\n') {
                try p.newline();
                continue;
            }
            if (ch == ')') {
                if (close == null) return p.fail("parentheses do not match");
                break;
            }
            if (ch == ';') {
                if (p.peek(1) == ';') return p.fail("case statements are not supported");
                p.i += 1;
                piped = false;
                continue;
            }
            if (ch == '&' and p.peek(1) != '>') {
                if (p.peek(1) == '&') p.i += 2 else {
                    p.o.background = true;
                    p.i += 1;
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
                continue;
            }
            const first = p.o.commands.items.len;
            const flags = .{ p.o.substitution, p.o.subshell, p.o.control_flow };
            p.o.substitution = false;
            p.o.subshell = false;
            p.o.control_flow = false;
            const start = p.i;
            try p.command(piped);
            piped = false;
            const plain = !p.o.substitution and !p.o.subshell and !p.o.control_flow and p.open.items.len == 0;
            p.o.substitution = p.o.substitution or flags[0];
            p.o.subshell = p.o.subshell or flags[1];
            p.o.control_flow = p.o.control_flow or flags[2];
            if (top) try p.o.segments.append(p.o.a, .{
                .text = std.mem.trim(u8, p.s[start..p.i], " \t\n"),
                .command = if (plain and p.o.commands.items.len == first + 1) first else null,
            });
        }
        if (p.open.items.len > 0) return p.fail("a control structure is not finished");
        p.open = outer;
    }

    fn keyword(p: *Parser) []const u8 {
        var end = p.i;
        while (end < p.s.len and std.mem.findScalar(u8, " \t\n;&|()<>", p.s[end]) == null) end += 1;
        return p.s[p.i..end];
    }

    /// One command, or one piece of a control structure.
    fn command(p: *Parser, piped: bool) Error!void {
        const o = p.o;
        if (p.s[p.i] == '(') {
            if (p.peek(1) == '(') return p.fail("arithmetic is not supported");
            o.subshell = true;
            p.i += 1;
            try p.nested();
            return p.trailer();
        }
        const word_text = p.keyword();
        for (unsupported_words) |w| if (std.mem.eql(u8, w, word_text)) return p.fail("this shell construct is not supported");
        const Key = enum { @"if", @"while", until, @"for", then, elif, @"else", do, fi, done, @"{", @"}", @"!", time };
        if (std.meta.stringToEnum(Key, word_text)) |key| {
            if (key != .@"!" and key != .time) o.control_flow = true;
            p.i += word_text.len;
            switch (key) {
                .@"if" => try p.open.append(o.a, "fi"),
                .@"while", .until => try p.open.append(o.a, "done"),
                .@"{" => try p.open.append(o.a, "}"),
                .@"for" => {
                    try p.open.append(o.a, "done");
                    try p.forHead();
                },
                .then, .elif, .@"else", .do => {
                    const inside = if (p.open.items.len > 0) p.open.items[p.open.items.len - 1] else "";
                    if (!std.mem.eql(u8, inside, if (key == .do) "done" else "fi")) return p.fail("a control structure is malformed");
                },
                .fi, .done, .@"}" => {
                    const want = p.open.pop() orelse return p.fail("a control structure is malformed");
                    if (!std.mem.eql(u8, want, word_text)) return p.fail("a control structure is malformed");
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
            if (p.i < p.s.len and std.mem.findScalar(u8, "\n;&|)", p.s[p.i]) == null) return p.command(piped);
            return;
        }
        try p.simple(piped);
    }

    /// `name in word...` or `name`.
    fn forHead(p: *Parser) Error!void {
        p.blanks();
        const name = p.keyword();
        if (!isName(name)) return p.fail("this kind of loop is not supported");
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

    /// The commands of `( ... )`; the opening character is already consumed.
    fn nested(p: *Parser) Error!void {
        if (p.depth >= max_depth) return p.fail("commands are nested too deeply");
        p.depth += 1;
        try p.list(')');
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

    fn simple(p: *Parser, piped: bool) Error!void {
        const a = p.o.a;
        var assigns: std.ArrayList(Word) = .empty;
        var words: std.ArrayList(Word) = .empty;
        var redirects: std.ArrayList(*Redirect) = .empty;
        const start = p.i;
        while (true) {
            p.blanks();
            if (try p.redirect()) |r| {
                try redirects.append(a, r);
                continue;
            }
            if (p.i >= p.s.len or std.mem.findScalar(u8, "\n;&|)", p.s[p.i]) != null) break;
            if (p.s[p.i] == '(') return p.fail("function definitions are not supported");
            const w = try p.word() orelse break;
            if (words.items.len == 0) {
                if (assignment(w.raw)) {
                    try assigns.append(a, w);
                    continue;
                }
                if (std.mem.findScalar(u8, w.raw, '[') != null and std.mem.findScalar(u8, w.raw, '=') != null) return p.fail("array assignments are not supported");
            }
            try words.append(a, w);
        }
        if (words.items.len == 0 and assigns.items.len == 0 and redirects.items.len == 0) return p.fail("the command could not be parsed");
        try p.add(assigns.items, words.items, redirects.items, start, piped);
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
        glob: bool = false,
        quoted: bool = false,

        fn dynamic(b: *Builder, marker: []const u8) Error!void {
            b.static = false;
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
                    try b.value.append(b.a, p.s[p.i + 1]);
                    p.i += 2;
                },
                '\'' => {
                    const end = std.mem.findScalarPos(u8, p.s, p.i + 1, '\'') orelse return p.fail("quotes do not match");
                    try b.value.appendSlice(b.a, p.s[p.i + 1 .. end]);
                    b.quoted = true;
                    p.i = end + 1;
                },
                '"' => try p.doubleQuoted(&b),
                '$', '`' => try p.expansion(&b, false),
                '*', '?', '[' => {
                    // A bracket that is never closed, as in `[ -f x ]`, is
                    // an ordinary character.
                    b.glob = b.glob or ch != '[' or closes(p.s[p.i + 1 ..]);
                    try b.value.append(b.a, ch);
                    p.i += 1;
                },
                '{', '}', ',' => {
                    if (ch == '{') braces += 1;
                    if (braces > 0 and ch == ',') brace = true;
                    try b.value.append(b.a, ch);
                    p.i += 1;
                },
                '~' => {
                    // `~user`, `~+` and `~-` depend on the machine.
                    const next = p.peek(1);
                    if (p.i == start and next != 0 and std.mem.findScalar(u8, "/ \t\n;&|)<>", next) == null) {
                        try b.dynamic(substitution);
                    } else try b.value.append(b.a, ch);
                    p.i += 1;
                },
                '=' => {
                    // zsh: `=ls` is the path of ls.
                    if (p.i == start and p.i + 1 < p.s.len and (std.ascii.isAlphabetic(p.peek(1)))) b.static = false;
                    try b.value.append(b.a, ch);
                    p.i += 1;
                },
                else => {
                    try b.value.append(b.a, ch);
                    p.i += 1;
                },
            }
        }
        if (p.i == start) return null;
        return .{
            .raw = p.s[start..p.i],
            .value = b.value.items,
            .static = b.static,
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
                    try b.value.append(b.a, '\\');
                    p.i += 1;
                } else {
                    try b.value.append(b.a, next);
                    p.i += 2;
                }
            },
            '$', '`' => try p.expansion(b, true),
            else => |ch| {
                try b.value.append(b.a, ch);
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
                if (p.peek(2) == '(') return p.fail("arithmetic is not supported");
                p.i += 2;
                p.o.substitution = true;
                try p.nested();
                try b.dynamic(substitution);
            },
            '{' => try p.parameter(b),
            '[' => return p.fail("arithmetic is not supported"),
            '\'' => if (in_quotes) {
                try b.value.append(b.a, '$');
                p.i += 1;
            } else try p.ansiQuoted(b),
            '"' => {
                p.i += 1;
                if (in_quotes) try b.value.append(b.a, '$') else try p.doubleQuoted(b);
            },
            '0'...'9', '@', '*', '#', '?', '$', '!', '-' => {
                p.i += 2;
                try b.dynamic(positional);
            },
            else => {
                p.i += 1;
                const start = p.i;
                while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_')) p.i += 1;
                if (p.i == start) return b.value.append(b.a, '$');
                // zsh reads `$x[1]` as a subscript.
                if (!in_quotes and p.peek(0) == '[') return p.fail("array elements are not supported");
                try b.dynamic(variable);
            },
        }
    }

    /// `${name}` and the forms with a literal default.
    fn parameter(p: *Parser, b: *Builder) Error!void {
        const start = p.i + 2;
        const end = std.mem.findScalarPos(u8, p.s, start, '}') orelse return p.fail("braces do not match");
        const text = p.s[start..end];
        // A nested expansion or a quoted brace would end somewhere else.
        if (std.mem.findAny(u8, text, "$`\"'\\{(") != null) return p.fail("this parameter expansion is not supported");
        p.i = end + 1;
        const from: usize = @intFromBool(text.len > 1 and text[0] == '#');
        var n = from;
        while (n < text.len and (std.ascii.isAlphanumeric(text[n]) or text[n] == '_')) n += 1;
        const name = text[from..n];
        const rest = text[n..];
        if (name.len == 0) {
            if (rest.len == 1 and std.mem.findScalar(u8, "@*#?$!-", rest[0]) != null) return b.dynamic(positional);
            return p.fail("this parameter expansion is not supported");
        }
        if (rest.len > 0 and rest[0] == '[') return p.fail("array elements are not supported");
        const marker = if (std.ascii.isDigit(name[0])) positional else variable;
        for ([_][]const u8{ ":-", "-" }) |op| if (std.mem.startsWith(u8, rest, op) and rest.len > op.len) {
            b.static = false;
            return b.value.appendSlice(b.a, rest[op.len..]);
        };
        try b.dynamic(marker);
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
                try b.value.append(b.a, ch);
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
                try b.value.append(b.a, x);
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
                try b.value.appendSlice(b.a, buf[0..n]);
            } else try b.value.append(b.a, @truncate(cp));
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

fn isName(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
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
        "case x in x) rm a;; esac", "[[ -f x ]]",                "((x=1))",       "echo $((1+1))", "a=(1 2)",     "a[0]=x b",
        "echo ${a[0]}",             "echo ${x:-$(b)}",           "echo 'a",       "echo \"a",      "echo `a",     "(a",
        "a)",                       "{ a",                       "if a; then b",  "cat <<EOF\nx",  "f() { a; }",  "function f { a; }",
        "a\x00b",                   "select x in a; do b; done", "coproc a",      "ls *(e:x:)",    "echo x >! f", "a &! b",
        "a\rb",                     "echo ${(e)x}",              "repeat 3 rm x", "echo $[1+1]",   "fi",          "echo \u{E000}",
        "alias ls='rm x'; ls",      "echo $a[1]",                "a >",           "echo \\",       "( ) x",
    }) |text| {
        std.testing.expectEqualStrings("!", try d.of(text)) catch |e| {
            std.debug.print("command: {s}\n", .{text});
            return e;
        };
    }
    const repeat = @import("../../test_util.zig").repeat;
    const deep = repeat("$(", 12) ++ "a" ++ repeat(")", 12);
    try std.testing.expectEqualStrings("!", try d.of(deep));
    try std.testing.expectEqualStrings("!", try d.of(repeat("a;", 300)));
    try std.testing.expectEqualStrings("!", try d.of(repeat("a", max_bytes + 1)));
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
    } });
}
