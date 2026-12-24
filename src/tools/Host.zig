//! What the built-in tools share: configuration, and helpers to run blocking
//! work on a worker and to shape results.

const Host = @This();

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Engine = @import("../permission/Engine.zig");
const DataPaths = @import("../config/paths.zig").DataPaths;
const Allocator = std.mem.Allocator;

rt: *c.Runtime,
engine: ?*Engine = null,
data: DataPaths,
home: []const u8,
/// Usually `.qoder`.
config_dir_name: []const u8,
/// Held while a file is compared and replaced, so that two agents cannot
/// overwrite each other's change.
write_lock: std.Io.Mutex = .init,
/// Tells skills which files the agent touched.
touched: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, path: []const u8) void } = null,
/// Tells on-demand instructions which file a successful Read accessed.
read_ok: ?struct { ctx: *anyopaque, func: *const fn (*anyopaque, path: []const u8) void } = null,

const definitions_text = @embedFile("definitions.json");

/// The name, description and schema that QC sends for `name`.
pub fn spec(arena: Allocator, comptime name: []const u8) Allocator.Error!@FieldType(c.Tool, "spec") {
    const list = json.parseBorrowedOrNull(arena, definitions_text) orelse return error.OutOfMemory; // the file is valid
    for (json.items(list)) |t| if (std.mem.eql(u8, json.str(t, "name"), name)) return .{
        .name = name,
        .description = json.str(t, "description"),
        .input_schema = json.get(t, "input_schema").?,
    };
    unreachable; // checked by a test
}

/// `~` and relative paths become absolute. "" stays "".
pub fn absolute(h: *const Host, a: Allocator, cwd: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (path.len == 0) return path;
    if (path[0] == '~' and (path.len == 1 or path[1] == '/')) return std.fs.path.resolve(a, &.{ h.home, std.mem.trimStart(u8, path[1..], "/") });
    return std.fs.path.resolve(a, &.{ cwd, path });
}

/// Writes the absolute form of `key` back into the input, so that permission
/// checks and the tool see the same file.
pub fn pinPath(h: *const Host, call: *c.ToolCall, key: []const u8) void {
    const path = json.str(call.input, key);
    const full = h.absolute(call.arena, call.scope.cwd, path) catch return;
    json.put(call.arena, &call.input, key, .{ .string = full }) catch {};
}

/// Relative to the workspace, with `..` for files outside.
pub fn relative(a: Allocator, scope: *const c.Scope, path: []const u8) Allocator.Error![]const u8 {
    const out = std.fs.path.relative(a, "/", null, scope.workspace.root, path) catch return path;
    return if (out.len == 0) "." else out;
}

/// Runs `work(state)` on a worker, then `after(state, result)` on the main
/// thread, then reports the result. `work` allocates in `call.arena`.
pub fn background(
    call: *c.ToolCall,
    cont: c.ToolCont,
    state: anytype,
    comptime work: fn (*@TypeOf(state), Allocator) Allocator.Error!?c.ToolResult,
    comptime after: ?fn (*@TypeOf(state), *c.ToolResult) void,
) void {
    const Job = struct {
        state: @TypeOf(state),
        call: *c.ToolCall,
        cont: c.ToolCont,
        result: ?c.ToolResult = null,

        fn run(_: Allocator, j: *@This()) c.Runtime.Result {
            j.result = work(&j.state, j.call.arena) catch failure(j.call.arena, "Out of memory", false);
            return .{};
        }
        fn finished(ctx: ?*anyopaque, rt: *c.Runtime, _: c.Runtime.Result) void {
            const j: *@This() = @ptrCast(@alignCast(ctx.?));
            if (after) |f| if (j.result) |*r| if (!r.is_error) f(&j.state, r);
            j.cont.func(j.cont.ctx, rt, if (j.result) |*r| r else null);
        }
    };
    const j = call.arena.create(Job) catch @panic("out of memory"); // a lost result would hang the batch
    j.* = .{ .state = state, .call = call, .cont = cont };
    call.scope.rt.spawn(.{ .ctx = j, .func = Job.finished }, Job.run, j) catch @panic("out of memory");
}

/// A failed call. `hard` marks problems the model cannot solve by trying
/// something else.
pub fn failure(a: Allocator, message: []const u8, hard: bool) c.ToolResult {
    return .{
        .content = .{ .string = std.fmt.allocPrint(a, "Error: {s}", .{message}) catch message },
        .is_error = true,
        .hard_failure = hard,
        .structured = json.object(a, .{ .isHardFailure = hard }) catch null,
    };
}

pub fn failed(a: Allocator, hard: bool, comptime fmt: []const u8, args: anytype) Allocator.Error!c.ToolResult {
    return failure(a, try std.fmt.allocPrint(a, fmt, args), hard);
}

test "tools: every definition is complete" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ "Bash", "Edit", "Glob", "Grep", "NotebookEdit", "Read", "TaskCreate", "TaskGet", "TaskList", "TaskStop", "TaskUpdate", "WebFetch", "Write" }) |name| {
        const s = try spec(a, name);
        try std.testing.expect(s.description.len > 50 and json.get(s.input_schema, "properties") != null);
        // These features do not exist here.
        for ([_][]const u8{ "Monitor", "agent-team" }) |word| try std.testing.expect(std.mem.find(u8, s.description, word) == null);
    }
}
