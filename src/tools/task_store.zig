//! Persistent task list storage. Follows QC `tasks/task-store.ts`,
//! `tasks/task-list-id.ts`, and `tasks/task-list-types.ts`, keeping files
//! under `~/.qoder/tasks/<taskListId>`, which both programs may use at once.

const std = @import("std");
const json = @import("../base/json.zig");
const ids = @import("../base/ids.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const DirLock = @import("../runtime/DirLock.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_task_file_bytes = 16 << 20;
const max_highwatermark_bytes = 1024;
const max_safe_integer: u64 = (1 << 53) - 1;
const lock_retries = 30;
const task_lease_poll_ms = 25;
/// The default of `proper-lockfile`, which QC does not change here.
const stale_ms = 10_000;

pub const Status = enum {
    pending,
    in_progress,
    completed,
};

pub const UpdateStatus = enum {
    pending,
    in_progress,
    completed,
    deleted,
};

pub const Task = struct {
    id: []const u8,
    subject: []const u8,
    description: []const u8,
    active_form: ?[]const u8 = null,
    owner: ?[]const u8 = null,
    status: Status = .pending,
    blocks: []const []const u8 = &.{},
    blocked_by: []const []const u8 = &.{},
    metadata: ?json.Value = null,
    business_info: ?json.Value = null,

    pub fn isInternal(t: Task) bool {
        const meta = t.metadata orelse return false;
        const flag = json.get(meta, "_internal") orelse return false;
        return jsTruthy(flag);
    }
};

pub const CreateInput = struct {
    subject: []const u8,
    description: []const u8,
    active_form: ?[]const u8 = null,
    metadata: ?json.Value = null,
};

pub const OwnerUpdate = union(enum) {
    unchanged,
    set: []const u8,
    clear,
};

pub const UpdateInput = struct {
    subject: ?[]const u8 = null,
    description: ?[]const u8 = null,
    active_form: ?[]const u8 = null,
    status: ?UpdateStatus = null,
    owner: OwnerUpdate = .unchanged,
    add_blocks: ?[]const []const u8 = null,
    add_blocked_by: ?[]const []const u8 = null,
    metadata: ?json.Value = null,
};

pub const Error = error{
    OutOfMemory,
    NotFound,
    Busy,
    Canceled,
    IoFailed,
};

/// `QODER_FEATURE_TASKS`: default on; set to `0` or `false` to disable.
pub fn tasksEnabled(env: *const std.process.Environ.Map) bool {
    const value = util.getenv(env, "QODER_FEATURE_TASKS");
    if (value.len == 0) return true;
    return std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true");
}

/// Replaces characters unsafe in a persisted task path segment with `-`.
pub fn sanitizeSegment(a: Allocator, value: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < value.len) {
        const len = std.unicode.utf8ByteSequenceLength(value[i]) catch 1;
        const end = @min(i + len, value.len);
        const cp: u21 = std.unicode.utf8Decode(value[i..end]) catch 0xfffd;
        i = end;
        const units = std.unicode.utf16CodepointSequenceLength(cp) catch 1;
        if (units == 1 and cp < 0x80) {
            const ch: u8 = @intCast(cp);
            try out.append(a, if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') ch else '-');
        } else {
            for (0..units) |_| try out.append(a, '-');
        }
    }
    return out.toOwnedSlice(a);
}

/// `QODER_TASK_LIST_ID` if non-empty, otherwise `session_id`, sanitized.
pub fn resolveListId(a: Allocator, env: *const std.process.Environ.Map, session_id: []const u8) Allocator.Error![]const u8 {
    const explicit = util.getenv(env, "QODER_TASK_LIST_ID");
    return sanitizeSegment(a, if (explicit.len > 0) explicit else session_id);
}

pub const TaskStore = struct {
    gpa: Allocator,
    io: Io,
    list_id: []const u8,
    dir: []const u8,
    lock_path: []const u8,
    task_locks_dir: []const u8,
    highwatermark_path: []const u8,
    list_mu: Io.Mutex = .init,
    leases_mu: Io.Mutex = .init,
    held_leases: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(gpa: Allocator, io: Io, data: DataPaths, env: *const std.process.Environ.Map, session_id: []const u8) Allocator.Error!*TaskStore {
        const list_id = try resolveListId(gpa, env, session_id);
        errdefer gpa.free(list_id);
        const dir = try data.taskList(gpa, list_id);
        errdefer gpa.free(dir);
        return initAt(gpa, io, dir, list_id);
    }

    pub fn initAt(gpa: Allocator, io: Io, dir_owned: []const u8, list_id_owned: []const u8) Allocator.Error!*TaskStore {
        const s = try gpa.create(TaskStore);
        errdefer gpa.destroy(s);
        const lock_path = try std.fs.path.join(gpa, &.{ dir_owned, ".lock" });
        errdefer gpa.free(lock_path);
        const task_locks_dir = try std.fs.path.join(gpa, &.{ dir_owned, ".task-locks" });
        errdefer gpa.free(task_locks_dir);
        const highwatermark_path = try std.fs.path.join(gpa, &.{ dir_owned, ".highwatermark" });
        errdefer gpa.free(highwatermark_path);
        s.* = .{
            .gpa = gpa,
            .io = io,
            .list_id = list_id_owned,
            .dir = dir_owned,
            .lock_path = lock_path,
            .task_locks_dir = task_locks_dir,
            .highwatermark_path = highwatermark_path,
        };
        return s;
    }

    pub fn deinit(s: *TaskStore) void {
        var it = s.held_leases.keyIterator();
        while (it.next()) |k| s.gpa.free(k.*);
        s.held_leases.deinit(s.gpa);
        s.gpa.free(s.highwatermark_path);
        s.gpa.free(s.task_locks_dir);
        s.gpa.free(s.lock_path);
        s.gpa.free(s.dir);
        s.gpa.free(s.list_id);
        s.gpa.destroy(s);
    }

    pub const Lease = struct {
        store: *TaskStore,
        key: []const u8,
        lock: DirLock,

        pub fn release(l: *Lease) void {
            const s = l.store;
            l.lock.release();
            s.leases_mu.lockUncancelable(s.io);
            defer s.leases_mu.unlock(s.io);
            if (s.held_leases.fetchRemove(l.key)) |e| s.gpa.free(e.key);
            s.gpa.free(l.key);
            l.key = &.{};
        }
    };

    /// Acquires the per-task lease, retrying until available or canceled.
    pub fn acquireTaskLease(s: *TaskStore, task_id: []const u8, cancel: ?*const c.Cancel) Error!Lease {
        while (true) {
            if (cancel) |x| if (x.requested()) return error.Canceled;
            if (s.tryAcquireTaskLease(task_id)) |lease| return lease else |err| switch (err) {
                error.Busy => {},
                else => return err,
            }
            if (cancel) |x| {
                x.sleep(s.io, task_lease_poll_ms) catch return error.Canceled;
            } else {
                Io.sleep(s.io, .fromMilliseconds(task_lease_poll_ms), .awake) catch {};
            }
        }
    }

    /// Single non-blocking attempt to take the per-task lease.
    pub fn tryAcquireTaskLease(s: *TaskStore, task_id: []const u8) Error!Lease {
        const sanitized = try sanitizeSegment(s.gpa, task_id);
        errdefer s.gpa.free(sanitized);

        {
            s.leases_mu.lockUncancelable(s.io);
            defer s.leases_mu.unlock(s.io);
            if (s.held_leases.contains(sanitized)) return error.Busy;
            const map_key = try s.gpa.dupe(u8, sanitized);
            errdefer s.gpa.free(map_key);
            try s.held_leases.put(s.gpa, map_key, {});
        }
        errdefer {
            s.leases_mu.lockUncancelable(s.io);
            defer s.leases_mu.unlock(s.io);
            if (s.held_leases.fetchRemove(sanitized)) |e| s.gpa.free(e.key);
        }

        _ = Io.Dir.cwd().createDirPathStatus(s.io, s.task_locks_dir, .fromMode(0o700)) catch return error.IoFailed;
        const lease_path = try std.fmt.allocPrint(s.gpa, "{s}/{s}.lease", .{ s.task_locks_dir, sanitized });
        defer s.gpa.free(lease_path);
        // Hooks run while it is held, so it can take long.
        const lock = try s.lockFile(lease_path, true) orelse return error.Busy;
        return .{ .store = s, .key = sanitized, .lock = lock };
    }

    /// QC locks only files that exist.
    fn lockFile(s: *TaskStore, path: []const u8, heartbeat: bool) Error!?DirLock {
        (Io.Dir.cwd().createFile(s.io, path, .{ .truncate = false, .permissions = .fromMode(0o600) }) catch return error.IoFailed).close(s.io);
        return DirLock.tryAcquire(s.gpa, s.io, path, .{ .stale_ms = stale_ms, .heartbeat = heartbeat }) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Failed => error.IoFailed,
        };
    }

    const ListLock = struct {
        store: *TaskStore,
        lock: DirLock,

        fn unlock(l: *ListLock) void {
            l.lock.release();
            l.store.list_mu.unlock(l.store.io);
        }
    };

    fn acquireListLock(s: *TaskStore) Error!ListLock {
        s.list_mu.lockUncancelable(s.io);
        errdefer s.list_mu.unlock(s.io);

        _ = Io.Dir.cwd().createDirPathStatus(s.io, s.dir, .fromMode(0o700)) catch return error.IoFailed;
        var delay_ms: i64 = 5;
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            if (try s.lockFile(s.lock_path, false)) |lock| return .{ .store = s, .lock = lock };
            if (attempt >= lock_retries) return error.Busy;
            Io.sleep(s.io, .fromMilliseconds(delay_ms), .awake) catch {};
            delay_ms = @min(delay_ms * 2, 100);
        }
    }

    fn taskPath(s: *const TaskStore, a: Allocator, task_id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/{s}.json", .{ s.dir, try sanitizeSegment(a, task_id) });
    }

    fn writeFileAtomic(s: *const TaskStore, a: Allocator, file_path: []const u8, content: []const u8) Error!void {
        _ = Io.Dir.cwd().createDirPathStatus(s.io, s.dir, .fromMode(0o700)) catch return error.IoFailed;
        const id = ids.newUuid(s.io);
        const tmp_path = try util.tempPath(a, file_path, &id);
        const file = Io.Dir.cwd().createFile(s.io, tmp_path, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch return error.IoFailed;
        errdefer Io.Dir.cwd().deleteFile(s.io, tmp_path) catch {};
        {
            defer file.close(s.io);
            file.writeStreamingAll(s.io, content) catch return error.IoFailed;
        }
        Io.Dir.rename(Io.Dir.cwd(), tmp_path, Io.Dir.cwd(), file_path, s.io) catch return error.IoFailed;
    }

    fn writeTask(s: *const TaskStore, a: Allocator, task: Task) Error!void {
        var obj = json.emptyObject();
        try json.put(a, &obj, "id", .{ .string = task.id });
        if (task.business_info) |bi| try json.put(a, &obj, "businessInfo", bi);
        try json.put(a, &obj, "subject", .{ .string = task.subject });
        try json.put(a, &obj, "description", .{ .string = task.description });
        if (task.active_form) |af| try json.put(a, &obj, "activeForm", .{ .string = af });
        if (task.owner) |own| try json.put(a, &obj, "owner", .{ .string = own });
        try json.put(a, &obj, "status", .{ .string = @tagName(task.status) });
        var blocks = json.emptyArray(a);
        for (task.blocks) |id| try json.push(&blocks, .{ .string = id });
        try json.put(a, &obj, "blocks", blocks);
        var blocked_by = json.emptyArray(a);
        for (task.blocked_by) |id| try json.push(&blocked_by, .{ .string = id });
        try json.put(a, &obj, "blockedBy", blocked_by);
        if (task.metadata) |meta| try json.put(a, &obj, "metadata", meta);

        const body = try std.fmt.allocPrint(a, "{s}\n", .{try json.stringifyOpts(a, obj, .{ .sort_keys = false, .pretty = true })});
        try s.writeFileAtomic(a, try s.taskPath(a, task.id), body);
    }

    /// Reads and validates one persisted task. Returns null when missing or malformed.
    pub fn getTask(s: *const TaskStore, a: Allocator, task_id: []const u8) Error!?Task {
        const path = try s.taskPath(a, task_id);
        const content = Io.Dir.cwd().readFileAlloc(s.io, path, a, .limited(max_task_file_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => return null,
            else => return error.IoFailed,
        };
        const parsed = json.parse(a, content) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return parseTaskValue(a, parsed);
    }

    /// Lists all valid persisted tasks in numeric ID order.
    pub fn listTasks(s: *const TaskStore, a: Allocator) Error![]const Task {
        var dir = Io.Dir.cwd().openDir(s.io, s.dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return &.{},
            else => return error.IoFailed,
        };
        defer dir.close(s.io);

        var file_ids: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(s.io) catch return error.IoFailed) |entry| {
            if (!isTaskFileEntry(s.io, dir, entry)) continue;
            try file_ids.append(a, try a.dupe(u8, entry.name[0 .. entry.name.len - 5]));
        }
        std.mem.sort([]const u8, file_ids.items, {}, compareTaskIds);

        var out: std.ArrayList(Task) = .empty;
        for (file_ids.items) |id| {
            if (try s.getTask(a, id)) |task| try out.append(a, task);
        }
        return out.items;
    }

    fn observeHighestAllocatedId(s: *const TaskStore) Error!u64 {
        var dir = Io.Dir.cwd().openDir(s.io, s.dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return 0,
            else => return error.IoFailed,
        };
        defer dir.close(s.io);

        var max_id: u64 = 0;
        var it = dir.iterate();
        while (it.next(s.io) catch return error.IoFailed) |entry| {
            if (!isTaskFileEntry(s.io, dir, entry)) continue;
            if (parseDecimalTaskId(entry.name[0 .. entry.name.len - 5])) |n| max_id = @max(max_id, n);
        }
        return max_id;
    }

    fn allocateId(s: *const TaskStore, a: Allocator) Error![]const u8 {
        const persisted: u64 = blk: {
            const raw = Io.Dir.cwd().readFileAlloc(s.io, s.highwatermark_path, a, .limited(max_highwatermark_bytes)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.NotDir => break :blk 0,
                else => return error.IoFailed,
            };
            break :blk parseLeadingDecimal(util.trimSpace(raw));
        };
        const observed = try s.observeHighestAllocatedId();
        const next_id = @max(persisted, observed) + 1;
        const hw = try std.fmt.allocPrint(a, "{d}\n", .{next_id});
        try s.writeFileAtomic(a, s.highwatermark_path, hw);
        return std.fmt.allocPrint(a, "{d}", .{next_id});
    }

    pub fn createTask(s: *TaskStore, a: Allocator, input: CreateInput) Error!Task {
        var lock = try s.acquireListLock();
        defer lock.unlock();

        const id = try s.allocateId(a);
        const created: Task = .{
            .id = id,
            .subject = input.subject,
            .description = input.description,
            .active_form = input.active_form,
            .status = .pending,
            .blocks = &.{},
            .blocked_by = &.{},
            .metadata = if (input.metadata) |m| try json.clone(a, m) else null,
        };
        try s.writeTask(a, created);
        return created;
    }

    pub fn updateTask(s: *TaskStore, a: Allocator, task_id: []const u8, updates: UpdateInput, cancel: ?*const c.Cancel) Error!?Task {
        var lease = try s.acquireTaskLease(task_id, cancel);
        defer lease.release();
        return s.updateTaskWithinLease(a, task_id, updates);
    }

    /// Updates a task while the caller already holds its per-task lease.
    /// Returns null when the task was deleted (`status == .deleted`).
    pub fn updateTaskWithinLease(s: *TaskStore, a: Allocator, task_id: []const u8, updates: UpdateInput) Error!?Task {
        var lock = try s.acquireListLock();
        defer lock.unlock();

        const current = (try s.getTask(a, task_id)) orelse return error.NotFound;
        if (updates.status == .deleted) {
            try s.deleteTaskLocked(a, current);
            return null;
        }

        var next = current;
        if (updates.subject) |v| next.subject = v;
        if (updates.description) |v| next.description = v;
        if (updates.active_form) |v| next.active_form = v;
        if (updates.status) |st| next.status = switch (st) {
            .pending => .pending,
            .in_progress => .in_progress,
            .completed => .completed,
            .deleted => unreachable,
        };
        switch (updates.owner) {
            .unchanged => {},
            .set => |v| next.owner = v,
            .clear => next.owner = null,
        }
        if (updates.metadata) |m| next.metadata = try mergeMetadata(a, current.metadata, m);

        const add_blocks = try dedupeStrings(a, updates.add_blocks orelse &.{});
        const add_blocked_by = try dedupeStrings(a, updates.add_blocked_by orelse &.{});

        var related: std.StringArrayHashMapUnmanaged(Task) = .empty;
        for ([_][]const []const u8{ add_blocks, add_blocked_by }) |list| {
            for (list) |rel_id| {
                if (related.contains(rel_id)) continue;
                if (try s.getTask(a, rel_id)) |rel_task| try related.put(a, rel_id, rel_task);
            }
        }

        var blocks_list: std.ArrayList([]const u8) = .empty;
        for (next.blocks) |id| try appendUnique(a, &blocks_list, id);
        for (add_blocks) |id| if (related.contains(id)) try appendUnique(a, &blocks_list, id);
        next.blocks = blocks_list.items;

        var blocked_by_list: std.ArrayList([]const u8) = .empty;
        for (next.blocked_by) |id| try appendUnique(a, &blocked_by_list, id);
        for (add_blocked_by) |id| if (related.contains(id)) try appendUnique(a, &blocked_by_list, id);
        next.blocked_by = blocked_by_list.items;

        try s.writeTask(a, next);

        for (add_blocks) |blocked_id| {
            if (std.mem.eql(u8, blocked_id, task_id)) continue;
            const rel = related.getPtr(blocked_id) orelse continue;
            var list: std.ArrayList([]const u8) = .empty;
            for (rel.blocked_by) |id| try appendUnique(a, &list, id);
            try appendUnique(a, &list, task_id);
            rel.blocked_by = list.items;
            try s.writeTask(a, rel.*);
        }
        for (add_blocked_by) |blocker_id| {
            if (std.mem.eql(u8, blocker_id, task_id)) continue;
            const rel = related.getPtr(blocker_id) orelse continue;
            var list: std.ArrayList([]const u8) = .empty;
            for (rel.blocks) |id| try appendUnique(a, &list, id);
            try appendUnique(a, &list, task_id);
            rel.blocks = list.items;
            try s.writeTask(a, rel.*);
        }
        return next;
    }

    pub fn deleteTask(s: *TaskStore, a: Allocator, task_id: []const u8, cancel: ?*const c.Cancel) Error!bool {
        var lease = try s.acquireTaskLease(task_id, cancel);
        defer lease.release();
        var lock = try s.acquireListLock();
        defer lock.unlock();

        const task = (try s.getTask(a, task_id)) orelse return false;
        try s.deleteTaskLocked(a, task);
        return true;
    }

    fn deleteTaskLocked(s: *const TaskStore, a: Allocator, task: Task) Error!void {
        var related_ids: std.ArrayList([]const u8) = .empty;
        for (task.blocks) |id| try appendUnique(a, &related_ids, id);
        for (task.blocked_by) |id| try appendUnique(a, &related_ids, id);

        for (related_ids.items) |rel_id| {
            if (std.mem.eql(u8, rel_id, task.id)) continue;
            var rel = (try s.getTask(a, rel_id)) orelse continue;
            rel.blocks = try removeString(a, rel.blocks, task.id);
            rel.blocked_by = try removeString(a, rel.blocked_by, task.id);
            try s.writeTask(a, rel);
        }
        Io.Dir.cwd().deleteFile(s.io, try s.taskPath(a, task.id)) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return error.IoFailed,
        };
    }
};

