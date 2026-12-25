//! Decides about files: what a path really is, which rule covers it, which
//! files are protected, and whether a read or write is inside the workspace.
//! `resolve` touches the file system; everything else is pure.

const std = @import("std");
const builtin = @import("builtin");
const glob = @import("../base/glob.zig");
const nfc = @import("../base/unicode_nfc.zig");
const c = @import("../runtime/contracts.zig");
const rules = @import("rules.zig");
const Snapshot = @import("Snapshot.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// File names differ only by case and Unicode normalization on macOS file systems.
const fold_case = builtin.os.tag.isDarwin();
const fold_unicode = builtin.os.tag.isDarwin();
const compare_opts: nfc.EqlOptions = .{ .fold_unicode = fold_unicode, .fold_case = fold_case };
const max_links = 40;

/// The path as written, and where it leads.
pub const Facts = struct {
    lexical: []const u8,
    /// null when it could not be determined.
    real: ?[]const u8,
    /// Why `real` could not be determined, when known.
    resolve_err: ?anyerror = null,

    /// One or two paths to check; both must be acceptable.
    fn both(f: *const Facts, out: *[2][]const u8) [][]const u8 {
        return f.bothWithOpts(out, compare_opts);
    }

    fn bothWithOpts(f: *const Facts, out: *[2][]const u8, opts: nfc.EqlOptions) [][]const u8 {
        out[0] = f.lexical;
        const real = f.real orelse return out[0..1];
        if (sameWithOpts(real, f.lexical, opts)) return out[0..1];
        out[1] = real;
        return out[0..2];
    }
};

/// `path` must be absolute. For something that does not exist yet, resolves
/// the closest existing parent. Worker threads only.
pub fn resolve(a: Allocator, io: Io, path: []const u8) Allocator.Error!Facts {
    const lexical = try std.fs.path.resolve(a, &.{path});
    var rest: []const u8 = "";
    var head: []const u8 = lexical;
    var links: usize = 0;
    while (true) {
        const real = Io.Dir.cwd().realPathFileAlloc(io, head, a) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => {
                // A link to a missing target: a write would go to the target.
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                if (Io.Dir.cwd().readLink(io, head, &buf)) |n| {
                    links += 1;
                    if (links > max_links) return .{ .lexical = lexical, .real = null, .resolve_err = error.SymLinkLoop };
                    head = try std.fs.path.resolve(a, &.{ std.fs.path.dirname(head) orelse "/", buf[0..n] });
                    continue;
                } else |_| {}
                const parent = std.fs.path.dirname(head) orelse return .{ .lexical = lexical, .real = null, .resolve_err = e };
                rest = try std.fs.path.join(a, &.{ std.fs.path.basename(head), rest });
                head = parent;
                continue;
            },
            else => return .{ .lexical = lexical, .real = null, .resolve_err = e },
        };
        const full = if (rest.len == 0) real else try std.fs.path.join(a, &.{ real, std.mem.trimEnd(u8, rest, "/") });
        return .{ .lexical = lexical, .real = full };
    }
}

/// `/private/tmp` and `/tmp` are the same directory on macOS.
fn unalias(p: []const u8) []const u8 {
    if (!builtin.os.tag.isDarwin()) return p;
    for ([_][]const u8{ "/private/tmp", "/private/var", "/private/etc" }) |x| {
        if (startsWith(p, x, fold_case) and (p.len == x.len or p[x.len] == '/')) return p["/private".len..];
    }
    return p;
}

fn startsWith(s: []const u8, prefix: []const u8, case_insensitive: bool) bool {
    if (s.len < prefix.len) return false;
    return if (case_insensitive) std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix) else std.mem.startsWith(u8, s, prefix);
}

pub fn same(a: []const u8, b: []const u8) bool {
    return sameWithOpts(a, b, compare_opts);
}

fn sameWithOpts(a: []const u8, b: []const u8, opts: nfc.EqlOptions) bool {
    const x = unalias(a);
    const y = unalias(b);
    if (!opts.fold_unicode or (nfc.isAscii(x) and nfc.isAscii(y))) {
        return x.len == y.len and startsWith(x, y, opts.fold_case);
    }
    var ix = std.mem.splitScalar(u8, x, '/');
    var iy = std.mem.splitScalar(u8, y, '/');
    while (true) {
        const sx = ix.next();
        const sy = iy.next();
        if (sx == null and sy == null) return true;
        if (sx == null or sy == null) return false;
        if (!nfc.eql(sx.?, sy.?, opts)) return false;
    }
}

/// The part of `path` below `dir`: "" for `dir` itself, null when outside.
/// Compares whole segments.
pub fn below(dir_raw: []const u8, path_raw: []const u8) ?[]const u8 {
    return belowWithOpts(dir_raw, path_raw, compare_opts);
}

