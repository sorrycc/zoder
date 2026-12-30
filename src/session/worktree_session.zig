//! Main-session worktree lifecycle: EnterWorktree (create/attach), ExitWorktree
//! (keep/remove/inspect), resume restoration, disappeared-worktree handling, and
//! clean shutdown ownership deactivation. Follows QC
//! `services/worktreeSessionService.ts` and `config/worktreeRuntime.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const time = @import("../base/time.zig");
const c = @import("../runtime/contracts.zig");
const worktree = @import("../agent/worktree.zig");
const instructions = @import("../agent/instructions.zig");
const permission_paths = @import("../permission/paths.zig");
const HookEngine = @import("../hooks/Engine.zig");
const McpManager = @import("../mcp/Manager.zig");
const Store = @import("store.zig").Store;
const resume_session = @import("resume.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Active = struct {
    name: []const u8,
    path: []const u8,
    worktree_cwd: []const u8,
    original_cwd: []const u8,
    worktree_branch: ?[]const u8 = null,
    /// Managed branch created for this worktree; only this branch may be deleted on remove.
    created_branch: ?[]const u8 = null,
    original_branch: ?[]const u8 = null,
    original_head_commit: ?[]const u8 = null,
    /// Private git metadata directory (`.git/worktrees/<id>`) for persisting session write logs.
    private_dir: ?[]const u8 = null,
    session_id: []const u8,
    lifecycle: worktree.Lifecycle = .owner,
    hook_based: bool = false,
    entered_existing: bool = false,
};

pub const Warn = struct { ptr: *anyopaque, func: *const fn (*anyopaque, []const u8) void };

pub const Options = struct {
    rt: *c.Runtime,
    scope: ?*c.Scope = null,
    store: ?*Store = null,
    mcp: ?*McpManager = null,
    hooks: ?*HookEngine = null,
    host: worktree.Host,
    settings: worktree.Settings = .{},
    original_cwd: []const u8,
    add_dirs: []const []const u8 = &.{},
    persist_enabled: bool = true,
    warn: ?Warn = null,
};

