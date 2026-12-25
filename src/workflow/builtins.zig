//! Built-in workflows (`deep-research`) and the `workflow-authoring` reference
//! generated from qodercli via `tests/parity/generate.ts`.
//!
//! Follows qodercli's `workflows/workflow-builtins.ts`,
//! `workflows/workflow-prompts.ts`, and `skills/bundled/workflow-authoring.ts`.

const std = @import("std");
const util = @import("../base/util.zig");
const Allocator = std.mem.Allocator;

pub const subagent_model_env = "QODER_SUBAGENT_MODEL";

pub const deep_research_name = "deep-research";
pub const deep_research_script = @embedFile("builtin/deep-research.js");
pub const deep_research_no_websearch_msg =
    "Built-in workflow \"deep-research\" requires the WebSearch tool, which is not available in this session.";

pub const authoring_skill_name = "workflow-authoring";
pub const authoring_skill_description =
    "Reference for writing a Workflow tool script (script API and gotchas, resume, quality patterns, worked examples). Load before authoring a script for a workflow the user already opted into; it does not itself authorize running one.";
pub const authoring_reference = @embedFile("builtin/authoring-reference.md");
pub const authoring_parse_error_hint =
    "\nLoad the `workflow-authoring` skill for the script reference if you have not, fix the script, and retry.";

pub const InlineDefinition = struct {
    script: []const u8,
    script_path: ?[]const u8 = null,
    source_id: ?[]const u8 = null,
    disable_model_invocation: bool = false,
};

pub const built_in_workflows = [_]InlineDefinition{
    .{
        .script = deep_research_script,
        .source_id = deep_research_name,
        .disable_model_invocation = true,
    },
};

/// Removes model-override guidance snippets when `QODER_SUBAGENT_MODEL` is
/// forced to a concrete model (matching QC `getWorkflowAuthoringReference()`).
pub fn stripForcedSubagentModel(
    a: Allocator,
    text: []const u8,
    env: *const std.process.Environ.Map,
) Allocator.Error![]const u8 {
    const forced = util.trimSpace(util.getenv(env, subagent_model_env));
    if (forced.len == 0 or std.mem.eql(u8, forced, "inherit")) {
        return text;
    }
    var out = text;
    const removals = [_][]const u8{
        " Add `model` to a phase entry when that phase uses a specific model override.",
        " model?: string,",
        " opts.model overrides the model for this agent call. Default to omitting it — the agent inherits the main-loop model (the resolved session model), which is almost always correct. Only set it when you're highly confident a different tier fits the task; when unsure, omit.",
    };
    for (removals) |rem| {
        if (std.mem.find(u8, out, rem)) |pos| {
            out = try std.mem.concat(a, u8, &.{ out[0..pos], out[pos + rem.len ..] });
        }
    }
    return out;
}

const testing = std.testing;

test "workflow builtins: embedded deep-research and authoring reference" {
    try testing.expect(std.mem.find(u8, deep_research_script, "name: \"deep-research\"") != null);
    try testing.expect(std.mem.startsWith(u8, authoring_reference, "# Workflow authoring reference"));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const plain = try stripForcedSubagentModel(a, authoring_reference, &env);
    try testing.expect(std.mem.find(u8, plain, " model?: string,") != null);

    try env.put(subagent_model_env, "inherit");
    const inherited = try stripForcedSubagentModel(a, authoring_reference, &env);
    try testing.expect(std.mem.find(u8, inherited, " model?: string,") != null);

    try env.put(subagent_model_env, "p/fast");
    const stripped = try stripForcedSubagentModel(a, authoring_reference, &env);
    try testing.expect(std.mem.find(u8, stripped, " model?: string,") == null);
    try testing.expect(std.mem.find(u8, stripped, "opts.model overrides") == null);
}