fn belowWithOpts(dir_raw: []const u8, path_raw: []const u8, opts: nfc.EqlOptions) ?[]const u8 {
    const dir = std.mem.trimEnd(u8, unalias(dir_raw), "/");
    const path = unalias(path_raw);
    if (!opts.fold_unicode or (nfc.isAscii(dir) and nfc.isAscii(path))) {
        if (!startsWith(path, dir, opts.fold_case)) return null;
        if (path.len == dir.len) return "";
        if (path[dir.len] != '/') return null;
        return path[dir.len + 1 ..];
    }
    if (dir.len == 0) {
        if (path.len == 0) return "";
        if (path[0] != '/') return null;
        return path[1..];
    }
    if (path.len == 0 or (dir[0] == '/') != (path[0] == '/')) return null;
    var di: usize = if (dir[0] == '/') 1 else 0;
    var pi: usize = if (path[0] == '/') 1 else 0;
    while (di < dir.len) {
        const d_end = std.mem.findScalarPos(u8, dir, di, '/') orelse dir.len;
        if (pi >= path.len) return null;
        const p_end = std.mem.findScalarPos(u8, path, pi, '/') orelse path.len;
        if (!nfc.eql(dir[di..d_end], path[pi..p_end], opts)) return null;
        di = if (d_end < dir.len) d_end + 1 else dir.len;
        pi = p_end;
        if (di < dir.len) {
            if (pi >= path.len or path[pi] != '/') return null;
            pi += 1;
        }
    }
    if (pi == path.len) return "";
    if (path[pi] != '/') return null;
    return path[pi + 1 ..];
}

fn inAny(dirs: []const []const u8, path: []const u8) bool {
    return inAnyWithOpts(dirs, path, compare_opts);
}

fn inAnyWithOpts(dirs: []const []const u8, path: []const u8, opts: nfc.EqlOptions) bool {
    for (dirs) |d| if (belowWithOpts(d, path, opts) != null) return true;
    return false;
}

// ---- protected files --------------------------------------------------------

const protected_dirs = [_][]const u8{ ".git", ".vscode", ".idea", ".husky" };
const protected_files = [_][]const u8{
    ".gitconfig", ".gitmodules", ".bashrc",    ".bash_profile", ".zshrc",
    ".zprofile",  ".profile",    ".ripgreprc", ".mcp.json",
    // In a worktree `.git` is a file.
        ".git",
};
/// Below the project configuration directory, free to edit.
const open_subdirs = [_][]const u8{ "commands", "agents", "skills" };

/// Files that can run code or change what is allowed. Looks at the part of the
/// path below the workspace root, or at all of it.
fn protected(s: *const Snapshot, w: c.Workspace, path: []const u8) bool {
    return protectedWithOpts(s, w, path, compare_opts);
}

fn protectedWithOpts(s: *const Snapshot, w: c.Workspace, path: []const u8, opts: nfc.EqlOptions) bool {
    // The user's configuration, whatever its directory is called, holds
    // sessions, credentials and settings. When the home directory is the
    // project, worktrees of agents are there too.
    if (belowWithOpts(s.data_root, path, opts)) |rest| {
        const first = std.mem.sliceTo(rest, '/');
        const open = first.len < rest.len and for (open_subdirs ++ .{"worktrees"}) |d| {
            if (std.ascii.eqlIgnoreCase(d, first)) break true;
        } else false;
        if (!open) return true;
    }
    const part = belowWithOpts(w.root, path, opts) orelse path;
    var it = std.mem.tokenizeScalar(u8, part, '/');
    while (it.next()) |seg| {
        const last = it.peek() == null;
        if (last) {
            for (protected_files) |f| if (std.ascii.eqlIgnoreCase(f, seg)) return true;
            return false;
        }
        for (protected_dirs) |d| if (std.ascii.eqlIgnoreCase(d, seg)) return true;
        if (nfc.eql(s.config_dir_name, seg, .{ .fold_unicode = opts.fold_unicode, .fold_case = true })) {
            const next = it.peek().?;
            const open = for (open_subdirs) |d| {
                if (std.ascii.eqlIgnoreCase(d, next)) break true;
            } else false;
            if (!open) return true;
        }
    }
    return false;
}

// ---- rules ------------------------------------------------------------------

const Operation = enum { Read, Edit };

/// The first rule of `behavior` that covers `path`.
fn match(a: Allocator, s: *const Snapshot, w: c.Workspace, op: Operation, behavior: c.RuleBehavior, path: []const u8) Allocator.Error!?rules.Rule {
    return matchWithOpts(a, s, w, op, behavior, path, compare_opts);
}

fn matchWithOpts(a: Allocator, s: *const Snapshot, w: c.Workspace, op: Operation, behavior: c.RuleBehavior, path: []const u8, opts: nfc.EqlOptions) Allocator.Error!?rules.Rule {
    const mapped = try mirrorWithOpts(a, w, path, opts);
    for (s.list(behavior)) |r| {
        const pattern = r.content orelse continue;
        if (!std.mem.eql(u8, r.tool, @tagName(op))) continue;
        if (try coversWithOpts(a, s, w, r, pattern, mapped orelse path, opts)) return r;
        // Restrictions also apply to the path as it is.
        if (mapped != null and behavior != .allow and try coversWithOpts(a, s, w, r, pattern, path, opts)) return r;
    }
    return null;
}