pub const WorktreeSession = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    rt: *c.Runtime,
    scope: *c.Scope,
    store: *Store,
    mcp: ?*McpManager,
    hooks: ?*HookEngine,
    host: worktree.Host,
    settings: worktree.Settings,
    original_cwd: []const u8,
    base_add_dirs: []const []const u8,
    persist_enabled: bool,
    warn: ?Warn,
    writes_lost: bool = false,
    active: ?Active = null,

    pub fn init(gpa: Allocator, o: Options) Allocator.Error!WorktreeSession {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const orig = try a.dupe(u8, o.original_cwd);
        const dirs = try a.alloc([]const u8, o.add_dirs.len);
        for (dirs, o.add_dirs) |*d, s| d.* = try a.dupe(u8, s);
        return .{
            .gpa = gpa,
            .arena = arena,
            .rt = o.rt,
            .scope = o.scope orelse undefined,
            .store = o.store orelse undefined,
            .mcp = o.mcp,
            .hooks = o.hooks,
            .host = o.host,
            .settings = o.settings,
            .original_cwd = orig,
            .base_add_dirs = dirs,
            .persist_enabled = o.persist_enabled,
            .warn = o.warn,
        };
    }

    pub fn bind(ws: *WorktreeSession, scope: *c.Scope, store: *Store, mcp: ?*McpManager, hooks: ?*HookEngine) void {
        ws.scope = scope;
        ws.store = store;
        ws.mcp = mcp;
        ws.hooks = hooks;
    }

    pub fn deinit(ws: *WorktreeSession) void {
        // `ws.scope` is owned by the caller and may already be released via LIFO defer.
        ws.arena.deinit();
    }

    fn onScopeWrite(ptr: *anyopaque, path: []const u8) void {
        const ws: *WorktreeSession = @ptrCast(@alignCast(ptr));
        const act = ws.active orelse return;
        const priv = act.private_dir orelse return;
        var scratch: std.heap.ArenaAllocator = .init(ws.gpa);
        defer scratch.deinit();
        if (!worktree.recordMainWrite(scratch.allocator(), ws.host, priv, path)) {
            ws.writes_lost = true;
            worktree.recordMainWritesLost(scratch.allocator(), ws.host, priv);
        }
    }

    pub fn activeState(ws: *const WorktreeSession) ?Active {
        return ws.active;
    }

    fn notifyCwdChanged(ws: *WorktreeSession, old_cwd: []const u8, new_cwd: []const u8) void {
        if (std.mem.eql(u8, old_cwd, new_cwd)) return;
        if (ws.hooks) |he| he.fireCwdChanged(ws.scope, old_cwd, new_cwd);
    }

    fn say(ws: *const WorktreeSession, comptime fmt: []const u8, args: anytype) void {
        const w = ws.warn orelse return;
        const text = std.fmt.allocPrint(ws.gpa, fmt, args) catch return;
        defer ws.gpa.free(text);
        w.func(w.ptr, text);
    }

    /// Maps a path inside the active worktree back to the matching relative path
    /// in `original_cwd`, following QC `resolveWorktreeResourcePath`.
    pub fn resolveResourcePath(ws: *const WorktreeSession, a: Allocator, file_path: []const u8) Allocator.Error![]const u8 {
        const act = ws.active orelse return file_path;
        if (permission_paths.below(act.path, file_path) == null) return file_path;
        const rel = permission_paths.below(act.worktree_cwd, file_path) orelse return file_path;
        if (rel.len == 0) return a.dupe(u8, act.original_cwd);
        return std.fs.path.join(a, &.{ act.original_cwd, rel });
    }

    /// Updates `scope.cwd`, `scope.workspace`, `store.header`, and MCP roots.
    /// Strings live in `ws.arena` for the session's lifetime so background workers
    /// holding a snapshot never observe freed memory.
    pub fn applyRuntimeSwitch(ws: *WorktreeSession, new_cwd: []const u8, git_branch: ?[]const u8, in_worktree: bool) Allocator.Error!void {
        const a = ws.arena.allocator();
        const cwd = try a.dupe(u8, new_cwd);
        const branch = if (git_branch) |b| (if (b.len > 0) try a.dupe(u8, b) else null) else null;

        var roots: std.ArrayList([]const u8) = .empty;
        try roots.append(a, cwd);
        for (ws.base_add_dirs) |dir| {
            if (!permission_paths.same(dir, cwd)) try roots.append(a, dir);
        }
        const slice = roots.items;
        ws.scope.cwd = cwd;
        ws.scope.workspace = .{
            .root = cwd,
            .project_root = ws.original_cwd,
            .write_roots = slice,
            .read_roots = slice,
            .sealed = &.{},
            .clean_git_env = in_worktree,
        };
        ws.scope.on_write_path = if (in_worktree) .{ .ptr = ws, .func = WorktreeSession.onScopeWrite } else null;
        ws.store.setLocation(cwd, branch);
        if (ws.mcp) |m| m.setRoots(slice, cwd);
    }

    fn dupeActive(ws: *WorktreeSession, info: worktree.MainWorktreeInfo) Allocator.Error!Active {
        const a = ws.arena.allocator();
        return .{
            .name = try a.dupe(u8, info.name),
            .path = try a.dupe(u8, info.path),
            .worktree_cwd = try a.dupe(u8, info.worktree_cwd),
            .original_cwd = try a.dupe(u8, info.original_cwd),
            .worktree_branch = if (info.worktree_branch) |b| try a.dupe(u8, b) else null,
            .created_branch = if (info.created_branch) |b| try a.dupe(u8, b) else null,
            .original_branch = if (info.original_branch) |b| try a.dupe(u8, b) else null,
            .original_head_commit = if (info.original_head_commit) |h| try a.dupe(u8, h) else null,
            .private_dir = if (info.private_dir) |p| try a.dupe(u8, p) else null,
            .session_id = try a.dupe(u8, ws.scope.session_id),
            .lifecycle = info.lifecycle,
            .hook_based = info.hook_based,
            .entered_existing = info.entered_existing,
        };
    }

    /// Writes a QC-compatible `worktree-state` transcript line.
    pub fn recordState(ws: *WorktreeSession, act: ?Active, pending_exit: bool) error{ OutOfMemory, NoPersistence }!void {
        if (!ws.persist_enabled) return error.NoPersistence;
        if (ws.store.writer == null) return error.NoPersistence;
        var scratch: std.heap.ArenaAllocator = .init(ws.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const ts = try time.iso(a, Io.Clock.real.now(ws.rt.io).toMilliseconds());
        if (act) |st| {
            var obj = try json.object(a, .{
                .originalCwd = st.original_cwd,
                .worktreePath = st.path,
                .worktreeCwd = st.worktree_cwd,
                .worktreeName = st.name,
                .sessionId = st.session_id,
                .lifecycle = @as([]const u8, @tagName(st.lifecycle)),
                .hookBased = st.hook_based,
                .enteredExisting = st.entered_existing,
            });
            if (st.worktree_branch) |b| try json.put(a, &obj, "worktreeBranch", .{ .string = b });
            if (st.original_branch) |b| try json.put(a, &obj, "originalBranch", .{ .string = b });
            if (st.original_head_commit) |h| try json.put(a, &obj, "originalHeadCommit", .{ .string = h });
            try ws.store.note(.{
                .type = "worktree-state",
                .sessionId = ws.scope.session_id,
                .worktreeSession = obj,
                .timestamp = ts,
            });
        } else if (pending_exit) {
            try ws.store.note(.{
                .type = "worktree-state",
                .sessionId = ws.scope.session_id,
                .worktreeSession = @as(json.Value, .null),
                .pendingExit = true,
                .timestamp = ts,
            });
        } else {
            try ws.store.note(.{
                .type = "worktree-state",
                .sessionId = ws.scope.session_id,
                .worktreeSession = @as(json.Value, .null),
                .timestamp = ts,
            });
        }
    }

    // ---- resume & shutdown --------------------------------------------------

    /// Projects a source session's worktree state into an attached fork state,
    /// matching QC `toAttachedForkWorktreeSession`: the fork continues inside
    /// the same checkout with its own `session_id` but never inherits owner
    /// cleanup rights.
    pub fn toAttachedForkWorktreeSession(
        source: resume_session.WorktreeState,
        fork_session_id: []const u8,
    ) resume_session.WorktreeState {
        var attached = source;
        attached.session_id = fork_session_id;
        attached.lifecycle = .attached;
        return attached;
    }

    /// Restores a persisted `worktree-state` on `--resume` / `--continue`.
    /// If the worktree disappeared, warns, records `worktreeSession: null` with
    /// `pendingExit: true`, and stays in `original_cwd`.
    pub fn restoreOnResume(ws: *WorktreeSession, state: resume_session.WorktreeState) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(ws.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const io = ws.rt.io;

        const wt_ok = blk: {
            const real_wt = Io.Dir.cwd().realPathFileAlloc(io, state.worktree_path, a) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                break :blk false;
            };
            const st1 = Io.Dir.cwd().statFile(io, real_wt, .{}) catch break :blk false;
            if (st1.kind != .directory) break :blk false;
            const real_cwd = Io.Dir.cwd().realPathFileAlloc(io, state.worktree_cwd, a) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                break :blk false;
            };
            const st2 = Io.Dir.cwd().statFile(io, real_cwd, .{}) catch break :blk false;
            if (st2.kind != .directory) break :blk false;
            if (permission_paths.below(real_wt, real_cwd) == null) break :blk false;
            if (!state.hook_based) {
                // Verify the linked worktree registration is still intact, not just a stale `.git` file.
                if (!try worktree.isLinkedWorktree(a, ws.host, real_wt)) break :blk false;
            }
            break :blk true;
        };

        if (!wt_ok) {
            ws.say("Warning: worktree at {s} no longer exists; continuing in {s}.", .{ state.worktree_path, state.original_cwd });
            ws.active = null;
            ws.recordState(null, true) catch {};
            return;
        }

        var lifecycle: worktree.Lifecycle = switch (state.lifecycle) {
            .owner => .owner,
            .attached => .attached,
        };
        if (lifecycle == .owner) {
            const claimed = try worktree.reclaimMainOwner(a, ws.host, state.worktree_path, ws.scope.session_id, state.hook_based, state.original_cwd);
            if (claimed != .owned) {
                ws.say("Warning: worktree at {s} is no longer owned by this session; continuing in attached mode.", .{state.worktree_path});
                lifecycle = .attached;
            }
        }

        const has_git = !state.hook_based or util.exists(io, try std.fs.path.join(a, &.{ state.worktree_path, ".git" }));
        const raw_live = if (has_git) (instructions.gitBranch(a, io, state.worktree_cwd) catch null) else null;
        const live_branch = if (raw_live) |b| (if (b.len > 0 and !std.mem.eql(u8, b, "HEAD")) b else state.worktree_branch) else state.worktree_branch;
        // For git worktrees, read the recorded base commit and managed branch from
        // private git metadata rather than trusting a live switched-to HEAD branch.
        const recorded_base = if (state.hook_based)
            state.original_head_commit
        else
            try worktree.readWorktreeBase(a, ws.host, state.worktree_path);
        const created_branch = if (!state.hook_based and lifecycle == .owner)
            try worktree.readWorktreeManagedBranch(a, ws.host, state.worktree_path, state.worktree_name)
        else
            null;
        const private_dir = try worktree.readWorktreePrivateDir(a, ws.host, state.worktree_path);
        const info: worktree.MainWorktreeInfo = .{
            .name = state.worktree_name,
            .path = state.worktree_path,
            .worktree_cwd = state.worktree_cwd,
            .original_cwd = state.original_cwd,
            .worktree_branch = live_branch,
            .created_branch = created_branch,
            .original_branch = state.original_branch,
            .original_head_commit = recorded_base,
            .private_dir = private_dir,
            .lifecycle = lifecycle,
            .created = false,
            .entered_existing = state.entered_existing,
            .hook_based = state.hook_based,
        };
        ws.active = try ws.dupeActive(info);
        ws.scope.resetWrites();
        ws.writes_lost = false;
        try ws.applyRuntimeSwitch(ws.active.?.worktree_cwd, ws.active.?.worktree_branch, true);
    }

    /// Settles an interrupted exit (`worktreeSession: { ..., pendingExit: true }`)
    /// on resume: never re-enters the worktree, releases any lingering ownership
    /// held by this session, restores `original_cwd`, and clears transcript state.
    pub fn settlePendingExit(ws: *WorktreeSession, state: resume_session.WorktreeState) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(ws.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const io = ws.rt.io;
        ws.active = null;

        if (state.session_id.len == 0 or std.mem.eql(u8, state.session_id, ws.scope.session_id)) {
            worktree.releaseMainOwner(a, ws.host, state.worktree_path, ws.scope.session_id, state.hook_based);
        }

        const orig_ok = blk: {
            const st = Io.Dir.cwd().statFile(io, state.original_cwd, .{}) catch break :blk false;
            break :blk st.kind == .directory;
        };
        if (orig_ok and !permission_paths.same(ws.scope.cwd, state.original_cwd)) {
            const orig_branch = instructions.gitBranch(a, io, state.original_cwd) catch null;
            try ws.applyRuntimeSwitch(state.original_cwd, orig_branch, false);
        }
        ws.recordState(null, false) catch {};
    }

    /// Deactivates live PID ownership (`ownerPid: 0`) on process shutdown so
    /// the worktree stays on disk and can be resumed later.
    pub fn releaseOnShutdown(ws: *WorktreeSession) void {
        const act = ws.active orelse return;
        if (act.lifecycle != .owner) return;
        var scratch: std.heap.ArenaAllocator = .init(ws.gpa);
        defer scratch.deinit();
        worktree.deactivateMainOwner(scratch.allocator(), ws.host, act.path, act.session_id, act.hook_based);
    }

    // ---- Startup worktree request (--worktree / inherited env) --------------

    pub const env_handled = "QODER_CLI_WORKTREE_HANDLED";
    pub const env_info = "QODER_CLI_WORKTREE_INFO";

    pub const StartupRequest = union(enum) {
        create: struct {
            /// Raw value from `--worktree` ("" means auto-generate a slug).
            raw_name: []const u8,
            original_cwd: []const u8,
        },
        restore_inherited: resume_session.WorktreeState,
    };

    pub const ResolveStartupResult = union(enum) {
        none,
        request: StartupRequest,
        err: []const u8,
    };

    /// Resolves a startup worktree request from inherited environment variables
    /// (`QODER_CLI_WORKTREE_HANDLED=1` + `QODER_CLI_WORKTREE_INFO`) or an
    /// explicit `--worktree` CLI flag, matching QC `worktreeStartupRequest.ts`.
    pub fn resolveStartupRequest(
        a: Allocator,
        env: *const std.process.Environ.Map,
        requested_name: ?[]const u8,
        original_cwd: []const u8,
        strict: bool,
    ) Allocator.Error!ResolveStartupResult {
        if (std.mem.eql(u8, util.getenv(env, env_handled), "1")) {
            const raw_info = util.getenv(env, env_info);
            const parsed = parseInheritedState(a, raw_info, original_cwd) orelse {
                if (!strict) return .none;
                return .{ .err = "Invalid inherited worktree information. Clear the worktree environment variables or repair the launch configuration before retrying." };
            };
            return .{ .request = .{ .restore_inherited = parsed } };
        }
        if (requested_name) |name| {
            return .{ .request = .{ .create = .{ .raw_name = name, .original_cwd = original_cwd } } };
        }
        return .none;
    }

    fn parseInheritedState(a: Allocator, serialized: []const u8, fallback_original_cwd: []const u8) ?resume_session.WorktreeState {
        if (serialized.len == 0) return null;
        const v = json.parseOrNull(a, serialized) orelse return null;
        if (v != .object) return null;
        const wt_name = json.str(v, "name");
        const wt_path = json.str(v, "path");
        if (wt_name.len == 0 or wt_path.len == 0 or !std.fs.path.isAbsolute(wt_path)) return null;
        const raw_orig = json.str(v, "originalCwd");
        const orig = if (raw_orig.len > 0) raw_orig else fallback_original_cwd;
        const raw_cwd = json.str(v, "worktreeCwd");
        const wt_branch = json.str(v, "worktreeBranch");
        const orig_branch = json.str(v, "originalBranch");
        const raw_head = json.str(v, "originalHeadCommit");
        const raw_base = json.str(v, "baseSha");
        const head = if (raw_head.len > 0) raw_head else if (raw_base.len > 0) raw_base else "";
        const sid = json.str(v, "sessionId");
        return .{
            .original_cwd = orig,
            .worktree_path = wt_path,
            .worktree_cwd = raw_cwd,
            .worktree_name = wt_name,
            .worktree_branch = if (wt_branch.len > 0) wt_branch else null,
            .original_branch = if (orig_branch.len > 0) orig_branch else null,
            .original_head_commit = if (head.len > 0) head else null,
            .session_id = if (sid.len > 0) sid else "inherited",
            .lifecycle = .attached,
            .hook_based = json.boolean(v, "hookBased"),
            .entered_existing = true,
        };
    }

    pub const StartupOutcome = union(enum) {
        ok,
        err: []const u8,
    };

    /// Applies a startup worktree request synchronously (pumping the runtime
    /// until the git/hook job finishes) before the first turn starts.
    pub fn applyStartupRequest(ws: *WorktreeSession, a: Allocator, env: ?*std.process.Environ.Map, req: StartupRequest) Allocator.Error!StartupOutcome {
        if (!ws.persist_enabled or ws.store.writer == null) {
            return .{ .err = "Worktree entry requires session persistence." };
        }
        if (env) |m| {
            _ = m.swapRemove(env_handled);
            _ = m.swapRemove(env_info);
        }
        switch (req) {
            .restore_inherited => |raw_state| {
                const io = ws.rt.io;
                const real_wt = Io.Dir.cwd().realPathFileAlloc(io, raw_state.worktree_path, a) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .err = try std.fmt.allocPrint(a, "Inherited worktree path does not exist: {s}", .{raw_state.worktree_path}) },
                };
                const wt_st = Io.Dir.cwd().statFile(io, real_wt, .{}) catch {
                    return .{ .err = try std.fmt.allocPrint(a, "Inherited worktree path is not accessible: {s}", .{raw_state.worktree_path}) };
                };
                if (wt_st.kind != .directory) {
                    return .{ .err = try std.fmt.allocPrint(a, "Inherited worktree path is not a directory: {s}", .{raw_state.worktree_path}) };
                }
                var state = raw_state;
                state.worktree_path = real_wt;
                state.session_id = ws.scope.session_id;
                state.lifecycle = .attached;
                state.entered_existing = true;
                if (state.worktree_cwd.len == 0) {
                    const sub = (worktree.repoSubdir(a, ws.host, state.original_cwd) catch null) orelse "";
                    state.worktree_cwd = if (sub.len > 0)
                        try std.fs.path.join(a, &.{ real_wt, sub })
                    else
                        real_wt;
                }
                const real_cwd = Io.Dir.cwd().realPathFileAlloc(io, state.worktree_cwd, a) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .err = "Persisted worktreeCwd is not an accessible directory." },
                };
                const cwd_st = Io.Dir.cwd().statFile(io, real_cwd, .{}) catch {
                    return .{ .err = "Persisted worktreeCwd is not an accessible directory." };
                };
                if (cwd_st.kind != .directory or permission_paths.below(real_wt, real_cwd) == null) {
                    return .{ .err = "Persisted worktreeCwd is outside the worktree." };
                }
                state.worktree_cwd = real_cwd;
                try ws.restoreOnResume(state);
                if (ws.active) |act| {
                    ws.recordState(act, false) catch {};
                    return .ok;
                }
                return .{ .err = try std.fmt.allocPrint(a, "Inherited worktree at {s} is not a valid linked worktree.", .{real_wt}) };
            },
            .create => |cr| {
                const trimmed = util.trimSpace(cr.raw_name);
                var slug: []const u8 = "";
                var pr_number: ?u64 = null;
                if (trimmed.len == 0) {
                    slug = try worktree.randomSlug(a, ws.rt.io);
                } else if (worktree.parsePRReference(trimmed)) |pr| {
                    pr_number = if (pr > 0) pr else null;
                    slug = try std.fmt.allocPrint(a, "pr-{d}", .{pr});
                } else {
                    if (try worktree.slugProblem(a, trimmed)) |why| {
                        return .{ .err = why };
                    }
                    slug = trimmed;
                }

                const Wait = struct {
                    a: Allocator,
                    done: bool = false,
                    out: StartupOutcome = .ok,

                    fn on(ctx: *anyopaque, _: *c.Runtime, outcome: EnterOutcome) void {
                        const w: *@This() = @ptrCast(@alignCast(ctx));
                        w.out = switch (outcome) {
                            .ok => .ok,
                            .err => |msg| .{ .err = w.a.dupe(u8, msg) catch msg },
                            .not_git_repo => |msg| .{ .err = w.a.dupe(u8, msg) catch msg },
                        };
                        w.done = true;
                    }
                };
                var wait: Wait = .{ .a = a };
                try ws.enter(.{ .create = .{ .slug = slug, .pr_number = pr_number } }, &ws.rt.root_cancel, .{ .ctx = &wait, .func = Wait.on });
                ws.rt.pumpUntil(&wait.done);
                return wait.out;
            },
        }
    }

    // ---- EnterWorktree (async) ----------------------------------------------

    pub const CreateRequest = struct {
        slug: []const u8,
        pr_number: ?u64 = null,
    };

    pub const EnterRequest = union(enum) {
        create: CreateRequest,
        attach: []const u8, // path
    };

    pub const EnterOutcome = union(enum) {
        ok: struct {
            active: Active,
            created: bool,
            before_cwd: []const u8,
            was_in_worktree: bool,
            before_is_git: bool = true,
            after_is_git: bool = true,
            previous_path: ?[]const u8 = null,
            warning: ?[]const u8 = null,
        },
        err: []const u8,
        not_git_repo: []const u8,
    };

    pub const EnterCont = struct {
        ctx: *anyopaque,
        func: *const fn (*anyopaque, *c.Runtime, EnterOutcome) void,
    };

    pub fn enter(ws: *WorktreeSession, req: EnterRequest, cancel: *const c.Cancel, cont: EnterCont) Allocator.Error!void {
        if (!ws.persist_enabled or ws.store.writer == null) {
            return ws.finishEnterSoon(cont, .{ .err = "Worktree entry requires session persistence. Enable session persistence and retry." });
        }

        // Hook-based creation when a WorktreeCreate hook is configured.
        if (req == .create) {
            if (ws.hooks) |he| if (he.hasEvent(.WorktreeCreate)) {
                return ws.enterViaHook(req.create.slug, cont);
            };
        }

        const job = try ws.gpa.create(EnterJob);
        errdefer ws.gpa.destroy(job);
        job.* = .{
            .ws = ws,
            .arena = .init(ws.gpa),
            .req = undefined,
            .cancel = cancel,
            .cont = cont,
            .prev_active = ws.active,
            .current_cwd = "",
            .session_id = "",
        };
        errdefer job.arena.deinit();
        const a = job.arena.allocator();
        job.current_cwd = try a.dupe(u8, ws.scope.cwd);
        job.session_id = try a.dupe(u8, ws.scope.session_id);
        job.req = switch (req) {
            .create => |cr| .{ .create = .{ .slug = try a.dupe(u8, cr.slug), .pr_number = cr.pr_number } },
            .attach => |p| .{ .attach = try a.dupe(u8, p) },
        };
        try ws.rt.spawn(.{ .ctx = job, .func = EnterJob.done }, EnterJob.work, job);
    }

    const EnterJob = struct {
        ws: *WorktreeSession,
        arena: std.heap.ArenaAllocator,
        req: EnterRequest,
        cancel: *const c.Cancel,
        cont: EnterCont,
        prev_active: ?Active,
        current_cwd: []const u8,
        session_id: []const u8,
        info: ?worktree.MainWorktreeInfo = null,
        before_is_git: bool = true,
        after_is_git: bool = true,
        diag: []const u8 = "",
        not_git_repo: bool = false,

        fn sameDir(a: Allocator, io: Io, lhs: []const u8, rhs: []const u8) bool {
            const rl = Io.Dir.cwd().realPathFileAlloc(io, lhs, a) catch lhs;
            const rr = Io.Dir.cwd().realPathFileAlloc(io, rhs, a) catch rhs;
            return permission_paths.same(rl, rr);
        }

        fn work(_: Allocator, j: *EnterJob) c.Runtime.Result {
            const a = j.arena.allocator();
            const ws = j.ws;
            j.before_is_git = (worktree.repoSubdir(a, ws.host, j.current_cwd) catch null) != null;
            j.info = switch (j.req) {
                .create => |cr| worktree.createMain(a, ws.host, .{
                    .slug = cr.slug,
                    .session_id = j.session_id,
                    .original_cwd = ws.original_cwd,
                    .settings = ws.settings,
                    .pr_number = cr.pr_number,
                }, j.cancel, &j.diag) catch null,
                .attach => |target| worktree.attachMain(a, ws.host, .{
                    .target_path = target,
                    .current_cwd = j.current_cwd,
                    .original_cwd = ws.original_cwd,
                    .session_id = j.session_id,
                    .active_worktree_path = if (j.prev_active) |p| p.path else null,
                }, j.cancel, &j.diag) catch |e| blk: {
                    if (e == error.NotARepository) j.not_git_repo = sameDir(a, ws.host.io, j.current_cwd, ws.original_cwd);
                    break :blk null;
                },
            };
            if (j.info) |inf| {
                j.after_is_git = !inf.hook_based or (worktree.repoSubdir(a, ws.host, inf.worktree_cwd) catch null) != null;
            }
            return .{};
        }

        fn done(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const j: *EnterJob = @ptrCast(@alignCast(ctx.?));
            const ws = j.ws;
            const cont = j.cont;
            const info = j.info orelse {
                const msg = if (j.diag.len > 0) j.diag else "Failed to create or enter worktree.";
                cont.func(cont.ctx, rt, if (j.not_git_repo) .{ .not_git_repo = msg } else .{ .err = msg });
                j.arena.deinit();
                ws.gpa.destroy(j);
                return;
            };
            for (info.warnings) |w| ws.say("{s}", .{w});
            const compensate_branch = if (info.branch_existed) null else info.created_branch;
            const act = ws.dupeActive(info) catch {
                if (info.created)
                    worktree.compensateMain(j.arena.allocator(), ws.host, info.path, compensate_branch, ws.original_cwd)
                else if (info.reclaimed_owner)
                    worktree.rollbackMainOwner(j.arena.allocator(), ws.host, info.path, j.session_id, info.previous_owner);
                cont.func(cont.ctx, rt, .{ .err = "Out of memory" });
                j.arena.deinit();
                ws.gpa.destroy(j);
                return;
            };
            const prev_cwd = ws.scope.cwd;
            const prev_ws = ws.scope.workspace;
            const prev_hdr = ws.store.header;
            const prev_act = ws.active;

            ws.applyRuntimeSwitch(act.worktree_cwd, act.worktree_branch, true) catch {
                if (info.created)
                    worktree.compensateMain(j.arena.allocator(), ws.host, info.path, compensate_branch, ws.original_cwd)
                else if (info.reclaimed_owner)
                    worktree.rollbackMainOwner(j.arena.allocator(), ws.host, info.path, j.session_id, info.previous_owner);
                cont.func(cont.ctx, rt, .{ .err = "Out of memory" });
                j.arena.deinit();
                ws.gpa.destroy(j);
                return;
            };
            ws.recordState(act, false) catch {
                // Roll back runtime state and compensate newly created worktree or reclaimed ownership.
                ws.scope.cwd = prev_cwd;
                ws.scope.workspace = prev_ws;
                ws.scope.on_write_path = if (prev_act != null) .{ .ptr = ws, .func = WorktreeSession.onScopeWrite } else null;
                ws.store.header = prev_hdr;
                ws.active = prev_act;
                if (ws.mcp) |m| m.setRoots(prev_ws.write_roots, prev_cwd);
                if (info.created)
                    worktree.compensateMain(j.arena.allocator(), ws.host, info.path, compensate_branch, ws.original_cwd)
                else if (info.reclaimed_owner)
                    worktree.rollbackMainOwner(j.arena.allocator(), ws.host, info.path, j.session_id, info.previous_owner);
                cont.func(cont.ctx, rt, .{ .err = "Worktree state requires an active transcript writer and session persistence." });
                j.arena.deinit();
                ws.gpa.destroy(j);
                return;
            };
            // Release the previous owned worktree only after the new state is persisted.
            if (j.prev_active) |prev| if (prev.lifecycle == .owner) {
                worktree.releaseMainOwner(j.arena.allocator(), ws.host, prev.path, prev.session_id, prev.hook_based);
            };
            ws.active = act;
            ws.scope.resetWrites();
            ws.writes_lost = false;
            ws.notifyCwdChanged(prev_cwd, act.worktree_cwd);
            const warning = if (info.warnings.len > 0) std.mem.join(j.arena.allocator(), " ", info.warnings) catch null else null;
            cont.func(cont.ctx, rt, .{ .ok = .{
                .active = act,
                .created = info.created,
                .before_cwd = prev_cwd,
                .was_in_worktree = prev_act != null,
                .before_is_git = j.before_is_git,
                .after_is_git = j.after_is_git,
                .previous_path = if (j.prev_active) |p| p.path else null,
                .warning = warning,
            } });
            j.arena.deinit();
            ws.gpa.destroy(j);
        }
    };

    const HookEnter = struct {
        ws: *WorktreeSession,
        arena: std.heap.ArenaAllocator,
        slug: []const u8,
        cont: EnterCont,

        fn onHook(ctx: ?*anyopaque, rt: *c.Runtime, o: *const c.HookOutcome) void {
            const h: *HookEnter = @ptrCast(@alignCast(ctx.?));
            defer {
                h.arena.deinit();
                h.ws.gpa.destroy(h);
            }
            const a = h.arena.allocator();
            const ws = h.ws;
            if (!o.ran) {
                const why = if (o.hook_errors.len > 0) o.hook_errors else "no successful output";
                const msg = std.fmt.allocPrint(a, "WorktreeCreate hook failed: {s}", .{why}) catch "WorktreeCreate hook failed";
                return h.cont.func(h.cont.ctx, rt, .{ .err = msg });
            }
            const candidate = util.trimSpace(o.worktree_path);
            if (candidate.len == 0) {
                return h.cont.func(h.cont.ctx, rt, .{ .err = "WorktreeCreate hook succeeded but returned no worktree path" });
            }
            if (!std.fs.path.isAbsolute(candidate)) {
                const msg = std.fmt.allocPrint(a, "WorktreeCreate hook must return an absolute path; received \"{s}\".", .{o.worktree_path}) catch "WorktreeCreate hook must return an absolute path";
                return h.cont.func(h.cont.ctx, rt, .{ .err = msg });
            }
            const real = Io.Dir.cwd().realPathFileAlloc(ws.rt.io, candidate, a) catch |e| {
                const msg = std.fmt.allocPrint(a, "WorktreeCreate hook returned an invalid worktree path \"{s}\": {t}", .{ o.worktree_path, e }) catch "WorktreeCreate hook returned an invalid worktree path";
                return h.cont.func(h.cont.ctx, rt, .{ .err = msg });
            };
            const st = Io.Dir.cwd().statFile(ws.rt.io, real, .{}) catch |e| {
                const msg = std.fmt.allocPrint(a, "WorktreeCreate hook returned an invalid worktree path \"{s}\": {t}", .{ o.worktree_path, e }) catch "WorktreeCreate hook returned an invalid worktree path";
                return h.cont.func(h.cont.ctx, rt, .{ .err = msg });
            };
            if (st.kind != .directory) {
                const msg = std.fmt.allocPrint(a, "WorktreeCreate hook returned an invalid worktree path \"{s}\": not a directory", .{o.worktree_path}) catch "WorktreeCreate hook returned an invalid worktree path";
                return h.cont.func(h.cont.ctx, rt, .{ .err = msg });
            }
            const claimed = worktree.claimMainOwner(a, ws.host, real, ws.scope.session_id, true, ws.original_cwd) catch .unavailable;
            const lc: worktree.Lifecycle = if (claimed == .owned) .owner else .attached;
            const dot_git = std.fs.path.join(a, &.{ real, ".git" }) catch "";
            const has_git = dot_git.len > 0 and util.exists(ws.rt.io, dot_git);
            const raw_branch = if (has_git) (instructions.gitBranch(a, ws.rt.io, real) catch null) else null;
            const branch = if (raw_branch) |b| (if (b.len > 0 and !std.mem.eql(u8, b, "HEAD")) b else null) else null;
            const orig_branch = instructions.gitBranch(a, ws.rt.io, ws.original_cwd) catch null;
            const private_dir = if (has_git) (worktree.readWorktreePrivateDir(a, ws.host, real) catch null) else null;
            const info: worktree.MainWorktreeInfo = .{
                .name = h.slug,
                .path = real,
                .worktree_cwd = real,
                .original_cwd = ws.original_cwd,
                .worktree_branch = branch,
                .original_branch = orig_branch,
                .private_dir = private_dir,
                .lifecycle = lc,
                .created = true,
                .entered_existing = false,
                .hook_based = true,
            };
            const prev_cwd = ws.scope.cwd;
            const prev_ws = ws.scope.workspace;
            const prev_hdr = ws.store.header;
            const prev_act = ws.active;
            const was_in_wt = prev_act != null;
            const act = ws.dupeActive(info) catch return h.cont.func(h.cont.ctx, rt, .{ .err = "Out of memory" });
            ws.applyRuntimeSwitch(act.worktree_cwd, act.worktree_branch, true) catch return h.cont.func(h.cont.ctx, rt, .{ .err = "Out of memory" });
            const before_is_git = (worktree.repoSubdir(a, ws.host, prev_cwd) catch null) != null;
            const after_is_git = (worktree.repoSubdir(a, ws.host, act.worktree_cwd) catch null) != null;
            ws.recordState(act, false) catch {
                // Roll back runtime state so the session is never stranded in the hook worktree.
                ws.scope.cwd = prev_cwd;
                ws.scope.workspace = prev_ws;
                ws.scope.on_write_path = if (prev_act != null) .{ .ptr = ws, .func = WorktreeSession.onScopeWrite } else null;
                ws.store.header = prev_hdr;
                ws.active = prev_act;
                if (ws.mcp) |m| m.setRoots(prev_ws.write_roots, prev_cwd);
                worktree.releaseMainOwner(a, ws.host, act.path, act.session_id, true);
                if (ws.hooks) |he| if (he.hasEvent(.WorktreeRemove)) {
                    if (json.object(a, .{ .worktree_path = act.path })) |payload| {
                        const hi = he.hooks();
                        hi.fire(hi.ptr, ws.scope, .WorktreeRemove, payload, .{ .ctx = null, .func = ignoreHookOutcome });
                    } else |_| {}
                };
                return h.cont.func(h.cont.ctx, rt, .{ .err = "Worktree state requires an active transcript writer and session persistence." });
            };
            if (prev_act) |prev| if (prev.lifecycle == .owner) {
                worktree.releaseMainOwner(a, ws.host, prev.path, prev.session_id, prev.hook_based);
            };
            ws.active = act;
            ws.scope.resetWrites();
            ws.writes_lost = false;
            ws.notifyCwdChanged(prev_cwd, act.worktree_cwd);
            h.cont.func(h.cont.ctx, rt, .{ .ok = .{
                .active = act,
                .created = true,
                .before_cwd = prev_cwd,
                .was_in_worktree = was_in_wt,
                .before_is_git = before_is_git,
                .after_is_git = after_is_git,
            } });
        }
    };

    fn enterViaHook(ws: *WorktreeSession, slug: []const u8, cont: EnterCont) Allocator.Error!void {
        const h = try ws.gpa.create(HookEnter);
        errdefer ws.gpa.destroy(h);
        h.* = .{ .ws = ws, .arena = .init(ws.gpa), .slug = "", .cont = cont };
        errdefer h.arena.deinit();
        const a = h.arena.allocator();
        h.slug = try a.dupe(u8, slug);
        const he = ws.hooks.?;
        const payload = try json.object(a, .{ .name = h.slug });
        const hooks_iface = he.hooks();
        hooks_iface.fire(hooks_iface.ptr, ws.scope, .WorktreeCreate, payload, .{ .ctx = h, .func = HookEnter.onHook });
    }

    fn finishEnterSoon(ws: *WorktreeSession, cont: EnterCont, out: EnterOutcome) Allocator.Error!void {
        const Box = struct {
            gpa: Allocator,
            cont: EnterCont,
            out: EnterOutcome,
            fn on(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
                const b: *@This() = @ptrCast(@alignCast(ctx.?));
                b.cont.func(b.cont.ctx, rt, b.out);
                b.gpa.destroy(b);
            }
        };
        const b = try ws.gpa.create(Box);
        b.* = .{ .gpa = ws.gpa, .cont = cont, .out = out };
        ws.rt.complete(.{ .ctx = b, .func = Box.on }, .{});
    }

    // ---- ExitWorktree (async) -----------------------------------------------

    pub const ExitAction = enum { keep, remove };

    pub const ExitOutcome = union(enum) {
        kept: struct { worktree_path: []const u8, original_cwd: []const u8, before_cwd: []const u8, branch: ?[]const u8, before_is_git: bool = true, after_is_git: bool = true },
        removed: struct { worktree_path: []const u8, original_cwd: []const u8, before_cwd: []const u8, branch: ?[]const u8, before_is_git: bool = true, after_is_git: bool = true },
        partial: struct {
            action: ExitAction,
            worktree_path: []const u8,
            original_cwd: []const u8,
            before_cwd: []const u8,
            branch: ?[]const u8,
            message: []const u8,
            checkout_removed: bool = false,
            kept_branch: ?[]const u8 = null,
            before_is_git: bool = true,
            after_is_git: bool = true,
        },
        /// Non-error refusal (changes present, unverified, not owner).
        refused: []const u8,
        /// No active worktree session to exit (model-facing tool error).
        no_active: []const u8,
        /// Hard failure (session stays in worktree).
        failed: []const u8,
    };

    pub const ExitCont = struct {
        ctx: *anyopaque,
        func: *const fn (*anyopaque, *c.Runtime, ExitOutcome) void,
    };

    pub fn exit(ws: *WorktreeSession, action: ExitAction, discard_changes: bool, cont: ExitCont) Allocator.Error!void {
        const act = ws.active orelse return ws.finishExitSoon(cont, .{
            .no_active = "No-op: there is no active EnterWorktree session to exit. This tool only operates on worktrees created by EnterWorktree in the current session — it will not touch worktrees created manually or in a previous session. No filesystem changes were made.",
        });
        if (act.original_cwd.len == 0) return ws.finishExitSoon(cont, .{
            .refused = "No restorable worktree session is active. The current worktree does not record the directory used before entering it, so ExitWorktree will not guess a destination or change session state.",
        });
        if (action == .remove and (act.lifecycle != .owner or !std.mem.eql(u8, act.session_id, ws.scope.session_id))) {
            const msg = try std.fmt.allocPrint(ws.arena.allocator(), "This session does not own the worktree at {s}, so ExitWorktree will not remove it. Use action \"keep\" to return to {s}, then remove it manually if appropriate.", .{ act.path, act.original_cwd });
            return ws.finishExitSoon(cont, .{ .refused = msg });
        }

        // Hook-based removal with discard_changes: run WorktreeRemove hook directly.
        // Without discard_changes, inspect on a worker thread first via ExitJob (never block main thread).
        if (action == .remove and act.hook_based and discard_changes) {
            return ws.exitHookRemove(act, cont);
        }

        const job = try ws.gpa.create(ExitJob);
        errdefer ws.gpa.destroy(job);
        job.* = .{
            .ws = ws,
            .arena = .init(ws.gpa),
            .act = act,
            .action = action,
            .discard_changes = discard_changes,
            .cont = cont,
            .writes_lost = ws.writes_lost or ws.scope.writes_lost,
        };
        errdefer job.arena.deinit();
        const ja = job.arena.allocator();
        const keys = ws.scope.written.keys();
        const copied = try ja.alloc([]const u8, keys.len);
        for (copied, keys) |*dst, k| dst.* = try ja.dupe(u8, k);
        job.session_writes = copied;
        try ws.rt.spawn(.{ .ctx = job, .func = ExitJob.done }, ExitJob.work, job);
    }

    fn formatRefusedChanges(a: Allocator, wt_path: []const u8, cf: usize, cm: usize, ig: []const []const u8) Allocator.Error![]const u8 {
        if (ig.len == 0) {
            const summary = if (cf > 0 and cm > 0)
                try std.fmt.allocPrint(a, "{d} uncommitted file(s) and {d} unpushed commit(s)", .{ cf, cm })
            else if (cf > 0)
                try std.fmt.allocPrint(a, "{d} uncommitted file(s)", .{cf})
            else
                try std.fmt.allocPrint(a, "{d} unpushed commit(s)", .{cm});
            return std.fmt.allocPrint(a, "Worktree at {s} has {s}. Removing will discard this work permanently. Re-invoke with discard_changes: true to proceed — or use action: \"keep\" to preserve the worktree.", .{ wt_path, summary });
        }
        const listed = try worktree.formatIgnoredSummary(a, ig);
        if (cf == 0 and cm == 0) {
            return std.fmt.allocPrint(a, "Worktree at {s} has {d} ignored file(s) created or modified during the session: {s}. Removing will discard this work permanently. Re-invoke with discard_changes: true to proceed — or use action: \"keep\" to preserve the worktree.", .{ wt_path, ig.len, listed });
        }
        var parts: std.ArrayList([]const u8) = .empty;
        if (cf > 0) try parts.append(a, try std.fmt.allocPrint(a, "{d} uncommitted file(s)", .{cf}));
        if (cm > 0) try parts.append(a, try std.fmt.allocPrint(a, "{d} unpushed commit(s)", .{cm}));
        try parts.append(a, try std.fmt.allocPrint(a, "{d} ignored file(s) ({s})", .{ ig.len, listed }));
        const joined = try std.mem.join(a, " and ", parts.items);
        return std.fmt.allocPrint(a, "Worktree at {s} has {s}. Removing will discard this work permanently. Re-invoke with discard_changes: true to proceed — or use action: \"keep\" to preserve the worktree.", .{ wt_path, joined });
    }

    const ExitJob = struct {
        ws: *WorktreeSession,
        arena: std.heap.ArenaAllocator,
        act: Active,
        action: ExitAction,
        discard_changes: bool,
        cont: ExitCont,
        session_writes: []const []const u8 = &.{},
        writes_lost: bool = false,
        refused: ?[]const u8 = null,
        failed_msg: ?[]const u8 = null,
        partial_msg: ?[]const u8 = null,
        partial_checkout_removed: bool = false,
        partial_kept_branch: ?[]const u8 = null,
        not_owner: bool = false,
        run_hook_remove: bool = false,
        orig_branch: ?[]const u8 = null,
        before_is_git: bool = true,
        after_is_git: bool = true,

        fn work(_: Allocator, j: *ExitJob) c.Runtime.Result {
            const a = j.arena.allocator();
            const ws = j.ws;
            const act = j.act;
            j.orig_branch = instructions.gitBranch(a, ws.rt.io, act.original_cwd) catch null;
            j.before_is_git = !act.hook_based or (worktree.repoSubdir(a, ws.host, act.worktree_cwd) catch null) != null;
            j.after_is_git = (worktree.repoSubdir(a, ws.host, act.original_cwd) catch null) != null;

            if (j.action == .keep) {
                if (act.lifecycle == .owner) {
                    worktree.releaseMainOwner(a, ws.host, act.path, act.session_id, act.hook_based);
                }
                return .{};
            }

            const writes: worktree.MainWrites = .{ .paths = j.session_writes, .lost = j.writes_lost };

            // action == .remove (inspect first unless discard_changes is true)
            if (!j.discard_changes) {
                const insp: worktree.MainInspection = worktree.inspectMain(a, ws.host, act.path, act.original_head_commit, act.created_branch, ws.settings.symlink_directories, writes) catch .{};
                if (insp.changed_files == null or insp.commits == null or insp.ignored_files == null) {
                    j.refused = std.fmt.allocPrint(a, "Could not verify worktree state at {s}. Refusing to remove without explicit confirmation. Re-invoke with discard_changes: true to proceed — or use action: \"keep\" to preserve the worktree.", .{act.path}) catch "Could not verify worktree state.";
                    return .{};
                }
                const cf = insp.changed_files.?;
                const cm = insp.commits.?;
                const ig = insp.ignored_files.?;
                if (cf > 0 or cm > 0 or ig.len > 0) {
                    j.refused = formatRefusedChanges(a, act.path, cf, cm, ig) catch "Worktree has changes.";
                    return .{};
                }
            }

            if (act.hook_based) {
                j.run_hook_remove = true;
                return .{};
            }

            const rm: worktree.MainRemoveResult = worktree.removeMain(
                a,
                ws.host,
                act.path,
                act.created_branch,
                act.original_head_commit,
                act.original_cwd,
                act.session_id,
                j.discard_changes,
                ws.settings.symlink_directories,
                writes,
            ) catch .{ .failed = "Out of memory" };
            switch (rm) {
                .removed => {},
                .not_owner => j.not_owner = true,
                .failed => |msg| {
                    // Worktree is still valid: stay in it and keep ownership so the call can be retried.
                    j.failed_msg = msg;
                },
                .partial => |p| {
                    if (!p.checkout_removed) {
                        worktree.releaseMainOwner(a, ws.host, act.path, act.session_id, false);
                    }
                    j.partial_msg = p.message;
                    j.partial_checkout_removed = p.checkout_removed;
                    j.partial_kept_branch = p.kept_branch;
                },
            }
            return .{};
        }

        fn done(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const j: *ExitJob = @ptrCast(@alignCast(ctx.?));
            const ws = j.ws;
            const act = j.act;
            const cont = j.cont;
            if (j.run_hook_remove) {
                j.arena.deinit();
                ws.gpa.destroy(j);
                ws.exitHookRemove(act, cont) catch {
                    cont.func(cont.ctx, rt, .{ .failed = "Out of memory" });
                };
                return;
            }
            defer {
                j.arena.deinit();
                ws.gpa.destroy(j);
            }
            if (j.refused) |msg| {
                return j.cont.func(j.cont.ctx, rt, .{ .refused = msg });
            }
            if (j.not_owner) {
                const msg = std.fmt.allocPrint(j.arena.allocator(), "This session does not own the worktree at {s}, so ExitWorktree will not remove it. Use action \"keep\" to return to {s}, then remove it manually if appropriate.", .{ act.path, act.original_cwd }) catch "This session does not own the worktree.";
                return j.cont.func(j.cont.ctx, rt, .{ .refused = msg });
            }
            if (j.failed_msg) |msg| {
                return j.cont.func(j.cont.ctx, rt, .{ .failed = msg });
            }

            const before_cwd = ws.scope.cwd;
            ws.applyRuntimeSwitch(act.original_cwd, j.orig_branch, false) catch {
                return j.cont.func(j.cont.ctx, rt, .{ .failed = "Out of memory" });
            };
            ws.recordState(null, false) catch {};
            ws.active = null;
            ws.scope.resetWrites();
            ws.writes_lost = false;
            ws.notifyCwdChanged(before_cwd, act.original_cwd);

            if (j.partial_msg) |msg| {
                return j.cont.func(j.cont.ctx, rt, .{ .partial = .{
                    .action = j.action,
                    .worktree_path = act.path,
                    .original_cwd = act.original_cwd,
                    .before_cwd = before_cwd,
                    .branch = act.worktree_branch,
                    .message = msg,
                    .checkout_removed = j.partial_checkout_removed,
                    .kept_branch = j.partial_kept_branch,
                    .before_is_git = j.before_is_git,
                    .after_is_git = j.after_is_git,
                } });
            }
            if (j.action == .keep) {
                return j.cont.func(j.cont.ctx, rt, .{ .kept = .{
                    .worktree_path = act.path,
                    .original_cwd = act.original_cwd,
                    .before_cwd = before_cwd,
                    .branch = act.worktree_branch,
                    .before_is_git = j.before_is_git,
                    .after_is_git = j.after_is_git,
                } });
            }
            return j.cont.func(j.cont.ctx, rt, .{ .removed = .{
                .worktree_path = act.path,
                .original_cwd = act.original_cwd,
                .before_cwd = before_cwd,
                .branch = act.worktree_branch,
                .before_is_git = j.before_is_git,
                .after_is_git = j.after_is_git,
            } });
        }
    };

    const HookExit = struct {
        ws: *WorktreeSession,
        arena: std.heap.ArenaAllocator,
        act: Active,
        cont: ExitCont,

        fn onHook(ctx: ?*anyopaque, rt: *c.Runtime, o: *const c.HookOutcome) void {
            const h: *HookExit = @ptrCast(@alignCast(ctx.?));
            const ws = h.ws;
            const act = h.act;
            defer {
                h.arena.deinit();
                ws.gpa.destroy(h);
            }
            const a = h.arena.allocator();
            const status = o.worktree_remove_status orelse .retained;
            const before_is_git = (worktree.repoSubdir(a, ws.host, act.worktree_cwd) catch null) != null;
            const after_is_git = (worktree.repoSubdir(a, ws.host, act.original_cwd) catch null) != null;
            if (status == .removed) {
                worktree.releaseMainOwner(a, ws.host, act.path, act.session_id, true);
                const before_cwd = ws.scope.cwd;
                const orig_branch = instructions.gitBranch(a, ws.rt.io, act.original_cwd) catch null;
                ws.applyRuntimeSwitch(act.original_cwd, orig_branch, false) catch {
                    return h.cont.func(h.cont.ctx, rt, .{ .failed = "Out of memory" });
                };
                ws.recordState(null, false) catch {};
                ws.active = null;
                ws.scope.resetWrites();
                ws.writes_lost = false;
                ws.notifyCwdChanged(before_cwd, act.original_cwd);
                return h.cont.func(h.cont.ctx, rt, .{ .removed = .{
                    .worktree_path = act.path,
                    .original_cwd = act.original_cwd,
                    .before_cwd = before_cwd,
                    .branch = act.worktree_branch,
                    .before_is_git = before_is_git,
                    .after_is_git = after_is_git,
                } });
            }
            const msg: []const u8 = if (status == .unknown)
                "WorktreeRemove hook did not confirm whether the worktree was removed."
            else
                "WorktreeRemove hook retained the worktree.";
            const still_exists = blk: {
                const st = Io.Dir.cwd().statFile(ws.rt.io, act.path, .{}) catch break :blk false;
                break :blk st.kind == .directory;
            };
            if (still_exists) {
                return h.cont.func(h.cont.ctx, rt, .{ .failed = msg });
            }
            const before_cwd = ws.scope.cwd;
            const orig_branch = instructions.gitBranch(a, ws.rt.io, act.original_cwd) catch null;
            ws.applyRuntimeSwitch(act.original_cwd, orig_branch, false) catch {
                return h.cont.func(h.cont.ctx, rt, .{ .failed = "Out of memory" });
            };
            ws.recordState(null, false) catch {};
            ws.active = null;
            ws.scope.resetWrites();
            ws.writes_lost = false;
            ws.notifyCwdChanged(before_cwd, act.original_cwd);
            return h.cont.func(h.cont.ctx, rt, .{ .partial = .{
                .action = .remove,
                .worktree_path = act.path,
                .original_cwd = act.original_cwd,
                .before_cwd = before_cwd,
                .branch = act.worktree_branch,
                .message = msg,
                .checkout_removed = true,
                .before_is_git = before_is_git,
                .after_is_git = after_is_git,
            } });
        }
    };

    fn ignoreHookOutcome(_: ?*anyopaque, _: *c.Runtime, _: *const c.HookOutcome) void {}

    fn exitHookRemove(ws: *WorktreeSession, act: Active, cont: ExitCont) Allocator.Error!void {
        const he = ws.hooks;
        if (he == null or !he.?.hasEvent(.WorktreeRemove)) {
            const still_exists = blk: {
                const st = Io.Dir.cwd().statFile(ws.rt.io, act.path, .{}) catch break :blk false;
                break :blk st.kind == .directory;
            };
            if (still_exists) {
                return ws.finishExitSoon(cont, .{ .failed = "WorktreeRemove hook retained the worktree." });
            }
            var scratch: std.heap.ArenaAllocator = .init(ws.gpa);
            defer scratch.deinit();
            const sa = scratch.allocator();
            const before_cwd = ws.scope.cwd;
            const orig_branch = instructions.gitBranch(sa, ws.rt.io, act.original_cwd) catch null;
            const before_is_git = (worktree.repoSubdir(sa, ws.host, act.worktree_cwd) catch null) != null;
            const after_is_git = (worktree.repoSubdir(sa, ws.host, act.original_cwd) catch null) != null;
            try ws.applyRuntimeSwitch(act.original_cwd, orig_branch, false);
            ws.recordState(null, false) catch {};
            ws.active = null;
            ws.scope.resetWrites();
            ws.writes_lost = false;
            ws.notifyCwdChanged(before_cwd, act.original_cwd);
            return ws.finishExitSoon(cont, .{ .partial = .{
                .action = .remove,
                .worktree_path = act.path,
                .original_cwd = act.original_cwd,
                .before_cwd = before_cwd,
                .branch = act.worktree_branch,
                .message = "WorktreeRemove hook retained the worktree.",
                .checkout_removed = true,
                .before_is_git = before_is_git,
                .after_is_git = after_is_git,
            } });
        }
        const h = try ws.gpa.create(HookExit);
        errdefer ws.gpa.destroy(h);
        h.* = .{ .ws = ws, .arena = .init(ws.gpa), .act = act, .cont = cont };
        const a = h.arena.allocator();
        const payload = try json.object(a, .{ .worktree_path = act.path });
        const hooks_iface = he.?.hooks();
        hooks_iface.fire(hooks_iface.ptr, ws.scope, .WorktreeRemove, payload, .{ .ctx = h, .func = HookExit.onHook });
    }

    fn finishExitSoon(ws: *WorktreeSession, cont: ExitCont, out: ExitOutcome) Allocator.Error!void {
        const Box = struct {
            gpa: Allocator,
            cont: ExitCont,
            out: ExitOutcome,
            fn on(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
                const b: *@This() = @ptrCast(@alignCast(ctx.?));
                b.cont.func(b.cont.ctx, rt, b.out);
                b.gpa.destroy(b);
            }
        };
        const b = try ws.gpa.create(Box);
        b.* = .{ .gpa = ws.gpa, .cont = cont, .out = out };
        ws.rt.complete(.{ .ctx = b, .func = Box.on }, .{});
    }
};

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "worktree session: resolveResourcePath maps worktree paths back to originalCwd" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var empty_view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(t.rt, .{
        .session_id = "s1",
        .model_key = "m",
        .cwd = "/repo/sub",
        .tools = &empty_view,
    });
    defer scope.release();
    var store: Store = undefined;
    store.init(t.rt, .{ .header = .{ .session_id = "s1", .cwd = "/repo/sub", .version = "0" } });
    defer store.deinit();
    var env = std.process.Environ.Map.init(a);
    var ws = try WorktreeSession.init(testing.allocator, .{
        .rt = t.rt,
        .scope = scope,
        .store = &store,
        .host = .{ .io = t.rt.io, .env = &env, .data_root = "/tmp/d", .config_dir_name = ".qoder" },
        .original_cwd = "/repo/sub",
        .persist_enabled = false,
    });
    defer ws.deinit();
    // Inactive -> returns unchanged.
    try testing.expectEqualStrings("/repo/sub/a.zig", try ws.resolveResourcePath(a, "/repo/sub/a.zig"));
    // Active -> maps inside worktree back to originalCwd, leaves outside paths alone.
    ws.active = .{
        .name = "feat",
        .path = "/repo/.qoder/worktrees/feat",
        .worktree_cwd = "/repo/.qoder/worktrees/feat/sub",
        .original_cwd = "/repo/sub",
        .session_id = "s1",
    };
    try testing.expectEqualStrings("/repo/sub/pkg/a.zig", try ws.resolveResourcePath(a, "/repo/.qoder/worktrees/feat/sub/pkg/a.zig"));
    try testing.expectEqualStrings("/other/dir/b.zig", try ws.resolveResourcePath(a, "/other/dir/b.zig"));
}

