//! Finds earlier sessions and reads them back, whatever state a crash left
//! them in. Blocking; used before the session starts, or on a worker.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const ids = @import("../base/ids.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const transcript = @import("transcript.zig");
const text_file = @import("../tools/text_file.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_file_bytes = 512 << 20;
const probe_bytes = 64 << 10;
const missing_text = "[The start of this session could not be read.]";
const interrupted_text = "Error: tool execution was interrupted (stream truncated)";

pub const Loaded = struct {
    /// Oldest first; each is the parent of the next.
    entries: []const c.Entry = &.{},
    /// Of the last `runtime-config` record.
    model: ?[]const u8 = null,
    /// Of the last `custom-title` record.
    custom_title: ?[]const u8 = null,
    /// Lines that could not be read.
    bad_lines: usize = 0,
    /// The chain ended at a missing or repeated message.
    broken_chain: bool = false,
    /// Persisted request-recovery watermarks active on the loaded chain.
    recovery: c.RequestRecovery = .{},
};

pub const LoadError = error{ OutOfMemory, NotFound, TooLarge };

pub fn load(a: Allocator, io: Io, path: []const u8) LoadError!Loaded {
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_bytes)) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => error.NotFound,
    };
    return parse(a, text);
}

pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Loaded {
    var out: Loaded = .{};
    var records: std.ArrayList(transcript.Record) = .empty;
    var by_uuid: std.AutoHashMapUnmanaged(c.Uuid, usize) = .empty;
    // The last explicit end of the conversation, and what came after it.
    var leaf: ?c.Uuid = null;
    var after_leaf: usize = 0;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (util.trimSpace(line).len == 0) continue;
        const v = json.parseBorrowed(a, line) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            // Without a line break it is the write a crash interrupted.
            if (lines.index != null) out.bad_lines += 1;
            continue;
        };
        const kind = json.str(v, "type");
        if (std.mem.eql(u8, kind, "active-leaf")) {
            const id = json.str(v, "leafUuid");
            if (ids.isUuid(id)) if (by_uuid.contains(id[0..36].*)) {
                leaf = id[0..36].*;
                after_leaf = records.items.len;
            };
            continue;
        }
        if (std.mem.eql(u8, kind, "runtime-config")) {
            if (json.str(v, "model").len > 0) out.model = json.str(v, "model");
            continue;
        }
        if (std.mem.eql(u8, kind, "custom-title")) {
            const t = util.trimSpace(json.str(v, "customTitle"));
            if (t.len > 0) out.custom_title = t;
            continue;
        }
        if (std.mem.eql(u8, kind, "_qz_recovery")) {
            const rec_kind = json.str(v, "kind");
            const id = json.str(v, "throughUuid");
            if (std.mem.eql(u8, rec_kind, "strip_images") and ids.isUuid(id)) {
                out.recovery.strip_images_through = id[0..36].*;
            }
            continue;
        }
        const r = try transcript.decode(a, v) orelse continue;
        const slot = try by_uuid.getOrPut(a, r.uuid);
        if (slot.found_existing) continue; // the first one counts
        slot.value_ptr.* = records.items.len;
        try records.append(a, r);
    }
    if (records.items.len == 0) return out;

    var tip = leaf orelse records.items[records.items.len - 1].uuid;
    if (leaf != null) for (records.items[after_leaf..]) |r| if (r.parent) |p| if (std.mem.eql(u8, &p, &tip)) {
        tip = r.uuid;
    };

    var chain: std.ArrayList(transcript.Record) = .empty;
    var seen: std.AutoHashMapUnmanaged(c.Uuid, void) = .empty;
    var next: ?c.Uuid = tip;
    while (next) |id| {
        const at = by_uuid.get(id) orelse {
            out.broken_chain = true;
            break;
        };
        if ((try seen.getOrPut(a, id)).found_existing) {
            out.broken_chain = true;
            break;
        }
        try chain.append(a, records.items[at]);
        next = records.items[at].parent;
    }
    std.mem.reverse(transcript.Record, chain.items);
    out.entries = try join(a, chain.items);
    if (out.broken_chain and out.entries[0].message.role == .assistant) out.entries = try addStart(a, out.entries, chain.items[0].parent.?);
    if (out.recovery.strip_images_through) |through| {
        const present = for (out.entries) |e| {
            if (std.mem.eql(u8, &e.uuid, &through)) break true;
        } else false;
        if (!present) out.recovery.strip_images_through = null;
    }
    return out;
}