// ---- helpers ----------------------------------------------------------------

fn jsTruthy(v: json.Value) bool {
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .integer => |n| n != 0,
        .float => |f| f != 0 and !std.math.isNan(f),
        .number_string => |s| (std.fmt.parseFloat(f64, s) catch 0) != 0,
        .string => |s| s.len > 0,
        .array, .object => true,
    };
}

fn isTaskFileEntry(io: Io, dir: Io.Dir, entry: Io.Dir.Entry) bool {
    if (entry.name.len <= 5 or entry.name[0] == '.' or !std.mem.endsWith(u8, entry.name, ".json")) return false;
    var kind = entry.kind;
    if (kind == .unknown) {
        if (dir.statFile(io, entry.name, .{ .follow_symlinks = false })) |st| {
            kind = st.kind;
        } else |_| return false;
    }
    return kind == .file;
}

fn parseDecimalTaskId(value: []const u8) ?u64 {
    if (value.len == 0 or value[0] < '1' or value[0] > '9') return null;
    for (value[1..]) |ch| if (!std.ascii.isDigit(ch)) return null;
    const n = std.fmt.parseInt(u64, value, 10) catch return null;
    return if (n <= max_safe_integer) n else null;
}

fn parseLeadingDecimal(value: []const u8) u64 {
    var i: usize = 0;
    while (i < value.len and std.ascii.isDigit(value[i])) i += 1;
    if (i == 0) return 0;
    const n = std.fmt.parseInt(u64, value[0..i], 10) catch return 0;
    return if (n <= max_safe_integer) n else 0;
}

