//! Parses workflow scripts: leading `export const meta = { ... }` pure literal
//! plus body syntax validation via quickjs-ng.
//!
//! Follows qodercli's `workflows/workflow-parser.ts`. QC uses acorn's AST;
//! here a dedicated JS literal parser validates `meta`, and QuickJS reports
//! syntax errors in the body with line, column, and 80-column excerpt.

const std = @import("std");
const json = @import("../base/json.zig");
const schema_validator = @import("../tools/schema.zig");
const Engine = @import("engine.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

pub const ParseOptions = struct {
    include_source_context: bool = false,
    validate_schema: ?types.ValidateSchemaDef = null,
    io: ?std.Io = null,
};

pub const ParseResult = union(enum) {
    ok: types.ParsedWorkflowScript,
    err: []const u8,
};

const first_statement_err =
    "`export const meta = { name, description, phases }` must be the FIRST statement in the script";

const plain_js_hint =
    "Workflow scripts must be plain JavaScript — common causes are TypeScript syntax (type annotations, interfaces, generics) and broken string quoting or escaping.";

const plain_js_short_hint =
    "Workflow scripts must be plain JavaScript; TypeScript syntax is not supported.";

pub fn parseWorkflowScript(
    gpa: Allocator,
    arena: Allocator,
    script: []const u8,
    options: ParseOptions,
) Allocator.Error!ParseResult {
    if (script.len > types.max_script_bytes) {
        return .{ .err = try std.fmt.allocPrint(arena, "Script exceeds {d} bytes", .{types.max_script_bytes}) };
    }

    var p: MetaParser = .{
        .arena = arena,
        .src = script,
        .pos = 0,
        .include_source_context = options.include_source_context,
    };

    // Strip optional UTF-8 BOM.
    if (std.mem.startsWith(u8, script, "\xEF\xBB\xBF")) {
        p.pos = 3;
    }

    if (p.skipTrivia()) |err_msg| return .{ .err = err_msg };

    // Match `export const meta = { ... }`.
    if (!p.consumeKeyword("export")) return .{ .err = first_statement_err };
    if (p.skipTrivia()) |err_msg| return .{ .err = err_msg };
    if (!p.consumeKeyword("const")) return .{ .err = first_statement_err };
    if (p.skipTrivia()) |err_msg| return .{ .err = err_msg };
    if (!p.consumeKeyword("meta")) return .{ .err = first_statement_err };
    if (p.skipTrivia()) |err_msg| return .{ .err = err_msg };
    if (!p.consumeChar('=')) return .{ .err = first_statement_err };
    if (p.skipTrivia()) |err_msg| return .{ .err = err_msg };
    if (p.peek() != '{') return .{ .err = first_statement_err };

    const raw_meta = switch (try p.parseObjectLiteral()) {
        .ok => |v| v,
        .err => |msg| return .{ .err = msg },
    };

    // Check statement termination after `export const meta = { ... }`.
    const after_obj = p.pos;
    if (p.skipTrivia()) |err_msg| return .{ .err = err_msg };
    const had_newline = containsLineTerminator(script[after_obj..p.pos]);
    var body_start = after_obj;
    if (p.peek()) |next| {
        if (next == ',') {
            return .{ .err = first_statement_err };
        }
        if (next == ';') {
            p.pos += 1;
            body_start = p.pos;
        } else if (isExpressionContinuation(next)) {
            return .{ .err = "non-literal node type in meta: Expression" };
        } else if (!had_newline) {
            return .{ .err = try p.syntaxErr("Unexpected token") };
        }
    }

    // Syntax-check the remaining script body with QuickJS, preserving exact
    // 1-based line and 0-based column positions from `script`.
    if (try checkBodySyntax(gpa, arena, script, body_start, options)) |syntax_err| {
        return .{ .err = syntax_err };
    }

    // Validate meta fields (and optional inputSchema validator).
    const meta = switch (try validateMeta(arena, raw_meta, options.validate_schema)) {
        .ok => |m| m,
        .err => |msg| return .{ .err = msg },
    };

    const script_body = sliceScriptBody(script, body_start);
    return .{ .ok = .{
        .meta = meta,
        .script_body = script_body,
    } };
}

fn sliceScriptBody(script: []const u8, body_start: usize) []const u8 {
    var rest = script[body_start..];
    // Match QC: script.slice(bodyStart).replace(/^[;\s]*\n/, '').trimStart()
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const ch = rest[i];
        if (ch == '\n') {
            rest = rest[i + 1 ..];
            break;
        }
        if (ch == ';' or ch == ' ' or ch == '\t' or ch == '\r' or ch == 0x0B or ch == 0x0C) {
            continue;
        }
        break;
    }
    return trimJsStart(rest);
}