/// Stands in for the lost message `uuid`: a request has to start with the user.
fn addStart(a: Allocator, entries: []const c.Entry, uuid: c.Uuid) Allocator.Error![]const c.Entry {
    const out = try a.alloc(c.Entry, entries.len + 1);
    @memcpy(out[1..], entries);
    out[0] = .{
        .uuid = uuid,
        .parent = null,
        .timestamp_ms = entries[0].timestamp_ms,
        .message = .{ .role = .user, .blocks = try a.dupe(types.Block, &.{.{ .text = .{ .text = missing_text } }}) },
        .meta = .{ .synthetic = true },
    };
    out[1].parent = uuid;
    return out;
}

/// Puts the blocks of one answer back into one message.
fn join(a: Allocator, chain: []const transcript.Record) Allocator.Error![]const c.Entry {
    var out: std.ArrayList(c.Entry) = .empty;
    var i: usize = 0;
    var parent: ?c.Uuid = null;
    while (i < chain.len) {
        const first = chain[i];
        var e = first.entry;
        var n: usize = 1;
        if (e.message.role == .assistant) {
            while (i + n < chain.len and chain[i + n].entry.message.role == .assistant and
                std.mem.eql(u8, chain[i + n].message_id, first.message_id) and std.mem.eql(u8, chain[i + n].request_id, first.request_id)) n += 1;
            if (n > 1) {
                var blocks: std.ArrayList(types.Block) = .empty;
                for (chain[i..][0..n]) |r| try blocks.appendSlice(a, r.entry.message.blocks);
                e = chain[i + n - 1].entry;
                e.message.blocks = blocks.items;
            }
        }
        i += n;
        e.parent = parent;
        parent = e.uuid;
        try out.append(a, e);
    }
    return out.items;
}

/// Gives every tool call exactly one result, right after it. Calls without
/// one were interrupted; they are never run again.
pub fn repairPairs(a: Allocator, messages: []const c.Message) Allocator.Error![]const c.Message {
    var out: std.ArrayList(c.Message) = .empty;
    var i: usize = 0;
    while (i < messages.len) : (i += 1) {
        const m = messages[i];
        if (m.role == .user) {
            // Results that belong to a call are taken by the call below.
            var blocks: std.ArrayList(types.Block) = .empty;
            for (m.blocks) |b| if (b != .tool_result) try blocks.append(a, b);
            if (blocks.items.len > 0 or m.blocks.len == 0) try out.append(a, .{ .role = .user, .blocks = blocks.items });
            continue;
        }
        try out.append(a, m);
        var results: std.ArrayList(types.Block) = .empty;
        for (m.blocks) |b| if (b == .tool_use) {
            const id = b.tool_use.id;
            const found = blk: {
                var k = i + 1;
                while (k < messages.len and messages[k].role == .user) : (k += 1) for (messages[k].blocks) |r| {
                    if (r == .tool_result and std.mem.eql(u8, r.tool_result.tool_use_id, id)) break :blk r;
                };
                break :blk null;
            };
            try results.append(a, found orelse .{ .tool_result = .{ .tool_use_id = id, .content = .{ .string = interrupted_text }, .is_error = true } });
        };
        if (results.items.len > 0) try out.append(a, .{ .role = .user, .blocks = results.items });
    }
    return out.items;
}

