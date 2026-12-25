//! File-based persistence for the session's Goal in QC's format.
//! Follows QC `packages/core/src/goal/GoalStorage.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const goal_types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Goal = goal_types.Goal;
const GoalStatus = goal_types.GoalStatus;

const max_goal_file_bytes = 4 << 20;

pub const GoalStorage = struct {
    gpa: Allocator,
    io: Io,
    /// `<project>/goals/<sanitized_session_id>.json`, or null for in-memory only.
    file_path: ?[]const u8,
    cache_arena: std.heap.ArenaAllocator,
    loaded: bool = false,
    cached: ?Goal = null,
    seq: u64 = 0,

    pub fn init(gpa: Allocator, io: Io, file_path: ?[]const u8) Allocator.Error!GoalStorage {
        const owned = if (file_path) |p| try gpa.dupe(u8, p) else null;
        return .{
            .gpa = gpa,
            .io = io,
            .file_path = owned,
            .cache_arena = .init(gpa),
        };
    }

    pub fn deinit(s: *GoalStorage) void {
        if (s.file_path) |p| s.gpa.free(p);
        s.cache_arena.deinit();
    }

    pub fn load(s: *GoalStorage, fresh: bool) ?Goal {
        if (!fresh and s.loaded) return s.cached;
        const path = s.file_path orelse {
            s.loaded = true;
            return s.cached;
        };
        s.loaded = true;
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        const raw = util.readFile(scratch.allocator(), s.io, path, max_goal_file_bytes) orelse {
            s.clearCache();
            return null;
        };
        const parsed = parseGoalJson(scratch.allocator(), raw) orelse {
            s.clearCache();
            return null;
        };
        s.setCache(parsed) catch {
            s.clearCache();
            return null;
        };
        return s.cached;
    }

    pub fn save(s: *GoalStorage, goal: Goal) void {
        s.loaded = true;
        s.setCache(goal) catch return;
        const path = s.file_path orelse return;
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const text = formatGoalJson(a, s.cached.?) catch return;
        writeAtomic(s.io, a, path, text, &s.seq);
    }

    pub fn delete(s: *GoalStorage) void {
        s.loaded = true;
        s.clearCache();
        const path = s.file_path orelse return;
        Io.Dir.cwd().deleteFile(s.io, path) catch {};
    }

    fn clearCache(s: *GoalStorage) void {
        s.cached = null;
        _ = s.cache_arena.reset(.retain_capacity);
    }

    fn setCache(s: *GoalStorage, goal: Goal) Allocator.Error!void {
        var next: std.heap.ArenaAllocator = .init(s.gpa);
        errdefer next.deinit();
        const cloned = try goal.clone(next.allocator());
        s.cache_arena.deinit();
        s.cache_arena = next;
        s.cached = cloned;
    }
};

fn writeAtomic(io: Io, a: Allocator, path: []const u8, content: []const u8, seq: *u64) void {
    const dir = util.dirname(path);
    if (dir.len > 0) Io.Dir.cwd().createDirPath(io, dir) catch return;
    seq.* += 1;
    var tag_buf: [64]u8 = undefined;
    const tag = std.fmt.bufPrint(&tag_buf, "{d}.{d}.{d}", .{ std.c.getpid(), Io.Clock.real.now(io).toMilliseconds(), seq.* }) catch "0";
    const tmp = util.tempPath(a, path, tag) catch return;
    const f = Io.Dir.cwd().createFile(io, tmp, .{ .truncate = true }) catch return;
    f.writeStreamingAll(io, content) catch {
        f.close(io);
        Io.Dir.cwd().deleteFile(io, tmp) catch {};
        return;
    };
    f.close(io);
    Io.Dir.rename(Io.Dir.cwd(), tmp, Io.Dir.cwd(), path, io) catch {
        Io.Dir.cwd().deleteFile(io, tmp) catch {};
    };
}

pub fn parseGoalJson(a: Allocator, raw: []const u8) ?Goal {
    const v = json.parseOrNull(a, raw) orelse return null;
    if (v != .object) return null;
    const id = json.str(v, "id");
    const objective = json.str(v, "objective");
    const status = GoalStatus.fromWire(json.str(v, "status")) orelse return null;
    if (id.len == 0 or objective.len == 0) return null;

    const max_turns: ?i64 = if (json.get(v, "maxTurns")) |mt| switch (mt) {
        .integer => |n| n,
        .float => |f| blk: {
            const bound = @as(f64, @floatFromInt(goal_types.max_safe_integer));
            if (std.math.isFinite(f) and f == @trunc(f) and f >= -bound and f <= bound) break :blk @intFromFloat(f);
            break :blk null;
        },
        else => null,
    } else null;
    const raw_turns = json.int(v, "turnsUsed");
    const turns_used: u64 = if (raw_turns >= 0) @intCast(raw_turns) else 0;
    const raw_time = json.int(v, "timeUsedSeconds");
    const time_used: u64 = if (raw_time >= 0) @intCast(raw_time) else 0;
    const created_at: i64 = json.int(v, "createdAt");
    const updated_at: i64 = json.int(v, "updatedAt");
    const plan_was_active: ?bool = if (json.get(v, "planWasActive")) |p| (if (p == .bool) p.bool else null) else null;
    const credits_budget: ?f64 = if (json.get(v, "creditsBudget")) |cb| switch (cb) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    } else null;
    const credits_used: ?f64 = if (json.get(v, "creditsUsed")) |cu| switch (cu) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    } else null;
    const custom_context: ?json.Value = if (json.get(v, "customContext")) |cc| (if (cc == .object) cc else null) else null;

    return .{
        .id = id,
        .objective = objective,
        .status = status,
        .max_turns = max_turns,
        .turns_used = turns_used,
        .time_used_seconds = time_used,
        .created_at = created_at,
        .updated_at = updated_at,
        .plan_was_active = plan_was_active,
        .credits_budget = credits_budget,
        .credits_used = credits_used,
        .custom_context = custom_context,
    };
}

