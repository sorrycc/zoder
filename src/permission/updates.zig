//! Saves permission updates for later runs. They go to this program's own
//! directory, never into QC's settings files.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const ids = @import("../base/ids.zig");
const c = @import("../runtime/contracts.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_file_bytes = 4 << 20;

pub const Lists = std.EnumArray(c.RuleBehavior, []const []const u8);

fn file(a: Allocator, data: DataPaths, source: c.RuleSource) Allocator.Error![]const u8 {
    return data.permissions(a, if (source == .user) .user else .project);
}

/// Unreadable files count as empty.
pub fn load(a: Allocator, io: Io, data: DataPaths, source: c.RuleSource) Allocator.Error!Lists {
    var out: Lists = .initFill(&.{});
    const root = json.parseOrNull(a, util.readFile(a, io, try file(a, data, source), max_file_bytes) orelse return out) orelse return out;
    const section = json.get(root, @tagName(source)) orelse return out;
    for (std.enums.values(c.RuleBehavior)) |b| {
        var list: std.ArrayList([]const u8) = .empty;
        for (json.arr(section, @tagName(b))) |x| if (x == .string) try list.append(a, x.string);
        out.set(b, list.items);
    }
    return out;
}

/// Where `u` is stored, or null when it lives in memory only.
pub fn persistent(u: c.PermissionUpdate) ?c.RuleSource {
    const destination = switch (u) {
        .add_rules, .replace_rules, .remove_rules => |x| x.destination,
        else => return null, // modes and directories last for the session
    };
    return switch (destination) {
        .user, .project, .local => destination,
        else => null,
    };
}

/// Reads, changes and replaces the files under a lock.
pub fn save(a: Allocator, io: Io, data: DataPaths, list: []const c.PermissionUpdate) !void {
    for ([_]c.RuleSource{ .user, .project, .local }) |source| {
        const wanted = for (list) |u| {
            if (persistent(u) == source) break true;
        } else false;
        if (!wanted) continue;
        const name = try file(a, data, source);
        _ = try Io.Dir.cwd().createDirPathStatus(io, util.dirname(name), .fromMode(0o700));
        const lock = try Io.Dir.cwd().createFile(io, try std.fmt.allocPrint(a, "{s}.lock", .{name}), .{ .lock = .exclusive, .truncate = false, .permissions = .fromMode(0o600) });
        defer lock.close(io);

        var root = json.emptyObject();
        // Starting from nothing would lose the rules in a file that is damaged.
        if (Io.Dir.cwd().readFileAlloc(io, name, a, .limited(max_file_bytes))) |text| {
            if (util.trimSpace(text).len > 0) root = json.parseOrNull(a, text) orelse return error.Unreadable;
            if (root != .object) return error.Unreadable;
        } else |e| switch (e) {
            error.FileNotFound => {},
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unreadable,
        }
        var section = json.get(root, @tagName(source)) orelse json.emptyObject();
        if (section != .object) section = json.emptyObject();
        for (list) |u| {
            if (persistent(u) != source) continue;
            const x, const keep, const add = switch (u) {
                .add_rules => |x| .{ x, true, true },
                .replace_rules => |x| .{ x, false, true },
                .remove_rules => |x| .{ x, true, false },
                else => unreachable, // `persistent` returned null
            };
            var out = json.emptyArray(a);
            if (keep) for (json.arr(section, @tagName(x.behavior))) |old| {
                if (!contains(x.rules, old)) try json.push(&out, old);
            };
            if (add) for (x.rules) |r| try json.push(&out, .{ .string = r });
            try json.put(a, &section, @tagName(x.behavior), out);
        }
        try json.put(a, &root, @tagName(source), section);
        const body = try json.stringifyOpts(a, root, .{ .pretty = true });
        const id = ids.newUuid(io);
        const temporary = try util.tempPath(a, name, &id);
        var created = false;
        defer if (created) Io.Dir.cwd().deleteFile(io, temporary) catch {};
        {
            const f = try Io.Dir.cwd().createFile(io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) });
            created = true;
            defer f.close(io);
            try f.writeStreamingAll(io, body);
        }
        try Io.Dir.renameAbsolute(temporary, name, io);
        created = false;
    }
}

fn contains(list: []const []const u8, v: json.Value) bool {
    if (v != .string) return true; // drops what does not belong here
    for (list) |x| if (std.mem.eql(u8, x, v.string)) return true;
    return false;
}

test "permission updates: saved per source" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{ .root = root, .project = try std.fmt.allocPrint(a, "{s}/projects/-ws", .{root}) };
    try save(a, io, data, &.{
        .{ .add_rules = .{ .rules = &.{ "Bash(a:*)", "Bash(b)" }, .behavior = .allow, .destination = .local } },
        .{ .add_rules = .{ .rules = &.{"Read(/x)"}, .behavior = .deny, .destination = .user } },
        .{ .add_rules = .{ .rules = &.{"Never"}, .behavior = .allow, .destination = .session } },
    });
    try save(a, io, data, &.{.{ .remove_rules = .{ .rules = &.{"Bash(b)"}, .behavior = .allow, .destination = .local } }});
    const local = try load(a, io, data, .local);
    try std.testing.expectEqual(1, local.get(.allow).len);
    try std.testing.expectEqualStrings("Bash(a:*)", local.get(.allow)[0]);
    try std.testing.expectEqualStrings("Read(/x)", (try load(a, io, data, .user)).get(.deny)[0]);
    try std.testing.expectEqual(0, (try load(a, io, data, .project)).get(.allow).len);
    const mode = (try Io.Dir.cwd().statFile(io, try data.permissions(a, .project), .{})).permissions.toMode() & 0o777;
    try std.testing.expectEqual(0o600, mode);
}

test "permission updates: a damaged file is kept" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{ .root = root, .project = try std.fmt.allocPrint(a, "{s}/projects/-ws", .{root}) };
    const name = try data.permissions(a, .user);
    const update = [_]c.PermissionUpdate{.{ .add_rules = .{ .rules = &.{"Bash(a)"}, .behavior = .deny, .destination = .user } }};
    try save(a, io, data, &update);
    const damaged = "{ \"user\": { \"deny\": [\"Read(/x)\"], } oops";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = damaged });
    try std.testing.expectError(error.Unreadable, @as(anyerror!void, save(a, io, data, &update)));
    try std.testing.expectEqualStrings(damaged, util.readFile(a, io, name, max_file_bytes).?);
}

test "permission updates: long encoded project name leaves no tmp file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const repeat = @import("../test_util.zig").repeat;
    const encoded = try @import("../config/paths.zig").encodeProject(a, "/ws/" ++ repeat("abcd", 80));
    const data: DataPaths = .{ .root = root, .project = try std.fmt.allocPrint(a, "{s}/projects/{s}", .{ root, encoded }) };
    try save(a, io, data, &.{.{ .add_rules = .{ .rules = &.{"Bash(ls)"}, .behavior = .allow, .destination = .project } }});
    const perms_dir = try std.fmt.allocPrint(a, "{s}/permissions", .{root});
    var dir = try Io.Dir.cwd().openDir(io, perms_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        try std.testing.expect(!std.mem.endsWith(u8, e.name, ".tmp"));
    }
}