fn compareTaskIds(_: void, left: []const u8, right: []const u8) bool {
    const ln = std.fmt.parseFloat(f64, left) catch std.math.nan(f64);
    const rn = std.fmt.parseFloat(f64, right) catch std.math.nan(f64);
    const lf = std.math.isFinite(ln);
    const rf = std.math.isFinite(rn);
    if (lf != rf) return lf;
    if (lf and ln != rn) return ln < rn;
    return std.mem.lessThan(u8, left, right);
}

fn parseTaskValue(a: Allocator, v: json.Value) Allocator.Error!?Task {
    if (v != .object) return null;
    const id = json.asStr(json.get(v, "id") orelse return null) orelse return null;
    const subject = json.asStr(json.get(v, "subject") orelse return null) orelse return null;
    const description = json.asStr(json.get(v, "description") orelse return null) orelse return null;
    const status_str = json.asStr(json.get(v, "status") orelse return null) orelse return null;
    const status = std.meta.stringToEnum(Status, status_str) orelse return null;

    const blocks = (try parseStringArray(a, json.get(v, "blocks") orelse return null)) orelse return null;
    const blocked_by = (try parseStringArray(a, json.get(v, "blockedBy") orelse return null)) orelse return null;

    var active_form: ?[]const u8 = null;
    if (json.get(v, "activeForm")) |af| {
        if (af != .string) return null;
        active_form = af.string;
    }
    var owner: ?[]const u8 = null;
    if (json.get(v, "owner")) |own| {
        if (own != .string) return null;
        owner = own.string;
    }
    var metadata: ?json.Value = null;
    if (json.get(v, "metadata")) |meta| {
        if (meta != .object) return null;
        metadata = meta;
    }
    var business_info: ?json.Value = null;
    if (json.get(v, "businessInfo")) |bi| {
        if (bi != .object) return null;
        business_info = bi;
    }
    return .{
        .id = id,
        .subject = subject,
        .description = description,
        .active_form = active_form,
        .owner = owner,
        .status = status,
        .blocks = blocks,
        .blocked_by = blocked_by,
        .metadata = metadata,
        .business_info = business_info,
    };
}

