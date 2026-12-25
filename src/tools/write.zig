//! The Write tool. Follows QC `tools/write-file.ts`: every check runs before
//! the user is asked, and again just before the file is replaced.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Engine = @import("../permission/Engine.zig");
const paths = @import("../permission/paths.zig");
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const notebook = @import("notebook.zig");
const text_file = @import("text_file.zig");
const Allocator = std.mem.Allocator;

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .format_validation_error = formatValidationError,
    .preflight = preflight,
    .permission_target = permissionTarget,
    .run = run,
};

pub fn tool(arena: Allocator, host: *Host) Allocator.Error!c.Tool {
    return .{ .ptr = host, .spec = try Host.spec(arena, "Write"), .vtable = &vtable };
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = false };
}

fn validate(ptr: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    const host: *Host = @ptrCast(@alignCast(ptr));
    const path = json.str(call.input, "file_path");
    if (util.trimSpace(path).len == 0) return "Missing or empty \"file_path\"";
    if (std.mem.findScalar(u8, path, 0) != null) return "file_path cannot contain null bytes.";
    host.pinPath(call, "file_path");
    return null;
}

fn formatValidationError(_: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    if (detail.issue != null) return model_errors.formatSchemaValidationError(call.arena, "Write", call.input, detail);
    return try model_errors.toolUseError(call.arena, detail.message);
}

fn permissionTarget(_: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "Write", .kind = .{ .write_path = json.str(call.input, "file_path") } };
}

const State = struct {
    host: *Host,
    call: *c.ToolCall,
    path: []const u8,
    before: ?c.FileState.State,
    access: Engine.Access,
    written: ?c.FileState.State = null,
};

fn state(ptr: *anyopaque, call: *c.ToolCall) State {
    const host: *Host = @ptrCast(@alignCast(ptr));
    const path = json.str(call.input, "file_path");
    return .{ .host = host, .call = call, .path = path, .before = call.scope.read_state.get(path), .access = .init(host.engine, call.scope) };
}

fn preflight(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    Host.background(call, cont, state(ptr, call), checkOnly, null);
}

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const s = state(ptr, call);
    if (s.host.touched) |t| t.func(t.ctx, s.path);
    call.scope.noteWrite(s.path);
    Host.background(call, cont, s, work, remember);
}

fn remember(s: *State, _: *c.ToolResult) void {
    const known = &s.call.scope.read_state;
    if (s.written) |w| known.put(s.path, w) catch known.remove(s.path);
}

const Prepared = union(enum) {
    problem: c.ToolResult,
    /// The file as it is, or null for a new one, and where it really is.
    ready: struct { old: ?text_file.Text, real: []const u8 },
};

fn checkOnly(s: *State, a: Allocator) Allocator.Error!?c.ToolResult {
    defer s.access.deinit();
    return switch (try prepare(s, a)) {
        .problem => |r| r,
        .ready => null,
    };
}

