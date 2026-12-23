//! Small content-type classifier, charset decoder, and HTML-to-Markdown
//! converter for WebFetch. Single-pass, linear-time, no external dependencies.

const std = @import("std");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

pub const MediaKind = enum { html, text, binary };

pub const ContentType = struct {
    mime: []const u8,
    charset: ?[]const u8,
    kind: MediaKind,
};

/// Parses a `Content-Type` header and classifies the response body.
pub fn parseContentType(raw: []const u8, body: []const u8) ContentType {
    var parts = std.mem.splitScalar(u8, raw, ';');
    const mime = util.trimSpace(parts.next() orelse "");
    var charset: ?[]const u8 = null;
    while (parts.next()) |param| {
        const trimmed = util.trimSpace(param);
        const eq = std.mem.findScalar(u8, trimmed, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(util.trimSpace(trimmed[0..eq]), "charset")) continue;
        var val = util.trimSpace(trimmed[eq + 1 ..]);
        if (val.len >= 2 and ((val[0] == '"' and val[val.len - 1] == '"') or (val[0] == '\'' and val[val.len - 1] == '\''))) {
            val = val[1 .. val.len - 1];
        }
        if (val.len > 0) charset = val;
    }

    const kind: MediaKind = if (mime.len == 0)
        sniffEmptyMime(body)
    else if (isHtmlMime(mime))
        .html
    else if (isTextMime(mime))
        .text
    else
        .binary;

    return .{ .mime = mime, .charset = charset, .kind = kind };
}

fn isHtmlMime(mime: []const u8) bool {
    return std.ascii.eqlIgnoreCase(mime, "text/html") or std.ascii.eqlIgnoreCase(mime, "application/xhtml+xml");
}

fn isTextMime(mime: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(mime, "text/")) return true;
    const text_apps = [_][]const u8{
        "application/json",
        "application/xml",
        "application/javascript",
        "application/ecmascript",
        "application/x-javascript",
        "application/x-www-form-urlencoded",
        "application/yaml",
        "application/x-yaml",
        "application/toml",
        "application/graphql",
        "application/sql",
    };
    for (text_apps) |t| if (std.ascii.eqlIgnoreCase(mime, t)) return true;
    if (std.ascii.startsWithIgnoreCase(mime, "application/") and
        (std.ascii.endsWithIgnoreCase(mime, "+json") or std.ascii.endsWithIgnoreCase(mime, "+xml")))
    {
        return true;
    }
    return false;
}

fn sniffEmptyMime(body: []const u8) MediaKind {
    if (body.len == 0) return .text;
    const utf16_bom = body.len >= 2 and ((body[0] == 0xff and body[1] == 0xfe) or (body[0] == 0xfe and body[1] == 0xff));
    if (!utf16_bom) {
        const sample = body[0..@min(body.len, 4096)];
        if (std.mem.findScalar(u8, sample, 0) != null) return .binary;
    }
    var s = body;
    if (std.mem.startsWith(u8, s, "\xef\xbb\xbf")) s = s[3..];
    s = std.mem.trimStart(u8, s, " \t\r\n");
    if (std.ascii.startsWithIgnoreCase(s, "<!doctype html") or
        std.ascii.startsWithIgnoreCase(s, "<html") or
        std.ascii.startsWithIgnoreCase(s, "<head") or
        std.ascii.startsWithIgnoreCase(s, "<body"))
    {
        return .html;
    }
    return .text;
}

// ---- charset decoding -------------------------------------------------------

pub const Decoded = struct {
    text: []const u8,
    unsupported_charset: ?[]const u8 = null,
};

const Charset = enum { utf8, utf16_le, utf16_be, windows_1252, unsupported };

/// Decodes raw bytes to valid UTF-8 using BOM, `Content-Type` charset, HTML
/// `<meta charset>` sniffing, and UTF-8 fallback.
pub fn decodeToUtf8(a: Allocator, raw: []const u8, header_charset: ?[]const u8, is_html: bool) Allocator.Error!Decoded {
    if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) {
        return .{ .text = try sanitizeUtf8(a, raw[3..]) };
    }
    if (raw.len >= 2 and raw[0] == 0xff and raw[1] == 0xfe) {
        return .{ .text = try decodeUtf16(a, raw[2..], .little) };
    }
    if (raw.len >= 2 and raw[0] == 0xfe and raw[1] == 0xff) {
        return .{ .text = try decodeUtf16(a, raw[2..], .big) };
    }

    const declared = header_charset orelse if (is_html) sniffHtmlCharset(raw) else null;
    const cs = classifyCharset(declared);
    return switch (cs) {
        .utf8 => .{ .text = try sanitizeUtf8(a, raw) },
        .utf16_le => .{ .text = try decodeUtf16(a, raw, .little) },
        .utf16_be => .{ .text = try decodeUtf16(a, raw, .big) },
        .windows_1252 => .{ .text = try decodeWindows1252(a, raw) },
        .unsupported => .{ .text = try sanitizeUtf8(a, raw), .unsupported_charset = declared },
    };
}

