//! Workflow `args` normalization and `meta.inputSchema` validation/summary.
//!
//! Follows qodercli's `workflows/workflow-args.ts` and
//! `workflows/workflow-schema-summary.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const schema_validator = @import("../tools/schema.zig");
const Allocator = std.mem.Allocator;

/// If `args` is a JSON-encoded object or array string, parse it into that value.
/// Otherwise return `args` verbatim. Matches QC `normalizeWorkflowToolArgs`.
pub fn normalizeWorkflowToolArgs(a: Allocator, args: ?json.Value) Allocator.Error!?json.Value {
    const v = args orelse return null;
    if (v != .string) return v;
    const trimmed = std.mem.trim(u8, v.string, " \t\r\n");
    if (trimmed.len == 0 or (trimmed[0] != '{' and trimmed[0] != '[')) return v;
    const parsed = json.parseOrNull(a, trimmed) orelse return v;
    if (parsed == .object or parsed == .array) return parsed;
    return v;
}

/// Validates workflow `args` against `meta.inputSchema` (if present).
/// Returns null if valid, or a formatted error message matching QC `validateWorkflowArgs`.
pub fn validateWorkflowArgs(a: Allocator, workflow_name: ?[]const u8, input_schema: ?json.Value, args: *?json.Value) Allocator.Error!?[]const u8 {
    const schema = input_schema orelse return null;
    var val: json.Value = args.* orelse json.emptyObject();
    const err = try schema_validator.validate(a, schema, &val);
    args.* = val;
    const reason = err orelse return null;
    const summary = try summarizeWorkflowInputSchema(a, schema);
    if (workflow_name) |name| {
        if (name.len > 0) {
            return try std.fmt.allocPrint(
                a,
                "Workflow args do not match {s} meta.inputSchema. Reason: {s} Expected args: {s}",
                .{ name, reason, summary },
            );
        }
    }
    return try std.fmt.allocPrint(
        a,
        "Workflow args do not match meta.inputSchema. Reason: {s} Expected args: {s}",
        .{ reason, summary },
    );
}

/// Matches QC `summarizeWorkflowInputSchema` in `workflow-schema-summary.ts`.
pub fn summarizeWorkflowInputSchema(a: Allocator, schema: json.Value) Allocator.Error![]const u8 {
    if (schema != .object) return "valid JSON matching the workflow input schema";
    var parts: std.ArrayList([]const u8) = .empty;

    if (json.get(schema, "required")) |req_v| {
        if (req_v == .array) {
            var reqs: std.ArrayList([]const u8) = .empty;
            for (req_v.array.items) |item| {
                if (item == .string) try reqs.append(a, item.string);
            }
            if (reqs.items.len > 0) {
                try parts.append(a, try std.fmt.allocPrint(a, "required fields: {s}", .{try std.mem.join(a, ", ", reqs.items)}));
            }
        }
    }

    if (json.get(schema, "properties")) |props_v| {
        if (props_v == .object) {
            const total = props_v.object.count();
            var summaries: std.ArrayList([]const u8) = .empty;
            var it = props_v.object.iterator();
            var idx: usize = 0;
            while (it.next()) |entry| : (idx += 1) {
                if (idx >= 8) break;
                const prop_name = entry.key_ptr.*;
                const pv = entry.value_ptr.*;
                if (pv != .object) {
                    try summaries.append(a, prop_name);
                    continue;
                }
                var details: std.ArrayList([]const u8) = .empty;
                if (json.get(pv, "type")) |tv| {
                    if (tv == .string) try details.append(a, tv.string);
                }
                if (json.get(pv, "enum")) |ev| {
                    if (ev == .array) {
                        var enums: std.ArrayList([]const u8) = .empty;
                        for (ev.array.items) |item| {
                            if (enums.items.len >= 6) break;
                            switch (item) {
                                .string => |s| try enums.append(a, s),
                                .integer => |n| try enums.append(a, try std.fmt.allocPrint(a, "{d}", .{n})),
                                .float => |f| try enums.append(a, try std.fmt.allocPrint(a, "{d}", .{f})),
                                .number_string => |s| try enums.append(a, s),
                                .bool => |b| try enums.append(a, if (b) "true" else "false"),
                                else => {},
                            }
                        }
                        if (enums.items.len > 0) {
                            try details.append(a, try std.fmt.allocPrint(a, "enum={s}", .{try std.mem.join(a, "|", enums.items)}));
                        }
                    }
                }
                if (json.get(pv, "description")) |dv| {
                    if (dv == .string) {
                        const trimmed = std.mem.trim(u8, dv.string, " \t\r\n");
                        if (trimmed.len > 0) try details.append(a, trimmed);
                    }
                }
                if (details.items.len > 0) {
                    try summaries.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ prop_name, try std.mem.join(a, " ", details.items) }));
                } else {
                    try summaries.append(a, prop_name);
                }
            }
            if (summaries.items.len > 0) {
                const joined = try std.mem.join(a, ", ", summaries.items);
                if (total > 8) {
                    try parts.append(a, try std.fmt.allocPrint(a, "properties: {s}, +{d} more", .{ joined, total - 8 }));
                } else {
                    try parts.append(a, try std.fmt.allocPrint(a, "properties: {s}", .{joined}));
                }
            }
        }
    }

    if (parts.items.len == 0) return "valid JSON matching the schema";
    return std.mem.join(a, "; ", parts.items);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "workflow args: normalization and inputSchema validation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed_obj = (try normalizeWorkflowToolArgs(a, .{ .string = " {\"a\": 1} " })).?;
    try testing.expectEqual(@as(i64, 1), json.int(parsed_obj, "a"));

    const parsed_arr = (try normalizeWorkflowToolArgs(a, .{ .string = "[\"x\",\"y\"]" })).?;
    try testing.expectEqual(@as(usize, 2), parsed_arr.array.items.len);

    const plain = (try normalizeWorkflowToolArgs(a, .{ .string = "hello" })).?;
    try testing.expectEqualStrings("hello", plain.string);

    const schema = try json.parse(a, "{\"type\":\"object\",\"required\":[\"target\"],\"properties\":{\"target\":{\"type\":\"string\",\"description\":\"dir\"},\"mode\":{\"type\":\"string\",\"enum\":[\"fast\",\"full\"]}}}");
    var missing: ?json.Value = null;
    const err = (try validateWorkflowArgs(a, "audit", schema, &missing)).?;
    try testing.expect(std.mem.find(u8, err, "Workflow args do not match audit meta.inputSchema.") != null);
    try testing.expect(std.mem.find(u8, err, "required fields: target") != null);
    try testing.expect(std.mem.find(u8, err, "mode:string enum=fast|full") != null);

    var valid: ?json.Value = try json.parse(a, "{\"target\":\"src\"}");
    try testing.expect((try validateWorkflowArgs(a, "audit", schema, &valid)) == null);
}
