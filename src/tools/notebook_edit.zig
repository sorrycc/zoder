//! The NotebookEdit tool: replaces, inserts, or deletes a cell in a Jupyter
//! notebook (.ipynb). Follows QC `tools/notebook-edit.ts`.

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

const unread_message = "File has not been read yet. Read it first before writing to it.";
const missing_source_message = "New source is required unless using edit_mode=delete.";
const missing_cell_message = "Cell ID must be specified when not inserting a new cell.";

const vtable: c.Tool.VTable = .{
    .traits = traits,
    .validate = validate,
    .format_validation_error = formatValidationError,
    .preflight = preflight,
    .permission_target = permissionTarget,
    .run = run,
};

pub fn tool(arena: Allocator, host: *Host) Allocator.Error!c.Tool {
    return .{ .ptr = host, .spec = try Host.spec(arena, "NotebookEdit"), .vtable = &vtable };
}

fn traits(_: *anyopaque, _: *const c.ToolCall) c.Traits {
    return .{ .read_only = false, .concurrency_safe = false };
}

fn validate(ptr: *anyopaque, call: *c.ToolCall) ?[]const u8 {
    const host: *Host = @ptrCast(@alignCast(ptr));
    const raw_path = json.str(call.input, "notebook_path");
    if (std.mem.findScalar(u8, raw_path, 0) != null) return "notebook_path cannot contain null bytes.";
    host.pinPath(call, "notebook_path");
    const full_path = json.str(call.input, "notebook_path");

    // Exact .ipynb extension check, matching QC `path.extname(fullPath) !== '.ipynb'`.
    if (!std.mem.eql(u8, std.fs.path.extension(full_path), ".ipynb")) {
        return "File must be a Jupyter notebook (.ipynb file). For editing other file types, use the Edit tool.";
    }

    const edit_mode = if (json.get(call.input, "edit_mode")) |v| (if (v == .string) v.string else "replace") else "replace";
    if (!std.mem.eql(u8, edit_mode, "replace") and
        !std.mem.eql(u8, edit_mode, "insert") and
        !std.mem.eql(u8, edit_mode, "delete"))
    {
        return "Edit mode must be replace, insert, or delete.";
    }

    if (!std.mem.eql(u8, edit_mode, "delete") and json.get(call.input, "new_source") == null) {
        return missing_source_message;
    }

    if (std.mem.eql(u8, edit_mode, "insert") and json.str(call.input, "cell_type").len == 0) {
        return "Cell type is required when using edit_mode=insert.";
    }

    if (!std.mem.eql(u8, edit_mode, "insert") and json.str(call.input, "cell_id").len == 0) {
        return missing_cell_message;
    }

    return null;
}

fn formatValidationError(ptr: *anyopaque, call: *const c.ToolCall, detail: c.ValidationDetail) Allocator.Error!?[]const u8 {
    const a = call.arena;
    const edit_mode = if (json.get(call.input, "edit_mode")) |v| (if (v == .string) v.string else "replace") else "replace";
    if (detail.issue) |iss| {
        if (iss.keyword == .required and !std.mem.eql(u8, edit_mode, "delete") and json.get(call.input, "new_source") == null) {
            return try model_errors.formatMissingParameters(a, "NotebookEdit", &.{ "notebook_path", "new_source" });
        }
        return model_errors.formatSchemaValidationError(a, "NotebookEdit", call.input, detail);
    }
    if (std.mem.eql(u8, detail.message, missing_source_message)) {
        return try model_errors.formatMissingParameters(a, "NotebookEdit", &.{"new_source"});
    }
    if (std.mem.eql(u8, detail.message, missing_cell_message)) {
        const host: *Host = @ptrCast(@alignCast(ptr));
        const full = try host.absolute(a, call.scope.cwd, json.str(call.input, "notebook_path"));
        if (call.scope.read_state.get(full) == null) {
            return try model_errors.toolUseError(a, unread_message);
        }
    }
    return try model_errors.toolUseError(a, detail.message);
}

fn permissionTarget(_: *anyopaque, call: *const c.ToolCall) c.PermissionTarget {
    return .{ .tool = "NotebookEdit", .kind = .{ .write_path = json.str(call.input, "notebook_path") } };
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
    const path = json.str(call.input, "notebook_path");
    return .{
        .host = host,
        .call = call,
        .path = path,
        .before = call.scope.read_state.get(path),
        .access = .init(host.engine, call.scope),
    };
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
    if (s.host.file_changed) |cb| cb.func(cb.ctx, s.call.scope, s.path, "change");
}