fn trimJsStart(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len) {
        if (isAsciiWhitespace(s[i])) {
            i += 1;
            continue;
        }
        // UTF-8 NBSP (C2 A0), BOM (EF BB BF), LS/PS (E2 80 A8 / A9)
        if (i + 2 <= s.len and s[i] == 0xC2 and s[i + 1] == 0xA0) {
            i += 2;
            continue;
        }
        if (i + 3 <= s.len and s[i] == 0xEF and s[i + 1] == 0xBB and s[i + 2] == 0xBF) {
            i += 3;
            continue;
        }
        if (i + 3 <= s.len and s[i] == 0xE2 and s[i + 1] == 0x80 and (s[i + 2] == 0xA8 or s[i + 2] == 0xA9)) {
            i += 3;
            continue;
        }
        break;
    }
    return s[i..];
}

fn checkBodySyntax(
    gpa: Allocator,
    arena: Allocator,
    script: []const u8,
    body_start: usize,
    options: ParseOptions,
) Allocator.Error!?[]const u8 {
    const prefix = "(async () => {\n";
    const suffix = "\n})()";
    var wrapped = try arena.alloc(u8, prefix.len + script.len + suffix.len);
    @memcpy(wrapped[0..prefix.len], prefix);
    for (script[0..body_start], 0..) |b, i| {
        wrapped[prefix.len + i] = if (b == '\n') '\n' else ' ';
    }
    @memcpy(wrapped[prefix.len + body_start .. prefix.len + script.len], script[body_start..]);
    @memcpy(wrapped[prefix.len + script.len ..], suffix);

    const eng = Engine.init(gpa, .{
        .io = options.io,
        .sync_timeout_ms = 2_000,
    }) catch return "Script parse error: failed to initialize JavaScript engine";
    defer eng.deinit();

    // Compile in strict mode to match ES module strictness (forbids `with`, etc.).
    const err_detail = (try eng.checkSyntax(arena, wrapped, "workflow.js", true)) orelse return null;

    // Map QuickJS line back to original `script` (1 line added by prefix).
    const orig_line: ?usize = if (err_detail.line) |ln| (if (ln > 1) ln - 1 else 1) else null;
    return try formatScriptParseError(arena, err_detail.message, script, orig_line, err_detail.column, options.include_source_context);
}

pub fn formatScriptParseError(
    arena: Allocator,
    message: []const u8,
    script: []const u8,
    line_1based: ?usize,
    col_0based: ?usize,
    include_source_context: bool,
) Allocator.Error![]const u8 {
    if (!include_source_context) {
        return try std.fmt.allocPrint(arena, "Script parse error: {s}. {s}", .{ message, plain_js_short_hint });
    }
    const ln = line_1based orelse {
        return try std.fmt.allocPrint(arena, "Script parse error: {s}. {s}", .{ message, plain_js_hint });
    };
    const col_raw = col_0based orelse {
        return try std.fmt.allocPrint(arena, "Script parse error: {s}. {s}", .{ message, plain_js_hint });
    };
    const line_text = getLine1Based(script, ln) orelse {
        return try std.fmt.allocPrint(arena, "Script parse error: {s}. {s}", .{ message, plain_js_hint });
    };
    const col = @min(col_raw, line_text.len);
    const max_start = if (line_text.len > 80) line_text.len - 80 else 0;
    const ideal_start = if (col > 40) col - 40 else 0;
    const start = @min(ideal_start, max_start);
    const end = @min(start + 80, line_text.len);
    const excerpt = line_text[start..end];
    const caret_pad = col - start;

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "Script parse error: {s} ({d}:{d})\n\n{s}\n", .{ message, ln, col, excerpt });
    for (0..caret_pad) |_| try out.append(arena, ' ');
    try out.print(arena, "^\n\n{s}", .{plain_js_hint});
    return out.items;
}

