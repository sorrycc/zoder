//! The worktrees that agents of this process have open. `worktree.zig` does the
//! work with git; here it is moved to jobs, and here is who holds a worktree
//! while no agent runs in it: an agent that waits for its background commands
//! keeps the lock, because these commands still write there.
//!
//!   make | open -> the agent works -> leave (looks for changes, removes)
//!                                  -> park -> take | leave
//!
//! Main thread, except for the jobs.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const Tasks = @import("../runtime/tasks.zig");
const HookEngine = @import("../hooks/Engine.zig");
const worktree = @import("worktree.zig");
const paths = @import("../permission/paths.zig");
const Allocator = std.mem.Allocator;
const Runtime = c.Runtime;

/// How long an agent that goes on waits until its worktree was checked.
const reopen_limit_ms = 30_000;
const reopen_step_ms = 50;

/// One open worktree. Owns its strings and the lock.
pub const Home = struct {
    arena: std.heap.ArenaAllocator,
    agent_id: []const u8,
    w: worktree.Worktree,
    /// Some files that the agent wrote are not in `w.writes`, so nobody can
    /// tell whether anything would be lost.
    writes_lost: bool = false,
    host: worktree.Host = undefined,
    /// Of the runs that had it. Agents that they started can still write here
    /// when the run is over.
    scopes: std.ArrayList(*c.Scope) = .empty,

    /// From now on what is written in `scope` counts. Main thread.
    pub fn follow(h: *Home, scope: *c.Scope) Allocator.Error!void {
        try h.scopes.append(h.arena.allocator(), scope);
        scope.retain();
        scope.on_write = .{ .ptr = h, .func = expect };
    }

    fn expect(ptr: *anyopaque) void {
        const h: *Home = @ptrCast(@alignCast(ptr));
        worktree.expectWrites(h.arena.allocator(), h.host, &h.w);
    }

    /// Takes over what was written, and lets go of the scopes.
    fn collect(h: *Home) void {
        for (h.scopes.items) |scope| {
            if (scope.writes_lost) h.writes_lost = true;
            h.addWrites(scope.written.keys()) catch {
                h.writes_lost = true;
            };
            scope.on_write = null;
            scope.release();
        }
        h.scopes.clearRetainingCapacity();
        h.w.writes_known = !h.writes_lost;
    }

    /// Files that Write and Edit wrote, in this run or an earlier one.
    fn addWrites(h: *Home, list: []const []const u8) Allocator.Error!void {
        const a = h.arena.allocator();
        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(a, h.w.writes);
        next: for (list) |p| {
            for (h.w.writes) |old| if (std.mem.eql(u8, old, p)) continue :next;
            try out.append(a, try a.dupe(u8, p));
        }
        h.w.writes = out.items;
    }

    fn free(h: *Home, gpa: Allocator) void {
        h.arena.deinit();
        gpa.destroy(h);
    }

    /// Where the agent may work. The checkout it comes from is closed to it in
    /// every mode, and so is that of its parent, which can be another one.
    pub fn workspace(h: *const Home, a: Allocator, parent: *const c.Workspace) error{ OutOfMemory, Unsafe }!c.Workspace {
        const w = &h.w;
        if (w.root.len == 0 or w.mainRoot().len == 0 or w.sourceRoot().len == 0) return error.Unsafe;
        const own = try a.dupe([]const u8, &.{w.root});
        var sealed = try merged(a, &.{ &.{ w.mainRoot(), w.sourceRoot() }, w.more_roots, parent.sealed });
        // `more_roots` is not known any more when a worktree is opened again.
        for (sealed) |dir| {
            if (paths.below(dir, parent.project_root) != null) break;
        } else sealed = try merged(a, &.{ sealed, &.{parent.project_root} });
        return .{
            .root = w.root,
            .project_root = parent.project_root,
            .write_roots = own,
            .read_roots = try merged(a, &.{ own, parent.write_roots, parent.read_roots }),
            .sealed = sealed,
            .clean_git_env = true,
        };
    }

    /// For the first message. The first lines are those of QC.
    pub fn context(h: *const Home, a: Allocator) Allocator.Error![]const u8 {
        const w = &h.w;
        var out: std.ArrayList(u8) = .empty;
        try out.print(a,
            \\<worktree_context>
            \\You are running in an isolated git worktree at: {s}
            \\All file operations should use this directory as the working directory.
            \\The worktree was created from commit {s}.
            \\Changes made here will not affect the main working tree until explicitly merged.
            \\The main working tree is at {s}. Its uncommitted changes are not present here. Translate any path under it to your worktree.
        , .{ w.root, w.base(), w.mainRoot() });
        if (w.subdir_missing) try out.appendSlice(a, "\nThe directory your parent works in does not exist in this commit, so you start at the top of the worktree.");
        if (w.has_submodules) try out.appendSlice(a, "\nSubmodules are not initialized.");
        if (w.links().len > 0) try out.print(a, "\nThese directories are shared with the main working tree: {s}", .{try std.mem.join(a, ", ", w.links())});
        try out.appendSlice(a, "\n</worktree_context>\n");
        return out.items;
    }

    /// What the parent has to know besides the result; null for nothing.
    pub fn note(h: *const Home, a: Allocator, config_dir_name: []const u8, kept: bool) Allocator.Error!?[]const u8 {
        const w = &h.w;
        var out: std.ArrayList(u8) = .empty;
        if (w.differs) try out.print(a, "Note: the worktree starts from {s} ({s}). Uncommitted changes in your checkout are not included.", .{ w.base()[0..@min(w.base().len, 12)], w.base_ref });
        if (w.unignored and kept) try out.print(a, "{s}Do not add {s}/worktrees/ to Git.", .{ if (out.items.len > 0) " " else "", config_dir_name });
        return if (out.items.len > 0) out.items else null;
    }
};