fn parseStringArray(a: Allocator, v: json.Value) Allocator.Error!?[]const []const u8 {
    if (v != .array) return null;
    const out = try a.alloc([]const u8, v.array.items.len);
    for (out, v.array.items) |*slot, item| {
        if (item != .string) return null;
        slot.* = item.string;
    }
    return out;
}

fn mergeMetadata(a: Allocator, current: ?json.Value, updates: json.Value) Allocator.Error!json.Value {
    var merged = json.emptyObject();
    if (current) |cur| if (cur == .object) {
        for (cur.object.keys(), cur.object.values()) |k, v| {
            try json.put(a, &merged, k, try json.clone(a, v));
        }
    };
    if (updates == .object) {
        for (updates.object.keys(), updates.object.values()) |k, v| {
            if (v == .null) {
                _ = merged.object.orderedRemove(k);
            } else {
                try json.put(a, &merged, k, try json.clone(a, v));
            }
        }
    }
    return merged;
}

fn dedupeStrings(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (list) |s| try appendUnique(a, &out, s);
    return out.toOwnedSlice(a);
}

fn appendUnique(a: Allocator, out: *std.ArrayList([]const u8), value: []const u8) Allocator.Error!void {
    for (out.items) |existing| if (std.mem.eql(u8, existing, value)) return;
    try out.append(a, value);
}

