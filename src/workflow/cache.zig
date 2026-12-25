//! Bounded memoization for workflow script file reads and `meta` parsing.
//!
//! Follows qodercli's `workflows/workflow-script-cache.ts`:
//! - File reads are keyed by `(resolvedPath, projectRoot)` and validated with
//!   `stat` (`mtime` + `size`) on every lookup so edits, adds, and deletes take
//!   effect immediately with no staleness window.
//! - `meta` parses are keyed by script text; only successful parses are cached
//!   so invalid scripts keep producing diagnostics and fixes apply immediately.
//! - Each memo enforces an 8 MiB oldest-first byte budget.

const std = @import("std");
const json = @import("../base/json.zig");
const schema_validator = @import("../tools/schema.zig");
const types = @import("types.zig");
const parser = @import("parser.zig");
const storage = @import("storage.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_budget_bytes: usize = 8 * 1024 * 1024;

pub const Cache = struct {
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    budget_bytes: usize = default_budget_bytes,
    read_map: std.StringArrayHashMapUnmanaged(ReadEntry) = .empty,
    read_bytes: usize = 0,
    meta_map: std.StringArrayHashMapUnmanaged(MetaEntry) = .empty,
    meta_bytes: usize = 0,

    const ReadEntry = struct {
        mtime_ns: i96,
        size: u64,
        script: []u8,
        script_path: []u8,
    };

    const MetaEntry = struct {
        arena: std.heap.ArenaAllocator,
        meta: types.WorkflowMeta,
    };

    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Cache) void {
        self.clearUnlocked();
        self.read_map.deinit(self.gpa);
        self.meta_map.deinit(self.gpa);
    }

    pub fn clear(self: *Cache, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.clearUnlocked();
    }

    fn clearUnlocked(self: *Cache) void {
        for (self.read_map.keys(), self.read_map.values()) |k, v| {
            self.gpa.free(k);
            self.gpa.free(v.script);
            self.gpa.free(v.script_path);
        }
        self.read_map.clearRetainingCapacity();
        self.read_bytes = 0;

        for (self.meta_map.keys(), self.meta_map.values()) |k, *v| {
            self.gpa.free(k);
            v.arena.deinit();
        }
        self.meta_map.clearRetainingCapacity();
        self.meta_bytes = 0;
    }

    pub fn setBudgetForTesting(self: *Cache, io: Io, bytes: usize) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.budget_bytes = bytes;
        self.evictReadUnlocked();
        self.evictMetaUnlocked();
    }

    pub fn bytesForTesting(self: *Cache, io: Io) struct { read: usize, meta: usize } {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return .{ .read = self.read_bytes, .meta = self.meta_bytes };
    }

    /// Reads `script_path`, reusing cached bytes while `mtime` and `size` match.
    /// `error.FileNotFound` propagates unchanged.
    pub fn readScriptFileCached(
        self: *Cache,
        a: Allocator,
        io: Io,
        script_path: []const u8,
        project_root: []const u8,
    ) !storage.ScriptFile {
        const resolved = if (std.fs.path.isAbsolute(script_path))
            try a.dupe(u8, script_path)
        else
            try std.fs.path.resolve(a, &.{ project_root, script_path });

        const st = try Io.Dir.cwd().statFile(io, resolved, .{});
        const mtime_ns = st.mtime.nanoseconds;
        const size = st.size;

        const key = try std.fmt.allocPrint(a, "{s}\x00{s}", .{ resolved, project_root });
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.read_map.get(key)) |cached| {
                if (cached.mtime_ns == mtime_ns and cached.size == size) {
                    return .{
                        .script = try a.dupe(u8, cached.script),
                        .script_path = try a.dupe(u8, cached.script_path),
                    };
                }
            }
        }

        const loaded = try storage.readScriptFile(a, io, script_path, project_root);

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.read_map.fetchOrderedRemove(key)) |old| {
            self.read_bytes -|= old.value.script.len;
            self.gpa.free(old.key);
            self.gpa.free(old.value.script);
            self.gpa.free(old.value.script_path);
        }
        const key_owned = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(key_owned);
        const script_owned = try self.gpa.dupe(u8, loaded.script);
        errdefer self.gpa.free(script_owned);
        const path_owned = try self.gpa.dupe(u8, loaded.script_path);
        errdefer self.gpa.free(path_owned);

        try self.read_map.put(self.gpa, key_owned, .{
            .mtime_ns = mtime_ns,
            .size = size,
            .script = script_owned,
            .script_path = path_owned,
        });
        self.read_bytes += script_owned.len;
        self.evictReadUnlocked();
        return loaded;
    }

    pub const MetaParseResult = union(enum) {
        ok: types.WorkflowMeta,
        err: []const u8,
    };

    /// Parses `meta` from `script`, memoizing successful parses by script text.
    /// Returned `WorkflowMeta` is cloned into `a`.
    pub fn parseMetaCached(
        self: *Cache,
        gpa: Allocator,
        a: Allocator,
        io: Io,
        script: []const u8,
    ) Allocator.Error!MetaParseResult {
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.meta_map.get(script)) |cached| {
                return .{ .ok = try cloneMeta(a, cached.meta) };
            }
        }

        const parsed = try parser.parseWorkflowScript(gpa, a, script, .{
            .include_source_context = false,
            .validate_schema = schemaValidateDef(),
            .io = io,
        });
        const meta = switch (parsed) {
            .ok => |p| p.meta,
            .err => |msg| return .{ .err = msg },
        };

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.meta_map.contains(script)) {
            const key_owned = try self.gpa.dupe(u8, script);
            errdefer self.gpa.free(key_owned);
            var entry_arena: std.heap.ArenaAllocator = .init(self.gpa);
            errdefer entry_arena.deinit();
            const cloned = try cloneMeta(entry_arena.allocator(), meta);
            try self.meta_map.put(self.gpa, key_owned, .{
                .arena = entry_arena,
                .meta = cloned,
            });
            self.meta_bytes += key_owned.len;
            self.evictMetaUnlocked();
        }
        return .{ .ok = meta };
    }

    fn evictReadUnlocked(self: *Cache) void {
        while (self.read_bytes > self.budget_bytes and self.read_map.count() > 0) {
            const k = self.read_map.keys()[0];
            const v = self.read_map.values()[0];
            self.read_map.orderedRemoveAt(0);
            self.read_bytes -|= v.script.len;
            self.gpa.free(k);
            self.gpa.free(v.script);
            self.gpa.free(v.script_path);
        }
    }

    fn evictMetaUnlocked(self: *Cache) void {
        while (self.meta_bytes > self.budget_bytes and self.meta_map.count() > 0) {
            const k = self.meta_map.keys()[0];
            var v = self.meta_map.values()[0];
            self.meta_map.orderedRemoveAt(0);
            self.meta_bytes -|= k.len;
            self.gpa.free(k);
            v.arena.deinit();
        }
    }
};

