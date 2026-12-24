//! Layered settings: defaults, user, project, local, `--settings`.

const std = @import("std");
const json = @import("../base/json.zig");
const jsonc = @import("../base/jsonc.zig");
const util = @import("../base/util.zig");
const env_mod = @import("env.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = json.Value;
const path = std.fs.path;

const max_file_bytes = 16 << 20;

pub const Source = enum { user, project, local };
pub const Layer = enum { defaults, user, project, local, flag };

pub const Settings = struct {
    /// With environment variables expanded, except in `hooks`.
    merged: Value,
    /// As written in each file, before environment expansion.
    layers: std.EnumArray(Layer, Value),
    /// The same, with environment variables expanded like in `merged`.
    expanded: std.EnumArray(Layer, Value) = .initFill(json.emptyObject()),
    /// File path (or `"--settings"` for inline flag JSON) for each loaded layer.
    layer_files: std.EnumArray(Layer, ?[]const u8) = .initFill(null),
    warnings: []const []const u8,

    pub fn get(s: Settings, keys: []const []const u8) ?Value {
        return lookup(s.merged, keys);
    }

    /// The highest layer that defines `keys`.
    pub fn origin(s: Settings, keys: []const []const u8) ?Layer {
        var i = std.enums.values(Layer).len;
        while (i > 0) {
            i -= 1;
            const layer = std.enums.values(Layer)[i];
            if (lookup(s.layers.get(layer), keys) != null) return layer;
        }
        return null;
    }

    pub fn string(s: Settings, keys: []const []const u8) ?[]const u8 {
        return json.asStr(s.get(keys) orelse return null);
    }

    /// The environment variables that hold the keys of providers. Commands that
    /// the agent runs must not see them.
    pub fn secretNames(s: Settings, arena: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for ([_]Layer{ .user, .flag }) |layer| {
            const block = json.get(s.layers.get(layer), "providers") orelse continue;
            if (block != .object) continue;
            for (block.object.values()) |p| {
                if (json.str(p, "envKey").len > 0) try out.append(arena, json.str(p, "envKey"));
                try variables(arena, json.str(p, "apiKey"), &out);
                const headers = json.get(p, "headers") orelse continue;
                if (headers == .object) for (headers.object.values()) |h| if (h == .string) try variables(arena, h.string, &out);
            }
        }
        return out.items;
    }
};

fn variables(arena: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, text, i, '$')) |at| {
        const ref = env_mod.reference(text[at..]);
        if (ref) |r| try out.append(arena, r.name);
        i = at + if (ref) |r| r.len else 1;
    }
}

pub const LoadOptions = struct {
    user_root: []const u8,
    /// `<cwd>/.qoder`
    project_dir: []const u8,
    cwd: []const u8,
    home: []const u8,
    /// null loads every source.
    sources: ?[]const Source = null,
    /// Value of `--settings`: inline JSON or a path relative to `process_cwd`.
    flag: ?[]const u8 = null,
    process_cwd: []const u8,
    env: *const std.process.Environ.Map,
    /// Receives the text to print when `load` returns `error.InvalidFlag`.
    diagnostic: *[]const u8,
};

pub const LoadError = error{ OutOfMemory, InvalidFlag };