/// Restores what the agent knows about files from the calls it made.
pub fn restoreFiles(state: *c.FileState, entries: []const c.Entry) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(state.gpa);
    defer arena.deinit();
    for (entries, 0..) |e, i| {
        if (e.message.role != .assistant) continue;
        for (e.message.blocks) |b| if (b == .tool_use) {
            const t = b.tool_use;
            const Kind = enum { Read, Write, Edit, NotebookEdit };
            const kind = std.meta.stringToEnum(Kind, t.name) orelse continue;
            const path = json.str(t.input, if (kind == .NotebookEdit) "notebook_path" else "file_path");
            if (path.len == 0 or path[0] != '/') continue;
            const r = resultOf(entries[i + 1 ..], t.id) orelse continue;
            if (r.block.is_error) continue;
            var content: []const u8 = json.str(t.input, "content");
            if (kind == .Edit or kind == .NotebookEdit) {
                // The new text is not in the history.
                state.remove(path);
                continue;
            }
            if (kind == .Read) {
                const structured = r.structured orelse continue;
                const file = json.get(structured, "file") orelse continue;
                if (std.mem.eql(u8, json.str(structured, "type"), "notebook")) {
                    // Notebooks are always read in full; raw JSON bytes are not stored in the transcript.
                    try state.put(path, .{ .hash = text_file.hash(""), .mtime_ms = r.time_ms, .full = true, .from_transcript = true });
                    continue;
                }
                const whole = json.int(file, "startLine") == 1 and json.int(file, "numLines") == json.int(file, "totalLines");
                if (!whole) continue;
                content = json.str(file, "content");
            }
            // Hashed the way the file will be read back, as Write does.
            if (kind == .Write) content = (try text_file.decode(arena.allocator(), content)).content;
            // The time of the message, because the time of the file is unknown.
            try state.put(path, .{ .hash = text_file.hash(content), .mtime_ms = r.time_ms, .full = true });
        };
    }
}

fn resultOf(entries: []const c.Entry, id: []const u8) ?struct { block: @FieldType(types.Block, "tool_result"), structured: ?json.Value, time_ms: i64 } {
    for (entries) |e| {
        if (e.message.role == .assistant) return null;
        for (e.message.blocks, 0..) |b, i| if (b == .tool_result and std.mem.eql(u8, b.tool_result.tool_use_id, id)) return .{
            .block = b.tool_result,
            .structured = if (i < e.meta.structured.len) e.meta.structured[i] else null,
            .time_ms = e.timestamp_ms,
        };
    }
    return null;
}

// ---- finding sessions -------------------------------------------------------

pub const Session = struct { id: []const u8, title: []const u8, mtime_ms: i64 };

/// The sessions of this working directory that can be resumed, newest first.
/// Reads only the start and the end of each file.
pub fn list(a: Allocator, io: Io, data: DataPaths, cwd: []const u8) Allocator.Error![]const Session {
    var out: std.ArrayList(Session) = .empty;
    var dir = Io.Dir.cwd().openDir(io, data.project, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".jsonl")) continue;
        const id = e.name[0 .. e.name.len - ".jsonl".len];
        if (!ids.isUuid(id)) continue;
        const file = dir.openFile(io, e.name, .{}) catch continue;
        defer file.close(io);
        const st = file.stat(io) catch continue;
        const title = try titleOf(a, io, file, st.size, cwd, id) orelse continue;
        try out.append(a, .{ .id = try a.dupe(u8, id), .title = title, .mtime_ms = st.mtime.toMilliseconds() });
    }
    std.mem.sort(Session, out.items, {}, struct {
        fn lt(_: void, x: Session, y: Session) bool {
            if (x.mtime_ms != y.mtime_ms) return x.mtime_ms > y.mtime_ms;
            return std.mem.lessThan(u8, x.id, y.id);
        }
    }.lt);
    return out.items;
}

