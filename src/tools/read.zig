//! The Read tool, for text, image, and PDF files. Follows QC `tools/read-file.ts`.

const std = @import("std");
const image_mod = @import("../base/image.zig");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const c = @import("../runtime/contracts.zig");
const Engine = @import("../permission/Engine.zig");
const paths = @import("../permission/paths.zig");
const tokens = @import("../model/tokens.zig");
const Host = @import("Host.zig");
const model_errors = @import("model_errors.zig");
const notebook = @import("notebook.zig");
const pdf_mod = @import("pdf.zig");
const text_file = @import("text_file.zig");
const Allocator = std.mem.Allocator;

pub const default_lines = 2000;
pub const max_output_bytes = 256 * 1024;
pub const max_output_tokens = 25_000;
pub const default_timeout_ms: u64 = 60_000;
pub const timeout_message = "Read timed out after 60 seconds. Check that the file is accessible before trying again.";
/// Stands for content that is somewhere earlier in the conversation.
pub const unchanged_text = "Wasted call — file unchanged since your last Read. Refer to that earlier tool_result instead.";

const vtable: c.Tool.VTable = .{
    .normalize = normalize,
    .traits = traits,
    .validate = validate,
    .format_validation_error = formatValidationError,
    .permission_target = permissionTarget,
    .run = run,
};

pub fn tool(arena: Allocator, host: *Host) Allocator.Error!c.Tool {
    return .{ .ptr = host, .spec = try Host.specForBundle(arena, "Read", "Read lean", Host.isLeanPrompt(host.rt.env)), .vtable = &vtable, .max_result_chars = std.math.maxInt(u32) };
}

/// A limit that is not positive counts as not given; negative integer offset becomes 1.
fn normalize(_: *anyopaque, call: *c.ToolCall) void {
    if (call.input != .object) return;
    if (json.get(call.input, "offset")) |ov| {
        const neg_int: bool = switch (ov) {
            .integer => |n| n < 0,
            .float => |f| std.math.isFinite(f) and f == @trunc(f) and f < 0 and f >= -9007199254740991.0,
            .string => |s| blk: {
                const t = std.mem.trim(u8, s, " \t\r\n");
                if (t.len < 2 or t[0] != '-') break :blk false;
                for (t[1..]) |ch| if (!std.ascii.isDigit(ch)) break :blk false;
                const n = std.fmt.parseInt(i64, t, 10) catch break :blk false;
                break :blk n < 0;
            },
            else => false,
        };
        if (neg_int) json.put(call.arena, &call.input, "offset", .{ .integer = 1 }) catch {};
    }
    const raw_limit = json.get(call.input, "limit") orelse return;
    const unwrapped = if (raw_limit == .array and raw_limit.array.items.len == 1) raw_limit.array.items[0] else raw_limit;
    switch (unwrapped) {
        .integer => |n| if (n <= 0) {
            _ = call.input.object.orderedRemove("limit");
        } else if (raw_limit == .array) {
            json.put(call.arena, &call.input, "limit", .{ .integer = n }) catch {};
        },
        .float => |f| if (std.math.isFinite(f) and f <= 0) {
            _ = call.input.object.orderedRemove("limit");
        } else if (raw_limit == .array and std.math.isFinite(f) and f == @trunc(f) and f <= 9007199254740991.0) {
            json.put(call.arena, &call.input, "limit", .{ .integer = @intFromFloat(f) }) catch {};
        },
        .string => |s| {
            const t = std.mem.trim(u8, s, " \t\r\n");
            if (std.fmt.parseInt(i64, t, 10)) |n| {
                if (n <= 0) {
                    _ = call.input.object.orderedRemove("limit");
                } else {
                    json.put(call.arena, &call.input, "limit", .{ .integer = n }) catch {};
                }
            } else |_| {}
        },
        else => {},
    }
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = true, .concurrency_safe = true };
}

pub const blocked_devices = [_][]const u8{
    "/dev/zero",   "/dev/random", "/dev/urandom", "/dev/full", "/dev/stdin", "/dev/tty", "/dev/console",
    "/dev/stdout", "/dev/stderr", "/dev/fd/0",    "/dev/fd/1", "/dev/fd/2",
};
pub const binary_extensions = [_][]const u8{
    ".7z",  ".a",   ".bin", ".bmp", ".bz2", ".class", ".dat", ".dll", ".doc", ".docx", ".dylib", ".exe", ".gz",   ".jar", ".lib",  ".o",
    ".obj", ".odp", ".ods", ".odt", ".ppt", ".pptx",  ".pyc", ".pyo", ".rar", ".so",   ".tar",   ".war", ".wasm", ".xls", ".xlsx", ".zip",
};

pub fn listed(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(x, s)) return true;
    return false;
}

pub fn isBlockedDevice(path: []const u8) bool {
    const proc = std.mem.startsWith(u8, path, "/proc/") and (std.mem.endsWith(u8, path, "/fd/0") or std.mem.endsWith(u8, path, "/fd/1") or std.mem.endsWith(u8, path, "/fd/2"));
    return proc or listed(&blocked_devices, path);
}

fn validate(ptr: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    const host: *Host = @ptrCast(@alignCast(ptr));
    const raw = json.str(call.input, "file_path");
    if (util.trimSpace(raw).len == 0) return "The 'file_path' parameter must be non-empty.";
    const path = host.absoluteNormalized(call.arena, call.scope.cwd, raw) catch raw;
    if (std.mem.findScalar(u8, path, 0) != null) return "file_path cannot contain null bytes.";
    if (isBlockedDevice(path))
        return std.fmt.allocPrint(call.arena, "Cannot read '{s}': this device file would block or produce infinite output.", .{path}) catch "Cannot read this device file.";
    const ext = std.fs.path.extension(path);
    if (listed(&binary_extensions, ext)) {
        const lower = std.ascii.allocLowerString(call.arena, ext) catch ext;
        return std.fmt.allocPrint(call.arena, "This tool cannot read binary files. The file appears to be a binary {s} file. Please use appropriate tools for binary file analysis.", .{lower}) catch "This tool cannot read binary files.";
    }
    const pages = util.trimSpace(json.str(call.input, "pages"));
    if (pages.len > 0) {
        if (!pdf_mod.isExtension(ext)) return "The pages parameter is only applicable to PDF files.";
        const parsed = pdf_mod.parsePageRange(pages) orelse
            return std.fmt.allocPrint(call.arena, "Invalid pages parameter: \"{s}\". Use formats like \"5\", \"1-10\", or \"3-\".", .{pages}) catch "Invalid pages parameter.";
        if (parsed.last) |last| if (last - parsed.first >= pdf_mod.max_pages_per_read)
            return std.fmt.allocPrint(call.arena, "Page range exceeds maximum of {d} pages per request.", .{pdf_mod.max_pages_per_read}) catch "Page range exceeds maximum.";
    }
    json.put(call.arena, &call.input, "file_path", .{ .string = path }) catch {};
    return null;
}