/// A path in a worktree, moved to where it would be in the original checkout,
/// so that rules written for the project hold there too.
fn mirrorWithOpts(a: Allocator, w: c.Workspace, path: []const u8, opts: nfc.EqlOptions) Allocator.Error!?[]const u8 {
    if (sameWithOpts(w.root, w.project_root, opts)) return null;
    const rest = belowWithOpts(w.root, path, opts) orelse return null;
    var base = w.project_root;
    var found = false;
    for (w.sealed) |dir| if (belowWithOpts(dir, w.project_root, opts) != null and (!found or dir.len > base.len)) {
        base = dir;
        found = true;
    };
    return try std.fs.path.join(a, &.{ base, rest });
}

/// gitignore semantics, relative to the root the pattern's prefix names.
fn coversWithOpts(a: Allocator, s: *const Snapshot, w: c.Workspace, r: rules.Rule, pattern: []const u8, path: []const u8, opts: nfc.EqlOptions) Allocator.Error!bool {
    var root: []const u8 = "/";
    var relative = pattern;
    if (std.mem.startsWith(u8, pattern, "//")) {
        relative = pattern[1..];
    } else if (std.mem.startsWith(u8, pattern, "~/")) {
        relative = pattern[1..];
        root = s.home;
    } else if (pattern[0] == '/') {
        root = if (r.source == .user) s.home else w.project_root;
    } else {
        // No root: QC compares only the last segment of the path.
        return ignoresWithOpts(a, try std.fmt.allocPrint(a, "/{s}", .{pattern}), std.fs.path.basename(path), opts);
    }
    if (std.mem.eql(u8, root, "/")) {
        // The aliases of macOS would otherwise need two rules.
        return try ignoresWithOpts(a, relative, std.mem.trimStart(u8, path, "/"), opts) or
            try ignoresWithOpts(a, relative, std.mem.trimStart(u8, unalias(path), "/"), opts);
    }
    return ignoresWithOpts(a, relative, belowWithOpts(root, path, opts) orelse return false, opts);
}

fn ignoresWithOpts(a: Allocator, pattern: []const u8, path: []const u8, opts: nfc.EqlOptions) Allocator.Error!bool {
    const p = if (std.mem.endsWith(u8, pattern, "/**")) pattern[0 .. pattern.len - 3] else pattern;
    if (path.len == 0) return p.len == 0 or std.mem.eql(u8, p, "/") or std.mem.eql(u8, p, ".");
    if (p.len == 0 or std.mem.eql(u8, p, "/")) return false;
    // A newline would make two patterns of one.
    if (std.mem.findScalar(u8, p, '\n') != null) return false;
    const file: glob.IgnoreFile = try .parse(a, "", try nfc.normalizeForCompare(a, p, opts));
    return glob.isIgnored(&.{file}, try nfc.normalizeForCompare(a, path, opts), false);
}

/// Whether a content rule for paths can never match, and why.
pub fn uselessPattern(content: []const u8) bool {
    if (content.len == 0) return true;
    if (content[0] == '/' or std.mem.startsWith(u8, content, "~/")) return false;
    const p = if (std.mem.endsWith(u8, content, "/**")) content[0 .. content.len - 3] else content;
    return std.mem.findScalar(u8, p, '/') != null and !std.mem.startsWith(u8, p, "**/");
}

// ---- decisions --------------------------------------------------------------

fn ruleAsk(a: Allocator, r: rules.Rule) Allocator.Error!c.Decision {
    return .{ .ask = .{ .reason = .{
        .kind = .rule,
        .message = try std.fmt.allocPrint(a, "A {s} rule requires confirmation: {s}", .{ r.source.wireName(), r.text }),
    } } };
}

fn ask(kind: @FieldType(c.Reason, "kind"), message: []const u8) c.Decision {
    return .{ .ask = .{ .reason = .{ .kind = kind, .message = message } } };
}

pub fn readDeny(a: Allocator, s: *const Snapshot, w: c.Workspace, f: Facts) Allocator.Error!?c.Reason {
    return readDenyWithOpts(a, s, w, f, compare_opts);
}

fn readDenyWithOpts(a: Allocator, s: *const Snapshot, w: c.Workspace, f: Facts, opts: nfc.EqlOptions) Allocator.Error!?c.Reason {
    var buf: [2][]const u8 = undefined;
    for (f.bothWithOpts(&buf, opts)) |p| if (try matchWithOpts(a, s, w, .Read, .deny, p, opts)) |r| return .{
        .kind = .rule,
        .message = try std.fmt.allocPrint(a, "Reading this path is denied by a {s} rule: {s}", .{ r.source.wireName(), f.lexical }),
    };
    return null;
}

/// `internal` holds the directories of this session that Read may always see.
pub fn checkRead(a: Allocator, s: *const Snapshot, w: c.Workspace, internal: []const []const u8, f: Facts) Allocator.Error!c.Decision {
    return checkReadWithOpts(a, s, w, internal, f, compare_opts);
}