/// The custom title or last prompt; null when the session is empty or of another directory.
fn titleOf(a: Allocator, io: Io, file: Io.File, size: u64, cwd: []const u8, session_id: []const u8) Allocator.Error!?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const buf = try arena.allocator().alloc(u8, probe_bytes);
    var custom_title: ?[]const u8 = null;
    var last_prompt: ?[]const u8 = null;
    var usable = false;
    for ([_]u64{ 0, size -| probe_bytes }, 0..) |from, round| {
        if (round == 1 and from == 0) break; // seen already
        const n = file.readPositionalAll(io, buf, from) catch return null;
        var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
        while (lines.next()) |line| {
            const v = json.parseBorrowedOrNull(arena.allocator(), line) orelse {
                // A first message can be longer than the probe.
                if (round == 0 and std.mem.startsWith(u8, line, "{\"type\":\"user\"")) usable = true;
                continue;
            };
            const kind = json.str(v, "type");
            if (std.mem.eql(u8, kind, "custom-title")) {
                const sid = json.str(v, "sessionId");
                if (sid.len == 0 or std.mem.eql(u8, sid, session_id)) {
                    if (try normalizeLabel(a, json.str(v, "customTitle"))) |label| custom_title = label;
                }
                continue;
            }
            if (std.mem.eql(u8, kind, "last-prompt")) {
                last_prompt = try a.dupe(u8, json.str(v, "lastPrompt"));
                continue;
            }
            if (!std.mem.eql(u8, kind, "user") and !std.mem.eql(u8, kind, "assistant")) continue;
            // Names of directories can collide, so the file has the last word.
            if (json.boolean(v, "isSidechain") or !std.mem.eql(u8, json.str(v, "cwd"), cwd)) return null;
            if (!json.boolean(v, "isMeta")) usable = true;
        }
    }
    if (!usable) return null;
    return custom_title orelse last_prompt orelse "(no prompt)";
}

const max_label_codepoints = 400;

/// Collapses runs of whitespace, trims ends, and caps at 400 code points like
/// QC `normalizeCatalogLabel`.
fn normalizeLabel(a: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    var collapsed: std.ArrayList(u8) = .empty;
    var in_space = true;
    var codepoints: usize = 0;
    var truncated = false;
    var i: usize = 0;
    while (i < raw.len) {
        const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch 1;
        const end = @min(i + len, raw.len);
        const slice = raw[i..end];
        i = end;
        const is_ws = slice.len == 1 and std.ascii.isWhitespace(slice[0]);
        if (is_ws) {
            if (!in_space) in_space = true;
            continue;
        }
        if (in_space and collapsed.items.len > 0) {
            if (codepoints >= max_label_codepoints) {
                truncated = true;
                break;
            }
            try collapsed.append(a, ' ');
            codepoints += 1;
        }
        in_space = false;
        if (codepoints >= max_label_codepoints) {
            truncated = true;
            break;
        }
        try collapsed.appendSlice(a, slice);
        codepoints += 1;
    }
    if (collapsed.items.len == 0) return null;
    if (truncated) try collapsed.appendSlice(a, "…");
    return collapsed.items;
}

/// A session id, or a number from the list.
pub fn find(a: Allocator, io: Io, data: DataPaths, cwd: []const u8, wanted: []const u8) Allocator.Error!?[]const u8 {
    const sessions = try list(a, io, data, cwd);
    if (std.fmt.parseInt(usize, wanted, 10)) |n| return if (n > 0 and n <= sessions.len) sessions[n - 1].id else null else |_| {}
    for (sessions) |s| if (std.ascii.eqlIgnoreCase(s.id, wanted)) return s.id;
    return null;
}

// ---- tests ------------------------------------------------------------------

const Builder = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    header: transcript.Header = .{ .session_id = "s", .cwd = "/w", .version = "0" },
    tip: ?c.Uuid = null,

    fn add(b: *Builder, role: types.Role, blocks: []const types.Block, structured: []const ?json.Value) !void {
        const uuid = ids.newUuid(std.testing.io);
        try transcript.encode(b.a, b.header, .{ .uuid = uuid, .parent = b.tip, .timestamp_ms = 5, .message = .{ .role = role, .blocks = blocks }, .meta = .{ .structured = structured, .message_id = "m", .request_id = &uuid } }, null, &b.out);
        b.tip = uuid;
    }
    fn say(b: *Builder, role: types.Role, text: []const u8) !void {
        try b.add(role, &.{.{ .text = .{ .text = text } }}, &.{});
    }
    fn mark(b: *Builder) !void {
        try transcript.record(b.a, try json.object(b.a, .{ .type = "active-leaf", .leafUuid = @as([]const u8, &b.tip.?) }), &b.out);
    }
    fn texts(b: *Builder, text: []const u8) ![]const u8 {
        const l = try parse(b.a, text);
        var out: std.ArrayList(u8) = .empty;
        for (l.entries) |e| for (e.message.blocks) |x| try out.print(b.a, "{s} ", .{switch (x) {
            .text => |t| t.text,
            .image => "[img]",
            .tool_use => |t| t.id,
            .tool_result => |t| t.tool_use_id,
            else => "?",
        }});
        return std.mem.trimEnd(u8, out.items, " ");
    }
};