fn checkOnly(s: *State, a: Allocator) Allocator.Error!?c.ToolResult {
    defer s.access.deinit();
    if (try checkBaseline(s, a)) |err| return err;
    return switch (try checkAccess(s, a)) {
        .problem => |err| err,
        .real => null,
    };
}

const AccessCheck = union(enum) { problem: c.ToolResult, real: []const u8 };

fn nbFail(a: Allocator, hard: bool, comptime fmt: []const u8, args: anytype) Allocator.Error!c.ToolResult {
    const msg = try std.fmt.allocPrint(a, fmt, args);
    return model_errors.xmlFailure(a, msg, msg, hard);
}

fn checkAccess(s: *State, a: Allocator) Allocator.Error!AccessCheck {
    const io = s.host.rt.io;
    const facts = try paths.resolve(a, io, s.path);
    const real = facts.real orelse {
        const r = text_file.resolveReason(facts.resolve_err);
        return .{ .problem = try nbFail(a, true, "{s}: {s}, open '{s}'", .{ r.code, r.message, s.path }) };
    };
    if (try s.access.read(a, facts) == .denied) {
        return .{ .problem = try model_errors.xmlFailure(a, "File is covered by a Read deny rule in your permission settings and cannot be edited.", null, false) };
    }
    return .{ .real = real };
}

fn checkBaseline(s: *State, a: Allocator) Allocator.Error!?c.ToolResult {
    const io = s.host.rt.io;
    const baseline = s.before orelse {
        return try model_errors.xmlFailure(a, unread_message, null, false);
    };
    const mtime_ms: i64 = if (std.Io.Dir.cwd().statFile(io, s.path, .{})) |st| st.mtime.toMilliseconds() else |_| 0;
    if (mtime_ms > baseline.mtime_ms) {
        return try model_errors.xmlFailure(a, "File has been modified since read. Read it again before editing.", null, false);
    }
    return null;
}

const EditMode = enum { replace, insert, delete };

