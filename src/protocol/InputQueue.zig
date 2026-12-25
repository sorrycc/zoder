//! User messages and background notifications that wait for the main
//! conversation, ordered by priority and then by arrival. Also remembers which
//! message ids it has seen and where each one is in its life. Main thread only.

const InputQueue = @This();

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

/// About as many as the ids that are remembered.
pub const max_queued_user_messages = 10_000;
pub const max_seen_uuids = 10_000;
/// Background tasks keep what does not fit and try again.
const max_queued_notifications = 1000;
/// How much background commands may report in one turn, in UTF-16 units.
const max_merged_chars = 100_000;

pub const Priority = enum(u2) { now, next, later };
pub const State = enum {
    queued,
    started,
    completed,
    cancelled,
    discarded,

    fn terminal(s: State) bool {
        return switch (s) {
            .queued, .started => false,
            .completed, .cancelled, .discarded => true,
        };
    }
};

pub const UserInput = struct {
    /// Text and image blocks.
    blocks: []const types.Block,
    /// Coordinate-scale annotations for resized images in `blocks`.
    image_metadata: []const []const u8 = &.{},
    uuid: ?[]const u8 = null,
    priority: Priority = .next,
    /// null: from the host. Others have one text block, not wrapped yet.
    origin: ?c.Item.Origin = null,
    /// false: goes into the history without asking the model.
    should_query: bool = true,
    /// Starts with "/": never joins a running turn.
    command: bool = false,
    /// Original wire `message.content` was a JSON string (not an array).
    string_content: bool = false,
    /// Why this message cannot be run; reported when its turn comes.
    problem: ?[]const u8 = null,
    /// Whether `problem` came from image validation (`IMAGE_PROCESSING_FAILED`).
    image_error: bool = false,
};

pub const Item = struct {
    arena: std.heap.ArenaAllocator,
    input: UserInput,

    pub fn destroy(i: *Item, gpa: Allocator) void {
        var arena = i.arena; // holds `i` itself
        _ = gpa;
        arena.deinit();
    }
};

pub const PushResult = enum { accepted, duplicate, full };

gpa: Allocator,
items: std.ArrayList(*Item) = .empty,
notifications: usize = 0,
/// Ids in the order they arrived. The value: a terminal state was reported.
seen: std.StringArrayHashMapUnmanaged(bool) = .empty,

pub fn init(gpa: Allocator) InputQueue {
    return .{ .gpa = gpa };
}

pub fn deinit(q: *InputQueue) void {
    for (q.items.items) |i| i.destroy(q.gpa);
    q.items.deinit(q.gpa);
    for (q.seen.keys()) |k| q.gpa.free(k);
    q.seen.deinit(q.gpa);
}

/// Copies the message. A repeated id is not queued again.
pub fn push(q: *InputQueue, m: UserInput) Allocator.Error!PushResult {
    if (m.uuid) |id| if (q.seen.contains(id)) return .duplicate;
    if (m.origin == null) {
        if (q.items.items.len - q.notifications >= max_queued_user_messages) return .full;
    } else if (q.notifications >= max_queued_notifications) return .full;
    const item = try copy(q.gpa, m);
    errdefer item.destroy(q.gpa);
    try q.items.ensureUnusedCapacity(q.gpa, 1);
    if (item.input.uuid) |id| try q.remember(id);
    q.items.appendAssumeCapacity(item);
    if (m.origin != null) q.notifications += 1;
    return .accepted;
}

fn copy(gpa: Allocator, m: UserInput) Allocator.Error!*Item {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const item = try a.create(Item);
    var out = m;
    const cloned = try (types.Message{ .role = .user, .blocks = m.blocks }).clone(a);
    out.blocks = cloned.blocks;
    if (m.image_metadata.len > 0) {
        const meta = try a.alloc([]const u8, m.image_metadata.len);
        for (meta, m.image_metadata) |*slot, text| slot.* = try a.dupe(u8, text);
        out.image_metadata = meta;
    }
    if (m.uuid) |id| out.uuid = try a.dupe(u8, id);
    if (m.problem) |text| out.problem = try a.dupe(u8, text);
    if (m.origin) |o| out.origin = try o.clone(a);
    item.* = .{ .arena = arena, .input = out };
    return item;
}

/// Implements the delivery of background results; they enter as `next`.
pub fn mainInput(q: *InputQueue) c.MainInput {
    return .{ .ptr = q, .push = pushItem };
}

fn pushItem(ptr: *anyopaque, item: c.Item) error{ OutOfMemory, Full }!void {
    const q: *InputQueue = @ptrCast(@alignCast(ptr));
    const blocks = [_]types.Block{.{ .text = .{ .text = item.text } }};
    switch (try q.push(.{ .blocks = &blocks, .origin = item.origin, .priority = if (item.origin == .cron) .later else .next })) {
        .accepted => {},
        .duplicate => unreachable, // it has no id
        .full => return error.Full,
    }
}

/// The next message for an idle session. The caller destroys it.
pub fn pop(q: *InputQueue) ?*Item {
    return q.removeAt(q.first() orelse return null);
}