pub fn load(arena: Allocator, io: Io, opts: LoadOptions) LoadError!Settings {
    var warnings: std.ArrayList([]const u8) = .empty;
    var layers: std.EnumArray(Layer, Value) = .initFill(json.emptyObject());
    var layer_files: std.EnumArray(Layer, ?[]const u8) = .initFill(null);
    layers.set(.defaults, try defaults(arena));

    const user_file = try path.join(arena, &.{ opts.user_root, "settings.json" });
    if (enabled(opts, .user)) {
        layer_files.set(.user, user_file);
        layers.set(.user, try readLayer(arena, io, user_file, &warnings));
    }
    // In the home directory the project files are the user's own.
    const project_file = try path.join(arena, &.{ opts.project_dir, "settings.json" });
    if (!try ownsProject(arena, io, .{ .cwd = opts.cwd, .home = opts.home, .project_dir = opts.project_dir, .user_root = opts.user_root })) {
        if (enabled(opts, .project)) {
            layer_files.set(.project, project_file);
            layers.set(.project, try readLayer(arena, io, project_file, &warnings));
        }
        if (enabled(opts, .local)) {
            const local = try path.join(arena, &.{ opts.project_dir, "settings.local.json" });
            layer_files.set(.local, local);
            layers.set(.local, try readLayer(arena, io, local, &warnings));
        }
    }
    if (opts.flag) |f| {
        var flag_source: ?[]const u8 = null;
        layers.set(.flag, try readFlag(arena, io, f, opts, &flag_source));
        layer_files.set(.flag, flag_source);
    }

    var out: Settings = .{ .merged = json.emptyObject(), .layers = layers, .layer_files = layer_files, .warnings = warnings.items };
    // A project must not be able to pass the keys of providers on.
    var project_env = try opts.env.clone(arena);
    for (try out.secretNames(arena)) |name| _ = project_env.swapRemove(name);
    for (std.enums.values(Layer)) |l| {
        const env = if (l == .project or l == .local) &project_env else opts.env;
        out.expanded.set(l, try expandLayer(arena, env, layers.get(l)));
        try mergeInto(arena, &out.merged, out.expanded.get(l), "");
    }
    return out;
}

pub const Directories = struct { cwd: []const u8, home: []const u8, project_dir: []const u8, user_root: []const u8 };

/// Whether the project directory is the one of the user, as in the home
/// directory.
pub fn ownsProject(arena: Allocator, io: Io, opts: Directories) Allocator.Error!bool {
    return try util.samePath(arena, io, opts.cwd, opts.home) or try util.samePath(arena, io, opts.project_dir, opts.user_root);
}

/// Hooks expand their variables themselves.
fn expandLayer(arena: Allocator, env: *const std.process.Environ.Map, layer: Value) Allocator.Error!Value {
    var out = json.emptyObject();
    var it = layer.object.iterator();
    while (it.next()) |e| {
        const raw = std.mem.eql(u8, e.key_ptr.*, "hooks");
        try out.object.put(arena, e.key_ptr.*, if (raw) e.value_ptr.* else try env_mod.expandValue(arena, env, e.value_ptr.*));
    }
    return out;
}

fn enabled(opts: LoadOptions, source: Source) bool {
    const list = opts.sources orelse return true;
    return std.mem.findScalar(Source, list, source) != null;
}

fn readLayer(arena: Allocator, io: Io, file: []const u8, warnings: *std.ArrayList([]const u8)) Allocator.Error!Value {
    const text = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(max_file_bytes)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => return json.emptyObject(),
        else => {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "Cannot read settings file {s}: {s}", .{ file, @errorName(e) }));
            return json.emptyObject();
        },
    };
    if (util.trimSpace(text).len == 0) return json.emptyObject();
    const v = json.parse(arena, try jsonc.strip(arena, text)) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try warnings.append(arena, try std.fmt.allocPrint(arena, "Ignoring invalid settings file {s}: {s}", .{ file, @errorName(e) }));
        return json.emptyObject();
    };
    if (v == .object) return v;
    try warnings.append(arena, try std.fmt.allocPrint(arena, "Ignoring settings file {s}: not a JSON object", .{file}));
    return json.emptyObject();
}

fn readFlag(arena: Allocator, io: Io, flag: []const u8, opts: LoadOptions, source_out: *?[]const u8) LoadError!Value {
    const trimmed = util.trimSpace(flag);
    const inline_json = trimmed.len > 1 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}';
    const text = if (inline_json) blk: {
        source_out.* = "--settings";
        break :blk trimmed;
    } else blk: {
        const file = try path.resolve(arena, &.{ opts.process_cwd, flag });
        source_out.* = file;
        break :blk Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(max_file_bytes)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => return failFlag(arena, opts, "Error: Settings file not found: {s}", .{file}),
            else => return failFlag(arena, opts, "Error: Cannot read settings file {s}: {s}", .{ file, @errorName(e) }),
        };
    };
    const v = json.parse(arena, try jsonc.strip(arena, text)) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return failFlag(arena, opts, "Error: Invalid JSON provided to --settings: {s}", .{@errorName(e)});
    };
    if (v != .object) return failFlag(arena, opts, "Error: --settings JSON must be an object literal", .{});
    return v;
}

