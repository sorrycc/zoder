//! The agents that are always there: general-purpose, Explore and Plan. Texts
//! are in `builtin.json`, generated from QC by `tests/parity/generate.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Definition = @import("definition.zig").Definition;
const tool_names = @import("tool_names.zig");
const Allocator = std.mem.Allocator;

pub const general_purpose = "general-purpose";
pub const explore = "Explore";
const plan = "Plan";

const Texts = struct {
    name: []const u8,
    description: []const u8,
    description_lean: ?[]const u8 = null,
    /// Which prompt belongs to a set of tools; bit 0 is the first tool.
    variants: []const usize,
    prompts: []const []const u8,
};
const File = struct { prompt_tools: []const []const u8, agents: []const Texts };

/// Parsed once per registry.
pub const Builtin = struct {
    file: File,

    pub fn init(arena: Allocator) Allocator.Error!Builtin {
        const file = std.json.parseFromSliceLeaky(File, arena, @embedFile("builtin.json"), .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // checked by a test
        };
        return .{ .file = file };
    }

    pub fn definitions(b: *const Builtin, arena: Allocator) Allocator.Error![]const Definition {
        const out = try arena.alloc(Definition, b.file.agents.len);
        for (out, b.file.agents) |*d, t| {
            const reads = !std.mem.eql(u8, t.name, general_purpose);
            d.* = .{
                .name = t.name,
                .description = t.description,
                .prompt = t.prompts[t.variants[t.variants.len - 1]],
                .tools = if (reads) null else &.{"*"},
                .disallowed_tools = if (reads) &tool_names.read_only_denied else &.{},
                .bare = reads,
                .source = .builtin,
                .location = "built-in",
            };
        }
        return out;
    }

    /// The description of `d` for the agent listing; uses `description_lean`
    /// when `lean` is true and the built-in agent defines one.
    pub fn description(b: *const Builtin, d: *const Definition, lean: bool) []const u8 {
        if (lean and d.source == .builtin) {
            for (b.file.agents) |t| if (std.mem.eql(u8, t.name, d.name)) {
                if (t.description_lean) |dl| return dl;
            };
        }
        return d.description;
    }

    /// The prompt of `d` for an agent with the tools in `view`. It names only
    /// tools that are declared to the model.
    pub fn prompt(b: *const Builtin, d: *const Definition, view: *const c.ToolView, registry: *const c.Registry) []const u8 {
        if (d.source != .builtin) return d.prompt;
        var set: usize = 0;
        for (b.file.prompt_tools, 0..) |name, i| if (view.contains(name)) if (registry.find(name)) |t| if (!t.deferred) {
            set |= @as(usize, 1) << @intCast(i);
        };
        for (b.file.agents) |t| if (std.mem.eql(u8, t.name, d.name)) return t.prompts[t.variants[set]];
        return d.prompt;
    }
};

/// Why a built-in agent cannot work with the tools in `view`, or null.
pub fn refusal(d: *const Definition, view: *const c.ToolView) ?[]const u8 {
    if (d.source != .builtin or !std.mem.eql(u8, d.name, explore)) return null;
    for ([_][]const u8{ "Glob", "Grep", "Read", "Bash" }) |name| if (view.contains(name)) return null;
    return "Agent type 'Explore' is unavailable because no usable exploration tools are available to it.";
}

test "agent definition: built-in agents" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b: Builtin = try .init(a);
    const list = try b.definitions(a);
    try std.testing.expectEqual(3, list.len);
    for ([_][]const u8{ general_purpose, explore, plan }, list, b.file.agents) |name, d, t| {
        try std.testing.expectEqualStrings(name, d.name);
        try std.testing.expectEqual(@as(usize, 1) << @intCast(b.file.prompt_tools.len), t.variants.len);
        for (t.variants) |i| try std.testing.expect(i < t.prompts.len);
        for (t.prompts) |p| try std.testing.expect(std.mem.find(u8, p, "Qoder") != null and std.mem.find(u8, p, "Qwen") == null);
    }
    try std.testing.expect(!list[0].bare and list[1].bare and list[2].bare);
    // Explore switches to its lean description under QODER_SIMPLE_SYSTEM_PROMPT, while non-builtin definitions keep theirs.
    const explore_full = b.description(&list[1], false);
    const explore_lean = b.description(&list[1], true);
    try std.testing.expect(!std.mem.eql(u8, explore_full, explore_lean));
    try std.testing.expect(std.mem.find(u8, explore_lean, "broad fan-out searches") != null);
    var custom = list[1];
    custom.source = .project;
    custom.description = "custom explore";
    try std.testing.expectEqualStrings("custom explore", b.description(&custom, true));

    const T = struct {
        fn tool(name: []const u8, deferred: bool) c.Tool {
            return .{ .ptr = undefined, .spec = .{ .name = name, .description = "", .input_schema = .null }, .vtable = undefined, .deferred = deferred };
        }
    };
    var registry: c.Registry = .init(std.testing.allocator);
    defer registry.deinit();
    try registry.setOwned(.builtin, &.{ T.tool("Bash", false), T.tool("Read", false), T.tool("Glob", true), T.tool("Skill", false) });
    const none: c.ToolView = .{ .names = &.{"Skill"} };
    const some: c.ToolView = .{ .names = &.{ "Bash", "Glob" } };
    try std.testing.expect(std.mem.find(u8, b.prompt(&list[1], &none, &registry), "no usable exploration tools") != null);
    // Glob is not declared, so the shell takes its place.
    const text = b.prompt(&list[1], &some, &registry);
    try std.testing.expect(std.mem.find(u8, text, "Use find via Bash for") != null and std.mem.find(u8, text, "Use Read when") == null);
    try std.testing.expect(refusal(&list[1], &none) != null and refusal(&list[1], &some) == null and refusal(&list[2], &none) == null);
}
