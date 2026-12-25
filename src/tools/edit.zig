//! The Edit tool: replaces exact text. Only the spelling of quotes and of
//! Unicode escapes may differ between the request and the file. Follows QC
//! `tools/edit.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Engine = @import("../permission/Engine.zig");
const paths = @import("../permission/paths.zig");
const settings_validate = @import("../config/settings_validate.zig");
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const text_file = @import("text_file.zig");
const Allocator = std.mem.Allocator;

const edit_notebook_error =
    "File must be a Jupyter notebook (.ipynb file). Use the NotebookEdit tool to edit notebook files.";

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .format_validation_error = formatValidationError,
    .preflight = preflight,
    .permission_target = permissionTarget,
    .run = run,
};

pub fn tool(arena: Allocator, host: *Host) Allocator.Error!c.Tool {
    return .{ .ptr = host, .spec = try Host.specForBundle(arena, "Edit", "Edit lean", Host.isLeanPrompt(host.rt.env)), .vtable = &vtable };
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = false };
}

fn validate(ptr: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    const host: *Host = @ptrCast(@alignCast(ptr));
    const path = json.str(call.input, "file_path");
    if (util.trimSpace(path).len == 0) return "The 'file_path' parameter must be non-empty.";
    if (std.mem.findScalar(u8, path, 0) != null) return "file_path cannot contain null bytes.";
    if (std.mem.eql(u8, json.str(call.input, "old_string"), json.str(call.input, "new_string"))) return "No changes to make: old_string and new_string are exactly the same.";
    host.pinPathNormalized(call, "file_path");
    if (std.mem.eql(u8, std.fs.path.extension(json.str(call.input, "file_path")), ".ipynb")) {
        return edit_notebook_error;
    }
    return null;
}

fn formatValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    const a = call.arena;
    if (detail.issue != null) return model_errors.formatSchemaValidationError(a, "Edit", call.input, detail);
    if (std.mem.eql(u8, detail.message, edit_notebook_error)) {
        return try model_errors.toolUseError(a, "File is a Jupyter Notebook. Use the NotebookEdit to edit this file.");
    }
    return try model_errors.toolUseError(a, detail.message);
}

fn permissionTarget(_: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "Edit", .kind = .{ .write_path = json.str(call.input, "file_path") } };
}

const State = struct {
    host: *Host,
    call: *c.ToolCall,
    path: []const u8,
    before: ?c.FileState.State,
    access: Engine.Access,
    written: ?c.FileState.State = null,
    created: bool = false,
};

fn state(ptr: *anyopaque, call: *c.ToolCall) State {
    const host: *Host = @ptrCast(@alignCast(ptr));
    const path = json.str(call.input, "file_path");
    return .{ .host = host, .call = call, .path = path, .before = call.scope.read_state.get(path), .access = .init(host.engine, call.scope) };
}

fn preflight(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    Host.background(call, cont, state(ptr, call), checkOnly, null);
}

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const s = state(ptr, call);
    if (s.host.touched) |t| t.func(t.ctx, s.path);
    call.scope.noteWrite(s.path);
    Host.background(call, cont, s, work, remember);
}

fn remember(s: *State, _: *c.ToolResult) void {
    const known = &s.call.scope.read_state;
    if (s.written) |w| known.put(s.path, w) catch known.remove(s.path);
    if (s.host.file_changed) |cb| cb.func(cb.ctx, s.call.scope, s.path, if (s.created) "add" else "change");
}

const Plan = struct {
    old: ?text_file.Text,
    real: []const u8,
    content: []const u8,
    count: usize,
    /// The file changed since it was read, but the text was still found.
    stale: bool = false,
};
const Prepared = union(enum) { problem: c.ToolResult, ready: Plan };

fn checkOnly(s: *State, a: Allocator) Allocator.Error!?c.ToolResult {
    defer s.access.deinit();
    return switch (try prepare(s, a)) {
        .problem => |r| r,
        .ready => null,
    };
}

fn prepProblem(a: Allocator, hard: bool, comptime fmt: []const u8, args: anytype) Allocator.Error!Prepared {
    const raw = try std.fmt.allocPrint(a, fmt, args);
    const wrapped = try std.fmt.allocPrint(a, "Error calling tool (Edit): {s}", .{raw});
    return .{ .problem = try model_errors.xmlFailure(a, wrapped, raw, hard) };
}

