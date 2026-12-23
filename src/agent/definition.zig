//! What an agent is: its fields, read from a Markdown file or from JSON.
//! Follows QC `resource/kinds/agents/agentLoader.ts` and
//! `agents/registry/agentLoader.ts`. Never accepts a definition in part: a
//! restriction that cannot be read must not get lost.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const providers = @import("../config/providers.zig");
const frontmatter = @import("../skills/frontmatter.zig");
const toolList = @import("../skills/loader.zig").toolList;
const Allocator = std.mem.Allocator;
const Value = json.Value;

pub const default_max_turns = 300;
/// Of the definitions in one JSON text.
const max_definitions = 1000;

/// Later ones win.
pub const Source = enum { builtin, user, project, flag, sdk };

/// Immutable. Strings and values live as long as the registry, because running
/// agents refer to them.
pub const Definition = struct {
    name: []const u8,
    description: []const u8,
    /// The system prompt, without what every agent gets. Of a built-in agent
    /// it depends on its tools; see `builtin.prompt`.
    prompt: []const u8,
    /// null for everything the parent has.
    tools: ?[]const []const u8 = null,
    disallowed_tools: []const []const u8 = &.{},
    /// null, also for `inherit`, for the model of the parent.
    model: ?[]const u8 = null,
    /// A number of thinking tokens was turned into its level.
    effort: ?providers.Effort = null,
    temperature: ?f64 = null,
    max_turns: u32 = default_max_turns,
    timeout_minutes: ?u32 = null,
    /// As written; `toolset.permissionMode` reads it.
    permission_mode: ?[]const u8 = null,
    /// Always runs in the background.
    background: bool = false,
    /// Skills whose text it starts with.
    skills: []const []const u8 = &.{},
    /// An array: names of servers, and objects of further ones by name.
    mcp_servers: Value = .null,
    /// A `hooks` object as in the settings.
    hooks: Value = .null,
    /// Only for the main conversation, with `--agent`.
    initial_prompt: ?[]const u8 = null,
    /// Works in a git worktree of its own.
    worktree: bool = false,
    /// It asks for a memory of its own, which does not exist here.
    memory: bool = false,
    /// Starts without AGENTS.md and the state of the repository.
    bare: bool = false,
    source: Source,
    /// Where it was read, for messages.
    location: []const u8,
};

/// Why something is not a definition; for people.
pub const Parsed = union(enum) { ok: Definition, bad: []const u8 };
pub const ParsedList = union(enum) { ok: []const Definition, bad: []const u8 };

/// Strings can point into `text`.
pub fn fromMarkdown(a: Allocator, text: []const u8, source: Source, location: []const u8) Allocator.Error!Parsed {
    const parts = frontmatter.split(text);
    const front = parts.front orelse return .{ .bad = "Invalid agent definition: Missing mandatory YAML frontmatter. Agent Markdown files MUST start with YAML frontmatter enclosed in triple-dashes \"---\"." };
    const v = frontmatter.parse(a, front) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => frontmatter.parse(a, try frontmatter.repair(a, front)) catch |e2| switch (e2) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return .{ .bad = "YAML frontmatter parsing failed" },
        },
    };
    var c: Check = .{ .a = a, .v = v };
    const kind = try c.string("kind");
    if (kind != null and !std.mem.eql(u8, kind.?, "local")) try c.problem("kind", "must be \"local\"");
    var d = try common(&c, try c.required("name"), parts.body, source, location);
    d.temperature = try c.number("temperature");
    d.timeout_minutes = try c.positive("timeoutMins");
    d.background = (try c.boolean("background", true)) orelse false;
    d.hooks = try c.hooks("hooks");
    return if (c.problems.items.len > 0) .{ .bad = try c.report() } else .{ .ok = d };
}

