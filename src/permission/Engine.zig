//! Decides whether a tool call may run. Collects rules from settings, the
//! command line and the session, and applies the permission mode. Rules are
//! read on a worker from an immutable snapshot; everything else is main
//! thread only. When something cannot be determined, the answer is never
//! "allow".

const Engine = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const settings_mod = @import("../config/settings.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const Snapshot = @import("Snapshot.zig");
const rules = @import("rules.zig");
const paths = @import("paths.zig");
const updates_mod = @import("updates.zig");
const web_fetch = @import("web_fetch.zig");
const bash = @import("shell/check.zig");
const analyze = @import("shell/analyze.zig");
const Allocator = std.mem.Allocator;

pub const dont_ask_text = "This action needs approval, and the \"Don't ask\" permission mode does not prompt. Switch modes to approve it.";
pub const disabled_text = "Bypass permissions mode is disabled by settings.";

rt: *c.Runtime,
/// Owns the rule texts; only grows.
arena: std.heap.ArenaAllocator,
snapshot: *Snapshot,
sources: std.EnumArray(c.RuleSource, Lists),
data: DataPaths,
/// More directories that Read never asks about.
readable: []const []const u8,
mode: c.PermissionMode,
bypass_disabled: bool,
/// Added by permission updates, for this session only.
directories: []const []const u8 = &.{},
/// Grows with every change of the rules or the mode.
changes: u64 = 0,
/// Slows down `recheck`, so that tests can act before it ends.
test_recheck_ms: u64 = 0,

const Lists = std.EnumArray(c.RuleBehavior, []const []const u8);

pub const Options = struct {
    settings: settings_mod.Settings,
    home: []const u8,
    data: DataPaths,
    /// Usually `.qoder`.
    config_dir_name: []const u8,
    /// Rules of `--allowed-tools` and `--disallowed-tools`, split.
    allowed: []const []const u8 = &.{},
    disallowed: []const []const u8 = &.{},
    /// Further allow rules that count as local settings.
    local: []const []const u8 = &.{},
    /// Must outlive the engine.
    readable: []const []const u8 = &.{},
    mode: c.PermissionMode = .default,
};

pub fn init(rt: *c.Runtime, o: Options) error{OutOfMemory}!*Engine {
    const e = try rt.gpa.create(Engine);
    e.* = .{
        .rt = rt,
        .arena = .init(rt.gpa),
        .snapshot = undefined,
        .sources = .initFill(.initFill(&.{})),
        .data = o.data,
        .readable = o.readable,
        .mode = o.mode,
        .bypass_disabled = bypassDisabled(o.settings),
    };
    errdefer {
        e.arena.deinit();
        rt.gpa.destroy(e);
    }
    const a = e.arena.allocator();
    const Pair = struct { c.RuleSource, settings_mod.Layer };
    for ([_]Pair{ .{ .user, .user }, .{ .project, .project }, .{ .local, .local }, .{ .flag, .flag } }) |x| {
        const section = json.get(o.settings.layers.get(x[1]), "permissions") orelse continue;
        for (std.enums.values(c.RuleBehavior)) |b| e.sources.getPtr(x[0]).set(b, try strings(a, json.get(section, @tagName(b)) orelse continue));
    }
    // Updates that were saved earlier add to their sources.
    for ([_]c.RuleSource{ .user, .project, .local }) |source| {
        const saved = try updates_mod.load(a, rt.io, o.data, source);
        for (std.enums.values(c.RuleBehavior)) |b| {
            const list = e.sources.getPtr(source).getPtr(b);
            list.* = try std.mem.concat(a, []const u8, &.{ list.*, saved.get(b) });
        }
    }
    const local = e.sources.getPtr(.local).getPtr(.allow);
    local.* = try std.mem.concat(a, []const u8, &.{ local.*, try dupe(a, o.local) });
    e.sources.getPtr(.cli).set(.allow, try dupe(a, o.allowed));
    e.sources.getPtr(.cli).set(.deny, try dupe(a, o.disallowed));
    e.snapshot = try Snapshot.create(rt.gpa, .{ .home = "", .data_root = "", .config_dir_name = "" });
    errdefer e.snapshot.release();
    e.snapshot.home = try a.dupe(u8, o.home);
    e.snapshot.data_root = try a.dupe(u8, o.data.root);
    e.snapshot.config_dir_name = try a.dupe(u8, o.config_dir_name);
    try e.rebuild();
    return e;
}

/// No check may be running.
pub fn deinit(e: *Engine) void {
    e.snapshot.release();
    e.arena.deinit();
    e.rt.gpa.destroy(e);
}

pub fn bypassDisabled(s: settings_mod.Settings) bool {
    if (s.get(&.{ "security", "disableYoloMode" })) |v| if (v == .bool and v.bool) return true;
    if (s.get(&.{ "permissions", "disableBypassPermissionsMode" })) |v| return (v == .string and std.mem.eql(u8, v.string, "disable")) or (v == .bool and v.bool);
    return false;
}

fn strings(a: Allocator, v: json.Value) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (json.items(v)) |x| if (x == .string) {
        const s = util.trimSpace(x.string);
        if (s.len > 0) try out.append(a, try a.dupe(u8, s));
    };
    return out.items;
}