fn formatValidationError(ptr: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    const a = call.arena;
    if (detail.issue != null) return model_errors.formatSchemaValidationError(a, "Read", call.input, detail);
    const raw = util.trimSpace(json.str(call.input, "file_path"));
    if (raw.len == 0) return try model_errors.toolUseError(a, detail.message);
    const host: *Host = @ptrCast(@alignCast(ptr));
    const file = try host.absoluteNormalized(a, call.scope.cwd, raw);
    if (std.mem.findScalar(u8, file, 0) != null) return try model_errors.toolUseError(a, detail.message);
    if (isBlockedDevice(file)) {
        return try model_errors.toolUseError(a, try std.fmt.allocPrint(a, "Cannot read '{s}': this path names a device or process file that this tool does not read.", .{raw}));
    }
    const ext = std.fs.path.extension(file);
    if (listed(&binary_extensions, ext)) {
        const lower = try std.ascii.allocLowerString(a, ext);
        return try model_errors.toolUseError(a, try std.fmt.allocPrint(a, "This tool cannot read binary files. The file appears to be a binary {s} file. Use a skill for this file type if one is available, or a shell command or script that can read the format.", .{lower}));
    }
    const pages = util.trimSpace(json.str(call.input, "pages"));
    if (pages.len > 0 and pdf_mod.isExtension(ext)) {
        if (pdf_mod.parsePageRange(pages)) |parsed| {
            if (parsed.last) |last| if (last - parsed.first >= pdf_mod.max_pages_per_read) {
                return try model_errors.toolUseError(a, try std.fmt.allocPrint(a, "Page range \"{s}\" exceeds maximum of {d} pages per request. Please use a smaller range.", .{ pages, pdf_mod.max_pages_per_read }));
            };
        } else {
            return try model_errors.toolUseError(a, try std.fmt.allocPrint(a, "Invalid pages parameter: \"{s}\". Give one page (\"3\") or one range (\"1-5\"), not a list. To read several pages or ranges, read each one separately. Pages are 1-indexed.", .{pages}));
        }
    }
    return try model_errors.toolUseError(a, detail.message);
}

fn permissionTarget(_: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "Read", .kind = .{ .read_path = json.str(call.input, "file_path") } };
}

const State = struct {
    host: *Host,
    call: *c.ToolCall,
    path: []const u8,
    /// 1-based
    offset: u32,
    limit: ?u32,
    pages: ?[]const u8 = null,
    vision: bool,
    before: ?c.FileState.State,
    seen: ?c.FileState.State = null,
    /// Copied overrides for timeout-safe worker execution without touching `call`.
    cwd: ?[]const u8 = null,
    workspace_root: ?[]const u8 = null,
    has_grep: ?bool = null,
    cancel: ?*const c.Cancel = null,
    access: ?Engine.Access = null,

    fn effectiveCwd(s: *const State) []const u8 {
        return s.cwd orelse s.call.scope.cwd;
    }

    fn effectiveWorkspaceRoot(s: *const State) []const u8 {
        return s.workspace_root orelse s.call.scope.workspace.root;
    }

    fn effectiveHasGrep(s: *const State) bool {
        return s.has_grep orelse s.call.scope.tools.contains("Grep");
    }

    fn effectiveCancel(s: *const State) *const c.Cancel {
        return s.cancel orelse s.call.cancel;
    }
};

const ReadJob = struct {
    host: *Host,
    scope: *c.Scope,
    call: *c.ToolCall,
    cont: c.ToolCont,
    arena: std.heap.ArenaAllocator,
    cancel: c.Cancel,
    state: State,
    timer: ?c.Runtime.TimerId = null,
    settled: bool = false,
    result: ?c.ToolResult = null,

    fn workerRun(work_arena: Allocator, j: *ReadJob) c.Runtime.Result {
        // Worker uses `j.arena` (kept alive until `onWorkerDone` destroys `j`).
        _ = work_arena;
        j.result = work(&j.state, j.arena.allocator()) catch Host.failure(j.arena.allocator(), "Out of memory", false);
        return .{};
    }

    fn onTimeout(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const j: *ReadJob = @ptrCast(@alignCast(ctx.?));
        if (j.settled) return;
        j.settled = true;
        j.timer = null;
        j.cancel.set();
        _ = j.host.abandoned_reads.fetchAdd(1, .acq_rel);
        var res = timeoutResult(j.call.arena);
        j.cont.func(j.cont.ctx, rt, &res);
    }

    fn onWorkerDone(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
        const j: *ReadJob = @ptrCast(@alignCast(ctx.?));
        if (j.settled) {
            _ = j.host.abandoned_reads.fetchSub(1, .acq_rel);
            j.destroy(rt);
            return;
        }
        j.settled = true;
        if (j.timer) |tid| {
            rt.cancelTimer(tid);
            j.timer = null;
        }
        const call = j.call;
        const cont = j.cont;
        const cloned: ?c.ToolResult = if (j.result) |r|
            cloneResult(call.arena, r) catch Host.failure(call.arena, "Out of memory", false)
        else
            null;
        if (cloned) |r| if (!r.is_error) remember(&j.state);
        j.destroy(rt);
        var out = cloned;
        cont.func(cont.ctx, rt, if (out) |*r| r else null);
    }

    fn destroy(j: *ReadJob, rt: *c.Runtime) void {
        if (j.state.access) |acc| acc.deinit();
        j.scope.release();
        j.arena.deinit();
        rt.gpa.destroy(j);
    }
};

fn timeoutResult(a: Allocator) c.ToolResult {
    return .{
        .content = .{ .string = timeout_message },
        .is_error = true,
        .hard_failure = true,
        .error_message = timeout_message,
        .structured = json.object(a, .{ .errorType = "read_content_failure", .isHardFailure = true }) catch null,
    };
}

fn cloneResult(a: Allocator, r: c.ToolResult) Allocator.Error!c.ToolResult {
    return .{
        .content = try json.clone(a, r.content),
        .is_error = r.is_error,
        .hard_failure = r.hard_failure,
        .error_message = if (r.error_message) |m| try a.dupe(u8, m) else null,
        .structured = if (r.structured) |v| try json.clone(a, v) else null,
    };
}

fn run(ptr: *anyopaque, call: *c.ToolCall, cont: c.ToolCont) void {
    const host: *Host = @ptrCast(@alignCast(ptr));
    const path = json.str(call.input, "file_path");
    const pages_raw = util.trimSpace(json.str(call.input, "pages"));
    if (host.touched) |t| t.func(t.ctx, path);

    const rt = call.scope.rt;
    const j = rt.gpa.create(ReadJob) catch @panic("out of memory");
    j.* = .{
        .host = host,
        .scope = call.scope,
        .call = call,
        .cont = cont,
        .arena = .init(rt.gpa),
        .cancel = .{ .parent = call.cancel },
        .state = undefined,
    };
    const ja = j.arena.allocator();
    const path_copy = ja.dupe(u8, path) catch @panic("out of memory");
    const pages_copy: ?[]const u8 = if (pages_raw.len > 0) (ja.dupe(u8, pages_raw) catch @panic("out of memory")) else null;
    const cwd_copy = ja.dupe(u8, call.scope.cwd) catch @panic("out of memory");
    const ws_copy = ja.dupe(u8, call.scope.workspace.root) catch @panic("out of memory");
    j.state = .{
        .host = host,
        .call = call,
        .path = path_copy,
        .offset = std.math.lossyCast(u32, @max(json.intOr(call.input, "offset", 1), 1)),
        .limit = if (json.get(call.input, "limit") != null) std.math.lossyCast(u32, json.int(call.input, "limit")) else null,
        .pages = pages_copy,
        .vision = if (call.scope.selection) |sel| sel.model.vision else false,
        .before = call.scope.read_state.get(path),
        .cwd = cwd_copy,
        .workspace_root = ws_copy,
        .has_grep = call.scope.tools.contains("Grep"),
        .cancel = &j.cancel,
        .access = .init(host.engine, call.scope),
    };
    call.scope.retain();
    if (host.read_timeout_ms > 0) {
        j.timer = rt.after(host.read_timeout_ms, .{ .ctx = j, .func = ReadJob.onTimeout }) catch null;
    }
    rt.spawn(.{ .ctx = j, .func = ReadJob.onWorkerDone }, ReadJob.workerRun, j) catch @panic("out of memory");
}

fn remember(s: *State) void {
    if (!s.call.scope.is_hook_agent) if (s.host.read_ok) |cb| cb.func(cb.ctx, s.call.scope, s.path);
    const state = s.seen orelse return;
    s.call.scope.read_state.put(s.path, state) catch {}; // an unknown file only costs another Read
}

