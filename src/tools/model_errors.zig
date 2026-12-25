//! Model-facing tool error formatting, matching QC `tools/model-tool-errors.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Allocator = std.mem.Allocator;

pub const stale_file_message =
    "File has been modified since read, either by the user or by a linter. Read it again before attempting to write it.";

pub const max_edit_error_echo_escaped_chars: usize = 4_000;
const edit_error_echo_truncation_suffix = "... [truncated]";

/// Escapes `&`, `<`, `>` for XML text content, matching QC `constants/xmlTags.ts`.
pub fn escapeXml(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, s.len);
    for (s) |ch| switch (ch) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        else => try out.append(a, ch),
    };
    return out.items;
}

pub fn toolUseError(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "<tool_use_error>{s}</tool_use_error>", .{try escapeXml(a, text)});
}

pub fn formatInputIssues(a: Allocator, tool_name: []const u8, issues: []const []const u8) Allocator.Error![]const u8 {
    const suffix = if (issues.len == 1) "issue" else "issues";
    const joined = try std.mem.join(a, "\n", issues);
    const body = try std.fmt.allocPrint(a, "InputValidationError: {s} failed due to the following {s}:\n{s}", .{ tool_name, suffix, joined });
    return toolUseError(a, body);
}

pub fn formatMissingParameters(a: Allocator, tool_name: []const u8, keys: []const []const u8) Allocator.Error![]const u8 {
    const issues = try a.alloc([]const u8, keys.len);
    for (issues, keys) |*slot, key| {
        slot.* = try std.fmt.allocPrint(a, "The required parameter `{s}` is missing", .{key});
    }
    return formatInputIssues(a, tool_name, issues);
}

pub fn formatStructuredInputError(a: Allocator, issue: json.Value) Allocator.Error![]const u8 {
    var arr = json.emptyArray(a);
    try json.push(&arr, issue);
    const serialized = try json.stringifyOpts(a, arr, .{ .sort_keys = false, .pretty = true });
    const body = try std.fmt.allocPrint(a, "InputValidationError: {s}", .{serialized});
    return toolUseError(a, body);
}

pub fn formatSchemaValidationError(
    a: Allocator,
    tool_name: []const u8,
    args: json.Value,
    detail: c.ValidationDetail,
) Allocator.Error!?[]const u8 {
    const issue = detail.issue orelse return null;
    switch (issue.keyword) {
        .@"enum" => {
            const allowed = issue.allowed_values orelse return null;
            const items = json.items(allowed);
            var expected: std.ArrayList(u8) = .empty;
            for (items, 0..) |item, i| {
                if (i > 0) try expected.append(a, '|');
                try expected.appendSlice(a, try json.stringifyOpts(a, item, .{ .sort_keys = false }));
            }
            var path_arr = json.emptyArray(a);
            for (issue.path) |seg| switch (seg) {
                .key => |k| try json.push(&path_arr, .{ .string = k }),
                .index => |idx| try json.push(&path_arr, .{ .integer = @intCast(idx) }),
            };
            const msg = try std.fmt.allocPrint(a, "Invalid option: expected one of {s}", .{expected.items});
            const obj = try json.object(a, .{
                .code = "invalid_value",
                .values = allowed,
                .path = path_arr,
                .message = msg,
            });
            return try formatStructuredInputError(a, obj);
        },
        .required => {
            if (issue.path.len > 0) {
                const prop = issue.missing_property orelse return null;
                var full: std.ArrayList(u8) = .empty;
                for (issue.path) |seg| {
                    switch (seg) {
                        .key => |k| try full.appendSlice(a, k),
                        .index => |idx| try full.print(a, "{d}", .{idx}),
                    }
                    try full.append(a, '.');
                }
                try full.appendSlice(a, prop);
                return try formatMissingParameters(a, tool_name, &.{full.items});
            }
            var missing: std.ArrayList([]const u8) = .empty;
            if (args == .object) {
                for (detail.required) |req| {
                    if (args.object.get(req) == null) try missing.append(a, req);
                }
            } else {
                for (detail.required) |req| try missing.append(a, req);
            }
            if (missing.items.len == 0) {
                if (issue.missing_property) |prop| try missing.append(a, prop);
            }
            if (missing.items.len > 0) return try formatMissingParameters(a, tool_name, missing.items);
            return null;
        },
        .type => {
            if (issue.path.len == 0) return null;
            const want = issue.expected_type orelse return null;
            var key: std.ArrayList(u8) = .empty;
            var cur: ?json.Value = args;
            for (issue.path, 0..) |seg, i| {
                if (i > 0) try key.append(a, '.');
                switch (seg) {
                    .key => |k| {
                        try key.appendSlice(a, k);
                        cur = if (cur) |v| (if (v == .object) v.object.get(k) else null) else null;
                    },
                    .index => |idx| {
                        try key.print(a, "{d}", .{idx});
                        cur = if (cur) |v| (if (v == .array and idx < v.array.items.len) v.array.items[idx] else null) else null;
                    },
                }
            }
            const actual = jsTypeName(cur);
            const msg = try std.fmt.allocPrint(a, "The parameter `{s}` type is expected as `{s}` but provided as `{s}`", .{ key.items, want, actual });
            return try formatInputIssues(a, tool_name, &.{msg});
        },
        .additionalProperties => {
            return try formatInputIssues(a, tool_name, &.{detail.message});
        },
        .other => return null,
    }
}

