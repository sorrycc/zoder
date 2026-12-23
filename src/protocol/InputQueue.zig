//! User messages and background notifications that wait for the main
//! conversation, ordered by priority and then by arrival. Also remembers which
//! message ids it has seen and where each one is in its life. Main thread only.

const InputQueue = @This();

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const types = @import("../model/types.zig");
const Allocator = std.mem.Allocator;

/// About as many as the ids that are remembered.
pub const max_queued_user_messages = 10_000;
pub const max_seen_uuids = 10_000;
/// Background tasks keep what does not fit and try again.
const max_queued_notifications = 1000;

pub const Priority = enum(u2) { now, next, later };
pub const Source = enum { host, task_notification, agent_message };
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
    /// Text blocks only.
    blocks: []const types.Block,
    uuid: ?[]const u8 = null,
    priority: Priority = .next,
    source: Source = .host,
    /// false: goes into the history without asking the model.
    should_query: bool = true,
    /// Starts with "/": never joins a running turn.
    command: bool = false,
    /// Why this message cannot be run; reported when its turn comes.
    problem: ?[]const u8 = null,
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
    if (m.source == .host) {
        if (q.items.items.len - q.notifications >= max_queued_user_messages) return .full;
    } else if (q.notifications >= max_queued_notifications) return .full;
    const item = try copy(q.gpa, m);
    errdefer item.destroy(q.gpa);
    try q.items.ensureUnusedCapacity(q.gpa, 1);
    if (item.input.uuid) |id| try q.remember(id);
    q.items.appendAssumeCapacity(item);
    if (m.source != .host) q.notifications += 1;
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
    if (m.uuid) |id| out.uuid = try a.dupe(u8, id);
    if (m.problem) |text| out.problem = try a.dupe(u8, text);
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
    const source: Source = if (item.origin == .task_notification) .task_notification else .agent_message;
    switch (try q.push(.{ .blocks = &blocks, .source = source })) {
        .accepted => {},
        .duplicate => unreachable, // it has no id
        .full => return error.Full,
    }
}

/// The next message for an idle session. The caller destroys it.
pub fn pop(q: *InputQueue) ?*Item {
    var best: ?usize = null;
    for (q.items.items, 0..) |i, at| {
        if (best == null or @backingInt(i.input.priority) < @backingInt(q.items.items[best.?].input.priority)) best = at;
    }
    return q.removeAt(best orelse return null);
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
        if (q.items.items[at].input.source != .host) at += 1 else q.removeAt(at).destroy(q.gpa);
    }
}

fn removeAt(q: *InputQueue, at: usize) *Item {
    const item = q.items.orderedRemove(at);
    if (item.input.source != .host) q.notifications -= 1;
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
    try q.mainInput().push(&q, .{ .target_agent_id = null, .text = "task", .origin = .task_notification });
    const got = try q.drainForStep(arena.allocator());
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("a", got[0].input.blocks[0].text.text);
    try testing.expectEqual(.task_notification, got[1].input.source);
    for (got) |i| i.destroy(q.gpa);
    try expectPop(&q, "/compact");
    try expectPop(&q, "l");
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
    try q.mainInput().push(&q, .{ .target_agent_id = null, .text = "task", .origin = .task_notification });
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
    const note: c.Item = .{ .target_agent_id = null, .text = "t", .origin = .task_notification };
    for (0..max_queued_notifications) |_| try m.push(&q, note);
    try testing.expectError(error.Full, m.push(&q, note));
    // Notifications do not use up the room of the host.
    try testing.expectEqual(.accepted, try q.push(message("a", null, .next)));
    var buf: [16]u8 = undefined;
    for (0..max_seen_uuids + 1) |i| try q.remember(try std.fmt.bufPrint(&buf, "{d}", .{i}));
    try testing.expectEqual(max_seen_uuids, q.seen.count());
    try testing.expect(!q.seen.contains("0") and q.seen.contains("1"));
}