fn dupe(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*x, s| x.* = try a.dupe(u8, s);
    return out;
}

/// Replaces the snapshot with one made from `sources`.
fn rebuild(e: *Engine) error{OutOfMemory}!void {
    const old = e.snapshot;
    // These strings live in the engine's arena, which outlives every check.
    const s = try Snapshot.create(e.rt.gpa, .{ .home = old.home, .data_root = old.data_root, .config_dir_name = old.config_dir_name });
    errdefer s.release();
    const a = s.arena.allocator();
    inline for (.{ c.RuleBehavior.allow, c.RuleBehavior.deny, c.RuleBehavior.ask }) |b| {
        var out: std.ArrayList(rules.Rule) = .empty;
        for (std.enums.values(c.RuleSource)) |source| for (e.sources.get(source).get(b)) |text| {
            var r = try rules.parse(a, try a.dupe(u8, text));
            r.source = source;
            try out.append(a, r);
        };
        @field(s, @tagName(b)) = out.items;
    }
    s.directories = try dupe(a, e.directories);
    e.snapshot = s;
    e.changes += 1;
    old.release();
}

/// Problems with deny and ask rules that would make them silently useless.
pub fn warnings(e: *const Engine, a: Allocator, known: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    inline for (.{ c.RuleBehavior.deny, c.RuleBehavior.ask }) |b| for (e.snapshot.list(b)) |r| {
        const is_known = std.mem.eql(u8, r.tool, "*") or std.mem.startsWith(u8, r.tool, "mcp__") or for (known) |k| {
            if (std.mem.eql(u8, k, r.tool)) break true;
        } else false;
        if (!is_known) {
            try out.append(a, try std.fmt.allocPrint(a, "Permission rule \"{s}\" ({s}, {s}) matches no tool.", .{ r.text, @tagName(b), r.source.wireName() }));
        } else if (r.content) |content| {
            const file_rule = std.mem.eql(u8, r.tool, "Read") or std.mem.eql(u8, r.tool, "Edit");
            if (file_rule and paths.uselessPattern(content))
                try out.append(a, try std.fmt.allocPrint(a, "Permission rule \"{s}\" ({s}, {s}) matches no file. Start the path with \"/\" for the project, \"//\" for the file system or \"~/\".", .{ r.text, @tagName(b), r.source.wireName() }));
        }
    };
    return out.items;
}

/// Tools that a rule denies completely; the model does not see them.
pub fn hiddenTools(e: *const Engine, a: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (names) |n| if (e.snapshot.toolRule(.deny, n) != null) try out.append(a, n);
    return out.items;
}

pub const DeniedAgents = struct { all: bool = false, types: []const []const u8 = &.{} };

/// The types of agents that deny rules for the Agent tool name.
pub fn deniedAgents(e: *const Engine, a: Allocator) Allocator.Error!DeniedAgents {
    var types: std.ArrayList([]const u8) = .empty;
    for (e.snapshot.list(.deny)) |r| if (std.mem.eql(u8, r.tool, "Agent") or std.mem.eql(u8, r.tool, "*")) {
        const content = r.content orelse return .{ .all = true };
        try types.append(a, try a.dupe(u8, content));
    };
    return .{ .types = types.items };
}