/// `name` is the key of the object. Strings can point into `v`.
fn fromJson(a: Allocator, name: []const u8, v: Value, source: Source, location: []const u8) Allocator.Error!Parsed {
    var c: Check = .{ .a = a, .v = v };
    if (v != .object) return .{ .bad = "Validation failed: expected an object" };
    if (name.len == 0) try c.problem("name", "must not be empty");
    var d = try common(&c, name, try c.required("prompt"), source, location);
    d.background = (try c.boolean("background", false)) orelse false;
    return if (c.problems.items.len > 0) .{ .bad = try c.report() } else .{ .ok = d };
}

/// Definitions by name, from `--agents` or the SDK. One that is wrong spoils
/// all of them, as in QC. Strings can point into `v`.
pub fn listFromJson(a: Allocator, v: Value, source: Source) Allocator.Error!ParsedList {
    if (v != .object) return .{ .bad = "Validation failed: expected an object with one entry per agent" };
    if (v.object.count() > max_definitions) return .{ .bad = "Validation failed: too many agents" };
    var out: std.ArrayList(Definition) = .empty;
    for (v.object.keys(), v.object.values()) |name, x| {
        const location = try std.fmt.allocPrint(a, "--agents:{s}", .{name});
        switch (try fromJson(a, name, x, source, location)) {
            .ok => |d| try out.append(a, d),
            .bad => |why| return .{ .bad = try std.fmt.allocPrint(a, "agent \"{s}\": {s}", .{ util.cutUtf8(name, 100), why }) },
        }
    }
    return .{ .ok = out.items };
}

/// The fields that both forms have.
fn common(c: *Check, name: []const u8, prompt: []const u8, source: Source, location: []const u8) Allocator.Error!Definition {
    const tools = try c.list("tools");
    const model = if (try c.string("model")) |s| util.trimSpace(s) else "";
    const colors = [_][]const u8{ "red", "blue", "green", "yellow", "purple", "orange", "pink", "cyan" };
    _ = try c.oneOf("color", &colors);
    return .{
        .name = name,
        .description = try c.required("description"),
        .prompt = prompt,
        .tools = if (tools.len > 0) tools else null,
        .disallowed_tools = try c.list("disallowedTools"),
        .model = if (model.len == 0 or std.mem.eql(u8, model, "inherit")) null else model,
        .effort = try c.effort("effort"),
        .max_turns = (try c.positive("maxTurns")) orelse default_max_turns,
        .permission_mode = try c.string("permissionMode"),
        .skills = try c.list("skills"),
        .mcp_servers = try c.servers("mcpServers"),
        .initial_prompt = try c.string("initialPrompt"),
        .worktree = try c.oneOf("isolation", &.{"worktree"}),
        .memory = try c.oneOf("memory", &.{ "user", "project", "local" }),
        .source = source,
        .location = location,
    };
}