fn failFlag(arena: Allocator, opts: LoadOptions, comptime fmt: []const u8, args: anytype) LoadError {
    opts.diagnostic.* = try std.fmt.allocPrint(arena, fmt, args);
    return error.InvalidFlag;
}

fn defaults(arena: Allocator) Allocator.Error!Value {
    return json.object(arena, .{
        .output = .{ .format = "text" },
    });
}

fn lookup(root: Value, keys: []const []const u8) ?Value {
    var v = root;
    for (keys) |k| v = json.get(v, k) orelse return null;
    return v;
}

// ---- merging ----------------------------------------------------------------

/// How a field combines with the layer below. Everything else merges objects
/// deeply and replaces other values. Later phases add their fields here.
const Strategy = enum { shallow_merge, union_list };
const strategies: std.StaticStringMap(Strategy) = .initComptime(.{
    .{ "mcpServers", .shallow_merge },
    .{ "enabledPlugins", .shallow_merge },
    .{ "extraKnownMarketplaces", .shallow_merge },
    .{ "skillOverrides", .shallow_merge },
    .{ "providers", .shallow_merge },
    .{ "blockedMarketplaces", .union_list },
    .{ "skills.disabled", .union_list },
    .{ "tools.exclude", .union_list },
    .{ "mcp.enabledProjectMcpServers", .union_list },
    .{ "mcp.disabledProjectMcpServers", .union_list },
    .{ "allowedHttpHookUrls", .union_list },
});

fn hasUnionDescendant(field: []const u8) bool {
    for (strategies.keys(), strategies.values()) |k, s| {
        if (s == .union_list and k.len > field.len and std.mem.startsWith(u8, k, field) and k[field.len] == '.') return true;
    }
    return false;
}

fn skippedKey(key: []const u8) bool {
    for ([_][]const u8{ "__proto__", "constructor", "prototype" }) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

fn mergeInto(arena: Allocator, target: *Value, source: Value, prefix: []const u8) Allocator.Error!void {
    var it = source.object.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const value = e.value_ptr.*;
        if (skippedKey(key)) continue;
        const field = if (prefix.len == 0) key else try std.fmt.allocPrint(arena, "{s}.{s}", .{ prefix, key });
        const previous = target.object.get(key);
        const strategy = strategies.get(field);
        const preserve_parent = previous != null and previous.? == .object and hasUnionDescendant(field);
        if (strategy == .union_list and value != .array) continue;
        const next: Value = switch (value) {
            .object => |o| blk: {
                var merged = if (previous != null and previous.? == .object) previous.? else json.emptyObject();
                if (strategy == .shallow_merge) {
                    var names = o.iterator();
                    while (names.next()) |n| {
                        if (!skippedKey(n.key_ptr.*)) try merged.object.put(arena, n.key_ptr.*, try json.clone(arena, n.value_ptr.*));
                    }
                } else try mergeInto(arena, &merged, value, field);
                break :blk merged;
            },
            .array => |xs| blk: {
                if (preserve_parent) break :blk previous.?;
                if (strategy != .union_list) break :blk try json.clone(arena, value);
                var merged = json.emptyArray(arena);
                if (previous != null and previous.? == .array) {
                    for (previous.?.array.items) |x| if (x == .string and !contains(merged.array.items, x)) try merged.array.append(x);
                }
                for (xs.items) |x| if (x == .string and !contains(merged.array.items, x)) try merged.array.append(try json.clone(arena, x));
                break :blk merged;
            },
            else => if (preserve_parent) previous.? else value,
        };
        try target.object.put(arena, key, next);
    }
}

