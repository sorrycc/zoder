//! What the model is told about MCP servers and the tools it can look up:
//! the catalog, later changes to it, and the instructions of servers. Ported
//! from QC `core/tools/mcp-lazy/tool-list-text.ts` and
//! `core/mcp/mcp-instructions-budget.ts`. Pure. Lengths are UTF-16 units.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const names = @import("names.zig");
const Allocator = std.mem.Allocator;

const max_text = 10_000;
const max_summary = 200;
const cut_suffix = "\n... [truncated]";

pub const Server = struct {
    name: []const u8,
    /// Given by the user; wins over `instructions`.
    description: []const u8 = "",
    instructions: []const u8 = "",
    /// Qualified names of its tools that are not declared.
    tools: []const []const u8,
};

const lead =
    \\MCP lazy-loading is active. Some MCP tools are deferred and are not directly exposed in your tool list. Use these three meta tools to discover and invoke them:
    \\
    \\  • `mcp_list({ keyword?, server?, includeDescription? })` — search or list tools.
    \\  • `mcp_get({ toolName })` — fetch a tool's input schema.
    \\  • `mcp_call({ toolName, arguments })` — invoke a tool by its fully-qualified `mcp__server__tool` name.
;
const footer =
    \\Call MCP tools directly only when they are exposed in your tool list; otherwise use mcp_list/mcp_get/mcp_call.
    \\Deferred tool schemas are not preloaded; fetch each with `mcp_get({ toolName })` before `mcp_call` unless an earlier result for it is still in your context.
    \\This catalog supersedes earlier MCP listings. Later reminders only announce changes. Use mcp_list for current discovery. An empty result does not mean a server is unconfigured.
;
const list_server = "call `mcp_list({ server: \"<server>\" })`.";
const partial_hint = "Servers marked \"shown\" list only some of their tools. To see all tools of a server, " ++ list_server;

fn len(s: []const u8) usize {
    return util.utf16Len(s);
}

/// The first line of what is known about a server.
fn summaryOf(s: *const Server) []const u8 {
    const own = util.trimSpace(s.description);
    const text = if (own.len > 0) own else s.instructions;
    return util.trimSpace(text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len]);
}

fn cutDots(a: Allocator, s: []const u8, max: usize) Allocator.Error![]const u8 {
    return if (len(s) <= max) s else std.fmt.allocPrint(a, "{s}...", .{util.truncateUtf16(s, max)});
}

fn countLabel(a: Allocator, total: usize, shown: usize) Allocator.Error![]const u8 {
    const plural = if (total == 1) "" else "s";
    if (shown == total) return std.fmt.allocPrint(a, "{d} tool{s}", .{ total, plural });
    if (shown == 0) return std.fmt.allocPrint(a, "{d} tool{s}, none shown", .{ total, plural });
    return std.fmt.allocPrint(a, "{d} tool{s}, {d} shown", .{ total, plural, shown });
}

fn header(a: Allocator, s: *const Server, label: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "- **{s}** ({s}) — prefix `mcp__{s}__`", .{ s.name, label, try names.segment(a, s.name) });
}

fn omitted(a: Allocator, n: usize) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "- … {d} more servers not listed. Use mcp_list to discover their tools.", .{n});
}

fn byName(_: void, x: Server, y: Server) bool {
    return collate(x.name, y.name) == .lt;
}

/// Close to the order of `localeCompare`: case and punctuation come last.
fn collate(x: []const u8, y: []const u8) std.math.Order {
    const fold = std.ascii.orderIgnoreCase(x, y);
    // Lower case first when that is the only difference.
    return if (fold != .eq) fold else std.mem.order(u8, y, x);
}

fn nameLess(_: void, x: []const u8, y: []const u8) bool {
    return collate(x, y) == .lt;
}

const Row = struct {
    server: Server,
    summary: []const u8 = "",
    /// The shortest first.
    order: [][]const u8,
    shown: usize = 0,
};

