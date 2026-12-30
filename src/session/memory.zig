//! A session log that lives in memory. `store.zig` adds the file.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const recovery = @import("../runtime/recovery.zig");
const ids = @import("../base/ids.zig");
const Allocator = std.mem.Allocator;

pub const MemoryLog = struct {
    rt: *c.Runtime,
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(c.Entry) = .empty,

    pub fn init(rt: *c.Runtime) MemoryLog {
        return .{ .rt = rt, .arena = .init(rt.gpa) };
    }

    pub fn deinit(m: *MemoryLog) void {
        m.arena.deinit();
    }

    pub fn log(m: *MemoryLog) c.SessionLog {
        return .{ .ptr = m, .vtable = &.{ .append = append, .barrier = barrier, .messages = messages, .messages_for = messagesFor, .tip = tip } };
    }

    fn cast(ptr: *anyopaque) *MemoryLog {
        return @ptrCast(@alignCast(ptr));
    }

    fn append(ptr: *anyopaque, e: c.Entry) c.SessionLog.Error!void {
        const m = cast(ptr);
        const a = m.arena.allocator();
        var copy = e;
        copy.message = try e.message.clone(a);
        if (e.meta.request_id) |s| copy.meta.request_id = try a.dupe(u8, s);
        if (e.meta.model) |s| copy.meta.model = try a.dupe(u8, s);
        // Only the file needs these; the caller's memory goes away.
        copy.meta.structured = &.{};
        copy.meta.boundary = null;
        copy.meta.message_id = null;
        try m.entries.append(a, copy);
    }

    fn barrier(ptr: *anyopaque, cont: c.Runtime.Cont) void {
        cast(ptr).rt.complete(cont, .{});
    }

    fn messages(ptr: *anyopaque, a: Allocator, leaf: ?c.Uuid) c.SessionLog.Error![]const c.Message {
        return messagesFor(ptr, a, leaf, .{});
    }

    fn messagesFor(ptr: *anyopaque, a: Allocator, leaf: ?c.Uuid, r: c.RequestRecovery) c.SessionLog.Error![]const c.Message {
        const m = cast(ptr);
        var out: std.ArrayList(c.Message) = .empty;
        var next = leaf orelse tip(ptr);
        var strip_images = false;
        // Parents always come first, so one pass from the end is enough.
        var i = m.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = &m.entries.items[i];
            const want = next orelse break;
            if (!std.mem.eql(u8, &e.uuid, &want)) continue;
            if (r.strip_images_through) |through| if (std.mem.eql(u8, &e.uuid, &through)) {
                strip_images = true;
            };
            if (e.meta.kind != .compact_boundary and e.meta.kind != .link_anchor) {
                try out.append(a, try recovery.applyToMessage(a, e.message, strip_images));
            }
            next = e.parent;
        }
        std.mem.reverse(c.Message, out.items);
        return out.items;
    }

    fn tip(ptr: *anyopaque) ?c.Uuid {
        const m = cast(ptr);
        return if (m.entries.items.len > 0) m.entries.items[m.entries.items.len - 1].uuid else null;
    }
};

test "frames memory log: branches and barrier" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var m: MemoryLog = .init(t.rt);
    defer m.deinit();
    const log = m.log();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var uuids: [3]c.Uuid = undefined;
    for (&uuids) |*u| u.* = ids.newUuid(t.rt.io);
    const texts = [_][]const u8{ "a", "b", "c" };
    const parents = [_]?c.Uuid{ null, uuids[0], uuids[0] };
    for (uuids, texts, parents) |u, s, p| {
        const blocks = [_]c.Block{.{ .text = .{ .text = s } }};
        try log.vtable.append(log.ptr, .{ .uuid = u, .parent = p, .timestamp_ms = 0, .message = .{ .role = .user, .blocks = &blocks } });
    }
    const latest = try log.vtable.messages(log.ptr, arena.allocator(), null);
    try std.testing.expectEqual(2, latest.len);
    try std.testing.expectEqualStrings("c", latest[1].blocks[0].text.text);
    const other = try log.vtable.messages(log.ptr, arena.allocator(), uuids[1]);
    try std.testing.expectEqualStrings("b", other[1].blocks[0].text.text);

    var done = false;
    log.vtable.barrier(log.ptr, .{ .ctx = &done, .func = struct {
        fn on(ctx: ?*anyopaque, _: *c.Runtime, _: c.Runtime.Result) void {
            @as(*bool, @ptrCast(ctx.?)).* = true;
        }
    }.on });
    try std.testing.expect(!done);
    t.rt.pumpUntil(&done);
}