fn contains(list: []const Value, v: Value) bool {
    const s = json.asStr(v) orelse return false;
    for (list) |x| if (json.asStr(x)) |t| if (std.mem.eql(u8, s, t)) return true;
    return false;
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    diagnostic: []const u8 = "",
    env: ?std.process.Environ.Map = null,
    home: []const u8 = "home",

    fn init() !Fixture {
        var f: Fixture = .{ .arena = .init(std.testing.allocator), .tmp = std.testing.tmpDir(.{}), .root = undefined };
        f.root = try f.tmp.dir.realPathFileAlloc(std.testing.io, ".", f.arena.allocator());
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn write(f: *Fixture, name: []const u8, data: []const u8) !void {
        try util.writeFile(std.testing.io, try path.join(f.arena.allocator(), &.{ f.root, name }), data);
    }

    fn load(f: *Fixture, sources: ?[]const Source, flag: ?[]const u8) LoadError!Settings {
        const a = f.arena.allocator();
        const env = f.env orelse std.process.Environ.Map.init(a);
        return settingsLoad(a, std.testing.io, .{
            .user_root = try path.join(a, &.{ f.root, f.home, ".qoder" }),
            .project_dir = try path.join(a, &.{ f.root, "ws/.qoder" }),
            .cwd = try path.join(a, &.{ f.root, "ws" }),
            .home = try path.join(a, &.{ f.root, f.home }),
            .sources = sources,
            .flag = flag,
            .process_cwd = f.root,
            .env = &env,
            .diagnostic = &f.diagnostic,
        });
    }
};
const settingsLoad = load;

test "settings: five layers in order, with comments and BOM" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("home/.qoder/settings.json", "\xEF\xBB\xBF{\"model\":{\"name\":\"u\"},\"a\":{\"x\":1,\"y\":\"http://h\"}, // c\n\"l\":[1,2]}");
    try f.write("ws/.qoder/settings.json", "{\"model\":{\"name\":\"p\"},\"a\":{\"x\":2},\"l\":[3],}");
    try f.write("ws/.qoder/settings.local.json", "{\"model\":{\"name\":\"l\"},\"__proto__\":{\"z\":1}}");
    const name: []const []const u8 = &.{ "model", "name" };

    const all = try f.load(null, "{\"model\":{\"name\":\"f\"}}");
    try std.testing.expectEqualStrings("f", all.string(name).?);
    try std.testing.expectEqual(Layer.flag, all.origin(name).?);
    try std.testing.expectEqual(2, json.int(all.get(&.{"a"}).?, "x"));
    try std.testing.expectEqualStrings("http://h", all.string(&.{ "a", "y" }).?);
    try std.testing.expectEqual(1, all.get(&.{"l"}).?.array.items.len);
    try std.testing.expect(all.get(&.{"__proto__"}) == null);
    try std.testing.expectEqualStrings("text", all.string(&.{ "output", "format" }).?);
    try std.testing.expectEqual(Layer.defaults, all.origin(&.{ "output", "format" }).?);
    try std.testing.expectEqual(0, all.warnings.len);

    try std.testing.expectEqualStrings("l", (try f.load(null, null)).string(name).?);
    try std.testing.expectEqualStrings("p", (try f.load(&.{ .user, .project }, null)).string(name).?);
    try std.testing.expectEqualStrings("u", (try f.load(&.{.user}, null)).string(name).?);
    try std.testing.expectEqualStrings("f", (try f.load(&.{}, "{\"model\":{\"name\":\"f\"}}")).string(name).?);
}

test "settings: merge strategies" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("home/.qoder/settings.json", "{\"providers\":{\"a\":{\"x\":1,\"y\":1},\"b\":{}},\"skills\":{\"disabled\":[\"s\",\"t\"]}}");
    try f.write("ws/.qoder/settings.json", "{\"providers\":{\"a\":{\"x\":2}},\"skills\":{\"disabled\":[\"t\",\"u\"]}}");
    const s = try f.load(null, null);
    try std.testing.expect(json.get(s.get(&.{ "providers", "a" }).?, "y") == null);
    try std.testing.expect(s.get(&.{ "providers", "b" }) != null);
    try std.testing.expectEqual(3, s.get(&.{ "skills", "disabled" }).?.array.items.len);
}

