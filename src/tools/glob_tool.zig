//! The Glob tool: file names by pattern, oldest first. Ignore files do not
//! apply and hidden files count, as in QC `utils/glob.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Engine = @import("../permission/Engine.zig");
const Host = @import("Host.zig");
const walk = @import("search/walk.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_results = 100;
const default_timeout_ms = 20_000;

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .permission_target = permissionTarget,
    .run = run,
};

pub fn tool(arena: Allocator, host: *Host) Allocator.Error!c.Tool {
    return .{ .ptr = host, .spec = try Host.spec(arena, "Glob"), .vtable = &vtable, .align_model_validation_errors = false };
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = true, .concurrency_safe = true };
}

fn validate(_: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    if (util.trimSpace(json.str(call.input, "pattern")).len == 0) return "The 'pattern' parameter cannot be empty.";
    for ([_][]const u8{ "pattern", "path" }) |key| if (std.mem.findScalar(u8, json.str(call.input, key), 0) != null)
        return std.fmt.allocPrint(call.arena, "{s} cannot contain null bytes.", .{key}) catch "A parameter contains null bytes.";
    return null;
}

/// The directory to search and the pattern below it. The fixed start of an
/// absolute pattern becomes the directory.
fn target(host: *const Host, a: Allocator, call: *const c.ToolCall) Allocator.Error!struct { root: []const u8, pattern: []const u8 } {
    const path = json.str(call.input, "path");
    const pattern = json.str(call.input, "pattern");
    if (pattern[0] != '/') return .{ .root = try host.absoluteNormalized(a, call.scope.cwd, if (path.len > 0) path else "."), .pattern = pattern };
    const meta = std.mem.findAny(u8, pattern, "*?[{\\") orelse pattern.len;
    const slash = std.mem.findScalarLast(u8, pattern[0..meta], '/').?; // it starts with one
    return .{ .root = if (slash == 0) "/" else try host.absoluteNormalized(a, call.scope.cwd, pattern[0..slash]), .pattern = pattern[slash + 1 ..] };
}

fn permissionTarget(ptr: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    const host: *Host = @ptrCast(@alignCast(ptr));
    const t = target(host, call.arena, call) catch return .{ .tool = "Glob", .kind = .none };
    return .{ .tool = "Glob", .kind = .{ .read_path = t.root } };
}

const State = struct { host: *Host, call: *c.ToolCall, access: Engine.Access, started_ms: i64 };

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const host: *Host = @ptrCast(@alignCast(ptr));
    Host.background(call, cont, State{ .host = host, .call = call, .access = .init(host.engine, call.scope), .started_ms = util.monoMs(host.rt.io) }, work, null);
}

const File = struct { rel: []const u8, mtime_ns: i96 };

const Collect = struct {
    io: Io,
    root: []const u8,
    access: ?Engine.Access,
    mutex: Io.Mutex = .init,
    out: std.ArrayList(File) = .empty,

    fn file(ctx: *anyopaque, a: Allocator, dir: Io.Dir, name: []const u8, rel: []const u8) Allocator.Error!void {
        const x: *Collect = @ptrCast(@alignCast(ctx));
        if (x.access) |access| if (try access.hides(a, try std.fs.path.join(a, &.{ x.root, rel }))) return;
        const st = dir.statFile(x.io, name, .{ .follow_symlinks = false }) catch return;
        x.mutex.lockUncancelable(x.io);
        defer x.mutex.unlock(x.io);
        try x.out.append(a, .{ .rel = rel, .mtime_ns = st.mtime.toNanoseconds() });
    }
};

/// `QODER_CLI_GLOB_NO_IGNORE` and `QODER_CLI_GLOB_HIDDEN` default to true.
fn enabled(env: *const std.process.Environ.Map, name: []const u8) bool {
    const v = util.trimSpace(util.getenv(env, name));
    if (v.len == 0) return true;
    for ([_][]const u8{ "1", "true", "yes", "on" }) |s| if (std.ascii.eqlIgnoreCase(s, v)) return true;
    return false;
}

/// `QODER_CLI_GLOB_TIMEOUT_SECONDS`
fn timeoutMs(env: *const std.process.Environ.Map) i64 {
    const n = std.fmt.parseInt(u16, util.trimSpace(util.getenv(env, "QODER_CLI_GLOB_TIMEOUT_SECONDS")), 10) catch 0;
    return if (n > 0) @as(i64, n) * 1000 else default_timeout_ms;
}