/// Reads fields and collects what is wrong with them. A field without a value
/// is wrong, not missing.
const Check = struct {
    a: Allocator,
    v: Value,
    problems: std.ArrayList(u8) = .empty,

    fn problem(c: *Check, field: []const u8, what: []const u8) Allocator.Error!void {
        try c.problems.print(c.a, "{s}{s}: {s}", .{ if (c.problems.items.len > 0) "\n" else "", field, what });
    }

    fn report(c: *Check) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(c.a, "Validation failed: {s}", .{c.problems.items});
    }

    fn string(c: *Check, field: []const u8) Allocator.Error!?[]const u8 {
        const x = json.get(c.v, field) orelse return null;
        if (x == .string) return x.string;
        try c.problem(field, "must be a string");
        return null;
    }

    fn required(c: *Check, field: []const u8) Allocator.Error![]const u8 {
        const x = json.get(c.v, field) orelse Value.null;
        if (x == .string and x.string.len > 0) return x.string;
        try c.problem(field, "must be a non-empty string");
        return "";
    }

    fn list(c: *Check, field: []const u8) Allocator.Error![]const []const u8 {
        const x = json.get(c.v, field) orelse return &.{};
        const good = switch (x) {
            .string => true,
            .array => |items| for (items.items) |i| {
                if (i != .string) break false;
            } else true,
            else => false,
        };
        if (good) return toolList(c.a, x);
        try c.problem(field, "must be a string or a list of strings");
        return &.{};
    }

    fn positive(c: *Check, field: []const u8) Allocator.Error!?u32 {
        const x = json.get(c.v, field) orelse return null;
        if (whole(x)) |n| return std.math.cast(u32, n) orelse std.math.maxInt(u32);
        try c.problem(field, "must be a positive integer");
        return null;
    }

    fn number(c: *Check, field: []const u8) Allocator.Error!?f64 {
        const x = json.get(c.v, field) orelse return null;
        switch (x) {
            .integer => |n| return @floatFromInt(n),
            .float => |f| if (std.math.isFinite(f)) return f,
            else => {},
        }
        try c.problem(field, "must be a number");
        return null;
    }

    fn boolean(c: *Check, field: []const u8, text: bool) Allocator.Error!?bool {
        const x = json.get(c.v, field) orelse return null;
        if (x == .bool) return x.bool;
        if (text and x == .string) {
            if (std.mem.eql(u8, x.string, "true")) return true;
            if (std.mem.eql(u8, x.string, "false")) return false;
        }
        try c.problem(field, "must be true or false");
        return null;
    }

    /// Whether the field is there; it must be one of `names` then.
    fn oneOf(c: *Check, field: []const u8, names: []const []const u8) Allocator.Error!bool {
        const x = json.get(c.v, field) orelse return false;
        if (x == .string) for (names) |n| if (std.mem.eql(u8, n, x.string)) return true;
        try c.problem(field, try std.fmt.allocPrint(c.a, "must be one of: {s}", .{try std.mem.join(c.a, ", ", names)}));
        return false;
    }

    fn effort(c: *Check, field: []const u8) Allocator.Error!?providers.Effort {
        const x = json.get(c.v, field) orelse return null;
        if (whole(x)) |n| return providers.effortOfBudget(n);
        if (x == .string) if (std.meta.stringToEnum(providers.Effort, x.string)) |e| if (e != .none) return e;
        try c.problem(field, "must be low, medium, high, xhigh, max or a positive integer");
        return null;
    }

    /// Always an array. The servers themselves are checked when they start.
    fn servers(c: *Check, field: []const u8) Allocator.Error!Value {
        const x = json.get(c.v, field) orelse return .null;
        if (x == .object and records(x)) {
            var out = json.emptyArray(c.a);
            try json.push(&out, x);
            return out;
        }
        if (x == .array) {
            for (x.array.items) |i| {
                if (i != .string and !(i == .object and records(i))) break;
            } else return x;
        }
        try c.problem(field, "must be a list of server names and definitions");
        return .null;
    }

    fn records(v: Value) bool {
        for (v.object.values()) |x| if (x != .object) return false;
        return true;
    }

    /// The shape only; unknown events are reported when they are registered.
    fn hooks(c: *Check, field: []const u8) Allocator.Error!Value {
        const x = json.get(c.v, field) orelse return .null;
        if (goodHooks(x)) return x;
        try c.problem(field, "must have a list of matchers with hooks for each event");
        return .null;
    }

    fn goodHooks(x: Value) bool {
        if (x != .object) return false;
        for (x.object.values()) |groups| {
            if (groups != .array) return false;
            for (groups.array.items) |g| {
                const all = json.get(g, "hooks") orelse return false;
                if (all != .array) return false;
                if (json.get(g, "matcher")) |m| if (m != .string) return false;
                for (all.array.items) |h| {
                    const kind = std.meta.stringToEnum(enum { command, http, prompt, agent }, json.str(h, "type")) orelse return false;
                    const needs = switch (kind) {
                        .command => "command",
                        .http => "url",
                        .prompt, .agent => "prompt",
                    };
                    if ((json.get(h, needs) orelse Value.null) != .string) return false;
                }
            }
        }
        return true;
    }
};