fn removeString(a: Allocator, list: []const []const u8, needle: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (list) |s| if (!std.mem.eql(u8, s, needle)) try out.append(a, s);
    return out.toOwnedSlice(a);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "task store: sanitize and resolve list id" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("abc_1-2", try sanitizeSegment(a, "abc_1-2"));
    try testing.expectEqualStrings("---etc-passwd", try sanitizeSegment(a, "../etc/passwd"));
    try testing.expectEqualStrings("a--b", try sanitizeSegment(a, "a😀b"));

    var env = std.process.Environ.Map.init(a);
    try testing.expectEqualStrings("sess-1", try resolveListId(a, &env, "sess-1"));
    try testing.expect(tasksEnabled(&env));
    try env.put("QODER_TASK_LIST_ID", "shared/list");
    try testing.expectEqualStrings("shared-list", try resolveListId(a, &env, "sess-1"));
    try env.put("QODER_FEATURE_TASKS", "0");
    try testing.expect(!tasksEnabled(&env));
    try env.put("QODER_FEATURE_TASKS", "false");
    try testing.expect(!tasksEnabled(&env));
    try env.put("QODER_FEATURE_TASKS", "1");
    try testing.expect(tasksEnabled(&env));
}

test "task store: monotonic ids, highwatermark, and non-decimal files" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };
    var env = std.process.Environ.Map.init(a);

    const store = try TaskStore.init(testing.allocator, io, data, &env, "session-1");
    defer store.deinit();

    // Non-decimal files do not break ID allocation.
    _ = try Io.Dir.cwd().createDirPathStatus(io, store.dir, .fromMode(0o700));
    const foreign = try std.fs.path.join(a, &.{ store.dir, "invalid.json" });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = foreign,
        .data = "{\"id\":\"invalid\",\"subject\":\"Foreign\",\"description\":\"\",\"status\":\"pending\",\"blocks\":[],\"blockedBy\":[]}\n",
    });

    const first = try store.createTask(a, .{ .subject = "First", .description = "one" });
    try testing.expectEqualStrings("1", first.id);
    try testing.expect(try store.deleteTask(a, first.id, null));
    const second = try store.createTask(a, .{ .subject = "Second", .description = "two" });
    try testing.expectEqualStrings("2", second.id);

    const hw = try Io.Dir.cwd().readFileAlloc(io, store.highwatermark_path, a, .limited(64));
    try testing.expectEqualStrings("2\n", hw);

    // listTasks sorts numeric IDs even with non-numeric files present.
    _ = try store.createTask(a, .{ .subject = "Ten", .description = "ten" });
    const tasks = try store.listTasks(a);
    try testing.expectEqual(3, tasks.len);
    try testing.expectEqualStrings("2", tasks[0].id);
    try testing.expectEqualStrings("3", tasks[1].id);
    try testing.expectEqualStrings("invalid", tasks[2].id);
}