fn xmlProblem(a: Allocator, hard: bool, model_text: []const u8, raw_text: ?[]const u8) Allocator.Error!Prepared {
    return .{ .problem = try model_errors.xmlFailure(a, model_text, raw_text, hard) };
}

fn matchFailure(s: *State, a: Allocator, stale: bool, count: usize) Allocator.Error!Prepared {
    if (stale) return xmlProblem(a, false, model_errors.stale_file_message, model_errors.stale_file_message);
    const reason = if (count == 0)
        "String to replace not found in file."
    else
        try std.fmt.allocPrint(a, "Found {d} matches of the string to replace, but replace_all is false. To replace all occurrences, set replace_all to true. To replace only one occurrence, please provide more context to uniquely identify the instance.", .{count});
    const allow_echo = !s.call.input_modified_by_hook and !s.call.input_modified_by_permission and !json.boolean(s.call.input, "modified_by_user");
    const model_text = if (allow_echo) blk: {
        const echo = try model_errors.truncateForXmlEcho(a, json.str(s.call.input, "old_string"), model_errors.max_edit_error_echo_escaped_chars);
        break :blk try std.fmt.allocPrint(a, "{s}\nString: {s}", .{ reason, echo });
    } else reason;
    const raw = if (count == 0)
        try std.fmt.allocPrint(a, "Found 0 matches for old_string in {s}.", .{s.path})
    else
        try std.fmt.allocPrint(a, "Found {d} matches for old_string in {s}.", .{ count, s.path });
    return xmlProblem(a, false, model_text, raw);
}

fn prepare(s: *State, a: Allocator) Allocator.Error!Prepared {
    const io = s.host.rt.io;
    const raw_old = json.str(s.call.input, "old_string");
    const old_had_crlf = std.mem.find(u8, raw_old, "\r\n") != null;
    const wanted = if (old_had_crlf) try std.mem.replaceOwned(u8, a, raw_old, "\r\n", "\n") else raw_old;
    const raw_new = json.str(s.call.input, "new_string");
    // Normalize CRLF in new_string too when old_string only matched via CRLF
    // normalization, avoiding mixed line endings on LF files while preserving
    // CRLF explicitly requested when old_string had no CRLF.
    const replacement = if (old_had_crlf) try std.mem.replaceOwned(u8, a, raw_new, "\r\n", "\n") else raw_new;
    const all = json.boolean(s.call.input, "replace_all");
    const facts = try paths.resolve(a, io, s.path);
    const real = facts.real orelse {
        const r = text_file.resolveReason(facts.resolve_err);
        return prepProblem(a, true, "{s}: {s}, open '{s}'", .{ r.code, r.message, s.path });
    };
    const answer = try s.access.read(a, facts);
    if (answer == .denied) return .{ .problem = .{
        .content = .{ .string = "<tool_use_error>File is covered by a Read deny rule in your permission settings and cannot be edited.</tool_use_error>" },
        .is_error = true,
        .error_message = "File is covered by a Read deny rule in your permission settings and cannot be edited.",
    } };
    const old = text_file.read(a, io, s.path) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound, error.NotDirectory => if (wanted.len > 0 or e == error.NotDirectory) blk: {
            const msg = try text_file.missing(a, io, s.call.scope.cwd, s.path);
            break :blk try xmlProblem(a, false, msg, msg);
        } else .{ .ready = .{ .old = null, .real = real, .content = replacement, .count = 1 } },
        error.IsDirectory => prepProblem(a, false, "EISDIR: illegal operation on a directory, read", .{}),
        error.AccessDenied => prepProblem(a, false, "EACCES: permission denied, open '{s}'", .{s.path}),
        error.NotRegular => prepProblem(a, false, "Path is not a regular file: {s}", .{s.path}),
        error.TooLarge => prepProblem(a, false, "File is too large to edit. Maximum editable file size is {d} MB.", .{text_file.max_bytes >> 20}),
        error.Failed => prepProblem(a, true, "Cannot read '{s}'.", .{s.path}),
    };
    if (old.not_text) |why| return prepProblem(a, true, "{s}", .{try why.refusal(a)});
    if (wanted.len == 0) {
        if (util.trimJsSpace(old.content).len > 0) {
            const raw = try std.fmt.allocPrint(a, "File already exists, cannot create: {s}", .{s.path});
            return xmlProblem(a, false, "Cannot create new file - file already exists.", raw);
        }
        return .{ .ready = .{ .old = old, .real = real, .content = replacement, .count = 1 } };
    }

    var stale = false;
    // Also when it is older: `mv` and `cp -p` bring their own time.
    if (s.before) |b| if (old.mtime_ms != b.mtime_ms) {
        stale = !b.full or !std.mem.eql(u8, &b.hash, &text_file.hash(old.content));
        if (stale and answer != .automatic) return xmlProblem(a, false, model_errors.stale_file_message, model_errors.stale_file_message);
    };

    const actual = try find(a, old.content, wanted) orelse return matchFailure(s, a, stale, 0);
    const count = std.mem.count(u8, old.content, actual);
    if (count > 1 and !all) return matchFailure(s, a, stale, count);
    const styled = try keepEscapes(a, wanted, actual, try keepQuotes(a, wanted, actual, replacement));
    const content = try std.mem.replaceOwned(u8, a, old.content, actual, styled);
    if (std.mem.eql(u8, content, old.content)) return prepProblem(a, false, "No changes to apply. The old_string and new_string are identical in file: {s}", .{s.path});
    return .{ .ready = .{ .old = old, .real = real, .content = content, .count = count, .stale = stale } };
}