fn readFail(a: Allocator, hard: bool, comptime fmt: []const u8, args: anytype) Allocator.Error!c.ToolResult {
    const msg = try std.fmt.allocPrint(a, fmt, args);
    return model_errors.rawFailure(a, msg, msg, hard);
}

fn notFoundResult(a: Allocator, io: std.Io, cwd: []const u8, path: []const u8) Allocator.Error!c.ToolResult {
    const msg = try text_file.missing(a, io, cwd, path);
    return .{
        .content = .{ .string = msg },
        .is_error = true,
        .error_message = msg,
        .structured = try json.object(a, .{ .errorType = "file_not_found", .isHardFailure = false }),
    };
}

fn notDirResult(a: Allocator, path: []const u8) Allocator.Error!c.ToolResult {
    const msg = try std.fmt.allocPrint(a, "ENOTDIR: not a directory, open '{s}'", .{path});
    return model_errors.rawFailure(a, msg, msg, true);
}

/// For macOS screenshot paths ending in ` AM.png` / ` PM.png`, swaps the space
/// before AM/PM between ASCII space and U+202F (narrow no-break space).
/// Follows QC `getAlternateScreenshotPath` in `utils/fileSuggestions.ts`.
pub fn alternateScreenshotPath(a: Allocator, file_path: []const u8) Allocator.Error!?[]const u8 {
    const thin_space = "\u{202F}";
    const base = util.basename(file_path);
    const suffix_len: usize = 6; // "AM.png" or "PM.png"
    if (base.len <= suffix_len) return null;
    const suffix = base[base.len - suffix_len ..];
    if (!std.mem.eql(u8, suffix, "AM.png") and !std.mem.eql(u8, suffix, "PM.png")) return null;
    const before = base[0 .. base.len - suffix_len];
    const dir_prefix = file_path[0 .. file_path.len - base.len];
    if (before.len >= 2 and before[before.len - 1] == ' ') {
        return try std.mem.concat(a, u8, &.{ dir_prefix, before[0 .. before.len - 1], thin_space, suffix });
    }
    if (before.len > thin_space.len and std.mem.endsWith(u8, before, thin_space)) {
        return try std.mem.concat(a, u8, &.{ dir_prefix, before[0 .. before.len - thin_space.len], " ", suffix });
    }
    return null;
}

fn altPathAllowed(s: *const State, a: Allocator, io: std.Io, alt_path: []const u8) Allocator.Error!bool {
    if (s.effectiveCancel().requested()) return false;
    const facts = try paths.resolve(a, io, alt_path);
    const real = facts.real orelse return false;
    const acc = s.access orelse Engine.Access.init(s.host.engine, s.call.scope);
    defer if (s.access == null) acc.deinit();
    const answer = try acc.read(a, facts);
    if (answer == .automatic) return true;
    if (answer == .denied) return false;
    // Only allow `.asks` when the original path was also `.asks` (an
    // out-of-workspace read already approved by the user) and `alt_path` is a
    // direct sibling in the same real directory. Never bypass an explicit
    // `permissions.ask` rule targeting `alt_path` inside allowed roots.
    const orig_facts = try paths.resolve(a, io, s.path);
    if (try acc.read(a, orig_facts) != .asks) return false;
    const orig_dir = (try paths.resolve(a, io, util.dirname(s.path))).real orelse return false;
    return std.mem.eql(u8, util.dirname(real), orig_dir);
}

const ImageAttempt = union(enum) { not_found, done: c.ToolResult };

fn readImageAt(s: *State, a: Allocator, ext: []const u8, target: []const u8) Allocator.Error!ImageAttempt {
    const io = s.host.rt.io;
    if (!s.vision) {
        const st = std.Io.Dir.cwd().statFile(io, target, .{}) catch |e| return switch (e) {
            error.FileNotFound => .not_found,
            error.NotDir => .{ .done = try notDirResult(a, target) },
            error.IsDir => .{ .done = try readFail(a, true, "EISDIR: illegal operation on a directory, read '{s}'", .{target}) },
            error.AccessDenied, error.PermissionDenied => .{ .done = try readFail(a, true, "EACCES: permission denied, open '{s}'", .{target}) },
            else => .{ .done = try readFail(a, true, "Cannot read '{s}'.", .{target}) },
        };
        if (st.kind == .directory) return .{ .done = try readFail(a, true, "EISDIR: illegal operation on a directory, read '{s}'", .{target}) };
        if (st.kind != .file) return .{ .done = try readFail(a, false, "Cannot read '{s}': it is not a regular file.", .{target}) };
        const bare = try std.ascii.allocLowerString(a, ext[1..]);
        return .{ .done = .{
            .content = .{ .string = try std.fmt.allocPrint(a, "This file is an image ({s}). The current model does not support reading image files. You can describe what you need from this image, and the user can switch to a vision-capable model, or you can suggest an alternative approach.", .{bare}) },
            .is_error = false,
        } };
    }
    const img = switch (try image_mod.readFileWithOptions(a, io, target, .{ .scratch = s.host.rt.gpa })) {
        .ok => |v| v,
        .not_found => return .not_found,
        .not_directory => return .{ .done = try notDirResult(a, target) },
        .is_directory => return .{ .done = try readFail(a, true, "EISDIR: illegal operation on a directory, read '{s}'", .{target}) },
        .access_denied => return .{ .done = try readFail(a, true, "EACCES: permission denied, open '{s}'", .{target}) },
        .not_regular => return .{ .done = try readFail(a, false, "Cannot read '{s}': it is not a regular file.", .{target}) },
        .too_large => |info| return .{ .done = try readFail(a, false, "Image file '{s}' is too large: {s}", .{ target, try image_mod.tooLargeDetail(a, info) }) },
        .corrupt => |why| return .{ .done = try readFail(a, false, "Unable to read image: {s}. Use a valid image file before retrying.", .{why}) },
        .not_an_image => return .{ .done = try readFail(a, false, "File '{s}' is not a valid PNG, JPEG, GIF, or WebP image.", .{target}) },
        .failed => return .{ .done = try readFail(a, true, "Cannot read '{s}'.", .{target}) },
    };
    var blocks = json.emptyArray(a);
    try json.push(&blocks, try image_mod.toJsonBlock(a, img));
    var file = try json.object(a, .{
        .base64 = img.base64,
        .type = img.media_type,
        .originalSize = img.original_bytes,
    });
    if (img.dimensions) |d| try json.put(a, &file, "dimensions", try image_mod.dimensionsJson(a, d));
    return .{ .done = .{
        .content = blocks,
        .structured = try json.object(a, .{ .type = "image", .file = file }),
    } };
}

fn readImage(s: *State, a: Allocator, ext: []const u8) Allocator.Error!c.ToolResult {
    const io = s.host.rt.io;
    switch (try readImageAt(s, a, ext, s.path)) {
        .done => |res| return res,
        .not_found => {},
    }
    if (try alternateScreenshotPath(a, s.path)) |alt_path| {
        if (try altPathAllowed(s, a, io, alt_path)) {
            switch (try readImageAt(s, a, ext, alt_path)) {
                .done => |res| return res,
                .not_found => {},
            }
        }
    }
    return try notFoundResult(a, io, s.effectiveCwd(), s.path);
}