test "resume: chains, leaves and damage" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Builder = .{ .a = a };
    try b.say(.user, "a");
    try b.add(.assistant, &.{ .{ .text = .{ .text = "b" } }, .{ .tool_use = .{ .id = "t1", .name = "Read", .input = json.emptyObject() } } }, &.{});
    try b.add(.user, &.{.{ .tool_result = .{ .tool_use_id = "t1", .content = .{ .string = "x" } } }}, &.{});
    try b.mark();
    try b.say(.user, "c");
    try std.testing.expectEqualStrings("a b t1 t1 c", try b.texts(b.out.items));
    const l = try parse(a, b.out.items);
    try std.testing.expectEqual(4, l.entries.len); // the answer is one message again
    try std.testing.expectEqualStrings(&l.entries[1].uuid, &l.entries[2].parent.?);

    // A half-written new chain does not replace the old one.
    const old = b.tip.?;
    try transcript.record(a, try json.object(a, .{ .type = "active-leaf", .leafUuid = @as([]const u8, &old) }), &b.out);
    b.tip = null;
    try b.say(.user, "summary");
    try std.testing.expectEqualStrings("a b t1 t1 c", try b.texts(b.out.items));
    try b.mark();
    try std.testing.expectEqualStrings("summary", try b.texts(b.out.items));

    // Every cut leaves something readable.
    var single: Builder = .{ .a = a };
    try single.say(.user, "one");
    const whole = single.out.items.len;
    try single.say(.user, "two");
    for (whole..single.out.items.len) |n| {
        const got = try single.texts(single.out.items[0..n]);
        try std.testing.expectEqualStrings(if (n + 1 < single.out.items.len) "one" else "one two", got);
        try std.testing.expectEqual(0, (try parse(a, single.out.items[0..n])).bad_lines);
    }
    const damaged = try std.mem.concat(a, u8, &.{ "garbage\n{\"type\":\"new-kind\"}\n", single.out.items });
    try std.testing.expectEqual(1, (try parse(a, damaged)).bad_lines);
    // The parent is missing.
    const lost = try parse(a, single.out.items[whole..]);
    try std.testing.expect(lost.broken_chain and lost.entries.len == 1);
    // What is left starts with an answer.
    var headless: Builder = .{ .a = a };
    try headless.say(.user, "gone");
    const cut = headless.out.items.len;
    try headless.say(.assistant, "b");
    const rest = try parse(a, headless.out.items[cut..]);
    try std.testing.expect(rest.broken_chain and rest.entries.len == 2 and rest.entries[0].message.role == .user);
    try std.testing.expectEqualStrings(&rest.entries[0].uuid, &rest.entries[1].parent.?);
}

test "resume: calls and results are paired" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const use = struct {
        fn use(id: []const u8) types.Block {
            return .{ .tool_use = .{ .id = id, .name = "x", .input = json.emptyObject() } };
        }
        fn result(id: []const u8, s: []const u8) types.Block {
            return .{ .tool_result = .{ .tool_use_id = id, .content = .{ .string = s } } };
        }
    };
    const got = try repairPairs(a, &.{
        .{ .role = .user, .blocks = &.{ use.result("orphan", "0"), .{ .text = .{ .text = "hi" } } } },
        .{ .role = .assistant, .blocks = &.{ use.use("1"), use.use("2") } },
        .{ .role = .user, .blocks = &.{use.result("2", "two")} },
        .{ .role = .user, .blocks = &.{use.result("2", "again")} },
        .{ .role = .user, .blocks = &.{.{ .text = .{ .text = "next" } }} },
        .{ .role = .assistant, .blocks = &.{use.use("3")} },
    });
    try std.testing.expectEqual(6, got.len);
    try std.testing.expectEqual(1, got[0].blocks.len);
    try std.testing.expectEqualStrings(interrupted_text, got[2].blocks[0].tool_result.content.string);
    try std.testing.expectEqualStrings("two", got[2].blocks[1].tool_result.content.string);
    try std.testing.expectEqualStrings("next", got[3].blocks[0].text.text);
    try std.testing.expect(got[5].blocks[0].tool_result.is_error);
}