fn work(s: *State, a: Allocator) Allocator.Error!?c.ToolResult {
    defer s.access.deinit();
    const io = s.host.rt.io;
    // Two edits of one file must not both start from the same text.
    s.host.write_lock.lockUncancelable(io);
    defer s.host.write_lock.unlock(io);
    const plan = switch (try prepare(s, a)) {
        .problem => |r| return r,
        .ready => |r| r,
    };
    const like = plan.old orelse text_file.Text{ .content = "", .bytes = 0, .mtime_ms = 0, .mode = 0 };
    const old_raw = if (plan.old) |o| try text_file.preserveBom(a, o.has_bom, o.content) else null;
    const new_raw = if (plan.old) |o| try text_file.preserveBom(a, o.has_bom, plan.content) else plan.content;
    if (try settings_validate.validateWrite(a, s.path, plan.real, s.host.config_dir_name, s.host.data.root, new_raw, old_raw)) |why| {
        return Host.failure(a, why, plan.old == null);
    }
    const data = if (plan.old != null) try text_file.encode(a, plan.content, like) else plan.content;
    const mtime = text_file.replace(a, io, plan.real, data, plan.old) catch |e| {
        const message = try text_file.describeWrite(a, s.path, e);
        if (e == error.Changed) return try model_errors.xmlFailure(a, message, message, false);
        return Host.failure(a, message, true);
    };
    const by_hook = s.call.input_modified_by_hook;
    // The agent knows the whole file only if it knew it before.
    const knows = !by_hook and !plan.stale and (plan.old == null or (s.before != null and s.before.?.full and !s.before.?.not_in_context));
    s.created = plan.old == null;
    s.written = .{ .hash = text_file.hashNormalized(plan.content), .mtime_ms = mtime, .full = true, .not_in_context = !knows };

    var out: std.ArrayList(u8) = .empty;
    if (plan.old == null) {
        try out.print(a, "Created new file: {s} with provided content.", .{s.path});
    } else try out.print(a, "Successfully modified file: {s} ({d} replacements).", .{ s.path, plan.count });
    if (by_hook) try out.appendSlice(a, " A hook modified the edit parameters. Read the affected code before relying on its contents.");
    if (plan.stale) try out.appendSlice(a, " The file changed since your last read. Your edit was applied to the current contents; read it before relying on surrounding changes you have not seen.");
    if (knows) try out.appendSlice(a, text_file.current_hint);
    return .{
        .content = .{ .string = out.items },
        .structured = try text_file.changeResult(
            a,
            s.path,
            try text_file.preserveBom(a, like.has_bom, like.content),
            if (plan.old != null) try text_file.preserveBom(a, like.has_bom, plan.content) else plan.content,
            null,
            true,
        ),
    };
}

// ---- matching ---------------------------------------------------------------