fn checkReadWithOpts(a: Allocator, s: *const Snapshot, w: c.Workspace, internal: []const []const u8, f: Facts, opts: nfc.EqlOptions) Allocator.Error!c.Decision {
    if (try readDenyWithOpts(a, s, w, f, opts)) |r| return .{ .deny = r };
    var buf: [2][]const u8 = undefined;
    const list = f.bothWithOpts(&buf, opts);
    for (list) |p| if (try matchWithOpts(a, s, w, .Read, .ask, p, opts)) |r| return ruleAsk(a, r);
    const real = f.real orelse return ask(.safety_check, try std.fmt.allocPrint(a, "The real location of {s} cannot be determined.", .{f.lexical}));
    if ((try checkWriteWithOpts(a, s, w, f, opts)) == .allow) return .{ .allow = .{ .explicit = true } };

    var inside: usize = 0;
    var private: usize = 0;
    for (list) |p| {
        if (inAnyWithOpts(w.read_roots, p, opts)) inside += 1;
        if (inAnyWithOpts(internal, p, opts)) private += 1;
    }
    if (inside == list.len or private == list.len) return .{ .allow = .{} };
    // The rule must cover where the path leads, or a link would widen it.
    for (list) |p| {
        if (inAnyWithOpts(w.read_roots, p, opts) or inAnyWithOpts(internal, p, opts)) continue;
        if (try matchWithOpts(a, s, w, .Read, .allow, p, opts) == null) break;
    } else return .{ .allow = .{ .explicit = true } };
    if (inAnyWithOpts(w.read_roots, f.lexical, opts)) return ask(.other, try std.fmt.allocPrint(
        a,
        "This path is a symlink that resolves outside the working directory: {s} → {s}",
        .{ f.lexical, real },
    ));
    return ask(.working_dir, try std.fmt.allocPrint(a, "Allow reading {s}?", .{f.lexical}));
}

/// The reason when a worktree agent leaves its worktree for the checkout it
/// was split from. No mode, rule or person can allow that.
pub fn sealedReason(a: Allocator, w: c.Workspace, f: Facts) Allocator.Error!?c.Reason {
    return sealedReasonWithOpts(a, w, f, compare_opts);
}

fn sealedReasonWithOpts(a: Allocator, w: c.Workspace, f: Facts, opts: nfc.EqlOptions) Allocator.Error!?c.Reason {
    var buf: [2][]const u8 = undefined;
    for (f.bothWithOpts(&buf, opts)) |p| if (inAnyWithOpts(w.sealed, p, opts) and belowWithOpts(w.root, p, opts) == null) return .{
        .kind = .safety_check,
        .message = try std.fmt.allocPrint(a, "{s} is in the main working tree. Use the matching path under {s}.", .{ f.lexical, w.root }),
    };
    return null;
}

/// Sealed directories and deny rules: what still holds after an approval.
pub fn writeDeny(a: Allocator, s: *const Snapshot, w: c.Workspace, f: Facts) Allocator.Error!?c.Reason {
    return writeDenyWithOpts(a, s, w, f, compare_opts);
}

fn writeDenyWithOpts(a: Allocator, s: *const Snapshot, w: c.Workspace, f: Facts, opts: nfc.EqlOptions) Allocator.Error!?c.Reason {
    if (try sealedReasonWithOpts(a, w, f, opts)) |r| return r;
    var buf: [2][]const u8 = undefined;
    for (f.bothWithOpts(&buf, opts)) |p| if (try matchWithOpts(a, s, w, .Edit, .deny, p, opts)) |r| return .{
        .kind = .rule,
        .message = try std.fmt.allocPrint(a, "Writing to this path is denied by a {s} rule: {s}", .{ r.source.wireName(), f.lexical }),
    };
    return null;
}

/// First Edit ask rule matching `f`, if any.
pub fn writeAsk(a: Allocator, s: *const Snapshot, w: c.Workspace, f: Facts) Allocator.Error!?c.Decision {
    var buf: [2][]const u8 = undefined;
    for (f.both(&buf)) |p| if (try match(a, s, w, .Edit, .ask, p)) |r| return try ruleAsk(a, r);
    return null;
}

/// Whether `f` resolves (both lexically and after symlink resolution) to the
/// session's designated plan file `plan_file` directly inside its plans
/// directory. Rejects broken/looping links and symlinks pointing elsewhere,
/// including when `plan_file` itself has been replaced by a symlink.
pub fn isPlanFile(a: Allocator, io: Io, plan_file: []const u8, f: Facts) Allocator.Error!bool {
    const target_real = f.real orelse return false;
    const plans_dir = std.fs.path.dirname(plan_file) orelse return false;
    const base = std.fs.path.basename(plan_file);
    if (base.len == 0) return false;
    const dir_facts = try resolve(a, io, plans_dir);
    const dir_real = dir_facts.real orelse return false;
    const rel = below(dir_real, target_real) orelse return false;
    if (std.mem.findScalar(u8, rel, '/') != null or !same(rel, base)) return false;
    const pf = try resolve(a, io, plan_file);
    const pf_real = pf.real orelse return false;
    return same(f.lexical, pf.lexical) and same(target_real, pf_real);
}

pub fn checkWrite(a: Allocator, s: *const Snapshot, w: c.Workspace, f: Facts) Allocator.Error!c.Decision {
    return checkWriteWithOpts(a, s, w, f, compare_opts);
}