test "resume: file knowledge" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Builder = .{ .a = a };
    const call = struct {
        fn call(al: Allocator, id: []const u8, name: []const u8, input: []const u8) !types.Block {
            return .{ .tool_use = .{ .id = id, .name = name, .input = try json.parse(al, input) } };
        }
    }.call;
    try b.add(.assistant, &.{
        try call(a, "1", "Read", "{\"file_path\":\"/a\"}"),                            try call(a, "2", "Read", "{\"file_path\":\"/part\"}"),
        try call(a, "3", "Write", "{\"file_path\":\"/w\",\"content\":\"new\\r\\n\"}"), try call(a, "4", "Write", "{\"file_path\":\"/bad\",\"content\":\"\"}"),
    }, &.{});
    const whole = try json.parse(a, "{\"type\":\"text\",\"file\":{\"content\":\"x\\n\",\"startLine\":1,\"numLines\":2,\"totalLines\":2}}");
    const page = try json.parse(a, "{\"type\":\"text\",\"file\":{\"content\":\"x\",\"startLine\":1,\"numLines\":1,\"totalLines\":2}}");
    try b.add(.user, &.{
        .{ .tool_result = .{ .tool_use_id = "1", .content = .{ .string = "" } } }, .{ .tool_result = .{ .tool_use_id = "2", .content = .{ .string = "" } } },
        .{ .tool_result = .{ .tool_use_id = "3", .content = .{ .string = "" } } }, .{ .tool_result = .{ .tool_use_id = "4", .content = .{ .string = "" }, .is_error = true } },
    }, &.{ whole, page, null, null });
    var state: c.FileState = .init(std.testing.allocator);
    defer state.deinit();
    try restoreFiles(&state, (try parse(a, b.out.items)).entries);
    var want: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("x\n", &want, .{});
    try std.testing.expectEqualSlices(u8, &want, &state.get("/a").?.hash);
    try std.testing.expectEqual(5, state.get("/w").?.mtime_ms);
    try std.testing.expectEqualSlices(u8, &text_file.hash("new\n"), &state.get("/w").?.hash);
    try std.testing.expect(state.get("/part") == null and state.get("/bad") == null);
}