/// The text in `content` that `wanted` means, or null.
fn find(a: Allocator, content: []const u8, wanted: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.find(u8, content, wanted)) |at| return content[at..][0..wanted.len];
    if (try findStraight(a, content, wanted)) |s| return s;
    if (hasEscape(wanted)) {
        const decoded = try decodeEscapes(a, wanted);
        if (std.mem.find(u8, content, decoded)) |at| return content[at..][0..decoded.len];
    }
    const ascii = for (wanted) |ch| {
        if (ch >= 0x80) break false;
    } else true;
    if (!ascii) return findEscaped(content, wanted);
    return null;
}

const quotes = [_]struct { []const u8, u8 }{ .{ "‘", '\'' }, .{ "’", '\'' }, .{ "“", '"' }, .{ "”", '"' } };

/// The straight form of a curly quote at `i`.
fn straight(s: []const u8, i: usize) ?u8 {
    for (quotes) |q| if (std.mem.startsWith(u8, s[i..], q[0])) return q[1];
    return null;
}

/// Compares with all quotes made straight. Curly quotes are longer, so the
/// positions in the original are kept next to the normalized text.
fn findStraight(a: Allocator, content: []const u8, wanted: []const u8) Allocator.Error!?[]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var at: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (i < content.len) {
        try at.append(a, i);
        if (straight(content, i)) |q| {
            try text.append(a, q);
            i += quotes[0][0].len;
        } else {
            try text.append(a, content[i]);
            i += 1;
        }
    }
    try at.append(a, content.len);
    var plain: std.ArrayList(u8) = .empty;
    i = 0;
    while (i < wanted.len) {
        if (straight(wanted, i)) |q| {
            try plain.append(a, q);
            i += quotes[0][0].len;
        } else {
            try plain.append(a, wanted[i]);
            i += 1;
        }
    }
    const start = std.mem.find(u8, text.items, plain.items) orelse return null;
    return content[at.items[start]..at.items[start + plain.items.len]];
}

fn escapeAt(s: []const u8, i: usize) ?u16 {
    if (i + 6 > s.len or s[i] != '\\' or s[i + 1] != 'u') return null;
    return std.fmt.parseInt(u16, s[i + 2 ..][0..4], 16) catch null;
}

fn hasEscape(s: []const u8) bool {
    for (0..s.len) |i| if (escapeAt(s, i) != null) return true;
    return false;
}

/// Turns `\u00e9` into é, and leaves `\\u00e9` alone.
fn decodeEscapes(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "\\\\")) {
            try out.appendSlice(a, "\\\\");
            i += 2;
        } else if (escapeAt(s, i)) |unit| {
            var cp: u21 = unit;
            var len: usize = 6;
            if (unit >= 0xd800 and unit < 0xdc00) if (escapeAt(s, i + 6)) |low| if (low >= 0xdc00 and low < 0xe000) {
                cp = 0x10000 + ((@as(u21, unit) - 0xd800) << 10) + (low - 0xdc00);
                len = 12;
            };
            var buf: [4]u8 = undefined;
            // Half a pair cannot be written as UTF-8; keep the escape.
            if (std.unicode.utf8Encode(cp, &buf)) |n| try out.appendSlice(a, buf[0..n]) else |_| try out.appendSlice(a, s[i..][0..len]);
            i += len;
        } else {
            try out.append(a, s[i]);
            i += 1;
        }
    }
    return out.items;
}

/// Finds `wanted` with its non-ASCII characters written as `\uXXXX`.
fn findEscaped(content: []const u8, wanted: []const u8) ?[]const u8 {
    for (0..content.len) |start| if (escapedLen(content[start..], wanted)) |len| return content[start..][0..len];
    return null;
}

