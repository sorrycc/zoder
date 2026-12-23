//! `can_use_tool`: encodes the question and decodes the answer. Pure. Every
//! answer that is not a well-formed approval is a refusal.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const update_json = @import("../permission/update_json.zig");
const Allocator = std.mem.Allocator;

pub const malformed_text = "Malformed permission response";
const denied_text = "Permission denied by SDK";

pub const Question = struct {
    tool_name: []const u8,
    input: json.Value,
    tool_use_id: []const u8,
    description: []const u8,
    title: ?[]const u8 = null,
    ask: c.Ask,
    /// null for the main agent.
    agent_id: ?[]const u8 = null,
};

pub fn encode(a: Allocator, q: Question) Allocator.Error!json.Value {
    const reason = q.ask.reason;
    return json.object(a, .{
        .subtype = "can_use_tool",
        .tool_name = q.tool_name,
        .input = q.input,
        .tool_use_id = q.tool_use_id,
        .title = q.title,
        .display_name = q.tool_name,
        .description = q.description,
        .permission_suggestions = @as(?json.Value, if (q.ask.suggestions.len > 0) try update_json.encode(a, q.ask.suggestions) else null),
        .blocked_path = q.ask.blocked_path,
        .decision_reason = @as(?[]const u8, if (reason.message.len > 0) reason.message else null),
        .decision_reason_type = reason.wireName(),
        .agent_id = q.agent_id,
    });
}

// ---- answers ----------------------------------------------------------------

pub const Answer = struct {
    outcome: c.AskOutcome,
    /// `updatedPermissions` was not valid, so none of it applies.
    bad_updates: bool = false,
};

fn refuse(message: []const u8) Answer {
    return .{ .outcome = .{ .deny = .{ .message = message } } };
}

pub fn decode(a: Allocator, v: ?json.Value, tool_use_id: []const u8) Allocator.Error!Answer {
    const x = v orelse return refuse(malformed_text);
    if (x != .object) return refuse(malformed_text);
    if (json.get(x, "toolUseID")) |id| {
        if (id != .null and (id != .string or !std.mem.eql(u8, id.string, tool_use_id))) return refuse(malformed_text);
    }
    const behavior = json.str(x, "behavior");
    if (std.mem.eql(u8, behavior, "deny")) {
        const message = json.str(x, "message");
        return .{ .outcome = .{ .deny = .{
            .message = if (message.len > 0) message else denied_text,
            .interrupt = json.boolean(x, "interrupt"),
        } } };
    }
    if (!std.mem.eql(u8, behavior, "allow")) return refuse(malformed_text);
    var input: ?json.Value = null;
    if (json.get(x, "updatedInput")) |given| switch (given) {
        .null => {},
        .object => input = given,
        else => return refuse(malformed_text),
    };
    const list = json.get(x, "updatedPermissions") orelse .null;
    if (list == .null) return .{ .outcome = .{ .allow = .{ .updated_input = input } } };
    const updates = try update_json.parse(a, list);
    return .{ .outcome = .{ .allow = .{ .updated_input = input, .updates = updates orelse &.{} } }, .bad_updates = updates == null };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "permission_wire: a question" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try encode(a, .{
        .tool_name = "Bash",
        .input = json.parseOrNull(a, "{\"command\":\"rm a\"}").?,
        .tool_use_id = "t1",
        .description = "Delete a",
        .ask = .{ .reason = .{ .kind = .rule, .message = "why" }, .suggestions = &.{
            .{ .add_rules = .{ .rules = &.{ "Bash(rm (a))", "Read" }, .behavior = .allow, .destination = .session } },
            .{ .set_mode = .{ .mode = .accept_edits, .destination = .session } },
        } },
    });
    try testing.expectEqualStrings(
        \\{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm a"},"tool_use_id":"t1","display_name":"Bash","description":"Delete a","permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"rm (a)"},{"toolName":"Read","ruleContent":""}],"behavior":"allow","destination":"session"},{"type":"setMode","mode":"acceptEdits","destination":"session"}],"decision_reason":"why","decision_reason_type":"rule"}
    , try json.stringifyOpts(a, v, .{ .sort_keys = false }));
    // What is suggested can be sent back.
    const back = (try update_json.parse(a, json.get(v, "permission_suggestions").?)).?;
    try testing.expectEqualStrings("Bash(rm (a))", back[0].add_rules.rules[0]);
    try testing.expectEqual(.accept_edits, back[1].set_mode.mode);
}

test "permission_wire: answers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const of = struct {
        fn of(al: Allocator, text: []const u8) !Answer {
            return decode(al, json.parseOrNull(al, text), "t1");
        }
    }.of;
    for ([_][]const u8{
        "null",                                            "[]",                                           "{}",                                       "{\"behavior\":\"allow_session\"}",
        "{\"allowed\":true}",                              "{\"behavior\":\"allow\",\"toolUseID\":\"x\"}", "{\"behavior\":\"allow\",\"toolUseID\":1}", "{\"behavior\":\"allow\",\"updatedInput\":[]}",
        "{\"behavior\":\"allow\",\"updatedInput\":\"x\"}", "{\"behavior\":true}",
    }) |text| try testing.expectEqualStrings(malformed_text, (try of(a, text)).outcome.deny.message);
    try testing.expectEqualStrings(malformed_text, (try decode(a, null, "t1")).outcome.deny.message);

    try testing.expect((try of(a, "{\"behavior\":\"allow\"}")).outcome.allow.updated_input == null);
    const changed = try of(a, "{\"behavior\":\"allow\",\"toolUseID\":\"t1\",\"updatedInput\":{\"a\":1},\"updatedPermissions\":[]}");
    try testing.expectEqual(1, json.int(changed.outcome.allow.updated_input.?, "a"));
    const no = (try of(a, "{\"behavior\":\"deny\",\"interrupt\":true}")).outcome.deny;
    try testing.expect(no.interrupt);
    try testing.expectEqualStrings(denied_text, no.message);

    // One bad update spoils the list, not the approval.
    const partly = try of(a,
        \\{"behavior":"allow","updatedPermissions":[{"type":"setMode","mode":"default","destination":"session"},{"type":"setMode","mode":"x","destination":"session"}]}
    );
    try testing.expect(partly.bad_updates and partly.outcome.allow.updates.len == 0);
}

test "fuzz permission_wire" {
    try testing.fuzz({}, struct {
        fn one(_: void, s: *testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var buf: [1024]u8 = undefined;
            const text = buf[0..s.slice(&buf)];
            _ = try decode(arena.allocator(), json.parseOrNull(arena.allocator(), text), "t1");
        }
    }.one, .{ .corpus = &.{"{\"behavior\":\"allow\",\"updatedPermissions\":[{\"type\":\"addRules\",\"behavior\":\"allow\",\"destination\":\"session\",\"rules\":[{\"toolName\":\"Bash\"}]}]}"} });
}