fn prepare(s: *State, a: Allocator) Allocator.Error!Prepared {
    const io = s.host.rt.io;
    const facts = try paths.resolve(a, io, s.path);
    const real = facts.real orelse {
        const r = text_file.resolveReason(facts.resolve_err);
        const reason = try std.fmt.allocPrint(a, "{s}: {s}, stat '{s}'", .{ r.code, r.message, s.path });
        const raw = try std.fmt.allocPrint(a, "Error accessing path properties for validation: {s}. Reason: {s}", .{ s.path, reason });
        return .{ .problem = try model_errors.xmlFailure(a, try std.fmt.allocPrint(a, "Error calling tool (Write): {s}", .{reason}), raw, true) };
    };
    const answer = try s.access.read(a, facts);
    if (answer == .denied) return .{ .problem = Host.failure(a, "Read permission denied for this file.", true) };
    const old = text_file.read(a, io, s.path) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound => .{ .ready = .{ .old = null, .real = real } },
        error.IsDirectory => .{ .problem = try model_errors.xmlFailure(
            a,
            try std.fmt.allocPrint(a, "{s} is a directory, not a file. To create a file inside it, include the file name in file_path.", .{s.path}),
            try std.fmt.allocPrint(a, "Path is a directory, not a file: {s}", .{s.path}),
            true,
        ) },
        error.NotDirectory => blk: {
            const reason = try std.fmt.allocPrint(a, "ENOTDIR: not a directory, stat '{s}'", .{s.path});
            const raw = try std.fmt.allocPrint(a, "Error accessing path properties for validation: {s}. Reason: {s}", .{ s.path, reason });
            break :blk .{ .problem = try model_errors.xmlFailure(a, try std.fmt.allocPrint(a, "Error calling tool (Write): {s}", .{reason}), raw, true) };
        },
        error.AccessDenied => .{ .problem = try Host.failed(a, true, "Error checking existing file '{s}': EACCES: permission denied, open '{s}' (EACCES)", .{ s.path, s.path }) },
        error.NotRegular => .{ .problem = try Host.failed(a, true, "Path is not a regular file: {s}", .{s.path}) },
        error.TooLarge, error.Failed => .{ .problem = try Host.failed(a, true, "Error checking existing file '{s}'", .{s.path}) },
    };
    if (old.not_text) |why| return .{ .problem = Host.failure(a, try why.refusal(a), true) };

    const last = s.before;
    // A page that the agent asked for counts as read, as in QC; one that was
    // cut by the default limit does not.
    const unread = last == null or (!last.?.full and last.?.limit == null);
    // Only a changed time makes the content worth comparing. It can also be
    // older: `mv` and `cp -p` bring their own. Transcript-restored notebook
    // baselines hold message time without raw JSON hash, so <= counts as fresh.
    const mtime_changed = if (last) |l| (if (l.from_transcript) old.mtime_ms > l.mtime_ms else old.mtime_ms != l.mtime_ms) else true;
    if (unread or mtime_changed) {
        const same = if (last) |l| l.full and std.mem.eql(u8, &l.hash, &text_file.hash(old.content)) else false;
        const is_ipynb = notebook.isExtension(std.fs.path.extension(s.path));
        if (!same and !(last == null and answer == .automatic and !is_ipynb)) return .{ .problem = if (unread)
            try model_errors.xmlFailure(a, "File has not been read yet. Read it first before writing to it.", null, true)
        else
            try model_errors.xmlFailure(a, model_errors.stale_file_message, "File has been modified since it was last read. Read it again before attempting to write it.", false) };
    }
    return .{ .ready = .{ .old = old, .real = real } };
}

fn work(s: *State, a: Allocator) Allocator.Error!?c.ToolResult {
    defer s.access.deinit();
    const io = s.host.rt.io;
    const ready = switch (try prepare(s, a)) {
        .problem => |r| return r,
        .ready => |r| r,
    };
    const given = json.str(s.call.input, "content");
    const like = ready.old orelse text_file.Text{ .content = "", .bytes = 0, .mtime_ms = 0, .mode = 0 };
    // Compared and hashed the way it will be read back.
    const content = (try text_file.decode(a, given)).content;
    const data = if (ready.old != null) try text_file.encode(a, content, like) else given;

    s.host.write_lock.lockUncancelable(io);
    defer s.host.write_lock.unlock(io);
    // The link may point somewhere else than when the user agreed.
    const now = (try paths.resolve(a, io, s.path)).real orelse "";
    if (!std.mem.eql(u8, now, ready.real)) return try model_errors.xmlFailure(a, model_errors.stale_file_message, "File has been modified since it was last read. Read it again before attempting to write it.", false);
    const mtime = text_file.replace(a, io, ready.real, data, ready.old) catch |e| {
        const message = try text_file.describeWrite(a, s.path, e);
        if (e == error.Changed) return try model_errors.xmlFailure(a, model_errors.stale_file_message, message, false);
        return Host.failure(a, message, true);
    };
    const by_hook = s.call.input_modified_by_hook;
    s.written = .{ .hash = text_file.hash(content), .mtime_ms = mtime, .full = true, .not_in_context = by_hook };

    const mark = if (like.has_bom and content.len > 0) "\u{FEFF}" else "";
    const old_text = try std.mem.concat(a, u8, &.{ if (like.content.len > 0) mark else "", like.content });
    const new_text = if (ready.old != null) try std.mem.concat(a, u8, &.{ mark, content }) else given;
    return .{
        .content = .{ .string = try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}", .{
            if (ready.old == null) "File created successfully at: " else "The file ",
            s.path,
            if (ready.old == null) "" else " has been updated successfully.",
            if (by_hook) " A hook modified the write parameters. Read the affected code before relying on its contents." else "",
            if (by_hook) "" else text_file.current_hint,
        }) },
        .structured = try text_file.changeResult(a, s.path, old_text, new_text, new_text.len, ready.old != null),
    };
}