fn readPdf(s: *State, a: Allocator) Allocator.Error!c.ToolResult {
    const io = s.host.rt.io;
    const range = if (s.pages) |p| pdf_mod.parsePageRange(p) else null;
    const outcome = try pdf_mod.read(a, io, s.host.rt.env, s.path, .{
        .mode = if (s.vision) .images else .text,
        .range = range,
        .cancel = s.effectiveCancel(),
        .scratch = s.host.rt.gpa,
    });
    return switch (outcome) {
        .canceled => model_errors.rawFailure(a, "[Request interrupted by user for tool use]", null, false),
        .not_found => try notFoundResult(a, io, s.effectiveCwd(), s.path),
        .not_directory => try notDirResult(a, s.path),
        .access_denied => try readFail(a, true, "EACCES: permission denied, open '{s}'", .{s.path}),
        .stat_failed => try readFail(a, true, "Cannot read '{s}'.", .{s.path}),
        .reference => |r| try readFail(
            a,
            false,
            "This PDF has {d} pages. Use pages to read a range of at most {d} pages.",
            .{ r.page_count, pdf_mod.max_pages_per_read },
        ),
        .err => |e| model_errors.rawFailure(
            a,
            if (e.kind == .corrupted) "PDF file is corrupted or invalid." else e.message,
            e.message,
            e.kind != .unavailable,
        ),
        .images => |r| blk: {
            var blocks = json.emptyArray(a);
            for (r.pages) |img| try json.push(&blocks, try image_mod.toJsonBlock(a, img));
            s.seen = .{
                .hash = text_file.hash(""),
                .mtime_ms = r.mtime_ms,
                .offset = null,
                .limit = null,
                .full = s.pages == null,
            };
            break :blk .{
                .content = blocks,
                .structured = try json.object(a, .{
                    .type = "parts",
                    .file = .{
                        .filePath = try Host.relativeTo(a, s.effectiveWorkspaceRoot(), s.path),
                        .originalSize = r.original_size,
                        .count = r.pages.len,
                        .outputDir = r.output_dir,
                    },
                }),
            };
        },
        .text => |r| blk: {
            const num_lines: u32 = @intCast(std.mem.count(u8, r.content, "\n") + 1);
            s.seen = .{
                .hash = text_file.hash(r.content),
                .mtime_ms = r.mtime_ms,
                .offset = null,
                .limit = null,
                .full = s.pages == null and !r.truncated,
            };
            const pdf_meta = try json.object(a, .{
                .firstPage = r.first_page,
                .lastPage = r.last_page,
                .lastCompletePage = if (r.last_complete_page) |p| json.Value{ .integer = p } else json.Value.null,
                .truncated = r.truncated,
                .partialPage = r.partial_page,
                .nextPage = if (r.next_page) |n| json.Value{ .integer = n } else json.Value.null,
            });
            break :blk .{
                .content = .{ .string = r.content },
                .structured = try json.object(a, .{
                    .type = "text",
                    .file = .{
                        .filePath = try Host.relativeTo(a, s.effectiveWorkspaceRoot(), s.path),
                        .content = r.content,
                        .numLines = num_lines,
                        .startLine = @as(u32, 1),
                        .totalLines = num_lines,
                        .pdf = pdf_meta,
                    },
                }),
            };
        },
    };
}

fn readNotebook(s: *State, a: Allocator) Allocator.Error!c.ToolResult {
    const io = s.host.rt.io;
    const t = text_file.read(a, io, s.path) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound => try notFoundResult(a, io, s.effectiveCwd(), s.path),
        error.NotDirectory => try notDirResult(a, s.path),
        error.IsDirectory => try readFail(a, true, "EISDIR: illegal operation on a directory, read '{s}'", .{s.path}),
        error.AccessDenied => try readFail(a, true, "EACCES: permission denied, open '{s}'", .{s.path}),
        error.NotRegular => try readFail(a, false, "Cannot read '{s}': it is not a regular file.", .{s.path}),
        error.TooLarge => try readFail(a, false, "File '{s}' is too large to read. Use the Bash tool to look at parts of it.", .{s.path}),
        error.Failed => try readFail(a, true, "Cannot read '{s}'.", .{s.path}),
    };

    const cells = notebook.parseForRead(a, t.content) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidJson => model_errors.rawFailure(a, "Invalid JSON in Jupyter notebook.", null, true),
    };
    const cells_val = try notebook.cellsToJsonValue(a, cells);
    const cells_json = try json.stringifyOpts(a, cells_val, .{ .sort_keys = false });

    if (cells_json.len > max_output_bytes) return try readFail(
        a,
        false,
        "Notebook content ({d} bytes) exceeds maximum allowed size ({d} bytes). Use the available shell tool with jq to read specific portions:\n  cat \"{s}\" | jq '.cells[:20]' # First 20 cells\n  cat \"{s}\" | jq '.cells[100:120]' # Cells 100-120\n  cat \"{s}\" | jq '.cells | length' # Count total cells\n  cat \"{s}\" | jq '.cells[] | select(.cell_type==\"code\") | .source' # All code sources",
        .{ cells_json.len, max_output_bytes, s.path, s.path, s.path, s.path },
    );

    const count = tokens.text(cells_json);
    if (count > max_output_tokens) return try readFail(
        a,
        false,
        "File content ({d} tokens) exceeds maximum allowed tokens ({d}). Use offset and limit parameters to read specific portions of the file, or search for specific content instead of reading the whole file.",
        .{ count, max_output_tokens },
    );

    s.seen = .{
        .hash = text_file.hash(t.content),
        .mtime_ms = t.mtime_ms,
        .offset = null,
        .limit = null,
        .full = true,
    };

    return .{
        .content = try notebook.renderContentWithScratch(a, s.host.rt.gpa, cells, s.offset > 1 or s.limit != null),
        .structured = try json.object(a, .{
            .type = "notebook",
            .file = .{
                .filePath = try Host.relativeTo(a, s.effectiveWorkspaceRoot(), s.path),
                .cells = cells_val,
            },
        }),
    };
}

fn work(s: *State, a: Allocator) Allocator.Error!?c.ToolResult {
    const ext = std.fs.path.extension(s.path);
    if (notebook.isExtension(ext)) return try readNotebook(s, a);
    if (image_mod.isExtension(ext)) return try readImage(s, a, ext);
    if (pdf_mod.isExtension(ext)) return try readPdf(s, a);
    const io = s.host.rt.io;
    if (s.before) |b| if (b.offset == s.offset and (b.limit orelse default_lines) == (s.limit orelse default_lines) and !b.not_in_context) {
        if (std.Io.Dir.cwd().statFile(io, s.path, .{})) |st| {
            if (st.mtime.toMilliseconds() == b.mtime_ms) return .{
                .content = .{ .string = unchanged_text },
                .structured = try json.object(a, .{ .type = "file_unchanged", .file = .{ .filePath = s.path } }),
            };
        } else |_| {}
    };
    const t = text_file.read(a, io, s.path) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound => try notFoundResult(a, io, s.effectiveCwd(), s.path),
        error.NotDirectory => try notDirResult(a, s.path),
        error.IsDirectory => try readFail(a, true, "EISDIR: illegal operation on a directory, read '{s}'", .{s.path}),
        error.AccessDenied => try readFail(a, true, "EACCES: permission denied, open '{s}'", .{s.path}),
        error.NotRegular => try readFail(a, false, "Cannot read '{s}': it is not a regular file.", .{s.path}),
        error.TooLarge => try readFail(a, false, "File '{s}' is too large to read. Use the Bash tool to look at parts of it.", .{s.path}),
        error.Failed => try readFail(a, true, "Cannot read '{s}'.", .{s.path}),
    };

    const wanted = s.limit orelse default_lines;
    const page = slice(t.content, s.offset - 1, wanted);
    if (s.limit == null and page.text.len > max_output_bytes) return try readFail(
        a,
        false,
        "File content ({s}) exceeds maximum allowed size (256KB). Use offset and limit parameters to read specific portions of the file, or search for specific content instead of reading the whole file.",
        .{try shortSize(a, t.bytes)},
    );
    const count = tokens.text(page.text);
    if (count > max_output_tokens) return try readFail(
        a,
        false,
        "File content ({d} tokens) exceeds maximum allowed tokens ({d}). Use offset and limit parameters to read specific portions of the file, or search for specific content instead of reading the whole file.",
        .{ count, max_output_tokens },
    );

    const end = s.offset - 1 + page.lines;
    const cut = s.limit == null and end < page.total;
    s.seen = .{
        .hash = text_file.hash(t.content),
        .mtime_ms = t.mtime_ms,
        // Without an offset the same Read runs again instead of being refused.
        .offset = if (cut or t.not_text != null) null else s.offset,
        .limit = s.limit,
        .full = s.offset == 1 and end == page.total,
    };

    var out: std.ArrayList(u8) = .empty;
    if (t.bytes == 0) {
        try out.appendSlice(a, "<system-reminder>Warning: the file exists but the contents are empty.</system-reminder>");
    } else if (page.lines == 0) {
        try out.print(a, "<system-reminder>Warning: the file exists but is shorter than the provided offset ({d}). The file has {d} lines.</system-reminder>", .{ s.offset, page.total });
    } else {
        var lines = std.mem.splitScalar(u8, page.text, '\n');
        var n = s.offset;
        while (lines.next()) |line| : (n += 1) {
            if (n > s.offset) try out.append(a, '\n');
            try out.print(a, "{d}\t{s}", .{ n, line });
        }
        if (cut) try out.print(a, "\n\n<system-reminder>Showing lines {d}-{d} of {d} using the default {d}-line limit. Call Read with offset={d} limit={d} for the next page{s}. Do NOT answer from this page alone if the answer may be further in the file.</system-reminder>", .{
            s.offset, end, page.total, default_lines, end + 1, page.lines, if (s.effectiveHasGrep()) ", or Grep to find a specific section" else "",
        });
    }
    if (t.not_text) |why| try out.print(a, "\n\n{s}", .{try why.readNote(a)});
    return .{
        .content = .{ .string = out.items },
        .structured = try json.object(a, .{ .type = "text", .file = .{
            .filePath = try Host.relativeTo(a, s.effectiveWorkspaceRoot(), s.path),
            .content = page.text,
            .numLines = page.lines,
            .startLine = s.offset,
            .totalLines = page.total,
        } }),
    };
}