test "worktree session: restoreOnResume handles missing worktree with pendingExit" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const transcript_path = try std.fs.path.join(a, &.{ root, "s1.jsonl" });

    var empty_view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(t.rt, .{
        .session_id = "s1",
        .model_key = "m",
        .cwd = root,
        .tools = &empty_view,
    });
    defer scope.release();
    var store: Store = undefined;
    store.init(t.rt, .{ .header = .{ .session_id = "s1", .cwd = root, .version = "0" }, .path = transcript_path });
    var env = std.process.Environ.Map.init(a);
    var ws = try WorktreeSession.init(testing.allocator, .{
        .rt = t.rt,
        .scope = scope,
        .store = &store,
        .host = .{ .io = io, .env = &env, .data_root = root, .config_dir_name = ".qoder" },
        .original_cwd = root,
        .persist_enabled = true,
    });
    defer ws.deinit();

    const gone_path = try std.fs.path.join(a, &.{ root, ".qoder", "worktrees", "gone" });
    try ws.restoreOnResume(.{
        .original_cwd = root,
        .worktree_path = gone_path,
        .worktree_cwd = gone_path,
        .worktree_name = "gone",
        .session_id = "s1",
        .lifecycle = .owner,
    });
    try testing.expect(ws.activeState() == null);
    try testing.expectEqualStrings(root, scope.cwd);
    store.deinit();
    const raw = util.readFile(a, io, transcript_path, 64 << 10).?;
    try testing.expect(std.mem.find(u8, raw, "\"worktree-state\"") != null);
    try testing.expect(std.mem.find(u8, raw, "\"worktreeSession\":null") != null);
    try testing.expect(std.mem.find(u8, raw, "\"pendingExit\":true") != null);
}