test "task store: dependencies, deletion cleanup, metadata, and internal flag" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };
    var env = std.process.Environ.Map.init(a);

    const store = try TaskStore.init(testing.allocator, io, data, &env, "session-deps");
    defer store.deinit();

    const t1 = try store.createTask(a, .{
        .subject = "Blocker",
        .description = "first",
        .metadata = try json.parse(a, "{\"keep\":true,\"drop\":1}"),
    });
    const t2 = try store.createTask(a, .{ .subject = "Blocked", .description = "second" });
    const t3 = try store.createTask(a, .{
        .subject = "Internal",
        .description = "",
        .metadata = try json.parse(a, "{\"_internal\":true}"),
    });
    try testing.expect(t3.isInternal());
    try testing.expect(!t1.isInternal());

    // Bidirectional deps + nonexistent IDs ignored + metadata merge/delete.
    const upd1 = (try store.updateTask(a, t1.id, .{
        .add_blocks = &.{ t2.id, "999" },
        .add_blocked_by = &.{"998"},
        .owner = .{ .set = "alice" },
        .metadata = try json.parse(a, "{\"drop\":null,\"added\":\"ok\"}"),
    }, null)).?;
    try testing.expectEqualStrings("alice", upd1.owner.?);
    try testing.expectEqual(1, upd1.blocks.len);
    try testing.expectEqualStrings(t2.id, upd1.blocks[0]);
    try testing.expectEqual(0, upd1.blocked_by.len);
    try testing.expect(json.get(upd1.metadata.?, "drop") == null);
    try testing.expect(json.boolean(upd1.metadata.?, "keep"));
    try testing.expectEqualStrings("ok", json.str(upd1.metadata.?, "added"));

    const g2 = (try store.getTask(a, t2.id)).?;
    try testing.expectEqual(1, g2.blocked_by.len);
    try testing.expectEqualStrings(t1.id, g2.blocked_by[0]);

    // Deleting via updateTask removes references from related tasks.
    const deleted = try store.updateTask(a, t1.id, .{ .status = .deleted }, null);
    try testing.expect(deleted == null);
    try testing.expect(try store.getTask(a, t1.id) == null);
    const g2_after = (try store.getTask(a, t2.id)).?;
    try testing.expectEqual(0, g2_after.blocked_by.len);

    // Clear owner with .clear.
    _ = try store.updateTask(a, t2.id, .{ .owner = .{ .set = "bob" } }, null);
    const cleared = (try store.updateTask(a, t2.id, .{ .owner = .clear }, null)).?;
    try testing.expect(cleared.owner == null);

    // Self-dependency preserves other edits in the same updateTask call on disk.
    const self_upd = (try store.updateTask(a, t2.id, .{
        .subject = "Renamed self-dep",
        .status = .in_progress,
        .add_blocks = &.{t2.id},
    }, null)).?;
    try testing.expectEqualStrings("Renamed self-dep", self_upd.subject);
    try testing.expectEqual(.in_progress, self_upd.status);
    try testing.expectEqual(1, self_upd.blocks.len);
    try testing.expectEqualStrings(t2.id, self_upd.blocks[0]);
    const self_disk = (try store.getTask(a, t2.id)).?;
    try testing.expectEqualStrings("Renamed self-dep", self_disk.subject);
    try testing.expectEqual(.in_progress, self_disk.status);
    try testing.expectEqual(1, self_disk.blocks.len);
    try testing.expectEqualStrings(t2.id, self_disk.blocks[0]);
}