pub const Page = struct { text: []const u8, lines: u32, total: u32 };

/// Up to `count` lines after the first `skip`. A final newline starts an empty
/// line, as in QC.
pub fn slice(content: []const u8, skip: u32, count: u32) Page {
    var start: ?usize = null;
    var end: usize = content.len;
    var line: u32 = 0;
    var at: usize = 0;
    while (true) : (line += 1) {
        if (line == skip) start = at;
        const next = std.mem.findScalarPos(u8, content, at, '\n');
        if (start != null and line - skip == count - 1) end = next orelse content.len;
        at = (next orelse break) + 1;
    }
    const total = line + 1;
    const from = start orelse return .{ .text = "", .lines = 0, .total = total };
    return .{ .text = content[from..end], .lines = @min(count, total - skip), .total = total };
}

/// 300KB, 1.5MB
fn shortSize(a: Allocator, bytes: u64) Allocator.Error![]const u8 {
    const s = try @import("spill.zig").fileSize(a, @intCast(bytes));
    return std.mem.replaceOwned(u8, a, s, " ", if (bytes < 1024) " " else "");
}

test "read: pages" {
    const cases = [_]struct { []const u8, u32, u32, []const u8, u32, u32 }{
        .{ "a\nb\nc", 0, 2000, "a\nb\nc", 3, 3 },
        .{ "a\nb\n", 0, 2000, "a\nb\n", 3, 3 },
        .{ "a\nb\nc", 1, 1, "b", 1, 3 },
        .{ "a\nb\nc", 2, 9, "c", 1, 3 },
        .{ "a\nb\nc", 3, 9, "", 0, 3 },
        .{ "", 0, 9, "", 1, 1 },
        .{ "a\n", 1, 9, "", 1, 2 },
    };
    for (cases) |x| {
        const p = slice(x[0], x[1], x[2]);
        try std.testing.expectEqualStrings(x[3], p.text);
        try std.testing.expectEqual(x[4], p.lines);
        try std.testing.expectEqual(x[5], p.total);
    }
}

test "read: images with and without vision" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const png = (try image_mod.decodeBase64(a, image_mod.test_png_b64)).?;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = png });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.png", .data = "not a png" });
    try tmp.dir.writeFile(io, .{ .sub_path = "trunc.png", .data = png[0 .. png.len - 12] });
    var host: Host = .{ .rt = t.rt, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = root;
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "Read", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };

    // Non-vision returns an informational note for an existing file, and errors on missing/directory paths.
    var s: State = .{ .host = &host, .call = &call, .path = try std.fs.path.join(a, &.{ root, "a.png" }), .offset = 1, .limit = null, .vision = false, .before = null };
    const no_vis = (try work(&s, a)).?;
    try std.testing.expect(!no_vis.is_error);
    try std.testing.expect(std.mem.startsWith(u8, no_vis.content.string, "This file is an image (png). The current model does not support reading image files."));

    s.path = try std.fs.path.join(a, &.{ root, "missing.png" });
    const missing = (try work(&s, a)).?;
    try std.testing.expect(missing.is_error);
    try std.testing.expectEqualStrings("file_not_found", json.str(missing.structured.?, "errorType"));

    try tmp.dir.createDirPath(io, "dir.png");
    s.path = try std.fs.path.join(a, &.{ root, "dir.png" });
    const dir_res = (try work(&s, a)).?;
    try std.testing.expect(dir_res.is_error);
    try std.testing.expect(std.mem.find(u8, dir_res.content.string, "EISDIR") != null);

    // Vision returns the image block and structured metadata.
    s.path = try std.fs.path.join(a, &.{ root, "a.png" });
    s.vision = true;
    const vis = (try work(&s, a)).?;
    try std.testing.expect(!vis.is_error);
    const blk = vis.content.array.items[0];
    try std.testing.expectEqualStrings("image", json.str(blk, "type"));
    try std.testing.expectEqualStrings("image/png", json.str(json.get(blk, "source").?, "media_type"));
    try std.testing.expectEqualStrings("image", json.str(vis.structured.?, "type"));
    try std.testing.expectEqual(@as(i64, 11), json.int(json.get(json.get(vis.structured.?, "file").?, "dimensions").?, "originalWidth"));

    // Corrupt and truncated bytes are refused even with a .png name.
    s.path = try std.fs.path.join(a, &.{ root, "bad.png" });
    const bad = (try work(&s, a)).?;
    try std.testing.expect(bad.is_error);
    try std.testing.expect(std.mem.find(u8, bad.content.string, "not a valid PNG") != null);

    s.path = try std.fs.path.join(a, &.{ root, "trunc.png" });
    const trunc = (try work(&s, a)).?;
    try std.testing.expect(trunc.is_error and !trunc.hard_failure);
    try std.testing.expect(std.mem.find(u8, trunc.content.string, "missing IEND chunk") != null);
}