/// All tools that are not declared, or null when there are none. Every server
/// gets a fair share of the space.
pub fn catalog(a: Allocator, servers: []const Server) Allocator.Error!?[]const u8 {
    var some: std.ArrayList(Server) = .empty;
    for (servers) |s| if (s.tools.len > 0) try some.append(a, s);
    if (some.items.len == 0) return null;
    std.mem.sort(Server, some.items, {}, byName);
    const all = some.items;

    const fixed = len(lead) + len("\n\n## MCP servers\n\n") + len(partial_hint) + 2 + len(footer);
    var kept = all.len;
    var used: usize = undefined;
    while (true) : (kept -= 1) {
        used = fixed;
        for (all[0..kept]) |*s| used += try reserved(a, s) + 1;
        if (kept < all.len) used += len(try omitted(a, all.len - kept)) + 1;
        if (kept == 0 or used <= max_text) break;
    }
    var left = max_text -| used;

    const rows = try a.alloc(Row, kept);
    for (rows, all[0..kept]) |*r, s| {
        const order = try a.dupe([]const u8, s.tools);
        std.mem.sort([]const u8, order, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return if (len(x) != len(y)) len(x) < len(y) else nameLess({}, x, y);
            }
        }.less);
        r.* = .{ .server = s, .order = order };
    }
    if (kept > 0) {
        const each = @min(max_summary, (left / 2 / kept) -| 3);
        if (each > 3) for (rows) |*r| {
            const text = summaryOf(&r.server);
            if (text.len == 0) continue;
            r.summary = try cutDots(a, text, each - 3);
            left -|= 3 + len(r.summary);
        };
    }
    // One name for each server in turn, until nothing fits.
    var open = kept;
    const closed = try a.alloc(bool, kept);
    @memset(closed, false);
    while (open > 0) for (rows, closed) |*r, *done| {
        if (done.*) continue;
        const cost = if (r.shown < r.order.len) len(r.order[r.shown]) + @as(usize, if (r.shown == 0) 3 else 2) else 0;
        if (r.shown == r.order.len or cost > left) {
            done.* = true;
            open -= 1;
            continue;
        }
        r.shown += 1;
        left -= cost;
    };

    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}\n\n## MCP servers\n", .{lead});
    var complete = kept == all.len;
    for (rows, 0..) |*r, i| {
        if (i > 0) try out.append(a, '\n');
        complete = complete and r.shown == r.order.len;
        try out.appendSlice(a, try header(a, &r.server, try countLabel(a, r.order.len, r.shown)));
        if (r.summary.len > 0) try out.print(a, "\n  {s}", .{r.summary});
        const picked = r.order[0..r.shown];
        std.mem.sort([]const u8, picked, {}, nameLess);
        if (picked.len > 0) try out.print(a, "\n  {s}", .{try std.mem.join(a, ", ", picked)});
    }
    if (kept < all.len) try out.print(a, "{s}{s}", .{ if (kept > 0) "\n" else "", try omitted(a, all.len - kept) });
    if (!complete) try out.appendSlice(a, "\n\n" ++ partial_hint);
    try out.appendSlice(a, "\n\n" ++ footer);
    return out.items;
}

/// The longest header a server can end up with.
fn reserved(a: Allocator, s: *const Server) Allocator.Error!usize {
    const n = s.tools.len;
    return @max(len(try header(a, s, try countLabel(a, n, 0))), len(try header(a, s, try countLabel(a, n, n - 1))));
}

// ---- changes ----------------------------------------------------------------

const Detail = enum { full, counts, summary };

/// What changed since the model heard about it last. `servers` is the current
/// state, `declared` the MCP tools in the tool list.
pub fn changes(a: Allocator, servers: []const Server, added: []const []const u8, removed: []const []const u8, declared: []const []const u8) Allocator.Error![]const u8 {
    for ([_]Detail{ .full, .counts }) |d| {
        const text = try render(a, servers, added, removed, declared, d);
        if (len(text) <= max_text) return text;
    }
    return render(a, servers, added, removed, declared, .summary);
}

