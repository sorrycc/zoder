//! Messages waiting for child agents. What is meant for the main conversation
//! goes through `MainInput` instead. Main thread only.

const Inbox = @This();

const std = @import("std");
const c = @import("contracts.zig");
const Allocator = std.mem.Allocator;

pub const Item = c.Item;
pub const max_items = 1000;
pub const max_item_bytes = 1 << 20;

gpa: Allocator,
items: std.ArrayList(Item) = .empty,
next_seq: u64 = 1,

pub fn init(gpa: Allocator) Inbox {
    return .{ .gpa = gpa };
}

pub fn deinit(q: *Inbox) void {
    for (q.items.items) |i| q.free(i);
    q.items.deinit(q.gpa);
}

fn free(q: *Inbox, i: Item) void {
    q.gpa.free(i.target_agent_id.?);
    q.gpa.free(i.text);
    if (i.origin == .peer) i.origin.peer.free(q.gpa);
}

/// Copies the item. The caller keeps its message under `max_item_bytes`.
pub fn push(q: *Inbox, item: Item) error{ OutOfMemory, Full }!void {
    std.debug.assert(item.target_agent_id != null and item.text.len <= max_item_bytes);
    if (q.items.items.len >= max_items) return error.Full;
    try q.items.ensureUnusedCapacity(q.gpa, 1);
    var copy = item;
    copy.target_agent_id = try q.gpa.dupe(u8, item.target_agent_id.?);
    errdefer q.gpa.free(copy.target_agent_id.?);
    copy.text = try q.gpa.dupe(u8, item.text);
    errdefer q.gpa.free(copy.text);
    copy.origin = try item.origin.clone(q.gpa);
    copy.seq = q.next_seq;
    q.next_seq += 1;
    q.items.appendAssumeCapacity(copy);
}

pub const Kind = enum {
    any,
    /// Reports about background tasks.
    notices,
    /// What somebody wrote.
    messages,

    fn matches(k: Kind, i: *const Item) bool {
        const is_notice = i.origin == .task_notification or i.origin == .monitor_event;
        return switch (k) {
            .any => true,
            .notices => is_notice,
            .messages => !is_notice,
        };
    }
};

fn isFor(i: *const Item, target: []const u8, kind: Kind) bool {
    return std.mem.eql(u8, i.target_agent_id.?, target) and kind.matches(i);
}

/// Removes everything for `target`, oldest first.
pub fn take(q: *Inbox, target: []const u8, arena: Allocator) error{OutOfMemory}![]Item {
    return q.takeKind(target, .any, arena);
}

pub fn takeKind(q: *Inbox, target: []const u8, kind: Kind, arena: Allocator) error{OutOfMemory}![]Item {
    var out: std.ArrayList(Item) = .empty;
    for (q.items.items) |*i| if (isFor(i, target, kind)) {
        var copy = i.*;
        copy.target_agent_id = try arena.dupe(u8, i.target_agent_id.?);
        copy.text = try arena.dupe(u8, i.text);
        copy.origin = try i.origin.clone(arena);
        try out.append(arena, copy);
    };
    q.purgeKind(target, kind);
    return out.items;
}

pub fn hasFor(q: *const Inbox, target: []const u8) bool {
    return q.has(target, .any);
}

pub fn has(q: *const Inbox, target: []const u8, kind: Kind) bool {
    for (q.items.items) |*i| if (isFor(i, target, kind)) return true;
    return false;
}

pub fn purge(q: *Inbox, target: []const u8) void {
    q.purgeKind(target, .any);
}

pub fn purgeKind(q: *Inbox, target: []const u8, kind: Kind) void {
    var kept: usize = 0;
    for (q.items.items) |i| {
        if (isFor(&i, target, kind)) {
            q.free(i);
        } else {
            q.items.items[kept] = i;
            kept += 1;
        }
    }
    q.items.shrinkRetainingCapacity(kept);
}

test "tasks inbox: order, targets and limit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var q: Inbox = .init(std.testing.allocator);
    defer q.deinit();
    try q.push(.{ .target_agent_id = "a", .text = "1", .origin = .{ .task_notification = .local_agent } });
    try q.push(.{ .target_agent_id = "b", .text = "2", .origin = .{ .peer = .{ .name = "x", .task_id = "t", .body = "2" } } });
    try q.push(.{ .target_agent_id = "a", .text = "3", .origin = .coordinator });
    try std.testing.expect(q.has("a", .notices) and q.has("a", .messages) and !q.has("b", .notices));
    try q.push(.{ .target_agent_id = "c", .text = "4", .origin = .{ .task_notification = .local_bash } });
    try q.push(.{ .target_agent_id = "c", .text = "5", .origin = .{ .peer = .{ .name = "y" } } });
    const written = try q.takeKind("c", .messages, arena.allocator());
    try std.testing.expect(written.len == 1 and std.mem.eql(u8, written[0].origin.peer.name, "y") and q.has("c", .notices));
    q.purge("c");
    const got = try q.take("a", arena.allocator());
    try std.testing.expectEqual(2, got.len);
    try std.testing.expectEqualStrings("3", got[1].text);
    try std.testing.expect(got[0].seq < got[1].seq and !q.hasFor("a") and q.hasFor("b"));
    while (q.items.items.len < max_items) try q.push(.{ .target_agent_id = "a", .text = "", .origin = .coordinator });
    try std.testing.expectError(error.Full, q.push(.{ .target_agent_id = "a", .text = "", .origin = .coordinator }));
}