test "task store: per-task lease serializes same task, allows other tasks, and honors cancel" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data: DataPaths = .{ .root = root, .project = root };
    var env = std.process.Environ.Map.init(a);

    const store = try TaskStore.init(testing.allocator, io, data, &env, "session-locks");
    defer store.deinit();

    const t1 = try store.createTask(a, .{ .subject = "One", .description = "" });
    const t2 = try store.createTask(a, .{ .subject = "Two", .description = "" });

    var lease1 = try store.acquireTaskLease(t1.id, null);
    defer lease1.release();

    // Same task lease is busy.
    try testing.expectError(error.Busy, store.tryAcquireTaskLease(t1.id));

    // Waiting on same task honors cancel.
    var cancel: c.Cancel = .{};
    cancel.set();
    try testing.expectError(error.Canceled, store.acquireTaskLease(t1.id, &cancel));

    // Another task can still be updated while t1 is leased.
    const upd2 = (try store.updateTask(a, t2.id, .{ .status = .in_progress }, null)).?;
    try testing.expectEqual(.in_progress, upd2.status);

    // Atomic write for a long task filename succeeds without exceeding NAME_MAX or leaving tmp files.
    const long_id = @import("../test_util.zig").repeat("t", 230);
    const long_path = try store.taskPath(a, long_id);
    try store.writeFileAtomic(a, long_path, "{}\n");
    try testing.expectEqualStrings("{}\n", util.readFile(a, io, long_path, 64).?);
    var dir = try Io.Dir.cwd().openDir(io, store.dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        try testing.expect(!std.mem.endsWith(u8, e.name, ".tmp"));
    }
}