fn getLine1Based(text: []const u8, target_line: usize) ?[]const u8 {
    if (target_line == 0) return null;
    var cur: usize = 1;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (cur == target_line) return line;
        cur += 1;
    }
    return null;
}

// ---- meta literal parser ----------------------------------------------------

const ValResult = union(enum) {
    ok: json.Value,
    err: []const u8,
};

const KeyResult = union(enum) {
    ok: []const u8,
    err: []const u8,
};

const StrResult = union(enum) {
    ok: []const u8,
    err: []const u8,
};

const MetaParser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize,
    depth: usize = 0,
    include_source_context: bool = false,

    const max_depth = 64;

    fn peek(self: *const MetaParser) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn peekAt(self: *const MetaParser, offset: usize) ?u8 {
        if (self.pos + offset >= self.src.len) return null;
        return self.src[self.pos + offset];
    }

    fn consumeChar(self: *MetaParser, ch: u8) bool {
        if (self.peek() == ch) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn consumeKeyword(self: *MetaParser, kw: []const u8) bool {
        if (self.pos + kw.len > self.src.len) return false;
        if (!std.mem.eql(u8, self.src[self.pos .. self.pos + kw.len], kw)) return false;
        if (self.pos + kw.len < self.src.len and isIdentPart(self.src[self.pos + kw.len])) return false;
        self.pos += kw.len;
        return true;
    }

    fn syntaxErr(self: *const MetaParser, msg: []const u8) Allocator.Error![]const u8 {
        var line: usize = 1;
        var line_start: usize = 0;
        const limit = @min(self.pos, self.src.len);
        for (self.src[0..limit], 0..) |b, i| {
            if (b == '\n') {
                line += 1;
                line_start = i + 1;
            }
        }
        const col = limit - line_start;
        return formatScriptParseError(self.arena, msg, self.src, line, col, self.include_source_context);
    }

    fn skipTrivia(self: *MetaParser) ?[]const u8 {
        while (self.pos < self.src.len) {
            const b = self.src[self.pos];
            if (isAsciiWhitespace(b)) {
                self.pos += 1;
                continue;
            }
            if (self.pos + 2 <= self.src.len and b == 0xC2 and self.src[self.pos + 1] == 0xA0) {
                self.pos += 2;
                continue;
            }
            if (self.pos + 3 <= self.src.len and b == 0xEF and self.src[self.pos + 1] == 0xBB and self.src[self.pos + 2] == 0xBF) {
                self.pos += 3;
                continue;
            }
            if (self.pos + 3 <= self.src.len and b == 0xE2 and self.src[self.pos + 1] == 0x80 and
                (self.src[self.pos + 2] == 0xA8 or self.src[self.pos + 2] == 0xA9))
            {
                self.pos += 3;
                continue;
            }
            if (b == '/' and self.peekAt(1) == '/') {
                self.pos += 2;
                while (self.pos < self.src.len and self.src[self.pos] != '\n' and self.src[self.pos] != '\r') {
                    self.pos += 1;
                }
                continue;
            }
            if (b == '/' and self.peekAt(1) == '*') {
                self.pos += 2;
                var closed = false;
                while (self.pos + 1 < self.src.len) {
                    if (self.src[self.pos] == '*' and self.src[self.pos + 1] == '/') {
                        self.pos += 2;
                        closed = true;
                        break;
                    }
                    self.pos += 1;
                }
                if (!closed) {
                    return self.syntaxErr("Unterminated comment") catch "Script parse error: Unterminated comment";
                }
                continue;
            }
            break;
        }
        return null;
    }

    fn parseObjectLiteral(self: *MetaParser) Allocator.Error!ValResult {
        if (self.depth >= max_depth) return .{ .err = "meta object is nested too deeply" };
        self.depth += 1;
        defer self.depth -= 1;

        if (!self.consumeChar('{')) return .{ .err = try self.syntaxErr("Expected '{'") };
        var map: json.ObjectMap = .empty;

        while (true) {
            if (self.skipTrivia()) |e| return .{ .err = e };
            const ch = self.peek() orelse return .{ .err = try self.syntaxErr("Unexpected end of input") };
            if (ch == '}') {
                self.pos += 1;
                return .{ .ok = .{ .object = map } };
            }
            if (ch == '.' and self.peekAt(1) == '.' and self.peekAt(2) == '.') {
                return .{ .err = "only plain properties allowed in meta" };
            }
            if (ch == '[') {
                return .{ .err = "computed keys not allowed in meta" };
            }
            if (ch == '*') {
                return .{ .err = "methods/accessors not allowed in meta" };
            }

            // Detect `get foo()`, `set foo(v)`, `async foo()` methods/accessors.
            if (self.isAccessorOrAsyncMethod()) {
                return .{ .err = "methods/accessors not allowed in meta" };
            }

            const key = switch (try self.parsePropertyKey()) {
                .ok => |k| k,
                .err => |e| return .{ .err = e },
            };

            if (isReservedMetaKey(key)) {
                return .{ .err = try std.fmt.allocPrint(self.arena, "reserved key name not allowed in meta: {s}", .{key}) };
            }

            if (self.skipTrivia()) |e| return .{ .err = e };
            const after_key = self.peek() orelse return .{ .err = try self.syntaxErr("Unexpected end of input") };
            if (after_key == '(') {
                return .{ .err = "methods/accessors not allowed in meta" };
            }
            if (after_key == ',' or after_key == '}') {
                // Shorthand property like `{ name }` -> Identifier value in acorn.
                return .{ .err = "non-literal node type in meta: Identifier" };
            }
            if (after_key != ':') {
                return .{ .err = try self.syntaxErr("Unexpected token") };
            }
            self.pos += 1; // consume ':'

            if (self.skipTrivia()) |e| return .{ .err = e };
            const val = switch (try self.parseLiteralValue()) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            try map.put(self.arena, key, val);

            if (self.skipTrivia()) |e| return .{ .err = e };
            const sep = self.peek() orelse return .{ .err = try self.syntaxErr("Unexpected end of input") };
            if (sep == ',') {
                self.pos += 1;
                continue;
            }
            if (sep == '}') {
                self.pos += 1;
                return .{ .ok = .{ .object = map } };
            }
            // Trailing expression operator like `name: 'a' + 'b'` or `name: foo()`
            if (isExpressionContinuation(sep)) {
                return .{ .err = "non-literal node type in meta: Expression" };
            }
            return .{ .err = try self.syntaxErr("Unexpected token") };
        }
    }

    fn isAccessorOrAsyncMethod(self: *MetaParser) bool {
        const saved = self.pos;
        defer self.pos = saved;
        if (self.consumeKeyword("get") or self.consumeKeyword("set") or self.consumeKeyword("async")) {
            if (self.skipTrivia() != null) return false;
            const next = self.peek() orelse return false;
            // If followed by `:` or `,` or `}` or `(`, then `get`/`set`/`async` is itself the property name.
            if (next == ':' or next == ',' or next == '}' or next == '(') return false;
            return true;
        }
        return false;
    }

    fn parsePropertyKey(self: *MetaParser) Allocator.Error!KeyResult {
        const ch = self.peek() orelse return .{ .err = try self.syntaxErr("Unexpected end of input") };
        if (ch == '\'' or ch == '"') {
            return switch (try self.parseStringLiteral()) {
                .ok => |s| .{ .ok = s },
                .err => |e| .{ .err = e },
            };
        }
        if (std.ascii.isDigit(ch)) {
            const num = switch (try self.parseNumberLiteral()) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            return .{ .ok = try json.stringify(self.arena, num) };
        }
        if (isIdentStart(ch)) {
            const start = self.pos;
            self.pos += 1;
            while (self.pos < self.src.len and isIdentPart(self.src[self.pos])) : (self.pos += 1) {}
            return .{ .ok = try self.arena.dupe(u8, self.src[start..self.pos]) };
        }
        return .{ .err = try self.syntaxErr("Unexpected token") };
    }

    fn parseArrayLiteral(self: *MetaParser) Allocator.Error!ValResult {
        if (self.depth >= max_depth) return .{ .err = "meta array is nested too deeply" };
        self.depth += 1;
        defer self.depth -= 1;

        if (!self.consumeChar('[')) return .{ .err = try self.syntaxErr("Expected '['") };
        var arr = json.Array.init(self.arena);

        while (true) {
            if (self.skipTrivia()) |e| return .{ .err = e };
            const ch = self.peek() orelse return .{ .err = try self.syntaxErr("Unexpected end of input") };
            if (ch == ']') {
                self.pos += 1;
                return .{ .ok = .{ .array = arr } };
            }
            if (ch == ',') {
                return .{ .err = "sparse arrays not allowed in meta" };
            }
            if (ch == '.' and self.peekAt(1) == '.' and self.peekAt(2) == '.') {
                return .{ .err = "spread not allowed in meta" };
            }

            const elem = switch (try self.parseLiteralValue()) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            try arr.append(elem);

            if (self.skipTrivia()) |e| return .{ .err = e };
            const sep = self.peek() orelse return .{ .err = try self.syntaxErr("Unexpected end of input") };
            if (sep == ',') {
                self.pos += 1;
                continue;
            }
            if (sep == ']') {
                self.pos += 1;
                return .{ .ok = .{ .array = arr } };
            }
            if (isExpressionContinuation(sep)) {
                return .{ .err = "non-literal node type in meta: Expression" };
            }
            return .{ .err = try self.syntaxErr("Unexpected token") };
        }
    }

    fn parseLiteralValue(self: *MetaParser) Allocator.Error!ValResult {
        if (self.skipTrivia()) |e| return .{ .err = e };
        const ch = self.peek() orelse return .{ .err = try self.syntaxErr("Unexpected end of input") };

        if (ch == '{') return self.parseObjectLiteral();
        if (ch == '[') return self.parseArrayLiteral();
        if (ch == '\'' or ch == '"') {
            return switch (try self.parseStringLiteral()) {
                .ok => |s| .{ .ok = .{ .string = s } },
                .err => |e| .{ .err = e },
            };
        }
        if (ch == '`') {
            return switch (try self.parseTemplateLiteral()) {
                .ok => |s| .{ .ok = .{ .string = s } },
                .err => |e| .{ .err = e },
            };
        }
        if (ch == '-') {
            self.pos += 1;
            if (self.skipTrivia()) |e| return .{ .err = e };
            const next = self.peek() orelse return .{ .err = "only negative-number unary allowed in meta" };
            if (!(std.ascii.isDigit(next) or (next == '.' and self.peekAt(1) != null and std.ascii.isDigit(self.peekAt(1).?)))) {
                return .{ .err = "only negative-number unary allowed in meta" };
            }
            const num = switch (try self.parseNumberLiteral()) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            return .{ .ok = switch (num) {
                .integer => |n| .{ .integer = -n },
                .float => |f| .{ .float = -f },
                else => num,
            } };
        }
        if (ch == '+' or ch == '!' or ch == '~') {
            return .{ .err = "only negative-number unary allowed in meta" };
        }
        if (ch == '/') {
            // RegExp literal in value position: scan safely without tripping on `/` or `}`.
            if (self.skipRegExpLiteral()) |e| return .{ .err = e };
            return .{ .err = "non-literal node type in meta: RegExp" };
        }
        if (std.ascii.isDigit(ch) or (ch == '.' and self.peekAt(1) != null and std.ascii.isDigit(self.peekAt(1).?))) {
            return self.parseNumberLiteral();
        }
        if (self.consumeKeyword("true")) return .{ .ok = .{ .bool = true } };
        if (self.consumeKeyword("false")) return .{ .ok = .{ .bool = false } };
        if (self.consumeKeyword("null")) return .{ .ok = .null };
        if (self.consumeKeyword("typeof") or self.consumeKeyword("void") or self.consumeKeyword("delete")) {
            return .{ .err = "only negative-number unary allowed in meta" };
        }
        if (isIdentStart(ch)) {
            const start = self.pos;
            self.pos += 1;
            while (self.pos < self.src.len and isIdentPart(self.src[self.pos])) : (self.pos += 1) {}
            _ = start;
            if (self.skipTrivia()) |e| return .{ .err = e };
            if (self.peek() == '(') return .{ .err = "non-literal node type in meta: CallExpression" };
            if (self.peek() == '.') return .{ .err = "non-literal node type in meta: MemberExpression" };
            return .{ .err = "non-literal node type in meta: Identifier" };
        }
        if (ch == '(') return .{ .err = "non-literal node type in meta: Expression" };
        return .{ .err = try self.syntaxErr("Unexpected token") };
    }

    fn skipRegExpLiteral(self: *MetaParser) ?[]const u8 {
        if (!self.consumeChar('/')) return null;
        var in_class = false;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            self.pos += 1;
            if (c == '\n' or c == '\r') {
                return self.syntaxErr("Unterminated regular expression") catch "Script parse error: Unterminated regular expression";
            }
            if (c == '\\') {
                if (self.pos < self.src.len) self.pos += 1;
                continue;
            }
            if (c == '[') {
                in_class = true;
            } else if (c == ']') {
                in_class = false;
            } else if (c == '/' and !in_class) {
                while (self.pos < self.src.len and std.ascii.isAlphabetic(self.src[self.pos])) : (self.pos += 1) {}
                return null;
            }
        }
        return self.syntaxErr("Unterminated regular expression") catch "Script parse error: Unterminated regular expression";
    }

    fn parseStringLiteral(self: *MetaParser) Allocator.Error!StrResult {
        const quote = self.peek() orelse return .{ .err = try self.syntaxErr("Unterminated string constant") };
        const start_pos = self.pos;
        self.pos += 1;
        var out: std.ArrayList(u8) = .empty;

        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == quote) {
                self.pos += 1;
                return .{ .ok = out.items };
            }
            if (ch == '\n' or ch == '\r') {
                self.pos = start_pos;
                return .{ .err = try self.syntaxErr("Unterminated string constant") };
            }
            if (ch == '\\') {
                self.pos += 1;
                if (try self.decodeEscape(&out)) |e| return .{ .err = e };
                continue;
            }
            try out.append(self.arena, ch);
            self.pos += 1;
        }
        self.pos = start_pos;
        return .{ .err = try self.syntaxErr("Unterminated string constant") };
    }

    fn parseTemplateLiteral(self: *MetaParser) Allocator.Error!StrResult {
        const start_pos = self.pos;
        self.pos += 1; // consume opening '`'
        var out: std.ArrayList(u8) = .empty;

        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == '`') {
                self.pos += 1;
                return .{ .ok = out.items };
            }
            if (ch == '$' and self.peekAt(1) == '{') {
                return .{ .err = "template interpolation not allowed in meta" };
            }
            if (ch == '\\') {
                self.pos += 1;
                if (try self.decodeEscape(&out)) |e| return .{ .err = e };
                continue;
            }
            if (ch == '\r') {
                self.pos += 1;
                if (self.peek() == '\n') self.pos += 1;
                try out.append(self.arena, '\n');
                continue;
            }
            try out.append(self.arena, ch);
            self.pos += 1;
        }
        self.pos = start_pos;
        return .{ .err = try self.syntaxErr("Unterminated template") };
    }

    fn decodeEscape(self: *MetaParser, out: *std.ArrayList(u8)) Allocator.Error!?[]const u8 {
        const ch = self.peek() orelse return try self.syntaxErr("Unterminated escape sequence");
        self.pos += 1;
        switch (ch) {
            'n' => try out.append(self.arena, '\n'),
            'r' => try out.append(self.arena, '\r'),
            't' => try out.append(self.arena, '\t'),
            'b' => try out.append(self.arena, 0x08),
            'f' => try out.append(self.arena, 0x0C),
            'v' => try out.append(self.arena, 0x0B),
            '0' => try out.append(self.arena, 0),
            '\'', '"', '\\', '`', '$' => try out.append(self.arena, ch),
            '\n' => {}, // line continuation
            '\r' => {
                if (self.peek() == '\n') self.pos += 1;
            },
            'x' => {
                if (self.pos + 2 > self.src.len) return try self.syntaxErr("Invalid hexadecimal escape");
                const byte = std.fmt.parseInt(u8, self.src[self.pos .. self.pos + 2], 16) catch
                    return try self.syntaxErr("Invalid hexadecimal escape");
                self.pos += 2;
                try appendUtf8Codepoint(self.arena, out, byte);
            },
            'u' => {
                if (self.peek() == '{') {
                    self.pos += 1;
                    const hex_start = self.pos;
                    while (self.pos < self.src.len and self.src[self.pos] != '}') : (self.pos += 1) {}
                    if (self.pos >= self.src.len or self.pos == hex_start) {
                        return try self.syntaxErr("Invalid unicode escape");
                    }
                    const cp = std.fmt.parseInt(u21, self.src[hex_start..self.pos], 16) catch
                        return try self.syntaxErr("Invalid unicode escape");
                    self.pos += 1; // consume '}'
                    if (cp > 0x10FFFF) return try self.syntaxErr("Invalid unicode escape");
                    try appendUtf8Codepoint(self.arena, out, cp);
                } else {
                    if (self.pos + 4 > self.src.len) return try self.syntaxErr("Invalid unicode escape");
                    const unit1 = std.fmt.parseInt(u16, self.src[self.pos .. self.pos + 4], 16) catch
                        return try self.syntaxErr("Invalid unicode escape");
                    self.pos += 4;
                    if (std.unicode.utf16IsHighSurrogate(unit1) and self.pos + 6 <= self.src.len and
                        self.src[self.pos] == '\\' and self.src[self.pos + 1] == 'u')
                    {
                        if (std.fmt.parseInt(u16, self.src[self.pos + 2 .. self.pos + 6], 16)) |unit2| {
                            if (std.unicode.utf16IsLowSurrogate(unit2)) {
                                self.pos += 6;
                                const cp = std.unicode.utf16DecodeSurrogatePair(&.{ unit1, unit2 }) catch 0xFFFD;
                                try appendUtf8Codepoint(self.arena, out, cp);
                                return null;
                            }
                        } else |_| {}
                    }
                    const cp: u21 = if (std.unicode.utf16IsHighSurrogate(unit1) or std.unicode.utf16IsLowSurrogate(unit1))
                        0xFFFD
                    else
                        unit1;
                    try appendUtf8Codepoint(self.arena, out, cp);
                }
            },
            else => try out.append(self.arena, ch),
        }
        return null;
    }

    fn parseNumberLiteral(self: *MetaParser) Allocator.Error!ValResult {
        const start = self.pos;
        if (self.peek() == '0' and self.peekAt(1) != null) {
            const p1 = self.peekAt(1).?;
            if (p1 == 'x' or p1 == 'X' or p1 == 'b' or p1 == 'B' or p1 == 'o' or p1 == 'O') {
                const base: u8 = switch (p1) {
                    'x', 'X' => 16,
                    'b', 'B' => 2,
                    else => 8,
                };
                self.pos += 2;
                var digits: std.ArrayList(u8) = .empty;
                while (self.pos < self.src.len) : (self.pos += 1) {
                    const ch = self.src[self.pos];
                    if (ch == '_') continue;
                    if (isDigitForBase(ch, base)) {
                        try digits.append(self.arena, ch);
                    } else break;
                }
                if (digits.items.len == 0) return .{ .err = try self.syntaxErr("Invalid number literal") };
                const n = std.fmt.parseInt(i64, digits.items, base) catch
                    return .{ .err = try self.syntaxErr("Invalid number literal") };
                return .{ .ok = .{ .integer = n } };
            }
        }

        var is_float = false;
        var clean: std.ArrayList(u8) = .empty;
        while (self.pos < self.src.len) : (self.pos += 1) {
            const ch = self.src[self.pos];
            if (ch == '_') continue;
            if (std.ascii.isDigit(ch)) {
                try clean.append(self.arena, ch);
            } else break;
        }
        if (self.peek() == '.') {
            is_float = true;
            try clean.append(self.arena, '.');
            self.pos += 1;
            while (self.pos < self.src.len) : (self.pos += 1) {
                const ch = self.src[self.pos];
                if (ch == '_') continue;
                if (std.ascii.isDigit(ch)) {
                    try clean.append(self.arena, ch);
                } else break;
            }
        }
        if (self.peek() == 'e' or self.peek() == 'E') {
            is_float = true;
            try clean.append(self.arena, self.src[self.pos]);
            self.pos += 1;
            if (self.peek() == '+' or self.peek() == '-') {
                try clean.append(self.arena, self.src[self.pos]);
                self.pos += 1;
            }
            var exp_digits: usize = 0;
            while (self.pos < self.src.len) : (self.pos += 1) {
                const ch = self.src[self.pos];
                if (ch == '_') continue;
                if (std.ascii.isDigit(ch)) {
                    try clean.append(self.arena, ch);
                    exp_digits += 1;
                } else break;
            }
            if (exp_digits == 0) return .{ .err = try self.syntaxErr("Invalid number literal") };
        }
        if (self.pos == start or clean.items.len == 0) {
            return .{ .err = try self.syntaxErr("Invalid number literal") };
        }
        if (!is_float) {
            if (std.fmt.parseInt(i64, clean.items, 10)) |n| {
                return .{ .ok = .{ .integer = n } };
            } else |_| {}
        }
        const f = std.fmt.parseFloat(f64, clean.items) catch
            return .{ .err = try self.syntaxErr("Invalid number literal") };
        if (@trunc(f) == f and f >= -9007199254740991.0 and f <= 9007199254740991.0) {
            return .{ .ok = .{ .integer = @intFromFloat(f) } };
        }
        return .{ .ok = .{ .float = f } };
    }
};