fn checkWriteWithOpts(a: Allocator, s: *const Snapshot, w: c.Workspace, f: Facts, opts: nfc.EqlOptions) Allocator.Error!c.Decision {
    if (try writeDenyWithOpts(a, s, w, f, opts)) |r| return .{ .deny = r };
    var buf: [2][]const u8 = undefined;
    const list = f.bothWithOpts(&buf, opts);
    for (list) |p| if (protectedWithOpts(s, w, p, opts)) return ask(.safety_check, try std.fmt.allocPrint(
        a,
        "This file path is sensitive and requires explicit approval: {s}",
        .{f.lexical},
    ));
    for (list) |p| if (try matchWithOpts(a, s, w, .Edit, .ask, p, opts)) |r| return ruleAsk(a, r);
    const real = f.real orelse return ask(.safety_check, try std.fmt.allocPrint(a, "The real location of {s} cannot be determined.", .{f.lexical}));
    // With a link, the rule must name the file that is written.
    if (try matchWithOpts(a, s, w, .Edit, .allow, if (inAnyWithOpts(w.write_roots, real, opts)) f.lexical else real, opts) != null) return .{ .allow = .{ .explicit = true } };
    const lexical_inside = inAnyWithOpts(w.write_roots, f.lexical, opts);
    if (!inAnyWithOpts(w.write_roots, real, opts)) {
        var d = ask(.other, if (lexical_inside)
            try std.fmt.allocPrint(a, "This path is a symlink that resolves outside the working directory: {s} → {s}", .{ f.lexical, real })
        else
            try std.fmt.allocPrint(a, "Writing to paths outside the workspace requires confirmation: {s}", .{f.lexical}));
        d.ask.blocked_path = real;
        return d;
    }
    if (!lexical_inside) {
        var d = ask(.other, try std.fmt.allocPrint(a, "Writing to paths outside the workspace requires confirmation: {s}", .{f.lexical}));
        d.ask.blocked_path = f.lexical;
        return d;
    }
    var d = ask(.other, try std.fmt.allocPrint(a, "Allow writing to {s}?", .{f.lexical}));
    d.ask.fillable = true;
    d.ask.suggestions = &.{.{ .set_mode = .{ .mode = .accept_edits, .destination = .session } }};
    return d;
}

// ---- tests ------------------------------------------------------------------

fn plain(p: []const u8) Facts {
    return .{ .lexical = p, .real = p };
}

test "permission paths: containment" {
    try std.testing.expectEqualStrings("a", below("/ws", "/ws/a").?);
    try std.testing.expectEqualStrings("", below("/ws/", "/ws").?);
    try std.testing.expect(below("/ws", "/ws2/a") == null);
    try std.testing.expectEqualStrings("..cache", below("/ws", "/ws/..cache").?);
    try std.testing.expectEqualStrings("etc", below("/", "/etc").?);
    if (fold_case) {
        try std.testing.expectEqualStrings("x", below("/private/tmp/a", "/tmp/A/x").?);
        try std.testing.expect(same("/private/tmp", "/TMP"));
    }
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    s: Snapshot = undefined,

    fn init(f: *Fixture, allow: []const []const u8, deny: []const []const u8, asks: []const []const u8) !void {
        f.s = .{ .arena = f.arena, .home = "/h", .data_root = "/h/.qoder", .config_dir_name = ".qoder" };
        const a = f.arena.allocator();
        inline for (.{ "allow", "deny", "ask" }, .{ allow, deny, asks }) |name, list| {
            const out = try a.alloc(rules.Rule, list.len);
            for (out, list) |*r, text| {
                r.* = try rules.parse(a, text);
                r.source = .project;
            }
            @field(f.s, name) = out;
        }
    }
    fn write(f: *Fixture, w: c.Workspace, facts: Facts) ![]const u8 {
        const d = try checkWrite(f.arena.allocator(), &f.s, w, facts);
        return switch (d) {
            .allow => "allow",
            .deny => "deny",
            .ask => |q| if (q.fillable) "ask" else if (q.reason.kind == .safety_check) "protected" else if (q.reason.kind == .rule) "rule" else "outside",
        };
    }
    fn read(f: *Fixture, w: c.Workspace, facts: Facts) ![]const u8 {
        const d = try checkRead(f.arena.allocator(), &f.s, w, &.{"/h/.qoder/projects/p/s/tool-results"}, facts);
        return @tagName(d);
    }
};

const main_ws: c.Workspace = .{ .root = "/P", .project_root = "/P", .write_roots = &.{ "/P", "/extra" }, .read_roots = &.{ "/P", "/extra" } };