fn escapedLen(s: []const u8, wanted: []const u8) ?usize {
    var i: usize = 0;
    var k: usize = 0;
    while (k < wanted.len) {
        if (wanted[k] < 0x80) {
            if (i >= s.len or s[i] != wanted[k]) return null;
            i += 1;
            k += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(wanted[k]) catch return null;
        if (k + n > wanted.len) return null;
        const cp = std.unicode.utf8Decode(wanted[k..][0..n]) catch return null;
        k += n;
        var units: [2]u16 = undefined;
        for (split(cp, &units)) |unit| {
            if (escapeAt(s, i) != unit) return null;
            i += 6;
        }
    }
    return i;
}

fn split(cp: u21, out: *[2]u16) []const u16 {
    if (cp < 0x10000) {
        out[0] = @intCast(cp);
        return out[0..1];
    }
    out.* = .{ @intCast(0xd7c0 + (cp >> 10)), @intCast(0xdc00 + (cp & 0x3ff)) };
    return out;
}

// ---- style ------------------------------------------------------------------

/// Gives `new` the curly quotes the file uses.
fn keepQuotes(a: Allocator, wanted: []const u8, actual: []const u8, new: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, wanted, actual)) return new;
    const double = std.mem.find(u8, actual, "“") != null or std.mem.find(u8, actual, "”") != null;
    const single = std.mem.find(u8, actual, "‘") != null or std.mem.find(u8, actual, "’") != null;
    if (!double and !single) return new;
    var out: std.ArrayList(u8) = .empty;
    for (new, 0..) |ch, i| {
        const opens = opening(new[0..i]);
        if (ch == '"' and double) {
            try out.appendSlice(a, if (opens) "“" else "”");
        } else if (ch == '\'' and single) {
            const apostrophe = i > 0 and i + 1 < new.len and letter(new[i - 1]) and letter(new[i + 1]);
            try out.appendSlice(a, if (opens and !apostrophe) "‘" else "’");
        } else try out.append(a, ch);
    }
    return out.items;
}

fn opening(before: []const u8) bool {
    if (before.len == 0) return true;
    return std.mem.findScalar(u8, " \t\n\r([{", before[before.len - 1]) != null or
        std.mem.endsWith(u8, before, "\u{2014}") or std.mem.endsWith(u8, before, "\u{2013}");
}

/// Bytes of other scripts count as letters.
fn letter(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch >= 0x80;
}

/// Writes the non-ASCII characters of `new` like the file does.
fn keepEscapes(a: Allocator, wanted: []const u8, actual: []const u8, new: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, wanted, actual)) return new;
    if (hasEscape(wanted) and std.mem.eql(u8, try decodeEscapes(a, wanted), actual)) return decodeEscapes(a, new);
    if (!hasEscape(actual) or !std.mem.eql(u8, try decodeEscapes(a, actual), wanted)) return new;
    var upper: usize = 0;
    var lower: usize = 0;
    for (0..actual.len) |i| if (escapeAt(actual, i) != null) for (actual[i + 2 ..][0..4]) |d| {
        if (d >= 'A' and d <= 'F') upper += 1;
        if (d >= 'a' and d <= 'f') lower += 1;
    };
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < new.len) {
        const n = std.unicode.utf8ByteSequenceLength(new[i]) catch 1;
        const cp = if (n > 1 and i + n <= new.len) std.unicode.utf8Decode(new[i..][0..n]) catch null else null;
        if (cp) |x| {
            var units: [2]u16 = undefined;
            for (split(x, &units)) |unit| {
                if (upper > lower) try out.print(a, "\\u{X:0>4}", .{unit}) else try out.print(a, "\\u{x:0>4}", .{unit});
            }
            i += n;
        } else {
            try out.append(a, new[i]);
            i += 1;
        }
    }
    return out.items;
}

test "edit: matching and style" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // content, old, new, result ("!" = not found)
    const cases = [_][4][]const u8{
        .{ "abc", "b", "x", "axc" },
        .{ "say “hi” now", "\"hi\"", "\"yo\" it's", "say “yo” it's now" },
        .{ "é “a” ‘b’ z", "\"a\" 'b'", "(\"c\") don't 'd'", "é (“c”) don’t ‘d’ z" },
        .{ "it’s", "it's", "it is", "it is" },
        .{ "v = \"\\u00e9\"", "é", "è", "v = \"\\u00e8\"" },
        .{ "v = \"\\u00E9\"", "é", "ê", "v = \"\\u00EA\"" },
        .{ "é z", "\\u00e9", "\\u00e8!", "è! z" },
        .{ "x \\ud83d\\ude00", "😀", "😁", "x \\ud83d\\ude01" },
        .{ "a", "  a ", "b", "!" },
    };
    for (cases) |x| {
        const actual = try find(a, x[0], x[1]);
        const got = if (actual) |s| try std.mem.replaceOwned(u8, a, x[0], s, try keepEscapes(a, x[1], s, try keepQuotes(a, x[1], s, x[2]))) else "!";
        std.testing.expectEqualStrings(x[3], got) catch |e| {
            std.debug.print("content: {s}\n", .{x[0]});
            return e;
        };
    }
}