fn merged(a: Allocator, lists: []const []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (lists) |list| next: for (list) |s| {
        for (out.items) |x| if (std.mem.eql(u8, x, s)) continue :next;
        try out.append(a, s);
    };
    return out.items;
}

/// Valid only during the call.
pub const Moved = union(enum) {
    /// Belongs to whoever gets it.
    ok: *Home,
    canceled,
    /// Why there is no worktree. The agent must not work anywhere else.
    failed: []const u8,
};
/// Main thread, exactly once, never from inside `make` or `open`.
pub const MovedCont = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, *Runtime, Moved) void,
};

pub const Homes = struct {
    rt: *Runtime,
    host: worktree.Host,
    settings: worktree.Settings = .{},
    /// Asked whether somebody expects hooks that do not run here.
    hooks: ?*const HookEngine = null,
    /// For stderr; says the same only once.
    warn: ?struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void } = null,
    /// Of agents that wait for their commands, by id.
    parked: std.StringArrayHashMapUnmanaged(*Home) = .empty,
    /// Ids of parked ones that are being checked.
    leaving: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Directories whose repositories were cleaned up.
    swept: std.StringArrayHashMapUnmanaged(void) = .empty,

    /// After `busy` said no, or when the process ends anyway: then what is
    /// still parked stays on the disk.
    pub fn deinit(s: *Homes) void {
        const gpa = s.rt.gpa;
        std.debug.assert(s.leaving.count() == 0);
        for (s.parked.values()) |h| {
            h.collect();
            h.w.lock.close(s.rt.io);
            h.free(gpa);
        }
        s.parked.deinit(gpa);
        s.leaving.deinit(gpa);
        for (s.swept.keys()) |k| gpa.free(k);
        s.swept.deinit(gpa);
    }

    pub fn busy(s: *const Homes) bool {
        return s.parked.count() > 0 or s.leaving.count() > 0;
    }

    fn say(s: *Homes, text: []const u8) void {
        if (s.warn) |w| w.func(w.ptr, text);
    }

    // ---- moving in ----------------------------------------------------------

    const Move = struct {
        s: *Homes,
        home: *Home,
        cont: MovedCont,
        cancel: *const c.Cancel,
        /// For a new one.
        options: worktree.CreateOptions = undefined,
        sweep: bool = false,
        /// For one that exists or existed.
        meta: ?worktree.Meta = null,
        /// This process may still be checking it.
        patient: bool = false,
        diag: []const u8 = "",
        err: ?worktree.ReopenError = null,

        /// On a worker.
        fn work(_: Allocator, m: *Move) Runtime.Result {
            m.home.w = m.get() catch |e| {
                m.err = e;
                return .{};
            };
            return .{};
        }

        fn get(m: *Move) worktree.ReopenError!worktree.Worktree {
            const a = m.home.arena.allocator();
            const h = m.s.host;
            const meta = m.meta orelse {
                if (m.sweep) worktree.sweep(a, h, m.options.cwd, std.Io.Clock.real.now(h.io).toMilliseconds());
                return worktree.create(a, h, m.options, m.cancel, &m.diag);
            };
            var left: u32 = if (m.patient) reopen_limit_ms / reopen_step_ms else 0;
            while (true) : (left -= 1) {
                return worktree.reopen(a, h, meta, m.cancel, &m.diag) catch |e| {
                    if (e != error.Busy or left == 0) return e;
                    try m.cancel.sleep(h.io, reopen_step_ms);
                    continue;
                };
            }
        }

        fn done(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
            const m: *Move = @ptrCast(@alignCast(ctx.?));
            const s = m.s;
            const home = m.home;
            const cont = m.cont;
            const e = m.err orelse {
                rt.gpa.destroy(m);
                // The process of the last run died.
                if (home.w.rec.unrecorded) home.writes_lost = true;
                s.tellAbout(home);
                return cont.func(cont.ctx, rt, .{ .ok = home });
            };
            cont.func(cont.ctx, rt, switch (e) {
                error.Canceled => .canceled,
                error.OutOfMemory => .{ .failed = "Out of memory" },
                else => .{ .failed = m.diag },
            });
            home.free(rt.gpa);
            rt.gpa.destroy(m);
        }
    };

    fn move(s: *Homes, agent_id: []const u8, cancel: *const c.Cancel, cont: MovedCont) Allocator.Error!*Move {
        const gpa = s.rt.gpa;
        const home = try gpa.create(Home);
        errdefer gpa.destroy(home);
        home.* = .{ .arena = .init(gpa), .agent_id = "", .w = undefined, .host = s.host };
        errdefer home.arena.deinit();
        home.agent_id = try home.arena.allocator().dupe(u8, agent_id);
        const m = try gpa.create(Move);
        m.* = .{ .s = s, .home = home, .cont = cont, .cancel = cancel };
        return m;
    }

    fn abandon(s: *Homes, m: *Move) void {
        m.home.free(s.rt.gpa);
        s.rt.gpa.destroy(m);
    }

    /// A new worktree. Strings of `o` are copied; `cancel` must live until the
    /// continuation.
    pub fn make(s: *Homes, o: worktree.CreateOptions, cancel: *const c.Cancel, cont: MovedCont) Allocator.Error!void {
        s.explainHooks();
        const m = try s.move(o.agent_id, cancel, cont);
        errdefer s.abandon(m);
        const a = m.home.arena.allocator();
        m.options = .{
            .agent_id = m.home.agent_id,
            .agent_type = try a.dupe(u8, o.agent_type),
            .session_id = try a.dupe(u8, o.session_id),
            .cwd = try a.dupe(u8, o.cwd),
            .project_root = try a.dupe(u8, o.project_root),
            .settings = s.settings,
        };
        // Once for each repository, before the first.
        if (!s.swept.contains(o.cwd)) {
            const key = try s.rt.gpa.dupe(u8, o.cwd);
            errdefer s.rt.gpa.free(key);
            try s.swept.put(s.rt.gpa, key, {});
            m.sweep = true;
        }
        try s.rt.spawn(.{ .ctx = m, .func = Move.done }, Move.work, m);
    }

    /// The worktree that the agent had before.
    pub fn open(s: *Homes, agent_id: []const u8, path: []const u8, session_id: []const u8, cancel: *const c.Cancel, cont: MovedCont) Allocator.Error!void {
        const m = try s.move(agent_id, cancel, cont);
        errdefer s.abandon(m);
        const a = m.home.arena.allocator();
        m.meta = .{ .path = try a.dupe(u8, path), .session_id = try a.dupe(u8, session_id) };
        m.patient = s.leaving.contains(agent_id);
        try s.rt.spawn(.{ .ctx = m, .func = Move.done }, Move.work, m);
    }

    fn explainHooks(s: *Homes) void {
        const e = s.hooks orelse return;
        for (e.registered.items) |h| if (h.event == .WorktreeCreate or h.event == .WorktreeRemove)
            return s.say("WorktreeCreate/WorktreeRemove hooks are not run for subagent worktrees by zoder; using git worktree.");
    }

    fn tellAbout(s: *Homes, home: *Home) void {
        for (home.w.warnings) |text| s.say(text);
        if (!home.w.unignored) return;
        var buf: [512]u8 = undefined;
        s.say(std.fmt.bufPrint(&buf, "{s}/worktrees/ is not ignored by Git; add it to .gitignore to avoid committing agent worktrees.", .{s.host.config_dir_name}) catch return);
    }

    // ---- moving out ---------------------------------------------------------

    const Leave = struct {
        s: *Homes,
        home: *Home,
        cont: Runtime.Cont,
        look: bool,
        removed: bool = false,

        /// On a worker.
        fn work(_: Allocator, l: *Leave) Runtime.Result {
            const a = l.home.arena.allocator();
            if (l.look) l.removed = worktree.removeIfUnchanged(a, l.s.host, &l.home.w);
            worktree.close(a, l.s.host, &l.home.w);
            return .{};
        }

        fn done(ctx: ?*anyopaque, rt: *Runtime, _: Runtime.Result) void {
            const l: *Leave = @ptrCast(@alignCast(ctx.?));
            if (l.cont.func) |f| f(l.cont.ctx, rt, .{ .ok = l.removed });
            _ = l.s.leaving.swapRemove(l.home.agent_id);
            l.home.free(rt.gpa);
            rt.gpa.destroy(l);
        }
    };

    /// The run is over. Removes the worktree when nothing in it would be lost.
    /// `ok` tells the continuation whether it is gone; `home` is valid until
    /// that returns. `look`: false while a program may still write there.
    pub fn leave(s: *Homes, home: *Home, look: bool, cont: Runtime.Cont) void {
        // What is not known to have been written must not be deleted.
        home.collect();
        s.go(home, look and !home.writes_lost, cont) catch {
            // Without memory it stays as it is. The lock ends here.
            home.w.lock.close(s.rt.io);
            if (cont.func) |f| f(cont.ctx, s.rt, .{ .ok = false });
            _ = s.leaving.swapRemove(home.agent_id);
            home.free(s.rt.gpa);
        };
    }

    fn go(s: *Homes, home: *Home, look: bool, cont: Runtime.Cont) Allocator.Error!void {
        const l = try s.rt.gpa.create(Leave);
        errdefer s.rt.gpa.destroy(l);
        l.* = .{ .s = s, .home = home, .cont = cont, .look = look };
        try s.rt.spawn(.{ .ctx = l, .func = Leave.done }, Leave.work, l);
    }

    // ---- waiting ------------------------------------------------------------

    /// The agent ended, but its commands go on in the worktree.
    pub fn park(s: *Homes, home: *Home) void {
        s.parked.put(s.rt.gpa, home.agent_id, home) catch s.leave(home, false, .{});
    }

    /// For the next run of the agent.
    pub fn take(s: *Homes, agent_id: []const u8) ?*Home {
        return (s.parked.fetchSwapRemove(agent_id) orelse return null).value;
    }

    /// Leaves those whose agents do not wait any more: they were stopped, or
    /// their commands ended without a word, and nobody else works there.
    /// `starting` are agents that go on.
    pub fn tidy(s: *Homes, tasks: *const Tasks, starting: anytype) void {
        var i = s.parked.count();
        while (i > 0) {
            i -= 1;
            const id = s.parked.keys()[i];
            if (starting.contains(id) or tasks.ownsLiveShell(id)) continue;
            if (tasks.worksIn(s.parked.values()[i].w.root)) continue;
            if (tasks.agentById(id)) |t| if (t.status == .running or t.agent.?.waiting_for_shell) continue;
            const home = s.parked.values()[i];
            s.leaving.put(s.rt.gpa, home.agent_id, {}) catch continue; // the next time
            s.parked.swapRemoveAt(i);
            s.leave(home, true, .{});
        }
    }
};