test "read: pdf validation, pages, structured metadata, and missing tools" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdfinfo", .data =
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\[ "$1" = "--" ] && shift
        \\case "$1" in
        \\  *many.pdf) printf 'Pages: 12\n' ;;
        \\  *multi.pdf) printf 'Pages: 3\n' ;;
        \\  *) printf 'Pages: 1\n' ;;
        \\esac
        \\
    , .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdftotext", .data =
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\p=1
        \\while [ $# -gt 0 ]; do
        \\  case "$1" in
        \\    -f) p="$2"; shift 2 ;;
        \\    -l|-enc) shift 2 ;;
        \\    --) shift; break ;;
        \\    *) break ;;
        \\  esac
        \\done
        \\printf 'HELLO-P%s\n\f' "$p"
        \\
    , .flags = .{ .permissions = .executable_file } });
    try t.env.put("PATH", try std.fmt.allocPrint(a, "{s}/bin:/usr/bin:/bin", .{root}));
    try tmp.dir.writeFile(io, .{ .sub_path = "one.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "multi.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "many.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "empty.pdf", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "hi" });

    var host: Host = .{ .rt = t.rt, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = root;
    scope.workspace = .{ .root = root, .project_root = root, .write_roots = &.{root}, .read_roots = &.{root} };
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "Read", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };

    // Validate rejects pages on non-PDF, invalid syntax, and >20 page ranges, while allowing blank pages.
    call.input = try json.object(a, .{ .file_path = "note.txt", .pages = "1-2" });
    try std.testing.expectEqualStrings("The pages parameter is only applicable to PDF files.", validate(&host, &call).?);
    call.input = try json.object(a, .{ .file_path = "note.txt", .pages = "  " });
    try std.testing.expect(validate(&host, &call) == null);
    call.input = try json.object(a, .{ .file_path = "one.pdf", .pages = "abc" });
    try std.testing.expect(std.mem.find(u8, validate(&host, &call).?, "Invalid pages parameter") != null);
    call.input = try json.object(a, .{ .file_path = "one.pdf", .pages = "1-25" });
    try std.testing.expect(std.mem.find(u8, validate(&host, &call).?, "maximum of 20 pages") != null);
    call.input = try json.object(a, .{ .file_path = "one.pdf", .pages = "1-2" });
    try std.testing.expect(validate(&host, &call) == null);

    // Single-page PDF returns text + structured metadata with null nextPage.
    var s: State = .{ .host = &host, .call = &call, .path = try std.fs.path.join(a, &.{ root, "one.pdf" }), .offset = 1, .limit = null, .vision = false, .before = null };
    const r1 = (try work(&s, a)).?;
    try std.testing.expect(!r1.is_error);
    try std.testing.expect(std.mem.find(u8, r1.content.string, "--- Page 1 ---\nHELLO-P1") != null);
    try std.testing.expect(std.mem.find(u8, r1.content.string, "[PDF requested pages 1-1; last complete page: 1.]") != null);
    const pdf_meta = json.get(json.get(r1.structured.?, "file").?, "pdf").?;
    try std.testing.expectEqual(@as(i64, 1), json.int(pdf_meta, "firstPage"));
    try std.testing.expectEqual(json.Value.null, json.get(pdf_meta, "nextPage").?);
    try std.testing.expect(s.seen.?.full);

    // Multi-page with pages="2-3" marks partial read state and extracts only requested pages.
    s.path = try std.fs.path.join(a, &.{ root, "multi.pdf" });
    s.pages = "2-3";
    s.seen = null;
    const r2 = (try work(&s, a)).?;
    try std.testing.expect(!r2.is_error);
    try std.testing.expect(std.mem.find(u8, r2.content.string, "HELLO-P1") == null);
    try std.testing.expect(std.mem.find(u8, r2.content.string, "HELLO-P2") != null);
    try std.testing.expect(std.mem.find(u8, r2.content.string, "HELLO-P3") != null);
    try std.testing.expect(!s.seen.?.full);

    // >10 pages without pages returns non-hard failure.
    s.path = try std.fs.path.join(a, &.{ root, "many.pdf" });
    s.pages = null;
    const r3 = (try work(&s, a)).?;
    try std.testing.expect(r3.is_error and !r3.hard_failure);
    try std.testing.expect(std.mem.find(u8, r3.content.string, "This PDF has 12 pages.") != null);

    // Empty PDF returns hard failure.
    s.path = try std.fs.path.join(a, &.{ root, "empty.pdf" });
    const r4 = (try work(&s, a)).?;
    try std.testing.expect(r4.is_error and r4.hard_failure);
    try std.testing.expect(std.mem.find(u8, r4.content.string, "PDF file is empty.") != null);

    // Missing Poppler returns non-hard failure naming what to install.
    try t.env.put("PATH", "/nonexistent");
    s.path = try std.fs.path.join(a, &.{ root, "one.pdf" });
    const r5 = (try work(&s, a)).?;
    try std.testing.expect(r5.is_error and !r5.hard_failure);
    try std.testing.expect(std.mem.find(u8, r5.content.string, "poppler-utils") != null);
}

test "read: pdf vision renders page images and fails when pdftoppm is missing" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdfinfo", .data =
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\[ "$1" = "--" ] && shift
        \\case "$1" in
        \\  *many.pdf) printf 'Pages: 12\n' ;;
        \\  *multi.pdf) printf 'Pages: 3\n' ;;
        \\  *) printf 'Pages: 1\n' ;;
        \\esac
        \\
    , .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdftotext", .data =
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\printf 'TEXT-ONLY\n\f'
        \\
    , .flags = .{ .permissions = .executable_file } });
    try t.env.put("PATH", try std.fmt.allocPrint(a, "{s}/bin:/usr/bin:/bin", .{root}));
    try tmp.dir.writeFile(io, .{ .sub_path = "one.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "multi.pdf", .data = "%PDF-1.4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "many.pdf", .data = "%PDF-1.4" });
    const jpg = (try image_mod.decodeBase64(a, image_mod.test_jpeg_b64)).?;
    try tmp.dir.writeFile(io, .{ .sub_path = "page.jpg", .data = jpg });
    const jpg_path = try std.fs.path.join(a, &.{ root, "page.jpg" });

    var host: Host = .{ .rt = t.rt, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = root;
    scope.workspace = .{ .root = root, .project_root = root, .write_roots = &.{root}, .read_roots = &.{root} };
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "Read", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };
    var s: State = .{ .host = &host, .call = &call, .path = try std.fs.path.join(a, &.{ root, "one.pdf" }), .offset = 1, .limit = null, .vision = true, .before = null };

    // Without pdftoppm, vision Read fails cleanly with install guidance (no text fallback).
    const no_ppm = (try work(&s, a)).?;
    try std.testing.expect(no_ppm.is_error and !no_ppm.hard_failure);
    try std.testing.expect(std.mem.find(u8, no_ppm.content.string, "poppler-utils") != null);

    // With pdftoppm, vision Read returns image blocks and `type: "parts"` structured metadata.
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdftoppm", .data = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\first=1; last=1
        \\while [ $# -gt 0 ]; do
        \\  case "$1" in
        \\    -jpeg) shift ;;
        \\    -r) shift 2 ;;
        \\    -f) first="$2"; shift 2 ;;
        \\    -l) last="$2"; shift 2 ;;
        \\    --) shift; break ;;
        \\    *) break ;;
        \\  esac
        \\done
        \\prefix="$2"
        \\p="$first"
        \\while [ "$p" -le "$last" ]; do
        \\  cp "{s}" "${{prefix}}-${{p}}.jpg"
        \\  p=$((p + 1))
        \\done
        \\
    , .{jpg_path}), .flags = .{ .permissions = .executable_file } });

    const r_one = (try work(&s, a)).?;
    try std.testing.expect(!r_one.is_error);
    try std.testing.expectEqual(@as(usize, 1), r_one.content.array.items.len);
    try std.testing.expectEqualStrings("image/jpeg", json.str(json.get(r_one.content.array.items[0], "source").?, "media_type"));
    try std.testing.expectEqualStrings("parts", json.str(r_one.structured.?, "type"));
    const file_meta = json.get(r_one.structured.?, "file").?;
    try std.testing.expectEqualStrings("one.pdf", json.str(file_meta, "filePath"));
    try std.testing.expectEqual(@as(i64, 1), json.int(file_meta, "count"));
    try std.testing.expectEqual(@as(i64, 8), json.int(file_meta, "originalSize"));
    try std.testing.expect(std.mem.find(u8, json.str(file_meta, "outputDir"), "qoder-pdf-") != null);
    try std.testing.expect(s.seen.?.full);

    // Multi-page range marks partial view and returns 2 page images.
    s.path = try std.fs.path.join(a, &.{ root, "multi.pdf" });
    s.pages = "2-3";
    s.seen = null;
    const r_range = (try work(&s, a)).?;
    try std.testing.expect(!r_range.is_error);
    try std.testing.expectEqual(@as(usize, 2), r_range.content.array.items.len);
    try std.testing.expectEqual(@as(i64, 2), json.int(json.get(r_range.structured.?, "file").?, "count"));
    try std.testing.expect(!s.seen.?.full);

    // >10 pages without range still requires pages parameter.
    s.path = try std.fs.path.join(a, &.{ root, "many.pdf" });
    s.pages = null;
    const r_many = (try work(&s, a)).?;
    try std.testing.expect(r_many.is_error and !r_many.hard_failure);
    try std.testing.expect(std.mem.find(u8, r_many.content.string, "This PDF has 12 pages.") != null);
}