test "worktree session: settlePendingExit releases owner, stays in original_cwd, and clears state" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp: @import("../test_util.zig").SystemTmp = try .init();
    defer tmp.deinit();
    var env = try testing.environ.createMap(a);
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");

    const repo = try std.fs.path.join(a, &.{ tmp.path(), "repo" });
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/f", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = ".qoder/\n" });
    const git = @import("../base/git.zig");
    const never: @import("../runtime/Cancel.zig") = .{};
    for ([_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "add", "." },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "init" },
    }) |args| try testing.expectEqual(0, (try git.run(a, io, &env, args, .{ .dir = repo, .timeout_ms = 5_000 }, &never)).code);

    const host: worktree.Host = .{ .io = io, .env = &env, .data_root = try std.fs.path.join(a, &.{ tmp.path(), "data" }), .config_dir_name = ".qoder" };
    var diag: []const u8 = "";
    const created = try worktree.createMain(a, host, .{ .slug = "pending-wt", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    try testing.expectEqual(worktree.ClaimResult.owned, try worktree.verifyMainOwner(a, host, created.path, "s1", false));

    const transcript_path = try std.fs.path.join(a, &.{ tmp.path(), "s1.jsonl" });
    var empty_view: c.ToolView = .{};
    // Simulate resuming from inside the worktree directory after QC crashed mid-exit.
    const scope = try @import("../runtime/Scope.zig").create(t.rt, .{
        .session_id = "s1",
        .model_key = "m",
        .cwd = created.path,
        .tools = &empty_view,
    });
    defer scope.release();
    var store: Store = undefined;
    store.init(t.rt, .{ .header = .{ .session_id = "s1", .cwd = created.path, .version = "0" }, .path = transcript_path });
    var ws = try WorktreeSession.init(testing.allocator, .{
        .rt = t.rt,
        .scope = scope,
        .store = &store,
        .host = host,
        .original_cwd = repo,
        .persist_enabled = true,
    });
    defer ws.deinit();

    try ws.settlePendingExit(.{
        .original_cwd = repo,
        .worktree_path = created.path,
        .worktree_cwd = created.path,
        .worktree_name = "pending-wt",
        .session_id = "s1",
        .lifecycle = .owner,
    });
    try testing.expect(ws.activeState() == null);
    try testing.expect(permission_paths.same(scope.cwd, repo));
    // Owner metadata was released so another session can enter it cleanly.
    try testing.expectEqual(worktree.ClaimResult.unavailable, try worktree.verifyMainOwner(a, host, created.path, "s1", false));
    store.deinit();
    const raw = util.readFile(a, io, transcript_path, 64 << 10).?;
    try testing.expect(std.mem.find(u8, raw, "\"worktreeSession\":null") != null);
}

test "worktree session: restoreOnResume preserves created_branch when HEAD switched" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp: @import("../test_util.zig").SystemTmp = try .init();
    defer tmp.deinit();
    var env = try testing.environ.createMap(a);
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");

    const repo = try std.fs.path.join(a, &.{ tmp.path(), "repo" });
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/f", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = ".qoder/\n" });
    const git = @import("../base/git.zig");
    const never: @import("../runtime/Cancel.zig") = .{};
    for ([_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "add", "." },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "init" },
        &.{ "branch", "user-branch" },
    }) |args| try testing.expectEqual(0, (try git.run(a, io, &env, args, .{ .dir = repo, .timeout_ms = 5_000 }, &never)).code);

    const host: worktree.Host = .{ .io = io, .env = &env, .data_root = try std.fs.path.join(a, &.{ tmp.path(), "data" }), .config_dir_name = ".qoder" };
    var diag: []const u8 = "";
    const created = try worktree.createMain(a, host, .{ .slug = "res-sw", .session_id = "s1", .original_cwd = repo }, &never, &diag);
    try testing.expectEqual(0, (try git.run(a, io, &env, &.{ "checkout", "-q", "user-branch" }, .{ .dir = created.path, .timeout_ms = 5_000 }, &never)).code);
    worktree.deactivateMainOwner(a, host, created.path, "s1", false);

    var empty_view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(t.rt, .{
        .session_id = "s1",
        .model_key = "m",
        .cwd = repo,
        .tools = &empty_view,
    });
    defer scope.release();
    var store: Store = undefined;
    store.init(t.rt, .{ .header = .{ .session_id = "s1", .cwd = repo, .version = "0" } });
    defer store.deinit();
    var ws = try WorktreeSession.init(testing.allocator, .{
        .rt = t.rt,
        .scope = scope,
        .store = &store,
        .host = host,
        .original_cwd = repo,
        .persist_enabled = false,
    });
    defer ws.deinit();

    try ws.restoreOnResume(.{
        .original_cwd = repo,
        .worktree_path = created.path,
        .worktree_cwd = created.path,
        .worktree_name = "res-sw",
        .worktree_branch = "worktree-res-sw",
        .session_id = "s1",
        .lifecycle = .owner,
    });
    const act = ws.activeState().?;
    try testing.expectEqualStrings("user-branch", act.worktree_branch.?);
    try testing.expectEqualStrings("worktree-res-sw", act.created_branch.?);
    try testing.expectEqualStrings(created.original_head_commit.?, act.original_head_commit.?);
}