test "permission paths: writes" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    try f.init(&.{ "Edit(/ok/**)", "Edit(/.git/**)", "Edit(//out/**)" }, &.{ "Edit(/secrets/**)", "Edit(*.key)", "Edit(~/x)" }, &.{"Edit(/ask/**)"});
    const cases = [_][2][]const u8{
        .{ "/P/a", "ask" },                              .{ "/P/ok/a", "allow" },                             .{ "/P/secrets/k", "deny" },
        .{ "/P/b/c.key", "deny" },                       .{ "/h/x", "deny" },                                 .{ "/P/ask/q", "rule" },
        .{ "/P/.git/hooks/x", "protected" },             .{ "/P/.git", "protected" },                         .{ "/P/sub/.bashrc", "protected" },
        .{ "/P/.mcp.json", "protected" },                .{ "/P/.qoder/settings.json", "protected" },         .{ "/P/.qoder/skills/x", "ask" },
        .{ "/P/.qoder/worktrees/a/src/x", "protected" }, .{ "/P2/a", "outside" },                             .{ "/out/a", "allow" },
        .{ "/extra/a", "ask" },                          .{ "/h/.qoder/permissions/user.json", "protected" }, .{ "/P/..cache", "ask" },
        .{ "/P/.GIT/hooks/x", "protected" },             .{ "/P/a/.husky/pre-commit", "protected" },
    };
    for (cases) |x| {
        const got = try f.write(main_ws, plain(x[0]));
        std.testing.expectEqualStrings(x[1], got) catch |e| {
            std.debug.print("path {s}\n", .{x[0]});
            return e;
        };
    }
    try std.testing.expectEqualStrings("outside", try f.write(main_ws, .{ .lexical = "/P/link", .real = "/etc/x" }));
    // The rule names the link, not the file behind it.
    try std.testing.expectEqualStrings("outside", try f.write(main_ws, .{ .lexical = "/P/ok/link", .real = "/etc/x" }));
    try std.testing.expectEqualStrings("deny", try f.write(main_ws, .{ .lexical = "/P/link", .real = "/P/secrets/k" }));
    try std.testing.expectEqualStrings("protected", try f.write(main_ws, .{ .lexical = "/P/link", .real = "/P/.git/config" }));
    try std.testing.expectEqualStrings("protected", try f.write(main_ws, .{ .lexical = "/P/x", .real = null }));
}

test "permission paths: the configuration of the user" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    try f.init(&.{}, &.{}, &.{});
    // It may have any name, and may be inside the workspace.
    f.s.data_root = "/P/conf";
    for ([_][2][]const u8{
        .{ "/P/conf/settings.json", "protected" }, .{ "/P/conf/mcp-oauth-tokens.json", "protected" }, .{ "/P/conf/projects/p/x.jsonl", "protected" },
        .{ "/P/conf/skills", "protected" },        .{ "/P/conf/skills/a/SKILL.md", "ask" },           .{ "/P/conf/agents/a.md", "ask" },
        .{ "/P/conf/commands/a.md", "ask" },       .{ "/P/conf/worktree-index/r/a", "protected" },    .{ "/P/config/x", "ask" },
    }) |x| try std.testing.expectEqualStrings(x[1], try f.write(main_ws, plain(x[0])));
    // The home directory is the project: an agent works in a worktree there.
    f.s.data_root = "/h/.qoder";
    const agent: c.Workspace = .{ .root = "/h/.qoder/worktrees/a", .project_root = "/h", .write_roots = &.{"/h/.qoder/worktrees/a"}, .read_roots = &.{"/h/.qoder/worktrees/a"} };
    try std.testing.expectEqualStrings("ask", try f.write(agent, plain("/h/.qoder/worktrees/a/src/x")));
    try std.testing.expectEqualStrings("protected", try f.write(agent, plain("/h/.qoder/worktrees/a/.qoder/settings.json")));
    try std.testing.expectEqualStrings("protected", try f.write(agent, plain("/h/.qoder/settings.json")));
    try std.testing.expectEqualStrings("protected", try f.write(main_ws, plain("/h/.qoder/worktrees/a/src/x")));
}

test "permission paths: reads" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    try f.init(&.{"Read(//data/**)"}, &.{ "Read(/secret)", "Read(.env)", "Read(src/a.ts)" }, &.{"Read(/q/**)"});
    const cases = [_][2][]const u8{
        .{ "/P/a", "allow" },                                      .{ "/P/secret", "deny" },                   .{ "/P/secret/x", "deny" }, .{ "/P/sub/.env", "deny" },
        .{ "/P/src/a.ts", "allow" },                               .{ "/P/q/x", "ask" },                       .{ "/etc/hosts", "ask" },   .{ "/data/x", "allow" },
        .{ "/h/.qoder/projects/p/s/tool-results/x.txt", "allow" }, .{ "/h/.qoder/projects/p/t.jsonl", "ask" },
    };
    for (cases) |x| try std.testing.expectEqualStrings(x[1], try f.read(main_ws, plain(x[0])));
    try std.testing.expectEqualStrings("ask", try f.read(main_ws, .{ .lexical = "/P/link", .real = "/etc/hosts" }));
    try std.testing.expectEqualStrings("ask", try f.read(main_ws, .{ .lexical = "/data/link", .real = "/etc/hosts" }));
    try std.testing.expectEqualStrings("deny", try f.read(main_ws, .{ .lexical = "/P/link", .real = "/P/secret/x" }));
    try std.testing.expect(uselessPattern("src/a.ts") and !uselessPattern("/src/a.ts") and !uselessPattern("*.key") and !uselessPattern("**/x"));
}