// ---- mode -------------------------------------------------------------------

/// The mode that applies to `scope` right now. What an agent declares counts
/// only while the session is in the default mode. In a chain of agents the
/// outermost declaration wins, so that none can lift what bounds its parent.
pub fn effectiveMode(e: *const Engine, scope: *const c.Scope) c.PermissionMode {
    if (e.mode != .default) return e.mode;
    var mode = e.mode;
    var next = scope;
    while (next.parent) |parent| : (next = parent) {
        if (next.declared_permission_mode) |m| mode = m;
    }
    return if (mode == .bypass_permissions and e.bypass_disabled) .accept_edits else mode;
}

pub fn setMode(e: *Engine, m: c.PermissionMode) error{ UnsupportedMode, Disabled }!void {
    if (m == .auto or m == .plan) return error.UnsupportedMode;
    if (m == .bypass_permissions and e.bypass_disabled) return error.Disabled;
    e.mode = m;
    e.changes += 1;
}

// ---- updates ----------------------------------------------------------------

/// Applies everything but mode changes, which are returned: they start after
/// the call that brought them.
pub fn applyNow(e: *Engine, a: Allocator, list: []const c.PermissionUpdate) []const c.PermissionUpdate {
    var now: std.ArrayList(c.PermissionUpdate) = .empty;
    var later: std.ArrayList(c.PermissionUpdate) = .empty;
    for (list) |u| (if (u == .set_mode) &later else &now).append(a, u) catch return &.{};
    e.applyUpdates(now.items) catch {};
    return later.items;
}

/// All or nothing in memory. `Persist`: active, but not saved.
pub fn applyUpdates(e: *Engine, list: []const c.PermissionUpdate) error{ OutOfMemory, Persist, UnsupportedMode }!void {
    for (list) |u| if (u == .set_mode) {
        const m = u.set_mode.mode;
        if (m == .auto or m == .plan or (m == .bypass_permissions and e.bypass_disabled)) return error.UnsupportedMode;
    };
    var next = e.sources;
    var directories = e.directories;
    const a = e.arena.allocator();
    var saved: std.EnumSet(c.RuleSource) = .empty;
    for (list) |u| switch (u) {
        .set_mode => {},
        .add_directories => |x| directories = try e.withDirectories(directories, x.directories, true),
        .remove_directories => |x| directories = try e.withDirectories(directories, x.directories, false),
        inline .add_rules, .replace_rules, .remove_rules => |x, tag| {
            const slot = next.getPtr(x.destination).getPtr(x.behavior);
            var out: std.ArrayList([]const u8) = .empty;
            if (tag != .replace_rules) for (slot.*) |old| {
                if (tag == .remove_rules and analyze.oneOf(x.rules, old)) continue;
                try out.append(a, old);
            };
            if (tag != .remove_rules) for (x.rules) |r| if (!analyze.oneOf(out.items, r)) try out.append(a, try a.dupe(u8, r));
            slot.* = out.items;
            saved.insert(x.destination);
        },
    };
    const before = e.sources;
    const old_directories = e.directories;
    e.sources = next;
    e.directories = directories;
    e.rebuild() catch |err| {
        e.sources = before;
        e.directories = old_directories;
        return err;
    };
    for (list) |u| if (u == .set_mode) {
        e.mode = u.set_mode.mode;
    };
    for (list) |u| if (updates_mod.persistent(u)) |_| {
        updates_mod.save(a, e.rt.io, e.data, list) catch return error.Persist;
        break;
    };
}