fn classifyCharset(name_opt: ?[]const u8) Charset {
    const raw = util.trimSpace(name_opt orelse return .utf8);
    if (raw.len == 0) return .utf8;
    const utf8_names = [_][]const u8{ "utf-8", "utf8", "unicode-1-1-utf-8", "us-ascii", "ascii", "ansi_x3.4-1968" };
    for (utf8_names) |n| if (std.ascii.eqlIgnoreCase(raw, n)) return .utf8;
    const win1252_names = [_][]const u8{
        "windows-1252", "cp1252", "x-cp1252", "iso-8859-1", "iso8859-1", "iso88591",
        "iso_8859-1", "latin1", "latin-1", "l1", "csisolatin1",
    };
    for (win1252_names) |n| if (std.ascii.eqlIgnoreCase(raw, n)) return .windows_1252;
    if (std.ascii.eqlIgnoreCase(raw, "utf-16le") or std.ascii.eqlIgnoreCase(raw, "utf-16")) return .utf16_le;
    if (std.ascii.eqlIgnoreCase(raw, "utf-16be")) return .utf16_be;
    return .unsupported;
}

/// Scans the head of an HTML document for `<meta charset="...">` or
/// `<meta http-equiv="content-type" content="...; charset=...">`.
fn sniffHtmlCharset(raw: []const u8) ?[]const u8 {
    const head = raw[0..@min(raw.len, 4096)];
    var i: usize = 0;
    while (i < head.len) : (i += 1) {
        if (head[i] != '<') continue;
        if (i + 5 >= head.len or !std.ascii.startsWithIgnoreCase(head[i + 1 ..], "meta")) continue;
        const after = head[i + 5];
        if (!std.ascii.isWhitespace(after) and after != '/') continue;
        const gt = std.mem.findScalarPos(u8, head, i + 5, '>') orelse break;
        const attrs = head[i + 5 .. gt];
        if (findAttr(attrs, "charset")) |cs| return util.trimSpace(cs);
        if (findAttr(attrs, "http-equiv")) |eqv| {
            if (std.ascii.eqlIgnoreCase(util.trimSpace(eqv), "content-type")) {
                if (findAttr(attrs, "content")) |content| {
                    if (parseContentType(content, "").charset) |cs| return cs;
                }
            }
        }
        i = gt;
    }
    return null;
}

fn sanitizeUtf8(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, bytes.len);
    var i: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            try out.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
            continue;
        };
        if (i + len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + len])) {
            try out.appendSlice(a, bytes[i .. i + len]);
            i += len;
        } else {
            try out.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
        }
    }
    return out.items;
}

const cp1252_table = [32]u21{
    0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
    0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
};

fn decodeWindows1252(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, bytes.len);
    for (bytes) |b| {
        if (b < 0x80) {
            try out.append(a, b);
        } else {
            const cp: u21 = if (b < 0xA0) cp1252_table[b - 0x80] else b;
            try appendCodepoint(a, &out, cp);
        }
    }
    return out.items;
}

fn decodeUtf16(a: Allocator, bytes: []const u8, endian: std.builtin.Endian) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, bytes.len / 2);
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2) {
        const u = std.mem.readInt(u16, bytes[i..][0..2], endian);
        if (u >= 0xD800 and u <= 0xDBFF and i + 3 < bytes.len) {
            const low = std.mem.readInt(u16, bytes[i + 2 ..][0..2], endian);
            if (low >= 0xDC00 and low <= 0xDFFF) {
                const cp: u21 = 0x10000 + (@as(u21, u - 0xD800) << 10) + @as(u21, low - 0xDC00);
                try appendCodepoint(a, &out, cp);
                i += 2;
                continue;
            }
        }
        const cp: u21 = if (u >= 0xD800 and u <= 0xDFFF) 0xFFFD else u;
        try appendCodepoint(a, &out, cp);
    }
    if (i < bytes.len) try out.appendSlice(a, "\xef\xbf\xbd");
    return out.items;
}