test "worktree_paths: only the owner may write in a worktree" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    try f.init(&.{ "Edit(//P/**)", "Edit" }, &.{ "Edit(/secrets/**)", "Edit(//P/keys/**)" }, &.{});
    const a: c.Workspace = .{
        .root = "/P/.qoder/worktrees/a",
        .project_root = "/P",
        .write_roots = &.{"/P/.qoder/worktrees/a"},
        .read_roots = &.{ "/P/.qoder/worktrees/a", "/P", "/extra" },
        .sealed = &.{ "/P", "/L" },
        .clean_git_env = true,
    };
    const cases = [_][2][]const u8{
        .{ "/P/.qoder/worktrees/a/src/x.ts", "allow" }, // covered by //P/** through the mirror
        .{ "/P/.qoder/worktrees/a/.qoder/settings.json", "protected" },
        .{ "/P/.qoder/worktrees/a/.git", "protected" },
        .{ "/P/.qoder/worktrees/a/.husky/pre-commit", "protected" },
        .{ "/P/.qoder/worktrees/b/src/x.ts", "deny" },
        .{ "/P/src/x.ts", "deny" },
        .{ "/extra/file", "outside" },
        .{ "/L/src/x.ts", "deny" },
        .{ "/P/.qoder/worktrees/a-evil/x", "deny" },
        .{ "/P/.qoder/worktrees/a/secrets/k", "deny" },
        .{ "/P/.qoder/worktrees/a/keys/k", "deny" },
    };
    for (cases) |x| {
        std.testing.expectEqualStrings(x[1], try f.write(a, plain(x[0]))) catch |e| {
            std.debug.print("path {s}\n", .{x[0]});
            return e;
        };
    }
    try std.testing.expectEqualStrings("deny", try f.write(a, .{ .lexical = "/P/.qoder/worktrees/a/link", .real = "/P/src/x.ts" }));
    try std.testing.expectEqualStrings("allow", try f.read(a, plain("/P/src/x.ts")));

    // The project is a subdirectory of its checkout.
    const sub: c.Workspace = .{
        .root = "/P/.qoder/worktrees/a",
        .project_root = "/P/sub",
        .write_roots = &.{"/P/.qoder/worktrees/a"},
        .read_roots = &.{"/P/.qoder/worktrees/a"},
        .sealed = &.{"/P"},
    };
    try std.testing.expectEqualStrings("deny", try f.write(sub, plain("/P/.qoder/worktrees/a/sub/secrets/k")));
    try std.testing.expectEqualStrings("allow", try f.write(sub, plain("/P/.qoder/worktrees/a/secrets/k")));
}

test "permission paths: links and missing files" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "dir");
    try tmp.dir.symLink(io, "dir", "link", .{});
    try tmp.dir.symLink(io, "/nonexistent/target", "dangling", .{});
    try tmp.dir.symLink(io, "loop", "loop", .{});
    const at = struct {
        fn at(al: Allocator, r: []const u8, p: []const u8) ![]const u8 {
            return std.fs.path.join(al, &.{ r, p });
        }
    }.at;
    const missing = try resolve(a, io, try at(a, root, "link/new/file"));
    try std.testing.expectEqualStrings(try at(a, root, "dir/new/file"), missing.real.?);
    const dangling = try resolve(a, io, try at(a, root, "dangling"));
    try std.testing.expectEqualStrings("/nonexistent/target", dangling.real.?);
    try std.testing.expect((try resolve(a, io, try at(a, root, "loop"))).real == null);
    const up = try resolve(a, io, try at(a, root, "dir/../dir/x"));
    try std.testing.expectEqualStrings(try at(a, root, "dir/x"), up.lexical);
}