// ---- meta validation --------------------------------------------------------

const MetaResult = union(enum) {
    ok: types.WorkflowMeta,
    err: []const u8,
};

fn validateMeta(
    arena: Allocator,
    raw: json.Value,
    validate_schema: ?types.ValidateSchemaDef,
) Allocator.Error!MetaResult {
    if (raw != .object) return .{ .err = "meta must be an object literal" };
    const name = json.asStr(json.get(raw, "name") orelse .null) orelse "";
    if (name.len == 0) return .{ .err = "meta.name must be a non-empty string" };
    const description = json.asStr(json.get(raw, "description") orelse .null) orelse "";
    if (description.len == 0) return .{ .err = "meta.description must be a non-empty string" };

    var meta: types.WorkflowMeta = .{
        .name = name,
        .description = description,
    };

    if (json.get(raw, "title")) |t| {
        if (t == .string and t.string.len > 0) meta.title = t.string;
    }
    if (json.get(raw, "whenToUse")) |w| {
        if (w == .string) meta.when_to_use = w.string;
    }
    if (json.get(raw, "phases")) |ph| {
        if (ph == .array) {
            var phases: std.ArrayList(types.PhaseSeed) = .empty;
            for (ph.array.items) |item| {
                if (item != .object) continue;
                const title = json.asStr(json.get(item, "title") orelse .null) orelse continue;
                const detail = if (json.get(item, "detail")) |d| json.asStr(d) else null;
                const model = if (json.get(item, "model")) |m| json.asStr(m) else null;
                try phases.append(arena, .{
                    .title = title,
                    .detail = detail,
                    .model = model,
                });
            }
            if (phases.items.len > 0) meta.phases = phases.items;
        }
    }
    if (json.get(raw, "inputSchema")) |schema| {
        if (schema != .object) {
            return .{ .err = "meta.inputSchema must be an object literal" };
        }
        const schema_err = if (validate_schema) |vs|
            try vs.func(vs.ctx, arena, schema)
        else
            try schema_validator.validateSchema(arena, schema);
        if (schema_err) |err_msg| {
            return .{ .err = try std.fmt.allocPrint(arena, "meta.inputSchema is invalid: {s}", .{err_msg}) };
        }
        meta.input_schema = schema;
    }
    return .{ .ok = meta };
}