test "write: existing .ipynb requires prior read even when auto-allowed" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "existing.ipynb", .data = "{\"cells\":[]}" });

    var host: Host = .{ .rt = t.rt, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = root;
    scope.read_state = .init(std.testing.allocator);
    defer scope.read_state.deinit();
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "Write", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };

    // Unread existing .ipynb is refused.
    const existing = try std.fs.path.join(a, &.{ root, "existing.ipynb" });
    call.input = try json.object(a, .{ .file_path = existing, .content = "{\"cells\":[]}" });
    var s = state(&host, &call);
    const err = (try checkOnly(&s, a)).?;
    try std.testing.expect(err.is_error);
    try std.testing.expect(std.mem.find(u8, err.content.string, "File has not been read yet") != null);

    // New .ipynb is allowed without prior read.
    const fresh = try std.fs.path.join(a, &.{ root, "fresh.ipynb" });
    call.input = try json.object(a, .{ .file_path = fresh, .content = "{\"cells\":[]}" });
    s = state(&host, &call);
    try std.testing.expect((try checkOnly(&s, a)) == null);

    // Transcript-restored notebook Read baseline (message timestamp >= disk mtime, placeholder hash) allows Write.
    const st_existing = try tmp.dir.statFile(io, "existing.ipynb", .{});
    try scope.read_state.put(existing, .{
        .hash = text_file.hash(""),
        .mtime_ms = st_existing.mtime.toMilliseconds() + 50,
        .full = true,
        .from_transcript = true,
    });
    call.input = try json.object(a, .{ .file_path = existing, .content = "{\"cells\":[]}" });
    s = state(&host, &call);
    try std.testing.expect((try checkOnly(&s, a)) == null);

    // If disk mtime is strictly newer than the transcript timestamp, Write still refuses as stale.
    try scope.read_state.put(existing, .{
        .hash = text_file.hash(""),
        .mtime_ms = st_existing.mtime.toMilliseconds() - 50,
        .full = true,
        .from_transcript = true,
    });
    s = state(&host, &call);
    const stale = (try checkOnly(&s, a)).?;
    try std.testing.expect(stale.is_error);
    try std.testing.expect(std.mem.find(u8, stale.content.string, model_errors.stale_file_message) != null);

    // 34-Chinese-char and 255-byte ASCII filenames succeed end-to-end through Write without leftover temp files.
    const repeat = @import("../test_util.zig").repeat;
    for ([_][]const u8{ repeat("汉", 34) ++ ".txt", repeat("a", 251) ++ ".txt" }) |name| {
        const target = try std.fs.path.join(a, &.{ root, name });
        call.input = try json.object(a, .{ .file_path = target, .content = "ok\n" });
        s = state(&host, &call);
        const res = (try work(&s, a)).?;
        try std.testing.expect(!res.is_error);
        try std.testing.expectEqualStrings("ok\n", (try text_file.read(a, io, target)).content);
    }
    // 256-byte filename reports ENAMETOOLONG (not ELOOP).
    const overlong = try std.fs.path.join(a, &.{ root, repeat("a", 252) ++ ".txt" });
    call.input = try json.object(a, .{ .file_path = overlong, .content = "x" });
    s = state(&host, &call);
    const too_long = (try checkOnly(&s, a)).?;
    try std.testing.expect(too_long.is_error);
    try std.testing.expect(std.mem.find(u8, too_long.content.string, "ENAMETOOLONG") != null);

    var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        try std.testing.expect(!std.mem.endsWith(u8, e.name, ".tmp"));
    }
}