pub fn formatGoalJson(a: Allocator, g: Goal) Allocator.Error![]const u8 {
    var obj = json.emptyObject();
    try json.put(a, &obj, "id", .{ .string = g.id });
    try json.put(a, &obj, "objective", .{ .string = g.objective });
    try json.put(a, &obj, "status", .{ .string = g.status.wireName() });
    if (g.max_turns) |mt| try json.put(a, &obj, "maxTurns", .{ .integer = mt });
    try json.put(a, &obj, "turnsUsed", .{ .integer = @intCast(g.turns_used) });
    try json.put(a, &obj, "timeUsedSeconds", .{ .integer = @intCast(g.time_used_seconds) });
    if (g.credits_budget) |cb| try json.put(a, &obj, "creditsBudget", .{ .float = cb });
    if (g.credits_used) |cu| {
        if (cu == @trunc(cu) and cu >= 0 and cu <= @as(f64, @floatFromInt(goal_types.max_safe_integer))) {
            try json.put(a, &obj, "creditsUsed", .{ .integer = @intFromFloat(cu) });
        } else {
            try json.put(a, &obj, "creditsUsed", .{ .float = cu });
        }
    }
    try json.put(a, &obj, "createdAt", .{ .integer = g.created_at });
    try json.put(a, &obj, "updatedAt", .{ .integer = g.updated_at });
    if (g.plan_was_active) |p| try json.put(a, &obj, "planWasActive", .{ .bool = p });
    if (g.custom_context) |cc| try json.put(a, &obj, "customContext", cc);
    return json.stringifyOpts(a, obj, .{ .sort_keys = false, .pretty = true });
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "goal storage: save, load, refresh, delete, and QC field round-trip" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "goals", "session-1.json" });

    var s = try GoalStorage.init(testing.allocator, testing.io, path);
    defer s.deinit();
    try testing.expect(s.load(false) == null);

    var cc = json.emptyObject();
    try json.put(a, &cc, "tenant", .{ .string = "t1" });
    s.save(.{
        .id = "1700000000000-abcdef",
        .objective = "Finish feature",
        .status = .active,
        .max_turns = 25,
        .turns_used = 3,
        .time_used_seconds = 12,
        .created_at = 1700000000000,
        .updated_at = 1700000012000,
        .plan_was_active = true,
        .credits_budget = 5.5,
        .credits_used = 1.0,
        .custom_context = cc,
    });

    var s2 = try GoalStorage.init(testing.allocator, testing.io, path);
    defer s2.deinit();
    const loaded = s2.load(true).?;
    try testing.expectEqualStrings("1700000000000-abcdef", loaded.id);
    try testing.expectEqualStrings("Finish feature", loaded.objective);
    try testing.expectEqual(GoalStatus.active, loaded.status);
    try testing.expectEqual(@as(?i64, 25), loaded.max_turns);
    try testing.expectEqual(@as(u64, 3), loaded.turns_used);
    try testing.expectEqual(@as(u64, 12), loaded.time_used_seconds);
    try testing.expectEqual(@as(?bool, true), loaded.plan_was_active);
    try testing.expectEqual(@as(?f64, 5.5), loaded.credits_budget);
    try testing.expectEqual(@as(?f64, 1.0), loaded.credits_used);
    try testing.expectEqualStrings("t1", json.str(loaded.custom_context.?, "tenant"));

    // Corrupt file behaves as absent.
    try util.writeFile(testing.io, path, "{bad json");
    try testing.expect(s2.load(true) == null);

    // Out-of-range float maxTurns does not panic and parses as absent.
    const huge = parseGoalJson(a, "{\"id\":\"1-a\",\"objective\":\"x\",\"status\":\"active\",\"maxTurns\":1e20}").?;
    try testing.expectEqual(@as(?i64, null), huge.max_turns);
    const neg_huge = parseGoalJson(a, "{\"id\":\"1-a\",\"objective\":\"x\",\"status\":\"active\",\"maxTurns\":-1e20}").?;
    try testing.expectEqual(@as(?i64, null), neg_huge.max_turns);

    // Delete removes file and clears cache.
    s.delete();
    try testing.expect(!util.exists(testing.io, path));
    try testing.expect(s.load(true) == null);

    // In-memory-only mode works without writing to disk.
    var mem = try GoalStorage.init(testing.allocator, testing.io, null);
    defer mem.deinit();
    mem.save(.{ .id = "1-aaaaaa", .objective = "mem", .status = .active });
    try testing.expectEqualStrings("mem", mem.load(true).?.objective);
    mem.delete();
    try testing.expect(mem.load(true) == null);
}