fn work(s: *State, a: Allocator) Allocator.Error!?c.ToolResult {
    defer s.access.deinit();
    const io = s.host.rt.io;

    s.host.write_lock.lockUncancelable(io);
    defer s.host.write_lock.unlock(io);

    if (try checkBaseline(s, a)) |err| return err;

    const real = switch (try checkAccess(s, a)) {
        .problem => |err| return err,
        .real => |r| r,
    };

    const old = text_file.read(a, io, real) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound, error.NotDirectory => try nbFail(a, true, "ENOENT: no such file or directory, open '{s}'", .{s.path}),
        error.IsDirectory => try nbFail(a, true, "EISDIR: illegal operation on a directory, read", .{}),
        error.AccessDenied => try nbFail(a, true, "EACCES: permission denied, open '{s}'", .{s.path}),
        error.NotRegular => try nbFail(a, true, "Path is not a regular file: {s}", .{s.path}),
        error.TooLarge => try nbFail(a, true, "File is too large to edit. Maximum editable file size is {d} MB.", .{text_file.max_bytes >> 20}),
        error.Failed => try nbFail(a, true, "Cannot read '{s}'.", .{s.path}),
    };
    if (old.not_text) |why| return try model_errors.xmlFailure(a, try why.refusal(a), null, true);

    var root = json.parsePreserveNumbers(a, old.content) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => try model_errors.xmlFailure(a, "Notebook is not valid JSON.", null, true),
    };
    if (root != .object) return try model_errors.xmlFailure(a, "Notebook is not valid JSON.", null, true);

    // Ensure required notebook top-level keys exist while keeping unknown keys and key order.
    if (root.object.get("cells") == null or root.object.get("cells").? != .array) {
        try root.object.put(a, "cells", json.emptyArray(a));
    }
    if (root.object.get("metadata") == null or root.object.get("metadata").? != .object) {
        try root.object.put(a, "metadata", json.emptyObject());
    }
    if (root.object.get("nbformat") == null) {
        try root.object.put(a, "nbformat", .{ .integer = 4 });
    }
    if (root.object.get("nbformat_minor") == null) {
        try root.object.put(a, "nbformat_minor", .{ .integer = 0 });
    }

    const cells = &root.object.getPtr("cells").?.array;
    const raw_mode = if (json.get(s.call.input, "edit_mode")) |v| (if (v == .string) v.string else "replace") else "replace";
    const mode: EditMode = if (std.mem.eql(u8, raw_mode, "insert"))
        .insert
    else if (std.mem.eql(u8, raw_mode, "delete"))
        .delete
    else
        .replace;
    const has_explicit_insert = mode == .insert;

    const cell_id_raw = json.str(s.call.input, "cell_id");
    const cell_id: ?[]const u8 = if (cell_id_raw.len > 0) cell_id_raw else null;
    const new_source = json.str(s.call.input, "new_source");
    const cell_type_raw = json.str(s.call.input, "cell_type");
    const cell_type: ?[]const u8 = if (cell_type_raw.len > 0) cell_type_raw else null;

    var target_idx: ?usize = 0;
    if (cell_id) |cid| {
        var found: ?usize = null;
        for (cells.items, 0..) |cell, idx| {
            if (cell == .object) {
                if (json.get(cell, "id")) |id_val| {
                    if (id_val == .string and std.mem.eql(u8, id_val.string, cid)) {
                        found = idx;
                        break;
                    }
                }
            }
        }
        if (found == null) found = notebook.parseCellId(cid);
        target_idx = if (has_explicit_insert)
            if (found) |idx| idx +| 1 else 0
        else
            found;
    }

    if (target_idx == null or (!has_explicit_insert and target_idx.? >= cells.items.len)) {
        const msg = if (cell_id) |cid| blk: {
            if (notebook.parseCellId(cid)) |parsed| {
                break :blk try std.fmt.allocPrint(a, "Cell with index {d} does not exist in notebook.", .{parsed});
            }
            break :blk try std.fmt.allocPrint(a, "Cell with ID \"{s}\" not found in notebook.", .{cid});
        } else "Cell with ID \"undefined\" not found in notebook.";
        return try model_errors.xmlFailure(a, msg, msg, true);
    }

    const nbformat = json.intOr(root, "nbformat", 4);
    const nbformat_minor = json.intOr(root, "nbformat_minor", 0);
    var gen_id_buf: [11]u8 = undefined;
    var new_cell_id: ?[]const u8 = null;
    if (nbformat > 4 or (nbformat == 4 and nbformat_minor >= 5)) {
        if (mode == .insert) {
            new_cell_id = try a.dupe(u8, notebook.generateCellId(io, &gen_id_buf));
        } else if (cell_id != null) {
            new_cell_id = cell_id;
        }
    }

    const resolved_idx: usize = target_idx.?;
    const old_cell_source: []const u8 = if (mode != .insert and resolved_idx < cells.items.len)
        try notebook.cellSourceText(a, cells.items[resolved_idx])
    else
        "";

    switch (mode) {
        .delete => {
            _ = cells.orderedRemove(resolved_idx);
        },
        .insert => {
            const insert_at = @min(resolved_idx, cells.items.len);
            const new_cell = if (cell_type != null and std.mem.eql(u8, cell_type.?, "markdown"))
                try json.object(a, .{
                    .cell_type = "markdown",
                    .id = new_cell_id,
                    .source = new_source,
                    .metadata = json.emptyObject(),
                })
            else
                try json.object(a, .{
                    .cell_type = "code",
                    .id = new_cell_id,
                    .source = new_source,
                    .metadata = json.emptyObject(),
                    .execution_count = @as(json.Value, .null),
                    .outputs = json.emptyArray(a),
                });
            try cells.insert(insert_at, new_cell);
        },
        .replace => {
            const cell = &cells.items[resolved_idx];
            if (cell.* != .object) return try model_errors.xmlFailure(a, "Notebook is not valid JSON.", null, true);
            try cell.object.put(a, "source", .{ .string = new_source });
            if (std.mem.eql(u8, json.str(cell.*, "cell_type"), "code")) {
                try cell.object.put(a, "execution_count", .null);
                try cell.object.put(a, "outputs", json.emptyArray(a));
            }
            if (cell_type) |ct| {
                if (!std.mem.eql(u8, ct, json.str(cell.*, "cell_type"))) {
                    try cell.object.put(a, "cell_type", .{ .string = ct });
                }
            }
        },
    }

    const fmt = notebook.detectFormat(old.content);
    const updated_content = try notebook.stringifyNotebook(a, root, fmt);
    const encoded = try text_file.encode(a, updated_content, old);
    const now_real = (try paths.resolve(a, io, s.path)).real orelse "";
    if (!std.mem.eql(u8, now_real, real)) {
        return try model_errors.xmlFailure(a, "File has been modified since read. Read it again before editing.", null, false);
    }
    const mtime = text_file.replace(a, io, real, encoded, old) catch |e| {
        const message = try text_file.describeWrite(a, s.path, e);
        return try model_errors.xmlFailure(a, message, message, e != error.Changed);
    };

    s.written = .{
        .hash = text_file.hash(updated_content),
        .mtime_ms = mtime,
        .offset = null,
        .limit = null,
        .full = true,
        .not_in_context = true,
    };

    const cell_label = new_cell_id orelse cell_id orelse "beginning";
    const llm_content = switch (mode) {
        .delete => try std.fmt.allocPrint(a, "Deleted cell {s}", .{cell_label}),
        .insert => try std.fmt.allocPrint(a, "Inserted cell {s} with {s}", .{ cell_label, new_source }),
        .replace => try std.fmt.allocPrint(a, "Updated cell {s} with {s}", .{ cell_label, new_source }),
    };

    const new_cell_source: []const u8 = if (mode == .delete) "" else new_source;
    const file_name = util.basename(s.path);
    const patch = try notebook.createPatchAndStat(a, file_name, old_cell_source, new_cell_source);
    const structured = try json.object(a, .{
        .fileDiff = patch.file_diff,
        .fileName = file_name,
        .filePath = s.path,
        .originalContent = old_cell_source,
        .newContent = new_cell_source,
        .diffStat = .{
            .model_added_lines = patch.stat.model_added_lines,
            .model_removed_lines = patch.stat.model_removed_lines,
            .model_added_chars = patch.stat.model_added_chars,
            .model_removed_chars = patch.stat.model_removed_chars,
            .user_added_lines = @as(usize, 0),
            .user_removed_lines = @as(usize, 0),
            .user_added_chars = @as(usize, 0),
            .user_removed_chars = @as(usize, 0),
        },
        .isNewFile = mode == .insert,
    });

    return .{
        .content = .{ .string = llm_content },
        .structured = structured,
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "notebook_edit: validation checks match QC" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host: Host = .{ .rt = t.rt, .data = .{ .root = "/tmp", .project = "/tmp" }, .home = "/tmp", .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = "/ws";
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "NotebookEdit", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };

    call.input = try json.object(a, .{ .notebook_path = "/ws/a.py", .cell_id = "c1", .new_source = "x" });
    try testing.expectEqualStrings("File must be a Jupyter notebook (.ipynb file). For editing other file types, use the Edit tool.", validate(&host, &call).?);

    call.input = try json.object(a, .{ .notebook_path = "/ws/a.ipynb", .cell_id = "c1" });
    try testing.expectEqualStrings("New source is required unless using edit_mode=delete.", validate(&host, &call).?);

    call.input = try json.object(a, .{ .notebook_path = "/ws/a.ipynb", .edit_mode = "insert", .new_source = "x" });
    try testing.expectEqualStrings("Cell type is required when using edit_mode=insert.", validate(&host, &call).?);

    call.input = try json.object(a, .{ .notebook_path = "/ws/a.ipynb", .new_source = "x" });
    try testing.expectEqualStrings("Cell ID must be specified when not inserting a new cell.", validate(&host, &call).?);

    call.input = try json.object(a, .{ .notebook_path = "/ws/a.ipynb", .cell_id = "c1", .edit_mode = "delete" });
    try testing.expect(validate(&host, &call) == null);

    call.input = try json.object(a, .{ .notebook_path = "/ws/a.ipynb", .cell_id = "c1", .new_source = "" });
    try testing.expect(validate(&host, &call) == null);

    call.input = try json.object(a, .{ .notebook_path = "/ws/a.ipynb", .edit_mode = "insert", .cell_type = "code", .new_source = "" });
    try testing.expect(validate(&host, &call) == null);
}

