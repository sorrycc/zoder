//! Saves permission updates for later runs, in the settings files that QC uses
//! too. They are read back with the settings.

const std = @import("std");
const settings_edit = @import("../config/settings_edit.zig");
const util = @import("../base/util.zig");
const ids = @import("../base/ids.zig");
const c = @import("../runtime/contracts.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_file_bytes = 16 << 20;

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

pub const Sources = std.EnumSet(c.RuleSource);

/// Reads, changes and replaces the files of `sources`; like in QC, a file that
/// the settings do not come from stays as it is. Like in QC, rules that replace others
/// are only added: a host must not delete what the user wrote.
pub fn save(a: Allocator, io: Io, data: DataPaths, sources: Sources, list: []const c.PermissionUpdate) !void {
    const any = for (list) |u| {
        if (persistent(u)) |s| if (sources.contains(s)) break true;
    } else false;
    if (!any) return;
    // QC takes no lock for these files, so this is only for other runs.
    _ = try Io.Dir.cwd().createDirPathStatus(io, data.root, .fromMode(0o700));
    const lock = try Io.Dir.cwd().createFile(io, try std.fmt.allocPrint(a, "{s}/settings.lock", .{data.root}), .{ .lock = .exclusive, .truncate = false, .permissions = .fromMode(0o600) });
    defer lock.close(io);
    for ([_]c.RuleSource{ .user, .project, .local }) |source| {
        const wanted = for (list) |u| {
            if (persistent(u) == source) break true;
        } else false;
        if (!wanted or !sources.contains(source)) continue;
        const name = try data.settingsFile(a, switch (source) {
            .user => .user,
            .project => .project,
            else => .local,
        }) orelse return error.NoProject;
        try saveIn(a, io, name, source, list);
    }
}

fn saveIn(a: Allocator, io: Io, name: []const u8, source: c.RuleSource, list: []const c.PermissionUpdate) !void {
    const cwd = Io.Dir.cwd();
    // The file may be a link to where the user keeps it.
    const file = cwd.realPathFileAlloc(io, name, a) catch |e| switch (e) {
        error.FileNotFound => blk: {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            if (cwd.readLink(io, name, &buf)) |_| return error.Unreadable else |_| {}
            _ = try cwd.createDirPathStatus(io, util.dirname(name), .default_dir);
            break :blk name;
        },
        else => return e,
    };
    var mode: Io.File.Permissions = if (source == .user) .fromMode(0o600) else .default_file;
    // Starting from nothing would lose the rest of a file that is damaged.
    const old = if (cwd.readFileAlloc(io, file, a, .limited(max_file_bytes))) |text| blk: {
        mode = (try cwd.statFile(io, file, .{})).permissions;
        break :blk text;
    } else |e| switch (e) {
        error.FileNotFound => "",
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unreadable,
    };
    var text: []const u8 = old;
    for (list) |u| {
        if (persistent(u) != source) continue;
        text = switch (u) {
            .add_rules, .replace_rules => |x| try settings_edit.change(a, text, @tagName(x.behavior), x.rules, .add),
            .remove_rules => |x| try settings_edit.change(a, text, @tagName(x.behavior), x.rules, .remove),
            else => unreachable, // `persistent` returned null
        };
    }
    if (std.mem.eql(u8, text, old)) return;
    const id = ids.newUuid(io);
    const temporary = try util.tempPath(a, file, &id);
    var created = false;
    defer if (created) cwd.deleteFile(io, temporary) catch {};
    {
        const f = try cwd.createFile(io, temporary, .{ .exclusive = true, .permissions = mode });
        created = true;
        defer f.close(io);
        try f.writeStreamingAll(io, text);
        try f.sync(io);
    }
    try Io.Dir.renameAbsolute(temporary, file, io);
    created = false;
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    data: DataPaths,

    fn init() !Fixture {
        var x: Fixture = .{ .arena = .init(std.testing.allocator), .tmp = std.testing.tmpDir(.{}), .data = undefined };
        const a = x.arena.allocator();
        const root = try x.tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        const home = try std.fmt.allocPrint(a, "{s}/home", .{root});
        x.data = .{ .root = home, .project = try std.fmt.allocPrint(a, "{s}/projects/-ws", .{home}), .project_config = try std.fmt.allocPrint(a, "{s}/ws/.qoder", .{root}) };
        return x;
    }

    fn deinit(x: *Fixture) void {
        x.tmp.cleanup();
        x.arena.deinit();
    }

    fn expect(x: *Fixture, name: []const u8, want: []const u8) !void {
        try std.testing.expectEqualStrings(want, try x.tmp.dir.readFileAlloc(std.testing.io, name, x.arena.allocator(), .unlimited));
    }
};

test "permission updates: saved in the settings of their source" {
    var x: Fixture = try .init();
    defer x.deinit();
    const a = x.arena.allocator();
    const io = std.testing.io;
    try save(a, io, x.data, .full, &.{
        .{ .add_rules = .{ .rules = &.{ "Bash(a:*)", "Bash(b)" }, .behavior = .allow, .destination = .local } },
        .{ .add_rules = .{ .rules = &.{"Read(/x)"}, .behavior = .deny, .destination = .user } },
        .{ .add_rules = .{ .rules = &.{"Never"}, .behavior = .allow, .destination = .session } },
    });
    try save(a, io, x.data, .full, &.{.{ .remove_rules = .{ .rules = &.{"Bash(b)"}, .behavior = .allow, .destination = .local } }});
    try x.expect("ws/.qoder/settings.local.json", "{\n  \"permissions\": {\n    \"allow\": [\n      \"Bash(a:*)\"\n    ]\n  }\n}\n");
    try x.expect("home/settings.json", "{\n  \"permissions\": {\n    \"deny\": [\n      \"Read(/x)\"\n    ]\n  }\n}\n");
    // Not one that the settings do not come from.
    try save(a, io, x.data, .initOne(.user), &.{.{ .add_rules = .{ .rules = &.{"Bash(c)"}, .behavior = .allow, .destination = .project } }});
    try std.testing.expectError(error.FileNotFound, x.tmp.dir.statFile(io, "ws/.qoder/settings.json", .{}));
    try std.testing.expectEqual(0o600, (try x.tmp.dir.statFile(io, "home/settings.json", .{})).permissions.toMode() & 0o777);
}

test "permission updates: the rest of the file, its mode and a link to it stay" {
    var x: Fixture = try .init();
    defer x.deinit();
    const a = x.arena.allocator();
    const io = std.testing.io;
    try x.tmp.dir.createDirPath(io, "home");
    try x.tmp.dir.writeFile(io, .{ .sub_path = "real.json", .data = "{\"providers\":{}, // mine\n\"permissions\":{\"allow\":[\"A\"]}}", .flags = .{ .permissions = .fromMode(0o640) } });
    try x.tmp.dir.symLink(io, "../real.json", "home/settings.json", .{});
    try save(a, io, x.data, .full, &.{.{ .replace_rules = .{ .rules = &.{"B"}, .behavior = .allow, .destination = .user } }});
    try x.expect("real.json", "{\"providers\":{}, // mine\n\"permissions\":{\"allow\":[\"A\", \"B\"]}}");
    try std.testing.expectEqual(0o640, (try x.tmp.dir.statFile(io, "real.json", .{})).permissions.toMode() & 0o777);
    var buf: [64]u8 = undefined;
    try std.testing.expect(try x.tmp.dir.readLink(io, "home/settings.json", &buf) > 0);
}

test "permission updates: a damaged file is kept, and nothing is left behind" {
    var x: Fixture = try .init();
    defer x.deinit();
    const a = x.arena.allocator();
    const io = std.testing.io;
    const damaged = "{ \"permissions\": { \"deny\": [\"Read(/x)\"], } oops";
    try x.tmp.dir.createDirPath(io, "home");
    try x.tmp.dir.writeFile(io, .{ .sub_path = "home/settings.json", .data = damaged });
    const update = [_]c.PermissionUpdate{.{ .add_rules = .{ .rules = &.{"Bash(a)"}, .behavior = .deny, .destination = .user } }};
    try std.testing.expectError(error.Unreadable, @as(anyerror!void, save(a, io, x.data, .full, &update)));
    try x.expect("home/settings.json", damaged);
    var dir = try x.tmp.dir.openDir(io, "home", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| try std.testing.expect(!std.mem.endsWith(u8, e.name, ".tmp"));
    x.data.project_config = "";
    try std.testing.expectError(error.NoProject, @as(anyerror!void, save(a, io, x.data, .full, &.{.{ .add_rules = .{ .rules = &.{"Bash(a)"}, .behavior = .deny, .destination = .local } }})));
}