fn has(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

fn render(a: Allocator, servers_in: []const Server, added: []const []const u8, removed: []const []const u8, declared: []const []const u8, detail: Detail) Allocator.Error![]const u8 {
    const servers = try a.dupe(Server, servers_in);
    std.mem.sort(Server, servers, {}, byName);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "MCP tool catalog update. Tools from earlier MCP reminders remain available unless listed as removed below.");
    var groups: usize = 0;
    var lines: std.ArrayList(u8) = .empty;
    for (servers) |*s| {
        var new: std.ArrayList([]const u8) = .empty;
        for (s.tools) |t| if (has(added, t)) try new.append(a, t);
        if (new.items.len == 0) continue;
        std.mem.sort([]const u8, new.items, {}, nameLess);
        if (groups > 0) try lines.append(a, '\n');
        groups += 1;
        try lines.appendSlice(a, try header(a, s, try std.fmt.allocPrint(a, "{d} new", .{new.items.len})));
        const summary = if (new.items.len == s.tools.len) summaryOf(s) else "";
        if (summary.len > 0) try lines.print(a, "\n  {s}", .{try cutDots(a, summary, max_summary - 3)});
        if (detail == .full) try lines.print(a, "\n  {s}", .{try std.mem.join(a, ", ", new.items)});
    }
    if (groups > 0) switch (detail) {
        .summary => try out.print(a, "\n\n## Newly available\n{d} new tools on {d} servers. Use mcp_list to discover them.", .{ added.len, groups }),
        .counts => try out.print(a, "\n\n## Newly available\n{s}\nTool names are omitted to save space. To see all tools of a server, {s}", .{ lines.items, list_server }),
        .full => try out.print(a, "\n\n## Newly available\n{s}", .{lines.items}),
    };

    var moved: std.ArrayList([]const u8) = .empty;
    var gone: std.ArrayList([]const u8) = .empty;
    const sorted = try a.dupe([]const u8, removed);
    std.mem.sort([]const u8, sorted, {}, nameLess);
    for (sorted) |n| try (if (has(declared, n)) &moved else &gone).append(a, n);
    try departed(a, &out, servers, moved.items, detail, "Now in your tool list — call these directly", "moved to your tool list.", "", "on servers that still have deferred tools.");
    try departed(a, &out, servers, gone.items, detail, "No longer available — do not call these", "were removed. Rediscover with mcp_list before calling a tool from an earlier listing.", " (server disconnected or removed)", "on still-connected servers. Rediscover with mcp_list before calling them.");
    if (groups > 0)
        try out.appendSlice(a, "\n\nUse mcp_get / mcp_call for these tools the same way as for the others.")
    else if (servers.len == 0 and declared.len == 0)
        try out.appendSlice(a, "\n\nNo MCP servers are connected right now. MCP tools will appear when a server reconnects.");
    return out.items;
}

fn departed(a: Allocator, out: *std.ArrayList(u8), servers: []const Server, list: []const []const u8, detail: Detail, title: []const u8, summary: []const u8, note: []const u8, counts: []const u8) Allocator.Error!void {
    if (list.len == 0) return;
    try out.print(a, "\n\n## {s}\n", .{title});
    if (detail == .summary) return out.print(a, "{d} tools {s}", .{ list.len, summary });
    // A server without any tools left is one line.
    var segments: std.ArrayList([]const u8) = .empty;
    var tools: std.ArrayList([]const u8) = .empty;
    for (list) |n| {
        const segment = names.serverOf(n) orelse {
            try tools.append(a, n);
            continue;
        };
        const live = for (servers) |s| {
            if (std.mem.eql(u8, try names.segment(a, s.name), segment)) break true;
        } else false;
        if (live) try tools.append(a, n) else if (!has(segments.items, segment)) try segments.append(a, segment);
    }
    for (segments.items, 0..) |s, i| try out.print(a, "{s}- `mcp__{s}__*`{s}", .{ if (i > 0) "\n" else "", s, note });
    if (tools.items.len == 0) return;
    if (segments.items.len > 0) try out.append(a, '\n');
    if (detail == .full) try out.print(a, "- {s}", .{try std.mem.join(a, ", ", tools.items)}) else try out.print(a, "- {d} tools {s}", .{ tools.items.len, counts });
}

// ---- instructions -----------------------------------------------------------

const instructions_header = "# MCP Server Instructions\n\nThe following MCP servers have provided instructions for how to use their tools and resources:\n\n";

