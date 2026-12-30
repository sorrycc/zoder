//! Reads the `hooks` section of the settings, and of skills. Follows QC
//! `core/hooks/hookRegistry.ts`: bad entries are dropped with a diagnostic and
//! never affect the others. Pure.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const types = @import("types.zig");
const typeName = @import("output.zig").typeName;
const Allocator = std.mem.Allocator;
const Hook = types.Hook;
const Diagnostic = types.Diagnostic;

const max_hooks = 1000;
/// Keys beside the events that say something else.
const other_keys = [_][]const u8{ "enabled", "disabled", "notifications" };

pub const Loaded = struct {
    hooks: std.ArrayList(Hook) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    /// Shape errors of whole events; QC lists them after the others.
    late: std.ArrayList(Diagnostic) = .empty,
    /// Configured events that nothing raises.
    unfired: std.ArrayList([]const u8) = .empty,
};

/// Adds the hooks of one source. Strings point into `v`.
pub fn read(a: Allocator, out: *Loaded, v: json.Value, source: types.Source) Allocator.Error!void {
    if (v != .object) return;
    for (v.object.keys(), v.object.values()) |name, groups| {
        if (listed(&other_keys, name)) continue;
        const event = std.meta.stringToEnum(c.HookEvent, name) orelse {
            try out.diagnostics.append(a, .{ .event = name, .message = "Invalid hook event name." });
            continue;
        };
        if (groups != .array) {
            try out.late.append(a, .{
                .code = "settings_load_error",
                .field = try std.fmt.allocPrint(a, "hooks.{s}", .{name}),
                .message = try std.fmt.allocPrint(a, "Invalid input: expected array, received {s}", .{typeName(groups)}),
            });
            continue;
        }
        const before = out.hooks.items.len;
        for (groups.array.items, 0..) |group, i| try readGroup(a, out, event, source, group, i);
        if (out.hooks.items.len > before and !event.fired() and !listed(out.unfired.items, name)) try out.unfired.append(a, name);
    }
}

fn readGroup(a: Allocator, out: *Loaded, event: c.HookEvent, source: types.Source, group: json.Value, group_index: usize) Allocator.Error!void {
    const list = json.get(group, "hooks") orelse .null;
    if (list != .array) return out.diagnostics.append(a, .{ .event = @tagName(event), .field = "hooks", .message = "Missing or invalid hooks array." });
    const matcher = json.str(group, "matcher");
    for (list.array.items, 0..) |v, i| {
        if (out.hooks.items.len >= max_hooks) return;
        var problem: []const u8 = "Invalid hook configuration.";
        var hook = try readHook(a, event, source, v, &problem) orelse {
            try out.diagnostics.append(a, .{
                .event = @tagName(event),
                .hook_ref = try reference(a, source, event, group_index, i, v),
                .message = problem,
            });
            continue;
        };
        hook.matcher = if (matcher.len > 0) matcher else null;
        hook.sequential = json.boolean(group, "sequential");
        const own = if (hook.action == .command) json.get(v, "async") else null;
        hook.background = if (own != null and own.? == .bool) own.?.bool else json.boolean(group, "async");
        try out.hooks.append(a, hook);
    }
}

