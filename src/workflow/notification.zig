//! Workflow completion `<task-notification>` XML builder and progress summary.
//!
//! Follows qodercli's `workflows/workflow-notification.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const model_errors = @import("../tools/model_errors.zig");
const Engine = @import("engine.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;

pub const notification_result_limit: usize = 8_000;

pub const NotificationStatus = enum {
    completed,
    failed,
    killed,
    stopped,

    pub fn wireName(self: NotificationStatus) []const u8 {
        return @tagName(self);
    }
};

pub const NotificationParams = struct {
    task_id: []const u8,
    output_path: []const u8,
    status: NotificationStatus,
    summary: []const u8,
    tool_use_id: ?[]const u8 = null,
    script_path: []const u8,
    transcript_dir: []const u8,
    run_id: []const u8,
    args: ?json.Value = null,
    result: types.RuntimeResult,
    workflow_progress: ?[]const types.ProgressItem = null,
};

pub const AgentProgressSummary = struct {
    total: usize = 0,
    done: usize = 0,
    @"error": usize = 0,
    skipped: usize = 0,
    cached: usize = 0,
    retry: usize = 0,
    empty_result: usize = 0,
};

pub fn buildTaskNotificationXml(a: Allocator, params: NotificationParams) Allocator.Error![]const u8 {
    var fields: std.ArrayList([]const u8) = .empty;
    try fields.append(a, try element(a, "task-id", params.task_id));
    if (params.tool_use_id) |tid| {
        if (tid.len > 0) try fields.append(a, try element(a, "tool-use-id", tid));
    }
    try fields.append(a, try element(a, "output-file", params.output_path));
    try fields.append(a, try element(a, "status", params.status.wireName()));
    try fields.append(a, try element(a, "summary", try completionSummary(a, params)));

    if (try buildRecovery(a, params)) |rec| try fields.append(a, rec);
    if (try buildResult(a, params)) |res| try fields.append(a, res);
    if (try buildDiagnostics(a, params)) |diag| try fields.append(a, diag);
    if (params.result.failures.len > 0) {
        try fields.append(a, try element(a, "failures", try std.mem.join(a, "\n", params.result.failures)));
    }
    try fields.append(a, try buildUsage(a, params));

    return std.fmt.allocPrint(a, "<task-notification>\n{s}\n</task-notification>", .{try std.mem.join(a, "\n", fields.items)});
}

fn completionSummary(a: Allocator, params: NotificationParams) Allocator.Error![]const u8 {
    const name = if (params.summary.len > 0) params.summary else "Dynamic workflow";
    return switch (params.status) {
        .completed => std.fmt.allocPrint(a, "Dynamic workflow \"{s}\" completed", .{name}),
        .failed => std.fmt.allocPrint(a, "Dynamic workflow \"{s}\" failed: {s}", .{ name, params.result.error_message orelse "Unknown error" }),
        .killed, .stopped => std.fmt.allocPrint(a, "Dynamic workflow \"{s}\" was stopped", .{name}),
    };
}

fn buildRecovery(a: Allocator, params: NotificationParams) Allocator.Error!?[]const u8 {
    if (params.status == .completed) return null;
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(a, try std.fmt.allocPrint(a, "To resume after editing the script, call: {s}", .{try workflowInvocation(a, params.script_path, params.run_id, params.args)}));
    if (params.transcript_dir.len > 0) {
        try lines.append(a, try std.fmt.allocPrint(a, "Agent transcripts: {s}", .{params.transcript_dir}));
    }
    if (lines.items.len == 0) return null;
    return try element(a, "recovery", try std.mem.join(a, "\n", lines.items));
}

fn buildResult(a: Allocator, params: NotificationParams) Allocator.Error!?[]const u8 {
    if (params.status != .completed) return null;
    const val = switch (params.result.result) {
        .undefined => return null,
        .value => |v| v,
    };
    const raw = try stringifyResult(a, val);
    const escaped = try model_errors.escapeXml(a, raw);
    if (escaped.len <= notification_result_limit) {
        return try std.fmt.allocPrint(a, "<result>{s}</result>", .{escaped});
    }
    const inline_res = truncateEscapedXml(escaped, notification_result_limit);
    const omitted = escaped.len - inline_res.len;
    const out_path = try model_errors.escapeXml(a, if (params.output_path.len > 0) params.output_path else "(unavailable)");
    return try std.fmt.allocPrint(
        a,
        "<result>{s}\n... (truncated {d} chars, full result in {s})</result>",
        .{ inline_res, omitted, out_path },
    );
}

fn truncateEscapedXml(value: []const u8, limit: usize) []const u8 {
    var end = @min(limit, value.len);
    // Avoid splitting a multi-byte UTF-8 character.
    while (end > 0 and (value[end] & 0xC0) == 0x80) : (end -= 1) {}
    const truncated = value[0..end];
    const last_amp = std.mem.lastIndexOfScalar(u8, truncated, '&');
    const last_semi = std.mem.lastIndexOfScalar(u8, truncated, ';');
    if (last_amp) |amp| {
        if (last_semi == null or amp > last_semi.?) {
            return truncated[0..amp];
        }
    }
    return truncated;
}

fn buildDiagnostics(a: Allocator, params: NotificationParams) Allocator.Error!?[]const u8 {
    if (params.status != .completed or params.transcript_dir.len == 0) return null;
    const inv = try workflowInvocation(a, params.script_path, params.run_id, params.args);
    const text = try std.fmt.allocPrint(
        a,
        "Per-agent results: {s}/journal.jsonl — one {{\"type\":\"result\",...}} line per completed agent with its full return value.\n" ++
            "If the result above is empty or unexpected, Read this file BEFORE diagnosing — do not assume agents returned non-empty results.\n" ++
            "To re-run with edited post-processing: {s} — agents whose (prompt, opts) are unchanged replay from cache.",
        .{ params.transcript_dir, inv },
    );
    return try element(a, "diagnostics", text);
}

fn workflowInvocation(a: Allocator, script_path: []const u8, run_id: []const u8, args: ?json.Value) Allocator.Error![]const u8 {
    if (args) |v| {
        const s = try json.stringifyOpts(a, v, .{ .sort_keys = false });
        return std.fmt.allocPrint(a, "Workflow({{scriptPath: '{s}', resumeFromRunId: '{s}', args: {s}}})", .{ script_path, run_id, s });
    }
    return std.fmt.allocPrint(a, "Workflow({{scriptPath: '{s}', resumeFromRunId: '{s}'}})", .{ script_path, run_id });
}

fn buildUsage(a: Allocator, params: NotificationParams) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "<usage>");
    try out.print(a, "<agent_count>{d}</agent_count>", .{params.result.agent_count});
    if (params.workflow_progress) |prog| {
        const counts = summarizeWorkflowAgentProgress(prog);
        try out.print(a, "<agents_done>{d}</agents_done>", .{counts.done});
        try out.print(a, "<agents_error>{d}</agents_error>", .{counts.@"error"});
        try out.print(a, "<agents_skipped>{d}</agents_skipped>", .{counts.skipped});
        try out.print(a, "<agents_empty_result>{d}</agents_empty_result>", .{counts.empty_result});
    }
    try out.print(a, "<tool_uses>{d}</tool_uses>", .{params.result.total_tool_calls});
    try out.print(a, "<duration_ms>{d}</duration_ms>", .{params.result.duration_ms});
    try out.appendSlice(a, "</usage>");
    return out.items;
}