fn appendCodepoint(a: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch {
        try out.appendSlice(a, "\xef\xbf\xbd");
        return;
    };
    try out.appendSlice(a, buf[0..n]);
}

// ---- HTML to Markdown -------------------------------------------------------

const max_list_depth = 16;

const ListFrame = struct { ordered: bool, count: u32 = 0 };

const Converter = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    /// When inside `<a>`, inline text is accumulated here until `</a>`.
    link_buf: std.ArrayList(u8) = .empty,
    link_href: ?[]const u8 = null,
    link_leading_space: bool = false,
    /// Tag name currently skipping all body content (e.g. `script`, `style`).
    skip_tag: ?[]const u8 = null,
    pre_depth: u16 = 0,
    code_depth: u16 = 0,
    heading_level: u8 = 0,
    blockquote_depth: u16 = 0,
    list_stack: [max_list_depth]ListFrame = undefined,
    list_len: usize = 0,
    in_table_row: bool = false,
    cell_count: usize = 0,
    pending_space: bool = false,
    line_start: bool = true,
    newline_run: u8 = 2,

    fn target(c: *Converter) *std.ArrayList(u8) {
        return if (c.link_href != null) &c.link_buf else &c.out;
    }

    fn writeRaw(c: *Converter, s: []const u8) Allocator.Error!void {
        if (s.len == 0) return;
        const buf = c.target();
        try buf.appendSlice(c.a, s);
        const last = s[s.len - 1];
        c.line_start = last == '\n';
        c.newline_run = if (last == '\n') @min(c.newline_run + 1, 2) else 0;
    }

    fn emitQuotePrefix(c: *Converter) Allocator.Error!void {
        if (c.blockquote_depth == 0 or c.link_href != null) return;
        const depth = @min(c.blockquote_depth, 8);
        for (0..depth) |_| try c.out.appendSlice(c.a, "> ");
        c.line_start = false;
        c.newline_run = 0;
    }

    fn ensureNewlines(c: *Converter, count: u8) Allocator.Error!void {
        if (c.link_href != null) {
            if (c.link_buf.items.len > 0) c.pending_space = true;
            return;
        }
        c.pending_space = false;
        if (c.out.items.len == 0) {
            c.line_start = true;
            c.newline_run = 2;
            return;
        }
        // Trim trailing horizontal spaces before line break.
        while (c.out.items.len > 0 and (c.out.items[c.out.items.len - 1] == ' ' or c.out.items[c.out.items.len - 1] == '\t')) {
            _ = c.out.pop();
        }
        while (c.newline_run < count) {
            try c.out.append(c.a, '\n');
            c.newline_run += 1;
            c.line_start = true;
        }
    }

    fn flushLink(c: *Converter) Allocator.Error!void {
        const href = c.link_href orelse return;
        c.link_href = null;
        const leading_space = c.link_leading_space;
        c.link_leading_space = false;
        const trailing_space = c.pending_space;
        c.pending_space = false;
        const text = util.trimSpace(c.link_buf.items);
        if (text.len > 0) {
            if (c.line_start and c.blockquote_depth > 0) try c.emitQuotePrefix();
            if (leading_space and !c.line_start) {
                try c.out.append(c.a, ' ');
            }
            if (href.len > 0 and !isUnsafeHref(href)) {
                try c.out.print(c.a, "[{s}]({s})", .{ text, href });
            } else {
                try c.out.appendSlice(c.a, text);
            }
            c.line_start = false;
            c.newline_run = 0;
            if (trailing_space) c.pending_space = true;
        } else if (leading_space or trailing_space) {
            if (!c.line_start) c.pending_space = true;
        }
        c.link_buf.clearRetainingCapacity();
    }

    fn emitText(c: *Converter, raw: []const u8) Allocator.Error!void {
        if (c.pre_depth > 0) {
            try decodeEntities(c.a, c.target(), raw);
            if (raw.len > 0) {
                c.line_start = raw[raw.len - 1] == '\n';
                c.newline_run = if (c.line_start) 1 else 0;
            }
            return;
        }
        var decoded: std.ArrayList(u8) = .empty;
        try decodeEntities(c.a, &decoded, raw);
        const buf = c.target();
        for (decoded.items) |ch| {
            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == 0x0c) {
                if (c.link_href != null) {
                    if (c.link_buf.items.len > 0) c.pending_space = true;
                } else if (!c.line_start) {
                    c.pending_space = true;
                }
                continue;
            }
            if (c.link_href == null and c.line_start) {
                try c.emitQuotePrefix();
            } else if (c.pending_space) {
                try buf.append(c.a, ' ');
                c.pending_space = false;
            }
            try buf.append(c.a, ch);
            c.line_start = false;
            c.newline_run = 0;
        }
    }

    fn handleTag(c: *Converter, raw_tag: []const u8) Allocator.Error!void {
        const s = util.trimSpace(raw_tag);
        if (s.len == 0 or s[0] == '!' or s[0] == '?') return;
        const closing = s[0] == '/';
        const rest = util.trimSpace(if (closing) s[1..] else s);
        var name_end: usize = 0;
        while (name_end < rest.len and (std.ascii.isAlphanumeric(rest[name_end]) or rest[name_end] == '-' or rest[name_end] == ':')) {
            name_end += 1;
        }
        if (name_end == 0) return;
        var name_buf: [32]u8 = undefined;
        if (name_end > name_buf.len) return;
        const name = std.ascii.lowerString(name_buf[0..name_end], rest[0..name_end]);
        const attrs = rest[name_end..];

        if (c.skip_tag) |wanted| {
            if (closing and std.mem.eql(u8, name, wanted)) c.skip_tag = null;
            return;
        }
        if (!closing and isSkippedTag(name)) {
            // In HTML5 only foreign elements like <svg/> can self-close; raw-text
            // elements like <script src=https://x/> never self-close.
            if (!(std.mem.eql(u8, name, "svg") and isSelfClosing(attrs))) c.skip_tag = skippedTagStatic(name);
            return;
        }

        // Headings h1..h6
        if (name.len == 2 and name[0] == 'h' and name[1] >= '1' and name[1] <= '6') {
            const level = name[1] - '0';
            if (!closing) {
                try c.flushLink();
                try c.ensureNewlines(2);
                if (c.blockquote_depth > 0) try c.emitQuotePrefix();
                for (0..level) |_| try c.out.append(c.a, '#');
                try c.out.append(c.a, ' ');
                c.heading_level = level;
                c.line_start = false;
                c.newline_run = 0;
                c.pending_space = false;
            } else {
                try c.flushLink();
                c.heading_level = 0;
                try c.ensureNewlines(2);
            }
            return;
        }

        if (std.mem.eql(u8, name, "br")) {
            if (c.pre_depth > 0) {
                try c.writeRaw("\n");
            } else if (c.link_href != null) {
                c.pending_space = true;
            } else {
                try c.ensureNewlines(1);
            }
            return;
        }

        if (std.mem.eql(u8, name, "hr")) {
            try c.flushLink();
            try c.ensureNewlines(2);
            if (c.blockquote_depth > 0) try c.emitQuotePrefix();
            try c.writeRaw("---");
            try c.ensureNewlines(2);
            return;
        }

        if (std.mem.eql(u8, name, "pre")) {
            if (!closing) {
                try c.flushLink();
                if (c.pre_depth == 0) {
                    try c.ensureNewlines(2);
                    try c.writeRaw("```\n");
                }
                c.pre_depth += 1;
            } else if (c.pre_depth > 0) {
                c.pre_depth -= 1;
                if (c.pre_depth == 0) {
                    if (!c.line_start) try c.writeRaw("\n");
                    try c.writeRaw("```");
                    try c.ensureNewlines(2);
                }
            }
            return;
        }

        if (std.mem.eql(u8, name, "code")) {
            if (c.pre_depth > 0) return;
            if (!closing) {
                if (c.code_depth == 0) {
                    if (c.link_href == null and c.line_start) try c.emitQuotePrefix();
                    if (c.pending_space and !c.line_start) {
                        try c.target().append(c.a, ' ');
                        c.pending_space = false;
                    }
                    try c.writeRaw("`");
                }
                c.code_depth += 1;
            } else if (c.code_depth > 0) {
                c.code_depth -= 1;
                if (c.code_depth == 0) try c.writeRaw("`");
            }
            return;
        }

        if (std.mem.eql(u8, name, "blockquote")) {
            try c.flushLink();
            if (!closing) {
                try c.ensureNewlines(2);
                c.blockquote_depth += 1;
            } else if (c.blockquote_depth > 0) {
                c.blockquote_depth -= 1;
                try c.ensureNewlines(2);
            }
            return;
        }

        if (std.mem.eql(u8, name, "ul") or std.mem.eql(u8, name, "ol")) {
            try c.flushLink();
            if (!closing) {
                try c.ensureNewlines(if (c.list_len == 0) 2 else 1);
                if (c.list_len < max_list_depth) {
                    c.list_stack[c.list_len] = .{ .ordered = name[0] == 'o', .count = 0 };
                    c.list_len += 1;
                }
            } else {
                if (c.list_len > 0) c.list_len -= 1;
                try c.ensureNewlines(if (c.list_len == 0) 2 else 1);
            }
            return;
        }

        if (std.mem.eql(u8, name, "li")) {
            try c.flushLink();
            if (!closing) {
                try c.ensureNewlines(1);
                if (c.blockquote_depth > 0) try c.emitQuotePrefix();
                const indent = if (c.list_len > 0) (c.list_len - 1) * 2 else 0;
                for (0..indent) |_| try c.out.append(c.a, ' ');
                if (c.list_len > 0 and c.list_stack[c.list_len - 1].ordered) {
                    c.list_stack[c.list_len - 1].count += 1;
                    try c.out.print(c.a, "{d}. ", .{c.list_stack[c.list_len - 1].count});
                } else {
                    try c.out.appendSlice(c.a, "- ");
                }
                c.line_start = false;
                c.newline_run = 0;
                c.pending_space = false;
            } else {
                try c.ensureNewlines(1);
            }
            return;
        }

        if (std.mem.eql(u8, name, "a")) {
            if (!closing) {
                if (c.pre_depth > 0) return;
                if (c.link_href != null) try c.flushLink();
                const raw_href = findAttr(attrs, "href") orelse "";
                var href_buf: std.ArrayList(u8) = .empty;
                try decodeEntities(c.a, &href_buf, util.trimSpace(raw_href));
                c.link_leading_space = c.pending_space;
                c.pending_space = false;
                c.link_href = href_buf.items;
                c.link_buf.clearRetainingCapacity();
            } else {
                try c.flushLink();
            }
            return;
        }

        if (std.mem.eql(u8, name, "img") and !closing) {
            const raw_alt = findAttr(attrs, "alt") orelse "";
            var alt_buf: std.ArrayList(u8) = .empty;
            try decodeEntities(c.a, &alt_buf, util.trimSpace(raw_alt));
            if (alt_buf.items.len == 0) return;
            const raw_src = findAttr(attrs, "src") orelse "";
            var src_buf: std.ArrayList(u8) = .empty;
            try decodeEntities(c.a, &src_buf, util.trimSpace(raw_src));
            if (c.link_href == null and c.line_start) try c.emitQuotePrefix();
            if (c.pending_space and !c.line_start) {
                try c.target().append(c.a, ' ');
                c.pending_space = false;
            }
            if (src_buf.items.len > 0 and !isUnsafeHref(src_buf.items)) {
                try c.target().print(c.a, "![{s}]({s})", .{ alt_buf.items, src_buf.items });
            } else {
                try c.target().appendSlice(c.a, alt_buf.items);
            }
            c.line_start = false;
            c.newline_run = 0;
            return;
        }

        if (std.mem.eql(u8, name, "strong") or std.mem.eql(u8, name, "b")) {
            if (c.pre_depth > 0 or c.heading_level > 0) return;
            if (!closing) {
                if (c.link_href == null and c.line_start) try c.emitQuotePrefix();
                if (c.pending_space and !c.line_start) {
                    try c.target().append(c.a, ' ');
                    c.pending_space = false;
                }
            }
            try c.writeRaw("**");
            return;
        }

        if (std.mem.eql(u8, name, "em") or std.mem.eql(u8, name, "i")) {
            if (c.pre_depth > 0 or c.heading_level > 0) return;
            if (!closing) {
                if (c.link_href == null and c.line_start) try c.emitQuotePrefix();
                if (c.pending_space and !c.line_start) {
                    try c.target().append(c.a, ' ');
                    c.pending_space = false;
                }
            }
            try c.writeRaw("*");
            return;
        }

        if (std.mem.eql(u8, name, "tr")) {
            try c.flushLink();
            if (!closing) {
                try c.ensureNewlines(1);
                c.in_table_row = true;
                c.cell_count = 0;
            } else if (c.in_table_row) {
                if (c.cell_count > 0) try c.writeRaw(" |");
                c.in_table_row = false;
                try c.ensureNewlines(1);
            }
            return;
        }

        if (std.mem.eql(u8, name, "th") or std.mem.eql(u8, name, "td")) {
            if (!closing) {
                try c.flushLink();
                if (c.cell_count == 0) {
                    if (c.blockquote_depth > 0 and c.line_start) try c.emitQuotePrefix();
                    try c.writeRaw("| ");
                } else {
                    try c.writeRaw(" | ");
                }
                c.cell_count += 1;
                c.pending_space = false;
            }
            return;
        }

        if (isParagraphTag(name)) {
            try c.flushLink();
            try c.ensureNewlines(2);
            return;
        }

        if (isBlockTag(name)) {
            try c.flushLink();
            try c.ensureNewlines(1);
        }
    }
};

