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
    if (i.origin == .peer) q.gpa.free(i.origin.peer);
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
    if (item.origin == .peer) copy.origin = .{ .peer = try q.gpa.dupe(u8, item.origin.peer) };
    copy.seq = q.next_seq;
    q.next_seq += 1;
    q.items.appendAssumeCapacity(copy);
}

/// Removes everything for `target`, oldest first.
pub fn take(q: *Inbox, target: []const u8, arena: Allocator) error{OutOfMemory}![]Item {
    var out: std.ArrayList(Item) = .empty;
    for (q.items.items) |i| if (std.mem.eql(u8, i.target_agent_id.?, target)) {
        var copy = i;
        copy.target_agent_id = try arena.dupe(u8, i.target_agent_id.?);
        copy.text = try arena.dupe(u8, i.text);
        if (i.origin == .peer) copy.origin = .{ .peer = try arena.dupe(u8, i.origin.peer) };
        try out.append(arena, copy);
    };
    q.purge(target);
    return out.items;
}

pub fn hasFor(q: *const Inbox, target: []const u8) bool {
    for (q.items.items) |i| if (std.mem.eql(u8, i.target_agent_id.?, target)) return true;
    return false;
}

pub fn purge(q: *Inbox, target: []const u8) void {
    var kept: usize = 0;
    for (q.items.items) |i| {
        if (std.mem.eql(u8, i.target_agent_id.?, target)) {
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
    try q.push(.{ .target_agent_id = "b", .text = "2", .origin = .{ .peer = "x" } });
    try q.push(.{ .target_agent_id = "a", .text = "3", .origin = .coordinator });
    const got = try q.take("a", arena.allocator());
    try std.testing.expectEqual(2, got.len);
    try std.testing.expectEqualStrings("3", got[1].text);
    try std.testing.expect(got[0].seq < got[1].seq and !q.hasFor("a") and q.hasFor("b"));
    while (q.items.items.len < max_items) try q.push(.{ .target_agent_id = "a", .text = "", .origin = .coordinator });
    try std.testing.expectError(error.Full, q.push(.{ .target_agent_id = "a", .text = "", .origin = .coordinator }));
}