test "worktree session: toAttachedForkWorktreeSession attaches without taking owner lock and records attached state" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp: @import("../test_util.zig").SystemTmp = try .init();
    defer tmp.deinit();
    var env = try testing.environ.createMap(a);
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");

    const repo = try std.fs.path.join(a, &.{ tmp.path(), "repo" });
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/f", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = ".qoder/\n" });
    const git = @import("../base/git.zig");
    const never: @import("../runtime/Cancel.zig") = .{};
    for ([_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "add", "." },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "init" },
    }) |args| try testing.expectEqual(0, (try git.run(a, io, &env, args, .{ .dir = repo, .timeout_ms = 5_000 }, &never)).code);

    const host: worktree.Host = .{ .io = io, .env = &env, .data_root = try std.fs.path.join(a, &.{ tmp.path(), "data" }), .config_dir_name = ".qoder" };
    var diag: []const u8 = "";
    const created = try worktree.createMain(a, host, .{ .slug = "fork-wt", .session_id = "src-session", .original_cwd = repo }, &never, &diag);
    worktree.deactivateMainOwner(a, host, created.path, "src-session", false);

    const source_state: resume_session.WorktreeState = .{
        .original_cwd = repo,
        .worktree_path = created.path,
        .worktree_cwd = created.path,
        .worktree_name = "fork-wt",
        .worktree_branch = created.worktree_branch,
        .original_branch = "main",
        .original_head_commit = created.original_head_commit,
        .session_id = "src-session",
        .lifecycle = .owner,
        .hook_based = false,
        .entered_existing = false,
    };
    const attached = WorktreeSession.toAttachedForkWorktreeSession(source_state, "fork-session");
    try testing.expectEqual(resume_session.WorktreeLifecycle.attached, attached.lifecycle);
    try testing.expectEqualStrings("fork-session", attached.session_id);
    try testing.expectEqualStrings(created.path, attached.worktree_path);
    try testing.expectEqualStrings(repo, attached.original_cwd);

    var empty_view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(t.rt, .{
        .session_id = "fork-session",
        .model_key = "m",
        .cwd = repo,
        .tools = &empty_view,
    });
    defer scope.release();
    const transcript_path = try std.fs.path.join(a, &.{ tmp.path(), "fork.jsonl" });
    var store: Store = undefined;
    store.init(t.rt, .{
        .header = .{ .session_id = "fork-session", .cwd = repo, .version = "0" },
        .path = transcript_path,
    });
    var ws = try WorktreeSession.init(testing.allocator, .{
        .rt = t.rt,
        .scope = scope,
        .store = &store,
        .host = host,
        .original_cwd = repo,
        .persist_enabled = true,
    });
    defer ws.deinit();

    try ws.restoreOnResume(attached);
    const act = ws.activeState().?;
    try testing.expectEqual(worktree.Lifecycle.attached, act.lifecycle);
    try testing.expect(act.created_branch == null);
    try testing.expect(permission_paths.same(scope.cwd, created.path));
    try ws.recordState(act, false);

    // Shutdown of attached fork does not release the parent session's owner metadata.
    ws.releaseOnShutdown();
    try testing.expectEqual(worktree.ClaimResult.owned, try worktree.reclaimMainOwner(a, host, created.path, "src-session", false, repo));
    worktree.deactivateMainOwner(a, host, created.path, "src-session", false);

    store.deinit();
    const raw = util.readFile(a, io, transcript_path, 64 << 10).?;
    const reparsed = try resume_session.parse(a, raw);
    try testing.expect(reparsed.worktree_session != null);
    try testing.expectEqual(resume_session.WorktreeLifecycle.attached, reparsed.worktree_session.?.lifecycle);
    try testing.expectEqualStrings("fork-session", reparsed.worktree_session.?.session_id);
    try testing.expect(permission_paths.same(reparsed.worktree_session.?.worktree_path, created.path));
}