fn isSkippedTag(name: []const u8) bool {
    return skippedTagStatic(name) != null;
}

fn skippedTagStatic(name: []const u8) ?[]const u8 {
    for ([_][]const u8{ "script", "style", "noscript", "template", "svg" }) |t| {
        if (std.mem.eql(u8, name, t)) return t;
    }
    return null;
}

fn isParagraphTag(name: []const u8) bool {
    for ([_][]const u8{ "p", "title", "table", "figure", "figcaption", "form", "fieldset", "dl" }) |t| {
        if (std.mem.eql(u8, name, t)) return true;
    }
    return false;
}

fn isBlockTag(name: []const u8) bool {
    for ([_][]const u8{ "div", "section", "article", "main", "header", "footer", "nav", "aside", "address", "dt", "dd", "details", "summary", "body", "html", "thead", "tbody", "tfoot", "caption" }) |t| {
        if (std.mem.eql(u8, name, t)) return true;
    }
    return false;
}

fn isSelfClosing(attrs: []const u8) bool {
    const trimmed = util.trimSpace(attrs);
    return trimmed.len > 0 and trimmed[trimmed.len - 1] == '/';
}

fn isUnsafeHref(href: []const u8) bool {
    const s = util.trimSpace(href);
    return std.ascii.startsWithIgnoreCase(s, "javascript:") or std.ascii.startsWithIgnoreCase(s, "data:") or std.ascii.startsWithIgnoreCase(s, "vbscript:");
}