fn readHook(a: Allocator, event: c.HookEvent, source: types.Source, v: json.Value, problem: *[]const u8) Allocator.Error!?Hook {
    if (v != .object) return null;
    const kind = std.meta.stringToEnum(enum { command, http, prompt, agent }, json.str(v, "type")) orelse {
        problem.* = "Invalid hook type.";
        return null;
    };
    var name: []const u8 = "";
    const action: types.Action = switch (kind) {
        .command => blk: {
            const command = json.str(v, "command");
            if (command.len == 0) return fail(problem, "Command hook missing command field");
            name = command;
            var args: ?[]const []const u8 = null;
            if (json.get(v, "args")) |list| {
                if (list != .array) return fail(problem, "Command hook 'args' must be an array of strings");
                const own = try a.alloc([]const u8, list.array.items.len);
                for (own, list.array.items) |*x, s| x.* = json.asStr(s) orelse return fail(problem, "Command hook 'args' must contain only strings");
                args = own;
            }
            break :blk .{ .command = .{
                .command = command,
                .args = args,
                .shell = if (std.mem.eql(u8, json.str(v, "shell"), "powershell")) .powershell else .bash,
            } };
        },
        .http => blk: {
            const url = json.str(v, "url");
            if (url.len == 0) return fail(problem, "HTTP hook missing url field");
            name = url;
            var headers: std.ArrayList([2][]const u8) = .empty;
            const given = json.get(v, "headers") orelse .null;
            if (given == .object) for (given.object.keys(), given.object.values()) |k, x| {
                if (x == .string) try headers.append(a, .{ k, x.string });
            };
            var allowed: ?[]const []const u8 = null;
            const names = json.get(v, "allowedEnvVars") orelse .null;
            if (names == .array) {
                var list: std.ArrayList([]const u8) = .empty;
                for (names.array.items) |x| if (x == .string) try list.append(a, x.string);
                allowed = list.items;
            }
            break :blk .{ .http = .{ .url = url, .headers = headers.items, .allowed_env = allowed } };
        },
        .prompt => blk: {
            const question = json.str(v, "prompt");
            if (question.len == 0) return fail(problem, "Prompt hook missing prompt field");
            name = question;
            const model = json.str(v, "model");
            break :blk .{ .prompt = .{ .prompt = question, .model = if (model.len > 0) model else null } };
        },
        .agent => blk: {
            const question = json.str(v, "prompt");
            if (question.len == 0) return fail(problem, "Agent hook missing prompt field");
            name = question;
            var tools: ?[]const []const u8 = null;
            if (json.get(v, "tools")) |list| if (list == .array) {
                var items: std.ArrayList([]const u8) = .empty;
                for (list.array.items) |x| if (x == .string and x.string.len > 0) try items.append(a, x.string);
                tools = items.items;
            };
            const raw_turns = json.int(v, "maxTurns");
            const max_turns: u32 = if (raw_turns > 0) std.math.cast(u32, raw_turns) orelse std.math.maxInt(u32) else types.default_agent_max_turns;
            const model = json.str(v, "model");
            break :blk .{ .agent = .{
                .prompt = question,
                .tools = tools,
                .max_turns = max_turns,
                .model = if (model.len > 0) model else null,
            } };
        },
    };
    const timeout = milliseconds(json.float(v, "timeout"));
    const fallback: u64 = switch (kind) {
        .prompt => types.default_prompt_timeout_ms,
        .agent => types.default_agent_timeout_ms,
        else => types.default_timeout_ms,
    };
    const status = json.str(v, "statusMessage");
    const condition = json.str(v, "if");
    return .{
        .event = event,
        .source = source,
        .condition = if (condition.len > 0) condition else null,
        .rewake = if (kind == .command and json.boolean(v, "asyncRewake")) .{ .message = text(v, "rewakeMessage"), .summary = text(v, "rewakeSummary") } else null,
        .once = json.boolean(v, "once"),
        .timeout_ms = timeout orelse fallback,
        .timed = timeout != null,
        .name = if (status.len > 0) status else name,
        .action = action,
    };
}

/// null when it is not a usable time.
pub fn milliseconds(seconds: f64) ?u64 {
    return if (seconds > 0 and seconds < 1e9) @max(1, @as(u64, @intFromFloat(seconds * 1000))) else null;
}

fn text(v: json.Value, key: []const u8) ?[]const u8 {
    return json.asStr(json.get(v, key) orelse return null);
}

fn fail(problem: *[]const u8, why: []const u8) ?Hook {
    problem.* = why;
    return null;
}

fn listed(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// Identifies an entry by its place and content, like QC
/// `hookConfigurationRef.ts`.
fn reference(a: Allocator, source: types.Source, event: c.HookEvent, group: usize, index: usize, v: json.Value) Allocator.Error!?[]const u8 {
    if (source == .runtime or source == .builtin) return null;
    const list = try json.from(a, .{ "hook-ref-v1", try std.fmt.allocPrint(a, "settings:{t}", .{source}), @as([]const u8, @tagName(event)), group, index, v });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try json.stringify(a, list), &digest, .{});
    return try std.fmt.allocPrint(a, "{x}", .{&digest});
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "hooks config: diagnostics are those of QC" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Loaded = .{};
    try read(a, &out, json.parseOrNull(a,
        \\{"enabled":true,"Nope":[],"PreToolUse":[{"hooks":[{"type":"zzz"},{"type":"command"}]},{}],"Stop":3,"ConfigChange":[{"hooks":[{"type":"command","command":"true"}]}]}
    ).?, .user);
    try testing.expectEqual(1, out.hooks.items.len);
    try testing.expectEqualStrings("ConfigChange", out.unfired.items[0]);
    const want = [_]Diagnostic{
        .{ .event = "Nope", .message = "Invalid hook event name." },
        // The references were captured from QC.
        .{ .event = "PreToolUse", .message = "Invalid hook type.", .hook_ref = "75973037e1f7fded432f3735b37bc4022eeed375469caeef5db6068f378c735b" },
        .{ .event = "PreToolUse", .message = "Command hook missing command field", .hook_ref = "00595bae64065eae6c6acdaec2b37ee75cb95e158670c86717221c2989c9c9f8" },
        .{ .event = "PreToolUse", .field = "hooks", .message = "Missing or invalid hooks array." },
    };
    try testing.expectEqualDeep(@as([]const Diagnostic, &want), out.diagnostics.items);
    try testing.expectEqualStrings("Invalid input: expected array, received number", out.late.items[0].message);
}