pub const Instructions = struct {
    text: []const u8,
    /// The servers whose instructions are in the text.
    told: []const []const u8,
};

/// The end is cut; the note about it counts.
pub fn cut(a: Allocator, text: []const u8, max: usize) Allocator.Error![]const u8 {
    if (len(text) <= max) return text;
    if (max <= cut_suffix.len) return util.truncateUtf16(text, max);
    return std.mem.concat(a, u8, &.{ util.truncateUtf16(text, max - cut_suffix.len), cut_suffix });
}

/// Instructions of new servers and names of servers that left; null when there
/// is nothing to say. `limit` is for one server.
pub fn instructions(a: Allocator, new_in: []const Server, gone: []const []const u8, limit: usize) Allocator.Error!?Instructions {
    var new: std.ArrayList(Server) = .empty;
    for (new_in) |s| if (util.trimSpace(s.instructions).len > 0) try new.append(a, s);
    std.mem.sort(Server, new.items, {}, byName);
    var out: std.ArrayList(u8) = .empty;
    var told: std.ArrayList([]const u8) = .empty;
    if (new.items.len > 0) try addInstructions(a, &out, &told, new.items, limit);
    if (gone.len > 0) {
        if (out.items.len > 0) try out.appendSlice(a, "\n\n");
        try out.print(a, "The following MCP servers have disconnected. Their instructions above no longer apply:\n{s}", .{try std.mem.join(a, "\n", gone)});
    }
    return if (out.items.len > 0) .{ .text = out.items, .told = told.items } else null;
}

fn addInstructions(a: Allocator, out: *std.ArrayList(u8), told: *std.ArrayList([]const u8), all: []const Server, limit: usize) Allocator.Error!void {
    var budget: usize = max_text - instructions_header.len;
    for (all) |s| budget = @max(budget, limit + len(s.name) + 4);
    // As many servers as fit with at least a little text each.
    var kept = all.len;
    var note: []const u8 = "";
    while (kept > 0) : (kept -= 1) {
        note = if (kept < all.len) try std.fmt.allocPrint(a, "... {d} server(s) omitted due to instructions budget", .{all.len - kept}) else "";
        var need = if (note.len > 0) note.len + 2 else 0;
        for (all[0..kept], 0..) |s, i| need += len(s.name) + 4 + @as(usize, if (i > 0) 2 else 0) + @min(len(s.instructions), limit, cut_suffix.len + 1);
        if (need <= budget) break;
    }
    if (kept == 0) return;
    const caps = try a.alloc(usize, kept);
    var overhead: usize = (kept - 1) * 2 + if (note.len > 0) note.len + 2 else 0;
    var total: usize = 0;
    for (caps, all[0..kept]) |*x, s| {
        x.* = @min(len(s.instructions), limit);
        total += x.*;
        overhead += len(s.name) + 4;
    }
    if (overhead + total > budget) try share(a, caps, budget - overhead);
    try out.appendSlice(a, instructions_header);
    for (all[0..kept], caps, 0..) |s, cap, i| {
        try out.print(a, "{s}## {s}\n{s}", .{ if (i > 0) "\n\n" else "", s.name, try cut(a, s.instructions, cap) });
        try told.append(a, s.name);
    }
    if (note.len > 0) try out.print(a, "\n\n{s}", .{note});
}