/// Each directory counts as given and as its real path.
fn withDirectories(e: *Engine, old: []const []const u8, given: []const []const u8, add: bool) error{OutOfMemory}![]const []const u8 {
    const a = e.arena.allocator();
    var named: std.ArrayList([]const u8) = .empty;
    for (given) |raw| {
        if (!std.fs.path.isAbsolute(raw)) continue;
        const path = try std.fs.path.resolve(a, &.{raw});
        try named.append(a, path);
        const real = std.Io.Dir.cwd().realPathFileAlloc(e.rt.io, path, a) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
        if (!std.mem.eql(u8, real, path)) try named.append(a, real);
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (old) |d| if (!analyze.oneOf(named.items, d)) try out.append(a, d);
    if (add) try out.appendSlice(a, named.items);
    return out.items;
}

// ---- checks -----------------------------------------------------------------

/// What a tool may ask about reading while it runs, for example before it
/// overwrites a file. Made on the main thread, used and freed on a worker.
pub const Access = struct {
    e: ?*Engine,
    s: ?*Snapshot,
    scope: *c.Scope,
    mode: c.PermissionMode,

    pub const Answer = enum { denied, automatic, asks };

    pub fn init(engine: ?*Engine, scope: *c.Scope) Access {
        const e = engine orelse return .{ .e = null, .s = null, .scope = scope, .mode = .default };
        return .{ .e = e, .s = e.snapshot.retain(), .scope = scope, .mode = e.effectiveMode(scope) };
    }

    pub fn deinit(x: Access) void {
        if (x.s) |s| s.release();
    }

    pub fn read(x: Access, a: Allocator, facts: paths.Facts) Allocator.Error!Answer {
        const s = x.s orelse return .automatic;
        if (s.toolRule(.deny, "Read") != null) return .denied;
        const own = try paths.checkRead(a, s, try s.workspace(a, x.scope.workspace), try internalDirs(a, x.e.?, x.scope), facts);
        return switch (try combine(a, s, "Read", .none, x.mode, own)) {
            .allow => .automatic,
            .ask => .asks,
            .deny => if (own == .deny) .denied else .asks,
        };
    }

    /// Whether search results must leave out some files.
    pub fn filters(x: Access) bool {
        return if (x.s) |s| s.hasContentRule(.deny, "Read") else false;
    }

    /// For files found below a directory without following links.
    pub fn hides(x: Access, a: Allocator, path: []const u8) Allocator.Error!bool {
        return x.hidesFacts(a, .{ .lexical = path, .real = null });
    }

    /// Like `hides`, checking both the lexical path and its resolved target.
    pub fn hidesFacts(x: Access, a: Allocator, facts: paths.Facts) Allocator.Error!bool {
        const s = x.s orelse return false;
        return try paths.readDeny(a, s, try s.workspace(a, x.scope.workspace), facts) != null;
    }

    /// Effective workspace roots, including directories added while the session runs.
    pub fn workspaceRoots(x: Access, a: Allocator) Allocator.Error![]const []const u8 {
        const s = x.s orelse return x.scope.workspace.write_roots;
        return (try s.workspace(a, x.scope.workspace)).write_roots;
    }
};

const Check = struct {
    e: *Engine,
    s: *Snapshot,
    scope: *c.Scope,
    target: c.PermissionTarget,
    hook: c.HookVerdict,
    mode: c.PermissionMode,
    overlay: []const []const u8,
    cancel: *const c.Cancel,
    again: bool,
    cwd: []const u8,
    cont: c.DecisionCont,
    decision: c.Decision = undefined,
};

/// `call.arena` must live until `cont` ran. Runs on a worker.
pub fn check(e: *Engine, call: *c.ToolCall, target: c.PermissionTarget, hook: c.HookVerdict, overlay: ?*const c.QueryOverlay, cont: c.DecisionCont) void {
    e.start(call, target, hook, overlay, false, cont);
}

/// After an approval: only sealed directories and deny rules can still refuse.
/// Resolves paths again, because files can have changed meanwhile.
pub fn recheck(e: *Engine, call: *c.ToolCall, target: c.PermissionTarget, cont: c.DecisionCont) void {
    e.start(call, target, .none, null, true, cont);
}

fn start(e: *Engine, call: *c.ToolCall, target: c.PermissionTarget, hook: c.HookVerdict, overlay: ?*const c.QueryOverlay, again: bool, cont: c.DecisionCont) void {
    const x = call.arena.create(Check) catch @panic("out of memory"); // the call would wait forever
    x.* = .{
        .e = e,
        .s = e.snapshot.retain(),
        .scope = call.scope,
        .target = target,
        .hook = hook,
        .mode = e.effectiveMode(call.scope),
        .overlay = if (overlay) |o| o.allowed_tools else &.{},
        .cancel = call.cancel,
        .again = again,
        .cwd = call.scope.cwd,
        .cont = cont,
    };
    call.scope.retain();
    e.rt.spawn(.{ .ctx = x, .func = finished }, work, x) catch @panic("out of memory");
}

fn work(arena: Allocator, x: *Check) c.Runtime.Result {
    if (x.again and x.e.test_recheck_ms > 0) std.Io.sleep(x.e.rt.io, .fromMilliseconds(@intCast(x.e.test_recheck_ms)), .awake) catch {};
    x.decision = decide(arena, x) catch
        // Undecided is not allowed.
        .{ .deny = .{ .kind = .other, .message = "Out of memory while checking permissions." } };
    return .{};
}

fn finished(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
    const x: *Check = @ptrCast(@alignCast(ctx.?));
    const scope = x.scope;
    x.s.release();
    x.cont.func(x.cont.ctx, rt, &x.decision);
    scope.release();
}

fn decide(a: Allocator, x: *Check) Allocator.Error!c.Decision {
    if (x.target.refusal) |why| return .{ .deny = .{ .kind = .other, .message = why } };
    // Overlay rules act like session rules, for this call only.
    var view = x.s.*;
    if (x.overlay.len > 0) {
        var allow: std.ArrayList(rules.Rule) = .empty;
        try allow.appendSlice(a, x.s.allow);
        for (x.overlay) |text| try allow.append(a, try rules.parse(a, text));
        view.allow = allow.items;
    }
    const s: *const Snapshot = &view;
    const tool = x.target.tool;
    if (s.toolRule(.deny, tool)) |r| return .{ .deny = .{
        .kind = .rule,
        .message = try std.fmt.allocPrint(a, "{s} is denied by a {s} rule: {s}", .{ tool, r.source.wireName(), r.text }),
    } };
    const own = if (x.again) try stillDenied(a, x, s) else try toolDecision(a, x, s);
    if (x.again) return own;
    return combine(a, s, tool, x.hook, x.mode, own);
}

/// What the kind of tool says, before tool-level rules and the mode.
fn toolDecision(a: Allocator, x: *Check, s: *const Snapshot) Allocator.Error!c.Decision {
    const io = x.e.rt.io;
    const w = try s.workspace(a, x.scope.workspace);
    switch (x.target.kind) {
        .read_path => |p| return paths.checkRead(a, s, w, try internalDirs(a, x.e, x.scope), try paths.resolve(a, io, p)),
        .write_path => |p| return paths.checkWrite(a, s, w, try paths.resolve(a, io, p)),
        .shell => |sh| return bash.check(a, try bashInput(a, x, s, sh.command, sh.cwd)),
        .web_fetch => |url| return web_fetch.check(a, s, url),
        .none, .content => {
            const content: ?[]const u8 = if (x.target.kind == .content) x.target.kind.content else null;
            if (content) |text| {
                for ([_]c.RuleBehavior{ .deny, .ask, .allow }) |b| for (s.list(b)) |r| {
                    const pattern = r.content orelse continue;
                    // Types of agents are written in any case, without patterns.
                    const fits = if (std.mem.eql(u8, x.target.tool, "Agent")) std.ascii.eqlIgnoreCase(pattern, text) else rules.matchContent(pattern, text, .{});
                    if (!rules.toolMatches(r.tool, x.target.tool) or !fits) continue;
                    const message = try std.fmt.allocPrint(a, "{s} is covered by a {s} rule: {s}", .{ x.target.tool, r.source.wireName(), r.text });
                    return switch (b) {
                        .deny => .{ .deny = .{ .kind = .rule, .message = message } },
                        .ask => .{ .ask = .{ .reason = .{ .kind = .rule, .message = message } } },
                        .allow => .{ .allow = .{ .explicit = true } },
                    };
                };
            }
            if (x.target.default == .allow) return .{ .allow = .{} };
            const suggestions = try a.alloc(c.PermissionUpdate, 1);
            suggestions[0] = .{ .add_rules = .{ .rules = try a.dupe([]const u8, &.{x.target.tool}), .behavior = .allow, .destination = .local } };
            return .{ .ask = .{ .reason = .{ .kind = .other, .message = try std.fmt.allocPrint(a, "Allow {s}?", .{x.target.tool}) }, .fillable = true, .suggestions = suggestions } };
        },
    }
}

fn stillDenied(a: Allocator, x: *Check, s: *const Snapshot) Allocator.Error!c.Decision {
    const io = x.e.rt.io;
    const w = try s.workspace(a, x.scope.workspace);
    const reason: ?c.Reason = switch (x.target.kind) {
        .read_path => |p| try paths.readDeny(a, s, w, try paths.resolve(a, io, p)),
        .write_path => |p| try paths.writeDeny(a, s, w, try paths.resolve(a, io, p)),
        .shell => |sh| {
            const in = try bashInput(a, x, s, sh.command, sh.cwd);
            return try bash.denied(a, in, try analyze.analyze(a, sh.command)) orelse .{ .allow = .{} };
        },
        .none => null,
        .web_fetch => |url| try web_fetch.denied(a, s, url),
        .content => {
            const d = try toolDecision(a, x, s);
            return if (d == .deny) d else .{ .allow = .{} };
        },
    };
    return if (reason) |r| .{ .deny = r } else .{ .allow = .{} };
}

/// Files of this session and shared instructions: Read never asks for them.
fn internalDirs(a: Allocator, e: *const Engine, scope: *const c.Scope) Allocator.Error![]const []const u8 {
    const id = scope.session_id;
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, &.{ try e.data.toolResults(a, id), try e.data.tasks(a, id), try e.data.subagents(a, id) });
    try out.appendSlice(a, e.readable);
    return out.items;
}