test "hooks config: fields" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Loaded = .{};
    try read(a, &out, json.parseOrNull(a,
        \\{"PreToolUse":[{"matcher":"Bash","sequential":true,"async":true,"hooks":[
        \\ {"type":"command","command":"x","timeout":1.5,"if":"Bash(git *)","async":false,"statusMessage":"Checking"},
        \\ {"type":"command","command":"x","args":["a"],"asyncRewake":true,"rewakeSummary":"s"},
        \\ {"type":"http","url":"http://x","headers":{"A":"$B","C":1},"allowedEnvVars":["B"]},
        \\ {"type":"prompt","prompt":"ok?","model":"p/m"}]}]}
    ).?, .project);
    const h = out.hooks.items;
    try testing.expectEqual(4, h.len);
    try testing.expect(h[0].sequential and !h[0].background and h[1].background and h[2].background);
    try testing.expectEqual(1500, h[0].timeout_ms);
    try testing.expectEqualStrings("Checking", h[0].name);
    try testing.expectEqualStrings("Bash(git *)", h[0].condition.?);
    try testing.expectEqualStrings("s", h[1].rewake.?.summary.?);
    try testing.expectEqual(1, h[2].action.http.headers.len);
    try testing.expectEqual(types.default_prompt_timeout_ms, h[3].timeout_ms);
    try testing.expect(!std.mem.eql(u8, try h[0].key(a), try h[1].key(a)));
}

test "hooks config: agent hooks parse prompt, tools, maxTurns, model and timeout" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Loaded = .{};
    try read(a, &out, json.parseOrNull(a,
        \\{"PreToolUse":[
        \\ {"matcher":"Bash","hooks":[
        \\  {"type":"agent","prompt":"Is this safe?","tools":["Read","Glob"],"maxTurns":7,"model":"p/fast","timeout":12.5,"if":"Bash(rm *)","once":true},
        \\  {"type":"agent","prompt":"Defaults only","tools":[]},
        \\  {"type":"agent"}]}]}
    ).?, .project);
    try testing.expectEqual(2, out.hooks.items.len);
    const h = out.hooks.items[0];
    try testing.expect(h.action == .agent);
    try testing.expectEqualStrings("Is this safe?", h.action.agent.prompt);
    try testing.expectEqualDeep(@as(?[]const []const u8, &.{ "Read", "Glob" }), h.action.agent.tools);
    try testing.expectEqual(@as(u32, 7), h.action.agent.max_turns);
    try testing.expectEqualStrings("p/fast", h.action.agent.model.?);
    try testing.expectEqual(@as(u64, 12_500), h.timeout_ms);
    try testing.expectEqualStrings("Bash", h.matcher.?);
    try testing.expectEqualStrings("Bash(rm *)", h.condition.?);
    try testing.expect(h.once);
    try testing.expectEqualStrings("agent\x00Is this safe?\x00Bash(rm *)", try h.key(a));

    const d = out.hooks.items[1];
    try testing.expect(d.action.agent.tools != null and d.action.agent.tools.?.len == 0);
    try testing.expectEqual(types.default_agent_max_turns, d.action.agent.max_turns);
    try testing.expectEqual(types.default_agent_timeout_ms, d.timeout_ms);
    try testing.expect(d.action.agent.model == null);

    // Only the malformed agent hook missing `prompt` produces a diagnostic.
    try testing.expectEqual(1, out.diagnostics.items.len);
    try testing.expectEqualStrings("PreToolUse", out.diagnostics.items[0].event.?);
    try testing.expect(out.diagnostics.items[0].hook_ref != null);
    try testing.expectEqualStrings("Agent hook missing prompt field", out.diagnostics.items[0].message);

    // A valid agent hook on an unfired event counts as runnable for `unfired`.
    var unfired: Loaded = .{};
    try read(a, &unfired, json.parseOrNull(a, "{\"ConfigChange\":[{\"hooks\":[{\"type\":\"agent\",\"prompt\":\"watch\"}]}]}").?, .user);
    try testing.expectEqual(1, unfired.unfired.items.len);
    try testing.expectEqualStrings("ConfigChange", unfired.unfired.items[0]);
    try testing.expectEqual(0, unfired.diagnostics.items.len);
}