test "resume: listing sessions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };
    const one = "11111111-2222-4333-8444-555555555555";
    const two = "21111111-2222-4333-8444-555555555555";
    const other = "31111111-2222-4333-8444-555555555555";
    for ([_][2][]const u8{ .{ one, "/w" }, .{ two, "/w" }, .{ other, "/elsewhere" } }, 0..) |x, i| {
        var b: Builder = .{ .a = a, .header = .{ .session_id = x[0], .cwd = x[1], .version = "0" } };
        // Longer than what is probed at once.
        try b.say(.user, @import("../test_util.zig").repeat("long ", 30_000));
        try transcript.record(a, try json.object(a, .{ .type = "last-prompt", .lastPrompt = x[0][0..3] }), &b.out);
        try b.say(.assistant, "ok");
        const name = try std.fmt.allocPrint(a, "{s}.jsonl", .{x[0]});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = b.out.items });
        try tmp.dir.setTimestamps(io, name, .{ .modify_timestamp = .init(.{ .nanoseconds = @intCast((i + 1) * std.time.ns_per_s) }) });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "41111111-2222-4333-8444-555555555555.jsonl", .data = "{\"type\":\"runtime-config\"}\n" });
    const got = try list(a, io, data, "/w");
    try std.testing.expectEqual(2, got.len);
    try std.testing.expectEqualStrings(two, got[0].id);
    try std.testing.expectEqualStrings("211", got[0].title);
    try std.testing.expectEqualStrings(one, (try find(a, io, data, "/w", "2")).?);
    try std.testing.expectEqualStrings(one, (try find(a, io, data, "/w", one)).?);
    for ([_][]const u8{ "0", "3", "../../x", other, "" }) |s| try std.testing.expect(try find(a, io, data, "/w", s) == null);

    // custom-title wins over last-prompt, preserves latest on rename, and allows duplicate names.
    var named: Builder = .{ .a = a, .header = .{ .session_id = one, .cwd = "/w", .version = "0" } };
    try transcript.record(a, try json.object(a, .{ .type = "custom-title", .sessionId = one, .customTitle = "  First\tName  " }), &named.out);
    try named.say(.user, "prompt");
    try transcript.record(a, try json.object(a, .{ .type = "last-prompt", .sessionId = one, .lastPrompt = "prompt" }), &named.out);
    try transcript.record(a, try json.object(a, .{ .type = "custom-title", .sessionId = one, .customTitle = "Shared\nName" }), &named.out);
    try tmp.dir.writeFile(io, .{ .sub_path = one ++ ".jsonl", .data = named.out.items });
    try tmp.dir.setTimestamps(io, one ++ ".jsonl", .{ .modify_timestamp = .init(.{ .nanoseconds = 10 * std.time.ns_per_s }) });

    const loaded = try load(a, io, try data.transcript(a, one));
    try std.testing.expectEqualStrings("Shared\nName", loaded.custom_title.?);
    const listed = try list(a, io, data, "/w");
    try std.testing.expectEqualStrings("Shared Name", listed[0].title);
    // Names are not accepted by find (--resume matches only UUID or list index).
    try std.testing.expect(try find(a, io, data, "/w", "Shared Name") == null);
}

test "resume: session line with lone surrogate loads with U+FFFD" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const line =
        "{\"type\":\"user\",\"uuid\":\"11111111-1111-4111-8111-111111111111\",\"parentUuid\":null,\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"message\":{\"role\":\"user\",\"content\":\"hi \\ud83d\"}}\n";
    const loaded = try parse(arena.allocator(), line);
    try std.testing.expectEqual(@as(usize, 0), loaded.bad_lines);
    try std.testing.expectEqual(@as(usize, 1), loaded.entries.len);
    try std.testing.expectEqualStrings("hi \u{FFFD}", loaded.entries[0].message.blocks[0].text.text);
}

test "resume: old session with invalid tool name preserves transcript and sanitizes outbound request" {
    const history = @import("../model/history.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var b: Builder = .{ .a = a, .header = .{ .session_id = "11111111-2222-4333-8444-555555555555", .cwd = "/w", .version = "0" } };
    try b.say(.user, "hi");
    try b.add(.assistant, &.{.{ .tool_use = .{ .id = "call_1", .name = "functions.my tool", .input = json.emptyObject() } }}, &.{});
    try b.add(.user, &.{.{ .tool_result = .{ .tool_use_id = "call_1", .content = .{ .string = "Error: Tool \"functions.my tool\" not found." }, .is_error = true } }}, &.{});
    try b.say(.assistant, "ok");

    const loaded = try parse(a, b.out.items);
    try std.testing.expectEqual(@as(usize, 4), loaded.entries.len);
    try std.testing.expectEqualStrings("functions.my tool", loaded.entries[1].message.blocks[0].tool_use.name);

    const raw = try a.alloc(types.Message, loaded.entries.len);
    for (raw, loaded.entries) |*m, e| m.* = e.message;
    const outbound = try history.normalize(a, raw, "p");
    try std.testing.expectEqualStrings("functions_my_tool_vme3lz", outbound[1].blocks[0].tool_use.name);
    // Loaded transcript entry keeps the original unsanitized name.
    try std.testing.expectEqualStrings("functions.my tool", loaded.entries[1].message.blocks[0].tool_use.name);
}