test "edit: refuses .ipynb files" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host: Host = .{ .rt = t.rt, .data = .{ .root = "/tmp", .project = "/tmp" }, .home = "/tmp", .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = "/ws";
    var call: c.ToolCall = .{
        .scope = &scope,
        .id = "1",
        .name = "Edit",
        .input = try json.object(a, .{ .file_path = "nb.ipynb", .old_string = "a", .new_string = "b" }),
        .message_uuid = undefined,
        .arena = a,
        .cancel = &t.rt.root_cancel,
    };
    try std.testing.expectEqualStrings(
        "File must be a Jupyter notebook (.ipynb file). Use the NotebookEdit tool to edit notebook files.",
        validate(&host, &call).?,
    );
}

test "edit: preserves CRLF in new_string, matches CRLF old_string, and keeps read_state hashes valid" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    var host: Host = .{ .rt = t.rt, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = root;
    scope.read_state = .init(std.testing.allocator);
    defer scope.read_state.deinit();
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "Edit", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };

    // 1. Creating a new file with CRLF in new_string keeps CRLF on disk.
    const new_path = try std.fs.path.join(a, &.{ root, "new.bat" });
    call.input = try json.object(a, .{ .file_path = new_path, .old_string = "", .new_string = "x\r\ny\r\n" });
    var s = state(&host, &call);
    var res = (try work(&s, a)).?;
    remember(&s, &res);
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqualStrings("x\r\ny\r\n", try tmp.dir.readFileAlloc(io, "new.bat", a, .limited(4096)));

    // Follow-up Edit on the new CRLF file with shifted mtime succeeds because read_state hash is LF-normalized.
    var saved = scope.read_state.get(new_path).?;
    saved.mtime_ms -= 1000;
    try scope.read_state.put(new_path, saved);
    call.input = try json.object(a, .{ .file_path = new_path, .old_string = "x\r\ny", .new_string = "a\nb\r\nc" });
    s = state(&host, &call);
    res = (try work(&s, a)).?;
    remember(&s, &res);
    try std.testing.expect(!res.is_error);
    try std.testing.expect(std.mem.find(u8, res.content.string, "The file changed since your last read") == null);
    // Existing CRLF file normalizes mixed new_string to clean CRLF without \r\r\n.
    try std.testing.expectEqualStrings("a\r\nb\r\nc\r\n", try tmp.dir.readFileAlloc(io, "new.bat", a, .limited(4096)));

    // 2. Existing LF file: CRLF old_string + CRLF new_string keeps clean LF instead of mixing line endings.
    try tmp.dir.writeFile(io, .{ .sub_path = "lf.txt", .data = "one\ntwo\nthree\n" });
    const lf_path = try std.fs.path.join(a, &.{ root, "lf.txt" });
    call.input = try json.object(a, .{ .file_path = lf_path, .old_string = "one\r\ntwo", .new_string = "ONE\r\nTWO" });
    s = state(&host, &call);
    res = (try work(&s, a)).?;
    remember(&s, &res);
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqualStrings("ONE\nTWO\nthree\n", try tmp.dir.readFileAlloc(io, "lf.txt", a, .limited(4096)));

    // 3. Existing LF file: CRLF requested in new_string when old_string has no CRLF is still preserved verbatim.
    call.input = try json.object(a, .{ .file_path = lf_path, .old_string = "three", .new_string = "THREE\r\nFOUR" });
    s = state(&host, &call);
    res = (try work(&s, a)).?;
    remember(&s, &res);
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqualStrings("ONE\nTWO\nTHREE\r\nFOUR\n", try tmp.dir.readFileAlloc(io, "lf.txt", a, .limited(4096)));

    try tmp.dir.writeFile(io, .{ .sub_path = "lf_convert.txt", .data = "a\nb\nc\n" });
    const lf_conv_path = try std.fs.path.join(a, &.{ root, "lf_convert.txt" });
    call.input = try json.object(a, .{ .file_path = lf_conv_path, .old_string = "a\nb", .new_string = "a\r\nB" });
    s = state(&host, &call);
    res = (try work(&s, a)).?;
    remember(&s, &res);
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqualStrings("a\r\nB\nc\n", try tmp.dir.readFileAlloc(io, "lf_convert.txt", a, .limited(4096)));

    // 4. Existing file containing only JS Unicode whitespace is treated as empty when old_string is "".
    try tmp.dir.writeFile(io, .{ .sub_path = "uws_empty.txt", .data = "\u{00A0}\u{3000}\n" });
    const uws_path = try std.fs.path.join(a, &.{ root, "uws_empty.txt" });
    call.input = try json.object(a, .{ .file_path = uws_path, .old_string = "", .new_string = "fresh\n" });
    s = state(&host, &call);
    res = (try work(&s, a)).?;
    remember(&s, &res);
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqualStrings("fresh\n", try tmp.dir.readFileAlloc(io, "uws_empty.txt", a, .limited(4096)));
}