pub fn formatValidationWithFallback(
    a: Allocator,
    tool_name: []const u8,
    args: json.Value,
    detail: c.ValidationDetail,
) Allocator.Error![]const u8 {
    if (try formatSchemaValidationError(a, tool_name, args, detail)) |formatted| return formatted;
    if (detail.issue != null) return formatInputIssues(a, tool_name, &.{detail.message});
    return toolUseError(a, detail.message);
}

pub fn jsTypeName(v: ?json.Value) []const u8 {
    const val = v orelse return "undefined";
    return switch (val) {
        .null => "null",
        .bool => "boolean",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

/// Truncates `value` so its XML-escaped UTF-16 length does not exceed `max_escaped_chars`.
pub fn truncateForXmlEcho(a: Allocator, value: []const u8, max_escaped_chars: usize) Allocator.Error![]const u8 {
    var escaped_len: usize = 0;
    var index: usize = 0;
    while (index < value.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(value[index]) catch 1;
        const end = @min(index + seq_len, value.len);
        const cp = if (end - index == seq_len) (std.unicode.utf8Decode(value[index..end]) catch 0xfffd) else 0xfffd;
        const char_escaped_len: usize = switch (cp) {
            '&' => 5,
            '<', '>' => 4,
            else => if (cp > 0xffff) 2 else 1,
        };
        if (escaped_len + char_escaped_len > max_escaped_chars) {
            return std.fmt.allocPrint(a, "{s}{s}", .{ value[0..index], edit_error_echo_truncation_suffix });
        }
        escaped_len += char_escaped_len;
        index = end;
    }
    return value;
}

/// A tool error whose model-facing `content` is sent verbatim without an `"Error: "` prefix,
/// while preserving `raw_message` for `PostToolUseFailure` hooks.
pub fn rawFailure(a: Allocator, model_content: []const u8, raw_message: ?[]const u8, hard: bool) c.ToolResult {
    return .{
        .content = .{ .string = model_content },
        .is_error = true,
        .hard_failure = hard,
        .error_message = raw_message orelse model_content,
        .structured = json.object(a, .{ .isHardFailure = hard }) catch null,
    };
}

/// A tool error wrapped in `<tool_use_error>...</tool_use_error>` for the model,
/// while preserving `raw_message` for `PostToolUseFailure` hooks.
pub fn xmlFailure(a: Allocator, model_text: []const u8, raw_message: ?[]const u8, hard: bool) Allocator.Error!c.ToolResult {
    return rawFailure(a, try toolUseError(a, model_text), raw_message orelse model_text, hard);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "model_errors: xml escaping, input issues, and schema validation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("<tool_use_error>a &amp; &lt;b&gt; \"c\" 'd'</tool_use_error>", try toolUseError(a, "a & <b> \"c\" 'd'"));
    try testing.expectEqualStrings(
        "<tool_use_error>InputValidationError: Read failed due to the following issue:\nThe required parameter `file_path` is missing</tool_use_error>",
        try formatMissingParameters(a, "Read", &.{"file_path"}),
    );
    try testing.expectEqualStrings(
        "<tool_use_error>InputValidationError: Write failed due to the following issues:\nThe required parameter `file_path` is missing\nThe required parameter `content` is missing</tool_use_error>",
        try formatMissingParameters(a, "Write", &.{ "file_path", "content" }),
    );

    const allowed = try json.parse(a, "[\"keep\",\"remove\"]");
    const enum_res = (try formatSchemaValidationError(a, "ExitWorktree", try json.parse(a, "{\"action\":\"drop\"}"), .{
        .message = "params/action must be equal to one of the allowed values",
        .issue = .{
            .keyword = .@"enum",
            .path = &.{.{ .key = "action" }},
            .message = "params/action must be equal to one of the allowed values",
            .allowed_values = allowed,
        },
    })).?;
    try testing.expectEqualStrings(
        \\<tool_use_error>InputValidationError: [
        \\  {
        \\    "code": "invalid_value",
        \\    "values": [
        \\      "keep",
        \\      "remove"
        \\    ],
        \\    "path": [
        \\      "action"
        \\    ],
        \\    "message": "Invalid option: expected one of \"keep\"|\"remove\""
        \\  }
        \\]</tool_use_error>
    , enum_res);

    // Truncate echo at escaped length boundary without splitting UTF-8.
    try testing.expectEqualStrings("a... [truncated]", try truncateForXmlEcho(a, "a&b", 5));
    try testing.expectEqualStrings("a&... [truncated]", try truncateForXmlEcho(a, "a&b", 6));

    // Schema validation for required (nested and multiple top-level), type, and additionalProperties.
    const req_nested = (try formatSchemaValidationError(a, "TestTool", try json.parse(a, "{\"nested\":{}}"), .{
        .message = "missing",
        .issue = .{ .keyword = .required, .path = &.{.{ .key = "nested" }}, .missing_property = "id", .message = "missing" },
    })).?;
    try testing.expectEqualStrings(
        "<tool_use_error>InputValidationError: TestTool failed due to the following issue:\nThe required parameter `nested.id` is missing</tool_use_error>",
        req_nested,
    );

    const type_err = (try formatSchemaValidationError(a, "Read", try json.parse(a, "{\"offset\":\"bad\"}"), .{
        .message = "type",
        .issue = .{ .keyword = .type, .path = &.{.{ .key = "offset" }}, .expected_type = "number", .message = "type" },
    })).?;
    try testing.expectEqualStrings(
        "<tool_use_error>InputValidationError: Read failed due to the following issue:\nThe parameter `offset` type is expected as `number` but provided as `string`</tool_use_error>",
        type_err,
    );

    const add_err = (try formatSchemaValidationError(a, "CronList", try json.parse(a, "{\"extra\":1}"), .{
        .message = "An unexpected parameter `extra` was provided",
        .issue = .{ .keyword = .additionalProperties, .path = &.{}, .message = "An unexpected parameter `extra` was provided" },
    })).?;
    try testing.expectEqualStrings(
        "<tool_use_error>InputValidationError: CronList failed due to the following issue:\nAn unexpected parameter `extra` was provided</tool_use_error>",
        add_err,
    );

    const fallback = try formatValidationWithFallback(a, "TaskStop", try json.parse(a, "{}"), .{ .message = "Missing required parameter: task_id" });
    try testing.expectEqualStrings("<tool_use_error>Missing required parameter: task_id</tool_use_error>", fallback);

    // xmlFailure / rawFailure preserve raw_message for PostToolUseFailure hooks.
    const xf = try xmlFailure(a, "Unknown skill: /x", "Skill \"/x\" not found.", false);
    try testing.expectEqualStrings("<tool_use_error>Unknown skill: /x</tool_use_error>", xf.content.string);
    try testing.expectEqualStrings("Skill \"/x\" not found.", xf.error_message.?);
    try testing.expect(xf.is_error and !xf.hard_failure);
}
