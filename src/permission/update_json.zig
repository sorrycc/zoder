//! Permission updates as JSON, the way hooks and SDK hosts see them. Pure.

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const Allocator = std.mem.Allocator;

pub fn encode(a: Allocator, list: []const c.PermissionUpdate) Allocator.Error!json.Value {
    return encodeAs(a, list, true);
}

/// `blank_content`: a rule for the whole tool gets an empty `ruleContent`.
/// Hosts expect it; what hooks see leaves it out.
pub fn encodeAs(a: Allocator, list: []const c.PermissionUpdate, blank_content: bool) Allocator.Error!json.Value {
    var out = json.emptyArray(a);
    for (list) |u| try json.push(&out, switch (u) {
        .add_rules => |x| try rules(a, "addRules", x, blank_content),
        .replace_rules => |x| try rules(a, "replaceRules", x, blank_content),
        .remove_rules => |x| try rules(a, "removeRules", x, blank_content),
        .set_mode => |x| try json.object(a, .{ .type = "setMode", .mode = x.mode.wireName(), .destination = x.destination.wireName() }),
        .add_directories => |x| try json.object(a, .{ .type = "addDirectories", .directories = x.directories, .destination = x.destination.wireName() }),
        .remove_directories => |x| try json.object(a, .{ .type = "removeDirectories", .directories = x.directories, .destination = x.destination.wireName() }),
    });
    return out;
}

fn rules(a: Allocator, kind: []const u8, x: c.PermissionUpdate.Rules, blank_content: bool) Allocator.Error!json.Value {
    var list = json.emptyArray(a);
    for (x.rules) |text| {
        const open = std.mem.findScalar(u8, text, '(');
        const whole = open == null or !std.mem.endsWith(u8, text, ")");
        const content: ?[]const u8 = if (!whole) text[open.? + 1 .. text.len - 1] else if (blank_content) "" else null;
        try json.push(&list, try json.object(a, .{ .toolName = if (whole) text else text[0..open.?], .ruleContent = content }));
    }
    return json.object(a, .{ .type = kind, .rules = list, .behavior = @as([]const u8, @tagName(x.behavior)), .destination = x.destination.wireName() });
}

/// null when any part of the list is not valid.
pub fn parse(a: Allocator, v: json.Value) Allocator.Error!?[]const c.PermissionUpdate {
    if (v != .array) return null;
    const out = try a.alloc(c.PermissionUpdate, v.array.items.len);
    for (out, v.array.items) |*x, u| x.* = try parseOne(a, u) orelse return null;
    return out;
}

fn parseOne(a: Allocator, v: json.Value) Allocator.Error!?c.PermissionUpdate {
    const Kind = enum { addRules, replaceRules, removeRules, setMode, addDirectories, removeDirectories };
    const kind = std.meta.stringToEnum(Kind, json.str(v, "type")) orelse return null;
    const wanted = json.str(v, "destination");
    const destination = for ([_]c.RuleSource{ .user, .project, .local, .session, .cli }) |s| {
        if (std.mem.eql(u8, s.wireName(), wanted)) break s;
    } else return null;
    switch (kind) {
        .setMode => {
            const name = json.str(v, "mode");
            for (std.enums.values(c.PermissionMode)) |m| if (std.mem.eql(u8, m.wireName(), name))
                return .{ .set_mode = .{ .mode = m, .destination = destination } };
            return null;
        },
        .addDirectories, .removeDirectories => {
            const list = json.get(v, "directories") orelse return null;
            if (list != .array) return null;
            const out = try a.alloc([]const u8, list.array.items.len);
            for (out, list.array.items) |*x, d| x.* = json.asStr(d) orelse return null;
            const x: c.PermissionUpdate.Directories = .{ .directories = out, .destination = destination };
            return if (kind == .addDirectories) .{ .add_directories = x } else .{ .remove_directories = x };
        },
        .addRules, .replaceRules, .removeRules => {
            const behavior = std.meta.stringToEnum(c.RuleBehavior, json.str(v, "behavior")) orelse return null;
            const list = json.get(v, "rules") orelse return null;
            if (list != .array) return null;
            const out = try a.alloc([]const u8, list.array.items.len);
            for (out, list.array.items) |*x, r| {
                const tool = json.str(r, "toolName");
                if (tool.len == 0) return null;
                const content = json.get(r, "ruleContent") orelse .null;
                if (content != .null and content != .string) return null;
                x.* = if (content == .string and content.string.len > 0) try std.fmt.allocPrint(a, "{s}({s})", .{ tool, content.string }) else tool;
            }
            const x: c.PermissionUpdate.Rules = .{ .rules = out, .behavior = behavior, .destination = destination };
            return switch (kind) {
                .addRules => .{ .add_rules = x },
                .replaceRules => .{ .replace_rules = x },
                else => .{ .remove_rules = x },
            };
        },
    }
}