test "permission paths: unicode NFC/NFD rules and paths (macOS vs Linux)" {
    const mac_opts: nfc.EqlOptions = .{ .fold_unicode = true, .fold_case = true };
    const linux_opts: nfc.EqlOptions = .{ .fold_unicode = false, .fold_case = false };

    const Pair = struct { nfc: []const u8, nfd: []const u8 };
    const names = [_]Pair{
        .{ .nfc = "\u{00e9}.txt", .nfd = "e\u{0301}.txt" },
        .{ .nfc = "\u{00c9}.txt", .nfd = "E\u{0301}.txt" },
        .{ .nfc = "\u{d55c}\u{ae00}.txt", .nfd = "\u{1112}\u{1161}\u{11ab}\u{1100}\u{1173}\u{11af}.txt" },
        .{ .nfc = "ti\u{1ebf}ng_vi\u{1ec7}t.txt", .nfd = "tie\u{0302}\u{0301}ng_vie\u{0323}\u{0302}t.txt" },
        .{ .nfc = "\u{242ee}.txt", .nfd = "\u{fa6c}.txt" },
    };

    // same and below across NFC/NFD directory segments: match on macOS, distinct on Linux.
    try std.testing.expect(sameWithOpts("/tmp/caf\u{00e9}", "/tmp/cafe\u{0301}", mac_opts));
    try std.testing.expect(!sameWithOpts("/tmp/caf\u{00e9}", "/tmp/cafe\u{0301}", linux_opts));
    try std.testing.expectEqualStrings("sub/x.txt", belowWithOpts("/tmp/caf\u{00e9}", "/tmp/cafe\u{0301}/sub/x.txt", mac_opts).?);
    try std.testing.expectEqualStrings("sub/x.txt", belowWithOpts("/tmp/cafe\u{0301}", "/tmp/caf\u{00e9}/sub/x.txt", mac_opts).?);
    try std.testing.expectEqualStrings("", belowWithOpts("/tmp/caf\u{00e9}/", "/tmp/cafe\u{0301}", mac_opts).?);
    try std.testing.expect(belowWithOpts("/tmp/caf\u{00e9}", "/tmp/cafe\u{0301}2/x.txt", mac_opts) == null);
    try std.testing.expect(belowWithOpts("/tmp/caf\u{00e9}", "/tmp/cafe\u{0301}/sub/x.txt", linux_opts) == null);

    // All 4 combinations (NFC/NFD rule x NFC/NFD path) for Read & Edit deny, ask, and allow rules.
    for (names) |pair| {
        const forms = [_][]const u8{ pair.nfc, pair.nfd };
        for (forms) |rule_name| {
            var f: Fixture = .{};
            defer f.arena.deinit();
            const a = f.arena.allocator();
            const allow_read = try std.fmt.allocPrint(a, "Read(//out/{s})", .{rule_name});
            const deny_read = try std.fmt.allocPrint(a, "Read(**/{s})", .{rule_name});
            const ask_read = try std.fmt.allocPrint(a, "Read(/ask/{s})", .{rule_name});
            const allow_edit = try std.fmt.allocPrint(a, "Edit(//out/{s})", .{rule_name});
            const deny_edit = try std.fmt.allocPrint(a, "Edit(/sec/{s})", .{rule_name});
            const ask_edit = try std.fmt.allocPrint(a, "Edit(/q/{s})", .{rule_name});

            // 1) Read deny (rootless **/)
            try f.init(&.{}, &.{deny_read}, &.{});
            for (forms) |path_name| {
                const p = try std.fmt.allocPrint(a, "/P/sub/{s}", .{path_name});
                const mac_d = try checkReadWithOpts(a, &f.s, main_ws, &.{}, plain(p), mac_opts);
                try std.testing.expectEqualStrings("deny", @tagName(mac_d));
                const lin_d = try checkReadWithOpts(a, &f.s, main_ws, &.{}, plain(p), linux_opts);
                const same_form = std.mem.eql(u8, rule_name, path_name);
                try std.testing.expectEqualStrings(if (same_form) "deny" else "allow", @tagName(lin_d));
            }

            // 2) Read ask
            try f.init(&.{}, &.{}, &.{ask_read});
            for (forms) |path_name| {
                const p = try std.fmt.allocPrint(a, "/P/ask/{s}", .{path_name});
                const mac_d = try checkReadWithOpts(a, &f.s, main_ws, &.{}, plain(p), mac_opts);
                try std.testing.expect(mac_d == .ask and mac_d.ask.reason.kind == .rule);
            }

            // 3) Read allow (outside workspace): matches all 4 combos on macOS, NEVER cross-form on Linux.
            try f.init(&.{allow_read}, &.{}, &.{});
            for (forms) |path_name| {
                const p = try std.fmt.allocPrint(a, "/out/{s}", .{path_name});
                const mac_d = try checkReadWithOpts(a, &f.s, main_ws, &.{}, plain(p), mac_opts);
                try std.testing.expectEqualStrings("allow", @tagName(mac_d));
                const lin_d = try checkReadWithOpts(a, &f.s, main_ws, &.{}, plain(p), linux_opts);
                const same_form = std.mem.eql(u8, rule_name, path_name);
                try std.testing.expectEqualStrings(if (same_form) "allow" else "ask", @tagName(lin_d));
            }

            // 4) Edit deny, ask, allow
            try f.init(&.{allow_edit}, &.{deny_edit}, &.{ask_edit});
            for (forms) |path_name| {
                const p_deny = try std.fmt.allocPrint(a, "/P/sec/{s}", .{path_name});
                const p_ask = try std.fmt.allocPrint(a, "/P/q/{s}", .{path_name});
                const p_allow = try std.fmt.allocPrint(a, "/out/{s}", .{path_name});
                try std.testing.expectEqualStrings("deny", @tagName(try checkWriteWithOpts(a, &f.s, main_ws, plain(p_deny), mac_opts)));
                const mac_ask = try checkWriteWithOpts(a, &f.s, main_ws, plain(p_ask), mac_opts);
                try std.testing.expect(mac_ask == .ask and mac_ask.ask.reason.kind == .rule);
                try std.testing.expectEqualStrings("allow", @tagName(try checkWriteWithOpts(a, &f.s, main_ws, plain(p_allow), mac_opts)));

                // Linux: allow rule must not match the other Unicode form.
                const lin_allow = try checkWriteWithOpts(a, &f.s, main_ws, plain(p_allow), linux_opts);
                const same_form = std.mem.eql(u8, rule_name, path_name);
                try std.testing.expectEqualStrings(if (same_form) "allow" else "ask", @tagName(lin_allow));
            }
        }
    }

    // Accented workspace root in NFC matches NFD path on macOS without false symlink-escape ask.
    {
        var f: Fixture = .{};
        defer f.arena.deinit();
        const a = f.arena.allocator();
        try f.init(&.{}, &.{}, &.{});
        const accent_ws: c.Workspace = .{
            .root = "/tmp/caf\u{00e9}",
            .project_root = "/tmp/caf\u{00e9}",
            .write_roots = &.{"/tmp/caf\u{00e9}"},
            .read_roots = &.{"/tmp/caf\u{00e9}"},
        };
        const facts: Facts = .{ .lexical = "/tmp/caf\u{00e9}/a.txt", .real = "/tmp/cafe\u{0301}/a.txt" };
        try std.testing.expectEqualStrings("allow", @tagName(try checkReadWithOpts(a, &f.s, accent_ws, &.{}, facts, mac_opts)));
    }
}
