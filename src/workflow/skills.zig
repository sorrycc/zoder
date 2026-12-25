//! Prompt template for workflow-backed slash commands and `Skill` activations.
//!
//! Follows qodercli's `workflows/workflow-skills.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const registry = @import("registry.zig");
const Allocator = std.mem.Allocator;

/// Builds the exact prompt injected when a named workflow is invoked via
/// `/<name> [args]` or `Skill({ skill: "<name>", args })`.
pub fn buildWorkflowCommandPrompt(
    a: Allocator,
    entry: *const registry.Entry,
    args: []const u8,
    authoring_available: bool,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Run the \"{s}\" workflow.\n\n{s}", .{ entry.name, entry.description });

    if (entry.when_to_use) |when| {
        if (when.len > 0) {
            try out.print(a, "\n\n{s}", .{when});
        }
    }

    if (entry.phases.len > 0) {
        try out.appendSlice(a, "\n\nPhases:\n");
        for (entry.phases, 0..) |phase, i| {
            if (i > 0) try out.append(a, '\n');
            if (phase.detail) |detail| {
                if (detail.len > 0) {
                    try out.print(a, "- {s}: {s}", .{ phase.title, detail });
                    continue;
                }
            }
            try out.print(a, "- {s}", .{phase.title});
        }
    }

    if (entry.input_schema) |schema| {
        const schema_json = try json.stringifyOpts(a, schema, .{ .sort_keys = false, .pretty = false });
        try out.print(a, "\n\nArgs schema: {s}", .{schema_json});
    }

    const trimmed = util.trimSpace(args);
    const name_json = try json.stringify(a, .{ .string = entry.name });
    if (trimmed.len > 0) {
        const args_json = try json.stringify(a, .{ .string = trimmed });
        try out.print(a, "\n\nInvoke: Workflow({{ name: {s}, args: {s} }})", .{ name_json, args_json });
    } else {
        try out.print(a, "\n\nInvoke: Workflow({{ name: {s} }})", .{name_json});
    }

    if (authoring_available) {
        try out.appendSlice(
            a,
            "\n\nIf the user asks you to modify this workflow or write a new script, load the `workflow-authoring` skill first.",
        );
    }

    return out.items;
}

const testing = std.testing;

test "workflow skills: buildWorkflowCommandPrompt matches QC" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const schema = try json.parse(a, "{\"type\":\"object\",\"required\":[\"scope\"]}");
    const entry: registry.Entry = .{
        .name = "audit",
        .source = .project,
        .description = "Audit repository changes.",
        .when_to_use = "When reviewing a release.",
        .phases = &.{
            .{ .title = "Scan", .detail = "Inspect changed files" },
            .{ .title = "Report" },
        },
        .input_schema = schema,
    };

    const with_args = try buildWorkflowCommandPrompt(a, &entry, "  src/  ", true);
    try testing.expectEqualStrings(
        "Run the \"audit\" workflow.\n\n" ++
            "Audit repository changes.\n\n" ++
            "When reviewing a release.\n\n" ++
            "Phases:\n- Scan: Inspect changed files\n- Report\n\n" ++
            "Args schema: {\"type\":\"object\",\"required\":[\"scope\"]}\n\n" ++
            "Invoke: Workflow({ name: \"audit\", args: \"src/\" })\n\n" ++
            "If the user asks you to modify this workflow or write a new script, load the `workflow-authoring` skill first.",
        with_args,
    );

    const no_args = try buildWorkflowCommandPrompt(a, &entry, "   ", false);
    try testing.expect(std.mem.endsWith(u8, no_args, "Invoke: Workflow({ name: \"audit\" })"));
}