pub fn summarizeWorkflowAgentProgress(progress: ?[]const types.ProgressItem) AgentProgressSummary {
    var counts: AgentProgressSummary = .{};
    const items = progress orelse return counts;
    for (items) |item| {
        if (item != .workflow_agent) continue;
        const ag = item.workflow_agent;
        counts.total += 1;
        if (ag.cached) counts.cached += 1;
        const att = ag.attempt orelse 1;
        if (att > 1) counts.retry += att - 1;
        switch (ag.state) {
            .done => {
                counts.done += 1;
                if (ag.result_preview == null or isEmptyAgentResult(ag.result_preview.?)) {
                    counts.empty_result += 1;
                }
            },
            .skipped => counts.skipped += 1,
            .@"error" => counts.@"error" += 1,
            else => if (ag.skipped) {
                counts.skipped += 1;
            },
        }
    }
    return counts;
}

/// Matches QC's `/^(\[\s*\]|\{\s*\}|\{\s*"[^"]+"\s*:\s*\[\s*\]\s*\})$/`.
fn isEmptyAgentResult(s: []const u8) bool {
    var i: usize = 0;
    if (s.len < 2) return false;
    if (s[0] == '[') {
        i = 1;
        while (i < s.len and isSpace(s[i])) : (i += 1) {}
        return i + 1 == s.len and s[i] == ']';
    }
    if (s[0] != '{') return false;
    i = 1;
    while (i < s.len and isSpace(s[i])) : (i += 1) {}
    if (i + 1 == s.len and s[i] == '}') return true;
    if (i >= s.len or s[i] != '"') return false;
    i += 1;
    const key_start = i;
    while (i < s.len and s[i] != '"') : (i += 1) {}
    if (i == key_start or i >= s.len) return false;
    i += 1; // closing quote
    while (i < s.len and isSpace(s[i])) : (i += 1) {}
    if (i >= s.len or s[i] != ':') return false;
    i += 1;
    while (i < s.len and isSpace(s[i])) : (i += 1) {}
    if (i >= s.len or s[i] != '[') return false;
    i += 1;
    while (i < s.len and isSpace(s[i])) : (i += 1) {}
    if (i >= s.len or s[i] != ']') return false;
    i += 1;
    while (i < s.len and isSpace(s[i])) : (i += 1) {}
    return i + 1 == s.len and s[i] == '}';
}

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r';
}