test "settings: damaged files warn, a damaged flag fails" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("home/.qoder/settings.json", "{bad");
    const s = try f.load(null, null);
    try std.testing.expectEqual(1, s.warnings.len);
    try std.testing.expectError(error.InvalidFlag, f.load(null, "{bad}"));
    try std.testing.expect(std.mem.startsWith(u8, f.diagnostic, "Error: Invalid JSON provided to --settings: "));
    try std.testing.expectError(error.InvalidFlag, f.load(null, "missing.json"));
    try std.testing.expect(std.mem.endsWith(u8, f.diagnostic, "/missing.json"));
}

test "settings: variables are expanded, but projects do not see provider keys" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.env = std.process.Environ.Map.init(f.arena.allocator());
    try f.env.?.put("NAME", "n");
    try f.env.?.put("MYKEY", "secret");
    try f.write("home/.qoder/settings.json", "{\"providers\":{\"p\":{\"apiKey\":\"${MYKEY}\"}},\"model\":{\"name\":\"p/${NAME}\"},\"env\":{\"A\":\"$MYKEY\"},\"hooks\":{\"x\":\"$NAME\"}}");
    try f.write("ws/.qoder/settings.json", "{\"env\":{\"B\":\"$MYKEY\",\"C\":\"$NAME\"}}");
    const s = try f.load(null, null);
    try std.testing.expectEqualStrings("p/n", s.string(&.{ "model", "name" }).?);
    try std.testing.expectEqualStrings("secret", s.string(&.{ "env", "A" }).?);
    try std.testing.expectEqualStrings("$MYKEY", s.string(&.{ "env", "B" }).?);
    try std.testing.expectEqualStrings("n", s.string(&.{ "env", "C" }).?);
    try std.testing.expectEqualStrings("$NAME", s.string(&.{ "hooks", "x" }).?);
    try std.testing.expectEqualStrings("p/${NAME}", json.str(json.get(s.layers.get(.user), "model").?, "name"));
}

test "settings: the home directory is recognized through a link" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("ws/.qoder/settings.json", "{\"a\":1}");
    try f.tmp.dir.symLink(std.testing.io, "ws", "link", .{});
    f.home = "link";
    const s = try f.load(null, null);
    try std.testing.expectEqual(Layer.user, s.origin(&.{"a"}).?);
}

test "settings: tools.exclude unions across layers and resists empty or invalid overrides" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("home/.qoder/settings.json", "{\"tools\":{\"exclude\":[\"Bash\"]}}");
    try f.write("ws/.qoder/settings.json", "{\"tools\":{\"exclude\":[\"Write\",\"Bash\"]}}");
    try f.write("ws/.qoder/settings.local.json", "{\"tools\":{\"exclude\":[]}}");
    const s = try f.load(null, "{\"tools\":{\"exclude\":[\"Glob\"]}}");
    const list = s.get(&.{ "tools", "exclude" }).?.array.items;
    try std.testing.expectEqual(3, list.len);
    try std.testing.expectEqualStrings("Bash", list[0].string);
    try std.testing.expectEqualStrings("Write", list[1].string);
    try std.testing.expectEqualStrings("Glob", list[2].string);

    // A higher layer with null or a non-array must not erase a lower layer's exclusions.
    try f.write("ws/.qoder/settings.json", "{\"tools\":{\"exclude\":null}}");
    try f.write("ws/.qoder/settings.local.json", "{\"tools\":{\"exclude\":\"Write\"}}");
    const s2 = try f.load(null, "{\"tools\":{\"exclude\":{}}}");
    const list2 = s2.get(&.{ "tools", "exclude" }).?.array.items;
    try std.testing.expectEqual(1, list2.len);
    try std.testing.expectEqualStrings("Bash", list2[0].string);

    // Replacing the whole `tools` object with null or a non-object must not erase lower-layer exclusions either.
    try f.write("ws/.qoder/settings.json", "{\"tools\":null}");
    try f.write("ws/.qoder/settings.local.json", "{\"tools\":\"none\"}");
    const s3 = try f.load(null, "{\"tools\":[]}");
    const list3 = s3.get(&.{ "tools", "exclude" }).?.array.items;
    try std.testing.expectEqual(1, list3.len);
    try std.testing.expectEqualStrings("Bash", list3[0].string);
}