fn bashInput(a: Allocator, x: *Check, s: *const Snapshot, command: []const u8, cwd: []const u8) Allocator.Error!bash.Input {
    return .{
        .command = command,
        .cwd = cwd,
        .s = s,
        .w = try s.workspace(a, x.scope.workspace),
        .internal = try internalDirs(a, x.e, x.scope),
        .io = x.e.rt.io,
        .env = x.e.rt.env,
        .cancel = x.cancel,
    };
}

/// Steps 5 to 10 of 02 §5.2.
fn combine(a: Allocator, s: *const Snapshot, tool: []const u8, hook: c.HookVerdict, mode: c.PermissionMode, own: c.Decision) Allocator.Error!c.Decision {
    if (own == .deny) return own;
    var q: c.Ask = undefined;
    var by_hook = false;
    if (own == .ask and own.ask.bypass_immune) {
        q = own.ask;
    } else if (s.toolRule(.ask, tool)) |r| {
        q = .{ .reason = .{ .kind = .rule, .message = try std.fmt.allocPrint(a, "A {s} rule requires confirmation: {s}", .{ r.source.wireName(), r.text }) } };
    } else if (hook == .ask) {
        q = .{ .reason = .{ .kind = .hook, .message = "A hook asked for confirmation." }, .bypass_immune = true };
        by_hook = true;
    } else switch (own) {
        .allow => return own,
        .deny => unreachable, // returned above
        .ask => |ask| {
            if (ask.fillable and (hook == .allow or s.toolRule(.allow, tool) != null)) return .{ .allow = .{ .explicit = true } };
            q = ask;
        },
    }
    return switch (mode) {
        .dont_ask => .{ .deny = .{ .kind = .mode, .message = dont_ask_text } },
        .bypass_permissions => if (q.bypass_immune) .{ .ask = q } else .{ .allow = .{} },
        .accept_edits => if (q.fillable and (std.mem.eql(u8, tool, "Write") or std.mem.eql(u8, tool, "Edit"))) .{ .allow = .{} } else .{ .ask = q },
        .default, .auto, .plan => .{ .ask = q },
    };
}