fn first(q: *const InputQueue) ?usize {
    var best: ?usize = null;
    for (q.items.items, 0..) |i, at| {
        if (best == null or @backingInt(i.input.priority) < @backingInt(q.items.items[best.?].input.priority)) best = at;
    }
    return best;
}

/// The texts for the turn of `popped`, which did not come from the host. What
/// other background commands reported right behind it joins the same turn;
/// everything else gets a turn of its own.
pub fn merged(q: *InputQueue, a: Allocator, popped: *const Item) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, popped.input.blocks[0].text.text);
    if (!ofShell(&popped.input)) return out.items;
    var chars = util.utf16Len(out.items[0]);
    while (q.first()) |at| {
        const m = &q.items.items[at].input;
        if (!ofShell(m) or m.priority != popped.input.priority) break;
        const text = m.blocks[0].text.text;
        chars += util.utf16Len(text);
        if (chars > max_merged_chars) break;
        try out.append(a, try a.dupe(u8, text));
        q.removeAt(at).destroy(q.gpa);
    }
    return out.items;
}

fn ofShell(m: *const UserInput) bool {
    const o = m.origin orelse return false;
    return o == .task_notification and o.task_notification == .local_bash;
}

/// What joins the running turn: everything but `later` and commands. The
/// caller destroys the items.
pub fn drainForStep(q: *InputQueue, a: Allocator) Allocator.Error![]const *Item {
    var out: std.ArrayList(*Item) = .empty;
    try out.ensureTotalCapacity(a, q.items.items.len);
    for ([_]Priority{ .now, .next }) |priority| {
        var at: usize = 0;
        while (at < q.items.items.len) {
            const i = q.items.items[at].input;
            if (i.priority != priority or i.command or i.problem != null) at += 1 else out.appendAssumeCapacity(q.removeAt(at));
        }
    }
    return out.items;
}

pub fn hasUrgent(q: *const InputQueue) bool {
    for (q.items.items) |i| if (i.input.priority == .now) return true;
    return false;
}

/// Takes a waiting host message back.
pub fn removeByUuid(q: *InputQueue, uuid: []const u8) bool {
    for (q.items.items, 0..) |i, at| if (i.input.uuid) |id| if (std.mem.eql(u8, id, uuid)) {
        q.removeAt(at).destroy(q.gpa);
        return true;
    };
    return false;
}

/// Ids of the waiting host messages, in `a`.
pub fn uuids(q: *const InputQueue, a: Allocator) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (q.items.items) |i| if (i.input.uuid) |id| try out.append(a, try a.dupe(u8, id));
    return out.items;
}

/// Drops every host message, with or without an id. Notifications stay.
pub fn clearHost(q: *InputQueue) void {
    var at: usize = 0;
    while (at < q.items.items.len) {
        if (q.items.items[at].input.origin != null) at += 1 else q.removeAt(at).destroy(q.gpa);
    }
}

fn removeAt(q: *InputQueue, at: usize) *Item {
    const item = q.items.orderedRemove(at);
    if (item.input.origin != null) q.notifications -= 1;
    return item;
}

// ---- ids --------------------------------------------------------------------

fn remember(q: *InputQueue, uuid: []const u8) Allocator.Error!void {
    if (q.seen.count() >= max_seen_uuids) {
        const oldest = q.seen.keys()[0];
        q.seen.orderedRemoveAt(0);
        q.gpa.free(oldest);
    }
    const key = try q.gpa.dupe(u8, uuid);
    errdefer q.gpa.free(key);
    try q.seen.put(q.gpa, key, false);
}

/// Lets the host send the same id again, because nothing was kept of it.
pub fn forget(q: *InputQueue, uuid: []const u8) void {
    const e = q.seen.fetchOrderedRemove(uuid) orelse return;
    q.gpa.free(e.key);
}