/// Short texts stay whole; the others share what is left.
fn share(a: Allocator, caps: []usize, total: usize) Allocator.Error!void {
    const order = try a.alloc(usize, caps.len);
    for (order, 0..) |*x, i| x.* = i;
    std.mem.sort(usize, order, caps, struct {
        fn less(c: []usize, x: usize, y: usize) bool {
            return c[x] < c[y];
        }
    }.less);
    var left = total;
    for (order, 0..) |at, i| {
        const n = order.len - i;
        const fair = left / n;
        if (caps[at] <= fair) {
            left -= caps[at];
            continue;
        }
        var extra = left % n;
        for (order[i..]) |j| {
            caps[j] = fair + @intFromBool(extra > 0);
            extra -|= 1;
        }
        return;
    }
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "mcp lazy: the catalog" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try catalog(a, &.{.{ .name = "x", .tools = &.{} }}) == null);
    const text = (try catalog(a, &.{
        .{ .name = "b b", .tools = &.{ "mcp__b_b__two", "mcp__b_b__one" }, .instructions = "First line\nsecond" },
        .{ .name = "a", .tools = &.{"mcp__a__x"}, .description = " About a " },
    })).?;
    try testing.expect(std.mem.find(u8, text,
        \\## MCP servers
        \\- **a** (1 tool) — prefix `mcp__a__`
        \\  About a
        \\  mcp__a__x
        \\- **b b** (2 tools) — prefix `mcp__b_b__`
        \\  First line
        \\  mcp__b_b__one, mcp__b_b__two
        \\
        \\Call MCP tools directly
    ) != null);
    const many = try a.alloc([]const u8, 400);
    for (many, 0..) |*x, i| x.* = try std.fmt.allocPrint(a, "mcp__big__some_tool_with_a_long_name_{d}", .{i});
    const long = (try catalog(a, &.{ .{ .name = "big", .tools = many }, .{ .name = "small", .tools = &.{"mcp__small__x"} } })).?;
    try testing.expect(util.utf16Len(long) <= max_text and util.utf16Len(long) > max_text - 100);
    try testing.expect(std.mem.find(u8, long, "(400 tools, ") != null and std.mem.find(u8, long, "mcp__small__x") != null and std.mem.find(u8, long, partial_hint) != null);
    const servers = try a.alloc(Server, 300);
    for (servers, 0..) |*s, i| s.* = .{ .name = try std.fmt.allocPrint(a, "server-{d:0>3}", .{i}), .tools = many[0..1] };
    const crowd = (try catalog(a, servers)).?;
    try testing.expect(util.utf16Len(crowd) <= max_text and std.mem.find(u8, crowd, " more servers not listed.") != null);
}

test "mcp lazy: changes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const servers = [_]Server{.{ .name = "a", .tools = &.{ "mcp__a__x", "mcp__a__y" } }};
    try testing.expectEqualStrings(
        \\MCP tool catalog update. Tools from earlier MCP reminders remain available unless listed as removed below.
        \\
        \\## Newly available
        \\- **a** (1 new) — prefix `mcp__a__`
        \\  mcp__a__y
        \\
        \\## Now in your tool list — call these directly
        \\- mcp__a__d
        \\
        \\## No longer available — do not call these
        \\- `mcp__b__*` (server disconnected or removed)
        \\- mcp__a__z
        \\
        \\Use mcp_get / mcp_call for these tools the same way as for the others.
    , try changes(a, &servers, &.{"mcp__a__y"}, &.{ "mcp__b__q", "mcp__a__z", "mcp__a__d" }, &.{"mcp__a__d"}));
    try testing.expect(std.mem.endsWith(u8, try changes(a, &.{}, &.{}, &.{"mcp__a__x"}, &.{}), "when a server reconnects."));
}

test "mcp lazy: instructions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const some = (try instructions(a, &.{ .{ .name = "b", .tools = &.{}, .instructions = "Use b" }, .{ .name = "a", .tools = &.{}, .instructions = "Use a" }, .{ .name = "c", .tools = &.{} } }, &.{"old"}, 4096)).?;
    try testing.expectEqualStrings(instructions_header ++ "## a\nUse a\n\n## b\nUse b\n\nThe following MCP servers have disconnected. Their instructions above no longer apply:\nold", some.text);
    try testing.expectEqual(2, some.told.len);
    try testing.expect(try instructions(a, &.{}, &.{}, 4096) == null);
    const big: []const u8 = &@as([5000]u8, @splat('x'));
    const cramped = (try instructions(a, &.{ .{ .name = "a", .tools = &.{}, .instructions = big }, .{ .name = "b", .tools = &.{}, .instructions = big }, .{ .name = "c", .tools = &.{}, .instructions = big } }, &.{}, 4096)).?;
    try testing.expectEqual(max_text, util.utf16Len(cramped.text));
    try testing.expectEqual(3, std.mem.count(u8, cramped.text, cut_suffix));
}