test "notebook_edit: replace, insert, delete, preservation, and staleness" {
    const t: c.Runtime.Testing = try .init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.rt.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const nb_path = try std.fs.path.join(a, &.{ root, "nb.ipynb" });

    // 2-space indent, trailing newline, unknown top-level/cell fields, custom key order, float format 1.0.
    const initial =
        \\{
        \\  "custom_top": 1.0,
        \\  "metadata": {
        \\    "z_key": true,
        \\    "a_key": 2.50,
        \\    "language_info": {
        \\      "name": "python"
        \\    }
        \\  },
        \\  "cells": [
        \\    {
        \\      "cell_type": "code",
        \\      "id": "c1",
        \\      "metadata": {
        \\        "collapsed": false
        \\      },
        \\      "execution_count": 3,
        \\      "outputs": [
        \\        {
        \\          "output_type": "stream",
        \\          "text": [
        \\            "old\n"
        \\          ]
        \\        }
        \\      ],
        \\      "source": [
        \\        "print('old')"
        \\      ]
        \\    },
        \\    {
        \\      "cell_type": "markdown",
        \\      "id": "c2",
        \\      "extra_cell": 42,
        \\      "metadata": {},
        \\      "source": [
        \\        "# Keep me"
        \\      ]
        \\    }
        \\  ],
        \\  "nbformat": 4,
        \\  "nbformat_minor": 4
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "nb.ipynb", .data = initial });

    var host: Host = .{ .rt = t.rt, .data = .{ .root = root, .project = root }, .home = root, .config_dir_name = ".qoder" };
    var scope: c.Scope = undefined;
    scope.cwd = root;
    scope.read_state = .init(testing.allocator);
    defer scope.read_state.deinit();
    var call: c.ToolCall = .{ .scope = &scope, .id = "1", .name = "NotebookEdit", .input = json.emptyObject(), .message_uuid = undefined, .arena = a, .cancel = &t.rt.root_cancel };

    // Unread fails preflight.
    call.input = try json.object(a, .{ .notebook_path = nb_path, .cell_id = "c1", .new_source = "print('EDITED')" });
    var s = state(&host, &call);
    const unread = (try checkOnly(&s, a)).?;
    try testing.expect(unread.is_error and !unread.hard_failure);
    try testing.expect(std.mem.find(u8, unread.content.string, "File has not been read yet") != null);

    // Seed read baseline with stale mtime -> rejected.
    const st0 = try tmp.dir.statFile(io, "nb.ipynb", .{});
    try scope.read_state.put(nb_path, .{ .hash = text_file.hash(initial), .mtime_ms = st0.mtime.toMilliseconds() - 1000, .full = true });
    s = state(&host, &call);
    const stale = (try checkOnly(&s, a)).?;
    try testing.expect(stale.is_error and !stale.hard_failure);
    try testing.expect(std.mem.find(u8, stale.content.string, "File has been modified since read") != null);

    // Fresh baseline -> replace succeeds and preserves metadata, key order, unknown fields, 1.0, 2.50, 2-space indent, trailing newline.
    try scope.read_state.put(nb_path, .{ .hash = text_file.hash(initial), .mtime_ms = st0.mtime.toMilliseconds(), .full = true });
    s = state(&host, &call);
    var rep = (try work(&s, a)).?;
    remember(&s, &rep);
    try testing.expect(!rep.is_error);
    try testing.expectEqualStrings("Updated cell c1 with print('EDITED')", rep.content.string);
    const after_rep = try tmp.dir.readFileAlloc(io, "nb.ipynb", a, .limited(64 * 1024));
    try testing.expect(std.mem.endsWith(u8, after_rep, "\n"));
    try testing.expect(std.mem.find(u8, after_rep, "\"custom_top\": 1.0") != null);
    try testing.expect(std.mem.find(u8, after_rep, "\"a_key\": 2.50") != null);
    try testing.expect(std.mem.find(u8, after_rep, "\"extra_cell\": 42") != null);
    try testing.expect(std.mem.find(u8, after_rep, "\"z_key\"").? < std.mem.find(u8, after_rep, "\"a_key\"").?);
    try testing.expect(std.mem.find(u8, after_rep, "  \"custom_top\"") != null);
    try testing.expect(std.mem.find(u8, after_rep, "\"execution_count\": null") != null);
    try testing.expect(std.mem.find(u8, after_rep, "\"outputs\": []") != null);

    // Insert at beginning without cell_id (nbformat 4.4 -> no generated id, label "beginning").
    call.input = try json.object(a, .{ .notebook_path = nb_path, .edit_mode = "insert", .cell_type = "markdown", .new_source = "# Top" });
    s = state(&host, &call);
    var ins = (try work(&s, a)).?;
    remember(&s, &ins);
    try testing.expect(!ins.is_error);
    try testing.expectEqualStrings("Inserted cell beginning with # Top", ins.content.string);
    try testing.expect(json.boolean(ins.structured.?, "isNewFile"));

    // Delete by synthetic index cell-0.
    call.input = try json.object(a, .{ .notebook_path = nb_path, .cell_id = "cell-0", .edit_mode = "delete" });
    s = state(&host, &call);
    var del = (try work(&s, a)).?;
    remember(&s, &del);
    try testing.expect(!del.is_error);
    try testing.expectEqualStrings("Deleted cell cell-0", del.content.string);

    // Out-of-bounds cell index (including > maxInt(isize)) fails cleanly without panic or modifying the file.
    const before_err = try tmp.dir.readFileAlloc(io, "nb.ipynb", a, .limited(64 * 1024));
    for ([_][]const u8{ "cell-9", "cell-9223372036854775808", "cell-18446744073709551615" }) |bad_id| {
        call.input = try json.object(a, .{ .notebook_path = nb_path, .cell_id = bad_id, .new_source = "x" });
        s = state(&host, &call);
        const oob = (try work(&s, a)).?;
        try testing.expect(oob.is_error);
        try testing.expect(std.mem.find(u8, oob.content.string, "does not exist in notebook.") != null);
    }
    try testing.expectEqualStrings(before_err, try tmp.dir.readFileAlloc(io, "nb.ipynb", a, .limited(64 * 1024)));

    // Huge cell-N in insert mode saturates to end without overflow panic.
    call.input = try json.object(a, .{ .notebook_path = nb_path, .cell_id = "cell-18446744073709551615", .edit_mode = "insert", .cell_type = "code", .new_source = "end = 1" });
    s = state(&host, &call);
    var ins_end = (try work(&s, a)).?;
    remember(&s, &ins_end);
    try testing.expect(!ins_end.is_error);

    // 34-Chinese-char and 255-byte ASCII notebook names succeed without leftover temp files.
    const repeat = @import("../test_util.zig").repeat;
    for ([_][]const u8{ repeat("汉", 34) ++ ".ipynb", repeat("a", 249) ++ ".ipynb" }) |nb_name| {
        try tmp.dir.writeFile(io, .{ .sub_path = nb_name, .data = initial });
        const long_nb = try std.fs.path.join(a, &.{ root, nb_name });
        const st_nb = try tmp.dir.statFile(io, nb_name, .{});
        try scope.read_state.put(long_nb, .{ .hash = text_file.hash(initial), .mtime_ms = st_nb.mtime.toMilliseconds(), .full = true });
        call.input = try json.object(a, .{ .notebook_path = long_nb, .cell_id = "c1", .new_source = "print('ok')" });
        s = state(&host, &call);
        const res = (try work(&s, a)).?;
        try testing.expect(!res.is_error);
    }
    var nb_dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer nb_dir.close(io);
    var nb_it = nb_dir.iterate();
    while (try nb_it.next(io)) |e| {
        try testing.expect(!std.mem.endsWith(u8, e.name, ".tmp"));
    }

    // Read-denied notebook is rejected in preflight before permission prompt.
    const engine = try Engine.init(t.rt, .{
        .settings = .{ .merged = json.emptyObject(), .layers = .initFill(json.emptyObject()), .warnings = &.{} },
        .home = root,
        .data = .{ .root = root, .project = root },
        .config_dir_name = ".qoder",
        .disallowed = &.{"Read(/nb.ipynb)"},
    });
    defer engine.deinit();
    host.engine = engine;
    scope.parent = null;
    scope.declared_permission_mode = null;
    scope.session_id = "test";
    scope.workspace = .{ .root = root, .project_root = root, .write_roots = &.{root}, .read_roots = &.{root} };
    call.input = try json.object(a, .{ .notebook_path = nb_path, .cell_id = "c1", .new_source = "blocked" });
    s = state(&host, &call);
    const denied = (try checkOnly(&s, a)).?;
    try testing.expect(denied.is_error);
    try testing.expect(std.mem.find(u8, denied.content.string, "Read deny rule") != null);
}