test "settings: layer_files records file paths and inline --settings" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("home/.qoder/settings.json", "{}");
    try f.write("ws/.qoder/settings.json", "{}");
    try f.write("ws/.qoder/settings.local.json", "{}");
    try f.write("flag.json", "{}");

    const with_inline = try f.load(null, "{}");
    try std.testing.expect(std.mem.endsWith(u8, with_inline.layer_files.get(.user).?, "/home/.qoder/settings.json"));
    try std.testing.expect(std.mem.endsWith(u8, with_inline.layer_files.get(.project).?, "/ws/.qoder/settings.json"));
    try std.testing.expect(std.mem.endsWith(u8, with_inline.layer_files.get(.local).?, "/ws/.qoder/settings.local.json"));
    try std.testing.expectEqualStrings("--settings", with_inline.layer_files.get(.flag).?);

    const with_file = try f.load(&.{.user}, "flag.json");
    try std.testing.expect(with_file.layer_files.get(.project) == null);
    try std.testing.expect(std.mem.endsWith(u8, with_file.layer_files.get(.flag).?, "/flag.json"));
}

test "settings: allowedHttpHookUrls unions across layers in order without duplicates" {
    // Omitted in all layers -> null (no restriction).
    {
        var f: Fixture = try .init();
        defer f.deinit();
        const s = try f.load(null, null);
        try std.testing.expect(s.get(&.{"allowedHttpHookUrls"}) == null);
    }

    // One layer only, including duplicates within that layer.
    {
        var f: Fixture = try .init();
        defer f.deinit();
        try f.write("home/.qoder/settings.json", "{\"allowedHttpHookUrls\":[\"https://user.example/*\",\"https://user.example/*\",\"http://127.0.0.1:*\"]}");
        const s = try f.load(null, null);
        const list = s.get(&.{"allowedHttpHookUrls"}).?.array.items;
        try std.testing.expectEqual(2, list.len);
        try std.testing.expectEqualStrings("https://user.example/*", list[0].string);
        try std.testing.expectEqualStrings("http://127.0.0.1:*", list[1].string);
    }

    // Two layers (user + project).
    {
        var f: Fixture = try .init();
        defer f.deinit();
        try f.write("home/.qoder/settings.json", "{\"allowedHttpHookUrls\":[\"https://user.example/*\"]}");
        try f.write("ws/.qoder/settings.json", "{\"allowedHttpHookUrls\":[\"https://project.example/*\",\"https://user.example/*\"]}");
        const s = try f.load(null, null);
        const list = s.get(&.{"allowedHttpHookUrls"}).?.array.items;
        try std.testing.expectEqual(2, list.len);
        try std.testing.expectEqualStrings("https://user.example/*", list[0].string);
        try std.testing.expectEqualStrings("https://project.example/*", list[1].string);
    }

    // All four layers: user, project, local, --settings, preserving first-seen order.
    {
        var f: Fixture = try .init();
        defer f.deinit();
        try f.write("home/.qoder/settings.json", "{\"allowedHttpHookUrls\":[\"https://u.example/*\",\"https://dup.example/*\"]}");
        try f.write("ws/.qoder/settings.json", "{\"allowedHttpHookUrls\":[\"https://p.example/*\",\"https://u.example/*\"]}");
        try f.write("ws/.qoder/settings.local.json", "{\"allowedHttpHookUrls\":[\"https://l.example/*\",\"https://p.example/*\"]}");
        const s = try f.load(null, "{\"allowedHttpHookUrls\":[\"https://dup.example/*\",\"https://f.example/*\"]}");
        const list = s.get(&.{"allowedHttpHookUrls"}).?.array.items;
        try std.testing.expectEqual(5, list.len);
        try std.testing.expectEqualStrings("https://u.example/*", list[0].string);
        try std.testing.expectEqualStrings("https://dup.example/*", list[1].string);
        try std.testing.expectEqualStrings("https://p.example/*", list[2].string);
        try std.testing.expectEqualStrings("https://l.example/*", list[3].string);
        try std.testing.expectEqualStrings("https://f.example/*", list[4].string);
    }

    // Empty list [] alone stays an empty array (blocks all HTTP hooks).
    {
        var f: Fixture = try .init();
        defer f.deinit();
        try f.write("home/.qoder/settings.json", "{\"allowedHttpHookUrls\":[]}");
        const s = try f.load(null, null);
        try std.testing.expectEqual(0, s.get(&.{"allowedHttpHookUrls"}).?.array.items.len);
    }

    // Empty list [] in one layer combined with entries in another (both orders).
    {
        var f: Fixture = try .init();
        defer f.deinit();
        try f.write("home/.qoder/settings.json", "{\"allowedHttpHookUrls\":[]}");
        try f.write("ws/.qoder/settings.json", "{\"allowedHttpHookUrls\":[\"https://p.example/*\"]}");
        const s1 = try f.load(null, null);
        const list1 = s1.get(&.{"allowedHttpHookUrls"}).?.array.items;
        try std.testing.expectEqual(1, list1.len);
        try std.testing.expectEqualStrings("https://p.example/*", list1[0].string);

        try f.write("home/.qoder/settings.json", "{\"allowedHttpHookUrls\":[\"https://u.example/*\"]}");
        try f.write("ws/.qoder/settings.json", "{\"allowedHttpHookUrls\":[]}");
        const s2 = try f.load(null, null);
        const list2 = s2.get(&.{"allowedHttpHookUrls"}).?.array.items;
        try std.testing.expectEqual(1, list2.len);
        try std.testing.expectEqualStrings("https://u.example/*", list2[0].string);
    }

    // Non-array values are ignored like QC's recoverable settings validation.
    {
        var f: Fixture = try .init();
        defer f.deinit();
        try f.write("home/.qoder/settings.json", "{\"allowedHttpHookUrls\":\"https://u.example/*\"}");
        try f.write("ws/.qoder/settings.json", "{\"allowedHttpHookUrls\":123}");
        try f.write("ws/.qoder/settings.local.json", "{\"allowedHttpHookUrls\":null}");
        const s_none = try f.load(null, "{\"allowedHttpHookUrls\":{}}");
        try std.testing.expect(s_none.get(&.{"allowedHttpHookUrls"}) == null);

        // Non-array in a lower layer does not block an array in a higher layer.
        const s_higher = try f.load(null, "{\"allowedHttpHookUrls\":[\"https://flag.example/*\"]}");
        const higher = s_higher.get(&.{"allowedHttpHookUrls"}).?.array.items;
        try std.testing.expectEqual(1, higher.len);
        try std.testing.expectEqualStrings("https://flag.example/*", higher[0].string);

        // Non-array in higher layers does not erase a lower layer's array.
        try f.write("home/.qoder/settings.json", "{\"allowedHttpHookUrls\":[\"https://user.example/*\"]}");
        const s_lower = try f.load(null, "{\"allowedHttpHookUrls\":true}");
        const lower = s_lower.get(&.{"allowedHttpHookUrls"}).?.array.items;
        try std.testing.expectEqual(1, lower.len);
        try std.testing.expectEqualStrings("https://user.example/*", lower[0].string);
    }

    // Non-string items inside arrays are pruned, matching QC's recoverable validation.
    {
        var f: Fixture = try .init();
        defer f.deinit();
        try f.write("home/.qoder/settings.json", "{\"allowedHttpHookUrls\":[123,null]}");
        const s_only_bad = try f.load(null, null);
        try std.testing.expectEqual(0, s_only_bad.get(&.{"allowedHttpHookUrls"}).?.array.items.len);

        try f.write("home/.qoder/settings.json", "{\"allowedHttpHookUrls\":[\"https://a.example/*\",123]}");
        try f.write("ws/.qoder/settings.json", "{\"allowedHttpHookUrls\":[123,\"https://b.example/*\"]}");
        const s_mixed = try f.load(null, null);
        const mixed = s_mixed.get(&.{"allowedHttpHookUrls"}).?.array.items;
        try std.testing.expectEqual(2, mixed.len);
        try std.testing.expectEqualStrings("https://a.example/*", mixed[0].string);
        try std.testing.expectEqualStrings("https://b.example/*", mixed[1].string);
    }
}