/// Whether to report that `uuid` reached `state`: a terminal one only once.
pub fn mark(q: *InputQueue, uuid: []const u8, state: State) bool {
    const done = q.seen.getPtr(uuid) orelse return true;
    if (!state.terminal()) return !done.*;
    if (done.*) return false;
    done.* = true;
    return true;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn message(text: []const u8, uuid: ?[]const u8, priority: Priority) UserInput {
    const S = struct {
        var block: [1]types.Block = undefined;
    };
    S.block = .{.{ .text = .{ .text = text } }};
    return .{ .blocks = &S.block, .uuid = uuid, .priority = priority, .command = text[0] == '/' };
}

fn expectPop(q: *InputQueue, want: []const u8) !void {
    const i = q.pop() orelse return error.Empty;
    defer i.destroy(q.gpa);
    try testing.expectEqualStrings(want, i.input.blocks[0].text.text);
}

test "InputQueue: priority, then arrival" {
    var q: InputQueue = .init(testing.allocator);
    defer q.deinit();
    for ([_]UserInput{message("l", null, .later)}) |m| _ = try q.push(m);
    _ = try q.push(message("a", null, .next));
    _ = try q.push(message("b", null, .next));
    try testing.expect(!q.hasUrgent());
    _ = try q.push(message("!", null, .now));
    try testing.expect(q.hasUrgent());
    for ([_][]const u8{ "!", "a", "b", "l" }) |want| try expectPop(&q, want);
    try testing.expect(q.pop() == null);
}

test "InputQueue: what joins a running turn" {
    var q: InputQueue = .init(testing.allocator);
    defer q.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try q.push(message("l", null, .later));
    _ = try q.push(message("a", null, .next));
    _ = try q.push(message("/compact", null, .next));
    try q.mainInput().push(&q, .{ .target_agent_id = null, .text = "task", .origin = .{ .task_notification = .local_bash } });
    const got = try q.drainForStep(arena.allocator());
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("a", got[0].input.blocks[0].text.text);
    try testing.expect(got[1].input.origin.? == .task_notification);
    for (got) |i| i.destroy(q.gpa);
    try expectPop(&q, "/compact");
    try expectPop(&q, "l");
}

test "InputQueue inbox: which notifications share a turn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var q: InputQueue = .init(testing.allocator);
    defer q.deinit();
    const m = q.mainInput();
    const T = struct { text: []const u8, origin: ?c.Item.Origin };
    const bash: c.Item.Origin = .{ .task_notification = .local_bash };
    const agent: c.Item.Origin = .{ .task_notification = .local_agent };
    const long = try a.alloc(u8, max_merged_chars - 2);
    @memset(long, 'x');
    for ([_]T{
        .{ .text = "b1", .origin = bash },                           .{ .text = "b2", .origin = bash },
        .{ .text = "m1", .origin = .monitor_event },                 .{ .text = "m2", .origin = .monitor_event },
        .{ .text = "a1", .origin = agent },                          .{ .text = "a2", .origin = agent },
        .{ .text = "p", .origin = .{ .peer = .{ .name = "ann" } } }, .{ .text = "b3", .origin = bash },
        .{ .text = "hi", .origin = null },                           .{ .text = "b4", .origin = bash },
        .{ .text = "h", .origin = .hook },                           .{ .text = "b5", .origin = bash },
        .{ .text = long, .origin = bash },
        .{ .text = "é", .origin = bash },
    }) |x| if (x.origin) |o| try m.push(&q, .{ .target_agent_id = null, .text = x.text, .origin = o }) else {
        _ = try q.push(message(x.text, null, .next));
    };
    // The long one fits behind "b5" exactly, then nothing more does.
    for ([_][]const u8{ "b1\nb2", "m1", "m2", "a1", "a2", "p", "b3", "hi", "b4", "h", try std.mem.concat(a, u8, &.{ "b5\n", long }), "é" }) |want| {
        const i = q.pop().?;
        defer i.destroy(q.gpa);
        if (i.input.origin) |o| {
            if (o == .peer) try testing.expectEqualStrings("ann", o.peer.name);
            try testing.expectEqualStrings(want, try std.mem.join(a, "\n", try q.merged(a, i)));
        } else try testing.expectEqualStrings(want, i.input.blocks[0].text.text);
    }
    try testing.expect(q.pop() == null and q.notifications == 0);
}

test "InputQueue: repeated ids and their states" {
    var q: InputQueue = .init(testing.allocator);
    defer q.deinit();
    try testing.expectEqual(.accepted, try q.push(message("a", "1", .next)));
    try testing.expectEqual(.duplicate, try q.push(message("a", "1", .next)));
    try testing.expect(q.mark("1", .queued) and q.mark("1", .started));
    try testing.expect(q.removeByUuid("1") and !q.removeByUuid("1"));
    try testing.expect(q.mark("1", .cancelled) and !q.mark("1", .completed) and !q.mark("1", .started));
    try testing.expectEqual(.duplicate, try q.push(message("a", "1", .next)));
    q.forget("1");
    try testing.expectEqual(.accepted, try q.push(message("a", "1", .next)));
}

test "InputQueue: clearing keeps notifications" {
    var q: InputQueue = .init(testing.allocator);
    defer q.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try q.push(message("a", "1", .next));
    _ = try q.push(message("b", null, .later));
    try q.mainInput().push(&q, .{ .target_agent_id = null, .text = "task", .origin = .{ .task_notification = .local_bash } });
    const ids = try q.uuids(arena.allocator());
    try testing.expectEqual(1, ids.len);
    q.clearHost();
    try expectPop(&q, "task");
    try testing.expect(q.pop() == null);
}

test "InputQueue: limits" {
    var q: InputQueue = .init(testing.allocator);
    defer q.deinit();
    const m = q.mainInput();
    const note: c.Item = .{ .target_agent_id = null, .text = "t", .origin = .{ .task_notification = .local_bash } };
    for (0..max_queued_notifications) |_| try m.push(&q, note);
    try testing.expectError(error.Full, m.push(&q, note));
    // Notifications do not use up the room of the host.
    try testing.expectEqual(.accepted, try q.push(message("a", null, .next)));
    var buf: [16]u8 = undefined;
    for (0..max_seen_uuids + 1) |i| try q.remember(try std.fmt.bufPrint(&buf, "{d}", .{i}));
    try testing.expectEqual(max_seen_uuids, q.seen.count());
    try testing.expect(!q.seen.contains("0") and q.seen.contains("1"));
}