/// Converts UTF-8 HTML to readable Markdown.
pub fn toMarkdown(a: Allocator, html: []const u8) Allocator.Error![]const u8 {
    var conv: Converter = .{ .a = a };
    var i: usize = 0;
    while (i < html.len) {
        if (html[i] != '<') {
            const next_lt = std.mem.findScalarPos(u8, html, i, '<') orelse html.len;
            if (conv.skip_tag == null) try conv.emitText(html[i..next_lt]);
            i = next_lt;
            continue;
        }
        // HTML comment
        if (std.mem.startsWith(u8, html[i..], "<!--")) {
            const end = std.mem.findPos(u8, html, i + 4, "-->") orelse {
                i = html.len;
                break;
            };
            i = end + 3;
            continue;
        }
        // When skipping raw-text elements like <script>, only a matching </tag> exits.
        if (conv.skip_tag) |wanted| {
            if (i + 2 + wanted.len <= html.len and html[i + 1] == '/' and
                std.ascii.startsWithIgnoreCase(html[i + 2 ..], wanted))
            {
                const after_idx = i + 2 + wanted.len;
                if (after_idx == html.len or html[after_idx] == '>' or std.ascii.isWhitespace(html[after_idx])) {
                    const gt = std.mem.findScalarPos(u8, html, after_idx, '>') orelse html.len;
                    conv.skip_tag = null;
                    i = @min(gt + 1, html.len);
                    continue;
                }
            }
            i += 1;
            continue;
        }
        const tag_end = findTagEnd(html, i + 1) orelse {
            try conv.emitText(html[i..]);
            break;
        };
        try conv.handleTag(html[i + 1 .. tag_end]);
        i = tag_end + 1;
    }
    try conv.flushLink();
    return cleanOutput(a, conv.out.items);
}