test "edit: validates .qoder/settings*.json and allows repairing already-invalid files" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, ".qoder");

    var host: Host = .{ .rt = t.rt, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = root;
    scope.read_state = .init(std.testing.allocator);
    defer scope.read_state.deinit();
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "Edit", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };

    const settings_path = try std.fs.path.join(a, &.{ root, ".qoder", "settings.json" });

    // Creating a new invalid settings.json via Edit (empty old_string) is refused.
    call.input = try json.object(a, .{ .file_path = settings_path, .old_string = "", .new_string = "{\"permissions\":5}" });
    var s = state(&host, &call);
    const bad_new = (try work(&s, a)).?;
    try std.testing.expect(bad_new.is_error);
    try std.testing.expect(std.mem.find(u8, bad_new.content.string, "Error in: permissions") != null);

    // Valid existing settings.json cannot be edited into an invalid one.
    try tmp.dir.writeFile(io, .{ .sub_path = ".qoder/settings.json", .data = "{\"model\":{\"name\":\"m1\"}}" });
    call.input = try json.object(a, .{ .file_path = settings_path, .old_string = "\"m1\"", .new_string = "123" });
    s = state(&host, &call);
    const bad_edit = (try work(&s, a)).?;
    try std.testing.expect(bad_edit.is_error and !bad_edit.hard_failure);
    try std.testing.expect(std.mem.find(u8, bad_edit.content.string, "Error in: model.name") != null);
    try std.testing.expectEqualStrings("{\"model\":{\"name\":\"m1\"}}", try tmp.dir.readFileAlloc(io, ".qoder/settings.json", a, .limited(4096)));

    // Valid edit succeeds.
    call.input = try json.object(a, .{ .file_path = settings_path, .old_string = "\"m1\"", .new_string = "\"m2\"" });
    s = state(&host, &call);
    const ok_edit = (try work(&s, a)).?;
    try std.testing.expect(!ok_edit.is_error);
    try std.testing.expectEqualStrings("{\"model\":{\"name\":\"m2\"}}", try tmp.dir.readFileAlloc(io, ".qoder/settings.json", a, .limited(4096)));

    // Already-invalid settings.local.json can be edited to repair it.
    try tmp.dir.writeFile(io, .{ .sub_path = ".qoder/settings.local.json", .data = "{\"permissions\":5}" });
    const local_path = try std.fs.path.join(a, &.{ root, ".qoder", "settings.local.json" });
    call.input = try json.object(a, .{ .file_path = local_path, .old_string = "5", .new_string = "6" });
    s = state(&host, &call);
    const repair = (try work(&s, a)).?;
    try std.testing.expect(!repair.is_error);
    try std.testing.expectEqualStrings("{\"permissions\":6}", try tmp.dir.readFileAlloc(io, ".qoder/settings.local.json", a, .limited(4096)));

    // Inserting a leading UTF-8 BOM into valid settings.json is refused as invalid JSON.
    call.input = try json.object(a, .{ .file_path = settings_path, .old_string = "{\"model\"", .new_string = "\u{FEFF}{\"model\"" });
    s = state(&host, &call);
    const bom_edit = (try work(&s, a)).?;
    try std.testing.expect(bom_edit.is_error and !bom_edit.hard_failure);
    try std.testing.expect(std.mem.find(u8, bom_edit.content.string, "Invalid JSON in settings file") != null);
    try std.testing.expectEqualStrings("{\"model\":{\"name\":\"m2\"}}", try tmp.dir.readFileAlloc(io, ".qoder/settings.json", a, .limited(4096)));
}