test "worktree home: where the agent may work" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var home: Home = .{ .arena = .init(std.testing.allocator), .agent_id = "a", .w = .{
        .root = "/P/.qoder/worktrees/x",
        .cwd = "/P/.qoder/worktrees/x/sub",
        .rec = .{ .agent_id = "a", .agent_type = "t", .session_id = "s", .path = "/P/.qoder/worktrees/x", .branch = "b", .base = "0123456789012345678901234567890123456789", .common_dir = "/P/.git", .main_root = "/P", .source_root = "/L", .subdir = "sub", .created_ms = 0 },
        .file = "",
        .lock = undefined,
        .differs = true,
        .base_ref = "origin/main",
        .unignored = true,
    } };
    defer home.arena.deinit();
    const parent: c.Workspace = .{ .root = "/L", .project_root = "/L", .write_roots = &.{ "/L", "/more" }, .read_roots = &.{ "/L", "/more", "/docs" }, .sealed = &.{ "/P", "/Q" } };
    const w = try home.workspace(a, &parent);
    try std.testing.expectEqualStrings("/P/.qoder/worktrees/x", try std.mem.join(a, " ", w.write_roots));
    try std.testing.expectEqualStrings("/P/.qoder/worktrees/x /L /more /docs", try std.mem.join(a, " ", w.read_roots));
    try std.testing.expectEqualStrings("/P /L /Q", try std.mem.join(a, " ", w.sealed));
    try std.testing.expect(w.clean_git_env and std.mem.eql(u8, w.project_root, "/L"));
    try std.testing.expectEqualStrings("Note: the worktree starts from 012345678901 (origin/main). Uncommitted changes in your checkout are not included. Do not add .qoder/worktrees/ to Git.", (try home.note(a, ".qoder", true)).?);
    home.w.differs = false;
    try std.testing.expect(try home.note(a, ".qoder", false) == null);
    // Opened again after the parent had moved to another repository.
    const moved = try home.workspace(a, &.{ .root = "/other", .project_root = "/other", .write_roots = &.{"/other"}, .read_roots = &.{"/other"} });
    try std.testing.expectEqualStrings("/P /L /other", try std.mem.join(a, " ", moved.sealed));
    home.w.rec.source_root = "";
    try std.testing.expectError(error.Unsafe, home.workspace(a, &parent));
}