fn whole(x: Value) ?u64 {
    return switch (x) {
        .integer => |n| if (n > 0) @intCast(n) else null,
        .float => |f| if (f >= 1 and f < 9e15 and @floor(f) == f) @intFromFloat(f) else null,
        else => null,
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

test "agent definition: every field of a file" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const d = (try fromMarkdown(a,
        \\---
        \\name: my-agent
        \\description: Does things
        \\tools: Read, Bash(git log, git diff), mcp__db__*
        \\disallowedTools: [Write, "Agent(Plan)"]
        \\model: " p/m "
        \\effort: 9000
        \\maxTurns: 5
        \\timeoutMins: 3
        \\temperature: 0.5
        \\permissionMode: accept_edits
        \\background: "true"
        \\skills: one two
        \\mcpServers:
        \\  - db
        \\  - own:
        \\      command: x
        \\hooks:
        \\  Stop:
        \\    - hooks:
        \\        - type: command
        \\          command: echo
        \\initialPrompt: go
        \\isolation: worktree
        \\color: cyan
        \\memory: project
        \\unknown: 1
        \\---
        \\
        \\ You are it.
        \\
    , .user, "/f.md")).ok;
    try testing.expectEqualStrings("my-agent", d.name);
    try testing.expectEqualStrings("Does things", d.description);
    try testing.expectEqualStrings("You are it.", d.prompt);
    try testing.expectEqualStrings("Read|Bash(git log, git diff)|mcp__db__*", try std.mem.join(a, "|", d.tools.?));
    try testing.expectEqualStrings("Write|Agent(Plan)", try std.mem.join(a, "|", d.disallowed_tools));
    try testing.expectEqualStrings("p/m", d.model.?);
    try testing.expect(d.effort.? == .high and d.max_turns == 5 and d.timeout_minutes.? == 3 and d.temperature.? == 0.5);
    try testing.expectEqualStrings("accept_edits", d.permission_mode.?);
    try testing.expect(d.background and d.worktree and d.memory and d.skills.len == 2 and !d.bare);
    try testing.expect(d.mcp_servers.array.items.len == 2 and d.hooks == .object);
    try testing.expectEqualStrings("go", d.initial_prompt.?);
}

test "agent definition: defaults" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const d = (try fromMarkdown(a, "\u{feff}---\r\nname: x\r\ndescription: y\r\ntools: ''\r\nmodel: inherit\r\nmcpServers:\r\n  s: {command: c}\r\n---\r\nP", .project, "")).ok;
    try testing.expect(d.tools == null and d.model == null and d.effort == null and d.max_turns == 300 and !d.background and !d.worktree);
    try testing.expectEqual(1, d.mcp_servers.array.items.len);
    // Repaired, because of the colon.
    const r = (try fromMarkdown(a, "---\nname: x\ndescription: Use it: often\n---\n", .user, "")).ok;
    try testing.expectEqualStrings("Use it: often", r.description);
    try testing.expectEqualStrings("", r.prompt);
}

test "agent definition: what is refused" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { front: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .front = "name: x", .want = "description:" },
        .{ .front = "description: x", .want = "name:" },
        .{ .front = "name: 12\ndescription: x", .want = "name:" },
        .{ .front = "name: x\ndescription: y\ntools:", .want = "tools:" },
        .{ .front = "name: x\ndescription: y\ntools: [1]", .want = "tools:" },
        .{ .front = "name: x\ndescription: y\neffort: \"1024\"", .want = "effort:" },
        .{ .front = "name: x\ndescription: y\neffort: none", .want = "effort:" },
        .{ .front = "name: x\ndescription: y\neffort: 0", .want = "effort:" },
        .{ .front = "name: x\ndescription: y\nmaxTurns: -1", .want = "maxTurns:" },
        .{ .front = "name: x\ndescription: y\nmaxTurns: 1.5", .want = "maxTurns:" },
        .{ .front = "name: x\ndescription: y\nbackground: yes please", .want = "background:" },
        .{ .front = "name: x\ndescription: y\nisolation: remote", .want = "isolation: must be one of: worktree" },
        .{ .front = "name: x\ndescription: y\nmemory: all", .want = "memory:" },
        .{ .front = "name: x\ndescription: y\ncolor: black", .want = "color:" },
        .{ .front = "name: x\ndescription: y\nkind: remote", .want = "kind:" },
        .{ .front = "name: x\ndescription: y\nmcpServers: [1]", .want = "mcpServers:" },
        .{ .front = "name: x\ndescription: y\nmcpServers: {a: b}", .want = "mcpServers:" },
        .{ .front = "name: x\ndescription: y\nhooks: {Stop: [{hooks: [{type: command}]}]}", .want = "hooks:" },
        .{ .front = "- a", .want = "YAML" },
    }) |x| {
        const got = try fromMarkdown(a, try std.fmt.allocPrint(a, "---\n{s}\n---\nP", .{x.front}), .user, "");
        try testing.expect(got == .bad);
        try testing.expect(std.mem.find(u8, got.bad, x.want) != null);
    }
    try testing.expect(std.mem.find(u8, (try fromMarkdown(a, "name: x", .user, "")).bad, "Missing mandatory YAML frontmatter") != null);
    // Every problem at once.
    try testing.expectEqualStrings(
        "Validation failed: name: must be a non-empty string\ndescription: must be a non-empty string\nmaxTurns: must be a positive integer",
        (try fromMarkdown(a, "---\nmaxTurns: x\n---\n", .user, "")).bad,
    );
}