test "worktree session: resolveStartupRequest and applyStartupRequest" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp: @import("../test_util.zig").SystemTmp = try .init();
    defer tmp.deinit();
    var env = try testing.environ.createMap(a);
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");

    // 1. Resolve none / explicit / invalid inherited env.
    try testing.expect((try WorktreeSession.resolveStartupRequest(a, &env, null, "/repo", true)) == .none);
    const explicit = (try WorktreeSession.resolveStartupRequest(a, &env, "feat-cli", "/repo", true)).request;
    try testing.expectEqualStrings("feat-cli", explicit.create.raw_name);

    try env.put(WorktreeSession.env_handled, "1");
    try env.put(WorktreeSession.env_info, "{bad");
    try testing.expect((try WorktreeSession.resolveStartupRequest(a, &env, "feat", "/repo", true)) == .err);
    try testing.expect((try WorktreeSession.resolveStartupRequest(a, &env, "feat", "/repo", false)) == .none);
    _ = env.swapRemove(WorktreeSession.env_handled);
    _ = env.swapRemove(WorktreeSession.env_info);

    // 2. Setup a real git repo and apply startup worktree request.
    const repo = try std.fs.path.join(a, &.{ tmp.path(), "repo" });
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/f", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = ".qoder/\n" });
    const git = @import("../base/git.zig");
    const never: @import("../runtime/Cancel.zig") = .{};
    for ([_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "add", "." },
        &.{ "-c", "user.name=t", "-c", "user.email=t", "commit", "-qm", "init" },
    }) |args| try testing.expectEqual(0, (try git.run(a, io, &env, args, .{ .dir = repo, .timeout_ms = 5_000 }, &never)).code);

    const host: worktree.Host = .{ .io = io, .env = &env, .data_root = try std.fs.path.join(a, &.{ tmp.path(), "data" }), .config_dir_name = ".qoder" };
    const transcript_path = try std.fs.path.join(a, &.{ tmp.path(), "s-cli.jsonl" });
    var empty_view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(t.rt, .{
        .session_id = "s-cli",
        .model_key = "m",
        .cwd = repo,
        .tools = &empty_view,
    });
    defer scope.release();

    // Without persistence: refused before side effects.
    var mem_store: Store = undefined;
    mem_store.init(t.rt, .{ .header = .{ .session_id = "s-cli", .cwd = repo, .version = "0" } });
    defer mem_store.deinit();
    var ws_no_persist = try WorktreeSession.init(testing.allocator, .{
        .rt = t.rt,
        .scope = scope,
        .store = &mem_store,
        .host = host,
        .original_cwd = repo,
        .persist_enabled = false,
    });
    defer ws_no_persist.deinit();
    const no_p = try ws_no_persist.applyStartupRequest(a, &env, .{ .create = .{ .raw_name = "no-p", .original_cwd = repo } });
    try testing.expect(no_p == .err and std.mem.find(u8, no_p.err, "persistence") != null);

    // With persistence: invalid slug refused, valid slug creates & switches runtime.
    var store: Store = undefined;
    store.init(t.rt, .{ .header = .{ .session_id = "s-cli", .cwd = repo, .version = "0" }, .path = transcript_path });
    var ws = try WorktreeSession.init(testing.allocator, .{
        .rt = t.rt,
        .scope = scope,
        .store = &store,
        .host = host,
        .original_cwd = repo,
        .persist_enabled = true,
    });
    defer ws.deinit();
    const bad_slug = try ws.applyStartupRequest(a, &env, .{ .create = .{ .raw_name = "../escape", .original_cwd = repo } });
    try testing.expect(bad_slug == .err and std.mem.find(u8, bad_slug.err, "must not contain") != null);

    // Inherited worktree with relative path is rejected at parse time, and worktreeCwd outside worktreePath is refused.
    try env.put(WorktreeSession.env_handled, "1");
    try env.put(WorktreeSession.env_info, "{\"name\":\"rel\",\"path\":\"relative/path\"}");
    try testing.expect((try WorktreeSession.resolveStartupRequest(a, &env, null, repo, true)) == .err);
    _ = env.swapRemove(WorktreeSession.env_handled);
    _ = env.swapRemove(WorktreeSession.env_info);

    const escape_res = try ws.applyStartupRequest(a, &env, .{ .restore_inherited = .{
        .original_cwd = repo,
        .worktree_path = repo,
        .worktree_cwd = tmp.path(),
        .worktree_name = "esc",
        .session_id = "inherited",
        .lifecycle = .attached,
        .entered_existing = true,
    } });
    try testing.expect(escape_res == .err and std.mem.find(u8, escape_res.err, "outside the worktree") != null);
    try testing.expect(ws.activeState() == null);

    const ok = try ws.applyStartupRequest(a, &env, .{ .create = .{ .raw_name = "cli-wt", .original_cwd = repo } });
    try testing.expect(ok == .ok);
    const act = ws.activeState().?;
    try testing.expectEqualStrings("cli-wt", act.name);
    try testing.expectEqual(worktree.Lifecycle.owner, act.lifecycle);
    try testing.expect(permission_paths.same(scope.cwd, act.worktree_cwd));
    ws.releaseOnShutdown();
    store.deinit();
    const raw = util.readFile(a, io, transcript_path, 64 << 10).?;
    try testing.expect(std.mem.find(u8, raw, "\"worktree-state\"") != null);
    try testing.expect(std.mem.find(u8, raw, "\"worktreeName\":\"cli-wt\"") != null);
}