fn stringifyResult(a: Allocator, v: json.Value) Allocator.Error![]const u8 {
    if (v == .string) return v.string;
    return json.stringifyOpts(a, v, .{ .sort_keys = false });
}

fn element(a: Allocator, comptime tag: []const u8, value: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "<" ++ tag ++ ">{s}</" ++ tag ++ ">", .{try model_errors.escapeXml(a, value)});
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "workflow notification: completed, failed, truncated xml, and empty results" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(isEmptyAgentResult("[]"));
    try testing.expect(isEmptyAgentResult("{ }"));
    try testing.expect(isEmptyAgentResult("{\"findings\": []}"));
    try testing.expect(!isEmptyAgentResult("{\"findings\": [1]}"));

    const prog = [_]types.ProgressItem{
        .{ .workflow_agent = .{ .index = 0, .label = "a", .state = .done, .result_preview = "ok", .attempt = 2 } },
        .{ .workflow_agent = .{ .index = 1, .label = "b", .state = .done, .result_preview = "[]" } },
    };
    const counts = summarizeWorkflowAgentProgress(&prog);
    try testing.expectEqual(@as(usize, 2), counts.done);
    try testing.expectEqual(@as(usize, 1), counts.empty_result);
    try testing.expectEqual(@as(usize, 1), counts.retry);

    const xml = try buildTaskNotificationXml(a, .{
        .task_id = "wf-123",
        .tool_use_id = "call_1",
        .output_path = "/tmp/out.json",
        .status = .completed,
        .summary = "review",
        .script_path = "/tmp/s.js",
        .transcript_dir = "/tmp/runs/wf_1",
        .run_id = "wf_1",
        .result = .{ .result = .{ .value = .{ .string = "a & b" } }, .agent_count = 2, .total_tool_calls = 3, .duration_ms = 50 },
        .workflow_progress = &prog,
    });
    try testing.expect(std.mem.find(u8, xml, "<result>a &amp; b</result>") != null);
    try testing.expect(std.mem.find(u8, xml, "<agents_done>2</agents_done><agents_error>0</agents_error><agents_skipped>0</agents_skipped><agents_empty_result>1</agents_empty_result>") != null);
    try testing.expect(std.mem.find(u8, xml, "<diagnostics>") != null);
}