pub fn schemaValidateDef() types.ValidateSchemaDef {
    return .{
        .func = struct {
            fn call(_: ?*anyopaque, a: Allocator, schema: json.Value) Allocator.Error!?[]const u8 {
                return schema_validator.validateSchema(a, schema);
            }
        }.call,
    };
}

pub fn cloneMeta(a: Allocator, meta: types.WorkflowMeta) Allocator.Error!types.WorkflowMeta {
    const phases = try a.alloc(types.PhaseSeed, meta.phases.len);
    for (phases, meta.phases) |*dst, src| {
        dst.* = .{
            .title = try a.dupe(u8, src.title),
            .detail = if (src.detail) |d| try a.dupe(u8, d) else null,
            .model = if (src.model) |m| try a.dupe(u8, m) else null,
        };
    }
    return .{
        .name = try a.dupe(u8, meta.name),
        .description = try a.dupe(u8, meta.description),
        .title = if (meta.title) |t| try a.dupe(u8, t) else null,
        .when_to_use = if (meta.when_to_use) |w| try a.dupe(u8, w) else null,
        .phases = phases,
        .input_schema = if (meta.input_schema) |s| try json.clone(a, s) else null,
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "workflow cache: read cache invalidation, meta memo, and byte-budget eviction" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);

    var cache = Cache.init(testing.allocator);
    defer cache.deinit();

    const p1 = try std.fs.path.join(a, &.{ root, "one.js" });
    const s1 = "export const meta = { name: 'one', description: 'First workflow' };\nreturn 1;";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "one.js", .data = s1 });

    // First read populates cache; second hits.
    const r1 = try cache.readScriptFileCached(a, testing.io, p1, root);
    try testing.expectEqualStrings(s1, r1.script);
    try testing.expectEqual(s1.len, cache.bytesForTesting(testing.io).read);
    const r2 = try cache.readScriptFileCached(a, testing.io, p1, root);
    try testing.expectEqualStrings(s1, r2.script);

    // Editing file (different size) invalidates immediately.
    const s1_updated = "export const meta = { name: 'one', description: 'Updated workflow text' };\nreturn 2;";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "one.js", .data = s1_updated });
    const r3 = try cache.readScriptFileCached(a, testing.io, p1, root);
    try testing.expectEqualStrings(s1_updated, r3.script);

    // Meta parse caches valid scripts and skips invalid ones.
    const m1 = try cache.parseMetaCached(testing.allocator, a, testing.io, s1);
    try testing.expectEqualStrings("one", m1.ok.name);
    try testing.expectEqual(s1.len, cache.bytesForTesting(testing.io).meta);

    const bad = "const notMeta = 1;";
    const m_bad = try cache.parseMetaCached(testing.allocator, a, testing.io, bad);
    try testing.expect(m_bad == .err);
    try testing.expectEqual(s1.len, cache.bytesForTesting(testing.io).meta);

    // Eviction enforces budget oldest-first.
    cache.setBudgetForTesting(testing.io, s1_updated.len);
    const p2 = try std.fs.path.join(a, &.{ root, "two.js" });
    const s2 = "export const meta = { name: 'two', description: 'Second workflow' };\nreturn 2;";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "two.js", .data = s2 });
    _ = try cache.readScriptFileCached(a, testing.io, p2, root);
    try testing.expect(cache.bytesForTesting(testing.io).read <= s1_updated.len);
    try testing.expectEqual(@as(usize, 1), cache.read_map.count());
}