fn findTagEnd(s: []const u8, start: usize) ?usize {
    var i = start;
    var quote: u8 = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (quote != 0) {
            if (ch == quote) quote = 0;
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == '>') {
            return i;
        }
    }
    return null;
}

/// Finds an attribute value inside a tag's attribute substring.
fn findAttr(attrs: []const u8, wanted: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and (std.ascii.isWhitespace(attrs[i]) or attrs[i] == '/')) i += 1;
        const name_start = i;
        while (i < attrs.len and !std.ascii.isWhitespace(attrs[i]) and attrs[i] != '=' and attrs[i] != '/') i += 1;
        const name = attrs[name_start..i];
        if (name.len == 0) {
            i += 1;
            continue;
        }
        while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) i += 1;
        if (i >= attrs.len or attrs[i] != '=') continue;
        i += 1;
        while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) i += 1;
        if (i >= attrs.len) break;
        var val_start = i;
        var val_end = i;
        if (attrs[i] == '"' or attrs[i] == '\'') {
            const q = attrs[i];
            i += 1;
            val_start = i;
            while (i < attrs.len and attrs[i] != q) i += 1;
            val_end = i;
            if (i < attrs.len) i += 1;
        } else {
            val_start = i;
            while (i < attrs.len and !std.ascii.isWhitespace(attrs[i]) and attrs[i] != '>') i += 1;
            val_end = i;
        }
        if (std.ascii.eqlIgnoreCase(name, wanted)) return attrs[val_start..val_end];
    }
    return null;
}