test "read: notebooks return formatted cells, outputs, images, and errors" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    const png16 = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAGUlEQVR42mP4z8CAFeEQ/s8wqmFUw/DVAACR6v8BNLV1nQAAAABJRU5ErkJggg==";
    const nb_json = try std.fmt.allocPrint(a,
        \\{{"cells":[{{"id":"c1","cell_type":"code","source":["print(1)"],"execution_count":1,"outputs":[{{"output_type":"stream","text":["1\n"]}},{{"output_type":"display_data","data":{{"image/png":"{s}"}}}}]}},{{"cell_type":"markdown","source":"# Hi"}}],"metadata":{{"language_info":{{"name":"python"}}}},"nbformat":4,"nbformat_minor":5}}
    , .{png16});
    try tmp.dir.writeFile(io, .{ .sub_path = "nb.ipynb", .data = nb_json });
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.ipynb", .data = "{bad" });

    var host: Host = .{ .rt = t.rt, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = root;
    scope.workspace = .{ .root = root, .project_root = root, .write_roots = &.{root}, .read_roots = &.{root} };
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "Read", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };

    // Validate accepts .ipynb now.
    call.input = try json.object(a, .{ .file_path = "nb.ipynb" });
    try std.testing.expect(validate(&host, &call) == null);

    var s: State = .{ .host = &host, .call = &call, .path = try std.fs.path.join(a, &.{ root, "nb.ipynb" }), .offset = 1, .limit = null, .vision = true, .before = null };
    const r1 = (try work(&s, a)).?;
    try std.testing.expect(!r1.is_error);
    try std.testing.expect(r1.content == .array);
    try std.testing.expectEqual(@as(usize, 2), r1.content.array.items.len);
    try std.testing.expectEqualStrings(
        "<cell id=\"c1\">print(1)</cell id=\"c1\">\n1\n\n<cell id=\"cell-1\"><cell_type>markdown</cell_type># Hi</cell id=\"cell-1\">",
        json.str(r1.content.array.items[0], "text"),
    );
    try std.testing.expectEqualStrings("image", json.str(r1.content.array.items[1], "type"));
    try std.testing.expectEqualStrings("notebook", json.str(r1.structured.?, "type"));
    try std.testing.expect(s.seen.?.full);

    // Offset/limit prepends note.
    s.offset = 2;
    const r2 = (try work(&s, a)).?;
    try std.testing.expect(!r2.is_error);
    try std.testing.expect(std.mem.startsWith(u8, json.str(r2.content.array.items[0], "text"), "Note: offset and limit parameters are not supported"));

    // Invalid JSON fails with hard failure.
    s.offset = 1;
    s.path = try std.fs.path.join(a, &.{ root, "broken.ipynb" });
    const r3 = (try work(&s, a)).?;
    try std.testing.expect(r3.is_error and r3.hard_failure);
}

test "read: image size limit, PNG scaling, and JPEG refusal" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    try tmp.dir.writeFile(io, .{ .sub_path = "below.png", .data = try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes - 1) });
    try tmp.dir.writeFile(io, .{ .sub_path = "exact.png", .data = try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes) });
    try tmp.dir.writeFile(io, .{ .sub_path = "over.png", .data = try image_mod.makeSizedTestPng(a, image_mod.max_raw_bytes + 1) });
    try tmp.dir.writeFile(io, .{ .sub_path = "wide.png", .data = try image_mod.makeSolidTestPng(a, 3456, 2234, .{ 200, 200, 200 }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "exact.jpg", .data = try image_mod.makeSizedTestJpeg(a, image_mod.max_raw_bytes) });
    try tmp.dir.writeFile(io, .{ .sub_path = "over.jpg", .data = try image_mod.makeSizedTestJpeg(a, image_mod.max_raw_bytes + 1) });

    var host: Host = .{ .rt = t.rt, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = root;
    scope.workspace = .{ .root = root, .project_root = root, .write_roots = &.{root}, .read_roots = &.{root} };
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "Read", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };
    var s: State = .{ .host = &host, .call = &call, .path = "", .offset = 1, .limit = null, .vision = true, .before = null };

    // PNG within both limits is sent unchanged.
    s.path = try std.fs.path.join(a, &.{ root, "below.png" });
    const r_below = (try work(&s, a)).?;
    try std.testing.expect(!r_below.is_error);
    try std.testing.expectEqual(@as(usize, 1), r_below.content.array.items.len);
    try std.testing.expectEqualStrings("image/png", json.str(json.get(r_below.content.array.items[0], "source").?, "media_type"));

    s.path = try std.fs.path.join(a, &.{ root, "exact.png" });
    const r_exact = (try work(&s, a)).?;
    try std.testing.expect(!r_exact.is_error);
    try std.testing.expectEqual(@as(usize, 5 << 20), json.str(json.get(r_exact.content.array.items[0], "source").?, "data").len);

    // PNG over byte limit shrinks to JPEG and keeps originalSize.
    s.path = try std.fs.path.join(a, &.{ root, "over.png" });
    const r_over = (try work(&s, a)).?;
    try std.testing.expect(!r_over.is_error);
    try std.testing.expectEqualStrings("image/jpeg", json.str(json.get(r_over.content.array.items[0], "source").?, "media_type"));
    const over_file = json.get(r_over.structured.?, "file").?;
    try std.testing.expectEqualStrings("image/jpeg", json.str(over_file, "type"));
    try std.testing.expectEqual(@as(i64, image_mod.max_raw_bytes + 1), json.int(over_file, "originalSize"));

    // PNG over 2000px scales and reports original and display dimensions.
    s.path = try std.fs.path.join(a, &.{ root, "wide.png" });
    const r_wide = (try work(&s, a)).?;
    try std.testing.expect(!r_wide.is_error);
    try std.testing.expectEqual(@as(usize, 1), r_wide.content.array.items.len);
    try std.testing.expectEqualStrings("image/jpeg", json.str(json.get(r_wide.content.array.items[0], "source").?, "media_type"));
    const wide_dims = json.get(json.get(r_wide.structured.?, "file").?, "dimensions").?;
    try std.testing.expectEqual(@as(i64, 3456), json.int(wide_dims, "originalWidth"));
    try std.testing.expectEqual(@as(i64, 2234), json.int(wide_dims, "originalHeight"));
    try std.testing.expectEqual(@as(i64, 2000), json.int(wide_dims, "displayWidth"));
    try std.testing.expectEqual(@as(i64, 1293), json.int(wide_dims, "displayHeight"));

    // JPEG boundary: exact passes, over is refused with size, limit, and resize hint.
    s.path = try std.fs.path.join(a, &.{ root, "exact.jpg" });
    const r_exact_jpg = (try work(&s, a)).?;
    try std.testing.expect(!r_exact_jpg.is_error);
    try std.testing.expectEqual(@as(usize, 5 << 20), json.str(json.get(r_exact_jpg.content.array.items[0], "source").?, "data").len);

    s.path = try std.fs.path.join(a, &.{ root, "over.jpg" });
    const r_over_jpg = (try work(&s, a)).?;
    try std.testing.expect(r_over_jpg.is_error and !r_over_jpg.hard_failure);
    try std.testing.expect(std.mem.find(u8, r_over_jpg.content.string, "3,932,161 bytes") != null);
    try std.testing.expect(std.mem.find(u8, r_over_jpg.content.string, "3,932,160 raw bytes") != null);
    try std.testing.expect(std.mem.find(u8, r_over_jpg.content.string, "sips -Z 2000") != null);
    try std.testing.expect(std.mem.find(u8, r_over_jpg.content.string, "ImageMagick") != null);
}