test "agent definition: JSON" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const list = (try listFromJson(a, try json.parse(a,
        \\{"a":{"description":"d","prompt":" p ","tools":["Read"],"effort":"max","maxTurns":3.0,"background":true},
        \\ "b":{"description":"d","prompt":"p","hooks":1,"temperature":"x","timeoutMins":"x","name":"other"}}
    ), .flag)).ok;
    try testing.expect(list.len == 2 and list[0].effort.? == .max and list[0].max_turns == 3 and list[0].background);
    try testing.expectEqualStrings(" p ", list[0].prompt);
    try testing.expectEqualStrings("--agents:a", list[0].location);
    // Fields that only files have are ignored.
    try testing.expect(std.mem.eql(u8, list[1].name, "b") and list[1].hooks == .null and list[1].temperature == null);
    for ([_][2][]const u8{
        .{ "[]", "expected an object" },
        .{ "{\"a\":1}", "agent \"a\": " },
        .{ "{\"a\":{\"description\":\"d\",\"prompt\":\"\"}}", "prompt:" },
        .{ "{\"\":{\"description\":\"d\",\"prompt\":\"p\"}}", "name:" },
        .{ "{\"a\":{\"description\":\"d\",\"prompt\":\"p\"},\"b\":{\"description\":\"d\",\"prompt\":\"p\",\"background\":\"true\"}}", "agent \"b\": Validation failed: background:" },
    }) |x| try testing.expect(std.mem.find(u8, (try listFromJson(a, try json.parse(a, x[0]), .sdk)).bad, x[1]) != null);
}

test "fuzz agent definition" {
    try testing.fuzz({}, struct {
        fn one(_: void, s: *testing.Smith) !void {
            var arena = testArena();
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [1024]u8 = undefined;
            const text = buf[0..s.slice(&buf)];
            switch (try fromMarkdown(a, text, .user, "/f")) {
                .ok => |d| try testing.expect(d.name.len > 0 and d.description.len > 0 and d.max_turns > 0),
                .bad => |why| try testing.expect(why.len > 0),
            }
            const v = json.parseOrNull(a, text) orelse return;
            switch (try listFromJson(a, v, .sdk)) {
                .ok => |list| for (list) |d| try testing.expect(d.name.len > 0 and d.prompt.len > 0),
                .bad => |why| try testing.expect(why.len > 0),
            }
        }
    }.one, .{ .corpus = &.{
        "---\nname: x\ndescription: y\ntools: [Read, 'Agent(a, b)']\nmcpServers:\n  - s: {command: c}\nhooks: {Stop: [{hooks: [{type: http, url: u}]}]}\n---\nP",
        "{\"a\":{\"description\":\"d\",\"prompt\":\"p\",\"effort\":1,\"mcpServers\":[\"x\"]}}",
    } });
}