/// Decodes HTML named and numeric character references into `out`.
pub fn decodeEntities(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '&') {
            const next = std.mem.findScalarPos(u8, s, i, '&') orelse s.len;
            try out.appendSlice(a, s[i..next]);
            i = next;
            continue;
        }
        const limit = @min(s.len, i + 16);
        const semi = std.mem.findScalarPos(u8, s[0..limit], i + 1, ';');
        if (semi) |end| {
            const entity = s[i + 1 .. end];
            if (try decodeEntity(a, out, entity)) {
                i = end + 1;
                continue;
            }
        }
        try out.append(a, '&');
        i += 1;
    }
}

fn decodeEntity(a: Allocator, out: *std.ArrayList(u8), entity: []const u8) Allocator.Error!bool {
    if (entity.len == 0) return false;
    if (entity[0] == '#') {
        const cp_raw: u32 = if (entity.len > 2 and (entity[1] == 'x' or entity[1] == 'X'))
            std.fmt.parseInt(u32, entity[2..], 16) catch return false
        else
            std.fmt.parseInt(u32, entity[1..], 10) catch return false;
        if (cp_raw == 0 or cp_raw > 0x10FFFF or (cp_raw >= 0xD800 and cp_raw <= 0xDFFF)) {
            try out.appendSlice(a, "\xef\xbf\xbd");
            return true;
        }
        const cp: u21 = if (cp_raw >= 0x80 and cp_raw <= 0x9F) cp1252_table[cp_raw - 0x80] else @intCast(cp_raw);
        try appendCodepoint(a, out, cp);
        return true;
    }
    const named = [_]struct { []const u8, []const u8 }{
        .{ "amp", "&" },      .{ "lt", "<" },       .{ "gt", ">" },       .{ "quot", "\"" },
        .{ "apos", "'" },     .{ "nbsp", " " },     .{ "mdash", "\xe2\x80\x94" },
        .{ "ndash", "\xe2\x80\x93" },               .{ "hellip", "\xe2\x80\xa6" },
        .{ "copy", "\xc2\xa9" },                    .{ "reg", "\xc2\xae" },
        .{ "trade", "\xe2\x84\xa2" },               .{ "laquo", "\xc2\xab" },
        .{ "raquo", "\xc2\xbb" },                   .{ "lsquo", "\xe2\x80\x98" },
        .{ "rsquo", "\xe2\x80\x99" },               .{ "ldquo", "\xe2\x80\x9c" },
        .{ "rdquo", "\xe2\x80\x9d" },               .{ "bull", "\xe2\x80\xa2" },
        .{ "middot", "\xc2\xb7" },                  .{ "times", "\xc3\x97" },
        .{ "divide", "\xc3\xb7" },
    };
    for (named) |row| if (std.mem.eql(u8, entity, row[0])) {
        try out.appendSlice(a, row[1]);
        return true;
    };
    return false;
}

fn cleanOutput(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var blank_run: usize = 0;
    var started = false;
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, " \t\r");
        if (trimmed.len == 0) {
            if (started) blank_run += 1;
            continue;
        }
        if (started) {
            try out.append(a, '\n');
            if (blank_run > 0) try out.append(a, '\n');
        }
        blank_run = 0;
        started = true;
        try out.appendSlice(a, trimmed);
    }
    return out.items;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "html: content type classification and charset parsing" {
    const html_ct = parseContentType("text/html; charset=ISO-8859-1", "");
    try testing.expectEqual(.html, html_ct.kind);
    try testing.expectEqualStrings("ISO-8859-1", html_ct.charset.?);

    const quoted_ct = parseContentType("application/json; charset=\"utf-8\"", "{}");
    try testing.expectEqual(.text, quoted_ct.kind);
    try testing.expectEqualStrings("utf-8", quoted_ct.charset.?);

    try testing.expectEqual(.binary, parseContentType("image/png", "\x89PNG").kind);
    try testing.expectEqual(.binary, parseContentType("application/pdf", "%PDF-1.7").kind);
    try testing.expectEqual(.binary, parseContentType("application/octet-stream", "abc").kind);
    try testing.expectEqual(.binary, parseContentType("", "abc\x00def").kind);
    try testing.expectEqual(.html, parseContentType("", "  <!DOCTYPE html><html><body>hi</body></html>").kind);
    try testing.expectEqual(.text, parseContentType("", "plain text").kind);
}