fn isReservedMetaKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "__proto__") or
        std.mem.eql(u8, key, "constructor") or
        std.mem.eql(u8, key, "prototype");
}

fn isAsciiWhitespace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == 0x0B or ch == 0x0C;
}

fn containsLineTerminator(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\n' or s[i] == '\r') return true;
        if (i + 3 <= s.len and s[i] == 0xE2 and s[i + 1] == 0x80 and (s[i + 2] == 0xA8 or s[i + 2] == 0xA9)) {
            return true;
        }
    }
    return false;
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_' or ch == '$' or ch >= 0x80;
}

fn isIdentPart(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$' or ch >= 0x80;
}

fn isExpressionContinuation(ch: u8) bool {
    return switch (ch) {
        '+', '-', '*', '/', '%', '&', '|', '^', '?', '!', '=', '<', '>', '(', '[', '.', '`' => true,
        else => false,
    };
}

fn isDigitForBase(ch: u8, base: u8) bool {
    return switch (base) {
        2 => ch == '0' or ch == '1',
        8 => ch >= '0' and ch <= '7',
        16 => std.ascii.isHex(ch),
        else => std.ascii.isDigit(ch),
    };
}

fn appendUtf8Codepoint(arena: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch {
        try out.appendSlice(arena, "\u{FFFD}");
        return;
    };
    try out.appendSlice(arena, buf[0..n]);
}