fn work(s: *State, a: Allocator) Allocator.Error!?c.ToolResult {
    defer s.access.deinit();
    const io = s.host.rt.io;
    const env = s.host.rt.env;
    const t = try target(s.host, a, s.call);
    const st = Io.Dir.cwd().statFile(io, t.root, .{}) catch
        return try Host.failed(a, false, "Error during glob search operation: Search path does not exist: {s}", .{t.root});
    if (st.kind != .directory) return try Host.failed(a, false, "Error during glob search operation: Search path is not a directory: {s}", .{t.root});

    var problem: []const u8 = "";
    const rule = walk.parseGlob(a, t.pattern, &problem) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGlob => return try Host.failed(a, false, "Search failed — ripgrep rejected the pattern, glob, or file type without searching:\nrg: {s}", .{problem}),
    };
    var found: Collect = .{ .io = io, .root = t.root, .access = if (s.access.filters()) s.access else null };
    const outcome = try walk.walk(a, io, t.root, .{
        .ignore_files = !enabled(env, "QODER_CLI_GLOB_NO_IGNORE"),
        .hidden = enabled(env, "QODER_CLI_GLOB_HIDDEN"),
        .globs = if (rule) |r| &.{r} else &.{},
        .config_dir_name = s.host.config_dir_name,
        .home = s.host.home,
        .xdg_config = util.getenv(env, "XDG_CONFIG_HOME"),
        .cancel = s.call.cancel,
        .deadline_ms = util.monoMs(io) + timeoutMs(env),
    }, .{ .ctx = &found, .file = Collect.file });
    const files = found.out.items;
    if (outcome == .timed_out and files.len == 0) return Host.failure(a, "Search timed out. The search did not finish within 20 seconds. Use a narrower path or pattern.", false);
    std.mem.sort(File, files, {}, struct {
        fn lt(_: void, l: File, r: File) bool {
            if (l.mtime_ns != r.mtime_ns) return l.mtime_ns < r.mtime_ns;
            return std.mem.lessThan(u8, l.rel, r.rel);
        }
    }.lt);

    var names: std.ArrayList([]const u8) = .empty;
    for (files[0..@min(files.len, max_results)]) |f| try names.append(a, try Host.relative(a, s.call.scope, try std.fs.path.join(a, &.{ t.root, f.rel })));
    const complete = outcome == .complete;
    var out: std.ArrayList(u8) = .empty;
    if (files.len == 0) try out.appendSlice(a, "No files found") else try out.appendSlice(a, try std.mem.join(a, "\n", names.items));
    if (!complete) {
        try out.print(a, "\n(Showing the first {d} files; the search returned incomplete results. Narrow the pattern or path to see the rest.)", .{names.items.len});
    } else if (names.items.len < files.len) {
        try out.print(a, "\n(Showing {d} of {d} matching files; {d} more are not listed. Narrow the pattern or path to see the rest.)", .{ names.items.len, files.len, files.len - names.items.len });
    }
    return .{ .content = .{ .string = out.items }, .structured = try json.object(a, .{
        .durationMs = util.monoMs(io) - s.started_ms,
        .numFiles = names.items.len,
        .filenames = names.items,
        .truncated = !complete or names.items.len < files.len,
        .totalMatches = files.len,
        .countIsComplete = complete,
    }) };
}

test "glob and grep: hide Unicode NFC/NFD Read-denied files while listing allowed ones" {
    if (!@import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;

    var tmp = try @import("../test_util.zig").SystemTmp.init();
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.path());
    try tmp.dir.writeFile(io, .{ .sub_path = "e\u{0301}.txt", .data = "MARKER latin\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "\u{1112}\u{1161}\u{11ab}\u{1100}\u{1173}\u{11af}.txt", .data = "MARKER ko\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ti\u{1ebf}ng_vi\u{1ec7}t.txt", .data = "MARKER vi\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "visible.txt", .data = "MARKER visible\n" });

    const engine = try Engine.init(t.rt, .{
        .settings = .{ .merged = json.emptyObject(), .layers = .initFill(json.emptyObject()), .warnings = &.{} },
        .home = root,
        .data = .{ .root = root, .project = root },
        .config_dir_name = ".qoder",
        .disallowed = &.{
            "Read(**/*\u{00e9}.txt)", // NFC rule vs NFD disk file
            "Read(**/*\u{d55c}\u{ae00}.txt)", // NFC rule vs NFD disk file
            "Read(**/*tie\u{0302}\u{0301}ng_vie\u{0323}\u{0302}t.txt)", // NFD rule vs NFC disk file
        },
    });
    defer engine.deinit();

    var view: c.ToolView = .{};
    const scope = try @import("../runtime/Scope.zig").create(t.rt, .{ .session_id = "s", .cwd = root, .tools = &view });
    defer scope.release();
    var host: Host = .{ .rt = t.rt, .engine = engine, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };
    var call: c.ToolCall = .{
        .scope = scope,
        .id = "1",
        .name = "Glob",
        .input = try json.object(a, .{ .pattern = "*.txt" }),
        .message_uuid = undefined,
        .arena = a,
        .cancel = &scope.cancel,
    };

    var st: State = .{ .host = &host, .call = &call, .access = .init(engine, scope), .started_ms = 0 };
    const glob_res = (try work(&st, a)).?;
    try std.testing.expect(!glob_res.is_error);
    try std.testing.expectEqualStrings("visible.txt", glob_res.content.string);

    const grep_mod = @import("grep.zig");
    var problem: []const u8 = "";
    const access = Engine.Access.init(engine, scope);
    defer access.deinit();
    const found = try grep_mod.search(a, std.testing.allocator, io, .{
        .pattern = "MARKER",
        .root = root,
        .mode = .files_with_matches,
    }, .{
        .config_dir_name = ".qoder",
        .home = root,
        .cancel = &scope.cancel,
        .access = access,
    }, &problem);
    try std.testing.expectEqual(1, found.files.len);
    try std.testing.expectEqualStrings("visible.txt", found.files[0].rel);
}