test "html: charset decoding (UTF-8 BOM, UTF-16, Windows-1252, meta sniff)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // UTF-8 BOM
    try testing.expectEqualStrings("hello", (try decodeToUtf8(a, "\xef\xbb\xbfhello", null, false)).text);
    // Windows-1252 / ISO-8859-1 (0x80 = €, 0xE9 = é)
    try testing.expectEqualStrings("café €5", (try decodeToUtf8(a, "caf\xe9 \x805", "iso-8859-1", false)).text);
    // Meta charset sniffing
    const latin_html = "<meta charset=\"windows-1252\"><p>na\xefve</p>";
    try testing.expectEqualStrings("<meta charset=\"windows-1252\"><p>naïve</p>", (try decodeToUtf8(a, latin_html, null, true)).text);
    // UTF-16LE with BOM
    const utf16le = "\xff\xfeH\x00i\x00";
    try testing.expectEqualStrings("Hi", (try decodeToUtf8(a, utf16le, null, false)).text);
    // UTF-16BE with BOM
    const utf16be = "\xfe\xff\x00H\x00i";
    try testing.expectEqualStrings("Hi", (try decodeToUtf8(a, utf16be, null, false)).text);
    // Invalid UTF-8 sanitized cleanly
    const bad = try decodeToUtf8(a, "a\xffb", "utf-8", false);
    try testing.expectEqualStrings("a\xef\xbf\xbdb", bad.text);
}

test "html: example.com and rich markdown conversion" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const example =
        \\<!doctype html>
        \\<html><head><title>Example Domain</title><style>body { color: #000; }</style></head>
        \\<body><div>
        \\  <h1>Example Domain</h1>
        \\  <p>This domain is for use in illustrative examples &amp; docs.</p>
        \\  <p><a href="https://iana.org/domains/example">Learn more</a></p>
        \\</div><script>if (a < b) alert("x");</script></body></html>
    ;
    const md = try toMarkdown(a, example);
    try testing.expectEqualStrings(
        "Example Domain\n\n# Example Domain\n\nThis domain is for use in illustrative examples & docs.\n\n[Learn more](https://iana.org/domains/example)",
        md,
    );

    // Modern example.com has <title> in <head> and only <p> in <body>.
    const title_only = "<!doctype html><html lang=en><head><title>Example Domain</title><style>body{}</style></head><body><p>See <a href=\"https://example.org\">docs</a> now.</p><script src=https://example.com/>alert(1)</script></body></html>";
    try testing.expectEqualStrings("Example Domain\n\nSee [docs](https://example.org) now.", try toMarkdown(a, title_only));

    const rich =
        \\<h2>List &amp; Code &#x2713;</h2>
        \\<ul><li>One <strong>bold</strong></li><li>Two <code>x &lt; 1</code></li></ul>
        \\<ol><li>First</li><li>Second</li></ol>
        \\<blockquote><p>Quoted line</p></blockquote>
        \\<pre><code>fn main() {
        \\    return;
        \\}</code></pre>
        \\<!-- hidden comment -->
        \\<table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table>
    ;
    const rich_md = try toMarkdown(a, rich);
    try testing.expect(std.mem.find(u8, rich_md, "## List & Code \xe2\x9c\x93") != null);
    try testing.expect(std.mem.find(u8, rich_md, "- One **bold**\n- Two `x < 1`") != null);
    try testing.expect(std.mem.find(u8, rich_md, "1. First\n2. Second") != null);
    try testing.expect(std.mem.find(u8, rich_md, "> Quoted line") != null);
    try testing.expect(std.mem.find(u8, rich_md, "```\nfn main() {\n    return;\n}\n```") != null);
    try testing.expect(std.mem.find(u8, rich_md, "hidden comment") == null);
    try testing.expect(std.mem.find(u8, rich_md, "| A | B |\n| 1 | 2 |") != null);
}