test "read: macOS screenshot U+202F space fallback and deny protection" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    // Pure path mapping matches QC getAlternateScreenshotPath.
    try std.testing.expectEqualStrings(
        "/tmp/Screenshot 2026-01-01 at 10.00.00\u{202F}AM.png",
        (try alternateScreenshotPath(a, "/tmp/Screenshot 2026-01-01 at 10.00.00 AM.png")).?,
    );
    try std.testing.expectEqualStrings(
        "/tmp/Screenshot 2026-01-01 at 10.00.00 PM.png",
        (try alternateScreenshotPath(a, "/tmp/Screenshot 2026-01-01 at 10.00.00\u{202F}PM.png")).?,
    );
    try std.testing.expect((try alternateScreenshotPath(a, "/tmp/ AM.png")) == null);
    try std.testing.expect((try alternateScreenshotPath(a, "/tmp/a AM.jpg")) == null);
    try std.testing.expect((try alternateScreenshotPath(a, "/tmp/a am.png")) == null);

    const png = (try image_mod.decodeBase64(a, image_mod.test_png_b64)).?;
    try tmp.dir.writeFile(io, .{ .sub_path = "Screenshot 2026-01-01 at 10.00.00\u{202F}AM.png", .data = png });
    try tmp.dir.writeFile(io, .{ .sub_path = "Screenshot 2026-01-01 at 2.00.00 PM.png", .data = png });

    var host: Host = .{ .rt = t.rt, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = root;
    scope.parent = null;
    scope.declared_permission_mode = null;
    scope.session_id = "test";
    scope.workspace = .{ .root = root, .project_root = root, .write_roots = &.{root}, .read_roots = &.{root} };
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "Read", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };

    // Vision model finds U+202F file when asked with normal space, and vice versa.
    var s: State = .{ .host = &host, .call = &call, .path = try std.fs.path.join(a, &.{ root, "Screenshot 2026-01-01 at 10.00.00 AM.png" }), .offset = 1, .limit = null, .vision = true, .before = null };
    const r_thin = (try work(&s, a)).?;
    try std.testing.expect(!r_thin.is_error);
    try std.testing.expectEqualStrings("image/png", json.str(json.get(r_thin.content.array.items[0], "source").?, "media_type"));

    s.path = try std.fs.path.join(a, &.{ root, "Screenshot 2026-01-01 at 2.00.00\u{202F}PM.png" });
    const r_space = (try work(&s, a)).?;
    try std.testing.expect(!r_space.is_error);
    try std.testing.expectEqualStrings("image/png", json.str(json.get(r_space.content.array.items[0], "source").?, "media_type"));

    // Non-vision model also finds the U+202F file and returns the non-vision note rather than ENOENT.
    s.vision = false;
    s.path = try std.fs.path.join(a, &.{ root, "Screenshot 2026-01-01 at 10.00.00 AM.png" });
    const r_novis = (try work(&s, a)).?;
    try std.testing.expect(!r_novis.is_error);
    try std.testing.expect(std.mem.startsWith(u8, r_novis.content.string, "This file is an image (png)."));

    // A Read deny rule on the actual U+202F file blocks the fallback.
    const engine = try Engine.init(t.rt, .{
        .settings = .{ .merged = json.emptyObject(), .layers = .initFill(json.emptyObject()), .warnings = &.{} },
        .home = root,
        .data = .{ .root = root, .project = root },
        .config_dir_name = ".qoder",
        .disallowed = &.{"Read(/Screenshot 2026-01-01 at 10.00.00\u{202F}AM.png)"},
    });
    defer engine.deinit();
    host.engine = engine;
    s.vision = true;
    const r_denied = (try work(&s, a)).?;
    try std.testing.expect(r_denied.is_error);
    try std.testing.expectEqualStrings("file_not_found", json.str(r_denied.structured.?, "errorType"));

    // An explicit Read ask rule on the actual U+202F file inside the workspace also blocks silent fallback.
    const ask_settings = try json.parse(a, "{\"permissions\":{\"ask\":[\"Read(/Screenshot 2026-01-01 at 10.00.00\u{202F}AM.png)\"]}}");
    var ask_layers: std.EnumArray(@import("../config/settings.zig").Layer, json.Value) = .initFill(json.emptyObject());
    ask_layers.set(.project, ask_settings);
    const ask_engine = try Engine.init(t.rt, .{
        .settings = .{ .merged = ask_settings, .layers = ask_layers, .warnings = &.{} },
        .home = root,
        .data = .{ .root = root, .project = root },
        .config_dir_name = ".qoder",
    });
    defer ask_engine.deinit();
    host.engine = ask_engine;
    const r_asked = (try work(&s, a)).?;
    try std.testing.expect(r_asked.is_error);
    try std.testing.expectEqualStrings("file_not_found", json.str(r_asked.structured.?, "errorType"));
}

test "read: overall timeout cancels stuck read and returns timeout error" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdfinfo", .data =
        \\#!/bin/sh
        \\[ "$1" = "-v" ] && exit 0
        \\sleep 2
        \\printf 'Pages: 1\n'
        \\
    , .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/pdftotext", .data = "#!/bin/sh\nexit 0\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "slow.pdf", .data = "%PDF-1.4" });
    try t.env.put("PATH", try std.fmt.allocPrint(a, "{s}/bin:/usr/bin:/bin", .{root}));

    var host: Host = .{
        .rt = t.rt,
        .data = .{ .root = root, .project = root },
        .home = root,
        .config_dir_name = ".qoder",
        .read_timeout_ms = 120,
    };
    const Scope = @import("../runtime/Scope.zig");
    var reg: c.Registry = .init(std.testing.allocator);
    defer reg.deinit();
    const view = try c.ToolView.mainView(a, &reg, .{});
    const scope = try Scope.create(t.rt, .{
        .session_id = "test",
        .model_key = "m",
        .max_turns = 1,
        .cwd = root,
        .permission_mode = .default,
        .tools = view,
    });
    defer scope.release();

    const pdf_path = try std.fs.path.join(a, &.{ root, "slow.pdf" });
    var call: c.ToolCall = .{
        .scope = scope,
        .id = "1",
        .name = "Read",
        .input = try json.object(a, .{ .file_path = pdf_path }),
        .message_uuid = undefined,
        .arena = a,
        .cancel = &t.rt.root_cancel,
    };

    const Sink = struct {
        done: bool = false,
        res: ?c.ToolResult = null,
        fn finish(ctx: *anyopaque, _: *c.Runtime, r: ?*const c.ToolResult) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.res = if (r) |v| v.* else null;
            self.done = true;
        }
    };
    var sink: Sink = .{};
    const started = util.monoMs(io);
    run(&host, &call, .{ .ctx = &sink, .func = Sink.finish });
    t.rt.pumpUntil(&sink.done);
    const elapsed = util.monoMs(io) - started;

    const r = sink.res.?;
    try std.testing.expect(r.is_error and r.hard_failure);
    try std.testing.expectEqualStrings(timeout_message, r.content.string);
    try std.testing.expect(elapsed < 1500);
    // Let the cancelled pdfinfo worker unwind so abandoned_reads returns to 0.
    while (t.rt.busy()) t.rt.pumpOnce();
    try std.testing.expectEqual(@as(usize, 0), host.abandoned_reads.load(.acquire));
}
